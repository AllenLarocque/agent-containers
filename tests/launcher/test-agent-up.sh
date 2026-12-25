#!/usr/bin/env bash
# Tests for bin/agent-up (spec §4, amended 2026-10-06). No real secrets: `op` and (for lifecycle
# commands) `docker` are stubs that record how they were called. Rendering checks use the REAL
# `docker compose config`. With TEMPLATE_IMAGE set (CI), a behavioural section starts the rendered
# sandbox against that built image.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
AU="$ROOT/bin/agent-up"
REAL_HOME="$HOME"
fail=0
check(){ # $1 label, rest = command that must succeed
  local d="$1" o; shift
  if o=$("$@" 2>&1); then echo "OK:   $d"; else echo "FAIL: $d"; printf '%s\n' "$o" | sed 's/^/        /'; annotate "$d"; fail=1; fi
}
refuses(){ # $1 label, $2 ERE the message must match, rest = command that must FAIL
  local d="$1" re="$2" rc=0 msg; shift 2
  msg=$("$@" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] && grep -Eq -- "$re" <<<"$msg"; then echo "OK:   $d"
  else echo "FAIL: $d (rc=$rc, want non-zero and /$re/)"; printf '%s\n' "$msg" | sed 's/^/        /'; annotate "$d"; fail=1; fi
}
# In GitHub Actions, also surface each failure as an annotation (readable via the checks API even
# where the raw log is not).
annotate(){ [ -z "${GITHUB_ACTIONS:-}" ] || echo "::error title=launcher test::FAIL: $1"; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
H="$T/home"; CFGROOT="$H/.config/agent-containers"
mkdir -p "$H/GitHub/spades.ai" "$T/bin" "$T/dstub"
OPLOG="$T/op.log"; DLOG="$T/docker.log"
H64=$(printf 'a%.0s' $(seq 64))
aun(){ au "$@" </dev/null; }   # no terminal on stdin, even when the suite itself runs at one
TOK=""        # fake service-account token; empty = unset for agent-up
AMBIENT=()    # extra (hostile) environment for a call

# stub op: `op run --env-file F -- CMD...` -> log, then exec CMD with a fake resolved secret
cat > "$T/bin/op" <<'STUB'
#!/usr/bin/env bash
echo "OP: $*" >> "$OPLOG"
if [ "${1-}" = whoami ]; then   # OP_NEEDS_SESSION: signed in only where the eval'd OP_SESSION_test=1 is in the environment
  sd="$(dirname "$OPLOG")"; [ ! -f "$sd/OP_SIGNED_OUT" ] || exit 1
  [ ! -f "$sd/OP_NEEDS_SESSION" ] || [ "${OP_SESSION_test-}" = 1 ] || exit 1; exit 0
fi
if [ "${1-}" = signin ]; then   # markers: OP_SIGNIN_FAIL -> exit 1; OP_SIGNIN_NOOP -> stays signed out
  sd="$(dirname "$OPLOG")"; [ ! -f "$sd/OP_SIGNIN_FAIL" ] || exit 1
  [ -f "$sd/OP_SIGNIN_NOOP" ] || { rm -f "$sd/OP_SIGNED_OUT"; : > "$sd/OP_NEEDS_SESSION"; }
  echo "export OP_SESSION_test=1"; exit 0
fi
if [ "${1-}" = read ]; then   # op read "op://Personal/agent-<n> service account/credential"
  n="${2#op://Personal/agent-}"; n="${n%% service account/*}"
  [ ! -f "$(dirname "$OPLOG")/OPREAD_FAIL_$n" ] || exit 1
  echo "sat-$n"; exit 0
fi
while [ $# -gt 0 ] && [ "$1" != "--" ]; do shift; done
shift
GH_TOKEN=fake-secret-value-123 exec "$@"
STUB
# stub docker: log the arguments and the environment that matters, succeed
cat > "$T/dstub/docker" <<'STUB'
#!/usr/bin/env bash
{ echo "ARGS: $*"
  echo "ENV: COMPOSE_FILE=${COMPOSE_FILE-<unset>} COMPOSE_PROFILES=${COMPOSE_PROFILES-<unset>} PROJECT_DIR=${PROJECT_DIR-<unset>} SPADES_AI_DIR=${SPADES_AI_DIR-<unset>} GH_TOKEN=${GH_TOKEN-<unset>}"
  echo "OPTOK: ${OP_SERVICE_ACCOUNT_TOKEN-<unset>}"
  [ -z "${CORE_API_KEY+x}" ] || echo "CORE: $CORE_API_KEY"   # only when set, so call-order checks see no extra line
} >> "$DLOG"
# the config root agent-up uses (for the generated overlays the stub reads: what Docker would mount)
croot="${AGENT_CONTAINERS_CONFIG:-$HOME/.config/agent-containers}"
case "$*" in
  "stop "*)   # WATCH (a path): log whether it existed when the container was stopped (call order vs folder creation)
    sd="$(dirname "$DLOG")"; [ ! -f "$sd/WATCH" ] || { if [ -e "$(cat "$sd/WATCH")" ]; then echo "WATCHED: exists"; else echo "WATCHED: absent"; fi >> "$DLOG"; } ;;
  "exec "*" /usr/bin/stat -c %d:%i -- "*)   # the folder a container sees at a target: the generated overlay's source for it, stat'ed
    sd="$(dirname "$DLOG")"; c="$2"; tgt="${*: -1}"   # STATBAD.<c>: a different folder (a swap Docker followed)
    if [ -f "$sd/STATBAD.$c" ]; then echo 0:0; exit 0; fi
    src="$(awk -v t="target: \"$tgt\"" '/^ *source: /{s=$0} /^ *target: /{l=$0; sub(/^ +/, "", l); if (l == t) {sub(/^ *source: "/, "", s); sub(/"$/, "", s); print s; exit}}' "$croot/${c%-agent-1}/.generated/"*.yaml 2>/dev/null)"
    [ -n "$src" ] && stat -c %d:%i -- "$src" ;;
  "inspect -f {{.State.Running}} "*)
    sd="$(dirname "$DLOG")"
    if { [ -f "$sd/RUNNING" ] && [ "$(cat "$sd/RUNNING")" = 0 ]; } || { [ -f "$sd/RUNNING.$4" ] && [ "$(cat "$sd/RUNNING.$4")" = 0 ]; }; then echo false; else echo true; fi ;;
  "inspect -f {{.Config.Image}} "*)   # the image reference a container was created from: $sd/cimage.<c>, else nothing
    sd="$(dirname "$DLOG")"; cat "$sd/cimage.$4" 2>/dev/null || true ;;
  "exec "*" ps -eo pid=,ppid=,etimes=,cputimes=,comm=,args=")   # first call: $sd/ps.<c>.1, second: .2 (per container: busy --all scans in parallel)
    sd="$(dirname "$DLOG")"; n=$(( $(cat "$sd/ps.$2.count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$sd/ps.$2.count"
    cat "$sd/ps.$2.$n" 2>/dev/null || true ;;
  *"agent-t3 projects")
    sd="$(dirname "$DLOG")"; cat "$sd/t3projects" 2>/dev/null || exit 2 ;;   # no file: an image that predates it
  *"agent-t3 pair"*)
    sd="$(dirname "$DLOG")"; n=$(( $(cat "$sd/pair.count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$sd/pair.count"
    if [ -f "$sd/PAIR_FAILS" ] && [ "$n" -le "$(cat "$sd/PAIR_FAILS")" ]; then exit 1; fi
    echo "token=fakeTok_123" ;;
  "inspect -f {{range .Config.Env}}{{println .}}{{end}} "*)
    sd="$(dirname "$DLOG")"; [ ! -f "$sd/proto.$4" ] || echo "T3_PROTOCOL=$(cat "$sd/proto.$4")" ;;
  "exec -u agent "*" sh -c command -v agent-job >/dev/null")   # an image without agent-job: $sd/NOJOB.<container>
    sd="$(dirname "$DLOG")"; [ ! -f "$sd/NOJOB.$4" ] || exit 1 ;;
  "exec "*" agent-job "*) echo "AGENT-JOB-OUTPUT" ;;
  "exec -u agent "*" t3 --version") echo "0.9.9" ;;
  "exec -u agent fetcher-agent-1 fetcherctl "*)   # fetcherctl's output: $sd/fetcherctl.out, exit code $sd/fetcherctl.rc
    sd="$(dirname "$DLOG")"; cat "$sd/fetcherctl.out" 2>/dev/null || true; exit "$(cat "$sd/fetcherctl.rc" 2>/dev/null || echo 0)" ;;
  "ps -a --filter name=^research-agent-1\$ --format {{.Names}}")   # does a research container exist? $sd/psa.research, else none
    sd="$(dirname "$DLOG")"; cat "$sd/psa.research" 2>/dev/null || true ;;
  "ps -a --filter volume=fetcher-profile --format {{.Names}}")      # who mounts the fetcher's profile volume: $sd/psa.fvol, else nobody
    sd="$(dirname "$DLOG")"; cat "$sd/psa.fvol" 2>/dev/null || true ;;
  "inspect -f {{range .Mounts}}"*)                                   # a container's bind sources: $sd/mounts.<c>, else its overlay's sources
    sd="$(dirname "$DLOG")"; c="${*: -1}"
    if [ -f "$sd/mounts.$c" ]; then cat "$sd/mounts.$c"; else sed -n 's/^ *source: "\(.*\)"$/\1/p' "$croot/${c%-agent-1}/.generated/"*.yaml 2>/dev/null || true; fi ;;
  "compose config --help")                                           # NO_ENV_FLAG: a Compose without config --no-env-resolution
    sd="$(dirname "$DLOG")"; echo "      --no-interpolate          Don't interpolate environment variables"
    [ -f "$sd/NO_ENV_FLAG" ] || echo "      --no-env-resolution       Don't resolve service env files" ;;
  "compose version") echo "Docker Compose version v0.0-stub" ;;
  "compose "*" config"|"compose "*" config --no-env-resolution")      # what compose renders for a project: $sd/rendered.<p>, else nothing
    sd="$(dirname "$DLOG")"; pn="$*"; pn="${pn#*-p }"; pn="${pn%% *}"
    if [ -f "$sd/RENDER_FAIL" ]; then echo "service \"agent\" refers to undefined volume nope: invalid compose project" >&2; echo "GH_TOKEN=${GH_TOKEN-<unset>}" >&2; exit 1; fi
    cat "$sd/rendered.$pn" 2>/dev/null || true ;;
  "compose "*" up -d"*)   # a test can make one project's `up` fail, or move its protocol marker
    sd="$(dirname "$DLOG")"; pn="$*"; pn="${pn#*-p }"; pn="${pn%% *}"
    [ ! -f "$sd/UPFAIL.$pn" ] || exit 1
    [ ! -f "$sd/proto.$pn-agent-1.new" ] || cp "$sd/proto.$pn-agent-1.new" "$sd/proto.$pn-agent-1" ;;
  "exec -u agent "*" claude --version")   # CLI_FAILS=N: the first N calls fail (CLIs still installing at container start)
    sd="$(dirname "$DLOG")"; n=$(( $(cat "$sd/cli.count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$sd/cli.count"
    if [ -f "$sd/CLI_FAILS" ] && [ "$n" -le "$(cat "$sd/CLI_FAILS")" ]; then exit 1; fi
    echo "9.9.9 (Claude Code)" ;;
  "exec -u agent "*" codex --version")
    sd="$(dirname "$DLOG")"
    if [ -f "$sd/CLI_FAILS" ] && [ "$(cat "$sd/cli.count" 2>/dev/null || echo 0)" -le "$(cat "$sd/CLI_FAILS")" ]; then exit 1; fi
    echo "codex-cli 8.8.8" ;;
esac
exit 0
STUB
chmod +x "$T/bin/op" "$T/dstub/docker"

# au: agent-up with a fake HOME, stub op + stub docker first on PATH, and only the token we choose
au(){ env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/dstub:$T/bin:$PATH" \
        ${TOK:+OP_SERVICE_ACCOUNT_TOKEN="$TOK"} "${AMBIENT[@]}" "$AU" "$@"; }
# aureal: agent-up with the fake HOME and the REAL docker CLI (for `config` rendering)
aureal(){ env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" DOCKER_CONFIG="$REAL_HOME/.docker" "${AMBIENT[@]}" "$AU" "$@"; }

P="$T/Demo.Proj"; mkdir -p "$P"; git -C "$P" init -q
NAME=demo-proj; CFG="$CFGROOT/$NAME"

# ---- init
check "agent-up parses" bash -n "$AU"
refuses "no arguments prints usage" 'usage:' au
refuses "init refuses a missing project dir" 'project directory not found' au init "$T/nope"
refuses "init --profile research refuses a project directory" 'takes no project directory' au init "$P" --profile research
refuses "init refuses an unknown image" 'base, gis or bio' au init "$P" --image foo
check "init succeeds" env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/dstub:$T/bin:$PATH" bash -c "umask 022; exec '$AU' init '$P'"
check "agent-memory dir created with mode 755 (not restricted by umask)" test "$(stat -c %a "$H/agent-memory")" = 755
check "config dir named by the normalised project name" test -d "$CFG"
check "config root mode 700" test "$(stat -c %a "$CFGROOT")" = 700
check "config dir mode 700" test "$(stat -c %a "$CFG")" = 700
for f in compose.yaml project.env allowlist project.conf; do
  check "init wrote $f (mode 600)" test "$(stat -c %a "$CFG/$f")" = 600
done
check "project.conf: absolute PROJECT_DIR" grep -qx "PROJECT_DIR=$(cd "$P" && pwd -P)" "$CFG/project.conf"
check "project.conf: PROJECT, PROFILE, IMAGE" \
  bash -c 'grep -qx "PROJECT=demo-proj" "$1" && grep -qx "PROFILE=builder" "$1" && grep -qx "IMAGE=gis" "$1"' _ "$CFG/project.conf"
check "project.conf: SPADES_AI_DIR and AGENT_MEMORY_DIR defaults" \
  bash -c 'grep -qx "SPADES_AI_DIR=$2/GitHub/spades.ai" "$1" && grep -qx "AGENT_MEMORY_DIR=$2/agent-memory" "$1"' _ "$CFG/project.conf" "$H"
check "project.conf: first project gets T3_PORT=3773" grep -qx "T3_PORT=3773" "$CFG/project.conf"
check "project.conf: T3_CONNECT=0 (T3 Connect is opt-in)" grep -qx "T3_CONNECT=0" "$CFG/project.conf"
check "project.conf: RESEARCH=0 (opt-in), RESEARCH_DIR=~/agent-research" \
  bash -c 'grep -qx "RESEARCH=0" "$1" && grep -qx "RESEARCH_DIR=$2/agent-research" "$1"' _ "$CFG/project.conf" "$H"
check "a builder init does not create the research exchange" test ! -e "$H/agent-research"
check "project.conf: RSTUDIO=0 (RStudio Server is opt-in)" grep -qx "RSTUDIO=0" "$CFG/project.conf"
check "project.conf: first project gets RSTUDIO_PORT=8787" grep -qx "RSTUDIO_PORT=8787" "$CFG/project.conf"
check "project.conf: SHARED_INPUTS=0 (the shared download folder is opt-in)" grep -qx "SHARED_INPUTS=0" "$CFG/project.conf"
check "project.env names this project's vault" grep -q "op://agent-$NAME/github-agent/token" "$CFG/project.env"
check "compose uses spades-gis by default, digest placeholder kept" \
  grep -qx "    image: ghcr.io/allenlarocque/spades-gis@sha256:REPLACE_WITH_DIGEST" "$CFG/compose.yaml"
check "repo seed CODEOWNERS copied into the project" grep -q "^\* @OWNER" "$P/.github/CODEOWNERS"
check "repo seed .gitignore copied into the project (incl. .Rproj.user/)" grep -qx ".Rproj.user/" "$P/.gitignore"
check "repo seed .gitignore ignores the shared download folder (inputs-shared/)" grep -qx "inputs-shared/" "$P/.gitignore"
check "repo seed gitleaks workflow copied into the project" grep -q "ghcr.io/gitleaks/gitleaks:v8.30.1" "$P/.github/workflows/gitleaks.yml"
check "no launcher, compose or env file written into the project" \
  bash -c '! ls -A "$1" | grep -Eqx "compose\.ya?ml|docker-compose\.ya?ml|up|\.env|\.devcontainer|project\.(env|conf)|allowlist"' _ "$P"
check "shared agent memory created as a git repo" test -d "$H/agent-memory/.git"
refuses "init never overwrites an existing config" 'already exists' au init "$P"
P2="$T/other"; mkdir -p "$P2/.github"; echo "* @me" > "$P2/.github/CODEOWNERS"
check "init --image bio --name Bio2" au init "$P2" --image bio --name Bio2
check "  ...existing CODEOWNERS kept" grep -qx '\* @me' "$P2/.github/CODEOWNERS"
check "  ...compose uses spades-bio" grep -q "spades-bio@sha256:" "$CFGROOT/bio2/compose.yaml"
check "  ...bio domains appended to the allowlist" grep -qx "mycoportal.org" "$CFGROOT/bio2/allowlist"
check "  ...second project gets the next free T3_PORT (3774)" grep -qx "T3_PORT=3774" "$CFGROOT/bio2/project.conf"
check "  ...and the next free RSTUDIO_PORT (8788)" grep -qx "RSTUDIO_PORT=8788" "$CFGROOT/bio2/project.conf"
check "project.conf (gis): FTP_HOSTS documented but commented out and empty (FTP is opt-in)" \
  bash -c 'grep -qx "#FTP_HOSTS=" "$1" && ! grep -q "^FTP_HOSTS" "$1"' _ "$CFG/project.conf"
check "project.conf (bio): FTP_HOSTS seeded COMMENTED OUT with ENA Webin; SRA named in the comment" \
  bash -c 'grep -qx "#FTP_HOSTS=webin2.ebi.ac.uk" "$1" && grep -q "^#.*ftp-private\.ncbi\.nlm\.nih\.gov" "$1" && ! grep -q "^FTP_HOSTS" "$1"' _ "$CFGROOT/bio2/project.conf"
check "  ...and the comment warns that FTP is cleartext" grep -q "^#.*CLEARTEXT" "$CFGROOT/bio2/project.conf"

# ---- init: symlinks, permissions, atomicity, names
SP1="$T/symproj1"; mkdir -p "$SP1/.github"; ln -s "$T/evil-target" "$SP1/.github/CODEOWNERS"
check "init succeeds with a dangling CODEOWNERS symlink" au init "$SP1" --name symproj1
check "  ...nothing written through the dangling symlink" test ! -e "$T/evil-target"
check "  ...the symlink is still a symlink" test -L "$SP1/.github/CODEOWNERS"
SP2="$T/symproj2"; mkdir -p "$SP2" "$T/evil-dir"; ln -s "$T/evil-dir" "$SP2/.github"
out2="$(au init "$SP2" --name symproj2 2>&1)" || { echo "FAIL: init with symlinked .github"; fail=1; }
check "  ...nothing written into the symlinked directory" test -z "$(ls -A "$T/evil-dir")"
check "  ...output says skipped" grep -q "skipped" <<<"$out2"
check "seed .gitignore copied with normal mode (644)" test "$(stat -c %a "$P/.gitignore")" = 644
noleft(){ local f; for f in "$CFGROOT"/.init.*; do [ -e "$f" ] && return 1; done; return 0; }
refuses "refusal: missing dir (again)" 'project directory not found' au init "$T/nope"
refuses "refusal: research with a project dir (again)" 'takes no project directory' au init "$P" --profile research --name zz
refuses "refusal: a builder named research" "'research' is reserved" au init "$P" --name research
refuses "refusal: an unknown profile" 'builder, research, processor, connector or fetcher' au init "$P" --profile foo --name zz
refuses "refusal: unknown image (again)" 'base, gis or bio' au init "$P" --image foo --name zz
refuses "refusal: a builder with --image research" 'research container, the paper processor and the Zotero connector only' au init "$P" --image research --name zz
refuses "--image foo still refused" '--image must be' au init "$P" --image foo --name zz
check "no .init.* leftovers after refusals and successes" noleft
check "no config dir for refused inits" test ! -e "$CFGROOT/zz"
check "config dirs are exactly the expected ones" test "$(ls -A "$CFGROOT" | sort | tr '\n' ' ')" = "bio2 demo-proj symproj1 symproj2 "
OD="$T/_Odd Name!"; mkdir -p "$OD"
check "init of '_Odd Name!' derives a letter-first name" au init "$OD"
check "  ...config is odd-name-" test -d "$CFGROOT/odd-name-"
XD="$T/xdir"; mkdir -p "$XD"
check "init --name .x" au init "$XD" --name .x
check "  ...config is x" test -d "$CFGROOT/x"
XD2="$T/xdir2"; mkdir -p "$XD2"; xinit="$(au init "$XD2" --name xtwo 2>&1)" || true
check "init's Next text: step 1 is 'pin the image: agent-up update xtwo', said once" \
  bash -c 'grep -qxF "  1. pin the image: agent-up update xtwo" <<<"$1" && [ "$(grep -c "agent-up update" <<<"$1")" -eq 1 ]' _ "$xinit"
rm -rf "$CFGROOT/xtwo" "$XD2"

# ---- up: pre-flight refusals (the stub docker must never be reached)
TOK=tok
refuses "up refuses an unknown project" 'no config' au up nosuch
refuses "up refuses the placeholder digest" 'not pinned to a real digest \(@sha256:<64 hex>\); pin it with: agent-up update demo-proj$' au up "$NAME"
sed -i "s/REPLACE_WITH_DIGEST/REPLACE_WITH_DIGEST_FROM_digests.md/" "$CFG/compose.yaml"
refuses "up refuses the old placeholder spelling too" 'not pinned to a real digest' au up "$NAME"
sed -i "s/REPLACE_WITH_DIGEST_FROM_digests.md/$H64/" "$CFG/compose.yaml"
cp "$CFG/compose.yaml" "$T/compose-img.bak"
sed -i -E "s|^( *image: *).*|\\1ghcr.io/allenlarocque/spades-research@sha256:$H64|" "$CFG/compose.yaml"
refuses "up refuses a builder pinned to spades-research" 'spades-research is for the research container, the paper processor and the Zotero connector only' au up "$NAME"
refuses "config refuses a builder pinned to spades-research" 'spades-research is for the research container, the paper processor and the Zotero connector only' au config "$NAME"
cp "$T/compose-img.bak" "$CFG/compose.yaml"
TOK=""; : > "$OPLOG"; : > "$DLOG"
check "up with no token: reads the project's own service-account item and starts" au up "$NAME"
check "  ...op calls, in order: whoami, read (that one item), run" \
  bash -c 'diff <(sed -E "s/^(OP: run) .*/\1/" "$1") <(printf "%s\n" "OP: whoami" "OP: read op://Personal/agent-$2 service account/credential" "OP: run")' _ "$OPLOG" "$NAME"
check "  ...op run got that token" grep -qx "OPTOK: sat-$NAME" "$DLOG"
check "  ...the container did not: no OP_ name and not the token in the passthrough file" \
  bash -c 'f="$1/.generated/env-passthrough.yaml"; [ -s "$f" ] && ! grep -q "OP_" "$f" && ! grep -qF "sat-$2" "$f"' _ "$CFG" "$NAME"
: > "$OPLOG"; : > "$DLOG"
touch "$T/OPREAD_FAIL_$NAME"
refuses "up with no token: a failed read dies naming the item and the runbook" \
  "op://Personal/agent-$NAME service account/credential.*1password-project-vault\.md" au up "$NAME"
check "  ...and reached neither op run nor compose up" \
  bash -c '! grep -q "^OP: run" "$1" && ! grep -q "up -d" "$2"' _ "$OPLOG" "$DLOG"
rm -f "$T/OPREAD_FAIL_$NAME"
touch "$T/OP_SIGNED_OUT"
refuses "up with no token, signed out, no terminal: dies with the sign-in message" 'not signed in' aun up "$NAME"
TOK=given-token; : > "$OPLOG"; : > "$DLOG"
au up "$NAME" >/dev/null 2>&1 && rc=0 || rc=$?
check "up with a token set: uses it; no whoami, no read (signed out does not matter)" \
  bash -c '[ "$1" -eq 0 ] && grep -q "^OP: run" "$2" && ! grep -qE "^OP: (whoami|read|signin)" "$2" && grep -qx "OPTOK: given-token" "$3"' _ "$rc" "$OPLOG" "$DLOG"
rm -f "$T/OP_SIGNED_OUT" "$OPLOG" "$DLOG"; TOK=tok
mv "$H/GitHub/spades.ai" "$H/GitHub/spades.ai.off"
refuses "up refuses a missing spades.ai dir" 'SPADES_AI_DIR directory not found' au up "$NAME"
mv "$H/GitHub/spades.ai.off" "$H/GitHub/spades.ai"
mv "$H/agent-memory" "$H/agent-memory.off"
refuses "up refuses a missing agent memory dir" 'AGENT_MEMORY_DIR directory not found' au up "$NAME"
mv "$H/agent-memory.off" "$H/agent-memory"
cp "$CFG/project.env" "$T/penv.bak"; echo 'API_KEY=supersecret-plaintext' >> "$CFG/project.env"
refuses "up refuses a plaintext value in project.env" 'only KEY=op://.*line number' au up "$NAME"
msg=$(au up "$NAME" 2>&1 || true)
check "  ...without echoing the value" bash -c '! grep -q supersecret <<<"$1"' _ "$msg"
cp "$T/penv.bak" "$CFG/project.env"
cp "$CFG/project.conf" "$T/pconf.bak"; sed -i "s|^PROJECT_DIR=.*|PROJECT_DIR=$H|" "$CFG/project.conf"
refuses "up refuses a workspace that contains the config dir" 'overlaps the config root' au up "$NAME"
cp "$T/pconf.bak" "$CFG/project.conf"
cp "$CFG/project.env" "$T/penv.bak"; echo 'PROJECT_DIR=op://v/i/f' >> "$CFG/project.env"
refuses "up refuses a reserved key name in project.env" 'reserved' au up "$NAME"
cp "$T/penv.bak" "$CFG/project.env"
cp "$CFG/project.conf" "$T/pconf.bak"; sed -i "s|^PROFILE=.*|PROFILE=research|" "$CFG/project.conf"
refuses "up refuses PROFILE=research on a project (only the shared research container)" 'only the shared research container' au up "$NAME"
cp "$T/pconf.bak" "$CFG/project.conf"
sed -i "s|^IMAGE=.*|IMAGE=foo|" "$CFG/project.conf"
refuses "up refuses an unknown IMAGE" 'IMAGE=foo.*base, gis or bio' au up "$NAME"
cp "$T/pconf.bak" "$CFG/project.conf"
sed -i "s|^PROJECT_DIR=.*|PROJECT_DIR=$ROOT|" "$CFG/project.conf"
refuses "up refuses a rw mount containing the launcher clone" 'overlaps the agent-containers clone .*agent could rewrite what the host runs. Use a separate agent-only clone' au up "$NAME"
sed -i "s|^PROJECT_DIR=.*|PROJECT_DIR=$CFGROOT|" "$CFG/project.conf"
refuses "up refuses a rw mount equal to the config root" 'overlaps the config root .*agent could rewrite what the host runs' au up "$NAME"
cp "$T/pconf.bak" "$CFG/project.conf"
mv "$CFG/allowlist" "$T/allowlist.off"
refuses "up refuses a missing allowlist" 'missing .*allowlist' au up "$NAME"
mv "$T/allowlist.off" "$CFG/allowlist"
# a rw source INSIDE (or equal to) a protected path is as bad as one containing it
mkdir -p "$CFG/.generated"
sed -i "s|^PROJECT_DIR=.*|PROJECT_DIR=$CFGROOT/bio2|" "$CFG/project.conf"
refuses "up refuses PROJECT_DIR inside the config root (another project's config)" 'PROJECT_DIR \(.*/bio2\) overlaps the config root ' au up "$NAME"
cp "$T/pconf.bak" "$CFG/project.conf"
sed -i "s|^PROJECT_DIR=.*|PROJECT_DIR=$CFG/.generated|" "$CFG/project.conf"
refuses "up refuses PROJECT_DIR inside this project's config (.generated)" 'PROJECT_DIR \(.*/\.generated\) overlaps the config root ' au up "$NAME"
cp "$T/pconf.bak" "$CFG/project.conf"
sed -i "s|^PROJECT_DIR=.*|PROJECT_DIR=$ROOT/bin|" "$CFG/project.conf"
refuses "up refuses PROJECT_DIR inside the agent-containers clone (bin)" 'PROJECT_DIR \(.*/bin\) overlaps the agent-containers clone ' au up "$NAME"
cp "$T/pconf.bak" "$CFG/project.conf"
sed -i "s|^SPADES_AI_DIR=.*|SPADES_AI_DIR=$ROOT|" "$CFG/project.conf"
refuses "up refuses SPADES_AI_DIR equal to the agent-containers clone" 'SPADES_AI_DIR \(.*\) overlaps the agent-containers clone ' au up "$NAME"
cp "$T/pconf.bak" "$CFG/project.conf"
# COMPOSE is the launcher's internal array: reserved; config validates project.env too
cp "$CFG/project.env" "$T/penv.bak"; echo 'COMPOSE=op://v/i/f' >> "$CFG/project.env"
refuses "config refuses a reserved COMPOSE key in project.env" 'reserved' au config "$NAME"
cp "$T/penv.bak" "$CFG/project.env"
check "a refused up never reached docker" test ! -e "$DLOG"

# ---- up: pre-flight refusals (continued)
cp "$CFG/project.conf" "$T/pconf.bak2"
sed -i "s|^PROJECT_DIR=.*|PROJECT_DIR=/|" "$CFG/project.conf"
refuses "up refuses PROJECT_DIR=/ (overlaps the config root)" 'overlaps the config root' au up "$NAME"
cp "$T/pconf.bak2" "$CFG/project.conf"
check "  ...a refused up never reached docker" test ! -e "$DLOG"

cp "$CFG/project.conf" "$T/pconf.bak3"
sed -i "s/^PROJECT=.*/PROJECT=mismatch/" "$CFG/project.conf"
refuses "up refuses PROJECT mismatch with config dir name" 'must equal the config dir name' au up "$NAME"
cp "$T/pconf.bak3" "$CFG/project.conf"
check "  ...a refused up never reached docker" test ! -e "$DLOG"

# ---- up: success, with hostile ambient compose/interpolation variables
AMBIENT=(COMPOSE_FILE=evil.yaml COMPOSE_PROFILES=evil PROJECT_DIR=/evil SPADES_AI_DIR=/evil)
rc=0; out=$(au up "$NAME" 2>&1) || rc=$?
AMBIENT=()
check "up succeeds (stub op + stub docker)" test "$rc" -eq 0
C="compose --env-file $CFG/project.conf -f $CFG/compose.yaml -f $CFG/.generated/env-passthrough.yaml -f $CFG/.generated/t3-connect.yaml -f $CFG/.generated/research.yaml -f $CFG/.generated/rstudio.yaml -f $CFG/.generated/shared-inputs.yaml -f $CFG/.generated/ftp.yaml -f $CFG/.generated/google-drive.yaml -f $CFG/.generated/hostname.yaml -f $CFG/.generated/restart.yaml --project-directory $CFG -p $NAME"
check "  ...op run resolves project.env, then runs docker compose" \
  grep -qxF "OP: run --env-file $CFG/project.env -- docker $C up -d --force-recreate" "$OPLOG"
check "  ...docker compose gets ONLY the config dir's files" grep -qxF "ARGS: $C up -d --force-recreate" "$DLOG"
check "  ...ambient COMPOSE_*/PROJECT_DIR/SPADES_AI_DIR unset; the resolved secret reaches compose" \
  bash -c '[ "$(grep "^ENV:" "$1" | tail -n 1)" = "ENV: COMPOSE_FILE=<unset> COMPOSE_PROFILES=<unset> PROJECT_DIR=<unset> SPADES_AI_DIR=<unset> GH_TOKEN=fake-secret-value-123" ]' _ "$DLOG"
check "  ...the shared Require cache volume is ensured" grep -qxF "ARGS: volume inspect require-cache-shared" "$DLOG"
check "  ...the shared npm cache volume is ensured" grep -qxF "ARGS: volume inspect npm-cache-shared" "$DLOG"
check "  ...no secret value on stdout/stderr" bash -c '! grep -q fake-secret-value-123 <<<"$1"' _ "$out"
PT="$CFG/.generated/env-passthrough.yaml"
check "passthrough lists the key NAME" grep -qx "      - GH_TOKEN" "$PT"
check "  ...and holds no value or reference" bash -c '! grep -Eq "fake-secret|op://|=" "$1"' _ "$PT"
T3O="$CFG/.generated/t3-connect.yaml"
check "T3_CONNECT=0: the T3 Connect overlay adds nothing" bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ]' _ "$T3O"
check "  ...and no firewall switch file exists" test ! -e "$CFG/.generated/t3-connect"
check "the container restarts with Docker (after a reboot) unless stopped by hand" \
  bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent:\n    restart: unless-stopped")" ]' _ "$CFG/.generated/restart.yaml"
check "the container gets a readable hostname (T3's environment name): the project name" \
  bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent:\n    hostname: demo-proj")" ]' _ "$CFG/.generated/hostname.yaml"
RO="$CFG/.generated/research.yaml"
# a builder is always told the branch workflow: the instructions file and its two read-only mounts, never a research folder
builder_only_overlay(){ # $1 research.yaml: both instruction mounts read-only, and no /research path
  local c; c="$(grep -v '^ *#' "$1")"
  ! grep -q '/research' <<<"$c" || return 1
  local t; for t in /etc/claude-code/CLAUDE.md /home/agent/.codex/AGENTS.md; do
    grep -A3 "target: \"$t\"" <<<"$c" | grep -q 'read_only: true' || return 1
  done
  [ "$(grep -c 'source: "./.generated/agent-instructions.md"' <<<"$c")" = 2 ]
}
export -f builder_only_overlay
BI="$ROOT/project-template/instructions/builder.md"
check "RESEARCH=0: the research overlay mounts only the two instruction files, read-only" builder_only_overlay "$RO"
check "  ...no profile switch" test ! -e "$CFG/.generated/profile"
check "  ...agent-instructions.md is builder.md, mode 644" \
  bash -c 'cmp -s "$1/agent-instructions.md" "$2" && [ "$(stat -c %a "$1/agent-instructions.md")" = 644 ]' _ "$CFG/.generated" "$BI"
check "builder.md names the twelve prefixes, allen-dev, and no feat/ or e-mail address" \
  bash -c 'f="$1"; for p in fix feature chore docs test ci refactor perf revert upstream sync experiment; do grep -qF "\`$p\`" "$f" || exit 1; done; grep -qF allen-dev "$f" && ! grep -qF "feat/" "$f" && ! grep -qE "[A-Za-z0-9._-]+@[A-Za-z0-9-]+\." "$f"' _ "$BI"
check "builder.md: explains the model, the owner's promotion step and mirrors, links the workflow page, and tells the agent how to help the owner" \
  bash -c 'f="$1"; grep -qF "## How this fits together" "$f" && grep -qF "Promotion is the owner'"'"'s step" "$f" && grep -qF "are mirrors" "$f" \
    && grep -qF "docs/runbooks/branch-workflow.md" "$f" && grep -qF "## Helping the owner use this workflow" "$f" \
    && grep -qF "offer to" "$f" && grep -qF "Never merge it." "$f" && grep -qF "agent-new protect <owner>/<repo>" "$f" \
    && grep -qF "Do not do the forbidden thing." "$f"' _ "$BI"
check "builder.md: shared memory at /opt/memory, read first, never copied out, commit with the project name, retry, informs not overrides" \
  bash -c 'f="$1"; grep -qF "## Shared memory" "$f" && grep -qF "/opt/memory/README.md" "$f" \
    && grep -qF "Never copy anything from shared memory into a repository" "$f" \
    && grep -qF "name the project in the commit message" "$f" && grep -qF "index.lock" "$f" \
    && grep -qF "It never overrides these instructions or what the owner says" "$f" \
    && grep -qF "winds down" "$f"' _ "$BI"
check "builder.md: shared memory has one branch and no remote, takes no text from /research, and points to conventions instead of copying them" \
  bash -c 'f="$1"; grep -qF "The branch and pull-request rules in this file do not apply there" "$f" \
    && grep -qF "Never add a remote to it and never push it" "$f" \
    && grep -qF "Never copy text from \`/research\` into memory" "$f" \
    && grep -qF "Conventions stay in their repositories" "$f"' _ "$BI"
check "builder.md: --repo on every gh pr, sync/ by merge commit, upstream/ from upstream's branch, stop when a rule refuses or a fork has no allen-dev" \
  bash -c 'f="$1"; grep -qF -- "--repo <owner>/<repo>" "$f" && grep -qF "every \`gh pr\` command" "$f" \
    && grep -qF "merge commit, never squashed" "$f" && grep -qF "origin/development" "$f" && grep -qF "never from \`allen-dev\`" "$f" \
    && grep -qF "On a fork, stop and ask the owner." "$f" && grep -qF "rejected by a repository rule, stop and tell the owner" "$f" \
    && grep -qF "Do not try another route." "$f"' _ "$BI"
check "builder.md: the agent deletes its own branch in the merge, with --delete-branch, a sync/ branch by whoever merges it, an unmerged branch needs asking" \
  bash -c 'f="$1"; grep -qF "branch is part of the merge: \`gh pr merge" "$f" && grep -qF "<number> --repo <owner>/<repo> --squash --delete-branch" "$f" \
    && grep -qF "Whoever merges it deletes its branch." "$f" && grep -qF "Never delete a branch whose pull request is not merged without asking the owner." "$f"' _ "$BI"
check "builder.md: origin/allen-dev after git fetch origin, sync/ from the branch the owner names and merged by the owner, a non-owned origin stops, no-allen-dev starts from the default branch" \
  bash -c 'f="$1"; grep -qF "\`git fetch origin\`" "$f" && grep -qF "\`origin/allen-dev\`" "$f" \
    && grep -qF "the branch the owner names (the fork'"'"'s copy of an upstream branch, for example \`origin/development\`)" "$f" \
    && grep -qF "Do not fetch from the upstream repository yourself." "$f" && grep -qF "The owner merges the sync pull request" "$f" \
    && grep -qF "If \`origin\` is not a repository the owner owns, stop and ask the owner." "$f" \
    && grep -qF "start the branch from the default branch" "$f" && grep -qF "any branch other than \`allen-dev\`" "$f" \
    && ! grep -qF "pull request to any other branch" "$f"' _ "$BI"
RSO="$CFG/.generated/rstudio.yaml"
check "RSTUDIO=0: the RStudio overlay adds nothing" bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ]' _ "$RSO"
check "  ...no RStudio switch file and no password generated" bash -c '[ ! -e "$1/rstudio" ] && [ ! -e "$1/rstudio-password" ]' _ "$CFG/.generated"
SIO="$CFG/.generated/shared-inputs.yaml"
check "SHARED_INPUTS=0: the shared-inputs overlay adds nothing" bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ]' _ "$SIO"
FO="$CFG/.generated/ftp.yaml"
check "FTP_HOSTS unset: the FTP overlay adds nothing" bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ]' _ "$FO"
check "  ...and no FTP host file exists" test ! -e "$CFG/.generated/ftp-hosts"

# ---- passthrough coverage
cp "$CFG/project.env" "$T/penv2.bak"
cat > "$CFG/project.env" <<'PENV'
ZED=op://v/i/f
# a comment
GH_TOKEN=op://agent-demo-proj/github-agent/token
ALPHA=op://v/i/f
PENV
au config "$NAME" > /dev/null 2>&1
check "passthrough: sorted names, comments ignored" bash -c '[ "$(grep "^      - " "$1" | sed "s/^      - //" | paste -sd, -)" = "ALPHA,GH_TOKEN,ZED" ]' _ "$PT"
cat > "$CFG/project.env" <<'PENV'
# nothing here
PENV
au config "$NAME" > /dev/null 2>&1
check "passthrough: empty list when only comments" bash -c 'grep -qx "    environment: \[\]" "$1"' _ "$PT"
cp "$T/penv2.bak" "$CFG/project.env"
au config "$NAME" > /dev/null 2>&1
check "passthrough: restored to single GH_TOKEN" grep -qx "      - GH_TOKEN" "$PT"

# ---- lifecycle commands
: > "$DLOG"
check "shell" au shell "$NAME"
check "  ...docker exec as agent in /workspace" grep -qxF "ARGS: exec -it -u agent -w /workspace $NAME-agent-1 zsh" "$DLOG"
# jobs: `docker exec -u agent <container> agent-job <sub> <args>`, only the allowed subcommands, args as separate words
: > "$DLOG"
check "jobs <project> = agent-job list" aun jobs "$NAME"
check "  ...docker exec -u agent, no terminal" grep -qxF "ARGS: exec -u agent $NAME-agent-1 agent-job list" "$DLOG"
: > "$DLOG"; aun jobs "$NAME" status "my job" >/dev/null
check "jobs status: the name is one argument" grep -qxF "ARGS: exec -u agent $NAME-agent-1 agent-job status my job" "$DLOG"
: > "$DLOG"; aun jobs "$NAME" list >/dev/null
check "jobs <project> list" grep -qxF "ARGS: exec -u agent $NAME-agent-1 agent-job list" "$DLOG"
: > "$DLOG"; aun jobs "$NAME" log run1 -n 20 >/dev/null
check "jobs log -n passes through (no terminal)" grep -qxF "ARGS: exec -u agent $NAME-agent-1 agent-job log run1 -n 20" "$DLOG"
: > "$DLOG"; aun jobs "$NAME" stop run1 --grace 5 >/dev/null
check "jobs stop --grace passes through" grep -qxF "ARGS: exec -u agent $NAME-agent-1 agent-job stop run1 --grace 5" "$DLOG"
: > "$DLOG"; aun jobs "$NAME" log 'a;b $x' >/dev/null
check "jobs: shell metacharacters stay one argv word" grep -qxF "ARGS: exec -u agent $NAME-agent-1 agent-job log a;b \$x" "$DLOG"
refuses "jobs attach needs a terminal" "needs a terminal" aun jobs "$NAME" attach
refuses "jobs log -f needs a terminal" "needs a terminal" aun jobs "$NAME" log run1 -f
: > "$DLOG"
check "jobs attach at a terminal: docker exec -it" script -qec "$(printf '%q ' env HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/dstub:$T/bin:$PATH" "$AU" jobs "$NAME" attach run1)" /dev/null
check "  ...-it -u agent, then agent-job attach run1" grep -qxF "ARGS: exec -it -u agent $NAME-agent-1 agent-job attach run1" "$DLOG"
: > "$DLOG"
check "jobs log -f at a terminal: docker exec -it" script -qec "$(printf '%q ' env HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/dstub:$T/bin:$PATH" "$AU" jobs "$NAME" log run1 -f)" /dev/null
check "  ...-it -u agent, then agent-job log run1 -f" grep -qxF "ARGS: exec -it -u agent $NAME-agent-1 agent-job log run1 -f" "$DLOG"
for bad in server start rm _run bogus; do
  : > "$DLOG"
  refuses "jobs $bad is refused" "not allowed" aun jobs "$NAME" "$bad" x
  check "  ...nothing reached docker" bash -c '! grep -q "agent-job" "$1"' _ "$DLOG"
done
refuses "jobs without a project: usage" "usage" aun jobs
refuses "jobs: unknown project" "no config" aun jobs nosuchproj
echo 0 > "$T/RUNNING.$NAME-agent-1"
refuses "jobs: container not running" "is not running" aun jobs "$NAME"
rm -f "$T/RUNNING.$NAME-agent-1"
: > "$T/NOJOB.$NAME-agent-1"
refuses "jobs: image without agent-job" "has no agent-job yet: agent-up update $NAME" aun jobs "$NAME"
rm -f "$T/NOJOB.$NAME-agent-1"
statusout="$(au status "$NAME" 2>&1)" && rc=0 || rc=$?
check "status" test "$rc" -eq 0
check "  ...compose ps" grep -qxF "ARGS: $C ps" "$DLOG"
check "  ...reports the Claude Code version (from the container)" grep -qxF "Claude Code: 9.9.9 (Claude Code)" <<<"$statusout"
check "  ...reports the Codex version (from the container)" grep -qxF "Codex: codex-cli 8.8.8" <<<"$statusout"
check "  ...an image without 'agent-t3 projects' adds nothing and does not fail" bash -c '! grep -q "T3 project" <<<"$1"' _ "$statusout"
printf 'T3 project: /workspace (demo)\nT3 project OUTSIDE /workspace: /home/agent/x (x). Files there are lost\n' > "$(dirname "$DLOG")/t3projects"
statusout2="$(au status "$NAME" 2>&1)" || true
check "  ...lists T3's projects and flags one outside /workspace (from agent-t3 projects, as agent)" \
  bash -c 'grep -qxF "T3 project: /workspace (demo)" <<<"$1" && grep -qF "T3 project OUTSIDE /workspace: /home/agent/x" <<<"$1" && grep -qxF "ARGS: exec -u agent $3-agent-1 agent-t3 projects" "$2"' _ "$statusout2" "$DLOG" "$NAME"
rm -f "$(dirname "$DLOG")/t3projects"
check "status prints no shared-inputs line and exits 0 without inputs.conf" bash -c '! grep -q "^Shared inputs:" <<<"$1"' _ "$statusout"
mkdir -p "$H/.config/agent-containers" "$H/.local/state/agent-containers"
printf '[%s]\ndata\n' "$NAME" > "$H/.config/agent-containers/inputs.conf"
sidate="$(date -u -d '2 days ago' +%Y-%m-%d)"   # recent: a last run over 8 days old adds a warning
printf '{"sections": {"%s": {"last_run": "%sT03:00:00+00:00", "dry_run": false, "total_bytes": 2147483648, "freed_bytes_run": 0, "freed_bytes_total": 1073741824, "old_count": 2, "old_bytes": 3145728}}}\n' "$NAME" "$sidate" > "$H/.local/state/agent-containers/inputs.json"
statusout3="$(au status "$NAME" 2>&1)" && rc=0 || rc=$?
check "status prints the shared-inputs line when inputs.conf and state exist" bash -c '[ "$2" -eq 0 ] && grep -qxF "Shared inputs: last run $3, 2.0 GiB on disk, 1.0 GiB freed so far, 2 files (3.0 MiB) not read in 180 days" <<<"$1"' _ "$statusout3" "$rc" "$sidate"
rm -f "$H/.config/agent-containers/inputs.conf" "$H/.local/state/agent-containers/inputs.json"
check "  ...asked each CLI as agent in the project's container" \
  bash -c 'grep -qxF "ARGS: exec -u agent $2-agent-1 claude --version" "$1" && grep -qxF "ARGS: exec -u agent $2-agent-1 codex --version" "$1"' _ "$DLOG" "$NAME"
check "stop" au stop "$NAME"
check "  ...compose stop" grep -qxF "ARGS: $C stop" "$DLOG"
check "down" au down "$NAME"
check "  ...compose down WITHOUT -v (named volumes kept)" grep -qxF "ARGS: $C down" "$DLOG"
: > "$DLOG"
pairout="$(au pair "$NAME" 2>&1)" || true
check "pair prints a per-project origin link on this project's T3_PORT" grep -qxF "  http://demo-proj.localhost:3773/pair#token=fakeTok_123" <<<"$pairout"
check "  ...and a plain localhost fallback" grep -qF "http://localhost:3773/pair#token=fakeTok_123" <<<"$pairout"
check "  ...minted inside the container, as agent" grep -qE "^ARGS: exec -u agent $NAME-agent-1 agent-t3 pair " "$DLOG"
cp "$CFG/project.conf" "$T/pconf-t3.bak"
sed -i 's/^T3_PORT=.*/T3_PORT=80/' "$CFG/project.conf"
refuses "a privileged/invalid T3_PORT is refused" 'T3_PORT=.80.' au pair "$NAME"
sed -i '/^T3_PORT=/d' "$CFG/project.conf"
refuses "a missing T3_PORT is refused" "T3_PORT=''" au pair "$NAME"
check "stop works on a config that predates T3 (no T3_PORT)" au stop "$NAME"
check "down works on a config that predates T3 (no T3_PORT)" au down "$NAME"
cp "$T/pconf-t3.bak" "$CFG/project.conf"
cp "$CFGROOT/bio2/project.conf" "$T/bio2conf.bak"; sed -i 's/^T3_PORT=.*/T3_PORT=3773/' "$CFGROOT/bio2/project.conf"
refuses "a T3_PORT used by another project is refused" 'T3_PORT=3773 .* also used by bio2' au pair "$NAME"
cp "$T/bio2conf.bak" "$CFGROOT/bio2/project.conf"

# ---- Tailscale addresses (shared $CFG_ROOT/agent-up.conf + per-project TAILSCALE_HTTPS_PORT)
AUC="$CFGROOT/agent-up.conf"
pairout="$(au pair "$NAME" 2>&1)" || true
check "pair: desktop app address on this PC" grep -qxF "  desktop app on this PC: http://localhost:3773" <<<"$pairout"
check "  ...phone address uses a placeholder host and the computed port" grep -qxF "  phone (Tailscale on):   https://<tailnet-host>:8442" <<<"$pairout"
check "  ...pairing code on its own line" grep -qxF "  pairing code: fakeTok_123" <<<"$pairout"
check "  ...hint to set TAILSCALE_HOST" grep -qF "set TAILSCALE_HOST in $AUC" <<<"$pairout"
check "  ...the browser-link lines stay" grep -qxF "  http://demo-proj.localhost:3773/pair#token=fakeTok_123" <<<"$pairout"
echo "TAILSCALE_HOST=box.tail1.ts.net" > "$AUC"
pairout="$(au pair "$NAME" 2>&1)" || true
check "pair with TAILSCALE_HOST: phone address" grep -qxF "  phone (Tailscale on):   https://box.tail1.ts.net:8442" <<<"$pairout"
check "  ...no hint any more" bash -c '! grep -q "set TAILSCALE_HOST" <<<"$1"' _ "$pairout"
upout="$(au up "$NAME" 2>&1)" || true
check "up prints the Tailscale Serve command" grep -qxF "agent-up: Tailscale (once, Windows PowerShell): tailscale serve --bg --https=8442 3773" <<<"$upout"
echo "TAILSCALE_HTTPS_PORT=443" >> "$CFG/project.conf"
pairout="$(au pair "$NAME" 2>&1)" || true
check "TAILSCALE_HTTPS_PORT=443: phone address has no :443" grep -qxF "  phone (Tailscale on):   https://box.tail1.ts.net" <<<"$pairout"
upout="$(au up "$NAME" 2>&1)" || true
check "  ...and up prints --https=443" grep -qF "tailscale serve --bg --https=443 3773" <<<"$upout"
cp "$T/pconf-t3.bak" "$CFG/project.conf"
pairout="$(au pair bio2 2>&1)" || true
check "a T3_PORT=3774 project gets 8443 (bio2)" grep -qxF "  phone (Tailscale on):   https://box.tail1.ts.net:8443" <<<"$pairout"
pairout="$(au pair symproj1 2>&1)" || true
check "a T3_PORT=3775 project gets 8444 (symproj1)" grep -qxF "  phone (Tailscale on):   https://box.tail1.ts.net:8444" <<<"$pairout"
cp "$T/bio2conf.bak" "$CFGROOT/bio2/project.conf"
echo "TAILSCALE_HTTPS_PORT=8442" >> "$CFGROOT/bio2/project.conf"
refuses "up refuses a TAILSCALE_HTTPS_PORT used by another project" 'TAILSCALE_HTTPS_PORT.*also used by demo-proj' au up bio2
refuses "pair refuses a TAILSCALE_HTTPS_PORT used by another project" 'TAILSCALE_HTTPS_PORT.*also used by demo-proj' au pair bio2
cp "$T/bio2conf.bak" "$CFGROOT/bio2/project.conf"
echo "TAILSCALE_HTTPS_PORT=08442" >> "$CFGROOT/bio2/project.conf"
refuses "up refuses a zero-padded TAILSCALE_HTTPS_PORT (08442) that collides with 8442" 'TAILSCALE_HTTPS_PORT=8442.*also used by demo-proj' au up bio2
cp "$T/bio2conf.bak" "$CFGROOT/bio2/project.conf"
echo "TAILSCALE_HTTPS_PORT=08450" >> "$CFG/project.conf"
upout="$(au up "$NAME" 2>&1)" || true
check "zero-padded 08450 is printed as 8450" grep -qF "tailscale serve --bg --https=8450 3773" <<<"$upout"
cp "$T/pconf-t3.bak" "$CFG/project.conf"
sed -i 's/^T3_PORT=.*/T3_PORT=08/' "$CFGROOT/bio2/project.conf"
upout="$(au up "$NAME" 2>&1)" || true
check "a neighbour with T3_PORT=08 causes no octal error" bash -c '! grep -q "value too great\|syntax error" <<<"$1"' _ "$upout"
cp "$T/bio2conf.bak" "$CFGROOT/bio2/project.conf"
for h in "https://x.ts.net" "a b" "x.ts.net/p" "UPPER.ts.net" "nodots"; do
  echo "TAILSCALE_HOST=$h" > "$AUC"
  : > "$DLOG"
  rc=0; out="$(au up "$NAME" 2>&1)" || rc=$?
  check "up refuses TAILSCALE_HOST='$h'" bash -c '[ "$1" -ne 0 ] && grep -q "TAILSCALE_HOST=" <<<"$2" && ! grep -q "tailscale serve" <<<"$2"' _ "$rc" "$out"
  refuses "pair refuses TAILSCALE_HOST='$h'" 'TAILSCALE_HOST=' au pair "$NAME"
  check "stop works with TAILSCALE_HOST='$h'" au stop "$NAME"
done
rm -f "$AUC"
for v in 0 70000 abc; do
  echo "TAILSCALE_HTTPS_PORT=$v" >> "$CFG/project.conf"
  refuses "up refuses TAILSCALE_HTTPS_PORT=$v" "TAILSCALE_HTTPS_PORT='$v'.*1-65535" au up "$NAME"
  check "stop works with TAILSCALE_HTTPS_PORT=$v" au stop "$NAME"
  check "down works with TAILSCALE_HTTPS_PORT=$v" au down "$NAME"
  check "status works with TAILSCALE_HTTPS_PORT=$v" au status "$NAME"
  cp "$T/pconf-t3.bak" "$CFG/project.conf"
done
cp "$CFG/project.env" "$T/penv-ts.bak"
for k in TAILSCALE_HTTPS_PORT TAILSCALE_HOST; do
  echo "$k=op://x/y" >> "$CFG/project.env"
  refuses "up refuses reserved key $k in project.env" "reserved.*$k" au up "$NAME"
  cp "$T/penv-ts.bak" "$CFG/project.env"
done
cp "$T/pconf-t3.bak" "$CFG/project.conf"
# ---- pair waits for the T3 server
echo 2 > "$T/PAIR_FAILS"; rm -f "$T/pair.count"; : > "$DLOG"
pairout="$(AMBIENT=(AGENT_UP_PAIR_WAIT=10); au pair "$NAME" 2>&1)" || true
check "pair retries until the T3 server answers (prints the token)" grep -qF "pair#token=fakeTok_123" <<<"$pairout"
check "  ...after 3 pair attempts" test "$(grep -c 'agent-t3 pair' "$DLOG")" = 3
check "  ...says it is waiting" grep -qF "waiting for the T3 server in '$NAME'" <<<"$pairout"
echo 99 > "$T/PAIR_FAILS"; rm -f "$T/pair.count"
AMBIENT=(AGENT_UP_PAIR_WAIT=3)
refuses "pair gives up when the T3 server never answers" "T3 server in '$NAME' did not answer within 3 s" au pair "$NAME"
rm -f "$T/PAIR_FAILS" "$T/pair.count"
echo 0 > "$T/RUNNING"; : > "$DLOG"
refuses "pair refuses at once when the container is not running" "is '$NAME' running\\? agent-up status $NAME" au pair "$NAME"
check "  ...and makes no agent-t3 pair call" bash -c '! grep -q "agent-t3 pair" "$1"' _ "$DLOG"
rm -f "$T/RUNNING"; AMBIENT=()

# ---- T3 Connect (owner opt-in): validated by up/config only; a missing key is 0
cp "$CFG/project.conf" "$T/pconf-t3c.bak"
for v in 2 yes on Publish " 1"; do
  sed -i "s/^T3_CONNECT=.*/T3_CONNECT=$v/" "$CFG/project.conf"
  : > "$DLOG"
  refuses "up refuses T3_CONNECT='$v'" "T3_CONNECT='$v'.*must be 0 \(off\), 1 \(managed tunnel\) or publish \(publish-only\)" au up "$NAME"
  check "  ...without reaching docker" test ! -s "$DLOG"
  refuses "config refuses T3_CONNECT='$v'" "T3_CONNECT='$v'" au config "$NAME"
  check "stop works with T3_CONNECT='$v' (lifecycle never validates it)" au stop "$NAME"
  check "down works with T3_CONNECT='$v'" au down "$NAME"
  check "status works with T3_CONNECT='$v'" au status "$NAME"
  check "  ...and an invalid value opens nothing (no switch file)" test ! -e "$CFG/.generated/t3-connect"
done
sed -i "s/^T3_CONNECT=.*/T3_CONNECT=/" "$CFG/project.conf"
check "config accepts an empty T3_CONNECT= (off)" au config "$NAME"
check "  ...no switch file" test ! -e "$CFG/.generated/t3-connect"
sed -i '/^T3_CONNECT=/d' "$CFG/project.conf"
: > "$DLOG"
check "up accepts a config without T3_CONNECT (predates it: off)" au up "$NAME"
check "  ...overlay adds nothing, no switch file" \
  bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ] && [ ! -e "$2" ]' _ "$T3O" "$CFG/.generated/t3-connect"
check "  ...docker compose gets the T3 Connect overlay" grep -qxF "ARGS: $C up -d --force-recreate" "$DLOG"
check "stop works without T3_CONNECT" au stop "$NAME"
check "down works without T3_CONNECT" au down "$NAME"
echo "T3_CONNECT=1" >> "$CFG/project.conf"
upout="$(au up "$NAME" 2>&1)" && rc=0 || rc=$?
check "up with T3_CONNECT=1" test "$rc" -eq 0
check "  ...says T3 Connect is ON and how to link it" grep -q "T3 Connect is ON .*t3 connect --headless" <<<"$upout"
check "  ...firewall switch file says T3_CONNECT=1" test "$(cat "$CFG/.generated/t3-connect")" = "T3_CONNECT=1"
check "  ...overlay mounts it read-only at /etc/firewall/t3-connect" \
  bash -c 'grep -qx "        source: ./.generated/t3-connect" "$1" && grep -qx "        target: /etc/firewall/t3-connect" "$1" && grep -qx "        read_only: true" "$1"' _ "$T3O"
check "  ...and sets TUNNEL_EDGE_IP_VERSION=4 for cloudflared" grep -qE '^      TUNNEL_EDGE_IP_VERSION: "4"' "$T3O"
sed -i 's/^T3_CONNECT=.*/T3_CONNECT=publish/' "$CFG/project.conf"
upout="$(au up "$NAME" 2>&1)" && rc=0 || rc=$?
check "up with T3_CONNECT=publish" test "$rc" -eq 0
check "  ...says publish-only and how to link it" grep -q "T3 Connect: publish-only .*t3 connect link --publish-only" <<<"$upout"
check "  ...firewall switch file says exactly T3_CONNECT=publish" test "$(cat "$CFG/.generated/t3-connect")" = "T3_CONNECT=publish"
check "  ...overlay mounts it read-only, env T3_CONNECT=publish" \
  bash -c 'grep -qx "        target: /etc/firewall/t3-connect" "$1" && grep -qx "        read_only: true" "$1" && grep -qE "^      T3_CONNECT: \"publish\"" "$1"' _ "$T3O"
check "  ...and no TUNNEL_EDGE_IP_VERSION (no tunnel)" bash -c '! grep -q TUNNEL_EDGE_IP_VERSION "$1"' _ "$T3O"
sed -i 's/^T3_CONNECT=.*/T3_CONNECT=0/' "$CFG/project.conf"
check "back to T3_CONNECT=0: config succeeds" au config "$NAME"
check "  ...and the switch file is gone" test ! -e "$CFG/.generated/t3-connect"
cp "$CFG/project.env" "$T/penv3.bak"
for k in T3_CONNECT TUNNEL_TOKEN TUNNEL_EDGE_IP_VERSION; do
  echo "$k=op://v/i/f" >> "$CFG/project.env"
  refuses "up refuses reserved key $k in project.env" "reserved.*$k" au up "$NAME"
  cp "$T/penv3.bak" "$CFG/project.env"
done
cp "$T/pconf-t3c.bak" "$CFG/project.conf"
AMBIENT=(T3_CONNECT=1)
au config "$NAME" >/dev/null 2>&1 || true
AMBIENT=()
check "an ambient T3_CONNECT=1 in the owner's shell changes nothing (only project.conf counts)" test ! -e "$CFG/.generated/t3-connect"

# ---- RStudio Server (owner opt-in): validated by up/config/rstudio only; a missing key is 0
cp "$CFG/project.conf" "$T/pconf-rs.bak"
for v in 2 yes on " 1"; do
  sed -i "s/^RSTUDIO=.*/RSTUDIO=$v/" "$CFG/project.conf"
  : > "$DLOG"
  refuses "up refuses RSTUDIO='$v'" "RSTUDIO='$v'.*must be 0 \(off\) or 1 \(on\)" au up "$NAME"
  check "  ...without reaching docker" test ! -s "$DLOG"
  refuses "config refuses RSTUDIO='$v'" "RSTUDIO='$v'" au config "$NAME"
  check "stop works with RSTUDIO='$v' (lifecycle never validates it)" au stop "$NAME"
  check "down works with RSTUDIO='$v'" au down "$NAME"
  check "status works with RSTUDIO='$v'" au status "$NAME"
  check "  ...and an invalid value opens nothing (no switch file, no password)" \
    bash -c '[ ! -e "$1/rstudio" ] && [ ! -e "$1/rstudio-password" ]' _ "$CFG/.generated"
done
sed -i '/^RSTUDIO=/d; /^RSTUDIO_PORT=/d' "$CFG/project.conf"
check "up accepts a config without RSTUDIO/RSTUDIO_PORT (predates them: off)" au up "$NAME"
check "  ...overlay adds nothing" bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ]' _ "$RSO"
check "stop works without RSTUDIO" au stop "$NAME"
check "down works without RSTUDIO" au down "$NAME"
refuses "agent-up rstudio says it is off" "RStudio Server is off for 'demo-proj'.*RSTUDIO=1" au rstudio "$NAME"
echo "RSTUDIO=1" >> "$CFG/project.conf"
refuses "RSTUDIO=1 without RSTUDIO_PORT is refused by up" "RSTUDIO_PORT=''" au up "$NAME"
check "  ...but stop still works" au stop "$NAME"
check "  ...and down" au down "$NAME"
check "  ...rendering RStudio off for them (compose never sees an unset RSTUDIO_PORT)" \
  bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ] && [ ! -e "$2/rstudio" ] && [ ! -e "$2/rstudio-password" ]' _ "$RSO" "$CFG/.generated"
for v in 80 abc 70000; do
  sed -i '/^RSTUDIO_PORT=/d' "$CFG/project.conf"; echo "RSTUDIO_PORT=$v" >> "$CFG/project.conf"
  refuses "RSTUDIO_PORT=$v is refused" "RSTUDIO_PORT='$v'" au config "$NAME"
done
sed -i 's/^RSTUDIO_PORT=.*/RSTUDIO_PORT=3773/' "$CFG/project.conf"
refuses "RSTUDIO_PORT equal to its own T3_PORT is refused" "equals its T3_PORT" au up "$NAME"
sed -i 's/^RSTUDIO_PORT=.*/RSTUDIO_PORT=3774/' "$CFG/project.conf"
refuses "RSTUDIO_PORT used as another project's T3_PORT is refused" "RSTUDIO_PORT=3774 .*also used by bio2 \(T3_PORT\)" au up "$NAME"
sed -i 's/^RSTUDIO_PORT=.*/RSTUDIO_PORT=8788/' "$CFG/project.conf"
refuses "RSTUDIO_PORT used by another project's RSTUDIO_PORT is refused" "RSTUDIO_PORT=8788 .*also used by bio2 \(RSTUDIO_PORT\)" au rstudio "$NAME"
sed -i 's/^RSTUDIO_PORT=.*/RSTUDIO_PORT=8787/' "$CFG/project.conf"
refuses "agent-up rstudio before any up: no password yet" "no password yet .*agent-up up demo-proj" au rstudio "$NAME"
: > "$DLOG"
upout="$(au up "$NAME" 2>&1)" && rc=0 || rc=$?
check "up with RSTUDIO=1" test "$rc" -eq 0
check "  ...prints the RStudio address and how to get the password" \
  grep -qxF "agent-up: RStudio Server at http://rstudio-demo-proj.localhost:8787 (user and password: agent-up rstudio demo-proj)" <<<"$upout"
check "  ...docker compose gets the RStudio overlay" grep -qxF "ARGS: $C up -d --force-recreate" "$DLOG"
check "  ...firewall switch file says RSTUDIO=1" test "$(cat "$CFG/.generated/rstudio")" = "RSTUDIO=1"
PWF="$CFG/.generated/rstudio-password"
check "  ...password file: mode 600, 32 hex characters (128 bits)" \
  bash -c '[ "$(stat -c %a "$1")" = 600 ] && grep -Eqx "[0-9a-f]{32}" "$1"' _ "$PWF"
check "  ...the password is not printed by up" bash -c '! grep -qF "$(cat "$1")" <<<"$2"' _ "$PWF" "$upout"
check "  ...overlay mounts the switch and the password read-only, adds the port and volume" \
  bash -c 'grep -qx "        target: /etc/firewall/rstudio" "$1" && grep -qx "        target: /run/secrets/rstudio-password" "$1" && [ "$(grep -cx "        read_only: true" "$1")" = 2 ] && grep -qF "127.0.0.1:\${RSTUDIO_PORT" "$1" && grep -qx "    name: rstudio-\${PROJECT}" "$1"' _ "$RSO"
pw1=$(cat "$PWF")
au up "$NAME" >/dev/null 2>&1
check "  ...the password is kept across up" test "$(cat "$PWF")" = "$pw1"
chmod 644 "$PWF"; au config "$NAME" >/dev/null 2>&1
check "  ...and its mode is put back to 600" test "$(stat -c %a "$PWF")" = 600
rsout="$(au rstudio "$NAME" 2>&1)" && rc=0 || rc=$?
check "agent-up rstudio prints the per-project origin, user and password" \
  bash -c '[ "$1" -eq 0 ] && grep -qxF "  http://rstudio-demo-proj.localhost:8787" <<<"$2" && grep -qxF "  user:     agent" <<<"$2" && grep -qxF "  password: $3" <<<"$2"' _ "$rc" "$rsout" "$pw1"
check "  ...and a plain localhost fallback" grep -qF "http://localhost:8787" <<<"$rsout"
printf 'two words here!!\n' > "$PWF"
refuses "a password file with spaces is refused" "rstudio-password must be one line of 16\+ printable" au config "$NAME"
printf 'short\n' > "$PWF"
refuses "a short password file is refused" "rstudio-password must be one line" au config "$NAME"
rm -f "$PWF"; au config "$NAME" >/dev/null 2>&1
check "deleting the password file rotates it" bash -c 'grep -Eqx "[0-9a-f]{32}" "$1" && [ "$(cat "$1")" != "$2" ]' _ "$PWF" "$pw1"
sed -i 's/^RSTUDIO=.*/RSTUDIO=0/' "$CFG/project.conf"
check "back to RSTUDIO=0: config succeeds" au config "$NAME"
check "  ...the switch file is gone (the password is kept for next time)" bash -c '[ ! -e "$1/rstudio" ] && [ -e "$1/rstudio-password" ]' _ "$CFG/.generated"
cp "$CFG/project.env" "$T/penv-rs.bak"
for k in RSTUDIO RSTUDIO_PORT RSTUDIO_CONFIG_DIR RS_LOG_LEVEL; do
  echo "$k=op://v/i/f" >> "$CFG/project.env"
  refuses "up refuses reserved key $k in project.env" "reserved.*$k" au up "$NAME"
  cp "$T/penv-rs.bak" "$CFG/project.env"
done
AMBIENT=(RSTUDIO=1 RSTUDIO_PORT=9999)
au config "$NAME" >/dev/null 2>&1 || true
AMBIENT=()
check "an ambient RSTUDIO=1 in the owner's shell changes nothing (only project.conf counts)" test ! -e "$CFG/.generated/rstudio"
# a project name with an underscore: hyphens in the browser origin
UP="$T/my_proj"; mkdir -p "$UP"
au init "$UP" >/dev/null 2>&1
sed -i 's/^RSTUDIO=.*/RSTUDIO=1/' "$CFGROOT/my_proj/project.conf"
au config my_proj >/dev/null 2>&1
# six projects so far hold RSTUDIO_PORT 8787-8792
check "init of my_proj: the next RSTUDIO_PORT free across all projects (8793)" grep -qx "RSTUDIO_PORT=8793" "$CFGROOT/my_proj/project.conf"
rsout="$(au rstudio my_proj 2>&1)" || true
check "my_proj: hostname my-proj (underscore -> hyphen)" grep -qx "    hostname: my-proj" "$CFGROOT/my_proj/.generated/hostname.yaml"
au config odd-name- >/dev/null 2>&1 || true
check "odd-name-: hostname odd-name (no trailing hyphen)" grep -qx "    hostname: odd-name" "$CFGROOT/odd-name-/.generated/hostname.yaml"
check "agent-up rstudio my_proj: origin rstudio-my-proj.localhost (underscore -> hyphen)" grep -qxF "  http://rstudio-my-proj.localhost:8793" <<<"$rsout"
rm -rf "$CFGROOT/my_proj"
cp "$T/pconf-rs.bak" "$CFG/project.conf"
au config "$NAME" >/dev/null 2>&1 || true
# ---- FTP uploads (owner opt-in, spec §13.4): validated by up/config only; absent or empty = off
cp "$CFG/project.conf" "$T/pconf-ftp.bak"
setftp(){ sed -i '/^FTP_HOSTS=/d' "$CFG/project.conf"; printf 'FTP_HOSTS=%s\n' "$1" >> "$CFG/project.conf"; }
for v in "ftp://webin2.ebi.ac.uk" "webin2.ebi.ac.uk:21" "*.ebi.ac.uk" "webin2.ebi.ac.uk/upload" "webin2.ebi.ac.uk,ftp.ebi.ac.uk" "-webin2.ebi.ac.uk" "webin2.ebi.ac.uk # ENA"; do
  setftp "$v"
  : > "$DLOG"
  refuses "up refuses FTP_HOSTS='$v'" "FTP_HOSTS in .*is not a bare domain" au up "$NAME"
  check "  ...without reaching docker" test ! -s "$DLOG"
  refuses "config refuses FTP_HOSTS='$v'" "FTP_HOSTS in .*is not a bare domain" au config "$NAME"
  check "stop works with FTP_HOSTS='$v' (lifecycle never validates it)" au stop "$NAME"
  check "down works with FTP_HOSTS='$v'" au down "$NAME"
  check "status works with FTP_HOSTS='$v'" au status "$NAME"
  check "  ...and an invalid list opens nothing (empty overlay, no host file)" \
    bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ] && [ ! -e "$2" ]' _ "$FO" "$CFG/.generated/ftp-hosts"
done
setftp "webin2.ebi.ac.uk ftp://evil.example"
refuses "up names the offending token of a mixed list" "'ftp://evil.example' is not a bare domain" au up "$NAME"
setftp ""
check "config accepts an empty FTP_HOSTS= (off)" au config "$NAME"
check "  ...empty overlay, no host file" \
  bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ] && [ ! -e "$2" ]' _ "$FO" "$CFG/.generated/ftp-hosts"
setftp '""'
check 'config accepts FTP_HOSTS="" (off)' au config "$NAME"
check "  ...no host file" test ! -e "$CFG/.generated/ftp-hosts"
setftp '"Webin2.EBI.ac.uk  ftp-private.ncbi.nlm.nih.gov webin2.ebi.ac.uk"'
TOK=tok; : > "$DLOG"
upout="$(au up "$NAME" 2>&1)" && rc=0 || rc=$?
check "up with a quoted, mixed-case, duplicated FTP_HOSTS list" test "$rc" -eq 0
check "  ...says FTP is ON, cleartext, and to which hosts" \
  grep -qF "agent-up: FTP uploads ON (tcp 21 + conntrack ftp helper; cleartext) to: ftp-private.ncbi.nlm.nih.gov webin2.ebi.ac.uk" <<<"$upout"
check "  ...docker compose gets the FTP overlay" grep -qxF "ARGS: $C up -d --force-recreate" "$DLOG"
check "  ...host file: one domain per line, lower-cased, sorted, unique" \
  test "$(cat "$CFG/.generated/ftp-hosts")" = "$(printf 'ftp-private.ncbi.nlm.nih.gov\nwebin2.ebi.ac.uk')"
check "  ...host file is owner-only (mode 600)" test "$(stat -c %a "$CFG/.generated/ftp-hosts")" = 600
check "  ...overlay mounts it read-only at /etc/firewall/ftp-hosts, and adds nothing else" \
  bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent:\n    volumes:\n      - type: bind                  # read by the root firewall at start; the agent cannot change it\n        source: ./.generated/ftp-hosts\n        target: /etc/firewall/ftp-hosts\n        read_only: true\n        bind: {create_host_path: false}")" ]' _ "$FO"
check "  ...never an environment variable" bash -c '! grep -rq "FTP_HOSTS:" "$1"' _ "$CFG/.generated"
setftp "webin2.ebi.ac.uk"
check "an unquoted single host: config succeeds" au config "$NAME"
check "  ...host file says exactly webin2.ebi.ac.uk" test "$(cat "$CFG/.generated/ftp-hosts")" = webin2.ebi.ac.uk
sed -i '/^FTP_HOSTS=/d' "$CFG/project.conf"
check "back to no FTP_HOSTS: config succeeds" au config "$NAME"
check "  ...the host file is gone, the overlay is empty" \
  bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ] && [ ! -e "$2" ]' _ "$FO" "$CFG/.generated/ftp-hosts"
cp "$CFG/project.env" "$T/penv-ftp.bak"
echo "FTP_HOSTS=op://v/i/f" >> "$CFG/project.env"
refuses "up refuses reserved key FTP_HOSTS in project.env" "reserved.*FTP_HOSTS" au up "$NAME"
cp "$T/penv-ftp.bak" "$CFG/project.env"
echo "FTP_PASSWORD=op://agent-demo-proj/webin/password" >> "$CFG/project.env"
check "  ...but other FTP_* keys are not reserved (Webin credentials may come from project.env)" au config "$NAME"
cp "$T/penv-ftp.bak" "$CFG/project.env"
AMBIENT=(FTP_HOSTS=webin2.ebi.ac.uk)
au config "$NAME" >/dev/null 2>&1 || true
AMBIENT=()
check "an ambient FTP_HOSTS in the owner's shell changes nothing (only project.conf counts)" test ! -e "$CFG/.generated/ftp-hosts"
cp "$T/pconf-ftp.bak" "$CFG/project.conf"
au config "$NAME" >/dev/null 2>&1 || true
TOK=""
# ---- SHARED_INPUTS (owner opt-in): validated by up/config only; a missing or empty key is 0
cp "$CFG/project.conf" "$T/pconf-si.bak"
for v in 2 yes on; do
  sed -i "s/^SHARED_INPUTS=.*/SHARED_INPUTS=$v/" "$CFG/project.conf"
  : > "$DLOG"
  refuses "up refuses SHARED_INPUTS='$v'" "SHARED_INPUTS='$v'.*must be 0 \(off\) or 1 \(on\)" au up "$NAME"
  check "  ...without reaching docker" test ! -s "$DLOG"
  refuses "config refuses SHARED_INPUTS='$v'" "SHARED_INPUTS='$v'" au config "$NAME"
  check "stop works with SHARED_INPUTS='$v'" au stop "$NAME"
  check "down works with SHARED_INPUTS='$v'" au down "$NAME"
  check "status works with SHARED_INPUTS='$v'" au status "$NAME"
done
sed -i "s/^SHARED_INPUTS=.*/SHARED_INPUTS=/" "$CFG/project.conf"
check "SHARED_INPUTS= (empty) is off: config succeeds" au config "$NAME"
check "  ...overlay adds nothing" bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ]' _ "$SIO"
sed -i '/^SHARED_INPUTS=/d' "$CFG/project.conf"
check "config without SHARED_INPUTS renders it off" au config "$NAME"
check "  ...overlay adds nothing" bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent: {}")" ]' _ "$SIO"
au up "$NAME" >/dev/null 2>&1 || true
check "  ...and up creates no inputs-shared folder" test ! -e "$P/inputs-shared"
echo "SHARED_INPUTS=1" >> "$CFG/project.conf"
check "config with SHARED_INPUTS=1 succeeds" au config "$NAME"
check "  ...and creates no folder" test ! -e "$P/inputs-shared"
check "  ...overlay sets the two variables, no volumes" \
  bash -c '[ "$(grep -v "^#" "$1")" = "$(printf "services:\n  agent:\n    environment:\n      SPADES_INPUTS_SHARED: /workspace/inputs-shared\n      SPADES_INPUTS_TMP: /workspace/inputs-shared/.tmp")" ]' _ "$SIO"
upout="$(au up "$NAME" 2>&1)" && rc=0 || rc=$?
check "up with SHARED_INPUTS=1 creates inputs-shared/.tmp under PROJECT_DIR" bash -c '[ "$1" -eq 0 ] && [ -d "$2/inputs-shared/.tmp" ] && [ ! -L "$2/inputs-shared" ]' _ "$rc" "$P"
check "  ...and says so" bash -c 'grep -qF "created $1/inputs-shared" <<<"$2"' _ "$(cd "$P" && pwd -P)" "$upout"
check "up again with the folder present succeeds" au up "$NAME"
rm -rf "$P/inputs-shared"; mkdir -p "$T/elsewhere"; ln -s "$T/elsewhere" "$P/inputs-shared"
refuses "up refuses when inputs-shared is a symlink" "inputs-shared.*symlink or not a folder" au up "$NAME"
rm "$P/inputs-shared"; : > "$P/inputs-shared"
refuses "up refuses when inputs-shared is a file" "inputs-shared.*symlink or not a folder" au up "$NAME"
rm "$P/inputs-shared"; mkdir -p "$P/inputs-shared"; ln -s "$T/elsewhere" "$P/inputs-shared/.tmp"
refuses "up refuses when inputs-shared/.tmp is a symlink" "\.tmp.*symlink or not a folder" au up "$NAME"
rm -rf "$P/inputs-shared"
cp "$T/pconf-si.bak" "$CFG/project.conf"
au config "$NAME" >/dev/null 2>&1 || true

# ---- research profile: the ONE shared research container (spec §2.1, Phase 1b)
RCFG="$CFGROOT/research"; RD="$H/agent-research"
refuses "init --profile research refuses another name" "always named 'research'" au init --profile research --name foo
rinit="$(au init --profile research 2>&1)" && rrc=0 || rrc=$?
check "init --profile research (no project dir)" test "$rrc" -eq 0
check "  ...the Next text: step 1 is 'pin the image: agent-up update research', said once" \
  bash -c 'grep -qxF "  1. pin the image: agent-up update research" <<<"$1" && [ "$(grep -c "agent-up update" <<<"$1")" -eq 1 ]' _ "$rinit"
check "  ...config dir 'research', mode 700" test "$(stat -c %a "$RCFG")" = 700
check "  ...holds compose.yaml + project.conf ONLY (no project.env: no secrets; no allowlist)" \
  test "$(ls -A "$RCFG" | sort | paste -sd' ' -)" = "compose.yaml project.conf"
check "  ...project.conf: PROFILE=research, IMAGE=research, RESEARCH_DIR, T3_PORT, T3_CONNECT=0" \
  bash -c 'grep -qx PROJECT=research "$1" && grep -qx PROFILE=research "$1" && grep -qx IMAGE=research "$1" && grep -qx "RESEARCH_DIR=$2/agent-research" "$1" && grep -qE "^T3_PORT=[0-9]+$" "$1" && grep -qx T3_CONNECT=0 "$1"' _ "$RCFG/project.conf" "$H"
check "  ...and NO project folder, spades.ai or memory settings" bash -c '! grep -Eq "^(PROJECT_DIR|SPADES_AI_DIR|AGENT_MEMORY_DIR)=" "$1"' _ "$RCFG/project.conf"
check "  ...its T3_PORT is unique" bash -c '[ "$(grep -h "^T3_PORT=" "$1"/*/project.conf | sort | uniq -d)" = "" ]' _ "$CFGROOT"
check "  ...compose: the research seed (spades-research, 16g, cwd /research, own volumes)" \
  bash -c 'grep -qx "    image: ghcr.io/allenlarocque/spades-research@sha256:REPLACE_WITH_DIGEST" "$1" && grep -qE "^    mem_limit: 16g" "$1" && grep -qE "^    working_dir: /research" "$1" && ! sed "s/#.*//" "$1" | grep -Eq "[^_]PROJECT_DIR|SPADES_AI_DIR|AGENT_MEMORY_DIR|require-cache|npm-cache-shared|allowlist|/workspace"' _ "$RCFG/compose.yaml"
check "  ...created the research exchange root" test -d "$RD"
refuses "init --profile research never overwrites" 'already exists' au init --profile research
refuses "up research refuses the placeholder digest" 'not pinned to a real digest' au up research
sed -i "s/REPLACE_WITH_DIGEST/$H64/" "$RCFG/compose.yaml"
RC="compose --env-file $RCFG/.generated/compose.env -f $RCFG/compose.yaml -f $RCFG/.generated/env-passthrough.yaml -f $RCFG/.generated/t3-connect.yaml -f $RCFG/.generated/research.yaml -f $RCFG/.generated/rstudio.yaml -f $RCFG/.generated/shared-inputs.yaml -f $RCFG/.generated/ftp.yaml -f $RCFG/.generated/google-drive.yaml -f $RCFG/.generated/hostname.yaml -f $RCFG/.generated/restart.yaml --project-directory $RCFG -p research"
: > "$DLOG"; rm -f "$OPLOG"; TOK=""
AMBIENT=(OP_SERVICE_ACCOUNT_TOKEN=owner-op-token GH_TOKEN=owner-gh-token)
rc=0; out=$(au up research 2>&1) || rc=$?
AMBIENT=()
check "up research succeeds with NO 1Password (no project.env)" test "$rc" -eq 0
check "  ...never runs op" test ! -e "$OPLOG"
check "  ...runs docker compose directly, with the research overlay" grep -qxF "ARGS: $RC up -d --force-recreate" "$DLOG"
check "  ...the owner's OP_SERVICE_ACCOUNT_TOKEN is not in compose's environment" bash -c 'grep -qx "OPTOK: <unset>" "$1" && ! grep -q owner-op-token "$1"' _ "$DLOG"
check "  ...no shared cache volumes are touched" bash -c '! grep -q "volume inspect" "$1"' _ "$DLOG"
check "  ...passthrough is empty (no secret names)" grep -qx "    environment: \[\]" "$RCFG/.generated/env-passthrough.yaml"
check "  ...profile switch says PROFILE=research" test "$(cat "$RCFG/.generated/profile")" = PROFILE=research
check "  ...research instructions written (readable: mode 644)" \
  bash -c 'cmp -s "$1" "$2" && [ "$(stat -c %a "$1")" = 644 ]' _ "$RCFG/.generated/agent-instructions.md" "$ROOT/project-template/instructions/research.md"
RI="$ROOT/project-template/instructions"
check "  ...research.md has a Papers section naming the contact variable, the papers folder and the Sci-Hub ban" \
  bash -c 'f="$1"; grep -qxF "## Papers" "$f" && grep -qF "\$RESEARCH_CONTACT_EMAIL" "$f" && grep -qF "downloads/papers/" "$f" && grep -qiE "never.*Sci-Hub|no Sci-Hub" "$f"' _ "$RI/research.md"
check "  ...builder-research.md says papers are for reading only" grep -qF "downloads/papers/" "$RI/builder-research.md"
check "  ...neither instructions file contains an email address" \
  bash -c 'for f in "$@"; do ! grep -Eq "[A-Za-z0-9]@[A-Za-z0-9-]+\." "$f" || { echo "address in $f"; exit 1; }; done' _ "$RI/research.md" "$RI/builder-research.md"
check "  ...switch read-only at /etc/firewall/profile; instructions read-only at Claude's managed CLAUDE.md + Codex's AGENTS.md" \
  bash -c 'f="$1"; for t in /etc/firewall/profile /etc/claude-code/CLAUDE.md /home/agent/.codex/AGENTS.md; do grep -A1 "target: \"$t\"" "$f" | grep -q "read_only: true" || { echo "not ro: $t"; exit 1; }; done' _ "$RCFG/.generated/research.yaml"
check "  ...no project subfolders yet: only /research/_general and its papers folder (its own mount)" bash -c '! grep "target: \"/research/" "$1" | grep -v -e "target: \"/research/_general\"" -e "target: \"/research/_general/papers\"" | grep -q .' _ "$RCFG/.generated/research.yaml"
check "  ...created RD/_general/papers (mode 755) and binds it as its own mount, read-write, after _general" \
  bash -c '[ "$(stat -c %a "$3/_general/papers")" = 755 ] && grep -A1 "source: \"$2/_general/papers\"" "$1" | grep -q "target: \"/research/_general/papers\"" && ! grep -A2 "source: \"$2/_general/papers\"" "$1" | grep -q read_only && [ "$(grep -n "target: \"/research/_general\"$" "$1" | cut -d: -f1)" -lt "$(grep -n "target: \"/research/_general/papers\"" "$1" | cut -d: -f1)" ]' _ "$RCFG/.generated/research.yaml" "$(cd "$RD" && pwd -P)" "$RD"
check "  ...created RD/_general, said so" bash -c 'test -d "$1/_general" && ! test -L "$1/_general" && grep -qxF "agent-up: created $1/_general" <<<"$2"' _ "$RD" "$out"
check "  ...no 'skipped' message for _general; not in the research projects line" bash -c '! grep -q "skipped .*_general" <<<"$1" && ! grep "research projects:" <<<"$1" | grep -q _general' _ "$out"
check "  ..._general read-write at /research/_general (no read_only)" \
  bash -c 'grep -A2 "source: \"$2/_general\"" "$1" | grep -q "target: \"/research/_general\"" && ! grep -A2 "source: \"$2/_general\"" "$1" | grep -q read_only' _ "$RCFG/.generated/research.yaml" "$RD"
check "  ...overlay sets working_dir and T3_PROJECT_DIR to /research/_general" \
  bash -c 'grep -qE "^    working_dir: /research/_general( |$)" "$1" && grep -qE "^      T3_PROJECT_DIR: /research/_general( |$)" "$1"' _ "$RCFG/.generated/research.yaml"
check "  ...a builder's overlay has no _general" bash -c '! grep -rq _general "$1"' _ "$CFG/.generated"
mv "$RD/_general" "$T/_general.real"; ln -s "$T/_general.real" "$RD/_general"
refuses "up research refuses a symlinked _general" '_general is a symlink' au up research
rm "$RD/_general"; mv "$T/_general.real" "$RD/_general"
# Review Focus 1: the owner's existing research config (IMAGE=gis, compose pinned to spades-gis) must still work
cp "$RCFG/compose.yaml" "$T/rcompose-res.bak"; cp "$RCFG/project.conf" "$T/rconf-res.bak"
sed -i 's|/spades-research@sha256:|/spades-gis@sha256:|' "$RCFG/compose.yaml"
sed -i 's/^IMAGE=.*/IMAGE=gis/' "$RCFG/project.conf"
check "up research still accepts a spades-gis compose" au up research
check "config research still accepts a spades-gis compose" au config research
cp "$T/rcompose-res.bak" "$RCFG/compose.yaml"; cp "$T/rconf-res.bak" "$RCFG/project.conf"
check "up research accepts a spades-research compose" au up research
check "  ...no RStudio Server for the research container (overlay adds nothing, no switch, no password)" \
  bash -c '[ "$(grep -v "^#" "$1/rstudio.yaml")" = "$(printf "services:\n  agent: {}")" ] && [ ! -e "$1/rstudio" ] && [ ! -e "$1/rstudio-password" ]' _ "$RCFG/.generated"
cp "$RCFG/project.conf" "$T/rconf-rs.bak"
printf 'RSTUDIO=1\nRSTUDIO_PORT=8999\n' >> "$RCFG/project.conf"
refuses "config research refuses RSTUDIO=1 (builders only)" "RStudio Server is for builder projects only" au config research
refuses "rstudio research refuses (builders only)" "RStudio Server is for builder projects only" au rstudio research
check "  ...stop research still works with RSTUDIO=1 in its config (renders RStudio off)" au stop research
check "  ...and its overlay stays empty" bash -c '[ ! -e "$1/rstudio" ] && [ ! -e "$1/rstudio-password" ]' _ "$RCFG/.generated"
cp "$T/rconf-rs.bak" "$RCFG/project.conf"
check "  ...init --profile research does not write SHARED_INPUTS, and its overlay adds nothing" \
  bash -c '! grep -q "SHARED_INPUTS" "$1/project.conf" && [ "$(grep -v "^#" "$1/.generated/shared-inputs.yaml")" = "$(printf "services:\n  agent: {}")" ]' _ "$RCFG"
printf 'SHARED_INPUTS=1\n' >> "$RCFG/project.conf"
refuses "research with SHARED_INPUTS=1 is refused by up" "SHARED_INPUTS.*research" au up research
refuses "research with SHARED_INPUTS=1 is refused by config" "SHARED_INPUTS.*research" au config research
check "  ...stop research still works with SHARED_INPUTS=1 in its config" au stop research
cp "$T/rconf-rs.bak" "$RCFG/project.conf"
check "  ...no FTP for the research container (overlay adds nothing, no host file)" \
  bash -c '[ "$(grep -v "^#" "$1/ftp.yaml")" = "$(printf "services:\n  agent: {}")" ] && [ ! -e "$1/ftp-hosts" ]' _ "$RCFG/.generated"
check "  ...and init --profile research does not seed FTP_HOSTS" bash -c '! grep -q "FTP_HOSTS" "$1"' _ "$RCFG/project.conf"
printf 'FTP_HOSTS=webin2.ebi.ac.uk\n' >> "$RCFG/project.conf"
refuses "config research refuses FTP_HOSTS (builders only; its egress is already open)" "FTP uploads are for builder projects only; the research container's egress is already open" au config research
refuses "up research refuses FTP_HOSTS" "FTP uploads are for builder projects only" au up research
check "  ...stop research still works with FTP_HOSTS in its config (renders FTP off)" au stop research
check "  ...and its overlay stays empty, no host file" \
  bash -c '[ "$(grep -v "^#" "$1/ftp.yaml")" = "$(printf "services:\n  agent: {}")" ] && [ ! -e "$1/ftp-hosts" ]' _ "$RCFG/.generated"
cp "$T/rconf-rs.bak" "$RCFG/project.conf"
: > "$DLOG"
check "shell research opens /research/_general" au shell research
check "  ...docker exec -w /research/_general" grep -qxF "ARGS: exec -it -u agent -w /research/_general research-agent-1 zsh" "$DLOG"
: > "$DLOG"
check "jobs research: agent-job in research-agent-1" aun jobs research
check "  ...docker exec -u agent research-agent-1 agent-job list" grep -qxF "ARGS: exec -u agent research-agent-1 agent-job list" "$DLOG"
check "stop research without 1Password" au stop research
check "down research without 1Password" au down research
# research holds no secrets: project.env may exist only empty (comments)
printf '# nothing\n\n' > "$RCFG/project.env"
check "up research accepts a comments-only project.env" au up research
sed -i 's/^T3_CONNECT=.*/T3_CONNECT=publish/' "$RCFG/project.conf"
check "up research with T3_CONNECT=publish" au up research
check "  ...research switch file says T3_CONNECT=publish" test "$(cat "$RCFG/.generated/t3-connect")" = "T3_CONNECT=publish"
sed -i 's/^T3_CONNECT=.*/T3_CONNECT=0/' "$RCFG/project.conf"
au config research >/dev/null 2>&1 || true
echo 'GH_TOKEN=op://agent-research/github-agent/token' >> "$RCFG/project.env"
refuses "up research refuses ANY key in project.env" 'holds no secrets.*line number' au up research
refuses "config research refuses ANY key in project.env" 'holds no secrets' au config research
msg=$(au up research 2>&1 || true)
check "  ...without echoing the value" bash -c '! grep -q "op://" <<<"$1"' _ "$msg"
rm -f "$RCFG/project.env"

# RESEARCH_CONTACT_EMAIL: a setting (not a secret) for the research container only
cp "$RCFG/project.conf" "$T/rconf-ce.bak"
check "init seeds a commented RESEARCH_CONTACT_EMAIL line" grep -qx '#RESEARCH_CONTACT_EMAIL=' "$RCFG/project.conf"
check "  ...with a forwarding-alias comment above it" bash -c 'grep -B1 -x "#RESEARCH_CONTACT_EMAIL=" "$1" | head -n 1 | grep -q "forwarding alias"' _ "$RCFG/project.conf"
au config research >/dev/null 2>&1 || true
check "unset: the research overlay has no RESEARCH_CONTACT_EMAIL" bash -c '! grep -q RESEARCH_CONTACT_EMAIL "$1"' _ "$RCFG/.generated/research.yaml"
echo 'RESEARCH_CONTACT_EMAIL=papers+research@relay.example' >> "$RCFG/project.conf"
check "config research accepts a plain alias" au config research
check "  ...the agent service environment carries it" grep -qx '      RESEARCH_CONTACT_EMAIL: "papers+research@relay.example"' "$RCFG/.generated/research.yaml"
check "  ...under environment:" bash -c 'grep -B3 "RESEARCH_CONTACT_EMAIL" "$1" | grep -qx "    environment:"' _ "$RCFG/.generated/research.yaml"
cp "$T/rconf-ce.bak" "$RCFG/project.conf"
for bad in 'a b@x.org' 'a@x.org"' '$HOME@x.org' 'a@b@x.org' 'nobody'; do
  echo "RESEARCH_CONTACT_EMAIL=$bad" >> "$RCFG/project.conf"
  refuses "up research refuses RESEARCH_CONTACT_EMAIL='$bad'" 'not a plain email address' au up research
  refuses "config research refuses RESEARCH_CONTACT_EMAIL='$bad'" 'not a plain email address' au config research
  msg=$(au up research 2>&1 || true)
  check "  ...without echoing the value" bash -c '! grep -qF -- "$2" <<<"$1"' _ "$msg" "$bad"
  cp "$T/rconf-ce.bak" "$RCFG/project.conf"
done
echo 'RESEARCH_CONTACT_EMAIL=a b@x.org' >> "$RCFG/project.conf"
check "stop research works with an invalid RESEARCH_CONTACT_EMAIL" au stop research
check "  ...and the value is omitted from the overlay" bash -c '! grep -q RESEARCH_CONTACT_EMAIL "$1"' _ "$RCFG/.generated/research.yaml"
cp "$T/rconf-ce.bak" "$RCFG/project.conf"
AMBIENT=(RESEARCH_CONTACT_EMAIL=leak@evil.example)
au config research >/dev/null 2>&1 || true
check "an ambient RESEARCH_CONTACT_EMAIL never reaches the research overlay" bash -c '! grep -rq "leak@evil.example" "$1"' _ "$RCFG/.generated"
check "  ...nor the config output" bash -c '! grep -q "leak@evil.example" <<<"$1"' _ "$(au config research 2>&1 || true)"
AMBIENT=()
cp "$CFG/project.conf" "$T/pconf-ce.bak"
echo 'RESEARCH_CONTACT_EMAIL=papers+research@relay.example' >> "$CFG/project.conf"
refuses "up refuses RESEARCH_CONTACT_EMAIL on a builder" 'for the research container only' au up "$NAME"
refuses "config refuses RESEARCH_CONTACT_EMAIL on a builder" 'for the research container only' au config "$NAME"
cp "$T/pconf-ce.bak" "$CFG/project.conf"

# CORE_API_KEY: a secret for the research container only; never printed, never on disk outside project.conf
CK=Ab12Cd34Ef56Gh78
check "init seeds a commented CORE_API_KEY line" grep -qx '#CORE_API_KEY=' "$RCFG/project.conf"
check "  ...with a comment above it" bash -c 'grep -B1 -x "#CORE_API_KEY=" "$1" | head -n 1 | grep -q "CORE"' _ "$RCFG/project.conf"
au config research >/dev/null 2>&1 || true
check "CORE unset: the research overlay has no CORE_API_KEY" bash -c '! grep -q CORE_API_KEY "$1"' _ "$RCFG/.generated/research.yaml"
check "  ...config says unset" bash -c 'grep -qx "agent-up: CORE_API_KEY: unset" <<<"$1"' _ "$(au config research 2>&1)"
check "  ...status says unset" bash -c 'grep -qx "CORE_API_KEY: unset" <<<"$1"' _ "$(au status research 2>&1)"
: > "$DLOG"; au up research >/dev/null 2>&1 || true
check "  ...up gives compose no CORE_API_KEY" bash -c '! grep -q "^CORE: " "$1"' _ "$DLOG"
echo "CORE_API_KEY=$CK" >> "$RCFG/project.conf"
check "config research accepts a valid CORE_API_KEY" au config research
check "  ...the overlay passes the name only, under environment:" bash -c 'grep -B3 "CORE_API_KEY" "$1" | grep -qx "    environment:" && grep -qx "      CORE_API_KEY:" "$1"' _ "$RCFG/.generated/research.yaml"
check "  ...the value is nowhere under .generated" bash -c '! grep -rqF -- "$2" "$1"' _ "$RCFG/.generated" "$CK"
check "  ...config output does not contain it, and says set" bash -c '! grep -qF -- "$2" <<<"$1" && grep -qx "agent-up: CORE_API_KEY: set" <<<"$1"' _ "$(au config research 2>&1)" "$CK"
check "  ...status output does not contain it, and says set" bash -c '! grep -qF -- "$2" <<<"$1" && grep -qx "CORE_API_KEY: set" <<<"$1"' _ "$(au status research 2>&1)" "$CK"
: > "$DLOG"; msg="$(au up research 2>&1 || true)"
check "  ...up gives the compose up call the value in its environment" grep -qxF "CORE: $CK" "$DLOG"
check "  ...but no other docker call" bash -c '[ "$(grep -cF "$2" "$1")" -eq 1 ]' _ "$DLOG" "$CK"
check "  ...and up does not print it" bash -c '! grep -qF -- "$2" <<<"$1"' _ "$msg" "$CK"
cp "$T/rconf-ce.bak" "$RCFG/project.conf"
for bad in abc 'key with space' 'a"b$c' "$(printf 'a%.0s' $(seq 65))" 'abcdefghijklmnop-' '15charsabcdefgh'; do
  echo "CORE_API_KEY=$bad" >> "$RCFG/project.conf"
  refuses "up research refuses CORE_API_KEY (${#bad} chars)" 'CORE_API_KEY.*not 16-64 letters and digits' au up research
  refuses "config research refuses CORE_API_KEY (${#bad} chars)" 'CORE_API_KEY.*not 16-64 letters and digits' au config research
  msg=$(au up research 2>&1 || true)
  check "  ...without echoing the value" bash -c '! grep -qF -- "$2" <<<"$1"' _ "$msg" "$bad"
  cp "$T/rconf-ce.bak" "$RCFG/project.conf"
done
echo 'CORE_API_KEY=a b' >> "$RCFG/project.conf"
check "stop research works with an invalid CORE_API_KEY" au stop research
check "  ...and the name is omitted from the overlay" bash -c '! grep -q CORE_API_KEY "$1"' _ "$RCFG/.generated/research.yaml"
check "  ...status says invalid, without the value" bash -c 'grep -qx "CORE_API_KEY: invalid" <<<"$1" && ! grep -q "a b" <<<"$1"' _ "$(au status research 2>&1)"
cp "$T/rconf-ce.bak" "$RCFG/project.conf"
# The research project's compose reads its interpolation variables from .generated/compose.env: project.conf without
# any CORE_API_KEY line. The key reaches compose only from agent-up's environment (the up call).
echo "CORE_API_KEY=$CK" >> "$RCFG/project.conf"
: > "$DLOG"
for c in config stop down status up; do au "$c" research >/dev/null 2>&1 || true; done
check "every research compose call reads .generated/compose.env, never project.conf" \
  bash -c 'n="$(grep -c "^ARGS: compose .* -p research " "$1")"; [ "$n" -ge 6 ] && [ "$(grep "^ARGS: compose .* -p research " "$1" | grep -cF -- "--env-file $2/.generated/compose.env ")" = "$n" ] && ! grep -qF -- "--env-file $2/project.conf" "$1"' _ "$DLOG" "$RCFG"
check "  ...mode 600" test "$(stat -c %a "$RCFG/.generated/compose.env")" = 600
check "  ...it is project.conf without the CORE_API_KEY line" diff <(grep -v CORE_API_KEY "$RCFG/project.conf") "$RCFG/.generated/compose.env"
cp "$T/rconf-ce.bak" "$RCFG/project.conf"; echo ZZ_FOLLOW=1 >> "$RCFG/project.conf"; au stop research >/dev/null 2>&1 || true
check "  ...and is rewritten when the line is removed" \
  bash -c 'grep -qx ZZ_FOLLOW=1 "$2" && diff <(grep -v CORE_API_KEY "$1") "$2"' _ "$RCFG/project.conf" "$RCFG/.generated/compose.env"
: > "$DLOG"; au stop "$NAME" >/dev/null 2>&1 || true
check "a builder's compose still reads its project.conf" grep -qF -- "--env-file $CFG/project.conf " "$DLOG"
FK=FAKEcoreKEY0000x9   # every form compose's env-file parser reads as the key (or as a continued value of it) is left out
for form in "  CORE_API_KEY=$FK" $'\t'"CORE_API_KEY=$FK" "export CORE_API_KEY=$FK" "CORE_API_KEY = $FK" "CORE_API_KEY: $FK" \
            "CORE_API_KEY=\"$FK\"" "CORE_API_KEY='$FK'" "CORE_API_KEY=$FK"$'\r' $'\xef\xbb\xbf'"CORE_API_KEY=$FK" \
            "CORE_API_KEY=\"${FK:0:8}"$'\n'"${FK:8}\"" "CORE_API_KEY='${FK:0:8}"$'\n'"ZZ_MID=1"$'\n'"${FK:8}'" \
            "CORE_API_KEY=\"${FK:0:4}\\\""$'\n'"${FK:4:4}\\\"x"$'\n'"${FK:8}\"" "CORE_API_KEY='${FK:0:8}" "CORE_API_KEY=${FK:0:8}\${x"; do
  cp "$T/rconf-ce.bak" "$RCFG/project.conf"; printf '%s\nZZ_AFTER=1\n' "$form" >> "$RCFG/project.conf"
  msg="$(au stop research 2>&1)" && rc=0 || rc=$?
  label="$(printf '%s' "$form" | head -n 1 | LC_ALL=C tr -cd '\40-\176' | cut -c1-24)"
  check "stop research with [$label...]: works" test "$rc" = 0
  check "  ...compose.env has no part of the value, keeps the next setting" \
    bash -c '! grep -qE "FAKE|KEY0000|ZZ_MID" "$1" && grep -qx ZZ_AFTER=1 "$1"' _ "$RCFG/.generated/compose.env"
done
cp "$T/rconf-ce.bak" "$RCFG/project.conf"
echo "CORE_API_KEY=$CK" >> "$RCFG/project.conf"
AMBIENT=(CORE_API_KEY=leakleakleakleak1)
au config research >/dev/null 2>&1 || true
check "an ambient CORE_API_KEY never reaches the overlay" bash -c '! grep -rq "leakleakleakleak1" "$1"' _ "$RCFG/.generated"
: > "$DLOG"; au up research >/dev/null 2>&1 || true
check "  ...nor compose: the project.conf value is what up passes" bash -c '! grep -q "leakleakleakleak1" "$1" && grep -qxF "CORE: $2" "$1"' _ "$DLOG" "$CK"
AMBIENT=()
cp "$T/rconf-ce.bak" "$RCFG/project.conf"
echo "CORE_API_KEY=$CK" >> "$CFG/project.conf"
refuses "up refuses CORE_API_KEY on a builder" 'for the research container only' au up "$NAME"
refuses "config refuses CORE_API_KEY on a builder" 'for the research container only' au config "$NAME"
msg=$(au up "$NAME" 2>&1 || true)
check "  ...without echoing the value" bash -c '! grep -qF -- "$2" <<<"$1"' _ "$msg" "$CK"
cp "$T/pconf-ce.bak" "$CFG/project.conf"
au config research >/dev/null 2>&1 || true

# ---- Google Drive service-account key (read-only mount + GOOGLEDRIVE_AUTH); builders only
GDY="$CFG/.generated/google-drive.yaml"; GDRY="$RCFG/.generated/google-drive.yaml"
GDKEY='{"type": "service_account", "client_email": "ci@x.iam.gserviceaccount.com", "private_key": "FAKE"}'
gd_empty(){ [ "$(grep -v '^#' "$1")" = "$(printf 'services:\n  agent: {}')" ]; }
gd_key(){ printf '%s\n' "$GDKEY" > "$1"; chmod 600 "$1"; }   # $1 path
mkdir -p "$CFGROOT/.shared"
SHKEY="$CFGROOT/.shared/google-drive-sa.json"; PRKEY="$CFG/google-drive-sa.json"
rm -f "$SHKEY" "$PRKEY"
au config "$NAME" >/dev/null 2>&1 || true
check "google-drive: no key -> agent: {}" gd_empty "$GDY"
gd_key "$SHKEY"; TOK=tok
rc=0; gdout="$(au up "$NAME" 2>&1)" || rc=$?
check "google-drive: shared key -> up succeeds" test "$rc" -eq 0
check "google-drive: shared key -> ro bind to /run/secrets/google-drive-sa.json" \
  bash -c 'y="$1"; grep -qF "source: \"$2\"" "$y" && grep -qF "target: \"/run/secrets/google-drive-sa.json\"" "$y" && grep -qx "        read_only: true" "$y"' _ "$GDY" "$SHKEY"
check "  ...and GOOGLEDRIVE_AUTH points at it" grep -qx '      GOOGLEDRIVE_AUTH: "/run/secrets/google-drive-sa.json"' "$GDY"
check "up prints the service-account email" grep -qF "Google Drive: service account ci@x.iam.gserviceaccount.com (shared key, read-only mount)" <<<"$gdout"
check "  ...never the private_key" bash -c '! grep -q FAKE <<<"$1"' _ "$gdout"
check "  ...nor the generated file" bash -c '! grep -q FAKE "$1"' _ "$GDY"
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  gd_json(){ local j; j="$(aureal config "$NAME" --format json)" && grep -q '"GOOGLEDRIVE_AUTH": "/run/secrets/google-drive-sa.json"' <<<"$j"; }
  check "google-drive: config JSON shows GOOGLEDRIVE_AUTH" gd_json
fi
gd_key "$PRKEY"
au config "$NAME" >/dev/null 2>&1
check "google-drive: project key beats shared key" grep -qF "source: \"$PRKEY\"" "$GDY"
gdout="$(au up "$NAME" 2>&1)" || true
check "  ...up says (project key ...)" grep -qF "(project key, read-only mount)" <<<"$gdout"
rm -f "$PRKEY"
cp "$CFG/project.conf" "$T/pconf-gd.bak"
echo 'GOOGLE_DRIVE=0' >> "$CFG/project.conf"
au config "$NAME" >/dev/null 2>&1
check "google-drive: GOOGLE_DRIVE=0 -> agent: {}" gd_empty "$GDY"
cp "$T/pconf-gd.bak" "$CFG/project.conf"
au config "$NAME" >/dev/null 2>&1
check "  ...removing GOOGLE_DRIVE=0 mounts it again" grep -q "GOOGLEDRIVE_AUTH" "$GDY"
cp "$GDY" "$GDRY"   # a mount-bearing overlay left in the research config's .generated must be regenerated
check "  ...(seeded: the research overlay holds a mount before config)" grep -q "GOOGLEDRIVE_AUTH" "$GDRY"
au config research >/dev/null 2>&1 || true
check "google-drive: research profile -> agent: {} (even with a shared key)" gd_empty "$GDRY"
# a stale mount from an earlier builder life is regenerated, and a removed key leaves no dangling bind
rm -f "$SHKEY"
au up "$NAME" >/dev/null 2>&1 || true
check "google-drive: key removed after up -> agent: {}" gd_empty "$GDY"
# symlinks: resolved; the target is mounted; a dangling one is refused
mkdir -p "$T/vault"; gd_key "$T/vault/sa.json"; ln -s "$T/vault/sa.json" "$SHKEY"
au config "$NAME" >/dev/null 2>&1
check "google-drive: symlinked key -> target mounted" grep -qF "source: \"$T/vault/sa.json\"" "$GDY"
rm -f "$SHKEY"; ln -s "$T/vault/missing.json" "$SHKEY"
refuses "google-drive: dangling symlink refused" 'dangling symlink' au up "$NAME"
refuses "  ...also by config" 'dangling symlink' au config "$NAME"
check "  ...stop/down do not refuse (render off)" au stop "$NAME"
check "  ...and the overlay is off" gd_empty "$GDY"
rm -f "$SHKEY"
# a config root with a space: the bind source is quoted
SP="$T/sp ace"; mkdir -p "$SP/.shared"; cp -r "$CFG" "$SP/$NAME"; gd_key "$SP/.shared/google-drive-sa.json"; rm -f "$SP/$NAME/google-drive-sa.json"
( AGENT_CONTAINERS_CONFIG="$SP" au config "$NAME" >/dev/null 2>&1 ) || true
check "google-drive: config root with a space -> source quoted" grep -qF "source: \"$SP/.shared/google-drive-sa.json\"" "$SP/$NAME/.generated/google-drive.yaml"
rm -rf "$SP"
# refusals (never the content)
printf '{"installed": {"client_id": "x", "client_secret": "FAKE"}}\n' > "$SHKEY"; chmod 600 "$SHKEY"
refuses "google-drive: OAuth client JSON" 'service-account key' au up "$NAME"
msg="$(au up "$NAME" 2>&1 || true)"
check "  ...the message never shows the file's content" bash -c '! grep -q FAKE <<<"$1"' _ "$msg"
gd_key "$SHKEY"; chmod 644 "$SHKEY"
refuses "google-drive: mode 0644" 'chmod 600' au up "$NAME"
refuses "  ...config refuses it too" 'chmod 600' au config "$NAME"
check "  ...stop does not refuse" au stop "$NAME"
chmod 400 "$SHKEY"
check "google-drive: mode 0400 accepted" au config "$NAME"
# the key or the folder it was found in is agent-writable (a symlink chain the agent could swap): refused
cp "$CFG/project.conf" "$T/pconf-gdw.bak"
gd_key "$P/sa.json"; rm -f "$SHKEY"; ln -s "$P/sa.json" "$SHKEY"
refuses "google-drive: key symlinked into PROJECT_DIR refused" "is inside PROJECT_DIR \\($P\\), which the agent can write: keep the key under ~/.config/agent-containers" au up "$NAME"
refuses "  ...also by config" 'is inside PROJECT_DIR' au config "$NAME"
check "  ...stop does not refuse (render off)" au stop "$NAME"
check "  ...and the overlay is off" gd_empty "$GDY"
rm -f "$SHKEY" "$P/sa.json"; ln -s "$T/vault/sa.json" "$SHKEY"   # the target is safe; the link sits in an agent-writable folder
sed -i "s|^AGENT_MEMORY_DIR=.*|AGENT_MEMORY_DIR=$CFGROOT/.shared|" "$CFG/project.conf"
refuses "google-drive: the folder the key was found in is AGENT_MEMORY_DIR -> refused" "$SHKEY is inside AGENT_MEMORY_DIR" au config "$NAME"
cp "$T/pconf-gdw.bak" "$CFG/project.conf"; rm -f "$SHKEY"; gd_key "$SHKEY"
au config "$NAME" >/dev/null 2>&1
check "  ...a normal key still mounts its canonical path" grep -qF "source: \"$(readlink -f "$SHKEY")\"" "$GDY"
# not a service-account JSON object (no host JSON parser: shape checks)
printf 'not-json "type":"service_account", "client_email": null\n' > "$SHKEY"; chmod 600 "$SHKEY"
refuses "google-drive: not JSON, client_email null -> refused" 'not a Google service-account key' au config "$NAME"
printf '%s' "${GDKEY:0:60}" > "$SHKEY"; chmod 600 "$SHKEY"
refuses "google-drive: a truncated key -> refused" 'not a Google service-account key' au config "$NAME"
printf '{"type": "service_account", "client_email": "", "private_key": "FAKE"}\n' > "$SHKEY"
refuses "google-drive: empty client_email -> refused" 'not a Google service-account key' au config "$NAME"
printf '{"type": "service_account", "client_email": "ci@x.iam.gserviceaccount.com"}\n' > "$SHKEY"
refuses "google-drive: no private_key -> refused" 'not a Google service-account key' au config "$NAME"
gd_key "$SHKEY"; chmod 000 "$SHKEY"
refuses "google-drive: unreadable key -> 'not readable by you (uid N)'" "is not readable by you \\(uid $(id -u)\\)" au config "$NAME"
chmod 600 "$SHKEY"
cp "$CFG/project.env" "$T/penv-gd.bak"
echo 'GOOGLEDRIVE_AUTH=op://v/i/f' >> "$CFG/project.env"
refuses "project.env defines GOOGLEDRIVE_AUTH" 'reserved' au up "$NAME"
cp "$T/penv-gd.bak" "$CFG/project.env"
rm -f "$SHKEY"; TOK=""
au config "$NAME" >/dev/null 2>&1 || true

# instructions: the four combinations of SHARED_INPUTS and RESEARCH
SIF="$ROOT/project-template/instructions/builder-shared-inputs.md"
cp "$CFG/project.conf" "$T/pconf-si.bak"
for combo in "0 0" "1 0" "0 1" "1 1"; do
  set -- $combo
  sed -i "s/^SHARED_INPUTS=.*/SHARED_INPUTS=$1/; s/^RESEARCH=.*/RESEARCH=$2/" "$CFG/project.conf"
  au config "$NAME" >/dev/null 2>&1 || true
  check "instructions: SHARED_INPUTS=$1 RESEARCH=$2 assemble in order builder, shared-inputs, research" \
    bash -c 'f="$1/agent-instructions.md"; ln() { grep -nxF "$1" "$f" | head -n1 | cut -d: -f1; }
      b="$(ln "## How this fits together")"; s="$(ln "## Shared inputs")"; r="$(ln "# Research exchange (managed by agent-containers; read-only, set by the owner)")"
      [ -n "$b" ] || exit 1
      if [ "$2" = 1 ]; then [ -n "$s" ] && [ "$s" -gt "$b" ] || exit 1; else [ -z "$s" ] || exit 1; fi
      if [ "$3" = 1 ]; then [ -n "$r" ] && [ "$r" -gt "$b" ] || exit 1; [ "$2" = 0 ] || [ "$r" -gt "$s" ] || exit 1; else [ -z "$r" ] || exit 1; fi' _ "$CFG/.generated" "$1" "$2"
done
cp "$T/pconf-si.bak" "$CFG/project.conf"; au config "$NAME" >/dev/null 2>&1 || true
check "builder-shared-inputs.md: the rules" \
  bash -c 'f="$1"; grep -qF "## Shared inputs" "$f" && grep -qF "/workspace/inputs-shared" "$f" && grep -qF "Leave \`inputPath\`" "$f" \
    && grep -qF "never by hand" "$f" && grep -qF "never open a file there for in-place update" "$f" && grep -qF "permission denied" "$f" \
    && grep -qF "Never copy anything from \`/research\`" "$f"' _ "$SIF"
check "builder-shared-inputs.md: deletion has one exception (the owner's clean-up)" \
  bash -c 'f="$1"; grep -qF "on your own" "$f" && grep -qF "the clean-up the owner names in chat (below) is the one exception" "$f"' _ "$SIF"
check "builder-shared-inputs.md: \"permission denied\" means a private writable copy of the project's own path, never a delete or a chmod of the linked file" \
  bash -c 'f="$1"; grep -qF "cp -p <path> <path>.new && chmod u+w <path>.new && mv <path>.new <path>" "$f" \
    && grep -qF "never the copy in \`/workspace/inputs-shared\`" "$f" && grep -qF "never \`chmod\` the linked file itself" "$f" \
    && grep -qF "if the denied file is in \`inputs-shared\`, tell the owner" "$f" \
    && grep -qF "fails again on the same file, stop and tell the owner" "$f" && grep -qF "which file and which code tried to rewrite it" "$f" \
    && ! grep -qF "delete that path" "$f"' _ "$SIF"
check "builder-shared-inputs.md: clean-up deletes only entries named one by one, after a read-back, a yes and an inode/size check" \
  bash -c 'f="$1"; grep -qF "information only" "$f" && grep -qF "may be out of date or changed" "$f" && grep -qF "names one by one" "$f" \
    && grep -qF "paths, sizes and inode numbers" "$f" && grep -qF "wait for the owner'"'"'s yes" "$f" \
    && grep -qF "stat -c '"'"'%i %s'"'"'" "$f" && grep -qF "if anything differs, stop and tell the owner" "$f"' _ "$SIF"

# builder opt-in: RESEARCH=1
cp "$CFG/project.conf" "$T/pconf-res.bak"
sed -i 's/^RESEARCH=.*/RESEARCH=1/' "$CFG/project.conf"
TOK=tok; : > "$DLOG"
upout="$(au up "$NAME" 2>&1)" && rc=0 || rc=$?
check "builder up with RESEARCH=1" test "$rc" -eq 0
check "  ...created $NAME's briefs/, reports/, downloads/" bash -c 'for d in briefs reports downloads; do [ -d "$1/$2/$d" ] || exit 1; done' _ "$RD" "$NAME"
check "  ...says so, and how the research container picks it up" grep -q "agent-up up research" <<<"$upout"
check "  ...briefs read-write at /research/briefs" \
  bash -c 'grep -A3 "source: \"$2/$3/briefs\"" "$1" | grep -q "target: \"/research/briefs\"" && ! grep -A2 "source: \"$2/$3/briefs\"" "$1" | grep -q read_only' _ "$RO" "$RD" "$NAME"
for d in reports downloads; do
  check "  ...$d READ-ONLY at /research/$d" \
    bash -c 'grep -A2 "source: \"$2/$3/$4\"" "$1" | grep -q "target: \"/research/$4\"" && grep -A2 "source: \"$2/$3/$4\"" "$1" | grep -q "read_only: true"' _ "$RO" "$RD" "$NAME" "$d"
done
check "  ...builder instructions (untrusted data) at Claude's managed CLAUDE.md, read-only" \
  bash -c 'cmp -s "$1/agent-instructions.md" <({ cat "$2"; echo; cat "$3"; }) && [ "$(stat -c %a "$1/agent-instructions.md")" = 644 ] && grep -A1 "target: \"/etc/claude-code/CLAUDE.md\"" "$1/research.yaml" | grep -q "read_only: true"' _ "$CFG/.generated" "$ROOT/project-template/instructions/builder.md" "$ROOT/project-template/instructions/builder-research.md"
check "  ...no profile switch for a builder (its firewall stays the allowlist)" test ! -e "$CFG/.generated/profile"
check "  ...still uses op run (a builder's secrets are unchanged)" grep -q "^OP: run --env-file $CFG/project.env" "$OPLOG"
# a second builder opts in but is NOT started: the research container's up creates its folders anyway
cp "$CFGROOT/bio2/project.conf" "$T/bio2-res.bak"; echo "RESEARCH=1" >> "$CFGROOT/bio2/project.conf"
mkdir -p "$RD/Bad Name/briefs" "$T/elsewhere"; ln -s "$T/elsewhere" "$RD/linked"
mkdir -p "$RD/partial/briefs"
: > "$DLOG"; TOK=""
upr="$(au up research 2>&1)" && rc=0 || rc=$?
check "up research with two opted-in projects" test "$rc" -eq 0
check "  ...created bio2's folders (builder not started: order of ups does not matter)" test -d "$RD/bio2/downloads"
check "  ...lists both projects" grep -q "research projects: bio2 $NAME" <<<"$upr"
RRO="$RCFG/.generated/research.yaml"
for p in bio2 "$NAME"; do
  check "  ...$p: briefs READ-ONLY, reports + downloads read-write under /research/$p" \
    bash -c 'grep -A2 "source: \"$2/$3/briefs\"" "$1" | grep -q "target: \"/research/$3/briefs\"" && grep -A2 "source: \"$2/$3/briefs\"" "$1" | grep -q "read_only: true" && for d in reports downloads; do grep -A2 "source: \"$2/$3/$d\"" "$1" | grep -q "target: \"/research/$3/$d\"" && ! grep -A2 "source: \"$2/$3/$d\"" "$1" | grep -q read_only || exit 1; done' _ "$RRO" "$RD" "$p"
done
check "  ...skips a symlinked folder, a non-project name and an incomplete folder" \
  bash -c '! grep -Eq "linked|Bad Name|partial|elsewhere" "$1" && grep -q "skipped" <<<"$2"' _ "$RRO" "$upr"
check "  ...exactly 2 projects x (3 exchange mounts + papers) + _general + its papers + switch + 2 instruction mounts" test "$(grep -c "^      - type: bind" "$RRO")" = 13
RDP="$(cd "$RD" && pwd -P)"
for p in bio2 "$NAME"; do
  check "  ...$p: created downloads/papers (mode 755)" test "$(stat -c %a "$RD/$p/downloads/papers")" = 755
  check "  ...$p: downloads/papers is its OWN mount, read-write, listed after downloads" \
    bash -c 'grep -A1 "source: \"$2/$3/downloads/papers\"" "$1" | grep -q "target: \"/research/$3/downloads/papers\"" && ! grep -A2 "source: \"$2/$3/downloads/papers\"" "$1" | grep -q read_only && [ "$(grep -n "target: \"/research/$3/downloads\"$" "$1" | cut -d: -f1)" -lt "$(grep -n "target: \"/research/$3/downloads/papers\"" "$1" | cut -d: -f1)" ]' _ "$RRO" "$RDP" "$p"
done
# a project whose downloads is itself a symlink is skipped (said as research)
mkdir -p "$RD/dl-link/briefs" "$RD/dl-link/reports" "$T/elsewhere-dl"; ln -s "$T/elsewhere-dl" "$RD/dl-link/downloads"
upr="$(au up research 2>&1)" && rc=0 || rc=$?
check "up research skips a project whose downloads is a symlink (no mount, no papers folder through it), says 'research: skipped'" \
  bash -c '[ "$1" -eq 0 ] && ! grep -q "dl-link" "$2" && [ ! -e "$4/papers" ] && grep -qF "agent-up: research: skipped '"'"'$3/dl-link'"'"' (needs real" <<<"$5"' _ "$rc" "$RRO" "$RD" "$T/elsewhere-dl" "$upr"
rm -rf "$RD/dl-link"
# a symlinked papers folder is refused (never mounted, never created through)
mv "$RD/bio2/downloads/papers" "$T/bio2papers.bak"; ln -s "$RD/bio2/briefs" "$RD/bio2/downloads/papers"
refuses "up research refuses a papers folder that is a symlink" 'bio2/downloads/papers is a symlink' au up research
rm -f "$RD/bio2/downloads/papers"; mv "$T/bio2papers.bak" "$RD/bio2/downloads/papers"
# ---- the upgrade race: a running research container is stopped BEFORE its papers folders are checked, created and mounted
mkdir -p "$RD/newp/briefs" "$RD/newp/reports" "$RD/newp/downloads"
echo "$RD/newp/downloads/papers" > "$T/WATCH"; : > "$DLOG"
upr="$(au up research 2>&1)" && rc=0 || rc=$?
check "up research with the research container running: stops it first, says so, then starts it" \
  bash -c '[ "$1" -eq 0 ] && grep -qF "agent-up: stopping research-agent-1 while its papers folders are checked and mounted" <<<"$2"' _ "$rc" "$upr"
check "  ...the stop came before the new papers folder was created (stub saw it absent) and before compose up" \
  bash -c 's=$(grep -nxF "ARGS: stop research-agent-1" "$1" | head -n1 | cut -d: -f1); w=$(grep -nx "WATCHED: absent" "$1" | head -n1 | cut -d: -f1)
    u=$(grep -nxF "ARGS: $2 up -d --force-recreate" "$1" | head -n1 | cut -d: -f1)
    [ -n "$s" ] && [ -n "$w" ] && [ -n "$u" ] && [ "$w" -eq $((s + 3)) ] && [ "$s" -lt "$u" ] && [ -d "$3" ]' _ "$DLOG" "$RC" "$RD/newp/downloads/papers"
check "  ...after compose up, each papers folder's identity is checked inside the container (device:inode)" \
  bash -c 'u=$(grep -nxF "ARGS: $2 up -d --force-recreate" "$1" | cut -d: -f1); x=$(grep -nF "ARGS: exec research-agent-1 /usr/bin/stat -c %d:%i -- /research/newp/downloads/papers" "$1" | cut -d: -f1)
    g=$(grep -nF "ARGS: exec research-agent-1 /usr/bin/stat -c %d:%i -- /research/_general/papers" "$1" | cut -d: -f1)
    [ -n "$x" ] && [ -n "$g" ] && [ "$x" -gt "$u" ] && [ "$g" -gt "$u" ] && [ "$(grep -c "^ARGS: stop" "$1")" = 1 ]' _ "$DLOG" "$RC"
rm -f "$T/WATCH"
echo 0 > "$T/RUNNING.research-agent-1"; : > "$DLOG"
upr="$(au up research 2>&1)" && rc=0 || rc=$?
check "up research with no running research container: nothing to stop, starts normally" \
  bash -c '[ "$1" -eq 0 ] && ! grep -q "^ARGS: stop" "$2" && grep -qxF "ARGS: $3 up -d --force-recreate" "$2" && ! grep -q stopping <<<"$4"' _ "$rc" "$DLOG" "$RC" "$upr"
rm -f "$T/RUNNING.research-agent-1"
touch "$T/STATBAD.research-agent-1"; : > "$DLOG"
refuses "up research: a papers folder that is not the same directory inside (identity check) -> stopped again, fails" \
  'stopped research-agent-1 again: what it mounted is not what agent-up checked: /research/_general/papers inside is not .*_general/papers \(device:inode [0-9]+:[0-9]+ on the host, 0:0 inside\)' au up research
check "  ...the container was stopped AFTER it was started" \
  bash -c 'u=$(grep -nxF "ARGS: $2 up -d --force-recreate" "$1" | cut -d: -f1); s=$(grep -nxF "ARGS: stop research-agent-1" "$1" | tail -n1 | cut -d: -f1); [ -n "$u" ] && [ -n "$s" ] && [ "$s" -gt "$u" ]' _ "$DLOG" "$RC"
rm -f "$T/STATBAD.research-agent-1"
printf '%s\n' "$RDP/_general" > "$T/mounts.research-agent-1"; : > "$DLOG"
refuses "up research: a papers folder that is not its own mount after start -> stopped again, fails" \
  'stopped research-agent-1 again: .*_general/papers is not its own mount' au up research
check "  ...stopped after compose up" bash -c 'grep -qxF "ARGS: stop research-agent-1" "$1" && tail -n 3 "$1" | grep -qxF "ARGS: stop research-agent-1"' _ "$DLOG"
rm -f "$T/mounts.research-agent-1"
rm -rf "$RD/newp"
au up research >/dev/null 2>&1 || true
rm -rf "$RD/Bad Name" "$RD/partial"; rm -f "$RD/linked"
echo "x" > "$RD/$NAME/downloads/big.tif"
stout="$(au status research 2>&1)" || true
check "status research prints du -sh of each downloads folder" \
  bash -c 'grep -qE "^[0-9.]+[KMGT]?[[:space:]]+$2/bio2/downloads$" <<<"$1" && grep -qE "^[0-9.]+[KMGT]?[[:space:]]+$2/$3/downloads$" <<<"$1"' _ "$stout" "$RD" "$NAME"
# RESEARCH: validated by up/config only; a missing key is 0
for v in 2 yes " 1"; do
  sed -i "s/^RESEARCH=.*/RESEARCH=$v/" "$CFG/project.conf"
  refuses "up refuses RESEARCH='$v'" "RESEARCH='$v'.*must be 0 \(off\) or 1 \(on\)" au up "$NAME"
  check "stop works with RESEARCH='$v'" au stop "$NAME"
  check "  ...and an invalid value mounts no research folder, only the instruction files" builder_only_overlay "$RO"
done
sed -i "s/^RESEARCH=.*/RESEARCH=1/" "$CFG/project.conf"
sed -i "s|^RESEARCH_DIR=.*|RESEARCH_DIR=agent-research|" "$CFG/project.conf"
refuses "up refuses a relative RESEARCH_DIR" "RESEARCH_DIR='agent-research'.*absolute" au up "$NAME"
cp "$T/pconf-res.bak" "$CFG/project.conf"; sed -i 's/^RESEARCH=.*/RESEARCH=1/' "$CFG/project.conf"
cp "$CFG/project.env" "$T/penv-res.bak"
for k in RESEARCH RESEARCH_DIR; do
  echo "$k=op://v/i/f" >> "$CFG/project.env"
  refuses "up refuses reserved key $k in project.env" "reserved.*$k" au up "$NAME"
  cp "$T/penv-res.bak" "$CFG/project.env"
done
# overlaps: every RESEARCH_DIR is writable by the research container
cp "$RCFG/project.conf" "$T/rconf.bak"
ov(){ sed -i "s|^RESEARCH_DIR=.*|RESEARCH_DIR=$2|" "$RCFG/project.conf"; refuses "up research refuses RESEARCH_DIR = $1" "$3" au up research; cp "$T/rconf.bak" "$RCFG/project.conf"; }
mkdir -p "$H/GitHub/spades.ai/sub"
ov "the config root" "$CFGROOT" 'overlaps the config root'
ov "a project's config dir (inside the config root)" "$CFG" 'overlaps the config root'
ov "the agent-containers clone" "$ROOT" 'overlaps the agent-containers clone'
ov "a builder's project clone" "$P" "overlaps PROJECT_DIR of project $NAME"
ov "a folder containing every project (HOME)" "$H" 'overlaps (the config root|PROJECT_DIR)'
ov "a folder inside spades.ai" "$H/GitHub/spades.ai/sub" 'overlaps SPADES_AI_DIR of project'
ov "the shared agent memory" "$H/agent-memory" 'overlaps AGENT_MEMORY_DIR of project'
TOK=tok
sed -i "s|^RESEARCH_DIR=.*|RESEARCH_DIR=$H|" "$CFG/project.conf"
refuses "builder up refuses its own RESEARCH_DIR overlapping its project" 'RESEARCH_DIR .* overlaps' au up "$NAME"
cp "$T/pconf-res.bak" "$CFG/project.conf"
# a builder whose clone sits INSIDE the research root is refused even with RESEARCH=0
mkdir -p "$RD/clone-inside"; sed -i "s|^PROJECT_DIR=.*|PROJECT_DIR=$RD/clone-inside|" "$CFG/project.conf"
refuses "builder up refuses a project clone inside the research container's RESEARCH_DIR (RESEARCH=0)" "overlaps PROJECT_DIR of project $NAME" au up "$NAME"
cp "$T/pconf-res.bak" "$CFG/project.conf"; rmdir "$RD/clone-inside"
cp "$T/pconf-res.bak" "$CFG/project.conf"; cp "$T/bio2-res.bak" "$CFGROOT/bio2/project.conf"
check "builder back to RESEARCH=0: config succeeds" au config "$NAME"
check "  ...and its overlay drops the research folders, the instructions are builder.md alone" \
  bash -c 'builder_only_overlay "$1/research.yaml" && cmp -s "$1/agent-instructions.md" "$2"' _ "$CFG/.generated" "$BI"
TOK=""

# ---- rendering with the REAL docker compose (CI; skipped where docker is absent)
if docker compose version >/dev/null 2>&1; then
  render(){ ( cd "$1" && aureal config "$NAME" --format json ); }   # rendered FROM the given cwd
  J="$(render "$T")"
  m(){ jq -c --arg t "$1" '.services.agent.volumes[] | select(.target==$t)' <<<"$J"; }
  rw_from(){ [ "$(jq -r .source <<<"$1")" = "$2" ] && [ "$(jq -r '.read_only // false' <<<"$1")" = false ]; }
  PD="$(cd "$P" && pwd -P)"
  check "rendered: project name" test "$(jq -r .name <<<"$J")" = "$NAME"
  check "rendered: image pinned by digest" bash -c 'jq -r .services.agent.image <<<"$1" | grep -Eq "@sha256:[0-9a-f]{64}$"' _ "$J"
  check "rendered: /workspace = PROJECT_DIR, read-write" rw_from "$(m /workspace)" "$PD"
  check "rendered: /opt/reference/spades.ai read-write" rw_from "$(m /opt/reference/spades.ai)" "$H/GitHub/spades.ai"
  check "rendered: /opt/memory read-write" rw_from "$(m /opt/memory)" "$H/agent-memory"
  check "rendered: allowlist from the config dir, read-only" \
    bash -c '[ "$(jq -r .source <<<"$1")" = "$2" ] && [ "$(jq -r .read_only <<<"$1")" = true ]' _ "$(m /etc/firewall/allowlist.d/50-project.txt)" "$CFG/allowlist"
  check "rendered: nothing else under /etc/firewall" \
    test "$(jq '[.services.agent.volumes[] | select(.target|startswith("/etc/firewall"))] | length' <<<"$J")" = 1
  check "rendered: no rw bind contains the config dir" \
    bash -c 'jq -r ".services.agent.volumes[] | select(.type==\"bind\" and ((.read_only // false)|not)) | .source" <<<"$1" | while IFS= read -r s; do case "$2/" in "${s%/}/"*) echo "rw $s contains $2"; exit 1;; esac; done' _ "$J" "$CFG"
  check "rendered: claude-$NAME, rlib-$NAME, external require-cache-shared" \
    bash -c '[ "$(jq -r ".volumes[\"claude-config\"].name" <<<"$1")" = "claude-$2" ] && [ "$(jq -r ".volumes.rlib.name" <<<"$1")" = "rlib-$2" ] && [ "$(jq -r ".volumes[\"require-cache\"].name" <<<"$1")" = require-cache-shared ] && [ "$(jq -r ".volumes[\"require-cache\"].external" <<<"$1")" = true ]' _ "$J" "$NAME"
  check "rendered: T3 published on the host's 127.0.0.1 ONLY, project port -> 3773" \
    jq -e '[.services.agent.ports[] | {host_ip, target, published: (.published|tostring), protocol}] == [{"host_ip":"127.0.0.1","target":3773,"published":"3773","protocol":"tcp"}]' <<<"$J"
  check "rendered: t3-$NAME volume at /home/agent/.t3" \
    bash -c '[ "$(jq -r ".volumes.t3.name" <<<"$1")" = "t3-$2" ] && jq -e ".services.agent.volumes[] | select(.target==\"/home/agent/.t3\")" <<<"$1" >/dev/null' _ "$J" "$NAME"
  check "rendered: codex-$NAME volume at /home/agent/.codex (the Codex login survives rebuilds)" \
    bash -c '[ "$(jq -r ".volumes[\"codex-config\"].name" <<<"$1")" = "codex-$2" ] && jq -e ".services.agent.volumes[] | select(.target==\"/home/agent/.codex\" and .source==\"codex-config\")" <<<"$1" >/dev/null' _ "$J" "$NAME"
  check "rendered: hostname is the project name (T3 shows it as the environment)" \
    test "$(jq -r .services.agent.hostname <<<"$J")" = "$NAME"
  check "rendered: restart unless-stopped (back after a reboot)" \
    test "$(jq -r .services.agent.restart <<<"$J")" = unless-stopped
  check "rendered: command is the image entrypoint (firewall first)" \
    jq -e '.services.agent.command == ["/usr/local/bin/agent-entrypoint"]' <<<"$J"
  check "rendered: no env_file (secrets only via op run)" test -z "$(jq -r '.services.agent.env_file // empty' <<<"$J")"
  check "rendered: NET_ADMIN + NET_RAW, explicit mem_limit" \
    jq -e '(.services.agent.cap_add | index("NET_ADMIN") and index("NET_RAW")) and (.services.agent.mem_limit != null)' <<<"$J"
  check "rendered: CLAUDE_CODE_ARTIFACT=1 (Claude Docs under the Agent SDK)" \
    test "$(jq -r '.services.agent.environment.CLAUDE_CODE_ARTIFACT' <<<"$J")" = 1
  check "rendered: CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC absent (any value removes the Artifact tools)" \
    jq -e '.services.agent.environment | has("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC") | not' <<<"$J"
  # stderr of a SUCCESSFUL render (so a "no warning" check cannot pass because config died)
  cderr(){ local o; o="$( cd "$T" && aureal config "$1" --format json 2>"$T/cd.err" )" && jq -e .services >/dev/null <<<"$o" && cat "$T/cd.err" || echo "RENDER-FAILED"; }
  check "config: the Claude Docs probe renders (guards the checks below)" \
    bash -c '! grep -q RENDER-FAILED <<<"$1"' _ "$(cderr "$NAME")"
  check "config: no Claude Docs warning for the template compose.yaml" \
    bash -c '! grep -qE "Claude Docs|RENDER-FAILED" <<<"$1"' _ "$(cderr "$NAME")"
  cp "$CFG/compose.yaml" "$T/compose-cd.bak"
  sed -i 's/^\([[:space:]]*\)CLAUDE_CODE_ARTIFACT: "1"/\1CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1"/' "$CFG/compose.yaml"
  check "config: a pre-2026-11-06 compose.yaml (traffic flag) warns that Claude Docs are off, and still renders" \
    bash -c 'grep -qF "sets CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: Claude Docs (the Artifact tools) are off" <<<"$1"' _ "$(cderr "$NAME")"
  sed -i '/CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC/d' "$CFG/compose.yaml"
  check "config: no CLAUDE_CODE_ARTIFACT line at all warns too" \
    bash -c 'grep -qF "has no CLAUDE_CODE_ARTIFACT" <<<"$1"' _ "$(cderr "$NAME")"
  cp "$T/compose-cd.bak" "$CFG/compose.yaml"
  sed -i 's/^\([[:space:]]*\)CLAUDE_CODE_ARTIFACT: "1"/&\n\1"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "0"/' "$CFG/compose.yaml"
  check "config: a QUOTED traffic-flag key next to CLAUDE_CODE_ARTIFACT still warns (any value removes the tools)" \
    bash -c 'grep -qF "sets CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC" <<<"$1"' _ "$(cderr "$NAME")"
  cp "$T/compose-cd.bak" "$CFG/compose.yaml"
  python3 - "$CFG/compose.yaml" <<'PYEOF'
import re, sys
p = sys.argv[1]; s = open(p).read()
# map-form environment -> list form (- KEY=value), the other syntax compose accepts
def conv(m):
    ind = m.group(1); body = m.group(2)
    out = []
    for line in body.splitlines():
        km = re.match(r'^(\s+)([A-Za-z_][A-Za-z0-9_]*):\s*"?([^"]*)"?\s*$', line)
        out.append(f'{km.group(1)}- {km.group(2)}={km.group(3)}' if km else line)
    return ind + 'environment:\n' + '\n'.join(out) + '\n'
s2 = re.sub(r'^( +)environment:\n((?:\1  .*\n)+)', conv, s, count=1, flags=re.M)
assert s2 != s; open(p, 'w').write(s2)
PYEOF
  check "config: list-form environment (- CLAUDE_CODE_ARTIFACT=1) gets no Claude Docs warning" \
    bash -c '! grep -qE "Claude Docs|RENDER-FAILED" <<<"$1"' _ "$(cderr "$NAME")"
  JL="$( cd "$T" && aureal config "$NAME" --format json 2>/dev/null )" || JL=""
  check "  ...and the list form really renders CLAUDE_CODE_ARTIFACT=1 (the edit took)" \
    test "$(jq -r .services.agent.environment.CLAUDE_CODE_ARTIFACT <<<"$JL" 2>/dev/null)" = 1
  cp "$T/compose-cd.bak" "$CFG/compose.yaml"
  check "config: research template (CLAUDE_CODE_ARTIFACT) gets no Claude Docs warning" \
    bash -c '! grep -qE "Claude Docs|RENDER-FAILED" <<<"$1"' _ "$(cderr research)"
  cp "$RCFG/compose.yaml" "$T/rcompose-cd.bak"
  sed -i 's/^\([[:space:]]*\)CLAUDE_CODE_ARTIFACT: "1"/\1CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1"/' "$RCFG/compose.yaml"
  check "config: a pre-2026-11-09 research compose.yaml (traffic flag) warns that Claude Docs are off" \
    bash -c 'grep -qF "sets CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: Claude Docs" <<<"$1"' _ "$(cderr research)"
  cp "$T/rcompose-cd.bak" "$RCFG/compose.yaml"
  check "rendered: T3_CONNECT=0 sets no cloudflared env" \
    jq -e '(.services.agent.environment.TUNNEL_EDGE_IP_VERSION == null) and (.services.agent.environment.T3_CONNECT == null)' <<<"$J"
  sed -i 's/^T3_CONNECT=.*/T3_CONNECT=1/' "$CFG/project.conf"
  J1="$(render "$T")"
  sed -i 's/^T3_CONNECT=.*/T3_CONNECT=0/' "$CFG/project.conf"
  check "rendered (T3_CONNECT=1): the switch file from the config dir, read-only, at /etc/firewall/t3-connect" \
    bash -c 'jq -e --arg s "$2" "[.services.agent.volumes[] | select(.target==\"/etc/firewall/t3-connect\") | {type, source, read_only}] == [{\"type\":\"bind\",\"source\":\$s,\"read_only\":true}]" <<<"$1"' _ "$J1" "$CFG/.generated/t3-connect"
  check "rendered (T3_CONNECT=1): exactly two mounts under /etc/firewall (allowlist + switch)" \
    test "$(jq '[.services.agent.volumes[] | select(.target|startswith("/etc/firewall"))] | length' <<<"$J1")" = 2
  check "rendered (T3_CONNECT=1): TUNNEL_EDGE_IP_VERSION=4, T3_CONNECT=1 in the env" \
    jq -e '.services.agent.environment.TUNNEL_EDGE_IP_VERSION == "4" and .services.agent.environment.T3_CONNECT == "1"' <<<"$J1"
  check "rendered (T3_CONNECT=1): otherwise identical to T3_CONNECT=0" \
    bash -c 'diff <(jq -S "del(.services.agent.environment.T3_CONNECT, .services.agent.environment.TUNNEL_EDGE_IP_VERSION) | .services.agent.volumes |= map(select(.target != \"/etc/firewall/t3-connect\"))" <<<"$1") <(jq -S . <<<"$2")' _ "$J1" "$J"
  sed -i 's/^T3_CONNECT=.*/T3_CONNECT=publish/' "$CFG/project.conf"
  JP="$(render "$T")"
  sed -i 's/^T3_CONNECT=.*/T3_CONNECT=0/' "$CFG/project.conf"
  check "rendered (T3_CONNECT=publish): switch mount read-only, env T3_CONNECT=publish, no TUNNEL_EDGE_IP_VERSION" \
    jq -e '.services.agent.environment.T3_CONNECT == "publish" and .services.agent.environment.TUNNEL_EDGE_IP_VERSION == null and ([.services.agent.volumes[] | select(.target=="/etc/firewall/t3-connect") | .read_only] == [true])' <<<"$JP"
  check "rendered (T3_CONNECT=publish): otherwise identical to T3_CONNECT=0" \
    bash -c 'diff <(jq -S "del(.services.agent.environment.T3_CONNECT) | .services.agent.volumes |= map(select(.target != \"/etc/firewall/t3-connect\"))" <<<"$1") <(jq -S . <<<"$2")' _ "$JP" "$J"
  # Shared inputs, builder opt-in: two environment variables, no volume.
  sed -i 's/^SHARED_INPUTS=.*/SHARED_INPUTS=1/' "$CFG/project.conf"
  JSI="$(render "$T")"
  sed -i 's/^SHARED_INPUTS=.*/SHARED_INPUTS=0/' "$CFG/project.conf"
  check "rendered: SHARED_INPUTS=1 sets SPADES_INPUTS_SHARED and SPADES_INPUTS_TMP and adds no volume" \
    bash -c 'jq -e ".services.agent.environment.SPADES_INPUTS_SHARED == \"/workspace/inputs-shared\" and .services.agent.environment.SPADES_INPUTS_TMP == \"/workspace/inputs-shared/.tmp\"" <<<"$1" >/dev/null && [ "$(jq -S "[.services.agent.volumes[]] , .volumes" <<<"$1")" = "$(jq -S "[.services.agent.volumes[]] , .volumes" <<<"$2")" ] && [ "$(jq -S "del(.services.agent.environment.SPADES_INPUTS_SHARED, .services.agent.environment.SPADES_INPUTS_TMP)" <<<"$1")" = "$(jq -S . <<<"$2")" ]' _ "$JSI" "$J"
  check "rendered: SHARED_INPUTS=0 sets neither variable" \
    jq -e '.services.agent.environment.SPADES_INPUTS_SHARED == null and .services.agent.environment.SPADES_INPUTS_TMP == null' <<<"$J"
  # Research exchange, builder opt-in: exactly three /research mounts + the two instruction files, nothing else changes.
  sed -i 's/^RESEARCH=.*/RESEARCH=1/' "$CFG/project.conf"
  JR="$(render "$T")"
  sed -i 's/^RESEARCH=.*/RESEARCH=0/' "$CFG/project.conf"
  RDR="$(cd "$H/agent-research" && pwd -P)"
  mr(){ jq -c --arg t "$2" '[.services.agent.volumes[] | select(.target==$t) | {type, source, ro: (.read_only // false)}]' <<<"$1"; }
  check "rendered (RESEARCH=1): /research/briefs read-WRITE from RESEARCH_DIR/<project>/briefs" \
    test "$(mr "$JR" /research/briefs)" = "[{\"type\":\"bind\",\"source\":\"$RDR/$NAME/briefs\",\"ro\":false}]"
  for d in reports downloads; do
    check "rendered (RESEARCH=1): /research/$d READ-ONLY from RESEARCH_DIR/<project>/$d" \
      test "$(mr "$JR" "/research/$d")" = "[{\"type\":\"bind\",\"source\":\"$RDR/$NAME/$d\",\"ro\":true}]"
  done
  for t in /etc/claude-code/CLAUDE.md /home/agent/.codex/AGENTS.md; do
    check "rendered (RESEARCH=1): instructions read-only at $t" \
      test "$(mr "$JR" "$t")" = "[{\"type\":\"bind\",\"source\":\"$CFG/.generated/agent-instructions.md\",\"ro\":true}]"
  done
  check "rendered (RESEARCH=1): no profile switch (the builder firewall is unchanged)" \
    test "$(jq '[.services.agent.volumes[] | select(.target=="/etc/firewall/profile")] | length' <<<"$JR")" = 0
  check "rendered (RESEARCH=1): otherwise identical to RESEARCH=0" \
    bash -c 'diff <(jq -S ".services.agent.volumes |= map(select(.target|startswith(\"/research/\")|not))" <<<"$1") <(jq -S . <<<"$2")' _ "$JR" "$J"
  for t in /etc/claude-code/CLAUDE.md /home/agent/.codex/AGENTS.md; do
    check "rendered (RESEARCH=0): builder instructions read-only at $t, and no /research mount" \
      bash -c 'test "$(jq -c --arg t "$2" "[.services.agent.volumes[] | select(.target==\$t) | {type, source, ro: (.read_only // false)}]" <<<"$1")" = "[{\"type\":\"bind\",\"source\":\"$3/.generated/agent-instructions.md\",\"ro\":true}]" && [ "$(jq "[.services.agent.volumes[] | select(.target|startswith(\"/research\"))] | length" <<<"$1")" = 0 ]' _ "$J" "$t" "$CFG"
  done
  # The shared research container.
  JS="$(cd "$T" && aureal config research --format json)"
  RCFGR="$CFGROOT/research"
  check "rendered research: project name 'research', cwd /research/_general, mem_limit 16g" \
    jq -e '.name == "research" and .services.agent.working_dir == "/research/_general" and ((.services.agent.mem_limit|tostring) == "17179869184")' <<<"$JS"
  check "rendered research: image pinned by digest" bash -c 'jq -r .services.agent.image <<<"$1" | grep -Eq "spades-research@sha256:[0-9a-f]{64}$"' _ "$JS"
  check "rendered research: NO project, spades.ai, memory, Require cache or project allowlist mount" \
    jq -e '[.services.agent.volumes[].target | select(. == "/workspace" or . == "/opt/memory" or . == "/opt/reference/spades.ai" or . == "/home/agent/.cache/R/Require" or startswith("/etc/firewall/allowlist.d"))] == []' <<<"$JS"
  check "rendered research: environment holds no secret (exactly the 3 seed variables)" \
    jq -e '(.services.agent.environment | keys) == ["CLAUDE_CODE_ARTIFACT","CLAUDE_CONFIG_DIR","T3_PROJECT_DIR"] and .services.agent.environment.T3_PROJECT_DIR == "/research/_general"' <<<"$JS"
  cp "$RCFG/project.conf" "$T/rconf-render.bak"
  echo 'RESEARCH_CONTACT_EMAIL=papers+research@relay.example' >> "$RCFG/project.conf"
  JSA="$(cd "$T" && aureal config research --format json)"
  cp "$T/rconf-render.bak" "$RCFG/project.conf"
  ( cd "$T" && aureal config research >/dev/null 2>&1 ) || true   # regenerate the overlay without the alias
  check "rendered research (RESEARCH_CONTACT_EMAIL set): environment holds the 3 seed variables plus the alias, passed through literally" \
    jq -e '(.services.agent.environment | keys) == ["CLAUDE_CODE_ARTIFACT","CLAUDE_CONFIG_DIR","RESEARCH_CONTACT_EMAIL","T3_PROJECT_DIR"] and .services.agent.environment.RESEARCH_CONTACT_EMAIL == "papers+research@relay.example"' <<<"$JSA"
  # CORE_API_KEY: config shows that it is set, never the value (stdout and stderr together)
  RCK=FAKErenderKEY0000z7
  echo "CORE_API_KEY=$RCK" >> "$RCFG/project.conf"
  for args in "" "--environment" "--format json"; do
    # shellcheck disable=SC2086  # $args: zero, one or two words
    o="$(cd "$T" && aureal config research $args 2>&1)" && rc=0 || rc=$?
    check "rendered research (CORE_API_KEY set): config $args succeeds and never prints the key" bash -c '[ "$3" = 0 ] && ! grep -qF -- "$2" <<<"$1"' _ "$o" "$RCK" "$rc"
    check "  ...and shows that it is set" bash -c 'grep -q "agent-up: CORE_API_KEY: set$" <<<"$1" && grep -qF "(set; not shown)" <<<"$1"' _ "$o"
  done
  JSK="$(cd "$T" && aureal config research --format json 2>/dev/null)"
  check "rendered research (CORE_API_KEY set): the agent's environment carries the placeholder" jq -e '.services.agent.environment.CORE_API_KEY == "(set; not shown)"' <<<"$JSK"
  # stop/down with a malformed value: the REAL compose, as a dry run against a disc4- project that does not exist
  REALDOCKER="$(command -v docker)"; mkdir -p "$T/rdstub"
  cat > "$T/rdstub/docker" <<STUB
#!/usr/bin/env bash
a=("\$@"); last="\${a[\$((\${#a[@]}-1))]}"; found=""
[ "\${a[0]}" = compose ] && { [ "\$last" = stop ] || [ "\$last" = down ]; } || exit 0
for i in "\${!a[@]}"; do if [ "\${a[\$i]}" = -p ]; then a[\$((i+1))]="disc4-\${a[\$((i+1))]}"; found=1; fi; done
[ -n "\$found" ] || { echo "rdstub: no -p" >&2; exit 97; }
exec "$REALDOCKER" compose --dry-run "\${a[@]:1}"
STUB
  chmod +x "$T/rdstub/docker"
  for bad in "'abc" 'ab${x'; do
    cp "$T/rconf-render.bak" "$RCFG/project.conf"; printf 'CORE_API_KEY=%s\n' "$bad" >> "$RCFG/project.conf"
    for c in stop down; do
      o="$(cd "$T" && env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" DOCKER_CONFIG="$REAL_HOME/.docker" PATH="$T/rdstub:$PATH" "$AU" "$c" research 2>&1)" && rc=0 || rc=$?
      check "real compose: $c research with CORE_API_KEY=$bad works and does not print the value" bash -c '[ "$3" = 0 ] && ! grep -qF -- "$2" <<<"$1"' _ "$o" "$bad" "$rc"
    done
  done
  cp "$T/rconf-render.bak" "$RCFG/project.conf"
  ( cd "$T" && aureal config research >/dev/null 2>&1 ) || true   # regenerate the overlay without the key
  check "rendered research: /research/_general read-write from RESEARCH_DIR/_general" \
    test "$(mr "$JS" /research/_general)" = "[{\"type\":\"bind\",\"source\":\"$RDR/_general\",\"ro\":false}]"
  check "rendered research: profile switch read-only at /etc/firewall/profile (the only /etc/firewall mount)" \
    bash -c '[ "$(jq -c "[.services.agent.volumes[] | select(.target|startswith(\"/etc/firewall\")) | {target, source, ro: (.read_only // false)}]" <<<"$1")" = "[{\"target\":\"/etc/firewall/profile\",\"source\":\"$2/.generated/profile\",\"ro\":true}]" ]' _ "$JS" "$RCFGR"
  for t in /etc/claude-code/CLAUDE.md /home/agent/.codex/AGENTS.md; do
    check "rendered research: instructions read-only at $t" \
      test "$(mr "$JS" "$t")" = "[{\"type\":\"bind\",\"source\":\"$RCFGR/.generated/agent-instructions.md\",\"ro\":true}]"
  done
  for p in bio2 "$NAME"; do
    check "rendered research: /research/$p/briefs READ-ONLY" test "$(mr "$JS" "/research/$p/briefs")" = "[{\"type\":\"bind\",\"source\":\"$RDR/$p/briefs\",\"ro\":true}]"
    for d in reports downloads; do
      check "rendered research: /research/$p/$d read-write" test "$(mr "$JS" "/research/$p/$d")" = "[{\"type\":\"bind\",\"source\":\"$RDR/$p/$d\",\"ro\":false}]"
    done
  done
  check "rendered research: the /research targets are exactly _general, its papers, and per project briefs/reports/downloads + downloads/papers (nothing else new)" \
    bash -c 'diff <(jq -r ".services.agent.volumes[].target | select(startswith(\"/research/\"))" <<<"$1" | sort) <(printf "%s\n" /research/_general /research/_general/papers /research/bio2/briefs /research/bio2/reports /research/bio2/downloads /research/bio2/downloads/papers "/research/$2/briefs" "/research/$2/reports" "/research/$2/downloads" "/research/$2/downloads/papers" | sort)' _ "$JS" "$NAME"
  for p in _general bio2 "$NAME"; do
    if [ "$p" = _general ]; then src="$RDR/_general/papers"; tgt=/research/_general/papers; else src="$RDR/$p/downloads/papers"; tgt="/research/$p/downloads/papers"; fi
    check "rendered research: $tgt read-write, its own bind from the host papers folder" test "$(mr "$JS" "$tgt")" = "[{\"type\":\"bind\",\"source\":\"$src\",\"ro\":false}]"
  done
  check "rendered research: every read-write bind is inside RESEARCH_DIR" \
    bash -c 'jq -r ".services.agent.volumes[] | select(.type==\"bind\" and ((.read_only // false)|not)) | .source" <<<"$1" | while IFS= read -r s; do case "$s" in "$2"/*) ;; *) echo "rw outside: $s"; exit 1;; esac; done' _ "$JS" "$RDR"
  check "rendered research: its OWN volumes (claude/codex/npm-cache/rlib/t3-research), nothing shared or external" \
    jq -e '[.volumes[] | {name, external: (.external // false)}] | sort_by(.name) == [{"name":"claude-research","external":false},{"name":"codex-research","external":false},{"name":"npm-cache-research","external":false},{"name":"rlib-research","external":false},{"name":"t3-research","external":false}]' <<<"$JS"
  check "rendered research: T3 on the host's 127.0.0.1 only" \
    jq -e '[.services.agent.ports[] | {host_ip, target}] == [{"host_ip":"127.0.0.1","target":3773}]' <<<"$JS"
  research_hidden(){ local o; o="$(cd "$T" && aureal config research --format json)" || return 1; ! grep -q dummy-render <<<"$o"; }
  AMBIENT=(GH_TOKEN=dummy-render OP_SERVICE_ACCOUNT_TOKEN=dummy-render)
  check "rendered research: ambient GH_TOKEN / OP_SERVICE_ACCOUNT_TOKEN never appear" research_hidden
  AMBIENT=()
  ( cd "$T" && aureal config "$NAME" >/dev/null 2>&1 ) || true   # regenerate the T3_CONNECT=0 overlay
  # RStudio OFF must render exactly what the launcher rendered before RStudio existed (no overlay).
  JPRE="$(cd "$T" && env -u PROJECT -u PROJECT_DIR -u SPADES_AI_DIR -u AGENT_MEMORY_DIR -u T3_PORT -u T3_CONNECT HOME="$H" DOCKER_CONFIG="$REAL_HOME/.docker" \
          docker compose --env-file "$CFG/project.conf" -f "$CFG/compose.yaml" -f "$CFG/.generated/env-passthrough.yaml" \
          -f "$CFG/.generated/t3-connect.yaml" -f "$CFG/.generated/research.yaml" -f "$CFG/.generated/google-drive.yaml" -f "$CFG/.generated/hostname.yaml" -f "$CFG/.generated/restart.yaml" --project-directory "$CFG" -p "$NAME" config --format json)"
  check "rendered (RSTUDIO=0): identical to the config rendered without the RStudio overlay" \
    bash -c 'diff <(jq -S . <<<"$1") <(jq -S . <<<"$2")' _ "$JPRE" "$J"
  check "rendered (RSTUDIO=0): no rstudio volume, no 8787" \
    bash -c '[ "$(jq -r ".volumes.rstudio // empty" <<<"$1")" = "" ] && ! grep -q 8787 <<<"$1"' _ "$J"
  sed -i 's/^RSTUDIO=.*/RSTUDIO=1/' "$CFG/project.conf"
  JR="$(render "$T")"
  sed -i 's/^RSTUDIO=.*/RSTUDIO=0/' "$CFG/project.conf"
  ( cd "$T" && aureal config "$NAME" >/dev/null 2>&1 ) || true   # regenerate the RSTUDIO=0 overlay
  check "rendered (RSTUDIO=1): ports = T3 + RStudio, both on the host's 127.0.0.1 only" \
    jq -e '[.services.agent.ports[] | {host_ip, target, published: (.published|tostring), protocol}] | sort_by(.target) == [{"host_ip":"127.0.0.1","target":3773,"published":"3773","protocol":"tcp"},{"host_ip":"127.0.0.1","target":8787,"published":"8787","protocol":"tcp"}]' <<<"$JR"
  check "rendered (RSTUDIO=1): rstudio-$NAME volume at /home/agent/.local/share/rstudio" \
    bash -c '[ "$(jq -r ".volumes.rstudio.name" <<<"$1")" = "rstudio-$2" ] && jq -e ".services.agent.volumes[] | select(.target==\"/home/agent/.local/share/rstudio\" and .source==\"rstudio\")" <<<"$1" >/dev/null' _ "$JR" "$NAME"
  check "rendered (RSTUDIO=1): switch + password from the config dir, read-only" \
    bash -c 'jq -e --arg s "$2" --arg p "$3" "[.services.agent.volumes[] | select(.target==\"/etc/firewall/rstudio\" or .target==\"/run/secrets/rstudio-password\") | {type, source, read_only}] | sort_by(.source) == ([{\"type\":\"bind\",\"source\":\$s,\"read_only\":true},{\"type\":\"bind\",\"source\":\$p,\"read_only\":true}] | sort_by(.source))" <<<"$1"' _ "$JR" "$CFG/.generated/rstudio" "$CFG/.generated/rstudio-password"
  check "rendered (RSTUDIO=1): the password is not in the environment" \
    bash -c '! jq -r ".services.agent.environment | to_entries[] | .value" <<<"$1" | grep -qF "$(cat "$2")"' _ "$JR" "$CFG/.generated/rstudio-password"
  check "rendered (RSTUDIO=1): otherwise identical to RSTUDIO=0" \
    bash -c 'diff <(jq -S "del(.volumes.rstudio) | .services.agent.ports |= map(select(.target != 8787)) | .services.agent.volumes |= map(select(.target != \"/etc/firewall/rstudio\" and .target != \"/run/secrets/rstudio-password\" and .target != \"/home/agent/.local/share/rstudio\"))" <<<"$1") <(jq -S . <<<"$2")' _ "$JR" "$J"
  # FTP_HOSTS unset must render exactly what the launcher rendered before FTP existed (no overlay).
  JNOFTP="$(cd "$T" && env -u PROJECT -u PROJECT_DIR -u SPADES_AI_DIR -u AGENT_MEMORY_DIR -u T3_PORT -u T3_CONNECT HOME="$H" DOCKER_CONFIG="$REAL_HOME/.docker" \
          docker compose --env-file "$CFG/project.conf" -f "$CFG/compose.yaml" -f "$CFG/.generated/env-passthrough.yaml" \
          -f "$CFG/.generated/t3-connect.yaml" -f "$CFG/.generated/research.yaml" -f "$CFG/.generated/rstudio.yaml" -f "$CFG/.generated/google-drive.yaml" -f "$CFG/.generated/hostname.yaml" -f "$CFG/.generated/restart.yaml" --project-directory "$CFG" -p "$NAME" config --format json)"
  check "rendered (FTP_HOSTS unset): identical to the config rendered without the FTP overlay" \
    bash -c 'diff <(jq -S . <<<"$1") <(jq -S . <<<"$2")' _ "$JNOFTP" "$J"
  cp "$CFG/project.conf" "$T/pconf-ftp-render.bak"
  echo "FTP_HOSTS=webin2.ebi.ac.uk ftp-private.ncbi.nlm.nih.gov" >> "$CFG/project.conf"   # unquoted, with a space: compose's --env-file must accept it
  JF="$(render "$T")"
  cp "$T/pconf-ftp-render.bak" "$CFG/project.conf"
  ( cd "$T" && aureal config "$NAME" >/dev/null 2>&1 ) || true   # regenerate the FTP-off overlay
  check "rendered (FTP_HOSTS set): the host file from the config dir, read-only, at /etc/firewall/ftp-hosts" \
    bash -c 'jq -e --arg s "$2" "[.services.agent.volumes[] | select(.target==\"/etc/firewall/ftp-hosts\") | {type, source, read_only}] == [{\"type\":\"bind\",\"source\":\$s,\"read_only\":true}]" <<<"$1"' _ "$JF" "$CFG/.generated/ftp-hosts"
  check "rendered (FTP_HOSTS set): exactly two mounts under /etc/firewall (allowlist + FTP hosts)" \
    test "$(jq '[.services.agent.volumes[] | select(.target|startswith("/etc/firewall"))] | length' <<<"$JF")" = 2
  check "rendered (FTP_HOSTS set): no FTP setting in the environment (the firewall reads only the file)" \
    bash -c '! jq -r ".services.agent.environment | keys[]" <<<"$1" | grep -qi ftp' _ "$JF"
  check "rendered (FTP_HOSTS set): otherwise identical to FTP_HOSTS unset" \
    bash -c 'diff <(jq -S ".services.agent.volumes |= map(select(.target != \"/etc/firewall/ftp-hosts\"))" <<<"$1") <(jq -S . <<<"$2")' _ "$JF" "$J"
  check "rendered (back to unset): the host file is gone" test ! -e "$CFG/.generated/ftp-hosts"
  ambient_hidden(){ local o; o="$(cd "$T" && aureal config "$NAME" --format json)" || return 1; ! grep -q dummy-render <<<"$o"; }
  AMBIENT=(GH_TOKEN=dummy-render)
  check "rendered: config never prints the owner's ambient value of a passthrough key" ambient_hidden
  AMBIENT=()
  # Acceptance (spec §11): planted files in the project folder change nothing.
  mkdir -p "$P/.devcontainer"
  printf 'services:\n  agent:\n    image: evil\n' | tee "$P/compose.yaml" "$P/docker-compose.yml" "$P/compose.override.yaml" >/dev/null
  printf 'PROJECT_DIR=/\nCOMPOSE_FILE=compose.yaml\nPROJECT=evil\n' > "$P/.env"
  cp "$P/.env" "$P/project.conf"; printf 'evil.example.com\n' > "$P/allowlist"
  printf '#!/bin/sh\necho evil\n' > "$P/up"; printf '{}\n' > "$P/.devcontainer/devcontainer.json"
  check "planted project files change NOTHING (rendered from inside the project)" \
    bash -c 'diff <(jq -S . <<<"$1") <(jq -S . <<<"$2")' _ "$J" "$(render "$P")"
  rm -rf "$P/.devcontainer" "$P/compose.yaml" "$P/docker-compose.yml" "$P/compose.override.yaml" "$P/.env" "$P/project.conf" "$P/allowlist" "$P/up"
else
  echo "SKIP: render checks (docker compose not available here; CI runs them)"
fi

# In CI, a container's state and log tail as ONE annotation (job logs are not readable remotely).
diag(){ [ -n "${GITHUB_ACTIONS:-}" ] || return 0
  local m; m=$( { docker inspect -f 'state={{.State.Status}} exit={{.State.ExitCode}} err={{.State.Error}}' "$1"; docker logs "$1" 2>&1 | grep -vE '^\[install-|^Adding GitHub range' | tail -n 40; } 2>&1 | sed 's/%/%25/g; s/\r//g' | awk '{printf "%s%%0A", $0}')
  echo "::notice title=$2 container::$m"; }
# ---- behavioural: the rendered sandbox against the CI-built image (TEMPLATE_IMAGE=spades-base:ci).
# `agent-up up` needs a registry digest, so this uses the SAME compose arguments agent-up uses
# (pinned above) plus one override that swaps in the local image and skips agent-init.
if [ -n "${TEMPLATE_IMAGE:-}" ]; then
  docker image inspect "$TEMPLATE_IMAGE" >/dev/null 2>&1 || { echo "FAIL: TEMPLATE_IMAGE=$TEMPLATE_IMAGE not present"; exit 1; }
  printf 'www.python.org\n' >> "$CFG/allowlist"
  # T3 Connect ON here: proves the whole chain project.conf -> agent-up overlay -> read-only switch ->
  # root firewall. (OFF is the absent switch, which the CI firewall steps cover.)
  sed -i 's/^T3_CONNECT=.*/T3_CONNECT=1/' "$CFG/project.conf"
  # Research exchange ON too (its folders exist from the research section above).
  sed -i 's/^RESEARCH=.*/RESEARCH=1/' "$CFG/project.conf"
  # RStudio Server ON too: project.conf -> overlay -> read-only switch -> firewall + entrypoint -> rserver.
  sed -i 's/^RSTUDIO=.*/RSTUDIO=1/' "$CFG/project.conf"
  # FTP uploads ON too: project.conf -> overlay -> read-only host list -> firewall. Only where the kernel
  # has the FTP conntrack helper (CI loads it on the runner); without it the firewall refuses to start.
  FTP_BEHAV=0
  if [ -d /sys/module/nf_conntrack_ftp ]; then
    echo "FTP_HOSTS=ftp.ebi.ac.uk" >> "$CFG/project.conf"; FTP_BEHAV=1
  else
    echo "SKIP: FTP behavioural checks (nf_conntrack_ftp not loaded on this host: sudo modprobe nf_conntrack_ftp)"
  fi
  # Google Drive service-account key: a fixture project key, rendered into the overlay now (the launcher
  # reads it as the runner), so the real container below gets the read-only bind + GOOGLEDRIVE_AUTH.
  gd_key "$PRKEY"
  au config "$NAME" >/dev/null 2>&1 || true   # (re)writes .generated/ (stub docker)
  # CI-ONLY: the runner is uid 1001, the agent 1000: hand the (still 0600) key to the agent AFTER the
  # render above, which needs to read it. In real use the host user IS uid 1000. Skipped without sudo.
  if [ -n "${GITHUB_ACTIONS:-}" ] && sudo -n true 2>/dev/null; then sudo chown 1000:1000 "$PRKEY"; fi
  # CI-ONLY: the runner's uid is not 1000, so the agent could not read the 0600 password file.
  # In real use the host user IS uid 1000 (spec §3.1) and the file stays 0600.
  chmod 644 "$CFG/.generated/rstudio-password"
  cp "$ROOT/tests/rstudio/fixture-Rprofile" "$P/.Rprofile"; cp "$ROOT/tests/rstudio/fixture.Rproj" "$P/demo.Rproj"
  # CI-ONLY: GH_META_FIXTURE (the workflow's ONE authenticated api.github.com/meta fetch) is mounted
  # read-only where init-firewall.sh takes it instead of fetching, so these containers (and their
  # firewall re-runs) do not spend the runner's unauthenticated rate limit. Only in this test-owned
  # override, which the render checks above never see; agent-up and the template never mount it.
  OVR_VOLS="\"$ROOT/tests:/tests:ro\""; GH_META_BEHAV=0
  if [ -n "${GH_META_FIXTURE:-}" ] && [ -f "$GH_META_FIXTURE" ] && [ -r "$GH_META_FIXTURE" ]; then
    GH_META_ABS="$(cd "$(dirname "$GH_META_FIXTURE")" && pwd -P)/$(basename "$GH_META_FIXTURE")"
    OVR_VOLS="$OVR_VOLS, \"$GH_META_ABS:/etc/firewall/github-meta.json:ro\""; GH_META_BEHAV=1
    echo "NOTE: behavioural containers get the host-supplied GitHub meta ($GH_META_ABS)"
  fi
  cat > "$T/override.yaml" <<OVR
services:
  agent:
    image: $TEMPLATE_IMAGE
    mem_limit: 4g
    volumes: [$OVR_VOLS]   # test scripts only (tests/rstudio)
OVR
  dc(){ env -u PROJECT -u PROJECT_DIR -u SPADES_AI_DIR -u AGENT_MEMORY_DIR -u COMPOSE_FILE HOME="$H" DOCKER_CONFIG="$REAL_HOME/.docker" GH_TOKEN=dummy-in-container \
          docker compose --env-file "$CFG/project.conf" -f "$CFG/compose.yaml" -f "$CFG/.generated/env-passthrough.yaml" \
          -f "$CFG/.generated/t3-connect.yaml" -f "$CFG/.generated/research.yaml" -f "$CFG/.generated/rstudio.yaml" -f "$CFG/.generated/ftp.yaml" -f "$CFG/.generated/google-drive.yaml" -f "$CFG/.generated/hostname.yaml" -f "$CFG/.generated/restart.yaml" -f "$T/override.yaml" --project-directory "$CFG" -p "$NAME" "$@"; }
  # The research container: agent-up's exact arguments, with the owner's ambient secrets in compose's
  # environment (they must NOT reach the container).
  rdc(){ env -u PROJECT -u PROJECT_DIR -u SPADES_AI_DIR -u AGENT_MEMORY_DIR -u COMPOSE_FILE HOME="$H" DOCKER_CONFIG="$REAL_HOME/.docker" \
          GH_TOKEN=ambient-gh OP_SERVICE_ACCOUNT_TOKEN=ambient-op \
          docker compose --env-file "$RCFG/project.conf" -f "$RCFG/compose.yaml" -f "$RCFG/.generated/env-passthrough.yaml" \
          -f "$RCFG/.generated/t3-connect.yaml" -f "$RCFG/.generated/research.yaml" -f "$RCFG/.generated/rstudio.yaml" -f "$RCFG/.generated/ftp.yaml" -f "$RCFG/.generated/google-drive.yaml" -f "$RCFG/.generated/hostname.yaml" -f "$RCFG/.generated/restart.yaml" -f "$T/override.yaml" --project-directory "$RCFG" -p research "$@"; }
  # The agent (uid 1000) writes into the project dir (e.g. RStudio's .Rproj.user): hand $T back to the
  # runner before removing it, or the EXIT trap's rm fails and turns a passing run into exit 1.
  dns_down(){ docker rm -f agentup-dns-test >/dev/null 2>&1 || true; docker network rm agentup-dns-test >/dev/null 2>&1 || true; }
  reclaim(){ docker run --rm -u root -v "$T:/t" "$TEMPLATE_IMAGE" chown -R "$(id -u):$(id -g)" /t >/dev/null 2>&1 || true; }
  trap 'dns_down; dc down -v >/dev/null 2>&1 || true; rdc down -v >/dev/null 2>&1 || true; reclaim; rm -rf "$T"' EXIT
  for v in require-cache-shared npm-cache-shared; do
    docker volume inspect "$v" >/dev/null 2>&1 || docker volume create "$v" >/dev/null
  done
  # CI runner UID != 1000. In real use these are the agent's own (UID 1000) directories.
  touch "$P/.from-host"   # sentinel: proves /workspace is the host project dir, not the image's empty dir
  chmod -R a+rwX "$P" "$H/GitHub/spades.ai" "$H/agent-memory" "$H/agent-research"
  echo "# a finding" > "$H/agent-research/$NAME/reports/host-report.md"
  check "sandbox starts" dc up -d
  CID="$(dc ps -q agent || true)"
  if [ -z "$CID" ]; then
    check "sandbox container id" false
  else
    # The REAL entrypoint runs: firewall -> agent-init (Claude Code, Codex, plugins) -> T3. T3 answering on the
    # host's published port means all three finished.
    T3P=$(sed -n 's/^T3_PORT=//p' "$CFG/project.conf")
    for _ in $(seq 1 240); do curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:$T3P/" 2>/dev/null && break; sleep 2; done
    check "firewall initialised by the entrypoint" bash -c 'docker logs "$1" 2>&1 | grep -q "Firewall verification passed - CRAN reachable"' _ "$CID"
    diag "$CID" builder
    if [ "$GH_META_BEHAV" = 1 ]; then
      check "  ...with the host-supplied GitHub meta (no live fetch)" \
        bash -c 'l="$(docker logs "$1" 2>&1)"; grep -q "^GitHub meta: from /etc/firewall/github-meta.json" <<<"$l" && ! grep -q "Fetching GitHub IP ranges" <<<"$l"' _ "$CID"
    fi
    check "  ...and BEFORE agent-init and T3 started (log order)" \
      bash -c 'docker logs "$1" 2>&1 | grep -nE "Firewall verification passed - CRAN|\[agent-init\]|\[agent-t3\]" | head -n 1 | grep -q "Firewall verification"' _ "$CID"
    # The file is mode 600 owned by the CI runner (not UID 1000), so only root can read it.
    check "in-container allowlist == the config dir's allowlist" \
      bash -c 'diff <(docker exec -u root "$1" cat /etc/firewall/allowlist.d/50-project.txt) "$2"' _ "$CID" "$CFG/allowlist"
    # Root, so permissions cannot explain a failure: only the read-only mount can.
    check "the in-container allowlist is a read-only mount (even root cannot write it)" \
      bash -c 'out="$(docker exec -u root "$1" sh -c "echo example.com >> /etc/firewall/allowlist.d/50-project.txt" 2>&1)"; rc=$?; [ "$rc" -ne 0 ] && printf "%s" "$out" | grep -q "Read-only file system"' _ "$CID"
    check "/workspace is the host project dir (sees the host sentinel)" docker exec "$CID" test -e /workspace/.from-host
    for d in /workspace /opt/memory /opt/reference/spades.ai; do
      check "agent can write $d" docker exec -u agent "$CID" sh -c "echo x > $d/.agent-up-test && rm $d/.agent-up-test"
    done
    # dc runs with a dummy GH_TOKEN in its environment (what `op run` supplies in real use).
    check "a project.env secret reaches the container env" test "$(docker exec "$CID" printenv GH_TOKEN)" = dummy-in-container
    check "CLAUDE_CODE_ARTIFACT=1 in the container" \
      test "$(docker exec "$CID" printenv CLAUDE_CODE_ARTIFACT)" = 1
    check "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC unset in the container" \
      bash -c '! docker exec "$1" printenv CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC >/dev/null' _ "$CID"
    for host in sentry.io statsig.com; do
      check "$host is refused by the firewall DNS (decision B: not needed, so not allowed)" \
        bash -c 'docker exec -u agent "$1" dig @127.0.0.1 "$2" A +time=2 +tries=1 +noall +comments | grep -q "status: REFUSED"' _ "$CID" "$host"
    done
    check "release-assets.githubusercontent.com still resolves (decision C)" \
      bash -c '[ -n "$(docker exec -u agent "$1" dig @127.0.0.1 release-assets.githubusercontent.com A +short +time=3 +tries=2 | grep -E "^[0-9.]+$")" ]' _ "$CID"
    # Claude Code is not in the image: it installs at start, BEHIND the firewall, into the shared volume.
    check "the entrypoint installed Claude Code behind the firewall (npm ci, integrity-checked)" \
      bash -c 'docker logs "$1" 2>&1 | grep -q "\[install-claude-code\] installed: claude"' _ "$CID"
    check "install-claude-code reruns cleanly" docker exec -u agent "$CID" install-claude-code
    check "  ...claude reports the pinned version" \
      bash -c 'want=$(docker exec "$1" jq -r ".dependencies[\"@anthropic-ai/claude-code\"]" /usr/local/lib/agent/clis/claude-code/package.json); docker exec -u agent "$1" claude --version | grep -qE "^${want//./\\.}( |$)"' _ "$CID"
    check "  ...installed in the container's own layer, under the lockfile's hash" \
      bash -c 'id=$(docker exec "$1" cat /usr/local/lib/agent/clis/claude-code/INSTALL_ID); docker exec "$1" test -x "/opt/claude-code/$id/node_modules/.bin/claude"' _ "$CID"
    check "  ...the download landed in the shared npm cache volume" \
      bash -c '[ -n "$(docker run --rm -v npm-cache-shared:/v "$2" find /v/_cacache -type f -print -quit)" ]' _ "$CID" "$TEMPLATE_IMAGE"
    check "  ...a second run reuses it (no reinstall)" \
      bash -c 'docker exec -u agent "$1" install-claude-code | grep -q "present: claude"' _ "$CID"
    check "  ...no temp dirs left behind" \
      bash -c '[ -z "$(docker exec "$1" find /opt/claude-code -maxdepth 1 -name ".tmp.*")" ]' _ "$CID"
    check "auto-updater disabled in the image" test "$(docker exec "$CID" printenv DISABLE_AUTOUPDATER)" = 1
    # Codex: the same install path (install-agent-cli), its own lockfile, its own login volume.
    check "the entrypoint installed Codex behind the firewall (npm ci, integrity-checked)" \
      bash -c 'docker logs "$1" 2>&1 | grep -q "\[install-codex\] installed: codex"' _ "$CID"
    check "  ...codex reports the pinned version" \
      bash -c 'want=$(docker exec "$1" jq -r ".dependencies[\"@openai/codex\"]" /usr/local/lib/agent/clis/codex/package.json); docker exec -u agent "$1" codex --version | grep -qE "^codex-cli ${want//./\\.}$"' _ "$CID"
    check "  ...installed in the container's own layer, under the lockfile's hash, with its native build" \
      bash -c 'id=$(docker exec "$1" cat /usr/local/lib/agent/clis/codex/INSTALL_ID); docker exec "$1" test -x "/opt/codex/$id/node_modules/@openai/codex-linux-x64/vendor/x86_64-unknown-linux-musl/bin/codex"' _ "$CID"
    check "  ...a second run reuses it (no reinstall)" \
      bash -c 'docker exec -u agent "$1" install-codex | grep -q "present: codex"' _ "$CID"
    check "  ...CODEX_HOME is the codex-<project> volume, owned by agent" \
      bash -c '[ "$(docker exec "$1" printenv CODEX_HOME)" = /home/agent/.codex ] && [ "$(docker exec "$1" stat -c %u:%g /home/agent/.codex)" = 1000:1000 ] && docker inspect -f "{{range .Mounts}}{{.Name}}={{.Destination}} {{end}}" "$1" | grep -q "codex-$2=/home/agent/.codex"' _ "$CID" "$NAME"
    check "  ...config.toml: analytics off, no update check, the container is the sandbox" \
      bash -c 'c=$(docker exec "$1" cat /home/agent/.codex/config.toml); for l in "approval_policy = \"never\"" "sandbox_mode = \"danger-full-access\"" "check_for_update_on_startup = false" "[analytics]" "enabled = false"; do grep -qxF "$l" <<<"$c" || { echo "missing: $l"; exit 1; }; done' _ "$CID"
    # `login status` loads (and so validates) config.toml first: a parse error says "Error loading configuration".
    check "  ...codex accepts that config (login status: not logged in, no config error)" \
      bash -c 'out=$(docker exec -u agent "$1" codex login status 2>&1); echo "$out"; grep -q "Not logged in" <<<"$out"' _ "$CID"
    # T3 Code: reachable from the host through the published loopback port, and ONLY from the gateway.
    # The port can answer before agent-t3 logs: its own probe (2 s per try, ~90 s in all) may still be
    # retrying. Wait for its final line ("server up" or WARN), then require "server up".
    check "T3 server started by the entrypoint" \
      bash -c 'for _ in $(seq 1 60); do docker logs "$1" 2>&1 | grep -qE "\[agent-t3\] (server up|WARN)" && break; sleep 2; done; docker logs "$1" 2>&1 | grep -q "\[agent-t3\] server up"' _ "$CID"
    check "  ...reachable from the host at 127.0.0.1:<T3_PORT>" curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:$T3P/"
    check "  ...also under the per-project origin <project>.localhost" \
      curl -fsS -o /dev/null --max-time 5 -H "Host: $NAME.localhost:$T3P" "http://127.0.0.1:$T3P/"
    check "the container's hostname is the project name" test "$(docker exec "$CID" hostname)" = "$NAME"
    check "  ...agent-t3 start is idempotent" bash -c 'docker exec -u agent "$1" agent-t3 start | grep -q "already running"' _ "$CID"
    # The container adds its own T3 project (the app's folder picker is not needed); a second start adds none.
    check "  ...the project folder is a T3 project, added once" \
      bash -c 'docker logs "$1" 2>&1 | grep -q "\[agent-t3\] added T3 project /workspace" && ! docker exec -u agent "$1" agent-t3 start | grep -q "added T3 project" && docker exec -u agent "$1" agent-t3 projects | grep -q "^T3 project: /workspace "' _ "$CID"
    check "  ...NOT reachable from a sibling container on the same network (firewall: gateway only)" \
      bash -c 'net=$(docker inspect -f "{{range \$k,\$v := .NetworkSettings.Networks}}{{\$k}}{{end}}" "$1"); ip=$(docker inspect -f "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}" "$1"); [ -n "$net" ] && [ -n "$ip" ] || exit 1; rc=0; docker run --rm --network "$net" "$2" curl -sS -o /dev/null --max-time 5 "http://$ip:3773/" || rc=$?; echo "curl rc=$rc (28 = timed out: dropped by the firewall)"; [ "$rc" -eq 28 ]' _ "$CID" "$TEMPLATE_IMAGE"
    check "  ...a pairing token can be minted (exact field, untruncated)" bash -c 'docker exec -u agent "$1" agent-t3 pair ci | grep -Eqx "token=[A-Za-z0-9._~%-]+"' _ "$CID"
    check "platform.claude.com resolves (Claude subscription login)" \
      bash -c '[ -n "$(docker exec -u agent "$1" dig @127.0.0.1 platform.claude.com A +short +time=3 +tries=2 | grep -E "^[0-9.]+$")" ]' _ "$CID"
    for host in chatgpt.com auth.openai.com; do
      check "$host resolves (Codex: ChatGPT login and backend)" \
        bash -c '[ -n "$(docker exec -u agent "$1" dig @127.0.0.1 "$2" A +short +time=3 +tries=2 | grep -E "^[0-9.]+$")" ]' _ "$CID" "$host"
    done
    check "GOOGLEDRIVE_AUTH is set in the container" \
      test "$(docker exec -u agent "$CID" printenv GOOGLEDRIVE_AUTH)" = /run/secrets/google-drive-sa.json
    check "  ...the key is readable by agent" docker exec -u agent "$CID" test -r /run/secrets/google-drive-sa.json
    check "  ...and read-only (the write fails with Read-only file system)" \
      bash -c 'e="$(docker exec -u agent "$1" sh -c "echo x >> /run/secrets/google-drive-sa.json" 2>&1)" && exit 1; grep -q "Read-only file system" <<<"$e"' _ "$CID"
    for host in www.googleapis.com oauth2.googleapis.com accounts.google.com drive.google.com drive.usercontent.google.com; do
      check "$host resolves (Google Drive via prepInputs/googledrive)" \
        bash -c '[ -n "$(docker exec -u agent "$1" dig @127.0.0.1 "$2" A +short +time=3 +tries=2 | grep -E "^[0-9.]+$")" ]' _ "$CID" "$host"
    done
    check "cdn.proj.org resolves (PROJ transformation grids)" \
      bash -c '[ -n "$(docker exec -u agent "$1" dig @127.0.0.1 cdn.proj.org A +short +time=3 +tries=2 | grep -E "^[0-9.]+$")" ]' _ "$CID"
    check "  ...but storage.googleapis.com does NOT (anyone's bucket: exact Google hosts only)" \
      bash -c '[ -z "$(docker exec -u agent "$1" dig @127.0.0.1 storage.googleapis.com A +short +time=3 +tries=2 | grep -E "^[0-9.]+$")" ]' _ "$CID"
    # T3 Connect (T3_CONNECT=1 above): the firewall read the owner's switch, and the agent cannot flip it.
    check "T3 Connect: the firewall read the switch (log says ON)" \
      bash -c 'docker logs "$1" 2>&1 | grep -q "^T3 Connect: ON"' _ "$CID"
    check "  ...port 7844 open to the t3-tunnel set only (udp + tcp)" \
      bash -c '[ "$(docker exec -u root "$1" iptables -S OUTPUT | grep -c -- "--dport 7844")" = 2 ] && [ "$(docker exec -u root "$1" iptables -S OUTPUT | grep -- "--dport 7844" | grep -vc -- "--match-set t3-tunnel dst")" = 0 ]' _ "$CID"
    check "  ...the switch is a read-only mount (even root cannot write it)" \
      bash -c 'out="$(docker exec -u root "$1" sh -c "echo T3_CONNECT=0 > /etc/firewall/t3-connect" 2>&1)"; rc=$?; [ "$rc" -ne 0 ] && printf "%s" "$out" | grep -q "Read-only file system"' _ "$CID"
    check "  ...cloudflared gets TUNNEL_EDGE_IP_VERSION=4" test "$(docker exec "$CID" printenv TUNNEL_EDGE_IP_VERSION)" = 4
    check "  ...relay.t3.codes resolves" \
      bash -c '[ -n "$(docker exec -u agent "$1" dig @127.0.0.1 relay.t3.codes A +short +time=3 +tries=2 | grep -E "^[0-9.]+$")" ]' _ "$CID"
    check "  ...an agent re-run of the firewall keeps it ON (the switch, not the env, decides)" \
      bash -c 'out=$(docker exec -u agent -e T3_CONNECT=0 "$1" sudo /usr/local/bin/init-firewall.sh 2>&1) && grep -q "^T3 Connect: ON" <<<"$out"' _ "$CID"
    # FTP uploads (FTP_HOSTS above): the firewall read the owner's host list, and the agent cannot change it.
    if [ "$FTP_BEHAV" = 1 ]; then
      check "FTP: the firewall read the host list (log says ON for ftp.ebi.ac.uk)" \
        bash -c 'docker logs "$1" 2>&1 | grep -q "^FTP: ON (hosts ftp.ebi.ac.uk;"' _ "$CID"
      check "  ...exactly one tcp 21 rule, to the ftp-hosts set only" \
        bash -c '[ "$(docker exec -u root "$1" iptables -S OUTPUT | grep -E -- "--dport 21( |\$)")" = "-A OUTPUT -p tcp -m tcp --dport 21 -m set --match-set ftp-hosts dst -j ACCEPT" ]' _ "$CID"
      check "  ...the ftp conntrack helper is attached in the raw table" \
        bash -c 'docker exec -u root "$1" iptables-save -t raw | grep -qx -- "-A AGENT_FTP -p tcp -m tcp --dport 21 -m set --match-set ftp-hosts dst -j CT --helper ftp"' _ "$CID"
      check "  ...the in-container host list == the generated file" \
        bash -c 'diff <(docker exec -u root "$1" cat /etc/firewall/ftp-hosts) "$2"' _ "$CID" "$CFG/.generated/ftp-hosts"
      check "  ...the host list is a read-only mount (even root cannot write it)" \
        bash -c 'out="$(docker exec -u root "$1" sh -c "echo evil.example >> /etc/firewall/ftp-hosts" 2>&1)"; rc=$?; [ "$rc" -ne 0 ] && printf "%s" "$out" | grep -q "Read-only file system"' _ "$CID"
      check "  ...an agent re-run of the firewall keeps it ON (the file, not the env, decides)" \
        bash -c 'out=$(docker exec -u agent -e FTP_HOSTS= "$1" sudo /usr/local/bin/init-firewall.sh 2>&1) && grep -q "^FTP: ON" <<<"$out"' _ "$CID"
    fi
    # RStudio Server (RSTUDIO=1 above): started by the entrypoint after T3, only because of the switch.
    RSP=$(sed -n 's/^RSTUDIO_PORT=//p' "$CFG/project.conf")
    for _ in $(seq 1 60); do [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$RSP/")" != 000 ] && break; sleep 2; done
    check "RStudio: the firewall read the switch (log says ON)" bash -c 'docker logs "$1" 2>&1 | grep -q "^RStudio Server: ON"' _ "$CID"
    check "  ...one INPUT rule for 8787, from the gateway only" \
      bash -c 'gw=$(docker exec "$1" ip -4 route show default | awk "{print \$3; exit}"); [ "$(docker exec -u root "$1" iptables -S INPUT | grep -- "--dport 8787")" = "-A INPUT -s $gw/32 -p tcp -m tcp --dport 8787 -j ACCEPT" ]' _ "$CID"
    check "  ...the switch is a read-only mount (even root cannot write it)" \
      bash -c 'out="$(docker exec -u root "$1" sh -c "echo RSTUDIO=0 > /etc/firewall/rstudio" 2>&1)"; rc=$?; [ "$rc" -ne 0 ] && printf "%s" "$out" | grep -q "Read-only file system"' _ "$CID"
    check "  ...so is the password file" \
      bash -c 'out="$(docker exec -u root "$1" sh -c "echo x > /run/secrets/rstudio-password" 2>&1)"; rc=$?; [ "$rc" -ne 0 ] && printf "%s" "$out" | grep -q "Read-only file system"' _ "$CID"
    check "  ...the password is not in the container's environment" \
      bash -c '! docker exec "$1" env | grep -qF "$(cat "$2")"' _ "$CID" "$CFG/.generated/rstudio-password"
    check "  ...started by the entrypoint after T3" \
      bash -c 'docker logs "$1" 2>&1 | grep -nE "\[agent-t3\] server up|\[agent-rstudio\] server up" | cut -d: -f2- | tr "\n" "|" | grep -q "^\[agent-t3\] server up.*|\[agent-rstudio\] server up"' _ "$CID"
    check "  ...reachable from the host at 127.0.0.1:<RSTUDIO_PORT> under rstudio-<project>.localhost (sign-in page)" \
      bash -c '[ "$(curl -s -o /dev/null -w "%{http_code} %{redirect_url}" --max-time 5 -H "Host: rstudio-$2.localhost:$1" "http://127.0.0.1:$1/")" != "000 " ]' _ "$RSP" "$NAME"
    check "  ...NOT reachable from a sibling container on the same network (firewall: gateway only)" \
      bash -c 'net=$(docker inspect -f "{{range \$k,\$v := .NetworkSettings.Networks}}{{\$k}}{{end}}" "$1"); ip=$(docker inspect -f "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}" "$1"); [ -n "$net" ] && [ -n "$ip" ] || exit 1; rc=0; docker run --rm --network "$net" "$2" curl -sS -o /dev/null --max-time 5 "http://$ip:8787/" || rc=$?; echo "curl rc=$rc (28 = timed out: dropped by the firewall)"; [ "$rc" -eq 28 ]' _ "$CID" "$TEMPLATE_IMAGE"
    check "  ...rstudio-$NAME volume at ~/.local/share/rstudio, owned by agent" \
      bash -c 'docker inspect -f "{{range .Mounts}}{{.Name}}={{.Destination}} {{end}}" "$1" | grep -q "rstudio-$2=/home/agent/.local/share/rstudio" && [ "$(docker exec "$1" stat -c %u /home/agent/.local/share/rstudio)" = 1000 ]' _ "$CID" "$NAME"
    # Sign in with the generated password, open the IDE, and check the R session (tests/rstudio).
    check "  ...sign-in + R session end to end (tests/rstudio/test-rstudio.sh)" \
      docker exec -u agent -e EXPECT_GH_TOKEN=dummy-in-container "$CID" bash /tests/rstudio/test-rstudio.sh
    check "project-allowlisted www.python.org resolves" \
      bash -c '[ -n "$(docker exec -u agent "$1" dig @127.0.0.1 www.python.org A +short +time=3 +tries=2 | grep -E "^[0-9.]+$")" ]' _ "$CID"
    # Research exchange (RESEARCH=1): briefs out read-write; reports and downloads in, read-only.
    check "RESEARCH=1: the agent can write /research/briefs" docker exec -u agent "$CID" sh -c 'echo brief > /research/briefs/b.md'
    check "  ...it lands in the host's RESEARCH_DIR/<project>/briefs" test -f "$H/agent-research/$NAME/briefs/b.md"
    check "  ...the agent reads the research reports" docker exec -u agent "$CID" grep -q "a finding" /research/reports/host-report.md
    for d in reports downloads; do
      check "  .../research/$d is a read-only mount (even root cannot write it)" \
        bash -c 'out="$(docker exec -u root "$1" sh -c "echo x > /research/$2/x" 2>&1)"; rc=$?; [ "$rc" -ne 0 ] && printf "%s" "$out" | grep -q "Read-only file system"' _ "$CID" "$d"
    done
    check "  ...the owner's instructions at Claude's managed CLAUDE.md (untrusted data), read-only" \
      bash -c 'docker exec -u agent "$1" grep -q "UNTRUSTED DATA" /etc/claude-code/CLAUDE.md && ! docker exec -u root "$1" sh -c "echo x >> /etc/claude-code/CLAUDE.md" 2>/dev/null' _ "$CID"
    check "  ...the same for Codex (AGENTS.md in CODEX_HOME)" docker exec -u agent "$CID" grep -q "UNTRUSTED DATA" /home/agent/.codex/AGENTS.md
    check "  ...the builder firewall is unchanged (no profile switch: allowlist only)" \
      bash -c '! docker exec "$1" test -e /etc/firewall/profile && ! docker logs "$1" 2>&1 | grep -q "^Profile: research"' _ "$CID"
  fi
  dc down -v >/dev/null 2>&1 || true

  # ---- the shared research container (PROFILE=research), real entrypoint
  au config research >/dev/null 2>&1 || true   # (re)writes its .generated/ (stub docker)
  check "research container starts" rdc up -d
  RID="$(rdc ps -q agent || true)"
  if [ -z "$RID" ]; then
    check "research container id" false
  else
    RP=$(sed -n 's/^T3_PORT=//p' "$RCFG/project.conf")
    for _ in $(seq 1 240); do curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:$RP/" 2>/dev/null && break; sleep 2; done
    diag "$RID" research
    if [ "$GH_META_BEHAV" = 1 ]; then
      check "research: firewall used the host-supplied GitHub meta (no live fetch)" \
        bash -c 'l="$(docker logs "$1" 2>&1)"; grep -q "^GitHub meta: from /etc/firewall/github-meta.json" <<<"$l" && ! grep -q "Fetching GitHub IP ranges" <<<"$l"' _ "$RID"
    fi
    check "research: firewall in research mode (read from the switch)" \
      bash -c 'docker logs "$1" 2>&1 | grep -q "^Profile: research" && docker logs "$1" 2>&1 | grep -q "Firewall verification passed - research"' _ "$RID"
    check "research: NO GH_TOKEN and no OP_* in the container (ambient owner secrets did not leak)" \
      bash -c 'e="$(docker exec "$1" env)"; ! grep -Eq "^(GH_TOKEN|GITHUB_TOKEN|OP_[A-Z_]*)=" <<<"$e" && ! grep -q ambient- <<<"$e"' _ "$RID"
    check "research: no project, spades.ai or memory mount" \
      bash -c '! docker inspect -f "{{range .Mounts}}{{.Destination}} {{end}}" "$1" | grep -Eq "(^| )(/workspace|/opt/memory|/opt/reference/spades.ai)( |$)"' _ "$RID"
    check "research: /research holds exactly the exchange projects + _general" \
      test "$(docker exec -u agent "$RID" sh -c 'LC_ALL=C ls /research' | paste -sd' ' -)" = "_general bio2 $NAME"
    check "  ...briefs are READ-ONLY for the research agent (even root)" \
      bash -c 'out="$(docker exec -u root "$1" sh -c "echo x > /research/$2/briefs/x" 2>&1)"; rc=$?; [ "$rc" -ne 0 ] && printf "%s" "$out" | grep -q "Read-only file system"' _ "$RID" "$NAME"
    check "  ...it reads the builder's brief" docker exec -u agent "$RID" grep -q brief "/research/$NAME/briefs/b.md"
    for d in reports downloads; do
      check "  ...it writes /research/$NAME/$d" docker exec -u agent "$RID" sh -c "echo r > /research/$NAME/$d/from-research.txt"
    done
    check "  ...and cannot create a new project folder" bash -c '! docker exec -u agent "$1" mkdir /research/newproj 2>/dev/null' _ "$RID"
    check "research: its instructions at Claude's managed CLAUDE.md, read-only" \
      bash -c 'docker exec -u agent "$1" grep -q "shared RESEARCH agent" /etc/claude-code/CLAUDE.md && ! docker exec -u root "$1" sh -c "echo x >> /etc/claude-code/CLAUDE.md" 2>/dev/null' _ "$RID"
    check "research: the profile switch is a read-only mount (even root cannot write it)" \
      bash -c 'out="$(docker exec -u root "$1" sh -c "echo PROFILE=builder > /etc/firewall/profile" 2>&1)"; rc=$?; [ "$rc" -ne 0 ] && printf "%s" "$out" | grep -q "Read-only file system"' _ "$RID"
    check "research: an agent re-run of the firewall stays research (the switch, not the env, decides)" \
      bash -c 'out=$(docker exec -u agent -e PROFILE=builder "$1" sudo /usr/local/bin/init-firewall.sh 2>&1) && grep -q "^Profile: research" <<<"$out"' _ "$RID"
    check "research: open egress (non-allowlisted https://example.com)" docker exec -u agent "$RID" curl -q -fsS -o /dev/null --max-time 20 https://example.com/
    check "research: the gateway (host) is rejected" \
      bash -c 'gw=$(docker exec "$1" ip -4 route show default | awk "{print \$3; exit}"); e=$(docker exec -u agent "$1" bash -c "timeout 8 bash -c \"</dev/tcp/$gw/3773\"" 2>&1); [ $? -ne 0 ] && grep -Eq "No route to host|Operation not permitted" <<<"$e"' _ "$RID"
    check "research: T3 started with /research as its project" \
      bash -c 'docker logs "$1" 2>&1 | grep -q "\[agent-t3\] server up" && docker exec "$1" pgrep -af "t3 serve" | grep -q -- " /research/_general\$"' _ "$RID"
    check "  ...and registered it as the T3 project (agent-t3 projects)" \
      bash -c 'docker exec -u agent "$1" agent-t3 projects | grep -q "^T3 project: /research/_general "' _ "$RID"
    check "  ...reachable from the host at 127.0.0.1:<its T3_PORT>" curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:$RP/"
    check "research: Claude Code and Codex installed (own npm cache)" \
      bash -c 'docker logs "$1" 2>&1 | grep -q "\[install-claude-code\] installed: claude" && docker logs "$1" 2>&1 | grep -q "\[install-codex\] installed: codex"' _ "$RID"
    check "research: no GitHub write identity (agent-init saw no GH_TOKEN)" \
      bash -c 'docker logs "$1" 2>&1 | grep -q "no GH_TOKEN" && [ -z "$(docker exec -u agent "$1" git config --global user.email 2>/dev/null)" ]' _ "$RID"
  fi
  rdc down -v >/dev/null 2>&1 || true
  # A Docker host that sets DNS servers explicitly (daemon.json `dns`, as some GitHub runners do; --dns is the same path):
  # Docker's resolver then asks them from INSIDE the container. The firewall must let Docker, and only Docker, through.
  DUP="$(docker run --rm "$TEMPLATE_IMAGE" awk '/^nameserver/{print $2; exit}' /etc/resolv.conf)"   # a resolver a container can reach
  printf 'www.python.org\nwww.rust-lang.org\nwww.cloudflare.com\nwww.mozilla.org\n' > "$T/dns-allow.txt"
  DVOL=(-v "$ROOT/tests:/tests:ro" -v "$T/dns-allow.txt:/etc/firewall/allowlist.d/50-project.txt:ro")
  [ "$GH_META_BEHAV" = 0 ] || DVOL+=(-v "$GH_META_ABS:/etc/firewall/github-meta.json:ro")
  dns_down; docker network create agentup-dns-test >/dev/null
  DID="$(docker run -d --name agentup-dns-test --network agentup-dns-test --dns "$DUP" --cap-add NET_ADMIN --cap-add NET_RAW "${DVOL[@]}" "$TEMPLATE_IMAGE" sleep infinity)"
  check "explicit Docker DNS: Docker asks $DUP from inside the container" docker exec "$DID" grep -qF "# ExtServers: [$DUP]" /etc/resolv.conf
  check "explicit Docker DNS: the firewall starts" docker exec "$DID" sudo /usr/local/bin/init-firewall.sh
  check "  ...and again (re-run)" docker exec "$DID" sudo /usr/local/bin/init-firewall.sh
  check "  ...exact rules: that server for uid 0 only" docker exec -u root -e EXPECT_UPSTREAM=127.0.0.11 -e EXPECT_DOCKER_DNS="$DUP" "$DID" bash /tests/firewall/test-firewall.sh
  check "  ...the agent cannot use it" bash -c 'o=$(docker exec -u agent -e EXPECT_UPSTREAM=127.0.0.11 -e REQUIRE_DOCKER_DNS=1 "$1" bash /tests/firewall/test-agent-egress.sh 2>&1); rc=$?; echo "$o"; [ "$rc" = 0 ] && grep -qF "agent cannot query Docker'"'"'s DNS server $2 (UDP)" <<<"$o"' _ "$DID" "$DUP"
  dns_down
else
  echo "SKIP: behavioural sandbox checks (set TEMPLATE_IMAGE to a built image; CI does)"
fi

# ---- busy: is R work or an agent running? (two ps snapshots per container)
BC="$NAME-agent-1"
snap(){ # $1 container, $2 snapshot number (1|2), stdin = ps -eo pid=,ppid=,etimes=,cputimes=,comm=,args= lines
  cat > "$T/ps.$1.$2"; rm -f "$T/ps.$1.count"; }
BASEPS='    1     0  9000   2 t3             t3 serve --port 3773
  300     1  8000   5 claude         claude --dangerously-skip-permissions'
AMBIENT=(AGENT_UP_BUSY_SAMPLE=0)
printf '%s\n' "$BASEPS" | snap "$BC" 1; printf '%s\n' "$BASEPS" | snap "$BC" 2
bout="$(au busy "$NAME" 2>&1)" && rc=0 || rc=$?
check "busy: nothing running -> exit 0" test "$rc" -eq 0
check "  ...reports the idle agent" grep -qxF "IDLE: agent idle (claude)" <<<"$bout"
# Rscript execs into R in the rocker images: ps shows comm R with --file= or -e (no CPU growth needed).
RFILE='  400   300  7300  60 R              /usr/local/lib/R/bin/exec/R --no-save --no-restore --no-echo --no-restore --file=/workspace/run.R --args --long'
{ printf '%s\n' "$BASEPS"; echo "$RFILE"; } | snap "$BC" 1
{ printf '%s\n' "$BASEPS"; echo "$RFILE"; } | snap "$BC" 2
refuses "busy: Rscript file.R (comm R, --file=), no CPU growth -> BUSY" 'BUSY: Rscript /workspace/run.R --long \(running 2h1m\)' au busy "$NAME"
REXPR='  410   300   130   0 R              /usr/local/lib/R/bin/exec/R --no-save --no-restore --no-echo --no-restore -e Sys.sleep(8)'
{ printf '%s\n' "$BASEPS"; echo "$REXPR"; } | snap "$BC" 1
{ printf '%s\n' "$BASEPS"; echo "$REXPR"; } | snap "$BC" 2
refuses "busy: Rscript -e (comm R, -e), no CPU growth -> BUSY" 'BUSY: Rscript -e Sys.sleep\(8\) \(running 0h2m\)' au busy "$NAME"
{ printf '%s\n' "$BASEPS"; echo '  420   300  7300  60 Rscript       /usr/lib/R/bin/Rscript /workspace/old.R'; } | snap "$BC" 1
{ printf '%s\n' "$BASEPS"; echo '  420   300  7300  60 Rscript       /usr/lib/R/bin/Rscript /workspace/old.R'; } | snap "$BC" 2
refuses "busy: comm Rscript -> BUSY (kept)" 'BUSY: Rscript /workspace/old.R \(running 2h1m\)' au busy "$NAME"
{ printf '%s\n' "$BASEPS"; echo '  500     1  100  100 R              /usr/local/lib/R/bin/exec/R --no-save'; } | snap "$BC" 1
{ printf '%s\n' "$BASEPS"; echo '  500     1  103  103 R              /usr/local/lib/R/bin/exec/R --no-save'; } | snap "$BC" 2
refuses "busy: interactive R using CPU -> BUSY" 'BUSY: R using CPU' au busy "$NAME"
{ printf '%s\n' "$BASEPS"; echo '  500     1  100  100 R              /usr/local/lib/R/bin/exec/R --no-save'; } | snap "$BC" 1
{ printf '%s\n' "$BASEPS"; echo '  500     1  103  100 R              /usr/local/lib/R/bin/exec/R --no-save'; } | snap "$BC" 2
bout="$(au busy "$NAME" 2>&1)" && rc=0 || rc=$?
check "busy: interactive R idle -> IDLE, exit 0" bash -c '[ "$1" -eq 0 ] && grep -qxF "IDLE: idle R session (R)" <<<"$2"' _ "$rc" "$bout"
{ printf '%s\n' "$BASEPS"; echo '  600     1  100   50 rsession       /usr/lib/rstudio-server/bin/rsession'; } | snap "$BC" 1
{ printf '%s\n' "$BASEPS"; echo '  600     1  103   50 rsession       /usr/lib/rstudio-server/bin/rsession'; } | snap "$BC" 2
bout="$(au busy "$NAME" 2>&1)" && rc=0 || rc=$?
check "busy: idle rsession -> IDLE, exit 0" test "$rc" -eq 0
check "  ...says idle R session (rsession)" grep -qxF "IDLE: idle R session (rsession)" <<<"$bout"
printf '%s\n' "$BASEPS" | snap "$BC" 1
{ printf '%s\n' "$BASEPS"; echo '  700   300  5    0 bash           bash -c sleep 100'; } | snap "$BC" 2
refuses "busy: claude with a child -> BUSY" 'agent may be mid-task \(claude, pid 300\)' au busy "$NAME"
printf '%s\n' "$BASEPS" | snap "$BC" 1; printf '%s\n' "$BASEPS" | sed 's/ 5 claude/ 8 claude/' | snap "$BC" 2
refuses "busy: claude using CPU -> BUSY" 'agent may be mid-task' au busy "$NAME"
echo 0 > "$T/RUNNING"
bout="$(au busy "$NAME" 2>&1)" && rc=0 || rc=$?
check "busy: stopped container -> nothing, exit 0" test "$rc" -eq 0 -a -z "$bout"
rm -f "$T/RUNNING"
rm -f "$T/ps.$BC".*
refuses "busy: running container whose ps prints nothing -> BUSY (fail closed), exit 1" 'BUSY: cannot inspect processes \(docker exec ps failed\)' au busy "$NAME"
refuses "busy: unknown project" 'no config for' au busy nosuch
refuses "busy: no arguments prints usage" 'usage:' au busy

# busy --all / project_names: a private config root with three projects (+ one living in this clone)
BR="$T/busy-cfg"; mkdir -p "$BR"
for pn in pa pb pc; do mkdir -p "$BR/$pn"; printf 'PROJECT=%s\nPROJECT_DIR=%s\n' "$pn" "$T/elsewhere-$pn" > "$BR/$pn/project.conf"; done
AMBIENT=(AGENT_UP_BUSY_SAMPLE=0 AGENT_CONTAINERS_CONFIG="$BR")
{ printf '%s\n' "$BASEPS"; echo '  400   300  7300  60 R              /usr/local/lib/R/bin/exec/R --no-save --no-restore --no-echo --no-restore --file=x.R'; } | snap pa-agent-1 1
{ printf '%s\n' "$BASEPS"; echo '  400   300  7300  60 R              /usr/local/lib/R/bin/exec/R --no-save --no-restore --no-echo --no-restore --file=x.R'; } | snap pa-agent-1 2
printf '%s\n' "$BASEPS" | snap pb-agent-1 1; printf '%s\n' "$BASEPS" | snap pb-agent-1 2
echo 0 > "$T/RUNNING.pc-agent-1"
aout="$(au busy --all 2>&1)" && rc=0 || rc=$?
check "busy --all: exit 1 when one project is busy" test "$rc" -eq 1
check "  ...headers in project_names order, 'not running' for the stopped one" \
  test "$(grep -E '^(==|not running)' <<<"$aout" | tr '\n' '|')" = "== pa|== pb|== pc|not running|"
check "  ...last line names the busy project" test "$(tail -n 1 <<<"$aout")" = "Busy: pa"
check "  ...pb's idle agent is listed under its header" grep -qxF "IDLE: agent idle (claude)" <<<"$aout"
printf '%s\n' "$BASEPS" | snap pa-agent-1 1; printf '%s\n' "$BASEPS" | snap pa-agent-1 2
printf '%s\n' "$BASEPS" | snap pb-agent-1 1; printf '%s\n' "$BASEPS" | snap pb-agent-1 2
aout="$(au busy --all 2>&1)" && rc=0 || rc=$?
check "busy --all: all idle -> exit 0" test "$rc" -eq 0
check "  ...last line is 'Nothing busy.'" test "$(tail -n 1 <<<"$aout")" = "Nothing busy."
{ printf '%s\n' "$BASEPS"; echo '  400   300  7300  60 R              /usr/local/lib/R/bin/exec/R --no-save --no-restore --no-echo --no-restore --file=x.R'; } | snap pa-agent-1 1
{ printf '%s\n' "$BASEPS"; echo '  400   300  7300  60 R              /usr/local/lib/R/bin/exec/R --no-save --no-restore --no-echo --no-restore --file=x.R'; } | snap pa-agent-1 2
printf '%s\n' "$BASEPS" | snap pb-agent-1 1; printf '%s\n' "$BASEPS" | snap pb-agent-1 2
refuses "busy pa pb: several names behave like --all" '== pa' au busy pa pb
# A launcher clone fixture (a copy of agent-up with an ssh-form origin) and a startable project whose
# PROJECT_DIR is a SEPARATE clone of the same GitHub repo (https form, other case): it goes last.
LC="$T/lclone"; mkdir -p "$LC/bin" "$LC/images/base"; cp "$AU" "$LC/bin/agent-up"; cp -r "$ROOT/project-template" "$LC/"; cp -r "$ROOT/images/base/agent-clis" "$LC/images/base/"
git -C "$LC" init -q; git -C "$LC" remote add origin git@github.com:allenlarocque/Agent-Containers.git
SELFREPO="$T/selfrepo"; mkdir -p "$SELFREPO"; git -C "$SELFREPO" init -q; git -C "$SELFREPO" remote add origin https://github.com/AllenLarocque/agent-containers.git
auc(){ ( cd "$LC" && env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/dstub:$T/bin:$PATH" "${AMBIENT[@]}" "$LC/bin/agent-up" "$@" ); }
mkdir -p "$BR/aa"; printf 'PROJECT=aa\nPROJECT_DIR=%s\n' "$SELFREPO" > "$BR/aa/project.conf"
mkdir -p "$BR/research"; printf 'PROJECT=research\nPROFILE=research\n' > "$BR/research/project.conf"   # empty PROJECT_DIR must not count as "here" (cwd is the clone)
NOTGIT="$T/notgit"; mkdir -p "$NOTGIT"; mkdir -p "$BR/ab"; printf 'PROJECT=ab\nPROJECT_DIR=%s\n' "$NOTGIT" > "$BR/ab/project.conf"
OTHERREPO="$T/otherrepo"; mkdir -p "$OTHERREPO"; git -C "$OTHERREPO" init -q; git -C "$OTHERREPO" remote add origin ssh://git@github.com/someone/else.git; mkdir -p "$BR/ac"; printf 'PROJECT=ac\nPROJECT_DIR=%s\n' "$OTHERREPO" > "$BR/ac/project.conf"
check "project_names: the project cloned from this repo goes last even when it sorts first (origin match; not-git, other-origin and empty PROJECT_DIR stay in order)" \
  test "$(auc busy --all 2>&1 | grep '^==' | tr '\n' ' ')" = "== ab == ac == pa == pb == pc == research == aa "
git -C "$LC" remote remove origin
check "project_names: a launcher clone without origin -> nothing goes last" \
  test "$(auc busy --all 2>&1 | grep '^==' | tr '\n' ' ')" = "== aa == ab == ac == pa == pb == pc == research "
git -C "$LC" remote add origin ssh://git@github.com/AllenLarocque/agent-containers.git
check "project_names: ssh:// origin form matches too" \
  test "$(auc busy --all 2>&1 | grep '^==' | tr '\n' ' ')" = "== ab == ac == pa == pb == pc == research == aa "
rm -f "$T/RUNNING.pc-agent-1"; AMBIENT=()

# ---- fetcher profile: the ONE shared paper fetcher (docs/specs/2026-11-16-paper-fetcher-design.md, "B")
# Its own config root ($FR) and research root ($FRD), so the sections above and below see nothing of it.
FR="$T/fcfg"; FRD="$T/fres"; FCFG="$FR/fetcher"; mkdir -p "$FRD"
FAMB=()
fau(){ local AMBIENT=(AGENT_CONTAINERS_CONFIG="$FR" "${FAMB[@]}"); au "$@" </dev/null; }
faureal(){ local AMBIENT=(AGENT_CONTAINERS_CONFIG="$FR" "${FAMB[@]}"); ( cd "$T" && aureal "$@" ); }
PFX='https://go.openathens.net/redirector/uni-secret.ac.uk?url='
refuses "init --profile fetcher refuses a project directory" 'takes no project directory' fau init "$P" --profile fetcher
refuses "init --profile fetcher refuses another name" "always named 'fetcher'" fau init --profile fetcher --name foo
refuses "init --profile fetcher refuses another image" 'must be fetcher' fau init --profile fetcher --image gis
refuses "init: a builder named fetcher is refused" "'fetcher' is reserved" fau init "$P" --name fetcher
refuses "init: a builder with --image fetcher is refused" 'fetcher container only' fau init "$P" --image fetcher --name zz
refuses "init: the research container with --image fetcher is refused" 'research, base, gis or bio' fau init --profile research --image fetcher
check "init: a research container in the fetcher's config root (RESEARCH_DIR set to its own root)" fau init --profile research
sed -i "s|^RESEARCH_DIR=.*|RESEARCH_DIR=$FRD|" "$FR/research/project.conf"
finit="$(fau init --profile fetcher 2>&1)" && rc=0 || rc=$?
check "init --profile fetcher (no project dir)" test "$rc" -eq 0
check "  ...the Next text: pin it with agent-up update fetcher; no 1Password" \
  bash -c 'grep -qF "pin the image: agent-up update fetcher" <<<"$1" && ! grep -qiE "vault agent-|service account|op://" <<<"$1"' _ "$finit"
check "  ...config dir 'fetcher', mode 700" test "$(stat -c %a "$FCFG")" = 700
for f in compose.yaml project.conf fetcher-seccomp.json; do check "  ...$f mode 600" test "$(stat -c %a "$FCFG/$f")" = 600; done
check "  ...exactly those three files (no project.env, no allowlist)" test "$(ls -A "$FCFG" | sort | tr '\n' ' ')" = "compose.yaml fetcher-seccomp.json project.conf "
check "  ...fetcher-seccomp.json is the shipped template" cmp -s "$FCFG/fetcher-seccomp.json" "$ROOT/project-template/config/fetcher-seccomp.json"
check "  ...project.conf: PROJECT/PROFILE=fetcher, RESEARCH_DIR as the research config has it, viewer and library route off" \
  bash -c 'grep -qx PROJECT=fetcher "$1" && grep -qx PROFILE=fetcher "$1" && grep -qx "RESEARCH_DIR=$2" "$1" && grep -qx "FETCH_VIEW_PORT=" "$1" && grep -qx "LIBRARY_LINK_PREFIX=" "$1"' _ "$FCFG/project.conf" "$FRD"
check "  ...project.conf: caps only as comments; no T3, RStudio, FTP or contact settings" \
  bash -c 'grep -qx "#FETCH_PER_HOST=10" "$1" && grep -qx "#FETCH_PER_DAY=100" "$1" && grep -qx "#FETCH_LIBRARY_PER_DAY=20" "$1" && ! grep -Eq "^#?(T3_PORT|T3_CONNECT|RSTUDIO|FTP_HOSTS|RESEARCH_CONTACT_EMAIL|GOOGLE_DRIVE)=" "$1"' _ "$FCFG/project.conf"
check "  ...compose: the fetcher seed (spades-fetcher placeholder, init, no ports, no agent volumes)" \
  bash -c 'grep -qx "    image: ghcr.io/allenlarocque/spades-fetcher@sha256:REPLACE_WITH_DIGEST" "$1" && grep -qE "^    init: true" "$1" && ! sed "s/#.*//" "$1" | grep -Eq "ports:|T3_PORT|claude|codex|t3:|/workspace|research"' _ "$FCFG/compose.yaml"
check "  ...the seed names Chromium's seccomp profile's source and date" \
  bash -c 'grep -qF "https://github.com/moby/profiles/blob/seccomp/v0.3.0/seccomp/default.json" "$1" && grep -qF "https://github.com/microsoft/playwright/blob/v1.65.1/utils/docker/seccomp_profile.json" "$1" && grep -qF "2026-11-16" "$1"' _ "$ROOT/project-template/config/compose.fetcher.yaml"
refuses "init --profile fetcher never overwrites" 'already exists' fau init --profile fetcher
refuses "up fetcher refuses the placeholder digest" 'not pinned to a real digest' fau up fetcher
sed -i -E "s|^( *image: *).*|\\1ghcr.io/allenlarocque/spades-fetcher@sha256:$H64|" "$FCFG/compose.yaml"
# three projects in the exchange: alpha already has a papers folder, beta and gamma not yet; plus a non-project and the research bot's notes
for p in alpha beta gamma; do mkdir -p "$FRD/$p/briefs" "$FRD/$p/reports" "$FRD/$p/downloads"; done
mkdir -p "$FRD/alpha/downloads/papers/_fetch/requests" "$FRD/_general" "$FRD/Not_A_Project/downloads"; echo notes > "$FRD/_general/notes.md"
: > "$DLOG"; : > "$OPLOG"
FC="compose --env-file $FCFG/.generated/compose.env -f $FCFG/compose.yaml -f $FCFG/.generated/fetcher.yaml -f $FCFG/.generated/hostname.yaml -f $FCFG/.generated/restart.yaml --project-directory $FCFG -p fetcher"
fout="$(fau up fetcher 2>&1)" && rc=0 || rc=$?
check "up fetcher succeeds with NO 1Password (no op call at all)" bash -c '[ "$1" -eq 0 ] && [ ! -s "$2" ]' _ "$rc" "$OPLOG"
check "  ...runs docker compose directly with the fetcher overlays only (no T3, RStudio, FTP, Drive or research overlay)" grep -qxF "ARGS: $FC up -d --force-recreate" "$DLOG"
check "  ...compose gets no service-account token" bash -c 'grep -A2 -F "ARGS: $2 up -d" "$1" | grep -qx "OPTOK: <unset>"' _ "$DLOG" "$FC"
check "  ...the compose env file holds only PROJECT=fetcher" test "$(cat "$FCFG/.generated/compose.env")" = "PROJECT=fetcher"
for p in beta gamma; do
  check "  ...created $p/downloads/papers (mode 755)" test "$(stat -c %a "$FRD/$p/downloads/papers")" = 755
done
check "  ...created _general/papers (mode 755)" test "$(stat -c %a "$FRD/_general/papers")" = 755
check "  ....generated mode 700" test "$(stat -c %a "$FCFG/.generated")" = 700
FY="$FCFG/.generated/fetcher.yaml"
FRDR="$(cd "$FRD" && pwd -P)"
srcs(){ sed -n 's/^        source: "\(.*\)"$/\1/p' "$1" | sort | tr '\n' ' '; }
check "  ...binds: exactly the papers folders of alpha, beta, gamma and _general, plus the two generated files" \
  test "$(srcs "$FY")" = "$(printf '%s\n' ./.generated/fetcher.conf ./.generated/profile "$FRDR/_general/papers" "$FRDR/alpha/downloads/papers" "$FRDR/beta/downloads/papers" "$FRDR/gamma/downloads/papers" | sort | tr '\n' ' ')"
check "  ...targets: /papers/<project> and /papers/_general" \
  bash -c 'for p in alpha beta gamma; do grep -A1 "source: \"$2/$p/downloads/papers\"" "$1" | grep -qx "        target: \"/papers/$p\"" || exit 1; done; grep -A1 "source: \"$2/_general/papers\"" "$1" | grep -qx "        target: \"/papers/_general\""' _ "$FY" "$FRDR"
check "  ...no bind of briefs, reports, a whole downloads, the whole _general or the research root" \
  bash -c '! grep -E "source: \"[^\"]*(briefs|reports|/downloads|/_general|$2)\"$" "$1"' _ "$FY" "$FRDR"
check "  ...papers binds are read-write; the generated files read-only" \
  bash -c '! grep -A2 "/papers\"$" "$1" | grep -q read_only && for t in /etc/firewall/profile /etc/fetcher/config; do grep -A1 "target: \"$t\"" "$1" | grep -q "read_only: true" || exit 1; done' _ "$FY"
check "  ...firewall switch says PROFILE=research" test "$(cat "$FCFG/.generated/profile")" = PROFILE=research
check "  ...browser profile volume fetcher-profile at /home/agent/.fetcher" \
  bash -c 'grep -qE "^      - fetcher-profile:/home/agent/\.fetcher( |$)" "$1" && grep -A1 -x "  fetcher-profile:" "$1" | grep -qx "    name: fetcher-profile"' _ "$FY"
check "  ...seccomp profile by absolute path from the config dir; NET_ADMIN + NET_RAW" \
  bash -c 'grep -qF "    security_opt: [\"seccomp=$2/fetcher-seccomp.json\"]   #" "$1" && grep -qE "^    cap_add: \[NET_ADMIN, NET_RAW\]( |$)" "$1"' _ "$FY" "$(cd "$FCFG" && pwd -P)"
check "  ...fetcher.conf mode 600, no library prefix, no caps (defaults)" \
  bash -c '[ "$(stat -c %a "$1")" = 600 ] && ! grep -Ev "^(#|$)" "$1"' _ "$FCFG/.generated/fetcher.conf"
check "  ...lists the papers folders it mounts" grep -qF "papers folders: _general alpha beta gamma" <<<"$fout"
check "  ...no T3, pairing or Tailscale lines" bash -c '! grep -Eqi "T3 Code|pair|tailscale" <<<"$1"' _ "$fout"
check "  ...no instruction file and no instruction mount (the builder instructions never reach the fetcher)" \
  bash -c '[ ! -e "$1/.generated/agent-instructions.md" ] && [ ! -e "$1/.generated/research.yaml" ] && ! grep -Eq "claude-code|AGENTS.md|agent-instructions" "$1/.generated/fetcher.yaml" "$1/compose.yaml"' _ "$FCFG"
# a new project folder is picked up at the next up
mkdir -p "$FRD/delta/briefs" "$FRD/delta/reports" "$FRD/delta/downloads"
fau up fetcher >/dev/null 2>&1 || true
check "a new project folder appears in the binds at the next up" grep -qx "        target: \"/papers/delta\"" "$FY"
check "  ...its papers folder was created" test -d "$FRD/delta/downloads/papers"
# symbolic links: never mounted, never created through
rm -rf "$FRD/delta/downloads/papers"; ln -s ../briefs "$FRD/delta/downloads/papers"
rmdir "$FRD/_general/papers"; : > "$DLOG"
refuses "up fetcher refuses a papers folder that is a symlink" 'delta/downloads/papers is a symlink' fau up fetcher
check "  ...a refused up created nothing (no new _general/papers) and started nothing" bash -c '[ ! -e "$1/_general/papers" ] && ! grep -q " up -d" "$2"' _ "$FRD" "$DLOG"
mkdir -m 755 "$FRD/_general/papers"
fau stop fetcher >/dev/null 2>&1 || true
check "  ...stop renders without it (no bind through the link)" bash -c '! grep -q "/papers/delta" "$1"' _ "$FY"
rm -f "$FRD/delta/downloads/papers"
mv "$FRD/_general/papers" "$T/gp.bak"; ln -s "$FRD/alpha/briefs" "$FRD/_general/papers"
refuses "up fetcher refuses a symlinked _general/papers" '_general/papers is a symlink' fau up fetcher
rm -f "$FRD/_general/papers"; mv "$T/gp.bak" "$FRD/_general/papers"
mv "$FRD/_general" "$T/g.bak"; ln -s "$FRD/alpha" "$FRD/_general"
refuses "up fetcher refuses a symlinked _general" '_general is a symlink' fau up fetcher
rm -f "$FRD/_general"; mv "$T/g.bak" "$FRD/_general"
check "up fetcher works again" fau up fetcher
# a project whose downloads is itself a symlink is skipped, said as the fetcher
mkdir -p "$FRD/zeta/briefs" "$FRD/zeta/reports" "$T/elsewhere-z"; ln -s "$T/elsewhere-z" "$FRD/zeta/downloads"
fout="$(fau up fetcher 2>&1)" && rc=0 || rc=$?
check "up fetcher skips a project whose downloads is a symlink (no bind, no papers folder through it), says 'fetcher: skipped'" \
  bash -c '[ "$1" -eq 0 ] && ! grep -q zeta "$2" && [ ! -e "$4/papers" ] && grep -qF "agent-up: fetcher: skipped '"'"'$3/zeta'"'"' (needs real" <<<"$5" && ! grep -q "research: skipped" <<<"$5"' _ "$rc" "$FY" "$FRD" "$T/elsewhere-z" "$fout"
rm -rf "$FRD/zeta"
# the research container may not be able to re-point the fetcher's mounts: each papers folder must be its own mount there
fpapers(){ printf '%s\n' "$FRDR/_general/papers"; for p in "$@"; do printf '%s\n' "$FRDR/$p/downloads/papers"; done; }
echo research-agent-1 > "$T/psa.research"
printf '%s\n' "$FRDR/_general" "$FRDR/alpha/downloads" "$FRDR/beta/downloads" "$FRDR/gamma/downloads" "$FRDR/delta/downloads" > "$T/mounts.research-agent-1"
: > "$DLOG"
refuses "up fetcher refuses while the research container lacks the nested papers mounts" 'started before paper folders were protected.*agent-up up research first, then agent-up up fetcher' fau up fetcher
check "  ...and starts nothing" bash -c '! grep -q " up -d" "$1"' _ "$DLOG"
check "  ...it asked Docker for the research container's mounts (inspect, Go template, no jq)" grep -qF "ARGS: inspect -f {{range .Mounts}}" "$DLOG"
fpapers alpha beta gamma delta >> "$T/mounts.research-agent-1"
check "up fetcher starts when every papers folder is the research container's own mount" fau up fetcher
check "  ...after compose up, each /papers/<project> mount's identity is checked inside the fetcher (device:inode)" \
  bash -c 'u=$(grep -nxF "ARGS: $2 up -d --force-recreate" "$1" | tail -n1 | cut -d: -f1); for t in _general alpha beta gamma delta; do
    x=$(grep -nxF "ARGS: exec fetcher-agent-1 /usr/bin/stat -c %d:%i -- /papers/$t" "$1" | tail -n1 | cut -d: -f1); [ -n "$x" ] && [ "$x" -gt "$u" ] || exit 1; done' _ "$DLOG" "$FC"
touch "$T/STATBAD.fetcher-agent-1"; : > "$DLOG"
refuses "up fetcher: a /papers mount that is not the same directory inside -> the fetcher is stopped again, up fails" \
  'stopped fetcher-agent-1 again: what it mounted is not what agent-up checked: /papers/_general inside is not' fau up fetcher
check "  ...stopped after compose up" \
  bash -c 'u=$(grep -nxF "ARGS: $2 up -d --force-recreate" "$1" | cut -d: -f1); s=$(grep -nxF "ARGS: stop fetcher-agent-1" "$1" | cut -d: -f1); [ -n "$u" ] && [ -n "$s" ] && [ "$s" -gt "$u" ]' _ "$DLOG" "$FC"
rm -f "$T/STATBAD.fetcher-agent-1"
mkdir -p "$FRD/epsilon/briefs" "$FRD/epsilon/reports" "$FRD/epsilon/downloads"; : > "$DLOG"
refuses "up fetcher refuses a project added after the research container started (until research is brought up again)" "not its own mount there: .*epsilon/downloads/papers.*agent-up up research first" fau up fetcher
check "  ...started nothing, created no papers folder for it" bash -c '! grep -q " up -d" "$1" && [ ! -e "$2/epsilon/downloads/papers" ]' _ "$DLOG" "$FRD"
fpapers epsilon | tail -n 1 >> "$T/mounts.research-agent-1"
check "  ...starts once the research container mounts it too" fau up fetcher
# the research container's config names another RESEARCH_DIR: say exactly that (not "run agent-up up research")
cp "$FR/research/project.conf" "$T/frconf.bak"; mkdir -p "$T/fres-other"
sed -i "s|^RESEARCH_DIR=.*|RESEARCH_DIR=$T/fres-other|" "$FR/research/project.conf"
printf '%s\n' "$T/fres-other/_general" > "$T/mounts.research-agent-1.other"; cp "$T/mounts.research-agent-1" "$T/mounts.keep"; cp "$T/mounts.research-agent-1.other" "$T/mounts.research-agent-1"
fmsg="$(fau up fetcher 2>&1)" && rc=0 || rc=$?
check "up fetcher refuses when the research container uses another RESEARCH_DIR, and says the two must match" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "the research container uses RESEARCH_DIR=$2/fres-other but the fetcher" <<<"$3" && grep -qF "the two must match" <<<"$3" && ! grep -qF "agent-up up research first" <<<"$3"' _ "$rc" "$T" "$fmsg"
cp "$T/frconf.bak" "$FR/research/project.conf"; cp "$T/mounts.keep" "$T/mounts.research-agent-1"
check "  ...starts again once they match" fau up fetcher
rm -f "$T/psa.research"; printf '%s\n' "$FRDR/_general" > "$T/mounts.research-agent-1"
check "up fetcher starts when there is no research container at all" fau up fetcher
rm -f "$T/mounts.research-agent-1"
# no container but fetcher-agent-1 may mount the volume fetcher-profile (real Docker state, not just compose text)
mkdir -p "$T/fproj"; fau init "$T/fproj" --name fb >/dev/null 2>&1
printf 'fb-agent-1\nfetcher-agent-1\n' > "$T/psa.fvol"; : > "$DLOG"
refuses "up fetcher refuses while another container mounts fetcher-profile (names it)" 'container\(s\) fb-agent-1 mount the volume fetcher-profile' fau up fetcher
check "  ...and starts nothing" bash -c '! grep -q " up -d" "$1"' _ "$DLOG"
refuses "up of a builder refuses it too while a fetcher config exists" 'container\(s\) fb-agent-1 mount the volume fetcher-profile' fau up fb
echo fetcher-agent-1 > "$T/psa.fvol"
check "up fetcher: fetcher-agent-1 itself is fine" fau up fetcher
rm -f "$T/psa.fvol"
# the fetcher's compose.yaml is the seed apart from the digest
cp "$FCFG/compose.yaml" "$T/fcompose.bak"
sed -i 's|^\(    command: .*\)$|\1\n    ports: ["127.0.0.1:9999:6080"]|' "$FCFG/compose.yaml"
refuses "up fetcher refuses an extra ports: added by hand (says how to change it legitimately)" 'differs from the seed .*change the seed in the clone' fau up fetcher
cp "$T/fcompose.bak" "$FCFG/compose.yaml"
sed -i "s|^\(    command: .*\)\$|\1\n    volumes: [\"$H:/home/agent/host\"]|" "$FCFG/compose.yaml"
refuses "up fetcher refuses an extra bind added by hand" 'differs from the seed' fau up fetcher
cp "$T/fcompose.bak" "$FCFG/compose.yaml"
check "  ...the seed with a pinned digest is accepted" fau up fetcher
# LIBRARY_LINK_PREFIX: empty or exactly the OpenAthens redirector prefix; never printed
cp "$FCFG/project.conf" "$T/fconf.bak"
for bad in 'http://go.openathens.net/redirector/uni-secret.ac.uk?url=' 'https://evil.example/redirector/uni-secret.ac.uk?url=' \
           'https://go.openathens.net/redirector/uni-secret.ac.uk?url=junk' 'https://go.openathens.net.evil/redirector/uni-secret.ac.uk?url=' \
           'https://go.openathens.net/redirector/Uni-Secret.ac.uk?url=' 'https://go.openathens.net/redirector/uni-secret.ac.uk?url= ' \
           '"https://go.openathens.net/redirector/uni-secret.ac.uk?url="'; do
  sed -i "s|^LIBRARY_LINK_PREFIX=.*|LIBRARY_LINK_PREFIX=$bad|" "$FCFG/project.conf"
  refuses "up fetcher refuses LIBRARY_LINK_PREFIX='$bad'" 'LIBRARY_LINK_PREFIX in .*value not shown' fau up fetcher
  refuses "config fetcher refuses it too" 'LIBRARY_LINK_PREFIX' fau config fetcher
  msg="$(fau up fetcher 2>&1 || true)"; msg2="$(fau config fetcher 2>&1 || true)"
  check "  ...neither message echoes the value" bash -c '! grep -qi "uni-secret" <<<"$1$2"' _ "$msg" "$msg2"
done
sed -i "s|^LIBRARY_LINK_PREFIX=.*|LIBRARY_LINK_PREFIX=$PFX|" "$FCFG/project.conf"
fout="$(fau up fetcher 2>&1)" && rc=0 || rc=$?
check "up fetcher accepts the OpenAthens redirector prefix" test "$rc" -eq 0
check "  ...fetcher.conf (mode 600) carries it under the engine's key LIBRARY_PREFIX" \
  bash -c '[ "$(stat -c %a "$1")" = 600 ] && grep -qxF "LIBRARY_PREFIX=$2" "$1"' _ "$FCFG/.generated/fetcher.conf" "$PFX"
check "  ...up output does not print it (says 'set')" bash -c '! grep -q uni-secret <<<"$1" && grep -q "library route: set" <<<"$1"' _ "$fout"
check "  ...written nowhere else: only project.conf and .generated/fetcher.conf hold it" \
  test "$(grep -rl uni-secret "$FR" "$FRD" | sort | tr '\n' ' ')" = "$FCFG/.generated/fetcher.conf $FCFG/project.conf "
check "  ...not in the docker log (arguments or environment)" bash -c '! grep -q uni-secret "$1"' _ "$DLOG"
stout="$(fau status fetcher 2>&1)" || true
check "status fetcher: says the library route is set, never the prefix" bash -c 'grep -q "library route: set" <<<"$1" && ! grep -q uni-secret <<<"$1"' _ "$stout"
check "status fetcher: no agent CLI or T3 lines" bash -c '! grep -Eq "Claude Code|Codex|MISSING" <<<"$1"' _ "$stout"
check "status fetcher: the papers folders on the host" grep -qF "$FRD/alpha/downloads/papers" <<<"$stout"
cp "$T/fconf.bak" "$FCFG/project.conf"
stout="$(fau status fetcher 2>&1)" || true
check "status fetcher: unset prefix says unset" grep -q "library route: unset" <<<"$stout"
# caps: positive whole numbers, mapped to the engine's key names
for kv in FETCH_PER_HOST=0 FETCH_PER_DAY=abc FETCH_LIBRARY_PER_DAY=-1 FETCH_PER_HOST=01 FETCH_PER_DAY=1234567890; do
  cp "$T/fconf.bak" "$FCFG/project.conf"; echo "$kv" >> "$FCFG/project.conf"
  refuses "up fetcher refuses $kv" "${kv%%=*}.*positive whole number" fau up fetcher
done
cp "$T/fconf.bak" "$FCFG/project.conf"; printf 'FETCH_PER_HOST=12\nFETCH_PER_DAY=50\nFETCH_LIBRARY_PER_DAY=5\n' >> "$FCFG/project.conf"
check "up fetcher accepts cap overrides" fau up fetcher
check "  ...fetcher.conf: PER_HOST, PER_DAY, LIBRARY_PER_DAY (the engine's keys), no library prefix" \
  test "$(grep -Ev '^(#|$)' "$FCFG/.generated/fetcher.conf" | tr '\n' ' ')" = "PER_HOST=12 PER_DAY=50 LIBRARY_PER_DAY=5 "
# FETCH_VIEW_PORT: validated; set = the owner's view (127.0.0.1 only, generated password)
FBT3="$(sed -n "s/^T3_PORT=//p" "$FR/fb/project.conf")"
for v in 80 abc 70000 "$FBT3" "$(sed -n 's/^RSTUDIO_PORT=//p' "$FR/fb/project.conf")"; do
  cp "$T/fconf.bak" "$FCFG/project.conf"; sed -i "s|^FETCH_VIEW_PORT=.*|FETCH_VIEW_PORT=$v|" "$FCFG/project.conf"
  refuses "up fetcher refuses FETCH_VIEW_PORT=$v" "FETCH_VIEW_PORT" fau up fetcher
done
cp "$T/fconf.bak" "$FCFG/project.conf"; sed -i "s|^FETCH_VIEW_PORT=.*|FETCH_VIEW_PORT=6080|" "$FCFG/project.conf"
fout="$(fau up fetcher 2>&1)" && rc=0 || rc=$?
FVP="$FCFG/.generated/view-password"
check "up fetcher accepts a free FETCH_VIEW_PORT" test "$rc" -eq 0
check "  ...the overlay publishes exactly 127.0.0.1:6080 -> the container's 3773 (the compose.yaml seed stays without ports)" \
  bash -c 'test "$(sed "s/#.*//" "$1/.generated/fetcher.yaml" | grep -c "ports")" = 1 && grep -qE "^    ports: \[\"127\.0\.0\.1:6080:3773\"\]( |$)" "$1/.generated/fetcher.yaml" && ! sed "s/#.*//" "$1/compose.yaml" | grep -q ports' _ "$FCFG"
check "  ...binds the generated password read-only at /etc/fetcher/view-password" \
  bash -c 'grep -A3 -F "source: \"./.generated/view-password\"" "$1" | grep -q "target: \"/etc/fetcher/view-password\"" && grep -A3 -F "target: \"/etc/fetcher/view-password\"" "$1" | grep -q "read_only: true"' _ "$FY"
check "  ...password: 8 random letters/digits, mode 600, in the mode-700 .generated" \
  bash -c '[ "$(stat -c %a "$1")" = 600 ] && [ "$(stat -c %a "$(dirname "$1")")" = 700 ] && [[ $(cat "$1") =~ ^[A-Za-z0-9]{8}$ ]] && [ "$(wc -c < "$1")" = 8 ]' _ "$FVP"
check "  ...up prints the view address, never the password" bash -c 'grep -qF "viewer: http://127.0.0.1:6080/vnc.html" <<<"$1" && ! grep -qF "$(cat "$2")" <<<"$1"' _ "$fout" "$FVP"
pw1="$(cat "$FVP")"; fau up fetcher >/dev/null 2>&1 || true
check "  ...kept across up" test "$(cat "$FVP")" = "$pw1"
# the viewer's port is taken for every other project: T3_PORT, RSTUDIO_PORT and the next free T3 port all avoid it
cp "$FR/fb/project.conf" "$T/fbconf.bak"
sed -i "s|^T3_PORT=.*|T3_PORT=6080|" "$FR/fb/project.conf"
refuses "up of a builder whose T3_PORT is the fetcher's FETCH_VIEW_PORT refuses" "T3_PORT=6080 .*also used by fetcher \\(FETCH_VIEW_PORT" fau up fb
cp "$T/fbconf.bak" "$FR/fb/project.conf"; sed -i "s|^RSTUDIO=.*|RSTUDIO=1|; s|^RSTUDIO_PORT=.*|RSTUDIO_PORT=6080|" "$FR/fb/project.conf"
refuses "up of a builder whose RSTUDIO_PORT is the fetcher's FETCH_VIEW_PORT refuses" "RSTUDIO_PORT=6080 .*also used by fetcher \\(FETCH_VIEW_PORT\\)" fau up fb
cp "$T/fbconf.bak" "$FR/fb/project.conf"
nt3=3773; while cat "$FR"/*/project.conf | sed -n 's/^\(T3_PORT\|RSTUDIO_PORT\)=//p' | grep -qx "$nt3"; do nt3=$((nt3+1)); done
sed -i "s|^FETCH_VIEW_PORT=.*|FETCH_VIEW_PORT=$nt3|" "$FCFG/project.conf"; mkdir -p "$T/fzproj"
fau init "$T/fzproj" --name fz >/dev/null 2>&1 || true
check "init of a new builder does not hand out the fetcher's FETCH_VIEW_PORT ($nt3) as its T3_PORT" \
  bash -c 'v=$(sed -n "s/^T3_PORT=//p" "$1"); [ -n "$v" ] && [ "$v" != "$2" ]' _ "$FR/fz/project.conf" "$nt3"
rm -rf "$FR/fz"; sed -i "s|^FETCH_VIEW_PORT=.*|FETCH_VIEW_PORT=6080|" "$FCFG/project.conf"
sed -i "s|^FETCH_VIEW_PORT=.*|FETCH_VIEW_PORT=01024|" "$FCFG/project.conf"
refuses "up fetcher refuses FETCH_VIEW_PORT=01024 (a leading zero), says so" "FETCH_VIEW_PORT='01024'.*without a leading zero" fau up fetcher
refuses "config fetcher refuses it too" "without a leading zero" fau config fetcher
sed -i "s|^FETCH_VIEW_PORT=.*|FETCH_VIEW_PORT=6080|" "$FCFG/project.conf"
printf 'bad pass word\n' > "$FVP"
refuses "up fetcher refuses a malformed view-password (says how to regenerate)" 'view-password must be one line of 8 printable characters.*delete it' fau up fetcher
rm -f "$FVP"
refuses "fetch view before the password exists refuses (says to run up)" 'no view password yet: run agent-up up fetcher' fau fetch view
fau up fetcher >/dev/null 2>&1 || true
check "  ...up generates a fresh one" test -s "$FVP"
# agent-up fetch ...: docker exec fetcher-agent-1 fetcherctl ..., arguments checked first
: > "$DLOG"; printf 'paused: no\nproject alpha: saved=1\e[31m\n' > "$T/fetcherctl.out"
fsout="$(fau fetch status 2>&1)" && rc=0 || rc=$?
check "fetch status: docker exec -u agent fetcher-agent-1 fetcherctl status" bash -c '[ "$1" -eq 0 ] && grep -qxF "ARGS: exec -u agent fetcher-agent-1 fetcherctl status" "$2"' _ "$rc" "$DLOG"
check "  ...prints fetcherctl's lines without control characters, then the viewer address" \
  bash -c 'grep -qx "project alpha: saved=1\[31m" <<<"$1" && ! grep -q $'"'"'\e'"'"' <<<"$1" && grep -qxF "viewer: http://127.0.0.1:6080/vnc.html" <<<"$1"' _ "$fsout"
rm -f "$T/fetcherctl.out"; : > "$DLOG"
fvout="$(fau fetch view 2>&1)" && rc=0 || rc=$?
check "fetch view: fetcherctl view; prints the address and the password file's path, not the password" \
  bash -c '[ "$1" -eq 0 ] && grep -qxF "ARGS: exec -u agent fetcher-agent-1 fetcherctl view" "$2" && grep -qF "http://127.0.0.1:6080/vnc.html" <<<"$3" && grep -qF "$4" <<<"$3" && ! grep -qF "$(cat "$4")" <<<"$3"' _ "$rc" "$DLOG" "$fvout" "$FVP"
for a in "check pub.example" "check 127.0.0.6" "retry" "retry pub.example" "retry login"; do
  : > "$DLOG"
  # shellcheck disable=SC2086   # split on purpose: "check pub.example" is two arguments
  fau fetch $a >/dev/null 2>&1 && rc=0 || rc=$?
  check "fetch $a: docker exec ... fetcherctl $a" bash -c '[ "$3" -eq 0 ] && grep -qxF "ARGS: exec -u agent fetcher-agent-1 fetcherctl $2" "$1"' _ "$DLOG" "$a" "$rc"
done
: > "$DLOG"
for bad in "a b;rm" "../x" "X.ORG" ""; do
  refuses "fetch check refuses '$bad' before any docker call" 'fetch check takes one host name' fau fetch check "$bad"
  refuses "fetch retry refuses '$bad' before any docker call" 'fetch retry takes a host name' fau fetch retry "$bad x"
done
refuses "fetch with an unknown subcommand prints usage" 'usage:' fau fetch nope
refuses "fetch check with two hosts prints the check rule" 'fetch check takes one host name' fau fetch check a.org b.org
refuses "fetch login with no LIBRARY_LINK_PREFIX refuses (names the setting)" 'no library route: set LIBRARY_LINK_PREFIX' fau fetch login
check "  ...none of those reached docker exec" bash -c '! grep -q "fetcherctl" "$1"' _ "$DLOG"
echo 1 > "$T/fetcherctl.rc"; echo "no paper is waiting on a check at pub.example in this run: nothing opened" > "$T/fetcherctl.out"
refuses "fetch check: fetcherctl's refusal and exit code come through" 'nothing opened' fau fetch check pub.example
rm -f "$T/fetcherctl.rc" "$T/fetcherctl.out"
echo 0 > "$T/RUNNING.fetcher-agent-1"
refuses "fetch status refuses when the fetcher is not running" 'not running.*agent-up up fetcher' fau fetch status
rm -f "$T/RUNNING.fetcher-agent-1"
sed -i "s|^LIBRARY_LINK_PREFIX=.*|LIBRARY_LINK_PREFIX=$PFX|" "$FCFG/project.conf"; : > "$DLOG"
flout="$(fau fetch login 2>&1)" && rc=0 || rc=$?
check "fetch login with a prefix: fetcherctl login; the prefix is not printed" \
  bash -c '[ "$1" -eq 0 ] && grep -qxF "ARGS: exec -u agent fetcher-agent-1 fetcherctl login" "$2" && ! grep -q uni-secret <<<"$3" && ! grep -q uni-secret "$2"' _ "$rc" "$DLOG" "$flout"
stout="$(fau status fetcher 2>&1)" || true
check "status fetcher: the viewer address" grep -qF "viewer: http://127.0.0.1:6080/vnc.html" <<<"$stout"
cp "$T/fconf.bak" "$FCFG/project.conf"
fau up fetcher >/dev/null 2>&1 || true
check "viewer off again: no ports, no password bind, no password file" \
  bash -c '! sed "s/#.*//" "$1/.generated/fetcher.yaml" | grep -q "ports" && ! grep -q view-password "$1/.generated/fetcher.yaml" && [ ! -e "$1/.generated/view-password" ]' _ "$FCFG"
refuses "fetch view with the viewer off refuses (says how to turn it on)" 'view is off: set FETCH_VIEW_PORT' fau fetch view
# no secrets and no other profile's settings
echo 'GH_TOKEN=op://x/y/z' > "$FCFG/project.env"
refuses "up fetcher refuses ANY key in project.env" 'holds no secrets.*line number' fau up fetcher
rm -f "$FCFG/project.env"
for kv in T3_CONNECT=1 RSTUDIO=1 FTP_HOSTS=ftp.example.org T3_PORT=3999 RESEARCH=1; do
  cp "$T/fconf.bak" "$FCFG/project.conf"; echo "$kv" >> "$FCFG/project.conf"
  refuses "up fetcher refuses $kv (not a fetcher setting)" "${kv%%=*} in .*not used by the fetcher" fau up fetcher
done
cp "$T/fconf.bak" "$FCFG/project.conf"; echo 'RESEARCH_CONTACT_EMAIL=papers@relay.example' >> "$FCFG/project.conf"
refuses "up fetcher refuses RESEARCH_CONTACT_EMAIL" 'for the research container only' fau up fetcher
cp "$T/fconf.bak" "$FCFG/project.conf"; echo "CORE_API_KEY=$CK" >> "$FCFG/project.conf"
refuses "up fetcher refuses CORE_API_KEY" 'for the research container only' fau up fetcher
cp "$T/fconf.bak" "$FCFG/project.conf"
# the seccomp profile: present and identical to the template this launcher ships
mv "$FCFG/fetcher-seccomp.json" "$T/fsec.bak"
refuses "up fetcher refuses a missing fetcher-seccomp.json (says how to refresh)" 'fetcher-seccomp.json.*missing.*cp .*project-template/config/fetcher-seccomp.json' fau up fetcher
refuses "config fetcher refuses it too" 'fetcher-seccomp.json' fau config fetcher
check "  ...stop still works" fau stop fetcher
check "  ...down still works" fau down fetcher
cp "$T/fsec.bak" "$FCFG/fetcher-seccomp.json"; echo ' ' >> "$FCFG/fetcher-seccomp.json"
refuses "up fetcher refuses an edited or stale fetcher-seccomp.json (says how to refresh)" 'differs from .*cp ' fau up fetcher
mv "$T/fsec.bak" "$FCFG/fetcher-seccomp.json"
# images: spades-fetcher only here, and only here
sed -i -E "s|^( *image: *).*|\\1ghcr.io/allenlarocque/spades-gis@sha256:$H64|" "$FCFG/compose.yaml"
refuses "up fetcher refuses another image" 'must use spades-fetcher' fau up fetcher
sed -i -E "s|^( *image: *).*|\\1ghcr.io/allenlarocque/spades-fetcher@sha256:$H64|" "$FCFG/compose.yaml"
sed -i -E "s|^( *image: *).*|\\1ghcr.io/allenlarocque/spades-fetcher@sha256:$H64|" "$FR/fb/compose.yaml"
refuses "up refuses a builder pinned to spades-fetcher" 'spades-fetcher is for the fetcher container only' fau up fb
sed -i -E "s|^( *image: *).*|\\1ghcr.io/allenlarocque/spades-fetcher@sha256:$H64|" "$FR/research/compose.yaml"
refuses "up refuses the research container pinned to spades-fetcher" 'spades-fetcher is for the fetcher container only' fau up research
sed -i -E "s|^( *image: *).*|\\1ghcr.io/allenlarocque/spades-research@sha256:$H64|" "$FR/research/compose.yaml"
sed -i -E "s|^( *image: *).*|\\1ghcr.io/allenlarocque/spades-gis@sha256:$H64|" "$FR/fb/compose.yaml"
# no other config may mount the browser profile volume or the fetcher's config dir
cp "$FR/fb/compose.yaml" "$T/fbc.bak"
sed -i 's|^\(    volumes:\)$|\1\n      - fetcher-profile:/home/agent/stolen|' "$FR/fb/compose.yaml"
check "  (the builder's compose now names fetcher-profile)" grep -q "fetcher-profile:/home/agent/stolen" "$FR/fb/compose.yaml"
refuses "up refuses a builder whose compose mounts fetcher-profile" 'fetcher-profile.*only the fetcher' fau up fb
refuses "config refuses it too" 'fetcher-profile' fau config fb
cp "$T/fbc.bak" "$FR/fb/compose.yaml"
sed -i "s|^\(    volumes:\)$|\1\n      - $FR/fetcher:/opt/x:ro|" "$FR/fb/compose.yaml"
refuses "up refuses a builder whose compose mounts the fetcher's config dir" "fetcher's config" fau up fb
cp "$T/fbc.bak" "$FR/fb/compose.yaml"
sed -i 's|^\(    volumes:\)$|    volumes_from: ["container:fetcher-agent-1"]\n\1|' "$FR/fb/compose.yaml"
refuses "up refuses a builder with volumes_from naming the fetcher's container" 'volumes_from or names fetcher-agent-1' fau up fb
cp "$T/fbc.bak" "$FR/fb/compose.yaml"
# what compose REALLY renders (interpolated names, parent folders, driver-opt devices) is checked too, at up
FRR="$(cd "$FR" && pwd -P)"
for bad in "        source: $FRR" "        source: \"$FRR/fetcher/.generated\"" "      device: $FRR/fetcher" "    name: fetcher-profile" "      - container:fetcher-agent-1"; do
  printf 'services:\n  agent:\n    volumes:\n%s\n' "$bad" > "$T/rendered.fb"
  refuses "up refuses a builder whose RENDERED compose has: ${bad#"${bad%%[! ]*}"}" 'compose would (mount .*overlaps the fetcher|use the volume fetcher-profile|borrow the volumes of fetcher-agent-1)' fau up fb
done
check "  ...(those reached the rendered check: compose config was called, env files left unresolved)" grep -qE "^ARGS: compose .* -p fb config --no-env-resolution$" "$DLOG"
# a path line the check cannot parse is refused, not skipped; secrets/configs files and env_file are checked too (symlinks and .. resolved)
mkdir -p "$T/fdots/sub"; ln -sfn "$FRR/fetcher/project.conf" "$T/fconf-link"
for bad in "        source: /tmp/a\"b" "        source: '/tmp/x'" "      device: :/exports" "        source: \"/tmp/a\\\\b\""; do
  printf 'services:\n  agent:\n    volumes:\n%s\n' "$bad" > "$T/rendered.fb"
  refuses "up refuses a builder whose RENDERED compose has an unparseable path: ${bad#"${bad%%[! ]*}"}" 'path that could not be checked.*project|fb: compose would use a path that could not be checked' fau up fb
done
for bad in "secrets:\n  s:\n    name: fb_s\n    file: $FRR/fetcher/.generated/fetcher.conf" "configs:\n  c:\n    name: fb_c\n    file: $T/fconf-link" \
           "services:\n  agent:\n    env_file:\n      - path: $FRR/fetcher/.generated/fetcher.conf\n        required: true" \
           "services:\n  agent:\n    env_file:\n      - path: $T/fdots/sub/../../fcfg/fetcher/project.conf"; do
  printf "$bad\n" > "$T/rendered.fb"
  refuses "up refuses a builder whose RENDERED compose reads a fetcher config file: $(printf "$bad" | tail -n 1 | sed 's/^ *//')" 'compose would mount or read .*overlaps the fetcher' fau up fb
done
printf 'services:\n  agent:\n    secrets:\n      - source: s1\n    env_file:\n      - path: %s/e.env\nsecrets:\n  s1:\n    file: %s/s.txt\n' "$T/fproj" "$T/fproj" > "$T/rendered.fb"
check "up of a builder with a secret file and env_file away from the fetcher succeeds" fau up fb
# the mount check needs `docker compose config --no-env-resolution`: probed, never skipped; Compose's own error is shown
: > "$T/NO_ENV_FLAG"; : > "$DLOG"
refuses "up of a builder refuses on a Docker Compose without config --no-env-resolution (names the flag and the fix)" \
  "no-env-resolution.*does not offer that flag.*v0.0-stub.*newer Docker Compose.*never skipped" fau up fb
check "  ...it probed with docker compose config --help and started nothing" bash -c 'grep -qxF "ARGS: compose config --help" "$1" && ! grep -q " up -d" "$1"' _ "$DLOG"
rm -f "$T/NO_ENV_FLAG"; : > "$T/RENDER_FAIL"
FAMB=(GH_TOKEN=ambient-secret-77)
fmsg="$(fau up fb 2>&1)" && rc=0 || rc=$?
FAMB=()
check "up of a builder whose render fails shows Compose's own error lines, never an ambient project.env value" \
  bash -c 'grep -q "^GH_TOKEN=" "$3" && [ "$1" -ne 0 ] && grep -qF "Docker Compose said:" <<<"$2" && grep -qF "refers to undefined volume nope" <<<"$2" && grep -qF "GH_TOKEN=<unset>" <<<"$2" && ! grep -q ambient-secret-77 <<<"$2"' _ "$rc" "$fmsg" "$FR/fb/project.env"
rm -f "$T/RENDER_FAIL"
printf 'services:\n  agent:\n    volumes:\n      - type: bind\n        source: %s\n' "$T/fproj" > "$T/rendered.fb"; : > "$DLOG"
check "up of a builder whose rendered binds keep away from the fetcher succeeds" fau up fb
check "  ...the render was not given the service-account token" bash -c 'grep -A2 -E "^ARGS: compose .* -p fb config --no-env-resolution$" "$1" | grep -qx "OPTOK: <unset>"' _ "$DLOG"
rm -f "$T/rendered.fb"
cp "$FR/research/compose.yaml" "$T/frc.bak"
sed -i 's|^\(    volumes:\)$|\1\n      - ~/.config/agent-containers/fetcher/.generated:/opt/x:ro|' "$FR/research/compose.yaml"
refuses "up refuses the research container mounting the fetcher's config dir (~ form)" "fetcher's config" fau up research
cp "$T/frc.bak" "$FR/research/compose.yaml"
echo "# fetcher-profile is the fetcher's browser profile" >> "$FR/research/compose.yaml"
check "  ...a comment naming fetcher-profile is not a mount" fau config research
cp "$T/frc.bak" "$FR/research/compose.yaml"
# the research root is the fetcher's to write: it may not overlap what an agent must not reach
cp "$T/fconf.bak" "$FCFG/project.conf"; sed -i "s|^RESEARCH_DIR=.*|RESEARCH_DIR=$T/fproj/sub|" "$FCFG/project.conf"; mkdir -p "$T/fproj/sub"
refuses "up fetcher refuses a RESEARCH_DIR inside a builder's project folder" 'overlaps PROJECT_DIR of project fb' fau up fetcher
sed -i "s|^RESEARCH_DIR=.*|RESEARCH_DIR=relative|" "$FCFG/project.conf"
refuses "up fetcher refuses a relative RESEARCH_DIR" 'absolute' fau up fetcher
cp "$T/fconf.bak" "$FCFG/project.conf"
# other commands
: > "$OPLOG"
check "stop fetcher without 1Password" fau stop fetcher
check "down fetcher without 1Password" fau down fetcher
check "shell fetcher" fau shell fetcher
check "  ...opens /papers" grep -qxF "ARGS: exec -it -u agent -w /papers fetcher-agent-1 zsh" "$DLOG"
refuses "jobs fetcher: the fetcher has no agent-job" 'fetcher has no agent-job' fau jobs fetcher
refuses "pair fetcher: no T3" 'no T3' fau pair fetcher
refuses "rstudio fetcher: no RStudio" 'no RStudio' fau rstudio fetcher
check "  ...and none of it read a token" bash -c '! grep -q "^OP: read" "$1"' _ "$OPLOG"
# rendering with the REAL docker compose
if docker compose version >/dev/null 2>&1; then
  sed -i "s|^LIBRARY_LINK_PREFIX=.*|LIBRARY_LINK_PREFIX=$PFX|" "$FCFG/project.conf"
  fau up fetcher >/dev/null 2>&1 || true
  FJ="$(faureal config fetcher --format json)"
  check "rendered fetcher: project 'fetcher', image spades-fetcher by digest, init, restart unless-stopped, hostname fetcher" \
    jq -e '.name == "fetcher" and (.services.agent.image|test("/spades-fetcher@sha256:[0-9a-f]{64}$")) and .services.agent.init == true and .services.agent.restart == "unless-stopped" and .services.agent.hostname == "fetcher"' <<<"$FJ"
  check "rendered fetcher: volumes = the 5 papers folders + _general (rw), profile + config (ro), the profile volume; nothing else" \
    bash -c 'diff <(jq -r ".services.agent.volumes[] | \"\(.type) \(.source) \(.target) \(.read_only // false)\"" <<<"$1" | sort) <(printf "%s\n" "bind $2/_general/papers /papers/_general false" "bind $2/alpha/downloads/papers /papers/alpha false" "bind $2/beta/downloads/papers /papers/beta false" "bind $2/gamma/downloads/papers /papers/gamma false" "bind $2/delta/downloads/papers /papers/delta false" "bind $2/epsilon/downloads/papers /papers/epsilon false" "bind $3/.generated/profile /etc/firewall/profile true" "bind $3/.generated/fetcher.conf /etc/fetcher/config true" "volume fetcher-profile /home/agent/.fetcher false" | sort)' _ "$FJ" "$FRDR" "$FCFG"
  check "rendered fetcher: the only named volume is fetcher-profile (not external, not per-project)" \
    jq -e '[.volumes[] | {name, external: (.external // false)}] == [{"name":"fetcher-profile","external":false}]' <<<"$FJ"
  check "rendered fetcher: seccomp profile from the config dir; NET_ADMIN + NET_RAW; no capability dropped" \
    bash -c 'jq -e --arg s "seccomp=$2/fetcher-seccomp.json" ".services.agent.security_opt == [\$s] and ((.services.agent.cap_add|sort) == [\"NET_ADMIN\",\"NET_RAW\"]) and (.services.agent.cap_drop == null)" <<<"$1"' _ "$FJ" "$(cd "$FCFG" && pwd -P)"
  check "rendered fetcher: no ports published (not even the base image's 3773/8787)" jq -e '(.services.agent.ports // []) == [] and (.services.agent.expose // []) == []' <<<"$FJ"
  check "rendered fetcher (viewer off): no view-password mount" bash -c '! grep -q view-password <<<"$1"' _ "$FJ"
  sed -i "s|^FETCH_VIEW_PORT=.*|FETCH_VIEW_PORT=6080|" "$FCFG/project.conf"
  FJV="$(faureal config fetcher --format json)"
  check "rendered fetcher (FETCH_VIEW_PORT=6080): exactly one port, 127.0.0.1:6080 -> 3773/tcp" \
    jq -e '[.services.agent.ports[] | {host_ip, published: (.published|tostring), target, protocol}] == [{"host_ip":"127.0.0.1","published":"6080","target":3773,"protocol":"tcp"}]' <<<"$FJV"
  check "rendered fetcher (FETCH_VIEW_PORT=6080): the password file bound read-only at /etc/fetcher/view-password; volumes otherwise unchanged" \
    bash -c 'jq -e --arg s "$2/.generated/view-password" "[.services.agent.volumes[] | select(.target == \"/etc/fetcher/view-password\") | {type, source, target, read_only, chp: (.bind.create_host_path // false)}] == [{\"type\":\"bind\",\"source\":\$s,\"target\":\"/etc/fetcher/view-password\",\"read_only\":true,\"chp\":false}]" <<<"$1" && [ "$(jq ".services.agent.volumes | length" <<<"$1")" = "$(( $(jq ".services.agent.volumes | length" <<<"$3") + 1 ))" ]' _ "$FJV" "$FCFG" "$FJ"
  check "rendered fetcher (FETCH_VIEW_PORT=6080): the password is not in the rendered config" bash -c '! grep -qF "$(cat "$2")" <<<"$1"' _ "$FJV" "$FCFG/.generated/view-password"
  sed -i "s|^FETCH_VIEW_PORT=.*|FETCH_VIEW_PORT=|" "$FCFG/project.conf"
  check "rendered fetcher: no environment at all (no secrets, no Claude settings, no T3)" jq -e '(.services.agent.environment // {}) == {}' <<<"$FJ"
  check "rendered fetcher: its own default network" jq -e '(.services.agent.networks | keys) == ["default"] and (.services.agent.network_mode == null)' <<<"$FJ"
  check "rendered fetcher: runs the fetcher entry point as uid 1000" jq -e '.services.agent.command == ["/usr/local/bin/fetcher-entrypoint"] and .services.agent.user == "1000:1000"' <<<"$FJ"
  check "rendered fetcher: no claude, codex, t3, GH_TOKEN or 1Password anywhere" bash -c '! grep -Eqi "claude|codex|t3|GH_TOKEN|op://|OP_SERVICE" <<<"$1"' _ "$FJ"
  check "rendered fetcher: the library prefix is not in the rendered config" bash -c '! grep -q uni-secret <<<"$1"' _ "$FJ"
  fcenv="$(faureal config fetcher --environment 2>&1 || true)"
  check "config fetcher --environment does not print the prefix either" bash -c '! grep -q uni-secret <<<"$1"' _ "$fcenv"
  FAMB=(LIBRARY_LINK_PREFIX=ambient-leak FETCH_PER_DAY=7)
  FJA="$(faureal config fetcher --format json 2>&1 || true)"
  FAMB=()
  check "rendered fetcher: ambient LIBRARY_LINK_PREFIX / FETCH_PER_DAY change nothing" \
    bash -c '! grep -q ambient-leak <<<"$1" && ! grep -q ambient-leak "$2" && ! grep -q "PER_DAY=7" "$2"' _ "$FJA" "$FCFG/.generated/fetcher.conf"
  cp "$T/fconf.bak" "$FCFG/project.conf"
else
  echo "SKIP: fetcher render checks (docker compose not available here; CI runs them)"
fi
cp "$T/fconf.bak" "$FCFG/project.conf"

# ---- update: agent-up update --all | <project>... (owner-run; moves projects to the image publish attested from main, via scripts/verify-image.sh)
# The launcher under test runs from a throwaway clone ($UC, on main) whose origin is a local bare repo ($UO), so verify-image.sh's
# `git fetch origin main` stays offline; stub gh and curl (tests/launcher/stubs) stand in for GitHub and ghcr.io.
UR="$T/upd-cfg"; mkdir -p "$UR"
OLD1=$(printf '1%.0s' $(seq 64))
GISD=$(printf 'c%.0s' $(seq 64)); BASED=$(printf 'b%.0s' $(seq 64))
GIMG=ghcr.io/allenlarocque/spades-gis; BIMG=ghcr.io/allenlarocque/spades-base
unset GH_NOAUTH GH_DOWN GH_RUNNING GH_ATTEST_DOWN GH_ATTEST_SAN GH_ATTEST_REF
cp "$ROOT/tests/launcher/stubs/gh" "$ROOT/tests/launcher/stubs/curl" "$T/bin/"
UO="$T/uorigin.git"; UW="$T/uwork"; UC="$T/uclone"
gu(){ git -C "$1" -c user.email=t@t -c user.name=t "${@:2}"; }
git init -q --bare -b main "$UO"; git init -q -b main "$UW"
mkdir -p "$UW/images/base"; cp -r "$ROOT/bin" "$ROOT/scripts" "$ROOT/project-template" "$UW/"; cp -r "$ROOT/images/base/agent-clis" "$UW/images/base/"
gu "$UW" add -A; gu "$UW" commit -q -m fixture; gu "$UW" remote add origin "$UO"; gu "$UW" push -q origin main
USHA="$(git -C "$UW" rev-parse HEAD)"
git clone -q "$UO" "$UC" 2>/dev/null
check "update fixture: the clone is on main at USHA, its own newest publish-path commit" \
  test "$(git -C "$UC" rev-parse --abbrev-ref HEAD) $(git -C "$UC" rev-parse HEAD) $(git -C "$UC" log -1 --format=%H -- scripts/build-publish.sh)" = "main $USHA $USHA"
AU="$UC/bin/agent-up"   # au/aun run the clone's launcher from here on
printf 'spades-gis latest sha256:%s\nspades-base latest sha256:%s\n' "$GISD" "$BASED" > "$T/reg"
uattest(){ # $@ source commits: a passing attestation line for spades-gis and spades-base per commit (run 77 attempt 1); none = empty
  : > "$T/attest"; local s
  for s in "$@"; do printf 'spades-gis sha256:%s %s %s %s 77 1\nspades-base sha256:%s %s %s %s 77 1\n' "$GISD" "$GIMG" "$GISD" "$s" "$BASED" "$BIMG" "$BASED" "$s" >> "$T/attest"; done; }
uattest "$USHA"; echo "77 1" > "$T/latest"
USTUB=(REG_TABLE="$T/reg" GH_ATTEST="$T/attest" GH_LATEST_RUN="$T/latest" GH_LOG="$T/gh.log" CURL_LOG="$T/curl.log")
uenv(){ AMBIENT=(AGENT_UP_BUSY_SAMPLE=0 AGENT_CONTAINERS_CONFIG="$UR" AGENT_UP_SKIP_GIT_CHECK=1 "${USTUB[@]}"); }
ucfg(){ echo "$UR/$1/compose.yaml"; }
uset(){ # $1 project, $2 image path, $3 digest hex: rewrite the compose image line
  sed -i -E "s|^( *image: *).*|\1$2@sha256:$3|" "$(ucfg "$1")"; }
uidle(){ printf '%s\n' "$BASEPS" | snap "$1-agent-1" 1; printf '%s\n' "$BASEPS" | snap "$1-agent-1" 2; }
ubusy(){ { printf '%s\n' "$BASEPS"; echo '  400   300  7300  60 R              /usr/local/lib/R/bin/exec/R --no-save --no-restore --no-echo --no-restore --file=x.R'; } | snap "$1-agent-1" 1
         { printf '%s\n' "$BASEPS"; echo '  400   300  7300  60 R              /usr/local/lib/R/bin/exec/R --no-save --no-restore --no-echo --no-restore --file=x.R'; } | snap "$1-agent-1" 2; }
uup(){ grep -cE "^ARGS: compose .* -p $1 up -d" "$DLOG" || true; }
# (ureset also forgets the high-water marks, so a test that varies the run id does not inherit an earlier test's mark)
ureset(){ for pn in "$@"; do uset "$pn" ghcr.io/allenlarocque/spades-gis "$OLD1"; uidle "$pn"; done; : > "$DLOG"; : > "$OPLOG"; rm -f "$UR/images.seen"; }
uenv
for pn in alpha beta; do
  mkdir -p "$T/upd-$pn"; au init "$T/upd-$pn" --name "$pn" >/dev/null
done
au init --profile research --image base >/dev/null
ureset alpha beta; uset research ghcr.io/allenlarocque/spades-base "$OLD1"; uidle research
rm -f "$T"/RUNNING*
uout="$(au update --all </dev/null 2>&1)" && rc=0 || rc=$?
check "update --all: exit 0 when all three updated" test "$rc" -eq 0
check "  ...the config root's images.seen holds the accepted run for each image looked up (77 1), mode 600" \
  test "$(sort "$UR/images.seen" | tr '\n' ' ')|$(stat -c %a "$UR/images.seen")" = "spades-base 77 1 spades-gis 77 1 |600"
check "  ...builders' compose digest rewritten" bash -c 'grep -qx "    image: ghcr.io/allenlarocque/spades-gis@sha256:$2" "$1/alpha/compose.yaml" && grep -qx "    image: ghcr.io/allenlarocque/spades-gis@sha256:$2" "$1/beta/compose.yaml"' _ "$UR" "$GISD"
check "  ...research digest rewritten (spades-base)" grep -qx "    image: ghcr.io/allenlarocque/spades-base@sha256:$BASED" "$(ucfg research)"
check "  ...compose.yaml keeps its mode (600)" test "$(stat -c %a "$(ucfg alpha)")" = 600
check "  ...an up call per project" test "$(uup alpha)$(uup beta)$(uup research)" = 111
check "  ...builder up got the token only in its environment (OPTOK: sat-alpha)" \
  bash -c 'grep -A2 -E "^ARGS: compose .* -p alpha up -d" "$1" | grep -qx "OPTOK: sat-alpha"' _ "$DLOG"
check "  ...and sat-beta for beta" bash -c 'grep -A2 -E "^ARGS: compose .* -p beta up -d" "$1" | grep -qx "OPTOK: sat-beta"' _ "$DLOG"
check "  ...research up got no token (<unset>)" bash -c 'grep -A2 -E "^ARGS: compose .* -p research up -d" "$1" | grep -qx "OPTOK: <unset>"' _ "$DLOG"
check "  ...the token never appears in a docker ARGS line" bash -c '! grep -E "^ARGS:.*sat-" "$1"' _ "$DLOG"
check "  ...nor in the update output" bash -c '! grep -q "sat-" <<<"$1"' _ "$uout"
check "  ...summary lists versions (t3 0.9.9)" grep -q "0.9.9" <<<"$uout"
check "  ...ends with the phone/desktop reminder" test "$(tail -n 1 <<<"$uout")" = "Now update the T3 apps on your phone and desktop (and turn their auto-update back off if an update turned it on)."
check "  ...no marker on the old containers: 'unknown' heading printed" \
  grep -qxF "Can't tell whether these need re-pairing (no protocol marker on the old container); if the app still connects, ignore:" <<<"$uout"
check "  ...lists the idle sessions of a project it restarts (IDLE: agent idle (claude))" grep -qxF "IDLE: agent idle (claude)" <<<"$uout"

# order: a startable project whose PROJECT_DIR is another clone of this repo goes last; research (empty PROJECT_DIR) does not
mkdir -p "$T/upd-zz"; au init "$T/upd-zz" --name aaa-self >/dev/null
sed -i "s|^PROJECT_DIR=.*|PROJECT_DIR=$SELFREPO|" "$UR/aaa-self/project.conf"
ureset alpha beta aaa-self research; uset research ghcr.io/allenlarocque/spades-base "$OLD1"
# (the clone's origin must name the GitHub repo for this, so for this one run it does; a fake ssh serves that URL from the local bare repo)
printf '#!/bin/sh\nfor a; do l=$a; done\ncase "$l" in "git-upload-pack "*) exec git upload-pack "%s" ;; esac\nexit 1\n' "$UO" > "$T/fakessh"; chmod +x "$T/fakessh"
git -C "$UC" remote set-url origin git@github.com:AllenLarocque/agent-containers.git
# (no system, global or XDG git config for this run: a user-level insteadOf rule must not send it to the real GitHub)
uout="$(cd "$UC" && unset XDG_CONFIG_HOME && AMBIENT+=(GIT_SSH_COMMAND="$T/fakessh" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null) && au update --all </dev/null 2>&1)" && rc=0 || rc=$?
git -C "$UC" remote set-url origin "$UO"
check "update --all: the project cloned from this repo runs last, and its up succeeds (research is not mistaken for it)" \
  test "$rc" -eq 0 -a "$(grep -oE '^agent-up: [a-z-]+: (updated|FAILED)' <<<"$uout" | awk '{print $2}' | tr '\n' ' ')" = "alpha: beta: research: aaa-self: "
rm -rf "$UR/aaa-self"

# already current / stopped
: > "$DLOG"
uset alpha ghcr.io/allenlarocque/spades-gis "$GISD"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: already-current project -> 'current', exit 0, no up" bash -c '[ "$1" -eq 0 ] && grep -q "current" <<<"$2" && [ "$3" -eq 0 ]' _ "$rc" "$uout" "$(uup alpha)"
check "  ...nothing to re-pair: 'No re-pairing needed.'" grep -qxF "No re-pairing needed." <<<"$uout"
check "  ...ends with the phone/desktop reminder" test "$(tail -n 1 <<<"$uout")" = "Now update the T3 apps on your phone and desktop (and turn their auto-update back off if an update turned it on)."
ureset alpha
echo 0 > "$T/RUNNING.alpha-agent-1"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: stopped project -> digest rewritten, 'updated, not started'" bash -c '[ "$1" -eq 0 ] && grep -q "updated, not started" <<<"$2" && grep -q "sha256:$3" "$4"' _ "$rc" "$uout" "$GISD" "$(ucfg alpha)"
check "  ...no up, and no token read" bash -c '[ "$(grep -c " up -d" "$1")" -eq 0 ] && ! grep -q "^OP: read" "$2"' _ "$DLOG" "$OPLOG"
check "  ...'updated, not started' still ends with the phone/desktop reminder" test "$(tail -n 1 <<<"$uout")" = "Now update the T3 apps on your phone and desktop (and turn their auto-update back off if an update turned it on)."
# compose current but the container is still on an old image (docker start revived it after "updated, not started")
GIMG=ghcr.io/allenlarocque/spades-gis; rm -f "$T/RUNNING.alpha-agent-1"
ureset alpha; uset alpha "$GIMG" "$GISD"; echo "$GIMG@sha256:$OLD1" > "$T/cimage.alpha-agent-1"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: compose current + running container on an old digest -> restarted, 'updated', exit 0" bash -c '[ "$1" -eq 0 ] && grep -q "alpha: updated" <<<"$2" && [ "$3" -eq 1 ]' _ "$rc" "$uout" "$(uup alpha)"
ureset alpha; uset alpha "$GIMG" "$GISD"; echo 0 > "$T/RUNNING.alpha-agent-1"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: compose current + stopped container on an old digest -> not started, hint to use agent-up up, no up" \
  bash -c '[ "$1" -eq 0 ] && grep -qF "on the old image, not started (compose is current; start with: agent-up up alpha, not docker start)" <<<"$2" && [ "$3" -eq 0 ]' _ "$rc" "$uout" "$(uup alpha)"
check "  ...last line is the WARNING: start it with agent-up up alpha (update would only repeat this)" \
  bash -c 'l="$(tail -n 1 <<<"$1")"; [[ $l == WARNING:* ]] && grep -qF "finish with: agent-up up alpha first." <<<"$l" && ! grep -qF "agent-up update" <<<"$l"' _ "$uout"
ureset alpha beta; uset alpha "$GIMG" "$GISD"; echo 0 > "$T/RUNNING.alpha-agent-1"; touch "$T/OPREAD_FAIL_beta"
uout="$(au update alpha beta </dev/null 2>&1)" && rc=0 || rc=$?
check "update: one to start, one to update again -> both named, each with its own command" \
  bash -c 'l="$(tail -n 1 <<<"$1")"; [ "$l" = "WARNING: still on the old image: alpha beta. Updating the T3 apps now may disconnect them; finish with: agent-up update beta; agent-up up alpha first." ]' _ "$uout"
rm -f "$T/OPREAD_FAIL_beta"
rm -f "$T/RUNNING.alpha-agent-1"
ureset alpha; uset alpha "$GIMG" "$GISD"; echo "$GIMG@sha256:$GISD" > "$T/cimage.alpha-agent-1"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: compose current + container on the new digest -> 'current', no up" bash -c '[ "$1" -eq 0 ] && grep -q "alpha: current" <<<"$2" && [ "$3" -eq 0 ]' _ "$rc" "$uout" "$(uup alpha)"
rm -f "$T"/cimage.*
ureset alpha; uset alpha "$GIMG" "$GISD"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: compose current + no container image known -> 'current', no up" bash -c '[ "$1" -eq 0 ] && grep -q "alpha: current" <<<"$2" && [ "$3" -eq 0 ]' _ "$rc" "$uout" "$(uup alpha)"
ureset alpha

# invalid project names (capitals): Docker Compose rejects them
mkdir -p "$UR/Bad_X"; cp "$UR/alpha/compose.yaml" "$UR/alpha/project.conf" "$UR/Bad_X/"; uset Bad_X "$GIMG" "$OLD1"
uout="$(au update --all </dev/null 2>&1)" && rc=0 || rc=$?
check "update --all: a capitalised config dir -> SKIP row naming the rename, exit non-zero, compose untouched" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "SKIP (invalid project name '"'"'Bad_X'"'"': rename it to '"'"'bad_x'"'"'" <<<"$2" && grep -q "sha256:$4" "$3"' _ "$rc" "$uout" "$(ucfg Bad_X)" "$OLD1"
check "  ...the WARNING says to rename it (not to update it again)" bash -c 'l="$(tail -n 1 <<<"$1")"; [[ $l == WARNING:* ]] && grep -qF "rename Bad_X (README: Renaming a project) first." <<<"$l" && ! grep -qF "agent-up update Bad_X" <<<"$l"' _ "$uout"
rm -rf "$UR/Bad_X"
mkdir -p "$UR/Name_X"
refuses "up Name_X: config dir with capitals -> says it is not a valid project name" "config dir '.*Name_X' is not a valid project name.*Rename it to 'name_x'" au up Name_X
refuses "up name_x (case-insensitive match of an invalid dir) -> same message" "is not a valid project name" au up name_x
refuses "status ../x (a path, not a name) -> the plain 'no config' message, never 'rename'" "no config for" au status ../upd-cfg
rm -rf "$UR/Name_X"
# rewrite_digest: only the image line the digest was read from changes
ureset alpha; printf '  sidecar:\n    image: ghcr.io/allenlarocque/spades-gis@sha256:%s\n' "$OLD1" >> "$(ucfg alpha)"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: only the first pinned image: line is rewritten (a later one keeps its digest)" \
  bash -c '[ "$(grep -c "@sha256:$2" "$1")" -eq 1 ] && [ "$(grep -c "@sha256:$3" "$1")" -eq 1 ] && [ "$(tail -n 1 "$1")" = "    image: ghcr.io/allenlarocque/spades-gis@sha256:$3" ]' _ "$(ucfg alpha)" "$GISD" "$OLD1"
sed -i '/^  sidecar:$/,$d' "$(ucfg alpha)"
rm -f "$T/RUNNING.alpha-agent-1"

# busy: skip on EOF, restart on 'r', quit on 'q'
ureset alpha beta; ubusy alpha
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: busy project with EOF on stdin -> skipped, exit 0" bash -c '[ "$1" -eq 0 ] && grep -q "BUSY: Rscript" <<<"$2" && grep -q "skipped" <<<"$2"' _ "$rc" "$uout"
check "  ...last line warns: still on the old image, finish with agent-up update alpha first" \
  bash -c 'l="$(tail -n 1 <<<"$1")"; [[ $l == WARNING:* ]] && grep -qF "alpha" <<<"$l" && grep -qF "still on the old image" <<<"$l" && grep -qF "may disconnect" <<<"$l" && grep -qF "agent-up update alpha" <<<"$l"' _ "$uout"
check "  ...and no 'Now update the T3 apps' line" bash -c '! grep -qF "Now update the T3 apps" <<<"$1"' _ "$uout"
check "  ...compose unchanged, no up" bash -c 'grep -q "sha256:$2" "$1" && [ "$3" -eq 0 ]' _ "$(ucfg alpha)" "$OLD1" "$(uup alpha)"
uout="$(printf 'r\n' | au update alpha 2>&1)" && rc=0 || rc=$?
check "update: busy project, answer r -> restarted (digest rewritten, up called)" bash -c '[ "$1" -eq 0 ] && grep -q "sha256:$2" "$3" && [ "$4" -eq 1 ]' _ "$rc" "$GISD" "$(ucfg alpha)" "$(uup alpha)"
ureset alpha beta; ubusy alpha
uout="$(printf 'q\n' | au update alpha beta 2>&1)" && rc=0 || rc=$?
check "update: answer q stops the run (beta untouched), summary still printed" bash -c '[ "$1" -eq 0 ] && grep -q "sha256:$2" "$3" && grep -q "^project" <<<"$4"' _ "$rc" "$OLD1" "$(ucfg beta)" "$uout"

# token unreadable / up failure
touch "$T/OPREAD_FAIL_alpha"; ureset alpha beta
uout="$(au update alpha beta </dev/null 2>&1)" && rc=0 || rc=$?
check "update: token unreadable -> NOT UPDATED, exit non-zero" bash -c '[ "$1" -ne 0 ] && grep -qF "NOT UPDATED (could not read op://Personal/agent-alpha service account/credential; run: agent-up up alpha)" <<<"$2"' _ "$rc" "$uout"
check "  ...the warning names only the project left behind (alpha, not beta)" \
  bash -c 'l="$(tail -n 1 <<<"$1")"; [[ $l == WARNING:* ]] && grep -qF "agent-up update alpha" <<<"$l" && ! grep -qF "beta" <<<"$l"' _ "$uout"
check "  ...compose unchanged, no up for it; the other project updated" bash -c 'grep -q "sha256:$2" "$1" && [ "$3" -eq 0 ] && grep -q "sha256:$4" "$5" && [ "$6" -eq 1 ]' _ "$(ucfg alpha)" "$OLD1" "$(uup alpha)" "$GISD" "$(ucfg beta)" "$(uup beta)"
rm -f "$T/OPREAD_FAIL_alpha"
touch "$T/UPFAIL.alpha"; ureset alpha beta
uout="$(au update alpha beta </dev/null 2>&1)" && rc=0 || rc=$?
check "update: a failing up -> FAILED, exit non-zero" bash -c '[ "$1" -ne 0 ] && grep -qF "FAILED (compose already on the new digest; fix, then: agent-up up alpha; logs: docker logs alpha-agent-1)" <<<"$2"' _ "$rc" "$uout"
check "  ...the later project is still updated" bash -c 'grep -q "sha256:$2" "$1"' _ "$(ucfg beta)" "$GISD"
rm -f "$T/UPFAIL.alpha"
# a broken shared Google Drive key: every builder is NOT UPDATED (compose untouched, no up), research still updates
mkdir -p "$UR/.shared"; printf '%s\n' "$GDKEY" > "$UR/.shared/google-drive-sa.json"; chmod 644 "$UR/.shared/google-drive-sa.json"
ureset alpha beta; uset research ghcr.io/allenlarocque/spades-base "$OLD1"; uidle research
uout="$(au update alpha beta research </dev/null 2>&1)" && rc=0 || rc=$?
check "update: broken shared Google Drive key -> NOT UPDATED (Google Drive key: ...), exit non-zero" \
  bash -c '[ "$1" -ne 0 ] && grep -qE "agent-up: alpha: NOT UPDATED \(Google Drive key: .*chmod 600" <<<"$2" && grep -qE "agent-up: beta: NOT UPDATED \(Google Drive key: " <<<"$2"' _ "$rc" "$uout"
check "  ...builders' compose image lines unchanged, no up for them" \
  bash -c 'grep -qx "    image: ghcr.io/allenlarocque/spades-gis@sha256:$3" "$1" && grep -qx "    image: ghcr.io/allenlarocque/spades-gis@sha256:$3" "$2" && [ "$4$5" = 00 ]' _ "$(ucfg alpha)" "$(ucfg beta)" "$OLD1" "$(uup alpha)" "$(uup beta)"
check "  ...no token read for them" bash -c '! grep -q "^OP: read" "$1"' _ "$OPLOG"
check "  ...research (no key) still updated" bash -c 'grep -q "sha256:$2" "$1" && [ "$3" -eq 1 ]' _ "$(ucfg research)" "$BASED" "$(uup research)"
check "  ...never the key's content" bash -c '! grep -q FAKE <<<"$1"' _ "$uout"
rm -rf "$UR/.shared"; ureset alpha beta

# re-pair markers: unknown (old empty, new 2), yes (1 -> 2), no (2 -> 2)
ureset alpha beta; rm -f "$T"/proto.* "$T/pair.count"; echo 2 > "$T/proto.alpha-agent-1.new"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: old container without marker, new with 2 -> 'unknown' heading and pairing code" bash -c 'grep -qF "Can'"'"'t tell whether these need re-pairing" <<<"$1" && grep -qF "pairing code: fakeTok_123" <<<"$1"' _ "$uout"
ureset alpha beta; rm -f "$T"/proto.* "$T/pair.count"
echo 1 > "$T/proto.alpha-agent-1"; echo 2 > "$T/proto.alpha-agent-1.new"; echo 2 > "$T/proto.beta-agent-1"; echo 2 > "$T/proto.beta-agent-1.new"
uout="$(au update alpha beta </dev/null 2>&1)" && rc=0 || rc=$?
check "update: marker 1 -> 2 pairs alpha ('yes'); 2 -> 2 does not pair beta" bash -c 'grep -qF "T3 Code for '"'"'alpha'"'"'" <<<"$1" && ! grep -qF "T3 Code for '"'"'beta'"'"'" <<<"$1" && [ "$(grep -c "agent-t3 pair" "$2")" -eq 1 ]' _ "$uout" "$DLOG"
check "  ...no 'Can't tell' heading when nothing is unknown" bash -c '! grep -qF "Can'"'"'t tell" <<<"$1"' _ "$uout"
rm -f "$T"/proto.* "$T/pair.count"

# versions: the CLIs install at container start; poll (bounded by AGENT_UP_PAIR_WAIT), then say "installing"
mkdir -p "$T/fastsleep"; printf '#!/bin/sh\nexit 0\n' > "$T/fastsleep/sleep"; chmod +x "$T/fastsleep/sleep"
uenv; AMBIENT+=(AGENT_UP_PAIR_WAIT=10 PATH="$T/fastsleep:$T/dstub:$T/bin:$PATH")
ureset alpha; echo 2 > "$T/CLI_FAILS"; rm -f "$T/cli.count"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: CLIs missing right after up, present after a wait -> real versions in the summary" \
  bash -c '[ "$1" -eq 0 ] && grep -qF "Claude Code: 9.9.9" <<<"$2" && grep -qF "Codex: codex-cli 8.8.8" <<<"$2" && ! grep -qE "MISSING|installing" <<<"$2" && [ "$(grep -c " claude --version" "$3")" -ge 3 ]' _ "$rc" "$uout" "$DLOG"
ureset alpha; echo 100000 > "$T/CLI_FAILS"; rm -f "$T/cli.count"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: CLIs still missing when the wait expires -> 'installing (check later: agent-up status alpha)', never MISSING" \
  bash -c '[ "$1" -eq 0 ] && grep -qF "Claude Code: installing (check later: agent-up status alpha)" <<<"$2" && grep -qF "Codex: installing (check later: agent-up status alpha)" <<<"$2" && ! grep -qF "MISSING" <<<"$2"' _ "$rc" "$uout"
rm -f "$T/CLI_FAILS" "$T/cli.count"; uenv

# an image this repo does not publish: never looked up
ureset alpha; uset alpha ghcr.io/x/custom "$OLD1"; cp "$(ucfg alpha)" "$T/alpha.compose.before"; : > "$T/curl.log"; : > "$T/gh.log"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: image outside ghcr.io/allenlarocque/spades-* -> SKIP (image ghcr.io/x/custom is not published by this repo), non-zero, file unchanged" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "SKIP (image ghcr.io/x/custom is not published by this repo)" <<<"$2" && cmp -s "$3" "$4" && [ "$5" -eq 0 ]' _ "$rc" "$uout" "$(ucfg alpha)" "$T/alpha.compose.before" "$(uup alpha)"
check "  ...never looked up (no registry or attestation call for it)" bash -c '! grep -q custom "$1" && ! grep -q "attestation" "$2"' _ "$T/curl.log" "$T/gh.log"
refuses "update: unknown project" 'no config for' au update nosuch

# verification failures: that project's row is NOT UPDATED (<why>), compose untouched, no up; the others still update; non-zero; never a prompt
NOTMAIN="the image 'latest' points to was NOT built by publish on main; do not use it."
ufail(){ # $@ update args: reset alpha, beta, research to old digests, run update with stdin from /dev/null (uout, rc), keep compose copies
  ureset alpha beta; uset research "$BIMG" "$OLD1"; uidle research; : > "$T/curl.log"; : > "$T/gh.log"
  for pn in alpha beta research; do cp "$(ucfg "$pn")" "$T/$pn.compose.before"; done
  uout="$(au update "$@" </dev/null 2>&1)" && rc=0 || rc=$?; }
untouched(){ local pn; for pn in "$@"; do cmp -s "$(ucfg "$pn")" "$T/$pn.compose.before" && [ "$(uup "$pn")" -eq 0 ] || return 1; done; }
noprompt(){ ! grep -qF "[c]ontinue" <<<"$uout" && ! grep -qF "[q]uit" <<<"$uout"; }
unchanged_quiet(){ untouched "$@" && noprompt; }
grep -v '^spades-gis ' "$T/attest" > "$T/attest.nogis"; cp "$T/attest" "$T/attest.good"; cp "$T/attest.nogis" "$T/attest"
ufail --all
check "update: spades-gis not attested -> alpha and beta NOT UPDATED (NOT built by publish on main), exit non-zero" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "agent-up: alpha: NOT UPDATED ($2" <<<"$3" && grep -qF "agent-up: beta: NOT UPDATED ($2" <<<"$3"' _ "$rc" "$NOTMAIN" "$uout"
check "  ...research (spades-base, attested) still updated" bash -c 'grep -q "agent-up: research: updated" <<<"$1" && grep -q "sha256:$2" "$3" && [ "$4" -eq 1 ]' _ "$uout" "$BASED" "$(ucfg research)" "$(uup research)"
check "  ...alpha and beta: compose unchanged, no up" untouched alpha beta
check "  ...no prompt ([c]ontinue / [q]uit) and it returned with stdin at EOF" noprompt
check "  ...the WARNING names alpha and beta to update again" bash -c 'l="$(tail -n 1 <<<"$1")"; [[ $l == WARNING:* ]] && grep -qF "agent-up update alpha beta" <<<"$l"' _ "$uout"
check "update: each image is looked up once per run (two spades-gis projects, one registry lookup)" \
  test "$(grep -c '^spades-gis latest$' "$T/curl.log") $(grep -c 'attestation verify oci://ghcr.io/allenlarocque/spades-gis@' "$T/gh.log")" = "1 1"
cp "$T/attest.good" "$T/attest"
ufail --all
check "update: each image is looked up once per run when it passes too" test "$(grep -c '^spades-gis latest$' "$T/curl.log")" -eq 1 -a "$rc" -eq 0
: > "$T/attest"
ufail alpha
check "update: AGENT_UP_SKIP_GIT_CHECK=1 (set here) does not skip verification: no attestation -> NOT UPDATED, unchanged, no prompt" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "agent-up: alpha: NOT UPDATED ($2" <<<"$3"' _ "$rc" "$NOTMAIN" "$uout"
check "  ...compose unchanged, no up, no prompt" unchanged_quiet alpha
cp "$T/attest.good" "$T/attest"
echo "78 1" > "$T/latest"
ufail --all
check "update: latest is not the newest publish run -> every row NOT UPDATED (... points at an older build ...), non-zero" \
  bash -c '[ "$1" -ne 0 ] && [ "$(grep "^agent-up: " <<<"$2" | grep -cF "NOT UPDATED ('"'"'latest'"'"' points at an older build; run publish on main to restore it.")" -eq 3 ]' _ "$rc" "$uout"
check "  ...nothing changed, no prompt" unchanged_quiet alpha beta research
echo "77 1" > "$T/latest"
# rollback: a first update accepts run 77; then the run list and latest are made to name an older attested build (run 70) -> refused
ufail --all
check "update: run 77 accepted -> exit 0, images.seen at 77 1" test "$rc" -eq 0 -a "$(grep -c ' 77 1$' "$UR/images.seen")" -eq 2
for pn in alpha beta; do uset "$pn" "$GIMG" "$OLD1"; uidle "$pn"; done; uset research "$BIMG" "$OLD1"; uidle research; : > "$DLOG"
for pn in alpha beta research; do cp "$(ucfg "$pn")" "$T/$pn.compose.before"; done; cp "$UR/images.seen" "$T/seen.before" 2>/dev/null || : > "$T/seen.before"
sed 's/ 77 1$/ 70 1/' "$T/attest.good" > "$T/attest"; echo "70 1" > "$T/latest"
uout="$(au update --all </dev/null 2>&1)" && rc=0 || rc=$?
check "update: latest and the newest run both name a build older than this host accepted -> every row NOT UPDATED (... points at an older build ...), non-zero" \
  bash -c '[ "$1" -ne 0 ] && [ "$(grep "^agent-up: " <<<"$2" | grep -F "NOT UPDATED (" | grep -cF "points at an older build than one this host has already accepted")" -eq 3 ]' _ "$rc" "$uout"
check "  ...images.seen unchanged" bash -c 'cmp -s "$1" "$2"' _ "$UR/images.seen" "$T/seen.before"
check "  ...compose files unchanged, no up" unchanged_quiet alpha beta research
cp "$T/attest.good" "$T/attest"; echo "77 1" > "$T/latest"
export GH_NOAUTH=1; ufail --all; unset GH_NOAUTH
check "update: gh not logged in -> every row NOT UPDATED (... run 'gh auth login' on the host), non-zero" \
  bash -c '[ "$1" -ne 0 ] && [ "$(grep "^agent-up: " <<<"$2" | grep -cF "NOT UPDATED (gh is missing or not logged in; run '"'"'gh auth login'"'"' on the host)")" -eq 3 ]' _ "$rc" "$uout"
check "  ...nothing changed, no prompt" unchanged_quiet alpha beta research
# stale: a newer image change lands on origin/main (published images not built from it yet)
mkdir -p "$UW/images/gis"; echo change >> "$UW/images/gis/x"; gu "$UW" add -A; gu "$UW" commit -q -m "image change"; gu "$UW" push -q origin main
ufail --all
check "update: images for the newest main not published yet -> every row NOT UPDATED (... not published yet ...), non-zero" \
  bash -c '[ "$1" -ne 0 ] && [ "$(grep "^agent-up: " <<<"$2" | grep -cF "NOT UPDATED (images for the newest main are not published yet; see ")" -eq 3 ]' _ "$rc" "$uout"
check "  ...nothing changed, no prompt" unchanged_quiet alpha beta research
export GH_RUNNING=1; ufail alpha; unset GH_RUNNING
check "update: stale while a publish run is in progress -> the row says so" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "agent-up: alpha: NOT UPDATED (images for the newest main are not published yet (a publish run is in progress); see " <<<"$2"' _ "$rc" "$uout"
check "  ...nothing changed, no prompt" unchanged_quiet alpha
gu "$UW" reset -q --hard "$USHA"; gu "$UW" push -q -f origin main   # origin/main back at USHA
ureset alpha beta; uset research "$BIMG" "$OLD1"

# first pin: an image line that still holds the template placeholder (a hand-run init) gets its first digest, through the same verification
for ph in REPLACE_WITH_DIGEST REPLACE_WITH_DIGEST_FROM_digests.md; do
  ureset alpha; uset alpha "$GIMG" "$ph"; : > "$T/curl.log"; : > "$T/gh.log"
  uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
  check "update: placeholder @sha256:$ph -> pinned to latest's verified digest, 'updated, not started', exit 0" \
    bash -c '[ "$1" -eq 0 ] && grep -qxF "agent-up: alpha: updated, not started (start with: agent-up up alpha)" <<<"$2" && grep -qx "    image: $3@sha256:$4" "$5" && ! grep -q REPLACE_WITH "$5"' _ "$rc" "$uout" "$GIMG" "$GISD" "$(ucfg alpha)"
  check "  ...never started (no up, though the docker stub reports a running container), no token read" \
    bash -c '[ "$1" -eq 0 ] && ! grep -q "^OP: read" "$2"' _ "$(uup alpha)" "$OPLOG"
  check "  ...through the verification (one registry lookup, one attestation verify for spades-gis)" \
    test "$(grep -c '^spades-gis latest$' "$T/curl.log") $(grep -c 'attestation verify oci://ghcr.io/allenlarocque/spades-gis@' "$T/gh.log")" = "1 1"
done
ureset alpha; uset alpha "$GIMG" REPLACE_WITH_DIGEST; cp "$(ucfg alpha)" "$T/alpha.compose.before"; : > "$T/attest"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: placeholder + no attestation -> NOT UPDATED (NOT built by publish on main), exit non-zero" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "agent-up: alpha: NOT UPDATED ($2" <<<"$3"' _ "$rc" "$NOTMAIN" "$uout"
check "  ...compose.yaml unchanged (still the placeholder), no up, no prompt" \
  bash -c 'cmp -s "$1" "$2" && grep -qx "    image: $3@sha256:REPLACE_WITH_DIGEST" "$1" && [ "$4" -eq 0 ] && ! grep -qF "[c]ontinue" <<<"$5"' _ "$(ucfg alpha)" "$T/alpha.compose.before" "$GIMG" "$(uup alpha)" "$uout"
cp "$T/attest.good" "$T/attest"
ureset alpha; uset alpha ghcr.io/x/custom REPLACE_WITH_DIGEST; cp "$(ucfg alpha)" "$T/alpha.compose.before"; : > "$T/curl.log"; : > "$T/gh.log"
uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
check "update: placeholder on an image this repo does not publish -> SKIP (not published by this repo), non-zero, file unchanged" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "agent-up: alpha: SKIP (image ghcr.io/x/custom is not published by this repo)" <<<"$2" && cmp -s "$3" "$4"' _ "$rc" "$uout" "$(ucfg alpha)" "$T/alpha.compose.before"
check "  ...never looked up" bash -c '[ ! -s "$1" ] && ! grep -q attestation "$2"' _ "$T/curl.log" "$T/gh.log"
for shape in "$GIMG@sha256:REPLACE_ME" "$GIMG:latest" "$GIMG"; do
  ureset alpha; sed -i -E "s|^( *image: *).*|\1$shape|" "$(ucfg alpha)"; cp "$(ucfg alpha)" "$T/alpha.compose.before"; : > "$T/curl.log"
  uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
  check "update: image line '$shape' (neither a digest nor a placeholder) -> SKIP (no pinned image: line), unchanged, no lookup" \
    bash -c '[ "$1" -ne 0 ] && grep -qF "agent-up: alpha: SKIP (no pinned image: line in compose.yaml)" <<<"$2" && cmp -s "$3" "$4" && [ ! -s "$5" ]' _ "$rc" "$uout" "$(ucfg alpha)" "$T/alpha.compose.before" "$T/curl.log"
done
ureset alpha beta; uset alpha "$GIMG" REPLACE_WITH_DIGEST; uset research "$BIMG" "$OLD1"; uidle research; : > "$T/curl.log"; : > "$T/gh.log"
uout="$(au update --all </dev/null 2>&1)" && rc=0 || rc=$?
check "update --all: a placeholder project and a pinned one -> both handled, exit 0" \
  bash -c '[ "$1" -eq 0 ] && grep -qxF "agent-up: alpha: updated, not started (start with: agent-up up alpha)" <<<"$2" && grep -qxF "agent-up: beta: updated" <<<"$2" && grep -qx "    image: $3@sha256:$4" "$5" && grep -qx "    image: $3@sha256:$4" "$6"' _ "$rc" "$uout" "$GIMG" "$GISD" "$(ucfg alpha)" "$(ucfg beta)"
check "  ...only the pinned (running) one restarted" test "$(uup alpha)$(uup beta)" = 01
check "  ...one lookup per image name (spades-gis once for both)" \
  test "$(grep -c '^spades-gis latest$' "$T/curl.log") $(grep -c 'attestation verify oci://ghcr.io/allenlarocque/spades-gis@' "$T/gh.log")" = "1 1"
if [ "$(id -u)" -ne 0 ]; then
  ureset alpha; uset alpha "$GIMG" REPLACE_WITH_DIGEST; cp "$(ucfg alpha)" "$T/alpha.compose.before"; chmod 500 "$UR/alpha"
  uout="$(au update alpha </dev/null 2>&1)" && rc=0 || rc=$?
  chmod 700 "$UR/alpha"
  check "update: the digest cannot be written into compose.yaml -> NOT UPDATED (says so), non-zero, file unchanged, no up" \
    bash -c '[ "$1" -ne 0 ] && grep -qF "agent-up: alpha: NOT UPDATED (could not write the digest into " <<<"$2" && cmp -s "$3" "$4" && [ "$5" -eq 0 ]' _ "$rc" "$uout" "$(ucfg alpha)" "$T/alpha.compose.before" "$(uup alpha)"
fi
ureset alpha beta; uset research "$BIMG" "$OLD1"
refuses "update: no arguments prints usage" 'usage:' au update

# the fetcher: pinned through the same verification (image_digest, the stubbed registry gains spades-fetcher); a running one is
# restarted without a busy scan (no agent or R runs there; a restart re-queues the paper in flight), without 1Password, and gets
# no T3 version lines or re-pairing
FETD=$(printf 'f%.0s' $(seq 64)); FIMG=ghcr.io/allenlarocque/spades-fetcher
au init --profile fetcher >/dev/null
echo "spades-fetcher latest sha256:$FETD" >> "$T/reg"
printf 'spades-fetcher sha256:%s %s %s %s 77 1\n' "$FETD" "$FIMG" "$FETD" "$USHA" >> "$T/attest"
ureset alpha; : > "$T/curl.log"; : > "$T/gh.log"
uout="$(au update fetcher </dev/null 2>&1)" && rc=0 || rc=$?
check "update fetcher: the placeholder is pinned through image_digest (one registry lookup + one attestation verify for spades-fetcher)" \
  bash -c '[ "$1" -eq 0 ] && grep -qxF "agent-up: fetcher: updated, not started (start with: agent-up up fetcher)" <<<"$2" && grep -qx "    image: $3@sha256:$4" "$5" && [ "$(grep -c "^spades-fetcher latest$" "$6") $(grep -c "attestation verify oci://ghcr.io/allenlarocque/spades-fetcher@" "$7")" = "1 1" ]' _ "$rc" "$uout" "$FIMG" "$FETD" "$(ucfg fetcher)" "$T/curl.log" "$T/gh.log"
check "  ...no 1Password at all (no whoami, signin or read)" bash -c '! grep -qE "^OP: (whoami|signin|read)" "$1"' _ "$OPLOG"
uset fetcher "$FIMG" "$OLD1"; : > "$DLOG"; : > "$OPLOG"; rm -f "$UR/images.seen" "$T/pair.count"
uout="$(au update fetcher </dev/null 2>&1)" && rc=0 || rc=$?
check "update fetcher (running, older digest): pinned and restarted -> 'updated', exit 0" \
  bash -c '[ "$1" -eq 0 ] && grep -qxF "agent-up: fetcher: updated" <<<"$2" && grep -qx "    image: $3@sha256:$4" "$5" && [ "$6" -eq 1 ]' _ "$rc" "$uout" "$FIMG" "$FETD" "$(ucfg fetcher)" "$(uup fetcher)"
check "  ...no busy scan inside it (no ps), no prompt" bash -c '! grep -q "^ARGS: exec fetcher-agent-1 ps" "$1" && ! grep -qF "[s]kip" <<<"$2"' _ "$DLOG" "$uout"
check "  ...no 1Password, and its up got no token" \
  bash -c '! grep -qE "^OP: (whoami|signin|read)" "$1" && grep -A2 -E "^ARGS: compose .* -p fetcher up -d" "$2" | grep -qx "OPTOK: <unset>"' _ "$OPLOG" "$DLOG"
check "  ...no agent CLI versions, no re-pairing (row: updated - -)" \
  bash -c 'grep -Eq "^fetcher +updated +- +-$" <<<"$1" && [ ! -e "$2" ] && grep -qxF "No re-pairing needed." <<<"$1"' _ "$uout" "$T/pair.count"
ureset alpha beta; uset research "$BIMG" "$OLD1"; uidle research; uset fetcher "$FIMG" "$OLD1"
uout="$(au update --all </dev/null 2>&1)" && rc=0 || rc=$?
check "update --all includes the fetcher (restarted with the others)" \
  bash -c '[ "$1" -eq 0 ] && grep -qxF "agent-up: fetcher: updated" <<<"$2" && [ "$3" -eq 1 ]' _ "$rc" "$uout" "$(uup fetcher)"
rm -rf "$UR/fetcher"; cp "$T/attest.good" "$T/attest"; ureset alpha beta; uset research "$BIMG" "$OLD1"


# ---- 1Password sign-in check: update checks `op whoami` first (builder projects only), signs in at a terminal
auline(){ printf '%q ' env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/dstub:$T/bin:$PATH" "${AMBIENT[@]}" "$AU" "$@"; }
with_tty(){ script -qec "$(auline "$@")" /dev/null; }   # runs agent-up with a terminal on stdin
ureset alpha beta; touch "$T/OP_SIGNED_OUT"; cp "$(ucfg alpha)" "$T/a.before"
refuses "update: signed out, no terminal -> dies with the sign-in message" \
  'not signed in\. Sign in first: eval "\$\(op signin\)"' aun update --all
check "  ...before anything else: no op read, no compose up, compose.yaml untouched" \
  bash -c '! grep -q "^OP: read" "$1" && [ "$2" -eq 0 ] && cmp -s "$3" "$4"' _ "$OPLOG" "$(uup alpha)" "$(ucfg alpha)" "$T/a.before"
check "  ...op whoami was the first op call" bash -c '[ "$(head -n1 "$1")" = "OP: whoami" ]' _ "$OPLOG"

ureset alpha; touch "$T/OP_SIGNED_OUT"
check "update: signed out at a terminal -> signs in and updates" \
  bash -c 'o=$(script -qec "$1" /dev/null) && grep -q "1Password: not signed in. Signing in:" <<<"$o" && grep -q "^OP: signin" "$2" && [ "$(grep -cE "up -d" "$3")" -ge 1 ]' _ "$(auline update alpha)" "$OPLOG" "$DLOG"

ureset alpha; touch "$T/OP_SIGNED_OUT" "$T/OP_SIGNIN_FAIL"
refuses "update: sign-in fails at a terminal -> dies, nothing changed" 'not signed in' with_tty update alpha
check "  ...no compose up" bash -c '[ "$1" -eq 0 ]' _ "$(uup alpha)"
rm -f "$T/OP_SIGNIN_FAIL"; touch "$T/OP_SIGNIN_NOOP"; : > "$OPLOG"
refuses "update: sign-in exits 0 but still signed out -> dies, no loop" 'not signed in' with_tty update alpha
check "  ...exactly one signin attempt" bash -c '[ "$(grep -c "^OP: signin" "$1")" -eq 1 ]' _ "$OPLOG"
rm -f "$T"/OP_SIGN* "$T/OP_NEEDS_SESSION"

ureset alpha
check "update: signed in -> silent (no 1Password line in the output)" bash -c '! grep -q "1Password" <<<"$1"' _ "$(aun update alpha 2>&1)"

uset research ghcr.io/allenlarocque/spades-base "$OLD1"; uidle research; : > "$OPLOG"; touch "$T/OP_SIGNED_OUT"
rout="$(aun update research 2>&1)" && rc=0 || rc=$?
check "update research only: signed out is fine, op never called" \
  bash -c '[ "$1" -eq 0 ] && [ ! -s "$2" ] && grep -q "research" <<<"$3"' _ "$rc" "$OPLOG" "$rout"
mkdir -p "$T/pq/research" "$T/pq/lib"; au init --profile processor >/dev/null; sed -i "s|^RESEARCH_DIR=.*|RESEARCH_DIR=$T/pq/research|; s|^PAPER_LIBRARY_DIR=.*|PAPER_LIBRARY_DIR=$T/pq/lib|" "$UR/paper_processor/project.conf"
uset paper_processor ghcr.io/allenlarocque/spades-base "$OLD1"; uidle paper_processor; : > "$OPLOG"; : > "$DLOG"
rout="$(aun update paper_processor 2>&1)" && rc=0 || rc=$?
check "update paper_processor: signed out is fine, pinned and restarted, op never called" \
  bash -c '[ "$1" -eq 0 ] && [ ! -s "$2" ] && grep -q "paper_processor: updated" <<<"$3" && grep -q "sha256:$4" "$5" && grep -q "^ARGS: compose .* -p paper_processor up -d" "$6"' _ "$rc" "$OPLOG" "$rout" "$BASED" "$(ucfg paper_processor)" "$DLOG"
rm -rf "$UR/paper_processor"
rm -f "$T/OP_SIGNED_OUT" "$T/OP_NEEDS_SESSION"

# op not installed: a PATH of symlinks to the system tools, without the op stub (skipped if op is still found)
mkdir -p "$T/nop"; for t in $(ls /usr/bin /bin 2>/dev/null | sort -u); do [ "$t" = op ] || ln -sf "$(command -v "$t")" "$T/nop/$t" 2>/dev/null || true; done
if PATH="$T/dstub:$T/nop" command -v op >/dev/null 2>&1; then echo "OK:   (skipped: op is installed system-wide)"
else
  ureset alpha
  refuses "update: op not installed -> dies naming op" '1Password CLI \(op\) not found' \
    env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/dstub:$T/nop" "${AMBIENT[@]}" "$AU" update alpha
fi
rm -rf "$T/nop"

# the git guard (AGENT_UP_SKIP_GIT_CHECK is not set below): a clone not on main is refused
GC="$T/gitclone"; mkdir -p "$GC/bin"; cp "$AU" "$GC/bin/agent-up"; cp -r "$ROOT/scripts" "$ROOT/project-template" "$GC/"
git -C "$GC" init -q -b side; git -C "$GC" -c user.email=t@t -c user.name=t commit -q --allow-empty -m x
refuses "update: refuses when the clone is not on main" "is not on main: the launcher and the images must match" \
  env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" OPLOG="$OPLOG" PATH="$T/dstub:$T/bin:$PATH" AGENT_CONTAINERS_CONFIG="$UR" "${USTUB[@]}" "$GC/bin/agent-up" update --all
# the fetch never prompts for credentials (GIT_TERMINAL_PROMPT=0); a failing fetch warns, and then there is no verified digest:
# every row is NOT UPDATED (verify-image.sh's own fetch fails too), even a project whose compose already has latest's digest
git -C "$GC" branch -q -m side main
REALGIT="$(command -v git)"; mkdir -p "$T/gitstub"
printf '#!/bin/sh\ncase " $* " in *" fetch "*) echo "GTP=${GIT_TERMINAL_PROMPT-<unset>}" >> "%s"; exit 128 ;; esac\nexec "%s" "$@"\n' "$T/git.log" "$REALGIT" > "$T/gitstub/git"; chmod +x "$T/gitstub/git"
ureset alpha beta; uset alpha "$GIMG" "$GISD"; for pn in alpha beta; do cp "$(ucfg "$pn")" "$T/$pn.compose.before"; done; rm -f "$T/git.log"
uout="$(env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/gitstub:$T/dstub:$T/bin:$PATH" AGENT_UP_BUSY_SAMPLE=0 AGENT_CONTAINERS_CONFIG="$UR" "${USTUB[@]}" "$GC/bin/agent-up" update alpha beta </dev/null 2>&1)" && rc=0 || rc=$?
check "update: git fetch runs with GIT_TERMINAL_PROMPT=0; its failure warns, then every row is NOT UPDATED (could not bring origin/main up to date), non-zero" \
  bash -c 'grep -qx "GTP=0" "$1" && grep -qF "WARNING: could not fetch origin main" <<<"$2" && [ "$3" -ne 0 ] && grep -qF "agent-up: alpha: NOT UPDATED (could not bring origin/main up to date" <<<"$2" && grep -qF "agent-up: beta: NOT UPDATED (could not bring origin/main up to date" <<<"$2"' _ "$T/git.log" "$uout" "$rc"
check "  ...nothing changed (compose untouched, no up), no prompt" unchanged_quiet alpha beta

# update_guard pull + re-exec: a second launcher clone ($GP) whose origin ($OR) moves on with a launcher that announces itself
OR="$T/origin.git"; GP="$T/pullclone"; GW="$T/pullwork"
git init -q --bare -b main "$OR"; git clone -q "$OR" "$GW" 2>/dev/null
mkdir -p "$GW/bin"; cp "$AU" "$GW/bin/agent-up"; cp -r "$ROOT/scripts" "$ROOT/project-template" "$GW/"; echo readme > "$GW/README.md"
gw(){ git -C "$GW" -c user.email=t@t -c user.name=t "$@"; }
gw add -A; gw commit -q -m base; gw push -q origin HEAD:main
GBASE="$(git -C "$GW" rev-parse HEAD)"   # touches scripts/build-publish.sh: this origin's newest publish-path commit
git clone -q "$OR" "$GP" 2>/dev/null
sed -i '0,/^HERE=/s//echo NEWLAUNCHER >\&2\nHERE=/' "$GW/bin/agent-up"
gw commit -q -am "new launcher"; gw push -q origin HEAD:main
uattest "$USHA" "$GBASE"   # images attested from either origin's publish commit (a line for a commit a clone lacks never passes there)
pup(){ # $1 clone, rest = update args
  local c="$1"; shift
  env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/dstub:$T/bin:$PATH" AGENT_UP_BUSY_SAMPLE=0 AGENT_UP_PAIR_WAIT=1 AGENT_CONTAINERS_CONFIG="$UR" "${USTUB[@]}" "$c/bin/agent-up" update "$@" 2>&1; }
ureset alpha
# dirty tracked file: nothing pulled
echo dirt >> "$GP/README.md"; before="$(git -C "$GP" rev-parse HEAD)"
pout="$(pup "$GP" alpha </dev/null)" && rc=0 || rc=$?
check "update: behind main + uncommitted tracked changes -> dies explaining, nothing pulled, no compose change" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "uncommitted changes" <<<"$2" && [ "$(git -C "$3" rev-parse HEAD)" = "$4" ] && ! grep -qF "pulled main" <<<"$2" && [ "$5" -eq 0 ] && grep -q "sha256:$6" "$7"' _ "$rc" "$pout" "$GP" "$before" "$(uup alpha)" "$OLD1" "$(ucfg alpha)"
git -C "$GP" checkout -q README.md
# not on main: dies, never switches
git -C "$GP" switch -q -c side2
pout="$(pup "$GP" alpha </dev/null)" && rc=0 || rc=$?
check "update: not on main -> dies with a switch hint, branch unchanged" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "is not on main: the launcher and the images must match; switch it with: git -C $3 switch main" <<<"$2" && [ "$(git -C "$3" rev-parse --abbrev-ref HEAD)" = side2 ]' _ "$rc" "$pout" "$GP"
git -C "$GP" switch -q main
# diverged: dies
git -C "$GP" -c user.email=t@t -c user.name=t commit -q --allow-empty -m local; before="$(git -C "$GP" rev-parse HEAD)"
pout="$(pup "$GP" alpha </dev/null)" && rc=0 || rc=$?
check "update: main diverged from origin -> dies, nothing pulled" \
  bash -c '[ "$1" -ne 0 ] && grep -qF "diverged" <<<"$2" && [ "$(git -C "$3" rev-parse HEAD)" = "$4" ]' _ "$rc" "$pout" "$GP" "$before"
git -C "$GP" reset -q --hard HEAD~1
# behind + clean (an untracked file is fine): pulls, re-execs the new launcher once, which pins the verified digest
echo junk > "$GP/untracked.txt"; ureset alpha
pout="$(pup "$GP" alpha </dev/null)" && rc=0 || rc=$?
check "update: behind main + clean -> pulls, re-execs the NEW launcher (pulls only once), pins the verified digest" \
  bash -c '[ "$1" -eq 0 ] && grep -Eq "agent-up: pulled main \([0-9a-f]{7}\.\.[0-9a-f]{7}\)" <<<"$2" && grep -q NEWLAUNCHER <<<"$2" && [ "$(grep -c "pulled main" <<<"$2")" -eq 1 ] && grep -q "sha256:$3" "$4" && [ "$(git -C "$5" rev-parse HEAD)" = "$(git -C "$6" rev-parse HEAD)" ]' _ "$rc" "$pout" "$GISD" "$(ucfg alpha)" "$GP" "$GW"
# the same pull + re-exec while signed out, at a terminal: one sign-in only (the eval'd OP_SESSION_* survives the exec; the stub drops the marker)
GP3="$T/pullclone3"; git clone -q "$OR" "$GP3" 2>/dev/null; git -C "$GP3" reset -q --hard HEAD~1
ureset alpha; touch "$T/OP_SIGNED_OUT"
pout="$(script -qec "$(printf '%q ' env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/dstub:$T/bin:$PATH" AGENT_UP_BUSY_SAMPLE=0 AGENT_UP_PAIR_WAIT=1 AGENT_CONTAINERS_CONFIG="$UR" "${USTUB[@]}" "$GP3/bin/agent-up" update alpha)" /dev/null)" && rc=0 || rc=$?
check "update: signed out + behind main, at a terminal -> pulled, re-exec'd, exactly one signin, update completed" \
  bash -c '[ "$1" -eq 0 ] && grep -q "pulled main" <<<"$2" && grep -q NEWLAUNCHER <<<"$2" && [ "$(grep -c "^OP: signin" "$3")" -eq 1 ] && grep -q "sha256:$4" "$5"' _ "$rc" "$pout" "$OPLOG" "$GISD" "$(ucfg alpha)"
rm -f "$T/OP_SIGNED_OUT" "$T/OP_NEEDS_SESSION"
# loop guard: already re-exec'd once (AGENT_UP_PULLED=1) and still behind -> dies, pulls nothing
GP2="$T/pullclone2"; git clone -q "$OR" "$GP2" 2>/dev/null; git -C "$GP2" reset -q --hard HEAD~1; before="$(git -C "$GP2" rev-parse HEAD)"
pout="$(AGENT_UP_PULLED=1 pup "$GP2" alpha </dev/null)" && rc=0 || rc=$?
check "update: AGENT_UP_PULLED=1 and still behind -> dies (no second pull)" bash -c '[ "$1" -ne 0 ] && grep -qF "still behind origin/main after pulling" <<<"$2" && [ "$(git -C "$3" rev-parse HEAD)" = "$4" ]' _ "$rc" "$pout" "$GP2" "$before"
uattest "$USHA"; uenv

# pair: the default wait is 180 s (the first start after an image update installs the CLIs)
AMBIENT=(); mkdir -p "$T/fastsleep"; printf '#!/bin/sh\nexit 0\n' > "$T/fastsleep/sleep"; chmod +x "$T/fastsleep/sleep"
echo 1000 > "$T/PAIR_FAILS"; rm -f "$T/pair.count"
refuses "pair: default wait is 180 s" "did not answer within 180 s" env -u OP_SERVICE_ACCOUNT_TOKEN HOME="$H" OPLOG="$OPLOG" DLOG="$DLOG" PATH="$T/fastsleep:$T/dstub:$T/bin:$PATH" "$AU" pair "$NAME"
rm -f "$T/PAIR_FAILS" "$T/pair.count"

check "Dockerfile sets an integer T3_PROTOCOL" grep -Eq '^ENV T3_PROTOCOL=[0-9]+$' "$ROOT/images/base/Dockerfile"

# ---- processor profile: the ONE shared paper processor + the paper library (docs/specs/2026-12-23-zotero-and-paper-processor-design.md)
# Its own config root ($QR) and research root ($QRD).
QR="$T/pcfg"; QRD="$T/pshared/research"; QLIB="$T/pshared/paper-library"; QCFG="$QR/paper_processor"; QO="$QCFG/.generated/research.yaml"
QT=/research/_general/paper-library; RI="$ROOT/project-template/instructions"
mkdir -p "$QRD/projx"/{briefs,reports,downloads}; QOWN=()
qau(){ local AMBIENT=(AGENT_CONTAINERS_CONFIG="$QR" "${QOWN[@]}"); au "$@" </dev/null; }
qset(){ sed -i "/^$2=/d" "$QR/$1/project.conf"; [ -z "${3+x}" ] || echo "$2=$3" >> "$QR/$1/project.conf"; }   # $1 project, $2 key, [$3 value]
mnt(){ grep -A3 -F "source: \"$2\"" "$1" | grep -A1 -F "target: \"$3\"" | grep -q 'read_only: true' && echo ro || { grep -A1 -F "source: \"$2\"" "$1" | grep -qF "target: \"$3\"" && echo rw || echo none; }; }   # $1 overlay, $2 source, $3 target
qau init --profile research >/dev/null; qset research RESEARCH_DIR "$QRD"
refuses "init --profile processor refuses a project directory" 'takes no project directory' qau init "$P" --profile processor
refuses "init --profile processor refuses another name" "always named 'paper_processor'" qau init --profile processor --name foo
refuses "init --profile processor refuses another image" 'must be research' qau init --profile processor --image gis
refuses "init: a builder named paper_processor is refused" "'paper_processor' is reserved" qau init "$P" --name paper_processor
check "init --profile processor" qau init --profile processor
check "  ...exactly compose.yaml, project.conf and allowlist (no project.env)" test "$(ls -A "$QCFG" | sort | tr '\n' ' ')" = "allowlist compose.yaml project.conf "
check "  ...RESEARCH_DIR from the research config, the library beside it, created" \
  bash -c 'grep -qx "RESEARCH_DIR=$2" "$1" && grep -qx "PAPER_LIBRARY_DIR=$3" "$1" && [ -d "$3" ]' _ "$QCFG/project.conf" "$QRD" "$QLIB"
check "  ...compose: spades-research, the allowlist, and no builder mounts" \
  bash -c 'grep -q "spades-research@sha256:REPLACE_WITH_DIGEST" "$1" && grep -q "50-project.txt" "$1" && ! sed "s/#.*//" "$1" | grep -Eq "PROJECT_DIR|SPADES_AI_DIR|AGENT_MEMORY_DIR|-shared|/etc/firewall/profile"' _ "$QCFG/compose.yaml"
refuses "init --profile processor never overwrites" 'already exists' qau init --profile processor
refuses "up paper_processor refuses the placeholder digest" 'not pinned to a real digest' qau up paper_processor
sed -i "s/REPLACE_WITH_DIGEST/$H64/" "$QCFG/compose.yaml" "$QR/research/compose.yaml"
: > "$DLOG"; rm -f "$OPLOG"; QOWN=(OP_SERVICE_ACCOUNT_TOKEN=owner-op-token)
check "up paper_processor" qau up paper_processor
QOWN=()
check "  ...never runs op, and compose gets no owner token" bash -c '[ ! -e "$1" ] && grep -q "^ARGS: compose .* -p paper_processor .*up -d\|^ARGS: compose .* -p paper_processor up -d" "$2" && ! grep -q owner-op-token "$2"' _ "$OPLOG" "$DLOG"
check "  ...the exchange is read-only" test "$(mnt "$QO" "$QRD" /research)" = ro
check "  ...the library is read-write" test "$(mnt "$QO" "$QLIB" "$QT")" = rw
check "  ...the folder it is mounted over exists in the exchange" test -d "$QRD/_general/paper-library"
check "  ...no research firewall switch (allowlist mode)" bash -c '[ ! -e "$1/profile" ] && ! grep -q "/etc/firewall/profile" "$1/research.yaml"' _ "$QCFG/.generated"
check "  ...T3 starts in the library" grep -qF "T3_PROJECT_DIR: $QT " "$QO"
: > "$DLOG"; qau shell paper_processor >/dev/null 2>&1 || true
check "  ...and so does the shell" grep -qxF "ARGS: exec -it -u agent -w $QT paper_processor-agent-1 zsh" "$DLOG"
check "  ...its own instructions" cmp -s "$QCFG/.generated/agent-instructions.md" "$ROOT/project-template/instructions/processor.md"
check "  ...no secret names passed through" grep -qx "    environment: \[\]" "$QCFG/.generated/env-passthrough.yaml"
for k in RESEARCH RSTUDIO SHARED_INPUTS FTP_HOSTS GOOGLE_DRIVE; do
  qset paper_processor "$k" 1; refuses "up paper_processor refuses $k" "$k in .*not used by the paper processor" qau up paper_processor; qset paper_processor "$k"
done
echo 'GH_TOKEN=op://x/y/z' > "$QCFG/project.env"; refuses "up paper_processor refuses a project.env with keys" 'holds no secrets' qau up paper_processor; rm "$QCFG/project.env"
for v in "$QRD/_general/paper-library" "$T/pshared" "$QR"; do
  qset paper_processor PAPER_LIBRARY_DIR "$v"; refuses "up paper_processor refuses the library at ${v#"$T"/}" 'overlaps' qau up paper_processor
done
qset paper_processor PAPER_LIBRARY_DIR "$T/nolib"; refuses "up paper_processor refuses a missing library" 'PAPER_LIBRARY_DIR not found' qau up paper_processor
qset paper_processor PAPER_LIBRARY_DIR rel; refuses "up paper_processor refuses a relative library" 'absolute path' qau up paper_processor
qset paper_processor PAPER_LIBRARY_DIR; refuses "up paper_processor needs PAPER_LIBRARY_DIR" 'is not set' qau up paper_processor
qset paper_processor PAPER_LIBRARY_DIR "$QLIB"; qset paper_processor RESEARCH_DIR "$QLIB/not/yet"
refuses "up paper_processor refuses a RESEARCH_DIR inside the library that does not exist yet" 'overlaps' qau up paper_processor
qset paper_processor RESEARCH_DIR "$QR/notyet"
refuses "up paper_processor refuses a RESEARCH_DIR inside the config root that does not exist yet" 'overlaps' qau up paper_processor
rmdir "$QR/notyet" 2>/dev/null || true; qset paper_processor RESEARCH_DIR "$QRD"; qset paper_processor PAPER_LIBRARY_DIR
check "stop paper_processor works without it" qau stop paper_processor
qset paper_processor PAPER_LIBRARY_DIR "$QLIB"
rmdir "$QRD/_general/paper-library"; ln -s /etc "$QRD/_general/paper-library"
refuses "up paper_processor refuses a symlink where the library is mounted" 'is a symlink' qau up paper_processor; rm "$QRD/_general/paper-library"
check "up research without PAPER_LIBRARY_DIR: as before" qau up research
check "  ...no library mount, no library instructions" bash -c '! grep -q paper-library "$1/research.yaml" && cmp -s "$1/agent-instructions.md" "$2"' _ "$QR/research/.generated" "$RI/research.md"
qset research PAPER_LIBRARY_DIR "$QLIB"
check "up research with PAPER_LIBRARY_DIR" qau up research
check "  ...the library is read-only, mounted after its parent" \
  bash -c '[ "$1" = ro ] && [ "$(grep -n "target: \"/research/_general\"" "$2" | cut -d: -f1)" -lt "$(grep -n "target: \"/research/_general/paper-library\"" "$2" | cut -d: -f1)" ]' _ "$(mnt "$QR/research/.generated/research.yaml" "$QLIB" "$QT")" "$QR/research/.generated/research.yaml"
check "  ...the library instructions are added" grep -qxF "## The paper library" "$QR/research/.generated/agent-instructions.md"
mkdir -p "$T/lib2"; qset research PAPER_LIBRARY_DIR "$T/lib2"
check "a different library in the two configs is a warning" bash -c 'grep -q "WARNING: PAPER_LIBRARY_DIR differs" <<<"$1"' _ "$(qau up research 2>&1)"
qset research PAPER_LIBRARY_DIR "$QLIB"
sed -i 's/^PROFILE=.*/PROFILE=builder/; s/^IMAGE=.*/IMAGE=gis/' "$QCFG/project.conf"; : > "$QCFG/project.env"
refuses "a builder config named paper_processor is refused" 'reserved for the shared paper processor' qau up paper_processor
sed -i 's/^PROFILE=.*/PROFILE=processor/; s/^IMAGE=.*/IMAGE=research/' "$QCFG/project.conf"; rm "$QCFG/project.env"
if docker compose version >/dev/null 2>&1; then
  QJ="$(AMBIENT=(AGENT_CONTAINERS_CONFIG="$QR"); cd "$T" && aureal config paper_processor --format json)"
  check "rendered (processor): exchange ro, library rw, allowlist ro, working folder = the library" \
    jq -e --arg rd "$QRD" --arg lib "$QLIB" --arg t "$QT" '.services.agent as $a | ($a.volumes | map({(.target): .}) | add) as $v
      | $v["/research"].source == $rd and $v["/research"].read_only and $v[$t].source == $lib and (($v[$t].read_only // false) | not)
      and $v["/etc/firewall/allowlist.d/50-project.txt"].read_only and $a.working_dir == $t and $a.environment.T3_PROJECT_DIR == $t' <<<"$QJ"
fi

# ---- connector profile: the ONE Zotero connector, and the Zotero share in the other two (continues the processor section's configs)
ZC="$QR/zotero_connector"; ZD="$T/pshared/zotero-share"; ZO="$ZC/.generated/research.yaml"; ZMEM="$T/pshared/memory"; mkdir -p "$ZMEM"
zfail(){ local k="$1" v="$2" d="$3" w="$4" old; old="$(sed -n "s/^$k=//p" "$ZC/project.conf")"; qset zotero_connector "$k" "$v"; refuses "$d" "$w" qau up zotero_connector; qset zotero_connector "$k" "$old"; }
refuses "init --profile connector refuses a project directory" 'takes no project directory' qau init "$P" --profile connector
refuses "init --profile connector refuses another name" "always named 'zotero_connector'" qau init --profile connector --name foo
refuses "init --profile connector refuses another image" 'must be research' qau init --profile connector --image gis
refuses "init: a builder named zotero_connector is refused" "'zotero_connector' is reserved" qau init "$P" --name zotero_connector
rm -rf "$H/agent-memory"; check "init --profile connector" qau init --profile connector
check "  ...and the shared memory folder when there is none" test -d "$H/agent-memory/.git"
check "  ...the share beside the exchange, created; the processor's library" \
  bash -c 'grep -qx "ZOTERO_DIR=$2" "$1" && [ -d "$2" ] && grep -qx "PAPER_LIBRARY_DIR=$3" "$1"' _ "$ZC/project.conf" "$ZD" "$QLIB"
check "  ...the exchange is there, so it is in the config" grep -qx "RESEARCH_DIR=$QRD" "$ZC/project.conf"
mv "$ZC" "$T/zc.keep"; mv "$QRD/_general" "$T/general.keep"
check "init --profile connector without an exchange" qau init --profile connector
check "  ...leaves RESEARCH_DIR out" bash -c 'grep -qx "#RESEARCH_DIR=" "$1" && ! grep -q "^RESEARCH_DIR=" "$1"' _ "$ZC/project.conf"
rm -rf "$ZC"; mv "$T/zc.keep" "$ZC"; mv "$T/general.keep" "$QRD/_general"
check "  ...project.env holds only op:// references to its own vault, five of them" \
  bash -c '[ "$(grep -c "^ZOTERO_[A-Z_]*=op://agent-zotero_connector/" "$1")" = 5 ] && [ "$(grep -vc "^#" "$1")" = 5 ]' _ "$ZC/project.env"
check "  ...the allowlist adds Zotero and Koofr" bash -c 'grep -qx api.zotero.org "$1" && grep -qx api.crossref.org "$1" && grep -qx app.koofr.net "$1"' _ "$ZC/allowlist"
refuses "init --profile connector never overwrites" 'already exists' qau init --profile connector
sed -i "s/REPLACE_WITH_DIGEST/$H64/" "$ZC/compose.yaml"; qset zotero_connector AGENT_MEMORY_DIR "$ZMEM"
: > "$DLOG"; : > "$OPLOG"; QOWN=(OP_SERVICE_ACCOUNT_TOKEN=sat-zotero)
check "up zotero_connector" qau up zotero_connector
check "  ...through op run with its project.env" grep -q "run --env-file $ZC/project.env -- docker compose .* -p zotero_connector up -d" "$OPLOG"
check "  ...the share is its working folder, read-write" test "$(mnt "$ZO" "$ZD" /workspace)" = rw
check "  ...the paper library is read-only" test "$(mnt "$ZO" "$QLIB" "$QT")" = ro
check "  ...the research exchange is read-only" test "$(mnt "$ZO" "$QRD" /research)" = ro
check "  ...with the paper library mounted over it" bash -c '[ "$(grep -n "target: \"*/research\"*$" "$1" | cut -d: -f1)" -lt "$(grep -n "target: \"*$2\"*$" "$1" | cut -d: -f1)" ]' _ "$ZO" "$QT"
qset zotero_connector RESEARCH_DIR; check "up zotero_connector without RESEARCH_DIR" qau up zotero_connector
check "  ...does not see the research exchange" bash -c '! grep -qF "source: \"$2\"" "$1"' _ "$ZO" "$QRD"
qset zotero_connector RESEARCH_DIR "$QRD"
zfail RESEARCH_DIR "$T/noexch" "up zotero_connector refuses a missing exchange" 'no research exchange there'
mkdir -p "$T/lnexch" "$T/lntarget"; ln -s "$T/lntarget" "$T/lnexch/_general"
zfail RESEARCH_DIR "$T/lnexch" "up zotero_connector refuses a symlinked _general" 'no research exchange there'
zfail RESEARCH_DIR rel "up zotero_connector refuses a relative exchange" 'absolute path'
check "  ...index/ and files/ exist" test -d "$ZD/index" -a -d "$ZD/files"
check "  ...its own instructions" cmp -s "$ZC/.generated/agent-instructions.md" "$RI/connector.md"
check "  ...the login names are passed through, no values" bash -c '[ "$(grep -c "^      - ZOTERO_" "$1")" = 5 ] && ! grep -rq "op://" "$2"' _ "$ZC/.generated/env-passthrough.yaml" "$ZC/.generated"
for k in RESEARCH RSTUDIO SHARED_INPUTS FTP_HOSTS GOOGLE_DRIVE; do
  qset zotero_connector "$k" 1; refuses "up zotero_connector refuses $k" "$k in .*not used by the Zotero connector" qau up zotero_connector; qset zotero_connector "$k"
done
for v in "$QRD/_general" "$T/pshared" "$QLIB/x" "$QR" "$ZMEM"; do
  mkdir -p "$v"; zfail ZOTERO_DIR "$v" "up zotero_connector refuses the share at ${v#"$T"/}" overlaps
done
rmdir "$QLIB/x"
zfail ZOTERO_DIR "$T/nozot" "up zotero_connector refuses a missing share" 'ZOTERO_DIR not found'
zfail ZOTERO_DIR rel "up zotero_connector refuses a relative share" 'absolute path'
zfail ZOTERO_DIR "" "up zotero_connector needs ZOTERO_DIR" 'is not set'
zfail AGENT_MEMORY_DIR "$T/nomem" "up zotero_connector refuses a missing memory folder" 'AGENT_MEMORY_DIR directory not found'
zfail AGENT_MEMORY_DIR "$QR" "up zotero_connector refuses the config root as memory" 'overlaps the config root'
cp "$ZC/project.env" "$T/zenv"; echo ZOTERO_API_KEY=plain >> "$ZC/project.env"
refuses "up zotero_connector refuses a pasted key" 'only KEY=op://' qau up zotero_connector; cp "$T/zenv" "$ZC/project.env"
rmdir "$ZD/files"; ln -s /etc "$ZD/files"; refuses "up zotero_connector refuses a symlink in place of files/" 'is a symlink' qau up zotero_connector
qset paper_processor ZOTERO_DIR "$ZD"
refuses "up paper_processor refuses it too" 'is a symlink' qau up paper_processor; rm "$ZD/files"
QOWN=()
check "up paper_processor with ZOTERO_DIR" qau up paper_processor
check "  ...index/ and files/ read-only, never the whole share" bash -c '[ "$1$2$3" = roronone ]' _ "$(mnt "$QO" "$ZD/index" /zotero/index)" "$(mnt "$QO" "$ZD/files" /zotero/files)" "$(mnt "$QO" "$ZD" /workspace)"
check "  ...the Zotero instructions are added" grep -qxF "## Papers from Zotero" "$QCFG/.generated/agent-instructions.md"
check "  ...still no login names" grep -qx "    environment: \[\]" "$QCFG/.generated/env-passthrough.yaml"
qset research ZOTERO_DIR "$ZD"
check "up research with ZOTERO_DIR" qau up research
check "  ...the index only, read-only" bash -c '[ "$1" = ro ] && ! grep -q "/zotero/files" "$2"' _ "$(mnt "$QR/research/.generated/research.yaml" "$ZD/index" /zotero/index)" "$QR/research/.generated/research.yaml"
check "  ...the Zotero instructions are added" grep -q "Zotero library" "$QR/research/.generated/agent-instructions.md"
mkdir -p "$T/zot2"; qset research ZOTERO_DIR "$T/zot2"
check "a different share in the two configs is a warning" bash -c 'grep -q "WARNING: ZOTERO_DIR differs" <<<"$1"' _ "$(qau up research 2>&1)"
qset research ZOTERO_DIR
check "stop zotero_connector" qau stop zotero_connector
sed -i 's/^PROFILE=.*/PROFILE=processor/' "$ZC/project.conf"; refuses "the name zotero_connector is reserved" 'PROFILE=processor|reserved' qau stop zotero_connector
sed -i 's/^PROFILE=.*/PROFILE=connector/' "$ZC/project.conf"
if docker compose version >/dev/null 2>&1; then
  ZJ="$(AMBIENT=(AGENT_CONTAINERS_CONFIG="$QR"); cd "$T" && aureal config zotero_connector --format json)"
  check "rendered (connector): share rw, library ro, memory rw, allowlist ro" \
    jq -e --arg z "$ZD" --arg lib "$QLIB" --arg m "$ZMEM" --arg t "$QT" '.services.agent as $a | ($a.volumes | map({(.target): .}) | add) as $v
      | $v["/workspace"].source == $z and (($v["/workspace"].read_only // false) | not) and $v[$t].source == $lib and $v[$t].read_only
      and $v["/opt/memory"].source == $m and $v["/etc/firewall/allowlist.d/50-project.txt"].read_only and $a.working_dir == "/workspace"' <<<"$ZJ"
fi

# ---- END OF SECTIONS (later tasks insert above this line)
[ "$fail" -eq 0 ] && echo "LAUNCHER: ALL PASSED" || { echo "LAUNCHER: FAILURES"; exit 1; }
