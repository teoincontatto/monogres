#!/usr/bin/env bash
# One command per extension: prepare it (checks + drafts), show what was found, dry run, ask, then add it
# (issue with label containers, commits, build of its targets only, result) and report.
#
#   ./extension.sh <ext>               full flow; asks before anything is changed
#   ./extension.sh <ext> -y            no questions (still stops on a STOP, and on CHECKs unless -y given twice: -yy)
#   ./extension.sh <ext> -n            prepare + dry run only, change nothing
#   ./extension.sh <ext> -s            status: issue, commits / PRs, run, deploy issue, what to do next
#
#   -D            direct: commits on the shared buildbarn-containers branch, no PRs (agreed default)
#   -R            review: own branch add-<ext> + a PR in both repos
#                 (neither: direct when prepare says "easy", review otherwise)
#   -r LIST       reviewers for review mode, comma separated GitHub logins
#   -B            do not start the build run (default: start it and wait for the result)
#   -f            prepare again even if drafts exist (overwrites them)
#   -u URL        upstream repository, when it is not found by name
#   -A            all PostgreSQL minors: a second run after the first one (latest minor of 16/17/18)
#   -P            publish: after a green run, add the label "containers deploy" to the deploy issue (-> sgcr.space)
#
#   Typical:  ./extension.sh <ext>  ->  check the run  ->  ./extension.sh <ext> -P  (deploy latest minors)
#             ./extension.sh <ext> -A -P   (all minors, deploy)  ->  the issue can then be closed
#
# It runs prepare_extension.sh and add_extension.sh from its own folder; their options and env apply
# (DRAFTS_ROOT, MONOGRES_DIR, SGC_DIR, ISSUE_LABELS, PG_VERSIONS, LIST_TARGETS ...).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
HERE_DIR=$(cd "$(dirname "$0")" && pwd); [ -f "$HERE_DIR/ext.conf" ] && . "$HERE_DIR/ext.conf"   # local settings (REPOS_DIR, ...)
DRAFTS_ROOT=${DRAFTS_ROOT:-$HERE_DIR}; export DRAFTS_ROOT

EXT= MODE= REV= BUILD=1 FORCE=0 YES=0 DRYONLY=0 STATUS=0 URL= XFLAG=()
[ $# -ge 1 ] && [[ "$1" != -* ]] && { EXT=$1; shift; }
while getopts "DRr:BfynsAPu:h" o; do case $o in
  D) MODE=direct;; R) MODE=review;; r) REV=$OPTARG;; B) BUILD=0;; f) FORCE=1;; y) YES=$((YES+1));;
  n) DRYONLY=1;; s) STATUS=1;; A) XFLAG+=(-A);; P) XFLAG+=(-P);; u) URL=$OPTARG;; h) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0;;
  *) exit 1;; esac; done
shift $((OPTIND-1)); [ -z "$EXT" ] && [ $# -ge 1 ] && EXT=$1
[ -n "$EXT" ] || { awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 1; }

say() { printf '\n\033[1;36m######## %s\033[0m\n' "$*"; }
ask() { [ "$YES" -ge "${2:-1}" ] && return 0; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy] ]]; }
ROOT=$DRAFTS_ROOT/$EXT; REPORT=$ROOT/REPORT.md; STATE=$ROOT/state.env

if [ "$STATUS" = 1 ]; then exec "$HERE/add_extension.sh" -e "$EXT" -s; fi
if [ -f "$STATE" ] && grep -q "^SGC_SHA=." "$STATE" && [ ${#XFLAG[@]} -gt 0 ]; then
  MF=(); grep -q "^MODE=direct" "$STATE" && MF=(-D)
  exec "$HERE/add_extension.sh" -e "$EXT" "${MF[@]}" "${XFLAG[@]}" $(printf "%s" "${XFLAG[*]}" | grep -q -- -A && echo -W)
fi

# ------------------------------------------------------------ 1. prepare (or reuse the drafts)
if [ -f "$STATE" ] && grep -q '^ISSUE=' "$STATE"; then
  say "$EXT already started (issue $(sed -n 's/^ISSUE=//p' "$STATE")): continuing it"
elif [ -d "$ROOT/catalog/$EXT" ] && [ "$FORCE" = 0 ]; then
  say "1. prepare: drafts already in $ROOT (use -f to redo them)"
else
  say "1. prepare $EXT"
  "$HERE/prepare_extension.sh" -f ${URL:+-u "$URL"} "$EXT"; rc=$?
  [ -f "$REPORT" ] || { echo "prepare failed before writing a report" >&2; exit 1; }
  [ $rc -ne 0 ] && { echo; echo "STOP: prepare found a blocking problem (see $REPORT). Nothing was changed."; exit 1; }
fi
VERDICT=$(sed -n 's/^## Verdict: //p' "$REPORT" 2>/dev/null | head -1)
CHECKS=$(grep -c '^- \*\*CHECK\*\*' "$REPORT" 2>/dev/null || true)
grep -q '^- \*\*STOP\*\*' "$REPORT" 2>/dev/null && { echo "STOP in $REPORT: not adding $EXT."; exit 1; }

# ------------------------------------------------------------ 2. decide the mode
if [ -z "$MODE" ]; then
  MODE=$(sed -n 's/^MODE=//p' "$STATE" 2>/dev/null)
  [ -z "$MODE" ] && { [ "$VERDICT" = easy ] && MODE=direct || MODE=review; }
fi
MFLAG=(); [ "$MODE" = direct ] && MFLAG=(-D)
[ "$MODE" = review ] && [ -n "$REV" ] && MFLAG=(-r "$REV")
BFLAG=(); [ "$BUILD" = 1 ] && BFLAG=(-w -W)
say "2. $EXT: verdict ${VERDICT:-?}, ${CHECKS:-0} item(s) to check, mode $MODE, build ${BUILD/1/yes}"
if [ "${CHECKS:-0}" -gt 0 ]; then
  echo "Items to check (from $REPORT):"; grep '^- \*\*CHECK\*\*' "$REPORT" | sed 's/^- \*\*CHECK\*\*: /   - /'
  echo "Drafts: $ROOT/catalog/$EXT   issue body: $ROOT/ISSUE.md"
fi
[ "$MODE" = review ] && [ -z "$REV" ] && echo "(review mode without -r: add the reviewers on the PRs afterwards)"

# ------------------------------------------------------------ 3. dry run
say "3. dry run (changes nothing)"
"$HERE/add_extension.sh" -e "$EXT" "${MFLAG[@]}" "${BFLAG[@]}" -n | sed -n '/== 1\./,$p' || exit 1
[ "$DRYONLY" = 1 ] && { echo; echo "Dry run only (-n): nothing was changed."; exit 0; }

# ------------------------------------------------------------ 4. for real
echo
if [ "${CHECKS:-0}" -gt 0 ]; then
  ask "There are ${CHECKS} item(s) to check above. Have you reviewed them and the drafts, and want to add $EXT now?" 2 \
    || { echo "Stopped. Review $REPORT and the drafts, then run again."; exit 0; }
else
  ask "Add $EXT for real now (issue, commits$([ "$MODE" = review ] && echo ', PRs')$([ "$BUILD" = 1 ] && echo ', build run'))?" \
    || { echo "Stopped. Nothing was changed."; exit 0; }
fi
say "4. adding $EXT"
"$HERE/add_extension.sh" -e "$EXT" "${MFLAG[@]}" "${BFLAG[@]}" "${XFLAG[@]}"; rc=$?

say "5. status"
"$HERE/add_extension.sh" -e "$EXT" -s | sed -n '/== status/,$p'
exit $rc
