import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender

/// Command-line arguments. File paths open at launch; `--render-png` renders one frame offscreen and exits.
/// `usage` (printed by `--help`) lists every mode and option; an unknown option or a bad value is an error (exit 2,
/// no window, no render).
struct CommandLineOptions {
    /// What `RadarView --help` prints: every mode and option.
    static let usage = """
        usage: RadarView [options] [files…]            the window; ODIM HDF5 (.h5), NEXRAD Level II and IRIS RAW files open at launch
               RadarView --render-png out.png [options] files…   one frame offscreen, then exit
               RadarView --mcp [--headless | --attach] [--output-dir DIR] [--socket PATH]   MCP server on stdin/stdout
               RadarView --fetch SOURCE SITE FROM TO DIRECTORY   download volumes (times yyyyMMddHHmm UTC)
               RadarView --live-demo SOURCE,SITE,SECONDS [OUTDIR] [LAYOUT]   live mode without a window (at most 180 s)
               RadarView --help | -h | --version

        Window (the window acts on these options only; the others set up --render-png):
          --latest N (1…48: the newest N volumes of the remembered source and site)   --layout 1…\(HangingProtocol.all.count)
          --open-event source,site,start,end (also source,site+site,… or source,Place~250km,…)
          --open-saved NAME (a saved event: its data, then its view)   --list-saved (print the saved events and exit)
          --keys "⇧C ⌥⇧C V 2 →" (keys pressed in order once the files have loaded, as written in Help ▸ Keyboard;
            also opt+shift+c, cmd+4, right; keys that open a dialog are refused)
          --snapshot shown.png (what the window shows, map and panels, once loaded, keys done and analysis idle)
          --snapshot-after s (wait s seconds more, 0…120)   --exit-after-snapshot (quit after writing it)
          -MCPAllowClaudeControl YES|NO (Claude may control the window, this run only)
          -"NSWindow Frame Viewer" "x y w h sx sy sw sh" (window and screen frames in points; remembered afterwards)

        Render (--render-png):
          --size WxH (default 1600x1200)   --scale s (pixel scale, above 0 and at most 4; default 2)   --layout 1…\(HangingProtocol.all.count)
          --focus 1…4 (the viewport --quantity, --sweep, --loupe, --plan, --radar, --composite and --caliper apply to)
          --quantity DBZH   --sweep N (the volume's sweep index, 0-based, of a PPI sweep carrying the quantity)
          --zoom km (the shorter side)   --centre lat,lon   --range 1…3   --colour-range QUANTITY=min,max (repeatable)
          --cursor lat,lon   --loupe   --smooth   --conventional   --spokes   --coarse-basemap   --measure
          --compare-sweeps N|QUANTITY (the focused PPI beside a copy N elevations higher, or showing QUANTITY; pan, zoom
          and time linked)   --probe-panel out.png (the probe at --cursor: each viewport's value and their differences)

        Volume views (every section / CAPPI / MAX viewport):
          --section lat,lon:lat,lon | --section-azimuth deg[,km]   --section-top km   --auto-height   --no-beam-lines
          --slab km[,max|mean|min]   --cappi km   --max-layer bottom-top (km)   --max-operator max|mean|min   --no-panels
          --volume-quantity TH   --mode beam|interpolated|nearest   --sweeps all|coarse|fine
          --plan ppi|cappi|max|echotop|vil|3d|poh|mesh|rotation-low|rotation-mid|hodograph (the focused viewport; poh and
          mesh: the hail maps, which need a freezing level, from --environment, --analysis freezing-level=… or the bright
          band; MESH also the −20 °C level; rotation-low|mid: the largest LLSD shear 0–2 or 3–6 km above the radar over
          the files' volumes up to the one shown; hodograph: the VAD of the volume, and the model's beside it with
          --environment)

        3D views (every 3D viewport):
          --3d-camera az,el[,km] | top|south|east|north|west|oblique   --3d-mode dvr|mip|iso   --3d-preset ID
          --3d-region lat,lon[,half km[,top km]] | full   --3d-clip azimuth[,offset km]   --3d-section-clip
          --3d-exaggeration x   --3d-fusion QUANTITY|height   --3d-floor km   --3d-ceiling km   --3d-high   --3d-cones
          --3d-no-shadow   --3d-pick x,y (fractions of the view: pins the cursor at the hit and prints the probe)

        Analysis:
          --raw-velocity   --motion vad | from°/m/s   --cells [35|40|45]   --no-like-with-like   --select-cell top|ID
          --follow-cell   --caliper lat,lon | lat,lon:lat,lon (repeatable)   --cell-panel out.png   --vad-panel out.png
          --qvp-panel out.png   --dealias-panel out.png
          --analysis no-chain,dim,fixed-velocity,shear-mask=auto|on|off,shear-kernel=standard|fine,freezing-level=2.9km|2900m,
            dealias-first-guess=off|fallback|override (comma-separated, repeatable; a bare freezing level ≥ 100 is metres,
            below 100 km)   --motion bunkers-right|bunkers-left|model-mean (needs --environment)

        Several radars:
          --radar ID   --composite max|nearest|lowest|mean   --viewport-radars a,b,composite,…   --radars a,b,…
          --weight id=w   --diagnostic value|source|beam|coverage|difference[:a,b]   --tolerance minutes   --dual-doppler
          --time 2021-06-22T14:00Z   --section-radars a,b[,km]   --session-state

        Map overlays:
          --labels dense|normal|off   --observer lat,lon[,name]   --observer-rays b1,b2,…[:km]   --observer-rings km,km,…
          --lightning [minutes]   --lightning-age   --stations [minutes] (surface observations within ± minutes, default 10)

        Environment (model profile and soundings, fetched before the analysis; costs are printed):
          --environment [auto|era5-arco|open-meteo|fmi-meps]   --no-soundings   --isotherms (0/−10/−20 °C in sections
          and 3D, with the credit)   --environment-panel out.png
          --hail-maps DIR (with --environment and --cells: POH, its reliability, MESH, POSH and the −20 °C diagnostics
          as maps on a 1 km grid, and the counts printed)   --hail-probe lat,lon[;lat,lon…] (the largest values within
          10 km of each point, e.g. a hail report)
        """

