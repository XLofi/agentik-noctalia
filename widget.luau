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
local function configured_bool(key, default)
    local value = noctalia.getConfig(key)
    if value == nil then return default end
    return value == true or value == "true"
end
local view = {}
local attention_initialized = false
local attention_by_session = {} -- id -> attention for sessions currently listed
local last_attention = {}       -- id -> last attention seen; survives drop-out
local last_seen_at = {}         -- id -> nowMs() of last sighting (TTL pruning)
local COOLDOWN_KEY = "agentik.notify_until"
local REAPPEAR_WINDOW_MS = 10 * 60 * 1000
local function cooldown_until()
    return tonumber(noctalia.state.get(COOLDOWN_KEY)) or 0
end
local valid_states = {
    working = true, searching = true, solving = true, listening = true, connecting = true,
    weaving = true, composing = true, breathing = true, shaping = true, done = true,
}

local function state_label(state)
    if state == "searching" then return noctalia.tr("ui.state_searching") end
    if state == "solving" then return noctalia.tr("ui.state_solving") end
    if state == "listening" then return noctalia.tr("ui.state_listening") end
    if state == "connecting" then return noctalia.tr("ui.state_connecting") end
    if state == "weaving" then return noctalia.tr("ui.state_weaving") end
    if state == "composing" then return noctalia.tr("ui.state_composing") end
    if state == "breathing" then return noctalia.tr("ui.state_breathing") end
    if state == "shaping" then return noctalia.tr("ui.state_shaping") end
    if state == "done" then return noctalia.tr("ui.state_done") end
    return noctalia.tr("ui.state_working")
end

local function elapsed(seconds)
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

local function orb_path(state, attention, index)
    if attention == "blocked" or attention == "waiting" then
        return ORB_DIR .. "/" .. state .. "-" .. attention .. "-20-" .. tostring(index) .. ".svg"
    end
    return ORB_DIR .. "/" .. state .. "-20-" .. tostring(index) .. ".svg"
end


local function attention_of(item)
    local attention = item and item.attention
    if attention == "waiting" or attention == "blocked" then return attention end
    return "active"
end

local function notify_attention_transitions(value)
    local current = {}
    local transitions = {}
    local now = noctalia.nowMs()
    for _, item in ipairs(value.sessions or {}) do
        local id = tostring(item.id or "")
        if id ~= "" and item.exited == nil then
            local attention = attention_of(item)
            local previous = attention_by_session[id]
            local last = last_attention[id]
            current[id] = attention
            last_attention[id] = attention
            last_seen_at[id] = now
            if attention_initialized and attention ~= "active" then
                if (previous ~= nil and previous ~= attention) or (previous == nil and last ~= nil) then
                    -- ordinary transition, or a session that dropped out and
                    -- reappeared still needing attention
                    table.insert(transitions, item)
                end
            end
        end
    end
    attention_by_session = current
    for id, seen_at in pairs(last_seen_at) do
        if now - seen_at > REAPPEAR_WINDOW_MS then
            last_attention[id] = nil
            last_seen_at[id] = nil
        end
    end

    local cooldown_seconds = tonumber(noctalia.getConfig("notification_cooldown_seconds")) or 300
    if attention_initialized
        and configured_bool("notify_attention", false)
        and now >= cooldown_until()
        and #transitions > 0
    then
        local count = #transitions
        local title
        if count == 1 then
            title = attention_of(transitions[1]) == "blocked"
                and noctalia.tr("ui.toast_blocked")
                or noctalia.tr("ui.toast_waiting")
        else
            title = noctalia.trp("ui.toast_attention", count)
        end
        local body
        if configured_bool("notification_privacy", false) then
            local blocked = 0
            local waiting = 0
            for _, item in ipairs(transitions) do
                if attention_of(item) == "blocked" then
                    blocked = blocked + 1
                else
                    waiting = waiting + 1
                end
            end
            local parts = {}
            if blocked > 0 then table.insert(parts, noctalia.trp("ui.blocked_count", blocked)) end
            if waiting > 0 then table.insert(parts, noctalia.trp("ui.waiting_count", waiting)) end
            body = table.concat(parts, ", ")
        else
            local parts = {}
            for i = 1, math.min(count, 3) do
                local item = transitions[i]
                table.insert(parts, tostring(item.project or "terminal")
                    .. ": " .. tostring(item.task or item.activity or noctalia.tr("ui.attention_required")))
            end
            body = table.concat(parts, ", ")
            if count > 3 then body = body .. noctalia.trp("ui.more", count - 3) end
        end
        noctalia.notify(title, body)
        local cooldown_ms = math.max(30, math.min(3600, cooldown_seconds)) * 1000
        noctalia.state.set(COOLDOWN_KEY, now + cooldown_ms)
    end
    attention_initialized = true
