# Runbook: the paper processor

**Human procedure.** Design:
[zotero-and-paper-processor-design](../specs/2026-12-23-zotero-and-paper-processor-design.md).

`paper_processor` is one shared container. Its agent reads papers and writes the paper library. It has no GitHub token
and no 1Password vault, and its internet access is the builders' allowlist. It sees:

| On the host | In `paper_processor` | In `research` |
|---|---|---|
| `RESEARCH_DIR` (papers, reports) | `/research`, read-only | as before |
| `PAPER_LIBRARY_DIR` | `/research/_general/paper-library`, read-write | the same path, read-only |

The library keeps its path, so paths stored in its records stay valid.

## Set up

Stop at the end of a batch: step 4 copies the library, so nothing may be writing to it.

1. **Ask the research agent to finish.** In its T3: "Stop processing after this batch. Write
   `/research/_general/paper-library/HANDOFF.md` for the agent that takes over: how you run a batch, what each queue file
   is, what is unfinished, and anything that is only in your memory."

2. **Create the config, and pin the image.** The first line gets the launcher that knows this container; it must already be
   on `main`.

   ```bash
   git -C ~/GitHub/agent-containers pull --ff-only      # your agent-containers clone
   agent-up init --profile processor
   agent-up update paper_processor
   ```

   `init` takes `RESEARCH_DIR` from the research container's config and puts `PAPER_LIBRARY_DIR` beside it. It prints the
   folder it created. To use another folder, change it in `~/.config/agent-containers/paper_processor/project.conf`.

3. **Set the two paths** for the next steps, as they are in that file:

   ```bash
   conf=~/.config/agent-containers/paper_processor/project.conf
   OLD="$(sed -n 's/^RESEARCH_DIR=//p' $conf)/_general/paper-library"
   NEW="$(sed -n 's/^PAPER_LIBRARY_DIR=//p' $conf)"
   echo "$OLD -> $NEW"
   ```

4. **Stop the research container, copy the library, and compare every file.**

   ```bash
   if [ -n "$(ls -A "$NEW")" ]; then echo "STOP: $NEW is not empty"; else
     agent-up stop research && cp -a "$OLD/." "$NEW/" && diff -r --no-dereference "$OLD" "$NEW" && echo SAME
   fi
   ```

   Go on only if it prints `SAME`. If it says `STOP`, there is already a library there: copying would overwrite it. Look at what
   it holds first.

5. **Show the library to the research container.** Add this line to
   `~/.config/agent-containers/research/project.conf`, with the path that `echo "$NEW"` prints:

   ```bash
   PAPER_LIBRARY_DIR=<that path>
   ```

6. **Start both, and log in once.**

   ```bash
   agent-up up research
   agent-up up paper_processor
   agent-up shell paper_processor      # claude (log in), then: codex login --device-auth
   agent-up pair paper_processor
   ```

7. **Check.** The first command must fail with "Read-only file system", the second must print `OK`:

   ```bash
   docker exec -u agent research-agent-1 touch /research/_general/paper-library/x
   docker exec -u agent paper_processor-agent-1 sh -c 'f=$(mktemp -p .) && rm "$f" && echo OK'
   ```

The old copy stays on the host, hidden behind the new one in both containers. Delete its contents only once you are happy with
the new one. Keep the empty folder: the library is mounted over it.

## Day to day

In its T3, say what to work on and in what order, for example: "Finish the bioinformatics queue, then the forestry papers.
40 papers per run." To start a run later: "Continue, 40 papers." It picks up where it stopped. You can also ask it to
schedule its runs; give each run a limit, because it cannot see how many tokens you have left.

New papers from the research agent or the fetcher appear by themselves: the whole exchange is mounted.

**Before `agent-up update`:** `agent-up busy` notices a working agent, but not an `agent-job` such as a long OCR run. Look with
`agent-up jobs paper_processor` first. An interrupted run carries on from its queue file.

## To undo

Set `OLD` and `NEW` as in step 3, then put the library back in the exchange. The previous copy is set aside, not
overwritten:

```bash
agent-up stop paper_processor && agent-up stop research &&
  mv -T --no-clobber "$OLD" "$NEW.old-copy" && mkdir "$OLD" &&
  cp -a "$NEW/." "$OLD/" && diff -r --no-dereference "$NEW" "$OLD" && echo SAME
```

If it prints `SAME`, remove the `PAPER_LIBRARY_DIR` line from the research config and run `agent-up up research`.
