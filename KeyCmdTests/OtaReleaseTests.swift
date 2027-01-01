// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import XCTest
@testable import KeyCmd

/// GitHub Releases firmware source tests: tag parsing, channel filtering,
/// product/asset selection, eligibility, header version pinning and the
/// release client. All network I/O is replaced by local JSON fixtures.
final class OtaReleaseTests: XCTestCase {

    // MARK: - Fixtures

    private func assetJSON(
        _ name: String,
        size: Int = 150000,
        url: String? = nil,
        digest: String? = nil
    ) -> [String: Any] {
        var asset: [String: Any] = [
            "name": name,
            "size": size,
            "browser_download_url": url ?? "https://github.com/TechxArtisanStudio/Openterface_KM/releases/download/test/\(name)"
        ]
        if let digest { asset["digest"] = digest }
        return asset
    }

    private func releaseJSON(
        tag: String,
        prerelease: Bool? = false,
        draft: Bool? = false,
        assets: [[String: Any]] = [],
        name: String? = nil,
        body: String? = nil,
        publishedAt: String? = "2027-01-01T12:00:00Z",
        htmlURL: String? = nil
    ) -> [String: Any] {
        var release: [String: Any] = ["tag_name": tag, "assets": assets]
        if let prerelease { release["prerelease"] = prerelease }
        if let draft { release["draft"] = draft }
        if let name { release["name"] = name }
        if let body { release["body"] = body }
        if let publishedAt { release["published_at"] = publishedAt }
        if let htmlURL { release["html_url"] = htmlURL }
        return release
    }

