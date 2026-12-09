import AppKit
import RadarCore
import RadarData
import RadarModel
import RadarRender
import SwiftUI

// The environment panel (⇧E): the model source and why, valid time, distance and offset; the 0/−10/−20 °C
// heights (wet-bulb zero marked low reliability); shear, Bunkers motions, SRH, CAPE/CIN (fragile); a skewed
// T/Td-against-height chart and a hodograph with the radar's VAD on it; the nearest soundings beside the model with
// differences; the freezing level in use and its cross-checks; the credits. Offscreen: `--environment-panel`.

/// One value row.
struct EnvironmentRow: Identifiable, Hashable {
    var id: String { name }
    var name: String
    var value: String
    /// "higher", "moderate", "low".
    var reliability: String?
    var note: String?
}

/// A sounding beside the model: its values and the differences.
struct EnvironmentSoundingColumn: Hashable {
    var title: String
    var subtitle: String
    var rows: [EnvironmentRow]
}

/// What the panel shows (plain values: the view is drawn from it in the window and offscreen).
struct EnvironmentPanelContent {
    var title = "Environment"
    var status: String?
    /// The offer under the "ask" policy (the panel's Fetch button acts on it).
    var prompt: String?
    var canFetch = false
    var fetching = false
    var source = ""
    var reason = ""
    var validity: [String] = []
    var levels: [EnvironmentRow] = []
    var winds: [EnvironmentRow] = []
    var thermo: [EnvironmentRow] = []
    var freezing: [String] = []
    var profile: AtmosphericProfile?
    var soundingProfiles: [AtmosphericProfile] = []
    var soundings: [EnvironmentSoundingColumn] = []
    var soundingNotes: [String] = []
    /// VAD levels of the shown volume (height above the radar, wind) for the hodograph.
    var vad: [(height: Double, wind: WindVector)] = []
    var bunkersRight: WindVector?
    var bunkersLeft: WindVector?
    var meanWind: WindVector?
    /// The SRV motion in use and its title.
    var srvMotion: WindVector?
    var srvTitle: String?
    var isotherms: [Double: Double] = [:]
    var credits: [String] = []
    var notes: [String] = []
}

struct EnvironmentPanelView: View {
    var content: EnvironmentPanelContent
    /// false: laid out at full height (offscreen PNG).
    var scrollable = true
    var onFetch: (() -> Void)?
    var onDecline: (() -> Void)?
    var onCancel: (() -> Void)?

    static let background = Color(red: 0x1b / 255, green: 0x1e / 255, blue: 0x24 / 255)

    var body: some View {
        Group {
            if scrollable {
                ScrollView { stack }
            } else {
                stack
            }
        }
        .background(Self.background)
        .environment(\.colorScheme, .dark)
    }

