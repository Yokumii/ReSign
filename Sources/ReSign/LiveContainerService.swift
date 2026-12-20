import Foundation

struct RemoteGuestSnapshot: Sendable, Equatable {
    let folderName: String
    let name: String
    let version: String
    let buildVersion: String
    let originalBundleID: String
    let dataUUID: String?
    let patchRevision: Int?
    let signID: String?
}

enum ContainerProbeResult: Sendable {
    case ready(apps: [RemoteGuestSnapshot])
    case readOnly(reason: String)
}

struct PreparedGuestBundle: Sendable {
    let appURL: URL
    let workspace: URL
    let folderName: String
    let name: String
    let version: String
    let buildVersion: String
    let originalBundleID: String
    let dataUUID: String?
}

enum LiveContainerLayout {
    static let applications = "Applications"
    static let dataApplications = "Data/Application"
    static let stagingRoot = ".resign-staging"
    static let appInfoFilename = "LCAppInfo.plist"

    // Exact metadata keys observed in official LiveContainer v3.8.0 (stored in LCAppInfo.plist; legacy versions used Info.plist).
    static let dataUUIDKey = "LCDataUUID"
    static let containersKey = "LCContainers"
    static let patchRevisionKey = "LCPatchRevision"
    static let signIDKey = "LCJITLessSignID"
    // Upstream key spelling is intentionally "Orignal".
    static let originalBundleIDKey = "LCOrignalBundleIdentifier"
}

struct LiveContainerService: Sendable {
    let transport: ContainerTransport

    init(transport: ContainerTransport = DeviceContainerTransport()) {
        self.transport = transport
    }

    func probe(
        device: ConnectedDevice, hostBundleID: String, workRoot: URL
    ) async throws -> ContainerProbeResult {
        let rootEntries = try await transport.list(
            device: device, hostBundleID: hostBundleID, relativePath: "")
        guard rootEntries.contains(where: { $0.name == LiveContainerLayout.applications && $0.isDirectory }) else {
            return .readOnly(
                reason: "未在宿主 Documents 目录中找到 Applications 文件夹。请先在 iPhone 上打开一次 LiveContainer 完成初始化，或确认其目录结构是否已变化。"
            )
        }
        let appEntries = try await transport.list(
            device: device, hostBundleID: hostBundleID, relativePath: LiveContainerLayout.applications)
        let workspace = workRoot.appendingPathComponent("lc-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }

        var snapshots: [RemoteGuestSnapshot] = []
        var skippedCount = 0
        for entry in appEntries.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            guard entry.isDirectory, entry.name.hasSuffix(".app"),
                (try? Self.validateFolderName(entry.name)) != nil
            else { continue }
            let localPlist = workspace.appendingPathComponent("\(UUID().uuidString).plist")
            let localLCInfo = workspace.appendingPathComponent("\(UUID().uuidString)-lc.plist")
            do {
                try await transport.readFile(
                    device: device, hostBundleID: hostBundleID,
                    relativePath: "\(LiveContainerLayout.applications)/\(entry.name)/Info.plist",
                    to: localPlist)
                let plist = try Self.readPlistFile(localPlist)
                var lcAppInfo: [String: Any]?
                do {
                    try await transport.readFile(
                        device: device, hostBundleID: hostBundleID,
                        relativePath: "\(LiveContainerLayout.applications)/\(entry.name)/\(LiveContainerLayout.appInfoFilename)",
                        to: localLCInfo)
                    lcAppInfo = try Self.readPlistFile(localLCInfo)
                } catch {
                    // Older LiveContainer versions store metadata directly in Info.plist.
                }
                snapshots.append(try Self.snapshot(folderName: entry.name, plist: plist, lcAppInfo: lcAppInfo))
            } catch {
                skippedCount += 1
            }
            try? FileManager.default.removeItem(at: localPlist)
            try? FileManager.default.removeItem(at: localLCInfo)
        }
        if snapshots.isEmpty && skippedCount > 0 {
            return .readOnly(
                reason: "无法解析容器内客体应用的 Info.plist，已自动切换为只读保护模式。"
            )
        }
        return .ready(apps: snapshots)
    }

