import Combine
import Darwin
import Foundation

struct PingObservation: Identifiable {
    let id = UUID()
    let date = Date()
    let milliseconds: Double?
    let result: String
    let segment: Int
}

@MainActor
final class PingMonitor: ObservableObject {
    @Published var target = "1.1.1.1"
    @Published private(set) var status = "准备就绪"
    @Published private(set) var samples: [PingObservation] = []
    @Published private(set) var running = false
    private var measurement: Task<Void, Never>?

    private var rtts: [Double] { samples.compactMap(\.milliseconds) }
    var averageRTT: Double? { rtts.isEmpty ? nil : rtts.reduce(0, +) / Double(rtts.count) }
    var timeoutRate: Double? {
        let timeouts = samples.filter { $0.result == "超时" }.count
        let count = rtts.count + timeouts
        return count == 0 ? nil : Double(timeouts) * 100 / Double(count)
    }
    var jitter: Double? {
        let differences = zip(samples, samples.dropFirst()).compactMap { previous, current -> Double? in
            guard let a = previous.milliseconds, let b = current.milliseconds else { return nil }
            return abs(b - a)
        }
        return differences.isEmpty ? nil : differences.reduce(0, +) / Double(differences.count)
    }

    func start(interface: String? = nil, limit: Int? = nil, showTargetInStatus: Bool = true) {
        guard !running else { return }
        let input = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = input.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(scoped.first ?? "")
        let ipv6 = host.contains(":")
        let validScope = scoped.count == 1 || (ipv6 && scoped.count == 2 && !scoped[1].isEmpty && String(scoped[1]) == interface)
        let pattern = ipv6 ? "^[0-9A-Fa-f:.]+$" : "^[A-Za-z0-9.-]+$"
        guard validScope, !host.isEmpty, input.utf8.count <= 253,
              host.range(of: pattern, options: .regularExpression) != nil else {
            status = "请输入域名或 IP 地址"
            return
        }

        samples = []
        running = true
        status = "正在解析目标"
        measurement = Task { [weak self] in
            let address = await Task.detached { ICMPEcho.resolve(input, family: ipv6 ? AF_INET6 : AF_INET) }.value
            guard !Task.isCancelled else { return }
            guard let address else {
                self?.stop()
                self?.status = "无法解析目标地址"
                return
            }
            self?.status = showTargetInStatus ? "监测中 · \(address.label)" : "检测中"
            var sequence: UInt16 = 0
            var segment = 0
            while !Task.isCancelled {
                sequence &+= 1
                let currentSequence = sequence
                let result = await Task.detached { ICMPEcho.probe(address, sequence: currentSequence, interface: interface) }.value
                guard !Task.isCancelled else { return }
                self?.append(result, segment: segment)
                if let limit, Int(sequence) >= limit {
                    self?.measurement = nil
                    self?.running = false
                    if let self {
                        if samples.contains(where: { $0.milliseconds != nil }) {
                            status = "检测完成"
                        } else if samples.allSatisfy({ $0.result == "超时" }) {
                            status = "没有收到 Echo 回复"
                        } else {
                            status = "探测发生错误"
                        }
                    }
                    return
                }
                if result.milliseconds == nil { segment += 1 }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func append(_ result: ICMPEcho.Result, segment: Int) {
        samples.append(PingObservation(milliseconds: result.milliseconds, result: result.label, segment: segment))
        if samples.count > 60 { samples.removeFirst() }
    }

    func clear() {
        stop()
        samples = []
        status = "准备就绪"
    }

    func stop() {
        guard running else { return }
        measurement?.cancel()
        measurement = nil
        running = false
        status = "已停止"
    }
}

enum ICMPEcho {
    struct Address: Sendable {
        let value: sockaddr_storage
        let family: Int32
        let length: socklen_t
        let label: String
    }

    enum Result: Sendable {
        case reply(Double)
        case timeout
        case error(Int32)

        var milliseconds: Double? {
            guard case .reply(let value) = self else { return nil }
            return value
        }

        var label: String {
            switch self {
            case .reply(let value): return String(format: "%.1f ms", value)
            case .timeout: return "超时"
            case .error(let code): return String(cString: strerror(code))
            }
        }
    }

    static func resolve(_ host: String, family: Int32 = AF_INET) -> Address? {
        var hints = addrinfo()
        hints.ai_family = family
        hints.ai_socktype = SOCK_DGRAM
        var response: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &response) == 0, let response else { return nil }
        defer { freeaddrinfo(response) }
        let length = response.pointee.ai_addrlen
        guard let address = response.pointee.ai_addr, length <= MemoryLayout<sockaddr_storage>.size else { return nil }
        var value = sockaddr_storage()
        withUnsafeMutableBytes(of: &value) { destination in
            destination.copyBytes(from: UnsafeRawBufferPointer(start: address, count: Int(length)))
        }
        var label = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, length, &label, socklen_t(label.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return Address(value: value, family: family, length: length, label: String(cString: label))
    }

    static func probe(_ address: Address, sequence: UInt16, interface: String? = nil) -> Result {
        let ipv6 = address.family == AF_INET6
        let fd = socket(address.family, SOCK_DGRAM, ipv6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP)
        guard fd >= 0 else { return .error(errno) }
        defer { close(fd) }
        if let interface {
            var index = if_nametoindex(interface)
            guard index != 0 else { return .error(ENODEV) }
            let level = ipv6 ? IPPROTO_IPV6 : IPPROTO_IP
            let option = ipv6 ? IPV6_BOUND_IF : IP_BOUND_IF
            guard setsockopt(fd, level, option, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                return .error(errno)
            }
        }

        let nonce = UInt64.random(in: .min ... .max).bigEndian
        let identifier = UInt16.random(in: .min ... .max)
        var packet: [UInt8] = [
            ipv6 ? 128 : 8, 0, 0, 0, UInt8(identifier >> 8), UInt8(truncatingIfNeeded: identifier),
            UInt8(sequence >> 8), UInt8(truncatingIfNeeded: sequence)
        ]
        packet.append(contentsOf: withUnsafeBytes(of: nonce) { Array($0) })
        // The IPv6 datagram socket supplies the ICMPv6 pseudo-header checksum.
        if !ipv6 {
            let sum = stride(from: 0, to: packet.count, by: 2).reduce(UInt32(0)) {
                $0 + (UInt32(packet[$1]) << 8 | UInt32(packet[$1 + 1]))
            }
            let folded = (sum & 0xffff) + (sum >> 16)
            let checksum = ~UInt16(truncatingIfNeeded: (folded & 0xffff) + (folded >> 16))
            packet[2] = UInt8(checksum >> 8)
            packet[3] = UInt8(truncatingIfNeeded: checksum)
        }

        var destination = address.value
        let clock = ContinuousClock()
        let start = clock.now
        let count = withUnsafePointer(to: &destination) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, packet, packet.count, 0, $0, address.length)
            }
        }
        guard count == packet.count else { return .error(errno) }

        let deadline = start.advanced(by: .seconds(1))
        var bytes = [UInt8](repeating: 0, count: 512)
        while clock.now < deadline {
            let remaining = clock.now.duration(to: deadline).components
            let timeout = max(1, Int32(remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000))
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, timeout)
            if ready == 0 { return .timeout }
            if ready < 0 {
                if errno == EINTR { continue }
                return .error(errno)
            }
            var source = sockaddr_storage()
            var sourceSize = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let received = withUnsafeMutablePointer(to: &source) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &bytes, bytes.count, MSG_DONTWAIT, $0, &sourceSize)
                }
            }
            if received < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return .error(errno)
            }
            guard received >= packet.count, Int32(source.ss_family) == address.family else { continue }
            let offset = !ipv6 && bytes[0] >> 4 == 4 ? Int(bytes[0] & 0xf) * 4 : 0
            var sourceLabel = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let hasSource = withUnsafePointer(to: &source) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getnameinfo($0, sourceSize, &sourceLabel, socklen_t(sourceLabel.count), nil, 0, NI_NUMERICHOST) == 0
                }
            }
            guard hasSource else { continue }
            let sourceIP = String(cString: sourceLabel)
            let replyType: UInt8 = ipv6 ? 129 : 0
            guard received >= offset + packet.count, sourceIP == address.label,
                  bytes[offset] == replyType, bytes[offset + 1] == 0,
                  bytes[(offset + 6)..<(offset + packet.count)].elementsEqual(packet.dropFirst(6)) else { continue }
            let elapsed = start.duration(to: clock.now).components
            return .reply(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
        }
        return .timeout
    }
}
