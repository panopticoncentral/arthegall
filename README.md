# Arthegall

Arthegall runs coding sessions on machines you own. A background control plane queues work, and a runner on each machine drives the installed Codex or Claude Code harness. The operator can follow conversation and tool activity, answer approvals, queue follow-ups, steer an active turn, interrupt a turn, and end a session.

## Mac app

Run Arthegall on the control-plane Mac under the account that owns the service, or connect from another Mac over the LAN or tailnet. Local connections use the private operator socket. Remote connections use authenticated HTTPS. Runners can stay on other machines.

Install Xcode and Node.js 24.13 or later (with npm). Open `mac/Arthegall.xcodeproj`, select the **Arthegall** scheme and **My Mac**, and press **⌘R**. If a service dependency is missing, the build runs `npm ci` in the repository root.

To build **Arthegall.app** in `dist` from the command line, run

```sh
npm run build:mac
```

The app requires macOS 14 or later and includes both JavaScript services and their dependencies. Starting services from the app uses the locally installed Node executable. A new control plane also needs OpenSSL with `req -addext`, or a certificate and key supplied in Setup.

1. In **Setup**, choose the control-plane state directory. The default is `~/.arthegall/control`. For an existing running service, choose **Save settings and connect**. For a new or stopped installation, choose **Start control plane**. Set the listen address, port, and TLS hostname before the first start if remote runners will connect.
2. For a local runner, install and sign in to your coding harness. Choose **Start local runner**, then **Pair local runner** when the code appears. For a remote runner, enter its code under **Runners → Pair runner**. Runner status shows when replay has finished and the runner is ready.
3. Under **Projects**, add the runner and its working directories. Under **Agents**, add a name and standing instructions or import the instructions from a UTF-8 file.
4. Use **Sessions → Launch session** for a conversation, or **Assignments → Create assignment** for work that can span conversations. Select a session to follow activity. Use its current turn and pending requests to steer, interrupt, approve, or deny. **Commands** shows queued work and delivery outcomes.
5. Use **Schedules** to schedule a launch or follow-up, preview upcoming occurrences, and inspect occurrence history. Assignment completion and withdrawal also close linked sessions and cancel future work for that assignment.

Choose a record to prefill its actions. Reference fields accept an ID or a choice from the control plane. A session launch can also target a runner directory directly. Launch forms include model, effort and harness-specific permissions. Session activity merges streaming deltas and updates tool calls in place, with inline approval buttons and a follow-up/steering composer. History supports a starting sequence and continuous updates without resetting when pausing Follow. If a reply is lost, **Retry saved request** resends the original request ID and arguments, or **Discard…** clears a stuck request after confirmation.

Quitting the app leaves services running in the current macOS login session. **Stop** in Setup unloads a service started by the app. To switch an existing installation to app-managed services, stop its previous service owner and select the same state directories before starting. Keep the runner directory on its original machine to preserve its identity and native session references.

## Connect from another Mac

1. On the control-plane Mac, open **Setup → This Mac**. The default **Listen address** is loopback. To keep a local runner connected on loopback while accepting LAN or tailnet connections, use `0.0.0.0` (all IPv4 interfaces). To restrict listening to one interface, enter its LAN or Tailscale IP and point runners at a reachable address covered by the server certificate. Stop the running control plane before editing its settings, then start it with the new settings. If a service manager owns it, update and restart that service.
2. Expand **Remote Mac access**, enter a name for the client and the HTTPS URL it can reach, then choose **Export connection file…**. For example, use `https://control.local:7843` on the LAN or `https://control.example-tailnet.ts.net:7843` on the tailnet. Use the configured port. The host firewall and any tailnet access policy must allow that client to reach the listener.
3. Transfer the file privately. On the other Mac, open **Arthegall → Setup → Remote server → Import connection file…**, select it, and click **Connect**. The client only needs the app. It remembers the connection and can manage runners, sessions, approvals, projects, agents, assignments and schedules. Starting and stopping the host services and managing access remain available on the control-plane Mac.

