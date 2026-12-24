# Zotero connector and paper processor

Date: 2026-12-23. Status: draft 2 for the owner's approval,
revised after reviews by Codex and Fable. Nothing is built.
Covers `zotero_connector` and `zotero_gateway` (new), `paper_processor` (new) and the changes to `research`. Stage 1 only:
nothing here can write to Zotero. Stage 2 gets its own spec after the owner has reviewed stage 1.

## Intent

The research container has grown two jobs: finding things on the open web, and reading papers in bulk
into a paper library. The second needs the owner's Zotero library, which needs logins. The owner also
wants an agent to help manage Zotero itself, starting with its duplicates.

| Container | Job | Open internet | Zotero or WebDAV login |
|---|---|---|---|
| `research` (exists) | Finds papers and data, writes reports; where research directions are discussed | Yes | None |
| `paper_processor` (new) | Reads papers it is given, extracts and checks, writes the paper library | No | None |
| `zotero_connector` (new) | The owner's agent for managing Zotero | No | None |
| `zotero_gateway` (new) | A small program, no AI, that the other three call | No | Both |

## Decided by the owner (2026-12-23)

- Split processing from web research; the names above; an agent in `zotero_connector`.
- The research container never talks to an agent that manages Zotero, only to a program with fixed actions.
- Zotero Web API for the library, WebDAV for the files. Read-only first.
- Duplicates: count them, then decide. No merging in stage 1.
- The paper library is the one home for summaries. Zotero later gets a tag and a short note.
- Tags `agent-added` and `agent-processed`. No "Agent inbox" collection. 200 writes a day at first (stage 2).
- The WebDAV password can also write, because the provider has no read-only kind. Accepted, with a
  backup made before first use.

## Goals

- The agents can search Zotero, and the processor can get original PDFs, with no Zotero or WebDAV login
  in any container that runs an AI.
- The owner gets a count and a list of likely duplicates.
- A PDF with hidden instructions is read where there is no open internet, no Zotero login and no project code.
- The paper library moves to its own folder, with history, and with no change to the papers' records.

## Non-goals

Writing to Zotero, merging duplicates, group libraries, vector search, project agents reading the
library, and the backup server (designed separately).

## Design

### 1. The gateway

Its own single-service project, like the fetcher: no AI, no T3, no published port, its own entry point.
(Draft 1 put it beside the agent in one project; the launcher assumes one service per project.)

**Clients connect through Unix sockets (a file two programs talk through), not a network.** The
research firewall denies every private address and builders are default-deny, so a network would mean
opening both. The gateway makes one socket per client, each in its own volume. Each client mounts only
its own, read-only, and the socket a call arrives on decides what it may do. The gateway never follows
links in those folders. Claude Code and Codex speak to a small stdio adapter in the client, which
passes bytes to the socket. This replaces the network and bearer token in the owner's brief.

| Client | Actions in stage 1 |
|---|---|
| `research` | `search`, `get_item` |
| `paper_processor` | The same, plus `save_files` from an approved list |
| `zotero_connector` | The same as `research`, plus `list_collections`, `list_tags`, `get_notes`, `get_annotations`, `export_index`, `propose_list` |

- **`search` and `get_item`** match and return bibliographic fields only: title, creators, year, DOI, ISBN,
  publication, abstract, item type, key, and whether the item has a file or the tags `agent-added` and
  `agent-processed`. Never full-text search, notes, highlights, other tags or the "Extra" field. These are
  left out before counting, so a hit count cannot reveal them. `research` has open internet: anything
  it can read, a hostile page could try to make it send out.
- **Lists.** `propose_list` takes item keys, checks their form and stores the list. The owner approves it on the
  host with an `agent-up` command. `save_files` serves only items on an approved list, finds their
  attachments itself, and has a daily limit. So a tricked processor cannot pull the whole library.
- **Saving** checks the MD5 against Zotero's when there is one, never overwrites, unpacks with limits on size and
  file count, refuses paths and links that leave the target, and reports files only linked on the owner's PC.
- **`export_index`** writes a complete snapshot each time, swapped in whole. No incremental sync yet.
- **Not a general web client.** Two clients with fixed HTTPS addresses, paths built by the program, one fixed
  library, no redirects to another host, `GET` only, and error messages rewritten before they reach a
  caller. It honours `Backoff` and `Retry-After`. Logs hold client, action, keys and result only.

