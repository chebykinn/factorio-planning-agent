-- Planning Agent mod: in-game chat UI driven by an external agent daemon over RCON.
--
-- The daemon polls `remote.call("planning-agent", "poll")` for user events (chat
-- input, question/permission answers, interrupts) and pushes agent events back
-- via `remote.call("planning-agent", "push", json)`. World actions (ghost
-- placement etc.) go through `remote.call("planning-agent", "tool", json)`.
--
-- Multiple chats: storage.chats[id] each hold an append-only log and their own
-- agent state; every protocol event carries a `chat` id and the daemon runs
-- one agent session per chat. Players each view one chat at a time
-- (storage.player_chat) and can create/rename chats from the window header.
-- Per-player GUI element refs live in storage.ui[player_index].

local mod_gui = require("mod-gui")

local CHAT_WIDTH = 460
local INPUT_MIN_HEIGHT = 32
local INPUT_MAX_HEIGHT = 140
local INPUT_LINE_HEIGHT = 20
local INPUT_WRAP_CHARS = 44 -- rough chars-per-line at the input box width

-- Enter can only send from a single-line textfield (text-boxes never confirm
-- and steal all key input while focused — engine limitation), so the input has
-- two modes: textfield (Enter sends) and text-box (multi-line, Send button).
local function add_input_widget(ui, player_index)
  storage.player_multiline = storage.player_multiline or {} -- field may postdate the save
  local multiline = storage.player_multiline[player_index]
  local input
  if multiline then
    input = ui.input_row.add { type = "text-box", name = "ca_input", index = 1 }
    input.word_wrap = true
    input.style.height = INPUT_MIN_HEIGHT
    input.tooltip = "Multi-line mode: Enter adds a newline, Send sends"
  else
    input = ui.input_row.add { type = "textfield", name = "ca_input", index = 1 }
    input.tooltip = "Enter sends — toggle ¶ for multi-line input"
  end
  input.style.width = CHAT_WIDTH - 170
  ui.input = input
  return input
end

