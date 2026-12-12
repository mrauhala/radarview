import Foundation
import RadarCore
import RadarData
import RadarMCP
import RadarModel
import RadarRender

// MARK: MCP (M7)

extension MCPToolbox {
    func sessionTools() -> [MCPTool] {
        [
            tool("open_event", "Load radar data for an event",
                 """
                 Downloads and loads the volume scans of 1–4 radars for a UTC time range (public data, cached). Name \
                 the radars (sites) or give a place / lat-lon for the nearest radars with data. Replaces what was \
                 loaded unless replace=false. Reports what loaded or is missing, the scan-type cycle and the volumes \
                 with a high-Nyquist low sweep (best low-level velocity). wait=all (default) returns when loaded; \
                 wait=first after the first volume, while loading goes on (session_status shows progress at any \
                 time). Analysis (dealiasing) then runs in the background; analysis tools wait for it.
                 """,
                 input: Schema.object([
                    "sites": Schema.array(Schema.string("Radar id", maxLength: 40), "Radar ids, e.g. [\"fikuo\"]", minItems: 1, maxItems: 4),
                    "source": Schema.string("Source id (default: national services first)", pattern: Self.sourceIDPattern),
                    "place": Schema.string("Place to pick radars for (when sites is not given)", maxLength: 100),
                    "lat": Schema.latitude(), "lon": Schema.longitude(),
                    "start": Schema.time("Start of the event."),
                    "end": Schema.time("End of the event (at most 12 h after start)."),
                    "saved": Schema.string("A saved event to open (radars, span, view)", maxLength: 120),
                    "max_radars": Schema.integer("Radars to load when picking by place", minimum: 1, maximum: 4, default: 1),
                    "max_volumes_per_radar": Schema.integer("Volume cap per radar (thinned evenly)", minimum: 1, maximum: 36,
                                                            default: EventPlanner.maximumVolumes),
                    "replace": Schema.boolean("Unload everything first", default: true),
                    "wait": Schema.string("all: return when every volume is loaded (full report). first: return after the first "
                                          + "volume with a job_id; follow the rest with session_status", enum: ["all", "first"],
                                          default: "all"),
                 ]),
                 annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: true)) { box, args, ctx in
                try await box.openEvent(args, ctx)
            },
            tool("session_status", "What is loaded",
                 """
                 Reports the mode (headless or app window), the loaded radars and times, the time shown, the layout, \
                 analysis still running, memory, live mode, the output folder, saved events, and the open_event load: volumes \
                 loaded of the total, megabytes, the volume being fetched and an ETA while it runs, its full report \
                 when done. Answers at once, also while another call (a long open_event) is running.
                 """,
                 input: Schema.object([:]), annotations: .reading, scheduling: .concurrent) { box, _, _ in
                box.sessionStatus()
            },
            tool("close_session", "Unload everything",
                 "Stops live mode and any load still running, and unloads every volume (frees memory). Downloads stay in the cache.",
                 input: Schema.object([:]), annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: true)) { box, _, _ in
                await box.cancelLoad()
                box.sessionEpoch += 1
                box.host.stopLive()
                box.model.removeAll()
                box.cellRuns.removeAll()
                box.lastEvent = nil
                return .data("Session closed: nothing is loaded.", ["loaded_volumes": 0])
            },
        ]
    }

    // MARK: open_event

    struct EventTarget {
        var source: any RadarSource
        var site: RadarSite
        var distance: Double?
        /// The place the radars were picked for (nil for named radars).
        var place: MCPPlace?
        /// Event options (a saved event's `dwd:precip`, `dmi:fullrange`).
        var options: [String] = []
    }

    func openEvent(_ args: MCPArguments, _ context: ToolContext) async throws -> ToolResult {
        // A saved event gives the radars, the span and (once loaded) the view.
        let saved = try args.string("saved").map(savedEventForOpening)
        guard let start = try saved?.start ?? parseTime(args.string("start"), name: "start"),
              let end = try saved?.end ?? parseTime(args.string("end"), name: "end", relativeTo: start, isEnd: true) else {
            throw ToolFailure("start and end are required (or saved: the name of a saved event).")
        }
        guard end > start || (saved != nil && end == start) else { throw ToolFailure("end must be after start.") }
        guard end.timeIntervalSince(start) <= 12 * 3600 else { throw ToolFailure("The range may be at most 12 hours; split longer events.") }
        let perRadar = args.int("max_volumes_per_radar") ?? EventPlanner.maximumVolumes
        let interval = DateInterval(start: start, end: end)
        let waitForAll = (args.string("wait") ?? "all") != "first"
        // A saved event's radars beyond what open_event loads (or no longer listed) are left out and said so.
        let targets: [EventTarget], leftOut: [JSONValue]
        if let saved { (targets, leftOut) = try await savedEventTargets(saved) } else { (targets, leftOut) = (try await eventTargets(args, interval: interval), []) }
        await context.progress(0, of: nil, "Listing volumes of " + targets.prefix(args.strings("sites")?.count ?? (args.int("max_radars") ?? 1))
            .map(\.site.id).joined(separator: ", ") + (args.strings("sites") == nil ? " (or the next nearest radars)" : ""))

        // A load still running (wait: first) stops first: it would otherwise keep adding volumes.
        await cancelLoad()
        if args.bool("replace") ?? true {
            sessionEpoch += 1
            host.stopLive()
            model.removeAll()
            cellRuns.removeAll()
            lastEvent = nil
        }
        // Plan every radar first so progress knows the total. Picking by place, a radar without volumes in the range
        // (not yet built, or down) is skipped for the next nearest one.
        let byPlace = saved == nil && args.strings("sites") == nil
        let wanted = byPlace ? (args.int("max_radars") ?? 1) : targets.count
        var plans: [EventLoadPlan] = []
        var skipped: [JSONValue] = []
        let place = targets.first?.place
        var candidates = targets
        var passedOver: [(distance: Double, entry: JSONValue)] = []
        if byPlace {
            // find_radars' rule: the archives of the nearest radars are listed 4 at a time in parallel, and those with no
            // volume in the range are passed over (Moore, 20 May 2013: the TDWRs, FAA and research radars nearer than
            // KTLX). A radar whose listing failed or timed out is tried below like any other.
            var kept: [EventTarget] = []
            var next = 0
            while next < candidates.count && kept.count < wanted {
                try context.checkCancellation()
                let round = Array(candidates[next..<min(next + MCPToolbox.presenceCandidates, candidates.count)])
                for (target, answer) in zip(round, await presence.check(round.map { ($0.source, $0.site) }, in: interval)) {
                    if case .noVolumes = answer {
                        let entry: JSONValue = ["site": .string(target.site.id), "reason": "no volumes in the range",
                                                "distance_km": target.distance.map { JSONValue.rounded($0 / 1000, 1) } ?? .null]
                        passedOver.append((target.distance ?? 0, entry))
                    } else {
                        kept.append(target)
                    }
                }
                next += round.count
            }
            candidates = kept + candidates[next...]
        }
        for target in candidates where plans.count < wanted {
            try context.checkCancellation()
            do {
                let request = EventRequest(source: target.source.id, place: target.site.id, start: start, end: end, options: target.options)
                let plan = try await EventPlanner.plan(request, sources: [target.source])
                let listing = try await EventPlanner.references(for: plan, maximum: perRadar)
                if byPlace, listing.references.isEmpty {
                    skipped.append(["site": .string(target.site.id), "reason": "no volumes in the range",
                                    "distance_km": target.distance.map { .rounded($0 / 1000, 1) } ?? .null])
                    continue
                }
                plans.append(EventLoadPlan(target: target, plan: plan, listing: listing, error: nil))
            } catch {
                if byPlace {
                    skipped.append(["site": .string(target.site.id), "reason": .string(RadarErrorText.describe(error)),
                                    "distance_km": target.distance.map { .rounded($0 / 1000, 1) } ?? .null])
                } else {
                    plans.append(EventLoadPlan(target: target, plan: nil, listing: nil, error: RadarErrorText.describe(error)))
                }
            }
        }
        // A storm motion set by hand for another event (no radar in common, or a span not overlapping its own) does not
        // carry over: cleared to automatic before anything loads, and said so (`ViewerModel.stormMotionForEvent`).
        let loadable = plans.filter { $0.listing != nil }.map(\.target.site.id)
        let motionCleared = loadable.isEmpty ? nil : model.stormMotionForEvent(EventScope(sites: loadable, start: start, end: end))
        let motionText = motionCleared.map { text in
            " " + text.prefix(1).uppercased() + text.dropFirst() + ": back to automatic (each volume's VAD mean wind, where deep enough)"
                + (saved?.view.map { $0["storm_motion"]?["from_deg"] != nil || $0["settings"]?["storm_motion"] != nil } == true
                    ? " until the saved event's own motion is restored with its view." : ".")
        } ?? ""
        // Only the radars passed over that are nearer than the farthest one picked (all of them when none was).
        let farthest = plans.compactMap(\.target.distance).max() ?? .infinity
        skipped = (passedOver.filter { $0.distance < farthest }.map(\.entry) + skipped)
            .sorted { ($0["distance_km"]?.doubleValue ?? 0) < ($1["distance_km"]?.doubleValue ?? 0) }
        let thinning = Self.thinningNote(plans.compactMap { p in
            p.listing.map { (site: p.target.site.id, kept: $0.references.count, total: $0.total, stride: $0.stride) }
        })
        loadCount += 1
        let job = MCPLoadJob(id: "load-\(loadCount)", start: start, end: end, sites: plans.map(\.target.site.id))
        job.total = plans.reduce(0) { $0 + ($1.listing?.references.count ?? 0) }
        job.planned = plans.flatMap { p in (p.listing?.references ?? []).map { (site: $0.siteID, time: $0.nominalTime) } }
        job.bytesBefore = model.volumes.reduce(0) { $0 + $1.gpu.byteCount }
        loadJob = job
        let viewNotes = SavedViewNotes()
        job.task = Task { [weak self] in
            await self?.runLoad(job, plans: plans, skipped: skipped, place: place)
            // wait=first: a saved event's view once its data is in (wait=all applies it below, after the analysis).
            if let self, !waitForAll, let view = saved?.view, job.state == .done { viewNotes.notes = self.applySavedView(view) }
        }

        // Follow the load: progress while it runs; return when it is over (all) or after its first volume (first).
        var lastDone = -1
        do {
            while job.isRunning, waitForAll || job.loaded == 0 {
                if job.done != lastDone {
                    await context.progress(Double(job.done), of: Double(max(job.total, 1)),
                                           "Loading " + (job.current ?? "") + " — " + job.progressText)
                    lastDone = job.done
                }
                try context.checkCancellation()
                try await Task.sleep(for: .milliseconds(150))
            }
        } catch {
            // The call was cancelled: so is its load (wait=all), as before.
            if waitForAll { await cancelLoad() }
            throw error
        }
        if job.isRunning {
            // wait=first: the first volume is in; the rest loads in the background.
            let first = model.volumes.first
            let result: JSONValue = [
                "job_id": .string(job.id), "state": "loading", "load": job.json,
                "storm_motion_cleared": motionCleared.map { .string($0) } ?? .null,
                "loaded_volumes": .int(model.volumes.count), "first_loaded": Self.iso(first?.time),
                "shown_time": Self.iso(model.current?.time), "radars_left_out": leftOut.isEmpty ? .null : .array(leftOut),
                "note": .string("Loading continues in the background. session_status shows the progress and, when it is done, "
                    + "the full report (scan types, failures, high-Nyquist sweeps). Tools that need the whole range (list_cells, "
                    + "find_couplets, column_history, render_animation) wait for it; single-volume tools use what is loaded."),
            ]
            let memory = job.memoryEstimate.map {
                String(format: " Memory for the whole load: about %.0f MB (planes about %.0f MB of the %d MB cap).",
                       Double($0) / 1_048_576, Double(job.planeEstimate ?? 0) / 1_048_576, Self.maximumSessionBytes >> 20)
            } ?? ""
            return .data("Loading \(job.total) volume(s) of \(job.sites.joined(separator: ", ")) in the background (\(job.id)); "
                         + "the first (\(first.map { ISOTime.string($0.time) } ?? "?")) is shown. \(job.progressText)." + memory + thinning
                         + Self.skippedText(skipped) + Self.leftOutText(leftOut) + motionText
                         + (saved?.view != nil ? " The saved view is applied when loading is done." : ""), result)
        }
        guard var report = job.report, job.state == .done else {
            throw ToolFailure(job.error ?? "Loading was cancelled.")
        }
        if let view = saved?.view {
            // The view's derived quantities (VRADDH) first, as set_view_state does; a slow analysis does not stop it.
            var waited: [String] = []
            do {
                try await waitForViewAnalysis(view, context: context)
            } catch let failure as ToolFailure {
                waited = [failure.message]
            }
            viewNotes.notes = waited + applySavedView(view)
        }
        await context.progress(Double(job.total), of: Double(max(job.total, 1)), "Loaded \(job.loaded) volumes")
        let lines: [String] = report["radars"]?.arrayValue?.compactMap { r in
            guard let site = r["site"]?.stringValue else { return nil }
            if let error = r["error"]?.stringValue { return "\(site) failed (\(error))" }
            return "\(site) \(r["loaded"]?.intValue ?? 0) of \(r["listed"]?.intValue ?? 0)"
        } ?? []
        var summary = "Loaded \(job.loaded) volume(s): " + lines.joined(separator: "; ") + "." + thinning + motionText
        if let motionCleared, case .object(var o) = report {
            o["storm_motion_cleared"] = .string(motionCleared)
            report = .object(o)
        }
        summary += " Analysis (dealiasing etc.) runs in the background for \(model.analysis.pendingCount) volume(s)."
        if let warning = report["warning"]?.stringValue { summary += " " + warning }
        if let warning = report["memory_warning"]?.stringValue { summary += " Memory: " + warning + "." }
        let highNI = report["radars"]?.arrayValue?.flatMap { $0["high_nyquist_low_sweep_volumes"]?.arrayValue ?? [] }.compactMap(\.stringValue) ?? []
        if !highNI.isEmpty {
            summary += " High-Nyquist low sweep (best low-level velocity) in: " + highNI.prefix(8).map { String($0.dropFirst(11)) }
                .joined(separator: ", ") + (highNI.count > 8 ? " …" : "") + "."
        }
        if let place {
            let also: [String] = place.namesakes.prefix(3).map(\.title)
            summary += "\nRadars picked for \(place.name)" + (also.isEmpty ? "." : "; other places with this name: " + also.joined(separator: "; ") + ".")
                + Self.skippedText(skipped)
        }
        if let saved, case .object(var o) = report {
            // view_applied: the whole saved view, nothing refused (what was is in view_notes, which also holds plain notes).
            let refused = viewNotes.notes.filter(Self.isRefusal)
            o["saved_event"] = ["name": .string(saved.name), "has_view": .bool(saved.view != nil),
                                "view_applied": .bool(saved.view != nil && refused.isEmpty),
                                "view_notes": .array(viewNotes.notes.map { .string($0) }), "radars_left_out": .array(leftOut)]
            summary += "\nSaved event \"\(saved.name)\" opened" + (saved.view == nil ? " (it has no saved view)."
                                                                  : refused.isEmpty ? " with its view" : " with its view in part")
                + (viewNotes.notes.isEmpty ? (saved.view == nil ? "" : ".")
                   : "; notes: " + (refused + viewNotes.notes.filter { !Self.isRefusal($0) }).prefix(4).joined(separator: " "))
                + Self.leftOutText(leftOut)
            return .data(summary, .object(o))
        }
        return .data(summary, report)
    }

    /// " Skipped nearer: tokc (7.4 km, no volumes in the range)." for the radars open_event passed over when picking by
    /// place; empty when none was.
    nonisolated static func skippedText(_ skipped: [JSONValue]) -> String {
        let items = skipped.compactMap { s -> String? in
            guard let site = s["site"]?.stringValue else { return nil }
            let km = s["distance_km"]?.doubleValue.map { String(format: "%.1f km, ", $0) } ?? ""
            return "\(site) (\(km)\(s["reason"]?.stringValue ?? "skipped"))"
        }
        return items.isEmpty ? "" : " Skipped nearer: " + items.joined(separator: "; ") + "."
    }

    /// A thinned load is never silent (the trombi case loaded 17 of 34 volumes): which radars, how many of how many,
    /// and how to get every volume. Empty when nothing was thinned; else a sentence with a leading space.
    nonisolated static func thinningNote(_ radars: [(site: String, kept: Int, total: Int, stride: Int)]) -> String {
        let thinned = radars.filter { $0.stride > 1 }
        guard !thinned.isEmpty else { return "" }
        let what = thinned.map { r in
            "\(r.site) every \(r.stride == 2 ? "2nd" : r.stride == 3 ? "3rd" : "\(r.stride)th") volume (\(r.kept) of \(r.total))"
        }
        let largest = thinned.map(\.total).max() ?? 0
        return " Thinned: " + what.joined(separator: ", ") + "; for every volume "
            + (largest <= EventPlanner.maximumVolumes ? "set max_volumes_per_radar to \(largest)."
               : "split the range into calls of at most \(EventPlanner.maximumVolumes) volumes per radar.")
    }

    struct EventLoadPlan {
        var target: EventTarget
        var plan: EventPlan?
        var listing: EventListing?
        var error: String?
    }

    /// The load of `open_event` (a task of its own, so it can outlive the call with wait=first): downloads, decodes
    /// and adds every planned volume, keeping `job` current, then writes the report (`job.report`, `lastEvent`).
    func runLoad(_ job: MCPLoadJob, plans: [EventLoadPlan], skipped: [JSONValue], place: MCPPlace?) async {
        let renderContext = model.context
        var reports: [JSONValue] = []
        var firstKey: String?
        var stoppedForMemory = false
        var cancelled = false
        for entry in plans {
            var report: [String: JSONValue] = [
                "site": .string(entry.target.site.id), "name": .string(entry.target.site.name), "source": .string(entry.target.source.id),
            ]
            if let d = entry.target.distance { report["distance_km"] = .rounded(d / 1000, 1) }
            guard let plan = entry.plan, let listing = entry.listing else {
                report["error"] = .string(entry.error ?? "not planned")
                reports.append(.object(report))
                continue
            }
            var failures: [JSONValue] = []
            var loaded: [LoadedVolume] = []
            var missingParts: [JSONValue] = []
            for reference in listing.references {
                if Task.isCancelled {
                    cancelled = true
                    break
                }
                let bytes = model.volumes.reduce(0) { $0 + $1.gpu.byteCount }
                if bytes > Self.maximumSessionBytes {
                    stoppedForMemory = true
                    break
                }
                job.current = "\(reference.siteID) \(ISOTime.string(reference.nominalTime))"
                job.fraction.set(0)
                let t0 = ContinuousClock.now
                do {
                    let gpu: GPUVolume
                    var parts: PartsSummary?
                    let fraction = job.fraction
                    if reference.isMultiPart {
                        let wasCached = await VolumeStore.shared.isCached(reference)
                        let assembled = try await VolumeLoader.assemble(reference, context: renderContext, progress: { fraction.set($0) })
                        gpu = assembled.volume
                        parts = assembled.parts
                        if let p = parts, !p.missing.isEmpty {
                            missingParts.append(["time": Self.iso(reference.nominalTime), "missing": .string(p.missingText)])
                        }
                        let size = reference.byteCount ?? 0
                        job.bytes += size
                        if !wasCached { job.downloadedBytes += size }
                    } else {
                        let fetched = try await VolumeLoader.fetch(reference, progress: { fraction.set($0) })
                        let size = ((try? FileManager.default.attributesOfItem(atPath: fetched.url.path)[.size]) as? Int) ?? reference.byteCount ?? 0
                        job.bytes += size
                        if fetched.milliseconds != nil { job.downloadedBytes += size }
                        gpu = try await VolumeLoader.decode(url: fetched.url, quantities: nil, context: renderContext,
                                                            siteID: VolumeLoader.sourceSiteID(reference)).volume
                    }
                    let volume = LoadedVolume(key: reference.id, reference: reference, gpu: gpu,
                                              timings: LoadTimings(download: nil, read: t0.duration(to: .now).milliseconds, upload: 0),
                                              attribution: SourceAttribution.text(for: reference) ?? plan.source.attribution, parts: parts)
                    if Task.isCancelled {
                        cancelled = true
                        break
                    }
                    model.add(volume, select: false)
                    loaded.append(volume)
                    job.loadedBytes += gpu.byteCount
                    job.baseBytes[volume.key] = gpu.byteCount
                    job.loaded += 1
                    // What the analysis has added to this load's volumes so far (it runs behind the load).
                    job.measureGrowth(model.volumes) { model.analysis.analysis($0) != nil }
                    job.finish(site: reference.siteID, time: reference.nominalTime)
                    if firstKey == nil {
                        firstKey = volume.key
                        // Shown at once, so a caller that returned early (wait=first) sees data.
                        model.showVolume(key: volume.key)
                    }
                } catch is CancellationError {
                    cancelled = true
                    break
                } catch {
                    if Task.isCancelled {
                        cancelled = true
                        break
                    }
                    failures.append(["time": Self.iso(reference.nominalTime), "error": .string(RadarErrorText.describe(error))])
                    job.failed += 1
                    job.finish(site: reference.siteID, time: reference.nominalTime)
                }
            }
            report["plan"] = .string(plan.resolution)
            report["listed"] = .int(listing.total)
            report["loaded"] = .int(loaded.count)
            if let first = loaded.first, let last = loaded.last {
                report["first"] = Self.iso(first.time)
                report["last"] = Self.iso(last.time)
                let gaps = zip(loaded, loaded.dropFirst()).map { $1.time.timeIntervalSince($0.time) }.sorted()
                if let median = gaps[safe: gaps.count / 2] { report["interval_min"] = .rounded(median / 60, 1) }
            }
            if listing.stride > 1 { report["thinned_every"] = .int(listing.stride) }
            if !listing.notes.isEmpty { report["notes"] = .array(listing.notes.map { .string($0) }) }
            if !failures.isEmpty { report["failed"] = .array(failures) }
            if !missingParts.isEmpty { report["incomplete_volumes"] = .array(missingParts) }
            report["scan_types"] = Self.scanTypes(loaded)
            let highNI = loaded.filter { !Self.highNyquistLowSweeps($0.volume).isEmpty }
            report["high_nyquist_low_sweep_volumes"] = .array(highNI.map { Self.iso($0.time) })
            if !highNI.isEmpty {
                report["high_nyquist_low_sweeps"] = .array(highNI.map { v in
                    ["time": Self.iso(v.time), "sweeps": .array(Self.highNyquistLowSweeps(v.volume).map { i in
                        let s = v.volume.sweeps[i]
                        return ["sweep": .int(i), "elevation_deg": .rounded(s.elevation, 2), "nyquist_ms": .rounded(s.nyquistVelocity, 1),
                                "gate_length_m": .rounded(s.rangeStep, 0), "dual_prf": .bool(Self.isDualPRF(s))]
                    })]
                })
            }
            report["attribution"] = .string(loaded.first?.attribution ?? plan.source.attribution)
            reports.append(.object(report))
            if cancelled { break }
        }
        job.current = nil
        job.finished = Date()
        if cancelled {
            job.state = .cancelled
            job.error = "The load was cancelled after \(job.loaded) of \(job.total) volumes."
            return
        }
        guard job.loaded > 0 else {
            let reasons = reports.compactMap { r -> String? in
                guard let site = r["site"]?.stringValue else { return nil }
                return "\(site): " + (r["error"]?.stringValue ?? (r["failed"]?[0]?["error"]?.stringValue ?? "no volumes"))
            }
            let skippedText = skipped.compactMap { s in s["site"]?.stringValue.map { "\($0): \(s["reason"]?.stringValue ?? "")" } }
            job.state = .failed
            job.error = "Nothing could be loaded. " + (reasons + skippedText).joined(separator: "; ")
            return
        }
        if let firstKey, model.current == nil { model.showVolume(key: firstKey) }
        let bytes = model.volumes.reduce(0) { $0 + $1.gpu.byteCount }
        var result: [String: JSONValue] = [
            "job_id": .string(job.id), "start": Self.iso(job.start), "end": Self.iso(job.end), "radars": .array(reports),
            "loaded_volumes": .int(model.volumes.count), "memory_mb": .rounded(Double(bytes) / 1_048_576, 0),
            "megabytes_read": .rounded(Double(job.bytes) / 1_048_576, 1),
            "megabytes_downloaded": .rounded(Double(job.downloadedBytes) / 1_048_576, 1),
            "load_seconds": .rounded(Date().timeIntervalSince(job.started), 1),
            "shown_time": Self.iso(model.current?.time),
            "analysis_pending": .int(model.analysis.pendingCount),
        ]
        if !skipped.isEmpty { result["skipped_radars"] = .array(skipped) }
        if let place {
            result["place"] = ["name": .string(place.name), "lat": .rounded(place.point.latitude, 4), "lon": .rounded(place.point.longitude, 4),
                               "other_places_with_this_name": place.namesakesJSON]
        }
        if stoppedForMemory {
            result["warning"] = .string("Stopped loading at the session memory cap (\(Self.maximumSessionBytes >> 30) GiB of planes) after "
                                        + "\(job.loaded) of \(job.total) volumes: the later ones are not loaded; narrow the range or set max_volumes_per_radar.")
        }
        if let warning = job.memoryWarning { result["memory_warning"] = .string(warning) }
        job.report = .object(result)
        job.state = .done
        lastEvent = .object(result)
    }

    /// PPI sweeps at or below 1° that carry velocity with a Nyquist velocity of at least 20 m/s: the sweeps where
    /// low-level velocity is least ambiguous (FMI adds a dual-PRF 0.7° sweep to some volumes only).
    /// `quantities`: per sweep, when the volume was read without its moments (a cached file's header).
    nonisolated static func highNyquistLowSweeps(_ volume: RadarVolume, quantities: [[Quantity]]? = nil, maximumElevation: Double = 1.0,
                                                 minimumNyquist: Double = 20) -> [Int] {
        volume.sweeps.indices.filter { i in
            let s = volume.sweeps[i]
            let names = quantities.flatMap { i < $0.count ? $0[i] : nil } ?? Array(s.moments.keys)
            return s.elevation <= maximumElevation + 0.05 && !SweepMatching.isBirdbath(s) && (s.nyquistVelocity ?? 0) >= minimumNyquist
                && names.contains { QuantityFamily($0).isVelocityLike }
        }
    }

    nonisolated static func highNyquistJSON(_ s: Sweep, index: Int) -> JSONValue {
        ["sweep": .int(index), "elevation_deg": .rounded(s.elevation, 2), "nyquist_ms": .finite(s.nyquistVelocity),
         "gate_length_m": .rounded(s.rangeStep, 0),
         "dual_prf": .bool((s.highPRF ?? 0) > 0 && (s.lowPRF ?? 0) > 0 && s.highPRF != s.lowPRF)]
    }

    /// The radars an event loads: named sites, or the nearest ones (with data for the range) to a place.
    func eventTargets(_ args: MCPArguments, interval: DateInterval) async throws -> [EventTarget] {
        let sourceFilter = args.string("source")
        let order = SourceCatalog.searchOrder(named: sourceFilter)
        if let ids = args.strings("sites") {
            // Named radars: sources are asked in preference order, only until one has the radar for this range.
            var listed: [String: [RadarSite]] = [:]
            var targets: [EventTarget] = []
            for id in ids {
                let folded = SiteSearch.fold(id)
                var found: EventTarget?
                for sourceID in order {
                    guard let source = RadarSources.source(id: sourceID) else { continue }
                    if listed[sourceID] == nil { listed[sourceID] = await Self.sites(of: source) ?? [] }
                    guard let site = listed[sourceID]?.first(where: { SiteSearch.fold($0.id) == folded }) else { continue }
                    if let check = SourceCatalog.retention(source.id)?.check(interval, now: Date(), sourceName: SourceCatalog.shortName(source.id)),
                       case .unavailable = check, sourceFilter == nil { continue }
                    found = EventTarget(source: source, site: site, distance: nil)
                    break
                }
                guard let found else {
                    throw ToolFailure("No source has a radar \(id)" + (sourceFilter.map { " (searched \($0))" } ?? "")
                                      + " that holds this time range. Use find_radars.")
                }
                targets.append(found)
            }
            return targets
        }
        // Only sources holding the range judge which place a shared name means.
        var catalogue: [(source: any RadarSource, sites: [RadarSite])] = []
        for id in order {
            guard let source = RadarSources.source(id: id) else { continue }
            if let check = SourceCatalog.retention(source.id)?.check(interval, now: Date(), sourceName: SourceCatalog.shortName(source.id)),
               case .unavailable = check { continue }
            if let sites = await Self.sites(of: source) { catalogue.append((source, sites)) }
        }
        let place = try resolvePlace(args, catalogue: catalogue)
        var candidates: [EventTarget] = []
        var seen = Set<String>()
        for (source, sites) in catalogue {
            if let check = SourceCatalog.retention(source.id)?.check(interval, now: Date(), sourceName: SourceCatalog.shortName(source.id)),
               case .unavailable = check { continue }
            for site in sites {
                let d = LatLon(site).distanceAndAzimuth(to: place.point).distance
                guard d <= EventPlanner.maximumDistance, !seen.contains(site.id.lowercased()) else { continue }
                seen.insert(site.id.lowercased())
                candidates.append(EventTarget(source: source, site: site, distance: d, place: place))
            }
        }
        candidates.sort { ($0.distance ?? 0) < ($1.distance ?? 0) }
        guard !candidates.isEmpty else {
            throw ToolFailure("No radar within \(Int(EventPlanner.maximumDistance / 1000)) km of \(place.name) has data for "
                              + "\(ISOTime.string(interval.start)) – \(ISOTime.string(interval.end)).")
        }
        // More than asked for: open_event skips radars without volumes in the range (KTLX is the 6th nearest to Moore).
        return Array(candidates.prefix(max(3 * MCPToolbox.presenceCandidates, (args.int("max_radars") ?? 1) + 4)))
    }

    /// Volumes grouped by scan strategy (elevation set), and the order the strategies came in.
    static func scanTypes(_ volumes: [LoadedVolume]) -> JSONValue {
        var types: [(signature: String, elevations: [Double], gates: [Double], count: Int, label: String)] = []
        var cycle: [JSONValue] = []
        for v in volumes {
            let sweeps = v.volume.sweeps
            let elevations = sweeps.map { ($0.elevation * 10).rounded() / 10 }
            let gates = sweeps.map(\.rangeStep)
            let signature = zip(elevations, gates).map { "\($0)/\($1)" }.joined(separator: ",") + "|" + v.reference.label
            if let i = types.firstIndex(where: { $0.signature == signature }) {
                types[i].count += 1
                cycle.append(.int(i))
            } else {
                types.append((signature, elevations, gates, 1, v.reference.label))
                cycle.append(.int(types.count - 1))
            }
        }
        let list: [JSONValue] = types.enumerated().map { i, t in
            var o: [String: JSONValue] = [
                "type": .int(i), "volumes": .int(t.count), "sweeps": .int(t.elevations.count),
                "elevations_deg": .array(t.elevations.map { .number($0) }),
                "gate_lengths_m": .array(Array(Set(t.gates)).sorted().map { .rounded($0, 0) }),
            ]
            if !t.label.isEmpty { o["label"] = .string(t.label) }
            return .object(o)
        }
        return ["types": .array(list), "cycle": types.count > 1 ? .array(cycle) : .null]
    }

    // MARK: session_status

    func sessionStatus() -> ToolResult {
        var radars: [JSONValue] = []
        for id in radarIDs {
            let list = volumes(of: id)
            guard let first = list.first else { continue }
            radars.append([
                "site": .string(id), "name": .string(first.volume.site.name), "source": .string(first.reference.sourceID),
                "volumes": .int(list.count), "first": Self.iso(list.first?.time), "last": Self.iso(list.last?.time),
                "analysed": .int(list.count { model.analysis.analysis($0.key) != nil }),
            ])
        }
        let bytes = model.volumes.reduce(0) { $0 + $1.gpu.byteCount }
        loadJob?.measureGrowth(model.volumes) { model.analysis.analysis($0) != nil }
        var live: JSONValue = .null
        if let session = host.liveSession {
            live = ["site": .string(session.site.id), "source": .string(session.sourceID), "connection": .string(session.connectionSummary)]
        }
        let result: JSONValue = [
            "mode": .string(host.modeName),
            "output_folder": .string(output.root.path),
            "radars": .array(radars),
            "loaded_volumes": .int(model.volumes.count),
            "shown_time": Self.iso(model.current?.time),
            "focused_viewport": .int(model.focused),
            "layout": .string(model.layout.rawValue),
            "analysis_pending": .int(model.analysis.pendingCount),
            "memory_mb": .rounded(Double(bytes) / 1_048_576, 0),
            "memory_cap_mb": .int(Self.maximumSessionBytes >> 20),
            "live": live,
            "last_event": lastEvent ?? .null,
            "load": loadJob?.json ?? .null,
            "saved_events": savedEventsSummary(),
            "environment": environmentStatus(),
        ]
        var summary = model.volumes.isEmpty ? "Nothing loaded (\(host.modeName))."
            : "\(model.volumes.count) volumes of \(radarIDs.joined(separator: ", ")) loaded (\(host.modeName)); showing "
                + (model.current.map { ISOTime.string($0.time) } ?? "nothing") + "."
        if let job = loadJob {
            switch job.state {
            case .running:
                summary += " Loading (\(job.id)): \(job.progressText)" + (job.current.map { "; fetching \($0)" } ?? "") + "."
            case .failed, .cancelled:
                summary += " The last load (\(job.id)) \(job.state.rawValue): \(job.error ?? "")"
            case .done:
                break
            }
        }
        return .data(summary, result)
    }

    // MARK: Live

    func liveTools() -> [MCPTool] {
        [
            tool("start_live", "Start live mode",
                 """
                 Follows one radar live: sweeps appear as they are published and completed volumes join the timeline \
                 (older ones drop out). Use live_status to see progress; stop_live to end it. Replaces nothing until \
                 data arrives; times are UTC.
                 """,
                 input: Schema.object([
                    "site": Schema.string("Radar id, e.g. fivih", maxLength: 40),
                    "source": Schema.string("Source id (default: national services first)", pattern: Self.sourceIDPattern),
                 ], required: ["site"]),
                 annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: true)) { box, args, _ in
                try await box.startLive(args)
            },
            tool("live_status", "Live mode status",
                 "Live mode: the radar, connection state, whether the view follows the newest data, volumes received and recent log lines (provider text, as data).",
                 input: Schema.object([:]), annotations: .reading) { box, _, _ in
                box.liveStatus()
            },
            tool("stop_live", "Stop live mode", "Stops live mode (no more downloads); loaded volumes stay.",
                 input: Schema.object([:]), annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: true)) { box, _, _ in
                box.host.stopLive()
                return .data("Live mode stopped.", ["live": false])
            },
        ]
    }

    func startLive(_ args: MCPArguments) async throws -> ToolResult {
        guard let siteID = args.string("site") else { throw ToolFailure("site is required.") }
        let folded = SiteSearch.fold(siteID)
        for id in SourceCatalog.searchOrder(named: args.string("source")) {
            guard let source = RadarSources.source(id: id), let sites = await Self.sites(of: source),
                  let site = sites.first(where: { SiteSearch.fold($0.id) == folded }) else { continue }
            let plan: LiveFeedPlan
            do {
                plan = try LiveFeedPlan.make(sourceID: source.id, site: site, dwdConfiguration: LivePreferences.dwdConfiguration())
            } catch {
                throw ToolFailure("Live mode is not available for \(site.id) via \(source.name): \(RadarErrorText.describe(error)).")
            }
            host.startLive(plan)
            return .data("Live mode started for \(site.id) (\(site.name)) via \(source.name). Data arrives over the next minutes; check live_status.",
                         ["site": .string(site.id), "source": .string(source.id),
                          "feeds": .array(plan.entries.map { ["title": .string($0.title), "detail": .string($0.detail)] })])
        }
        throw ToolFailure("No source has a radar \(siteID). Use find_radars.")
    }

    func liveStatus() -> ToolResult {
        guard let session = host.liveSession else {
            return .data("Live mode is off.", ["live": false])
        }
        let state: String = switch session.state {
        case .starting: "starting"
        case .running: "running"
        case .stopped: "stopped"
        }
        let log: [JSONValue] = session.log.suffix(8).map {
            ["time": Self.iso($0.time), "text": .string($0.text), "error": .bool($0.isError)]
        }
        let result: JSONValue = [
            "live": true, "site": .string(session.site.id), "source": .string(session.sourceID), "state": .string(state),
            "connection": .string(session.connectionSummary), "interrupted": .bool(session.isInterrupted),
            "following_newest": .bool(session.following), "volumes_completed": .int(session.completedLoads),
            "sweeps_in_current_volume": .int(session.rows.count),
            "newest_time": Self.iso(volumes(of: session.site.id).last?.time),
            "log": .array(log),
        ]
        return .data("Live \(session.site.id): \(state), \(session.connectionSummary).", result)
    }
}
