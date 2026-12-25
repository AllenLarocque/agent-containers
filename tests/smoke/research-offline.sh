#!/usr/bin/env bash
# Paper-tool checks. Run by scripts/build-publish.sh with --network none (spec §6.1): nothing may reach out.
set -euo pipefail
fail=0
exec 3>&1   # the real stdout: INFO lines from inside a check (whose output is captured) go here
# On failure, print the command, its exit code and the last 40 lines of its output (stdout+stderr).
check(){
  local d="$1"; shift; local out rc=0
  out=$("$@" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then echo "OK:   $d"; else
    echo "FAIL: $d (exit $rc): $*"; printf '%s\n' "$out" | tail -n 40 | sed 's/^/    | /'; fail=1
  fi
}
# --- PDF tools, offline, on a real paper (fixture: Eddelbuettel & Francois 2011, JSS 40(8)) ---
S=/tests/fixtures/pdf/rcpp-jss-2011.pdf
w=$(mktemp -d)   # scratch; scan.pdf and scan-ocr.pdf stay here for the later GROBID checks
M=/opt/paper-tools/MANIFEST

manifest_exact() {
  local apt pip
  apt=$(awk '/^apt:/{print $2}' "$M" | paste -sd' ')
  pip=$(grep '^pip:' "$M" | paste -sd'|')
  [ "$apt" = "poppler-utils qpdf tesseract-ocr tesseract-ocr-eng tesseract-ocr-osd openjdk-21-jre-headless" ] \
    || { echo "apt names: $apt"; return 1; }
  [ "$pip" = "pip: ocrmypdf==17.13.0|pip: paper-search-mcp @ git+https://github.com/openags/paper-search-mcp@cab1b5cc276a0cd004a0044003926a6440088049" ] \
    || { echo "pip lines: $pip"; return 1; }
}
no_network() { ! curl -sS -m 5 -o /dev/null https://pypi.org; }
no_gs() { ! command -v gs; }
ocrmypdf_venv() {
  [[ $(ocrmypdf --version) == 17.13.0* ]] || { echo "ocrmypdf: $(ocrmypdf --version)"; return 1; }
  [[ $(/opt/paper-tools/venv/bin/python -V) == "Python 3.12"* ]]
}
pages_ok() { local n; n=$(pdfinfo "$S" | awk '/^Pages:/{print $2}'); echo "pages: $n"; [ "${n:-0}" -ge 10 ]; }
text_ok() { local t; t=$(pdftotext -layout "$S" -) || return 1; [[ $t == *'Seamless R and C++ Integration'* ]]; }  # no `| grep -q`: SIGPIPE + pipefail
qpdf_repairs() {
  # The fixture ends in an xref stream, which qpdf cannot recover once cut, so first rewrite it with a
  # classic xref table, then cut at the last startxref (startxref, offset and %%EOF lost, as in a truncated download).
  local rc=0 off t
  qpdf --object-streams=disable "$S" "$w/plain.pdf" || return 1
  off=$(grep -abo startxref "$w/plain.pdf" | tail -n1 | cut -d: -f1)
  [[ $off =~ ^[0-9]+$ ]] && [ "$off" -gt 0 ] || { echo "no startxref offset: '$off'"; return 1; }
  head -c "$off" "$w/plain.pdf" > "$w/broken.pdf" || return 1
  qpdf "$w/broken.pdf" "$w/fixed.pdf" || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || { echo "qpdf exit $rc"; return 1; }
  t=$(pdftotext "$w/fixed.pdf" -) || return 1
  [[ $t == *Seamless* ]]
}
ocr_scanned_page() {
  pdftoppm -r 200 -f 1 -l 1 -png -singlefile "$S" "$w/p" || return 1   # no set -e inside check: every step must return
  /opt/paper-tools/venv/bin/img2pdf "$w/p.png" -o "$w/scan.pdf" || return 1
  local n
  n=$(pdftotext "$w/scan.pdf" - | tr -d '[:space:]' | wc -c)
  echo "text chars in the image-only PDF: $n"
  [ "$n" -lt 20 ] || return 1
  # Peak RSS of ocrmypdf and its children (tesseract), INFO only: printed to the log via fd 3.
  local info rc=0
  info=$(/opt/paper-tools/venv/bin/python -I -c '
import resource, subprocess, sys
r = subprocess.run(sys.argv[1:], stdout=sys.stderr)
print("INFO: ocrmypdf peak RSS: %d KiB" % resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)
sys.exit(r.returncode)' ocrmypdf --output-type pdf --sidecar "$w/scan.txt" "$w/scan.pdf" "$w/scan-ocr.pdf") || rc=$?
  printf '%s\n' "$info" >&3
  [ "$rc" -eq 0 ] || return 1
  grep -qi seamless "$w/scan.txt"
}

# --- GROBID (CRF only) through the `grobid` wrapper, on 127.0.0.1:8070 ---
Y=/opt/paper-tools/grobid/grobid-home/config/grobid.yaml
grobid_installed() {
  grep -Eq '^grobid: grobid/grobid:0\.9\.1-crf@sha256:[0-9a-f]{64} ' "$M" || { echo "MANIFEST:"; cat "$M"; return 1; }
  grep -Eq '^[[:space:]]+concurrency: 2[[:space:]]*$' "$Y" || { grep -n concurrency "$Y"; return 1; }
  grep -Eq '^[[:space:]]+memoryLimitMb: 2048[[:space:]]*$' "$Y" || { grep -n memoryLimitMb "$Y"; return 1; }
  local v; v=$(java -version 2>&1) || return 1
  echo "$v"; [[ $v == *'version "21'* ]]
}
java_count() { local n; n=$(pgrep -cx java) || true; echo "${n:-0}"; }
start_idempotent() {
  local n pid i
  grobid start || return 1
  grobid start || return 1
  n=$(java_count); [ "$n" -eq 1 ] || { echo "java processes after two starts: $n"; ps -eo pid,stat,args; return 1; }
  pid=$(pgrep -x java) || return 1
  kill -9 "$pid" || return 1   # a crash: the pidfile is now stale
  for ((i = 0; i < 20; i++)); do [ -e "/proc/$pid" ] || break; sleep 0.5; done
  grobid start || return 1
  n=$(java_count); [ "$n" -eq 1 ] || { echo "java processes after crash + start: $n"; ps -eo pid,stat,args; return 1; }
}
loopback_only() {  # every socket listening on 8070/8071 is bound to 127.0.0.1
  local l addr seen=0 bad=0
  l=$(ss -Hltn) || return 1
  printf '%s\n' "$l"
  while read -r _ _ _ addr _; do
    case $addr in
      *:8070|*:8071)
        case $addr in *:8070) seen=1 ;; esac
        case $addr in 127.0.0.1:*|'[::ffff:127.0.0.1]:'*) ;; *) bad=1 ;; esac ;;
    esac
  done <<< "$l"
  [ "$seen" -eq 1 ] && [ "$bad" -eq 0 ]
}
tei_ok() {  # tei_ok <tei> <word>: the teiHeader's main title contains <word> (reference titles use the same element)
  local h t
  [ -s "$1" ] || { echo "no TEI at $1"; return 1; }
  h=$(sed -n '1,/<\/teiHeader>/p' "$1")
  t=$(grep -m1 -o '<title level="a" type="main"[^>]*>[^<]*' <<< "$h") || { echo "no main title in the teiHeader"; return 1; }
  echo "title: $t"
  [[ $t == *"$2"* ]]
}
grobid_fulltext() {
  local b h
  grobid fulltext "$S" "$w/a.tei.xml" || return 1
  tei_ok "$w/a.tei.xml" Rcpp || return 1
  local refs; refs=$(sed -n '/<listBibl/,$p' "$w/a.tei.xml")   # references only, not the header's sourceDesc biblStruct
  b=$(grep -o '<biblStruct' <<< "$refs" | wc -l)
  h=$(grep -oE '<head[ >]' "$w/a.tei.xml" | wc -l)
  echo "biblStruct: $b, head: $h"
  [ "$b" -ge 10 ] && [ "$h" -ge 3 ]
}
grobid_header() {
  grobid header "$S" "$w/h.tei.xml" || return 1
  tei_ok "$w/h.tei.xml" Rcpp
}
grobid_three_at_once() {  # concurrency is 2, so one run meets HTTP 503 and must retry, not fail
  local i rc ok=0 pids=()
  for i in 1 2 3; do grobid fulltext "$S" "$w/c$i.tei.xml" & pids+=("$!"); done
  for i in 1 2 3; do
    rc=0; wait "${pids[$((i - 1))]}" || rc=$?
    echo "run $i: exit $rc"
    [ "$rc" -eq 0 ] || ok=1
  done
  [ "$ok" -eq 0 ] || return 1
  for i in 1 2 3; do tei_ok "$w/c$i.tei.xml" Rcpp || return 1; done
}
grobid_hostile_name() {
  cp "$S" "$w/A paper; v2, final.pdf" || return 1
  grobid fulltext "$w/A paper; v2, final.pdf" "$w/A paper; v2, final.tei.xml" || return 1
  tei_ok "$w/A paper; v2, final.tei.xml" Rcpp
}
grobid_image_only() {  # exit 2 with the ocrmypdf hint on stderr, and no output file (nor temp file) left
  local rc=0 err left
  err=$(grobid fulltext "$w/scan.pdf" "$w/s.tei.xml" 2>&1 >/dev/null) || rc=$?
  echo "exit $rc; stderr: $err"
  [ "$rc" -eq 2 ] || return 1
  [[ $err == *ocrmypdf* ]] || return 1
  [ ! -e "$w/s.tei.xml" ] || { echo "s.tei.xml was created"; return 1; }
  left=$(compgen -G "$w/s.tei.xml.*") && { echo "temp file left: $left"; return 1; }
  return 0
}
grobid_after_ocr() {
  grobid fulltext "$w/scan-ocr.pdf" "$w/so.tei.xml" || return 1
  # This tests the pipeline, not Tesseract's accuracy: at 200 dpi it reads "Rcpp" as "Rcepp", so check the plain words.
  tei_ok "$w/so.tei.xml" Seamless && tei_ok "$w/so.tei.xml" Integration
}
info_jvm_rss() {  # INFO only, no threshold
  local pid hwm
  pid=$(pgrep -x java) || { echo "INFO: grobid JVM peak RSS: (no JVM running)"; return 0; }
  hwm=$(awk '/^VmHWM:/{print $2, $3}' "/proc/$pid/status")
  echo "INFO: grobid JVM peak RSS: $hwm"
}
grobid_stop() {
  local rc=0
  grobid stop || return 1
  grobid status || rc=$?
  [ "$rc" -eq 1 ] || { echo "grobid status after stop: exit $rc"; return 1; }
}

