--[[
    APL AutoTrade - Anime Pixel Legends (place 127888232241302)
    Version 0.1.0

    Flow: Accept -> Ready -> wait for TradeDone -> NICE -> repeat.
    Never adds items. Never hops servers.

    Evidence this is built on (2026-12-10 probe):
      - Accept: Activated on HUD.TradeRequest.AcceptTrade
        -> ReplicatedStorage.Remotes.Trade:InvokeServer("yes", requesterUserId)
      - Ready: Activated on HUD.Trade.panel.Ready
        -> ReplicatedStorage.Remotes.Trade:InvokeServer("ready", true)
      - NICE: Activated on HUD.TradeDone.panel.Button; no remote, client-side.
      - Every button has game connections on Activated, none on MouseButton1Click.

    WinterHub contract (same as the Adopt Me script):
      <username>_winteraddons.json with status/ts/count/items.
      completed = hop, error = rejoin same server, active = keep going.
]]

local CONFIG = {
    MASTER_ENABLED = true,

    -- Main loop cadence.
    POLL = 0.2,

    -- Accept: retry while the request is still visible.
    ACCEPT_RETRY = 1.0,
    ACCEPT_MAX_ATTEMPTS = 3,
    TRADE_OPEN_TIMEOUT = 6.0,

    -- Ready: the game can ignore a Ready click when the partner changes the
    -- offer, so retry while the label still reads READY.
    READY_RETRY = 1.5,
    READY_MAX_ATTEMPTS = 10,
    READY_TOTAL_TIMEOUT = 90.0,

    -- NICE: result panel dismissal.
    NICE_RETRY = 1.0,
    NICE_MAX_ATTEMPTS = 3,
    NICE_TIMEOUT = 5.0,

    HUD_SCREEN = "RollBrawl",
    HUD_NAME = "HUD",

    WINTERHUB = {
        -- Turn this off for a manual test without the hop agent.
        enabled = true,
        idle_hop_seconds = 12,
        heartbeat = 5,
    },

    DEBUG = true,

    -- 0 = unlimited. Set to 1 for a supervised single-trade test.
    MAX_TRADES = 0,
}

-- Runtime overrides for a safe first test:
--   getgenv().APL_WINTERHUB_DISABLED = true  -> do not write the hop status
--   getgenv().APL_MAX_TRADES = 1             -> stop after one completed trade
if getgenv then
    if getgenv().APL_WINTERHUB_DISABLED then
        CONFIG.WINTERHUB.enabled = false
    end
    local maxTrades = tonumber(getgenv().APL_MAX_TRADES)
    if maxTrades and maxTrades > 0 then
        CONFIG.MAX_TRADES = maxTrades
    end
end

local function log(...)
    if CONFIG.DEBUG then print("[apl-autotrade]", ...) end
end

if not CONFIG.MASTER_ENABLED then
    log("MASTER_ENABLED = false - script is off")
    return
end

local Players = game:GetService("Players")
local LocalPlayer = Players.LocalPlayer
while not LocalPlayer do
    task.wait(0.25)
    LocalPlayer = Players.LocalPlayer
end

-- Per-account singleton guard: two Delta clones share one env, but a true
-- double-execute on the same account must be blocked.
local guardKey
if getgenv then
    guardKey = "__apl_autotrade_" .. tostring(LocalPlayer.UserId)
    if getgenv()[guardKey] then
        return print("[apl-autotrade] already running for this account")
    end
    getgenv()[guardKey] = true
end

-- State --------------------------------------------------------------------

local state = "WAIT_REQUEST"
local trade_count = 0
local last_activity = os.clock()
local completed_latched = false
local error_latched = false
local pending_completion = false
local last_request_visible = false
local last_trade_visible = false
local hud_ready = false

local accept_attempts, accept_last_click, accept_deadline = 0, 0, 0
local ready_attempts, ready_last_click, ready_deadline = 0, 0, 0
local nice_attempts, nice_last_click, nice_deadline = 0, 0, 0
local last_status = ""

