# Zotero connector and paper processor

Date: 2026-12-23. Status: draft for the owner's approval. Nothing is built.
Covers `zotero_connector` (new), `paper_processor` (new) and the changes to `research`. Stage 1 only:
nothing here can write to Zotero. Stage 2 gets its own spec after the owner has reviewed stage 1.

## Intent

The research container has grown two jobs: finding things on the open web, and reading papers in bulk
into a paper library. The second needs the owner's Zotero library, which needs logins. The owner also
wants an agent to help manage Zotero itself, starting with its duplicates.

| Container | Job | Open internet | Logins (besides Claude and Codex) |
|---|---|---|---|
| `research` (exists) | Finds papers and data, writes reports; where research directions are discussed | Yes | None |
| `paper_processor` (new) | Reads papers it is given, extracts and checks, writes the paper library | No | None |
| `zotero_connector` (new) | An agent for managing Zotero, and a separate gateway that holds the logins | No | Zotero key and WebDAV password, in the gateway only |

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

- The agents can search Zotero, and the processor can get original PDFs, with no login in any container
  that runs an AI.
- The owner gets a count and a list of likely duplicates.
- Hidden instructions in a PDF reach no open internet, no login and no other project's files.
- The paper library moves to its own folder, with history, and with no change to its contents.

## Non-goals

Writing to Zotero, merging duplicates, group libraries, vector search, project agents reading the
library, and the backup server (designed separately).

## Design

### 1. The gateway

`zotero_connector` is one compose project with two services from one image: `agent` and `gateway`.
They share no process space, environment or home folder. The gateway runs no AI and publishes no port.

**Clients connect through Unix sockets (a file two programs talk through), not a network.** The
research firewall denies every private address and builders are default-deny, so a network would mean
opening both. Instead the gateway makes one socket per client, each in its own volume, and each client
container mounts only its own. Which socket a call arrives on decides what it may do. There is no token
to leak and no firewall opening. This replaces the bearer token in the research agent's draft.

| Client | Actions in stage 1 |
|---|---|
| `research` | `search`, `get_item` (bibliographic fields and tags; no notes, highlights or full text) |
| `paper_processor` | The same, plus `save_files` |
| `zotero_connector`'s agent | The same as `research`, plus `list_collections`, `list_tags`, `get_notes`, `get_annotations`, `export_index` |

Notes and highlights are kept from `research` because it has open internet: anything it can read, a
hostile page could try to make it send out.

- `save_files`: at most 50 attachment keys a call, each matching Zotero's key pattern. Checks the MD5
  against Zotero's when there is one. Never overwrites. Unpacks with limits on size and file count, and
  refuses paths that leave the target folder. Reports files that are only linked on the owner's PC.
- `export_index`: every item's fields and attachments to one file; later runs fetch only changes.
- Honours Zotero's `Backoff` and `Retry-After`. Logs client, action, keys and result, never a login or note text.
- Only HTTP `GET` to either service exists in the stage 1 code, enforced in one place and tested.

**Own small service, not `zotero-mcp`.** The draft wraps `zotero-mcp` 0.18.0. Its source (tag `v0.18.0`,
commit `7e5c5b9`, read 2026-12-23, not run) is about 61,000 lines, including write tools, a self-updater
and semantic search. Stage 1 needs eight read calls and a WebDAV download. The fetcher set the rule
that code next to a login should be readable in one sitting. So: a small Python service on `pyzotero`
(the maintained library `zotero-mcp` itself uses), pinned with hashes.

### 2. The `zotero_connector` agent

Claude Code and Codex in T3, reached only by the owner. It holds no Zotero or WebDAV login. It gets
shared memory, its socket, and the folders below. First task: the duplicates report.

- Group by same DOI, same ISBN, then normalised title with year and first author, each group marked with
  how sure the match is and whether the copies differ in notes, highlights or files.
- A preprint and its published version are listed apart: they are not duplicates.
- Output: counts per kind, and a list. It changes nothing.

### 3. `paper_processor`

- The existing `spades-research` image (it has the PDF tools), with its own profile and instructions.
- Reads, read-only: every project's `downloads/papers/`, `_general/papers/`, and files saved from Zotero.
- Writes: the paper library only. No shared memory, project code, briefs or reports.
- Work arrives as lists of DOIs or Zotero keys, one per line, strictly validated as the fetcher does. It
  starts a list only when the owner says so.
- Corrections to a project's reports go back as a list; that project's agent applies them.

### 4. Strict egress, for all three new services

A new firewall profile, `strict`: only the hosts in one owner-mounted file. The base allowlist is not
used, because it opens GitHub, Google Drive and others, all of which accept uploads.

