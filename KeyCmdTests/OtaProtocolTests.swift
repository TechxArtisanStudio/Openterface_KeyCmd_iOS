// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import XCTest
@testable import KeyCmd

/// Protocol-layer unit tests: framing, header validation, INFO parsing.
final class OtaProtocolTests: XCTestCase {

    // MARK: - Frames

    func testBuildFrameMatchesCh9329Layout() {
        let abort = OtaProtocol.buildFrame(cmd: OtaProtocol.cmdAbort)
        XCTAssertEqual(abort, Data([0x57, 0xAB, 0x00, 0x44, 0x00, 0x46]))

        let payload = Data([0x01, 0x02, 0xFF])
        guard let info = OtaProtocol.buildFrame(cmd: OtaProtocol.cmdInfo, payload: payload) else {
            return XCTFail("frame should build")
        }
        XCTAssertEqual(info.count, 6 + 3)
        let bytes = [UInt8](info)
        XCTAssertEqual(bytes[0], 0x57)
        XCTAssertEqual(bytes[1], 0xAB)
        XCTAssertEqual(bytes[2], 0x00)
        XCTAssertEqual(bytes[3], 0x40)
        XCTAssertEqual(bytes[4], 3)
        let sum = (0x57 + 0xAB + 0x00 + 0x40 + 0x03 + 0x01 + 0x02 + 0xFF) & 0xFF
        XCTAssertEqual(Int(bytes[8]), sum)
    }

    func testBuildFrameRejectsOversizePayload() {
        let payload = Data(repeating: 0, count: 256)
        XCTAssertNil(OtaProtocol.buildFrame(cmd: 0x42, payload: payload))
    }

    func testDataFrameFitsMtu247() {
        let pkg = Data(repeating: 0, count: 512)
        let payload = OtaProtocol.buildDataPayload(offset: 256, pkg: pkg, pkgOffset: 256, len: OtaProtocol.dataMax)
        guard let frame = OtaProtocol.buildFrame(cmd: OtaProtocol.cmdData, payload: payload) else {
            return XCTFail("frame should build")
        }
        XCTAssertEqual(payload.count, 4 + 128)
        XCTAssertEqual(frame.count, 6 + 4 + 128)
        XCTAssertLessThanOrEqual(frame.count, 247 - 3, "frame must fit MTU 247 - 3")
        XCTAssertEqual(OtaProtocol.le32(payload, 0), 256)
    }

    private static func replyBytes(rawCmd: UInt8, payload: [UInt8]) -> [UInt8] {
        var frame: [UInt8] = [0x57, 0xAB, 0x00, rawCmd, UInt8(payload.count)]
        frame.append(contentsOf: payload)
        frame.append(OtaProtocol.checksum(frame))
        return frame
    }

    func testParserHandlesSplitFramesAndNoise() {
        var cmds: [UInt8] = []
        var payloads: [Data] = []
        let parser = Ch9329FrameParser { frame in
            cmds.append(frame.baseCmd)
            payloads.append(frame.payload)
        }

        let info = Self.replyBytes(rawCmd: 0xC0, payload: [0x00, 0x01, 0x03])
        // HID ACK frame (0x82) precedes the OTA reply and must be delivered to the sink too.
        let hidAck = Self.replyBytes(rawCmd: 0x82, payload: [0x00])
        var stream = Data(hidAck + info + info)
        // Feed byte-by-byte to exercise split header/length boundaries.
        while !stream.isEmpty {
            let byte = stream.removeFirst()
            parser.feed(Data([byte]))
        }
        XCTAssertEqual(cmds.count, 3)
        XCTAssertEqual(cmds[0], 0x82 & 0x3F)
        XCTAssertEqual(cmds[1], 0x40 & 0x3F)
        XCTAssertEqual(cmds[2], 0x40 & 0x3F)
        XCTAssertEqual(payloads[1], Data([0x00, 0x01, 0x03]))
    }

