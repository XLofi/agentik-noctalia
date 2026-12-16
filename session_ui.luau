-- The panel and desktop widget have separate VMs, so each keeps its own selection.
local M = {}
local sections = {}
local collapsed = {}
local expanded_id
local attention_count = 0
local item_count = 0
local attention_only = false
local visible_motion = false

function M.configured_bool(key, default)
    local value = noctalia.getConfig(key)
    if value == nil then return default end
    return value == true or value == "true"
end

local function secondary_text()
    return M.configured_bool("high_contrast", false) and "on_surface" or "on_surface_variant"
end
M.secondary_text = secondary_text

local state_labels = {
    working = "ui.state_working", searching = "ui.state_searching", solving = "ui.state_solving",
    listening = "ui.state_listening", connecting = "ui.state_connecting", weaving = "ui.state_weaving",
    composing = "ui.state_composing", breathing = "ui.state_breathing", shaping = "ui.state_shaping",
    done = "ui.status_completed",
}

function M.state_of(item)
    local state = item and item.state
    return state_labels[state] and state or "working"
end

function M.model_name(model)
    if model == nil or model == "" then return nil end
    return model:match("^[^/]*/(.+)$") or model
end

function M.elapsed(seconds)
    seconds = math.max(0, math.floor(tonumber(seconds) or 0))
    if seconds < 60 then return tostring(seconds) .. "s" end
    local minutes = math.floor(seconds / 60)
    if minutes < 60 then
        return tostring(minutes) .. "m" .. (seconds % 60 > 0 and " " .. tostring(seconds % 60) .. "s" or "")
    end
    local hours = math.floor(minutes / 60)
    if hours < 24 then
        return tostring(hours) .. "h" .. (minutes % 60 > 0 and " " .. tostring(minutes % 60) .. "m" or "")
    end
    return tostring(math.floor(hours / 24)) .. "d" .. (hours % 24 > 0 and " " .. tostring(hours % 24) .. "h" or "")
end

function M.copy_response(response)
    noctalia.runAsync({"wl-copy", response})
end

local function finished(item)
    return item.exited ~= nil or item.state == "done" or item.status == "completed"
        or item.status == "failed" or item.status == "cancelled"
end

local function needs_attention(item)
    return not finished(item) and (item.attention == "blocked" or item.attention == "waiting")
end

local function section_key(item, blocked_first)
    if finished(item) then return "recent" end
    if needs_attention(item) then
        if blocked_first and item.attention == "blocked" then return "blocked" end
        return "attention"
    end
    return item.quiet and "recent" or "working"
end

-- The collector already orders rows by duration (history by age). Group only
-- within a priority band so a project cannot bury another project's request.
function M.refresh(items)
    sections = {}
    attention_count = 0
    item_count = #items
    local blocked_first = noctalia.getConfig("sort_mode") == "attention"
    local groups = {}
    local found_expanded = false
    for _, item in ipairs(items) do
        local key = section_key(item, blocked_first)
        if key == "attention" or key == "blocked" then attention_count += 1 end
        if item.id == expanded_id then found_expanded = true end
        local section = sections[key]
        if not section then
            section = {}
            sections[key] = section
        end
        local project = item.project or "terminal"
        local group_key = key .. ":" .. (item.cwd or project)
        local group = groups[group_key]
        if not group then
            group = { key = group_key, project = project, items = {} }
            groups[group_key] = group
            table.insert(section, group)
        end
        table.insert(group.items, item)
    end
    if not found_expanded then expanded_id = nil end
    for key in pairs(collapsed) do
        if not groups[key] then collapsed[key] = nil end
    end
end

function M.animating()
    return visible_motion
end

local function status_label(item)
    if item.status == "failed" then return noctalia.tr("ui.status_failed") end
    if item.status == "cancelled" then return noctalia.tr("ui.status_cancelled") end
    if finished(item) then return noctalia.tr("ui.status_completed") end
    if item.attention == "blocked" then return noctalia.tr("ui.attention_blocked") end
    if item.attention == "waiting" then return noctalia.tr("ui.attention_waiting") end
    if item.quiet then return nil end
    return noctalia.tr("ui.status_running")
end

