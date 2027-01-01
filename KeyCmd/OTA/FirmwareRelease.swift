// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: Copyright (C) 2025-2026 Openterface KeyCmd contributors
// See LICENSE for the full license text.

import Foundation
import CryptoKit

/// Update channel shown on the Firmware Update page.
///
/// Beta builds are published as GitHub pre-releases (`prerelease == true`);
/// the tag has no suffix, so the channel filter must use the flag.
enum FirmwareChannel: String, CaseIterable, Identifiable {
    case stable
    case beta

    var id: String { rawValue }
}

/// Product identity used to pick the right `.ota` asset out of a release.
///
/// Mapping from the OTA INFO `hw_id`:
///   1 -> kvmgo, 2 -> mini-kvm, 3 -> keymod-plus / keymod-mini.
/// `keymod-plus` and `keymod-mini` share hw_id 3, so the user picks which
/// one they own (default `keymod-plus`).
enum FirmwareProduct: String, CaseIterable, Identifiable {
    case kvmgo
    case miniKvm = "mini-kvm"
    case keymodPlus = "keymod-plus"
    case keymodMini = "keymod-mini"

    var id: String { rawValue }

    /// Product token used in release asset names.
    var assetKey: String { rawValue }

    var hwId: UInt8 {
        switch self {
        case .kvmgo: return 1
        case .miniKvm: return 2
        case .keymodPlus, .keymodMini: return 3
        }
    }

    var displayName: String {
        switch self {
        case .kvmgo: return "KVM-GO"
        case .miniKvm: return "Mini-KVM"
        case .keymodPlus: return "KeyMod Plus"
        case .keymodMini: return "KeyMod Mini"
        }
    }

    /// Products that can run on a device reporting `hw_id`.
    static func products(forHwId hwId: UInt8) -> [FirmwareProduct] {
        switch hwId {
        case 1:
            return [.kvmgo]
        case 2:
            return [.miniKvm]
        case 3:
            return [.keymodPlus, .keymodMini]
        default:
            return []
        }
    }

    static func defaultProduct(forHwId hwId: UInt8) -> FirmwareProduct? {
        products(forHwId: hwId).first
    }
}

/// One downloadable release asset (`.ota` package).
struct FirmwareAsset: Equatable {
    let name: String
    let size: Int
    let browserDownloadURL: URL
    /// Optional GitHub asset digest, e.g. `sha256:<hex>`.
    let digest: String?
}

extension FirmwareAsset: Decodable {
    private enum CodingKeys: String, CodingKey {
        case name
        case size
        case browserDownloadURL = "browser_download_url"
        case digest
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        let urlString = try container.decodeIfPresent(String.self, forKey: .browserDownloadURL) ?? ""
        guard !name.isEmpty, let url = URL(string: urlString), url.scheme != nil else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Release asset is missing a name or browser_download_url"
                )
            )
        }
        self.name = name
        self.size = try container.decodeIfPresent(Int.self, forKey: .size) ?? 0
        self.browserDownloadURL = url
        self.digest = try container.decodeIfPresent(String.self, forKey: .digest)
    }
}

/// One GitHub release of the firmware repository.
///
/// Decoding is intentionally lenient: missing fields (for example `prerelease`
/// or `assets`) fall back to safe defaults and malformed entries are skipped
/// by `decodeList(from:)` instead of failing the whole list.
struct FirmwareRelease: Equatable {
    let tagName: String
    let name: String?
    let body: String?
    let publishedAt: Date?
    let prerelease: Bool
    let draft: Bool
    let htmlURL: URL?
    let assets: [FirmwareAsset]
}

extension FirmwareRelease: Decodable {
    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case publishedAt = "published_at"
        case prerelease
        case draft
        case htmlURL = "html_url"
        case assets
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tagName = try container.decodeIfPresent(String.self, forKey: .tagName) ?? ""
        name = try container.decodeIfPresent(String.self, forKey: .name)
        body = try container.decodeIfPresent(String.self, forKey: .body)
        let publishedString = try container.decodeIfPresent(String.self, forKey: .publishedAt)
        publishedAt = FirmwareRelease.decodeDate(publishedString)
        prerelease = try container.decodeIfPresent(Bool.self, forKey: .prerelease) ?? false
        draft = try container.decodeIfPresent(Bool.self, forKey: .draft) ?? false
        htmlURL = (try container.decodeIfPresent(String.self, forKey: .htmlURL)).flatMap { URL(string: $0) }
        let lossyAssets = try container.decodeIfPresent([LossyDecodable<FirmwareAsset>].self, forKey: .assets) ?? []
        assets = lossyAssets.compactMap(\.value)
    }

    /// Decodes the GitHub `/releases` JSON array, skipping individual entries
    /// that fail to decode. Throws only when the payload is not a JSON array.
    static func decodeList(from data: Data) throws -> [FirmwareRelease] {
        let lossy = try JSONDecoder().decode([LossyDecodable<FirmwareRelease>].self, from: data)
        return lossy.compactMap(\.value)
    }

    static func decodeDate(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
}

