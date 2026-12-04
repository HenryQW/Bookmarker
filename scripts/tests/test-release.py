#!/usr/bin/env python3
import base64
import os
import plistlib
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def run(*args, cwd=None, env=None, check=True):
    return subprocess.run(args, cwd=cwd, env=env, check=check, text=True, capture_output=True)


class ReleaseTests(unittest.TestCase):
    def test_versions_use_stable_tags(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            run('git', 'init', '-q', cwd=repo)
            run('git', 'config', 'user.name', 'Fixture', cwd=repo)
            run('git', 'config', 'user.email', 'fixture@example.invalid', cwd=repo)
            run('git', 'commit', '--allow-empty', '-qm', 'first', cwd=repo)
            run('git', 'tag', '1.2.3', cwd=repo)
            run('git', 'commit', '--allow-empty', '-qm', 'second', cwd=repo)
            run('git', 'tag', 'beta', cwd=repo)
            env = dict(os.environ, GITHUB_ENV=str(repo / 'env'), GITHUB_REF_TYPE='branch')
            run('bash', str(ROOT / 'scripts/version.sh'), cwd=repo, env=env)
            self.assertIn('BUILD_VERSION=1.2.3.1\n', (repo / 'env').read_text())
            self.assertIn('MARKETING_VERSION=1.2.3.1 beta (', (repo / 'env').read_text())
            (repo / 'env').unlink()
            (repo / 'build/notes.md').write_text('preserve local notes')
            run('bash', str(ROOT / 'scripts/version.sh'), '--env-only', cwd=repo, env=env)
            self.assertIn('BUILD_VERSION=1.2.3.1\n', (repo / 'env').read_text())
            self.assertEqual((repo / 'build/notes.md').read_text(), 'preserve local notes')
            (repo / 'env').unlink()
            run('git', 'tag', '1.2.4', cwd=repo)
            env.update(GITHUB_REF_TYPE='tag', GITHUB_REF_NAME='1.2.4')
            run('bash', str(ROOT / 'scripts/version.sh'), cwd=repo, env=env)
            self.assertEqual((repo / 'env').read_text(), 'BUILD_VERSION=1.2.4\nMARKETING_VERSION=1.2.4\n')
            env['GITHUB_REF_NAME'] = '1.2.4-evil'
            self.assertNotEqual(run('bash', str(ROOT / 'scripts/version.sh'), cwd=repo, env=env, check=False).returncode, 0)

    def test_latest_uses_published_releases_not_unpublished_tags(self):
        command = ('python3', str(ROOT / 'scripts/stable-latest.py'), '1.2.4')
        result = subprocess.run(command, input='1.2.3\n', text=True, capture_output=True, check=True)
        self.assertEqual(result.stdout.strip(), 'true')
        result = subprocess.run(command, input='1.2.5\n1.2.3\n', text=True, capture_output=True, check=True)
        self.assertEqual(result.stdout.strip(), 'false')

    def test_beta_publishes_archive_before_feed_and_stops_on_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'build').mkdir()
            (root / 'build/Bookmarker-1.2.3.1.dmg').write_text('archive')
            (root / 'build/appcast.xml').write_text('feed')
            (root / 'build/notes.md').write_text('notes')
            bindir = root / 'bin'
            bindir.mkdir()
            (bindir / 'git').write_text('''#!/bin/bash
case "$1" in
  ls-remote) printf "%s\\trefs/heads/main\\n" "${MAIN_SHA:-abc}" ;;
  fetch|for-each-ref) exit 0 ;;
  *) exit 1 ;;
esac
''')
            (bindir / 'gh').write_text('''#!/bin/bash
printf "%s\\n" "$*" >> "$LOG"
if [[ $1 == release && $2 == view && ${4:-} == --json ]]; then
  if [[ ${EXISTING:-0} == 1 ]]; then echo Bookmarker-1.2.3.1.dmg; fi
elif [[ $2 == download ]]; then
  printf '%s' "${REMOTE_CONTENT:-archive}" > "$7/Bookmarker-1.2.3.1.dmg"
elif [[ $2 == upload && $3 == beta && $4 == *.dmg && ${FAIL_ARCHIVE:-0} == 1 ]]; then
  exit 1
fi
''')
            for binary in bindir.iterdir():
                binary.chmod(0o755)
            env = dict(os.environ, PATH=f'{bindir}:{os.environ["PATH"]}', LOG=str(root / 'calls'),
                       GITHUB_SHA='abc', GITHUB_REF_TYPE='branch', BUILD_VERSION='1.2.3.1', MARKETING_VERSION='1.2.3.1 beta')
            command = ('bash', str(ROOT / 'scripts/publish-beta.sh'))
            run(*command, cwd=root, env=env)
            calls = (root / 'calls').read_text()
            self.assertLess(calls.index('upload beta build/Bookmarker-1.2.3.1.dmg'), calls.index('sha=abc --field force=false'))
            self.assertLess(calls.index('sha=abc --field force=false'), calls.index('upload beta build/appcast.xml'))
            (root / 'calls').unlink()
            self.assertNotEqual(run(*command, cwd=root, env=dict(env, FAIL_ARCHIVE='1'), check=False).returncode, 0)
            self.assertNotIn('appcast.xml', (root / 'calls').read_text())
            (root / 'calls').unlink()
            run(*command, cwd=root, env=dict(env, EXISTING='1'))
            self.assertIn('upload beta build/appcast.xml', (root / 'calls').read_text())
            (root / 'calls').unlink()
            self.assertNotEqual(run(*command, cwd=root, env=dict(env, EXISTING='1', REMOTE_CONTENT='different'), check=False).returncode, 0)
            self.assertNotIn('appcast.xml', (root / 'calls').read_text())
            (root / 'calls').unlink()
            run(*command, cwd=root, env=dict(env, MAIN_SHA='newer'))
            self.assertFalse((root / 'calls').exists())

    def test_signed_appcast_rejects_tampering(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / 'Bookmarker-1.2.3.dmg'
            archive.write_bytes(b'fixture archive')
            keygen = root / 'keygen.swift'
            keygen.write_text('''import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
print(key.publicKey.rawRepresentation.base64EncodedString())
print(try key.signature(for: data).base64EncodedString())
print(key.rawRepresentation.base64EncodedString())
''')
            key, signature, private_key = run('swift', str(keygen), str(archive)).stdout.splitlines()
            info = root / 'Bookmarker.app/Contents/Info.plist'
            info.parent.mkdir(parents=True)
            info.write_bytes(plistlib.dumps({'SUPublicEDKey': key, 'CFBundleVersion': '1.2.3', 'CFBundleShortVersionString': '1.2.3'}))
            notes = root / 'notes.md'
            notes.write_text('Fix <tag> & ]]> safely')
            appcast = root / 'appcast.xml'
            keyfile = root / 'fixture-key'
            keyfile.write_text(private_key)
            signer = str(ROOT / '.build/artifacts/sparkle/Sparkle/bin/sign_update')
            signed = run(signer, '--ed-key-file', str(keyfile), str(archive)).stdout.strip()
            result = run('python3', str(ROOT / 'scripts/appcast.py'), '1.2.3', '1.2.3', 'https://example.invalid/Bookmarker-1.2.3.dmg', signed, str(notes))
            appcast.write_text(result.stdout)
            self.assertEqual(ET.parse(appcast).findtext('./channel/item/description'), notes.read_text())
            url = 'https://example.invalid/Bookmarker-1.2.3.dmg'
            command = ('swift', str(ROOT / 'scripts/verify-update.swift'), str(info.parents[1]), str(archive), str(appcast), key, url)
            run(*command)
            archive.write_bytes(b'tampered archive')
            self.assertNotEqual(run(*command, check=False).returncode, 0)
            archive.write_bytes(b'fixture archive')
            appcast.write_text(result.stdout.replace('length="15"', 'length="14"'))
            self.assertNotEqual(run(*command, check=False).returncode, 0)
            appcast.write_text(result.stdout)
            wrong_key = base64.b64encode(bytes(32)).decode()
            self.assertNotEqual(run(*command[:-2], wrong_key, url, check=False).returncode, 0)
            self.assertNotEqual(run(*command[:-1], 'https://other.invalid/Bookmarker-1.2.3.dmg', check=False).returncode, 0)
            run(signer, '--ed-key-file', str(keyfile), str(appcast))
            run(signer, '--verify', '--ed-key-file', str(keyfile), str(appcast))
            run(*command)
            appcast.write_text(appcast.read_text().replace('Fix &lt;tag&gt;', 'Changed &lt;tag&gt;'))
            self.assertNotEqual(run(signer, '--verify', '--ed-key-file', str(keyfile), str(appcast), check=False).returncode, 0)


if __name__ == '__main__':
    unittest.main()