local accept_inflight = false
local ready_inflight = false
local nice_inflight = false
local running = true

if getgenv then
    getgenv().APLAutoTrade = {
        count = function() return trade_count end,
        state = function() return state end,
        latched = function()
            return { completed = completed_latched, error = error_latched }
        end,
        stop = function()
            running = false
            if guardKey then getgenv()[guardKey] = nil end
        end,
    }
end

-- UI resolution ------------------------------------------------------------

local function getHud()
    local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
    if not playerGui then return nil end
    local screen = playerGui:FindFirstChild(CONFIG.HUD_SCREEN)
    if not screen then return nil end
    return screen:FindFirstChild(CONFIG.HUD_NAME)
end

local function getRequest()
    local hud = getHud()
    return hud and hud:FindFirstChild("TradeRequest") or nil
end

local function getTrade()
    local hud = getHud()
    return hud and hud:FindFirstChild("Trade") or nil
end

local function getDone()
    local hud = getHud()
    return hud and hud:FindFirstChild("TradeDone") or nil
end

local function visible(object)
    if not object then return false end
    local ok, value = pcall(function() return object.Visible end)
    if not ok then return true end
    return value ~= false
end

local function getAcceptButton()
    local request = getRequest()
    if not visible(request) then return nil end
    local button = request:FindFirstChild("AcceptTrade")
    if visible(button) then return button end
    return nil
end

local function getReadyParts(trade)
    if not trade then return nil, nil, nil end
    local panel = trade:FindFirstChild("panel")
    if not panel then return nil, nil, nil end
    local ready = panel:FindFirstChild("Ready")
    local label = ready and ready:FindFirstChild("Label")
    local status = panel:FindFirstChild("TradeStatus")
    return ready, label, status
end

local function getNiceButton(done)
    if not done then return nil end
    local panel = done:FindFirstChild("panel")
    return panel and panel:FindFirstChild("Button") or nil
end

-- The request label reads "<NAME> WANTS TO TRADE!". The Accept remote takes
-- the requester's UserId; this is only used by the direct-remote fallback.
local function requesterUserId(request)
    local label = request and request:FindFirstChild("Label")
    local text = label and label.Text or ""
    local name = text:match("^([%w_]+)%s+WANTS TO TRADE")
    if not name then return nil end
    local other = Players:FindFirstChild(name)
    return other and other.UserId or nil
end

-- Clicking -----------------------------------------------------------------

-- The probe showed Activated has game connections on every button and
-- MouseButton1Click has none. firesignal is the faithful click; the
-- getconnections path is the fallback for executors without firesignal.
local function clickActivated(button)
    if not button then return false end

    if firesignal then
        local ok, err = pcall(firesignal, button.Activated)
        if ok then return true end
        log("firesignal failed:", err)
    end

    if getconnections then
        local ok, connections = pcall(getconnections, button.Activated)
        if ok and type(connections) == "table" then
            local fired = false
            for _, connection in ipairs(connections) do
                local fn = connection.Function or connection.func
                if type(fn) == "function" then
                    local ok2 = pcall(fn)
                    if ok2 then fired = true end
                end
            end
            if fired then return true end
        end
    end

    return false
end

local function getTradeRemote()
    local replicated = game:GetService("ReplicatedStorage")
    local remotes = replicated:FindFirstChild("Remotes")
    return remotes and remotes:FindFirstChild("Trade") or nil
end

local function invokeTrade(...)
    local remote = getTradeRemote()
    if not remote then return false end
    local function call(...)
        return remote:InvokeServer(...)
    end
    return pcall(call, ...)
end

