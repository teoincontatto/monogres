# tdigest: preparation report (2026-12-01 17:01:58 UTC)


## Already there / in progress

- OK: not in the monogres catalog yet
- OK: no add-tdigest branch in monogres
- **CHECK**: gh not logged in: open issues / branches in ongres/stackgres-cloud NOT checked (gh auth login)

## Upstream

- OK: https://github.com/tvondra/tdigest has tdigest.control: it is the extension
- OK: repository https://github.com/tvondra/tdigest
- OK: latest release 1.4.7 (tag v1.4.7), last upstream commit 2026-11-30
- OK: tarball https://github.com/tvondra/tdigest/archive/refs/tags/v1.4.7.tar.gz

## Build

- OK: plain PGXS Makefile
- OK: no external library
- OK: no shared_preload_libraries needed (no shared memory request, README does not ask for it)
- OK: upstream CI covers PostgreSQL 18
- OK: licence PostgreSQL
- OK: catalog drafts in <drafts>/tdigest/catalog/tdigest (6 files)
- OK: issue body <drafts>/tdigest/ISSUE.md

## Verdict: easy


### What you need to do
1. gh not logged in: open issues / branches in ongres/stackgres-cloud NOT checked (gh auth login)
2. Review the drafts in catalog/tdigest/ (compare with a similar catalog entry) and ISSUE.md
3. Dry run: ./add_extension.sh -e tdigest -n
4. Run: ./add_extension.sh -e tdigest -w -W   (issue, branches, PRs, workflow on add-tdigest only, result)

PostgreSQL 19 is not built by the containers yet (catalog: 16, 17, 18): the extension cannot be built for 19 until the PostgreSQL 19 flavor is added to monogres and stackgres-cloud.
