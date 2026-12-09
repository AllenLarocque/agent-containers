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
# Jobs end when the container stops. State lives in $AGENT_JOB_DIR (default /workspace/.agent-jobs).
set -uo pipefail
log(){ printf '[agent-job] %s\n' "$*"; }
die(){ log "$1" >&2; exit "${2:-1}"; }
SOCK="${AGENT_JOB_SOCKET:-jobs}"           # tmux socket name (AGENT_JOB_SOCKET: tests only)
SESS=jobs
DIR="${AGENT_JOB_DIR:-/workspace/.agent-jobs}"
SELF="$(readlink -f "${BASH_SOURCE[0]}")"  # the pane runs this same file again, so tests work from the repo
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'

# `=` makes tmux match names exactly; without it a target is a prefix match.
tm(){ tmux -L "$SOCK" "$@"; }
server_up(){ tm has-session -t "=$SESS" 2>/dev/null; }
no_server(){
  die "the job server is not running. The container's main process restarts it within 30 s; if it stays down, restart the container (agent-up up <project>), or from the host: docker exec -u agent <container> agent-job server" 3
}

# A server started below a T3 or Claude/Codex process would be recorded by T3 and killed, with every job,
# at the next idle release. Walk the parents and refuse.
agent_ancestor(){
  local p=$$ stat rest f args a0 a1 hit a
  while [ "$p" -gt 1 ]; do
    # Fail closed: a parent we cannot read might be T3.
    stat=$(<"/proc/$p/stat") 2>/dev/null || { printf 'an unreadable process (%s)\n' "$p"; return 0; }
    rest=${stat##*) }; read -ra f <<<"$rest"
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
    p=${f[1]:-0}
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
dec(){ [[ $1 =~ ^[0-9]{1,9}$ ]] || return 1; printf '%s\n' "$((10#$1))"; }
# The wrapper writes its record only while the record is still its own run (not removed or replaced).
run_set(){ local run="$1" name="$2"; shift 2; [ "$(status_get "$(sfile "$name")" run)" = "$run" ] && status_set "$(sfile "$name")" "$@"; }
now_us(){ printf '%s\n' "${EPOCHREALTIME//[.,]/}"; }   # microseconds: deadlines must not be a second short
# Test-only hooks (a delayed wrapper, a short start wait), honoured only on a test socket like the bypass.
test_socket(){ [ -n "${AGENT_JOB_SOCKET:-}" ] && [ "$AGENT_JOB_SOCKET" != jobs ]; }
now_iso(){ date -Iseconds; }
now_epoch(){ date +%s; }

# Status files are `key=value` lines, never sourced or eval'ed. Writers replace the whole file with mv,
# so a reader never sees half a file. $1 = file, rest = key=value pairs to set (others are kept).
status_set(){
  local f="$1" tmp line k kv skip; shift
  tmp="$f.tmp.$$"
  {
    if [ -f "$f" ]; then
      while IFS= read -r line; do
        k=${line%%=*}; skip=0
        for kv in "$@"; do [ "${kv%%=*}" = "$k" ] && skip=1; done
        [ "$skip" = 1 ] || printf '%s\n' "$line"
      done <"$f"
    fi
    printf '%s\n' "$@"
  } >"$tmp" && mv -f "$tmp" "$f"
}
status_get(){ # $1 = file, $2 = key; prints the value (empty when absent)
  local k v
  [ -f "$1" ] || return 0
  while IFS='=' read -r k v; do [ "$k" = "$2" ] && { printf '%s\n' "$v"; return 0; }; done <"$1"
  return 0
}
pid_start(){ # field 22 of /proc/PID/stat; counted after the ")" because the command name may hold spaces
  local s rest f
  s=$(<"/proc/$1/stat") 2>/dev/null || return 1
  rest=${s##*) }; read -ra f <<<"$rest"; printf '%s\n' "${f[19]}"
}
# A wrapper is identified by pid + start time, as a job is: a reused pid is not our wrapper.
wrapper_alive(){ # $1 = status file
  local wp ws; wp=$(status_get "$1" wrapper_pid); ws=$(status_get "$1" wrapper_start)
  [ -n "$wp" ] && [ -n "$ws" ] && [ "$(pid_start "$wp" 2>/dev/null)" = "$ws" ]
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
  local name="$1" run="$2" cwd="$3" f tmp td=""; shift 3
  f=$(sfile "$name")
  [ ! -e "$f" ] || return 1
  tmp="$DIR/$name.tmp.$$"
  if ! { printf '%s\0' "$@" >"$tmp" && mv -f "$tmp" "$(afile "$name")" && : >"$(lfile "$name")"; }; then
    rm -f "$tmp" "$(afile "$name")"; return 2
  fi
  rm -f "$(xfile "$name")"      # a stale stop request must not stop this run
  if test_socket && [[ ${AGENT_JOB_TEST_ONLY_WRAPPER_DELAY:-} =~ ^[0-9]{1,3}$ ]]; then td="test_delay=$AGENT_JOB_TEST_ONLY_WRAPPER_DELAY"; fi
  { printf 'state=starting\nrun=%s\nstarted=%s\nstarted_epoch=%s\ncwd=%s\n' "$run" "$(now_iso)" "$(now_epoch)" "$cwd"
    [ -z "$td" ] || printf '%s\n' "$td"
    printf 'command='; printf '%q ' "$@"; printf '\n'; } >"$tmp" && mv -f "$tmp" "$f" \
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
  local name="${1:-}" cwd="$PWD" win run rc st f i tries=50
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
  [ "$rc" = 0 ] || die "cannot create the job's files in $DIR (is there a folder where $name.log or $name.argv should be?)" 1
  # tmux gets only values this script made: it treats an argument of exactly `;` as a command separator
  # and format-expands -c, so neither the command nor the folder goes through it. The wrapper reads them
  # from the files.
  if ! win=$(tm new-window -d -t "=$SESS:" -n "${name//./_}" -- "$SELF" _run "$DIR" "$name" "$run" 2>&1); then
    locked drop_job "$name" "$run"; die "tmux could not start the job: $win" 1
  fi
  f=$(sfile "$name")
  if test_socket && [[ ${AGENT_JOB_TEST_ONLY_START_WAIT:-} =~ ^[0-9]{1,3}$ ]]; then tries=$AGENT_JOB_TEST_ONLY_START_WAIT; fi
  for ((i = 0; i < tries; i++)); do   # until the wrapper has claimed the run
    [ -z "$(status_get "$f" wrapper_pid)" ] && [ "$(status_get "$f" state)" = starting ] || break; sleep 0.1
  done
  # Still unclaimed: fail it, under the lock. The wrapper claims under the same lock and only a record
  # that still says `starting`, so a late wrapper cannot run a start that has been given up.
  if [ -z "$(status_get "$f" wrapper_pid)" ] && [ "$(status_get "$f" state)" = starting ]; then
    if locked unclaimed_fail "$name" "$run"; then
      die "job '$name' did not start: its wrapper never ran (is the job server healthy?). It will not run later. Forget it: agent-job rm $name" 1
    fi
  fi
  for _ in $(seq 1 50); do   # claimed: wait for the pid to be published
    [ "$(status_get "$f" state)" = starting ] || break; sleep 0.1
  done
  st=$(status_get "$f" state)
  case "$st" in
    failed) die "job '$name' did not start: $(status_get "$f" reason). Forget it: agent-job rm $name" 1 ;;
    stopped) die "job '$name' was stopped before it started" 1 ;;
  esac
  log "started '$name' (pid $(status_get "$f" pid)); log: $(lfile "$name")"
}

# Wrapper claims its run under the lock: only a record that is still `starting`, with this run id and no
# wrapper yet. $1 name, $2 run, $3 wrapper pid, $4 wrapper start time.
claim_run(){
  local f; f=$(sfile "$1")
  [ "$(status_get "$f" run)" = "$2" ] && [ "$(status_get "$f" state)" = starting ] && [ -z "$(status_get "$f" wrapper_pid)" ] || return 1
  status_set "$f" "wrapper_pid=$3" "wrapper_start=$4"
}
stop_mark(){ # $1 name, $2 run: prints the grace time if a stop was requested for this run
  local m; m=$(head -n 2 "$(xfile "$1")" 2>/dev/null | tr '\n' ' ') || return 1
  [ "${m%% *}" = "$2" ] || return 1
  m=${m#* }; m=${m%% *}; [[ $m =~ ^[0-9]{1,6}$ ]] || m=10
  printf '%s\n' "$((10#$m))"
}

# The pane's process (internal). Owns one job, and its process group, from start to end, and writes its
# record. $1 folder, $2 name, $3 run id. It waits by polling, never by an interruptible `wait`, so a
# signal or a stop request can neither be missed nor change the job's recorded status.
cmd_run(){
  DIR="$1"
  local name="$2" run="$3" pid="" rc st f lf start_epoch ended_epoch sig i g s gf=()
  local cwd grace=10 argv=() acted=0 killed=0 deadline=0 tailpid="" flag=0 td
  f=$(sfile "$name"); lf=$(lfile "$name")
  trap 'flag=1' HUP INT TERM   # pane closed, or TERM: handled in the poll loop, as a stop with a 10 s grace
  td=$(status_get "$f" test_delay); if test_socket && [[ $td =~ ^[0-9]{1,3}$ ]]; then sleep "$td"; fi
  # Claim, or do nothing: a start that gave up (or a removed record) must never run its command.
  locked claim_run "$name" "$run" "$$" "$(pid_start "$$")" || return 0
  cwd=$(status_get "$f" cwd)
  if g=$(stop_mark "$name" "$run") || [ "$flag" = 1 ]; then
    locked run_set "$run" "$name" state=stopped "reason=stopped before start" "ended=$(now_iso)"; return 0
  fi
  mapfile -d '' -t argv 2>/dev/null <"$(afile "$name")"
  if [ "${#argv[@]}" = 0 ] || ! cd -- "$cwd" 2>/dev/null; then
    locked run_set "$run" "$name" state=failed "reason=cannot start in '$cwd' (folder gone, or no command recorded)" "ended=$(now_iso)"
    return 0
  fi
  start_epoch=$(status_get "$f" started_epoch)
  # The job is its own session and process group (pgid = pid), so signals go to the whole group and
  # Ctrl-C or a closing pane never reaches it directly. In a non-interactive shell `setsid cmd &` runs
  # setsid in a plain child that is not a group leader, so setsid execs directly: $! is the job's pid and
  # becomes the group's pgid. Bash starts background children with INT and QUIT ignored, and exec keeps
  # that; env puts them back to the default so the job behaves as it would in a terminal.
  setsid env --default-signal=INT,QUIT -- "${argv[@]}" </dev/null >>"$lf" 2>&1 &
  pid=$!
  # `running` is published only once the group exists, so a signal to -pid always has a target.
  for ((i = 0; i < 40; i++)); do
    s=$(<"/proc/$pid/stat") 2>/dev/null || break
    s=${s##*) }; read -ra gf <<<"$s"; [ "${gf[2]:-}" = "$pid" ] && break; sleep 0.05   # field 5 (pgrp)
  done
  if ! locked run_set "$run" "$name" state=running "pane=${TMUX_PANE:-}" "pid=$pid" "pid_start=$(pid_start "$pid" 2>/dev/null)"; then
    kill -KILL -- "-$pid" 2>/dev/null; return 0   # the record was removed while we started: do not run unrecorded
  fi
  # What the pane shows: the log, as it grows, until the job ends.
  tail --pid="$pid" -n +1 -f "$lf" 2>/dev/null &
  tailpid=$!
  # Poll until the job's own process is gone. kill -0 fails as soon as bash has reaped it.
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$acted" = 0 ]; then
      g=""; if [ "$flag" = 1 ]; then g=10; else g=$(stop_mark "$name" "$run") || g=""; fi
      if [ -n "$g" ]; then
        acted=1; grace=$g; deadline=$(( $(now_us) + grace * 1000000 ))
        kill -TERM -- "-$pid" 2>/dev/null
      fi
    elif [ "$killed" = 0 ] && [ "$(now_us)" -ge "$deadline" ]; then
      killed=1; kill -KILL -- "-$pid" 2>/dev/null
    fi
    sleep 0.5
  done
  # The leader is gone and collected: its real status, once. (127 stays 127: nothing here interrupts wait.)
  wait "$pid" 2>/dev/null; rc=$?
  # We own the group until it is empty: whatever the leader left behind gets TERM, then KILL at the
  # deadline (the stop's grace, or 10 s). Until then the record stays `running`, so nothing can reuse the name.
  if kill -0 -- "-$pid" 2>/dev/null; then
    [ "$acted" = 1 ] || deadline=$(( $(now_us) + grace * 1000000 ))
    kill -TERM -- "-$pid" 2>/dev/null
    for ((i = 0; i < 1000; i++)); do
      kill -0 -- "-$pid" 2>/dev/null || break
      if [ "$killed" = 0 ] && [ "$(now_us)" -ge "$deadline" ]; then killed=1; kill -KILL -- "-$pid" 2>/dev/null; fi
      sleep 0.2
    done
  fi
  ended_epoch=$(now_epoch); st=exited; [ "$acted" = 1 ] && st=stopped
  sig=""; [ "$rc" -gt 128 ] && sig=$(kill -l $((rc - 128)) 2>/dev/null)
  locked run_set "$run" "$name" "state=$st" "exit=$rc" "signal=${sig#SIG}" "ended=$(now_iso)" "ended_epoch=$ended_epoch" "wall_seconds=$((ended_epoch - ${start_epoch:-ended_epoch}))"
  sleep 0.3; kill "$tailpid" 2>/dev/null   # let tail print the last lines
  return 0
}

cmd_list(){
  local f n st row
  [ -d "$DIR" ] || { log "no jobs"; return 0; }
  for f in "$DIR"/*.status; do
    [ -e "$f" ] || { log "no jobs"; return 0; }
    n=${f##*/}; n=${n%.status}
    st=$(real_state "$n"); row=$(status_get "$f" signal); [ -n "$row" ] || row=$(status_get "$f" exit)
    printf '%-20s %-8s %-25s %-6s %-6s %s\n' "$n" "$st" "$(status_get "$f" started)" "${row:--}" \
      "$(status_get "$f" wall_seconds)" "$(status_get "$f" command | cut -c1-60)"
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
mark_stop(){ # $1 name, $2 run, $3 grace
  [ "$(status_get "$(sfile "$1")" run)" = "$2" ] || return 1
  printf '%s\n%s\n' "$2" "$3" >"$(xfile "$1").tmp" && mv -f "$(xfile "$1").tmp" "$(xfile "$1")"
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
  locked mark_stop "$name" "$run" "$grace" || die "job '$name' changed while stopping: look again (agent-job status $name)" 1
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
