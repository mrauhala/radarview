import CoreGraphics
import Foundation
import RadarModel
import simd
import Testing
@testable import RadarRender

@Suite struct VolumeSectionTests {
    static func dist(_ a: GeoPoint, _ b: GeoPoint) -> Double { Sphere.distanceAndBearing(from: a, to: b).distance }
    static let site = VolumeSynthetic.sitePoint

    static func path() -> VolumeSection {
        VolumeSection(path: [Sphere.destination(from: site, bearing: 250, distance: 120_000),
                             Sphere.destination(from: site, bearing: 100, distance: 12_000),
                             Sphere.destination(from: site, bearing: 150, distance: 215_000),
                             Sphere.destination(from: site, bearing: 170, distance: 260_000)])!
    }

    @Test func pathGeometry() {
        let section = Self.path()
        #expect(section.segmentCount == 3)
        for (i, p) in section.path.enumerated() {
            #expect(Self.dist(section.point(atDistance: section.vertexDistances[i]), p) < 1e-6)
        }
        // Segment lengths are great-circle distances.
        for i in 0..<section.segmentCount {
            let expected = Self.dist(section.path[i], section.path[i + 1])
            #expect(abs(section.vertexDistances[i + 1] - section.vertexDistances[i] - expected) < 1e-6)
        }
        // Duplicates dropped, degenerate paths rejected.
        #expect(VolumeSection(path: [Self.site, Self.site]) == nil)
        #expect(VolumeSection(path: [Self.site]) == nil)
        let doubled = VolumeSection(path: [Self.site, Self.site, Sphere.destination(from: Self.site, bearing: 0, distance: 1_000)])
        #expect(doubled?.segmentCount == 1)
        let many = (0...33).map { Sphere.destination(from: Self.site, bearing: Double($0) * 10, distance: 50_000) }
        #expect(VolumeSection(path: many) == nil)
    }

