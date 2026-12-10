import Foundation
import Metal
import RadarModel
import Testing
@testable import RadarRender

@Suite struct VolumeTableTests {
    static let volume = VolumeSynthetic.volume(field: { _ in 10 })

    @Test func entriesSortedWithDuplicateGroup() {
        let table = VolumeSweepTable(volume: Self.volume, quantity: .dbzh)
        #expect(table.entries.count == 13)
        #expect(table.groupCount == 12)
        #expect(table.entries.map(\.elevation) == [0.3, 0.7, 0.7, 1.5, 2, 3, 4, 5, 6.5, 8, 11, 16, 25])
        // The 0.7° group: Doppler (250 m, file index 6) before low-PRF (500 m, file index 1).
        #expect(table.entries[1].sweepIndex == 6 && table.entries[2].sweepIndex == 1)
        #expect(table.entries[1].group == table.entries[2].group)
        #expect(table.entries[1].groupFirst == 1 && table.entries[2].groupSize == 2)
        #expect(table.beamWidth == 1)
        #expect(table.antennaHeight == 181)
        #expect(table.excludedSweeps.isEmpty)
    }

    @Test func duplicateElevationRulePerRange() {
        let table = VolumeSweepTable(volume: Self.volume, quantity: .dbzh)
        let reference = VolumeSamplerReference(volume: Self.volume, table: table)
        // 0.7° at 100 km and 180 km: the 250 m Doppler sweep (file 6); at 200 km only the 500 m one reaches (file 1).
        for (range, expected) in [(100_000.0, 6), (186_000, 6), (187_100, 1), (200_000, 1), (249_000, 1)] {
            let band = table.bands[table.bandIndex(slantRange: range)]
            let sweeps = band.entries.map { table.entries[$0].sweepIndex }
            #expect(sweeps.contains(expected), "range \(range): \(sweeps)")
            #expect(sweeps.filter { [1, 6].contains($0) }.count == 1)
            // A point on the 0.7° beam centre at that range samples that sweep.
            let s = range * cos(0.7 * .pi / 180)
            let p = reference.point(groundDistance: BeamGeometry.standard.groundDistance(range: range, elevation: 0.7),
                                    azimuth: 45.5,
                                    heightAboveAntenna: BeamGeometry.standard.heightAboveAntenna(range: range, elevation: 0.7))
            _ = s
            #expect(abs(p.slantRange - range) < 1e-3)
            #expect(abs(p.elevation - 0.7 * .pi / 180) < 1e-9)
            #expect(reference.sample(p, mode: .beam).sweepIndex == expected)
        }
        // Beyond 250 km nothing; the far band is empty.
        #expect(table.bands.last!.entries.isEmpty)
        #expect(table.bands[table.bandIndex(slantRange: 251_000)].entries.isEmpty)
    }

    @Test func selectors() {
        let low = VolumeSweepTable(volume: Self.volume, quantity: .dbzh, selection: .coarseGates)
        #expect(low.entries.map(\.sweepIndex) == [0, 1, 2, 3, 4, 5])
        #expect(low.entries.allSatisfy { $0.rangeStep == 500 })
        #expect(low.excludedSweeps == [6, 7, 8, 9, 10, 11, 12])
        let doppler = VolumeSweepTable(volume: Self.volume, quantity: .dbzh, selection: .fineGates)
        #expect(doppler.entries.map(\.sweepIndex) == [6, 7, 8, 9, 10, 11, 12])
        let custom = VolumeSweepTable(volume: Self.volume, quantity: .dbzh, selection: .sweeps([0, 6, 12]))
        #expect(custom.entries.map(\.sweepIndex) == [0, 6, 12])
        // One gate spacing: both sets are everything.
        let uniform = VolumeSynthetic.volume([.init(elevation: 0.5, rangeStep: 500, bins: 100),
                                              .init(elevation: 1.5, rangeStep: 500, bins: 100)], field: { _ in 1 })
        #expect(VolumeSweepTable(volume: uniform, quantity: .dbzh, selection: .fineGates).entries.count == 2)
        #expect(VolumeSweepTable(volume: uniform, quantity: .dbzh, selection: .coarseGates).entries.count == 2)
    }

    @Test func birdbathExcludedAndQuantityPresence() {
        var layouts = VolumeSynthetic.fmi
        layouts.insert(.init(elevation: 90, rangeStep: 100, bins: 100), at: 0)
        var volume = VolumeSynthetic.volume(layouts, field: { _ in 10 })
        // ZDR only in some sweeps.
        let zdr = Synthetic.moment(.zdr, plane: Synthetic.plane(rays: 360, bins: 500) { _, _ in 100 })
        volume.sweeps[1].moments[.zdr] = zdr
        let table = VolumeSweepTable(volume: volume, quantity: .dbzh)
        #expect(table.entries.count == 13)
        #expect(table.excludedSweeps == [0])
        let zdrTable = VolumeSweepTable(volume: volume, quantity: .zdr)
        #expect(zdrTable.entries.map(\.sweepIndex) == [1])
        #expect(zdrTable.rules.interpolable && zdrTable.rules.undetectFloor == nil)
        #expect(!VolumeSweepTable(volume: volume, quantity: .vradh).rules.interpolable)
        #expect(!VolumeSweepTable(volume: volume, quantity: .hclass).rules.interpolable)
        #expect(!VolumeSweepTable(volume: volume, quantity: .phidp).rules.interpolable)
        #expect(table.rules.undetectFloor == -32)
    }

