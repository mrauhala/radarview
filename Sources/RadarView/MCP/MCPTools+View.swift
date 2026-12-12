import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender

// MARK: MCP (M7)

/// The view as one JSON document (`get_view_state` / `set_view_state`, and the `view` argument of the render
/// tools). Partial documents change only what they name.
extension MCPToolbox {
    static let contentNames: [(name: String, kind: ViewportContentKind)] = [
        ("ppi", .ppi), ("section", .verticalSection), ("cappi", .cappi), ("max", .max), ("echo_top", .echoTop), ("vil", .vil),
        ("3d", .volume3D), ("poh", .hail), ("mesh", .hail), ("rotation_low", .rotationTrack), ("rotation_mid", .rotationTrack),
        ("hodograph", .hodograph),
    ]
    static let layoutNames = ViewportLayout.allCases.map(\.rawValue)
    static let presetNames = ["cores", "shell", "hail", "winter", "faint", "columns", "zdr", "lowrho"]
    static let derivedNames = ["SRV", "VFOLD", "ASHR", "RSHR", "THMDBZH"]
    static let velocityChain = ["VRADH", "VRADDH", "VRAD", "VRADV"].map { Quantity($0) }

    static func contentName(_ kind: ViewportContentKind) -> String {
        contentNames.first { $0.kind == kind }?.name ?? kind.rawValue
    }

    /// A hail map is named by its product ("poh", "mesh"), a rotation track by its layer ("rotation_low", "rotation_mid").
    static func contentName(_ content: ViewportContent) -> String {
        if case .hail(let p) = content { return p.product.rawValue }
        if case .rotationTrack(let p) = content { return "rotation_" + p.layer.rawValue }
        return contentName(content.kind)
    }

    /// The layer a content name gives a rotation track ("rotation_mid" → mid).
    static func rotationLayer(_ name: String) -> RotationTrackLayer? {
        name.hasPrefix("rotation_") ? RotationTrackLayer(rawValue: String(name.dropFirst("rotation_".count))) : nil
    }

    /// The JSON Schema of the view document.
    /// Group names accepted by `colour_range.group`, with a quantity of the group.
    static let colourGroups: [(name: String, quantity: Quantity)] = [
        ("reflectivity", .dbzh), ("velocity", .vradh), ("spectrum_width", Quantity("WRADH")), ("zdr", Quantity("ZDR")),
        ("rhohv", .rhohv), ("kdp", Quantity("KDP")), ("phidp", Quantity("PHIDP")), ("shear", Quantity("ASHR")),
    ]

    static var viewSchema: JSONValue {
        let km = { (d: String) in Schema.number(d, minimum: 0, maximum: 30) }
        let colourRange = Schema.object([
            "quantity": Schema.string("Any quantity of the group (VRADH, VRADDH, SRV: velocity)", maxLength: 20),
            "group": Schema.string("Or the group", enum: colourGroups.map(\.name)),
            "min": Schema.number("Lower end", minimum: -1000, maximum: 1000),
            "max": Schema.number("Upper end", minimum: -1000, maximum: 1000),
            "clear": Schema.boolean("Back to the default"),
        ], description: "One colour range.")
        let viewport = Schema.object([
            "index": Schema.integer("Viewport to change (0 = first; letters A, B, C, D on screen)", minimum: 0, maximum: 3),
            "content": Schema.string("What the viewport shows (rotation_low/mid: max LLSD shear 0–2/3–6 km over the radar's "
                                     + "volumes up to the time shown)", enum: contentNames.map(\.name)),
            "quantity": Schema.string("Quantity: DBZH, TH, VRADH (raw velocity), VRADDH (dealiased), WRADH, ZDR, RHOHV, KDP, PHIDP, "
                                      + "SRV, ASHR, RSHR, VFOLD, THMDBZH; or 'reflectivity' / 'velocity'.", maxLength: 20),
            "sweep": Schema.integer("Sweep index in file order (see sweep_summary)", minimum: 0, maximum: 60),
            "elevation": Schema.number("Elevation angle (degrees): the nearest PPI sweep carrying the quantity", minimum: -2, maximum: 90),
            "radar": Schema.string("Radar shown in this viewport (multi-radar sessions)", maxLength: 40),
            "composite": Schema.boolean("Show the composite of all loaded radars"),
            "camera": Schema.object([
                "lat": Schema.latitude(), "lon": Schema.longitude(),
                "range_km": Schema.number("Distance from the centre to the nearest edge", minimum: 0.001, maximum: 40_000),
            ], description: "Map views: centre and extent (linked map views follow)."),
            "section": Schema.object([
                "start": Schema.point("Start of the section line"), "end": Schema.point("End of the section line"),
                "through": Schema.object([
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "bearing_deg": Schema.number("Direction of the line", minimum: 0, maximum: 360),
                    "length_km": Schema.number("Length", minimum: 5, maximum: 600),
                ].merging(MCPToolbox.cellThroughProperties) { a, _ in a },
                description: "Instead of start/end: through lat/lon, or a cell (from start, else the radar)."),
                "top_km": km("Top of the section (km MSL)"), "bottom_km": km("Bottom (km MSL)"),
                "mode": Schema.string("Sampling between sweeps", enum: ["beam", "nearest", "interpolated"]),
                "slab_km": Schema.number("Half-width of a slab across the line (0 = a plane)", minimum: 0, maximum: 25),
            ], description: "Vertical section parameters."),
            "cappi": Schema.object(["height_km": km("CAPPI height (km MSL)")], description: "CAPPI parameters."),
            "max": Schema.object([
                "bottom_km": km("Layer bottom"), "top_km": km("Layer top"),
                "operator": Schema.string("Column operator (mean: dB mean of the echo gates)", enum: ["max", "mean", "min"]),
            ], description: "MAX (column maximum) parameters."),
            "echo_top": Schema.object(["threshold_dbz": Schema.number("Echo-top threshold", minimum: -10, maximum: 80)],
                                      description: "Echo-top parameters (height: beam top)."),
            "volume3d": Schema.object([
                "preset": Schema.string("Look: cores, shell (isosurfaces), hail, winter, faint, columns/zdr (ZDR), lowrho (RHOHV)",
                                        enum: presetNames),
                "mode": Schema.string("Rendering", enum: ["dvr", "mip", "isosurface"]),
                "region": Schema.object([
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "half_size_km": Schema.number("Half the box width", minimum: 5, maximum: 250),
                    "top_km": km("Box top"),
                ], required: ["lat", "lon"], description: "Box of interest; omit for the whole coverage."),
                "full_coverage": Schema.boolean("Show the whole coverage again"),
                "view": Schema.string("Canonical camera", enum: OrbitCamera.Canonical.allCases.map(\.rawValue)),
                "camera": Schema.object([
                    "azimuth_deg": Schema.number("Direction the camera looks from (degrees from north)", minimum: 0, maximum: 360),
                    "elevation_deg": Schema.number("Camera elevation above the horizon", minimum: 2, maximum: 89.5),
                    "distance_km": Schema.number("Camera distance (default: frames the box)", minimum: 0.1, maximum: 100_000),
                ], description: "Orbit camera around the box."),
                "exaggeration": Schema.number("Vertical exaggeration", minimum: 0.5, maximum: 20),
                "floor_dbz": Schema.number("Lowest value shown", minimum: -30, maximum: 80),
                "quality": Schema.string("Brick resolution", enum: ["standard", "high"]),
            ], description: "3D view parameters."),
            "settings": viewportSettingsSchema,
        ], description: "One viewport.")
        let document = Schema.object([
            "protocol": Schema.integer("Hanging protocol: 1 single PPI, 2 dual-pol 2×2, 3 quality control, 4 interrogation (PPI, CAPPI, "
                                       + "section, MAX), 5 PPI + section, 6 MPR, 7 3D quad, 8 single 3D, 9 multi-radar", minimum: 1, maximum: 9),
            "layout": Schema.string("Raw layout (keeps viewports)", enum: layoutNames),
            "focused": Schema.integer("Focused viewport", minimum: 0, maximum: 3),
            "time": Schema.time("Show the volume nearest this time."),
            "viewports": Schema.array(viewport, "Viewport changes", maxItems: 4),
            "cursor": Schema.object(["lat": Schema.latitude(), "lon": Schema.longitude(),
                                     "clear": Schema.boolean("Remove the cursor")], description: "Pinned cursor (cross-hair in every view)."),
            "overlays": Schema.object([
                "rings": Schema.boolean("Range rings"), "spokes": Schema.boolean("Azimuth spokes"),
                "smoothing": Schema.boolean("Smoothed rendering"), "cells": Schema.boolean("Cell outlines and tracks"),
                "cell_threshold_dbz": Schema.number("Cell threshold", minimum: 20, maximum: 60),
                "palettes": Schema.string("Colour palettes", enum: ["cvd_safe", "conventional"]),
                "reflectivity_range": Schema.string("Reflectivity colour range (custom: as it is)", enum: ["standard", "snow", "clear_air", "custom"]),
                "labels": Schema.string("Place names on maps: dense, normal or off", enum: MCPPlaceLabels.allCases.map(\.rawValue)),
                "lightning": Schema.object([
                    "on": Schema.boolean("Show strokes (FMI; Finland)"),
                    "window_minutes": Schema.number("± minutes; 0 = half the volume interval", minimum: 0, maximum: 60),
                    "age_colours": Schema.boolean("Colour by age"),
                ], description: "Lightning overlay (× ground, + cloud)"),
                "stations": Schema.object([
                    "on": Schema.boolean("Show (FMI; Finland)"),
                    "tolerance_minutes": Schema.number("± minutes", minimum: 1, maximum: 30),
                ], description: "Station plots: barb m/s (full 5), G gust m/s, T Td °C"),
                "isotherms": Schema.boolean("0/−10/−20 °C lines from the environment (environment tool) in sections, 3D, time–height"),
            ], description: "Overlays and display options."),
            "links": Schema.object([
                "elevation": Schema.boolean("PPI viewports show the same elevation (a sweep set in one follows in all)"),
                "camera": Schema.boolean("Map views share centre and zoom"),
                "time": Schema.boolean("Viewports show the same time"),
            ], description: "Which viewport settings are linked (the cursor is always shared). Applied before viewports."),
            // The list form's items are checked when applied (the schema is not repeated, to keep tools/list small).
            "colour_range": Schema.anyOf([colourRange, ["type": "array", "description": "Several ranges, each as above",
                                                        "items": ["type": "object"], "maxItems": 8]],
                                         "Colour range of a quantity group (every viewport showing it), e.g. "
                                         + "{\"quantity\":\"VRADDH\",\"min\":-8,\"max\":8}; clear: true returns to the default."),
            // The list form's items are checked when applied, as colour_range's are.
            "annotations": Schema.anyOf([Schema.object([
                "clear": Schema.boolean("Remove every annotation first"),
                "remove": Schema.array(Schema.string("Annotation id", maxLength: 40), "Remove these ids", maxItems: 60),
                "add": Schema.array(MCPAnnotation.schema, "Annotations to add (an existing id is replaced)", maxItems: 60),
            ]), ["type": "array", "description": "Or all of them, as get_view_state lists them", "items": ["type": "object"], "maxItems": 60]],
                                        "Your marks on every map view, kept until removed; images and loops include them."),
            "velocity": Schema.object([
                "dealiased": Schema.boolean("Show dealiased velocity (VRADDH) where velocity is shown"),
                "chain_volumes": Schema.boolean("Dealias each volume against the previous one (recomputes)"),
                "dim_low_confidence": Schema.boolean("Dim dealiased gates with confidence below 50 %"),
                "adaptive_range": Schema.boolean("Velocity colour range adapted to the dealiased field (else ±max(NI, 32) m/s)"),
                "shear_mask": Schema.string("LLSD confidence mask for ASHR/RSHR", enum: ShearConfidenceMask.allCases.map(\.rawValue)),
                "shear_kernel": Schema.string("LLSD kernel; fine: 1×0.5 km, no median, noisier",
                                              enum: ShearKernel.allCases.map(\.rawValue)),
            ], description: "Velocity mode and dealiasing options."),
            "analysis": Schema.object([
                "freezing_level_km": Schema.number("Freezing level (km MSL) for POH in the viewer's cells", minimum: -0.5, maximum: 8),
                "freezing_level_estimate": Schema.boolean("true: use each volume's melting-layer estimate instead of a set value"),
            ], description: "Analysis settings."),
            "storm_motion": Schema.anyOf([Schema.object([
                "from_deg": Schema.number("Direction the storm moves from", minimum: 0, maximum: 360),
                "speed_ms": Schema.number("Speed", minimum: 0, maximum: 200),
                "vad": Schema.boolean("Use each volume's VAD mean wind instead (only if its levels reach 4 km AGL)"),
                "model": Schema.string("From the environment (environment tool)", enum: ["bunkers_right", "bunkers_left", "mean_wind_0_6km"]),
            ]), ["enum": ["vad"]]], "Storm motion for SRV and the couplet checks (\"vad\" = vad: true); from_deg/speed_ms holds for this event only (open_event of another clears it)."),
            "settings": settingsSchema,
        ], description: "The view document (partial: only what is named changes).")
        return addingReadOnlyKeys(to: document)
    }

