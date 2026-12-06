import https from "node:https";
import { isIP } from "node:net";
import http from "node:http";
import { WebSocketServer } from "ws";
import {
  createPublicKey,
  verify,
  randomBytes,
  randomUUID,
  createHash,
  X509Certificate,
} from "node:crypto";
import {
  readFileSync,
  chmodSync,
  rmSync,
  lstatSync,
  existsSync,
} from "node:fs";
import { join } from "node:path";
import { execFileSync } from "node:child_process";
import { Control } from "./control.js";
import { exclusive } from "@arthegall/shared/sqlite";
import { ControlStore } from "./store.js";
import { IncomingEvent } from "./replay.js";
import {
  protocolOffer,
  projectPathsFeature,
  sessionSettingsFeature,
  agentFeature,
  replayFeature,
  versionIssue,
  decodeRunnerMessage,
  validEventRow,
  proof,
  maxMessageBytes,
  replayPartBytes,
} from "@arthegall/shared/protocol";

export function serve(dir, opt) {
  const lock = exclusive(dir),
    store = new ControlStore(dir),
    control = new Control(store);
  const cert = opt.cert ?? join(dir, "server.crt"),
    key = opt.key ?? join(dir, "server.key");
  if (!opt.cert && !opt.key && !existsSync(cert)) {
    const name = opt.name ?? "localhost";
    if (!isIP(name) && !/^[a-z0-9][a-z0-9.-]*$/i.test(name))
      throw Error("invalid TLS hostname");
    execFileSync(
      "openssl",
      [
        "req",
        "-x509",
        "-newkey",
        "rsa:3072",
        "-nodes",
        "-days",
        "365",
        "-subj",
        "/CN=" + name,
        "-addext",
        "subjectAltName=" +
          (isIP(name) ? "IP:" : "DNS:") +
          name +
          ",DNS:localhost,IP:127.0.0.1",
        "-keyout",
        key,
        "-out",
        cert,
      ],
      { stdio: "ignore" },
    );
  }
  const certificate = readFileSync(cert);
  const tls = https.createServer({
    cert: certificate,
    key: readFileSync(key),
  });
  const ws = new WebSocketServer({
    server: tls,
    path: "/runner",
    maxPayload: maxMessageBytes,
    perMessageDeflate: false,
  });
  const live = new Map(),
    codes = new Map();
  let closed = false;
  const maxUnauthenticated = 128;
  const maxPendingPairs = 64;
  const stampIntervalMs = 15000;
  const readOnlyOps = new Set([
    "operator-device-list",
    "runners",
    "project-list",
    "agent-list",
    "agent-show",
    "assignment-list",
    "assignment-inspect",
    "session-show",
    "sessions",
    "agent-sessions",
    "schedule-list",
    "schedule-history",
    "commands",
    "history",
  ]);
  const send = (peer, msg) => peer.socket.send(JSON.stringify(msg));
  function stamp(peer, force = false) {
    const now = Date.now();
    if (!force && now - (peer.lastStamped ?? 0) < stampIntervalMs) return;
    const r = store.runners.get(peer.id);
    if (r) {
      r.lastSeen = new Date(now).toISOString();
      store.runners.put(r.id, r);
      peer.lastStamped = now;
    }
  }
  function pump(peer) {
    if (!peer.ready || live.get(peer.id) !== peer) return;
    for (const command of control.dispatch(
      peer.id,
      peer.sent,
      peer.projectPaths,
      peer.sessionSettings,
      peer.agents,
    ))
      send(peer, { op: "command", command });
  }
  function tick(peer) {
    const runners = control.scheduler.advance(Date.now());
    if (peer?.ready) runners.add(peer.id);
    for (const id of runners) {
      const connected = live.get(id);
      if (connected) pump(connected);
    }
  }
  function admit(peer, r) {
    const prev = live.get(r.id);
    live.set(r.id, peer);
    peer.id = r.id;
    delete r.compatibilityIssue;
    store.runners.put(r.id, r);
    stamp(peer, true);
    if (prev && prev !== peer) prev.socket.terminate();
    send(peer, {
      op: "welcome",
      runner: r.id,
      seq: store.sequence(r.id),
      ...protocolOffer,
      features: [
        ...(peer.parts ? [replayFeature] : []),
        ...(peer.projectPaths ? [projectPathsFeature] : []),
        ...(peer.agents ? [agentFeature] : []),
        ...(peer.sessionSettings ? [sessionSettingsFeature] : []),
      ],
      ...(peer.parts ? { replayPartBytes } : {}),
    });
  }
  ws.on("connection", (socket) => {
    let unauthenticated = 0;
    for (const client of ws.clients) {
      if (client !== socket && !client.arthegallPeer?.id) unauthenticated++;
    }
    if (unauthenticated >= maxUnauthenticated) {
      socket.close(1013, "too many pending connections");
      return;
    }
    const peer = {
      socket,
      nonce: randomBytes(32).toString("hex"),
      seen: Date.now(),
      created: Date.now(),
      sent: new Set(),
    };
    socket.arthegallPeer = peer;
    send(peer, { op: "challenge", nonce: peer.nonce, ...protocolOffer });
    socket.on("error", () => socket.terminate());
    socket.on("pong", () => {
      peer.seen = Date.now();
      if (peer.id && live.get(peer.id) === peer) stamp(peer);
    });
    socket.on("close", () => {
      if (live.get(peer.id) === peer) {
        if (!closed) stamp(peer, true);
        live.delete(peer.id);
      }
      if (peer.code) codes.delete(peer.code);
    });
    socket.on("message", (data, binary) => {
      try {
        let m;
        if (binary) {
          if (live.get(peer.id) !== peer || !peer.incoming)
            throw Error("unexpected event part");
          peer.seen = Date.now();
          const row = peer.incoming.accept(data);
          if (!row) {
            send(peer, { op: "eventContinue" });
            return;
          }
          if (!validEventRow(row)) throw Error("invalid multipart event");
          peer.incoming = null;
          m = { op: "events", rows: [row] };
        } else {
          m = decodeRunnerMessage(data);
          if (peer.incoming && m.op !== "inspected")
            throw Error("event transfer already active");
        }
        peer.seen = Date.now();
        if (!peer.id) {
          if (m.op !== "identify" || !peer.nonce)
            throw Error("expected identity");
          const pk = createPublicKey(m.publicKey);
          if (
            pk.asymmetricKeyType !== "ed25519" ||
            !verify(
              null,
              proof(peer.nonce),
              pk,
              Buffer.from(m.signature, "base64"),
            )
          )
            throw Error("invalid proof");
          peer.nonce = null;
          peer.publicKey = pk.export({ type: "spki", format: "pem" });
          const known = store.runners
            .list()
            .find((r) => r.publicKey === peer.publicKey);
          const issue = versionIssue(m.protocolVersion, "runner");
          if (issue) {
            if (known && !live.has(known.id))
              store.runners.put(known.id, {
                ...known,
                compatibilityIssue: issue,
              });
            socket.close(4002, issue);
            return;
          }
          peer.projectPaths =
            m.features?.includes(projectPathsFeature) === true;
          peer.agents = m.features?.includes(agentFeature) === true;
          peer.sessionSettings =
            m.features?.includes(sessionSettingsFeature) === true;
          peer.parts =
            m.protocolVersion === undefined ||
            m.features?.includes(replayFeature);
          if (known) {
            admit(peer, known);
            return;
          }
          if (m.runner) throw Error("unknown runner identity");
          if (codes.size >= maxPendingPairs)
            throw Error("too many pending pairing requests");
          peer.name = String(m.name ?? "runner").slice(0, 128);
          peer.code = randomBytes(6).toString("hex");
          peer.expires = Date.now() + 300000;
          codes.set(peer.code, peer);
          send(peer, { op: "pair", code: peer.code, expires: peer.expires });
          return;
        }
        if (live.get(peer.id) !== peer) throw Error("connection superseded");
        stamp(peer);
        if (m.op === "eventStart") {
          if (!peer.parts || m.seq !== store.sequence(peer.id) + 1)
            throw Error("unexpected event sequence");
          peer.incoming = new IncomingEvent(m.seq, m.bytes);
          send(peer, { op: "eventContinue" });
          return;
        }
        if (m.op === "events") {
          store.transaction(() => {
            let cursor = store.sequence(peer.id);
            for (const row of m.rows) {
              if (row.seq <= cursor) continue;
              if (row.seq !== cursor + 1) throw Error("missing event");
              control.ingest(peer.id, row);
              cursor = row.seq;
              if (row.event.type === "receipt")
                peer.sent.delete(row.event.command);
            }
          });
          send(peer, { op: "ack", seq: store.sequence(peer.id) });
        } else if (m.op === "ready") {
          if (peer.ready || peer.inspect) throw Error("unexpected ready");
          const runner = store.runners.get(peer.id);
          runner.harnesses = m.harnesses;
          store.runners.put(peer.id, runner);
          const ids = control.unresolved(peer.id).map((c) => c.id);
          if (ids.length) {
            peer.inspect = ids;
            send(peer, { op: "inspect", ids });
          } else peer.ready = true;
        } else if (m.op === "inspected") {
          if (
            !peer.inspect ||
            !Array.isArray(m.outcomes) ||
            m.outcomes.length !== peer.inspect.length ||
            m.outcomes.some((o, i) => o.id !== peer.inspect[i])
          )
            throw Error("unexpected delivery report");
          control.reconcile(peer.id, m.outcomes, peer.sent);
          peer.inspect = null;
          peer.ready = true;
        } else throw Error("unknown runner message");
        tick(peer);
      } catch (e) {
        console.error("runner connection:", e.message);
        socket.close(1008, "protocol error");
      }
    });
  });
  tick();
  const timer = setInterval(() => {
    tick();
    for (const socket of ws.clients) {
      const peer = socket.arthegallPeer;
      if (!peer) continue;
      const age = Date.now() - peer.seen;
      if (
        age > 45000 ||
        (!peer.id && Date.now() - peer.created > 300000) ||
        (peer.code && !peer.id && Date.now() > peer.expires)
      )
        socket.terminate();
      else if (age >= 15000 && Date.now() - (peer.lastPing ?? 0) >= 15000) {
        peer.lastPing = Date.now();
        socket.ping();
      }
    }
  }, 1000);
  const digest = (token) => createHash("sha256").update(token).digest("hex");
  const deviceByToken = store.db.prepare(
    "SELECT id FROM operator_devices WHERE digest=?",
  );
  const socketPath = join(dir, "admin.sock");
  let existingSocket;
  try {
    existingSocket = lstatSync(socketPath);
  } catch (e) {
    if (e.code !== "ENOENT") throw e;
  }
  if (existingSocket) {
    if (!existingSocket.isSocket())
      throw Error("admin socket path is occupied by a file");
    rmSync(socketPath);
  }
  async function operator(req, res, deviceDigest) {
    res.setHeader("Content-Type", "application/json");
    res.setHeader("Cache-Control", "no-store");
    try {
      const chunks = [];
      let totalBytes = 0;
      for await (const chunk of req) {
        const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        totalBytes += buf.length;
        if (totalBytes > 1024 * 1024) throw Error("request too large");
        chunks.push(buf);
      }
      if (deviceDigest && !deviceByToken.get(deviceDigest)) {
        res.writeHead(401).end();
        return;
      }
      const parsed = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed))
        throw Error("expected a JSON object");
      const { op, ...a } = parsed;
      if (deviceDigest && typeof op === "string" && op.startsWith("operator-device-")) {
        res.writeHead(403).end();
        return;
      }
      let result;
      if (op === "operator-device-list") {
        result = store.db
          .prepare("SELECT id,name FROM operator_devices ORDER BY rowid")
          .all();
      } else if (op === "operator-device-add") {
        if (typeof a.name !== "string" || !a.name.trim() || a.name.length > 128)
          throw Error("Enter a device name of up to 128 characters.");
        const id = randomUUID(),
          token = randomBytes(32).toString("base64url");
        const server = store.db
          .prepare("SELECT id FROM operator_host")
          .get().id;
        const fingerprint = new X509Certificate(certificate).fingerprint256
          .replaceAll(":", "")
          .toLowerCase();
        store.db
          .prepare("INSERT INTO operator_devices(id,name,digest) VALUES(?,?,?)")
          .run(id, a.name.trim(), digest(token));
        result = { id, server, name: a.name.trim(), token, fingerprint };
      } else if (op === "operator-device-revoke") {
        store.db.prepare("DELETE FROM operator_devices WHERE id=?").run(a.id);
        result = { id: a.id };
      } else if (op === "pair") {
        const peer = codes.get(a.code);
        if (!peer || peer.expires < Date.now() || peer.socket.readyState !== 1)
          throw Error("unknown or expired code");
        codes.delete(a.code);
        const id = randomUUID();
        const r =
          store.runners.list().find((r) => r.publicKey === peer.publicKey) ??
          store.runners.put(id, {
            id,
            name: peer.name,
            publicKey: peer.publicKey,
            harnesses: [],
          });
        admit(peer, r);
        result = { id: r.id, name: r.name };
      } else if (op === "runners")
        result = store.runners.list().map(({ publicKey, ...r }) => {
          const peer = live.get(r.id);
          return {
            ...r,
            online: !!peer,
            connectionState: peer
              ? peer.ready
                ? "ready"
                : "catching_up"
              : r.compatibilityIssue
                ? "incompatible"
                : "offline",
          };
        });
      else if (op === "project-list") result = store.projects.list();
      else if (op === "agent-list")
        result = store.agents.list().map(({ prompt, ...summary }) => summary);
      else if (op === "agent-show") result = store.agents.require(a.id);
      else if (op === "assignment-list") result = control.assignments.list(a);
      else if (op === "assignment-inspect")
        result = control.assignments.inspect(a.id);
      else if (op === "session-show") {
        const s = control.session(a.id);
        result =
          s.closing && s.state !== "ended"
            ? { ...s, activity: s.state, state: "ending" }
            : s;
      } else if (op === "sessions" || op === "agent-sessions")
        result = store.sessions
          .list()
          .filter((s) => a.project === undefined || s.project === a.project)
          .filter((s) => a.agentId === undefined || s.agent?.id === a.agentId)
          .map((s) => {
            if (s.agent) {
              const { prompt, ...summary } = s.agent;
              s.agent = summary;
            }
            return s.closing && s.state !== "ended"
              ? { ...s, activity: s.state, state: "ending" }
              : s;
          });
      else if (op === "schedule-list") result = control.scheduler.list();
      else if (op === "schedule-history")
        result = control.scheduler.history(a.id);
      else if (op === "commands")
        result = a.session
          ? store.sessionCommands(a.session)
          : store.commands.list();
      else if (op === "history") {
        control.session(a.session);
        result = store.history(a.session, a.after ?? 0);
      } else if (
        op === "submit" ||
        op === "submit-assignment-launch" ||
        op === "submit-configured-launch" ||
        op === "submit-agent-launch"
      ) {
        const { action, ...args } = a;
        if (!args.commandId) throw Error("submit requires a command ID");
        result = control.action(action, args);
      } else result = control.action(op, a);
      const isReadOnly = readOnlyOps.has(op);
      if (!isReadOnly) control.scheduler.advance(Date.now());
      res.end(JSON.stringify(result));
      if (!isReadOnly) {
        for (const peer of live.values()) pump(peer);
      }
    } catch (e) {
      res.statusCode = 400;
      res.end(JSON.stringify({ error: e.message }));
    }
  }
  const admin = http.createServer((req, res) => operator(req, res));
  tls.on("request", (req, res) => {
    if (req.url !== "/operator" || req.method !== "POST") {
      res.writeHead(404).end();
      return;
    }
    const token = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(
      req.headers.authorization ?? "",
    )?.[1];
    const deviceDigest = token && digest(token);
    if (!deviceDigest || !deviceByToken.get(deviceDigest)) {
      res
        .writeHead(401, {
          "Cache-Control": "no-store",
          "WWW-Authenticate": "Bearer",
        })
        .end();
      return;
    }
    return operator(req, res, deviceDigest);
  });
  admin.listen(socketPath, () => chmodSync(socketPath, 0o600));
  tls.listen(Number(opt.port ?? 7843), opt.listen ?? "127.0.0.1", () =>
    console.log("Runner listener", tls.address(), "certificate", cert),
  );
  const close = () => {
    if (closed) return;
    closed = true;
    clearInterval(timer);
    for (const peer of live.values()) stamp(peer, true);
    for (const s of ws.clients) s.terminate();
    tls.close();
    tls.closeAllConnections?.();
    admin.close();
    admin.closeAllConnections?.();
    store.db.close();
    lock.close();
  };
  process.once("SIGTERM", close);
  process.once("SIGINT", close);
}
