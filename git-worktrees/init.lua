local ttt = require("ttt")
local automation = require("ttt.automation")
local system = require("ttt.system")

local busy = false
local sort_labels = { modified = "Modified", created = "Created", size = "Size" }

local function contains_path(directory, path)
  local prefix = directory:gsub("/+$", "") .. "/"
  return directory == path or path:sub(1, #prefix) == prefix
end

local function repository_directory(session)
  local file = session.active_file or ""
  local roots = session.workspaces or {}
  local parent = file:match("^(/.*)/[^/]+$")
  if not parent and file:match("^/[^/]+$") then parent = "/" end
  if parent then
    for _, root in ipairs(roots) do
      if contains_path(root, file) then return parent end
    end
  end
  return roots[1] or parent
end

local function parse_worktrees(output, directory)
  local entries, entry, current = {}, nil, nil
  for field in output:gmatch("[^%z]+") do
    local key, value = field:match("^(%S+) ?(.*)$")
    if key == "worktree" then
      entry = { path = value }
      entries[#entries + 1] = entry
      if contains_path(value, directory) and (not current or #value > #current) then
        current = value
      end
    elseif entry and key then
      entry[key] = value
    end
  end
  return entries, current
end

local function legacy_porcelain(output)
  local records = {}
  for record in output:gmatch("(.-)\n\n") do
    local path, fields = record:match("^worktree (.*)\n(HEAD %x+.*)$")
    if not path then path, fields = record:match("^worktree (.*)\n(bare.*)$") end
    if path then
      records[#records + 1] = "worktree " .. path .. "\0" .. fields:gsub("\n", "\0") .. "\0\0"
    end
  end
  return table.concat(records)
end

local function open_worktree(path, reopen_path)
  if path:find("%c") or path:match("%s$") then
    ttt.notify("TTT's folder picker cannot open this path as written.", "error")
    return
  end
  ttt.close_dialog()
  busy = true

  -- TTT 1.14 exposes folder switching through its native Open Folder command.
  local steps = {
    { "command", "workspace.openFolder" },
    { "key", "ctrl+a" },
    { "paste", path },
    { "key", "enter" },
    { "session", "" },
  }
  local function advance(index)
    local step = steps[index]
    automation.run(step[1], step[2], function(result, err)
      if err then
        busy = false
        ttt.notify("Could not switch worktrees: " .. err, "error")
      elseif index < #steps then
        advance(index + 1)
      else
        busy = false
        if result and result.workspaces and result.workspaces[1] == path then
          -- TTT's status-bar branch follows the active file, and Open Folder
          -- leaves the old worktree's tabs untouched, so the branch would
          -- stay stale until another file is opened. Reopen the active
          -- file's counterpart in the new checkout to retarget it at once.
          if reopen_path and ttt.open_file then ttt.open_file(reopen_path) end
          ttt.notify("Opened worktree: " .. path)
        else
          ttt.notify("TTT did not open the selected worktree.", "error")
        end
      end
    end)
  end
  advance(1)
end

local function display_size(bytes)
  if not bytes then return "—" end
  if bytes < 1024 then return string.format("%.0f B", bytes) end
  local units = { "KiB", "MiB", "GiB", "TiB", "PiB" }
  for index, unit in ipairs(units) do
    bytes = bytes / 1024
    if bytes < 1024 or index == #units then
      return string.format("%.1f %s", bytes, unit)
    end
  end
end

local function containing_remote_args(directory, commit)
  return {
    "-C", directory, "for-each-ref", "--contains=" .. commit,
    "--format=%(symref)%09%(refname)", "refs/remotes",
  }
end

local function containing_remote_branch(result)
  if result.exit_code ~= 0 then return nil end
  for line in result.stdout:gmatch("[^\n]+") do
    local branch = line:match("^\trefs/remotes/(.+)$")
    if branch then return branch end
  end
end

local function inspect_worktree(entry, run, redraw, done)
  local row = entry.row
  local status_args = {
    "--no-optional-locks", "-C", entry.path, "status", "--porcelain=v1",
    "--untracked-files=normal", "--ignore-submodules=none",
  }
  run("git", status_args, 8000, function(result)
    local status = "unknown"
    if result.exit_code == 0 then
      status = result.stdout == "" and "clean" or "dirty"
    elseif result.truncated and result.stdout ~= "" then
      status = "dirty"
    end
    row[2] = entry.status_prefix .. status
    if not entry.remove_block then
      if status == "dirty" then
        row[7] = "No: uncommitted"
      elseif status == "unknown" then
        row[7] = "Unknown: status"
      elseif not entry.HEAD or entry.HEAD:match("^0+$") then
        row[7] = "Unknown: no HEAD"
      else
        run("git", containing_remote_args(entry.path, entry.HEAD), 8000, function(result)
          entry.remote_branch = containing_remote_branch(result)
          if entry.remote_branch then
            row[7] = "Yes: " .. entry.remote_branch
          elseif result.exit_code == 0 then
            row[7] = "No: not on remote"
          else
            row[7] = "Unknown: ancestry"
          end
          redraw()
        end)
      end
    end
    redraw()

    run("stat", { "-c", "%W %w", "--", entry.path }, 3000, function(stat)
      local created_date
      if stat.exit_code == 0 then
        local seconds, date, fraction = stat.stdout:match("^(%-?%d+) (%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d)%.(%d+)")
        if seconds then
          entry.created = tonumber(seconds) + tonumber("0." .. fraction)
          created_date = date
        end
      end
      row[5] = created_date or "—"
      redraw()
      -- Keep a numeric sort key and the formatted date: TTT's os.date always uses the current time.
      run("du", { "-sx", "-B1", "--time", "--time-style=+%s.%N %Y-%m-%d %H:%M:%S", "--exclude=.git", "--", entry.path },
        15000, function(du)
          local modified_date
          if du.exit_code == 0 then
            local size, modified, date = du.stdout:match("^(%d+)\t([%d%.%-]+) ([^\t]+)\t")
            entry.size, entry.modified = tonumber(size), tonumber(modified)
            modified_date = date
          end
          row[4], row[6] = display_size(entry.size), modified_date or "—"
          redraw()
          done()
        end)
    end)
  end)
end

local function show_table(entries, current, directory, session)
  local visible = {}
  local selected = entries[1]
  local sort_field, descending = "modified", true
  local path_width = 40
  local branch_width = 20
  local status_width = 6
  for index, entry in ipairs(entries) do
    entry.index = index
    visible[index] = entry
    local branch = entry.branch and entry.branch:gsub("^refs/heads/", "") or "detached"
    local state = {}
    if entry.path == current then
      selected = entry
      state[#state + 1] = "current"
    end
    if entry.locked then state[#state + 1] = "locked" end
    if entry.bare then
      entry.remove_block = "No: bare repository"
    elseif entry.prunable then
      entry.remove_block = "No: prunable"
    elseif index == 1 then
      entry.remove_block = "No: primary"
    elseif entry.path == current then
      entry.remove_block = "No: current"
    elseif entry.locked then
      entry.remove_block = "No: locked"
    end
    entry.status_prefix = #state > 0 and (table.concat(state, " · ") .. " · ") or ""
    local status = entry.bare and "bare" or entry.prunable and "prunable" or (entry.status_prefix .. "…")
    local pending = (entry.bare or entry.prunable) and "—" or "…"
    path_width = math.max(path_width, #entry.path)
    entry.branch_label = entry.bare and "—" or branch
    branch_width = math.max(branch_width, #entry.branch_label)
    -- Widest status this row can show once inspection finishes ("unknown" is
    -- the longest status word), so the column fits the data instead of a fixed 25.
    local widest_status = (entry.bare or entry.prunable) and "prunable" or entry.status_prefix .. "unknown"
    status_width = math.max(status_width, #widest_status)
    entry.row = {
      entry.branch_label, status, entry.HEAD or "—", pending, pending, pending,
      entry.remove_block or "…", entry.path:gsub("%c", " "),
    }
  end

  local panel, closed, pending_removal, opening
  local active = {}
  local function order_rows()
    table.sort(visible, function(a, b)
      local av, bv = a[sort_field], b[sort_field]
      if av == bv then return a.index < b.index end
      if av == nil then return false end
      if bv == nil then return true end
      if descending then return av > bv end
      return av < bv
    end)
  end

  local function redraw()
    order_rows()
    if panel and not closed then panel:redraw() end
  end

  local function sort_by(field)
    if sort_field == field then
      descending = not descending
    else
      sort_field, descending = field, true
    end
    redraw()
  end

  local function run(binary, args, timeout, callback)
    if closed then return end
    local handle
    handle = system.exec_async(binary, args, {
      timeout_ms = timeout, max_output_bytes = 512 * 1024, env = { LC_ALL = "C" },
    }, function(result)
      active[handle] = nil
      if not closed then callback(result) end
    end)
    active[handle] = true
  end

  local function activate(entry)
    if busy or opening or not entry or entry.removed then return end
    if entry.bare or entry.prunable then
      ttt.notify("This entry is not an available worktree.", "warn")
      return
    end
    -- File to reopen after the switch so TTT's status-bar branch (which
    -- follows the active file) retargets to the new worktree at once: the
    -- active file's counterpart when it exists there, otherwise an anchor
    -- file from the target checkout. Without either, the old worktree's
    -- tab stays active and the branch remains stale.
    local target = entry.path:gsub("/+$", "")
    local active_file, root = session.active_file, current and current:gsub("/+$", "")
    local has_active = root and entry.path ~= current and active_file and active_file ~= root
      and contains_path(root, active_file)
    if not has_active then
      open_worktree(entry.path)
      return
    end
    local candidate = target .. "/" .. active_file:sub(#root + 2)
    local function open_with(reopen_path)
      opening = false
      open_worktree(entry.path, reopen_path)
    end
    local function open_plain()
      opening = false
      open_worktree(entry.path)
    end
    local function check_regular(path, callback)
      system.exec_async("stat", { "-c", "%F", "--", path }, {
        timeout_ms = 3000, max_output_bytes = 4096, env = { LC_ALL = "C" },
      }, function(result)
        if closed then opening = false return end
        local kind = result.stdout:match("^([^\n]+)")
        callback(result.exit_code == 0 and kind
          and (kind:match("^regular") or kind == "symbolic link") or false)
      end)
    end
    local function find_anchor()
      system.exec_async("git", { "-C", entry.path, "ls-files", "-z", "--cached" }, {
        timeout_ms = 5000, max_output_bytes = 2 * 1024 * 1024, env = { LC_ALL = "C" },
      }, function(result)
        if closed then opening = false return end
        local files = {}
        if result.exit_code == 0 then
          for file in result.stdout:gmatch("[^%z]+") do files[#files + 1] = file end
        end
        local anchor
        for _, name in ipairs({ "README.md", "README.rst", "README.txt", "README", "readme.md" }) do
          for _, file in ipairs(files) do
            if file == name then anchor = file break end
          end
          if anchor then break end
        end
        if not anchor then
          local binary_ext = {
            png = true, jpg = true, jpeg = true, gif = true, ico = true, pdf = true,
            zip = true, gz = true, tar = true, bin = true, exe = true, dll = true, so = true,
          }
          for _, file in ipairs(files) do
            local ext = file:lower():match("%.([^%.]+)$")
            if not ext or not binary_ext[ext] then anchor = file break end
          end
        end
        if not anchor then
          open_plain()
          return
        end
        local anchor_path = target .. "/" .. anchor
        check_regular(anchor_path, function(ok)
          if ok then open_with(anchor_path) else open_plain() end
        end)
      end)
    end
    opening = true
    check_regular(candidate, function(ok)
      if ok then open_with(candidate) else find_anchor() end
    end)
  end

  local function copy_text(text, what)
    if not ttt.clipboard_write then
      ttt.notify("Copying is not available in this TTT version.", "warn")
      return false
    end
    local ok, err = pcall(ttt.clipboard_write, text)
    if not ok then
      ttt.notify("Could not copy " .. what .. ": " .. tostring(err), "error")
      return false
    end
    return true
  end

  local function copy_entry(entry, command)
    if not entry or entry.removed then return end
    selected = entry
    if command == "copy_commit" then
      if not entry.HEAD or entry.HEAD == "" then
        ttt.notify("No commit to copy for this worktree.", "warn")
      elseif copy_text(entry.HEAD, "commit") then
        ttt.notify("Copied commit: " .. entry.HEAD)
      end
    elseif command == "copy_path" then
      if copy_text(entry.path, "path") then
        ttt.notify("Copied path: " .. entry.path:gsub("%c", " "))
      end
    elseif command == "copy_branch" then
      if not entry.branch then
        ttt.notify("This worktree is not on a branch.", "warn")
      elseif copy_text(entry.branch_label, "branch") then
        ttt.notify("Copied branch: " .. entry.branch_label:gsub("%c", " "))
      end
    end
  end

  local function remove_entry(entry)
    if busy or pending_removal or not entry or entry.removed then return end
    if not entry.remote_branch then
      ttt.notify("Cannot remove this worktree: " .. entry.row[7], "warn")
      return
    end
    for _, root in ipairs(session.workspaces or {}) do
      if contains_path(entry.path, root) then
        ttt.notify("Close this worktree in TTT before removing it.", "warn")
        return
      end
    end
    if session.active_file and contains_path(entry.path, session.active_file) then
      ttt.notify("Close the active file in this worktree before removing it.", "warn")
      return
    end
    pending_removal = entry
    redraw()
  end

  local function confirm_removal()
    if closed or busy or not pending_removal then return end
    local entry = pending_removal
    local path, head = entry.path, entry.HEAD
    pending_removal = nil
    busy = true
    redraw()
    local function git(args, timeout, callback)
      system.exec_async("git", args, {
        timeout_ms = timeout, max_output_bytes = 512 * 1024, env = { LC_ALL = "C" },
      }, callback)
    end
    local function stop(message)
      busy = false
      redraw()
      ttt.notify(message, "warn")
    end
    git({ "-C", path, "rev-parse", "--show-toplevel", "HEAD" }, 5000, function(checkout)
      if checkout.exit_code ~= 0 or checkout.stdout ~= path .. "\n" .. head .. "\n" then
        stop("The checkout or HEAD changed. Reopen the worktree list and try again.")
        return
      end
      git(containing_remote_args(directory, head), 8000, function(remote_refs)
        if not containing_remote_branch(remote_refs) then
          stop("Cannot verify that a remote-tracking branch still contains this commit.")
          return
        end
        git({ "-C", directory, "worktree", "remove", "--", path }, 120000, function(result)
          busy = false
          if result.exit_code ~= 0 then
            local detail = result.stderr:gsub("%s+$", "")
            redraw()
            ttt.notify("Git could not remove the worktree: " .. detail, "error")
            return
          end
          entry.removed = true
          for index, visible_entry in ipairs(visible) do
            if visible_entry == entry then
              table.remove(visible, index)
              if selected == entry then selected = visible[index] or visible[index - 1] end
              break
            end
          end
          redraw()
          ttt.notify("Removed worktree: " .. path:gsub("%c", " "))
        end)
      end)
    end)
  end

  local opened = ttt.open_dialog({
    title = "Git Worktrees",
    width = 200,
    height = math.min(30, #entries + 5),
    on_event = function(event)
      if event.type == "key" and event.key == "Delete" then
        remove_entry(selected)
      end
    end,
    render = function(view)
      panel = view
      if pending_removal then
        view:label({ text = "Confirm worktree removal", style = "danger" })
        view:label(pending_removal.path:gsub("%c", " "))
        view:label("Files, including ignored files, will be removed. The branch will remain.")
        view:hstack({ gap = 2, render = function(actions)
          actions:button({ label = "Cancel", on_click = function()
            pending_removal = nil
            redraw()
          end })
          actions:button({ label = "Delete worktree", style = "danger", on_click = confirm_removal })
        end })
        return
      end
      local actions = busy and "Removing…" or "Enter opens · Del removes · Right-click menu"
      view:label(string.format("%d worktrees · %s · %s %s · M/C/S sort",
        #visible, actions, sort_labels[sort_field], descending and "↓" or "↑"))
      local displayed, rows, styles, selected_index = {}, {}, {}, 1
      for index, entry in ipairs(visible) do
        displayed[index] = entry
        rows[index] = entry.row
        styles[index] = (entry.bare or entry.prunable) and "muted" or ""
        if entry == selected then selected_index = index end
      end
      view:table({
        columns = {
          { label = "Branch", width = branch_width },
          { label = "Status", width = status_width },
          { label = "Commit", width = 12 },
          { label = "Size", width = 8, align = "right" },
          { label = "Created", width = 19 },
          { label = "Last modified", width = 19 },
          { label = "Can remove?", width = 21 },
          { label = "Path", width = path_width },
          { label = "", actions = {
            { label = "Open", command = "open" },
            { label = "Del", command = "remove", style = "danger" },
          } },
        },
        rows = rows,
        row_styles = styles,
        selected = selected_index,
        on_select = function(index) selected = displayed[index]; redraw() end,
        on_activate = function(index) activate(displayed[index]) end,
        key_commands = { m = "modified", c = "created", s = "size" },
        node_menu = {
          { label = "Open", command = "open" },
          { label = "Copy commit", command = "copy_commit" },
          { label = "Copy path", command = "copy_path" },
          { label = "Copy branch", command = "copy_branch" },
          { separator = true },
          { label = "Delete worktree", command = "remove" },
        },
        on_command = function(command, index)
          if command == "open" then
            activate(displayed[index])
          elseif command == "remove" then
            remove_entry(displayed[index])
          elseif command:sub(1, 5) == "copy_" then
            copy_entry(displayed[index], command)
          elseif sort_labels[command] then
            sort_by(command)
          end
        end,
      })
      if selected then
        view:label({
          text = selected.branch_label .. " · " .. selected.path:gsub("%c", " "),
          style = "muted",
        })
      end
    end,
    on_close = function()
      closed = true
      for handle in pairs(active) do handle:cancel() end
    end,
  })
  if not opened then return end

  local next_index = 1
  local function next_worktree()
    while next_index <= #entries do
      local entry = entries[next_index]
      next_index = next_index + 1
      if not entry.bare and not entry.prunable and not entry.removed then
        inspect_worktree(entry, run, redraw, next_worktree)
        return
      end
    end
  end
  for _ = 1, math.min(4, #entries) do next_worktree() end
end

local function show_worktrees()
  if busy then return end
  busy = true
  automation.run("session", "", function(session, err)
    local directory = session and repository_directory(session)
    if err or not directory then
      busy = false
      ttt.notify("Open a Git project to list its worktrees.", "warn")
      return
    end

    local args = { "-C", directory, "worktree", "list", "--porcelain", "-z" }
    local options = { timeout_ms = 5000, max_output_bytes = 2 * 1024 * 1024, env = { LC_ALL = "C" } }
    local function listed(result)
      local legacy = args[#args] ~= "-z"
      if not legacy and result.exit_code ~= 0 and result.stderr:find("unknown switch", 1, true) then
        args[#args] = nil
        system.exec_async("git", args, options, listed)
        return
      end
      busy = false
      if result.exit_code ~= 0 then
        ttt.notify("Could not list Git worktrees: " .. result.stderr:gsub("%s+$", ""), "error")
        return
      end

      local output = legacy and legacy_porcelain(result.stdout) or result.stdout
      local entries, current = parse_worktrees(output, directory)
      if #entries == 0 then
        ttt.notify("No Git worktrees found.", "warn")
        return
      end
      show_table(entries, current, directory, session)
    end
    system.exec_async("git", args, options, listed)
  end)
end

ttt.register({
  commands = { { id = "gitWorktrees.pick", title = "Switch worktree", handler = show_worktrees } },
  keybindings = { { key = "ctrl+k w", command = "gitWorktrees.pick" } },
})
