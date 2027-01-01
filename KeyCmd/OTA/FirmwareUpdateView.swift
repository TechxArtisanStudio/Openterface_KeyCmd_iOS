// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import SwiftUI
import UniformTypeIdentifiers

/// Thread-safe cancel flag shared between the UI and the OTA worker thread.
final class OtaCancelFlag {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func reset() {
        lock.lock()
        cancelled = false
        lock.unlock()
    }
}

/// Drives the firmware update page: INFO probe, package pre-flight, upload
/// progress, reboot wait and the final verdict. All OTA work runs on a
/// background queue through `OtaSession` + `BleOtaTransport`; published state
/// is updated on the main queue.
final class FirmwareUpdateModel: ObservableObject {

    enum State: Equatable {
        case querying
        case ready
        case packageSelected
        case updating
        case waitingForReboot
        case success(UInt32)
        case failed(message: String, detail: String?, retryable: Bool)
        case cancelled
    }

    @Published var state: State = .querying
    @Published var info: OtaInfo?
    @Published var deviceName: String?
    @Published var packageName: String?
    @Published var packageData: Data?
    @Published var packageHeader: OtaHeader?
    @Published var preflightOK = false
    @Published var preflightMessageKey: String?
    @Published var preflightDetail: String?
    @Published var phase: OtaPhase = .query
    @Published var sentBytes = 0
    @Published var totalBytes = 0
    @Published var elapsedMs = 0
    @Published var isCancelling = false

    private let cancelFlag = OtaCancelFlag()
    private let workQueue = DispatchQueue(label: "com.keycmd.ota.session", qos: .userInitiated)

    var isBusy: Bool {
        switch state {
        case .querying, .updating, .waitingForReboot: return true
        default: return false
        }
    }

    var isUpdating: Bool {
        switch state {
        case .updating, .waitingForReboot: return true
        default: return false
        }
    }

    // MARK: - INFO probe

    func loadInfo(bleManager: BLEManager) {
        guard !isBusy else { return }
        state = .querying
        let name = bleManager.lastConnectedDeviceName ?? "KeyMod"
        workQueue.async { [weak self] in
            guard let self else { return }
            let transport = BleOtaTransport(bleManager: bleManager, deviceName: name)
            do {
                try transport.activate()
                defer { transport.close() }
                let session = OtaSession(transport: transport)
                let info = try session.queryInfo()
                DispatchQueue.main.async {
                    self.info = info
                    self.deviceName = name
                    self.state = self.packageData != nil ? .packageSelected : .ready
                }
            } catch {
                DispatchQueue.main.async {
                    let failure = error as? OtaFailure
                    let key = failure.map { OtaText.failureKey($0) }
                        ?? "Bluetooth transfer failed. Check that the device is nearby, paired and still powered on, then try again."
                    self.state = .failed(message: key, detail: failure?.message, retryable: true)
                }
            }
        }
    }

    // MARK: - Package selection / pre-flight

