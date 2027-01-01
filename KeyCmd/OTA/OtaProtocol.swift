// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation

/// KeyMod / KVM-GO signed OTA wire protocol (CH9329 commands 0x40..0x44).
///
/// Pure Swift, no CoreBluetooth / UIKit dependencies: shared by the BLE
/// transport, the in-app UI and the unit tests. The authoritative definition
/// lives in the firmware repository at APP/include/ota.h.
enum OtaProtocol {

    // MARK: - CH9329 frame constants

    static let frameHead0: UInt8 = 0x57
    static let frameHead1: UInt8 = 0xAB
    static let requestAddr: UInt8 = 0x00

    // MARK: - OTA command family

    static let cmdInfo: UInt8 = 0x40
    static let cmdStart: UInt8 = 0x41
    static let cmdData: UInt8 = 0x42
    static let cmdApply: UInt8 = 0x43
    static let cmdAbort: UInt8 = 0x44
    static let commands: Set<UInt8> = [cmdInfo, cmdStart, cmdData, cmdApply, cmdAbort]

    // MARK: - Limits / layout

    static let protoVersion: UInt8 = 1
    static let dataMax = 128
    static let hdrSize = 64
    static let sigSize = 64
    static let headerVersion: UInt8 = 1
    static let hdrMagic: UInt32 = 0x544F_4D4B // "KMOT" little-endian
    static let hdrFlagSigned: UInt16 = 0x0001
    static let maxCompSize = 159616 // 156K - 64 - 64
    static let appSize = 245760 // 240K
    static let infoReplyLen = 32
    static let dataHdrLen = 4
    static let dataReplyLen = 5
    /// Largest DATA frame on the wire: 6 + 4 + 128 = 138 B.
    static let maxDataFrameLength = 6 + dataHdrLen + dataMax

    // MARK: - Status codes

    static let statusOK: UInt8 = 0x00
    static let statusErrState: UInt8 = 0x01
    static let statusErrParam: UInt8 = 0x02
    static let statusErrHdr: UInt8 = 0x03
    static let statusErrHW: UInt8 = 0x04
    static let statusErrRollback: UInt8 = 0x05
    static let statusErrSize: UInt8 = 0x06
    static let statusErrOffset: UInt8 = 0x07
    static let statusErrFlash: UInt8 = 0x08
    static let statusErrCRC: UInt8 = 0x09
    static let statusErrSig: UInt8 = 0x0A
    static let statusErrStateMeta: UInt8 = 0x0B
    static let statusErrHash: UInt8 = 0x0C
    static let statusErrDenied: UInt8 = 0xE7
    static let statusErrCmd: UInt8 = 0xE3
    static let statusErrParamGeneric: UInt8 = 0xE5
    /// Local-only pre-flight code (never sent on the wire): the package header
    /// `fw_version` does not match the OTA version derived from the release tag.
    static let statusErrExpectedVersion: UInt8 = 0xFD
    static let statusUnknown: UInt8 = 0xFF

    // MARK: - META states

    static let metaIdle: UInt8 = 0
    static let metaPending: UInt8 = 1
    static let metaOK: UInt8 = 2
    static let metaFail: UInt8 = 3
    static let metaNone: UInt8 = 0xFF
    static let metaFlagAppErased: UInt8 = 0x01

    // MARK: - Error classification

    /// A rejected DATA frame can be recovered by resuming from the device's received count.
    static func isResumeStatus(_ status: Int) -> Bool {
        status == Int(statusErrOffset)
    }

    /// Session-level failures where the only recovery is to ABORT and upload again.
    static func isRestartableStatus(_ status: Int) -> Bool {
        status == Int(statusErrCRC)
            || status == Int(statusErrSize)
            || status == Int(statusErrState)
    }

    /// Package/header-level failures: retransmitting the same bytes cannot help.
    static func isPackageFatalStatus(_ status: Int) -> Bool {
        status == Int(statusErrHdr)
            || status == Int(statusErrHW)
            || status == Int(statusErrRollback)
            || status == Int(statusErrSig)
            || status == Int(statusErrParam)
    }

    // MARK: - Frame building / checksum

    /// Normalized command id: reply frames use cmd|0x80 (ACK) or cmd|0xC0 (NAK),
    /// so the request command is recovered with `cmd & 0x3F` (same rule as the
    /// firmware host tools). OTA commands 0x40..0x44 normalize to 0x00..0x04.
    static func baseCmd(_ cmd: UInt8) -> UInt8 {
        cmd & 0x3F
    }

    static func isOtaCommand(_ cmd: UInt8) -> Bool {
        commands.contains(cmd)
    }

    static func checksum(_ bytes: [UInt8]) -> UInt8 {
        var sum: UInt8 = 0
        for b in bytes {
            sum = sum &+ b
        }
        return sum
    }

