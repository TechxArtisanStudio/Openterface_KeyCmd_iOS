// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation

/// Parsed OTA_INFO reply (32 bytes).
struct OtaInfo: Equatable {
    let status: UInt8
    let proto: UInt8
    let hwId: UInt8
    let uploadActive: Bool
    let installedVersion: UInt32
    let rollbackFloor: UInt32
    let maxCompSize: UInt32
    let maxRawSize: UInt32
    let received: UInt32
    let metaState: UInt8
    let metaFlags: UInt8
    let okState: UInt8
    let metaSeq: UInt32

    static func parse(_ payload: Data) throws -> OtaInfo {
        let bytes = [UInt8](payload)
        guard bytes.count >= OtaProtocol.infoReplyLen else {
            throw OtaFailure(
                status: Int(OtaProtocol.statusErrParam),
                message: "INFO reply too short (\(bytes.count) bytes)"
            )
        }
        return OtaInfo(
            status: bytes[0],
            proto: bytes[1],
            hwId: bytes[2],
            uploadActive: (bytes[3] & 0x01) != 0,
            installedVersion: OtaProtocol.le32(bytes, 4),
            rollbackFloor: OtaProtocol.le32(bytes, 8),
            maxCompSize: OtaProtocol.le32(bytes, 12),
            maxRawSize: OtaProtocol.le32(bytes, 16),
            received: OtaProtocol.le32(bytes, 20),
            metaState: bytes[24],
            metaFlags: bytes[25],
            okState: bytes[26],
            metaSeq: OtaProtocol.le32(bytes, 28)
        )
    }

    var isValidDevice: Bool {
        status == OtaProtocol.statusOK
            && proto == OtaProtocol.protoVersion
            && (1...3).contains(hwId)
    }

    var metaSummary: String {
        "\(OtaProtocol.metaStateName(metaState)) (flags=0x\(String(format: "%02X", metaFlags)), seq=\(metaSeq))"
    }
}
