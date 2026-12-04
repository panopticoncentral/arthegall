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
    let pin = ServerPin(fingerprint)
    let queue = DispatchQueue(label: "org.arthegall.operator-https")
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    sec_protocol_options_set_verify_block(
      tls.securityProtocolOptions,
      { _, trust, complete in
        complete(pin.verify(sec_trust_copy_ref(trust).takeRetainedValue()))
      }, queue)
    let connection = NWConnection(
      host: NWEndpoint.Host(peer), port: port, using: NWParameters(tls: tls))
    // HTTP/1.0 requests a close-delimited response, including for large histories.
    // Only this pinned TLS connection carries the credential. Redirects are never followed.
    var request = Data(
      ("POST /operator HTTP/1.0\r\nHost: " + authority
        + "\r\nAuthorization: Bearer " + token
        + "\r\nContent-Type: application/json\r\nContent-Length: " + String(body.count)
        + "\r\nConnection: close\r\n\r\n").utf8)
    request.append(body)
    // A request can enter waiting (for example, after a refused connection).
    // Surface the original network error and let the operator retry.
    let waitingError = OSAllocatedUnfairLock<NWError?>(initialState: nil)
    connection.stateUpdateHandler = { [weak connection] state in
      if case .waiting(let error) = state {
        waitingError.withLock { $0 = error }
        connection?.cancel()
      }
    }
    let deadline = DispatchTime.now() + 30
    let timeout = DispatchWorkItem { connection.cancel() }
    queue.asyncAfter(deadline: deadline, execute: timeout)
    defer {
      timeout.cancel()
      connection.cancel()
    }
    let wire: Data
    do {
      wire = try await withTaskCancellationHandler {
        try Task.checkCancellation()
        connection.start(queue: queue)
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
          connection.send(
            content: request,
            completion: .contentProcessed { error in
              if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
        var wire = Data()
        while true {
          let (chunk, ended): (Data?, Bool) = try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
              data, _, ended, error in
              if let error {
                done.resume(throwing: error)
              } else {
                done.resume(returning: (data, ended))
              }
            }
          }
          if let chunk { wire.append(chunk) }
          if ended { return wire }
        }
      } onCancel: {
        connection.cancel()
      }
    } catch {
      if let failure = pin.failure {
        throw URLError(.serverCertificateUntrusted, userInfo: [NSLocalizedDescriptionKey: failure])
      }
      try Task.checkCancellation()
      if let failure = waitingError.withLock({ $0 }) { throw failure }
      if DispatchTime.now() >= deadline { throw URLError(.timedOut) }
      throw error
    }
    let (status, data) = try Self.parseReply(wire)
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

  static func parseReply(_ wire: Data) throws -> (Int, Data) {
    guard let boundary = wire.range(of: Data("\r\n\r\n".utf8)),
      boundary.upperBound <= 65536
    else { throw URLError(.cannotParseResponse) }
    let message = CFHTTPMessageCreateEmpty(nil, false).takeRetainedValue()
    let parsed = wire.withUnsafeBytes { bytes in
      CFHTTPMessageAppendBytes(
        message, bytes.bindMemory(to: UInt8.self).baseAddress!, boundary.upperBound)
    }
    guard parsed, CFHTTPMessageIsHeaderComplete(message),
      CFHTTPMessageCopyHeaderFieldValue(message, "Transfer-Encoding" as CFString)?
        .takeRetainedValue() == nil
    else { throw URLError(.cannotParseResponse) }
    let body = wire.suffix(from: boundary.upperBound)
    if let length = CFHTTPMessageCopyHeaderFieldValue(message, "Content-Length" as CFString)?
      .takeRetainedValue(),
      Int(length as String) != body.count
    {
      throw URLError(.cannotParseResponse)
    }
    return (CFHTTPMessageGetResponseStatusCode(message), Data(body))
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
