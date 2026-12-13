# Photos Backup for iOS

<p align="center">
  <img src="App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png" width="160" alt="Photos Backup app icon">
</p>

An experimental, fully on-device iPhone app for backing up selected photos,
videos, and albums to Google Photos. It is a single SwiftUI app that completes
Google account setup in an in-app web view, so everything happens on the phone
without a desktop companion or hosted service.

> [!WARNING]
> This project uses Google's private, undocumented Photos endpoints and an
> Android-style authentication flow. It is not affiliated with or endorsed by
> Google, and the integration may stop working without notice. Treat it as
> experimental software and use it at your own risk.

## What it can do

- Connect a Google account through Google's EmbeddedSetup flow, in an in-app web view.
- Capture the single-use `oauth_token` in-process from the web view's cookie store.
- Exchange the token for a Google Photos credential entirely on the device.
- Select albums from the local Photos library.
- Queue individual photos, videos, or all items in selected albums.
- Import individual photos and videos or preview a whole folder in **Activity**.
  Queued copies survive restarts and retries. The source files stay in place.
- Show hashing, duplicate-check, upload, and finalization progress per item.
- Inspect **Backup Status** from **Home → Backup details** for the selected scope,
  scan freshness, remembered completions, required components, unknown coverage, and actual Google confirmations.
- Preview and apply photo/video, burst, screenshot, screen-recording, and capture-date rules.
- Optionally retain both the current edit and the unedited original.
- Optionally gate new preparation by charging, battery, temperature, and free storage.
- Filter and search Activity, view local thumbnails, and retry selected failures.
  Large queues show current work, upcoming uploads, and recent completions;
  **Show more activity** and search expose the rest.
- Read durable, account-scoped session summaries and opt into meaningful notifications.
- Avoid re-uploading media already present in Google Photos.
- Retry transient failures, cancel work, and resume after reconnecting.
- Show why an upload failed in Google's own words, copyable from the row and
  from Diagnostics, and stop the queue when the Google account is out of space.
- Restore pending album uploads after an app restart and remember completed
  library assets per Google account.
- Show per-album backup progress, and re-upload assets edited after backup.
- Back up an edited photo as it looks on the iPhone, the file the Google Photos
  app would upload itself, so Google Photos' Free up space recognises it.
- With **Include Live Photo motion** on under **Settings → Photos & videos**,
  back up a Live Photo with its motion attached, so it plays as a Live Photo and the Google Photos app's Free up
  space offers it. Live Photos backed up as a still earlier get their motion
  queued when they are discovered within the selected albums and rules.
- Back up a photo edited in the Google Photos app so that app counts it as
  backed up. Google Photos applies its own edit on top of the camera's
  Portrait blur or crop, and only counts the photo once the account holds that
  in-between version, so it is uploaded in addition to the finished edit.
- Upload in original quality or request Google's Storage Saver processing.
- Choose how many uploads run at once, from 1 to 10.
- Keep the app awake with **Dark screen** under **Home → Long backups** or in
  Activity: a black background, dim gray backup counts and status that move between screen regions,
  or an entirely blank screen. Tap anywhere for details and controls.
- Enforce Wi-Fi-only or Wi-Fi-and-cellular policy at queue and request level,
  cancelling in-flight background transfers when the allowed transport is lost.
- Keep backing up after you leave the app, on iOS 26 and later. While the app
  is open with work queued, it asks iOS to continue that work in the
  background; iOS shows the progress in a Live Activity, where it can be
  cancelled. In the background at most 2 uploads run at once.
- Request recurring iOS background-processing windows for selected-album backup.
- Expose a **Back Up Photos** Shortcuts action on iOS 16+ for charger,
  time-of-day, Wi-Fi, and other personal automations. It runs even with
  Automatic Backup off, so a schedule of your choosing can replace it.
- Keep file PUTs running in an iOS-owned background `URLSession`, then commit
  completed receipts when iOS relaunches the app.
