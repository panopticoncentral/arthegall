import CryptoKit
import Foundation
import Network
import Security
import os

typealias Record = [String: Any]

struct OperatorError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

// A host-issued connection file pins the leaf certificate independently of its LAN or tailnet address.
struct RemoteConnection: Codable, Equatable {
  var address: String
  let id: UUID
  let server: String
  let name: String
  let token: String
  let fingerprint: String

  static func endpoint(_ address: String) throws -> URL {
    guard var parts = URLComponents(string: address),
      parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
      parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
      parts.path.isEmpty || parts.path == "/",
      parts.port.map({ (1...65535).contains($0) }) ?? true
    else { throw OperatorError("Enter the HTTPS server address, including the listener port.") }
    parts.path = "/operator"
    guard let url = parts.url else { throw OperatorError("Invalid server address.") }
    return url
  }

  static func read(from file: URL) throws -> Self {
    let profile = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    try profile.validate()
    return profile
  }

  func validate() throws {
    _ = try Self.endpoint(address)
    guard server.utf8.count == 32, server.allSatisfy({ $0.isASCII && $0.isHexDigit }),
      fingerprint.utf8.count == 64, fingerprint.allSatisfy({ $0.isASCII && $0.isHexDigit }),
      token.utf8.count == 43,
      token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
    else { throw OperatorError("Invalid operator connection file.") }
  }

  func post(_ body: Data) async throws -> Data {
    try validate()
    let url = try Self.endpoint(address)
    guard let host = url.host(percentEncoded: true),
      let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? 443))
    else { throw URLError(.badURL) }
    let peer = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    let authority = url.port.map { host + ":" + String($0) } ?? host
    let channel = await RemoteConnectionPool.shared.channel(
      address: address, fingerprint: fingerprint, token: token)
    let (status, data) = try await channel.post(
      body: body, authority: authority, token: token, peer: peer, port: port,
      fingerprint: fingerprint)
    // Only the API's explicit action rejection settles a pending submission. A
    // credential or network failure may follow a previously successful attempt.
    guard status == 200 || status == 400 else {
      let message =
        status == 401
        ? "Operator access was denied. Import a valid connection file from this server."
        : "Unexpected response from the operator endpoint (HTTP \(status))."
      throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: message])
    }
    return data
  }

  static func decodeChunked(_ raw: Data) throws -> (body: Data, consumed: Int)? {
    var result = Data()
    var index = raw.startIndex
    let crlf = Data("\r\n".utf8)
    while true {
      guard let lineEnd = raw.range(of: crlf, in: index..<raw.endIndex) else { return nil }
      let line = String(decoding: raw[index..<lineEnd.lowerBound], as: UTF8.self)
      let sizeText = line.split(separator: ";", maxSplits: 1).first?
        .trimmingCharacters(in: .whitespaces) ?? ""
      guard !sizeText.isEmpty, let size = Int(sizeText, radix: 16), size >= 0 else {
        throw URLError(.cannotParseResponse)
      }
      index = lineEnd.upperBound
      if size == 0 {
        if raw[index...].starts(with: crlf) {
          return (result, raw.distance(from: raw.startIndex, to: index) + 2)
        }
        let endMarker = Data("\r\n\r\n".utf8)
        guard let trailerEnd = raw.range(of: endMarker, in: index..<raw.endIndex) else {
          return nil
        }
        return (result, raw.distance(from: raw.startIndex, to: trailerEnd.upperBound))
      }
      guard raw.distance(from: index, to: raw.endIndex) >= size + 2 else { return nil }
      let chunkEnd = raw.index(index, offsetBy: size)
      let next = raw.index(chunkEnd, offsetBy: 2)
      guard raw[chunkEnd..<next] == crlf else { throw URLError(.cannotParseResponse) }
      result.append(raw[index..<chunkEnd])
      index = next
    }
  }

  static func parseHeader(_ wire: Data) throws -> (
    status: Int, contentLength: Int?, chunked: Bool, shouldClose: Bool, headerLength: Int
  ) {
    guard let boundary = wire.range(of: Data("\r\n\r\n".utf8)) else {
      throw URLError(.cannotParseResponse)
    }
    let headerLength = wire.distance(from: wire.startIndex, to: boundary.upperBound)
    guard headerLength <= 65536 else { throw URLError(.cannotParseResponse) }
    let message = CFHTTPMessageCreateEmpty(nil, false).takeRetainedValue()
    let parsed = wire.withUnsafeBytes { bytes in
      CFHTTPMessageAppendBytes(
        message, bytes.bindMemory(to: UInt8.self).baseAddress!, headerLength)
    }
    guard parsed, CFHTTPMessageIsHeaderComplete(message) else {
      throw URLError(.cannotParseResponse)
    }
    let transfer =
      (CFHTTPMessageCopyHeaderFieldValue(message, "Transfer-Encoding" as CFString)?
        .takeRetainedValue() as String?)?.lowercased()
    let chunked: Bool
    if let transfer {
      guard transfer.contains("chunked") else { throw URLError(.cannotParseResponse) }
      chunked = true
    } else {
      chunked = false
    }
    var contentLength: Int? = nil
    if !chunked,
      let lengthHeader = CFHTTPMessageCopyHeaderFieldValue(message, "Content-Length" as CFString)?
        .takeRetainedValue() as String?
    {
      guard let parsedLength = Int(lengthHeader.trimmingCharacters(in: .whitespaces)),
        parsedLength >= 0
      else { throw URLError(.cannotParseResponse) }
      contentLength = parsedLength
    }
    let connectionHeader =
      (CFHTTPMessageCopyHeaderFieldValue(message, "Connection" as CFString)?
        .takeRetainedValue() as String?)?.lowercased() ?? ""
    let shouldClose = connectionHeader.contains("close")
    return (
      CFHTTPMessageGetResponseStatusCode(message), contentLength, chunked, shouldClose,
      headerLength
    )
  }

  static func parseReply(_ wire: Data) throws -> (Int, Data) {
    let header = try parseHeader(wire)
    let bodyStart = wire.index(wire.startIndex, offsetBy: header.headerLength)
    let body = Data(wire[bodyStart...])
    if header.chunked {
      guard let decoded = try decodeChunked(body), decoded.consumed == body.count else {
        throw URLError(.cannotParseResponse)
      }
      return (header.status, decoded.body)
    }
    if let length = header.contentLength, length != body.count {
      throw URLError(.cannotParseResponse)
    }
    return (header.status, body)
  }
}

