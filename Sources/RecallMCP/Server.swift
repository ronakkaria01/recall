import Foundation
import RecallCore

/// A Model Context Protocol server over stdio: one JSON-RPC message per line. There is no network listener, so only the program that started it can talk to it.
struct Server {
    static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    let readOnly: Bool
    let store: () throws -> Store
    private var tools: [Tool] { Tools.all.filter { $0.readOnly || !readOnly } }

    init(readOnly: Bool = false, store: @escaping () throws -> Store) {
        self.readOnly = readOnly
        self.store = store
    }

    /// Returns the reply, or nil for notifications, which never get one.
    func handle(_ line: String) -> String? {
        guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? JSON
        else { return reply(NSNull(), error: -32700, "Invalid JSON.") }
        guard let id = message["id"], !(id is NSNull) else { return nil }
        guard id is String || id is NSNumber, let method = message["method"] as? String else {
            return reply(NSNull(), error: -32600, "Invalid request.")
        }
        let parameters = message["params"] as? JSON ?? [:]
        switch method {
        case "initialize":
            let requested = parameters["protocolVersion"] as? String ?? ""
            return reply(
                id,
                [
                    "protocolVersion": Self.versions.contains(requested)
                        ? requested : Self.versions[0], "capabilities": ["tools": JSON()],
                    "serverInfo": ["name": "recall", "version": "1.0.0"],
                    "instructions":
                        "Recall is the user's local reminder and automation scheduler. Tasks run from a background service on this Mac, so they fire after this session ends. Use relative times such as +3d when the user speaks relatively, and get_scheduler_status when you need the current time. Find a task's id with search_tasks or list_tasks before changing it. Tasks that run something need the user's approval in the Recall app; say so and do not try to work around it.",
                ])
        case "ping": return reply(id, JSON())
        case "tools/list":
            return reply(
                id,
                [
                    "tools": tools.map {
                        [
                            "name": $0.name, "description": $0.description,
                            "inputSchema": $0.schema,
                            "annotations": [
                                "readOnlyHint": $0.readOnly,
                                "destructiveHint": $0.name == "delete_task", "openWorldHint": false,
                            ],
                        ] as JSON
                    }
                ])
        case "tools/call":
            guard let tool = tools.first(where: { $0.name == parameters["name"] as? String }) else {
                return reply(id, error: -32602, "Unknown tool.")
            }
            do {
                let arguments = parameters["arguments"] ?? JSON()
                try Schema.validate(arguments, tool.schema)
                let result = try tool.run(try store(), arguments as? JSON ?? [:])
                return reply(id, content(text(result), isError: false))
            } catch { return reply(id, content(error.localizedDescription, isError: true)) }
        default: return reply(id, error: -32601, "Unknown method \(method).")
        }
    }

    private func content(_ text: String, isError: Bool) -> JSON {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }

    private func text(_ value: Any) -> String {
        (try? JSONSerialization.data(
            withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])).map {
                String(decoding: $0, as: UTF8.self)
            } ?? "{}"
    }

    private func reply(_ id: Any, _ result: JSON) -> String {
        text(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func reply(_ id: Any, error code: Int, _ message: String) -> String {
        text(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }
}

@main
enum RecallMCP {
    static func main() {
        // Installed as a link named `recall`, the same program is the terminal command.
        if (CommandLine.arguments[0] as NSString).lastPathComponent == "recall" {
            return Terminal.main()
        }
        // Claude Code closing the pipe is a normal way to stop.
        signal(SIGPIPE, SIG_IGN)
        var open: Store?
        let server = Server(readOnly: CommandLine.arguments.contains("--read-only")) {
            // The user can move the data folder or reinstall Recall while this session is running, so follow it.
            if let open, open.isOnDisk, open.directory.path == (try Config.dataDirectory()).path {
                return open
            }
            let store = try Store.open()
            open = store
            return store
        }
        while let line = readLine() {
            if line.isEmpty { continue }
            guard let reply = server.handle(line) else { continue }
            guard
                (try? FileHandle.standardOutput.write(contentsOf: Data((reply + "\n").utf8))) != nil
            else { return }
        }
    }
}
