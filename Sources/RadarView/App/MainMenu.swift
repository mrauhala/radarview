import AppKit
import RadarRender

/// The main menu bar. Plain-key equivalents (letters, arrows, Space…) are shown for discoverability but
/// never fire from the menu: the viewer's key monitor handles them whenever the viewer window is key, and
/// elsewhere (the source browser's list) the keys keep their usual meaning.
nonisolated final class MainMenuBar: NSMenu {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) else { return false }
        return super.performKeyEquivalent(with: event)
    }
}

/// The main menu, built in code. Every item bound in `KeyBindings` takes its key equivalent and title
/// from that table (the same one the key handling and Help ▸ Keyboard & Gestures use).
enum MainMenu {
    static func build() -> NSMenu {
        let main = MainMenuBar()
        main.addItem(submenu(appMenu()))
        main.addItem(submenu(fileMenu()))
        main.addItem(submenu(editMenu()))
        main.addItem(submenu(viewMenu()))
        main.addItem(submenu(dataMenu()))
        main.addItem(submenu(radarsMenu()))
        main.addItem(submenu(analysisMenu()))
        main.addItem(submenu(timeMenu()))
        let window = windowMenu()
        main.addItem(submenu(window))
        NSApp.windowsMenu = window
        let help = NSMenu(title: "Help")
        help.addItem(command(.keyboardHelp))
        main.addItem(submenu(help))
        NSApp.helpMenu = help
        return main
    }

