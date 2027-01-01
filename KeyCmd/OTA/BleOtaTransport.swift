// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation

/// BLE transport for the CH9329 OTA command family on KeyCmd for iOS.
///
/// Uses the existing GATT data channel owned by `BLEManager` — service FFF0,
/// write FFF2, notify FFF1 (same characteristics as HID / BLE-Eth) — so the
/// link stays on the encrypted, bonded connection the app already holds.
///
/// - INFO / START / APPLY / ABORT are written `.withResponse`; the reply is
///   awaited as the matching FFF1 notification.
/// - DATA frames are written `.withoutResponse` with CoreBluetooth flow
///   control (`canSendWriteWithoutResponse` / `peripheralIsReady`), one frame
///   per session step. Each frame carries at most 128 payload bytes plus the
///   4-byte offset and is never split.
/// - The link must be paired and encrypted (firmware pairing code 666666);
///   an unencrypted write is refused by the device and surfaced as
///   `OtaFailureReason.notEncrypted`.
///
/// All `OtaTransport` methods are synchronous and block the calling thread
/// (run `OtaSession` on a background queue). They must never be called from
/// `BLEManager`'s internal queue.
final class BleOtaTransport: OtaTransport {

    static let pairingPIN = "666666"
    static let mtuTarget = 247

    private let ble: BLEManager
    private let deviceName: String
    private var linkUp = false
    private var closed = false

    init(bleManager: BLEManager, deviceName: String) {
        self.ble = bleManager
        self.deviceName = deviceName
    }

    // MARK: - Lifecycle

    /// Open the OTA channel and pause HID / BLE-Eth writes for the duration.
    func activate() throws {
        let result: Result<Void, OtaFailure> = waitForCallback { completion in
            ble.otaBegin(completion: completion)
        }
        switch result {
        case .success:
            linkUp = true
        case .failure(let failure):
            throw failure
        }
    }

    // MARK: - OtaTransport

    func transact(cmd: UInt8, payload: Data, timeoutMs: Int) throws -> OtaReply {
        guard let frame = OtaProtocol.buildFrame(cmd: cmd, payload: payload) else {
            throw OtaFailure(
                status: OtaFailure.localTransport,
                message: "OTA request payload too long for one CH9329 frame (\(payload.count) bytes)"
            )
        }
        let result: Result<OtaReply, OtaFailure> = waitForCallback { completion in
            ble.otaTransact(
                frame: frame,
                cmd: cmd,
                timeout: TimeInterval(timeoutMs) / 1000.0,
                completion: completion
            )
        }
        switch result {
        case .success(let reply):
            return reply
        case .failure(let failure):
            throw failure
        }
    }

    var supportsUnackedData: Bool { true }

    func sendDataFrame(payload: Data, timeoutMs: Int) throws {
        guard let frame = OtaProtocol.buildFrame(cmd: OtaProtocol.cmdData, payload: payload) else {
            throw OtaFailure(
                status: OtaFailure.localTransport,
                message: "OTA DATA payload too long for one CH9329 frame (\(payload.count) bytes)"
            )
        }
        let failure: OtaFailure? = waitForCallback { completion in
            ble.otaSendData(
                frame: frame,
                timeout: TimeInterval(timeoutMs) / 1000.0,
                completion: completion
            )
        }
        if let failure {
            throw failure
        }
    }

    func onApplyAccepted() {
        linkUp = false
        ble.otaNoteApplyAccepted()
    }

    var isConnected: Bool {
        linkUp && ble.otaIsLinkReady()
    }

    func reconnect(timeoutMs: Int) throws -> Bool {
        let result: Result<Void, OtaFailure> = waitForCallback { completion in
            ble.otaReconnect(
                timeout: TimeInterval(timeoutMs) / 1000.0,
                completion: completion
            )
        }
        switch result {
        case .success:
            linkUp = true
            return true
        case .failure:
            // The device may still be rebooting; the session keeps polling
            // until its own reboot deadline expires.
            return false
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        linkUp = false
        ble.otaEnd()
    }

    var describe: String {
        "BLE \(deviceName)"
    }

    // MARK: - Blocking bridge

    /// Bridges a callback-based BLEManager call into a blocking call.
    /// BLEManager guarantees the completion fires exactly once (its own
    /// timeout work items cover lost callbacks), so this only blocks for the
    /// duration of the operation.
    private func waitForCallback<T>(_ start: (@escaping (T) -> Void) -> Void) -> T {
        let semaphore = DispatchSemaphore(value: 0)
        var result: T!
        start { value in
            result = value
            semaphore.signal()
        }
        semaphore.wait()
        return result
    }
}
