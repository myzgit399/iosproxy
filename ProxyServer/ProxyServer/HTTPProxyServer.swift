import Foundation
import Network

/// Minimal HTTP/HTTPS proxy, ported from the Android app's HttpProxyServer.
///  - Plain HTTP: parse request line, rewrite headers, relay body, stream response
///  - HTTPS: CONNECT host:port, relay raw TCP bytes, never decrypt
/// No access records and no log output are produced.
final class HTTPProxyServer {
    private static let bufferSize = 16 * 1024
    private static let connectTimeout: TimeInterval = 15
    private static let maxHeaderLine = 8192

    /// Hop-by-hop and proxy-specific headers dropped when forwarding, exactly
    /// as in the Android implementation.
    private static let hopByHopHeaders: Set<String> = [
        "host", "proxy-connection", "proxy-authorization", "proxy-authenticate",
        "connection", "keep-alive", "upgrade", "te"
    ]

    private let port: Int
    private let allowLan: Bool
    private let onClientsChanged: (Int) -> Void

    private let queue = DispatchQueue(label: "com.example.proxyserver.proxy", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var trackedConnections = [ObjectIdentifier: NWConnection]()
    private var clientCount = 0
    private var running = false
    private var listenerReady = false
    /// Last bind/start failure, kept for diagnostics (never logged).
    private(set) var startErrorDescription: String?
    /// Port the listening socket actually bound to.
    private(set) var boundPort: UInt16?
    private var generation = 0

    init(port: Int, allowLan: Bool, onClientsChanged: @escaping (Int) -> Void) {
        self.port = port
        self.allowLan = allowLan
        self.onClientsChanged = onClientsChanged
    }

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// True once the listening socket has actually bound and is accepting.
    var isListening: Bool { lock.lock(); defer { lock.unlock() }; return listenerReady }

    // MARK: - lifecycle

    func start() throws {
        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw ProxyError.badRequest
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        // Always bind the requested port explicitly. (`requiredLocalEndpoint`
        // is ignored by NWListener and silently yields an ephemeral port, which
        // would leave the proxy unreachable.) When LAN access is off, non
        // loopback peers are rejected in `shouldAccept`.
        let newListener = try NWListener(using: parameters, on: endpointPort)

        lock.lock()
        listener = newListener
        generation += 1
        running = true
        lock.unlock()

        let currentGeneration = generation
        newListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lock.lock()
                self.listenerReady = true
                self.boundPort = newListener.port?.rawValue
                self.lock.unlock()
            case .failed(let error):
                self.lock.lock(); self.startErrorDescription = error.localizedDescription; self.lock.unlock()
                ProxyState.shared.updateError("启动失败：\(error.localizedDescription)")
                ProxyState.shared.setRunning(false)
                self.stop()
            default:
                break
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            guard self.shouldAccept(connection) else {
                connection.cancel()
                return
            }
            self.queue.async {
                guard self.isCurrentGeneration(currentGeneration) else {
                    connection.cancel()
                    return
                }
                self.handle(client: connection)
            }
        }
        newListener.start(queue: queue)
    }

    func stop() {
        lock.lock()
        running = false
        listenerReady = false
        generation += 1
        let connections = trackedConnections
        trackedConnections.removeAll()
        listener?.cancel()
        listener = nil
        clientCount = 0
        lock.unlock()

        connections.values.forEach { $0.cancel() }
        onClientsChanged(0)
    }

