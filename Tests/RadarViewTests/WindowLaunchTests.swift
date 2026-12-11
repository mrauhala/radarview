import AppKit
import Foundation
import RadarCore
import RadarData
import RadarModel
import RadarRender
import Testing
@testable import RadarView

/// The window's command line: `--keys`, `--snapshot-after`, `--exit-after-snapshot`, the options a mode ignores and
/// AppKit's own arguments.
struct WindowLaunchOptionTests {
    @Test func chordsAsTheManualWritesThemAndInASCII() {
        let optShiftC = KeyChord(.character("c"), [.option, .shift])
        #expect(CommandLineOptions.keyChord("⌥⇧C") == optShiftC)
        #expect(CommandLineOptions.keyChord("⇧⌥c") == optShiftC)
        #expect(CommandLineOptions.keyChord("opt+shift+c") == optShiftC)
        #expect(CommandLineOptions.keyChord("Alt+Shift+C") == optShiftC)
        #expect(CommandLineOptions.keyChord("⌘4") == KeyChord(.character("4"), [.command]))
        #expect(CommandLineOptions.keyChord("cmd+4") == KeyChord(.character("4"), [.command]))
        #expect(CommandLineOptions.keyChord("⌘+") == KeyChord(.character("+"), [.command]))
        #expect(CommandLineOptions.keyChord("cmd++") == KeyChord(.character("+"), [.command]))
        #expect(CommandLineOptions.keyChord("V") == KeyChord(.character("v")))
        #expect(CommandLineOptions.keyChord("2") == KeyChord(.character("2")))
        #expect(CommandLineOptions.keyChord("→") == KeyChord(.right))
        #expect(CommandLineOptions.keyChord("right") == KeyChord(.right))
        #expect(CommandLineOptions.keyChord("shift+left") == KeyChord(.left, [.shift]))
        #expect(CommandLineOptions.keyChord("Space") == KeyChord(.space))
        #expect(CommandLineOptions.keyChord("Esc") == KeyChord(.escape))
        #expect(CommandLineOptions.keyChord("hyper+c") == nil, "an unknown modifier")
        #expect(CommandLineOptions.keyChord("bogus") == nil, "not one key")
    }

    @Test func keysResolveThroughTheKeyBindings() throws {
        let keys = try CommandLineOptions.keyCommands("⇧C ⌥⇧C V 2 →").get()
        #expect(keys.count == 5)
        #expect(keys[1].command == .toggleCellPanel)
        for (chord, command) in keys { #expect(KeyBindings.command(for: chord) == command, "\(chord)") }
    }

    @Test func keysThatCannotBeScriptedAreRefused() {
        func message(_ text: String) -> String? {
            if case .failure(let e) = CommandLineOptions.keyCommands(text) { return e.message } else { return nil }
        }
        #expect(message("")?.contains("expects chords") == true)
        #expect(message("V qq")?.contains("qq is not a key") == true)
        #expect(message("⌥W")?.contains("is not a key binding") == true, "held: window/level")
        // ⌥M asks for a storm motion in an alert: the launch would stop there.
        if let command = KeyBindings.command(for: KeyChord(.character("m"), [.option])) {
            #expect(CommandLineOptions.opensDialog(command))
            #expect(message("⌥M")?.contains("opens a dialog") == true)
        }
        #expect(message("⌘O")?.contains("opens a dialog") == true, "the Open panel")
        // Parsed: exit 2 before any window opens.
        let parsed = CommandLineOptions.parse(["RadarView", "--keys", "V ⌥M", "a.h5"])
        #expect(parsed.errors.count == 1)
        #expect(parsed.keys.isEmpty)
    }

    @Test func snapshotTimingNeedsASnapshot() {
        let ok = CommandLineOptions.parse(["RadarView", "--snapshot", "s.png", "--snapshot-after", "2.5", "--exit-after-snapshot",
                                           "--keys", "⌥⇧C", "a.h5"])
        #expect(ok.errors.isEmpty)
        #expect(ok.snapshotDelay == 2.5)
        #expect(ok.exitAfterSnapshot)
        #expect(ok.keys.map(\.command) == [.toggleCellPanel])
        #expect(ok.modeWarnings.isEmpty)
        #expect(CommandLineOptions.parse(["RadarView", "--snapshot-after", "2"]).errors == ["--snapshot-after needs --snapshot"])
        #expect(CommandLineOptions.parse(["RadarView", "--exit-after-snapshot"]).errors == ["--exit-after-snapshot needs --snapshot"])
        #expect(CommandLineOptions.parse(["RadarView", "--snapshot", "s.png", "--snapshot-after", "121"]).errors
            == ["--snapshot-after expects seconds (0…120)"])
        #expect(CommandLineOptions.parse(["RadarView", "--snapshot", "s.png", "--snapshot-after", "-1"]).errors.count == 1)
    }

