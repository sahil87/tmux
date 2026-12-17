#!/usr/bin/env bash
set -euo pipefail

# scripts/promote.sh — Wait for the Release CI run for <tag> to pass,
# promote the GitHub Release off pre-release to Latest, and trigger
# sahil87/shll's pages.yml so https://shll.ai/versions.json updates immediately.
#
# Usage: promote.sh [tag] [--no-refresh]

REPO="sahil87/tmux"
SHLL_REPO="sahil87/shll"
WORKFLOW="release.yml"

usage() {
  echo "Usage: promote.sh [tag] [--no-refresh]"
  echo ""
  echo "  tag           Release tag to promote (e.g. v3.8a-hk4)."
  echo "                Defaults to the latest v*-hk* tag."
  echo "  --no-refresh  Skip dispatching sahil87/shll pages.yml after promotion."
}

tag=""
refresh_shll=1

for arg in "$@"; do
  case "$arg" in
    --no-refresh)
      refresh_shll=0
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
      if [ -n "$tag" ]; then
        echo "ERROR: Multiple tags specified: '$tag' and '$arg'." >&2
        exit 1
      fi
      tag="$arg"
      ;;
  esac
done

if ! command -v gh >/dev/null 2>&1; then
  echo "ERROR: gh CLI is required (https://cli.github.com)." >&2
  exit 1
fi

repo_root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

if [ -z "$tag" ]; then
  git -C "$repo_root" fetch origin --tags --quiet
  tag="$(git -C "$repo_root" tag -l 'v*-hk*' --sort=-v:refname | head -n 1)"
  if [ -z "$tag" ]; then
    echo "ERROR: No v*-hk* tags found; pass an explicit tag." >&2
    exit 1
  fi
fi

# Normalize bare version (3.8a-hk4 -> v3.8a-hk4)
case "$tag" in
  v*) ;;
  *) tag="v${tag}" ;;
esac

echo "Checking Release workflow for ${tag} on ${REPO}..."

run_id=""
for _ in $(seq 1 15); do
  run_id="$(gh run list --repo "$REPO" --workflow "$WORKFLOW" --limit 20 \
    --json databaseId,headBranch \
    --jq ".[] | select(.headBranch == \"${tag}\") | .databaseId" | head -n 1)"
  if [ -n "$run_id" ]; then
    break
  fi
  sleep 2
done

if [ -z "$run_id" ]; then
  echo "ERROR: Could not find a Release workflow run for tag '${tag}'." >&2
  exit 1
fi

status="$(gh run view "$run_id" --repo "$REPO" --json status,conclusion --jq '"\(.status):\(.conclusion // "")"')"
case "$status" in
  completed:success)
    echo "Release run ${run_id} already succeeded."
    ;;
  completed:*)
    echo "ERROR: Release run ${run_id} finished with '${status}'. Refusing to promote." >&2
    exit 1
    ;;
  *)
    echo "Watching Release run ${run_id}..."
    gh run watch "$run_id" --repo "$REPO" --exit-status
    ;;
esac

echo "Promoting ${tag} to Latest release on ${REPO}..."
gh release edit "$tag" --repo "$REPO" --prerelease=false --latest

if [ "$refresh_shll" -eq 1 ]; then
  echo "Refreshing https://shll.ai/versions.json via ${SHLL_REPO} pages.yml..."
  if ! gh workflow run pages.yml --repo "$SHLL_REPO" --ref main; then
    echo "WARNING: Could not trigger ${SHLL_REPO} pages.yml (non-fatal; refresh manually or wait for cron)." >&2
  fi
fi

echo "Done: ${REPO} ${tag} is now Latest."
