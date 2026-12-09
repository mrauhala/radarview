import AppKit
import Observation
import RadarModel
import RadarRender
import SwiftUI

/// What the radars panel shows: the session's radars (visibility in composites, weight, the volume each shows
/// and its offset from the focused viewport's time) and the composite settings.
@Observable
final class RadarsPanelModel {
    struct Row: Identifiable, Equatable {
        var id: String
        var label: String
        var name: String
        var visible: Bool
        var weight: Double
        var volumes: Int
        var time: String
        var offset: String
        var colour: Color
    }

    var rows: [Row] = []
    var method: CompositeMethod = .max
    var diagnostic = 0
    var toleranceMinutes = 10
    var dualDoppler = false
    var summary = ""

    @ObservationIgnored var setVisible: (String, Bool) -> Void = { _, _ in }
    @ObservationIgnored var setWeight: (String, Double) -> Void = { _, _ in }
    @ObservationIgnored var setMethod: (CompositeMethod) -> Void = { _ in }
    @ObservationIgnored var setDiagnostic: (Int) -> Void = { _ in }
    @ObservationIgnored var setTolerance: (Int) -> Void = { _ in }
    @ObservationIgnored var setDualDoppler: (Bool) -> Void = { _ in }

    /// Reads the viewer's state.
    func update(from model: ViewerModel) {
        let reference = model.current?.time
        rows = model.radars.enumerated().map { n, r in
            let shown = reference.flatMap { model.nearestVolume(site: r.id, to: $0) }
            var offset = "—"
            if let shown, let reference {
                let dt = shown.time.timeIntervalSince(reference)
                offset = abs(dt) < 30 ? "0" : String(format: "%+.0f min", dt / 60)
                if abs(dt) > model.compositeSettings.tolerance + 0.5 { offset += " (outside)" }
            }
            let c = CompositeScales.radarColour(n)
            return Row(id: r.id, label: r.shownID, name: r.name, visible: r.visible, weight: r.weight,
                       volumes: model.volumes.count { $0.siteID == r.id },
                       time: shown.map { Presentation.utcTime($0.time) } ?? "—", offset: offset,
                       colour: Color(red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255))
        }
        method = model.compositeSettings.method
        diagnostic = model.compositeDiagnosticNumber
        toleranceMinutes = Int((model.compositeSettings.tolerance / 60).rounded())
        dualDoppler = model.compositeSettings.dualDoppler
        let composites = model.viewports.indices.filter { model.viewports[$0].composite }.map { viewportLetter($0) }
        summary = composites.isEmpty ? "No viewport shows the composite (⇧K, or ⌘9)"
            : "Composite in " + composites.joined(separator: ", ")
    }
}

struct RadarsPanelView: View {
    @Bindable var model: RadarsPanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Radars").font(.headline)
            if model.rows.isEmpty {
                Text("No radars loaded. Open an event with several: fmi,fiuta+finur,2021-06-22T14:00Z,15:30 "
                     + "or fmi,Oulu~250km,…").foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("").gridColumnAlignment(.center)
                    Text("Radar").bold()
                    Text("Volumes").bold()
                    Text("Shown").bold()
                    Text("Offset").bold()
                    Text("Weight (mean)").bold()
                }
                ForEach(model.rows) { row in
                    GridRow {
                        Toggle("", isOn: Binding(get: { row.visible }, set: { model.setVisible(row.id, $0) }))
                            .labelsHidden()
                            .help("In composites")
                        HStack(spacing: 6) {
                            Circle().fill(row.colour).frame(width: 9, height: 9)
                            Text(row.label).monospaced()
                            Text(row.name).foregroundStyle(.secondary)
                        }
                        Text("\(row.volumes)").monospacedDigit()
                        Text(row.time).monospacedDigit()
                        Text(row.offset).monospacedDigit()
                        HStack {
                            Slider(value: Binding(get: { row.weight }, set: { model.setWeight(row.id, $0) }), in: 0.1...3)
                                .frame(width: 110)
                            Text(String(format: "%.2f", row.weight)).monospacedDigit()
                        }
                    }
                }
            }
            Divider()
            Picker("Method", selection: Binding(get: { model.method }, set: { model.setMethod($0) })) {
                ForEach(CompositeMethod.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Text("Velocity (and other radar-relative fields) is never averaged or maximised: max and mean use the nearest radar.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Show", selection: Binding(get: { model.diagnostic }, set: { model.setDiagnostic($0) })) {
                ForEach(CompositeSettings.diagnosticTitles.indices, id: \.self) { Text(CompositeSettings.diagnosticTitles[$0]).tag($0) }
            }
            Stepper("Time tolerance ±\(model.toleranceMinutes) min",
                    value: Binding(get: { model.toleranceMinutes }, set: { model.setTolerance(max(1, min(30, $0))) }), in: 1...30)
            Toggle("Dual-Doppler lobes (beams crossing at 30°–150°)",
                   isOn: Binding(get: { model.dualDoppler }, set: { model.setDualDoppler($0) }))
            Text(model.summary).font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(minWidth: 560, minHeight: 300)
    }
}

/// Floating panel hosting the radars view.
final class RadarsPanelController: NSWindowController {
    let model = RadarsPanelModel()

    init(viewer: ViewerModel) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 380),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow],
                            backing: .buffered, defer: true)
        panel.title = "Radars"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentViewController = NSHostingController(rootView: RadarsPanelView(model: model))
        panel.setFrameAutosaveName("RadarsPanel")
        super.init(window: panel)
        model.setVisible = { [weak viewer] id, on in viewer?.setRadarVisible(id, on) }
        model.setWeight = { [weak viewer] id, w in viewer?.setRadarWeight(id, w) }
        model.setMethod = { [weak viewer] m in viewer?.setCompositeMethod(m) }
        model.setDiagnostic = { [weak viewer] n in viewer?.setCompositeDiagnostic(n) }
        model.setTolerance = { [weak viewer] m in viewer?.setCompositeTolerance(minutes: m) }
        model.setDualDoppler = { [weak viewer] on in
            guard let viewer, viewer.compositeSettings.dualDoppler != on else { return }
            viewer.toggleDualDoppler()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var isVisible: Bool { window?.isVisible == true }

    func show(relativeTo parent: NSWindow?) {
        guard let panel = window else { return }
        if !panel.isVisible, let parent, !panel.setFrameUsingName(panel.frameAutosaveName) {
            let frame = parent.frame
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - 620, y: frame.maxY - 60))
        }
        showWindow(nil)
    }
}
