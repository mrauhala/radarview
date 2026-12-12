import Foundation
import Metal
import RadarModel
import Testing
@testable import RadarRender

@Suite struct WindowLevelTests {
    static let z = ColorScales.reflectivity

    @Test func noMovementKeepsTheRange() {
        let r = WindowLevel.range(from: -15...75, delta: .zero, transform: .linear, defaultRange: -15...75)
        #expect(r == -15...75)
    }

    @Test func horizontalChangesTheSpanAboutTheCentre() {
        let wider = WindowLevel.range(from: -15...75, delta: SIMD2(WindowLevel.pixelsPerDoubling, 0), transform: .linear,
                                      defaultRange: -15...75)
        #expect(abs((wider.upperBound - wider.lowerBound) - 180) < 0.5)
        #expect(abs((wider.upperBound + wider.lowerBound) / 2 - 30) < 0.5)
        let narrower = WindowLevel.range(from: -15...75, delta: SIMD2(-WindowLevel.pixelsPerDoubling, 0), transform: .linear,
                                         defaultRange: -15...75)
        #expect(abs((narrower.upperBound - narrower.lowerBound) - 45) < 0.5)
    }

    @Test func upwardRaisesTheCentre() {
        // y grows downwards: −100 px is 100 px up.
        let r = WindowLevel.range(from: -15...75, delta: SIMD2(0, -100), transform: .linear, defaultRange: -15...75)
        #expect(abs((r.upperBound + r.lowerBound) / 2 - (30 + 100 * WindowLevel.centrePerPixel * 90)) < 0.5)
        #expect(abs((r.upperBound - r.lowerBound) - 90) < 0.5)
    }

    @Test func spanIsClamped() {
        let r = WindowLevel.range(from: -15...75, delta: SIMD2(-5000, 0), transform: .linear, defaultRange: -15...75)
        #expect((r.upperBound - r.lowerBound) >= 90 * WindowLevel.minimumSpanFraction - 0.01)
    }

    @Test func correlationStaysBelowOne() {
        let rho = ColorScales.correlation
        let r = WindowLevel.range(from: rho.range, delta: SIMD2(300, -400), transform: rho.transform, defaultRange: rho.range)
        #expect(r.upperBound <= 1 && r.lowerBound < r.upperBound)
    }

    @Test func applyingKeepsTheLUTAndRetick() {
        let r = WindowLevel.range(from: -15...75, delta: SIMD2(-150, 40), transform: .linear, defaultRange: -15...75)
        let adjusted = Self.z.withRange(r)
        #expect(adjusted.lutKey == Self.z.lutKey)
        #expect(adjusted.ticks.allSatisfy { r.contains($0) } && adjusted.ticks.count >= 3)
        #expect(!WindowLevel.isAdjustable(ColorScales.hydroClass))
        #expect(WindowLevel.isAdjustable(Self.z))
    }

    @Test func scaleGroupsAndPresets() {
        #expect(ScaleGroup(.dbzh) == ScaleGroup(.th))
        #expect(ScaleGroup(.dbzh) == .reflectivity)
        #expect(ScaleGroup(.dbzh) != ScaleGroup(.vradh))
        #expect(ScaleGroup(Quantity("XYZ")) != ScaleGroup(Quantity("ABC")))
        #expect(RangePreset.reflectivity.map(\.range) == [-15...75, -10...40, -25...20])
        #expect(RangePreset.standard.range == ColorScales.reflectivity.range)
    }
}

@Suite struct KeyBindingTests {
    @Test func noChordIsBoundTwice() {
        var seen: [String: String] = [:]
        for binding in KeyBindings.all {
            for chord in binding.chords {
                let key = "\(chord) \(binding.trigger)"
                #expect(seen[key] == nil, "\(chord) (\(binding.trigger)) bound to both \(seen[key] ?? "") and \(binding.title)")
                seen[key] = binding.title
            }
        }
        // Hold and double-tap on the same chord are one gesture (⌥W); nothing else may share a chord across triggers.
        let pressChords = Set(KeyBindings.all.filter { $0.trigger == .press }.flatMap(\.chords))
        let heldChords = KeyBindings.all.filter { $0.trigger != .press }.flatMap(\.chords)
        #expect(heldChords.allSatisfy { !pressChords.contains($0) })
    }

