import CoreGraphics
import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// The shared 4D cursor: a point picked in one viewport is drawn at the same geographic point in every
/// other viewport (to well under a gate), whatever their sizes and cameras.
@Suite struct CursorMappingTests {
    static let bounds = CGRect(x: 0, y: 0, width: 3000, height: 1800)
    static let volume = Synthetic.volume([Synthetic.sweep(rays: 360, bins: 500, rangeStep: 500, elevation: 0.5)])
    static var site: GeoPoint { GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude) }

    static func viewports(_ layout: ViewportLayout, contents: [ViewportContent], cameras: [Camera]) throws -> [Viewport] {
        let context = try #require(PPIRenderTests.context)
        let gpu = try GPUVolume.upload(volume, context: context)
        return zip(layout.rects(in: bounds, gap: 2), zip(contents, cameras)).map { rect, pair in
            let layers = pair.0 == .ppi ? [PPILayer(volume: gpu, sweepIndex: 0, quantity: .dbzh, scale: ColorScales.reflectivity)] : []
            return Viewport(rect: rect, camera: pair.1, content: pair.0, layers: layers)
        }
    }

    /// Distance (m) between the cursor point and where viewport `v` draws it, read back through its camera.
    static func error(_ cursor: Cursor4D, in v: Viewport) throws -> Double {
        let mark = try #require(v.cursorMarks(for: cursor, uiScale: 2).first)
        let back = v.camera.geoPoint(atPixel: mark.pixel, centrePixel: v.centrePixel)
        return Sphere.distanceAndBearing(from: cursor.point, to: back).distance
    }

    @Test(arguments: [false, true])
    func planViewsAgreeToSubGatePrecision(linkedCamera: Bool) throws {
        let base = Camera(centre: Self.site, metresPerPixel: 180)
        let other = Camera(centre: Sphere.destination(from: Self.site, bearing: 30, distance: 40_000), metresPerPixel: 75)
        let cameras = linkedCamera ? [base, base, base, base] : [base, other, base, other]
        let views = try Self.viewports(.twoByTwo, contents: [.ppi, .ppi, .cappi(CAPPIParameters()), .max(MAXParameters())],
                                       cameras: cameras)
        for (bearing, distance) in [(10.0, 20_000.0), (135.0, 61_000.0), (260.0, 5_500.0), (330.0, 88_000.0)] {
            let point = Sphere.destination(from: Self.site, bearing: bearing, distance: distance)
            let source = views[0]
            let pixel = source.camera.pixel(for: point, centrePixel: source.centrePixel)
            guard source.rect.contains(CGPoint(x: pixel.x, y: pixel.y)) else { continue }
            let cursor = try #require(source.cursor(atPixel: pixel, uiScale: 2))
            #expect(Sphere.distanceAndBearing(from: cursor.point, to: point).distance < 0.5)
            for v in views {
                let e = try Self.error(cursor, in: v)
                #expect(e < 1, "viewport \(v.content.kind): \(e) m off (gates are 500 m)")
            }
        }
    }

    @Test func ppiCursorCarriesTheBeamCentreHeight() throws {
        let camera = Camera(centre: Self.site, metresPerPixel: 150)
        let views = try Self.viewports(.single, contents: [.ppi], cameras: [camera])
        let point = Sphere.destination(from: Self.site, bearing: 45, distance: 100_000)
        let cursor = try #require(views[0].cursor(atPixel: camera.pixel(for: point, centrePixel: views[0].centrePixel), uiScale: 2))
        let expected = try #require(Viewport.beamCentreHeight(at: point, site: Self.volume.site, elevation: 0.5))
        #expect(abs((cursor.height ?? 0) - expected) < 1)
        // 0.5° at 100 km under 4/3 earth: about 1.0 km above the antenna plus the 200 m site height.
        #expect(abs(expected - 1_660) < 150)
        #expect(cursor.time == Self.volume.nominalTime)
    }

    @Test func sectionAndPlanViewsAgree() throws {
        let camera = Camera(centre: Self.site, metresPerPixel: 200)
        let section = VerticalSectionParameters.eastWest(through: Self.site, length: 160_000)
        let views = try Self.viewports(.oneByTwo, contents: [.ppi, .verticalSection(section)], cameras: [camera, camera])
        let view = try #require(views[1].sectionView(uiScale: 2))
        // Pick in the section: 60 km along, 3 km high.
        let pixel = view.pixel(distance: 60_000, altitude: 3_000)
        let cursor = try #require(views[1].cursor(atPixel: pixel, uiScale: 2))
        #expect(abs((cursor.height ?? 0) - 3_000) < 1)
        let expectedPoint = section.point(atDistance: 60_000)
        #expect(Sphere.distanceAndBearing(from: cursor.point, to: expectedPoint).distance < 1)
        #expect(try Self.error(cursor, in: views[0]) < 1)
        // And back: a point picked in the PPI on the section line lands on the section at its distance.
        let onLine = section.point(atDistance: 120_000)
        let ppiCursor = Cursor4D(point: onLine, height: 2_000)
        let mark = try #require(views[1].cursorMarks(for: ppiCursor, uiScale: 2).first)
        let position = view.distanceAndAltitude(atPixel: mark.pixel)
        #expect(abs(position.distance - 120_000) < 5 && abs(position.altitude - 2_000) < 5 && mark.offPlane < 1)
        // Without a height (a MAX column) the mark is a line through the whole section.
        let column = try #require(views[1].cursorMarks(for: Cursor4D(point: onLine), uiScale: 2).first)
        #expect(!column.hasHeight)
        if case .vertical(let r) = column.line { #expect(r == view.rect) } else { Issue.record("a vertical line") }
    }

    @Test func offPlaneDistanceOfASection() {
        let section = VerticalSectionParameters.eastWest(through: Self.site, length: 100_000)
        let north = Sphere.destination(from: Self.site, bearing: 0, distance: 10_000)
        let (along, across) = section.locate(north)
        #expect(abs(along - 50_000) < 50)
        #expect(abs(across - 10_000) < 5, "north of a west→east line is to its left (positive)")
        // Positive offsets move the line to its right (south): the old midpoint is then 2 km to its left.
        let moved = section.offset(by: 2_000)
        #expect(abs(moved.locate(section.point(atDistance: 50_000)).across - 2_000) < 5)
        #expect(abs(moved.length - section.length) < 1)
    }

    @Test func localizerTraces() {
        let section = VerticalSectionParameters.eastWest(through: Self.site, length: 100_000)
        guard case .groundTrack(let points) = ViewportContent.verticalSection(section).localizerTraces(site: nil, elevation: nil).first
        else {
            Issue.record("a section has a ground track")
            return
        }
        #expect(points.count >= 3)
        #expect(Sphere.distanceAndBearing(from: points[0], to: section.start).distance < 1)
        #expect(Sphere.distanceAndBearing(from: points.last!, to: section.end).distance < 1)
        #expect(ViewportContent.ppi.localizerTraces(site: Self.volume.site, elevation: 0.5)
            == [.sweepCone(site: Self.volume.site, elevation: 0.5)])
        #expect(ViewportContent.cappi(CAPPIParameters(height: 1500)).localizerTraces(site: nil, elevation: nil) == [.height(1500)])
        let ground = Localizer(trace: .groundTrack(points), color: RGBA8(0, 0, 0), label: "", sourceViewport: 0)
        #expect(ground.isDrawn(in: .ppi) && ground.isDrawn(in: .cappi) && !ground.isDrawn(in: .verticalSection))
        let cone = Localizer(trace: .sweepCone(site: Self.volume.site, elevation: 0.5), color: RGBA8(0, 0, 0), label: "",
                             sourceViewport: 0)
        #expect(cone.isDrawn(in: .verticalSection) && !cone.isDrawn(in: .ppi))
    }

    @Test func gateLoupeReadsTheRawPlane() throws {
        let context = try #require(PPIRenderTests.context)
        let gpu = try GPUVolume.upload(Self.volume, context: context)
        let layer = PPILayer(volume: gpu, sweepIndex: 0, quantity: .dbzh, scale: ColorScales.reflectivity)
        let point = Sphere.destination(from: Self.site, bearing: 100.3, distance: 50_250)
        let loupe = try #require(GateLoupe.make(layer: layer, at: point, anchor: SIMD2(10, 10)))
        #expect(loupe.rays.count == 5 && loupe.bins.count == 7)
        let ray = try #require(loupe.rays[loupe.centreRow]), bin = try #require(loupe.bins[loupe.centreColumn])
        #expect(ray == 100 && bin == 100)
        #expect(loupe.rays == [98, 99, 100, 101, 102])
        #expect(loupe.cells[loupe.centreRow][loupe.centreColumn]?.code == Synthetic.code(ray: 100, bin: 100))
        #expect(loupe.cells[0][0]?.code == Synthetic.code(ray: 98, bin: 97))
        #expect(abs((loupe.binRanges[loupe.centreColumn] ?? 0) - 50_250) < 1)
        #expect(GateLoupe.format(-3.25, quantity: .dbzh) == "−3.2" || GateLoupe.format(-3.25, quantity: .dbzh) == "−3.3")
    }
}
