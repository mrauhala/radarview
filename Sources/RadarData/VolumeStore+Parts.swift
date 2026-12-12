import Foundation
import RadarCore
import Synchronization

/// The local files of a (possibly multi-part) volume after `VolumeStore.fetchParts(of:)`.
public struct FetchedParts: Sendable {
    public struct File: Sendable, Hashable {
        public var part: VolumePart
        public var url: URL
    }
    public var reference: VolumeReference
    /// Local files of the parts that could be fetched, in the order of `reference.allParts`.
    public var files: [File]
    /// Parts the server does not have (HTTP 404/410): not published (yet), or a quantity this radar lacks.
    public var missing: [VolumePart]
    /// Bytes downloaded by this call (0 when everything came from the cache).
    public var downloadedBytes: Int
}

/// A volume read from all its parts, with what is missing or had to be worked around.
public struct AssembledVolume: Sendable {
    public var volume: RadarVolume
    public var reference: VolumeReference
    /// Parts the server did not have.
    public var missingParts: [VolumePart]
    /// Unreadable files, duplicate moments, files of another radar.
    public var issues: [MergeIssue]
    /// The source considers the volume complete and every part was fetched.
    public var isComplete: Bool { reference.isComplete && missingParts.isEmpty }
}

extension VolumeStore {
    /// Default limit on concurrent part downloads. HTTP/1.1 hosts (S3) open one connection per transfer;
    /// `RadarHTTP.session` allows 8 per host, so 6 leaves room for listings.
    public static let defaultPartConcurrency = 6

    /// Downloads every part of `reference` (at most `maxConcurrent` at a time), reusing cached files.
    ///
    /// Parts answered with 404 or 410 are returned in `missing` instead of failing the volume. A part whose
    /// transfer is cut short or whose connection drops is tried once more; any other error (or a second
    /// failure) cancels the remaining transfers and is thrown. `progress` gets the aggregate fraction 0…1,
    /// weighted by part size when every size is known; it ends with 1.
    public nonisolated func fetchParts(of reference: VolumeReference, maxConcurrent: Int = defaultPartConcurrency,
                                       progress: (@Sendable (Double) -> Void)? = nil) async throws -> FetchedParts {
        let parts = reference.allParts
        let tracker = AggregateProgress(parts: parts, handler: progress)
        let limit = max(1, maxConcurrent)
        let outcomes = try await withThrowingTaskGroup(of: (Int, PartOutcome).self) { group in
            var results = [PartOutcome?](repeating: nil, count: parts.count)
            var next = 0
            func addNext() {
                guard next < parts.count else { return }
                let index = next
                next += 1
                group.addTask { (index, try await self.fetchPart(parts[index], index: index, of: reference, tracker: tracker)) }
            }
            for _ in 0..<min(limit, parts.count) { addNext() }
            while let (index, outcome) = try await group.next() {
                results[index] = outcome
                addNext()
            }
            return results
        }
        var files: [FetchedParts.File] = []
        var missing: [VolumePart] = []
        var downloaded = 0
        for (part, outcome) in zip(parts, outcomes) {
            switch outcome {
            case .fetched(let url, let bytes)?:
                files.append(FetchedParts.File(part: part, url: url))
                downloaded += bytes
            case .missing?, nil:
                missing.append(part)
            }
        }
        tracker.finish()
        return FetchedParts(reference: reference, files: files, missing: missing, downloadedBytes: downloaded)
    }

