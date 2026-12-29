import Foundation

public extension URL {
    /// Whether the address names whichever machine opens it, so one written on the MyTerm server
    /// does not reach the same thing from a client.
    var pointsAtThisMachine: Bool {
        guard var host = host(percentEncoded: false)?.lowercased() else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".localhost") { return true }

        // `inet_aton` also takes the short and numeric spellings a browser accepts, such as `127.1`.
        var four = in_addr()
        if inet_aton(host, &four) == 1 {
            let address = UInt32(bigEndian: four.s_addr)
            return address >> 24 == 127 || address == 0
        }

        var six = in6_addr()
        // A zone, as in `::1%lo0`, is not part of the address.
        guard inet_pton(AF_INET6, String(host.prefix { $0 != "%" }), &six) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &six) { Array($0) }
        let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
        let isMappedLoopback = bytes[..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
            && bytes[12] == 127
        return isLoopback || isMappedLoopback
    }
}