    /// What get_view_state reports and set_view_state does not set, by the object holding it ("[]": each item of
    /// the array). The view schema lists them as read-only and `applyView` drops them before reading, so a
    /// get_view_state document can be passed back whole (`ViewStateRoundTripTests` holds every key get_view_state
    /// gives to being one or the other); any other key is still refused.
    static let readOnlyViewKeys: [(path: [String], keys: [String])] = [
        ([], ["summary", "time_index", "time_count", "radars", "colour_ranges_set"]),  // summary: the tool result's
        (["links"], ["cursor"]),
        (["viewports", "[]"], ["requested_quantity", "time", "gate_length_m", "colour_range", "title", "low_confidence_dimmed", "message",
                               "tags", "vil", "rotation_track"]),
        (["viewports", "[]", "section"], ["length_km", "bearing_deg", "slab_operator"]),
        (["viewports", "[]", "max"], ["operator_meaning"]),
        (["viewports", "[]", "echo_top"], ["reference"]),
        (["overlays", "lightning"], ["window", "status", "in_view", "credit"]),
        (["overlays", "stations"], ["status", "in_view", "after_thinning", "credit", "front"]),
        (["analysis"], ["freezing_level"]),
        (["storm_motion"], ["label"]),
    ]

    /// `schema` with `readOnlyViewKeys` among its properties (`{"readOnly": true}`: any value, ignored).
    static func addingReadOnlyKeys(to schema: JSONValue) -> JSONValue {
        readOnlyViewKeys.reduce(schema) { schema, entry in
            updating(schema, at: entry.path[...], schema: true) { object in
                guard case .object(var o) = object, case .object(var properties)? = o["properties"] else { return object }
                for key in entry.keys {
                    assert(properties[key] == nil, "\(entry.path).\(key) is both read-only and settable")
                    properties[key] = ["readOnly": true]
                }
                o["properties"] = .object(properties)
                return .object(o)
            }
        }
    }

    /// `doc` without `readOnlyViewKeys`.
    static func withoutReadOnlyKeys(_ doc: JSONValue) -> JSONValue {
        readOnlyViewKeys.reduce(doc) { doc, entry in
            updating(doc, at: entry.path[...], schema: false) { object in
                guard case .object(var o) = object else { return object }
                for key in entry.keys { o[key] = nil }
                return .object(o)
            }
        }
    }

    /// `value` with `change` applied at `path`: in a document, through objects and every item of an array ("[]"); in
    /// a schema, through `properties`, `items` and an `anyOf`'s object alternative.
    private static func updating(_ value: JSONValue, at path: ArraySlice<String>, schema: Bool,
                                 _ change: (JSONValue) -> JSONValue) -> JSONValue {
        if schema, case .object(var o) = value, case .array(let alternatives)? = o["anyOf"] {
            o["anyOf"] = .array(alternatives.map { $0["type"]?.stringValue == "object" ? updating($0, at: path, schema: true, change) : $0 })
            return .object(o)
        }
        guard let head = path.first else { return change(value) }
        guard case .object(var o) = value else {
            if !schema, head == "[]", case .array(let items) = value {
                return .array(items.map { updating($0, at: path.dropFirst(), schema: false, change) })
            }
            return value
        }
        if schema {
            if head == "[]" {
                if let items = o["items"] { o["items"] = updating(items, at: path.dropFirst(), schema: true, change) }
            } else if case .object(var properties)? = o["properties"], let child = properties[head] {
                properties[head] = updating(child, at: path.dropFirst(), schema: true, change)
                o["properties"] = .object(properties)
            }
        } else if let child = o[head] {
            o[head] = updating(child, at: path.dropFirst(), schema: false, change)
        }
        return .object(o)
    }

