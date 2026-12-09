#!/usr/bin/env bash
# Long-running jobs that survive T3's idle release. T3 records every descendant of a Claude/Codex CLI
# and SIGKILLs them ~2 minutes after the session idles (upstream pingdotgg/t3code#51474), `setsid`
# or not. So jobs run as windows of a tmux server that the container's main process started BEFORE T3:
# they are children of that server, never descendants of a CLI, and T3 never sees them.
#   agent-job start NAME [--cwd DIR] -- CMD [ARGS...]   run CMD as a job (own session, own log)
#   agent-job list                                      one line per job
#   agent-job status NAME                               the job's record (state is checked against /proc)
#   agent-job log NAME [-n N] [-f]                      last N lines (default 50); -f follows until it ends
#   agent-job stop NAME [--grace SECONDS]               TERM the job's process group, KILL after SECONDS (30)
#   agent-job rm NAME                                   forget a finished job
#   agent-job attach [NAME]                             owner: read-only view of the jobs (detach: Ctrl-b d)
#   agent-job server                                    main process only: start the job server if missing
# Jobs end when the container stops. State lives in $AGENT_JOB_DIR (default ${T3_PROJECT_DIR:-/workspace}/.agent-jobs).
set -uo pipefail
log(){ printf '[agent-job] %s\n' "$*"; }
die(){ log "$1" >&2; exit "${2:-1}"; }
SOCK="${AGENT_JOB_SOCKET:-jobs}"           # tmux socket name (AGENT_JOB_SOCKET: tests only)
SESS="jobs"
# Records must live in a persistent mount: /workspace in builders, T3_PROJECT_DIR (set only in research) there.
DIR="${AGENT_JOB_DIR:-${T3_PROJECT_DIR:-/workspace}/.agent-jobs}"
SELF="$(readlink -f "${BASH_SOURCE[0]}")"  # the pane runs this same file again, so tests work from the repo
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'

# `=` makes tmux match names exactly; without it a target is a prefix match.
tm(){ tmux -L "$SOCK" "$@"; }
server_up(){ tm has-session -t "=$SESS" 2>/dev/null; }
no_server(){
  die "the job server is not running. The container's main process restarts it within 30 s; if it stays down, restart the container (agent-up up <project>), or from the host: docker exec -u agent <container> agent-job server" 3
}

# One parser for /proc/PID/stat, used by the ancestor walk and by the start-time helper. Sets PS to the
# fields from the state (field 3) on: PS[1] ppid, PS[2] pgrp, PS[19] start time (field 22). The command
# name (field 2) may hold spaces and ")", so everything is counted after its last ")".
pstat(){
  local s; s=$(<"/proc/$1/stat") 2>/dev/null || return 1
  read -ra PS <<<"${s##*) }"
}
pid_start(){ pstat "$1" && printf '%s\n' "${PS[19]}"; }
# Monotonic clock in centiseconds (first field of /proc/uptime): deadlines survive clock changes.
mono(){ local u; read -r u _ </proc/uptime; u=${u/./}; printf '%s\n' "$((10#$u))"; }

# Is a member of process group $1 alive? A zombie (state Z, waiting to be reaped) does not count.
group_live(){
  local d st fld
  kill -0 -- "-$1" 2>/dev/null || return 1
  for d in /proc/[0-9]*/stat; do
    st=$(<"$d") 2>/dev/null || continue
    read -ra fld <<<"${st##*) }"
    [ "${fld[2]:-}" = "$1" ] && [ "${fld[0]:-}" != Z ] && return 0
  done
  return 1
}

# A server started below a T3 or Claude/Codex process would be recorded by T3 and killed, with every job,
# at the next idle release. Walk the parents and refuse.
agent_ancestor(){
  local p=$$ args a0 a1 hit a
  while [ "$p" -gt 1 ]; do
    # Fail closed: a parent we cannot read might be T3.
    pstat "$p" || { printf 'an unreadable process (%s)\n' "$p"; return 0; }
    args=(); mapfile -d '' -t args 2>/dev/null <"/proc/$p/cmdline" || { printf 'an unreadable process (%s)\n' "$p"; return 0; }
    a0=${args[0]:-}; a0=${a0##*/}; a1=${args[1]:-}; a1=${a1##*/}; hit=""
    case "$a0" in claude|codex) hit="$a0" ;; esac
    case "$a0" in
      node|bun) case "${args[1]:-}" in *claude-code*|*@openai/codex*|*/claude|*/codex) hit="$a1" ;; esac ;;
    esac
    if [ "$a0" = t3 ] || { [ "$a0" = node ] && [ "$a1" = t3 ]; }; then
      for a in "${args[@]:1}"; do [ "$a" = serve ] && hit="t3 serve"; done
    fi
    if [ -n "$hit" ]; then printf '%s\n' "$hit"; return 0; fi
    p=${PS[1]:-0}
  done
  return 1
}