local function fireAccept(button, request)
    if accept_inflight then return end
    accept_inflight = true
    log("accept click")
    task.spawn(function()
        local ok, err = pcall(function()
            if clickActivated(button) then return end
            local userId = requesterUserId(request)
            if userId then
                log("accept fallback remote", userId)
                invokeTrade("yes", userId)
            else
                log("accept fallback skipped: requester id not found")
            end
        end)
        if not ok then log("accept error:", err) end
        accept_inflight = false
    end)
end

local function fireReady(button)
    if ready_inflight then return end
    ready_inflight = true
    log("ready click")
    task.spawn(function()
        local ok, err = pcall(function()
            if clickActivated(button) then return end
            log("ready fallback remote")
            invokeTrade("ready", true)
        end)
        if not ok then log("ready error:", err) end
        ready_inflight = false
    end)
end

local function fireNice(button, done)
    if nice_inflight then return end
    nice_inflight = true
    log("nice click")
    task.spawn(function()
        local ok, err = pcall(function()
            if clickActivated(button) then return end
            log("nice fallback: destroy TradeDone")
            done:Destroy()
        end)
        if not ok then log("nice error:", err) end
        nice_inflight = false
    end)
end

-- WinterHub ----------------------------------------------------------------

local whFile = LocalPlayer.Name .. "_winteraddons.json"
local whLastWrite = 0

local function writeWinterhub(force)
    if not CONFIG.WINTERHUB.enabled then return end

    local nowClock = os.clock()
    if not force and nowClock - whLastWrite < CONFIG.WINTERHUB.heartbeat then
        return
    end

    local status
    if not hud_ready then
        -- Do not report "completed" before PlayerGui.RollBrawl.HUD exists;
        -- WinterHub would hop an account that is still loading.
        status = "active"
    elseif error_latched then
        status = "error"
    elseif completed_latched then
        status = "completed"
    elseif state == "WAIT_REQUEST"
        and not visible(getRequest())
        and not visible(getTrade())
        and nowClock - last_activity > CONFIG.WINTERHUB.idle_hop_seconds then
        completed_latched = true
        status = "completed"
    else
        status = "active"
    end

    local payload = {
        status = status,
        ts = os.time(),
        count = trade_count,
        -- The result card exposes tier/percentage only; item names are not
        -- available in the current evidence, so keep this contract array empty
        -- instead of inventing names.
        items = {},
    }

    local ok = pcall(function()
        writefile(whFile, game:GetService("HttpService"):JSONEncode(payload))
    end)
    if ok then
        whLastWrite = nowClock
    else
        log("winterhub write failed; retrying next poll")
    end
end

-- State helpers ------------------------------------------------------------

local function resetAccept()
    accept_attempts = 0
    accept_last_click = 0
    accept_deadline = os.clock() + CONFIG.TRADE_OPEN_TIMEOUT
end

local function resetReady()
    ready_attempts = 0
    ready_last_click = 0
    ready_deadline = os.clock() + CONFIG.READY_TOTAL_TIMEOUT
    last_status = ""
end

local function resetNice()
    nice_attempts = 0
    nice_last_click = 0
    nice_deadline = os.clock() + CONFIG.NICE_TIMEOUT
end

-- Steps --------------------------------------------------------------------

local function stepAccept()
    local trade = getTrade()
    if visible(trade) then
        state = "READY"
        resetReady()
        return
    end

    local nowClock = os.clock()
    if nowClock > accept_deadline then
        log("accept timeout")
        error_latched = true
        state = "WAIT_REQUEST"
        return
    end

    local request = getRequest()
    local button = getAcceptButton()
    if button
        and not accept_inflight
        and nowClock - accept_last_click >= CONFIG.ACCEPT_RETRY
        and accept_attempts < CONFIG.ACCEPT_MAX_ATTEMPTS then
        accept_attempts = accept_attempts + 1
        accept_last_click = nowClock
        fireAccept(button, request)
    end
end