    private var stack: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(content.title).font(.system(size: 13, weight: .semibold))
            if let prompt = content.prompt {
                VStack(alignment: .leading, spacing: 4) {
                    Text(prompt).font(.system(size: 11)).foregroundStyle(Color.orange)
                    if onFetch != nil {
                        HStack {
                            Button("Fetch (⌥⇧E)") { onFetch?() }
                            Button("Not Now") { onDecline?() }
                        }.controlSize(.small)
                    }
                }
            }
            if let status = content.status {
                HStack {
                    Text(status).font(.system(size: 11)).foregroundStyle(.secondary)
                    if content.fetching, onCancel != nil { Button("Cancel") { onCancel?() }.controlSize(.small) }
                    if content.canFetch, content.prompt == nil, onFetch != nil { Button("Fetch (⌥⇧E)") { onFetch?() }.controlSize(.small) }
                }
            }
            if !content.source.isEmpty {
                Text(content.source).font(.system(size: 12, weight: .medium))
                Text(content.reason).font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(content.validity, id: \.self) { Text($0).font(.system(size: 10)).foregroundStyle(.secondary) }
            }
            if !content.freezing.isEmpty {
                section("Freezing level in use")
                ForEach(content.freezing, id: \.self) {
                    Text($0).font(.system(size: 10)).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !content.levels.isEmpty { table("Levels (km MSL)", content.levels) }
            if content.profile != nil || !content.soundingProfiles.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("T / Td, km MSL (skewed 6 °C per km)").font(.system(size: 9)).foregroundStyle(.secondary)
                        Canvas { ctx, size in drawTemperature(ctx, size) }.frame(width: 200, height: 200)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hodograph 0–10 km AGL, VAD ○").font(.system(size: 9)).foregroundStyle(.secondary)
                        Canvas { ctx, size in drawHodograph(ctx, size) }.frame(width: 200, height: 200)
                    }
                }
            }
            if !content.winds.isEmpty { table("Wind (m/s; directions are from)", content.winds) }
            if !content.thermo.isEmpty {
                table("Thermodynamics, J/kg (fragile: a model column; reanalyses underestimate high CAPE)", content.thermo)
            }
            if let t = content.srvTitle { Text("SRV storm motion: " + t).font(.system(size: 10)).fixedSize(horizontal: false, vertical: true) }
            if !content.soundings.isEmpty || !content.soundingNotes.isEmpty {
                section("Nearest soundings (beside the model, never blended)")
                ForEach(content.soundings, id: \.title) { column in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(column.title).font(.system(size: 11, weight: .medium))
                        Text(column.subtitle).font(.system(size: 9)).foregroundStyle(.secondary)
                        rows(column.rows)
                    }
                }
                ForEach(content.soundingNotes, id: \.self) { Text($0).font(.system(size: 9)).foregroundStyle(.secondary) }
            }
            ForEach(content.notes, id: \.self) {
                Text($0).font(.system(size: 9)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !content.credits.isEmpty {
                section("Credits")
                ForEach(content.credits, id: \.self) {
                    Text($0).font(.system(size: 9)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(Color(white: 0.75)).padding(.top, 2)
    }

    private func table(_ title: String, _ list: [EnvironmentRow]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            section(title)
            rows(list)
        }
    }

    private func rows(_ list: [EnvironmentRow]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(list) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.name).frame(width: 112, alignment: .leading)
                    Text(row.value).monospacedDigit().frame(width: 104, alignment: .leading)
                    if let r = row.reliability {
                        Text(r).foregroundStyle(r == "low" ? Color.orange : (r == "higher" ? Color.green : Color.yellow))
                            .frame(width: 54, alignment: .leading)
                    }
                    if let n = row.note { Text(n).foregroundStyle(.secondary).lineLimit(2) }
                }
                .font(.system(size: 10))
            }
        }
    }

    // MARK: Charts

    /// Skewed temperature (x = T + 6 °C per km of height) against height 0–12 km MSL: model T (red) and Td
    /// (green), soundings dashed; the 0/−10/−20 °C isotherms as diagonals with the model's crossing heights marked.
    private func drawTemperature(_ ctx: GraphicsContext, _ size: CGSize) {
        let top = 12_000.0, skew = 6.0
        let tMin = -40.0, tMax = 45.0
        func point(_ t: Double, _ z: Double) -> CGPoint {
            let x = (t + skew * z / 1000 - tMin) / (tMax - tMin)
            return CGPoint(x: x * size.width, y: size.height * (1 - z / top))
        }
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.09)))
        for km in stride(from: 0.0, through: 12, by: 2) {
            let y = size.height * (1 - km * 1000 / top)
            var p = Path()
            p.move(to: CGPoint(x: 0, y: y))
            p.addLine(to: CGPoint(x: size.width, y: y))
            ctx.stroke(p, with: .color(Color(white: 0.2)), lineWidth: 0.5)
            if km > 0 && km < 12 {
                ctx.draw(Text("\(Int(km))").font(.system(size: 8)).foregroundStyle(Color(white: 0.5)), at: CGPoint(x: 7, y: y - 6))
            }
        }
        for t in stride(from: -100.0, through: 40, by: 10) {
            var p = Path()
            p.move(to: point(t, 0))
            p.addLine(to: point(t, top))
            let special = t == 0 || t == -10 || t == -20
            ctx.stroke(p, with: .color(special ? colour(t).opacity(0.7) : Color(white: 0.18)), lineWidth: special ? 1 : 0.5)
        }
        func trace(_ profile: AtmosphericProfile, _ value: (AtmosphericProfile.Level) -> Double?, _ colour: Color, dashed: Bool) {
            var p = Path()
            var started = false
            for level in profile.thermodynamicColumn where level.height <= top {
                guard let v = value(level) else { continue }
                let q = point(v, level.height)
                if started { p.addLine(to: q) } else { p.move(to: q); started = true }
            }
            ctx.stroke(p, with: .color(colour), style: StrokeStyle(lineWidth: dashed ? 1 : 1.6, dash: dashed ? [3, 2] : []))
        }
        for s in content.soundingProfiles {
            trace(s, { $0.temperature }, Color(red: 1, green: 0.6, blue: 0.6), dashed: true)
            trace(s, { $0.dewPoint }, Color(red: 0.6, green: 0.9, blue: 0.6), dashed: true)
        }
        if let p = content.profile {
            trace(p, { $0.temperature }, Color(red: 0.95, green: 0.3, blue: 0.3), dashed: false)
            trace(p, { $0.dewPoint }, Color(red: 0.3, green: 0.8, blue: 0.35), dashed: false)
        }
        // The isotherm markers and labels last, over the traces, each label on a backing plate.
        for (t, z) in content.isotherms.sorted(by: { $0.key < $1.key }) {
            let c = point(t, z)
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6)), with: .color(colour(t)), lineWidth: 1.2)
            let label = ctx.resolve(Text(String(format: "%.0f °C %.2f km", t, z / 1000)).font(.system(size: 8)).foregroundStyle(colour(t)))
            let frame = Self.isothermLabelFrame(marker: c, label: label.measure(in: size), chartWidth: size.width)
            ctx.fill(Path(roundedRect: frame.insetBy(dx: -2, dy: 0), cornerRadius: 2), with: .color(Color(white: 0.09).opacity(0.8)))
            ctx.draw(label, in: frame)
        }
    }

    /// Where an isotherm's label goes in the T/Td chart: right-aligned at the chart's edge at its marker's height,
    /// or just above the marker when it would cover it (the ring hid the minus sign of "−10 °C").
    static func isothermLabelFrame(marker: CGPoint, label: CGSize, chartWidth: CGFloat) -> CGRect {
        var frame = CGRect(x: chartWidth - 4 - label.width, y: marker.y - label.height / 2, width: label.width, height: label.height)
        let ring = CGRect(x: marker.x - 6, y: marker.y - 6, width: 12, height: 12)   // the 3 pt ring and a margin
        if frame.intersects(ring) { frame.origin.y = ring.minY - label.height }
        return frame
    }

    /// Hodograph: rings every 10 m/s; the model wind 0–10 km AGL coloured by height (0–3 red, 3–6 yellow, 6–10
    /// blue), the radar's VAD as circles, Bunkers right (R) / left (L), the 0–6 km mean (M) and the SRV motion (S).
    private func drawHodograph(_ ctx: GraphicsContext, _ size: CGSize) {
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.09)))
        let winds = content.profile?.windColumn.filter { $0.heightAGL <= 10_000 } ?? []
        let speeds = winds.map(\.wind.speed) + content.vad.map(\.wind.speed) + [content.bunkersRight?.speed ?? 0, 20]
        let limit = (min(80, speeds.max() ?? 20) / 10).rounded(.up) * 10 + 5
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let scale = min(size.width, size.height) / 2 / limit
        func point(_ w: WindVector) -> CGPoint { CGPoint(x: centre.x + w.u * scale, y: centre.y - w.v * scale) }
        for r in stride(from: 10.0, through: limit, by: 10) {
            ctx.stroke(Path(ellipseIn: CGRect(x: centre.x - r * scale, y: centre.y - r * scale, width: 2 * r * scale, height: 2 * r * scale)),
                       with: .color(Color(white: 0.22)), lineWidth: 0.5)
            ctx.draw(Text("\(Int(r))").font(.system(size: 7)).foregroundStyle(Color(white: 0.45)), at: CGPoint(x: centre.x + r * scale - 6, y: centre.y + 6))
        }
        var axes = Path()
        axes.move(to: CGPoint(x: 0, y: centre.y)); axes.addLine(to: CGPoint(x: size.width, y: centre.y))
        axes.move(to: CGPoint(x: centre.x, y: 0)); axes.addLine(to: CGPoint(x: centre.x, y: size.height))
        ctx.stroke(axes, with: .color(Color(white: 0.25)), lineWidth: 0.5)
        for (a, b) in zip(winds, winds.dropFirst()) {
            var p = Path()
            p.move(to: point(a.wind))
            p.addLine(to: point(b.wind))
            let h = (a.heightAGL + b.heightAGL) / 2
            let c: Color = h < 3000 ? Color(red: 0.95, green: 0.35, blue: 0.35) : (h < 6000 ? Color(red: 0.95, green: 0.85, blue: 0.3) : Color(red: 0.4, green: 0.7, blue: 1))
            ctx.stroke(p, with: .color(c), lineWidth: 1.8)
        }
        for level in content.vad where level.height <= 10_000 {
            let q = point(level.wind)
            ctx.stroke(Path(ellipseIn: CGRect(x: q.x - 2.5, y: q.y - 2.5, width: 5, height: 5)), with: .color(Color.white.opacity(0.85)), lineWidth: 1)
        }
        func mark(_ w: WindVector?, _ label: String, _ c: Color) {
            guard let w else { return }
            let q = point(w)
            ctx.fill(Path(ellipseIn: CGRect(x: q.x - 3, y: q.y - 3, width: 6, height: 6)), with: .color(c))
            ctx.draw(Text(label).font(.system(size: 9, weight: .bold)).foregroundStyle(c), at: CGPoint(x: q.x + 8, y: q.y - 6))
        }
        mark(content.meanWind, "M", Color(white: 0.85))
        mark(content.bunkersRight, "R", Color(red: 1, green: 0.55, blue: 0.3))
        mark(content.bunkersLeft, "L", Color(red: 0.5, green: 0.75, blue: 1))
        if let w = content.srvMotion {
            let q = point(w), c = Color(red: 0.9, green: 0.5, blue: 1)
            ctx.stroke(Path(ellipseIn: CGRect(x: q.x - 5, y: q.y - 5, width: 10, height: 10)), with: .color(c), lineWidth: 1.4)
            ctx.draw(Text("S").font(.system(size: 9, weight: .bold)).foregroundStyle(c), at: CGPoint(x: q.x - 9, y: q.y + 9))
        }
        ctx.draw(Text("m/s").font(.system(size: 8)).foregroundStyle(Color(white: 0.5)), at: CGPoint(x: 14, y: 8))
    }

    private func colour(_ t: Double) -> Color {
        let c = ViewerModel.isothermColours[t] ?? RGBA8(hex: 0xffffff, alpha: 255)
        return Color(red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
    }
}

