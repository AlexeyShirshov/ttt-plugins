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
directories as badges) and offers no **New session** entry.

## Requirements

- [TTT](https://github.com/eugenioenko/ttt) v1.14.0 (tested version).
- [OpenCode V2](https://opencode.ai/docs/), with `opencode` on TTT's `PATH`
  and its background service available.

## Install

Once the plugin is listed in the TTT community registry, open the **Plugins**
tab, search for `opencode-selection`, and select **Install**. Review and approve
the requested permissions. The plugin reads the editor selection (and, for
panel selections, the clipboard copy of it) and calls the OpenCode CLI to list
sessions, create a session, and queue a prompt.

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
