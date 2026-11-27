import Charts
import Darwin
import Network
import SwiftUI

@main
struct NetPulseIOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var speed = SpeedStore()
    @StateObject private var quality = PingMonitor()

    var body: some Scene {
        WindowGroup {
            TabView {
                NavigationStack { QualityScreen(monitor: quality) }
                    .tabItem { Label("质量", systemImage: "waveform.path.ecg") }
                NavigationStack { SpeedScreen(speed: speed) }
                    .tabItem { Label("测速", systemImage: "speedometer") }
                NavigationStack { NetworkScreen() }
                    .tabItem { Label("本机", systemImage: "iphone") }
            }
            .background(alignment: .topLeading) {
                SpeedWebHost(engine: speed.webEngine)
                    .frame(width: 4, height: 4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    quality.stop()
                    speed.stop()
                }
            }
        }
    }
}

private struct QualityScreen: View {
    @ObservedObject var monitor: PingMonitor

    var body: some View {
        List {
            Section {
                TextField("域名或 IP 地址", text: $monitor.target)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(monitor.running)
                    .accessibilityLabel("域名或 IP 地址")
                    .submitLabel(.go)
                    .onSubmit { monitor.start() }
                Button(monitor.running ? "停止监测" : "开始监测",
                       systemImage: monitor.running ? "stop.fill" : "play.fill") {
                    if monitor.running { monitor.stop() } else { monitor.start() }
                }
            } footer: {
                Text("使用 ICMP Echo。域名默认解析 IPv4，也可直接输入 IPv6。超时计入丢包率，发送失败单独列出。锁屏或切到后台时停止。")
            }
            Section("最近 60 次探测") {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { highlights }
                    VStack(alignment: .leading, spacing: 12) { highlights }
                }
                LabeledContent("状态", value: monitor.status)
            }
            Section("RTT 趋势") {
                if monitor.samples.contains(where: { $0.milliseconds != nil }) {
                    Chart(monitor.samples) { sample in
                        if let milliseconds = sample.milliseconds {
                            LineMark(x: .value("时间", sample.date), y: .value("RTT", milliseconds),
                                     series: .value("连续回复", sample.segment))
                            PointMark(x: .value("时间", sample.date), y: .value("RTT", milliseconds))
                        }
                    }
                    .chartYAxisLabel("ms")
                    .frame(height: 160)
                    .accessibilityLabel("最近 Ping 往返时延")
                }
                if monitor.samples.isEmpty {
                    Text("开始监测后显示探测结果").foregroundStyle(.secondary)
                } else {
                    ForEach(monitor.samples.suffix(5).reversed()) { sample in
                        LabeledContent(sample.date.formatted(date: .omitted, time: .standard), value: sample.result)
                    }
                }
            }
        }
        .navigationTitle("质量监测")
    }

    @ViewBuilder private var highlights: some View {
        metric("丢包率", monitor.timeoutRate, unit: "%", color: .pink)
        metric("平均 RTT", monitor.averageRTT, unit: " ms", color: .blue)
        metric("抖动", monitor.jitter, unit: " ms", color: .orange)
    }

    private func metric(_ title: String, _ number: Double?, unit: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(number.map { $0.formatted(.number.precision(.fractionLength(1))) + unit } ?? "—")
                .font(.title3.bold().monospacedDigit()).foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct SpeedScreen: View {
    @ObservedObject var speed: SpeedStore

    var body: some View {
        List {
            Section {
                Picker("数据预算", selection: $speed.budgetMB) {
                    Text("64 MB").tag(64)
                    Text("256 MB").tag(256)
                }.disabled(speed.running || speed.stopping)
                Button(speed.running ? "停止测速" : "开始测速",
                       systemImage: speed.running ? "stop.fill" : "play.fill") {
                    if speed.running { speed.stop() } else { speed.begin() }
                }.disabled(speed.stopping)
            } header: {
                Text("Cloudflare")
            } footer: {
                Text("测速会消耗流量。预算按请求载荷计算，协议开销和重传另计。")
            }
            Section(speed.phase) {
                LabeledContent("下载", value: display("download", divisor: 1_000_000, unit: "Mbps"))
                LabeledContent("上传", value: display("upload", divisor: 1_000_000, unit: "Mbps"))
                LabeledContent("空闲时延", value: display("latency"))
                LabeledContent("下载负载时延", value: display("downLoadedLatency"))
                LabeledContent("上传负载时延", value: display("upLoadedLatency"))
                LabeledContent("抖动", value: display("jitter"))
                if !speed.samples.isEmpty {
                    Chart(speed.samples) { sample in
                        PointMark(x: .value("时间", sample.date),
                                  y: .value("吞吐（Mbps）", sample.bps / 1_000_000))
                            .foregroundStyle(by: .value("方向", sample.kind == "download" ? "下载" : "上传"))
                    }
                    .chartYAxisLabel("Mbps")
                    .frame(height: 160)
                    .accessibilityLabel("上下载吞吐采样")
                }
                Text(speed.notice).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("网络测速")
    }

    private func display(_ key: String, divisor: Double = 1, unit: String = "ms") -> String {
        guard let value = speed.summary.values[key] else { return "—" }
        return (value / divisor).formatted(.number.precision(.fractionLength(1))) + " " + unit
    }
}

private struct NetworkScreen: View {
    private static let gatewayProbeCount = 10
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var network = NetworkStatus()
    @StateObject private var link = PingMonitor()
    @State private var resolvedGateway: (revision: UUID, address: String?)?

    var body: some View {
        List {
            if let path = network.path {
                Section("网络连接") {
                    LabeledContent("状态", value: path.status == .satisfied ? "可用" : "不可用")
                    LabeledContent("接入类型", value: network.connection.title)
                    addressRow("IPv4", network.ipv4Addresses)
                }
                linkQuality(path)
            } else {
                ProgressView("读取网络状态")
            }
        }
        .navigationTitle("本机网络")
        .task { await network.observe() }
        .task(id: network.connection.interfaceType) {
            await network.observeGateways(on: network.connection.interfaceType)
        }
        .task(id: network.routeRevision) { await refreshGateway() }
        .refreshable { network.refreshAddresses() }
        .onDisappear { link.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { link.stop() }
            if phase == .active { network.refreshAddresses() }
        }
    }

    private func linkQuality(_ path: NWPath) -> some View {
        let interface = network.probeInterface
        let current = resolvedGateway.flatMap { $0.revision == network.routeRevision ? $0 : nil }
        let gateway = current?.address
        return Section {
            if let gateway, let interface {
                Button(link.running ? "停止 Ping" : "网关 Ping",
                       systemImage: link.running ? "stop.fill" : "waveform.path.ecg") {
                    if link.running {
                        link.stop()
                    } else {
                        link.target = gateway
                        link.start(interface: interface, limit: Self.gatewayProbeCount, showTargetInStatus: false)
                    }
                }
            } else if path.status != .satisfied {
                Text("当前没有可用的网络连接").foregroundStyle(.secondary)
            } else if current == nil {
                ProgressView("正在读取网关")
            } else {
                Text("未识别到可探测的网关").foregroundStyle(.secondary)
            }
            if gateway == link.target, !link.samples.isEmpty || link.running || link.status != "准备就绪" {
                if !link.target.contains(":") {
                    LabeledContent("Ping 目标", value: link.target)
                }
                LabeledContent("检测状态", value: "\(link.status) · \(link.samples.count)/\(Self.gatewayProbeCount)")
                if !link.samples.isEmpty {
                    LabeledContent("平均 RTT", value: linkMetric(link.averageRTT, unit: " ms"))
                    LabeledContent("抖动", value: linkMetric(link.jitter, unit: " ms"))
                    LabeledContent("超时率", value: linkMetric(link.timeoutRate, unit: "%"))
                    if let error = link.samples.last(where: { $0.milliseconds == nil && $0.result != "超时" }) {
                        LabeledContent("探测错误", value: error.result)
                    }
                }
            }
        } header: {
            Text("链路检测")
        }
    }

    private func addressRow(_ title: String, _ addresses: [String]) -> some View {
        LabeledContent(title) {
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(addresses.isEmpty ? ["—"] : addresses, id: \.self) { address in
                    Text(address).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
            }
        }
    }

    private func refreshGateway() async {
        guard !Task.isCancelled else { return }
        let revision = network.routeRevision
        link.clear()
        let address = await network.resolveGateway()
        guard !Task.isCancelled, network.routeRevision == revision else { return }
        resolvedGateway = (revision, address)
    }

    private func linkMetric(_ value: Double?, unit: String) -> String {
        value.map { $0.formatted(.number.precision(.fractionLength(1))) + unit } ?? "—"
    }

}

@MainActor
private final class NetworkStatus: ObservableObject {
    enum Connection {
        case wifi, cellular, ethernet, other, unavailable

        init(path: NWPath) {
            guard path.status == .satisfied else { self = .unavailable; return }
            if path.usesInterfaceType(.wifi) { self = .wifi }
            else if path.usesInterfaceType(.cellular) { self = .cellular }
            else if path.usesInterfaceType(.wiredEthernet) { self = .ethernet }
            else { self = .other }
        }

        var title: String {
            switch self {
            case .wifi: return "Wi-Fi"
            case .cellular: return "移动网络"
            case .ethernet: return "有线网络"
            case .other: return "其他"
            case .unavailable: return "—"
            }
        }

        var interfaceType: NWInterface.InterfaceType? {
            switch self {
            case .wifi: return .wifi
            case .cellular: return .cellular
            case .ethernet: return .wiredEthernet
            case .other, .unavailable: return nil
            }
        }
    }

    @Published private(set) var path: NWPath?
    @Published private(set) var ipv4Addresses: [String] = []
    @Published private(set) var routeRevision = UUID()
    @Published private var interfacePath: NWPath?
    private(set) var probeInterface: String?
    private var localAddresses: Set<String> = []

    func resolveGateway() async -> String? {
        guard let path, path.status == .satisfied, let interface = probeInterface else { return nil }
        let families = [(AF_INET, path.supportsIPv4), (AF_INET6, path.supportsIPv6)]
        for (family, supported) in families where supported {
            if let gateway = gateway(family: family) { return gateway }
            let routes = await Task.detached {
                DefaultRoutes.lookup(interface: interface, family: family)
            }.value
            guard !Task.isCancelled else { return nil }
            if case .gateways(let addresses) = routes {
                let candidates = Set(addresses.compactMap { gatewayTarget($0, interface: interface) })
                if candidates.count == 1 { return candidates.first }
            }
        }
        return nil
    }

    private func gateway(family: Int32) -> String? {
        guard let interface = probeInterface else { return nil }
        if let interfacePath, interfacePath.status == .satisfied,
           interfacePath.availableInterfaces.contains(where: { $0.name == interface }),
           let address = gateway(in: interfacePath, interface: interface, family: family) {
            return address
        }
        return path.flatMap { gateway(in: $0, interface: interface, family: family) }
    }

    private func gateway(in path: NWPath, interface: String, family: Int32) -> String? {
        var scoped: Set<String> = []
        var unscoped: Set<String> = []
        for endpoint in path.gateways {
            let host: NWEndpoint.Host
            switch endpoint {
            case .hostPort(let value, _):
                host = value
            case .opaque(let raw):
                guard nw_endpoint_get_type(raw) == nw_endpoint_type_address else { continue }
                host = NWEndpoint.Host(String(cString: nw_endpoint_get_hostname(raw)))
            default:
                continue
            }
            let ip: String
            switch host {
            case .ipv4(let address) where family == AF_INET:
                guard let plain = IPv4Address(address.rawValue) else { continue }
                ip = plain.debugDescription
            case .ipv6(let address) where family == AF_INET6:
                guard let plain = IPv6Address(address.rawValue) else { continue }
                ip = plain.debugDescription
            default:
                continue
            }
            guard let target = gatewayTarget(ip, interface: interface) else { continue }
            if let name = endpoint.interface?.name {
                if name == interface { scoped.insert(target) }
            } else {
                unscoped.insert(target)
            }
        }
        let candidates = scoped.isEmpty ? unscoped : scoped
        return candidates.count == 1 ? candidates.first : nil
    }
    private func gatewayTarget(_ address: String, interface: String) -> String? {
        let plain = String(address.prefix { $0 != "%" })
        guard !localAddresses.contains(plain) else { return nil }
        if let ipv6 = IPv6Address(plain) {
            guard !ipv6.isLoopback, ipv6 != .any, !ipv6.isMulticast else { return nil }
            return ipv6.isLinkLocal ? "\(plain)%\(interface)" : plain
        }
        guard plain != "0.0.0.0", !plain.hasPrefix("127.") else { return nil }
        return plain
    }

    var connection: Connection { path.map(Connection.init(path:)) ?? .unavailable }

    func observe() async {
        await observePaths(NWPathMonitor()) { path = $0; refreshAddresses() }
    }

    func observeGateways(on type: NWInterface.InterfaceType?) async {
        guard connection.interfaceType == type else { return }
        if interfacePath != nil {
            interfacePath = nil
            routeRevision = UUID()
        }
        guard let type else { return }
        await observePaths(NWPathMonitor(requiredInterfaceType: type)) { update in
            guard connection.interfaceType == type, interfacePath != update else { return }
            interfacePath = update
            refreshAddresses()
        }
    }

    private func observePaths(_ monitor: NWPathMonitor, update: (NWPath) -> Void) async {
        let (updates, continuation) = AsyncStream.makeStream(of: NWPath.self, bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { continuation.yield($0) }
        monitor.start(queue: DispatchQueue(label: "NetPulse.iOS.path"))
        defer { monitor.cancel(); continuation.finish() }
        for await path in updates {
            guard !Task.isCancelled else { return }
            update(path)
        }
    }

    func refreshAddresses() {
        let interface = path?.availableInterfaces.first { $0.type == connection.interfaceType }
        probeInterface = interface?.name
        localAddresses = []
        var ipv4: Set<String> = []
        var head: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&head) == 0 {
            defer { freeifaddrs(head) }
            var cursor = head
            while let pointer = cursor {
                let item = pointer.pointee
                cursor = item.ifa_next
                guard let value = item.ifa_addr, value.pointee.sa_family == AF_INET || value.pointee.sa_family == AF_INET6 else { continue }
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(value, socklen_t(value.pointee.sa_len), &buffer, socklen_t(buffer.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let address = String(cString: buffer)
                    let plain = String(address.prefix { $0 != "%" })
                    localAddresses.insert(plain)
                    if value.pointee.sa_family == AF_INET, String(cString: item.ifa_name) == interface?.name {
                        ipv4.insert(plain)
                    }
                }
            }
        }
        ipv4Addresses = ipv4.sorted()
        routeRevision = UUID()
    }
}
