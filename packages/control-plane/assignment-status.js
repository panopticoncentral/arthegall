// An idle session can still owe the operator work on its assignment.
export function assignmentActivity(store, session) {
  const { id, state, detail } = session;
  if (state === "ended") return { status: "ended", waitingFor: null };
  if (state === "failed" || session.endError)
    return {
      status: "needs_attention",
      waitingFor: null,
      detail: session.endError ?? detail ?? `Session ${state}`,
    };
  if (session.closing)
    return { status: "waiting", waitingFor: { kind: "session_end" } };
  if (state === "waiting")
    return {
      status: "waiting",
      waitingFor: {
        kind: "approval",
        requests: (session.approvals ?? []).map((r) => r.id),
      },
    };
  if (state === "observing" || state === "recovering")
    return {
      status: "recovering",
      waitingFor: { kind: "recovery" },
      ...(detail && { detail }),
    };
  if (["working", "submitting", "starting"].includes(state))
    return { status: "working", waitingFor: null };

  const command = store.db
    .prepare(
      `SELECT id, json_extract(value,'$.status') AS status,
        json_extract(value,'$.detail') AS detail FROM commands
      WHERE json_extract(value,'$.session')=?
        AND json_extract(value,'$.type') IN ('launch','prompt')
        AND json_extract(value,'$.status') IN ('queued','dispatching','uncertain')
      ORDER BY rowid LIMIT 1`,
    )
    .get(id);
  if (command)
    return {
      status: command.status === "uncertain" ? "needs_attention" : "queued",
      waitingFor: {
        kind: "dispatch",
        command: command.id,
        status: command.status,
      },
      ...(command.detail && { detail: command.detail }),
    };
  if (detail) return { status: "needs_attention", waitingFor: null, detail };

  const next = store.db
    .prepare(
      `SELECT id AS schedule, json_extract(value,'$.nextDue') AS due
      FROM schedules WHERE json_extract(value,'$.target.session')=?
        AND json_extract(value,'$.status')='active' AND due IS NOT NULL
      ORDER BY due, id LIMIT 1`,
    )
    .get(id);
  if (next)
    return { status: "waiting", waitingFor: { kind: "schedule", ...next } };
  return { status: "idle", waitingFor: null };
}

export function assignmentProgress(store, session) {
  // Read the newest matching messages first. Tool responses and output
  // deltas can be large and are already available through session history.
  const rows = store.db
    .prepare(
      `SELECT seq, body FROM events WHERE session=?
        AND json_extract(body,'$.type')='item'
        AND json_extract(body,'$.value.type') IN ('agentMessage','assistant','result')
      ORDER BY seq DESC`,
    )
    .iterate(session.id);
  for (const row of rows) {
    const { time, value } = JSON.parse(row.body);
    let text = value.text;
    if (value.type === "assistant")
      text = Array.isArray(value.content)
        ? value.content
            .filter((c) => c?.type === "text" && typeof c.text === "string")
            .map((c) => c.text)
            .join("\n")
        : value.content;
    if (typeof text !== "string" || !text.trim()) continue;
    return {
      session: session.id,
      seq: row.seq,
      ...(time && { time }),
      kind:
        value.type === "result" || value.phase === "final_answer"
          ? "result"
          : "message",
      text,
    };
  }
  return null;
}
