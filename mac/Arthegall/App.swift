import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationDidFinishLaunching(_ notification: Notification) {
    guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
      let icon = NSImage(contentsOf: url)
    else { return }
    NSApp.applicationIconImage = icon
  }
}

@main
struct ArthegallApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

  init() { umask(0o077) }
  var body: some Scene {
    Window("Arthegall", id: "operator") { OperatorWindow() }.defaultSize(width: 1080, height: 740)
  }
}

struct OperatorWindow: View {
  @State private var config = Configuration()
  @State private var area: Area? = .sessions
  @State private var settingsError = ""
  var body: some View {
    NavigationSplitView {
      List(Area.allCases, selection: $area) { item in
        Label(item.rawValue, systemImage: item.icon).tag(item).accessibilityIdentifier(
          "nav-" + item.rawValue)
      }.navigationTitle("Arthegall").navigationSubtitle(config.remote?.address ?? "")
        .navigationSplitViewColumnWidth(min: 145, ideal: 170)
    } detail: {
      if area == .setup {
        Setup(config: $config).navigationTitle("Setup")
      } else if let area {
        Workspace(
          area: area, client: config.operatorClient,
          openSetup: { self.area = .setup }
        )
        .id(area.rawValue + config.operatorClient.directory.path)
      }
    }
    .frame(minWidth: 760, minHeight: 520)
    .onAppear {
      do { config = try Configuration.load() } catch {
        settingsError = error.localizedDescription
        area = .setup
      }
      if config.remote == nil
        && !FileManager.default.fileExists(
          atPath: config.directory(.control).appendingPathComponent("admin.sock").path)
      {
        area = .setup
      }
    }
    .alert(
      "Could not read app settings",
      isPresented: Binding(get: { !settingsError.isEmpty }, set: { if !$0 { settingsError = "" } })
    ) {
      Button("OK") {}
    } message: {
      Text(settingsError)
    }
  }
}

