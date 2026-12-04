import SwiftUI
import UniformTypeIdentifiers

func rowTitle(_ row: Record) -> String {
  let title = ["name", "description", "text", "harness", "type"].compactMap { row[$0] as? String }
    .first
  return title.map { String($0.prefix(100)) } ?? (row["id"] as? String ?? "Record")
}

struct ActionForm: View {
  let action: Action
  let client: OperatorClient
  let done: (Record) -> Void
  let selected: Record
  @Environment(\.dismiss) var dismiss
  @State private var fields: [String: String]
  @State private var choices: [String: [Record]] = [:]
  @State private var message = ""
  @State private var busy = false
  @State private var importing = false
  @State private var commandID = UUID().uuidString.lowercased()

  init(action: Action, selected: Record, client: OperatorClient, done: @escaping (Record) -> Void) {
    self.action = action
    self.selected = selected
    self.client = client
    self.done = done
    var values = [
      "harness": "codex", "location": "Project", "timing": "in",
      "zone": TimeZone.current.identifier,
    ]
    if let id = selected["id"] as? String {
      if action.fields.contains("id") { values["id"] = id }
      if action.fields.contains("session") { values["session"] = id }
    }
    if action == .editProject || action == .editAgent {
      for key in ["name", "prompt", "cwd"] { values[key] = selected[key] as? String }
      values["additionalDirs"] = (selected["additionalDirs"] as? [String])?.joined(separator: "\n")
    }
    if action == .editSchedule, let rule = selected["rule"] as? Record {
      values["timing"] = rule["kind"] as? String == "once" ? "at" : "time"
      for key in ["at", "time", "zone", "missed"] { values[key] = rule[key] as? String }
      values["days"] = (rule["days"] as? [String])?.joined(separator: ",")
    }
    values["turn"] = selected["turn"] as? String
    values["request"] = (selected["approvals"] as? [Record])?.first?["id"] as? String
    _fields = State(initialValue: values)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(action.rawValue).font(.title2.bold())
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          if action == .launch || action == .scheduleLaunch {
            Picker("Launch in", selection: binding("location")) {
              Text("Project").tag("Project")
              Text("Runner directory").tag("Directory")
            }.pickerStyle(.segmented)
          }
          ForEach(action.fields, id: \.self) { key in
            if key == "project" && fields["location"] == "Directory" {
              field("runner")
              field("cwd")
            } else if key != "assignmentId" || fields["location"] != "Directory" {
              field(key)
            }
          }
          if action.launches {
            DisclosureGroup("Session settings") {
              VStack(alignment: .leading) {
                ForEach(settingKeys(fields["harness"]), id: \.self) { field($0) }
              }
            }
          }
          if action.timed {
            Picker("Timing", selection: binding("timing")) {
              Text("After a delay").tag("in")
              Text("At a date and time").tag("at")
              Text("Recurring").tag("time")
            }.pickerStyle(.segmented)
            field(fields["timing"] ?? "in")
            field("zone")
            if fields["timing"] == "time" {
              field("days")
              field("missed")
            }
          }
          if ![.pair, .inspectAssignment].contains(action) {
            DisclosureGroup("Request ID") {
              TextField("UUID for an intentional retry", text: $commandID)
            }
          }
        }.padding(2)
      }
      if !message.isEmpty { Text(message).foregroundStyle(.red).textSelection(.enabled) }
      HStack {
        Spacer()
        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(action.rawValue) { submit() }.keyboardShortcut(.defaultAction)
          .accessibilityIdentifier("submit")
      }
    }
    .padding(22).frame(width: 520, height: 560).disabled(busy).interactiveDismissDisabled(busy)
    .task {
      for (key, op) in [
        ("runner", "runners"), ("project", "project-list"), ("agentId", "agent-list"),
        ("assignmentId", "assignment-list"), ("session", "sessions"),
      ] {
        if !action.fields.contains(key) && !(key == "runner" && action.launches) { continue }
        if let rows = try? await client.request(["op": op]) as? [Record] { choices[key] = rows }
      }
    }
    .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
      do {
        let url = try result.get()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        fields["prompt"] = try String(contentsOf: url, encoding: .utf8)
      } catch { message = error.localizedDescription }
    }
  }

  func binding(_ key: String) -> Binding<String> {
    Binding(get: { fields[key] ?? "" }, set: { fields[key] = $0 })
  }

  @ViewBuilder func field(_ key: String) -> some View {
    let fixed = [
      "harness": ["codex", "claude"], "approvalPolicy": ["", "untrusted", "on-request", "never"],
      "approvalsReviewer": ["", "user", "auto_review"],
      "permissionMode": [
        "", "manual", "acceptEdits", "plan", "auto", "dontAsk", "bypassPermissions",
      ],
      "permissionPrompts": ["", "host", "none"], "missed": ["", "latest", "backfill"],
    ]
    if let options = fixed[key] {
      Picker(fieldTitle(key), selection: binding(key)) {
        ForEach(options, id: \.self) { Text($0.isEmpty ? "Default" : $0).tag($0) }
      }.accessibilityIdentifier(key)
    } else {
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text(fieldTitle(key)).font(.headline)
          if key == "assignmentId" || (key == "agentId" && action != .createAssignment) {
            Text("Optional").font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          if key == "prompt" { Button("Import file…") { importing = true } }
          let records = key == "request" ? selected["approvals"] as? [Record] : choices[key]
          if let records, !records.isEmpty {
            Menu("Choose…") {
              ForEach(records.compactMap(IdentifiedRow.init), id: \.id) { item in
                Button(rowTitle(item.record) + " · " + item.id.prefix(8)) { fields[key] = item.id }
              }
            }.fixedSize()
          }
        }
        if ["text", "prompt", "additionalDirs"].contains(key) {
          TextEditor(text: binding(key)).frame(minHeight: 62).border(.separator)
            .accessibilityIdentifier(key)
        } else {
          TextField(fieldTitle(key), text: binding(key)).labelsHidden().accessibilityIdentifier(key)
        }
      }
    }
  }
  func submit() {
    busy = true
    Task {
      defer { busy = false }
      do {
        let request = try action.envelope(fields, commandID: commandID)
        guard
          !FileManager.default.fileExists(atPath: client.pending.path)
            || request["commandId"] == nil
        else {
          throw OperatorError("Close this form and retry the pending request first.")
        }
        guard let result = try await client.perform(request) as? Record else {
          throw OperatorError("Unexpected response.")
        }
        done(result)
        dismiss()
      } catch { message = error.localizedDescription }
    }
  }
}

struct IdentifiedRow: Identifiable {
  let id: String
  let record: Record
  init?(_ record: Record) {
    guard let id = record["id"] as? String else { return nil }
    self.id = id
    self.record = record
  }
}