-- grow the multi-line input with its content (explicit newlines + a wrap estimate)
local function resize_input(input)
  if input.type ~= "text-box" then return end
  local lines = 0
  for line in (input.text .. "\n"):gmatch("([^\n]*)\n") do
    lines = lines + math.max(1, math.ceil(#line / INPUT_WRAP_CHARS))
  end
  local h = 12 + math.max(1, lines) * INPUT_LINE_HEIGHT
  input.style.height = math.max(INPUT_MIN_HEIGHT, math.min(INPUT_MAX_HEIGHT, h))
end

-- ---------------------------------------------------------------------------
-- storage & chats
-- ---------------------------------------------------------------------------

local update_chat_selectors -- forward decl (defined with the UI code)

local function make_chat(id, name)
  return {
    id = id,
    name = name,
    log = {},
    tool_items = {}, -- daemon tool id -> log item
    current_assistant = nil, -- streaming target item
    agent_state = "idle", -- idle | running | ended
    phase = "",
    phase_started = 0,
  }
end

local function new_chat(name)
  storage.next_chat_id = (storage.next_chat_id or 0) + 1
  local id = tostring(storage.next_chat_id)
  local chat = make_chat(id, name or ("Chat " .. id))
  storage.chats[id] = chat
  table.insert(storage.chat_order, id)
  return chat
end

local function ensure_chat(id)
  id = tostring(id or "1")
  local chat = storage.chats[id]
  if not chat then
    chat = make_chat(id, "Chat " .. id)
    storage.chats[id] = chat
    table.insert(storage.chat_order, id)
    local n = tonumber(id)
    if n and n > (storage.next_chat_id or 0) then storage.next_chat_id = n end
    if update_chat_selectors then update_chat_selectors() end
  end
  return chat
end

local function init_storage()
  storage.outbox = storage.outbox or {} -- events for the daemon to poll
  storage.ui = storage.ui or {} -- player_index -> {frame, scroll, input, ...}
  storage.next_id = storage.next_id or 1
  storage.scroll_fix = storage.scroll_fix or {} -- player_index -> deadline tick
  storage.player_chat = storage.player_chat or {} -- player_index -> chat id
  storage.player_multiline = storage.player_multiline or {} -- player_index -> multi-line input?
  if not storage.chats then
    storage.chats = {}
    storage.chat_order = {}
    local chat = new_chat("Chat 1")
    -- migrate the single pre-multichat conversation
    if storage.log and #storage.log > 0 then
      chat.log = storage.log
      chat.tool_items = storage.tool_items or {}
      chat.current_assistant = storage.current_assistant
      chat.agent_state = storage.agent_state or "idle"
      chat.phase = storage.phase or ""
      chat.phase_started = storage.phase_started or 0
    end
    storage.log = nil
    storage.tool_items = nil
    storage.current_assistant = nil
    storage.agent_state = nil
    storage.phase = nil
    storage.phase_started = nil
  end
end

script.on_init(init_storage)
script.on_configuration_changed(init_storage)

local function active_chat_id(player_index)
  local id = storage.player_chat[player_index]
  if not (id and storage.chats[id]) then id = storage.chat_order[1] end
  return id
end

local function split(s, sep)
  local out = {}
  for part in string.gmatch(s, "([^" .. sep .. "]+)") do
    table.insert(out, part)
  end
  return out
end

-- find a log item (and its chat) by item id, across all chats
local function find_item(item_id)
  for _, cid in ipairs(storage.chat_order) do
    local chat = storage.chats[cid]
    for _, item in ipairs(chat.log) do
      if item.id == item_id then return chat, item end
    end
  end
end

-- ---------------------------------------------------------------------------
-- rendering
-- ---------------------------------------------------------------------------

local COLORS = {
  user = { r = 0.55, g = 0.85, b = 1 },
  tool = { r = 0.65, g = 0.65, b = 0.65 },
  status = { r = 0.95, g = 0.7, b = 0.35 },
  summary = { r = 0.55, g = 0.8, b = 0.55 },
}

local function add_wrapped_label(parent, caption, color, bold, index)
  local args = { type = "label", caption = caption }
  if index then args.index = index end
  local l = parent.add(args)
  l.style.single_line = false
  l.style.maximal_width = CHAT_WIDTH - 24
  if color then l.style.font_color = color end
  if bold then l.style.font = "default-bold" end
  return l
end

local function render_question_form(ui, parent, item)
  local form = parent.add { type = "flow", direction = "vertical", name = "ca_form|" .. item.id }
  for qi, q in ipairs(item.questions) do
    add_wrapped_label(form, q.header or "Question", COLORS.status, true)
    add_wrapped_label(form, q.question or "")
    for oi, opt in ipairs(q.options or {}) do
      local el = form.add {
        type = q.multiSelect and "checkbox" or "radiobutton",
        name = "ca_opt|" .. item.id .. "|" .. qi .. "|" .. oi,
        state = false,
        caption = opt.label,
      }
      if opt.description and opt.description ~= "" then
        el.tooltip = opt.description
      end
    end
    local other = form.add { type = "flow", direction = "horizontal" }
    other.add { type = "label", caption = "Other:" }
    local tf = other.add { type = "textfield", name = "ca_other|" .. item.id .. "|" .. qi }
    tf.style.width = 260
  end
  local b = form.add { type = "button", name = "ca_submit|" .. item.id, caption = "Submit" }
  b.style.top_margin = 4
  ui.forms[item.id] = form
end

local function render_permission_form(ui, parent, item)
  local form = parent.add { type = "flow", direction = "vertical", name = "ca_form|" .. item.id }
  add_wrapped_label(form, "Permission: " .. (item.tool or "?"), COLORS.status, true)
  if item.detail and item.detail ~= "" then
    add_wrapped_label(form, item.detail, COLORS.tool)
  end
  local row = form.add { type = "flow", direction = "horizontal" }
  row.add { type = "button", name = "ca_perm|" .. item.id .. "|allow", caption = "Allow", style = "confirm_button" }
  row.add { type = "button", name = "ca_perm|" .. item.id .. "|allow_always", caption = "Always" }
  row.add { type = "button", name = "ca_perm|" .. item.id .. "|deny", caption = "Deny", style = "red_button" }
  ui.forms[item.id] = form
end

local function tool_caption(item)
  local caption = "⚙ " .. (item.name or "?")
  if item.detail and item.detail ~= "" then caption = caption .. "  " .. item.detail end
  if item.result == "ok" then caption = caption .. "  ✓" end
  if item.result == "error" then caption = caption .. "  ✗" end
  if item.secs then caption = caption .. " " .. item.secs .. "s" end
  return caption
end

local function render_item(ui, item)
  local scroll = ui.scroll
  if not (scroll and scroll.valid) then return end
  if item.kind == "user" then
    add_wrapped_label(scroll, "[" .. (item.player or "?") .. "] " .. item.text, COLORS.user, true)
  elseif item.kind == "assistant" then
    local l = add_wrapped_label(scroll, item.text)
    ui.labels[item.id] = l
  elseif item.kind == "tool" then
    local l = add_wrapped_label(scroll, tool_caption(item), COLORS.tool)
    ui.labels[item.id] = l
  elseif item.kind == "status" then
    add_wrapped_label(scroll, item.text, COLORS.status)
  elseif item.kind == "question" then
    if item.resolved then
      add_wrapped_label(scroll, item.resolved, COLORS.summary)
    else
      render_question_form(ui, scroll, item)
    end
  elseif item.kind == "permission" then
    if item.resolved then
      add_wrapped_label(scroll, item.resolved, COLORS.summary)
    else
      render_permission_form(ui, scroll, item)
    end
  end
  scroll.scroll_to_bottom()
end

-- run fn for every open UI; viewing_chat filters to UIs showing that chat
local function for_each_ui(fn, viewing_chat)
  for player_index, ui in pairs(storage.ui) do
    if ui.frame and ui.frame.valid then
      if not viewing_chat or ui.chat_id == viewing_chat then fn(ui) end
    else
      storage.ui[player_index] = nil
    end
  end
end

local function append_item(chat, item)
  item.id = storage.next_id
  storage.next_id = storage.next_id + 1
  table.insert(chat.log, item)
  for_each_ui(function(ui) render_item(ui, item) end, chat.id)
  return item
end

-- ---------------------------------------------------------------------------
-- status bar (per chat): agent state + phase + elapsed timer
-- ---------------------------------------------------------------------------

local STATE_COLORS = {
  idle = { r = 0.65, g = 0.65, b = 0.65 },
  running = { r = 0.55, g = 0.9, b = 0.55 },
  ended = { r = 0.9, g = 0.5, b = 0.4 },
}

local function status_caption(chat)
  local state = chat.agent_state or "idle"
  local s = "● " .. state
  if chat.phase and chat.phase ~= "" then s = s .. " — " .. chat.phase end
  if state == "running" then
    local secs = math.floor((game.tick - (chat.phase_started or game.tick)) / 60)
    s = s .. " · " .. secs .. "s"
  end
  return s
end

local function update_status_bars(chat_id)
  for_each_ui(function(ui)
    local chat = storage.chats[ui.chat_id]
    if chat and ui.phase_label and ui.phase_label.valid then
      ui.phase_label.caption = status_caption(chat)
      ui.phase_label.style.font_color = STATE_COLORS[chat.agent_state] or STATE_COLORS.idle
    end
  end, chat_id)
end

local function set_phase(chat, text)
  text = text or ""
  if text ~= chat.phase then
    chat.phase = text
    chat.phase_started = game.tick
  end
  update_status_bars(chat.id)
end

local function set_agent_state(chat, state)
  state = state or "idle"
  if state ~= chat.agent_state then
    chat.agent_state = state
    chat.phase_started = game.tick
  end
  update_status_bars(chat.id)
end

-- Replace a resolved question/permission form with a summary label, in place.
local function resolve_item(chat, item, summary)
  if item.resolved then return end
  item.resolved = summary
  for_each_ui(function(ui)
    local form = ui.forms[item.id]
    if form and form.valid then
      local parent = form.parent
      local index = form.get_index_in_parent()
      form.destroy()
      add_wrapped_label(parent, summary, COLORS.summary, false, index)
    end
    ui.forms[item.id] = nil
  end, chat.id)
end

-- ---------------------------------------------------------------------------
-- main window
-- ---------------------------------------------------------------------------

local function destroy_ui(player_index)
  local ui = storage.ui[player_index]
  if ui then
    if ui.frame and ui.frame.valid then ui.frame.destroy() end
    if ui.copy_frame and ui.copy_frame.valid then ui.copy_frame.destroy() end
    if ui.rename_frame and ui.rename_frame.valid then ui.rename_frame.destroy() end
    if ui.delete_frame and ui.delete_frame.valid then ui.delete_frame.destroy() end
  end
  storage.ui[player_index] = nil
end

-- Plain-text transcript for the copy dialog (labels aren't selectable, so the
-- whole log is offered in a selectable text-box instead).
local function transcript_text(chat)
  local lines = {}
  for _, item in ipairs(chat.log) do
    if item.kind == "user" then
      table.insert(lines, "[" .. (item.player or "?") .. "] " .. item.text)
    elseif item.kind == "assistant" then
      table.insert(lines, "Claude: " .. item.text)
    elseif item.kind == "tool" then
      table.insert(lines, "  " .. tool_caption(item))
    elseif item.kind == "status" then
      table.insert(lines, "-- " .. (item.text or ""))
    elseif (item.kind == "question" or item.kind == "permission") and item.resolved then
      table.insert(lines, "-- " .. item.resolved)
    end
  end
  return table.concat(lines, "\n")
end

local function make_dialog(player, name, title)
  local frame = player.gui.screen.add { type = "frame", name = name, direction = "vertical" }
  frame.auto_center = true
  local titlebar = frame.add { type = "flow", direction = "horizontal" }
  titlebar.drag_target = frame
  local t = titlebar.add { type = "label", caption = title, style = "frame_title" }
  t.drag_target = frame
  local drag = titlebar.add { type = "empty-widget", style = "draggable_space_header" }
  drag.style.horizontally_stretchable = true
  drag.style.height = 24
  drag.drag_target = frame
  local close = titlebar.add { type = "button", name = name .. "_close", caption = "✕" }
  close.style.width = 32
  close.style.padding = 0
  return frame
end

local function toggle_copy_dialog(player)
  local ui = storage.ui[player.index]
  if not ui then return end
  if ui.copy_frame and ui.copy_frame.valid then
    ui.copy_frame.destroy()
    ui.copy_frame = nil
    return
  end
  local chat = storage.chats[ui.chat_id]
  if not chat then return end
  local frame = make_dialog(player, "ca_copy_frame", "Copy: " .. chat.name)
  local tb = frame.add { type = "text-box", name = "ca_copy_text" }
  tb.style.width = CHAT_WIDTH + 20
  tb.style.height = 380
  tb.word_wrap = true
  tb.read_only = true
  tb.text = transcript_text(chat)
  local hint = frame.add { type = "label", caption = "Text is pre-selected — press Ctrl+C (Cmd+C) to copy." }
  hint.style.font_color = COLORS.tool
  tb.focus()
  tb.select_all()
  ui.copy_frame = frame
end

local function toggle_rename_dialog(player)
  local ui = storage.ui[player.index]
  if not ui then return end
  if ui.rename_frame and ui.rename_frame.valid then
    ui.rename_frame.destroy()
    ui.rename_frame = nil
    return
  end
  local chat = storage.chats[ui.chat_id]
  if not chat then return end
  local frame = make_dialog(player, "ca_rename_frame", "Rename chat")
  local row = frame.add { type = "flow", direction = "horizontal" }
  local tf = row.add { type = "textfield", name = "ca_rename_input", text = chat.name }
  tf.style.width = 260
  row.add { type = "button", name = "ca_rename_ok", caption = "OK", style = "confirm_button" }
  tf.focus()
  tf.select_all()
  ui.rename_frame = frame
end

local function chat_names()
  local names = {}
  for _, cid in ipairs(storage.chat_order) do
    table.insert(names, storage.chats[cid].name)
  end
  return names
end

local function chat_index(chat_id)
  for i, cid in ipairs(storage.chat_order) do
    if cid == chat_id then return i end
  end
  return 1
end

-- refresh every open UI's chat dropdown (after create/rename)
update_chat_selectors = function()
  local names = chat_names()
  for_each_ui(function(ui)
    if ui.chat_select and ui.chat_select.valid then
      ui.chat_select.items = names
      ui.chat_select.selected_index = chat_index(ui.chat_id)
    end
  end)
end

local function switch_chat(player, chat_id)
  local ui = storage.ui[player.index]
  if not (ui and storage.chats[chat_id]) then return end
  storage.player_chat[player.index] = chat_id
  ui.chat_id = chat_id
  ui.labels = {}
  ui.forms = {}
  ui.scroll.clear()
  for _, item in ipairs(storage.chats[chat_id].log) do render_item(ui, item) end
  if ui.chat_select and ui.chat_select.valid then
    ui.chat_select.selected_index = chat_index(chat_id)
  end
  if ui.copy_frame and ui.copy_frame.valid then
    ui.copy_frame.destroy()
    ui.copy_frame = nil
  end
  if ui.rename_frame and ui.rename_frame.valid then
    ui.rename_frame.destroy()
    ui.rename_frame = nil
  end
  if ui.delete_frame and ui.delete_frame.valid then
    ui.delete_frame.destroy()
    ui.delete_frame = nil
  end
  update_status_bars(chat_id)
  storage.scroll_fix = storage.scroll_fix or {}
  storage.scroll_fix[player.index] = game.tick + 15
end

local function toggle_delete_dialog(player)
  local ui = storage.ui[player.index]
  if not ui then return end
  if ui.delete_frame and ui.delete_frame.valid then
    ui.delete_frame.destroy()
    ui.delete_frame = nil
    return
  end
  local chat = storage.chats[ui.chat_id]
  if not chat then return end
  local frame = make_dialog(player, "ca_delete_frame", "Delete chat")
  add_wrapped_label(frame, "Delete '" .. chat.name .. "'? This removes its history from the game AND ends the agent's memory of it.", COLORS.status)
  local row = frame.add { type = "flow", direction = "horizontal" }
  row.add { type = "button", name = "ca_chat_delete_ok", caption = "Delete", style = "red_button" }
  row.add { type = "button", name = "ca_delete_frame_close", caption = "Cancel" }
  ui.delete_frame = frame
end

local function delete_chat(chat_id)
  local chat = storage.chats[chat_id]
  if not chat then return end
  storage.chats[chat_id] = nil
  for i, cid in ipairs(storage.chat_order) do
    if cid == chat_id then
      table.remove(storage.chat_order, i)
      break
    end
  end
  if #storage.chat_order == 0 then new_chat() end
  -- tell the daemon to stop the session and forget its transcript mapping.
  -- The tombstone survives daemon restarts: the outbox gets cleared on every
  -- daemon reconnect, so a delete queued while the daemon was down would
  -- otherwise be lost and the chat resurrected by history replay.
  storage.deleted_chats = storage.deleted_chats or {}
  storage.deleted_chats[chat_id] = true
  table.insert(storage.outbox, { type = "delete_chat", chat = chat_id })
  local fallback = storage.chat_order[1]
  for player_index, cid in pairs(storage.player_chat) do
    if cid == chat_id then storage.player_chat[player_index] = fallback end
  end
  for player_index, ui in pairs(storage.ui) do
    if ui.frame and ui.frame.valid and ui.chat_id == chat_id then
      local player = game.get_player(player_index)
      if player then switch_chat(player, fallback) end
    end
  end
  update_chat_selectors()
end

local function build_ui(player)
  destroy_ui(player.index)
  local chat_id = active_chat_id(player.index)
  local frame = player.gui.screen.add { type = "frame", name = "ca_frame", direction = "vertical" }
  frame.auto_center = true

  local titlebar = frame.add { type = "flow", direction = "horizontal" }
  titlebar.drag_target = frame
  local title = titlebar.add { type = "label", caption = "Planning Agent", style = "frame_title" }
  title.drag_target = frame
  local drag = titlebar.add { type = "empty-widget", style = "draggable_space_header" }
  drag.style.horizontally_stretchable = true
  drag.style.height = 24
  drag.drag_target = frame
  local copy = titlebar.add { type = "button", name = "ca_copy", caption = "Copy" }
  copy.style.width = 56
  copy.tooltip = "Open the transcript in a selectable text box"
  local close = titlebar.add { type = "button", name = "ca_close", caption = "✕" }
  close.style.width = 32
  close.style.padding = 0

  -- chat picker row: dropdown + new + rename
  local picker = frame.add { type = "flow", direction = "horizontal" }
  local select = picker.add { type = "drop-down", name = "ca_chat_select", items = chat_names(), selected_index = chat_index(chat_id) }
  select.style.horizontally_stretchable = true
  select.style.width = CHAT_WIDTH - 110
  local newb = picker.add { type = "button", name = "ca_chat_new", caption = "+" }
  newb.style.width = 36
  newb.style.padding = 0
  newb.tooltip = "New chat"
  local ren = picker.add { type = "button", name = "ca_chat_rename", caption = "✎" }
  ren.style.width = 36
  ren.style.padding = 0
  ren.tooltip = "Rename this chat"
  local del = picker.add { type = "button", name = "ca_chat_delete", caption = "Del" }
  del.style.width = 44
  del.style.padding = 0
  del.tooltip = "Delete this chat (asks to confirm)"

  local scroll = frame.add { type = "scroll-pane", name = "ca_scroll", direction = "vertical" }
  scroll.style.width = CHAT_WIDTH
  scroll.style.height = 380
  scroll.vertical_scroll_policy = "always"

  local phase_label = frame.add { type = "label" }

  local input_row = frame.add { type = "flow", direction = "horizontal" }
  input_row.style.vertical_align = "bottom"
  local mode = input_row.add { type = "button", name = "ca_input_mode", caption = "¶" }
  mode.style.width = 36
  mode.style.padding = 0
  mode.tooltip = "Toggle multi-line input (single-line sends on Enter; multi-line uses the Send button)"
  local send = input_row.add { type = "button", name = "ca_send", caption = "Send", style = "confirm_button" }
  send.tooltip = "Send"
  local stop = input_row.add { type = "button", name = "ca_stop", caption = "■" }
  stop.style.width = 36
  stop.style.padding = 0
  stop.tooltip = "Interrupt the agent"

  local ui = {
    frame = frame, scroll = scroll, input_row = input_row, phase_label = phase_label,
    chat_select = select, chat_id = chat_id, forms = {}, labels = {},
  }
  storage.ui[player.index] = ui
  local input = add_input_widget(ui, player.index)
  storage.player_chat[player.index] = chat_id
  for _, item in ipairs(storage.chats[chat_id].log) do render_item(ui, item) end
  update_status_bars(chat_id)
  -- scroll_to_bottom only sticks once the window has been laid out, which
  -- happens client-side a few ticks after creation — keep scrolling briefly.
  storage.scroll_fix = storage.scroll_fix or {}
  storage.scroll_fix[player.index] = game.tick + 15
  player.opened = frame
  input.focus()
end

local function toggle_ui(player)
  local ui = storage.ui[player.index]
  if ui and ui.frame and ui.frame.valid then
    destroy_ui(player.index)
  else
    build_ui(player)
  end
end

local function ensure_button(player)
  local flow = mod_gui.get_button_flow(player)
  if not flow.ca_toggle then
    flow.add { type = "button", name = "ca_toggle", caption = "Claude", style = mod_gui.button_style }
  end
end

-- ---------------------------------------------------------------------------
-- outbound (player -> daemon)
-- ---------------------------------------------------------------------------

local function enqueue_input(chat, text, player_name)
  if storage.deleted_chats then storage.deleted_chats[chat.id] = nil end
  append_item(chat, { kind = "user", text = text, player = player_name })
  table.insert(storage.outbox, { type = "input", chat = chat.id, text = text, player = player_name })
end

local function player_send(player)
  local ui = storage.ui[player.index]
  if not (ui and ui.input and ui.input.valid) then return end
  local chat = storage.chats[ui.chat_id]
  if not chat then return end
  local text = ui.input.text
  if text == nil or text:match("^%s*$") then return end
  ui.input.text = ""
  resize_input(ui.input)
  ui.input.focus()
  enqueue_input(chat, text, player.name)
end

local function collect_answers(form, item)
  local answers = {}
  for qi = 1, #item.questions do answers[qi] = { selected = {} } end
  local function walk(el)
    for _, child in pairs(el.children) do
      local parts = split(child.name or "", "|")
      if parts[1] == "ca_opt" then
        local qi, oi = tonumber(parts[3]), tonumber(parts[4])
        if child.state and answers[qi] then
          table.insert(answers[qi].selected, item.questions[qi].options[oi].label)
        end
      elseif parts[1] == "ca_other" then
        local qi = tonumber(parts[3])
        if answers[qi] and child.text and not child.text:match("^%s*$") then
          answers[qi].custom = child.text
        end
      end
      walk(child)
    end
  end
  walk(form)
  return answers
end

local function summarize_answers(item, answers)
  local parts = {}
  for qi, q in ipairs(item.questions) do
    local a = answers[qi] or { selected = {} }
    local sel = a.custom or table.concat(a.selected, ", ")
    if sel == "" then sel = "(no selection)" end
    table.insert(parts, (q.header or q.question or "?") .. " → " .. sel)
  end
  return "✓ " .. table.concat(parts, "; ")
end

-- ---------------------------------------------------------------------------
-- inbound (daemon -> game)
-- ---------------------------------------------------------------------------

-- ping players who don't have this chat on screen (question/permission/turn end)
local function notify_closed(chat, msg)
  for _, player in pairs(game.connected_players) do
    local ui = storage.ui[player.index]
    local viewing = ui and ui.frame and ui.frame.valid and ui.chat_id == chat.id
    if not viewing then
      player.print("[color=orange][Claude · " .. chat.name .. "][/color] " .. msg)
      pcall(function() player.play_sound { path = "utility/console_message" } end)
    end
  end
end

-- Any non-delta item ends the chat's streaming bubble: the next delta starts
-- a fresh assistant label (the chat scroll is append-only).
local function close_stream(chat)
  chat.current_assistant = nil
end

local function apply_delta(chat, text)
  local item = chat.current_assistant
  if item then
    item.text = item.text .. text
    for_each_ui(function(ui)
      local l = ui.labels[item.id]
      if l and l.valid then
        l.caption = item.text
        ui.scroll.scroll_to_bottom()
      end
    end, chat.id)
  else
    item = append_item(chat, { kind = "assistant", text = text })
    chat.current_assistant = item
  end
end

local function apply_event(ev)
  local t = ev.type
  if t == "reset" then
    -- daemon (re)connected: forms still waiting belong to dead sessions
    for _, cid in ipairs(storage.chat_order) do
      local chat = storage.chats[cid]
      for _, item in ipairs(chat.log) do
        if (item.kind == "question" or item.kind == "permission") and not item.resolved then
          resolve_item(chat, item, "(expired — agent restarted)")
        end
      end
      chat.agent_state = "idle"
      chat.phase = ""
    end
    storage.outbox = {}
    -- re-announce pending deletions (reset just wiped any queued ones)
    for chat_id in pairs(storage.deleted_chats or {}) do
      table.insert(storage.outbox, { type = "delete_chat", chat = chat_id })
    end
    update_status_bars()
    return
  end

  if (storage.deleted_chats or {})[tostring(ev.chat or "1")] then return end
  local chat = ensure_chat(ev.chat)
  if t == "history_start" then
    -- daemon is about to replay this chat's history from the agent transcript
    -- (the source of truth) — drop whatever the save had for it
    chat.log = {}
    chat.tool_items = {}
    chat.current_assistant = nil
    for_each_ui(function(ui)
      ui.labels = {}
      ui.forms = {}
      if ui.scroll and ui.scroll.valid then ui.scroll.clear() end
    end, chat.id)
  elseif t == "hist_item" then
    if ev.item and ev.item.kind then append_item(chat, ev.item) end
  elseif t == "delta" then
    apply_delta(chat, ev.text or "")
  elseif t == "tool" then
    close_stream(chat)
    local item = append_item(chat, { kind = "tool", name = ev.name, detail = ev.detail })
    if ev.id then chat.tool_items[ev.id] = item end
  elseif t == "tool_result" then
    local item = ev.id and chat.tool_items[ev.id]
    if item then
      item.result = ev.ok and "ok" or "error"
      item.secs = ev.secs
      local caption = tool_caption(item)
      for_each_ui(function(ui)
        local l = ui.labels[item.id]
        if l and l.valid then l.caption = caption end
      end, chat.id)
      if ev.id then chat.tool_items[ev.id] = nil end
    end
  elseif t == "question" then
    close_stream(chat)
    append_item(chat, { kind = "question", questions = ev.questions or {}, req = ev.id })
    notify_closed(chat, "has a question for you — open the chat")
  elseif t == "permission" then
    close_stream(chat)
    append_item(chat, { kind = "permission", tool = ev.tool, detail = ev.detail, req = ev.id })
    notify_closed(chat, "needs permission for: " .. (ev.tool or "a tool"))
  elseif t == "resolved" then
    for _, item in ipairs(chat.log) do
      if item.req == ev.id and not item.resolved then
        resolve_item(chat, item, "(dismissed)")
      end
    end
  elseif t == "turn_end" then
    close_stream(chat)
    set_phase(chat, "")
    if ev.status == "interrupted" then
      append_item(chat, { kind = "status", text = "■ interrupted" })
    elseif ev.status == "error" then
      append_item(chat, { kind = "status", text = "⚠ turn ended with an error" })
      notify_closed(chat, "turn ended with an error")
    else
      notify_closed(chat, "finished — reply ready")
    end
  elseif t == "state" then
    set_agent_state(chat, ev.state)
  elseif t == "phase" then
    set_phase(chat, ev.text or "")
  elseif t == "status" then
    close_stream(chat)
    append_item(chat, { kind = "status", text = ev.text or "" })
  end
end

-- ---------------------------------------------------------------------------
-- world tools (invoked by the daemon's factorio-tool CLI over RCON)
-- ---------------------------------------------------------------------------

local DIRECTIONS = {
  north = 0, northeast = 2, east = 4, southeast = 6,
  south = 8, southwest = 10, west = 12, northwest = 14,
}

-- nil = invalid (the caller reports it; silent north-defaults built wrong layouts)
local function to_direction(d)
  if d == nil then return 0 end
  if type(d) == "number" then
    if d >= 0 and d <= 15 then return d end
    return nil
  end
  if type(d) == "string" then return DIRECTIONS[string.lower(d)] end
  return nil
end

-- Tools operate relative to a player when one exists (their surface/force),
-- otherwise fall back to nauvis / force "player" so headless testing works.
local function tool_context(args)
  local player
  if args and args.player then player = game.get_player(args.player) end
  if not player then player = game.connected_players[1] end
  if not player and #game.players > 0 then
    for _, p in pairs(game.players) do player = p break end
  end
  if player then
    return player, player.surface, player.force
  end
  return nil, game.surfaces["nauvis"] or game.surfaces[1], game.forces["player"]
end

-- fog of war: the agent may only see and touch what the force has charted
local function charted(force, surface, x, y)
  return force.is_chunk_charted(surface, { x = math.floor(x / 32), y = math.floor(y / 32) })
end

-- Items producible by the force's currently ENABLED (researched) recipes.
local function unlocked_items(force)
  local items = {}
  for _, recipe in pairs(force.recipes) do
    -- recycling recipes (Space Age) "produce" higher-tier items from scrap and
    -- are enabled from the start — they must not count as unlocked crafting
    if recipe.enabled and recipe.prototype.category ~= "recycling"
      and recipe.name:sub(-10) ~= "-recycling" then
      for _, p in pairs(recipe.prototype.products) do
        if p.type == "item" then items[p.name] = true end
      end
    end
  end
  return items
end

-- world-change tracking: builds/removals/rotations — INCLUDING ghosts — mark
-- their 16-tile cell dirty, so place_ghosts can refuse layouts computed from
-- older state. Ghosts count because they are claims on space: another agent
-- (or the player) sketching into your area must invalidate your layout.
-- Multi-batch plans stay cheap: each place_ghosts result returns the new
-- tick — use it as the next batch's as_of_tick.
local function mark_dirty(entity)
  if not (entity and entity.valid) then return end
  storage.dirty_cells = storage.dirty_cells or {}
  local key = math.floor(entity.position.x / 16) .. "|" .. math.floor(entity.position.y / 16)
  storage.dirty_cells[key] = game.tick
end

-- journal world changes for the daemon's continuous file-sync. Entries carry
-- their source so the syncer can ignore the agent's own scripted ghost churn.
local function journal(action, entity, source)
  if not (entity and entity.valid) then return end
  local t = entity.type
  if t == "character" or t == "resource" or t == "tile-ghost" then return end
  storage.change_journal = storage.change_journal or {}
  local rec = {
    a = action,
    n = t == "entity-ghost" and entity.ghost_name or entity.name,
    x = entity.position.x,
    y = entity.position.y,
    d = entity.direction,
    t = game.tick,
    by = source,
  }
  if t == "entity-ghost" then rec.g = true end
  table.insert(storage.change_journal, rec)
  if #storage.change_journal > 2000 then table.remove(storage.change_journal, 1) end
end

local TOOLS = {}

function TOOLS.get_player(args)
  local player, surface, force = tool_context(args)
  if player then
    return {
      name = player.name,
      connected = player.connected,
      position = { x = player.position.x, y = player.position.y },
      surface = surface.name,
      force = force.name,
    }
  end
  return { name = "server", position = { x = 0, y = 0 }, surface = surface.name, force = force.name }
end

-- defines.entity_status value -> readable name ("working", "no_ingredients", ...)
local STATUS_NAMES = {}
for k, v in pairs(defines.entity_status) do STATUS_NAMES[v] = k end

local function add_counts(list, into)
  for _, it in pairs(list or {}) do
    into[it.name] = (into[it.name] or 0) + it.count
  end
end

-- what an entity is carrying/holding/doing, attached to its scan record
local function attach_contents(e, rec)
  pcall(function()
    local st = e.status
    if st then rec.status = STATUS_NAMES[st] or st end
  end)
  pcall(function()
    local fb = e.fluidbox
    if fb and #fb > 0 then
      local fl = e.get_fluid_contents()
      if next(fl) then rec.fluids = fl end
      local ok, seg = pcall(function() return fb.get_fluid_segment_id(1) end)
      if ok and seg then rec.fluid_segment = seg end
    end
  end)
  pcall(function()
    local t = e.type
    if t == "transport-belt" or t == "underground-belt" or t == "splitter" or t:find("loader", 1, true) then
      local c, lanes, any = {}, {}, false
      for i = 1, e.get_max_transport_line_index() do
        local lc = {}
        add_counts(e.get_transport_line(i).get_contents(), lc)
        lanes[i] = lc
        if next(lc) then any = true end
        add_counts(e.get_transport_line(i).get_contents(), c)
      end
      if any then
        rec.contents = c
        rec.lanes = lanes -- [1]=left, [2]=right relative to travel direction
      end
      -- belt topology: where items come from / go to
      local nb = e.belt_neighbours
      if nb then
        local from, to = {}, {}
        for _, o in pairs(nb.inputs or {}) do table.insert(from, { x = o.position.x, y = o.position.y }) end
        for _, o in pairs(nb.outputs or {}) do table.insert(to, { x = o.position.x, y = o.position.y }) end
        if #from > 0 then rec.from = from end
        if #to > 0 then rec.to = to end
      end
    elseif t == "container" or t == "logistic-container" then
      local c = {}
      local inv = e.get_inventory(defines.inventory.chest)
      if inv then add_counts(inv.get_contents(), c) end
      if next(c) then rec.contents = c end
    elseif t == "assembling-machine" or t == "furnace" then
      local inp, out = {}, {}
      local i1 = e.get_inventory(defines.inventory.crafter_input)
      local o1 = e.get_inventory(defines.inventory.crafter_output)
      if i1 then add_counts(i1.get_contents(), inp) end
      if o1 then add_counts(o1.get_contents(), out) end
      if next(inp) then rec.input = inp end
      if next(out) then rec.output = out end
      local r = e.get_recipe()
      if r then rec.recipe = r.name end
    elseif t == "inserter" then
      local st = e.held_stack
      if st and st.valid_for_read then rec.holding = { [st.name] = st.count } end
      rec.pickup = { x = e.pickup_position.x, y = e.pickup_position.y }
      rec.drop = { x = e.drop_position.x, y = e.drop_position.y }
    elseif t == "mining-drill" then
      rec.drop = { x = e.drop_position.x, y = e.drop_position.y }
    end
  end)
end

function TOOLS.scan_area(args)
  local _, surface, force = tool_context(args)
  local radius = math.min(args.radius or 32, 128)
  local limit = math.min(args.limit or 200, 1000)
  -- type entries prefixed with "!" exclude that type, e.g. ["!resource","!tree"]
  local includes, excludes = {}, {}
  for _, t in ipairs(args.types or {}) do
    if t:sub(1, 1) == "!" then excludes[t:sub(2)] = true else table.insert(includes, t) end
  end
  local filter = { position = { args.x or 0, args.y or 0 }, radius = radius }
  if #includes > 0 then filter.type = includes end
  local found = surface.find_entities_filtered(filter)
  local out, n, unexplored = {}, 0, 0
  for _, e in pairs(found) do
    if e.valid and e.type ~= "character" and not excludes[e.type] and not charted(force, surface, e.position.x, e.position.y) then
      unexplored = unexplored + 1
    elseif e.valid and e.type ~= "character" and not excludes[e.type] then
      n = n + 1
      if n <= limit then
        local rec = {
          name = e.name,
          type = e.type,
          x = e.position.x,
          y = e.position.y,
          direction = e.direction,
        }
        if e.type == "entity-ghost" then rec.ghost_name = e.ghost_name end
        if e.type == "resource" then rec.amount = e.amount end
        if args.include_contents then attach_contents(e, rec) end
        table.insert(out, rec)
      end
    end
  end
  local res = { total = n, returned = math.min(n, limit), entities = out }
  if unexplored > 0 then res.hidden_in_unexplored = unexplored end
  if n > limit then
    res.truncated = true
    res.hint = "results cut at limit=" .. limit .. " of " .. n
      .. " — raise limit (max 1000), narrow radius/types, or exclude noise like [\"!resource\",\"!tree\"]"
  end
  return res
end

-- locate entities anywhere on the surface by name and/or type (no sweeping)
function TOOLS.find_entities(args)
  local _, surface, force = tool_context(args)
  if not (args.name or args.type) then return { error = "provide name and/or type" } end
  local filter = {}
  if args.name then filter.name = args.name end
  if args.type then filter.type = args.type end
  local found = surface.find_entities_filtered(filter)
  local limit = math.min(args.limit or 50, 200)
  local out, total = {}, 0
  for _, e in ipairs(found) do
    if e.valid and charted(force, surface, e.position.x, e.position.y) then
      total = total + 1
      if total <= limit then
        table.insert(out, { name = e.name, x = e.position.x, y = e.position.y, direction = e.direction })
      end
    end
  end
  local res = { total = total, returned = math.min(total, limit), entities = out }
  if total > limit then res.truncated = true end
  return res
end

-- power health: unpowered or power-starved machines in an area
function TOOLS.get_power(args)
  local _, surface, force = tool_context(args)
  local radius = math.min(args.radius or 32, 128)
  local found = surface.find_entities_filtered {
    position = { args.x or 0, args.y or 0 }, radius = radius, force = force,
  }
  local unpowered, poles, networks = {}, 0, {}
  for _, e in pairs(found) do
    if e.valid then
      if e.type == "electric-pole" then
        poles = poles + 1
        networks[e.electric_network_id or 0] = true
      elseif e.prototype.electric_energy_source_prototype and e.type ~= "entity-ghost" then
        local ok, connected = pcall(function() return e.is_connected_to_electric_network() end)
        if ok then
          if not connected then
            table.insert(unpowered, { name = e.name, x = e.position.x, y = e.position.y, reason = "not connected to a network" })
          elseif e.energy == 0 then
            table.insert(unpowered, { name = e.name, x = e.position.x, y = e.position.y, reason = "connected but no energy (brownout?)" })
          end
        end
      end
      if #unpowered >= 100 then break end
    end
  end
  local nn = 0
  for _ in pairs(networks) do nn = nn + 1 end
  return { poles = poles, networks = nn, unpowered = unpowered }
end

-- mark entities for deconstruction — NATURAL CLUTTER ONLY (trees, rocks,
-- dropped items). Factory entities are off limits: marking disables them
-- immediately and bots tearing out live machinery disrupts production; those
-- removals belong to the player (annotate them instead). cancel works on
-- anything — un-marking is always safe.
local DECON_ALLOWED = { ["tree"] = true, ["simple-entity"] = true, ["item-entity"] = true, ["fish"] = true }

function TOOLS.mark_deconstruction(args)
  local player, surface, force = tool_context(args)
  if not ((args.names and #args.names > 0) or (args.types and #args.types > 0)) then
    return { error = "provide names and/or types filter" }
  end
  local radius = math.min(args.radius or 8, 64)
  local filter = { position = { args.x or 0, args.y or 0 }, radius = radius }
  if args.names and #args.names > 0 then filter.name = args.names end
  if args.types and #args.types > 0 then filter.type = args.types end
  local found = surface.find_entities_filtered(filter)
  local count, refused = 0, 0
  for _, e in pairs(found) do
    if e.valid and charted(force, surface, e.position.x, e.position.y) then
      if args.cancel then
        if e.to_be_deconstructed() then
          e.cancel_deconstruction(force, player)
          count = count + 1
        end
      elseif not DECON_ALLOWED[e.type] then
        refused = refused + 1
      elseif not e.to_be_deconstructed() and e.order_deconstruction(force, player) then
        count = count + 1
      end
    end
  end
  local res = { [args.cancel and "cancelled" or "marked"] = count }
  if refused > 0 then
    res.refused = refused
    res.note = "refused " .. refused .. " factory entities: you may only mark trees/rocks/dropped items. "
      .. "Removing factory pieces is the player's call — annotate them (numbered ring + label) and explain in chat; "
      .. "for in-place swaps use mark_upgrade instead."
  end
  return res
end

-- throughput numbers: entity speeds, recipe times, and machine+recipe rates —
-- so ratio math is one call instead of memorized constants
function TOOLS.get_rates(args)
  local _, _, force = tool_context(args)
  local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
  end
  local function round(v) return math.floor(v * 1000 + 0.5) / 1000 end
  local function product_amount(p)
    local amt = p.amount or ((p.amount_min + p.amount_max) / 2)
    return amt * (p.probability or 1)
  end
  if not (args.entities or args.recipes or args.pairs) then
    return { error = "provide entities:[names], recipes:[names], and/or pairs:[{machine,recipe}]" }
  end
  local out = {}
  for _, name in ipairs(args.entities or {}) do
    out.entities = out.entities or {}
    local p = prototypes.entity[name]
    local r = { name = name }
    if not p then
      r.error = "unknown entity"
    else
      r.type = p.type
      local cs = safe(function() return p.get_crafting_speed() end)
      if cs then r.crafting_speed = cs end
      local ms = safe(function() return p.mining_speed end)
      if ms then r.mining_speed = ms end
      local bs = safe(function() return p.belt_speed end)
      if bs and bs > 0 then
        r.items_per_second_total = round(bs * 480)
        r.items_per_second_per_lane = round(bs * 240)
      end
      local rot = safe(function() return p.get_inserter_rotation_speed() end)
      if rot then
        local swings = rot * 60
        local hand = 1 + (safe(function() return force.inserter_stack_size_bonus end) or 0)
        r.swings_per_second = round(swings)
        r.hand_size = hand
        r.items_per_second_approx = round(swings * hand)
        r.note = "approx for adjacent 180-degree swings; longer swings are slower"
      end
      local pw = safe(function() return p.get_max_energy_usage() end)
      if pw and pw > 0 then r.power_kw = round(pw * 60 / 1000) end
      local rs = safe(function() return p.get_researching_speed() end)
      if rs then r.researching_speed = rs end
    end
    table.insert(out.entities, r)
  end
  for _, name in ipairs(args.recipes or {}) do
    out.recipes = out.recipes or {}
    local rp = prototypes.recipe[name]
    local r = { name = name }
    if not rp then
      r.error = "unknown recipe"
    else
      r.craft_time = rp.energy
      r.category = rp.category
      local fr = force.recipes[name]
      r.enabled = (fr and fr.enabled) or false
      r.ingredients, r.products = {}, {}
      for _, ing in pairs(rp.ingredients) do
        table.insert(r.ingredients, { name = ing.name, amount = ing.amount, type = ing.type })
      end
      for _, p2 in pairs(rp.products) do
        table.insert(r.products, { name = p2.name, amount = product_amount(p2), type = p2.type })
      end
    end
    table.insert(out.recipes, r)
  end
  for _, pr in ipairs(args.pairs or {}) do
    out.pairs = out.pairs or {}
    local rec = { machine = pr.machine, recipe = pr.recipe }
    local mp = prototypes.entity[pr.machine or ""]
    local rp = prototypes.recipe[pr.recipe or ""]
    if not mp then
      rec.error = "unknown machine '" .. tostring(pr.machine) .. "'"
    elseif not rp then
      rec.error = "unknown recipe '" .. tostring(pr.recipe) .. "'"
    else
      local cs = safe(function() return mp.get_crafting_speed() end)
      if not cs then
        rec.error = "'" .. pr.machine .. "' is not a crafting machine"
      else
        local cps = cs / rp.energy
        rec.crafts_per_second = round(cps)
        rec.inputs_per_second, rec.outputs_per_second = {}, {}
        for _, ing in pairs(rp.ingredients) do
          rec.inputs_per_second[ing.name] = round(ing.amount * cps)
        end
        for _, p2 in pairs(rp.products) do
          rec.outputs_per_second[p2.name] = round(product_amount(p2) * cps)
        end
      end
    end
    table.insert(out.pairs, rec)
  end
  return out
end

-- tile-occupancy grid: one char per tile, compact enough to read whole layouts
function TOOLS.get_occupancy(args)
  local _, surface, force = tool_context(args)
  local x0, y0 = math.floor(args.x or 0), math.floor(args.y or 0)
  local w, h = math.floor(args.w or 16), math.floor(args.h or 16)
  if w < 1 or h < 1 or w > 100 or h > 100 then return { error = "w/h must be 1-100" } end
  if not (charted(force, surface, x0, y0) and charted(force, surface, x0 + w - 1, y0 + h - 1)) then
    return { error = "area (partly) unexplored" }
  end
  local grid = {}
  for r = 1, h do
    grid[r] = {}
    for c = 1, w do
      local tile = surface.get_tile(x0 + c - 1, y0 + r - 1)
      grid[r][c] = tile.collides_with("player") and "~" or "."
    end
  end
  local CH = {
    ["entity-ghost"] = "g", ["tree"] = "T", ["simple-entity"] = "R",
    ["transport-belt"] = "b", ["underground-belt"] = "b", ["splitter"] = "b",
    ["loader"] = "b", ["loader-1x1"] = "b", ["electric-pole"] = "p", ["inserter"] = "i",
  }
  for _, e in pairs(surface.find_entities_filtered { area = { { x0, y0 }, { x0 + w, y0 + h } } }) do
    if e.valid and e.type ~= "character" and e.type ~= "resource" then
      local ch = CH[e.type] or "#"
      local box = e.bounding_box
      for ty = math.floor(box.left_top.y), math.ceil(box.right_bottom.y) - 1 do
        for tx = math.floor(box.left_top.x), math.ceil(box.right_bottom.x) - 1 do
          local r, c = ty - y0 + 1, tx - x0 + 1
          if r >= 1 and r <= h and c >= 1 and c <= w then grid[r][c] = ch end
        end
      end
    end
  end
  -- functional reservations: tiles that LOOK free but are an inserter's
  -- pickup/drop tile or a drill's output tile — building there jams the line.
  -- Search an expanded area: the owning entity may sit outside the rectangle.
  local function reserve(pos)
    local r, c = math.floor(pos.y) - y0 + 1, math.floor(pos.x) - x0 + 1
    if r >= 1 and r <= h and c >= 1 and c <= w and grid[r][c] == "." then
      grid[r][c] = "d"
    end
  end
  local pad = 5
  for _, e in pairs(surface.find_entities_filtered {
    area = { { x0 - pad, y0 - pad }, { x0 + w + pad, y0 + h + pad } },
    type = { "inserter", "mining-drill", "entity-ghost" },
  }) do
    if e.valid then
      local kind = e.type == "entity-ghost" and e.ghost_type or e.type
      if kind == "inserter" then
        pcall(function()
          reserve(e.pickup_position)
          reserve(e.drop_position)
        end)
      elseif kind == "mining-drill" then
        pcall(function() reserve(e.drop_position) end)
      end
    end
  end
  local rows = {}
  for r = 1, h do rows[r] = table.concat(grid[r]) end
  return {
    x = x0, y = y0, w = w, h = h, rows = rows,
    legend = ". free  ~ water/impassable  # building  b belt  i inserter  p pole  g ghost  T tree  R rock  d RESERVED (inserter pickup/drop or drill output tile — building here jams the line)",
    note = "rows[1] is y=" .. y0 .. ", chars left-to-right are x=" .. x0 .. "..; resources are NOT shown (they don't block building)",
  }
end

-- walk a belt line end-to-end from any belt on it
local BELT_TYPES = {
  ["transport-belt"] = true, ["underground-belt"] = true, ["splitter"] = true,
  ["loader"] = true, ["loader-1x1"] = true, ["linked-belt"] = true,
}

function TOOLS.trace_belt(args)
  local _, surface, force = tool_context(args)
  local start
  for _, e in pairs(surface.find_entities_filtered { position = { args.x or 0, args.y or 0 }, radius = 0.6, force = force }) do
    if e.valid and BELT_TYPES[e.type] then start = e break end
  end
  if not start then return { error = "no belt at that position" } end
  local function walk(field, limit)
    local path, seen, cur = {}, { [start.unit_number] = true }, start
    for _ = 1, limit do
      local nb = cur.belt_neighbours
      local list = (nb and nb[field]) or {}
      if #list ~= 1 or not BELT_TYPES[list[1].type] or seen[list[1].unit_number] then
        return path, list
      end
      cur = list[1]
      seen[cur.unit_number] = true
      table.insert(path, cur)
    end
    return path, {}
  end
  local down, down_ends = walk("outputs", 200)
  local up, up_ends = walk("inputs", 200)
  local line = {}
  for i = #up, 1, -1 do table.insert(line, up[i]) end
  table.insert(line, start)
  for _, e in ipairs(down) do table.insert(line, e) end
  local path, contents = {}, {}
  for _, e in ipairs(line) do
    local rec = { name = e.name, x = e.position.x, y = e.position.y, direction = e.direction }
    if e.type == "underground-belt" then rec.ug = e.belt_to_ground_type end
    if e.type == "splitter" then rec.splitter = true end
    table.insert(path, rec)
    pcall(function()
      for i = 1, e.get_max_transport_line_index() do
        local lane = i == 1 and "left" or (i == 2 and "right" or ("line" .. i))
        for _, c in pairs(e.get_transport_line(i).get_contents()) do
          contents[lane] = contents[lane] or {}
          contents[lane][c.name] = (contents[lane][c.name] or 0) + c.count
        end
      end
    end)
  end
  local function describe(list)
    local arr = {}
    for _, b in pairs(list or {}) do
      table.insert(arr, { name = b.name, type = b.type, x = b.position.x, y = b.position.y })
    end
    return arr
  end
  return {
    segments = #path,
    path = path, -- ordered upstream -> downstream
    lane_contents = contents, -- aggregated over the whole line; lanes relative to travel
    upstream = describe(up_ends), -- what feeds the line (empty = dead start)
    downstream = describe(down_ends), -- what the line feeds (empty = dead end)
  }
end

-- trace a single entity's material connections: which inserters feed it (and
-- from where), which take from it (and to where), drill drop targets, fluid
-- neighbours. For belts use trace_belt instead.
function TOOLS.trace_entity(args)
  local _, surface, force = tool_context(args)
  local target
  for _, e in pairs(surface.find_entities_filtered { position = { args.x or 0, args.y or 0 }, radius = 0.6, force = force }) do
    if e.valid and e.type ~= "resource" and e.type ~= "character" then target = e break end
  end
  if not target then return { error = "no entity at that position" } end
  if BELT_TYPES[target.type] then return { error = "that is a belt — use trace_belt for belt lines" } end
  local box = target.bounding_box
  local function inside(pos)
    return pos.x >= box.left_top.x and pos.x <= box.right_bottom.x
      and pos.y >= box.left_top.y and pos.y <= box.right_bottom.y
  end
  local function what_at(pos)
    for _, e in pairs(surface.find_entities_filtered { position = pos, radius = 0.4 }) do
      if e.valid and e ~= target and e.type ~= "resource" and e.type ~= "character" then
        return { name = e.name, type = e.type, x = e.position.x, y = e.position.y }
      end
    end
    return "ground"
  end
  local inputs, outputs = {}, {}
  for _, ins in pairs(surface.find_entities_filtered { position = { target.position.x, target.position.y }, radius = 6, type = "inserter", force = force }) do
    if ins.valid then
      pcall(function()
        if inside(ins.drop_position) then
          table.insert(inputs, { via = ins.name, x = ins.position.x, y = ins.position.y, from = what_at(ins.pickup_position) })
        elseif inside(ins.pickup_position) then
          table.insert(outputs, { via = ins.name, x = ins.position.x, y = ins.position.y, to = what_at(ins.drop_position) })
        end
      end)
    end
  end
  local res = {
    entity = { name = target.name, type = target.type, x = target.position.x, y = target.position.y, direction = target.direction },
    inputs = inputs, -- inserters dropping INTO this entity, with their sources
    outputs = outputs, -- inserters taking FROM this entity, with their destinations
  }
  attach_contents(target, res.entity) -- status, recipe, inventories
  pcall(function()
    if target.type == "mining-drill" then res.drops_to = what_at(target.drop_position) end
  end)
  pcall(function()
    local fb = target.fluidbox
    if fb and #fb > 0 then
      local seen, conns, ports = {}, {}, {}
      for i = 1, #fb do
        local port = { box = i }
        local c = fb[i]
        if c then
          port.fluid = c.name
          port.amount = math.floor(c.amount * 10) / 10
        else
          local okf, filt = pcall(function() return fb.get_filter(i) end)
          if okf and filt then port.fluid = filt.name end
        end
        pcall(function()
          local oks, seg = pcall(function() return fb.get_fluid_segment_id(i) end)
          if oks and seg then port.segment = seg end
        end)
        pcall(function()
          local pcs = fb.get_pipe_connections(i)
          local at = {}
          for _, pc in pairs(pcs or {}) do
            local rec2 = { flow = pc.flow_direction }
            if pc.position then rec2.x, rec2.y = pc.position.x, pc.position.y end
            if pc.target_position then rec2.attaches_x, rec2.attaches_y = pc.target_position.x, pc.target_position.y end
            table.insert(at, rec2)
          end
          if #at > 0 then port.connections = at end
        end)
        table.insert(ports, port)
        for _, other in pairs(fb.get_connections(i)) do
          local o = other.owner
          if o and o.valid and o.unit_number and not seen[o.unit_number] then
            seen[o.unit_number] = true
            table.insert(conns, { name = o.name, x = o.position.x, y = o.position.y })
          end
        end
      end
      if #ports > 0 then res.fluid_ports = ports end
      if #conns > 0 then res.fluid_connections = conns end
    end
  end)
  return res
end

-- mark entities to be upgraded/replaced/rotated in place (the upgrade-planner
-- mechanism: bots or the player execute). map = {["from-name"]="to-name"};
-- same-name + direction = a rotation mark.
function TOOLS.mark_upgrade(args)
  local player, surface, force = tool_context(args)
  if type(args.map) ~= "table" or not next(args.map) then
    return { error = 'provide map = {["from-name"]="to-name", ...}' }
  end
  if args.direction ~= nil then
    return { error = "upgrade marks cannot rotate: a same-name mark with a direction is accepted by the engine but bots execute it as a no-op (verified). To rotate REAL entities, annotate them for the player; to rotate GHOSTS, edit the direction in the layout file and re-apply." }
  end
  local unlocked = unlocked_items(force)
  local names = {}
  for from, to in pairs(args.map) do
    local fp, tp = prototypes.entity[from], prototypes.entity[to or ""]
    if not fp then return { error = "unknown entity '" .. tostring(from) .. "'" } end
    if not tp then return { error = "unknown upgrade target '" .. tostring(to) .. "'" } end

    if fp.tile_width ~= tp.tile_width or fp.tile_height ~= tp.tile_height then
      return { error = "'" .. from .. "' -> '" .. to .. "' footprints differ (" .. fp.tile_width .. "x" .. fp.tile_height .. " vs " .. tp.tile_width .. "x" .. tp.tile_height .. ")" }
    end
    if from ~= to then
      local item = tp.items_to_place_this and tp.items_to_place_this[1]
      local item_name = item and (type(item) == "string" and item or item.name)
      if not item_name or not unlocked[item_name] then
        return { error = "upgrade target '" .. to .. "' not researched yet" }
      end
    end
    table.insert(names, from)
  end
  local radius = math.min(args.radius or 8, 64)
  local found = surface.find_entities_filtered {
    position = { args.x or 0, args.y or 0 }, radius = radius, name = names, force = force,
  }
  local count = 0
  for _, e in pairs(found) do
    if e.valid and charted(force, surface, e.position.x, e.position.y) then
      if args.cancel then
        if e.to_be_upgraded() then
          e.cancel_upgrade(force, player)
          count = count + 1
        end
      else
        local ok = pcall(function()
          e.order_upgrade { force = force, target = args.map[e.name], player = player }
        end)
        if ok and e.to_be_upgraded() then count = count + 1 end
      end
    end
  end
  return { [args.cancel and "cancelled" or "marked"] = count }
end

-- will a train at this stop actually fit and be (un)loadable? Projects the
-- parked train (empirically derived: loco front aligns with the stop, centers
-- 3 + 7*(i-1) tiles behind it along the track) and reports, per stock slot,
-- the rails under it and every inserter that can reach it.
local STOP_VECTORS = {
  [0] = { vx = 0, vy = -1, rx = 1, ry = 0 },
  [4] = { vx = 1, vy = 0, rx = 0, ry = 1 },
  [8] = { vx = 0, vy = 1, rx = -1, ry = 0 },
  [12] = { vx = -1, vy = 0, rx = 0, ry = -1 },
}

function TOOLS.check_train_stop(args)
  local _, surface, force = tool_context(args)
  local stop, is_ghost
  for _, e in pairs(surface.find_entities_filtered { position = { args.x or 0, args.y or 0 }, radius = 1.5, force = force }) do
    if e.valid and e.type == "train-stop" then stop = e break end
    if e.valid and e.type == "entity-ghost" and e.ghost_type == "train-stop" then stop = e is_ghost = true break end
  end
  if not stop then return { error = "no train stop (or stop ghost) near that position" } end
  local vec = STOP_VECTORS[stop.direction]
  if not vec then return { error = "unsupported stop orientation " .. stop.direction } end
  local n = math.min(args.stock or 4, 12)
  local rail_x = stop.position.x - 2 * vec.rx
  local rail_y = stop.position.y - 2 * vec.ry
  local name = nil
  pcall(function() name = stop.backer_name end)
  local res = {
    stop = { name = name, x = stop.position.x, y = stop.position.y, direction = stop.direction, ghost = is_ghost or nil },
    stock_checked = n,
    slots = {},
  }
  local fits = true
  for i = 1, n do
    local back = 3 + 7 * (i - 1)
    local cx = rail_x - vec.vx * back
    local cy = rail_y - vec.vy * back
    -- rails under the whole stock (span center ±3 along travel)
    local rail_ok = true
    for off = -3, 3, 2 do
      local px = cx + vec.vx * off
      local py = cy + vec.vy * off
      local found = false
      for _, r in pairs(surface.find_entities_filtered { position = { px, py }, radius = 1.4 }) do
        if r.valid and (r.type == "straight-rail" or (r.type == "entity-ghost" and r.ghost_type == "straight-rail")) then found = true break end
      end
      if not found then rail_ok = false break end
    end
    if not rail_ok then fits = false end
    -- inserters (real or planned) whose pickup/drop lands on this stock's tiles
    local function on_wagon(pos)
      local dx, dy = pos.x - cx, pos.y - cy
      local along = dx * vec.vx + dy * vec.vy
      local across = dx * vec.rx + dy * vec.ry
      return math.abs(along) <= 3 and math.abs(across) <= 1
    end
    local loaders, unloaders, pumps = {}, {}, {}
    for _, e in pairs(surface.find_entities_filtered { position = { cx, cy }, radius = 5, force = force }) do
      local kind = e.type == "entity-ghost" and e.ghost_type or e.type
      if e.valid and kind == "inserter" then
        pcall(function()
          local rec = { x = e.position.x, y = e.position.y }
          if e.type == "entity-ghost" then rec.planned = true end
          if on_wagon(e.drop_position) then
            table.insert(loaders, rec)
          elseif on_wagon(e.pickup_position) then
            table.insert(unloaders, rec)
          end
        end)
      elseif e.valid and kind == "pump" then
        -- pumps serve fluid wagons ONLY when flush against the track: the
        -- engine exposes this as pump_rail_target on real pumps; for ghosts
        -- we check the geometry (1.5 tiles off the rail axis, facing it)
        pcall(function()
          local dx, dy = e.position.x - cx, e.position.y - cy
          local along = dx * vec.vx + dy * vec.vy
          local across = dx * vec.rx + dy * vec.ry
          if math.abs(along) <= 3.5 and math.abs(across) <= 3 then
            local rec = { x = e.position.x, y = e.position.y }
            if e.type == "entity-ghost" then
              rec.planned = true
              rec.connected = math.abs(math.abs(across) - 1.5) < 0.3
            else
              rec.connected = e.pump_rail_target ~= nil
            end
            if not rec.connected then
              rec.problem = "pump is not flush against the track — it will NOT connect to a fluid wagon (must sit directly beside the rail, facing it)"
            end
            table.insert(pumps, rec)
          end
        end)
      end
    end
    local slot = {
      slot = i, x = cx, y = cy, rails_ok = rail_ok,
      load_inserters = loaders, unload_inserters = unloaders,
    }
    if #pumps > 0 then slot.pumps = pumps end
    table.insert(res.slots, slot)
  end
  res.train_fits = fits
  if not fits then
    res.warning = "track does not cover all " .. n .. " stock slots — a train this long cannot park here"
  end
  return res
end

-- point at things in the world: a highlight ring + floating label per note,
-- optionally a pin on the map. This is how manual steps are handed to the
-- player — never as bare coordinates.
function TOOLS.annotate(args)
  local _, surface, force = tool_context(args)
  local owner = tostring(args.owner or "shared")
  -- per-owner registries (older saves had a flat chart_tags array — migrate)
  storage.annotations = storage.annotations or {}
  storage.annotations[owner] = storage.annotations[owner] or {}
  storage.chart_tags = storage.chart_tags or {}
  if storage.chart_tags[1] ~= nil then storage.chart_tags = { shared = storage.chart_tags } end
  storage.chart_tags[owner] = storage.chart_tags[owner] or {}
  -- declarative (file) mode: the incoming set REPLACES this owner's markers
  if args.replace then
    for _, o in pairs(storage.annotations[owner]) do
      if o.valid then o.destroy() end
    end
    storage.annotations[owner] = {}
    for _, tag in pairs(storage.chart_tags[owner]) do
      if tag.valid then tag.destroy() end
    end
    storage.chart_tags[owner] = {}
  end
  local own_objs = storage.annotations[owner]
  -- label collision avoidance: remember live label rectangles and nudge new
  -- labels upward until they stop overlapping older ones
  storage.note_rects = storage.note_rects or {}
  local now = game.tick
  local live = {}
  for _, r in ipairs(storage.note_rects) do
    if r.expires > now then table.insert(live, r) end
  end
  storage.note_rects = live
  local function overlaps(a, b)
    return a.x1 < b.x2 and b.x1 < a.x2 and a.y1 < b.y2 and b.y1 < a.y2
  end
  local function place_label(lx, ly, wd, ht, ttl)
    for tries = 0, 10 do
      local y = ly - tries * (ht + 0.15)
      local rect = { x1 = lx - wd / 2, y1 = y - ht / 2, x2 = lx + wd / 2, y2 = y + ht / 2 }
      local clear = true
      for _, r in ipairs(storage.note_rects) do
        if overlaps(rect, r) then clear = false break end
      end
      if clear then
        rect.expires = now + ttl
        table.insert(storage.note_rects, rect)
        return y
      end
    end
    return ly
  end
  local made, failed = 0, {}
  for i, a in ipairs(args.notes or {}) do
    if type(a.x) ~= "number" or type(a.y) ~= "number" then
      table.insert(failed, { index = i, reason = "x/y required" })
    elseif not charted(force, surface, a.x, a.y) then
      table.insert(failed, { index = i, reason = "location unexplored" })
    else
      local ttl = math.floor(math.min(a.ttl_sec or 300, 3600) * 60)
      -- attach to the entity at the position (default): the engine destroys
      -- attached render objects with the entity, so markers die when the
      -- thing they point at is mined or replaced. attach:false opts out.
      local target_entity
      if a.attach ~= false and not (a.w and a.h) then
        for _, te in pairs(surface.find_entities_filtered { position = { a.x, a.y }, radius = 0.5 }) do
          if te.valid and te.type ~= "resource" and te.type ~= "character" then
            target_entity = te
            break
          end
        end
      end
      if a.w and a.h then
        -- boundary box: x,y is the LEFT-TOP corner
        own_objs[#own_objs + 1] = rendering.draw_rectangle {
          color = { r = 0.3, g = 0.75, b = 1, a = 0.9 },
          width = 3,
          left_top = { a.x, a.y },
          right_bottom = { a.x + a.w, a.y + a.h },
          surface = surface,
          forces = { force },
          time_to_live = ttl,
        }
      else
        own_objs[#own_objs + 1] = rendering.draw_circle {
          color = { r = 1, g = 0.35, b = 0.15, a = 0.9 },
          radius = a.radius or 0.8,
          width = 4,
          target = target_entity or { a.x, a.y },
          surface = surface,
          forces = { force },
          time_to_live = ttl,
        }
      end
      if a.text and a.text ~= "" then
        local scale = math.max(0.5, math.min(a.scale or 0.9, 3))
        local label_x = a.w and (a.x + a.w / 2) or a.x
        local label_y = a.w and (a.y - 0.6 * scale) or (a.y - (a.radius or 0.8) - 0.6 * scale)
        label_y = place_label(label_x, label_y, math.max(2, 0.3 * #a.text * scale), 0.8 * scale, ttl)
        local text_target = { label_x, label_y }
        if target_entity then
          text_target = { entity = target_entity, offset = { label_x - target_entity.position.x, label_y - target_entity.position.y } }
        end
        own_objs[#own_objs + 1] = rendering.draw_text {
          text = a.text,
          target = text_target,
          surface = surface,
          forces = { force },
          color = { r = 1, g = 0.9, b = 0.3 },
          scale = scale,
          alignment = "center",
          time_to_live = ttl,
        }
      end
      if a.map_pin then
        local ok, tag = pcall(function()
          return force.add_chart_tag(surface, {
            position = { a.x, a.y },
            text = a.text or "note",
          })
        end)
        if ok and tag then table.insert(storage.chart_tags[owner], tag) end
      end
      made = made + 1
    end
  end
  return { annotated = made, failed = failed }
end

-- audit live annotation groups: what still exists in the world, per owner
function TOOLS.list_annotations()
  storage.annotations = storage.annotations or {}
  storage.chart_tags = storage.chart_tags or {}
  if storage.chart_tags[1] ~= nil then storage.chart_tags = { shared = storage.chart_tags } end
  local groups = {}
  local owners = {}
  for owner in pairs(storage.annotations) do owners[owner] = true end
  for owner in pairs(storage.chart_tags) do owners[owner] = true end
  for owner in pairs(owners) do
    local objs, pins = 0, 0
    for _, o in pairs(storage.annotations[owner] or {}) do
      if o.valid then objs = objs + 1 end
    end
    for _, t in pairs(storage.chart_tags[owner] or {}) do
      if t.valid then pins = pins + 1 end
    end
    if objs + pins > 0 then
      groups[owner] = { objects = objs, pins = pins }
    end
  end
  return { groups = groups, note = "objects (rings/labels/boxes) expire by ttl; PINS NEVER EXPIRE — clear finished groups with clear_annotations {owner} or by applying their file with empty notes" }
end

-- remove highlights/labels/pins — scoped to the calling chat by default;
-- {"all":true} wipes every owner's (a player-level request)
function TOOLS.clear_annotations(args)
  args = args or {}
  storage.annotations = storage.annotations or {}
  storage.chart_tags = storage.chart_tags or {}
  if storage.chart_tags[1] ~= nil then storage.chart_tags = { shared = storage.chart_tags } end
  local function destroy_tags(list)
    local n = 0
    for _, tag in pairs(list or {}) do
      if tag.valid then
        tag.destroy()
        n = n + 1
      end
    end
    return n
  end
  if args.all then
    rendering.clear("planning-agent")
    storage.annotations = {}
    storage.note_rects = {}
    local pins = 0
    for _, list in pairs(storage.chart_tags) do pins = pins + destroy_tags(list) end
    storage.chart_tags = {}
    return { cleared = "all", pins_removed = pins }
  end
  local owner = tostring(args.owner or "shared")
  local objs = 0
  for _, o in pairs(storage.annotations[owner] or {}) do
    if o.valid then
      o.destroy()
      objs = objs + 1
    end
  end
  storage.annotations[owner] = nil
  local pins = destroy_tags(storage.chart_tags[owner])
  storage.chart_tags[owner] = nil
  return { cleared = owner, objects_removed = objs, pins_removed = pins }
end

function TOOLS.find_resources(args)
  local _, surface, force = tool_context(args)
  -- map-wide mode: no x/y -> overview of every charted resource patch,
  -- clustered by chunk adjacency (the way to DISCOVER distant fields)
  if args.x == nil and args.y == nil then
    local cells = {}
    for _, e in pairs(surface.find_entities_filtered { type = "resource" }) do
      local cx, cy = math.floor(e.position.x / 32), math.floor(e.position.y / 32)
      local key = e.name .. "|" .. cx .. "|" .. cy
      local c = cells[key]
      if c == nil then
        if charted(force, surface, e.position.x, e.position.y) then
          c = { name = e.name, cx = cx, cy = cy, tiles = 0, amount = 0,
                min_x = e.position.x, max_x = e.position.x, min_y = e.position.y, max_y = e.position.y }
        else
          c = false -- uncharted chunk: remember the verdict, skip its tiles
        end
        cells[key] = c
      end
      if c then
        c.tiles = c.tiles + 1
        c.amount = c.amount + e.amount
        c.min_x = math.min(c.min_x, e.position.x)
        c.max_x = math.max(c.max_x, e.position.x)
        c.min_y = math.min(c.min_y, e.position.y)
        c.max_y = math.max(c.max_y, e.position.y)
      end
    end
    -- flood-fill adjacent same-resource chunk cells into patches
    local patches, seen = {}, {}
    for key, c in pairs(cells) do
      if c and not seen[key] then
        local patch = { name = c.name, tiles = 0, amount = 0,
                        min_x = c.min_x, max_x = c.max_x, min_y = c.min_y, max_y = c.max_y }
        local stack = { key }
        seen[key] = true
        while #stack > 0 do
          local k = table.remove(stack)
          local cell = cells[k]
          patch.tiles = patch.tiles + cell.tiles
          patch.amount = patch.amount + cell.amount
          patch.min_x = math.min(patch.min_x, cell.min_x)
          patch.max_x = math.max(patch.max_x, cell.max_x)
          patch.min_y = math.min(patch.min_y, cell.min_y)
          patch.max_y = math.max(patch.max_y, cell.max_y)
          for dx = -1, 1 do
            for dy = -1, 1 do
              local nk = cell.name .. "|" .. (cell.cx + dx) .. "|" .. (cell.cy + dy)
              if cells[nk] and not seen[nk] then
                seen[nk] = true
                table.insert(stack, nk)
              end
            end
          end
        end
        patch.center_x = math.floor((patch.min_x + patch.max_x) / 2)
        patch.center_y = math.floor((patch.min_y + patch.max_y) / 2)
        table.insert(patches, patch)
      end
    end
    table.sort(patches, function(a, b) return a.amount > b.amount end)
    while #patches > 50 do table.remove(patches) end
    return { patches = patches,
             note = "map-wide overview of charted resources (largest first); call with x/y/radius for tile-level detail of one patch" }
  end
  local radius = math.min(args.radius or 64, 256)
  local found = surface.find_entities_filtered {
    position = { args.x or 0, args.y or 0 }, radius = radius, type = "resource",
  }
  local groups = {}
  for _, e in pairs(found) do
    if not charted(force, surface, e.position.x, e.position.y) then goto continue end
    local g = groups[e.name]
    if not g then
      g = { name = e.name, tiles = 0, amount = 0,
            min_x = e.position.x, max_x = e.position.x, min_y = e.position.y, max_y = e.position.y }
      groups[e.name] = g
    end
    g.tiles = g.tiles + 1
    g.amount = g.amount + e.amount
    g.min_x = math.min(g.min_x, e.position.x)
    g.max_x = math.max(g.max_x, e.position.x)
    g.min_y = math.min(g.min_y, e.position.y)
    g.max_y = math.max(g.max_y, e.position.y)
    ::continue::
  end
  local out = {}
  for _, g in pairs(groups) do
    local area = (g.max_x - g.min_x + 1) * (g.max_y - g.min_y + 1)
    g.density = area > 0 and math.floor(g.tiles / area * 100 + 0.5) / 100 or 0
    table.insert(out, g)
  end
  return { resources = out }
end

function TOOLS.place_ghosts(args)
  local _, surface, force = tool_context(args)
  local ghosts = args.ghosts or {}
  if #ghosts > 1000 then return { error = "too many ghosts in one call (max 1000)" } end
  -- staleness gate: a layout computed from tick T is refused if any target
  -- cell changed after T (re-scan, regenerate, then place)
  if args.as_of_tick then
    local stale, latest = 0, 0
    local seen_cells = {}
    for _, g in ipairs(ghosts) do
      local key = math.floor((g.x or 0) / 16) .. "|" .. math.floor((g.y or 0) / 16)
      if not seen_cells[key] then
        seen_cells[key] = true
        local t = (storage.dirty_cells or {})[key]
        if t and t > args.as_of_tick then
          stale = stale + 1
          if t > latest then latest = t end
        end
      end
    end
    if stale > 0 then
      return {
        error = "STALE LAYOUT: " .. stale .. " target area(s) changed at tick " .. latest
          .. " but this layout is based on state from tick " .. args.as_of_tick
          .. " (now " .. game.tick .. "). The world moved on — re-scan the area (scan_area / get_occupancy), regenerate the layout, and update as_of_tick before placing.",
        stale_cells = stale,
        last_change_tick = latest,
      }
    end
  end
  local unlocked = unlocked_items(force)
  local dry = args.dry_run and true or false
  local placed, failed, drills, already, built = 0, {}, {}, 0, 0
  -- declarative constructions: when a construction id is given (the CLI sets
  -- it to the layout file's basename), the file IS the desired state — ghosts
  -- previously applied under this id but absent from the file get removed.
  local group = args.construction and tostring(args.construction) or nil
  storage.constructions = storage.constructions or {}
  local new_refs = {}
  local function matches_file(e)
    for _, g in ipairs(ghosts) do
      if e.ghost_name == g.name
        and math.abs(e.position.x - (g.x or 0)) <= 0.5
        and math.abs(e.position.y - (g.y or 0)) <= 0.5
        and (g.direction == nil or e.direction == to_direction(g.direction)) then
        return true
      end
    end
    return false
  end
  local removed = {}
  if group and storage.constructions[group] then
    for _, e in pairs(storage.constructions[group]) do
      -- only ever touch things that are still OUR ghosts; built/gone = skip
      if e.valid and e.name == "entity-ghost" and not matches_file(e) then
        table.insert(removed, { name = e.ghost_name, x = e.position.x, y = e.position.y })
        if not dry then
          mark_dirty(e)
          e.destroy()
        end
      end
    end
  end
  for i, g in ipairs(ghosts) do
    local reason
    local proto = prototypes.entity[g.name or ""]
    if not proto then
      reason = "unknown entity prototype"
    else
      local item = proto.items_to_place_this and proto.items_to_place_this[1]
      local item_name = item and (type(item) == "string" and item or item.name)
      local pos = { g.x, g.y }
      local dir = to_direction(g.direction)
      -- optional train-stop metadata: station (name) is set on the ghost
      -- directly; trains_limit rides in tags and applies at build
      local stop_reason
      if (g.station or g.trains_limit) and proto.type ~= "train-stop" then
        stop_reason = "station/trains_limit are only valid on train-stop ghosts"
      end
      -- optional train schedule (locomotives only): stored in ghost tags and
      -- applied to the train when the ghost is built
      local sched_tags, sched_reason
      if g.schedule then
        if proto.type ~= "locomotive" then
          sched_reason = "schedule is only valid on locomotives (got '" .. proto.type .. "')"
        elseif type(g.schedule) ~= "table" or #g.schedule == 0 then
          sched_reason = "schedule must be a non-empty array of {station, wait?}"
        else
          for _, rrec in ipairs(g.schedule) do
            if type(rrec) ~= "table" or type(rrec.station) ~= "string" then
              sched_reason = "each schedule record needs a station name"
              break
            end
          end
          if not sched_reason then
            sched_tags = { ca_schedule = { records = g.schedule, automatic = g.automatic } }
          end
        end
      end
      -- optional crafting recipe (assembling machines etc.)
      local recipe_reason
      if g.recipe then
        local fr = force.recipes[g.recipe]
        if not prototypes.recipe[g.recipe] then
          recipe_reason = "unknown recipe '" .. tostring(g.recipe) .. "'"
        elseif not (fr and fr.enabled) then
          recipe_reason = "recipe '" .. g.recipe .. "' not researched yet"
        end
      end
      -- idempotent resubmission: an identical ghost still pending counts as
      -- already_placed, and a REAL entity matching the entry counts as built —
      -- the desired state is achieved, not a collision. Files re-apply cleanly
      -- at any stage of construction.
      local satisfied = nil
      for _, ex in pairs(surface.find_entities_filtered { position = { g.x or 0, g.y or 0 }, radius = 0.2, force = force }) do
        if ex.valid then
          if ex.name == "entity-ghost" and ex.ghost_name == g.name and ex.direction == to_direction(g.direction) then
            satisfied = "ghost"
            new_refs[#new_refs + 1] = ex
            break
          elseif ex.name == g.name and (g.direction == nil or ex.direction == to_direction(g.direction)) then
            satisfied = "built"
            break
          end
        end
      end
      if satisfied == "ghost" then
        already = already + 1
        goto placed_done
      elseif satisfied == "built" then
        built = built + 1
        goto placed_done
      end
      if not charted(force, surface, g.x or 0, g.y or 0) then
        reason = "location unexplored — the player has not charted this area"
      elseif not dir then
        reason = "invalid direction '" .. tostring(g.direction) .. "' (use north/east/south/west, diagonals, or 0-15)"
      elseif g.type and g.type ~= "input" and g.type ~= "output" then
        reason = "invalid type '" .. tostring(g.type) .. "' (underground belts take \"input\" or \"output\")"
      elseif not item_name then
        reason = "not a player-buildable entity"
      elseif not unlocked[item_name] then
        reason = "not researched yet (no enabled recipe produces '" .. item_name .. "')"
      elseif stop_reason then
        reason = stop_reason
      elseif sched_reason then
        reason = sched_reason
      elseif recipe_reason then
        reason = recipe_reason
      -- script builds skip collision checks, so check explicitly with the same
      -- rules as hand-placing a ghost — unless overlap was explicitly allowed
      -- (intentional rebuild/upgrade plans drawn over existing builds)
      elseif not (args.allow_overlap or g.allow_overlap) and not surface.can_place_entity {
        name = g.name,
        position = pos,
        direction = dir,
        force = force,
        build_check_type = defines.build_check_type.manual_ghost,
      } then
        if proto.type == "mining-drill" then
          reason = "cannot place here — mining drills must sit on a resource patch (and not collide with anything)"
        else
          reason = "collides with an existing entity, ghost or terrain (set allow_overlap:true only for an intentional overlapping plan)"
        end
      else
        -- drills: report how much ore the mining area actually covers, so a
        -- 1-tile drill is loud instead of silent
        if proto.type == "mining-drill" then
          local r = proto.mining_drill_radius or 0
          local ore = surface.count_entities_filtered {
            area = { { g.x - r, g.y - r }, { g.x + r, g.y + r } }, type = "resource",
          }
          table.insert(drills, { x = g.x, y = g.y, ore_tiles = ore })
        end
        if dry then
          placed = placed + 1
          goto placed_done
        end
        -- pcall: an incompatible recipe/machine combination raises an error
        local ok, created = pcall(surface.create_entity, {
          name = "entity-ghost",
          inner_name = g.name,
          position = pos,
          direction = dir,
          force = force,
          recipe = g.recipe,
          type = g.type, -- underground belts: "input" (goes down) / "output" (comes up)
          tags = sched_tags or (g.trains_limit and { ca_stop = { trains_limit = g.trains_limit } } or nil),
          raise_built = true,
        })
        if ok and created then
          new_refs[#new_refs + 1] = created
          if g.station and proto.type == "train-stop" then
            pcall(function() created.backer_name = g.station end)
          end
          -- the game silently drops recipes the machine can't take — surface that
          if g.recipe then
            local got_ok, got = pcall(function() return created.get_recipe() end)
            if not (got_ok and got and got.name == g.recipe) then
              created.destroy()
              created = nil
              reason = "'" .. g.name .. "' cannot take recipe '" .. g.recipe .. "'"
            end
          end
          if created then placed = placed + 1 end
        elseif not ok then
          reason = "placement error: " .. tostring(created):sub(1, 120)
        else
          reason = "placement failed"
        end
      end
    end
    ::placed_done::
    if reason then
      table.insert(failed, { index = i, name = g.name, x = g.x, y = g.y, reason = reason })
    end
  end
  local res = { placed = placed, failed = failed }
  if already > 0 then res.already_placed = already end
  if built > 0 then res.built = built end
  if group and not dry then storage.constructions[group] = new_refs end
  if #removed > 0 then res[dry and "would_remove" or "removed"] = removed end
  if dry then res.dry_run = true end
  if #drills > 0 then res.drills = drills end
  return res
end

function TOOLS.remove_ghosts(args)
  local _, surface, force = tool_context(args)
  -- precise mode: remove exactly the listed ghosts (an undeploy of a layout
  -- file — pass the same file you placed with)
  if args.ghosts and #args.ghosts > 0 then
    local removed, not_found = 0, 0
    for _, g in ipairs(args.ghosts) do
      local hit = false
      for _, e in pairs(surface.find_entities_filtered { position = { g.x or 0, g.y or 0 }, radius = 0.3, name = "entity-ghost", force = force }) do
        if e.valid and e.ghost_name == g.name
          and (g.direction == nil or e.direction == to_direction(g.direction)) then
          mark_dirty(e)
          e.destroy()
          removed = removed + 1
          hit = true
          break
        end
      end
      if not hit then not_found = not_found + 1 end
    end
    return { removed = removed, not_found = not_found }
  end
  -- area mode: a filter is mandatory — an unfiltered radius wipe once ate a
  -- train stop, 14 inserters and 22 rails of an unrelated plan
  if not ((args.names and #args.names > 0) or (args.types and #args.types > 0)) then
    return { error = "unfiltered area removal is disabled (it destroys unrelated plans). Either pass ghosts:[...] / -f <layout file> to remove exactly a construction's ghosts, or give names/types filters for the area." }
  end
  local radius = math.min(args.radius or 32, 256)
  local wanted_names, wanted_types = {}, {}
  for _, n in ipairs(args.names or {}) do wanted_names[n] = true end
  for _, t in ipairs(args.types or {}) do wanted_types[t] = true end
  local removed = 0
  for _, e in pairs(surface.find_entities_filtered { position = { args.x or 0, args.y or 0 }, radius = radius, name = "entity-ghost", force = force }) do
    if e.valid and (wanted_names[e.ghost_name] or wanted_types[e.ghost_type]) then
      mark_dirty(e)
      e.destroy()
      removed = removed + 1
    end
  end
  return { removed = removed }
end

function TOOLS.get_recipes(args)
  local _, _, force = tool_context(args)
  local out = {}
  for _, name in ipairs(args.names or {}) do
    local r = prototypes.recipe[name]
    if r then
      local ingredients, products = {}, {}
      for _, ing in pairs(r.ingredients) do
        table.insert(ingredients, { name = ing.name, type = ing.type, amount = ing.amount })
      end
      for _, p in pairs(r.products) do
        table.insert(products, { name = p.name, type = p.type, amount = p.amount })
      end
      local force_recipe = force.recipes[name]
      table.insert(out, { name = name, category = r.category, energy = r.energy,
                          enabled = (force_recipe and force_recipe.enabled) or false,
                          ingredients = ingredients, products = products })
    else
      table.insert(out, { name = name, error = "unknown recipe" })
    end
  end
  return { recipes = out }
end

local function run_tool(req)
  local fn = TOOLS[req.name or ""]
  if not fn then return { error = "unknown tool: " .. tostring(req.name) } end
  return fn(req.args or {})
end

-- ---------------------------------------------------------------------------
-- remote interface (driven by the daemon over RCON)
-- ---------------------------------------------------------------------------

-- Re-registering after game.reload_mods() would error; drop the old interface
-- first so the mod is hot-reloadable during development.
if remote.interfaces["planning-agent"] then
  remote.remove_interface("planning-agent")
end

remote.add_interface("planning-agent", {
  -- daemon polls user events; drains the outbox
  poll = function()
    init_storage()
    local out = storage.outbox
    storage.outbox = {}
    rcon.print(helpers.table_to_json({ events = out }))
  end,

  -- daemon pushes agent events (deltas, tools, questions, permissions, ...)
  push = function(json)
    init_storage()
    local data = helpers.json_to_table(json)
    if data and data.events then
      for _, ev in ipairs(data.events) do
        local ok, err = pcall(apply_event, ev)
        if not ok then log("[planning-agent] push error: " .. tostring(err)) end
      end
    end
  end,

  -- daemon executes a world tool and reads the JSON result
  tool = function(json)
    local req = helpers.json_to_table(json)
    if not req then
      rcon.print('{"error":"bad tool request json"}')
      return
    end
    local ok, res = pcall(run_tool, req)
    if ok then
      if type(res) == "table" and res.tick == nil then res.tick = game.tick end
      rcon.print(helpers.table_to_json(res))
    else
      rcon.print(helpers.table_to_json({ error = tostring(res) }))
    end
  end,

  -- test/debug entrypoints: same paths the GUI uses
  say = function(text, player_name, chat_id)
    init_storage()
    enqueue_input(ensure_chat(chat_id), text, player_name or "rcon")
  end,
  enqueue = function(json)
    local ev = helpers.json_to_table(json)
    if ev then table.insert(storage.outbox, ev) end
  end,
  delete_chat_debug = function(chat_id)
    delete_chat(tostring(chat_id))
  end,
  drain_changes = function()
    local out = storage.change_journal or {}
    storage.change_journal = {}
    rcon.print(helpers.table_to_json({ changes = out }))
  end,
  -- mod-rename migration: chat registry + tombstones travel as JSON; chat logs
  -- rebuild from SDK transcripts, constructions/annotations re-apply from files.
  export_state = function()
    local names = {}
    for _, cid in ipairs(storage.chat_order) do
      names[cid] = storage.chats[cid].name
    end
    rcon.print(helpers.table_to_json({
      chat_order = storage.chat_order,
      chat_names = names,
      next_chat_id = storage.next_chat_id or 0,
      deleted_chats = storage.deleted_chats or {},
    }))
  end,
  import_state = function(json)
    init_storage()
    local st = helpers.json_to_table(json)
    if not st then rcon.print('{"error":"bad json"}') return end
    for _, cid in ipairs(st.chat_order or {}) do
      local chat = ensure_chat(cid)
      chat.name = (st.chat_names or {})[cid] or chat.name
    end
    -- drop the auto-created "Chat 1" if the imported registry doesn't have it
    if storage.chats["1"] and not (st.chat_names or {})["1"] then
      storage.chats["1"] = nil
      for i, cid in ipairs(storage.chat_order) do
        if cid == "1" then table.remove(storage.chat_order, i) break end
      end
    end
    storage.next_chat_id = math.max(storage.next_chat_id or 0, tonumber(st.next_chat_id) or 0)
    storage.deleted_chats = st.deleted_chats or {}
    if update_chat_selectors then update_chat_selectors() end
    rcon.print(helpers.table_to_json({ imported = #(st.chat_order or {}) }))
  end,
  log_size = function()
    local chats = {}
    for _, cid in ipairs(storage.chat_order) do
      local c = storage.chats[cid]
      chats[cid] = { name = c.name, log = #c.log, state = c.agent_state, phase = c.phase }
    end
    rcon.print(helpers.table_to_json({ outbox = #storage.outbox, chats = chats }))
  end,
  dump_log = function(n, chat_id)
    local chat = ensure_chat(chat_id)
    local out = {}
    for i = math.max(1, #chat.log - (n or 10) + 1), #chat.log do
      local it = chat.log[i]
      table.insert(out, {
        kind = it.kind, text = it.text, name = it.name, detail = it.detail,
        tool = it.tool, req = it.req, resolved = it.resolved, result = it.result,
        secs = it.secs, questions = it.questions,
      })
    end
    rcon.print(helpers.table_to_json(out))
  end,
})

-- ---------------------------------------------------------------------------
-- GUI events
-- ---------------------------------------------------------------------------

script.on_event(defines.events.on_gui_click, function(event)
  local el = event.element
  if not (el and el.valid and el.name) then return end
  if el.name:sub(1, 3) == "ca_" then init_storage() end
  local player = game.get_player(event.player_index)
  if not player then return end

  if el.name == "ca_toggle" then
    toggle_ui(player)
    return
  elseif el.name == "ca_close" then
    destroy_ui(player.index)
    return
  elseif el.name == "ca_copy" then
    toggle_copy_dialog(player)
    return
  elseif el.name == "ca_copy_frame_close" then
    local ui = storage.ui[player.index]
    if ui and ui.copy_frame and ui.copy_frame.valid then
      ui.copy_frame.destroy()
      ui.copy_frame = nil
    end
    return
  elseif el.name == "ca_chat_new" then
    local chat = new_chat()
    update_chat_selectors()
    switch_chat(player, chat.id)
    return
  elseif el.name == "ca_chat_rename" then
    toggle_rename_dialog(player)
    return
  elseif el.name == "ca_chat_delete" then
    toggle_delete_dialog(player)
    return
  elseif el.name == "ca_delete_frame_close" then
    local ui = storage.ui[player.index]
    if ui and ui.delete_frame and ui.delete_frame.valid then
      ui.delete_frame.destroy()
      ui.delete_frame = nil
    end
    return
  elseif el.name == "ca_chat_delete_ok" then
    local ui = storage.ui[player.index]
    if ui then
      if ui.delete_frame and ui.delete_frame.valid then
        ui.delete_frame.destroy()
        ui.delete_frame = nil
      end
      delete_chat(ui.chat_id)
    end
    return
  elseif el.name == "ca_rename_frame_close" then
    local ui = storage.ui[player.index]
    if ui and ui.rename_frame and ui.rename_frame.valid then
      ui.rename_frame.destroy()
      ui.rename_frame = nil
    end
    return
  elseif el.name == "ca_rename_ok" then
    local ui = storage.ui[player.index]
    if ui and ui.rename_frame and ui.rename_frame.valid then
      local tf = ui.rename_frame.children[2] and ui.rename_frame.children[2].ca_rename_input
      local chat = storage.chats[ui.chat_id]
      if tf and tf.valid and chat and not tf.text:match("^%s*$") then
        chat.name = tf.text
        update_chat_selectors()
      end
      ui.rename_frame.destroy()
      ui.rename_frame = nil
    end
    return
  elseif el.name == "ca_input_mode" then
    local ui = storage.ui[player.index]
    if ui and ui.input and ui.input.valid then
      local text = ui.input.text or ""
      storage.player_multiline[player.index] = not storage.player_multiline[player.index]
      ui.input.destroy()
      local input = add_input_widget(ui, player.index)
      input.text = storage.player_multiline[player.index] and text or text:gsub("\n", " ")
      resize_input(input)
      input.focus()
    end
    return
  elseif el.name == "ca_send" then
    player_send(player)
    return
  elseif el.name == "ca_stop" then
    local ui = storage.ui[player.index]
    if ui then
      table.insert(storage.outbox, { type = "interrupt", chat = ui.chat_id })
      local chat = storage.chats[ui.chat_id]
      if chat then set_phase(chat, "interrupting…") end
    end
    return
  end

  local parts = split(el.name, "|")
  if parts[1] == "ca_perm" then
    local id, decision = tonumber(parts[2]), parts[3]
    local chat, item = find_item(id)
    if chat and item and item.kind == "permission" and not item.resolved then
      table.insert(storage.outbox, { type = "answer", chat = chat.id, id = item.req, decision = decision })
      local summary = decision == "deny" and "✗ denied"
        or (decision == "allow_always" and "✓ always allowed" or "✓ allowed")
      resolve_item(chat, item, summary .. " by " .. player.name)
    end
  elseif parts[1] == "ca_submit" then
    local id = tonumber(parts[2])
    local chat, item = find_item(id)
    if chat and item and item.kind == "question" and not item.resolved then
      local ui = storage.ui[player.index]
      local form = ui and ui.forms[id]
      if form and form.valid then
        local answers = collect_answers(form, item)
        table.insert(storage.outbox, { type = "answer", chat = chat.id, id = item.req, answers = answers })
        resolve_item(chat, item, summarize_answers(item, answers))
      end
    end
  end
end)

script.on_event(defines.events.on_gui_selection_state_changed, function(event)
  local el = event.element
  if not (el and el.valid and el.name == "ca_chat_select") then return end
  local player = game.get_player(event.player_index)
  if not player then return end
  local chat_id = storage.chat_order[el.selected_index]
  if chat_id then switch_chat(player, chat_id) end
end)

-- radiobutton exclusivity within one question
script.on_event(defines.events.on_gui_checked_state_changed, function(event)
  local el = event.element
  if not (el and el.valid and el.name) then return end
  local parts = split(el.name, "|")
  if parts[1] ~= "ca_opt" or el.type ~= "radiobutton" or not el.state then return end
  local prefix = "ca_opt|" .. parts[2] .. "|" .. parts[3] .. "|"
  for _, sibling in pairs(el.parent.children) do
    if sibling.name and sibling.name:sub(1, #prefix) == prefix and sibling.name ~= el.name then
      sibling.state = false
    end
  end
end)

script.on_event(defines.events.on_gui_text_changed, function(event)
  local el = event.element
  if el and el.valid and el.name == "ca_input" then
    resize_input(el)
  end
end)

script.on_event(defines.events.on_gui_confirmed, function(event)
  local el = event.element
  if not (el and el.valid) then return end
  local player = game.get_player(event.player_index)
  if not player then return end
  if el.name == "ca_input" then
    player_send(player) -- text-boxes don't confirm, but keep this for safety
  elseif el.name == "ca_rename_input" then
    local ui = storage.ui[player.index]
    local chat = ui and storage.chats[ui.chat_id]
    if chat and not el.text:match("^%s*$") then
      chat.name = el.text
      update_chat_selectors()
    end
    if ui and ui.rename_frame and ui.rename_frame.valid then
      ui.rename_frame.destroy()
      ui.rename_frame = nil
    end
  end
end)

script.on_event(defines.events.on_gui_closed, function(event)
  local el = event.element
  if el and el.valid and el.name == "ca_frame" then
    destroy_ui(event.player_index)
  end
end)

-- Shift+Enter (custom-input from data.lua) sends while the chat window is open.
-- Modifier combos reach custom inputs even with the text-box focused; plain
-- Enter stays a newline.
script.on_event("ca-send", function(event)
  local player = game.get_player(event.player_index)
  if not player then return end
  local ui = storage.ui[player.index]
  if ui and ui.frame and ui.frame.valid then
    player_send(player)
  end
end)

-- ---------------------------------------------------------------------------
-- player lifecycle
-- ---------------------------------------------------------------------------

-- built entities carrying agent tags get their metadata applied
local function apply_schedule_tags(event)
  local ent = event.entity or event.created_entity
  if not (ent and ent.valid) then return end
  if ent.type == "train-stop" and event.tags and event.tags.ca_stop then
    local st = event.tags.ca_stop
    pcall(function()
      if st.trains_limit then ent.trains_limit = st.trains_limit end
    end)
    return
  end
  if ent.type ~= "locomotive" then return end
  local sched = event.tags and event.tags.ca_schedule
  if not (sched and sched.records) then return end
  local records = {}
  for _, r in ipairs(sched.records) do
    local w, wc = r.wait, nil
    if w == "full" then wc = { { type = "full", compare_type = "and" } }
    elseif w == "empty" then wc = { { type = "empty", compare_type = "and" } }
    elseif w == "inactivity" then wc = { { type = "inactivity", ticks = 300, compare_type = "and" } }
    elseif type(w) == "table" and tonumber(w.seconds) then
      wc = { { type = "time", ticks = math.floor(tonumber(w.seconds) * 60), compare_type = "and" } }
    else wc = { { type = "time", ticks = 300, compare_type = "and" } } end
    table.insert(records, { station = r.station, wait_conditions = wc })
  end
  local ok, err = pcall(function()
    ent.train.schedule = { current = 1, records = records }
    if sched.automatic ~= false then ent.train.manual_mode = false end
  end)
  if not ok then log("[planning-agent] schedule apply failed: " .. tostring(err)) end
end

local BUILD_SOURCES = {
  [defines.events.on_built_entity] = "player",
  [defines.events.on_robot_built_entity] = "robot",
  [defines.events.script_raised_built] = "script",
  [defines.events.script_raised_revive] = "robot", -- revives are executed plans
}
for ev, src in pairs(BUILD_SOURCES) do
  script.on_event(ev, function(e)
    local ent = e.entity or e.created_entity
    mark_dirty(ent)
    journal("add", ent, src)
    apply_schedule_tags(e)
  end)
end
script.on_event(defines.events.on_entity_died, function(e)
  mark_dirty(e.entity)
  journal("remove", e.entity, "died")
end)
script.on_event(defines.events.script_raised_destroy, function(e)
  mark_dirty(e.entity)
  journal("remove", e.entity, "script")
end)
script.on_event(defines.events.on_player_mined_entity, function(e)
  mark_dirty(e.entity)
  journal("remove", e.entity, "player")
end)
script.on_event(defines.events.on_robot_mined_entity, function(e)
  mark_dirty(e.entity)
  journal("remove", e.entity, "robot")
end)
script.on_event(defines.events.on_player_rotated_entity, function(e)
  mark_dirty(e.entity)
  journal("rotate", e.entity, "player")
end)

script.on_event(defines.events.on_player_created, function(event)
  local player = game.get_player(event.player_index)
  if player then
    ensure_button(player)
    player.print("[Planning Agent] Click the [color=orange]Claude[/color] button (top-left) to chat with the build-planning agent.")
  end
end)

script.on_event(defines.events.on_player_joined_game, function(event)
  local player = game.get_player(event.player_index)
  if player then ensure_button(player) end
end)

script.on_event(defines.events.on_player_left_game, function(event)
  destroy_ui(event.player_index)
end)

-- ---------------------------------------------------------------------------
-- per-tick upkeep: deferred scroll + elapsed-timer refresh
-- ---------------------------------------------------------------------------

script.on_event(defines.events.on_tick, function()
  if storage.scroll_fix and next(storage.scroll_fix) then
    for player_index, deadline in pairs(storage.scroll_fix) do
      local ui = storage.ui[player_index]
      if ui and ui.scroll and ui.scroll.valid and type(deadline) == "number" and game.tick <= deadline then
        ui.scroll.scroll_to_bottom()
      else
        storage.scroll_fix[player_index] = nil
      end
    end
  end
  if game.tick % 30 == 0 and storage.ui and next(storage.ui) then
    for _, ui in pairs(storage.ui) do
      local chat = ui.chat_id and storage.chats and storage.chats[ui.chat_id]
      if chat and chat.agent_state == "running" then
        update_status_bars(chat.id)
        break -- update_status_bars already covers every open UI for that chat
      end
    end
  end
end)
