import Foundation
import RadarModel

/// Everything the viewer can be asked to do from the keyboard or a menu.
public enum ViewerCommand: Hashable, Sendable {
    // Data
    case quantity(Character)
    case elevationUp, elevationDown
    case elevation(Int)
    // Time
    case previousTime, nextTime
    case playPause, rockMode
    case loopShorter, loopLonger, loopSlower, loopFaster
    // View
    case layoutPreset(Int)
    case focusNext, focusPrevious
    case resetView, zoomIn, zoomOut
    case toggleRings, toggleSmoothing
    case debugHUD, fullScreen
    // Colour
    case rangePreset(Int)
    case windowLevel
    case resetColourRange
    // Volume views
    case drawSection
    case cycleSamplingMode
    case toggleBeamLines
    case sectionTopLower, sectionTopHigher
    case autoHeight
    case togglePseudoFill
    case cycleSweepSet
    case sweepSet(SweepSelection)
    case echoTop, vil
    /// A hail map in the focused plan view: POH → MESH → back (`hailMap`), or one product (again: back).
    case hailMap
    case hailProduct(HailProduct)
    /// A rotation track in the focused plan view: 0–2 km → 3–6 km → back (`rotationTrack`), or one layer (again: back);
    /// cyclonic ↔ anticyclonic.
    case rotationTrack
    case rotationTrackLayer(RotationTrackLayer)
    case rotationSense
    case showContent(ViewportContentKind)
    case compareSweeps
    case sectionsFollowCursor
    case toggleSidePanels
    case maxLayer(Int)
    case maxOperator(VolumeOperator)
    case slabOperator(VolumeOperator)
    // 3D view
    case cycle3DMode
    case next3DPreset, previous3DPreset
    case canonical3DView
    case toggleClipPlane, sectionClipPlane, rotateClipPlane
    case frameRegion, resetRegion
    case exaggerationUp, exaggerationDown
    case toggle3DQuality
    case cycleFusion
    case toggle3DShadow
    case toggleSweepCones
    case floorCeiling
    // Cursor and tools
    case gateLoupe
    case unpinCursor
    // Map overlays
    /// Place names: normal → dense → off.
    case cyclePlaceLabels
    /// An observer point at the cursor, with bearing rays and range rings entered in a small form.
    case observerAtCursor
    /// Removes every map annotation (observer, points, rays, rings, texts).
    case clearAnnotations
    /// Lightning strokes around the volume time on / off; the time window; colours by age.
    case toggleLightning, lightningWindow, lightningAgeColours
    /// Surface station plots (wind barb, gust, temperature, dew point) at the volume time on / off.
    case toggleStations
    // Analysis
    /// Show a derived quantity (SRV, VFOLD, ASHR, RSHR, THMDBZH) in the focused viewport.
    case derived(String)
    /// Velocity shown dealiased (VRADDH, the default) or raw (VRADH).
    case toggleDealiased
    /// Dealiasing chained to the previous volume on / off; low-confidence gates dimmed; the details panel.
    case toggleDealiasChain, dimLowConfidence, dealiasPanel
    /// LLSD confidence mask: auto → on → off.
    case cycleShearMask
    /// LLSD kernel: standard (2.5 × 0.75 km, 3×3 median) ↔ fine (1.0 × 0.5 km, no median).
    case cycleShearKernel
    /// Velocity colour range adaptive to the dealiased field (99th percentile of |V| over echo, ±8…±100 m/s) on / off.
    case adaptiveVelocityRange
    /// Freezing level for POH: the user's value (entry) or the bright-band estimate.
    case freezingLevelEntry
    case stormMotionFromCell, stormMotionFromVAD, stormMotionEntry
    case toggleCells, cycleCellThreshold, toggleCellPanel, likeWithLike, followCell
    /// The section through the selected cell's core (menu only).
    case sectionThroughCell
    case caliper, clearCalipers
    case vadPanel, qvpPanel
    /// Environment (model profiles, soundings): fetch for the shown radar; the panel; isotherms 0/−10/−20 °C in
    /// sections, 3D and time–height images; the fetch policy ("ask", "always", "never"); a provider on / off
    /// ("era5-arco", "open-meteo", "fmi-meps", "fmi-sounding", "igra"); soundings on / off; the freezing level from
    /// the nearest sounding instead of the model; the dealiasing first guess ("off", "fallback", "override"); a model
    /// storm motion ("bunkersRight", "bunkersLeft", "meanWind06").
    case fetchEnvironment, environmentPanel, toggleIsotherms
    case environmentPolicy(String), environmentSource(String), environmentSoundings, freezingLevelFromSounding
    case dealiasFirstGuess(String), stormMotionModel(String)
    // File and help
    case open, sourceBrowser, loadLatest, loadLastHour
    /// Saves what is loaded and the view as a named event (File ▸ Save Event As…).
    case saveEvent
    case keyboardHelp
    // MARK: Live (M4)
    case toggleLive, returnToLive, livePanel, openEvent, cancelLoads
    // Multi-radar (M6)
    case nextRadar, previousRadar
    case toggleComposite
    case nextCompositeMethod
    case compositeMethod(CompositeMethod)
    case nextCompositeDiagnostic
    /// 0 value, 1 source radar, 2 lowest beam height, 3 radars measuring, 4 A − B.
    case compositeDiagnostic(Int)
    /// Time tolerance of composites (minutes).
    case compositeTolerance(Int)
    case dualDopplerLobes
    case radarsPanel
    /// Shows or hides the focused viewport's radar in composites.
    case toggleRadarInComposite
}

