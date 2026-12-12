import Foundation
import Observation
import RadarData
import RadarModel

/// State of the source browser: source, site (searchable, on a map), the time to list (latest or a UTC
/// range, checked against what the source still keeps), DWD's moment set and product, the listed volumes
/// with their cache and load state, and the event entry.
@Observable
final class SourceBrowserModel {
    static let listCount = 12
    /// A range listing shows at most this many rows (newest kept).
    static let maximumRows = 600

    enum TimeMode: String, CaseIterable, Identifiable {
        case latest, range
        var id: String { rawValue }
        var title: String { self == .latest ? "Latest" : "UTC range" }
    }

    /// Built-in sources, then the user's custom sources (updated when the configuration changes).
    private(set) var sources: [any RadarSource] = RadarSources.all
    private(set) var sourceID: String
    private(set) var sites: [RadarSite] = []
    private(set) var siteID: String
    /// Newest first.
    private(set) var volumes: [VolumeReference] = []
    private(set) var cached: Set<String> = []
    /// Reference ids currently loading, with download progress (nil while decoding).
    var loading: [String: Double?] = [:]
    /// Reference ids resident in the viewer.
    var loaded: Set<String> = []
    private(set) var isListing = false
    private(set) var error: String?
    /// What the listing left out (retention, row cap).
    private(set) var listNote: String?
    /// How the last load of each reference ended (parts summaries, errors).
    private(set) var outcomes: [String: LoadCoordinator.Outcome] = [:]

    var searchText = ""
    var selection: Set<String> = []
    var timeMode: TimeMode = .latest { didSet { if timeMode != oldValue { refresh(reloadSites: false) } } }
    var latestCount = SourceBrowserModel.listCount
    var rangeStart = Date().addingTimeInterval(-3 * 3600)
    var rangeEnd = Date()
    var dwdMoments = LivePreferences.dwdMoments {
        didSet {
            LivePreferences.dwdMoments = dwdMoments
            if dwdMoments != oldValue, sourceID == "dwd" { refresh(reloadSites: false) }
        }
    }
    var dwdProduct: DWDSource.Product = .volume {
        didSet { if dwdProduct != oldValue, sourceID == "dwd" { refresh(reloadSites: false) } }
    }
    var eventText = EventEntryHistory.last ?? "fmi,fiuta,2021-06-21T11:30Z,11:50"

    @ObservationIgnored var onLoad: (([VolumeReference], any RadarSource) -> Void)?
    /// The window this browser loads into (events, live mode, cancelling).
    @ObservationIgnored weak var viewer: ViewerWindowController? {
        didSet {
            viewer?.loader.onOutcome = { [weak self] key, outcome in self?.outcomes[key] = outcome }
        }
    }
    @ObservationIgnored private var listTask: Task<Void, Never>?

