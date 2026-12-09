import Foundation

extension CommandLineOptions {
    /// A freezing level from the command line, in metres MSL: "2.9km", "2.9 km", "2900m", "2900 m"; a bare number is
    /// metres when ≥ 100 (the old form, kept for compatibility) and kilometres below (2.9 = 2.9 km). Nil when it is not
    /// a number or lies outside 0…10 km.
    static func freezingLevelMetres(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        let metres: Double?
        if t.hasSuffix("km") {
            metres = Double(t.dropLast(2).trimmingCharacters(in: .whitespaces)).map { $0 * 1000 }
        } else if t.hasSuffix("m") {
            metres = Double(t.dropLast(1).trimmingCharacters(in: .whitespaces))
        } else {
            metres = Double(t).map { $0 >= 100 ? $0 : $0 * 1000 }
        }
        guard let m = metres, m.isFinite, m >= 0, m <= 10_000 else { return nil }
        return m
    }
}