# --- paper-search-mcp: installed, registered for Claude in the research profile only, Sci-Hub tools denied ---
PSM=/opt/paper-tools/venv/bin/paper-search-mcp
pc=$(mktemp -d)   # fake profile files and Claude config dirs (the real /etc/firewall/profile is root's)
printf 'PROFILE=research\n' > "$pc/research"; printf 'PROFILE=builder\n' > "$pc/builder"
configure() {  # configure <profile file> <claude config dir>: what agent-init runs at container start
  AGENT_PROFILE_FILE="$1" CLAUDE_CONFIG_DIR="$2" node /usr/local/lib/agent/configure-claude-settings.js "$(command -v node)"
}
registered() { jq -e '.mcpServers["paper-search"] != null' "$1/.claude.json" >/dev/null 2>&1; }
# Start the server exactly as registered in <claude config dir>/.claude.json, over stdio, and print the
# tool definitions it serves (what Claude sees) as JSON. The server's stderr goes to <errlog>.
list_tools() {  # list_tools <claude config dir> <errlog>
  /opt/paper-tools/venv/bin/python -I -c '
import asyncio, json, os, sys
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
cfg = json.load(open(sys.argv[1]))["mcpServers"]["paper-search"]
async def main():
    p = StdioServerParameters(command=cfg["command"], args=cfg.get("args", []), env=dict(os.environ, **cfg.get("env", {})))
    with open(sys.argv[2], "w") as err:
        async with stdio_client(p, errlog=err) as (r, w):
            async with ClientSession(r, w) as s:
                await s.initialize()
                print(json.dumps([t.model_dump(mode="json") for t in (await s.list_tools()).tools]))
asyncio.run(asyncio.wait_for(main(), 90))' "$1/.claude.json" "$2"
}
paper_search_installed() {
  [ -x "$PSM" ] || { echo "no $PSM"; return 1; }
  [ "$(readlink /usr/local/bin/paper-search-mcp)" = "$PSM" ] || { echo "/usr/local/bin/paper-search-mcp is not a link to $PSM"; return 1; }
  /opt/paper-tools/venv/bin/python -I -c 'import paper_search_mcp.server'
}
paper_search_registered_research() {  # the registered server starts offline and serves its tools
  local n
  configure "$pc/research" "$pc/r" || return 1
  registered "$pc/r" || { echo "no paper-search in $pc/r/.claude.json"; return 1; }
  list_tools "$pc/r" "$pc/r.err" > "$pc/tools.json" || { tail -n 20 "$pc/r.err"; return 1; }
  n=$(jq length "$pc/tools.json"); echo "tools: $n"
  [ "$n" -ge 30 ] && jq -e 'map(.name) | index("search_arxiv") and index("download_arxiv")' "$pc/tools.json" >/dev/null
}
# Keyed on behaviour, not on one name (Review Focus 1): EVERY served tool whose definition (name,
# description or parameters) mentions Sci-Hub must be denied to Claude by name, in <settings file>.
# These checks read the settings only.
# A live session's refusal of these tools is checked at owner acceptance (needs a signed-in session).
denies_scihub_tools() {  # denies_scihub_tools <settings file>
  local t found=0
  while IFS= read -r t; do
    found=1; echo "Sci-Hub tool: $t"
    jq -e --arg r "mcp__paper-search__$t" '.permissions.deny // [] | index($r)' "$1" >/dev/null \
      || { echo "NOT denied in $1: mcp__paper-search__$t"; return 1; }
  done < <(jq -r '.[] | select(tostring | test("sci.?hub"; "i")) | .name' "$pc/tools.json")
  # None found means the enumeration broke, or upstream dropped Sci-Hub (then update this check).
  [ "$found" -eq 1 ]
}
scihub_tools_denied() { denies_scihub_tools "$pc/r/settings.json"; }
# The same denial in Claude Code's managed settings, which no user setting overrides; the image ships it
# root-owned so the agent cannot edit it, nor add a drop-in beside it. Its paper-search deny list must
# equal the one configure-claude-settings.js writes.
MS=/etc/claude-code/managed-settings.json
managed_settings_deny() {
  [ -f "$MS" ] || { echo "no $MS"; return 1; }
  [ "$(stat -c %U:%a "$MS")" = root:644 ] || { echo "$MS is $(stat -c %U:%a "$MS"), want root:644"; return 1; }
  [ "$(stat -c %U /etc/claude-code)" = root ] && [ ! -w /etc/claude-code ] || { echo "/etc/claude-code writable by $(id -un)"; return 1; }
  [ ! -w "$MS" ] || { echo "$MS writable by $(id -un)"; return 1; }
  jq -e . "$MS" >/dev/null || { echo "$MS does not parse"; return 1; }
  denies_scihub_tools "$MS" || return 1
  local a b
  a=$(jq -r '.permissions.deny[] | select(startswith("mcp__paper-search__"))' "$MS" | sort)
  b=$(jq -r '.permissions.deny[] | select(startswith("mcp__paper-search__"))' "$pc/r/settings.json" | sort)
  [ "$a" = "$b" ] || { echo "managed: $a"; echo "settings: $b"; return 1; }
}
scihub_not_enabled() {  # nothing switches Sci-Hub on: not the environment, the registration or an allow rule
  if grep -Eiq 'sci.?hub' <<< "$(env)"; then echo "environment mentions Sci-Hub"; return 1; fi
  if grep -Eiq 'sci.?hub' <<< "$(jq -c '.mcpServers["paper-search"]' "$pc/r/.claude.json")"; then echo "registration mentions Sci-Hub"; return 1; fi
  jq -e '.permissions.allow // [] | map(select(test("sci.?hub|paper-search"; "i"))) | length == 0' "$pc/r/settings.json" >/dev/null \
    || { echo "an allow rule names the server or Sci-Hub"; return 1; }
}
contact_email_passed() {  # Unpaywall gets RESEARCH_CONTACT_EMAIL when set; unset, the server still starts (Review Focus 2)
  (unset RESEARCH_CONTACT_EMAIL; list_tools "$pc/r" "$pc/u.err") >/dev/null || { tail -n 20 "$pc/u.err"; return 1; }
  grep -q UNPAYWALL "$pc/u.err" || { echo "unset: no Unpaywall warning on stderr"; return 1; }
  RESEARCH_CONTACT_EMAIL=papers+research@relay.example list_tools "$pc/r" "$pc/e.err" >/dev/null || { tail -n 20 "$pc/e.err"; return 1; }
  if grep -q UNPAYWALL "$pc/e.err"; then echo "set: the server still says the Unpaywall email is missing"; return 1; fi
}
core_key_passed() {  # CORE_API_KEY reaches the server under its own name; the value is never written into the Claude config
  local k=Ab12Cd34Ef56Gh78 f
  (unset CORE_API_KEY; list_tools "$pc/r" "$pc/cu.err") >/dev/null || { tail -n 20 "$pc/cu.err"; return 1; }
  grep -qi "CORE API key" "$pc/cu.err" || { echo "unset: no CORE key warning on stderr"; return 1; }
  CORE_API_KEY=$k list_tools "$pc/r" "$pc/ce.err" >/dev/null || { tail -n 20 "$pc/ce.err"; return 1; }
  if grep -qi "CORE API key" "$pc/ce.err"; then echo "set: the server still says the CORE key is missing"; return 1; fi
  CORE_API_KEY=$k configure "$pc/research" "$pc/r" || return 1   # configured WITH the key in the environment
  for f in "$pc/r/.claude.json" "$pc/r/settings.json"; do
    if grep -qF "$k" "$f"; then echo "the key value is in $f"; return 1; fi
  done
  grep -qF '$CORE_API_KEY' "$pc/r/.claude.json" || { echo "no \$CORE_API_KEY reference in .claude.json"; return 1; }
}
paper_search_not_builder() {  # no profile file, PROFILE=builder, and research -> builder on the same volume
  configure "$pc/absent" "$pc/b1" || return 1
  configure "$pc/builder" "$pc/b2" || return 1
  configure "$pc/research" "$pc/b3" && configure "$pc/builder" "$pc/b3" || return 1
  local d; for d in b1 b2 b3; do if registered "$pc/$d"; then echo "registered in $d"; return 1; fi; done
}
broken_claude_json_kept() {  # a registration failure warns, keeps the file, and still writes the settings (Review Focus 4)
  mkdir -p "$pc/x" && printf '{not json\n' > "$pc/x/.claude.json" && cp "$pc/x/.claude.json" "$pc/x/before"
  configure "$pc/research" "$pc/x" || return 1
  cmp "$pc/x/before" "$pc/x/.claude.json" && jq -e '.permissions.defaultMode == "bypassPermissions"' "$pc/x/settings.json" >/dev/null
}

