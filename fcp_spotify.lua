--------------------------------------------------------------------------------
-- Final Cut Pro → Spotify auto-pause (Hammerspoon) — v3.4
--
-- • When the Final Cut Pro timeline starts playing, Spotify pauses.
-- • When playback stops, Spotify resumes — but only if this script paused it.
--   If you paused Spotify yourself, it stays paused.
--
-- How it detects playback:
--   1. Space / J / L in Final Cut pause Spotify instantly when pressed on their
--      own. If the timeline doesn't start within 0.8 s, Spotify comes straight
--      back. If you were typing (another key in the last 0.8 s) or the cursor
--      is in a text box, the script instead waits for the timecode to move,
--      which typing never does. Space / K while playing stop it straight away.
--   2. Playback started any other way (clicking the play button) is caught
--      by watching the viewer timecode through macOS Accessibility. Nothing is
--      recorded or captured: it only reads the timecode's text.
--      Stepping with the arrow keys (or any other key) doesn't count: any key
--      other than Space/J/L blocks this for half a second. The menu option
--      "Only pause for Space / J / L" turns this detection off completely.
--
-- How it stays light:
--   • Event mode: if Final Cut sends "value changed" notifications for the
--     timecode, the script listens for those instead of asking repeatedly, and
--     only double-checks once a second.
--   • Poll mode (fallback): if notifications don't arrive or get missed, it reads
--     the timecode every 50 ms while Final Cut is in front, and every 250 ms
--     while it's in the background.
--   • Nothing runs while Final Cut Pro is closed.
--   • Spotify is controlled with one AppleScript call per action.
--
-- Smoothing: pausing is always instant, but resuming waits for a short hold
-- (menu: Resume Spotify after…). If playback restarts during the hold, Spotify
-- simply stays paused, so tapping Space quickly sends one pause and one resume.
--
-- Install: put this file in ~/.hammerspoon/ and add to ~/.hammerspoon/init.lua:
--   require("fcp_spotify")
--------------------------------------------------------------------------------

local M = {}
fcpSpotify = M -- global reference so timers/watchers aren't garbage-collected

local log = hs.logger.new("fcpSpotify", "info")

local CONFIG = {
    tickInterval          = 0.05, -- internal clock (cheap: timers + mouse position only)
    pollInterval          = 0.05, -- poll mode, Final Cut in front or playing
    backgroundPollInterval = 0.25, -- poll mode, Final Cut in the background and idle
    watchdogInterval      = 1.0,  -- event mode safety check
    notifyMatchWindow     = 0.12, -- a poll-seen change "matches" a notification within this
    notifyMatchesNeeded   = 10,   -- matched changes before switching to event mode
    notifyMissesAllowed   = 3,    -- unmatched changes before giving up on notifications
    confirmWindow         = 0.4,  -- two timecode changes within this = playing (non-key starts)
    minChangeGap          = 0.03, -- ignore near-simultaneous changes (e.g. two viewers at once)
    mouseStillFor         = 0.1,  -- mouse moved within this = probably skimming
    stopAfter             = 0.4,  -- timecode still for this long = stopped
    expectPlayWindow      = 0.6,  -- after a play key, the first timecode change counts as playback
    provisional           = 0.8,  -- instant pause: undo it if the timecode hasn't moved by then
    typingWindow          = 0.8,  -- another key this recently = probably typing, so confirm first
    suppressAfterKeyStop  = 0.4,  -- ignore trailing timecode changes after a stop key
    keyResumeDelay        = 0.1,  -- resume delay after a stop key (absorbs quick K→L taps)
    keyGrace              = 1.5,  -- after Space/J/K/L, mouse movement isn't treated as skimming
    otherKeyQuiet         = 0.5,  -- after any other key (arrows etc.), ignore timecode movement
    idleRescan            = 60,   -- re-find the timecode field this often (Final Cut in front, idle)
    emptyRescan           = 3,    -- retry finding it this often if none was found
}

local SETTINGS_KEY = "fcpSpotify.enabled"
local enabled = hs.settings.get(SETTINGS_KEY)
if enabled == nil then enabled = true end