local function session_time(item)
    if item.exited ~= nil then return noctalia.tr("ui.exited_ago", { time = M.elapsed(item.exited) }) end
    if item.quiet then return noctalia.tr("ui.idle", { time = M.elapsed(item.idle) }) end
    return item.duration and M.elapsed(item.duration) or nil
end

local function valid_progress(completed, total)
    return type(total) == "number" and total > 0 and type(completed) == "number"
        and completed >= 0 and completed <= total
end
M.valid_progress = valid_progress

local function choices(item)
    if type(item.propositions) ~= "table" then return nil end
    local rows = {}
    for index, proposition in ipairs(item.propositions) do
        if type(proposition) == "table" and type(proposition.value) == "string" then
            local response = proposition.value
            local label = proposition.label or response
            table.insert(rows, ui.row({ key = "choice-" .. index, gap = 8, align = "center" }, {
                ui.button({
                    text = response, glyph = "copy", glyphSize = 14, controlSize = "sm",
                    variant = "outline", tooltip = noctalia.tr("ui.copy_choice", { choice = label }),
                    onClick = function() M.copy_response(response) end,
                }),
                ui.label({ text = label, maxLines = 3, flexGrow = 1, fontSize = 13 }),
            }))
        end
    end
    if #rows == 0 then return nil end
    table.insert(rows, ui.row({ align = "center", gap = 8 }, {
        ui.button({
            text = noctalia.tr("ui.custom_response"), glyph = "copy", glyphSize = 14,
            controlSize = "sm", variant = "ghost", tooltip = noctalia.tr("ui.copy_custom_response"),
            onClick = function() M.copy_response("Custom: ") end,
        }),
        ui.label({ text = noctalia.tr("ui.choice_help"), color = secondary_text(), fontSize = 12, flexGrow = 1 }),
    }))
    return ui.column({ gap = 4 }, rows)
end

