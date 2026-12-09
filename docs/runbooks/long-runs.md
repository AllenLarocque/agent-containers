# Runbook: long runs (`agent-job`)

**Why it exists.** T3 Code records every process that a Claude session starts, `setsid` or not. About two
minutes after the session goes idle, it kills them all. A model run or a download that needs an hour
would die with the turn that started it. (Upstream: pingdotgg/t3code#51474.)

**What it is.** `agent-job` is a small helper in every builder and research container. The container's
main process starts a private `tmux` server (tmux is a terminal multiplexer: it keeps programs running
without a screen) before T3 starts. Jobs run as windows of that server. They are not children of the
session, so T3 never sees them. The agent starts, reads and stops jobs. You can look at them.

Jobs end when the container stops or restarts. They are not meant to survive that.

## What the agent does

| Command | What it does |
|---|---|
| `agent-job start NAME [--cwd DIR] -- COMMAND ...` | Runs the command as a job. Output goes to a log. |
| `agent-job list` | One line per job: state, start time, exit or signal, seconds, command. |
| `agent-job status NAME` | The job's record: state, pid, times, exit code. |
| `agent-job log NAME [-n N] [-f]` | The last N lines (50 by default). `-f` follows until the job ends. |
| `agent-job stop NAME [--grace SECONDS]` | Asks the job to end (TERM), then forces it (KILL) after the grace time (30 s). |
| `agent-job rm NAME` | Forgets a finished job (and its log). Refuses a running one. |

Names are letters, digits, `.`, `_` and `-`, up to 64 characters, starting with a letter or digit. A name
can be used once until it is removed. Jobs and logs live in `/workspace/.agent-jobs` (it ignores itself
in git). Each job gets the container's environment, not the environment of the session that started it.

## What you do

To watch the jobs, read-only (no keystroke reaches a job):

```bash
docker exec -it -u agent <container> agent-job attach [NAME]
```

Leave with `Ctrl-b` then `d`. Everything else is `agent-job list`, `status` and `log` in a T3 terminal.

## States

| State | Meaning |
|---|---|
| `running` | The job is alive. |
| `exited` | It ended by itself. `exit=` is its exit code; `signal=` is set if it was killed by one. |
| `stopped` | It ended because of `agent-job stop` or because its window was closed. |
| `lost` | The record says running, but the process is gone: the container restarted, or the job server died. |

## Messages

| Message | What it means and what to do |
|---|---|
| `the job server is not running` | The server is down. The container's main process restarts it within 30 s. If it stays down, restart the container (`agent-up up <project>`), or from the host `docker exec -u agent <container> agent-job server`. |
| `refusing to start the job server below ...` | `agent-job server` was run from inside T3 or a Claude/Codex session. A server started there would be killed with every job at the next idle release. Run it from the host as above. |
| `job 'NAME' already exists` | Use another name, or `agent-job rm NAME` first. |
| `job 'NAME' is not running` | `stop` only works on a running job. |

## Limits

- Jobs end when the container stops. A job that must survive a restart needs its own resume logic.
- `stop` signals the job's process group. A program that moves its children to another group may leave
  them behind.
- The job starts with no keyboard (its input is empty) and ignores Ctrl-C. Use `stop`.
- The server is the first thing the container starts. If you ever see jobs disappear after an idle
  period, run `agent-job list`: `lost` with no restart in between means the server was killed; tell the
  agent so it can look at T3's log.
