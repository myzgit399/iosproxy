import XCTest
import Darwin
@testable import ProxyCore

/// End-to-end tests. A real TCP client speaks HTTP to the proxy, which forwards
/// to a real origin listener. The proxy core is pure Foundation +
/// Network.framework, so these run on macOS in CI and prove that bytes are
/// actually relayed.
final class ProxyCoreTests: XCTestCase {

    // MARK: - POSIX helpers

    private func makeLoopbackAddress(port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return addr
    }

    private func withSockaddr<T>(_ addr: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>) -> T) -> T {
        withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
        }
    }

    /// A port that is free right now (bound and released by the OS).
    private func freePort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = makeLoopbackAddress(port: 0)
        let bound = withSockaddr(&addr) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        XCTAssertEqual(bound, 0, "bind probe failed, errno=\(errno)")

        var result = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &result) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        let port = UInt16(bigEndian: result.sin_port)
        close(fd)
        XCTAssertNotEqual(port, 0, "could not obtain a free port")
        return port
    }

    /// Send `payload` to 127.0.0.1:port and read until the peer closes.
    private func talk(port: UInt16, payload: Data, timeout: TimeInterval = 10) -> Data {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return Data() }
        defer { close(fd) }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = makeLoopbackAddress(port: port)
        let rc = withSockaddr(&addr) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        guard rc == 0 else {
            print("[test] connect 127.0.0.1:\(port) failed errno=\(errno)")
            return Data()
        }

        _ = payload.withUnsafeBytes { send(fd, $0.baseAddress, payload.count, 0) }

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, 8192, 0) }
            if n <= 0 { break }
            output.append(contentsOf: buffer[0..<n])
        }
        return output
    }

    // MARK: - origin server (POSIX)

    private final class Origin {
        enum ReplyWhen { case headers, firstBytes }

        let port: UInt16
        private let listenFD: Int32
        private let response: Data
        private let replyWhen: ReplyWhen
        private let lock = NSLock()
        private var received = Data()
        private var thread: Thread?

        init(response: Data, replyWhen: ReplyWhen = .headers) throws {
            self.response = response
            self.replyWhen = replyWhen

            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: "origin", code: 1) }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let rc = withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0, listen(fd, 8) == 0 else {
                close(fd)
                throw NSError(domain: "origin", code: 2)
            }

            var bound = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &length)
                }
            }
            listenFD = fd
            port = UInt16(bigEndian: bound.sin_port)
        }

        func start() {
            let thread = Thread { [weak self] in self?.acceptLoop() }
            self.thread = thread
            thread.start()
        }

        func stop() { close(listenFD) }

        private func acceptLoop() {
            while true {
                let client = accept(listenFD, nil, nil)
                if client < 0 { return }      // listener closed
                handle(client)
            }
        }

        private func handle(_ fd: Int32) {
            defer { close(fd) }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = recv(fd, &buffer, 8192, 0)
                if n <= 0 { break }
                lock.lock(); received.append(contentsOf: buffer[0..<n]); lock.unlock()

                let done: Bool
                switch replyWhen {
                case .firstBytes:
                    done = true
                case .headers:
                    lock.lock()
                    done = received.range(of: Data("\r\n\r\n".utf8)) != nil
                    lock.unlock()
                }
                if done {
                    _ = response.withUnsafeBytes { send(fd, $0.baseAddress, response.count, 0) }
                    return
                }
            }
        }

        var request: Data { lock.lock(); defer { lock.unlock() }; return received }
    }

    // MARK: - proxy helper

    @discardableResult
    private func startProxy(_ port: UInt16) throws -> HTTPProxyServer {
        let proxy = HTTPProxyServer(port: Int(port), allowLan: false) { _ in }
        try proxy.start()
        for _ in 0..<50 {
            if proxy.isListening || !proxy.isRunning { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let detail = "requested=\(port) bound=\(proxy.boundPort.map(String.init) ?? "nil") "
            + "listening=\(proxy.isListening) error=\(proxy.startErrorDescription ?? "none")"
        print("[test] proxy \(detail)")
        XCTAssertTrue(proxy.isListening, "proxy failed to listen: \(detail)")
        XCTAssertEqual(proxy.boundPort, port, "proxy bound a different port: \(detail)")
        return proxy
    }

    // MARK: - tests

    func testPlainHTTPIsForwardedAndHopByHopHeadersDropped() throws {
        let body = Data("hello-from-origin".utf8)
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)

        let origin = try Origin(response: response)
        origin.start()
        defer { origin.stop() }

        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        let request = Data(("GET http://127.0.0.1:\(origin.port)/path?x=1 HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(origin.port)\r\n"
            + "Proxy-Connection: keep-alive\r\n"
            + "Keep-Alive: timeout=5\r\n"
            + "User-Agent: proxy-test\r\n"
            + "Accept: */*\r\n\r\n").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: request), as: UTF8.self)
        XCTAssertTrue(reply.contains("HTTP/1.1 200 OK"), "status line relayed, got: \(reply)")
        XCTAssertTrue(reply.contains("hello-from-origin"), "body relayed, got: \(reply)")

        let seen = String(decoding: origin.request, as: UTF8.self)
        XCTAssertTrue(seen.hasPrefix("GET /path?x=1 HTTP/1.1\r\n"), "absolute URL rewritten, origin saw: \(seen)")
        XCTAssertTrue(seen.contains("Host: 127.0.0.1:\(origin.port)"), "Host rewritten, origin saw: \(seen)")
        XCTAssertFalse(seen.lowercased().contains("proxy-connection"), "proxy header stripped, origin saw: \(seen)")
        XCTAssertFalse(seen.lowercased().contains("keep-alive"), "hop-by-hop header stripped, origin saw: \(seen)")
        XCTAssertTrue(seen.contains("User-Agent: proxy-test"), "end-to-end headers kept, origin saw: \(seen)")
    }

    func testConnectEstablishesRawTunnel() throws {
        let origin = try Origin(response: Data("TUNNEL-OK".utf8), replyWhen: .headers)
        origin.start()
        defer { origin.stop() }

        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        let payload = Data(("CONNECT 127.0.0.1:\(origin.port) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(origin.port)\r\n\r\n"
            + "GET / HTTP/1.1\r\nHost: x\r\n\r\n").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: payload), as: UTF8.self)
        XCTAssertTrue(reply.contains("200 Connection Established"), "CONNECT returns 200, got: \(reply)")
        XCTAssertTrue(reply.contains("TUNNEL-OK"), "origin reply comes back through the tunnel, got: \(reply)")
    }

    func testPipelinedBytesAfterConnectAreNotLost() throws {
        let origin = try Origin(response: Data("PIPELINE-OK".utf8), replyWhen: .firstBytes)
        origin.start()
        defer { origin.stop() }

        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        // CONNECT and the first tunnel bytes leave in one write, exactly like a
        // TLS client. None of those bytes may be dropped.
        let payload = Data(("CONNECT 127.0.0.1:\(origin.port) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(origin.port)\r\n\r\n"
            + "PI-PAYLOAD").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: payload), as: UTF8.self)
        XCTAssertTrue(reply.contains("200 Connection Established"), "CONNECT returns 200, got: \(reply)")
        XCTAssertTrue(reply.contains("PIPELINE-OK"), "tunnel still carries replies, got: \(reply)")
        let seen = String(decoding: origin.request, as: UTF8.self)
        XCTAssertTrue(seen.contains("PI-PAYLOAD"), "origin received the pipelined payload, saw: \(seen)")
    }

    func testChunkedRequestBodyIsForwarded() throws {
        let origin = try Origin(response: Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".utf8))
        origin.start()
        defer { origin.stop() }

        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        let request = Data(("POST http://127.0.0.1:\(origin.port)/upload HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(origin.port)\r\n"
            + "Transfer-Encoding: chunked\r\n\r\n"
            + "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: request), as: UTF8.self)
        XCTAssertTrue(reply.contains("200 OK"), "chunked POST completes, got: \(reply)")
    }

    func testBadRequestReturns400() throws {
        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        let reply = String(decoding: talk(port: proxyPort, payload: Data("NONSENSE\r\n\r\n".utf8)), as: UTF8.self)
        XCTAssertTrue(reply.contains("400 Bad Request"), "malformed request rejected, got: \(reply)")
    }

    func testUnreachableOriginReturns502() throws {
        let deadPort = freePort()
        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        let request = Data("GET http://127.0.0.1:\(deadPort)/ HTTP/1.1\r\nHost: 127.0.0.1:\(deadPort)\r\n\r\n".utf8)
        let reply = String(decoding: talk(port: proxyPort, payload: request, timeout: 20), as: UTF8.self)
        XCTAssertTrue(reply.contains("502 Bad Gateway"), "unreachable origin yields 502, got: \(reply)")
    }

    func testClientCountReturnsToZero() throws {
        let origin = try Origin(response: Data("HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: close\r\n\r\nx".utf8))
        origin.start()
        defer { origin.stop() }

        let proxyPort = freePort()
        let counter = ClientCounter()
        let proxy = HTTPProxyServer(port: Int(proxyPort), allowLan: false) { counter.record($0) }
        try proxy.start()
        for _ in 0..<50 {
            if proxy.isListening { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(proxy.isListening, "proxy failed to listen")
        defer { proxy.stop() }

        _ = talk(port: proxyPort, payload: Data("GET http://127.0.0.1:\(origin.port)/ HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\n\r\n".utf8))

        var last = -2
        for _ in 0..<50 {
            last = counter.last
            if last == 0 { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertEqual(last, 0, "active connection count should fall back to 0 (saw \(last))")
    }

    private final class ClientCounter {
        private let lock = NSLock()
        private var value = -1
        func record(_ count: Int) { lock.lock(); value = count; lock.unlock() }
        var last: Int { lock.lock(); defer { lock.unlock() }; return value }
    }
}
