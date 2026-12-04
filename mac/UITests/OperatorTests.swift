import XCTest

@MainActor final class OperatorTests: XCTestCase {
  func waitFor<T>(_ label: String, _ read: () async throws -> T?) async throws -> T {
    for _ in 0..<100 {
      if let value = try? await read() { return value }
      try await Task.sleep(for: .milliseconds(120))
    }
    throw OperatorError("Timed out waiting for " + label)
  }

  func testOperatorWorkflow() async throws {
    continueAfterFailure = false
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("ag-" + UUID().uuidString.prefix(8))
    let work = root.appendingPathComponent("work")
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    var config = Configuration()
    config.controlDir = root.appendingPathComponent("c").path
    config.runnerDir = root.appendingPathComponent("r").path
    config.port = String(Int.random(in: 20000...50000))
    let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("fixtures")
    guard fm.isExecutableFile(atPath: fixtures.appendingPathComponent("claude").path) else {
      throw OperatorError("Missing synthetic Claude fixture.")
    }
    config.node = try XCTUnwrap(
      config.searchPath.split(separator: ":").map { String($0) + "/node" }.first(
        where: fm.isExecutableFile(atPath:)))
    config.searchPath = fixtures.path + ":" + config.searchPath
    try JSONEncoder().encode(config).write(to: root.appendingPathComponent("settings.json"))
    let client = OperatorClient(directory: config.directory(.control))
    let app = XCUIApplication()
    app.launchEnvironment["ARTHEGALL_APP_DIR"] = root.path
    app.launchEnvironment["ARTHEGALL_CONTROL_DIR"] = config.controlDir
    app.launchEnvironment["ARTHEGALL_RUNNER_DIR"] = config.runnerDir
    let controlService = Service(config: config, role: .control)
    let runnerService = Service(config: config, role: .runner)
    addTeardownBlock {
      try? await runnerService.stop()
      try? await controlService.stop()
      try? FileManager.default.removeItem(at: root)
    }
    func button(_ title: String) throws {
      let b = app.buttons[title]
      guard b.waitForExistence(timeout: 8) else {
        throw OperatorError("Missing button: " + title + "\n" + app.debugDescription)
      }
      b.click()
    }
    func nav(_ area: Area) {
      app.descendants(matching: .any).matching(identifier: "nav-" + area.rawValue).firstMatch
        .click()
    }
    func choose(_ key: String, label: String) throws {
      let picker = app.popUpButtons[key]
      let enabled = NSPredicate(format: "exists == true AND enabled == true")
      let ready = XCTNSPredicateExpectation(predicate: enabled, object: picker)
      XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
      picker.click()
      let option = app.menuItems[label].firstMatch
      XCTAssertTrue(option.waitForExistence(timeout: 3), app.debugDescription)
      option.click()
    }
    func form(
      _ action: Action, _ fields: [String: String], configure: () throws -> Void = {}
    ) throws {
      let identifier = "action-" + action.op + (action == .scheduleSend ? "-send" : "")
      if !app.buttons[identifier].exists && app.menuButtons["More actions"].exists {
        app.menuButtons["More actions"].click()
        app.menuItems[action.rawValue].click()
      } else {
        try button(identifier)
      }
      for (key, value) in fields {
        if ["harness", "runner", "project", "agentId", "session"].contains(key) {
          try choose(key, label: value)
          continue
        }
        let text =
          ["prompt", "additionalDirs", "text"].contains(key)
          ? app.textViews[key] : app.textFields[key]
        text.click()
        text.typeKey("a", modifierFlags: .command)
        text.typeText(value)
      }
      try configure()
      try button("submit")
      XCTAssertTrue(app.buttons["submit"].waitForNonExistence(timeout: 8), app.debugDescription)
    }
    func act(_ action: Action, _ fields: [String: String]) async throws -> Record {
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

    app.launch()
    try button("Start control plane")
    _ = try await waitFor("operator socket") { try await list("runners") }
    try button("Start local runner")
    try button("Pair local runner")
    let runner = try await waitFor("ready runner") {
      try await list("runners").first { $0["connectionState"] as? String == "ready" }
    }
    let runnerID = try id(runner)
    let runnerLabel = try XCTUnwrap(runner["name"] as? String) + " · " + runnerID.prefix(8)
    nav(.projects)
    try form(.addProject, ["runner": runnerLabel, "name": "Operator project", "cwd": work.path])
    let projects = try await list("project-list")
    let project = try id(XCTUnwrap(projects.first))
    let projectLabel = "Operator project · " + project.prefix(8)
    let other = try await act(
      .addProject,
      [
        "runner": runnerID, "name": "Other project", "cwd": root.path,
      ])
    let otherLabel = "Other project · " + (try id(other)).prefix(8)
    nav(.agents)
    try form(.addAgent, ["name": "Reviewer", "prompt": "Review the work."])
    let agents = try await list("agent-list")
    let agent = try id(XCTUnwrap(agents.first))
    nav(.sessions)
    try form(
      .launch,
      [
        "project": projectLabel, "agentId": "Reviewer · " + agent.prefix(8), "harness": "claude",
        "text": "First report",
      ]
    ) {
      let settings = app.disclosureTriangles["session-settings"]
      XCTAssertTrue(settings.waitForExistence(timeout: 5), app.debugDescription)
      settings.click()
      try choose("harness", label: "codex")
      try choose("model", label: "gpt-6.2-sol")
      try choose("effort", label: "Custom…")
      XCTAssertTrue(app.textFields["custom-effort"].exists)
      try choose("harness", label: "claude")
      XCTAssertEqual(app.popUpButtons["model"].value as? String, "Default")
      XCTAssertEqual(app.popUpButtons["effort"].value as? String, "Default")
      XCTAssertFalse(app.textFields["custom-effort"].exists)
      try choose("model", label: "Custom…")
      XCTAssertTrue(app.textFields["custom-model"].exists)
      try choose("model", label: "sonnet")
      try choose("effort", label: "low")
    }
    let sessions = try await list("sessions")
    let session = try id(XCTUnwrap(sessions.first))
    XCTAssertEqual(sessions.first?["project"] as? String, project)
    XCTAssertEqual((sessions.first?["agent"] as? Record)?["id"] as? String, agent)
    XCTAssertEqual(
      sessions.first?["settings"] as? [String: String], ["model": "sonnet", "effort": "low"])
    try button("Filter")
    try choose("filter-project", label: otherLabel)
    XCTAssertTrue(app.staticTexts["No records"].waitForExistence(timeout: 8))
    try choose("filter-project", label: "All projects")
    let sessionRow = app.descendants(matching: .any).matching(identifier: "row-" + session)
      .firstMatch
    XCTAssertTrue(sessionRow.waitForExistence(timeout: 8))
    try form(.send, ["session": "claude · " + session.prefix(8), "text": "Finish the report"])
    _ = try await waitFor("completed follow-up") {
      let rows = try await list("history", ["session": session])
      return rows.filter {
        ($0["value"] as? Record)?["text"] as? String == "Operator test completed"
      }.count >= 2 ? true : nil
    }
    let scheduled = try await act(
      .scheduleSend, ["session": session, "text": "Later report", "in": "1h", "zone": "UTC"])
    app.terminate()
    let online = try await list("runners")
    XCTAssertEqual(online.first?["connectionState"] as? String, "ready")
    app.launch()
    nav(.projects)
    XCTAssertTrue(app.staticTexts["Operator project"].firstMatch.waitForExistence(timeout: 8))
    let schedules = try await list("schedule-list")
    XCTAssertTrue(schedules.contains { $0["id"] as? String == scheduled["id"] as? String })
    let request = try Action.addAgent.envelope(["name": "Retry", "prompt": "Once"])
    _ = try await client.request(request)
    try JSONSerialization.data(withJSONObject: request).write(to: client.pending)
    nav(.agents)
    try button("Retry saved request")
    _ = try await waitFor("confirmed response") {
      fm.fileExists(atPath: client.pending.path) ? nil : true
    }
    let agentsAfterRetry = try await list("agent-list")
    XCTAssertEqual(agentsAfterRetry.filter { $0["name"] as? String == "Retry" }.count, 1)

    // Import the host's file in a fresh client installation with no local services.
    let remoteHome = root.appendingPathComponent("remote")
    try fm.createDirectory(at: remoteHome, withIntermediateDirectories: true)
    let profile = try await client.issueConnection(
      name: "Remote Mac", address: "https://127.0.0.1:" + config.port)
    let profileFile = root.appendingPathComponent("connection.json")
    try writePrivateJSON(profile, to: profileFile)
    app.terminate()
    app.launchEnvironment["ARTHEGALL_APP_DIR"] = remoteHome.path
    app.launchEnvironment["ARTHEGALL_CONTROL_DIR"] = remoteHome.appendingPathComponent("c").path
    app.launchEnvironment["ARTHEGALL_RUNNER_DIR"] = remoteHome.appendingPathComponent("r").path
    app.launch()
    app.descendants(matching: .any).matching(identifier: "Remote server").firstMatch.click()
    try button("Import connection file…")
    app.typeKey("g", modifierFlags: [.command, .shift])
    app.typeText(profileFile.path)
    app.typeKey(.return, modifierFlags: [])
    try button("Open")
    try button("Connect")
    XCTAssertTrue(app.staticTexts["Connected to " + profile.address].waitForExistence(timeout: 8))
    nav(.agents)
    try form(.addAgent, ["name": "Remote reviewer", "prompt": "Review this change."])
    let remoteAgents = try await list("agent-list")
    XCTAssertTrue(remoteAgents.contains { $0["name"] as? String == "Remote reviewer" })
    app.terminate()
    app.launch()
    nav(.projects)
    XCTAssertTrue(app.staticTexts["Operator project"].firstMatch.waitForExistence(timeout: 8))
  }
}
