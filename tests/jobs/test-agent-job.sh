#!/usr/bin/env bash
# Tests for agent-job (docs/superpowers/plans/2026-12-09-agent-job.md). Runs inside the image
# (/usr/local/bin/agent-job) and locally from the repo. Own tmux socket and folder per run.
# Locally, from inside a T3/Claude session, set AGENT_JOB_TEST_ONLY_ANY_PARENT=1 (the server refuses to
# start below such a process, which is the point of case 3).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
JOB="$(command -v agent-job || true)"; [ -n "$JOB" ] || JOB="$ROOT/images/base/agent-job.sh"
fail=0
ok(){ echo "OK:   $*"; }
bad(){ echo "FAIL: $*"; [ -z "${GITHUB_ACTIONS:-}" ] || echo "::error title=agent-job test::FAIL: $*"; fail=1; }
is(){ local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }

export AGENT_JOB_SOCKET="test-$$"
T="$(mktemp -d)"; export AGENT_JOB_DIR="$T/jobs"; mkdir "$T/tmp"   # $T/tmp: the jobs' launch gates (TMPDIR of the server)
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
out=$(TMPDIR="$T/tmp" JOBVAR_SRV=srv J server 2>&1); rc=$?
[ "$rc" = 0 ] && grep -q 'job server started' <<<"$out" && ok "server starts" || bad "server start (rc=$rc: $out)"
out=$(J server 2>&1); rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "second server call: silent, exit 0" || bad "second server call (rc=$rc: $out)"

# 3. server refuses below an ancestor that looks like `t3 serve`. The ancestor is fake (argv0 t3, an
# argument serve), so this runs anywhere, with or without the test bypass in the caller's environment.
tmux -L "$AGENT_JOB_SOCKET" kill-server
out=$(env -u AGENT_JOB_TEST_ONLY_ANY_PARENT bash -c 'exec -a t3 bash -c "\"\$0\" server; echo rc=\$?" "$1" serve' t3 "$JOB" 2>&1)
{ grep -q 'rc=3' <<<"$out" && grep -q 'refusing' <<<"$out"; } && ok "server refuses below t3 serve" || bad "server below t3 serve ($out)"
tmux -L "$AGENT_JOB_SOCKET" has-session 2>/dev/null && bad "refused server was started anyway" || ok "refusal started nothing"
TMPDIR="$T/tmp" JOBVAR_SRV=srv J server >/dev/null 2>&1; is "server back up for the next cases" tmux -L "$AGENT_JOB_SOCKET" has-session -t =jobs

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
s=$(date +%s%N); J stop stubborn --grace 2 >/dev/null; e=$(( ($(date +%s%N) - s) / 1000000 ))
[ "$(get stubborn state)" = stopped ] && [ "$(get stubborn signal)" = KILL ] && ok "stubborn: stopped, signal=KILL" || bad "stubborn: $(get stubborn state) $(get stubborn signal)"
[ "$e" -ge 2000 ] && [ "$e" -lt 7000 ] && ok "stubborn: KILL came after the grace time, not before or long after (${e} ms)" || bad "stubborn: stop took ${e} ms, want 2000..7000"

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
[ "$(get pane.job signal)" = TERM ] && ok "pane killed: signal=TERM" || bad "pane kill signal: '$(get pane.job signal)'"
sleep 0.2; kill -0 "$ppid" 2>/dev/null && bad "job survived its pane" || ok "job ended with its pane"

