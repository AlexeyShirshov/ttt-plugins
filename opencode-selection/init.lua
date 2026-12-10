local ttt = require("ttt")
local editor = require("ttt.editor")
local json = require("ttt.json")
local system = require("ttt.system")

local new_session = "new"

local function url_encode(value)
  return (value:gsub("[^%w%-%._~]", function(char)
    return string.format("%%%02X", char:byte())
  end))
end

local function api(method, path, body, done)
  local args = { "api", method, path }
  if body then
    local data = json.encode(body)
    -- Linux limits a single command-line argument independently of argv as a whole.
    if #data > 100 * 1024 then
      done(nil, "Selection and prompt are too large. Try a smaller selection.")
      return
    end
    args[#args + 1] = "--data"
    args[#args + 1] = data
  end

  system.exec_async("opencode", args, { timeout_ms = 20000, max_output_bytes = 2 * 1024 * 1024 }, function(result)
    if result.exit_code ~= 0 then
      done(nil, result.timed_out and "OpenCode timed out." or "OpenCode request failed. Check that opencode is on TTT's PATH and its service is available.")
      return
    end
    local ok, response = pcall(json.decode, result.stdout)
    if not ok or type(response) ~= "table" then
      done(nil, "OpenCode returned an invalid response.")
      return
    end
    done(response)
  end)
end

local function read_clipboard()
  if not ttt.clipboard_read then return "" end
  local ok, text = pcall(ttt.clipboard_read)
  return ok and text or ""
end

-- Widgets that own their selection (Markdown Preview's markdown widget)
-- are not reached by editor.copy, but a manual Ctrl+C does copy them.
-- Remember what the last Ctrl+C copied in this session so Ctrl+K A in a
-- panel can use it: capture the clipboard shortly after the keypress
-- (the host copy lands after this listener runs) and keep it only if it
-- actually changed.
local last_copied = nil
local ok_events, events = pcall(require, "ttt.events")
if ok_events and events and events.on and ttt.set_timeout then
  local function capture(before, attempt)
    ttt.set_timeout(attempt == 1 and 100 or 150, function()
      local now = read_clipboard()
      if now ~= before and now:find("%S") then
        last_copied = now
      elseif attempt < 3 then
        capture(before, attempt + 1)
      end
    end)
  end
  events.on("key.press", function(ev)
    if ev.key == "Ctrl-C" then capture(read_clipboard(), 1) end
    return false
  end)
end

local function process_cwd()
  local ok, pwd = pcall(system.env, "PWD")
  if ok and type(pwd) == "string" and pwd:sub(1, 1) == "/" then return pwd end
  return nil
end

local function ask_selection(from_clipboard)
  local path = editor.file_path()
  local directory, source, selection, kind
  if from_clipboard then
    selection = read_clipboard()
    if not selection:find("%S") then
      ttt.notify("Clipboard is empty — copy text first (Ctrl+C), then Ctrl+K V.", "warn")
      return
    end
    if editor.line_count() > 0 and path and path:sub(1, 1) == "/" then
      directory = path:match("^(.*)/[^/]+$")
      if directory == "" then directory = "/" end
    end
    source = "clipboard"
    kind = " (copied text)"
  elseif editor.line_count() == 0 then
    -- Not a buffer tab (Markdown Preview, a diff or another panel): its
    -- selection lives in the panel, not the editor buffer. Do not consult
    -- editor.selection() here at all: for content tabs the editor pane
    -- keeps the previous buffer tab's selection object, so it can report
    -- a stale source fragment (with ActiveCursor at 0,0). Instead,
    -- editor.copy puts the panel selection on the clipboard (like Ctrl+C);
    -- read it back. Widgets that own their selection (Markdown Preview's
    -- markdown widget) are not reached by editor.copy — for those, fall
    -- back to the text the user's last Ctrl+C copied in this session.
    -- The line_count check is what keeps this out of buffer tabs, where
    -- editor.copy with no selection would copy the whole current line
    -- instead.
    local before = read_clipboard()
    if ttt.exec_command then ttt.exec_command("editor.copy") end
    local copied = read_clipboard()
    if copied ~= before and copied:find("%S") then
      selection = copied
      source = tostring(path) .. " (panel selection)"
      kind = ""
    elseif last_copied and copied == last_copied then
      -- editor.copy could not reach the selection (e.g. Markdown
      -- Preview), but the user's last Ctrl+C in this session copied it
      -- and the clipboard still holds exactly that text.
      selection = copied
      source = "clipboard"
      kind = " (copied text)"
    else
      ttt.notify("No selection copied. Select text, copy it with Ctrl+C, then press Ctrl+K A.", "warn")
      return
    end
  else
    local range = editor.selection()
    selection = range.active and editor.selection_text() or ""
    if selection == "" then
      ttt.notify("Select text in the editor first. In panels, use Ctrl+K A there, or copy text (Ctrl+C) and use Ctrl+K V.", "warn")
      return
    end
    if not path or path:sub(1, 1) ~= "/" then
      ttt.notify("Give the file a path before asking OpenCode.", "warn")
      return
    end
    directory = path:match("^(.*)/[^/]+$")
    if directory == "" then directory = "/" end
    source = string.format("%s:%d:%d–%d:%d",
      path, range.start_line, range.start_col, range.end_line, range.end_col)
    kind = " (editor buffer)"
  end
  -- Panel/clipboard modes do not know the source file. Fall back to the
  -- directory TTT was launched from so the dialog can still offer a new
  -- session in that project; if it does not resolve (see below), the
  -- dialog drops back to listing recent sessions across projects.
  local guessed = false
  if not directory then
    directory = process_cwd()
    guessed = directory ~= nil
  end
  local new_title = "TTT: " .. editor.file_name():gsub("%c", " ")
  local items = directory and { { id = new_session, label = "New session in this project" } } or {}
  local labels = directory and { [new_session] = items[1].label } or {}
  -- New session is the default target: typing a prompt and pressing
  -- Enter (or Ctrl+Enter, which the input widget also treats as submit)
  -- creates it without first picking a session in the list.
  local prompt, selected, cursor, project = "", directory and new_session or nil, nil, nil
  -- The session title comes from the user's prompt (first non-empty
  -- line, whitespace collapsed, truncated), not the file name.
  local function session_title()
    for line in (prompt .. "\n"):gmatch("(.-)\n") do
      local t = line:gsub("%c", " "):gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
      if t ~= "" then
        local runes, cut = 0, nil
        for i = 1, #t do
          local b = t:byte(i)
          if b < 0x80 or b >= 0xC0 then
            runes = runes + 1
            if runes == 81 then cut = i; break end
          end
        end
        if cut then t = t:sub(1, cut - 1) .. "…" end
        return t
      end
    end
    return new_title
  end
  local panel, request, closing
  local new_session_id, new_session_created
  local loading, sending = true, false
  local listed = false
  local status = directory and "Loading project sessions…" or "Loading sessions…"

  local function update(message)
    status = message
    if panel and not closing then panel:redraw() end
  end

  local function load_page()
    loading = true
    update(directory and "Loading project sessions…" or "Loading sessions…")
    -- Without a project (panel selection) list recent sessions across
    -- projects; the badge shows each session's directory.
    local query = project and ("/api/session?project=" .. url_encode(project.id) .. "&archived=false&parentID=null&limit=50")
      or "/api/session?archived=false&parentID=null&limit=50"
    if cursor then query = "/api/session?cursor=" .. url_encode(cursor) end
    api("get", query, nil, function(response, err)
      if closing then return end
      loading = false
      if not response or type(response.data) ~= "table" then
        update(err or "OpenCode returned no session list.")
        return
      end
      listed = true
      for _, session in ipairs(response.data) do
        if (not project or session.projectID == project.id) and type(session.id) == "string" and not labels[session.id] then
          local title = session.title or "Untitled session"
          local location = session.location and session.location.directory
          local badge = (project and location == project.directory and "this project") or location
          labels[session.id] = title:gsub("%c", " ")
          items[#items + 1] = { id = session.id, label = labels[session.id], badge = badge }
        end
      end
      local next_cursor = response.cursor and response.cursor.next
      cursor = type(next_cursor) == "string" and next_cursor ~= cursor and next_cursor or nil
      if not selected and items[1] then selected = items[1].id end
      update(selected and ("To: " .. labels[selected]) or "Choose a session, then Send.")
    end)
  end

  local function submit()
    if sending or loading then return end
    if (directory and not project) or not selected or (selected == new_session and not project)
        or not prompt:find("%S") then
      update("Choose a session and enter a prompt.")
      return
    end
    local text = prompt .. "\n\nSelected text from " .. source .. kind .. ":\n" .. selection
    if selected == new_session and not new_session_id then
      new_session_id = "ses_ttt_" .. crypto.uuid()
    end
    if not request or request.target ~= selected or request.text ~= text then
      request = {
        target = selected,
        text = text,
        session_id = selected == new_session and new_session_id or selected,
        message_id = "msg_ttt_" .. crypto.uuid(),
      }
    end
    local draft = request
    local payload = { id = draft.message_id, text = text, delivery = "queue" }
    if #json.encode(payload) > 100 * 1024 then
      update("Selection and prompt are too large. Try a smaller selection.")
      return
    end
    sending = true
    update("Sending to OpenCode…")

    local function send()
      api("post", "/api/session/" .. url_encode(draft.session_id) .. "/prompt", payload, function(response, err)
        sending = false
        if not response or type(response.data) ~= "table" then
          update((err or "OpenCode did not confirm receipt.") .. " Send again to retry this draft.")
          return
        end
        if not closing then ttt.close_dialog() end
        ttt.notify("Sent to OpenCode: " .. draft.session_id)
      end)
    end

    if selected ~= new_session or new_session_created then
      send()
      return
    end
    local session = { id = draft.session_id, title = session_title(), location = { directory = project.directory } }
    api("post", "/api/session", session, function(response, err)
      if not response or type(response.data) ~= "table" or response.data.id ~= draft.session_id then
        sending = false
        update((err or "OpenCode did not confirm session creation.") .. " Send again to retry.")
        return
      end
      new_session_created = true
      send()
    end)
  end

  local opened = ttt.open_dialog({
    title = "Ask OpenCode",
    width = 96,
    height = 24,
    on_close = function() closing = true end,
    render = function(view)
      panel = view
      view:label(source)
      view:input({
        margin_top = 1,
        placeholder = "What should OpenCode do with the selected text?",
        autofocus = true,
        wrap = true,
        max_rows = 4,
        on_change = function(text) prompt = text end,
        on_submit = submit,
      })
      view:label({ text = status, margin_top = 1 })
      -- height = 1: an hstack without a fixed height measures as a grow
      -- child and would split the dialog's spare height with the list,
      -- pushing the sessions far below the buttons.
      view:hstack({ gap = 2, height = 1, margin_top = 1, render = function(actions)
        actions:button({ label = "Send", on_click = submit })
        if cursor then
          actions:button({ label = "Load more", on_click = function()
            if not loading and not sending then load_page() end
          end })
        end
      end })
      if project or listed then
        view:list({
          margin_top = 1,
          items = items,
          active = selected,
          badge_right = true,
          on_select = function(node)
            if sending then return end
            selected = node.id
            update("To: " .. labels[selected])
          end,
        })
      end
    end,
  })
  if not opened then return end

  if not directory then
    -- Panel selection with no launch directory either: list recent
    -- sessions across projects, with no new-session entry.
    load_page()
    return
  end
  api("get", "/api/location?location%5Bdirectory%5D=" .. url_encode(directory), nil, function(response, err)
    if closing then return end
    if not response or type(response.project) ~= "table"
        or type(response.project.id) ~= "string" or type(response.project.directory) ~= "string" then
      if guessed then
        -- The launch directory is not an OpenCode project: drop the
        -- new-session entry and list recent sessions instead.
        directory = nil
        for i = #items, 1, -1 do
          if items[i].id == new_session then table.remove(items, i) end
        end
        labels[new_session] = nil
        selected = nil
        load_page()
        return
      end
      loading = false
      update(err or "OpenCode could not resolve this project.")
      return
    end
    project = response.project
    load_page()
  end)
end

ttt.register({
  commands = {
    { id = "opencode.askSelection", title = "Ask about selection", handler = function() ask_selection(false) end },
    { id = "opencode.askClipboard", title = "Ask about clipboard", handler = function() ask_selection(true) end },
  },
  keybindings = {
    { key = "ctrl+k a", command = "opencode.askSelection" },
    { key = "ctrl+k v", command = "opencode.askClipboard" },
  },
})