/// Modifier keys, independent of AppKit.
public struct KeyModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let control = KeyModifiers(rawValue: 1)
    public static let option = KeyModifiers(rawValue: 2)
    public static let shift = KeyModifiers(rawValue: 4)
    public static let command = KeyModifiers(rawValue: 8)

    /// Mac order: ⌃⌥⇧⌘.
    public var symbols: String {
        (contains(.control) ? "⌃" : "") + (contains(.option) ? "⌥" : "") + (contains(.shift) ? "⇧" : "")
            + (contains(.command) ? "⌘" : "")
    }
}

/// A key with modifiers. Letters are stored lowercase; ⇧ is a modifier.
public struct KeyChord: Hashable, Sendable, CustomStringConvertible {
    public enum Key: Hashable, Sendable {
        case character(Character)
        case up, down, left, right
        case space, escape, tab
        /// Only the modifiers (held on their own).
        case modifiersOnly
    }

    public var key: Key
    public var modifiers: KeyModifiers

    public init(_ key: Key, _ modifiers: KeyModifiers = []) {
        self.key = key
        self.modifiers = modifiers
    }

    public static func char(_ c: Character, _ modifiers: KeyModifiers = []) -> KeyChord {
        KeyChord(.character(Character(c.lowercased())), modifiers)
    }

    public var description: String {
        let name: String
        switch key {
        case .character(let c): name = c == "=" ? "=" : c.uppercased()
        case .up: name = "↑"
        case .down: name = "↓"
        case .left: name = "←"
        case .right: name = "→"
        case .space: name = "Space"
        case .escape: name = "Esc"
        case .tab: name = "Tab"
        case .modifiersOnly: name = ""
        }
        return modifiers.symbols + name
    }
}

/// How a binding is triggered.
public enum BindingTrigger: String, Hashable, Sendable {
    case press
    /// Active while held (gate loupe, window/level).
    case hold
    /// Two presses in quick succession.
    case doubleTap
}

public enum BindingSection: String, Hashable, Sendable, CaseIterable {
    case data = "Data"
    case time = "Time"
    case view = "View and layout"
    case colour = "Colour"
    case volume = "Sections, CAPPI and MAX"
    case view3D = "3D view"
    case cursor = "Cursor and tools"
    case overlays = "Map overlays and annotations"
    case analysis = "Analysis"
    case file = "File and help"
    // MARK: Live (M4)
    case live = "Live mode and events"
    case radars = "Multi-radar and composites"
}

public struct KeyBinding: Sendable {
    public var command: ViewerCommand
    public var chords: [KeyChord]
    public var trigger: BindingTrigger
    public var title: String
    public var section: BindingSection

    public init(_ command: ViewerCommand, _ chords: [KeyChord], _ title: String, _ section: BindingSection,
                trigger: BindingTrigger = .press) {
        self.command = command
        self.chords = chords
        self.trigger = trigger
        self.title = title
        self.section = section
    }
}

/// Letter keys → quantities (features.md E4). Each key lists candidates in order of preference.
public enum QuantityKeys {
    public static let table: [(key: Character, names: [String], title: String)] = [
        ("z", ["DBZH", "DBZHC", "DBZ"], "Reflectivity DBZH"),
        ("t", ["TH"], "Total reflectivity TH"),
        ("v", ["VRADH", "VRADDH", "VRAD", "VRADV"], "Radial velocity (dealiased VRADDH by default; ⇧V: raw)"),
        ("w", ["WRADH", "WRAD", "WRADV"], "Spectrum width WRADH"),
        ("d", ["ZDR", "ZDRC"], "Differential reflectivity ZDR"),
        ("c", ["RHOHV", "RHOHVC"], "Correlation RHOHV"),
        ("k", ["KDP"], "Specific differential phase KDP"),
        ("p", ["PHIDP", "UPHIDP"], "Differential phase PHIDP"),
        ("h", ["HCLASS", "CLASS"], "Hydrometeor class HCLASS"),
        ("n", ["SNR", "SNRH", "SNRV"], "Signal-to-noise SNR"),
        ("q", ["SQIH", "SQI", "SQIV"], "Signal quality SQIH"),
    ]

