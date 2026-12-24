import Darwin
import Foundation
import IDevice
import SwiftUI

enum ProbeStepStatus {
    case pending
    case running
    case passed
    case failed
    case info
}

struct ProbeStep: Identifiable {
    let id = UUID()
    var title: String
    var status: ProbeStepStatus = .pending
    var detail: String = ""
}

@MainActor
final class ProbeModel: ObservableObject {
    @Published var steps: [ProbeStep] = [
        ProbeStep(title: "回环 10.7.0.1:49152"),
        ProbeStep(title: "RPPairing 隧道"),
        ProbeStep(title: "RSD Untrusted 服务"),
        ProbeStep(title: "RSDCheckin"),
        ProbeStep(title: "QueryType"),
        ProbeStep(title: "IsHostTrusted"),
        ProbeStep(title: "StartSession")
    ]
    @Published var pairingData: Data?
    @Published var pairingName: String?
    @Published var isRunning = false
    @Published var summary = "导入 RPPairing 文件后开始"
    @Published var logs: [String] = []

    func importPairing(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard data.count > 0, data.count < 512 * 1024 else {
                throw NSError(domain: "Keyhole", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "文件为空或过大"])
            }
            let destination = try FileManager.default
                .url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("RPPairing.plist")
            try data.write(to: destination, options: .atomic)
            pairingData = data
            pairingName = url.lastPathComponent
            summary = "已导入 \(url.lastPathComponent)"
            logs.append("已导入配对文件：\(url.lastPathComponent)（\(data.count) 字节）")
        } catch {
            logs.append("导入失败：\(error.localizedDescription)")
        }
    }

    func run() {
        guard !isRunning else { return }
        guard let pairingData else {
            summary = "请先导入 RPPairing 文件"
            logs.append("没有 RPPairing 文件")
            return
        }
        isRunning = true
        summary = "正在通过 RSD 测试…"
        logs.removeAll()
        steps = steps.map { var item = $0; item.status = .pending; item.detail = ""; return item }

        let log: (String) -> Void = { [weak self] line in
            Task { @MainActor in self?.logs.append(line) }
        }
        let step: (Int, ProbeStepStatus, String) -> Void = { [weak self] index, status, detail in
            Task { @MainActor in
                guard let self, self.steps.indices.contains(index) else { return }
                self.steps[index].status = status
                self.steps[index].detail = detail
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = RSDProbe.run(pairingData: pairingData, log: log, step: step)
            Task { @MainActor in
                self?.isRunning = false
                self?.summary = result
            }
        }
    }
}

private struct ProbeFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum RSDProbe {
    static let untrustedService = "com.apple.mobile.lockdown.remote.untrusted"

