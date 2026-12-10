# BLE Pairing, Guest Shares, and Auto-Reconnect

- Version: 1.0
- Last updated: 2026-12-10
- Code: `KeyCmd/Managers/BLEManager.swift`
- Device-side contract: `../Openterface_KM/docs/ble-pairing-and-sharing-mechanism.md`,
  `../Openterface_KM/docs/ble-owner-authority-plan-m2-guest-isolation.md`

This document covers one question: **when the app loses a link, should it try to
get it back, and with what expectation?** The answer is entirely determined by
how that link paired, and the app cannot find that out locally — it has to infer
it from what the device does.

## 1. The contract

The device decides authority at **pairing time**, from the credential the peer
used, and it never revisits the decision:

| Credential the phone typed | Device calls the link | Bond written to flash? | Management commands |
|---|---|---|---|
| Long-term code (default `666666`) | owner | yes | allowed |
| One-time share code from `0x0A` | guest | **no** — RAM only | `0xE7` |

Two consequences the app must mirror:

1. A guest's pairing **does not survive a power cycle**. Reconnecting to it after
   the device is unplugged can only fail, and a failed reconnect leaves the user
   on a spinner instead of a pairing prompt.
2. Being a guest is a property of the **link**, not of the phone. Nothing on the
   phone can be edited to change it, and no in-app action upgrades it.

The app never gets told "you are a guest" directly. It infers it from the first
`0xE7` (CH9329) / `0xEA` (BLE-ETH) refusal on a management command, which is why
`noteGuestLink()` is called from exactly the three places that can produce one:
`finishSecurity`, `finishRename`, `finishECM`.

## 2. Three lifecycles

**Owner pairing.** `finalizeConnection` saves the device as the last-connected
target and clears any guest tombstone for it. From then on the unit is eligible
for silent reconnect through `shouldAutoConnect`. Rename reboots the device
(`Peripheral_ScheduleSystemReset(500)`), the link drops ~500 ms later, and the
app treats that as a normal reconnect, not as an error — the bond is in flash, so
there is something to come back to.

**Guest share, link up.** `noteGuestLink()` sets `isGuestAccess`, tombstones the
device and deletes the saved target. Settings screens render as read-only rather
than offering buttons that can only return `0xE7`.

**Guest share, link down.** The `guestLinkIdentifier == peripheral.identifier`
branch in the disconnect handler forgets the device completely: tombstone,
`lastConnectedUUID`, `lastConnectedName`, pairing history, and
`pairingIssue = .guestShareEnded`. Discoverability is deliberately **not**
touched — the unit still appears in the list, because the correct next step is to
pair again with the new code the owner hands out. Lending is one session, not one
device.

## 3. The tombstone

`ble_no_auto_connect_uuids` in `UserDefaults` is a set of device UUIDs the app
must not reconnect to on its own. It exists because iOS offers no way to ask
"does this peripheral still hold a bond for me?" — the only way to find out is to
try, and a doomed try is worse than no try.

- **Set** by `suppressAutoConnect(for:)` — from `noteGuestLink()` and from the
  guest disconnect branch.
- **Cleared** by `allowAutoConnect(for:)` — from `noteOwnerLink()` (a management
  command went through, so this link is the owner's) and from
  `finalizeConnection` (a link that completed with encryption is not a dead
  guest).
- **Consulted** by `shouldAutoConnect`, before the last-connected and
  known-device checks, so it wins over both.

It is **per device on purpose**. An earlier revision raised the global
`suppressAutoReconnect` flag here instead, which stopped the owner's *other*
units from reconnecting until something was tapped — a guest share on one KVM
broke auto-connect on every KVM the user owned.

Forgetting must never be permanent: a phone that is later paired with the
long-term code has a real bond, and the tombstone would otherwise exclude it
forever. That is what `finalizeConnection`'s clear is for.

## 4. Failure taxonomy

`PairingIssue` distinguishes the cases that need different UI:

| Case | Raised when | What the UI should say |
|---|---|---|
| `.staleBond` | `CBError.peerRemovedPairingInformation`, or an encryption failure right after a successful pairing attempt | "Forget this device in Bluetooth settings, then pair again" — iOS has already dropped its half, the device has not |
| `.authenticationFailed` | Wrong code | Retry, code is not consumed |
| `.guestShareEnded` | A guest link dropped | Not an error: explain that the share ended and a new code is needed |
| `.timeout` / `.connectionFailed` | Transport | Retry |

`scheduleBondResetRetry` is the one automatic recovery: when the device reports
the bond is gone mid-connection, the app clears its own records, ignores the
device once, and retries a single time (`bondResetRetryUsed`) so the user is not
asked to do by hand what the app can do itself.

## 5. Known gaps

- **`peripheral.name` is cached by iOS per UUID.** After a rename the app can
  still show the old name until the peripheral is re-discovered; do not treat the
  advertised name as proof the rename failed.
- **A guest that reconnects within the same power cycle** may be treated as the
  owner by the firmware, because peer addresses rotate and the ROM exposes no
  bond→connection mapping. The app's tombstone prevents the *app* from making
  that reconnect, but a reconnect initiated from iOS Bluetooth settings can still
  land. This is a firmware-side limit; see the device docs §5.
- **No unbond API.** `CBPeripheral` cannot delete a pairing, so every "forget"
  path here is bookkeeping in the app plus instructions for the user.
- **`0xE7` is the only guest signal.** If the firmware ever renames that status
  code, `noteGuestLink()` silently stops firing and every guest link looks like
  an owner link that is merely broken.

## 6. Where things live

| Symbol | Role |
|---|---|
| `shouldAutoConnect(to:advertisementName:)` | The gate: auto-connect on/off, tombstone, saved target |
| `finalizeConnection` | Saves the target and clears the tombstone once encryption is proven. It deliberately does *not* touch `isGuestAccess` — that flag belongs to the link, and the link that is still up has not changed its credential |
| `noteGuestLink()` / `noteOwnerLink()` | Latch and unlatch guest state for the current link |
| `suppressAutoConnect(for:)` / `allowAutoConnect(for:)` | Tombstone writes |
| `scheduleBondResetRetry` / `bondResetRetryUsed` | One-shot automatic recovery from a vanished bond |
| `PairingIssue` / `SecurityFailure` / `RenameFailure` | Maps status bytes to user-facing outcomes |
| `clearLocalPairingState()` | Wipes saved targets but keeps `knownDeviceUUIDs` so a renamed unit stays discoverable |

## 7. Platform note

The tombstone is an iOS workaround, not a design pattern. `BluetoothDevice` on
Android exposes `getBondState()` and `removeBond()`, so a client there can ask
"do I still have a bond?" before attempting a reconnect and can delete one when
it should. iOS exposes neither: `CBError.peerRemovedPairingInformation` only
arrives *after* a failed attempt, and `CBPeripheral` has no unbond call. Anything
ported back to Android should use the bond-state query rather than a UUID list.
