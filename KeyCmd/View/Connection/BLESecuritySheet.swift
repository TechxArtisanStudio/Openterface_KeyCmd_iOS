// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import SwiftUI

struct BLESecuritySheet: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var bleManager: BLEManager
    @ObservedObject var themeManager = ThemeManager.shared
    @State private var newPIN = ""
    @State private var confirmPIN = ""
    @State private var unlockPIN = ""
    @State private var showPINReveal = false
    @State private var didCopyPIN = false
    @State private var showResetConfirm = false
    @State private var showForgetConfirm = false
    @State private var showReissueConfirm = false
    @State private var didForget = false
    @State private var forgottenDeviceName: String?

    private var isBusy: Bool {
        switch bleManager.securityState {
        case .loading, .savingPIN, .erasing, .issuingInvite, .unlocking: return true
        default: return false
        }
    }

    private var hasErased: Bool { bleManager.securityState == .erased }

    private var pinError: LocalizedStringKey? {
        guard !newPIN.isEmpty || !confirmPIN.isEmpty else { return nil }
        if !BLESecurityCommand.validatePIN(newPIN) { return "PIN must be exactly 6 digits." }
        if newPIN != confirmPIN { return "PINs do not match." }
        return nil
    }

    private var canSavePIN: Bool {
        BLESecurityCommand.validatePIN(newPIN) && newPIN == confirmPIN && !isBusy
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if didForget {
                        forgottenView
                    } else if hasErased {
                        erasedView
                    } else {
                        statusView

                        unlockSection

                        pairingPINSection

                        if bleManager.pairingStatus != nil {
                            inviteSection
                            pinSection
                        }

                        forgetSection

                        if bleManager.pairingStatus != nil {
                            resetSection
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle("Pairing & Security")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if hasErased || didForget {
                        Button("Done") {
                            bleManager.dismissSecurityResult()
                            dismiss()
                        }
                    } else {
                        Button("Cancel") { dismiss() }
                            .disabled(isBusy)
                    }
                }
            }
        }
        .interactiveDismissDisabled(isBusy)
        .onAppear {
            didCopyPIN = false
            bleManager.dismissSecurityResult()
            bleManager.fetchSecurityStatus()
        }
        .onChange(of: bleManager.securityState) { state in
            if case .pinSaved = state {
                newPIN = ""
                confirmPIN = ""
            }
        }
        .confirmationDialog(
            "This erases all pairing records, restores the PIN to 666666, keeps one pairing slot, and restarts the device.",
            isPresented: $showResetConfirm,
            titleVisibility: .visible
        ) {
            Button("Reset Pairing", role: .destructive) { bleManager.erasePairing() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Pairing PIN", isPresented: $showPINReveal) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: bleManager.devicePIN ?? "")
        }
        .confirmationDialog(
            "Reissue invite code?",
            isPresented: $showReissueConfirm,
            titleVisibility: .visible
        ) {
            Button("Reissue", role: .destructive) { bleManager.issueInvite() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A new 6-digit code will be generated and the current one will stop working immediately. The device will also drop this Bluetooth connection in a few seconds so the new phone can pair.")
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var statusView: some View {
        if let status = bleManager.pairingStatus {
            VStack(alignment: .leading, spacing: 6) {
                Text("Paired phones: \(Int(status.bondCount)) of \(Int(status.maxBonds))")
                    .font(.system(size: 15, weight: .medium))
                if status.isFull {
                    Label("Pairing slot is full", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                Text("Only one phone can be paired by default. More slots can be configured over USB.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } else {
            switch bleManager.securityState {
            case .loading:
                progressRow(text: Text("Loading pairing status..."))
            case .unsupportedFirmware:
                Label("This device firmware has no pairing PIN. Pairing is handled by iOS Settings > Bluetooth.", systemImage: "info.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .failure(let reason):
                failureText(for: reason)
                    .font(.caption)
                    .foregroundColor(.red)
            case .idle, .ready, .savingPIN, .pinSaved, .erasing, .erased,
                 .issuingInvite, .inviteIssued, .inviteCancelled,
                 .unlocking, .unlocked:
                EmptyView()
            }
        }

        if case .failure = bleManager.securityState {
            Button(action: { bleManager.fetchSecurityStatus() }) {
                Text("Retry")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(themeManager.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(10)
            }
        }

        if bleManager.securityState == .savingPIN {
            progressRow(text: Text("Saving..."))
        }

        if bleManager.securityState == .issuingInvite {
            progressRow(text: Text("Issuing invite code..."))
        }

        if bleManager.securityState == .erasing {
            progressRow(text: Text("Resetting pairing..."))
        }
    }

    /// Shown once the device refused a management command with 0xE7 (or after
    /// an unlock attempt), so "not permitted" always has a visible way out.
    private var showsUnlock: Bool {
        if bleManager.needsManagementUnlock { return true }
        switch bleManager.securityState {
        case .unlocking, .unlocked: return true
        case .failure(.unlockRejected), .failure(.managementLocked): return true
        default: return false
        }
    }

    @ViewBuilder
    private var unlockSection: some View {
        if showsUnlock {
            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("Unlock Management Access")
                    .font(.system(size: 15, weight: .bold))

                if bleManager.securityState == .unlocked {
                    Label("Unlocked for this connection.", systemImage: "lock.open.fill")
                        .font(.system(size: 13))
                        .foregroundColor(.green)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("This device is shared with another phone, so commands that change settings are locked over Bluetooth. Enter the pairing code to unlock them. The unlock applies to this connection only, and plugging in USB never needs it.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    SecureField("Pairing code", text: $unlockPIN)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 15, design: .monospaced))
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .disabled(isBusy)

                    Button(action: {
                        bleManager.unlockManagement(with: unlockPIN)
                        unlockPIN = ""
                    }) {
                        Text("Unlock")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(canUnlock ? themeManager.accentColor : Color.gray.opacity(0.3))
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }
                    .disabled(!canUnlock)

                    if bleManager.securityState == .unlocking {
                        progressRow(text: Text("Checking code..."))
                    }
                    if case .failure(.unlockRejected) = bleManager.securityState {
                        Text("That code was refused. After five wrong entries the device stops accepting codes on this connection until you reconnect, so disconnect and connect again before trying once more.")
                            .font(.caption)
                            .foregroundColor(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var canUnlock: Bool {
        BLESecurityCommand.validatePIN(unlockPIN) && !isBusy
    }

    /// P1: single-use pairing passkey issued by the firmware. AirDrop carries
    /// the text of the code; the receiving iPhone still has to type it into the
    /// system Bluetooth pairing dialog (iOS does not allow prefilling it).
    @ViewBuilder
    private var inviteSection: some View {
        Divider()

        VStack(alignment: .leading, spacing: 10) {
            Text("One-time invite code")
                .font(.system(size: 15, weight: .bold))

            Text("Invite another iPhone without revealing the permanent PIN. The code works once and expires automatically.")
                .font(.caption)
                .foregroundColor(.secondary)

            if let token = bleManager.inviteToken {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(token)
                            .font(.system(size: 30, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = token
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(themeManager.accentColor)
                    }

                    if let expiry = bleManager.inviteExpiresAt {
                        Text("Expires \(expiry.formatted(date: .omitted, time: .standard))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    ShareLink(item: String(
                        format: NSLocalizedString("Openterface invite code: %@ (single use)", comment: "Invite share message"),
                        token
                    )) {
                        Label("Share code", systemImage: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundColor(themeManager.accentColor)

                    HStack(spacing: 16) {
                        Button("Reissue invite code") { showReissueConfirm = true }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(themeManager.accentColor)
                            .disabled(isBusy)

                        Button("Cancel invite") { bleManager.cancelInvite() }
                            .font(.system(size: 13))
                            .foregroundColor(.red)
                            .disabled(isBusy)
                    }
                }
            } else {
                Button(action: { bleManager.issueInvite() }) {
                    Text("Issue invite code")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .foregroundColor(themeManager.accentColor)
                .disabled(isBusy)
            }

            if bleManager.securityState == .inviteIssued {
                Label("Invite code issued.", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundColor(.green)
            }
            if bleManager.securityState == .inviteCancelled {
                Label("Invite cancelled.", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if case .failure(.inviteUnsupported) = bleManager.securityState {
                Text("This firmware does not support invite codes yet. Update KeyMod firmware to use this feature.")
                    .font(.caption2)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var pinSection: some View {
        Divider()

        VStack(alignment: .leading, spacing: 10) {
            Text("Change Pairing PIN")
                .font(.system(size: 15, weight: .bold))

            SecureField("New pairing PIN", text: $newPIN)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 15, design: .monospaced))
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .disabled(isBusy)

            SecureField("Confirm pairing PIN", text: $confirmPIN)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 15, design: .monospaced))
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .disabled(isBusy)

            if let pinError {
                Text(pinError)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Text("The PIN is used the next time a phone pairs. The current pairing stays connected.")
                .font(.caption)
                .foregroundColor(.secondary)

            Button(action: { bleManager.setPairingPIN(newPIN) }) {
                Text("Save")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(canSavePIN ? themeManager.accentColor : Color.gray.opacity(0.3))
                    .foregroundColor(.white)
                    .cornerRadius(10)
            }
            .disabled(!canSavePIN)

            if bleManager.securityState == .pinSaved {
                Label("Pairing PIN updated.", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Shows the PIN read from the device (0x22 0x07). The value is masked
    /// until tapped so it is not visible at a glance; copy/share work without
    /// revealing it on screen. Firmware without a readable PIN (0x07 rejected
    /// or timed out) keeps this whole section hidden, so older units look
    /// exactly like they did before the PIN feature existed.
    @ViewBuilder
    private var pairingPINSection: some View {
        if bleManager.pairingStatus != nil,
           bleManager.devicePIN != nil || bleManager.isReadingPairingPIN {
            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Pairing PIN")
                    .font(.system(size: 15, weight: .bold))

                if let pin = bleManager.devicePIN {
                    HStack(spacing: 12) {
                        Button {
                            showPINReveal = true
                        } label: {
                            HStack(spacing: 6) {
                                Text(String(repeating: "•", count: pin.count))
                                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                                Image(systemName: "eye")
                                    .font(.system(size: 13))
                            }
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(themeManager.accentColor)

                        Spacer()

                        Button {
                            UIPasteboard.general.string = pin
                            didCopyPIN = true
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(themeManager.accentColor)

                        ShareLink(item: String(
                            format: NSLocalizedString("Openterface pairing PIN: %@", comment: "PIN share message"),
                            pin
                        )) {
                            Label("Share PIN", systemImage: "square.and.arrow.up")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundColor(themeManager.accentColor)
                    }

                    if didCopyPIN {
                        Label("PIN copied.", systemImage: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundColor(.green)
                    }

                    Text("Read from the device over Bluetooth. It applies the next time a phone pairs.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    progressRow(text: Text("Reading pairing PIN..."))
                }
            }
        }
    }

    @ViewBuilder
    private var forgetSection: some View {
        Divider()

        VStack(alignment: .leading, spacing: 8) {
            Text("Forget Pairing on This iPhone")
                .font(.system(size: 15, weight: .bold))

            Text("This disconnects the device, stops scanning, and clears this app's pairing records. iOS still remembers the Bluetooth pairing, so you must also choose \"Forget This Device\" in Settings > Bluetooth.")
                .font(.caption)
                .foregroundColor(.secondary)

            Button(action: { showForgetConfirm = true }) {
                Text("Forget Pairing")
                    .font(.system(size: 15))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .foregroundColor(.red)
            .disabled(isBusy)
        }
        .confirmationDialog(
            "This disconnects the device, stops scanning, and clears this app's pairing records. iOS still remembers the Bluetooth pairing, so you must also choose \"Forget This Device\" in Settings > Bluetooth.",
            isPresented: $showForgetConfirm,
            titleVisibility: .visible
        ) {
            Button("Forget Pairing", role: .destructive) {
                forgottenDeviceName = bleManager.lastConnectedDeviceName
                bleManager.forgetPairing()
                didForget = true
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var resetSection: some View {
        Divider()

        VStack(alignment: .leading, spacing: 8) {
            Text("Reset Pairing")
                .font(.system(size: 15, weight: .bold))

            Text("This erases all pairing records, restores the PIN to 666666, keeps one pairing slot, and restarts the device.")
                .font(.caption)
                .foregroundColor(.secondary)

            Button(action: { showResetConfirm = true }) {
                Text("Reset Pairing and Restart")
                    .font(.system(size: 15))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .foregroundColor(.red)
            .disabled(isBusy)
        }
    }

    private var forgottenView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Pairing forgotten on this iPhone.", systemImage: "checkmark.circle.fill")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.green)

            Text("The app stopped scanning and will not reconnect automatically.")
                .font(.system(size: 13))
                .foregroundColor(.secondary)

            Divider()

            Text("To pair again with the new PIN:")
                .font(.system(size: 14, weight: .semibold))

            Text("1. On this iPhone, open Settings > Bluetooth and choose \"Forget This Device\".")
                .font(.system(size: 13))
                .foregroundColor(.secondary)

            if let name = forgottenDeviceName {
                HStack(spacing: 8) {
                    Text(name)
                        .font(.system(size: 13, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Button("Copy") { UIPasteboard.general.string = name }
                        .font(.system(size: 13, weight: .semibold))
                }
            }

            Text("2. Return to the app, scan for the device, and enter the new pairing PIN.")
                .font(.system(size: 13))
                .foregroundColor(.secondary)

            Text("If pairing still fails, the device may still hold this phone's old bond. Reset pairing on the device over USB.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var erasedView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Pairing reset. Waiting for the device to restart...", systemImage: "checkmark.circle.fill")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.green)

            Text("The pairing PIN is now 666666.")
                .font(.system(size: 14, weight: .semibold))

            Divider()

            Text("Before pairing with another phone:")
                .font(.system(size: 14, weight: .semibold))

            Text("1. On this iPhone, open Settings > Bluetooth and choose \"Forget This Device\".")
            Text("2. On the new phone, pair the device with the factory PIN 666666.")
            Text("3. Change the pairing PIN right after pairing.")
        }
        .font(.system(size: 13))
        .foregroundColor(.secondary)
    }

    // MARK: - Helpers

    private func progressRow(text: Text) -> some View {
        HStack(spacing: 8) {
            ProgressView()
            text.font(.system(size: 14)).foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func failureText(for reason: BLEManager.SecurityFailure) -> some View {
        switch reason {
        case .notConnected:
            Text("Connect to a device first.")
        case .busy:
            Text("Another device operation is in progress. Try again shortly.")
        case .noResponse:
            Text("No response from the device. Its firmware may not support pairing management.")
        case .rejected(let status):
            HStack(spacing: 4) {
                Text("The device rejected the request.")
                Text(verbatim: String(format: "(0x%02X)", status))
            }
        case .invalidResponse:
            Text("The device returned an invalid response.")
        case .disconnected:
            Text("Disconnected before the device responded.")
        case .inviteUnsupported:
            Text("This firmware does not support one-time invite codes.")
        case .managementLocked:
            Text("The device is shared with another phone. Unlock management access with the pairing code, or connect over USB.")
        case .unlockRejected:
            Text("The pairing code was refused. After five wrong tries, reconnect before trying again.")
        }
    }
}