    private func data(from releases: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: releases, options: [])
    }

    private func decode(_ releases: [[String: Any]]) throws -> [FirmwareRelease] {
        try FirmwareRelease.decodeList(from: data(from: releases))
    }

    private func makeInfo(
        hwId: UInt8 = 3,
        installed: UInt32 = 10215,
        floor: UInt32 = 10215
    ) -> OtaInfo {
        OtaInfo(
            status: 0,
            proto: OtaProtocol.protoVersion,
            hwId: hwId,
            uploadActive: false,
            installedVersion: installed,
            rollbackFloor: floor,
            maxCompSize: 159616,
            maxRawSize: 245760,
            received: 0,
            metaState: OtaProtocol.metaOK,
            metaFlags: 0,
            okState: 0,
            metaSeq: 1
        )
    }

    private func makePackage(hwId: UInt8 = 3, fwVersion: UInt32, compSize: UInt32 = 1024) -> Data {
        let header = OtaTestSupport.makeHeader(
            hwId: hwId,
            fwVersion: fwVersion,
            compSize: compSize,
            rawSize: compSize * 2
        )
        return header + Data(repeating: 0xAA, count: Int(compSize)) + Data(repeating: 0, count: Int(OtaProtocol.sigSize))
    }

    // MARK: - Tag parsing / version display

    func testTagParsingMapsToOTAEncoding() {
        XCTAssertEqual(ReleaseSelector.parseTag("v1.2.15"), 10215)
        XCTAssertEqual(ReleaseSelector.parseTag("v0.0.7"), 7)
        XCTAssertEqual(ReleaseSelector.parseTag("v0.0.6"), 6)
        XCTAssertEqual(ReleaseSelector.parseTag("v1.0.0"), 10000)
        XCTAssertEqual(ReleaseSelector.parseTag("v2.3.4"), 20304)
        XCTAssertEqual(ReleaseSelector.parseTag("1.2.15"), 10215, "the v prefix is optional")
        XCTAssertEqual(ReleaseSelector.parseTag("  v1.2.15  "), 10215)
    }

    func testInvalidTagsAreRejected() {
        let invalid = [
            "", "v", "nightly", "v1.2", "v1.2.3.4", "v1.2.x", "v-1.2.3",
            "v1.2.100", "v1.100.0", "v1.2.-3", "vv1.2.3", "v1..3", "v1.2.3-beta"
        ]
        for tag in invalid {
            XCTAssertNil(ReleaseSelector.parseTag(tag), "tag \(tag) should be rejected")
        }
    }

    func testDisplayVersionUsesSemverAboveThreshold() {
        XCTAssertEqual(ReleaseSelector.displayVersion(10215), "v1.2.15")
        XCTAssertEqual(ReleaseSelector.displayVersion(10000), "v1.0.0")
        XCTAssertEqual(ReleaseSelector.displayVersion(10400), "v1.4.0")
        XCTAssertEqual(ReleaseSelector.displayVersion(20304), "v2.3.4")
        // Historical local builds below 10000 stay raw numbers.
        XCTAssertEqual(ReleaseSelector.displayVersion(9999), "9999")
        XCTAssertEqual(ReleaseSelector.displayVersion(6), "6")
        XCTAssertEqual(ReleaseSelector.displayVersion(0), "0")
    }

    // MARK: - Hardware ID -> product

    func testHwIdMapsToProduct() {
        XCTAssertEqual(FirmwareProduct.products(forHwId: 1), [.kvmgo])
        XCTAssertEqual(FirmwareProduct.products(forHwId: 2), [.miniKvm])
        XCTAssertEqual(FirmwareProduct.products(forHwId: 3), [.keymodPlus, .keymodMini])
        XCTAssertEqual(FirmwareProduct.products(forHwId: 9), [])
        XCTAssertEqual(FirmwareProduct.defaultProduct(forHwId: 1), .kvmgo)
        XCTAssertEqual(FirmwareProduct.defaultProduct(forHwId: 2), .miniKvm)
        XCTAssertEqual(FirmwareProduct.defaultProduct(forHwId: 3), .keymodPlus)
        XCTAssertEqual(FirmwareProduct.kvmgo.hwId, 1)
        XCTAssertEqual(FirmwareProduct.miniKvm.hwId, 2)
        XCTAssertEqual(FirmwareProduct.keymodPlus.hwId, 3)
        XCTAssertEqual(FirmwareProduct.keymodMini.hwId, 3)
        XCTAssertEqual(FirmwareProduct.kvmgo.assetKey, "kvmgo")
        XCTAssertEqual(FirmwareProduct.miniKvm.assetKey, "mini-kvm")
        XCTAssertEqual(FirmwareProduct.keymodPlus.assetKey, "keymod-plus")
        XCTAssertEqual(FirmwareProduct.keymodMini.assetKey, "keymod-mini")
    }

    // MARK: - JSON decoding

    func testDecodesGitHubReleaseJSON() throws {
        let json = """
        [
          {
            "url": "https://api.github.com/repos/TechxArtisanStudio/Openterface_KM/releases/42",
            "tag_name": "v1.2.16",
            "name": "KeyMod Firmware v1.2.16",
            "body": "- Fixed BLE OTA\\n- Improved pairing",
            "draft": false,
            "prerelease": true,
            "published_at": "2027-01-01T10:20:30Z",
            "html_url": "https://github.com/TechxArtisanStudio/Openterface_KM/releases/tag/v1.2.16",
            "assets": [
              {
                "name": "openterface-km-firmware-keymod-plus-v10216.ota",
                "size": 151234,
                "browser_download_url": "https://github.com/TechxArtisanStudio/Openterface_KM/releases/download/v1.2.16/openterface-km-firmware-keymod-plus-v10216.ota",
                "digest": "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
              },
              {
                "name": "openterface-km-firmware-keymod-plus-v10216.bin",
                "size": 245760,
                "browser_download_url": "https://github.com/TechxArtisanStudio/Openterface_KM/releases/download/v1.2.16/openterface-km-firmware-keymod-plus-v10216.bin"
              }
            ]
          },
          {
            "tag_name": "v0.0.6",
            "draft": false,
            "prerelease": false,
            "published_at": "2026-11-18T08:00:00.123Z",
            "assets": []
          }
        ]
        """
        let releases = try FirmwareRelease.decodeList(from: Data(json.utf8))
        XCTAssertEqual(releases.count, 2)
        let first = releases[0]
        XCTAssertEqual(first.tagName, "v1.2.16")
        XCTAssertEqual(first.name, "KeyMod Firmware v1.2.16")
        XCTAssertEqual(first.body, "- Fixed BLE OTA\n- Improved pairing")
        XCTAssertEqual(first.prerelease, true)
        XCTAssertEqual(first.draft, false)
        XCTAssertNotNil(first.publishedAt)
        XCTAssertEqual(first.htmlURL?.absoluteString, "https://github.com/TechxArtisanStudio/Openterface_KM/releases/tag/v1.2.16")
        XCTAssertEqual(first.assets.count, 2)
        XCTAssertEqual(first.assets[0].name, "openterface-km-firmware-keymod-plus-v10216.ota")
        XCTAssertEqual(first.assets[0].size, 151234)
        XCTAssertEqual(first.assets[0].digest, "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(
            first.assets[0].browserDownloadURL.absoluteString,
            "https://github.com/TechxArtisanStudio/Openterface_KM/releases/download/v1.2.16/openterface-km-firmware-keymod-plus-v10216.ota"
        )
        XCTAssertNil(first.assets[1].digest)

        let second = releases[1]
        XCTAssertEqual(second.tagName, "v0.0.6")
        XCTAssertFalse(second.prerelease)
        XCTAssertTrue(second.assets.isEmpty)
        XCTAssertNotNil(second.publishedAt, "ISO8601 dates with fractional seconds must decode")
    }

    func testLenientDecodingHandlesMissingAndMalformedFields() throws {
        let releases = try decode([
            // prerelease / draft / assets / name / body / html_url / published_at missing
            ["tag_name": "v1.0.0"],
            // assets is not an array -> release is skipped, not fatal
            ["tag_name": "v1.0.1", "assets": "nope"],
            // asset entries missing required fields are skipped individually
            releaseJSON(tag: "v1.0.2", assets: [
                ["name": "broken-no-url", "size": 10],
                ["browser_download_url": "https://example.com/x.ota", "size": 10],
                assetJSON("openterface-km-firmware-kvmgo-v10002.ota", size: 1234)
            ]),
            // prerelease wrong type -> skipped entry
            ["tag_name": "v1.0.3", "prerelease": "yes"]
        ])
        XCTAssertEqual(releases.map(\.tagName), ["v1.0.0", "v1.0.2"])
        XCTAssertFalse(releases[0].prerelease, "missing prerelease defaults to false")
        XCTAssertFalse(releases[0].draft, "missing draft defaults to false")
        XCTAssertTrue(releases[0].assets.isEmpty)
        XCTAssertNil(releases[0].publishedAt)
        XCTAssertEqual(releases[1].assets.count, 1)
        XCTAssertEqual(releases[1].assets[0].name, "openterface-km-firmware-kvmgo-v10002.ota")
    }

    func testDecodeListThrowsWhenRootIsNotArray() {
        XCTAssertThrowsError(try FirmwareRelease.decodeList(from: Data("{\"message\":\"Not Found\"}".utf8)))
    }

    // MARK: - Channel filtering

    func testStableChannelHidesPrereleasesAndDrafts() throws {
        let releases = try decode([
            releaseJSON(tag: "v1.3.0", prerelease: false, assets: [assetJSON("openterface-km-firmware-keymod-plus-v10300.ota")]),
            releaseJSON(tag: "v1.3.1", prerelease: true, assets: [assetJSON("openterface-km-firmware-keymod-plus-v10301.ota")]),
            releaseJSON(tag: "v1.3.2", prerelease: false, draft: true, assets: [assetJSON("openterface-km-firmware-keymod-plus-v10302.ota")])
        ])
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)
        let stable = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodPlus, info: info)
        XCTAssertEqual(stable.entries.map(\.otaVersion), [10300])
        XCTAssertEqual(stable.entries.map(\.isBeta), [false])

        let beta = ReleaseSelector.catalog(releases: releases, channel: .beta, product: .keymodPlus, info: info)
        XCTAssertEqual(beta.entries.map(\.otaVersion), [10301, 10300], "beta channel includes prereleases, never drafts")
        XCTAssertEqual(beta.entries.map(\.isBeta), [true, false])
        XCTAssertEqual(beta.entries.map(\.otaVersion), beta.entries.map(\.otaVersion).sorted(by: >))
    }

    func testDraftIsHiddenInBothChannels() throws {
        let releases = try decode([
            releaseJSON(tag: "v1.2.20", prerelease: true, draft: true, assets: [assetJSON("openterface-km-firmware-keymod-plus-v10220.ota")]),
            releaseJSON(tag: "v1.2.21", prerelease: false, draft: true, assets: [assetJSON("openterface-km-firmware-keymod-plus-v10221.ota")])
        ])
        let info = makeInfo()
        for channel in FirmwareChannel.allCases {
            let catalog = ReleaseSelector.catalog(releases: releases, channel: channel, product: .keymodPlus, info: info)
            XCTAssertTrue(catalog.entries.isEmpty)
        }
    }

    // MARK: - Asset picking

    func testAssetPickingPerHardwareProduct() throws {
        let allAssets = [
            assetJSON("openterface-km-firmware-kvmgo-v10300.ota"),
            assetJSON("openterface-km-firmware-mini-kvm-v10300.ota"),
            assetJSON("openterface-km-firmware-keymod-plus-v10300.ota"),
            assetJSON("openterface-km-firmware-keymod-mini-v10300.ota")
        ]
        let releases = try decode([releaseJSON(tag: "v1.3.0", assets: allAssets)])
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)

        let kvmgo = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .kvmgo, info: makeInfo(hwId: 1, installed: 10215, floor: 10215))
        XCTAssertEqual(kvmgo.entries.first?.asset?.name, "openterface-km-firmware-kvmgo-v10300.ota")

        let miniKvm = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .miniKvm, info: makeInfo(hwId: 2, installed: 10215, floor: 10215))
        XCTAssertEqual(miniKvm.entries.first?.asset?.name, "openterface-km-firmware-mini-kvm-v10300.ota")

        let plus = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodPlus, info: info)
        XCTAssertEqual(plus.entries.first?.asset?.name, "openterface-km-firmware-keymod-plus-v10300.ota")

        let mini = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodMini, info: info)
        XCTAssertEqual(mini.entries.first?.asset?.name, "openterface-km-firmware-keymod-mini-v10300.ota")
    }

    func testAssetPickingIgnoresNonOTAImages() throws {
        let releases = try decode([
            releaseJSON(tag: "v1.3.0", assets: [
                assetJSON("openterface-km-firmware-keymod-plus-v10300.bin"),
                assetJSON("openterface-km-firmware-keymod-plus-v10300.hex"),
                assetJSON("openterface-km-firmware-keymod-plus-v10300.elf"),
                assetJSON("openterface-km-firmware-keymod-plus-v10300.map"),
                assetJSON("openterface-km-firmware-keymod-plus-v10300.ota")
            ])
        ])
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)
        let catalog = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodPlus, info: info)
        XCTAssertEqual(catalog.entries.count, 1)
        XCTAssertEqual(catalog.entries[0].asset?.name, "openterface-km-firmware-keymod-plus-v10300.ota")
        XCTAssertTrue(catalog.entries[0].asset?.name.hasSuffix(".ota") == true)
    }

    func testReleaseWithoutOTAShowsGreyedEntriesInsteadOfDroppingThem() throws {
        // Mirrors today's online releases: only .bin/.hex images, no .ota asset.
        // Bench device: installed=10215, floor=10215. The v0.0.x releases must
        // stay visible in the list but be greyed out (no package, not upgradable).
        let releases = try decode([
            releaseJSON(tag: "v0.0.6", assets: [
                assetJSON("openterface-km-firmware-keymod-plus.bin"),
                assetJSON("openterface-km-firmware-keymod-plus-v1.2.hex")
            ]),
            releaseJSON(tag: "v0.0.5", assets: [
                assetJSON("openterface-km-firmware-kvmgo.hex")
            ]),
            releaseJSON(tag: "nightly", assets: [assetJSON("openterface-km-firmware-keymod-plus.ota")])
        ])
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)
        let catalog = ReleaseSelector.catalog(releases: releases, channel: .beta, product: .keymodPlus, info: info)
        XCTAssertFalse(catalog.isEmpty, "parseable v0.0.x releases stay in the list, the invalid tag is ignored")
        XCTAssertEqual(catalog.entries.map(\.tag), ["v0.0.6", "v0.0.5"])
        XCTAssertEqual(catalog.entries.map(\.otaVersion), [6, 5])
        XCTAssertTrue(catalog.entries.allSatisfy { !$0.hasPackage && $0.asset == nil })
        XCTAssertTrue(catalog.entries.allSatisfy { !$0.isUpgradable })
        XCTAssertTrue(catalog.entries.allSatisfy { $0.status == .upToDate(installed: 10215) })
        XCTAssertTrue(catalog.entries.allSatisfy { OtaText.releaseStatusKey($0) == "This release has no .ota package for this device." })
        XCTAssertFalse(catalog.hasInstallable, "no installable firmware yet -> empty-state hint stays visible")
        XCTAssertEqual(catalog.releasesWithoutPackage, 2)
        XCTAssertNil(catalog.latestAvailable)
        XCTAssertNil(catalog.installedEntry)
    }

    func testCatalogEmptyWhenNoReleaseSurvivesFilters() throws {
        let releases = try decode([
            releaseJSON(tag: "nightly", assets: [assetJSON("openterface-km-firmware-keymod-plus.ota")]),
            releaseJSON(tag: "v1.3.0", draft: true, assets: [assetJSON("openterface-km-firmware-keymod-plus-v10300.ota")]),
            releaseJSON(tag: "v1.3.1", prerelease: true, assets: [assetJSON("openterface-km-firmware-keymod-plus-v10301.ota")])
        ])
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)
        let catalog = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodPlus, info: info)
        XCTAssertTrue(catalog.isEmpty)
        XCTAssertFalse(catalog.hasInstallable)
        XCTAssertEqual(catalog.releasesWithoutPackage, 0)
        XCTAssertNil(catalog.latestAvailable)
    }

    func testReleaseWithOnlyAnotherProductIsIgnoredForThisDevice() throws {
        let releases = try decode([
            releaseJSON(tag: "v1.3.0", assets: [
                assetJSON("openterface-km-firmware-keymod-mini-v10300.ota")
            ])
        ])
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)
        let plus = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodPlus, info: info)
        XCTAssertEqual(plus.entries.count, 1, "v1.3.0 is listed for the picked product but greyed out: no .ota for KeyMod Plus")
        XCTAssertNil(plus.entries.first?.asset)
        XCTAssertFalse(plus.hasInstallable)
        XCTAssertNil(plus.latestAvailable)
        let mini = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodMini, info: info)
        XCTAssertEqual(mini.entries.compactMap(\.asset).map(\.name), ["openterface-km-firmware-keymod-mini-v10300.ota"])
    }

    func testAssetNameMismatchWithTagVersionDoesNotMatch() throws {
        // Asset carries v10215 but the tag is v1.2.16 -> no match for 10216.
        let asset = FirmwareAsset(name: "openterface-km-firmware-keymod-plus-v10215.ota", size: 10, browserDownloadURL: URL(string: "https://example.com/a.ota")!, digest: nil)
        XCTAssertNil(ReleaseSelector.asset(for: .keymodPlus, ota: 10216, in: [asset]))
        XCTAssertEqual(ReleaseSelector.asset(for: .keymodPlus, ota: 10215, in: [asset]), asset)
        XCTAssertEqual(
            ReleaseSelector.expectedAssetName(product: .keymodPlus, ota: 10215),
            "openterface-km-firmware-keymod-plus-v10215.ota"
        )
    }

    // MARK: - Sorting and latest available

    func testEntriesSortedDescendingAndLatestAvailableSkipsNonUpgradable() throws {
        let releases = try decode([
            releaseJSON(tag: "v1.2.15", assets: [assetJSON("openterface-km-firmware-keymod-plus-v10215.ota")]),
            releaseJSON(tag: "v1.3.0", assets: [assetJSON("openterface-km-firmware-keymod-plus-v10300.ota")]),
            releaseJSON(tag: "v0.0.7", assets: [assetJSON("openterface-km-firmware-keymod-plus-v7.ota")]),
            releaseJSON(tag: "v1.2.16", assets: [assetJSON("openterface-km-firmware-keymod-plus-v10216.ota")])
        ])
        // Device at 10215 with a 10217 floor: v1.2.16 is below the floor,
        // v1.3.0 is available, v1.2.15 is current, v0.0.7 is older.
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10217)
        let catalog = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodPlus, info: info)
        XCTAssertEqual(catalog.entries.map(\.otaVersion), [10300, 10216, 10215, 7])
        XCTAssertEqual(catalog.entries.map(\.status), [
            .available,
            .belowFloor(floor: 10217),
            .upToDate(installed: 10215),
            .upToDate(installed: 10215)
        ])
        XCTAssertEqual(catalog.latestAvailable?.otaVersion, 10300)
        XCTAssertEqual(catalog.installedEntry?.otaVersion, 10215)
        XCTAssertTrue(catalog.entries[2].isInstalled)
        XCTAssertFalse(catalog.entries[3].isInstalled, "older versions are upToDate but not the installed one")
        XCTAssertEqual(catalog.entries.map(\.isUpgradable), [true, false, false, false])
    }

    // MARK: - Eligibility

    func testEligibilityRules() {
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)
        XCTAssertEqual(ReleaseSelector.eligibility(ota: 10216, info: info), .available)
        XCTAssertEqual(ReleaseSelector.eligibility(ota: 10215, info: info), .upToDate(installed: 10215))
        XCTAssertEqual(ReleaseSelector.eligibility(ota: 10214, info: info), .upToDate(installed: 10215))
        XCTAssertEqual(ReleaseSelector.eligibility(ota: 6, info: info), .upToDate(installed: 10215))

        let floorBound = makeInfo(hwId: 3, installed: 100, floor: 10215)
        XCTAssertEqual(ReleaseSelector.eligibility(ota: 10214, info: floorBound), .belowFloor(floor: 10215))
        XCTAssertEqual(ReleaseSelector.eligibility(ota: 10215, info: floorBound), .available, "equal to the floor is allowed")
        XCTAssertEqual(ReleaseSelector.eligibility(ota: 10216, info: floorBound), .available)

        // Without device info every entry is shown as available; the UI keeps
        // the action disabled until INFO arrives.
        XCTAssertEqual(ReleaseSelector.eligibility(ota: 1, info: nil), .available)
    }

    func testOnlineReleasesBelowFloorAreAllDisabled() throws {
        // Bench: installed=10215, floor=10215; online releases are v0.0.x (ota 1..6).
        let releases = try decode([
            releaseJSON(tag: "v0.0.6", assets: [assetJSON("openterface-km-firmware-keymod-plus-v6.ota")]),
            releaseJSON(tag: "v0.0.5", assets: [assetJSON("openterface-km-firmware-keymod-plus-v5.ota")])
        ])
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)
        let catalog = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodPlus, info: info)
        XCTAssertEqual(catalog.entries.count, 2)
        XCTAssertTrue(catalog.entries.allSatisfy { $0.status == .upToDate(installed: 10215) })
        XCTAssertNil(catalog.latestAvailable)

        // A device still on an old build sees them as available.
        let oldDevice = makeInfo(hwId: 3, installed: 0, floor: 0)
        let oldCatalog = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodPlus, info: oldDevice)
        XCTAssertEqual(oldCatalog.latestAvailable?.otaVersion, 6)
    }

    // MARK: - Header version pinned to tag

    func testHeaderVersionMustMatchReleaseTagVersion() throws {
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)
        let pkg = makePackage(hwId: 3, fwVersion: 10216)
        let header = try OtaHeader.parse(pkg)
        XCTAssertEqual(header.validateAgainst(info, packageLength: pkg.count, expectedVersion: 10216), OtaProtocol.statusOK)
        XCTAssertEqual(header.validateAgainst(info, packageLength: pkg.count, expectedVersion: 10215), OtaProtocol.statusErrExpectedVersion)
        XCTAssertEqual(header.validateAgainst(info, packageLength: pkg.count, expectedVersion: 10217), OtaProtocol.statusErrExpectedVersion)
        // Omitting expectedVersion keeps the original behaviour.
        XCTAssertEqual(header.validateAgainst(info, packageLength: pkg.count), OtaProtocol.statusOK)
        XCTAssertEqual(header.validateAgainst(info, packageLength: pkg.count, expectedVersion: nil), OtaProtocol.statusOK)
    }

    func testHeaderVersionMismatchKeyIsLocalizedKey() {
        let key = OtaText.headerProblemKey(OtaProtocol.statusErrExpectedVersion)
        XCTAssertTrue(key.contains("does not match the selected release version"))
        XCTAssertEqual(key, OtaText.statusKey(Int(OtaProtocol.statusErrExpectedVersion)))
        XCTAssertFalse(key.contains("unknown"), "must map to a dedicated message, not the unknown-error fallback")
    }

    // MARK: - Releases client (offline transport)

    private func httpResponse(status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(
            url: GitHubReleasesClient.releasesURL,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
    }

    private func fixtureData() throws -> Data {
        try data(from: [
            releaseJSON(tag: "v1.3.0", assets: [assetJSON("openterface-km-firmware-keymod-plus-v10300.ota")])
        ])
    }

    func testClientBuildsGitHubRequest() {
        let request = GitHubReleasesClient.makeRequest()
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/repos/TechxArtisanStudio/Openterface_KM/releases?per_page=30")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-GitHub-Api-Version"), "2022-11-28")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "User-Agent"))
    }

    func testClientCachesSuccessfulResponsesAndRefreshesOnDemand() throws {
        var calls = 0
        let payload = try fixtureData()
        let queue = DispatchQueue(label: "test.releases.queue")
        let client = GitHubReleasesClient(
            transport: { _, completion in
                calls += 1
                completion(payload, self.httpResponse(status: 200), nil)
            },
            cacheDuration: 600,
            now: { Date(timeIntervalSince1970: 1000) },
            callbackQueue: queue
        )
        let first = expectation(description: "first load")
        client.fetchReleases { result in
            if case .failure(let error) = result { XCTFail("unexpected error \(error)") }
            first.fulfill()
        }
        wait(for: [first], timeout: 2)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(client.cachedReleases()?.count, 1)

        // Second call within the cache window must not hit the network.
        let second = expectation(description: "cached load")
        client.fetchReleases { result in
            if case .failure(let error) = result { XCTFail("unexpected error \(error)") }
            second.fulfill()
        }
        wait(for: [second], timeout: 2)
        XCTAssertEqual(calls, 1)

        // Forced refresh hits the network again.
        let third = expectation(description: "forced refresh")
        client.fetchReleases(forceRefresh: true) { _ in third.fulfill() }
        wait(for: [third], timeout: 2)
        XCTAssertEqual(calls, 2)
    }

    func testClientCacheExpires() throws {
        var calls = 0
        let payload = try fixtureData()
        let queue = DispatchQueue(label: "test.releases.queue")
        var currentTime = Date(timeIntervalSince1970: 1000)
        let client = GitHubReleasesClient(
            transport: { _, completion in
                calls += 1
                completion(payload, self.httpResponse(status: 200), nil)
            },
            cacheDuration: 600,
            now: { currentTime },
            callbackQueue: queue
        )
        let first = expectation(description: "first")
        client.fetchReleases { _ in first.fulfill() }
        wait(for: [first], timeout: 2)
        XCTAssertEqual(calls, 1)

        currentTime = Date(timeIntervalSince1970: 1000 + 601)
        XCTAssertNil(client.cachedReleases())
        let second = expectation(description: "expired")
        client.fetchReleases { _ in second.fulfill() }
        wait(for: [second], timeout: 2)
        XCTAssertEqual(calls, 2)
    }

    func testClientMapsRateLimitError() throws {
        let reset = Date(timeIntervalSince1970: 1_767_225_600)
        let body = Data("{\"message\":\"API rate limit exceeded for 203.0.113.1.\"}".utf8)
        let result = GitHubReleasesClient.process(
            data: body,
            response: httpResponse(status: 403, headers: [
                "x-ratelimit-remaining": "0",
                "x-ratelimit-reset": "1767225600"
            ]),
            error: nil
        )
        guard case .failure(let error) = result else {
            return XCTFail("expected rate limit failure")
        }
        XCTAssertEqual(error, .rateLimited(reset: reset))
        XCTAssertEqual(error.rateLimitReset, reset)
    }

    func testClientMapsHTTPAndNetworkAndDecodingErrors() {
        let http = GitHubReleasesClient.process(
            data: Data("{\"message\":\"Not Found\"}".utf8),
            response: httpResponse(status: 404),
            error: nil
        )
        XCTAssertEqual(http, .failure(.http(status: 404, message: "Not Found")))

        let forbidden = GitHubReleasesClient.process(
            data: Data("{\"message\":\"Forbidden\"}".utf8),
            response: httpResponse(status: 403, headers: ["x-ratelimit-remaining": "59"]),
            error: nil
        )
        XCTAssertEqual(forbidden, .failure(.http(status: 403, message: "Forbidden")))

        let serverError = GitHubReleasesClient.process(data: Data(), response: httpResponse(status: 502), error: nil)
        XCTAssertEqual(serverError, .failure(.http(status: 502, message: nil)))

        let network = GitHubReleasesClient.process(
            data: nil,
            response: nil,
            error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        )
        if case .failure(.network) = network {} else {
            XCTFail("expected network failure, got \(network)")
        }

        let decoding = GitHubReleasesClient.process(
            data: Data("{\"message\":\"oops\"}".utf8),
            response: httpResponse(status: 200),
            error: nil
        )
        if case .failure(.decoding) = decoding {} else {
            XCTFail("expected decoding failure, got \(decoding)")
        }
    }

    func testClientKeepsCacheWhenRefreshFails() throws {
        var fail = false
        let payload = try fixtureData()
        let queue = DispatchQueue(label: "test.releases.queue")
        let client = GitHubReleasesClient(
            transport: { _, completion in
                if fail {
                    completion(nil, nil, NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
                } else {
                    completion(payload, self.httpResponse(status: 200), nil)
                }
            },
            cacheDuration: 600,
            now: { Date(timeIntervalSince1970: 1000) },
            callbackQueue: queue
        )
        let first = expectation(description: "load")
        client.fetchReleases { _ in first.fulfill() }
        wait(for: [first], timeout: 2)

        fail = true
        let refresh = expectation(description: "refresh")
        client.fetchReleases(forceRefresh: true) { result in
            if case .failure(.network) = result {} else {
                XCTFail("expected network failure, got \(result)")
            }
            refresh.fulfill()
        }
        wait(for: [refresh], timeout: 2)
        XCTAssertEqual(client.cachedReleases()?.count, 1, "stale cache remains available after a failed refresh")
    }

    // MARK: - Asset verification / downloader

    func testAssetVerifierChecksSizeAndSHA256Digest() {
        let data = Data("abc".utf8)
        XCTAssertEqual(FirmwareAssetVerifier.sha256Hex(data), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(FirmwareAssetVerifier.verify(data: data, expectedSize: 3, digest: nil), .ok)
        XCTAssertEqual(
            FirmwareAssetVerifier.verify(
                data: data,
                expectedSize: 3,
                digest: "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
            ),
            .ok
        )
        XCTAssertEqual(
            FirmwareAssetVerifier.verify(
                data: data,
                expectedSize: 3,
                digest: "sha256:BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"
            ),
            .ok,
            "digest comparison is case-insensitive"
        )
        XCTAssertEqual(
            FirmwareAssetVerifier.verify(data: data, expectedSize: 3, digest: "sha256:0000"),
            .digestMismatch
        )
        XCTAssertEqual(
            FirmwareAssetVerifier.verify(data: data, expectedSize: 4, digest: nil),
            .sizeMismatch(expected: 4, actual: 3)
        )
        XCTAssertEqual(
            FirmwareAssetVerifier.verify(data: data, expectedSize: 0, digest: nil),
            .ok,
            "unknown size (0) skips the size check"
        )
    }

    // MARK: - Release status text

    func testReleaseStatusTextCoversAllStates() {
        let asset = FirmwareAsset(
            name: "openterface-km-firmware-keymod-plus-v10216.ota",
            size: 1,
            browserDownloadURL: URL(string: "https://example.com/a.ota")!,
            digest: nil
        )
        let release = FirmwareRelease(
            tagName: "v1.2.16", name: nil, body: nil, publishedAt: nil,
            prerelease: false, draft: false, htmlURL: nil, assets: [asset]
        )
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)

        let available = ReleaseEntry(release: release, otaVersion: 10216, product: .keymodPlus, asset: asset, status: .available)
        XCTAssertNil(OtaText.releaseStatusKey(available))

        let current = ReleaseEntry(release: release, otaVersion: 10215, product: .keymodPlus, asset: asset, status: .upToDate(installed: 10215))
        XCTAssertEqual(OtaText.releaseStatusKey(current), "This version is already installed.")

        let older = ReleaseEntry(release: release, otaVersion: 10214, product: .keymodPlus, asset: asset, status: .upToDate(installed: 10215))
        XCTAssertEqual(OtaText.releaseStatusKey(older), "Not newer than the installed version.")

        let below = ReleaseEntry(release: release, otaVersion: 10214, product: .keymodPlus, asset: asset, status: .belowFloor(floor: 10215))
        XCTAssertEqual(OtaText.releaseStatusKey(below), "Below the device's rollback floor. The device would reject this package.")

        // No .ota asset for the product: greyed out even if the version itself
        // would be eligible.
        let missing = ReleaseEntry(release: release, otaVersion: 10216, product: .keymodPlus, asset: nil, status: .available)
        XCTAssertFalse(missing.hasPackage)
        XCTAssertFalse(missing.isUpgradable)
        XCTAssertEqual(OtaText.releaseStatusKey(missing), "This release has no .ota package for this device.")

        XCTAssertEqual(ReleaseSelector.eligibility(ota: 10216, info: info), .available)
    }

    // MARK: - End-to-end selection with decoded JSON

    func testCatalogPipelineFromGitHubJSONFixture() throws {
        let releases = try decode([
            releaseJSON(tag: "v1.4.0", prerelease: true, assets: [
                assetJSON("openterface-km-firmware-keymod-plus-v10400.ota"),
                assetJSON("openterface-km-firmware-keymod-mini-v10400.ota")
            ], body: "Beta 1"),
            releaseJSON(tag: "v1.3.0", prerelease: false, assets: [
                assetJSON("openterface-km-firmware-keymod-plus-v10300.ota"),
                assetJSON("openterface-km-firmware-keymod-plus-v10300.bin"),
                assetJSON("openterface-km-firmware-keymod-plus-v10300.hex")
            ], body: "Stable"),
            releaseJSON(tag: "v1.2.14", prerelease: false, assets: [
                assetJSON("openterface-km-firmware-keymod-plus-v10214.bin")
            ])
        ])
        // Bench device: installed=10215, floor=10215 -> v1.3.0 and v1.4.0 available.
        let info = makeInfo(hwId: 3, installed: 10215, floor: 10215)

        let stable = ReleaseSelector.catalog(releases: releases, channel: .stable, product: .keymodPlus, info: info)
        XCTAssertEqual(stable.entries.map(\.tag), ["v1.3.0", "v1.2.14"], "v1.2.14 has only a .bin asset and stays listed greyed out")
        XCTAssertEqual(stable.entries.map(\.hasPackage), [true, false])
        XCTAssertEqual(stable.entries.map(\.isUpgradable), [true, false])
        XCTAssertEqual(stable.latestAvailable?.otaVersion, 10300)
        XCTAssertEqual(stable.releasesWithoutPackage, 1)
        XCTAssertTrue(stable.hasInstallable)

        let beta = ReleaseSelector.catalog(releases: releases, channel: .beta, product: .keymodPlus, info: info)
        XCTAssertEqual(beta.entries.map(\.tag), ["v1.4.0", "v1.3.0", "v1.2.14"])
        XCTAssertEqual(beta.entries.map(\.isBeta), [true, false, false])
        XCTAssertEqual(beta.entries.map(\.hasPackage), [true, true, false])
        XCTAssertEqual(beta.latestAvailable?.otaVersion, 10400)

        let betaMini = ReleaseSelector.catalog(releases: releases, channel: .beta, product: .keymodMini, info: info)
        XCTAssertEqual(betaMini.entries.map(\.tag), ["v1.4.0", "v1.3.0", "v1.2.14"])
        XCTAssertEqual(betaMini.entries.compactMap(\.asset).map(\.name), ["openterface-km-firmware-keymod-mini-v10400.ota"])
        XCTAssertEqual(betaMini.releasesWithoutPackage, 2)
        XCTAssertEqual(betaMini.latestAvailable?.otaVersion, 10400)
    }
}

