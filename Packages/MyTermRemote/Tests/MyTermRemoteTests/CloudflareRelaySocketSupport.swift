import CryptoKit
import Foundation
import Network
import Testing
@testable import MyTermRemote

func startSocketServer(
    _ serve: @escaping @Sendable (NWConnection) async throws -> Void
) async throws -> (NWListener, URL) {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { connection in
        connection.start(queue: .global())
        Task {
            defer { connection.cancel() }
            do { try await serve(connection) } catch { Issue.record(error) }
        }
    }
    let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
        listener.stateUpdateHandler = { [listener] state in
            switch state {
            case .ready:
                listener.stateUpdateHandler = nil
                if let port = listener.port { continuation.resume(returning: port.rawValue) }
                else { continuation.resume(throwing: URLError(.cannotConnectToHost)) }
            case .failed(let error):
                listener.stateUpdateHandler = nil
                continuation.resume(throwing: error)
            default: break
            }
        }
        listener.start(queue: .global())
    }
    return (listener, try #require(URL(string: "ws://127.0.0.1:\(port)/")))
}

func untilClientWrites(on connection: NWConnection) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { _, _, _, _ in
            continuation.resume()
        }
    }
}

func socketTextFrame(_ text: String) -> Data {
    let payload = Data(text.utf8)
    precondition(payload.count < 126)
    return Data([0x81, UInt8(payload.count)]) + payload
}

func sendToSocket(_ data: Data, on connection: NWConnection) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        connection.send(content: data, completion: .contentProcessed { error in
            if let error { continuation.resume(throwing: error) }
            else { continuation.resume() }
        })
    }
}

func sendUpgrade(on connection: NWConnection, frame: Data) async throws {
    var request = Data()
    while request.range(of: Data("\r\n\r\n".utf8)) == nil {
        let chunk: Data = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(throwing: URLError(.networkConnectionLost)) }
            }
        }
        request.append(chunk)
        guard request.count <= 4096 else { throw URLError(.badServerResponse) }
    }
    let headers = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")
    let key = try #require(headers.first { $0.lowercased().hasPrefix("sec-websocket-key:") }?
        .split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces))
    let challenge = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    let accept = Data(Insecure.SHA1.hash(data: Data(challenge.utf8))).base64EncodedString()
    let response = [
        "HTTP/1.1 101 Switching Protocols",
        "Upgrade: websocket",
        "Connection: Upgrade",
        "Sec-WebSocket-Accept: \(accept)",
        "Sec-WebSocket-Extensions: permessage-deflate", "", "",
    ].joined(separator: "\r\n")
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        connection.send(content: Data(response.utf8) + frame, isComplete: true,
                        completion: .contentProcessed { error in
            if let error { continuation.resume(throwing: error) }
            else { continuation.resume() }
        })
    }
}
