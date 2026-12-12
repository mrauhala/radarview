import AppKit
import RadarCore
import RadarModel
import RadarRender

/// Pointer interaction: every position is a drawable pixel; the viewport under it is the one acted on.
extension ViewerWindowController: RadarInputHandler {
    private func viewportIndex(_ p: SIMD2<Double>) -> Int { model.viewportIndex(atPixel: p) ?? model.focused }

    func scroll(_ input: ScrollInput) {
        guard let action = GestureBindings.scrollAction(device: input.device, modifiers: input.modifiers) else { return }
        let i = viewportIndex(input.pixel)
        if input.began { scrollAccumulator = .zero }
        // 3D: the trackpad pans the camera, zoom is about the pointer's hit, the third dimension moves the clip plane.
        if action != .time, model.volume3DParameters(i) != nil {
            model.focus(i)
            switch action {
            case .pan:
                model.pan3D(viewport: i, byPixels: input.contentDelta * metalView.backingScale)
            case .zoom:
                let dy = input.contentDelta.y != 0 ? input.contentDelta.y : input.contentDelta.x
                let factor = input.device == .mouseWheel ? pow(1.12, dy) : pow(1.008, dy)
                model.zoom3D(viewport: i, by: 1 / factor, aboutPixel: input.pixel)
            case .thirdDimension:
                guard !input.isMomentum, let steps = steps(input.physical.y, device: input.device, slot: 1) else { return }
                if model.volume3DParameters(i)?.clipEnabled == true {
                    model.moveClipPlane(steps, viewport: i)
                } else {
                    model.zoom3D(viewport: i, by: pow(0.9, Double(steps)), aboutPixel: input.pixel)
                }
            case .time:
                break
            }
            return
        }
        // A section has no map to pan or zoom: scrolling slides it sideways, ⌥-scroll sets its slab half-width.
        if action != .time, model.sectionParameters(i) != nil {
            guard !input.isMomentum, let steps = steps(input.physical.y, device: input.device, slot: 1) else { return }
            model.focus(i)
            if input.modifiers.contains(.option) {
                model.stepSlab(steps, viewport: i)
            } else {
                model.slideSection(steps, viewport: i)
            }
            return
        }
        switch action {
        case .pan:
            model.pan(viewport: i, byPixels: input.contentDelta * metalView.backingScale)
        case .zoom:
            let dy = input.contentDelta.y != 0 ? input.contentDelta.y : input.contentDelta.x
            let factor = input.device == .mouseWheel ? pow(1.12, dy) : pow(1.008, dy)
            model.zoom(viewport: i, by: factor, aboutPixel: input.pixel)
        case .thirdDimension:
            // Fingers up / wheel away: higher elevation (larger CAPPI height, section slides right).
            guard !input.isMomentum, let steps = steps(input.physical.y, device: input.device, slot: 1) else { return }
            model.focus(i)
            model.stepThirdDimension(steps, viewport: i)
        case .time:
            // With ⇧ held, AppKit often reports a vertical wheel as horizontal scrolling.
            let d = abs(input.physical.y) >= abs(input.physical.x) ? input.physical.y : -input.physical.x
            guard !input.isMomentum, let steps = steps(d, device: input.device, slot: 0) else { return }
            model.stopPlaying()
            if let index = model.currentIndex {
                model.showVolume(at: max(0, min(model.timeline.count - 1, index + steps)))
            }
        }
    }

    /// Whole steps from a scroll delta: one per wheel notch, one per 24 points of trackpad travel.
    private func steps(_ delta: Double, device: PointerDevice, slot: Int) -> Int? {
        if device == .mouseWheel {
            guard delta != 0 else { return nil }
            return delta > 0 ? max(1, Int(delta.rounded())) : min(-1, Int(delta.rounded()))
        }
        scrollAccumulator[slot] += delta
        let threshold = 24.0
        guard abs(scrollAccumulator[slot]) >= threshold else { return nil }
        let n = Int(scrollAccumulator[slot] / threshold)
        scrollAccumulator[slot] -= Double(n) * threshold
        return n
    }

    func zoom(by factor: Double, aboutPixel pixel: SIMD2<Double>) {
        let i = viewportIndex(pixel)
        if model.volume3DParameters(i) != nil {
            model.zoom3D(viewport: i, by: 1 / factor, aboutPixel: pixel)
            return
        }
        model.zoom(viewport: i, by: factor, aboutPixel: pixel)
    }

    func doubleClick(atPixel pixel: SIMD2<Double>) {
        let i = viewportIndex(pixel)
        if model.volume3DParameters(i) != nil {
            model.centre3D(viewport: i, pixel: pixel)
            return
        }
        model.zoom(viewport: i, by: 2, aboutPixel: pixel)
    }

    func rotate(byDegrees degrees: Double, atPixel pixel: SIMD2<Double>) {
        let i = viewportIndex(pixel)
        guard model.volume3DParameters(i) != nil else { return }
        model.rotate3D(viewport: i, degrees: degrees)
    }

