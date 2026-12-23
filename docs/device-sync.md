# Device sync (contributors)

How the iPhone app syncs sessions between a person's own devices (PLAN.md §7, #336). The
formats are in [formats.md](formats.md): "Sync envelope v1", "Session records", "Route and
waypoint records", "Voyage records" and "CloudKit layout". This page covers how the code fits together and how to test it.

Today: **sessions** (recordings, trims, details, deletions), **routes and waypoints**,
and, in builds with Voyages, **voyages, finished legs and log entries** (#123), **over
iCloud and directly with nearby iPhones** on the same network.
The watch never syncs over the network: it hands sessions to the phone, and only the
iPhone app links `packages/SyncKit`.

## What goes where

| Piece | Where | Does |
|---|---|---|
| SyncKit | `packages/SyncKit` | Record IDs, stamps, the ledger and merge, the envelope, opaque names, the key check. Pure Swift, tested on Linux. The only code that seals or opens a record. |
| `SessionSync` | `App/Sources/Sync/SessionSync.swift` | The coordinator (an actor): resolves the key against the zone's key check, seals records when the transport asks, and opens, merges and applies what it fetches. |
| `SyncTransport` | `App/Sources/Sync/SyncTransport.swift` | The protocol between the coordinator and storage, shaped like CKSyncEngine: queue names, seal on send, deliver fetched records. |
| `CloudKitTransport` | `App/Sources/Sync/CloudKitTransport.swift` | CKSyncEngine on the private database, one zone; the key check read and created directly; `CloudKitRecordMapping` turns sealed records into CKRecords. |
| `SessionSyncStorage` | `App/Sources/Sync/SessionSyncStorage.swift` | Reads a record's body from the app's stores and writes incoming ones through them (History, Recently Deleted, trims, details), under `RecordingTransfer.storageLock`. |
| `RouteRepository` | `App/Sources/Sync/RouteRepository.swift` | The route library as the planner and sync share it, under its own lock: records each local edit with one stamp, gives route and waypoint bodies, and applies incoming ones by the merge rules in formats.md. |
| `VoyageRepository` | `App/Sources/Sync/VoyageRepository.swift` | The voyage library as the recorder and sync share it, under its own lock: records each edit that syncs with one stamp, gives voyage, leg and log entry bodies, and applies incoming ones by the merge rules in formats.md. |
| `RecordingContainer` | `App/Sources/Sync/RecordingContainer.swift` | Packs a recording folder into one deterministic body. |
| `SyncStateStore` | `App/Sources/Sync/SyncStateStore.swift` | The ledger, pinned key ID, pending records, last sync and problem, in `Application Support/Sync/state.json`; received versions being written here, still sealed, in `received/` (#397); CKSyncEngine's state in `engine-state.json`; change tags in `cloudkit-records.plist`. All written atomically and excluded from backups. |
| `KeychainSyncKeyStore` | `App/Sources/Sync/SyncKeyStore.swift` | The key in the iCloud Keychain: synchronizable generic passwords, after first unlock, service `app.madegood.sync-key`, account = key ID hex. |
| `NearbyService` | `App/Sources/Sync/NearbyService.swift` | Nearby: Bonjour advertising and browsing, connections, rotation of the advertised name, status for Settings. |
| `NearbyConnection` | `App/Sources/Sync/NearbyConnection.swift` | `NearbyTLS` (the TLS-PSK parameters and the post-handshake check), `NWFrameChannel` (frames over one `NWConnection`), `NearbyListener`. |
| `NearbyExchange`, `NearbyProtocol` | `App/Sources/Sync/` | The nearby protocol over one connection: inventories, requests, records; the frame codec and its limits. |
| `PairingInviter`, `PairingJoiner` | `App/Sources/Sync/NearbyPairing.swift` | QR pairing: one connection, the key sent once, sealed. |
| `SyncModel`, `SyncSettingsSection`, `NearbyPairingViews` | `App/Sources/Sync/` | What Settings → Sync shows and does, and the two pairing screens. |

### The flow

- **Local change.** `SessionLibrary` writes through its stores under the storage lock and,
  in the same critical section, calls `recordSyncChange`, which stamps the record in the
  ledger (only once sync was set up on the device) and marks it pending. Deleting stamps a
  tombstone at the deletion time; recovering stamps a newer data version of the recording
  only, and marks the session to pull (below); deleting for good (or the 30-day purge)
  keeps the tombstone. A device that drops a session's trim and details (it deletes the
  session for good, or sees it deleted while it has it in neither History nor Recently
  Deleted) removes each file and forgets that record's version in the ledger
  (`SyncLedger.forget`) right after its own removal succeeds, so the ledger never claims
  content that is gone, and a failed removal leaves that file and its version together
  (an incoming deletion is then tried again). Forgetting a record also drops anything
  kept for it: its pending mark, a received version still waiting to be written (sealed,
  it would keep the name and notes) and the session's pull. Tombstones are never
  forgotten. A trim or
  details that arrives for a session deleted here for good is neither written, kept nor
  stamped. Recordings that arrive from
  the watch or a finished phone session are found by a scan after each library reload.
  The scan stamps a recording the ledger doesn't know at the time it ended (now, if that
  is later) less `SyncClock.maximumDrift` (one day), not now: it may be one restored from
  a backup without the sync state, and a deletion of it on another device (always after it
  ended, even if the recording device's clock ran up to a day fast) must win, while a new
  recording still syncs because nothing elsewhere holds it. A
  recording in History whose ledger entry is a tombstone can only be the watch sending it
  again (it missed the acknowledgment): the scan puts it back in Recently Deleted, deleted
  when it was deleted elsewhere.
- **Routes.** `RouteLibrary` edits through `RouteRepository.edit`, which writes and stamps
  every route and waypoint the edit changed, with one stamp, under the route library's
  lock (not the storage lock, so planning never waits for a recording to seal or unpack).
  The scan stamps routes the ledger doesn't know (planned before sync was set up) with
  their waypoints. Applying a route or waypoint can record a change of this device's own
  (a waypoint a newer route still uses, kept over its deletion): it is stamped after the
  incoming version and sent, and nearby devices are told. Applying a route can also
  collect a waypoint it left unused (docs/formats.md, "Route and waypoint records"): a
  deletion at a stamp derived from the waypoint's own (`SyncStamp.collecting`), committed
  as if received and sent like this device's own.
- **Voyages (#123).** `VoyageRecorder` changes the library only through
  `VoyageRepository`, under the voyage library's lock: fixes, a leg starting or resuming
  and auto-leg state with `update` (not synced), and a voyage made, a leg ended and a log
  entry added, changed or deleted with `edit`, which compares the voyages before and after
  and stamps every record that changed with one stamp. A leg still recording is never sent.
  The recorder reads the library again when sync applies changes
  (`SyncModel.didApplyChanges`). The scan stamps what the ledger doesn't know, except a
  voyage added here for another device's leg or entry (`voyagesFromSync`). Voyage sync
  runs only in builds with Voyages, and never for a UI test's own library.
- **Edits cut short (#386).** A local edit writes its content, then records it in the
  ledger. So that a crash between the two can't leave an edit that is never sent, each edit
  first writes down in `state.json` what it is about to change, and when. For a session's
  trim, details, deletion or undo (`SessionLibrary.journalingSyncChange`) that is the
  record, with a digest of a trim's or details' body before the edit, or whether a recording
  is deleted or brought back (`intents`), and the same for a voyage edit's log entries and
  the leg it ends. For a
  route edit it is the whole library as it was (`routeEdit`). If `state.json` can't be
  saved, the edit isn't made. The update that records the change clears the note, and an
  edit that throws before writing clears it too. A note left behind is recorded before the
  next fetch or nearby exchange, and at every scan (`SessionSync.recoverInterruptedEdits`),
  and for routes and voyages also before the next edit, at the time of the edit:
  - A session record gets a new version as it is now, only if the edit happened (for a
    recording: it is where the edit was to put it): a tombstone at the deletion time for a
    recording in Recently Deleted that the ledger
    holds live, a new data version and a pull for one back in History that it holds
    deleted, or a new version of a trim or details whose body differs from the digest.
    An edit made over a received version that still waits (below) is recorded too, after that version,
    even where the ledger seems to agree with it already.
  - A route edit records what changed since the library that was written down, with one
    stamp.
  A note for an edit that never wrote changes nothing, so it can't give an old version a
  newer stamp than another device's edit. An incoming version can be cut short the same
  way ("Versions cut short", below). Applied again, a route deletion then finds
  nothing to remove and no waypoint to collect. So a version that collects waypoints
  first writes its collected deletions down (`collecting`), and the same pass commits and
  sends those whose waypoint is gone (`RouteRepository.recoverCollections`). A waypoint is
  never collected for being missing alone. Notes this version can't read are dropped,
  never the state.
- **Send.** The transport asks `sealedRecord(named:)` for each queued opaque name; the
  coordinator reads the body and the ledger's stamp together under the lock and seals
  them. A save confirms the version only if the ledger still holds that stamp. A record
  that can't be read now (including a recording whose `meta.json` can't be read) stays
  pending and is tried again with backoff; one whose newer
  version from another device isn't written here yet is never sealed.
- **Pull on restore.** When a session becomes live again on a device (an undo there, or a
  recording that revives a session whose ledger entry here is a tombstone, whether it
  arrives new, comes back from Recently Deleted, or was already written before a crash),
  the device fetches that session's trim and details records from the zone by their
  opaque names (`SyncTransport.fetchRecords(named:)`; CloudKit fetches those record IDs
  directly, and a missing one means none) and merges them like any received version.
  A pull doesn't keep the records' change tags, so a save sealed before it still
  conflicts with a newer version instead of replacing it. An answer that comes back after
  sync was turned off, removed or restarted is ignored. A
  record it dropped has no ledger entry, so the zone's version applies; one it still holds
  merges by last writer, so a newer edit elsewhere wins and its own newer, unsent version
  is sent as usual. A trim or details file here that the ledger doesn't know and the zone
  doesn't have is this device's own: it is stamped then, after what the pull brought, and
  sent. Until the pull succeeds the session stays in `toPull` in `state.json`, tried again
  with backoff, on every refresh and after a relaunch, and the library scan doesn't stamp
  its trim or details. No device has to send anything again for an undo to reach the
  others, so a lost acknowledgement or a conflict at the same version can't lose it.
- **Receive.** `Envelope.open` (anything that fails is skipped and counted, never
  applied), then `SyncLedger.decide`: `.apply` writes through the stores under the lock
  and only then `commit`s; `.keepLocal` queues this device's newer version again;
  `.refused` and `.alreadyCurrent` do nothing. A tombstone moves the session to Recently
  Deleted with the tombstone's time, so undo works for the same 30 days everywhere. A
  version whose write fails is kept, still sealed, in `state.json` (`unapplied`) and
  written on the next pass; Settings counts it as still syncing. Until then an older
  version of that record is ignored, and the library scan doesn't stamp the record.
  Recordings in a batch apply before trims and details.
- **Versions cut short (#397).** The ledger is saved once per batch, after the content of
  every version in it was written. So that a crash in between can't leave newer content
  under an older stamp (which a third version between the two would then replace), each
  version `.apply` is about to write is first written down, sealed as it came, in its own
  file, `received/<opaque name>` (`SyncStateStore.noteReceived`). Its file goes once a
  saved state says what became of it: committed, kept in `unapplied`, or skipped. At launch
  `SyncStateStore` takes a file left there over as a version whose write failed: into
  `unapplied`, with its stamp pending in the ledger. From there nothing is special. It is
  applied again on the next pass (applying a version twice changes nothing): after the
  fetch when connecting to iCloud, as a newer version there replaces it, and before the
  first exchange with a nearby device. A local edit made meanwhile orders after it and
  wins, and this device's older version isn't sent. The retry records edits cut short
  (#386) first, as they were made after it.
  - The whole version is written down, not only its stamp. A stamp alone would hold back a
    record this device doesn't have, and the only nearby device that has it may be gone.
  - If it can't be written down (storage full), it isn't applied: it is kept as after any
    failed write, in the same update of the state that notes its stamp.
  - Starting over (a changed key, a removed zone, "Remove from iCloud") drops what waits.
    A version a crash cut short (`WaitingRecord.wasCutShort`) is applied right before that,
    as its content may be on disk already; only if that write fails is it dropped. One
    whose write merely failed is dropped with its zone, as before.
  - A waiting version is opened with whichever key in the keychain it was sealed with, so
    pairing with another key loses none. With no key here that opens it, it stays, sealed,
    until its key arrives; once sync runs with another key it is dropped: the record isn't
    sent from here until it is edited or a newer version replaces it, and an older version
    from elsewhere can be taken meanwhile.
  - Nothing that waits is applied while iCloud and nearby sync are both off, also when they
    are turned off during a pass.
  - It costs one small file per applied version, not a rewrite of `state.json`. Within a
    batch the state is saved after every 8 MB written down
    (`SyncStateStore.receivedByteLimit`), so a first sync doesn't hold a second copy of
    every recording. An older build ignores the folder.
- **Keys.** `KeyCheck.resolve` with every key in the keychain (the pinned one first):
  generate → store in the keychain → publish the check with a conditional save; a lost
  race resolves again and waits for the winning key; `keyChanged` and `invalidCheck` seal
  nothing and say so in Settings; `zoneRemoved` turns iCloud sync off here. The key is
  pinned once it is in use, and after the person confirms a change.
- **Turning off.** Turning sync off or removing it from iCloud makes any key resolution
  still waiting on the network stale: it generates no key and creates no zone, key check
  or record after that. "Remove from iCloud" waits for a zone or key-check creation already
  sent to land before it deletes the zone, and nothing connects or refreshes while it runs.
- **Starting over.** A device without a pinned zone (first time on, after "Remove from
  iCloud", after the zone was removed elsewhere, after an account change) fetches the whole
  zone before it compares its library with it, so a session deleted elsewhere isn't sent
  back as new. Received versions that weren't written yet, and the stamps they were
  accepted at, are dropped with the old zone, as are sessions still to pull (the whole
  zone is fetched again).
- **Saving state.** Fields added to `state.json` after its first version decode with
  their defaults when missing, so an older state keeps its ledger. CKSyncEngine's state (its fetch cursor) is saved only after the ledger
  and state are saved. If either can't be, the old engine state stays on disk, the new
  bytes are kept and retried with backoff until they are saved, Settings shows a problem
  meanwhile, and a relaunch before then fetches the same changes again.

Nothing in this code logs keys, record IDs, opaque names or content. Keep it that way
(AGENTS.md, "Sync crypto").

## Nearby devices

Settings → Sync → **Nearby Devices** syncs directly with the person's iPhones on the same
network, with or without iCloud. The wire format is "Nearby sync v1" in
[formats.md](formats.md).

- **One merge path.** A nearby connection is not a second sync engine. `NearbyExchange`
  asks `SessionSync` (as `NearbyPeer`) for its inventory, seals with the same
  `seal(_:with:)` the iCloud transport uses, and hands every received envelope to the same
  `process` → `merge` → decide/apply/commit under the storage lock. So everything above
  holds for nearby too: `unapplied` retries, never sealing a version older than an
  accepted one that isn't written yet, the `removing` guard, file and ledger dropped
  together, tombstones kept. Envelopes travel exactly as iCloud stores them.
- **Restore pulls.** Each round asks the peer for the trim and details of every session in
  `toPull` by name (`nearbyPulls`), as `fetchRecords(named:)` does for the zone, whatever
  the peer listed: on a connection that stays open, the peer listed them once already and
  won't again. With iCloud off, a session's pull completes (`completePulls`) once the peer
  answered both names, with the record or as absent; with iCloud on, the zone still decides.
  Each pull has a generation (`pullGenerations` in `state.json`), and only an answer to a
  request made for the current one counts: an answer to a request sent before the session
  was to pull again (its record discarded because the session was purged then) doesn't.
- **Beside iCloud.** A device with both on relays: a record applied from a nearby peer
  is marked pending for iCloud (`WaitingRecord.relay` keeps that across `unapplied`
  retries), so a third iPhone with only iCloud gets it. The same version arriving the
  other way meets `alreadyCurrent` and goes no further, and a connection lists each
  (name, stamp) once, so nothing loops or doubles. The library scan that stamps new
  recordings runs after an iCloud zone fetch, or after a nearby round when iCloud is off.
- **One key.** Nearby uses the iCloud key when iCloud sync runs. Otherwise it uses its own
  pin, `nearbyKey` in `state.json` (kept apart from `pinnedKey`, which means "this zone's
  key": a pinned key with no zone reads as a removed zone). When iCloud sync begins with
  a key, nearby moves to it. Turning iCloud on publishes the nearby key if the zone is new.
  With neither a pin nor a key in the keychain and iCloud off, turning nearby on generates
  a key.
- **Finding devices.** Each device advertises `_madegood-sync._tcp` under a random name
  (`mg-` and 16 base-36 characters), new every time it starts listening and every 15
  minutes, with no TXT record, and browses for the same type. On discovery the device with
  the lower name connects; after a local change either may. A name whose handshake failed
  (another person's iPhone, most likely) is left alone for 10 minutes. At most 8
  connections. Peer-to-peer Wi-Fi and cellular are off: the same network only.
- **Connections.** TLS 1.2 with the `nearby-psk` key as the pre-shared key and
  `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` (ephemeral keys, so forward secrecy). After
  the handshake `NearbyTLS.isAcceptable` checks the negotiated version and suite and
  closes anything else. A device with another key fails the handshake and sees nothing.
  Not TLS 1.3: Network.framework fails every TLS 1.3 handshake with an external PSK
  (checked on macOS 27.2 with every TLS 1.3 suite and a PSK selection block), so TLS
  1.3 isn't possible with it today.
- **Limits.** Frame sizes and list lengths are bounded (formats.md), and so is what a
  connection remembers of the names the peer's inventories list (250,000; what this
  device serves doesn't count). A record too large for a frame (a recording's sealed size
  is known from its file sizes before anything is read) is answered as absent and left out of this device's inventories until relaunch,
  so the rest syncs and peers don't keep asking for it. A malformed,
  oversized or unexpected frame (a record nobody asked for, a second hello, another
  version) closes the connection; nothing a peer sends can crash the app. A connection
  closes after 60 s without a byte either way while no local work runs.
- **When.** Nearby runs while MadeGood is in the foreground: it starts when the app
  becomes active and stops when it goes to the background. Sessions recorded meanwhile
  sync the next time both are open.

### Pairing with a QR code

A device that has no iCloud Keychain copy of the key gets it from one that has:

1. **Pair a Nearby Device** (on a device with a key) makes a `PairingInvitation`: a
   random secret and a random service name (`pair-` and 12 characters), shown as a QR code
   for 120 s. It listens for `_madegood-pair._tcp` under that name with the pairing PSK
   derived from the secret.
2. **Join with a QR Code** (on the other device) scans it with the camera
   (`DataScannerViewController`), finds the service, completes the TLS handshake (which
   needs the secret) and asks for the key.
3. The inviter sends the sync key sealed with `PairingInvitation.seal` to the first
   connection that completes the handshake, once, then stops listening. An expired or used
   invitation can't connect.
4. Both screens show the key's fingerprint (6 groups of 4 digits). The joiner holds the
   key in memory only; it stores it in the Keychain (synchronizable) and uses it for
   nearby sync only after the person taps **They Match**. They Don't Match, Cancel, a
   failure or leaving the screen discards it. If the device uses another key with iCloud sync, the screen says
   so first, and confirming turns iCloud sync off here (its data in iCloud is sealed
   with the other key). Turning iCloud sync on again resolves the zone's key as before,
   and nearby follows it (one key at a time), so the two iPhones need the same key in
   iCloud too: in practice, the same iCloud account with iCloud Keychain.

The raw key is never shown, logged or put in the QR code.

## Testing

No iCloud account is needed for the automated tests:

- `Tests/iOS/DeviceSyncTests.swift` runs two or three simulated iPhones, each with its
  own library folders, ledger and lock, against `FakeCloud` (`Tests/iOS/FakeSyncTransport.swift`),
  an in-memory zone that behaves like CloudKit where sync depends on it: change tags and
  conflicts, conditional creation of the key check, and zone deletion seen by every device.
  Add a scenario there for any change to merge, apply or key handling.
- `Tests/iOS/SyncInterruptedMergeTests.swift` stops a simulated iPhone at each point of
  merging a received version (before and after it is written down, before and after its
  content is written, before the state is saved) and relaunches it, for every kind of
  record. Add a case there for a new kind of record.
- `Tests/iOS/SyncFormatTests.swift` checks the CloudKit record mapping (only the opaque
  name and one envelope field), the container and body formats, the demo flag and the
  Keychain store.
- `Tests/iOS/NearbySyncTests.swift` runs simulated iPhones against each other over real
  loopback connections with the real TLS-PSK parameters: convergence on create, edit,
  delete and recover; only missing records travel; a restore pull served by a peer; iCloud
  and nearby together without duplicates or loops; another key can't connect; the TLS
  version and suite; malformed, oversized and fuzzed frames; pairing once, only with the
  right secret, not after expiry.
- `UITests/iOS/PhoneSyncSettingsUITests.swift` drives Settings → Sync with `-demoSync
  <state>` (Debug only; `off`, `settingUp`, `upToDate`, `syncing`, `waitingForKey`,
  `keyChanged`, `quotaExceeded`, `noAccount`, `removed`).
  `UITests/iOS/PhoneNearbySyncUITests.swift` adds `-demoNearby <state>` (`off`,
  `looking`, `synced`, `connected`, `waitingForKey`, `localNetworkDenied`) and
  `-demoPairing <step>` (`code`, `codeSent`, `codeExpired`, `scan`, `scanMatch`,
  `scanReplaces`, `scanFailed`; a fixed demo invitation and fingerprint). Demo and test
  launches never start real sync or open the network.

Run them as AGENTS.md describes (`-only-testing:MadeGoodTests` and
`-only-testing:MadeGoodUITests/PhoneSyncSettingsUITests`,
`-only-testing:MadeGoodUITests/PhoneNearbySyncUITests`).

## Trying it with real iCloud

This needs a signed build (your team in `Local.xcconfig`), the App ID's iCloud (CloudKit)
and Push Notifications capabilities, the container `iCloud.<BUNDLE_ID_PREFIX>`
([self-hosting.md](self-hosting.md)), and two devices signed in to the same iCloud
account with iCloud Keychain on. Debug builds use the container's development
environment; TestFlight and App Store builds use production, which needs the schema
deployed there first.

To check what Apple stores, open the [CloudKit console](https://icloud.developer.apple.com/),
pick the container and environment, and query the private database's `MadeGoodSync` zone
as your test account: `SealedRecord` records should have only 64-hex-character names and an
`envelope` or `envelopeAsset` field, and the one `KeyCheck` record only `check`. Records
need a queryable `recordName` index to be listed there; add it in the development schema
if the console asks.

## Trying nearby sync on two iPhones

The simulator has no camera and one simulator can't see another's Bonjour service, so
this needs two iPhones on the same Wi-Fi with a Debug or TestFlight build:

1. On both, turn **Nearby Devices** on and allow Local Network access when asked. With
   iCloud sync off on both, each generates its own key, so they don't connect yet: the
   status stays "Looking for your devices…".
2. On one, tap **Pair a Nearby Device**; on the other, **Join with a QR Code**, allow the
   camera and scan. Check that both show the same 24 digits, then tap **They Match**.
3. Within seconds both show "Connected to 1 device". Record or import a session on one;
   it appears on the other. Edit its name, trim it, delete it, recover it, and check each
   change reaches the other side.
4. Turn Local Network access off for MadeGood in Settings → Privacy & Security on one: the
   status says so. Turn it back on.
5. Scan a code after 2 minutes, or a second time: the join fails and no key is stored.
6. With iCloud sync on one device and nearby on both, a session from the nearby-only
   device reaches iCloud (check a third device or the CloudKit console) without
   duplicates.