    func installOrReplace(
        device: ConnectedDevice, hostBundleID: String,
        ipaURL: URL, targetFolderName: String?, isUpgrade: Bool,
        workRoot: URL, expectedOriginalBundleID: String? = nil
    ) async throws -> RemoteGuestSnapshot {
        let rootEntries = try await transport.list(
            device: device, hostBundleID: hostBundleID, relativePath: "")
        guard rootEntries.contains(where: { $0.name == LiveContainerLayout.applications && $0.isDirectory }) else {
            throw ReSignError("容器缺少 Applications 目录，已拒绝写入。请先在 iPhone 上初始化 LiveContainer。")
        }

        var existingPlist: [String: Any]?
        var existingLCAppInfo: [String: Any]?
        if let targetFolderName {
            try Self.validateFolderName(targetFolderName)
            let remoteApps = try await transport.list(
                device: device, hostBundleID: hostBundleID, relativePath: LiveContainerLayout.applications)
            let exists = remoteApps.contains { $0.name == targetFolderName && $0.isDirectory }
            if exists {
                let probeDir = workRoot.appendingPathComponent("lc-old-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: probeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: probeDir) }
                let localPlist = probeDir.appendingPathComponent("Info.plist")
                try await transport.readFile(
                    device: device, hostBundleID: hostBundleID,
                    relativePath: "\(LiveContainerLayout.applications)/\(targetFolderName)/Info.plist",
                    to: localPlist)
                existingPlist = try Self.readPlistFile(localPlist)
                let localLCInfo = probeDir.appendingPathComponent(LiveContainerLayout.appInfoFilename)
                if (try? await transport.readFile(
                    device: device, hostBundleID: hostBundleID,
                    relativePath: "\(LiveContainerLayout.applications)/\(targetFolderName)/\(LiveContainerLayout.appInfoFilename)",
                    to: localLCInfo)) != nil
                {
                    existingLCAppInfo = try? Self.readPlistFile(localLCInfo)
                }
            } else if isUpgrade {
                throw ReSignError("容器中已找不到原应用目录「\(targetFolderName)」，请先刷新容器应用列表。")
            }
        }

        let prepared = try Self.prepareGuestBundle(
            ipaURL: ipaURL, workRoot: workRoot,
            preferredFolderName: targetFolderName,
            existingPlist: existingPlist,
            existingLCAppInfo: existingLCAppInfo,
            expectedOriginalBundleID: expectedOriginalBundleID)
        defer { try? FileManager.default.removeItem(at: prepared.workspace) }

        if !isUpgrade {
            let remoteApps = try await transport.list(
                device: device, hostBundleID: hostBundleID, relativePath: LiveContainerLayout.applications)
            if remoteApps.contains(where: { $0.name == prepared.folderName }) && existingPlist == nil {
                throw ReSignError("容器内已存在同名目录「\(prepared.folderName)」，请先刷新列表避免误覆盖。")
            }
        }

        let token = UUID().uuidString.lowercased()
        let stagingPath = "\(LiveContainerLayout.stagingRoot)/\(token)/\(prepared.folderName)"
        let targetPath = "\(LiveContainerLayout.applications)/\(prepared.folderName)"
        let backupPath = "\(LiveContainerLayout.stagingRoot)/\(token)/backup.app"

        try await transport.replaceDirectory(
            device: device, hostBundleID: hostBundleID,
            from: prepared.appURL,
            stagingPath: stagingPath,
            targetPath: targetPath,
            backupPath: backupPath)

        // Best-effort cleanup of the per-operation staging folder; never fail a completed swap.
        try? await transport.remove(
            device: device, hostBundleID: hostBundleID,
            relativePath: "\(LiveContainerLayout.stagingRoot)/\(token)")

        return RemoteGuestSnapshot(
            folderName: prepared.folderName,
            name: prepared.name,
            version: prepared.version,
            buildVersion: prepared.buildVersion,
            originalBundleID: prepared.originalBundleID,
            dataUUID: prepared.dataUUID,
            patchRevision: nil,
            signID: nil)
    }

    func uninstall(
        device: ConnectedDevice, hostBundleID: String,
        folderName: String, dataUUID: String?, deleteData: Bool
    ) async throws {
        try Self.validateFolderName(folderName)
        if deleteData, let dataUUID, !dataUUID.isEmpty {
            try Self.validateSegment(dataUUID, label: "数据容器 ID")
        }
        try await transport.remove(
            device: device, hostBundleID: hostBundleID,
            relativePath: "\(LiveContainerLayout.applications)/\(folderName)")
        if deleteData, let dataUUID, !dataUUID.isEmpty {
            try await transport.remove(
                device: device, hostBundleID: hostBundleID,
                relativePath: "\(LiveContainerLayout.dataApplications)/\(dataUUID)")
        }
    }

    func fetchGuestIcon(
        device: ConnectedDevice, hostBundleID: String, folderName: String, workRoot: URL
    ) async throws -> Data? {
        try Self.validateFolderName(folderName)
        let appPath = "\(LiveContainerLayout.applications)/\(folderName)"
        let entries = try await transport.list(
            device: device, hostBundleID: hostBundleID, relativePath: appPath)
        let workspace = workRoot.appendingPathComponent("lc-icon-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }

        let localPlist = workspace.appendingPathComponent("Info.plist")
        try await transport.readFile(
            device: device, hostBundleID: hostBundleID,
            relativePath: "\(appPath)/Info.plist", to: localPlist)
        let plist = try Self.readPlistFile(localPlist)
        let fileNames = entries.filter { !$0.isDirectory && $0.size > 0 && $0.size <= 16 * 1024 * 1024 }.map(\.name)
        let candidates = IPAIconService.candidateFilenames(in: fileNames, plist: plist)
        var best: (data: Data, pixels: Int)?
        for name in candidates {
            let localImage = workspace.appendingPathComponent("\(UUID().uuidString).png")
            do {
                try await transport.readFile(
                    device: device, hostBundleID: hostBundleID,
                    relativePath: "\(appPath)/\(name)", to: localImage)
                let data = try Data(contentsOf: localImage)
                if let candidate = try IPAIconService.thumbnail(from: data), candidate.pixels > (best?.pixels ?? 0) {
                    best = candidate
                }
            } catch {
                // Continue trying remaining icon candidates if one file is unreadable or corrupt.
            }
            try? FileManager.default.removeItem(at: localImage)
        }
        return best?.data
    }

    func backupData(
        device: ConnectedDevice, hostBundleID: String,
        dataUUID: String, to localDirectory: URL
    ) async throws -> Int {
        try Self.validateSegment(dataUUID, label: "数据容器 ID")
        return try await transport.pullDirectory(
            device: device, hostBundleID: hostBundleID,
            relativePath: "\(LiveContainerLayout.dataApplications)/\(dataUUID)",
            to: localDirectory)
    }

    func restoreData(
        device: ConnectedDevice, hostBundleID: String,
        dataUUID: String, from localDirectory: URL
    ) async throws {
        try Self.validateSegment(dataUUID, label: "数据容器 ID")
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: localDirectory.path, isDirectory: &isDir), isDir.boolValue else {
            throw ReSignError("所选备份路径不存在或不是文件夹。")
        }
        let contents = try fm.contentsOfDirectory(atPath: localDirectory.path)
        guard !contents.isEmpty else {
            throw ReSignError("所选备份文件夹为空，已取消恢复以避免清空设备数据。")
        }
        // Write backup files in place: iOS afcd rejects renaming Data/Application/<UUID> (AFC_E_INVALID_ARG),
        // and in-place restore also preserves system-protected entries that backup skipped.
        let targetPath = "\(LiveContainerLayout.dataApplications)/\(dataUUID)"
        try await transport.pushDirectory(
            device: device, hostBundleID: hostBundleID,
            from: localDirectory,
            to: targetPath)
    }

    static func prepareGuestBundle(
        ipaURL: URL,
        workRoot: URL,
        preferredFolderName: String? = nil,
        existingPlist: [String: Any]? = nil,
        existingLCAppInfo: [String: Any]? = nil,
        expectedOriginalBundleID: String? = nil
    ) throws -> PreparedGuestBundle {
        let workspace = workRoot.appendingPathComponent("lc-prep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let appURL = try IPAService.extract(ipaURL, into: workspace)
            let info = try IPAService.inspect(appURL)

            if let expected = expectedOriginalBundleID, info.bundleID != expected {
                throw ReSignError("新版本 Bundle ID（\(info.bundleID)）与原应用（\(expected)）不一致，已取消覆盖。")
            }
            if let existingPlist, let existingBundleID = Self.effectiveOriginalBundleID(from: existingPlist),
                existingBundleID != info.bundleID
            {
                throw ReSignError("新版本 Bundle ID（\(info.bundleID)）与容器内原应用（\(existingBundleID)）不一致，已取消覆盖。")
            }

            var newPlist = try IPAService.readPlist(appURL)
            var preservedUUID: String?

            if var updatedLCInfo = existingLCAppInfo {
                if let uuid = updatedLCInfo[LiveContainerLayout.dataUUIDKey] as? String, !uuid.isEmpty {
                    try Self.validateSegment(uuid, label: "LCDataUUID")
                    preservedUUID = uuid
                }
                // Preserve per-app LiveContainer settings and data container mapping, but clear revision/sign markers
                // so LiveContainer re-patches and re-signs the updated executable on next launch.
                updatedLCInfo.removeValue(forKey: LiveContainerLayout.patchRevisionKey)
                updatedLCInfo.removeValue(forKey: LiveContainerLayout.signIDKey)
                let lcData = try PropertyListSerialization.data(
                    fromPropertyList: updatedLCInfo, format: .binary, options: 0)
                try lcData.write(
                    to: appURL.appendingPathComponent(LiveContainerLayout.appInfoFilename), options: .atomic)
            } else if let existingPlist {
                if let uuid = existingPlist[LiveContainerLayout.dataUUIDKey] as? String, !uuid.isEmpty {
                    try Self.validateSegment(uuid, label: "LCDataUUID")
                    newPlist[LiveContainerLayout.dataUUIDKey] = uuid
                    preservedUUID = uuid
                }
                if let containers = existingPlist[LiveContainerLayout.containersKey] {
                    newPlist[LiveContainerLayout.containersKey] = containers
                }
            }
            newPlist.removeValue(forKey: LiveContainerLayout.patchRevisionKey)
            newPlist.removeValue(forKey: LiveContainerLayout.signIDKey)

            let plistData = try PropertyListSerialization.data(
                fromPropertyList: newPlist, format: .binary, options: 0)
            try plistData.write(to: appURL.appendingPathComponent("Info.plist"), options: .atomic)

            let folderName: String
            if let preferredFolderName {
                try Self.validateFolderName(preferredFolderName)
                folderName = preferredFolderName
            } else {
                folderName = try Self.defaultFolderName(for: info.bundleID)
            }
            return PreparedGuestBundle(
                appURL: appURL,
                workspace: workspace,
                folderName: folderName,
                name: info.name,
                version: info.version,
                buildVersion: info.buildVersion,
                originalBundleID: info.bundleID,
                dataUUID: preservedUUID)
        } catch {
            try? FileManager.default.removeItem(at: workspace)
            throw error
        }
    }

    static func snapshot(
        folderName: String, plist: [String: Any], lcAppInfo: [String: Any]? = nil
    ) throws -> RemoteGuestSnapshot {
        try validateFolderName(folderName)
        guard let bundleID = effectiveOriginalBundleID(from: plist), !bundleID.isEmpty else {
            throw ReSignError("客体应用「\(folderName)」缺少 Bundle ID。")
        }
        let build = (plist["CFBundleVersion"] as? String) ?? "1"
        let version = (plist["CFBundleShortVersionString"] as? String) ?? build
        let name =
            (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? folderName.replacingOccurrences(of: ".app", with: "")
        let dataUUID =
            (lcAppInfo?[LiveContainerLayout.dataUUIDKey] as? String)
            ?? (plist[LiveContainerLayout.dataUUIDKey] as? String)
        let patchRevision =
            (lcAppInfo?[LiveContainerLayout.patchRevisionKey] as? Int)
            ?? (plist[LiveContainerLayout.patchRevisionKey] as? Int)
        let signID =
            (lcAppInfo?[LiveContainerLayout.signIDKey] as? String)
            ?? (plist[LiveContainerLayout.signIDKey] as? String)
        return RemoteGuestSnapshot(
            folderName: folderName,
            name: name,
            version: version,
            buildVersion: build,
            originalBundleID: bundleID,
            dataUUID: dataUUID,
            patchRevision: patchRevision,
            signID: signID)
    }

    static func effectiveOriginalBundleID(from plist: [String: Any]) -> String? {
        if let original = plist[LiveContainerLayout.originalBundleIDKey] as? String, !original.isEmpty {
            return original
        }
        return plist["CFBundleIdentifier"] as? String
    }

    static func defaultFolderName(for bundleID: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        let sanitized = String(bundleID.unicodeScalars.filter { allowed.contains($0) })
        guard !sanitized.isEmpty else { throw ReSignError("无法为客体应用生成安全的容器目录名。") }
        let folder = sanitized.hasSuffix(".app") ? sanitized : sanitized + ".app"
        try validateFolderName(folder)
        return folder
    }

    static func validateFolderName(_ name: String) throws {
        try validateSegment(name, label: "容器应用目录名")
        guard name.hasSuffix(".app"), name.count > 4 else {
            throw ReSignError("容器应用目录名必须以 .app 结尾。")
        }
    }

    static func validateSegment(_ value: String, label: String) throws {
        guard !value.isEmpty, value != ".", value != "..",
            !value.contains("/"), !value.contains("\\"), !value.contains("\0")
        else {
            throw ReSignError("\(label)无效：包含非法路径字符。")
        }
    }

    private static func readPlistFile(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ReSignError("无法解析容器内 Info.plist。")
        }
        return plist
    }
}
