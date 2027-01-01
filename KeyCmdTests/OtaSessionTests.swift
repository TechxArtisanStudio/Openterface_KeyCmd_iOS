// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import XCTest
@testable import KeyCmd

/// OtaSession state machine tests against the in-memory firmware model.
final class OtaSessionTests: XCTestCase {

    static let newVersion: UInt32 = 10216

    // MARK: - Helpers

    static func makePackage(
        hwId: UInt8 = 3,
        version: UInt32 = newVersion,
        compSize: Int,
        seed: UInt64,
        sigByte: UInt8,
        corruptCompCrc: Bool = false
    ) -> Data {
        var comp = [UInt8](repeating: 0, count: compSize)
        var x = seed
        for i in 0..<compSize {
            x = x &* 6364136223846793005 &+ 1442695040888963407
            comp[i] = UInt8((x >> 33) & 0xFF)
        }
        let compData = Data(comp)
        let crc = OtaCRC32.crc32(compData)
        let compCrc = corruptCompCrc ? (crc ^ 0xFFFF_FFFF) : crc
        let hdr = OtaTestSupport.makeHeader(
            hwId: hwId, fwVersion: version, compSize: UInt32(compSize), rawSize: UInt32(compSize),
            rawCrc: crc, compCrc: compCrc
        )
        let sig = Data(repeating: sigByte, count: 64)
        return hdr + compData + sig
    }

    static func validPackage() -> Data {
        makePackage(compSize: 1000, seed: 42, sigByte: 0xA5)
    }

    final class Collector {
        var sent: [Int] = []
        var phases: [OtaPhase] = []
        var messages: [String] = []
        var lastInfo: OtaInfo?

        var listener: OtaSessionListener {
            OtaSessionListener(
                onPhase: { [weak self] phase, message in
                    self?.phases.append(phase)
                    self?.messages.append(message)
                },
                onInfo: { [weak self] info in self?.lastInfo = info },
                onProgress: { [weak self] sent, _, _ in self?.sent.append(sent) }
            )
        }
    }

    static func makeSession(
        _ transport: OtaTransport,
        _ collector: Collector? = nil,
        cancel: (() -> Bool)? = nil
    ) -> OtaSession {
        let session = OtaSession(
            transport: transport,
            listener: collector?.listener,
            cancel: cancel,
            sleeper: NoopOtaSleeper()
        )
        session.rebootDelayMs = 0
        session.pollIntervalMs = 0
        session.infoTimeoutMs = 1000
        session.startTimeoutMs = 1000
        session.dataTimeoutMs = 1000
        session.applyTimeoutMs = 1000
        session.fenceTimeoutMs = 1000
        return session
    }

    // MARK: - Full USB upload

    func testUSBUploadEndToEndAckPerFrame() throws {
        let dev = FakeOtaDevice()
        let t = FakeOtaTransport(device: dev, unacked: false)
        let c = Collector()
        let pkg = Self.validPackage()

        let res = try Self.makeSession(t, c).upload(pkg: pkg)

        XCTAssertEqual(dev.installedVersion, Self.newVersion)
        XCTAssertEqual(dev.metaState, OtaProtocol.metaOK)
        XCTAssertEqual(dev.okState, OtaProtocol.metaOK)
        XCTAssertEqual(res.info.installedVersion, Self.newVersion)
        XCTAssertEqual(dev.startCount, 1)
        XCTAssertEqual(dev.abortCount, 0)
        let expectedFrames = (pkg.count + OtaProtocol.dataMax - 1) / OtaProtocol.dataMax
        XCTAssertEqual(dev.dataFrames, expectedFrames)
        XCTAssertEqual(t.dataTransacts, expectedFrames)
        // Every DATA request payload is [offset:4][<=128 bytes].
        XCTAssertEqual(t.maxTransactPayload, OtaProtocol.dataMax + 4)
        XCTAssertEqual(t.minSendPayload, Int.max) // no unacked writes on USB
        // Progress is monotonic and ends at the package total.
        var prev = -1
        for s in c.sent {
            XCTAssertGreaterThanOrEqual(s, prev, "progress went backwards")
            prev = s
        }
        XCTAssertEqual(prev, pkg.count)
        XCTAssertTrue(c.phases.contains(.start))
        XCTAssertTrue(c.phases.contains(.reboot))
        XCTAssertEqual(c.phases.last, .done)
        // Device received the exact package bytes.
        XCTAssertEqual(dev.staging, pkg)
    }