    @Test func noSystemChordIsTaken() {
        let used = Set(KeyBindings.all.flatMap(\.chords))
        for chord in KeyBindings.reservedSystemChords { #expect(!used.contains(chord), "\(chord) is reserved") }
    }

    @Test func everyCommandIsBound() {
        var commands: [ViewerCommand] = [
            .elevationUp, .elevationDown, .previousTime, .nextTime, .playPause, .rockMode, .loopShorter, .loopLonger,
            .loopSlower, .loopFaster, .focusNext, .focusPrevious, .resetView, .zoomIn, .zoomOut, .toggleRings,
            .toggleSmoothing, .debugHUD, .fullScreen, .windowLevel, .resetColourRange, .gateLoupe, .unpinCursor, .open,
            .sourceBrowser, .loadLatest, .loadLastHour, .keyboardHelp,
        ]
        commands += (1...9).map { .elevation($0) } + (1...5).map { .layoutPreset($0) } + (1...3).map { .rangePreset($0) }
        commands += QuantityKeys.table.map { .quantity($0.key) }
        commands += [.nextRadar, .previousRadar, .toggleComposite, .nextCompositeMethod, .nextCompositeDiagnostic, .dualDopplerLobes,
                     .radarsPanel, .toggleRadarInComposite, .layoutPreset(9)]
        commands += CompositeMethod.allCases.map { .compositeMethod($0) } + (0...4).map { .compositeDiagnostic($0) }
        commands += [.cyclePlaceLabels, .observerAtCursor, .clearAnnotations, .toggleLightning, .lightningWindow, .lightningAgeColours,
                     .toggleStations]
        commands += [.hailMap] + HailProduct.allCases.map { .hailProduct($0) }
        commands += [.rotationTrack, .rotationSense] + RotationTrackLayer.allCases.map { .rotationTrackLayer($0) }
        for command in commands { #expect(KeyBindings.binding(for: command) != nil, "\(command) has no binding") }
    }

    @Test func lookups() {
        #expect(KeyBindings.command(for: .char("z")) == .quantity("z"))
        #expect(KeyBindings.command(for: .char("Z")) == .quantity("z"), "letters are stored lowercase")
        #expect(KeyBindings.command(for: KeyChord(.up)) == .elevationUp)
        #expect(KeyBindings.command(for: KeyChord(.space)) == .playPause)
        #expect(KeyBindings.command(for: KeyChord(.space, .shift)) == .rockMode)
        #expect(KeyBindings.command(for: .char("[")) == .loopShorter)
        #expect(KeyBindings.command(for: .char("2", .command)) == .layoutPreset(2))
        #expect(KeyBindings.command(for: .char("2", .option)) == .rangePreset(2))
        #expect(KeyBindings.command(for: KeyChord(.escape)) == .unpinCursor)
        #expect(KeyBindings.command(for: .char("w", .option)) == nil, "⌥W is a held gesture, not a press")
        #expect(KeyBindings.command(for: .char("x")) == .drawSection)
        #expect(KeyBindings.command(for: .char("i")) == .cycleSamplingMode)
        #expect(KeyBindings.command(for: .char("e")) == .echoTop)
        #expect(KeyBindings.command(for: .char("l")) == .vil)
        #expect(KeyBindings.command(for: .char("h", [.option, .shift])) == .hailMap)
        #expect(KeyBindings.command(for: .char("h")) != .hailMap)
        #expect(KeyBindings.command(for: .char("r", [.option, .shift])) == .rotationTrack)
        #expect(KeyBindings.command(for: .char("r")) == .toggleRings && KeyBindings.command(for: .char("r", .option)) == .clearCalipers)
        #expect(KeyBindings.command(for: .char("s", [.option, .shift])) == .toggleStations)
        #expect(KeyBindings.command(for: .char("s", .option)) == .toggleSmoothing)
        #expect(KeyBindings.command(for: .char("l", .command)) == .loadLatest)
        #expect(KeyBindings.command(for: .char("y")) == .cycle3DMode)
        #expect(KeyBindings.command(for: .char("j")) == .toggleClipPlane)
        #expect(KeyBindings.command(for: .char("f", .option)) == .frameRegion)
        #expect(KeyBindings.command(for: .char("f", [.option, .shift])) == .resetRegion)
        #expect(KeyBindings.command(for: .char("u", .shift)) == .previous3DPreset)
        #expect(KeyBindings.command(for: .char("p")) != .cycle3DMode)
        #expect(KeyChord(.space, .shift).description == "⇧Space")
        #expect(KeyChord.char("1", [.command, .option]).description == "⌥⌘1")
    }

    @Test func scrollMapping() {
        #expect(GestureBindings.scrollAction(device: .mouseWheel, modifiers: []) == .thirdDimension)
        #expect(GestureBindings.scrollAction(device: .trackpad, modifiers: []) == .pan)
        #expect(GestureBindings.scrollAction(device: .trackpad, modifiers: .option) == .thirdDimension)
        #expect(GestureBindings.scrollAction(device: .mouseWheel, modifiers: .option) == .zoom)
        for device in [PointerDevice.mouseWheel, .trackpad] {
            #expect(GestureBindings.scrollAction(device: device, modifiers: .command) == .zoom)
            #expect(GestureBindings.scrollAction(device: device, modifiers: .control) == .zoom)
            #expect(GestureBindings.scrollAction(device: device, modifiers: .shift) == .time)
            #expect(GestureBindings.scrollAction(device: device, modifiers: [.shift, .command]) == nil)
        }
        // One action per device and modifier set.
        var seen = Set<String>()
        for g in GestureBindings.all where g.scroll != nil {
            #expect(seen.insert("\(g.device) \(g.modifiers.rawValue)").inserted, "\(g.device) \(g.modifiers) twice")
        }
    }
}

@Suite struct LoopPlayerTests {
    /// Five-minute scans.
    static let times = (0..<4).map { Date(timeIntervalSince1970: 1_800_000_000 + Double($0) * 300) }

    @Test func holdsFollowRealTimeAndDwellOnTheNewest() {
        let player = LoopPlayer(speed: 1200, dwell: 1)
        #expect(abs(player.hold(of: 0, direction: 1, times: Self.times) - 0.25) < 1e-9)
        #expect(player.hold(of: 3, direction: 1, times: Self.times) == 1)
        #expect(abs(player.cycleDuration(times: Self.times) - (3 * 0.25 + 1)) < 1e-9)
    }

    @Test func loopStepsAndWraps() {
        var player = LoopPlayer(speed: 1200, dwell: 1)
        player.start(at: 0)
        #expect(player.advance(by: 0.24, times: Self.times) == 0)
        #expect(player.advance(by: 0.02, times: Self.times) == 1)
        #expect(player.advance(by: 0.5, times: Self.times) == 3)
        #expect(player.advance(by: 0.9, times: Self.times) == 3, "dwell on the newest")
        #expect(player.advance(by: 0.2, times: Self.times) == 0, "then back to the oldest")
    }

    @Test func rockGoesBackAndForth() {
        var player = LoopPlayer(mode: .rock, speed: 1200, dwell: 1)
        player.start(at: 0)
        var visited: [Int] = []
        for _ in 0..<80 {
            let p = player.advance(by: 0.05, times: Self.times)
            if visited.last != p { visited.append(p) }
        }
        #expect(Array(visited.prefix(8)) == [0, 1, 2, 3, 2, 1, 0, 1])
    }

    @Test func gapsAreClamped() {
        var times = Self.times
        times.append(times.last!.addingTimeInterval(7200))   // a two-hour gap
        let player = LoopPlayer(speed: 1200, dwell: 1, maximumHold: 1.5)
        #expect(player.hold(of: 3, direction: 1, times: times) == 1.5)
        let fast = LoopPlayer(speed: 9600, minimumHold: 0.06)
        #expect(fast.hold(of: 0, direction: 1, times: Self.times) == 0.06)
    }

    @Test func loopRange() {
        #expect(LoopRange().indices(count: 10) == 0..<10)
        #expect(LoopRange(length: 4).indices(count: 10) == 6..<10)
        #expect(LoopRange(length: 1).indices(count: 10) == 8..<10, "at least two frames")
        #expect(LoopRange().adjusted(by: -1, count: 10) == LoopRange(length: 9))
        #expect(LoopRange(length: 2).adjusted(by: -1, count: 10) == LoopRange(length: 2))
        #expect(LoopRange(length: 9).adjusted(by: 1, count: 10) == LoopRange(length: nil))
        #expect(LoopRange(length: 30).indices(count: 5) == 0..<5)
    }
}

@Suite struct GPUPlaneTests {
    @Test func planesAreSharedNotCopied() throws {
        let context = try #require(PPIRenderTests.context)
        let volume = Synthetic.volume([Synthetic.sweep(rays: 360, bins: 333)])
        let gpu = try GPUVolume.upload(volume, context: context)
        let plane = try #require(gpu.sweeps[0].planes[.dbzh])
        let cpu = try #require(volume.sweeps[0].moments[.dbzh]).plane
        #expect(plane.buffer.contents() == cpu.baseAddress, "the GPU reads the CPU plane in place")
        #expect(plane.buffer.storageMode == .shared)
        #expect(gpu.byteCount == 360 * 333 * 2)
        // The volume sampler points the GPU at the same buffers: no texture copies.
        let sampler = try #require(VolumeSampler(volume: gpu, quantity: .dbzh, device: context.device))
        #expect(sampler.resources.contains { ($0 as? MTLBuffer) === plane.buffer })
        #expect(!sampler.resources.contains { $0 is MTLTexture && ($0 as! MTLTexture).pixelFormat == .r16Uint })
    }
}