    /// `--help` / `-h` and `--version`: print and exit 0, before anything else.
    var help = false
    var version = false
    /// `--colour-range QUANTITY=min,max`: the colour range of the quantity's group (as the window's window/level).
    var colourRanges: [(quantity: Quantity, range: ClosedRange<Double>)] = []
    var files: [URL] = []
    var renderPNG: URL?
    /// Interactive mode: write what the window shows (the map with the status bar, timeline and panels) to this PNG
    /// once the launch files are loaded, `keys` performed and the analysis idle (verification aid).
    var snapshot: URL?
    /// `--snapshot-after s`: seconds to wait before the snapshot (place names, map tiles and analysis arrive meanwhile).
    var snapshotDelay: Double = 0
    /// `--exit-after-snapshot`: quit once the snapshot is written.
    var exitAfterSnapshot = false
    /// `--keys`: key chords the window performs in order once the launch files have loaded.
    var keys: [(chord: KeyChord, command: ViewerCommand)] = []
    /// The options on the command line, in order (for `modeWarnings`).
    var given: [String] = []
    /// Interactive mode: load the newest N volumes of the remembered source and site at launch.
    var latest: Int?
    var size = SIMD2<Int>(1600, 1200)
    var scale = 2.0
    var quantity: Quantity?
    /// Quantity of every section, CAPPI and MAX viewport.
    var volumeQuantity: Quantity?
    /// The volume's sweep index (0-based, file order) of a PPI sweep carrying the focused quantity; the error lists
    /// the valid ones. (The digit keys count elevations from 1 instead.)
    var sweep: Int?
    /// Visible extent of the shorter side in kilometres.
    var zoomKilometres: Double?
    /// Map centre for `--zoom` (default: the radar).
    var centre: GeoPoint?
    /// Draw the Natural Earth basemap alone (no detail tiles).
    var coarseBasemap = false
    var smoothing = false
    var conventionalPalettes = false
    var spokes = false
    /// Hanging protocol (⌘1…⌘9, `HangingProtocol.all`) to show.
    var layout: Int?
    /// Reflectivity range preset (⌥1…⌥3).
    var rangePreset: Int?
    /// Pin the 4D cursor at this point (drawn in every viewport).
    var cursor: GeoPoint?
    /// Show the gate loupe at the cursor in the focused viewport.
    var loupe = false
    /// Viewport (1-based) that `--quantity`, `--sweep` and `--loupe` apply to.
    var focus = 1
    /// Print the GPU time per frame of the rendered scene.
    var measure = false
    // Volume views
    var section: (GeoPoint, GeoPoint)?
    var sectionAzimuth: (azimuth: Double, range: Double?)?
    var sectionTop: Double?
    var autoHeight = false
    var noBeamLines = false
    var slab: (halfWidth: Double, operator: VolumeOperator?)?
    var cappiHeight: Double?
    var maxLayer: ClosedRange<Double>?
    var maxOperator: VolumeOperator?
    var noPanels = false
    var mode: VolumeSamplingMode?
    var sweeps: SweepSelection?
    var plan: ViewportContentKind?
    /// `--plan poh|mesh`: the hail map's product.
    var planHail: HailProduct?
    /// `--plan rotation-low|rotation-mid`: a rotation track of that layer.
    var planRotation: RotationTrackLayer?
    // Analysis
    var rawVelocity = false
    /// `--analysis` settings: no-chain, dim, fixed-velocity, shear-mask=…, shear-kernel=…, freezing-level=…
    var analysisSettings: [String] = []
    var dealiasPanel: URL?
    /// `--environment [source]`: fetch the environment before the analysis ("auto": the ranked choice);
    /// `--no-soundings`; `--isotherms`; `--environment-panel out.png`.
    var environment: String?
    var noSoundings = false
    var isotherms = false
    var environmentPanel: URL?
    /// `--hail-maps DIR`: the column hail products as PNG maps (`RenderPNGCommand.printColumnPOH`).
    var hailMaps: URL?
    /// `--hail-probe lat,lon[;…]`: the column hail products near each point.
    var hailProbes: [LatLon] = []
    var motion: StormMotion?
    var cellThreshold: Double?
    var noLikeWithLike = false
    /// "top" or a track id.
    var selectCell: String?
    var followCell = false
    var calipers: [(GeoPoint, GeoPoint?)] = []
    var cellPanel: URL?
    var vadPanel: URL?
    var qvpPanel: URL?
    /// `--compare-sweeps N|QUANTITY`: elevation steps up (an integer) or the other viewport's quantity.
    var compareSweeps: (step: Int, quantity: Quantity?)?
    var probePanel: URL?
    // 3D view
    var view3D = View3DOptions()
    var errors: [String] = []
    // Map overlays and annotations
    /// `--labels dense|normal|off`: place-name density.
    var labels: MCPPlaceLabels?
    /// `--observer lat,lon[,name]`, `--observer-rays b1,b2,…[:km]`, `--observer-rings r1,r2,…` (km).
    var observer: (point: GeoPoint, label: String)?
    var observerRays: (bearings: [Double], km: Double)?
    var observerRings: [Double] = []
    /// `--lightning [minutes]`: the lightning overlay (minutes: the ± window; 0 = automatic); `--lightning-age`.
    var lightningMinutes: Double?
    var lightningAge = false
    /// `--stations [minutes]`: the surface station plots (minutes: the ± tolerance to the volume time; default 10).
    var stationMinutes: Double?
    // MARK: Live (M4)
    /// `--open-event source,site,start,end`: load an event (window, or `--render-png` without files).
    var openEvent: String?
    /// `--open-saved NAME`: open a saved event in the window; `--list-saved`: print the saved events and exit.
    var openSaved: String?
    var listSaved = false
    // Multi-radar (M6)
    var multi = MultiRadarOptions()

