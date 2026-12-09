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
    stat=$(<"/proc/$p/stat") 2>/dev/null || return 1
    rest=${stat##*) }; read -ra f <<<"$rest"
    args=(); mapfile -d '' -t args <"/proc/$p/cmdline" 2>/dev/null
    a0=${args[0]:-}; a0=${a0##*/}; a1=${args[1]:-}; a1=${a1##*/}; hit=""
    case "$a0" in claude|codex) hit="$a0" ;; esac
    case "$a0" in
      node|bun) case "${args[1]:-}" in *claude-code*|*@openai/codex*|*/claude|*/codex) hit="$a1" ;; esac ;;
    esac
    if [ "$a0" = t3 ] || { [ "$a0" = node ] && [ "$a1" = t3 ]; }; then
      for a in "${args[@]:1}"; do [ "$a" = serve ] && hit="t3 serve"; done
    fi
    if [ -n "$hit" ]; then printf '%s\n' "$hit"; return 0; fi
    p=${f[1]}
  done
  return 1
}

valid_name(){ [[ $1 =~ $NAME_RE ]] || die "bad job name '$1': 1-64 characters of A-Z a-z 0-9 . _ -, starting with a letter or digit" 2; }
sfile(){ printf '%s/%s.status' "$DIR" "$1"; }
lfile(){ printf '%s/%s.log' "$DIR" "$1"; }
xfile(){ printf '%s/%s.stop' "$DIR" "$1"; }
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
# The recorded state, unless it says running/starting and the process is gone (container restarted, or
# the server died): then `lost`.
real_state(){
  local f st pid ps se
  f=$(sfile "$1"); st=$(status_get "$f" state)
  case "$st" in
    running)
      pid=$(status_get "$f" pid); ps=$(status_get "$f" pid_start)
      [ -n "$pid" ] && [ "$(pid_start "$pid" 2>/dev/null)" = "$ps" ] || st=lost ;;
    starting)
      se=$(status_get "$f" started_epoch)
      [ "$(( $(now_epoch) - ${se:-0} ))" -le 10 ] || st=lost ;;
  esac
  printf '%s\n' "${st:-unknown}"
}
need_job(){ valid_name "$1"; [ -f "$(sfile "$1")" ] || die "no job named '$1' (agent-job list)" 1; }

cmd_server(){
  if [ "${AGENT_JOB_TEST_ANY_PARENT:-}" != 1 ]; then
    local who; if who=$(agent_ancestor); then
      die "refusing to start the job server below $who: T3 would kill it, and every job, at the next idle release. The container's main process restarts it within 30 s; otherwise restart the container (agent-up up <project>), or from the host: docker exec -u agent <container> agent-job server" 3
    fi
  fi
  server_up && return 0
  tm -f /dev/null new-session -d -s "$SESS" -n holder sleep infinity 2>/dev/null || server_up || die "could not start the tmux job server" 1
  tm set-option -s exit-empty off; tm set-option -g remain-on-exit off   # keep the server up with no jobs
  log "job server started (socket $SOCK)"
}

cmd_start(){
  local name="${1:-}" cwd="$PWD" tmp win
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
  server_up || no_server   # never start a server from here: it would sit below the caller
  mkdir -p "$DIR" || die "cannot create $DIR"
  [ -e "$DIR/.gitignore" ] || printf '*\n' >"$DIR/.gitignore"   # /workspace is often a git repo
  # Exclusive create (ln fails if the name exists), so two starts of one name cannot both win.
  tmp="$(sfile "$name").new.$$"
  { printf 'state=starting\nstarted=%s\nstarted_epoch=%s\ncwd=%s\ncommand=' "$(now_iso)" "$(now_epoch)" "$cwd"; printf '%q ' "$@"; printf '\n'; } >"$tmp"
  if ! ln "$tmp" "$(sfile "$name")" 2>/dev/null; then
    rm -f "$tmp"; die "job '$name' already exists ($(real_state "$name")). Forget it first: agent-job rm $name" 1
  fi
  rm -f "$tmp"
  : >>"$(lfile "$name")"
  # tmux execs the arguments without a shell. The pane runs this script's internal _run, which owns the job.
  if ! win=$(tm new-window -d -t "=$SESS:" -n "${name//./_}" -c "$cwd" -- "$SELF" _run "$DIR" "$name" "$@" 2>&1); then
    rm -f "$(sfile "$name")"; die "tmux could not start the job: $win" 1
  fi
  for _ in $(seq 1 50); do   # until the pane's wrapper has recorded the pid
    [ "$(status_get "$(sfile "$name")" state)" = starting ] || break; sleep 0.1
  done
  log "started '$name' (pid $(status_get "$(sfile "$name")" pid)); log: $(lfile "$name")"
}

