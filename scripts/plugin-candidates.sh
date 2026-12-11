#!/usr/bin/env bash
# List the Claude Code plugins pinned in images/base/agent-plugins/pins.tsv and, for each, the newest
# upstream commit eligible to replace its pin. Run from the repo root; the weekly update agent reads the
# compare links and judges each move (docs/agents/update-agent.md, steps 2-5).
#   PLUGIN_PINNED<TAB><name><TAB><version|-><TAB><commit>
#   PLUGIN_NEW<TAB><name><TAB><version|-><TAB><commit><TAB><YYYY-MM-DD><TAB><compare-url>
#   PLUGIN_SKIP<TAB><name><TAB><reason>          (the pin is not behind the candidate: upstream rewrote history)
# Eligible = on the repo's default branch, committed at least UPDATE_COOLDOWN_DAYS (default 2) ago, the newest
# such commit, with the pin as its ancestor. track=version also needs that commit's plugin.json version to be
# a strict x.y.z different from the pin's; track=commit takes the newest eligible commit.
# Env: UPDATE_COOLDOWN_DAYS, UPDATE_NOW (epoch seconds; tests pin it), PINS (default the repo's pins.tsv).
# Upstream responses are untrusted data: only shas, dates and versions matching strict patterns are printed.
set -euo pipefail

COOLDOWN_DAYS=${UPDATE_COOLDOWN_DAYS:-2}
NOW=${UPDATE_NOW:-$(date +%s)}
PINS=${PINS:-images/base/agent-plugins/pins.tsv}
case $COOLDOWN_DAYS$NOW in *[!0-9]*|'') echo "plugin-candidates: UPDATE_COOLDOWN_DAYS and UPDATE_NOW must be integers" >&2; exit 1 ;; esac
CUTOFF=$((NOW - COOLDOWN_DAYS * 86400))
SHA_RE='^[0-9a-f]{40}$'
SEMVER='^[0-9]+\.[0-9]+\.[0-9]+$'
die(){ echo "plugin-candidates: $*" >&2; exit 1; }
[ -f "$PINS" ] || die "no $PINS"

pinned=() newl=()
while IFS=$'\t' read -r name repo commit version track extra || [ -n "$name" ]; do
  case $name in '#'*|'') continue ;; esac
  [ -z "${extra:-}" ] && [[ $repo =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]] && [[ $commit =~ $SHA_RE ]] \
    && [[ $track == version || $track == commit ]] || die "malformed line for '$name' in $PINS"
  pinned+=("PLUGIN_PINNED"$'\t'"$name"$'\t'"$version"$'\t'"$commit")

  branch=$(gh api "repos/$repo" --jq .default_branch) || die "$name: cannot read $repo"
  [[ $branch =~ ^[A-Za-z0-9._/-]+$ ]] || die "$name: odd default branch for $repo"
  # newest first; keep the first commit at or before the cutoff
  cand="" cdate=""
  while IFS=$'\t' read -r sha date; do
    [[ $sha =~ $SHA_RE ]] || continue
    ep=$(date -u -d "$date" +%s 2>/dev/null) || continue
    if [ "$ep" -le "$CUTOFF" ]; then cand=$sha cdate=$(date -u -d "@$ep" +%Y-%m-%d); break; fi
  done < <(gh api "repos/$repo/commits?sha=$branch&per_page=100" --jq '.[] | "\(.sha)\t\(.commit.committer.date)"') \
    || die "$name: cannot list commits of $repo"
  [ -n "$cand" ] && [ "$cand" != "$commit" ] || continue

  status=$(gh api "repos/$repo/compare/$commit...$cand" --jq .status) || die "$name: cannot compare $repo"
  if [ "$status" != ahead ]; then newl+=("PLUGIN_SKIP"$'\t'"$name"$'\t'"pin is not an ancestor of $cand (compare: ${status//[^a-z]/})"); continue; fi

  nv=-
  if [ "$track" = version ]; then
    nv=$(gh api "repos/$repo/contents/.claude-plugin/plugin.json?ref=$cand" -H 'Accept: application/vnd.github.raw' | jq -r '.version // ""') \
      || die "$name: cannot read plugin.json at $cand"
    [[ $nv =~ $SEMVER ]] || { newl+=("PLUGIN_SKIP"$'\t'"$name"$'\t'"no x.y.z version in plugin.json at $cand"); continue; }
    [ "$nv" != "$version" ] || continue
  fi
  newl+=("PLUGIN_NEW"$'\t'"$name"$'\t'"$nv"$'\t'"$cand"$'\t'"$cdate"$'\t'"https://github.com/$repo/compare/$commit...$cand")
done < "$PINS"

printf '%s\n' "${pinned[@]}"
[ "${#newl[@]}" -eq 0 ] || printf '%s\n' "${newl[@]}"
