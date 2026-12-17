--[[
    Brookhaven Premium Ad Bypass
    For Delta / Android executors (and other Luau executors)
    Goal: bypass the rewarded-ad gate and claim all available premium reward items.

    Usage (after pushing to your repo):
    loadstring(game:HttpGet("https://raw.githubusercontent.com/oedarkwebkiller/brookhaven-premium-ads-bypassing/main/brookhaven_premium_ad_bypass.lua"))()
]]

local Players          = game:GetService("Players")
local ReplicatedStorage= game:GetService("ReplicatedStorage")
local TweenService     = game:GetService("TweenService")
local HttpService      = game:GetService("HttpService")
local RunService       = game:GetService("RunService")
local StarterGui       = game:GetService("StarterGui")

local LP = Players.LocalPlayer

local CONFIG = {
    AutoClaim          = false,
    AutoClaimInterval  = 8,      -- seconds between sweep attempts
    ClaimDelay         = 0.15,   -- delay between individual claim attempts
    Verbose            = true,   -- print discoveries/actions to console
    MaxPassesPerSweep  = 2,      -- how many times to retry each candidate per sweep
    UIEnabled          = true,
}

-- ─────────────────────────────────────────────────────────────────────────────
-- State
-- ─────────────────────────────────────────────────────────────────────────────
local State = {
    Running        = true,
    AutoLoop       = nil,
    ClaimedKeys    = {},   -- dedupe: key -> os.clock()
    Discovered     = {
        Remotes    = {},   -- {Instance}
        RewardIds  = {},   -- {string}
        AdButtons  = {},   -- {GuiButton}
    },
    Stats = {
        Sweeps     = 0,
        Attempts   = 0,
        Fires      = 0,
        Errors     = 0,
    },
}

-- ─────────────────────────────────────────────────────────────────────────────
-- Utils
-- ─────────────────────────────────────────────────────────────────────────────
local function log(...)
    if CONFIG.Verbose then
        print("[BH-AD-BYPASS]", ...)
    end
end

local function warnf(...)
    warn("[BH-AD-BYPASS]", ...)
end

local function notify(title, text, duration)
    pcall(function()
        StarterGui:SetCore("SendNotification", {
            Title = title,
            Text = text,
            Duration = duration or 4,
        })
    end)
end

local function safeWait(seconds)
    local t = os.clock()
    while os.clock() - t < seconds do
        RunService.Heartbeat:Wait()
    end
end

local function isRemote(obj)
    return obj and (obj:IsA("RemoteEvent") or obj:IsA("RemoteFunction"))
end

local function lower(s)
    return string.lower(tostring(s or ""))
end

local function containsAny(haystack, needles)
    local h = lower(haystack)
    for _, n in ipairs(needles) do
        if string.find(h, lower(n), 1, true) then
            return true, n
        end
    end
    return false, nil
end

local function dedupePush(list, value)
    for _, v in ipairs(list) do
        if v == value then return false end
    end
    table.insert(list, value)
    return true
end

local function getPlayerGui()
    return LP:FindFirstChildOfClass("PlayerGui") or LP:WaitForChild("PlayerGui", 10)
end

-- ─────────────────────────────────────────────────────────────────────────────
-- Remote discovery
-- ─────────────────────────────────────────────────────────────────────────────
local AD_KEYWORDS = {
    "reward", "rewarded", "ad", "ads", "advert", "video",
    "premium", "unlock", "claim", "gift", "bonus", "daily",
    "offer", "watch", "prize"
}

local AD_STRONG_KEYWORDS = {
    "rewardedad", "rewarded_ad", "rewardad", "adreward", "ad_reward",
    "claimreward", "claim_reward", "watchad", "watch_ad",
    "adcomplete", "ad_complete", "givepremium", "unlockpremium",
    "premiumreward", "premium_reward", "receiveadreward"
}