    public static func names(for key: Character) -> [String]? {
        table.first { $0.key == key }?.names
    }

    /// The quantity for `key` present in `available`, or nil (with the name to report).
    public static func quantity(for key: Character, available: Set<Quantity>) -> (Quantity?, String)? {
        guard let names = names(for: key) else { return nil }
        let hit = names.lazy.map { Quantity($0) }.first { available.contains($0) }
        return (hit, names[0])
    }
}

/// Derived quantities (computed in the background from the loaded volumes; "derived" in the title strip).
public enum DerivedQuantityKeys {
    public static let table: [(chord: KeyChord, name: String, title: String)] = [
        (.char("s"), "SRV", "Storm-relative velocity SRV (derived; storm motion: ⇧M, ⌥M, ⌥⇧M)"),
        (.char("f", .shift), "VFOLD", "Fold numbers VFOLD: what dealiasing changed (derived)"),
        (.char("o", .shift), "VCONF", "Dealiasing confidence VCONF, 0–100 % per gate (derived)"),
        (.char("a", .shift), "ASHR", "Azimuthal shear ASHR, LLSD (derived)"),
        (.char("d", .shift), "RSHR", "Radial divergence RSHR, LLSD (derived)"),
        (.char("t", .shift), "THMDBZH", "TH − DBZH: clutter removed THMDBZH (derived)"),
    ]
}

