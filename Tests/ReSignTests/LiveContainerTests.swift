import Foundation
import ImageIO
import SideSign
import UniformTypeIdentifiers
import XCTest
@testable import ReSign

final class LiveContainerTests: XCTestCase {
    private var root: URL!
    private let device = ConnectedDevice(
        udid: "00008101-0000000000000000",
        name: "Test iPhone",
        productType: "iPhone16,1",
        osVersion: "27.0",
        trusted: true,
        connectionType: .usb,
        connectionError: nil,
        networkAddress: nil)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ReSignLCTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testLibraryDecodesLegacySchemaWithoutContainerGuests() throws {
        let json = """
        {
          "schemaVersion": 1,
          "devices": [],
          "apps": [],
          "settings": {
            "anisetteSource": "local",
            "anisetteServer": "",
            "refreshLeadHours": 48,
            "xcodeVersion": "26.0",
            "appearance": "system"
          }
        }
        """
        let library = try JSONDecoder().decode(Library.self, from: Data(json.utf8))
        XCTAssertEqual(library.schemaVersion, 1)
        XCTAssertTrue(library.containerGuests.isEmpty)
    }

    func testLiveContainerHostMatchingIsExact() {
        XCTAssertTrue(LiveContainerHost.matches(originalBundleID: "com.kdt.livecontainer"))
        XCTAssertTrue(LiveContainerHost.matches(originalBundleID: "com.kdt.livecontainer2"))
        XCTAssertTrue(LiveContainerHost.matches(originalBundleID: "com.kdt.livecontainer3"))
        XCTAssertFalse(LiveContainerHost.matches(originalBundleID: "com.kdt.livecontainer.other"))
        XCTAssertFalse(LiveContainerHost.matches(originalBundleID: "com.example.app"))
    }

    func testProbeDetectsMissingApplicationsDirectoryAndSwitchesToReadOnly() async throws {
        let transport = MockContainerTransport(entries: ["": []])
        let service = LiveContainerService(transport: transport)
        let result = try await service.probe(device: device, hostBundleID: "io.resign.host", workRoot: root)
        guard case .readOnly(let reason) = result else {
            return XCTFail("Expected readOnly when Applications folder is missing")
        }
        XCTAssertTrue(reason.contains("Applications"))
    }

    func testProbeReadsGuestMetadataIncludingUpstreamOriginalBundleIDSpelling() async throws {
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.kdt.livecontainer.guest",
            "LCOrignalBundleIdentifier": "com.example.reader",
            "CFBundleDisplayName": "Reader",
            "CFBundleShortVersionString": "2.1.0",
            "CFBundleVersion": "42",
            "LCDataUUID": "11111111-2222-3333-4444-555555555555",
            "LCPatchRevision": 7,
            "LCJITLessSignID": "abc123",
        ]
        let transport = MockContainerTransport(
            entries: [
                "": [ContainerEntry(name: "Applications", isDirectory: true, size: 0)],
                "Applications": [
                    ContainerEntry(name: "Reader.app", isDirectory: true, size: 0),
                    ContainerEntry(name: "README.txt", isDirectory: false, size: 12),
                ],
            ],
            plists: ["Applications/Reader.app/Info.plist": plist])
        let service = LiveContainerService(transport: transport)
        let result = try await service.probe(device: device, hostBundleID: "io.resign.host", workRoot: root)
        guard case .ready(let apps) = result else {
            return XCTFail("Expected ready container")
        }
        XCTAssertEqual(apps.count, 1)
        XCTAssertEqual(apps[0].originalBundleID, "com.example.reader")
        XCTAssertEqual(apps[0].dataUUID, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(apps[0].patchRevision, 7)
        XCTAssertEqual(apps[0].signID, "abc123")
    }

