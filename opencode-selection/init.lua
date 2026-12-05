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

local function ask_selection()
  local range = editor.selection()
  if not range.active then
    ttt.notify("Select text before asking OpenCode.", "warn")
    return
  end
  local path = editor.file_path()
  if not path or path:sub(1, 1) ~= "/" then
    ttt.notify("Give the file a path before asking OpenCode.", "warn")
    return
  end
  local selection = editor.selection_text()
  local directory = path:match("^(.*)/[^/]+$")
  if directory == "" then directory = "/" end
  local source = string.format("%s:%d:%d–%d:%d",
    path, range.start_line, range.start_col, range.end_line, range.end_col)
  local new_title = "TTT: " .. editor.file_name():gsub("%c", " ")
  local items = { { id = new_session, label = "New session in this checkout" } }
  local labels = { [new_session] = items[1].label }
  local prompt, selected, cursor, project = "", nil, nil, nil
  local panel, request, closing
  local new_session_id, new_session_created
  local loading, sending = true, false
  local status = "Loading project sessions…"

  local function update(message)
    status = message
    if panel and not closing then panel:redraw() end
  end

  local function load_page()
    loading = true
    update("Loading project sessions…")
    local query = "/api/session?project=" .. url_encode(project.id) .. "&archived=false&parentID=null&limit=50"
    if cursor then query = "/api/session?cursor=" .. url_encode(cursor) end
    api("get", query, nil, function(response, err)
      if closing then return end
      loading = false
      if not response or type(response.data) ~= "table" then
        update(err or "OpenCode returned no session list.")
        return
      end
      for _, session in ipairs(response.data) do
        if session.projectID == project.id and type(session.id) == "string" and not labels[session.id] then
          local title = session.title or "Untitled session"
          local location = session.location and session.location.directory
          local badge = location == project.directory and "this checkout" or location
          labels[session.id] = title:gsub("%c", " ")
          items[#items + 1] = { id = session.id, label = labels[session.id], badge = badge }
        end
      end
      local next_cursor = response.cursor and response.cursor.next
      cursor = type(next_cursor) == "string" and next_cursor ~= cursor and next_cursor or nil
      update(selected and ("To: " .. labels[selected]) or "Choose a session, then Send.")
    end)
  end

  local function submit()
    if sending or loading then return end
    if not project or not selected or not prompt:find("%S") then
      update("Choose a session and enter a prompt.")
      return
    end
    local text = prompt .. "\n\nSelected text from " .. source .. " (editor buffer):\n" .. selection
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
    local session = { id = draft.session_id, title = new_title, location = { directory = project.directory } }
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
        placeholder = "What should OpenCode do with the selected text?",
        autofocus = true,
        wrap = true,
        max_rows = 4,
        on_change = function(text) prompt = text end,
        on_submit = submit,
      })
      view:label(status)
      view:hstack({ gap = 2, render = function(actions)
        actions:button({ label = "Send", on_click = submit })
        if cursor then
          actions:button({ label = "Load more", on_click = function()
            if not loading and not sending then load_page() end
          end })
        end
      end })
      if project then
        view:list({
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

  api("get", "/api/location?location%5Bdirectory%5D=" .. url_encode(directory), nil, function(response, err)
    if closing then return end
    if not response or type(response.project) ~= "table"
        or type(response.project.id) ~= "string" or type(response.project.directory) ~= "string" then
      loading = false
      update(err or "OpenCode could not resolve this project.")
      return
    end
    project = response.project
    load_page()
  end)
end

ttt.register({
  commands = { { id = "opencode.askSelection", title = "Ask about selection", handler = ask_selection } },
  keybindings = { { key = "ctrl+k a", command = "opencode.askSelection" } },
})