/// The one table of keyboard bindings. It drives the key handling, the menu key equivalents and the
/// Help ▸ Keyboard & Gestures window, so none of them can go stale.
public enum KeyBindings {
    public static let all: [KeyBinding] = {
        var b: [KeyBinding] = []
        // Data
        for entry in QuantityKeys.table {
            b.append(KeyBinding(.quantity(entry.key), [.char(entry.key)], entry.title, .data))
        }
        b.append(KeyBinding(.elevationUp, [KeyChord(.up)], "Higher elevation (all linked PPIs)", .data))
        b.append(KeyBinding(.elevationDown, [KeyChord(.down)], "Lower elevation (all linked PPIs)", .data))
        for n in 1...9 {
            b.append(KeyBinding(.elevation(n), [.char(Character(String(n)))], "Elevation \(n) of the quantity", .data))
        }
        // Time
        b.append(KeyBinding(.previousTime, [KeyChord(.left)], "Previous volume", .time))
        b.append(KeyBinding(.nextTime, [KeyChord(.right)], "Next volume", .time))
        b.append(KeyBinding(.playPause, [KeyChord(.space)], "Play / pause the loop", .time))
        b.append(KeyBinding(.rockMode, [KeyChord(.space, .shift)], "Rock (back and forth) on / off", .time))
        b.append(KeyBinding(.loopShorter, [.char("[")], "Shorter loop (drop the oldest frame)", .time))
        b.append(KeyBinding(.loopLonger, [.char("]")], "Longer loop", .time))
        b.append(KeyBinding(.loopSlower, [.char("-")], "Slower loop", .time))
        b.append(KeyBinding(.loopFaster, [.char("="), .char("+")], "Faster loop", .time))
        // View and layout
        let protocols = HangingProtocol.all
        for (i, p) in protocols.enumerated() {
            b.append(KeyBinding(.layoutPreset(i + 1), [.char(Character(String(i + 1)), .command)], p.name, .view))
        }
        b.append(KeyBinding(.compareSweeps, [], "Compare sweeps: 1 × 2, B one elevation up, pan, zoom and time linked", .view))
        b.append(KeyBinding(.focusNext, [KeyChord(.tab)], "Focus the next viewport", .view))
        b.append(KeyBinding(.focusPrevious, [KeyChord(.tab, .shift)], "Focus the previous viewport", .view))
        b.append(KeyBinding(.resetView, [.char("0"), .char("0", .command)], "Reset view (fit the radar)", .view))
        b.append(KeyBinding(.zoomIn, [.char("+", .command)], "Zoom in", .view))
        b.append(KeyBinding(.zoomOut, [.char("-", .command)], "Zoom out", .view))
        b.append(KeyBinding(.toggleRings, [.char("r")], "Range rings on / off", .view))
        b.append(KeyBinding(.toggleSmoothing, [.char("s", .option)], "Display smoothing (never for velocity)", .view))
        b.append(KeyBinding(.debugHUD, [.char("d", [.command, .shift])], "Debug HUD", .view))
        b.append(KeyBinding(.fullScreen, [.char("f", [.command, .control])], "Full screen", .view))
        // Colour
        for (i, preset) in RangePreset.reflectivity.enumerated() {
            let r = preset.range
            b.append(KeyBinding(.rangePreset(i + 1), [.char(Character(String(i + 1)), .option)],
                                "Reflectivity range: \(preset.name) \(Int(r.lowerBound))…\(Int(r.upperBound)) dBZ", .colour))
        }
        b.append(KeyBinding(.windowLevel, [.char("w", .option)],
                            "Window/level: hold and drag (→ wider, ↑ higher), or drag with the right button", .colour,
                            trigger: .hold))
        b.append(KeyBinding(.resetColourRange, [.char("w", .option)], "Reset the colour range", .colour, trigger: .doubleTap))
        // Sections, CAPPI and MAX (keys act on the focused viewport)
        b.append(KeyBinding(.drawSection, [.char("x")],
                            "Draw a section: press, then drag in a plan view (⇧ snaps to a radial through the radar)", .volume))
        b.append(KeyBinding(.cycleSamplingMode, [.char("i")], "Sampling: beam → interpolated → nearest (section, CAPPI, MAX panels)",
                            .volume))
        b.append(KeyBinding(.toggleBeamLines, [.char("b")], "Beam-centre lines in a section", .volume))
        b.append(KeyBinding(.sectionTopLower, [.char(",")], "Section height axis: lower top", .volume))
        b.append(KeyBinding(.sectionTopHigher, [.char(".")], "Section height axis: higher top", .volume))
        b.append(KeyBinding(.autoHeight, [.char("a")], "Section height axis: fit the highest echo (auto)", .volume))
        b.append(KeyBinding(.togglePseudoFill, [.char("f")], "Pseudo-CAPPI fill (hatched) on / off", .volume))
        b.append(KeyBinding(.cycleSweepSet, [.char("g")], "Sweep set: all → low-PRF → Doppler", .volume))
        b.append(KeyBinding(.echoTop, [.char("e")], "Echo top in a plan view (again: back)", .volume))
        b.append(KeyBinding(.vil, [.char("l")], "VIL in a plan view (again: back)", .volume))
        b.append(KeyBinding(.hailMap, [.char("h", [.option, .shift])], "Hail map in a plan view: POH → MESH → back", .volume))
        b.append(KeyBinding(.hailProduct(.poh), [], "POH map in a plan view (again: back)", .volume))
        b.append(KeyBinding(.hailProduct(.mesh), [], "MESH map in a plan view (again: back)", .volume))
        b.append(KeyBinding(.rotationTrack, [.char("r", [.option, .shift])],
                            "Rotation track in a plan view: 0–2 km → 3–6 km → back", .volume))
        b.append(KeyBinding(.rotationTrackLayer(.low), [], "Rotation track 0–2 km in a plan view (again: back)", .volume))
        b.append(KeyBinding(.rotationTrackLayer(.mid), [], "Rotation track 3–6 km in a plan view (again: back)", .volume))
        b.append(KeyBinding(.rotationSense, [], "Rotation track: cyclonic ↔ anticyclonic", .volume))
        b.append(KeyBinding(.sectionsFollowCursor, [.char("m")], "Sections follow the cursor (MPR)", .volume))
        b.append(KeyBinding(.toggleSidePanels, [], "MAX side panels", .volume))
        for (i, layer) in MAXParameters.layerPresets.enumerated() {
            b.append(KeyBinding(.maxLayer(i + 1), [],
                                "MAX layer \(Int(layer.lowerBound / 1000))–\(Int(layer.upperBound / 1000)) km", .volume))
        }
        for op in VolumeOperator.allCases {
            // The mean is of the gates with echo, in the quantity's own units (dB for reflectivity).
            let title = op == .mean ? "mean of echo gates (dB mean for reflectivity)" : op.title
            b.append(KeyBinding(.maxOperator(op), [], "MAX operator: \(title)", .volume))
            b.append(KeyBinding(.slabOperator(op), [], "Section slab: \(title)", .volume))
        }
        for selection in [SweepSelection.all, .coarseGates, .fineGates] {
            b.append(KeyBinding(.sweepSet(selection), [], "Sweep set: \(selection.title)", .volume))
        }
        for kind in ViewportContentKind.allCases {
            b.append(KeyBinding(.showContent(kind), [], kind.title, .volume))
        }
        // 3D view (keys act on the focused 3D viewport, else the first)
        b.append(KeyBinding(.cycle3DMode, [.char("y")], "3D mode: DVR → MIP (min-IP for RHOHV) → isosurfaces", .view3D))
        b.append(KeyBinding(.next3DPreset, [.char("u")], "Next transfer-function preset of the quantity", .view3D))
        b.append(KeyBinding(.previous3DPreset, [.char("u", .shift)], "Previous preset", .view3D))
        b.append(KeyBinding(.canonical3DView, [.char("o")], "Canonical views: top → S → E → N → W → oblique 30°", .view3D))
        b.append(KeyBinding(.toggleClipPlane, [.char("j")], "Clip plane on / off (scroll moves it along its normal)", .view3D))
        b.append(KeyBinding(.sectionClipPlane, [.char("j", .shift)], "The active vertical section is the clip plane", .view3D))
        b.append(KeyBinding(.rotateClipPlane, [.char("j", .option)], "Turn the clip plane 15°", .view3D))
        b.append(KeyBinding(.frameRegion, [.char("f", .option)], "3D region: 60 × 60 km, 0–15 km around the cursor", .view3D))
        b.append(KeyBinding(.resetRegion, [.char("f", [.option, .shift])], "3D region: the whole coverage", .view3D))
        b.append(KeyBinding(.exaggerationUp, [.char("=", .option)], "More vertical exaggeration", .view3D))
        b.append(KeyBinding(.exaggerationDown, [.char("-", .option)], "Less vertical exaggeration", .view3D))
        b.append(KeyBinding(.toggle3DQuality, [.char("q", .option)], "Brick 512 × 512 × 96 ↔ 1024 × 1024 × 128", .view3D))
        b.append(KeyBinding(.cycleFusion, [.char("v", .option)], "Colour isosurfaces by: level → velocity → ZDR → height", .view3D))
        b.append(KeyBinding(.toggle3DShadow, [.char("h", .option)], "Ground shadow of the echo on / off", .view3D))
        b.append(KeyBinding(.toggleSweepCones, [.char("k", .option)], "Lowest and highest beam cones on / off", .view3D))
        b.append(KeyBinding(.floorCeiling, [.char("c", .option)], "Floor and ceiling heights…", .view3D))
        // Cursor and tools
        b.append(KeyBinding(.gateLoupe, [KeyChord(.modifiersOnly, .option)], "Gate loupe over a PPI", .cursor,
                            trigger: .hold))
        b.append(KeyBinding(.unpinCursor, [KeyChord(.escape)], "Release the pinned cursor", .cursor))
        // Map overlays and annotations
        b.append(KeyBinding(.cyclePlaceLabels, [.char("p", .option)],
                            "Place names: normal → dense (villages sooner as you zoom in) → off", .overlays))
        b.append(KeyBinding(.observerAtCursor, [.char("o", .option)],
                            "Observer at the cursor: bearing rays and range rings around it…", .overlays))
        b.append(KeyBinding(.clearAnnotations, [.char("o", [.option, .shift])], "Clear the map annotations (observer, points, rays, rings)",
                            .overlays))
        b.append(KeyBinding(.toggleLightning, [.char("l", .option)],
                            "Lightning around the volume time on / off (FMI open data; × ground stroke, + cloud)", .overlays))
        b.append(KeyBinding(.lightningWindow, [], "Lightning time window ±N minutes…", .overlays))
        b.append(KeyBinding(.lightningAgeColours, [], "Lightning coloured by age on / off", .overlays))
        b.append(KeyBinding(.toggleStations, [.char("s", [.option, .shift])],
                            "Station observations at the volume time on / off (FMI open data; barb m/s (full 5), G gust m/s, T Td °C)",
                            .overlays))
        // Analysis
        b.append(KeyBinding(.toggleDealiased, [.char("v", .shift)], "Velocity: dealiased VRADDH (default) ↔ raw VRADH", .analysis))
        b.append(KeyBinding(.dimLowConfidence, [.char("v", [.option, .shift])],
                            "Dim low-confidence dealiased gates (VCONF < 50 %) in VRADDH and SRV on / off", .analysis))
        b.append(KeyBinding(.dealiasPanel, [.char("d", [.option, .shift])],
                            "Dealiasing details panel (grade, references, confidence, input checks per sweep)", .analysis))
        b.append(KeyBinding(.toggleDealiasChain, [], "Dealiasing chained to the previous volume on / off", .analysis))
        b.append(KeyBinding(.cycleShearMask, [.char("a", [.option, .shift])],
                            "LLSD shear confidence mask: auto (on below NI 25 m/s) → on → off", .analysis))
        b.append(KeyBinding(.cycleShearKernel, [], "LLSD shear kernel: standard (2.5 × 0.75 km, 3×3 median) ↔ fine (1.0 × 0.5 km, no median; noisier)",
                            .analysis))
        b.append(KeyBinding(.adaptiveVelocityRange, [], "Velocity colours: adaptive range (99th percentile of the echo's |V|, ±8…±100 m/s) on / off; else ±max(NI, 32)", .analysis))
        b.append(KeyBinding(.freezingLevelEntry, [.char("z", [.option, .shift])],
                            "Freezing level for POH… (empty: the bright-band estimate)", .analysis))
        for entry in DerivedQuantityKeys.table {
            b.append(KeyBinding(.derived(entry.name), [entry.chord], entry.title, .analysis))
        }
        b.append(KeyBinding(.stormMotionFromCell, [.char("m", .shift)], "Storm motion: the tracked cell under the cursor", .analysis))
        b.append(KeyBinding(.stormMotionFromVAD, [.char("m", [.option, .shift])], "Storm motion: VAD mean wind (when its levels reach 4 km AGL)", .analysis))
        b.append(KeyBinding(.stormMotionEntry, [.char("m", .option)], "Storm motion…", .analysis))
        b.append(KeyBinding(.toggleCells, [.char("c", .shift)], "Cell outlines and tracks on / off", .analysis))
        b.append(KeyBinding(.cycleCellThreshold, [.char("z", .shift)], "Cell threshold: 35 → 40 → 45 dBZ", .analysis))
        b.append(KeyBinding(.toggleCellPanel, [.char("c", [.option, .shift])], "Cell table and trends panel", .analysis))
        b.append(KeyBinding(.likeWithLike, [.char("w", .shift)], "Trends like with like (common sweeps only) on / off", .analysis))
        b.append(KeyBinding(.followCell, [.char("l", .shift)], "Follow the selected cell during the loop", .analysis))
        b.append(KeyBinding(.sectionThroughCell, [], "Section through the selected cell's core", .analysis))
        b.append(KeyBinding(.caliper, [.char("r", .shift)],
                            "Couplet caliper: click near a couplet, or drag between two gates, on a velocity PPI", .analysis))
        b.append(KeyBinding(.clearCalipers, [.char("r", .option)], "Remove the couplet measurements", .analysis))
        b.append(KeyBinding(.vadPanel, [.char("h", .shift)], "Wind profile panel (VAD hodograph and time–height)", .analysis))
        b.append(KeyBinding(.qvpPanel, [.char("q", .shift)], "Quasi-vertical profile panel (QVP)", .analysis))
        // Environment (model profiles and soundings)
        b.append(KeyBinding(.fetchEnvironment, [.char("e", [.option, .shift])],
                            "Fetch the environment (model profile, soundings) for the shown radar and loaded times", .analysis))
        b.append(KeyBinding(.environmentPanel, [.char("e", .shift)],
                            "Environment panel: source, isotherms, shear, Bunkers, SRH, CAPE, T/Td and hodograph, soundings", .analysis))
        b.append(KeyBinding(.toggleIsotherms, [.char("i", .option)],
                            "Isotherms 0/−10/−20 °C in sections, 3D and time–height images on / off", .analysis))
        for (word, title) in [("ask", "ask once per case (cached and cheap at once)"), ("always", "always"), ("never", "only when asked")] {
            b.append(KeyBinding(.environmentPolicy(word), [], "Environment fetch: " + title, .analysis))
        }
        for (id, name) in [("era5-arco", "ERA5"), ("fmi-meps", "FMI MEPS"), ("open-meteo", "Open-Meteo"),
                           ("fmi-sounding", "FMI soundings"), ("igra", "IGRA soundings")] {
            b.append(KeyBinding(.environmentSource(id), [], "Environment source \(name) on / off", .analysis))
        }
        b.append(KeyBinding(.environmentSoundings, [], "Nearest soundings beside the model on / off", .analysis))
        b.append(KeyBinding(.freezingLevelFromSounding, [], "Freezing level from the nearest sounding instead of the model", .analysis))
        for (word, title) in [("off", "off"), ("fallback", "where the VAD has no reference"), ("override", "instead of the VAD references")] {
            b.append(KeyBinding(.dealiasFirstGuess(word), [], "Dealiasing first guess from the model wind: " + title, .analysis))
        }
        for (word, title) in [("bunkersRight", "Bunkers right mover (model)"), ("bunkersLeft", "Bunkers left mover (model)"),
                              ("meanWind06", "model mean wind 0–6 km")] {
            b.append(KeyBinding(.stormMotionModel(word), [], "Storm motion: " + title, .analysis))
        }
        // File and help
        b.append(KeyBinding(.open, [.char("o", .command)], "Open files…", .file))
        b.append(KeyBinding(.sourceBrowser, [.char("b", .command)], "Radar sources…", .file))
        b.append(KeyBinding(.loadLatest, [.char("l", .command)], "Load the latest volume", .file))
        b.append(KeyBinding(.loadLastHour, [.char("l", [.command, .shift])], "Load the last hour", .file))
        b.append(KeyBinding(.saveEvent, [.char("s", [.command, .shift])], "Save event as… (what is loaded and the view, under a name)", .file))
        b.append(KeyBinding(.keyboardHelp, [.char("?", .command)], "Keyboard & Gestures", .file))
        // MARK: Live (M4)
        b.append(KeyBinding(.toggleLive, [.char("l", [.command, .option])],
                            "Live mode on / off (the radar on screen; sweeps appear as they are scanned)", .live))
        b.append(KeyBinding(.returnToLive, [KeyChord(.right, .shift)], "Return to live (follow the latest sweeps again)", .live))
        b.append(KeyBinding(.livePanel, [.char("p", [.command, .option])], "Live panel: feeds, sweeps and their ages", .live))
        b.append(KeyBinding(.openEvent, [.char("e", .command)], "Open event: place or radar and a UTC range…", .live))
        b.append(KeyBinding(.cancelLoads, [.char(".", .command)], "Cancel loading", .live))
        // Multi-radar and composites (M6)
        b.append(KeyBinding(.nextRadar, [.char("n", .shift)], "Next radar in the focused viewport (the session's radars, then the composite)",
                            .radars))
        b.append(KeyBinding(.previousRadar, [.char("n", .option)], "Previous radar in the focused viewport", .radars))
        b.append(KeyBinding(.toggleComposite, [.char("k", .shift)], "Composite of all radars in the focused viewport on / off", .radars))
        b.append(KeyBinding(.nextCompositeMethod, [.char("g", .shift)],
                            "Composite method: " + CompositeMethod.allCases.map(\.title).joined(separator: " → ")
                                + " (velocity: never averaged)", .radars))
        for method in CompositeMethod.allCases {
            b.append(KeyBinding(.compositeMethod(method), [], "Composite method: \(method.title)", .radars))
        }
        b.append(KeyBinding(.nextCompositeDiagnostic, [.char("i", .shift)],
                            "Composite shows: value → source radar → lowest beam height → radars measuring → A − B", .radars))
        for (n, title) in ["value", "source radar", "lowest beam height", "radars measuring", "difference A − B"].enumerated() {
            b.append(KeyBinding(.compositeDiagnostic(n), [], "Composite shows: \(title)", .radars))
        }
        for minutes in [3, 5, 10, 15] {
            b.append(KeyBinding(.compositeTolerance(minutes), [], "Composite time tolerance ±\(minutes) min", .radars))
        }
        b.append(KeyBinding(.toggleRadarInComposite, [.char("p", .shift)], "The focused viewport's radar in composites on / off", .radars))
        b.append(KeyBinding(.dualDopplerLobes, [.char("b", .shift)], "Dual-Doppler lobes (30°–150° beam crossing) on / off", .radars))
        b.append(KeyBinding(.radarsPanel, [.char("r", [.command, .option])], "Radars panel: visibility, weights, time offsets", .radars))
        return b
    }()

