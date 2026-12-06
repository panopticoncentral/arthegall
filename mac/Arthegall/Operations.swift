import Foundation

enum Area: String, CaseIterable, Identifiable {
  case sessions = "Sessions"
  case assignments = "Assignments"
  case projects = "Projects"
  case agents = "Agents"
  case
    schedules = "Schedules"
  case runners = "Runners"
  case commands = "Commands"
  case setup = "Setup"
  var id: Self { self }
  var icon: String {
    switch self {
    case .sessions: "bubble.left.and.bubble.right"
    case .assignments: "checklist"
    case .projects: "folder"
    case .agents: "person.2"
    case .schedules: "calendar"
    case .runners: "desktopcomputer"
    case .commands: "list.bullet.rectangle"
    case .setup: "gearshape"
    }
  }
  var list: String {
    switch self {
    case .projects: "project-list"
    case .agents: "agent-list"
    case .assignments: "assignment-list"
    case .schedules: "schedule-list"
    default: rawValue.lowercased()
    }
  }
  var actions: [Action] {
    switch self {
    case .runners: [.pair]
    case .projects: [.addProject, .editProject, .archiveProject]
    case .agents: [.addAgent, .editAgent, .archiveAgent, .restoreAgent]
    case .assignments: [.createAssignment, .inspectAssignment, .complete, .withdraw]
    case .sessions: [.launch, .send, .steer, .approve, .deny, .stop, .end]
    case .schedules: [.scheduleLaunch, .scheduleSend, .editSchedule, .cancelSchedule]
    case .commands: [.cancel]
    case .setup: []
    }
  }
}

enum Action: String, Identifiable {
  case pair = "Pair runner"
  case addProject = "Add project"
  case editProject = "Edit project"
  case archiveProject = "Archive project"
  case addAgent = "Add agent"
  case editAgent = "Edit agent"
  case archiveAgent = "Archive agent"
  case restoreAgent = "Restore agent"
  case createAssignment = "Create assignment"
  case inspectAssignment = "Inspect by ID"
  case complete = "Complete assignment"
  case withdraw = "Withdraw assignment"
  case launch = "Launch session"
  case send = "Send follow-up"
  case steer = "Steer turn"
  case approve = "Approve request"
  case deny = "Deny request"
  case stop = "Stop turn"
  case end = "End session"
  case scheduleLaunch = "Schedule launch"
  case scheduleSend = "Schedule follow-up"
  case editSchedule = "Edit timing"
  case cancelSchedule = "Cancel schedule"
  case cancel = "Cancel command"
  var id: Self { self }
  var op: String {
    switch self {
    case .addProject: "project-add"
    case .editProject: "project-edit"
    case .archiveProject: "project-archive"
    case .addAgent: "agent-add"
    case .editAgent: "agent-edit"
    case .archiveAgent: "agent-archive"
    case .restoreAgent: "agent-restore"
    case .createAssignment: "assignment-create"
    case .inspectAssignment: "assignment-inspect"
    case .complete: "assignment-complete"
    case .withdraw: "assignment-delete"
    case .scheduleLaunch, .scheduleSend: "schedule-create"
    case .editSchedule: "schedule-edit"
    case .cancelSchedule: "schedule-cancel"
    case .pair: "pair"
    case .launch: "launch"
    case .send: "send"
    case .steer: "steer"
    case .approve: "approve"
    case .deny: "deny"
    case .stop: "stop"
    case .end: "end"
    case .cancel: "cancel"
    }
  }
  var launches: Bool { [.launch, .scheduleLaunch, .createAssignment].contains(self) }
  var timed: Bool { [.scheduleSend, .scheduleLaunch, .editSchedule].contains(self) }
  var fields: [String] {
    switch self {
    case .pair: ["code"]
    case .addProject: ["runner", "name", "cwd", "additionalDirs"]
    case .editProject: ["id", "name", "cwd", "additionalDirs"]
    case .addAgent: ["name", "prompt"]
    case .editAgent: ["id", "name", "prompt"]
    case .createAssignment: ["project", "harness", "agentId", "text"]
    case .launch, .scheduleLaunch: ["project", "harness", "agentId", "assignmentId", "text"]
    case .send, .scheduleSend: ["session", "text"]
    case .steer: ["session", "turn", "text"]
    case .approve, .deny: ["session", "request"]
    case .stop: ["session", "turn"]
    case .end: ["session"]
    default: ["id"]
    }
  }
  func optionalReference(_ key: String) -> Bool {
    key == "assignmentId" || (key == "agentId" && self != .createAssignment)
  }

