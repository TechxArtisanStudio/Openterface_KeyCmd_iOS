// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation

/// Session phases reported to the UI.
enum OtaPhase: String {
    case query
    case abortStale = "abort_stale"
    case start
    case data
    case verify
    case apply
    case reboot
    case done
}

/// Progress / state callbacks from `OtaSession`. All callbacks fire on the
/// thread that called `upload`.
struct OtaSessionListener {
    var onPhase: ((OtaPhase, String) -> Void)?
    var onInfo: ((OtaInfo) -> Void)?
    /// sent bytes, total bytes, elapsed milliseconds since the session started.
    var onProgress: ((Int, Int, Int) -> Void)?

    init(
        onPhase: ((OtaPhase, String) -> Void)? = nil,
        onInfo: ((OtaInfo) -> Void)? = nil,
        onProgress: ((Int, Int, Int) -> Void)? = nil
    ) {
        self.onPhase = onPhase
        self.onInfo = onInfo
        self.onProgress = onProgress
    }
}

struct OtaSessionResult {
    let info: OtaInfo
    let startedAtMs: Int64
    let finishedAtMs: Int64
}

/// Blocking sleep abstraction so tests can run without wall-clock delays.
protocol OtaSleeper {
    func sleep(ms: Int) throws
}

struct ThreadOtaSleeper: OtaSleeper {
    func sleep(ms: Int) throws {
        guard ms > 0 else { return }
        Thread.sleep(forTimeInterval: Double(ms) / 1000.0)
        if Thread.current.isCancelled {
            throw OtaFailure(status: OtaFailure.localCancelled, message: "Update cancelled")
        }
    }
}

/// Host-side OTA state machine: INFO -> precheck -> [ABORT] -> START ->
/// DATA (whole package verbatim) -> INFO confirm/fence -> APPLY -> wait for the
/// device to reset and re-enter -> INFO accept (installed_version == package
/// fw_version and META state OK).
///
/// Transfer details are delegated to `OtaTransport`; this class has no
/// CoreBluetooth or UIKit dependencies and is covered by unit tests.
final class OtaSession {

    private let transport: OtaTransport
    private let listener: OtaSessionListener?
    private let cancel: (() -> Bool)?
    private let sleeper: OtaSleeper

    // MARK: - Tunables (overridable in tests)

    var infoTimeoutMs = 3000
    var startTimeoutMs = 4000
    var dataTimeoutMs = 3000
    var applyTimeoutMs = 5000
    var fenceTimeoutMs = 6000
    var rebootDelayMs = 1000
    var rebootTimeoutMs = 60000
    var pollIntervalMs = 300
    var maxRestarts = 2
    var dataFrameTimeoutRetries = 5

    init(
        transport: OtaTransport,
        listener: OtaSessionListener? = nil,
        cancel: (() -> Bool)? = nil,
        sleeper: OtaSleeper = ThreadOtaSleeper()
    ) {
        self.transport = transport
        self.listener = listener
        self.cancel = cancel
        self.sleeper = sleeper
    }

    // MARK: - Public API

    func queryInfo() throws -> OtaInfo {
        try queryInfo(timeoutMs: infoTimeoutMs)
    }

    func queryInfo(timeoutMs: Int) throws -> OtaInfo {
        let reply = try transport.transact(cmd: OtaProtocol.cmdInfo, payload: Data(), timeoutMs: timeoutMs)
        let info = try OtaInfo.parse(reply.payload)
        if info.status != OtaProtocol.statusOK {
            throw OtaFailure.forStatus(info.status, prefix: "Failed to read device info")
        }
        listener?.onInfo?(info)
        return info
    }

