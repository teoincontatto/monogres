#!/usr/bin/env bash
# Prepare one extension for StackGres Containers from its NAME only: find it upstream, check everything it
# needs, and write the drafts that add_extension.sh uses. Changes nothing in the repos, nothing on GitHub.
#
#   ./prepare_extension.sh <extension>            e.g.  ./prepare_extension.sh pg_squeeze
#   ./prepare_extension.sh -u <repo url> <ext>    when the repo is not found by name (GitHub or PGXN URL)
#   ./prepare_extension.sh -f <ext>               overwrite existing drafts
#
# Checks:  already in the monogres catalog? already being added (branch add-<ext>, open issue)?
#          upstream repo, latest release tag, tarball + sha256, licence
#          build system (PGXS / meson / cmake / Rust pgrx), libraries it links -> Debian packages
#          shared_preload_libraries needed? logical decoding (wal_level=logical)? background worker?
#          PostgreSQL versions it supports (16 / 17 / 18 built today; 19 reported), extensions it requires
#          regression tests and whether they need a special config
# Writes:  <drafts>/<ext>/catalog/<ext>/...   catalog files (about, repo, monobot, metadata)
#          (<drafts> = DRAFTS_ROOT, default: the folder of this script)
#          <drafts>/<ext>/ISSUE.md            issue body for add_extension.sh
#          <drafts>/<ext>/REPORT.md           what was found and WHAT YOU NEED TO DO
#          <drafts>/<ext>/src/                the downloaded release (read only, never built)
# Then:    ./add_extension.sh -e <ext> -n   (dry run)   and   ./add_extension.sh -e <ext>
#
# Lookup order for the repo: -u, then <DRAFTS_ROOT>/extensions_list.tsv (name<TAB>version<TAB>url ..., your
# spreadsheet saved as TSV), then PGXN, then a GitHub search. Needs: curl, jq, tar, unzip; gh optional
# (logged in: also checks open issues / branches in ongres/stackgres-cloud and avoids API rate limits).
set -uo pipefail

HERE_DIR=$(cd "$(dirname "$0")" && pwd); [ -f "$HERE_DIR/ext.conf" ] && . "$HERE_DIR/ext.conf"   # local settings (REPOS_DIR, ...)
DRAFTS_ROOT=${DRAFTS_ROOT:-$HERE_DIR}
MONO_REPO=${MONO_REPO:-teoincontatto/monogres}
SGC_REPO=${SGC_REPO:-ongres/stackgres-cloud}
BASE=${BASE:-buildbarn-containers}
BUILT_PG=${BUILT_PG:-"16 17 18"}     # majors the containers build today
NEXT_PG=${NEXT_PG:-19}               # reported only: not in the catalog yet

URL= FORCE=0
usage() { awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit "${1:-1}"; }
while getopts "u:fh" o; do case $o in u) URL=$OPTARG;; f) FORCE=1;; h) usage 0;; *) usage;; esac; done
shift $((OPTIND-1)); EXT=${1:-}; [ -n "$EXT" ] || usage
[[ "$EXT" =~ ^[a-z0-9_]+$ ]] || { echo "extension name: lowercase letters, digits, _ only" >&2; exit 1; }

ROOT=$DRAFTS_ROOT/$EXT; OUT=$ROOT/catalog/$EXT; SRC=$ROOT/src; REPORT=$ROOT/REPORT.md
say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()   { printf '   \033[32mOK\033[0m    %s\n' "$*"; echo "- OK: $*" >> "$REPORT"; }
warn() { printf '   \033[33mCHECK\033[0m %s\n' "$*"; echo "- **CHECK**: $*" >> "$REPORT"; TODO+=("$*"); }
bad()  { printf '   \033[31mSTOP\033[0m  %s\n' "$*"; echo "- **STOP**: $*" >> "$REPORT"; STOPS+=("$*"); }
info() { printf '         %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
TODO=() STOPS=()
for t in curl jq tar git; do command -v $t >/dev/null || die "$t not installed"; done
GH=0; command -v gh >/dev/null && gh auth status -h github.com >/dev/null 2>&1 && GH=1
TOKEN=${GH_TOKEN:-$([ $GH = 1 ] && gh auth token 2>/dev/null)}
api() { curl -fsSL ${TOKEN:+-H "Authorization: Bearer $TOKEN"} -H 'Accept: application/vnd.github+json' "https://api.github.com/$1"; }

if [ -d "$OUT" ] && [ $FORCE = 0 ]; then die "drafts already exist in $ROOT (use -f to overwrite)"; fi
rm -rf "$OUT" "$SRC"; mkdir -p "$OUT" "$SRC"
printf '# %s: preparation report (%s)\n\n' "$EXT" "$(date -u '+%F %T UTC')" > "$REPORT"

# ------------------------------------------------------------------ 1. already done or in progress?
say "1. is $EXT already added, or being added?"
echo -e "\n## Already there / in progress\n" >> "$REPORT"
code=$(curl -s -o /dev/null -w '%{http_code}' ${TOKEN:+-H "Authorization: Bearer $TOKEN"} \
  "https://api.github.com/repos/$MONO_REPO/contents/build/catalog/extensions/$EXT?ref=$BASE")
case $code in
  200) bad "$EXT is ALREADY in the monogres catalog ($MONO_REPO $BASE): nothing to add";;
  404) ok "not in the monogres catalog yet";;
  *)   warn "could not check the monogres catalog (HTTP $code)";;