/// The panel inside the analysis panel stack.
final class EnvironmentPanelHost: NSHostingView<EnvironmentPanelView> {
    required init(rootView: EnvironmentPanelView) {
        super.init(rootView: rootView)
    }

    convenience init() {
        self.init(rootView: EnvironmentPanelView(content: EnvironmentPanelContent()))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(from model: ViewerModel) {
        rootView = EnvironmentPanelView(content: model.environmentPanelContent(), scrollable: true,
                                        onFetch: { [weak model] in model?.fetchEnvironment() },
                                        onDecline: { [weak model] in model?.declineEnvironment() },
                                        onCancel: { [weak model] in model?.cancelEnvironment() })
    }
}

extension ViewerModel {
    /// The panel's content for the shown volume.
    func environmentPanelContent(key: String? = nil) -> EnvironmentPanelContent {
        var c = EnvironmentPanelContent()
        let key = key ?? current?.key
        guard let loaded = volumes.first(where: { $0.key == key }) ?? current else {
            c.status = "Load a volume: the environment is fetched for the loaded radar and times."
            return c
        }
        let site = loaded.volume.site
        c.title = "Environment · \(site.name) \(EnvironmentFormat.hour(loaded.time))"
        let ec = environment.cases[AnalysisStore.siteID(loaded.volume)]
        c.prompt = ec?.status == .awaitingConsent ? environmentPrompt : nil
        c.fetching = ec?.status == .fetching || ec?.status == .planning
        c.canFetch = !c.fetching
        if ec == nil || ec?.status != .ready || ec?.data == nil { c.status = environmentStatusText ?? "No environment yet (⌥⇧E fetches it)." }
        if let a = analysis.analysis(loaded.key) {
            c.srvTitle = a.motionTitle
            c.srvMotion = a.motion
            if let vad = a.vad { c.vad = vad.levels.map { ($0.height - site.height, $0.wind) } }
        }
        c.freezing = freezingLevelLines(loaded.key)
        guard let ec else { return c }
        if let plan = ec.plan {
            c.reason = plan.reason
            if c.source.isEmpty { c.source = "Source: " + plan.sourceName }
        }
        guard let data = ec.data else { return c }
        c.soundingNotes = data.soundingNotes
        if let (d, e) = environment(for: loaded.key) {
            let p = e.profile
            c.profile = p
            c.source = d.label + " (" + p.kind.description + ")"
            var validity: [String] = []
            if let ti = p.timeInterpolation {
                validity.append("valid \(EnvironmentFormat.hour(loaded.time)), interpolated between \(EnvironmentFormat.hour(ti.earlier)) and \(EnvironmentFormat.hour(ti.later))")
            } else {
                validity.append("valid \(EnvironmentFormat.hour(p.validTime)); offset from the volume " + EnvironmentFormat.offset(p.timeOffset))
            }
            validity.append(String(format: "at the radar %.3f° %.3f° (distance %@)", p.location.latitude, p.location.longitude,
                                   EnvironmentFormat.distance(p.distance)) + (p.groundHeight.map { String(format: "; model ground %.0f m", $0) } ?? ""))
            if let r = d.resolution { validity.append(String(format: "grid %.1f km; values describe a %.0f km area, not a storm's updraught", r / 1000, r / 1000)) }
            c.validity = validity
            c.levels = Self.levelRows(e.diagnostics)
            c.winds = Self.windRows(e.diagnostics)
            c.thermo = Self.thermoRows(e.diagnostics)
            c.bunkersRight = e.diagnostics.stormMotion?.value.right
            c.bunkersLeft = e.diagnostics.stormMotion?.value.left
            c.meanWind = e.diagnostics.meanWind06?.value
            for t in IsothermSet.temperatures { if let h = e.isotherms.flat[t] { c.isotherms[t] = h } }
            let reach = loaded.volume.sweeps.map(\.maxRange).max() ?? 250_000
            if let x = e.isotherms.surfaces[0]?.extremes(around: LatLon(site), radius: reach) {
                c.notes.append(String(format: "0 °C within the radar's reach (model grid): %.2f km at %.2f°N %.2f°E to %.2f km at %.2f°N %.2f°E",
                                      x.low.height / 1000, x.low.point.latitude, x.low.point.longitude,
                                      x.high.height / 1000, x.high.point.latitude, x.high.point.longitude))
            }
            for (s, sd) in zip(data.soundings, data.soundingDiagnostics) {
                c.soundingProfiles.append(s.profile)
                c.soundings.append(Self.soundingColumn(s, sd, model: e.diagnostics))
            }
        } else if !data.hourly.isEmpty {
            c.status = "The model covers \(EnvironmentFormat.hour(data.hourly.first?.validTime ?? loaded.time))–\(EnvironmentFormat.hour(data.hourly.last?.validTime ?? loaded.time)): not this volume's time (⌥⇧E fetches it)"
        }
        if data.hourly.isEmpty, !data.soundings.isEmpty {
            for (s, sd) in zip(data.soundings, data.soundingDiagnostics) {
                c.soundingProfiles.append(s.profile)
                c.soundings.append(Self.soundingColumn(s, sd, model: nil))
            }
        }
        c.notes += data.notes.prefix(3)
        c.notes.append(String(format: "Fetched in %.0f s: %d cached, %d fetched, %@", data.seconds, data.report.cached, data.report.fetched,
                              EnvironmentCost.megabytes(data.report.bytes)))
        if !data.attribution.isEmpty, !data.hourly.isEmpty { c.credits.append(data.attribution) }
        for s in data.soundings {
            let a = s.profile.attribution
            if !a.isEmpty, !c.credits.contains(a) { c.credits.append(a) }
        }
        return c
    }