    func viewTools() -> [MCPTool] {
        [
            tool("get_view_state", "Read the view",
                 """
                 Returns the whole view as one document: layout, links, each viewport's content, quantity, sweep, \
                 elevation and colour range in effect (with its source: set, adaptive or default), map centre and \
                 extent (or 3D box and camera), section line, time shown, cursor, overlays, annotations, velocity mode \
                 and storm motion, plus each viewport's title as drawn and a rotation track's maximum and swaths. The same document (or a part of it) can be \
                 passed to set_view_state or to render_image.
                 """,
                 input: Schema.object([:]), annotations: .reading) { box, _, _ in
                .data("The current view.", box.viewState())
            },
            tool("set_view_state", "Change the view",
                 """
                 Changes the view from a partial view document, e.g. {"protocol":2} (dual-pol 2×2), \
                 {"viewports":[{"index":1,"quantity":"VRADDH","elevation":0.3}]}, {"time":"2009-06-28T14:55Z"}, \
                 {"colour_range":{"quantity":"VRADDH","min":-8,"max":8}}, annotations, or a 3D box. Different sweeps \
                 for different viewports in one call turn the elevation link off; a viewport index beyond the layout \
                 picks a larger layout. Returns the resulting document and notes on anything not applied as asked.
                 """,
                 input: Self.setViewSchema, annotations: .viewing) { box, args, ctx in
                try box.checkSaveAs(args)  // a refused save_as changes nothing
                try await box.waitForLoad(.time(try box.parseTime(args["time"]?.stringValue, name: "time")), context: ctx)
                try await box.waitForViewAnalysis(args.raw, context: ctx)
                let (view, throughNotes) = try await box.resolveSectionThrough(args.raw, context: ctx)
                var notes = try throughNotes + box.applyView(view)
                if args.raw["overlays"]?["lightning"] != nil { notes += await box.settleLightning(ctx) }
                if args.raw["overlays"]?["stations"] != nil { notes += await box.settleStations(ctx) }
                var result: [String: JSONValue] = ["notes": .array(notes.map { .string($0) }), "view": box.viewState()]
                result["saved_event"] = try box.saveAsIfAsked(args)
                return .data((notes.isEmpty ? "View updated." : "View updated with notes: " + notes.joined(separator: " "))
                             + (result["saved_event"]?["name"]?.stringValue.map { " Saved as event \"\($0)\"." } ?? ""), .object(result))
            },
            tool("go_to", "Centre the view on a point",
                 """
                 Centres the map views on a point with a given extent and pins the cursor there (so probes, sections \
                 through the cursor and the 3D box follow). Sections are moved to pass through the point; a 3D view \
                 frames a 60 × 60 km box around it.
                 """,
                 input: Schema.object([
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "range_km": Schema.number("Distance from the centre to the nearest edge", minimum: 1, maximum: 1500, default: 40),
                    "pin_cursor": Schema.boolean("Pin the cursor at the point", default: true),
                 ], required: ["lat", "lon"]), annotations: .viewing) { box, args, _ in
                try box.goTo(args)
            },
            tool("set_time", "Show another time",
                 "Shows the volume nearest a UTC time (or by index in the loaded timeline, or steps forward/back). Linked viewports follow; other radars show their volume nearest that time.",
                 input: Schema.object([
                    "time": Schema.time("Time to show."),
                    "index": Schema.integer("Index in the focused radar's timeline (0 = oldest)", minimum: 0, maximum: 500),
                    "step": Schema.integer("Steps forward (+) or back (−)", minimum: -50, maximum: 50),
                    "radar": Schema.string("Radar whose timeline is used", maxLength: 40),
                 ]), annotations: .viewing) { box, args, _ in
                try box.setTime(args)
            },
            tool("run_command", "Run a viewer command",
                 """
                 Runs one command of the viewer's keyboard table (the same actions as the keys), e.g. \
                 "toggle_dealiased", "next_3d_preset", "max_layer" with argument 2, "show_content" with "cappi". \
                 Commands that open windows or dialogs are not available; use the dedicated tools for loading, \
                 time and the view document. The list of names is in the schema.
                 """,
                 input: Schema.object([
                    "name": Schema.string("Command name", enum: MCPCommandTable.entries.map(\.name)),
                    "argument": Schema.anyOf([Schema.integer("number"), Schema.string("word", maxLength: 20)],
                                             "Argument for commands that take one (see the description of the command list)"),
                 ], required: ["name"]), annotations: .viewing) { box, args, _ in
                try box.runCommand(args)
            },
        ]
    }

    // MARK: Reading

    func viewState() -> JSONValue {
        var viewports: [JSONValue] = []
        for i in model.viewports.indices {
            let state = model.viewports[i]
            var o: [String: JSONValue] = [
                "index": .int(i), "content": .string(Self.contentName(state.content)),
                "quantity": .string(state.quantity?.name),
                "radar": .string(model.radarID(i)), "composite": .bool(state.composite),
            ]
            if state.quantity == nil, let first = state.quantities.first { o["requested_quantity"] = .string(first.name) }
            if let loaded = model.loaded(i) {
                o["time"] = Self.iso(loaded.time)
                if let s = state.sweepIndex, let sweep = loaded.volume.sweeps[safe: s] {
                    o["sweep"] = .int(s)
                    o["elevation"] = .rounded(sweep.elevation, 2)
                    o["gate_length_m"] = .rounded(sweep.rangeStep, 0)
                }
            }
            if state.content.isPlanView, let camera = state.camera {
                let r = model.rect(i)
                let range = camera.metresPerPixel * Double(min(r.width, r.height)) / 2
                o["camera"] = ["lat": .rounded(camera.centre.latitude, 4), "lon": .rounded(camera.centre.longitude, 4),
                               "range_km": .rounded(range / 1000, range < 10_000 ? 3 : 1)]
            }
            switch state.content {
            case .verticalSection(let p):
                o["section"] = [
                    "start": p.start.latLon.json, "end": p.end.latLon.json, "length_km": .rounded(p.length / 1000, 1),
                    "bearing_deg": .rounded(p.bearing, 0), "bottom_km": .rounded(p.bottom / 1000, 1), "top_km": .rounded(p.top / 1000, 1),
                    "mode": .string(p.mode.title), "slab_km": .rounded(p.slabHalfWidth / 1000, 1),
                    "slab_operator": .string(p.slabOperator.title(for: state.quantity)),
                ]
            case .cappi(let p):
                o["cappi"] = ["height_km": .rounded(p.height / 1000, 2)]
            case .max(let p):
                o["max"] = ["bottom_km": .rounded(p.bottom / 1000, 1), "top_km": .rounded(p.top / 1000, 1), "operator": .string(p.operator.title),
                            "operator_meaning": .string(p.operator.title(for: state.quantity))]
            case .echoTop(let p):
                o["echo_top"] = ["threshold_dbz": .rounded(p.threshold, 0), "reference": .string(Self.displayedEchoTopReference)]
            case .vil(let p):
                o["vil"] = ["cap_dbz": .rounded(p.cap, 0)]
            case .volume3D(let p):
                var v: [String: JSONValue] = ["mode": .string(p.mode.rawValue), "preset": .string(p.preset), "quality": .string(p.quality.rawValue)]
                if let g = model.geometry3D(i), let site = model.site3D(i) {
                    // The box of interest (the whole coverage: full_coverage, no region).
                    if p.region != nil {
                        let centre = Volume3DGeometry.geoPoint(g.region.centre, site: site)
                        v["region"] = ["lat": .rounded(centre.latitude, 4), "lon": .rounded(centre.longitude, 4),
                                       "half_size_km": .rounded(g.region.halfSize / 1000, 1), "top_km": .rounded(g.region.top / 1000, 1)]
                    }
                    v["camera"] = ["azimuth_deg": .rounded(g.camera.azimuth, 0), "elevation_deg": .rounded(g.camera.elevation, 1),
                                   "distance_km": .rounded(g.camera.distance / 1000, 1)]
                    v["exaggeration"] = .rounded(g.exaggeration, 1)
                }
                v["full_coverage"] = .bool(p.region == nil)
                v["floor_dbz"] = .rounded(Self.visibleFloor(p, quantity: state.quantity), 1)
                o["volume3d"] = .object(v)
            case .rotationTrack:
                o["rotation_track"] = rotationTrackJSON(i)
            case .ppi, .hail, .hodograph:
                break
            }
            if let range = colourRangeJSON(i) { o["colour_range"] = range }
            o["settings"] = viewportSettings(i)
            if let d = model.derived[safe: i] {
                o["title"] = .string([d.title, d.detail].filter { !$0.isEmpty }.joined(separator: " — "))
                if model.lowConfidenceCandidates().contains(i) { o["low_confidence_dimmed"] = .bool(d.lowConfidenceDimmed) }
                if let message = d.message { o["message"] = .string(message) }
                if !d.tags.isEmpty { o["tags"] = .array(d.tags.map { .string($0.text) }) }
            }
            viewports.append(.object(o))
        }
        let line = model.timeline
        var motion: JSONValue = "vad"
        if case .fixed(let u, let v, let label) = model.analysis.settings.motion {
            let w = WindVector(u: u, v: v)
            motion = ["from_deg": .rounded(w.directionFrom, 0), "speed_ms": .rounded(w.speed, 1), "label": .string(label)]
        } else if case .model(let kind) = model.analysis.settings.motion {
            // From the present inputs: the analysis' own title is stale until SRV is recomputed.
            let key = model.current?.key
            let label = VolumeAnalyzer.stormMotion(.model(kind), meanWind: key.flatMap { model.analysis.analysis($0) }?.meanWind,
                                                   environment: key.flatMap { model.analysis.environment[$0] }?.motions).1
            motion = ["model": .string(Self.modelMotionWords.first { $0.value == kind }?.key ?? kind.rawValue), "label": .string(label)]
        }
        let cursor: JSONValue = model.pinned.map { ["lat": .rounded($0.cursor.point.latitude, 4), "lon": .rounded($0.cursor.point.longitude, 4)] } ?? .null
        return [
            "protocol": .int(model.protocolNumber), "layout": .string(model.layout.rawValue), "focused": .int(model.focused),
            "time": Self.iso(model.current?.time), "time_index": .int(model.currentIndex), "time_count": .int(line.count),
            "radars": .array(radarIDs.map { .string($0) }),
            "links": ["elevation": .bool(model.links.contains(.elevation)), "camera": .bool(model.links.contains(.camera)),
                      "time": .bool(model.links.contains(.time)), "cursor": true],
            "viewports": .array(viewports),
            "cursor": cursor,
            "colour_ranges_set": .array(model.rangeOverrides.sorted { $0.key.key < $1.key.key }.map { group, range in
                ["group": .string(group.key), "min": .rounded(range.lowerBound, 2), "max": .rounded(range.upperBound, 2)]
            }),
            "annotations": .array(model.userAnnotations.map(\.json)),
            "overlays": [
                "rings": .bool(model.showRings), "spokes": .bool(model.showSpokes), "smoothing": .bool(model.smoothing),
                "cells": .bool(model.analysis.settings.cellsShown), "cell_threshold_dbz": .number(model.analysis.settings.cellThreshold),
                "palettes": model.palettes == .cvdSafe ? "cvd_safe" : "conventional",
                "reflectivity_range": .string(["standard", "snow", "clear_air"][safe: (model.activeRangePreset ?? 0) - 1] ?? "custom"),
                "labels": .string(model.placeLabels.rawValue),
                "lightning": lightningState(),
                "stations": stationsState(),
                "isotherms": .bool(model.environment.preferences.isotherms),
            ],
            "velocity": [
                "dealiased": .bool(model.analysis.settings.dealiased), "chain_volumes": .bool(model.analysis.settings.chainVolumes),
                "dim_low_confidence": .bool(model.analysis.settings.dimLowConfidence),
                "adaptive_range": .bool(model.analysis.settings.adaptiveVelocityRange),
                "shear_mask": .string(model.analysis.settings.shearMask.rawValue),
                "shear_kernel": .string(model.analysis.settings.shearKernel.rawValue),
            ],
            "analysis": ["freezing_level_km": model.userFreezingLevel.map { .rounded($0 / 1000, 2) } ?? .null,
                         "freezing_level": .string(model.freezingLevelTitle())],
            "storm_motion": motion,
            "settings": viewSettings(),
        ]
    }

