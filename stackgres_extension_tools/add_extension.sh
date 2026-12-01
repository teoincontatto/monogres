#!/usr/bin/env bash
# Add one extension to StackGres Containers, end to end. Two modes (the channel agreed both):
#   -D  direct (the agreed default): commit on the shared buildbarn-containers branch of both repos, no PRs
#   (none) review: own branch add-<ext> in both repos + a PR in each, for a review before merging
#
#   1. issue      ongres/stackgres-cloud: "Containers: add extension <ext>", label containers (body: <draft>/ISSUE.md)
#   2. monogres   catalog files + index.json, commit ("Part of ongres/stackgres-cloud#<issue>"), push
#   3. stackgres  submodule bump to that commit (never backwards), commit ending "Closes #<issue>", push
#   4. PRs        review mode only: one per repo, base buildbarn-containers (reviewers with -r, or later)
#   5. issue      the <commit> placeholders of the issue body filled in
#   6. workflow   (-w) containers.yml with ONLY this extension's targets (from list targets; never everything)
#   7. #276       a comment linking the issue and the PRs
#   8. run        (-W) wait for that workflow run, report pass/fail, fill <run id> and <deploy issue> in the issue
# Nothing is ever merged by the script. Review mode never pushes to buildbarn-containers; -D does (agreed).
# On the shared branch a concurrent push is handled: rebase (monogres) / redo the bump on top (stackgres-cloud).
#
#   ./add_extension.sh -e tdigest -D -w -W       direct: issue, commits on the shared branch, run, result
#   ./add_extension.sh -e tdigest [-r user1,user2] [-w [-W]] [-n]    review mode (branches + PRs)
#   ./add_extension.sh -e tdigest -s            status only, changes nothing: issue, PRs (reviews, checks,
#                                              merged?), workflow runs, deploy issue, and what to do next
#   ./add_extension.sh -e tdigest -W            (later) wait for the run already started, then fill the issue
#
#   -e EXT        extension name (required)
#   -d DIR        draft folder with the catalog files   (default <drafts>/EXT/catalog/EXT)
#   -b FILE       issue body                           (default <drafts>/EXT/ISSUE.md)
#   -r LIST       reviewers, comma separated GitHub logins (optional, both PRs)
#   -w            also run the containers workflow on the add-EXT branch for this extension's targets
#   -t "T1 T2"    workflow targets (default: //containers:extension~EXT~VER~postgres~PG~push~release for PG_VERSIONS)
#   -W            wait for the workflow run to finish (implies -w if it was never started)
#   -s            status report only (read-only)
#   -n            dry run: print what would be done, change nothing (no git, no GitHub)
#   -D            direct mode: commits on buildbarn-containers (agreed default), no PRs
#   -A            build ALL PostgreSQL minors (16.x 17.x 18.x), as a new run after the first one (latest minors)
#   -P            publish: after a green run add the label "containers deploy" to the deploy issue (-> sgcr.space)
#
# Env (or in ext.conf next to the script): REPOS_DIR ($HOME/repos): folder with both checkouts, or
#      MONOGRES_DIR ($REPOS_DIR/monogres)  SGC_DIR ($REPOS_DIR/stackgres-cloud)
#      MONO_REPO (teoincontatto/monogres)  SGC_REPO (ongres/stackgres-cloud)  BASE (buildbarn-containers)
#      UMBRELLA_PR (276)  PG_VERSIONS ("16.16 17.12 18.7")  DRAFTS_ROOT (folder of the script)
#      LIST_TARGETS (1: ask containers/bin/containers list targets; 0: use the name pattern)
#      ISSUE_LABELS (containers: labels of the issue, comma separated)
# Needs: git, jq, gh (logged in: gh auth login, or GH_TOKEN exported), push access to both repos.
# Safe to re-run after a failure: what is done is kept in <draft root>/state.env and skipped.
set -euo pipefail

HERE_DIR=$(cd "$(dirname "$0")" && pwd); [ -f "$HERE_DIR/ext.conf" ] && . "$HERE_DIR/ext.conf"   # local settings (REPOS_DIR, ...)
REPOS_DIR=${REPOS_DIR:-$HOME/repos}
MONOGRES_DIR=${MONOGRES_DIR:-$REPOS_DIR/monogres}
SGC_DIR=${SGC_DIR:-$REPOS_DIR/stackgres-cloud}
MONO_REPO=${MONO_REPO:-teoincontatto/monogres}
SGC_REPO=${SGC_REPO:-ongres/stackgres-cloud}
BASE=${BASE:-buildbarn-containers}
UMBRELLA_PR=${UMBRELLA_PR:-276}
ISSUE_LABELS=${ISSUE_LABELS-containers}   # labels of the new issue, comma separated ("" = none)
PG_VERSIONS=${PG_VERSIONS:-"16.16 17.12 18.7"}

