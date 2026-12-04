--------------------------------------------------------------------------------
-- Final Cut Pro → Spotify auto-pause (Hammerspoon) — v2 (faster)
--
-- • When the Final Cut Pro timeline starts playing, Spotify pauses.
-- • When playback stops, Spotify resumes — but only if this script paused it.
--   If you paused Spotify yourself, it stays paused.
--
-- How it's fast:
--   1. Space / J / K / L in Final Cut act instantly (predicted from the key),
--      then the viewer timecode confirms it. If playback didn't really start,
--      Spotify is put back within ~0.6 s.
--   2. Playback started any other way (clicking play) is caught by watching the
--      viewer timecode via macOS Accessibility, polled every 50 ms.
--   3. Spotify is controlled with one AppleScript call per action.
--
-- Install: put this file in ~/.hammerspoon/ and add to ~/.hammerspoon/init.lua:
--   require("fcp_spotify")
--------------------------------------------------------------------------------

local M = {}
fcpSpotify = M -- global reference so timers/watchers aren't garbage-collected

local log = hs.logger.new("fcpSpotify", "info")

local CONFIG = {
    pollInterval    = 0.05, -- seconds between timecode checks
    confirmWindow   = 0.4,  -- two timecode changes within this = playing (non-key starts)
    stopAfter       = 0.4,  -- timecode still for this long = stopped
    provisional     = 0.6,  -- after a play key, how long to wait for the timecode to move
    suppressAfterKeyStop = 0.4, -- ignore trailing timecode changes after a stop key
    keyResumeDelay  = 0.1,  -- resume delay after a stop key (absorbs quick K→L taps)
    keyGrace        = 1.5,  -- after Space/J/K/L, mouse movement isn't treated as skimming
    idleRescan      = 60,   -- re-find the timecode field this often while idle
    emptyRescan     = 3,    -- retry finding it this often if none was found
}

local SETTINGS_KEY = "fcpSpotify.enabled"
local enabled = hs.settings.get(SETTINGS_KEY)
if enabled == nil then enabled = true end

local now = hs.timer.secondsSinceEpoch

local fcpApp      = nil
local elements    = {}
local pollTimer   = nil
local resumeTimer = nil
local menu        = nil
local updateMenu -- forward declaration

