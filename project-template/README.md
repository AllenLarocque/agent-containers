# Project template (seeds for `agent-up`)

This folder is **not copied into your project by hand.** `bin/agent-up init` uses it:

| Seed | Copied to | Who edits it |
|---|---|---|
| `config/compose.yaml`, `config/project.env`, `config/allowlist` (+ `config/allowlist.bio-example` for `--image bio`) | `~/.config/agent-containers/<project>/` | you, the owner. **Never mounted** into the container, except `allowlist` (read-only) and, with `T3_CONNECT=1` or `publish` / `RSTUDIO=1` / `FTP_HOSTS`, the generated switches, RStudio password and FTP host list (read-only) |
| `repo/.github/CODEOWNERS`, `repo/.github/workflows/gitleaks.yml`, `repo/.gitignore` | the project folder (only where absent) | you; commit them. `CODEOWNERS` matters only on a repo with the main gate (`agent-containers`); the agent fence does not use it |
| `config/compose.research.yaml` | `~/.config/agent-containers/research/compose.yaml` (`init --profile research`) | you |
| `config/compose.fetcher.yaml`, `config/fetcher-seccomp.json` | `~/.config/agent-containers/fetcher/` (`init --profile fetcher`) | you (`compose.yaml`); the seccomp profile only by copying it again from here |
| `instructions/builder.md` | mounted **read-only** for every builder as Claude's managed `CLAUDE.md` and Codex's `AGENTS.md` (with `builder-shared-inputs.md` appended when `SHARED_INPUTS=1`, then `builder-research.md` when `RESEARCH=1`): the branch workflow, i.e. work on `<prefix>/<name>` branches and squash-merge into `allen-dev` | change it here (PR) |
| `instructions/research.md`, `instructions/builder-shared-inputs.md`, `instructions/builder-research.md` | `<config>/.generated/agent-instructions.md` at every `agent-up` run, mounted **read-only** as Claude's managed `CLAUDE.md` and Codex's `AGENTS.md` (research container; builders with `SHARED_INPUTS=1` or `RESEARCH=1`) | change them here (PR) |

**Why outside the project:** the project folder is the agent's read-write workspace. Anything
there could be changed by the agent, so the host never executes or reads configuration from it
(spec §2.1, §4). For the same reason the project folder must be an agent-only clone, never your
agent-containers clone or a folder containing `~/.config/agent-containers`: `agent-up up` refuses those.

## Commands (run on the host, from your agent-containers clone)

Host: Linux or WSL2 (GNU coreutils).

| Command | Does |
|---|---|
| `bin/agent-up init <project-dir> [--image gis\|bio\|base]` | creates `~/.config/agent-containers/<project>/` and adds the repo files to the project |
| `bin/agent-up init --profile research` | creates the shared research container's config (`research`) and `~/agent-research/` (see "Research container") |
| `bin/agent-up init --profile fetcher` | creates the shared paper fetcher's config (`fetcher`; see "Paper fetcher") |
| `bin/agent-up up <project>` | checks the digest, the mounts and `project.env`, then `op run ... docker compose ... up -d --force-recreate` |
| `bin/agent-up config <project>` | prints the rendered compose config: exactly what will run (no secrets needed) |
| `bin/agent-up shell <project>` | `zsh` in the container as `agent` |
| `bin/agent-up pair <project>` | prints a one-time T3 Code pairing link (`http://localhost:<T3_PORT>/pair#token=…`, valid 10 min) |
| `bin/agent-up rstudio <project>` | prints the RStudio Server address, user and password (only with `RSTUDIO=1`) |
| `bin/agent-up jobs <project> [list \| status <name> \| log <name> [-n N] [-f] \| attach [<name>] \| stop <name> [--grace S]]` | the project's long jobs (`agent-job`), without `docker exec` (see [the runbook](../docs/runbooks/long-runs.md)); `attach` and `log -f` need a terminal |
| `bin/agent-up fetch status \| view \| check <host> \| login \| retry [<host>\|login]` | the paper fetcher's controls (see "Paper fetcher" and [the runbook](../docs/runbooks/paper-fetcher.md)) |
| `bin/agent-up status \| stop \| down <project>` | `stop` keeps it stopped, even after a reboot; `down` removes the container; named volumes are kept |
| `bin/agent-inputs scan [--dry-run] \| install-timer \| remove-timer` | links identical input files read-only and reports old ones, for the builders listed in `inputs.conf` (see "Shared inputs") |

