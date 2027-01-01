// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation

/// Extra hint for transport-level failures, used by the UI to pick a
/// localized explanation (pairing prompt, MTU, disconnect, ...).
enum OtaFailureReason: String {
    case notEncrypted
    case disconnected
    case mtuTooSmall
    case writeFailed
    case reconnectTimeout
    case noDevice
    case invalidPackage
}

/// OTA failure. `status` is a protocol status code (0x00..0xFF), or one of the
/// negative LOCAL_* codes for transport/timeout failures detected locally.
struct OtaFailure: Error, LocalizedError, Equatable {
    static let statusNone = -1
    static let localTimeout = -2
    static let localTransport = -3
    static let localCancelled = -4
    static let localPackage = -5

    let status: Int
    let message: String
    let packageFatal: Bool
    let reason: OtaFailureReason?

    init(status: Int, message: String, reason: OtaFailureReason? = nil, packageFatal: Bool? = nil) {
        self.status = status
        self.message = message
        self.reason = reason
        if let packageFatal {
            self.packageFatal = packageFatal
        } else {
            let isPackageFatalStatus = status >= 0 && OtaProtocol.isPackageFatalStatus(status)
            self.packageFatal = isPackageFatalStatus || status == Self.localPackage
        }
    }

    static func forStatus(_ status: UInt8, prefix: String? = nil) -> OtaFailure {
        let code = Int(status)
        var msg = "\(OtaProtocol.statusMessage(code)) [\(OtaProtocol.statusName(code))]"
        if let prefix, !prefix.isEmpty {
            msg = "\(prefix): \(msg)"
        }
        return OtaFailure(status: code, message: msg)
    }

    var isTimeout: Bool { status == Self.localTimeout }
    var isCancelled: Bool { status == Self.localCancelled }
    var isTransport: Bool { status == Self.localTransport }

    var errorDescription: String? { message }
}
