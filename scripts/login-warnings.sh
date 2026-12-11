#!/usr/bin/env bash
# Read the Claude-login file that bin/agent-logins writes on the host each Monday, and print what the
# owner must act on. Run by the weekly update agent (docs/agents/update-agent.md, step 1b).
#   login-warnings.sh [FILE]          FILE default: /opt/memory/status/claude-logins.tsv
#   login-warnings.sh --body [FILE]   print the issue body (Markdown) instead; nothing if nothing to report
# Lines (empty output = nothing to report):
#   DUE<TAB><name><TAB><YYYY-MM-DD>   the login may end on or before that date, which is within LOGIN_WARN_DAYS
#   OUT<TAB><name>                    logged out
#   UNKNOWN<TAB><name>                its sign-in end date could not be read
#   STALE<TAB><YYYY-MM-DD>            the file was last written that day, more than 8 days ago
#   MISSING                           no file (the host timer never ran, or the path moved)
#   BADLINES<TAB><n>                  n lines did not match the format and were ignored
# Env: LOGIN_WARN_DAYS (default 10), LOGINS_NOW (epoch seconds, default now; tests pin it).
# The file sits in the shared agent memory, which builder agents can write: it is UNTRUSTED. Only names
# matching a strict pattern and strict dates are ever printed; anything else is counted, never echoed.
set -euo pipefail

body=0
[ "${1:-}" != --body ] || { body=1; shift; }
FILE="${1:-/opt/memory/status/claude-logins.tsv}"
WARN_DAYS=${LOGIN_WARN_DAYS:-10}
NOW=${LOGINS_NOW:-$(date +%s)}
case $WARN_DAYS$NOW in *[!0-9]*|'') echo "login-warnings: LOGIN_WARN_DAYS and LOGINS_NOW must be integers" >&2; exit 1 ;; esac
NAME_RE='^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$'
DATE_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
today=$(date -u -d "@$NOW" +%Y-%m-%d)
limit=$(date -u -d "@$((NOW + WARN_DAYS * 86400))" +%Y-%m-%d)
stale=$(date -u -d "@$((NOW - 8 * 86400))" +%Y-%m-%d)

valid_date(){ [[ $1 =~ $DATE_RE ]] && [ "$(date -u -d "$1" +%Y-%m-%d 2>/dev/null)" = "$1" ]; }

report=()
if [ ! -f "$FILE" ]; then
  report+=("MISSING")
else
  bad=0 checked="" seen=" "
  while IFS=$'\t' read -r kind name state early late extra || [ -n "$kind" ]; do
    case $kind in
      '#'*|'') continue ;;
      checked)
        d=${name%%T*}
        if [ -z "$checked" ] && [[ $name =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] && valid_date "$d"; then checked=$d; else bad=$((bad+1)); fi ;;
      login)
        if [ -n "${extra:-}" ] || ! [[ $name =~ $NAME_RE ]] || [[ $seen == *" $name "* ]]; then bad=$((bad+1)); continue; fi
        case $state in
          ok)
            if valid_date "$early" && valid_date "$late" && [[ ! $late < $early ]]; then
              seen+="$name "
              [[ $early > $limit ]] || report+=("DUE"$'\t'"$name"$'\t'"$early")
            else bad=$((bad+1)); fi ;;
          out|unknown)
            if [ "$early" = - ] && [ "$late" = - ]; then
              seen+="$name "
              if [ "$state" = out ]; then report+=("OUT"$'\t'"$name"); else report+=("UNKNOWN"$'\t'"$name"); fi
            else bad=$((bad+1)); fi ;;
          *) bad=$((bad+1)) ;;
        esac ;;
      *) bad=$((bad+1)) ;;
    esac
  done < "$FILE"
  if [ -z "$checked" ]; then report+=("STALE"$'\t'"unknown")
  elif [[ $checked < $stale ]]; then report+=("STALE"$'\t'"$checked"); fi
  [ "$bad" -eq 0 ] || report+=("BADLINES"$'\t'"$bad")
fi

[ "${#report[@]}" -gt 0 ] || exit 0
if [ "$body" -eq 0 ]; then printf '%s\n' "${report[@]}"; exit 0; fi

# --body: the issue body. The last line is a fingerprint of the items (not of the dates the file was
# checked), so the agent can tell "already reported" from "something changed" by comparing one line.
fp=$(printf '%s\n' "${report[@]}" | sha256sum | cut -c1-16)
{
  echo "### Why you're getting this"
  echo "The weekly check of Claude Code logins (\`bin/agent-logins\` on the host) found logins that end soon or need attention. A \`/login\` lasts a fixed ~28 days, however much it is used."
  echo
  echo "### What to do"
  for r in "${report[@]}"; do
    IFS=$'\t' read -r k a b <<<"$r"
    case $k in
      DUE) if [[ $b < $today ]] || [ "$b" = "$today" ]; then echo "- \`$a\`: may end any time now (from $b). Run \`/login\` in it."
           else echo "- \`$a\`: may end from $b. Run \`/login\` in it before then."; fi ;;
      OUT) echo "- \`$a\`: logged out. Run \`/login\` in it." ;;
      UNKNOWN) echo "- \`$a\`: its sign-in end date could not be read (older Claude Code, or not a Claude login). Check \`claude auth status --text\` in it." ;;
      STALE) echo "- The login file was last written on $a, so these dates may be out of date. Check the host timer: \`systemctl --user list-timers agent-logins.timer\`." ;;
      MISSING) echo "- No login file at \`/opt/memory/status/claude-logins.tsv\`. On the host, run \`bin/agent-logins install-timer\`." ;;
      BADLINES) echo "- $a line(s) of the login file did not match its format and were ignored." ;;
    esac
  done
  echo
  echo "Close this issue when done. A new one opens only when this list changes (a closed issue with the same list is treated as seen)."
  echo
  echo "login-check: $fp"
  echo
  echo "🤖 Generated with [Claude Code](https://claude.com/claude-code)"
}
