# Claude Code integration

## Connect

```sh
claude mcp add --scope user recall -- /Applications/Recall.app/Contents/MacOS/RecallMCP
```

`./scripts/install.sh --with-claude` and the Register button in Settings do the same. Check it with `claude mcp list`. The server speaks MCP over stdio, opens no network port, and uses the same database as the app.

## Tools

| Tool | Purpose |
| --- | --- |
| `create_task`, `update_task`, `delete_task` | Manage tasks. Updates change only the fields sent |
| `get_task`, `list_tasks`, `search_tasks`, `get_upcoming_tasks`, `get_failed_tasks` | Find tasks |
| `complete_task`, `snooze_task`, `reschedule_task`, `pause_task`, `resume_task` | Everyday changes |
| `run_task_now` | Run an approved task |
| `get_execution_history`, `get_task_output` | See what happened |
| `get_scheduler_status` | Current time, runner health and counts |

Unknown or badly typed fields are rejected. Dates can be ISO 8601 or relative (`+45m`, `+2h`, `+3d`, `+1w`). There is no tool to approve a task, change settings or read secrets.

## Scheduled Claude runs

An AI task starts the installed CLI. Recall looks in `~/.local/bin`, Homebrew, `/usr/local/bin` and `~/.claude/local`, or uses the path in Settings. The command is:

```sh
claude -p --output-format json --no-session-persistence --restricted --strict-mcp-config --permission-prompts none --permission-mode <mode> --tools <tools> [--mcp-config <recall, read-only>] [--model <model>] [--add-dir <folder>]... [--allowed-tools <rule>...]
```

The prompt is sent on standard input. Claude uses your normal Claude Code sign-in; Recall never sees or stores an API key.

| Access | Tools | Mode |
| --- | --- | --- |
| Read only (default) | Read, Glob, Grep | `dontAsk` |
| Edit files | the above plus Edit, Write | `acceptEdits` |
| Custom | only the rules you list, for example `Bash(git status)` | `dontAsk` |

Web access and read access to Recall's own tasks are separate switches, both off by default. `--restricted` ignores your user and project settings and keeps file tools inside the working folder and any additional folders. Nobody is there to answer a prompt, so anything not allowed in advance is refused.

If Claude is missing, signed out or offline, the run is recorded as failed with the reason, you are notified, retries apply, and the task is kept.
