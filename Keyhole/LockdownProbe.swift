import Darwin
import Foundation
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
        ProbeStep(title: "创建假配对记录"),
        ProbeStep(title: "直连 lockdownd"),
        ProbeStep(title: "QueryType"),
        ProbeStep(title: "IsHostTrusted"),
        ProbeStep(title: "StartSession")
    ]
    @Published var isRunning = false
    @Published var summary = "尚未运行"
    @Published var logs: [String] = []

    func run() {
        guard !isRunning else { return }
        isRunning = true
        summary = "正在运行…"
        logs.removeAll()
        steps = steps.map { var item = $0; item.status = .pending; item.detail = ""; return item }

        let log: (String) -> Void = { [weak self] line in
            Task { @MainActor in
                self?.logs.append(line)
            }
        }
        let step: (Int, ProbeStepStatus, String) -> Void = { [weak self] index, status, detail in
            Task { @MainActor in
                guard let self, self.steps.indices.contains(index) else { return }
                self.steps[index].status = status
                self.steps[index].detail = detail
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = LockdownProbe.run(log: log, step: step)
            Task { @MainActor in
                self?.isRunning = false
                self?.summary = result
            }
        }
    }
}

struct ProbeReachability {
    let interface: String
    let address: String
}

enum LegacyCode {

    static func candidates() -> [ProbeReachability] {
        var result: [ProbeReachability] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let entry = pointer.pointee
            defer { cursor = entry.ifa_next }
            guard let addr = entry.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: entry.ifa_name)
            guard (name.hasPrefix("en") || name.hasPrefix("bridge")) && !name.hasPrefix("ap") else { continue }
            let flags = entry.ifa_flags
            guard flags & UInt32(IFF_UP) != 0,
                  flags & UInt32(IFF_LOOPBACK) == 0,
                  flags & UInt32(IFF_POINTOPOINT) == 0 else { continue }

            var sin = sockaddr_in()
            withUnsafeMutableBytes(of: &sin) { dst in
                let length = min(Int(addr.pointee.sa_len), dst.count)
                dst.copyBytes(from: UnsafeRawBufferPointer(start: UnsafeRawPointer(addr), count: length))
            }
            var raw = sin.sin_addr
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &raw, &text, socklen_t(text.count)) != nil else { continue }
            let ip = String(cString: text)
            guard !ip.hasPrefix("127."), !ip.hasPrefix("169.254.") else { continue }
            result.append(ProbeReachability(interface: name, address: ip))
        }
        return result.sorted { lhs, rhs in
            if lhs.interface == "en0" { return true }
            if rhs.interface == "en0" { return false }
            return lhs.interface < rhs.interface
        }
    }

    static func openSocket(to candidate: ProbeReachability,
                           port: UInt16 = 62078,
                           timeoutMs: Int32 = 2500) -> Int32? {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var ok = false
        defer { if !ok { close(fd) } }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var v6only: Int32 = 0
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else { return nil }

        var loIndex = if_nametoindex("lo0")
        guard loIndex != 0,
              setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loIndex,
                         socklen_t(MemoryLayout<UInt32>.size)) == 0 else { return nil }

        var dest = sockaddr_in6()
        dest.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        dest.sin6_family = sa_family_t(AF_INET6)
        dest.sin6_port = port.bigEndian
        let mapped = "::ffff:\(candidate.address)"
        guard mapped.withCString({ inet_pton(AF_INET6, $0, &dest.sin6_addr) }) == 1 else { return nil }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let rc = withUnsafePointer(to: &dest) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if rc != 0 {
            let error = errno
            if error != EINPROGRESS && error != EWOULDBLOCK { return nil }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, timeoutMs) > 0 else { return nil }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0,
                  soError == 0 else { return nil }
        }

        _ = fcntl(fd, F_SETFL, flags)
        ok = true
        return fd
    }
}