**Own small service, not `zotero-mcp`.** The brief wraps `zotero-mcp` 0.18.0. Its source (tag `v0.18.0`,
commit `7e5c5b9`, read 2026-12-23, not run) is about 61,000 lines, including write tools, a self-updater
and semantic search. Stage 1 needs a handful of read calls and a WebDAV download. The fetcher set the
rule that code next to a login should be readable in one sitting. So: a small Python service on
`pyzotero` (the library `zotero-mcp` itself uses), pinned with hashes.

### 2. `zotero_connector`

Claude Code and Codex in T3, reached only by the owner. **It gets no shared memory:** it reads notes and
abstracts that came from the web, and every builder reads that memory, so a hostile abstract could
otherwise reach agents that hold GitHub tokens. Its results go to a folder no other agent reads.

First task, the duplicates report. It changes nothing.

- Group by same DOI, same ISBN, then normalised title with year and first author, each group marked with
  how sure the match is and whether the copies differ in notes, highlights or files.
- A preprint and its published version are listed apart: they are not duplicates.

### 3. `paper_processor`

- The `spades-research` image (it has the PDF tools), with its own profile and instructions.
- Reads, read-only: every project's `downloads/papers/`, `_general/papers/`, and files saved from Zotero.
- Writes: the paper library only. No shared memory, project code, briefs or reports.
- Papers from Zotero come on approved lists (above). For PDFs already in the papers folders the owner names
  the list in chat; that is an instruction to the agent, not a lock.
- Corrections to a project's reports go back as a list; that project's agent applies them.

### 4. Strict egress, for the three new containers

A new firewall profile, `strict`: only the hosts in one owner-mounted file. The base allowlist is not
used, because it opens GitHub, Google Drive and others that accept uploads.

| Container | Hosts |
|---|---|
| `zotero_gateway` | `api.zotero.org` and the WebDAV host |
| `paper_processor`, `zotero_connector` | The Claude and Codex model and login hosts, and `registry.npmjs.org` (the agent CLIs install from it at start) |

In `init-firewall.sh` this is a branch of its own: today it always loads the base list, fetches GitHub's
address ranges, and aborts if GitHub is unreachable. `strict` also refuses T3 Connect, FTP and RStudio.
`agent-init` must not add the GitHub plugin marketplaces there.

Some tools run on the model provider's side, where no firewall of ours applies. Root-owned settings
turn off web search, web fetch, claude.ai connectors and Artifacts in both agent containers. Claude has a
managed settings file for this. For Codex the repository only edits a file the agent owns, so the trial must find
a root-owned equivalent. If there is none, these two containers run Claude only.

**What remains, for the owner to accept or not:**

- The agents hold Claude and Codex logins. An agent under a PDF's control could use them directly from a
  shell to ask the provider for a web search or to send text out. Settings do not stop that. It needs far
  more than today, when the same agent simply has open internet.
- The firewall allows addresses, not names, so another site on the same address is reachable.
- The processor writes the library and `research` reads it, so text can pass from a hostile PDF to an agent
  with open internet. `research` is told library text is data. That is guidance, not a lock.

### 5. Folders

| Host folder | In the container | Gateway | Connector | Processor | Research |
|---|---|---|---|---|---|
| `shared/zotero/index/` | `/zotero/index` | write | read | - | - |
| `shared/zotero/files/` | `/zotero/files` | write | - | read | - |
| `shared/zotero/lists/` | `/zotero/lists` | write | read | read | - |
| `shared/zotero/reports/` | `/zotero/reports` | - | write | - | - |
| `shared/paper-library/` | `/research/_general/paper-library` | - | - | write | read |
| each `papers/` folder | as in `research` today | - | - | read | write |

This replaces the brief's `/research/_general/zotero/` exchange folder, which put these files where
the open-internet agent could read them.

The library keeps its path inside containers, so paths stored in its records keep working. All of these get
the fetcher's full checks in `agent-up`: real folders, never links; no other container may mount them; each
is its own mount; and source, target and read-only are verified after start.