private struct ChannelKey: Hashable {
  let address: String
  let fingerprint: String
  let token: String
}

private actor RemoteConnectionPool {
  static let shared = RemoteConnectionPool()
  private var channels: [ChannelKey: KeepAliveChannel] = [:]

  func channel(address: String, fingerprint: String, token: String) -> KeepAliveChannel {
    let key = ChannelKey(address: address, fingerprint: fingerprint.lowercased(), token: token)
    if let existing = channels[key] { return existing }
    let created = KeepAliveChannel()
    channels[key] = created
    return created
  }
}

// Reuses a single pinned TLS HTTP/1.1 connection per server profile across polls.
// Redirects are never followed; credentials only travel on this pinned socket.
private actor KeepAliveChannel {
  private let queue = DispatchQueue(label: "org.arthegall.operator-https")
  private var connection: NWConnection?
  private var pin: ServerPin?
  private var waitingError: OSAllocatedUnfairLock<NWError?>?
  private var buffer = Data()

  private func reset() {
    connection?.cancel()
    connection = nil
    pin = nil
    waitingError = nil
    buffer.removeAll(keepingCapacity: false)
  }

  private func openConnection(peer: String, port: NWEndpoint.Port, fingerprint: String) -> (
    NWConnection, ServerPin, OSAllocatedUnfairLock<NWError?>
  ) {
    let pin = ServerPin(fingerprint)
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    sec_protocol_options_set_verify_block(
      tls.securityProtocolOptions,
      { _, trust, complete in
        complete(pin.verify(sec_trust_copy_ref(trust).takeRetainedValue()))
      }, queue)
    let conn = NWConnection(
      host: NWEndpoint.Host(peer), port: port, using: NWParameters(tls: tls))
    let waiting = OSAllocatedUnfairLock<NWError?>(initialState: nil)
    conn.stateUpdateHandler = { [weak conn] state in
      if case .waiting(let error) = state {
        waiting.withLock { $0 = error }
        conn?.cancel()
      }
    }
    conn.start(queue: queue)
    self.connection = conn
    self.pin = pin
    self.waitingError = waiting
    self.buffer.removeAll(keepingCapacity: true)
    return (conn, pin, waiting)
  }

  func post(
    body: Data, authority: String, token: String, peer: String, port: NWEndpoint.Port,
    fingerprint: String
  ) async throws -> (Int, Data) {
    var request = Data(
      ("POST /operator HTTP/1.1\r\nHost: " + authority
        + "\r\nAuthorization: Bearer " + token
        + "\r\nContent-Type: application/json\r\nContent-Length: " + String(body.count)
        + "\r\nConnection: keep-alive\r\n\r\n").utf8)
    request.append(body)

    for attempt in 0..<2 {
      let reused = connection != nil
      let (active, activePin, activeWaiting): (
        NWConnection, ServerPin, OSAllocatedUnfairLock<NWError?>
      )
      if let conn = connection, let pin = pin, let waiting = waitingError {
        active = conn
        activePin = pin
        activeWaiting = waiting
      } else {
        (active, activePin, activeWaiting) = openConnection(
          peer: peer, port: port, fingerprint: fingerprint)
      }

      let deadline = DispatchTime.now() + 30
      let timeout = DispatchWorkItem { active.cancel() }
      queue.asyncAfter(deadline: deadline, execute: timeout)
      defer { timeout.cancel() }

      var receivedAnyBytes = false
      do {
        let reply: (Int, Data, Bool) = try await withTaskCancellationHandler {
          try Task.checkCancellation()
          try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            active.send(
              content: request,
              completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
              })
          }

          func readChunk() async throws -> (Data?, Bool) {
            try await withCheckedThrowingContinuation { done in
              active.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                data, _, ended, error in
                if let error {
                  done.resume(throwing: error)
                } else {
                  done.resume(returning: (data, ended))
                }
              }
            }
          }

          let delimiter = Data("\r\n\r\n".utf8)
          var streamEnded = false
          while buffer.range(of: delimiter) == nil {
            if buffer.count > 65536 { throw URLError(.cannotParseResponse) }
            let (chunk, ended) = try await readChunk()
            if let chunk, !chunk.isEmpty {
              receivedAnyBytes = true
              buffer.append(chunk)
            }
            if ended {
              streamEnded = true
              break
            }
          }
          if buffer.isEmpty && streamEnded { throw URLError(.networkConnectionLost) }

          let header = try RemoteConnection.parseHeader(buffer)
          buffer = Data(buffer.dropFirst(header.headerLength))

          let responseBody: Data
          if header.chunked {
            while true {
              if let decoded = try RemoteConnection.decodeChunked(buffer) {
                responseBody = decoded.body
                buffer = Data(buffer.dropFirst(decoded.consumed))
                break
              }
              if streamEnded { throw URLError(.cannotParseResponse) }
              let (chunk, ended) = try await readChunk()
              if let chunk, !chunk.isEmpty { buffer.append(chunk) }
              if ended { streamEnded = true }
            }
          } else if let contentLength = header.contentLength {
            while buffer.count < contentLength {
              if streamEnded { throw URLError(.cannotParseResponse) }
              let (chunk, ended) = try await readChunk()
              if let chunk, !chunk.isEmpty { buffer.append(chunk) }
              if ended { streamEnded = true }
            }
            responseBody = Data(buffer.prefix(contentLength))
            buffer = Data(buffer.dropFirst(contentLength))
          } else {
            while !streamEnded {
              let (chunk, ended) = try await readChunk()
              if let chunk, !chunk.isEmpty { buffer.append(chunk) }
              if ended { streamEnded = true }
            }
            responseBody = buffer
            buffer.removeAll(keepingCapacity: false)
          }

          let closeAfter =
            streamEnded || header.shouldClose || header.status == 401 || header.status == 403
            || (!header.chunked && header.contentLength == nil)
          return (header.status, responseBody, closeAfter)
        } onCancel: {
          active.cancel()
        }

        if reply.2 { reset() }
        return (reply.0, reply.1)
      } catch {
        reset()
        if let failure = activePin.failure {
          throw URLError(
            .serverCertificateUntrusted, userInfo: [NSLocalizedDescriptionKey: failure])
        }
        try Task.checkCancellation()
        // A pooled keep-alive socket may have been closed by the server while idle.
        if reused && attempt == 0 && !receivedAnyBytes && DispatchTime.now() < deadline {
          continue
        }
        if let failure = activeWaiting.withLock({ $0 }) { throw failure }
        if DispatchTime.now() >= deadline { throw URLError(.timedOut) }
        throw error
      }
    }
    throw URLError(.networkConnectionLost)
  }
}