    /// Run a full update. `initialInfo` may be supplied when the caller
    /// already queried INFO (e.g. for the pre-flight UI); otherwise it is queried.
    func upload(pkg: Data, initialInfo: OtaInfo? = nil) throws -> OtaSessionResult {
        let started = OtaSession.nowMs()
        guard !pkg.isEmpty else {
            throw OtaFailure(
                status: OtaFailure.localPackage,
                message: "No update package selected",
                reason: .invalidPackage,
                packageFatal: true
            )
        }
        let hdr = try OtaHeader.parse(pkg)

        phase(.query, "Reading device info…")
        var info = try initialInfo ?? queryInfo()
        if info.status != OtaProtocol.statusOK {
            throw OtaFailure.forStatus(info.status, prefix: "Failed to read device info")
        }
        if !info.isValidDevice {
            throw OtaFailure(
                status: Int(OtaProtocol.statusErrParam),
                message: "Device INFO reply does not match the OTA protocol (proto=\(info.proto), hw_id=\(info.hwId)); the firmware may not support OTA"
            )
        }

        // Pre-flight. Any failure here aborts the upload before transmission.
        let check = hdr.validateAgainst(info, packageLength: pkg.count)
        if check != OtaProtocol.statusOK {
            throw OtaFailure(
                status: Int(check),
                message: hdr.describeProblem(check),
                packageFatal: true
            )
        }

        var restarts = 0
        while true {
            try checkCancelled()
            do {
                if info.uploadActive {
                    phase(.abortStale, "Clearing a stale upload session on the device…")
                    try abortSession()
                    info = try queryInfo()
                }

                phase(.start, "Sending update header (new version v\(hdr.fwVersion))…")
                try startSession(hdr)
                try checkCancelled()

                phase(.data, "Transferring update package…")
                try transferAndConfirm(pkg, hdr: hdr, startOffset: 0, started: started)
                try checkCancelled()

                phase(.apply, "Transfer complete, verifying and applying the update…")
                try applyAndWait(hdr, started: started)
                try checkCancelled()

                phase(.reboot, "Device is restarting and verifying the firmware…")
                let finalInfo = try waitForNewFirmware(expectedVersion: hdr.fwVersion)
                let finished = OtaSession.nowMs()
                phase(.done, "Update successful: device is now running v\(finalInfo.installedVersion)")
                return OtaSessionResult(info: finalInfo, startedAtMs: started, finishedAtMs: finished)
            } catch let failure as OtaFailure {
                if failure.status == OtaFailure.localCancelled {
                    if transport.isConnected {
                        _ = try? transport.transact(cmd: OtaProtocol.cmdAbort, payload: Data(), timeoutMs: 1000)
                    }
                    throw failure
                }
                let restartable = OtaProtocol.isRestartableStatus(failure.status)
                    || failure.status == OtaFailure.localTransport
                if restartable && restarts < maxRestarts {
                    restarts += 1
                    // Best effort: drop the session, query INFO again and retry.
                    try? abortSession()
                    var nextInfo: OtaInfo?
                    do {
                        nextInfo = try queryInfo()
                    } catch {
                        nextInfo = nil
                    }
                    guard let nextInfo else { throw failure }
                    info = nextInfo
                    continue
                }
                throw failure
            }
        }
    }

    // MARK: - Internals