    func loadPackage(url: URL, bleManager: BLEManager) {
        guard !isBusy else { return }
        let name = url.lastPathComponent
        workQueue.async { [weak self] in
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.applyPackage(name: name, data: data)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.packageData = nil
                    self.packageHeader = nil
                    self.packageName = nil
                    self.preflightOK = false
                    self.state = .failed(
                        message: "The selected file is not a valid KeyMod update package.",
                        detail: error.localizedDescription,
                        retryable: true
                    )
                }
            }
        }
    }

    func applyPackage(name: String, data: Data) {
        packageName = name
        packageData = data
        do {
            let hdr = try OtaHeader.parse(data)
            packageHeader = hdr
            let code: UInt8
            if let info {
                code = hdr.validateAgainst(info, packageLength: data.count)
            } else {
                code = hdr.validateLocal()
            }
            if code == OtaProtocol.statusOK {
                preflightOK = true
                preflightMessageKey = nil
                preflightDetail = nil
            } else {
                preflightOK = false
                preflightMessageKey = OtaText.headerProblemKey(code)
                preflightDetail = hdr.describeProblem(code)
            }
            state = .packageSelected
        } catch let failure as OtaFailure {
            packageHeader = nil
            preflightOK = false
            preflightMessageKey = OtaText.failureKey(failure)
            preflightDetail = failure.message
            state = .packageSelected
        } catch {
            packageHeader = nil
            preflightOK = false
            preflightMessageKey = "The selected file is not a valid KeyMod update package."
            preflightDetail = error.localizedDescription
            state = .packageSelected
        }
    }

    // MARK: - Update

    func startUpdate(bleManager: BLEManager) {
        guard !isBusy, let pkg = packageData, packageHeader != nil else { return }
        guard preflightOK else { return }
        let name = deviceName ?? bleManager.lastConnectedDeviceName ?? "KeyMod"
        let initialInfo = info
        cancelFlag.reset()
        phase = .query
        sentBytes = 0
        totalBytes = pkg.count
        elapsedMs = 0
        isCancelling = false
        state = .updating

        let listener = OtaSessionListener(
            onPhase: { [weak self] phase, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.phase = phase
                    if self.isUpdating {
                        if phase == .reboot || phase == .done {
                            self.state = .waitingForReboot
                        } else {
                            self.state = .updating
                        }
                    }
                }
            },
            onInfo: { [weak self] info in
                DispatchQueue.main.async { self?.info = info }
            },
            onProgress: { [weak self] sent, total, elapsed in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.sentBytes = sent
                    self.totalBytes = total
                    self.elapsedMs = elapsed
                }
            }
        )

        workQueue.async { [weak self] in
            guard let self else { return }
            let transport = BleOtaTransport(bleManager: bleManager, deviceName: name)
            let session = OtaSession(
                transport: transport,
                listener: listener,
                cancel: { [weak self] in self?.cancelFlag.isCancelled ?? false }
            )
            do {
                try transport.activate()
                defer { transport.close() }
                let result = try session.upload(pkg: pkg, initialInfo: initialInfo)
                DispatchQueue.main.async {
                    self.sentBytes = result.info.installedVersion > 0 ? pkg.count : self.sentBytes
                    self.info = result.info
                    self.state = .success(result.info.installedVersion)
                }
            } catch let failure as OtaFailure {
                DispatchQueue.main.async {
                    if failure.isCancelled {
                        self.state = .cancelled
                    } else {
                        self.state = .failed(
                            message: OtaText.failureKey(failure),
                            detail: failure.message,
                            retryable: !failure.packageFatal
                        )
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.state = .failed(
                        message: "Bluetooth transfer failed. Check that the device is nearby, paired and still powered on, then try again.",
                        detail: error.localizedDescription,
                        retryable: true
                    )
                }
            }
        }
    }

    func cancelUpdate() {
        guard isUpdating, !isCancelling else { return }
        isCancelling = true
        cancelFlag.cancel()
    }

    func resetForAnotherPackage() {
        guard !isBusy else { return }
        packageData = nil
        packageHeader = nil
        packageName = nil
        preflightOK = false
        preflightMessageKey = nil
        preflightDetail = nil
        state = info != nil ? .ready : .querying
    }

    func retry(bleManager: BLEManager) {
        switch state {
        case .failed:
            if packageData != nil && preflightOK {
                startUpdate(bleManager: bleManager)
            } else {
                loadInfo(bleManager: bleManager)
            }
        default:
            break
        }
    }
}

// MARK: - View

struct FirmwareUpdateView: View {
    @ObservedObject var bleManager: BLEManager
    @StateObject private var model = FirmwareUpdateModel()
    @ObservedObject private var languageManager = LanguageManager.shared
    @State private var showImporter = false

    private var connected: Bool {
        bleManager.connectionState == .connected
    }