    static func run(pairingData: Data,
                    log: @escaping (String) -> Void,
                    step: @escaping (Int, ProbeStepStatus, String) -> Void) -> String {
        step(0, .running, "")
        guard tcpReachable(host: "10.7.0.1", port: 49152) else {
            step(0, .failed, "10.7.0.1:49152 不可达")
            log("请先开启 LocalDevVPN 或 3uFPSync 内置回环")
            return "回环未开启：10.7.0.1:49152 不可达"
        }
        step(0, .passed, "10.7.0.1:49152 可达")

        let hostID: String
        do {
            hostID = try prepareFakeRecord(log: log)
        } catch {
            step(1, .failed, error.localizedDescription)
            return error.localizedDescription
        }

        var pairingFile: OpaquePointer?
        let parseError = pairingData.withUnsafeBytes { buffer in
            rp_pairing_file_from_bytes(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                       UInt(pairingData.count), &pairingFile)
        }
        if let parseError {
            let detail = describe(parseError)
            step(1, .failed, detail)
            return detail
        }
        guard let pairingFile else {
            step(1, .failed, "RPPairing 句柄为空")
            return "RPPairing 句柄为空"
        }
        defer { rp_pairing_file_free(pairingFile) }

        step(1, .running, "")
        var adapter: OpaquePointer?
        var handshake: OpaquePointer?
        var tunnelError: UnsafeMutablePointer<IdeviceFfiError>?
        withSockaddr(ip: "10.7.0.1", port: 49152) { pointer, length in
            tunnelError = "Keyhole".withCString { label in
                tunnel_create_rppairing(pointer, length, label, pairingFile, nil, nil,
                                        &adapter, &handshake)
            }
        }
        if let tunnelError {
            let detail = describe(tunnelError)
            step(1, .failed, detail)
            return detail
        }
        guard let adapter, let handshake else {
            step(1, .failed, "配对隧道句柄为空")
            return "配对隧道句柄为空"
        }
        defer {
            rsd_handshake_free(handshake)
            adapter_free(adapter)
        }
        step(1, .passed, "RPPairing → RSD 已建立")

        step(2, .running, "")
        var service: UnsafeMutablePointer<CRsdService>?
        let serviceError = untrustedService.withCString { name in
            rsd_get_service_info(handshake, name, &service)
        }
        if let serviceError {
            let detail = describe(serviceError)
            step(2, .failed, detail)
            return "RSD 没有 untrusted 服务：\(detail)"
        }
        guard let service else {
            step(2, .failed, "服务信息为空")
            return "RSD 没有 untrusted 服务"
        }
        let port = service.pointee.port
        let remoteXPC = service.pointee.uses_remote_xpc
        let entitlement = service.pointee.entitlement.map { String(cString: $0) } ?? "-"
        log("RSD untrusted：port=\(port) usesRemoteXPC=\(remoteXPC) entitlement=\(entitlement)")
        rsd_free_service(service)
        step(2, .passed, "port \(port) · remoteXPC \(remoteXPC)")

        step(3, .running, "")
        var streamRaw: OpaquePointer?
        if let error = adapter_connect(adapter, port, &streamRaw) {
            let detail = describe(error)
            step(3, .failed, detail)
            return detail
        }
        guard let streamRaw else {
            step(3, .failed, "adapter stream 为空")
            return "adapter stream 为空"
        }
        defer {
            if let inner = innerStreamHandle(streamRaw) {
                _ = adapter_stream_close(inner)
            }
            idevice_stream_free(streamRaw)
        }
        guard let adapterStream = AdapterStream(outer: streamRaw, log: log) else {
            step(3, .failed, "无法解包 adapter stream")
            return "无法解包 adapter stream"
        }

        let checkin: [String: Any] = [
            "Label": "Keyhole",
            "ProtocolVersion": "2",
            "Request": "RSDCheckin"
        ]
        guard let checkinReply = adapterStream.request(checkin) else {
            step(3, .failed, "RSDCheckin 无回复")
            return "RSDCheckin 无回复"
        }
        let firstRequest = (checkinReply["Request"] as? String) ?? "-"
        log("RSDCheckin 第一帧：\(firstRequest)")
        guard let startServiceReply = adapterStream.readPlist(),
              (startServiceReply["Request"] as? String) == "StartService" else {
            step(3, .failed, "RSDCheckin/StartService 握手失败")
            return "RSDCheckin/StartService 握手失败"
        }
        step(3, .passed, "RSDCheckin → StartService")

        step(4, .running, "")
        guard let query = adapterStream.request(["Label": "Keyhole", "Request": "QueryType"]) else {
            step(4, .failed, "QueryType 无回复")
            return "QueryType 无回复"
        }
        let queryText = query["__raw"] as? String ?? ""
        let queryOK = queryText.contains("com.apple.mobile.lockdown")
        log("QueryType：\(queryText.prefix(300))")
        step(4, queryOK ? .passed : .failed, queryOK ? "lockdownd 已响应" : "未返回 lockdown 类型")
        if !queryOK { return "QueryType 未返回 lockdown 类型" }

        step(5, .running, "")
        let trusted: [String: Any] = [
            "Label": "Keyhole",
            "Request": "IsHostTrusted",
            "HostID": hostID,
            "Options": ["IgnoreUntrustedList": true]
        ]
        guard let trustedReply = adapterStream.request(trusted) else {
            step(5, .failed, "IsHostTrusted 无回复")
            return "IsHostTrusted 无回复"
        }
        let trustedText = trustedReply["__raw"] as? String ?? ""
        log("IsHostTrusted：\(trustedText.prefix(500))")
        let trustedOK = trustedText.lowercased().contains("trusted")
            && !trustedText.lowercased().contains("error")
        step(5, trustedOK ? .passed : .failed, trustedOK ? "IgnoreUntrustedList 被接受" : "未返回 trusted")
        if !trustedOK { return "IsHostTrusted 失败" }

        step(6, .running, "")
        let session: [String: Any] = [
            "Label": "Keyhole",
            "Request": "StartSession",
            "HostID": hostID,
            "SystemBUID": "00000000-0000-0000-0000-000000000000"
        ]
        guard let sessionReply = adapterStream.request(session) else {
            step(6, .failed, "StartSession 无回复")
            return "StartSession 无回复"
        }
        let sessionText = sessionReply["__raw"] as? String ?? ""
        log("StartSession：\(sessionText.prefix(500))")
        let sessionOK = sessionText.lowercased().contains("enablesessionssl")
            || sessionText.lowercased().contains("session")
        step(6, sessionOK ? .passed : .failed, sessionOK ? "StartSession 已返回" : "StartSession 失败")
        return sessionOK ? "StartSession 已返回，请查看日志" : "StartSession 失败"
    }

