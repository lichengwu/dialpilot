# Changelog

All notable changes to DialPilot are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions use
[Semantic Versioning](https://semver.org/).

中文版：[CHANGELOG.zh.md](CHANGELOG.zh.md)
## [1.2.0] — 2026-12-05
Upgrading from 1.1.5 or later keeps all permissions (same signing
certificate). From the old ad-hoc releases (≤1.1.4) one final off-then-on
of both permission switches is still required.
### Added
- **Auto power-off setting.** The device card gains an "Auto power-off"
  dropdown (30 min / 1 h / 2 h / 3 h / 4 h): how long the AU05 stays idle
  before it powers itself off. The value is written to the device and read
  back to verify; the device flash stays the single source of truth (no
  config persistence). Disabled while the device is absent or asleep.
  SET protocol live-verified: `01 01 42 04 <u32le seconds>`, ack status
  `0x14` + echo. A confirmed setting is also persisted to the config file
  and re-applied on the next launch/connect when the device value drifted
  (config wins over changes made in Ulanzi Studio).
### Fixed
- **Studio handover deadlock.** With a device backup pending
  (`needsHardwareSync`), quitting Ulanzi Studio could leave the dial
  "not connected" forever: the listener resume, the automatic backup
  write and connection recovery each waited on another's precondition.
  Studio exit now routes a pending backup straight to the write path,
  which opens its own HID session and reconnects on success.
- **Crash on connect with a pending backup (SIGSEGV).** When the dial
  attached while a backup was pending, the attach-failure handler tore
  down the HID manager inline — inside IOKit's own device enumeration —
  and the next matched interface called a NULL callback. Attach-failure
  delivery is now always deferred until enumeration finishes.
### Changed
- **"Voice input (hold to talk, WeChat IME)" is now a plain "Fn (hold)"
  preset.** WeChat IME supports global voice input, so the input-source
  switch (and its 150 ms settle delay) is gone: the button simply holds
  FN down and releases it on key-up. Existing `voiceInput` bindings
  migrate to `fnKey` automatically.

## [1.1.6] — 2026-11-23

Documentation-only: the signing-key backup guidance now matches the setup
that actually shipped — encrypted `.p12` in iCloud Drive, password + base64
copy in a Keychain Access item — and states plainly that GitHub secrets are
write-only, so the key cannot be recovered from GitHub. No app changes;
upgrading from 1.1.5 keeps all permissions (same certificate).

## [1.1.5] — 2026-11-23

The last re-grant. Releases are now signed with a **fixed self-signed project
certificate** instead of ad-hoc, so the TCC requirement is
`identifier + certificate leaf` — stable across versions. **Upgrading from
≤1.1.4 needs one final off-then-on of both permission switches; every update
after this keeps the grants.**

### Added

- **CI releases (mode 2)**: `.github/workflows/release.yml` — pushing a `v*`
  tag imports the signing certificate from repo secrets, runs the tests,
  builds the DMG, verifies its designated requirement against the committed
  public certificate (`certs/dialpilot-release.crt`), publishes the release
  and updates the Homebrew tap. Contributors never hold the private key.
  `.github/workflows/ci.yml` runs the test suite on every push/PR.
- `scripts/create-signing-cert.sh`: one-time maintainer setup — 20-year
  code-signing certificate in a dedicated keychain, public half committed,
  encrypted `.p12` backup for the password manager / CI secret.
- `certs/dialpilot-release.crt`: the public certificate, so anyone can verify
  a download's `certificate leaf` anchor matches the project key.

### Changed

- `make-dmg.sh` signs with the "DialPilot Release" identity and **refuses to
  package a cdhash-anchored build** (ad-hoc fallback is local-testing only).
- `release.sh` defaults to the CI path (bump → commit → tag → push → watch);
  `--local` keeps the legacy all-on-this-machine flow.
- README ×2, user guide ×2, cask caveats: "re-grant every update" becomes
  "one last re-grant when crossing 1.1.4 → 1.1.5".

## [1.1.4] — 2026-11-23

The "plugged in but not connected" release. While Ulanzi Studio runs it owns
the dial and DialPilot stands down — that part is by design; what was broken
is that DialPilot did not always take the device back when Studio exited, and
the panel gave you no way to act on it.

### Fixed

- **Automatic reconnect after Ulanzi Studio exits.** Recovery relied solely on
  `NSWorkspace.didTerminateApplicationNotification`, which macOS can fail to
  deliver (reproduced 2026-11-23: Studio terminated, no callback, listener
  stayed down until an app restart). Handover is now driven by a presence
  diff (`DialVendorPresence`) on every UI refresh plus a 30 s maintenance
  poll; the workspace notifications remain as a fast path only.

### Added

- **"Quit Ulanzi Studio" banner button.** While Studio runs, the panel shows
  an orange banner of the same severity as the permission banner, with a
  one-click quit (graceful first, force after 4 s — same policy as the
  write-to-device path). DialPilot reconnects automatically afterwards.
- `DialVendorPresence` (Core, 5 tests) and a bilingual banner layout/overflow
  regression test (App, 1 test). Suite is now 277 (Core 252 + App 25).

### Changed

- README ×2 and user guide ×2 spell out the three blockers (permissions ×2,
  Studio) and recommend removing Ulanzi Studio from Login Items — the most
  common cause of "not connected" right after boot.

## [1.1.3] — 2026-11-22

Documentation and release-tooling release; no behavioural change in the app. It
does ship a **new ad-hoc signing identity**, so upgrading drops the Input
Monitoring and Accessibility grants once — this is the release that explains
why, and the fix is to turn both switches off and back on, then relaunch.

### Added

- **`scripts/release.sh`**: one command per release — preconditions (clean
  tree, `main`, unused tag, changelog section present, `gh` authenticated),
  version bump, tests, DMG, commit/tag/push, GitHub release whose notes are
  lifted from the changelog section, then the cask update. `--dry-run` prints
  the plan without touching anything.

### Changed

- **Permission docs explain what actually happens on upgrade.** A TCC entry is
  a bundle ID *plus* a code signing requirement; an ad-hoc requirement is just
  `cdhash H"…"`, so every release is a new identity. Settings still lists the
  app by bundle ID and shows the switch as on — which is why "the switch is on
  but there is no permission" is one symptom, not two. The fix (turn the switch
  off and back on, then relaunch) and a `sqlite3` + `csreq` recipe to inspect
  what macOS has on file are now in the user guide, README and the cask's
  caveats.
