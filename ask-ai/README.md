# Ask AI for TTT

Send selected text from TTT to OpenCode, Codex, or Claude Code. The prompt
includes your instructions, the selected text, and (for an editor selection)
the file path and selection range.

Selections made in a panel tab instead of the editor buffer are sent too:
in that tab **Ask AI: Selection** copies the panel selection and uses the copied text.
Markdown Preview is the exception — its widget owns the selection, so
`editor.copy` cannot reach it. There, select the text and copy it with
`Ctrl+C` first; **Ask AI: Selection** then uses the text this session last copied that
way (the dialog shows it as a clipboard selection). **Ask AI: Clipboard**
sends whatever is on the clipboard as-is. When the source file
is unknown, the plugin uses the directory TTT was launched in. If OpenCode
cannot resolve that directory, it lists recent sessions across projects and
offers no **New session** entry. The same OpenCode fallback applies after a
file's worktree has been deleted.

## Requirements

- [TTT](https://github.com/eugenioenko/ttt) v1.14.0 (tested version).
- For **Codex** or **Claude Code**, install and sign in to the corresponding
  CLI. `codex` and `claude` must be on the `PATH` of the shell that launches
  TTT.
- For **OpenCode**, install [OpenCode](https://opencode.ai/docs/) V2 or V1 (1.x).
  Put `opencode` on TTT's `PATH`. V2 uses `opencode api` and its background
  service. V1 connects to an existing OpenCode HTTP listener so the running
  instance's provider and gateway configuration handle the prompt.

  Start the V1 TUI with `--hostname 127.0.0.1 --port 4096` (or choose another
  port). With O3 Agent, pass those options to `o3 agent opencode`. Ask AI
  discovers loopback listeners owned by this user's OpenCode processes on
  Linux with `python3`. If discovery finds no healthy server, Ask AI checks
  the standard address `http://127.0.0.1:4096` directly. If there are multiple servers, the server is password
  protected, or automatic discovery isn't available, launch TTT with
  `ASK_AI_OPENCODE_URL=http://127.0.0.1:4096`. For a protected server, supply
  the matching `OPENCODE_SERVER_PASSWORD` and, if customized, `OPENCODE_SERVER_USERNAME`
  in TTT's environment. Ask AI does not start a separate V1 server.

  The V1 server assigns session IDs (the plugin
  adopts the assigned ID), and a V1 project is the exact directory —
  the dialog lists sessions across directories and badges each with its
  directory. The server answers project lookups for any path, including
  a deleted directory, so the new-session entry stays in that case and
  a failing send surfaces the server's error.

## Diagnostics

To trace Codex or Claude Code startup, set `ASK_AI_TRACE_FILE` to an absolute
file path when launching TTT. Ask AI appends the provider, launch mode, whether
the CLI is on `PATH`, whether Claude's nesting marker is present, and the exit
code. The trace does not include prompt text, selections, session IDs, or CLI
output. CLI errors are shown in the terminal tab.

The plugin logs binary resolution, which V1 server it connects to,
and failed requests to TTT's **OUTPUT**
bottom panel (lines prefixed `[ask-ai]`; open it via the bottom
panel tabs or **Output: Show Panel** in the command palette). Selection and
prompt text is never logged. OpenCode's own CLI log,
`~/.local/share/opencode/log/opencode.log`, records the exact `api`
invocations when the V2 binary runs; in V1 mode the plugin's log lines
carry the HTTP status and the server's error message.

## Install

Once the plugin is listed in the TTT community registry, open the **Plugins**
tab, search for `ask-ai`, and select **Install**. Review and approve
the requested permissions: read the editor selection, clipboard, and environment;
execute `opencode`, `claude`, `codex`, and `python3` (for local discovery and Claude's inbox);
make HTTP requests to `127.0.0.1` for OpenCode V1; and
use `terminal.control` to open interactive terminal tabs for Codex and Claude
Code. The `storage` permission saves only the default assistant. TTT's
`terminal.control` permission is not restricted by the `system.exec` allowlist.

If you installed the previous `opencode-selection` plugin, disable or remove
it before installing `ask-ai`. If you customized keybindings, update their
command IDs:

| Previous command ID | New command ID |
| --- | --- |
| `opencode.askSelection` or `ask-ai.askOpenCodeSelection` | `ask-ai.askSelection` |
| `opencode.askClipboard` or `ask-ai.askOpenCodeClipboard` | `ask-ai.askClipboard` |
| `opencode.chooseSelection` | `ask-ai.askSelection` |
| `opencode.chooseClipboard` | `ask-ai.askClipboard` |

## Send a selection

1. Open a file with a path and select the text you want to send.
2. Run **Ask AI: Selection** from the command palette. To send text copied
   with `Ctrl+C`, run **Ask AI: Clipboard**.
3. Choose an assistant the first time, then enter a prompt. Both commands
   reuse that choice, even after restarting TTT. To switch, run
   **Ask AI: Change assistant** from the command palette. TTT confirms the
   new default; use **Ask AI: Selection** or **Ask AI: Clipboard** to open it.
   - **OpenCode**: keep **New session in this project** selected or pick an
     existing session. **Load more** opens the next page. Select **Send** or
     press `Enter`/`Ctrl+Enter`; TTT shows the ID when OpenCode accepts the
     prompt.
   - **Codex / Claude Code**: leave the session field empty to start a session
     (for Claude, a saved session ID also lets you resume it). Select **Open in new
     tab** or press `Enter` to launch the CLI in an editor tab, with the
     source file's directory as its working directory (or TTT's launch
     directory if the source file is unknown). If the CLI exits with an
     error, its output stays visible until you press `Enter`.
   - **Claude Code sessions**: on Linux (including WSL), Ask AI discovers
     live sessions running as the same user from their local inbox sockets,
     even when `claude agents --json` returns an empty list. A single live
     session is selected automatically; if several are open, select the one
     you want. Press **Send to Claude** or `Enter` to send the prompt to the
     open chat. This needs `python3` on TTT's `PATH`. Claude's inbox policy
     controls delivery. The CLI list and the optional **Peer address** field
     are also available; a background session without a detectable inbox
     can be opened with **Attach and copy prompt**.
   - **Codex sessions**: Ask AI looks for loaded Codex threads on the running
     local daemon and lists recent saved threads. If that finds nothing on
     Linux, Ask AI also checks the Codex homes of running Codex processes
     owned by the same user. Select a thread (or enter its UUID from
     `/status`) and use **Queue in Codex** to add the prompt to its queue.
     This
     requires a Codex CLI that provides `codex queue`. A closed thread can
     keep the prompt queued until it is resumed.

## Optional keyboard shortcuts

Ask AI does not assign shortcuts by default. TTT still requires the
`keybindings` permission for the Markdown Preview copy fallback. To add your own, open
**Preferences: Open Keyboard Shortcuts** from the command palette and add
entries like these to your `keybindings.json` array:

```json
[
  { "key": "ctrl+k a", "command": "ask-ai.askSelection" },
  { "key": "ctrl+k v", "command": "ask-ai.askClipboard" }
]
```
