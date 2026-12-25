# Runbook: the Zotero connector

**Human procedure.** Design:
[zotero-and-paper-processor-design](../specs/2026-12-23-zotero-and-paper-processor-design.md).

`zotero_connector` is one shared container. Its agent looks after your Zotero library with
[zotero-mcp](https://github.com/54yyyu/zotero-mcp), and hands PDFs to `paper_processor`. Its Zotero key can only read until you follow "Write access".

| On the host | In `zotero_connector` | In `paper_processor` | In `research` |
|---|---|---|---|
| `ZOTERO_DIR` | `/workspace`, read-write | `index/` and `files/` at `/zotero`, read-only | `index/` at `/zotero/index`, read-only |
| `PAPER_LIBRARY_DIR` | read-only | read-write | read-only |

## Before you start

- A finished backup of your Zotero data folder and of the `zotero` folder in your WebDAV storage. The storage password can write, so the backup is
  the safeguard.
- An image published from `main` that has `zotero-mcp` in it.

## Set up

1. **1Password.** Make a vault `agent-zotero_connector` with two items. Names and fields exactly as here:

   | Item | Field | Value |
   |---|---|---|
   | `zotero` | `api-key` | a private key from <https://www.zotero.org/settings/security#applications>: library and notes access, **no write access**, no groups |
   | `zotero` | `user-id` | the number on the same page, not your username |
   | `koofr` | `username` | the storage login (Koofr: your email address) |
   | `koofr` | `password` | an app password made for this container, not the one Zotero uses |
   | `koofr` | `url` | the address in Zotero's Settings > Sync, with `https://`, ending in `/zotero/` |

   Check the Zotero key. This does not print it. `userID` must be your number, and `write` missing or `false`:

   ```bash
   unset OP_SERVICE_ACCOUNT_TOKEN; eval "$(op signin)"
   curl -s -H @<(printf 'Zotero-API-Key: %s' "$(op read 'op://agent-zotero_connector/zotero/api-key')") \
     https://api.zotero.org/keys/current | jq '{userID, access}'
   ```

2. **The service account** that lets the container read that vault and nothing else (valid 90 days; the last line must list only
   `agent-zotero_connector`):

   ```bash
   P=zotero_connector
   TOK=$(op service-account create "agent-$P" --expires-in 90d --vault "agent-$P:read_items" --raw)
   op item create --vault Personal --category "API Credential" --title "agent-$P service account" "credential[concealed]=$TOK" >/dev/null && echo saved
   unset TOK
   OP_SERVICE_ACCOUNT_TOKEN="$(op read "op://Personal/agent-$P service account/credential")" op vault list
   ```

3. **Create the config, pin the image, start it, and log in once.**

   ```bash
   git -C ~/GitHub/agent-containers pull --ff-only      # your agent-containers clone
   agent-up init --profile connector
   agent-up update zotero_connector
   agent-up up zotero_connector
   agent-up shell zotero_connector      # claude (log in), then: codex login --device-auth
   agent-up pair zotero_connector
   ```

   If your files are not on Koofr, put your storage's host in `~/.config/agent-containers/zotero_connector/allowlist` before `up`.

4. **Check it**, in `agent-up shell zotero_connector`:

   ```bash
   zotero-papers index        # "items" must be the number Zotero shows for My Library
   zotero-papers next 10      # then open a few PDFs in ZOTERO_DIR/files on the host
   zotero-papers status
   ```

   If `next` says "stopped", it says why: the storage refuses the login, the first ten papers all failed (the `url` is probably wrong), or the
   server does not answer. Papers saved before that stay. Correct the 1Password item, run `agent-up up zotero_connector`, and try again.

5. **Show it to the other two.** Add the `ZOTERO_DIR=` line from `~/.config/agent-containers/zotero_connector/project.conf` to the
   `project.conf` of `paper_processor` and of `research`, then, when each is between batches:

   ```bash
   agent-up up paper_processor
   agent-up up research
   ```

   If `PAPER_LIBRARY_DIR` is empty in the connector's `project.conf` (it was made before the processor), copy it from the processor's and run
   `agent-up up zotero_connector`. Without it, processed papers are never removed from `files/`.

## Write access

With it, the connector can add the papers in the research folders to Zotero with their PDFs, and correct titles, authors and other details.

1. **Make a fresh backup**: the Zotero data folder (close Zotero first) and the `zotero` folder in your WebDAV storage. The connector cannot undo everything.
2. **Let it read the research folders and look up DOIs.** It prints the two lines it added. If it prints `STOP`, do not go on:

   ```bash
   C=~/.config/agent-containers; Z=$C/zotero_connector
   R="$(sed -n 's/^RESEARCH_DIR=//p' $C/research/project.conf)"; R="${R:-$HOME/agent-research}"
   if [ -d "$R/_general" ] && [ ! -L "$R/_general" ]; then
     sed -i '/^RESEARCH_DIR=/d' $Z/project.conf; printf '\nRESEARCH_DIR=%s\n' "$R" >> $Z/project.conf
     grep -qx api.crossref.org $Z/allowlist || printf '\napi.crossref.org\n' >> $Z/allowlist
     grep '^RESEARCH_DIR=' $Z/project.conf; grep -x api.crossref.org $Z/allowlist
   else echo "STOP: no research folders in $R"; fi
   ```

3. **Let the key write.** On <https://www.zotero.org/settings/security#applications>, edit the connector's key and tick **Allow write access** for the
   personal library. The key itself stays the same. If you make a new key instead, put it in 1Password (`zotero`, `api-key`). The check in "Set up", step 1, now
   shows `"write": true`.
4. **Start it:** `agent-up update zotero_connector`, then `agent-up up zotero_connector`.
5. **Ask for five papers first**, look at them in Zotero after a sync, then 50, then the rest.

To stop it writing, untick **Allow write access** on the same page.

## Day to day

In its T3, for example: "Count the duplicates." or "Hand over everything in the Fire collection first, then the rest, newest first, and keep
200 waiting." It then keeps the folder filled by itself. After a restart of the container, tell it to carry on.

Supplements and second copies: `paper_processor` notes what each PDF is as it reads. After a few hundred papers, ask the connector: "Propose a tidy-up
of supplements and unclear file names." It only proposes.

## To switch it off

`agent-up stop zotero_connector`, delete the key on zotero.org and the app password in Koofr. Zotero on your computer is not affected.
Remove the `ZOTERO_DIR` lines from the other two configs, or leave them: they then keep the last index.
