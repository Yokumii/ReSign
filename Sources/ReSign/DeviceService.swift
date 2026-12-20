import Darwin
import Foundation
import NativeBridge

enum DeviceService {
    static func scan(remembered: [RememberedDevice] = []) async throws -> [ConnectedDevice] {
        try await Task.detached(priority: .utility) {
            var error: UnsafeMutablePointer<CChar>?
            let json = rs_devices_json(&error)
            defer { rs_free(error); rs_free(json) }
            guard let json else { throw ReSignError(error.map { String(cString: $0) } ?? "设备枚举失败。") }
            var devices = try JSONDecoder().decode([ConnectedDevice].self, from: Data(String(cString: json).utf8))
            for saved in remembered {
                guard let address = saved.networkAddress else { continue }
                let index = devices.firstIndex { $0.udid == saved.id }
                if let index, devices[index].trusted { continue }
                var connectionError: UnsafeMutablePointer<CChar>?
                let result = rs_network_device_json(saved.id, address, &connectionError)
                defer { rs_free(connectionError); rs_free(result) }
                guard let result else {
                    throw ReSignError(connectionError.map { String(cString: $0) } ?? "IP 设备连接失败。")
                }
                var device = try JSONDecoder().decode(ConnectedDevice.self, from: Data(String(cString: result).utf8))
                if device.name == nil { device.name = saved.name }
                if let index { devices[index] = device } else { devices.append(device) }
            }
            return devices
        }.value
    }

    static func validatedNetworkAddress(_ input: String) throws -> String? {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.isEmpty { return nil }
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        let v4 = address.withCString { inet_pton(AF_INET, $0, &ipv4) } == 1
        let v6 = address.withCString { inet_pton(AF_INET6, $0, &ipv6) } == 1
        guard v4 || v6 else { throw ReSignError("请输入设备的 IPv4 或 IPv6 地址，不要填写协议、端口或网址。") }
        if v4 {
            let value = UInt32(bigEndian: ipv4.s_addr)
            guard value >> 24 != 0, value >> 24 != 127, value >> 24 < 224 else {
                throw ReSignError("请输入设备的单播 IP 地址。")
            }
        } else {
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            guard bytes[0] != 0xff, bytes.contains(where: { $0 != 0 }),
                  !(bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1),
                  !(bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80),
                  !(bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff) else {
                throw ReSignError("请输入设备可路由的单播地址；IPv6 链路本地地址暂不支持。")
            }
        }
        return address
    }

    static func install(ipa: URL, device: ConnectedDevice, bundleID: String, version: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            var error: UnsafeMutablePointer<CChar>?
            let result: Int32
            if let address = device.networkAddress {
                result = address.withCString { rs_install(device.udid, $0, ipa.path, bundleID, version, &error) }
            } else {
                result = rs_install(device.udid, nil, ipa.path, bundleID, version, &error)
            }
            defer { rs_free(error) }
            guard result == 0 else {
                throw ReSignError(error.map { String(cString: $0) } ?? "设备安装失败。")
            }
        }.value
    }
}

struct ContainerEntry: Decodable, Sendable, Equatable {
    let name: String
    let isDirectory: Bool
    let size: UInt64
}

protocol ContainerTransport: Sendable {
    func list(device: ConnectedDevice, hostBundleID: String, relativePath: String) async throws -> [ContainerEntry]
    func readFile(device: ConnectedDevice, hostBundleID: String, relativePath: String, to localURL: URL) async throws
    func pullDirectory(device: ConnectedDevice, hostBundleID: String, relativePath: String, to localURL: URL) async throws -> Int
    func pushDirectory(device: ConnectedDevice, hostBundleID: String, from localURL: URL, to relativePath: String) async throws
    func replaceDirectory(
        device: ConnectedDevice, hostBundleID: String,
        from localURL: URL, stagingPath: String, targetPath: String, backupPath: String
    ) async throws
    func remove(device: ConnectedDevice, hostBundleID: String, relativePath: String) async throws
}

