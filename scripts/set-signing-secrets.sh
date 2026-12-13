#!/bin/bash
# Sets the two signing-certificate secrets from the 1Password copy of the released identity. See README "Release signing".
# --check: find the identity and the tools only; no prompt, no export, no write.
set -euo pipefail
umask 077

REPO="HenryQW/Bookmarker"
NAME="Bookmarker Self-Signed"
SHA1="8cfe48e85163990a94643e45e5a6f3bb817169a4" # certificate of the published 0.1.0 app and DMG
ITEM="Bookmarker code signing certificate"
CONFIG="$HOME/.config/app-signing.env"
OPENSSL=/usr/bin/openssl

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/export.swift" <<'SWIFT'
import CryptoKit
import Foundation
import Security

// export.swift <sha1> [out.p12]. P12_PASS comes from the environment, not argv, so ps never shows it.
func fail(_ m: String) -> Never { FileHandle.standardError.write("error: \(m)\n".data(using: .utf8)!); exit(1) }
let want = CommandLine.arguments[1]
var found: CFTypeRef?
let query: [String: Any] = [kSecClass as String: kSecClassIdentity, kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnRef as String: true]
guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let all = found as? [SecIdentity] else { fail("no identities") }
let match = all.first { id in
    var cert: SecCertificate?
    guard SecIdentityCopyCertificate(id, &cert) == errSecSuccess, let cert else { return false }
    return Insecure.SHA1.hash(data: SecCertificateCopyData(cert) as Data).map { String(format: "%02x", $0) }.joined() == want
}
guard let identity = match else { fail("no identity with certificate SHA-1 \(want)") }
guard CommandLine.arguments.count > 2 else { print("identity found"); exit(0) }
guard let pass = ProcessInfo.processInfo.environment["P12_PASS"], !pass.isEmpty else { fail("P12_PASS is empty") }
var params = SecItemImportExportKeyParameters()
params.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
params.passphrase = Unmanaged.passRetained(pass as CFString as CFTypeRef)
var data: CFData?
let status = SecItemExport(identity, .formatPKCS12, [], &params, &data)
guard status == errSecSuccess, let data else { fail("export failed (\(status))") }
try (data as Data).write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
SWIFT

# shellcheck source=/dev/null
[ -f "$CONFIG" ] && . "$CONFIG"
: "${OP_VAULT:?set OP_VAULT (and OP_ACCOUNT) in $CONFIG}"
op_args=(--vault "$OP_VAULT")
[ -n "${OP_ACCOUNT:-}" ] && op_args+=(--account "$OP_ACCOUNT")
command -v op >/dev/null && command -v gh >/dev/null || { echo "error: op and gh are required" >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "error: gh is not signed in" >&2; exit 1; }
swift "$tmp/export.swift" "$SHA1"
[ "${1:-}" = "--check" ] && { echo "check passed: nothing exported or changed"; exit 0; }

if ! op vault get "$OP_VAULT" ${OP_ACCOUNT:+--account "$OP_ACCOUNT"} >/dev/null; then
    echo "error: op cannot read the vault. Turn on 1Password > Settings > Developer > Integrate with 1Password CLI." >&2
    exit 1
fi

if op item get "$ITEM" "${op_args[@]}" >/dev/null 2>&1; then
    echo "Using '$ITEM' from 1Password."
    op read ${OP_ACCOUNT:+--account "$OP_ACCOUNT"} --out-file "$tmp/id.p12" "op://$OP_VAULT/$ITEM/p12" >/dev/null
    op read ${OP_ACCOUNT:+--account "$OP_ACCOUNT"} "op://$OP_VAULT/$ITEM/password" > "$tmp/p12pass"
    P12_PASS=$(cat "$tmp/p12pass") "$OPENSSL" pkcs12 -in "$tmp/id.p12" -nokeys -clcerts -passin env:P12_PASS \
        | "$OPENSSL" x509 -outform der | shasum -a 1 | cut -d' ' -f1 > "$tmp/sha1"
    [ "$(cat "$tmp/sha1")" = "$SHA1" ] || { echo "error: the 1Password p12 is not the identity that signed 0.1.0; nothing set" >&2; exit 1; }
else
    "$OPENSSL" rand -hex 16 | tr -d '\n' > "$tmp/p12pass"
    echo "macOS asks to export the key '$NAME': enter your login password and choose Allow."
    P12_PASS=$(cat "$tmp/p12pass") swift "$tmp/export.swift" "$SHA1" "$tmp/id.p12"
    [ -s "$tmp/id.p12" ] || { echo "error: empty export" >&2; exit 1; }
    # Saved before the secrets: CI then never holds an identity that 1Password does not.
    printf '{"title":"%s","category":"PASSWORD","fields":[{"id":"password","type":"CONCEALED","purpose":"PASSWORD","label":"p12 password","value":"%s"}]}' \
        "$ITEM" "$(cat "$tmp/p12pass")" | op item create "${op_args[@]}" - "p12[file]=$tmp/id.p12" >/dev/null
    echo "Saved '$ITEM' to 1Password."
fi

[ -s "$tmp/id.p12" ] && [ -s "$tmp/p12pass" ] || { echo "error: an empty value; nothing set" >&2; exit 1; }
base64 < "$tmp/id.p12" | tr -d '\n' | gh secret set SIGNING_CERTIFICATE_P12 -R "$REPO"
gh secret set SIGNING_CERTIFICATE_PASSWORD -R "$REPO" < "$tmp/p12pass"
echo "Set SIGNING_CERTIFICATE_P12 and SIGNING_CERTIFICATE_PASSWORD on $REPO."
