local Orb = require("./orb.luau")
local Session = require("./session_ui.luau")
local configured_bool = Session.configured_bool
local FRAME_RATE = 60
local sessions = noctalia.state.get("sessions") or { active = 0, sessions = {} }
local pinned_session = noctalia.state.get("agentik.pinned_session")
local pinned_item = nil
local blocked_count, waiting_count = 0, 0
local monitor_health = noctalia.state.get("agentik.monitor_health") or { status = "pending" }
local attention_initialized = false
local attention_by_session = {} -- id -> attention for sessions currently listed
local last_attention = {}       -- id -> last attention seen; survives drop-out
local last_seen_at = {}         -- id -> nowMs() of last sighting (TTL pruning)
local COOLDOWN_KEY = "agentik.notify_until"
local REAPPEAR_WINDOW_MS = 10 * 60 * 1000
local ATTENTION_EXPANSION_MS = 8000
local attention_expansion_item = nil
local attention_expansion_until = 0
local ATTENTION_TRANSITION_MS = 180
local expansion_from, expansion_to = 0, 0
local expansion_started_at = 0
local expansion_display_item = nil
local COMPLETION_MOMENT_MS = 3000
local completion_initialized = false
local completion_by_session = {}
local completion_until = 0
local function cooldown_until()
    return tonumber(noctalia.state.get(COOLDOWN_KEY)) or 0
end

local function phase_of(item)
    if item.exited ~= nil or item.state == "done" or item.status == "completed"
        or item.status == "failed" or item.status == "cancelled" then return "done" end
    if item.quiet then return "quiet" end
    if item.attention == "blocked" or item.status == "blocked" then return "blocked" end
    if item.attention == "waiting" or item.status == "waiting" or item.state == "listening" then
        return "waiting"
    end
    return item.state == "breathing" and "paused" or "working"
end

local function attention_of(item)
    local phase = item and phase_of(item)
    if phase == "waiting" or phase == "blocked" then return phase end
    return "active"
end

local function choice_needed(item)
    return type(item.propositions) == "table" and #item.propositions > 0
        and attention_of(item) ~= "active"
end

local priority = { blocked = 6, waiting = 5, working = 4, paused = 3, done = 2, quiet = 1 }
local function rank(item)
    return priority[phase_of(item)] + (choice_needed(item) and 0.5 or 0)
end

local STATE_HOLD_MS = 3000
local STATE_FADE_MS = 200
local candidates = {}
local rotation_index, rotation_started_at = 1, 0
local fallback_item = nil

local PROGRESS_TRANSITION_MS = 300
local PROGRESS_FADE_MS = 200
local progress_from = nil
local progress_to = nil
local progress_transition_at = 0
local progress_fade_in_at = nil
local progress_fade_out_at = nil

local function agent_identity(item)
    return tostring(item.id or item.cwd or item.project or "")
end

-- The opt-in ordinal is relative to all active identities, not the smaller
-- rotation group. Only calculate it when the displayed session changes.
local function active_ordinal(item)
    if not item or item.exited ~= nil or item.quiet then return nil end
    local id = agent_identity(item)
    local ordinal = 1
    for _, other in ipairs(sessions.sessions) do
        if other.exited == nil and not other.quiet and agent_identity(other) < id then ordinal += 1 end
    end
    return ordinal
end

local function progress_of(item, phase)
    if not item or phase == "done" or phase == "quiet" or item.todo_active ~= true then return nil end
    local completed, total = tonumber(item.todo_completed), tonumber(item.todo_total)
    if not Session.valid_progress(completed, total) then return nil end
    return completed / total
end

local function clamp(value, low, high)
    return math.max(low, math.min(high, value))
end

local function smoothstep(value)
    value = clamp(value, 0, 1)
    return value * value * (3 - 2 * value)
end

local function current_item(now, hold, reduced)
    if pinned_item then return pinned_item, 1 end
    if #candidates == 0 then return fallback_item, 1 end
    local item = candidates[rotation_index]
    if #candidates == 1 or reduced then
        rotation_started_at = now
        return item, 1
    end
    local elapsed = now - rotation_started_at
    if elapsed < hold then return item, 1, hold - elapsed end
    local next_index = rotation_index % #candidates + 1
    local fade = (elapsed - hold) / STATE_FADE_MS
    if fade < 1 then return item, 1 - smoothstep(fade), 0 end
    if fade < 2 then return candidates[next_index], smoothstep(fade - 1), 0 end
    rotation_index, rotation_started_at = next_index, now
    return candidates[next_index], 1, hold