    static func km(_ v: EnvironmentValue<Double>?) -> String {
        v.map { String(format: "%.2f", $0.value / 1000) + ($0.typicalError.map { String(format: " ±%.2f", $0 / 1000) } ?? "") } ?? "—"
    }

    static func levelRows(_ d: EnvironmentDiagnostics) -> [EnvironmentRow] {
        let belowGround = d.freezingLevel == nil && d.zeroCrossings.atOrBelowGround
        var rows = [
            EnvironmentRow(name: "0 °C (freezing)", value: belowGround ? "at the ground" : km(d.freezingLevel),
                           reliability: d.freezingLevel?.reliability.rawValue,
                           note: belowGround ? String(format: "whole column ≤ 0 °C (%.1f °C at the ground)", d.zeroCrossings.groundValue ?? .nan)
                               : d.zeroCrossings.crossings.count > 1 ? "\(d.zeroCrossings.crossings.count) crossings" : "worse near storms"),
            EnvironmentRow(name: "−10 °C", value: km(d.isotherm10), reliability: d.isotherm10?.reliability.rawValue, note: nil),
            EnvironmentRow(name: "−20 °C", value: km(d.isotherm20), reliability: d.isotherm20?.reliability.rawValue, note: nil),
            EnvironmentRow(name: "Wet-bulb 0 °C", value: km(d.wetBulbZero), reliability: d.wetBulbZero?.reliability.rawValue,
                           note: "low: humidity-sensitive"),
        ]
        if let lcl = d.lclAGL { rows.append(EnvironmentRow(name: "LCL (AGL)", value: km(lcl), reliability: lcl.reliability.rawValue, note: nil)) }
        return rows
    }