    var body: some View {
        Form {
            deviceSection
            packageSection
            if model.isUpdating || model.state == .cancelled || isSuccess {
                progressSection
            }
            resultSection
            footerSection
        }
        .navigationTitle("Firmware Update")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [UTType.data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    model.loadPackage(url: url, bleManager: bleManager)
                }
            case .failure:
                break
            }
        }
        .onAppear {
            if model.info == nil, !model.isBusy, connected {
                model.loadInfo(bleManager: bleManager)
            }
        }
    }

    private var isSuccess: Bool {
        if case .success = model.state { return true }
        return false
    }

    // MARK: Device

    private var deviceSection: some View {
        Section(header: Text("Device")) {
            HStack {
                Text("Connection")
                Spacer()
                Text(LocalizedStringKey(connected ? "Connected" : "Not Connected"))
                    .foregroundColor(connected ? .green : .orange)
            }
            if let name = model.deviceName ?? bleManager.lastConnectedDeviceName {
                HStack {
                    Text("Device")
                    Spacer()
                    Text(name).foregroundColor(.secondary)
                }
            }
            if let info = model.info {
                HStack {
                    Text("Installed Firmware")
                    Spacer()
                    Text("v\(String(info.installedVersion))")
                        .font(.body.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text("Hardware ID")
                    Spacer()
                    Text("\(info.hwId)").foregroundColor(.secondary)
                }
                HStack {
                    Text("Rollback Floor")
                    Spacer()
                    Text("v\(String(info.rollbackFloor))").foregroundColor(.secondary)
                }
                HStack {
                    Text("Update State")
                    Spacer()
                    Text("\(OtaProtocol.metaStateName(info.metaState)) (seq \(info.metaSeq))")
                        .foregroundColor(.secondary)
                }
                if info.uploadActive {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        Text("An interrupted transfer left a partial session on the device. It will be cleared before the update starts.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            } else if model.state == .querying {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Reading device information…").foregroundColor(.secondary)
                }
            }
            if !connected {
                Text("Connect to your KeyMod device over Bluetooth before updating the firmware.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else if !model.isBusy {
                Button("Refresh Device Info") {
                    model.loadInfo(bleManager: bleManager)
                }
            }
        }
    }

    // MARK: Package

    private var packageSection: some View {
        Section(header: Text("Firmware Package")) {
            Button {
                showImporter = true
            } label: {
                HStack {
                    Image(systemName: "doc.badge.plus")
                    Text("Choose Firmware File (.ota)")
                }
            }
            .disabled(!connected || model.isBusy)

            if let name = model.packageName {
                HStack {
                    Text("File")
                    Spacer()
                    Text(name)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if let hdr = model.packageHeader {
                HStack {
                    Text("Package Version")
                    Spacer()
                    Text("v\(String(hdr.fwVersion))")
                        .font(.body.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text("Package Size")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64(model.packageData?.count ?? 0), countStyle: .file))
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text("Hardware ID")
                    Spacer()
                    Text("\(hdr.hwId)").foregroundColor(.secondary)
                }
                HStack {
                    Text("Payload")
                    Spacer()
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(hdr.compSize), countStyle: .file)) compressed / \(ByteCountFormatter.string(fromByteCount: Int64(hdr.rawSize), countStyle: .file)) image")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text("Signature")
                    Spacer()
                    Text(LocalizedStringKey(hdr.isSigned ? "Signed" : "Not Signed"))
                        .foregroundColor(hdr.isSigned ? .green : .red)
                }
            }
            if model.packageName != nil {
                if model.preflightOK {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                        Text("Package passed pre-flight checks and can be installed on this device.")
                            .font(.caption)
                    }
                } else if let key = model.preflightMessageKey {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "xmark.octagon.fill").foregroundColor(.red)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LocalizedStringKey(key)).font(.caption)
                            if let detail = model.preflightDetail {
                                Text(detail).font(.caption2).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            if model.preflightOK && !model.isUpdating {
                Button {
                    model.startUpdate(bleManager: bleManager)
                } label: {
                    HStack {
                        Image(systemName: "arrow.down.circle.fill")
                        Text("Install Update")
                    }
                    .fontWeight(.semibold)
                }
                .disabled(!connected)
            }
        }
    }

    // MARK: Progress

    private var progressSection: some View {
        Section(header: Text("Progress")) {
            VStack(alignment: .leading, spacing: 10) {
                if model.state == .waitingForReboot {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Waiting for the device to restart…")
                            .font(.subheadline)
                    }
                    Text("The device is verifying the new firmware. Keep it powered and nearby while it reconnects.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    let total = max(model.totalBytes, 1)
                    let fraction = min(1.0, Double(model.sentBytes) / Double(total))
                    ProgressView(value: fraction)
                    HStack {
                        Text("\(model.sentBytes) / \(model.totalBytes) bytes")
                            .font(.caption.monospacedDigit())
                        Spacer()
                        Text("\(Int(fraction * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text(LocalizedStringKey(progressPhaseKey))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(rateAndETAText)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    if model.isCancelling {
                        Text("Cancelling…")
                            .font(.caption)
                            .foregroundColor(.orange)
                    } else if model.isUpdating {
                        Button(role: .destructive) {
                            model.cancelUpdate()
                        } label: {
                            Text("Cancel Update")
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var progressPhaseKey: String {
        if model.isCancelling { return "Cancelling…" }
        return OtaText.phaseTitleKey(model.phase)
    }

    private var rateAndETAText: String {
        guard model.elapsedMs > 0, model.sentBytes > 0, model.totalBytes > model.sentBytes else {
            return model.sentBytes > 0 && model.totalBytes > 0 && model.sentBytes >= model.totalBytes ? "100%" : ""
        }
        let elapsedSeconds = Double(model.elapsedMs) / 1000.0
        let bytesPerSecond = Double(model.sentBytes) / elapsedSeconds
        guard bytesPerSecond > 0 else { return "" }
        let remainingSeconds = Int(Double(model.totalBytes - model.sentBytes) / bytesPerSecond)
        let speed = String(format: "%.1f KB/s", bytesPerSecond / 1024.0)
        let eta: String
        if remainingSeconds >= 60 {
            eta = String(format: "%d:%02d", remainingSeconds / 60, remainingSeconds % 60)
        } else {
            eta = "\(remainingSeconds)s"
        }
        return "\(speed) · \(eta)"
    }

    // MARK: Result

    @ViewBuilder
    private var resultSection: some View {
        switch model.state {
        case .success(let version):
            Section(header: Text("Result")) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.seal.fill").foregroundColor(.green)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Update Complete").font(.headline)
                        Text(languageManager.localizedString("The device is now running firmware") + " v\(String(version)).")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        case .failed(let message, let detail, let retryable):
            Section(header: Text("Result")) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Update Failed").font(.headline)
                        Text(LocalizedStringKey(message)).font(.caption)
                        if let detail, !detail.isEmpty {
                            Text(detail).font(.caption2).foregroundColor(.secondary)
                        }
                    }
                }
                if retryable && connected && !model.isBusy {
                    Button {
                        if model.packageData != nil && model.preflightOK {
                            model.startUpdate(bleManager: bleManager)
                        } else {
                            model.loadInfo(bleManager: bleManager)
                        }
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                    }
                }
                if !model.isBusy {
                    Button {
                        model.resetForAnotherPackage()
                    } label: {
                        Label("Choose Another File", systemImage: "doc")
                    }
                }
            }
        case .cancelled:
            Section(header: Text("Result")) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "xmark.circle.fill").foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Update Cancelled").font(.headline)
                        Text("The device keeps running its previous firmware. Any partial upload session is discarded when the device restarts.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                if connected && !model.isBusy {
                    Button {
                        model.loadInfo(bleManager: bleManager)
                    } label: {
                        Label("Refresh Device Info", systemImage: "arrow.clockwise")
                    }
                }
            }
        default:
            EmptyView()
        }
    }

    private var footerSection: some View {
        Section {
            Text("Keep the device powered on and within Bluetooth range during the update. The app only transfers the signed package; the device verifies the signature before switching firmware.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}
