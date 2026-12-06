import AppKit
import XCTest

@MainActor final class OperatorIntegrationTests: XCTestCase {
  func waitFor<T>(_ label: String, _ read: () async throws -> T?) async throws -> T {
    for _ in 0..<100 {
      if let value = try? await read() { return value }
      try await Task.sleep(for: .milliseconds(120))
    }
    throw OperatorError("Timed out waiting for " + label)
  }

  func testEveryOperatorActionThroughPackagedServices() async throws {
    do { try await exerciseServices() } catch { XCTFail(error.localizedDescription) }
  }

  func testOperatorHTTPReplyFraming() throws {
    let body = Data(repeating: 97, count: 150_000)
    let header = "HTTP/1.1 200 OK\r\nContent-Length: 150000\r\n\r\n"
    let (status, received) = try RemoteConnection.parseReply(Data(header.utf8) + body)
    XCTAssertEqual(status, 200)
    XCTAssertEqual(received, body)
    XCTAssertThrowsError(try RemoteConnection.parseReply(Data(header.utf8) + body.dropLast()))
    let unauthorized = Data("HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n".utf8)
    XCTAssertEqual(try RemoteConnection.parseReply(unauthorized).0, 401)
    let chunked = Data(
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
        .utf8)
    let (chunkedStatus, chunkedBody) = try RemoteConnection.parseReply(chunked)
    XCTAssertEqual(chunkedStatus, 200)
    XCTAssertEqual(String(decoding: chunkedBody, as: UTF8.self), "hello world")
    let truncatedChunk = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel".utf8)
    XCTAssertThrowsError(try RemoteConnection.parseReply(truncatedChunk))
  }

  func testSessionTimelineCoalescesDeltasAndUpdatesItemsInPlace() {
    var timeline = SessionTimeline()
    timeline.ingest([
      [
        "seq": 1, "type": "item", "item": "cmd-1",
        "value": ["type": "commandExecution", "command": "npm test", "status": "inProgress"],
      ],
      ["seq": 2, "type": "delta", "item": "cmd-1", "text": "PASS "],
      ["seq": 3, "type": "delta", "item": "cmd-1", "text": "all 57"],
      ["seq": 4, "type": "delta", "item": "msg-1", "text": "Done "],
      ["seq": 5, "type": "delta", "item": "msg-1", "text": "now."],
    ])
    XCTAssertEqual(timeline.cursor, 5)
    XCTAssertEqual(timeline.eventCount, 5)
    XCTAssertEqual(timeline.entries.count, 2)
    XCTAssertEqual(timeline.entries[0].id, "item:cmd-1")
    XCTAssertEqual(timeline.entries[0].displayText, "PASS all 57")
    XCTAssertEqual(timeline.entries[1].id, "item:msg-1")
    XCTAssertEqual(timeline.entries[1].displayText, "Done now.")

    // Item completion updates existing entries in place; duplicate seq is ignored.
    timeline.ingest([
      ["seq": 5, "type": "delta", "item": "msg-1", "text": "duplicate"],
      [
        "seq": 6, "type": "item", "item": "cmd-1",
        "value": [
          "type": "commandExecution", "command": "npm test", "status": "completed",
          "aggregatedOutput": "PASS all 57\n",
        ],
      ],
      [
        "seq": 7, "type": "item", "item": "msg-1",
        "value": ["type": "agentMessage", "text": "Done now.", "phase": "final_answer"],
      ],
    ])
    XCTAssertEqual(timeline.cursor, 7)
    XCTAssertEqual(timeline.entries.count, 2)
    XCTAssertEqual(timeline.entries[0].status, "completed")
    XCTAssertEqual(timeline.entries[0].displayText, "PASS all 57\n")
    XCTAssertEqual(timeline.entries[1].kind, .assistant)
    XCTAssertEqual(timeline.entries[1].displayText, "Done now.")
  }