    func testProbeReadsGuestMetadataFromLCAppInfoPlistAndFallback() async throws {
        let infoPlist: [String: Any] = [
            "CFBundleIdentifier": "com.kdt.livecontainer.guest",
            "LCOrignalBundleIdentifier": "com.example.reader",
            "CFBundleDisplayName": "Reader",
            "CFBundleShortVersionString": "2.1.0",
            "CFBundleVersion": "42",
        ]
        let lcAppInfo: [String: Any] = [
            "LCDataUUID": "99999999-8888-7777-6666-555555555555",
            "LCPatchRevision": 9,
            "LCJITLessSignID": "sig-v380",
        ]
        let transport = MockContainerTransport(
            entries: [
                "": [ContainerEntry(name: "Applications", isDirectory: true, size: 0)],
                "Applications": [ContainerEntry(name: "Reader.app", isDirectory: true, size: 0)],
            ],
            plists: [
                "Applications/Reader.app/Info.plist": infoPlist,
                "Applications/Reader.app/LCAppInfo.plist": lcAppInfo,
            ])
        let service = LiveContainerService(transport: transport)
        let result = try await service.probe(device: device, hostBundleID: "io.resign.host", workRoot: root)
        guard case .ready(let apps) = result else {
            return XCTFail("Expected ready container")
        }
        XCTAssertEqual(apps.count, 1)
        XCTAssertEqual(apps[0].dataUUID, "99999999-8888-7777-6666-555555555555")
        XCTAssertEqual(apps[0].patchRevision, 9)
        XCTAssertEqual(apps[0].signID, "sig-v380")
    }