    func dragBegan(atPixel pixel: SIMD2<Double>, modifiers: KeyModifiers) {
        let i = viewportIndex(pixel)
        model.focus(i)
        drag3D = nil
        if model.volume3DParameters(i) != nil {
            drag = nil
            drag3D = (i, pixel, modifiers.contains(.shift))
            return
        }
        // A 3D region's outline on a map: move (edge) or resize (corner).
        if model.beginRegionEdit(viewport: i, pixel: pixel) {
            drag = nil
            return
        }
        // The couplet caliper (⇧R) measures between the drag's ends.
        if model.caliperApplies(i), let p = model.geoPoint(viewport: i, atPixel: pixel) {
            drag = nil
            caliperDrag = (i, p, p)
            return
        }
        // Section lines, the section tool (X), ⌥-rotate and a section's height axis take the drag; else it pans.
        if model.beginSectionEdit(viewport: i, pixel: pixel, modifiers: modifiers) {
            cancelLoupe()
            drag = nil
            return
        }
        drag = model.geoPoint(viewport: i, atPixel: pixel).map { (i, $0) }
    }

    func dragMoved(toPixel pixel: SIMD2<Double>, modifiers: KeyModifiers) {
        if var d = drag3D {
            let delta = pixel - d.last
            d.last = pixel
            drag3D = d
            if d.pan || modifiers.contains(.shift) {
                model.pan3D(viewport: d.viewport, byPixels: delta)
            } else {
                model.orbit3D(viewport: d.viewport, byPixels: delta)
            }
            return
        }
        if var c = caliperDrag {
            if let p = model.geoPoint(viewport: c.viewport, atPixel: pixel) { c.end = p }
            caliperDrag = c
            return
        }
        if model.regionEdit != nil {
            model.moveRegionEdit(to: pixel)
            return
        }
        if model.sectionEdit != nil {
            model.moveSectionEdit(to: pixel, modifiers: modifiers)
            return
        }
        guard let drag else { return }
        model.place(drag.anchor, atPixel: pixel, viewport: drag.viewport)
    }

    func dragEnded() {
        if let c = caliperDrag {
            caliperDrag = nil
            model.measureCaliper(viewport: c.viewport, from: c.start, to: c.end)
        }
        model.endSectionEdit()
        model.endRegionEdit()
        drag = nil
        drag3D = nil
    }

    func click(atPixel pixel: SIMD2<Double>) {
        drag = nil
        caliperDrag = nil
        if model.sectionEdit != nil {
            model.endSectionEdit()
            return
        }
        let i = viewportIndex(pixel)
        if model.caliperApplies(i), let p = model.geoPoint(viewport: i, atPixel: pixel) {
            model.measureCaliper(viewport: i, from: p, to: nil)
            return
        }
        model.pin(viewport: viewportIndex(pixel), pixel: pixel)
    }

    func hover(atPixel pixel: SIMD2<Double>?) {
        lastPointerPixel = pixel
        if windowLevelByKey, let pixel {
            model.moveWindowLevel(to: pixel)
            return
        }
        let i = pixel.flatMap { model.viewportIndex(atPixel: $0) }
        if let i { model.focus(i) }
        model.setHover(viewport: i, pixel: pixel)
        if loupeHeld {
            if let i, let pixel { model.showLoupe(viewport: i, pixel: pixel) } else { model.hideLoupe() }
        }
    }

    func secondaryDragBegan(atPixel pixel: SIMD2<Double>) {
        let i = viewportIndex(pixel)
        model.focus(i)
        model.hideLoupe()
        windowLevelByMouse = model.beginWindowLevel(viewport: i, pixel: pixel)
    }

    func secondaryDragMoved(toPixel pixel: SIMD2<Double>) {
        if windowLevelByMouse { model.moveWindowLevel(to: pixel) }
    }

    func secondaryDragEnded() {
        if windowLevelByMouse { model.endWindowLevel() }
        windowLevelByMouse = false
    }

    func openDropped(_ urls: [URL]) {
        open(urls)
    }
}

// MARK: Keys

