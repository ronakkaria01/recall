# Recall

A local reminder, scheduling and automation app for macOS. Reminders, shell commands, scripts and scheduled Claude Code runs are all tasks in one list, kept in one SQLite database on your Mac. A background service runs them whether or not the app is open, and Claude Code can manage everything through a local MCP server.

There is no account, server or telemetry. Only Claude tasks need the internet.

Website: https://ronakkaria01.github.io/recall/

## Install

You need macOS 14 or later.

```sh
curl -fsSL https://ronakkaria01.github.io/recall/install.sh | bash
```

This downloads the latest release, copies it to `/Applications` and opens it. Run it again to update. You can also [download the .dmg](https://github.com/ronakkaria01/recall/releases/latest/download/Recall.dmg), but the app is not signed with an Apple developer certificate, so macOS blocks it until you choose Open Anyway in System Settings > Privacy & Security.

### Build it yourself

You need either Xcode or the Command Line Tools (`xcode-select --install`).

```sh
./scripts/install.sh --with-claude
```

This builds the app, copies it to `/Applications`, starts the background runner, opens Recall, and registers the MCP server with Claude Code. Leave out `--with-claude` to skip that last step. Allow notifications when macOS asks. The first build takes a few minutes because it compiles the SQLite library.

`./scripts/uninstall.sh` removes the app, the background runner, the login item and the Claude Code registration, and leaves your data in place. Add `--all` to delete your tasks, history, settings and saved secrets as well. Claude Code sessions that were open during a reinstall need `/mcp` to reconnect, or a restart.

## Use it

Ask Claude Code in plain words:

- "Remind me to call the bank tomorrow at 10."
- "Run ~/Scripts/backup.sh every Sunday at 2 AM."
- "Keep reminding me every 3 days until I finish the report."
- "Every Friday at 4, ask Claude to summarise my pending tasks."
- "What is overdue?"

From the terminal, without Claude or the internet:

```sh
recall Call the bank tomorrow at 10
recall "Call the bank" in 10m
recall list
recall done bank
recall snooze bank 1h
```

The command only handles reminders and active tasks. Claude can use a terminal too, so commands and scripts still go through the app or Claude Code, with your approval.

Or use the menu bar icon and the main window. Quick capture understands plain sentences through Claude, and falls back to finding a date in the text when Claude is not available. The task editor works fully offline.

**Approval.** Reminders work straight away. Anything Claude creates that runs code, opens something or changes files waits for you. A small window shows exactly what will run, with Approve, Reject and Decide later. It never takes the keyboard. Reject deletes a task Claude added, and only pauses one that you made or had approved before. If a task comes due while it is still unapproved, you are asked once more. If Claude later changes what it runs, it needs approving again. Tasks you create in the app yourself count as approved.

**The menu bar icon.** It belongs to the app, which opens at login (you can turn that off in Settings). Command-Q closes the window and keeps the icon. If you quit completely, tasks still run, and the icon comes back by itself when something needs your answer. The number next to it counts overdue tasks and questions waiting for you. If macOS notifications are off for Recall, the app says so and links to the right settings page.

**Done, snooze and repeat.** Done on a repeating task finishes this occurrence; "Complete and Stop Repeating" ends it. Snooze moves only the next notification and never changes the schedule.

## What to expect from macOS

- Nothing can run while the Mac is asleep, shut down, or logged out. When it is available again, each late task follows its missed-run setting: run late, skip, notify, ask first, or run only within a time window. Several missed occurrences become one. Reminders are shown late by default, and commands ask first.
- Recall keeps the Mac from idling to sleep while a task is running. Closing the lid still sleeps it. Waking a Mac on a schedule needs administrator rights, so Recall does not do it; use `pmset` if you want that.
- The first time a task touches Desktop, Documents, Downloads or a removable disk, macOS asks for permission for "Recall". Run new tasks once by hand so the question does not appear at night.
- The app is signed ad hoc unless you set `RECALL_SIGN_IDENTITY`. After rebuilding an ad hoc version, macOS may ask again about folder access, and saved secrets have to be entered again.

## Develop

```sh
./scripts/test.sh                 # all tests
./scripts/test.sh --filter MCP    # some tests
./scripts/build-app.sh            # build/Recall.app
./scripts/release.sh              # build/Recall.dmg, for Apple Silicon and Intel
```

The website is `docs/index.html`, published with GitHub Pages. `docs/install.sh` is the installer that both the website and `scripts/install.sh` use.

Open `Package.swift` in Xcode to work on it there. Set `RECALL_HOME=/some/folder` to run any part against a separate database.

If the database ever cannot be opened, quit Recall, remove the background scheduler (`RecallRunner --uninstall` inside the app bundle), and copy a backup over `recall.sqlite` in the data folder after deleting `recall.sqlite-wal` and `recall.sqlite-shm`.

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): processes, database and scheduling rules
- [docs/CLAUDE_CODE.md](docs/CLAUDE_CODE.md): MCP tools and scheduled Claude runs
- [docs/SECURITY.md](docs/SECURITY.md): permissions, approvals, secrets and known limits

## Licence

[MIT](LICENSE)