  func envelope(_ values: [String: String], commandID: String = UUID().uuidString.lowercased())
    throws -> Record
  {
    var args: Record = [:]
    var keys = fields
    if launches && values["location"] == "Directory" && self != .createAssignment {
      keys.removeAll { ["project", "assignmentId"].contains($0) }
      keys += ["runner", "cwd"]
    }
    for key in keys {
      let value = values[key] ?? ""
      if key == "additionalDirs" {
        args[key] = value.split(separator: "\n").map(String.init)
        continue
      }
      if value.isEmpty {
        if optionalReference(key)
          || (self == .editAgent && ["name", "prompt"].contains(key))
        {
          continue
        }
        throw OperatorError("Enter \(fieldTitle(key).lowercased()).")
      }
      args[key] = value
    }
    if launches {
      let settings = settingKeys(values["harness"]).reduce(into: [String: String]()) {
        result, key in
        if let value = values[key], !value.isEmpty { result[key] = value }
      }
      if !settings.isEmpty { args["settings"] = settings }
    }
    if timed {
      let timing = values["timing"] ?? "in"
      guard let value = values[timing], !value.isEmpty else {
        throw OperatorError("Enter the schedule time.")
      }
      args[timing] = value
      for key in (timing == "time" ? ["zone", "days", "missed"] : ["zone"]) {
        if let value = values[key], !value.isEmpty { args[key] = value }
      }
    }
    if self == .scheduleSend { args["target"] = "send" }
    if self == .scheduleLaunch { args["target"] = "launch" }
    if self == .pair || self == .inspectAssignment {
      args["op"] = op
      return args
    }
    args["action"] = op
    args["commandId"] = commandID
    var submit = "submit"
    if self == .launch || self == .scheduleLaunch {
      if args["settings"] != nil { submit = "submit-configured-launch" }
      if args["agentId"] != nil { submit = "submit-agent-launch" }
      if args["assignmentId"] != nil { submit = "submit-assignment-launch" }
    }
    args["op"] = submit
    return args
  }
}

func settingKeys(_ harness: String?) -> [String] {
  ["model", "effort"]
    + (harness == "claude"
      ? ["permissionMode", "permissionPrompts"] : ["approvalPolicy", "approvalsReviewer"])
}

func fieldTitle(_ key: String) -> String {
  [
    "id": "Record ID", "code": "Pairing code", "runner": "Runner", "cwd": "Primary directory",
    "additionalDirs": "Additional directories (one per line)",
    "prompt": "Standing instructions", "agentId": "Agent", "assignmentId": "Assignment",
    "text": "Instructions", "turn": "Turn ID", "request": "Approval request",
    "in": "Delay (e.g. 5m)", "at": "Timestamp with offset", "time": "Local time (HH:mm)",
    "days": "Days (daily, weekdays or mon,wed,…)", "zone": "Time zone",
    "missed": "Missed occurrences", "approvalPolicy": "Approval policy",
    "approvalsReviewer": "Approval reviewer", "permissionMode": "Permission mode",
    "permissionPrompts": "Permission prompts",
  ][key] ?? key.capitalized
}

struct TimelineEntry: Identifiable {
  enum Kind: String {
    case user, assistant, tool, result, turn, session, receipt, other
  }

  let id: String
  var firstSeq: Int
  var lastSeq: Int
  var kind: Kind
  var title: String
  var snapshotText: String
  var streamedText: String
  var status: String?
  var time: String?
  var raw: Record

  var displayText: String {
    snapshotText.isEmpty ? streamedText : snapshotText
  }

  var isStatusEvent: Bool {
    kind == .session || kind == .receipt || kind == .turn
  }
}

// Coalesces streaming deltas and updates item snapshots in place by native item ID.
struct SessionTimeline {
  private(set) var entries: [TimelineEntry] = []
  private(set) var cursor: Int = 0
  private(set) var eventCount: Int = 0
  private var itemIndex: [String: Int] = [:]

  mutating func reset(after: Int = 0) {
    entries.removeAll()
    itemIndex.removeAll()
    cursor = after
    eventCount = 0
  }