- **The user guide explains that `brew upgrade` is a reinstall** (Homebrew
  uninstalls the old artifacts, then installs the new ones), so upgrades always
  land on a new cdhash.

## [1.1.2] — 2026-11-22

Install-channel release: two ways to install without ever meeting Gatekeeper,
release images that cannot expire, and corrected instructions for the path that
still shows the dialog.

### Added

- **Homebrew cask** (`lichengwu/homebrew-tap` — see README): pins the image's
  SHA-256 and clears the quarantine flag after installing, so
  `brew install --cask lichengwu/tap/dialpilot` opens on first double-click.
- **`scripts/install.sh`**: resolves the latest release, verifies it against the
  published checksum, installs to `/Applications`, clears quarantine. For people
  who do not use Homebrew.
- **`.sha256` asset** published alongside every DMG; both install channels and
  the cask verify against it.
- **`scripts/update-cask.sh`**: writes the new version and checksum into the tap
  after a release, refusing to edit if the cask drifted.

### Fixed

- **The Gatekeeper instructions were wrong for macOS 15+.** 1.1.1 told people to
  Control-click → Open; Apple removed that bypass in Sequoia (macOS 26 behaves
  the same). The documented path is now: trigger the blocked launch, then
  System Settings → Privacy & Security → *Open Anyway*, within the ~1-hour
  window that button stays visible.

### Changed

- **Release images are signed ad-hoc** instead of with an Apple Development
  certificate. Neither passes Gatekeeper for a browser download, but an Apple
  Development signature without a timestamp stops verifying when the
  certificate expires — which would turn every old release into "app is
  damaged". Ad-hoc has no certificate chain, so it never expires.
  `build-app.sh` still uses Apple Development for your local copy, where a
  stable signature keeps the permission grants alive.

## [1.1.1] — 2026-11-22