    /// Builds a full CH9329 request frame: 57 AB 00 cmd len payload checksum.
    /// Returns nil when the payload does not fit in one frame (> 255 bytes).
    static func buildFrame(cmd: UInt8, payload: Data = Data()) -> Data? {
        let bytes = [UInt8](payload)
        guard bytes.count <= 255 else { return nil }
        var frame: [UInt8] = [frameHead0, frameHead1, requestAddr, cmd, UInt8(bytes.count)]
        frame.append(contentsOf: bytes)
        frame.append(checksum(frame))
        return Data(frame)
    }

    /// Builds a DATA request payload: [offset:4 LE][data].
    static func buildDataPayload(offset: Int, pkg: Data, pkgOffset: Int, len: Int) -> Data {
        let start = pkg.index(pkg.startIndex, offsetBy: pkgOffset)
        let end = pkg.index(start, offsetBy: len)
        var payload = Data()
        appendLE32(&payload, UInt32(truncatingIfNeeded: offset))
        payload.append(pkg[start..<end])
        return payload
    }

    static func appendLE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    static func le32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    static func le32(_ data: Data, _ offset: Int) -> UInt32 {
        le32([UInt8](data), offset)
    }

    // MARK: - User-facing text (English; the UI localizes by code/key)

    static func statusName(_ status: Int) -> String {
        switch UInt8(truncatingIfNeeded: status) {
        case statusOK: return "OK"
        case statusErrState: return "ERR_STATE"
        case statusErrParam: return "ERR_PARAM"
        case statusErrHdr: return "ERR_HDR"
        case statusErrHW: return "ERR_HW"
        case statusErrRollback: return "ERR_ROLLBACK"
        case statusErrSize: return "ERR_SIZE"
        case statusErrOffset: return "ERR_OFFSET"
        case statusErrFlash: return "ERR_FLASH"
        case statusErrCRC: return "ERR_CRC"
        case statusErrSig: return "ERR_SIG"
        case statusErrStateMeta: return "ERR_STATE_META"
        case statusErrHash: return "ERR_HASH"
        case statusErrDenied: return "DENIED"
        case statusErrCmd: return "ERR_CMD"
        case statusErrParamGeneric: return "ERR_PARAM(0xE5)"
        case statusErrExpectedVersion: return "ERR_VERSION_MISMATCH"
        default: return String(format: "0x%02X", status & 0xFF)
        }
    }

    /// English explanation for a device status code (protocol layer fallback;
    /// the UI maps the same codes to localized strings via OtaLocalization).
    static func statusMessage(_ status: Int) -> String {
        switch UInt8(truncatingIfNeeded: status) {
        case statusOK:
            return "Success"
        case statusErrState:
            return "Device state error: no active update session or commands out of order (will restart)"
        case statusErrParam:
            return "Malformed request: the device rejected the package parameters"
        case statusErrHdr:
            return "Invalid package header: not a valid KeyMod update package (magic/header version/header CRC mismatch)"
        case statusErrHW:
            return "Hardware mismatch: this package is not for this device"
        case statusErrRollback:
            return "Version too low: package version is below the device's minimum allowed version"
        case statusErrSize:
            return "Package size out of range or incomplete"
        case statusErrOffset:
            return "Data offset out of sequence (will resume from the device's received count)"
        case statusErrFlash:
            return "Device flash erase/program failed"
        case statusErrCRC:
            return "Package CRC verification failed (will retransmit)"
        case statusErrSig:
            return "Package is not signed or the signature is invalid"
        case statusErrStateMeta:
            return "Device failed to write update state; APPLY can be retried"
        case statusErrHash:
            return "Firmware verification failed (BOOT stage hash mismatch)"
        case statusErrDenied:
            return "Device refused the update request: source not allowed (unencrypted/guest BLE link, or device in network-bridge mode)"
        case statusErrCmd:
            return "Device does not support this OTA command"
        default:
            return String(format: "Unknown error (status 0x%02X)", status & 0xFF)
        }
    }

    static func metaStateName(_ state: UInt8) -> String {
        switch state {
        case metaIdle: return "IDLE"
        case metaPending: return "PENDING"
        case metaOK: return "OK"
        case metaFail: return "FAIL"
        case metaNone: return "none"
        default: return String(state)
        }
    }
}

/// Incremental CH9329 reply-frame parser for a byte stream (serial or BLE
/// notifications). Same resync rules as the firmware host tools:
///
///   frame = 57 AB addr cmd len payload[len] checksum
///   checksum = low 8 bits of the sum of all preceding bytes
///   reply cmd byte: cmd|0x80 (ACK) or cmd|0xC0 (NAK); the request command is
///   recovered with (cmdByte & 0x3F).
final class Ch9329FrameParser {
    var onFrame: ((Ch9329Frame) -> Void)?

    private var buffer: [UInt8] = []

    init(onFrame: ((Ch9329Frame) -> Void)? = nil) {
        self.onFrame = onFrame
    }