end

local priority = { blocked = 6, waiting = 5, working = 4, paused = 3, done = 2, quiet = 1 }

local function phase_of(item)
    if item.exited ~= nil or item.state == "done"
        or item.status == "completed" or item.status == "failed" or item.status == "cancelled" then
        return "done"
    end
    if item.quiet then return "quiet" end
    local attention = attention_of(item)
    if attention == "blocked" or item.status == "blocked" then return "blocked" end
    if attention == "waiting" or item.status == "waiting" or item.state == "listening" then return "waiting" end
    return item.state == "breathing" and "paused" or "working"
end

-- A pending choice wins a tie, then keep the same session even if the monitor reorders it.
local function select_session(sessions)
    local selected, phase, choice
    local best = 0
    for _, item in ipairs(sessions) do
        local candidate = phase_of(item)
        local prompt = (candidate == "blocked" or candidate == "waiting")
            and type(item.propositions) == "table" and #item.propositions > 0
        local rank = priority[candidate] + (prompt and 0.5 or 0)
        if rank > best or (rank == best and item.id ~= nil and item.id == view.id) then
            selected, phase, choice, best = item, candidate, prompt, rank
        end
    end
    return selected, phase, choice
end

local function progress_of(item, phase)
    if not item or phase == "done" or phase == "quiet" or item.todo_active ~= true then return nil end
    local completed, total = tonumber(item.todo_completed), tonumber(item.todo_total)
    if not completed or not total or completed < 0 or completed >= total then return nil end
    return completed / total, noctalia.tr("ui.todo_progress", { completed = completed, total = total })
end

local function status_label(phase, choice, show_attention)
    if show_attention and phase == "blocked" then return noctalia.tr("ui.attention_blocked") end
    if choice then return noctalia.tr("ui.choice_needed") end
    if show_attention and phase == "waiting" then return noctalia.tr("ui.attention_waiting") end
    if phase == "working" then return noctalia.tr("ui.state_working") end
    if phase == "paused" then return noctalia.tr("ui.state_breathing") end
    return nil
end

local function tooltip(active, item, phase, state, status, choice, progress)
    local text = noctalia.trp("ui.active_agents", active)
    if not item then return text end
    if status then text = text .. " · " .. status end
    if choice and phase == "blocked" and status ~= noctalia.tr("ui.choice_needed") then
        text = text .. " · " .. noctalia.tr("ui.choice_needed")
    end
    if phase == "quiet" then
        text = text .. " · " .. noctalia.tr("ui.idle", { time = elapsed(item.idle) })
    elseif phase == "done" then
        local result = item.status == "failed" and noctalia.tr("ui.status_failed")
            or item.status == "cancelled" and noctalia.tr("ui.status_cancelled") or noctalia.tr("ui.done")
        text = text .. " · " .. result
    end
    if progress then text = text .. " · " .. progress end
    if configured_bool("notification_privacy", false) then return text end

    local details = {}
    if item.project and item.project ~= "" then table.insert(details, item.project) end
    if item.model and item.model ~= "" then table.insert(details, (item.model:gsub("^[^/]+/", ""))) end
    if #details > 0 then text = text .. "\n" .. table.concat(details, " · ") end
    if configured_bool("show_task", true) and phase ~= "quiet" and phase ~= "done" then
        local activity = item.activity or item.task
        local intent = state_label(state)
        if phase == "working" and intent ~= status and intent ~= activity then text = text .. "\n" .. intent end
        if activity and activity ~= "" and activity ~= status then text = text .. "\n" .. activity end
    end
    return text