    // MARK: Writing

    /// Applies a (partial) view document; returns notes on what could not be applied as asked. What get_view_state
    /// only reports (`readOnlyViewKeys`) is ignored.
    func applyView(_ raw: JSONValue) throws -> [String] {
        let doc = Self.withoutReadOnlyKeys(raw)
        var notes: [String] = []
        if let n = doc["protocol"]?.intValue {
            model.applyProtocol(n)
        } else if let name = doc["layout"]?.stringValue, let layout = ViewportLayout(rawValue: name) {
            model.setLayout(layout)
        }
        // A viewport index beyond the layout: the smallest layout with enough viewports (render_image and
        // set_view_state then take the layout in the same call).
        let highest = (doc["viewports"]?.arrayValue ?? []).compactMap { $0["index"]?.intValue }.max() ?? 0
        if highest >= model.viewports.count {
            let layout: ViewportLayout = highest == 1 ? .oneByTwo : .twoByTwo
            notes.append("Viewport \(highest) does not exist in the \(model.layout.title) layout: switched to \(layout.title).")
            model.setLayout(layout)
        }
        if let l = doc["links"] {
            for (name, link) in [("elevation", ViewLinks.elevation), ("camera", .camera), ("time", .time)] {
                if let on = l[name]?.boolValue, on != model.links.contains(link) { model.toggleLink(link) }
            }
        }
        // Different explicit sweeps for different PPI viewports in one call: the elevation link would push the last
        // one to all, so it is turned off (and stays off; links.elevation=true turns it back on).
        let sweepItems = (doc["viewports"]?.arrayValue ?? []).filter { $0["sweep"] != nil || $0["elevation"] != nil }
        if sweepItems.count > 1, model.links.contains(.elevation), doc["links"]?["elevation"]?.boolValue != true {
            let asked = Set(sweepItems.map { item -> String in
                item["sweep"]?.intValue.map { "s\($0)" } ?? String(format: "e%.2f", item["elevation"]?.doubleValue ?? 0)
            })
            if asked.count > 1 {
                model.links.remove(.elevation)
                model.notify(.info)
                notes.append("Different sweeps were asked for different viewports, so the elevation link is now off "
                             + "(links.elevation = false; set it to true to link them again).")
            }
        }
        if let raw = doc["time"]?.stringValue {
            try requireData()
            guard let t = try parseTime(raw, name: "time") else { throw ToolFailure("time is empty.") }
            let radar = try radar(nil)
            if let v = model.nearestVolume(site: radar, to: t) {
                model.showVolume(key: v.key)
                if abs(v.time.timeIntervalSince(t)) > 300 {
                    notes.append("Nearest volume to \(ISOTime.string(t)) is \(ISOTime.string(v.time)).")
                }
            }
        }
        notes += try applyViewportTimes(doc)
        var requested: [(index: Int, sweep: Int)] = []
        for item in doc["viewports"]?.arrayValue ?? [] {
            notes += try applyViewport(item)
            let i = item["index"]?.intValue ?? model.focused
            if item["sweep"] != nil || item["elevation"] != nil, let s = model.viewports[safe: i]?.sweepIndex { requested.append((i, s)) }
        }
        // Exact settings after every viewport's named parts (a linked camera of a later viewport would round them).
        for item in doc["viewports"]?.arrayValue ?? [] {
            if let s = item["settings"] { notes += try applyViewportSettings(s, viewport: item["index"]?.intValue ?? model.focused) }
        }
        // A sweep asked for and then changed by a later viewport through the elevation link: say so.
        for r in requested {
            guard let now = model.viewports[safe: r.index]?.sweepIndex, now != r.sweep,
                  let volume = model.loaded(r.index)?.volume, volume.sweeps.indices.contains(now), volume.sweeps.indices.contains(r.sweep) else { continue }
            notes.append(String(format: "Viewport %d was set to sweep %d (%.2f°), not applied: it shows sweep %d (%.2f°): ", r.index, r.sweep,
                                volume.sweeps[r.sweep].elevation, now, volume.sweeps[now].elevation)
                         + (model.links.contains(.elevation) ? "the elevation link made it follow a later viewport (set links.elevation=false)."
                                                              : "the quantity is not on that sweep."))
        }
        if let n = doc["focused"]?.intValue {
            guard model.viewports.indices.contains(n) else { throw ToolFailure("focused: there are \(model.viewports.count) viewports.") }
            model.focus(n)
        }
        if let cursor = doc["cursor"] {
            if cursor["clear"]?.boolValue == true {
                model.unpin()
            } else if doc["settings"]?["cursor"] != nil {
                // As get_view_state gives it: settings.cursor below pins it exactly (also with no map view to pin through).
            } else if let lat = cursor["lat"]?.doubleValue, let lon = cursor["lon"]?.doubleValue {
                // Pinned there already (to get_view_state's 4 decimals): nothing moves (sections that follow the cursor stay).
                if let p = model.pinned?.cursor.point, abs(p.latitude - lat) <= 0.5e-4 + 1e-9, abs(p.longitude - lon) <= 0.5e-4 + 1e-9 {
                } else {
                    notes += pinCursor(GeoPoint(latitude: lat, longitude: lon))
                }
            }
        }
        if let o = doc["overlays"] {
            if let v = o["rings"]?.boolValue, v != model.showRings { model.toggleRings() }
            if let v = o["spokes"]?.boolValue, v != model.showSpokes { model.toggleSpokes() }
            if let v = o["smoothing"]?.boolValue, v != model.smoothing { model.toggleSmoothing() }
            if let p = o["palettes"]?.stringValue, (p == "cvd_safe") != (model.palettes == .cvdSafe) { model.togglePalettes() }
            if let t = o["cell_threshold_dbz"]?.doubleValue { model.setCellThreshold(t) }
            if let v = o["cells"]?.boolValue, v != model.analysis.settings.cellsShown { model.toggleCells() }
            if let r = o["reflectivity_range"]?.stringValue, let n = ["standard", "snow", "clear_air"].firstIndex(of: r) {
                model.applyRangePreset(n + 1)
            }
            if let l = o["labels"]?.stringValue.flatMap(MCPPlaceLabels.init(rawValue:)), l != model.placeLabels {
                model.placeLabels = l
                model.notify(.scene)
            }
            if let l = o["lightning"] { applyLightning(l) }
            if let st = o["stations"] { applyStations(st) }
            if let v = o["isotherms"]?.boolValue, v != model.environment.preferences.isotherms {
                model.toggleIsotherms()
                if v, model.environmentCase?.data == nil { notes.append("isotherms are on but no environment is loaded: call environment first.") }
            }
        }
        if let d = doc["velocity"]?["dealiased"]?.boolValue, d != model.analysis.settings.dealiased {
            model.analysis.settings.dealiased = d
            model.saveAnalysisSettings()
            for i in model.viewports.indices {
                if model.viewports[i].quantities == [.vradh] || model.viewports[i].quantities == [.dealiasedVelocity] {
                    model.viewports[i].quantities = [d ? .dealiasedVelocity : .vradh]
                }
                model.resolve(i, like: model.currentSweep(i))
            }
            model.rebuildDerived()
            model.notify(.all)
        }
        if let v = doc["velocity"] {
            let settings = model.analysis.settings
            if let b = v["chain_volumes"]?.boolValue, b != settings.chainVolumes { model.toggleChain() }
            if let b = v["dim_low_confidence"]?.boolValue, b != settings.dimLowConfidence { model.toggleDimLowConfidence() }
            if let b = v["adaptive_range"]?.boolValue, b != settings.adaptiveVelocityRange { model.toggleAdaptiveVelocityRange() }
            if let m = v["shear_mask"]?.stringValue.flatMap(ShearConfidenceMask.init(rawValue:)), m != settings.shearMask {
                // Cycle to it (each step recomputes once; at most two steps).
                while model.analysis.settings.shearMask != m { model.cycleShearMask() }
            }
            if let k = v["shear_kernel"]?.stringValue.flatMap(ShearKernel.init(rawValue:)), k != settings.shearKernel { model.cycleShearKernel() }
        }
        if let a = doc["analysis"] {
            if a["freezing_level_estimate"]?.boolValue == true {
                if model.userFreezingLevel != nil { model.setFreezingLevel(nil) }
            } else if let km = a["freezing_level_km"]?.doubleValue {
                model.setFreezingLevel(km * 1000)
            }
        }
        if let c = doc["colour_range"] {
            notes += try applyColourRanges(c.arrayValue ?? [c])
        }
        if let a = doc["annotations"] {
            notes += try applyAnnotations(a)
        }
        if let m = doc["storm_motion"] {
            if m == "vad" || m["vad"]?.boolValue == true {
                model.setStormMotion(.vad)
            } else if let word = m["model"]?.stringValue, let kind = Self.modelMotionWords[word] {
                model.setStormMotion(.model(kind))
                if model.environmentCase?.data == nil { notes.append("storm_motion.model needs an environment: call environment first (SRV has no motion until then).") }
            } else if let from = m["from_deg"]?.doubleValue, let speed = m["speed_ms"]?.doubleValue {
                let w = WindVector(speed: speed, directionFrom: from)
                model.setStormMotion(.fixed(u: w.u, v: w.v, label: "set by Claude"))
            } else if m.objectValue?.isEmpty == false {
                notes.append("storm_motion needs from_deg and speed_ms (or vad: true); not applied.")
            }
        }
        if let s = doc["settings"] { notes += try applyViewSettings(s) }
        model.interacting = false
        return notes
    }