    private static func submenu(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private static func item(_ title: String, _ action: Selector?, _ key: String = "",
                             _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        return item
    }

    /// An item for a table command, with the binding's key equivalent (its ⌘ chord if it has one).
    static func command(_ command: ViewerCommand, title: String? = nil) -> NSMenuItem {
        let binding = KeyBindings.binding(for: command)
        let item = NSMenuItem(title: title ?? binding?.title ?? "", action: #selector(ViewerWindowController.performCommand(_:)),
                              keyEquivalent: "")
        item.representedObject = command
        if let binding, binding.trigger == .press,
           let chord = binding.chords.first(where: { $0.modifiers.contains(.command) }) ?? binding.chords.first,
           let key = keyEquivalent(chord.key) {
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = chord.modifiers.flags
        }
        return item
    }

    static func keyEquivalent(_ key: KeyChord.Key) -> String? {
        func function(_ k: Int) -> String { String(Character(UnicodeScalar(UInt16(k))!)) }
        switch key {
        case .character(let c): return String(c)
        case .up: return function(NSUpArrowFunctionKey)
        case .down: return function(NSDownArrowFunctionKey)
        case .left: return function(NSLeftArrowFunctionKey)
        case .right: return function(NSRightArrowFunctionKey)
        case .space: return " "
        case .escape: return "\u{1b}"
        case .tab: return "\t"
        case .modifiersOnly: return nil
        }
    }

    private static func appMenu() -> NSMenu {
        let menu = NSMenu(title: "RadarView")
        menu.addItem(item("About RadarView", #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
        menu.addItem(.separator())
        let settings = item("Settings…", #selector(SettingsMenuTarget.showSettings(_:)), ",")
        settings.target = SettingsMenuTarget.shared
        menu.addItem(settings)
        menu.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        menu.addItem(services)
        menu.addItem(.separator())
        menu.addItem(item("Hide RadarView", #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Quit RadarView", #selector(NSApplication.terminate(_:)), "q"))
        return menu
    }

    private static func fileMenu() -> NSMenu {
        let menu = NSMenu(title: "File")
        menu.addItem(command(.open, title: "Open…"))
        let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu(title: "Open Recent")
        recentMenu.addItem(item("Clear Menu", #selector(NSDocumentController.clearRecentDocuments(_:))))
        recent.submenu = recentMenu
        menu.addItem(recent)
        menu.addItem(.separator())
        menu.addItem(command(.sourceBrowser, title: "Radar Sources…"))
        menu.addItem(command(.loadLatest, title: "Load Latest"))
        menu.addItem(command(.loadLastHour, title: "Load Last Hour"))
        menu.addItem(item("Unload All Volumes", #selector(ViewerWindowController.clearVolumes(_:))))
        // MARK: Live (M4)
        menu.addItem(command(.openEvent, title: "Open Event…"))
        menu.addItem(command(.cancelLoads, title: "Cancel Loading"))
        menu.addItem(.separator())
        menu.addItem(command(.saveEvent, title: "Save Event As…"))
        let saved = NSMenu(title: "Saved Events")
        saved.delegate = SavedEventsMenuDelegate.shared
        menu.addItem(submenu(saved))
        menu.addItem(.separator())
        menu.addItem(item("Close", #selector(NSWindow.performClose(_:)), "w"))
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: "Edit")
        menu.addItem(item("Copy", #selector(NSText.copy(_:)), "c"))
        menu.addItem(item("Select All", #selector(NSText.selectAll(_:)), "a"))
        return menu
    }

    private static func viewMenu() -> NSMenu {
        let menu = NSMenu(title: "View")
        for n in HangingProtocol.all.indices { menu.addItem(command(.layoutPreset(n + 1))) }
        let layouts = NSMenu(title: "Layout")
        for layout in ViewportLayout.allCases {
            let entry = item(layout.title, #selector(ViewerWindowController.selectLayout(_:)))
            entry.representedObject = layout.rawValue
            layouts.addItem(entry)
        }
        menu.addItem(submenu(layouts))
        let link = NSMenu(title: "Link")
        for (title, value) in [("Camera (pan and zoom)", ViewLinks.camera), ("Elevation", .elevation), ("Time", .time)] {
            let entry = item(title, #selector(ViewerWindowController.toggleLink(_:)))
            entry.tag = value.rawValue
            link.addItem(entry)
        }
        menu.addItem(submenu(link))
        menu.addItem(command(.compareSweeps, title: "Compare Sweeps"))
        menu.addItem(command(.focusNext, title: "Next Viewport"))
        menu.addItem(command(.focusPrevious, title: "Previous Viewport"))
        menu.addItem(.separator())
        // Sections, CAPPI and MAX
        let content = NSMenu(title: "Viewport Content")
        for kind in ViewportContentKind.allCases { content.addItem(command(.showContent(kind))) }
        menu.addItem(submenu(content))
        menu.addItem(command(.echoTop, title: "Echo Top"))
        menu.addItem(command(.vil, title: "VIL"))
        menu.addItem(command(.hailProduct(.poh), title: "POH Map"))
        menu.addItem(command(.hailProduct(.mesh), title: "MESH Map"))
        menu.addItem(command(.hailMap, title: "Next Hail Map (POH, MESH, Off)"))
        menu.addItem(command(.rotationTrackLayer(.low), title: "Rotation Track 0–2 km"))
        menu.addItem(command(.rotationTrackLayer(.mid), title: "Rotation Track 3–6 km"))
        menu.addItem(command(.rotationTrack, title: "Next Rotation Track (0–2 km, 3–6 km, Off)"))
        menu.addItem(command(.rotationSense, title: "Anticyclonic Rotation Track"))
        let sweeps = NSMenu(title: "Sweep Set")
        for selection in [SweepSelection.all, .coarseGates, .fineGates] {
            sweeps.addItem(command(.sweepSet(selection), title: selection == .all ? "All Sweeps"
                                   : selection == .coarseGates ? "Low-PRF (Coarse Gates)" : "Doppler (Fine Gates)"))
        }
        sweeps.addItem(.separator())
        sweeps.addItem(command(.cycleSweepSet, title: "Next Sweep Set"))
        menu.addItem(submenu(sweeps))
        menu.addItem(command(.cycleSamplingMode, title: "Next Sampling Mode (Beam, Interpolated, Nearest)"))
        let section = NSMenu(title: "Section")
        section.addItem(command(.drawSection, title: "Draw Section…"))
        section.addItem(command(.sectionsFollowCursor, title: "Sections Follow the Cursor"))
        section.addItem(.separator())
        section.addItem(command(.toggleBeamLines, title: "Beam-Centre Lines"))
        section.addItem(command(.autoHeight, title: "Auto Height"))
        section.addItem(command(.sectionTopLower, title: "Lower Height Axis"))
        section.addItem(command(.sectionTopHigher, title: "Higher Height Axis"))
        section.addItem(.separator())
        for op in VolumeOperator.allCases { section.addItem(command(.slabOperator(op), title: "Slab \(op.title)")) }
        menu.addItem(submenu(section))
        let cappi = NSMenu(title: "CAPPI")
        cappi.addItem(command(.togglePseudoFill, title: "Pseudo Fill (Hatched)"))
        menu.addItem(submenu(cappi))
        let max = NSMenu(title: "MAX")
        for n in MAXParameters.layerPresets.indices { max.addItem(command(.maxLayer(n + 1))) }
        max.addItem(.separator())
        for op in VolumeOperator.allCases { max.addItem(command(.maxOperator(op), title: "Operator \(op.title)")) }
        max.addItem(.separator())
        max.addItem(command(.toggleSidePanels, title: "Side Panels"))
        menu.addItem(submenu(max))
        let view3D = NSMenu(title: "3D")
        view3D.addItem(command(.cycle3DMode, title: "Next Mode (DVR, MIP, Isosurfaces)"))
        view3D.addItem(command(.next3DPreset, title: "Next Preset"))
        view3D.addItem(command(.previous3DPreset, title: "Previous Preset"))
        view3D.addItem(command(.cycleFusion, title: "Colour Isosurfaces By…"))
        view3D.addItem(.separator())
        view3D.addItem(command(.canonical3DView, title: "Next Canonical View"))
        view3D.addItem(command(.exaggerationUp, title: "More Vertical Exaggeration"))
        view3D.addItem(command(.exaggerationDown, title: "Less Vertical Exaggeration"))
        view3D.addItem(.separator())
        view3D.addItem(command(.toggleClipPlane, title: "Clip Plane"))
        view3D.addItem(command(.rotateClipPlane, title: "Turn Clip Plane 15°"))
        view3D.addItem(command(.sectionClipPlane, title: "Section Is the Clip Plane"))
        view3D.addItem(command(.floorCeiling, title: "Floor and Ceiling…"))
        view3D.addItem(.separator())
        view3D.addItem(command(.frameRegion, title: "Region Around the Cursor"))
        view3D.addItem(command(.resetRegion, title: "Region: Whole Coverage"))
        view3D.addItem(command(.toggle3DQuality, title: "High-Resolution Brick"))
        view3D.addItem(command(.toggle3DShadow, title: "Ground Shadow"))
        view3D.addItem(command(.toggleSweepCones, title: "Beam Cones"))
        menu.addItem(submenu(view3D))
        menu.addItem(.separator())
        let range = NSMenu(title: "Range")
        for n in RangePreset.reflectivity.indices { range.addItem(command(.rangePreset(n + 1))) }
        range.addItem(.separator())
        range.addItem(command(.resetColourRange, title: "Reset Colour Range (double-tap ⌥W)"))
        range.addItem(item("Lock Colour Ranges", #selector(ViewerWindowController.toggleColourLock(_:))))
        menu.addItem(submenu(range))
        menu.addItem(.separator())
        menu.addItem(command(.zoomIn, title: "Zoom In"))
        menu.addItem(command(.zoomOut, title: "Zoom Out"))
        menu.addItem(command(.resetView, title: "Reset View"))
        menu.addItem(.separator())
        menu.addItem(command(.toggleRings, title: "Range Rings"))
        menu.addItem(item("Azimuth Spokes", #selector(ViewerWindowController.toggleSpokes(_:))))
        menu.addItem(command(.toggleSmoothing, title: "Smoothing"))
        menu.addItem(item("Conventional Palettes", #selector(ViewerWindowController.togglePalettes(_:))))
        menu.addItem(.separator())
        // Map overlays and annotations
        menu.addItem(command(.cyclePlaceLabels, title: "Place Names"))
        menu.addItem(command(.observerAtCursor, title: "Observer at the Cursor…"))
        menu.addItem(command(.clearAnnotations, title: "Clear Map Annotations"))
        let lightning = NSMenu(title: "Lightning")
        lightning.addItem(command(.toggleLightning, title: "Show Lightning (FMI)"))
        lightning.addItem(command(.lightningWindow, title: "Time Window…"))
        lightning.addItem(command(.lightningAgeColours, title: "Colour by Age"))
        menu.addItem(submenu(lightning))
        menu.addItem(command(.toggleStations, title: "Station Observations (FMI)"))
        menu.addItem(.separator())
        menu.addItem(command(.unpinCursor, title: "Release Pinned Cursor"))
        menu.addItem(command(.debugHUD, title: "Debug HUD"))
        menu.addItem(.separator())
        menu.addItem(command(.fullScreen, title: "Enter Full Screen"))
        return menu
    }

    private static func dataMenu() -> NSMenu {
        let menu = NSMenu(title: "Data")
        menu.addItem(command(.elevationUp, title: "Higher Elevation"))
        menu.addItem(command(.elevationDown, title: "Lower Elevation"))
        let elevations = NSMenu(title: "Elevation")
        elevations.delegate = ElevationMenuDelegate.shared
        menu.addItem(submenu(elevations))
        menu.addItem(.separator())
        for entry in QuantityKeys.table { menu.addItem(command(.quantity(entry.key))) }
        return menu
    }

    /// Derived moments, storm motion, cells, the couplet caliper and the wind/QVP panels (M5).
    /// Multi-radar (M6): which radar a viewport shows, composites, dual-Doppler lobes.
    private static func radarsMenu() -> NSMenu {
        let menu = NSMenu(title: "Radars")
        menu.addItem(command(.nextRadar, title: "Next Radar in Viewport"))
        menu.addItem(command(.previousRadar, title: "Previous Radar in Viewport"))
        menu.addItem(command(.toggleComposite, title: "Composite in Viewport"))
        menu.addItem(command(.toggleRadarInComposite, title: "This Radar in Composites"))
        menu.addItem(.separator())
        let method = NSMenu(title: "Composite Method")
        method.addItem(command(.nextCompositeMethod, title: "Next Method"))
        method.addItem(.separator())
        // Sentence case: the same words as the title strip and ⇧G ("linear-Z mean across radars").
        for m in CompositeMethod.allCases {
            method.addItem(command(.compositeMethod(m), title: m.title.prefix(1).uppercased() + m.title.dropFirst()))
        }
        menu.addItem(submenu(method))
        let shows = NSMenu(title: "Composite Shows")
        shows.addItem(command(.nextCompositeDiagnostic, title: "Next"))
        shows.addItem(.separator())
        for (n, title) in CompositeSettings.diagnosticTitles.enumerated() {
            shows.addItem(command(.compositeDiagnostic(n), title: title.prefix(1).uppercased() + title.dropFirst()))
        }
        menu.addItem(submenu(shows))
        let tolerance = NSMenu(title: "Time Tolerance")
        for minutes in [3, 5, 10, 15] { tolerance.addItem(command(.compositeTolerance(minutes), title: "±\(minutes) min")) }
        menu.addItem(submenu(tolerance))
        menu.addItem(.separator())
        menu.addItem(command(.dualDopplerLobes, title: "Dual-Doppler Lobes"))
        menu.addItem(command(.radarsPanel, title: "Radars Panel"))
        menu.addItem(command(.layoutPreset(HangingProtocol.all.count), title: "Multi-radar Layout"))
        return menu
    }

    private static func analysisMenu() -> NSMenu {
        let menu = NSMenu(title: "Analysis")
        menu.addItem(command(.toggleDealiased, title: "Dealiased Velocity (VRADDH)"))
        menu.addItem(command(.toggleDealiasChain, title: "Chain Dealiasing to the Previous Volume"))
        menu.addItem(command(.dimLowConfidence, title: "Dim Low-Confidence Gates (VCONF < 50 %)"))
        menu.addItem(command(.dealiasPanel, title: "Dealiasing Details"))
        menu.addItem(command(.adaptiveVelocityRange, title: "Adaptive Velocity Colour Range"))
        menu.addItem(command(.cycleShearMask, title: "LLSD Confidence Mask"))
        menu.addItem(command(.cycleShearKernel, title: "LLSD Kernel"))
        let derived = NSMenu(title: "Derived Quantity")
        for entry in DerivedQuantityKeys.table { derived.addItem(command(.derived(entry.name))) }
        menu.addItem(submenu(derived))
        let motion = NSMenu(title: "Storm Motion")
        motion.addItem(command(.stormMotionFromVAD, title: "VAD Mean Wind (Levels to 4 km AGL)"))
        motion.addItem(command(.stormMotionFromCell, title: "Tracked Cell Under the Cursor"))
        motion.addItem(command(.stormMotionEntry, title: "Enter Storm Motion…"))
        motion.addItem(.separator())
        for (word, title) in [("bunkersRight", "Bunkers Right Mover (Model)"), ("bunkersLeft", "Bunkers Left Mover (Model)"),
                              ("meanWind06", "Model Mean Wind 0–6 km")] {
            motion.addItem(command(.stormMotionModel(word), title: title))
        }
        menu.addItem(submenu(motion))
        menu.addItem(.separator())
        menu.addItem(command(.toggleCells, title: "Cells (Outlines and Tracks)"))
        menu.addItem(command(.cycleCellThreshold, title: "Next Cell Threshold (35, 40, 45 dBZ)"))
        menu.addItem(command(.likeWithLike, title: "Like-with-Like Trends (Common Sweeps)"))
        menu.addItem(command(.followCell, title: "Follow Selected Cell"))
        menu.addItem(command(.sectionThroughCell, title: "Section Through Selected Cell"))
        menu.addItem(command(.toggleCellPanel, title: "Cell Table and Trends"))
        menu.addItem(command(.freezingLevelEntry, title: "Freezing Level for POH…"))
        menu.addItem(.separator())
        menu.addItem(command(.caliper, title: "Couplet Caliper"))
        menu.addItem(command(.clearCalipers, title: "Clear Calipers"))
        menu.addItem(.separator())
        menu.addItem(command(.vadPanel, title: "VAD Wind Profile"))
        menu.addItem(command(.qvpPanel, title: "Quasi-Vertical Profile (QVP)"))
        menu.addItem(submenu(environmentMenu()))
        return menu
    }

    /// Analysis ▸ Environment: model profiles and soundings (fetch, panel, isotherms, policy, sources, uses).
    private static func environmentMenu() -> NSMenu {
        let menu = NSMenu(title: "Environment")
        menu.addItem(command(.fetchEnvironment, title: "Fetch Environment"))
        menu.addItem(command(.environmentPanel, title: "Environment Panel"))
        menu.addItem(command(.toggleIsotherms, title: "Isotherms 0/−10/−20 °C"))
        menu.addItem(.separator())
        let policy = NSMenu(title: "Fetch Policy")
        for (word, title) in [("ask", "Ask Once per Case (Cheap and Cached at Once)"), ("always", "Always"), ("never", "Only When Asked")] {
            policy.addItem(command(.environmentPolicy(word), title: title))
        }
        menu.addItem(submenu(policy))
        let sources = NSMenu(title: "Sources")
        for (id, name) in [("fmi-meps", "FMI MEPS (Live, Nordic)"), ("era5-arco", "ERA5 (1940 to ~6 Days Ago)"),
                           ("open-meteo", "Open-Meteo (2021 on, Recent Days)"), ("fmi-sounding", "FMI Soundings"),
                           ("igra", "IGRA Soundings (Large First Download)")] {
            sources.addItem(command(.environmentSource(id), title: name))
        }
        menu.addItem(submenu(sources))
        menu.addItem(command(.environmentSoundings, title: "Nearest Soundings"))
        menu.addItem(command(.freezingLevelFromSounding, title: "Freezing Level from the Nearest Sounding"))
        menu.addItem(.separator())
        let guess = NSMenu(title: "Dealiasing First Guess (Model Wind)")
        for (word, title) in [("off", "Off"), ("fallback", "Where the VAD Has No Reference"), ("override", "Instead of the VAD References")] {
            guess.addItem(command(.dealiasFirstGuess(word), title: title))
        }
        menu.addItem(submenu(guess))
        return menu
    }

    private static func timeMenu() -> NSMenu {
        let menu = NSMenu(title: "Time")
        menu.addItem(command(.previousTime, title: "Previous Volume"))
        menu.addItem(command(.nextTime, title: "Next Volume"))
        menu.addItem(.separator())
        menu.addItem(command(.playPause, title: "Play Loop"))
        menu.addItem(command(.rockMode, title: "Rock (Back and Forth)"))
        menu.addItem(command(.loopShorter, title: "Shorter Loop"))
        menu.addItem(command(.loopLonger, title: "Longer Loop"))
        menu.addItem(command(.loopSlower, title: "Slower"))
        menu.addItem(command(.loopFaster, title: "Faster"))
        // MARK: Live (M4)
        menu.addItem(.separator())
        menu.addItem(command(.toggleLive, title: "Live Mode"))
        menu.addItem(command(.returnToLive, title: "Return to Live"))
        menu.addItem(command(.livePanel, title: "Live Panel…"))
        return menu
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: "Window")
        menu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        menu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        return menu
    }
}

/// Fills Data ▸ Elevation when it opens: the focused viewport's PPI sweeps, and the birdbath scans
/// (listed, disabled: they are not drawn as PPIs).
final class ElevationMenuDelegate: NSObject, NSMenuDelegate {
    static let shared = ElevationMenuDelegate()

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let viewer = (NSApp.mainWindow?.delegate as? ViewerWindowController)
            ?? NSApp.windows.lazy.compactMap { $0.delegate as? ViewerWindowController }.first
        guard let viewer else { return }
        let entries = viewer.model.elevationEntries()
        if entries.isEmpty {
            menu.addItem(NSMenuItem(title: "No volume", action: nil, keyEquivalent: ""))
            return
        }
        for entry in entries {
            let item = NSMenuItem(title: entry.title,
                                  action: entry.isBirdbath ? nil : #selector(ViewerWindowController.selectSweep(_:)),
                                  keyEquivalent: "")
            item.tag = entry.sweep
            item.isEnabled = !entry.isBirdbath
            item.state = entry.isCurrent ? .on : .off
            menu.addItem(item)
        }
    }
}