// MARK: - Downloader tests with a mock URLProtocol

private final class MockDownloadURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (HTTPURLResponse?, Data?))?
    static var requests: [URLRequest] = []
    private static let lock = NSLock()

    static func reset(handler: @escaping (URLRequest) -> (HTTPURLResponse?, Data?)) {
        lock.lock()
        Self.handler = handler
        requests = []
        lock.unlock()
    }

    static func recordedRequests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let handler = Self.handler
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = handler(request)
        if let response {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        if let data {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class OtaDownloaderTests: XCTestCase {

    private func makeAsset(size: Int, digest: String? = nil) -> FirmwareAsset {
        FirmwareAsset(
            name: "openterface-km-firmware-keymod-plus-v10216.ota",
            size: size,
            browserDownloadURL: URL(string: "https://github.com/TechxArtisanStudio/Openterface_KM/releases/download/v1.2.16/openterface-km-firmware-keymod-plus-v10216.ota")!,
            digest: digest
        )
    }

    private func makeConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDownloadURLProtocol.self]
        return config
    }

    private func httpResponse(for request: URLRequest, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/octet-stream"]
        )!
    }

    func testDownloaderStreamsDataAndReportsProgress() {
        let payload = Data(repeating: 0x5A, count: 64)
        MockDownloadURLProtocol.reset { request in
            (self.httpResponse(for: request, status: 200), payload)
        }
        let downloader = FirmwareAssetDownloader(asset: makeAsset(size: payload.count), configuration: makeConfiguration())
        let done = expectation(description: "download")
        var progressValues: [Int] = []
        downloader.start(
            progress: { received, _ in progressValues.append(received) },
            completion: { result in
                switch result {
                case .success(let data):
                    XCTAssertEqual(data, payload)
                case .failure(let error):
                    XCTFail("unexpected failure \(error)")
                }
                done.fulfill()
            }
        )
        wait(for: [done], timeout: 5)
        XCTAssertEqual(progressValues.last, payload.count)
        XCTAssertEqual(MockDownloadURLProtocol.recordedRequests().count, 1)
    }

    func testDownloaderRetriesOnceOnSizeMismatch() {
        let good = Data(repeating: 0x11, count: 32)
        let bad = Data(repeating: 0x22, count: 16)
        var attempt = 0
        MockDownloadURLProtocol.reset { request in
            attempt += 1
            let body = attempt == 1 ? bad : good
            return (self.httpResponse(for: request, status: 200), body)
        }
        let downloader = FirmwareAssetDownloader(asset: makeAsset(size: 32), configuration: makeConfiguration())
        let done = expectation(description: "retry")
        downloader.start(progress: { _, _ in }, completion: { result in
            switch result {
            case .success(let data):
                XCTAssertEqual(data, good)
            case .failure(let error):
                XCTFail("unexpected failure \(error)")
            }
            done.fulfill()
        })
        wait(for: [done], timeout: 5)
        XCTAssertEqual(MockDownloadURLProtocol.recordedRequests().count, 2)
    }

    func testDownloaderFailsAfterSecondSizeMismatch() {
        MockDownloadURLProtocol.reset { request in
            (self.httpResponse(for: request, status: 200), Data(repeating: 0, count: 10))
        }
        let downloader = FirmwareAssetDownloader(asset: makeAsset(size: 32), configuration: makeConfiguration())
        let done = expectation(description: "size mismatch")
        downloader.start(progress: { _, _ in }, completion: { result in
            XCTAssertEqual(result, .failure(.sizeMismatch(expected: 32, actual: 10)))
            done.fulfill()
        })
        wait(for: [done], timeout: 5)
        XCTAssertEqual(MockDownloadURLProtocol.recordedRequests().count, 2)
    }

    func testDownloaderRejectsDigestMismatch() {
        let payload = Data("abc".utf8)
        MockDownloadURLProtocol.reset { request in
            (self.httpResponse(for: request, status: 200), payload)
        }
        let asset = makeAsset(size: 3, digest: "sha256:0000")
        let downloader = FirmwareAssetDownloader(asset: asset, configuration: makeConfiguration())
        let done = expectation(description: "digest")
        downloader.start(progress: { _, _ in }, completion: { result in
            XCTAssertEqual(result, .failure(.digestMismatch))
            done.fulfill()
        })
        wait(for: [done], timeout: 5)
    }

    func testDownloaderMapsHTTPError() {
        MockDownloadURLProtocol.reset { request in
            (self.httpResponse(for: request, status: 404), Data())
        }
        let downloader = FirmwareAssetDownloader(asset: makeAsset(size: 10), configuration: makeConfiguration())
        let done = expectation(description: "http")
        downloader.start(progress: { _, _ in }, completion: { result in
            XCTAssertEqual(result, .failure(.http(status: 404)))
            done.fulfill()
        })
        wait(for: [done], timeout: 5)
    }

    func testDownloaderSupportsCancellation() {
        let payload = Data(repeating: 0x7F, count: 1024)
        MockDownloadURLProtocol.reset { request in
            (self.httpResponse(for: request, status: 200), payload)
        }
        let downloader = FirmwareAssetDownloader(asset: makeAsset(size: payload.count), configuration: makeConfiguration())
        let done = expectation(description: "cancel")
        downloader.start(progress: { _, _ in }, completion: { result in
            if case .failure(.cancelled) = result {
                done.fulfill()
            } else if case .success = result {
                // Very fast mock: cancellation may race with completion; the
                // test only asserts that the completion fires exactly once.
                done.fulfill()
            } else {
                XCTFail("unexpected result \(result)")
                done.fulfill()
            }
        })
        downloader.cancel()
        wait(for: [done], timeout: 5)
    }
}
