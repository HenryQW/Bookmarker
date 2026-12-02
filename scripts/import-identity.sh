#!/bin/bash
# Import the distribution identity into a job-specific CI keychain.
set -euo pipefail
: "${SIGNING_CERTIFICATE_P12:?}" "${SIGNING_CERTIFICATE_PASSWORD:?}" "${RUNNER_TEMP:?}" "${GITHUB_RUN_ID:?}" "${GITHUB_RUN_ATTEMPT:?}"
PREFIX="$RUNNER_TEMP/bookmarker-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
KEYCHAIN="$PREFIX.keychain-db"
CERTIFICATE="$PREFIX.p12"
PASS=$(uuidgen)
trap 'rm -f "$CERTIFICATE"' EXIT
security list-keychains -d user | sed -E 's/^[[:space:]]*"(.*)"$/\1/' > "$PREFIX.search-list"
security create-keychain -p "$PASS" "$KEYCHAIN"
security set-keychain-settings -lut 3600 "$KEYCHAIN"
security unlock-keychain -p "$PASS" "$KEYCHAIN"
printf '%s' "$SIGNING_CERTIFICATE_P12" | base64 --decode > "$CERTIFICATE"
security import "$CERTIFICATE" -k "$KEYCHAIN" -P "$SIGNING_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASS" "$KEYCHAIN" > /dev/null
KEYCHAINS=()
while IFS= read -r keychain; do KEYCHAINS+=("$keychain"); done < "$PREFIX.search-list"
security list-keychains -d user -s "$KEYCHAIN" "${KEYCHAINS[@]}"
