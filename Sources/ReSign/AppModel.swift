import AppKit
import Combine
import Foundation
import ImageIO
import SideSign

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var library = Library()
    @Published private(set) var connected: [ConnectedDevice] = []
    @Published private(set) var account: SavedAccount?
    @Published private(set) var stages: [UUID: JobStage] = [:]
    @Published private(set) var activities: [Activity] = []
    @Published private(set) var appIcons: [UUID: NSImage] = [:]
    @Published private(set) var isBusy = false
    @Published private(set) var isCheckingUpdates = false
    @Published private(set) var isLoggingIn = false
    @Published private(set) var needsLogin = false
    @Published private(set) var startupError: String?
    @Published private(set) var discoveryError: String?
    @Published private(set) var loginError: String?
    @Published var notice: String?
    @Published var showLogin = false
    @Published var showSettings = false
    @Published var updateSourceAppID: UUID?
    @Published var updateSourceGuestID: UUID?
    @Published var selectedDeviceID: String?
    @Published private(set) var verificationRequest: TwoFactorRequest?
    @Published private(set) var availableTeams: [Team] = []
    @Published private(set) var hasGitHubToken = false
    @Published private(set) var previewAppearance: AppAppearance?
    @Published private(set) var containerReadOnlyReasons: [UUID: String] = [:]
    @Published private(set) var containerGuestIcons: [UUID: NSImage] = [:]
    @Published var exportCertificateHost: ManagedApp?

    var effectiveAppearance: AppAppearance { previewAppearance ?? library.settings.appearance }

    private let vault = KeychainVault()
    private var store: LibraryStore?
    private var signing: SigningService?
    private var liveContainer = LiveContainerService()
    private var scanTask: Task<Void, Never>?
    private var iconTask: Task<Void, Never>?
    private var loginTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    @Published private(set) var isScanning = false
    private var pendingAuthentication: AuthSession?
    private var verificationContinuation: CheckedContinuation<TwoFactorResponse, Never>?

    var selectedDevice: ConnectedDevice? { connected.first { $0.udid == selectedDeviceID } }
    var accountReady: Bool {
        guard let account else { return false }
        return !needsLogin && account.authentication.session.isValid
            && account.context == library.settings.authenticationContext
    }
    var visibleApps: [ManagedApp] {
        guard let selectedDeviceID else { return library.apps }
        return library.apps.filter { $0.deviceID == selectedDeviceID }
    }
    var visibleContainerHosts: [ManagedApp] {
        visibleApps.filter(\.isContainerHost)
    }

    func containerGuests(for host: ManagedApp) -> [ContainerGuestApp] {
        library.containerGuests.filter { $0.hostAppID == host.id }
    }

    init() {
        do {
            let storage = try LibraryStore()
            library = try storage.load()
            store = storage
            signing = SigningService()
        } catch {
            startupError = "无法加载本地资料：\(error.localizedDescription)"
        }
        do { hasGitHubToken = try vault.read(String.self, key: "github-update-token") != nil }
        catch { notice = "无法读取 GitHub Token：\(error.localizedDescription)" }
    }

    func start() {
        guard scanTask == nil, startupError == nil else { return }
        iconTask = Task {
            for app in library.apps { await loadAppIcon(for: app) }
            if let store {
                for guest in library.containerGuests {
                    let cache = store.guestIconURL(for: guest)
                    if let data = try? Data(contentsOf: cache), let image = NSImage(data: data) {
                        containerGuestIcons[guest.id] = image
                    }
                }
            }
        }
        scanTask = Task {
            do {
                account = try await signing?.savedAccount()
                needsLogin = account != nil && !accountReady
            } catch { notice = userMessage(error) }
            await scanDevices()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                await scanDevices()
            }
        }
        updateTask = Task {
            while !Task.isCancelled {
                await checkForUpdates()
                await checkForGuestUpdates()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
    }

    func scanDevices() async {
        guard !isScanning, !isBusy, startupError == nil else { return }
        if await discoverDevices() {
            await refresh()
            await pushPendingContainerGuests()
        }
    }

    private func discoverDevices() async -> Bool {
        isScanning = true
        defer { isScanning = false }
        do {
            let previouslyOnline = Set(connected.filter(\.trusted).map(\.udid))
            let devices = try await DeviceService.scan(remembered: library.devices)
            connected = devices
            discoveryError = nil
            if selectedDeviceID == nil { selectedDeviceID = devices.first?.udid ?? library.devices.first?.id }
            let now = Date()
            var updated = library
            var changed = false
            let reconnected = Set(devices.filter(\.trusted).map(\.udid)).subtracting(previouslyOnline)
            for index in updated.apps.indices where reconnected.contains(updated.apps[index].deviceID)
                && updated.apps[index].failedAttempts < 5 && updated.apps[index].nextAttemptAt != nil {
                updated.apps[index].nextAttemptAt = nil
                changed = true
            }
            for device in devices {
                if let index = updated.devices.firstIndex(where: { $0.id == device.udid }) {
                    if now.timeIntervalSince(updated.devices[index].lastSeen) >= 60
                        || (device.name != nil && device.displayName != updated.devices[index].name)
                        || (device.osVersion != nil && device.osVersion != updated.devices[index].osVersion) {
                        if device.name != nil { updated.devices[index].name = device.displayName }
                        updated.devices[index].lastSeen = now
                        if let version = device.osVersion { updated.devices[index].osVersion = version }
                        changed = true
                    }
                } else {
                    updated.devices.append(RememberedDevice(id: device.udid, name: device.displayName, lastSeen: now,
                                                            osVersion: device.osVersion))
                    changed = true
                    record("发现设备：\(device.displayName)")
                }
            }
            if changed { try commit(updated) }
        } catch {
            connected = []
            discoveryError = userMessage(error)
            return false
        }
        return true
    }

    func setNetworkAddress(_ input: String, for deviceID: String) throws {
        guard !isBusy, !isScanning, startupError == nil else {
            throw ReSignError("请等待当前扫描或安装完成后再修改 IP 地址。")
        }
        guard let index = library.devices.firstIndex(where: { $0.id == deviceID }) else {
            throw ReSignError("请先通过 USB 配对并发现设备。")
        }
        let address = try DeviceService.validatedNetworkAddress(input)
        var updated = library
        updated.devices[index].networkAddress = address
        try commit(updated)
        connected.removeAll { $0.udid == deviceID && $0.networkAddress != nil }
        record(address == nil ? "已清除设备的手动 IP 地址。" : "已保存设备 IP 地址，正在重新连接。")
        Task { await self.scanDevices() }
    }

    func beginLogin(appleID: String, password: String) {
        guard !isBusy, !isLoggingIn, let signing, startupError == nil else { return }
        let trimmedAppleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        isLoggingIn = true
        loginError = nil
        availableTeams = []
        pendingAuthentication = nil
        let settings = library.settings
        loginTask = Task {
            defer { isLoggingIn = false; loginTask = nil }
            do {
                let result = try await signing.login(appleID: trimmedAppleID, password: password, settings: settings) { request in
                    await self.requestVerification(request)
                }
                try Task.checkCancellation()
                pendingAuthentication = result.0
                availableTeams = result.1
                if result.1.count == 1, let team = result.1.first { await selectTeam(team) }
            } catch is CancellationError {
                record("已取消登录。")
            } catch {
                let message = userMessage(error)
                loginError = message
                record("登录失败：\(message)")
            }
        }
    }

    func selectTeam(_ team: Team) async {
        guard let authentication = pendingAuthentication, let signing else { return }
        loginError = nil
        do {
            account = try await signing.selectTeam(team, authentication: authentication, settings: library.settings)
            needsLogin = false
            availableTeams = []
            pendingAuthentication = nil
            showLogin = false
            record("已登录开发团队：\(team.name)")
            // A successful login clears transient backoff for jobs in the selected team.
            var updated = library
            for index in updated.apps.indices where updated.apps[index].teamID == team.identifier {
                updated.apps[index].nextAttemptAt = nil
                updated.apps[index].failedAttempts = 0
            }
            try commit(updated)
            Task { await refresh() }
        } catch { loginError = userMessage(error) }
    }

    func cancelLogin() {
        loginTask?.cancel()
        answerVerification(.cancel)
        loginError = nil
        pendingAuthentication = nil
        availableTeams = []
        showLogin = false
    }

    private func requestVerification(_ request: TwoFactorRequest) async -> TwoFactorResponse {
        guard !Task.isCancelled else { return .cancel }
        verificationRequest = request
        return await withCheckedContinuation { continuation in
            verificationContinuation = continuation
        }
    }

    func answerVerification(_ response: TwoFactorResponse) {
        let continuation = verificationContinuation
        verificationContinuation = nil
        verificationRequest = nil
        continuation?.resume(returning: response)
    }

    @discardableResult
    func logout() async -> Bool {
        guard !isBusy, !isLoggingIn else {
            loginError = "请等待当前任务完成后再退出账号。"
            return false
        }
        loginError = nil
        do {
            try await signing?.logout()
            account = nil
            needsLogin = false
            record("已退出账号；保留应用与签名证书记录。")
            return true
        } catch {
            loginError = userMessage(error)
            return false
        }
    }

    func applyAppearance() {
        NSApp?.appearance = effectiveAppearance.nsAppearance
    }

    func setAppearancePreview(_ appearance: AppAppearance?) {
        previewAppearance = appearance
        applyAppearance()
    }

    func saveSettings(_ settings: AppSettings) throws {
        guard !isBusy, !isLoggingIn else { throw ReSignError("请等待当前任务完成后再保存设置。") }
        let xcodeVersion = settings.xcodeVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (12...72).contains(settings.refreshLeadHours), !xcodeVersion.isEmpty else {
            throw ReSignError("续签提前量需为 12～72 小时，Xcode 客户端版本不能为空。")
        }
        var normalized = settings
        normalized.xcodeVersion = xcodeVersion
        if normalized.anisetteSource == .remoteV3 { _ = try normalized.validatedServerURL() }
        var updated = library
        updated.settings = normalized
        try commit(updated)
        previewAppearance = nil
        applyAppearance()
        if let account, account.context != normalized.authenticationContext { needsLogin = true }
        record("设置已保存。")
    }

    func saveGitHubToken(_ input: String) throws {
        guard !isBusy, !isLoggingIn else { throw ReSignError("请等待当前任务完成。") }
        let token = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ReSignError("GitHub Token 不能包含空格、换行或非 ASCII 字符。")
        }
        if token.isEmpty { try vault.remove("github-update-token") }
        else { try vault.write(token, key: "github-update-token") }
        hasGitHubToken = !token.isEmpty
    }

    func importIPA(_ url: URL) async {
        guard !isBusy, !isScanning, !isLoggingIn, let store, let account, accountReady,
              let device = selectedDevice, device.trusted else {
            notice = "请先登录账号，并选择已通过 USB 或局域网连接且受信任的 iPhone／iPad。"
            return
        }
        isBusy = true
        let filename = UUID().uuidString + ".ipa"
        let cached = store.ipaDirectory.appendingPathComponent(filename)
        let work = store.workDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
            try? FileManager.default.removeItem(at: work)
            isBusy = false
        }
        do {
            let (info, discovery, discoveryError) = try await Task.detached(priority: .userInitiated) { () throws -> (IPAInfo, IPAUpdateDiscovery, String?) in
                try FileManager.default.copyItem(at: url, to: cached)
                let appURL = try IPAService.extract(cached, into: work)
                let info = try IPAService.inspect(appURL)
                do { return (info, try IPAUpdateService.discover(in: appURL), Optional<String>.none) }
                catch { return (info, IPAUpdateDiscovery(source: nil, candidates: []), error.localizedDescription) }
            }.value
            var updated = library
            var obsolete: URL?
            var obsoleteIcon: URL?
            var previous: String?
            if let index = updated.apps.firstIndex(where: {
                $0.deviceID == device.udid && $0.originalBundleID == info.bundleID && $0.teamID == account.team.identifier
            }) {
                obsolete = try store.sourceURL(for: updated.apps[index])
                obsoleteIcon = try store.iconURL(for: updated.apps[index])
                previous = updated.apps[index].previousIPAFilename
                updated.apps[index].previousIPAFilename = nil
                updated.apps[index].ipaFilename = filename
                updated.apps[index].name = info.name
                updated.apps[index].version = info.version
                updated.apps[index].buildVersion = info.buildVersion
                updated.apps[index].pendingInstall = true
                updated.apps[index].lastError = nil
                updated.apps[index].failedAttempts = 0
                updated.apps[index].nextAttemptAt = nil
            } else {
                updated.apps.append(ManagedApp(deviceID: device.udid, teamID: account.team.identifier,
                                               name: info.name, version: info.version, buildVersion: info.buildVersion,
                                               originalBundleID: info.bundleID,
                                               bundleID: SigningService.bundleID(original: info.bundleID, team: account.team.identifier),
                                               ipaFilename: filename))
            }
            if let index = updated.apps.firstIndex(where: { $0.ipaFilename == filename }) {
                updated.apps[index].updateCandidates = discovery.candidates
                if updated.apps[index].updateSource == nil { updated.apps[index].updateSource = discovery.source }
                updated.apps[index].lastResolvedRelease = nil
                updated.apps[index].lastUpdateCheck = nil
                updated.apps[index].lastUpdateError = discoveryError
            }
            try commit(updated)
            if let obsolete { removeTemporary(obsolete) }
            if let obsoleteIcon { removeTemporary(obsoleteIcon) }
            if let previous { removeCachedIPA(previous, store: store) }
            record("已导入：\(info.name) \(info.version)")
            if let app = library.apps.first(where: { $0.ipaFilename == filename }) {
                appIcons[app.id] = nil
                await loadAppIcon(for: app)
                if let source = app.updateSource { record("已绑定更新来源：\(source.title)") }
                else { updateSourceAppID = app.id }
                // Import clears isBusy before the initial install starts.
                Task { await self.refresh(appID: app.id, force: true) }
            }
        } catch {
            removeTemporary(cached)
            notice = userMessage(error)
        }
    }

    func refresh(appID: UUID? = nil, force: Bool = false) async {
        guard !isBusy, !isScanning, !isLoggingIn, startupError == nil, let store, let signing else { return }
        let now = Date()
        let candidates = library.apps.filter { app in
            if let appID, app.id != appID { return false }
            return force || app.isDue(at: now, leadHours: library.settings.refreshLeadHours)
        }
        guard !candidates.isEmpty else { return }
        guard accountReady else {
            if force { showLogin = true }
            return
        }
        isBusy = true
        defer { isBusy = false }
        for candidate in candidates {
            guard let app = library.apps.first(where: { $0.id == candidate.id }) else { continue }
            guard let device = connected.first(where: { $0.udid == app.deviceID && $0.trusted }) else {
                stages[app.id] = .waiting
                continue
            }
            // Signing and installation share one queue across all devices.
            var workspace: URL?
            defer { if let workspace { removeTemporary(workspace) } }
            do {
                let source = try store.sourceURL(for: app)
                record("开始续签：\(app.name) → \(device.displayName)")
                let artifact = try await signing.sign(app: app, device: device, source: source,
                                                      workRoot: store.workDirectory, settings: library.settings) { [weak self] stage in
                    await self?.setStage(stage, for: app.id)
                }
                workspace = artifact.workspace
                stages[app.id] = .installing
                try await DeviceService.install(ipa: artifact.ipa, device: device,
                                                 bundleID: app.bundleID, version: app.buildVersion)
                let previousCertificate = app.lastCertificateSerial
                try updateApp(app.id) {
                    $0.expiresAt = artifact.expiresAt
                    $0.lastInstalledAt = Date()
                    $0.pendingInstall = false
                    $0.lastError = nil
                    $0.failedAttempts = 0
                    $0.nextAttemptAt = nil
                    $0.previousIPAFilename = nil
                    $0.lastCertificateSerial = artifact.certificateSerial
                }
                if let previous = app.previousIPAFilename { removeCachedIPA(previous, store: store) }
                stages[app.id] = .complete
                let action = app.pendingInstall ? "安装完成" : "续签完成"
                record("\(action)：\(app.name)，有效期至 \(artifact.expiresAt.formatted(date: .abbreviated, time: .shortened))")
                if app.isContainerHost, let previousCertificate,
                    previousCertificate.caseInsensitiveCompare(artifact.certificateSerial) != .orderedSame
                {
                    let warning = "「\(app.name)」的签名证书已变更，请重新导出 .p12 并导入 LiveContainer，以保证客体应用 JIT-less 签名有效。"
                    record(warning)
                    notice = warning
                }
            } catch {
                let message = userMessage(error)
                stages[app.id] = .failed
                record("\(app.name)：\(message)")
                let requiresLogin = error is AuthenticationNeeded
                do {
                    try updateApp(app.id) {
                        $0.lastError = message
                        if !requiresLogin {
                            $0.failedAttempts += 1
                            let delay = min(6 * 3600, 15 * 60 * pow(2, Double($0.failedAttempts - 1)))
                            $0.nextAttemptAt = Date().addingTimeInterval(delay)
                        }
                    }
                } catch {
                    startupError = "无法保存续签状态：\(error.localizedDescription)"
                    return
                }
                if requiresLogin { needsLogin = true; return }
            }
        }
    }

    func setAutomatic(_ enabled: Bool, appID: UUID) {
        guard !isBusy else { return }
        do { try updateApp(appID) { $0.autoRefresh = enabled } }
        catch { notice = userMessage(error) }
    }

    func saveUpdateSource(_ input: String, pattern: String, enabled: Bool, appID: UUID) throws {
        guard !isCheckingUpdates, !isLoggingIn, startupError == nil else {
            throw ReSignError("请等待当前更新检查完成后再保存。")
        }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let source: AppUpdateSource?
        if text.isEmpty { source = nil }
        else { source = try IPAUpdateService.source(from: text, assetPattern: pattern.trimmingCharacters(in: .whitespacesAndNewlines)) }
        try updateApp(appID) {
            $0.updateSource = source
            $0.automaticUpdates = enabled
            $0.lastUpdateCheck = nil
            $0.lastUpdateError = nil
            $0.lastResolvedRelease = nil
        }
        if let source { record("已保存更新来源：\(source.title)") }
        else { record("已清除更新来源。") }
        Task { await checkForUpdates(appID: appID) }
    }

    func checkForUpdates(appID: UUID? = nil, force: Bool = false) async {
        guard !isBusy, !isScanning, !isLoggingIn, startupError == nil, let store else { return }
        let candidates = library.apps.filter {
            (appID == nil || $0.id == appID) && $0.updateSource != nil
                && $0.previousIPAFilename == nil
                && (force || $0.automaticUpdates != false)
                && (force || Date().timeIntervalSince($0.lastUpdateCheck ?? .distantPast) >= 3600)
        }
        guard !candidates.isEmpty else { return }
        do {
            isBusy = true
            isCheckingUpdates = true
            defer {
                isCheckingUpdates = false
                isBusy = false
            }
            for candidate in candidates {
                guard let app = library.apps.first(where: { $0.id == candidate.id }), let source = app.updateSource else { continue }
                // Keep one rollback copy until installation succeeds; do not stack pending updates.
                guard app.previousIPAFilename == nil else { continue }
                let cached = store.ipaDirectory.appendingPathComponent(UUID().uuidString + ".ipa")
                let work = store.workDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                var committed = false
                defer {
                    removeTemporary(work)
                    if !committed { removeTemporary(cached) }
                }
                do {
                    try updateApp(app.id) { $0.lastUpdateCheck = Date() }
                    let osVersion = connected.first { $0.udid == app.deviceID }?.osVersion
                        ?? library.devices.first { $0.id == app.deviceID }?.osVersion
                    let token: String?
                    if source.kind == .github { token = try vault.read(String.self, key: "github-update-token") }
                    else { token = nil }
                    let release = try await IPAUpdateService.release(for: source, bundleID: app.originalBundleID,
                                                                     osVersion: osVersion, githubToken: token)
                    if !force, release.identifier == app.lastResolvedRelease {
                        try updateApp(app.id) { $0.lastUpdateError = nil }
                        continue
                    }
                    record("检查更新：\(app.name)")
                    try await IPAUpdateService.download(release, to: cached)
                    let info = try await Task.detached(priority: .utility) {
                        try IPAUpdateService.inspectUpdate(cached, into: work, release: release, app: app, osVersion: osVersion)
                    }.value
                    guard IPAUpdateService.isNewer(version: info.version, build: info.buildVersion, than: app) else {
                        try updateApp(app.id) {
                            $0.lastResolvedRelease = release.identifier
                            $0.lastUpdateError = nil
                        }
                        if force { record("\(app.name) 没有更高版本的 IPA。") }
                        continue
                    }
                    try updateApp(app.id) {
                        $0.previousIPAFilename = app.ipaFilename
                        $0.ipaFilename = cached.lastPathComponent
                        $0.name = info.name
                        $0.version = info.version
                        $0.buildVersion = info.buildVersion
                        $0.pendingInstall = true
                        $0.lastError = nil
                        $0.failedAttempts = 0
                        $0.nextAttemptAt = nil
                        $0.lastResolvedRelease = release.identifier
                        $0.lastUpdateError = nil
                    }
                    committed = true
                    stages[app.id] = .waiting
                    appIcons[app.id] = nil
                    if let updated = library.apps.first(where: { $0.id == app.id }) { await loadAppIcon(for: updated) }
                    record("已下载更新：\(info.name) \(info.version)，等待设备连接并安装。")
                } catch {
                    let message = userMessage(error)
                    record("\(app.name) 更新检查失败：\(message)")
                    do { try updateApp(app.id) { $0.lastUpdateError = message } }
                    catch { startupError = "无法保存更新状态：\(userMessage(error))"; break }
                }
            }
        }
        // A failed update request must not prevent renewal with the existing source IPA.
        await refresh()
    }

    func restorePreviousIPA(appID: UUID) async {
        guard !isBusy, !isScanning, !isLoggingIn, let store,
              let app = library.apps.first(where: { $0.id == appID }), let previous = app.previousIPAFilename else { return }
        isBusy = true
        defer { isBusy = false }
        let work = store.workDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { removeTemporary(work) }
        do {
            var old = app
            old.ipaFilename = previous
            let source = try store.sourceURL(for: old)
            let info = try await Task.detached(priority: .utility) {
                try IPAService.inspect(IPAService.extract(source, into: work))
            }.value
            guard info.bundleID == app.originalBundleID else { throw ReSignError("上一份 IPA 的应用身份不一致。") }
            try updateApp(app.id) {
                $0.ipaFilename = previous
                $0.previousIPAFilename = nil
                $0.name = info.name
                $0.version = info.version
                $0.buildVersion = info.buildVersion
                $0.pendingInstall = true
                $0.failedAttempts = 0
                $0.nextAttemptAt = nil
                $0.lastError = nil
                $0.automaticUpdates = false
            }
            removeCachedIPA(app.ipaFilename, store: store)
            stages[app.id] = .waiting
            appIcons[app.id] = nil
            await loadAppIcon(for: old)
            record("已恢复 \(info.name) 的上一份 IPA，并暂停自动更新；可点击立即续签安装。")
        } catch { notice = userMessage(error) }
    }

    private func removeCachedIPA(_ filename: String, store: LibraryStore) {
        guard filename == URL(fileURLWithPath: filename).lastPathComponent, filename.hasSuffix(".ipa") else { return }
        removeTemporary(store.ipaDirectory.appendingPathComponent(filename))
        removeTemporary(store.root.appendingPathComponent("Icons").appendingPathComponent(String(filename.dropLast(4)) + ".png"))
    }

    func forgetApp(_ app: ManagedApp) {
        guard !isBusy, let store else { return }
        do {
            let url = try store.sourceURL(for: app)
            let iconURL = try store.iconURL(for: app)
            let obsoleteGuests = library.containerGuests.filter { $0.hostAppID == app.id }
            var updated = library
            updated.apps.removeAll { $0.id == app.id }
            updated.containerGuests.removeAll { $0.hostAppID == app.id }
            try commit(updated)
            stages[app.id] = nil
            appIcons[app.id] = nil
            containerReadOnlyReasons[app.id] = nil
            for guest in obsoleteGuests {
                containerGuestIcons[guest.id] = nil
                removeTemporary(store.guestIconURL(for: guest))
                if let filename = guest.ipaFilename { removeCachedIPA(filename, store: store) }
                if let previous = guest.previousIPAFilename { removeCachedIPA(previous, store: store) }
            }
            removeTemporary(url)
            removeTemporary(iconURL)
            if let previous = app.previousIPAFilename { removeCachedIPA(previous, store: store) }
            record("已停止托管：\(app.name)，设备上的应用仍保留。")
        } catch { notice = userMessage(error) }
    }

    // MARK: - LiveContainer Companion Management

    func exportHostCertificate(host: ManagedApp, password: String) async throws -> Data {
        guard let signing else { throw ReSignError("签名服务尚未初始化。") }
        let data = try await signing.exportCertificateP12(teamID: host.teamID, password: password)
        record("已导出 JIT-less 签名证书（.p12），请导入 LiveContainer 使用。")
        return data
    }

    func refreshContainerGuests(hostID: UUID) async {
        guard !isBusy, !isScanning, !isLoggingIn, startupError == nil, let store,
            let host = library.apps.first(where: { $0.id == hostID && $0.isContainerHost })
        else { return }
        guard let device = connected.first(where: { $0.udid == host.deviceID && $0.trusted }) else {
            notice = "请先连接并信任目标设备，再刷新 LiveContainer 容器应用列表。"
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let result = try await liveContainer.probe(
                device: device, hostBundleID: host.bundleID, workRoot: store.workDirectory)
            switch result {
            case .readOnly(let reason):
                containerReadOnlyReasons[host.id] = reason
                record("\(host.name) 容器已切换为只读：\(reason)")
            case .ready(let snapshots):
                containerReadOnlyReasons[host.id] = nil
                var updated = library
                var matchedIDs: Set<UUID> = []
                for snap in snapshots {
                    if let index = updated.containerGuests.firstIndex(where: {
                        $0.hostAppID == host.id && $0.folderName == snap.folderName
                    }) {
                        matchedIDs.insert(updated.containerGuests[index].id)
                        updated.containerGuests[index].name = snap.name
                        updated.containerGuests[index].version = snap.version
                        updated.containerGuests[index].buildVersion = snap.buildVersion
                        updated.containerGuests[index].originalBundleID = snap.originalBundleID
                        updated.containerGuests[index].dataUUID = snap.dataUUID
                        updated.containerGuests[index].patchRevision = snap.patchRevision
                        updated.containerGuests[index].signID = snap.signID
                    } else {
                        let guest = ContainerGuestApp(
                            deviceID: host.deviceID,
                            hostAppID: host.id,
                            folderName: snap.folderName,
                            name: snap.name,
                            version: snap.version,
                            buildVersion: snap.buildVersion,
                            originalBundleID: snap.originalBundleID,
                            dataUUID: snap.dataUUID,
                            patchRevision: snap.patchRevision,
                            signID: snap.signID)
                        matchedIDs.insert(guest.id)
                        updated.containerGuests.append(guest)
                    }
                }
                // Drop records removed externally on device only when they have no cached IPA or update source.
                updated.containerGuests.removeAll { guest in
                    guest.hostAppID == host.id && !matchedIDs.contains(guest.id)
                        && guest.ipaFilename == nil && guest.updateSource == nil
                }
                try commit(updated)
                for guest in library.containerGuests where guest.hostAppID == host.id
                    && containerGuestIcons[guest.id] == nil
                {
                    let cache = store.guestIconURL(for: guest)
                    if let cached = try? Data(contentsOf: cache), let image = NSImage(data: cached) {
                        containerGuestIcons[guest.id] = image
                        continue
                    }
                    if let iconData = try? await liveContainer.fetchGuestIcon(
                        device: device, hostBundleID: host.bundleID,
                        folderName: guest.folderName, workRoot: store.workDirectory),
                        let image = NSImage(data: iconData)
                    {
                        containerGuestIcons[guest.id] = image
                        try? iconData.write(to: cache, options: .atomic)
                    }
                }
                record("已刷新 \(host.name) 容器：共识别 \(snapshots.count) 个客体应用。")
            }
        } catch {
            let message = userMessage(error)
            containerReadOnlyReasons[host.id] = message
            record("刷新 \(host.name) 容器失败：\(message)")
        }
    }

    func importContainerGuestIPA(_ url: URL, hostID: UUID) async {
        guard startupError == nil, let store,
            let host = library.apps.first(where: { $0.id == hostID && $0.isContainerHost })
        else { return }
        guard !isBusy, !isScanning, !isLoggingIn else {
            notice = "当前正在执行扫描、登录或其他任务，请稍后再导入客体 IPA。"
            return
        }
        guard let device = connected.first(where: { $0.udid == host.deviceID && $0.trusted }) else {
            notice = "请先连接并信任目标设备，再导入客体 IPA 到 LiveContainer。"
            return
        }
        guard containerReadOnlyReasons[host.id] == nil else {
            notice = "容器当前处于只读保护状态，请先刷新并确认宿主状态正常。"
            return
        }
        isBusy = true
        defer { isBusy = false }

        let filename = "\(UUID().uuidString).ipa"
        let cached = store.ipaDirectory.appendingPathComponent(filename)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }

        let inspectionWork = store.workDirectory.appendingPathComponent("lc-import-\(UUID().uuidString)", isDirectory: true)
        defer { removeTemporary(inspectionWork) }

        do {
            try FileManager.default.copyItem(at: url, to: cached)
            let (info, discovery, discoveryError) = try await Task.detached(priority: .userInitiated) {
                let extracted = try IPAService.extract(cached, into: inspectionWork)
                let info = try IPAService.inspect(extracted)
                do { return (info, try IPAUpdateService.discover(in: extracted), String?.none) }
                catch { return (info, IPAUpdateDiscovery(source: nil, candidates: []), error.localizedDescription) }
            }.value

            let existing = library.containerGuests.first(where: {
                $0.hostAppID == host.id && $0.originalBundleID == info.bundleID
            })
            let isUpgrade = existing != nil
            record("\(isUpgrade ? "正在容器内覆盖升级" : "正在容器内安装")：\(info.name) \(info.version)")
            let snapshot = try await liveContainer.installOrReplace(
                device: device, hostBundleID: host.bundleID,
                ipaURL: cached,
                targetFolderName: existing?.folderName,
                isUpgrade: isUpgrade,
                workRoot: store.workDirectory,
                expectedOriginalBundleID: existing?.originalBundleID)

            var updated = library
            var previousToRemove: String?
            let guestID: UUID
            if let existing, let index = updated.containerGuests.firstIndex(where: { $0.id == existing.id }) {
                previousToRemove = updated.containerGuests[index].previousIPAFilename
                updated.containerGuests[index].previousIPAFilename = updated.containerGuests[index].ipaFilename
                updated.containerGuests[index].ipaFilename = filename
                updated.containerGuests[index].name = snapshot.name
                updated.containerGuests[index].version = snapshot.version
                updated.containerGuests[index].buildVersion = snapshot.buildVersion
                updated.containerGuests[index].dataUUID = snapshot.dataUUID
                updated.containerGuests[index].patchRevision = nil
                updated.containerGuests[index].signID = nil
                updated.containerGuests[index].pendingPush = false
                updated.containerGuests[index].lastPushedAt = Date()
                updated.containerGuests[index].lastError = nil
                updated.containerGuests[index].updateCandidates = discovery.candidates
                if updated.containerGuests[index].updateSource == nil {
                    updated.containerGuests[index].updateSource = discovery.source
                }
                updated.containerGuests[index].lastResolvedRelease = nil
                updated.containerGuests[index].lastUpdateCheck = nil
                updated.containerGuests[index].lastUpdateError = discoveryError
                guestID = existing.id
            } else {
                let guest = ContainerGuestApp(
                    deviceID: host.deviceID,
                    hostAppID: host.id,
                    folderName: snapshot.folderName,
                    name: snapshot.name,
                    version: snapshot.version,
                    buildVersion: snapshot.buildVersion,
                    originalBundleID: snapshot.originalBundleID,
                    dataUUID: snapshot.dataUUID,
                    ipaFilename: filename,
                    lastPushedAt: Date(),
                    updateSource: discovery.source,
                    updateCandidates: discovery.candidates,
                    lastUpdateError: discoveryError)
                updated.containerGuests.append(guest)
                guestID = guest.id
            }
            try commit(updated)
            if let previousToRemove, previousToRemove != filename {
                removeCachedIPA(previousToRemove, store: store)
            }
            if let iconData = try? await Task.detached(priority: .utility, operation: {
                try IPAIconService.extract(from: cached)
            }).value, let image = NSImage(data: iconData) {
                containerGuestIcons[guestID] = image
                if let guest = library.containerGuests.first(where: { $0.id == guestID }) {
                    try? iconData.write(to: store.guestIconURL(for: guest), options: .atomic)
                }
            }
            if let guest = library.containerGuests.first(where: { $0.id == guestID }),
                let source = guest.updateSource
            {
                record("已绑定容器应用更新来源：\(source.title)")
            }
            record("已在容器内\(isUpgrade ? "覆盖更新" : "安装")：\(snapshot.name) \(snapshot.version)。请在 iPhone 上重新打开 LiveContainer 完成首次启动签名（覆盖前请确认目标应用已关闭）。")
        } catch {
            removeTemporary(cached)
            let message = userMessage(error)
            record("容器应用操作失败：\(message)")
            notice = message
        }
    }

    func repushContainerGuest(guestID: UUID) async {
        guard !isBusy, !isScanning, !isLoggingIn, startupError == nil, let store,
            let guest = library.containerGuests.first(where: { $0.id == guestID }),
            let host = library.apps.first(where: { $0.id == guest.hostAppID }),
            let filename = guest.ipaFilename
        else { return }
        guard let device = connected.first(where: { $0.udid == host.deviceID && $0.trusted }) else {
            notice = "请先连接并信任目标设备。"
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let source = try store.ipaURL(filename: filename)
            let snapshot = try await liveContainer.installOrReplace(
                device: device, hostBundleID: host.bundleID,
                ipaURL: source,
                targetFolderName: guest.folderName,
                isUpgrade: true,
                workRoot: store.workDirectory,
                expectedOriginalBundleID: guest.originalBundleID)
            var updated = library
            if let index = updated.containerGuests.firstIndex(where: { $0.id == guestID }) {
                updated.containerGuests[index].name = snapshot.name
                updated.containerGuests[index].version = snapshot.version
                updated.containerGuests[index].buildVersion = snapshot.buildVersion
                updated.containerGuests[index].dataUUID = snapshot.dataUUID
                updated.containerGuests[index].patchRevision = nil
                updated.containerGuests[index].signID = nil
                updated.containerGuests[index].pendingPush = false
                updated.containerGuests[index].lastPushedAt = Date()
                updated.containerGuests[index].lastError = nil
            }
            try commit(updated)
            record("已重推容器应用：\(snapshot.name) \(snapshot.version)。请在 iPhone 上打开 LiveContainer 完成签名。")
        } catch {
            let message = userMessage(error)
            var updated = library
            if let index = updated.containerGuests.firstIndex(where: { $0.id == guestID }) {
                updated.containerGuests[index].lastError = message
                try? commit(updated)
            }
            record("\(guest.name) 重推失败：\(message)")
            notice = message
        }
    }

    func restorePreviousGuestIPA(guestID: UUID) async {
        guard !isBusy, !isScanning, !isLoggingIn, startupError == nil, let store,
            let guest = library.containerGuests.first(where: { $0.id == guestID }),
            let host = library.apps.first(where: { $0.id == guest.hostAppID }),
            let previous = guest.previousIPAFilename
        else { return }
        guard let device = connected.first(where: { $0.udid == host.deviceID && $0.trusted }) else {
            notice = "请先连接并信任目标设备。"
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            let source = try store.ipaURL(filename: previous)
            let snapshot = try await liveContainer.installOrReplace(
                device: device, hostBundleID: host.bundleID,
                ipaURL: source,
                targetFolderName: guest.folderName,
                isUpgrade: true,
                workRoot: store.workDirectory,
                expectedOriginalBundleID: guest.originalBundleID)
            var updated = library
            let currentIPA = guest.ipaFilename
            if let index = updated.containerGuests.firstIndex(where: { $0.id == guestID }) {
                updated.containerGuests[index].ipaFilename = previous
                updated.containerGuests[index].previousIPAFilename = nil
                updated.containerGuests[index].name = snapshot.name
                updated.containerGuests[index].version = snapshot.version
                updated.containerGuests[index].buildVersion = snapshot.buildVersion
                updated.containerGuests[index].dataUUID = snapshot.dataUUID
                updated.containerGuests[index].lastPushedAt = Date()
                updated.containerGuests[index].lastError = nil
                updated.containerGuests[index].automaticUpdates = false
            }
            try commit(updated)
            if let currentIPA { removeCachedIPA(currentIPA, store: store) }
            record("已回滚容器应用：\(snapshot.name) \(snapshot.version)，并暂停自动更新。")
        } catch {
            let message = userMessage(error)
            record("\(guest.name) 回滚失败：\(message)")
            notice = message
        }
    }

    func uninstallContainerGuest(guestID: UUID, deleteData: Bool) async {
        guard !isBusy, !isScanning, !isLoggingIn, startupError == nil, let store,
            let guest = library.containerGuests.first(where: { $0.id == guestID }),
            let host = library.apps.first(where: { $0.id == guest.hostAppID })
        else { return }
        guard let device = connected.first(where: { $0.udid == host.deviceID && $0.trusted }) else {
            notice = "请先连接并信任目标设备。"
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            try await liveContainer.uninstall(
                device: device, hostBundleID: host.bundleID,
                folderName: guest.folderName, dataUUID: guest.dataUUID, deleteData: deleteData)
            var updated = library
            updated.containerGuests.removeAll { $0.id == guestID }
            try commit(updated)
            containerGuestIcons[guestID] = nil
            removeTemporary(store.guestIconURL(for: guest))
            if let ipa = guest.ipaFilename { removeCachedIPA(ipa, store: store) }
            if let prev = guest.previousIPAFilename { removeCachedIPA(prev, store: store) }
            record("已从容器卸载：\(guest.name)\(deleteData ? "（并清理数据容器）" : "（保留数据容器）")。")
        } catch {
            let message = userMessage(error)
            record("卸载 \(guest.name) 失败：\(message)")
            notice = message
        }
    }

    func backupContainerGuestData(guestID: UUID, to destination: URL) async {
        guard !isBusy, !isScanning, !isLoggingIn, startupError == nil,
            let guest = library.containerGuests.first(where: { $0.id == guestID }),
            let host = library.apps.first(where: { $0.id == guest.hostAppID }),
            let dataUUID = guest.dataUUID, !dataUUID.isEmpty
        else {
            notice = "未找到该客体应用的数据容器 ID，无法备份。"
            return
        }
        guard let device = connected.first(where: { $0.udid == host.deviceID && $0.trusted }) else {
            notice = "请先连接并信任目标设备。"
            return
        }
        isBusy = true
        defer { isBusy = false }
        let target = destination.appendingPathComponent("\(guest.name)-\(dataUUID)", isDirectory: true)
        do {
            let skipped = try await liveContainer.backupData(
                device: device, hostBundleID: host.bundleID,
                dataUUID: dataUUID, to: target)
            if skipped > 0 {
                let message = "已备份「\(guest.name)」的数据容器至：\(target.lastPathComponent)（已跳过 \(skipped) 个符号链接或受系统保护的条目）"
                record(message)
                notice = message
            } else {
                record("已备份「\(guest.name)」的数据容器至：\(target.lastPathComponent)")
            }
        } catch {
            let message = userMessage(error)
            record("备份「\(guest.name)」数据失败：\(message)")
            notice = message
        }
    }

    func restoreContainerGuestData(guestID: UUID, from source: URL) async {
        guard !isBusy, !isScanning, !isLoggingIn, startupError == nil,
            let guest = library.containerGuests.first(where: { $0.id == guestID }),
            let host = library.apps.first(where: { $0.id == guest.hostAppID }),
            let dataUUID = guest.dataUUID, !dataUUID.isEmpty
        else {
            notice = "未找到该客体应用的数据容器 ID，无法恢复。"
            return
        }
        guard let device = connected.first(where: { $0.udid == host.deviceID && $0.trusted }) else {
            notice = "请先连接并信任目标设备。"
            return
        }
        isBusy = true
        defer { isBusy = false }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        do {
            try await liveContainer.restoreData(
                device: device, hostBundleID: host.bundleID,
                dataUUID: dataUUID, from: source)
            record("已恢复「\(guest.name)」的数据容器（来自 \(source.lastPathComponent)）。请在 iPhone 上重新打开 LiveContainer 与目标应用。")
        } catch {
            let message = userMessage(error)
            record("恢复「\(guest.name)」数据失败：\(message)")
            notice = message
        }
    }

    func saveGuestUpdateSource(_ input: String, pattern: String, enabled: Bool, guestID: UUID) throws {
        guard !isCheckingUpdates, !isLoggingIn, startupError == nil else {
            throw ReSignError("请等待当前更新检查完成后再保存。")
        }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let source: AppUpdateSource?
        if text.isEmpty { source = nil }
        else { source = try IPAUpdateService.source(from: text, assetPattern: pattern.trimmingCharacters(in: .whitespacesAndNewlines)) }
        try updateGuest(guestID) {
            $0.updateSource = source
            $0.automaticUpdates = enabled
            $0.lastUpdateCheck = nil
            $0.lastUpdateError = nil
            $0.lastResolvedRelease = nil
        }
        if let source { record("已保存容器应用更新来源：\(source.title)") }
        else { record("已清除容器应用更新来源。") }
        Task { await checkForGuestUpdates(guestID: guestID) }
    }

    func checkForGuestUpdates(guestID: UUID? = nil, force: Bool = false) async {
        guard !isBusy, !isScanning, !isLoggingIn, startupError == nil, let store else { return }
        let candidates = library.containerGuests.filter {
            (guestID == nil || $0.id == guestID) && $0.updateSource != nil
                && !($0.pendingPush && $0.previousIPAFilename != nil)
                && (force || $0.automaticUpdates != false)
                && (force || Date().timeIntervalSince($0.lastUpdateCheck ?? .distantPast) >= 3600)
        }
        guard !candidates.isEmpty else { return }
        do {
            isBusy = true
            isCheckingUpdates = true
            defer {
                isCheckingUpdates = false
                isBusy = false
            }
            for candidate in candidates {
                guard let guest = library.containerGuests.first(where: { $0.id == candidate.id }),
                    let source = guest.updateSource
                else { continue }
                guard !(guest.pendingPush && guest.previousIPAFilename != nil) else { continue }
                let cached = store.ipaDirectory.appendingPathComponent(UUID().uuidString + ".ipa")
                let work = store.workDirectory.appendingPathComponent("lc-upd-\(UUID().uuidString)", isDirectory: true)
                var committed = false
                defer {
                    removeTemporary(work)
                    if !committed { removeTemporary(cached) }
                }
                do {
                    try updateGuest(guest.id) { $0.lastUpdateCheck = Date() }
                    let osVersion = connected.first { $0.udid == guest.deviceID }?.osVersion
                        ?? library.devices.first { $0.id == guest.deviceID }?.osVersion
                    let token: String?
                    if source.kind == .github { token = try vault.read(String.self, key: "github-update-token") }
                    else { token = nil }
                    let release = try await IPAUpdateService.release(
                        for: source, bundleID: guest.originalBundleID,
                        osVersion: osVersion, githubToken: token)
                    if !force, release.identifier == guest.lastResolvedRelease {
                        try updateGuest(guest.id) { $0.lastUpdateError = nil }
                        continue
                    }
                    record("检查容器应用更新：\(guest.name)")
                    try await IPAUpdateService.download(release, to: cached)
                    let info = try await Task.detached(priority: .utility) {
                        try IPAUpdateService.inspectUpdate(
                            cached, into: work, release: release,
                            originalBundleID: guest.originalBundleID, osVersion: osVersion)
                    }.value
                    guard IPAUpdateService.isNewer(
                        version: info.version, build: info.buildVersion,
                        thanVersion: guest.version, buildVersion: guest.buildVersion)
                    else {
                        try updateGuest(guest.id) {
                            $0.lastResolvedRelease = release.identifier
                            $0.lastUpdateError = nil
                        }
                        if force { record("\(guest.name) 没有更高版本的 IPA。") }
                        continue
                    }
                    let oldPrevious = guest.previousIPAFilename
                    try updateGuest(guest.id) {
                        $0.previousIPAFilename = guest.ipaFilename
                        $0.ipaFilename = cached.lastPathComponent
                        $0.name = info.name
                        $0.version = info.version
                        $0.buildVersion = info.buildVersion
                        $0.pendingPush = true
                        $0.lastError = nil
                        $0.lastResolvedRelease = release.identifier
                        $0.lastUpdateError = nil
                    }
                    committed = true
                    if let oldPrevious, oldPrevious != guest.ipaFilename {
                        removeCachedIPA(oldPrevious, store: store)
                    }
                    if let iconData = try? await Task.detached(priority: .utility, operation: {
                        try IPAIconService.extract(from: cached)
                    }).value, let image = NSImage(data: iconData) {
                        containerGuestIcons[guest.id] = image
                        try? iconData.write(to: store.guestIconURL(for: guest), options: .atomic)
                    }
                    record("已下载容器应用更新：\(info.name) \(info.version)，等待设备就绪后覆盖推送。")
                } catch {
                    let message = userMessage(error)
                    record("\(guest.name) 更新检查失败：\(message)")
                    do { try updateGuest(guest.id) { $0.lastUpdateError = message } }
                    catch { startupError = "无法保存更新状态：\(userMessage(error))"; break }
                }
            }
        }
        await pushPendingContainerGuests()
    }

    func pushPendingContainerGuests() async {
        guard !isBusy, !isScanning, !isLoggingIn, startupError == nil, let store else { return }
        let pending = library.containerGuests.filter { $0.pendingPush && $0.ipaFilename != nil }
        guard !pending.isEmpty else { return }
        isBusy = true
        defer { isBusy = false }
        for item in pending {
            guard let guest = library.containerGuests.first(where: { $0.id == item.id }),
                let host = library.apps.first(where: { $0.id == guest.hostAppID }),
                let filename = guest.ipaFilename,
                containerReadOnlyReasons[host.id] == nil,
                let device = connected.first(where: { $0.udid == host.deviceID && $0.trusted })
            else { continue }
            do {
                let source = try store.ipaURL(filename: filename)
                record("正在自动覆盖推送容器更新：\(guest.name) \(guest.version)")
                let snapshot = try await liveContainer.installOrReplace(
                    device: device, hostBundleID: host.bundleID,
                    ipaURL: source,
                    targetFolderName: guest.folderName,
                    isUpgrade: true,
                    workRoot: store.workDirectory,
                    expectedOriginalBundleID: guest.originalBundleID)
                try updateGuest(guest.id) {
                    $0.name = snapshot.name
                    $0.version = snapshot.version
                    $0.buildVersion = snapshot.buildVersion
                    $0.dataUUID = snapshot.dataUUID
                    $0.patchRevision = nil
                    $0.signID = nil
                    $0.pendingPush = false
                    $0.lastPushedAt = Date()
                    $0.lastError = nil
                }
                record("已自动覆盖容器应用更新：\(snapshot.name) \(snapshot.version)。请在 iPhone 上打开 LiveContainer 完成签名。")
            } catch {
                let message = userMessage(error)
                try? updateGuest(guest.id) { $0.lastError = message }
                record("\(guest.name) 自动覆盖推送失败：\(message)")
            }
        }
    }

    private func updateGuest(_ id: UUID, _ body: (inout ContainerGuestApp) -> Void) throws {
        var updated = library
        guard let index = updated.containerGuests.firstIndex(where: { $0.id == id }) else {
            throw ReSignError("找不到容器客体应用记录。")
        }
        body(&updated.containerGuests[index])
        try commit(updated)
    }

    func revealData() { if let store { NSWorkspace.shared.open(store.root) } }

    private func loadAppIcon(for app: ManagedApp) async {
        guard let store else { return }
        do {
            let source = try store.sourceURL(for: app)
            let cache = try store.iconURL(for: app)
            let data = try await Task.detached(priority: .utility) { () throws -> Data? in
                if let cached = try? Data(contentsOf: cache),
                   let source = CGImageSourceCreateWithData(cached as CFData, nil),
                   CGImageSourceGetCount(source) > 0 {
                    return cached
                }
                try? FileManager.default.removeItem(at: cache)
                return try IPAIconService.extract(from: source)
            }.value
            // Importing a replacement or forgetting an app can finish while extraction is running.
            guard library.apps.contains(where: { $0.id == app.id && $0.ipaFilename == app.ipaFilename }),
                  let data else { return }
            guard let image = NSImage(data: data) else { throw ReSignError("应用图标缓存无法解码。") }
            appIcons[app.id] = image
            if !FileManager.default.fileExists(atPath: cache.path) {
                try data.write(to: cache, options: .atomic)
            }
        } catch {
            record("\(app.name) 的图标读取失败：\(userMessage(error))")
        }
    }

    private func updateApp(_ id: UUID, _ body: (inout ManagedApp) -> Void) throws {
        var updated = library
        guard let index = updated.apps.firstIndex(where: { $0.id == id }) else { throw ReSignError("找不到托管应用记录。") }
        body(&updated.apps[index])
        try commit(updated)
    }

    private func commit(_ updated: Library) throws {
        guard let store, startupError == nil else { throw ReSignError("本地资料不可写。") }
        try store.save(updated)
        library = updated
    }

    private func setStage(_ stage: JobStage, for id: UUID) { stages[id] = stage }

    private func record(_ message: String) {
        FileHandle.standardError.write(Data("[ReSign] \(message)\n".utf8))
        activities.insert(Activity(message: message), at: 0)
        if activities.count > 100 { activities.removeLast(activities.count - 100) }
    }

    private func removeTemporary(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { record("清理本地文件失败：\(url.lastPathComponent)，\(error.localizedDescription)") }
    }

    private func userMessage(_ error: Error) -> String {
        if let server = error as? ServerError {
            switch server {
            case .badServerResponse(let reason, _): return "Apple 服务响应异常：\(reason)"
            case .invalidResponseFormat: return "Apple 服务返回了无法解析的数据。"
            case .missingKey(let key, _): return "Apple 服务响应缺少字段：\(key)"
            case .underlyingError(-80045, _):
                return "Apple 拒绝了登录请求（-80045）。请检查账号凭据和 Anisette 服务配置。"
            case .underlyingError(let code, let message): return "\(message)（\(code)）"
            }
        }
        return error.localizedDescription
    }
}
