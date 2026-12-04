import CryptoKit
import Foundation

// Both settings and exported profiles may contain a full-access operator credential.
func writePrivateJSON<T: Encodable>(_ value: T, to url: URL) throws {
  let data = try JSONEncoder().encode(value)
  let staging = url.deletingLastPathComponent().appendingPathComponent(
    ".arthegall-" + UUID().uuidString)
  let descriptor = open(staging.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
  guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
  defer { try? FileManager.default.removeItem(at: staging) }
  let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
  try file.write(contentsOf: data)
  try file.close()
  guard rename(staging.path, url.path) == 0 else {
    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
  }
}

struct Configuration: Codable, Equatable {
  static var location: URL {
    let base =
      ProcessInfo.processInfo.environment["ARTHEGALL_APP_DIR"].map { URL(fileURLWithPath: $0) }
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Arthegall")
    return base.appendingPathComponent("settings.json")
  }
  var controlDir =
    ProcessInfo.processInfo.environment["ARTHEGALL_CONTROL_DIR"] ?? "~/.arthegall/control"
  var runnerDir =
    ProcessInfo.processInfo.environment["ARTHEGALL_RUNNER_DIR"] ?? "~/.arthegall/runner"
  var searchPath = [
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
    "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
  ].joined(separator: ":")
  var remote: RemoteConnection?
  var operatorClient: OperatorClient {
    guard let remote else { return OperatorClient(directory: directory(.control)) }
    let key = remote.server.lowercased()
    let cache = Self.location.deletingLastPathComponent().appendingPathComponent("Servers")
      .appendingPathComponent(key)
    return OperatorClient(directory: cache, remote: remote)
  }
  var node = ""
  var host = "localhost", listen = "127.0.0.1", port = "7843", certificate = "", key = ""
  var runnerName = Host.current().localizedName ?? "Mac", runnerURL = "", ca = ""
  func save() throws {
    try remote?.validate()
    guard !controlDir.isEmpty, !runnerDir.isEmpty else {
      throw OperatorError("Choose both state directories.")
    }
    for path in [controlDir, runnerDir]
    where !(path as NSString).expandingTildeInPath.hasPrefix("/") {
      throw OperatorError("Choose an absolute state directory.")
    }
    guard directory(.control) != directory(.runner) else {
      throw OperatorError("Choose a separate directory for each service.")
    }
    try FileManager.default.createDirectory(
      at: Self.location.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try writePrivateJSON(self, to: Self.location)
  }
  static func load() throws -> Self {
    guard FileManager.default.fileExists(atPath: location.path) else { return Self() }
    let config = try JSONDecoder().decode(Self.self, from: Data(contentsOf: location))
    try config.remote?.validate()
    return config
  }
  func directory(_ role: Role) -> URL {
    URL(
      fileURLWithPath: ((role == .control ? controlDir : runnerDir) as NSString)
        .expandingTildeInPath
    ).standardizedFileURL.resolvingSymlinksInPath()
  }
}

enum Role: String, CaseIterable {
  case control, runner
  var title: String { self == .control ? "Control plane" : "Local runner" }
}

struct Service {
  let config: Configuration
  let role: Role
  var resources: URL = Bundle.main.resourceURL!
  var directory: URL { config.directory(role) }
  var label: String {
    let digest = SHA256.hash(data: Data(directory.path.utf8)).prefix(12).map {
      String(format: "%02x", $0)
    }.joined()
    return "org.arthegall.\(role.rawValue).\(digest)"
  }
  var domain: String { "gui/\(getuid())" }
  var log: URL { directory.appendingPathComponent("mac-service.log") }

  func recentLog() -> String {
    guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
    defer { try? handle.close() }
    guard let end = try? handle.seekToEnd() else { return "" }
    try? handle.seek(toOffset: end > 8192 ? end - 8192 : 0)
    return String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
  }

  private func launchctl(_ arguments: [String]) async throws -> String {
    try await Task.detached {
      let process = Process()
      let pipe = Pipe()
      process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
      process.arguments = arguments
      process.standardOutput = pipe
      process.standardError = pipe
      try process.run()
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      let output = String(decoding: data, as: UTF8.self)
      guard process.terminationStatus == 0 else {
        throw OperatorError(
          output.isEmpty ? "launchctl exited with status \(process.terminationStatus)." : output)
      }
      return output
    }.value
  }

  func stop() async throws {
    let target = domain + "/" + label
    _ = try await launchctl(["bootout", target])
    // bootout can return while launchd is still unregistering the old job.
    for _ in 0..<60 {
      if (try? await launchctl(["print", target])) == nil { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw OperatorError("The service is still stopping. Check its log before restarting.")
  }

  func start() async throws {
    let fm = FileManager.default
    try fm.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    if role == .control,
      (try? await OperatorClient(directory: directory).request(["op": "runners"])) != nil
    {
      throw OperatorError("Already connected to the control plane in this directory.")
    }
    if let status = try? await launchctl(["print", domain + "/" + label]) {
      if status.contains("state = running") {
        throw OperatorError("\(role.title) is already running.")
      }
      try await stop()
    }
    let node =
      config.node.isEmpty
      ? config.searchPath.split(separator: ":").map { String($0) + "/node" }.first(
        where: fm.isExecutableFile(atPath:))
      : (config.node as NSString).expandingTildeInPath
    guard let node, fm.isExecutableFile(atPath: node) else {
      throw OperatorError("Choose the installed Node.js executable in Setup.")
    }
    let module = role == .control ? "control-plane/service.js" : "runner/cli.js"
    let entry = resources.appendingPathComponent(
      "Services/node_modules/@arthegall/" + module)
    guard fm.fileExists(atPath: entry.path) else {
      throw OperatorError("The application's service resources are missing.")
    }
    var args = [node, entry.path, "--dir", directory.path]
    func option(_ flag: String, _ value: String) { if !value.isEmpty { args += [flag, value] } }
    if role == .control {
      guard let port = UInt16(config.port), port > 0 else {
        throw OperatorError("Choose a port from 1 to 65535.")
      }
      guard config.key.isEmpty == config.certificate.isEmpty else {
        throw OperatorError("Choose both a certificate and a private key.")
      }
      option("--port", config.port)
      option("--name", config.host)
      option("--listen", config.listen)
      option("--cert", (config.certificate as NSString).expandingTildeInPath)
      option("--key", (config.key as NSString).expandingTildeInPath)
    } else {
      option("--name", config.runnerName)
      // When resuming an identity, the runner reads its saved URL and trust settings.
      option(
        config.runnerURL.isEmpty ? "--default-url" : "--url",
        config.runnerURL.isEmpty ? "wss://localhost:\(config.port)/runner" : config.runnerURL)
      var ca = config.ca
      if ca.isEmpty && config.runnerURL.isEmpty {
        ca =
          config.certificate.isEmpty
          ? config.directory(.control).appendingPathComponent("server.crt").path
          : config.certificate
      }
      option("--ca", (ca as NSString).expandingTildeInPath)
    }
    let plist = directory.appendingPathComponent("mac-service.plist")
    let properties: Record = [
      "Label": label, "ProgramArguments": args, "RunAtLoad": true,
      "EnvironmentVariables": [
        "PATH": config.searchPath + ":"
          + URL(fileURLWithPath: node).deletingLastPathComponent().path
      ],
      "StandardOutPath": log.path, "StandardErrorPath": log.path, "Umask": 0o077,
    ]
    try PropertyListSerialization.data(fromPropertyList: properties, format: .xml, options: 0)
      .write(to: plist, options: .atomic)
    _ = try await launchctl(["bootstrap", domain, plist.path])
    if role == .control {
      for _ in 0..<60 {
        if (try? await OperatorClient(directory: directory).request(["op": "runners"])) != nil {
          return
        }
        try await Task.sleep(for: .milliseconds(100))
      }
      throw OperatorError("The control plane did not open its socket. " + recentLog().suffix(600))
    }
  }
}