    @Test func bandsAreContiguousAndSorted() {
        let table = VolumeSweepTable(volume: Self.volume, quantity: .dbzh)
        #expect(table.bands.first?.from == 0)
        for (a, b) in zip(table.bands, table.bands.dropFirst()) { #expect(a.to == b.from) }
        for band in table.bands {
            let elevations = band.entries.map { table.entries[$0].elevation }
            #expect(elevations == elevations.sorted())
            #expect(Set(band.entries.map { table.entries[$0].group }).count == band.entries.count)
            for k in band.entries {
                #expect(table.entries[k].rangeStart <= band.from && table.entries[k].maxRange >= band.to)
            }
        }
        #expect(table.bands.count <= VolumeTableLayout.maxBands)
    }
}

@Suite struct VolumeLayoutTests {
    @Test func structSizesMatchMetal() {
        for entry in VolumeShaderLayout.expectedSizes {
            #expect(entry.swift == entry.metal, "\(entry.name): Swift \(entry.swift) bytes, Metal \(entry.metal)")
        }
        #expect(MemoryLayout<MTLResourceID>.stride == 8)
    }

    /// The compiled shaders' reflection agrees with the Swift mirrors (sizes and member offsets).
    @Test func reflectionMatchesSwift() throws {
        let context = try #require(VolumeSynthetic.context)
        func fragmentBindings(vertex: String, fragment: String) throws -> [any MTLBinding] {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = context.library.makeFunction(name: vertex)
            d.fragmentFunction = context.library.makeFunction(name: fragment)
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            let (_, reflection) = try context.device.makeRenderPipelineState(descriptor: d, options: [.bindingInfo, .bufferTypeInfo])
            return try #require(reflection).fragmentBindings
        }
        func structOf(_ bindings: [any MTLBinding], index: Int) throws -> MTLStructType {
            let binding = try #require(bindings.first { $0.type == .buffer && $0.index == index } as? MTLBufferBinding)
            return try #require(binding.bufferStructType)
        }
        func offsets(_ s: MTLStructType) -> [String: Int] {
            Dictionary(uniqueKeysWithValues: s.members.map { ($0.name, $0.offset) })
        }

        let section = try fragmentBindings(vertex: "sectionVertex", fragment: "sectionFragment")
        let sectionUniforms = try structOf(section, index: 0)
        let su = offsets(sectionUniforms)
        #expect(su["axes"] == MemoryLayout<SectionUniforms>.offset(of: \.axes))
        #expect(su["referenceColors"] == MemoryLayout<SectionUniforms>.offset(of: \.referenceColor0))
        #expect(su["radarMarker"] == MemoryLayout<SectionUniforms>.offset(of: \.radarMarker))
        #expect(su["style"] == MemoryLayout<SectionUniforms>.offset(of: \.style))
        let sectionBinding = try #require(section.first { $0.index == 0 && $0.type == .buffer } as? MTLBufferBinding)
        #expect(sectionBinding.bufferDataSize == MemoryLayout<SectionUniforms>.stride)

        let table = try structOf(section, index: 1)
        let t = offsets(table)
        #expect(t["entries"] == VolumeTableLayout.entriesOffset)
        #expect(t["bands"] == VolumeTableLayout.bandsOffset)
        let tableBinding = try #require(section.first { $0.index == 1 && $0.type == .buffer } as? MTLBufferBinding)
        #expect(tableBinding.bufferDataSize == VolumeTableLayout.byteCount)
        let entryType = try #require(table.members.first { $0.name == "entries" }?.arrayType()?.elementStructType())
        let e = offsets(entryType)
        #expect(e["index"] == MemoryLayout<VolumeSweepEntryGPU>.offset(of: \.index))
        #expect(e["grid"] == MemoryLayout<VolumeSweepEntryGPU>.offset(of: \.grid))
        let textures = try #require(section.first { $0.index == 2 && $0.type == .buffer } as? MTLBufferBinding)
        #expect(textures.bufferDataSize == VolumeTableLayout.argumentByteCount)
        let argument = try #require(textures.bufferStructType)
        let a = offsets(argument)
        #expect(a["luts"] == VolumeTableLayout.lutsOffset)
        #expect(a["dimPlanes"] == VolumeTableLayout.dimPlanesOffset)
        #expect(a["dimBelow"] == VolumeTableLayout.dimBelowOffset)
        #expect(t["rangeCells"] == VolumeTableLayout.rangeCellsOffset)
        let band = try #require(table.members.first { $0.name == "bands" }?.arrayType()?.elementStructType())
        #expect(offsets(band)["elevations"] == MemoryLayout<VolumeBandGPU>.offset(of: \.elevations))
        let segment = try #require(section.first { $0.index == 3 && $0.type == .buffer } as? MTLBufferBinding)
        #expect(segment.bufferDataSize == MemoryLayout<SectionSegmentGPU>.stride)

        let plan = try fragmentBindings(vertex: "planVertex", fragment: "cappiFragment")
        let pu = offsets(try structOf(plan, index: 0))
        #expect(pu["layer"] == MemoryLayout<PlanUniforms>.offset(of: \.layer))
        #expect(pu["options"] == MemoryLayout<PlanUniforms>.offset(of: \.options))
        #expect(pu["style"] == MemoryLayout<PlanUniforms>.offset(of: \.style))
        let planBinding = try #require(plan.first { $0.index == 0 && $0.type == .buffer } as? MTLBufferBinding)
        #expect(planBinding.bufferDataSize == MemoryLayout<PlanUniforms>.stride)

        let panel = try fragmentBindings(vertex: "panelVertex", fragment: "panelFragment")
        let panelBinding = try #require(panel.first { $0.index == 0 && $0.type == .buffer } as? MTLBufferBinding)
        #expect(panelBinding.bufferDataSize == MemoryLayout<PanelUniforms>.stride)
        #expect(offsets(try structOf(panel, index: 0))["style"] == MemoryLayout<PanelUniforms>.offset(of: \.style))
    }
}