end

local function displayed_progress(now)
    if progress_from == nil or progress_to == nil then return nil end
    local elapsed = now - progress_transition_at
    if elapsed >= PROGRESS_TRANSITION_MS then return progress_to end
    return progress_from + (progress_to - progress_from) * smoothstep(elapsed / PROGRESS_TRANSITION_MS)
end

local progress_id = nil
local function sync_progress(requested, item, now, reduced)
    local id = item and agent_identity(item)
    -- Only interpolate changes to the same list, never across a rotation or pin.
    if id and id ~= progress_id then
        progress_id = id
        progress_from, progress_to = nil, nil
        progress_fade_in_at, progress_fade_out_at = nil, nil
    end
    if reduced then
        progress_from = requested
        progress_to = requested
        progress_transition_at = now - PROGRESS_TRANSITION_MS
        progress_fade_in_at = now - PROGRESS_FADE_MS
        progress_fade_out_at = nil
        return requested, requested ~= nil and 1 or 0
    end
    if requested ~= nil then
        if progress_to == nil or progress_fade_out_at ~= nil then
            progress_from = requested
            progress_to = requested
            progress_transition_at = now
            progress_fade_in_at = now
            progress_fade_out_at = nil
        elseif requested ~= progress_to then
            progress_from = displayed_progress(now)
            progress_to = requested
            progress_transition_at = now
        end
    elseif progress_to ~= nil then
        if progress_fade_out_at == nil then
            local current = displayed_progress(now)
            progress_from = current
            progress_to = current
            progress_transition_at = now
            progress_fade_out_at = now
        elseif now - progress_fade_out_at >= PROGRESS_FADE_MS then
            progress_from = nil
            progress_to = nil
            progress_fade_in_at = nil
            progress_fade_out_at = nil
            return nil, 0
        end
    end

    local opacity
    if progress_to == nil then
        opacity = 0
    elseif progress_fade_out_at ~= nil then
        opacity = 1 - clamp((now - progress_fade_out_at) / PROGRESS_FADE_MS, 0, 1)
    else
        opacity = clamp((now - progress_fade_in_at) / PROGRESS_FADE_MS, 0, 1)
    end
    return displayed_progress(now), opacity
end

local function progress_is_animating(now)
    if progress_to == nil then return false end
    return now - progress_transition_at < PROGRESS_TRANSITION_MS
        or (progress_fade_in_at ~= nil and now - progress_fade_in_at < PROGRESS_FADE_MS)
        or (progress_fade_out_at ~= nil and now - progress_fade_out_at < PROGRESS_FADE_MS)
end


local function status_label(item, phase, show_attention)
    if phase == "blocked" or phase == "waiting" then
        return show_attention and noctalia.tr("ui.attention_" .. phase) or nil
    end
    if phase == "quiet" then return noctalia.tr("ui.idle", { time = Session.elapsed(item.idle) }) end
    if phase == "done" then
        if item.status == "failed" then return noctalia.tr("ui.status_failed") end
        if item.status == "cancelled" then return noctalia.tr("ui.status_cancelled") end
        return noctalia.tr("ui.done")
    end
    if phase == "paused" then return noctalia.tr("ui.state_breathing") end
    if phase == "working" then return noctalia.tr("ui.state_working") end
    return nil
end

local function pill_tone(item, state)
    local attention = attention_of(item)
    if attention == "blocked" then return "error" end
    if attention == "waiting" then return "secondary" end
    if state == "searching" or state == "connecting" then return "secondary" end
    if state == "breathing" then return "on_surface_variant" end
    return "primary"
end

local function subagent_count(item)
    return item and type(item.subagents) == "table" and #item.subagents or 0
end

