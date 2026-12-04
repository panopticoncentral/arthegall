import test from "node:test";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Control } from "../packages/control-plane/control.js";
import { ControlStore } from "../packages/control-plane/store.js";

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), "arthegall-assignment-"));
  let store = new ControlStore(dir);
  let control = new Control(store);
  store.runners.put("r", {
    id: "r",
    harnesses: [{ name: "codex", agentInstructions: true }],
  });
  const project = control.action("project-add", {
    runner: "r",
    name: "Example",
    cwd: dir,
  });
  const agent = control.action("agent-add", {
    name: "Reviewer",
    prompt: "Review tickets.",
  });
  const create = {
    project: project.id,
    harness: "codex",
    agentId: agent.id,
    text: "  Investigate the ticket.\nReport back.\n",
    commandId: randomUUID(),
  };
  t.after(() => {
    store.db.close();
    rmSync(dir, { recursive: true, force: true });
  });
  return {
    create,
    get control() {
      return control;
    },
    restart() {
      store.db.close();
      store = new ControlStore(dir);
      control = new Control(store);
    },
    event(session, event) {
      store.transaction(() =>
        control.ingest("r", {
          seq: store.sequence("r") + 1,
          event: { session, ...event },
        }),
      );
    },
  };
}

test("assignment creation is atomic and retries recover the original launch after restart", (t) => {
  const f = fixture(t);
  for (const bad of [
    { agentId: undefined },
    { agentId: randomUUID() },
    { project: randomUUID() },
    { text: " \n " },
    { harness: "unknown" },
  ]) {
    assert.throws(() =>
      f.control.action("assignment-create", { ...f.create, ...bad }),
    );
  }
  assert.equal(f.control.store.commands.list().length, 0);
  assert.equal(f.control.store.sessions.list().length, 0);
  assert.deepEqual(f.control.assignments.list({}), []);

  const assignment = f.control.action("assignment-create", f.create);
  f.control.action("agent-edit", { id: f.create.agentId, name: "Renamed" });
  f.control.action("agent-archive", { id: f.create.agentId });
  f.control.action("project-archive", { id: f.create.project });
  f.restart();
  assert.deepEqual(f.control.action("assignment-create", f.create), assignment);
  assert.throws(
    () =>
      f.control.action("assignment-create", { ...f.create, text: "Changed" }),
    /different input/,
  );
  assert.equal(
    f.control.assignments.inspect(assignment.id).instructions,
    f.create.text,
  );
  assert.equal(
    f.control.command(assignment.command).session,
    assignment.session,
  );
  assert.equal(f.control.session(assignment.session).agent.name, "Reviewer");
  assert.deepEqual(
    f.control.store.sessions.list().map((s) => s.id),
    [assignment.session],
  );
  assert.deepEqual(
    f.control.store.commands.list().map((c) => c.id),
    [assignment.command],
  );
});

test("withdrawing before dispatch cancels the assignment's work and preserves another session of the same agent", (t) => {
  const f = fixture(t);
  const ctl = f.control;
  const assignment = ctl.action("assignment-create", f.create);
  const independent = ctl.action("launch", {
    ...f.create,
    commandId: randomUUID(),
  });
  const later = ctl.action("send", {
    session: assignment.session,
    text: "Queued follow-up",
  });
  const wake = (session) =>
    ctl.action("schedule-create", {
      target: "send",
      session,
      text: "Scheduled follow-up",
      in: "1h",
    });
  const assignedWake = wake(assignment.session);
  const independentWake = wake(independent.session);
  const result = ctl.action("assignment-delete", {
    id: assignment.id,
    commandId: randomUUID(),
  });
  assert.deepEqual(result, { id: assignment.id, status: "withdrawn" });
  assert.equal(ctl.command(assignment.command).status, "canceled");
  assert.equal(ctl.command(later.id).status, "canceled");
  assert.equal(ctl.scheduler.get(assignedWake.id).status, "canceled");
  assert.equal(ctl.scheduler.get(independentWake.id).status, "active");
  assert.equal(ctl.command(independent.id).status, "queued");
  assert.deepEqual(ctl.assignments.list({}), []);
  assert.equal(ctl.assignments.inspect(assignment.id).status, "withdrawn");
  assert.throws(() =>
    ctl.action("send", { session: assignment.session, text: "Too late" }),
  );
});

test("inspection reports agent updates and pending approvals across a restart", (t) => {
  const f = fixture(t);
  const assignment = f.control.action("assignment-create", f.create);
  const { session } = assignment;
  const dispatch = () => f.control.dispatch("r", new Set(), true, true, true);
  assert.equal(dispatch()[0].id, assignment.command);
  f.event(session, {
    type: "receipt",
    command: assignment.command,
    status: "delivered",
  });
  f.event(session, { type: "session", state: "working", turn: "t" });
  f.event(session, {
    type: "item",
    item: "m",
    value: { type: "agentMessage", text: "Found the cause." },
  });
  f.event(session, {
    type: "item",
    item: "cmd",
    value: { type: "commandExecution", aggregatedOutput: "tool output" },
  });
  const linked = f.control.action("launch", {
    assignmentId: assignment.id,
    project: f.create.project,
    harness: "codex",
    text: "Check later",
  });
  assert.equal(dispatch()[0].id, linked.id);
  f.event(linked.session, {
    type: "receipt",
    command: linked.id,
    status: "delivered",
  });
  f.event(linked.session, { type: "session", state: "ready" });
  f.control.action("schedule-create", {
    target: "send",
    session: linked.session,
    text: "Check",
    in: "1h",
  });
  const live = f.control.assignments.inspect(assignment.id);
  assert.equal(live.status, "working");
  assert.equal(
    live.sessions.find((s) => s.id === linked.session).waitingFor.kind,
    "schedule",
  );
  f.event(session, {
    type: "session",
    state: "waiting",
    turn: "t",
    approvals: [{ id: "q" }],
  });
  f.restart();
  const report = f.control.assignments.inspect(assignment.id);
  assert.equal(report.status, "waiting");
  assert.deepEqual(report.waitingFor, { kind: "approval", requests: ["q"] });
  assert.equal(report.progress.text, "Found the cause.");
  f.control.action("assignment-delete", { id: assignment.id });
  const [end] = dispatch();
  assert.equal(end.type, "end");
  assert.equal(end.session, session);
});