    /// When LAN access is disabled the proxy must behave like the Android app's
    /// loopback-only bind, so connections from other hosts are refused.
    private func shouldAccept(_ connection: NWConnection) -> Bool {
        guard !allowLan else { return true }
        switch connection.endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let address):
                return address.isLoopback
            case .ipv6(let address):
                return address.isLoopback
            case .name(let name, _):
                return name == "localhost" || name == "127.0.0.1" || name == "::1"
            @unknown default:
                return false
            }
        default:
            return false
        }
    }

    private func isCurrentGeneration(_ value: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running && generation == value
    }

    // MARK: - tracking

    private func track(_ connection: NWConnection) {
        lock.lock(); trackedConnections[ObjectIdentifier(connection)] = connection; lock.unlock()
    }

    private func untrack(_ connection: NWConnection) {
        lock.lock(); trackedConnections.removeValue(forKey: ObjectIdentifier(connection)); lock.unlock()
    }

    private func addClient() {
        lock.lock(); clientCount += 1; let count = clientCount; lock.unlock()
        onClientsChanged(count)
    }

    private func removeClient() {
        lock.lock(); clientCount = max(0, clientCount - 1); let count = clientCount; lock.unlock()
        onClientsChanged(count)
    }

    // MARK: - handle client

    private func handle(client: NWConnection) {
        track(client)
        addClient()

        // Cleanup happens exactly once, when the connection actually ends.
        // A CONNECT tunnel outlives this function, so it must NOT be cancelled here.
        let cleanup = AtomicCleanup()
        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                cleanup.run {
                    self?.untrack(client)
                    self?.removeClient()
                }
            default:
                break
            }
        }

        // Connections handed over by NWListener are not started automatically;
        // without this the socket never reads or writes anything.
        client.start(queue: queue)

        let reader = ConnectionReader(connection: client, queue: queue)
        reader.readLine { [weak self] lineResult in
            guard let self else { return }
            guard case .success(let requestLine) = lineResult else {
                client.cancel()
                return
            }
            let parts = requestLine.split(whereSeparator: { $0 == " " }).map(String.init)
            guard parts.count >= 2 else {
                self.replyError(on: client, code: 400, reason: "Bad Request")
                return
            }
            let method = parts[0].uppercased()
            let rawURL = parts[1]
            reader.readHeaders { headerResult in
                guard case .success(let headers) = headerResult else {
                    client.cancel()
                    return
                }
                self.queue.async {
                    if method == "CONNECT" {
                        self.handleConnect(authority: rawURL, client: client, clientReader: reader)
                    } else {
                        self.handlePlainRequest(method: method, rawURL: rawURL,
                                                headers: headers,
                                                clientReader: reader,
                                                client: client)
                    }
                }
            }
        }
    }

    // MARK: - CONNECT tunnel

    private func handleConnect(authority: String, client: NWConnection, clientReader: ConnectionReader) {
        let target = parseAuthority(authority, defaultPort: 443)
        connect(to: target.host, port: target.port) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.replyError(on: client, code: 502, reason: "Bad Gateway")
            case .success(let remote):
                let established = "HTTP/1.1 200 Connection Established\r\nProxy-Agent: iOSProxy/1.0\r\n\r\n"
                client.send(content: established.latin1Data,
                            contentContext: .defaultMessage,
                            isComplete: false,
                            completion: .contentProcessed { [weak self] sendError in
                                guard let self else { return }
                                if sendError != nil {
                                    client.cancel(); remote.cancel(); return
                                }
                                self.queue.async {
                                    // Bytes that arrived together with the CONNECT
                                    // request (e.g. a TLS ClientHello) must reach the
                                    // remote end before the raw pump takes over.
                                    let pending = clientReader.takeBuffered()
                                    if !pending.isEmpty {
                                        remote.send(content: pending,
                                                    contentContext: .defaultMessage,
                                                    isComplete: false,
                                                    completion: .contentProcessed { _ in
                                                        self.queue.async {
                                                            self.tunnel(client: client, remote: remote)
                                                        }
                                                    })
                                    } else {
                                        self.tunnel(client: client, remote: remote)
                                    }
                                }
                            })
            }
        }
    }

    /// Raw bidirectional relay. When either side ends, both are closed,
    /// equivalent to shutdownOutput + close in the Android implementation.
    private func tunnel(client: NWConnection, remote: NWConnection) {
        let close = AtomicCleanup()
        let closeBoth = {
            close.run {
                self.closeGracefully(client)
                self.closeGracefully(remote)
            }
        }
        pump(from: remote, to: client, onEnd: closeBoth)
        pump(from: client, to: remote, onEnd: closeBoth)
    }

    private func pump(from source: NWConnection, to destination: NWConnection,
                      onEnd: @escaping () -> Void) {
        source.receive(minimumIncompleteLength: 1, maximumLength: Self.bufferSize) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                destination.send(content: data,
                                 contentContext: .defaultMessage,
                                 isComplete: false,
                                 completion: .contentProcessed { _ in })
            }
            if error != nil || isComplete {
                onEnd()
                return
            }
            self.pump(from: source, to: destination, onEnd: onEnd)
        }
    }

    /// Half-close the write side (the Network.framework equivalent of
    /// shutdownOutput) and then cancel. `nil` content with `isComplete: true` is
    /// the documented way to signal end-of-stream; an empty Data() never
    /// completes, which left client connections hanging open forever.
    private func closeGracefully(_ connection: NWConnection) {
        let once = AtomicCleanup()
        connection.send(content: nil,
                        contentContext: .defaultMessage,
                        isComplete: true,
                        completion: .contentProcessed { _ in
                            once.run { connection.cancel() }
                        })
        // Safety net: never leave a connection open if the send never reports.
        queue.asyncAfter(deadline: .now() + 2) {
            once.run { connection.cancel() }
        }
    }

    // MARK: - plain HTTP

    private func handlePlainRequest(method: String,
                                    rawURL: String,
                                    headers: HeaderBag,
                                    clientReader: ConnectionReader,
                                    client: NWConnection) {
        let hostHeader = headers["host"]
        let host: String
        let targetPort: Int
        let path: String

        if rawURL.lowercased().hasPrefix("http://") || rawURL.lowercased().hasPrefix("https://") {
            guard let components = URLComponents(string: rawURL),
                  let parsedHost = components.host else {
                replyError(on: client, code: 400, reason: "Bad Request")
                return
            }
            host = parsedHost
            targetPort = components.port ?? (rawURL.lowercased().hasPrefix("https") ? 443 : 80)
            var parsedPath = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
            if let query = components.percentEncodedQuery, !query.isEmpty {
                parsedPath += "?" + query
            }
            path = parsedPath
        } else {
            guard let authority = hostHeader, !authority.isEmpty else {
                replyError(on: client, code: 400, reason: "Bad Request: missing Host")
                return
            }
            let parsed = parseAuthority(authority, defaultPort: 80)
            host = parsed.host
            targetPort = parsed.port
            path = rawURL.isEmpty ? "/" : rawURL
        }

        connect(to: host, port: targetPort) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.replyError(on: client, code: 502, reason: "Bad Gateway")
            case .success(let remote):
                self.forward(method: method, path: path, host: host, port: targetPort,
                             headers: headers, reader: clientReader,
                             client: client, remote: remote)
            }
        }
    }

    private func forward(method: String,
                         path: String,
                         host: String,
                         port: Int,
                         headers: HeaderBag,
                         reader: ConnectionReader,
                         client: NWConnection,
                         remote: NWConnection) {
        var request = ""
        request += "\(method) \(path) HTTP/1.1\r\n"
        request += "Host: \(hostWithPort(host, port))\r\n"
        for header in headers.all where !Self.hopByHopHeaders.contains(header.name.lowercased()) {
            request += "\(header.name): \(header.value)\r\n"
        }
        request += "Connection: close\r\n\r\n"

        remote.send(content: request.latin1Data,
                    contentContext: .defaultMessage,
                    isComplete: false,
                    completion: .contentProcessed { [weak self] _ in
                        guard let self else { return }
                        self.queue.async {
                            self.forwardBody(reader: reader, remote: remote, headers: headers) {
                                self.relayResponse(from: remote, to: client)
                            }
                        }
                    })
    }

    private func forwardBody(reader: ConnectionReader,
                             remote: NWConnection,
                             headers: HeaderBag,
                             completion: @escaping () -> Void) {
        if let lengthString = headers["content-length"]?.trimmingCharacters(in: .whitespaces),
           let length = Int(lengthString), length > 0 {
            reader.readExactly(length) { result in
                if case .success(let data) = result {
                    remote.send(content: data, contentContext: .defaultMessage,
                                isComplete: false, completion: .contentProcessed { _ in
                                    completion()
                                })
                } else {
                    completion()
                }
            }
        } else if let transferEncoding = headers["transfer-encoding"],
                  transferEncoding.lowercased().contains("chunked") {
            copyChunks(reader: reader, remote: remote, completion: completion)
        } else {
            completion()
        }
    }

    /// Relay chunked request bodies verbatim, including trailers.
    private func copyChunks(reader: ConnectionReader,
                            remote: NWConnection,
                            completion: @escaping () -> Void) {
        func nextChunk() {
            reader.readLine { result in
                guard case .success(let line) = result else { completion(); return }
                if line.isEmpty { nextChunk(); return }
                remote.send(content: (line + "\r\n").latin1Data,
                            contentContext: .defaultMessage,
                            isComplete: false,
                            completion: .contentProcessed { [weak self] _ in
                                guard let self else { return }
                                self.queue.async {
                                    let size = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
                                        .first.map(String.init)?
                                        .trimmingCharacters(in: .whitespaces) ?? ""
                                    guard let chunkSize = Int(size, radix: 16) else { completion(); return }
                                    if chunkSize == 0 {
                                        readTrailers()
                                    } else {
                                        reader.readExactly(chunkSize) { bodyResult in
                                            guard case .success(let data) = bodyResult else { completion(); return }
                                            remote.send(content: data,
                                                        contentContext: .defaultMessage,
                                                        isComplete: false,
                                                        completion: .contentProcessed { _ in
                                                            remote.send(content: Data("\r\n".utf8),
                                                                        contentContext: .defaultMessage,
                                                                        isComplete: false,
                                                                        completion: .contentProcessed { _ in
                                                                            self.queue.async { nextChunk() }
                                                                        })
                                                        })
                                        }
                                    }
                                }
                            })
            }
        }

        func readTrailers() {
            func nextTrailer() {
                reader.readLine { result in
                    guard case .success(let line) = result else { completion(); return }
                    remote.send(content: (line + "\r\n").latin1Data,
                                contentContext: .defaultMessage,
                                isComplete: false,
                                completion: .contentProcessed { [weak self] _ in
                                    if line.isEmpty {
                                        completion()
                                    } else {
                                        self?.queue.async { nextTrailer() }
                                    }
                                })
                }
            }
            nextTrailer()
        }

        nextChunk()
    }

    /// Stream the origin response straight back to the client, without parsing or logging.
    private func relayResponse(from remote: NWConnection, to client: NWConnection) {
        let reader = ConnectionReader(connection: remote, queue: queue)
        reader.readToEnd { chunk in
            client.send(content: chunk,
                        contentContext: .defaultMessage,
                        isComplete: false,
                        completion: .contentProcessed { _ in })
        } completion: { [weak self] _ in
            guard let self else { return }
            self.closeGracefully(client)
            remote.cancel()
        }
    }

    // MARK: - helpers

    /// Open a TCP connection with the same 15s connect timeout as the Android app.
    private func connect(to host: String,
                         port: Int,
                         completion: @escaping (Result<NWConnection, Error>) -> Void) {
        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            completion(.failure(ProxyError.badRequest))
            return
        }
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: endpointPort,
                                      using: .tcp)
        track(connection)

        // Exactly one of {ready, failed, cancelled, timeout} wins.
        let once = AtomicCleanup()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.connectTimeout)
        timer.setEventHandler { [weak self] in
            guard connection.state != .ready else { return }
            self?.untrack(connection)
            once.run { completion(.failure(ProxyError.timeout)) }
            connection.cancel()
        }
        timer.resume()

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                timer.cancel()
                once.run { completion(.success(connection)) }
            case .failed(let error):
                timer.cancel()
                self?.untrack(connection)
                once.run { completion(.failure(error)) }
            case .cancelled:
                timer.cancel()
                self?.untrack(connection)
                once.run { completion(.failure(ProxyError.badGateway)) }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func parseAuthority(_ authority: String, defaultPort: Int) -> (host: String, port: Int) {
        if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
            // Bracketed IPv6 literal: NWEndpoint.Host wants the bare address.
            let host = String(authority[authority.index(after: authority.startIndex)..<close])
            let rest = authority[authority.index(after: close)...]
            let portString = rest.hasPrefix(":") ? String(rest.dropFirst()) : ""
            return (host, Int(portString) ?? defaultPort)
        }
        let parts = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let host = parts.first?.trimmingCharacters(in: .whitespaces) ?? ""
        let port = parts.count > 1 ? Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? defaultPort : defaultPort
        return (host, port)
    }

    private func hostWithPort(_ host: String, _ port: Int) -> String {
        // IPv6 literals must be bracketed in the Host header.
        if host.contains(":") { return "[\(host)]:\(port)" }
        return (port == 80 || port == 443) ? host : "\(host):\(port)"
    }

    private func replyError(on client: NWConnection, code: Int, reason: String) {
        let body = "\(code) \(reason)"
        let bytes = Data(body.utf8)
        var head = "HTTP/1.1 \(code) \(reason)\r\n"
        head += "Content-Type: text/plain; charset=utf-8\r\n"
        head += "Content-Length: \(bytes.count)\r\n"
        head += "Connection: close\r\n\r\n"
        client.send(content: head.latin1Data + bytes,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { _ in
                        client.cancel()
                    })
    }
}

/// Thread-safe run-once guard.
private final class AtomicCleanup {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()
        body()
    }
}
