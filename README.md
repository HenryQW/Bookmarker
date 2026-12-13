<img src="Packaging/Bookmarker.png" width="96" height="96" alt="">

# Bookmarker

Bookmarker is a macOS bookmark manager. Its first tool reads the personal Chrome profile and mirrors its bookmark bar directly in **Safari Favorites**, preserving folder nesting and sibling order. Safari handles delivery to other devices through iCloud.

## Run

Builds sign with the `Bookmarker Self-Signed` identity in your login keychain. On another Mac, import the `p12` file of the **Bookmarker code signing certificate** item in 1Password into the login keychain, with its `p12 password`. Do not make a new identity for this app: a new certificate changes the designated requirement, so installed copies need Full Disk Access again. Run `make cert` only for a fork that has no identity yet, and approve the macOS trust prompt.

```sh
make test
make app
open .build/Bookmarker.app
```

Open the Bookmarker window to see the source, destination, sync status and review limit. Closing the window keeps monitoring active. Use the Dock or **Open Bookmarker** in the menu bar to return. Choose **Sync Now**, open **Review Changes**, inspect the changes, then confirm the counted sync action with Safari closed. If macOS denies access, enable the app in **System Settings → Privacy & Security → Full Disk Access** and reopen it. Keep the app at the same path after granting access. When switching from an ad hoc build, remove the old Full Disk Access entry and add the newly signed installed app once. Local builds and releases use the same Bookmarker certificate.

| Setting or action | Behavior |
| --- | --- |
| Source | Reads `Profile 1/AccountBookmarks` from Google Chrome. Includes the bookmark bar and nonempty Other Bookmarks and Mobile Bookmarks folders. |
| Automatic checks | After the first approved sync, checks when either bookmark file changes, when Safari quits, and when the Mac wakes or the utility starts. macOS batches file notifications. Sync pauses when the saved state is inaccessible and retries after unlock. Writes wait for Safari to quit. Unrelated pending iCloud changes can stay queued. The writer checks that Safari preserves each earlier order before saving. Changes to the same bookmark or its folder must wait for iCloud. |
| Sync Now | Checks the current bookmarks immediately. The first sync, conflicts, and changes above the threshold still require review. |
| Review Limit | Defaults to 25 changed items. Choose **Every change** to review each sync. A folder counts as one item. |
| Resolve Conflicts | Keep the edited Safari version as an independent copy and review the fresh Chrome copy. Chrome remains read-only. |
| Interrupted sync | The app records the proposed mapping before writing. Review Recovery compares the current bookmarks against that transaction before accepting a result. |

## Bookmark tools

The sidebar opens **Sync**, **Folders**, **Cleanup**, **Link Health**, **History**, and **Settings**. Open **Folders** to browse the Chrome bookmark hierarchy with approved cleanup changes. Choose List in the Folders toolbar to expand the tree. Choose Icons to browse one folder at a time. Double-click a folder in Icons to enter it and use Back to return. Switching layouts keeps the current folder and visible selection. Select bookmarks to copy their addresses with Command-C. Double-click a web bookmark to open it. The **View** menu switches pages, shows or hides the sidebar, and reloads bookmarks with Command-R. A first sync can link matching Safari items after review. Other Safari-only items stay in place relative to each other. An existing Bookmarker installation reviews the move out of its previous sync folder.

Choose **Suggestions**, **Duplicates**, or **Folder Rules** in Cleanup. You can switch tools before review. **Review Cleanup** includes selections from all three tools.

Cleanup starts with the Chrome source and includes previously approved cleanup changes. It affects the synced items in Safari Favorites. Bookmarker keeps Chrome read-only.

