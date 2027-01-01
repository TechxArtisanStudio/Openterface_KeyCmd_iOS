// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation

/// Maps OTA protocol results to localization keys (the English sentence is
/// the key, matching the rest of the app's Localizable.strings). The UI looks
/// the returned key up through `LanguageManager.shared.localizedString(_:)`,
/// so a missing translation falls back to the English sentence.
enum OtaText {

    static let pairingHintKey = "Enter the pairing code 666666 in the iOS pairing prompt, or pair KeyMod in Settings > Bluetooth, then try again."

    static func phaseTitleKey(_ phase: OtaPhase) -> String {
        switch phase {
        case .query: return "Reading device information…"
        case .abortStale: return "Clearing stale upload session…"
        case .start: return "Starting firmware update…"
        case .data: return "Transferring firmware…"
        case .verify: return "Verifying transfer…"
        case .apply: return "Applying update…"
        case .reboot: return "Waiting for the device to restart…"
        case .done: return "Update complete"
        }
    }

    static func statusKey(_ status: Int) -> String {
        switch UInt8(truncatingIfNeeded: status) {
        case OtaProtocol.statusOK:
            return "Success"
        case OtaProtocol.statusErrState:
            return "Device state error: no active update session or commands were sent out of order. The transfer will restart."
        case OtaProtocol.statusErrParam:
            return "The device rejected the request as malformed. The update package parameters are not valid for this device."
        case OtaProtocol.statusErrHdr:
            return "Invalid update package: header magic, header version or header CRC32 check failed. Choose a valid KeyMod .ota package."
        case OtaProtocol.statusErrHW:
            return "Hardware mismatch: this update package is not built for this device."
        case OtaProtocol.statusErrRollback:
            return "Version too low: this package is older than the device's minimum allowed version (anti-rollback protection)."
        case OtaProtocol.statusErrSize:
            return "Update package size is out of range or the file is incomplete."
        case OtaProtocol.statusErrOffset:
            return "Data offset was out of sequence. The transfer will resume from the device's received position."
        case OtaProtocol.statusErrFlash:
            return "The device failed to erase or write its flash memory."
        case OtaProtocol.statusErrCRC:
            return "The package failed the device's CRC check. The transfer will restart."
        case OtaProtocol.statusErrSig:
            return "The update package is not signed, or its signature is invalid. The device kept the previous firmware."
        case OtaProtocol.statusErrStateMeta:
            return "The device failed to write the update state record. You can retry applying the update."
        case OtaProtocol.statusErrHash:
            return "Firmware verification failed in the bootloader (hash mismatch). The device kept the previous firmware."
        case OtaProtocol.statusErrDenied:
            return "The device refused the update request: this link is not allowed to update. Pair with the device PIN (not a guest share code), make sure the link is encrypted, and that the device is not in network-bridge mode."
        case OtaProtocol.statusErrCmd:
            return "This device firmware does not support the OTA command."
        case OtaProtocol.statusErrExpectedVersion:
            return "This update package does not match the selected release version. Download the firmware again."
        default:
            return "The device reported an unknown error."
        }
    }

    static func reasonKey(_ reason: OtaFailureReason) -> String {
        switch reason {
        case .notEncrypted:
            return "The Bluetooth link is not paired or not encrypted. Enter the pairing code 666666 in the iOS pairing prompt (or pair KeyMod in Settings > Bluetooth), then try again."
        case .disconnected:
            return "The Bluetooth connection was lost. Keep the device nearby and try again."
        case .mtuTooSmall:
            return "The Bluetooth packet size is too small for OTA frames. Reconnect the device and try again."
        case .writeFailed:
            return "Failed to write to the device over Bluetooth."
        case .reconnectTimeout:
            return "Timed out waiting for the device to reconnect after restarting."
        case .noDevice:
            return "No KeyMod device is connected. Connect to the device first."
        case .invalidPackage:
            return "The selected file is not a valid KeyMod update package."
        }
    }

    /// Localization key for a failure: transport reasons first, then protocol
    /// status codes, then the local timeout/cancel/package codes.
    static func failureKey(_ failure: OtaFailure) -> String {
        if let reason = failure.reason {
            return reasonKey(reason)
        }
        switch failure.status {
        case OtaFailure.localTimeout:
            return "Timed out waiting for the device to respond. Keep the device nearby and try again."
        case OtaFailure.localCancelled:
            return "Update cancelled."
        case OtaFailure.localPackage:
            return "The selected file is not a valid KeyMod update package."
        case OtaFailure.localTransport:
            return "Bluetooth transfer failed. Check that the device is nearby, paired and still powered on, then try again."
        case OtaFailure.statusNone:
            return "The update failed for an unknown reason."
        default:
            return statusKey(failure.status)
        }
    }

    /// Localization key for a pre-flight header problem.
    static func headerProblemKey(_ code: UInt8) -> String {
        switch code {
        case OtaProtocol.statusErrHdr:
            return "Invalid update package: header magic, header version or header CRC32 check failed. Choose a valid KeyMod .ota package."
        case OtaProtocol.statusErrSig:
            return "This update package is not signed. Only signed KeyMod packages can be installed."
        case OtaProtocol.statusErrSize:
            return "Update package size is invalid or the file length does not match its header."
        case OtaProtocol.statusErrParam:
            return "The update package header is invalid for this device protocol."
        case OtaProtocol.statusErrHW:
            return "Hardware mismatch: this update package is not built for this device."
        case OtaProtocol.statusErrRollback:
            return "Version too low: this package is older than the device's minimum allowed version (anti-rollback protection)."
        case OtaProtocol.statusErrExpectedVersion:
            return "This update package does not match the selected release version. Download the firmware again."
        default:
            return statusKey(Int(code))
        }
    }

    // MARK: - GitHub Releases source

    static func releaseErrorKey(_ error: ReleasesError) -> String {
        switch error {
        case .rateLimited:
            return "GitHub API rate limit reached. Please try again later."
        case .http:
            return "Could not load firmware releases from GitHub."
        case .network:
            return "Could not reach GitHub. Check your internet connection and try again."
        case .decoding:
            return "Could not read the firmware release list from GitHub."
        }
    }

    static func downloadErrorKey(_ error: FirmwareDownloadError) -> String {
        switch error {
        case .cancelled:
            return "Download cancelled."
        case .http:
            return "Could not download the firmware package from GitHub."
        case .sizeMismatch:
            return "The downloaded package size does not match the release asset. Check your connection and try again."
        case .digestMismatch:
            return "The downloaded package failed its integrity check. Check your connection and try again."
        case .network:
            return "Could not download the firmware package. Check your internet connection and try again."
        }
    }

    /// Localization key explaining why a release entry cannot be installed,
    /// or nil when it is available.
    static func releaseStatusKey(_ entry: ReleaseEntry) -> String? {
        if !entry.hasPackage {
            return "This release has no .ota package for this device."
        }
        switch entry.status {
        case .available:
            return nil
        case .upToDate(let installed):
            return installed == entry.otaVersion
                ? "This version is already installed."
                : "Not newer than the installed version."
        case .belowFloor:
            return "Below the device's rollback floor. The device would reject this package."
        }
    }
}
