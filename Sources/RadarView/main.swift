import AppKit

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
for message in options.errors {
    RenderPNGCommand.printError("RadarView: \(message)")
}

if options.renderPNG != nil {
    exit(options.errors.isEmpty ? RenderPNGCommand.run(options) : 2)
}

let app = NSApplication.shared
let delegate = AppDelegate(launchFiles: options.files, latest: options.latest, snapshot: options.snapshot,
                           layout: options.layout)
delegate.openEvent = options.openEvent  // MARK: Live (M4)
app.delegate = delegate
app.setActivationPolicy(.regular)
app.appearance = NSAppearance(named: .darkAqua)
app.run()
