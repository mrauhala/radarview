import Foundation
import RadarCore
import RadarModel
import RadarRender

/// Text and scale choices shared by the window and the `--render-png` mode.
enum Presentation {
    /// The colour scale for `quantity` on `sweepIndex` of `volume`.
    ///
    /// Velocity: raw velocity spans ±NI (its aliasing interval, so folds read as jumps across the whole bar; ±32
    /// without a stated NI). A derived velocity (VRADDH, SRV) exceeds the Nyquist interval: with `adaptiveVelocity`
    /// (the default) it spans `VelocityRange` of the sweep — the 99th percentile of |V| over echo gates in tidy
    /// steps, ±8…±100 — falling back to the range its encoding states (the field's maximum) when the sweep has too
    /// few gates; without, ±max(NI, 32). The user's (or Claude's) window/level range overrides any of these
    /// (`rangeOverrides`, applied by the caller). `loopLimit`: while a loop plays or renders, the adaptive range
    /// shared by its frames (`ViewerModel.loopVelocityLimit`) replaces this sweep's own.
    static func scale(for quantity: Quantity, in volume: GPUVolume, sweepIndex: Int, palettes: PaletteSet,
                      adaptiveVelocity: Bool = true, loopLimit: Double? = nil) -> ColorScale {
        let sweep = volume.volume.sweeps.indices.contains(sweepIndex) ? volume.volume.sweeps[sweepIndex] : nil
        let plane = volume.sweeps.indices.contains(sweepIndex) ? volume.sweeps[sweepIndex].planes[quantity] : nil
        var nyquist = sweep?.nyquistVelocity
        if QuantityFamily(quantity) == .velocity, let sweep, let moment = sweep.moments[quantity],
           moment.sourceEncoding.dataType == "derived" {
            nyquist = (adaptiveVelocity ? loopLimit ?? adaptiveLimit(quantity, sweep: sweep) : nil) ?? max(nyquist ?? 32, 32)
        }
        return ColorScales.scale(for: quantity, nyquist: nyquist, set: palettes, dataRange: plane?.valueRange)
    }

    /// The adaptive range of a derived velocity on `sweep`: the robust percentile range, else the encoding's.
    static func adaptiveLimit(_ quantity: Quantity, sweep: Sweep) -> Double? {
        guard let moment = sweep.moments[quantity] else { return nil }
        let encoded = DerivedEncoding.velocityLimit(of: moment)
        guard let robust = VelocityRange.cachedLimit(of: quantity, sweep: sweep) else { return encoded }
        return min(robust, encoded ?? robust)
    }

    /// The velocity colour range in effect, for the title strip (exported images carry it as their caption):
    /// "colours ±16 m/s (adaptive)" for a derived velocity, the user's range when set; nil for raw velocity on its
    /// ±NI default (the colour bar's end labels and the NI in the title say it).
    static func velocityRangeNote(_ quantity: Quantity, sweep: Sweep?, scale: ColorScale, overridden: Bool,
                                  adaptive: Bool = true, loop: Bool = false) -> String? {
        guard QuantityFamily(quantity) == .velocity, let moment = sweep?.moments[quantity] else { return nil }
        let r = scale.range
        if overridden { return "colours " + range(r, quantity: quantity) + " (yours; ⌥W double-tap resets)" }
        guard moment.sourceEncoding.dataType == "derived" else { return nil }
        let limit = String(format: abs(r.upperBound - r.upperBound.rounded()) < 0.05 ? "±%.0f m/s" : "±%.1f m/s", r.upperBound)
        return "colours " + limit + (adaptive ? (loop ? " (adaptive, whole loop)" : " (adaptive)") : "")
    }

    /// Title strip text: identity of what is shown, and its time.
    static func title(volume: RadarVolume, sweepIndex: Int, quantity: Quantity, now: Date = Date()) -> (title: String, detail: String) {
        guard volume.sweeps.indices.contains(sweepIndex) else { return (volume.site.id, "") }
        let sweep = volume.sweeps[sweepIndex]
        var name = quantity.name
        if let source = sweep.moments[quantity]?.sourceName, source != quantity.name { name += " (\(source))" }
        var title = [siteLabel(volume), name, elevation(sweep.elevation), gate(sweep.rangeStep), "\(kilometres(sweep.maxRange)) km"]
            .joined(separator: " · ")
        if let label = supplementalLabel(sweep) { title += " · " + label }
        var detail: [String] = []
        let start = sweep.startTime ?? volume.nominalTime
        detail.append(utcStamp(start))
        if QuantityFamily(quantity) == .velocity || QuantityFamily(quantity) == .spectrumWidth,
           let ni = sweep.nyquistVelocity {
            detail.append(String(format: "NI %.1f m/s", ni))
        }
        return (title, detail.joined(separator: " · "))
    }

