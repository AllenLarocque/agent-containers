# agent-containers

Layered, pinned dev-container images and a per-project template for AI-assisted
SpaDES work.

```
spades-base   OS, fixed-UID user, agent CLIs, egress firewall, R + Require/SpaDES.project,
 │            GDAL/GEOS/PROJ (every SpaDES module needs terra)
 ├─ spades-gis   NetCDF/HDF5, GDAL CLI
 │   └─ spades-research  spades-gis + PDF suite (research container only)
 └─ spades-bio   mafft, cutadapt, fasttree, conda envs (PICRUSt2, scikit-learn)
```

Projects don't build images: each one references an image **by digest** from its own
`compose.yaml`, which lives with its allowlist and 1Password references in the owner's
`~/.config/agent-containers/<project>/`, outside the agent-writable project folder. Start and
manage containers with `bin/agent-up` (see `project-template/README.md`).

**Update day:** turn off auto-update for the T3 phone and desktop apps. Merge the update PR, wait
for the `publish` run it triggers to finish, then run `bin/agent-up update --all` (it checks your
1Password sign-in first, pulls `main` itself, and pins only an image GitHub attests `publish` built
on `main`; it needs `gh auth login` on the host), re-add the environments it lists (after a T3
protocol change), then update the apps. Details: `project-template/README.md`.

**Claude logins:** a `/login` lasts a fixed ~28 days. `bin/agent-logins install-timer` (once, on the
host) records every container's sign-in end date each Monday, and the weekly update agent opens the
issue `logins: Claude Code sign-ins ending soon` about 10 days before one ends: run `/login` in the
containers it names. Containers outside agent-up (other compose projects) go one per line in
`~/.config/agent-containers/logins-extra`. `bin/agent-logins check` shows the dates now.

**Paper fetcher:** a third, shared container, `fetcher`, fetches the papers the research bot lists
by DOI with a sandboxed browser (no agent, no tokens). Papers behind a bot check or your library
login wait for you: `agent-up fetch status | view | check <host> | login | retry`. Setup, risks and
every message: `docs/runbooks/paper-fetcher.md`.

Status: **Phase 1 in progress** (PR #3). See `docs/specs/2026-10-03-agent-containers-design.md`.