local function scoreRemoteName(name)
    local n = lower(name)
    local score = 0
    for _, kw in ipairs(AD_STRONG_KEYWORDS) do
        if string.find(n, kw, 1, true) then
            score = score + 5
        end
    end
    for _, kw in ipairs(AD_KEYWORDS) do
        if string.find(n, kw, 1, true) then
            score = score + 1
        end
    end
    -- extra bump for common Brookhaven containers
    return score
end

local function scanRemotes()
    local found = {}
    local containers = {}

    -- Common Brookhaven containers first
    local candidates = {
        ReplicatedStorage:FindFirstChild("Remotes"),
        ReplicatedStorage:FindFirstChild("RE"),
        ReplicatedStorage:FindFirstChild("Events"),
        ReplicatedStorage:FindFirstChild("RemoteEvents"),
        ReplicatedStorage:FindFirstChild("RemoteFunctions"),
        ReplicatedStorage:FindFirstChild("Comm"),
        ReplicatedStorage:FindFirstChild("Knit"),
    }
    for _, c in ipairs(candidates) do
        if c then table.insert(containers, c) end
    end
    table.insert(containers, ReplicatedStorage)

    local seen = {}
    for _, container in ipairs(containers) do
        for _, obj in ipairs(container:GetDescendants()) do
            if isRemote(obj) and not seen[obj] then
                seen[obj] = true
                local score = scoreRemoteName(obj.Name)
                -- also score by full path
                local pathScore = scoreRemoteName(obj:GetFullName())
                local total = math.max(score, pathScore)
                if total > 0 then
                    table.insert(found, {obj = obj, score = total, name = obj.Name, path = obj:GetFullName()})
                end
            end
        end
    end

    table.sort(found, function(a, b) return a.score > b.score end)

    State.Discovered.Remotes = {}
    for _, entry in ipairs(found) do
        table.insert(State.Discovered.Remotes, entry)
        log(("remote candidate [score=%d] %s (%s)"):format(entry.score, entry.path, entry.obj.ClassName))
    end

    log(("discovered %d ad/reward-related remotes"):format(#State.Discovered.Remotes))
    return State.Discovered.Remotes
end
-- ─────────────────────────────────────────────────────────────────────────────
-- Reward ID / name discovery
-- ─────────────────────────────────────────────────────────────────────────────
local function collectRewardIds()
    local ids = {}

    -- 1) Scan ReplicatedStorage for reward/premium/ad related modules or values
    for _, obj in ipairs(ReplicatedStorage:GetDescendants()) do
        local n = lower(obj.Name)
        local isRewardish = string.find(n, "reward", 1, true)
            or string.find(n, "premium", 1, true)
            or string.find(n, "aditem", 1, true)
            or string.find(n, "ad_item", 1, true)
            or string.find(n, "gift", 1, true)

        if isRewardish then
            if obj:IsA("StringValue") or obj:IsA("IntValue") or obj:IsA("NumberValue") then
                local v = tostring(obj.Value)
                if v ~= "" then dedupePush(ids, v) end
                dedupePush(ids, obj.Name)
            elseif obj:IsA("ModuleScript") then
                -- try to require module tables for keys
                local ok, mod = pcall(require, obj)
                if ok and type(mod) == "table" then
                    for k, v in pairs(mod) do
                        if type(k) == "string" then dedupePush(ids, k) end
                        if type(k) == "number" then dedupePush(ids, tostring(k)) end
                        if type(v) == "string" then dedupePush(ids, v) end
                        if type(v) == "table" then
                            if type(v.Id) == "string" or type(v.Id) == "number" then dedupePush(ids, tostring(v.Id)) end
                            if type(v.Name) == "string" then dedupePush(ids, v.Name) end
                            if type(v.Reward) == "string" then dedupePush(ids, v.Reward) end
                            if type(v.RewardId) == "string" or type(v.RewardId) == "number" then dedupePush(ids, tostring(v.RewardId)) end
                        end
                    end
                end
                dedupePush(ids, obj.Name)
            elseif obj:IsA("Folder") or obj:IsA("Configuration") then
                for _, child in ipairs(obj:GetChildren()) do
                    dedupePush(ids, child.Name)
                    if child:IsA("StringValue") or child:IsA("IntValue") or child:IsA("NumberValue") then
                        local v = tostring(child.Value)
                        if v ~= "" then dedupePush(ids, v) end
                    end
                end
            else
                dedupePush(ids, obj.Name)
            end
        end
    end

    -- 2) Scan PlayerGui for reward/ad-related buttons and labels
    local pg = getPlayerGui()
    if pg then
        for _, obj in ipairs(pg:GetDescendants()) do
            if obj:IsA("TextLabel") or obj:IsA("TextButton") or obj:IsA("TextBox") then
                local text = tostring(obj.Text or "")
                local name = tostring(obj.Name or "")
                local hit = containsAny(text, {"reward", "claim", "watch ad", "free", "premium", "unlock"})
                         or containsAny(name, {"reward", "claim", "ad", "premium", "gift"})
                if hit and #text > 0 and #text <= 60 then
                    -- don't add pure generic UI words
                    local lt = lower(text)
                    if lt ~= "claim" and lt ~= "close" and lt ~= "x" and lt ~= "ok" then
                        dedupePush(ids, text)
                    end
                end
            end
            -- capture attribute-based ids
            if obj:IsA("GuiObject") then
                local ok, attrs = pcall(function() return obj:GetAttributes() end)
                if ok and type(attrs) == "table" then
                    for k, v in pairs(attrs) do
                        local lk = lower(k)
                        if string.find(lk, "reward", 1, true) or string.find(lk, "ad", 1, true) or string.find(lk, "premium", 1, true) or string.find(lk, "item", 1, true) then
                            if type(v) == "string" or type(v) == "number" then
                                dedupePush(ids, tostring(v))
                            end
                        end
                    end
                end
            end
        end
    end

    -- 3) Scan workspace for reward-like interactables
    for _, obj in ipairs(workspace:GetDescendants()) do
        if obj:IsA("ProximityPrompt") then
            local n = lower(obj.Name .. " " .. tostring(obj.ObjectText) .. " " .. tostring(obj.ActionText))
            if string.find(n, "reward", 1, true) or string.find(n, "premium", 1, true) or string.find(n, "ad", 1, true) then
                dedupePush(ids, obj.Name)
            end
        end
    end

    State.Discovered.RewardIds = ids
    log(("discovered %d reward/premium identifiers"):format(#ids))
    for i, id in ipairs(ids) do
        if i <= 40 then log("  id:", id) end
    end
    if #ids > 40 then log(("  ... and %d more"):format(#ids - 40)) end
    return ids
end
-- ─────────────────────────────────────────────────────────────────────────────
-- Fire helpers
-- ─────────────────────────────────────────────────────────────────────────────
local function safeFireRemote(remote, ...)
    if not remote or not remote.Parent then return false, "missing" end
    local args = {...}
    local ok, err
    if remote:IsA("RemoteEvent") then
        ok, err = pcall(function()
            remote:FireServer(table.unpack(args))
        end)
    elseif remote:IsA("RemoteFunction") then
        ok, err = pcall(function()
            remote:InvokeServer(table.unpack(args))
        end)
    else
        return false, "not-remote"
    end
    if ok then
        State.Stats.Fires = State.Stats.Fires + 1
    else
        State.Stats.Errors = State.Stats.Errors + 1
    end
    return ok, err
end

local function buildArgVariants(rewardId)
    -- Many Brookhaven-style remotes take different shapes. We try a broad set.
    local variants = {}

    local function push(...)
        table.insert(variants, {...})
    end

    -- No-arg variants (some remotes just grant / refresh)
    push()
    push(true)
    push("Claim")
    push("claim")
    push("Complete")
    push("completed")
    push("Success")
    push("Give")

    if rewardId ~= nil and rewardId ~= "" then
        push(rewardId)
        push(tostring(rewardId))
        push(rewardId, true)
        push(rewardId, "Claim")
        push(rewardId, "claim")
        push(rewardId, "Complete")
        push(rewardId, "completed")
        push("Claim", rewardId)
        push("claim", rewardId)
        push("Complete", rewardId)
        push("Unlock", rewardId)
        push("unlock", rewardId)
        push("Reward", rewardId)
        push("reward", rewardId)
        push("AdReward", rewardId)
        push("Premium", rewardId)
        push("GiveReward", rewardId)

        -- Table payload variants
        push({Reward = rewardId})
        push({reward = rewardId})
        push({RewardId = rewardId})
        push({rewardId = rewardId})
        push({Id = rewardId})
        push({id = rewardId})
        push({Name = rewardId})
        push({name = rewardId})
        push({Item = rewardId})
        push({item = rewardId})
        push({Type = "Reward", Id = rewardId})
        push({Type = "Premium", Id = rewardId})
        push({Action = "Claim", Reward = rewardId})
        push({action = "claim", reward = rewardId})
        push({action = "complete", rewardId = rewardId})
        push({completed = true, reward = rewardId})
        push({adCompleted = true, rewardId = rewardId})
        push({watched = true, reward = rewardId})
        push({skipAd = true, reward = rewardId})
        push({success = true, id = rewardId})

        -- Numeric coercion
        local asNum = tonumber(rewardId)
        if asNum then
            push(asNum)
            push("Claim", asNum)
            push({RewardId = asNum})
            push({id = asNum})
        end
    end

    return variants
end

local function attemptClaimOnRemote(remote, rewardId)
    local keyBase = remote:GetFullName() .. "::" .. tostring(rewardId)
    local variants = buildArgVariants(rewardId)
    local firedAny = false

    for i, args in ipairs(variants) do
        local ok, err = safeFireRemote(remote, table.unpack(args))
        State.Stats.Attempts = State.Stats.Attempts + 1
        if ok then
            firedAny = true
            log(("fired %s with variant #%d (%d args)"):format(remote:GetFullName(), i, #args))
        end
        -- small pacing to avoid flooding remotes
        if i % 6 == 0 then
            RunService.Heartbeat:Wait()
        end
    end

    if firedAny then
        State.ClaimedKeys[keyBase] = os.clock()
    end
    return firedAny
end

local function shouldTryRemote(entry)
    if not entry or not entry.obj or not entry.obj.Parent then return false end
    -- Skip very generic remotes with low score unless name is strongly matching
    if entry.score < 2 then return false end
    return true
end
-- ─────────────────────────────────────────────────────────────────────────────
-- GUI "ad button" clicker
-- ─────────────────────────────────────────────────────────────────────────────
local function findAdButtons()
    local pg = getPlayerGui()
    local buttons = {}
    if not pg then return buttons end

    for _, obj in ipairs(pg:GetDescendants()) do
        if obj:IsA("GuiButton") and obj.Visible then
            local name = lower(obj.Name)
            local text = ""
            local ok, t = pcall(function()
                -- TextButton has Text; ImageButton may not
                return (obj:IsA("TextButton") and obj.Text) or obj.Name
            end)
            if ok and t then text = lower(t) end

            local hitName, _ = containsAny(name, {"ad", "reward", "claim", "premium", "watch", "free", "gift"})
            local hitText, _ = containsAny(text, {"watch ad", "claim", "reward", "free", "premium", "get", "unlock"})
            if hitName or hitText then
                table.insert(buttons, obj)
            end
        end
    end

    State.Discovered.AdButtons = buttons
    return buttons
end

local function clickGuiButton(btn)
    if not btn or not btn.Parent then return false end
    local ok = false

    -- firesignal if executor supports it
    if type(firesignal) == "function" then
        pcall(function()
            if btn.Activated then firesignal(btn.Activated) ok = true end
        end)
        if not ok then
            pcall(function()
                if btn.MouseButton1Click then firesignal(btn.MouseButton1Click) ok = true end
            end)
        end
    end

    -- VirtualInputManager fallback (some executors)
    if not ok and type(getconnections) == "function" then
        pcall(function()
            for _, conn in ipairs(getconnections(btn.MouseButton1Click)) do
                if conn and conn.Fire then conn:Fire() ok = true end
            end
        end)
        pcall(function()
            for _, conn in ipairs(getconnections(btn.Activated)) do
                if conn and conn.Fire then conn:Fire() ok = true end
            end
        end)
    end

    -- direct activate fallback
    if not ok then
        pcall(function()
            btn:Activate()
            ok = true
        end)
    end

    return ok
end

local function clickAdButtons()
    local buttons = findAdButtons()
    local clicked = 0
    for _, btn in ipairs(buttons) do
        if btn and btn.Parent then
            local did = clickGuiButton(btn)
            if did then
                clicked = clicked + 1
                log("clicked GUI button:", btn:GetFullName())
            end
        end
    end
    if clicked > 0 then
        log(("clicked %d ad/reward GUI buttons"):format(clicked))
    end
    return clicked
end

-- ─────────────────────────────────────────────────────────────────────────────
-- Main sweep: attempt to claim everything
-- ─────────────────────────────────────────────────────────────────────────────
local function sweep(reason)
    if not State.Running then return end
    State.Stats.Sweeps = State.Stats.Sweeps + 1
    log(("--- sweep #%d (%s) ---"):format(State.Stats.Sweeps, tostring(reason or "manual")))

    local remotes = scanRemotes()
    local ids = collectRewardIds()

    -- If we found no IDs, still try remotes with no-arg/boolean payloads
    local targets = {}
    if #ids == 0 then
        table.insert(targets, "__NO_ID__")
    else
        for _, id in ipairs(ids) do table.insert(targets, id) end
    end

    local totalFired = 0
    for _, entry in ipairs(remotes) do
        if not State.Running then break end
        if shouldTryRemote(entry) then
            for pass = 1, CONFIG.MaxPassesPerSweep do
                for _, rewardId in ipairs(targets) do
                    if not State.Running then break end
                    local rid = (rewardId == "__NO_ID__") and nil or rewardId
                    local ok = attemptClaimOnRemote(entry.obj, rid)
                    if ok then totalFired = totalFired + 1 end
                    if CONFIG.ClaimDelay and CONFIG.ClaimDelay > 0 then
                        safeWait(CONFIG.ClaimDelay)
                    end
                end
            end
        end
    end

    -- Also poke GUI buttons (some games gate claim behind a local button that fires remotes)
    local clicked = clickAdButtons()

    local summary = ("sweep done: remotes=%d ids=%d fired=%d clicked=%d attempts=%d errors=%d"):format(
        #remotes, #ids, State.Stats.Fires, clicked, State.Stats.Attempts, State.Stats.Errors
    )
    log(summary)
    notify("Brookhaven Ad Bypass", ("Sweep done. Fired %d calls, clicked %d buttons."):format(State.Stats.Fires, clicked), 4)
    return totalFired
end

local function startAuto()
    if State.AutoLoop then return end
    CONFIG.AutoClaim = true
    State.AutoLoop = task.spawn(function()
        log("auto-claim loop started")
        while State.Running and CONFIG.AutoClaim do
            local ok, err = pcall(function()
                sweep("auto")
            end)
            if not ok then
                warnf("auto sweep error:", err)
            end
            local waited = 0
            while waited < CONFIG.AutoClaimInterval do
                if not State.Running or not CONFIG.AutoClaim then break end
                safeWait(1)
                waited = waited + 1
            end
        end
        State.AutoLoop = nil
        log("auto-claim loop stopped")
    end)
end

local function stopAuto()
    CONFIG.AutoClaim = false
end

local function destroyUI()
    local pg = getPlayerGui()
    if not pg then return end
    local existing = pg:FindFirstChild("BHAdBypassUI")
    if existing then existing:Destroy() end
end
-- ─────────────────────────────────────────────────────────────────────────────
-- Small UI (Delta / mobile friendly)
-- ─────────────────────────────────────────────────────────────────────────────
local function buildUI()
    if not CONFIG.UIEnabled then return end
    local pg = getPlayerGui()
    if not pg then return end

    destroyUI()

    local gui = Instance.new("ScreenGui")
    gui.Name = "BHAdBypassUI"
    gui.ResetOnSpawn = false
    gui.IgnoreGuiInset = true
    gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    gui.Parent = pg

    local frame = Instance.new("Frame")
    frame.Name = "Main"
    frame.Size = UDim2.new(0, 300, 0, 210)
    frame.Position = UDim2.new(0, 16, 0.35, 0)
    frame.BackgroundColor3 = Color3.fromRGB(20, 20, 24)
    frame.BorderSizePixel = 0
    frame.Active = true
    frame.Draggable = true
    frame.Parent = gui

    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(0, 12)
    corner.Parent = frame

    local stroke = Instance.new("UIStroke")
    stroke.Color = Color3.fromRGB(90, 120, 255)
    stroke.Thickness = 1.5
    stroke.Parent = frame

    local title = Instance.new("TextLabel")
    title.Name = "Title"
    title.Size = UDim2.new(1, -20, 0, 36)
    title.Position = UDim2.new(0, 10, 0, 8)
    title.BackgroundTransparency = 1
    title.Text = "Brookhaven Premium Ad Bypass"
    title.TextColor3 = Color3.fromRGB(235, 235, 245)
    title.Font = Enum.Font.GothamBold
    title.TextSize = 14
    title.TextXAlignment = Enum.TextXAlignment.Left
    title.Parent = frame

    local sub = Instance.new("TextLabel")
    sub.Name = "Sub"
    sub.Size = UDim2.new(1, -20, 0, 18)
    sub.Position = UDim2.new(0, 10, 0, 38)
    sub.BackgroundTransparency = 1
    sub.Text = "Claim all premium/ad rewards (no ad watch)"
    sub.TextColor3 = Color3.fromRGB(160, 160, 180)
    sub.Font = Enum.Font.Gotham
    sub.TextSize = 11
    sub.TextXAlignment = Enum.TextXAlignment.Left
    sub.Parent = frame

    local status = Instance.new("TextLabel")
    status.Name = "Status"
    status.Size = UDim2.new(1, -20, 0, 34)
    status.Position = UDim2.new(0, 10, 0, 58)
    status.BackgroundColor3 = Color3.fromRGB(32, 32, 40)
    status.TextColor3 = Color3.fromRGB(200, 220, 255)
    status.Font = Enum.Font.Gotham
    status.TextSize = 11
    status.TextWrapped = true
    status.TextXAlignment = Enum.TextXAlignment.Left
    status.TextYAlignment = Enum.TextYAlignment.Top
    status.Text = "Ready. Press Claim All to scan and fire reward remotes."
    status.Parent = frame
    local statusCorner = Instance.new("UICorner")
    statusCorner.CornerRadius = UDim.new(0, 8)
    statusCorner.Parent = status
    local pad = Instance.new("UIPadding")
    pad.PaddingLeft = UDim.new(0, 8)
    pad.PaddingTop = UDim.new(0, 6)
    pad.PaddingRight = UDim.new(0, 8)
    pad.Parent = status

    local function makeButton(text, y, color)
        local btn = Instance.new("TextButton")
        btn.Size = UDim2.new(0.5, -14, 0, 34)
        btn.Position = UDim2.new(0, 10 + (y % 2) * 145, 0, 102 + math.floor(y / 2) * 40)
        btn.BackgroundColor3 = color
        btn.TextColor3 = Color3.fromRGB(245, 245, 250)
        btn.Font = Enum.Font.GothamBold
        btn.TextSize = 12
        btn.Text = text
        btn.AutoButtonColor = true
        btn.Parent = frame
        local c = Instance.new("UICorner")
        c.CornerRadius = UDim.new(0, 8)
        c.Parent = btn
        return btn
    end

    local claimBtn = makeButton("Claim All", 0, Color3.fromRGB(70, 110, 255))
    local autoBtn  = makeButton("Auto: OFF", 1, Color3.fromRGB(60, 60, 75))
    local scanBtn  = makeButton("Rescan", 2, Color3.fromRGB(60, 60, 75))
    local closeBtn = makeButton("Close", 3, Color3.fromRGB(170, 60, 70))

    local footer = Instance.new("TextLabel")
    footer.Size = UDim2.new(1, -20, 0, 16)
    footer.Position = UDim2.new(0, 10, 1, -22)
    footer.BackgroundTransparency = 1
    footer.Text = "Delta/Android safe • fires discovered reward remotes"
    footer.TextColor3 = Color3.fromRGB(120, 120, 140)
    footer.Font = Enum.Font.Gotham
    footer.TextSize = 10
    footer.TextXAlignment = Enum.TextXAlignment.Left
    footer.Parent = frame

    local function setStatus(text)
        status.Text = text
    end

    claimBtn.MouseButton1Click:Connect(function()
        setStatus("Scanning and claiming...")
        task.spawn(function()
            local ok, err = pcall(function() sweep("manual-ui") end)
            if ok then
                setStatus(("Done. Sweeps:%d Fires:%d Attempts:%d Errors:%d"):format(
                    State.Stats.Sweeps, State.Stats.Fires, State.Stats.Attempts, State.Stats.Errors))
            else
                setStatus("Error: " .. tostring(err))
                warnf(err)
            end
        end)
    end)

    autoBtn.MouseButton1Click:Connect(function()
        if CONFIG.AutoClaim then
            stopAuto()
            autoBtn.Text = "Auto: OFF"
            autoBtn.BackgroundColor3 = Color3.fromRGB(60, 60, 75)
            setStatus("Auto-claim stopped.")
        else
            startAuto()
            autoBtn.Text = "Auto: ON"
            autoBtn.BackgroundColor3 = Color3.fromRGB(60, 140, 80)
            setStatus("Auto-claim running every " .. tostring(CONFIG.AutoClaimInterval) .. "s.")
        end
    end)

    scanBtn.MouseButton1Click:Connect(function()
        task.spawn(function()
            setStatus("Scanning remotes/ids...")
            local remotes = scanRemotes()
            local ids = collectRewardIds()
            local buttons = findAdButtons()
            setStatus(("Found %d remotes, %d ids, %d buttons."):format(#remotes, #ids, #buttons))
        end)
    end)

    closeBtn.MouseButton1Click:Connect(function()
        stopAuto()
        State.Running = false
        gui:Destroy()
    end)

    return gui
end

-- ─────────────────────────────────────────────────────────────────────────────
-- Boot
-- ─────────────────────────────────────────────────────────────────────────────
local function boot()
    log("Brookhaven Premium Ad Bypass loaded")
    log("PlaceId:", game.PlaceId, "JobId:", game.JobId)

    if CONFIG.UIEnabled then
        local ok, err = pcall(buildUI)
        if not ok then
            warnf("UI build failed:", err)
        end
    end

    -- Initial scan (no firing) so user sees what's detected
    local ok, err = pcall(function()
        scanRemotes()
        collectRewardIds()
        findAdButtons()
    end)
    if not ok then warnf("initial scan error:", err) end

    notify("Brookhaven Ad Bypass", "Loaded. Use the UI to Claim All / Auto.", 5)

    return {
        Sweep = sweep,
        StartAuto = startAuto,
        StopAuto = stopAuto,
        ScanRemotes = scanRemotes,
        ScanIds = collectRewardIds,
        ScanButtons = findAdButtons,
        State = State,
        Config = CONFIG,
    }
end

local API = boot()

-- Expose globally for executor console usage
_G.BrookhavenAdBypass = API
shared.BrookhavenAdBypass = API

return API