    /// Chords AppKit's standard menus own (Quit, Hide, Close, Copy, …); the table must not reuse them.
    public static let reservedSystemChords: [KeyChord] = [
        .char("q", .command), .char("h", .command), .char("h", [.command, .option]), .char("w", .command),
        .char("m", .command), .char("c", .command), .char("v", .command), .char("x", .command), .char("a", .command),
        .char("z", .command), .char("z", [.command, .shift]), .char(",", .command),
    ]

    private static let pressIndex: [KeyChord: KeyBinding] = {
        var index: [KeyChord: KeyBinding] = [:]
        for binding in all where binding.trigger == .press {
            for chord in binding.chords where index[chord] == nil { index[chord] = binding }
        }
        return index
    }()

    /// The command a pressed chord triggers (hold and double-tap gestures are handled by their owners).
    public static func command(for chord: KeyChord) -> ViewerCommand? {
        pressIndex[chord]?.command
    }

    /// The binding of `command` (for menu key equivalents and help text).
    public static func binding(for command: ViewerCommand) -> KeyBinding? {
        all.first { $0.command == command }
    }
}

// MARK: Pointer gestures

public enum PointerDevice: String, Hashable, Sendable {
    /// A wheel with discrete notches (non-precise deltas).
    case mouseWheel = "Mouse wheel"
    /// Precise deltas: trackpad or Magic Mouse.
    case trackpad = "Trackpad"
    case any = "Any"
}