local function session_orb(props, item, animated, show_attention)
    local orb = ui.column({ width = 20, height = 20, align = "center", justify = "center" }, {
        Orb.render(props),
    })
    local count = subagent_count(item)
    if count == 0 then return orb end
    local dots = {}
    for index = 1, math.min(3, count) do
        local child = type(item.subagents[index]) == "table" and item.subagents[index] or {}
        local attention_item = show_attention and child or nil
        local pulse = animated and 0.08 * math.sin(props.time * 2 * math.pi / 3 + (index - 1) * 0.9) or 0
        table.insert(dots, ui.box({
            key = "subagent-" .. tostring(child.id or index),
            width = 3, height = 3, radius = 1.5,
            fill = pill_tone(attention_item, child.state),
            opacity = 0.64 + pulse,
        }))
    end
    -- Overlay a bounded bottom-edge cluster; neither bar orientation grows.
    return ui.column({ key = "session-orb", width = 20, height = 20, gap = -20 }, {
        orb,
        ui.column({ key = "subagents", width = 20, height = 20,
            align = "center", justify = "end", opacity = props.opacity or 1 }, {
            ui.row({ gap = 2, align = "center" }, dots),
        }),
    })
end

local function attention_expansion_active()
    return attention_expansion_item ~= nil and noctalia.nowMs() < attention_expansion_until
end

local function monitor_status()
    if monitor_health.status == "error" then return "error" end
    local last_success = tonumber(monitor_health.last_success_ms)
    if last_success ~= nil
        and noctalia.nowMs() - last_success > (tonumber(monitor_health.stale_after_ms) or 15000)
    then
        return "stale"
    end
    return last_success ~= nil and "ok" or "pending"
end

local function by_identity(a, b)
    return agent_identity(a) < agent_identity(b)
end

