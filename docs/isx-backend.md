# isx runtime backend

isx is an experimental backend in which Firstmate runs inside an [incus-spawn](https://isx.run) (isx) coordinator instance and every ship or scout task is a separate isx instance with a delegated headless agent.
Firstmate drives isx only through the coordinator's `isx mcp` tools, so nothing is typed into a terminal and no task worktree exists on the coordinator.
[`bin/fm-isx-broker.mjs`](../bin/fm-isx-broker.mjs) owns the shared MCP session, [`bin/fm-isx-mcp.sh`](../bin/fm-isx-mcp.sh) owns the call CLI and the broker's start and stop, and [`bin/backends/isx.sh`](../bin/backends/isx.sh) owns the backend primitives built on them.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared selection and metadata semantics.

## Setup

Pick isx when Firstmate should run in a disposable coordinator instance and each worker should get its own disposable instance, with the coordinator reaching the host only through isx.
isx delegates to the `claude`, `codex`, `pi`, `opencode`, and `agy` harnesses, mapped to isx's `claude`, `codex`, `pi`, `opencode`, and `antigravity` agents; every other harness, and a raw launch command, is refused at spawn.

The coordinator follows isx's own ["A coordinator in an instance"](https://github.com/Sanne/incus-spawn/blob/main/docs/MCP.md#a-coordinator-in-an-instance) steps, which the operator runs on the host, never an agent:

1. Build a crew template that has the agents the tasks will use, a clone of each project, and, for pushed delivery, the forge credentials its workers push and open pull requests with.
2. Build a coordinator template whose `coordinator.control-over` lists the crew template.
3. Run `isx mcp setup` and approve the crew template in `~/.config/incus-spawn/mcp.yaml`'s `templates`.
   A coordinator controls only the templates named in both lists.
4. Branch the coordinator with `isx branch <name> --from <coordinator template>`, or `isx branch --mcp-client` for a template that is not a coordinator by default.

Install Firstmate in the coordinator as usual; its home and project clones live there.
The adapter needs `node` and `jq` in the coordinator, and reads the coordinator's rotating instance secret from `/run/isx/instance-secret` on every request.

### The shared session

isx serves one MCP session per coordinator instance, and a new `initialize` from the instance ends the previous session together with every call still running on it.
One session carries any number of concurrent calls, so Firstmate keeps a single broker process per coordinator that holds the session, and every isx call from every Firstmate home in the instance rides it concurrently.
The broker starts on the first call and whenever the watcher finds it down, under a start lock so concurrent callers start one; it stops after 30 idle minutes, and `bin/fm-isx-mcp.sh stop` stops it, signaling only the process its own directory records.
After a lost session or a broker crash the next call initializes again, which takes the coordinator's instances back.
A call whose answer was lost with its session is sent again only when it cannot act twice: a read-only or idempotent tool, or one carrying an idempotency key, as every spawn's `create_instance` and `delegate` do.
Any other lost call, such as an `exec`, fails saying it may have run, and its caller retries at its own level; a retried spawn replays its instance and task instead of duplicating them.

The coordinator's own agent cannot share that session.
isx registers its `isx` MCP server in the agent's own configuration and restores that entry on every coordinator start, and the agent's client initializes the server when it starts, which ends Firstmate's session; denying the agent's `mcp__isx__*` tools does not stop that connection.
While Firstmate supervises isx work, disable the agent's `isx` server for the coordinator project instead (in Claude Code, from `/mcp`).
If it still connects, the broker takes the session back at most twice a minute, and calls lost in between fail as described above.

Select isx with local `config/backend` containing `isx`, `FM_BACKEND=isx` for one launch, or `--backend isx` for one task.
isx is explicit-only and is never auto-detected.

### Crew templates (config/isx-templates)

Local, gitignored `config/isx-templates` names the isx template each project's crew instances are created from, and is required for every isx spawn:

```text
# <project|*> <template> [<directory>]
*        tpl-crew
api      tpl-java  ~/src/api
```

A row naming the project's clone directory under `projects/` wins over the `*` row.
The optional directory is the project's clone inside the crew instance, starting with `~/` or `/`, and defaults to `~/<project>`.
A spawn refuses when no row applies, when the template is not built or not approved, when it cannot delegate, or when it lacks the task's agent; the refusal names `mcp.yaml`, `coordinator.control-over`, and any scope note isx returns.
A `--model` or `--effort` is passed to isx's `delegate` when set; isx validates it against the template's agent.

## Task shape and metadata

Each task is one crew instance and one delegated isx task.
The instance is the task's worktree identity: the task record holds `worktree=isx:<instance>:<directory>`, never a local path, and `window=<instance>:<task id>` is the routing target.
The record also holds `isx_instance=`, `isx_task_id=`, and `isx_template=`.
Idempotency keys derived from the home and task id make a spawn re-run after a crash or restart reuse the instance and task it already made.

A spawn creates the instance, prepares its clone and the mirrored Firstmate paths, and delegates the launch brief with a short overlay telling the worker it runs in a crew instance, its launch directory is its isolated worktree, and Firstmate's scripts are not installed there.
A `local-only` ship starts from the coordinator's exact landing-branch commit, carried into the instance as a git bundle when origin lacks it; every other task starts from `--base-branch` or the instance clone's default branch.

## Status, steering, and reports

The task's status file, steering inbox, and task data directory exist at the same absolute paths inside the crew instance.
A mirror round is one `exec` that pushes new steering records into the instance, mirrors the worker's acknowledgements back, appends newly completed status lines to the coordinator's `state/<id>.status`, and copies a changed `data/<id>/report.md`.
The broker subscribes to isx's `isx/task_changed` notifications, so a task is mirrored only when it changed: on a notification such as a turn ending, while a steering record waits in its inbox, on its first round, and in a full sweep every 300 seconds (`FM_ISX_SWEEP_SECONDS`) or after a new session, which covers a missed notification.
The watcher wakes as soon as a task changes rather than at the end of its polling interval, and runs the due rounds concurrently, up to 8 at a time (`FM_ISX_SYNC_PARALLEL`).
Byte offsets and a report checksum in `state/<id>.isx-status-offset` and `state/<id>.isx-report-sum` keep the mirror exact across restarts; teardown runs one more round before its report gate.
The watcher, `bin/fm-crew-state.sh`, and `bin/fm-send.sh` therefore read and write the same records as for a local task.

A steer is recorded in the task's inbox as usual.
While the delegated task is running, the record waits in the instance inbox for the worker; once the turn has finished, the doorbell continues the task with isx's `send_message`, which keeps the same task id.
`bin/fm-control.sh <id> interrupt`, and an `Escape` or `C-c` key, call isx's `cancel_task`.

Busy and liveness come from isx's own task state: `running` reads busy, `finished` idle, `lost` dead, and a destroyed instance or unknown task missing.
`bin/fm-peek.sh` shows a one-line task state followed by the tail of the task's report or of the agent's error output.

## Delivery and landing

The project's existing delivery mode selects the path; there is no isx-specific delivery setting.

- **direct-PR**: the worker pushes its branch and opens the pull request from inside its instance with the crew template's forge account, and the done gate requires the instance head to be on a remote.
- **local-only**: the done gate fetches the worker's branch from the instance as a git bundle into the coordinator's project clone as `refs/heads/<branch>`, refusing anything but a fast-forward, and pins its head; [`bin/fm-merge-local.sh`](../bin/fm-merge-local.sh) then lands it unchanged.

A `no-mistakes` ship and an external-review forge are refused at spawn.

Teardown never destroys an instance holding unlanded work.
A ship's instance with uncommitted, untracked, or stashed changes, or with a HEAD or any local branch whose commit is neither on one of the instance clone's remotes nor contained in the coordinator project's landing branch or remotes, refuses cleanup until the work lands or the captain explicitly authorizes discarding it with `--force`.
Cleanup cancels the delegated task, proves the work landed again, and then destroys the instance; a `local-only` ship's imported branch is deleted when it has been merged.

## Active limits

- No live isx verification has been run; the portable suite drives a mocked `isx mcp` server.
- No secondmates, no `relaunch`, and no `exit`: the agent's lifecycle belongs to isx, so `bin/fm-control.sh` refuses those verbs.
- No no-mistakes pipeline inside crew instances.
- Raw launch commands, worker account pins, `config/claude-permission-mode`, `config/codex-approval-mode`, `config/launch-env-allowlist`, and `config/crew-exclude-tools` are refused, because the crew template owns the agent's account, environment, and full-access mode.
- The mirror moves at most 64 KiB of status per task per round, does not mirror a report over 180000 bytes, and may repeat one status line after a crash between appending it and recording the new offset.
- A status line a worker writes while its turn keeps running reaches the coordinator at the next full sweep, up to 300 seconds later; one written before the turn ends arrives with that turn's notification.
- A home that also has push-capable workers, such as Herdr panes, waits on those events and picks up isx changes at its next polling cycle.
- The coordinator's own agent must keep its `isx` MCP server disabled, as [The shared session](#the-shared-session) explains.
- A `local-only` base carried as a bundle must fit isx's 4 MiB request limit.
- A `local-only` landing needs the coordinator's project clone to hold every commit the worker's branch builds on; a branch based on commits the coordinator lacks is refused.
- isx's own limits in `mcp.yaml` bound how many tasks run at once: `max-instances` caps crew instances and `max-concurrent-tasks` caps delegated agents, and raising them is the host operator's decision.

## Regression entry points

- [`tests/fm-backend-isx.test.sh`](../tests/fm-backend-isx.test.sh) runs the real broker against [`tests/isx-fake-bridge.mjs`](../tests/isx-fake-bridge.mjs), a fake of the isx proxy's MCP bridge, and covers spawn, idempotent replay after a failed or lost spawn and after a broker crash, the refusals, liveness, status and report mirroring, steering, interrupt, teardown refusal before a local-only landing, overlapping calls from several tasks on one session, notification-driven mirroring, and a session lost mid-call.
- [`verification/runtime-backends.md`](verification/runtime-backends.md#isx) records the verification status.
