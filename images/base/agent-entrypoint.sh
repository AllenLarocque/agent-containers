#!/bin/bash
# The container's main process (compose `command`). Order matters: NOTHING that talks to the network
# starts before the firewall is up. If the firewall fails, the container exits (it stays closed).
# Until the firewall is up, every program is named by its full path (the first line too, so no `env bash`): PATH
# starts with an npm folder the agent can write to, and what it leaves there survives a container restart.
set -uo pipefail
/usr/bin/sudo /usr/local/bin/init-firewall.sh || { echo "[agent-entrypoint] firewall setup FAILED: exiting, nothing started"; exit 1; }
/usr/local/bin/agent-init.sh
# The job server starts BEFORE T3: T3 records every descendant of a Claude/Codex CLI and kills them when a
# session idles (t3code#51474). Jobs are windows of this server, so T3 never sees them. See agent-job.
/usr/local/bin/agent-job server || echo "[agent-entrypoint] WARN job server did not start"
/usr/local/bin/agent-t3 start
# RStudio Server only where the owner enabled it: the same read-only switch the firewall read.
if [ "$(cat /etc/firewall/rstudio 2>/dev/null)" = RSTUDIO=1 ]; then
  /usr/local/bin/agent-rstudio start
fi
# Keep-alive, and the job server's restarter. Jobs end when the container stops. No `trap ... TERM` here:
# bash would only run it after the foreground `sleep` returns, delaying `docker stop` by up to 30 s. With no
# trap the kernel's default action ends this shell at once, as it did `sleep infinity`.
while :; do sleep 30; /usr/local/bin/agent-job server >/dev/null 2>&1 || true; done