    struct MultiRadarOptions {
        /// `--radar id`: the focused viewport shows this radar.
        var radar: String?
        /// `--composite max|nearest|lowest|mean`: the focused viewport shows the composite.
        var composite: CompositeMethod?
        /// `--viewport-radars a,b,composite,…`: what each viewport shows ("-" keeps it).
        var viewportRadars: [String]?
        /// `--diagnostic value|source|beam|coverage|difference[:a,b]`.
        var diagnostic: String?
        /// `--radars a,b,…`: the radars in composites (the others hidden).
        var visible: [String]?
        var weights: [String: Double] = [:]
        /// `--tolerance minutes`.
        var tolerance: Double?
        var dualDoppler = false
        /// `--time`: the volumes nearest this time.
        var time: Date?
        /// `--section-radars a,b[,km]`: sections along the line through two radars, `km` beyond each.
        var sectionRadars: (a: String, b: String, beyond: Double)?
        /// `--session-state`: print the radars and composite settings as JSON.
        var printState = false
    }

    struct View3DOptions {
        var camera: (azimuth: Double, elevation: Double, distance: Double?)?
        var mode: Volume3DMode?
        var preset: String?
        /// nil: whole coverage; a point (and half-size, top in metres).
        var region: (centre: GeoPoint, halfSize: Double, top: Double)?
        var fullRegion = false
        /// Vertical clip plane through the region centre: the kept half faces this azimuth, moved by `offset` metres.
        var clip: (azimuth: Double, offset: Double)?
        var sectionClip = false
        var exaggeration: Double?
        var fusion: String?
        var floor: Double?
        var ceiling: Double?
        var high = false
        var cones = false
        var noShadow = false
        var canonical: OrbitCamera.Canonical?
        /// Pins the cursor where the ray through this point of the first 3D view (fractions of its size) hits.
        var pick: SIMD2<Double>?
        var isSet: Bool {
            camera != nil || mode != nil || preset != nil || region != nil || fullRegion || clip != nil || sectionClip
                || exaggeration != nil || fusion != nil || floor != nil || ceiling != nil || high || cones || noShadow || canonical != nil
        }
    }