  func testDiscardPendingRequest() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "ag-pending-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = OperatorClient(directory: dir)
    let envelope = try Action.addAgent.envelope(["name": "Bot", "prompt": "Help"])
    try JSONSerialization.data(withJSONObject: envelope).write(to: client.pending)
    XCTAssertEqual(client.pendingSummary()?.action, "agent-add")
    try client.discardPending()
    XCTAssertFalse(FileManager.default.fileExists(atPath: client.pending.path))
    XCTAssertNil(client.pendingSummary())
  }

  func testRemoteOperatorWorkflow() async throws {
    do { try await exerciseServices(remote: true) } catch { XCTFail(error.localizedDescription) }
  }

  func exerciseServices(remote: Bool = false) async throws {
    continueAfterFailure = false
    let fm = FileManager.default
    let root = URL(fileURLWithPath: "/private/tmp/ag-api-" + UUID().uuidString)
    let work = root.appendingPathComponent("work")
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    var config = Configuration()
    config.controlDir = root.appendingPathComponent("control").path
    config.runnerDir = root.appendingPathComponent("runner").path
    config.port = String(Int.random(in: 20000...50000))
    let host =
      remote
      ? ProcessInfo.processInfo.environment["ARTHEGALL_TEST_OPERATOR_HOST"] ?? "127.0.0.1"
      : "127.0.0.1"
    if host != "127.0.0.1" {
      config.listen = host
      config.host = host
      config.runnerURL = "wss://" + host + ":" + config.port + "/runner"
      config.ca = config.directory(.control).appendingPathComponent("server.crt").path
    }
    let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("../UITests/fixtures")
    guard fm.isExecutableFile(atPath: fixtures.appendingPathComponent("claude").path) else {
      throw OperatorError("Missing synthetic Claude fixture.")
    }
    config.node = try XCTUnwrap(
      config.searchPath.split(separator: ":").map { String($0) + "/node" }.first(
        where: fm.isExecutableFile(atPath:)))
    config.searchPath = fixtures.path + ":" + config.searchPath
    try JSONEncoder().encode(config).write(to: root.appendingPathComponent("settings.json"))
    let localClient = OperatorClient(directory: config.directory(.control))
    var client = localClient
    let products = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
    let resources = try XCTUnwrap(
      Bundle(url: products.appendingPathComponent("Arthegall.app"))?.resourceURL)
    let controlService = Service(config: config, role: .control, resources: resources)
    let runnerService = Service(config: config, role: .runner, resources: resources)
    addTeardownBlock {
      for service in [controlService, runnerService] {
        let attachment = XCTAttachment(string: service.recentLog())
        attachment.name = service.role.title
        self.add(attachment)
      }
      try? await runnerService.stop()
      try? await controlService.stop()
      try? FileManager.default.removeItem(at: root)
    }
    func act(_ action: Action, _ fields: [String: String]) async throws -> Record {
      print("Testing", action.rawValue)
      let value = try await client.perform(action.envelope(fields))
      return try XCTUnwrap(value as? Record)
    }
    func list(_ op: String, _ filters: Record = [:]) async throws -> [Record] {
      let value = try await client.request(filters.merging(["op": op]) { $1 })
      return try XCTUnwrap(value as? [Record])
    }
    func id(_ row: Record, _ key: String = "id") throws -> String {
      try XCTUnwrap(row[key] as? String)
    }

    try await controlService.start()
    if remote {
      let issued = try await localClient.issueConnection(
        name: "Client Mac", address: "https://" + host + ":" + config.port)
      let file = root.appendingPathComponent("connection.json")
      XCTAssertTrue(
        fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o644]))
      try writePrivateJSON(issued, to: file)
      XCTAssertEqual(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
      let profile = try RemoteConnection.read(from: file)
      XCTAssertEqual(profile, issued)
      let clientState = root.appendingPathComponent("client")
      client = OperatorClient(directory: clientState, remote: profile)
      var saved = config
      saved.remote = profile
      try JSONEncoder().encode(saved).write(to: root.appendingPathComponent("settings.json"))
      var fields = try XCTUnwrap(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? Record)
      fields["fingerprint"] = String(repeating: "0", count: 64)
      let wrongPin = try JSONDecoder().decode(
        RemoteConnection.self, from: JSONSerialization.data(withJSONObject: fields))
      let untrusted = OperatorClient(directory: clientState, remote: wrongPin)
      do {
        _ = try await untrusted.request(["op": "runners"])
        XCTFail("Unrecognized server certificate accepted")
      } catch { XCTAssertEqual((error as? URLError)?.code, .serverCertificateUntrusted) }
      do {
        _ = try await client.issueConnection(name: "Other", address: profile.address)
        XCTFail("Remote client enrolled a device")
      } catch {
        XCTAssertTrue(error.localizedDescription.contains("403"), error.localizedDescription)
      }
      _ = try await client.request(["op": "runners"])
    }
    _ = try await waitFor("operator socket") { try await list("runners") }
    try await runnerService.start()
    let code = try await waitFor("pairing offer") {
      runnerService.recentLog().components(separatedBy: .newlines).first {
        $0.hasPrefix("Pairing code: ")
      }?.components(separatedBy: " ").last
    }
    _ = try await act(.pair, ["code": code])
    let runner = try await waitFor("ready runner") {
      try await list("runners").first { $0["connectionState"] as? String == "ready" }
    }
    let runnerID = try id(runner)
    _ = try await act(
      .addProject, ["runner": runnerID, "name": "Operator project", "cwd": work.path])
    let projects = try await list("project-list")
    let project = try id(XCTUnwrap(projects.first))
    _ = try await act(.addAgent, ["name": "Reviewer", "prompt": "Review the work."])
    let agents = try await list("agent-list")
    let agent = try id(XCTUnwrap(agents.first))
    _ = try await act(.editAgent, ["id": agent, "prompt": "Preserve\nspacing.\n"])
    _ = try await act(.archiveAgent, ["id": agent])
    _ = try await act(.restoreAgent, ["id": agent])
    let shown = try await client.request(["op": "agent-show", "id": agent]) as? Record
    XCTAssertEqual(shown?["prompt"] as? String, "Preserve\nspacing.\n")
    _ = try await act(
      .editProject,
      ["id": project, "cwd": work.path, "additionalDirs": root.path, "name": "Renamed project"])

    let launch = [
      "project": project, "agentId": agent, "harness": "claude", "text": "Request approval",
      "effort": "low", "model": "sonnet", "permissionMode": "manual", "permissionPrompts": "host",
    ]
    let assigned = try await act(.createAssignment, launch)
    let assignment = try id(assigned)
    let session = try id(assigned, "session")
    func sessionInfo() async throws -> Record {
      try await client.request(["op": "session-show", "id": session]) as? Record ?? [:]
    }
    let waiting = try await waitFor("both approvals") {
      let row = try await sessionInfo()
      return (row["approvals"] as? [Record])?.count == 2 ? row : nil
    }
    let turn = try id(waiting, "turn")
    let settings = try XCTUnwrap(waiting["settings"] as? [String: String])
    XCTAssertEqual(settings["permissionMode"], "manual")
    let filtered = try await list("agent-sessions", ["project": project, "agentId": agent])
    XCTAssertEqual(filtered.count, 1)
    let steering = try await act(
      .steer, ["session": session, "turn": turn, "text": "Include the result."])
    _ = try await act(.approve, ["session": session, "request": "inspect"])
    _ = try await act(.deny, ["session": session, "request": "change"])
    _ = try await waitFor("approval decisions") {
      (try await sessionInfo()["approvals"] as? [Record])?.isEmpty == true ? true : nil
    }
    _ = try await waitFor("confirmed steering delivery") {
      try await list("commands", ["session": session]).first {
        $0["id"] as? String == steering["id"] as? String && $0["status"] as? String == "delivered"
      }
    }
    _ = try await act(.stop, ["session": session, "turn": turn])
    _ = try await waitFor("interrupted turn") {
      try await sessionInfo()["state"] as? String == "ready" ? true : nil
    }
    _ = try await act(.send, ["session": session, "text": "Finish the report"])
    let history = try await waitFor("completed follow-up") {
      let rows = try await list("history", ["session": session, "after": 0])
      return rows.contains {
        ($0["value"] as? Record)?["text"] as? String == "Operator test completed"
      } ? rows : nil
    }
    let linked = try await act(
      .launch,
      ["project": project, "assignmentId": assignment, "harness": "claude", "text": "Continue"])
    let linkedID = try id(linked, "session")
    let report = try await act(.inspectAssignment, ["id": assignment])
    XCTAssertEqual((report["sessions"] as? [Record])?.count, 2)
    let filteredAssignments = try await list(
      "assignment-list", ["project": project, "agentId": agent])
    XCTAssertEqual(filteredAssignments.count, 1)
    let schedule = try await act(
      .scheduleLaunch,
      [
        "harness": "claude", "project": project, "assignmentId": assignment, "text": "Run later",
        "timing": "time", "time": "08:30", "days": "mon,wed", "zone": "UTC", "missed": "backfill",
      ])
    let scheduleID = try id(schedule)
    XCTAssertEqual((schedule["upcoming"] as? [String])?.count, 3)
    _ = try await act(
      .editSchedule, ["id": scheduleID, "timing": "at", "at": "2099-01-01T08:30:00Z"])
    let scheduled = try await act(
      .scheduleSend, ["session": session, "text": "Report again", "in": "1s", "zone": "UTC"])
    let scheduledID = try id(scheduled)
    _ = try await waitFor("scheduled follow-up") {
      try await list("schedule-history", ["id": scheduledID]).first {
        $0["status"] as? String == "finished"
      }
    }

    // Launch a separate instance against this installation and quit only that instance.
    // This also runs on Macs where the window automation suite needs user authentication.
    let openConfig = NSWorkspace.OpenConfiguration()
    openConfig.createsNewApplicationInstance = true
    openConfig.activates = false
    openConfig.addsToRecentItems = false
    openConfig.environment = [
      "ARTHEGALL_APP_DIR": root.path,
      "ARTHEGALL_CONTROL_DIR": config.controlDir,
      "ARTHEGALL_RUNNER_DIR": config.runnerDir,
    ]
    for _ in 0..<2 {
      let instance = try await NSWorkspace.shared.openApplication(
        at: products.appendingPathComponent("Arthegall.app"), configuration: openConfig)
      defer { if !instance.isTerminated { instance.terminate() } }
      _ = try await waitFor("application launch") { instance.isFinishedLaunching ? true : nil }
      XCTAssertTrue(instance.terminate())
      _ = try await waitFor("application quit") { instance.isTerminated ? true : nil }
    }
    let stillServing = try await list("runners")
    XCTAssertEqual(stillServing.first?["connectionState"] as? String, "ready")
    let preserved = try await list("history", ["session": session])
    XCTAssertGreaterThanOrEqual(preserved.count, history.count)
    let schedules = try await list("schedule-list")
    XCTAssertTrue(schedules.contains { $0["id"] as? String == scheduleID })
    _ = try await act(.cancelSchedule, ["id": scheduleID])
    _ = try await act(.end, ["session": linkedID])
    _ = try await act(.complete, ["id": assignment])
    let another = try await act(.createAssignment, launch)
    let withdrawn = try id(another)
    _ = try await act(.withdraw, ["id": withdrawn])
    let archived = try await act(.inspectAssignment, ["id": withdrawn])
    XCTAssertEqual(archived["state"] as? String, "withdrawn")

    // Simulate a lost reply after server commit, then retry from a reopened client.
    let request = try Action.addAgent.envelope(["name": "Retry", "prompt": "Once"])
    let original = try await client.request(request) as? Record
    try JSONSerialization.data(withJSONObject: request).write(to: client.pending)
    _ = try await client.retry()
    _ = try await waitFor("receipt recovery") {
      fm.fileExists(atPath: client.pending.path) ? nil : true
    }
    let recovered = try await list("agent-list").filter { $0["name"] as? String == "Retry" }
    XCTAssertEqual(recovered.count, 1)
    XCTAssertEqual(recovered.first?["id"] as? String, original?["id"] as? String)

    try await runnerService.stop()
    _ = try await waitFor("offline runner") {
      try await list("runners").first { $0["connectionState"] as? String == "offline" }
    }
    let offline = try await act(
      .launch,
      [
        "location": "Directory", "runner": runnerID, "cwd": work.path, "harness": "codex",
        "approvalPolicy": "on-request", "approvalsReviewer": "user", "model": "example",
        "text": "Offline test",
      ])
    let queued = try id(offline)
    _ = try await act(.cancel, ["id": queued])
    let commands = try await list("commands", ["session": try id(offline, "session")])
    XCTAssertEqual(commands.first?["status"] as? String, "canceled")
    _ = try await act(.archiveProject, ["id": project])
    try await controlService.stop()
    _ = try await waitFor("stopped control plane") {
      (try? await list("runners")) == nil ? true : nil
    }
    try await controlService.start()
    _ = try await waitFor("restored database") {
      try await list("project-list").first { $0["archived"] as? Bool == true }
    }
    try await runnerService.start()
    _ = try await waitFor("restored runner identity") {
      try await list("runners").first {
        $0["id"] as? String == runnerID && $0["connectionState"] as? String == "ready"
      }
    }
    if let profile = client.remote {
      _ = try await localClient.request([
        "op": "operator-device-revoke", "id": profile.id.uuidString.lowercased(),
      ])
      do {
        _ = try await client.perform(
          Action.addAgent.envelope(["name": "Revoked", "prompt": "Rejected"]))
        XCTFail("Revoked operator accepted")
      } catch {
        XCTAssertTrue(error.localizedDescription.contains("denied"), error.localizedDescription)
        XCTAssertTrue(fm.fileExists(atPath: client.pending.path))
      }
      let devices = try await localClient.request(["op": "operator-device-list"]) as? [Record]
      XCTAssertEqual(devices?.count, 0)
    }
  }
}
