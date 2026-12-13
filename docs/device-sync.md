# Device sync (contributors)

How the iPhone app syncs sessions between a person's own devices (PLAN.md §7, #336). The
formats are in [formats.md](formats.md): "Sync envelope v1", "Session records" and
"CloudKit layout". This page covers how the code fits together and how to test it.

Today: **sessions over iCloud** (recordings, trims, details, deletions). Voyages and legs
sync later (PLAN.md Phase 5), settings and nearby devices in later parts of #336. The
watch never syncs: it hands sessions to the phone, and only the iPhone app links
`packages/SyncKit`.

## What goes where

| Piece | Where | Does |
|---|---|---|
| SyncKit | `packages/SyncKit` | Record IDs, stamps, the ledger and merge, the envelope, opaque names, the key check. Pure Swift, tested on Linux. The only code that seals or opens a record. |
| `SessionSync` | `App/Sources/Sync/SessionSync.swift` | The coordinator (an actor): resolves the key against the zone's key check, seals records when the transport asks, and opens, merges and applies what it fetches. |
| `SyncTransport` | `App/Sources/Sync/SyncTransport.swift` | The protocol between the coordinator and storage, shaped like CKSyncEngine: queue names, seal on send, deliver fetched records. |
| `CloudKitTransport` | `App/Sources/Sync/CloudKitTransport.swift` | CKSyncEngine on the private database, one zone; the key check read and created directly; `CloudKitRecordMapping` turns sealed records into CKRecords. |
| `SessionSyncStorage` | `App/Sources/Sync/SessionSyncStorage.swift` | Reads a record's body from the app's stores and writes incoming ones through them (History, Recently Deleted, trims, details), under `RecordingTransfer.storageLock`. |
| `RecordingContainer` | `App/Sources/Sync/RecordingContainer.swift` | Packs a recording folder into one deterministic body. |
| `SyncStateStore` | `App/Sources/Sync/SyncStateStore.swift` | The ledger, pinned key ID, pending records, last sync and problem, in `Application Support/Sync/state.json`; CKSyncEngine's state in `engine-state.json`; change tags in `cloudkit-records.plist`. All written atomically and excluded from backups. |
| `KeychainSyncKeyStore` | `App/Sources/Sync/SyncKeyStore.swift` | The key in the iCloud Keychain: synchronizable generic passwords, after first unlock, service `app.madegood.sync-key`, account = key ID hex. |
| `SyncModel`, `SyncSettingsSection` | `App/Sources/Sync/` | What Settings → Sync shows and does. |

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
  the watch or a finished phone session are found by a scan after each library reload. A
  recording in History whose ledger entry is a tombstone can only be the watch sending it
  again (it missed the acknowledgment): the scan puts it back in Recently Deleted, deleted
  when it was deleted elsewhere.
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
  written on the next pass; Settings counts it as still syncing. Recordings in a batch
  apply before trims and details.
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

## Testing

No iCloud account is needed for the automated tests:

- `Tests/iOS/DeviceSyncTests.swift` runs two or three simulated iPhones, each with its
  own library folders, ledger and lock, against `FakeCloud` (`Tests/iOS/FakeSyncTransport.swift`),
  an in-memory zone that behaves like CloudKit where sync depends on it: change tags and
  conflicts, conditional creation of the key check, and zone deletion seen by every device.
  Add a scenario there for any change to merge, apply or key handling.
- `Tests/iOS/SyncFormatTests.swift` checks the CloudKit record mapping (only the opaque
  name and one envelope field), the container and body formats, the demo flag and the
  Keychain store.
- `UITests/iOS/PhoneSyncSettingsUITests.swift` drives Settings → Sync with `-demoSync
  <state>` (Debug only; `off`, `settingUp`, `upToDate`, `syncing`, `waitingForKey`,
  `keyChanged`, `quotaExceeded`, `noAccount`, `removed`). Demo and test launches never
  start real sync.

Run them as AGENTS.md describes (`-only-testing:MadeGoodTests` and
`-only-testing:MadeGoodUITests/PhoneSyncSettingsUITests`).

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
