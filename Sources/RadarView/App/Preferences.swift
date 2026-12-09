import Foundation
import RadarData
import RadarModel
import RadarRender

/// Remembered choices (UserDefaults).
enum Preferences {
    private static let sourceKey = "sourceID"
    private static let siteKey = "siteID"

    static var sourceID: String {
        get { UserDefaults.standard.string(forKey: sourceKey) ?? "fmi" }
        set { UserDefaults.standard.set(newValue, forKey: sourceKey) }
    }

    static var siteID: String {
        get { UserDefaults.standard.string(forKey: siteKey) ?? "fivih" }
        set { UserDefaults.standard.set(newValue, forKey: siteKey) }
    }

    /// The last layout: "preset:N" (⌘N) or "layout:<raw layout>".
    static var lastLayout: String {
        get { UserDefaults.standard.string(forKey: "lastLayout") ?? "preset:1" }
        set { UserDefaults.standard.set(newValue, forKey: "lastLayout") }
    }

    /// View ▸ Link toggles (all on by default).
    static var links: ViewLinks {
        get { UserDefaults.standard.object(forKey: "viewLinks").map { ViewLinks(rawValue: ($0 as? Int) ?? 7) } ?? .all }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "viewLinks") }
    }

    static var coloursLocked: Bool {
        get { UserDefaults.standard.bool(forKey: "coloursLocked") }
        set { UserDefaults.standard.set(newValue, forKey: "coloursLocked") }
    }

    /// Analysis tool state (velocity mode, storm motion, cell options, panels, couplet measurements), as JSON.
    static var analysisSettings: AnalysisSettings {
        get {
            guard let data = UserDefaults.standard.data(forKey: "analysisSettings"),
                  let settings = try? JSONDecoder().decode(AnalysisSettings.self, from: data) else { return AnalysisSettings() }
            return settings
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: "analysisSettings") }
        }
    }

    /// Composite method, diagnostic, time tolerance, dual-Doppler lobes and weighting (M6), as JSON.
    static var compositeSettings: CompositeSettings {
        get {
            guard let data = UserDefaults.standard.data(forKey: "compositeSettings"),
                  let settings = try? JSONDecoder().decode(CompositeSettings.self, from: data) else { return CompositeSettings() }
            return settings
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: "compositeSettings") }
        }
    }

    /// The remembered source and site, falling back to the first known ones.
    static func sourceAndSite() async -> (any RadarSource, RadarSite)? {
        guard let source = RadarSources.source(id: sourceID) ?? RadarSources.all.first else { return nil }
        guard let sites = try? await source.sites(), !sites.isEmpty else { return nil }
        let site = sites.first { $0.id == siteID } ?? sites[0]
        return (source, site)
    }
}
