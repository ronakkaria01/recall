import Foundation
import Testing

@testable import RecallCore
@testable import RecallMCP

@Suite struct MCPTests {
    let store: Store
    let server: Server

    init() throws {
        let store = try temporaryStore()
        self.store = store
        server = Server { store }
    }

    func send(_ method: String, _ params: JSON = [:], to server: Server? = nil) throws -> JSON {
        let line = String(
            decoding: try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
            ]), as: UTF8.self)
        let reply = try #require((server ?? self.server).handle(line))
        return try #require(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? JSON)
    }

    /// Calls a tool and returns its decoded result, or throws with the tool's error text.
    func call(_ tool: String, _ arguments: JSON = [:], on server: Server? = nil) throws -> Any {
        let reply = try send("tools/call", ["name": tool, "arguments": arguments], to: server)
        let result = try #require(reply["result"] as? JSON, "\(reply)")
        let text = try #require((result["content"] as? [JSON])?.first?["text"] as? String)
        if result["isError"] as? Bool == true { throw RecallError.invalid(text) }
        return try JSONSerialization.jsonObject(with: Data(text.utf8))
    }

    @Test func handshakeAndToolList() throws {
        let hello = try send("initialize", ["protocolVersion": "2025-06-18"])["result"] as? JSON
        #expect(hello?["protocolVersion"] as? String == "2025-06-18")
        #expect(
            (try send("initialize", ["protocolVersion": "1999-01-01"])["result"] as? JSON)?[
                "protocolVersion"] as? String == Server.versions[0])
        #expect(server.handle(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        let tools = try #require((try send("tools/list")["result"] as? JSON)?["tools"] as? [JSON])
        let names = Set(tools.compactMap { $0["name"] as? String })
        #expect(
            names == [
                "create_task", "get_task", "list_tasks", "search_tasks", "update_task",
                "delete_task", "complete_task", "snooze_task", "reschedule_task", "pause_task",
                "resume_task", "run_task_now", "get_execution_history", "get_scheduler_status",
                "get_upcoming_tasks", "get_failed_tasks", "get_task_output",
            ])
        #expect(
            tools.allSatisfy {
                ($0["inputSchema"] as? JSON)?["additionalProperties"] as? Bool == false
            })
    }

    @Test func malformedMessages() throws {
        #expect(try #require(server.handle("not json")).contains("-32700"))
        #expect(try #require(server.handle("[]")).contains("-32700"))
        #expect((try send("nope")["error"] as? JSON)?["code"] as? Int == -32601)
        #expect(
            (try send("tools/call", ["name": "approve_task"])["error"] as? JSON)?["code"] as? Int
                == -32602, "there is no way to approve through MCP")
    }

    @Test func createsAReminder() throws {
        let created = try #require(
            try call(
                "create_task",
                [
                    "title": "Call the bank", "schedule": ["kind": "once", "startAt": "+1d"],
                    "options": ["followUpMinutes": 4320], "category": "Money",
                ]) as? JSON)
        #expect(
            created["needsApproval"] == nil && created["warning"] != nil,
            "warns that no runner is alive")
        let task = try store.task(try #require(created["id"] as? String))
        #expect(
            task.createdBy == .claude && task.options.followUpMinutes == 4320 && task.options.notify
        )
        #expect(abs(task.nextRunAt!.timeIntervalSinceNow - 86_400) < 3700)
    }

    @Test func saysWhenNotificationsAreOff() throws {
        try store.heartbeat(now: Date())
        func warning() throws -> String? {
            (try call(
                "create_task", ["title": "x", "schedule": ["kind": "once", "startAt": "+1d"]])
                as? JSON)?["warning"] as? String
        }
        #expect(try warning() == nil, "nothing is claimed before the runner has checked")
        try store.recordNotificationsAllowed(false)
        #expect(try warning()?.contains("notifications are off") == true)
        try store.recordNotificationsAllowed(true)
        #expect(try warning() == nil)
    }

    @Test func commandsNeedApprovalAndCannotBeForced() throws {
        let created = try #require(
            try call(
                "create_task",
                [
                    "title": "Backup", "schedule": ["kind": "cron", "cron": "0 2 * * 0"],
                    "action": ["type": "script", "path": "~/Scripts/backup.sh"],
                ]) as? JSON)
        let id = try #require(created["id"] as? String)
        #expect(created["needsApproval"] != nil)
        #expect(throws: RecallError.self) { try call("run_task_now", ["id": id]) }
        #expect(throws: RecallError.self) {
            try call("update_task", ["id": id, "approvedHash": "x"])
        }
        try store.approve(id, expectedHash: try store.task(id).approvalHash)
        #expect((try call("run_task_now", ["id": id]) as? JSON)?["status"] as? String == "queued")
        #expect(
            (try call(
                "update_task",
                ["id": id, "action": ["type": "command", "steps": [["/bin/rm", "x"]]]]) as? JSON)?[
                    "needsApproval"] != nil)
        #expect(try store.executions(taskID: id, statuses: [.queued]).isEmpty)
    }

    @Test func strictValidation() {
        for (arguments, reason) in [
            (["title": "x"], "missing schedule"),
            (["title": 5, "schedule": ["kind": "once", "startAt": "+1d"]], "wrong type"),
            (
                ["title": "x", "schedule": ["kind": "once", "startAt": "+1d"], "prority": 1],
                "unknown field"
            ),
            (["title": "x", "schedule": ["kind": "sometimes"]], "bad enum"),
            (
                ["title": "x", "schedule": ["kind": "once", "startAt": "next tuesday-ish"]],
                "bad date"
            ),
            (
                ["title": "x", "schedule": ["kind": "once", "startAt": "2020-01-01T00:00:00"]],
                "past date"
            ),
            (
                [
                    "title": "x", "schedule": ["kind": "once", "startAt": "+1d"],
                    "options": ["maxRetries": true],
                ], "boolean as number"
            ),
            (
                [
                    "title": "x", "schedule": ["kind": "once", "startAt": "+1d"],
                    "action": [
                        "type": "command", "steps": [["/bin/ls"]],
                        "environment": [["name": "API_TOKEN", "value": "abc"]],
                    ],
                ], "plaintext secret"
            ),
        ] as [(JSON, Comment)] {
            #expect(throws: RecallError.self, reason) { try call("create_task", arguments) }
        }
        #expect(throws: RecallError.self) { try call("get_task", ["id": "missing"]) }
    }

    @Test func managesATaskFromStartToFinish() throws {
        let id = try #require(
            (try call(
                "create_task",
                [
                    "title": "Database migration",
                    "schedule": ["kind": "every", "every": 1, "unit": "week", "startAt": "+1h"],
                    "tags": ["db"],
                ]) as? JSON)?["id"] as? String)
        #expect((try call("search_tasks", ["query": "migration"]) as? [JSON])?.count == 1)
        #expect(
            (try call("list_tasks", ["tag": "DB", "recurring": true]) as? JSON)?["total"] as? Int
                == 1)
        #expect((try call("list_tasks", ["overdue": true]) as? JSON)?["total"] as? Int == 0)
        #expect((try call("get_upcoming_tasks") as? [JSON])?.count == 1)
        _ = try call("snooze_task", ["id": id, "until": "+1w"])
        #expect(
            try store.task(id).snoozedUntil != nil
                && store.snoozeHistory(taskID: id).first?.snoozedBy == .claude)
        _ = try call(
            "update_task",
            ["id": id, "options": ["notifyOnFailure": false], "notes": "Check replicas"])
        #expect(
            try store.task(id).options.notify && !store.task(id).options.notifyOnFailure
                && store.task(id).notes == "Check replicas" && store.task(id).snoozedUntil != nil)
        _ = try call(
            "reschedule_task", ["id": id, "schedule": ["kind": "once", "startAt": "+2d"]])
        #expect(try store.task(id).schedule.kind == .once)
        _ = try call("pause_task", ["id": id])
        #expect(try store.task(id).status == .paused)
        _ = try call("resume_task", ["id": id])
        #expect((try call("get_task", ["id": id]) as? JSON)?["scheduleSummary"] as? String != nil)
        _ = try call("complete_task", ["id": id])
        #expect(try store.task(id).status == .completed)
        _ = try call("delete_task", ["id": id])
        #expect(try store.tasks().isEmpty)
        #expect((try call("get_scheduler_status") as? JSON)?["running"] as? Bool == false)
    }

    @Test func readOnlyModeHasNoWayToChangeAnything() throws {
        let store = store
        let limited = Server(readOnly: true) { store }
        let tools = try #require(
            (try send("tools/list", to: limited)["result"] as? JSON)?["tools"] as? [JSON])
        #expect(
            tools.count == 8
                && tools.allSatisfy {
                    ($0["name"] as? String).map {
                        $0.hasPrefix("get_") || $0.hasPrefix("list_") || $0.hasPrefix("search_")
                    } == true
                })
        #expect(
            try send(
                "tools/call",
                [
                    "name": "create_task",
                    "arguments": ["title": "x", "schedule": ["kind": "once", "startAt": "+1d"]],
                ], to: limited)["error"] != nil)
    }

    /// Claude → SQLite → scheduler → real process → notification → history → Claude.
    @Test func completeFlow() async throws {
        let id = try #require(
            (try call(
                "create_task",
                [
                    "title": "Say hello", "schedule": ["kind": "once", "startAt": "+5m"],
                    "action": ["type": "command", "steps": [["/bin/echo", "hello from recall"]]],
                    "options": ["notifyOnSuccess": true],
                ]) as? JSON)?["id"] as? String)
        try store.approve(id, expectedHash: try store.task(id).approvalHash)
        let clock = TestClock(Date())
        let notifier = RecordingNotifier()
        let engine = Engine(store: store, notifier: notifier, executor: SystemExecutor()) {
            clock.now
        }
        try await engine.start(sessionStart: nil)
        try await engine.tick()
        #expect(try store.executions(taskID: id).isEmpty)
        clock.advance(301)
        try await engine.tick()
        await engine.drain()
        #expect(await notifier.posted.map(\.body) == ["hello from recall"])
        let output = try #require(try call("get_task_output", ["taskId": id]) as? JSON)
        #expect(
            output["stdout"] as? String == "hello from recall\n" && output["exitCode"] as? Int == 0
                && output["status"] as? String == "succeeded")
        #expect((try call("get_execution_history", ["taskId": id]) as? [JSON])?.count == 1)
        #expect((try call("get_failed_tasks") as? [JSON])?.isEmpty == true)
    }
}