    func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        buffer.append(contentsOf: data)
        parse()
    }

    private func parse() {
        while true {
            guard let headerIndex = firstHeaderIndex() else {
                // Keep a trailing 0x57 that may start a split header.
                if buffer.count > 1 {
                    let last = buffer[buffer.count - 1]
                    buffer.removeAll(keepingCapacity: true)
                    if last == OtaProtocol.frameHead0 {
                        buffer.append(last)
                    }
                }
                return
            }
            if headerIndex > 0 {
                buffer.removeFirst(headerIndex)
            }
            guard buffer.count >= 5 else { return }
            let payloadLength = Int(buffer[4])
            let total = 6 + payloadLength
            guard buffer.count >= total else { return }
            let expected = OtaProtocol.checksum(Array(buffer[0..<(total - 1)]))
            if expected == buffer[total - 1] {
                let rawCmd = buffer[3]
                let payload = Data(buffer[5..<(5 + payloadLength)])
                buffer.removeFirst(total)
                let frame = Ch9329Frame(rawCmd: rawCmd, payload: payload)
                onFrame?(frame)
            } else {
                // Bad checksum: resync one byte forward.
                buffer.removeFirst()
            }
        }
    }

    private func firstHeaderIndex() -> Int? {
        guard buffer.count >= 2 else { return nil }
        var i = 0
        while i + 1 < buffer.count {
            if buffer[i] == OtaProtocol.frameHead0, buffer[i + 1] == OtaProtocol.frameHead1 {
                return i
            }
            i += 1
        }
        return nil
    }
}

/// One parsed CH9329 reply frame.
struct Ch9329Frame: Equatable {
    /// Raw command byte from the reply (cmd|0x80 for ACK, cmd|0xC0 for NAK).
    let rawCmd: UInt8
    let payload: Data

    init(rawCmd: UInt8, payload: Data) {
        self.rawCmd = rawCmd
        self.payload = payload
    }

    /// Request command recovered from the reply byte (`rawCmd & 0x3F`).
    var baseCmd: UInt8 { OtaProtocol.baseCmd(rawCmd) }

    /// True when this reply belongs to the OTA command family (0x40..0x44).
    /// ACK/NAK replies set bit 7 (and NAK bit 6), so the raw byte lands in
    /// 0xC0...0xC4 — the same range for both, since the command only uses
    /// bits 0..2.
    var isOtaReply: Bool {
        (0xC0...0xC4).contains(rawCmd)
    }
}

/// Splits FFF1 notification bytes into OTA reply frames while passing every
/// other byte through untouched, so a concurrent BLE-Eth tunnel or legacy
/// HID ACK frames are never swallowed while the OTA channel is active.
struct Ch9329OtaReplyScanner {
    private var buffer: Data = Data()

    mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    mutating func feed(_ data: Data) -> (replies: [Ch9329Frame], passthrough: Data) {
        buffer.append(data)
        var replies: [Ch9329Frame] = []
        var passthrough = Data()

        while !buffer.isEmpty {
            guard let syncIndex = buffer.firstIndex(of: OtaProtocol.frameHead0) else {
                passthrough.append(buffer)
                buffer.removeAll(keepingCapacity: false)
                break
            }
            if syncIndex > buffer.startIndex {
                passthrough.append(buffer[buffer.startIndex..<syncIndex])
                buffer.removeSubrange(buffer.startIndex..<syncIndex)
            }
            guard buffer.count >= 2 else { break }
            guard buffer[buffer.startIndex + 1] == OtaProtocol.frameHead1 else {
                passthrough.append(buffer[buffer.startIndex])
                buffer.removeFirst()
                continue
            }
            guard buffer.count >= 5 else { break }
            let payloadLength = Int(buffer[buffer.startIndex + 4])
            let frameLength = 6 + payloadLength
            guard buffer.count >= frameLength else { break }

            let frameBytes = [UInt8](buffer.prefix(frameLength))
            let checksum = OtaProtocol.checksum(Array(frameBytes[0..<(frameLength - 1)]))
            if checksum == frameBytes[frameLength - 1] {
                let rawCmd = frameBytes[3]
                let frame = Ch9329Frame(rawCmd: rawCmd, payload: Data(frameBytes[5..<(5 + payloadLength)]))
                if frame.isOtaReply {
                    replies.append(frame)
                } else {
                    passthrough.append(buffer.prefix(frameLength))
                }
                buffer.removeFirst(frameLength)
            } else {
                // Bad checksum: this 57 AB was payload data, not a header.
                passthrough.append(buffer[buffer.startIndex])
                buffer.removeFirst()
            }
        }
        return (replies, passthrough)
    }

    /// Releases any buffered partial frame when the OTA window closes.
    mutating func flush() -> Data {
        let remaining = buffer
        buffer.removeAll(keepingCapacity: false)
        return remaining
    }
}