**History.** The git data (the record of every change) sits in a separate host folder that no container
mounts, and a small host command commits. Otherwise the processor could plant a setting there that runs
on the owner's machine.

**Moving the library** (no batch running):

1. Stop `research`. List the contents: sizes, links, special files, scripts, any existing git data.
2. The owner reviews the scripts and instruction files. They were written by an agent with open internet and
   will now be run by another. They move to a folder the processor sees read-only.
3. Copy the rest, compare checksums of every file, make the first commit, start with the new mounts.
4. Keep the old copy outside `research`'s reach until the owner agrees to delete it.

If images are too big for git, they stay out of it and are only backed up.

### 6. Changes to `research`

- Mounts: library read-only, its socket. No change to its firewall.
- Instructions: the processing work leaves; "Zotero library" and "paper library" sections arrive. It may
  check Zotero before asking for a paper. It still holds no Zotero or WebDAV login.

### 7. Launcher and image

- Profiles `connector`, `gateway` and `processor` in `agent-up`, one container each per host, reserved names.
- The logins come through `op run` like other project secrets and reach the gateway only.
- New image `spades-zotero`, from `spades-base`, for gateway and connector, published and attested with
  the others. `spades-research` becomes allowed for the `processor` profile.
- `up`, `update`, `status` and restart handle each profile. Existing configs render as before.
- New entry points use a fixed root-owned `PATH` and absolute program paths before the firewall is up, as
  the fetcher does.

## Order of work

1. **Trial, before the rest:** a socket in a read-only volume, used from Claude Code and Codex through the
   adapter, surviving a gateway restart; whether each CLI's web tools can be locked off; and whether a direct
   call with the stored login reaches a provider's web search. Anything that fails goes back to the owner.
2. `strict` firewall profile, with tests.
3. `paper_processor`, then the library move. Needs no Zotero login, so it does not wait for one.
4. Gateway against a fake Zotero and WebDAV server.
5. `zotero_connector`; `research` mounts and instructions.
6. The owner's logins and the acceptance below, only after the backup is finished.

Each is its own pull request or a few. Docs: a runbook, and the main design's container table.

## Acceptance

- [ ] No AI container has either login in its environment, files, process list or mounts.
- [ ] Each client sees only its own actions. A term that exists only in a note, highlight or file text gives
      `research` no hit and no changed count.
- [ ] Zotero's own `keys/current` reports the stage 1 key as read-only. (No real write is attempted.)
- [ ] Against the fake servers: nothing but `GET` is ever sent, redirects to another host are refused, and
      error messages and logs hold no login or note text.
- [ ] `save_files` refuses an item that is not on an approved list, and a crafted archive (path escape, link, oversized).
- [ ] In `paper_processor` and `zotero_connector`: GitHub, Google and an arbitrary site are unreachable,
      with the base allowlist file present; web search fails in each installed CLI, also after the agent
      edits its own settings.
- [ ] The result of a direct provider call with the stored login is recorded, and the owner has accepted it.
- [ ] A restart with a planted program early in the old `PATH` still starts the firewall first.
- [ ] `agent-up` refuses a config that mounts another client's socket, the gateway's config or the git data.
- [ ] For about ten varied items, details match Zotero on the PC, and saved PDFs open and match checksums.
- [ ] The index holds exactly the keys Zotero lists for the same population (top-level items, not trash).
- [ ] The moved library matches the old one file for file. `research` cannot write to it, and no container sees its git data.
- [ ] The owner has the duplicate count and list.

## For the owner to decide

1. Accept what remains in section 4, above all the direct use of the model logins.
2. Own small service instead of wrapping `zotero-mcp` (recommended).
3. Sockets instead of a private network with a token, and the new folders (recommended).
4. Notes and highlights visible to `zotero_connector` only (recommended).
5. `zotero_connector` without shared memory (recommended).
6. `research` reads the whole library (recommended), or only its index and notes.

## Stage 2, so stage 1 does not block it

Writes go through the same gateway, so the 200-a-day limit, the log and the tag rules are enforced
there. The connector's agent also manages Zotero through it instead of holding a key: changes are
proposed as a list, approved by the owner, and the old state saved first. Merging needs proof that
citations in existing Word documents still resolve.
