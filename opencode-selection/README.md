# OpenCode Selection for TTT

Send selected text from TTT to an existing OpenCode session for the file's
project, or start a new session in the project. The prompt includes your
instructions, the text from the editor buffer, and the file path and selection
range.

Selections made in a panel tab instead of the editor buffer are sent too:
in that tab `Ctrl+K A` copies the panel selection and uses the copied text.
Markdown Preview is the exception — its widget owns the selection, so
`editor.copy` cannot reach it. There, select the text and copy it with
`Ctrl+C` first; `Ctrl+K A` then uses the text this session last copied that
way (the dialog shows it as a clipboard selection). **Ask about clipboard**
(`Ctrl+K V`) remains for sending whatever is on the clipboard as-is. Because the source file is not known in a panel tab, the dialog
resolves the project from the directory TTT was launched in and offers
**New session in this project** there; if that directory is not an OpenCode
project, it lists recent sessions across projects instead (with their
directories as badges) and offers no **New session** entry. The same
fallback applies in the editor when the file's directory is no longer known
to OpenCode, for example after its worktree was deleted.

## Requirements

- [TTT](https://github.com/eugenioenko/ttt) v1.14.0 (tested version).
- [OpenCode](https://opencode.ai/docs/) V2 or V1 (1.x). `opencode` should
  be on the `PATH` of the shell that launches TTT. The plugin classifies
  the binary from its `--version` output and prefers V2, which it drives
  through `opencode api` and the background service. If `opencode` on
  `PATH` is missing or is V1, the plugin asks for approval to run
  `~/.opencode/bin/opencode` (the official install location) instead; a
  denied or unusable candidate falls back to a usable V1 binary on
  `PATH`. A failed request shows OpenCode's own error message rather
  than a guess.

  A V1 binary has no `api` command, so in V1 mode the plugin spawns
  `opencode serve` on a random `127.0.0.1` port with a random password,
  reuses that server while TTT runs (TTT kills it when the plugin
  unloads), and sends requests to it over the `network.http` permission.
  Two V1 differences follow: the server assigns session IDs (the plugin
  adopts the assigned ID), and a V1 project is the exact directory —
  the dialog lists sessions across directories and badges each with its
  directory. The server answers project lookups for any path, including
  a deleted directory, so the new-session entry stays in that case and
  a failing send surfaces the server's error.

## Diagnostics

The plugin logs binary resolution (including the V1 local server's
start, readiness, and failures) and failed requests to TTT's **OUTPUT**
bottom panel (lines prefixed `[opencode-selection]`; open it via the bottom
panel tabs or **Output: Show Panel** in the command palette). Selection and
prompt text is never logged. OpenCode's own CLI log,
`~/.local/share/opencode/log/opencode.log`, records the exact `api`
invocations when the V2 binary runs; in V1 mode the plugin's log lines
carry the HTTP status and the server's error message.

## Install

Once the plugin is listed in the TTT community registry, open the **Plugins**
tab, search for `opencode-selection`, and select **Install**. Review and approve
the requested permissions: execute `opencode`, read `HOME`/`PWD`, read the
editor selection and clipboard, and make HTTP requests to `127.0.0.1` (only
exercised when the resolved binary is OpenCode V1, to reach its local
server). The plugin reads the editor selection (and, for
panel selections, the clipboard copy of it) and calls the OpenCode CLI — or,
in V1 mode, its local server — to list sessions, create a session, and
queue a prompt.

## Send a selection

1. Open a file with a path and select the text you want to send.
2. Press `Ctrl+K`, then `A`, or run **Ask about selection** from the command
   palette. The **Ask OpenCode** dialog shows the file and range. To send
   text you copied anywhere with `Ctrl+C` instead, use `Ctrl+K`, then `V`
   (**Ask about clipboard**).
3. Enter a prompt. **New session in this project** is preselected, so
   pressing `Enter` or `Ctrl+Enter` right away creates that session and
   sends the prompt.
4. Or choose an existing session first. Select **Load more** if the session
   you want isn't on the first page.
5. Select **Send** (or press `Enter`/`Ctrl+Enter` in the prompt field).
   TTT shows the session ID when OpenCode accepts the prompt.