/// Wraps a value whose decoding may fail, turning the failure into `nil`.
private struct LossyDecodable<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

/// Errors surfaced while loading the release list from GitHub.
enum ReleasesError: Error, Equatable {
    case rateLimited(reset: Date?)
    case http(status: Int, message: String?)
    case network(String)
    case decoding(String)

    /// Time at which the unauthenticated GitHub API quota resets, if known.
    var rateLimitReset: Date? {
        if case .rateLimited(let reset) = self { return reset }
        return nil
    }

    /// Technical detail shown under the localized message.
    var detail: String? {
        switch self {
        case .rateLimited:
            return nil
        case .http(let status, let message):
            if let message, !message.isEmpty { return "HTTP \(status): \(message)" }
            return "HTTP \(status)"
        case .network(let message):
            return message
        case .decoding(let message):
            return message
        }
    }
}

/// Loads `GET /repos/TechxArtisanStudio/Openterface_KM/releases?per_page=30`.
///
/// The unauthenticated API is limited to 60 requests per hour per IP, so a
/// successful response is cached in memory for 10 minutes and callers only
/// hit the network on first load or an explicit refresh. Responses are
/// delivered on the configured callback queue (the main queue by default).
final class GitHubReleasesClient {
    static let shared = GitHubReleasesClient()
    static let repository = "TechxArtisanStudio/Openterface_KM"
    static let releasesURL = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=30")!
    static let defaultCacheDuration: TimeInterval = 600

    /// Minimal HTTP transport so tests can run without network access.
    typealias Transport = (URLRequest, @escaping (Data?, HTTPURLResponse?, Error?) -> Void) -> Void

    private let transport: Transport
    private let cacheDuration: TimeInterval
    private let now: () -> Date
    private let callbackQueue: DispatchQueue
    private let lock = NSLock()
    private var cache: (releases: [FirmwareRelease], fetchedAt: Date)?

    init(
        transport: @escaping Transport = GitHubReleasesClient.defaultTransport,
        cacheDuration: TimeInterval = GitHubReleasesClient.defaultCacheDuration,
        now: @escaping () -> Date = Date.init,
        callbackQueue: DispatchQueue = .main
    ) {
        self.transport = transport
        self.cacheDuration = cacheDuration
        self.now = now
        self.callbackQueue = callbackQueue
    }

