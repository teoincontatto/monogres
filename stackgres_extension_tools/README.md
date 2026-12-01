Add tdigest to the extensions built by StackGres Containers: a t-digest data type and aggregates to estimate percentiles (and the values at given percentiles) over large data sets with little memory, and to merge pre-aggregated digests.

Version: 1.4.7 (latest only)
PostgreSQL: 16 and later
Licence: PostgreSQL
Needs: nothing (no shared_preload_libraries)
Dependencies or patches: none

### How
monogres: a catalog entry under build/catalog/extensions/tdigest/ and its line in index.json (teoincontatto/monogres `<commit>`, branch buildbarn-containers).
stackgres-cloud: the monogres submodule bump (`<commit>`, branch buildbarn-containers).

### Tested
Run `<run id>`: PostgreSQL 16.x, 17.x and 18.x, on amd64 and arm64. Each image built and passed its two tests (smoke: CREATE EXTENSION; shared libraries present).

Not covered yet: the extension's own regression suite, the other 16.x / 17.x / 18.x minors, Babelfish.

### Deployment
Offered in #293 (label containers deploy).

Part of #276.
[amer@sgc mongres]$ cat /home/amer/stackgres_extension_tools_20261201/README.md
# StackGres Containers: extension tools

Scripts to add one PostgreSQL extension to StackGres Containers following the process agreed in the
channel:

- Work on `buildbarn-containers`, or on branches of it, in `ongres/stackgres-cloud` and `teoincontatto/monogres`.
- Open one issue per extension, with the label `containers`.
- End the commit message with `Closes #<issue>`.
- Comment on PR #276.
- Add the latest version only.
- Run the workflow **only with explicit targets**.

**For review: nothing has been run against GitHub yet.** The scripts were tested end to end against
local copies of both repos and a stub `gh`.

## Files

| File | What it does |
|---|---|
| `extension.sh <ext>` | **The wrapper.** Prepare, show findings, dry run, ask, add, then status. |
| `prepare_extension.sh <ext>` | Finds the extension upstream from its name, checks it and writes the drafts. Changes nothing in the repos or on GitHub. |
| `add_extension.sh -e <ext>` | Creates the issue, commits, opens PRs (review mode only), runs the workflow on this extension's targets, waits for the result, fills in the issue and comments on #276. |
| `commit_guard_pre-commit.sh` | Optional git hook. Allows a commit only if every file in it is inside the allowed folders. |
| `ext.conf.example` | Local settings. Copy it to `ext.conf` and set `REPOS_DIR`. |
| `examples/tdigest/` | Real output of `prepare_extension.sh tdigest`: catalog drafts, `ISSUE.md`, `REPORT.md`. |

## Setup

```sh
unzip stackgres_extension_tools_20261201.zip && cd stackgres_extension_tools_20261201
cp ext.conf.example ext.conf        # set REPOS_DIR = folder with the monogres and stackgres-cloud checkouts
gh auth login                       # GitHub.com -> HTTPS -> browser; needs push access to both repos
gh auth setup-git                   # git push uses the same login
```

Requirements: `bash`, `git`, `jq`, `curl`, `tar`, and `gh` logged in. No Python.

**Optional: the team spreadsheet.** Open the sheet, go to the extensions tab, then
**File → Download → Tab-separated values**, and save it next to the scripts as `extensions_list.tsv`.
`prepare_extension.sh` then takes the repo URL from it, and stops for rows marked "in our catalog"
or "fork".

## Use

**One extension per run.** This is on purpose: the agreed process is one issue and one commit pair
per extension, and each one starts a build on the shared Mini Rack.

```sh
./extension.sh pg_squeeze -n        # 1. checks + drafts + dry run: changes nothing
cat pg_squeeze/REPORT.md            # 2. read "What you need to do"
./extension.sh pg_squeeze           # 3. full flow, asks before changing anything
./extension.sh pg_squeeze -s        # 4. status: issue, commits / PRs, run, deploy issue, next step
```

Finish one extension before starting the next: green run, deployed, issue done.

Options:

| Option | Meaning |
|---|---|
| `-D` | **Direct:** commit on the shared `buildbarn-containers` branch, no PRs. This is the agreed default. |
| `-R` | **Review:** branch `add-<ext>` in both repos, plus a PR in each. |
| `-r a,b` | Reviewers for review mode. |
| `-B` | Don't start the build run. |
| `-f` | Prepare again even if drafts exist. |
| `-u URL` | Upstream repository, when it isn't found by name. |
| `-A` | **All PostgreSQL minors** (16.x, 17.x, 18.x) as a second run, after the first run (latest minor of each major). |
| `-P` | **Publish:** after a green run, add the label `containers deploy` to the deploy issue the run opened. That deploys to sgcr.space. |

