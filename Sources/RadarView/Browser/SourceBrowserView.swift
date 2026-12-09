import AppKit
import RadarData
import RadarModel
import SwiftUI

/// Source ▸ site (search or map) ▸ time (latest or a UTC range, with what the source still keeps) ▸ volumes.
/// Rows load on click; the selection or everything loads with one button; live mode and events start here too.
struct SourceBrowserView: View {
    @Bindable var model: SourceBrowserModel

    var body: some View {
        HSplitView {
            sitePane
                .frame(minWidth: 250, idealWidth: 290, maxWidth: 380)
            volumePane
                .frame(minWidth: 480)
        }
        .frame(minWidth: 780, minHeight: 560)
    }

    // MARK: Source and site

    private var sitePane: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Source", selection: Binding(get: { model.sourceID }, set: { model.selectSource($0) })) {
                ForEach(model.sources.indices, id: \.self) { i in
                    Text(model.sources[i].name).tag(model.sources[i].id)
                }
            }
            .labelsHidden()
            if let retention = model.retention {
                Label(retention.summary, systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(retention.publicationDelay)
            }
            TextField("Search radars, countries", text: $model.searchText)
                .textFieldStyle(.roundedBorder)
            List(selection: Binding(get: { Optional(model.siteID) }, set: { if let id = $0 { model.selectSite(id) } })) {
                ForEach(model.siteGroups, id: \.title) { group in
                    if group.title.isEmpty {
                        siteRows(group.sites)
                    } else {
                        Section(group.title) { siteRows(group.sites) }
                    }
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if model.sites.isEmpty && model.isListing { ProgressView() }
            }
            SiteMapView(sites: model.sites, highlighted: Set(model.siteGroups.flatMap(\.sites).map(\.id)),
                        selectedID: model.siteID) { model.selectSite($0) }
                .frame(height: 210)
        }
        .padding(10)
    }

    @ViewBuilder
    private func siteRows(_ sites: [RadarSite]) -> some View {
        ForEach(sites, id: \.id) { site in
            HStack {
                Text(site.name)
                Spacer()
                Text(site.id).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            .tag(site.id)
        }
    }

    // MARK: Time and volumes

    private var volumePane: some View {
        VStack(alignment: .leading, spacing: 10) {
            timeControls
            if model.sourceID == "dwd" { dwdControls }
            if let note = model.rangeCheck.message ?? model.listNote {
                Label(note, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(model.rangeCheck.isUnavailable ? Color.red : Color.orange)
            }
            List(model.volumes, id: \.id, selection: $model.selection) { reference in
                row(reference)
            }
            .listStyle(.inset)
            // Double-click and Return load through the list's own primary action: a tap gesture on the
            // rows competes with the list's selection clicks and loses most of them.
            .contextMenu(forSelectionType: String.self) { ids in
                Button(ids.count > 1 ? "Load \(ids.count) Selected" : "Load") { model.load(ids: ids) }
            } primaryAction: { ids in
                model.load(ids: ids)
            }
            .overlay {
                if model.isListing && model.volumes.isEmpty {
                    ProgressView()
                } else if let error = model.error {
                    Text(error).foregroundStyle(.red).padding().multilineTextAlignment(.center)
                } else if model.volumes.isEmpty {
                    Text("No volumes listed").foregroundStyle(.secondary)
                }
            }
            buttons
            eventEntry
            Text(attribution)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(10)
    }

    private var timeControls: some View {
        HStack(spacing: 10) {
            Picker("Time", selection: $model.timeMode) {
                ForEach(SourceBrowserModel.TimeMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 170)
            if model.timeMode == .latest {
                Stepper("\(model.latestCount) newest", value: $model.latestCount, in: 1...36)
                    .onChange(of: model.latestCount) { model.refresh(reloadSites: false) }
            } else {
                DatePicker("", selection: $model.rangeStart, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                Text("–")
                DatePicker("", selection: $model.rangeEnd, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                Text("UTC").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.refresh(reloadSites: false)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("List again")
            .disabled(model.isListing)
        }
        .environment(\.timeZone, TimeZone(identifier: "UTC") ?? .gmt)
    }

    private var dwdControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Picker("Moments", selection: $model.dwdMoments) {
                    ForEach(DWDMomentSet.allCases) { Text($0.title).tag($0) }
                }
                .frame(width: 200)
                Picker("Product", selection: $model.dwdProduct) {
                    Text("Volume scan (10 sweeps)").tag(DWDSource.Product.volume)
                    Text("Precipitation scan (terrain-following)").tag(DWDSource.Product.precip)
                }
                .frame(width: 330)
            }
            Text(model.dwdMoments.cost)
                .font(.caption)
                .foregroundStyle(.secondary)
            if model.dwdProduct == .precip {
                Text("One sweep whose elevation follows the terrain (0.8° nominal, varying with azimuth); drawn with per-ray elevations.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var buttons: some View {
        HStack {
            Button(model.selection.isEmpty ? "Load All \(model.volumes.count)" : "Load \(model.selection.count) Selected") {
                model.loadAll()
            }
            .disabled(model.volumes.isEmpty)
            .help("The viewer keeps \(ViewerModel.maxLoaded) volumes; longer series are thinned evenly")
            Button("Cancel Loading") { model.cancelAll() }
                .disabled(model.loading.isEmpty)
            Spacer()
            Button {
                model.goLive()
            } label: {
                Label("Go Live", systemImage: "dot.radiowaves.left.and.right")
            }
            .help("Live mode for \(model.siteID): sweeps appear as they are scanned (⌥⌘L)")
        }
    }

    private var eventEntry: some View {
        HStack {
            Text("Event").font(.callout.bold())
            TextField("source,site or place,start,end (UTC)", text: $model.eventText)
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
                .onSubmit { model.openEvent() }
                .help("e.g. fmi,fiuta,2021-06-21T11:30Z,11:50 · any,Oulu,now-2h,now · dwd:basic+precip,deisn,now-1h,now")
            Button("Use Selection") { model.eventFromSelection() }
            Button("Open") { model.openEvent() }
        }
    }

    private var attribution: String {
        if model.sourceID == MeteoGateSource.sourceID {
            return SourceAttribution.text(sourceID: model.sourceID, siteID: model.siteID) ?? ""
        }
        return model.source?.attribution ?? ""
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ reference: VolumeReference) -> some View {
        HStack(spacing: 10) {
            Text(Presentation.utcDateTime(reference.nominalTime))
                .font(.body.monospacedDigit()).lineLimit(1).fixedSize()
            if !reference.label.isEmpty {
                Text(label(reference)).foregroundStyle(.secondary).lineLimit(1)
            }
            if reference.isMultiPart {
                partsText(reference)
            }
            Spacer()
            outcome(reference)
            if let progress = model.loading[reference.id] {
                if let fraction = progress {
                    ProgressView(value: fraction).frame(width: 80)
                } else {
                    ProgressView().controlSize(.small)
                }
                Button {
                    model.cancel(reference.id)
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .help("Cancel")
            } else if model.loaded.contains(reference.id) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Loaded")
            }
            if let bytes = reference.byteCount {
                Text(String(format: "%.1f MB", Double(bytes) / 1_048_576))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Image(systemName: model.cached.contains(reference.id) ? "internaldrive.fill" : "icloud")
                .foregroundStyle(.secondary)
                .help(model.cached.contains(reference.id) ? "Cached on disk" : "Not downloaded")
        }
        .help("Double-click or Return loads this volume")
    }

    private func label(_ reference: VolumeReference) -> String {
        switch reference.label {
        case "precip": "precipitation scan (terrain-following)"
        case "volume": "volume scan"
        case "fullRange": "full range (240 km)"
        case "doppler": "Doppler (120 km)"
        default: reference.label
        }
    }

    private func partsText(_ reference: VolumeReference) -> some View {
        let listed = reference.allParts.count
        let text = reference.isComplete ? "\(listed) parts"
            : "\(listed)/\(reference.expectedPartCount.map(String.init) ?? "?") parts…"
        return Text(text)
            .font(.caption)
            .foregroundStyle(reference.isComplete ? Color.secondary : Color.orange)
            .lineLimit(1)
            .help(reference.isComplete ? "All parts are published" : "Still being published: fewer parts than a full scan so far")
    }

    @ViewBuilder
    private func outcome(_ reference: VolumeReference) -> some View {
        switch model.outcomes[reference.id] {
        case .loaded(let parts?) where !parts.isWhole:
            Text(parts.shortText + (parts.issues.isEmpty ? "" : " · \(parts.issues.count) issues"))
                .font(.caption)
                .foregroundStyle(.orange)
                .help(parts.detailText)
        case .failed(let message):
            Text(message).font(.caption).foregroundStyle(.red).lineLimit(1).help(message)
        case .cancelled:
            Text("cancelled").font(.caption).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }
}

extension RetentionCheck {
    var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }
}

/// Floating panel hosting the browser.
final class SourceBrowserPanelController: NSWindowController {
    let model: SourceBrowserModel

    init(model: SourceBrowserModel) {
        self.model = model
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow],
                            backing: .buffered, defer: true)
        panel.title = "Radar Sources"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.contentViewController = NSHostingController(rootView: SourceBrowserView(model: model))
        panel.setFrameAutosaveName("SourceBrowser")
        super.init(window: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(relativeTo parent: NSWindow?) {
        guard let panel = window else { return }
        if !panel.isVisible, let parent, panel.frameAutosaveName.isEmpty || !panel.setFrameUsingName(panel.frameAutosaveName) {
            let frame = parent.frame
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - panel.frame.width - 20, y: frame.maxY - 60))
        }
        showWindow(nil)
        if model.volumes.isEmpty && !model.isListing { model.refresh() }
    }
}