Distribution release: DialPilot now ships as a downloadable disk image, so
using it no longer requires a toolchain.

### Added

- **DMG installer** (`scripts/make-dmg.sh`) — builds `DialPilot.app` and packs
  it with an `/Applications` shortcut into a signed, zlib-compressed image at
  `dist/DialPilot-<version>.dmg`. Every release attaches this file.

### Changed

- Install docs now lead with the download path; building from source is the
  fallback for people who want to read or patch the code.
- The notes explain the one Gatekeeper step: the app is signed with an Apple
  Development certificate and is **not notarized**, so the first launch needs
  right-click → Open (or System Settings → Privacy & Security → Open Anyway).

### Removed

- Share-kit drafts (`docs/share.md`, `docs/share.zh.md`) — release notes live
  here and on the GitHub Releases page instead.

## [1.1.0] — 2026-11-21

The "make it disappear into the menu bar" release: the panel owns its own
window, the device state stops lying, and the whole UI is bilingual.

### Added

- **Menu-bar status badge** with a fixed priority: device absent/powered off →
  permission missing → low battery → charging → normal. Healthy setups show
  no badge at all (`DialStatusBar`).
- **Battery ring gauge** and an iStat-style usage card: today / lifetime
  counts, most-used control, 7-day bar chart with per-bar values and a hover
  detail row (`PanelGauges`).
- **Local usage statistics** (`usage.json`, 90-day retention, lifetime
  totals, no network or identifiers).
- **Full-screen light guide** (Raycast-style): one card per agent state,
  ←/→ or horizontal swipe to page, click or Esc to close.
- **Device liveness detection**: a powered-off AU05 stays on USB and ACKs
  heartbeats; two unanswered power queries now surface as
  *Connected · not responding* with the stale battery cleared
  (`DialDeviceLiveness`).
- **Permission banner** with one-click jumps to the exact System Settings
  panes.
- **Bilingual UI** (English / 简体中文) through a typed key table, following
  the system language.
- **App icon** (`AppIcon.icns`).
- 21 new tests over the previous suite; **271 total** (Core 247 + App 24),
  covering panel geometry, status badge, liveness, usage stats,
  localization, panel layout and opt-in snapshots.

### Changed

- The panel is now a borderless `NSPanel` owned by `DialPanelController`
  instead of an `NSPopover`. Window size is exactly `content + arrow`,
  computed by the pure function `DialPanelGeometry`.
- Panel width is fixed at 380pt; dynamic labels truncate instead of
  stretching the window.
- One key profile: the AI/System split and the `switchProfile` action are
  gone. Existing configs migrate on launch.
- Device backup is fully automatic (debounced write on binding changes, on
  connect, and on first launch). No write button, no confirmation.
- Power polling adapts to visibility: every 3 heartbeats while the panel is
  open, every 30 while closed (and every 8 when the device is silent).
- `build-app.sh` signs with the first available **Apple Development**
  identity so TCC grants survive rebuilds; ad-hoc is only a fallback.

### Fixed

- Panel opening as a huge blank rectangle when a menu-bar manager
  (Bartender/Ice) moved or hid the status item — the popover had been given
  an off-screen anchor.
- Permission switches that "did nothing": ad-hoc signatures changed the
  code identity on every build and silently invalidated the grants.
- Charging state not updating until the panel was clicked (the device does
  not push power events).
- Usage-chart hover reporting the last column regardless of pointer position
  (`NSTrackingArea.inVisibleRect` was overriding the per-column rect).
- Usage retention keeping months-old days for infrequent users; pruning is
  now a calendar window.
- The last two seconds of usage events being lost on quit.
- Guide window click-to-dismiss not working over the cards.
- Lights card squeezing the state chip to "Wo…" and clipping the Connect
  button at 380pt; the card now uses three rows and the chip cannot be
  compressed.
- Drawn gauges being invisible to VoiceOver.

### Removed

- Profile switching, long-press action, and the inline (collapsible) light
  guide strip.

## [1.0.0] — 2026-11-21

Initial public release: seven bindings on the Ulanzi AU05, agent status
lights with multi-session arbitration, hooks for seven agents, zero
third-party dependencies.