    static func wind(_ w: WindVector) -> String { String(format: "%03.0f°/%.1f", w.directionFrom, w.speed) }

    static func windRows(_ d: EnvironmentDiagnostics) -> [EnvironmentRow] {
        var rows: [EnvironmentRow] = []
        func shear(_ name: String, _ v: EnvironmentValue<SoundingWind.BulkShear>?) {
            guard let v else { return }
            rows.append(EnvironmentRow(name: name, value: String(format: "%.1f", v.value.speed), reliability: v.reliability.rawValue,
                                       note: String(format: "%.0f–%.0f m AGL", v.value.layer.bottom, v.value.layer.top)))
        }
        shear("Shear 0–1 km", d.shear01)
        shear("Shear 0–3 km", d.shear03)
        shear("Shear 0–6 km", d.shear06)
        if let m = d.meanWind06 {
            rows.append(EnvironmentRow(name: "Mean wind 0–6 km", value: wind(m.value), reliability: m.reliability.rawValue, note: nil))
        }
        if let s = d.stormMotion {
            let method = s.value.method == .effectiveLayer ? "effective layer" : "0–6 km"
            rows.append(EnvironmentRow(name: "Bunkers right", value: wind(s.value.right), reliability: s.reliability.rawValue, note: method))
            rows.append(EnvironmentRow(name: "Bunkers left", value: wind(s.value.left), reliability: s.reliability.rawValue, note: method))
        }
        if let h = d.srh01 { rows.append(EnvironmentRow(name: "SRH 0–1 km", value: String(format: "%.0f m²/s²", h.value), reliability: h.reliability.rawValue, note: "right mover")) }
        if let h = d.srh03 { rows.append(EnvironmentRow(name: "SRH 0–3 km", value: String(format: "%.0f m²/s²", h.value), reliability: h.reliability.rawValue, note: "right mover")) }
        return rows
    }