esac
git ls-remote --exit-code "https://github.com/$MONO_REPO.git" "refs/heads/add-$EXT" >/dev/null 2>&1 \
  && warn "branch add-$EXT already exists in $MONO_REPO: someone (you?) started it" || ok "no add-$EXT branch in monogres"
if [ $GH = 1 ]; then
  n=$(gh issue list -R "$SGC_REPO" --state all --search "\"$EXT\" in:title" --json number,title,state \
        -q "[.[] | select(.title | test(\"(^|[^a-z0-9_])$EXT([^a-z0-9_]|$)\"; \"i\"))] | map(\"#\(.number) \(.state) \(.title)\") | join(\"; \")")
  [ -n "$n" ] && warn "issues in $SGC_REPO mention $EXT: $n" || ok "no issue about $EXT in $SGC_REPO"
  gh api "repos/$SGC_REPO/branches/add-$EXT" >/dev/null 2>&1 && warn "branch add-$EXT already exists in $SGC_REPO" || ok "no add-$EXT branch in stackgres-cloud"
else
  warn "gh not logged in: open issues / branches in $SGC_REPO NOT checked (gh auth login)"
fi
info "also post in the channel thread that you are taking $EXT"

# ------------------------------------------------------------------ 2. upstream repository
say "2. upstream repository"
echo -e "\n## Upstream\n" >> "$REPORT"
if [ -z "$URL" ] && [ -f "$DRAFTS_ROOT/extensions_list.tsv" ]; then
  URL=$(awk -F'\t' -v e="$EXT" '$1 == e && $3 ~ /^https?:/ {print $3; exit}' "$DRAFTS_ROOT/extensions_list.tsv")
  [ -n "$URL" ] && info "from extensions_list.tsv: $URL"
fi
# a GitHub repo really is this extension when it has <ext>.control (or .control.in) at its root
has_control() { local r; for f in "$EXT.control" "$EXT.control.in" "src/$EXT.control" "src/$EXT.control.in" "$EXT/$EXT.control"; do
  r=$(curl -s -o /dev/null -w '%{http_code}' "https://raw.githubusercontent.com/$1/HEAD/$f"); [ "$r" = 200 ] && return 0; done; return 1; }