-- Smoothing: how long to wait after playback stops before resuming Spotify.
local HOLD_KEY = "fcpSpotify.resumeHold"
local HOLD_OPTIONS = {
    { seconds = 0,   label = "Instantly" },
    { seconds = 0.5, label = "0.5 seconds" },
    { seconds = 1,   label = "1 second" },
    { seconds = 2,   label = "2 seconds" },
}
local resumeHold = tonumber(hs.settings.get(HOLD_KEY)) or 0.5

-- Only react to Space/J/L, never to playback detected from the timecode alone.
local KEYS_ONLY_KEY = "fcpSpotify.keysOnly"
local keysOnly = hs.settings.get(KEYS_ONLY_KEY) == true

local now = hs.timer.secondsSinceEpoch

local fcpApp      = nil
local elements    = {}
local tickTimer   = nil
local resumeTimer = nil
local menu        = nil
local updateMenu -- forward declaration

local state = {
    playing          = false,
    pausedByUs       = false,
    fcpFrontmost     = false,
    last             = {},
    lastMouse        = nil,
    mouseMovedAt     = 0,
    lastKey          = 0,
    otherKeyAt       = 0,
    lastScan         = 0,
    nextReadAt       = 0,
    lastChangeAt     = 0,
    firstChangeAt    = nil,
    expectPlayUntil  = 0,
    provisionalUntil = 0,
    provisionalKeyAt = 0,
    anyKeyAt         = 0,
    suppressUntil    = 0,
    -- notification tracking
    mode             = "poll", -- "poll" or "events"
    lastNotifyAt     = 0,
    notifyMatches    = 0,
    notifyMisses     = 0,
    notifyUnreliable = false,
}

--------------------------------------------------------------------------------
-- Final Cut Pro detection (perpetual, trial and Creator Studio builds)
--------------------------------------------------------------------------------

local function isFCP(app, name)
    local bid = app and app:bundleID() or ""
    name = name or (app and app:name()) or ""
    return bid:find("^com%.apple%.FinalCut") ~= nil
        or name:find("Final Cut Pro", 1, true) ~= nil
end

local function findFCP()
    for _, app in ipairs(hs.application.runningApplications()) do
        if isFCP(app) then return app end
    end
    return nil
end

--------------------------------------------------------------------------------
-- Finding the viewer timecode in Final Cut's Accessibility tree
--------------------------------------------------------------------------------

local SKIP_ROLES = {
    AXScrollArea = true, AXOutline = true, AXTable = true, AXList = true,
    AXMenuBar = true, AXLayoutArea = true, AXBrowser = true,
}

local function textOf(el)
    local ok, v = pcall(function()
        return el:attributeValue("AXValue") or el:attributeValue("AXTitle")
    end)
    if ok then return v end
    return nil
end

local function looksLikeTimecode(v)
    return type(v) == "string"
        and #v >= 4 and #v <= 16
        and v:match("^[%s%d:;%.%-%+]+$") ~= nil
        and v:find("%d[:;%.]%d") ~= nil
end

local function scan(el, depth, out)
    if depth > 14 or #out >= 6 then return end
    local ok, role = pcall(function() return el:attributeValue("AXRole") end)
    if not ok then return end
    if role == "AXStaticText" then
        if looksLikeTimecode(textOf(el)) then table.insert(out, el) end
        return
    end
    if SKIP_ROLES[role] then return end
    local okKids, kids = pcall(function() return el:attributeValue("AXChildren") end)
    if okKids and kids then
        for _, child in ipairs(kids) do scan(child, depth + 1, out) end
    end
end

local function readValues()
    local vals = {}
    for i, el in ipairs(elements) do
        local v = textOf(el)
        if v == nil then return nil end
        vals[i] = v
    end
    return vals
end

local function differs(a, b)
    for i, v in ipairs(a) do
        if b[i] ~= v then return true end
    end
    return false
end

--------------------------------------------------------------------------------
-- Spotify (one AppleScript call each; never launches Spotify)
--------------------------------------------------------------------------------

local PAUSE_SCRIPT = [[
if application id "com.spotify.client" is running then
    tell application id "com.spotify.client"
        if player state is playing then
            pause
            return true
        end if
    end tell
end if
return false
]]

