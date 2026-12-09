import Foundation

/// One candidate freezing level (m MSL) with where it comes from and how far it can be trusted.
public struct FreezingLevelCandidate: Sendable, Hashable, Codable {
    public enum Origin: String, Sendable, Hashable, Codable {
        /// Entered by the user (a sounding, a forecast, local knowledge).
        case user
        /// A model or reanalysis column (ERA5, MEPS, Open-Meteo) at the place and time.
        case model
        /// An observed radiosonde ascent near the place and time.
        case sounding
        /// The radar's own melting-layer (bright-band) estimate.
        case brightBand
    }

    public var origin: Origin
    /// m MSL.
    public var height: Double
    /// "yours", "ERA5 0.25°", "Jokioinen 12Z sounding", "bright band 14:55".
    public var label: String
    public var reliability: EnvironmentReliability?
    /// Typical error (m), when known.
    public var typicalError: Double?
    /// Caveats in a few words: "worse near storms", "120 km away, 1.5 h earlier".
    public var caveat: String?

    public init(origin: Origin, height: Double, label: String, reliability: EnvironmentReliability? = nil,
                typicalError: Double? = nil, caveat: String? = nil) {
        self.origin = origin
        self.height = height
        self.label = label
        self.reliability = reliability
        self.typicalError = typicalError
        self.caveat = caveat
    }

    /// "2.92 km MSL — ERA5 0.25°, ±0.1 km typical, worse near storms".
    public var text: String {
        var parts = [label]
        if let e = typicalError { parts.append(String(format: "±%.1f km typical", max(0.1, e / 1000))) }
        if let r = reliability, origin != .user { parts.append(r.rawValue + " reliability") }
        if let c = caveat, !c.isEmpty { parts.append(c) }
        return String(format: "%.2f km MSL — ", height / 1000) + parts.joined(separator: ", ")
    }

    /// The model value as a candidate: its reliability and typical error from `EnvironmentDiagnostics`, the caveat
    /// that convection lifts the 0 °C level locally (and that it is the radar-site column when `atSite`).
    public static func model(_ value: EnvironmentValue<Double>, label: String, atSite: Bool) -> FreezingLevelCandidate {
        FreezingLevelCandidate(origin: .model, height: value.value, label: label, reliability: value.reliability,
                               typicalError: value.typicalError,
                               caveat: atSite ? "at the radar site; worse near storms" : "worse near storms")
    }
}

/// The freezing level a product uses, the rule that picked it, and the others as cross-checks.
public struct FreezingLevelChoice: Sendable, Hashable, Codable {
    public var used: FreezingLevelCandidate
    /// The other candidates, each with its difference from `used` (candidate − used, m).
    public var crossChecks: [CrossCheck]

    public struct CrossCheck: Sendable, Hashable, Codable {
        public var candidate: FreezingLevelCandidate
        public var difference: Double
    }

    public var height: Double { used.height }

    /// "freezing level 2.92 km MSL — ERA5 0.25°, ±0.1 km typical, worse near storms".
    public var text: String { "freezing level " + used.text }

    /// "Jokioinen 12Z sounding 2.89 km (−0.03 km); bright band none".
    public var crossCheckText: String {
        crossChecks.map { c in
            String(format: "%@ %.2f km (%+.2f km)", c.candidate.label, c.candidate.height / 1000, c.difference / 1000)
        }.joined(separator: "; ")
    }
}

extension FreezingLevel {
    /// The precedence rule for every product that needs a freezing level (POH, hail products, bright-band
    /// interpretation, captions):
    ///
    /// 1. the user's value;
    /// 2. the model profile at the place and time — or the nearest sounding instead when `preferSounding`
    ///    (the user picked it) and one is there;
    /// 3. the radar's bright-band estimate when confident (`level(user:estimate:minimumConfidence:)`).
    ///
    /// Every other available value is returned as a cross-check with its difference. Nil when there is none.
    public static func choose(user: Double?, model: FreezingLevelCandidate?, sounding: FreezingLevelCandidate?,
                              preferSounding: Bool = false, brightBand: Estimate?,
                              minimumConfidence: Double = 0.5) -> FreezingLevelChoice? {
        var bright: FreezingLevelCandidate?
        if let e = brightBand, let h = level(user: nil, estimate: e, minimumConfidence: minimumConfidence) {
            bright = FreezingLevelCandidate(origin: .brightBand, height: h,
                                            label: "bright band" + (e.time.map { " " + Self.hhmm($0) } ?? ""),
                                            reliability: e.confidence >= 0.75 ? .moderate : .low, typicalError: 300,
                                            caveat: String(format: "confidence %.0f %%, ring average around the radar", 100 * e.confidence))
        }
        let userCandidate = user.map { FreezingLevelCandidate(origin: .user, height: $0, label: "yours") }
        let order: [FreezingLevelCandidate?] = preferSounding
            ? [userCandidate, sounding, model, bright]
            : [userCandidate, model, sounding, bright]
        let available = order.compactMap { $0 }
        // A sounding is a cross-check, never the default without the user's choice: it is far away or hours off.
        guard let used = available.first(where: { $0.origin != .sounding || preferSounding }) else { return nil }
        let checks = available.filter { $0 != used }.map { FreezingLevelChoice.CrossCheck(candidate: $0, difference: $0.height - used.height) }
        return FreezingLevelChoice(used: used, crossChecks: checks)
    }

    static func hhmm(_ date: Date) -> String {
        let s = Int(date.timeIntervalSince1970.rounded())
        let day = ((s % 86_400) + 86_400) % 86_400
        return String(format: "%02d:%02d", day / 3600, day % 3600 / 60)
    }
}
