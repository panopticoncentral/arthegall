import { randomUUID } from "node:crypto";
import { assignmentActivity, assignmentProgress } from "./assignment-status.js";

// Surface actionable work across all sessions before the next timed wakeup.
function priority(activity) {
  if (activity.waitingFor?.kind === "approval") return 0;
  if (activity.status === "working") return 1;
  if (activity.status === "recovering") return 2;
  if (activity.status === "queued") return 3;
  if (activity.status === "needs_attention") return 4;
  if (activity.status === "waiting") return 5;
  if (activity.status === "idle") return 6;
  return 7;
}

function currentActivity(members, nextLaunch) {
  // Prefer newer sessions when they have the same activity. For scheduled
  // work the first due time takes precedence, across both sends and launches.
  const candidates = members.toReversed();
  if (nextLaunch)
    candidates.push({
      status: "waiting",
      waitingFor: { kind: "schedule", ...nextLaunch },
    });
  const [current] = candidates.sort(
    (a, b) =>
      priority(a) - priority(b) ||
      (a.waitingFor?.due ?? "").localeCompare(b.waitingFor?.due ?? ""),
  );
  if (!current || current.status === "ended")
    return { status: "idle", waitingFor: null };
  return current;
}

export class Assignments {
  constructor(control) {
    this.control = control;
    this.store = control.store;
    this.members = this.store.db.prepare(
      "SELECT value FROM sessions WHERE json_extract(value,'$.assignmentId')=? ORDER BY rowid",
    );
    this.nextLaunch = this.store.db.prepare(
      `SELECT id AS schedule, json_extract(value,'$.nextDue') AS due FROM schedules
       WHERE json_extract(value,'$.target.assignmentId')=? AND json_extract(value,'$.status')='active'
       AND due IS NOT NULL ORDER BY due, id LIMIT 1`,
    );
  }
  require(id) {
    const a = typeof id === "string" && this.store.assignments.get(id);
    if (!a)
      throw Object.assign(Error("unknown assignment"), {
        code: "INVALID_ACTION",
      });
    return a;
  }
  requireOpen(id) {
    const a = this.require(id);
    if (a.state !== "open")
      throw Object.assign(Error("assignment is " + a.state), {
        code: "INVALID_ACTION",
      });
    return a;
  }
  create(a, commandId) {
    if (!a.project || !a.agentId)
      throw Error("assignment requires a project and an agent");
    const id = randomUUID();
    const launch = this.control.launch({ ...a, assignmentId: id }, commandId);
    const { id: agentId, name } = launch.agent;
    this.store.assignments.put(id, {
      id,
      project: launch.project,
      agent: { id: agentId, name },
      instructions: a.text,
      state: "open",
      createdAt: new Date().toISOString(),
    });
    return { id, session: launch.session, command: launch.id };
  }
  sessions(id) {
    return this.members.all(id).map(({ value }) => JSON.parse(value));
  }
  describe(assignment, inspect) {
    const { id, project, agent, instructions, state, createdAt } = assignment;
    const summary = {
      id,
      project,
      agent,
      description: Array.from(instructions.trim().replace(/\s+/gu, " "))
        .slice(0, 100)
        .join(""),
      status: state,
    };
    if (!inspect && state !== "open") return summary;
    const sessions = this.sessions(id);
    const members = sessions.map((session) => ({
      id: session.id,
      state: session.state,
      harness: session.harness,
      ...assignmentActivity(this.store, session),
    }));
    const activity =
      state === "open"
        ? currentActivity(members, this.nextLaunch.get(id))
        : { status: state, waitingFor: null };
    summary.status = activity.status;
    if (!inspect) return summary;
    // All sessions belong to the same project's runner, whose journal sequence
    // orders progress even when several sessions work on an assignment at once.
    let progress = null;
    for (const s of sessions) {
      const latest = assignmentProgress(this.store, s);
      if (latest && (!progress || latest.seq > progress.seq)) progress = latest;
    }
    return {
      ...summary,
      instructions,
      state,
      createdAt,
      ...(assignment.completedAt && { completedAt: assignment.completedAt }),
      ...(assignment.withdrawnAt && { withdrawnAt: assignment.withdrawnAt }),
      waitingFor: activity.waitingFor,
      ...(activity.detail && { detail: activity.detail }),
      progress,
      sessions: members,
    };
  }
  inspect(id) {
    return this.describe(this.require(id), true);
  }
  list({ project, agentId } = {}) {
    return this.store.assignments
      .list()
      .filter(
        (a) =>
          a.state !== "withdrawn" &&
          (project === undefined || project === a.project) &&
          (agentId === undefined || agentId === a.agent.id),
      )
      .map((a) => this.describe(a, false));
  }
  close(id, state) {
    const a = this.require(id);
    if (state === "completed" && a.state === "withdrawn")
      throw Error("assignment is withdrawn");
    this.control.scheduler.closeAssignment(id);
    for (const session of this.sessions(id)) {
      this.control.apply("end", { session: session.id });
    }
    if (a.state !== state)
      this.store.assignments.put(id, {
        ...a,
        state,
        [state + "At"]: new Date().toISOString(),
      });
    return { id, status: state };
  }
}
