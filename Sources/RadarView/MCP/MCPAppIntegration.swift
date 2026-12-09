import AppKit
import Foundation
import RadarMCP

// MARK: MCP (M7)

/// Lets Claude drive the app window: RadarView ▸ "Allow Claude to Control This Window" (off by default,
/// remembered) listens on a Unix socket in ~/Library/Application Support/RadarView (0600, same-user peers only);
/// `RadarView --mcp` bridges a client's stdio to it. Each connection is its own MCP session; all sessions share
/// one toolbox and run their tool calls one at a time against the window's model.
final class MCPAppIntegration: NSObject {
    static let defaultsKey = "MCPAllowClaudeControl"
    private(set) static var shared: MCPAppIntegration?

    private weak var viewer: ViewerWindowController?
    private var listener: UnixSocketServer?
    private var toolbox: MCPToolbox?
    private let gate = SerialGate()
    private var sessions: [ObjectIdentifier: (server: MCPServer, transport: FileDescriptorTransport)] = [:]
    private var menuItem: NSMenuItem?

    private init(viewer: ViewerWindowController) {
        self.viewer = viewer
    }

    static func install(viewer: ViewerWindowController) {
        guard shared == nil else { return }
        let integration = MCPAppIntegration(viewer: viewer)
        shared = integration
        integration.addMenuItem()
        NotificationCenter.default.addObserver(integration, selector: #selector(willTerminate(_:)),
                                               name: NSApplication.willTerminateNotification, object: nil)
        if UserDefaults.standard.bool(forKey: defaultsKey) { integration.setEnabled(true, quiet: true) }
    }

    private func addMenuItem() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        let item = NSMenuItem(title: "Allow Claude to Control This Window", action: #selector(toggle(_:)), keyEquivalent: "")
        item.target = self
        item.toolTip = "Lets Claude (via `RadarView --mcp`) change this window's view, load public radar data and save images "
            + "to ~/Pictures/RadarView. Only processes of your user account can connect."
        let quit = appMenu.items.lastIndex { $0.keyEquivalent == "q" } ?? appMenu.items.count
        let at = quit > 0 && appMenu.items[quit - 1].isSeparatorItem ? quit - 1 : quit
        appMenu.insertItem(.separator(), at: at)
        appMenu.insertItem(item, at: at + 1)
        menuItem = item
    }

    @objc private func toggle(_ sender: Any?) {
        setEnabled(listener == nil, quiet: false)
    }

    private func setEnabled(_ enabled: Bool, quiet: Bool) {
        if enabled {
            do {
                let path = try UnixSocket.defaultPath()
                listener = try UnixSocketServer(path: path) { [weak self] fd in
                    Task { @MainActor in self?.accept(fd) }
                }
                if !quiet { viewer?.model.note("Claude may now control this window (RadarView --mcp)", duration: 5) }
            } catch {
                listener = nil
                viewer?.model.note("Claude control not available: \(error.localizedDescription)", isError: true, duration: 6)
            }
        } else {
            listener?.stop()
            listener = nil
            // Revoked: the calls in flight stop (not just the connections), and so does a background load.
            for session in sessions.values {
                Task { await session.server.shutdown(reason: "Claude control was turned off") }
                session.transport.close()
            }
            sessions.removeAll()
            if let toolbox { Task { @MainActor in await toolbox.cancelLoad() } }
            if !quiet { viewer?.model.note("Claude control off") }
        }
        // Remembered only when the user flips the switch (a launch argument such as `-MCPAllowClaudeControl YES`
        // enables it for that run without being saved).
        if !quiet { UserDefaults.standard.set(listener != nil, forKey: Self.defaultsKey) }
        menuItem?.state = listener != nil ? .on : .off
    }

    private func accept(_ fd: Int32) {
        guard let viewer, listener != nil else {
            close(fd)
            return
        }
        let toolbox = self.toolbox ?? MCPToolbox(host: WindowMCPHost(viewer: viewer), output: MCPToolbox.outputDirectory(argument: nil))
        self.toolbox = toolbox
        let server = MCPCommand.makeServer(toolbox: toolbox, gate: gate)
        let transport = FileDescriptorTransport(readFD: fd, writeFD: fd, closesDescriptors: true)
        let id = ObjectIdentifier(transport)
        sessions[id] = (server, transport)
        viewer.model.note("Claude connected: it can change this window's view")
        Task { @MainActor [weak self] in
            // Returns once the client has gone (or control was turned off) and its calls have stopped.
            await server.run(transport)
            self?.sessions[id] = nil
            self?.viewer?.model.note("Claude disconnected")
        }
    }

    @objc private func willTerminate(_ notification: Notification) {
        listener?.stop()
        listener = nil
    }
}
