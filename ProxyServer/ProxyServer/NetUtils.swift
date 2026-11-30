import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum NetUtils {
    /// Prefer a Wi-Fi / LAN IPv4 address; fall back to loopback, like the Android app.
    static func localIPv4Address() -> String {
        var result: [String] = []
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return "127.0.0.1" }
        defer { freeifaddrs(interfaces) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let address = current.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }

            var socketAddress = sockaddr_in()
            memcpy(&socketAddress, address, MemoryLayout<sockaddr_in>.size)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let cString = withUnsafePointer(to: &socketAddress.sin_addr) { pointer in
                inet_ntop(AF_INET, pointer, &buffer, socklen_t(INET_ADDRSTRLEN))
            }
            if let cString {
                let name = String(cString: cString)
                if !name.isEmpty && name != "127.0.0.1" { result.append(name) }
            }
        }
        return result.first ?? "127.0.0.1"
    }
}