if [ -z "$URL" ]; then   # PGXN: extension -> distribution -> its META.json -> repository
  pj=$(curl -fsSL "https://api.pgxn.org/extension/$EXT.json" 2>/dev/null)
  if [ -n "$pj" ]; then
    pd=$(jq -r '.stable.dist // .testing.dist // empty' <<<"$pj"); pv=$(jq -r '.stable.version // .testing.version // empty' <<<"$pj")
    URL=$(curl -fsSL "https://api.pgxn.org/dist/$pd/$pv/META.json" 2>/dev/null | jq -r '.resources.repository.web // .resources.repository.url // empty')
    URL=${URL%.git}; URL=${URL/http:\/\//https://}; URL=${URL/git:\/\//https://}; URL=${URL/www.github.com/github.com}
    [ -n "$URL" ] && info "from PGXN (dist $pd $pv): $URL"
  fi
fi
if [ -z "$URL" ]; then   # GitHub search: repos named like the extension, the first one that has <ext>.control
  for full in $(api "search/repositories?q=$EXT+in:name&sort=stars&per_page=15" 2>/dev/null \
      | jq -r --arg e "$EXT" '.items[] | select((.name | ascii_downcase | gsub("-"; "_")) as $n
          | $n == $e or $n == "pg_" + $e or $n == "postgresql_" + $e or $n == "postgres_" + $e or ("pg_" + $n) == $e or ($n | contains($e))) | .full_name'); do
    if has_control "$full"; then URL=https://github.com/$full; info "from a GitHub search, has $EXT.control: $URL"; break; fi
  done
fi
if [[ "${URL:-}" =~ ^https://github\.com/([^/]+/[^/]+)/?$ ]]; then
  has_control "${BASH_REMATCH[1]}" && ok "$URL has $EXT.control: it is the extension" \
    || warn "$URL has no $EXT.control (root, src/ or $EXT/): if its control file is generated at build time that is fine, otherwise confirm it is the right project (or rerun with -u <url>)"
fi
[ -n "$URL" ] || { bad "upstream repository not found: rerun with -u <url>"; die "no repository"; }
URL=${URL%/}
if [[ "$URL" =~ ^https://github\.com/([^/]+)/([^/]+)$ ]]; then
  ORG=${BASH_REMATCH[1]}; NAME=${BASH_REMATCH[2]}; KIND=gh
elif [[ "$URL" =~ pgxn\.org ]]; then KIND=pgxn
else bad "only GitHub and PGXN sources are scripted ($URL): add this one by hand, like a similar catalog entry"; die "unsupported forge"; fi
ok "repository $URL"

# ------------------------------------------------------------------ 3. latest release, tarball, sha256
say "3. latest release"
if [ $KIND = gh ]; then
  REPO_JSON=$(api "repos/$ORG/$NAME") || die "GitHub API failed for $ORG/$NAME (rate limit? gh auth login)"
  NAME=$(jq -r .name <<<"$REPO_JSON"); ORG=$(jq -r .owner.login <<<"$REPO_JSON")
  [ "$(jq -r .archived <<<"$REPO_JSON")" = true ] && warn "upstream repository is ARCHIVED (unmaintained)"
  # tags that look like releases; version = the digits, _ or - read as dots; no rc/beta/alpha/debian
  TAG=$(git ls-remote --tags --refs "https://github.com/$ORG/$NAME.git" 2>/dev/null | sed 's#.*refs/tags/##' \
        | grep -viE 'rc|beta|alpha|debian|pre|dev|snapshot|test' \
        | awk '{v=$0; sub(/^[^0-9]*/, "", v); gsub(/[_-]/, ".", v); if (v ~ /^[0-9]+(\.[0-9]+)*$/) print v "\t" $0}' \
        | sort -t$'\t' -k1,1V | tail -1 | cut -f2)
  [ -n "$TAG" ] || { bad "no release tag upstream: the catalog needs a tagged release (or a pinned commit, by hand)"; die "no tag"; }
  VER=$(sed -E 's/^[^0-9]*//; s/[_-]/./g' <<<"$TAG")
  last_commit=$(api "repos/$ORG/$NAME/commits?per_page=1" 2>/dev/null | jq -r '.[0].commit.committer.date // empty')
  TARBALL="https://github.com/$ORG/$NAME/archive/refs/tags/$TAG.tar.gz"
  curl -fsSL -o "$SRC/$TAG.tar.gz" "$TARBALL" || die "download failed: $TARBALL"
  SHA=$(sha256sum "$SRC/$TAG.tar.gz" | cut -d' ' -f1)
  TOP=$(tar tzf "$SRC/$TAG.tar.gz" | head -1 | cut -d/ -f1)
  tar xzf "$SRC/$TAG.tar.gz" -C "$SRC"
  # catalog templates: tag from the version when it can be, else the literal tag
  if   [ "$TAG" = "v$VER" ]; then TAGT='v{version}'; elif [ "$TAG" = "$VER" ]; then TAGT='{version}'; else TAGT=$TAG; fi
  if   [ "$TOP" = "$NAME-$VER" ]; then STRIP='{name}-{version}'; elif [ "$TOP" = "$NAME-$TAG" ]; then STRIP='{name}-{tag}'; else STRIP=$TOP; fi
  SOURCES=$(jq -n --arg t "$TAGT" --arg o "$ORG" --arg n "$NAME" --arg s "$STRIP" \
    '{gh: {tag: $t, gh_org: $o, name: $n, filename: "{tag}", strip_prefix: $s, url: "https://github.com/{gh_org}/{name}/archive/refs/tags/{filename}.tar.gz"}}')
else
  command -v unzip >/dev/null || die "unzip not installed (needed for PGXN sources): sudo dnf install -y unzip"
  P=$(curl -fsSL "https://api.pgxn.org/v1/dist/$EXT.json") || die "PGXN lookup failed"
  VER=$(jq -r '.releases.stable[0].version' <<<"$P"); TAG=pgxn; ORG=; NAME=$EXT; last_commit=
  TARBALL="https://api.pgxn.org/dist/$EXT/$VER/$EXT-$VER.zip"
  curl -fsSL -o "$SRC/$EXT-$VER.zip" "$TARBALL" || die "download failed: $TARBALL"
  SHA=$(sha256sum "$SRC/$EXT-$VER.zip" | cut -d' ' -f1); unzip -q "$SRC/$EXT-$VER.zip" -d "$SRC"; TOP=$EXT-$VER
  SOURCES=$(jq -n '{pgxn: {name: "{name}", strip_prefix: "{name}-{version}", url: "https://api.pgxn.org/dist/{name}/{version}/{name}-{version}.zip"}}')
  REPO_JSON='{}'
fi
S=$SRC/$TOP
ok "latest release $VER (tag $TAG)${last_commit:+, last upstream commit ${last_commit%%T*}}"
ok "tarball $TARBALL"
info "sha256 $SHA"

# ------------------------------------------------------------------ 4. what it is made of
say "4. build: system, libraries, preload, PostgreSQL versions"
echo -e "\n## Build\n" >> "$REPORT"
DIFFICULTY=easy
CTRL=$(find "$S" -maxdepth 3 -name '*.control' -not -path '*/test/*' | sort)
CTRLIN=$(find "$S" -maxdepth 3 \( -name '*.control.in' -o -name '*.control.template' -o -name 'control.in' \) | sort)
[ -n "$CTRL$CTRLIN" ] || bad "no .control file: not a CREATE EXTENSION extension (a tool or library? out of scope)"
[ -n "$CTRLIN" ] && warn "control file is generated at build time ($(basename -a $CTRLIN | tr '\n' ' ')): fill metadata/$VER/control.json from the built one"
if [ -f "$S/Cargo.toml" ] && grep -q pgrx "$S/Cargo.toml"; then
  DIFFICULTY=hard; warn "Rust / pgrx extension: needs the Rust toolchain in monogres (look at pg_graphql, pg_jsonschema, vectors in the catalog)"
elif [ -f "$S/CMakeLists.txt" ]; then DIFFICULTY=medium; warn "CMake build (not plain PGXS): copy from a cmake extension in the catalog (e.g. h3-like / timescaledb)"
elif [ -f "$S/meson.build" ] && ! grep -q PGXS "$S/Makefile" 2>/dev/null; then DIFFICULTY=medium; warn "meson build: check how monoext builds meson extensions"
elif grep -qs 'PGXS' "$S/Makefile" "$S"/Makefile.* "$S/src/Makefile"; then ok "plain PGXS Makefile$([ -f "$S/src/Makefile" ] && ! grep -qs PGXS "$S/Makefile" && echo ' (in src/)')"
elif [ -x "$S/configure" ] || [ -f "$S/configure.ac" ]; then DIFFICULTY=medium; warn "autoconf build (./configure): see how the catalog builds postgis / pgrouting-like entries"
else DIFFICULTY=medium; warn "unrecognised build system: look at the sources"; fi

# libraries it links -> Debian packages (12 bookworm / 13 trixie)
declare -A DEVPKG=( [curl]=libcurl4-openssl-dev [ssl]=libssl-dev [crypto]=libssl-dev [xml2]=libxml2-dev [z]=zlib1g-dev
  [lz4]=liblz4-dev [zstd]=libzstd-dev [protobuf-c]=libprotobuf-c-dev [icuuc]=libicu-dev [icui18n]=libicu-dev
  [pcre]=libpcre3-dev [pcre2-8]=libpcre2-dev [sqlite3]=libsqlite3-dev [mysqlclient]=default-libmysqlclient-dev
  [sybdb]=freetds-dev [uuid]=uuid-dev [geos_c]=libgeos-dev [proj]=libproj-dev [gdal]=libgdal-dev [memcached]=libmemcached-dev
  [mongoc-1.0]=libmongoc-dev [bson-1.0]=libbson-dev [sasl2]=libsasl2-dev [ldap]=libldap-dev [krb5]=libkrb5-dev
  [gssapi_krb5]=libkrb5-dev [readline]=libreadline-dev [yaml]=libyaml-dev [sodium]=libsodium-dev [ical]=libical-dev
  [rdkafka]=librdkafka-dev [hiredis]=libhiredis-dev [jansson]=libjansson-dev [cjson]=libcjson-dev [xslt]=libxslt1-dev )
declare -A RTPKG=( [curl]=libcurl4 [ssl]=libssl3 [crypto]=libssl3 [xml2]=libxml2 [z]=zlib1g [lz4]=liblz4-1 [zstd]=libzstd1
  [protobuf-c]=libprotobuf-c1 [sqlite3]=libsqlite3-0 [uuid]=libuuid1 [sodium]=libsodium23 [yaml]=libyaml-0-2 [hiredis]="libhiredis0.14 / 1.1.0"
  [xslt]=libxslt1.1 [pcre2-8]=libpcre2-8-0 [jansson]=libjansson4 [sasl2]=libsasl2-2 [ldap]="libldap-2.5-0 / libldap2" )
LIBS=$(grep -hsE '^\s*(SHLIB_LINK|PG_LIBS|LIBS|PG_LDFLAGS)\s*[+:]?=' "$S"/Makefile* "$S"/*/Makefile* 2>/dev/null | grep -oE -- '-l[a-zA-Z0-9_+.-]+' | sed 's/^-l//' | sort -u)
PKGC=$(grep -hsoE 'pkg-config[^)]*--libs[^)]*' "$S"/Makefile* 2>/dev/null | grep -oE '[a-z0-9_+.-]+$' | sort -u)
HDRS=$(grep -rhoE '#include\s*<(curl|openssl|libxml|zlib|lz4|zstd|protobuf-c|unicode|pcre2?|sqlite3|mysql|sybdb|uuid|geos_c|proj|gdal|libmemcached|mongoc|bson|sodium|yaml|libical|librdkafka|hiredis|jansson|cjson|libxslt)[^>]*>' "$S" --include='*.[ch]' 2>/dev/null | sed -E 's/#include\s*<([^/>.]+).*/\1/' | sort -u)
DEPS_BT=() DEPS_RT=() UNKNOWN=()
for l in $LIBS $PKGC; do
  case $l in pq|pgcommon|pgport|m|dl|pthread|rt|c|stdc++) continue;; esac
  if [ -n "${DEVPKG[$l]:-}" ]; then DEPS_BT+=("${DEVPKG[$l]}"); [ -n "${RTPKG[$l]:-}" ] && DEPS_RT+=("${RTPKG[$l]}") || UNKNOWN+=("runtime package of lib$l")
  else UNKNOWN+=("lib$l"); fi
done
[ -n "$HDRS" ] && info "includes external headers: $(echo $HDRS)"
if [ ${#DEPS_BT[@]} = 0 ] && [ ${#UNKNOWN[@]} = 0 ]; then
  [ -n "$HDRS" ] && warn "uses headers of $(echo $HDRS) but links nothing explicitly: check its Makefile" || ok "no external library"
else
  [ "$DIFFICULTY" = easy ] && DIFFICULTY=medium
  mapfile -t DEPS_BT < <(printf '%s\n' "${DEPS_BT[@]}" | sort -u); mapfile -t DEPS_RT < <(printf '%s\n' "${DEPS_RT[@]}" | sort -u)
  [ ${#DEPS_BT[@]} -gt 0 ] && warn "needs Debian build packages: ${DEPS_BT[*]}; runtime: ${DEPS_RT[*]:-?} (added to monobot.json/repo.json deps: verify names for Debian 12 and 13)"
  [ ${#UNKNOWN[@]} -gt 0 ] && warn "libraries not mapped to a Debian package, find them: ${UNKNOWN[*]}"
fi

# preload / logical decoding / workers
CSRC=$(find "$S" -name '*.c' -not -path '*/test/*' 2>/dev/null)
PRELOAD=0 LOGICAL=0
if [ -n "$CSRC" ]; then
  if grep -lsE 'process_shared_preload_libraries_in_progress|shmem_request_hook|RequestAddinShmemSpace|RequestNamedLWLockTranche' $CSRC >/dev/null \
     || grep -sqiE "shared_preload_libraries *= *'?[a-z_,]*$EXT" "$S"/README* "$S"/*.md 2>/dev/null; then
    PRELOAD=1; warn "needs shared_preload_libraries = '$EXT' (shared memory / workers / says so in its README): set in smoke test, and in the issue"
  else ok "no shared_preload_libraries needed (no shared memory request, README does not ask for it)"; fi
  grep -lsq '_PG_output_plugin_init' $CSRC && { LOGICAL=1; warn "logical decoding plugin: tests need wal_level = logical (see wal2json / decoderbufs: temp_config logical.conf)"; }
  grep -lsE 'RegisterBackgroundWorker|RegisterDynamicBackgroundWorker' $CSRC >/dev/null && info "starts background workers"
  grep -sqiE 'wal_level *= *logical' "$S"/README* "$S"/*.md 2>/dev/null && [ $LOGICAL = 0 ] && { LOGICAL=1; warn "README asks for wal_level = logical: its tests need a temp config (like wal2json's logical.conf)"; }
else
  ok "no C code: SQL-only extension"
fi

# PostgreSQL versions
ERRLINE=; [ -n "$CSRC" ] && ERRLINE=$(grep -hE '#error.*(PostgreSQL|version)' $CSRC 2>/dev/null | head -1)
CI=$(cat "$S"/.github/workflows/*.y*ml "$S"/.travis.yml 2>/dev/null | grep -iE "pg|postgres|version" | grep -oE "\b1[0-9]\b" | sort -un | tr "\n" " ")
METAPG=$(jq -r '.prereqs.runtime.requires.PostgreSQL // empty' "$S/META.json" 2>/dev/null)
[ -n "$ERRLINE" ] && info "source says: $(sed 's/^ *//' <<<"$ERRLINE")"
[ -n "$METAPG" ] && info "META.json: PostgreSQL >= $METAPG"
[ -n "$CI" ] && info "versions in its CI files: $CI"
for v in $BUILT_PG; do
  if [ -n "$CI" ] && ! grep -qw "$v" <<<"$CI"; then warn "PostgreSQL $v is not in its CI: the build may fail there (the run will tell)"; fi
done
[ -n "$CI" ] && grep -qw 18 <<<"$CI" && ok "upstream CI covers PostgreSQL 18"
if [ -n "$CI" ] && grep -qw "$NEXT_PG" <<<"$CI"; then info "upstream already tests PostgreSQL $NEXT_PG"; else info "PostgreSQL $NEXT_PG: not in its CI (and not in the catalog yet either)"; fi

# extension requires
REQ=$(grep -hsE '^\s*requires' $CTRL 2>/dev/null | sed -E "s/^[^=]*=\s*//; s/['\"]//g; s/,/ /g")
if [ -n "$REQ" ]; then
  IDX=$(curl -fsSL "https://raw.githubusercontent.com/$MONO_REPO/$BASE/build/catalog/extensions/index.json" 2>/dev/null)
  for r in $REQ; do
    if jq -e --arg r "$r" '(.contrib + .extensions) | index($r)' <<<"$IDX" >/dev/null 2>&1; then ok "requires $r: in the catalog"
    else bad "requires extension $r, which is NOT in the catalog: add $r first"; fi
  done
fi

# tests
REGRESS=$(grep -hsE '^\s*REGRESS\s*[+:]?=' "$S"/Makefile* "$S"/src/Makefile | head -1 | sed -E 's/^[^=]*=\s*//')
RPTS=$(grep -hsE '^\s*REGRESS_OPTS' "$S"/Makefile* | head -1 | sed -E 's/^[^=]*=\s*//')
if [ -n "$REGRESS" ]; then info "regression tests: $REGRESS ${RPTS:+(opts: $RPTS)}"
  grep -qE 'temp-config|temp_config' <<<"$RPTS" && warn "its tests use a temp config ($RPTS): set test_overrides.regress.temp_config (see pg_wait_sampling)"
  [ $PRELOAD = 1 ] && ! grep -q 'temp' <<<"$RPTS" && info "tests need the preload: the CI installs it by hand; the issue says regress is not covered yet"
else info "no regression tests in its Makefile"; fi

# ------------------------------------------------------------------ 5. licence
LIC=$(jq -r '.license.spdx_id // empty' <<<"$REPO_JSON")
if [ -z "$LIC" ] || [ "$LIC" = NOASSERTION ]; then
  LF=$(ls "$S"/LICEN[CS]E* "$S"/COPYING* 2>/dev/null | head -1)
  LT=$([ -n "$LF" ] && tr -s "\n\t " "   " < "$LF")
  if grep -qi 'Permission to use, copy, modify, and distribute this software and its documentation for any purpose, without fee' <<<"$LT"; then LIC=PostgreSQL
  elif grep -qi 'GNU GENERAL PUBLIC' <<<"$LT"; then LIC=GPL
  elif grep -qi 'Permission is hereby granted, free of charge' <<<"$LT"; then LIC=MIT
  else LIC=$(jq -r '.license // empty' "$S/META.json" 2>/dev/null); fi
  UPLIC=NOASSERTION
else UPLIC=$LIC; fi
case $LIC in
  "") warn "licence not found: check the repository";;
  GPL*|AGPL*) warn "licence $LIC: copyleft, ask the team whether it can ship in the images";;
  *) ok "licence $LIC";;
esac

# ------------------------------------------------------------------ 6. write the drafts
say "5. writing drafts"
DESC=$(jq -r '.abstract // empty' "$S/META.json" 2>/dev/null); LONG=$(jq -r '.description // empty' "$S/META.json" 2>/dev/null)
GHDESC=$(jq -r '.description // empty' <<<"$REPO_JSON")
CC=$(grep -hsE '^\s*comment' $CTRL 2>/dev/null | head -1 | sed -E "s/^[^=]*=\s*//; s/^'//; s/'\s*$//")
DESC=${DESC:-${GHDESC:-$CC}}; LONG=${LONG:-${GHDESC:-$DESC}}
README=$(cd "$S" && ls README.md README README.rst README.markdown 2>/dev/null | head -1)
TOPICS=$(jq -c '.topics // []' <<<"$REPO_JSON")
KEYS=$( (jq -r '.tags[]? // empty' "$S/META.json" 2>/dev/null; jq -r '.topics[]? // empty' <<<"$REPO_JSON") | sort -u | jq -R . | jq -sc .)
MAINT=$(jq -c '(.maintainer // []) | if type == "string" then [.] else . end' "$S/META.json" 2>/dev/null || echo '[]')
# control.json: every control file, key = value parsed
CONTROL='{}'
for c in $CTRL; do
  cname=$(basename "$c" .control)
  obj=$(sed -E 's/#.*$//' "$c" | awk -F= 'NF >= 2 { k=$1; sub(/^[ \t]+|[ \t]+$/, "", k); v=substr($0, index($0, "=")+1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v); gsub(/^'\''|'\''$/, "", v); print k "\t" v }' \
    | jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {(.[0]): .[1]}) | add // {}
        | with_entries(if .key == "requires" then .value |= (split(",") | map(gsub("^ +| +$"; ""))) elif (.value == "true" or .value == "false") then .value |= (. == "true") else . end)
        | ({superuser: true, trusted: false} + .) as $o
        | ({default_version: $o.default_version, comment: $o.comment, module_pathname: $o.module_pathname, superuser: $o.superuser,
            trusted: $o.trusted, relocatable: $o.relocatable, schema: $o.schema, requires: $o.requires} | with_entries(select(.value != null)))
          + ($o | with_entries(select(.key | IN("default_version","comment","module_pathname","superuser","trusted","relocatable","schema","requires") | not)))')
  CONTROL=$(jq --arg n "$cname" --argjson o "$obj" '. + {($n): $o}' <<<"$CONTROL")
done
CTRL_ABOUT=$(jq 'map_values(del(.comment))' <<<"$CONTROL")
META_TEST='{}'
[ $PRELOAD = 1 ] && META_TEST=$(jq -n --arg e "$EXT" '{smoke: {extensions: [$e], preload: [$e]}}')
DEPS='null'
if [ ${#DEPS_BT[@]} -gt 0 ]; then
  DEPS=$(jq -n --argjson b "$(printf '%s\n' "${DEPS_BT[@]}" | jq -R . | jq -s .)" --argjson r "$(printf '%s\n' "${DEPS_RT[@]}" | grep . | jq -R . | jq -s .)" \
    '{buildtime: {debian: {"12": {"*": $b}, "13": {"*": $b}}}, runtime: {debian: {"12": {"*": $r}, "13": {"*": $r}}}}')
fi
METADATA=$(jq -n --arg v "$VER" --argjson t "$META_TEST" --argjson d "$DEPS" \
  '{compatible_with: {postgres: {($v): ">=16"}}} + (if $d != null then {deps: $d} else {} end) + (if $t != {} then {test_ext: $t} else {} end)')
mkdir -p "$OUT/metadata/$VER"
jq -n --argjson s "$SOURCES" --arg v "$VER" --arg sha "$SHA" --argjson m "$METADATA" \
  '{version: 1, sources: $s, versions: {($v): {sha256: $sha}}, metadata: $m}' > "$OUT/repo.json"
jq -n --arg e "$EXT" --arg u "$URL" --argjson s "$SOURCES" --arg v "$VER" --arg l "$LIC" --argjson m "$METADATA" \
  '{version: 1, name: $e, url: $u, sources: $s, versions: {pin: [$v]}} + (if $l != "" then {about: {latest: {license: $l}}} else {} end) + {metadata: $m}' > "$OUT/monobot.json"
jq --arg s "$SOURCES" '.' <<<"$CONTROL" > "$OUT/metadata/$VER/control.json"
[ -f "$S/META.json" ] && cp "$S/META.json" "$OUT/metadata/$VER/META.json"
jq -n --arg v "$VER" --arg u "$URL" --arg d "$GHDESC" --arg l "$UPLIC" --argjson t "$TOPICS" --arg r "${README:-README.md}" \
  '{latest: {version: $v, forge: {kind: "github", url: $u, description: $d, license: $l, topics: $t, readme: $r}}}' > "$OUT/metadata/upstream.json"
REF=$([ $KIND = gh ] && echo "$TAG" || echo "$VER")
jq -n --arg v "$VER" --arg d "$DESC" --arg ld "$LONG" --arg h "$URL" --arg l "$LIC" --argjson mt "$MAINT" --argjson k "$KEYS" \
  --arg ref "$REF" --arg rd "https://raw.githubusercontent.com/$ORG/$NAME/$REF/${README:-README.md}" --argjson c "$CTRL_ABOUT" \
  '{latest: ({version: $v, description: $d, long_description: $ld, homepage: $h, license: $l}
     + (if ($mt | length) > 0 then {maintainers: $mt} else {} end)
     + {keywords: $k, repository: {url: $h}, ref: $ref, readme: $rd, control: $c})}' > "$OUT/about.json"
# catalog style: arrays of plain values on one line ("pin": ["1.4.7"]), like the existing entries
compact() { awk '
  function flush() { printf "%s", head; for (i = 1; i <= n; i++) printf "\n%s", raw[i]; printf "\n"; on = 0 }
  on && /^[ \t]*\],?[ \t]*$/ { t = $0; sub(/^[ \t]*/, "", t); print head items t; on = 0; next }
  on && /^[ \t]*("([^"\\]|\\.)*"|-?[0-9.]+|true|false|null),?[ \t]*$/ { raw[++n] = $0; v = $0; sub(/^[ \t]*/, "", v); sub(/,?[ \t]*$/, "", v)
        items = items (n > 1 ? ", " : "") v; next }
  on { flush() }
  /\[[ \t]*$/ { head = $0; items = ""; n = 0; on = 1; next }
  { print }
  END { if (on) flush() }' "$1" > "$1.tmp" && mv "$1.tmp" "$1"; }
for f in $(find "$OUT" -name '*.json' ! -name META.json); do compact "$f"; done
for f in $(find "$OUT" -name '*.json'); do jq empty "$f" || die "generated invalid JSON: $f"; done
ok "catalog drafts in $OUT ($(find "$OUT" -type f | wc -l) files)"

NEEDS="nothing (no shared_preload_libraries)"
[ $PRELOAD = 1 ] && NEEDS="shared_preload_libraries = '$EXT'"
[ $LOGICAL = 1 ] && NEEDS="$NEEDS, wal_level = logical"
DEPTXT="none"; [ ${#DEPS_BT[@]} -gt 0 ] && DEPTXT="Debian packages ${DEPS_BT[*]} (build), ${DEPS_RT[*]:-?} (runtime)"
SMOKE="CREATE EXTENSION"; [ $PRELOAD = 1 ] && SMOKE="preload and CREATE EXTENSION"
cat > "$ROOT/ISSUE.md" <<EOF
Add $EXT to the extensions built by StackGres Containers: $DESC

Version: $VER (latest only)
PostgreSQL: 16 and later
Licence: ${LIC:-unknown}
Needs: $NEEDS
Dependencies or patches: $DEPTXT

### How
monogres: a catalog entry under build/catalog/extensions/$EXT/ and its line in index.json ($MONO_REPO \`<commit>\`, branch $BASE).
stackgres-cloud: the monogres submodule bump (\`<commit>\`, branch $BASE).

### Tested
Run \`<run id>\`: PostgreSQL 16.x, 17.x and 18.x, on amd64 and arm64. Each image built and passed its two tests (smoke: $SMOKE; shared libraries present).

Not covered yet: the extension's own regression suite, the other 16.x / 17.x / 18.x minors, Babelfish.

### Deployment
Offered in #<deploy issue> (label containers deploy).

Part of #276.
EOF
ok "issue body $ROOT/ISSUE.md"

# ------------------------------------------------------------------ verdict
{ echo -e "\n## Verdict: $DIFFICULTY\n"; } >> "$REPORT"
say "verdict for $EXT $VER: $DIFFICULTY"
if [ ${#STOPS[@]} -gt 0 ]; then
  echo "   Do NOT add it yet:"; printf '     - %s\n' "${STOPS[@]}"
  { echo "### Blocking"; printf -- '- %s\n' "${STOPS[@]}"; } >> "$REPORT"
fi
{ echo -e "\n### What you need to do"
  i=1
  for t in "${TODO[@]}"; do echo "$i. $t"; i=$((i+1)); done
  echo "$i. Review the drafts in catalog/$EXT/ (compare with a similar catalog entry) and ISSUE.md"; i=$((i+1))
  echo "$i. Dry run: ./add_extension.sh -e $EXT -n"; i=$((i+1))
  echo "$i. Run: ./add_extension.sh -e $EXT -w -W   (issue, branches, PRs, workflow on add-$EXT only, result)"
  echo -e "\nPostgreSQL $NEXT_PG is not built by the containers yet (catalog: 16, 17, 18): the extension cannot be built for $NEXT_PG until the PostgreSQL $NEXT_PG flavor is added to monogres and stackgres-cloud." ; } >> "$REPORT"
echo "   What you need to do:"
i=1; for t in "${TODO[@]}"; do echo "     $i. $t"; i=$((i+1)); done
echo "     $i. review the drafts and ISSUE.md;  then:  ./add_extension.sh -e $EXT -n   and   ./add_extension.sh -e $EXT -w -W"
echo; echo "   report: $REPORT"
[ ${#STOPS[@]} -eq 0 ]
