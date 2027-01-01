// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation
@testable import KeyCmd

// MARK: - Test support helpers

enum OtaTestSupport {
    static func putLE32(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt32) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    static func makeHeader(
        hwId: UInt8,
        fwVersion: UInt32,
        compSize: UInt32,
        rawSize: UInt32,
        rawCrc: UInt32 = 0,
        compCrc: UInt32 = 0,
        magic: UInt32 = OtaProtocol.hdrMagic,
        hdrVer: UInt8 = 1,
        flags: UInt16 = OtaProtocol.hdrFlagSigned,
        fixCrc: Bool = true
    ) -> Data {
        var h = [UInt8](repeating: 0, count: 64)
        putLE32(&h, 0, magic)
        h[4] = hdrVer
        h[5] = hwId
        h[6] = UInt8(flags & 0xFF)
        h[7] = UInt8((flags >> 8) & 0xFF)
        putLE32(&h, 8, fwVersion)
        putLE32(&h, 12, rawSize)
        putLE32(&h, 16, compSize)
        putLE32(&h, 20, rawCrc)
        putLE32(&h, 24, compCrc)
        var crc = OtaCRC32.crc32(Data(h), offset: 0, length: 28)
        if !fixCrc { crc ^= 1 }
        putLE32(&h, 28, crc)
        // bytes 32..63 = payload hash (zeros in synthetic headers)
        return Data(h)
    }

    static func errorStatus(_ error: Error) -> Int? {
        (error as? OtaFailure)?.status
    }

    static func error(_ error: Error) -> OtaFailure? {
        error as? OtaFailure
    }
}

// MARK: - In-memory firmware model

/// In-memory model of APP/ota.c + the bootloader's apply step, used to drive
/// `OtaSession` through the same contract the firmware regression tests pin.
final class FakeOtaDevice {
    static let hwId: UInt8 = 3

    // Device state
    var hwId: UInt8 = FakeOtaDevice.hwId
    var installedVersion: UInt32 = 10215
    var rollbackFloor: UInt32 = 10215
    var maxComp: UInt32 = UInt32(OtaProtocol.maxCompSize)
    var maxRaw: UInt32 = UInt32(OtaProtocol.appSize)
    var metaState: UInt8 = OtaProtocol.metaOK
    var metaFlags: UInt8 = 0
    var okState: UInt8 = OtaProtocol.metaOK
    var metaSeq: UInt32 = 1

    var active = false
    var received = 0
    var hdr: Data?
    var compSize = 0
    var fwVersion: UInt32 = 0
    var compCrc: UInt32 = 0
    var runningCrc: UInt32 = 0xFFFF_FFFF
    var pageFill = 0
    var staging: Data?

    // Fault injection
    var failMetaOnce = false
    var badSignature = false
    var dropUnackedFrames = 0
    var dropNextDataFrameOnce = false

    // Observability
    var commands: [UInt8] = []
    var startCount = 0
    var dataFrames = 0
    var applyCount = 0
    var abortCount = 0
    var deviceOnline = true // false while booting after APPLY
    var rebootPending = false
    var bootRejects = 0

    private func crcUpdate(_ data: Data) -> UInt32 {
        runningCrc = OtaCRC32.crc32Raw(runningCrc, bytes: [UInt8](data))
        return runningCrc ^ 0xFFFF_FFFF
    }

    func handle(cmd: UInt8, payload: Data) -> Data {
        commands.append(cmd)
        switch cmd {
        case OtaProtocol.cmdInfo:
            return infoReply()
        case OtaProtocol.cmdStart:
            return Data([cmdStart(payload)])
        case OtaProtocol.cmdData:
            return cmdData(payload)
        case OtaProtocol.cmdApply:
            return Data([cmdApply()])
        case OtaProtocol.cmdAbort:
            abortCount += 1
            active = false
            received = 0
            pageFill = 0
            return Data([OtaProtocol.statusOK])
        default:
            return Data([OtaProtocol.statusErrCmd])
        }
    }

