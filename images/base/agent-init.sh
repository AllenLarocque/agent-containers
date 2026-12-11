#!/usr/bin/env bash
# Runs as `agent` at container start (after the firewall). Idempotent. NEVER fails the start:
# every step is guarded and the script always exits 0, logging what it could not do.
set -uo pipefail
log(){ printf '[agent-init] %s\n' "$*"; }
export CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}" CODEX_HOME="${CODEX_HOME:-$HOME/.codex}"
mkdir -p "$CLAUDE_CONFIG_DIR" "$CODEX_HOME"

# 0. The agent CLIs themselves (not in the image; see install-agent-cli.sh): every tool with a spec.
#    Claude's plugins and settings below need claude.
for spec in /usr/local/lib/agent/clis/*/; do
  t=$(basename "$spec")
  /usr/local/bin/install-agent-cli "$t" || log "WARN $t NOT installed: it is unavailable in this container (and anything below that needs it)"
done

# 1. Plugins, all pinned in the image (images/base/agent-plugins/pins.tsv): PE/AI from /opt/reference/pe-ai
#    (same commit as the reading copy), the rest from the local marketplace /opt/agent-plugins. Reinstalls a
#    plugin whose pinned commit changed; retires the old unpinned GitHub marketplaces once.
bash /usr/local/lib/agent/install-plugins.sh || log "WARN plugin setup failed"

# 2. Settings. Claude: statusLine, no hooks. Codex: no analytics, no update check, the container is the sandbox.
#    Runs before the entrypoint's `agent-t3 start`, so T3 reads the corrected settings.
node /usr/local/lib/agent/configure-claude-settings.js "$(command -v node)" || log "WARN settings not written"
node /usr/local/lib/agent/configure-codex-config.js || log "WARN codex config not written"
# T3: Codex setup "existing" (the pinned codex + ~/.codex login), never T3's own unpinned "managed" one.
if pgrep -f '^t3 serve' >/dev/null 2>&1; then
  log "NOTE T3 is running: its Codex setup is checked at the next container start"
else
  node /usr/local/lib/agent/configure-t3-settings.js || log "WARN T3 settings not written"
fi

# 3. GitHub: gh reads GH_TOKEN (tier A, scoped agent token) directly; make git use gh.
if [ -n "${GH_TOKEN:-}" ]; then
  gh auth setup-git >/dev/null 2>&1 && log "git uses gh credentials (agent identity)" || log "WARN gh setup-git failed"
  # Commit as the agent account (its GitHub no-reply address), unless an identity is already set.
  if [ -z "$(git config --global user.email 2>/dev/null)" ]; then
    if who=$(gh api user --jq '"\(.login) \(.id)"' 2>/dev/null) && [ -n "$who" ]; then
      login=${who% *}; uid=${who#* }
      git config --global user.name "$login" \
        && git config --global user.email "${uid}+${login}@users.noreply.github.com" \
        && log "git identity: $login <${uid}+${login}@users.noreply.github.com>"
    else
      log "WARN could not read the agent's GitHub identity; set git user.name/user.email by hand"
    fi
  fi
else
  log "NOTE: no GH_TOKEN — GitHub write access disabled in this container"
fi
exit 0