    init() {
        sourceID = Preferences.sourceID
        siteID = Preferences.siteID
        customSourcesObserver = NotificationCenter.default.addObserver(forName: CustomSourceRegistry.didChange, object: nil,
                                                                       queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.customSourcesChanged() }
        }
    }

    @ObservationIgnored private var customSourcesObserver: (any NSObjectProtocol)?

    /// The configuration was reloaded: the list follows it; a custom source that is listed is listed again (its
    /// definition may have changed), one that is gone gives way to the first source.
    private func customSourcesChanged() {
        sources = RadarSources.all
        if source == nil, let first = sources.first {
            selectSource(first.id)
        } else if CustomSourceRegistry.shared.source(id: sourceID) != nil {
            volumes = []
            refresh(reloadSites: true)
        }
    }

    var source: (any RadarSource)? { sources.first { $0.id == sourceID } }
    var site: RadarSite? { sites.first { $0.id == siteID } }

    /// The source used for listing: DWD with the chosen moment set and product, else the shared instance.
    var listingSource: (any RadarSource)? {
        guard sourceID == "dwd" else { return source }
        return DWDSource(configuration: DWDSource.Configuration(products: [dwdProduct], moments: dwdMoments.moments))
    }

    var retention: SourceRetention? { SourceCatalog.retention(sourceID) }

    /// The chosen range against the source's retention.
    var rangeCheck: RetentionCheck {
        guard timeMode == .range else { return .available }
        guard rangeEnd > rangeStart else { return .unavailable("The end is before the start") }
        return retention?.check(DateInterval(start: rangeStart, end: rangeEnd), now: Date(),
                                sourceName: SourceCatalog.shortName(sourceID)) ?? .available
    }

    /// Sites matching the search, grouped (MeteoGate: by country; others: one group).
    var siteGroups: [(title: String, sites: [RadarSite])] {
        let matching = sites.filter { SiteSearch.matches(searchText, $0) }
        guard sourceID == MeteoGateSource.sourceID else { return [("", matching)] }
        let grouped = Dictionary(grouping: matching) { MeteoGateSource.countryName(forSiteID: $0.id) }
        return grouped.keys.sorted().map { ($0, grouped[$0]?.sorted { $0.name < $1.name } ?? []) }
    }

    func selectSource(_ id: String) {
        guard id != sourceID else { return }
        sourceID = id
        Preferences.sourceID = id
        volumes = []
        selection = []
        refresh(reloadSites: true)
    }

    func selectSite(_ id: String) {
        guard id != siteID else { return }
        siteID = id
        Preferences.siteID = id
        volumes = []
        selection = []
        refresh(reloadSites: false)
    }

    /// Lists volumes (network): the newest `latestCount`, or those in the UTC range.
    func refresh(reloadSites: Bool = true) {
        listTask?.cancel()
        guard let source = listingSource else { return }
        isListing = true
        error = nil
        listNote = nil
        let mode = timeMode, count = latestCount, start = rangeStart, end = rangeEnd
        let check = rangeCheck
        listTask = Task { [weak self] in
            do {
                if reloadSites || self?.sites.isEmpty == true {
                    let sites = try await source.sites()
                    guard let self, !Task.isCancelled else { return }
                    self.sites = sites
                    if !sites.contains(where: { $0.id == self.siteID }), let first = sites.first {
                        self.siteID = first.id
                        Preferences.siteID = first.id
                    }
                }
                guard let site = self?.site else {
                    self?.isListing = false
                    return
                }
                var references: [VolumeReference]
                var note: String?
                switch mode {
                case .latest:
                    references = try await source.latestVolumes(site: site, count: count)
                case .range:
                    if case .unavailable(let reason) = check { throw EventError.outsideRetention(reason) }
                    references = try await source.volumes(site: site, in: DateInterval(start: start, end: end))
                    note = check.message
                    if references.count > Self.maximumRows {
                        note = [note, "\(references.count) volumes; the newest \(Self.maximumRows) listed"]
                            .compactMap { $0 }.joined(separator: " · ")
                        references = Array(references.suffix(Self.maximumRows))
                    }
                }
                var cached: Set<String> = []
                for reference in references where await VolumeStore.shared.isCached(reference) {
                    cached.insert(reference.id)
                }
                guard let self, !Task.isCancelled else { return }
                self.volumes = references.reversed()
                self.cached = cached
                self.listNote = note ?? (references.isEmpty ? nil : self.incompleteNote(references))
                self.isListing = false
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.error = LoadCoordinator.describe(error)
                self.isListing = false
            }
        }
    }

    private func incompleteNote(_ references: [VolumeReference]) -> String? {
        let open = references.filter { !$0.isComplete }.count
        return open == 0 ? nil : "\(open) volume\(open == 1 ? " is" : "s are") still being published (fewer parts than a full scan)"
    }

    func markCached(_ id: String) {
        cached.insert(id)
    }

    // MARK: Loading

    func load(_ reference: VolumeReference) {
        guard let source = listingSource else { return }
        onLoad?([reference], source)
    }

    /// Loads the given rows (double-click, Return, context menu): one row shows it; several load as a series.
    func load(ids: Set<String>) {
        guard let source = listingSource else { return }
        let chosen = volumes.filter { ids.contains($0.id) }
        guard !chosen.isEmpty else { return }
        onLoad?(Array(chosen.reversed()), source)
    }

    /// Loads the selected rows, or every row; at most the viewer's cap, thinned evenly (newest kept).
    func loadAll() {
        guard let source = listingSource, !volumes.isEmpty else { return }
        let chosen = selection.isEmpty ? volumes : volumes.filter { selection.contains($0.id) }
        let ascending = Array(chosen.reversed())
        let (thinned, stride) = Self.thin(ascending, to: ViewerModel.maxLoaded)
        if stride > 1 {
            viewer?.model.note("\(ascending.count) volumes: loading every \(stride)th (\(thinned.count)), the viewer keeps \(ViewerModel.maxLoaded)")
        }
        onLoad?(thinned, source)
    }

    /// Every `stride`-th element counting back from the newest, so at most `limit` remain.
    static func thin<T>(_ ascending: [T], to limit: Int) -> ([T], Int) {
        let stride = max(1, (ascending.count + limit - 1) / max(1, limit))
        guard stride > 1 else { return (ascending, 1) }
        let n = ascending.count
        return (ascending.enumerated().filter { (n - 1 - $0.offset) % stride == 0 }.map(\.element), stride)
    }

    func cancel(_ id: String) {
        viewer?.loader.cancel(key: id)
    }

    func cancelAll() {
        viewer?.cancelLoads()
    }

    /// Live mode for the selected radar.
    func goLive() {
        guard let viewer else { return }
        if sourceID == "dwd" { LivePreferences.dwdMoments = dwdMoments }
        viewer.live.start(sourceID: sourceID, siteID: siteID)
    }

    /// Opens the event typed in the event field.
    func openEvent() {
        let text = eventText.trimmingCharacters(in: .whitespaces)
        EventEntryHistory.last = text
        viewer?.openEvent(text: text)
    }

    /// Fills the event field with the selected radar and range.
    func eventFromSelection() {
        let options = sourceID == "dwd" ? ":" + dwdMoments.option + (dwdProduct == .precip ? "+precip" : "") : ""
        let start = timeMode == .range ? rangeStart : (volumes.last?.nominalTime ?? Date().addingTimeInterval(-3600))
        let end = timeMode == .range ? rangeEnd : (volumes.first?.nominalTime ?? Date())
        eventText = EventRequest(source: sourceID + options, place: siteID, start: start, end: end).commandLineForm
            .replacingOccurrences(of: ":00Z", with: "Z")
    }
}