end

local TRANSITION_MS = 200
local PROGRESS_FRAMES = 8 * 30 -- The generated pack has 30 substeps per eighth.
local function ease(now, start)
    if not start then return 1 end
    local t = math.clamp((now - start) / TRANSITION_MS, 0, 1)
    return t * t * (3 - 2 * t)
end

local function displayed_progress(now)
    if not view.from then return view.progress end
    return view.from + (view.progress - view.from) * ease(now, view.progress_at)
end

local function render(now)
    local children = {}
    if view.state and ORBS_READY then
        local frame = view.animate and math.floor(now * FRAME_RATE / 1000) % FRAME_COUNT or 0
        table.insert(children, ui.image({
            path = orb_path(view.state, view.attention, frame), width = 20, height = 20,
            opacity = view.quiet and 0.55 or 0.65 + 0.35 * ease(now, view.changed_at),
        }))
    else
        table.insert(children, ui.glyph({ name = "sparkles", size = 18, color = view.state and "primary" or "secondary" }))
    end
    if view.count then table.insert(children, view.count) end
    if view.label then table.insert(children, view.label) end
    if view.progress and ORBS_READY then
        local frame = math.floor(displayed_progress(now) * PROGRESS_FRAMES + 0.5)
        table.insert(children, ui.image({
            path = ORB_DIR .. "/progress-transition-" .. tostring(frame) .. ".svg",
            width = 20, height = 20,
        }))
    end
    local container = view.compact and ui.column or ui.row
    barWidget.render(container({ gap = 4, align = "center" }, children))
end

-- Session selection, translations and tooltip contents only change on monitor updates.
local function refresh(sessions)
    local active = tonumber(sessions.active) or 0
    local item, phase, choice = select_session(sessions.sessions or {})
    local state = phase == "done" and "done" or item and (valid_states[item.state] and item.state or "working")
    local show_attention = configured_bool("show_attention", true)
    local show_intent = configured_bool("show_intent", true)
    local status = status_label(phase, choice, show_attention)
    local progress, progress_text = progress_of(item, phase)
    barWidget.setTooltip(tooltip(active, item, phase, state, status, choice, progress_text))

    local now = noctalia.nowMs()
    local next_view = {
        id = item and item.id,
        state = state,
        quiet = phase == "quiet",
        attention = show_attention and phase or "active",
        compact = barWidget.isVertical(),
        progress = show_intent and progress or nil,
        animate = ORBS_READY and active > 0 and phase == "working" and not configured_bool("reduce_motion", false),
    }
    if next_view.animate then
        if view.state ~= state or not view.animate then
            next_view.changed_at = now
        else
            next_view.changed_at = view.changed_at
        end
        if view.id == next_view.id and view.progress and next_view.progress then
            if view.progress ~= next_view.progress then
                next_view.from, next_view.progress_at = displayed_progress(now), now
            elseif view.progress_at and now - view.progress_at < TRANSITION_MS then
                next_view.from, next_view.progress_at = view.from, view.progress_at
            end
        end
    end
    if not next_view.compact then
        if configured_bool("show_count", true) then
            next_view.count = ui.label({
                key = "active-count", text = tostring(active), fontWeight = "bold",
                color = active > 0 and "primary" or "secondary",
            })
        end
        if status and (show_intent or choice) then
            next_view.label = ui.label({
                key = "current-state", text = status, maxLines = 1, maxWidth = 96,
                color = phase == "blocked" and "error" or phase == "waiting" and "secondary" or nil,
            })
        end
    end
    view = next_view
    render(now)
    noctalia.setUpdateInterval(view.animate and math.floor(1000 / FRAME_RATE) or 1000)
end

function update()
    if view.animate then render(noctalia.nowMs()) end
end

local sessions = noctalia.state.get("sessions") or {}
noctalia.state.watch("sessions", function(value)
    sessions = value or {}
    notify_attention_transitions(sessions)
    refresh(sessions)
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
    refresh(sessions)
end)

refresh(sessions)
notify_attention_transitions(sessions)

function onClick()
    noctalia.togglePanel("notfinaldev/agentik:session-panel")
end
