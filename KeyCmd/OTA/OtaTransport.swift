// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation

/// Transport abstraction for the CH9329 OTA command family.
///
/// KeyCmd for iOS is BLE-only: the production implementation is
/// `BleOtaTransport` (GATT FFF0/FFF1/FFF2, pipelined write-without-response
/// DATA stream confirmed by an INFO fence). Tests drive `OtaSession` through
/// `FakeOtaTransport`.
protocol OtaTransport: AnyObject {
    /// Reliable request/response: send one CH9329 frame, wait for its reply.
    func transact(cmd: UInt8, payload: Data, timeoutMs: Int) throws -> OtaReply

    /// True when DATA frames are sent without waiting for per-frame replies.
    var supportsUnackedData: Bool { get }

    /// Send one DATA frame without waiting for its reply. Must apply
    /// back-pressure before returning.
    func sendDataFrame(payload: Data, timeoutMs: Int) throws

    /// Called once APPLY was accepted: the device is about to reset.
    func onApplyAccepted()

    /// Whether the underlying link is currently open and ready.
    var isConnected: Bool { get }

    /// Try to (re)open the link after the device reset. Returns true when the
    /// link is ready for a transact(INFO) probe. Implementations must be cheap
    /// to call repeatedly from a polling loop.
    func reconnect(timeoutMs: Int) throws -> Bool

    /// Release all resources (idempotent).
    func close()

    /// Short human-readable description for logs / UI.
    var describe: String { get }
}

/// Global gate that pauses normal HID keyboard/mouse and BLE-Eth output while
/// a firmware update is running on the same BLE link.
///
/// Checked synchronously from every HID/BLE-Eth write entry point on
/// `BLEManager`; OTA owns the link from `BleOtaTransport.activate()` until the
/// session ends (success, failure or cancel) and calls `BleOtaTransport.close()`.
final class OtaBusy {
    static let shared = OtaBusy()

    private let lock = NSLock()
    private var active = false

    private init() {}

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    func setActive(_ value: Bool) {
        lock.lock()
        active = value
        lock.unlock()
    }
}