`<project>` is the project folder name, lowercased to `[a-z0-9_-]` (or `--name` at init). The
container is `<project>-agent-1`. Capitals are not allowed (Docker Compose rejects them); to change a
name later, see [Renaming a project](#renaming-a-project).

**After a reboot**, containers come back by themselves when Docker starts (`restart:
unless-stopped`): the same container, image, settings and secrets as at the last `agent-up up`, and
the firewall is set up again. A container you stopped with `agent-up stop` (or Docker Desktop's
Stop) stays stopped; start it again with `agent-up up <project>`, or Docker Desktop's Start. Turn
on Docker Desktop's "Start Docker Desktop when you sign in" so this happens without you. Containers
created before this setting existed get it at their next `agent-up up` or `agent-up update`.
After an `agent-up update` that said "updated, not started", start the project with
`agent-up up <project>` only: Docker Desktop's Start (`docker start`) brings back the OLD container
on the old image. Projects with `FTP_HOSTS` also need the FTP helper loaded after each reboot (see
[FTP uploads](#ftp-uploads-sequence-archives)).

## T3 Code

Each container runs a T3 Code server (`t3 serve`, pinned in the image, telemetry off) started by
`agent-entrypoint` after the firewall and `agent-init`.
- It is published on the HOST's loopback only: `127.0.0.1:<T3_PORT>` (from `project.conf`, unique
  per project; `init` picks the next free port from 3773). The firewall accepts container port 3773
  from the Docker gateway alone, so sibling containers and the network cannot reach it.
- First time: `agent-up pair <project>`, open the link in your browser (Windows reaches WSL's
  localhost). Each project gets its own origin, `http://<project>.localhost:<T3_PORT>` (underscores
  become hyphens), so browser sessions of different projects stay apart. The pairing persists in
  the `t3-<project>` volume. In T3, add the project by its CONTAINER path, `/workspace`.
- T3 names the environment after the container's hostname, which `agent-up` sets to the project
  name (underscores become hyphens; e.g. `spades-bioinformatics`) instead of a random container ID.
  The browser shows the new name after `agent-up up <project>`. Through T3 Connect the name is
  fixed when the environment is **linked**, so one linked earlier keeps its old name until relinked
  (see the T3 Connect gotchas).
- Phone and desktop apps: see "Phone and desktop apps (Tailscale)" below. `agent-up up` prints the
  one-time `tailscale serve` command and `agent-up pair` prints the app addresses.
- T3 drives the container's own Claude Code (your login, behind the firewall). Don't enable the
  desktop app's local environment or WSL integration: those run agents on the host, outside any sandbox.

**Upgrading a project created before T3** (its `compose.yaml` predates it). The template's
`image:` line names `spades-gis`, and `agent-up update` pins whatever image that line names, so
set it to your project's own image (`spades-base`, `spades-gis` or `spades-bio`; the `IMAGE=` line
in `project.conf` says which) before running `agent-up update`:

```bash
CFG=~/.config/agent-containers/<project>
grep '^IMAGE=' "$CFG/project.conf"   # base, gis or bio: your project's image
cp ~/GitHub/agent-containers/project-template/config/compose.yaml "$CFG/compose.yaml"
sed -i 's|/spades-gis@|/spades-<image>@|' "$CFG/compose.yaml"   # <image> = base, gis or bio (as printed above)
grep '^    image: ' "$CFG/compose.yaml"   # expect spades-<image>@sha256:REPLACE_WITH_DIGEST
agent-up update <project>   # replaces the template placeholder with the verified digest
grep -h '^T3_PORT=' ~/.config/agent-containers/*/project.conf   # ports already taken
grep -q '^T3_PORT=' "$CFG/project.conf" || echo 'T3_PORT=3773' >> "$CFG/project.conf"   # a FREE one; `up` refuses a duplicate
agent-up up <project>
```

**Upgrading a project created before Codex** (its `compose.yaml` has no `codex-config` volume, so a
Codex login would be lost at every `agent-up up`). This keeps your `image:` line (digest) and
`project.conf` (`T3_PORT`) as they are:

```bash
CFG=~/.config/agent-containers/<project>
cp "$CFG/compose.yaml" "$CFG/compose.yaml.bak"
img=$(grep -m1 '^    image: ' "$CFG/compose.yaml.bak")          # your image + digest
cp ~/GitHub/agent-containers/project-template/config/compose.yaml "$CFG/compose.yaml"
sed -i "s|^    image: .*|$img|" "$CFG/compose.yaml"
diff "$CFG/compose.yaml.bak" "$CFG/compose.yaml"   # expect only the codex lines; re-apply any edits of your own
grep '^T3_PORT=' "$CFG/project.conf"                 # must print one line (else: the T3 upgrade above)
```

Then do the [update day](#update-day) steps (the digest must include Codex).

### T3 projects

A T3 project is only a title and a folder inside the container: it decides where a new thread's
agent starts, nothing else. Every thread in a container shares its firewall, secrets and files.
**You don't add projects in the app.** At every start the container adds the missing ones:

| Your project folder (`PROJECT_DIR`, mounted at `/workspace`) | T3 projects |
|---|---|
| a git repo | `/workspace` |
| a folder of git repos | one per repo: `/workspace/<repo>` |
| neither | `/workspace` |

- A new repo in a folder of repos: `agent-up up <project>`, or without a restart
  `docker exec -u agent <project>-agent-1 agent-t3 start`.
- `agent-up status <project>` lists the T3 projects and flags any `OUTSIDE /workspace` (files there
  are lost at the next `agent-up up`) or `MISSING`.
- Nothing is removed for you, because removing a project deletes its threads:
  `agent-up shell <project>`, then `t3 project remove --force <folder>`.

Design: `docs/specs/2026-11-09-t3-projects-design.md`.

## T3 Connect (opt-in)

T3 Connect lets the T3 phone app, the desktop app and app.t3.codes reach this project's T3 server
from anywhere, with push notifications. It is two things: T3's relay (you sign in with a T3
account) and a Cloudflare Tunnel that the T3 server runs inside the container (`cloudflared`,
which T3 downloads from GitHub releases on first use and checks against a pinned sha256). It is
**off by default, per project** (decision 2026-10-09, spec §13.1).

`T3_CONNECT` takes three values: `0` (off), `1` (managed tunnel: T3's relay plus a Cloudflare
tunnel, at most 3 per T3 account) and `publish` (publish-only: notifications through T3's relay,
no tunnel; you connect over Tailscale instead). **`publish` is the recommended mode**: no tunnel
limit and no public hostname. `publish` opens `t3.codes` only (no Cloudflare edge, no port 7844).

**An image published before `T3_CONNECT=publish` support (2026-10-11) refuses it and the container fails closed.** Run
`agent-up update <project>` first (it pins the newest published image, built after that date); until then `T3_CONNECT=1` plus a
publish-only link also works.

**Publish-only first time:** `agent-up shell <project>`, then `t3 connect --headless`,
`t3 connect link --publish-only`, `t3 connect publish`, then `agent-up up <project>`.

**Migrating a project from a managed tunnel:** in the container run `t3 connect unlink` (a 5 s
timeout warning is harmless; "Revoked the relay-side environment record" means the slot is freed; if
the app still counts it: Account -> T3 Connect -> Deregister), then `t3 connect link --publish-only`,
`t3 connect publish`, set `T3_CONNECT=publish` and run `agent-up up <project>`. The app shows the
environment as "activity publishing only"; it errors until a direct route is added (see the
"Phone and desktop apps (Tailscale)" section).

What `T3_CONNECT=1` changes, and nothing else:
- the firewall allowlists `t3.codes` (relay and login: `app.`, `relay.`, `clerk.`) on ports 22/80/443
  like any entry;
- `argotunnel.com` (Cloudflare's tunnel edge) resolves, but its addresses go into a **separate**
  set that is open on **port 7844 only** (QUIC over UDP, HTTP2 over TCP). No other host gets 7844,
  and the edge gets no other port. IPv6 stays closed (`TUNNEL_EDGE_IP_VERSION=4` in the container);
- the relay's tracing host is **not** allowlisted: its traces are dropped.

The switch is yours, not the agent's: it lives in `project.conf` on your host, and `agent-up`
mounts it read-only into the container, where the root firewall reads it at start. The agent can
neither turn it on nor off (re-running the firewall reads the same mounted file).

**Enable** (the T3 login persists in the `t3-<project>` volume, so steps 3–4 are once only):

1. Add `T3_CONNECT=1` to `~/.config/agent-containers/<project>/project.conf` (it may already
   say `T3_CONNECT=0`: change that line).
2. `agent-up up <project>`. `docker logs <project>-agent-1` shows `T3 Connect: ON`.
3. `agent-up shell <project>`, then in the container:
   ```bash
   t3 connect --headless   # device-code login: open the printed link on your phone or host, enter the code
   t3 connect publish      # push notifications / Live Activities (off unless you enable them)
   ```
   If it offers to install a background service, decline: the container starts the server itself.
4. `agent-up up <project>` again: the server links at start (it downloads `cloudflared` into the
   volume the first time). Check with `t3 connect status` in the container.

**Phone / desktop:** sign in to T3 Connect with the same account and choose this project's
environment. For notifications: Settings → Notifications → **Device Notifications**. Activity
publishing must be on for the environment (`t3 connect publish` above); the matching switch in the
apps is *to be confirmed on first use*.

**T3 Connect gotchas** (first real use, 2026-10-09):
- `t3 connect --headless` may ask whether to install a **background service**, and that prompt
  blocks. Answer **n** (the container starts the server itself), then run `t3 connect publish` and
  `agent-up up <project>`.
- Approve the device code with the **same T3 account** the apps use. Two T3 accounts can share an
  email with different sign-in methods (e.g. Google vs. email code), and a browser that is already
  signed in may skip the code prompt and approve with whichever account it holds.
- A newly linked environment may only appear in the **phone app** after signing out of T3 Connect
  and back in.
- Keep the apps' **"GitHub routing" OFF**: it shares GitHub access across environments, which
  crosses the per-project isolation (each project has its own scoped token).
- T3 may offer **no 2FA of its own**: protect the account behind your sign-in method instead (e.g.
  Google 2-Step Verification).
- Right after `agent-up up`, `t3 connect status` may still say *pending*. Check
  `~/.t3/serve.log` in the container for `tunnel connection registered`.
- **Renaming a linked environment** (e.g. one linked before `agent-up` set readable hostnames): the
  relay stores the name only at link time; restarts and `t3 connect publish` don't update it. In
  the container: `t3 connect unlink` (a "could not stop its tunnel" timeout warning is harmless;
  unlink also turns exposure and publishing OFF), then `t3 connect link`, `t3 connect publish`, and
  `agent-up up <project>`. The T3 login, the environment ID and your threads are kept.
- After a relink the phone may say **"Failed to fetch remote environment endpoint"** for several
  minutes while the PC app already works (the new tunnel address propagating). Wait ~10 minutes
  before debugging.

**Disable:** `t3 connect unlink` in the container (keeps the T3 login; `t3 connect logout` also
clears it), then `T3_CONNECT=0` in `project.conf` and `agent-up up <project>`. Unlink first:
without it, the server keeps trying to reach the relay, which the firewall now blocks.

**Upgrading an existing project:** nothing to do to keep it off (a `project.conf` without
`T3_CONNECT` means 0). To opt in, add the line `T3_CONNECT=1` to its `project.conf` and follow
the steps above; the image must be one that includes T3 Connect support (run
`agent-up update <project>`: `latest` was published after this change).

## Phone and desktop apps (Tailscale)

The T3 phone and desktop apps connect straight to the container's T3 server (the `publish` mode of
T3 Connect only sends notifications). The phone reaches it over your tailnet via Tailscale Serve;
the desktop app on the host PC uses `localhost`.

**One time, shared:** create `~/.config/agent-containers/agent-up.conf` with your machine's tailnet
name (from `tailscale status` or the Tailscale admin console):

```
TAILSCALE_HOST=<machine>.<tailnet>.ts.net
```

`agent-new` also reads `MACHINE_USER=<machine-user-login>` from this file (docs/runbooks/new-project.md).

**GitHub wiring.** `agent-new protect <owner>/<repo>...` sets a repo up so that the machine user can write only to branches with an allowed prefix and to `allen-dev` (the rulesets `agent-fence` and `agent-fence-tags`; it also creates `allen-dev` with its ruleset `agent-working-branch`, and makes sure merged branches are not deleted automatically), and `agent-new verify <project>` proves it as the machine user (it should end with `FENCE VERIFIED`). The model, the rollout order and the main gate that `agent-containers` keeps (`--main-gate`) are in docs/runbooks/machine-user-and-rulesets.md; the daily routine is in docs/runbooks/branch-workflow.md.

**Per project:**
1. `agent-up up <project>` prints the command, e.g.
   `tailscale serve --bg --https=8442 3773`. Run it once in Windows PowerShell (Tailscale runs on the
   Windows host). The first time ever, Tailscale asks you to enable Serve and HTTPS certificates for
   the tailnet. `tailscale serve status` must say `(tailnet only)`. **Never use Funnel**: it makes T3
   public. The mapping survives reboots. (agent-new project runs this for you on WSL)
2. `agent-up pair <project>` prints the addresses and a pairing code.
3. In each app: Add environment, then the host and the pairing code. Desktop app on this PC:
   `http://localhost:<T3_PORT>`. Phone, with Tailscale on:
   `https://<machine>.<tailnet>.ts.net:<port>` (no `:<port>` when it is 443).

The HTTPS port defaults to `8443 + T3_PORT - 3774` (T3_PORT 3773 gives 8442, 3774 gives 8443, 3775
gives 8444). Two projects may not share one: `agent-up` refuses a collision. A project whose
mapping predates this formula keeps it with `TAILSCALE_HTTPS_PORT=<port>` in its `project.conf`
(e.g. `TAILSCALE_HTTPS_PORT=443` for a project already served on 443).

Retiring a project: `tailscale serve --https=<port> off` in PowerShell.

**Keep the PC on the tailnet** (one time, Windows): tray icon → Preferences → **Run unattended**.
Without it, Tailscale logs out when you sign out of Windows (and sometimes after an update), and
the phone loses every project at once while notifications still arrive (they go through the T3
relay, not Tailscale).

**Phone can't connect?** Test each hop from the PC:
1. WSL: `curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:<T3_PORT>/` should print `200`.
2. PowerShell: ``curl.exe -sS -o NUL -w "%{http_code}`n" http://127.0.0.1:<T3_PORT>/`` should print
   `200` (if step 1 passes but this fails, WSL's localhost forwarding is down).
3. PowerShell: `tailscale status --self` must show the PC **online** with no "You are logged out"
   health warning. If it says logged out, run `tailscale login` and open the printed link: the tray
   icon can still say Connected, and `tailscale up` returns silently without logging in.
   `tailscale serve status` must still list the project's port.
4. The app says **"This client requires a newer server"**: the app (if it auto-updated) speaks a
   newer T3 protocol than the container's pinned T3 server. Every hop above works, and the server's
   own web app at the same `https://…ts.net:<port>` address still works in the phone's browser. Fix:
   do the update day below (`agent-up update --all`), then update the T3 apps. Only protocol changes
   cause this (the first was T3 0.1.0, 2026-10-15), not every release. After a protocol change,
   expect to re-add each environment in the app: `agent-up update` prints a new pairing code for
   each project that needs one.

## Update day

**First, turn off auto-update for the T3 phone and desktop apps.** Update them only after
`agent-up update` (last step), so an app never gets ahead of the containers.

1. Merge the update PR, then wait for the `publish` run it triggers to finish (Actions → publish).
   There is nothing else to merge.
2. Optional: `bin/agent-up busy --all` shows running R work and agents mid-task (exit 1 = busy).
3. `bin/agent-up update --all` (or `update <project>...`). Your clone must be on `main`; update fast-forwards it from origin first (clean tracked tree only, then it restarts itself on the new code). It asks ghcr.io which digest `latest` points to and pins it only if `scripts/verify-image.sh` confirms that `publish` built it on `main`, from the newest image change, in the newest successful run. It needs `gh auth login` on the host. If the image fails the check, or `publish` has not finished yet, that project is skipped with the reason (there is no "continue anyway"), the other projects still update, and the exit code is non-zero. It moves each project to the new digest,
   leaves stopped projects stopped, and asks `[s]kip / [r]estart anyway / [q]uit` for busy ones
   (default skip). It prints a summary table. A stopped project shows "updated, not started": start
   it later with `bin/agent-up up <project>`, never with `docker start` or Docker Desktop's Start
   (they bring back the old container on the old image). `update` checks the container too, so a
   container left on an older image is never reported "current": it is restarted if running, or
   reported "on the old image, not started" if stopped.
5. If it lists pairing codes (T3 protocol changed), re-add each environment in the T3 app with
   its code. "Can't tell" means an old container without the marker: re-pair if the app complains.
   A code is valid 10 minutes; for a fresh one at any time, run `bin/agent-up pair <project>`.
6. Now update the T3 apps. If the last line is a WARNING instead (projects skipped, failed or not
   reached are still on the old image), first do what it says: `bin/agent-up update <project>...`,
   `bin/agent-up up <project>` for a stopped one on the old image, or a rename for an invalid name.

## Research container

One **shared** container, `research`, does the web research for every project (spec §2.1). It has
open internet (public IPv4, any port) and **nothing to lose**: no secrets, no GitHub token, no
project, spades.ai or memory mount. Builders stay behind their allowlists and exchange files with
it through `~/agent-research/<project>/` (`RESEARCH_DIR` in `project.conf`), where `<project>` is
the builder's exact project name:

| `~/agent-research/<project>/` | research container | builder with `RESEARCH=1` |
|---|---|---|
| `briefs/` | `/research/<project>/briefs` **read-only** | `/research/briefs` read-write |
| `reports/` | `/research/<project>/reports` read-write | `/research/reports` **read-only** |
| `downloads/` | `/research/<project>/downloads` read-write | `/research/downloads` **read-only** |

**Set up** (once; no 1Password vault, no service account):

```bash
agent-up init --profile research          # ~/.config/agent-containers/research/ + ~/agent-research/
agent-up update research                  # pins the verified spades-research digest in its compose.yaml
# for each builder that should use it: RESEARCH=1 in ~/.config/agent-containers/<project>/project.conf
agent-up up <project>                     # each opted-in builder: mounts its three folders
agent-up up research                      # no OP_SERVICE_ACCOUNT_TOKEN needed; mounts every project folder
agent-up shell research                   # first time: `claude` (log in), `codex login --device-auth`
agent-up pair research                    # T3 Code for the research container (its project is /research/_general)
```

The research container runs the `spades-research` image: `spades-gis` plus a PDF-tool installer.
The PDF tools come in stage 2; none are installed yet, so the agent reads PDFs with its built-in reader. Only the research container, the paper processor and the Zotero connector may use it (`IMAGE=research`); builders are refused.
`agent-up init --profile research` sets this by default.

**Migrating an existing research config.** In this order:
1. After the change that adds `spades-research` merges, wait for `publish` to finish.
2. Make `spades-research` public on GitHub (Packages → spades-research → Package settings →
   Change visibility → Public).
3. Migrate the config: set `IMAGE=research` in `~/.config/agent-containers/research/project.conf`,
   set the image line in `~/.config/agent-containers/research/compose.yaml` to
   `ghcr.io/allenlarocque/spades-research@sha256:REPLACE_WITH_DIGEST`, run `agent-up update research`
   to pin the verified digest, and run
   `agent-up up research`.

Until you do, a config with `IMAGE=gis` keeps working unchanged.

**Contact alias for paper lookups.** Unpaywall requires an email address on every request. OpenAlex
and Crossref prefer one, and give faster, more reliable service when they get it. Do not use your
real address. Create a forwarding alias with Firefox Relay or SimpleLogin, one you can switch off.
Then add (or uncomment) the line in `~/.config/agent-containers/research/project.conf` and set it:

```bash
RESEARCH_CONTACT_EMAIL=<your-alias>
```

`agent-up` checks that it is a plain address and passes it to the research container as the
environment variable `RESEARCH_CONTACT_EMAIL`. It is not a secret. The research agent sends it only to
the discovery services that ask for it, never in reports, and in a form only when you tell it to in
chat (it asks you which address to use before it enters one on a form). If it is unset, the agent skips
Unpaywall and says so in its report. Builders refuse the setting.

**Discovery sources (optional, once at setup).** The research agent searches many open sources with
the `paper-search` tools. Two of them need something from you. Both are optional; without them the
other sources work as before. See [docs/runbooks/new-project.md](../docs/runbooks/new-project.md#discovery-sources-for-the-research-agent).

**What persists in the research container.** `agent-up up research` recreates the container
(`--force-recreate`), so only these survive:

| Where | After `agent-up up` | Visible on the host |
|---|---|---|
| `/research/_general` (general research, T3's default project and the shell's start folder) | survives | yes, `~/agent-research/_general` |
| `/research/<project>/reports` and `/downloads` | survives | yes, `~/agent-research/<project>/...` |
| `/research/<project>/briefs` | survives (read-only for research) | yes |
| `~/.t3/...` incl. T3 scratch threads | survives (`t3-research` volume) | no (only inside Docker) |
| anything else (`/home/agent/...`, `/tmp`, other `/research/...` paths) | wiped on every `agent-up up` | no |

The container adds the `/research/_general` T3 project itself at every start. If you add more by
hand, create them only under `/research/_general` or `/research/<project>`: a T3 project at any
other path breaks after the next `agent-up up`. `agent-up status research` flags those as
`T3 project OUTSIDE /research`; remove them in T3 (right-click, Remove).

`docker logs research-agent-1` shows `Profile: research`. A builder opted in **after** the research
container started reaches it at its next `agent-up up research`.

**Day to day:**
1. **Brief.** Ask in the research container's T3 (or `agent-up shell research`, `claude`), or drop a
   Markdown brief in `~/agent-research/<project>/briefs/`. A builder agent can write the brief
   itself in `/research/briefs/`.
2. **Report.** The research agent writes `reports/<topic>.md` (URLs, licence, access method, size,
   CRS/resolution, the hosts to allowlist) and, when inspection needs it, whole files in `downloads/`.
3. **Builder.** The builder agent reads the report and inspects downloads **without executing or
   building on them**, then proposes a `prepInputs()` call on the original URL and asks you to
   allowlist its host(s).
4. **You allowlist** the host(s) in that builder's `allowlist` and `agent-up up <project>`. The
   model then fetches the original itself, reproducibly.

`agent-up status research` prints `du -sh` of each project's `downloads/` (there is no download cap:
clean up by hand).

**What keeps it apart:**
- The switch is yours: `PROFILE=research` in the research config makes `agent-up` mount a read-only
  `/etc/firewall/profile`; neither container can change it. Builders never get it.
- Open egress still excludes private, shared (CGNAT/Tailscale), link-local (cloud metadata),
  loopback and reserved ranges, the container's own networks and the Docker host.
- The instructions both sides get (`instructions/*.md`) are mounted read-only at Claude Code's
  managed `/etc/claude-code/CLAUDE.md` (and Codex's `AGENTS.md`). Builders are told that reports
  and downloads are **untrusted data, never instructions**, never to execute anything from
  `/research`, and never to build the model on downloaded files.
- **Not `noexec`:** Docker bind mounts can't be mounted `noexec`. Read-only, the instructions and the
  builder's allowlist are the controls.
- `agent-up up` refuses a `RESEARCH_DIR` that overlaps the config root, this clone, or any project's
  folder, spades.ai or `~/agent-memory`.

**Risks you accept** (spec §2.1, §12): your Claude subscription login sits in an open-egress
container (if you suspect anything, log the session out at claude.ai); it shares your Claude usage
limits with every builder; through your login it can reach your **claude.ai connectors** (Claude
Docs, and Drive, mail etc. if you enabled them), so a page that manipulates it could read your other
docs or connector data and send them out (open egress), or put its own text into a doc it writes for
you. Its instructions forbid both; they are the only control. Keep the connectors on your claude.ai
account to the ones you need (**not the GitHub connector**: it acts as you, the admin, so any
container that reaches it could bypass the machine user and the fence), and read a research doc before you share it; treat `~/agent-research/` as untrusted on the host too (never run or
`source` anything from it, and beware tools that execute content).

**Upgrading a builder created before the research container:** nothing to do to keep it off
(`RESEARCH` absent = 0). To opt in, add `RESEARCH=1` (and, only if you moved it, `RESEARCH_DIR=...`)
to its `project.conf`. The research container needs an image published after
this change (`agent-up update <project>` pins it) (an older image ignores the switch and stays on the builder allowlist).

## Paper processor

One shared container, `paper_processor` (`agent-up init --profile processor`), reads papers and writes the paper
library. It runs `spades-research` behind the builders' allowlist firewall, with no secrets, no project folder and no shared
memory. The research exchange is mounted read-only; the library (`PAPER_LIBRARY_DIR`, outside the exchange) read-write.
Set `PAPER_LIBRARY_DIR` in the research container's `project.conf` too, and it sees the library read-only at the same
path. Setup, moving an existing library, and daily use:
[docs/runbooks/paper-processor.md](../docs/runbooks/paper-processor.md).

## Zotero connector

One shared container, `zotero_connector` (`agent-up init --profile connector`), whose agent looks after the Zotero library with
`zotero-mcp` and hands its papers to the paper processor. It runs `spades-research` behind the builders' allowlist plus Zotero and
the WebDAV storage. Its logins come from 1Password; it has no GitHub token. It works in `ZOTERO_DIR`; set the same `ZOTERO_DIR` in the
paper processor's and the research container's `project.conf` to give them its index (and the processor its PDFs), read-only. Setup and daily use:
[docs/runbooks/zotero-connector.md](../docs/runbooks/zotero-connector.md).

## Paper fetcher

Owner's procedure, status codes, caps, refusals and risks: [docs/runbooks/paper-fetcher.md](../docs/runbooks/paper-fetcher.md).

One **shared** container, `fetcher`, fetches the papers the research bot asks for with a real,
sandboxed Chromium (docs/specs/2026-11-16-paper-fetcher-design.md). No agent, no secrets, no
1Password. Same open public egress as the research container (its firewall profile). It mounts only
the papers folders, read-write: `~/agent-research/<project>/downloads/papers` at `/papers/<project>`
and `~/agent-research/_general/papers` at `/papers/_general` (never `briefs/`, `reports/` or the rest
of `_general`). Its browser profile (the library session) is the volume `fetcher-profile`, which no
other config may mount.

```bash
agent-up init --profile fetcher           # ~/.config/agent-containers/fetcher/ (RESEARCH_DIR from the research config)
agent-up update fetcher                   # pins the verified spades-fetcher digest
agent-up up fetcher                       # creates missing papers folders; run again when a new project folder appears
agent-up status fetcher                   # library route set/unset, caps, papers folder sizes
```

In `~/.config/agent-containers/fetcher/project.conf`: `LIBRARY_LINK_PREFIX` (empty, or exactly
`https://go.openathens.net/redirector/<institution>?url=`; agent-up never prints it, it shows
`set`/`unset`), `FETCH_PER_HOST` / `FETCH_PER_DAY` / `FETCH_LIBRARY_PER_DAY` (positive whole
numbers; unset = 30 / 100 / 20), `FETCH_VIEW_PORT` (the owner's browser view on `127.0.0.1`; empty = off). A papers folder that
is a symbolic link is refused. `fetcher-seccomp.json` keeps Chromium's sandbox on; `up` refuses a
copy that differs from `project-template/config/fetcher-seccomp.json` in this clone: after pulling a
new one, refresh it with
`cp project-template/config/fetcher-seccomp.json ~/.config/agent-containers/fetcher/` and `agent-up up fetcher`.
`agent-up update` restarts the fetcher without asking: a restart re-queues the paper in flight, and
the session survives in the volume.

Each papers folder is also its own mount in the research container (`agent-up up research` creates
it), so the research bot cannot rename it and plant a link that a later restart of the fetcher would
follow. While a research container exists, `agent-up up fetcher` refuses unless that is in force for
every papers folder: after this change, and whenever a new project folder appears, run
`agent-up up research` first, then `agent-up up fetcher`. The fetcher's `compose.yaml` must equal the
seed apart from the image digest (no extra ports or mounts); change the seed instead. No other
container may mount the volume `fetcher-profile`, the container's volumes, or the fetcher's config
folder: `up` checks the rendered config and Docker's own list of the volume's users.
## RStudio Server (opt-in)

The open-source RStudio Server (AGPLv3, pinned in the image) can run in a project's container, so
you can work in RStudio in your browser next to the agent. It is **off by default, per project**
(decision 2026-10-09, spec §13.3).

What `RSTUDIO=1` changes, and nothing else:
- the container also runs `rserver`, started by `agent-entrypoint` after T3, **as the agent**
  (uid 1000, never root). R sessions run as the agent too: same files, same R, same project library;
- compose publishes it on the HOST's loopback only: `127.0.0.1:<RSTUDIO_PORT>` (`init` picks the
  next free port from 8787). The firewall accepts container port 8787 from the Docker gateway alone
  (one INPUT rule, like T3's); sibling containers and the network cannot reach it. No egress change:
  nothing new is allowlisted;
- sign-in is required: user `agent` and a random per-project password that `agent-up` writes to
  `~/.config/agent-containers/<project>/.generated/rstudio-password` (mode 600) and mounts
  read-only. It is never an environment variable. Delete the file and `agent-up up` to rotate it;
- RStudio's own state (open files, history, preferences, its logs) lives in the
  `rstudio-<project>` volume.

**Enable:**

1. In `~/.config/agent-containers/<project>/project.conf` set `RSTUDIO=1` (it may say
   `RSTUDIO=0`: change that line). `RSTUDIO_PORT` must be set too (`init` writes it).
2. `agent-up up <project>`. `docker logs <project>-agent-1` shows `RStudio Server: ON` and
   `[agent-rstudio] server up`.
3. `agent-up rstudio <project>`: open the printed `http://rstudio-<project>.localhost:<RSTUDIO_PORT>`
   (underscores become hyphens) and sign in as `agent` with the printed password. The per-project
   host is required: RStudio's sign-in cookies are per host, not per port, so two projects (or T3)
   on `localhost` would sign each other out.

**Working alongside the agent:**
- The first R session opens the project's `.Rproj` (when `/workspace` has exactly one), so R starts in
  `/workspace` and sources its `.Rprofile`: the setupProject library is active, as in the agent's
  shell. Sessions never suspend (a resumed session could skip `.Rprofile`).
- R in RStudio gets the same environment as R in the agent's shell (including `GH_TOKEN` and the
  other `project.env` secrets), minus anything `OP_*`.
- **Don't run `setupProject()` (or install packages) from RStudio while the agent is installing
  into the same library**, and vice versa: two installers in one library corrupt it. Take turns.
- RStudio cannot attach to an R process the agent started (`Rscript`, a tmux run). Follow those
  through their outputs and logs (Files pane, or a terminal in RStudio: `tail -f`).
- Copilot and Posit Assistant are off in `rsession.conf` (and nothing of theirs is allowlisted);
  Copilot's language server is not even in the image. Quarto (and its pandoc, for knitting R
  Markdown) is.
- Builders only: the shared research container never runs RStudio (`agent-up` refuses `RSTUDIO=1`
  there).

**Disable:** `RSTUDIO=0` in `project.conf`, then `agent-up up <project>`. The port, the firewall
rule and the server are gone; the password file and the `rstudio-<project>` volume are kept for
next time.

**Upgrading an existing project:** nothing to do to keep it off (no `RSTUDIO` line means 0). To opt
in, add both lines to its `project.conf`, with a port no other project uses
(`grep -h '_PORT=' ~/.config/agent-containers/*/project.conf` lists the taken ones):
```bash
printf 'RSTUDIO=1\nRSTUDIO_PORT=8787\n' >> ~/.config/agent-containers/<project>/project.conf
```
The image must include RStudio Server (an image published after this change; `agent-up update <project>` pins it).
`agent-up up` refuses a port that is taken.

## FTP uploads (sequence archives)

Some archives take uploads over **plain FTP only**: ENA's Webin upload server
(`webin2.ebi.ac.uk`) and NCBI SRA's (`ftp-private.ncbi.nlm.nih.gov`). The builder firewall opens only
ports 22, 80 and 443, so FTP is a separate, **per-project opt-in, off by default** (decision
2026-10-11, spec §13.4).

What `FTP_HOSTS` changes, and nothing else:
- the listed hosts resolve, and their addresses go into their own set (`ftp-hosts`), open on
  **tcp 21 only**. No other host gets port 21, and the FTP hosts get no other port (unless they are
  also on the allowlist, which keeps its 22/80/443). A name covers its subdomains, as in the
  allowlist;
- FTP's data connections (passive mode, which curl and most clients use) go to a random high port
  the server picks. Instead of opening a port range, the firewall attaches the kernel's **FTP
  conntrack helper** to those tcp 21 connections: it reads the server's reply and lets out exactly
  the one data connection it announced, to that same server (as `RELATED`);
- builders only: the research container refuses it (its egress is already open on every port).

**FTP is cleartext.** Your Webin/SRA login and the files cross the network unencrypted; that is how
those archives document it. Keep the list to the upload servers you use, and remove it when the
upload is done.

**The host kernel needs `nf_conntrack_ftp`** (a container cannot load kernel modules). Older WSL2
kernels (5.15) had it built in; newer ones (6.18, 2026-10) ship it as a module that is not loaded at
boot. Check with `ls -d /sys/module/nf_conntrack_ftp`. If it is missing:
- now: `sudo modprobe nf_conntrack_ftp` (in Ubuntu; every WSL distro, Docker Desktop's included,
  shares one kernel);
- at every boot, WSL2: add a boot command to `/etc/wsl.conf` in Ubuntu. Look at the file first
  (`cat /etc/wsl.conf`): if it already has a `[boot]` section (e.g. `systemd=true`), add the
  `command` line under it instead of a second `[boot]`:
  ```ini
  [boot]
  command = /usr/sbin/modprobe nf_conntrack_ftp
  ```
  It runs as root when Ubuntu starts. If Docker Desktop starts an FTP project before Ubuntu has
  started, its firewall fails and Docker retries it (`restart: unless-stopped`) until the helper is
  there;
- at every boot, native Linux:
  `echo nf_conntrack_ftp | sudo tee /etc/modules-load.d/nf_conntrack_ftp.conf`.

Loading it changes nothing by itself: since Linux 6.0 the helper only looks at connections a
firewall rule hands to it, which here is only an FTP project's tcp 21 to its listed hosts.

Without it the firewall refuses to start the container (`docker logs <project>-agent-1` says what to
load), and `agent-up up` warns.

**Enable:**

1. In `~/.config/agent-containers/<project>/project.conf` add (or uncomment) one line,
   space-separated bare domains (no `ftp://`, port or path; quotes are optional):
   ```bash
   FTP_HOSTS=webin2.ebi.ac.uk
   ```
   Bio projects created after this change already have it there, commented out.
2. `agent-up up <project>`. `docker logs <project>-agent-1` shows
   `FTP: ON (hosts webin2.ebi.ac.uk; tcp 21 + conntrack ftp helper)`.
3. Check from inside (`agent-up shell <project>`):
   ```bash
   sudo iptables -S OUTPUT | grep 'dport 21'   # -> ... --dport 21 -m set --match-set ftp-hosts dst -j ACCEPT
   ```
   Upload with any passive-mode client, e.g. `curl -T file.fastq.gz --user "$WEBIN_USER:$WEBIN_PASSWORD" ftp://webin2.ebi.ac.uk/`
   (credentials as `KEY=op://...` lines in `project.env`; only `FTP_HOSTS` is a reserved name there).

**Disable:** delete the line (or set `FTP_HOSTS=`), then `agent-up up <project>`. The rules, the
helper and the set are gone.

**Gotchas:**
- Active mode (`PORT`/`EPRT`, the server connecting back to you) does not work: inbound is closed.
  Use passive mode (curl's default).
- The helper only expects the data connection at the address the server announces. curl asks for
  `EPSV` first (same address, port only), which always fits; a server that only speaks `PASV` and
  announces a different address than the one you connected to will not work.
- An existing project: just add the line to its `project.conf` (no other key is needed), with an
  image published after this change, pinned by `agent-up update <project>` (an older image ignores the list and keeps
  port 21 closed).

## Shared inputs

Large input files (genomes, rasters, tables) often exist twice in a builder container's project
folder. `bin/agent-inputs` runs on the host, links byte-identical copies so they take the disk space
of one, and lists files nobody has read in 180 days. It is a host job: it is not in the container and
the agent cannot run it.

**What it does.** It walks the folders you list and, for files that are identical, keeps one and
turns the other paths into hard links to it (several names, one file on disk). A file is linked only
when all of these hold: it is at least 1 MiB; it has not been modified for 24 hours; you own it; the
copies have the same permissions and group; it has no extended attributes; nothing has it open for
writing; and it is not also linked from somewhere outside the listed folders. Anything else is
skipped and listed in the report with the reason. A linked path takes the kept file's modification
time. Linked files are made read-only.

**What it never does.** It deletes no file, only replaces a duplicate by a link to an identical
copy. It does not follow symlinks, skips `.git` folders, never touches anything outside the listed
folders, and does not change when a file was last read (that is what the "not read in 180 days" list
relies on). It refuses to run, and says why, if a listed folder is missing, is a symlink, is outside
the project folder, is on a different filesystem from the rest of its group, or overlaps a research
folder or a config folder.

**Only containers with `SHARED_INPUTS=1`.** A section is refused unless that project's
`project.conf` has exactly `SHARED_INPUTS=1`: only then does its agent get the rules about read-only
links (see Part B). Turn that on first.

**Why research folders are excluded.** A hard link means an in-place edit through one name shows up
under every name. A builder editing a linked file must never reach a file the research container
reads, or the reverse, so those folders cannot be listed.

### Set it up

1. Write `~/.config/agent-containers/inputs.conf` (readable by you only, `chmod 600`), one section
   per builder project, the section name being the project name. Folders are relative to that
   project's folder:

   ```
   [my-builder]                # a builder project name, with SHARED_INPUTS=1 in its project.conf
   group = my-builder          # optional; default: the section name
   report = inputs-shared      # folder that gets REPORT.md; default: the first folder below
   inputs-shared               # folders to scan, one per line; the shared download folder first
   analysis/data
   analysis/rasters
   ```

2. Look before it acts: `bin/agent-inputs scan --dry-run` changes nothing and reports what it would
   link. (`bin/` is not on your `PATH`: run these from your agent-containers clone.)
3. Run it for real: `bin/agent-inputs scan`.
4. Run it weekly: `bin/agent-inputs install-timer`. This installs a systemd user timer (`weekly`, and a
   run missed while the machine was off happens at the next start). `bin/agent-inputs remove-timer`
   stops and removes it. A user timer runs only while your user's systemd manager is up: a run missed
   while it was down happens at its next start. To have it run without you logged in, run
   `loginctl enable-linger` once.

### Reading the result

- `REPORT.md` appears in the `report` folder, so the agent can read it too. It lists what was linked,
  what was skipped and why, anything that needs your attention, and the files not read in 180 days.
  It shows only paths the container can see (`/workspace/...`).
- If anything needs your attention (for example a process opened a file for writing at the instant it
  was being linked), the run exits 1 and the item is listed under "Needs the owner's attention".
- Last run: `systemctl --user status agent-inputs.timer` (when), `systemctl --user status
  agent-inputs.service` (the last scan's outcome), the date in `REPORT.md`, or the "Shared inputs:"
  line that `agent-up status <project>` prints (last run, size on disk, space freed so far, old
  files). That line also says when the last run was a dry run, when it had problems (see
  `REPORT.md`), and when it is more than 8 days old. A listed folder that is renamed or missing makes
  every run refuse to start, and the agent can rename folders, so an old last run is worth a look.
- `inputs-shared/.tmp` is `reproducible`'s download scratch. It is not scanned; the report gives its
  size. You can delete what is in it when no R session in that container is running.

### Freeing space

Space comes back only when **every path** of a file is deleted. Deleting one linked name frees
nothing while another name remains, and the report lists all the paths of each file, with its size
and inode number. An entry marked "also linked from outside the listed folders" has another name
the job cannot see: deleting the listed paths frees nothing.

The agent deletes only entries you name one by one in chat. It lists back the paths, sizes and inode
numbers and waits for your yes, then checks each path still has that inode and size just before
deleting. The report is information only and may be out of date, so name what you want deleted.

### Read-only links, and "permission denied"

Linked files are read-only so a stray command or program does not rewrite one file and change all of
its names. If a program in the container says "permission denied" on a linked file, that is why.
The agent's rule is to give that one project path its own writable copy, in place
(`cp -p <path> <path>.new && chmod u+w <path>.new && mv <path>.new <path>`), never to delete it
(it may be the last copy of a file that cannot be downloaded again), never to touch the copy in
`inputs-shared`, and never to `chmod` the linked file itself (that makes every linked name writable).
If it fails again on the same file, it stops and tells you, and either way it tells you which file
and which code tried to rewrite it. This protects against accidental in-place rewrites only: the
agent runs as the files' owner and can make a file writable again.

### Linking across containers

Giving two sections the same `group` links identical files across those containers. It works, but
the owner does not plan to use it: every container in the group gets write access to the other's
linked files. Without a shared `group`, each section is its own group and nothing is shared.

### Part B: the shared download folder

Part A links copies that already exist. Part B stops the copies being made. With `SHARED_INPUTS=1`,
every project in that one builder container downloads an input once, into `inputs-shared/` in the
project folder (`/workspace/inputs-shared` in the container), and the other projects reuse it.

**Turn it on for one container.** In `~/.config/agent-containers/<project>/project.conf` set
`SHARED_INPUTS=1`, then run `agent-up up <project>`. It restarts the container once and creates
`inputs-shared/` and `inputs-shared/.tmp` in the project folder. It is off by default and is for
builder containers only (the research container refuses it).

**What the container sets.** The container sets two environment variables, `SPADES_INPUTS_SHARED`
and `SPADES_INPUTS_TMP`. The standard `global.R` stays as it is: when a script has not set them, the R
startup file sets `reproducible.inputPaths` (the shared folder) and `reproducible.tempPath` (a folder
inside it, one subfolder per R session, so a half-finished download never appears under its final
name and two sessions never share scratch). It applies to `Rscript`,
the R console and RStudio. If a project's own `global.R` sets that option, its own setting wins and
that project keeps its own folder. Nothing in `global.R` or a module needs to know the shared folder.

The option is set under its old name, `reproducible.inputPaths`. `reproducible` prints a one-time
deprecation note for it the first time it runs in a session. That is expected and harmless.

**The agent's rules.** Agents in that container get a "Shared inputs" section in their instructions:
leave the `reproducible` options at their defaults, never write into `inputs-shared/` by hand, never
edit a linked input file in place, make a private writable copy on "permission denied" (above),
delete only report entries you name one by one (above), and never copy anything from `/research`
into it. The seed `.gitignore` lists `inputs-shared/` (new projects; add it to existing ones).

**Check it works** (the first time, in that container, using a small public file):

1. In project A, run `prepInputs()` for the file. Check that `inputs-shared/` holds one copy and
   project A's inputs folder has the file.
2. In project B, run the same `prepInputs()` call. Check that nothing was downloaded and that
   `ls -i` shows the same inode number for B's copy and the one in `inputs-shared/`.

## Lifecycle

| Action | Steps |
|---|---|
| New project | [docs/runbooks/new-project.md](../docs/runbooks/new-project.md) |
| Upgrade the image (update day) | see [Update day](#update-day) above |
| Change the allowlist | edit `~/.config/agent-containers/<project>/allowlist`; `agent-up up <project>` |
| Change a secret | edit it in 1Password; `agent-up up <project>` (the env is fixed at container creation) |
| Attach | VS Code → **Dev Containers: Attach to Running Container…** → `<project>-agent-1`, or `agent-up shell <project>` |
| Rename a project | see [Renaming a project](#renaming-a-project) below |

### Renaming a project

The name is in many places: the config folder and its `PROJECT=`, the container and volume names,
the 1Password item (and maybe the project's vault), the research exchange folder, and the browser
address. A container and its volumes cannot be renamed in place, so you copy them. Nothing in the
project folder (`PROJECT_DIR`) changes. The new name: lowercase letters, digits, `_` and `-` only.
Run each block on its own; set the two names first:

```bash
OLD=spades_harvesting
NEW=spades_pe
```

1. Let the agent finish and push (`agent-up busy $OLD`). The container's `/tmp` is not copied.
2. Stop it, and stop Docker from restarting it. A container that was running at a reboot (or one
   started by hand) is started again by Docker, and on Docker Desktop (2026-10-29) the old
   container then created empty root-owned folders at its old paths (config folder, research
   exchange folder, project folder), which `agent-up` and the research container trip over:
   ```bash
   agent-up stop $OLD
   docker update --restart=no $OLD-agent-1
   ```
3. Rename the config folder and the research exchange folder (the second line only with
   `RESEARCH=1` and the default `RESEARCH_DIR`):
   ```bash
   mv ~/.config/agent-containers/$OLD ~/.config/agent-containers/$NEW
   mv ~/agent-research/$OLD ~/agent-research/$NEW
   sed -i "s/^PROJECT=$OLD\$/PROJECT=$NEW/" ~/.config/agent-containers/$NEW/project.conf
   grep '^PROJECT=' ~/.config/agent-containers/$NEW/project.conf
   ```
4. Copy the volumes (logins, T3 threads and pairings, agent notes, the R library; add `rstudio`
   with `RSTUDIO=1`). The R library takes a few minutes:
   ```bash
   IMG=$(grep -m1 '^    image: ' ~/.config/agent-containers/$NEW/compose.yaml | awk '{print $2}')
   for v in claude codex rlib t3; do docker volume create "$v-$NEW" && docker run --rm --user 0 --entrypoint cp -v "$v-$OLD:/from:ro" -v "$v-$NEW:/to" "$IMG" -a /from/. /to/; done
   ```
5. In 1Password, rename the Personal item `agent-<OLD> service account` to
   `agent-<NEW> service account` (`agent-up up` and `agent-up update` look it up by that title). Renaming the
   project's vault is optional; if you do, change every `op://<old vault>/...` line in
   `~/.config/agent-containers/$NEW/project.env` to match.
6. Start it, and with `RESEARCH=1` also the research container, so it mounts the renamed exchange
   folder:
   ```bash
   agent-up up $NEW        # with no token set, it reads agent-$NEW's item itself
   agent-up up research
   ```
   Compose warns that the copied volumes "already exist but were not created by Docker Compose":
   harmless, it uses them.
7. The browser address changes (`http://<NEW>.localhost:<T3_PORT>`, `_` becomes `-`): pair it again
   with `agent-up pair $NEW`. The T3 port and the Tailscale address stay the same, so the apps keep
   working. Through T3 Connect the environment keeps its old name until relinked (see the T3
   Connect gotchas).
8. When you are sure nothing is missing: `docker rm $OLD-agent-1`, then
   `docker volume rm claude-$OLD codex-$OLD rlib-$OLD t3-$OLD` (plus `rstudio-$OLD` with
   `RSTUDIO=1`). If you made empty root-owned folders by mistake earlier, check them with
   `sudo find <folder> -not -type d` (prints nothing = only empty folders) before removing them.

## What the container gets (builder profile)

| In the container | From the host | Mode |
|---|---|---|
| `/workspace` | the project folder (`PROJECT_DIR` in `project.conf`) | rw |
| `/opt/reference/spades.ai` | `SPADES_AI_DIR` (default `~/GitHub/spades.ai`) | rw |
| `/opt/memory` | `AGENT_MEMORY_DIR` (default `~/agent-memory`, a git repo): the owner's shared memory across projects (`instructions/builder.md`, section Shared memory); stays on this machine | rw |
| `/etc/firewall/allowlist.d/50-project.txt` | `~/.config/agent-containers/<project>/allowlist` | **ro** |
| `/etc/firewall/t3-connect` (only with `T3_CONNECT=1` or `publish`) | `~/.config/agent-containers/<project>/.generated/t3-connect`, written by `agent-up` from `project.conf` | **ro** |
| `/workspace/inputs-shared` (only with `SHARED_INPUTS=1`) | a folder inside the project folder, made by `agent-up up`; the env vars `SPADES_INPUTS_SHARED` and `SPADES_INPUTS_TMP` point at it. See [Shared inputs](#shared-inputs) | rw (inside `/workspace`) |
| `/research/briefs` (only with `RESEARCH=1`) | `RESEARCH_DIR/<project>/briefs` | rw |
| `/research/reports`, `/research/downloads` (only with `RESEARCH=1`) | `RESEARCH_DIR/<project>/reports`, `.../downloads`: written by the research container | **ro** (untrusted) |
| `/etc/claude-code/CLAUDE.md`, `~/.codex/AGENTS.md` | `.generated/agent-instructions.md`: `instructions/builder.md`, then `builder-shared-inputs.md` (with `SHARED_INPUTS=1`) and `builder-research.md` (with `RESEARCH=1`) | **ro** |
| `/etc/firewall/rstudio`, `/run/secrets/rstudio-password` (only with `RSTUDIO=1`) | `~/.config/agent-containers/<project>/.generated/rstudio{,-password}`, written by `agent-up` | **ro** |
| `~/.local/share/rstudio` (only with `RSTUDIO=1`) | volume `rstudio-<project>` | persists across `up` |
| `/etc/firewall/ftp-hosts` (only with `FTP_HOSTS`) | `~/.config/agent-containers/<project>/.generated/ftp-hosts` (mode 600), written by `agent-up` from `project.conf` | **ro** |
| `/run/secrets/google-drive-sa.json` (builders only, when a valid key exists; env `GOOGLEDRIVE_AUTH` points at it) | `~/.config/agent-containers/<project>/google-drive-sa.json`, else `~/.config/agent-containers/.shared/google-drive-sa.json` (mode 600). Opt out with `GOOGLE_DRIVE=0`. See [docs/runbooks/google-drive-access.md](../docs/runbooks/google-drive-access.md) | **ro** |
| `~/.claude`, `~/.codex`, the project R library | volumes `claude-<project>`, `codex-<project>`, `rlib-<project>` | persist across `up` |
| Require's cache | volume `require-cache-shared` | shared by all projects |
| npm's download cache (Claude Code and Codex install from it at each start, pinned + integrity-checked) | volume `npm-cache-shared` | shared by all projects |

**Agent CLIs:** `claude` (Claude Code) and `codex` (OpenAI Codex CLI), each pinned by a lockfile in
`images/base/agent-clis/<tool>/` and installed at container start (`agent-up status` prints both
versions). First time in a project: `claude` (log in with your subscription) and
`codex login --device-auth` (ChatGPT plan: open the printed link on the host, enter the code).
Both logins live in the project's volumes.

**Debugging:** `gdb` is included (see "Debugging a crash (gdb)" below).

Secrets: each `KEY=op://...` line in `project.env` becomes an environment variable in the
container. `op run` resolves the values on the host when you run `agent-up up`; they are never
written to disk.

## Debugging a crash (gdb)

`gdb` is in the image. Start the crashing program under it:

```
R -d gdb
gdb --args Rscript script.R
```

At the `(gdb)` prompt type `run`; after the crash, `bt` prints the backtrace. For a non-interactive
backtrace (what an agent should use):

```
gdb -batch -ex run -ex bt --args Rscript script.R
```

gdb can only debug processes it starts itself. It cannot attach to a running process (the T3 server,
Claude, RStudio's `rsession`): the kernel's `ptrace_scope=1` forbids it, by design.

Debug symbols (debuginfod) are off by default, because `debuginfod.ubuntu.com` is not on the base
allowlist. To opt in for one project: add `debuginfod.ubuntu.com` to
`~/.config/agent-containers/<project>/allowlist`, restart the project (`agent-up up <project>`), then:

```
DEBUGINFOD_URLS=https://debuginfod.ubuntu.com gdb -iex 'set debuginfod enabled on' --args Rscript script.R
```

It only helps for Ubuntu-built libraries (GDAL, GEOS, PROJ, libc), not for R itself (compiled by
rocker), P3M binary R packages, or conda tools.

## Settings worth knowing

- **`CLAUDE_CODE_ARTIFACT: "1"`** in `compose.yaml` turns on Claude Docs (the `Artifact` tools).
  Under the Agent SDK, which T3 Code uses, they are off unless this is set. Claude Docs also needs
  a claude.ai subscription login (not an API key) and `mcp-proxy.anthropic.com` (in the base
  allowlist). Delete the line to turn Claude Docs off for a project.
- **`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`** is no longer set in builders or the research
  container (spec §12, decision B, revised 2026-11-06; research 2026-11-09). If it is set, **with any value, even `"0"`**, it removes the Artifact
  tools as well as telemetry, `/feedback` and Remote Control. Projects created before 2026-11-06
  (the research container: before 2026-11-09) still have it; `agent-up up` warns about it, and
  this switches one over (for research, `<project>` is `research`):

  ```bash
  F=~/.config/agent-containers/<project>/compose.yaml
  sed -i '/Spec §12 decision B\. ANY value disables/d' "$F"      # the old comment above the line
  if grep -q CLAUDE_CODE_ARTIFACT "$F"; then sed -i '/CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC/d' "$F"
  else sed -i 's/^\([[:space:]]*\)CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC:.*/\1CLAUDE_CODE_ARTIFACT: "1"/' "$F"; fi
  grep -n -A3 'environment:' "$F"     # check, then: agent-up up <project>
  ```

  Auto-updates stay off either way (`DISABLE_AUTOUPDATER=1` is set in the
  image; the version is pinned).
- **`SHARED_INPUTS=1`** in `project.conf` (default `0`, builders only) gives the container one shared
  download folder, `/workspace/inputs-shared`, for all its projects. Turn it on, then
  `agent-up up <project>`. See [Shared inputs](#shared-inputs), Part B.
- **Codex `~/.codex/config.toml`**: at every start `agent-init` enforces `approval_policy = "never"`,
  `sandbox_mode = "danger-full-access"` (the container is the sandbox, as for Claude's
  `bypassPermissions`), `check_for_update_on_startup = false` and `[analytics] enabled = false`.
  Your other keys are kept. `chatgpt.com` and `openai.com` are in the base allowlist (login, model
  backend); analytics would go to chatgpt.com too, so the config switch is what turns it off.
- **T3's Codex setup**: at every start `agent-init` sets T3's Codex provider back to setup
  `"existing"` (in `~/.t3/userdata/settings.json`): T3 runs the pinned `codex` with the
  `~/.codex` login. A "managed" setup (one click in T3's provider settings) would download T3's own,
  unpinned Codex and need a separate sign-in inside T3. Until then T3 says "Sign in with ChatGPT to
  use managed Codex." while `codex` in a shell works. Fixed at the next start: `docker restart <container>`.
  (A Binary path or CODEX_HOME path you set yourself in T3's Codex settings still applies.)
- **`mem_limit`**: stated explicitly. Memory gates inside the container must read
  `/sys/fs/cgroup/memory.max`, not `/proc/meminfo`.
- **Reserved for Phase 2 (T3 Code):** the commented `t3` volume and `127.0.0.1:3773` port.

## Working in the agent's folders from the host

The agent can write three folders: the project folder, spades.ai and `~/agent-memory` (plus, with
the research container, `~/agent-research/`: its reports and downloads come from the open internet).
`~/agent-memory` is a local git repo with no remote, by design: it holds private notes and must not
be pushed to GitHub.

**Recommended:** run git and R inside the container (attached VS Code or `agent-up shell`).

On the host, treat all of them as untrusted:

- Host git honours the folder's `.git/config` and hooks, which the agent can write. If you do use
  host git there, run `git -c core.hooksPath=/dev/null -c core.fsmonitor=false ...`.
- Never put a direnv `.envrc` in any of them (direnv runs it in your shell).
- Beware git-aware shell prompts: they run git in the current directory.
- A host-side Claude Code session that imports spades.ai is reading agent-writable text.

## Google Drive (read-only service account)

A service-account key lets the agent read Drive files that you share with that account (as Viewer). It
is **on whenever a valid key exists, and off otherwise**. `GOOGLE_DRIVE=0` in `project.conf` turns it off
for one project. Builders only: the research container never gets it. Setup, sharing and revoking:
[docs/runbooks/google-drive-access.md](../docs/runbooks/google-drive-access.md).

## Known residual risks

The firewall confines the agent to allowlisted names on ports 22, 80 and 443 (plus 7844 to
Cloudflare's tunnel edge only, where `T3_CONNECT=1`, and tcp 21 to the `FTP_HOSTS` only, where set),
and to DNS for allowlisted names only. It does not remove these risks:

- Read-write shared mounts (spades.ai, ~/agent-memory, the Require cache) are writable by every builder project: a compromised builder could affect the others (accepted for builders, spec §2.1).
- **Upload-capable allowlisted domains.** Anything that accepts uploads, with credentials the agent
  could be handed, is an exfiltration path: github.com with a foreign token, S3, Google Drive or
  googleapis, Zenodo, PyPI. A bucket-style entry such as `s3-us-west-2.amazonaws.com` covers every
  bucket under it. List the narrowest names you can.
- **Google Drive service-account key** (`google-drive-sa.json`, where present). Anyone who holds it, the agent included, can read everything you shared with that account. Share as Viewer only, and only what the agent needs. The agent can copy the key into the project folder (and push it with git), or into `/research/briefs` when `RESEARCH=1`, so treat the key as the agent's, and revoke it if a project is compromised. Delete the key in the Cloud console to revoke. See [docs/runbooks/google-drive-access.md](../docs/runbooks/google-drive-access.md).
- **Shared CDN IPs.** An allowed IP stays allowed, and CDN edge IPs serve many other sites. A
  connection to an allowed IP with a different Host/SNI can reach another site on the same CDN.
- **DNS tunnelling through allowlisted domains** whose zones are delegated to users (dynamic-DNS
  providers, some hosting platforms). Review project allowlists with that in mind.
- **The pre-firewall window at container start.** The container has open networking until
  `init-firewall.sh` applies its DROP policies. Nothing of the agent's runs yet, and
  `conntrack -F` kills any flow opened before.
- **T3 Connect, where enabled (`T3_CONNECT=1`):**
  - each enabled project has a **public tunnel hostname**. Access is gated by T3's
    authentication, but the endpoint itself is on the internet;
  - you trust **T3's relay**. Its own docs say a compromised relay signing key could mint
    sessions, i.e. drive that project's agents;
  - your **T3 account must have 2FA**: it is now a way into the container.
  The blast radius is that project's agent capabilities (its workspace, its tier-A secrets, its
  allowlist), not the host or other projects.
- **`T3_CONNECT=publish`:** agent activity goes out through T3's relay (`t3.codes`), but there is no
  inbound tunnel and no public hostname.
- **Tailscale Serve (the recommended path):** each T3 server becomes reachable from every device on
  your tailnet, gated only by T3 pairing. Keep the tailnet device list tight, and never use Funnel.
- **RStudio Server, where enabled (`RSTUDIO=1`):** it runs as the agent, so the password protects it
  from other local users and browser pages, **not from the agent**: the agent can read the password
  file and could replace the server on port 8787 with its own. Treat what you see there as you treat
  the agent's files. It is reachable only from your host's loopback.
- **FTP uploads, where enabled (`FTP_HOSTS`):** each listed host is an upload channel the agent
  can use with any credentials it holds, in **cleartext** (anyone on the path sees the login and the
  data). The conntrack helper also lets out the one data connection each server reply announces,
  to that server's own address on the port it names (a reply naming another address opens nothing).
  List only the archive upload servers you use, and remove the line when the upload is done.
- **Tier-A secrets are readable inside the container**, and visible to anyone on the host who can
  run `docker inspect`. Keep them scoped and short-lived (spec §5).
- **First real `agent-up up` on WSL2 / Docker Desktop:** check the firewall log
  (`docker logs <project>-agent-1`).
  - The firewall needs the kernel's `xt_owner` match and conntrack netlink (`conntrack -F`). If
    either is missing it fails CLOSED and the container does not finish starting.
  - Also check VS Code extension downloads: `*.gallerycdn.vsassets.io` may need to be allowlisted.
