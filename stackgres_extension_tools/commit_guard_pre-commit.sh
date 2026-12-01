#!/usr/bin/env bash
# Commit guard: a commit is allowed ONLY if every staged file is inside one of the allowed folders.
# Allowed folders come from:   git config hooks.allowedPaths "<path1> <path2> ..."   (paths relative to repo root)
# No allowedPaths set  -> every commit is blocked.
# Bypass once on purpose:      git commit --no-verify ...
allowed=$(git config --get hooks.allowedPaths)
if [ -z "$allowed" ]; then
  echo "COMMIT BLOCKED: no allowed folder set for this repo." >&2
  echo "  set one:  git config hooks.allowedPaths 'build/catalog/extensions/tdigest build/catalog/extensions/index.json'" >&2
  exit 1
fi
bad=
while IFS= read -r f; do
  ok=
  for p in $allowed; do
    p=${p%/}
    case "$f" in "$p"|"$p"/*) ok=1; break ;; esac
  done
  [ -n "$ok" ] || bad="$bad  $f"$'\n'
done < <(git diff --cached --name-only)
if [ -n "$bad" ]; then
  echo "COMMIT BLOCKED: these staged files are outside the allowed folder(s) [$allowed]:" >&2
  printf '%s' "$bad" >&2
  echo "  unstage them:  git restore --staged <file>" >&2
  exit 1
fi
exit 0
