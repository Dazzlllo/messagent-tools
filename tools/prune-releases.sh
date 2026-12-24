#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Keep only the newest release matching a tag pattern. Versions sort with coreutils sort -V; prereleases and drafts
# are left alone. Used after a successful publish so the release list cannot accumulate old builds.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <tag-regex> <keep-count>" >&2
  exit 2
fi
pattern="$1"
keep="$2"
if ! [[ "$keep" =~ ^[1-9][0-9]*$ ]]; then
  echo "keep-count must be a positive integer: $keep" >&2
  exit 2
fi

repo_args=()
if [ -n "${GITHUB_REPOSITORY:-}" ]; then
  repo_args=(--repo "$GITHUB_REPOSITORY")
fi

mapfile -t tags < <(
  gh release list "${repo_args[@]}" --limit 100 --exclude-drafts --json tagName --jq '.[].tagName' \
    | grep -E -- "$pattern" \
    | sort -Vr \
    || true
)

if [ "${#tags[@]}" -eq 0 ]; then
  echo "no releases match $pattern"
  exit 0
fi

for index in "${!tags[@]}"; do
  tag="${tags[$index]}"
  if [ "$index" -lt "$keep" ]; then
    echo "keep $tag"
    continue
  fi
  if [ "${DRY_RUN:-0}" = "1" ]; then
    echo "would delete $tag"
    continue
  fi
  echo "delete $tag"
  gh release delete "$tag" "${repo_args[@]}" --yes --cleanup-tag
done