public enum ScrollAction: String, Hashable, Sendable {
    case pan = "Pan"
    case zoom = "Zoom about the pointer"
    /// Elevation in a PPI, height in a CAPPI, sideways offset of a section.
    case thirdDimension = "Third dimension: elevation (PPI), height (CAPPI), slide (section)"
    case time = "Scrub time"
}

public struct GestureBinding: Sendable {
    public var device: PointerDevice
    public var gesture: String
    public var modifiers: KeyModifiers
    /// Set for scroll gestures: the table drives the scroll handling.
    public var scroll: ScrollAction?
    public var title: String
}

/// Pointer gestures. Scroll entries are looked up by `scrollAction(device:modifiers:)`.
/// Scrolling follows features.md E4: the wheel moves through the third dimension, the trackpad pans,
/// ⌥ swaps the two, ⌘ or ⌃ zooms, ⇧ scrubs time. ↑/↓ always change elevation.
public enum GestureBindings {
    public static let all: [GestureBinding] = [
        GestureBinding(device: .mouseWheel, gesture: "Scroll", modifiers: [], scroll: .thirdDimension,
                       title: ScrollAction.thirdDimension.rawValue),
        GestureBinding(device: .mouseWheel, gesture: "Scroll", modifiers: .option, scroll: .zoom, title: ScrollAction.zoom.rawValue),
        GestureBinding(device: .mouseWheel, gesture: "Scroll", modifiers: .command, scroll: .zoom, title: ScrollAction.zoom.rawValue),
        GestureBinding(device: .mouseWheel, gesture: "Scroll", modifiers: .control, scroll: .zoom, title: ScrollAction.zoom.rawValue),
        GestureBinding(device: .trackpad, gesture: "Two-finger scroll", modifiers: [], scroll: .pan, title: ScrollAction.pan.rawValue),
        GestureBinding(device: .trackpad, gesture: "Two-finger scroll", modifiers: .option, scroll: .thirdDimension,
                       title: ScrollAction.thirdDimension.rawValue),
        GestureBinding(device: .trackpad, gesture: "Two-finger scroll", modifiers: .command, scroll: .zoom,
                       title: ScrollAction.zoom.rawValue),
        GestureBinding(device: .trackpad, gesture: "Two-finger scroll", modifiers: .control, scroll: .zoom,
                       title: ScrollAction.zoom.rawValue),
        GestureBinding(device: .any, gesture: "Scroll", modifiers: .shift, scroll: .time, title: ScrollAction.time.rawValue),
        GestureBinding(device: .trackpad, gesture: "Pinch", modifiers: [], scroll: nil, title: "Zoom about the pointer"),
        GestureBinding(device: .trackpad, gesture: "Smart zoom (two-finger double tap)", modifiers: [], scroll: nil, title: "Zoom in ×2"),
        GestureBinding(device: .any, gesture: "Drag", modifiers: [], scroll: nil, title: "Pan (linked plan views follow)"),
        GestureBinding(device: .any, gesture: "Click", modifiers: [], scroll: nil, title: "Pin the 4D cursor (Esc releases)"),
        GestureBinding(device: .any, gesture: "Double-click", modifiers: [], scroll: nil, title: "Zoom in ×2"),
        GestureBinding(device: .any, gesture: "Right-button drag", modifiers: [], scroll: nil,
                       title: "Window/level: → wider span, ↑ higher centre"),
        GestureBinding(device: .any, gesture: "Pointer over a viewport", modifiers: [], scroll: nil,
                       title: "Focuses it and moves the 4D cursor"),
        GestureBinding(device: .any, gesture: "Click or drag in the timeline", modifiers: [], scroll: nil, title: "Scrub time"),
        GestureBinding(device: .any, gesture: "Drag in 3D", modifiers: [], scroll: nil, title: "Orbit (turntable, north up)"),
        GestureBinding(device: .any, gesture: "Drag in 3D", modifiers: .shift, scroll: nil, title: "Pan the 3D camera"),
        GestureBinding(device: .trackpad, gesture: "Pinch in 3D", modifiers: [], scroll: nil, title: "Zoom about what is under the pointer"),
        GestureBinding(device: .trackpad, gesture: "Rotate in 3D", modifiers: [], scroll: nil, title: "Orbit in azimuth"),
        GestureBinding(device: .any, gesture: "Double-click in 3D", modifiers: [], scroll: nil, title: "Orbit about the first opaque hit"),
        GestureBinding(device: .any, gesture: "Third-dimension scroll in 3D", modifiers: [], scroll: nil,
                       title: "Move the clip plane along its normal (zoom when there is none)"),
        GestureBinding(device: .any, gesture: "Drag a 3D region outline on a map", modifiers: [], scroll: nil,
                       title: "Edge: move the region; corner: resize it"),
        GestureBinding(device: .any, gesture: "Right-button drag in 3D", modifiers: [], scroll: nil,
                       title: "Opacity ramp: → wider, ↑ to higher values"),
    ]

    /// What a scroll does on `device` with `modifiers` held (nil: ignored).
    public static func scrollAction(device: PointerDevice, modifiers: KeyModifiers) -> ScrollAction? {
        let relevant = modifiers.intersection([.command, .option, .shift, .control])
        if let exact = all.first(where: { $0.scroll != nil && $0.device == device && $0.modifiers == relevant }) {
            return exact.scroll
        }
        return all.first { $0.scroll != nil && $0.device == .any && $0.modifiers == relevant }?.scroll
    }
}
