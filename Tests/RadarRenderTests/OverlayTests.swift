import Foundation
import RadarModel
import Testing
@testable import RadarRender

/// Place-name density by view scale, colour-bar ticks with their ends, lightning marks.
@Suite struct OverlayTests {
    typealias Policy = Renderer.PlaceLabelPolicy

    @Test func placeRanksFollowTheViewScale() {
        let view = CGSize(width: 1200, height: 900)
        // Metres per point: 500 km across 1200 pt ≈ 420; 60 km ≈ 50; a whole country ≈ 2000.
        let wide = Policy.make(metresPerPoint: 2000, viewPoints: view, density: .normal)
        let regional = Policy.make(metresPerPoint: 420, viewPoints: view, density: .normal)
        let local = Policy.make(metresPerPoint: 50, viewPoints: view, density: .normal)
        let storm = Policy.make(metresPerPoint: 25, viewPoints: view, density: .normal)
        let street = Policy.make(metresPerPoint: 10, viewPoints: view, density: .normal)
        #expect(wide.guaranteedRank < regional.guaranteedRank)
        #expect(regional.guaranteedRank < local.guaranteedRank)
        #expect(local.guaranteedRank < storm.guaranteedRank && storm.guaranteedRank < street.guaranteedRank)
        #expect(local.guaranteedRank >= 13, "zoomed in: every town that has room (GeoNames towns are 8…13)")
        #expect(street.guaranteedRank == Int.max, "closer in: every place that has room")
        for p in [wide, regional, local, storm] { #expect(p.fillRank > p.guaranteedRank, "sparse regions fill with smaller places") }
    }

    @Test func finnishMapNamesComeInByTheirMapScale() {
        // RadarData's ranks of the National Land Survey bands: 1:1M 10, 1:500k 14, 1:250k 15, 1:100k 16 (settlements).
        let view = CGSize(width: 800, height: 600)
        func shown(_ rank: Int, _ mpp: Double) -> Bool { Policy.make(metresPerPoint: mpp, viewPoints: view, density: .normal).guaranteedRank >= rank }
        #expect(shown(10, 100) && !shown(14, 100), "a 60 km view: villages of the 1:1M map (Tottijärvi), not of the 1:500k")
        #expect(shown(15, 33) && !shown(16, 33), "a 20 km view: down to the 1:250k map")
        #expect(shown(16, 12), "street scale: the 1:100k map")
    }

    @Test func denseNamesMorePlacesSooner() {
        let view = CGSize(width: 1200, height: 900)
        for mpp in [3000.0, 1000, 420, 150] {
            let normal = Policy.make(metresPerPoint: mpp, viewPoints: view, density: .normal)
            let dense = Policy.make(metresPerPoint: mpp, viewPoints: view, density: .dense)
            #expect(dense.guaranteedRank >= normal.guaranteedRank)
            #expect(dense.budget > normal.budget)
        }
    }

    @Test func budgetScalesWithTheViewArea() {
        let small = Policy.make(metresPerPoint: 420, viewPoints: CGSize(width: 400, height: 300), density: .normal)
        let large = Policy.make(metresPerPoint: 420, viewPoints: CGSize(width: 1600, height: 1200), density: .normal)
        #expect(large.budget > small.budget)
        #expect(small.budget >= 6)
    }

    @Test func ticksIncludeTheEndsOfTheRange() {
        let ticks = ColorScale.ticksWithEnds(-7.56675...7.56675)
        #expect(ticks.first == -7.56675 && ticks.last == 7.56675)
        #expect(ticks == ticks.sorted())
        // No nice tick crowds an end (within 10 % of the span).
        for t in ticks.dropFirst().dropLast() { #expect(abs(abs(t) - 7.56675) > 1.5) }
        let symmetric = ColorScales.velocity(nyquist: 16, set: .cvdSafe)
        #expect(symmetric.ticks.first == -16 && symmetric.ticks.last == 16 && symmetric.ticks.contains(0))
    }

    @Test func colourBarLabelsTheEndsReadably() {
        #expect(ColorBarLayout.format(7.56675) == "7.6")
        #expect(ColorBarLayout.format(-16) == "−16" || ColorBarLayout.format(-16) == "-16")
    }

    @Test func lightningMarksGroupByKindAndAge() {
        let marks = [
            LightningMark(latitude: 61.4, longitude: 23.5, cloudToGround: true, age: 0.1),
            LightningMark(latitude: 61.4, longitude: 23.6, cloudToGround: false, age: 0.9),
            LightningMark(latitude: 61.5, longitude: 23.5, cloudToGround: false, age: 0.1),
            LightningMark(latitude: 61.5, longitude: 23.6, cloudToGround: true, age: 1),
        ]
        let plain = LightningLayer(marks: marks, ageColours: false, legend: "")
        #expect(plain.groundCount == 2 && plain.cloudCount == 2)
        #expect(plain.groups.count == 2, "cloud, then ground")
        #expect(plain.groups.first?.cloudToGround == false)
        #expect(plain.groups.map(\.range.count).reduce(0, +) == 4)
        // Each group's marks are of its kind.
        for g in plain.groups { #expect(plain.marks[g.range].allSatisfy { $0.cloudToGround == g.cloudToGround }) }
        let aged = LightningLayer(marks: marks, ageColours: true, legend: "")
        #expect(aged.groups.count == 4, "two kinds × two age classes")
        for g in aged.groups {
            #expect(aged.marks[g.range].allSatisfy { LightningLayer.ageClass($0.age) == g.ageClass })
        }
        #expect(LightningLayer.ageClass(0) == 0)
        #expect(LightningLayer.ageClass(1) == LightningLayer.agePalette.count - 1)
    }
}
