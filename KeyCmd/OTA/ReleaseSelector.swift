// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation

/// Whether a release entry can be installed on the connected device.
enum ReleaseStatus: Equatable {
    /// Newer than the installed firmware and at or above the rollback floor.
    case available
    /// Not newer than `INFO.installed_version`.
    case upToDate(installed: UInt32)
    /// Newer than installed but below `INFO.rollback_floor`; the device would reject it.
    case belowFloor(floor: UInt32)
}

/// A release combined with the matching `.ota` asset for one product and its
/// upgrade eligibility on the connected device.
///
/// Releases without a matching `.ota` asset are still listed (greyed out) so
/// users can see the release history; `asset` is nil for those.
struct ReleaseEntry: Equatable, Identifiable {
    let release: FirmwareRelease
    let otaVersion: UInt32
    let product: FirmwareProduct
    let asset: FirmwareAsset?
    let status: ReleaseStatus

    var id: String { "\(otaVersion)-\(release.tagName)" }

    var tag: String { release.tagName }

    var isBeta: Bool { release.prerelease }

    /// True when the release ships an `.ota` package for the selected product.
    var hasPackage: Bool { asset != nil }

    /// Only entries with a package that is newer than installed and at or
    /// above the rollback floor can be installed.
    var isUpgradable: Bool { asset != nil && status == .available }

    /// True when this release is the firmware currently installed on the device.
    var isInstalled: Bool {
        if case .upToDate(let installed) = status {
            return installed == otaVersion
        }
        return false
    }
}

/// Result of applying channel, product, asset and eligibility rules to a list
/// of GitHub releases.
struct ReleaseCatalog: Equatable {
    let channel: FirmwareChannel
    let product: FirmwareProduct
    /// Releases that passed the draft/channel/tag filter, newest first.
    /// Entries without an `.ota` asset for the product (current v0.0.x online
    /// releases predate the OTA pipeline) are included and shown greyed out.
    let entries: [ReleaseEntry]

    var isEmpty: Bool { entries.isEmpty }

    /// Number of listed releases that have no `.ota` asset for the product.
    var releasesWithoutPackage: Int {
        entries.filter { !$0.hasPackage }.count
    }

    /// True when at least one listed release ships an `.ota` package for the
    /// product. False means the list has no installable firmware at all.
    var hasInstallable: Bool {
        entries.contains { $0.hasPackage }
    }

    /// First upgradable entry in the current channel ("latest available").
    var latestAvailable: ReleaseEntry? {
        entries.first { $0.isUpgradable }
    }

    /// Entry matching the firmware currently installed on the device.
    var installedEntry: ReleaseEntry? {
        entries.first { $0.isInstalled }
    }
}

/// Pure selection rules for the GitHub Releases firmware source.
///
/// No network or UI dependencies: every rule (tag parsing, channel filtering,
/// asset picking, sorting, eligibility) is unit tested against local JSON.
enum ReleaseSelector {
    static let assetPrefix = "openterface-km-firmware-"
    static let maxMinorOrPatch: UInt32 = 99

    /// Parses a release tag `vX.Y.Z` (or `X.Y.Z`) into the OTA version number
    /// `X * 10000 + Y * 100 + Z`. Minor and patch must be below 100 so the
    /// encoding is unambiguous; malformed tags return nil and are ignored.
    static func parseTag(_ tag: String) -> UInt32? {
        var text = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") {
            text.removeFirst()
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [UInt32] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            guard let value = UInt32(part) else { return nil }
            numbers.append(value)
        }
        guard numbers[1] <= maxMinorOrPatch, numbers[2] <= maxMinorOrPatch else { return nil }
        let ota = UInt64(numbers[0]) * 10000 + UInt64(numbers[1]) * 100 + UInt64(numbers[2])
        guard ota <= UInt64(UInt32.max) else { return nil }
        return UInt32(ota)
    }

    /// Human-readable firmware version. OTA versions >= 10000 decode back to
    /// `vX.Y.Z`; older local builds are shown by their raw number.
    static func displayVersion(_ version: UInt32) -> String {
        if version >= 10000 {
            let major = version / 10000
            let minor = (version / 100) % 100
            let patch = version % 100
            return "v\(major).\(minor).\(patch)"
        }
        return String(version)
    }

    /// `openterface-km-firmware-<product>-v<ota>.ota`
    static func expectedAssetName(product: FirmwareProduct, ota: UInt32) -> String {
        "\(assetPrefix)\(product.assetKey)-v\(ota).ota"
    }

    /// Picks the `.ota` asset for a product and OTA version.
    ///
    /// Only `.ota` assets are considered: `.bin` / `.hex` images are ISP
    /// flashing images and must never be sent over OTA.
    static func asset(for product: FirmwareProduct, ota: UInt32, in assets: [FirmwareAsset]) -> FirmwareAsset? {
        let expected = expectedAssetName(product: product, ota: ota)
        if let exact = assets.first(where: { $0.name == expected }) {
            return exact
        }
        let productMarker = "-\(product.assetKey)-"
        let versionSuffix = "-v\(ota).ota"
        return assets.first { asset in
            asset.name.hasPrefix(assetPrefix)
                && asset.name.hasSuffix(".ota")
                && asset.name.contains(productMarker)
                && asset.name.hasSuffix(versionSuffix)
        }
    }

    /// Upgrade eligibility of a candidate OTA version on the device.
    static func eligibility(ota: UInt32, info: OtaInfo?) -> ReleaseStatus {
        guard let info else { return .available }
        if ota <= info.installedVersion {
            return .upToDate(installed: info.installedVersion)
        }
        if ota < info.rollbackFloor {
            return .belowFloor(floor: info.rollbackFloor)
        }
        return .available
    }

    /// Applies channel filter, tag parsing, asset picking, eligibility and
    /// descending version ordering.
    static func catalog(
        releases: [FirmwareRelease],
        channel: FirmwareChannel,
        product: FirmwareProduct,
        info: OtaInfo?
    ) -> ReleaseCatalog {
        var entries: [ReleaseEntry] = []
        for release in releases {
            if release.draft { continue }
            if channel == .stable && release.prerelease { continue }
            guard let ota = parseTag(release.tagName) else { continue }
            entries.append(
                ReleaseEntry(
                    release: release,
                    otaVersion: ota,
                    product: product,
                    asset: asset(for: product, ota: ota, in: release.assets),
                    status: eligibility(ota: ota, info: info)
                )
            )
        }
        entries.sort { lhs, rhs in
            if lhs.otaVersion != rhs.otaVersion {
                return lhs.otaVersion > rhs.otaVersion
            }
            let leftDate = lhs.release.publishedAt ?? .distantPast
            let rightDate = rhs.release.publishedAt ?? .distantPast
            if leftDate != rightDate {
                return leftDate > rightDate
            }
            return lhs.release.tagName < rhs.release.tagName
        }
        return ReleaseCatalog(
            channel: channel,
            product: product,
            entries: entries
        )
    }
}
