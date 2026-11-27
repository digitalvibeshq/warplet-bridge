import Darwin
import Foundation

/// Allocates an available ephemeral TCP port on `127.0.0.1` for an internal `supergateway` instance.
enum PortAllocator {
    enum Error: Swift.Error, LocalizedError {
        case socketCreationFailed(Int32)
        case bindFailed(Int32)
        case getsocknameFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .socketCreationFailed(let code):
                "Failed to create socket for port allocation (errno \(code))."
            case .bindFailed(let code):
                "Failed to bind ephemeral localhost port (errno \(code))."
            case .getsocknameFailed(let code):
                "Failed to inspect allocated localhost port (errno \(code))."
            }
        }
    }

    static func allocateLocalPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw Error.socketCreationFailed(errno)
        }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw Error.bindFailed(errno)
        }

        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &length)
            }
        }
        guard nameResult == 0 else {
            throw Error.getsocknameFailed(errno)
        }

        return Int(UInt16(bigEndian: assigned.sin_port))
    }

    /// Attempts a short TCP connect to `127.0.0.1:<port>` to check whether a server is accepting connections.
    static func isPortAcceptingConnections(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var timeout = timeval(tv_sec: 0, tv_usec: 150_000)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}
