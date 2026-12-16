local home = noctalia.getenv("HOME") or ""
local cache_home = noctalia.getenv("XDG_CACHE_HOME")
if cache_home == nil or cache_home == "" then cache_home = home .. "/.cache" end
local ORB_DIR = cache_home .. "/agentik/orbs"
local FRAME_RATE = 30
local FRAME_COUNT = 60
local ORBS_READY = false
local orb_config = noctalia.state.get("agentik_orbs")
if type(orb_config) == "table" then
    ORB_DIR = tostring(orb_config.directory or ORB_DIR)
    FRAME_RATE = tonumber(orb_config.fps) or FRAME_RATE
    FRAME_COUNT = tonumber(orb_config.frame_count) or FRAME_COUNT
    ORBS_READY = orb_config.ready == true
end
local function panel_redraw_interval_ms()
    return 1000 / FRAME_RATE
end

local function orb_image(props)
    if ORBS_READY then return ui.image(props) end
    return ui.glyph({
        name = "sparkles",
        size = props.width or 20,
        color = "primary",
    })
end
local CHAT_RENDERED_EVENTS = 12
local chat_event_limit = CHAT_RENDERED_EVENTS
local sessions = noctalia.state.get("sessions") or { active = 0, sessions = {} }
local frame = 0
local panel_redraw_credit_ms = 0
local panel_stream_dirty = false
local open = false
local render
local panel_mode = "sessions"
local chat_picker_open = false
local chat_fork = false
local chat_busy = false
local chat_loading = false
local expanded_chat_output = {}
local chat_messages = {}
local chat_events = {}
local chat_feed_revision = nil
local chat_error = nil
local chat_draft = ""
local chat_input_revision = 0
local chat_targets = {}
local chat_selected = false
local chat_session_id = nil
local chat_session_title = nil
local chat_session_cwd = nil
local chat_session_model = nil
local chat_session_harness = nil
local chat_new_cwd = ""
local chat_harnesses = {}
local chat_health = nil
local chat_new_harness = nil
local chat_new_model = nil
local chat_model_menu_open = false
local chat_model_input_revision = 0
local chat_model_filter = ""
local chat_target_filter = ""
local chat_bridge = noctalia.pluginDir() .. "/chat_bridge.py"
-- Bridge output is emitted only after the journal is processed; a large
-- session can take several seconds, past runAsync's 5 s default timeout.
local chat_bridge_timeout_ms = 60000
local chat_scroll_revision = 0
local chat_scroll_to_bottom_on_load = false
local chat_terminal_owns_session = false
local chat_stream_target = ""
local chat_stream_revealed = 0
local chat_stream_credit = 0
local CHAT_STREAM_CHARS_PER_SECOND = 40
local CHAT_STREAM_MAX_FRAME_MS = 50

local function chat_writable()
    return not chat_busy and not chat_terminal_owns_session
end

local Session = require("./session_ui.luau")
local configured_bool = Session.configured_bool
local model_name = Session.model_name
local copy_response = Session.copy_response
Session.refresh(sessions.sessions or {})

local function session_orb(state, moving)
    return orb_image({
        path = ORB_DIR .. "/" .. state .. "-20-" .. tostring(moving and frame or 0) .. ".svg",
        width = 20,
        height = 20,
    })
end

local state_of = Session.state_of
local elapsed = Session.elapsed

local function frame_index()
    if configured_bool("reduce_motion", false) then return 0 end
    return math.floor(noctalia.nowMs() * FRAME_RATE / 1000) % FRAME_COUNT
end

local function chat_stream_animating()
    if not chat_busy or configured_bool("reduce_motion", false) then return false end
    return chat_stream_revealed < (utf8.len(chat_stream_target) or 0)
end

local function needs_panel_frame_tick()
    if not open or configured_bool("reduce_motion", false) then return false end
    if panel_mode == "chat" then
        return (ORBS_READY and chat_loading) or (chat_selected and not chat_picker_open and chat_stream_animating())
    end
    return ORBS_READY and Session.animating()
end

