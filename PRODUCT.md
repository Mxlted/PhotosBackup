# Product

<!-- impeccable:product-schema 1 -->

## Platform

ios

## Users

**Primary: sideloaders.** People who install apps with SideStore, AltStore or similar tools and want their iPhone photos and videos in Google Photos.

**Possible secondary: their family and friends.** People who may use a copy someone else installed for them. This audience is tentative; it does not outrank sideloaders when the two conflict.

The job: choose what to back up, get it into Google Photos without using up Google storage, and see whether it worked or needs attention.

## Product Purpose

Photos Backup copies selected iPhone photos, videos and albums to the user's Google Photos account. It exists so people can keep that library in Google Photos without the uploads counting against their Google storage.

Success means the selected media reaches Google Photos, uses no quota under the default settings, and the user can tell what is done, pending or failed.

## Positioning

**Backups that don't use Google storage.** With **Use Google storage quota** off, which is the default, uploads identify as an older Pixel phone and do not count against the account's storage. Original quality is also the default. This is the one core reason to choose the app over the official Google Photos app.

The benefit depends on unofficial Google behavior that Google can change. Do not present it as guaranteed or permanent.

On-device operation, detailed backup rules and careful coverage reporting are real capabilities, but they support this position rather than lead it.

## Operating Context

- **Install:** an unsigned IPA from GitHub Releases or the SideStore/AltStore source, re-signed with the user's Apple ID. Free personal-team builds normally expire after seven days and must be refreshed.
- **Setup:** Google sign-in in an in-app web view, Photos access, album selection, then connection and automatic-backup preferences.
- **First backup:** can be long. The user may leave the phone plugged in on Wi-Fi with **Dark screen** running.
- **Ongoing use:** brief checks on progress, failures and account state. New work also arrives through automatic backup, the **Back Up Photos** Shortcuts action (iOS 16+) and manual picks from Photos or Files.
- **Trouble:** users read the reason in Activity, or create a support report and attach it to a GitHub issue.

## Capabilities and Constraints

Current behavior is documented in [README.md](README.md) and [docs/backup-semantics.md](docs/backup-semantics.md).

**Capabilities**
- Back up albums, the whole library, individual items, or files and folders from Files.
- Filter by media type, bursts, screenshots, screen recordings and capture date, with a preview.
- Optionally include Live Photo motion and unedited originals.
- Limit backups by network, charging, battery, temperature and free space.
- Pause, resume, stop, retry, search activity and review past sessions.

**Technical facts at 0.6.1**
- Native SwiftUI, iOS 15.0 minimum, iPhone only, portrait only. Features that need iOS 16 or 26 are conditional.
- No backend or companion app. Credentials stay on the device; without working Keychain access they last only for the session.
- Relies on private, undocumented Google endpoints that may stop working without notice. Not affiliated with or endorsed by Google.
- iOS decides when background work runs. Prompt or continuous background backup cannot be promised.
- Engineering and security rules in [.agents/guardrails.md](.agents/guardrails.md) still apply to design work.

**Terms with distinct meanings**
- **Queue clear** means no work is waiting. It does not mean the library is backed up.
- **Remembered completion** is the app's local record. **Google confirmation** is a dated check against the account.
- **Storage Saver** controls quality. **Use Google storage quota** controls whether uploads count against storage. They are separate settings.

**Undecided**
- How far to design for family and friends.
- Whether public materials should state the storage benefit. The app explains it in setup, on Home and in Settings; the README does not currently mention it.

## Brand Commitments

None are binding. The owner has confirmed that nothing in the current design is fixed.

The current name (**Photos Backup**), app icon, Home/Albums/Activity/Settings tabs, visual style and copy voice describe the product today. They may be reconsidered when a task calls for it; this is not a request to change them.

## Evidence on Hand

- App icon: `App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png`
- Release notes and source metadata: [docs/apps.json](docs/apps.json)
- Install page: [docs/install.html](docs/install.html)
- Research on storage and Google Photos behavior: [docs/free-up-space-research.md](docs/free-up-space-research.md), [docs/google-photos-backed-up-rules.md](docs/google-photos-backed-up-rules.md)
- Open source under the MIT License, built on GPMC by xob0t and the gotohp sign-in route. This repository is a fork of [g8row/PhotosBackup](https://github.com/g8row/PhotosBackup).

The repository has no screenshots, demo video, testimonials, user counts or press. Do not invent them.

## Product Principles

1. **Lead with the storage benefit.** It is the reason to use the app. Users should be able to tell whether an upload will count against their storage.
2. **Never overstate a backup or a guarantee.** Keep queued, uploaded and confirmed states distinct, and say when a result depends on Google or iOS.
3. **Design for sideloaders first.** Technical depth is welcome where it helps. Keep everyday tasks understandable to someone who did not install the app themselves, unless that costs the primary audience.
4. **Judge the current design on merit.** Familiarity alone is not a reason to keep a screen, label or structure.

## Accessibility & Inclusion

No formal standard has been chosen. The app currently adapts parts of its layout to large Dynamic Type sizes, labels a number of controls for VoiceOver, supports Dark Mode, and respects Reduce Motion in Dark screen. Interface copy is English only.
