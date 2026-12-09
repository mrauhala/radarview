import Foundation
import RadarData

/// Live-mode and DWD choices (UserDefaults).
enum LivePreferences {
    /// Completed volumes kept in the timeline while live (the assembled live volume comes on top).
    static let retainedRange = 2...36

    static var retainedVolumes: Int {
        get {
            let value = UserDefaults.standard.integer(forKey: "liveRetainedVolumes")
            return value == 0 ? 12 : min(retainedRange.upperBound, max(retainedRange.lowerBound, value))
        }
        set { UserDefaults.standard.set(newValue, forKey: "liveRetainedVolumes") }
    }

    /// Sweeps older than this are flagged stale (seconds).
    static var staleAfter: TimeInterval {
        get {
            let value = UserDefaults.standard.double(forKey: "liveStaleAfter")
            return value <= 0 ? 15 * 60 : value
        }
        set { UserDefaults.standard.set(newValue, forKey: "liveStaleAfter") }
    }

    /// DWD moment set: "basic", "specialist" or "complete".
    static var dwdMoments: DWDMomentSet {
        get { DWDMomentSet(rawValue: UserDefaults.standard.string(forKey: "dwdMoments") ?? "") ?? .specialist }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "dwdMoments") }
    }

    /// DWD: also the terrain-following precipitation scan (live mode adds it as its own sweep).
    static var dwdPrecipitation: Bool {
        get { UserDefaults.standard.object(forKey: "dwdPrecipitation") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "dwdPrecipitation") }
    }

    /// The configuration live mode and the browser use for DWD.
    static func dwdConfiguration(products: [DWDSource.Product]? = nil) -> DWDSource.Configuration {
        DWDSource.Configuration(products: products ?? (dwdPrecipitation ? [.volume, .precip] : [.volume]),
                                moments: dwdMoments.moments)
    }
}

/// DWD's three moment sets, with what each costs per 5-minute volume scan (measured at Isen, light rain).
enum DWDMomentSet: String, CaseIterable, Identifiable, Sendable {
    case basic, specialist, complete

    var id: String { rawValue }

    var moments: [DWDSource.Moment] {
        switch self {
        case .basic: DWDSource.Configuration.basic
        case .specialist: DWDSource.Configuration.specialist
        case .complete: DWDSource.Configuration.complete
        }
    }

    var title: String {
        switch self {
        case .basic: "Basic"
        case .specialist: "Specialist"
        case .complete: "Complete"
        }
    }

    /// Moments, requests and bytes per volume scan (10 sweeps) and per precipitation scan.
    var cost: String {
        switch self {
        case .basic: "DBZH, VRADH · 20 requests ≈ 3 MB per volume · 2 requests per precipitation scan"
        case .specialist: "+ TH, ZDR, KDP, UZDR, URHOHV, UPHIDP · 80 requests ≈ 21 MB per volume · 8 ≈ 3 MB per precipitation scan"
        case .complete: "+ TV · 90 requests ≈ 23 MB per volume · 9 per precipitation scan"
        }
    }

    /// The event-option name ("basic", …).
    var option: String { rawValue }
}
