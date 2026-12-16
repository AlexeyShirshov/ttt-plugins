# Branch Picker for TTT

List the branches of the Git repository behind the active file, see how
they relate to their upstreams, and switch branches without leaving TTT.

## Requirements

- [TTT](https://github.com/eugenioenko/ttt) with plugin API 1.
- Git and GNU `du` on TTT's `PATH` (`du` computes worktree sizes).

## Install

Install **Branch Picker** from the TTT community registry (**Plugins**
tab), and review and approve the requested permissions: running `git`
and `du`, reading the active editor session to find the repository, and
registering the `Checkout Branch` command with its `Ctrl+K G` shortcut.

## Use

1. Open a file inside a Git checkout in TTT.
2. Press `Ctrl+K`, then `G`, or run **Checkout Branch** from the command
   palette.
3. Type to fuzzy-filter by branch name (gaps are allowed, so `ftpc`
   matches `feature/topic`). Prefix the filter with `local:`,
   `remote:`, or `all:` to limit the list to local or remote branches;
   pasting such a prefix works too.
4. Press `Enter` to switch. Remote-tracking branches with no local
   counterpart are listed as `origin/topic`; switching to one creates
   its local tracking branch.

Rows show the branch name (the current branch is marked), whether it is
local or remote, ahead/behind counts against its upstream, last commit
date and subject, and — for local branches once background inspection
finishes — the worktree status (`clean`/`dirty`/`unknown`) for branches
checked out in a linked worktree, plus the on-disk size: the worktree
directory's size excluding `.git` for checked-out branches, otherwise
the total size of the objects reachable only from that branch.

The list is sorted by last commit date, newest first. Use the
bottom-row **D**/**N**/**S** buttons to sort by date, name, or size; pressing the
active sort again reverses the order. The **All**/**Local**/**Remote**
buttons set the type filter independently of sorting. Right-click a
row for **Checkout branch** and **Copy branch**.