    /// One decimal unless the angle is a genuine hundredth (0.25°, 0.15°): NEXRAD's coverage-pattern angles are
    /// quantised to 360/8192° (0.4834 is the 0.5° cut, 8.042 the 8.0° cut).
    static func elevation(_ e: Double) -> String {
        abs(e - (e * 10).rounded() / 10) < 0.045 ? String(format: "%.1f°", e) : String(format: "%.2f°", e)
    }

    /// The radar's id as shown: NEXRAD ICAO ids in capitals (KTLX), ODIM ids as they are (fiuta).
    static func siteLabel(_ volume: RadarVolume) -> String { volume.shownSiteID }

    /// NEXRAD's repeats of the lowest cuts within a volume ("SAILS 2", "MRLE 1"), nil for ordinary sweeps.
    static func supplementalLabel(_ sweep: Sweep) -> String? {
        guard let s = sweep.attributes["supplemental"], !s.isEmpty else { return nil }
        return s
    }

    static func gate(_ step: Double) -> String {
        step >= 1000 && step.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(step / 1000)) km" : "\(Int(step.rounded())) m"
    }

    static func kilometres(_ metres: Double) -> String {
        let km = metres / 1000
        return km >= 10 ? String(Int(km.rounded())) : String(format: "%.1f", km)
    }

    static let utcFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "HH:mm:ss'Z'"
        return f
    }()

    static let utcDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm'Z'"
        return f
    }()

    static let utcStampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss'Z'"
        return f
    }()

    static func utcTime(_ date: Date) -> String { utcFormatter.string(from: date) }
    static func utcDateTime(_ date: Date) -> String { utcDateFormatter.string(from: date) }
    /// "2021-06-22 14:00:01Z": the data time in title strips.
    static func utcStamp(_ date: Date) -> String { utcStampFormatter.string(from: date) }
    /// The title strip's time where space is short: "14:00:01Z" for data of the current UTC day, else the date
    /// with minutes ("2021-06-22 14:00Z") — the date of older data is never dropped.
    static func utcCompactStamp(_ date: Date, now: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.isDate(date, inSameDayAs: now) ? utcTime(date) : utcDateTime(date)
    }

    /// Data age: 10 s resolution under 5 minutes, then minutes, hours, days.
    static func age(from date: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date).rounded(.down)))
        if seconds < 60 { return "\(seconds / 10 * 10) s" }
        if seconds < 300 { return "\(seconds / 60) min \(seconds % 60 / 10 * 10) s" }
        let minutes = seconds / 60
        if minutes < 120 { return "\(minutes) min" }
        let hours = minutes / 60
        if hours < 48 { return "\(hours) h \(minutes % 60) min" }
        return "\(hours / 24) d"
    }

    /// The age badge of an archived volume: only for data under a day old (an "age 6372 d" pill on a case study is
    /// noise); live views always show `ageBadge`.
    static func recentAgeBadge(from date: Date, now: Date, theme: Theme = .dark) -> TitleBadge? {
        now.timeIntervalSince(date) < 86_400 ? ageBadge(from: date, now: now, theme: theme) : nil
    }

    /// The title strip's age badge: green under 10 minutes, amber under 30, grey beyond.
    static func ageBadge(from date: Date, now: Date, theme: Theme = .dark) -> TitleBadge {
        let seconds = now.timeIntervalSince(date)
        let color = seconds < 600 ? theme.badgeFresh : (seconds < 1800 ? theme.badgeRecent : theme.badgeOld)
        return TitleBadge(text: "age " + age(from: date, to: now), color: color)
    }

    /// "CAPPI 2.0 km", "Vertical section 120 km", …
    /// The product and its parameters: "CAPPI 1.5 km · interpolated", "Section 142 km · beam · slab ±2 km max",
    /// "MAX 0–12 km"; a sweep set other than all is named.
    /// `quantity` decides how a mean is described (dB quantities: "dB mean of echo gates").
    static func contentTitle(_ content: ViewportContent, quantity: Quantity? = nil) -> String {
        var parts: [String]
        switch content {
        case .ppi:
            return "PPI"
        case .cappi(let p):
            parts = ["CAPPI \(kilometresPrecise(p.height)) km", p.mode.title]
            if !p.pseudo { parts.append("no fill") }
        case .max(let p):
            let name = p.operator == .max ? "MAX" : "Layer \(p.operator.title(for: quantity))"
            parts = ["\(name) \(kilometresPrecise(p.bottom))–\(kilometresPrecise(p.top)) km"]
        case .echoTop(let p):
            parts = [String(format: "Echo top ≥ %.0f dBZ (beam top)", p.threshold)]
            if p.output == .uncertainty { parts.append("uncertainty") }
        case .vil:
            parts = ["VIL"]
        case .verticalSection(let p):
            parts = [String(format: "Section %.0f km", p.length / 1000), p.mode.title]
            if p.slabHalfWidth > 0 { parts.append("slab ±\(kilometresPrecise(p.slabHalfWidth)) km \(p.slabOperator.title(for: quantity))") }
            if p.autoHeight { parts.append("auto height") }
        case .volume3D:
            return "3D volume"
        case .hail(let p):
            return p.product == .poh ? "POH (Holleman 2001)" : "MESH (Witt et al. 1998)"
        case .rotationTrack(let p):
            return "Rotation track " + p.layer.title + (p.sense == .anticyclonic ? " anticyclonic" : "")
        case .hodograph:
            return "Hodograph"
        }
        if content.sweepSelection != .all { parts.append(content.sweepSelection.title) }
        return parts.joined(separator: " · ")
    }

    /// "3.2 km": an altitude.
    static func altitude(_ metres: Double) -> String { kilometresPrecise(metres) + " km" }

    /// "65.57° N 28.24° E".
    static func coordinate(_ p: GeoPoint) -> String {
        String(format: "%.2f° %@ %.2f° %@", abs(p.latitude), p.latitude >= 0 ? "N" : "S", abs(p.longitude), p.longitude >= 0 ? "E" : "W")
    }

    /// "1.5", "12", "0.75": kilometres without trailing zeros.
    static func kilometresPrecise(_ metres: Double) -> String {
        String(format: "%g", (metres / 10).rounded() / 100)
    }

    /// States of the volume sampler, for the probe.
    static func volumeStateText(_ state: VolumeSampleState) -> String {
        switch state {
        case .outside: "outside coverage"
        case .value: "–"
        case .undetect: "undetect"
        case .nodata: "nodata"
        case .noRay: "no ray (azimuth gap)"
        case .gap: "gap between beams"
        case .belowBeams: "below the lowest beam"
        case .aboveBeams: "above the highest beam"
        case .rangeFolded: "range folded"
        }
    }

    /// "SQIH or SNR is" for a preference chain: the first name of each kind of quantity in it.
    static func chainDescription(_ chain: [Quantity]) -> String {
        var seen: Set<String> = []
        var names: [String] = []
        for q in chain where seen.insert(String(describing: QuantityFamily(q))).inserted { names.append(q.name) }
        guard !names.isEmpty else { return "This quantity is" }
        return names.joined(separator: " or ") + " is"
    }

    /// Loop speed as data minutes per second.
    static func loopSpeed(_ speed: Double) -> String {
        "\(Int((speed / 60).rounded())) min/s"
    }

    /// A colour range with units.
    static func range(_ r: ClosedRange<Double>, quantity: Quantity) -> String {
        let units = ColorScales.scale(for: quantity).units
        func f(_ v: Double) -> String {
            let text = abs(v) >= 10 || v == v.rounded() ? String(format: "%.0f", v) : String(format: "%.2f", v)
            return text.hasPrefix("-") ? "−" + text.dropFirst() : text
        }
        return "\(f(r.lowerBound))…\(f(r.upperBound))" + (units.isEmpty ? "" : " \(units)")
    }

    /// A gate's value or state.
    static func gateText(_ v: GateValue) -> String {
        switch v.state {
        case .value: return v.value.map { value($0, quantity: v.quantity) } ?? "–"
        default: return stateText(v.state)
        }
    }

    static func stateText(_ state: GateState) -> String {
        switch state {
        case .undetect: "undetect"
        case .nodata: "nodata"
        case .outside: "outside"
        case .noRay: "no ray"
        case .rangeFolded: "range folded"
        default: "–"
        }
    }

    /// Formats a physical value for a quantity, with units.
    static func value(_ v: Double, quantity: Quantity) -> String {
        let family = QuantityFamily(quantity)
        switch family {
        case .correlation, .signalQuality: return String(format: "%.3f", v)
        case .hydroClass:
            let cls = Int(v.rounded()) & 7
            let label = ColorScales.hydroClassCategories.first { $0.value == cls }?.label ?? "class \(cls)"
            return "\(Int(v.rounded())) \(label)"
        default:
            let units = ColorScales.scale(for: quantity).units
            return String(format: "%.1f", v).replacingOccurrences(of: "-", with: "−") + (units.isEmpty ? "" : " \(units)")
        }
    }
}