- Track PhotoKit persistent changes on iOS 16+ so backdated imports are found.
- Keep going when one item keeps closing the app: an item the app stopped on
  twice while preparing it is skipped, and can be retried, instead of stopping
  every relaunch.
- Create a privacy-safe diagnostic report with a plain-language summary, the
  recent runs and the conditions iOS ran them under, crash and termination data
  from iOS, and a timeline of what the app decided and why.
- Store usable long-lived credentials in the iOS Keychain when signing permits.

## Current status

The complete authentication path has been proven on an iOS 17 device and
simulator: the in-app web view receives the `oauth_token`, the app reads it from
the web view's own cookie store, exchanges it for an unbound master token and
Photos credential, and an authenticated `photosdata-pa` request succeeds.

The Xcode project, app target, and scheme are named `PhotosBackup`; the
user-facing app is named **Photos Backup**.

The latest release is [**0.6.0**](https://github.com/Mxlted/PhotosBackup/releases/tag/0.6.0).
Every push to `main` and pull request runs protocol tests on macOS and the
offline suite on an iPhone simulator. CI explicitly excludes the 2 live tests.

Release `.ipa` files are normally built by GitHub Actions from the tagged
commit and attached with their SHA-256 checksum. If a release is packaged
locally, its release notes identify the source commit and toolchain used.

### App identity (since 0.0.2)

| Piece | Value |
| --- | --- |
| App bundle ID | `com.g8row.photosbackup` |
| Background task | `com.g8row.photosbackup.background-backup` |
| Continued backup (iOS 26+) | `<bundle ID>.continued-backup.<UUID>`, permitted by `<bundle ID>.continued-backup.*` |
| Background upload session | `com.g8row.photosbackup.background-upload` |

> [!IMPORTANT]
> The bundle ID and Keychain service changed in 0.0.2. After updating from an
> older build, reconnect the Google account once, then force-quit and reopen
> to confirm it stays connected.

## Long, unattended backups

Start **Back Up Now** or queue photos, then tap **Dark screen** in Activity or
under **Home → Long backups**. The app prevents auto-lock while this mode is
visible and the app is active. Only compact statistics appear, jumping between six screen regions once
a minute without animation (or staying centered with Reduce Motion enabled).
Tap anywhere to see full status, pause reasons, and controls. **Dark Screen**
restores the minimal view. Turn off **Show progress on screen**
for a completely blank resting screen, then tap anywhere to show details again.
This preference is saved for future sessions. It stays black even after the
queue finishes or pauses. **Allow Auto-Lock when finished**
under **Settings → Screen behavior** is off by default;
when enabled it restores normal auto-lock after the session's discovery and required
components settle, including a finish with failures. A standalone picker batch
covers those selections; it does not establish coverage of selected albums.
Pauses and incomplete scans do not trigger it, and newly arriving work reacquires
the override. A compact session summary appears
when you reveal the details. **Return to App** restores normal auto-lock
without stopping uploads; leaving the app also releases the override. The phone
is still on and unlocked. OLED displays
benefit from the black background; LCD displays still use a backlight. Screen
brightness is not changed, so you can lower it yourself in Control Center.

The details view shows the account's remembered backed-up total, unfinished queue
count, failures, queue progress, and pause reasons. A clear queue does not mean
unselected or unscanned albums are backed up. System overlays are hidden on
iOS 16+; iOS 15 may still show its home indicator.

**Tips for longer backups**, below the mode button, covers these preparations:

- Plug in, use reliable Wi-Fi, and keep the phone cool and uncovered. Heat can
  reduce performance ([Apple's temperature guidance](https://support.apple.com/en-us/118431)).
- For backup throughput, leave [Low Power Mode](https://support.apple.com/en-us/101604)
  and [Low Data Mode](https://support.apple.com/en-gb/102433) off. They restrict
  background activity and can pause iCloud Photos updates.
- Use a [Focus](https://support.apple.com/en-ie/105112) to reduce notification
  interruptions. Pause competing downloads, streaming, and other photo backups;
  optionally disable Background App Refresh for unrelated apps. Focus does not
  reserve CPU or bandwidth, and Photos Backup cannot suspend other apps.
- Optional: [Guided Access](https://support.apple.com/en-ie/111795) keeps the
  phone in one app. Set its Display Auto-Lock to Never and learn the exit steps
  first. Apple says emergency calls and Crash Detection are unavailable during
  Guided Access.
- If the phone warms up or uploads hit rate limits, reduce **Uploads at once**
  under **Settings → Upload preferences**. More parallel uploads are not always faster.

## Backup health and unattended settings

Open **Home → Backup details** to see **Backup Status** for the active account,
selected albums, rules, accessible Photos items, and enabled media components. Limited access stays
visible. A clear queue is not proof of library coverage; local remembered completions
are distinct from dated Google confirmation. Coverage requires a matching scan after
selection/library changes or relaunch.

Use **Albums → What to back up** to preview inclusion/exclusion before saving
preferences. Both media types are included by default. Date boundaries include both chosen days in the
saved timezone. A date rule excludes items with no capture date. Explicit picker
selections bypass rules; already queued work is kept. A picker batch joining an
unfinished album session does not replace the outstanding scope scan: use **Back
Up Now** to complete it. Rules never delete media or successful history.

**Include every burst frame** is off by default. Turn it on to include all
accessible frames from bursts in the selected albums, including older bursts.
Check the preview before saving, since this can add many photos. The option
leaves Hidden album access unchanged. Picking an individual frame by hand
queues just that frame.

**Settings → Battery & device care** provides optional charging, battery, thermal and
free-storage admission controls, all initially off. They resume eligible work when
conditions recover without overriding your Pause or Stop. Storage protection reserves
2 GiB for each unknown-size item plus 1 GiB headroom; unusually large media can exceed
that estimate. Existing background-transfer copies remain protected.

**Turn on backup updates** requests permission only when tapped. Notices cover
settled sessions, unresolved failures, and problems needing user action; no per-photo
alerts are sent. **Backup history** distinguishes uploaded assets, duplicates,
components, failures, deferred items, and measured bytes. Active and waiting durations
are unavailable rather than inferred from suspended time.

See [backup semantics and limitations](docs/backup-semantics.md) and the
[media-component model](docs/media-component-model.md) for migration, completion,
original/edit, rule, notification, and platform details.

## Uploading from Files

Use **Activity → Add from Files** for individual photos and videos. For a
one-time import, use **Activity → Add a folder**. Review the number of files
and their total size when available, then choose **Import** or **Cancel**.
The folder scan includes subfolders and skips hidden entries, packages, and
symbolic links. The app does not keep access to the folder or watch for changes.
To include files added later, pick the folder again.

Keep the app open while it copies your selection. Files may download items
from iCloud Drive or another provider using the provider's network settings.
Photos Backup's upload connection preference still controls sending them to Google.
Photos library permission is not needed for these files.

Each selected file is uploaded as provided, with its filename and embedded metadata
preserved. Album rules and Photos-specific originals/motion options do not apply;
separate image and video files are not automatically paired into Live Photos.
Google's duplicate check and the selected upload quality still apply. Files uploads
do not establish backup coverage for the Photos library.

The app keeps a local copy while an item is queued or needs a retry. A successful
backup, stopping its pending upload with **Stop Backup**, or clearing its finished
Activity row removes that copy. **Cancel** beside the import progress stops adding
files while leaving already queued uploads in place.
Your source files remain untouched. A file that fails to open is skipped.
If the device runs out of space or the queue cannot be saved, the import
stops. Earlier saved copies stay in Activity.

## Reporting a problem

Open **Settings → Help & troubleshooting → Create a support report**, tap **Generate
Report**, then **Share or Save Report**. Attach the text file to a
[GitHub issue](https://github.com/Mxlted/PhotosBackup/issues). The report
opens with a short **What stands out** list that often explains the problem on
its own. It leaves out credentials, account addresses, photo identifiers,
filenames, media, and request URLs.

**Settings → Help & troubleshooting → Technical details → Event Timeline**
shows the same timeline inside the app. Crash
details from iOS are included only when Share With App Developers is on
(Settings → Privacy & Security → Analytics & Improvements); they arrive a day
or so after the crash.

## Requirements

- macOS with Xcode 26 or newer and an installed iOS Simulator runtime
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.40 or newer
- iOS 15.0 or newer
- A Google account for the live connection flow
- For a physical device: an Apple signing identity, or a sideloading tool such
  as SideStore or AltStore

Install XcodeGen with Homebrew if needed:

```sh
brew install xcodegen
```

## Build and run

Generate the Xcode project:

```sh
xcodegen generate
open PhotosBackup.xcodeproj
```

Select the `PhotosBackup` scheme and an iPhone simulator in Xcode, then run the
app. A command-line simulator build also works:

```sh
xcodebuild \
  -project PhotosBackup.xcodeproj \
  -scheme PhotosBackup \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

For a signed device build, set `DEVELOPMENT_TEAM` in `project.yml`, regenerate
the project, and let Xcode manage signing.

### Test background execution

Debug builds expose **Settings → Help & troubleshooting → Technical details →
Simulate Background Run**. This
runs the same scan/enqueue/wait path immediately and is the fastest normal test
loop.

To exercise the actual `BGProcessingTask` launch handler on a connected device,
run the app from Xcode, background it, pause the debugger, and enter this in the
LLDB console:

```text
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"com.g8row.photosbackup.background-backup"]
```

The Diagnostics screen also has a button that copies this command.

### Build an unsigned IPA

The repository includes a packaging script for SideStore/AltStore-style
sideloading:

```sh
./Scripts/make-ipa.sh
```

The script uses the Xcode selected by `xcode-select` and requires Xcode 26 or
newer so continued background backup is included. CI pins Xcode 26.3 for both
tests and releases. Override the local selection when needed:

```sh
DEVELOPER_DIR=/path/to/Xcode.app/Contents/Developer ./Scripts/make-ipa.sh
```

The unsigned package is written to `build/PhotosBackup.ipa`. The sideloading
tool re-signs it with the Apple ID configured on the device.

## Install via SideStore

Prebuilt unsigned IPAs are attached to each
[GitHub release](https://github.com/Mxlted/PhotosBackup/releases).

To get new versions automatically, add this source in SideStore, AltStore, or
Feather. It tracks this fork and is regenerated after the release IPA has
finished uploading:

```text
https://raw.githubusercontent.com/Mxlted/PhotosBackup/main/docs/apps.json
```

The [latest unsigned IPA](https://github.com/Mxlted/PhotosBackup/releases/latest/download/PhotosBackup.ipa)
can also be installed manually. `docs/install.html` contains one-tap SideStore
and AltStore buttons targeting this fork for deployments with GitHub Pages enabled.

- AirDrop `PhotosBackup.ipa` to the iPhone and save it in Files.
- Turn on LocalDevVPN.
- In SideStore, tap +, choose `PhotosBackup.ipa`, and install it.
- After updating across the 0.0.2 bundle-ID change, reconnect the Google
  account once.

## Connect a Google account

1. Install and launch Photos Backup.
2. In onboarding (or **Settings → Connect account**), tap **Connect Google account**.
3. Sign in and accept Google's consent prompt in the in-app window. The page may
   remain on a spinner afterward; that is expected — the app captures the token
   and closes the window on its own.
4. Grant the desired Photos access and select albums.

The captured `oauth_token` is single-use and is read once from the web view's
cookie store, then the web session is discarded.

## Authentication and credential handling

The normal flow is:

```text
In-app EmbeddedSetup web view
        │  oauth_token (read from WKHTTPCookieStore)
        ▼
Android master token → Photos access token → private Photos API
```

- The exchange runs locally; there is no companion backend.
- Credentials are stored as a single Keychain item using
  `AfterFirstUnlockThisDeviceOnly` when Keychain access is available.
- Exported Photos-library items are staged in protected Application Support,
  retained while a background transfer owns them, and removed afterward.
- The `oauth_token` is read in-process from the app's own non-persistent web
  view cookie store; it never leaves the app via an extension, App Group, or
  custom URL scheme.
- Bound/encrypted Google tokens are rejected because token binding is not
  implemented.

## Known limitations

- Google can change or disable the private authentication and Photos endpoints.
- The Google Photos app's Free up space skips edited photos (including Live
  Photos the camera saves with an adjustment, such as Portrait) when a
  Google-side setting is on for the account, even when Google's own backup
  uploaded them. Photos Backup backs them up in full, but cannot make Google
  offer them for removal. The Google Photos app's multi-select Delete from
  device does remove them, since it only needs the photo to be backed up.
- A photo or video saved to the iPhone from Google Photos (a file with a name
  like `AIXW8346.JPG`) never counts as backed up in the Google Photos app, even
  though the library already holds it: an upload of the same bytes merges into
  that existing item. Any edit in Apple Photos makes a new file, which then
  counts once backed up.
- By default an edited photo or video is backed up as it looks on the iPhone;
  its original is retained remotely only if uploaded earlier. The opt-in **Include
  unedited originals** setting under **Settings → Photos & videos** also uploads
  the original, including for previously completed assets within the selected albums and rules. This can add
  files and consume more storage.
  Google may show versions separately, without reversible editing history.
  Identical Live Photo motion already attached to a different still is an explicit
  unsupported pairing and remains incomplete, rather than being reported backed up.
- Background album backup is opportunistic: iOS decides when each processing
  request runs and may delay it based on usage, battery, and system policy.
- Continuing after you leave the app needs iOS 26, and iOS accepts the request
  only while the app is open. iOS can still end it early to reclaim resources,
  and ends it when the app is swiped away in the app switcher; unfinished work
  waits for the next time the app runs.
- Shortcuts can create extra backup opportunities on iOS 16+, but iOS gives
  each run about 30 seconds. The action queues durable work and gives prepared
  file transfers to the background URL session; it is not a periodic guarantee.
- Background scans enqueue bounded batches of 250 components (an asset can require
  several components). The limit bounds queue admission, not how much a window
  uploads: the queue is durable, so whatever a window cannot
  finish waits for the next one. Foreground scans and the manual **Back Up Now** and
  **Check backed-up photos** buttons queue the whole matching selection and its required
  components at once, so the count they report is the full run and the queue's
  concurrency setting decides how much of it moves at a time.
  iOS 16+ background scans with full access use a persistent PhotoKit change
  token. Limited access, missing metadata, an expired token, and iOS 15
  require a fresh scan of the accessible selection. The token
  advances once a scan's sources have all been handed to the queue, so a
  saturated queue stops re-enumerating the library on every window.
  Foreground and fallback scans compare saved asset revisions so edits are
  detected even without change history. A detected edit invalidates the current
  appearance, its motion, and its edit-base records, while retaining immutable
  original records. **Settings → Help & troubleshooting → Check backed-up photos**
  also rechecks original and original-motion components when required by the enabled settings. The first
  scan after upgrading from a version without revision tracking rechecks the
  selection against Google; existing matching bytes are not uploaded again.
- Export, hashing, duplicate lookup, and upload initialization still need an
  execution window. Once initialized, the file PUT continues under iOS even if
  the processing window expires; the app persists the receipt before commit.
- Cloud-only PhotoKit resources are deferred during short background processing
  windows and resume with network access when the app is foregrounded.
- Unsigned simulator builds cannot persist the credential in the Keychain.
  Free personal-team builds normally expire after seven days and must be
  refreshed.
- Google accounts that receive a bound/encrypted master token are unsupported.
- This is not an App Store-ready release.

## Tests

For a fast protocol check on macOS without launching a simulator:

```sh
swift test
```

This builds `GPMC/Core` and runs the wire-format and error-classification tests
in `Tests/GPMCCoreTests`. The same tests also run in the iOS suite. Run the full
simulator suite for app changes; the package does not cover PhotoKit, Keychain,
the upload queue, or background execution.

Run the full offline suite using the same command as CI:

```sh
./Scripts/test.sh
```

The script checks Xcode, chooses an available iPhone runtime matching the
selected SDK's major version, waits for it to finish booting, and regenerates
the project. Build and test execution run as separate phases with progress
messages and deadlines (3 minutes to boot, 10 to build, and 5 to test). Tests
run on the selected simulator without parallel clones and explicitly exclude
live Google tests. Simulator signing stays enabled for Keychain coverage; do
not pass `CODE_SIGNING_ALLOWED=NO` to test runs. No paid signing identity is
needed for local simulator signing.

Phase logs and Xcode result bundles are saved in a new
`build/test-results/run.*` directory on every run, with simulator diagnostics
on failure. CI uploads these artifacts for seven days, including on failure.
Simulator selection and timeout regression tests can also run without Xcode:

```sh
python3 -B -m unittest discover -s Tests/ScriptTests -v
```

To choose a simulator explicitly:

```sh
xcrun simctl list devices available
./Scripts/test.sh <simulator-uuid>
```

For a focused test while iterating, use Xcode's test navigator or:

```sh
xcodegen generate
xcodebuild test \
  -project PhotosBackup.xcodeproj \
  -scheme PhotosBackup \
  -destination 'platform=iOS Simulator,id=<simulator-uuid>' \
  -only-testing:PhotosBackupTests/UploadQueueTests
```

The shared script always runs the complete offline suite.

Live tests are opt-in because they contact Google. The full exchange test also
requires a fresh, single-use `oauth_token`:

```sh
TEST_RUNNER_GPMC_LIVE=1 \
xcodebuild ... test \
  -only-testing:PhotosBackupTests/LiveExchangeTests/testInvalidTokenIsRejectedByGoogleNotByUs

TEST_RUNNER_GPMC_LIVE=1 \
TEST_RUNNER_GPMC_OAUTH_TOKEN=oauth_XXXX \
xcodebuild ... test \
  -only-testing:PhotosBackupTests/LiveExchangeTests/testFullExchangeWithRealToken
```

Never commit tokens or captured account credentials.

## Repository layout

```text
App/Sources/                  SwiftUI app, onboarding, account, and upload queue
App/Sources/AutomaticBackupCoordinator.swift  BGProcessingTask scheduling
App/Sources/ContinuedBackup.swift             iOS 26 continued backup after leaving the app
App/Sources/BackgroundUploadTransport.swift   Relaunch-safe file PUT transport
App/Sources/PhotoLibraryChangeTracker.swift   Persistent PhotoKit scan token
App/Sources/NetworkPolicy.swift               Wi-Fi-only / cellular enforcement
App/Sources/UploadQueuePersistence.swift      Durable account-scoped queue
App/Resources/                Info.plist and app icon assets
App/Sources/AccountConnectWebView.swift       In-app EmbeddedSetup web view
GPMC/Core/                    Photos protocol client and protobuf helpers
Tests/PhotosBackupTests/      Offline unit tests and gated live tests
Tests/GPMCCoreTests/          Protocol fixtures shared by SwiftPM and iOS tests
Scripts/test.sh               Offline simulator gate used locally and in CI
Scripts/make-ipa.sh           Unsigned IPA packaging
docs/                         Feasibility log and authentication ADR
project.yml                   XcodeGen project definition
```

For implementation history and protocol details, see:

- [`docs/ADR-001-auth-route.md`](docs/ADR-001-auth-route.md)
- [`docs/feasibility-probe.md`](docs/feasibility-probe.md)

## Acknowledgements

The protocol work is based on [GPMC by xob0t](https://github.com/xob0t/gpmc),
and the browser authentication route is based on gotohp. The pinned upstream
revisions and design rationale are recorded in the authentication ADR.

## License

This project is available under the [MIT License](LICENSE).