enum LockdownProbe {
    static func run(log: @escaping (String) -> Void,
                    step: @escaping (Int, ProbeStepStatus, String) -> Void) -> String {
        step(0, .running, "")
        let prepared = prepareFakeRecord(log: log)
        step(0, prepared.ok ? .passed : .failed, prepared.detail)
        guard prepared.ok, let hostID = prepared.hostID else {
            return prepared.detail
        }

        step(1, .running, "")
        guard let candidate = LegacyCode.candidates().first else {
            step(1, .failed, "没有 Wi-Fi 或个人热点地址")
            return "没有 Wi-Fi 或个人热点地址"
        }
        guard let fd = LegacyCode.openSocket(to: candidate) else {
            step(1, .failed, "无法连接 62078")
            return "无法连接 62078"
        }
        defer { close(fd) }
        step(1, .passed, "\(candidate.interface) \(candidate.address) → 62078")

        let socket = RawLockdownSocket(fd: fd)
        let query = ["Label": "KeyholeProbe", "Request": "QueryType"] as [String: Any]
        step(2, .running, "")
        if let response = socket.request(query, log: log) {
            let text = String(data: response, encoding: .utf8) ?? ""
            let passed = text.contains("com.apple.mobile.lockdown")
            step(2, passed ? .passed : .failed, passed ? "收到 lockdown QueryType" : firstJSONError(response) ?? "响应异常")
            if !passed {
                log("QueryType 响应：\(text.prefix(400))")
            }
        } else {
            step(2, .failed, "连接被 lockdownd 重置或读取失败")
            log("QueryType 失败（可能是 iOS 27.2 的 direct reset）")
            return "QueryType 失败：lockdownd 重置了直连"
        }

        let trustedRequest: [String: Any] = [
            "Label": "KeyholeProbe",
            "Request": "IsHostTrusted",
            "HostID": hostID,
            "Options": ["IgnoreUntrustedList": true]
        ]
        step(3, .running, "")
        if let response = socket.request(trustedRequest, log: log) {
            let text = String(data: response, encoding: .utf8) ?? ""
            let passed = text.lowercased().contains("trusted") && !text.lowercased().contains("error")
            step(3, passed ? .passed : .failed, passed ? "IgnoreUntrustedList 被接受" : firstJSONError(response) ?? "返回非 trusted")
            log("IsHostTrusted 响应：\(text.prefix(500))")
        } else {
            step(3, .failed, "IsHostTrusted 连接失败")
            return "IsHostTrusted 失败"
        }

        let sessionRequest: [String: Any] = [
            "Label": "KeyholeProbe",
            "Request": "StartSession",
            "HostID": hostID,
            "SystemBUID": "00000000-0000-0000-0000-000000000000"
        ]
        step(4, .running, "")
        if let response = socket.request(sessionRequest, log: log) {
            let text = String(data: response, encoding: .utf8) ?? ""
            let passed = text.lowercased().contains("enablesessionssl") || text.lowercased().contains("session")
            step(4, passed ? .passed : .failed, passed ? "StartSession 返回成功" : firstJSONError(response) ?? "StartSession 返回异常")
            log("StartSession 响应：\(text.prefix(500))")
            return passed ? "StartSession 已返回；请查看日志确认是否进入 TLS 阶段" : "StartSession 未成功"
        } else {
            step(4, .failed, "StartSession 连接失败")
            return "StartSession 失败"
        }
    }

    private static func prepareFakeRecord(log: (String) -> Void) -> (ok: Bool, detail: String, hostID: String?) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let path = documents.path
        let relative: String
        if path.hasPrefix("/private/var/") {
            relative = String(path.dropFirst("/private/var/".count))
        } else if path.hasPrefix("/var/") {
            relative = String(path.dropFirst("/var/".count))
        } else {
            return (false, "无法计算 App 容器相对路径", nil)
        }

        // Pair record path is <root>/Library/Lockdown/pair_records/<HostID>.plist.
        // Starting with "./" passes the naive ".." prefix check, then climbs
        // out of the pair_records directory into this app's Documents.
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
        guard let data = try? PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0),
              (try? data.write(to: url, options: .atomic)) != nil else {
            return (false, "写入假配对记录失败", nil)
        }
        log("假配对记录：\(url.path)")
        log("HostID：\(hostID)")
        return (true, "已写入 \(url.lastPathComponent)", hostID)
    }

    private static func firstJSONError(_ data: Data) -> String? {
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = object as? [String: Any] else { return nil }
        if let error = dict["Error"] as? String { return error }
        if let error = dict["Error"] { return String(describing: error) }
        return nil
    }
}

final class RawLockdownSocket {
    private let fd: Int32

    init(fd: Int32) {
        self.fd = fd
    }

    func request(_ object: [String: Any], log: (String) -> Void) -> Data? {
        guard let body = try? PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0) else {
            return nil
        }
        var length = UInt32(body.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        guard sendAll(frame) else { return nil }
        return readFrame()
    }

    private func sendAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let written = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                if written > 0 {
                    offset += written
                    continue
                }
                if errno == EINTR { continue }
                return false
            }
            return true
        }
    }

    private func readExactly(_ count: Int, timeoutMs: Int32 = 2500) -> Data? {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while result.count < count {
            let remaining = Int32(max(1, deadline.timeIntervalSinceNow * 1000))
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let polled = poll(&descriptor, 1, remaining)
            if polled <= 0 { return nil }
            let wanted = min(buffer.count, count - result.count)
            let got = recv(fd, &buffer, wanted, 0)
            if got <= 0 { return nil }
            result.append(contentsOf: buffer[0..<got])
        }
        return result
    }

    private func readFrame() -> Data? {
        guard let header = readExactly(4) else { return nil }
        let length = header.withUnsafeBytes { raw -> UInt32 in
            let value = raw.loadUnaligned(as: UInt32.self)
            return UInt32(bigEndian: value)
        }
        guard length > 0, length < 1_048_576 else { return nil }
        return readExactly(Int(length))
    }
}