local function hex_encode(value)
    local encoded = {}
    for index = 1, #value do
        encoded[#encoded + 1] = string.format("%02x", string.byte(value, index))
    end
    return table.concat(encoded)
end

local function selected_harness()
    for _, harness in ipairs(chat_harnesses) do
        if harness.id == chat_new_harness then return harness end
    end
    return chat_harnesses[1]
end

local function select_option(options, index_value, text_value)
    if type(text_value) == "string" and text_value ~= "" then
        for index, option in ipairs(options) do
            if option == text_value then return index end
        end
    end
    local index = tonumber(index_value)
    if index ~= nil and options[index + 1] ~= nil then return index + 1 end
    return 1
end

local function harness_options()
    local labels = {}
    for _, harness in ipairs(chat_harnesses) do
        labels[#labels + 1] = tostring(harness.name or harness.id)
    end
    return labels
end

local function harness_index()
    for index, harness in ipairs(chat_harnesses) do
        if harness.id == chat_new_harness then return index - 1 end
    end
    return 0
end
local function model_options()
    local harness = selected_harness()
    return type(harness) == "table" and type(harness.models) == "table" and harness.models or {}
end
local function fuzzy_matches(needle, haystack)
    local query = string.lower(needle)
    if query == "" then return true end
    local value = string.lower(tostring(haystack or ""))
    local offset = 1
    for index = 1, #query do
        local found = string.find(value, string.sub(query, index, index), offset, true)
        if found == nil then return false end
        offset = found + 1
    end
    return true
end

local function model_picker()
    local options = model_options()
    local children = {
        ui.row({ gap = 4, align = "center" }, {
            ui.input({
                key = "panel-chat-model-" .. tostring(chat_new_harness) .. "-" .. tostring(chat_model_input_revision),
                width = 416,
                value = chat_new_model or "",
                placeholder = noctalia.tr("ui.chat_model_placeholder"),
                enabled = not chat_busy,
                onChange = function(value)
                    chat_new_model = tostring(value or "")
                    chat_model_filter = chat_new_model
                    chat_model_menu_open = #options > 0
                    render()
                end,
            }),
            ui.button({
                text = "⌄",
                variant = "ghost",
                controlSize = "sm",
                tooltip = noctalia.tr("ui.chat_model_suggestions"),
                enabled = not chat_busy and #options > 0,
                onClick = function()
                    chat_model_filter = ""
                    chat_model_menu_open = not chat_model_menu_open
                    render()
                end,
            }),
        }),
    }
    if chat_model_menu_open and #options > 0 then
        local choices = {}
        for _, option in ipairs(options) do
            if fuzzy_matches(chat_model_filter, option) then
                table.insert(choices, ui.button({
                    text = option,
                    variant = option == chat_new_model and "primary" or "ghost",
                    enabled = not chat_busy,
                    onClick = function()
                        chat_new_model = option
                        chat_model_filter = ""
                        chat_model_menu_open = false
                        chat_model_input_revision = chat_model_input_revision + 1
                        render()
                    end,
                }))
            end
        end
        if #choices > 0 then
            table.insert(children, ui.scroll({ width = 456, height = 144, gap = 4 }, choices))
        end
    end
    return ui.column({ gap = 4 }, children)
end

local function sync_chat_stream_animation()
    local message = chat_messages[#chat_messages]
    local target = chat_busy and type(message) == "table" and message.role == "assistant"
        and tostring(message.text or "") or ""
    if configured_bool("reduce_motion", false) then
        chat_stream_target = target
        chat_stream_revealed = utf8.len(target) or 0
        chat_stream_credit = 0
        return
    end
    if chat_stream_target ~= "" and target:sub(1, #chat_stream_target) == chat_stream_target then
        chat_stream_target = target
        return
    end
    chat_stream_target = target
    chat_stream_revealed = target == "" and 0 or 1
    chat_stream_credit = 0
end

local function animated_chat_text(message, index)
    if chat_busy and not configured_bool("reduce_motion", false) and index == #chat_messages and message.role == "assistant" then
        local offset = utf8.offset(chat_stream_target, chat_stream_revealed + 1)
        return offset == nil and chat_stream_target or chat_stream_target:sub(1, offset - 1)
    end
    return message.text
end

local function advance_chat_stream_animation(delta_ms)
    if not chat_stream_animating() then return false end
    chat_stream_credit = chat_stream_credit
        + math.min(delta_ms, CHAT_STREAM_MAX_FRAME_MS) * CHAT_STREAM_CHARS_PER_SECOND / 1000
    local advance = math.floor(chat_stream_credit)
    if advance == 0 then return false end
    chat_stream_credit = chat_stream_credit - advance
    chat_stream_revealed = math.min(chat_stream_revealed + advance, utf8.len(chat_stream_target) or 0)
    return true
end

local function apply_chat_result(result)
    chat_loading = false
    local payload = noctalia.json.decode(result.stdout or "")
    chat_busy = type(payload) == "table" and payload.busy == true
    if type(payload) ~= "table" then
        chat_error = noctalia.tr("ui.chat_error")
    else
        local feed = payload.feed
        if type(feed) == "table" then
            if feed.reset == true and type(feed.events) == "table" then
                chat_events = feed.events
            elseif type(feed.events) == "table" then
                for _, event in ipairs(feed.events) do table.insert(chat_events, event) end
            end
            if type(feed.revision) == "string" then chat_feed_revision = feed.revision end
        end
        if type(payload.messages) == "table" then
            chat_messages = payload.messages
            sync_chat_stream_animation()
            if chat_scroll_to_bottom_on_load then
                chat_scroll_revision = chat_scroll_revision + 1
                chat_scroll_to_bottom_on_load = false
            end
        end
        if type(payload.targets) == "table" then chat_targets = payload.targets end
        if type(payload.harnesses) == "table" then chat_harnesses = payload.harnesses end
        if type(payload.health) == "table" then chat_health = payload.health end
        chat_selected = payload.selected == true
        chat_fork = payload.mode == "fork"
        chat_session_id = payload.session_id
        chat_session_title = payload.title
        chat_session_cwd = payload.cwd
        chat_session_model = payload.model
        chat_session_harness = payload.harness
        chat_terminal_owns_session = payload.active == true and payload.mode == "resume"
        if chat_new_harness == nil and type(chat_harnesses[1]) == "table" then
            chat_new_harness = chat_harnesses[1].id
        end
        local harness = selected_harness()
        if chat_new_model == nil and type(harness) == "table" then
            chat_new_model = harness.default_model
        end
        if chat_new_cwd == "" then
            if type(payload.cwd) == "string" then
                chat_new_cwd = payload.cwd
            elseif type(chat_targets[1]) == "table" and type(chat_targets[1].cwd) == "string" then
                chat_new_cwd = chat_targets[1].cwd
            end
        end
        if payload.ok == true then
            chat_error = nil
        else
            chat_error = tostring(payload.error or noctalia.tr("ui.chat_error"))
        end
    end
    if open then render() end
end

local function load_chat(scroll_to_bottom)
    if scroll_to_bottom then chat_scroll_to_bottom_on_load = true end
    if chat_busy then return end
    chat_loading = true
    chat_busy = true
    noctalia.runAsync(
        {"python3", chat_bridge, "load"},
        apply_chat_result,
        chat_bridge_timeout_ms
    )
end

local function submit_chat(value)
    local message = tostring(value or ""):match("^%s*(.-)%s*$")
    if not chat_writable() or message == "" then return end
    chat_busy = true
    chat_error = nil
    chat_draft = ""
    chat_events = {}
    chat_feed_revision = nil
    chat_input_revision = chat_input_revision + 1
    table.insert(chat_messages, { role = "user", text = message })
    chat_scroll_revision = chat_scroll_revision + 1
    render()
    noctalia.runAsync(
        {"python3", chat_bridge, "send", hex_encode(message)},
        apply_chat_result,
        chat_bridge_timeout_ms
    )
end
local function select_chat_session(path)
    if chat_busy or type(path) ~= "string" then return end
    chat_picker_open = false
    chat_draft = ""
    chat_scroll_to_bottom_on_load = true
    chat_loading = true
    chat_busy = true
    render()
    noctalia.runAsync(
        {"python3", chat_bridge, "select", hex_encode(path)},
        apply_chat_result,
        chat_bridge_timeout_ms
    )
end

local function open_session_chat(session_id)
    if chat_busy or type(session_id) ~= "string" or session_id == "" then return end
    panel_mode = "chat"
    chat_picker_open = false
    chat_draft = ""
    chat_loading = true
    chat_busy = true
    chat_error = nil
    chat_scroll_to_bottom_on_load = true
    render()
    noctalia.runAsync(
        {"python3", chat_bridge, "select-id", hex_encode(session_id)},
        apply_chat_result,
        chat_bridge_timeout_ms
    )
end

local function start_chat_session(cwd)
    local path = tostring(cwd or ""):match("^%s*(.-)%s*$")
    if chat_busy or path == "" or chat_new_harness == nil or chat_new_model == nil then return end
    chat_picker_open = false
    chat_draft = ""
    chat_loading = true
    chat_scroll_to_bottom_on_load = true
    chat_busy = true
    chat_error = nil
    chat_events = {}
    chat_feed_revision = nil
    render()
    noctalia.runAsync(
        {
            "python3",
            chat_bridge,
            "new",
            hex_encode(path),
            hex_encode(chat_new_harness),
            hex_encode(chat_new_model),
        },
        apply_chat_result,
        chat_bridge_timeout_ms
    )
end

local function reset_chat()
    if chat_busy then return end
    chat_busy = true
    chat_error = nil
    chat_draft = ""
    chat_events = {}
    chat_feed_revision = nil
    chat_input_revision = chat_input_revision + 1
    render()
    noctalia.runAsync(
        {"python3", chat_bridge, "reset"},
        apply_chat_result,
        chat_bridge_timeout_ms
    )
end

local function cancel_chat()
    if not chat_busy then return end
    noctalia.runAsync(
        {"python3", chat_bridge, "cancel"},
        apply_chat_result,
        chat_bridge_timeout_ms
    )
end

local function open_chat_terminal()
    if chat_busy then return end
    chat_busy = true
    chat_error = nil
    noctalia.runAsync(
        {"python3", chat_bridge, "open"},
        function(result)
            local payload = noctalia.json.decode(result.stdout or "")
            chat_busy = false
            if type(payload) ~= "table" then
                chat_error = noctalia.tr("ui.chat_error")
            elseif payload.ok ~= true then
                chat_error = tostring(payload.error or noctalia.tr("ui.chat_error"))
            end
            render()
        end,
        chat_bridge_timeout_ms
    )
end

local function same_chat_messages(left, right)
    if #left ~= #right then return false end
    for index, message in ipairs(left) do
        local candidate = right[index]
        if type(candidate) ~= "table"
            or message.role ~= candidate.role
            or message.text ~= candidate.text then
            return false
        end
    end
    return true
end

local function same_chat_events(left, right)
    if #left ~= #right then return false end
    for index, event in ipairs(left) do
        local candidate = right[index]
        if type(candidate) ~= "table"
            or event.sequence ~= candidate.sequence
            or event.id ~= candidate.id
            or event.kind ~= candidate.kind
            or event.text ~= candidate.text then
            return false
        end
    end
    return true
end

local function apply_chat_status(result)
    local payload = noctalia.json.decode(result.stdout or "")
    if type(payload) ~= "table" then
        chat_error = noctalia.tr("ui.chat_error")
        if open then render() end
        return
    end
    local changed = chat_busy ~= (payload.busy == true)
    chat_busy = payload.busy == true
    local feed = payload.feed
    if type(feed) == "table" then
        if feed.reset == true and type(feed.events) == "table" and not same_chat_events(chat_events, feed.events) then
            chat_events = feed.events
            changed = true
        elseif type(feed.events) == "table" and #feed.events > 0 then
            for _, event in ipairs(feed.events) do table.insert(chat_events, event) end
            changed = true
        end
        if type(feed.revision) == "string" and chat_feed_revision ~= feed.revision then
            chat_feed_revision = feed.revision
            changed = true
        end
    end
    if type(payload.messages) == "table"
        and (chat_busy or type(feed) ~= "table")
        and not same_chat_messages(chat_messages, payload.messages) then
        chat_messages = payload.messages
        sync_chat_stream_animation()
        changed = true
        if chat_scroll_to_bottom_on_load then
            chat_scroll_revision = chat_scroll_revision + 1
            chat_scroll_to_bottom_on_load = false
        end
    end
    local terminal_owns_session = payload.active == true and payload.mode == "resume"
    if chat_terminal_owns_session ~= terminal_owns_session then changed = true end
    chat_terminal_owns_session = terminal_owns_session
    local error = nil
    if payload.ok ~= true then error = tostring(payload.error or noctalia.tr("ui.chat_error")) end
    if chat_error ~= error then changed = true end
    chat_error = error
    if not changed then return end
    if open then render() end
end

local function chat_error_label()
    if chat_error == nil then return nil end
    return ui.label({
        text = noctalia.tr("ui.chat_error_detail", { error = chat_error }),
        color = "error",
        maxWidth = 536,
        maxLines = 3,
    })
end

local function target_matches(target)
    if chat_target_filter:match("%S") == nil then return true end
    return fuzzy_matches(chat_target_filter, target.title)
        or fuzzy_matches(chat_target_filter, target.project)
        or fuzzy_matches(chat_target_filter, target.cwd)
        or fuzzy_matches(chat_target_filter, target.model)
end

local function chat_picker()
    local target_rows = {}
    local shown = 0
    for index, target in ipairs(chat_targets) do
        if target_matches(target) then
            shown = shown + 1
            if shown > 12 then break end
        local available = target.resumable == true or target.forkable == true
        local status = not available and noctalia.tr("ui.chat_unavailable") or target.resumable == true
            and noctalia.tr("ui.chat_ready")
            or (target.active == true and noctalia.tr("ui.chat_fork_active")
                or noctalia.tr("ui.chat_fork_snapshot"))
        local detail = tostring(target.project or target.cwd or "")
        if type(target.model) == "string" then detail = detail .. " · " .. model_name(target.model) end
        table.insert(target_rows, ui.column({
            key = "panel-chat-target-" .. tostring(target.id or index),
            gap = 4,
            paddingV = 4,
        }, {
            ui.button({
                text = tostring(target.title or target.id or noctalia.tr("ui.chat_session")),
                variant = "ghost",
                enabled = available and not chat_busy,
                onClick = function() select_chat_session(target.path) end,
            }),
            ui.label({
                text = detail .. " · " .. status,
                color = available and Session.secondary_text() or "secondary",
                fontSize = 12,
                maxLines = 1,
            }),
        }))
        end
    end
    if #target_rows == 0 then
        table.insert(target_rows, ui.label({
            text = noctalia.tr("ui.chat_no_sessions"),
            color = Session.secondary_text(),
        }))
    end
    local children = {
        ui.label({ text = noctalia.tr("ui.chat_new"), fontSize = 15, fontWeight = "bold" }),
        ui.label({
            text = noctalia.tr("ui.chat_picker_help"),
            color = Session.secondary_text(),
            maxWidth = 536,
            maxLines = 3,
        }),
        ui.row({ gap = 8, align = "center" }, {
            ui.label({ text = noctalia.tr("ui.chat_harness"), width = 80, color = Session.secondary_text() }),
            ui.select({
                key = "panel-chat-harness",
                options = harness_options(),
                selectedIndex = harness_index(),
                width = 456,
                enabled = not chat_busy and #chat_harnesses > 0,
                onChange = function(index, text)
                    local selected = chat_harnesses[select_option(harness_options(), index, text)]
                    if type(selected) == "table" then
                        chat_new_harness = selected.id
                        chat_new_model = selected.default_model
                        chat_model_filter = ""
                        chat_model_menu_open = false
                        render()
                    end
                end,
            }),
        }),
        ui.row({ gap = 8, align = "center" }, {
            ui.label({ text = noctalia.tr("ui.chat_model"), width = 80, color = Session.secondary_text() }),
            model_picker(),
        }),
        ui.row({ gap = 8, align = "center" }, {
            ui.input({
                width = 448,
                key = "new-session-path",
                value = chat_new_cwd,
                placeholder = noctalia.tr("ui.chat_project_placeholder"),
                enabled = not chat_busy,
                onChange = function(value)
                    chat_new_cwd = value
                    render()
                end,
                onSubmit = start_chat_session,
            }),
            ui.button({
                text = noctalia.tr("ui.chat_start"),
                variant = "primary",
                controlSize = "sm",
                enabled = not chat_busy
                    and chat_new_cwd:match("%S") ~= nil
                    and chat_new_harness ~= nil
                    and type(chat_new_model) == "string"
                    and chat_new_model:match("%S") ~= nil,
                onClick = function() start_chat_session(chat_new_cwd) end,
            }),
        }),
        ui.label({ text = noctalia.tr("ui.chat_recent"), fontWeight = "bold" }),
        ui.input({
            key = "panel-chat-target-filter",
            width = 536,
            value = chat_target_filter,
            placeholder = noctalia.tr("ui.chat_find_sessions_placeholder"),
            enabled = not chat_busy,
            onChange = function(value)
                chat_target_filter = tostring(value or "")
                render()
            end,
        }),
        ui.scroll({ flexGrow = 1, gap = 4 }, target_rows),
    }
    if type(chat_health) == "table" then
        local detail = chat_health.ready == true
            and noctalia.tr("ui.health_ready", { harnesses = table.concat(chat_health.harnesses or {}, ", ") })
            or tostring((chat_health.issues or {})[1] or noctalia.tr("ui.health_not_ready"))
        table.insert(children, 1, ui.column({
            paddingH = 8,
            paddingV = 8,
            radius = 10,
            fill = chat_health.ready == true and "primary/0.10" or "error/0.10",
        }, {
            ui.label({
                text = chat_health.ready == true and noctalia.tr("ui.health_title_ready")
                    or noctalia.tr("ui.health_title_action"),
                color = chat_health.ready == true and "primary" or "error",
                fontWeight = "bold",
            }),
            ui.label({ text = detail, color = Session.secondary_text(), maxLines = 2 }),
        }))
    end
    local error_label = chat_error_label()
    if error_label ~= nil then table.insert(children, error_label) end
    if chat_busy then
        table.insert(children, ui.label({ text = noctalia.tr("ui.chat_loading"), color = "secondary" }))
    end
    return ui.column({ flexGrow = 1, gap = 8 }, children)
end

-- Lightweight markdown rendering for the discussion feed. The installed
-- runtime has no ui.markdown control, so messages are split into blocks
-- (code fences, headings, lists, paragraphs) rendered with plain labels;
-- inline emphasis markers are stripped so the text stays readable.
local function chat_inline_text(value)
    local out = tostring(value or "")
    if out:find("`", 1, true) then out = out:gsub("`([^`]*)`", "%1") end
    if out:find("*", 1, true) then
        out = out:gsub("%*%*([^*]*)%*%*", "%1")
        out = out:gsub("%*([^*]*)%*", "%1")
    end
    if out:find("~~", 1, true) then out = out:gsub("%~%~([^~]*)%~%~", "%1") end
    if out:find("[", 1, true) and out:find("](", 1, true) then
        out = out:gsub("%[([^]]*)%][(]([^)]*)[)]", "%1")
    end
    return out
end

local function append_chat_text_block(blocks, text)
    local previous = blocks[#blocks]
    if previous ~= nil and previous.kind == "text" and previous.line_count < 4 then
        previous.text = previous.text .. "\n" .. text
        previous.line_count = previous.line_count + 1
    else
        blocks[#blocks + 1] = { kind = "text", text = text, line_count = 1 }
    end
end

local function chat_message_blocks(value)
    local blocks = {}
    local lines = {}
    for line in tostring(value or ""):gmatch("[^\r\n]+") do
        lines[#lines + 1] = line
    end
    local index = 1
    while index <= #lines do
        local line = lines[index]
        if line:match("^%s*`+") then
            local code = {}
            index = index + 1
            while index <= #lines and not lines[index]:match("^%s*`+%s*$") do
                code[#code + 1] = lines[index]
                index = index + 1
            end
            index = index + 1
            blocks[#blocks + 1] = { kind = "code", lines = code }
        else
            local level, heading = line:match("^%s*(#+)%s+(.+)$")
            if level ~= nil then
                blocks[#blocks + 1] = { kind = "heading", level = #level, text = chat_inline_text(heading) }
            else
                local number, item = line:match("^%s*(%d+)[.)]%s+(.+)$")
                if number ~= nil then
                    blocks[#blocks + 1] = {
                        kind = "list", ordered = true, number = number, text = chat_inline_text(item),
                    }
                else
                    local item = line:match("^%s*[-*+]%s+(.+)$")
                    if item ~= nil then
                        blocks[#blocks + 1] = { kind = "list", text = chat_inline_text(item) }
                    elseif not line:match("^%s*$") then
                        append_chat_text_block(blocks, chat_inline_text(line))
                    end
                end
            end
            index = index + 1
        end
    end
    return blocks
end

local function chat_code_block(lines)
    local source = table.concat(lines, "\n")
    local code = {}
    for _, line in ipairs(lines) do
        table.insert(code, ui.label({
            text = line,
            maxWidth = 520,
            maxLines = 1,
            color = Session.secondary_text(),
        }))
    end
    if #code == 0 then table.insert(code, ui.label({ text = "", maxWidth = 520, maxLines = 1 })) end
    return ui.column({
        gap = 4,
        paddingH = 8,
        paddingV = 8,
        radius = 10,
        fill = "surface_container_high",
    }, {
        ui.row({ align = "center", gap = 8 }, {
            ui.label({ text = noctalia.tr("ui.chat_code"), color = Session.secondary_text(), fontSize = 12, flexGrow = 1 }),
            ui.button({
                glyph = "copy",
                glyphSize = 13,
                variant = "ghost",
                controlSize = "sm",
                tooltip = noctalia.tr("ui.chat_copy_code"),
                onClick = function() copy_response(source) end,
            }),
        }),
        ui.column({ gap = 4 }, code),
    })
end

local function chat_body_labels(text)
    local labels = {}
    for _, block in ipairs(chat_message_blocks(text)) do
        if block.kind == "code" then
            labels[#labels + 1] = chat_code_block(block.lines)
        elseif block.kind == "heading" then
            labels[#labels + 1] = ui.label({
                text = block.text,
                maxWidth = 520,
                maxLines = 3,
                fontWeight = "bold",
                fontSize = block.level <= 2 and 14 or 13,
            })
        elseif block.kind == "list" then
            labels[#labels + 1] = ui.label({
                text = (block.ordered and (block.number .. ". ") or "• ") .. block.text,
                maxWidth = 520,
                maxLines = 6,
            })
        else
            local display, bold = block.text:match("^%*%*(.-)%*%*$")
            labels[#labels + 1] = ui.label({
                text = bold ~= nil and display or block.text,
                maxWidth = 520,
                maxLines = 12,
                fontWeight = bold ~= nil and "bold" or nil,
            })
        end
    end
    if #labels == 0 then
        labels[#labels + 1] = ui.label({ text = "", maxWidth = 520, maxLines = 12 })
    end
    return labels
end

local function monitored_chat_session()
    if type(chat_session_id) ~= "string" or chat_session_id == "" then return nil end
    local id = chat_session_harness == "hermes" and "hermes:" .. chat_session_id or chat_session_id
    for _, item in ipairs(sessions.sessions or {}) do
        if item.id == id then return item end
    end
    return nil
end

local function chat_context(item)
    local parts = {}
    if type(chat_session_harness) == "string" then table.insert(parts, chat_session_harness) end
    if type(chat_session_model) == "string" then table.insert(parts, model_name(chat_session_model)) end
    if item ~= nil and type(item.activity) == "string" and item.activity ~= "" then
        table.insert(parts, item.activity)
    end
    return table.concat(parts, " · ")
end

local function chat_message_card(message, index)
    local user = message.role == "user"
    local role = user and noctalia.tr("ui.chat_you") or noctalia.tr("ui.chat_assistant")
    return ui.column({
        key = "panel-chat-message-" .. tostring(index),
        gap = 4,
        paddingH = 12,
        paddingV = 8,
        radius = 10,
        fill = user and "primary/0.10" or "surface_container",
    }, {
        ui.label({
            text = role,
            color = user and "primary" or "secondary",
            fontWeight = "bold",
            fontSize = 12,
        }),
        ui.column({ gap = 4 }, chat_body_labels(animated_chat_text(message, index))),
    })
end

local function chat_choice_event_card(event, index)
    local rows = {
        ui.label({
            text = noctalia.tr("ui.choice_needed"),
            color = "secondary",
            fontWeight = "bold",
            fontSize = 12,
        }),
        ui.label({ text = tostring(event.text or ""), maxWidth = 520, maxLines = 6 }),
    }
    if type(event.choices) == "table" then
        for _, choice in ipairs(event.choices) do
            if type(choice) == "table" and type(choice.value) == "string" then
                local response = choice.value
                local label = type(choice.label) == "string" and choice.label or response
                table.insert(rows, ui.row({ gap = 8, align = "center" }, {
                    ui.button({
                        text = response,
                        variant = "ghost",
                        controlSize = "sm",
                        tooltip = noctalia.tr("ui.copy_choice", { choice = label }),
                        onClick = function() copy_response(response) end,
                    }),
                    ui.label({ text = label, color = Session.secondary_text(), maxWidth = 430, maxLines = 3 }),
                }))
            end
        end
    end
    return ui.column({
        key = "panel-chat-choice-" .. tostring(event.sequence or event.id or index),
        gap = 4,
        paddingH = 12,
        paddingV = 8,
        radius = 10,
        fill = "secondary/0.10",
    }, rows)
end

local function chat_event_label(kind, tool)
    if kind == "thinking" then return noctalia.tr("ui.chat_event_thinking") end
    if kind == "todo" then return noctalia.tr("ui.chat_event_todo") end
    if kind == "session_exit" then return noctalia.tr("ui.chat_event_session_exit") end
    if kind == "tool_call" then return noctalia.tr("ui.chat_event_tool_call", { tool = tool or "" }) end
    if kind == "tool_start" then return noctalia.tr("ui.chat_event_tool_start", { tool = tool or "" }) end
    if kind == "tool_output" then return noctalia.tr("ui.chat_event_tool_output", { tool = tool or "" }) end
    return noctalia.tr("ui.chat_event")
end

local function chat_event_key(event, index)
    return tostring(event.id or event.sequence or index)
end

local function chat_tool_output_card(event, index)
    local key = chat_event_key(event, index)
    local expanded = expanded_chat_output[key] == true
    local text = tostring(event.text or "")
    local _, lines = text:gsub("\n", "\n")
    return ui.column({
        key = "panel-chat-output-" .. key,
        gap = 4,
        paddingH = 12,
        paddingV = 8,
        radius = 10,
        fill = event.error == true and "error/0.10" or "surface_container_high",
    }, {
        ui.row({ gap = 4, align = "center" }, {
            ui.label({
                text = chat_event_label("tool_output", event.tool),
                color = event.error == true and "error" or "secondary",
                fontWeight = "bold",
                fontSize = 12,
                flexGrow = 1,
            }),
            ui.button({
                glyph = "copy",
                glyphSize = 13,
                variant = "ghost",
                controlSize = "sm",
                tooltip = noctalia.tr("ui.chat_copy_output"),
                onClick = function() copy_response(text) end,
            }),
            ui.button({
                glyph = expanded and "chevron-up" or "chevron-down",
                glyphSize = 13,
                variant = "ghost",
                controlSize = "sm",
                tooltip = noctalia.tr(expanded and "ui.chat_collapse_output" or "ui.chat_expand_output"),
                onClick = function()
                    expanded_chat_output[key] = not expanded
                    render()
                end,
            }),
        }),
        ui.label({
            text = text,
            color = Session.secondary_text(),
            maxWidth = 520,
            maxLines = expanded and math.max(4, lines + 1) or 4,
        }),
    })
end

local function chat_todo_update_card(event, index)
    local details = {}
    if Session.valid_progress(event.completed, event.total) then
        table.insert(details, ui.label({
            text = noctalia.tr("ui.todo_progress", { completed = event.completed, total = event.total }),
            color = "secondary",
            fontWeight = "bold",
        }))
    end
    if tostring(event.text or "") ~= "" then
        table.insert(details, ui.label({ text = tostring(event.text), maxWidth = 520, maxLines = 3 }))
    end
    if #details == 0 then table.insert(details, ui.label({ text = noctalia.tr("ui.done") })) end
    return ui.column({
        key = "panel-chat-todo-" .. chat_event_key(event, index),
        gap = 4,
        paddingH = 12,
        paddingV = 8,
        radius = 10,
        fill = event.complete == true and "primary/0.10" or "secondary/0.10",
    }, {
        ui.label({
            text = event.complete == true and noctalia.tr("ui.done") or noctalia.tr("ui.chat_event_todo_update"),
            color = "secondary",
            fontWeight = "bold",
            fontSize = 12,
        }),
        ui.column({ gap = 4 }, details),
    })
end

local function chat_session_exit_card(event, index)
    return ui.column({
        key = "panel-chat-exit-" .. chat_event_key(event, index),
        gap = 4,
        paddingH = 12,
        paddingV = 8,
        radius = 10,
        fill = "primary/0.10",
    }, {
        ui.label({ text = noctalia.tr("ui.done"), color = "primary", fontWeight = "bold", fontSize = 12 }),
        ui.label({ text = noctalia.tr("ui.chat_event_session_exit"), maxWidth = 520, maxLines = 2 }),
    })
end

local function chat_loading_view()
    return ui.column({
        flexGrow = 1,
        align = "center",
        justify = "center",
        gap = 12,
        padding = 16,
    }, {
        orb_image({
            path = ORB_DIR .. "/working-64-" .. tostring(frame) .. ".svg",
            width = 64,
            height = 64,
        }),
        ui.label({
            text = noctalia.tr("ui.chat_loading_conversation"),
            color = "secondary",
            fontWeight = "bold",
        }),
    })
end

local function chat_feed_event_card(event, index)
    local kind = tostring(event.kind or "event")
    local text = tostring(event.text or "")
    if kind == "user" or kind == "assistant" then
        return chat_message_card({ role = kind, text = text }, index)
    end
    if kind == "choice" then return chat_choice_event_card(event, index) end
    if kind == "tool_output" then return chat_tool_output_card(event, index) end
    if kind == "todo_update" then return chat_todo_update_card(event, index) end
    if kind == "session_exit" then return chat_session_exit_card(event, index) end
    local tool = type(event.tool) == "string" and event.tool or nil
    local label = chat_event_label(kind, tool)
    return ui.column({
        key = "panel-chat-event-" .. tostring(event.sequence or event.id or index),
        gap = 4,
        paddingH = 12,
        paddingV = 8,
        radius = 10,
        fill = kind == "tool_output" and "surface_container_high" or "secondary/0.10",
    }, {
        ui.label({ text = label, color = "secondary", fontWeight = "bold", fontSize = 12 }),
        ui.label({
            text = text,
            color = kind == "thinking" and Session.secondary_text() or nil,
            maxWidth = 520,
            maxLines = 3,
        }),
    })
end

local function chat_view()
    if chat_loading then return chat_loading_view() end
    if chat_picker_open or not chat_selected then return chat_picker() end
    local transcript = {}
    if #chat_events == 0 and #chat_messages == 0 then
        table.insert(transcript, ui.label({
            text = noctalia.tr("ui.chat_empty"),
            color = Session.secondary_text(),
            maxWidth = 520,
            maxLines = 3,
        }))
    elseif #chat_events > 0 then
        local first = math.max(1, #chat_events - chat_event_limit + 1)
        if first > 1 then
            table.insert(transcript, ui.button({
                text = noctalia.tr("ui.chat_show_earlier", { count = first - 1 }),
                variant = "ghost",
                onClick = function()
                    chat_event_limit = chat_event_limit + CHAT_RENDERED_EVENTS
                    render()
                end,
            }))
        end
        for index = first, #chat_events do
            table.insert(transcript, chat_feed_event_card(chat_events[index], index))
        end
    else
        for index, message in ipairs(chat_messages) do
            table.insert(transcript, chat_message_card(message, index))
        end
    end
    local item = monitored_chat_session()
    if chat_busy then
        table.insert(transcript, ui.row({
            gap = 8,
            align = "center",
            paddingH = 12,
            paddingV = 8,
            radius = 10,
            fill = "secondary/0.10",
        }, {
            orb_image({
                path = ORB_DIR .. "/" .. state_of(item) .. "-20-" .. tostring(chat_busy and frame or 0) .. ".svg",
                width = 16,
                height = 16,
            }),
            ui.label({ text = noctalia.tr("ui.chat_thinking"), color = "secondary" }),
        }))
    end
    if chat_fork then
        table.insert(transcript, ui.label({ text = noctalia.tr("ui.chat_fork_snapshot"), color = "secondary" }))
    end
    if chat_terminal_owns_session then
        table.insert(transcript, ui.label({
            text = noctalia.tr("ui.chat_terminal_active"),
            color = "secondary",
            maxWidth = 520,
        }))
    end
    local error_label = chat_error_label()
    if error_label ~= nil then table.insert(transcript, error_label) end
    local context = chat_context(item)
    local title = tostring(chat_session_title or noctalia.tr("ui.chat_session"))
    return ui.column({ flexGrow = 1, gap = 8, align = "stretch" }, {
        ui.row({
            align = "center",
            gap = 8,
            paddingH = 12,
            paddingV = 8,
            radius = 10,
            fill = "surface_container",
        }, {
            item ~= nil and orb_image({
                path = ORB_DIR .. "/" .. state_of(item) .. "-20-" .. tostring(chat_busy and frame or 0) .. ".svg",
                width = 24,
                height = 24,
            }) or ui.glyph({ name = "message-circle", size = 20, color = "secondary" }),
            ui.column({ gap = 4, flexGrow = 1 }, {
                ui.label({ text = title, fontWeight = "bold", maxLines = 1 }),
                ui.label({ text = context, color = Session.secondary_text(), fontSize = 12, maxLines = 1 }),
            }),
            item ~= nil and ui.label({ text = elapsed(item.duration), color = Session.secondary_text(), fontSize = 12 })
                or ui.label({ text = "" }),
            ui.button({
                text = noctalia.tr("ui.chat_cancel"),
                variant = "ghost",
                controlSize = "sm",
                enabled = chat_busy,
                onClick = cancel_chat,
            }),
            ui.button({
                text = noctalia.tr("ui.chat_open_terminal"),
                variant = "ghost",
                controlSize = "sm",
                enabled = not chat_busy,
                onClick = open_chat_terminal,
            }),
            ui.button({
                text = noctalia.tr("ui.chat_switch"),
                variant = "ghost",
                controlSize = "sm",
                enabled = not chat_busy,
                onClick = reset_chat,
            }),
        }),
        ui.scroll({
            align = "stretch",
            flexGrow = 1,
            gap = 8,
            padding = 4,
            stickToBottom = true,
            scrollToBottomRev = chat_scroll_revision,
        }, transcript),
        ui.row({ gap = 8, align = "center" }, {
            ui.input({
                key = "panel-chat-input-" .. tostring(chat_input_revision),
                flexGrow = 1,
                value = chat_draft,
                placeholder = noctalia.tr("ui.chat_placeholder"),
                enabled = chat_writable(),
                focus = true,
                onChange = function(value)
                    chat_draft = value
                    render()
                end,
                onSubmit = submit_chat,
            }),
            ui.button({
                text = noctalia.tr("ui.chat_send"),
                variant = "primary",
                controlSize = "md",
                enabled = chat_writable() and chat_draft:match("%S") ~= nil,
                onClick = function() submit_chat(chat_draft) end,
            }),
        }),
    })
end

local function show_sessions()
    panel_mode = "sessions"
    render()
end

local function show_chat(new_session)
    if panel_mode == "chat" and chat_picker_open == new_session then return end
    panel_mode = "chat"
    chat_picker_open = new_session
    load_chat(true)
    render()
end

render = function()
    local enabled = configured_bool("chat_enabled", true)
    local in_chat = enabled and panel_mode == "chat"
    local header = Session.header({
        title = "Agentik", panel = true, active = tonumber(sessions.active) or 0,
        in_chat = in_chat, busy = chat_busy, sessions = show_sessions,
        chat = enabled and function() show_chat(false) end,
        new = function() show_chat(true) end,
    })
    local content
    local scroll
    if in_chat then
        content = chat_view()
    else
        local rows
        rows, scroll = Session.body({
            orb = session_orb, redraw = render, busy = chat_busy,
            chat = enabled and open_session_chat,
        })
        content = scroll and ui.scroll({ key = "session-scroll", flexGrow = 1, gap = 8 }, rows)
            or ui.column({ key = "sessions", gap = 8 }, rows)
    end
    panel.setNeedsFrameTick(needs_panel_frame_tick())
    panel.render(ui.column({
        key = "panel-root", flexGrow = 1, gap = 12, minHeight = (in_chat or scroll) and 560 or 0,
    }, { header, content }))
end

function update()
    if not open then return end
    if panel_mode ~= "chat" then render() end
end

function onFrameTick(delta_ms)
    if not open or (not needs_panel_frame_tick() and not panel_stream_dirty) then
        panel_redraw_credit_ms = 0
        panel_stream_dirty = false
        panel.setNeedsFrameTick(false)
        return
    end
    local elapsed_ms = math.max(0, tonumber(delta_ms) or 0)
    if panel_mode == "chat" and advance_chat_stream_animation(elapsed_ms) then
        panel_stream_dirty = true
    end
    local redraw_interval_ms = panel_redraw_interval_ms()
    if panel_stream_dirty and not chat_stream_animating() then
        panel_redraw_credit_ms = redraw_interval_ms
    end
    panel_redraw_credit_ms = panel_redraw_credit_ms + elapsed_ms
    if panel_redraw_credit_ms < redraw_interval_ms then return end
    panel_redraw_credit_ms = panel_redraw_credit_ms - redraw_interval_ms
    local next_frame = frame_index()
    local animated = panel_stream_dirty
    panel_stream_dirty = false
    if next_frame == frame and not animated then return end
    frame = next_frame
    render()
end

function onOpen(context)
    open = true
    panel_stream_dirty = false
    panel_redraw_credit_ms = 0
    frame = frame_index()
    if not configured_bool("chat_enabled", true) then
        panel_mode = "sessions"
    elseif context == "chat" then
        panel_mode = "chat"
        chat_picker_open = false
    end
    panel.setWantsSecondTicks(true)
    if panel_mode == "chat" then load_chat(true) end
    render()
end

function onClose()
    panel_redraw_credit_ms = 0
    open = false
    panel.setWantsSecondTicks(false)
    panel.setNeedsFrameTick(false)
    panel_stream_dirty = false
end

function onCloseClicked()
    panel.close()
end

function onSettingsClicked()
    noctalia.openSettings()
end

noctalia.state.watch("sessions", function(value)
    sessions = value or { active = 0, sessions = {} }
    Session.refresh(sessions.sessions or {})
    if open then
        frame = frame_index()
        if panel_mode ~= "chat" or chat_selected then render() end
    end
end)

noctalia.state.watch("agentik_orbs", function(value)
    if type(value) ~= "table" then return end
    local fps = tonumber(value.fps)
    local frame_count = tonumber(value.frame_count)
    if value.ready ~= true
        or type(value.directory) ~= "string"
        or (fps ~= 30 and fps ~= 60)
        or frame_count ~= fps * 2
    then
        return
    end
    ORB_DIR = value.directory
    FRAME_RATE = fps
    FRAME_COUNT = frame_count
    ORBS_READY = true
    frame = frame_index()
    if open then render() end
end)
noctalia.state.watch("agentik_chat_status", function(result)
    if type(result) == "table" then apply_chat_status(result) end
end)