-- Rebuild the rotation only on snapshots, not for each native orb frame.
-- Within the highest priority group, follow the same ID through monitor reorders.
local function refresh_session_summary()
    local previous = candidates[rotation_index]
    local best = 0
    table.clear(candidates)
    blocked_count, waiting_count = 0, 0
    pinned_item, fallback_item = nil, nil
    for _, item in ipairs(sessions.sessions or {}) do
        if item.exited == nil then
            if pinned_session and item.id == pinned_session then pinned_item = item end
            local attention = attention_of(item)
            if attention == "blocked" then blocked_count += 1 end
            if attention == "waiting" then waiting_count += 1 end
            local score = rank(item)
            if score > best then
                table.clear(candidates)
                best = score
            end
            if score == best and (not item.quiet or #candidates == 0) then table.insert(candidates, item) end
        elseif not fallback_item then
            fallback_item = item
        end
    end
    if #candidates > 1 then table.sort(candidates, by_identity) end
    local index = nil
    if previous then
        local id = agent_identity(previous)
        for i, item in ipairs(candidates) do
            if agent_identity(item) == id then index = i; break end
        end
    end
    if not index or #candidates == 1 then rotation_started_at = noctalia.nowMs() end
    rotation_index = index or 1
    if pinned_session ~= nil and pinned_item == nil and monitor_status() == "ok" then
        pinned_session = nil
        noctalia.state.set("agentik.pinned_session", nil)
    end
end

local function expansion_value(now)
    local fraction = smoothstep((now - expansion_started_at) / ATTENTION_TRANSITION_MS)
    return expansion_from + (expansion_to - expansion_from) * fraction
end

local function sync_expansion(requested, now, immediate)
    local target = requested and 1 or 0
    if requested then expansion_display_item = attention_expansion_item end
    if immediate then
        expansion_from, expansion_to = target, target
        expansion_started_at = now - ATTENTION_TRANSITION_MS
    elseif target ~= expansion_to then
        expansion_from = expansion_value(now)
        expansion_to = target
        expansion_started_at = now
    end
    local value = expansion_value(now)
    if target == 0 and value <= 0 then expansion_display_item = nil end
    return value
end

local function expansion_is_animating(now)
    return expansion_from ~= expansion_to and now - expansion_started_at < ATTENTION_TRANSITION_MS
end

local function observe_completions(value)
    local current = {}
    local now = noctalia.nowMs()
    for _, item in ipairs(value.sessions or {}) do
        local id = tostring(item.id or "")
        if id ~= "" then
            local completed = item.status == "completed"
                or (item.exited ~= nil and item.status ~= "failed" and item.status ~= "cancelled")
            current[id] = completed
            if completion_initialized and completed and completion_by_session[id] == false then
                completion_until = now + COMPLETION_MOMENT_MS
            end
        end
    end
    completion_by_session = current
    completion_initialized = true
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
    if attention_expansion_item ~= nil then
        local expanded_id = tostring(attention_expansion_item.id or "")
        if current[expanded_id] == nil or current[expanded_id] == "active" then
            attention_expansion_item = nil
        else
            for _, item in ipairs(value.sessions or {}) do
                if tostring(item.id or "") == expanded_id then
                    attention_expansion_item = item
                    break
                end
            end
        end
    end
    for id, seen_at in pairs(last_seen_at) do
        if now - seen_at > REAPPEAR_WINDOW_MS then
            last_attention[id] = nil
            last_seen_at[id] = nil
        end
    end

    if #transitions > 0 then
        local selected = transitions[1]
        for _, item in ipairs(transitions) do
            if item.id == pinned_session then selected = item; break end
            if rank(item) > rank(selected) then selected = item end
        end
        attention_expansion_item = selected
        attention_expansion_until = now + ATTENTION_EXPANSION_MS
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

local function tooltip(active, item, phase, status, progress, choice, show_attention, private, show_task, health, now)
    local text = noctalia.trp("ui.active_agents", active)
    if status then text ..= " · " .. status end
    if choice then text ..= " · " .. noctalia.tr("ui.choice_needed") end
    if progress ~= nil then
        text ..= " · " .. noctalia.tr("ui.todo_progress", { completed = item.todo_completed, total = item.todo_total })
    end
    if pinned_item then text ..= " · " .. noctalia.tr("ui.pinned_session") end
    if show_attention then
        if blocked_count > 0 then text ..= " · " .. noctalia.trp("ui.blocked_count", blocked_count) end
        if waiting_count > 0 then text ..= " · " .. noctalia.trp("ui.waiting_count", waiting_count) end
    end
    local count = subagent_count(item)
    if count > 0 then text ..= " · " .. noctalia.trp("ui.live_subagents", count) end
    if health ~= "ok" then
        local warning = noctalia.tr("ui.monitor_" .. health)
        local last_success = tonumber(monitor_health.last_success_ms)
        if last_success then
            warning ..= " · " .. noctalia.tr("ui.monitor_last_success", {
                time = Session.elapsed((now - last_success) / 1000),
            })
        end
        if not private and type(monitor_health.error) == "string" then warning ..= " · " .. monitor_health.error end
        text = warning .. "\n" .. text
    end
    if private or not item then return text end
    local details = {}
    if item.project and item.project ~= "" then table.insert(details, item.project) end
    local model = Session.model_name(item.model)
    if model then table.insert(details, model) end
    if #details > 0 then text ..= "\n" .. table.concat(details, " · ") end
    if show_task and phase ~= "done" and phase ~= "quiet" then
        local activity = item.activity
        if not activity or activity == "" then activity = item.task end
        local intent = noctalia.tr("ui.state_" .. Session.state_of(item))
        if phase == "working" and intent ~= status and intent ~= activity then text ..= "\n" .. intent end
        if activity and activity ~= "" and activity ~= status then text ..= "\n" .. activity end
    end
    return text
end

local tooltip_item, tooltip_health, tooltip_second, tooltip_options, tooltip_status, ordinal
local interval
local function render()
    local now = noctalia.nowMs()
    local active = tonumber(sessions.active) or 0
    local show_count = configured_bool("show_count", true)
    local show_intent = configured_bool("show_intent", true)
    local show_attention = configured_bool("show_attention", true)
    local show_task = configured_bool("show_task", true)
    local private = configured_bool("notification_privacy", false)
    local presentation = configured_bool("presentation_mode", false)
    local reduced = configured_bool("reduce_motion", false)
    local compact = barWidget.isVertical()
    local show_ordinal = show_count and not compact and configured_bool("show_ordinal", false)
    local expansion_item = attention_expansion_item or expansion_display_item
    local can_expand = not compact and show_attention and (not pinned_item
        or (expansion_item and expansion_item.id == pinned_item.id))
    local expansion_requested = can_expand and attention_expansion_active()
    local expansion_progress = sync_expansion(expansion_requested, now, reduced or not can_expand)
    local expanded_attention = expansion_progress > 0 and expansion_display_item ~= nil
    local health_status = monitor_status()
    local item, state_opacity, rotate_in = current_item(now, presentation and 5000 or STATE_HOLD_MS, reduced)
    if expansion_requested then
        item, state_opacity, rotate_in = attention_expansion_item, 1, nil
        rotation_started_at = now
    end
    local choice = item and choice_needed(item)
    local phase = item and phase_of(item)
    local display_state = phase == "done" and "done" or (item and Session.state_of(item))
    local moving = phase == "working" and health_status == "ok" and not reduced
    local progress = progress_of(item, phase)
    local displayed_progress, progress_opacity = sync_progress(show_intent and progress or nil, item, now, reduced)
    local tone = pill_tone(item, display_state)
    local completion_moment = not compact and now < completion_until
    local options = (show_attention and 1 or 0) + (private and 2 or 0) + (show_task and 4 or 0)
        + (show_ordinal and 8 or 0)
    local second = health_status ~= "ok" and math.floor(now / 1000) or nil
    if tooltip_item ~= item or tooltip_health ~= health_status or tooltip_second ~= second or tooltip_options ~= options then
        tooltip_item, tooltip_health, tooltip_second, tooltip_options = item, health_status, second, options
        tooltip_status = status_label(item, phase, show_attention)
        ordinal = show_ordinal and active_ordinal(item) or nil
        barWidget.setTooltip(tooltip(active, item, phase, tooltip_status, progress, choice,
            show_attention, private, show_task, health_status, now))
    end

    local children = {}
    if display_state then
        table.insert(children, session_orb({
            state = display_state, attention = show_attention and attention_of(item) or "active",
            size = math.floor(16 + 4 * state_opacity + 0.5),
            time = moving and now / (presentation and 2000 or 1000) or 0,
            opacity = phase == "quiet" and 0.55 or state_opacity,
        }, item, moving, show_attention))
    elseif completion_moment then
        table.insert(children, Orb.render({ state = "done", size = 20, time = 0 }))
    else
        table.insert(children, ui.glyph({ name = "sparkles", size = 18, color = "secondary" }))
    end
    if show_count and not compact and (not show_ordinal or ordinal) then
        table.insert(children, ui.label({
            key = "active-count", text = tostring(ordinal or active), fontWeight = "bold",
            color = active > 0 and "primary" or "secondary",
            opacity = ordinal and state_opacity or 1,
        }))
    end
    if display_state and not compact then
        table.insert(children, ui.label({
            key = "state-marker", text = "•", color = item.accent or tone, fontWeight = "bold",
        }))
    end
    if pinned_item ~= nil then
        table.insert(children, ui.glyph({ key = "pinned-session", name = "pin", size = 12,
            color = pinned_item.accent or "primary" }))
        if not compact and not expanded_attention then
            table.insert(children, ui.label({ key = "pinned-identity",
                text = private and noctalia.tr("ui.pinned_session") or tostring(pinned_item.project or "terminal"),
                maxWidth = presentation and 160 or 96, maxLines = 1, color = pinned_item.accent or "primary" }))
        end
    end
    if compact and choice then
        table.insert(children, ui.glyph({ key = "choice-needed", name = "message-circle",
            color = tone, size = 14, opacity = state_opacity }))
    elseif not compact and not expanded_attention then
        local label = show_intent and tooltip_status or nil
        if choice then
            label = noctalia.tr("ui.choice_needed")
        elseif phase == "working" and show_intent and (pinned_item or presentation) then
            label = noctalia.tr("ui.state_" .. display_state)
        elseif phase == "done" and (completion_moment or item.exited ~= nil) then
            label = nil
        end
        if label then
            table.insert(children, ui.label({
                key = choice and "choice-needed" or "current-state",
                text = label, color = tone, opacity = state_opacity,
                maxWidth = presentation and 160 or 96, maxLines = 1,
            }))
        end
    end
    if displayed_progress ~= nil and not expanded_attention then
        table.insert(children, Orb.progress({
            value = displayed_progress, size = 20, opacity = state_opacity * progress_opacity,
        }))
    end
    if expanded_attention then
        local attention_item = expansion_display_item
        table.insert(children, ui.label({
            key = "attention-project",
            text = private and status_label(attention_item, phase_of(attention_item), true)
                or tostring(attention_item.project or "terminal"),
            color = pill_tone(attention_item, display_state),
            fontWeight = "bold",
            maxWidth = math.max(1, math.floor((presentation and 120 or 72) * expansion_progress)),
            opacity = expansion_progress,
            maxLines = 1,
        }))
        if not private and show_task then table.insert(children, ui.label({
            key = "attention-task",
            text = tostring(attention_item.task or attention_item.activity or noctalia.tr("ui.attention_required")),
            maxWidth = math.max(1, math.floor((presentation and 180 or 100) * expansion_progress)),
            opacity = expansion_progress,
            maxLines = 1,
        })) end
        table.insert(children, ui.label({
            key = "attention-open",
            text = noctalia.tr("ui.open_agentik"),
            color = "primary",
            opacity = expansion_progress,
            maxWidth = math.max(1, math.floor(110 * expansion_progress)),
            fontWeight = "bold",
            maxLines = 1,
        }))
    elseif completion_moment then
        table.insert(children, ui.label({
            key = "completion-moment",
            text = "✓ " .. noctalia.tr("ui.done"),
            color = "primary",
            opacity = reduced and 1 or (0.85 + 0.15 * math.sin(now / 240)),
            fontWeight = "bold",
            maxLines = 1,
        }))
    end
    if show_attention then
        if blocked_count > 0 then
            table.insert(children, ui.row({ key = "blocked-count", gap = 2, align = "center" }, {
                ui.glyph({ name = "alert-triangle", size = 12, color = "error" }),
                ui.label({ text = tostring(blocked_count), color = "error", maxLines = 1 }),
            }))
        end
        if waiting_count > 0 then
            table.insert(children, ui.row({ key = "waiting-count", gap = 2, align = "center" }, {
                ui.glyph({ name = "clock", size = 12, color = "secondary" }),
                ui.label({ text = tostring(waiting_count), color = "secondary", maxLines = 1 }),
            }))
        end
    end
    if health_status ~= "ok" then
        table.insert(children, ui.glyph({ key = "monitor-warning",
            name = health_status == "pending" and "clock" or "alert-triangle",
            size = 14, color = health_status == "pending" and "on_surface_variant" or "error" }))
    end

    local container = compact and ui.column or ui.row
    barWidget.render(container({
        key = "agentik-pill",
        gap = compact and 3 or 4,
        paddingH = compact and 2 or 4,
        paddingV = 2,
        radius = 10,
        fill = display_state ~= nil
            and (tone .. (presentation and "/0.24" or "/0.10"))
            or "surface_variant/0.10",
        align = "center",
    }, children))

    -- Static states wake for health/expiry checks and for the next rotation fade.
    local animated = not reduced and (moving or completion_moment or rotate_in == 0
        or progress_is_animating(now) or expansion_is_animating(now))
    local delay = animated and math.floor(1000 / FRAME_RATE) or math.min(1000, rotate_in or 1000)
    if expansion_requested then delay = math.min(delay, attention_expansion_until - now) end
    if completion_moment then delay = math.min(delay, completion_until - now) end
    if delay ~= interval then
        interval = delay
        noctalia.setUpdateInterval(delay)
    end
end

function update()
    render()
end

noctalia.state.watch("sessions", function(value)
    sessions = value or { active = 0, sessions = {} }
    notify_attention_transitions(sessions)
    observe_completions(sessions)
    refresh_session_summary()
    tooltip_health = nil
    render()
end)

noctalia.state.watch("agentik.pinned_session", function(value)
    pinned_session = type(value) == "string" and value ~= "" and value or nil
    refresh_session_summary()
    tooltip_health = nil
    render()
end)

noctalia.state.watch("agentik.monitor_health", function(value)
    monitor_health = type(value) == "table" and value or { status = "pending" }
    tooltip_health = nil
    render()
end)

refresh_session_summary()
render()
notify_attention_transitions(sessions)
observe_completions(sessions)

function onClick()
    local attention_item = configured_bool("show_attention", true)
        and attention_expansion_active()
        and (pinned_item == nil or attention_expansion_item.id == pinned_item.id)
        and attention_expansion_item or nil
    noctalia.state.set("agentik.attention_target", attention_item and attention_item.id or nil)
    noctalia.state.set("agentik.open_attention", attention_item ~= nil)
    attention_expansion_item = nil
    render()
    noctalia.togglePanel("notfinaldev/agentik:session-panel")
end
