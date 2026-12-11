#!/usr/bin/env bash
# Build time (root): fetch every plugin in pins.tsv at its pinned commit, check it, and write the local
# marketplace that agent-init installs from. Fails the build on any mismatch.
#   fetch-plugins.sh <pins.tsv> <plugins-dir> <pe-ai-dir>
# <plugins-dir> gets one folder per plugin, .claude-plugin/marketplace.json ("agent-plugins") and a copy of
# pins.tsv; <pe-ai-dir> gets PredictiveEcology/AI (its own marketplace, "predictiveecology-ai").
# GITHUB_BASE (default https://github.com) is for the tests only.
set -euo pipefail
PINS="$1" OUT="$2" PEAI="$3"
BASE="${GITHUB_BASE:-https://github.com}"
die(){ echo "fetch-plugins: $*" >&2; exit 1; }

mkdir -p "$OUT/.claude-plugin"
entries=()
n=0
while IFS=$'\t' read -r name repo commit version track extra || [ -n "$name" ]; do
  case $name in '#'*|'') continue ;; esac
  [ -z "${extra:-}" ] || die "$name: too many columns"
  [[ $name =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || die "bad plugin name '$name'"
  [[ $repo =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]] || die "$name: bad repo '$repo'"
  [[ $commit =~ ^[0-9a-f]{40}$ ]] || die "$name: commit must be a full 40-character sha"
  [[ $version == - || $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$name: version must be x.y.z or -"
  [[ $track == version || $track == commit ]] || die "$name: track must be version or commit"
  [[ $track == commit || $version != - ]] || die "$name: track=version needs a version"
  if [ "$name" = pe-ai ]; then dest="$PEAI"; else dest="$OUT/$name"; fi
  [ ! -e "$dest" ] || die "$name: $dest already exists (duplicate line?)"
  git init -q "$dest"
  git -C "$dest" fetch -q --depth 1 "$BASE/$repo.git" "$commit" || die "$name: cannot fetch $repo at $commit"
  git -C "$dest" checkout -q FETCH_HEAD
  [ "$(git -C "$dest" rev-parse HEAD)" = "$commit" ] || die "$name: HEAD is not $commit"
  if [ "$name" = pe-ai ]; then
    [ -f "$dest/.claude-plugin/marketplace.json" ] || die "pe-ai: no .claude-plugin/marketplace.json at $commit"
  else
    [ -f "$dest/.claude-plugin/plugin.json" ] || die "$name: no .claude-plugin/plugin.json at $commit"
    got="$(jq -r '.name // ""' "$dest/.claude-plugin/plugin.json")"
    [ "$got" = "$name" ] || die "$name: plugin.json names '$got'"
    if [ "$version" != - ]; then
      got="$(jq -r '.version // ""' "$dest/.claude-plugin/plugin.json")"
      [ "$got" = "$version" ] || die "$name: pins.tsv says version $version, plugin.json at $commit says '$got'"
    fi
    entries+=("$name")
  fi
  [ "$name" = pe-ai ] || rm -rf "$dest/.git"   # plugins: the commit is in pins.tsv. pe-ai keeps .git (the reading copy)
  n=$((n+1))
done < "$PINS"
[ "$n" -gt 0 ] || die "no plugins in $PINS"

printf '%s\n' "${entries[@]}" | jq -R . | jq -s '{
  name: "agent-plugins",
  owner: {name: "agent-containers"},
  metadata: {description: "Third-party Claude Code plugins pinned by agent-containers (images/base/agent-plugins/pins.tsv)"},
  plugins: map({name: ., source: ("./" + .)})
}' > "$OUT/.claude-plugin/marketplace.json"
cp "$PINS" "$OUT/pins.tsv"
echo "fetch-plugins: $n pinned ($(printf '%s ' "${entries[@]}")+ pe-ai)"