| Tool | How to use it |
| --- | --- |
| Tracking parameters | In Cleanup, select tracking removal to strip recognized analytics fields. The tool keeps fragments, functional fields, and links with recognized signing or authentication parameters. |
| Duplicate bookmarks | Inspect copies with identical addresses or addresses that match after tracking removal. Select the copies to keep and optionally choose their title. If the retained copies disappear or change address in Chrome, Bookmarker restores the surviving copies. |
| Titles | Select title cleanup to normalize whitespace and collapse repeated site suffixes. Expand a changed row in the review to compare both titles. |
| Folder rules | Add domain, title, address path, or regular expression rules. Click the match count to preview each bookmark’s title, address, and current folder. Choose an existing destination folder. Move a rule higher to resolve an overlap. Rules run on request. |
| Batch history and undo | Select a batch in History and choose **Details** to inspect its changes. Review Undo calculates a new change list against the current library. A dependent edit can require undoing a later batch first. |
| Link health | Search or sort the table, select links, then choose the counted check action. Checks distinguish available, redirected, restricted, broken, and temporarily unavailable addresses. Checks continue when you open another page. Choose Cancel to stop the remaining checks. |

Sync, cleanup, and undo share a searchable change sheet. The sheet groups changes by action and counts cleanup decisions separately from Safari changes. Expand a row to inspect its previous and proposed values. Searching filters the display and leaves the complete batch selected. Cancel discards the proposal. Applying a cleanup saves its changes and history together through the sync transaction. If Safari has independent changes, resolve them under Sync before starting the cleanup again.

## Software Updates

Select **Settings** below **History**, or use **Bookmarker → Settings…** (Command-comma), to select Stable or Beta, check for updates, and control automatic checks and installation on quit. Stable follows the latest release. Beta follows successful builds from `main`. Sparkle installs a newer version when one becomes available on the selected channel.

### Release signing

All builds embed the same public Ed25519 key from `Packaging/Info.plist`. Sparkle uses this key to verify both the update feed and its disk image. Stable and Beta share the key. Restore the existing key from the **Bookmarker Sparkle EdDSA key** item in 1Password when moving to another Mac or restoring the GitHub settings.

| GitHub Actions secret | Purpose |
| --- | --- |
| `SPARKLE_ED_PRIVATE_KEY` | The existing Bookmarker Sparkle private key, stored in the `private key` field in 1Password. |
| `SIGNING_CERTIFICATE_P12` | Base64-encoded archive of the existing `Bookmarker Self-Signed` macOS code-signing identity. |
| `SIGNING_CERTIFICATE_PASSWORD` | Password for that certificate archive. |

To set or reset the two certificate secrets, set `OP_VAULT` (and `OP_ACCOUNT` if you have more than one account) in the environment or in `~/.config/app-signing.env`, then run:

```sh
bash scripts/set-signing-secrets.sh --check   # finds the identity, op and gh; exports and changes nothing
bash scripts/set-signing-secrets.sh           # sets both secrets from the 1Password item
```

The script checks that the 1Password copy has certificate SHA-1 `8cfe48e85163990a94643e45e5a6f3bb817169a4`, the certificate of 0.1.0. If the item is missing, it exports that identity from the login keychain, saves it to 1Password, then sets the secrets.

Tag a release `MAJOR.MINOR.PATCH` to publish the stable disk image and update feed. After a stable tag exists, pushes to `main` publish a rolling Beta feed. Each feed points to a versioned disk image. Sparkle checks the signed feed and verifies the disk image before extraction. The release workflow checks the download address, archive signature, byte length, and bundle versions before publication. Releases use a self-signed identity. macOS can require approval when opening the first download.

## Storage and compatibility

Safari changes use its private bookmark framework, tested on macOS 27.0.1. The writer prepares the change on a copy, checks the complete result and takes Safari's bookmark lock before replacing the live file. An unsupported framework or an unexpected change stops the write. The app stores its mapping and original Safari file backups under `~/Library/Application Support/ChromeToSafari/`.

An initial test confirmed that a new bookmark reached iPhone Safari. Delivery of later renames and deletions to iPhone remains unverified.
