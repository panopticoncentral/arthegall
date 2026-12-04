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
