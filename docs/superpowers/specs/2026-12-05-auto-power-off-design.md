# Auto power-off setting (AU05 sleep time) — design & plan

**Goal:** Let the user set the AU05's idle auto-power-off delay (command `0x42`) from the
DialPilot panel device card. Device flash is the single source of truth; no config persistence.

**Architecture:** Pure protocol/preset logic in `DialPilotCore` (unit-tested); thin HID write +
ack/readback verification in `IOKitHardwareListener`; one popup row in the panel device card.

**Tech Stack:** Swift 5.9, SwiftPM, XCTest, IOKit HID, AppKit.

## Verified protocol facts (live-tested 2026-12-05, user-approved controlled test)

- GET plaintext `01 01 42 01`; response `81 01 42 11 <u32le seconds @4>`.
- **SET plaintext `01 01 42 04 <u32le seconds @4>`**, zero-padded to 64, TEA-encrypted,
  report ID `0x55` prefix (`DialPacketCodec.outputReport`). Wrote 1800 → read back 1800.
- **SET ack `81 01 42 14 <u32le echo @4>`** — status `0x14` (GET uses `0x11`; LED SET also
  uses `0x14`, consistent convention). Success = status `0x14` AND echo == written value
  AND GET readback matches.
- Power GET/SET only answered in a host-online session with the device awake. Native mode
  and standby: no answer. ⇒ UI row disabled unless connected + responsive + not power-saving.
- Device current value at test time: 10800 s (3 h). Restored and GET-verified after test.
- Not verified: persistence across unplug (flash semantics likely, `flashId` symbol); out of scope.

## UI

Device card (battery ring + status row) gains one row:

```
自动关机  [ 3 小时 ▾ ]        Auto power-off  [ 3 hours ▾ ]
```

- Presets (Core `DialSleepTimePreset`): 1800 / 3600 / 7200 / 10800 / 14400 s
  (30 分钟 / 1 小时 / 2 小时 / 3 小时 / 4 小时).
- Shows the device-read value; a non-preset value gets a temporary item (e.g. "90 分钟").
- Disabled + tooltip when device absent / unresponsive / power-saving / value unknown.
- Select → SET → ack + readback verify → snapshot updates via existing power response path;
  failure → notice, selection reverts to last known device value.

## Non-goals

Standby (`0x2C`) setting; "never off" option (firmware acceptance unknown);
unplug-persistence test (optional later).

## Addendum 2026-12-05 (owner request): persistence + startup reapply

Supersedes the "no config persistence" non-goal above for the sleep time.

- `AppConfiguration.sleepTimeSeconds: UInt32?` — saved only after a
  confirmed panel write (ack + readback). Old configs decode nil.
- On device connect, `sleepTimeReapplyPending` is set; the next sleep-time
  GET runs `DialSleepTimeReapply.decide` (pure, Core): match → no write;
  drift → re-flash the configured value (**config wins** — a value changed
  in Ulanzi Studio while DialPilot was down is overwritten on purpose);
  no GET yet → wait.
- Non-blocking by construction (lesson of the 2026-12-05 deadlock): the
  listener never gates on this; a failed write notices and retries on the
  next connect. A manual panel change supersedes a pending reapply.
- Six-key mappings already persist + re-flash via `needsHardwareSync`;
  unchanged by this addendum.

## Tasks (TDD, native execution)

### T1 — Core codec + ack parser + presets
- Create `Tests/DialPilotCoreTests/DialSleepTimeTests.swift`:
  - plaintext exact bytes `01 01 42 04` + LE(1800) + zeros, count 64; report round-trips
    through `decryptInputReport` to the plaintext.
  - `DialPowerResponseParser.parseSleepSetAck(plaintext:)` returns echo seconds for
    `81 01 42 14 08 07 00 00` → 1800; rejects status `0x11`, cmd `0x2C`, group `0x0B`, short.
  - presets: allCases seconds `[1800,3600,7200,10800,14400]`, zh/en names, `preset(matching:)`.
- Implement: `DialPacketCodec.sleepTimeSetPlaintext(seconds:)` / `sleepTimeSetReport(seconds:)`;
  `DialPowerResponseParser.parseSleepSetAck`; `DialSleepTimePreset` in `DialPower.swift`.
- Commit `feat(core): AU05 sleep-time SET codec, ack parser, presets`.

### T2 — Listener write path (thin shell, hardware-bound)
- `IOKitHardwareListener.setSleepTime(seconds:completion:)`: guards like LED write
  (connected, not parked, no op in flight); write via `HIDOutputSerialQueue`; pending ack
  state + timeout work item; on ack (`parseSleepSetAck`, echo match) send GET readback;
  power-response branch completes on `.sleepTime` match/mismatch; errors surface as notices.
- `receive()`: route sleep SET ack only while an op is in flight (lazy decrypt, LED pattern).
- Commit `feat(app): sleep-time write with ack and readback verification`.

### T3 — Panel row + wiring + L10n
- `SettingsViewController`: popup row in device card; `onSleepTimeChanged: (UInt32) -> Void`;
  update from `powerStatus.sleepTimeSeconds`; enable/disable logic; re-entrancy guard.
- `AppDelegate`: callback → `listener.setSleepTime`; failure notice; success refresh.
- L10n pairs: row title, disabled tooltip, failure notices.
- Commit `feat(app): auto power-off dropdown in device card`.

### T4 — Docs + release notes + build/install
- `docs/protocol.md`: verified SET frame/ack/status convention + host-online prerequisite.
- `docs/user-guide.md` / `.en.md`: the new row; CHANGELOG both languages (Unreleased/Added).
- Full `swift test --disable-sandbox`; `./build-app.sh` (Apple Development or Release identity
  matching installed requirement — installed is Release-cert, use `DIALPILOT_SIGNING_IDENTITY="DialPilot Release"`);
  install + live acceptance by owner.
- Commit `docs: verified sleep-time SET protocol and auto power-off setting`.