EXT= DRAFT= BODY= REVIEWERS= WORKFLOW=0 WATCH=0 STATUS=0 TARGETS= DRY=0 DIRECT=0 ALL_MINORS=0 PUBLISH=0
usage() { awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit "${1:-1}"; }
while getopts "e:d:b:r:t:wWsnDAPh" o; do case $o in
  e) EXT=$OPTARG;; d) DRAFT=$OPTARG;; b) BODY=$OPTARG;; r) REVIEWERS=$OPTARG;;
  t) TARGETS=$OPTARG;; w) WORKFLOW=1;; W) WATCH=1; WORKFLOW=1;; s) STATUS=1;; n) DRY=1;; D) DIRECT=1;; A) ALL_MINORS=1; WORKFLOW=1;; P) PUBLISH=1;; h) usage 0;; *) usage;; esac; done
[ -n "$EXT" ] || usage
ROOT=${DRAFTS_ROOT:-$HERE_DIR}/$EXT
DRAFT=${DRAFT:-$ROOT/catalog/$EXT}
BODY=${BODY:-$ROOT/ISSUE.md}
STATE=$ROOT/state.env
BRANCH=add-$EXT
CAT=build/catalog/extensions

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
# run: execute, or only print in dry run
run()  { if [ "$DRY" = 1 ]; then printf '   [dry-run] %s\n' "$*"; else "$@"; fi; }
save() { printf -v "$1" "%s" "$2"; [ "$DRY" = 1 ] && return 0; touch "$STATE"; sed -i "/^$1=/d" "$STATE"; echo "$1=$(printf %q "$2")" >> "$STATE"; }
ISSUE= MONO_SHA= SGC_SHA= MONO_PR= SGC_PR= RUN_DONE= RUN_ID= RUN_RESULT= RUN_FILLED= DEPLOY_ISSUE= UMBRELLA_DONE= ISSUE_FILLED= MODE= FIRST_RUN_ID= ALL_STARTED= ALL_REPORTED= DEPLOY_LABELED=
[ -f "$STATE" ] && . "$STATE"
# -A after a first run: start a second run, for all minors (the first run and its deploy issue are kept in the issue)
if [ "$ALL_MINORS" = 1 ] && [ "$STATUS" = 0 ] && [ -n "$RUN_DONE" ] && [ -z "$ALL_STARTED" ] && [ "$DRY" = 0 ]; then
  save FIRST_RUN_ID "$RUN_ID"; for k in RUN_DONE RUN_ID RUN_RESULT DEPLOY_ISSUE DEPLOY_LABELED; do save $k ""; eval "$k="; done
  save ALL_STARTED 1; ALL_STARTED=1
fi
[ -n "$ALL_STARTED" ] && ALL_MINORS=1
# mode: direct (-D, the agreed default: commit on the shared branch) or review (own branch add-<ext> + PRs)
if [ -n "$MODE" ]; then
  [ "$MODE" = direct ] && [ "$DIRECT" = 0 ] && [ "$STATUS" = 0 ] && [ -z "$SGC_SHA" ] && die "this extension was started with -D (direct): rerun with -D"
  [ "$MODE" = review ] && [ "$DIRECT" = 1 ] && die "this extension was started in review mode (branch add-$EXT + PRs): rerun without -D"
  [ "$MODE" = direct ] && DIRECT=1
fi
[ "$DIRECT" = 1 ] && BRANCH=$BASE
MODE_NAME=$([ "$DIRECT" = 1 ] && echo direct || echo review)

# check out the branch to commit on, up to date with GitHub
use_branch() {
  run git fetch -q origin
  if [ "$DIRECT" = 1 ]; then run git checkout -q "$BASE"; run git pull -q --ff-only origin "$BASE"
  elif git rev-parse -q --verify "refs/heads/$BRANCH" >/dev/null; then run git checkout -q "$BRANCH"
  else run git checkout -q "$BASE"; run git pull -q --ff-only origin "$BASE"; run git checkout -q -b "$BRANCH"; fi
}
# push; on the shared branch, if someone pushed meanwhile: rebase on it once and push again
push_branch() {
  if [ "$DRY" = 1 ]; then run git push -q -u origin "$BRANCH"; return; fi
  git push -q -u origin "$BRANCH" && return
  [ "$DIRECT" = 1 ] || die "push of $BRANCH failed"
  info "someone pushed to $BASE meanwhile: rebasing on it and pushing again"
  git pull -q --rebase origin "$BASE" || die "rebase on $BASE failed (a conflict): resolve it (git status), git push, then rerun"
  git push -q origin "$BRANCH" || die "push to $BASE failed again: rerun in a minute"
}