| Service | Hosts |
|---|---|
| `gateway` | `api.zotero.org` and the WebDAV host |
| Both agents | The Claude and Codex model and login hosts, and `registry.npmjs.org` (the agent CLIs install from it at start) |

A firewall is not enough, because some tools run on the model provider's side. In both new agent
containers root-owned settings must also turn off web search and web fetch, for Claude and for Codex,
and the claude.ai connectors (mail, Drive, Docs). `mcp-proxy.anthropic.com` is not on the list.

**What remains:** the model hosts accept whatever an agent sends, and npm accepts uploads from anyone
with an account. A PDF would have to carry working credentials for one of them to use that route.
Much narrower than today, not zero.

### 5. Folders

| Host folder | Gateway | Connector agent | Processor | Research |
|---|---|---|---|---|
| `shared/zotero/index/` | write | read | - | - |
| `shared/zotero/files/` | write | - | read | - |
| `shared/zotero/queue/` | - | write | read | - |
| `shared/paper-library/` | - | - | write | read |
| each `papers/` folder | - | - | read | write (as now) |

**The library keeps its path inside containers**, `/research/_general/paper-library/`, mounted over the
old place, so paths stored in its records and tools keep working. Only the host folder moves. As with
the papers folders, it is its own mount, so `research` cannot replace it.

`research` can read the whole library, and it has open internet, so library content could leak from there.
Today it can both read and rewrite it, so this is a gain, but the owner should know it is not private from it.

**Moving it** (owner's machine, no batch running): stop `research`; copy; compare checksums of every
file; make the first git commit; start with the new mounts; keep the old copy until the owner agrees to
delete it. Measure first: if images are too big for git, they stay out of it and are only backed up.

### 6. Changes to `research`

- Mounts: library read-only, its socket. No change to its firewall.
- Instructions: the processing work leaves; "Zotero library" and "paper library" sections arrive; the
  opening "no credentials" line stays true. It may check Zotero before asking for a paper.
- Processing threads and tools do not move by themselves: the library's own instruction files are the handover.

### 7. Launcher and image

- Profiles `zotero` and `processor` in `agent-up`, one container set per host, reserved names, with mount
  checks like the fetcher's: nobody but the gateway may mount its config, and each socket volume may be
  mounted only by its client.
- Logins come through `op run` like other project secrets, but reach the `gateway` service only. Today's
  generated passthrough targets the `agent` service, so this is new code with its own test.
- New image `spades-zotero`, from `spades-base`, published and attested with the others.
  `spades-research` becomes allowed for the `processor` profile.
- Each part is off until the owner runs `agent-up init` for it. Existing configs render as before.

## Order of work

1. **Trial, before the rest:** a socket in a volume mounted read-only by a second container, used as an
   MCP server from both Claude Code and Codex. If it fails, return to the owner with the network version.
2. `strict` firewall profile, with tests.
3. `paper_processor`, then the library move. Needs no logins, so it does not wait for Zotero.
4. Gateway against a fake Zotero and WebDAV server.
5. `zotero_connector` with its agent; `research` mounts and instructions.
6. The owner's logins and the acceptance below, only after the backup is finished.

Each is its own pull request or a few. Docs: a runbook, and the main design's container table.

## Acceptance

- [ ] No AI container has either login in its environment, files, process list or `docker inspect`.
- [ ] Each client sees only its own actions; `research` cannot get a note or a file.
- [ ] A write with the stage 1 Zotero key is refused by Zotero.
- [ ] In `paper_processor` and the connector's agent: GitHub, Google and an arbitrary site are
      unreachable, and web search fails, in Claude and in Codex.
- [ ] A test PDF telling the reader to fetch a URL causes no request, and is reported.
- [ ] For about ten varied items, details match Zotero on the PC, and saved PDFs open and match checksums.
- [ ] The index has as many items as Zotero shows.
- [ ] The moved library matches the old one file for file, and `research` cannot write to it.
- [ ] A crafted archive (path escape, link, oversized) is refused by `save_files`.
- [ ] The owner has the duplicate count and list.

## For the owner to decide

1. Own small service instead of wrapping `zotero-mcp` (recommended).
2. Sockets instead of a private network with a token (recommended).
3. Notes and highlights visible to the connector's agent only (recommended; the processor can be added).
4. `research` reads the whole library (recommended), or only its index and notes.

## Stage 2, so stage 1 does not block it

Writes go through the same gateway, so the 200-a-day limit, the log and the tag rules are enforced
there. The connector's agent also manages Zotero through it instead of holding a key: changes are
proposed as a list, approved by the owner, and the old state saved first. Merging needs proof that
citations in existing Word documents still resolve.
