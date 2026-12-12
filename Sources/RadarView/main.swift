import AppKit

// Window launch timings (`--snapshot` prints them): the clock starts here.
_ = LaunchTiming.start
// `--fetch --help`, `--live-demo -h`: the usage of every mode, exit 0.
if CommandLine.arguments.count > 2, ["--fetch", "--live-demo"].contains(CommandLine.arguments[1]),
   CommandLine.arguments.dropFirst(2).contains(where: { $0 == "--help" || $0 == "-h" }) {
    print(CommandLineOptions.usage)
    exit(0)
}
// The user's own archives (sources.json, Settings ▸ Sources) take part in every mode below.
CustomSourcesFile.load(reportProblems: true)
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--fetch" {
    exit(FetchCommand.run(Array(CommandLine.arguments.dropFirst(2))))
}
// MARK: Live (M4)
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--live-demo" {
    exit(LiveDemoCommand.run(Array(CommandLine.arguments.dropFirst(2))))
}
// MARK: MCP (M7)
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--mcp" {
    exit(MCPCommand.run(Array(CommandLine.arguments.dropFirst(2))))
}

let options = CommandLineOptions.parse(CommandLine.arguments)
if options.help {
    print(CommandLineOptions.usage)
    exit(0)
}
if options.version {
    print("RadarView \(MCPCommand.version)")
    exit(0)
}
// A mistyped option or value stops here: no window opens and nothing is rendered.
if !options.errors.isEmpty {
    for message in options.errors { RenderPNGCommand.printError("RadarView: \(message)") }
    RenderPNGCommand.printError("RadarView --help lists the options.")
    exit(2)
}

// Saved events: `--list-saved` prints them; `--open-saved` with a name that does not exist stops here.
if options.listSaved { exit(SavedEventsCommand.list()) }
if let name = options.openSaved, let error = SavedEventsCommand.checkOpen(name) {
    RenderPNGCommand.printError("RadarView: \(error)")
    exit(2)
}

// Options the chosen mode does not act on are named (the run goes on).
for warning in options.modeWarnings { RenderPNGCommand.printError("RadarView: warning: \(warning)") }

if options.renderPNG != nil {
    exit(RenderPNGCommand.run(options))
}

let app = NSApplication.shared
let delegate = AppDelegate(launchFiles: options.files, latest: options.latest, layout: options.layout,
                           script: LaunchScript(keys: options.keys.map(\.command), snapshot: options.snapshot,
                                                delay: options.snapshotDelay, exitAfterSnapshot: options.exitAfterSnapshot))
delegate.openEvent = options.openEvent  // MARK: Live (M4)
delegate.openSaved = options.openSaved
app.delegate = delegate
CustomSourcesFile.startWatching()
app.setActivationPolicy(.regular)
app.appearance = NSAppearance(named: .darkAqua)
app.run()
