#!/usr/bin/env bash
set -euo pipefail

# scripts/release.sh — Stamp the next HexoKit tmux version (e.g. 3.8a-hk3 → 3.8a-hk4)
# in configure.ac and tests/hexokit-features.sh, commit on hexokit, tag v<ver>,
# and push both branch and tag so .github/workflows/release.yml builds the
# 4-platform pre-release.
#
# Usage: release.sh [version] [--dry-run]

usage() {
  echo "Usage: release.sh [version] [--dry-run]"
  echo ""
  echo "  version    Optional explicit version (e.g. 3.8a-hk4 or 3.9-hk1)."
  echo "             Defaults to incrementing -hk<N> in configure.ac."
  echo "  --dry-run  Print the version bump and actions without modifying git."
}

explicit_ver=""
dry_run=0

for arg in "$@"; do
  case "$arg" in
    --dry-run)
      dry_run=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "ERROR: Unknown flag '$arg'." >&2
      echo "" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [ -n "$explicit_ver" ]; then
        echo "ERROR: Multiple versions specified: '$explicit_ver' and '$arg'." >&2
        exit 1
      fi
      explicit_ver="${arg#v}"
      ;;
  esac
done

repo_root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
cd "$repo_root"

# ── Pre-flight ───────────────────────────────────────────────────────

if [ "$dry_run" -eq 0 ] && [ -n "$(git status --porcelain)" ]; then
  echo "ERROR: Working tree is not clean. Commit or stash changes first." >&2
  exit 1
fi

branch="$(git branch --show-current)"
if [ "$branch" != "hexokit" ] && [ "$dry_run" -eq 0 ]; then
  echo "ERROR: Releases must be cut from branch 'hexokit' (current: '${branch:-detached}')." >&2
  exit 1
fi

git fetch origin hexokit --tags --quiet

if [ "$dry_run" -eq 0 ]; then
  behind="$(git rev-list --count HEAD..origin/hexokit)"
  if [ "$behind" -gt 0 ]; then
    echo "ERROR: Local 'hexokit' is $behind commit(s) behind origin/hexokit. Pull first." >&2
    exit 1
  fi
fi

# ── Compute current and next version ─────────────────────────────────

current_ver="$(sed -n 's/^AC_INIT(\[tmux\], \([^)]*\))/\1/p' configure.ac)"
if [ -z "$current_ver" ]; then
  echo "ERROR: Could not parse AC_INIT([tmux], <ver>) from configure.ac." >&2
  exit 1
fi

if [ -n "$explicit_ver" ]; then
  next_ver="$explicit_ver"
else
  case "$current_ver" in
    *-hk[0-9]*)
      base="${current_ver%-hk*}"
      num="${current_ver##*-hk}"
      if ! [[ "$num" =~ ^[0-9]+$ ]]; then
        echo "ERROR: Cannot auto-increment non-numeric suffix in '$current_ver'; pass an explicit version." >&2
        exit 1
      fi
      next_ver="${base}-hk$((num + 1))"
      ;;
    *)
      echo "ERROR: Current version '$current_ver' does not end in -hk<N>; pass an explicit version." >&2
      exit 1
      ;;
  esac
fi

tag="v${next_ver}"

if git rev-parse -q --verify "refs/tags/${tag}" >/dev/null; then
  echo "ERROR: Tag '${tag}' already exists." >&2
  exit 1
fi

echo "Current version: ${current_ver}"
echo "Next version:    ${next_ver} (tag: ${tag})"

if [ "$dry_run" -eq 1 ]; then
  echo ""
  echo "[dry-run] Would update configure.ac and tests/hexokit-features.sh (${current_ver} -> ${next_ver}),"
  echo "[dry-run] commit 'Stamp version ${next_ver}', tag '${tag}', and push origin hexokit + ${tag}."
  exit 0
fi

# ── Stamp version in tracked files (portable across GNU & BSD) ───────

replace_literal() {
  local file="$1" old="$2" new="$3"
  local tmp
  tmp="$(mktemp "${file}.tmp.XXXXXX")"
  OLD="$old" NEW="$new" awk '{
    old = ENVIRON["OLD"]; new = ENVIRON["NEW"];
    out = ""; s = $0;
    while ((idx = index(s, old)) > 0) {
      out = out substr(s, 1, idx - 1) new;
      s = substr(s, idx + length(old));
    }
    print out s;
  }' "$file" > "$tmp"
  if [ -x "$file" ]; then
    chmod 0755 "$tmp"
  else
    chmod 0644 "$tmp"
  fi
  mv -f "$tmp" "$file"
}

replace_literal configure.ac "AC_INIT([tmux], ${current_ver})" "AC_INIT([tmux], ${next_ver})"
if [ -f tests/hexokit-features.sh ]; then
  replace_literal tests/hexokit-features.sh "EXPECTED_VER=\"${current_ver}\"" "EXPECTED_VER=\"${next_ver}\""
fi

if ! grep -Fq "AC_INIT([tmux], ${next_ver})" configure.ac; then
  echo "ERROR: Failed to stamp ${next_ver} into configure.ac." >&2
  exit 1
fi

git add configure.ac
if [ -f tests/hexokit-features.sh ]; then
  git add tests/hexokit-features.sh
fi
git commit -m "Stamp version ${next_ver}"
git tag "${tag}"

echo "Pushing hexokit and ${tag} to origin..."
git push origin hexokit "${tag}"

echo ""
echo "Release CI triggered for ${tag} (publishes as pre-release first)."
echo "Next: just promote ${tag}"