struct Workspace: View {
  let area: Area, client: OperatorClient, openSetup: () -> Void
  @State private var rows: [IdentifiedRow] = []
  @State private var selection: String?
  @State private var detail: Record = [:]
  @State private var action: Action?
  @State private var actionTarget: Record = [:]
  @State private var error = ""
  @State private var filterProject = ""
  @State private var filterAgent = ""
  @State private var filterSession = ""
  @State private var result: Record?
  @State private var refreshID = UUID()
  @State private var pending = false
  @State private var retrying = false
  @State private var filterOpen = false
  var query: Record {
    var query: Record = ["op": area.list]
    if area == .sessions || area == .assignments {
      if !filterProject.isEmpty { query["project"] = filterProject }
      if !filterAgent.isEmpty {
        query["agentId"] = filterAgent
        if area == .sessions { query["op"] = "agent-sessions" }
      }
    }
    if area == .commands && !filterSession.isEmpty { query["session"] = filterSession }
    return query
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(area.rawValue).font(.largeTitle.bold())
        Spacer()
        if [.sessions, .assignments, .commands].contains(area) {
          Button("Filter") { filterOpen.toggle() }
        }
        Button("Refresh", systemImage: "arrow.clockwise") { refreshID = UUID() }
      }
      if filterOpen {
        HStack {
          if area == .commands {
            RecordPicker(
              title: "Session", source: .sessions, client: client, selection: $filterSession,
              placeholder: "All sessions", identifier: "filter-session")
          } else {
            RecordPicker(
              title: "Project", source: .projects, client: client, selection: $filterProject,
              placeholder: "All projects", identifier: "filter-project")
            RecordPicker(
              title: "Agent", source: .agents, client: client, selection: $filterAgent,
              placeholder: "All agents", identifier: "filter-agent")
          }
        }.id(refreshID)
      }
      ViewThatFits(in: .horizontal) {
        HStack { ForEach(area.actions) { item in actionButton(item) } }
        HStack {
          if let first = area.actions.first { actionButton(first) }
          Menu("More actions") { ForEach(Array(area.actions.dropFirst())) { actionButton($0) } }
        }
      }
      if pending {
        HStack {
          Text("A request is awaiting confirmation.")
          Button("Retry saved request") { retry() }.disabled(retrying)
        }
      }
      if !error.isEmpty {
        HStack {
          Text(error).foregroundStyle(.red).textSelection(.enabled)
          Button("Open Setup", action: openSetup)
        }
      }
      if let result {
        DisclosureGroup("Last response") { RecordDetails(result) }
          .contextMenu { Button("Copy response") { copy(formatted(result)) } }
      }
      Divider()
      HSplitView {
        List(rows, selection: $selection) { item in
          VStack(alignment: .leading, spacing: 3) {
            Text(rowTitle(item.record)).lineLimit(2)
            Text(summary(item.record)).font(.caption).foregroundStyle(.secondary)
          }.tag(item.id).accessibilityIdentifier("row-" + item.id)
        }.listStyle(.sidebar).frame(minWidth: 165, idealWidth: 240)
        Group {
          if let selection, !detail.isEmpty {
            ScrollView {
              VStack(alignment: .leading, spacing: 12) {
                Text(rowTitle(detail)).font(.title2.bold())
                if area == .sessions {
                  HistoryView(client: client, session: selection).id(selection)
                }
                if area == .schedules {
                  Occurrences(client: client, schedule: selection, refreshID: refreshID).id(
                    selection)
                }
                RecordDetails(detail)
              }.frame(maxWidth: .infinity, alignment: .leading).padding()
            }
          } else {
            Text(rows.isEmpty ? "No records" : "Select a record").foregroundStyle(.secondary)
          }
        }.frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
      }
    }.padding().navigationTitle(area.rawValue)
      .task(id: [filterProject, filterAgent, filterSession, refreshID.uuidString]) {
        while !Task.isCancelled {
          do {
            let values = try await client.request(query)
            try Task.checkCancellation()
            guard let list = values as? [Record] else {
              throw OperatorError("Unexpected list response.")
            }
            rows = list.compactMap(IdentifiedRow.init)
            if let selection, !rows.contains(where: { $0.id == selection }) { self.selection = nil }
            error = ""
          } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
          pending = FileManager.default.fileExists(atPath: client.pending.path)
          try? await Task.sleep(for: .seconds(3))
        }
      }
      .task(id: [selection ?? "", refreshID.uuidString]) {
        detail = [:]
        guard let selection else { return }
        while !Task.isCancelled {
          do {
            let op: String? = [
              .agents: "agent-show", .sessions: "session-show", .assignments: "assignment-inspect",
            ][area]
            let row: Record?
            if let op {
              row = try await client.request(["op": op, "id": selection]) as? Record
            } else {
              row = rows.first(where: { $0.id == selection })?.record
            }
            try Task.checkCancellation()
            detail = row ?? [:]
          } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
          try? await Task.sleep(for: .seconds(2))
        }
      }
      .sheet(item: $action, onDismiss: { refreshID = UUID() }) { item in
        ActionForm(action: item, selected: actionTarget, client: client) { response in
          result = response
          if item == .launch {
            selection = response["session"] as? String
          } else if [.addProject, .addAgent, .createAssignment, .scheduleLaunch, .scheduleSend]
            .contains(item)
          {
            selection = response["id"] as? String
          }
        }
      }
  }
  func actionButton(_ item: Action) -> some View {
    let hasSelection = selection != nil && detail["id"] as? String == selection
    let requiresSelection = item.fields.contains("id") && item != .inspectAssignment
    return Button(item.rawValue) {
      actionTarget = hasSelection ? detail : [:]
      action = item
    }
    .disabled(requiresSelection && !hasSelection)
    .accessibilityIdentifier("action-" + item.op + (item == .scheduleSend ? "-send" : ""))
  }
  func summary(_ row: Record) -> String {
    let state =
      ["connectionState", "status", "state"].compactMap { row[$0] as? String }.first
      ?? ((row["archived"] as? Bool == true) ? "Archived" : "")
    return [state, String((row["id"] as? String ?? "").prefix(8))].filter { !$0.isEmpty }.joined(
      separator: " · ")
  }
  func retry() {
    retrying = true
    Task {
      defer {
        retrying = false
        pending = FileManager.default.fileExists(atPath: client.pending.path)
      }
      do {
        result = try await client.retry() as? Record
        refreshID = UUID()
      } catch { self.error = error.localizedDescription }
    }
  }
}

