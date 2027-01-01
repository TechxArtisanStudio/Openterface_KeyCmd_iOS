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

/// Load state of the GitHub Releases list.
enum ReleasesLoadState: Equatable {
    case idle
    case loading
    case loaded
    case failed(messageKey: String, detail: String?, rateLimitReset: Date?)
}

/// Drives the firmware update page: INFO probe, GitHub Releases list, channel
/// and product selection, asset download, package pre-flight, upload progress,
/// reboot wait and the final verdict. All OTA work runs on a background queue
/// through `OtaSession` + `BleOtaTransport`; published state is updated on the
/// main queue.
final class FirmwareUpdateModel: ObservableObject {

    enum State: Equatable {
        case querying
        case ready
        case downloading(ota: UInt32, product: FirmwareProduct)
        case packageSelected
        case updating
        case waitingForReboot
        case success(UInt32)
        case failed(message: String, detail: String?, retryable: Bool)
        case cancelled
    }

    private enum DefaultsKey {
        static let channel = "ota.firmwareChannel"
        static let product = "ota.keymodProduct"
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

    // GitHub Releases source
    @Published var releases: [FirmwareRelease] = []
    @Published var releasesLoadState: ReleasesLoadState = .idle
    @Published var channel: FirmwareChannel
    @Published var productChoice: FirmwareProduct
    @Published var selectedOta: UInt32?
    @Published var downloadReceivedBytes = 0
    @Published var downloadTotalBytes = 0

    private let releasesClient: GitHubReleasesClient
    private let defaults: UserDefaults
    private let cancelFlag = OtaCancelFlag()
    private let workQueue = DispatchQueue(label: "com.keycmd.ota.session", qos: .userInitiated)
    private var downloader: FirmwareAssetDownloader?
    private var failedDownloadEntry: ReleaseEntry?

    init(
        releasesClient: GitHubReleasesClient = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.releasesClient = releasesClient
        self.defaults = defaults
        if let raw = defaults.string(forKey: DefaultsKey.channel),
           let stored = FirmwareChannel(rawValue: raw) {
            self.channel = stored
        } else {
            self.channel = .stable
        }
        if let raw = defaults.string(forKey: DefaultsKey.product),
           let stored = FirmwareProduct(rawValue: raw) {
            self.productChoice = stored
        } else {
            self.productChoice = .keymodPlus
        }
    }

    var isBusy: Bool {
        switch state {
        case .querying, .downloading, .updating, .waitingForReboot: return true
        default: return false
        }
    }

    var isUpdating: Bool {
        switch state {
        case .updating, .waitingForReboot: return true
        default: return false
        }
    }

    var isDownloading: Bool {
        if case .downloading = state { return true }
        return false
    }

    // MARK: - Release catalog

    /// Products that can run on the connected device (hw_id 3 allows
    /// KeyMod Plus and KeyMod Mini).
    var supportedProducts: [FirmwareProduct] {
        guard let info else { return [productChoice] }
        let products = FirmwareProduct.products(forHwId: info.hwId)
        return products.isEmpty ? [productChoice] : products
    }

    var effectiveProduct: FirmwareProduct {
        let products = supportedProducts
        return products.contains(productChoice) ? productChoice : (products.first ?? .keymodPlus)
    }

    var showsProductPicker: Bool {
        supportedProducts.count > 1
    }

    var catalog: ReleaseCatalog {
        ReleaseSelector.catalog(
            releases: releases,
            channel: channel,
            product: effectiveProduct,
            info: info
        )
    }

    var selectedEntry: ReleaseEntry? {
        guard let selectedOta else { return nil }
        return catalog.entries.first { $0.otaVersion == selectedOta }
    }

