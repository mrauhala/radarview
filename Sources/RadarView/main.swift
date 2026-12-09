import AppKit

// `--fetch --help`, `--live-demo -h`: the usage of every mode, exit 0.
if CommandLine.arguments.count > 2, ["--fetch", "--live-demo"].contains(CommandLine.arguments[1]),
   CommandLine.arguments.dropFirst(2).contains(where: { $0 == "--help" || $0 == "-h" }) {
    print(CommandLineOptions.usage)
    exit(0)
}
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

if options.renderPNG != nil {
    exit(RenderPNGCommand.run(options))
}

let app = NSApplication.shared
let delegate = AppDelegate(launchFiles: options.files, latest: options.latest, snapshot: options.snapshot,
                           layout: options.layout)
delegate.openEvent = options.openEvent  // MARK: Live (M4)
app.delegate = delegate
app.setActivationPolicy(.regular)
app.appearance = NSAppearance(named: .darkAqua)
app.run()
