#!/bin/bash
set -euo pipefail
: "${GITHUB_SHA:?}" "${GITHUB_REF_TYPE:?}" "${BUILD_VERSION:?}" "${MARKETING_VERSION:?}"
MAIN_SHA=$(git ls-remote --exit-code origin refs/heads/main | cut -f1)
if [[ $MAIN_SHA != "$GITHUB_SHA" ]]; then
  echo 'A newer main commit exists; leave beta unchanged.'
  exit 0
fi
git fetch --no-tags origin 'refs/tags/*:refs/release-check/*'
if [[ $GITHUB_REF_TYPE != tag && -n $(git for-each-ref --points-at "$GITHUB_SHA" --format='%(refname)' 'refs/release-check/[0-9]*') ]]; then
  echo 'The tagged release publishes this version to beta.'
  exit 0
fi
# The lightweight beta tag follows successful main builds.
gh release view beta > /dev/null 2>&1 || gh release create beta --target "$GITHUB_SHA" --prerelease --latest=false --title 'Bookmarker beta' --notes 'Beta'
if [[ $GITHUB_REF_TYPE != tag ]]; then
  ARCHIVE="Bookmarker-$BUILD_VERSION.dmg"
  gh release view beta --json assets --jq '.assets[].name' > build/beta-assets.txt
  if grep -Fx "$ARCHIVE" build/beta-assets.txt > /dev/null; then
    TEMP=$(mktemp -d)
    trap 'rm -rf "$TEMP"' EXIT
    gh release download beta --pattern "$ARCHIVE" --dir "$TEMP"
    cmp -s "build/$ARCHIVE" "$TEMP/$ARCHIVE" || { echo 'Existing beta archive differs; refusing to replace it.' >&2; exit 1; }
  else
    gh release upload beta "build/$ARCHIVE"
  fi
fi
gh api --method PATCH 'repos/{owner}/{repo}/git/refs/tags/beta' --raw-field sha="$GITHUB_SHA" --field force=false --silent
# A tagged build names the already published stable archive.
gh release upload beta build/appcast.xml --clobber
gh release edit beta --prerelease --latest=false --title "Bookmarker $MARKETING_VERSION" --notes-file build/notes.md
