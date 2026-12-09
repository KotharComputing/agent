#!/usr/bin/env bash
set -euo pipefail
push="false"
latest="false"
tag=""
version="${GITHUB_SHA:0:7}"
if [ "$EVENT_NAME" = "release" ] && [ "$RELEASE_ACTION" = "published" ] && [ -n "$RELEASE_TAG_NAME" ]; then
  push="true"
  tag="$RELEASE_TAG_NAME"
  version="${tag#v}"
  if [ "$RELEASE_PRERELEASE" = "false" ]; then
    latest="true"
  fi
fi
{
  echo "push=$push"
  echo "latest=$latest"
  echo "tag=$tag"
  echo "version=$version"
} >> "$GITHUB_OUTPUT"