valid_name(){ [[ $1 =~ $NAME_RE ]] || die "bad job name '$1': 1-64 characters of A-Z a-z 0-9 . _ -, starting with a letter or digit" 2; }
sfile(){ printf '%s/%s.status' "$DIR" "$1"; }
lfile(){ printf '%s/%s.log' "$DIR" "$1"; }
xfile(){ printf '%s/%s.stop' "$DIR" "$1"; }
afile(){ printf '%s/%s.argv' "$DIR" "$1"; }
# One lock for everything that creates, replaces or removes a job's files: start, rm, stop's marker and
# the wrapper's writes. Run as `locked FUNCTION ARGS...`; it never wraps a command that could start a
# long-lived process (the lock's fd would be inherited).
locked(){ ( flock -x 9 && "$@" ) 9>"$DIR/.lock"; }
# Whole-number options: decimal even with a leading 0 ("08"), and short enough not to overflow.
# A path we are about to write must not exist, or be a plain file: a FIFO would block us while we hold
# the lock, a folder would swallow the file we move onto it.
plain(){ [ ! -e "$1" ] && [ ! -L "$1" ] || { [ -f "$1" ] && [ ! -L "$1" ]; }; }
dec(){ [[ $1 =~ ^[0-9]{1,9}$ ]] || return 1; printf '%s\n' "$((10#$1))"; }
# The wrapper writes its record only while the record is still its own run (not removed or replaced).
run_set(){ local run="$1" name="$2"; shift 2; [ "$(status_get "$(sfile "$name")" run)" = "$run" ] && status_set "$(sfile "$name")" "$@"; }
# Test-only hooks (a delayed wrapper, a short start wait), honoured only on a test socket like the bypass.
test_socket(){ [ -n "${AGENT_JOB_SOCKET:-}" ] && [ "$AGENT_JOB_SOCKET" != jobs ]; }
now_iso(){ date -Iseconds; }
now_epoch(){ date +%s; }

# Status files are `key=value` lines, never sourced or eval'ed. Writers replace the whole file with mv,
# so a reader never sees half a file. $1 = file, rest = key=value pairs to set (others are kept).
status_set(){
  local f="$1" tmp line k kv skip; shift
  tmp=$(mktemp "$f.tmp.XXXXXX") || return 1   # not a predictable name
  {
    if [ -f "$f" ]; then
      while IFS= read -r line; do
        k=${line%%=*}; skip=0
        for kv in "$@"; do [ "${kv%%=*}" = "$k" ] && skip=1; done
        [ "$skip" = 1 ] || printf '%s\n' "$line"
      done <"$f"
    fi
    printf '%s\n' "$@"
  } >"$tmp" && mv -fT "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}
status_get(){ # $1 = file, $2 = key; prints the value (empty when absent)
  local k v
  [ -f "$1" ] || return 0
  while IFS='=' read -r k v; do [ "$k" = "$2" ] && { printf '%s\n' "$v"; return 0; }; done <"$1"
  return 0
}
# A wrapper is identified by pid + start time, as a job is: a reused pid is not our wrapper. The boot id
# makes a record from before a reboot `lost` even if the pid and start time happen to match.
boot_id(){ cat /proc/sys/kernel/random/boot_id 2>/dev/null; }
wrapper_alive(){ # $1 = status file
  local wp ws bi; wp=$(status_get "$1" wrapper_pid); ws=$(status_get "$1" wrapper_start); bi=$(status_get "$1" boot_id)
  [ -n "$wp" ] && [ -n "$ws" ] && [ "$bi" = "$(boot_id)" ] && [ "$(pid_start "$wp" 2>/dev/null)" = "$ws" ]
}
# The recorded state, except that running/starting means "its wrapper is alive": the wrapper owns the job
# and its process group until it has recorded the end, even after the job's own process has gone. No live
# wrapper (container restarted, everything killed): `lost`. A start nobody has claimed for 10 s: `lost`.
real_state(){
  local f st se
  f=$(sfile "$1"); st=$(status_get "$f" state)
  case "$st" in
    running|starting)
      if [ -n "$(status_get "$f" wrapper_pid)" ]; then
        wrapper_alive "$f" || st=lost
      else
        se=$(status_get "$f" started_epoch)
        [ "$st" = starting ] && [ "$(( $(now_epoch) - ${se:-0} ))" -le 10 ] || st=lost
      fi ;;
  esac
  printf '%s\n' "${st:-unknown}"
}
need_job(){ valid_name "$1"; [ -f "$(sfile "$1")" ] || die "no job named '$1' (agent-job list)" 1; }