    func loadReleases(force: Bool = false) {
        if releasesLoadState == .loading { return }
        releasesLoadState = .loading
        releasesClient.fetchReleases(forceRefresh: force) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let list):
                    self.releases = list
                    self.releasesLoadState = .loaded
                    self.pruneSelection()
                case .failure(let error):
                    self.releasesLoadState = .failed(
                        messageKey: OtaText.releaseErrorKey(error),
                        detail: error.detail,
                        rateLimitReset: error.rateLimitReset
                    )
                }
            }
        }
    }

    func setChannel(_ newChannel: FirmwareChannel) {
        guard channel != newChannel else { return }
        channel = newChannel
        defaults.set(newChannel.rawValue, forKey: DefaultsKey.channel)
        pruneSelection()
    }

    func setProductChoice(_ newProduct: FirmwareProduct) {
        guard productChoice != newProduct else { return }
        productChoice = newProduct
        defaults.set(newProduct.rawValue, forKey: DefaultsKey.product)
        pruneSelection()
    }

    func selectRelease(_ entry: ReleaseEntry) {
        guard entry.isUpgradable, !isBusy else { return }
        selectedOta = entry.otaVersion
    }

    /// Keeps the selection on an upgradable entry, defaulting to the newest
    /// available version in the current channel.
    private func pruneSelection() {
        let current = catalog
        if let selectedOta,
           current.entries.contains(where: { $0.otaVersion == selectedOta && $0.isUpgradable }) {
            return
        }
        selectedOta = current.latestAvailable?.otaVersion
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
                    self.pruneSelection()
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

    // MARK: - Download a release asset

    func downloadAndInstall(bleManager: BLEManager) {
        guard let entry = selectedEntry, entry.isUpgradable else { return }
        startDownload(entry: entry, bleManager: bleManager)
    }

    private func startDownload(entry: ReleaseEntry, bleManager: BLEManager) {
        guard !isBusy, let info, let asset = entry.asset else { return }
        guard entry.status == .available else { return }
        guard entry.product.hwId == info.hwId else {
            state = .failed(
                message: "Hardware mismatch: this update package is not built for this device.",
                detail: "\(entry.release.tagName) is built for \(entry.product.displayName) (hw_id \(entry.product.hwId)), device reports hw_id \(info.hwId).",
                retryable: false
            )
            return
        }
        failedDownloadEntry = nil
        downloadReceivedBytes = 0
        downloadTotalBytes = asset.size
        state = .downloading(ota: entry.otaVersion, product: entry.product)

        let assetDownloader = FirmwareAssetDownloader(asset: asset)
        downloader = assetDownloader
        assetDownloader.start(
            progress: { [weak self] received, total in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.downloadReceivedBytes = received
                    self.downloadTotalBytes = total
                }
            },
            completion: { [weak self] result in
                DispatchQueue.main.async {
                    self?.finishDownload(result, entry: entry, bleManager: bleManager)
                }
            }
        )
    }

    private func finishDownload(
        _ result: Result<Data, FirmwareDownloadError>,
        entry: ReleaseEntry,
        bleManager: BLEManager
    ) {
        downloader = nil
        switch result {
        case .success(let data):
            guard let asset = entry.asset else {
                state = packageData != nil ? .packageSelected : .ready
                return
            }
            applyPackage(name: asset.name, data: data, expectedVersion: entry.otaVersion)
            if preflightOK, info != nil, !isBusy {
                startUpdate(bleManager: bleManager)
            }
        case .failure(let error):
            downloadReceivedBytes = 0
            downloadTotalBytes = 0
            if error == .cancelled {
                state = packageData != nil ? .packageSelected : .ready
            } else {
                failedDownloadEntry = entry
                state = .failed(
                    message: OtaText.downloadErrorKey(error),
                    detail: error.detail,
                    retryable: true
                )
            }
        }
    }

    func cancelDownload() {
        guard isDownloading else { return }
        downloader?.cancel()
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

    /// Runs the local pre-flight on a package. `expectedVersion` is set for
    /// packages downloaded from a release: the header `fw_version` must equal
    /// the OTA version derived from the release tag.
    func applyPackage(name: String, data: Data, expectedVersion: UInt32? = nil) {
        failedDownloadEntry = nil
        packageName = name
        packageData = data
        do {
            let hdr = try OtaHeader.parse(data)
            packageHeader = hdr
            let code: UInt8
            if let info {
                code = hdr.validateAgainst(info, packageLength: data.count, expectedVersion: expectedVersion)
            } else if let expectedVersion, hdr.validateLocal() == OtaProtocol.statusOK,
                      hdr.fwVersion != expectedVersion {
                code = OtaProtocol.statusErrExpectedVersion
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
                DispatchQueue.main.async {
                    self?.info = info
                }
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
                    self.pruneSelection()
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
        failedDownloadEntry = nil
        state = info != nil ? .ready : .querying
    }

    func retry(bleManager: BLEManager) {
        switch state {
        case .failed:
            if let entry = failedDownloadEntry, entry.isUpgradable {
                startDownload(entry: entry, bleManager: bleManager)
            } else if packageData != nil && preflightOK {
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
    @State private var expandedReleaseID: String?

    private var connected: Bool {
        bleManager.connectionState == .connected
    }

    var body: some View {
        Form {
            deviceSection
            versionSourceSection
            releasesListSection
            downloadSection
            if model.packageName != nil {
                packageSection
            }
            if model.isUpdating || model.isDownloading || model.state == .cancelled || isSuccess {
                progressSection
            }
            resultSection
            localFileSection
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
            if model.releasesLoadState == .idle {
                model.loadReleases()
            }
        }
    }

    private var isSuccess: Bool {
        if case .success = model.state { return true }
        return false
    }

    private var loadFailed: Bool {
        if case .failed = model.releasesLoadState { return true }
        return false
    }

    private var channelBinding: Binding<FirmwareChannel> {
        Binding(
            get: { model.channel },
            set: { model.setChannel($0) }
        )
    }

    private var productBinding: Binding<FirmwareProduct> {
        Binding(
            get: { model.effectiveProduct },
            set: { model.setProductChoice($0) }
        )
    }

    private var productPickerOptions: [FirmwareProduct] {
        model.supportedProducts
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
                    Text(ReleaseSelector.displayVersion(info.installedVersion))
                        .font(.body.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text("Hardware ID")
                    Spacer()
                    Text(hardwareLabel(info)).foregroundColor(.secondary)
                }
                HStack {
                    Text("Rollback Floor")
                    Spacer()
                    Text(ReleaseSelector.displayVersion(info.rollbackFloor))
                        .font(.body.monospacedDigit())
                        .foregroundColor(.secondary)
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

    private func hardwareLabel(_ info: OtaInfo) -> String {
        switch info.hwId {
        case 1: return "1 · KVM-GO"
        case 2: return "2 · Mini-KVM"
        case 3: return "3 · KeyMod"
        default: return "\(info.hwId)"
        }
    }

    // MARK: Version source

    private var versionSourceSection: some View {
        Section {
            Picker("Update Channel", selection: channelBinding) {
                Text("Stable").tag(FirmwareChannel.stable)
                Text("Beta (Pre-release)").tag(FirmwareChannel.beta)
            }
            .pickerStyle(.segmented)

            if model.channel == .beta {
                Text("Beta builds are pre-release firmware and may be unstable.")
                    .font(.caption)
                    .foregroundColor(.orange)
            }

            if model.showsProductPicker {
                Picker("Device Model", selection: productBinding) {
                    ForEach(productPickerOptions) { product in
                        Text(product.displayName).tag(product)
                    }
                }
                Text("KeyMod Plus and KeyMod Mini share the same hardware ID. Choose the model you are updating.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("Version Source")
        } footer: {
            Text("GitHub Releases · TechxArtisanStudio/Openterface_KM")
        }
    }

    // MARK: Releases

    private var releasesListSection: some View {
        Section {
            if case .failed(let key, let detail, let reset) = model.releasesLoadState {
                releaseErrorRow(key: key, detail: detail, reset: reset)
            }

            if model.catalog.isEmpty {
                if model.releasesLoadState == .loaded || (!model.releases.isEmpty && !loadFailed) {
                    emptyReleasesView
                } else if model.releases.isEmpty && !loadFailed {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Loading firmware versions…").foregroundColor(.secondary)
                    }
                }
            } else {
                if !model.catalog.hasInstallable {
                    emptyReleasesView
                }
                ForEach(model.catalog.entries) { entry in
                    releaseRow(entry)
                }
            }

            Button {
                model.loadReleases(force: true)
            } label: {
                HStack {
                    Image(systemName: "arrow.clockwise")
                    Text("Refresh Version List")
                    if model.releasesLoadState == .loading && !model.releases.isEmpty {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(model.isBusy || model.releasesLoadState == .loading)
        } header: {
            Text("Available Versions")
        } footer: {
            if model.catalog.releasesWithoutPackage > 0 && model.catalog.hasInstallable {
                Text(String(
                    format: languageManager.localizedString("%d release(s) have no .ota package for this device."),
                    model.catalog.releasesWithoutPackage
                ))
            }
        }
    }

    private var emptyReleasesView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No installable firmware available on GitHub yet.")
                .font(.subheadline)
            Text("The release pipeline has not published a .ota package for this device yet. You can still choose a local .ota file below.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private func releaseErrorRow(key: String, detail: String?, reset: Date?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(key)).font(.caption)
                if let reset {
                    Text(String(format: languageManager.localizedString("GitHub API rate limit resets at %@."), reset.formatted(date: .omitted, time: .shortened)))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                if let detail, !detail.isEmpty {
                    Text(detail).font(.caption2).foregroundColor(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func releaseRow(_ entry: ReleaseEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                model.selectRelease(entry)
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: entry.otaVersion == model.selectedOta && entry.isUpgradable
                        ? "largecircle.fill.circle" : "circle")
                        .foregroundColor(entry.isUpgradable ? .accentColor : .secondary)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(entry.release.tagName)
                                .font(.body.monospacedDigit())
                                .fontWeight(.semibold)
                                .foregroundColor(entry.isUpgradable ? .primary : .secondary)
                            if entry.isBeta {
                                badge("BETA", color: entry.isUpgradable ? .orange : .secondary)
                            }
                            if entry.isInstalled {
                                badge("Current", color: entry.isUpgradable ? .green : .secondary)
                            }
                            if entry.otaVersion == model.catalog.latestAvailable?.otaVersion {
                                badge("Latest", color: .blue)
                            }
                        }
                        if let date = entry.release.publishedAt {
                            Text(date.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        if let summary = notesSummary(entry.release.body) {
                            Text(summary)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(2)
                        }
                        if let reasonKey = OtaText.releaseStatusKey(entry) {
                            Text(LocalizedStringKey(reasonKey))
                                .font(.caption)
                                .foregroundColor(entry.isUpgradable || !entry.hasPackage ? .secondary : .orange)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!entry.isUpgradable || model.isBusy)

            if hasNotes(entry) {
                DisclosureGroup(isExpanded: expansionBinding(for: entry)) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let body = entry.release.body, !body.isEmpty {
                            Text(body)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        if let url = entry.release.htmlURL {
                            Link("View on GitHub", destination: url)
                                .font(.caption)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text("Release Notes")
                        .font(.caption)
                }
            } else if let url = entry.release.htmlURL {
                Link("View on GitHub", destination: url)
                    .font(.caption)
            }
        }
        .padding(.vertical, 2)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(LocalizedStringKey(text))
            .font(.caption2.bold())
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .foregroundColor(color)
            .background(color.opacity(0.15))
            .cornerRadius(4)
    }

    private func expansionBinding(for entry: ReleaseEntry) -> Binding<Bool> {
        Binding(
            get: { expandedReleaseID == entry.id },
            set: { isExpanded in
                if isExpanded {
                    expandedReleaseID = entry.id
                } else if expandedReleaseID == entry.id {
                    expandedReleaseID = nil
                }
            }
        )
    }

    private func notesSummary(_ body: String?) -> String? {
        guard let body else { return nil }
        let lines = body
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let joined = lines.prefix(2).joined(separator: " ")
        if joined.count > 140 {
            return String(joined.prefix(140)) + "…"
        }
        return joined
    }

    private func hasNotes(_ entry: ReleaseEntry) -> Bool {
        (entry.release.body?.isEmpty == false) || entry.release.htmlURL != nil
    }

    // MARK: Primary download action

    @ViewBuilder
    private var downloadSection: some View {
        if let entry = model.selectedEntry, entry.isUpgradable {
            Section {
                Button {
                    model.downloadAndInstall(bleManager: bleManager)
                } label: {
                    HStack {
                        Image(systemName: "arrow.down.circle.fill")
                        Text(downloadButtonTitle(entry))
                    }
                    .fontWeight(.semibold)
                }
                .disabled(!connected || model.info == nil || model.isBusy)
                if !connected {
                    Text("Connect to your KeyMod device over Bluetooth before updating the firmware.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private func downloadButtonTitle(_ entry: ReleaseEntry) -> String {
        String(
            format: languageManager.localizedString("Download & Install %@"),
            ReleaseSelector.displayVersion(entry.otaVersion)
        )
    }

    // MARK: Package

    private var packageSection: some View {
        Section(header: Text("Firmware Package")) {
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
                    Text(ReleaseSelector.displayVersion(hdr.fwVersion))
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
            if model.preflightOK && !model.isBusy {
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
            if model.isDownloading {
                downloadProgressView
            } else {
                transferProgressView
            }
        }
    }

    private var downloadProgressView: some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .downloading(let ota, _) = model.state {
                Text(String(format: languageManager.localizedString("Downloading %@…"), ReleaseSelector.displayVersion(ota)))
                    .font(.subheadline)
            }
            let total = max(model.downloadTotalBytes, 1)
            let fraction = min(1.0, Double(model.downloadReceivedBytes) / Double(total))
            ProgressView(value: fraction)
            HStack {
                Text("\(model.downloadReceivedBytes) / \(model.downloadTotalBytes) bytes")
                    .font(.caption.monospacedDigit())
                Spacer()
                Text("\(Int(fraction * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            Button(role: .destructive) {
                model.cancelDownload()
            } label: {
                Text("Cancel Download")
            }
        }
        .padding(.vertical, 4)
    }

    private var transferProgressView: some View {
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
                        Text(languageManager.localizedString("The device is now running firmware") + " \(ReleaseSelector.displayVersion(version)).")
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
                        model.retry(bleManager: bleManager)
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                    }
                }
                if !model.isBusy {
                    Button {
                        model.resetForAnotherPackage()
                    } label: {
                        Label("Choose Another Version", systemImage: "doc")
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

    // MARK: Local file (secondary entry)

    private var localFileSection: some View {
        Section {
            Button {
                showImporter = true
            } label: {
                HStack {
                    Image(systemName: "doc.badge.plus")
                    Text("Choose Local Firmware File (.ota)")
                }
            }
            .disabled(!connected || model.isBusy)
        } header: {
            Text("Local File")
        } footer: {
            Text("Offline or testing entry. Select a signed .ota package newer than the installed firmware.")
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
