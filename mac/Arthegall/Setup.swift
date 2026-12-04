import SwiftUI
import UniformTypeIdentifiers

struct Setup: View {
  @Binding var config: Configuration
  @State private var draft: Configuration
  @State private var remoteMode: Bool
  @State private var importing = false
  @State private var address: String
  @State private var message = ""
  @State private var busy = false
  @State private var logs: [Role: String] = [:]

  init(config: Binding<Configuration>) {
    _config = config
    _draft = State(initialValue: config.wrappedValue)
    _remoteMode = State(initialValue: config.wrappedValue.remote != nil)
    _address = State(initialValue: config.wrappedValue.remote?.address ?? "")
  }

  var body: some View {
    Form {
      Picker("Control plane location", selection: $remoteMode) {
        Text("This Mac").tag(false)
        Text("Remote server").tag(true)
      }.pickerStyle(.segmented)
      if remoteMode {
        Section("Remote operator") {
          Button("Import connection file…") { importing = true }
          if let remote = draft.remote {
            LabeledContent("Operator device", value: remote.name)
            TextField("Server address", text: $address)
            Button("Connect") {
              run {
                var next = draft
                next.remote?.address = address
                _ = try await next.operatorClient.request(["op": "runners"])
                try next.save()
                config = next
                draft = next
                message = "Connected to " + address
              }
            }
          } else {
            Text("Import the connection file exported in Setup on the control-plane Mac.")
          }
        }
      } else {
        Section("Control plane") {
          TextField("State directory", text: $draft.controlDir).accessibilityIdentifier(
            "controlDir")
          TextField("Listen address", text: $draft.listen)
          TextField("Port", text: $draft.port).accessibilityIdentifier("port")
          TextField("TLS hostname", text: $draft.host)
          TextField("Certificate path (optional)", text: $draft.certificate)
          TextField("Private key path (optional)", text: $draft.key)
          serviceButtons(.control)
        }
        Section("Local runner") {
          TextField("Runner state directory", text: $draft.runnerDir)
          TextField("Runner name", text: $draft.runnerName)
          TextField("Server URL (local by default)", text: $draft.runnerURL)
          TextField("Trusted certificate path (optional)", text: $draft.ca)
          serviceButtons(.runner)
        }
        Section("Runtime") {
          TextField("Node executable (auto-detect by default)", text: $draft.node)
          TextField("Executable search path", text: $draft.searchPath)
          Button("Save settings and connect") {
            run {
              try save()
              message = "Settings saved."
            }
          }
        }
        Section {
          DisclosureGroup("Remote Mac access") {
            RemoteAccess(config: draft)
          }
        }
      }
      if !message.isEmpty { Text(message).textSelection(.enabled) }
    }
    .formStyle(.grouped).disabled(busy)
    .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
      do {
        let file = try result.get()
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let profile = try RemoteConnection.read(from: file)
        draft.remote = profile
        address = profile.address
        message = ""
      } catch { message = error.localizedDescription }
    }
    .task(id: config) {
      guard config.remote == nil else { return }
      while !Task.isCancelled {
        for role in Role.allCases { logs[role] = Service(config: config, role: role).recentLog() }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }
  func save() throws {
    draft.remote = nil
    try draft.save()
    config = draft
  }
  func serviceButtons(_ role: Role) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Button("Start " + role.title.lowercased()) {
          run {
            try save()
            try await Service(config: config, role: role).start()
            message = "\(role.title) started. See the service log for connection status."
          }
        }
        Button("Stop " + role.title.lowercased()) {
          run {
            guard draft == config else {
              throw OperatorError("Save the selected directories first.")
            }
            try await Service(config: config, role: role).stop()
            message = "\(role.title) stopped."
          }
        }
      }
      if let log = logs[role], !log.isEmpty {
        Text(log.split(separator: "\n").suffix(4).joined(separator: "\n")).font(
          .system(.caption, design: .monospaced)
        ).textSelection(.enabled)
        if role == .runner,
          let event = log.components(separatedBy: .newlines).last(where: {
            $0.hasPrefix("Pairing code: ") || $0.hasPrefix("Connected as ")
          }),
          event.hasPrefix("Pairing code: ")
        {
          Button("Pair local runner") {
            run {
              _ = try await OperatorClient(directory: config.directory(.control)).request([
                "op": "pair", "code": String(event.dropFirst("Pairing code: ".count)),
              ])
              message = "Local runner paired."
            }
          }
        }
      }
    }
  }
  func run(_ operation: @escaping () async throws -> Void) {
    busy = true
    Task {
      defer { busy = false }
      do { try await operation() } catch { message = error.localizedDescription }
    }
  }
}

private struct Device: Decodable, Identifiable {
  let id: String
  let name: String
}

private struct RemoteAccess: View {
  let config: Configuration
  @State private var address = ""
  @State private var deviceName = ""
  @State private var devices: [Device] = []
  @State private var message = ""
  @State private var busy = false
  var client: OperatorClient { OperatorClient(directory: config.directory(.control)) }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(
        "Set Listen address to a reachable interface, then restart the control plane. Enter the HTTPS address the other Mac will use. Each connection file grants full operator access."
      )
      TextField("LAN or tailnet URL (https://host:port)", text: $address)
      TextField("Client Mac name", text: $deviceName)
      HStack {
        Button("Export connection file…") { export() }.disabled(
          deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Button("Refresh devices") { Task { await refresh() } }
      }
      ForEach(devices) { device in
        HStack {
          Text(device.name)
          Spacer()
          Button("Revoke") {
            busy = true
            Task {
              defer { busy = false }
              do {
                _ = try await client.request(["op": "operator-device-revoke", "id": device.id])
                await refresh()
              } catch { message = error.localizedDescription }
            }
          }
        }
      }
      if !message.isEmpty { Text(message).textSelection(.enabled) }
    }.disabled(busy)
      .task(id: config.directory(.control)) {
        let host = config.host == "localhost" ? config.listen : config.host
        if !["localhost", "127.0.0.1", "0.0.0.0", "::1", "::"].contains(host) {
          address = "https://" + (host.contains(":") ? "[" + host + "]" : host) + ":" + config.port
        }
        await refresh()
      }
  }

  func refresh() async {
    do {
      let rows = try await client.request(["op": "operator-device-list"])
      devices = try JSONDecoder().decode(
        [Device].self, from: JSONSerialization.data(withJSONObject: rows))
      message = ""
    } catch {
      devices = []
      message = error.localizedDescription
    }
  }

  func export() {
    do { _ = try RemoteConnection.endpoint(address) } catch {
      message = error.localizedDescription
      return
    }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "Arthegall connection.json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    busy = true
    Task {
      defer { busy = false }
      do {
        let profile = try await client.issueConnection(name: deviceName, address: address)
        do {
          try writePrivateJSON(profile, to: url)
        } catch {
          _ = try? await client.request([
            "op": "operator-device-revoke", "id": profile.id.uuidString.lowercased(),
          ])
          throw error
        }
        await refresh()
        message = "Transfer the connection file privately to " + profile.name + "."
      } catch { message = error.localizedDescription }
    }
  }
}
