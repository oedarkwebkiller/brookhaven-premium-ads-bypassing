--[[
    Brookhaven Premium Ad Bypass
    For Delta / Android executors (and other Luau executors)
    Goal: bypass the rewarded-ad gate and claim all available Ad Reward / Free
    Reward items (premium/vip-linked, houses, vehicles, speed, props, emotes...).
    NOTE: permanent Roblox gamepasses (VIP/Premium) are server-validated and
    cannot be granted by this script - only temporary ad rewards are targeted.

    Usage (after pushing to your repo):
    loadstring(game:HttpGet("https://raw.githubusercontent.com/oedarkwebkiller/brookhaven-premium-ads-bypassing/main/brookhaven_premium_ad_bypass.lua"))()
]]

local Players          = game:GetService("Players")
local ReplicatedStorage= game:GetService("ReplicatedStorage")
local ReplicatedFirst  = game:GetService("ReplicatedFirst")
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
    ClickButtons       = true,   -- also click discovered ad/reward GUI buttons

    -- Safety / risk reduction (NOT a ban guarantee - server-side checks still decide)
    Stealth            = true,   -- conservative pacing, fewer calls, safer payloads
    SafetyAutoStop     = true,   -- stop at sweep/time/error limits
    StartDelay         = 8,      -- seconds before the first sweep is allowed
    MaxCallsPerSweep   = 35,     -- hard cap on remote calls per sweep
    CooldownMin        = 20,     -- min auto-sweep cooldown (seconds)
    CooldownMax        = 40,     -- max auto-sweep cooldown (seconds)
    MaxSweeps          = 30,     -- auto-stop after this many sweeps
    MaxRuntime         = 900,    -- auto-stop after this many seconds
    JitterMax          = 0.25,   -- extra random delay per call
    MinRemoteScore     = 2,      -- 4 was hiding real reward remotes
    ErrorLimit         = 8,      -- stop if failed calls reach this many
    DeepScan           = false,  -- also scan all of game/PlayerGui remotes when needed
    UiWatch            = true,   -- watch PlayerGui for new ad/store UI and rescan

    -- Reward categories (Ad Rewards / Free Rewards, NOT permanent gamepass grants)
    FilterCategories   = true,
    RewardCategories = {
        Premium  = true,
        VIP      = true,
        Houses   = true,
        Vehicles = true,
        Props    = true,
        Emotes   = true,
        Music    = true,
        Events   = true,
    },
    Version            = "2.2",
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
        Categories = {},   -- category -> {string ids}
    },
    Stats = {
        Sweeps     = 0,
        Attempts   = 0,
        Fires      = 0,
        Errors     = 0,
    },
    Logs = {},   -- ring buffer shown in the Logs tab
    Safety = {
        Armed          = false,
        ArmedAt        = 0,
        StartedAt      = 0,
        Stopped        = false,
        StopReason     = nil,
        CallsThisSweep = 0,
    },
}

-- Forward declarations used by the core logic to talk to the menu.
local refreshLogs = function() end
local uiRefresh   = function() end
local UI = {
    GuiName    = "BHAdBypassMenu",
    ReopenName = "BHAdBypassReopen",
    Refs       = nil,
}
local buildMenu, showMenu, hideMenu, toggleMenu

-- ─────────────────────────────────────────────────────────────────────────────
-- Utils
-- ─────────────────────────────────────────────────────────────────────────────
local function packArgs(...)
    local parts = {}
    for i = 1, select("#", ...) do
        parts[i] = tostring(select(i, ...))
    end
    return table.concat(parts, " ")
end

local function pushLog(msg, max)
    table.insert(State.Logs, msg)
    if #State.Logs > (max or 200) then
        table.remove(State.Logs, 1)
    end
    refreshLogs()
end

local function log(...)
    local msg = packArgs(...)
    pushLog(msg)
    if CONFIG.Verbose then
        print("[BH-AD-BYPASS]", msg)
    end
end

local function warnf(...)
    local msg = packArgs(...)
    pushLog("[!] " .. msg)
    warn("[BH-AD-BYPASS]", msg)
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

local function randomBetween(a, b)
    if b <= a then return a end
    return a + math.random() * (b - a)
end

local function shuffle(list)
    for i = #list, 2, -1 do
        local j = math.random(1, i)
        list[i], list[j] = list[j], list[i]
    end
    return list
end

-- Wait out the initial safety delay before any remote is touched.
local function waitForArm()
    if State.Safety.Armed then return end
    local remain = State.Safety.ArmedAt - os.clock()
    if remain > 0 then
        if UI.Refs and UI.Refs.SetBusy then
            UI.Refs.SetBusy(true, ("Güvenli başlatma: %d sn"):format(math.ceil(remain)))
        end
        safeWait(remain)
    end
    State.Safety.Armed = true
end

-- Panic / limit switch: stops auto loop and blocks every further action.
local function disarm(reason)
    CONFIG.AutoClaim = false
    if State.AutoLoop then
        pcall(task.cancel, State.AutoLoop)
        State.AutoLoop = nil
    end
    State.Safety.Stopped = true
    State.Safety.StopReason = tostring(reason)
    if UI.Refs and UI.Refs.SetBusy then
        UI.Refs.SetBusy(false, "Güvenlik durdurdu: " .. tostring(reason))
    end
    notify("BH • Güvenlik", "Tüm işlemler durduruldu: " .. tostring(reason), 5)
    warnf("safety stop:", reason)
    uiRefresh()
end

local function resumeSafety()
    State.Safety.Stopped = false
    State.Safety.StopReason = nil
    State.Safety.ArmedAt = os.clock() + randomBetween(CONFIG.StartDelay * 0.5, CONFIG.StartDelay)
    State.Safety.Armed = false
    notify("BH • Güvenlik", "Koruma yeniden aktif, işlemler devam ediyor.", 4)
    uiRefresh()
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
    -- ad / reward flow
    "reward", "rewarded", "ad", "ads", "advert", "video", "watch",
    "claim", "gift", "bonus", "daily", "offer", "prize", "free",
    -- access / gamepass language
    "premium", "vip", "gamepass", "pass", "unlock", "access", "trial", "temp",
    -- Brookhaven content categories (Ad Rewards rotates these)
    "house", "home", "plot", "estate", "penthouse", "motel", "apartment", "land", "property",
    "vehicle", "car", "boat", "ride", "drive", "speed", "horse",
    "prop", "item", "tool", "inventory", "furniture",
    "emote", "anim", "animation", "dance", "effect",
    "music", "song", "face", "sound",
    "event", "season", "egg", "carnival", "halloween", "christmas",
    -- Turkish UI labels (the game is often in Turkish on these devices)
    "reklam", "izle", "ücretsiz", "ucretsiz", "ödül", "odul", "talep",
    "mağaza", "magaza", "satın", "satin", "kilitli", "etkinlik",
    "günlük", "gunluk", "hediye", "araç", "arac", "hız", "hiz", "eşya"
}