cmd_server(){
  # Test-only bypass, and only on a test socket: it can never apply to the real server.
  if ! { [ "${AGENT_JOB_TEST_ONLY_ANY_PARENT:-}" = 1 ] && [ -n "${AGENT_JOB_SOCKET:-}" ] && [ "$AGENT_JOB_SOCKET" != jobs ]; }; then
    local who; if who=$(agent_ancestor); then
      die "refusing to start the job server below $who: T3 would kill it, and every job, at the next idle release. Do not work around this. The container's main process restarts it within 30 s; otherwise restart the container (agent-up up <project>), or from the host: docker exec -u agent <container> agent-job server" 3
    fi
  fi
  server_up && return 0
  tm -f /dev/null new-session -d -s "$SESS" -n holder sleep infinity 2>/dev/null || server_up || die "could not start the tmux job server" 1
  tm set-option -s exit-empty off; tm set-option -g remain-on-exit off   # keep the server up with no jobs
  log "job server started (socket $SOCK)"
}

# Creates the job's files, once, under the lock. $1 name, $2 run id, $3 cwd, rest = the command.
# The record comes last, so a failure before it leaves no job behind.
create_job(){
  local name="$1" run="$2" cwd="$3" f tmp td="" sd="" gd="" pf="" p; shift 3
  f=$(sfile "$name")
  [ ! -e "$f" ] && [ ! -L "$f" ] || return 1
  for p in "$(afile "$name")" "$(lfile "$name")" "$(xfile "$name")"; do plain "$p" || return 2; done
  tmp=$(mktemp "$DIR/$name.tmp.XXXXXX") || return 2
  if ! { printf '%s\0' "$@" >"$tmp" && mv -fT "$tmp" "$(afile "$name")" && : >"$(lfile "$name")"; }; then
    rm -f "$tmp" "$(afile "$name")"; return 2
  fi
  tmp=$(mktemp "$DIR/$name.tmp.XXXXXX") || { rm -f "$(afile "$name")"; return 2; }
  rm -f "$(xfile "$name")"      # a stale stop request must not stop this run
  if test_socket; then
    td=$(dec "${AGENT_JOB_TEST_ONLY_WRAPPER_DELAY:-x}") && td="test_delay=$td" || td=""
    sd=$(dec "${AGENT_JOB_TEST_ONLY_SETSID_DELAY:-x}") && sd="test_setsid_delay=$sd" || sd=""
    gd=$(dec "${AGENT_JOB_TEST_ONLY_GO_DELAY:-x}") && gd="test_go_delay=$gd" || gd=""
    case "${AGENT_JOB_TEST_ONLY_PAUSE_FILE:-}" in /*) pf="test_pause_file=$AGENT_JOB_TEST_ONLY_PAUSE_FILE" ;; esac
  fi
  { printf 'state=starting\nrun=%s\nstarted=%s\nstarted_epoch=%s\ncwd=%s\n' "$run" "$(now_iso)" "$(now_epoch)" "$cwd"
    [ -z "$td" ] || printf '%s\n' "$td"
    [ -z "$sd" ] || printf '%s\n' "$sd"
    [ -z "$gd" ] || printf '%s\n' "$gd"
    [ -z "$pf" ] || printf '%s\n' "$pf"
    printf 'command='; printf '%q ' "$@"; printf '\n'; } >"$tmp" && mv -fT "$tmp" "$f" \
    || { rm -f "$tmp" "$f" "$(afile "$name")"; return 2; }
}
drop_job(){ local name="$1" run="$2"; [ "$(status_get "$(sfile "$name")" run)" = "$run" ] || return 0; rm -f "$(sfile "$name")" "$(lfile "$name")" "$(afile "$name")" "$(xfile "$name")"; }
# start gives up on a wrapper that has not claimed the run; one that has is left to finish.
unclaimed_fail(){ # $1 name, $2 run: 0 = marked failed, 1 = the wrapper has claimed it (or it changed)
  local f; f=$(sfile "$1")
  [ "$(status_get "$f" run)" = "$2" ] && [ "$(status_get "$f" state)" = starting ] && [ -z "$(status_get "$f" wrapper_pid)" ] || return 1
  status_set "$f" state=failed "reason=the job's wrapper did not start in time" "ended=$(now_iso)"
}

cmd_start(){
  local name="${1:-}" cwd="$PWD" win run rc st f i tries=50 t
  [ -n "$name" ] || die "usage: agent-job start NAME [--cwd DIR] -- COMMAND [ARGS...]" 2
  shift
  valid_name "$name"
  while [ $# -gt 0 ]; do
    case "$1" in
      --cwd) [ $# -ge 2 ] || die "--cwd needs a folder" 2; cwd="$2"; shift 2 ;;
      --) shift; break ;;
      *) die "unexpected '$1' (put the command after --)" 2 ;;
    esac
  done
  [ $# -gt 0 ] || die "no command given (agent-job start NAME -- COMMAND ...)" 2
  [ -d "$cwd" ] || die "--cwd '$cwd' is not a folder" 2
  cwd=$(cd "$cwd" && pwd -P) || die "cannot enter '$cwd'" 2
  case "$cwd" in *$'\n'*) die "the folder name has a line break in it" 2 ;; esac
  server_up || no_server   # never start a server from here: it would sit below the caller
  mkdir -p "$DIR" || die "cannot create $DIR"
  [ -e "$DIR/.gitignore" ] || printf '*\n' >"$DIR/.gitignore"   # /workspace is often a git repo
  run="$(date +%s%N)-$$-$RANDOM"
  locked create_job "$name" "$run" "$cwd" "$@"; rc=$?
  [ "$rc" != 1 ] || die "job '$name' already exists ($(real_state "$name")). Forget it first: agent-job rm $name" 1
  [ "$rc" = 0 ] || die "cannot create the job's files in $DIR (something that is not a plain file where $name.log, $name.argv or $name.stop should be?)" 1
  # tmux gets only values this script made: it treats an argument of exactly `;` as a command separator
  # and format-expands -c, so neither the command nor the folder goes through it. The wrapper reads them
  # from the files.
  if ! win=$(tm new-window -d -t "=$SESS:" -n "${name//./_}" -- "$SELF" _run "$DIR" "$name" "$run" 2>&1); then
    locked drop_job "$name" "$run"; die "tmux could not start the job: $win" 1
  fi
  f=$(sfile "$name")
  if test_socket && t=$(dec "${AGENT_JOB_TEST_ONLY_START_WAIT:-x}"); then tries=$t; fi
  for ((i = 0; i < tries; i++)); do   # until the job is running (or has ended, or failed)
    [ "$(status_get "$f" state)" = starting ] || break; sleep 0.1
  done
  # What did become of it? Success means the job runs (or ran): the record is still this run's, and it is
  # running, or has ended after running. `claimed` means a live wrapper has not launched it yet.
  st=$(status_get "$f" state)
  if [ "$st" = starting ] && [ "$(status_get "$f" run)" = "$run" ] && [ -z "$(status_get "$f" wrapper_pid)" ] && locked unclaimed_fail "$name" "$run"; then
    die "job '$name' did not start: its wrapper never ran (is the job server healthy?). It will not run later. Forget it: agent-job rm $name" 1
  fi
  if [ "$(status_get "$f" run)" != "$run" ]; then
    die "job '$name' did not start: its record disappeared (was the jobs folder deleted?)" 1
  fi
  st=$(real_state "$name")
  case "$st" in
    running)
      [ -n "$(status_get "$f" pid)" ] || die "job '$name' is running but has no pid yet: agent-job status $name" 1
      log "started '$name' (pid $(status_get "$f" pid)); log: $(lfile "$name")" ;;
    exited) log "started '$name'; it has already ended (exit $(status_get "$f" exit)); log: $(lfile "$name")" ;;
    starting) log "job '$name': claimed, not yet running; check agent-job status $name" ;;
    failed) die "job '$name' did not start: $(status_get "$f" reason). Forget it: agent-job rm $name" 1 ;;
    *) die "job '$name' did not start: it is $st. Look: agent-job status $name" 1 ;;
  esac
}

# Wrapper claims its run under the lock: only a record that is still `starting`, with this run id and no
# wrapper yet. $1 name, $2 run, $3 wrapper pid, $4 wrapper start time.
claim_run(){
  local f; f=$(sfile "$1")
  [ "$(status_get "$f" run)" = "$2" ] && [ "$(status_get "$f" state)" = starting ] && [ -z "$(status_get "$f" wrapper_pid)" ] || return 1
  status_set "$f" "wrapper_pid=$3" "wrapper_start=$4" "boot_id=$(boot_id)"
}

# The pane's process (internal). Owns one job, and its process group, from start to end, and writes its
# record. $1 folder, $2 name, $3 run id. It waits by polling, never by an interruptible `wait`, so a
# signal or a stop request can neither be missed nor change the job's recorded status.
cmd_run(){
  DIR="$1"
  local name="$2" run="$3" pid="" rc=0 st f lf start_epoch ended_epoch sig i mr md td sd gdl nd now cwd gd="" fifo="" gfd="" pausefile=""
  local argv=() acted=0 killed=0 deadline=0 killed_at=0 tailpid="" flag=0 reaped=0 leftover="" gone=0 seen=""
  f=$(sfile "$name"); lf=$(lfile "$name")
  trap 'flag=1' HUP INT TERM   # pane closed, or TERM: acted on in the poll loop, as a stop with a 10 s grace
  # A NEW request to stop, if any: pane closed or TERM, the record removed or replaced (a job nobody can see
  # must not run on), or a stop marker `run deadline` we have not seen yet. Sets nd, the absolute deadline
  # (monotonic centiseconds) by which the job must be gone; stop computed it, so it does not slide.
  want_stop(){
    nd=""
    if [ "$flag" = 1 ]; then flag=0; nd=$(( $(mono) + 1001 )); return 0; fi
    if [ "$gone" = 0 ] && [ "$(status_get "$f" run)" != "$run" ]; then gone=1; nd=$(( $(mono) + 1001 )); return 0; fi
    if [ -f "$(xfile "$name")" ] && read -r mr md <"$(xfile "$name")" && [ "$mr" = "$run" ] && [ "$mr $md" != "$seen" ]; then
      seen="$mr $md"; [[ $md =~ ^[0-9]{1,15}$ ]] || md=$(( $(mono) + 1001 )); nd=$((10#$md)); return 0
    fi
    return 1
  }
  # The gate directory (see below) is private to this run and always removed.
  end_gate(){ [ -z "$gfd" ] || exec {gfd}<&-; gfd=""; [ -z "$gd" ] || rm -rf "${gd:?}"; gd=""; }
  if test_socket && td=$(dec "$(status_get "$f" test_delay)"); then sleep "$td"; fi
  # Claim, or do nothing: a start that gave up (or a removed record) must never run its command.
  locked claim_run "$name" "$run" "$$" "$(pid_start "$$")" || return 0
  cwd=$(status_get "$f" cwd)
  mapfile -d '' -t argv 2>/dev/null <"$(afile "$name")"
  if [ "${#argv[@]}" = 0 ] || ! cd -- "$cwd" 2>/dev/null; then
    locked run_set "$run" "$name" state=failed "reason=cannot start in '$cwd' (folder gone, or no command recorded)" "ended=$(now_iso)"
    return 0
  fi
  start_epoch=$(status_get "$f" started_epoch)
  if test_socket; then pausefile=$(status_get "$f" test_pause_file); fi
  # Cancelled before the launch: the command never runs.
  if want_stop; then locked run_set "$run" "$name" state=stopped "reason=stopped before start" "ended=$(now_iso)"; return 0; fi
  # The job is its own session and process group (pgid = pid), so signals go to the whole group and
  # Ctrl-C or a closing pane never reaches it directly. In a non-interactive shell `setsid cmd &` runs
  # setsid in a plain child that is not a group leader, so setsid execs directly: $! is the job's pid and
  # becomes the group's pgid. Bash starts background children with INT and QUIT ignored, and exec keeps
  # that; env puts them back to the default so the job behaves as it would in a terminal.
  # Exec gate. The child is a tiny bash that waits for "go" on a private FIFO and only then execs the
  # command, in the same process (same pid, same group). So the moment it is a group leader (setsid execs at
  # once), the group holds only the gate and nothing of the user's has run: a stop up to that point kills the
  # whole group and the command never starts. The read-write open below never blocks; the wrapper keeps that
  # fd until the end, because a FIFO forgets its data when its last open fd closes. The gate gives up after
  # 300 s if the wrapper vanished (a killed wrapper must not leak a process for ever).
  gd=$(mktemp -d "${TMPDIR:-/tmp}/agent-job.XXXXXX") && chmod 700 "$gd" && fifo="$gd/go" && mkfifo "$fifo" || {
    end_gate; locked run_set "$run" "$name" state=failed "reason=cannot make the launch gate in ${TMPDIR:-/tmp}" "ended=$(now_iso)"; return 0; }
  # bash -p: the gate must not read BASH_ENV (a startup file could run or end things before the command);
  # the variable itself still reaches the command.
  gate='exec 3<>"$0"; IFS= read -r -t 300 ok <&3 && [ "$ok" = go ] && exec env --default-signal=INT,QUIT -- "$@" 3<&-; exit 125'
  sd=""; if test_socket; then sd=$(dec "$(status_get "$f" test_setsid_delay)") || sd=""; fi
  if [ -n "$sd" ]; then   # test-only: hold the child back, as a slow machine would, before it becomes a group leader
    ( sleep "$sd"; exec setsid bash -p -c "$gate" "$fifo" "${argv[@]}" ) </dev/null >>"$lf" 2>&1 &
  else
    setsid bash -p -c "$gate" "$fifo" "${argv[@]}" </dev/null >>"$lf" 2>&1 &
  fi
  pid=$!
  # Until pgid == pid the child is still our own plain process (about to exec setsid): a stop just kills it.
  while pstat "$pid" && [ "${PS[2]}" != "$pid" ]; do
    if want_stop; then
      kill -KILL "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; end_gate
      locked run_set "$run" "$name" state=stopped "reason=stopped before start" "ended=$(now_iso)"; return 0
    fi
    sleep 0.02
  done
  exec {gfd}<>"$fifo"
  if test_socket && gdl=$(dec "$(status_get "$f" test_go_delay)"); then sleep "$gdl"; fi   # test-only pause: group exists, no "go" yet
  # The last look before the command can run. The group holds only the gate: KILL all of it.
  if want_stop; then
    kill -KILL -- "-$pid" 2>/dev/null; wait "$pid" 2>/dev/null; end_gate
    locked run_set "$run" "$name" state=stopped "reason=stopped before start" "ended=$(now_iso)"; return 0
  fi
  printf 'go\n' >&"$gfd"
  # `running` is published only once the group exists, and after the go.
  if ! locked run_set "$run" "$name" state=running "pane=${TMUX_PANE:-}" "pid=$pid"; then
    kill -KILL -- "-$pid" 2>/dev/null; end_gate; return 0   # the record was removed while we started: do not run unrecorded
  fi
  # What the pane shows: the log, as it grows, until the job ends.
  tail --pid="$pid" -n +1 -f "$lf" 2>/dev/null &
  tailpid=$!
  # One loop until the job's group is empty. The leader's own status is collected once, after it is gone
  # (kill -0 fails as soon as bash has reaped it), so 127 stays 127. Stop requests are read all the way to
  # the end; a later one can only shorten the deadline. Deadlines use the monotonic clock (centiseconds).
  while :; do
    # Test-only: while this file exists the wrapper does nothing (a stand-in for a stalled wrapper).
    if [ -n "$pausefile" ] && [ -e "$pausefile" ]; then sleep 0.1; continue; fi
    now=$(mono)
    if [ "$reaped" = 0 ] && ! kill -0 "$pid" 2>/dev/null; then wait "$pid" 2>/dev/null; rc=$?; reaped=1; fi
    if [ "$reaped" = 1 ] && ! group_live "$pid"; then break; fi
    if want_stop; then
      if [ "$acted" = 0 ]; then acted=1; kill -TERM -- "-$pid" 2>/dev/null; fi
      if [ "$deadline" = 0 ] || [ "$nd" -lt "$deadline" ]; then deadline=$nd; fi
    fi
    # The leader ended by itself but left members: they get TERM and 10 s (not a `stopped` job).
    if [ "$reaped" = 1 ] && [ "$deadline" = 0 ]; then kill -TERM -- "-$pid" 2>/dev/null; deadline=$(( now + 1001 )); fi
    if [ "$deadline" != 0 ] && [ "$killed" = 0 ] && [ "$now" -ge "$deadline" ]; then
      killed=1; killed_at=$now; kill -KILL -- "-$pid" 2>/dev/null
    fi
    if [ "$killed" = 1 ] && [ "$now" -ge $(( killed_at + 3000 )) ]; then   # 30 s after KILL and still there: D state
      leftover=yes; [ "$reaped" = 1 ] || rc=137; break
    fi
    if [ "$reaped" = 1 ]; then sleep 0.2; else sleep 0.5; fi
  done
  end_gate
  ended_epoch=$(now_epoch); st=exited; [ "$acted" = 1 ] && st=stopped
  sig=""; [ "$rc" -gt 128 ] && sig=$(kill -l $((rc - 128)) 2>/dev/null)
  locked run_set "$run" "$name" "state=$st" "exit=$rc" "signal=${sig#SIG}" ${leftover:+leftover=yes} "ended=$(now_iso)" "ended_epoch=$ended_epoch" "wall_seconds=$((ended_epoch - ${start_epoch:-ended_epoch}))"
  sleep 0.3; kill "$tailpid" 2>/dev/null   # let tail print the last lines
  return 0
}

cmd_list(){
  local f n st row sz
  [ -d "$DIR" ] || { log "no jobs"; return 0; }
  for f in "$DIR"/*.status; do
    [ -e "$f" ] || { log "no jobs"; return 0; }
    n=${f##*/}; n=${n%.status}
    st=$(real_state "$n"); row=$(status_get "$f" signal); [ -n "$row" ] || row=$(status_get "$f" exit)
    sz=$(stat -c %s "$(lfile "$n")" 2>/dev/null)
    printf '%-20s %-8s %-25s %-6s %-6s %-9s %s\n' "$n" "$st" "$(status_get "$f" started)" "${row:--}" \
      "$(status_get "$f" wall_seconds)" "${sz:--}" "$(status_get "$f" command | cut -c1-60)"
  done
}

