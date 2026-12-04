import test from "node:test";
import assert from "node:assert/strict";
import { spawn, execFile } from "node:child_process";
import { randomUUID, generateKeyPairSync, sign } from "node:crypto";
import https from "node:https";
import http from "node:http";
import WebSocket, { WebSocketServer } from "ws";
import { once } from "node:events";
import {
  copyFileSync,
  readFileSync,
  existsSync,
  mkdtempSync,
  rmSync,
  symlinkSync,
  writeFileSync,
  mkdirSync,
} from "node:fs";
import { dirname, join, delimiter } from "node:path";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { setTimeout as delay } from "node:timers/promises";
import { DatabaseSync } from "node:sqlite";

const checkout = fileURLToPath(new URL("../", import.meta.url));
const exec = promisify(execFile);
const fixtures = fileURLToPath(new URL("./fixtures", import.meta.url));
async function until(check) {
  for (let i = 0; i < 100; i++) {
    const value = await check();
    if (value) return value;
    await delay(80);
  }
  throw Error("Timed out waiting for " + check.toString());
}
test("paired runner journals model activity across a control-plane outage and replays it once", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "arthegall-"));
  const control = join(root, "c"),
    runner = join(root, "r"),
    cwd = join(root, "work");
  mkdirSync(cwd);
  const services = [];
  function service(cli, args, env) {
    const p = spawn(cli, args, {
      cwd: root,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    services.push(p);
    p.log = "";
    p.stdout.on("data", (b) => (p.log += b));
    p.stderr.on("data", (b) => (p.log += b));
    return p;
  }
  async function stop(p) {
    if (p.exitCode === null && p.signalCode === null) {
      const ended = once(p, "exit");
      p.kill();
      await ended;
    }
  }
  t.after(async () => {
    for (const p of services.reverse()) await stop(p);
    rmSync(root, { force: true, recursive: true });
  });
  // Pack from the checkout; everything after packing runs outside the workspace.
  const npmOptions = [
    "--offline",
    "--ignore-scripts",
    "--cache",
    join(root, "cache"),
  ];
  const pack = async (cwd, ...args) => {
    const { stdout } = await exec(
      "npm",
      ["pack", ...args, "--json", "--pack-destination", root, ...npmOptions],
      { cwd },
    );
    return JSON.parse(stdout).map(({ name, filename }) => [
      name,
      join(root, filename),
    ]);
  };
  const archives = new Map(await pack(checkout, "--workspaces"));
  // Supply the installed third-party dependency locally to keep this test offline.
  const [[, wsArchive]] = await pack(join(checkout, "node_modules", "ws"));
  const [[, calendarArchive]] = await pack(
    join(checkout, "node_modules", "luxon"),
  );
  async function install(role, binName, otherRole, otherBin) {
    const prefix = join(root, role);
    await exec(
      "npm",
      [
        "install",
        "--global",
        "--prefix",
        prefix,
        "--no-fund",
        "--no-audit",
        ...npmOptions,
        wsArchive,
        ...(role === "control-plane" ? [calendarArchive] : []),
        archives.get("@arthegall/shared"),
        archives.get("@arthegall/" + role),
      ],
      { cwd: root },
    );
    assert.equal(
      existsSync(join(prefix, "lib", "node_modules", "@arthegall", otherRole)),
      false,
    );
    assert.equal(existsSync(join(prefix, "bin", otherBin)), false);
    return join(prefix, "bin", binName);
  }
  const controlService = await install(
    "control-plane",
    "arthegall-control",
    "runner",
    "arthegall-runner",
  );
  assert.equal(existsSync(join(dirname(controlService), "arthegall")), false);
  const runnerCli = await install(
    "runner",
    "arthegall-runner",
    "control-plane",
    "arthegall-control",
  );
  // Give each host only the runtime tools it needs. Neither can find the
  // other executable, and the control plane cannot discover a coding harness.
  const controlBin = dirname(controlService);
  const runnerBin = dirname(runnerCli);
  for (const bin of [controlBin, runnerBin])
    symlinkSync(process.execPath, join(bin, "node"));
  const { stdout: openssl } = await exec("which", ["openssl"]);
  const { stdout: ps } = await exec("which", ["ps"]);
  symlinkSync(openssl.trim(), join(controlBin, "openssl"));
  symlinkSync(ps.trim(), join(runnerBin, "ps"));
  const env = {
    ...process.env,
    HOME: control,
    PATH: controlBin,
    ARTHEGALL_CONTROL_DIR: control,
  };
  const runnerEnv = {
    ...process.env,
    HOME: runner,
    PATH: fixtures + delimiter + runnerBin,
  };
  function read(op, args = {}) {
    return new Promise((resolve, reject) => {
      const req = http.request(
        { socketPath: join(control, "admin.sock"), method: "POST" },
        (res) => {
          let body = "";
          res.setEncoding("utf8");
          res.on("error", reject);
          res.on("data", (chunk) => (body += chunk));
          res.on("end", () => {
            try {
              const value = JSON.parse(body);
              if (res.statusCode !== 200) throw Error(value.error);
              resolve(value);
            } catch (error) {
              reject(error);
            }
          });
        },
      );
      req.on("error", reject);
      req.end(JSON.stringify({ op, ...args }));
    });
  }
  const submit = (action, args) =>
    read("submit", { action, commandId: randomUUID(), ...args });
  const server = service(controlService, ["--port", "0"], env);
  const port = (await until(() => server.log.match(/port: (\d+)/)))[1];
  const ca = join(root, "runner-ca.crt");
  copyFileSync(join(control, "server.crt"), ca);
  async function networkStatus(op, token) {
    const request = https.request({
      hostname: "127.0.0.1", port, ca: readFileSync(ca), path: "/operator", method: "POST",
      headers: token ? { authorization: "Bearer " + token } : {},
    });
    const response = once(request, "response");
    request.end(JSON.stringify({ op }));
    const [res] = await response;
    res.resume();
    return res.statusCode;
  }
  const device = await read("operator-device-add", { name: "Remote Mac" });
  assert.equal(await networkStatus("runners"), 401);
  assert.equal(await networkStatus("runners", "x".repeat(43)), 401);
  assert.equal(await networkStatus("runners", device.token), 200);
  for (const op of ["operator-device-add", "operator-device-revoke", "operator-device-list"]) {
    assert.equal(await networkStatus(op, device.token), 403);
  }
  await read("operator-device-revoke", { id: device.id });
  assert.equal(await networkStatus("runners", device.token), 401);
  const client = service(
    runnerCli,
    [
      "--dir",
      runner,
      "--name",
      "fixture",
      "--url",
      "wss://localhost:" + port + "/runner",
      "--ca",
      ca,
    ],
    runnerEnv,
  );
  const code = (
    await until(() => client.log.match(/Pairing code: ([a-f0-9]+)/))
  )[1];
  const { id } = await read("pair", { code });
  await until(async () =>
    (await read("runners"))[0].harnesses.some(
      (h) => h.name === "claude" && h.status === "available",
    ),
  );
  const extra = [join(root, "shared lib"), join(root, "client")];
  for (const path of extra) mkdirSync(path);
  const project = await submit("project-add", {
    runner: id,
    name: "Example",
    cwd,
    additionalDirs: extra,
  });
  const prompt = "Review changes.\nPreserve indentation.\n";
  const agent = await submit("agent-add", { name: "Reviewer", prompt });
  const launchId = randomUUID();
  const launchArgs = {
    project: project.id,
    harness: "claude",
    text: "Synthetic prompt",
    agentId: agent.id,
    commandId: launchId,
    settings: {
      model: "sonnet",
      effort: "high",
      permissionMode: "manual",
      permissionPrompts: "host",
    },
  };
  const [first, duplicate] = await Promise.all([
    submit("launch", launchArgs),
    submit("launch", launchArgs),
  ]);
  assert.deepEqual(duplicate, first);
  assert.equal(first.id, launchId);
  await submit("agent-edit", {
    name: "Inspector",
    prompt: "New instructions",
    id: agent.id,
  });
  await submit("agent-archive", { id: agent.id });
  assert.deepEqual(
    (
      await read("agent-sessions", { agentId: agent.id, project: project.id })
    )[0].agent,
    { id: agent.id, name: "Reviewer", revision: 1 },
  );
  assert.deepEqual(await read("agent-sessions", { agentId: randomUUID() }), []);
  assert.equal(
    (await read("session-show", { id: first.session })).agent.prompt,
    prompt,
  );
  assert.deepEqual(first.settings, {
    model: "sonnet",
    effort: "high",
    permissionMode: "manual",
    permissionPrompts: "host",
  });
  await assert.rejects(
    submit("launch", {
      ...launchArgs,
      settings: { ...launchArgs.settings, effort: "low" },
    }),
    /different input/,
  );
  await assert.rejects(
    submit("launch", {
      project: project.id,
      harness: "claude",
      text: "Bad settings",
      settings: { approvalPolicy: "never" },
    }),
    /not a claude session setting/,
  );
  await assert.rejects(
    submit("send", {
      session: first.session,
      text: "Follow-up",
      settings: { model: "opus" },
    }),
    /require a launch/,
  );
  await assert.rejects(
    submit("launch", {
      commandId: launchId,
      project: project.id,
      harness: "claude",
      text: "Different",
    }),
    /different input/,
  );
  assert.deepEqual(
    (await read("sessions", { project: project.id })).map((s) => s.id),
    [first.session],
  );
  assert.equal((await read("project-list"))[0].id, project.id);
  await until(() => existsSync(join(cwd, "started")));
  function workerArgs() {
    return JSON.parse(readFileSync(join(cwd, "worker-args")));
  }
  function checkSettings(expected) {
    const args = workerArgs();
    for (const [flag, value] of Object.entries(expected)) {
      const index = args.indexOf(flag);
      assert.notEqual(index, -1, flag);
      assert.equal(args[index + 1], value, flag);
    }
  }
  const firstFlags = {
    "--model": "sonnet",
    "--effort": "high",
    "--permission-mode": "manual",
    "--permission-prompts": "host",
  };
  const checkAgent = () => {
    const args = workerArgs();
    assert.equal(
      readFileSync(
        args[args.indexOf("--append-system-prompt-file") + 1],
        "utf8",
      ),
      prompt,
    );
  };
  checkAgent();
  checkSettings(firstFlags);
  assert.ok(workerArgs().includes("--session-id"));
  assert.deepEqual(JSON.parse(readFileSync(join(cwd, "started"))), extra);
  await submit("project-edit", {
    id: project.id,
    name: "Renamed",
    cwd,
    additionalDirs: [extra[1]],
  });
  await until(
    async () =>
      (await read("sessions")).find((s) => s.id === first.session)?.steering ===
      "callback",
  );
  await stop(server);
  writeFileSync(join(cwd, "release"), "yes");
  const db = new DatabaseSync(join(runner, "state.sqlite"), { readOnly: true });
  try {
    await until(
      () =>
        JSON.parse(
          db
            .prepare("SELECT value FROM local_sessions WHERE id=?")
            .get(first.session).value,
        ).state === "ready",
    );
  } finally {
    db.close();
  }
  const next = service(controlService, ["--port", port], env);
  await until(() => next.log.includes("Runner listener"));
  const history = await until(async () => {
    const rows = await read("history", { session: first.session });
    return rows.some((r) => r.value?.type === "result") && rows;
  });
  assert.equal(history.filter((r) => r.value?.type === "assistant").length, 1);
  const assistant = history.find((r) => r.value?.type === "assistant");
  assert.equal(assistant.value.content[0].text, "回答🐟".repeat(30000));
  assert.equal(new Set(history.map((r) => r.seq)).size, history.length);
  assert.equal(
    (await read("commands", { session: first.session }))[0].status,
    "delivered",
  );
  assert.deepEqual(await submit("launch", launchArgs), first);
  assert.deepEqual(
    (await read("sessions", { project: project.id })).map((s) => s.id),
    [first.session],
  );
  assert.equal((await read("project-list"))[0].id, project.id);
  const [connected] = await read("runners");
  assert.equal(connected.connectionState, "ready");
  assert.equal(
    connected.harnesses.find((h) => h.name === "claude").steering,
    "callback",
  );

  const check = await submit("schedule-create", {
    in: "1s",
    zone: "UTC",
    target: "send",
    session: first.session,
    text: "Check the previous result",
  });
  assert.equal(check.upcoming.length, 1);
  const [occurrence] = await until(async () => {
    const rows = await read("schedule-history", { id: check.id });
    return rows[0]?.status === "finished" && rows;
  });
  assert.equal(occurrence.session, first.session);
  checkSettings(firstFlags);
  checkAgent();
  assert.ok(workerArgs().includes("--resume"));
  assert.deepEqual(JSON.parse(readFileSync(join(cwd, "started"))), extra);
  const followup = (await read("commands", { session: first.session })).find(
    (c) => c.id === occurrence.command,
  );
  assert.equal(followup.status, "delivered");
  assert.match(
    followup.text,
    /Scheduled for .*\[UTC\]\n\nCheck the previous result/,
  );

  // A scheduled launch becomes due while its paired runner is offline.
  await stop(client);
  await until(
    async () => (await read("runners"))[0].connectionState === "offline",
  );
  const offline = await submit("schedule-create", {
    in: "1s",
    target: "launch",
    project: project.id,
    harness: "claude",
    text: "Write a fresh report",
    settings: {
      model: "opus",
      effort: "low",
      permissionMode: "plan",
      permissionPrompts: "none",
    },
  });
  const queued = await until(async () => {
    const [row] = await read("schedule-history", { id: offline.id });
    return row?.status === "queued" && row;
  });
  const reconnected = service(runnerCli, ["--dir", runner], runnerEnv);
  const finished = await until(async () => {
    const [row] = await read("schedule-history", { id: offline.id });
    return row?.status === "finished" && row;
  });
  assert.equal(finished.command, queued.command);
  checkSettings({
    "--model": "opus",
    "--effort": "low",
    "--permission-mode": "plan",
    "--permission-prompts": "none",
  });
  assert.equal(workerArgs().includes("--permission-prompt-tool"), false);
  assert.deepEqual(JSON.parse(readFileSync(join(cwd, "started"))), [extra[1]]);
  assert.equal(finished.commandStatus, "delivered");
  assert.notEqual(finished.session, first.session);
  assert.equal(
    (await read("commands", { session: finished.session })).length,
    1,
  );
  await t.test(
    "an operator assigns work, inspects the answer, and withdraws its scheduled follow-up",
    async () => {
      const instructions =
        "  Inspect the ticket.\nReport back with the cause.\n";
      const assignee = await submit("agent-add", {
        prompt: "Investigate tickets.",
        name: "Investigator",
      });
      const create = {
        project: project.id,
        harness: "claude",
        agentId: assignee.id,
        text: instructions,
        settings: { effort: "low" },
        commandId: randomUUID(),
      };
      const [assignment, retry] = await Promise.all([
        submit("assignment-create", create),
        submit("assignment-create", create),
      ]);
      assert.deepEqual(assignment, retry);
      await assert.rejects(
        submit("assignment-create", { ...create, text: "Different task" }),
        /different input/,
      );
      const list = await read("assignment-list", {
        project: project.id,
        agentId: assignee.id,
      });
      assert.deepEqual(
        list.map((row) => row.id),
        [assignment.id],
      );
      assert.deepEqual(
        await read("assignment-list", { agentId: agent.id }),
        [],
      );
      assert.deepEqual(
        await read("assignment-list", { project: randomUUID() }),
        [],
      );
      const inspect = () => read("assignment-inspect", { id: assignment.id });
      assert.equal((await inspect()).instructions, instructions);
      const session = await read("session-show", { id: assignment.session });
      assert.equal(session.agent.id, assignee.id);
      assert.equal(session.settings.effort, "low");
      await until(
        async () =>
          (await read("session-show", { id: assignment.session })).state ===
            "ready" &&
          (await read("history", { session: assignment.session })).some(
            (r) => r.value?.type === "result",
          ),
      );
      const report = await inspect();
      assert.equal(report.status, "idle");
      assert.equal(report.progress.text, "Recovered answer");
      rmSync(join(cwd, "release"));
      const linked = await submit("launch", {
        assignmentId: assignment.id,
        project: project.id,
        harness: "claude",
        text: "Review the findings",
      });
      const linkedSession = await read("session-show", { id: linked.session });
      assert.equal(linkedSession.agent.id, assignee.id);
      assert.deepEqual(
        (await inspect()).sessions.map((s) => s.id),
        [assignment.session, linked.session],
      );
      await until(async () =>
        (await read("commands", { session: linked.session })).some(
          (c) => c.type === "launch" && c.status === "delivered",
        ),
      );
      const schedule = await submit("schedule-create", {
        in: "1h",
        target: "send",
        session: assignment.session,
        text: "Check again",
      });
      const recurring = await submit("schedule-create", {
        assignmentId: assignment.id,
        time: "09:00",
        zone: "UTC",
        target: "launch",
        project: project.id,
        harness: "claude",
        text: "Review new tickets",
      });
      const withdraw = { id: assignment.id, commandId: randomUUID() };
      const deleted = await submit("assignment-delete", withdraw);
      assert.deepEqual(await submit("assignment-delete", withdraw), deleted);
      await until(
        async () =>
          (await read("session-show", { id: linked.session })).state ===
          "ended",
      );
      assert.ok(
        (await read("history", { session: linked.session })).some(
          (r) =>
            r.value?.type === "result" &&
            r.value.text === "Interrupted by operator",
        ),
      );
      for (const future of [schedule, recurring])
        assert.equal(
          (await read("schedule-list")).find((s) => s.id === future.id).status,
          "canceled",
        );
      assert.ok(
        (await read("history", { session: assignment.session })).some(
          (r) => r.value?.type === "result",
        ),
      );
      const next = await submit("assignment-create", {
        agentId: assignee.id,
        project: project.id,
        harness: "claude",
        text: "Check the answer",
      });
      const complete = { id: next.id, commandId: randomUUID() };
      assert.deepEqual(await submit("assignment-complete", complete), {
        id: next.id,
        status: "completed",
      });
      assert.equal(
        (await submit("assignment-complete", complete)).status,
        "completed",
      );
      assert.equal(
        (await read("assignment-inspect", { id: next.id })).status,
        "completed",
      );
      assert.deepEqual(
        (await read("assignment-list")).map((a) => a.id),
        [next.id],
      );
    },
  );
  await stop(reconnected);

  // A peer using the original identify envelope has no version or features.
  const keys = generateKeyPairSync("ed25519");
  const url = "wss://localhost:" + port + "/runner";
  async function identify(version) {
    const socket = new WebSocket(url, { ca: readFileSync(ca) });
    const [raw] = await once(socket, "message");
    const challenge = JSON.parse(raw);
    socket.send(
      JSON.stringify({
        op: "identify",
        name: "legacy",
        protocolVersion: version,
        publicKey: keys.publicKey.export({ type: "spki", format: "pem" }),
        signature: sign(
          null,
          Buffer.from("arthegall.runner.v1/" + challenge.nonce),
          keys.privateKey,
        ).toString("base64"),
      }),
    );
    return socket;
  }
  const older = await identify();
  t.after(() => older.terminate());
  const [offer] = await once(older, "message");
  const welcomed = once(older, "message");
  const { id: legacyId } = await read("pair", { code: JSON.parse(offer).code });
  await welcomed;
  const status = async () =>
    (await read("runners")).find((r) => r.id === legacyId).connectionState;
  assert.equal(await status(), "catching_up");
  older.send(JSON.stringify({ op: "ready", harnesses: [] }));
  await until(async () => (await status()) === "ready");
  older.close();
  await once(older, "close");
  await until(async () => (await status()) === "offline");
  const future = await identify(2);
  const [codeMismatch, reason] = await once(future, "close");
  assert.equal(codeMismatch, 4002);
  assert.match(reason.toString(), /Update the control plane/);
  assert.equal(await status(), "incompatible");

  // In the opposite direction, run the packaged runner against the pre-parts protocol.
  const legacyServer = https.createServer({
    cert: readFileSync(ca),
    key: readFileSync(join(control, "server.key")),
  });
  const sockets = new WebSocketServer({ server: legacyServer });
  const received = [];
  sockets.on("connection", (socket) => {
    socket.send(JSON.stringify({ op: "challenge", nonce: "legacy-nonce" }));
    socket.on("message", (raw) => {
      const msg = JSON.parse(raw);
      received.push(msg);
      if (msg.op === "identify")
        socket.send(
          JSON.stringify({ op: "welcome", runner: "legacy-paired", seq: 0 }),
        );
      if (msg.op === "events")
        socket.send(JSON.stringify({ op: "ack", seq: msg.rows.at(-1).seq }));
    });
  });
  legacyServer.listen(0, "127.0.0.1");
  await once(legacyServer, "listening");
  try {
    const oldClient = service(
      runnerCli,
      [
        "--dir",
        join(root, "mixed-runner"),
        "--url",
        "wss://localhost:" + legacyServer.address().port + "/runner",
        "--ca",
        ca,
      ],
      runnerEnv,
    );
    try {
      await until(() => received.some((m) => m.op === "ready"));
    } finally {
      await stop(oldClient);
    }
    assert.ok(received.some((m) => m.op === "events"));
  } finally {
    for (const socket of sockets.clients) socket.terminate();
    sockets.close();
    legacyServer.close();
  }
});