    // MARK: Lightning

    /// `overlays.lightning`: the window and age colours first, then on/off (the same model calls as the keys,
    /// so the fetch starts once with the window asked for). The fetch runs in the background; the tools that
    /// render or report wait for it (`settleLightning`).
    func applyLightning(_ l: JSONValue) {
        if let m = l["window_minutes"]?.doubleValue {
            let window: Double? = m > 0 ? max(0.5, min(60, m)) : nil
            if window != model.lightning.windowMinutes { model.setLightningWindow(window) }
        }
        if let a = l["age_colours"]?.boolValue, a != model.lightning.ageColours { model.toggleLightningAgeColours() }
        if let on = l["on"]?.boolValue, on != model.lightning.shown { model.toggleLightning() }
    }

    /// The lightning overlay as get_view_state reports it.
    func lightningState() -> JSONValue {
        let status: String
        switch model.lightning.status {
        case .off: status = "off"
        case .loading: status = "loading"
        case .ready: status = "ready"
        case .noCoverage(let why): status = "no coverage: " + why
        case .failed(let why): status = "failed: " + why
        }
        // window_minutes as set_view_state takes it (0: half the volume interval); the minutes in effect in `window`.
        let automatic = String(format: "half the volume interval (%.1f min)", model.lightningWindowMinutes)
        return [
            "on": .bool(model.lightning.shown), "window_minutes": .rounded(model.lightning.windowMinutes ?? 0, 1),
            "window": .string(model.lightning.windowMinutes == nil ? automatic : "set"),
            "age_colours": .bool(model.lightning.ageColours), "status": .string(model.lightning.shown ? status : "off"),
            "in_view": model.lightning.shown ? .string(model.lightningStatusText) : .null,
            "credit": model.lightningCredits.first.map { .string($0) } ?? .null,
        ]
    }

    // MARK: Station plots

    /// `overlays.stations`: the tolerance first, then on/off (the same model calls as the key). The fetch runs in
    /// the background; the tools that render or report wait for it (`settleStations`).
    func applyStations(_ st: JSONValue) {
        if let m = st["tolerance_minutes"]?.doubleValue, m != model.stations.toleranceMinutes { model.setStationTolerance(m) }
        if let on = st["on"]?.boolValue, on != model.stations.shown { model.toggleStations() }
    }

    /// The station overlay as get_view_state reports it.
    func stationsState() -> JSONValue {
        let status: String
        switch model.stations.status {
        case .off: status = "off"
        case .loading: status = "loading"
        case .ready: status = "ready"
        case .noCoverage(let why): status = "no coverage: " + why
        case .failed(let why): status = "failed: " + why
        }
        let layer = model.stations.shown ? model.stationLayer(model.focused) : nil
        return [
            "on": .bool(model.stations.shown), "tolerance_minutes": .rounded(model.stations.toleranceMinutes, 1),
            "status": .string(model.stations.shown ? status : "off"),
            "in_view": layer.map { .string($0.legend.joined(separator: " · ")) } ?? .null,
            // Left after thinning; a plot that would cover the colour bar, a legend or the title is not drawn.
            "after_thinning": layer.map { .int($0.plots.count) } ?? .null,
            "credit": model.stationCredits.first.map { .string($0) } ?? .null,
            // The wind-shift front drawn from these observations (moderate or high reliability), if any.
            "front": model.stations.shown ? model.stationFront.map { .string($0.summary) } ?? .null : .null,
        ]
    }

    // MARK: Colour ranges

    /// Writes `colour_range` items into the model's window/level overrides (shared per quantity group).
    func applyColourRanges(_ items: [JSONValue]) throws -> [String] {
        var notes: [String] = []
        // Parse every item first: a bad one changes nothing.
        let requests = try items.map(Self.parseColourRange)
        for request in requests {
            switch request {
            case .set(let group, _, let range): model.rangeOverrides[group] = range
            case .clear(let group): model.rangeOverrides[group] = nil
            case .categorical(let quantity): notes.append("\(quantity.name) has categorical colours; its range cannot be set, so it was not applied.")
            }
        }
        model.rebuildDerived()
        model.notify(.scene)
        return notes
    }

    /// One `colour_range` item.
    enum ColourRangeRequest: Equatable {
        case set(ScaleGroup, Quantity, ClosedRange<Double>)
        case clear(ScaleGroup)
        case categorical(Quantity)
    }