cmd_status(){
  local name="${1:-}" f st rec line
  [ -n "$name" ] || die "usage: agent-job status NAME" 2
  need_job "$name"; f=$(sfile "$name")
  st=$(real_state "$name"); rec=$(status_get "$f" state)
  printf 'state=%s\n' "$st"
  [ "$st" = "$rec" ] || printf 'recorded_state=%s\n' "$rec"
  while IFS= read -r line; do [ "${line%%=*}" = state ] || printf '%s\n' "$line"; done <"$f"
  [ "$(status_get "$f" leftover)" != yes ] || printf 'note=processes of this job'"'"'s group could not be killed and are still alive\n'
  printf 'log=%s\n' "$(lfile "$name")"
}

cmd_log(){
  local name="${1:-}" n=50 follow=0 pid
  [ -n "$name" ] || die "usage: agent-job log NAME [-n N] [-f]" 2
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      -n) n=$(dec "${2:-}") || die "-n needs a whole number (at most 9 digits)" 2; shift 2 ;;
      -f) follow=1; shift ;;
      *) die "unexpected '$1'" 2 ;;
    esac
  done
  need_job "$name"
  if [ "$follow" = 1 ] && [ "$(real_state "$name")" = running ]; then
    pid=$(status_get "$(sfile "$name")" pid)
    exec tail --pid="$pid" -n "$n" -f "$(lfile "$name")"
  fi
  tail -n "$n" "$(lfile "$name")"
}