    /// Downloads the parts of `reference` and reads them into one volume: a single file with
    /// `ODIMReader.read`, several with `ODIMReader.readMerged` (nominal time = the reference's), NEXRAD
    /// real-time chunks with `NEXRADReader.read(chunks:)` (complete sweeps only until the end chunk). Reading runs
    /// off the actor. An IRIS volume takes the reference's site id (`VolumeReference.sourceSiteID`). Throws when no
    /// part could be fetched or read.
    public nonisolated func volume(for reference: VolumeReference, quantities: Set<Quantity>? = nil,
                                   maxConcurrent: Int = defaultPartConcurrency,
                                   progress: (@Sendable (Double) -> Void)? = nil) async throws -> AssembledVolume {
        let fetched = try await fetchParts(of: reference, maxConcurrent: maxConcurrent, progress: progress)
        guard !fetched.files.isEmpty else {
            throw RadarDataError.httpStatus(code: 404, url: reference.url,
                                            detail: "none of the \(reference.allParts.count) parts is available")
        }
        try Task.checkCancellation()
        let urls = fetched.files.map(\.url)
        let multiPart = reference.isMultiPart
        let nominal = reference.nominalTime
        let merged = try await Task.detached(priority: .userInitiated) { () throws -> MergedVolume in
            // NEXRAD real-time chunks are pieces of one Level II stream, not files to merge.
            if multiPart, NEXRADReader.isChunkSet(urls) {
                return MergedVolume(volume: try NEXRADReader.read(chunks: urls, quantities: quantities),
                                    sourceCount: urls.count)
            }
            // Cached files that cannot be read are deleted, so the next open downloads them again.
            if multiPart {
                let merged: MergedVolume
                do {
                    merged = try ODIMReader.readMerged(urls: urls, quantities: quantities, nominalTime: nominal)
                } catch {
                    for url in urls { self.discardUnreadable(url) }
                    throw error
                }
                for case .unreadable(let file, _) in merged.issues {
                    for url in urls where url.lastPathComponent == file { self.discardUnreadable(url) }
                }
                return merged
            }
            do {
                let volume = try ODIMReader.read(url: urls[0], quantities: quantities)
                // A damaged moment (left out, recorded on its sweep): this time's volume is used as it is, and the
                // next open downloads the file again.
                if volume.sweeps.contains(where: { $0.attributes[ODIMReader.undecodableAttribute] != nil }) {
                    self.discardUnreadable(urls[0])
                }
                return MergedVolume(volume: volume)
            } catch {
                self.discardUnreadable(urls[0])
                throw error
            }
        }.value
        return AssembledVolume(volume: IRISReader.adoptingSiteID(reference.sourceSiteID, for: merged.volume), reference: reference,
                               missingParts: fetched.missing, issues: merged.issues)
    }

    enum PartOutcome: Sendable {
        case fetched(URL, downloadedBytes: Int)
        case missing
    }

    private nonisolated func fetchPart(_ part: VolumePart, index: Int, of reference: VolumeReference,
                                       tracker: AggregateProgress) async throws -> PartOutcome {
        let wasCached = part.url.isFileURL || FileManager.default.fileExists(atPath: cacheURL(for: part, of: reference).path)
        var attempt = 0
        while true {
            do {
                let url = try await localURL(for: part, of: reference) { tracker.update(index, $0) }
                tracker.update(index, 1)
                let bytes = wasCached ? 0 : ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                return .fetched(url, downloadedBytes: bytes)
            } catch let RadarDataError.httpStatus(code, _, _) where code == 404 || code == 410 {
                tracker.update(index, 1)
                return .missing
            } catch {
                guard attempt == 0, Self.isRetryable(error), !Task.isCancelled else { throw error }
                attempt += 1
                tracker.update(index, 0)
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Cut-short bodies, dropped connections and timeouts are worth one more try.
    nonisolated static func isRetryable(_ error: any Error) -> Bool {
        if case RadarDataError.invalidResponse(_, let reason) = error { return reason.hasPrefix("truncated") }
        if let url = error as? URLError {
            return [.networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet].contains(url.code)
        }
        return false
    }
}

/// Combines per-part fractions into one 0…1 value, weighted by size when every size is known.
final class AggregateProgress: Sendable {
    private struct State {
        var fractions: [Double]
        var last = -1.0
    }
    private let weights: [Double]
    private let total: Double
    private let state: Mutex<State>
    private let handler: (@Sendable (Double) -> Void)?

    init(parts: [VolumePart], handler: (@Sendable (Double) -> Void)?) {
        let sizes = parts.map(\.byteCount)
        if !sizes.isEmpty, sizes.allSatisfy({ ($0 ?? 0) > 0 }) {
            weights = sizes.map { Double($0 ?? 1) }
        } else {
            weights = Array(repeating: 1, count: parts.count)
        }
        total = max(1, weights.reduce(0, +))
        state = Mutex(State(fractions: Array(repeating: 0, count: parts.count)))
        self.handler = handler
    }

    func update(_ index: Int, _ fraction: Double) {
        guard let handler else { return }
        let value: Double? = state.withLock { state in
            guard state.fractions.indices.contains(index) else { return nil }
            state.fractions[index] = min(1, max(0, fraction))
            var sum = 0.0
            for (f, w) in zip(state.fractions, weights) { sum += f * w }
            let value = min(0.999, sum / total)
            guard value - state.last >= 0.005 else { return nil }
            state.last = value
            return value
        }
        if let value { handler(value) }
    }

    func finish() { handler?(1) }
}