struct DeviceContainerTransport: ContainerTransport {
    func list(device: ConnectedDevice, hostBundleID: String, relativePath: String) async throws -> [ContainerEntry] {
        try validateRelativePath(relativePath, allowEmpty: true)
        return try await Task.detached(priority: .userInitiated) {
            var error: UnsafeMutablePointer<CChar>?
            let json = withOptionalCString(device.networkAddress) { address in
                rs_container_list_json(device.udid, address, hostBundleID, relativePath, &error)
            }
            defer { rs_free(error); rs_free(json) }
            guard let json else {
                throw ReSignError(error.map { String(cString: $0) } ?? "读取容器目录失败。")
            }
            return try JSONDecoder().decode([ContainerEntry].self, from: Data(String(cString: json).utf8))
        }.value
    }

    func readFile(device: ConnectedDevice, hostBundleID: String, relativePath: String, to localURL: URL) async throws {
        try validateRelativePath(relativePath, allowEmpty: false)
        try await Task.detached(priority: .userInitiated) {
            var error: UnsafeMutablePointer<CChar>?
            let result = withOptionalCString(device.networkAddress) { address in
                rs_container_read_file(device.udid, address, hostBundleID, relativePath, localURL.path, &error)
            }
            defer { rs_free(error) }
            guard result == 0 else {
                throw ReSignError(error.map { String(cString: $0) } ?? "读取容器文件失败。")
            }
        }.value
    }

    func pullDirectory(device: ConnectedDevice, hostBundleID: String, relativePath: String, to localURL: URL) async throws -> Int {
        try validateRelativePath(relativePath, allowEmpty: false)
        return try await Task.detached(priority: .userInitiated) {
            var error: UnsafeMutablePointer<CChar>?
            let result = withOptionalCString(device.networkAddress) { address in
                rs_container_pull_dir(device.udid, address, hostBundleID, relativePath, localURL.path, &error)
            }
            defer { rs_free(error) }
            guard result >= 0 else {
                throw ReSignError(error.map { String(cString: $0) } ?? "备份容器目录失败。")
            }
            return Int(result)
        }.value
    }

    func pushDirectory(device: ConnectedDevice, hostBundleID: String, from localURL: URL, to relativePath: String) async throws {
        try validateRelativePath(relativePath, allowEmpty: false)
        try await Task.detached(priority: .userInitiated) {
            var error: UnsafeMutablePointer<CChar>?
            let result = withOptionalCString(device.networkAddress) { address in
                rs_container_push_dir(device.udid, address, hostBundleID, localURL.path, relativePath, &error)
            }
            defer { rs_free(error) }
            guard result == 0 else {
                throw ReSignError(error.map { String(cString: $0) } ?? "上传目录到容器失败。")
            }
        }.value
    }

    func replaceDirectory(
        device: ConnectedDevice, hostBundleID: String,
        from localURL: URL, stagingPath: String, targetPath: String, backupPath: String
    ) async throws {
        try validateRelativePath(stagingPath, allowEmpty: false)
        try validateRelativePath(targetPath, allowEmpty: false)
        try validateRelativePath(backupPath, allowEmpty: false)
        try await Task.detached(priority: .userInitiated) {
            var error: UnsafeMutablePointer<CChar>?
            let result = withOptionalCString(device.networkAddress) { address in
                rs_container_replace_dir(
                    device.udid, address, hostBundleID, localURL.path,
                    stagingPath, targetPath, backupPath, &error)
            }
            defer { rs_free(error) }
            guard result == 0 else {
                throw ReSignError(error.map { String(cString: $0) } ?? "覆盖更新容器应用失败。")
            }
        }.value
    }

    func remove(device: ConnectedDevice, hostBundleID: String, relativePath: String) async throws {
        try validateRelativePath(relativePath, allowEmpty: false)
        try await Task.detached(priority: .userInitiated) {
            var error: UnsafeMutablePointer<CChar>?
            let result = withOptionalCString(device.networkAddress) { address in
                rs_container_remove(device.udid, address, hostBundleID, relativePath, &error)
            }
            defer { rs_free(error) }
            guard result == 0 else {
                throw ReSignError(error.map { String(cString: $0) } ?? "删除容器目录失败。")
            }
        }.value
    }

    private func validateRelativePath(_ path: String, allowEmpty: Bool) throws {
        if path.isEmpty {
            guard allowEmpty else { throw ReSignError("容器路径不能为空。") }
            return
        }
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            throw ReSignError("容器相对路径无效。")
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ReSignError("容器相对路径包含非法组件。")
        }
    }
}

private func withOptionalCString<T>(_ value: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
    if let value { return value.withCString { body($0) } }
    return body(nil)
}
