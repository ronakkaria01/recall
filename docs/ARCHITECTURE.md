# Architecture

| Part | Location | Job |
| --- | --- | --- |
| RecallCore | `Sources/RecallCore` | Models, SQLite store, schedule calculations, scheduler engine, process execution, Claude provider |
| RecallRunner | `Sources/RecallRunner` | Background service: owns all scheduled work and posts notifications |
| RecallMCP | `Sources/RecallMCP` | MCP server that Claude Code starts over stdio |
| Recall.app | `Sources/RecallApp` | SwiftUI menu bar, main window, editor and settings |

The parts never talk to each other directly. Each opens the same SQLite database (WAL mode, ten second busy timeout), and after a write it posts a Darwin notification that carries no data, so the others re-read. The app can be closed, and Claude Code can exit, without affecting anything that is scheduled.

## Background service

`~/Library/LaunchAgents/local.recall.runner.plist` starts `Recall.app/Contents/Library/RecallRunner.app` at login and restarts it if it exits. It is a nested app because macOS only delivers notifications for processes with a registered bundle, and it registers itself at launch because macOS does not do that for nested apps. A file lock allows one runner per database.

The runner ticks at the next due time, when the database changes, when a watched file changes, when the Mac wakes, when the clock changes, and at least once a minute.

## One tick

1. **Queue.** In one write transaction, every due task gets an `executions` row and moves on to its next occurrence. A unique index on task, occurrence, trigger and attempt means the same occurrence cannot be queued twice.
2. **Claim.** One queued row at a time is changed to `running`, again in a transaction, before any work starts. Approval is checked here as well. A task never overlaps itself, and reminders do not count towards the limit on running tasks.
3. **Finish.** The result, output, retry, follow-up and dependent tasks are saved together.

If the runner dies, the next one finds rows still marked `running`, ends any process left over (matched by process id and start time), and marks them interrupted. Interrupted commands are not run again unless the task has retries. Interrupted reminders are delivered again. A finished result is retried until SQLite accepts it, so a locked database cannot lose it.

## Time

Repeats are always calculated from the first occurrence in the task's own time zone, so "monthly on the 31st" uses the last day of short months without drifting, and "daily at 9" stays at 9 when the clocks change. Minute and hour intervals follow elapsed time. A cron job at a time skipped by daylight saving runs just after the gap, and one at a repeated time runs once.

A task keeps three times apart: the next occurrence of its schedule, an optional snooze, and an optional follow-up. The scheduler uses the snooze if there is one, otherwise the earliest of the others. That is why snoozing cannot damage a schedule.

## Database

`tasks`, `schedules`, `task_actions`, `task_dependencies`, `categories`, `tags`, `task_tags`, `executions`, `execution_logs`, `snooze_history` and `application_settings`. Migrations are in `Database.swift`: add a new `registerMigration` and never edit an old one. Executions deliberately have no foreign key to tasks, so history outlives a deleted task until log retention removes it. `config.json` holds only the data folder, which has to be known before the database opens. If that folder is missing, for example on an unmounted drive, Recall reports it instead of starting an empty database.

## Extending

- **Another AI provider:** implement `AIProvider` (build a process invocation, read its result).
- **Another trigger:** add a case to `Trigger` and call `store.fire` when it happens. Triggers for app launch and network changes would go in `Host.swift`.
- **Another action:** add a case to `Action`, its validation, and its branch in `SystemExecutor`.
