// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation

/// One OTA reply: payload of the CH9329 reply frame (payload[0] is the status).
struct OtaReply: Equatable {
    let cmd: UInt8
    let payload: Data

    init(cmd: UInt8, payload: Data = Data()) {
        self.cmd = cmd
        self.payload = payload
    }

    var status: UInt8 {
        payload.first ?? OtaProtocol.statusUnknown
    }

    var statusCode: Int { Int(status) }

    var ok: Bool { status == OtaProtocol.statusOK }

    func u8(_ index: Int) -> UInt8 {
        let bytes = [UInt8](payload)
        return index < bytes.count ? bytes[index] : 0
    }

    func le32(_ index: Int) -> UInt32 {
        OtaProtocol.le32(payload, index)
    }
}

/// CRC32 (IEEE 802.3, same as zlib.crc32) used for the package header check.
enum OtaCRC32 {
    private static let table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            table[i] = c
        }
        return table
    }()

    /// Raw running CRC state (not inverted); start with 0xFFFF_FFFF and XOR
    /// the result with 0xFFFF_FFFF when done. Exposed for streaming models.
    static func crc32Raw(_ crc: UInt32, bytes: [UInt8]) -> UInt32 {
        var c = crc
        for b in bytes {
            c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8)
        }
        return c
    }

    static func crc32(_ data: Data, offset: Int = 0, length: Int? = nil) -> UInt32 {
        let bytes = [UInt8](data)
        let end = min(bytes.count, offset + (length ?? (bytes.count - offset)))
        var crc: UInt32 = 0xFFFF_FFFF
        var i = max(0, offset)
        while i < end {
            crc = table[Int((crc ^ UInt32(bytes[i])) & 0xFF)] ^ (crc >> 8)
            i += 1
        }
        return crc ^ 0xFFFF_FFFF
    }
}

/// 64-byte signed OTA package header:
///   [ 64B header ][ comp_size bytes raw DEFLATE ][ 64B Ed25519 signature ]
///
/// The app never verifies the signature or inflates the payload: it only reads
/// the header for pre-flight checks and streams the package bytes untouched.
struct OtaHeader {
    let magic: UInt32
    let hdrVer: UInt8
    let hwId: UInt8
    let flags: UInt16
    let fwVersion: UInt32
    let rawSize: UInt32
    let compSize: UInt32
    let rawCrc32: UInt32
    let compCrc32: UInt32
    let hdrCrc32: UInt32
    let payloadHash: Data
    /// The exact 64 header bytes, sent verbatim in START.
    let raw: Data

    static func parse(_ pkg: Data) throws -> OtaHeader {
        guard pkg.count >= OtaProtocol.hdrSize else {
            throw OtaFailure(
                status: OtaFailure.localPackage,
                message: "File is too small to be a valid update package (less than the 64-byte header)",
                reason: .invalidPackage,
                packageFatal: true
            )
        }
        let bytes = [UInt8](pkg.prefix(OtaProtocol.hdrSize))
        let magic = OtaProtocol.le32(bytes, 0)
        let hdrVer = bytes[4]
        let hwId = bytes[5]
        let flags = UInt16(bytes[6]) | (UInt16(bytes[7]) << 8)
        let fwVersion = OtaProtocol.le32(bytes, 8)
        let rawSize = OtaProtocol.le32(bytes, 12)
        let compSize = OtaProtocol.le32(bytes, 16)
        let rawCrc = OtaProtocol.le32(bytes, 20)
        let compCrc = OtaProtocol.le32(bytes, 24)
        let hdrCrc = OtaProtocol.le32(bytes, 28)
        let hash = Data(bytes[32..<64])
        return OtaHeader(
            magic: magic,
            hdrVer: hdrVer,
            hwId: hwId,
            flags: flags,
            fwVersion: fwVersion,
            rawSize: rawSize,
            compSize: compSize,
            rawCrc32: rawCrc,
            compCrc32: compCrc,
            hdrCrc32: hdrCrc,
            payloadHash: hash,
            raw: Data(bytes)
        )
    }

