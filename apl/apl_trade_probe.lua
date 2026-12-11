--[[
    APL Trade Probe - Anime Pixel Legends (place 127888232241302)
    Version 0.1.2

    READ-ONLY diagnostic. It never clicks a button, never fires a remote and
    never changes trade behavior. It records the evidence the AutoTrade build
    is missing:

      1. UI transitions under HUD.TradeRequest, HUD.Trade and HUD.TradeDone.
      2. The player's own clicks on trade buttons (Activated/MouseButton1Click).
      3. Outgoing FireServer / InvokeServer calls with their arguments.

    Output: apl_trade_probe_<session>.jsonl in the executor workspace.
    SAVE writes on demand; the probe also autosaves every 20 seconds.
    COPY puts a summary plus the last 30 events on the clipboard.
]]

local CONFIG = {
    VERSION = "0.1.2",
    CAPTURE_UI = true,
    CAPTURE_CLICKS = true,
    CAPTURE_REMOTES = true,
    MAX_EVENTS = 30000,
    AUTOSAVE_SECONDS = 20,
    REMOTE_WINDOW_SECONDS = 8,
    MAX_ARG_DEPTH = 2,
    MAX_TABLE_KEYS = 20,
    MAX_STRING = 160,
    HUD_SCREEN_GUI = "RollBrawl",
    HUD_NAME = "HUD",
    ROOT_NAMES = { TradeRequest = true, Trade = true, TradeDone = true },
}

-- Loader opt-out: set getgenv().APL_PROBE_NO_REMOTE_HOOK = true before running
-- if the game reacts badly to the __namecall hook. UI/click capture still works.
if getgenv and getgenv().APL_PROBE_NO_REMOTE_HOOK then
    CONFIG.CAPTURE_REMOTES = false
end

-- Runtime helpers -----------------------------------------------------------

local function run(fn)
    if task and task.spawn then return task.spawn(fn) end
    if spawn then return spawn(fn) end
    return coroutine.wrap(fn)()
end

local function sleep(seconds)
    if task and task.wait then return task.wait(seconds) end
    return wait(seconds)
end

local startClock = os.clock()

local function now()
    return os.clock() - startClock
end

local function stamp()
    return math.floor(now() * 1000) / 1000
end

local function truncate(value, limit)
    local text = tostring(value)
    if #text > limit then
        return text:sub(1, limit) .. "..."
    end
    return text
end

local Players = game:GetService("Players")
local player = Players.LocalPlayer
while not player do
    sleep(0.25)
    player = Players.LocalPlayer
end

if getgenv then
    local guardKey = "__apl_trade_probe_" .. tostring(player.UserId or 0)
    if getgenv()[guardKey] then
        return print("[APL probe] already running for this account")
    end
    getgenv()[guardKey] = true
end

local function className(instance)
    local ok, class = pcall(function() return instance.ClassName end)
    if ok then return class end
    return type(instance)
end

local function getPath(instance)
    local ok, path = pcall(function() return instance:GetFullName() end)
    if ok and path then return path end
    return tostring(instance)
end

local function isInstance(value)
    if typeof then
        local ok, kind = pcall(typeof, value)
        if ok and kind == "Instance" then return true end
    end
    if type(value) ~= "userdata" then return false end
    return pcall(function() return value.ClassName end)
end

local function describe(value, depth)
    depth = depth or 0
    if value == nil then return nil end

    local valueType = type(value)
    if valueType == "boolean" or valueType == "number" then return value end
    if valueType == "string" then return truncate(value, CONFIG.MAX_STRING) end

    if isInstance(value) then
        local out = { class = className(value), path = getPath(value) }
        pcall(function()
            out.name = value.Name
            if value:IsA("TextLabel") or value:IsA("TextButton") then
                out.text = truncate(value.Text, 80)
            end
            if value:IsA("GuiObject") then
                out.visible = value.Visible
                out.active = value.Active
            end
        end)
        return out
    end

    if valueType == "table" then
        if depth >= CONFIG.MAX_ARG_DEPTH then return "<table>" end
        local length = #value
        if length > 0 then
            local out = { __array = true }
            for index = 1, math.min(length, CONFIG.MAX_TABLE_KEYS) do
                out[index] = describe(value[index], depth + 1)
            end
            if length > CONFIG.MAX_TABLE_KEYS then out.truncated = length end
            return out
        end
        local out = {}
        local count = 0
        for key, item in pairs(value) do
            count = count + 1
            if count > CONFIG.MAX_TABLE_KEYS then
                out.truncated = true
                break
            end
            out[tostring(key)] = describe(item, depth + 1)
        end
        return out
    end

    return truncate(tostring(value), CONFIG.MAX_STRING)