    func testUSBLostDataReplyIsRecoveredByResendingSameOffset() throws {
        let dev = FakeOtaDevice()
        let t = FakeOtaTransport(device: dev, unacked: false)
        t.loseNextDataReplyAfterApply = true
        let c = Collector()
        let pkg = Self.validPackage()

        _ = try Self.makeSession(t, c).upload(pkg: pkg)

        XCTAssertEqual(dev.installedVersion, Self.newVersion)
        let expectedFrames = (pkg.count + OtaProtocol.dataMax - 1) / OtaProtocol.dataMax
        XCTAssertEqual(t.dataTransacts, expectedFrames + 1) // one duplicate offset resend
        XCTAssertEqual(dev.startCount, 1) // no restart
        XCTAssertEqual(dev.staging, pkg)
    }

    // MARK: - Full BLE upload

    func testBLEUploadEndToEndPipelinedWithInfoFence() throws {
        let dev = FakeOtaDevice()
        let t = FakeOtaTransport(device: dev, unacked: true)
        let c = Collector()
        let pkg = Self.validPackage()

        let res = try Self.makeSession(t, c).upload(pkg: pkg)

        XCTAssertEqual(dev.installedVersion, Self.newVersion)
        XCTAssertEqual(dev.metaState, OtaProtocol.metaOK)
        XCTAssertEqual(res.info.installedVersion, Self.newVersion)
        // DATA never used the reliable transact() path.
        XCTAssertEqual(t.dataTransacts, 0)
        let expectedFrames = (pkg.count + OtaProtocol.dataMax - 1) / OtaProtocol.dataMax
        XCTAssertEqual(t.sendDataCalls, expectedFrames)
        XCTAssertEqual(t.maxSendPayload, 4 + OtaProtocol.dataMax)
        XCTAssertLessThanOrEqual(6 + t.maxSendPayload, 247 - 3, "frame must fit MTU 247-3")
        XCTAssertEqual(dev.startCount, 1)
        // Ordering: START, all DATA frames, fence INFO, APPLY.
        let lastData = t.events.lastIndex(of: "data")
        let apply = t.events.firstIndex(of: "transact:43")
        XCTAssertNotNil(lastData)
        XCTAssertNotNil(apply)
        if let lastData, let apply {
            XCTAssertGreaterThan(apply, lastData)
            let fenceBetween = t.events[(lastData + 1)..<apply].contains("transact:40")
            XCTAssertTrue(fenceBetween, "a reliable INFO fence must sit between DATA and APPLY")
        }
        XCTAssertEqual(dev.staging, pkg)
    }

    func testBLEDroppedWriteIsRecoveredFromFenceReceivedCount() throws {
        let dev = FakeOtaDevice()
        let t = FakeOtaTransport(device: dev, unacked: true)
        t.dropSendDataCallsRemaining = 1
        let c = Collector()
        let pkg = Self.validPackage()

        _ = try Self.makeSession(t, c).upload(pkg: pkg)

        XCTAssertEqual(dev.installedVersion, Self.newVersion)
        XCTAssertEqual(dev.startCount, 1) // resumed within the same session
        let expectedFrames = (pkg.count + OtaProtocol.dataMax - 1) / OtaProtocol.dataMax
        XCTAssertGreaterThan(t.sendDataCalls, expectedFrames, "should resend at least one frame")
        XCTAssertEqual(dev.staging, pkg)
        // Fence INFO per round: at least 2 (shortfall then complete) + final acceptance checks.
        let infoCount = t.transactCmds.filter { $0 == OtaProtocol.cmdInfo }.count
        XCTAssertGreaterThanOrEqual(infoCount, 4)
    }