    var isSigned: Bool {
        (flags & OtaProtocol.hdrFlagSigned) != 0
    }

    var expectedPackageSize: Int {
        OtaProtocol.hdrSize + Int(compSize) + OtaProtocol.sigSize
    }

    /// Same checks (and same order) as the firmware's ota_header_validate()
    /// plus the host-side total-length check. Returns STATUS_OK or a status code.
    func validateLocal() -> UInt8 {
        if magic != OtaProtocol.hdrMagic || hdrVer != OtaProtocol.headerVersion {
            return OtaProtocol.statusErrHdr
        }
        let crc = OtaCRC32.crc32(raw, offset: 0, length: 28)
        if crc != hdrCrc32 {
            return OtaProtocol.statusErrHdr
        }
        if !isSigned {
            return OtaProtocol.statusErrSig
        }
        if compSize == 0 || compSize > UInt32(OtaProtocol.maxCompSize) {
            return OtaProtocol.statusErrSize
        }
        if rawSize == 0 || rawSize > UInt32(OtaProtocol.appSize) {
            return OtaProtocol.statusErrSize
        }
        if compSize > rawSize {
            return OtaProtocol.statusErrSize
        }
        if fwVersion == 0 {
            return OtaProtocol.statusErrParam
        }
        return OtaProtocol.statusOK
    }

    /// Full pre-flight check of a package against a live device INFO reply.
    /// Returns STATUS_OK or the first failing status code.
    ///
    /// When `expectedVersion` is provided (a package downloaded from a GitHub
    /// release whose tag maps to that OTA version), the header's `fw_version`
    /// must match it exactly; otherwise the asset does not belong to the tag.
    func validateAgainst(_ info: OtaInfo?, packageLength: Int, expectedVersion: UInt32? = nil) -> UInt8 {
        let local = validateLocal()
        if local != OtaProtocol.statusOK {
            return local
        }
        if packageLength != expectedPackageSize {
            return OtaProtocol.statusErrSize
        }
        if let expectedVersion, fwVersion != expectedVersion {
            return OtaProtocol.statusErrExpectedVersion
        }
        if let info {
            if info.proto != OtaProtocol.protoVersion {
                return OtaProtocol.statusErrParam
            }
            if info.hwId != hwId {
                return OtaProtocol.statusErrHW
            }
            if info.maxCompSize > 0 && compSize > info.maxCompSize {
                return OtaProtocol.statusErrSize
            }
            if info.maxRawSize > 0 && rawSize > info.maxRawSize {
                return OtaProtocol.statusErrSize
            }
            if fwVersion < info.rollbackFloor {
                return OtaProtocol.statusErrRollback
            }
        }
        return OtaProtocol.statusOK
    }

    /// English description for a failed pre-flight code (the UI localizes by
    /// status code and header fields).
    func describeProblem(_ code: UInt8) -> String {
        switch code {
        case OtaProtocol.statusErrHdr:
            return "Invalid package header: magic / header version / header CRC32 check failed"
        case OtaProtocol.statusErrSig:
            return "Package is not signed (signed flag not set in header flags)"
        case OtaProtocol.statusErrSize:
            if compSize == 0 || compSize > UInt32(OtaProtocol.maxCompSize)
                || rawSize == 0 || rawSize > UInt32(OtaProtocol.appSize) || compSize > rawSize {
                return "Package size out of range: comp_size=\(compSize) raw_size=\(rawSize)"
            }
            return "Package file length mismatch: actual length does not match header comp_size (expected 64 + comp_size + 64)"
        case OtaProtocol.statusErrParam:
            return "Invalid header fields (fw_version is 0 or protocol version unsupported)"
        case OtaProtocol.statusErrHW:
            return "Hardware mismatch: package hw_id=\(hwId), device hw_id differs"
        case OtaProtocol.statusErrExpectedVersion:
            return "Package version mismatch: header fw_version=\(fwVersion) does not match the version of the selected release tag"
        case OtaProtocol.statusErrRollback:
            return "Version too low: package fw_version=\(fwVersion) is below the device rollback floor"
        default:
            return OtaProtocol.statusMessage(Int(code))
        }
    }
}
