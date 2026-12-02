#!/bin/bash
set -euo pipefail
: "${RUNNER_TEMP:?}" "${GITHUB_RUN_ID:?}" "${GITHUB_RUN_ATTEMPT:?}"
PREFIX="$RUNNER_TEMP/bookmarker-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
if [[ -f "$PREFIX.search-list" ]]; then
  KEYCHAINS=()
  while IFS= read -r keychain; do KEYCHAINS+=("$keychain"); done < "$PREFIX.search-list"
  security list-keychains -d user -s "${KEYCHAINS[@]}"
  rm -f "$PREFIX.search-list"
fi
if [[ -f "$PREFIX.keychain-db" ]]; then security delete-keychain "$PREFIX.keychain-db"; fi
rm -f "$PREFIX.p12"