local state = {
    playing         = false,
    pausedByUs      = false,
    last            = {},
    lastMouse       = nil,
    lastKey         = 0,
    lastScan        = 0,
    lastChangeAt    = 0,
    firstChangeAt   = nil,
    provisionalUntil = 0,
    suppressUntil   = 0,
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

local function rescan()
    state.lastScan = now()
    elements = {}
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
    log.df("Found %d timecode field(s)", #found)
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

local function onStop(reason, delay)
    state.playing = false
    state.firstChangeAt = nil
    log.df("stopped (%s)", reason)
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

--------------------------------------------------------------------------------
-- Polling loop (confirms key predictions, catches clicks / end of timeline)
--------------------------------------------------------------------------------

local function tick()
    if not enabled or not fcpApp then return end
    local t = now()

    if not state.playing then
        local since = t - state.lastScan
        if (#elements == 0 and since > CONFIG.emptyRescan) or since > CONFIG.idleRescan then
            rescan()
            return
        end
    end
    if #elements == 0 then return end

    local vals = readValues()
    if not vals then
        if not state.playing then rescan() end
        return
    end

    local changed = false
    for i, v in ipairs(vals) do
        if state.last[i] ~= v then changed = true break end
    end
    state.last = vals

    local m = hs.mouse.absolutePosition()
    local lm = state.lastMouse
    local mouseMoved = lm ~= nil and (math.abs(m.x - lm.x) + math.abs(m.y - lm.y)) > 1
    state.lastMouse = m

    if changed then
        state.lastChangeAt = t
        if not state.playing and t >= state.suppressUntil then
            local recentKey = (t - state.lastKey) < CONFIG.keyGrace
            if (not mouseMoved) or recentKey then
                if state.firstChangeAt and (t - state.firstChangeAt) <= CONFIG.confirmWindow then
                    onPlay("timecode")
                else
                    state.firstChangeAt = t
                end
            else
                state.firstChangeAt = nil -- probably skimming
            end
        end
    elseif state.playing
        and t > state.provisionalUntil
        and (t - state.lastChangeAt) > CONFIG.stopAfter then
        onStop("timecode", 0)
    end
end

local function startPolling()
    if pollTimer then pollTimer:stop() end
    state.lastScan = 0
    pollTimer = hs.timer.doEvery(CONFIG.pollInterval, function()
        local ok, err = pcall(tick)
        if not ok then log.e("tick error: " .. tostring(err)) end
    end)
end

local function stopPolling()
    if pollTimer then pollTimer:stop() pollTimer = nil end
    if state.playing then onStop("Final Cut closed", 0) end
    elements = {}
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

local function typingInTextField()
    local ok, role = pcall(function()
        local el = hs.axuielement.systemWideElement():attributeValue("AXFocusedUIElement")
        return el and el:attributeValue("AXRole")
    end)
    return ok and TEXT_ROLES[role] == true
end

local function handleKey(code)
    if not enabled or not fcpApp or typingInTextField() then return end
    local t = now()
    if code == KEY_SPACE then
        if state.playing then
            state.suppressUntil = t + CONFIG.suppressAfterKeyStop
            onStop("space", CONFIG.keyResumeDelay)
        else
            state.provisionalUntil = t + CONFIG.provisional
            state.lastChangeAt = t
            onPlay("space")
        end
    elseif code == KEY_K then
        if state.playing then
            state.suppressUntil = t + CONFIG.suppressAfterKeyStop
            onStop("K", CONFIG.keyResumeDelay)
        end
    elseif not state.playing then -- J or L
        state.provisionalUntil = t + CONFIG.provisional
        state.lastChangeAt = t
        onPlay(code == KEY_J and "J" or "L")
    end
end

M.keyTap = hs.eventtap.new({ hs.eventtap.event.types.keyDown }, function(e)
    local code = e:getKeyCode()
    if not WATCHED[code] then return false end
    local f = e:getFlags()
    if f.cmd or f.ctrl or f.alt or e:getProperty(hs.eventtap.event.properties.keyboardEventAutorepeat) == 1 then
        return false
    end
    if not isFCP(hs.application.frontmostApplication()) then return false end
    state.lastKey = now()
    -- Handle outside the event tap so the keystroke reaches Final Cut without delay.
    hs.timer.doAfter(0, function()
        local ok, err = pcall(handleKey, code)
        if not ok then log.e("key error: " .. tostring(err)) end
    end)
    return false
end)

--------------------------------------------------------------------------------
-- Final Cut launch / quit
--------------------------------------------------------------------------------

M.appWatcher = hs.application.watcher.new(function(name, event, app)
    if not isFCP(app, name) then return end
    if event == hs.application.watcher.launched then
        fcpApp = app
        if enabled then startPolling() end
    elseif event == hs.application.watcher.terminated then
        stopPolling()
        fcpApp = nil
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
        if fcpApp then startPolling() end
    else
        stopPolling()
        M.keyTap:stop()
    end
    updateMenu()
end

local function statusText()
    if not enabled then return "Off" end
    if not fcpApp then return "Waiting for Final Cut Pro" end
    if #elements == 0 then return "Final Cut open, timecode not found yet" end
    if state.playing then
        return state.pausedByUs and "Timeline playing (Spotify paused)" or "Timeline playing"
    end
    return "Watching timeline"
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
if enabled then
    M.keyTap:start()
    if fcpApp then startPolling() end
end
updateMenu()
log.i("FCP → Spotify auto-pause v2 loaded")

return M
