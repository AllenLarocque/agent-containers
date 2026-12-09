#!/usr/bin/env bash
# Tests for agent-job (docs/superpowers/plans/2026-12-09-agent-job.md). Runs inside the image
# (/usr/local/bin/agent-job) and locally from the repo. Own tmux socket and folder per run.
# Locally, from inside a T3/Claude session, set AGENT_JOB_TEST_ANY_PARENT=1 (the server refuses to
# start below such a process, which is the point of case 3).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
JOB="$(command -v agent-job || true)"; [ -n "$JOB" ] || JOB="$ROOT/images/base/agent-job.sh"
fail=0
ok(){ echo "OK:   $*"; }
bad(){ echo "FAIL: $*"; [ -z "${GITHUB_ACTIONS:-}" ] || echo "::error title=agent-job test::FAIL: $*"; fail=1; }
is(){ local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }

export AGENT_JOB_SOCKET="test-$$"
T="$(mktemp -d)"; export AGENT_JOB_DIR="$T/jobs"
cleanup(){ tmux -L "$AGENT_JOB_SOCKET" kill-server 2>/dev/null; rm -f "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$AGENT_JOB_SOCKET"; rm -rf "${T:?}"; }   # only the server this run started; tmux can leave its socket file
trap cleanup EXIT
J(){ "$JOB" "$@"; }
get(){ J status "$1" 2>/dev/null | sed -n "s/^$2=//p" | head -n 1; }   # one key of `agent-job status`
waitfor(){ # job, key, want, [tries]: poll status until key=want
  local i; for ((i = 0; i < ${4:-100}; i++)); do [ "$(get "$1" "$2")" = "$3" ] && return 0; sleep 0.1; done; return 1
}
pgid_of(){ local s; s=$(<"/proc/$1/stat"); s=${s##*) }; set -- $s; echo "$3"; }

# 1. No server: start refuses (exit 3, says restart) and does not create one.
out=$(J start early -- sleep 1 2>&1); rc=$?
[ "$rc" = 3 ] && grep -q 'restart' <<<"$out" && ok "start without a server: exit 3, mentions restart" || bad "start without a server (rc=$rc: $out)"
tmux -L "$AGENT_JOB_SOCKET" has-session 2>/dev/null && bad "start created a server" || ok "start did not create a server"

# 2. server starts one; the second call is silent and exit 0. JOBVAR_SRV is for case 9.
out=$(JOBVAR_SRV=srv J server 2>&1); rc=$?
[ "$rc" = 0 ] && grep -q 'job server started' <<<"$out" && ok "server starts" || bad "server start (rc=$rc: $out)"
out=$(J server 2>&1); rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "second server call: silent, exit 0" || bad "second server call (rc=$rc: $out)"

# 3. server refuses below an ancestor that looks like `t3 serve`. The ancestor is fake (argv0 t3, an
# argument serve), so this runs anywhere, with or without the test bypass in the caller's environment.
tmux -L "$AGENT_JOB_SOCKET" kill-server
out=$(env -u AGENT_JOB_TEST_ANY_PARENT bash -c 'exec -a t3 bash -c "\"\$0\" server; echo rc=\$?" "$1" serve' t3 "$JOB" 2>&1)
{ grep -q 'rc=3' <<<"$out" && grep -q 'refusing' <<<"$out"; } && ok "server refuses below t3 serve" || bad "server below t3 serve ($out)"
tmux -L "$AGENT_JOB_SOCKET" has-session 2>/dev/null && bad "refused server was started anyway" || ok "refusal started nothing"
JOBVAR_SRV=srv J server >/dev/null 2>&1; is "server back up for the next cases" tmux -L "$AGENT_JOB_SOCKET" has-session -t =jobs

# 4. Bad names.
n65=$(printf 'a%.0s' $(seq 1 65))
for bn in ../x -x "" "$n65" "a b"; do
  out=$(J start "$bn" -- true 2>&1); rc=$?
  [ "$rc" = 2 ] && ok "bad name refused: '${bn:0:12}'" || bad "bad name accepted: '$bn' (rc=$rc: $out)"
done

# 5. A job that prints and exits 3.
J start quick -- bash -c 'echo hello-out; echo hello-err >&2; exit 3' >/dev/null
waitfor quick state exited && ok "quick: exited" || bad "quick state: $(get quick state)"
[ "$(get quick exit)" = 3 ] && ok "quick: exit=3" || bad "quick exit: $(get quick exit)"
J log quick | grep -q hello-out && J log quick | grep -q hello-err && ok "quick: log has stdout and stderr" || bad "quick log"
[ -n "$(get quick wall_seconds)" ] && [ -n "$(get quick started)" ] && ok "quick: wall_seconds and started set" || bad "quick times"
J list | grep -q '^quick ' && ok "list shows it" || bad "list"

# 6. Duplicate name, rm, reuse; rm of a running job.
out=$(J start quick -- true 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'agent-job rm quick' <<<"$out" && ok "duplicate name refused" || bad "duplicate (rc=$rc: $out)"
J rm quick >/dev/null && J start quick -- true >/dev/null && ok "rm, then the name is reusable" || bad "rm and reuse"
J start long -- sleep 300 >/dev/null
waitfor long state running && ok "long: running" || bad "long state: $(get long state)"
out=$(J rm long 2>&1); rc=$?
[ "$rc" = 1 ] && ok "rm of a running job refused" || bad "rm running (rc=$rc: $out)"

# 7. stop with TERM. The job is its own process group leader (pgid = pid).
lpid=$(get long pid)
[ -n "$lpid" ] && [ "$(pgid_of "$lpid")" = "$lpid" ] && ok "job pgid == pid" || bad "job pgid (pid '$lpid')"
# Bash ignores INT and QUIT in background children; the job must get them back (SigIgn bits 2 and 3 clear).
ign=$(sed -n 's/^SigIgn:[[:space:]]*//p' "/proc/$lpid/status" 2>/dev/null)
[ -n "$ign" ] && (( (16#$ign & 0x6) == 0 )) && ok "job: INT and QUIT not ignored" || bad "job SigIgn '$ign'"
J stop long --grace 2 >/dev/null
[ "$(get long state)" = stopped ] && [ "$(get long signal)" = TERM ] && ok "stop: stopped, signal=TERM" || bad "stop: $(get long state) $(get long signal)"
kill -0 "$lpid" 2>/dev/null && bad "stopped job still alive" || ok "stopped job is gone"

# 8. A job that ignores TERM is killed after the grace time.
J start stubborn -- bash -c 'trap "" TERM; sleep 300' >/dev/null
waitfor stubborn state running
sleep 0.3   # let bash set its trap before TERM arrives
s=$(date +%s); J stop stubborn --grace 2 >/dev/null; e=$(( $(date +%s) - s ))
[ "$(get stubborn state)" = stopped ] && [ "$(get stubborn signal)" = KILL ] && ok "stubborn: KILL after grace (${e}s)" || bad "stubborn: $(get stubborn state) $(get stubborn signal)"

# 9. The job gets the server's environment, not the client's.
JOBVAR_CLI=cli J start envjob -- bash -c 'echo "srv=${JOBVAR_SRV:-} cli=${JOBVAR_CLI:-}"' >/dev/null
waitfor envjob state exited
[ "$(J log envjob)" = "srv=srv cli=" ] && ok "environment: server's, not client's" || bad "environment: $(J log envjob)"

# 10. --cwd.
mkdir "$T/wd"
J start cwdjob --cwd "$T/wd" -- pwd >/dev/null; waitfor cwdjob state exited
[ "$(J log cwdjob)" = "$(cd "$T/wd" && pwd -P)" ] && ok "--cwd honoured" || bad "--cwd: $(J log cwdjob)"
out=$(J start nocwd --cwd "$T/nope" -- true 2>&1); rc=$?
[ "$rc" = 2 ] && [ ! -e "$AGENT_JOB_DIR/nocwd.status" ] && ok "nonexistent cwd refused" || bad "cwd refusal (rc=$rc: $out)"

# 11. lost: a status file that says running for a process that is gone.
printf 'state=running\npid=999999\npid_start=1\nstarted=x\ncommand=x\n' >"$AGENT_JOB_DIR/ghost.status"
[ "$(get ghost state)" = lost ] && ok "dead pid is reported as lost" || bad "lost: $(get ghost state)"

# 12. Killing the pane stops the job and records it. The dotted name checks name handling too.
J start pane.job -- sleep 300 >/dev/null; waitfor pane.job state running
ppid=$(get pane.job pid); pane=$(get pane.job pane)
tmux -L "$AGENT_JOB_SOCKET" kill-pane -t "$pane"
waitfor pane.job state stopped 100 && ok "pane killed: recorded stopped" || bad "pane kill: $(get pane.job state)"
sleep 0.2; kill -0 "$ppid" 2>/dev/null && bad "job survived its pane" || ok "job ended with its pane"

# 13. The keep-alive loop of agent-entrypoint: TERM ends it at once (no trap, even inside `sleep`).
bash -c 'while :; do sleep 30; :; done' & lp=$!
sleep 0.3; sp=$(pgrep -P "$lp" | head -n 1)
s=$(date +%s%N); kill -TERM "$lp"; wait "$lp" 2>/dev/null; e=$(( ($(date +%s%N) - s) / 1000000 ))
[ -z "$sp" ] || kill "$sp" 2>/dev/null   # the orphaned sleep (docker stop ends it with the container)
[ "$e" -lt 1000 ] && ok "keep-alive loop ends on TERM in ${e} ms" || bad "keep-alive loop took ${e} ms"

exit "$fail"