local RESUME_SCRIPT = [[
if application id "com.spotify.client" is running then
    tell application id "com.spotify.client"
        if player state is paused then play
    end tell
end if
return true
]]

local function pauseSpotify()
    local ok, didPause = hs.osascript.applescript(PAUSE_SCRIPT)
    return ok and didPause == true
end

local function resumeSpotify()
    hs.osascript.applescript(RESUME_SCRIPT)
end

--------------------------------------------------------------------------------
-- Play / stop transitions
--------------------------------------------------------------------------------

local function onPlay(reason)
    state.playing = true
    state.firstChangeAt = nil
    if resumeTimer then
        -- Playback restarted before we resumed Spotify: just stay paused.
        resumeTimer:stop()
        resumeTimer = nil
    elseif not state.pausedByUs then
        if pauseSpotify() then
            state.pausedByUs = true
            log.i("Paused Spotify (" .. reason .. ")")
        end
    end
    log.df("playing (%s)", reason)
    updateMenu()
end

local function onStop(reason, delay, skipHold)
    state.playing = false
    state.firstChangeAt = nil
    if state.mode == "events" then
        -- Event mode skips reads during playback; refresh once so the watchdog
        -- doesn't mistake the new position for a missed notification.
        state.last = readValues() or state.last
        state.lastNotifyAt = now()
    end
    log.df("stopped (%s)", reason)
    if not skipHold then delay = math.max(delay or 0, resumeHold) end
    if state.pausedByUs and not resumeTimer then
        local function doResume()
            resumeTimer = nil
            if state.pausedByUs and not state.playing then
                resumeSpotify()
                log.i("Resumed Spotify (" .. reason .. ")")
            end
            state.pausedByUs = false
            updateMenu()
        end
        if delay and delay > 0 then
            resumeTimer = hs.timer.doAfter(delay, doResume)
        else
            doResume()
        end
    end
    updateMenu()
end

-- Mouse movement (no Final Cut involvement, very cheap)
local function sampleMouse(t)
    local m = hs.mouse.absolutePosition()
    local lm = state.lastMouse
    if lm and (math.abs(m.x - lm.x) + math.abs(m.y - lm.y)) > 1 then
        state.mouseMovedAt = t
    end
    state.lastMouse = m
end

-- Called whenever the timecode is seen to change, from a poll or a notification.
local function onTimecodeChange(t, source)
    state.lastChangeAt = t
    if state.playing or t < state.suppressUntil then return end
    if t < state.expectPlayUntil then
        -- Space/J/L was just pressed: the first movement confirms playback.
        state.expectPlayUntil = 0
        onPlay("key, confirmed by " .. source)
        return
    end
    -- Without a play key, movement only counts if nothing else explains it.
    if keysOnly or (t - state.otherKeyAt) < CONFIG.otherKeyQuiet then
        state.firstChangeAt = nil -- stepping with arrows / other keys
        return
    end
    sampleMouse(t) -- a notification can arrive between clock ticks
    local mouseMoved = (t - state.mouseMovedAt) < CONFIG.mouseStillFor
    local recentKey = (t - state.lastKey) < CONFIG.keyGrace
    if mouseMoved and not recentKey then
        state.firstChangeAt = nil -- probably skimming
        return
    end
    local first = state.firstChangeAt
    if first and (t - first) <= CONFIG.confirmWindow then
        if (t - first) >= CONFIG.minChangeGap then onPlay("timecode, " .. source) end
    else
        state.firstChangeAt = t
    end
end

--------------------------------------------------------------------------------
-- Accessibility notifications (event mode)
--------------------------------------------------------------------------------

local function stopObserver()
    if M.observer then
        pcall(function() M.observer:stop() end)
        M.observer = nil
    end
end

local function onNotification()
    local t = now()
    state.lastNotifyAt = t
    if state.mode ~= "events" or not enabled then return end
    if state.playing then
        -- Already playing: the notification itself is proof of movement, no read needed.
        state.lastChangeAt = t
        return
    end
    local vals = readValues()
    if vals and differs(vals, state.last) then
        state.last = vals
        onTimecodeChange(t, "event")
    end