end

local function escapeJson(text)
    text = tostring(text)
    text = text:gsub("\\", "\\\\")
    text = text:gsub('"', '\\"')
    text = text:gsub("\n", "\\n")
    text = text:gsub("\r", "\\r")
    text = text:gsub("\t", "\\t")
    text = text:gsub("%c", function(character)
        return string.format("\\u%04x", string.byte(character))
    end)
    return text
end

local function encode(value)
    local valueType = type(value)
    if value == nil then return "null" end
    if valueType == "boolean" then
        if value then return "true" end
        return "false"
    end
    if valueType == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            return "null"
        end
        return tostring(value)
    end
    if valueType == "string" then
        return '"' .. escapeJson(value) .. '"'
    end
    if valueType == "table" then
        local parts = {}
        if value.__array then
            for index = 1, #value do
                parts[#parts + 1] = encode(value[index])
            end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        for key, item in pairs(value) do
            if type(key) ~= "string" or key:sub(1, 2) ~= "__" then
                parts[#parts + 1] = '"' .. escapeJson(key) .. '":' .. encode(item)
            end
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return '"' .. escapeJson(tostring(value)) .. '"'
end

-- Event buffer --------------------------------------------------------------

local events, head, tail, dropped = {}, 1, 0, 0
local dirty = false
local save
local tradeDoneSaveScheduled = false

local function eventCount()
    return tail - head + 1
end

local function push(event)
    event.t = event.t or stamp()
    if CONFIG.MAX_EVENTS > 0 and eventCount() >= CONFIG.MAX_EVENTS then
        events[head] = nil
        head = head + 1
        dropped = dropped + 1
    end
    tail = tail + 1
    events[tail] = event
    dirty = true

    -- Persist shortly after a completion even if the overlay is unreachable.
    if event.k == "ui" and event.a == "added" and type(event.p) == "string"
        and event.p:sub(-9) == "TradeDone" and not tradeDoneSaveScheduled then
        tradeDoneSaveScheduled = true
        run(function()
            sleep(1)
            if save then save(false) end
            tradeDoneSaveScheduled = false
        end)
    end
end

-- Watch state ---------------------------------------------------------------

local watched = {}
local watchedRoots = {}
local watchedHud = nil
local playerGui = nil
local lastPath = setmetatable({}, { __mode = "k" })
local lastProps = setmetatable({}, { __mode = "k" })
local clickBound = setmetatable({}, { __mode = "k" })
local tradeWindowUntil = 0
local remoteHookInstalled = false
local oldNamecall = nil
local lastState = nil

local function markTradeWindow()
    tradeWindowUntil = now() + CONFIG.REMOTE_WINDOW_SECONDS
end

local function inTradeWindow()
    return now() <= tradeWindowUntil
end

local REMOTE_KEYWORDS = { "trade", "ready", "offer", "accept", "decline", "confirm", "nice" }

local function remoteRelevant(text)
    text = string.lower(tostring(text or ""))
    for _, keyword in ipairs(REMOTE_KEYWORDS) do
        if string.find(text, keyword, 1, true) then return true end
    end
    return false
end

-- Remote capture ------------------------------------------------------------

local remoteQueue = {}

-- Called from inside the __namecall hook. Keep it to table operations only:
-- GetFullName/IsA and argument serialization happen in the worker below, so
-- the game's own namecalls are never nested inside our hook.
local function enqueueRemote(method, target, ...)
    remoteQueue[#remoteQueue + 1] = {
        method = method,
        target = target,
        args = table.pack(...),
        argc = select("#", ...),
    }
end

local function processRemote(item)
    if not CONFIG.CAPTURE_REMOTES then return end

    local target = item.target
    local name, path, class = "?", "?", "?"
    pcall(function() name = target.Name end)
    pcall(function() path = target:GetFullName() end)
    pcall(function() class = target.ClassName end)

    if not inTradeWindow() and not remoteRelevant(name .. " " .. path) then
        return
    end

    local args = { __array = true }
    for index = 1, math.min(item.argc, 12) do
        local described = describe(item.args[index], 1)
        args[index] = described == nil and "<nil>" or described
    end

    push({
        k = "remote",
        m = item.method,
        tg = name,
        tp = path,
        tc = class,
        argc = item.argc,
        args = args,
    })
    markTradeWindow()
end

local function installRemoteHook()
    if remoteHookInstalled or not CONFIG.CAPTURE_REMOTES then
        return remoteHookInstalled
    end

    local namecallMethod = getnamecallmethod

    local function replacement(self, ...)
        local method = namecallMethod and namecallMethod() or nil
        if method == "FireServer" or method == "InvokeServer" then
            pcall(enqueueRemote, method, self, ...)
        end
        return oldNamecall(self, ...)
    end

    local function viaHookMetamethod()
        local fn = replacement
        if newcclosure then fn = newcclosure(fn) end
        oldNamecall = hookmetamethod(game, "__namecall", fn)
        if not oldNamecall then error("hookmetamethod returned no original") end
    end

    local function viaRawMetatable()
        local metatable = getrawmetatable(game)
        oldNamecall = metatable.__namecall
        if not oldNamecall then error("game metatable has no __namecall") end
        if setreadonly then setreadonly(metatable, false) end
        local fn = replacement
        if newcclosure then fn = newcclosure(fn) end
        metatable.__namecall = fn
        if setreadonly then setreadonly(metatable, true) end
    end

    local ok = false
    if hookmetamethod then
        ok = pcall(viaHookMetamethod)
    end
    if not ok or not oldNamecall then
        ok = pcall(viaRawMetatable)
    end

    remoteHookInstalled = ok and oldNamecall ~= nil
    return remoteHookInstalled
end

-- UI capture ----------------------------------------------------------------

local attachClick

local function buttonLabel(button)
    local text = nil
    pcall(function()
        local label = button:FindFirstChild("Label", true)
        if label and (label:IsA("TextLabel") or label:IsA("TextButton")) then
            text = label.Text
        end
    end)
    if not text then
        pcall(function()
            for _, descendant in ipairs(button:GetDescendants()) do
                if descendant:IsA("TextLabel") and descendant.Text ~= "" then
                    text = descendant.Text
                    break
                end
            end
        end)
    end
    if text then return truncate(text, 60) end
    return nil
end

attachClick = function(button)
    if clickBound[button] then return end
    clickBound[button] = true

    local function countConnections(signal)
        if not getconnections then return nil end
        local ok, connections = pcall(getconnections, signal)
        if ok and type(connections) == "table" then return #connections end
        return nil
    end

    push({
        k = "signals",
        p = getPath(button),
        c = className(button),
        label = buttonLabel(button),
        activated = countConnections(button.Activated),
        mb1click = countConnections(button.MouseButton1Click),
        mb1down = countConnections(button.MouseButton1Down),
        inputbegan = countConnections(button.InputBegan),
    })

    local function record(kind)
        push({
            k = "click",
            a = kind,
            p = getPath(button),
            c = className(button),
            label = buttonLabel(button),
        })
        markTradeWindow()
    end

    pcall(function()
        button.Activated:Connect(function() record("Activated") end)
    end)
    pcall(function()
        button.MouseButton1Click:Connect(function() record("MouseButton1Click") end)
    end)
end

local function watchInstance(instance)
    if not instance or watched[instance] then return end
    watched[instance] = true
    lastPath[instance] = getPath(instance)
    lastProps[instance] = {}

    push({
        k = "ui",
        a = "added",
        p = lastPath[instance],
        c = className(instance),
    })
    markTradeWindow()

    local function bind(property)
        local ok, signal = pcall(function()
            return instance:GetPropertyChangedSignal(property)
        end)
        if not ok or not signal then return end

        lastProps[instance][property] = instance[property]
        pcall(function()
            signal:Connect(function()
                local oldValue = lastProps[instance][property]
                local newValue = instance[property]
                lastProps[instance][property] = newValue
                if oldValue ~= newValue then
                    lastPath[instance] = getPath(instance)
                    push({
                        k = "ui",
                        a = "changed",
                        p = lastPath[instance],
                        c = className(instance),
                        pr = property,
                        o = describe(oldValue, 1),
                        n = describe(newValue, 1),
                    })
                    markTradeWindow()
                end
            end)
        end)
    end

    pcall(function()
        if instance:IsA("GuiObject") then
            bind("Visible")
            bind("Active")
        end
        if instance:IsA("TextLabel") or instance:IsA("TextButton") then
            bind("Text")
        end
    end)

    if CONFIG.CAPTURE_CLICKS then
        pcall(function()
            if instance:IsA("GuiButton") then attachClick(instance) end
        end)
    end
end

local function markRemoved(instance)
    if not watched[instance] then return end
    push({
        k = "ui",
        a = "removed",
        p = lastPath[instance] or getPath(instance),
        c = className(instance),
    })
    markTradeWindow()
    watched[instance] = nil
end

local function watchRoot(root)
    if watchedRoots[root] then return end
    watchedRoots[root] = true

    watchInstance(root)
    pcall(function()
        for _, descendant in ipairs(root:GetDescendants()) do
            watchInstance(descendant)
        end
    end)
    pcall(function()
        root.DescendantAdded:Connect(function(descendant)
            watchInstance(descendant)
        end)
        root.DescendantRemoved:Connect(function(descendant)
            markRemoved(descendant)
        end)
    end)
end

local function getHud()
    if not playerGui then return nil end
    local screen = playerGui:FindFirstChild(CONFIG.HUD_SCREEN_GUI)
    if not screen then return nil end
    return screen:FindFirstChild(CONFIG.HUD_NAME)
end

local function sampleState()
    if not playerGui then return end
    local hud = getHud()
    if not hud then return end

    local request = hud:FindFirstChild("TradeRequest")
    local trade = hud:FindFirstChild("Trade")
    local done = hud:FindFirstChild("TradeDone")

    local readyText, statusText, cardsText = "-", "-", "-"
    if trade then
        local panel = trade:FindFirstChild("panel")
        if panel then
            local ready = panel:FindFirstChild("Ready")
            if ready then
                local label = ready:FindFirstChild("Label")
                if label and label:IsA("TextLabel") then
                    readyText = label.Text
                end
            end
            local status = panel:FindFirstChild("TradeStatus")
            if status and status:IsA("TextLabel") then
                statusText = status.Text
            end
            local cards = {}
            for _, child in ipairs(panel:GetChildren()) do
                if child.Name == "card" then
                    local cardLabel = child:FindFirstChild("Label")
                    local check = child:FindFirstChild("i_check")
                    cards[#cards + 1] = (cardLabel and truncate(cardLabel.Text, 24) or "?")
                        .. "=" .. (check and tostring(check.Visible) or "?")
                end
            end
            if #cards > 0 then cardsText = table.concat(cards, ";") end
        end
    end

    local state = table.concat({
        request and request.Visible and "req" or "-",
        trade and trade.Visible and "trade" or "-",
        done and done.Visible and "done" or "-",
        truncate(readyText, 40),
        truncate(statusText, 80),
        cardsText,
    }, "|")

    if state ~= lastState then
        lastState = state
        push({ k = "state", s = state })
    end
end

local function attachHud(hud)
    if watchedHud == hud then return end
    watchedHud = hud

    local function check(child)
        if CONFIG.ROOT_NAMES[child.Name] then watchRoot(child) end
    end

    for _, child in ipairs(hud:GetChildren()) do
        check(child)
    end

    hud.ChildAdded:Connect(check)
    hud.ChildRemoved:Connect(function(child)
        if CONFIG.ROOT_NAMES[child.Name] then
            markRemoved(child)
            watchedRoots[child] = nil
        end
    end)
end

-- Overlay and export --------------------------------------------------------

local statusLabel, statsLabel
local statusText = "starting"

local function setStatus(text)
    statusText = tostring(text)
    if statusLabel then statusLabel.Text = statusText end
end

local function refreshOverlay()
    if not statsLabel then return end
    statsLabel.Text = string.format(
        "events %d | dropped %d | hook %s",
        eventCount(),
        dropped,
        remoteHookInstalled and "on" or "off"
    )
end

local fileName = "apl_trade_probe_" .. os.date("%Y%m%d_%H%M%S") .. ".jsonl"

save = function(manual)
    if not writefile then
        setStatus("writefile unavailable; use COPY")
        return false
    end

    local meta = {
        version = CONFIG.VERSION,
        placeId = game.PlaceId,
        player = player and player.Name or "?",
        userId = player and player.UserId or 0,
        savedAt = os.time(),
        events = eventCount(),
        dropped = dropped,
        hook = remoteHookInstalled,
        executor = "unknown",
    }
    if identifyexecutor then
        local ok, name = pcall(identifyexecutor)
        if ok and name then meta.executor = tostring(name) end
    end

    local lines = { encode(meta) }
    for index = head, tail do
        lines[#lines + 1] = encode(events[index])
    end

    local ok, err = pcall(writefile, fileName, table.concat(lines, "\n"))
    if ok then
        dirty = false
        if manual then
            setStatus("saved " .. fileName .. " (" .. eventCount() .. " events)")
        end
    else
        setStatus("save failed: " .. tostring(err))
    end
    return ok
end

local function copySummary()
    if not setclipboard then
        setStatus("setclipboard unavailable")
        return
    end

    local lines = {}
    lines[1] = string.format(
        "APL probe %s | place %s | player %s | events %d | dropped %d",
        CONFIG.VERSION,
        tostring(game.PlaceId),
        player and player.Name or "?",
        eventCount(),
        dropped
    )

    local first = head
    if eventCount() > 500 then
        first = math.max(head, tail - 29)
    end
    for index = first, tail do
        lines[#lines + 1] = encode(events[index])
    end

    local ok = pcall(setclipboard, table.concat(lines, "\n"))
    if ok then
        if eventCount() > 500 then
            setStatus("copied header + last 30 events")
        else
            setStatus("copied all events")
        end
    else
        setStatus("clipboard copy failed")
    end
end

local function clearEvents()
    events, head, tail, dropped = {}, 1, 0, 0
    dirty = false
    setStatus("buffer cleared")
end

if getgenv then
    getgenv().APLProbe = {
        save = function() return save(true) end,
        copy = copySummary,
        clear = clearEvents,
        count = function() return eventCount() end,
        file = fileName,
        status = function() return statusText end,
    }
end

local overlayGui
local miniButton

local function buildOverlay(guiParent)
    if overlayGui then return end

    local ok, err = pcall(function()
        overlayGui = Instance.new("ScreenGui")
        overlayGui.Name = "APLTradeProbe"
        overlayGui.ResetOnSpawn = false
        overlayGui.IgnoreGuiInset = true
        overlayGui.DisplayOrder = 999999
        overlayGui.Parent = guiParent

        miniButton = Instance.new("TextButton")
        miniButton.Name = "Mini"
        miniButton.Size = UDim2.new(0, 48, 0, 48)
        miniButton.Position = UDim2.new(0, 96, 0, 8)
        miniButton.BackgroundColor3 = Color3.fromRGB(16, 18, 24)
        miniButton.BackgroundTransparency = 0.05
        miniButton.BorderSizePixel = 0
        miniButton.Font = Enum.Font.Code
        miniButton.TextSize = 14
        miniButton.TextColor3 = Color3.fromRGB(120, 210, 255)
        miniButton.Text = "APL"
        miniButton.Visible = false
        miniButton.Parent = overlayGui

        local miniCorner = Instance.new("UICorner")
        miniCorner.CornerRadius = UDim.new(0, 8)
        miniCorner.Parent = miniButton

        local frame = Instance.new("Frame")
        frame.Name = "Panel"
        frame.Size = UDim2.new(0, 360, 0, 146)
        frame.Position = UDim2.new(0, 96, 0.30, 0)
        frame.BackgroundColor3 = Color3.fromRGB(16, 18, 24)
        frame.BackgroundTransparency = 0.05
        frame.BorderSizePixel = 0
        frame.Active = true
        frame.Parent = overlayGui

        local corner = Instance.new("UICorner")
        corner.CornerRadius = UDim.new(0, 8)
        corner.Parent = frame

        local stroke = Instance.new("UIStroke")
        stroke.Color = Color3.fromRGB(70, 180, 255)
        stroke.Thickness = 1
        stroke.Transparency = 0.4
        stroke.Parent = frame

        local title = Instance.new("TextLabel")
        title.Name = "Title"
        title.Size = UDim2.new(1, -44, 0, 22)
        title.Position = UDim2.new(0, 8, 0, 4)
        title.BackgroundTransparency = 1
        title.Font = Enum.Font.Code
        title.TextSize = 13
        title.TextColor3 = Color3.fromRGB(120, 210, 255)
        title.TextXAlignment = Enum.TextXAlignment.Left
        title.Text = "APL TRADE PROBE v" .. CONFIG.VERSION .. "  [drag]"
        title.Active = true
        title.Parent = frame

        local hideButton = Instance.new("TextButton")
        hideButton.Name = "Hide"
        hideButton.Size = UDim2.new(0, 22, 0, 22)
        hideButton.Position = UDim2.new(1, -26, 0, 2)
        hideButton.BackgroundColor3 = Color3.fromRGB(60, 30, 30)
        hideButton.BorderSizePixel = 0
        hideButton.Font = Enum.Font.Code
        hideButton.TextSize = 12
        hideButton.TextColor3 = Color3.fromRGB(255, 200, 200)
        hideButton.Text = "X"
        hideButton.Parent = frame

        local hideCorner = Instance.new("UICorner")
        hideCorner.CornerRadius = UDim.new(0, 6)
        hideCorner.Parent = hideButton

        hideButton.MouseButton1Click:Connect(function()
            frame.Visible = false
            miniButton.Visible = true
        end)
        miniButton.MouseButton1Click:Connect(function()
            frame.Visible = true
            miniButton.Visible = false
        end)

        statusLabel = Instance.new("TextLabel")
        statusLabel.Name = "Status"
        statusLabel.Size = UDim2.new(1, -16, 0, 18)
        statusLabel.Position = UDim2.new(0, 8, 0, 26)
        statusLabel.BackgroundTransparency = 1
        statusLabel.Font = Enum.Font.Code
        statusLabel.TextSize = 11
        statusLabel.TextColor3 = Color3.fromRGB(235, 235, 240)
        statusLabel.TextXAlignment = Enum.TextXAlignment.Left
        statusLabel.TextTruncate = Enum.TextTruncate.AtEnd
        statusLabel.Text = statusText
        statusLabel.Parent = frame

        statsLabel = Instance.new("TextLabel")
        statsLabel.Name = "Stats"
        statsLabel.Size = UDim2.new(1, -16, 0, 18)
        statsLabel.Position = UDim2.new(0, 8, 0, 44)
        statsLabel.BackgroundTransparency = 1
        statsLabel.Font = Enum.Font.Code
        statsLabel.TextSize = 11
        statsLabel.TextColor3 = Color3.fromRGB(150, 220, 150)
        statsLabel.TextXAlignment = Enum.TextXAlignment.Left
        statsLabel.Text = "events 0"
        statsLabel.Parent = frame

        local hint = Instance.new("TextLabel")
        hint.Size = UDim2.new(1, -16, 0, 16)
        hint.Position = UDim2.new(0, 8, 0, 62)
        hint.BackgroundTransparency = 1
        hint.Font = Enum.Font.Code
        hint.TextSize = 10
        hint.TextColor3 = Color3.fromRGB(150, 150, 160)
        hint.TextXAlignment = Enum.TextXAlignment.Left
        hint.Text = "read-only | X hides | APL button restores"
        hint.Parent = frame

        local function makeButton(text, x, width)
            local button = Instance.new("TextButton")
            button.Size = UDim2.new(0, width, 0, 30)
            button.Position = UDim2.new(0, x, 1, -38)
            button.BackgroundColor3 = Color3.fromRGB(38, 44, 56)
            button.BorderSizePixel = 0
            button.Font = Enum.Font.Code
            button.TextSize = 13
            button.TextColor3 = Color3.fromRGB(235, 235, 240)
            button.Text = text
            button.AutoButtonColor = true
            button.Parent = frame

            local buttonCorner = Instance.new("UICorner")
            buttonCorner.CornerRadius = UDim.new(0, 6)
            buttonCorner.Parent = button
            return button
        end

        local saveButton = makeButton("SAVE", 8, 110)
        saveButton.MouseButton1Click:Connect(function() save(true) end)

        local copyButton = makeButton("COPY", 122, 110)
        copyButton.MouseButton1Click:Connect(copySummary)

        local clearButton = makeButton("CLEAR", 236, 110)
        clearButton.MouseButton1Click:Connect(clearEvents)

        local dragging, dragStart, startPosition
        title.InputBegan:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1
                or input.UserInputType == Enum.UserInputType.Touch then
                dragging = true
                dragStart = input.Position
                startPosition = frame.Position
            end
        end)
        title.InputChanged:Connect(function(input)
            if not dragging then return end
            if input.UserInputType == Enum.UserInputType.MouseMovement
                or input.UserInputType == Enum.UserInputType.Touch then
                local delta = input.Position - dragStart
                frame.Position = UDim2.new(
                    startPosition.X.Scale,
                    startPosition.X.Offset + delta.X,
                    startPosition.Y.Scale,
                    startPosition.Y.Offset + delta.Y
                )
            end
        end)
        title.InputEnded:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1
                or input.UserInputType == Enum.UserInputType.Touch then
                dragging = false
            end
        end)
    end)

    if not ok then
        overlayGui = nil
        miniButton = nil
        statusLabel = nil
        statsLabel = nil
        print("[APL probe] overlay failed: " .. tostring(err))
    end
end

-- Startup -------------------------------------------------------------------

print("[APL probe] v" .. CONFIG.VERSION .. " starting for " .. tostring(player.Name))
print("[APL probe] caps: getconnections=" .. tostring(getconnections ~= nil)
    .. " firesignal=" .. tostring(firesignal ~= nil)
    .. " hookmetamethod=" .. tostring(hookmetamethod ~= nil)
    .. " writefile=" .. tostring(writefile ~= nil)
    .. " setclipboard=" .. tostring(setclipboard ~= nil))
print("[APL probe] console: getgenv().APLProbe.save() | file: " .. fileName)
print("[APL probe] remote capture requested: " .. tostring(CONFIG.CAPTURE_REMOTES))
installRemoteHook()
print("[APL probe] remote hook: " .. tostring(remoteHookInstalled))

run(function()
    while true do
        local item = table.remove(remoteQueue, 1)
        if item then
            pcall(processRemote, item)
        else
            sleep(0.05)
        end
    end
end)

run(function()
    while not playerGui do
        playerGui = player:FindFirstChild("PlayerGui")
        if not playerGui then sleep(0.5) end
    end
    buildOverlay(playerGui)
    setStatus(remoteHookInstalled and "ready (remote hook on)" or "ready (remote hook OFF)")
end)

run(function()
    while true do
        if playerGui then
            local hud = getHud()
            if hud then attachHud(hud) end
            sampleState()
        end
        refreshOverlay()
        sleep(0.5)
    end
end)

run(function()
    while true do
        sleep(CONFIG.AUTOSAVE_SECONDS)
        if dirty and eventCount() > 0 then
            save(false)
        end
    end
end)