# stop is a request: the marker (run id + grace) is read by the job's wrapper, which sends TERM, owns the
# deadline and sends KILL. Killing this client therefore changes nothing.
mark_stop(){ # $1 name, $2 run, $3 deadline (monotonic centiseconds); one line, `run deadline`
  local x t mr md; x=$(xfile "$1")
  [ "$(status_get "$(sfile "$1")" run)" = "$2" ] && plain "$x" || return 1
  # An earlier request keeps its earlier deadline: a later, longer stop must not undo a shorter one the
  # wrapper has not read yet.
  if [ -f "$x" ] && read -r mr md <"$x" && [ "$mr" = "$2" ] && [[ $md =~ ^[0-9]{1,15}$ ]] && [ "$((10#$md))" -le "$3" ]; then return 0; fi
  t=$(mktemp "$x.tmp.XXXXXX") || return 1
  printf '%s %s\n' "$2" "$3" >"$t" && mv -fT "$t" "$x" || { rm -f "$t"; return 1; }
}

cmd_stop(){
  local name="${1:-}" grace=30 f run i st
  [ -n "$name" ] || die "usage: agent-job stop NAME [--grace SECONDS]" 2
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --grace) grace=$(dec "${2:-}") && [ "$grace" -le 86400 ] || die "--grace needs whole seconds, 0 to 86400" 2; shift 2 ;;
      *) die "unexpected '$1'" 2 ;;
    esac
  done
  need_job "$name"; f=$(sfile "$name")
  st=$(real_state "$name"); case "$st" in running|starting) ;; *) die "job '$name' is not running ($st)" 1 ;; esac
  run=$(status_get "$f" run)
  locked mark_stop "$name" "$run" "$(( $(mono) + grace * 100 + 1 ))" || die "job '$name' changed while stopping: look again (agent-job status $name)" 1
  for ((i = 0; i < (grace + 10) * 5; i++)); do   # report the result; the wrapper does the work
    case "$(real_state "$name")" in running|starting) sleep 0.2 ;; *) break ;; esac
  done
  st=$(real_state "$name")
  case "$st" in running|starting) die "job '$name' is still $st after ${grace}s + 10 s; the stop request stays (the wrapper will act on it)" 1 ;; esac
  log "stopped '$name'; state: $st"
}