    func testPrepareGuestBundlePreservesLCAppInfoAndClearsPatchAndSignMarkers() throws {
        let ipa = try makeSyntheticIPA(bundleID: "com.example.reader", name: "Reader", version: "2.3.0", build: "50")
        let existingPlist: [String: Any] = ["CFBundleIdentifier": "com.example.reader"]
        let existingLCInfo: [String: Any] = [
            "LCDataUUID": "CCCCCCCC-DDDD-EEEE-FFFF-000000000000",
            "LCContainers": [["folderName": "Main", "name": "Default"]],
            "orientationLock": 1,
            "LCPatchRevision": 9,
            "LCJITLessSignID": "old-sig",
        ]
        let prepared = try LiveContainerService.prepareGuestBundle(
            ipaURL: ipa, workRoot: root, preferredFolderName: "Reader.app",
            existingPlist: existingPlist, existingLCAppInfo: existingLCInfo)
        defer { try? FileManager.default.removeItem(at: prepared.workspace) }

        XCTAssertEqual(prepared.dataUUID, "CCCCCCCC-DDDD-EEEE-FFFF-000000000000")
        let outputLCURL = prepared.appURL.appendingPathComponent(LiveContainerLayout.appInfoFilename)
        let outputLCData = try Data(contentsOf: outputLCURL)
        let outputLCInfo = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: outputLCData, format: nil) as? [String: Any])
        XCTAssertEqual(outputLCInfo[LiveContainerLayout.dataUUIDKey] as? String, "CCCCCCCC-DDDD-EEEE-FFFF-000000000000")
        XCTAssertEqual(outputLCInfo["orientationLock"] as? Int, 1)
        XCTAssertNotNil(outputLCInfo[LiveContainerLayout.containersKey])
        XCTAssertNil(outputLCInfo[LiveContainerLayout.patchRevisionKey])
        XCTAssertNil(outputLCInfo[LiveContainerLayout.signIDKey])
    }

    func testPrepareGuestBundlePreservesDataUUIDAndClearsPatchAndSignMarkers() throws {
        let ipa = try makeSyntheticIPA(bundleID: "com.example.reader", name: "Reader", version: "2.2.0", build: "45")
        let existingPlist: [String: Any] = [
            "CFBundleIdentifier": "com.example.reader",
            "LCDataUUID": "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
            "LCContainers": [["folderName": "Main", "name": "Default"]],
            "LCPatchRevision": 7,
            "LCJITLessSignID": "old-sign-id",
        ]
        let prepared = try LiveContainerService.prepareGuestBundle(
            ipaURL: ipa, workRoot: root, preferredFolderName: "Reader.app", existingPlist: existingPlist)
        defer { try? FileManager.default.removeItem(at: prepared.workspace) }

        XCTAssertEqual(prepared.folderName, "Reader.app")
        XCTAssertEqual(prepared.dataUUID, "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        let outputPlist = try IPAService.readPlist(prepared.appURL)
        XCTAssertEqual(outputPlist[LiveContainerLayout.dataUUIDKey] as? String, "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        XCTAssertNotNil(outputPlist[LiveContainerLayout.containersKey])
        XCTAssertNil(outputPlist[LiveContainerLayout.patchRevisionKey])
        XCTAssertNil(outputPlist[LiveContainerLayout.signIDKey])
    }

    func testPrepareGuestBundleRejectsMismatchedBundleID() throws {
        let ipa = try makeSyntheticIPA(bundleID: "com.example.other", name: "Other", version: "1.0", build: "1")
        let existingPlist: [String: Any] = [
            "LCOrignalBundleIdentifier": "com.example.reader",
            "LCDataUUID": "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
        ]
        XCTAssertThrowsError(
            try LiveContainerService.prepareGuestBundle(
                ipaURL: ipa, workRoot: root, preferredFolderName: "Reader.app", existingPlist: existingPlist))
    }

    func testValidateFolderNameAndSegmentRejectTraversal() {
        XCTAssertThrowsError(try LiveContainerService.validateFolderName("../Evil.app"))
        XCTAssertThrowsError(try LiveContainerService.validateFolderName("foo/bar.app"))
        XCTAssertThrowsError(try LiveContainerService.validateFolderName("notanapp"))
        XCTAssertThrowsError(try LiveContainerService.validateFolderName(".app"))
        XCTAssertThrowsError(try LiveContainerService.validateSegment("..", label: "ID"))
        XCTAssertThrowsError(try LiveContainerService.validateSegment("a/b", label: "ID"))
        XCTAssertNoThrow(try LiveContainerService.validateFolderName("Reader.app"))
    }

    func testInstallOrReplaceUsesAtomicSwapAndCleansStaging() async throws {
        let ipa = try makeSyntheticIPA(bundleID: "com.example.reader", name: "Reader", version: "2.2.0", build: "45")
        let existingPlist: [String: Any] = [
            "CFBundleIdentifier": "com.example.reader",
            "LCDataUUID": "11111111-2222-3333-4444-555555555555",
            "LCPatchRevision": 7,
            "LCJITLessSignID": "old-id",
        ]
        let transport = MockContainerTransport(
            entries: [
                "": [ContainerEntry(name: "Applications", isDirectory: true, size: 0)],
                "Applications": [ContainerEntry(name: "Reader.app", isDirectory: true, size: 0)],
            ],
            plists: ["Applications/Reader.app/Info.plist": existingPlist])
        let service = LiveContainerService(transport: transport)
        let snapshot = try await service.installOrReplace(
            device: device, hostBundleID: "io.resign.host",
            ipaURL: ipa, targetFolderName: "Reader.app", isUpgrade: true,
            workRoot: root, expectedOriginalBundleID: "com.example.reader")

        XCTAssertEqual(snapshot.folderName, "Reader.app")
        XCTAssertEqual(snapshot.dataUUID, "11111111-2222-3333-4444-555555555555")
        let replaced = await transport.replacedTargets
        XCTAssertEqual(replaced, ["Applications/Reader.app"])
        let removed = await transport.removedPaths
        XCTAssertEqual(removed.count, 1)
        XCTAssertTrue(removed[0].hasPrefix(".resign-staging/"))
    }

    func testUninstallPreservesDataByDefaultAndDeletesWhenRequested() async throws {
        let transport = MockContainerTransport(entries: [:])
        let service = LiveContainerService(transport: transport)

        try await service.uninstall(
            device: device, hostBundleID: "io.resign.host",
            folderName: "Reader.app", dataUUID: "UUID-1", deleteData: false)
        var removed = await transport.removedPaths
        XCTAssertEqual(removed, ["Applications/Reader.app"])

        try await service.uninstall(
            device: device, hostBundleID: "io.resign.host",
            folderName: "Reader.app", dataUUID: "UUID-1", deleteData: true)
        removed = await transport.removedPaths
        XCTAssertEqual(removed, ["Applications/Reader.app", "Applications/Reader.app", "Data/Application/UUID-1"])
    }

    func testBackupDataPullsExpectedContainerPath() async throws {
        let transport = MockContainerTransport(entries: [:])
        let service = LiveContainerService(transport: transport)
        let destination = root.appendingPathComponent("backup", isDirectory: true)
        let skipped = try await service.backupData(
            device: device, hostBundleID: "io.resign.host",
            dataUUID: "UUID-BACKUP", to: destination)
        XCTAssertEqual(skipped, 0)
        let pulled = await transport.pulledPaths
        XCTAssertEqual(pulled, ["Data/Application/UUID-BACKUP"])
    }

    func testExportCertificateP12RejectsEmptyPassword() async {
        let service = SigningService(vault: KeychainVault(service: "io.resign.mac.tests.\(UUID().uuidString)"))
        do {
            _ = try await service.exportCertificateP12(teamID: "TEAM01", password: "   ")
            XCTFail("Expected empty password to be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("非空"))
        }
    }

    func testGuestUpdateVersionComparisonAndInspection() throws {
        XCTAssertTrue(IPAUpdateService.isNewer(version: "2.1.0", build: "1", thanVersion: "2.0.9", buildVersion: "99"))
        XCTAssertTrue(IPAUpdateService.isNewer(version: "2.1.0", build: "10", thanVersion: "2.1.0", buildVersion: "9"))
        XCTAssertFalse(IPAUpdateService.isNewer(version: "2.1.0", build: "9", thanVersion: "2.1.0", buildVersion: "9"))
        XCTAssertFalse(IPAUpdateService.isNewer(version: "2.0.0", build: "99", thanVersion: "2.1.0", buildVersion: "1"))

        let ipa = try makeSyntheticIPA(bundleID: "com.example.reader", name: "Reader", version: "2.2.0", build: "45")
        let release = IPARelease(
            identifier: "v2.2.0",
            downloadURL: URL(string: "https://example.com/reader.ipa")!,
            version: "2.2.0",
            build: "45",
            sha256: nil,
            size: nil,
            minimumOS: "15.0",
            maximumOS: nil)
        let okWork = root.appendingPathComponent("upd-ok", isDirectory: true)
        let info = try IPAUpdateService.inspectUpdate(
            ipa, into: okWork, release: release,
            originalBundleID: "com.example.reader", osVersion: "27.0")
        XCTAssertEqual(info.bundleID, "com.example.reader")
        XCTAssertEqual(info.version, "2.2.0")

        let badWork = root.appendingPathComponent("upd-bad", isDirectory: true)
        XCTAssertThrowsError(
            try IPAUpdateService.inspectUpdate(
                ipa, into: badWork, release: release,
                originalBundleID: "com.example.other", osVersion: "27.0"))
    }

    func testInstallOrReplaceFailurePropagatesWithoutTouchingStagingCleanup() async throws {
        let ipa = try makeSyntheticIPA(bundleID: "com.example.reader", name: "Reader", version: "2.2.0", build: "45")
        let existingPlist: [String: Any] = [
            "CFBundleIdentifier": "com.example.reader",
            "LCDataUUID": "11111111-2222-3333-4444-555555555555",
        ]
        let transport = MockContainerTransport(
            entries: [
                "": [ContainerEntry(name: "Applications", isDirectory: true, size: 0)],
                "Applications": [ContainerEntry(name: "Reader.app", isDirectory: true, size: 0)],
            ],
            plists: ["Applications/Reader.app/Info.plist": existingPlist],
            replaceError: ReSignError("模拟传输中断"))
        let service = LiveContainerService(transport: transport)
        do {
            _ = try await service.installOrReplace(
                device: device, hostBundleID: "io.resign.host",
                ipaURL: ipa, targetFolderName: "Reader.app", isUpgrade: true,
                workRoot: root, expectedOriginalBundleID: "com.example.reader")
            XCTFail("Expected replace error to propagate")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("模拟传输中断"))
        }
        let removed = await transport.removedPaths
        XCTAssertTrue(removed.isEmpty)
    }

    func testFetchGuestIconSelectsLargestPrimaryCandidate() async throws {
        let small = try makeSolidPNG(width: 60, height: 60)
        let large = try makeSolidPNG(width: 180, height: 180)
        let other = try makeSolidPNG(width: 240, height: 240)
        let plist: [String: Any] = [
            "CFBundleIcons": [
                "CFBundlePrimaryIcon": ["CFBundleIconFiles": ["AppIcon"]]
            ]
        ]
        let transport = MockContainerTransport(
            entries: [
                "Applications/Reader.app": [
                    ContainerEntry(name: "Info.plist", isDirectory: false, size: 128),
                    ContainerEntry(name: "AppIcon60x60@2x.png", isDirectory: false, size: UInt64(small.count)),
                    ContainerEntry(name: "AppIcon60x60@3x.png", isDirectory: false, size: UInt64(large.count)),
                    ContainerEntry(name: "Splash.png", isDirectory: false, size: UInt64(other.count)),
                ]
            ],
            plists: ["Applications/Reader.app/Info.plist": plist],
            rawFiles: [
                "Applications/Reader.app/AppIcon60x60@2x.png": small,
                "Applications/Reader.app/AppIcon60x60@3x.png": large,
                "Applications/Reader.app/Splash.png": other,
            ])
        let service = LiveContainerService(transport: transport)
        let icon = try await service.fetchGuestIcon(
            device: device, hostBundleID: "io.resign.host", folderName: "Reader.app", workRoot: root)
        let iconData = try XCTUnwrap(icon)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(iconData as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 180)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 180)
    }

    func testRestoreDataPushesInPlaceAndRejectsEmptyDirectory() async throws {
        let transport = MockContainerTransport(entries: [:])
        let service = LiveContainerService(transport: transport)

        let emptyDir = root.appendingPathComponent("empty-backup", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        do {
            try await service.restoreData(
                device: device, hostBundleID: "io.resign.host",
                dataUUID: "UUID-RESTORE", from: emptyDir)
            XCTFail("Expected empty backup folder to be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("为空"))
        }

        let validDir = root.appendingPathComponent("valid-backup", isDirectory: true)
        try FileManager.default.createDirectory(at: validDir, withIntermediateDirectories: true)
        try Data("saved".utf8).write(to: validDir.appendingPathComponent("prefs.plist"))
        try await service.restoreData(
            device: device, hostBundleID: "io.resign.host",
            dataUUID: "UUID-RESTORE", from: validDir)
        let pushed = await transport.pushedTargets
        XCTAssertEqual(pushed, ["Data/Application/UUID-RESTORE"])
    }

    func testContainerGuestUpdateSourceRoundTrips() throws {
        let source = try IPAUpdateService.source(from: "https://github.com/example/reader", assetPattern: "*ios*.ipa")
        let guest = ContainerGuestApp(
            deviceID: device.udid,
            hostAppID: UUID(),
            folderName: "Reader.app",
            name: "Reader",
            version: "1.0.0",
            buildVersion: "1",
            originalBundleID: "com.example.reader",
            pendingPush: true,
            updateSource: source,
            updateCandidates: [source],
            automaticUpdates: true,
            lastResolvedRelease: "v1.0.0")
        let data = try JSONEncoder().encode(guest)
        let decoded = try JSONDecoder().decode(ContainerGuestApp.self, from: data)
        XCTAssertEqual(decoded.updateSource, source)
        XCTAssertEqual(decoded.updateCandidates, [source])
        XCTAssertEqual(decoded.automaticUpdates, true)
        XCTAssertTrue(decoded.pendingPush)
        XCTAssertEqual(decoded.lastResolvedRelease, "v1.0.0")
    }

    private func makeSyntheticIPA(bundleID: String, name: String, version: String, build: String) throws -> URL {
        let buildRoot = root.appendingPathComponent("ipa-src-\(UUID().uuidString)", isDirectory: true)
        let appURL = buildRoot.appendingPathComponent("Payload/\(name).app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleDisplayName": name,
            "CFBundleName": name,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "CFBundlePackageType": "APPL",
            "CFBundleExecutable": name,
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try data.write(to: appURL.appendingPathComponent("Info.plist"))
        try makeMinimalMachO().write(to: appURL.appendingPathComponent(name))
        let ipa = try FileManager.default.zipAppBundle(at: appURL, compressionLevel: .fastest)
        return ipa
    }

    private func makeSolidPNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func makeMinimalMachO() -> Data {
        // 64-bit little-endian Mach-O header with zero load commands and no encryption command.
        var data = Data(count: 32)
        func writeU32(_ value: UInt32, at offset: Int) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        writeU32(0xfeedfacf, at: 0) // MH_MAGIC_64
        writeU32(0x0100000c, at: 4) // CPU_TYPE_ARM64
        writeU32(2, at: 12)         // MH_EXECUTE
        writeU32(0, at: 16)         // ncmds
        writeU32(0, at: 20)         // sizeofcmds
        return data
    }
}

private actor MockContainerTransport: ContainerTransport {
    let entries: [String: [ContainerEntry]]
    let plists: [String: [String: Any]]
    let rawFiles: [String: Data]
    let replaceError: Error?
    private(set) var replacedTargets: [String] = []
    private(set) var pushedTargets: [String] = []
    private(set) var removedPaths: [String] = []
    private(set) var pulledPaths: [String] = []

    init(
        entries: [String: [ContainerEntry]],
        plists: [String: [String: Any]] = [:],
        rawFiles: [String: Data] = [:],
        replaceError: Error? = nil
    ) {
        self.entries = entries
        self.plists = plists
        self.rawFiles = rawFiles
        self.replaceError = replaceError
    }

    func list(device: ConnectedDevice, hostBundleID: String, relativePath: String) async throws -> [ContainerEntry] {
        entries[relativePath] ?? []
    }

    func readFile(device: ConnectedDevice, hostBundleID: String, relativePath: String, to localURL: URL) async throws {
        if let raw = rawFiles[relativePath] {
            try raw.write(to: localURL, options: .atomic)
            return
        }
        guard let plist = plists[relativePath] else {
            throw ReSignError("Mock missing file: \(relativePath)")
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try data.write(to: localURL, options: .atomic)
    }

    func pullDirectory(device: ConnectedDevice, hostBundleID: String, relativePath: String, to localURL: URL) async throws -> Int {
        pulledPaths.append(relativePath)
        return 0
    }

    func pushDirectory(device: ConnectedDevice, hostBundleID: String, from localURL: URL, to relativePath: String) async throws {
        pushedTargets.append(relativePath)
    }

    func replaceDirectory(
        device: ConnectedDevice, hostBundleID: String,
        from localURL: URL, stagingPath: String, targetPath: String, backupPath: String
    ) async throws {
        if let replaceError { throw replaceError }
        replacedTargets.append(targetPath)
    }

    func remove(device: ConnectedDevice, hostBundleID: String, relativePath: String) async throws {
        removedPaths.append(relativePath)
    }
}