    static func thermoRows(_ d: EnvironmentDiagnostics) -> [EnvironmentRow] {
        var rows: [EnvironmentRow] = []
        func parcel(_ name: String, _ v: EnvironmentValue<ParcelResult>?) {
            guard let v else { return }
            let cin = v.value.cin.map { String(format: ", CIN %.0f", $0) } ?? ""
            rows.append(EnvironmentRow(name: name, value: String(format: "CAPE %.0f%@", v.value.cape, cin), reliability: v.reliability.rawValue,
                                       note: nil))
        }
        parcel("Surface-based", d.surfaceBased)
        parcel("Mixed-layer", d.mixedLayer)
        parcel("Most-unstable", d.mostUnstable)
        if let l = d.lapseRate700500 {
            rows.append(EnvironmentRow(name: "Lapse 700–500 hPa", value: String(format: "%.1f K/km", l.value), reliability: l.reliability.rawValue, note: nil))
        }
        return rows
    }

    /// A sounding's values with the differences from the model (sounding − model).
    static func soundingColumn(_ s: SoundingMatch, _ d: EnvironmentDiagnostics, model m: EnvironmentDiagnostics?) -> EnvironmentSoundingColumn {
        func diff(_ a: Double?, _ b: Double?, _ scale: Double, _ format: String) -> String? {
            guard let a, let b else { return nil }
            return String(format: format, (a - b) / scale)
        }
        var rows: [EnvironmentRow] = []
        func level(_ name: String, _ a: EnvironmentValue<Double>?, _ b: EnvironmentValue<Double>?) {
            guard let a else { return }
            rows.append(EnvironmentRow(name: name, value: String(format: "%.2f km (%.0f m)", a.value / 1000, a.value), reliability: a.reliability.rawValue,
                                       note: diff(a.value, b?.value, 1000, "%+.2f km vs model")))
        }
        level("0 °C", d.freezingLevel, m?.freezingLevel)
        level("−10 °C", d.isotherm10, m?.isotherm10)
        level("−20 °C", d.isotherm20, m?.isotherm20)
        if let sh = d.shear06 {
            rows.append(EnvironmentRow(name: "Shear 0–6 km", value: String(format: "%.1f m/s", sh.value.speed), reliability: sh.reliability.rawValue,
                                       note: diff(sh.value.speed, m?.shear06?.value.speed, 1, "%+.1f m/s vs model")))
        }
        if let b = d.stormMotion {
            rows.append(EnvironmentRow(name: "Bunkers right", value: wind(b.value.right), reliability: b.reliability.rawValue,
                                       note: m?.stormMotion.map { String(format: "model %@", wind($0.value.right)) }))
        }
        if let mu = d.mostUnstable {
            rows.append(EnvironmentRow(name: "MU CAPE", value: String(format: "%.0f J/kg", mu.value.cape), reliability: mu.reliability.rawValue,
                                       note: diff(mu.value.cape, m?.mostUnstable?.value.cape, 1, "%+.0f vs model")))
        }
        let station = s.profile.station
        let title = soundingLabel(s) + (station?.wmo.map { " (WMO \($0))" } ?? "")
        return EnvironmentSoundingColumn(title: title, subtitle: soundingOffset(s) + " · " + (s.sourceID == "igra" ? "IGRA v2" : "FMI open data"),
                                         rows: rows)
    }
}