private final class ServerPin {
  let fingerprint: String
  private let lock = NSLock()
  private var rejection: String?
  var failure: String? { lock.withLock { rejection } }

  init(_ fingerprint: String) { self.fingerprint = fingerprint.lowercased() }

  func verify(_ trust: SecTrust) -> Bool {
    guard
      let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
      SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map({ String(format: "%02x", $0) })
        .joined() == fingerprint
    else {
      lock.withLock { rejection = "Server certificate differs from the exported connection file." }
      return false
    }
    // The host explicitly vouched for this exact certificate, including older
    // self-signed installations without a TLS extended-key-usage extension.
    var error: CFError?
    guard SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
      SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
      SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
      SecTrustEvaluateWithError(trust, &error)
    else {
      lock.withLock {
        rejection = (error as Error?)?.localizedDescription ?? "Invalid server certificate."
      }
      return false
    }
    return true
  }
}

struct OperatorClient {
  let directory: URL
  var remote: RemoteConnection? = nil
  var pending: URL { directory.appendingPathComponent("mac-pending-request.json") }

  func issueConnection(name: String, address: String) async throws -> RemoteConnection {
    _ = try RemoteConnection.endpoint(address)
    guard var record = try await request(["op": "operator-device-add", "name": name]) as? Record
    else {
      throw OperatorError("Unexpected connection file response.")
    }
    record["address"] = address
    let profile = try JSONDecoder().decode(
      RemoteConnection.self, from: JSONSerialization.data(withJSONObject: record))
    try profile.validate()
    return profile
  }