Each file grants full operator access and pins the control plane’s TLS certificate. Export one file per client so you can revoke its access individually under **Remote Mac access**. To switch between LAN and tailnet routes to the same server, edit **Server address** and click **Connect**. After replacing the server certificate, revoke the old profiles and export new ones.

## Projects, agents and assignments

The primary directory is the session’s working directory. Each session keeps its own conversation and a snapshot of all launch paths. The runner checks the directories when it launches the session. Codex receives the workspace roots and Claude receives the additional directories through `--add-dir`.

**Projects** lists active and archived projects. Select a project to edit its name and directories or archive it.

Adding the same normalized primary path on the same runner returns its existing project, restoring it if archived. The saved name and additional paths are preserved. Paths are normalized lexically on the control plane, so symlink aliases can identify distinct projects. Additional directories can belong to multiple projects.

Edits apply to future sessions, including sessions created by future schedule occurrences. Archiving blocks new launches. Existing sessions and queued launches keep their saved paths. While the project is archived, scheduled launch attempts record a failed occurrence. Adding the project again allows later occurrences to run.

A named agent supplies standing instructions. Active names are unique ignoring case. Editing the name or prompt advances its revision. Each session saves a snapshot of the agent when the control plane accepts the launch. Queued launches, follow-ups and resumed sessions use that snapshot. A scheduled launch uses the revision current when each occurrence creates its session. If the agent is archived, the occurrence records a failure and later occurrences can run after restoration.

An assignment gives a named agent responsibility for an outcome in a project. Creating it saves the instructions verbatim and queues the first session. Select an assignment to see its instructions, progress and linked sessions. Filter by project, agent or both. Finishing a turn leaves the assignment open. To continue the same conversation, send a follow-up. To start a fresh conversation with the original instructions and agent, select the assignment when launching or scheduling a new session in that project.

Complete an assignment when its outcome has been delivered. Withdraw it to remove it from the list. Both actions cancel future assigned work and request that the linked sessions end. Completed assignments remain in the list. A withdrawn assignment’s history remains available through **Inspect by ID**.

## Session settings

Choose session settings when launching a session, creating an assignment, or scheduling a launch. Each session keeps its settings across follow-ups and runner restarts. A scheduled launch applies its settings to each new session.

| Option | Harness | Values and behavior |
|---|---|---|
| Model | Both | Model identifier accepted by the installed harness. Claude also accepts aliases such as `sonnet`. Omitting it uses the harness default. |
| Effort | Both | Use a level supported by the selected model. Codex receives the level on each turn. Claude accepts `low`, `medium`, `high`, `xhigh`, or `max`. Omitting it uses the harness default. |
| Approval policy | Codex | When to request approval. Choose `untrusted`, `on-request` (default), or `never`. The session uses the workspace-write sandbox. |
| Approval reviewer | Codex | Route requests to the operator with `user` (default) or to Codex automatic review with `auto_review`. |
| Permission mode | Claude | Choose `manual`, `acceptEdits`, `plan`, `auto`, `dontAsk`, or `bypassPermissions`. Omitting it uses the harness configuration. |
| Permission prompts | Claude | `host` (default) routes outstanding requests to the operator. `none` denies actions that would prompt. |

Model availability and managed permissions depend on the runner's harness. Configured launches wait for a runner with session settings support. Other sessions can continue while they wait.

Steer sends an instruction to the selected active turn. Codex accepts it through its App Server. Claude picks it up after a tool returns or as the turn finishes. If the turn ends before delivery, the command reports failure. Send a follow-up to queue a new turn. Stop interrupts the selected turn and retains the queue. End closes the session and cancels queued work.

## Schedules

Schedule a follow-up for work that needs an existing conversation, or a launch for a fresh conversation each time. For a one-off, enter a delay such as `5m` or a future ISO timestamp with an explicit offset. Recurring schedules accept a 24-hour local time and a day selection such as `weekdays` or `mon,wed`. The app defaults to the Mac’s time zone and shows the next three occurrences with their offsets. A repeated local time runs once at the earlier instant. A time in a spring-forward gap moves forward by the size of the gap.

