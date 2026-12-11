#!/usr/bin/env bash
# Container start (as agent, from agent-init): install the Claude Code plugins pinned in the image, and
# reinstall any whose pinned commit changed since the last start. NEVER fails: logs and exits 0.
#
# Why reinstall: Claude Code copies a plugin into $CLAUDE_CONFIG_DIR/plugins/cache/ at install and decides
# updates by the plugin's version string, so a new commit with the same version (PE/AI is always 0.1.0)
# would never reach a container. The commit each plugin was installed from is recorded in
# $CLAUDE_CONFIG_DIR/plugins/agent-plugin-pins (one "<plugin id> <commit>" per line).
# It also retires, once, the unpinned GitHub marketplaces containers used before 2026-12.
# Env (tests only): AGENT_PLUGINS_DIR (default /opt/agent-plugins), PE_AI_DIR (default /opt/reference/pe-ai).
set -uo pipefail
log(){ printf '[agent-init] %s\n' "$*"; }
PLUGINS="${AGENT_PLUGINS_DIR:-/opt/agent-plugins}"
PEAI="${PE_AI_DIR:-/opt/reference/pe-ai}"
CFG="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
MARK="$CFG/plugins/agent-plugin-pins"
INSTALLED="$CFG/plugins/installed_plugins.json"
PE_AI_PLUGINS=(shared-conventions spades-toolkit-suite landr-suite)

[ -f "$PLUGINS/pins.tsv" ] || { log "WARN $PLUGINS/pins.tsv missing: plugins not installed"; exit 0; }
pin_of(){ awk -F'\t' -v n="$1" '$1==n {print $3}' "$PLUGINS/pins.tsv"; }
is_installed(){ [ -f "$INSTALLED" ] && jq -e --arg id "$1" '.plugins | has($id)' "$INSTALLED" >/dev/null 2>&1; }

# Marketplaces: both are local folders in the image. `update` re-reads them, so a new image's catalog is seen.
for m in "$PEAI:predictiveecology-ai" "$PLUGINS:agent-plugins"; do
  dir="${m%%:*}" name="${m##*:}"
  claude plugin marketplace add "$dir" >/dev/null 2>&1 || true
  claude plugin marketplace update "$name" >/dev/null 2>&1 || log "WARN marketplace $name ($dir) not available"
done

# Retire the GitHub marketplaces of the old setup (unpinned, never updated). Harmless when already gone.
for old in superpowers@superpowers-marketplace claude-hud@claude-hud message-timestamps@zoharbabin-claude-tools; do
  ! is_installed "$old" || { claude plugin uninstall "$old" >/dev/null 2>&1 && log "retired plugin: $old (now pinned in the image)"; }
done
for m in superpowers-marketplace claude-hud zoharbabin-claude-tools; do
  claude plugin marketplace remove "$m" >/dev/null 2>&1 && log "retired marketplace: $m"
done

# Every plugin and the commit it must come from.
want=()
pe="$(pin_of pe-ai)"
for p in "${PE_AI_PLUGINS[@]}"; do want+=("$p@predictiveecology-ai $pe"); done
while IFS=$'\t' read -r name _ commit _; do
  case $name in '#'*|''|pe-ai) continue ;; esac
  want+=("$name@agent-plugins $commit")
done < "$PLUGINS/pins.tsv"

mkdir -p "$(dirname "$MARK")"; touch "$MARK"
for w in "${want[@]}"; do
  id="${w% *}" commit="${w#* }"
  if [ -z "$commit" ]; then log "WARN no pinned commit for $id"; continue; fi
  if grep -qxF "$id $commit" "$MARK" && is_installed "$id"; then continue; fi
  ! is_installed "$id" || claude plugin uninstall "$id" >/dev/null 2>&1 || true
  if claude plugin install "$id" >/dev/null 2>&1; then
    { grep -v "^$id " "$MARK" || true; printf '%s %s\n' "$id" "$commit"; } > "$MARK.tmp" && mv "$MARK.tmp" "$MARK"
    log "plugin: $id at ${commit:0:12}"
  else
    log "WARN plugin install failed: $id"
  fi
done
exit 0
