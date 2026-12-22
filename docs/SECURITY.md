# Security and permissions

Recall runs commands on your Mac without you watching, and lets an AI agent write those commands. These are the rules that keep that safe, and the places where they stop.

## Three kinds of task

| Kind | Needs approval | Can change files |
| --- | --- | --- |
| Reminder | No, it only shows a notification | No |
| Command, script, file operation, open app, open web address | Yes | Yes, with your user permissions |
| Claude task | Yes | Only with "Edit files" or a custom rule that allows it |

## Approval

- Tasks you create in the app are approved when you save them, because you just wrote what they do. Tasks Claude creates are not.
- An approval covers the exact action, its file condition, whether it asks before each run, its timeout, its retries and what happens after a missed run. Changing any of these cancels queued runs and needs a new approval.
- It does **not** cover the schedule, title or notes, so Claude can reschedule or snooze an approved task without asking.
- It covers the path of a script, **not the contents**. Anyone or anything that can edit the script changes what runs.
- Approval happens only in the app, in its popup or on the task's page, where the full command is visible. The popup does not take the keyboard, and its buttons ignore clicks for the first second. There is no approve tool for Claude and no approve button in notifications. If the task changes while you are looking at it, approving or saving is refused.
- "Ask before each run" adds a question every time, also after approval.
- If Claude asks to run a task you paused or finished, or while the scheduler is paused, you are asked first. A paused or finished task that Claude brings back needs a new approval.
- Approval is checked again in the same database transaction that starts a run.

## Commands

- Everything runs as you, never as root.
- Programs are started directly with a list of arguments. A shell is used only for tasks that say so.
- An app given by name is looked up when the task is saved and replaced by its full path, so the approval shows the app that will really open.
- Tasks get a small fixed environment. Well-known variables that make programs load other code (`PATH`, `HOME`, `DYLD_*`, `BASH_ENV` and similar) cannot be set on a task. This list cannot be complete, so the approval page shows every variable and its value.
- Each run has a timeout and its own process group, so stopping it also stops anything it started: first politely, then by force after five seconds.
- File operations never overwrite, and delete means move to Trash.

## Scheduled Claude runs

- Always `--restricted`, with no permission prompts and only the listed tools. `--dangerously-skip-permissions` is never used, and there is no setting for it.
- The default is reading only. Runs that can change files or use the web cannot be pointed at your home folder, `/`, hidden folders or `~/Library`.
- Custom rules allow file tools and exact commands. Wildcards are refused. An exact command such as a build script can still do whatever that script does. Claude Code itself also permits some harmless read-only commands, such as `whoami`, whenever Bash is available.
- **Remaining risk:** Claude reads files that may contain instructions written by someone else. With web access as well, a hostile file could try to send out other content from the same folder. Turn on web access only for folders you would be willing to share.

## Secrets

- Values marked secret go to your login Keychain, where the background runner is the program allowed to read them. The database, backups and MCP tools only ever hold the name. Variables that look like credentials must be marked secret.
- Secret values are removed from captured output. A program that prints a secret in another form, for example base64, defeats this.
- If the app is rebuilt without a fixed signing identity, macOS no longer recognises the runner. Tasks that need a secret then fail straight away with a message, and entering the secret again fixes it.
- Claude Code uses its own sign-in. Recall never handles Anthropic keys.

## Data

- Everything is in `~/Library/Application Support/Recall`, readable only by you. Nothing is uploaded. Recall opens no network ports.
- Recall refuses a data folder that other users of the Mac can change.
- A backup is checked and cleaned in a private copy before anything is replaced: approvals are cleared, only the exact structure Recall creates is accepted, and program locations stay as they are on this Mac. The previous data is saved as `before-restore.sqlite` in the data folder.
- Every run is recorded with who asked for it, and stays in history after the task is deleted, until log retention removes it.

## What this does not protect against

A program already running as you can edit the database, your scripts or your LaunchAgents directly, with or without Recall. That includes an interactive Claude Code session that you have allowed to run any command. Approvals guard the MCP tools and scheduled runs; they are not a sandbox around your account. The same goes for secrets: the Keychain protects them from other users and from anyone who copies your files, not from programs you run yourself.