# replace the first <placeholder> of the issue body with a value
fill_issue() {
  local tmp; tmp=$(mktemp)
  gh issue view "$ISSUE" -R "$SGC_REPO" --json body -q .body \
    | awk -v p="$1" -v v="$2" '{ if (!d && (i = index($0, p))) { $0 = substr($0, 1, i-1) v substr($0, i+length(p)); d=1 } print }' > "$tmp"
  gh issue edit "$ISSUE" -R "$SGC_REPO" --body-file "$tmp" >/dev/null; rm -f "$tmp"
}
# the deploy issue the run opens ("Run <id> checked, built and tested ..."), if any yet
find_deploy_issue() { gh issue list -R "$SGC_REPO" --state all --search "$1 in:body" --json number -q '.[0].number // empty' 2>/dev/null; }
# the latest containers.yml run on the branch
latest_run() { gh run list -R "$SGC_REPO" --branch "$BRANCH" -w containers.yml -L1 --json databaseId -q '.[0].databaseId // empty' 2>/dev/null; }

# ---------------------------------------------------------------- -s: status report, read-only
if [ "$STATUS" = 1 ]; then
  command -v gh >/dev/null && gh auth status -h github.com >/dev/null 2>&1 || die "gh not installed or not logged in"
  say "status of $EXT (branch $BRANCH)"
  [ -n "$ISSUE" ] || ISSUE=$(gh issue list -R "$SGC_REPO" --state all --search "\"Containers: add extension $EXT\" in:title" --json number -q '.[0].number // empty')
  if [ -n "$ISSUE" ]; then
    gh issue view "$ISSUE" -R "$SGC_REPO" --json number,state,title,url \
      -q '"   issue          #\(.number) \(.state)  \(.title)\n                  \(.url)"'
    left=$(gh issue view "$ISSUE" -R "$SGC_REPO" --json body -q .body | grep -o '<[a-z ]*>' | sort -u | tr '\n' ' ' || true)
    [ -n "$left" ] && info "               placeholders still to fill: $left"
  else info "issue          none found"; fi
  next=
  if [ "$DIRECT" = 1 ]; then
    info "mode           direct: commits on $BASE, no PRs"
    [ -n "$MONO_SHA" ] && info "monogres       https://github.com/$MONO_REPO/commit/$MONO_SHA"
    [ -n "$SGC_SHA" ] && info "stackgres      https://github.com/$SGC_REPO/commit/$SGC_SHA"
  fi
  for pair in $([ "$DIRECT" = 1 ] || echo "$MONO_REPO:monogres $SGC_REPO:stackgres-cloud"); do
    set -- ${pair%%:*} ${pair#*:}
    j=$(gh pr list -R "$1" --head "$BRANCH" --state all -L1 \
          --json number,url,state,isDraft,reviewDecision,reviewRequests,mergeable,statusCheckRollup -q '.[0] // empty')
    if [ -z "$j" ]; then info "$(printf '%-14s' "$2 PR") none"; next=${next:-"open the PRs: run without -s"}; continue; fi
    jq -r --arg n "$2 PR" '
      def checks: [.statusCheckRollup[]? | (.conclusion // .state // .status // "?")] | group_by(.) | map("\(.[0]) \(length)") | join(", ");
      "   \($n | .+ " " * (14 - length)) #\(.number) \(.state)\(if .isDraft then " (draft)" else "" end)  review: \(.reviewDecision // "none yet")  mergeable: \(.mergeable)\n                  checks: \(checks | if . == "" then "none" else . end)   reviewers asked: \([.reviewRequests[]? | (.login // .name)] | if length == 0 then "none" else join(", ") end)\n                  \(.url)"' <<<"$j"
    st=$(jq -r .state <<<"$j"); rd=$(jq -r '.reviewDecision // ""' <<<"$j"); nrev=$(jq -r '.reviewRequests | length' <<<"$j")
    case "$st" in
      OPEN) if [ "$rd" = APPROVED ]; then next=${next:-"$2 PR approved: ask a maintainer to merge it (monogres first, no squash)"}
            elif [ "$nrev" = 0 ] && [ -z "$rd" ]; then next=${next:-"add reviewers: gh pr edit <$2 PR url> --add-reviewer <login>"}
            else next=${next:-"waiting for the reviewers of the $2 PR"}; fi ;;
      CLOSED) next=${next:-"$2 PR was CLOSED without merging: check why"} ;;
    esac
  done
  rid=${RUN_ID:-$(latest_run)}
  if [ -n "$rid" ]; then
    gh run view "$rid" -R "$SGC_REPO" --json databaseId,status,conclusion,createdAt,url \
      -q '"   workflow run   \(.databaseId) \(.status) \(.conclusion // "")  started \(.createdAt)\n                  \(.url)"'
    rs=$(gh run view "$rid" -R "$SGC_REPO" --json status,conclusion -q '"\(.status) \(.conclusion)"')
    case "$rs" in
      "completed success") ;;
      completed*) next="workflow run $rid failed: gh run view $rid -R $SGC_REPO --log-failed" ;;
      *) next=${next:-"workflow run $rid still running: $0 -e $EXT -W"} ;;
    esac
    dep=${DEPLOY_ISSUE:-$(find_deploy_issue "$rid")}
    if [ -n "$dep" ]; then
      gh issue view "$dep" -R "$SGC_REPO" --json number,state,labels,url \
        -q '"   deploy issue   #\(.number) \(.state)  labels: \([.labels[].name] | if length == 0 then "none" else join(", ") end)\n                  \(.url)"'
    elif [ "$rs" = "completed success" ]; then info "deploy issue   none found for run $rid (yet)"; fi
  else info "workflow run   none on $BRANCH"; next=${next:-"start the workflow: $0 -e $EXT -w -W"}; fi
  say "next"; info "${next:-nothing pending}"
  exit 0
