# Zotero connector and paper processor

Date: 2026-12-23. Status: draft 3 for the owner's approval. Nothing is built.

Drafts 1 and 2 (in this branch's history) had a separate gateway, private sockets, a new firewall profile and
owner approval of each list. The owner's answer: security should be good enough, not foolproof; the system must be
easy to use, maintain and adapt; and the agent should work through the library without asking. This draft is built from
parts that already exist, and drops the rest.

## Intent

| Container | Job | Open internet | Zotero login |
|---|---|---|---|
| `research` (exists) | Finds papers and data, writes reports; where research directions are discussed | Yes | No |
| `zotero_connector` (new) | An agent that manages the owner's Zotero library and hands papers to the processor | No | Yes |
| `paper_processor` (new) | Reads papers, extracts and checks, writes the paper library | No | No |

The owner wants the whole back library (about 5,000 items) processed over the coming months, whenever there are
tokens to spare, and help with duplicates.

## Non-goals

Group libraries, vector search, project agents reading the library, the backup server (designed separately).

## Design

**The containers share folders. They make no connections to each other.**

```
Zotero + WebDAV <--> zotero_connector --> shared/zotero/ --> paper_processor --> shared/paper-library/
                                               |                                        |
                                               +-------------> research <---------------+
```

### `zotero_connector`

- An ordinary builder container: Claude Code and Codex in T3, logins from 1Password, the builder firewall
  plus `api.zotero.org` and the WebDAV host, and shared memory.
- Runs `zotero-mcp` as shipped, inside the container, pinned and updated through the weekly update flow. No
  wrapper and no fork. Toolsets: the core tools plus `duplicates`.
- **Stage 1 uses a read-only Zotero key.** `zotero-mcp` has no read-only switch, so its write tools are
  listed, but Zotero refuses them.
- One script of ours, because `zotero-mcp` reads PDFs but does not save the originals. It calls `zotero-mcp`'s own
  download function and does two things: write the index of the library, and save the PDFs of the next papers.

### `shared/zotero/`

| Folder | Holds | Written by | Read by |
|---|---|---|---|
| `index/` | Every item's title, authors, year, DOI, key, tags and files. No notes or highlights | connector | processor, `research` |
| `files/` | PDFs of the papers next in line, a few hundred at a time, removed once processed | connector | processor |

`research` checks the index before asking for a paper.

### `paper_processor`

- The `spades-research` image (it has the PDF tools) with the builder profile and firewall. No GitHub
  token and no Zotero login.
- Reads the projects' papers folders and `shared/zotero/`; writes the paper library.
- **Works by itself.** The owner says once what to work on and in what order. It then takes the next papers until
  the list, or the limit given for that run, is reached. It records each paper's state, so it can stop at any point
  and carry on later. It reports what it did, and lists what it could not read instead of stopping.
- Runs start when the owner says so, or on a schedule. Nothing here can see how many tokens are left on the
  plan, so a run has a limit in papers and stops cleanly when it hits a usage limit.

### The paper library

Moves from `/research/_general/paper-library/` to `shared/paper-library/`, and keeps its path inside the
containers. The processor writes it and commits to local git; `research` reads it. The move is a copy with
checksums compared, done between batches, and the old copy stays until the owner agrees to delete it. If the images
are too big for git they stay out of it.

**Zotero is the one home for the papers themselves.** The paper library holds what was made from them: notes, readings,
full text, figures, tables and checks. Each record carries the paper's Zotero key and the PDF's checksum.
Papers now in the projects' folders are brought into Zotero in stage 2.

### `research`

Gets the index and the library read-only, and instructions for both. The processing work leaves it.

## Duplicates

Stage 1 counts and lists them with `zotero_find_duplicates`. Its merge tool moves notes, files, tags and
collections and puts the duplicates in the trash, but its code (v0.18.0) does not write the record of the old key
that lets citations in existing Word documents still find the item. So: count first, then either merge in Zotero
itself, or test the tool on an item cited in a document.

## Stage 2: writing

Decided with the owner on 2026-12-25. The Zotero key gets write access, after a fresh backup. `zotero-papers` gets three writing commands,
built on `zotero-mcp`'s own functions:

- `add` works through a list of PDFs. It finds papers that are in Zotero already by checksum, DOI and title, or title, year and author; takes the details from
  Crossref; uploads the PDF to the WebDAV storage. What it cannot match safely goes to the owner. New papers are tagged `agent-added`, in a
  collection per project. This brings in the papers the library was built from; the copies in the projects' folders stay.
- `metadata check` and `metadata apply` compare the library with Crossref. Empty fields are filled; a value that is there changes only from a list
  the owner approved; every change is logged and can be undone.
- `tag-read` tags the papers that were read.

The connector sees the research exchange read-only, and its allowlist gains `api.crossref.org`. Its instructions say what needs the owner's approval.
The key cannot enforce that; three `zotero-mcp` tools that lose something for good are denied by name. The backup and Zotero's trash are the
safeguard. Merging and renaming files are done in Zotero itself, with scripts. Notes in Zotero wait for the Obsidian work. No daily limit: the
connector starts with 5 items, then 50, and the owner looks in between.

## Security: what is kept, what is accepted

Kept: the agent on the open internet has no login and no write access to the library; the agent that reads PDFs has
no login to Zotero; stage 1 cannot change Zotero; a backup exists before first use.

Accepted: the connector's agent can see its own logins, and its WebDAV password can write to the files. The
builder firewall is not airtight. Text from a hostile PDF can reach the library and be read by other
agents, which are told to treat it as data.

## Changes in this repository

- `agent-up`: allow `spades-research` for `paper_processor`, and the shared folders as mounts.
- `zotero-mcp` in an image, pinned with hashes, and in the update flow.
- The script above, instructions for both containers, the `research` changes, one runbook.

## Order of work

1. `paper_processor` and the library move. Needs no Zotero login.
2. `zotero_connector` with the read-only key, once the backup is finished; index; duplicate count.
3. First papers from Zotero through the processor, then the back library.
4. Stage 2.

## Acceptance

- [ ] The index holds as many top-level items as Zotero shows.
- [ ] Ten varied items: details match Zotero, saved PDFs open and match their checksums.
- [ ] Zotero reports the stage 1 key as read-only.
- [ ] `research` and `paper_processor` hold no Zotero or WebDAV login.
- [ ] The moved library matches the old one file for file, and `research` cannot write to it.
- [ ] The processor works through a list of 20, is stopped halfway, and finishes it later with none done twice.
- [ ] The owner has the duplicate count.
- [ ] Stage 2: every record in the paper library has a Zotero key, and its PDF in Zotero matches the recorded checksum.

## Open

How deeply to read the back library. This sets the cost, and is the owner's choice before step 3.
