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

  init() {
    umask(0o077)
    AGInitSocket()
  }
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
  @State private var pendingLabel = ""
  @State private var confirmDiscardPending = false
  @State private var retrying = false
  @State private var filterOpen = false
  private var detailOp: String? {
    switch area {
    case .agents: "agent-show"
    case .sessions: "session-show"
    case .assignments: "assignment-inspect"
    default: nil
    }
  }
  private var activeDetail: Record {
    if detailOp != nil { return detail }
    guard let selection else { return [:] }
    return rows.first(where: { $0.id == selection })?.record ?? detail
  }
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
        HStack(spacing: 8) {
          Text(
            pendingLabel.isEmpty
              ? "A request is awaiting confirmation."
              : "A saved \(pendingLabel) request is awaiting confirmation.")
          Button("Retry saved request") { retry() }.disabled(retrying)
          Button("Discard…", role: .destructive) { confirmDiscardPending = true }
            .disabled(retrying)
            .accessibilityIdentifier("discard-pending-request")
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
          if let selection, !activeDetail.isEmpty {
            if area == .sessions {
              SessionDetailView(
                client: client, session: selection, detail: activeDetail, pending: pending,
                onActionComplete: { response in
                  result = response
                  refreshPending()
                  refreshID = UUID()
                },
                onError: { message in
                  error = message
                  refreshPending()
                }
              ).id(selection)
            } else {
              ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                  Text(rowTitle(activeDetail)).font(.title2.bold())
                  if area == .schedules {
                    Occurrences(client: client, schedule: selection, refreshID: refreshID).id(
                      selection)
                  }
                  RecordDetails(activeDetail)
                }.frame(maxWidth: .infinity, alignment: .leading).padding()
              }
            }
          } else {
            Text(rows.isEmpty ? "No records" : "Select a record").foregroundStyle(.secondary)
          }
        }.frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
      }
    }.padding().navigationTitle(area.rawValue)
      .alert("Discard saved request?", isPresented: $confirmDiscardPending) {
        Button("Cancel", role: .cancel) {}
        Button("Discard", role: .destructive) {
          do {
            try client.discardPending()
            refreshPending()
            error = ""
          } catch { self.error = error.localizedDescription }
        }
      } message: {
        Text(
          "Discarding removes the locally saved request without retrying it. If the server already accepted it, that action remains active on the control plane."
        )
      }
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
          refreshPending()
          try? await Task.sleep(for: .seconds(3))
        }
      }
      .task(id: [selection ?? "", refreshID.uuidString]) {
        detail = [:]
        guard let selection, let op = detailOp else { return }
        while !Task.isCancelled {
          do {
            let row = try await client.request(["op": op, "id": selection]) as? Record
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
  func refreshPending() {
    let exists = FileManager.default.fileExists(atPath: client.pending.path)
    pending = exists
    pendingLabel = exists ? (client.pendingSummary()?.action ?? "") : ""
  }
  func actionButton(_ item: Action) -> some View {
    let current = activeDetail
    let hasSelection = selection != nil && current["id"] as? String == selection
    let requiresSelection = item.fields.contains("id") && item != .inspectAssignment
    return Button(item.rawValue) {
      actionTarget = hasSelection ? current : [:]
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
        refreshPending()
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
      LazyVStack(alignment: .leading, spacing: 8) {
        ForEach(rows.indices, id: \.self) { i in
          RecordDetails(rows[i])
          Divider()
        }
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

struct SessionDetailView: View {
  let client: OperatorClient
  let session: String
  let detail: Record
  let pending: Bool
  let onActionComplete: (Record) -> Void
  let onError: (String) -> Void

  @State private var composerText = ""
  @State private var busy = false
  @State private var showDetails = false

  private var state: String { detail["state"] as? String ?? "" }
  private var turn: String? { detail["turn"] as? String }
  private var steering: String { detail["steering"] as? String ?? "unavailable" }
  private var isClosed: Bool {
    detail["closing"] as? Bool == true || ["ended", "failed", "ending"].contains(state)
  }
  private var canSteer: Bool {
    !isClosed && turn != nil && ["working", "waiting", "recovering"].contains(state)
      && (steering != "unavailable" || state == "recovering")
  }
  private var canStop: Bool {
    !isClosed && turn != nil && ["working", "waiting"].contains(state)
  }
  private var approvals: [IdentifiedRow] {
    (detail["approvals"] as? [Record] ?? []).compactMap(IdentifiedRow.init)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        HStack(alignment: .firstTextBaseline) {
          Text(rowTitle(detail)).font(.title2.bold())
          if !state.isEmpty {
            Text(state)
              .font(.caption.weight(.medium))
              .padding(.horizontal, 8)
              .padding(.vertical, 2)
              .background(stateColor.opacity(0.16), in: Capsule())
              .foregroundStyle(stateColor)
          }
          Spacer()
          if let cwd = detail["cwd"] as? String {
            Text(cwd).font(.caption).foregroundStyle(.secondary).lineLimit(1)
              .truncationMode(.middle)
          }
        }
        if let issue = (detail["endError"] as? String) ?? (detail["detail"] as? String),
          !issue.isEmpty
        {
          Text(issue).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
        }
        DisclosureGroup("Session details", isExpanded: $showDetails) {
          RecordDetails(detail).padding(.top, 4)
        }.font(.subheadline)
        if !approvals.isEmpty {
          VStack(alignment: .leading, spacing: 6) {
            Text("Pending approvals (\(approvals.count))").font(.headline)
            ForEach(approvals) { item in
              ApprovalCard(item: item, disabled: busy || pending) { allow in
                submit(allow ? .approve : .deny, fields: ["session": session, "request": item.id])
              }
            }
          }
        }
      }.padding([.horizontal, .top])

      Divider().padding(.top, 8)

      HistoryView(client: client, session: session)

      if !isClosed {
        Divider()
        HStack(alignment: .bottom, spacing: 8) {
          TextField(
            canSteer ? "Queue a follow-up or steer the active turn…" : "Send a follow-up…",
            text: $composerText, axis: .vertical
          )
          .lineLimit(1...5)
          .textFieldStyle(.roundedBorder)
          .disabled(busy)
          .accessibilityIdentifier("inline-composer")
          .onSubmit {
            let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !busy, !pending else { return }
            submit(.send, fields: ["session": session, "text": trimmed], clearComposer: true)
          }
          if canSteer, let turn {
            Button("Steer") {
              let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
              guard !trimmed.isEmpty else { return }
              submit(
                .steer, fields: ["session": session, "turn": turn, "text": trimmed],
                clearComposer: true)
            }
            .disabled(
              busy || pending || composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
            .accessibilityIdentifier("inline-steer")
          }
          Button("Send") {
            let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            submit(.send, fields: ["session": session, "text": trimmed], clearComposer: true)
          }
          .buttonStyle(.borderedProminent)
          .disabled(
            busy || pending || composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          )
          .accessibilityIdentifier("inline-send")
          if canStop, let turn {
            Button("Stop", role: .destructive) {
              submit(.stop, fields: ["session": session, "turn": turn])
            }
            .disabled(busy || pending)
            .accessibilityIdentifier("inline-stop")
          }
        }
        .padding(12)
      }
    }
  }

  private var stateColor: Color {
    switch state {
    case "working", "submitting", "starting": .blue
    case "waiting": .orange
    case "ready": .green
    case "failed": .red
    default: .secondary
    }
  }

  private func submit(_ action: Action, fields: [String: String], clearComposer: Bool = false) {
    busy = true
    Task {
      defer { busy = false }
      do {
        guard !FileManager.default.fileExists(atPath: client.pending.path) else {
          throw OperatorError("Retry or discard the saved request first.")
        }
        let envelope = try action.envelope(fields)
        guard let response = try await client.perform(envelope) as? Record else {
          throw OperatorError("Unexpected response.")
        }
        if clearComposer { composerText = "" }
        onActionComplete(response)
      } catch {
        onError(error.localizedDescription)
      }
    }
  }
}

private struct ApprovalCard: View {
  let item: IdentifiedRow
  let disabled: Bool
  let decide: (Bool) -> Void

  private var summary: String {
    guard let req = item.record["request"] as? Record else { return "" }
    if let cmd = req["command"] as? String { return cmd }
    if let input = req["input"] { return formatted(input) }
    return formatted(req)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(item.choiceTitle).font(.subheadline.weight(.semibold))
        Spacer()
        Button("Deny", role: .destructive) { decide(false) }.disabled(disabled)
        Button("Approve") { decide(true) }.buttonStyle(.borderedProminent).disabled(disabled)
      }
      if !summary.isEmpty {
        Text(String(summary.prefix(400)))
          .font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
          .lineLimit(6)
      }
      DisclosureGroup("Request payload") {
        Text(formatted(item.record)).font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
      }.font(.caption)
    }
    .padding(10)
    .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    .overlay {
      RoundedRectangle(cornerRadius: 8).strokeBorder(.orange.opacity(0.35))
    }
  }
}

struct HistoryView: View {
  let client: OperatorClient, session: String
  @State private var after = "0"
  @State private var follow = true
  @State private var showStatusEvents = true
  @State private var timeline = SessionTimeline()
  @State private var error = ""
  @State private var reload = UUID()
  @State private var validStart = true

  private var visibleEntries: [TimelineEntry] {
    showStatusEvents ? timeline.entries : timeline.entries.filter { !$0.isStatusEvent }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 10) {
        Text("Activity").font(.headline)
        Text("\(timeline.entries.count) items · \(timeline.eventCount) events")
          .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Toggle("Status", isOn: $showStatusEvents).toggleStyle(.checkbox)
        Toggle("Follow", isOn: $follow).toggleStyle(.checkbox)
        Text("After").font(.caption).foregroundStyle(.secondary)
        TextField("0", text: $after).frame(width: 60)
        Button("Load") { reload = UUID() }
      }
      .padding(.horizontal)
      .padding(.vertical, 8)
      if !error.isEmpty {
        Text(error).foregroundStyle(.red).padding(.horizontal).padding(.bottom, 6)
      }
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(visibleEntries) { entry in
              TimelineRow(entry: entry).id(entry.id)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding()
        }
        .onChange(of: timeline.cursor) {
          if follow, let last = visibleEntries.last {
            proxy.scrollTo(last.id, anchor: .bottom)
          }
        }
      }
    }
    .task(id: reload) {
      guard let start = Int(after), start >= 0 else {
        validStart = false
        error = "Enter a nonnegative sequence number."
        return
      }
      validStart = true
      timeline.reset(after: start)
      await pollOnce()
    }
    .task(id: [reload.uuidString, String(follow), String(validStart)]) {
      guard follow && validStart else { return }
      while follow && validStart && !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard follow && validStart && !Task.isCancelled else { break }
        await pollOnce()
      }
    }
  }

  @MainActor
  private func pollOnce() async {
    do {
      let batch =
        try await client.request(["op": "history", "session": session, "after": timeline.cursor])
        as? [Record] ?? []
      try Task.checkCancellation()
      if !batch.isEmpty { timeline.ingest(batch) }
      error = ""
    } catch {
      if !Task.isCancelled { self.error = error.localizedDescription }
    }
  }
}