    static func defaultTransport(
        _ request: URLRequest,
        _ completion: @escaping (Data?, HTTPURLResponse?, Error?) -> Void
    ) {
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            completion(data, response as? HTTPURLResponse, error)
        }
        task.resume()
    }

    static func makeRequest(url: URL = GitHubReleasesClient.releasesURL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("KeyCmd-iOS", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Cached releases when the cache is still fresh, otherwise nil.
    func cachedReleases() -> [FirmwareRelease]? {
        lock.lock()
        defer { lock.unlock() }
        guard let cache else { return nil }
        guard now().timeIntervalSince(cache.fetchedAt) < cacheDuration else { return nil }
        return cache.releases
    }

    func fetchReleases(
        forceRefresh: Bool = false,
        completion: @escaping (Result<[FirmwareRelease], ReleasesError>) -> Void
    ) {
        if !forceRefresh, let cached = cachedReleases() {
            callbackQueue.async { completion(.success(cached)) }
            return
        }
        let queue = callbackQueue
        let request = Self.makeRequest()
        transport(request) { [weak self] data, response, error in
            let result = Self.process(data: data, response: response, error: error)
            if case .success(let releases) = result, let self {
                self.lock.lock()
                self.cache = (releases, self.now())
                self.lock.unlock()
            }
            queue.async { completion(result) }
        }
    }

    /// Maps an HTTP response to a release list or a typed error.
    static func process(
        data: Data?,
        response: HTTPURLResponse?,
        error: Error?
    ) -> Result<[FirmwareRelease], ReleasesError> {
        if let error {
            return .failure(.network(error.localizedDescription))
        }
        guard let response else {
            return .failure(.network("No response from GitHub"))
        }
        let status = response.statusCode
        let message = data.flatMap(apiErrorMessage)
        if status == 429 || (status == 403 && isRateLimited(response: response, message: message)) {
            return .failure(.rateLimited(reset: rateLimitReset(response: response)))
        }
        guard (200..<300).contains(status) else {
            return .failure(.http(status: status, message: message))
        }
        guard let data, !data.isEmpty else {
            return .failure(.decoding("Empty response from GitHub"))
        }
        do {
            return .success(try FirmwareRelease.decodeList(from: data))
        } catch {
            return .failure(.decoding(error.localizedDescription))
        }
    }

    private static func isRateLimited(response: HTTPURLResponse, message: String?) -> Bool {
        let remaining = response.value(forHTTPHeaderField: "x-ratelimit-remaining")
        if remaining == "0" { return true }
        if let message, message.lowercased().contains("rate limit") { return true }
        return false
    }

    private static func rateLimitReset(response: HTTPURLResponse) -> Date? {
        guard let raw = response.value(forHTTPHeaderField: "x-ratelimit-reset"),
              let seconds = TimeInterval(raw) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func apiErrorMessage(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object["message"] as? String
    }
}

/// Result of validating downloaded package bytes against the release asset.
enum FirmwareAssetCheck: Equatable {
    case ok
    case sizeMismatch(expected: Int, actual: Int)
    case digestMismatch
}

/// Pure validation helpers for downloaded `.ota` bytes.
enum FirmwareAssetVerifier {
    static func verify(data: Data, expectedSize: Int, digest: String?) -> FirmwareAssetCheck {
        if expectedSize > 0 && data.count != expectedSize {
            return .sizeMismatch(expected: expectedSize, actual: data.count)
        }
        if let digest, !digest.isEmpty {
            let parts = digest.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "sha256" {
                let expected = parts[1].lowercased()
                if sha256Hex(data) != expected {
                    return .digestMismatch
                }
            }
        }
        return .ok
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum FirmwareDownloadError: Error, Equatable {
    case cancelled
    case http(status: Int)
    case sizeMismatch(expected: Int, actual: Int)
    case digestMismatch
    case network(String)

    var detail: String? {
        switch self {
        case .cancelled:
            return nil
        case .http(let status):
            return "HTTP \(status)"
        case .sizeMismatch(let expected, let actual):
            return "expected \(expected) bytes, got \(actual) bytes"
        case .digestMismatch:
            return "SHA-256 digest mismatch"
        case .network(let message):
            return message
        }
    }
}

/// Streams one release asset into memory with progress and cancellation.
///
/// `browser_download_url` answers with a 302 to `objects.githubusercontent.com`;
/// `URLSession` follows the redirect automatically. The payload is a whole
/// `.ota` package of roughly 150 KB, small enough to keep in memory. When the
/// received byte count differs from the asset's declared `size`, the download
/// is retried once before failing.
final class FirmwareAssetDownloader: NSObject, URLSessionDataDelegate {
    private let asset: FirmwareAsset
    private let timeout: TimeInterval
    private let retryOnSizeMismatch: Bool
    private let configuration: URLSessionConfiguration?

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var attempt = 0
    private var progress: ((Int, Int) -> Void)?
    private var completion: ((Result<Data, FirmwareDownloadError>) -> Void)?

    private let lock = NSLock()
    private var isFinished = false
    private var isCancelled = false

    init(
        asset: FirmwareAsset,
        timeout: TimeInterval = 45,
        retryOnSizeMismatch: Bool = true,
        configuration: URLSessionConfiguration? = nil
    ) {
        self.asset = asset
        self.timeout = timeout
        self.retryOnSizeMismatch = retryOnSizeMismatch
        self.configuration = configuration
        super.init()
    }

    func start(
        progress: @escaping (Int, Int) -> Void,
        completion: @escaping (Result<Data, FirmwareDownloadError>) -> Void
    ) {
        lock.lock()
        self.progress = progress
        self.completion = completion
        lock.unlock()

        let config: URLSessionConfiguration
        if let configuration {
            config = configuration
        } else {
            let ephemeral = URLSessionConfiguration.ephemeral
            ephemeral.timeoutIntervalForRequest = timeout
            config = ephemeral
        }
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        let newSession = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        session = newSession
        launchTask(on: newSession)
    }

    func cancel() {
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        isCancelled = true
        let currentTask = task
        lock.unlock()
        currentTask?.cancel()
    }

    private func launchTask(on session: URLSession) {
        var request = URLRequest(url: asset.browserDownloadURL)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let newTask = session.dataTask(with: request)
        lock.lock()
        task = newTask
        lock.unlock()
        newTask.resume()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            completionHandler(.cancel)
            finish(.failure(.http(status: http.statusCode)))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        let received = buffer.count
        let total = asset.size > 0 ? asset.size : max(received, 1)
        progress?(received, total)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let nsError = error as NSError
            lock.lock()
            let cancelled = isCancelled
            lock.unlock()
            if cancelled || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) {
                finish(.failure(.cancelled))
            } else {
                finish(.failure(.network(error.localizedDescription)))
            }
            return
        }
        switch FirmwareAssetVerifier.verify(data: buffer, expectedSize: asset.size, digest: asset.digest) {
        case .ok:
            finish(.success(buffer))
        case .sizeMismatch:
            if retryOnSizeMismatch && attempt == 0 {
                attempt += 1
                buffer.removeAll(keepingCapacity: true)
                progress?(0, max(asset.size, 1))
                launchTask(on: session)
            } else {
                finish(.failure(.sizeMismatch(expected: asset.size, actual: buffer.count)))
            }
        case .digestMismatch:
            finish(.failure(.digestMismatch))
        }
    }

    private func finish(_ result: Result<Data, FirmwareDownloadError>) {
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        isFinished = true
        let callback = completion
        completion = nil
        progress = nil
        let openSession = session
        lock.unlock()
        openSession?.finishTasksAndInvalidate()
        callback?(result)
    }
}