    func testBLEDroppedFrameInMiddleStillRecovers() throws {
        let dev = FakeOtaDevice()
        let dropAt = 3
        final class DroppingTransport: FakeOtaTransport {
            var dropAt = 0
            var calls = 0
            override func sendDataFrame(payload: Data, timeoutMs: Int) throws {
                calls += 1
                if calls == dropAt {
                    sendDataCalls += 1
                    events.append("data")
                    return
                }
                try super.sendDataFrame(payload: payload, timeoutMs: timeoutMs)
            }
        }
        let ft = DroppingTransport(device: dev, unacked: true)
        ft.dropAt = dropAt
        let pkg = Self.makePackage(compSize: 2000, seed: 7, sigByte: 0xA5)

        _ = try Self.makeSession(ft).upload(pkg: pkg)

        XCTAssertGreaterThan(ft.calls, dropAt) // dropped frame was retransmitted
        XCTAssertEqual(dev.installedVersion, Self.newVersion)
        XCTAssertEqual(dev.startCount, 1)
        XCTAssertEqual(dev.staging, pkg)
    }

    // MARK: - Pre-flight checks

    func testPreflightFailuresDoNotTransmit() throws {
        var pkgs: [Data] = []
        var expected: [Int] = []

        var badMagic = Self.validPackage()
        badMagic[0] ^= 0xFF // break magic (also breaks hdr crc; magic checked first)
        pkgs.append(badMagic)
        expected.append(Int(OtaProtocol.statusErrHdr))

        // Unsigned package.
        let comp = Data(repeating: 0, count: 1000)
        let crc = OtaCRC32.crc32(comp)
        let unsignedHdr = OtaTestSupport.makeHeader(
            hwId: 3, fwVersion: Self.newVersion, compSize: UInt32(comp.count), rawSize: UInt32(comp.count),
            rawCrc: crc, compCrc: crc, flags: 0
        )
        pkgs.append(unsignedHdr + comp + Data(repeating: 0, count: 64))
        expected.append(Int(OtaProtocol.statusErrSig))

        pkgs.append(Self.makePackage(hwId: 2, compSize: 1000, seed: 42, sigByte: 0xA5))
        expected.append(Int(OtaProtocol.statusErrHW))
        pkgs.append(Self.makePackage(version: 10200, compSize: 1000, seed: 42, sigByte: 0xA5))
        expected.append(Int(OtaProtocol.statusErrRollback))
        let valid = Self.validPackage()
        pkgs.append(valid.prefix(valid.count - 1))
        expected.append(Int(OtaProtocol.statusErrSize))

        for (index, pkg) in pkgs.enumerated() {
            let dev = FakeOtaDevice()
            let t = FakeOtaTransport(device: dev, unacked: false)
            do {
                _ = try Self.makeSession(t).upload(pkg: pkg)
                XCTFail("case \(index) should have been rejected locally")
            } catch let failure as OtaFailure {
                XCTAssertEqual(failure.status, expected[index], "case \(index)")
                XCTAssertTrue(failure.packageFatal, "case \(index) must be marked package-fatal")
            }
            // Only the initial INFO reached the device; no START/DATA/APPLY.
            XCTAssertEqual(t.transactCmds.count, 1, "case \(index)")
            XCTAssertEqual(t.transactCmds.first, OtaProtocol.cmdInfo)
            XCTAssertEqual(dev.startCount, 0)
            XCTAssertEqual(dev.dataFrames, 0)
        }
    }

    // MARK: - Stale session & restarts