    /// Parses one `colour_range` item: quantity (or `velocity` / `reflectivity`) or group, then min and max, or clear.
    static func parseColourRange(_ item: JSONValue) throws -> ColourRangeRequest {
        let quantity: Quantity
        if let name = item["quantity"]?.stringValue?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            let upper = name.uppercased()
            quantity = Quantity(upper == "VELOCITY" ? "VRADH" : upper == "REFLECTIVITY" ? "DBZH" : upper)
        } else if let g = item["group"]?.stringValue {
            guard let q = colourGroups.first(where: { $0.name == g.lowercased() })?.quantity else {
                throw ToolFailure("colour_range group \"\(g)\" is not one of " + colourGroups.map(\.name).joined(separator: ", ") + ".")
            }
            quantity = q
        } else {
            throw ToolFailure("colour_range needs quantity or group.")
        }
        let group = ScaleGroup(quantity)
        if item["clear"]?.boolValue == true { return .clear(group) }
        if QuantityFamily(quantity) == .hydroClass || QuantityFamily(quantity) == .foldNumber { return .categorical(quantity) }
        guard let lo = item["min"]?.doubleValue, let hi = item["max"]?.doubleValue, lo.isFinite, hi.isFinite else {
            throw ToolFailure("colour_range for \(quantity.name) needs min and max (or clear: true).")
        }
        guard hi > lo else { throw ToolFailure("colour_range for \(quantity.name): max must be above min.") }
        return .set(group, quantity, lo...hi)
    }

    /// The colour range viewport `i` uses, and where it comes from.
    func colourRangeJSON(_ i: Int) -> JSONValue? {
        if case .rotationTrack = model.viewports[safe: i]?.content, let scale = model.derived[safe: i]?.scale {
            // A rotation track's scale is its own (fixed, m/s/km), whatever the viewport's quantity.
            return ["min": .rounded(scale.range.lowerBound, 2), "max": .rounded(scale.range.upperBound, 2), "units": .string(scale.units),
                    "source": "fixed", "group": "rotation_track"]
        }
        guard let d = model.derived[safe: i], let scale = d.scale, let quantity = model.viewports[safe: i]?.quantity else { return nil }
        if case .hail(let p) = model.viewports[i].content {
            // A hail map's scale is its own (% or mm), not the reflectivity's.
            return ["min": .rounded(scale.range.lowerBound, 2), "max": .rounded(scale.range.upperBound, 2), "units": .string(scale.units),
                    "source": "fixed", "group": .string(p.product.rawValue)]
        }
        let source: String
        if model.rangeOverrides[ScaleGroup(quantity)] != nil {
            source = "set"
        } else if QuantityFamily(quantity) == .velocity, model.loopVelocityLimit(i) != nil {
            // One adaptive range for every frame of the loop being rendered or played.
            source = "loop"
        } else if QuantityFamily(quantity) == .velocity, model.analysis.settings.adaptiveVelocityRange,
                  let s = model.currentSweep(i), s.moments[quantity]?.sourceEncoding.dataType == "derived" {
            source = "adaptive"
        } else if QuantityFamily(quantity) == .velocity {
            source = "nyquist"
        } else {
            source = "default"
        }
        var o: [String: JSONValue] = ["min": .rounded(scale.range.lowerBound, 2), "max": .rounded(scale.range.upperBound, 2),
                                      "units": .string(scale.units), "source": .string(source),
                                      "group": .string(ScaleGroup(quantity).key)]
        if let base = d.defaultScale, base.range != scale.range {
            o["default_min"] = .rounded(base.range.lowerBound, 2)
            o["default_max"] = .rounded(base.range.upperBound, 2)
        }
        return .object(o)
    }

    /// "B VRADDH −8…8 m/s (set)" per viewport, for captions and results.
    func colourRangeTexts() -> [String] {
        model.viewports.indices.compactMap { i in
            guard let r = colourRangeJSON(i), let lo = r["min"]?.doubleValue, let hi = r["max"]?.doubleValue else { return nil }
            let letter = ["A", "B", "C", "D"][safe: i] ?? "\(i)"
            let fmt = abs(hi - lo) < 10 ? "%.1f" : "%.0f"
            let name: String
            switch model.viewports[i].content {
            case .hail(let p): name = p.product.title
            case .rotationTrack(let p): name = "ASHR track " + p.layer.title
            default:
                guard let q = model.viewports[i].quantity else { return nil }
                name = q.name
            }
            return "\(letter) \(name) " + String(format: fmt, lo) + "…" + String(format: fmt, hi) + " " + (r["units"]?.stringValue ?? "")
                + " (" + (r["source"]?.stringValue ?? "") + ")"
        }
    }

    private func applyViewport(_ item: JSONValue) throws -> [String] {
        var notes: [String] = []
        let i = item["index"]?.intValue ?? model.focused
        guard model.viewports.indices.contains(i) else {
            throw ToolFailure("Viewport \(i) does not exist; the layout has \(model.viewports.count) (set protocol or layout first).")
        }
        if let name = item["content"]?.stringValue, let product = HailProduct(rawValue: name) {
            model.showHailMap(product, viewport: i)
        } else if let name = item["content"]?.stringValue, let layer = Self.rotationLayer(name) {
            var p = RotationTrackParameters(layer: layer)
            if case .rotationTrack(let shown) = model.viewports[i].content { p.sense = shown.sense }
            model.showRotationTrack(p, viewport: i)
        } else if let name = item["content"]?.stringValue, let kind = Self.contentNames.first(where: { $0.name == name })?.kind {
            model.showContent(kind, viewport: i)
        }
        if let id = item["radar"]?.stringValue {
            let radar = try radar(id)
            model.setRadar(radar, composite: false, viewport: i)
        }
        if let composite = item["composite"]?.boolValue, composite != model.viewports[i].composite {
            guard !composite || model.isMultiRadar else { throw ToolFailure("A composite needs two or more loaded radars.") }
            model.setRadar(model.viewports[i].radar, composite: composite, viewport: i)
        }
        if let name = item["quantity"]?.stringValue {
            notes += try selectQuantity(name, viewport: i)
        }
        if let s = item["sweep"]?.intValue {
            guard let volume = model.loaded(i)?.volume, volume.sweeps.indices.contains(s) else {
                throw ToolFailure("Sweep \(s) does not exist in viewport \(i)'s volume (see sweep_summary).")
            }
            guard model.elevationOrder(i).contains(s) else {
                throw ToolFailure("Sweep \(s) does not carry \(model.viewports[i].quantity?.name ?? "the quantity") as a PPI; sweeps that do: "
                                  + model.elevationOrder(i).map(String.init).joined(separator: ", ") + ".")
            }
            model.applySweep(s, viewport: i)
        } else if let e = item["elevation"]?.doubleValue {
            guard let volume = model.loaded(i)?.volume else { throw ToolFailure("Viewport \(i) shows no volume.") }
            let candidates = model.elevationOrder(i)
            guard let best = candidates.min(by: { abs(volume.sweeps[$0].elevation - e) < abs(volume.sweeps[$1].elevation - e) }) else {
                throw ToolFailure("No PPI sweep carries \(model.viewports[i].quantity?.name ?? "the quantity").")
            }
            if abs(volume.sweeps[best].elevation - e) > 0.25 {
                notes.append(String(format: "Nearest elevation to %.2f° is %.2f° (sweep %d).", e, volume.sweeps[best].elevation, best))
            }
            model.applySweep(best, viewport: i)
        }
        if let c = item["camera"], let lat = c["lat"]?.doubleValue, let lon = c["lon"]?.doubleValue {
            guard model.viewports[i].content.isPlanView else {
                throw ToolFailure("camera applies to map views; use volume3d.camera for 3D and section for sections.")
            }
            let r = model.rect(i)
            let range = (c["range_km"]?.doubleValue ?? 40) * 1000
            let scale = range / max(1, Double(min(r.width, r.height)) / 2)
            model.setCamera(Camera(centre: GeoPoint(latitude: lat, longitude: lon),
                                   metresPerPixel: min(max(scale, Camera.scaleLimits.lowerBound), Camera.scaleLimits.upperBound)), viewport: i)
        }
        if let s = item["section"] { try applySection(s, viewport: i) }
        if let c = item["cappi"], let h = c["height_km"]?.doubleValue {
            guard case .cappi(var p) = model.viewports[i].content else { throw ToolFailure("Viewport \(i) is not a CAPPI (set content first).") }
            p.height = h * 1000
            model.updateContent(.cappi(p), viewport: i)
        }
        if let m = item["max"] {
            guard case .max(var p) = model.viewports[i].content else { throw ToolFailure("Viewport \(i) is not a MAX view (set content first).") }
            if let b = m["bottom_km"]?.doubleValue { p.bottom = b * 1000 }
            if let t = m["top_km"]?.doubleValue { p.top = t * 1000 }
            guard p.top > p.bottom else { throw ToolFailure("max.top_km must be above bottom_km.") }
            if let op = m["operator"]?.stringValue { p.operator = op == "mean" ? .mean : op == "min" ? .min : .max }
            model.updateContent(.max(p), viewport: i)
        }
        if let e = item["echo_top"], let t = e["threshold_dbz"]?.doubleValue {
            guard case .echoTop(var p) = model.viewports[i].content else { throw ToolFailure("Viewport \(i) is not an echo-top view.") }
            p.threshold = t
            model.updateContent(.echoTop(p), viewport: i)
        }
        if let v = item["volume3d"] { notes += try apply3D(v, viewport: i) }
        return notes
    }

    /// The viewer's "how to set a storm motion" and the tool's equivalent.
    static let viewerHowTo = StormMotion.howToSet
    static let claudeHowTo = "give one with set_view_state storm_motion {from_deg, speed_ms} (e.g. a tracked cell's motion from list_cells)"

    /// Quantity by name or alias; a derived quantity still being computed is shown when it arrives.
    func selectQuantity(_ name: String, viewport i: Int) throws -> [String] {
        let upper = name.uppercased()
        let chain: [Quantity]
        switch upper {
        case "REFLECTIVITY", "Z": chain = ViewerModel.reflectivityChain
        case "VELOCITY", "V": chain = Self.velocityChain
        default: chain = [Quantity(upper)]
        }
        guard let loaded = model.loaded(i) else {
            model.viewports[i].quantities = chain
            return ["Viewport \(i) shows no volume yet; \(upper) will be shown when one is loaded."]
        }
        if HangingProtocol.firstAvailable(model.effectiveChain(chain), in: loaded.volume.quantities) != nil {
            model.selectQuantity(chain, viewport: i)
            return []
        }
        if Self.derivedNames.contains(upper) || upper == "VRADDH", model.analysis.analysis(loaded.key) == nil {
            model.viewports[i].quantities = chain
            model.viewports[i].quantity = nil
            model.rebuildDerived()
            model.notify(.all)
            return ["\(upper) is still being computed (\(model.analysis.pendingCount) volume(s) queued); the viewport shows it when ready."]
        }
        if upper == "SRV", let reason = model.stormRelativeMessage(i) {
            throw ToolFailure(reason.replacingOccurrences(of: Self.viewerHowTo, with: Self.claudeHowTo))
        }
        let available = PolarSampler.orderedQuantities(Array(loaded.volume.quantities)).map(\.name).joined(separator: ", ")
        throw ToolFailure("\(upper) is not in this volume. Available: \(available).")
    }

    private func applySection(_ s: JSONValue, viewport i: Int) throws {
        guard case .verticalSection(var p) = model.viewports[i].content else {
            throw ToolFailure("Viewport \(i) is not a section (set content \"section\" first).")
        }
        if let a = s["start"], let b = s["end"], let la = a["lat"]?.doubleValue, let oa = a["lon"]?.doubleValue,
           let lb = b["lat"]?.doubleValue, let ob = b["lon"]?.doubleValue {
            p = p.with(start: GeoPoint(latitude: la, longitude: oa), end: GeoPoint(latitude: lb, longitude: ob))
        } else if let t = s["through"], let lat = t["lat"]?.doubleValue, let lon = t["lon"]?.doubleValue {
            let line = VerticalSectionParameters.through(GeoPoint(latitude: lat, longitude: lon), bearing: t["bearing_deg"]?.doubleValue ?? p.bearing,
                                                         length: (t["length_km"]?.doubleValue).map { $0 * 1000 } ?? p.length)
            p = p.with(start: line.start, end: line.end)
        }
        if let top = s["top_km"]?.doubleValue {
            p.top = top * 1000
            p.autoHeight = false
        }
        if let bottom = s["bottom_km"]?.doubleValue { p.bottom = bottom * 1000 }
        guard p.top > p.bottom + 500 else { throw ToolFailure("section.top_km must be at least 0.5 km above bottom_km.") }
        if let mode = s["mode"]?.stringValue { p.mode = mode == "beam" ? .beam : mode == "nearest" ? .nearest : .interpolated }
        if let slab = s["slab_km"]?.doubleValue { p.slabHalfWidth = slab * 1000 }
        model.viewports[i].sectionBearing = nil
        model.setSection(p, viewport: i, interactive: false)
    }

    private func apply3D(_ v: JSONValue, viewport i: Int) throws -> [String] {
        guard model.volume3DParameters(i) != nil else { throw ToolFailure("Viewport \(i) is not a 3D view (set content \"3d\" first).") }
        var notes: [String] = []
        if let preset = v["preset"]?.stringValue { model.apply3DPreset(preset, viewport: i) }
        guard var p = model.volume3DParameters(i) else { return notes }
        if v["full_coverage"]?.boolValue == true {
            p.region = nil
            p.camera = nil
            p.exaggeration = nil
        }
        if let r = v["region"], let lat = r["lat"]?.doubleValue, let lon = r["lon"]?.doubleValue {
            guard let site = model.site3D(i) else { throw ToolFailure("Viewport \(i) shows no volume.") }
            let local = Volume3DGeometry.local(GeoPoint(latitude: lat, longitude: lon), site: site)
            p.region = VolumeRegion(centre: local, halfSize: (r["half_size_km"]?.doubleValue ?? 30) * 1000, bottom: 0,
                                    top: (r["top_km"]?.doubleValue ?? 15) * 1000)
            p.camera = nil
            p.exaggeration = nil
        }
        if let mode = v["mode"]?.stringValue, let m = Volume3DMode(rawValue: mode) { p.mode = m }
        if let e = v["exaggeration"]?.doubleValue { p.exaggeration = e }
        if let f = v["floor_dbz"]?.doubleValue {
            if let shift = Self.opacityShift(showingFrom: f, p, quantity: model.viewports[i].quantity) {
                p.opacityShift = shift
            } else {
                notes.append("floor_dbz has no effect in MIP rendering; not applied.")
            }
        }
        if let q = v["quality"]?.stringValue, let quality = BrickQuality(rawValue: q) { p.quality = quality }
        model.updateContent(.volume3D(p), viewport: i)
        if let view = v["view"]?.stringValue, let canonical = OrbitCamera.Canonical(rawValue: view) {
            model.edit3D(i) { p, g in p.camera = g.camera.viewing(canonical, region: g.region, exaggeration: g.exaggeration, aspect: g.aspect) }
        }
        if let c = v["camera"] {
            model.edit3D(i) { p, g in
                var camera = OrbitCamera.framing(g.region, exaggeration: g.exaggeration, azimuth: c["azimuth_deg"]?.doubleValue ?? g.camera.azimuth,
                                                 elevation: c["elevation_deg"]?.doubleValue ?? g.camera.elevation, aspect: g.aspect)
                if let d = c["distance_km"]?.doubleValue { camera.distance = d * 1000 }
                p.camera = camera
            }
        }
        if model.loaded(i) == nil { notes.append("Viewport \(i) shows no volume; the 3D settings apply once data is loaded.") }
        return notes
    }

    /// Pins the cursor at a point through the first map view showing it.
    func pinCursor(_ point: GeoPoint) -> [String] {
        guard let i = model.viewports.indices.first(where: { model.viewports[$0].content.isPlanView && model.viewports[$0].camera != nil })
        else { return ["The cursor needs a map view (PPI, CAPPI, MAX, echo top or VIL) in the layout; not applied."] }
        model.pin(point, viewport: i)
        return model.pinned == nil ? ["The point is outside the data; no cursor pinned."] : []
    }

    // MARK: go_to, set_time

    func goTo(_ args: MCPArguments) throws -> ToolResult {
        try requireData()
        guard let point = args.point()?.geoPoint else { throw ToolFailure("lat and lon are required.") }
        let range = (args.double("range_km") ?? 40) * 1000
        var notes: [String] = []
        let plan = model.viewports.indices.filter { model.viewports[$0].content.isPlanView }
        guard let first = plan.first else {
            throw ToolFailure("The layout has no map view; set protocol 1 or a PPI viewport first.")
        }
        let r = model.rect(first)
        model.setCamera(Camera(centre: point, metresPerPixel: range / (Double(min(r.width, r.height)) / 2)), viewport: first)
        for i in plan where !model.links.contains(.camera) {
            let ri = model.rect(i)
            model.setCamera(Camera(centre: point, metresPerPixel: range / (Double(min(ri.width, ri.height)) / 2)), viewport: i)
        }
        if args.bool("pin_cursor") ?? true { notes += pinCursor(point) }
        for i in model.sectionViewports {
            guard let p = model.sectionParameters(i) else { continue }
            let line = VerticalSectionParameters.through(point, bearing: p.bearing, length: max(40_000, min(p.length, 2 * range)))
            model.setSection(p.with(start: line.start, end: line.end), viewport: i, interactive: false)
        }
        if !model.volume3DViewports.isEmpty, model.pinned != nil { model.frameRegionAroundCursor() }
        model.interacting = false
        return .data("Centred on \(String(format: "%.4f, %.4f", point.latitude, point.longitude)) (±\(Int(range / 1000)) km)."
                     + (notes.isEmpty ? "" : " " + notes.joined(separator: " ")), viewState())
    }

    func setTime(_ args: MCPArguments) throws -> ToolResult {
        let radar = try radar(args.string("radar"))
        let line = volumes(of: radar)
        if let raw = args.string("time") {
            guard let t = try parseTime(raw, name: "time"), let v = model.nearestVolume(site: radar, to: t) else {
                throw ToolFailure("No volume of \(radar) is loaded.")
            }
            model.showVolume(key: v.key)
            let offset = v.time.timeIntervalSince(t)
            return .data("Showing \(radar) at \(ISOTime.string(v.time))" + (abs(offset) >= 60 ? String(format: " (%+.0f min from the time asked)", offset / 60) : "")
                         + ".", ["time": Self.iso(v.time), "radar": .string(radar), "offset_min": .rounded(offset / 60, 1),
                                 "loaded": .string(timeSpan(line))])
        }
        if let index = args.int("index") {
            guard line.indices.contains(index) else { throw ToolFailure("index must be 0…\(line.count - 1) (\(timeSpan(line))).") }
            model.showVolume(key: line[index].key)
        } else if let step = args.int("step") {
            let current = line.firstIndex { $0.key == model.current?.key } ?? line.count - 1
            let next = max(0, min(line.count - 1, current + step))
            model.showVolume(key: line[next].key)
        } else {
            throw ToolFailure("Give time, index or step.")
        }
        return .data("Showing \(radar) at \(model.current.map { ISOTime.string($0.time) } ?? "?").",
                     ["time": Self.iso(model.current?.time), "radar": .string(radar), "loaded": .string(timeSpan(line))])
    }

    func runCommand(_ args: MCPArguments) throws -> ToolResult {
        guard let name = args.string("name"), let entry = MCPCommandTable.entries.first(where: { $0.name == name }) else {
            throw ToolFailure("Unknown command.")
        }
        let command = try entry.make(args["argument"])
        MCPCommandTable.perform(command, model: model)
        model.interacting = false
        return .data("Ran \(name)" + (model.statusMessage.isEmpty ? "." : ": \(model.statusMessage)"), viewState())
    }
}