end

local function startObserver()
    stopObserver()
    if not fcpApp or #elements == 0 then return end
    local ok, err = pcall(function()
        local obs = hs.axuielement.observer.new(fcpApp:pid())
        obs:callback(function() onNotification() end)
        local added = 0
        for _, el in ipairs(elements) do
            if pcall(function() obs:addWatcher(el, "AXValueChanged") end) then
                added = added + 1
            end
        end
        if added > 0 then
            obs:start()
            M.observer = obs
        end
    end)
    if not ok then log.df("observer unavailable: %s", tostring(err)) end
end

local function resetNotifyTracking()
    state.mode = "poll"
    state.notifyMatches = 0
    state.notifyMisses = 0
    state.notifyUnreliable = false
    state.lastNotifyAt = 0
end

local function rescan()
    state.lastScan = now()
    elements = {}
    stopObserver()
    resetNotifyTracking()
    if not fcpApp then return end
    local axApp = hs.axuielement.applicationElement(fcpApp)
    if not axApp then return end
    local ok, wins = pcall(function() return axApp:attributeValue("AXWindows") end)
    local found = {}
    if ok and wins then
        for _, w in ipairs(wins) do scan(w, 0, found) end
    end
    elements = found
    state.last = readValues() or {}
    startObserver()
    log.df("Found %d timecode field(s); listening for notifications: %s",
        #found, tostring(M.observer ~= nil))
end

--------------------------------------------------------------------------------
-- Clock: mouse tracking, timecode reads (poll or watchdog), stop detection
--------------------------------------------------------------------------------

local function readInterval()
    if state.mode == "events" then return CONFIG.watchdogInterval end
    if state.playing or state.fcpFrontmost then return CONFIG.pollInterval end
    return CONFIG.backgroundPollInterval
end

local function tick()
    if not enabled or not fcpApp then return end
    local t = now()

    sampleMouse(t)

    -- (Re)find the timecode field
    if not state.playing then
        local since = t - state.lastScan
        if (#elements == 0 and since > CONFIG.emptyRescan)
            or (state.fcpFrontmost and since > CONFIG.idleRescan) then
            rescan()
            return
        end
    end
    if #elements == 0 then return end

    -- Read the timecode when due
    if t >= state.nextReadAt then
        state.nextReadAt = t + readInterval() - CONFIG.tickInterval / 2
        local vals = readValues()
        if not vals then
            if not state.playing then rescan() end
            return
        end
        if differs(vals, state.last) then
            state.last = vals
            if state.mode == "poll" then
                -- Learn whether notifications are reliable for this field.
                if not state.notifyUnreliable then
                    if (t - state.lastNotifyAt) < CONFIG.notifyMatchWindow then
                        state.notifyMatches = state.notifyMatches + 1
                    else
                        state.notifyMisses = state.notifyMisses + 1
                    end
                    if state.notifyMisses >= CONFIG.notifyMissesAllowed then
                        state.notifyUnreliable = true
                        log.i("Timecode notifications not reliable here, using polling")
                    elseif state.notifyMatches >= CONFIG.notifyMatchesNeeded then
                        state.mode = "events"
                        log.i("Switched to event mode (listening for timecode changes)")
                    end
                end
                onTimecodeChange(t, "poll")
            elseif (t - state.lastNotifyAt) > CONFIG.watchdogInterval * 0.5 then
                -- Event mode, but the watchdog saw a change no notification reported.
                state.mode = "poll"
                state.notifyUnreliable = true
                state.nextReadAt = t + CONFIG.pollInterval
                log.i("Missed a timecode notification, falling back to polling")
                onTimecodeChange(t, "watchdog")
            end
        end
    end

    -- Stop detection
    if state.playing and t > state.provisionalUntil then
        if state.provisionalUntil > 0 and state.lastChangeAt <= state.provisionalKeyAt then
            -- Instant pause, but the timeline never started: undo it now.
            state.provisionalUntil = 0
            onStop("timeline didn't start", 0, true)
        elseif (t - state.lastChangeAt) > CONFIG.stopAfter then
            state.provisionalUntil = 0
            onStop("timecode", 0)
        end
    end
end

local function startClock()
    if tickTimer then tickTimer:stop() end
    state.lastScan = 0
    state.nextReadAt = 0
    tickTimer = hs.timer.doEvery(CONFIG.tickInterval, function()
        local ok, err = pcall(tick)
        if not ok then log.e("tick error: " .. tostring(err)) end
    end)
end

local function stopClock()
    if tickTimer then tickTimer:stop() tickTimer = nil end
    stopObserver()
    if state.playing then onStop("Final Cut closed", 0) end
    elements = {}
    resetNotifyTracking()
end

--------------------------------------------------------------------------------
-- Instant key handling: Space / J / K / L in Final Cut
--------------------------------------------------------------------------------

local KC = hs.keycodes.map
local KEY_SPACE, KEY_J, KEY_K, KEY_L = KC["space"], KC["j"], KC["k"], KC["l"]
local WATCHED = { [KEY_SPACE] = true, [KEY_J] = true, [KEY_K] = true, [KEY_L] = true }

local TEXT_ROLES = {
    AXTextField = true, AXTextArea = true, AXComboBox = true, AXSearchField = true,
}

-- Best effort: does the focused element look like somewhere you type?
-- (Standard text roles, or anything with a text selection / editable text.)
local function looksLikeTextInput()
    local ok, result = pcall(function()
        local el = hs.axuielement.systemWideElement():attributeValue("AXFocusedUIElement")
        if not el then return false end
        if TEXT_ROLES[el:attributeValue("AXRole")] then return true end
        if el:attributeValue("AXSelectedTextRange") ~= nil then return true end
        return type(el:attributeValue("AXValue")) == "string"
            and el:isAttributeSettable("AXValue") == true
    end)
    return ok and result == true
end

local function startFromKey(t, label, prevKeyAt)
    state.suppressUntil = 0 -- an explicit play key overrides a recent stop
    state.nextReadAt = 0    -- check the timecode right away
    local typing = (t - prevKeyAt) < CONFIG.typingWindow or looksLikeTextInput()
    if typing then
        -- Possibly typing: only pause once the timecode actually moves.
        state.expectPlayUntil = t + CONFIG.expectPlayWindow
    else
        -- Deliberate key press: pause now, undo if the timeline doesn't start.
        state.provisionalUntil = t + CONFIG.provisional
        state.provisionalKeyAt = t
        state.lastChangeAt = t
        onPlay(label)
    end
end

local function handleKey(code, t, prevKeyAt)
    if not enabled or not fcpApp then return end
    if code == KEY_SPACE then
        if state.playing then
            if looksLikeTextInput() then return end
            state.provisionalUntil = 0
            state.suppressUntil = t + CONFIG.suppressAfterKeyStop
            onStop("space", CONFIG.keyResumeDelay)
        else
            startFromKey(t, "space", prevKeyAt)
        end
    elseif code == KEY_K then
        if state.playing and not looksLikeTextInput() then
            state.provisionalUntil = 0
            state.suppressUntil = t + CONFIG.suppressAfterKeyStop
            onStop("K", CONFIG.keyResumeDelay)
        end
    elseif not state.playing then -- J or L
        startFromKey(t, code == KEY_J and "J" or "L", prevKeyAt)
    end
end

M.keyTap = hs.eventtap.new({ hs.eventtap.event.types.keyDown }, function(e)
    if not state.fcpFrontmost then return false end
    local t = now()
    local prevKeyAt = state.anyKeyAt
    state.anyKeyAt = t
    local code = e:getKeyCode()
    if not WATCHED[code] then
        -- Arrows, Home/End etc. move the timecode without playing.
        state.otherKeyAt = t
        state.expectPlayUntil = 0
        return false
    end
    local f = e:getFlags()
    if f.cmd or f.ctrl or f.alt or e:getProperty(hs.eventtap.event.properties.keyboardEventAutorepeat) == 1 then
        return false
    end
    state.lastKey = t
    -- Handle outside the event tap so the keystroke reaches Final Cut without delay.
    hs.timer.doAfter(0, function()
        local ok, err = pcall(handleKey, code, t, prevKeyAt)
        if not ok then log.e("key error: " .. tostring(err)) end
    end)
    return false
end)

--------------------------------------------------------------------------------
-- Final Cut launch / quit / front / back
--------------------------------------------------------------------------------

local W = hs.application.watcher

M.appWatcher = W.new(function(name, event, app)
    if event == W.activated then
        state.fcpFrontmost = isFCP(app, name)
        if state.fcpFrontmost then state.nextReadAt = 0 end
        return
    end
    if not isFCP(app, name) then return end
    if event == W.launched then
        fcpApp = app
        if enabled then startClock() end
    elseif event == W.terminated then
        stopClock()
        fcpApp = nil
        state.fcpFrontmost = false
    end
    updateMenu()
end)

--------------------------------------------------------------------------------
-- Menu bar
--------------------------------------------------------------------------------

local function setEnabled(on)
    enabled = on
    hs.settings.set(SETTINGS_KEY, on)
    if on then
        M.keyTap:start()
        if fcpApp then startClock() end
    else
        stopClock()
        M.keyTap:stop()
    end
    updateMenu()
end

local function modeText()
    if state.mode == "events" then return "listening for changes" end
    if state.notifyUnreliable then return "polling" end
    return "polling, checking for notifications"
end

local function statusText()
    if not enabled then return "Off" end
    if not fcpApp then return "Waiting for Final Cut Pro" end
    if #elements == 0 then return "Final Cut open, timecode not found yet" end
    if state.playing then
        return state.pausedByUs and "Timeline playing (Spotify paused)" or "Timeline playing"
    end
    return "Watching timeline (" .. modeText() .. ")"
end

updateMenu = function()
    if not menu then return end
    local title = "♫"
    if not enabled then title = "♫ off"
    elseif state.pausedByUs then title = "♫ ⏸" end
    menu:setTitle(title)
    menu:setTooltip("FCP → Spotify: " .. statusText())
end

menu = hs.menubar.new()
menu:setMenu(function()
    return {
        { title = "FCP → Spotify auto-pause", disabled = true },
        { title = statusText(), disabled = true },
        { title = "-" },
        { title = "Enabled", checked = enabled, fn = function() setEnabled(not enabled) end },
        { title = "Only pause for Space / J / L", checked = keysOnly, fn = function()
            keysOnly = not keysOnly
            hs.settings.set(KEYS_ONLY_KEY, keysOnly)
            state.firstChangeAt = nil
        end },
        { title = "Resume Spotify after…", menu = (function()
            local items = {}
            for _, opt in ipairs(HOLD_OPTIONS) do
                table.insert(items, {
                    title = opt.label .. (opt.seconds == 0.5 and " (default)" or ""),
                    checked = (resumeHold == opt.seconds),
                    fn = function()
                        resumeHold = opt.seconds
                        hs.settings.set(HOLD_KEY, opt.seconds)
                    end,
                })
            end
            return items
        end)() },
        { title = "-" },
        { title = "Show detected timecode fields", fn = function()
            if fcpApp then rescan() end
            local vals = readValues() or {}
            local msg = (#vals == 0) and "None found — is a project open in the viewer?"
                or ("Found " .. #vals .. ": " .. table.concat(vals, "  |  "))
            hs.alert.show(msg, 4)
            log.i(msg)
        end },
        { title = "Debug logging", checked = (log.getLogLevel() >= 4), fn = function()
            log.setLogLevel(log.getLogLevel() >= 4 and "info" or "debug")
        end },
        { title = "Open Hammerspoon Console", fn = function() hs.openConsole() end },
        { title = "Reload", fn = function() hs.reload() end },
    }
end)

--------------------------------------------------------------------------------
-- Start
--------------------------------------------------------------------------------

hs.accessibilityState(true) -- prompts for Accessibility permission if missing
hs.autoLaunch(true)         -- launch Hammerspoon at login

M.appWatcher:start()
fcpApp = findFCP()
state.fcpFrontmost = isFCP(hs.application.frontmostApplication())
if enabled then
    M.keyTap:start()
    if fcpApp then startClock() end
end
updateMenu()
log.i("FCP → Spotify auto-pause v3.4 loaded")

return M