    @Test func eachModeNamesTheOptionsItIgnores() {
        let window = CommandLineOptions.parse(["RadarView", "--layout", "2", "--zoom", "50", "--centre", "64,27", "--zoom", "60", "a.h5"])
        #expect(window.errors.isEmpty)
        #expect(window.modeWarnings == ["the window ignores --zoom, --centre: they apply to --render-png only (in the window, "
                                        + "--keys presses keys after the files load)"])
        let one = CommandLineOptions.parse(["RadarView", "--quantity", "ZDR", "a.h5"])
        #expect(one.modeWarnings.first?.contains("ignores --quantity: it applies") == true)
        let render = CommandLineOptions.parse(["RadarView", "--render-png", "o.png", "--keys", "V", "--latest", "3"])
        #expect(render.modeWarnings == ["--render-png ignores --keys, --latest: they apply to the window only"])
        let plain = CommandLineOptions.parse(["RadarView", "--layout", "5", "--snapshot", "s.png", "a.h5"])
        #expect(plain.modeWarnings.isEmpty)
    }

    /// `-MCPAllowClaudeControl YES|NO` (this run only) and AppKit's argument domain pass through with their values.
    @Test func appKitArgumentsAndTheMCPSwitchPassThrough() {
        for value in ["YES", "NO"] {
            let o = CommandLineOptions.parse(["RadarView", "-MCPAllowClaudeControl", value, "a.h5"])
            #expect(o.errors.isEmpty, "\(value)")
            #expect(o.files.map(\.lastPathComponent) == ["a.h5"], "the value is not a file")
            #expect(o.modeWarnings.isEmpty)
        }
        let appKit = CommandLineOptions.parse(["RadarView", "-NSDocumentRevisionsDebugMode", "YES", "-ApplePersistenceIgnoreState",
                                               "YES", "a.h5"])
        #expect(appKit.errors.isEmpty)
        #expect(appKit.files.map(\.lastPathComponent) == ["a.h5"])
        #expect(appKit.modeWarnings.isEmpty)
    }

    @Test func helpDocumentsTheWindowOptions() {
        for text in ["--keys \"⇧C ⌥⇧C V 2 →\"", "--snapshot-after s", "--exit-after-snapshot", "keys that open a dialog are refused"] {
            #expect(CommandLineOptions.usage.contains(text), "\(text)")
        }
    }
}

/// Window panels measured where the snapshots showed them broken.
struct WindowPanelLayoutTests {
    /// "3 volumes · 10 min" and "❚❚ 20 min/s" overlapped at the timeline's right end: the span was placed at a fixed
    /// 150 pt from the edge whatever the two labels' widths.
    @Test func timelineLabelsDoNotOverlap() {
        let start = Date(timeIntervalSince1970: 1_624_370_400)
        for width in [480.0, 716, 1280] {
            for (count, minutes, playing, mode) in [(3, 5.0, false, LoopPlayer.Mode.loop), (48, 235, true, .rock), (120, 1435, true, .loop)] {
                let view = TimelineView(frame: NSRect(x: 0, y: 0, width: width, height: TimelineView.height))
                view.state = TimelineView.State(times: (0..<count).map { start.addingTimeInterval(Double($0) * minutes * 60) },
                                                current: count - 1, loop: 0..<count, isPlaying: playing, mode: mode)
                let labels = view.rightLabels()
                guard let span = labels.span else {
                    Issue.record("no span label")
                    continue
                }
                #expect(span.frame.maxX + 8 <= labels.loop.frame.minX, "\(width) pt, \(span.text) / \(labels.loop.text)")
                #expect(labels.loop.frame.maxX <= width)
                #expect(span.frame.minX >= 158, "after the date at the left")
            }
        }
    }

    /// A plain NSTableView put 17 pt between columns: MESH, Vrot and Motion fell outside the 430 pt panel and the
    /// headers were cut ("Ra…", "Max…").
    @Test func cellTableColumnsFitThePanel() {
        let panel = CellPanel(frame: NSRect(x: 0, y: 0, width: AnalysisPanelStack.width, height: 400))
        panel.layoutSubtreeIfNeeded()
        let columns = panel.table.tableColumns
        #expect(columns.map(\.identifier.rawValue) == CellPanel.columns.map(\.id))
        let total = columns.reduce(0) { $0 + $1.width + panel.table.intercellSpacing.width }
        #expect(total <= AnalysisPanelStack.width + 0.5, "\(total) pt")
        for (column, spec) in zip(columns, CellPanel.columns) {
            #expect(column.width >= spec.width - 0.5 || spec.id == "motion", "\(spec.id) \(column.width)")
            let title = (spec.title.trimmingCharacters(in: .whitespaces) as NSString).size(withAttributes: [.font: CellPanel.headerFont])
            #expect(title.width + 6 <= spec.width, "header \(spec.title) \(title.width) pt in \(spec.width)")
        }
        // With scroll bars always shown, the last column gives up the scroller's width: a motion still fits.
        let scroller = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        let motion = ("338° 47 m/s" as NSString).size(withAttributes: [.font: CellPanel.cellFont]).width
        #expect(motion + 4 <= (CellPanel.columns.last?.width ?? 0) - scroller, "motion \(motion) pt, scroller \(scroller) pt")
    }