    static func parse(_ arguments: [String]) -> CommandLineOptions {
        var options = CommandLineOptions()
        var i = 1
        func value() -> String? {
            i += 1
            return i < arguments.count ? arguments[i] : nil
        }
        while i < arguments.count {
            let a = arguments[i]
            if a.hasPrefix("-"), a.count > 1, !a.hasPrefix("-NS"), !a.hasPrefix("-Apple"), !a.hasPrefix("-psn"), a != Self.mcpControlArgument {
                options.given.append(a)
            }
            switch a {
            case "--help", "-h": options.help = true
            case "--version": options.version = true
            case "--colour-range", "--color-range":
                if let v = value(), let parsed = Self.colourRange(v) { options.colourRanges.append(parsed) } else {
                    options.errors.append("--colour-range expects QUANTITY=min,max with min < max (e.g. VRADDH=-30,30)")
                }
            case "--render-png":
                if let v = value() { options.renderPNG = URL(fileURLWithPath: v) } else { options.errors.append("--render-png needs a path") }
            case "--latest":
                if let v = value().flatMap(Int.init), (1...48).contains(v) { options.latest = v } else { options.errors.append("--latest expects 1…48") }
            // MARK: Live (M4)
            case "--open-event":
                if let v = value() { options.openEvent = v } else { options.errors.append("--open-event expects source,site,start,end") }
            case "--open-saved":
                if let v = value(), !v.isEmpty { options.openSaved = v } else { options.errors.append("--open-saved expects the name of a saved event") }
            case "--list-saved": options.listSaved = true
            case "--snapshot":
                if let v = value() { options.snapshot = URL(fileURLWithPath: v) } else { options.errors.append("--snapshot needs a path") }
            case "--snapshot-after":
                if let v = value().flatMap(Double.init), v >= 0, v <= 120 { options.snapshotDelay = v } else {
                    options.errors.append("--snapshot-after expects seconds (0…120)")
                }
            case "--exit-after-snapshot": options.exitAfterSnapshot = true
            case "--keys":
                switch Self.keyCommands(value() ?? "") {
                case .success(let keys): options.keys += keys
                case .failure(let error): options.errors.append(error.message)
                }
            case "--size":
                let parts = value()?.lowercased().split(separator: "x").compactMap { Int($0) } ?? []
                if parts.count == 2, parts[0] > 0, parts[1] > 0, parts[0] <= 16384, parts[1] <= 16384 {
                    options.size = SIMD2(parts[0], parts[1])
                } else { options.errors.append("--size expects WxH") }
            case "--scale":
                if let v = value().flatMap(Double.init), v > 0, v <= 4 { options.scale = v } else {
                    options.errors.append("--scale expects a pixel scale above 0 and at most 4 (e.g. 2)")
                }
            case "--quantity":
                if let v = value() { options.quantity = Quantity(v.uppercased()) }
            case "--volume-quantity":
                if let v = value() { options.volumeQuantity = Quantity(v.uppercased()) }
            case "--sweep":
                if let v = value().flatMap(Int.init), v >= 0 { options.sweep = v } else { options.errors.append("--sweep expects an index") }
            case "--zoom":
                if let v = value().flatMap(Double.init), v > 0 { options.zoomKilometres = v } else { options.errors.append("--zoom expects km") }
            case "--layout":
                let count = HangingProtocol.all.count
                if let v = value().flatMap(Int.init), (1...count).contains(v) { options.layout = v } else {
                    options.errors.append("--layout expects 1…\(count)")
                }
            case "--range":
                if let v = value().flatMap(Int.init), (1...3).contains(v) { options.rangePreset = v } else { options.errors.append("--range expects 1…3") }
            case "--focus":
                if let v = value().flatMap(Int.init), (1...4).contains(v) { options.focus = v } else { options.errors.append("--focus expects 1…4") }
            case "--cursor":
                let parts = value()?.split(separator: ",").compactMap { Double($0) } ?? []
                if parts.count == 2 { options.cursor = GeoPoint(latitude: parts[0], longitude: parts[1]) } else {
                    options.errors.append("--cursor expects lat,lon")
                }
            case "--section":
                let ends = value()?.split(separator: ":").map { $0.split(separator: ",").compactMap { Double($0) } } ?? []
                if ends.count == 2, ends.allSatisfy({ $0.count == 2 }) {
                    options.section = (GeoPoint(latitude: ends[0][0], longitude: ends[0][1]),
                                       GeoPoint(latitude: ends[1][0], longitude: ends[1][1]))
                } else { options.errors.append("--section expects lat,lon:lat,lon") }
            case "--section-azimuth":
                let parts = value()?.split(separator: ",").compactMap { Double($0) } ?? []
                if (1...2).contains(parts.count) { options.sectionAzimuth = (parts[0], parts.count > 1 ? parts[1] * 1000 : nil) } else {
                    options.errors.append("--section-azimuth expects deg[,km]")
                }
            case "--section-top":
                if let v = value().flatMap(Double.init), v > 0.5, v <= 25 { options.sectionTop = v * 1000 } else {
                    options.errors.append("--section-top expects km")
                }
            case "--auto-height": options.autoHeight = true
            case "--no-beam-lines": options.noBeamLines = true
            case "--slab":
                let parts = value()?.split(separator: ",").map(String.init) ?? []
                if let km = parts.first.flatMap(Double.init), km >= 0 {
                    options.slab = (km * 1000, parts.count > 1 ? Self.volumeOperator(parts[1]) : nil)
                } else { options.errors.append("--slab expects km[,max|mean|min]") }
            case "--cappi":
                if let v = value().flatMap(Double.init), v > 0, v <= 20 { options.cappiHeight = v * 1000 } else {
                    options.errors.append("--cappi expects km")
                }
            case "--max-layer":
                let parts = value()?.split(separator: "-").compactMap { Double($0) } ?? []
                if parts.count == 2, parts[0] < parts[1] { options.maxLayer = parts[0] * 1000...parts[1] * 1000 } else {
                    options.errors.append("--max-layer expects bottom-top in km")
                }
            case "--max-operator":
                if let op = value().flatMap(Self.volumeOperator) { options.maxOperator = op } else {
                    options.errors.append("--max-operator expects max|mean|min")
                }
            case "--no-panels": options.noPanels = true
            case "--mode":
                switch value() {
                case "beam": options.mode = .beam
                case "interpolated", "interp": options.mode = .interpolated
                case "nearest": options.mode = .nearest
                default: options.errors.append("--mode expects beam|interpolated|nearest")
                }
            case "--sweeps":
                switch value() {
                case "all": options.sweeps = .all
                case "coarse", "low-prf": options.sweeps = .coarseGates
                case "fine", "doppler": options.sweeps = .fineGates
                default: options.errors.append("--sweeps expects all|coarse|fine")
                }
            case "--plan":
                switch value() {
                case "ppi": options.plan = .ppi
                case "cappi": options.plan = .cappi
                case "max": options.plan = .max
                case "echotop", "echo-top": options.plan = .echoTop
                case "vil": options.plan = .vil
                case "3d": options.plan = .volume3D
                case "hodograph": options.plan = .hodograph
                case let w? where HailProduct(rawValue: w) != nil:
                    options.plan = .hail
                    options.planHail = HailProduct(rawValue: w)
                case "rotation", "rotation-low": options.plan = .rotationTrack; options.planRotation = .low
                case "rotation-mid": options.plan = .rotationTrack; options.planRotation = .mid
                default: options.errors.append("--plan expects ppi|cappi|max|echotop|vil|3d|poh|mesh|rotation-low|rotation-mid|hodograph")
                }
            case "--centre", "--center":
                let parts = value()?.split(separator: ",").compactMap { Double($0) } ?? []
                if parts.count == 2 { options.centre = GeoPoint(latitude: parts[0], longitude: parts[1]) } else {
                    options.errors.append("--centre expects lat,lon")
                }
            case "--3d-camera":
                let parts = value()?.split(separator: ",").compactMap { Double($0) } ?? []
                if parts.count >= 2 {
                    options.view3D.camera = (parts[0], parts[1], parts.count > 2 ? parts[2] * 1000 : nil)
                } else if let c = arguments[safe: i].flatMap({ OrbitCamera.Canonical(rawValue: $0) }) {
                    options.view3D.canonical = c
                } else {
                    options.errors.append("--3d-camera expects azimuth,elevation[,distance km] or top|south|east|north|west|oblique")
                }
            case "--3d-mode":
                switch value() {
                case "dvr": options.view3D.mode = .dvr
                case "mip": options.view3D.mode = .mip
                case "iso", "isosurface": options.view3D.mode = .isosurface
                default: options.errors.append("--3d-mode expects dvr|mip|iso")
                }
            case "--3d-preset":
                if let v = value() { options.view3D.preset = v } else { options.errors.append("--3d-preset needs an id") }
            case "--3d-region":
                let v = value() ?? ""
                let parts = v.split(separator: ",").compactMap { Double($0) }
                if v == "full" {
                    options.view3D.fullRegion = true
                } else if parts.count >= 2 {
                    options.view3D.region = (GeoPoint(latitude: parts[0], longitude: parts[1]), (parts.count > 2 ? parts[2] : 30) * 1000,
                                             (parts.count > 3 ? parts[3] : 15) * 1000)
                } else {
                    options.errors.append("--3d-region expects lat,lon[,half km[,top km]] or full")
                }
            case "--3d-clip":
                let parts = value()?.split(separator: ",").compactMap { Double($0) } ?? []
                if let a = parts.first { options.view3D.clip = (a, (parts.count > 1 ? parts[1] : 0) * 1000) } else {
                    options.errors.append("--3d-clip expects azimuth[,offset km]")
                }
            case "--3d-section-clip": options.view3D.sectionClip = true
            case "--3d-exaggeration":
                if let v = value().flatMap(Double.init), v > 0 { options.view3D.exaggeration = v } else {
                    options.errors.append("--3d-exaggeration expects a number")
                }
            case "--3d-fusion":
                if let v = value() { options.view3D.fusion = v } else { options.errors.append("--3d-fusion expects a quantity or height") }
            case "--3d-floor":
                if let v = value().flatMap(Double.init) { options.view3D.floor = v * 1000 } else { options.errors.append("--3d-floor expects km") }
            case "--3d-ceiling":
                if let v = value().flatMap(Double.init) { options.view3D.ceiling = v * 1000 } else { options.errors.append("--3d-ceiling expects km") }
            case "--3d-high": options.view3D.high = true
            case "--3d-cones": options.view3D.cones = true
            case "--3d-no-shadow": options.view3D.noShadow = true
            case "--3d-pick":
                let parts = value()?.split(separator: ",").compactMap { Double($0) } ?? []
                if parts.count == 2 { options.view3D.pick = SIMD2(parts[0], parts[1]) } else {
                    options.errors.append("--3d-pick expects x,y as fractions of the 3D view")
                }
            case "--raw-velocity": options.rawVelocity = true
            case "--analysis":
                let items = (value() ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                let known = ["no-chain", "dim", "fixed-velocity", "shear-mask=auto", "shear-mask=on", "shear-mask=off",
                             "shear-kernel=standard", "shear-kernel=fine",
                             "dealias-first-guess=off", "dealias-first-guess=fallback", "dealias-first-guess=override"]
                for item in items {
                    if known.contains(item) || (item.hasPrefix("freezing-level=") && Self.freezingLevelMetres(String(item.dropFirst(15))) != nil) {
                        options.analysisSettings.append(item)
                    } else {
                        options.errors.append("--analysis: unknown setting \(item) (no-chain, dim, fixed-velocity, shear-mask=auto|on|off, "
                                              + "shear-kernel=standard|fine, "
                                              + "freezing-level=2.9km|2900m, dealias-first-guess=off|fallback|override)")
                    }
                }
            case "--environment":
                if let next = arguments[safe: i + 1], !next.hasPrefix("-"), ["auto", "era5-arco", "open-meteo", "fmi-meps"].contains(next) {
                    i += 1
                    options.environment = next
                } else {
                    options.environment = "auto"
                }
            case "--no-soundings": options.noSoundings = true
            case "--isotherms": options.isotherms = true
            case "--environment-panel":
                if let v = value() { options.environmentPanel = URL(fileURLWithPath: v) } else { options.errors.append("--environment-panel needs a path") }
            case "--hail-maps":
                if let v = value() { options.hailMaps = URL(fileURLWithPath: v, isDirectory: true) } else { options.errors.append("--hail-maps needs a directory") }
            case "--hail-probe":
                let points = (value() ?? "").split(separator: ";").map { $0.split(separator: ",").compactMap { Double($0) } }
                if !points.isEmpty, points.allSatisfy({ $0.count == 2 }) {
                    options.hailProbes = points.map { LatLon(latitude: $0[0], longitude: $0[1]) }
                } else { options.errors.append("--hail-probe expects lat,lon[;lat,lon…]") }
            case "--dealias-panel":
                if let v = value() { options.dealiasPanel = URL(fileURLWithPath: v) } else { options.errors.append("--dealias-panel needs a path") }
            case "--motion":
                let v = value() ?? ""
                let parts = v.split(separator: "/").compactMap { Double($0) }
                if v == "vad" {
                    options.motion = .vad
                } else if let kind = ["bunkers-right": ModelMotionKind.bunkersRight, "bunkers-left": .bunkersLeft, "model-mean": .meanWind06][v] {
                    options.motion = .model(kind)
                } else if parts.count == 2 {
                    let w = WindVector(speed: parts[1], directionFrom: parts[0])
                    options.motion = .fixed(u: w.u, v: w.v, label: "entered")
                } else {
                    options.errors.append("--motion expects vad, bunkers-right, bunkers-left, model-mean or direction/speed (e.g. 240/12)")
                }
            case "--cells":
                if let next = arguments[safe: i + 1].flatMap(Double.init), CellAnalyzer.thresholds.contains(next) {
                    i += 1
                    options.cellThreshold = next
                } else {
                    options.cellThreshold = 35
                }
            case "--no-like-with-like": options.noLikeWithLike = true
            case "--select-cell":
                if let v = value() { options.selectCell = v } else { options.errors.append("--select-cell expects top or an id") }
            case "--follow-cell": options.followCell = true
            case "--caliper":
                let ends = value()?.split(separator: ":").map { $0.split(separator: ",").compactMap { Double($0) } } ?? []
                if (1...2).contains(ends.count), ends.allSatisfy({ $0.count == 2 }) {
                    options.calipers.append((GeoPoint(latitude: ends[0][0], longitude: ends[0][1]),
                                             ends.count > 1 ? GeoPoint(latitude: ends[1][0], longitude: ends[1][1]) : nil))
                } else { options.errors.append("--caliper expects lat,lon or lat,lon:lat,lon") }
            case "--cell-panel":
                if let v = value() { options.cellPanel = URL(fileURLWithPath: v) } else { options.errors.append("--cell-panel needs a path") }
            case "--vad-panel":
                if let v = value() { options.vadPanel = URL(fileURLWithPath: v) } else { options.errors.append("--vad-panel needs a path") }
            case "--qvp-panel":
                if let v = value() { options.qvpPanel = URL(fileURLWithPath: v) } else { options.errors.append("--qvp-panel needs a path") }
            case "--probe-panel":
                if let v = value() { options.probePanel = URL(fileURLWithPath: v) } else { options.errors.append("--probe-panel needs a path") }
            case "--compare-sweeps":
                let v = value() ?? ""
                if let n = Int(v), (-20...20).contains(n), n != 0 {
                    options.compareSweeps = (n, nil)
                } else if !v.isEmpty, Int(v) == nil, !v.hasPrefix("-"), v.count <= 20 {
                    options.compareSweeps = (0, Quantity(v))
                } else { options.errors.append("--compare-sweeps expects elevation steps (±1…20) or a quantity") }
            // Multi-radar (M6)
            case "--radar":
                if let v = value() { options.multi.radar = v.lowercased() } else { options.errors.append("--radar expects a radar id") }
            case "--composite":
                switch value()?.lowercased() {
                case "max": options.multi.composite = .max
                case "nearest": options.multi.composite = .nearest
                case "lowest", "lowest-beam", "lowestbeam": options.multi.composite = .lowestBeam
                case "mean": options.multi.composite = .mean
                default: options.errors.append("--composite expects max|nearest|lowest|mean")
                }
            case "--viewport-radars":
                if let v = value() { options.multi.viewportRadars = v.lowercased().split(separator: ",").map(String.init) } else {
                    options.errors.append("--viewport-radars expects a,b,composite,…")
                }
            case "--diagnostic":
                if let v = value() { options.multi.diagnostic = v.lowercased() } else {
                    options.errors.append("--diagnostic expects value|source|beam|coverage|difference[:a,b]")
                }
            case "--radars":
                if let v = value() { options.multi.visible = v.lowercased().split(separator: ",").map(String.init) } else {
                    options.errors.append("--radars expects a,b,…")
                }
            case "--weight":
                let parts = value()?.split(separator: "=") ?? []
                if parts.count == 2, let w = Double(parts[1]), w > 0 { options.multi.weights[parts[0].lowercased()] = w } else {
                    options.errors.append("--weight expects id=w")
                }
            case "--tolerance":
                if let v = value().flatMap(Double.init), v > 0, v <= 60 { options.multi.tolerance = v } else {
                    options.errors.append("--tolerance expects minutes (0…60]")
                }
            case "--dual-doppler": options.multi.dualDoppler = true
            case "--time":
                if let v = value(), let t = EventTime.parse(v, relativeTo: nil, now: Date()) { options.multi.time = t } else {
                    options.errors.append("--time expects a UTC time (2021-06-22T14:00Z, 202106221400)")
                }
            case "--section-radars":
                let parts = value()?.lowercased().split(separator: ",").map(String.init) ?? []
                if parts.count >= 2 {
                    options.multi.sectionRadars = (parts[0], parts[1], parts.count > 2 ? (Double(parts[2]) ?? 30) * 1000 : 30_000)
                } else { options.errors.append("--section-radars expects a,b[,km]") }
            case "--session-state": options.multi.printState = true
            case "--labels":
                if let v = value().flatMap(MCPPlaceLabels.init(rawValue:)) { options.labels = v } else {
                    options.errors.append("--labels expects dense|normal|off")
                }
            case "--observer":
                let parts = value()?.split(separator: ",", maxSplits: 2).map(String.init) ?? []
                if parts.count >= 2, let lat = Double(parts[0]), let lon = Double(parts[1]) {
                    options.observer = (GeoPoint(latitude: lat, longitude: lon), parts.count > 2 ? parts[2] : "Observer")
                } else { options.errors.append("--observer expects lat,lon[,name]") }
            case "--observer-rays":
                let parts = value()?.split(separator: ":").map(String.init) ?? []
                let bearings = parts.first.map { $0.split(separator: ",").compactMap { Double($0) } } ?? []
                if !bearings.isEmpty, parts.count <= 2 {
                    options.observerRays = (bearings, parts.count > 1 ? Double(parts[1]) ?? 50 : 50)
                } else { options.errors.append("--observer-rays expects b1,b2,…[:km]") }
            case "--observer-rings":
                let radii = value()?.split(separator: ",").compactMap { Double($0) } ?? []
                if !radii.isEmpty { options.observerRings = radii } else { options.errors.append("--observer-rings expects km,km,…") }
            case "--lightning":
                if let next = arguments[safe: i + 1].flatMap(Double.init), next >= 0, next <= 60 {
                    i += 1
                    options.lightningMinutes = next
                } else {
                    options.lightningMinutes = 0
                }
            case "--lightning-age": options.lightningAge = true
            case "--stations":
                if let next = arguments[safe: i + 1].flatMap(Double.init), next >= 1, next <= 30 {
                    i += 1
                    options.stationMinutes = next
                } else {
                    options.stationMinutes = StationPlanner.defaultToleranceMinutes
                }
            case "--coarse-basemap": options.coarseBasemap = true
            case "--loupe": options.loupe = true
            case "--measure": options.measure = true
            case "--smooth": options.smoothing = true
            case "--conventional": options.conventionalPalettes = true
            case "--spokes": options.spokes = true
            default:
                // Ignore AppKit/Xcode launch arguments such as -NSDocumentRevisionsDebugMode YES or -psn_….
                if a.hasPrefix("-psn") { break }
                // AppKit's argument domain (-NSWindow… value) and the MCP switch for this run only (-MCPAllowClaudeControl
                // YES|NO, not saved): passed through to UserDefaults with their value.
                if a.hasPrefix("-NS") || a.hasPrefix("-Apple") || a == Self.mcpControlArgument { i += 1; break }
                if a.hasPrefix("-") { options.errors.append("unknown option \(a)"); break }
                options.files.append(URL(fileURLWithPath: a))
            }
            i += 1
        }
        if options.renderPNG == nil, options.snapshot == nil {
            if options.given.contains("--snapshot-after") { options.errors.append("--snapshot-after needs --snapshot") }
            if options.exitAfterSnapshot { options.errors.append("--exit-after-snapshot needs --snapshot") }
        }
        return options
    }

    /// `-MCPAllowClaudeControl YES|NO`: Claude control of the window for this run, not remembered (MCPAppIntegration).
    static let mcpControlArgument = "-MCPAllowClaudeControl"

    /// `QUANTITY=min,max` (`velocity` and `reflectivity` stand for VRADH and DBZH, as in MCP's colour_range).
    static func colourRange(_ text: String) -> (quantity: Quantity, range: ClosedRange<Double>)? {
        let parts = text.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, !parts[0].isEmpty else { return nil }
        let bounds = parts[1].split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard bounds.count == 2, let lo = bounds[0], let hi = bounds[1], lo.isFinite, hi.isFinite, lo < hi else { return nil }
        let name = parts[0].uppercased()
        return (Quantity(name == "VELOCITY" ? "VRADH" : name == "REFLECTIVITY" ? "DBZH" : name), lo...hi)
    }

    static func volumeOperator(_ s: String) -> VolumeOperator? {
        switch s { case "max": .max; case "mean": .mean; case "min": .min; default: nil }
    }
}