local function session_row(item, grouped, options)
    local id = item.id
    local expanded = expanded_id == id
    local attention = needs_attention(item)
    local ended = finished(item)
    local state = M.state_of(item)
    local moving = not ended and not item.quiet and not attention and state ~= "breathing" and state ~= "listening"
    if moving then visible_motion = true end
    local accent = (item.status == "failed" or (attention and item.attention == "blocked")) and "error"
        or (attention and "primary" or options.secondary)
    local project = item.project or "terminal"
    local identity = (options.label == "model" and M.model_name(item.model))
        or (options.label == "agent" and item.agent) or project
    local activity = item.activity
    if activity == "" or activity == "Working" then activity = nil end
    local task = options.show_task and item.task
    local title = (task and task ~= "" and task) or activity or identity
    if grouped and title == project then title = item.agent or M.model_name(item.model) or noctalia.tr("ui.chat_session") end
    local meta = {}
    if identity ~= title and not (grouped and identity == project) then table.insert(meta, identity) end
    if not grouped and identity ~= project and project ~= title then table.insert(meta, project) end
    local harness = string.upper(item.harness or "omp")
    if harness ~= string.upper(title) and harness ~= string.upper(identity) then table.insert(meta, harness) end
    local details = { ui.label({ text = title, fontWeight = "bold", fontSize = 14, maxLines = expanded and 3 or 1 }) }
    local subtitle = {}
    if options.show_attention or ended then
        local status = status_label(item)
        if status and status ~= title then
            table.insert(subtitle, ui.label({ text = status, color = accent, fontSize = 12, maxLines = 1 }))
        end
    end
    if #meta > 0 then
        local prefix = #subtitle > 0 and "· " or ""
        table.insert(subtitle, ui.label({
            text = prefix .. table.concat(meta, " · "), color = options.secondary,
            maxLines = 1, fontSize = 12, flexGrow = 1,
        }))
    end
    if #subtitle > 0 then table.insert(details, ui.row({ gap = 4, align = "center" }, subtitle)) end
    local summary = {
        options.orb(state, moving),
        ui.column({ gap = 4, flexGrow = 1 }, details),
    }
    local time = session_time(item)
    if time then table.insert(summary, ui.label({ text = time, color = options.secondary, fontSize = 12, maxLines = 1 })) end
    local function toggle()
        expanded_id = if expanded then nil else id
        options.redraw()
    end
    if attention and options.chat then
        table.insert(summary, ui.button({
            text = noctalia.tr("ui.respond"), controlSize = "sm", variant = "primary",
            enabled = not options.busy, tooltip = noctalia.tr("ui.respond_help"),
            onClick = function() options.chat(id) end,
        }))
    end
    table.insert(summary, ui.button({
        glyph = expanded and "chevron-up" or "chevron-down", glyphSize = 16, controlSize = "sm",
        variant = "ghost", tooltip = noctalia.tr(expanded and "ui.hide_details" or "ui.show_details"),
        onClick = toggle,
    }))
    local children = { ui.row({ gap = 8, align = "center", onClick = toggle }, summary) }
    if options.show_task and not ended and valid_progress(item.todo_completed, item.todo_total) then
        table.insert(children, ui.row({ gap = 8, align = "center" }, {
            ui.progress({
                progress = item.todo_completed / item.todo_total, flexGrow = 1, height = 4,
                fill = "primary", track = "outline_variant", radius = 4,
            }),
            ui.label({
                text = tostring(item.todo_completed) .. "/" .. tostring(item.todo_total),
                fontSize = 12, color = options.secondary,
            }),
        }))
    end
    if attention then
        local proposals = choices(item)
        if proposals then table.insert(children, proposals) end
    end
    if expanded then
        local context = {}
        local model = M.model_name(item.model)
        if model and model ~= identity and model ~= title then table.insert(context, model) end
        if not ended and (state ~= "working" or not options.show_attention) then
            local intent = noctalia.tr(state_labels[state])
            if intent ~= title and intent ~= activity then table.insert(context, intent) end
        end
        if activity and activity ~= title and activity ~= identity then table.insert(context, activity) end
        if item.quiet or item.exited ~= nil then
            if item.duration then table.insert(context, noctalia.tr("ui.started_ago", { time = M.elapsed(item.duration) })) end
        elseif item.idle ~= nil and item.last_activity_at ~= nil then
            table.insert(context, noctalia.tr("ui.last_activity", { time = M.elapsed(item.idle) }))
        end
        if #context > 0 then
            table.insert(children, ui.label({ text = table.concat(context, " · "), maxLines = 3, fontSize = 13, color = options.secondary }))
        end
        local actions = {}
        if options.chat and not attention then
            table.insert(actions, ui.button({
                text = noctalia.tr("ui.chat_open"), glyph = "message-circle", glyphSize = 16,
                variant = "secondary", controlSize = "sm", enabled = not options.busy,
                onClick = function() options.chat(id) end,
            }))
        end
        if item.cwd then
            table.insert(actions, ui.button({
                glyph = "folder-open", glyphSize = 16, text = noctalia.tr("ui.open_project"),
                variant = "ghost", controlSize = "sm", enabled = true, tooltip = item.cwd,
                onClick = function() noctalia.runAsync({"xdg-open", item.cwd}) end,
            }))
        end
        if #actions > 0 then table.insert(children, ui.row({ gap = 8 }, actions)) end
    end
    local fill = options.contrast and "surface_container_highest" or "surface_container"
    if attention then fill = accent .. (options.contrast and "/0.20" or "/0.10") end
    return ui.column({
        key = "session-" .. id, gap = 4, paddingH = 12, paddingV = 8, radius = 12, fill = fill,
        border = options.contrast and (attention and accent or "on_surface") or nil, borderWidth = 1,
    }, children)
end

local function group_header(group, redraw)
    local closed = collapsed[group.key] == true
    return ui.button({
        key = "project-" .. group.key, glyph = closed and "chevron-right" or "chevron-down", glyphSize = 16,
        text = group.project .. " · " .. #group.items, contentAlign = "start", variant = "ghost", controlSize = "sm",
        tooltip = noctalia.tr(closed and "ui.expand_group" or "ui.collapse_group", { project = group.project }),
        onClick = function()
            collapsed[group.key] = not closed
            redraw()
        end,
    })
end

