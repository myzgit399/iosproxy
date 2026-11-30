import Foundation
import Network

/// Sequential reader on top of NWConnection. Buffers bytes so HTTP lines,
/// fixed-length bodies and chunked bodies can be parsed exactly like the
/// Java InputStream implementation in the Android app.
final class ConnectionReader {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var finished = false

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// Delivers the next available bytes (or EOF/error) on `queue`.
    private func waitForData(_ completion: @escaping (Result<Data, Error>) -> Void) {
        if !buffer.isEmpty {
            let chunk = buffer
            buffer.removeAll(keepingCapacity: true)
            completion(.success(chunk))
            return
        }
        if finished {
            completion(.failure(ProxyError.eof))
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { completion(.failure(ProxyError.eof)); return }
            if let data, !data.isEmpty {
                buffer.append(data)
                let chunk = buffer
                buffer.removeAll(keepingCapacity: true)
                completion(.success(chunk))
                return
            }
            if let error {
                finished = true
                completion(.failure(error))
                return
            }
            if isComplete {
                finished = true
                completion(.failure(ProxyError.eof))
                return
            }
            waitForData(completion)
        }
    }

    /// Hand off the connection to a raw byte pump. Delivers every byte that
    /// was already buffered or arrives before the next receive is cancelled,
    /// then stops — no pipelined bytes (e.g. a TLS ClientHello sent together
    /// with CONNECT) are lost.
    func drainRemaining(_ onChunk: @escaping (Data) -> Void,
                        completion: @escaping () -> Void) {
        func next() {
            if !buffer.isEmpty {
                let chunk = buffer
                buffer.removeAll(keepingCapacity: true)
                onChunk(chunk)
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else { completion(); return }
                if let data, !data.isEmpty { onChunk(data) }
                if error != nil || isComplete {
                    completion()
                    return
                }
                self.queue.async { next() }
            }
        }
        next()
    }

    /// Read one CRLF / LF terminated line, without the line ending.
    func readLine(maxLength: Int = 8192, _ completion: @escaping (Result<String, Error>) -> Void) {
        if let index = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<index)
            buffer.removeSubrange(buffer.startIndex...index)
            var line = String(bytes: lineData, encoding: .isoLatin1) ?? ""
            if line.hasSuffix("\r") { line.removeLast() }
            completion(.success(line))
            return
        }
        if buffer.count >= maxLength {
            buffer.removeAll(keepingCapacity: true)
            completion(.failure(ProxyError.badRequest))
            return
        }
        waitForData { [weak self] result in
            switch result {
            case .success: self?.readLine(maxLength: maxLength, completion)
            case .failure(let error): completion(.failure(error))
            }
        }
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
        var output = Data()
        output.reserveCapacity(min(max(0, length), 64 * 1024))
        func next() {
            let remaining = length - output.count
            if remaining <= 0 { completion(.success(output)); return }
            if !buffer.isEmpty {
                let take = min(remaining, buffer.count)
                output.append(buffer.prefix(take))
                buffer.removeFirst(take)
                next()
                return
            }
            waitForData { [weak self] result in
                switch result {
                case .failure(let error): completion(.failure(error))
                case .success: next()
                }
            }
        }
        next()
    }

    /// Stream everything until the peer closes, without storing it.
    func readToEnd(onChunk: @escaping (Data) -> Void,
                   completion: @escaping (Error?) -> Void) {
        func next() {
            if !buffer.isEmpty {
                let chunk = buffer
                buffer.removeAll(keepingCapacity: true)
                onChunk(chunk)
            }
            if finished { completion(nil); return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else { completion(ProxyError.eof); return }
                if let data, !data.isEmpty { onChunk(data) }
                if let error {
                    finished = true
                    completion(error)
                    return
                }
                if isComplete {
                    finished = true
                    completion(nil)
                    return
                }
                next()
            }
        }
        next()
    }
}