/// Keys work whenever the viewer window is key (not only when the map view is first responder): a local
/// event monitor routes every key without ⌘ or ⌃ through `KeyBindings`; ⌘ chords go through the menus
/// (`MainMenuBar` ignores plain keys, which the menus only display).
extension ViewerWindowController {
    func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handleMonitored(event) ?? false }
            return consumed ? nil : event
        }
    }

    private func handleMonitored(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.isKeyWindow else { return false }
        if let text = window.firstResponder as? NSTextView, text.isEditable { return false }
        switch event.type {
        case .flagsChanged:
            flagsChanged(KeyModifiers(event.modifierFlags))
            return false
        case .keyUp:
            if windowLevelByKey, event.charactersIgnoringModifiers?.lowercased() == "w" {
                endKeyWindowLevel()
                return true
            }
            return false
        case .keyDown:
            return keyDown(event)
        default:
            return false
        }
    }

    /// Candidate chords for an event: the key as typed without modifiers, then without the ⇧ or ⌥ that may
    /// only have produced the character (`[` is ⌥8 on Nordic layouts, `=` is ⇧0).
    static func chords(for event: NSEvent) -> [KeyChord] {
        let modifiers = KeyModifiers(event.modifierFlags)
        switch event.keyCode {
        case 126: return [KeyChord(.up, modifiers)]
        case 125: return [KeyChord(.down, modifiers)]
        case 123: return [KeyChord(.left, modifiers)]
        case 124: return [KeyChord(.right, modifiers)]
        case 49: return [KeyChord(.space, modifiers)]
        case 53: return [KeyChord(.escape, modifiers)]
        case 48: return [KeyChord(.tab, modifiers)]
        default: break
        }
        var result: [KeyChord] = []
        if let c = event.charactersIgnoringModifiers?.lowercased().first {
            result.append(KeyChord(.character(c), modifiers))
            if modifiers.contains(.shift) { result.append(KeyChord(.character(c), modifiers.subtracting(.shift))) }
        }
        if let c = event.characters?.lowercased().first {
            result.append(KeyChord(.character(c), modifiers.subtracting([.shift, .option])))
        }
        return result
    }

    private func keyDown(_ event: NSEvent) -> Bool {
        let modifiers = KeyModifiers(event.modifierFlags)
        if modifiers.contains(.command) || modifiers.contains(.control) { return false }
        // Any key pressed while ⌥ is held makes it a modifier, not the loupe gesture.
        if modifiers.contains(.option) { cancelLoupe() }
        let windowLevelChord = KeyBindings.binding(for: .windowLevel)?.chords.first
        for chord in Self.chords(for: event) {
            if chord == windowLevelChord {
                windowLevelKey(event)
                return true
            }
            if let command = KeyBindings.command(for: chord) {
                perform(command)
                return true
            }
        }
        return false
    }

    /// Hold ⌥W: window/level follows the pointer; a double tap resets the range.
    private func windowLevelKey(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        let now = CACurrentMediaTime()
        if now - lastWindowLevelTap < 0.4, model.windowLevelDrag == nil || model.windowLevelDrag?.moved == false {
            endKeyWindowLevel()
            lastWindowLevelTap = 0
            model.resetColourRange()
            return
        }
        lastWindowLevelTap = now
        let pixel = lastPointerPixel ?? model.centrePixel(model.focused)
        let i = model.viewportIndex(atPixel: pixel) ?? model.focused
        windowLevelByKey = model.beginWindowLevel(viewport: i, pixel: pixel)
    }

    private func endKeyWindowLevel() {
        guard windowLevelByKey else { return }
        windowLevelByKey = false
        if model.endWindowLevel() { lastWindowLevelTap = 0 }
    }

    /// ⌥ held alone for 0.2 s shows the gate loupe until it is released.
    private func flagsChanged(_ modifiers: KeyModifiers) {
        if !modifiers.contains(.option) { endKeyWindowLevel() }
        if modifiers == .option {
            guard !loupeHeld, loupeTimer == nil, !loupeCancelled else { return }
            loupeTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.loupeTimer = nil
                    guard !self.loupeCancelled, !self.windowLevelByKey,
                          KeyModifiers(NSEvent.modifierFlags) == .option else { return }
                    self.loupeHeld = true
                    if let p = self.lastPointerPixel, let i = self.model.viewportIndex(atPixel: p) {
                        self.model.showLoupe(viewport: i, pixel: p)
                    }
                }
            }
        } else {
            if modifiers.isEmpty { loupeCancelled = false }
            loupeTimer?.invalidate()
            loupeTimer = nil
            if loupeHeld {
                loupeHeld = false
                model.hideLoupe()
            }
        }
    }

    func cancelLoupe() {
        loupeCancelled = true
        loupeTimer?.invalidate()
        loupeTimer = nil
        if loupeHeld {
            loupeHeld = false
            model.hideLoupe()
        }
    }

    /// Releases held-key gestures (window lost key status mid-gesture).
    func endHeldKeys() {
        endKeyWindowLevel()
        cancelLoupe()
        loupeCancelled = false
    }

    /// Runs a command of the binding table (keys and menus).
    func perform(_ command: ViewerCommand) {
        let f = model.focused
        switch command {
        case .quantity(let key): model.selectQuantity(key: key)
        case .elevationUp: model.stepThirdDimension(1, viewport: f)
        case .elevationDown: model.stepThirdDimension(-1, viewport: f)
        case .elevation(let n): model.jumpToElevation(n)
        case .previousTime: model.stepVolume(-1)
        case .nextTime: model.stepVolume(1)
        case .playPause: model.togglePlay()
        case .rockMode: model.toggleRock()
        case .loopShorter: model.changeLoopLength(-1)
        case .loopLonger: model.changeLoopLength(1)
        case .loopSlower: model.changeLoopSpeed(-1)
        case .loopFaster: model.changeLoopSpeed(1)
        case .layoutPreset(let n): model.applyProtocol(n)
        case .focusNext: model.cycleFocus(1)
        case .focusPrevious: model.cycleFocus(-1)
        case .resetView:
            if model.volume3DParameters(f) != nil { model.reset3DCamera(viewport: f) } else { model.resetView() }
        case .zoomIn: model.zoom(viewport: f, by: 1.5, aboutPixel: model.centrePixel(f))
        case .zoomOut: model.zoom(viewport: f, by: 1 / 1.5, aboutPixel: model.centrePixel(f))
        case .toggleRings: model.toggleRings()
        case .toggleSmoothing: model.toggleSmoothing()
        case .debugHUD: debugHUD.toggle()
        case .fullScreen: window?.toggleFullScreen(nil)
        case .rangePreset(let n): model.applyRangePreset(n)
        case .windowLevel, .gateLoupe: break   // held gestures, handled above
        case .resetColourRange: model.resetColourRange()
        case .unpinCursor:
            if model.sectionDrawArmed {
                model.sectionDrawArmed = false
                model.note("Section drawing cancelled")
            } else if model.analysis.caliperArmed {
                model.analysis.caliperArmed = false
                model.note("Couplet caliper cancelled")
            } else {
                model.unpin()
            }
        case .drawSection: model.armSectionDrawing()
        case .cycleSamplingMode: model.cycleSamplingMode()
        case .toggleBeamLines: model.toggleBeamLines()
        case .sectionTopLower: model.stepSectionTop(-1)
        case .sectionTopHigher: model.stepSectionTop(1)
        case .autoHeight: model.toggleAutoHeight()
        case .togglePseudoFill: model.togglePseudoFill()
        case .cycleSweepSet: model.cycleSweepSet()
        case .sweepSet(let selection): model.setSweepSet(selection, viewport: f)
        case .echoTop: model.toggleProduct(.echoTop)
        case .vil: model.toggleProduct(.vil)
        case .hailMap: model.cycleHailMap()
        case .hailProduct(let product): model.toggleHailMap(product)
        case .rotationTrack: model.cycleRotationTrack()
        case .rotationTrackLayer(let layer): model.toggleRotationTrack(layer)
        case .rotationSense: model.toggleRotationSense()
        case .showContent(let kind): model.showContent(kind, viewport: f)
        case .compareSweeps: model.compareSweeps()
        case .sectionsFollowCursor: model.toggleSectionsFollowCursor()
        case .toggleSidePanels: model.toggleSidePanels()
        case .maxLayer(let n): model.setMaxLayer(n)
        case .maxOperator(let op): model.setMaxOperator(op)
        case .slabOperator(let op): model.setSlabOperator(op)
        case .open: openDocument(nil)
        case .sourceBrowser: showBrowser()
        case .loadLatest: loadLatest(count: 1)
        case .loadLastHour: loadLatest(count: SourceBrowserModel.listCount)
        case .saveEvent: saveEventAs()
        case .keyboardHelp: KeyboardHelpWindow.show()
        case .cycle3DMode: model.cycle3DMode()
        case .next3DPreset: model.cycle3DPreset(1)
        case .previous3DPreset: model.cycle3DPreset(-1)
        case .canonical3DView: model.showCanonical3D()
        case .toggleClipPlane: model.toggleClipPlane()
        case .sectionClipPlane: model.toggleSectionClip()
        case .rotateClipPlane: model.rotateClipPlane(15)
        case .frameRegion: model.frameRegionAroundCursor()
        case .resetRegion: model.resetRegion()
        case .exaggerationUp: model.scaleExaggeration(1.25)
        case .exaggerationDown: model.scaleExaggeration(0.8)
        case .toggle3DQuality: model.toggle3DQuality()
        case .cycleFusion: model.cycleFusion()
        case .toggle3DShadow: model.toggle3DShadow()
        case .toggleSweepCones: model.toggleSweepCones()
        case .floorCeiling: askFloorCeiling()
        case .derived(let name): model.showDerived(name)
        case .toggleDealiased: model.toggleDealiased()
        case .toggleDealiasChain: model.toggleChain()
        case .dimLowConfidence: model.toggleDimLowConfidence()
        case .dealiasPanel: model.toggleDealiasPanel()
        case .cycleShearMask: model.cycleShearMask()
        case .cycleShearKernel: model.cycleShearKernel()
        case .adaptiveVelocityRange: model.toggleAdaptiveVelocityRange()
        case .freezingLevelEntry: askFreezingLevel()
        case .stormMotionFromCell: model.stormMotionFromCell()
        case .stormMotionFromVAD: model.stormMotionFromVAD()
        case .stormMotionEntry: askStormMotion()
        case .toggleCells: model.toggleCells()
        case .cycleCellThreshold: model.cycleCellThreshold()
        case .toggleCellPanel: model.toggleCellPanel()
        case .likeWithLike: model.toggleLikeWithLike()
        case .followCell: model.toggleFollowCell()
        case .sectionThroughCell: model.sectionThroughSelectedCell()
        case .caliper: model.armCaliper()
        case .clearCalipers: model.clearCalipers()
        case .vadPanel:
            model.analysis.settings.vadPanel.toggle()
            model.saveAnalysisSettings()
            model.notify(.info)
        case .qvpPanel:
            model.analysis.settings.qvpPanel.toggle()
            model.saveAnalysisSettings()
            model.notify(.info)
        case .fetchEnvironment, .environmentPanel, .toggleIsotherms, .environmentPolicy, .environmentSource, .environmentSoundings,
             .freezingLevelFromSounding, .dealiasFirstGuess, .stormMotionModel:
            model.performEnvironmentCommand(command)
        // Map overlays and annotations
        case .cyclePlaceLabels: model.cyclePlaceLabels()
        case .observerAtCursor: askObserver()
        case .clearAnnotations: model.clearAnnotations()
        case .toggleLightning: model.toggleLightning()
        case .lightningWindow: askLightningWindow()
        case .lightningAgeColours: model.toggleLightningAgeColours()
        case .toggleStations: model.toggleStations()
        // MARK: Live (M4)
        case .toggleLive: live.toggle()
        case .returnToLive: live.returnToLive()
        case .livePanel: live.showPanel()
        case .openEvent: showEventEntry()
        case .cancelLoads: cancelLoads()
        // Multi-radar (M6)
        case .nextRadar: model.cycleRadar(1)
        case .previousRadar: model.cycleRadar(-1)
        case .toggleComposite: model.toggleComposite()
        case .nextCompositeMethod: model.cycleCompositeMethod()
        case .compositeMethod(let m): model.setCompositeMethod(m)
        case .nextCompositeDiagnostic: model.cycleCompositeDiagnostic()
        case .compositeDiagnostic(let n): model.setCompositeDiagnostic(n)
        case .compositeTolerance(let minutes): model.setCompositeTolerance(minutes: minutes)
        case .dualDopplerLobes: model.toggleDualDoppler()
        case .radarsPanel: showRadarsPanel()
        case .toggleRadarInComposite: model.toggleRadarInComposite()
        }
    }

    /// ⌥M: a storm motion typed in (direction it comes from / speed), or "vad".
    func askStormMotion() {
        let alert = NSAlert()
        alert.messageText = "Storm motion"
        alert.informativeText = "Direction the storm moves from (degrees) and speed (m/s), e.g. \"240/12\"; \"vad\" for each volume's VAD mean wind (0–6 km AGL; only where the VAD reaches 4 km). Storm-relative velocity (S) is recomputed."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        if case .fixed(let u, let v, _) = model.analysis.settings.motion {
            let w = WindVector(u: u, v: v)
            field.stringValue = String(format: "%.0f/%.1f", w.directionFrom, w.speed)
        } else {
            field.stringValue = "vad"
        }
        alert.accessoryView = field
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        if text == "vad" {
            model.stormMotionFromVAD()
            return
        }
        let parts = text.split(whereSeparator: { $0 == "/" || $0 == " " || $0 == "," }).compactMap { Double($0) }
        guard parts.count == 2, parts[1] >= 0, parts[1] < 80 else {
            model.note("Storm motion: expected direction/speed, e.g. 240/12", isError: true)
            return
        }
        let w = WindVector(speed: parts[1], directionFrom: parts[0])
        model.setStormMotion(.fixed(u: w.u, v: w.v, label: "entered"))
    }

    /// ⌥⇧Z: the freezing level for POH, km above sea level (empty: the bright-band estimate of each volume).
    func askFreezingLevel() {
        let alert = NSAlert()
        alert.messageText = "Freezing level (0 °C) for POH"
        alert.informativeText = "Height above sea level in kilometres, e.g. from a sounding or NWP; it applies to every volume "
            + "of this session and wins over the radar's estimate. Leave empty to use the bright-band estimate of each volume "
            + "(POH stays undefined where there is none).\n\nNow: " + model.freezingLevelTitle()
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = model.userFreezingLevel.map { String(format: "%g", $0 / 1000) } ?? ""
        field.placeholderString = "e.g. 2.8 (empty: estimate)"
        alert.accessoryView = field
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if text.isEmpty {
            model.setFreezingLevel(nil)
        } else if let km = Double(text), km > -0.5, km < 8 {
            model.setFreezingLevel(km * 1000)
        } else {
            model.note("Freezing level: expected a height in km (−0.5 … 8)", isError: true)
        }
    }

    /// ⌥C: floor and ceiling heights of the 3D view (km; empty = off).
    func askFloorCeiling() {
        guard let i = model.target3D, let p = model.volume3DParameters(i) else {
            model.note("No 3D view in this layout")
            return
        }
        let alert = NSAlert()
        alert.messageText = "3D floor and ceiling"
        alert.informativeText = "Heights above sea level in kilometres; leave empty for none. Data below the floor and above the ceiling is cut away, the cut shown like a section."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        func km(_ v: Double?) -> String { v.map { String(format: "%g", $0 / 1000) } ?? "" }
        field.stringValue = "\(km(p.floor)), \(km(p.ceiling))"
        field.placeholderString = "floor, ceiling (e.g. 3, 12)"
        alert.accessoryView = field
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let parts = field.stringValue.split(separator: ",", omittingEmptySubsequences: false)
            .map { Double($0.trimmingCharacters(in: .whitespaces)).map { $0 * 1000 } }
        model.setFloorCeiling(floor: parts.first ?? nil, ceiling: parts.count > 1 ? parts[1] : nil)
    }
}