For recurring schedules, **latest** is the default. If several checks become due before the runner can take them, the latest one waits and older unstarted checks appear as skipped. With **backfill**, each due time is retained and released oldest first. Each prompt includes its scheduled date, time, and zone. A delayed one-off remains pending. The control plane checks due times on startup, on reconnect, and on a one-second timer while serving.

Schedule history links each occurrence to its command and session as soon as it enters the queue. The `commandStatus` field shows delivery status, and `status` tracks the occurrence through the harness turn. An uncertain delivery waits for reconciliation. If a delivered turn ends without a verifiable result, history shows `unconfirmed`. Select the linked session to inspect its activity and output.

Editing replaces the future timing rule and retains the zone and recurring missed-work policy unless overridden. Each occurrence already due keeps its original policy, including reports waiting for backfill. Canceling a schedule withdraws locally queued occurrences and preserves history. Work already dispatched follows normal runner recovery. Ending a session also cancels schedules that send follow-ups to it. A recurring launch schedule survives the end of an individual session it created.

## Headless services and remote runners

The Mac app replaces the `arthegall` operator executable. Existing installations can keep their state directories. If the control plane was previously started with `arthegall serve`, start it from Setup or change the service manager’s executable to `arthegall-control` and remove the `serve` argument. Its directory, listener and TLS options are the same. The runner executable remains `arthegall-runner`. Each headless service runs on macOS or Linux with Node.js 24.13 or later.

Build the installation archives on a development machine from the repository root.

```sh
npm ci
mkdir -p dist
npm pack --workspaces --pack-destination dist
```

Copy the shared archive and the appropriate program archive to each host. From the directory holding those files, run the command for that host. These examples use a user-owned npm prefix. npm resolves the pinned package dependencies during installation.

**Control-plane host**

```sh
npm install --global --prefix "$HOME/.local" ./arthegall-shared-*.tgz ./arthegall-control-plane-*.tgz
export PATH="$HOME/.local/bin:$PATH"
```

**Runner host**

```sh
npm install --global --prefix "$HOME/.local" ./arthegall-shared-*.tgz ./arthegall-runner-*.tgz
export PATH="$HOME/.local/bin:$PATH"
```

For a remote runner, configure the control plane’s listen address and TLS hostname in Setup before its first start, or supply an existing certificate and key. Transfer the **public certificate** to the runner through a trusted channel. Start the runner on its host, then enter the displayed code under **Runners → Pair runner**.

```sh
arthegall-runner --name workstation --url wss://control.example.net:7843/runner --ca /path/to/server.crt
```

A publicly trusted server certificate can use the default trust store. On subsequent starts the runner reads its URL, certificate and identity from its saved state. To rotate an expired server certificate or move the control plane URL without losing the runner's identity, restart the runner once with `--update-ca /path/to/new.crt` (or `--use-system-ca`) and/or `--update-url wss://new-host:7843/runner`. The default directories are `~/.arthegall/control` and `~/.arthegall/runner`. Both services accept `--dir` and their respective `ARTHEGALL_CONTROL_DIR` or `ARTHEGALL_RUNNER_DIR` environment variables.

## Validation

On a Mac with an unlocked graphical session, run the native integration and UI tests from the shared **Arthegall** Xcode scheme. macOS may request authentication to enable UI automation. Both suites use temporary state directories and a synthetic harness. The integration suite exercises the operator actions, restarts the services, and reopens the application. The UI suite drives Setup, pairing, project and agent creation, session launch, a follow-up, and request recovery.

```sh
xcodebuild -project mac/Arthegall.xcodeproj -scheme Arthegall -destination 'platform=macOS' -parallel-testing-enabled NO test
```

Run the backend suite from the repository root.

```sh
npm test
```

The transport test installs the two programs into separate temporary prefixes, pairs them over TLS, and verifies replay after a control-plane outage using a synthetic Claude executable. Real-harness testing on macOS also exercised two-turn conversations, approval handling, runner death during work, control-plane restart, cancellation, named interruption, and ending a session while offline.

See [Runner and control-plane protocol](docs/protocol.md) for the ownership model, reconnect sequence, and recovery limits.
