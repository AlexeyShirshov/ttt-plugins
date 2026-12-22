# Git Worktrees for TTT

Browse the worktrees in your Git repository, switch the TTT window to another
checkout, or remove a worktree you no longer need.

## Requirements

- [TTT](https://github.com/eugenioenko/ttt) v1.14.0 (tested version).
- Git and GNU Coreutils (`du` and `stat`) on TTT's `PATH`.

## Install

Once **Git Worktrees** is listed in the TTT community registry, open the
**Plugins** tab, search for **Git Worktrees**, and select **Install**. Review and
approve the requested permissions. The plugin runs `git`, `du`, and `stat` to
inspect worktrees and uses Git to remove them.

## Use

1. Open a Git checkout in TTT.
2. Press `Ctrl+K`, then `W`, or run **Switch worktree** from the command palette.
3. Select a worktree and press `Enter` to open it in the current TTT window.
   If a file from the current worktree is active, that file is reopened at the
   same relative path in the selected worktree; if it does not exist there,
   the target's `README` (or its first tracked file) is opened instead. Either
   way the status bar's branch updates immediately instead of after the next
   file is opened. The previously active tab stays open in the tab bar.

The scrollable table shows the branch, status, commit, size, creation time,
last modification time, removal eligibility, and path. It opens with the most
recently modified worktrees first. Press `M` to sort by modification time, `C`
by creation time, or `S` by size. Press the same key again to reverse the order.

The **Branch** column is as wide as the longest branch name in the list, and
the line under the table shows the selected worktree's full branch and path,
so a long name is never hidden. Right-click a row (or press `Shift+Enter`) to
open a menu with **Open**, **Copy commit**, **Copy path**, **Copy branch**, and
**Delete worktree**.

## How `Can remove?` is calculated

The column shows the first applicable result from these checks:

1. **Protected entry:** `No: bare repository`, `No: prunable`, `No: primary`,
   `No: current`, or `No: locked` (in that order).
2. **Working tree status:** `No: uncommitted` if Git reports staged or unstaged
   changes, including submodule changes, or non-ignored untracked files.
   `Unknown: status` means the plugin could not determine the status.
3. **Commit:** `Unknown: no HEAD` if Git lists no commit for the worktree.
4. **Publication:** `Yes: origin/1.1.4`, for example, means that the worktree's
   `HEAD` is at the tip of `origin/1.1.4` or is an ancestor of that tip. The
   plugin looks for a match across all local remote-tracking refs under
   `refs/remotes/`, skipping symbolic refs such as `origin/HEAD`. It shows
   `No: not on remote` if there is no match or `Unknown: ancestry` if the Git
   query fails.

The plugin uses the remote-tracking refs already in your local repository.
If they are stale, run `git fetch` for the relevant remote and reopen the list.

## Remove a worktree

1. Select a worktree whose **Can remove?** column shows `Yes: …`.
2. Press `Del` or select **Del** on its row.
3. Review the path and select **Delete worktree**. The table keeps its sort
   order, and the row disappears after Git succeeds.

Even when the column shows `Yes: …`, the plugin blocks removal if the worktree
contains an open workspace root or the active file in the current TTT session.
After confirmation, the plugin rechecks that the checkout path and `HEAD` are
unchanged and that a remote-tracking branch still contains the commit.

Removal preserves the branch but deletes the checkout directory, including
ignored files. The plugin does not use `--force`.