test("scheduled assignment launches retain their instructions and membership, and withdrawal cancels later occurrences", (t) => {
  const f = fixture(t);
  const ctl = f.control;
  const assignment = ctl.action("assignment-create", f.create);
  const recurring = ctl.action("schedule-create", {
    target: "launch",
    assignmentId: assignment.id,
    project: f.create.project,
    harness: "codex",
    text: "Inspect today's tickets.",
    time: "09:00",
    zone: "UTC",
  });
  ctl.scheduler.advance(Date.parse(recurring.nextDue));
  const [occurrence] = ctl.scheduler.history(recurring.id);
  assert.equal(occurrence.status, "queued");
  assert.deepEqual(
    ctl.assignments.inspect(assignment.id).sessions.map((s) => s.id),
    [assignment.session, occurrence.session],
  );
  const worker = ctl.session(occurrence.session);
  assert.equal(worker.agent.id, f.create.agentId);
  const command = ctl.command(occurrence.command);
  assert.ok(command.text.includes(f.create.text));
  assert.ok(command.text.includes("Inspect today's tickets."));
  ctl.action("assignment-delete", { id: assignment.id });
  ctl.scheduler.advance(Date.parse(recurring.nextDue) + 86400000);
  assert.equal(ctl.scheduler.get(recurring.id).status, "canceled");
  assert.equal(ctl.command(occurrence.command).status, "canceled");
  assert.equal(ctl.scheduler.history(recurring.id).length, 1);
});

test("operator completion preserves a finished one-off and prevents further assigned work", (t) => {
  const f = fixture(t);
  const ctl = f.control;
  const assignment = ctl.action("assignment-create", f.create);
  const target = {
    project: f.create.project,
    assignmentId: assignment.id,
    harness: "codex",
    text: "Check the status",
  };
  const once = ctl.action("schedule-create", {
    ...target,
    target: "launch",
    in: "1s",
  });
  ctl.scheduler.advance(Date.parse(once.nextDue));
  const [{ session, command }] = ctl.scheduler.history(once.id);
  ctl.dispatch("r", new Set(), true, true, true);
  f.event(session, { type: "session", state: "submitting" });
  f.event(session, { type: "receipt", command, status: "delivered" });
  f.event(session, {
    type: "session",
    state: "working",
    turn: "scheduled-turn",
  });
  f.event(session, {
    type: "item",
    item: "turn/scheduled-turn",
    value: { type: "turn", turn: "scheduled-turn", status: "completed" },
  });
  f.event(session, { type: "session", state: "ready" });
  const [finished] = ctl.scheduler.history(once.id);
  assert.equal(finished.status, "finished");
  const future = ctl.action("schedule-create", {
    ...target,
    target: "launch",
    in: "1h",
  });
  const complete = { id: assignment.id, commandId: randomUUID() };
  assert.deepEqual(ctl.action("assignment-complete", complete), {
    id: assignment.id,
    status: "completed",
  });
  assert.equal(ctl.scheduler.get(once.id).status, "elapsed");
  assert.deepEqual(ctl.scheduler.history(once.id), [finished]);
  assert.equal(ctl.scheduler.get(future.id).status, "canceled");
  f.restart();
  assert.equal(
    f.control.action("assignment-complete", complete).status,
    "completed",
  );
  assert.equal(
    f.control.assignments.inspect(assignment.id).status,
    "completed",
  );
  assert.deepEqual(
    f.control.assignments.list().map((a) => a.status),
    ["completed"],
  );
  assert.throws(() => f.control.action("launch", target), /completed/);
  assert.throws(
    () =>
      f.control.action("schedule-create", {
        ...target,
        target: "launch",
        in: "1h",
      }),
    /completed/,
  );
  assert.throws(
    () => f.control.action("send", { session, text: "Late" }),
    /completed|closed/,
  );
});

test("a missing launch cannot restart withdrawn work after an uncertain end receipt", (t) => {
  const f = fixture(t);
  const ctl = f.control;
  const assignment = ctl.action("assignment-create", f.create);
  const dispatch = () => ctl.dispatch("r", new Set(), true, true, true);
  const [launch] = dispatch();
  ctl.action("assignment-delete", { id: assignment.id });
  const [end] = dispatch();
  assert.equal(end.type, "end");
  f.event(assignment.session, {
    type: "receipt",
    command: end.id,
    status: "uncertain",
    detail: "End acknowledgment lost",
  });
  ctl.reconcile("r", [{ id: launch.id, status: "missing" }], new Set());
  assert.equal(ctl.command(launch.id).status, "canceled");
  assert.ok(dispatch().every((c) => c.type === "end"));
});
