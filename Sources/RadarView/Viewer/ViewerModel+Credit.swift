import CoreGraphics
import Foundation
import RadarData
import RadarRender

extension ViewerModel {
    /// The map credit for what the plan views can name (`Basemap.nameSources`): GeoNames and "Nimistö ©
    /// Maanmittauslaitos" only where names of theirs fall inside a view within the ranks its labels reach.
    /// Cached on the views' quantised cameras (it is asked on every scene change in the window).
    func mapCredit() -> String {
        guard placeLabels != .off else { return Basemap.credit(names: []) }
        let density: PlaceLabelDensity = placeLabels == .dense ? .dense : .normal
        let s = max(uiScale, 0.1)
        let views: [Basemap.LabelledView] = viewports.indices.compactMap { i in
            guard viewports[i].content.isPlanView, let camera = viewports[i].camera else { return nil }
            let r = rect(i)
            guard r.width > 0, r.height > 0 else { return nil }
            let policy = Renderer.PlaceLabelPolicy.make(metresPerPoint: camera.metresPerPixel * s,
                                                        viewPoints: CGSize(width: r.width / s, height: r.height / s), density: density)
            return Basemap.LabelledView(latitude: camera.centre.latitude, longitude: camera.centre.longitude,
                                        halfWidth: Double(r.width) / 2 * camera.metresPerPixel,
                                        halfHeight: Double(r.height) / 2 * camera.metresPerPixel, maxRank: policy.fillRank)
        }
        let key = views.map { v in
            String(format: "%.2f,%.2f,%.0f,%.0f,%d", v.latitude, v.longitude, v.halfWidth / 500, v.halfHeight / 500, v.maxRank)
        }.joined(separator: ";")
        if let cached = MapCreditCache.last, cached.key == key { return cached.credit }
        let credit = Basemap.credit(names: Basemap.nameSources(of: views))
        MapCreditCache.last = (key, credit)
        return credit
    }
}

@MainActor enum MapCreditCache {
    static var last: (key: String, credit: String)?
}