    func infoReply() -> Data {
        var r = [UInt8](repeating: 0, count: 32)
        r[0] = OtaProtocol.statusOK
        r[1] = OtaProtocol.protoVersion
        r[2] = hwId
        r[3] = active ? 0x01 : 0x00
        OtaTestSupport.putLE32(&r, 4, installedVersion)
        OtaTestSupport.putLE32(&r, 8, rollbackFloor)
        OtaTestSupport.putLE32(&r, 12, maxComp)
        OtaTestSupport.putLE32(&r, 16, maxRaw)
        OtaTestSupport.putLE32(&r, 20, active ? UInt32(received) : 0)
        r[24] = metaState
        r[25] = metaFlags
        r[26] = okState
        r[27] = 0
        OtaTestSupport.putLE32(&r, 28, metaSeq)
        return Data(r)
    }

    private func cmdStart(_ payload: Data) -> UInt8 {
        startCount += 1
        if active { return OtaProtocol.statusErrState }
        guard payload.count == 64 else { return OtaProtocol.statusErrParam }
        guard let h = try? OtaHeader.parse(payload) else { return OtaProtocol.statusErrHdr }
        let st = h.validateLocal()
        if st != OtaProtocol.statusOK { return st }
        if h.hwId != hwId { return OtaProtocol.statusErrHW }
        if h.fwVersion == 0 { return OtaProtocol.statusErrParam }
        if h.fwVersion < rollbackFloor { return OtaProtocol.statusErrRollback }
        hdr = h.raw
        compSize = Int(h.compSize)
        fwVersion = h.fwVersion
        compCrc = h.compCrc32
        received = 0
        pageFill = 0
        runningCrc = 0xFFFF_FFFF
        staging = Data(count: 64 + compSize + 64)
        active = true
        return OtaProtocol.statusOK
    }

    private func cmdData(_ payload: Data) -> Data {
        dataFrames += 1
        let bytes = [UInt8](payload)
        if dropNextDataFrameOnce {
            dropNextDataFrameOnce = false
            var r = [UInt8](repeating: 0, count: 5)
            r[0] = OtaProtocol.statusOK
            OtaTestSupport.putLE32(&r, 1, UInt32(active ? received : 0))
            return Data(r)
        }
        var st = OtaProtocol.statusOK
        if !active {
            st = OtaProtocol.statusErrState
        } else if bytes.count <= 4 {
            st = OtaProtocol.statusErrParam
        } else {
            let n = bytes.count - 4
            let offset = Int(OtaProtocol.le32(payload, 0))
            let pkgSize = 64 + compSize + 64
            if n > OtaProtocol.dataMax {
                st = OtaProtocol.statusErrParam
            } else if offset != received {
                st = OtaProtocol.statusErrOffset
            } else if offset + n > pkgSize {
                st = OtaProtocol.statusErrSize
            } else {
                if staging == nil { staging = Data(count: pkgSize) }
                let chunk = Data(bytes[4..<(4 + n)])
                if staging!.count < pkgSize { staging!.append(contentsOf: [UInt8](repeating: 0, count: pkgSize - staging!.count)) }
                staging!.replaceSubrange(offset..<(offset + n), with: chunk)
                let lo = max(offset, 64)
                let hi = min(offset + n, 64 + compSize)
                if hi > lo {
                    let crcStart = 4 + (lo - offset)
                    let crcData = Data(bytes[crcStart..<(crcStart + (hi - lo))])
                    _ = crcUpdate(crcData)
                }
                received += n
            }
        }
        var r = [UInt8](repeating: 0, count: 5)
        r[0] = st
        OtaTestSupport.putLE32(&r, 1, UInt32(active ? received : 0))
        return Data(r)
    }

    private func cmdApply() -> UInt8 {
        applyCount += 1
        if !active { return OtaProtocol.statusErrState }
        if received != 64 + compSize + 64 { return OtaProtocol.statusErrSize }
        if (runningCrc ^ 0xFFFF_FFFF) != compCrc {
            active = false
            return OtaProtocol.statusErrCRC
        }
        if failMetaOnce {
            failMetaOnce = false
            return OtaProtocol.statusErrStateMeta
        }
        active = false
        metaState = OtaProtocol.metaPending
        metaFlags = 0
        metaSeq += 1
        rebootPending = true
        deviceOnline = false
        return OtaProtocol.statusOK
    }

    /// Simulate power-on bootloader verdict after APPLY.
    func bootloaderBoot() {
        if !rebootPending {
            deviceOnline = true
            return
        }
        rebootPending = false
        var sigOk = false
        if let staging, staging.count >= 128 {
            let bytes = [UInt8](staging)
            let firstSig = bytes[bytes.count - 64]
            sigOk = !badSignature && firstSig == 0xA5
        }
        if sigOk {
            installedVersion = fwVersion
            rollbackFloor = fwVersion
            metaState = OtaProtocol.metaOK
            okState = OtaProtocol.metaOK
            metaSeq += 1
        } else {
            bootRejects += 1
            metaState = OtaProtocol.metaFail
            metaFlags = 0
            metaSeq += 1
        }
        deviceOnline = true
    }
}