/// Menu actions (the window controller is the window's delegate, so it is in the responder chain).
extension ViewerWindowController: NSMenuItemValidation {
    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        // NEXRAD Level II files often have no extension (KTLX20130520_200356_V06): filtered by name and content.
        let filter = VolumeFileFilter()
        panel.delegate = filter
        panel.message = "Choose ODIM HDF5 polar volumes, NEXRAD Level II or IRIS RAW files"
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            withExtendedLifetime(filter) {}
            guard response == .OK else { return }
            MainActor.assumeIsolated { self?.open(panel.urls) }
        }
    }

    @objc func showSourceBrowser(_ sender: Any?) { showBrowser() }
    @objc func loadLatest(_ sender: Any?) { loadLatest(count: 1) }
    @objc func toggleSpokes(_ sender: Any?) { model.toggleSpokes() }
    @objc func togglePalettes(_ sender: Any?) { model.togglePalettes() }
    @objc func clearVolumes(_ sender: Any?) { model.removeAll() }
    @objc func toggleColourLock(_ sender: Any?) { model.toggleColourLock() }

    /// Items generated from the binding table carry their `ViewerCommand`.
    @objc func performCommand(_ sender: Any?) {
        guard let command = (sender as? NSMenuItem)?.representedObject as? ViewerCommand else { return }
        perform(command)
    }

    @objc func selectLayout(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String, let layout = ViewportLayout(rawValue: raw)
        else { return }
        model.setLayout(layout)
    }

    @objc func toggleLink(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.tag else { return }
        model.toggleLink(ViewLinks(rawValue: raw))
    }

    @objc func selectSweep(_ sender: Any?) {
        guard let sweep = (sender as? NSMenuItem)?.tag else { return }
        model.applySweep(sweep, viewport: model.focused)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let hasData = model.current != nil
        switch item.action {
        case #selector(toggleSpokes(_:)): item.state = model.showSpokes ? .on : .off
        case #selector(togglePalettes(_:)): item.state = model.palettes == .conventional ? .on : .off
        case #selector(toggleColourLock(_:)): item.state = model.coloursLocked ? .on : .off
        case #selector(clearVolumes(_:)): return !model.volumes.isEmpty
        case #selector(selectLayout(_:)):
            item.state = model.protocolNumber == nil && (item.representedObject as? String) == model.layout.rawValue ? .on : .off
        case #selector(toggleLink(_:)):
            item.state = model.links.contains(ViewLinks(rawValue: item.tag)) ? .on : .off
        case #selector(selectSweep(_:)):
            item.state = model.viewports[safe: model.focused]?.sweepIndex == item.tag ? .on : .off
            return hasData
        case #selector(performCommand(_:)):
            guard let command = item.representedObject as? ViewerCommand else { return false }
            return validate(command, item: item, hasData: hasData)
        default: break
        }
        return true
    }

    private func validate(_ command: ViewerCommand, item: NSMenuItem, hasData: Bool) -> Bool {
        switch command {
        case .quantity(let key):
            guard let volume = model.current?.volume, let (hit, _) = QuantityKeys.quantity(for: key, available: volume.quantities),
                  let quantity = hit else {
                item.state = .off
                return false
            }
            item.state = quantity == model.viewports[safe: model.focused]?.quantity ? .on : .off
        case .layoutPreset(let n): item.state = model.protocolNumber == n ? .on : .off
        case .rangePreset(let n): item.state = model.activeRangePreset == n ? .on : .off
        case .toggleRings: item.state = model.showRings ? .on : .off
        case .toggleSmoothing: item.state = model.smoothing ? .on : .off
        case .debugHUD: item.state = debugHUD.isHidden ? .off : .on
        case .rockMode: item.state = model.player.mode == .rock ? .on : .off
        case .playPause:
            item.title = model.isPlaying ? "Stop Loop" : "Play Loop"
            return model.timeline.count > 1
        case .previousTime, .nextTime, .loopShorter, .loopLonger: return model.timeline.count > 1
        case .unpinCursor: return model.pinned != nil || model.sectionDrawArmed
        case .drawSection: return hasData
        case .sweepSet(let selection):
            item.state = model.viewports[safe: model.focused]?.content.sweepSelection == selection ? .on : .off
            return model.viewports[safe: model.focused]?.content.kind.isVolumeView == true
        case .showContent(let kind):
            item.state = model.viewports[safe: model.focused]?.content.kind == kind ? .on : .off
            return hasData
        case .cycle3DMode, .next3DPreset, .previous3DPreset, .canonical3DView, .toggleClipPlane, .rotateClipPlane, .frameRegion,
             .resetRegion, .exaggerationUp, .exaggerationDown, .cycleFusion, .floorCeiling:
            return hasData && model.target3D != nil
        case .sectionClipPlane:
            item.state = model.target3D.flatMap { model.volume3DParameters($0) }?.sectionClip == true ? .on : .off
            return hasData && model.target3D != nil && !model.sectionViewports.isEmpty
        case .toggle3DQuality:
            item.state = model.target3D.flatMap { model.volume3DParameters($0) }?.quality == .high ? .on : .off
            return hasData && model.target3D != nil
        case .toggle3DShadow:
            item.state = model.target3D.flatMap { model.volume3DParameters($0) }?.showsShadow == true ? .on : .off
            return hasData && model.target3D != nil
        case .toggleSweepCones:
            item.state = model.target3D.flatMap { model.volume3DParameters($0) }?.showsSweepCones == true ? .on : .off
            return hasData && model.target3D != nil
        case .sectionsFollowCursor: item.state = model.sectionsFollowCursor ? .on : .off
        case .toggleSidePanels:
            guard case .max(let p) = model.viewports[safe: model.focused]?.content ?? .ppi else {
                item.state = .off
                return model.viewports.contains { $0.content.kind == .max }
            }
            item.state = p.sidePanels ? .on : .off
        case .maxLayer(let n):
            let layer = MAXParameters.layerPresets[safe: n - 1]
            item.state = model.viewports.contains {
                if case .max(let p) = $0.content { return p.bottom == layer?.lowerBound && p.top == layer?.upperBound }
                return false
            } ? .on : .off
            return model.viewports.contains { $0.content.kind == .max }
        case .maxOperator(let op):
            item.state = model.viewports.contains { if case .max(let p) = $0.content { return p.operator == op }; return false } ? .on : .off
            return model.viewports.contains { $0.content.kind == .max }
        case .slabOperator(let op):
            item.state = model.viewports.contains {
                if case .verticalSection(let p) = $0.content { return p.slabHalfWidth > 0 && p.slabOperator == op }
                return false
            } ? .on : .off
            return !model.sectionViewports.isEmpty
        case .toggleBeamLines:
            item.state = model.viewports.contains {
                if case .verticalSection(let p) = $0.content { return p.beamCentreLines }
                return false
            } ? .on : .off
            return !model.sectionViewports.isEmpty
        case .autoHeight:
            item.state = model.viewports.contains {
                if case .verticalSection(let p) = $0.content { return p.autoHeight }
                return false
            } ? .on : .off
            return !model.sectionViewports.isEmpty
        case .togglePseudoFill:
            item.state = model.viewports.contains { if case .cappi(let p) = $0.content { return p.pseudo }; return false } ? .on : .off
            return model.viewports.contains { $0.content.kind == .cappi }
        case .echoTop, .vil:
            item.state = model.viewports[safe: model.focused]?.content.kind == (command == .echoTop ? .echoTop : .vil) ? .on : .off
            return hasData
        case .hailMap:
            item.state = model.viewports[safe: model.focused]?.content.kind == .hail ? .on : .off
            return hasData
        case .hailProduct(let product):
            if case .hail(let p) = model.viewports[safe: model.focused]?.content, p.product == product { item.state = .on } else { item.state = .off }
            return hasData
        case .rotationTrack:
            item.state = model.viewports[safe: model.focused]?.content.kind == .rotationTrack ? .on : .off
            return hasData
        case .rotationTrackLayer(let layer):
            if case .rotationTrack(let p) = model.viewports[safe: model.focused]?.content, p.layer == layer { item.state = .on } else { item.state = .off }
            return hasData
        case .rotationSense:
            if case .rotationTrack(let p) = model.viewports[safe: model.focused]?.content {
                item.state = p.sense == .anticyclonic ? .on : .off
                return true
            }
            item.state = .off
            return false
        case .derived(let name):
            item.state = model.viewports[safe: model.focused]?.quantity?.name == name ? .on : .off
            return hasData
        case .toggleDealiased: item.state = model.analysis.settings.dealiased ? .on : .off
        case .toggleDealiasChain: item.state = model.analysis.settings.chainVolumes ? .on : .off
        case .dimLowConfidence: item.state = model.analysis.settings.dimLowConfidence ? .on : .off
        case .dealiasPanel: item.state = model.analysis.settings.dealiasPanel ? .on : .off
        case .cycleShearMask:
            item.title = "LLSD Confidence Mask: \(model.analysis.settings.shearMask.title)"
        case .cycleShearKernel:
            item.title = "LLSD Kernel: \(model.analysis.settings.shearKernel.title)"
        case .adaptiveVelocityRange: item.state = model.analysis.settings.adaptiveVelocityRange ? .on : .off
        case .freezingLevelEntry:
            item.title = "Freezing Level for POH: " + model.freezingLevelTitle() + "…"
        case .toggleCells: item.state = model.analysis.settings.cellsShown ? .on : .off
        case .toggleCellPanel: item.state = model.analysis.settings.cellPanel ? .on : .off
        case .likeWithLike: item.state = model.analysis.settings.likeWithLike ? .on : .off
        case .followCell: item.state = model.analysis.settings.followCell ? .on : .off
        case .sectionThroughCell: return hasData && model.analysis.cells != nil && model.analysis.settings.selectedTrack != nil
        case .caliper:
            item.state = model.analysis.caliperArmed ? .on : .off
            return hasData
        case .clearCalipers: return !model.analysis.calipers.isEmpty
        case .vadPanel: item.state = model.analysis.settings.vadPanel ? .on : .off
        case .qvpPanel: item.state = model.analysis.settings.qvpPanel ? .on : .off
        case .stormMotionFromVAD: item.state = model.analysis.settings.motion == .vad ? .on : .off
        case .fetchEnvironment, .environmentPanel, .toggleIsotherms, .environmentPolicy, .environmentSource, .environmentSoundings,
             .freezingLevelFromSounding, .dealiasFirstGuess, .stormMotionModel:
            return validateEnvironmentCommand(command, item: item, hasData: hasData)
        case .cycleCellThreshold:
            item.title = "Cell Threshold: \(Int(model.analysis.settings.cellThreshold)) dBZ (next: \(Int(CellAnalyzer.thresholds[((CellAnalyzer.thresholds.firstIndex(of: model.analysis.settings.cellThreshold) ?? 0) + 1) % CellAnalyzer.thresholds.count])))"
        case .cyclePlaceLabels:
            item.title = "Place Names: " + ["normal": "Normal", "dense": "Dense", "off": "Off"][model.placeLabels.rawValue, default: ""]
                + " (next: " + ["normal": "Dense", "dense": "Off", "off": "Normal"][model.placeLabels.rawValue, default: ""] + ")"
        case .observerAtCursor: return hasData
        case .clearAnnotations: return !model.userAnnotations.isEmpty
        case .toggleLightning: item.state = model.lightning.shown ? .on : .off
        case .lightningWindow:
            item.title = "Lightning Time Window: " + LightningPlanner.window(model.lightningWindowMinutes)
                + (model.lightning.windowMinutes == nil ? " (Auto)" : "") + "…"
        case .lightningAgeColours: item.state = model.lightning.ageColours ? .on : .off
        case .toggleStations: item.state = model.stations.shown ? .on : .off
        case .focusNext, .focusPrevious: return model.viewports.count > 1
        case .resetColourRange: return hasData && !model.rangeOverrides.isEmpty
        case .resetView, .zoomIn, .zoomOut, .elevationUp, .elevationDown, .elevation: return hasData
        // MARK: Live (M4)
        case .toggleLive: item.state = live.isLive ? .on : .off
        case .returnToLive:
            item.state = live.isFollowing ? .on : .off
            return live.isLive
        case .cancelLoads: return loader.isBusy
        case .saveEvent: return !model.volumes.isEmpty
        // Multi-radar (M6)
        case .nextRadar, .previousRadar: return model.isMultiRadar
        case .toggleComposite:
            item.state = model.viewports[safe: model.focused]?.composite == true ? .on : .off
            return model.isMultiRadar || model.viewports[safe: model.focused]?.composite == true
        case .compositeMethod(let m): item.state = model.compositeSettings.method == m ? .on : .off
        case .compositeDiagnostic(let n):
            item.state = model.compositeDiagnosticNumber == n ? .on : .off
            return n < 4 || model.radars.filter(\.visible).count >= 2
        case .compositeTolerance(let minutes): item.state = Int(model.compositeSettings.tolerance / 60) == minutes ? .on : .off
        case .dualDopplerLobes:
            item.state = model.compositeSettings.dualDoppler ? .on : .off
            return model.isMultiRadar
        case .toggleRadarInComposite:
            let id = model.radarID(model.focused)
            item.state = model.radars.first { $0.id == id }?.visible == false ? .off : .on
            return model.isMultiRadar
        default: break
        }
        return true
    }
}

/// The Open dialog's filter: ODIM HDF5, NEXRAD Level II and IRIS RAW files (`AppDelegate.isVolumeFile`).
final class VolumeFileFilter: NSObject, NSOpenSavePanelDelegate {
    nonisolated func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        AppDelegate.isVolumeFile(url)
    }
}