function M.body(options)
    local rows = {}
    local cards = 0
    visible_motion = false
    options.label = noctalia.getConfig("display_label")
    options.show_task = M.configured_bool("show_task", true)
    options.show_attention = M.configured_bool("show_attention", true)
    options.contrast = M.configured_bool("high_contrast", false)
    options.secondary = secondary_text()
    local filtered = attention_only or M.configured_bool("filter_attention", false)
    local multiple = not filtered and ((sections.working and sections.recent)
        or (attention_count > 0 and (sections.working or sections.recent)))
    for _, key in ipairs({ "blocked", "attention", "working", "recent" }) do
        local section = sections[key]
        if section and (not filtered or key == "attention" or key == "blocked") then
            if multiple and options.show_attention and not (key == "attention" and sections.blocked) then
                local label = key == "working" and noctalia.tr("ui.in_progress")
                    or key == "recent" and noctalia.tr("ui.recent") or noctalia.tr("ui.attention_required")
                table.insert(rows, ui.label({ text = label, fontSize = 13, fontWeight = "bold", color = options.secondary }))
            end
            for _, group in ipairs(section) do
                local grouped = #group.items > 1
                if grouped then table.insert(rows, group_header(group, options.redraw)) end
                if not grouped or not collapsed[group.key] then
                    for _, item in ipairs(group.items) do
                        table.insert(rows, session_row(item, grouped, options))
                        cards += 1
                        if expanded_id == item.id then cards += 1 end
                        if needs_attention(item) and item.propositions then
                            cards += math.ceil(#item.propositions / 2)
                        end
                    end
                end
            end
        end
    end
    if #rows == 0 then
        table.insert(rows, ui.column({ padding = 16, align = "center" }, {
            ui.label({
                text = item_count == 0 and noctalia.tr("ui.no_sessions") or noctalia.tr("ui.no_attention_sessions"),
                color = options.secondary,
            }),
        }))
    end
    -- A retained scroll viewport measures its previous height on Noctalia 5.4.
    -- Short lists need an intrinsic column so the panel can shrink again.
    return rows, cards > 5 or #rows > 8
end

function M.header(options)
    local heading = {
        ui.glyph({ name = "sparkles", size = 20, color = "primary" }),
        ui.label({ text = options.title, fontSize = 16, fontWeight = "bold" }),
        ui.label({
            text = noctalia.trp("ui.active_agents", options.active), color = secondary_text(),
            fontSize = 12, maxLines = 1, flexGrow = 1,
        }),
    }
    if options.chat then
        table.insert(heading, ui.button({
            key = "new-session", text = noctalia.tr("ui.chat_new"), glyph = "plus", glyphSize = 16,
            variant = "primary", controlSize = "sm", enabled = not options.busy, onClick = options.new,
        }))
    end
    if options.panel then
        table.insert(heading, ui.button({
            key = "panel-settings", glyph = "settings", variant = "ghost", controlSize = "sm",
            tooltip = noctalia.tr("ui.settings"), onClick = "onSettingsClicked",
        }))
        table.insert(heading, ui.button({
            key = "panel-close", glyph = "x", variant = "ghost", controlSize = "sm",
            tooltip = noctalia.tr("ui.close"), onClick = "onCloseClicked",
        }))
    end
    local locked = M.configured_bool("filter_attention", false)
    local filtered = attention_only or locked
    local tabs = {}
    if not locked then
        table.insert(tabs, ui.button({
            key = "panel-tab-sessions", glyph = "list", glyphSize = 16, text = noctalia.tr("ui.sessions"),
            controlSize = "sm", variant = "ghost", selected = not options.in_chat and not filtered,
            onClick = function()
                attention_only = false
                options.sessions()
            end,
        }))
    end
    if options.chat then
        table.insert(tabs, ui.button({
            key = "panel-tab-chat", glyph = "message-circle", glyphSize = 16, text = noctalia.tr("ui.chat_open"),
            controlSize = "sm", variant = "ghost", selected = options.in_chat, onClick = options.chat,
        }))
    end
    table.insert(tabs, ui.button({
        key = "panel-attention-inbox", glyph = "alert-circle", glyphSize = 16,
        text = noctalia.tr("ui.attention_inbox") .. " · " .. attention_count,
        controlSize = "sm", variant = "ghost", selected = not options.in_chat and filtered,
        onClick = function()
            attention_only = not locked and (options.in_chat or not attention_only)
            options.sessions()
        end,
    }))
    return ui.column({ gap = 8 }, {
        ui.row({ align = "center", gap = 8 }, heading),
        ui.row({ align = "center", gap = 4 }, tabs),
    })
end

return M