// MARK: - Fake transport

/// Test transport that feeds an OtaSession to a FakeOtaDevice.
class FakeOtaTransport: OtaTransport {
    let device: FakeOtaDevice
    let unacked: Bool
    var connected = true
    var reconnectFailsRemaining = 0
    var loseNextDataReplyAfterApply = false
    var loseApplyReplyOnce = false
    var dropSendDataCallsRemaining = 0 // drop N sendDataFrame calls (BLE)
    var broken = false

    var events: [String] = []
    var transactCmds: [UInt8] = []
    var dataTransacts = 0
    var sendDataCalls = 0
    var maxSendPayload = 0
    var minSendPayload = Int.max
    var maxTransactPayload = 0

    init(device: FakeOtaDevice, unacked: Bool) {
        self.device = device
        self.unacked = unacked
    }

    func transact(cmd: UInt8, payload: Data, timeoutMs: Int) throws -> OtaReply {
        transactCmds.append(cmd)
        events.append("transact:\(String(cmd, radix: 16))")
        if broken || !device.deviceOnline {
            throw OtaFailure(status: OtaFailure.localTimeout, message: "device offline")
        }
        maxTransactPayload = max(maxTransactPayload, payload.count)
        if cmd == OtaProtocol.cmdData {
            dataTransacts += 1
            if unacked {
                fatalError("DATA must not use transact() on BLE transport")
            }
            if loseNextDataReplyAfterApply {
                loseNextDataReplyAfterApply = false
                let reply = device.handle(cmd: cmd, payload: payload)
                if reply.first != OtaProtocol.statusOK {
                    fatalError("injected lost reply frame was rejected")
                }
                throw OtaFailure(status: OtaFailure.localTimeout, message: "injected lost DATA reply")
            }
            let reply = device.handle(cmd: cmd, payload: payload)
            return OtaReply(cmd: cmd, payload: reply)
        }
        if cmd == OtaProtocol.cmdApply && loseApplyReplyOnce {
            loseApplyReplyOnce = false
            let reply = device.handle(cmd: cmd, payload: payload)
            if reply.first != OtaProtocol.statusOK {
                fatalError("injected lost APPLY reply was rejected")
            }
            throw OtaFailure(status: OtaFailure.localTimeout, message: "injected lost APPLY reply")
        }
        let reply = device.handle(cmd: cmd, payload: payload)
        return OtaReply(cmd: cmd, payload: reply)
    }

    var supportsUnackedData: Bool { unacked }

    func sendDataFrame(payload: Data, timeoutMs: Int) throws {
        if !unacked {
            fatalError("sendDataFrame used on USB transport")
        }
        sendDataCalls += 1
        events.append("data")
        if broken || !device.deviceOnline {
            throw OtaFailure(status: OtaFailure.localTransport, message: "device offline")
        }
        maxSendPayload = max(maxSendPayload, payload.count)
        minSendPayload = min(minSendPayload, payload.count)
        if dropSendDataCallsRemaining > 0 {
            dropSendDataCallsRemaining -= 1
            return // frame lost on the air, no device processing
        }
        // Device replies are notifications that the transport discards for
        // write-without-response frames; only the fence INFO matters.
        _ = device.handle(cmd: OtaProtocol.cmdData, payload: payload)
    }

    func onApplyAccepted() {
        connected = false
        events.append("applyAccepted")
    }

    var isConnected: Bool {
        connected && device.deviceOnline && !broken
    }

    func reconnect(timeoutMs: Int) throws -> Bool {
        events.append("reconnect")
        if reconnectFailsRemaining > 0 {
            reconnectFailsRemaining -= 1
            return false
        }
        if device.rebootPending {
            device.bootloaderBoot()
        }
        if !device.deviceOnline {
            return false
        }
        connected = true
        return true
    }

    func close() {
        connected = false
    }

    var describe: String {
        unacked ? "fake-ble" : "fake-usb"
    }
}

/// No-op sleeper so session tests run instantly.
struct NoopOtaSleeper: OtaSleeper {
    func sleep(ms: Int) throws {}
}
