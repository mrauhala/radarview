import Foundation
import RadarCore
import RadarModel
import RadarRender

// MARK: Hodograph viewport

extension ViewerModel {
    /// The chart of hodograph viewport `i` (nil when it shows something else or has no volume).
    func hodographChart(_ i: Int) -> ViewportChart? {
        guard viewports[safe: i]?.content.kind == .hodograph, let content = hodographContent(i) else { return nil }
        return ViewportChart(key: content) { ctx, rect in AnalysisCharts.drawHodographs(ctx, rect: rect, content: content) }
    }

    /// What hodograph viewport `i` shows: the VAD of its volume and, with an environment loaded, the model's wind
    /// profile at the volume's time; the storm motion in use; each profile's Bunkers movers, shear and SRH.
    func hodographContent(_ i: Int) -> HodographChartContent? {
        guard let loaded = loaded(i) else { return nil }
        let volume = loaded.volume
        let siteHeight = volume.site.height
        var c = HodographChartContent()
        let a = analysis.analysis(loaded.key)
        c.motion = a?.motion
        c.motionTitle = a?.motionTitle
        func srh(_ bunkers: SoundingWind.StormMotion?) -> (WindVector?, String, String) {
            if let m = c.motion { return (m, "×", "×") }
            if let r = bunkers?.right { return (r, "this profile's R", "R") }
            return (nil, "", "")
        }
        func km(_ m: Double) -> String { String(format: "%.1f", m / 1000) }

        // The radar's VAD.
        if let vad = a?.vad, !vad.levels.isEmpty {
            let column = vad.levels.map { (heightAGL: $0.height - siteHeight, wind: $0.wind) }
            let bunkers = SoundingWind.bunkers(column)
            let lowest = column.first?.heightAGL ?? 0, highest = column.last?.heightAGL ?? 0
            let note: String
            if bunkers != nil {
                note = "0–6 km of this VAD"
            } else if highest < 6000 {
                note = "the VAD stops at \(km(highest)) km, short of 6 km"
            } else {
                note = "the VAD starts at \(km(lowest)) km, above 0.5 km"
            }
            let (motion, name, short) = srh(bunkers)
            var subtitle = ["\(vad.levels.count) levels \(km(lowest))–\(km(highest)) km above the radar",
                            vad.velocityQuantity.name]
            if let top = vad.scanTop, top - siteHeight < 6000 { subtitle.append("the scan reaches \(km(top - siteHeight)) km") }
            c.traces.append(.init(title: "Radar VAD · " + Presentation.utcTime(vad.time),
                                  subtitle: subtitle.joined(separator: " · "),
                                  levels: column.map { .init(height: $0.heightAGL, wind: $0.wind) },
                                  right: bunkers?.right, left: bunkers?.left,
                                  readout: HodographChartContent.readout(column, motion: motion, motionName: name,
                                                                         bunkers: bunkers, bunkersNote: note),
                                  compact: HodographChartContent.readout(column, motion: motion, motionName: name, bunkers: bunkers,
                                                                         bunkersNote: note, compact: true, shortName: short),
                                  model: false))
        } else if a == nil {
            c.message = "VAD: waiting for the analysis of this volume"
        } else if a?.vad == nil {
            c.message = "VAD: no radial velocity in this volume"
        } else {
            c.message = "VAD: too few velocity gates in this volume"
        }

        // The model's profile at the volume's time.
        if let (data, e) = environment(for: loaded.key) {
            let column = e.profile.windColumn
            if column.count >= 2 {
                let motion = e.diagnostics.stormMotion?.value
                let method = motion.map { $0.method == .effectiveLayer ? "model, effective layer" : "model, 0–6 km" }
                let (srhMotion, name, short) = srh(motion)
                let note = method ?? "the model column does not give them"
                let when = e.profile.timeInterpolation != nil ? "interpolated to " + Presentation.utcTime(loaded.time)
                    : "valid " + EnvironmentFormat.hour(e.profile.validTime)
                let subtitle = [data.label + " (" + e.profile.kind.description + ")", when,
                                e.profile.distance < 1000 ? "at the radar" : EnvironmentFormat.distance(e.profile.distance) + " from the radar",
                                "km above the model ground"]
                c.traces.append(.init(title: "Model", subtitle: subtitle.joined(separator: " · "),
                                      levels: column.map { .init(height: $0.heightAGL, wind: $0.wind) },
                                      right: motion?.right, left: motion?.left,
                                      readout: HodographChartContent.readout(column, motion: srhMotion, motionName: name, bunkers: motion,
                                                                             bunkersNote: note),
                                      compact: HodographChartContent.readout(column, motion: srhMotion, motionName: name, bunkers: motion,
                                                                             bunkersNote: note, compact: true, shortName: short),
                                      model: true))
            } else {
                c.footer.append("The model has no winds at this volume's time.")
            }
        } else {
            c.footer.append("Model hodograph: fetch the environment (⌥⇧E).")
        }
        return c
    }
}