    /// In a short window the cursor readout (every quantity at the gate) ran past the map over the timeline and the
    /// status bar.
    @Test func cursorReadoutEndsAboveTheMapFoot() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 716, height: 328))
        let map = NSView()
        let probe = ProbePanel()
        for v in [map, probe] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            map.topAnchor.constraint(equalTo: content.topAnchor),
            map.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            map.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            map.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -54),
        ] + ViewerWindowController.probePanelConstraints(probe, over: map, titleStrip: 22))
        let lines = (0..<40).map {
            ProbeLine(letter: "A", quantity: "Q\($0)", value: "\($0).0", context: "0.3°", isSource: $0 == 0, hasValue: true)
        }
        probe.show(ProbeReport(cursor: Cursor4D(point: GeoPoint(latitude: 64.8, longitude: 26.3)), pinned: false, lines: lines,
                               sample: nil, sampleLetter: nil))
        content.layoutSubtreeIfNeeded()
        #expect(!probe.isHidden)
        #expect(probe.frame.minY >= map.frame.minY + 10 - 0.5, "probe \(probe.frame) over map \(map.frame)")
        #expect(probe.frame.maxY <= map.frame.maxY - 22 - 10 + 0.5)
    }
}

/// The default section is placed for the volume shown, whichever of the command line's files finished loading first.
struct ProvisionalSectionTests {
    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/fmi-convective")
    static let early = directory.appendingPathComponent("202106221400_fiuta_PVOL.h5")
    static let late = directory.appendingPathComponent("202106221410_fiuta_PVOL.h5")

    private static func loaded(_ url: URL, context: RenderContext) throws -> LoadedVolume {
        LoadedVolume(key: url.path, reference: .local(url), gpu: try GPUVolume.upload(try ODIMReader.read(url: url), context: context),
                     timings: LoadTimings(download: nil, read: 0, upload: 0), attribution: nil)
    }

    private static func sections(_ model: ViewerModel) -> [VerticalSectionParameters?] {
        model.sectionViewports.map { model.sectionParameters($0) }
    }

    @Test(.requiresMetal, .requiresFixtures("fmi-convective/202106221400_fiuta_PVOL.h5", "fmi-convective/202106221410_fiuta_PVOL.h5"))
    func sectionFollowsTheShownVolumeWhateverFinishedFirst() throws {
        let context = try RenderContext()
        let early = try Self.loaded(Self.early, context: context)
        let late = try Self.loaded(Self.late, context: context)
        func model() -> ViewerModel {
            let m = ViewerModel(context: context, persists: false)
            m.setDrawable(size: SIMD2(1600, 1000), scale: 1)
            m.applyProtocol(5)
            return m
        }
        // The newest (selected) volume first: its section.
        let expected = model()
        expected.add(late, select: true)
        expected.add(early, select: false)
        let wanted = Self.sections(expected)
        #expect(wanted.count == 1 && wanted[0] != nil)

        // The older one finishes first and fills the views; the newest arrives and is shown: the same section.
        let window = model()
        window.add(early, select: false)
        let provisional = Self.sections(window)
        window.add(late, select: true)
        #expect(window.current?.key == late.key)
        #expect(Self.sections(window) == wanted)
        #expect(provisional != wanted, "the fixture's two volumes place different sections (else this test proves nothing)")

        // --render-png: every file fills the empty views (select: false), then the newest is shown.
        let render = model()
        render.add(early, select: false)
        render.add(late, select: false)
        render.showVolume(at: render.timeline.count - 1)
        #expect(Self.sections(render) == wanted)

        // A section moved before the newest arrives stays where it was put.
        let moved = model()
        moved.add(early, select: false)
        let i = moved.sectionViewports[0]
        let p = try #require(moved.sectionParameters(i))
        let own = p.with(start: GeoPoint(latitude: 64.6, longitude: 26.0), end: GeoPoint(latitude: 64.9, longitude: 27.5))
        moved.viewports[i].content = .verticalSection(own)
        moved.add(late, select: true)
        #expect(moved.sectionParameters(i) == own)

        // Stepping back later does not move the line (an auto-height top may re-fit).
        window.showVolume(at: 0)
        #expect(Self.sections(window).map { $0.map { [$0.start, $0.end] } } == wanted.map { $0.map { [$0.start, $0.end] } })
    }
}