private struct TimelineRow: View {
  let entry: TimelineEntry

  var body: some View {
    if entry.isStatusEvent {
      DisclosureGroup {
        Text(formatted(entry.raw)).font(.system(.caption, design: .monospaced))
          .textSelection(.enabled)
      } label: {
        HStack(spacing: 6) {
          Text(verbatim: "#\(entry.lastSeq)").font(.caption2).foregroundStyle(.tertiary)
          Text(entry.title).font(.caption).foregroundStyle(.secondary)
          if !entry.displayText.isEmpty {
            Text(String(entry.displayText.prefix(200)))
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
          }
        }
      }
    } else if entry.kind == .tool {
      VStack(alignment: .leading, spacing: 4) {
        DisclosureGroup {
          if !entry.displayText.isEmpty {
            Text(entry.displayText)
              .font(.system(.caption, design: .monospaced))
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.vertical, 4)
          }
          DisclosureGroup("Raw event") {
            Text(formatted(entry.raw)).font(.system(.caption2, design: .monospaced))
              .textSelection(.enabled)
          }.font(.caption2)
        } label: {
          HStack(spacing: 6) {
            Image(systemName: "terminal").font(.caption).foregroundStyle(.secondary)
            Text(entry.title).font(.system(.callout, design: .monospaced)).lineLimit(1)
              .truncationMode(.tail)
            if let status = entry.status, !status.isEmpty {
              Text(status).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Text(verbatim: "#\(entry.lastSeq)").font(.caption2).foregroundStyle(.tertiary)
          }
        }
      }
      .padding(8)
      .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    } else {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text(entry.title).font(.caption.weight(.semibold)).foregroundStyle(headerColor)
          if let status = entry.status, !status.isEmpty {
            Text("· " + status).font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          Text(verbatim: "#\(entry.lastSeq)").font(.caption2).foregroundStyle(.tertiary)
        }
        if !entry.displayText.isEmpty {
          renderedText(entry.displayText)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        DisclosureGroup("Raw event") {
          Text(formatted(entry.raw)).font(.system(.caption2, design: .monospaced))
            .textSelection(.enabled)
        }.font(.caption2).foregroundStyle(.secondary)
      }
      .padding(10)
      .background(cardBackground, in: RoundedRectangle(cornerRadius: 8))
    }
  }

  private var headerColor: Color {
    switch entry.kind {
    case .user: .accentColor
    case .result: .green
    default: .secondary
    }
  }

  private var cardBackground: Color {
    switch entry.kind {
    case .user: .accentColor.opacity(0.08)
    case .result: .green.opacity(0.08)
    default: Color(nsColor: .controlBackgroundColor)
    }
  }

  @ViewBuilder
  private func renderedText(_ text: String) -> some View {
    if entry.kind == .assistant || entry.kind == .result,
      let attributed = try? AttributedString(
        markdown: text,
        options: AttributedString.MarkdownParsingOptions(
          interpretedSyntax: .inlineOnlyPreservingWhitespace))
    {
      Text(attributed)
    } else {
      Text(text)
    }
  }
}
