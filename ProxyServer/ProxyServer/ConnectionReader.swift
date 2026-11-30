import Foundation
import Network

/// Sequential reader on top of NWConnection. Bytes are buffered so HTTP lines,
/// fixed-length bodies and chunked bodies can be parsed exactly like the
/// Java InputStream implementation in the Android app.
///
/// Every `receive` completion appends to `buffer`; callers then re-check the
/// buffer. Nothing is ever handed back through a return value, so no byte can
/// be lost between a parse step and the next read.
final class ConnectionReader {
    private static let chunkSize = 16 * 1024

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var finished = false
    private var pendingError: Error?

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// Pull one more chunk from the socket into `buffer`.
    private func fill(_ completion: @escaping (Error?) -> Void) {
        if let error = pendingError {
            completion(error)
            return
        }
        if finished {
            completion(ProxyError.eof)
            return
        }
        connection.receive(minimumIncompleteLength: 1,
                           maximumLength: Self.chunkSize) { [weak self] data, _, isComplete, error in
            guard let self else { completion(ProxyError.eof); return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                completion(nil)
                return
            }
            if let error {
                self.finished = true
                self.pendingError = error
                completion(error)
                return
            }
            if isComplete {
                self.finished = true
                completion(ProxyError.eof)
                return
            }
            // No payload and not complete: read again.
            self.fill(completion)
        }
    }

    /// Hand over any bytes already buffered (e.g. a TLS ClientHello that
    /// arrived together with a CONNECT request) and clear them. No receive is
    /// issued, so the connection is free for a raw pump afterwards.
    func takeBuffered() -> Data {
        let pending = buffer
        buffer.removeAll(keepingCapacity: false)
        return pending
    }

    /// Read one CRLF / LF terminated line, without the line ending.
    func readLine(maxLength: Int = 8192, _ completion: @escaping (Result<String, Error>) -> Void) {
        func attempt() {
            if let index = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<index)
                buffer.removeSubrange(buffer.startIndex...index)
                var line = String(bytes: lineData, encoding: .isoLatin1) ?? ""
                if line.hasSuffix("\r") { line.removeLast() }
                completion(.success(line))
                return
            }
            if buffer.count >= maxLength {
                buffer.removeAll(keepingCapacity: false)
                completion(.failure(ProxyError.badRequest))
                return
            }
            fill { [weak self] error in
                if let error {
                    completion(.failure(error))
                } else {
                    self?.queue.async { attempt() }
                }
            }
        }
        attempt()
    }

    /// Read request headers until the blank line.
    func readHeaders(_ completion: @escaping (Result<HeaderBag, Error>) -> Void) {
        var bag = HeaderBag()
        func next() {
            readLine { result in
                switch result {
                case .failure(let error):
                    completion(.failure(error))
                case .success(let line):
                    if line.isEmpty { completion(.success(bag)); return }
                    guard let colon = line.firstIndex(of: ":") else { next(); return }
                    let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                    let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    bag.add(name: name, value: value)
                    next()
                }
            }
        }
        next()
    }

    /// Read exactly `length` bytes.
    func readExactly(_ length: Int, _ completion: @escaping (Result<Data, Error>) -> Void) {
        if length <= 0 {
            completion(.success(Data()))
            return
        }
        var output = Data()
        output.reserveCapacity(min(length, 256 * 1024))

        func step() {
            if !buffer.isEmpty {
                let take = min(length - output.count, buffer.count)
                output.append(buffer.prefix(take))
                buffer.removeFirst(take)
            }
            if output.count >= length {
                completion(.success(output))
                return
            }
            fill { [weak self] error in
                if let error {
                    completion(.failure(error))
                } else {
                    self?.queue.async { step() }
                }
            }
        }
        step()
    }

    /// Stream everything until the peer closes, without storing it.
    func readToEnd(onChunk: @escaping (Data) -> Void,
                   completion: @escaping (Error?) -> Void) {
        func next() {
            if !buffer.isEmpty {
                let chunk = buffer
                buffer.removeAll(keepingCapacity: false)
                onChunk(chunk)
            }
            if let error = pendingError {
                completion(error)
                return
            }
            if finished {
                completion(nil)
                return
            }
            connection.receive(minimumIncompleteLength: 1,
                               maximumLength: Self.chunkSize) { [weak self] data, _, isComplete, error in
                guard let self else { completion(ProxyError.eof); return }
                if let data, !data.isEmpty { onChunk(data) }
                if let error {
                    self.finished = true
                    self.pendingError = error
                    completion(error)
                    return
                }
                if isComplete {
                    self.finished = true
                    completion(nil)
                    return
                }
                self.queue.async { next() }
            }
        }
        next()
    }
}