local AD_STRONG_KEYWORDS = {
    "rewardedad", "rewarded_ad", "rewardad", "adreward", "ad_reward",
    "claimreward", "claim_reward", "watchad", "watch_ad",
    "adcomplete", "ad_complete", "givepremium", "unlockpremium",
    "premiumreward", "premium_reward", "receiveadreward",
    "givevip", "vipreward", "vip_item", "vipitem", "unlockvip",
    "gamepassreward", "freereward", "free_reward", "adfree", "getreward",
    "unlockhouse", "unlockvehicle", "unlockcar", "unlockspeed",
    "unlockprop", "unlockitem", "unlockemote", "unlockmusic",
    "reklamizle", "reklam_izle", "reklamodul", "reklam_odul",
    "odulreklam", "odul_reklam", "ucretsizodul", "ucretsiz_odul",
    "reklamver", "reklambitir", "odulver", "odulal", "talepet"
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
    table.insert(containers, ReplicatedFirst)
    -- Deep scan: Brookhaven sometimes hides reward remotes outside ReplicatedStorage.
    if CONFIG.DeepScan then table.insert(containers, game) end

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
local CATEGORY_DEFS = {
    {key = "VIP",      label = "VIP",          words = {"vip", "gamepass", "pass"}},
    {key = "Premium",  label = "Premium",      words = {"premium", "prem"}},
    {key = "Houses",   label = "Ev / Arsa",    words = {"house", "home", "plot", "estate", "penthouse", "motel", "apartment", "land", "property", "arsa", "daire", "malikane", "konut", "villa"}},
    {key = "Vehicles", label = "Araç / Tekne", words = {"vehicle", "car", "boat", "ride", "drive", "speed", "horse", "araç", "arac", "tekne", "hız", "hiz"}},
    {key = "Props",    label = "Prop / Eşya",  words = {"prop", "item", "tool", "inventory", "furniture", "eşya", "esya", "mobilya"}},
    {key = "Emotes",   label = "Emote / Anim", words = {"emote", "anim", "dance", "effect", "dans", "efekt"}},
    {key = "Music",    label = "Müzik / Yüz",  words = {"music", "song", "face", "sound", "müzik", "muzik", "şarkı", "sarki", "yüz", "yuz"}},
    {key = "Events",   label = "Etkinlik",     words = {"event", "season", "egg", "carnival", "halloween", "christmas", "daily", "gift", "etkinlik", "günlük", "gunluk", "hediye"}},
}

local function classifyId(value)
    local s = lower(value)
    for _, def in ipairs(CATEGORY_DEFS) do
        for _, word in ipairs(def.words) do
            if string.find(s, word, 1, true) then return def.key end
        end
    end
    return "Other"
end

local function collectRewardIds()
    local ids = {}

    -- 1) Scan ReplicatedStorage for reward/premium/ad related modules or values
    for _, obj in ipairs(ReplicatedStorage:GetDescendants()) do
        local n = lower(obj.Name)
        local isRewardish = string.find(n, "reward", 1, true)
            or string.find(n, "premium", 1, true)
            or string.find(n, "vip", 1, true)
            or string.find(n, "gamepass", 1, true)
            or string.find(n, "house", 1, true)
            or string.find(n, "vehicle", 1, true)
            or string.find(n, "prop", 1, true)
            or string.find(n, "emote", 1, true)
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
                local hit = containsAny(text, {"reward", "claim", "watch ad", "free", "premium", "vip", "unlock",
                    "house", "car", "vehicle", "speed", "prop", "emote", "music"})
                         or containsAny(name, {"reward", "claim", "ad", "premium", "vip", "gift",
                    "house", "car", "vehicle", "speed", "prop", "emote", "music"})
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
            if containsAny(n, {"reward", "premium", "vip", "ad", "house", "vehicle", "car", "prop", "gift"}) then
                dedupePush(ids, obj.Name)
            end
        end
    end

    -- Group everything by category so the menu can filter what gets claimed.
    State.Discovered.Categories = { Other = {} }
    for _, def in ipairs(CATEGORY_DEFS) do
        State.Discovered.Categories[def.key] = {}
    end
    for _, id in ipairs(ids) do
        dedupePush(State.Discovered.Categories[classifyId(id)], id)
    end

    State.Discovered.RewardIds = ids
    log(("discovered %d reward/premium identifiers"):format(#ids))
    for _, def in ipairs(CATEGORY_DEFS) do
        log(("  %s: %d"):format(def.label, #State.Discovered.Categories[def.key]))
    end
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

-- In stealth mode we only send a handful of realistic shapes instead of
-- fuzzing every possible payload (fuzzing is the noisiest thing we do).
local function buildSafeVariants(rewardId)
    local variants = {}
    local function push(...) variants[#variants + 1] = {...} end
    push()
    push(true)
    if rewardId ~= nil and rewardId ~= "" then
        push(rewardId)
        push("Claim", rewardId)
        push({RewardId = rewardId})
        -- Brookhaven ad rewards last 10 or 30 minutes (600 / 1800 seconds)
        push({action = "claim", rewardId = rewardId, duration = 600})
        push({rewardId = rewardId, duration = 1800})
    end
    return variants
end

local function attemptClaimOnRemote(remote, rewardId)
    local keyBase = remote:GetFullName() .. "::" .. tostring(rewardId)
    local variants = CONFIG.Stealth and buildSafeVariants(rewardId) or buildArgVariants(rewardId)
    local firedAny = false

    for i, args in ipairs(variants) do
        if CONFIG.Stealth and State.Safety.CallsThisSweep >= CONFIG.MaxCallsPerSweep then
            break
        end
        local ok, err = safeFireRemote(remote, table.unpack(args))
        State.Stats.Attempts = State.Stats.Attempts + 1
        State.Safety.CallsThisSweep = State.Safety.CallsThisSweep + (ok and 1 or 0)
        if ok then
            firedAny = true
            log(("fired %s with variant #%d (%d args)"):format(remote:GetFullName(), i, #args))
        end
        -- pacing: jittered waits look far less like a bot than fixed bursts
        if CONFIG.Stealth then
            safeWait(randomBetween(0.05, CONFIG.JitterMax))
        elseif i % 6 == 0 then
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
    if CONFIG.Stealth and entry.obj:IsA("RemoteFunction") then return false end
    local minScore = CONFIG.Stealth and CONFIG.MinRemoteScore or 2
    if entry.score < minScore then return false end
    return true
end
-- ─────────────────────────────────────────────────────────────────────────────
-- GUI "ad button" clicker
-- ─────────────────────────────────────────────────────────────────────────────
-- A button can have Visible=true while an ancestor is hidden - check the chain.
local function isEffectivelyVisible(obj)
    local cur = obj
    while cur do
        if cur:IsA("GuiObject") and not cur.Visible then return false end
        cur = cur.Parent
    end
    return true
end

local AD_BUTTON_WORDS = {
    "ad", "reward", "claim", "premium", "watch", "free", "gift",
    "reklam", "izle", "ücretsiz", "ucretsiz", "ödül", "odul", "talep", "kilitli",
}

local function findAdButtons()
    local pg = getPlayerGui()
    local buttons = {}
    if not pg then return buttons end

    for _, obj in ipairs(pg:GetDescendants()) do
        if obj:IsA("GuiButton") and isEffectivelyVisible(obj) then
            local ok, t = pcall(function()
                return (obj:IsA("TextButton") and obj.Text) or obj.Name
            end)
            local s = lower(t or "") .. " " .. lower(obj.Name)
            if containsAny(s, AD_BUTTON_WORDS) then dedupePush(buttons, obj) end
        elseif obj:IsA("TextLabel") and isEffectivelyVisible(obj) then
            -- "Reklam İzle" is often a label inside a nameless ImageButton.
            local ok, t = pcall(function() return obj.Text end)
            if ok and t and containsAny(lower(t), {"watch ad", "reklam", "izle", "ücretsiz", "free", "ödül", "odul"}) then
                local parentBtn = obj:FindFirstAncestorOfClass("GuiButton")
                if parentBtn and isEffectivelyVisible(parentBtn) then dedupePush(buttons, parentBtn) end
            end
        end
    end

    State.Discovered.AdButtons = buttons
    return buttons
end

local function findStoreButtons()
    local pg = getPlayerGui()
    local out = {}
    if not pg then return out end
    local words = {"store", "shop", "buy", "purchase", "mağaza", "magaza", "satın", "satin", "ödül", "odul", "reklam"}
    for _, obj in ipairs(pg:GetDescendants()) do
        if obj:IsA("GuiButton") and isEffectivelyVisible(obj) then
            local ok, t = pcall(function()
                return (obj:IsA("TextButton") and obj.Text) or obj.Name
            end)
            local s = lower(t or "") .. " " .. lower(obj.Name)
            if containsAny(s, words) then dedupePush(out, obj) end
        end
    end
    return out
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

-- Opens the in-game store / Ad Rewards panel first, so the buttons exist to scan.
local function openRewardMenu()
    local buttons = findStoreButtons()
    local clicked = 0
    for _, btn in ipairs(buttons) do
        if clickGuiButton(btn) then
            clicked = clicked + 1
            log("opened store via:", btn:GetFullName())
        end
    end
    log(("store buttons clicked: %d"):format(clicked))
    if clicked > 0 then safeWait(randomBetween(0.4, 1.0)) end
    return clicked
end

-- Self-test: prints exactly what the script can see right now.
local function diagnose()
    local lines = {}
    local remotes = scanRemotes()
    lines[#lines + 1] = ("REMOTE: %d aday"):format(#remotes)
    for i, e in ipairs(remotes) do
        if i <= 12 then lines[#lines + 1] = ("  [%d] %s (%s)"):format(e.score, e.path, e.obj.ClassName) end
    end
    local ids = collectRewardIds()
    lines[#lines + 1] = ("ID: %d"):format(#ids)
    for i, id in ipairs(ids) do
        if i <= 12 then lines[#lines + 1] = "  " .. tostring(id) end
    end
    local pg = getPlayerGui()
    if pg then
        local texts = {}
        for _, obj in ipairs(pg:GetDescendants()) do
            if obj:IsA("TextLabel") or obj:IsA("TextButton") then
                local ok, t = pcall(function() return obj.Text end)
                if ok and t and tostring(t) ~= "" and #tostring(t) <= 60 then dedupePush(texts, tostring(t)) end
            end
        end
        lines[#lines + 1] = ("GUI METİN: %d"):format(#texts)
        for i, t in ipairs(texts) do
            if i <= 18 then lines[#lines + 1] = "  " .. t end
        end
    end
    lines[#lines + 1] = ("REKLAM BUTONU: %d   MAĞAZA BUTONU: %d"):format(#findAdButtons(), #findStoreButtons())
    for _, line in ipairs(lines) do log(line) end
    notify("BH • Tanı", ("Rapor loglara yazıldı (%d satır)."):format(#lines), 5)
    return lines
end

local function clickAdButtons()
    local buttons = findAdButtons()
    local clicked = 0
    local limit = CONFIG.Stealth and 3 or math.huge
    for _, btn in ipairs(buttons) do
        if clicked >= limit then break end
        if btn and btn.Parent then
            local did = clickGuiButton(btn)
            if did then
                clicked = clicked + 1
                log("clicked GUI button:", btn:GetFullName())
                if CONFIG.Stealth then safeWait(randomBetween(0.2, 0.7)) end
            end
        end
    end
    if clicked > 0 then
        log(("clicked %d ad/reward GUI buttons"):format(clicked))
    end
    return clicked
end

-- The game creates the "Reklam İzle" buttons only when the reward panel opens.
-- Watching PlayerGui catches panels that appear after the initial load scan.
local function watchUi()
    if not CONFIG.UiWatch then return end
    local pg = getPlayerGui()
    if not pg then return end
    local last = 0
    pg.DescendantAdded:Connect(function(obj)
        if not CONFIG.UiWatch or not State.Running or State.Safety.Stopped then return end
        local ok, isUi = pcall(function()
            return obj:IsA("GuiButton") or obj:IsA("TextLabel")
        end)
        if not ok or not isUi then return end
        -- Ignore our own menu/log labels - otherwise they can self-trigger clicks.
        if UI.Refs and UI.Refs.gui then
            local okSelf, isSelf = pcall(function()
                return obj:FindFirstAncestorOfClass("ScreenGui") == UI.Refs.gui
            end)
            if okSelf and isSelf then return end
        end
        local s = ""
        pcall(function()
            s = ((obj:IsA("TextButton") and obj.Text)
                or (obj:IsA("TextLabel") and obj.Text)
                or obj.Name)
        end)
        if not containsAny(lower(tostring(s)), AD_BUTTON_WORDS) then return end
        local now = os.clock()
        if now - last < 2 then return end -- debounce panel creation bursts
        last = now
        log("yeni reklam/ödül arayüzü algılandı:", obj:GetFullName())
        task.spawn(function()
            local remotes = scanRemotes()
            local ids = collectRewardIds()
            local buttons = findAdButtons()
            if UI.Refs and UI.Refs.SetBusy then
                UI.Refs.SetBusy(false, ("%d remote • %d ID • %d buton"):format(#remotes, #ids, #buttons))
            end
            uiRefresh()
            if CONFIG.ClickButtons and not State.Safety.Stopped then clickAdButtons() end
        end)
    end)
    log("PlayerGui arayüz izleyicisi açık")
end

-- ─────────────────────────────────────────────────────────────────────────────
-- Main sweep: attempt to claim everything
-- ─────────────────────────────────────────────────────────────────────────────
local function sweep(reason)
    if not State.Running or State.Safety.Stopped then return end

    -- Safety gates: initial delay, sweep cap, runtime cap and error backoff.
    if CONFIG.Stealth then
        waitForArm()
        if State.Safety.Stopped then return end
        if CONFIG.SafetyAutoStop and State.Stats.Sweeps >= CONFIG.MaxSweeps then
            disarm("maksimum sweep sınırı")
            return
        end
        if CONFIG.SafetyAutoStop and (os.clock() - State.Safety.StartedAt) > CONFIG.MaxRuntime then
            disarm("maksimum çalışma süresi")
            return
        end
        if State.Stats.Errors >= CONFIG.ErrorLimit then
            disarm("hata eşiği aşıldı")
            return
        end
    end

    State.Stats.Sweeps = State.Stats.Sweeps + 1
    State.Safety.CallsThisSweep = 0
    if UI.Refs and UI.Refs.SetBusy then
        UI.Refs.SetBusy(true, "Remote ve ödül ID'leri taranıyor...")
    end
    log(("--- sweep #%d (%s) ---"):format(State.Stats.Sweeps, tostring(reason or "manual")))

    -- Ad reward buttons only exist while the store/reward panel is open.
    -- Open it first, otherwise every scan sees "0 ads" and does nothing.
    if CONFIG.ClickButtons and #findAdButtons() == 0 then
        openRewardMenu()
    end

    local remotes, ids = scanRemotes(), collectRewardIds()

    -- If we found no IDs, still try remotes with no-arg/boolean payloads.
    -- Only include categories enabled in the Rewards tab (unknown IDs always pass).
    local targets = {}
    for _, id in ipairs(ids) do
        local cat = classifyId(id)
        local allowed = not CONFIG.FilterCategories or cat == "Other" or CONFIG.RewardCategories[cat]
        if allowed then table.insert(targets, id) end
    end
    if #targets == 0 then table.insert(targets, "__NO_ID__") end

    -- Randomise order so the pattern is not identical on every sweep.
    if CONFIG.Stealth then
        shuffle(remotes)
        shuffle(targets)
    end

    local passes = CONFIG.Stealth and 1 or CONFIG.MaxPassesPerSweep
    local totalFired = 0
    for _, entry in ipairs(remotes) do
        if not State.Running or State.Safety.Stopped then break end
        if CONFIG.Stealth and State.Safety.CallsThisSweep >= CONFIG.MaxCallsPerSweep then break end
        if shouldTryRemote(entry) then
            for pass = 1, passes do
                for _, rewardId in ipairs(targets) do
                    if not State.Running or State.Safety.Stopped then break end
                    if CONFIG.Stealth and State.Safety.CallsThisSweep >= CONFIG.MaxCallsPerSweep then break end
                    local rid = (rewardId == "__NO_ID__") and nil or rewardId
                    local ok = attemptClaimOnRemote(entry.obj, rid)
                    if ok then totalFired = totalFired + 1 end
                    local delay = CONFIG.ClaimDelay or 0
                    if CONFIG.Stealth then
                        delay = delay + randomBetween(0.05, CONFIG.JitterMax)
                    end
                    if delay > 0 then safeWait(delay) end
                end
            end
        end
    end

    -- Also poke GUI buttons (some games gate claim behind a local button that fires remotes)
    local clicked = 0
    if CONFIG.ClickButtons and not State.Safety.Stopped then
        clicked = clickAdButtons()
    end

    if CONFIG.Stealth and State.Stats.Errors >= CONFIG.ErrorLimit then
        disarm("hata eşiği aşıldı")
        return totalFired
    end

    local summary = ("sweep done: remotes=%d ids=%d fired=%d clicked=%d attempts=%d errors=%d"):format(
        #remotes, #ids, State.Stats.Fires, clicked, State.Stats.Attempts, State.Stats.Errors
    )
    log(summary)
    notify("Brookhaven Ad Bypass", ("Sweep done. Fired %d calls, clicked %d buttons."):format(State.Stats.Fires, clicked), 4)
    if UI.Refs and UI.Refs.SetBusy then
        UI.Refs.SetBusy(false, ("Tamamlandı • %d remote, %d ID, %d buton"):format(#remotes, #ids, clicked))
    end
    uiRefresh()
    return totalFired
end

local function startAuto()
    if State.AutoLoop then return end
    if State.Safety.Stopped then
        notify("BH • Güvenlik", "Önce korumayı sürdürmeniz gerekiyor.", 4)
        return
    end
    CONFIG.AutoClaim = true
    uiRefresh()
    State.AutoLoop = task.spawn(function()
        log("auto-claim loop started")
        while State.Running and CONFIG.AutoClaim and not State.Safety.Stopped do
            local ok, err = pcall(function()
                sweep("auto")
            end)
            if not ok then warnf("auto sweep error:", err) end
            -- Random cooldown instead of a fixed interval (less bot-like).
            local cooldown = CONFIG.Stealth
                and math.max(1, randomBetween(CONFIG.CooldownMin, CONFIG.CooldownMax))
                or CONFIG.AutoClaimInterval
            local waited = 0
            while waited < cooldown do
                if not State.Running or not CONFIG.AutoClaim or State.Safety.Stopped then break end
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
    uiRefresh()
end

-- ─────────────────────────────────────────────────────────────────────────────
-- MENU UI  (modern tabbed panel, Delta / Android friendly)
-- ─────────────────────────────────────────────────────────────────────────────
local Theme = {
    bg      = Color3.fromRGB(16, 17, 23),
    panel   = Color3.fromRGB(24, 26, 34),
    panel2  = Color3.fromRGB(32, 35, 46),
    card    = Color3.fromRGB(40, 43, 56),
    accent  = Color3.fromRGB(92, 124, 255),
    accent2 = Color3.fromRGB(124, 152, 255),
    green   = Color3.fromRGB(64, 190, 120),
    red     = Color3.fromRGB(214, 72, 88),
    text    = Color3.fromRGB(236, 238, 248),
    dim     = Color3.fromRGB(150, 156, 180),
    line    = Color3.fromRGB(58, 62, 82),
}

local function mkCorner(parent, radius)
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, radius or 8)
    c.Parent = parent
    return c
end

local function mkStroke(parent, color, thickness)
    local s = Instance.new("UIStroke")
    s.Color = color or Theme.line
    s.Thickness = thickness or 1
    s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
    s.Parent = parent
    return s
end

local function mkText(parent, text, size, pos, opts)
    opts = opts or {}
    local t = Instance.new(opts.Box and "TextBox" or "TextLabel")
    t.Name = opts.Name or "Text"
    t.Size = size
    t.Position = pos
    t.BackgroundTransparency = opts.BG and 0 or 1
    if opts.BG then t.BackgroundColor3 = opts.BG end
    t.Text = text
    t.TextColor3 = opts.Color or Theme.text
    t.Font = opts.Font or Enum.Font.Gotham
    t.TextSize = opts.TextSize or 11
    t.TextXAlignment = opts.Align or Enum.TextXAlignment.Left
    t.TextYAlignment = opts.YAlign or Enum.TextYAlignment.Center
    t.TextWrapped = opts.Wrap == true
    if opts.Box then t.ClearTextOnFocus = false end
    t.Parent = parent
    return t
end

local function mkButton(parent, text, size, pos, color, onClick, name)
    local b = Instance.new("TextButton")
    b.Name = name or "Button"
    b.Size = size
    b.Position = pos
    local base = color or Theme.card
    b.BackgroundColor3 = base
    b.TextColor3 = Theme.text
    b.Font = Enum.Font.GothamBold
    b.TextSize = 11
    b.Text = text
    b.AutoButtonColor = false
    mkCorner(b, 9)
    mkStroke(b, Theme.line, 1)
    b.MouseEnter:Connect(function() b.BackgroundColor3 = base:Lerp(Theme.accent2, 0.25) end)
    b.MouseLeave:Connect(function() b.BackgroundColor3 = base end)
    b.MouseButton1Click:Connect(function() pcall(onClick, b) end)
    b.Parent = parent
    return b
end

-- returns setter(value, silent). Silent skips the onChange callback (used by uiRefresh).
local function mkToggle(parent, title, desc, y, initial, onChange)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, -4, 0, 50)
    row.Position = UDim2.new(0, 2, 0, y)
    row.BackgroundColor3 = Theme.card
    mkCorner(row, 9)
    row.Parent = parent

    mkText(row, title, UDim2.new(1, -96, 0, 20), UDim2.new(0, 12, 0, 7), {Font = Enum.Font.GothamBold, TextSize = 12})
    mkText(row, desc, UDim2.new(1, -96, 0, 16), UDim2.new(0, 12, 0, 29), {Color = Theme.dim, TextSize = 9})

    local track = Instance.new("TextButton")
    track.Size = UDim2.new(0, 44, 0, 24)
    track.Position = UDim2.new(1, -54, 0.5, -12)
    track.BackgroundColor3 = initial and Theme.green or Theme.panel2
    track.Text = ""
    mkCorner(track, 12)
    mkStroke(track, Theme.line, 1)
    track.Parent = row

    local knob = Instance.new("Frame")
    knob.Size = UDim2.new(0, 18, 0, 18)
    knob.BackgroundColor3 = Theme.text
    mkCorner(knob, 9)
    knob.Parent = track

    local value = initial
    local function set(v, silent)
        value = v and true or false
        track.BackgroundColor3 = value and Theme.green or Theme.panel2
        knob.Position = value and UDim2.new(1, -21, 0.5, -9) or UDim2.new(0, 3, 0.5, -9)
        if not silent then pcall(onChange, value) end
    end
    set(initial, true)
    track.MouseButton1Click:Connect(function() set(not value) end)
    return set
end

local function mkMiniToggle(parent, title, y, initial, onChange)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, -4, 0, 30)
    row.Position = UDim2.new(0, 2, 0, y)
    row.BackgroundColor3 = Theme.card
    mkCorner(row, 7)
    row.Parent = parent

    mkText(row, title, UDim2.new(1, -56, 0, 20), UDim2.new(0, 10, 0.5, -10), {Font = Enum.Font.GothamBold, TextSize = 10})
    local track = Instance.new("TextButton")
    track.Size = UDim2.new(0, 36, 0, 20)
    track.Position = UDim2.new(1, -44, 0.5, -10)
    track.Text = ""
    mkCorner(track, 10)
    track.Parent = row
    local knob = Instance.new("Frame")
    knob.Size = UDim2.new(0, 14, 0, 14)
    knob.BackgroundColor3 = Theme.text
    mkCorner(knob, 7)
    knob.Parent = track

    local value = initial
    local function set(v, silent)
        value = v and true or false
        track.BackgroundColor3 = value and Theme.green or Theme.panel2
        knob.Position = value and UDim2.new(1, -17, 0.5, -7) or UDim2.new(0, 3, 0.5, -7)
        if not silent then pcall(onChange, value) end
    end
    set(initial, true)
    track.MouseButton1Click:Connect(function() set(not value) end)
    return set
end

local function mkNumber(parent, title, desc, y, initial, min, max, onChange)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, -4, 0, 44)
    row.Position = UDim2.new(0, 2, 0, y)
    row.BackgroundColor3 = Theme.card
    mkCorner(row, 9)
    row.Parent = parent

    mkText(row, title, UDim2.new(1, -96, 0, 20), UDim2.new(0, 12, 0, 4), {Font = Enum.Font.GothamBold, TextSize = 12})
    mkText(row, desc, UDim2.new(1, -96, 0, 14), UDim2.new(0, 12, 0, 25), {Color = Theme.dim, TextSize = 9})

    local box = mkText(row, tostring(initial), UDim2.new(0, 76, 0, 28), UDim2.new(1, -84, 0.5, -14), {
        Box = true, BG = Theme.panel2, Font = Enum.Font.GothamBold, TextSize = 12,
        Align = Enum.TextXAlignment.Center, Name = "NumberBox",
    })
    mkCorner(box, 7)
    mkStroke(box, Theme.line, 1)
    box.FocusLost:Connect(function()
        local n = tonumber(box.Text)
        if not n then box.Text = tostring(initial); return end
        n = math.clamp(n, min, max)
        if n == math.floor(n) then n = math.floor(n) end
        box.Text = tostring(n)
        pcall(onChange, n)
    end)
    return box
end

local function destroyMenu()
    local pg = getPlayerGui()
    if not pg then return end
    for _, name in ipairs({ UI.GuiName, UI.ReopenName }) do
        local old = pg:FindFirstChild(name)
        if old then old:Destroy() end
    end
    UI.Refs = nil
    refreshLogs = function() end
    uiRefresh = function() end
end

buildMenu = function()
    if not CONFIG.UIEnabled then return end
    local pg = getPlayerGui()
    if not pg then return end
    destroyMenu()

    local gui = Instance.new("ScreenGui")
    gui.Name = UI.GuiName
    gui.ResetOnSpawn = false
    gui.IgnoreGuiInset = true
    gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    gui.Parent = pg

    local window = Instance.new("Frame")
    window.Name = "Window"
    window.Size = UDim2.new(0, 500, 0, 470)
    window.Position = UDim2.new(0.5, 0, 0.5, 0)
    window.AnchorPoint = Vector2.new(0.5, 0.5)
    window.BackgroundColor3 = Theme.bg
    window.BorderSizePixel = 0
    window.Active = true
    window.Draggable = true
    mkCorner(window, 14)
    mkStroke(window, Theme.accent, 1.5)
    local uiScale = Instance.new("UIScale")
    uiScale.Scale = math.clamp(math.min(workspace.CurrentCamera.ViewportSize.X, workspace.CurrentCamera.ViewportSize.Y) / 650, 0.72, 1)
    uiScale.Parent = window
    window.Parent = gui

    -- Header
    local logo = Instance.new("Frame")
    logo.Size = UDim2.new(0, 34, 0, 34)
    logo.Position = UDim2.new(0, 12, 0, 13)
    logo.BackgroundColor3 = Theme.accent
    mkCorner(logo, 9)
    logo.Parent = window
    mkText(logo, "B", UDim2.new(1, 0, 1, 0), UDim2.new(0, 0, 0, 0), {
        Color = Color3.new(1, 1, 1), Font = Enum.Font.GothamBold, TextSize = 18, Align = Enum.TextXAlignment.Center,
    })
    mkText(window, "Brookhaven Premium", UDim2.new(0, 260, 0, 20), UDim2.new(0, 56, 0, 15), {Font = Enum.Font.GothamBold, TextSize = 15})
    mkText(window, "Ad Bypass Menu  •  v" .. CONFIG.Version, UDim2.new(0, 260, 0, 16), UDim2.new(0, 56, 0, 35), {Color = Theme.dim, TextSize = 10})

    local toggleMinimize
    mkButton(window, "—", UDim2.new(0, 30, 0, 28), UDim2.new(1, -76, 0, 16), Theme.panel2, function() toggleMinimize() end, "Minimize")
    mkButton(window, "×", UDim2.new(0, 30, 0, 28), UDim2.new(1, -40, 0, 16), Theme.red, function() hideMenu() end, "Close")

    local divider = Instance.new("Frame")
    divider.Size = UDim2.new(1, -24, 0, 1)
    divider.Position = UDim2.new(0, 12, 0, 60)
    divider.BackgroundColor3 = Theme.line
    divider.Parent = window

    -- Sidebar + content area
    local sidebar = Instance.new("Frame")
    sidebar.Size = UDim2.new(0, 118, 1, -80)
    sidebar.Position = UDim2.new(0, 12, 0, 70)
    sidebar.BackgroundColor3 = Theme.panel
    mkCorner(sidebar, 10)
    sidebar.Parent = window

    local content = Instance.new("Frame")
    content.Size = UDim2.new(1, -152, 1, -80)
    content.Position = UDim2.new(0, 140, 0, 70)
    content.BackgroundTransparency = 1
    content.Parent = window

    local footer = mkText(window, "Delta / Android uyumlu   •   Sürüklemek için başlığı tutun",
        UDim2.new(1, -24, 0, 16), UDim2.new(0, 12, 1, -24), {Color = Theme.dim, TextSize = 9})

    local pages, tabButtons = {}, {}
    local function mkPage(name)
        local p = Instance.new("Frame")
        p.Name = name
        p.Size = UDim2.new(1, 0, 1, 0)
        p.BackgroundTransparency = 1
        p.Visible = false
        p.Parent = content
        pages[name] = p
        return p
    end

    local function showTab(name)
        for key, page in pairs(pages) do page.Visible = (key == name) end
        for key, btn in pairs(tabButtons) do
            local on = (key == name)
            btn.BackgroundColor3 = on and Theme.accent or Theme.panel2
            btn.TextColor3 = on and Color3.new(1, 1, 1) or Theme.dim
        end
    end

    -- HOME ------------------------------------------------------------------
    local home = mkPage("home")

    local statusCard = Instance.new("Frame")
    statusCard.Size = UDim2.new(1, 0, 0, 54)
    statusCard.Position = UDim2.new(0, 0, 0, 4)
    statusCard.BackgroundColor3 = Theme.card
    mkCorner(statusCard, 9)
    mkStroke(statusCard, Theme.line, 1)
    statusCard.Parent = home
    local statusTitle = mkText(statusCard, "Durum: Hazır", UDim2.new(1, -20, 0, 22), UDim2.new(0, 10, 0, 6), {Font = Enum.Font.GothamBold, TextSize = 13})
    local statusSub = mkText(statusCard, "Başlamak için Tüm Ödülleri Al'a bas.", UDim2.new(1, -20, 0, 16), UDim2.new(0, 10, 0, 30), {Color = Theme.dim, TextSize = 10})

    local statRefs = {}
    local statDefs = {
        {"Sweep", "Sweeps"}, {"Fired", "Fires"}, {"Deneme", "Attempts"}, {"Hata", "Errors"},
    }
    for i, def in ipairs(statDefs) do
        local card = Instance.new("Frame")
        card.Size = UDim2.new(0, 81, 0, 48)
        card.Position = UDim2.new(0, 6 + (i - 1) * 85, 0, 66)
        card.BackgroundColor3 = Theme.panel2
        mkCorner(card, 8)
        card.Parent = home
        statRefs[def[2]] = mkText(card, "0", UDim2.new(1, 0, 0, 24), UDim2.new(0, 0, 0, 4), {
            Font = Enum.Font.GothamBold, TextSize = 16, Align = Enum.TextXAlignment.Center,
        })
        mkText(card, def[1], UDim2.new(1, 0, 0, 14), UDim2.new(0, 0, 0, 30), {
            Color = Theme.dim, TextSize = 9, Align = Enum.TextXAlignment.Center,
        })
    end

    mkButton(home, "TÜM ÖDÜLLERİ AL", UDim2.new(1, 0, 0, 40), UDim2.new(0, 0, 0, 124), Theme.accent, function()
        task.spawn(function()
            local ok, err = pcall(function() sweep("menu") end)
            if not ok then
                if UI.Refs and UI.Refs.SetBusy then UI.Refs.SetBusy(false, "Hata: " .. tostring(err)) end
                warnf("sweep error:", err)
            end
        end)
    end, "ClaimAll")

    local autoBtn = mkButton(home, "OTOMATİK: KAPALI", UDim2.new(1, 0, 0, 40), UDim2.new(0, 0, 0, 170), Theme.panel2, function()
        if CONFIG.AutoClaim then stopAuto() else startAuto() end
        uiRefresh()
    end, "Auto")

    local smallBtnSize = UDim2.new(1 / 3, -3, 0, 38)
    local clickBtn = mkButton(home, "REKLAM BUTONLARI", smallBtnSize, UDim2.new(0, 0, 0, 218), Theme.panel2, function()
        if State.Safety.Stopped then
            notify("BH • Güvenlik", "Koruma durduruldu, önce sürdürün.", 3)
            return
        end
        task.spawn(function()
            local n = clickAdButtons()
            if UI.Refs and UI.Refs.SetBusy then
                UI.Refs.SetBusy(false, ("%d reklam butonuna tıklandı"):format(n))
            end
        end)
    end, "ClickButtons")
    clickBtn.TextSize = 9

    local storeBtn = mkButton(home, "MAĞAZAYI AÇ", smallBtnSize, UDim2.new(1 / 3, 1, 0, 218), Theme.panel2, function()
        task.spawn(function()
            local opened = openRewardMenu()
            local buttons = findAdButtons()
            if UI.Refs and UI.Refs.SetBusy then
                UI.Refs.SetBusy(false, ("%d mağaza butonu, %d reklam butonu"):format(opened, #buttons))
            end
            uiRefresh()
        end)
    end, "OpenStore")
    storeBtn.TextSize = 9

    local rescanBtn = mkButton(home, "YENİDEN TARA", smallBtnSize, UDim2.new(2 / 3, 2, 0, 218), Theme.panel2, function()
        task.spawn(function()
            local remotes = scanRemotes()
            local ids = collectRewardIds()
            local buttons = findAdButtons()
            if UI.Refs and UI.Refs.SetBusy then
                UI.Refs.SetBusy(false, ("%d remote • %d ID • %d buton"):format(#remotes, #ids, #buttons))
            end
            uiRefresh()
        end)
    end, "Rescan")
    rescanBtn.TextSize = 9

    local panicBtn = mkButton(home, "ACİL DURDUR", UDim2.new(1, 0, 0, 32), UDim2.new(0, 0, 0, 262), Theme.red, function()
        if State.Safety.Stopped then resumeSafety() else disarm("kullanıcı acil durdurma") end
        uiRefresh()
    end, "Panic")
    panicBtn.TextSize = 10

    local miniCard = Instance.new("Frame")
    miniCard.Size = UDim2.new(1, 0, 0, 52)
    miniCard.Position = UDim2.new(0, 0, 0, 300)
    miniCard.BackgroundColor3 = Theme.panel2
    mkCorner(miniCard, 8)
    miniCard.Parent = home
    mkText(miniCard, "SON İŞLEMLER", UDim2.new(1, -16, 0, 14), UDim2.new(0, 8, 0, 4), {Color = Theme.dim, TextSize = 9})
    local miniLog = mkText(miniCard, "", UDim2.new(1, -16, 0, 30), UDim2.new(0, 8, 0, 18), {
        TextSize = 9, YAlign = Enum.TextYAlignment.Top, Wrap = true, Name = "MiniLog",
    })

    -- SETTINGS --------------------------------------------------------------
    local settings = mkPage("settings")
    local toggles = {}
    toggles.AutoClaim = mkToggle(settings, "Otomatik talep", "Belirlenen aralıkla sürekli tarama yapar", 6, CONFIG.AutoClaim, function(v)
        if v then startAuto() else stopAuto() end
    end)
    toggles.Verbose = mkToggle(settings, "Detaylı konsol logu", "Keşif ve işlemleri konsola yazdırır", 60, CONFIG.Verbose, function(v)
        CONFIG.Verbose = v
    end)
    toggles.ClickButtons = mkToggle(settings, "Reklam butonlarına tıkla", "GUI'deki claim / watch ad butonlarını tetikler", 114, CONFIG.ClickButtons, function(v)
        CONFIG.ClickButtons = v
    end)

    local numbers = {}
    numbers.AutoClaimInterval = mkNumber(settings, "Otomatik aralık (sn)", "Tarama arasındaki bekleme süresi", 174, CONFIG.AutoClaimInterval, 1, 120, function(v) CONFIG.AutoClaimInterval = v end)
    numbers.ClaimDelay = mkNumber(settings, "İşlem gecikmesi (sn)", "Remote çağrıları arasındaki gecikme", 222, CONFIG.ClaimDelay, 0, 2, function(v) CONFIG.ClaimDelay = v end)
    numbers.MaxPassesPerSweep = mkNumber(settings, "Her sweep denemesi", "Remote/ID çifti başına tekrar sayısı", 270, CONFIG.MaxPassesPerSweep, 1, 10, function(v) CONFIG.MaxPassesPerSweep = v end)
    toggles.DeepScan = mkMiniToggle(settings, "Derin tarama (tüm game ağacı)", 318, CONFIG.DeepScan, function(v) CONFIG.DeepScan = v end)
    toggles.UiWatch = mkMiniToggle(settings, "Reklam paneli izleyici", 352, CONFIG.UiWatch, function(v) CONFIG.UiWatch = v end)

    -- SAFETY ----------------------------------------------------------------
    local safety = mkPage("safety")
    local safetyToggles = {}
    safetyToggles.Stealth = mkToggle(safety, "Güvenli mod", "Az çağrı, düşük skorlu remote yok, jitter'lı gecikme", 2, CONFIG.Stealth, function(v) CONFIG.Stealth = v end)
    safetyToggles.SafetyAutoStop = mkToggle(safety, "Otomatik durdur", "Sweep/süre/hata limitlerine ulaşınca dur", 54, CONFIG.SafetyAutoStop, function(v) CONFIG.SafetyAutoStop = v end)

    local safetyNumbers = {}
    safetyNumbers.StartDelay = mkNumber(safety, "Başlangıç gecikmesi (sn)", "İlk remote çağrısından önce bekle", 112, CONFIG.StartDelay, 0, 60, function(v) CONFIG.StartDelay = v end)
    safetyNumbers.MaxCallsPerSweep = mkNumber(safety, "Sweep çağrı limiti", "Tek sweep'te atılacak maksimum çağrı", 156, CONFIG.MaxCallsPerSweep, 5, 200, function(v) CONFIG.MaxCallsPerSweep = v end)
    safetyNumbers.CooldownMin = mkNumber(safety, "Min. otomatik bekleme (sn)", "Otomatik sweep'ler arası rastgele alt sınır", 200, CONFIG.CooldownMin, 5, 180, function(v) CONFIG.CooldownMin = v end)
    safetyNumbers.CooldownMax = mkNumber(safety, "Maks. otomatik bekleme (sn)", "Otomatik sweep'ler arası rastgele üst sınır", 244, CONFIG.CooldownMax, 5, 300, function(v) CONFIG.CooldownMax = v end)
    safetyNumbers.MaxSweeps = mkNumber(safety, "Maksimum sweep", "Bu sayıya ulaşınca işlemi durdur", 288, CONFIG.MaxSweeps, 1, 500, function(v) CONFIG.MaxSweeps = v end)
    for key, setter in pairs(safetyToggles) do toggles[key] = setter end
    for key, box in pairs(safetyNumbers) do numbers[key] = box end

    -- REWARDS ----------------------------------------------------------------
    local rewards = mkPage("rewards")
    mkText(rewards, "ÖDÜL KATEGORİLERİ", UDim2.new(1, 0, 0, 20), UDim2.new(0, 0, 0, 0), {Font = Enum.Font.GothamBold, TextSize = 12})
    local categorySetters = {}
    for i, def in ipairs(CATEGORY_DEFS) do
        categorySetters[def.key] = mkMiniToggle(rewards, def.label, 24 + (i - 1) * 34,
            CONFIG.RewardCategories[def.key], function(v) CONFIG.RewardCategories[def.key] = v end)
    end
    local categorySummary = mkText(rewards, "Tara: henüz veri yok", UDim2.new(1, 0, 0, 18), UDim2.new(0, 0, 1, -54), {
        Color = Theme.dim, TextSize = 9, Wrap = true, YAlign = Enum.TextYAlignment.Top, Name = "CategorySummary",
    })
    mkButton(rewards, "KATEGORİLERİ TARA", UDim2.new(1, 0, 0, 32), UDim2.new(0, 0, 1, -34), Theme.accent, function()
        task.spawn(function()
            local remotes = scanRemotes()
            local ids = collectRewardIds()
            local buttons = findAdButtons()
            uiRefresh()
            if UI.Refs and UI.Refs.SetBusy then
                UI.Refs.SetBusy(false, ("%d remote • %d ID • %d buton"):format(#remotes, #ids, #buttons))
            end
        end)
    end, "ScanCategories")

    -- LOGS ------------------------------------------------------------------
    local logsPage = mkPage("logs")
    local logBox = Instance.new("ScrollingFrame")
    logBox.Size = UDim2.new(1, 0, 1, -44)
    logBox.Position = UDim2.new(0, 0, 0, 4)
    logBox.BackgroundColor3 = Theme.panel2
    logBox.BorderSizePixel = 0
    logBox.ScrollBarThickness = 4
    logBox.ScrollBarImageColor3 = Theme.accent
    logBox.CanvasSize = UDim2.new(0, 0, 0, 0)
    mkCorner(logBox, 8)
    logBox.Parent = logsPage
    local diagBtn = mkButton(logsPage, "TANI / TEST", UDim2.new(0, 100, 0, 30), UDim2.new(1, -238, 1, -34), Theme.accent, function()
        task.spawn(function() diagnose() end)
    end, "Diagnose")
    diagBtn.TextSize = 9
    mkButton(logsPage, "LOGLARI TEMİZLE", UDim2.new(0, 132, 0, 30), UDim2.new(1, -132, 1, -34), Theme.red, function()
        for i = #State.Logs, 1, -1 do State.Logs[i] = nil end
        refreshLogs()
    end, "ClearLogs")

    -- ABOUT -----------------------------------------------------------------
    local about = mkPage("about")
    mkText(about, "Brookhaven Premium Ad Bypass", UDim2.new(1, 0, 0, 26), UDim2.new(0, 0, 0, 8), {Font = Enum.Font.GothamBold, TextSize = 15})
    mkText(about, "Sürüm " .. CONFIG.Version .. "   •   Delta / Android / Luau", UDim2.new(1, 0, 0, 18), UDim2.new(0, 0, 0, 36), {Color = Theme.dim, TextSize = 10})
    mkText(about, "Reklam izlemeden ödül remote'larını keşfeder ve tetikler. Tüm işlemler istemci tarafında çalışır.",
        UDim2.new(1, 0, 0, 52), UDim2.new(0, 0, 0, 64), {TextSize = 11, Wrap = true, YAlign = Enum.TextYAlignment.Top})
    mkText(about, 'loadstring(game:HttpGet("https://raw.githubusercontent.com/oedarkwebkiller/brookhaven-premium-ads-bypassing/main/brookhaven_premium_ad_bypass.lua"))()',
        UDim2.new(1, 0, 0, 56), UDim2.new(0, 0, 0, 126), {
            Box = true, BG = Theme.panel2, Color = Theme.accent2, Font = Enum.Font.Code, TextSize = 9,
            YAlign = Enum.TextYAlignment.Top, Wrap = true, Name = "Loadstring",
        })
    mkText(about, "Eğitim/araştırma amaçlıdır. Kullanım sorumluluğu sizdedir.",
        UDim2.new(1, 0, 0, 18), UDim2.new(0, 0, 1, -30), {Color = Theme.dim, TextSize = 9})

    -- Sidebar tabs
    local tabDefs = {
        {"home", "ANA SAYFA"}, {"settings", "AYARLAR"}, {"rewards", "ÖDÜLLER"},
        {"safety", "GÜVENLİK"}, {"logs", "LOGLAR"}, {"about", "HAKKINDA"},
    }
    for i, def in ipairs(tabDefs) do
        local key, text = def[1], def[2]
        local btn = mkButton(sidebar, "  " .. text, UDim2.new(1, -12, 0, 38), UDim2.new(0, 6, 0, 8 + (i - 1) * 42),
            Theme.panel2, function() showTab(key) end, "Tab_" .. key)
        btn.TextXAlignment = Enum.TextXAlignment.Left
        tabButtons[key] = btn
    end
    mkText(sidebar, "v" .. CONFIG.Version, UDim2.new(1, -12, 0, 18), UDim2.new(0, 6, 1, -26), {
        Color = Theme.dim, TextSize = 9, Align = Enum.TextXAlignment.Center,
    })
    showTab("home")

    -- Floating reopen button (shown when the menu is closed)
    local reopen = mkButton(gui, "B", UDim2.new(0, 50, 0, 50), UDim2.new(0, 16, 0.5, -25), Theme.accent,
        function() showMenu() end, UI.ReopenName)
    reopen.Visible = false

    toggleMinimize = function()
        local minimized = window.Size.Y.Offset < 100
        window.Size = minimized and UDim2.new(0, 500, 0, 470) or UDim2.new(0, 500, 0, 60)
        sidebar.Visible = minimized
        content.Visible = minimized
        footer.Visible = minimized
        divider.Visible = minimized
    end

    -- Live view of the log buffer (throttled so mobile executors stay smooth)
    local lastLogRender = 0
    local logRenderQueued = false
    local function renderLogs()
        local now = os.clock()
        if now - lastLogRender < 0.15 then
            if not logRenderQueued then
                logRenderQueued = true
                task.delay(0.15, function()
                    logRenderQueued = false
                    renderLogs()
                end)
            end
            return
        end
        lastLogRender = now
        local box = UI.Refs and UI.Refs.LogBox
        if box then
            box:ClearAllChildren()
            local lines = State.Logs
            local total = #lines
            local startAt = math.max(1, total - 80 + 1)
            local y = 0
            for i = startAt, total do
                local line = lines[i]
                local isWarn = string.sub(line, 1, 3) == "[!]"
                mkText(box, line, UDim2.new(1, -8, 0, 16), UDim2.new(0, 4, 0, y), {
                    Color = isWarn and Theme.red or Theme.text, TextSize = 9,
                    Font = Enum.Font.Code, Name = "Line",
                })
                y = y + 16
            end
            box.CanvasSize = UDim2.new(0, 0, 0, y)
        end
        local mini = UI.Refs and UI.Refs.MiniLog
        if mini then
            local lines = State.Logs
            local n = #lines
            local out = {}
            for i = math.max(1, n - 1), n do
                out[#out + 1] = "• " .. tostring(lines[i] or "")
            end
            mini.Text = table.concat(out, "\n")
        end
    end

    local function refreshUI()
        local r = UI.Refs
        if not r then return end
        r.StatSweeps.Text = tostring(State.Stats.Sweeps)
        r.StatFires.Text = tostring(State.Stats.Fires)
        r.StatAttempts.Text = tostring(State.Stats.Attempts)
        r.StatErrors.Text = tostring(State.Stats.Errors)
        r.StatusTitle.Text = State.Safety.Stopped and "Durum: Güvenlik durdurdu"
            or (CONFIG.AutoClaim and "Durum: Otomatik açık" or "Durum: Hazır")
        r.StatusSub.Text = State.Safety.Stopped
            and ("Sebep: " .. tostring(State.Safety.StopReason or "bilinmiyor"))
            or ("Remote %d  •  ID %d  •  Buton %d"):format(
                #State.Discovered.Remotes, #State.Discovered.RewardIds, #State.Discovered.AdButtons)
        r.AutoBtn.Text = CONFIG.AutoClaim and "OTOMATİK: AÇIK" or "OTOMATİK: KAPALI"
        r.AutoBtn.BackgroundColor3 = CONFIG.AutoClaim and Theme.green or Theme.panel2
        r.PanicBtn.Text = State.Safety.Stopped and "KORUMAYI SÜRDÜR" or "ACİL DURDUR"
        r.PanicBtn.BackgroundColor3 = State.Safety.Stopped and Theme.green or Theme.red
        for key, setter in pairs(r.Toggles) do setter(CONFIG[key], true) end
        for key, setter in pairs(r.CategoryToggles) do setter(CONFIG.RewardCategories[key], true) end
        for key, box in pairs(r.Numbers) do
            if not box:IsFocused() then box.Text = tostring(CONFIG[key]) end
        end
        if r.CategorySummary then
            local parts = {}
            for _, def in ipairs(CATEGORY_DEFS) do
                local list = State.Discovered.Categories[def.key] or {}
                parts[#parts + 1] = def.label .. ": " .. #list
            end
            r.CategorySummary.Text = table.concat(parts, "   •   ")
        end
    end

    UI.Refs = {
        gui = gui, window = window, sidebar = sidebar, content = content,
        footer = footer, divider = divider, reopen = reopen,
        LogBox = logBox, MiniLog = miniLog,
        StatSweeps = statRefs.Sweeps, StatFires = statRefs.Fires,
        StatAttempts = statRefs.Attempts, StatErrors = statRefs.Errors,
        StatusTitle = statusTitle, StatusSub = statusSub, AutoBtn = autoBtn,
        PanicBtn = panicBtn, Toggles = toggles, Numbers = numbers,
        CategoryToggles = categorySetters, CategorySummary = categorySummary,
        SetBusy = function(busy, text)
            statusTitle.Text = busy and "Durum: Çalışıyor..." or "Durum: Hazır"
            if text then statusSub.Text = text end
        end,
    }

    refreshLogs = renderLogs
    uiRefresh = refreshUI
    refreshUI()
    renderLogs()

    return gui
end

showMenu = function()
    local r = UI.Refs
    if not r then return buildMenu() end
    r.window.Visible = true
    if r.reopen then r.reopen.Visible = false end
end

hideMenu = function()
    local r = UI.Refs
    if not r then return end
    r.window.Visible = false
    if r.reopen then r.reopen.Visible = true end
    stopAuto()
end

toggleMenu = function()
    local r = UI.Refs
    if not r or not r.window.Visible then showMenu() else hideMenu() end
end

-- ─────────────────────────────────────────────────────────────────────────────
-- Boot
-- ─────────────────────────────────────────────────────────────────────────────
local function boot()
    math.randomseed(os.time() + math.floor(os.clock() * 1000))
    State.Safety.StartedAt = os.clock()
    State.Safety.ArmedAt = os.clock() + (CONFIG.Stealth and randomBetween(CONFIG.StartDelay * 0.6, CONFIG.StartDelay * 1.4) or 0)

    log("Brookhaven Premium Ad Bypass loaded")
    log("PlaceId:", game.PlaceId, "JobId:", game.JobId)
    if CONFIG.Stealth then
        log(("güvenli mod açık: ilk işlem %.1f sn sonra, sweep başına en fazla %d çağrı"):format(
            State.Safety.ArmedAt - os.clock(), CONFIG.MaxCallsPerSweep))
    else
        warnf("stealth mode OFF - high call volume / ban risk increased")
    end

    if CONFIG.UIEnabled then
        local ok, err = pcall(buildMenu)
        if not ok then
            warnf("Menu build failed:", err)
        end
    end

    -- Initial scan (no firing) so user sees what's detected
    local ok, err = pcall(function()
        scanRemotes()
        collectRewardIds()
        findAdButtons()
    end)
    if not ok then warnf("initial scan error:", err) end

    local watchOk, watchErr = pcall(watchUi)
    if not watchOk then warnf("UI watcher failed:", watchErr) end

    uiRefresh()
    notify("Brookhaven Ad Bypass", "Loaded. Use the menu to Claim All / Auto.", 5)

    return {
        Sweep = sweep,
        StartAuto = startAuto,
        StopAuto = stopAuto,
        ScanRemotes = scanRemotes,
        ScanIds = collectRewardIds,
        ScanButtons = findAdButtons,
        Diagnose   = diagnose,
        OpenStore  = openRewardMenu,
        ShowMenu = showMenu,
        HideMenu = hideMenu,
        ToggleMenu = toggleMenu,
        Panic = function(reason) disarm(reason or "kullanıcı acil durdurma") end,
        Resume = resumeSafety,
        State = State,
        Config = CONFIG,
    }
end

local API = boot()

-- Expose globally for executor console usage
_G.BrookhavenAdBypass = API
shared.BrookhavenAdBypass = API

return API