func copy(_ value: String) {
  NSPasteboard.general.clearContents()
  NSPasteboard.general.setString(value, forType: .string)
}

struct RecordDetails: View {
  let record: Record
  init(_ record: Record) { self.record = record }
  var body: some View {
    Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
      ForEach(record.keys.sorted(), id: \.self) { key in
        GridRow {
          Text(fieldTitle(key)).foregroundStyle(.secondary)
          Text(formatted(record[key]!)).textSelection(.enabled).frame(
            maxWidth: .infinity, alignment: .leading)
        }
      }
    }.font(.callout)
  }
}

struct Occurrences: View {
  let client: OperatorClient, schedule: String, refreshID: UUID
  @State private var rows: [Record] = []
  @State private var error = ""
  var body: some View {
    DisclosureGroup("Occurrence history (\(rows.count))") {
      ForEach(rows.indices, id: \.self) { i in
        RecordDetails(rows[i])
        Divider()
      }
      if !error.isEmpty { Text(error) }
    }.task(id: refreshID) {
      while !Task.isCancelled {
        do {
          rows =
            try await client.request(["op": "schedule-history", "id": schedule]) as? [Record] ?? []
          error = ""
        } catch { self.error = error.localizedDescription }
        try? await Task.sleep(for: .seconds(3))
      }
    }
  }
}

struct HistoryView: View {
  let client: OperatorClient, session: String
  @State private var after = "0"
  @State private var follow = true
  @State private var rows: [Record] = []
  @State private var error = ""
  @State private var reload = UUID()
  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        Text("Activity").font(.headline)
        Spacer()
        Toggle("Follow", isOn: $follow).toggleStyle(.checkbox)
      }
      HStack {
        Text("After sequence")
        TextField("Sequence", text: $after).frame(width: 70)
        Button("Load") { reload = UUID() }
      }
      if !error.isEmpty { Text(error).foregroundStyle(.red) }
      ForEach(rows.indices, id: \.self) { i in
        let row = rows[i]
        let value = row["value"] as? Record ?? row
        DisclosureGroup {
          Text(formatted(row)).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        } label: {
          VStack(alignment: .leading) {
            Text(verbatim: "#\(row["seq"] ?? "") · \(value["type"] ?? "Event")").font(.caption)
              .foregroundStyle(.secondary)
            if let text = value["text"] as? String
              ?? (value["content"] as? [Record])?.compactMap({ $0["text"] as? String }).joined(
                separator: "\n")
            {
              Text(String(text.prefix(600))).textSelection(.enabled)
            }
          }
        }
      }
    }.task(id: [reload.uuidString, String(follow)]) {
      guard var cursor = Int(after), cursor >= 0 else {
        error = "Enter a nonnegative sequence number."
        return
      }
      rows = []
      repeat {
        do {
          let batch =
            try await client.request(["op": "history", "session": session, "after": cursor])
            as? [Record] ?? []
          try Task.checkCancellation()
          rows.append(contentsOf: batch)
          cursor = batch.last?["seq"] as? Int ?? cursor
          error = ""
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        if follow { try? await Task.sleep(for: .seconds(1)) }
      } while follow && !Task.isCancelled
    }
  }
}
