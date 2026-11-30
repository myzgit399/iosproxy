import XCTest
import Network
@testable import ProxyCore

/// End-to-end tests: a real client talks HTTP to the proxy, which forwards to a
/// real origin listener. These run on macOS in CI (the proxy core is pure
/// Foundation + Network.framework), which proves the port actually relays bytes
/// instead of merely compiling.
final class ProxyCoreTests: XCTestCase {

    // MARK: - client helper

    /// Collects everything a NWConnection receives until the peer closes.
    private final class Collector {
        private let lock = NSLock()
        private var data = Data()
        let closed = XCTestExpectation(description: "connection closed")

        func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }

        var all: Data { lock.lock(); defer { lock.unlock() }; return data }

        func startReceive(on connection: NWConnection, queue: DispatchQueue) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, isComplete, error in
                guard let self else { return }
                if let chunk, !chunk.isEmpty { self.append(chunk) }
                if isComplete || error != nil {
                    self.closed.fulfill()
                    return
                }
                self.startReceive(on: connection, queue: queue)
            }
        }

        func wait(_ timeout: TimeInterval = 10) -> Data {
            _ = XCTWaiter().wait(for: [closed], timeout: timeout)
            return all
        }
    }

    private func makeQueue() -> DispatchQueue {
        DispatchQueue(label: "test.\(UUID().uuidString)")
    }

    /// Ask the system for a currently free loopback port. Waits for the probe
    /// listener to reach .cancelled so the port is really released before the
    /// test tries to bind it.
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
            listener = try NWListener(using: .tcp, on: .any)
        }

        @discardableResult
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
                        if self.replyWhen == .firstBytes { reply() }
                        else if self.received.range(of: Data("\r\n\r\n".utf8)) != nil { reply() }
                    }
                    if isComplete || error != nil { return }
                    next()
                }
            }
            next()
        }

        var request: Data { lock.lock(); defer { lock.unlock() }; return received }
    }

    // MARK: - proxy helpers

    /// Open a connection to the proxy, send `payload`, collect the reply.
    private func talk(port: UInt16, payload: Data, timeout: TimeInterval = 10) -> Data {
        let queue = makeQueue()
        let connection = NWConnection(host: .ipv4(.loopback),
                                      port: NWEndpoint.Port(rawValue: port)!,
                                      using: .tcp)
        let collector = Collector()
        let ready = XCTestExpectation(description: "client ready")
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.fulfill()
            default: break
            }
        }
        connection.start(queue: queue)
        _ = XCTWaiter().wait(for: [ready], timeout: 5)
        collector.startReceive(on: connection, queue: queue)
        connection.send(content: payload, completion: .contentProcessed { _ in })
        let result = collector.wait(timeout)
        connection.cancel()
        return result
    }

    @discardableResult
    private func startProxy(_ port: UInt16) throws -> HTTPProxyServer {
        let proxy = HTTPProxyServer(port: Int(port), allowLan: false) { _ in }
        try proxy.start()
        // Wait until the listening socket is actually bound (or failed).
        for _ in 0..<50 {
            if proxy.isListening || !proxy.isRunning { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(proxy.isListening, "proxy failed to bind on port \(port): \(proxy.startErrorDescription ?? "no error reported")")
        XCTAssertEqual(proxy.boundPort, port, "proxy bound a different port than requested")
        Thread.sleep(forTimeInterval: 0.2)
        return proxy
    }

    // MARK: - tests

    func testPlainHTTPIsForwardedAndHopByHopHeadersDropped() throws {
        let body = Data("hello-from-origin".utf8)
        var response = Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)

        let origin = try Origin(response: response)
        let originPort = origin.start()
        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop(); origin.listener.cancel() }

        let request = Data(("GET http://127.0.0.1:\(originPort)/path?x=1 HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(originPort)\r\n"
            + "Proxy-Connection: keep-alive\r\n"
            + "Keep-Alive: timeout=5\r\n"
            + "User-Agent: proxy-test\r\n"
            + "Accept: */*\r\n\r\n").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: request), as: UTF8.self)
        XCTAssertTrue(reply.contains("HTTP/1.1 200 OK"), "status line relayed: \(reply)")
        XCTAssertTrue(reply.contains("hello-from-origin"), "body relayed: \(reply)")

        let seen = String(decoding: origin.request, as: UTF8.self)
        XCTAssertTrue(seen.hasPrefix("GET /path?x=1 HTTP/1.1\r\n"), "absolute URL rewritten to origin-form: \(seen)")
        XCTAssertTrue(seen.contains("Host: 127.0.0.1:\(originPort)"), "Host rewritten: \(seen)")
        XCTAssertFalse(seen.lowercased().contains("proxy-connection"), "proxy header stripped: \(seen)")
        XCTAssertFalse(seen.lowercased().contains("keep-alive"), "hop-by-hop header stripped: \(seen)")
        XCTAssertTrue(seen.contains("User-Agent: proxy-test"), "end-to-end headers kept: \(seen)")
    }

    func testConnectEstablishesRawTunnel() throws {
        let origin = try Origin(response: Data("TUNNEL-OK".utf8), replyWhen: .headers, delay: 0.2)
        let originPort = origin.start()
        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop(); origin.listener.cancel() }

        let payload = Data(("CONNECT 127.0.0.1:\(originPort) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(originPort)\r\n\r\n"
            + "GET / HTTP/1.1\r\nHost: x\r\n\r\n").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: payload), as: UTF8.self)
        XCTAssertTrue(reply.contains("200 Connection Established"), "CONNECT returns 200: \(reply)")
        XCTAssertTrue(reply.contains("TUNNEL-OK"), "origin reply comes back through the tunnel: \(reply)")
    }

    func testPipelinedBytesAfterConnectAreNotLost() throws {
        let origin = try Origin(response: Data("PIPELINE-OK".utf8), replyWhen: .firstBytes, delay: 0.3)
        let originPort = origin.start()
        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop(); origin.listener.cancel() }

        // CONNECT and the first tunnel bytes leave in one write — exactly what a
        // TLS client does. None of those bytes may be dropped.
        let payload = Data(("CONNECT 127.0.0.1:\(originPort) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(originPort)\r\n\r\n"
            + "PI-PAYLOAD").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: payload), as: UTF8.self)
        XCTAssertTrue(reply.contains("200 Connection Established"), "CONNECT returns 200: \(reply)")
        XCTAssertTrue(reply.contains("PIPELINE-OK"), "tunnel still carries replies: \(reply)")
        XCTAssertTrue(String(decoding: origin.request, as: UTF8.self).contains("PI-PAYLOAD"),
                      "origin received the pipelined payload")
    }

    func testChunkedRequestBodyIsForwarded() throws {
        let origin = try Origin(response: Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".utf8))
        let originPort = origin.start()
        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop(); origin.listener.cancel() }

        let request = Data(("POST http://127.0.0.1:\(originPort)/upload HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(originPort)\r\n"
            + "Transfer-Encoding: chunked\r\n\r\n"
            + "4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n").utf8)

        let reply = String(decoding: talk(port: proxyPort, payload: request), as: UTF8.self)
        XCTAssertTrue(reply.contains("200 OK"), "chunked POST completes: \(reply)")
    }

    func testBadRequestReturns400() throws {
        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        let reply = String(decoding: talk(port: proxyPort, payload: Data("NONSENSE\r\n\r\n".utf8)), as: UTF8.self)
        XCTAssertTrue(reply.contains("400 Bad Request"), "malformed request rejected: \(reply)")
    }

    func testUnreachableOriginReturns502() throws {
        let deadPort = freePort()          // free, therefore nothing listening
        let proxyPort = freePort()
        let proxy = try startProxy(proxyPort)
        defer { proxy.stop() }

        let request = Data("GET http://127.0.0.1:\(deadPort)/ HTTP/1.1\r\nHost: 127.0.0.1:\(deadPort)\r\n\r\n".utf8)
        let reply = String(decoding: talk(port: proxyPort, payload: request, timeout: 20), as: UTF8.self)
        XCTAssertTrue(reply.contains("502 Bad Gateway"), "unreachable origin yields 502: \(reply)")
    }

    func testClientCountReturnsToZero() throws {
        let origin = try Origin(response: Data("HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: close\r\n\r\nx".utf8))
        let originPort = origin.start()
        let proxyPort = freePort()

        let counter = ClientCounter()
        let proxy = HTTPProxyServer(port: Int(proxyPort), allowLan: false) { counter.record($0) }
        try proxy.start()
        for _ in 0..<50 {
            if proxy.isListening { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(proxy.isListening, "proxy failed to bind on port \(proxyPort): \(proxy.startErrorDescription ?? "no error reported")")
        defer { proxy.stop(); origin.listener.cancel() }

        _ = talk(port: proxyPort, payload: Data("GET http://127.0.0.1:\(originPort)/ HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\n\r\n".utf8))

        var last = -1
        for _ in 0..<50 {
            last = counter.last
            if last == 0 { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertEqual(last, 0, "active connection count should fall back to 0")
    }

    private final class ClientCounter {
        private let lock = NSLock()
        private var value = -1
        func record(_ count: Int) { lock.lock(); value = count; lock.unlock() }
        var last: Int { lock.lock(); defer { lock.unlock() }; return value }
    }
}