    func testParserResyncsAfterBadChecksum() {
        var got: [Data] = []
        let parser = Ch9329FrameParser { got.append($0.payload) }
        var bad = Self.replyBytes(rawCmd: 0xC0, payload: [0x11, 0x22])
        bad[bad.count - 1] ^= 0x01 // corrupt checksum
        let good = Self.replyBytes(rawCmd: 0xC0, payload: [0x33, 0x44])
        parser.feed(Data(bad + good))
        XCTAssertEqual(got.count, 1)
        XCTAssertEqual(got.first, Data([0x33, 0x44]))
    }

    func testOtaReplyScannerSeparatesOtaRepliesFromPassthrough() {
        // HID ACK 0x82 must pass through, OTA replies 0xC0/0xC4 are captured.
        let hidAck = Self.replyBytes(rawCmd: 0x82, payload: [0x00])
        let infoAck = Self.replyBytes(rawCmd: 0xC0, payload: [0x00, 0x01])
        let applyAck = Self.replyBytes(rawCmd: 0xC4, payload: [0x00])
        var scanner = Ch9329OtaReplyScanner()
        var replies: [Ch9329Frame] = []
        var passthrough = Data()
        let stream = Data(hidAck + infoAck + applyAck)
        // Split mid-frame to exercise reassembly.
        let split = stream.index(stream.startIndex, offsetBy: 3)
        for chunk in [stream[stream.startIndex..<split], stream[split...]] {
            let result = scanner.feed(Data(chunk))
            replies.append(contentsOf: result.replies)
            passthrough.append(result.passthrough)
        }
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(replies[0].rawCmd, 0xC0)
        XCTAssertEqual(replies[0].baseCmd, 0x00)
        XCTAssertEqual(replies[0].payload, Data([0x00, 0x01]))
        XCTAssertEqual(replies[1].rawCmd, 0xC4)
        XCTAssertEqual(replies[1].baseCmd, 0x04)
        XCTAssertEqual(passthrough, Data(hidAck))
    }

    // MARK: - Headers

    private func info(floor: UInt32, hwId: UInt8) -> OtaInfo {
        OtaInfo(
            status: 0, proto: 1, hwId: hwId, uploadActive: false,
            installedVersion: floor, rollbackFloor: floor,
            maxCompSize: UInt32(OtaProtocol.maxCompSize), maxRawSize: UInt32(OtaProtocol.appSize),
            received: 0, metaState: OtaProtocol.metaOK, metaFlags: 0,
            okState: OtaProtocol.metaOK, metaSeq: 1
        )
    }

    private func validate(_ header: Data, against info: OtaInfo, length: Int) throws -> UInt8 {
        try OtaHeader.parse(header).validateAgainst(info, packageLength: length)
    }