# --- zotero-mcp and zotero-papers, against a fake Zotero + WebDAV server on 127.0.0.1 (tests/fixtures/zotero/fake_zotero.py) ---
zp=$(mktemp -d); python3 /tests/fixtures/zotero/fake_zotero.py --log "$zp/log" > "$zp/port" & zpid=$!
mkdir -p "$zp/w/research"; python3 /tests/fixtures/zotero/fake_zotero.py --writable --log "$zp/w/log" > "$zp/w/port" & wpid=$!   # and one that takes writes
trap 'kill "$zpid" "$wpid" 2>/dev/null || true' EXIT
for _ in $(seq 50); do [ ! -s "$zp/port" ] || [ ! -s "$zp/w/port" ] || break; sleep 0.1; done
wurl="http://127.0.0.1:$(cat "$zp/w/port")"
zurl="http://127.0.0.1:$(cat "$zp/port")"; zlog=(ZOTERO_API_KEY=test-key ZOTERO_LIBRARY_ID=1 ZOTERO_WEBDAV_USERNAME=me ZOTERO_WEBDAV_PASSWORD=webdav-pass)
zenv() { env "${zlog[@]}" ZOTERO_API_URL="$zurl" ZOTERO_WEBDAV_URL="$zurl/dav/zotero/" ZOTERO_SHARE="$zp/share" ZOTERO_DONE="$zp/done.tsv" "$@"; }
papers() { find "$1" -mindepth 1 -maxdepth 1 -name "AAAA*" | wc -l; }   # how many papers wait in <files folder>
zotero_index() {   # both pages, a cell with a tab, no note text, the linked file counted apart
  zenv zotero-papers index || return 1
  [ "$(wc -l < "$zp/share/index/items.tsv")" = 121 ] && [ "$(awk -F'\t' 'NF != 12' "$zp/share/index/items.tsv" | wc -l)" = 0 ] || return 1
  jq -e '.items == 120 and .pdfs == 11 and .linked_pdfs_not_stored_in_zotero == 1' "$zp/share/index/index.json" || return 1
  grep -q $'^AAAA0005\t.*\tForest/Fire\tBBBB0005\t' "$zp/share/index/items.tsv" || return 1
  if grep -r "PRIVATE NOTE" "$zp/share"; then return 1; fi
}
zotero_next() {   # stops at N; a processed paper goes and is never fetched again; bad papers are listed, not fatal
  local f="$zp/share/files"
  zenv zotero-papers next 3 && [ "$(papers "$f")" = 3 ] && [ -f "$f/AAAA0009/BBBB0009.pdf" ] || return 1
  jq -e '.zotero_key == "AAAA0009" and (.files[0].sha256 | length) == 64' "$f/AAAA0009/metadata.json" || return 1
  printf 'key\nAAAA0009\n' > "$zp/done.tsv"
  zenv zotero-papers next 50 && [ ! -e "$f/AAAA0009" ] && [ "$(papers "$f")" = 5 ] || return 1
  # one good PDF and one missing file: handed over, and the missing one is named
  jq -e '[.files[].key] == ["BBBB0006"] and [.not_saved[].key] == ["BBBB0106"]' "$f/AAAA0006/metadata.json" || return 1
  grep -q '^AAAA0010.*CRC' "$f/failed.tsv" && grep -q '^AAAA0011.*checksum' "$f/failed.tsv" || return 1
  grep -q '^AAAA0001.*not found' "$f/failed.tsv" && grep -q '^AAAA0002.*not a PDF' "$f/failed.tsv" || return 1
  zenv zotero-papers status | tee /dev/stderr | grep -q 'done 1, waiting in files/ 5, failed 4, left 0'
}
zotero_retries() {   # a failed paper is left alone for a week, unless its files change in Zotero
  local f="$zp/share/files/failed.tsv" n; asked() { grep -c "BBBB0001.zip" "$zp/log"; }
  n=$(asked); zenv zotero-papers next 50 && [ "$(asked)" = "$n" ] || return 1
  sed -i $'/^AAAA0001/s/\tBBBB0001$/\tBBBBOLD1/' "$f"; zenv zotero-papers next 50 && [ "$(asked)" = $((n + 1)) ] || return 1
  sed -i '/^AAAA0001/s/20[0-9][0-9]-/2001-/' "$f"; zenv zotero-papers next 50 && [ "$(asked)" = $((n + 2)) ]
}
zotero_stops() {   # a refused login or a broken server stops the run, records no paper, and status says so
  local out d; d=$(mktemp -d); cp -r "$zp/share/index" "$d/"
  if out=$(zenv env ZOTERO_SHARE="$d" ZOTERO_WEBDAV_PASSWORD=wrong zotero-papers next 50 2>&1); then echo "$out"; return 1; fi
  echo "$out"; grep -q 'refuses the login' <<< "$out" || return 1
  if out=$(zenv env ZOTERO_SHARE="$d" ZOTERO_WEBDAV_URL="$zurl/broken/zotero/" zotero-papers next 50 2>&1); then echo "$out"; return 1; fi
  echo "$out"; grep -q 'three server or network errors' <<< "$out" && [ ! -e "$d/files/failed.tsv" ] || return 1
  out=$(zenv env ZOTERO_SHARE="$d" zotero-papers status); echo "$out"; grep -q 'last run: .*FAILED: .*three server' <<< "$out"
}
zotero_two_runs() {   # the second waits for the first, so nothing is fetched twice or lost
  local d a b; d=$(mktemp -d); cp -r "$zp/share/index" "$d/"
  zenv env ZOTERO_SHARE="$d" zotero-papers next 50 & a=$!; zenv env ZOTERO_SHARE="$d" zotero-papers next 50 & b=$!
  wait "$a" && wait "$b" && [ "$(papers "$d/files")" = 5 ]
}
zotero_adds() {   # against a second server that takes writes: the plan writes nothing; papers go in once, with their PDFs; look-alikes are left to the owner
  local d="$zp/w" l="$zp/w/list.tsv" out n
  for n in new sup report known wrong other; do printf '%%PDF-1.4\n%s\n' "$n" > "$d/research/$n.pdf"; done
  { printf 'file\tkind\tdoi\ttitle\tauthors\tyear\tproject\n'
    printf '%s\n' "$d/research/new.pdf|main|10.5/NEW|A new paper about trees|Pine, P.; Oak, O.|2020|CIMP" "$d/research/sup.pdf|supplement|10.5/new|A new paper about trees||2020|CIMP" \
      "$d/research/report.pdf|main||A government report|{Ministry of Forests}|2001|CIMP" "$d/research/known.pdf|main|10.1/20|Paper 20 with a tab|Name20, A|2010|CIMP" \
      "$d/research/wrong.pdf|main|10.5/wrong|My own title of a paper||2001|CIMP" "/etc/passwd|main||Outside|||CIMP" \
      "$d/research/other.pdf|main|10.1/21|The DOI is that of another paper in Zotero||2001|CIMP" | tr '|' '\t'; } > "$l"
  out=$(wenv zotero-papers add "$l") || return 1; echo "$out"
  grep -q '2 PDFs to add to a paper that is there, 2 to add, 3 for the owner' <<< "$out" && ! grep -v '^GET ' "$d/log" || return 1
  if out=$(wenv env ZOTERO_API_KEY=test-key-ro zotero-papers add "$l" --apply 1 2>&1); then echo "$out"; return 1; fi
  grep -q 'this key can only read' <<< "$out" || { echo "$out"; return 1; }
  wenv zotero-papers add "$l" --apply 1 && wenv zotero-papers add "$l" --apply 50 || return 1   # stopped after one, then carried on
  out=$(wenv zotero-papers add "$l" --apply 50) || return 1; echo "$out"; grep -q '^4 in Zotero already, 3 for the owner' <<< "$out" || return 1
  cat "$d/share/added.tsv" "$d/share/add-report.tsv"
  [ "$(grep -c '^PUT .*\.zip' "$d/log")" = 4 ] && ! grep '^DELETE' "$d/log" || return 1
  awk -F'\t' '$5 == "A new paper about trees" && $6 == "Journal of Tests" && $8 == "agent-added" && $9 == "Added by agents/CIMP" && split($10, p, " ") == 2 {n++} END {exit n != 1}' \
    "$d/share/index/items.tsv" || { grep NEW "$d/share/index/items.tsv"; return 1; }
  grep -q 'Ministry of Forests_2001_A government report.pdf' "$d/share/index/attachments.tsv" || return 1
  # an upload that stopped before its checksum was recorded is finished in the same attachment
  printf '%%PDF-1.4\nhalf\n' > "$d/research/half.pdf"; printf 'file\ttitle\tdoi\tname\n%s\tPaper 30 with a tab\t10.1/30\tHALF\n' "$d/research/half.pdf" > "$d/half.tsv"
  wenv zotero-papers add "$d/half.tsv" --apply 1; wenv zotero-papers add "$d/half.tsv" --apply 1 | tee /dev/stderr | grep -q '^1 attached' || return 1
  [ "$(grep -c HALF.pdf "$d/share/index/attachments.tsv")" = 1 ] && grep -q 'HALF.pdf.*\w\{32\}$' "$d/share/index/attachments.tsv" || return 1
  # item=new, stopped between the item and its PDF: the next run finishes that item
  printf '%%PDF-1.4\nnew2\n' > "$d/research/new2.pdf"; printf 'file\ttitle\tyear\titem\n%s\tAnother report with no author\t2003\tnew\n' "$d/research/new2.pdf" > "$d/new2.tsv"
  wenv env ZOTERO_WEBDAV_PASSWORD=wrong zotero-papers add "$d/new2.tsv" --apply 1; rm "$d/share/added.tsv"; wenv zotero-papers add "$d/new2.tsv" --apply 1 || return 1
  [ "$(grep -c 'Another report with no author' "$d/share/index/items.tsv")" = 1 ] || return 1
  wenv zotero-papers next 50 && [ "$(find "$d/share/files" -name 'NEWI*.pdf' | wc -l)" -ge 6 ]   # what was uploaded can be fetched, checksums included
}
zotero_metadata() {   # empty fields and differences are listed apart; only what still has the old value is written; it can be undone
  local m="$zp/w/share/metadata" out f
  wenv zotero-papers metadata check --find-dois || return 1; cat "$m"/*.tsv
  grep -q $'^AAAA0005\tvolume\t\t7\t' "$m/fill.tsv" && grep -q $'^AAAA0005\tpublicationTitle\tJ\tJournal of Tests\t' "$m/changes.tsv" || return 1
  grep -q $'^AAAA0007\tDOI\t\t10.5/found\t' "$m/changes.tsv" && grep -q $'^AAAA0006\t.*Something else entirely' "$m/look.tsv" || return 1
  cp "$m/changes.tsv" "$m/ok.tsv"; printf 'AAAA0005\tissue\t99\t3\tx\tx\n' >> "$m/ok.tsv"   # issue is not 99 in Zotero: left alone
  out=$(wenv zotero-papers metadata apply "$m/ok.tsv") || return 1; echo "$out"; grep -q 'applied: 2 fields on 2 items. Left alone: 1' <<< "$out" || return 1
  wenv zotero-papers metadata apply "$m/fill.tsv" || return 1
  if wenv zotero-papers metadata apply "$m/look.tsv"; then return 1; fi
  wenv zotero-papers index && awk -F'\t' '$1 == "AAAA0005" && $6 == "Journal of Tests" {n++} END {exit n != 1}' "$zp/w/share/index/items.tsv" || return 1
  for out in 1 2; do for f in "$m"/undo/*.json; do wenv zotero-papers metadata undo "$f" || return 1; done; done   # twice: the second changes nothing
  wenv zotero-papers index && awk -F'\t' '$1 == "AAAA0005" && $6 == "J" || $1 == "AAAA0007" && $7 == "" {n++} END {exit n != 2}' "$zp/w/share/index/items.tsv" || return 1
  printf 'item\tfield\told\tnew\nAAAA0005\ttags\t\tx\n' > "$m/bad.tsv"; if wenv zotero-papers metadata apply "$m/bad.tsv"; then return 1; fi
  printf 'AAAA0005\nAAAA0007\n' > "$zp/w/done.tsv"; wenv zotero-papers tag-read --items 1 && wenv zotero-papers tag-read --items 1 || return 1
  [ "$(grep -c agent-read "$zp/w/share/index/items.tsv")" = 2 ]
}
wenv() { zenv env ZOTERO_API_URL="$wurl" ZOTERO_WEBDAV_URL="$wurl/dav/zotero/" ZOTERO_CROSSREF_URL="$wurl/crossref/works" ZOTERO_SHARE="$zp/w/share" ZOTERO_DONE="$zp/w/done.tsv" \
  ZOTERO_ADD_ROOT="$zp/w/research" "$@"; }
zotero_denied() {   # the tools that lose something for good are refused by name, and exist under that name
  local t
  for t in merge_duplicates manage_collection delete_annotation; do
    grep -qx "zotero_$t" "$zp/tools" && jq -e --arg r "mcp__zotero__zotero_$t" '.permissions.deny | index($r)' "$zp/c/settings.json" && grep -q "^disabled_tools = .*\"zotero_$t\"" "$zp/c/config.toml" || return 1
  done
}
zotero_only_reads() { [ -s "$zp/log" ] && ! grep -v '^GET ' "$zp/log"; }
zotero_mcp_registered() {   # with the login in the environment only; the registered server starts offline; no value is written down
  local d="$zp/c"; mkdir -p "$d"
  zenv env CLAUDE_CONFIG_DIR="$d" node /usr/local/lib/agent/configure-claude-settings.js "$(command -v node)" || return 1
  zenv env CODEX_HOME="$d" node /usr/local/lib/agent/configure-codex-config.js || return 1
  zenv env CODEX_HOME="$d" node /usr/local/lib/agent/configure-codex-config.js || return 1   # twice: added once
  [ "$(grep -c '^\[mcp_servers.zotero\]' "$d/config.toml")" = 1 ] || return 1
  /usr/bin/python3 -I -c 'import sys, tomllib; c = tomllib.load(open(sys.argv[1], "rb")); assert "ZOTERO_API_KEY" in c["mcp_servers"]["zotero"]["env_vars"] and c["approval_policy"] == "never"' "$d/config.toml" || return 1
  if grep -rl -e test-key -e webdav-pass "$d"; then return 1; fi
  zenv /opt/zotero/venv/bin/python -I - "$d/.claude.json" > "$zp/tools" <<'PY' || return 1
import asyncio, json, os, sys
from fastmcp import Client
from fastmcp.client.transports import StdioTransport
cfg = json.load(open(sys.argv[1]))["mcpServers"]["zotero"]
async def main():
    async with Client(StdioTransport(cfg["command"], cfg["args"], env={**os.environ, **cfg["env"]})) as c:
        print("\n".join(t.name for t in await c.list_tools()))
        print(await c.call_tool("zotero_search_items", {"query": "Paper"}))
asyncio.run(asyncio.wait_for(main(), 90))
PY
  cat "$zp/tools"; grep -qx zotero_find_duplicates "$zp/tools" && grep -qx zotero_get_item_metadata "$zp/tools" && grep -q AAAA000 "$zp/tools"
}
zotero_mcp_not_elsewhere() {   # no Zotero login, no server; and it goes away when the login does
  local d="$zp/n"; mkdir -p "$d"; cp "$zp/c/.claude.json" "$zp/c/config.toml" "$d/"
  CLAUDE_CONFIG_DIR="$d" node /usr/local/lib/agent/configure-claude-settings.js "$(command -v node)" || return 1
  CODEX_HOME="$d" node /usr/local/lib/agent/configure-codex-config.js || return 1
  if grep zotero "$d/.claude.json" "$d/config.toml"; then return 1; fi
  printf '{"mcpServers": {"zotero": {"command": "mine"}}}' > "$d/.claude.json"   # the user's own server stays
  zenv env CLAUDE_CONFIG_DIR="$d" node /usr/local/lib/agent/configure-claude-settings.js "$(command -v node)" || return 1
  jq -e '.mcpServers.zotero.command == "mine"' "$d/.claude.json"
}

check "MANIFEST lists exactly the specs"            manifest_exact
check "no Ghostscript"                              no_gs
check "ocrmypdf on PATH, venv python 3.12"          ocrmypdf_venv
check "pdfinfo: at least 10 pages"                  pages_ok
check "pdftotext finds the title"                   text_ok
check "network is off"                              no_network
check "pdfimages -list"                             pdfimages -list "$S"
check "qpdf --check"                                qpdf --check "$S"
check "qpdf rebuilds a copy with its xref tail cut off"         qpdf_repairs
check "OCR of a scanned page"                       ocr_scanned_page
check "grobid installed"                            grobid_installed
check "grobid start is idempotent (also after a crash)"  start_idempotent
check "grobid listens on 127.0.0.1 only"            loopback_only
check "grobid fulltext"                             grobid_fulltext
check "grobid on a hostile file name"               grobid_hostile_name
check "grobid on image-only PDF"                    grobid_image_only
check "scan -> OCR -> GROBID"                       grobid_after_ocr
check "grobid header"                               grobid_header
check "three grobid fulltext runs at once"          grobid_three_at_once
info_jvm_rss || true
check "grobid stop"                                 grobid_stop
check "paper-search-mcp installed (import + entry point)"           paper_search_installed
check "paper-search registered for research, starts offline"        paper_search_registered_research
check "every tool that mentions Sci-Hub is denied"                  scihub_tools_denied
check "managed settings: root-owned, deny every Sci-Hub tool, same list" managed_settings_deny
check "nothing enables Sci-Hub"                                     scihub_not_enabled
check "RESEARCH_CONTACT_EMAIL reaches Unpaywall; unset still starts" contact_email_passed
check "CORE_API_KEY reaches the server; its value is in no Claude config file" core_key_passed
check "paper-search NOT registered for builders"                    paper_search_not_builder
check "unreadable .claude.json: kept, settings still written"       broken_claude_json_kept
check "zotero-papers index"                                         zotero_index
check "zotero-papers next: limit, done, failed"                     zotero_next
check "zotero-papers: when a failed paper is tried again"           zotero_retries
check "zotero-papers: a refused login or a broken server stops it"  zotero_stops
check "zotero-papers: two runs at once"                             zotero_two_runs
check "zotero-mcp: registered with the login, serves, writes no value down" zotero_mcp_registered
check "zotero-mcp: not registered without the login"                zotero_mcp_not_elsewhere
check "zotero-mcp: the tools that delete for good are denied"        zotero_denied
check "zotero-papers: what counts as the same paper or value"     python3 /tests/fixtures/zotero/check_rules.py /opt/zotero/zotero-papers
check "zotero-papers add: plan, write, carry on, nothing twice"     zotero_adds
check "zotero-papers metadata and tag-read"                         zotero_metadata
check "only GET requests were made"                                zotero_only_reads
[ "$fail" -eq 0 ] && echo "SMOKE research-offline: ALL PASSED" || { echo "SMOKE research-offline: FAILURES"; exit 1; }
