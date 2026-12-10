// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation

/// CH9329 BLE security commands (Openterface extension, KeyMod firmware).
/// Status: 57 AB 00 22 01 03 <sum>, reply A2 [status][count][maxBonds].
/// Set PIN: 57 AB 00 22 07 04 <6 ASCII digits> <sum>, reply A2 [status].
/// Read PIN: 57 AB 00 22 01 07 <sum>, reply A2 [status][6 ASCII digits].
/// Erase:   57 AB 00 22 01 02 <sum>, reply A2 [status], then the device reboots.
/// Success responses use cmd|0x80 (0xA2), failures cmd|0xC0 (0xE2).
/// Older firmware rejects 0x07, which means the PIN cannot be read there.
/// The firmware rejects 0x05 over BLE.
///
/// Authority model (firmware 2026-12-09 revision 4 / "M2"): a management
/// command (`0x02`, `0x04`, `0x07`, `0x0A`, `0x0B`, `0x0D`, `0x23`, `0x26`,
/// `0x31`) sent over BLE is accepted from USB and from any link that paired
/// with the long-term code. A link that paired with a one-time invite code is
/// a guest: the firmware answers `0xE7` (or `0xEA` on BLE-ETH) for every one
/// of them. There is no in-app step that earns authority back — the old
/// `0x0E` unlock is gone from both the app and the design.
enum BLESecurityCommand {
    static let cmd: UInt8 = 0x22
    static let responseCommands: Set<UInt8> = [0xA2, 0xE2]

    static let factoryPIN = "666666"
    static let pinLength = 6

    /// Status the firmware returns when the link has no management authority.
    static let statusDenied: UInt8 = 0xE7

    struct Status: Equatable {
        let bondCount: UInt8
        let maxBonds: UInt8

        /// Older firmware answers 0x03 with a fake [0, 0] payload.
        var isSupported: Bool { maxBonds > 0 }

        var isFull: Bool { bondCount >= maxBonds }
    }

    // MARK: - Frames

    static func statusFrame() -> Data {
        BLENameCommand.frame(cmd: cmd, payload: [0x03])
    }

    static func readMaxBondsFrame() -> Data {
        BLENameCommand.frame(cmd: cmd, payload: [0x06])
    }

    static func readPINFrame() -> Data {
        BLENameCommand.frame(cmd: cmd, payload: [0x07])
    }

    static func setPINFrame(_ pin: String) -> Data? {
        guard validatePIN(pin) else { return nil }
        return BLENameCommand.frame(cmd: cmd, payload: [0x04] + Array(pin.utf8))
    }

    static func eraseBondsFrame() -> Data {
        BLENameCommand.frame(cmd: cmd, payload: [0x02])
    }

    /// P1 invite code: 0x22 0x0A <ttl lo, ttl hi>. Firmware clamps to 30...600.
    static func issueInviteFrame(ttl: UInt16 = 300) -> Data {
        BLENameCommand.frame(cmd: cmd, payload: [0x0A, UInt8(ttl & 0xFF), UInt8(ttl >> 8)])
    }

    static func cancelInviteFrame() -> Data {
        BLENameCommand.frame(cmd: cmd, payload: [0x0B])
    }

    static func inviteStatusFrame() -> Data {
        BLENameCommand.frame(cmd: cmd, payload: [0x0C])
    }

    // MARK: - Validation

    /// Firmware accepts exactly six ASCII digits and parses them as a uint32,
    /// so leading zeros are equivalent to their numeric value on the phone side.
    static func validatePIN(_ pin: String) -> Bool {
        let scalars = pin.unicodeScalars
        guard scalars.count == pinLength else { return false }
        return scalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
    }

    // MARK: - Responses

    /// Payload after the status byte of a 0x03 reply: [count][maxBonds].
    static func parseStatus(_ payload: Data) -> Status? {
        let bytes = Array(payload)
        guard bytes.count == 2 else { return nil }
        return Status(bondCount: bytes[0], maxBonds: bytes[1])
    }

    /// Payload after the status byte of a 0x06 reply: [maxBonds].
    static func parseMaxBonds(_ payload: Data) -> UInt8? {
        let bytes = Array(payload)
        guard bytes.count == 1 else { return nil }
        return bytes[0]
    }

    /// Payload after the status byte of a 0x07 reply: six ASCII digits.
    static func parsePIN(_ payload: Data) -> String? {
        let bytes = Array(payload)
        guard bytes.count == pinLength,
              bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    struct Invite: Equatable {
        let token: String
        let ttl: UInt16
    }

    /// Payload after the status byte of a 0x0A reply: 6 ASCII digits + uint16 TTL.
    static func parseInvite(_ payload: Data) -> Invite? {
        let bytes = Array(payload)
        guard bytes.count == pinLength + 2,
              bytes.prefix(pinLength).allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            return nil
        }
        return Invite(
            token: String(decoding: bytes.prefix(pinLength), as: UTF8.self),
            ttl: UInt16(bytes[pinLength]) | (UInt16(bytes[pinLength + 1]) << 8)
        )
    }

    struct InviteStatus: Equatable {
        let active: Bool
        let remainingSeconds: UInt16
    }

    /// Payload after the status byte of a 0x0C reply: active + uint16 LE seconds.
    static func parseInviteStatus(_ payload: Data) -> InviteStatus? {
        let bytes = Array(payload)
        guard bytes.count == 3 else { return nil }
        return InviteStatus(
            active: bytes[0] != 0,
            remainingSeconds: UInt16(bytes[1]) | (UInt16(bytes[2]) << 8)
        )
    }
}