    func testHeaderValidationMirrorsFirmwareCases() throws {
        let hw: UInt8 = 3
        let dev = info(floor: 100, hwId: hw)

        // Synthetic 32-byte payload, package total = 64 + 32 + 64 = 160.
        let valid = OtaTestSupport.makeHeader(hwId: hw, fwVersion: 100, compSize: 32, rawSize: 32)
        XCTAssertEqual(try validate(valid, against: dev, length: 160), OtaProtocol.statusOK)

        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw, fwVersion: 100, compSize: 32, rawSize: 32, magic: 0x1234_5678), against: dev, length: 160),
            OtaProtocol.statusErrHdr
        )
        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw, fwVersion: 100, compSize: 32, rawSize: 32, hdrVer: 2), against: dev, length: 160),
            OtaProtocol.statusErrHdr
        )
        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw, fwVersion: 100, compSize: 32, rawSize: 32, fixCrc: false), against: dev, length: 160),
            OtaProtocol.statusErrHdr
        )
        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw, fwVersion: 100, compSize: 32, rawSize: 32, flags: 0), against: dev, length: 160),
            OtaProtocol.statusErrSig
        )
        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw, fwVersion: 100, compSize: 0, rawSize: 32), against: dev, length: 128),
            OtaProtocol.statusErrSize
        )
        XCTAssertEqual(
            try validate(
                OtaTestSupport.makeHeader(hwId: hw, fwVersion: 100, compSize: UInt32(OtaProtocol.maxCompSize + 1), rawSize: UInt32(OtaProtocol.appSize)),
                against: dev,
                length: OtaProtocol.hdrSize + OtaProtocol.maxCompSize + 1 + OtaProtocol.sigSize
            ),
            OtaProtocol.statusErrSize
        )
        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw, fwVersion: 100, compSize: 32, rawSize: 0), against: dev, length: 160),
            OtaProtocol.statusErrSize
        )
        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw, fwVersion: 100, compSize: 32, rawSize: UInt32(OtaProtocol.appSize + 1)), against: dev, length: 160),
            OtaProtocol.statusErrSize
        )
        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw, fwVersion: 100, compSize: 128, rawSize: 64), against: dev, length: 64 + 128 + 64),
            OtaProtocol.statusErrSize
        )
        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw == 3 ? 4 : 3, fwVersion: 100, compSize: 32, rawSize: 32), against: dev, length: 160),
            OtaProtocol.statusErrHW
        )
        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw, fwVersion: 0, compSize: 32, rawSize: 32), against: dev, length: 160),
            OtaProtocol.statusErrParam
        )
        XCTAssertEqual(
            try validate(OtaTestSupport.makeHeader(hwId: hw, fwVersion: 99, compSize: 32, rawSize: 32), against: dev, length: 160),
            OtaProtocol.statusErrRollback
        )
        // Total length mismatch (file truncated / trailing bytes).
        XCTAssertEqual(try validate(valid, against: dev, length: 159), OtaProtocol.statusErrSize)
        XCTAssertEqual(try validate(valid, against: dev, length: 161), OtaProtocol.statusErrSize)
    }

    func testHeaderParsesFieldsCorrectly() throws {
        let header = OtaTestSupport.makeHeader(
            hwId: 3, fwVersion: 10215, compSize: 148105, rawSize: 222020,
            rawCrc: 0x6381_11E0, compCrc: 0x10C5_B6EF
        )
        let hdr = try OtaHeader.parse(header)
        XCTAssertEqual(hdr.magic, OtaProtocol.hdrMagic)
        XCTAssertEqual(hdr.hdrVer, 1)
        XCTAssertEqual(hdr.hwId, 3)
        XCTAssertTrue(hdr.isSigned)
        XCTAssertEqual(hdr.fwVersion, 10215)
        XCTAssertEqual(hdr.rawSize, 222020)
        XCTAssertEqual(hdr.compSize, 148105)
        XCTAssertEqual(hdr.rawCrc32, 0x6381_11E0)
        XCTAssertEqual(hdr.compCrc32, 0x10C5_B6EF)
        XCTAssertEqual(hdr.expectedPackageSize, 64 + 148105 + 64)
    }

    func testHeaderParseRejectsShortFile() {
        XCTAssertThrowsError(try OtaHeader.parse(Data(repeating: 0, count: 10))) { error in
            let failure = error as? OtaFailure
            XCTAssertEqual(failure?.status, OtaFailure.localPackage)
            XCTAssertEqual(failure?.packageFatal, true)
        }
    }

    // MARK: - INFO

    func testInfoParseLayout() throws {
        var r = [UInt8](repeating: 0, count: 32)
        r[0] = 0x00
        r[1] = 0x01
        r[2] = 0x03
        r[3] = 0x01
        OtaTestSupport.putLE32(&r, 4, 10215)
        OtaTestSupport.putLE32(&r, 8, 10215)
        OtaTestSupport.putLE32(&r, 12, 159616)
        OtaTestSupport.putLE32(&r, 16, 245760)
        OtaTestSupport.putLE32(&r, 20, 512)
        r[24] = 2
        r[25] = 1
        r[26] = 2
        r[27] = 0
        OtaTestSupport.putLE32(&r, 28, 7)
        let info = try OtaInfo.parse(Data(r))
        XCTAssertEqual(info.status, 0)
        XCTAssertEqual(info.proto, 1)
        XCTAssertEqual(info.hwId, 3)
        XCTAssertTrue(info.uploadActive)
        XCTAssertEqual(info.installedVersion, 10215)
        XCTAssertEqual(info.rollbackFloor, 10215)
        XCTAssertEqual(info.maxCompSize, 159616)
        XCTAssertEqual(info.maxRawSize, 245760)
        XCTAssertEqual(info.received, 512)
        XCTAssertEqual(info.metaState, 2)
        XCTAssertEqual(info.metaFlags, 1)
        XCTAssertEqual(info.okState, 2)
        XCTAssertEqual(info.metaSeq, 7)
        XCTAssertTrue(info.isValidDevice)
    }

    func testInfoParseRejectsShortPayload() {
        XCTAssertThrowsError(try OtaInfo.parse(Data(repeating: 0, count: 16)))
    }

    func testStatusMessagesCoverAcceptanceErrorPaths() {
        XCTAssertTrue(OtaProtocol.statusMessage(Int(OtaProtocol.statusErrHdr)).contains("header"))
        XCTAssertTrue(OtaProtocol.statusMessage(Int(OtaProtocol.statusErrHW)).contains("Hardware"))
        XCTAssertTrue(OtaProtocol.statusMessage(Int(OtaProtocol.statusErrRollback)).contains("minimum"))
        XCTAssertTrue(OtaProtocol.statusMessage(Int(OtaProtocol.statusErrSig)).contains("signed"))
        XCTAssertTrue(OtaProtocol.statusMessage(Int(OtaProtocol.statusErrDenied)).contains("refused"))
        XCTAssertTrue(OtaProtocol.isPackageFatalStatus(Int(OtaProtocol.statusErrHdr)))
        XCTAssertTrue(OtaProtocol.isPackageFatalStatus(Int(OtaProtocol.statusErrHW)))
        XCTAssertTrue(OtaProtocol.isPackageFatalStatus(Int(OtaProtocol.statusErrRollback)))
        XCTAssertTrue(OtaProtocol.isPackageFatalStatus(Int(OtaProtocol.statusErrSig)))
        XCTAssertTrue(OtaProtocol.isRestartableStatus(Int(OtaProtocol.statusErrCRC)))
        XCTAssertFalse(OtaProtocol.isPackageFatalStatus(Int(OtaProtocol.statusErrOffset)))

        // Localization keys are non-empty for every acceptance status and reason.
        for status in [OtaProtocol.statusErrHdr, OtaProtocol.statusErrHW, OtaProtocol.statusErrRollback,
                       OtaProtocol.statusErrSig, OtaProtocol.statusErrDenied, OtaProtocol.statusErrCmd] {
            XCTAssertFalse(OtaText.statusKey(Int(status)).isEmpty)
        }
        for reason in [OtaFailureReason.notEncrypted, .disconnected, .mtuTooSmall, .writeFailed, .reconnectTimeout, .invalidPackage] {
            XCTAssertFalse(OtaText.reasonKey(reason).isEmpty)
        }
        XCTAssertTrue(OtaText.reasonKey(.notEncrypted).contains("666666"))
    }

    // MARK: - Real package header

    func testRealBenchPackageHeaderIsAccepted() throws {
        let path = ("~/projects/Openterface/Openterface_KM/output/openterface-km-firmware-keymod-plus-v10215.ota" as NSString)
            .expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("bench package not present at \(path)")
        }
        let pkg = try Data(contentsOf: URL(fileURLWithPath: path))
        let hdr = try OtaHeader.parse(pkg)
        XCTAssertEqual(hdr.hwId, 3)
        XCTAssertEqual(hdr.fwVersion, 10215)
        XCTAssertEqual(pkg.count, hdr.expectedPackageSize)
        XCTAssertEqual(hdr.validateLocal(), OtaProtocol.statusOK)
        let dev = info(floor: 10215, hwId: 3)
        XCTAssertEqual(hdr.validateAgainst(dev, packageLength: pkg.count), OtaProtocol.statusOK)
        // Header CRC must be identical to zlib.crc32 over the first 28 bytes.
        XCTAssertEqual(OtaCRC32.crc32(pkg, offset: 0, length: 28), hdr.hdrCrc32)
        // Payload CRC must match the header (firmware checks it at APPLY).
        XCTAssertEqual(OtaCRC32.crc32(pkg, offset: 64, length: Int(hdr.compSize)), hdr.compCrc32)
    }
}
