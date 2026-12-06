import Foundation
import Network

/// Local, token-protected HTTP server for the phone listener/controller.
///
/// It serves a static web UI from the app bundle, exposes a few JSON
/// endpoints and streams decoded 8 kHz s16 PCM as a chunked response.
final class RemoteServer {
    let port: UInt16
    private let token: String
    private let webRoot: URL
    private let queue = DispatchQueue(label: "stringsx.remote-server")

    private var listener: NWListener?
    private var streamClients: [ObjectIdentifier: NWConnection] = [:]
    private(set) var running = false

    // All providers/handlers are invoked on the main thread.
    var statusProvider: () -> [String: Any] = { [:] }
    var reflectorProvider: () -> [[String: Any]] = { [] }
    var roomsProvider: (String, @escaping ([[String: Any]]) -> Void) -> Void = { _, done in
        done([])
    }
    var commandHandler: ([String: Any]) -> [String: Any] = { _ in ["ok": true] }

    init(token: String, port: UInt16 = 8765, webRoot: URL) {
        self.token = token
        self.port = port
        self.webRoot = webRoot
    }

    func start() throws {
        guard listener == nil else {
            running = true
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "StringsX.Remote", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid port"])
        }
        let listener = try NWListener(using: params, on: nwPort)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed = state {
                DispatchQueue.main.async { self.running = false }
                self.listener?.cancel()
                self.listener = nil
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
        running = true
    }

    func stop() {
        running = false
        listener?.cancel()
        listener = nil
        queue.async {
            for (_, connection) in self.streamClients { connection.cancel() }
            self.streamClients.removeAll()
        }
    }

    /// Called from the main thread with decoded PCM.
    func broadcast(_ pcm: [Int16]) {
        guard !pcm.isEmpty else { return }
        queue.async {
            guard !self.streamClients.isEmpty else { return }
            let payload = pcm.withUnsafeBytes { Data($0) }
            var frame = Data()
            frame.append(String(format: "%X\r\n", payload.count).data(using: .utf8)!)
            frame.append(payload)
            frame.append(Data("\r\n".utf8))
            for (id, connection) in self.streamClients {
                connection.send(content: frame, completion: .contentProcessed { error in
                    if error != nil {
                        self.queue.async { self.streamClients.removeValue(forKey: id) }
                    }
                })
            }
        }
    }

    // MARK: - HTTP

    private func handle(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled:
                self.queue.async {
                    self.streamClients.removeValue(forKey: ObjectIdentifier(connection))
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        readRequest(connection, buffer: Data())
    }

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] chunk, _, isComplete, error in
            guard let self else { return }
            var data = buffer
            if let chunk { data.append(chunk) }
            if error != nil {
                connection.cancel()
                return
            }
            guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete { connection.cancel() } else { self.readRequest(connection, buffer: data) }
                return
            }
            let head = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
            let body = data[headerEnd.upperBound...]
            let lines = head.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                connection.cancel()
                return
            }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else {
                connection.cancel()
                return
            }
            let method = String(parts[0]).uppercased()
            let target = String(parts[1])
            let length = Int(headers["content-length"] ?? "0") ?? 0
            if body.count < length {
                self.readRequest(connection, buffer: data)
                return
            }
            let requestBody = Data(body.prefix(length))
            self.route(connection, method: method, target: target, body: requestBody)
        }
    }

    private func route(_ connection: NWConnection, method: String, target: String,
                       body: Data) {
        guard let components = URLComponents(string: "http://localhost" + target) else {
            connection.cancel()
            return
        }
        let path = components.path
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }

        let protected = path == "/stream" || path.hasPrefix("/api/")
        if protected, query["token"] != token {
            sendText(connection, status: 403, text: "Forbidden")
            return
        }

        if method == "GET", path == "/stream" {
            startStream(connection)
            return
        }

        if method == "GET", path == "/api/status" {
            DispatchQueue.main.async {
                self.sendJSON(connection, self.statusProvider())
            }
            return
        }

        if method == "GET", path == "/api/reflectors" {
            DispatchQueue.main.async {
                self.sendJSON(connection, self.reflectorProvider())
            }
            return
        }

        if method == "GET", path == "/api/rooms" {
            let host = query["host"] ?? ""
            guard !host.isEmpty else {
                sendJSON(connection, ["error": "missing host"])
                return
            }
            DispatchQueue.main.async {
                self.roomsProvider(host) { rooms in
                    self.sendJSON(connection, rooms)
                }
            }
            return
        }

        if method == "POST", path == "/api/command" {
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                sendJSON(connection, ["error": "invalid json"])
                return
            }
            DispatchQueue.main.async {
                self.sendJSON(connection, self.commandHandler(object))
            }
            return
        }

        if method == "GET" {
            serveStatic(connection, path: path)
        } else {
            sendText(connection, status: 405, text: "Method Not Allowed")
        }
    }

    private func startStream(_ connection: NWConnection) {
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/octet-stream\r\n"
            + "Transfer-Encoding: chunked\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: keep-alive\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        queue.async {
            self.streamClients[ObjectIdentifier(connection)] = connection
        }
    }

    private func serveStatic(_ connection: NWConnection, path: String) {
        let relative = path == "/" ? "index.html" : String(path.dropFirst())
        let file = webRoot.appendingPathComponent(relative).standardizedFileURL
        let root = webRoot.standardizedFileURL
        guard file.path.hasPrefix(root.path) else {
            sendText(connection, status: 403, text: "Forbidden")
            return
        }
        guard let data = try? Data(contentsOf: file) else {
            sendText(connection, status: 404, text: "Not Found")
            return
        }
        let type: String
        switch file.pathExtension.lowercased() {
        case "html": type = "text/html; charset=utf-8"
        case "js": type = "text/javascript; charset=utf-8"
        case "css": type = "text/css; charset=utf-8"
        case "json": type = "application/json"
        case "svg": type = "image/svg+xml"
        case "png": type = "image/png"
        case "ico": type = "image/x-icon"
        default: type = "application/octet-stream"
        }
        send(connection, status: 200, type: type, body: data)
    }

    private func sendJSON(_ connection: NWConnection, _ object: Any) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else {
            sendText(connection, status: 500, text: "JSON error")
            return
        }
        send(connection, status: 200, type: "application/json", body: data)
    }

    private func sendText(_ connection: NWConnection, status: Int, text: String) {
        send(connection, status: status, type: "text/plain; charset=utf-8",
             body: Data(text.utf8))
    }

    private func send(_ connection: NWConnection, status: Int, type: String, body: Data) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        default: reason = "Error"
        }
        let head = "HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: \(type)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
