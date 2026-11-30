import XCTest
import Network
import Darwin
@testable import ProxyCore

/// End-to-end tests: a real TCP client speaks HTTP to the proxy, which forwards
/// to a real origin listener. The proxy core is pure Foundation +
/// Network.framework, so these run on macOS in CI.
final class ProxyCoreTests: XCTestCase {

    // MARK: - client (plain BSD sockets, deliberately dumb)

    private func talk(port: UInt16, payload: Data, timeout: TimeInterval = 10) -> Data {
        precondition(port != 0, "port must not be 0")
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0, "socket() failed")
        guard fd >= 0 else { return Data() }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let rc = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            print("[test] connect 127.0.0.1:\(port) failed, errno=\(errno)")
            close(fd)
            return Data()
        }
        defer { close(fd) }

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

    private func makeQueue() -> DispatchQueue {
        DispatchQueue(label: "test.\(UUID().uuidString)")
    }

    /// Ask the system for a free loopback port, and wait until the probe socket
    /// is really released before returning it.
    private func freePort() -> UInt16 {
        let listener = try! NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)
        let queue = makeQueue()
        var port: UInt16 = 0
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                port = listener.port?.rawValue ?? 0
                ready.signal()
            case .cancelled, .failed:
                released.signal()
            default:
                break
            }
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        listener.cancel()
        _ = released.wait(timeout: .now() + 5)
        XCTAssertNotEqual(port, 0, "could not obtain a free port")
        return port
    }

    /// Origin server. Records everything it receives and answers once.
    private final class Origin {
        enum ReplyWhen { case headers, firstBytes }

        let listener: NWListener
        private(set) var port: UInt16 = 0
        private let response: Data
        private let replyWhen: ReplyWhen
        private let delay: TimeInterval
        private let queue = DispatchQueue(label: "origin.\(UUID().uuidString)")
        private let lock = NSLock()
        private var received = Data()

        init(response: Data, replyWhen: ReplyWhen = .headers, delay: TimeInterval = 0) throws {
            self.response = response
            self.replyWhen = replyWhen
            self.delay = delay
            self.listener = try NWListener(using: .tcp, on: .any)
        }

        func start() -> UInt16 {
            let sem = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                if case .ready = state {
                    self.port = self.listener.port?.rawValue ?? 0
                    sem.signal()
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: self.queue)
                self.pump(connection)
            }
            listener.start(queue: queue)
            _ = sem.wait(timeout: .now() + 5)
            return port
        }

        private func pump(_ connection: NWConnection) {
            var replied = false
            func reply() {
                guard !replied else { return }
                replied = true
                let send = { connection.send(content: self.response, completion: .contentProcessed { _ in connection.cancel() }) }
                if self.delay > 0 { self.queue.asyncAfter(deadline: .now() + self.delay, execute: send) } else { send() }
            }
            func next() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { chunk, _, isComplete, error in
                    if let chunk, !chunk.isEmpty {
                        self.lock.lock(); self.received.append(chunk); self.lock.unlock()
                        if self.replyWhen == .firstBytes {
                            reply()
                        } else {
                            self.lock.lock()
                            let seenHeaders = self.received.range(of: Data("\r\n\r\n".utf8)) != nil
                            self.lock.unlock()
                            if seenHeaders { reply() }
                        }
                    }
                    if isComplete || error != nil { return }
                    next()
                }
            }
            next()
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
        let originPort = origin.start()
        defer { origin.listener.cancel() }
        XCTAssertNotEqual(originPort, 0, "origin did not bind")

        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        let request = Data(("GET http://127.0.0.1:\(originPort)/path?x=1 HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(originPort)\r\n"
            + "Proxy-Connection: keep-alive\r\n"
            + "Keep-Alive: timeout=5\r\n"
            + "User-Agent: proxy-test\r\n"
            + "Accept: */*\r\n\r\n").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: request), as: UTF8.self)
        XCTAssertTrue(reply.contains("HTTP/1.1 200 OK"), "status line relayed, got: \(reply)")
        XCTAssertTrue(reply.contains("hello-from-origin"), "body relayed, got: \(reply)")

        let seen = String(decoding: origin.request, as: UTF8.self)
        XCTAssertTrue(seen.hasPrefix("GET /path?x=1 HTTP/1.1\r\n"), "absolute URL rewritten, origin saw: \(seen)")
        XCTAssertTrue(seen.contains("Host: 127.0.0.1:\(originPort)"), "Host rewritten, origin saw: \(seen)")
        XCTAssertFalse(seen.lowercased().contains("proxy-connection"), "proxy header stripped, origin saw: \(seen)")
        XCTAssertFalse(seen.lowercased().contains("keep-alive"), "hop-by-hop header stripped, origin saw: \(seen)")
        XCTAssertTrue(seen.contains("User-Agent: proxy-test"), "end-to-end headers kept, origin saw: \(seen)")
    }

    func testConnectEstablishesRawTunnel() throws {
        let origin = try Origin(response: Data("TUNNEL-OK".utf8), replyWhen: .headers, delay: 0.2)
        let originPort = origin.start()
        defer { origin.listener.cancel() }
        XCTAssertNotEqual(originPort, 0, "origin did not bind")

        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        let payload = Data(("CONNECT 127.0.0.1:\(originPort) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(originPort)\r\n\r\n"
            + "GET / HTTP/1.1\r\nHost: x\r\n\r\n").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: payload), as: UTF8.self)
        XCTAssertTrue(reply.contains("200 Connection Established"), "CONNECT returns 200, got: \(reply)")
        XCTAssertTrue(reply.contains("TUNNEL-OK"), "origin reply comes back through the tunnel, got: \(reply)")
    }

    func testPipelinedBytesAfterConnectAreNotLost() throws {
        let origin = try Origin(response: Data("PIPELINE-OK".utf8), replyWhen: .firstBytes, delay: 0.3)
        let originPort = origin.start()
        defer { origin.listener.cancel() }
        XCTAssertNotEqual(originPort, 0, "origin did not bind")

        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        // CONNECT and the first tunnel bytes leave in one write, exactly like a
        // TLS client. None of those bytes may be dropped.
        let payload = Data(("CONNECT 127.0.0.1:\(originPort) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(originPort)\r\n\r\n"
            + "PI-PAYLOAD").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: payload), as: UTF8.self)
        XCTAssertTrue(reply.contains("200 Connection Established"), "CONNECT returns 200, got: \(reply)")
        XCTAssertTrue(reply.contains("PIPELINE-OK"), "tunnel still carries replies, got: \(reply)")
        XCTAssertTrue(String(decoding: origin.request, as: UTF8.self).contains("PI-PAYLOAD"),
                      "origin received the pipelined payload")
    }

    func testChunkedRequestBodyIsForwarded() throws {
        let origin = try Origin(response: Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".utf8))
        let originPort = origin.start()
        defer { origin.listener.cancel() }
        XCTAssertNotEqual(originPort, 0, "origin did not bind")

        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        let request = Data(("POST http://127.0.0.1:\(originPort)/upload HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(originPort)\r\n"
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
        let originPort = origin.start()
        defer { origin.listener.cancel() }
        XCTAssertNotEqual(originPort, 0, "origin did not bind")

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

        _ = talk(port: proxyPort, payload: Data("GET http://127.0.0.1:\(originPort)/ HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\n\r\n".utf8))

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