fi

# ---------------------------------------------------------------- 0. checks
say "0. checks"
for t in git jq; do command -v $t >/dev/null || die "$t not installed"; done
if [ "$DRY" = 0 ]; then
  command -v gh >/dev/null || die "gh not installed (see GitHub CLI install for RHEL/Alma)"
  gh auth status -h github.com >/dev/null 2>&1 || die "gh not logged in: gh auth login (or export GH_TOKEN)"
  for r in "$MONO_REPO" "$SGC_REPO"; do
    [ "$(gh api "repos/$r" --jq .permissions.push 2>/dev/null)" = true ] || die "no push access to $r (invite accepted? right account in gh auth status?)"
  done
  info "gh logged in, push access to $MONO_REPO and $SGC_REPO"
fi
[ -d "$MONOGRES_DIR/.git" ] || die "no monogres checkout at $MONOGRES_DIR"
[ -d "$SGC_DIR/.git" ]      || die "no stackgres-cloud checkout at $SGC_DIR"
[ -f "$BODY" ]              || die "issue body not found: $BODY"
for f in about.json monobot.json repo.json metadata/upstream.json; do
  [ -f "$DRAFT/$f" ] || die "draft file missing: $DRAFT/$f"
done
for f in $(find "$DRAFT" -name '*.json'); do jq empty "$f" 2>/dev/null || die "invalid JSON: $f"; done
[ "$(jq -r .name "$DRAFT/monobot.json")" = "$EXT" ] || die "monobot.json name is not $EXT"
VER=$(jq -r '.versions.pin[0]' "$DRAFT/monobot.json")
[ -n "$VER" ] && [ "$VER" != null ] || die "no versions.pin in monobot.json"
[ -d "$DRAFT/metadata/$VER" ] || die "draft has no metadata/$VER/"
for d in "$MONOGRES_DIR" "$SGC_DIR"; do
  [ -z "$(git -C "$d" status --porcelain --ignore-submodules=all)" ] || die "uncommitted changes in $d: commit or stash them first"
done
info "extension $EXT $VER   mode $MODE_NAME   commits on $BRANCH"
save MODE "$MODE_NAME"
info "draft $DRAFT"
[ -n "$ISSUE" ] && info "resuming: issue #$ISSUE${MONO_SHA:+, monogres $MONO_SHA}${SGC_SHA:+, stackgres-cloud $SGC_SHA}"

