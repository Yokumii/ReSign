import Foundation

struct ReSignError: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ConnectedDevice: Decodable, Sendable, Identifiable {
    enum ConnectionType: String, Decodable, Sendable {
        case usb, network

        var title: String { self == .usb ? "USB 已连接" : "局域网已连接" }
    }

    let udid: String
    var name: String?
    let productType: String?
    let osVersion: String?
    let trusted: Bool
    let connectionType: ConnectionType
    let connectionError: String?
    let networkAddress: String?
    var id: String { udid }
    var displayName: String { name ?? productType ?? "iOS 设备" }
    var connectionStatus: String {
        if trusted { return networkAddress == nil ? connectionType.title : "IP 直连已连接" }
        return connectionType == .usb ? "USB 连接不可用" : "局域网连接不可用"
    }
}

struct RememberedDevice: Codable, Identifiable, Sendable {
    var id: String
    var name: String
    var lastSeen: Date
    var networkAddress: String?
    var osVersion: String?
}

struct ManagedApp: Codable, Identifiable {
    var id = UUID()
    var deviceID: String
    var teamID: String
    var name: String
    var version: String
    var buildVersion: String
    var originalBundleID: String
    var bundleID: String
    var ipaFilename: String
    var autoRefresh = true
    var pendingInstall = true
    var expiresAt: Date?
    var lastInstalledAt: Date?
    var lastError: String?
    var failedAttempts = 0
    var nextAttemptAt: Date?
    var updateSource: AppUpdateSource?
    var updateCandidates: [AppUpdateSource]?
    var automaticUpdates: Bool?
    var lastUpdateCheck: Date?
    var lastUpdateError: String?
    var lastResolvedRelease: String?
    var previousIPAFilename: String?
    var lastCertificateSerial: String?

    var isContainerHost: Bool {
        LiveContainerHost.matches(originalBundleID: originalBundleID)
    }

    func isDue(at date: Date, leadHours: Int) -> Bool {
        guard failedAttempts < 5 else { return false }
        if let nextAttemptAt, nextAttemptAt > date { return false }
        if pendingInstall { return autoRefresh || previousIPAFilename != nil }
        guard autoRefresh else { return false }
        guard let expiresAt else { return true }
        return expiresAt.timeIntervalSince(date) <= Double(leadHours) * 3600
    }
}

struct AppUpdateSource: Codable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case github, altStore }
    var kind: Kind
    var url: String
    var assetPattern: String?

    var title: String {
        kind == .github ? "GitHub · \(URL(string: url)?.path.dropFirst() ?? Substring(url))" : url
    }
}

enum AnisetteSource: String, Codable, CaseIterable, Sendable, Hashable {
    case local, remoteV3
    var title: String { self == .local ? "本机认证" : "Anisette v3 服务" }
}

enum AppAppearance: String, Codable, CaseIterable, Sendable, Hashable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

struct AppSettings: Codable, Equatable, Sendable {
    var anisetteSource: AnisetteSource = .local
    var anisetteServer = ""
    var refreshLeadHours = 48
    var xcodeVersion = "26.0"
    var appearance: AppAppearance = .system

    init(
        anisetteSource: AnisetteSource = .local,
        anisetteServer: String = "",
        refreshLeadHours: Int = 48,
        xcodeVersion: String = "26.0",
        appearance: AppAppearance = .system
    ) {
        self.anisetteSource = anisetteSource
        self.anisetteServer = anisetteServer
        self.refreshLeadHours = refreshLeadHours
        self.xcodeVersion = xcodeVersion
        self.appearance = appearance
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        anisetteSource = try container.decodeIfPresent(AnisetteSource.self, forKey: .anisetteSource) ?? .local
        anisetteServer = try container.decodeIfPresent(String.self, forKey: .anisetteServer) ?? ""
        refreshLeadHours = try container.decodeIfPresent(Int.self, forKey: .refreshLeadHours) ?? 48
        xcodeVersion = try container.decodeIfPresent(String.self, forKey: .xcodeVersion) ?? "26.0"
        appearance = try container.decodeIfPresent(AppAppearance.self, forKey: .appearance) ?? .system
    }
}

struct ContainerGuestApp: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var deviceID: String
    var hostAppID: UUID
    var folderName: String
    var name: String
    var version: String
    var buildVersion: String
    var originalBundleID: String
    var dataUUID: String?
    var patchRevision: Int?
    var signID: String?
    var ipaFilename: String?
    var previousIPAFilename: String?
    var pendingPush = false
    var lastPushedAt: Date?
    var lastError: String?
    var updateSource: AppUpdateSource?
    var updateCandidates: [AppUpdateSource]?
    var automaticUpdates: Bool?
    var lastUpdateCheck: Date?
    var lastUpdateError: String?
    var lastResolvedRelease: String?
}

struct Library: Codable {
    var schemaVersion = 1
    var devices: [RememberedDevice] = []
    var apps: [ManagedApp] = []
    var containerGuests: [ContainerGuestApp] = []
    var settings = AppSettings()

    init(
        schemaVersion: Int = 1,
        devices: [RememberedDevice] = [],
        apps: [ManagedApp] = [],
        containerGuests: [ContainerGuestApp] = [],
        settings: AppSettings = AppSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.devices = devices
        self.apps = apps
        self.containerGuests = containerGuests
        self.settings = settings
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        devices = try container.decodeIfPresent([RememberedDevice].self, forKey: .devices) ?? []
        apps = try container.decodeIfPresent([ManagedApp].self, forKey: .apps) ?? []
        containerGuests =
            try container.decodeIfPresent([ContainerGuestApp].self, forKey: .containerGuests) ?? []
        settings = try container.decodeIfPresent(AppSettings.self, forKey: .settings) ?? AppSettings()
    }
}

enum JobStage: String {
    case waiting = "等待设备"
    case authentication = "准备账号与证书"
    case provisioning = "更新描述文件"
    case signing = "正在签名"
    case installing = "传输并安装"
    case complete = "续签完成"
    case failed = "续签失败"
}

struct Activity: Identifiable {
    let id = UUID()
    let date = Date()
    let message: String
}