forget_job(){ # under the lock; refuses a job that is still alive
  local name="$1" st; st=$(real_state "$name")
  case "$st" in running|starting) printf '%s\n' "$st"; return 1 ;; esac
  rm -f "$(sfile "$name")" "$(lfile "$name")" "$(afile "$name")" "$(xfile "$name")"
}
cmd_rm(){
  local name="${1:-}" st
  [ -n "$name" ] || die "usage: agent-job rm NAME" 2
  need_job "$name"
  if ! st=$(locked forget_job "$name"); then die "job '$name' is ${st:-busy}: agent-job stop $name first" 1; fi
  log "forgot '$name'"
}

cmd_attach(){
  local name="${1:-}" win=""
  server_up || no_server
  if [ -n "$name" ]; then need_job "$name"; win=$(status_get "$(sfile "$name")" pane); fi   # a pane id (%N) names its window exactly
  [ -z "$win" ] || tm select-window -t "$win" 2>/dev/null
  exec tmux -L "$SOCK" attach -r -t "=$SESS"   # read-only: keystrokes never reach a job
}

case "${1:-}" in
  start)  shift; cmd_start "$@" ;;
  list)   cmd_list ;;
  status) shift; cmd_status "$@" ;;
  log)    shift; cmd_log "$@" ;;
  stop)   shift; cmd_stop "$@" ;;
  rm)     shift; cmd_rm "$@" ;;
  attach) shift; cmd_attach "$@" ;;
  server) cmd_server ;;
  _run)   shift; cmd_run "$@" ;;
  *) echo "usage: agent-job start NAME [--cwd DIR] -- CMD... | list | status NAME | log NAME [-n N] [-f] | stop NAME [--grace S] | rm NAME | attach [NAME] | server" >&2; exit 2 ;;
esac