/// The keyboard commands Claude may run: every binding-table command that acts on the model (not the ones
/// that open windows, dialogs or start loads, which have their own tools or need a person).
enum MCPCommandTable {
    struct Entry {
        var name: String
        var argument: String?
        var make: (JSONValue?) throws -> ViewerCommand
    }

    static func simple(_ name: String, _ command: ViewerCommand) -> Entry {
        Entry(name: name, argument: nil) { _ in command }
    }

    static func number(_ name: String, _ range: ClosedRange<Int>, _ make: @escaping (Int) -> ViewerCommand) -> Entry {
        Entry(name: name, argument: "\(range.lowerBound)…\(range.upperBound)") { arg in
            guard let n = arg?.intValue ?? arg?.stringValue.flatMap({ Int($0) }), range.contains(n) else {
                throw ToolFailure("\(name) needs an argument \(range.lowerBound)…\(range.upperBound).")
            }
            return make(n)
        }
    }

    static func word(_ name: String, _ words: [String: ViewerCommand]) -> Entry {
        Entry(name: name, argument: words.keys.sorted().joined(separator: "|")) { arg in
            guard let w = arg?.stringValue?.lowercased(), let command = words[w] else {
                throw ToolFailure("\(name) needs one of: \(words.keys.sorted().joined(separator: ", ")).")
            }
            return command
        }
    }