    @Test func pixelGeoRoundTrips() {
        let view = SectionView(section: Self.path(), rect: CGRect(x: 100, y: 50, width: 1_600, height: 500),
                               distanceRange: 10_000...300_000, altitudeRange: 0...12_000)
        for x in stride(from: 100.5, to: 1_700, by: 97.3) {
            for y in stride(from: 50.5, to: 550, by: 41.7) {
                let p = SIMD2(x, y)
                let location = view.location(atPixel: p)
                let back = view.pixel(for: location.point, altitude: location.altitude)
                #expect(simd_length(back.pixel - p) < 1e-4, "pixel \(p) → \(back.pixel)")
                #expect(abs(back.across) < 1e-3)
            }
        }
        // Points off the path: offset reported, pixel at the foot.
        let section = view.section
        for d in [5_000.0, 80_000, 140_000, 200_000, 280_000] {
            for across in [-9_000.0, -500, 700, 10_000] {
                let located = section.locate(section.point(atDistance: d, across: across))
                #expect(abs(located.distance - d) < 1e-3 && abs(located.across - across) < 1e-3,
                        "d \(d) across \(across): \(located)")
            }
        }
    }

    @Test func pseudoRHIRunsAlongTheRadial() throws {
        let section = try #require(VolumeSection.pseudoRHI(site: VolumeSynthetic.site, azimuth: 140, maxRange: 250_000, startRange: 2_000))
        #expect(abs(section.length - 248_000) < 1e-6)
        for d in stride(from: 0.0, through: 248_000, by: 31_000) {
            let polar = PolarSampler.polar(of: section.point(atDistance: d), from: VolumeSynthetic.site)
            #expect(abs(polar.groundRange - (d + 2_000)) < 1e-4)
            #expect(abs(polar.azimuth - 140) < 1e-7)
        }
        // A pseudo-RHI's radar marker sits at path distance −startRange: off the visible range here, at 0 without.
        let view = SectionView(section: section, rect: CGRect(x: 0, y: 0, width: 1_000, height: 300))
        #expect(view.radarMarker(site: VolumeSynthetic.site) == nil)
        let full = try #require(VolumeSection.pseudoRHI(site: VolumeSynthetic.site, azimuth: 140, maxRange: 250_000))
        let marker = try #require(SectionView(section: full, rect: CGRect(x: 0, y: 0, width: 1_000, height: 300))
            .radarMarker(site: VolumeSynthetic.site))
        #expect(abs(marker.pixel.x) < 1e-6 && marker.opacity == 1)
        #expect(abs(marker.pixel.y - (300 - 181.0 / 12_000 * 300)) < 1e-6)
    }

    @Test func groundTraceAndSlabEdges() {
        let section = Self.path()
        let trace = section.groundTrace(spacing: 5_000)
        #expect(trace.count > Int(section.length / 5_000))
        for (a, b) in zip(trace, trace.dropFirst()) { #expect(Self.dist(a, b) <= 5_000 + 1e-6) }
        for vertex in section.path { #expect(trace.contains { Self.dist($0, vertex) < 1e-6 }) }
        let edges = section.slabEdges(halfWidth: 4_000, spacing: 5_000)
        #expect(edges.left.count == trace.count && edges.right.count == trace.count)
        #expect(Self.dist(edges.left[0], section.point(atDistance: 0, across: 4_000)) < 1e-6)
        #expect(Self.dist(edges.right[0], section.point(atDistance: 0, across: -4_000)) < 1e-6)
        // Away from the vertices the edges are 4 km either side of the path.
        for (l, r) in zip(edges.left, edges.right) {
            let d = section.locate(l).distance
            guard section.vertexDistances.allSatisfy({ abs($0 - d) > 15_000 }) else { continue }
            #expect(abs(section.locate(l).across - 4_000) < 1e-3)
            #expect(abs(section.locate(r).across + 4_000) < 1e-3)
        }
    }

    @Test func annotationsAndGrid() throws {
        let view = SectionView(section: Self.path(), rect: CGRect(x: 0, y: 0, width: 1_200, height: 400))
        let steps = view.gridSteps(uiScale: 2)
        // At least 80 / 30 points apart, and the next smaller nice step would not be.
        #expect(steps.distance / view.metresPerPixelAlong >= 160 && steps.distance == 100_000)
        #expect(steps.altitude / view.metresPerPixelVertical >= 60 && steps.altitude == 2_000)
        var options = SectionOptions()
        options.referenceLines = [SectionReferenceLine(altitude: 3_200, color: RGBA8(255, 255, 255), label: "0 °C")]
        let annotations = view.annotations(options: options, site: VolumeSynthetic.site)
        #expect(annotations.labels.contains { $0.text == "0 °C" })
        #expect(annotations.labels.contains { $0.text == "12 km" } && annotations.labels.contains { $0.text == "100 km" })
        // The first leg passes the radar within the 2 %-of-span limit (11.8 km): marker at the radar's foot.
        let located = view.section.locate(Self.site)
        #expect(abs(located.across) < 11_800)
        let marker = try #require(annotations.radarMarker)
        #expect(simd_length(marker - view.pixel(distance: located.distance, altitude: 181)) < 1e-9)
        #expect(annotations.labels.contains { $0.text == "test" })
        #expect(view.annotations(options: options, site: VolumeSynthetic.site, siteLabel: "KTLX").labels.contains { $0.text == "KTLX" })
    }

    @Test func maxBoxRoundTrips() {
        let box = MaxProjectionBox(centre: Sphere.destination(from: Self.site, bearing: 45, distance: 70_000), halfWidth: 150_000,
                                   halfHeight: 90_000, rotation: 25, altitudeRange: 0...15_000)
        for east in stride(from: -150_000.0, through: 150_000, by: 37_500) {
            for north in stride(from: -90_000.0, through: 90_000, by: 22_500) {
                let c = box.coordinates(of: box.point(east: east, north: north))
                #expect(abs(c.east - east) < 1e-4 && abs(c.north - north) < 1e-4)
            }
        }
        let rect = CGRect(x: 40, y: 700, width: 900, height: 200)
        for transposed in [false, true] {
            for axis in MaxPanelAxis.allCases {
                for p in [SIMD2(40.5, 700.5), SIMD2(500.25, 812.75), SIMD2(939.5, 899.5)] {
                    let l = box.panelLocation(axis, rect: rect, transposed: transposed, pixel: p)
                    let back = box.panelPixel(axis, rect: rect, transposed: transposed, along: l.along, altitude: l.altitude)
                    #expect(simd_length(back - p) < 1e-6)
                }
            }
        }
        // `covering`: the box's axes coincide with the plan's pixel grid (camera centre = rect centre).
        let camera = Camera(centre: box.centre, metresPerPixel: 250)
        let planRect = CGRect(x: 0, y: 0, width: 1_200, height: 720)
        let centrePixel = SIMD2(600.0, 360.0)
        let covering = MaxProjectionBox.covering(camera: camera, centrePixel: centrePixel, rect: planRect)
        #expect(abs(covering.halfWidth - 150_000) < 1e-6 && abs(covering.halfHeight - 90_000) < 1e-6)
        for p in [SIMD2(10.5, 20.5), SIMD2(1_100.5, 700.5), SIMD2(600.5, 100.5)] {
            let g = camera.geoPoint(atPixel: p, centrePixel: centrePixel)
            let c = covering.coordinates(of: g)
            #expect(abs(c.east - (p.x - 600) * 250) < 1e-3 && abs(c.north - (360 - p.y) * 250) < 1e-3)
        }
    }
}
