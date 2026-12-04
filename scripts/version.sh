#!/bin/bash
set -euo pipefail

if [[ ${GITHUB_REF_TYPE:-} == tag ]]; then
  TAG=${GITHUB_REF_NAME:?}
  [[ $TAG =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { echo "Invalid release tag: $TAG" >&2; exit 1; }
  VERSION=$TAG
  MARKETING_VERSION=$VERSION
  PREVIOUS=$(git describe --tags --abbrev=0 --match '[0-9]*' "$TAG^" 2>/dev/null || true)
else
  TAG=$(git describe --tags --abbrev=0 --match '[0-9]*')
  [[ $TAG =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { echo "Invalid base tag: $TAG" >&2; exit 1; }
  COUNT=$(git rev-list --count "$TAG..HEAD")
  VERSION=$TAG
  if [[ $COUNT != 0 ]]; then VERSION="$VERSION.$COUNT"; fi
  MARKETING_VERSION="$VERSION beta ($(git rev-parse --short HEAD))"
  PREVIOUS=$TAG
fi
{
  printf 'BUILD_VERSION=%s\n' "$VERSION"
  printf 'MARKETING_VERSION=%s\n' "$MARKETING_VERSION"
} >> "${GITHUB_ENV:?}"
if [[ ${1:-} == --env-only ]]; then exit 0; fi
mkdir -p build
if [[ -n $PREVIOUS ]]; then
  git log --no-merges --format='- %s' "$PREVIOUS..HEAD" > build/notes.md
else
  git log --no-merges --format='- %s' > build/notes.md
fi