  mutating func ingest(_ batch: [Record]) {
    for row in batch {
      guard let seq = row["seq"] as? Int else { continue }
      if seq <= cursor { continue }
      cursor = seq
      eventCount += 1
      let type = row["type"] as? String ?? ""
      let time = row["time"] as? String

      if type == "delta", let itemID = row["item"] as? String {
        let chunk = row["text"] as? String ?? ""
        if let idx = itemIndex[itemID] {
          entries[idx].streamedText += chunk
          entries[idx].lastSeq = seq
          if let time { entries[idx].time = time }
          entries[idx].raw = row
        } else {
          let entry = TimelineEntry(
            id: "item:" + itemID, firstSeq: seq, lastSeq: seq, kind: .assistant,
            title: "Streaming", snapshotText: "", streamedText: chunk, status: "streaming",
            time: time, raw: row)
          itemIndex[itemID] = entries.count
          entries.append(entry)
        }
        continue
      }

      if type == "item", let itemID = row["item"] as? String {
        let value = row["value"] as? Record ?? [:]
        let parsed = Self.parseItem(value)
        if let idx = itemIndex[itemID] {
          entries[idx].lastSeq = seq
          entries[idx].kind = parsed.kind
          entries[idx].title = parsed.title
          if !parsed.text.isEmpty {
            entries[idx].snapshotText = parsed.text
            entries[idx].streamedText = ""
          }
          entries[idx].status = parsed.status
          if let time { entries[idx].time = time }
          entries[idx].raw = row
        } else {
          let entry = TimelineEntry(
            id: "item:" + itemID, firstSeq: seq, lastSeq: seq, kind: parsed.kind,
            title: parsed.title, snapshotText: parsed.text, streamedText: "",
            status: parsed.status, time: time, raw: row)
          itemIndex[itemID] = entries.count
          entries.append(entry)
        }
        continue
      }

      if type == "session" {
        let state = row["state"] as? String ?? "update"
        let detail = row["detail"] as? String ?? ""
        entries.append(
          TimelineEntry(
            id: "seq:\(seq)", firstSeq: seq, lastSeq: seq, kind: .session,
            title: "Session · " + state, snapshotText: detail, streamedText: "", status: state,
            time: time, raw: row))
      } else if type == "receipt" {
        let status = row["status"] as? String ?? ""
        let cmdType = row["commandType"] as? String
        let title =
          cmdType == "steer" ? "Steer · " + status : "Command · " + status
        let detail = (row["text"] as? String) ?? (row["detail"] as? String) ?? ""
        entries.append(
          TimelineEntry(
            id: "seq:\(seq)", firstSeq: seq, lastSeq: seq, kind: .receipt,
            title: title, snapshotText: detail, streamedText: "", status: status, time: time,
            raw: row))
      } else {
        entries.append(
          TimelineEntry(
            id: "seq:\(seq)", firstSeq: seq, lastSeq: seq, kind: .other,
            title: type.isEmpty ? "Event" : type.capitalized,
            snapshotText: (row["text"] as? String) ?? "", streamedText: "", status: nil,
            time: time, raw: row))
      }
    }
  }

  private static func extractContentText(_ content: Any?) -> String {
    if let text = content as? String { return text }
    guard let blocks = content as? [Record] else { return "" }
    var parts: [String] = []
    for block in blocks {
      let blockType = block["type"] as? String ?? ""
      if let text = block["text"] as? String, !text.isEmpty {
        parts.append(text)
      } else if blockType == "tool_use", let name = block["name"] as? String {
        let summary = block["input"].map { formatted($0) } ?? ""
        parts.append(summary.isEmpty ? "Tool: \(name)" : "Tool: \(name)\n\(summary)")
      } else if blockType == "tool_result" {
        let body = extractContentText(block["content"])
        if !body.isEmpty { parts.append(body) }
      }
    }
    return parts.joined(separator: "\n")
  }

  private static func parseItem(_ value: Record) -> (
    kind: TimelineEntry.Kind, title: String, text: String, status: String?
  ) {
    let type = value["type"] as? String ?? ""
    switch type {
    case "user", "userMessage":
      let text = (value["text"] as? String) ?? extractContentText(value["content"])
      return (.user, "Operator", text, nil)
    case "assistant", "agentMessage":
      let text = (value["text"] as? String) ?? extractContentText(value["content"])
      let blocks = value["content"] as? [Record] ?? []
      let hasToolUse = blocks.contains { ($0["type"] as? String) == "tool_use" }
      let hasText = blocks.contains {
        ($0["type"] as? String) == "text"
          && !(($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ?? true)
      }
      if hasToolUse && !hasText {
        let names = blocks.compactMap { $0["name"] as? String }.joined(separator: ", ")
        return (.tool, names.isEmpty ? "Tool use" : names, text, nil)
      }
      return (.assistant, "Assistant", text, value["phase"] as? String)
    case "commandExecution":
      let command = value["command"] as? String ?? "Command"
      let output =
        (value["aggregatedOutput"] as? String) ?? (value["output"] as? String)
        ?? (value["text"] as? String) ?? ""
      return (.tool, command, output, value["status"] as? String)
    case "fileChange":
      let title = "File change"
      let text =
        (value["text"] as? String)
        ?? (value["changes"].map { formatted($0) } ?? "")
      return (.tool, title, text, value["status"] as? String)
    case "result":
      let status = value["status"] as? String
      let text = (value["text"] as? String) ?? ""
      return (.result, "Result", text, status)
    case "turn":
      let status = value["status"] as? String ?? ""
      let err = (value["error"] as? Record)?["message"] as? String ?? ""
      return (.turn, "Turn · " + status, err, status)
    default:
      let text = (value["text"] as? String) ?? extractContentText(value["content"])
      return (
        type.isEmpty ? .other : .tool,
        type.isEmpty ? "Item" : type,
        text,
        value["status"] as? String
      )
    }
  }
}
