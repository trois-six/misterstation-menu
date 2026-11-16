---
type: Playbook
title: Following Menu_MiSTer's releases
description: "How the fork follows Menu_MiSTer: its history continues upstream's, a weekly workflow opens an issue per upstream release and a pull request when it merges without conflicts, the token it needs, and what to check before merging."
tags: [upstream, menu_mister, github-actions, playbook]
status: draft
generated: { by: claude-code/claude-opus-5-5, at: 2026-11-16T13:04:33Z }
sources:
  - { id: menu, resource: "https://github.com/MiSTer-devel/Menu_MiSTer", title: "Menu_MiSTer (master, releases/menu_*.rbf)" }
  - { id: gh-token, resource: "https://docs.github.com/en/actions/security-for-github-actions/security-guides/automatic-token-authentication", title: "GitHub Actions: GITHUB_TOKEN events do not trigger workflows" }
---
# Following Menu_MiSTer's releases

## The fork's history

The fork continues Menu_MiSTer's history[^menu]: its first own commit
("start the fork from menu_mister at fa83dc1") has upstream's
`fa83dc1` as parent, so upstream's later commits merge with git. The
fork leaves out `releases/` (upstream's release bitstreams); every
merge removes it again.

## What upstream publishes

Menu_MiSTer has no GitHub releases or tags: a release is a new
`releases/menu_YYYYMMDD.rbf` committed on `master`. Nobody outside the
repository gets an event for it, so the fork checks once a week.

## The weekly check

`.github/workflows/upstream.yml` runs `tools/upstream-sync.sh` on Mondays
(05:23 UTC) and on demand (Actions tab, "Run workflow"). When upstream has
a release the fork has not merged:

* an issue **"Menu_MiSTer menu_YYYYMMDD"** (label `upstream`, once per
  release) lists the upstream commits, the files they change, and those
  the fork changes too (to review first; `sys/` comes from
  Template_MiSTer);
* the script merges upstream into the branch `upstream/menu_YYYYMMDD`:
  * without conflicts: the branch is pushed and a pull request "chore(upstream): merge menu_mister menu_YYYYMMDD" closes the issue;
  * with conflicts: no pull request, the issue lists the conflicting files
    to merge by hand (`git fetch upstream && git merge upstream/master`,
    then `git rm -r releases`).

Upstream commits without a new release are left for the next release.
Cost: about a minute of Actions per week.

The merge runs in a temporary worktree: the checkout the script runs
from is never touched. Local dry run (prints the issue and whether the
merge is clean; adds no remote, creates no branch or commit, pushes
nothing):

```sh
DRY_RUN=1 tools/upstream-sync.sh
```

## Line endings

Menu_MiSTer's files mix CRLF and LF line endings, some within one file
(`rtl/lfsr.v`, `sys/mt32pi.sv`). The fork keeps every file byte for byte
as upstream has it (`.gitattributes`: `* -text`, no conversion), so that
an upstream change of a file conflicts only where the fork changed it:
lines the fork adds to a CRLF file end in CRLF too (`menu.sv`,
`files.qip`, `menu.qsf`, `sys/emu_ports.vh`). Quartus Lite rewrites
`LAST_QUARTUS_VERSION` in `menu.qsf` at each build; `tools/build.sh`
restores it.

## The token

A pull request opened with the workflow's `GITHUB_TOKEN` would not run
the repository's other workflows[^gh-token], so the workflow uses a
personal token in the secret `UPSTREAM_TOKEN`:

1. GitHub, Settings, Developer settings, Personal access tokens,
   **Fine-grained tokens**, Generate new token: resource owner
   `trois-six`, repository access **Only select repositories**:
   `misterstation-menu`; permissions **Contents: read and write**,
   **Issues: read and write**, **Pull requests: read and write**
   (Metadata: read-only is added). A fine-grained token expires after a
   year at most: renew it then.
2. `gh secret set UPSTREAM_TOKEN -R trois-six/misterstation-menu` and
   paste it.

Without the secret the workflow fails with a message naming it.

## Before merging an upstream pull request

GitHub's runners cannot build the core (Quartus), so the pull request is
checked here:

1. build the core (Quartus, about 8 minutes) and check the timing report
   (all clocks met);
2. `make -C model test` and the simulations (`sim/`);
3. on the board: the core with `ENABLE` cleared shows exactly what the
   official `menu.rbf` of that release shows; the compositor tests of
   the [design notes](design.md) (lines, underruns, audio).

[^menu]: Menu_MiSTer (master, releases/menu_*.rbf)
[^gh-token]: GitHub Actions: GITHUB_TOKEN events do not trigger workflows
