import Darwin

enum DefaultRoutes {
    enum Lookup: Sendable {
        case gateways(Set<String>)
        case unavailable(Int32)
        case unsupportedFormat
    }

    // NET_RT_DUMP2 returns XNU rt_msghdr2 records followed by 4-byte-aligned sockaddrs.
    // The iOS SDK exports the sysctl selector but does not ship net/route.h.
    private static let headerLength = 92
    private static let messageVersion: UInt8 = 5
    private static let get2: UInt8 = 0x14
    private static let upAndGateway: UInt32 = 0x3
    private static let hostRejectOrBlackhole: UInt32 = 0x100c

    static func lookup(interface: String, family: Int32 = AF_INET) -> Lookup {
        let index = if_nametoindex(interface)
        guard let routeIndex = UInt16(exactly: index), routeIndex != 0 else { return .unavailable(ENODEV) }
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, family, NET_RT_DUMP2, 0]
        let mibCount = u_int(mib.count)
        for _ in 0..<2 {
            var size = 0
            guard sysctl(&mib, mibCount, nil, &size, nil, 0) == 0 else { return .unavailable(errno) }
            guard size > 0 else { return .gateways([]) }
            guard size <= 1_048_576 else { return .unavailable(EOVERFLOW) }
            var bytes = [UInt8](repeating: 0, count: size)
            let status = bytes.withUnsafeMutableBytes { sysctl(&mib, mibCount, $0.baseAddress, &size, nil, 0) }
            if status == 0 {
                guard size <= bytes.count else { return .unsupportedFormat }
                return parse(bytes.prefix(size), interfaceIndex: routeIndex, family: family).map(Lookup.gateways) ?? .unsupportedFormat
            }
            let code = errno
            if code != ENOMEM { return .unavailable(code) }
        }
        return .unavailable(ENOMEM)
    }

    static func parse(_ bytes: ArraySlice<UInt8>, interfaceIndex: UInt16, family: Int32 = AF_INET) -> Set<String>? {
        guard family == AF_INET || family == AF_INET6 else { return nil }
        let addressOffset = family == AF_INET6 ? 8 : 4
        let addressLength = family == AF_INET6 ? 16 : 4
        let addressEnd = addressOffset + addressLength
        var cursor = bytes.startIndex
        var gateways: Set<String> = []
        while cursor < bytes.endIndex {
            guard bytes.endIndex - cursor >= 4 else { return nil }
            let length = Int(word(bytes, at: cursor))
            guard length >= 4, length <= bytes.endIndex - cursor else { return nil }
            let start = cursor
            cursor += length
            guard bytes[start + 2] == messageVersion, bytes[start + 3] == get2,
                  length >= headerLength else { return nil }
            guard word(bytes, at: start + 4) == interfaceIndex else { continue }

            let flags = doubleWord(bytes, at: start + 8)
            let present = doubleWord(bytes, at: start + 12)
            guard flags & upAndGateway == upAndGateway, flags & hostRejectOrBlackhole == 0,
                  present & 0x3 == 0x3 else { continue }

            // RTAX_DST and RTAX_GATEWAY are the first two socket addresses.
            let destination = start + headerLength
            guard let nextHop = nextAddress(bytes, start: destination, end: cursor),
                  let mask = nextAddress(bytes, start: nextHop, end: cursor) else { return nil }
            guard bytes[destination] >= addressEnd, bytes[destination + 1] == UInt8(family),
                  bytes[(destination + addressOffset)..<(destination + addressEnd)].allSatisfy({ $0 == 0 }),
                  bytes[nextHop] >= addressEnd, bytes[nextHop + 1] == UInt8(family) else { continue }

            // A nonzero prefix mask on 0.0.0.0 denotes a more specific route.
            if present & 0x4 != 0 {
                guard nextAddress(bytes, start: mask, end: cursor) != nil else { return nil }
                let limit = mask + min(Int(bytes[mask]), addressEnd)
                if limit > mask + addressOffset,
                   bytes[(mask + addressOffset)..<limit].contains(where: { $0 != 0 }) { continue }
            }
            var address = Array(bytes[(nextHop + addressOffset)..<(nextHop + addressEnd)])
            if family == AF_INET6 && address[0] == 0xfe && address[1] & 0xc0 == 0x80 {
                // XNU can store the IPv6 link-local zone in the second 16-bit word.
                let embeddedScope = UInt16(address[2]) << 8 | UInt16(address[3])
                guard embeddedScope == 0 || embeddedScope == interfaceIndex else { continue }
                if bytes[nextHop] >= 28 {
                    let scope = doubleWord(bytes, at: nextHop + 24)
                    guard scope == 0 || scope == UInt32(interfaceIndex) else { continue }
                }
                address[2] = 0
                address[3] = 0
            }
            var label = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let rendered = address.withUnsafeBytes {
                inet_ntop(family, $0.baseAddress, &label, socklen_t(label.count)) != nil
            }
            if rendered { gateways.insert(String(cString: label)) }
        }
        return gateways
    }

    private static func nextAddress(_ bytes: ArraySlice<UInt8>, start: Int, end: Int) -> Int? {
        guard start < end else { return nil }
        let length = Int(bytes[start])
        let padded = max(4, (length + 3) & ~3)
        return padded <= end - start ? start + padded : nil
    }

    private static func word(_ bytes: ArraySlice<UInt8>, at index: Int) -> UInt16 {
        UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8
    }

    private static func doubleWord(_ bytes: ArraySlice<UInt8>, at index: Int) -> UInt32 {
        UInt32(word(bytes, at: index)) | UInt32(word(bytes, at: index + 2)) << 16
    }
}