    static let entries: [Entry] = [
        word("quantity", Dictionary(uniqueKeysWithValues: QuantityKeys.table.map { (String($0.key), ViewerCommand.quantity($0.key)) })),
        simple("elevation_up", .elevationUp), simple("elevation_down", .elevationDown),
        number("elevation", 1...9) { .elevation($0) },
        simple("previous_time", .previousTime), simple("next_time", .nextTime),
        number("layout_preset", 1...9) { .layoutPreset($0) },
        simple("focus_next", .focusNext), simple("focus_previous", .focusPrevious),
        simple("reset_view", .resetView), simple("zoom_in", .zoomIn), simple("zoom_out", .zoomOut),
        simple("toggle_rings", .toggleRings), simple("toggle_smoothing", .toggleSmoothing),
        number("range_preset", 1...3) { .rangePreset($0) }, simple("reset_colour_range", .resetColourRange),
        simple("cycle_sampling_mode", .cycleSamplingMode), simple("toggle_beam_lines", .toggleBeamLines),
        simple("section_top_lower", .sectionTopLower), simple("section_top_higher", .sectionTopHigher),
        simple("auto_height", .autoHeight), simple("toggle_pseudo_fill", .togglePseudoFill), simple("cycle_sweep_set", .cycleSweepSet),
        word("sweep_set", ["all": .sweepSet(.all), "low_prf": .sweepSet(.coarseGates), "doppler": .sweepSet(.fineGates)]),
        simple("echo_top", .echoTop), simple("vil", .vil), simple("hail_map", .hailMap), simple("rotation_track", .rotationTrack),
        simple("rotation_sense", .rotationSense),
        word("show_content", Dictionary(uniqueKeysWithValues: MCPToolbox.contentNames.map {
            ($0.name, HailProduct(rawValue: $0.name).map { ViewerCommand.hailProduct($0) }
                ?? MCPToolbox.rotationLayer($0.name).map { ViewerCommand.rotationTrackLayer($0) } ?? .showContent($0.kind))
        })),
        simple("compare_sweeps", .compareSweeps), simple("sections_follow_cursor", .sectionsFollowCursor), simple("toggle_side_panels", .toggleSidePanels),
        number("max_layer", 1...4) { .maxLayer($0) },
        word("max_operator", ["max": .maxOperator(.max), "mean": .maxOperator(.mean), "min": .maxOperator(.min)]),
        word("slab_operator", ["max": .slabOperator(.max), "mean": .slabOperator(.mean), "min": .slabOperator(.min)]),
        simple("cycle_3d_mode", .cycle3DMode), simple("next_3d_preset", .next3DPreset), simple("previous_3d_preset", .previous3DPreset),
        simple("canonical_3d_view", .canonical3DView), simple("toggle_clip_plane", .toggleClipPlane),
        simple("section_clip_plane", .sectionClipPlane), simple("rotate_clip_plane", .rotateClipPlane),
        simple("frame_region", .frameRegion), simple("reset_region", .resetRegion),
        simple("exaggeration_up", .exaggerationUp), simple("exaggeration_down", .exaggerationDown),
        simple("toggle_3d_quality", .toggle3DQuality), simple("cycle_fusion", .cycleFusion), simple("toggle_3d_shadow", .toggle3DShadow),
        simple("toggle_sweep_cones", .toggleSweepCones), simple("unpin_cursor", .unpinCursor),
        word("derived", Dictionary(uniqueKeysWithValues: MCPToolbox.derivedNames.map { ($0.lowercased(), ViewerCommand.derived($0)) })),
        simple("toggle_dealiased", .toggleDealiased), simple("toggle_dealias_chain", .toggleDealiasChain),
        simple("dim_low_confidence", .dimLowConfidence), simple("dealias_panel", .dealiasPanel),
        simple("cycle_shear_mask", .cycleShearMask), simple("cycle_shear_kernel", .cycleShearKernel),
        simple("adaptive_velocity_range", .adaptiveVelocityRange),
        simple("storm_motion_from_cell", .stormMotionFromCell), simple("storm_motion_from_vad", .stormMotionFromVAD),
        simple("toggle_cells", .toggleCells), simple("cycle_cell_threshold", .cycleCellThreshold),
        simple("toggle_cell_panel", .toggleCellPanel), simple("like_with_like", .likeWithLike), simple("follow_cell", .followCell),
        simple("clear_calipers", .clearCalipers), simple("vad_panel", .vadPanel), simple("qvp_panel", .qvpPanel),
        simple("next_radar", .nextRadar), simple("previous_radar", .previousRadar), simple("toggle_composite", .toggleComposite),
        simple("next_composite_method", .nextCompositeMethod),
        // Stable argument words (not derived from the titles, which describe the method).
        word("composite_method", ["max": .compositeMethod(.max), "nearest_radar": .compositeMethod(.nearest),
                                  "lowest_beam": .compositeMethod(.lowestBeam), "weighted_mean": .compositeMethod(.mean)]),
        simple("next_composite_diagnostic", .nextCompositeDiagnostic),
        number("composite_diagnostic", 0...4) { .compositeDiagnostic($0) },
        number("composite_tolerance", 1...30) { .compositeTolerance($0) },
        simple("dual_doppler_lobes", .dualDopplerLobes), simple("toggle_radar_in_composite", .toggleRadarInComposite),
        simple("fetch_environment", .fetchEnvironment), simple("environment_panel", .environmentPanel),
        simple("toggle_isotherms", .toggleIsotherms), simple("toggle_stations", .toggleStations),
        word("storm_motion_model", ["bunkers_right": .stormMotionModel("bunkersRight"), "bunkers_left": .stormMotionModel("bunkersLeft"),
                                    "mean_wind_0_6km": .stormMotionModel("meanWind06")]),
        word("dealias_first_guess", ["off": .dealiasFirstGuess("off"), "fallback": .dealiasFirstGuess("fallback"),
                                     "override": .dealiasFirstGuess("override")]),
    ]

    /// The model-level half of `ViewerWindowController.perform` (the same calls, so keys and Claude agree). Only
    /// commands from `entries` arrive here; the `default` keeps the switch building when the key-binding table
    /// gains commands (windows, dialogs, loads and live mode are deliberately not offered).
    static func perform(_ command: ViewerCommand, model: ViewerModel) {
        let f = model.focused
        switch command {
        case .quantity(let key): model.selectQuantity(key: key)
        case .elevationUp: model.stepThirdDimension(1, viewport: f)
        case .elevationDown: model.stepThirdDimension(-1, viewport: f)
        case .elevation(let n): model.jumpToElevation(n)
        case .previousTime: model.stepVolume(-1)
        case .nextTime: model.stepVolume(1)
        case .layoutPreset(let n): model.applyProtocol(n)
        case .focusNext: model.cycleFocus(1)
        case .focusPrevious: model.cycleFocus(-1)
        case .resetView:
            if model.volume3DParameters(f) != nil { model.reset3DCamera(viewport: f) } else { model.resetView() }
        case .zoomIn: model.zoom(viewport: f, by: 1.5, aboutPixel: model.centrePixel(f))
        case .zoomOut: model.zoom(viewport: f, by: 1 / 1.5, aboutPixel: model.centrePixel(f))
        case .toggleRings: model.toggleRings()
        case .toggleSmoothing: model.toggleSmoothing()
        case .rangePreset(let n): model.applyRangePreset(n)
        case .resetColourRange: model.resetColourRange()
        case .unpinCursor: model.unpin()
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
        case .hailProduct(let product): model.showHailMap(product, viewport: f)   // show_content poh|mesh
        case .rotationTrack: model.cycleRotationTrack()
        case .rotationTrackLayer(let layer):   // show_content rotation_low|rotation_mid
            var p = RotationTrackParameters(layer: layer)
            if case .rotationTrack(let shown) = model.viewports[safe: f]?.content { p.sense = shown.sense }
            model.showRotationTrack(p, viewport: f)
        case .rotationSense: model.toggleRotationSense()
        case .showContent(let kind): model.showContent(kind, viewport: f)
        case .compareSweeps: model.compareSweeps()
        case .sectionsFollowCursor: model.toggleSectionsFollowCursor()
        case .toggleSidePanels: model.toggleSidePanels()
        case .maxLayer(let n): model.setMaxLayer(n)
        case .maxOperator(let op): model.setMaxOperator(op)
        case .slabOperator(let op): model.setSlabOperator(op)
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
        case .derived(let name): model.showDerived(name)
        case .toggleDealiased: model.toggleDealiased()
        case .toggleDealiasChain: model.toggleChain()
        case .dimLowConfidence: model.toggleDimLowConfidence()
        case .dealiasPanel: model.toggleDealiasPanel()
        case .cycleShearMask: model.cycleShearMask()
        case .cycleShearKernel: model.cycleShearKernel()
        case .adaptiveVelocityRange: model.toggleAdaptiveVelocityRange()
        case .stormMotionFromCell: model.stormMotionFromCell()
        case .stormMotionFromVAD: model.stormMotionFromVAD()
        case .toggleCells: model.toggleCells()
        case .cycleCellThreshold: model.cycleCellThreshold()
        case .toggleCellPanel: model.toggleCellPanel()
        case .likeWithLike: model.toggleLikeWithLike()
        case .followCell: model.toggleFollowCell()
        case .sectionThroughCell: model.sectionThroughSelectedCell()
        case .clearCalipers: model.clearCalipers()
        case .vadPanel:
            model.analysis.settings.vadPanel.toggle()
            model.saveAnalysisSettings()
            model.notify(.info)
        case .qvpPanel:
            model.analysis.settings.qvpPanel.toggle()
            model.saveAnalysisSettings()
            model.notify(.info)
        case .nextRadar: model.cycleRadar(1)
        case .previousRadar: model.cycleRadar(-1)
        case .toggleComposite: model.toggleComposite()
        case .nextCompositeMethod: model.cycleCompositeMethod()
        case .compositeMethod(let m): model.setCompositeMethod(m)
        case .nextCompositeDiagnostic: model.cycleCompositeDiagnostic()
        case .compositeDiagnostic(let n): model.setCompositeDiagnostic(n)
        case .compositeTolerance(let minutes): model.setCompositeTolerance(minutes: minutes)
        case .dualDopplerLobes: model.toggleDualDoppler()
        case .toggleStations: model.toggleStations()
        case .toggleRadarInComposite: model.toggleRadarInComposite()
        case .fetchEnvironment, .environmentPanel, .toggleIsotherms, .stormMotionModel, .dealiasFirstGuess:
            model.performEnvironmentCommand(command)
        default:
            // Windows, dialogs, held gestures, loading and live mode (not in `entries`), or a command added to the
            // key bindings since: logged rather than run.
            FileHandle.standardError.write(Data("radarview mcp: command \(command) is not available to Claude\n".utf8))
        }
    }
}

extension MCPToolbox {
    /// `storm_motion.model` words.
    static let modelMotionWords: [String: ModelMotionKind] = ["bunkers_right": .bunkersRight, "bunkers_left": .bunkersLeft,
                                                              "mean_wind_0_6km": .meanWind06]
}
