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
| `agent-job stop NAME [--grace SECONDS]` | Asks the job to end. The job's wrapper sends TERM, then KILL after the grace time (30 s), and `stop` reports the result. Stopping the `stop` command does not cancel the request. |
| `agent-job rm NAME` | Forgets a finished job (and its log). Refuses a running one. |

Names are letters, digits, `.`, `_` and `-`, up to 64 characters, starting with a letter or digit. A name
can be used once until it is removed. Jobs and logs live in `/workspace/.agent-jobs` (in research containers: `.agent-jobs` in the research folder, so it survives `agent-up up`; it ignores itself in git). Each job gets the container's environment, not the environment of the session that started it.

## What you do

From the host, use `agent-up jobs`. It runs `agent-job` in the container for you. Only these five commands work:

```bash
agent-up jobs <project>                        # the list of jobs (same as: list)
agent-up jobs <project> status <name>          # one job's record
agent-up jobs <project> log <name> [-n 100]    # the last lines of its log
agent-up jobs <project> log <name> -f          # follow the log; needs a terminal; Ctrl-c leaves
agent-up jobs <project> attach [<name>]        # read-only tmux view; needs a terminal
agent-up jobs <project> stop <name> [--grace 60]
```

`attach` is read-only (no keystroke reaches a job). Leave with `Ctrl-b` then `d`.

If you see "this container's image has no agent-job yet", run `agent-up update <project>`.

Other ways to look, with no `agent-up`:

- Follow a log from the host: `tail -f ~/containers/<project>/.agent-jobs/<name>.log`
- Open the project folder in VS Code (WSL extension): `code ~/containers/<project>`, then open the log in `.agent-jobs`.
- For the research container, the folder is `_general/.agent-jobs` inside its research folder (`RESEARCH_DIR` in `~/.config/agent-containers/research/project.conf`).

The agent can also run `agent-job list`, `status` and `log` in a T3 terminal.

## States

| State | Meaning |
|---|---|
| `starting` | The job's wrapper has not launched it yet (a second or so). |
| `running` | The job, or something it left in its process group, is alive. The name stays taken until the wrapper has cleaned up the whole group. |
| `exited` | It ended by itself. `exit=` is its exit code; `signal=` is set if it was killed by one. |
| `stopped` | It ended because of `agent-job stop` or because its window was closed. |
| `lost` | The record says running, but the job's wrapper is gone and nothing recorded its end: the wrapper itself vanished (the container restarted, or something sent SIGKILL to everything). If only the job server dies, the wrappers get HUP, stop their jobs and record `stopped`. Restarting the server never revives jobs. |
| `failed` | The job never started (its folder was gone, or the wrapper did not start within 5 s; a late wrapper then does nothing). `status` shows `reason=`. |

## Messages

| Message | What it means and what to do |
|---|---|
| `the job server is not running` | The server is down. The container's main process restarts it within 30 s. If it stays down, restart the container (`agent-up up <project>`), or from the host `docker exec -u agent <container> agent-job server`. |
| `refusing to start the job server below ...` | `agent-job server` was run from inside T3 or a Claude/Codex session. A server started there would be killed with every job at the next idle release. Run it from the host as above. Do not work around this. |
| `job 'NAME' already exists` | Use another name, or `agent-job rm NAME` first. |
| `job 'NAME' is not running` | `stop` only works on a running job. |

## Limits

- Jobs end when the container stops or restarts, **without warning**: `docker stop` and a restart kill them without a TERM first, so a job cannot save its state at that moment. A job that must survive a restart needs its own resume logic.
- `exit=` and `signal=`: the shell cannot tell a job that exited with code 143 from one killed by TERM. `signal=` is recorded whenever the exit code is above 128, so read it with that in mind.
- `stop` signals the job's process group. A program that moves its children to another group may leave
  them behind.
- The job starts with no keyboard: its input is empty. Use `stop` to end it.
- The server is the first thing the container starts. If you ever see jobs disappear after an idle
  period, run `agent-job list`: `lost` with no restart in between means the server was killed; tell the
  agent so it can look at T3's log.

## More limits

- Logs grow without limit. A chatty job that runs 20 hours can fill the disk. Make big output go to files,
  not to stdout; check sizes with `agent-job list` (the log size column).
- The records are the jobs' only index. If the jobs folder is deleted (for example by `git clean -fdx`), the
  wrapper notices within a second or two and stops the job, rather than leave it running unseen.
- A `lost` job and its log stay until you remove them with `agent-job rm NAME`.
- Jobs do not see variables that were exported in the agent's own session; they get the container's
  environment. Pass what a job needs on its command line: `agent-job start x -- env VAR=1 Rscript run.R`.
- To check for `lost` jobs after a restart or an odd silence, ask the agent to run `agent-job list`.
- If a job's process cannot be killed even 30 s after KILL (it is stuck in the kernel), the record is written
  with `leftover=yes` and `status` says so. Look for the process with `ps`.
