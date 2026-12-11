import Foundation
import RadarData
import RadarMCP

// MARK: MCP (M7)

/// `RadarView --mcp [--headless | --attach] [--output-dir DIR] [--socket PATH]`: the MCP server on stdin/stdout.
///
/// - default: when the RadarView app is running with "Allow Claude to Control This Window" on, bridge to it
///   (Claude drives the window the user sees); otherwise run headless.
/// - `--headless`: always run a private, windowless viewer (offscreen rendering).
/// - `--attach`: only bridge to the app; fail with a readable message when it is not listening.
/// - `--socket PATH`: the app's socket to bridge to (default: the one in Application Support).
///
/// stdout carries only protocol messages: the real stdout is kept for the transport and descriptor 1 is pointed
/// at stderr, so a stray `print` anywhere cannot corrupt the stream. Exits when the client closes stdin.
enum MCPCommand {
    static let version = RadarViewVersion.current
    static let usage = "usage: RadarView --mcp [--headless | --attach] [--output-dir DIR] [--socket PATH]"

    static func serverInfo() -> ServerInfo {
        ServerInfo(name: "radarview", title: "RadarView weather radar", version: version)
    }

    static func makeServer(toolbox: MCPToolbox, gate: SerialGate = SerialGate()) -> MCPServer {
        MCPServer(info: serverInfo(), instructions: MCPInstructions.server, tools: toolbox.tools(),
                  prompts: [MCPInstructions.investigateReport], gate: gate, logger: { MCPLog.write($0) })
    }

    /// The window's own session writes the files (its output directory: ~/Pictures/RadarView unless the app was
    /// started otherwise), so an `--output-dir` given to the bridge has no effect: said on stderr, not ignored silently.
    static func attachWarning(outputDir: String?) -> String? {
        guard let outputDir else { return nil }
        return "warning: --output-dir \(outputDir) is ignored when attached to the app window: images and files go to the app's "
            + "output directory (~/Pictures/RadarView unless RADARVIEW_MCP_OUTPUT_DIR was set for the app). Use --headless to write to "
            + "\(outputDir)."
    }

    static func run(_ arguments: [String]) -> Int32 {
        var mode = "auto"
        var outputDir: String?
        var socketPath: String?
        var i = 0
        while i < arguments.count {
            switch arguments[i] {
            case "--headless": mode = "headless"
            case "--attach": mode = "attach"
            case "--output-dir" where i + 1 < arguments.count:
                i += 1
                outputDir = arguments[i]
            case "--socket" where i + 1 < arguments.count:
                i += 1
                socketPath = arguments[i]
            case "--help", "-h":
                MCPLog.write(usage)
                return 0
            default:
                MCPLog.write("unknown argument \(arguments[i]); \(usage)")
                return 2
            }
            i += 1
        }
        signal(SIGPIPE, SIG_IGN)
        let protocolOut = dup(STDOUT_FILENO)
        guard protocolOut >= 0 else {
            MCPLog.write("cannot duplicate stdout")
            return 1
        }
        dup2(STDERR_FILENO, STDOUT_FILENO)

        let path = socketPath ?? (try? UnixSocket.defaultPath())
        if mode != "headless", let path {
            do {
                if let fd = try UnixSocket.connect(path) {
                    MCPLog.write("attached to the RadarView window (\(path))")
                    if let warning = attachWarning(outputDir: outputDir) { MCPLog.write(warning) }
                    UnixSocket.bridge(socket: fd, input: STDIN_FILENO, output: protocolOut)
                    return 0
                }
            } catch {
                MCPLog.write(error.localizedDescription)
            }
        }
        if mode == "attach" {
            MCPLog.write(UnixSocket.SocketError.notRunning(path ?? "the RadarView socket").localizedDescription)
            return 1
        }

        let host: HeadlessMCPHost
        do {
            host = try HeadlessMCPHost()
        } catch {
            MCPLog.write("cannot start the offscreen renderer: \(error)")
            return 1
        }
        let output = MCPToolbox.outputDirectory(argument: outputDir)
        MCPLog.write("headless server; images go to \(output.root.path)")
        let toolbox = MCPToolbox(host: host, output: output)
        let server = makeServer(toolbox: toolbox)
        let transport = FileDescriptorTransport(readFD: STDIN_FILENO, writeFD: protocolOut, closesDescriptors: false)
        final class Done { var value = false }
        let done = Done()
        Task {
            await server.run(transport)
            done.value = true
        }
        // The main run loop must turn: the model, live-mode timers and main-actor tool handlers live on it.
        while !done.value {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
        host.stopLive()
        withExtendedLifetime(toolbox) {}
        return 0
    }
}
