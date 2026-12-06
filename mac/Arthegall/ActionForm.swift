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
  @State private var customSettings: Set<String> = []
  @State private var approvals: [IdentifiedRow] = []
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
      if action.fields.contains("session") && action != .scheduleSend { values["session"] = id }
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
            }.accessibilityIdentifier("session-settings")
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
          .disabled(needsSelection).accessibilityIdentifier("submit")
      }
    }
    .padding(22).frame(width: 520, height: 560).disabled(busy).interactiveDismissDisabled(busy)
    .onChange(of: fields["project"]) { fields["assignmentId"] = nil }
    .onChange(of: fields["agentId"]) { fields["assignmentId"] = nil }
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
    Binding(
      get: { fields[key] ?? "" },
      set: { value in
        if key == "harness", value != fields[key] {
          fields["model"] = nil
          fields["effort"] = nil
          customSettings.removeAll()
        }
        fields[key] = value
      })
  }

  private static let claudeModels = ["sonnet", "opus", "haiku", "fable"]
  private static let codexModels = ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6-luna"]
  private static let commonEfforts = ["low", "medium", "high", "xhigh", "max"]
  private static let recordSources: [String: Area] = [
    "project": .projects, "runner": .runners, "agentId": .agents,
    "assignmentId": .assignments, "session": .sessions,
  ]

  private func includes(_ row: Record, for key: String) -> Bool {
    switch key {
    case "agentId":
      return row["archived"] as? Bool != true
    case "assignmentId":
      return row["status"] as? String != "completed"
        && row["project"] as? String == fields["project"]
        && ((fields["agentId"] ?? "").isEmpty
          || (row["agent"] as? Record)?["id"] as? String == fields["agentId"])
    case "session":
      return action == .end
        || (row["closing"] as? Bool != true
          && !["ended", "failed"].contains(row["state"] as? String ?? ""))
    default:
      return true
    }
  }

  private var needsSelection: Bool {
    var keys = action.fields.filter {
      Self.recordSources[$0] != nil || ["turn", "request"].contains($0)
    }
    if fields["location"] == "Directory" && keys.contains("project") {
      keys.removeAll { $0 == "project" }
      keys.append("runner")
    }
    return keys.contains { !action.optionalReference($0) && (fields[$0] ?? "").isEmpty }
  }

  private func sessionSettingPicker(_ key: String, options: [String], allowsCustom: Bool)
    -> some View
  {
    let custom = "Custom…"
    let selection = Binding(
      get: { customSettings.contains(key) ? custom : (fields[key] ?? "") },
      set: { value in
        if value == custom {
          customSettings.insert(key)
          fields[key] = nil
        } else {
          customSettings.remove(key)
          fields[key] = value
        }
      })
    return VStack(alignment: .leading) {
      Picker(fieldTitle(key), selection: selection) {
        Text("Default").tag("")
        ForEach(options, id: \.self) { Text($0).tag($0) }
        if allowsCustom { Text(custom).tag(custom) }
      }.pickerStyle(.menu).accessibilityIdentifier(key)
      if customSettings.contains(key) {
        TextField("Custom \(key)", text: binding(key)).accessibilityIdentifier("custom-" + key)
      }
    }
  }

  @ViewBuilder func field(_ key: String) -> some View {
    let isClaude = fields["harness"] == "claude"
    let fixed = [
      "harness": ["codex", "claude"], "approvalPolicy": ["", "untrusted", "on-request", "never"],
      "approvalsReviewer": ["", "user", "auto_review"],
      "permissionMode": [
        "", "manual", "acceptEdits", "plan", "auto", "dontAsk", "bypassPermissions",
      ],
      "permissionPrompts": ["", "host", "none"], "missed": ["", "latest", "backfill"],
    ]
    if let source = Self.recordSources[key] {
      RecordPicker(
        title: fieldTitle(key), source: source, client: client, selection: binding(key),
        placeholder: action.optionalReference(key) ? "None" : "Choose…", identifier: key,
        includes: { includes($0, for: key) },
        enabled: { key != "project" || $0["archived"] as? Bool != true },
        didSelect: { row in
          if key == "session" {
            fields["turn"] = row?["turn"] as? String
            approvals = (row?["approvals"] as? [Record] ?? []).compactMap(IdentifiedRow.init)
            fields["request"] = approvals.count == 1 ? approvals[0].id : nil
          }
        })
    } else if key == "id" && action != .inspectAssignment {
      LabeledContent(
        "Selected record", value: IdentifiedRow(selected)?.choiceTitle ?? rowTitle(selected))
    } else if key == "turn" {
      LabeledContent("Active turn", value: fields["turn"] ?? "No active turn")
    } else if key == "request" {
      Picker(fieldTitle(key), selection: binding(key)) {
        Text(approvals.isEmpty ? "No pending requests" : "Choose…").tag("")
        ForEach(approvals) { item in Text(item.choiceTitle).tag(item.id) }
      }.disabled(approvals.isEmpty).accessibilityIdentifier(key)
    } else if key == "days" {
      WeekdayPicker(value: binding(key))
    } else if key == "zone" {
      let zones = Set(TimeZone.knownTimeZoneIdentifiers + ["UTC", fields[key] ?? "UTC"]).sorted()
      Picker(fieldTitle(key), selection: binding(key)) {
        ForEach(zones, id: \.self) { Text($0).tag($0) }
      }.accessibilityIdentifier(key)
    } else if key == "model" {
      sessionSettingPicker(
        key, options: isClaude ? Self.claudeModels : Self.codexModels, allowsCustom: true)
    } else if key == "effort" {
      sessionSettingPicker(key, options: Self.commonEfforts, allowsCustom: !isClaude)
    } else if let options = fixed[key] {
      Picker(fieldTitle(key), selection: binding(key)) {
        ForEach(options, id: \.self) { Text($0.isEmpty ? "Default" : $0).tag($0) }
      }.accessibilityIdentifier(key)
    } else {
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text(fieldTitle(key)).font(.headline)
          Spacer()
          if key == "prompt" { Button("Import file…") { importing = true } }
        }
        if ["text", "prompt", "additionalDirs"].contains(key) {
          let outline = RoundedRectangle(cornerRadius: 6)
          TextEditor(text: binding(key))
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 2)
            .padding(.vertical, 5)
            .frame(minHeight: 62)
            .background(Color(nsColor: .textBackgroundColor), in: outline)
            .overlay { outline.strokeBorder(.separator).allowsHitTesting(false) }
            .accessibilityLabel(fieldTitle(key))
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
        var values = fields
        for key in ["model", "effort"] where customSettings.contains(key) {
          let value = values[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          guard !value.isEmpty else { throw OperatorError("Enter a custom \(key).") }
          values[key] = value
        }
        let request = try action.envelope(values, commandID: commandID)
        guard
          !FileManager.default.fileExists(atPath: client.pending.path)
            || request["commandId"] == nil
        else {
          throw OperatorError("Close this form and retry or discard the pending request first.")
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

  var choiceTitle: String {
    let title =
      (record["request"] as? Record)?["tool_name"] as? String
      ?? record["kind"] as? String ?? rowTitle(record)
    var parts = [title]
    if title != id { parts.append(String(id.prefix(8))) }
    if record["archived"] as? Bool == true { parts.append("Archived") }
    return parts.joined(separator: " · ")
  }
}

struct RecordPicker: View {
  let title: String
  let source: Area
  let client: OperatorClient
  @Binding var selection: String
  let placeholder: String
  let identifier: String
  var includes: (Record) -> Bool = { _ in true }
  var enabled: (Record) -> Bool = { _ in true }
  var didSelect: (Record?) -> Void = { _ in }

  @State private var rows: [IdentifiedRow]?
  @State private var error = ""
  @State private var reload = UUID()

  var body: some View {
    let options = (rows ?? []).filter { includes($0.record) }
    let available = options.contains { enabled($0.record) }
    VStack(alignment: .leading) {
      Picker(
        title,
        selection: Binding(
          get: { options.contains(where: { $0.id == selection }) ? selection : "" },
          set: { id in
            let row = options.first { $0.id == id }?.record
            guard id.isEmpty || row.map(enabled) == true else { return }
            selection = id
            didSelect(row)
          })
      ) {
        Text(
          rows == nil
            ? (error.isEmpty ? "Loading…" : "Unavailable")
            : available ? placeholder : "No available " + source.rawValue.lowercased()
        ).tag("")
        ForEach(options) { row in
          Text(row.choiceTitle).tag(row.id).disabled(!enabled(row.record))
        }
      }.pickerStyle(.menu).disabled(options.isEmpty).accessibilityIdentifier(identifier)
      if !error.isEmpty {
        Text(error).font(.caption).foregroundStyle(.red)
        Button("Retry") { reload = UUID() }
      }
    }
    .task(id: reload) {
      error = ""
      do {
        guard let response = try await client.request(["op": source.list]) as? [Record] else {
          throw OperatorError("Unexpected list response.")
        }
        try Task.checkCancellation()
        rows = response.compactMap(IdentifiedRow.init)
        if !selection.isEmpty {
          let current = rows?.first {
            $0.id == selection && includes($0.record) && enabled($0.record)
          }
          if current == nil { selection = "" }
          didSelect(current?.record)
        }
      } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
  }
}

private struct WeekdayPicker: View {
  @Binding var value: String
  let days = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]

  var body: some View {
    let selected = value.isEmpty ? days : value.components(separatedBy: ",")
    VStack(alignment: .leading) {
      Text("Days").font(.headline)
      HStack {
        ForEach(days, id: \.self) { day in
          Toggle(
            day.capitalized,
            isOn: Binding(
              get: { selected.contains(day) },
              set: { checked in
                value = days.filter { $0 == day ? checked : selected.contains($0) }
                  .joined(separator: ",")
              })
          ).toggleStyle(.button).disabled(selected == [day])
        }
      }
    }
  }
}