local function stepReady()
    local trade = getTrade()
    if not visible(trade) then
        log("trade closed without TradeDone")
        state = "WAIT_REQUEST"
        return
    end

    local nowClock = os.clock()
    if nowClock > ready_deadline then
        log("trade timeout; asking WinterHub for a rejoin")
        error_latched = true
        state = "WAIT_REQUEST"
        return
    end

    local ready, label, statusLabel = getReadyParts(trade)
    local readyText = label and label.Text or ""
    local statusText = statusLabel and statusLabel.Text or ""

    if statusText ~= last_status then
        last_status = statusText
        if string.find(statusText, "CHANGED THEIR OFFER", 1, true) then
            log("partner changed offer; reset ready retries")
            ready_attempts = 0
            ready_last_click = 0
        end
    end

    -- BOTH READY is a countdown, not an action prompt.
    if string.find(statusText, "BOTH READY", 1, true) then return end

    -- NOT READY means the local player is already marked ready.
    if readyText ~= "READY" then return end

    if not ready_inflight
        and nowClock - ready_last_click >= CONFIG.READY_RETRY
        and ready_attempts < CONFIG.READY_MAX_ATTEMPTS then
        ready_attempts = ready_attempts + 1
        ready_last_click = nowClock
        fireReady(ready)
    end
end

local function stepNice()
    local done = getDone()
    if not done then
        if pending_completion then
            trade_count = trade_count + 1
            pending_completion = false
            log("trade complete; count=" .. tostring(trade_count))
            if CONFIG.MAX_TRADES > 0 and trade_count >= CONFIG.MAX_TRADES then
                log("MAX_TRADES reached; stopping")
                running = false
            end
        end
        state = "WAIT_REQUEST"
        last_activity = os.clock()
        return
    end

    local button = getNiceButton(done)
    local nowClock = os.clock()

    if button
        and not nice_inflight
        and nowClock - nice_last_click >= CONFIG.NICE_RETRY
        and nice_attempts < CONFIG.NICE_MAX_ATTEMPTS then
        nice_attempts = nice_attempts + 1
        nice_last_click = nowClock
        fireNice(button, done)
    elseif nowClock > nice_deadline then
        log("nice stuck; asking WinterHub for a rejoin")
        error_latched = true
        state = "WAIT_REQUEST"
    end
end

local function step()
    local request = getRequest()
    local trade = getTrade()
    local done = getDone()

    local requestVisible = visible(request)
    local tradeVisible = visible(trade)
    local nowClock = os.clock()

    if getHud() and not hud_ready then
        hud_ready = true
        last_activity = nowClock
        log("HUD ready")
    end

    -- Clear latches only on a real new request/trade, not on every poll.
    if requestVisible and not last_request_visible then
        last_activity = nowClock
        completed_latched = false
        error_latched = false
    end
    if tradeVisible and not last_trade_visible then
        last_activity = nowClock
        completed_latched = false
        error_latched = false
    end
    if not tradeVisible and last_trade_visible then
        last_activity = nowClock
    end
    last_request_visible = requestVisible
    last_trade_visible = tradeVisible

    if done then
        pending_completion = true
        last_activity = nowClock
    end

    if state == "WAIT_REQUEST" then
        if done then
            state = "NICE"
            resetNice()
        elseif requestVisible and getAcceptButton() then
            state = "ACCEPT"
            resetAccept()
        elseif tradeVisible then
            state = "READY"
            resetReady()
        end
    elseif state == "ACCEPT" then
        stepAccept()
    elseif state == "READY" then
        if done then
            state = "NICE"
            resetNice()
        else
            stepReady()
        end
    elseif state == "NICE" then
        stepNice()
    end
end

-- Main loop ----------------------------------------------------------------

log("starting | state=" .. state .. " | winterhub=" .. tostring(CONFIG.WINTERHUB.enabled))
pcall(writeWinterhub, true)

task.spawn(function()
    while running do
        local ok, err = pcall(step)
        if not ok then log("step error:", err) end
        pcall(writeWinterhub)
        task.wait(CONFIG.POLL)
    end
end)
