import Foundation
import Network

/// Lightweight local HTTP MCP server bound strictly to 127.0.0.1 (loopback only).
public final class LocalHTTPMCPServer {
    public let port: UInt16
    private let router: MCPToolRouter
    private let queue = DispatchQueue(label: "io.lensvault.http-mcp", qos: .userInitiated)
    private var listener: NWListener?

    public init(port: UInt16 = 48120, router: MCPToolRouter) {
        self.port = port
        self.router = router
    }

    public var isRunning: Bool {
        listener != nil
    }

    public func start() throws {
        guard listener == nil else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "LensVaultMCP", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(port)"])
        }

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        let newListener = try NWListener(using: params)
        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        newListener.start(queue: queue)
        self.listener = newListener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] data, _, _, _ in
            guard let self else {
                connection.cancel()
                return
            }
            let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let response = self.handleHTTPRequest(raw)
            let responseData = Data(response.utf8)
            connection.send(content: responseData, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    /// Pure HTTP/1.1 request parser and dispatcher for `/health` and `/mcp`.
    public func handleHTTPRequest(_ raw: String) -> String {
        let parts = raw.components(separatedBy: "\r\n\r\n")
        let headerSection = parts.first ?? ""
        let body = parts.count > 1 ? parts.dropFirst().joined(separator: "\r\n\r\n") : ""
        let requestLine = headerSection.components(separatedBy: "\r\n").first ?? ""
        let tokens = requestLine.split(separator: " ")

        guard tokens.count >= 2 else {
            return makeHTTPResponse(status: "400 Bad Request", body: #"{"error":"Malformed HTTP request"}"#)
        }

        let method = String(tokens[0]).uppercased()
        let path = String(tokens[1])

        if method == "GET" && path == "/health" {
            return makeHTTPResponse(status: "200 OK", body: #"{"status":"ok","service":"lensvault-mcp"}"#)
        }

        if method == "POST" && path == "/mcp" {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return makeHTTPResponse(status: "400 Bad Request", body: #"{"error":"Empty JSON-RPC body"}"#)
            }
            let jsonResponse = router.handleJSONLine(trimmed)
            return makeHTTPResponse(status: "200 OK", body: jsonResponse)
        }

        return makeHTTPResponse(status: "404 Not Found", body: #"{"error":"Not found"}"#)
    }

    private func makeHTTPResponse(status: String, body: String) -> String {
        let byteCount = body.utf8.count
        return "HTTP/1.1 \(status)\r\n"
            + "Content-Type: application/json\r\n"
            + "Content-Length: \(byteCount)\r\n"
            + "Connection: close\r\n\r\n"
            + body
    }
}
