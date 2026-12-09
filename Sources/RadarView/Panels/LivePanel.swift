import AppKit
import RadarData
import SwiftUI

/// The live panel: feeds and their connection state, the sweeps of the live volume (elevation, gate length,
/// age, source, quantities) and the event log. FMI's two 0.7° slots (500 m and 250 m gates) are separate
/// rows; sweeps without dual-pol while a full volume with it is still to come say so.
struct LivePanelView: View {
    @Bindable var model: LivePanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if model.isLive {
                feeds
                sweeps
            }
            settings
            logView
        }
        .padding(12)
        .frame(minWidth: 620, minHeight: 520)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Circle().fill(model.isLive ? (model.connection.contains("interrupted") ? Color.orange : Color.green) : Color.secondary)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.isLive ? "Live " + model.title : model.title).font(.headline)
                if model.isLive {
                    Text("\(model.following ? "Following the latest sweeps" : "Paused: you stepped back (⇧→ returns)") · "
                         + "newest sweep \(model.newestAge) old · \(model.timelineCount) completed volume"
                         + "\(model.timelineCount == 1 ? "" : "s") in the timeline (cap \(model.retained))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.isLive && !model.following {
                Button("Return to Live") { model.controller?.returnToLive() }
            }
            Button(model.isLive || model.isStarting ? "Stop" : "Start") { model.controller?.toggle() }
                .keyboardShortcut("l", modifiers: [.command, .option])
        }
    }

    private var feeds: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(model.feeds) { feed in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(feed.title).bold().frame(width: 170, alignment: .leading)
                    Text(feed.status?.text ?? "starting…")
                        .foregroundStyle(feed.status?.isInterrupted == true ? Color.orange : Color.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text("\(feed.parts) sweeps · \(feed.volumes) volumes").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .help(feed.detail)
            }
        }
        .font(.callout)
    }

    private var sweeps: some View {
        Table(model.rows) {
            TableColumn("Elev.") { row in
                Text(String(format: row.isTerrainFollowing ? "%.1f° TF" : "%.1f°", row.elevation)).monospacedDigit()
                    .help(row.isTerrainFollowing ? "Terrain-following precipitation scan (elevation varies with azimuth)" : "")
            }
            .width(min: 50, ideal: 60)
            TableColumn("Gate") { row in
                Text("\(Presentation.gate(row.gateLength)) · \(Presentation.kilometres(row.maxRange)) km").monospacedDigit()
            }
            .width(min: 90, ideal: 100)
            TableColumn("Age") { row in
                Text(Presentation.age(from: row.sweepTime, to: row.sweepTime.addingTimeInterval(row.age)))
                    .monospacedDigit()
                    .foregroundStyle(row.isStale ? Color.red : (row.isChanged ? Color.green : Color.primary))
                    .help("Sweep \(Presentation.utcTime(row.sweepTime)), received \(Presentation.utcTime(row.receivedAt))"
                          + (row.isStale ? " — stale" : ""))
            }
            .width(min: 60, ideal: 80)
            TableColumn("Source") { row in Text((row.sources.isEmpty ? [row.sourceID] : row.sources).map(SourceCatalog.shortName).joined(separator: " + ")) }
                .width(min: 60, ideal: 80)
            TableColumn("Quantities") { row in
                HStack(spacing: 6) {
                    Text(row.quantities.joined(separator: " ")).lineLimit(1)
                    if row.awaitingDualPol {
                        Text("dual-pol pending").font(.caption).foregroundStyle(.orange)
                            .help("This sweep came first (e.g. via MeteoGate) without dual-pol moments; the full volume adds them")
                    }
                }
            }
        }
        .frame(minHeight: 200)
    }

    private var settings: some View {
        HStack(spacing: 16) {
            Stepper("Keep \(model.retained) volumes", value: Binding(get: { model.retained }, set: {
                model.retained = $0
                model.controller?.setRetained($0)
            }), in: LivePreferences.retainedRange)
            .help("Completed volumes kept in the timeline while live (oldest dropped first)")
            Stepper("Stale after \(model.staleMinutes) min", value: Binding(get: { model.staleMinutes }, set: {
                model.staleMinutes = $0
                model.controller?.setStaleMinutes($0)
            }), in: 2...60)
            Spacer()
            Picker("DWD", selection: Binding(get: { model.dwdMoments }, set: {
                model.dwdMoments = $0
                LivePreferences.dwdMoments = $0
            })) {
                ForEach(DWDMomentSet.allCases) { Text($0.title).tag($0) }
            }
            .frame(width: 170)
            .help(model.dwdMoments.cost + " (applies when live mode starts)")
            Toggle("Precip. scan", isOn: Binding(get: { model.dwdPrecipitation }, set: {
                model.dwdPrecipitation = $0
                LivePreferences.dwdPrecipitation = $0
            }))
            .help("DWD: also the terrain-following precipitation scan, as its own sweep")
        }
        .font(.callout)
    }

    private var logView: some View {
        ScrollViewReader { proxy in
            List(model.log.suffix(150)) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(Presentation.utcTime(line.time)).monospacedDigit().foregroundStyle(.secondary)
                    Text(line.text).foregroundStyle(line.isError ? Color.orange : Color.primary)
                }
                .font(.caption)
                .id(line.id)
            }
            .listStyle(.plain)
            .frame(minHeight: 120)
            .onChange(of: model.log.last?.id) { _, id in
                if let id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
    }
}

/// Floating panel hosting the live view.
final class LivePanelController: NSWindowController {
    init(model: LivePanelModel) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow],
                            backing: .buffered, defer: true)
        panel.title = "Live"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentViewController = NSHostingController(rootView: LivePanelView(model: model))
        panel.setFrameAutosaveName("LivePanel")
        super.init(window: panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(relativeTo parent: NSWindow?) {
        guard let panel = window else { return }
        if !panel.isVisible, let parent, !panel.setFrameUsingName(panel.frameAutosaveName) {
            let frame = parent.frame
            panel.setFrameTopLeftPoint(NSPoint(x: frame.minX + 20, y: frame.maxY - 60))
        }
        showWindow(nil)
    }
}
