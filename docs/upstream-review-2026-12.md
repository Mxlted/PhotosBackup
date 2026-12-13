# Photos Backup comparison, December 13, 2026

The comparison covers [this fork at a62312a](https://github.com/Mxlted/PhotosBackup/tree/a62312af4240a5b1688b500153b56ba5cd16b244)
and [g8row at a1bce2a](https://github.com/g8row/PhotosBackup/tree/a1bce2ad079e377482ea11a3abf3462991b9ed37).
Since their shared commit `3c88269`, this fork had 28 commits of its own
and upstream had 39, including merges and release metadata.

## Changes adapted here

| Area | What changed and why |
| --- | --- |
| [Burst coverage](https://github.com/g8row/PhotosBackup/commit/d45387153589bba73e5a2acd90b7313c8a76acf5) | Upstream includes every frame. This fork offers a preview and an opt-in switch. Older bursts can add many photos. [PhotoKit exposes the choice](https://developer.apple.com/documentation/photos/phfetchoptions/includeallburstassets). [Ente](https://github.com/ente/ente/blob/main/docs/docs/photos/faq/backup-and-sync.md) illustrates the storage tradeoff by backing up a primary image by default. |
| [Folder import](https://github.com/g8row/PhotosBackup/commit/d184432853efea09e47bc5a0f61a026183c6c6fe) | Use the [system directory picker](https://developer.apple.com/documentation/uikit/providing-access-to-directories), preview subfolders and copy confirmed files into the existing queue. This uses local space, but a retry can succeed after the provider goes offline. No folder bookmark survives the import. |
| [Transfer recovery](https://github.com/g8row/PhotosBackup/commit/dc12a519ffc3a437d1998fb14de1aa7339449a07) | Inspect [bytes sent by iOS](https://developer.apple.com/documentation/foundation/urlsessiontask/countofbytessent) and saved responses after a period of silence. Recheck the attempt before cancelling it. A delivery wake can finish a received upload without the local body, and cannot start another transfer from a prepared URL alone. |

## Where the fork already covers the need

- The existing rule preview, date range, screenshot filters, original and motion
  tracking, and power, thermal and storage controls cover much of
  [the upstream filters](https://github.com/g8row/PhotosBackup/pull/48) and
  [power controls](https://github.com/g8row/PhotosBackup/pull/47).
  Keeping the existing model preserves saved selections and separately tracks
  each required component of an edited Live Photo.
- **Check backed-up photos** verifies content against Google. Keeping that
  check avoids sending identical bytes just to rebuild local history.
  [Upstream's forced upload](https://github.com/g8row/PhotosBackup/commit/c32550148fa07799aee7e827c60b7b94a1065310)
  would increase bandwidth for that use case.

## Changes left out

- [History import](https://github.com/g8row/PhotosBackup/blob/a1bce2ad079e377482ea11a3abf3462991b9ed37/App/Sources/BackupHistoryTransfer.swift)
  stores completion keys without an account binding. Trusting those keys
  under a different Google account could silently skip files.
- [Album matching](https://github.com/g8row/PhotosBackup/commit/31990716b774499360b26e8d1d019f602aeb61e2)
  writes to the remote library. It needs a clear choice for smart albums,
  duplicate album names and partial failures before enabling it.
- [Daily upload limits](https://github.com/g8row/PhotosBackup/commit/28b191303bc69455c84d2102fcd84d49c7a3cd58)
  count completed uploads. Retries and concurrent transfers can exceed the
  selected amount. This fork keeps its existing network policy.
- [Additional background mechanisms](https://github.com/g8row/PhotosBackup/commit/fb23e26b26a4ebcd68855d748fdbc642283328aa)
  include location wakes and extra scheduling. Silent audio and location
  tracking would change power or permission expectations. The benefit of a
  separate short refresh window still needs measurements on a physical iPhone.

## Additional fixes

[Immich's iOS sync code](https://github.com/immich-app/immich/blob/4ffb74c5d41d7fa1929941229b255db7dee31960/mobile/ios/Runner/Sync/MessagesImpl.swift#L76-L92)
checks full authorization before relying on change history. This fork now
rescans the accessible selection under Limited Access and retries missing
metadata. With full access and an unchanged token it skips the album walk.
Foreground discovery hands the selection to the queue once. Album progress
can finish a recount even while uploads keep completing. Storage cleanup
protects exports before their first queue checkpoint.

See [backup semantics](backup-semantics.md) for recovery rules and the
distinction between local progress and Google confirmation.

## Verification

The offline suite grew from 363 to 382 passing iOS tests. The 8 Swift
package tests and 12 script tests also passed. An unsigned arm64 Release
build retained the previous IPA's bundle identifier, deployment target
and background identifiers.

On a disposable iOS 27.2 simulator, the album count, preview and first scan
agreed on seven sample assets. Adding one image while the test app was closed
produced one new candidate after relaunch. The next launch found zero.
The eight exports survived a cleanup with no saved checkpoints. Discarding
them removed all eight staging directories.

Device checks still needed include real bursts, changing the Limited Access
selection, importing an offline iCloud Drive folder, and receiving a completed
Google upload after iOS suspends the app. The transfer tests use simulated
responses. No Google account or personal library was used.
