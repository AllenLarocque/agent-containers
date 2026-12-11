#!/usr/bin/env bash
# Tests for the pinned plugins: images/base/agent-plugins/fetch-plugins.sh (build time; local git repos
# served as file://, no network) and scripts/plugin-candidates.sh (gh stubbed with fixtures).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
FETCH="$ROOT/images/base/agent-plugins/fetch-plugins.sh"
CAND="$ROOT/scripts/plugin-candidates.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0 tab=$'\t'
ok(){ printf 'ok   %s\n' "$1"; }
bad(){ printf 'FAIL %s\n' "$1"; fail=1; }
expect(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1"; printf '  expected: %q\n  actual:   %q\n' "$2" "$3"; fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null   # file:// fetch by sha needs uploadpack.allowAnySHA1InWant on the served repo

# ---- fetch-plugins.sh ----
mkrepo(){ # mkrepo <owner/repo> <plugin.json content|marketplace> -> prints the commit sha
  local d="$T/gh/$1.git" w="$T/work/$1"
  mkdir -p "$w/.claude-plugin"
  if [ "$2" = marketplace ]; then echo '{"name":"predictiveecology-ai","plugins":[]}' > "$w/.claude-plugin/marketplace.json"
  else printf '%s\n' "$2" > "$w/.claude-plugin/plugin.json"; fi
  git -C "$w" init -q && git -C "$w" add -A && git -C "$w" commit -q -m init
  git clone -q --bare "$w" "$d" && git -C "$d" config uploadpack.allowAnySHA1InWant true
  git -C "$w" rev-parse HEAD
}
pe=$(mkrepo o/AI marketplace)
hud=$(mkrepo o/hud '{"name":"claude-hud","version":"1.2.3"}')
ts=$(mkrepo o/ts '{"name":"message-timestamps","version":"0.1.0"}')
export GITHUB_BASE="file://$T/gh"
P="$T/pins.tsv"
printf '# comment\npe-ai\to/AI\t%s\t-\tcommit\nclaude-hud\to/hud\t%s\t1.2.3\tversion\nmessage-timestamps\to/ts\t%s\t0.1.0\tversion\n' "$pe" "$hud" "$ts" > "$P"
run_fetch(){ rm -rf "$T/out" "$T/pe"; bash "$FETCH" "$1" "$T/out" "$T/pe" >/dev/null 2>"$T/err"; }

if run_fetch "$P"; then ok "fetch: good pins build"; else bad "fetch: good pins build"; cat "$T/err"; fi
expect "fetch: marketplace lists the plugins (not pe-ai)" "claude-hud ./claude-hud,message-timestamps ./message-timestamps" \
  "$(jq -r '[.plugins[] | "\(.name) \(.source)"] | join(",")' "$T/out/.claude-plugin/marketplace.json")"
expect "fetch: marketplace name" "agent-plugins" "$(jq -r .name "$T/out/.claude-plugin/marketplace.json")"
[ -f "$T/out/pins.tsv" ] && ok "fetch: pins.tsv copied" || bad "fetch: pins.tsv copied"
[ ! -e "$T/out/claude-hud/.git" ] && ok "fetch: plugin .git removed" || bad "fetch: plugin .git removed"
expect "fetch: pe-ai keeps .git at the pin" "$pe" "$(git -C "$T/pe" rev-parse HEAD)"

fails_with(){ # fails_with <name> <pattern> <pins content>
  printf '%s' "$3" > "$T/p2"
  if run_fetch "$T/p2"; then bad "$1 (succeeded)"; elif grep -q -- "$2" "$T/err"; then ok "$1"; else bad "$1"; cat "$T/err"; fi; }
fails_with "fetch: version mismatch fails" "says version" "$(printf 'pe-ai\to/AI\t%s\t-\tcommit\nclaude-hud\to/hud\t%s\t9.9.9\tversion\n' "$pe" "$hud")"
fails_with "fetch: short sha fails" "full 40-character" "$(printf 'claude-hud\to/hud\t%s\t1.2.3\tversion\n' "${hud:0:12}")"
fails_with "fetch: unknown commit fails" "cannot fetch" "$(printf 'claude-hud\to/hud\t%s\t1.2.3\tversion\n' "$(printf 'a%.0s' {1..40})")"
fails_with "fetch: name must match plugin.json" "plugin.json names" "$(printf 'superpowers\to/hud\t%s\t1.2.3\tversion\n' "$hud")"
fails_with "fetch: bad track fails" "track must be" "$(printf 'claude-hud\to/hud\t%s\t1.2.3\tlatest\n' "$hud")"
fails_with "fetch: odd repo fails" "bad repo" "$(printf 'claude-hud\to/../x\t%s\t1.2.3\tversion\n' "$hud")"
fails_with "fetch: extra column fails" "too many columns" "$(printf 'claude-hud\to/hud\t%s\t1.2.3\tversion\tX\n' "$hud")"

# ---- plugin-candidates.sh ----
BIN="$T/bin" FIX="$T/fix"; mkdir -p "$BIN" "$FIX"
cat > "$BIN/gh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = api ] || exit 2
path=$2
case $path in
  repos/*/commits\?*)   f=commits ;;
  repos/*/compare/*)    f=compare ;;
  repos/*/contents/*)   f=pluginjson ;;
  repos/*)              f=repo ;;
  *) echo "unexpected: $*" >&2; exit 2 ;;
esac
r=${path#repos/}; r=${r%%/compare*}; r=${r%%/commits*}; r=${r%%/contents*}; r=${r//\//_}
file="$FIX/$r.$f"
[ -f "$file" ] || { echo "no fixture $file" >&2; exit 1; }
shift 2
jqarg=""; while [ $# -gt 0 ]; do case $1 in --jq) jqarg=$2; shift 2 ;; -H) shift 2 ;; *) shift ;; esac; done
if [ -n "$jqarg" ]; then jq -r "$jqarg" "$file"; else cat "$file"; fi
STUB
chmod +x "$BIN/gh"
export FIX PATH="$BIN:$PATH" UPDATE_NOW; UPDATE_NOW=$(date -u -d 2026-12-11T00:00:00Z +%s)
S1=$(printf '1%.0s' {1..40}) S2=$(printf '2%.0s' {1..40}) S3=$(printf '3%.0s' {1..40}) S4=$(printf '4%.0s' {1..40})
commits(){ # commits <file> <sha date>... (newest first)
  local f=$1; shift; local a=(); while [ $# -gt 0 ]; do a+=("{\"sha\":\"$1\",\"commit\":{\"committer\":{\"date\":\"$2\"}}}"); shift 2; done
  (IFS=,; echo "[${a[*]}]") > "$FIX/$f"; }
for r in o_hud o_ts o_AI; do echo '{"default_branch":"main"}' > "$FIX/$r.repo"; done
# hud: newest commit too fresh (S4, Dec 10), S3 (Dec 5) eligible with version 1.3.0 -> NEW
commits o_hud.commits "$S4" 2026-12-10T12:00:00Z "$S3" 2026-12-05T00:00:00Z "$S1" 2026-11-01T00:00:00Z
echo '{"status":"ahead"}' > "$FIX/o_hud.compare"; echo '{"name":"claude-hud","version":"1.3.0"}' > "$FIX/o_hud.pluginjson"
# ts: eligible commit has the same version -> nothing
commits o_ts.commits "$S2" 2026-12-01T00:00:00Z "$S1" 2026-11-01T00:00:00Z
echo '{"status":"ahead"}' > "$FIX/o_ts.compare"; echo '{"name":"message-timestamps","version":"0.1.0"}' > "$FIX/o_ts.pluginjson"
# AI: track=commit, upstream diverged -> SKIP
commits o_AI.commits "$S2" 2026-12-01T00:00:00Z
echo '{"status":"diverged"}' > "$FIX/o_AI.compare"
printf 'pe-ai\to/AI\t%s\t-\tcommit\nclaude-hud\to/hud\t%s\t1.2.3\tversion\nmessage-timestamps\to/ts\t%s\t0.1.0\tversion\n' "$S1" "$S1" "$S1" > "$T/cp.tsv"
out=$(PINS="$T/cp.tsv" bash "$CAND")
expect "candidates: pinned lines" 3 "$(grep -c '^PLUGIN_PINNED' <<<"$out")"
expect "candidates: version move past the cooldown" "PLUGIN_NEW${tab}claude-hud${tab}1.3.0${tab}${S3}${tab}2026-12-05${tab}https://github.com/o/hud/compare/${S1}...${S3}" "$(grep '^PLUGIN_NEW' <<<"$out")"
grep -q "^PLUGIN_SKIP${tab}pe-ai${tab}pin is not an ancestor" <<<"$out" && ok "candidates: diverged upstream skipped" || bad "candidates: diverged upstream skipped"
grep -q "message-timestamps" <<<"$(grep -v PINNED <<<"$out")" && bad "candidates: same version is not a move" || ok "candidates: same version is not a move"
# track=commit moves on any newer eligible commit
echo '{"status":"ahead"}' > "$FIX/o_AI.compare"
expect "candidates: commit track" "PLUGIN_NEW${tab}pe-ai${tab}-${tab}${S2}${tab}2026-12-01${tab}https://github.com/o/AI/compare/${S1}...${S2}" "$(PINS="$T/cp.tsv" bash "$CAND" | grep "^PLUGIN_NEW${tab}pe-ai")"
# untrusted upstream: a junk version is never printed
echo '{"name":"claude-hud","version":"1.3.0; rm -rf /"}' > "$FIX/o_hud.pluginjson"
out=$(PINS="$T/cp.tsv" bash "$CAND")
grep -q 'rm -rf' <<<"$out" && bad "candidates: junk version never printed" || ok "candidates: junk version never printed"
grep -q "^PLUGIN_SKIP${tab}claude-hud${tab}no x.y.z" <<<"$out" && ok "candidates: junk version skipped" || bad "candidates: junk version skipped"
# a malformed pins line fails loudly
printf 'claude-hud\to/hud\tabc\t1.2.3\tversion\n' > "$T/bad.tsv"
PINS="$T/bad.tsv" bash "$CAND" >/dev/null 2>&1 && bad "candidates: malformed pins fail" || ok "candidates: malformed pins fail"
# the real pins.tsv parses
PINS="$ROOT/images/base/agent-plugins/pins.tsv" awk -F'\t' '!/^#/ && NF && NF!=5 {exit 1}' "$ROOT/images/base/agent-plugins/pins.tsv" \
  && ok "repo pins.tsv has 5 columns per line" || bad "repo pins.tsv has 5 columns per line"

exit "$fail"
