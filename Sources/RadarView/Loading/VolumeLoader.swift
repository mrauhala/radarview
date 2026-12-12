import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender

/// Milliseconds spent in each loading stage.
struct LoadTimings: Sendable {
    var download: Double?
    var read: Double = 0
    var upload: Double = 0
}

/// A resident volume. Its planes are decoded once into page-aligned memory that the GPU reads in place
/// (no copy), so the probe, the loupe and the shaders all see the same bytes.
struct LoadedVolume {
    /// Identity in the loaded list: the reference id (source volumes) or the file path.
    let key: String
    let reference: VolumeReference
    let gpu: GPUVolume
    var timings: LoadTimings
    var attribution: String?
    /// Multi-part volumes: how many parts arrived, which are missing, merge issues.
    var parts: PartsSummary? = nil
    /// Live mode: the virtual volume's per-sweep ages and sources, or a completed live volume.
    var live: LiveVolumeInfo? = nil

    var volume: RadarVolume { gpu.volume }
    var time: Date { volume.nominalTime }

    /// A local file without an attribution gets one from its contents (`SourceAttribution.local`): exports and
    /// the status bar credit the data as they do for downloaded volumes.
    init(key: String, reference: VolumeReference, gpu: GPUVolume, timings: LoadTimings, attribution: String?,
         parts: PartsSummary? = nil, live: LiveVolumeInfo? = nil) {
        self.key = key
        self.reference = reference
        self.gpu = gpu
        self.timings = timings
        let local = reference.sourceID == "local" || reference.sourceID.isEmpty
        self.attribution = attribution ?? (local ? SourceAttribution.local(gpu.volume) : nil)
        self.parts = parts
        self.live = live
    }
}

/// The loading pipeline: download (cache) → ODIM read → GPU upload. Everything heavy runs off the main thread.
enum VolumeLoader {
    /// Local file for `reference`, downloading it if needed. Returns the download time when a download happened.
    /// A download cut short (SMHI sometimes stops at 10 MiB) or a dropped connection is tried again, at most
    /// `retries` times with a short backoff; the last error is thrown.
    nonisolated static func fetch(_ reference: VolumeReference, retries: Int = 2,
                                  progress: (@Sendable (Double) -> Void)?,
                                  onRetry: (@Sendable (Int, any Error) -> Void)? = nil) async throws -> (url: URL, milliseconds: Double?) {
        if reference.url.isFileURL { return (reference.url, nil) }
        let cached = await VolumeStore.shared.isCached(reference)
        let start = ContinuousClock.now
        var attempt = 0
        while true {
            do {
                let url = try await VolumeStore.shared.localURL(for: reference, progress: progress)
                return (url, cached ? nil : start.duration(to: .now).milliseconds)
            } catch {
                guard attempt < retries, isRetryable(error) else { throw error }
                attempt += 1
                onRetry?(attempt, error)
                progress?(0)
                try await Task.sleep(for: .milliseconds(attempt == 1 ? 500 : 1500))
            }
        }
    }

    /// Truncated bodies, dropped connections and timeouts are worth another try; HTTP errors and bad data are not.
    nonisolated static func isRetryable(_ error: any Error) -> Bool {
        if case RadarDataError.invalidResponse(_, let reason) = error { return reason.hasPrefix("truncated") }
        if let url = error as? URLError {
            return [.networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet, .dataLengthExceedsMaximum]
                .contains(url.code)
        }
        return false
    }

    /// A multi-part volume (DWD sweeps × moments, MeteoGate sweeps): every part through `VolumeStore` (at
    /// most 6 at a time, cached, 404s reported as missing), merged, then made GPU-visible. Off the main thread.
    nonisolated static func assemble(_ reference: VolumeReference, context: RenderContext,
                                     progress: (@Sendable (Double) -> Void)?)
        async throws -> (volume: GPUVolume, parts: PartsSummary, timings: LoadTimings) {
        let wasCached = await VolumeStore.shared.isCached(reference)
        let t0 = ContinuousClock.now
        let assembled = try await VolumeStore.shared.volume(for: reference, progress: progress)
        let t1 = ContinuousClock.now
        try Task.checkCancellation()
        let gpu = try await Task.detached(priority: .userInitiated) {
            try GPUVolume.upload(IRISReader.adoptingSiteID(sourceSiteID(reference), for: assembled.volume), context: context)
        }.value
        let t2 = ContinuousClock.now
        // Download and read are not separable here; the read share is in `download` unless all was cached.
        var timings = LoadTimings(download: wasCached ? nil : t0.duration(to: t1).milliseconds)
        if wasCached { timings.read = t0.duration(to: t1).milliseconds }
        timings.upload = t1.duration(to: t2).milliseconds
        return (gpu, PartsSummary(assembled), timings)
    }

    /// The site id a radar source gave `reference`, for volumes whose files carry no network id (IRIS RAW,
    /// `IRISReader.adoptingSiteID`); "" for files opened directly, which keep the id their file gives.
    nonisolated static func sourceSiteID(_ reference: VolumeReference) -> String {
        reference.sourceID == VolumeReference.local(URL(fileURLWithPath: "/")).sourceID ? "" : reference.siteID
    }

    /// Reads `url` (all quantities, or only `quantities`) and makes every plane GPU-visible. Runs in a detached task.
    /// `siteID`: the source's id for the radar (`sourceSiteID`), adopted by IRIS volumes.
    /// A downloaded (cached) file that cannot be read is deleted, so the next open downloads it again.
    nonisolated static func decode(url: URL, quantities: Set<Quantity>?, context: RenderContext, siteID: String = "")
        async throws -> (volume: GPUVolume, readMilliseconds: Double, uploadMilliseconds: Double) {
        try await Task.detached(priority: .userInitiated) {
            let t0 = ContinuousClock.now
            let volume: RadarVolume
            do {
                volume = try IRISReader.adoptingSiteID(siteID, for: ODIMReader.read(url: url, quantities: quantities))
            } catch {
                VolumeStore.shared.discardUnreadable(url)
                throw error
            }
            // Read with a damaged moment left out: shown as it is, downloaded again next time.
            if volume.sweeps.contains(where: { $0.attributes[ODIMReader.undecodableAttribute] != nil }) {
                VolumeStore.shared.discardUnreadable(url)
            }
            let t1 = ContinuousClock.now
            try Task.checkCancellation()
            let gpu = try GPUVolume.upload(volume, context: context)
            let t2 = ContinuousClock.now
            return (gpu, t0.duration(to: t1).milliseconds, t1.duration(to: t2).milliseconds)
        }.value
    }
}

extension Duration {
    nonisolated var milliseconds: Double {
        let c = components
        return Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
    }
}
