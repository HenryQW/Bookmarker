#!/bin/bash
set -euo pipefail

# Resolve one exact certificate, even when the keychain lists it twice.
identity=$(security find-identity -p codesigning | awk -F'"' '$2 == "Bookmarker Self-Signed" {split($1, fields, " "); print fields[2]}' | sort -u)
if ! [[ $identity =~ ^[[:xdigit:]]{40}$ ]]; then
    echo 'Bookmarker needs one Bookmarker Self-Signed identity. Restore it from backup or run make cert for first-time setup.' >&2
    exit 1
fi
[[ $1 != --check ]] || exit 0

app=$1
codesign --force --deep --sign "$identity" "$app/Contents/Frameworks/Sparkle.framework"
sign_executable() {
    local path=$1 identifier=$2
    local requirement="identifier \"$identifier\" and certificate leaf = H\"$identity\""
    codesign --force --sign "$identity" --identifier "$identifier" -r="designated => $requirement" "$path"
    codesign --verify --strict -R="$requirement" "$path"
}
sign_executable "$app/Contents/MacOS/BookmarkerWriter" wang.henry.ChromeToSafariWriter
sign_executable "$app" wang.henry.ChromeToSafari
codesign --verify --deep --strict "$app"
