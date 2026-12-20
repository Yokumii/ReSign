import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    private enum IPAImportTarget {
        case standalone
        case containerGuest(hostID: UUID)
    }

    @State private var showingImporter = false
    @State private var pendingImportTarget: IPAImportTarget?
    @State private var guestPendingUninstall: ContainerGuestApp?
    @State private var deleteGuestDataOnUninstall = false
    @State private var networkDevice: RememberedDevice?

    private var palette: ThemePalette { ThemePalette(colorScheme: colorScheme) }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 230, ideal: 256, max: 300)
        } detail: {
            detail
        }
        .sheet(isPresented: $model.showLogin, onDismiss: { model.cancelLogin() }) {
            LoginView(model: model)
                .preferredColorScheme(model.effectiveAppearance.colorScheme)
        }
        .sheet(item: $networkDevice) { device in
            NetworkConnectionView(model: model, device: device)
                .preferredColorScheme(model.effectiveAppearance.colorScheme)
        }
        .sheet(isPresented: $model.showSettings) {
            SettingsView(model: model)
                .preferredColorScheme(model.effectiveAppearance.colorScheme)
        }
        .sheet(isPresented: Binding(get: { model.updateSourceAppID != nil },
                                    set: { if !$0 { model.updateSourceAppID = nil } })) {
            if let app = model.library.apps.first(where: { $0.id == model.updateSourceAppID }) {
                UpdateSourceView(model: model, app: app)
                    .preferredColorScheme(model.effectiveAppearance.colorScheme)
            }
        }
        .sheet(isPresented: Binding(get: { model.updateSourceGuestID != nil },
                                    set: { if !$0 { model.updateSourceGuestID = nil } })) {
            if let guest = model.library.containerGuests.first(where: { $0.id == model.updateSourceGuestID }) {
                UpdateSourceView(model: model, guest: guest)
                    .preferredColorScheme(model.effectiveAppearance.colorScheme)
            }
        }
        .sheet(item: $model.exportCertificateHost) { host in
            ExportCertificateView(model: model, host: host)
                .preferredColorScheme(model.effectiveAppearance.colorScheme)
        }
        .sheet(item: $guestPendingUninstall) { guest in
            UninstallGuestSheet(
                guest: guest,
                deleteData: $deleteGuestDataOnUninstall,
                onConfirm: {
                    let removeData = deleteGuestDataOnUninstall
                    guestPendingUninstall = nil
                    deleteGuestDataOnUninstall = false
                    Task { await model.uninstallContainerGuest(guestID: guest.id, deleteData: removeData) }
                },
                onCancel: {
                    guestPendingUninstall = nil
                    deleteGuestDataOnUninstall = false
                })
                .preferredColorScheme(model.effectiveAppearance.colorScheme)
        }
        .alert("ReSign", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("知道了", role: .cancel) { model.notice = nil }
        } message: { Text(model.notice ?? "") }
        .fileImporter(isPresented: $showingImporter,
                      allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data]) { result in
            let target = pendingImportTarget ?? .standalone
            pendingImportTarget = nil
            switch result {
            case .success(let url):
                switch target {
                case .standalone:
                    Task { await model.importIPA(url) }
                case .containerGuest(let hostID):
                    Task { await model.importContainerGuestIPA(url, hostID: hostID) }
                }
            case .failure(let error):
                model.notice = error.localizedDescription
            }
        }
    }

    private var sidebar: some View {
        List(selection: $model.selectedDeviceID) {
            Section("设备") {
                if model.library.devices.isEmpty {
                    Label("连接设备后将显示在此处", systemImage: "iphone.radiowaves.left.and.right")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ForEach(model.library.devices) { device in
                        let current = model.connected.first { $0.udid == device.id }
                        DeviceSidebarRow(device: device, current: current)
                            .tag(device.id)
                            .contextMenu {
                                Button("通过 IP 连接…") { networkDevice = device }
                                    .disabled(model.isBusy || model.isScanning)
                            }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .safeAreaBar(edge: .bottom) {
            sidebarAccountBar
        }
    }

    private var sidebarAccountBar: some View {
        Button {
            model.showLogin = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: accountSymbol)
                    .font(.title3)
                    .foregroundStyle(accountAccentColor)
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.account?.team.name ?? "登录 Apple 账号")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(accountSubtitle)
                        .font(.caption)
                        .foregroundStyle(model.account != nil && !model.accountReady ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .disabled(model.isBusy || model.startupError != nil)
        .opacity(model.isBusy || model.startupError != nil ? 0.55 : 1)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var detail: some View {
        Group {
            if let error = model.startupError {
                ContentUnavailableView("无法加载资料", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        statusBanners
                        appList
                        containerSection
                        activityList
                    }
                    .padding(.horizontal, 26)
                    .padding(.vertical, 22)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
            }
        }
        .navigationTitle(detailTitle)
        .navigationSubtitle(detailSubtitle)
        .toolbar {
            ToolbarItemGroup {
                Button { Task { await model.scanDevices() } } label: {
                    Label("扫描设备", systemImage: "arrow.clockwise")
                }
                .disabled(model.isBusy || model.isScanning || model.startupError != nil)
                .help("扫描 USB 与局域网设备")

                Button {
                    networkDevice = model.library.devices.first { $0.id == model.selectedDeviceID }
                } label: {
                    Label("通过 IP 连接", systemImage: "network")
                }
                .disabled(model.selectedDeviceID == nil || model.isBusy || model.isScanning || model.startupError != nil)
                .help("配置当前设备的局域网 IP 直连")

                Button { model.showSettings = true } label: {
                    Label("设置", systemImage: "gearshape")
                }
                .disabled(model.isBusy || model.isLoggingIn)
                .help("打开应用设置")
            }

            ToolbarSpacer(.fixed)

            ToolbarItem(placement: .primaryAction) {
                Button {
                    pendingImportTarget = .standalone
                    showingImporter = true
                } label: {
                    Label("导入 IPA", systemImage: "plus")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.glassProminent)
                .disabled(model.isBusy || model.isScanning || model.isLoggingIn || model.startupError != nil)
            }
        }
    }

    @ViewBuilder
    private var statusBanners: some View {
        if let error = model.discoveryError {
            StatusBanner(text: error, symbol: "cable.connector", tint: .orange)
        }
        if let device = model.selectedDevice, !device.trusted {
            StatusBanner(text: device.connectionError ?? "请解锁设备并信任这台 Mac。", symbol: "lock.iphone", tint: .orange)
        }
        if model.needsLogin {
            StatusBanner(
                text: "账号需要重新登录，完成后将继续等待中的续签任务。",
                symbol: "person.crop.circle.badge.exclamationmark",
                tint: .orange,
                actionTitle: "重新登录",
                actionDisabled: model.isBusy || model.startupError != nil
            ) {
                model.showLogin = true
            }
        }
    }

    @ViewBuilder
    private var appList: some View {
        if model.visibleApps.isEmpty {
            ContentUnavailableView {
                Label("还没有托管应用", systemImage: "square.stack.3d.up")
            } description: {
                Text("通过 USB 或局域网连接设备并登录账号，导入 IPA 后即可自动续签。局域网连接需先通过 USB 信任 Mac，并在 Finder 中开启“接入 Wi-Fi 时显示此设备”。")
            } actions: {
                Button {
                    pendingImportTarget = .standalone
                    showingImporter = true
                } label: {
                    Label("导入 IPA", systemImage: "plus")
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .disabled(model.isBusy || model.isScanning || model.isLoggingIn || model.startupError != nil)
            }
            .frame(maxWidth: .infinity, minHeight: 260)
        } else {
            VStack(spacing: 14) {
                ForEach(model.visibleApps) { app in
                    AppCard(app: app, stage: model.stages[app.id], model: model)
                }
            }
        }
    }

    @ViewBuilder
    private var containerSection: some View {
        let hosts = model.visibleContainerHosts
        if !hosts.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(hosts) { host in
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            Text("LiveContainer 容器 · \(host.name)")
                                .font(.headline)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 8)
                            GlassEffectContainer(spacing: 0) {
                                HStack(spacing: 8) {
                                    Button("导出证书…") {
                                        model.exportCertificateHost = host
                                    }
                                    .buttonStyle(.glass)
                                    .buttonBorderShape(.capsule)
                                    .controlSize(.small)
                                    .disabled(model.isBusy || model.isLoggingIn)

                                    Button("刷新列表") {
                                        Task { await model.refreshContainerGuests(hostID: host.id) }
                                    }
                                    .buttonStyle(.glass)
                                    .buttonBorderShape(.capsule)
                                    .controlSize(.small)
                                    .disabled(model.isBusy || model.isScanning || model.isLoggingIn)

                                    Button("导入客体 IPA…") {
                                        pendingImportTarget = .containerGuest(hostID: host.id)
                                        showingImporter = true
                                    }
                                    .buttonStyle(.glassProminent)
                                    .buttonBorderShape(.capsule)
                                    .controlSize(.small)
                                    .disabled(
                                        model.isBusy || model.isScanning || model.isLoggingIn
                                            || model.containerReadOnlyReasons[host.id] != nil)
                                }
                            }
                        }

                        if let reason = model.containerReadOnlyReasons[host.id] {
                            StatusBanner(text: reason, symbol: "exclamationmark.triangle", tint: .orange)
                        }

                        let guests = model.containerGuests(for: host)
                        if guests.isEmpty {
                            Text("点击“刷新列表”读取容器内已安装的客体应用，或点击“导入客体 IPA…”通过全自动覆盖安装。更新前请在手机上关闭目标应用。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(16)
                                .themedCardSurface(cornerRadius: 16, palette: palette)
                        } else {
                            VStack(spacing: 12) {
                                ForEach(guests) { guest in
                                    ContainerGuestCard(
                                        guest: guest,
                                        model: model,
                                        onBackup: { selectBackupFolder(for: guest) },
                                        onRestoreData: { selectRestoreFolder(for: guest) },
                                        onUninstall: {
                                            deleteGuestDataOnUninstall = false
                                            guestPendingUninstall = guest
                                        })
                                }
                            }
                        }
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    private func selectBackupFolder(for guest: ContainerGuestApp) {
        let panel = NSOpenPanel()
        panel.title = "选择“\(guest.name)”数据备份目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task { await model.backupContainerGuestData(guestID: guest.id, to: destination) }
    }

    private func selectRestoreFolder(for guest: ContainerGuestApp) {
        let panel = NSOpenPanel()
        panel.title = "选择“\(guest.name)”的数据备份文件夹以恢复"
        panel.message = "恢复将覆盖设备上的当前数据，操作前请先在 iPhone 上关闭目标应用。"
        panel.prompt = "恢复"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let source = panel.url else { return }
        let confirmation = NSAlert()
        confirmation.messageText = "确认恢复“\(guest.name)”的数据容器？"
        confirmation.informativeText = "将用“\(source.lastPathComponent)”中的文件写入覆盖设备上的当前数据容器（保留备份中未包含的系统保护条目）。请确认手机上的目标应用已完全关闭。"
        confirmation.alertStyle = .warning
        confirmation.addButton(withTitle: "确认恢复")
        confirmation.addButton(withTitle: "取消")
        guard confirmation.runModal() == .alertFirstButtonReturn else { return }
        Task { await model.restoreContainerGuestData(guestID: guest.id, from: source) }
    }

    private var activityList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("最近活动").font(.headline)
                if !model.activities.isEmpty {
                    Text("\(min(model.activities.count, 15))")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(palette.pillBackground, in: Capsule())
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                if model.activities.isEmpty {
                    Text("设备接入、安装与续签结果会显示在这里。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                } else {
                    let recent = Array(model.activities.prefix(15))
                    ForEach(Array(recent.enumerated()), id: \.element.id) { index, activity in
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            Text(activity.date, style: .time)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 68, alignment: .leading)
                            Text(activity.message)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        if index < recent.count - 1 {
                            Divider().padding(.leading, 16)
                        }
                    }
                }
            }
            .themedCardSurface(cornerRadius: 16, palette: palette)
        }
        .padding(.top, 6)
    }

    private var detailTitle: String {
        if let selectedID = model.selectedDeviceID,
           let device = model.library.devices.first(where: { $0.id == selectedID }) {
            return device.name
        }
        return "应用续签"
    }

    private var detailSubtitle: String {
        if model.isBusy { return "正在处理应用任务…" }
        if model.isScanning { return "正在扫描设备…" }
        return "自动检查软件更新，并处理临近到期的应用。"
    }

    private var accountSymbol: String {
        guard model.account != nil else { return "person.crop.circle" }
        return model.accountReady ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.exclamationmark"
    }

    private var accountAccentColor: Color {
        guard model.account != nil else { return .accentColor }
        return model.accountReady ? .accentColor : .orange
    }

    private var accountSubtitle: String {
        guard model.account != nil else { return "登录后导入并自动续签" }
        return model.accountReady ? "账号已就绪" : "需要重新登录"
    }
}

private struct DeviceSidebarRow: View {
    let device: RememberedDevice
    let current: ConnectedDevice?
    @Environment(\.colorScheme) private var colorScheme

    private var palette: ThemePalette { ThemePalette(colorScheme: colorScheme) }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: deviceSymbol)
                .font(.title3)
                .foregroundStyle(current?.trusted == true ? Color.accentColor : Color.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                    .font(.body)
                    .lineLimit(1)
                Text(current?.connectionStatus ?? "未连接")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
        }
        .padding(.vertical, 4)
    }

    private var deviceSymbol: String {
        device.name.localizedCaseInsensitiveContains("ipad") ? "ipad" : "iphone"
    }

    private var statusColor: Color {
        guard let current else { return palette.offlineIndicator }
        return current.trusted ? .green : .orange
    }
}

private struct StatusBanner: View {
    let text: String
    let symbol: String
    let tint: Color
    var actionTitle: String? = nil
    var actionDisabled = false
    var action: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    private var palette: ThemePalette { ThemePalette(colorScheme: colorScheme) }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .disabled(actionDisabled)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(palette.bannerBackground(tint), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(palette.bannerBorder(tint), lineWidth: 0.5))
    }
}

private struct AppCard: View {
    let app: ManagedApp
    let stage: JobStage?
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    private var palette: ThemePalette { ThemePalette(colorScheme: colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                appIcon
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(app.name)
                            .font(.headline)
                        if app.isContainerHost {
                            Text("容器宿主")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(palette.badgeBackground(.accentColor), in: Capsule())
                        }
                    }
                    Text("版本 \(app.version) · \(deviceName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(app.bundleID)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 4) {
                    stageBadge
                    if let expiry = app.expiresAt {
                        Text(expiry <= Date() ? "已到期" : "\(expiry.formatted(.relative(presentation: .numeric)))到期")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(expiry <= Date() ? .orange : .primary)
                        Text(expiry, format: .dateTime.month().day().hour().minute())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let error = app.lastError {
                VStack(alignment: .leading, spacing: 4) {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                    if app.failedAttempts >= 5 {
                        Text("连续失败已暂停自动重试；处理原因后点击“立即续签”。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if let next = app.nextAttemptAt {
                        Text("下次重试：\(next.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .themedWarningSurface(cornerRadius: 10, palette: palette)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if let source = app.updateSource {
                        Label(app.automaticUpdates == false ? "自动更新已暂停" : "每小时检查更新", systemImage: "arrow.down.circle")
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(source.title)
                            .foregroundStyle(palette.subtlePrimaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Label("未绑定更新来源", systemImage: "link")
                    }
                }
                if let checked = app.lastUpdateCheck {
                    Text("上次检查：\(checked.formatted(date: .abbreviated, time: .shortened))")
                }
                if app.pendingInstall, app.previousIPAFilename != nil {
                    Text("新版 IPA 已就绪，等待覆盖安装。")
                        .foregroundStyle(Color.accentColor)
                }
                if let error = app.lastUpdateError {
                    Text("软件更新：\(error)")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(alignment: .center, spacing: 12) {
                Toggle("自动续签", isOn: Binding(get: { app.autoRefresh }, set: { model.setAutomatic($0, appID: app.id) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(model.isBusy || model.isLoggingIn)
                Spacer(minLength: 8)
                GlassEffectContainer(spacing: 0) {
                    HStack(alignment: .center, spacing: 8) {
                        Button(app.updateSource == nil ? "填写更新来源…" : "更新来源…") {
                            model.updateSourceAppID = app.id
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .disabled(model.isCheckingUpdates || model.isLoggingIn)

                        Button("立即续签") {
                            Task { await model.refresh(appID: app.id, force: true) }
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .disabled(model.isBusy || model.isScanning || model.isLoggingIn)

                        Menu {
                            Button("检查软件更新") {
                                Task { await model.checkForUpdates(appID: app.id, force: true) }
                            }
                            .disabled(app.updateSource == nil || app.previousIPAFilename != nil || model.isScanning)
                            if app.previousIPAFilename != nil {
                                Button("恢复上一份 IPA 并暂停更新") {
                                    Task { await model.restorePreviousIPA(appID: app.id) }
                                }
                                .disabled(model.isScanning)
                            }
                            Divider()
                            Button("停止托管", role: .destructive) {
                                model.forgetApp(app)
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 24, height: 24)
                                .contentShape(Circle())
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .glassEffect(.regular.interactive(), in: Circle())
                        .disabled(model.isBusy || model.isLoggingIn)
                        .opacity(model.isBusy || model.isLoggingIn ? 0.45 : 1)
                        .accessibilityLabel("更多操作")
                    }
                }
            }
        }
        .padding(18)
        .themedCardSurface(cornerRadius: 18, palette: palette)
    }

    private var stageBadge: some View {
        HStack(spacing: 5) {
            if isActiveStage {
                ProgressView().controlSize(.mini)
            }
            Text(stage?.rawValue ?? (app.lastInstalledAt == nil ? "等待首次安装" : "已托管"))
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(stageColor)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(palette.badgeBackground(stageColor), in: Capsule())
    }

    private var isActiveStage: Bool {
        switch stage {
        case .authentication, .provisioning, .signing, .installing:
            return true
        default:
            return false
        }
    }

    private var stageColor: Color {
        switch stage {
        case .failed: return .orange
        case .complete: return .green
        case .authentication, .provisioning, .signing, .installing: return .accentColor
        case .waiting, .none: return .secondary
        }
    }

    private var appIcon: some View {
        Group {
            if let image = model.appIcons[app.id] {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                ZStack {
                    palette.iconPlaceholder
                    Image(systemName: "app.dashed")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(palette.iconBorder, lineWidth: 0.5))
        .accessibilityHidden(true)
    }

    private var deviceName: String { model.library.devices.first { $0.id == app.deviceID }?.name ?? "设备" }
}

private struct ContainerGuestCard: View {
    let guest: ContainerGuestApp
    @ObservedObject var model: AppModel
    let onBackup: () -> Void
    let onRestoreData: () -> Void
    let onUninstall: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var palette: ThemePalette { ThemePalette(colorScheme: colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                guestIcon
                VStack(alignment: .leading, spacing: 3) {
                    Text(guest.name)
                        .font(.headline)
                    Text("版本 \(guest.version) · \(guest.folderName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(guest.originalBundleID)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 4) {
                    if guest.pendingPush {
                        Text("新版待推送")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(palette.badgeBackground(.accentColor), in: Capsule())
                    } else {
                        Text(guest.dataUUID == nil ? "待初始化数据" : "已关联容器")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(guest.dataUUID == nil ? Color.secondary : Color.green)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                palette.badgeBackground(guest.dataUUID == nil ? .secondary : .green),
                                in: Capsule())
                    }
                    if let pushed = guest.lastPushedAt {
                        Text("推送：\(pushed.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let error = guest.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .themedWarningSurface(cornerRadius: 10, palette: palette)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if let source = guest.updateSource {
                        Label(guest.automaticUpdates == false ? "自动更新已暂停" : "每小时检查更新", systemImage: "arrow.down.circle")
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(source.title)
                            .foregroundStyle(palette.subtlePrimaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Label("未绑定更新来源", systemImage: "link")
                    }
                }
                if let checked = guest.lastUpdateCheck {
                    Text("上次检查：\(checked.formatted(date: .abbreviated, time: .shortened))")
                }
                if guest.pendingPush {
                    Text("新版 IPA 已就绪，设备就绪后将自动覆盖推送。")
                        .foregroundStyle(Color.accentColor)
                }
                if let error = guest.lastUpdateError {
                    Text("软件更新：\(error)")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                if let uuid = guest.dataUUID {
                    Text("数据容器：\(uuid.prefix(8))…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                GlassEffectContainer(spacing: 0) {
                    HStack(alignment: .center, spacing: 8) {
                        Button(guest.updateSource == nil ? "填写更新来源…" : "更新来源…") {
                            model.updateSourceGuestID = guest.id
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .disabled(model.isCheckingUpdates || model.isLoggingIn)

                        Button(guest.pendingPush ? "立即推送新版" : "覆盖重推") {
                            Task { await model.repushContainerGuest(guestID: guest.id) }
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .disabled(guest.ipaFilename == nil || model.isBusy || model.isScanning || model.isLoggingIn)

                        Menu {
                            Button("检查软件更新") {
                                Task { await model.checkForGuestUpdates(guestID: guest.id, force: true) }
                            }
                            .disabled(guest.updateSource == nil || (guest.pendingPush && guest.previousIPAFilename != nil) || model.isScanning)
                            Button("备份数据容器…", action: onBackup)
                                .disabled(guest.dataUUID == nil || model.isScanning)
                            Button("恢复数据容器…", action: onRestoreData)
                                .disabled(guest.dataUUID == nil || model.isScanning)
                            if guest.previousIPAFilename != nil {
                                Button("回滚上一份 IPA 并暂停更新") {
                                    Task { await model.restorePreviousGuestIPA(guestID: guest.id) }
                                }
                                .disabled(model.isScanning)
                            }
                            Divider()
                            Button("卸载应用…", role: .destructive, action: onUninstall)
                                .disabled(model.isScanning)
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 24, height: 24)
                                .contentShape(Circle())
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .glassEffect(.regular.interactive(), in: Circle())
                        .disabled(model.isBusy || model.isLoggingIn)
                        .opacity(model.isBusy || model.isLoggingIn ? 0.45 : 1)
                        .accessibilityLabel("客体应用更多操作")
                    }
                }
            }
        }
        .padding(16)
        .themedCardSurface(cornerRadius: 18, palette: palette)
    }

    private var guestIcon: some View {
        Group {
            if let image = model.containerGuestIcons[guest.id] {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                ZStack {
                    palette.iconPlaceholder
                    Image(systemName: "shippingbox")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(palette.iconBorder, lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

private struct UninstallGuestSheet: View {
    let guest: ContainerGuestApp
    @Binding var deleteData: Bool
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var palette: ThemePalette { ThemePalette(colorScheme: colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "trash")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.orange)
                    .frame(width: 40, height: 40)
                    .glassEffect(.regular.tint(Color.orange.opacity(palette.glassTintOpacity)), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("从容器卸载“\(guest.name)”？")
                        .font(.title3.weight(.semibold))
                    Text(guest.folderName)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Toggle("同时删除该应用的数据容器（不可恢复）", isOn: $deleteData)
                .disabled(guest.dataUUID == nil)

            Text(deleteData
                 ? "将会删除应用包以及对应的 Documents/Data/Application 数据目录。"
                 : "默认仅删除应用包，保留原数据容器与登录态，方便日后重装。")
                .font(.caption)
                .foregroundStyle(deleteData ? Color.orange : Color.secondary)

            HStack {
                Spacer()
                GlassEffectContainer(spacing: 0) {
                    HStack(spacing: 8) {
                        Button("取消", action: onCancel)
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .keyboardShortcut(.cancelAction)

                        Button("确认卸载", role: .destructive, action: onConfirm)
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .tint(.orange)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 460)
    }
}