# ---------------------------------------------------------------- 1. issue
say "1. issue in $SGC_REPO"
lab=(); for l in ${ISSUE_LABELS//,/ }; do lab+=(--label "$l"); done
if [ -n "$ISSUE" ]; then info "already created: #$ISSUE"
  # make sure it has the labels (e.g. created before they were added here)
  [ "$DRY" = 0 ] && [ -n "$ISSUE_LABELS" ] && gh issue edit "$ISSUE" -R "$SGC_REPO" --add-label "$ISSUE_LABELS" >/dev/null 2>&1 || true
elif [ "$DRY" = 1 ]; then run gh issue create -R "$SGC_REPO" -t "Containers: add extension $EXT" -F "$BODY" "${lab[@]}"; ISSUE=NNN
else
  for l in ${ISSUE_LABELS//,/ }; do   # gh refuses to create the issue if a label does not exist in the repo
    gh label list -R "$SGC_REPO" -L 500 --json name -q '.[].name' | grep -qxF "$l" \
      || die "label '$l' does not exist in $SGC_REPO (labels there: gh label list -R $SGC_REPO); set ISSUE_LABELS=..."
  done
  url=$(gh issue create -R "$SGC_REPO" -t "Containers: add extension $EXT" -F "$BODY" "${lab[@]}")
  ISSUE=${url##*/}; save ISSUE "$ISSUE"; info "created #$ISSUE  $url  (labels: ${ISSUE_LABELS:-none})"
fi

# ---------------------------------------------------------------- 2. monogres
say "2. monogres: $BRANCH with the catalog entry"
if [ -n "$MONO_SHA" ]; then info "already pushed: $MONO_SHA"
else
  cd "$MONOGRES_DIR"
  use_branch
  if [ "$DRY" = 0 ] && git ls-tree -d --name-only "origin/$BASE" "$CAT/$EXT" | grep -q .; then
    die "$EXT is already in monogres $BASE: someone added it"
  fi
  run git config hooks.allowedPaths "$CAT/$EXT $CAT/index.json"      # for the commit guard, if installed
  run mkdir -p "$CAT/$EXT"
  run cp -r "$DRAFT/." "$CAT/$EXT/"
  if [ "$DRY" = 1 ]; then info "[dry-run] jq: add \"$EXT\" to .extensions of $CAT/index.json (sorted)"
  else
    jq --arg e "$EXT" '.extensions |= (. + [$e] | unique)' "$CAT/index.json" > "$CAT/index.json.tmp"
    mv "$CAT/index.json.tmp" "$CAT/index.json"
  fi
  run git add "$CAT/$EXT" "$CAT/index.json"
  if [ "$DRY" = 1 ] || ! git diff --cached --quiet; then
    run git commit -q -m "feat(catalog/extensions): add $EXT" \
      -m "$EXT $VER: $(jq -r .latest.description "$DRAFT/about.json")" \
      -m "Part of $SGC_REPO#$ISSUE"
  fi
  push_branch
  if [ "$DRY" = 1 ]; then MONO_SHA=MONOSHA; else MONO_SHA=$(git rev-parse HEAD); save MONO_SHA "$MONO_SHA"; fi
  info "monogres commit $MONO_SHA"
fi

# ---------------------------------------------------------------- 3. stackgres-cloud
say "3. stackgres-cloud: $BRANCH with the submodule bump"
if [ -n "$SGC_SHA" ]; then info "already pushed: $SGC_SHA"
else
  cd "$SGC_DIR"
  use_branch
  run git config hooks.allowedPaths "containers/monogres"
  # the bump never moves the pointer backwards: if someone already bumped past our commit, keep theirs
  # (it contains ours) and still commit, empty, so the "Closes #<issue>" commit exists
  bump() {
    run git submodule update -q --init containers/monogres
    run git -C containers/monogres fetch -q origin "$BRANCH"
    local cur pin; cur=$(git ls-tree HEAD containers/monogres | awk '{print $3}'); pin=$MONO_SHA
    if [ "$DRY" = 0 ] && ! git -C containers/monogres cat-file -e "$MONO_SHA^{commit}" 2>/dev/null; then
      git -C containers/monogres fetch -q origin 2>/dev/null
      git -C containers/monogres cat-file -e "$MONO_SHA^{commit}" 2>/dev/null \
        || die "monogres commit $MONO_SHA not found from the submodule's remote ($(git -C containers/monogres remote get-url origin)): is it pushed to $MONO_REPO?"
    fi
    if [ "$DRY" = 0 ] && [ -n "$cur" ] && git -C containers/monogres merge-base --is-ancestor "$MONO_SHA" "$cur" 2>/dev/null; then
      pin=$cur; info "the submodule already points at ${cur:0:8}, which includes $EXT: keeping it"
    elif [ "$DRY" = 0 ] && [ -n "$cur" ] && ! git -C containers/monogres merge-base --is-ancestor "$cur" "$MONO_SHA" 2>/dev/null; then
      die "submodule pin ${cur:0:8} and monogres $MONO_SHA have diverged: bump by hand"
    fi
    run git -C containers/monogres checkout -q "$pin"
    run git add containers/monogres
    run git commit -q --allow-empty -m "build(containers): bump monogres to add extension $EXT" \
      -m "monogres ${pin:0:12} (branch $BRANCH): $EXT $VER." \
      -m "Closes #$ISSUE"
  }
  bump
  if [ "$DRY" = 1 ] || [ "$DIRECT" = 0 ]; then push_branch
  else   # shared branch: if someone pushed meanwhile, drop our local commit, redo the bump on top of theirs
    for try in 1 2 3; do
      git push -q origin "$BRANCH" && break
      [ $try = 3 ] && die "push to $BASE rejected 3 times: rerun in a few minutes"
      info "someone pushed to $BASE meanwhile: redoing the bump on top of it (try $((try+1)))"
      git fetch -q origin; git reset -q --hard "origin/$BASE"; bump
    done
  fi
  if [ "$DRY" = 1 ]; then SGC_SHA=SGCSHA; else SGC_SHA=$(git rev-parse HEAD); save SGC_SHA "$SGC_SHA"; fi
  info "stackgres-cloud commit $SGC_SHA"
fi

# ---------------------------------------------------------------- 4. pull requests
say "4. pull requests (base $BASE)"
rev=(); [ -n "$REVIEWERS" ] && rev=(--reviewer "$REVIEWERS")
if [ "$DIRECT" = 1 ]; then info "direct mode: no PRs, the commits are on $BASE (the agreed default)"; MONO_PR=-; SGC_PR=-; fi
if [ -n "$MONO_PR" ]; then [ "$MONO_PR" = - ] || info "monogres PR already open: $MONO_PR"
else
  b="Adds $EXT $VER to the catalog (build/catalog/extensions/$EXT and its line in index.json).

Part of $SGC_REPO#$ISSUE. The stackgres-cloud PR bumps the submodule to this commit ($MONO_SHA): merge this one first, without squashing, so that commit stays on $BASE."
  if [ "$DRY" = 1 ]; then run gh pr create -R "$MONO_REPO" --base "$BASE" --head "$BRANCH" -t "feat(catalog/extensions): add $EXT" -b "..." "${rev[@]}"; MONO_PR=MONO_PR_URL
  else MONO_PR=$(gh pr create -R "$MONO_REPO" --base "$BASE" --head "$BRANCH" -t "feat(catalog/extensions): add $EXT" -b "$b" "${rev[@]}"); save MONO_PR "$MONO_PR"; fi
  info "monogres PR $MONO_PR"
fi
if [ -n "$SGC_PR" ]; then info "stackgres-cloud PR already open: $SGC_PR"
else
  b="Containers: add extension $EXT $VER.

Bumps containers/monogres to $MONO_SHA ($MONO_PR). Merge that PR first.

Closes #$ISSUE
Part of #$UMBRELLA_PR"
  if [ "$DRY" = 1 ]; then run gh pr create -R "$SGC_REPO" --base "$BASE" --head "$BRANCH" -t "Containers: add extension $EXT" -b "..." "${rev[@]}"; SGC_PR=SGC_PR_URL
  else SGC_PR=$(gh pr create -R "$SGC_REPO" --base "$BASE" --head "$BRANCH" -t "Containers: add extension $EXT" -b "$b" "${rev[@]}"); save SGC_PR "$SGC_PR"; fi
  info "stackgres-cloud PR $SGC_PR"
fi

# ---------------------------------------------------------------- 5. fill the issue's <commit> placeholders
say "5. issue #$ISSUE: fill in the commits"
if [ -n "$ISSUE_FILLED" ]; then info "already done"
elif [ "$DRY" = 1 ]; then info "[dry-run] gh issue edit $ISSUE: 1st <commit> -> monogres sha, 2nd -> stackgres-cloud sha"
else
  tmp=$(mktemp)
  gh issue view "$ISSUE" -R "$SGC_REPO" --json body -q .body \
    | awk -v a="${MONO_SHA:0:7}" -v b="${SGC_SHA:0:8}" '{ if (!d1 && sub(/<commit>/, a)) d1=1; if (!d2 && sub(/<commit>/, b)) d2=1; print }' > "$tmp"
  gh issue edit "$ISSUE" -R "$SGC_REPO" --body-file "$tmp" >/dev/null; rm -f "$tmp"
  save ISSUE_FILLED 1; info "done"
fi

# ---------------------------------------------------------------- 6. workflow (optional, only this extension's targets)
say "6. containers workflow on $BRANCH"
if [ "$WORKFLOW" = 0 ]; then info "skipped (add -w to run it)"
elif [ -n "$RUN_DONE" ]; then info "already started (see gh run list -R $SGC_REPO --branch $BRANCH)"
else
  # targets: -t, else the real list from containers/bin/containers list targets (agreed way), else the name pattern
  if [ -z "$TARGETS" ] && [ "$DRY" = 0 ] && [ "${LIST_TARGETS:-1}" = 1 ]; then
    info "asking containers/bin/containers list targets --group extension (up to 10 min) ..."
    TARGETS=$(cd "$SGC_DIR" && timeout 600 containers/bin/containers list targets --group extension 2>/dev/null \
                | grep -oE "//containers:extension~$EXT~[^ ]*~push~release" | sort -uV)
    if [ -n "$TARGETS" ] && [ "$ALL_MINORS" = 0 ]; then   # first run: the latest minor of each major only
      TARGETS=$(awk -F'~postgres~' '{ split($2, v, "~"); split(v[1], m, "."); last[m[1]] = $0 } END { for (k in last) print last[k] }' <<<"$TARGETS" | sort -V)
    fi
    TARGETS=$(tr '\n' ' ' <<<"$TARGETS"); TARGETS=${TARGETS% }
    if [ -n "$TARGETS" ]; then info "from list targets: $(wc -w <<<"$TARGETS") target(s)$([ "$ALL_MINORS" = 1 ] && echo ', all minors' || echo ', latest minor per major')"
    else info "list targets gave nothing for $EXT here (needs bazel/docker, or the catalog entry is not seen): using the name pattern"; fi
  fi
  if [ -z "$TARGETS" ]; then
    pgs=$PG_VERSIONS
    if [ "$ALL_MINORS" = 1 ]; then   # every PostgreSQL minor >= 16 pinned in the monogres catalog
      pgs=$(jq -r '.versions.pin | keys[]' "$MONOGRES_DIR/build/catalog/postgres/monobot.json" 2>/dev/null | awk -F. '$1 >= 16' | sort -V | tr '\n' ' ')
      [ -n "$pgs" ] || die "-A: cannot read the PostgreSQL minors from $MONOGRES_DIR/build/catalog/postgres/monobot.json"
      info "all minors from the monogres catalog: $pgs(check that stackgres-cloud builds them all: list targets is the reference)"
    fi
    for pg in $pgs; do TARGETS="$TARGETS //containers:extension~$EXT~$VER~postgres~$pg~push~release"; done
    TARGETS=${TARGETS# }
  fi
  [ -n "$TARGETS" ] || die "no targets: refusing to run the workflow without targets (it would build everything)"
  info "targets: $TARGETS"
  before=$([ "$DRY" = 1 ] || latest_run)
  run gh workflow run containers.yml -R "$SGC_REPO" --ref "$BRANCH" -f targets="$TARGETS"
  save RUN_DONE 1
  if [ "$DRY" = 0 ]; then   # the new run's id: the latest run on the branch that was not there before
    for i in $(seq 1 30); do RUN_ID=$(latest_run); [ -n "$RUN_ID" ] && [ "$RUN_ID" != "$before" ] && break; RUN_ID=; sleep 5; done
    [ -n "$RUN_ID" ] && save RUN_ID "$RUN_ID" && info "run $RUN_ID: https://github.com/$SGC_REPO/actions/runs/$RUN_ID"
  fi
fi

# ---------------------------------------------------------------- 7. comment on the umbrella PR
say "7. comment on #$UMBRELLA_PR"
if [ -n "$UMBRELLA_DONE" ]; then info "already done"
else
  if [ "$DIRECT" = 1 ]; then c="Containers: add extension $EXT: #$ISSUE"; else c="Containers: add extension $EXT: #$ISSUE ($SGC_PR, $MONO_PR)"; fi
  run gh pr comment "$UMBRELLA_PR" -R "$SGC_REPO" -b "$c"
  save UMBRELLA_DONE 1
fi

# ---------------------------------------------------------------- 8. wait for the run, fill the issue
say "8. workflow run result"
if [ "$WATCH" = 0 ]; then info "not waiting (add -W, or later: $0 -e $EXT -W;  status any time: $0 -e $EXT -s)"
elif [ "$DRY" = 1 ]; then info "[dry-run] gh run watch <run> --exit-status; fill <run id> and <deploy issue> in issue #$ISSUE"
else
  RUN_ID=${RUN_ID:-$(latest_run)}; [ -n "$RUN_ID" ] || die "no containers.yml run found on $BRANCH"
  save RUN_ID "$RUN_ID"
  if [ -z "$RUN_RESULT" ]; then
    info "waiting for run $RUN_ID (https://github.com/$SGC_REPO/actions/runs/$RUN_ID) ..."
    if gh run watch "$RUN_ID" -R "$SGC_REPO" --exit-status --interval 60 >/dev/null; then RUN_RESULT=success; else RUN_RESULT=failure; fi
    save RUN_RESULT "$RUN_RESULT"
  fi
  info "run $RUN_ID: $RUN_RESULT"
  if [ "$RUN_RESULT" != success ]; then
    save RUN_RESULT ""     # so a re-run after the fix watches again
    die "run $RUN_ID failed. See: gh run view $RUN_ID -R $SGC_REPO --log-failed   Fix on $BRANCH, push, then: $0 -e $EXT -w -W (after removing RUN_DONE/RUN_ID from $STATE)"
  fi
  if [ -z "$RUN_FILLED" ]; then fill_issue "<run id>" "$RUN_ID"; save RUN_FILLED 1; info "issue #$ISSUE: run id filled in"; fi
  if [ -z "$DEPLOY_ISSUE" ]; then
    for i in 1 2 3 4 5 6; do DEPLOY_ISSUE=$(find_deploy_issue "$RUN_ID"); [ -n "$DEPLOY_ISSUE" ] && break; sleep 10; done
    if [ -n "$DEPLOY_ISSUE" ]; then
      fill_issue "<deploy issue>" "$DEPLOY_ISSUE"; save DEPLOY_ISSUE "$DEPLOY_ISSUE"
      info "deploy issue #$DEPLOY_ISSUE (filled in issue #$ISSUE). Images go to sgcr.space when the label 'containers deploy' is added to it."
    else info "no deploy issue found for run $RUN_ID yet: check later with $0 -e $EXT -s"; fi
  else info "deploy issue #$DEPLOY_ISSUE"; fi
  # the all-minors run: the issue body keeps the first run, this one is reported as a comment
  if [ -n "$ALL_STARTED" ] && [ -z "$ALL_REPORTED" ]; then
    gh issue comment "$ISSUE" -R "$SGC_REPO" -b "All PostgreSQL 16.x / 17.x / 18.x minors: run $RUN_ID built and tested them${DEPLOY_ISSUE:+, offered in #$DEPLOY_ISSUE (label containers deploy)}. First run (latest minors): $FIRST_RUN_ID." >/dev/null
    save ALL_REPORTED 1; info "issue #$ISSUE: all-minors run reported in a comment"
  fi
  # -P: publish = add the label the containers workflow waits for on its deploy issue (the agreed way to deploy)
  if [ "$PUBLISH" = 1 ] && [ -n "$DEPLOY_ISSUE" ] && [ -z "$DEPLOY_LABELED" ]; then
    gh issue edit "$DEPLOY_ISSUE" -R "$SGC_REPO" --add-label "containers deploy" >/dev/null \
      && { save DEPLOY_LABELED 1; info "label 'containers deploy' added to #$DEPLOY_ISSUE: the deploy to sgcr.space starts (the issue closes when done; re-add the label to retry)"; } \
      || info "could not add the label to #$DEPLOY_ISSUE: add 'containers deploy' on the issue page"
  elif [ "$PUBLISH" = 0 ] && [ -n "$DEPLOY_ISSUE" ] && [ -z "$DEPLOY_LABELED" ]; then
    info "to deploy to sgcr.space: $0 -e $EXT -P   (or add the label 'containers deploy' to #$DEPLOY_ISSUE)"
  fi
fi
# -P later, after the run already finished
if [ "$PUBLISH" = 1 ] && [ "$WATCH" = 0 ] && [ -n "$DEPLOY_ISSUE" ] && [ -z "$DEPLOY_LABELED" ] && [ "$RUN_RESULT" = success ] && [ "$DRY" = 0 ]; then
  gh issue edit "$DEPLOY_ISSUE" -R "$SGC_REPO" --add-label "containers deploy" >/dev/null && { save DEPLOY_LABELED 1; info "label 'containers deploy' added to #$DEPLOY_ISSUE"; }
fi

# ---------------------------------------------------------------- summary
if [ "$DIRECT" = 1 ]; then
  say "done (direct mode: commits on $BASE, no PRs)"
  cat <<EOF
   issue            https://github.com/$SGC_REPO/issues/$ISSUE
   monogres         https://github.com/$MONO_REPO/commit/$MONO_SHA
   stackgres-cloud  https://github.com/$SGC_REPO/commit/$SGC_SHA
Next:
   - the workflow run (-w -W) is the test; if it fails, fix it with a new commit on $BASE (Closes #$ISSUE again)
   - the issue closes when the "Closes #$ISSUE" commit reaches the default branch (with PR #$UMBRELLA_PR)
   - after a green run: add the label "containers deploy" to the deploy issue the run opens
EOF
  exit 0
fi
say "done: waiting for review"
cat <<EOF
   issue            https://github.com/$SGC_REPO/issues/$ISSUE
   monogres PR      $MONO_PR
   stackgres PR     $SGC_PR
Next:
   - reviewers (if not given with -r):  gh pr edit <PR url> --add-reviewer <login>   (or on the PR page)
   - after the run: fill <run id> and the deploy issue number in issue #$ISSUE (gh issue edit $ISSUE -R $SGC_REPO)
   - reviewers merge: monogres PR first (no squash), then the stackgres-cloud PR
   - after it is built on $BASE: add the label "containers deploy" to the deploy issue the run opens
EOF