# 13. Review round 1: tmux must not see the command or the folder.
J start semi -- printf '%s|' a \; b >/dev/null; waitfor semi state exited
[ "$(J log semi)" = 'a|;|b|' ] && ok "an argument of exactly ';' reaches the job intact" || bad "';' argument: $(J log semi)"
mkdir "$T/w#{session_name}d"
J start fmtcwd --cwd "$T/w#{session_name}d" -- pwd >/dev/null; waitfor fmtcwd state exited
[ "$(J log fmtcwd)" = "$(cd "$T/w#{session_name}d" && pwd -P)" ] && ok "a folder with #{...} in its name is used literally" || bad "format cwd: $(J log fmtcwd)"

# 14. Two starts of one name at once: exactly one wins.
for i in 1 2 3 4 5; do ( J start race -- sleep 300 >/dev/null 2>&1; echo $? >"$T/race.$i" ) & done; wait
wins=$(cat "$T"/race.* | grep -c '^0$'); [ "$wins" = 1 ] && ok "concurrent start: exactly one wins" || bad "concurrent start: $wins winners"
waitfor race state running; J stop race --grace 1 >/dev/null

# 15. --grace and -n are decimal ("08" is 8, not an octal error); absurd values are refused before anything is sent.
J start g8 -- sleep 300 >/dev/null; waitfor g8 state running
out=$(J stop g8 --grace 99999 2>&1); rc=$?
[ "$rc" = 2 ] && [ "$(get g8 state)" = running ] && ok "--grace 99999 refused, nothing sent" || bad "--grace 99999 (rc=$rc: $out)"
out=$(J stop g8 --grace 08 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(get g8 state)" = stopped ] && ok "--grace 08 accepted as 8" || bad "--grace 08 (rc=$rc: $out)"
out=$(J log g8 -n 08 2>&1); [ $? = 0 ] && ok "-n 08 accepted" || bad "-n 08 ($out)"

# 16. A TERM-ignoring child of the job does not survive its pane. The job's own process dies of TERM at once;
# the wrapper then TERMs the rest of the group and KILLs it after 10 s.
J start kid -- bash -c '(trap "" TERM; exec sleep 305) & echo child=$!; wait' >/dev/null; waitfor kid state running
for _ in $(seq 1 30); do grep -q '^child=' "$AGENT_JOB_DIR/kid.log" && break; sleep 0.1; done
kidpid=$(sed -n 's/^child=//p' "$AGENT_JOB_DIR/kid.log")
sleep 0.3; tmux -L "$AGENT_JOB_SOCKET" kill-pane -t "$(get kid pane)"
waitfor kid state stopped 200 && ok "kid: pane killed, recorded stopped" || bad "kid state: $(get kid state)"
[ "$(get kid signal)" = TERM ] && ok "kid: signal=TERM (the job's real status, not the wrapper's HUP)" || bad "kid signal: '$(get kid signal)'"
[ -n "$kidpid" ] && ! kill -0 "$kidpid" 2>/dev/null && ok "kid: the TERM-ignoring child is gone" || bad "kid: child $kidpid survived"

# 16b. Review round 2: the wrapper owns the whole lifecycle. A test-only delay (honoured only on a test socket)
# holds the wrapper back, so a start gives up before it has claimed its run.
rm -f "$T/late-ran"
out=$(AGENT_JOB_TEST_ONLY_WRAPPER_DELAY=3 AGENT_JOB_TEST_ONLY_START_WAIT=08 J start late -- touch "$T/late-ran" 2>&1); rc=$?
[ "$rc" = 1 ] && [ "$(get late state)" = failed ] && ok "start gives up on an unclaimed wrapper: failed" || bad "late start (rc=$rc state=$(get late state): $out)"
sleep 3.6
[ ! -e "$T/late-ran" ] && [ "$(get late state)" = failed ] && [ -z "$(get late exit)" ] && ok "the delayed wrapper never ran the command, state stays failed" || bad "late wrapper ran ($(get late state), file: $(ls "$T/late-ran" 2>&1))"

# Stop while still `starting`: the wrapper claims, sees the request and does not launch.
rm -f "$T/early-ran"
( AGENT_JOB_TEST_ONLY_WRAPPER_DELAY=3 J start early2 -- touch "$T/early-ran" >/dev/null 2>&1 ) & sleep 0.6
J stop early2 --grace 1 >/dev/null 2>&1; wait
[ "$(get early2 state)" = stopped ] && [ ! -e "$T/early-ran" ] && [ -z "$(get early2 exit)" ] && ok "stop during starting: not launched, stopped, no exit code" || bad "stop during starting: $(get early2 state) exit='$(get early2 exit)' file: $(ls "$T/early-ran" 2>&1)"

# Killing the stop client does not matter: the wrapper owns the deadline.
J start orphan -- bash -c 'trap "" TERM; sleep 300' >/dev/null; waitfor orphan state running; sleep 0.3
J stop orphan --grace 2 >/dev/null 2>&1 & cp=$!; sleep 0.8; kill -KILL "$cp" 2>/dev/null; wait "$cp" 2>/dev/null
waitfor orphan state stopped 100 && [ "$(get orphan signal)" = KILL ] && ok "stop client killed: the TERM-ignoring job is still KILLed by the deadline" || bad "orphaned stop: $(get orphan state) '$(get orphan signal)'"

# rm is refused while the wrapper is still cleaning up the group, even though the leader is gone.
J start cleaner -- bash -c '(trap "" TERM; exec sleep 306) & wait' >/dev/null; waitfor cleaner state running; sleep 0.3
J stop cleaner --grace 4 >/dev/null 2>&1 & sp=$!
sleep 2
out=$(J rm cleaner 2>&1); rc=$?
[ "$rc" = 1 ] && [ "$(get cleaner state)" = running ] && ok "rm refused while the wrapper cleans up (state running, not lost)" || bad "rm during cleanup (rc=$rc state=$(get cleaner state): $out)"
wait "$sp"; [ "$(get cleaner state)" = stopped ] && ok "cleaner: stopped after the deadline" || bad "cleaner: $(get cleaner state)"

# A job whose TERM handler exits 127 keeps exit=127 (no interrupted wait to confuse with "no status").
J start e127 -- bash -c 'trap "exit 127" TERM; sleep 300 & wait' >/dev/null; waitfor e127 state running; sleep 0.4
tmux -L "$AGENT_JOB_SOCKET" kill-pane -t "$(get e127 pane)"
waitfor e127 state stopped 100 && [ "$(get e127 exit)" = 127 ] && [ -z "$(get e127 signal)" ] && ok "pane close, handler exits 127: exit=127, no signal" || bad "e127: $(get e127 state) exit='$(get e127 exit)' signal='$(get e127 signal)'"

# A folder where the log should be: start fails and leaves no record.
mkdir "$AGENT_JOB_DIR/dirlog.log"
out=$(J start dirlog -- true 2>&1); rc=$?
[ "$rc" != 0 ] && [ ! -e "$AGENT_JOB_DIR/dirlog.status" ] && [ ! -e "$AGENT_JOB_DIR/dirlog.argv" ] && ok "log not creatable: start fails, no record" || bad "dirlog (rc=$rc: $out)"
rmdir "$AGENT_JOB_DIR/dirlog.log"

# 16c. Review round 3.
# setsid delayed (test-only), then stop --grace 0: the group does not exist yet, so the not-yet-exec'ed child is
# killed and the command never runs.
rm -f "$T/sd-ran"
( AGENT_JOB_TEST_ONLY_SETSID_DELAY=3 J start sd -- touch "$T/sd-ran" >/dev/null 2>&1 ) & sleep 1
J stop sd --grace 0 >/dev/null 2>&1; wait; sleep 3.2
[ "$(get sd state)" = stopped ] && [ ! -e "$T/sd-ran" ] && [ -z "$(get sd exit)" ] && ok "stop before the group exists: command never ran, stopped, no exit code" || bad "setsid delay + stop: $(get sd state) exit='$(get sd exit)' ran: $(ls "$T/sd-ran" 2>&1)"

# A stop issued while the wrapper is only cleaning up a TERM-ignoring worker (the leader is gone) is honoured at once.
J start worker -- bash -c '(trap "" TERM; exec sleep 307) & echo child=$!; wait' >/dev/null; waitfor worker state running
for _ in $(seq 1 30); do grep -q '^child=' "$AGENT_JOB_DIR/worker.log" && break; sleep 0.1; done
wpid=$(sed -n 's/^child=//p' "$AGENT_JOB_DIR/worker.log")
J stop worker --grace 60 >/dev/null 2>&1 & sp=$!
sleep 2
kill -0 "$wpid" 2>/dev/null && [ "$(get worker state)" = running ] && ok "worker-only cleanup: still running before the second stop" || bad "worker cleanup precondition ($(get worker state))"
s=$(date +%s%N); J stop worker --grace 0 >/dev/null 2>&1; e=$(( ($(date +%s%N) - s) / 1000000 ))
wait "$sp" 2>/dev/null
[ "$e" -lt 5000 ] && ! kill -0 "$wpid" 2>/dev/null && [ "$(get worker state)" = stopped ] && ok "a stop during worker-only cleanup shortens the deadline (${e} ms)" || bad "worker stop: ${e} ms, state $(get worker state)"

# Things that are not plain files where the job's files go: refused, quickly, with no record left.
mkfifo "$AGENT_JOB_DIR/fifo.log"
out=$(timeout 8 "$JOB" start fifo -- true 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$rc" != 124 ] && [ ! -e "$AGENT_JOB_DIR/fifo.status" ] && ok "FIFO at NAME.log: refused without blocking" || bad "fifo log (rc=$rc: $out)"
rm -f "$AGENT_JOB_DIR/fifo.log"
for ext in stop argv; do
  mkdir "$AGENT_JOB_DIR/dirx.$ext"
  out=$(timeout 8 "$JOB" start dirx -- true 2>&1); rc=$?
  [ "$rc" != 0 ] && [ "$rc" != 124 ] && [ ! -e "$AGENT_JOB_DIR/dirx.status" ] && [ -z "$(ls -A "$AGENT_JOB_DIR/dirx.$ext")" ] && ok "folder at NAME.$ext: refused, nothing moved into it" || bad "dir at .$ext (rc=$rc: $out)"
  rmdir "$AGENT_JOB_DIR/dirx.$ext" 2>/dev/null; rm -f "$AGENT_JOB_DIR"/dirx.*
done

# The record is deleted (a `git clean`): the job must not keep running unrecorded.
J start vanish -- sleep 300 >/dev/null; waitfor vanish state running; vp=$(get vanish pid)
rm -f "$AGENT_JOB_DIR"/vanish.*
for _ in $(seq 1 100); do kill -0 "$vp" 2>/dev/null || break; sleep 0.1; done
kill -0 "$vp" 2>/dev/null && bad "job kept running after its record was deleted" || ok "record deleted: the job was stopped"

# Liveness is the wrapper's identity plus the boot id.
s=$(<"/proc/$$/stat"); set -- ${s##*) }; ws=${20}; bid=$(cat /proc/sys/kernel/random/boot_id)
printf 'state=running\nrun=r\nwrapper_pid=%s\nwrapper_start=%s\nboot_id=%s\ncommand=x\n' "$$" "$ws" "$bid" >"$AGENT_JOB_DIR/live.status"
printf 'state=running\nrun=r\nwrapper_pid=%s\nwrapper_start=%s\nboot_id=other-boot\ncommand=x\n' "$$" "$ws" >"$AGENT_JOB_DIR/reboot.status"
[ "$(get live state)" = running ] && [ "$(get reboot state)" = lost ] && ok "live wrapper: running; boot id from another boot: lost" || bad "boot id: live=$(get live state) reboot=$(get reboot state)"

# Folder default, and the log size in `list`.
mkdir "$T/proj"
env -u AGENT_JOB_DIR T3_PROJECT_DIR="$T/proj" "$JOB" start dflt -- true >/dev/null 2>&1
[ -f "$T/proj/.agent-jobs/dflt.status" ] && ok "default folder is \$T3_PROJECT_DIR/.agent-jobs" || bad "default job folder"
J list | grep '^cwdjob ' | grep -q " $(stat -c %s "$AGENT_JOB_DIR/cwdjob.log") " && ok "list shows the log size" || bad "list log size"

# 16d. Review round 4.
gate_pids(){ local f c; for f in /proc/[0-9]*/cmdline; do c=$(tr '\0' ' ' <"$f" 2>/dev/null) || continue; case "$c" in *"$T/tmp/agent-job."*) f=${f#/proc/}; echo "${f%%/*}" ;; esac; done; }
# A stop between "the group exists" and "go": the whole group (only the gate) is killed, the command never starts.
rm -f "$T/gate-ran"
( AGENT_JOB_TEST_ONLY_GO_DELAY=3 J start gate -- bash -c 'touch "$1"; sleep 302 &' _ "$T/gate-ran" >/dev/null 2>&1 ) & sleep 1
J stop gate --grace 5 >/dev/null 2>&1; wait; sleep 0.3
[ "$(get gate state)" = stopped ] && [ ! -e "$T/gate-ran" ] && [ -z "$(get gate exit)" ] && [ -z "$(gate_pids)" ] && [ -z "$(ls -A "$T/tmp")" ] \
  && ok "stop between group and go: nothing ran, gate killed, gate folder removed" || bad "gate stop: $(get gate state) exit='$(get gate exit)' gates='$(gate_pids)' tmp='$(ls "$T/tmp")' ran: $(ls "$T/gate-ran" 2>&1)"

# Two stops, the second longer: the first (shorter) deadline stands, even when the wrapper reads late (paused).
touch "$T/pause"
AGENT_JOB_TEST_ONLY_PAUSE_FILE="$T/pause" J start dl -- bash -c 'trap "" TERM; sleep 303' >/dev/null; waitfor dl state running; sleep 0.3
J stop dl --grace 1 >/dev/null 2>&1 & p1=$!; sleep 0.4
J stop dl --grace 8 >/dev/null 2>&1 & p2=$!; sleep 1.8
s=$(date +%s%N); rm -f "$T/pause"   # the wrapper resumes
waitfor dl state stopped 80; e=$(( ($(date +%s%N) - s) / 1000000 ))
wait "$p1" "$p2" 2>/dev/null
[ "$(get dl state)" = stopped ] && [ "$e" -lt 3500 ] && ok "a later, longer stop does not undo the earlier deadline (stopped ${e} ms after resume)" || bad "two stops: $(get dl state) ${e} ms"

# start's verdict. (a) claimed but not yet launched: pending, exit 0; the job then runs.
rm -f "$T/pend-ran"
out=$(AGENT_JOB_TEST_ONLY_GO_DELAY=3 AGENT_JOB_TEST_ONLY_START_WAIT=10 J start pend -- touch "$T/pend-ran" 2>&1); rc=$?
[ "$rc" = 0 ] && grep -q 'claimed, not yet running' <<<"$out" && ok "start: claimed, not yet running is exit 0 with that message" || bad "pending (rc=$rc: $out)"
waitfor pend state exited 80 && [ -e "$T/pend-ran" ] && ok "the pending job then ran" || bad "pending job: $(get pend state)"
# (b) the wrapper dies after claiming: lost, exit 1.
out=$( (AGENT_JOB_TEST_ONLY_GO_DELAY=30 AGENT_JOB_TEST_ONLY_START_WAIT=15 J start wk -- true 2>&1; echo "rc=$?") & sleep 0.7; kill -KILL "$(get wk wrapper_pid)"; wait )
grep -q 'rc=1' <<<"$out" && grep -q 'lost' <<<"$out" && ok "start: wrapper killed after claiming: exit 1, lost" || bad "wrapper killed ($out)"
for gp in $(gate_pids); do kill -KILL "$gp" 2>/dev/null; done
# (c) the record is deleted during the launch: exit 1, and the command never runs.
rm -f "$T/gd-ran"
out=$( (AGENT_JOB_TEST_ONLY_GO_DELAY=3 J start gdel -- touch "$T/gd-ran" 2>&1; echo "rc=$?") & sleep 1; rm -f "$AGENT_JOB_DIR"/gdel.*; wait ); sleep 3
grep -q 'rc=1' <<<"$out" && [ ! -e "$T/gd-ran" ] && [ -z "$(gate_pids)" ] && ok "start: record deleted during launch: exit 1, never ran" || bad "record deleted ($out) ran: $(ls "$T/gd-ran" 2>&1) gates: $(gate_pids)"

# 17. The keep-alive loop of agent-entrypoint, taken from the real file: TERM ends it at once, `sleep 30` intact.
ep="$ROOT/images/base/agent-entrypoint.sh"; [ -r "$ep" ] || ep=/usr/local/bin/agent-entrypoint   # the repo file locally, the installed one in the image smoke
loop=$(grep -m1 '^while :; do sleep 30;' "$ep")
if [ -z "$loop" ]; then bad "keep-alive loop not found in $ep"; else
  bash -c "$loop" & lp=$!
  sleep 0.3; sp=$(pgrep -P "$lp" | head -n 1)
  s=$(date +%s%N); kill -TERM "$lp"; wait "$lp" 2>/dev/null; e=$(( ($(date +%s%N) - s) / 1000000 ))
  [ -z "$sp" ] || kill "$sp" 2>/dev/null   # the orphaned sleep (docker stop ends it with the container)
  [ "$e" -lt 1000 ] && [ -n "$sp" ] && ok "keep-alive loop (from $ep) ends on TERM in ${e} ms" || bad "keep-alive loop: ${e} ms, sleep child '$sp'"
fi

# 18. The job server dies (last, it ends the server): every wrapper gets HUP, passes TERM on, records stopped.
J start survivor -- sleep 300 >/dev/null; waitfor survivor state running
spid=$(get survivor pid)
tmux -L "$AGENT_JOB_SOCKET" kill-server
waitfor survivor state stopped 100 && [ "$(get survivor signal)" = TERM ] && ok "server killed: job recorded stopped, signal=TERM" || bad "server death: $(get survivor state) '$(get survivor signal)'"
kill -0 "$spid" 2>/dev/null && bad "job survived the server" || ok "server killed: the job is gone"

exit "$fail"