  func request(_ envelope: Record) async throws -> Any {
    try await post(JSONSerialization.data(withJSONObject: envelope))
  }

  func post(_ data: Data) async throws -> Any {
    let response: Data
    if let remote {
      response = try await remote.post(data)
    } else {
      let path = directory.appendingPathComponent("admin.sock").path
      response = try await Task.detached { () throws -> Data in
        var failure: NSError?
        guard let reply = AGPost(path, data, &failure) else {
          throw failure ?? OperatorError("Could not connect to the control plane.")
        }
        return reply
      }.value
    }
    let result = try JSONSerialization.jsonObject(with: response)
    if let message = (result as? Record)?["error"] as? String { throw OperatorError(message) }
    return result
  }

  // Keep the exact submission until a definitive reply arrives, including across app restarts.
  func perform(_ envelope: Record) async throws -> Any {
    guard envelope["commandId"] != nil else { return try await request(envelope) }
    let data = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
    // Publish a complete file without replacing another outstanding submission.
    if remote != nil {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    let staging = directory.appendingPathComponent(".mac-request-" + UUID().uuidString)
    try data.write(to: staging, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: staging) }
    try FileManager.default.linkItem(at: staging, to: pending)
    return try await deliver(data)
  }

  func retry() async throws -> Any { try await deliver(Data(contentsOf: pending)) }

  func pendingSummary() -> (action: String, commandID: String)? {
    guard let data = try? Data(contentsOf: pending),
      let record = try? JSONSerialization.jsonObject(with: data) as? Record
    else { return nil }
    let action = (record["action"] as? String) ?? (record["op"] as? String) ?? "request"
    let commandID = (record["commandId"] as? String) ?? ""
    return (action, commandID)
  }

  func discardPending() throws {
    if FileManager.default.fileExists(atPath: pending.path) {
      try FileManager.default.removeItem(at: pending)
    }
  }

  private func deliver(_ data: Data) async throws -> Any {
    let result: Any
    do { result = try await post(data) } catch let rejection as OperatorError {
      try FileManager.default.removeItem(at: pending)
      throw rejection
    }
    try FileManager.default.removeItem(at: pending)
    return result
  }
}

func formatted(_ value: Any) -> String {
  if let text = value as? String { return text }
  if let data = try? JSONSerialization.data(
    withJSONObject: value,
    options: [.fragmentsAllowed, .prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
  {
    return String(decoding: data, as: UTF8.self)
  }
  return String(describing: value)
}