    static func nowMs() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }

    private func checkCancelled() throws {
        if cancel?() == true {
            throw OtaFailure(status: OtaFailure.localCancelled, message: "Update cancelled")
        }
    }

    private func phase(_ phase: OtaPhase, _ message: String) {
        listener?.onPhase?(phase, message)
    }

    private func reportProgress(_ sent: Int, _ total: Int, _ started: Int64) {
        listener?.onProgress?(sent, total, Int(OtaSession.nowMs() - started))
    }

    private func abortSession() throws {
        let reply = try transport.transact(cmd: OtaProtocol.cmdAbort, payload: Data(), timeoutMs: infoTimeoutMs)
        if !reply.ok {
            throw OtaFailure.forStatus(reply.status, prefix: "ABORT failed")
        }
    }

    private func startSession(_ hdr: OtaHeader) throws {
        var last: OtaFailure?
        // START is not idempotent (a second START during an active session is
        // ERR_STATE), so on a lost reply check INFO before re-sending.
        for _ in 0..<3 {
            do {
                let reply = try transport.transact(cmd: OtaProtocol.cmdStart, payload: hdr.raw, timeoutMs: startTimeoutMs)
                if reply.status != OtaProtocol.statusOK {
                    throw OtaFailure.forStatus(reply.status, prefix: "START rejected by device")
                }
                return
            } catch let failure as OtaFailure {
                last = failure
                if !failure.isTimeout && failure.status != OtaFailure.localTransport {
                    throw failure
                }
                if let now = try? queryInfo(timeoutMs: 2000), now.uploadActive {
                    return // the lost START actually opened the session
                }
            }
        }
        throw last ?? OtaFailure(status: OtaFailure.localTimeout, message: "START got no reply")
    }

    /// Send DATA from `startOffset` to the end and confirm via INFO that the
    /// device received exactly the package length (resuming from the device's
    /// reported received count if a fence shows a shortfall).
    private func transferAndConfirm(_ pkg: Data, hdr: OtaHeader, startOffset: Int, started: Int64) throws {
        let total = pkg.count
        var offset = startOffset
        var fenceFailures = 0
        var stalledFences = 0

        while true {
            try checkCancelled()
            if transport.supportsUnackedData {
                let before = offset
                offset = try streamData(pkg, total: total, offset: offset, started: started)
                let sentThisRound = offset - before
                // Fence: a reliable (with-response) INFO. ATT requests are
                // processed in order by the device, so its reply means every
                // preceding write-without-response was consumed.
                let fenced = try fenceInfo()
                let received = Int(fenced.received)
                if received == total {
                    reportProgress(total, total, started)
                    return
                }
                if received > total {
                    throw OtaFailure(
                        status: Int(OtaProtocol.statusErrSize),
                        message: "Device reports \(received) bytes received, more than the package size \(total)"
                    )
                }
                if received == offset {
                    stalledFences += 1
                    if sentThisRound == 0 || stalledFences > 4 {
                        throw OtaFailure(
                            status: OtaFailure.localTransport,
                            message: "BLE transfer stalled: device received \(received)/\(total) bytes"
                        )
                    }
                } else {
                    stalledFences = 0
                }
                offset = received
                if offset < total {
                    phase(.data, "Device received \(offset)/\(total) bytes, resuming…")
                    reportProgress(offset, total, started)
                }
            } else {
                offset = try transferUsb(pkg, total: total, offset: offset, started: started)
                // Reliable INFO confirmation after all DATA frames.
                let confirmed = try fenceInfo()
                let received = Int(confirmed.received)
                if received == total {
                    reportProgress(total, total, started)
                    return
                }
                if received > total {
                    throw OtaFailure(
                        status: Int(OtaProtocol.statusErrSize),
                        message: "Device reports \(received) bytes received, more than the package size \(total)"
                    )
                }
                if received <= offset {
                    fenceFailures += 1
                    if fenceFailures > 4 {
                        throw OtaFailure(
                            status: Int(OtaProtocol.statusErrSize),
                            message: "Data confirmation failed: device received only \(received)/\(total) bytes"
                        )
                    }
                }
                offset = received
                phase(.data, "Device received \(offset)/\(total) bytes, resuming…")
                reportProgress(offset, total, started)
            }
        }
    }

    private func fenceInfo() throws -> OtaInfo {
        var last: OtaFailure?
        for _ in 0..<3 {
            do {
                return try queryInfo(timeoutMs: fenceTimeoutMs)
            } catch let failure as OtaFailure {
                if failure.isCancelled { throw failure }
                last = failure
            }
        }
        throw last ?? OtaFailure(status: OtaFailure.localTimeout, message: "INFO fence got no reply")
    }

    /// USB-style transport: one frame at a time, each waiting for its ACK.
    /// Returns total when done.
    private func transferUsb(_ pkg: Data, total: Int, offset startOffset: Int, started: Int64) throws -> Int {
        var offset = startOffset
        var consecutiveTimeouts = 0
        while offset < total {
            try checkCancelled()
            let n = min(OtaProtocol.dataMax, total - offset)
            let payload = OtaProtocol.buildDataPayload(offset: offset, pkg: pkg, pkgOffset: offset, len: n)
            let reply: OtaReply
            do {
                reply = try transport.transact(cmd: OtaProtocol.cmdData, payload: payload, timeoutMs: dataTimeoutMs)
            } catch let failure as OtaFailure where failure.isTimeout && consecutiveTimeouts < dataFrameTimeoutRetries {
                consecutiveTimeouts += 1
                // Ambiguous: resend the same offset. If the device already
                // applied it, it answers ERR_OFFSET with received == offset+n.
                continue
            }
            consecutiveTimeouts = 0
            let st = reply.status
            let received: Int? = reply.payload.count >= OtaProtocol.dataReplyLen ? Int(reply.le32(1)) : nil

            if (st == OtaProtocol.statusOK || st == OtaProtocol.statusErrOffset),
               let received, received == offset + n {
                offset += n
                reportProgress(offset, total, started)
                continue
            }
            if st == OtaProtocol.statusErrOffset, let received, received < offset {
                // Device expects an earlier offset: rewind and resend from there.
                offset = received
                phase(.data, "Device asks to resume from byte \(offset)")
                reportProgress(offset, total, started)
                continue
            }
            if st == OtaProtocol.statusErrOffset, let received, received > offset + n, received <= total {
                // The device already has more than we thought.
                offset = received
                reportProgress(offset, total, started)
                continue
            }
            if st == OtaProtocol.statusOK, let received, received > offset, received <= total {
                offset = received
                reportProgress(offset, total, started)
                continue
            }
            if st == OtaProtocol.statusErrCRC || st == OtaProtocol.statusErrSize
                || st == OtaProtocol.statusErrState || st == OtaProtocol.statusErrFlash {
                throw OtaFailure.forStatus(st, prefix: "DATA transfer failed (offset=\(offset))")
            }
            throw OtaFailure.forStatus(
                st,
                prefix: "DATA rejected by device (offset=\(offset), device received=\(received.map(String.init) ?? "?"))"
            )
        }
        return total
    }

    /// BLE: write-without-response DATA frames as fast as the transport's
    /// write-callback back-pressure allows. Returns the offset reached when
    /// the stream ended or a write failed (the caller fences with INFO).
    private func streamData(_ pkg: Data, total: Int, offset startOffset: Int, started: Int64) throws -> Int {
        var offset = startOffset
        while offset < total {
            try checkCancelled()
            let n = min(OtaProtocol.dataMax, total - offset)
            let payload = OtaProtocol.buildDataPayload(offset: offset, pkg: pkg, pkgOffset: offset, len: n)
            do {
                try transport.sendDataFrame(payload: payload, timeoutMs: dataTimeoutMs)
            } catch let failure as OtaFailure {
                if failure.isCancelled { throw failure }
                // Stop streaming and let the INFO fence reveal what the device
                // actually received; the next round resumes from there.
                return offset
            }
            offset += n
            reportProgress(offset, total, started)
        }
        return total
    }

    private func applyAndWait(_ hdr: OtaHeader, started: Int64) throws {
        var accepted = false
        var last: OtaFailure?
        for _ in 0..<4 {
            try checkCancelled()
            do {
                let reply = try transport.transact(cmd: OtaProtocol.cmdApply, payload: Data(), timeoutMs: applyTimeoutMs)
                let st = reply.status
                if st == OtaProtocol.statusOK {
                    accepted = true
                    break
                }
                if st == OtaProtocol.statusErrStateMeta {
                    // Session stays active: retry APPLY.
                    last = OtaFailure.forStatus(st, prefix: "APPLY failed")
                    try? sleeper.sleep(ms: 200)
                    continue
                }
                throw OtaFailure.forStatus(st, prefix: "APPLY rejected by device")
            } catch let failure as OtaFailure {
                if failure.isCancelled { throw failure }
                if failure.isTimeout || failure.status == OtaFailure.localTransport {
                    // The reply can be lost when the device resets right away.
                    accepted = true
                    break
                }
                throw failure
            }
        }
        if !accepted {
            throw last ?? OtaFailure(status: OtaFailure.localTimeout, message: "APPLY got no reply")
        }
        transport.onApplyAccepted()
    }

    private func waitForNewFirmware(expectedVersion: UInt32) throws -> OtaInfo {
        do {
            try sleeper.sleep(ms: rebootDelayMs)
        } catch let failure as OtaFailure {
            throw failure
        } catch {
            throw OtaFailure(status: OtaFailure.localCancelled, message: "Update cancelled")
        }
        let deadline = OtaSession.nowMs() + Int64(rebootTimeoutMs)
        var lastInfo: OtaInfo?
        var lastError: String?
        var sawPending = false

        while OtaSession.nowMs() < deadline {
            try checkCancelled()
            do {
                let remaining = Int(deadline - OtaSession.nowMs())
                if remaining <= 0 { break }
                let ready: Bool
                if transport.isConnected {
                    ready = true
                } else {
                    ready = try transport.reconnect(timeoutMs: min(10000, remaining))
                }
                if ready {
                    let info = try queryInfo(timeoutMs: 2000)
                    lastInfo = info
                    if info.metaState == OtaProtocol.metaPending {
                        sawPending = true
                    }
                    if info.metaState == OtaProtocol.metaFail {
                        throw OtaFailure(
                            status: Int(OtaProtocol.statusErrSig),
                            message: "Device failed to verify the update package (signature/hash/CRC verification failed); rolled back to the previous firmware (now running v\(info.installedVersion), META=\(info.metaSummary))"
                        )
                    }
                    if info.installedVersion == expectedVersion && info.metaState == OtaProtocol.metaOK {
                        return info
                    }
                    lastError = "Device still reports installed_version=\(info.installedVersion), META=\(info.metaSummary)"
                }
            } catch let failure as OtaFailure {
                if failure.status == Int(OtaProtocol.statusErrSig),
                   failure.message.contains("rolled back") {
                    throw failure
                }
                lastError = failure.message
                if failure.isTimeout || failure.status == OtaFailure.localTransport {
                    // The link may be a stale handle to the pre-reset device.
                    transport.onApplyAccepted()
                }
            }
            do {
                try sleeper.sleep(ms: pollIntervalMs)
            } catch let failure as OtaFailure {
                throw failure
            } catch {
                throw OtaFailure(status: OtaFailure.localCancelled, message: "Update cancelled")
            }
        }
        let detail: String
        if let lastInfo {
            detail = "last state: installed_version=\(lastInfo.installedVersion), META=\(lastInfo.metaSummary)"
        } else {
            detail = "last error: \(lastError ?? "device did not reconnect")"
        }
        throw OtaFailure(
            status: OtaFailure.localTimeout,
            message: "Timed out waiting for the device to restart and run the new firmware (\(rebootTimeoutMs / 1000) s)"
                + (sawPending ? "; the device was in the PENDING verification phase" : "")
                + "; " + detail
        )
    }
}
