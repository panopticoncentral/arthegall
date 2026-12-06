import test from "node:test";
import assert from "node:assert/strict";
import {
  existsSync,
  mkdtempSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { Control } from "../packages/control-plane/control.js";
import { ControlStore } from "../packages/control-plane/store.js";
import { Runner, configureIdentity } from "../packages/runner/runner.js";
import { RunnerStore } from "../packages/runner/store.js";

test("control store indexed command queries filter by runner, session, and open status", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "arthegall-idx-"));
  const store = new ControlStore(dir);
  const ctl = new Control(store);
  t.after(() => {
    store.db.close();
    rmSync(dir, { recursive: true, force: true });
  });
  for (const id of ["r1", "r2"]) {
    store.runners.put(id, {
      id,
      harnesses: [{ name: "claude", status: "available" }],
    });
  }
  const l1 = ctl.action("launch", {
    runner: "r1",
    harness: "claude",
    cwd: "/a",
    text: "first",
  });
  const l2 = ctl.action("launch", {
    runner: "r2",
    harness: "claude",
    cwd: "/b",
    text: "other",
  });
  const s1Follow = ctl.action("send", { session: l1.session, text: "second" });
  assert.deepEqual(
    store.openCommands("r1").map((c) => c.id),
    [l1.id, s1Follow.id],
  );
  assert.deepEqual(
    store.runnerOpenSessions("r1").map((s) => s.id),
    [l1.session],
  );
  const dispatched = ctl.dispatch("r1", new Set());
  assert.deepEqual(
    dispatched.map((c) => c.id),
    [l1.id],
  );
  assert.deepEqual(
    store.unresolvedCommands("r1").map((c) => c.id),
    [l1.id],
  );
  assert.deepEqual(
    store.sessionQueuedCommands(l1.session).map((c) => c.id),
    [s1Follow.id],
  );
  ctl.outcome(ctl.command(l1.id), "delivered");
  ctl.cancelLocal(ctl.command(s1Follow.id), false);
  assert.deepEqual(store.openCommands("r1"), []);
  assert.deepEqual(store.runnerOpenSessions("r1"), []);
  assert.deepEqual(
    store.openCommands("r2").map((c) => c.id),
    [l2.id],
  );
});

test("runner coalesces consecutive deltas and preserves ordering before non-delta events", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "arthegall-delta-"));
  const runner = new Runner(dir);
  t.after(() => {
    if (!runner.stopping) runner.stop();
    rmSync(dir, { recursive: true, force: true });
  });
  const s = { id: "s1", harness: "codex", state: "working", approvals: [] };
  runner.sessions.set(s.id, s);
  const ctx = runner.context(s);

  ctx.delta("msg-1", "Hello ");
  ctx.delta("msg-1", "world");
  ctx.delta("msg-1", "!");
  // Activity arriving before the 50ms flush must flush deltas first.
  ctx.activity("msg-1", { type: "agentMessage", text: "Hello world!" });

  const rows = Array.from(runner.store.journalAfter(0, 10), (r) => ({
    seq: r.seq,
    event: JSON.parse(r.body),
  }));
  assert.equal(rows.length, 2);
  assert.equal(rows[0].event.type, "delta");
  assert.equal(rows[0].event.item, "msg-1");
  assert.equal(rows[0].event.text, "Hello world!");
  assert.equal(rows[1].event.type, "item");
  assert.equal(rows[1].event.item, "msg-1");

  // Buffered deltas also flush on timer and on graceful stop().
  ctx.delta("msg-2", "Part A ");
  ctx.delta("msg-2", "Part B");
  await delay(80);
  const timed = Array.from(runner.store.journalAfter(2, 10), (r) =>
    JSON.parse(r.body),
  );
  assert.equal(timed.length, 1);
  assert.equal(timed[0].text, "Part A Part B");

  ctx.delta("msg-3", "Final");
  runner.stop();
  const reopened = new RunnerStore(dir);
  t.after(() => reopened.db.close());
  const finalRows = Array.from(reopened.journalAfter(3, 10), (r) =>
    JSON.parse(r.body),
  );
  assert.equal(finalRows.length, 1);
  assert.equal(finalRows[0].text, "Final");
});

test("runner identity supports explicit CA and URL rotation without losing keys", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "arthegall-rotate-"));
  const store = new RunnerStore(dir);
  t.after(() => {
    store.db.close();
    rmSync(dir, { recursive: true, force: true });
  });
  const cert1 = join(dir, "ca1.crt");
  const cert2 = join(dir, "ca2.crt");
  writeFileSync(cert1, "CERT-1");
  writeFileSync(cert2, "CERT-2");

  assert.throws(
    () => configureIdentity(store, { "update-ca": cert1 }),
    /before the runner is initialized/,
  );
  const initial = configureIdentity(store, {
    url: "wss://old.example:7843/runner",
    ca: cert1,
    name: "box",
  });
  assert.equal(initial.ca, "CERT-1");
  assert.throws(
    () => configureIdentity(store, { url: "wss://other.example:7843/runner" }),
    /another control plane/,
  );
  assert.throws(
    () =>
      configureIdentity(store, { "update-ca": cert2, "use-system-ca": true }),
    /cannot combine/,
  );

  const rotated = configureIdentity(store, {
    "update-url": "wss://new.example:8443/runner",
    "update-ca": cert2,
  });
  assert.equal(rotated.publicKey, initial.publicKey);
  assert.equal(rotated.url, "wss://new.example:8443/runner");
  assert.equal(rotated.ca, "CERT-2");

  const systemCa = configureIdentity(store, { "use-system-ca": true });
  assert.equal(systemCa.publicKey, initial.publicKey);
  assert.equal(systemCa.ca, undefined);
});

test("finishing a Claude session removes its temporary agent prompt file", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "arthegall-cleanup-"));
  const runner = new Runner(dir);
  t.after(() => {
    if (!runner.stopping) runner.stop();
    rmSync(dir, { recursive: true, force: true });
  });
  const native = "11111111-1111-4111-8111-111111111111";
  const promptFile = join(dir, "claude-agent-" + native + ".txt");
  writeFileSync(promptFile, "Standing instructions");
  const s = {
    id: "s-claude",
    harness: "claude",
    native,
    state: "ready",
    approvals: [],
  };
  runner.sessions.set(s.id, s);
  assert.equal(existsSync(promptFile), true);
  runner.finish(s);
  assert.equal(existsSync(promptFile), false);
});