With neither `-D` nor `-R`, the mode follows the verdict: **direct** for `easy`, **review** for `medium` or `hard`.

Typical life of one extension (pg_wait_sampling, issue #294, went this way):

```sh
./extension.sh tdigest          # issue + commits + build of the latest minors (16.16, 17.12, 18.7) + result
./extension.sh tdigest -P       # deploy those images to sgcr.space (label on the deploy issue)
./extension.sh tdigest -A -P    # then all the other minors: build, report on the issue, deploy
                                # -> the issue can then be closed
```

## What `prepare_extension.sh` checks

1. **Already done or in progress?** It looks for the extension in the monogres catalog, an `add-<ext>` branch in either repo, and an open issue in stackgres-cloud.
2. **Upstream repository**, looked up in this order:
   1. `-u`;
   2. `extensions_list.tsv` (the team spreadsheet saved as TSV);
   3. PGXN;
   4. a GitHub search.

   A repository is accepted only if it has `<ext>.control`.
3. **Latest release:** tag, tarball, sha256; whether the repo is archived; date of the last commit.
4. **Build type:** PGXS (easy); CMake, meson or autoconf (medium); Rust/pgrx (hard).
5. **Libraries:** linked libraries are mapped to Debian 12/13 build and runtime packages (`deps`).
6. **Runtime needs:** `shared_preload_libraries` (added to the smoke test), logical decoding (`wal_level = logical`), background workers.
7. **PostgreSQL versions:** from the source `#error` lines, the CI matrix and META.json. It checks 16, 17 and 18 (built today) and reports 19.
8. **Other:** extensions it `requires` (must already be in the catalog), its regression tests, its licence (copyleft is flagged).

`REPORT.md` ends with a verdict (`easy`, `medium` or `hard`) and a **"What you need to do"** list.

## What `add_extension.sh` does

| Step | Direct (`-D`) | Review |
|---|---|---|
| 1. Issue | `Containers: add extension <ext>`, label `containers`, body from `ISSUE.md` | same |
| 2. monogres | Catalog files plus a line in `index.json`, committed on `buildbarn-containers` | same, on branch `add-<ext>` |
| 3. stackgres-cloud | Submodule bump, commit ending `Closes #<issue>` | same, on branch `add-<ext>` |
| 4. PRs | none | One per repo into `buildbarn-containers`; the monogres one is merged first, without squashing |
| 5. Issue | The `<commit>` placeholders are filled in | same |
| 6. Build (`-w`) | `containers.yml` with **only this extension's targets** | same, on `add-<ext>` |
| 7. #276 | Comment with the issue | same, plus the PR links |
| 8. Result (`-W`) | Waits for the run, reports pass or fail, fills `<run id>` and `<deploy issue>` | same |

Targets come from `containers/bin/containers list targets --group extension`. If that can't run, the
script falls back to the pattern `//containers:extension~<ext>~<ver>~postgres~<pg>~push~release` for
`PG_VERSIONS`. **The workflow is never started without targets.**

### How the PRs are created (review mode only)

Direct mode (`-D`, used for `easy`) opens **no PRs**: it commits on the shared `buildbarn-containers`
branch. Review mode (`-R`, or a `medium` / `hard` verdict) does this:

1. Creates branch `add-<ext>` from `buildbarn-containers` in both repos, commits there and pushes it.
2. Opens the monogres PR:
   ```sh
   gh pr create -R teoincontatto/monogres --base buildbarn-containers --head add-<ext> \
     -t "feat(catalog/extensions): add <ext>" -b "... Part of ongres/stackgres-cloud#<issue> ... merge this one first, without squashing"
   ```
3. Opens the stackgres-cloud PR:
   ```sh
   gh pr create -R ongres/stackgres-cloud --base buildbarn-containers --head add-<ext> \
     -t "Containers: add extension <ext>" -b "... Bumps containers/monogres to <commit> (<monogres PR>) ... Closes #<issue>  Part of #276"
   ```
4. Adds reviewers if you give them: `./extension.sh <ext> -R -r login1,login2`. Otherwise add them
   on the PR page, or with `gh pr edit <PR url> --add-reviewer <login>`.
5. Runs the build on `add-<ext>` with only this extension's targets, then comments on #276 with the
   issue and both PRs.

The script never merges. The reviewers merge the monogres PR first, without squashing, then the
stackgres-cloud PR. `./extension.sh <ext> -s` shows each PR's review and merge state.

### Shared branch safety (direct mode)

- **Someone pushes to monogres meanwhile:** the script rebases on their commit and pushes again.
- **Someone pushes to stackgres-cloud meanwhile:** the script drops its local commit and redoes the bump on top of theirs.
- **The submodule is already past our commit:** the bump never moves the pointer backwards. The script keeps the newer pointer and still makes the `Closes #<issue>` commit (empty).

### Not done by the scripts (on purpose)

- **Merging:** done by the reviewers in review mode.
- **Deploying without asking:** it happens only with `-P`, which adds the label `containers deploy` to the deploy issue the run opened (the agreed way). `bin/containers deploy <targets>` also works but uses your own machine to recompute the build tree, so the scripts don't use it.
- **Slack:** post in the channel thread that you are taking the extension.

### Resuming

Every step is recorded in `<drafts>/<ext>/state.env`. Running the script again after a failure
continues where it stopped. The mode, direct or review, is kept for each extension.

## Open points for the reviewers

1. **Default mode:** should it be direct for `easy` and review otherwise, as now?
2. **PostgreSQL versions:** are 16.16, 17.12 and 18.7 the right fallback when `list targets` can't run locally? It needs Bazel.
3. **Deploy label:** who may add `containers deploy`?
4. **Not covered yet:** extensions whose sources live in a subfolder (e.g. `src/`), and generated control files. These are flagged in `REPORT.md` and done by hand.

## Reviewer comments

1. **The reviewer  to amend the commit and add `Closes #issue`.** The scripts put `Closes #<issue>`
   in the stackgres-cloud commit from the start, so no amend or force-push on the shared branch is needed.
2. **Deploying means adding the label `containers deploy` to the issue the containers workflow creates**
   (`-P`).
3. **Build the latest minors first, then the other minors before closing the issue** (`-A`).

## What a catalog entry needs, and who provides it

This table was checked against all 89 monogres catalog entries.

| Part of the entry | In the catalog | Provided by |
|---|---|---|
| `about.json`, `repo.json`, `monobot.json`, `metadata/upstream.json` | 89 / 89 | **prepare** (generated) |
| `metadata/<ver>/control.json` | every entry | **prepare** (parsed from every `.control`; a generated control file is flagged) |
| `metadata/<ver>/META.json` | 54 | **prepare** (copied when upstream has one) |
| `index.json` line | every entry | **add** (sorted insert) |
| Sources: GitHub `gh`, GitLab `gl`, PGXN `pgxn` | 81 / 2 / 5 | **prepare** (tag and `strip_prefix` templates, sha256) |
| `compatible_with` (`>=16`) | every entry | **prepare** |
| `deps` (Debian build and runtime packages) | 60 / 38 | **prepare** for common libraries; anything unknown is flagged |
| `test_ext.smoke.preload` | 19 | **prepare** (shared memory / workers / README) |
| `build_system` (`cmake`, `pgrx`) | 12 | **prepare** sets it |
| `build_args`, `crate_dir` | 10 / 4 | **by hand**: flagged, with similar entries to copy |
| `patches/` (when it doesn't build as is) | 15 | **by hand**, after a failed run |
| `test_ext.smoke.cascade`, `test_ext.requires` | 13 / 13 | **by hand** when it `requires` other extensions (flagged) |
| `test_overrides` (temp_config, exclude_tests, encoding) | ~20 | **by hand**: temp-config and logical decoding are flagged |
| `introspect/<ext>~<ver>.json` (its own regression suite) | 66 | **optional**: `bazel run //catalog/extensions:update_ext_introspect` in the monogres build container; command in REPORT.md |
| Several versions, `upstream_version`, `tag_dir` | few | **not scripted**: the latest version only, as agreed |

**Spreadsheet** (`extensions_list.tsv` next to the scripts, the team sheet saved as TSV) is read by name.
The columns used:

- **repo URL:** where to download from;
- **in our catalog:** `yes` (or "part of") stops;
- **fork:** pgEdge, IvorySQL, ... stops;
- **latest / tag:** compared with what is found upstream;
- **dev / prod** and **other catalogs:** shown.