    private static func prepareFakeRecord(log: (String) -> Void) throws -> String {
        let documents = try FileManager.default.url(for: .documentDirectory,
                                                    in: .userDomainMask,
                                                    appropriateFor: nil,
                                                    create: true)
        let path = documents.path
        let relative: String
        if path.hasPrefix("/private/var/") {
            relative = String(path.dropFirst("/private/var/".count))
        } else if path.hasPrefix("/var/") {
            relative = String(path.dropFirst("/var/".count))
        } else {
            throw ProbeFailure(message: "无法计算 App 容器相对路径")
        }

        let hostID = "./../../../../" + relative + "/fake_pairing"
        let record: [String: Any] = [
            "HostID": hostID,
            "SystemBUID": "00000000-0000-0000-0000-000000000000",
            "HostCertificate": Data([0x30, 0x82, 0x00, 0x00]),
            "HostPrivateKey": Data([0x30, 0x82, 0x00, 0x00]),
            "RootCertificate": Data([0x30, 0x82, 0x00, 0x00]),
            "RootPrivateKey": Data([0x30, 0x82, 0x00, 0x00]),
            "DeviceCertificate": Data([0x30, 0x82, 0x00, 0x00]),
            "DevicePublicKey": Data([0x30, 0x82, 0x00, 0x00]),
            "EscrowBag": Data([0x00]),
            "WiFiMACAddress": "00:11:22:33:44:55",
            "UDID": "0000000000000000000000000000000000000000"
        ]
        let url = documents.appendingPathComponent("fake_pairing.plist")
        let data = try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
        log("假配对记录：\(url.path)")
        log("HostID：\(hostID)")
        return hostID
    }

    private static func tcpReachable(host: String, port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else { return false }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS || errno == EWOULDBLOCK else { return false }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, 1200) > 0 else { return false }
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0 else { return false }
        return soError == 0
    }

    private static func withSockaddr(ip: String, port: UInt16,
                                     _ body: (UnsafePointer<sockaddr>, socklen_t) -> Void) {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        _ = ip.withCString { inet_pton(AF_INET, $0, &address.sin_addr) }
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private static func describe(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let text = AfcError.describe(error)
        idevice_error_free(error)
        return text
    }

    private static func innerStreamHandle(_ opaque: OpaquePointer) -> OpaquePointer? {
        guard let raw = UnsafeMutableRawPointer(bitPattern: UInt(bitPattern: opaque)) else { return nil }
        let inner = raw.assumingMemoryBound(to: UnsafeMutableRawPointer?.self).pointee
        guard let inner else { return nil }
        return OpaquePointer(inner)
    }
}

private enum AfcError {
    static func describe(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let code = error.pointee.code
        if let message = error.pointee.message {
            return "code=\(code) \(String(cString: message))"
        }
        return "code=\(code)"
    }
}

final class AdapterStream {
    private let outer: OpaquePointer
    private let inner: OpaquePointer
    private let log: (String) -> Void

    init?(outer: OpaquePointer, log: @escaping (String) -> Void) {
        guard let raw = UnsafeMutableRawPointer(bitPattern: UInt(bitPattern: outer)) else { return nil }
        guard let pointer = raw.assumingMemoryBound(to: UnsafeMutableRawPointer?.self).pointee else {
            return nil
        }
        self.outer = outer
        self.inner = OpaquePointer(pointer)
        self.log = log
    }

    func request(_ object: [String: Any]) -> [String: Any]? {
        guard let body = try? PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0) else {
            return nil
        }
        var length = UInt32(body.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        guard send(frame) else { return nil }
        guard let data = readFrame() else { return nil }
        let text = String(data: data, encoding: .utf8) ?? ""
        var result: [String: Any] = ["__raw": text]
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let dictionary = plist as? [String: Any] {
            result = dictionary
            result["__raw"] = text
        }
        return result
    }

    func readPlist() -> [String: Any]? {
        guard let data = readFrame() else { return nil }
        let text = String(data: data, encoding: .utf8) ?? ""
        var result: [String: Any] = ["__raw": text]
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let dictionary = plist as? [String: Any] {
            result = dictionary
            result["__raw"] = text
        }
        return result
    }

    private func send(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        let error = bytes.withUnsafeBufferPointer { buffer in
            adapter_send(inner, buffer.baseAddress, UInt(buffer.count))
        }
        if let error {
            log("adapter_send 失败：\(AfcError.describe(error))")
            idevice_error_free(error)
            return false
        }
        return true
    }

    private func readFrame() -> Data? {
        guard let header = readExactly(4) else { return nil }
        let length = header.withUnsafeBytes { raw -> UInt32 in
            UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self))
        }
        guard length > 0, length < 1_048_576 else { return nil }
        return readExactly(Int(length))
    }

    private func readExactly(_ count: Int) -> Data? {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while result.count < count {
            var received: UInt = 0
            let error = adapter_recv(inner, &buffer, &received, UInt(buffer.count))
            if let error {
                log("adapter_recv 失败：\(AfcError.describe(error))")
                idevice_error_free(error)
                return nil
            }
            guard received > 0 else { return nil }
            result.append(contentsOf: buffer[0..<Int(received)])
        }
        return result
    }
}