# The pane's process (internal). Owns one job from start to end and writes its record.
cmd_run(){
  local dir="$1" name="$2" pid="" rc st f lf start_epoch ended_epoch sig stopreq=0 watch="" tailpid=""
  shift 2
  f="$dir/$name.status"; lf="$dir/$name.log"
  # The job is its own session and process group (pgid = pid), so `stop` signals the whole group and
  # Ctrl-C or a closing pane never reaches it directly. A closing pane (HUP) or TERM is passed on as TERM.
  on_signal(){
    stopreq=1
    [ -z "$pid" ] || kill -TERM -- "-$pid" 2>/dev/null
    # A job that ignores TERM must not outlive its pane for ever.
    [ -n "$watch" ] || { ( sleep 30; kill -KILL -- "-$pid" 2>/dev/null ) </dev/null >/dev/null 2>&1 & watch=$!; }
  }
  trap on_signal HUP INT TERM
  # In a non-interactive shell `setsid cmd &` runs setsid in a plain child that is not a group leader,
  # so setsid execs directly: $! is the job's pid, and it is the group's pgid. Bash starts background
  # children with INT and QUIT ignored, and exec keeps that; env puts them back to the default so the
  # job (and what it starts) behaves as it would in a terminal.
  setsid env --default-signal=INT,QUIT -- "$@" </dev/null >>"$lf" 2>&1 &
  pid=$!
  start_epoch=$(status_get "$f" started_epoch)
  status_set "$f" state=running "pane=${TMUX_PANE:-}" "pid=$pid" "pid_start=$(pid_start "$pid" 2>/dev/null)"
  # What the pane shows: the log, as it grows, until the job ends.
  tail --pid="$pid" -n +1 -f "$lf" 2>/dev/null &
  tailpid=$!
  while :; do
    wait "$pid"; rc=$?
    kill -0 "$pid" 2>/dev/null || break   # a trapped signal also ends `wait`; a zombie still answers
  done
  [ -z "$watch" ] || kill "$watch" 2>/dev/null
  [ -f "$dir/$name.stop" ] && stopreq=1
  ended_epoch=$(now_epoch); st=exited; [ "$stopreq" = 1 ] && st=stopped
  sig=""; [ "$rc" -gt 128 ] && sig=$(kill -l $((rc - 128)) 2>/dev/null)
  status_set "$f" "state=$st" "exit=$rc" "signal=${sig#SIG}" "ended=$(now_iso)" "ended_epoch=$ended_epoch" "wall_seconds=$((ended_epoch - ${start_epoch:-ended_epoch}))"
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
      -n) [[ ${2:-} =~ ^[0-9]+$ ]] || die "-n needs a number" 2; n="$2"; shift 2 ;;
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

cmd_stop(){
  local name="${1:-}" grace=30 f pid i sent=TERM
  [ -n "$name" ] || die "usage: agent-job stop NAME [--grace SECONDS]" 2
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --grace) [[ ${2:-} =~ ^[0-9]+$ ]] || die "--grace needs whole seconds" 2; grace="$2"; shift 2 ;;
      *) die "unexpected '$1'" 2 ;;
    esac
  done
  need_job "$name"; f=$(sfile "$name")
  [ "$(real_state "$name")" = running ] || die "job '$name' is not running ($(real_state "$name"))" 1
  pid=$(status_get "$f" pid)
  : >"$(xfile "$name")"   # the pane's wrapper reads this, so the end is recorded as stopped. A separate file: no two writers on the status file.
  kill -TERM -- "-$pid" 2>/dev/null
  for ((i = 0; i < grace * 5; i++)); do
    kill -0 -- "-$pid" 2>/dev/null || break; sleep 0.2
  done
  if kill -0 -- "-$pid" 2>/dev/null; then
    kill -KILL -- "-$pid" 2>/dev/null; sent="TERM, then KILL after ${grace}s"
  fi
  for _ in $(seq 1 50); do   # the wrapper records the result
    case "$(status_get "$f" state)" in running|starting) sleep 0.1 ;; *) break ;; esac
  done
  log "stopped '$name' (sent $sent); state: $(real_state "$name")"
}

cmd_rm(){
  local name="${1:-}" st
  [ -n "$name" ] || die "usage: agent-job rm NAME" 2
  need_job "$name"; st=$(real_state "$name")
  case "$st" in running|starting) die "job '$name' is $st: agent-job stop $name first" 1 ;; esac
  rm -f "$(sfile "$name")" "$(lfile "$name")" "$(xfile "$name")"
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
