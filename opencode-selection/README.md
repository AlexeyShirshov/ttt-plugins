# OpenCode Selection for TTT

Send selected text from TTT to an existing OpenCode session for the file's
project, or start a new session in the project. The prompt includes your
instructions, the text from the editor buffer, and the file path and selection
range.

Selections made in a panel tab instead of the editor buffer — for example
dragging over rendered text in Markdown Preview — are sent too: in that tab
`Ctrl+K A` copies the panel selection (the same way `Ctrl+C` would) and uses
the copied text. Because the source file is not known there, the dialog lists
recent sessions across projects (with their directories as badges) and offers
no **New session** entry; run the command from the source tab to start a new
session in its project.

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
   palette. The **Ask OpenCode** dialog shows the file and range.
3. Enter a prompt.
4. Choose an existing session or **New session in this project**. Select
   **Load more** if the session you want isn't on the first page.
5. Select **Send**. TTT shows the session ID when OpenCode accepts the prompt.