    func testStaleSessionIsAbortedBeforeStart() throws {
        let dev = FakeOtaDevice()
        let pkg = Self.validPackage()
        let hdr = pkg.prefix(64)
        // Leave a stale session with 128 bytes already received.
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: Data(hdr)).first, OtaProtocol.statusOK)
        let prefix = OtaProtocol.buildDataPayload(offset: 0, pkg: pkg, pkgOffset: 0, len: 128)
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdData, payload: prefix).first, OtaProtocol.statusOK)
        XCTAssertTrue(dev.active)

        let t = FakeOtaTransport(device: dev, unacked: false)
        let res = try Self.makeSession(t).upload(pkg: pkg)

        XCTAssertEqual(dev.installedVersion, Self.newVersion)
        XCTAssertGreaterThanOrEqual(dev.abortCount, 1)
        XCTAssertTrue(t.transactCmds.contains(OtaProtocol.cmdAbort))
        let abortIdx = t.transactCmds.firstIndex(of: OtaProtocol.cmdAbort)!
        let startIdx = t.transactCmds.lastIndex(of: OtaProtocol.cmdStart)!
        XCTAssertLessThan(abortIdx, startIdx, "ABORT must precede the new START")
        XCTAssertEqual(res.info.installedVersion, Self.newVersion)
        XCTAssertEqual(dev.staging, pkg)
    }

    func testApplyCrcMismatchRestartsThenFailsWithoutTouchingMeta() throws {
        let dev = FakeOtaDevice()
        let t = FakeOtaTransport(device: dev, unacked: false)
        let seqBefore = dev.metaSeq
        let installedBefore = dev.installedVersion
        let pkg = Self.makePackage(compSize: 1000, seed: 42, sigByte: 0xA5, corruptCompCrc: true)

        let session = Self.makeSession(t)
        session.maxRestarts = 2
        do {
            _ = try session.upload(pkg: pkg)
            XCTFail("CRC mismatch must fail")
        } catch let failure as OtaFailure {
            XCTAssertEqual(failure.status, Int(OtaProtocol.statusErrCRC))
        }
        XCTAssertEqual(dev.startCount, 3) // initial + 2 restarts
        XCTAssertEqual(dev.applyCount, 3)
        XCTAssertEqual(dev.installedVersion, installedBefore)
        XCTAssertEqual(dev.metaSeq, seqBefore)
        XCTAssertEqual(dev.metaState, OtaProtocol.metaOK)
        XCTAssertFalse(dev.active)
    }

    func testApplyMetaFailureIsRetried() throws {
        let dev = FakeOtaDevice()
        dev.failMetaOnce = true
        let t = FakeOtaTransport(device: dev, unacked: false)

        _ = try Self.makeSession(t).upload(pkg: Self.validPackage())

        XCTAssertEqual(dev.applyCount, 2)
        XCTAssertEqual(dev.installedVersion, Self.newVersion)
    }

    func testLostApplyReplyIsTreatedAsAcceptedAndVerifiedAfterReboot() throws {
        let dev = FakeOtaDevice()
        let t = FakeOtaTransport(device: dev, unacked: false)
        t.loseApplyReplyOnce = true

        let res = try Self.makeSession(t).upload(pkg: Self.validPackage())
        XCTAssertEqual(res.info.installedVersion, Self.newVersion)
        XCTAssertEqual(dev.metaState, OtaProtocol.metaOK)
    }

    func testErasedSessionMidTransferLeadsToRestart() throws {
        // Simulate the device dropping the session after the first few DATA
        // frames (e.g. ERR_STATE): the session must ABORT/START and finish.
        let dev = FakeOtaDevice()
        final class DroppingSessionTransport: FakeOtaTransport {
            var dropped = false
            override func transact(cmd: UInt8, payload: Data, timeoutMs: Int) throws -> OtaReply {
                if cmd == OtaProtocol.cmdData && device.dataFrames == 4 && !dropped {
                    dropped = true
                    device.active = false // session gone on the device
                }
                return try super.transact(cmd: cmd, payload: payload, timeoutMs: timeoutMs)
            }
        }
        let t = DroppingSessionTransport(device: dev, unacked: false)
        let session = Self.makeSession(t)
        session.maxRestarts = 1
        _ = try session.upload(pkg: Self.validPackage())
        XCTAssertTrue(t.dropped)
        XCTAssertEqual(dev.installedVersion, Self.newVersion)
        XCTAssertGreaterThanOrEqual(dev.startCount, 2)
        XCTAssertGreaterThanOrEqual(dev.abortCount, 1)
    }

    // MARK: - Boot rejection

    func testBootRejectAfterBadSignatureReportsClearError() throws {
        let dev = FakeOtaDevice()
        let t = FakeOtaTransport(device: dev, unacked: false)
        let pkg = Self.makePackage(compSize: 1000, seed: 42, sigByte: 0x00) // unsigned sig bytes

        do {
            _ = try Self.makeSession(t).upload(pkg: pkg)
            XCTFail("bootloader must reject")
        } catch let failure as OtaFailure {
            XCTAssertEqual(failure.status, Int(OtaProtocol.statusErrSig))
            XCTAssertTrue(failure.message.contains("rolled back"))
            XCTAssertTrue(failure.message.contains("signature"))
        }
        XCTAssertEqual(dev.bootRejects, 1)
        XCTAssertEqual(dev.installedVersion, 10215) // old firmware still running
        XCTAssertEqual(dev.metaState, OtaProtocol.metaFail)
        XCTAssertEqual(dev.okState, OtaProtocol.metaOK)
    }

    func testRebootPollingRetriesUntilDeviceReturns() throws {
        let dev = FakeOtaDevice()
        let t = FakeOtaTransport(device: dev, unacked: false)
        t.reconnectFailsRemaining = 3

        let res = try Self.makeSession(t).upload(pkg: Self.validPackage())
        XCTAssertEqual(res.info.installedVersion, Self.newVersion)
        XCTAssertEqual(t.events.filter { $0 == "reconnect" }.count, 4)
    }

    // MARK: - Cancel

    func testCancelStopsUploadAndAbortsDeviceSession() throws {
        let dev = FakeOtaDevice()
        let t = FakeOtaTransport(device: dev, unacked: false)
        var progressCount = 0
        var cancelled = false
        let listener = OtaSessionListener(
            onPhase: { _, _ in },
            onInfo: { _ in },
            onProgress: { _, _, _ in
                progressCount += 1
                if progressCount >= 2 { cancelled = true }
            }
        )
        let session = OtaSession(
            transport: t,
            listener: listener,
            cancel: { cancelled },
            sleeper: NoopOtaSleeper()
        )
        session.rebootDelayMs = 0
        session.pollIntervalMs = 0
        session.infoTimeoutMs = 1000
        session.startTimeoutMs = 1000
        session.dataTimeoutMs = 1000
        session.applyTimeoutMs = 1000
        session.fenceTimeoutMs = 1000
        do {
            _ = try session.upload(pkg: Self.validPackage())
            XCTFail("cancel must throw")
        } catch let failure as OtaFailure {
            XCTAssertTrue(failure.isCancelled)
        }
        XCTAssertFalse(dev.active, "device session must be aborted on cancel")
        XCTAssertEqual(dev.installedVersion, 10215)
        XCTAssertFalse(t.transactCmds.isEmpty)
    }

    // MARK: - Firmware-model contract

    func testFakeDeviceMirrorsFirmwareDataRules() {
        let dev = FakeOtaDevice()
        let pkg = Self.makePackage(compSize: 32, seed: 1, sigByte: 0xA5)
        let hdr = pkg.prefix(64)

        // DATA before START -> ERR_STATE, received 0
        var r = dev.handle(cmd: OtaProtocol.cmdData, payload: OtaProtocol.buildDataPayload(offset: 0, pkg: Data(repeating: 0, count: 4), pkgOffset: 0, len: 4))
        XCTAssertEqual(r.first, OtaProtocol.statusErrState)
        XCTAssertEqual(OtaProtocol.le32(r, 1), 0)

        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: Data(hdr)).first, OtaProtocol.statusOK)
        // The package total is 64 + 32 + 64 = 160 bytes.
        // gap
        r = dev.handle(cmd: OtaProtocol.cmdData, payload: OtaProtocol.buildDataPayload(offset: 1, pkg: Data(repeating: 0, count: 4), pkgOffset: 0, len: 4))
        XCTAssertEqual(r.first, OtaProtocol.statusErrOffset)
        XCTAssertEqual(OtaProtocol.le32(r, 1), 0)
        // empty payload after offset
        r = dev.handle(cmd: OtaProtocol.cmdData, payload: Data(repeating: 0, count: 4))
        XCTAssertEqual(r.first, OtaProtocol.statusErrParam)
        // oversized DATA
        r = dev.handle(cmd: OtaProtocol.cmdData, payload: Data(repeating: 0, count: 4 + OtaProtocol.dataMax + 1))
        XCTAssertEqual(r.first, OtaProtocol.statusErrParam)
        // in-order 128 bytes accepted
        let okPayload = OtaProtocol.buildDataPayload(offset: 0, pkg: Data(repeating: 0, count: OtaProtocol.dataMax), pkgOffset: 0, len: OtaProtocol.dataMax)
        r = dev.handle(cmd: OtaProtocol.cmdData, payload: okPayload)
        XCTAssertEqual(r.first, OtaProtocol.statusOK)
        XCTAssertEqual(OtaProtocol.le32(r, 1), UInt32(OtaProtocol.dataMax))
        // past-the-end 128 + 64 > 160
        r = dev.handle(cmd: OtaProtocol.cmdData, payload: OtaProtocol.buildDataPayload(offset: 128, pkg: Data(repeating: 0, count: 64), pkgOffset: 0, len: 64))
        XCTAssertEqual(r.first, OtaProtocol.statusErrSize)
        XCTAssertEqual(OtaProtocol.le32(r, 1), 128)
        // rewind
        r = dev.handle(cmd: OtaProtocol.cmdData, payload: OtaProtocol.buildDataPayload(offset: 0, pkg: Data(repeating: 0, count: 4), pkgOffset: 0, len: 4))
        XCTAssertEqual(r.first, OtaProtocol.statusErrOffset)
        XCTAssertEqual(OtaProtocol.le32(r, 1), 128)
        // APPLY on incomplete upload -> ERR_SIZE, session kept
        r = dev.handle(cmd: OtaProtocol.cmdApply, payload: Data())
        XCTAssertEqual(r.first, OtaProtocol.statusErrSize)
        XCTAssertTrue(dev.active)
        // ABORT clears the session
        r = dev.handle(cmd: OtaProtocol.cmdAbort, payload: Data())
        XCTAssertEqual(r.first, OtaProtocol.statusOK)
        XCTAssertFalse(dev.active)
        let info = dev.handle(cmd: OtaProtocol.cmdInfo, payload: Data())
        XCTAssertEqual(info[3] & 0x01, 0)
        XCTAssertEqual(OtaProtocol.le32(info, 20), 0)
    }

    func testFakeDeviceRejectsMalformedStartHeaders() {
        let dev = FakeOtaDevice()
        let hw = dev.hwId
        let floor = dev.rollbackFloor
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: OtaTestSupport.makeHeader(hwId: hw, fwVersion: floor, compSize: 32, rawSize: 32, magic: 0x1234_5678)).first, OtaProtocol.statusErrHdr)
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: OtaTestSupport.makeHeader(hwId: hw, fwVersion: floor, compSize: 32, rawSize: 32, hdrVer: 2)).first, OtaProtocol.statusErrHdr)
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: OtaTestSupport.makeHeader(hwId: hw, fwVersion: floor, compSize: 32, rawSize: 32, fixCrc: false)).first, OtaProtocol.statusErrHdr)
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: OtaTestSupport.makeHeader(hwId: hw, fwVersion: floor, compSize: 32, rawSize: 32, flags: 0)).first, OtaProtocol.statusErrSig)
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: OtaTestSupport.makeHeader(hwId: hw, fwVersion: floor, compSize: 0, rawSize: 32)).first, OtaProtocol.statusErrSize)
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: OtaTestSupport.makeHeader(hwId: hw, fwVersion: floor, compSize: UInt32(OtaProtocol.maxCompSize + 1), rawSize: UInt32(OtaProtocol.appSize))).first, OtaProtocol.statusErrSize)
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: OtaTestSupport.makeHeader(hwId: hw, fwVersion: floor, compSize: 128, rawSize: 64)).first, OtaProtocol.statusErrSize)
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: OtaTestSupport.makeHeader(hwId: hw == 3 ? 4 : 3, fwVersion: floor, compSize: 32, rawSize: 32)).first, OtaProtocol.statusErrHW)
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: OtaTestSupport.makeHeader(hwId: hw, fwVersion: 0, compSize: 32, rawSize: 32)).first, OtaProtocol.statusErrParam)
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: OtaTestSupport.makeHeader(hwId: hw, fwVersion: floor - 1, compSize: 32, rawSize: 32)).first, OtaProtocol.statusErrRollback)
        // START with wrong payload length
        XCTAssertEqual(dev.handle(cmd: OtaProtocol.cmdStart, payload: Data(repeating: 0, count: 63)).first, OtaProtocol.statusErrParam)
        XCTAssertFalse(dev.active, "rejected STARTs must not leave a session active")
    }
}
