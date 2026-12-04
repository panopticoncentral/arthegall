import CryptoKit
import Foundation
import Security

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
    var request = URLRequest(url: try Self.endpoint(address))
    request.httpMethod = "POST"
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.httpShouldSetCookies = false
    configuration.timeoutIntervalForRequest = 30
    let pin = ServerPin(fingerprint)
    let session = URLSession(configuration: configuration, delegate: pin, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let data: Data
    let response: URLResponse
    do { (data, response) = try await session.data(for: request) } catch {
      if let failure = pin.failure {
        throw URLError(
          .serverCertificateUntrusted,
          userInfo: [
            NSLocalizedDescriptionKey: failure
          ])
      }
      throw error
    }
    let status = (response as? HTTPURLResponse)?.statusCode
    // Only the API's explicit action rejection settles a pending submission. A
    // credential or network failure may follow a previously successful attempt.
    guard status == 200 || status == 400 else {
      let message =
        status == 401
        ? "Operator access was denied. Import a valid connection file from this server."
        : "Unexpected response from the operator endpoint (HTTP \(status ?? 0))."
      throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: message])
    }
    return data
  }
}

private final class ServerPin: NSObject, URLSessionTaskDelegate {
  let fingerprint: String
  private let lock = NSLock()
  private var rejection: String?
  var failure: String? { lock.withLock { rejection } }

  init(_ fingerprint: String) { self.fingerprint = fingerprint.lowercased() }
  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
    else {
      completionHandler(.performDefaultHandling, nil)
      return
    }
    guard let trust = challenge.protectionSpace.serverTrust,
      let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
      SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map({ String(format: "%02x", $0) })
        .joined() == fingerprint
    else {
      lock.withLock { rejection = "Server certificate differs from the exported connection file." }
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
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
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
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
