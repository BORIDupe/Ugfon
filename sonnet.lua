local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local Hub = { env = getgenv(), workers = {}, connections = {}, ready = false, closed = false }
local settings = {
    TNTCrateInterval = 5, TNTInterval = 5, GoUpAt = 255, FarmBatch = 8, UI = {},
}

function Hub.current()
    return not Hub.closed and Hub.env.__NowaitHub == Hub
end

function Hub.sledPriority()
    local cfg = Hub.env.PS99ChristmasRng
    return Hub.current() and not Hub.restoring and not Hub.stopping and type(cfg) == "table"
        and cfg.sledAuto == true and cfg.enabled ~= false and not cfg.paused
end

-- Keep only the latest failure per fixed source, never a growing log.
local Diagnostics = { errors = {}, cooldown = 10, questReports = false }

function Diagnostics.warn(source, problem, interval)
    local now, message = os.clock(), tostring(problem)
    local entry = Diagnostics.errors[source]
    if not entry then
        entry = { count = 0, skipped = 0 }
        Diagnostics.errors[source] = entry
    end
    entry.count += 1
    entry.time, entry.message = now, message
    if entry.nextPrint and now < entry.nextPrint then
        entry.skipped += 1
        return
    end
    local repeats = entry.skipped > 0 and (" (%d earlier warnings suppressed)"):format(entry.skipped) or ""
    entry.nextPrint, entry.skipped = now + (interval or Diagnostics.cooldown), 0
    warn("[nowait hub] " .. source .. ": " .. message .. repeats)
end

function Diagnostics.run(source, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then Diagnostics.warn(source, err) end
end

-- Stable order for comparing snapshots. Keep individual console messages short.
function Diagnostics.rows(title, rows)
    table.sort(rows)
    print(("%s (%d)"):format(title, #rows))
    local first, length = 1, 0
    for i, row in ipairs(rows) do
        if i > first and length + #row > 900 then
            print(table.concat(rows, "\n", first, i - 1))
            first, length = i, 0
        end
        length += #row + 1
    end
    if first <= #rows then print(table.concat(rows, "\n", first)) end
end

function Diagnostics.summary()
    local rows, now = {}, os.clock()
    for source, entry in pairs(Diagnostics.errors) do
        table.insert(rows, ("%s | %d total | %.1fs ago | %s"):format(
            source, entry.count, now - entry.time, entry.message:match("[^\r\n]+") or entry.message))
    end
    Diagnostics.rows("[nowait hub] Runtime errors since load", rows)
end

-- A worker keeps its own ticket across yields. An old coroutine can never
-- borrow the current quest's permission, even after a rapid off/on toggle.
local Motion = {
    epoch = 0, contexts = setmetatable({}, { __mode = "k" }),
    collisions = {}, -- Keep originals until activity or character cleanup restores them.
}
local Farm, QuestBot, RankBot, FishBot

function Motion.restoreCollisions(inactiveOnly)
    for part, record in pairs(Motion.collisions) do
        if not inactiveOnly or not record.active() then
            Motion.collisions[part] = nil
            pcall(function()
                if part.CanCollide == false then part.CanCollide = record.original end
            end)
        end
    end
end

function Motion.invalidate()
    Motion.epoch += 1
    Motion.owner = nil
    Motion.restoreCollisions()
    local hum = Motion.walking
    Motion.walking = nil
    if hum and hum.Parent and hum.Parent == Players.LocalPlayer.Character then
        local root = hum.Parent:FindFirstChild("HumanoidRootPart")
        if root then pcall(hum.MoveTo, hum, root.Position) end
    end
end

function Motion.ticket(active)
    return { epoch = Motion.epoch, character = Players.LocalPlayer.Character, active = active }
end

function Motion.valid(ticket)
    return ticket ~= nil and Hub.current() and not Hub.restoring and not Hub.stopping
        and ticket.epoch == Motion.epoch and ticket.character ~= nil
        and ticket.character == Players.LocalPlayer.Character
        and (Motion.owner == nil or Motion.owner == ticket) and ticket.active()
end

function Motion.allowed()
    return Motion.valid(Motion.contexts[coroutine.running()])
end

function Motion.call(ticket, fn, ...)
    if not Motion.valid(ticket) then return true, false, "cancelled" end
    local thread = coroutine.running()
    local old = Motion.contexts[thread]
    Motion.contexts[thread] = ticket
    local result = table.pack(pcall(fn, ...))
    Motion.contexts[thread] = old
    return table.unpack(result, 1, result.n)
end

function Motion.set(root, cf)
    if not Motion.allowed() or not root or root.Parent ~= Players.LocalPlayer.Character then return false end
    root.CFrame = cf
    return true
end

function Motion.pivot(character, cf)
    if not Motion.allowed() or character ~= Players.LocalPlayer.Character then return false end
    character:PivotTo(cf)
    return true
end

function Motion.walk(hum, pos)
    if not Motion.allowed() or not hum or hum.Parent ~= Players.LocalPlayer.Character then return false end
    Motion.walking = hum
    hum:MoveTo(pos)
    return true
end

function Motion.wait(seconds, stillAllowed)
    local deadline = os.clock() + seconds
    while Motion.allowed() and (not stillAllowed or stillAllowed()) do
        local left = deadline - os.clock()
        if left <= 0 then return true end
        task.wait(math.min(left, 0.2))
    end
    return false
end

-- Only these workers compete for the character, instance, event, or pet targets.
-- Others (UI, reward claims, inventory, etc.) continue during a quest.
Motion.workers = {
    autofarm = true, AutoBreakType = true, AutoDiamonds = true, AutoTPZone = true,
    AutoDig = true, AutoFish = true, AutoObby = true, AutoHatch = true, balon = true,
    AutoUpgradePot = true, AutoUpgradeEnch = true, AutoTimeTrial = true, HiddenSh = true,
    AutoTimeRewards = true, AutoVend = true, AutoMerch = true, AutoReb = true,
    AutoEventItems = true, AutoPinata = true, AutoJar = true, AutoPartyBox = true,
    AutoComet = true, AutoLBlock = true, AutoGolden = true, AutoRainbow = true,
}

-- While following roll-speed weather, only stationary farming may share
-- the character with the event travel worker. Inventory jobs can continue.
function Motion.blockedBySpeed(key)
    if not Hub.rollSpeedZone then return false end
    if key == "autofarm" and settings.FarmingType == "Nearest" then return false end
    return Motion.workers[key] == true or key == "starplatinum"
end

function Motion.worker(active, tick)
    if Motion.owner or not Players.LocalPlayer.Character then task.wait(0.2) return true end
    local ticket = Motion.ticket(active)
    return Motion.call(ticket, tick, function() return Motion.valid(ticket) end)
end

-- All connections belong to this instance, including listeners installed
-- later by an optional tab. A broken disconnect cannot interrupt unload.
function Hub.listen(signal, fn)
    local connection = signal:Connect(fn)
    table.insert(Hub.connections, connection)
    return connection
end

function Hub.disconnectAll(connections)
    for _, connection in ipairs(connections or {}) do
        pcall(function() connection:Disconnect() end)
    end
end

-- One writer per tab. Background tasks publish text, never touch labels.
function Hub.display(name)
    local view = { labels = {} }
    local last, retryAt, warned = {}, {}, false
    local function setLabel(label, text)
        label:Set(text)
    end
    function view.put(key, text)
        if not Hub.current() or Hub.stopping or last[key] == text then return end
        if os.clock() < (retryAt[key] or 0) then return end
        local ok, err = pcall(setLabel, view.labels[key], text)
        if ok then
            last[key], retryAt[key] = text, nil
            return
        end
        local reason = tostring(err)
        if reason:lower():find("lacking capability", 1, true) then
            retryAt[key] = math.huge
            if not warned then
                warned = true
                Diagnostics.warn(name .. " display", reason, 60)
            end
        else
            retryAt[key] = os.clock() + 10
            Diagnostics.warn(name .. " label " .. key, reason, 30)
        end
    end
    return view
end

function Hub.closeUI()
    local ui = Hub.ui
    Hub.ui = nil
    if type(ui) ~= "table" then return end
    local connections = ui.Connections
    if type(connections) == "table" then
        Hub.disconnectAll(connections)
        pcall(table.clear, connections)
    end
    if type(ui.Destroy) == "function" then pcall(ui.Destroy, ui) end
end

function Hub.stop()
    if Hub.closed or Hub.stopping then return end
    Hub.stopping = true
    if Farm and Farm.closeIndex then pcall(Farm.closeIndex) end
    if Hub.stopRollPool then pcall(Hub.stopRollPool) end
    if Hub.stopChristmasClock then pcall(Hub.stopChristmasClock) end
    if Hub.stopSpaceKeepalive then pcall(Hub.stopSpaceKeepalive) end
    if Hub.stopNamecallFilter then pcall(Hub.stopNamecallFilter) end
    if Hub.stopMerchant then pcall(Hub.stopMerchant) end
    if Hub.stopAntiIdle then pcall(Hub.stopAntiIdle) end
    if Hub.stopSled then pcall(Hub.stopSled) end
    if QuestBot then
        if QuestBot.stop then pcall(QuestBot.stop)
        elseif QuestBot.cancel then pcall(QuestBot.cancel, "unload") end
    end
    Motion.invalidate()
    if Hub.clearEggLookup then pcall(Hub.clearEggLookup) end
    if Hub.flush then pcall(Hub.flush) end
    if Hub.current() then
        Hub.env.scriptreexecuting = false
        Hub.env.scriptloaded = false
    end
    Hub.closed = true
    table.clear(Hub.workers)
    if Hub.restoreFeedback then pcall(Hub.restoreFeedback) end
    if Hub.restoreClient then pcall(Hub.restoreClient) end
    Hub.disconnectAll(Hub.connections)
    table.clear(Hub.connections)
    Hub.closeUI()
    if Hub.env.__UIS == Hub.controls then Hub.env.__UIS = nil end
    if Hub.env.__BreakConns == Hub.connections then Hub.env.__BreakConns = nil end
    if Hub.env.__NowaitHub == Hub then Hub.env.__NowaitHub = nil end
end

-- A dependency or UI failure after listeners are installed must unload them.
local startupOk, startupError = pcall(function()
do
    local previous = Hub.env.__NowaitHub
    if type(previous) == "table" and type(previous.stop) == "function" then pcall(previous.stop) end
    Hub.env.__NowaitHub = Hub
    Hub.env.scriptloaded = false
    Hub.env.scriptreexecuting = true
end

if not game:IsLoaded() then game.Loaded:Wait() end
if not Hub.current() then return end
local queueonteleport = queue_on_teleport or (fluxus and fluxus.queue_on_teleport)
if queueonteleport then
    queueonteleport([[
        loadstring(game:HttpGet("https://raw.githubusercontent.com/Bori9931/ugfon/main/sonnet.lua?t=" .. tostring(DateTime.now().UnixTimestampMillis)))()
    ]])
end
local playerDeadline = os.clock() + 120
while Hub.current() and not (Players.LocalPlayer and Players.LocalPlayer:GetAttribute("__LOADED")) do
    if os.clock() >= playerDeadline then
        Hub.stop()
        warn("[nowait hub] Timed out waiting for player data.")
        return
    end
    task.wait(0.1)
end
task.wait(2)
if not Hub.current() then return end
Hub.env.settings = settings

function getInviteData(sInvite)
    local success, result = pcall(function()
        return HttpService:JSONDecode(request({
            Url = "https://ptb.discord.com/api/invites/vgKHYAQ7Ps",
            Method = "GET"
        }).Body)
    end)
    if not success then warn("Failed to get invite data:\n".. tostring(result)) return end
    return success, result
end

function Invite(sInvite)
    assert(type(sInvite) == "string", "<string> Invalid invite provided")
    local success, result = getInviteData(sInvite)
    if success and result then
        request({
            Url = "http://127.0.0.1:6463/rpc?v=1", Method = "POST",
            Headers = { ["Content-Type"] = "application/json", ["Origin"] = "https://discord.com" },
            Body = HttpService:JSONEncode({
                cmd = "INVITE_BROWSER", args = { code = result.code },
                nonce = HttpService:GenerateGUID(false)
            })
        })
    end
end

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Library = ReplicatedStorage:WaitForChild("Library")
local Client = Library:WaitForChild("Client")
local function traceProblem(problem)
    local text = tostring(problem)
    if debug and type(debug.traceback) == "function" then
        local ok, trace = pcall(debug.traceback, text, 3)
        if ok and type(trace) == "string" and #trace > 0 then
            if not trace:find(text, 1, true) then trace = text .. "\n" .. trace end
            return trace
        end
    end
    return text
end

function Diagnostics.line(depth)
    if debug and type(debug.info) == "function" then
        local ok, n = pcall(debug.info, depth + 2, "l")
        if ok and type(n) == "number" and n > 0 then return n end
    end
    if debug and type(debug.traceback) == "function" then
        local ok, stack = pcall(debug.traceback, "", depth + 2)
        if ok and type(stack) == "string" then
            return tonumber(stack:match(":(%d+)") or stack:match("[Ll]ine (%d+)"))
        end
    end
end

-- All hub imports go through this function. A missing or rejected dependency
-- raises at its caller by default. "optional" logs and returns nil plus the
-- reason. "handled" leaves the same report for the feature's own diagnostics.
-- Use a module directly, or a parent and a dotted path for a protected lookup.
local function safeRequire(root, path, mode, waitSeconds)
    local function loadModule()
        local module = root
        if path then
            for segment in path:gmatch("[^.]+") do
                if waitSeconds then
                    module = module:WaitForChild(segment, waitSeconds)
                else
                    module = module:FindFirstChild(segment)
                end
                if not module then error("Missing module component " .. segment, 0) end
            end
        end
        if not module or not module:IsA("ModuleScript") then error("Expected a ModuleScript", 0) end
        local previous = 8
        if type(getthreadidentity) == "function" then
            local read, identity = pcall(getthreadidentity)
            if read and type(identity) == "number" then previous = identity end
        end
        setthreadidentity(2)
        local ok, result = pcall(require, module)
        setthreadidentity(previous)
        if not ok then error(result, 0) end
        return result
    end

    local ok, result = xpcall(loadModule, traceProblem)
    if ok then return result end

    local line = Diagnostics.line(2)
    local named, parent = pcall(function() return root:GetFullName() end)
    local id = (named and parent or tostring(root)) .. (path and ("." .. path) or "")
    local where = line and ("caller L" .. line) or "caller line unavailable"
    local message = ("Module %s | %s | %s"):format(id, where, result)
    if mode == "handled" then return nil, message end
    if mode == "optional" then
        Diagnostics.warn("Module " .. id, message, 14)
        return nil, message
    end
    error(message, 2)
end

local Save = safeRequire(Client, "Save", nil, 30)
function Hub.data()
    return Save.Get() or {}
end

function Hub.inventory(category)
    local inventory = Hub.data().Inventory
    return inventory and inventory[category] or {}
end

do
    local deadline = os.clock() + 30
    while Hub.current() do
        local ok, data = pcall(Save.Get)
        if ok and data and data.Inventory then break end
        if os.clock() >= deadline then
            Hub.stop()
            warn("[nowait hub] Inventory did not load in time.")
            return
        end
        task.wait(0.2)
    end
    if not Hub.current() then return end
end
local MapCmds = safeRequire(Client, "MapCmds")
local RagdollCmds = safeRequire(Client, "RagdollCmds")
local EggCmds = safeRequire(Client, "EggCmds")
local EggsUtil = safeRequire(Library, "Util.EggsUtil")
local OrbCmds = safeRequire(Client, "OrbCmds.Orb")
local ZoneCmds = safeRequire(Client, "ZoneCmds")
local ultimate_func = safeRequire(Client, "UltimateCmds")
local ZoneFlags = safeRequire(Library, "Directory.ZoneFlags")
local ZoneFlagCmds = safeRequire(Client, "ZoneFlagCmds")
local PetModule = safeRequire(Client, "PlayerPet", nil, 30)
local Gamepasses = safeRequire(Client, "Gamepasses", "optional")

local LootbagMod = Client:FindFirstChild("Lootbag") or Client:FindFirstChild("LootbagCmds")
local Lootbag = LootbagMod and safeRequire(LootbagMod, nil, "optional")

local maps = workspace:FindFirstChild("Map4") or workspace:FindFirstChild("Map") or workspace:FindFirstChild("Map2") or workspace:FindFirstChild("Map3")

local EnchMachine, PotMachine
if maps and maps.Name ~= "Map4" then
    if maps.Name == "Map" then
        EnchMachine = CFrame.new(914.632019, 13.4782829, 481.910858, 0, 0, 1, 0, 1, -0, -1, 0, 0)
        PotMachine = CFrame.new(531.900635, 17.1073589, 325.27002, 1, 0, 0, 0, 1, 0, 0, 0, 1)
    else
        local shared = maps.Name == "Map3"
            and CFrame.new(-10159.6143, -0.104528002, -7368.42969, -0.984812617, 0, 0.173621148, 0, 1, 0, -0.173621148, 0, -0.984812617)
            or CFrame.new(-9906.14258, 14.7773438, -578.316406, 0, 0, -1, 0, 1, 0, 1, 0, 0)
        EnchMachine, PotMachine = shared, shared
    end
end

local RandomEventCmds = safeRequire(Client, "RandomEventCmds")
local CurrencyCmds = safeRequire(Client, "CurrencyCmds")
local HiddenPresents = getsenv(game.Players.LocalPlayer.PlayerScripts.Scripts.Game.Misc["Hidden Presents"])
local ShinyRelics = getsenv(game.Players.LocalPlayer.PlayerScripts.Scripts.Game.Misc["Shiny Relics"])
local RequestRelics = ShinyRelics.RequestRelics
local RelicClicked = ShinyRelics.RelicClicked
local GetActive = HiddenPresents.GetActive
local Clicked = HiddenPresents.Clicked
local ZonesUtil = safeRequire(Library, "Util.ZonesUtil")
local CalcPotionsPerTierRequired = safeRequire(Library, "Balancing.CalcPotionsPerTierRequired")
local CalcEnchantsPerTierRequired = safeRequire(Library, "Balancing.CalcEnchantsPerTierRequired")
local CalcEggPricePlayer = safeRequire(Library, "Balancing.CalcEggPricePlayer")
local InstancingCmds = safeRequire(Client, "InstancingCmds")
local SprinklerCmds = safeRequire(Client, "SprinklerCmds")
local EggsFolder = workspace

local rarity = { "Basic", "Rare", "Epic", "Legendary", "Mythical", "Exotic", "Divine", "Superior", "Celestial" }
local jartab = {"Any"}
local toytab = {}
local VendingMachines = {}
local merchants = {}
local Instances = {}
local merchBlacklist = {SnowMerchant = false, IndexMerchant = false}

local Store = {
    folder = "nowaithub/ps99/",
    flags = { AutoSave = "AutoSave", AutoLoad = "AutoLoad" },
    timer = false,
}

function Store.read(name)
    if not isfile or not readfile then
        if name == "settings" then Store.protected = true end
        return nil
    end
    local path = Store.folder .. name .. ".txt"
    local ok, data = pcall(function()
        if isfile(path) then return readfile(path) end
    end)
    if ok then return data end
    warn("[nowait hub] Cannot read " .. name .. ": " .. tostring(data))
    if name == "settings" then Store.protected = true end
    return nil
end

function Store.write(name, value)
    if not Hub.current() or not writefile then return false end
    local ok, err = pcall(function()
        if makefolder and isfolder then
            if not isfolder("nowaithub") then makefolder("nowaithub") end
            if not isfolder("nowaithub/ps99") then makefolder("nowaithub/ps99") end
        end
        writefile(Store.folder .. name .. ".txt", value)
    end)
    if not ok then warn("[nowait hub] Cannot write " .. name .. ": " .. tostring(err)) end
    return ok
end

function Store.readProfile()
    local raw = Store.read("settings")
    if not raw then return nil end
    local ok, profile = pcall(HttpService.JSONDecode, HttpService, raw)
    if not ok or type(profile) ~= "table" or not raw:find("^%s*{")
        or (profile.UI ~= nil and type(profile.UI) ~= "table") then
        Store.protected = true
        warn("[nowait hub] Invalid settings file. Autosave paused until manual save or reset.")
        return nil
    end
    Store.protected = false
    return profile
end

for key, name in pairs(Store.flags) do
    settings[key] = Store.read(name) == "true"
end

local function cleanSetting(v, depth)
    local t = typeof(v)
    if t == "string" or t == "boolean" then return v end
    if t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return nil end
        return v
    end
    if t == "Color3" then return { __c3 = { v.R, v.G, v.B } } end
    if t == "EnumItem" then return v.Name end
    if t == "table" and depth < 8 then
        local n, maxI = 0, 0
        for k in pairs(v) do
            n += 1
            if type(k) == "number" and k > maxI then maxI = k end
        end
        local out = {}
        if n > 0 and maxI == n and #v == n then
            for i = 1, n do
                local c = cleanSetting(v[i], depth + 1)
                if c == nil then c = "" end
                out[i] = c
            end
        else
            for k, val in pairs(v) do
                local c = cleanSetting(val, depth + 1)
                if c ~= nil then out[tostring(k)] = c end
            end
        end
        return out
    end
    return nil
end

function saveSettings()
    if not Hub.current() or not Hub.ready or Hub.restoring then return false end
    Store.due = nil
    local ok, json = pcall(function()
        Hub.controls.snapshot()
        return HttpService:JSONEncode(cleanSetting(settings, 0))
    end)
    if not ok then
        warn("[nowait hub] Settings encoding failed: " .. tostring(json))
        return false
    end
    if not Store.write("settings", json) then return false end
    Store.dirty, Store.pendingChanges = false, false
    Store.protected = false
    return true
end

-- Keep only one delayed callback, even while a slider is being dragged.
function Store.commit()
    if not Hub.current() then return end
    local due = Store.due
    if due then
        local remaining = due - os.clock()
        if remaining > 0 then
            task.delay(remaining, Store.commit)
            return
        end
    end
    Store.timer, Store.due = false, nil
    if due and settings.AutoSave and not Store.protected and not Store.resetting then
        saveSettings()
    end
end

function Store.schedule()
    if not Hub.ready or Hub.restoring or Store.resetting or not settings.AutoSave or Store.protected then return end
    Store.dirty, Store.due = true, os.clock() + 1
    if Store.timer then return end
    Store.timer = true
    task.delay(1, Store.commit)
end

function Hub.flush()
    if Store.dirty and settings.AutoSave and not Store.protected and not Store.resetting then saveSettings() end
end

function Find(parent, name)
    return parent and parent:FindFirstChild(name, true)
end

local Directory = safeRequire(Library, "Directory")
local Net = ReplicatedStorage:WaitForChild("Network")

function updateMerch()
    merchants = {}
    for i,v in pairs(Directory.Merchants) do
        if i and merchBlacklist[i] == nil then table.insert(merchants, i) end
    end
end
function updateVend()
    VendingMachines = {}
    for i,v in pairs(Directory.VendingMachines) do table.insert(VendingMachines, v.MachineName) end
end

local toyremote = {
    ["Squeaky Toy"] = Net:WaitForChild("SqueakyToy_Consume"),
    ["Toy Ball"] = Net:WaitForChild("ToyBall_Consume"),
    ["Toy Bone"] = Net:WaitForChild("ToyBone_Consume")
}

function GetCurrentZone() return MapCmds.GetCurrentZone() end
function GetActiveFlag(arg) local b = ZoneFlagCmds.GetActiveFlag(arg) return b or "No flag" end
function Zone_Unlocked(arg) return ZoneCmds.Owns(arg) end
local bestZoneCache = { t = -1 }
function GetBestZone()
    if os.clock() - bestZoneCache.t > 2 or not bestZoneCache.v then
        local z = ZoneCmds.GetMaximumZone()
        if not z then return bestZoneCache.v or {} end
        bestZoneCache.v = { id = z["_id"], walk = z["_script"] }
        bestZoneCache.t = os.clock()
    end
    return bestZoneCache.v
end
function GetIdCoin(arg) return safeRequire(Client, "BreakableFrontend").Get(arg) end

local vipCache = { v = nil, expires = 0 }
function OwnsVIP()
    if vipCache.v == true then return true end
    local passes = Hub.data().Gamepasses
    if passes and passes.VIP == true then
        vipCache.v = true
    elseif os.clock() >= vipCache.expires then
        vipCache.expires = os.clock() + 3
        local ok, owned = false, nil
        if Gamepasses then ok, owned = pcall(function() return Gamepasses.Owns("VIP") end) end
        if ok and type(owned) == "boolean" then
            vipCache.v = owned
        elseif passes and passes.VIP == false then
            vipCache.v = false
        else
            vipCache.v = nil
        end
    end
    return vipCache.v
end

function Hub.miscItems(needle, exclude, format)
    local items = {}
    for uid, item in pairs(Hub.inventory("Misc")) do
        local id = item.id
        if type(id) == "string" and id ~= exclude and id:find(needle, 1, true) then
            if format == "id" then
                table.insert(items, id)
            elseif format == "uid" then
                table.insert(items, uid)
            else
                local entry = { id = id, uid = uid }
                if format == "stack" then entry.amount = item._am or 1 end
                if format == "flag" then entry.amount = item._am end
                table.insert(items, entry)
            end
        end
    end
    return items
end

function Hub.miscUid(id)
    if not id then return nil end
    for uid, item in pairs(Hub.inventory("Misc")) do
        if item.id == id then return uid end
    end
end

function GetBundles() return Hub.miscItems("Bundle", nil, "stack") end
function GetGifts() return Hub.miscItems("Gift", nil, "stack") end
function GetToys() return Hub.miscItems("Toy", "Toy Bundle") end
function GetJarUid() return Hub.miscItems("Jar") end
function SpinnyList() return Hub.miscItems("Spinny", nil, "id") end
function GetSprinklerUid() return Hub.miscItems("Sprinkler", nil, "uid") end
function Quest_GetFlags() return Hub.miscItems("Flag", "Flag Bundle", "flag") end
function GetFlags(id) return Hub.miscUid(id) end
function GetFlags2() return Hub.miscItems("Flag", "Flag Bundle", "id") end
function GetBucket() return Hub.miscUid("Bucket") ~= nil end

function Hub.eggCost(egg)
    if not egg then return nil end
    setthreadidentity(2)
    local ok, cost = pcall(CalcEggPricePlayer, egg)
    setthreadidentity(8)
    if ok and type(cost) == "number" and cost > 0 then return cost end
end

function CanAfford_Egg(egg, amount)
    local id = type(egg) == "table" and egg.id or egg
    local entry = Directory.Eggs[id]
    local price = Hub.eggCost(entry)
    return price ~= nil and CurrencyCmds.CanAfford(entry.currency, price * (amount or 1)) or false
end

function CalcMaxEggOpen(id)
    if not id then return nil end
    local egg = Directory.Eggs[id]
    local price = Hub.eggCost(egg)
    if not price then return nil end
    local coins = CurrencyCmds.Get(Directory.Currency[egg.currency])
    if type(coins) ~= "number" then return nil end
    return math.max(0, math.floor(coins / price))
end

function eggcount(id)
    local purchased = Hub.data().PurchasedEggs
    return purchased and purchased[id] or 0
end

function CheckBuff(id)
    local buffs = Hub.data().Buffs
    return buffs ~= nil and buffs[id] == nil
end

function SortZones(a, b)
    if a == b then return false end
    if a == "Best Zone" or b == "Best Zone" then return a == "Best Zone" end
    local left = tonumber(a:match("%d+")) or math.huge
    local right = tonumber(b:match("%d+")) or math.huge
    if left == right then return a < b end
    return left < right
end

local zoneList = {"Best Zone"}
if maps then
    for i,v in pairs(maps:GetChildren()) do if v.Name ~= "SHOP" then table.insert(zoneList, v.Name) end end
    table.sort(zoneList, SortZones)
end

function GetPetsTiers(filter)
    local t = {}
    local PetsDir = Directory.Pets
    local skipShiny = settings.GRSkipShiny ~= false
    for i,v in pairs(Hub.inventory("Pet")) do
        local p = PetsDir[v.id]
        if p and not p.preventGolden and not p.huge and not p.exclusiveLevel and not p.titanic
            and (not filter or filter[v.id]) and not (skipShiny and v.sh) then
            table.insert(t, { id = i, name = v.id, amount = v._am or 1, tier = v.pt or "Normal" })
        end
    end
    return t
end

function EggPetSet(forceBest)
    local s = settings
    local id
    if not forceBest and s.GREgg == "Selected Egg" and s.egg then id = s.egg
    else
        local q = Quest_GetBestEgg()
        id = q and q.id
    end
    local egg = id and Directory.Eggs[id]
    if not egg or type(egg.pets) ~= "table" then return nil end
    local set = {}
    for _, p in pairs(egg.pets) do
        local n = type(p) == "table" and p[1]
        if n then set[n] = true end
    end
    return set, id
end

function GRTick(kind)
    local s = settings
    local flag = kind == "Golden" and "AutoGolden" or "AutoRainbow"
    local filter
    if s.GRBestOnly then
        filter = EggPetSet()
        if not filter then return end
    end
    local keep = math.max(0, tonumber(s.GRKeep) or 0)
    local want = kind == "Golden" and "Normal" or 1
    local remote = Net:WaitForChild(kind == "Golden" and "GoldMachine_Activate" or "RainbowMachine_Activate")
    for _, p in ipairs(GetPetsTiers(filter)) do
        if not Motion.allowed() or not s[flag] then break end
        if p.tier == want then
            local n = math.floor((p.amount - keep) / 10)
            local cap = tonumber(s.PetaAmount)
            if cap and cap > 0 and cap < n then n = cap end
            if n > 0 then
                remote:InvokeServer(p.id, n)
                task.wait(0.25)
            end
        end
    end
end

function PotsTable()
    local names = {}
    for name in pairs(Directory.Potions) do table.insert(names, name) end
    return names
end

function GetMaxEggOpen()
    setthreadidentity(2)
    local ok, count = pcall(EggCmds.GetMaxHatch)
    setthreadidentity(8)
    return ok and count or 0
end

local function DoMinefield()
    local minestbl = workspace.__THINGS.__INSTANCE_CONTAINER.Active.Minefield.Mines:GetChildren()
    local fire = Net:WaitForChild("Instancing_FireCustomFromClient", 5)
    if not fire then error("minefield unavailable") end
    for i,v in pairs(minestbl) do
        if not Motion.allowed() then return end
        RagdollCmds.CancelLocal()
        if i % 15 == 9 and v.Pad.BrickColor == BrickColor.new("Dark taupe") then
            fire:FireServer("Minefield", "PressedMine", i)
        elseif i % 15 == 9 and v.Pad.BrickColor == BrickColor.new("Really red") then
            fire:FireServer("Minefield", "PressedMine", i+math.random(1,2))
            RagdollCmds.CancelLocal()
        end
    end
    for i,v in pairs(minestbl) do
        if not Motion.allowed() then return end
        RagdollCmds.CancelLocal()
        if i>(#minestbl - 15) and v.Pad.BrickColor == BrickColor.new("Lime green") then
            if not Motion.set(Players.LocalPlayer.Character.HumanoidRootPart, v.Pad.CFrame + Vector3.new(10, 15, 0)) then return end
            task.wait(1)
            break
        end
    end
end

function romanToArabic(roman)
    local romanNumerals = {I = 1,V = 5,X = 10,L = 50,C = 100,D = 500,M = 1000}
    local arabic, prevValue = 0, 0
    for i = #roman, 1, -1 do
        local value = romanNumerals[string.upper(roman:sub(i, i))]
        if not value then return nil end
        if value < prevValue then arabic = arabic - value else arabic = arabic + value end
        prevValue = value
    end
    return arabic
end

function Quest_GetBestEgg()
    local bestegg, bestpart, bestnumber = nil, nil, nil
    setthreadidentity(2)
    local okN, num = pcall(EggCmds.GetHighestEggNumberAvailable)
    local xd = okN and num and EggsUtil.GetByNumber(num)
    setthreadidentity(8)
    if xd then bestegg = xd._id; bestnumber = num end
    for _, v in ipairs(EggsFolder:GetChildren()) do
        local number = tonumber(v.Name:match("(%d+)"))
        if bestnumber and number and number == bestnumber then bestpart = v end
    end
    return { id = bestegg, number = bestnumber, part = bestpart }
end

updateVend()
updateMerch()

local Reg = { ids = {}, kindNames = {}, kindWords = {} }
function Reg.norm(s) return (tostring(s):lower():gsub("[^%a%d]", "")) end
Reg.KINDS = {
    { "Diamonds", { "diamond" } },
    { "Superior Mini-Chests", { "superior", "mini", "chest" } },
    { "Mini-Chests", { "mini", "chest" } },
    { "Crates", { "crate" } },
    { "Presents", { "present" } },
    { "Safes", { "safe" } },
    { "Vaults", { "vault" } },
    { "Coin Piles", { "coins" } },
    { "Comets", { "comet" } },
    { "Lucky Blocks", { "lucky", "block" } },
    { "Pinatas", { "pinata" } },
}
do
    local function loadDir(dn)
        local m = Library.Directory:FindFirstChild(dn)
        if not m or not m:IsA("ModuleScript") then return nil end
        local d = safeRequire(m, nil, "optional")
        return type(d) == "table" and d or nil
    end
    for _, dn in ipairs({ "Breakables", "Chests" }) do
        local d = loadDir(dn)
        if d then
            for k, v in pairs(d) do
                local id = type(v) == "table" and v._id or k
                if id then Reg.ids[Reg.norm(id)] = dn end
            end
        end
    end
    for _, kd in ipairs(Reg.KINDS) do
        local hit = false
        for id in pairs(Reg.ids) do
            local all = true
            for _, w in ipairs(kd[2]) do if not id:find(w, 1, true) then all = false break end end
            if all then hit = true break end
        end
        if hit then
            table.insert(Reg.kindNames, kd[1])
            Reg.kindWords[kd[1]] = kd[2]
        end
    end
end
if #Reg.kindNames == 0 then
    for _, kd in ipairs(Reg.KINDS) do
        table.insert(Reg.kindNames, kd[1])
        Reg.kindWords[kd[1]] = kd[2]
    end
end
function Reg.Words(name) return Reg.kindWords[name] end

local coolOf = {}
local function collectSupplies(nameKey, active)
    local Network = Net
    local now = os.clock()
    for name in pairs(DailyRewardsTbl or {}) do
        local n = tostring(name)
        if not active() then return end
        if string.find(n, nameKey, 1, true) and now > (coolOf[n] or 0) then
            local ok, res = pcall(function() return Network.DailyRewards_Redeem:InvokeServer(n) end)
            if not (ok and res) then coolOf[n] = now + 120 end
        end
    end
    for _, mname in ipairs(VendingMachines) do
        local n = tostring(mname)
        if not active() then return end
        if string.find(n, nameKey, 1, true) and now > (coolOf[n] or 0) then
            local ok, res = pcall(function() return Network.VendingMachines_Purchase:InvokeServer(n, 1) end)
            if not (ok and res) then coolOf[n] = now + 60 end
        end
    end
end

local function RandomEventsInCurrent()
    local cur = GetCurrentZone()
    for _, v in pairs(RandomEventCmds.GetActive()) do if v.parentID == cur then return true end end
    return false
end

local EVENT_ITEMS = {
    Jar = { "Jar", "CoinJar_Spawn" },
    PartyBox = { "Party Box", "PartyBox_Consume" },
    Comet = { "Comet", "Comet_Spawn" },
    LuckyBlock = { "Lucky Block", "MiniLuckyBlock_Consume" },
    Pinata = { "Pinata", "MiniPinata_Consume" },
}
local evCooldown = {}
local function eventItem(kind, wantedId)
    local def = EVENT_ITEMS[kind]
    if not def then return end
    for uid, item in pairs(Hub.inventory("Misc")) do
        local id = tostring(item.id):gsub("ñ", "n"):gsub("Ñ", "N")
        if id:find(def[1], 1, true) and not id:find("Bundle", 1, true)
            and (not wantedId or id:find(wantedId, 1, true)) and (item._am or 1) > 0 then
            return uid
        end
    end
end

local function UseEventItem(kind, wantedId, eligible)
    local def = EVENT_ITEMS[kind]
    local allowed = eligible or Motion.allowed
    if not def or not allowed() then return false, "cancelled", "temporary" end
    if os.clock() < (evCooldown[kind] or 0) then return false, "wait" end
    if RandomEventsInCurrent() then return false, "active" end
    local uid = eventItem(kind, wantedId)
    if not uid then return false, "no " .. kind .. " item", "resource" end
    local remote = Net:FindFirstChild(def[2])
    if not remote then return false, "event unavailable", "temporary" end
    if not allowed() then return false, "cancelled", "temporary" end
    if not Motion.owner and QuestBot and QuestBot.eventBlocked(kind) then return false, "wait" end
    evCooldown[kind] = os.clock() + 0.4
    local result, reason = remote:InvokeServer(uid)
    if result == false then return false, tostring(reason or "event rejected"), "rejected" end
    return true
end

function GetPresentTable(Pre)
    if Pre then for i,v in next, getupvalue(GetActive, 1) do if v.Model == Pre then return v end end end
end
function getShiny(Shin)
    if Shin then for i,v in next, getupvalue(RequestRelics,1) do if v.Model == Shin then return v end end end
end

for i,v in next, workspace.__THINGS.Instances:GetChildren() do
    local name = v.Name
    if not table.find(Instances, name) and (name:find("Obby") or name:find("Minecart")
        or name:find("Minefield") or name:find("Atlantis")) then
        table.insert(Instances, v.Name)
    end
end

function GetActiveSprinkler(arg) local b = SprinklerCmds.GetActiveSprinkler(arg) return b or "No Sprinkler" end

function GetUlt_Name() return Hub.data().EquippedUltimateId end

function CanUlt()
    local id = GetUlt_Name()
    if id then return ultimate_func.IsCharged(id) or nil end
end

function GetAllEggs()
    if Hub.eggs then return Hub.eggs end
    local sorted = {}
    for _, egg in pairs(Directory.Eggs) do
        if egg._id and tonumber(egg.eggNumber) then table.insert(sorted, egg) end
    end
    table.sort(sorted, function(a, b) return tonumber(a.eggNumber) < tonumber(b.eggNumber) end)
    local eggs = { name = {}, number = {}, byName = {}, byNumber = {} }
    for i, egg in ipairs(sorted) do
        local id, number = egg._id, egg.eggNumber
        eggs.name[i], eggs.number[i] = id, number
        eggs.byName[id] = eggs.byName[id] or number
        eggs.byNumber[tonumber(number)] = eggs.byNumber[tonumber(number)] or id
    end
    if #sorted > 0 then Hub.eggs = eggs end
    return eggs
end

function GetEggNumberByName(name)
    return GetAllEggs().byName[name]
end

do
    local eggPartCache, eggNumbersByModel, eggMissUntil = {}, {}, {}
    local eggMapNames = { Map = true, Map2 = true, Map3 = true, Map4 = true }
    local eggScan, eggScanConnection, eggRemovalConnection

    local function eggScanFrame(node, deep)
        return { node = node, deep = deep, nextChild = 1 }
    end

    local function cacheEggModel(number, model)
        local previous = eggPartCache[number]
        if previous then eggNumbersByModel[previous] = nil end
        if model then
            local oldNumber = eggNumbersByModel[model]
            if oldNumber then eggPartCache[oldNumber] = nil end
            eggNumbersByModel[model] = number
        end
        eggPartCache[number] = model
    end

    local function eggRemoving(model)
        local number = eggNumbersByModel[model]
        if number then cacheEggModel(number, nil) end
        local scan = eggScan
        if not scan then return end
        -- DescendantRemoving runs before the old parent is changed. A root or
        -- subtree removal releases the complete cursor without a cache sweep.
        if model.Parent == workspace or scan.rootSet[model] or scan.frameSet[model] then eggScan = nil return end
        local ancestor = model
        while ancestor and ancestor ~= workspace do
            if scan.rootSet[ancestor] then eggScan = nil return end
            ancestor = ancestor.Parent
        end
    end

    function Hub.clearEggLookup()
        eggScan = nil
        table.clear(eggPartCache)
        table.clear(eggNumbersByModel)
        table.clear(eggMissUntil)
        if eggScanConnection then pcall(function() eggScanConnection:Disconnect() end) end
        if eggRemovalConnection then pcall(function() eggRemovalConnection:Disconnect() end) end
        eggScanConnection, eggRemovalConnection = nil, nil
    end

    local function eggCacheValid(model, number)
        if not model or not model.Parent or not model:IsDescendantOf(workspace) then return false end
        local things = workspace:FindFirstChild("__THINGS")
        local eggs = things and things:FindFirstChild("Eggs")
        if model.Parent == workspace or model.Parent == eggs then
            return not model.Name:find("^Map") and (model:IsA("Model") or model:IsA("BasePart"))
                and tonumber(model.Name:match("%d+")) == number
        end
        if not model:IsA("Model") or tonumber(model.Name:match("^(%d+)%s*|")) ~= number then return false end
        local root = model.Parent
        while root and root.Parent ~= workspace do root = root.Parent end
        return root ~= nil and eggMapNames[root.Name] == true and workspace:FindFirstChild(root.Name) == root
    end

    local function stepEggScan()
        if not Hub.current() or Hub.stopping then eggScan = nil return end
        local scan = eggScan
        if not scan then return end
        -- Keep live root/frame cursors for infrequent callers; release the child
        -- snapshots while idle. Hierarchy removal and unload release the cursor.
        if os.clock() >= scan.demandUntil then scan.snapshots = nil return end
        if not scan.snapshots then scan.snapshots = {} end
        local snapshots = scan.snapshots
        local deadline = os.clock() + 0.001
        for _ = 1, 128 do
            local frames = scan.frames
            local frame = frames[#frames]
            if not frame then
                frame = scan.roots[scan.nextRoot]
                if not frame then eggScan = nil return end
                scan.nextRoot += 1
                frames[1] = frame
                scan.frameSet[frame.node] = true
            end
            local node = frame.node
            if node ~= workspace and not node:IsDescendantOf(workspace) then
                frames[#frames] = nil
                scan.frameSet[node] = nil
                snapshots[frame] = nil
            else
                -- Enumerate one container per step, never a full descendant array.
                local children = snapshots[frame]
                if not children then
                    children = node:GetChildren()
                    frame.childCount = #children
                    snapshots[frame] = children
                end
                if frame.nextChild > frame.childCount then
                    frames[#frames] = nil
                    scan.frameSet[node] = nil
                    snapshots[frame] = nil
                else
                    local model = children[frame.nextChild]
                    frame.nextChild += 1
                    if model and model.Parent == node then
                        local number
                        if frame.deep then
                            if model:IsA("Model") then number = tonumber(model.Name:match("^(%d+)%s*|")) end
                            frames[#frames + 1] = eggScanFrame(model, true)
                            scan.frameSet[model] = true
                        elseif not model.Name:find("^Map") and (model:IsA("Model") or model:IsA("BasePart")) then
                            number = tonumber(model.Name:match("%d+"))
                        end
                        if number and eggCacheValid(model, number) then
                            if not eggCacheValid(eggPartCache[number], number) then cacheEggModel(number, model) end
                            eggMissUntil[number] = nil
                        end
                    end
                end
            end
            if os.clock() >= deadline then return end
        end
    end

    function GetEggModelByNumber(arg)
        local number = tonumber(arg)
        if not number or not Hub.current() or Hub.stopping then return false end
        local cached = eggPartCache[number]
        if eggCacheValid(cached, number) then return cached end
        cacheEggModel(number, nil)
        local now = os.clock()
        if eggScan then eggScan.demandUntil = now + 2 end
        if now < (eggMissUntil[number] or 0) then return false end
        eggMissUntil[number] = now + 1
        if not eggScan then
            local roots = { eggScanFrame(workspace) }
            local things = workspace:FindFirstChild("__THINGS")
            local eggs = things and things:FindFirstChild("Eggs")
            if eggs then roots[#roots + 1] = eggScanFrame(eggs) end
            for _, name in ipairs({ "Map", "Map2", "Map3", "Map4" }) do
                local map = workspace:FindFirstChild(name)
                if map then roots[#roots + 1] = eggScanFrame(map, true) end
            end
            local rootSet = {}
            for _, root in ipairs(roots) do rootSet[root.node] = true end
            eggScan = { roots = roots, rootSet = rootSet, nextRoot = 1, frames = {}, frameSet = {}, demandUntil = now + 2 }
        end
        if not eggRemovalConnection then eggRemovalConnection = Hub.listen(workspace.DescendantRemoving, eggRemoving) end
        if not eggScanConnection then
            eggScanConnection = Hub.listen(game:GetService("RunService").Heartbeat, stepEggScan)
        end
        return false
    end
end

if not settings.oldCollect1 or not settings.oldCollect2 then
    settings.oldCollect1 = OrbCmds.CollectDistance
    settings.oldCollect2 = OrbCmds.DefaultPickUpDistance
end

function GetNextZone() return (ZoneCmds.GetNextZone()) end

function GetZal()
    local data = Hub.data()
    return { Twitter = data.IsFollowingOnTwitter, Group = data.GroupVerification, VIP = data.Gamepasses and data.Gamepasses.VIP or false }
end

for i,v in next, getgc(true) do
    if type(v) == "table" then
        if rawget(v, "DailyDiamonds1") or rawget(v, "DailyDiamonds2") then DailyRewardsTbl = v end
    end
end

local function Teleport(pos)
    return Motion.pivot(Players.LocalPlayer.Character, CFrame.new(pos))
end

local blacklist = {}
local zalData = GetZal()
if not zalData.VIP then blacklist["VIPRewards"] = true end
if not zalData.Twitter then blacklist["SocialRewards"] = true end
if not zalData.Group then blacklist["GroupRewards"] = true end

function CurrentActive()
    local things = workspace:FindFirstChild("__THINGS")
    local container = things and things:FindFirstChild("__INSTANCE_CONTAINER")
    local active = container and container:FindFirstChild("Active")
    return active and active:GetChildren()[1]
end

-- Confirm the replicated instance before starting another transition. The
-- server can finish an earlier request after its original owner was cancelled.
function Motion.instance(target)
    if not Motion.allowed() then return false, "cancelled", "movement" end
    local function arrived()
        if not target then return not InstancingCmds.IsInInstance() end
        local model = CurrentActive()
        return model and model.Name == target and InstancingCmds.IsInInstance()
    end
    local function awaitTransition(trip)
        while Motion.allowed() and os.clock() < trip.deadline do
            local model = CurrentActive()
            local inside = InstancingCmds.IsInInstance()
            if (not trip.target and not inside) or (inside and model and model.Name == trip.target) then break end
            task.wait(0.15)
        end
        if Motion.trip == trip and Motion.allowed() then Motion.trip = nil end
    end
    if Motion.trip then awaitTransition(Motion.trip) end
    if not Motion.allowed() then return false, "cancelled", "movement" end
    if arrived() then return true end
    if target and InstancingCmds.IsInInstance() then
        local ok, why, category = Motion.instance(nil)
        if not ok then return false, why, category end
    end
    if not Motion.allowed() then return false, "cancelled", "movement" end
    local trip = { target = target, deadline = os.clock() + 8 }
    Motion.trip = trip
    setthreadidentity(2)
    local ok, result
    if target then ok, result = pcall(InstancingCmds.Enter, target)
    else ok, result = pcall(InstancingCmds.Leave) end
    setthreadidentity(8)
    if not ok or result == false then
        if Motion.trip == trip then Motion.trip = nil end
        if not ok then error(result, 0) end
        return false, "instance transition rejected", "rejected"
    end
    awaitTransition(trip)
    if not Motion.allowed() or not arrived() then
        return false, "instance transition timed out: " .. tostring(target or "exit"), "movement"
    end
    return true
end

local function Noclip()
    if not Motion.allowed() then return end
    local ticket = Motion.contexts[coroutine.running()]
    for _, part in ipairs(Players.LocalPlayer.Character:GetChildren()) do
        if part:IsA("BasePart") then
            local record = Motion.collisions[part]
            if record then
                record.active = ticket.active
            elseif part.CanCollide then
                Motion.collisions[part] = { original = part.CanCollide, active = ticket.active }
            end
            part.CanCollide = false
            part.Velocity = Vector3.new(0, 0, 0)
        end
    end
end

function Hub.digContext()
    local instance = CurrentActive()
    local important = instance and instance:FindFirstChild("Important")
    local character = Players.LocalPlayer.Character
    local root = character and character:FindFirstChild("HumanoidRootPart")
    return important, root
end

do
    local blocked = Color3.fromRGB(17, 17, 17)
    local magicColor = Color3.fromRGB(98, 37, 209)

    function Hub.nearestBlocks(important, root)
        local blocks = important and important:FindFirstChild("ActiveBlocks")
        if not blocks or not root then return nil, nil end
        local origin = root.Position
        local best, magic
        local bestDistance, magicDistance = math.huge, math.huge
        for _, part in ipairs(blocks:GetChildren()) do
            if not part:IsA("BasePart") or part.Color == blocked then continue end
            local distance = (origin - part.Position).Magnitude
            if part.Color == magicColor then
                if distance <= magicDistance then magic, magicDistance = part, distance end
            elseif distance <= bestDistance then
                best, bestDistance = part, distance
            end
        end
        return best, magic
    end
end

function GetBlock()
    local block = Hub.nearestBlocks(Hub.digContext())
    return block
end

function GetMagic()
    local _, magic = Hub.nearestBlocks(Hub.digContext())
    return magic
end

function GetChest(important, root, ignoreTier)
    if ignoreTier == nil then ignoreTier = settings.ignorebelow4tier end
    if not important then important, root = Hub.digContext() end
    local chests = important and important:FindFirstChild("ActiveChests")
    if not chests or not root then return nil end
    local origin, closest, bestDistance = root.Position, nil, math.huge
    for _, chest in ipairs(chests:GetChildren()) do
        if not chest:IsA("Model") then continue end
        if ignoreTier then
            local bottom = chest:FindFirstChild("Bottom")
            local texture = bottom and bottom:IsA("MeshPart") and bottom.TextureID
            if texture ~= "rbxassetid://15171729197" and texture ~= "rbxassetid://15171789290" then continue end
        end
        local distance = (origin - chest:GetPivot().Position).Magnitude
        if distance < bestDistance then closest, bestDistance = chest, distance end
    end
    return closest
end

local function Dig(active, questArea)
    active = active or function() return Hub.current() and settings.AutoDig end
    if not active() then return end
    local area = questArea or settings.DigArea
    if area ~= "Digsite" and area ~= "AdvancedDigsite" then return false, "no digsite selected", "resource" end
    local entered, why, category = Motion.instance(area)
    if not entered then return false, why, category end
    local important, hrp = Hub.digContext()
    local block, magic = Hub.nearestBlocks(important, hrp)
    local chest = GetChest(important, hrp, not questArea and settings.ignorebelow4tier)
    if not active() or not important or not hrp then return true, "loading digsite" end
    if not block and not chest and not magic then return false, "no digsite targets", "targets" end
    local fire = Net:WaitForChild("Instancing_FireCustomFromClient", 5)
    if not fire or not active() then return false, "digsite unavailable", "temporary" end
    if block then
        local coord = block:GetAttribute("Coord")
        if not coord then return true, "loading block" end
        if coord.Y >= settings.GoUpAt then
            local top = important:FindFirstChild("TunnelTop")
            if top then Motion.set(hrp, top.CFrame) end
            task.wait(1) return true, "returning to tunnel"
        end
        Noclip()
        if not Motion.set(hrp, block.CFrame) then return false end
        fire:FireServer(important.Parent.Name, "DigBlock", coord)
    end
    if (questArea or settings.DigChest) and chest then
        Noclip()
        if not Motion.set(hrp, chest:GetPivot()) then return false end
        task.wait(.1)
        if not active() or not chest.Parent or not important.Parent then return end
        fire:FireServer(important.Parent.Name, "DigChest", chest:GetAttribute("Coord"))
        task.wait(.25)
    end
    if active() and settings.CollectMagic and magic and magic.Parent and GetBucket() then
        Noclip()
        if not Motion.set(hrp, magic.CFrame) then return false end
        task.wait(.1)
        if not active() or not magic.Parent or not important.Parent then return end
        fire:FireServer(important.Parent.Name, "DigBlock", magic:GetAttribute("Coord"))
    end
    return true
end

function GetBalloons()
    local character = game.Players.LocalPlayer.Character
    if not character or not character:FindFirstChild("HumanoidRootPart") then return {} end
    local myPos = character.HumanoidRootPart.Position
    local success, resp = pcall(function() return ReplicatedStorage.Network.BalloonGifts_GetActiveBalloons:InvokeServer() end)
    if not success or not resp then return {} end
    local idk = {}
    for i, v in pairs(resp) do
        local balloonPos = nil
        local pos = v.Position
        if type(pos) == "userdata" then
            local ok, v3 = pcall(function() return Vector3.new(pos.X, pos.Y, pos.Z) end)
            if ok then balloonPos = v3 end
        elseif type(pos) == "table" then
            if type(pos.X) == "number" then balloonPos = Vector3.new(pos.X, pos.Y, pos.Z)
            elseif type(pos[1]) == "number" then balloonPos = Vector3.new(pos[1], pos[2], pos[3]) end
        end
        if balloonPos then
            table.insert(idk, { Id = v.Id, ZoneId = v.ZoneId, Popped = v.Popped, Position = balloonPos, Distance = (balloonPos - myPos).Magnitude })
        end
    end
    table.sort(idk, function(a, b) return a.Distance < b.Distance end)
    return idk
end

function ClaimDaily(active)
    active = active or function() return Hub.current() and settings.AutoTimeRewards end
    for name in pairs(DailyRewardsTbl or {}) do
        task.wait(0.1)
        if not active() then return end
        local reward = Find(maps, name)
        if not reward or blacklist[reward.Name] then continue end
        local billboard = reward:FindFirstChild("Billboard")
        local gui = billboard and billboard:FindFirstChild("BillboardGui")
        local timer = gui and gui:FindFirstChild("Timer")
        if not timer or timer.Text ~= "Claim!" or not Zone_Unlocked(reward:GetAttribute("ParentID")) then continue end
        local character = Players.LocalPlayer.Character
        local root = character and character:FindFirstChild("HumanoidRootPart")
        local pad = reward:FindFirstChild("Pad")
        if not root or not pad then continue end
        if not Motion.set(root, pad.CFrame * CFrame.new(0, 10, 10)) then return end
        task.wait(0.5)
        if not active() then return end
        ReplicatedStorage.Network.DailyRewards_Redeem:InvokeServer(reward.Name)
        task.wait(0.5)
    end
end

function BuyVenders(active)
    active = active or function() return Hub.current() and settings.AutoVend end
    for i,v in next, VendingMachines do
        task.wait(.05)
        if not active() then break end
        local Real = Find(maps, v)
        if Real and Real:FindFirstChild("VendingMachine") and not Real.VendingMachine.Screen.SurfaceGui.SoldOut.Visible then
            if not Motion.set(Players.LocalPlayer.Character.HumanoidRootPart, Real:GetModelCFrame()) then return end
            local soldOut = Real.VendingMachine.Screen.SurfaceGui.SoldOut
            repeat
                task.wait()
                if not active() or not soldOut.Parent then return end
                local result = ReplicatedStorage.Network.VendingMachines_Purchase:InvokeServer(v, 1)
                if result == false then break end
            until soldOut.Visible
        end
    end
end

function ChekMerc(slot, merchantName)
    local merchantsData = Hub.data().MerchantPurchases
    local merchant = merchantsData and merchantsData[merchantName]
    if not merchant or not merchant.Purchases then return nil end
    return merchant.Purchases[tostring(slot)] or false
end

function BuyMerch(active)
    active = active or function() return Hub.current() and settings.AutoMerch end
    for _, merchantName in pairs(merchants) do
        task.wait(.05)
        if not active() then return end
        local merchantInstance = Find(maps, merchantName)
        if merchantInstance then
            for i = 1, 6 do
                if ChekMerc(i, merchantName) == false then
                    for _ = 1, 3 do
                        if not Motion.set(Players.LocalPlayer.Character.HumanoidRootPart, merchantInstance:GetPivot()) then return end
                        task.wait(0.25)
                        if not active() then return end
                        ReplicatedStorage.Network.Merchant_RequestPurchase:InvokeServer(merchantName, i)
                        if not active() then return end
                    end
                end
            end
        end
    end
end

function GetCoinsBALL() return {} end

function Shotballs()
    if settings.balon then Net:WaitForChild("Slingshot_Equip"):InvokeServer() end
    for i,v in pairs(GetBalloons()) do
        if v.Id and not v.Popped and Zone_Unlocked(v.ZoneId) and v.Position ~= "-9686.32812, 15.9826899, -542.547974, 1, 0, 0, 0, 1, 0, 0, 0, 1" then
            Net:WaitForChild("Slingshot_FireProjectile"):InvokeServer(Vector3.new(1488,1488,1488), 1488, 1488, 1488)
            Net:WaitForChild("BalloonGifts_BalloonHit"):FireServer(v.Id)
        end
    end
end

function GetClosestCoin()
    local model = Farm and Farm.Closest and Farm.Closest()
    return model and model.Name
end

local formatAmount
do
    local suffixes = { "", "K", "M", "B", "T", "Qa", "Qi", "Sx", "Sp", "Oc", "No", "Dc",
        "Ud", "Dd", "Td", "Qad", "Qid", "Sxd", "Spd", "Ocd", "Nod", "Vg",
        "Uvg", "Dvg", "Tvg", "Qavg", "Qivg", "Sxvg", "Spvg", "Ocvg", "Novg", "Tg", "Utg", "Dtg" }
    function formatAmount(value: number)
        local n = math.max(0, math.floor(value))
        if n < 1000 then return tostring(n) end
        local group = 1
        while n >= 1000 and group < #suffixes do
            n = n / 1000
            group += 1
        end
        if n >= 1000 then return string.format("%.2e", value) end
        n = math.floor(n * 100 + 0.5) / 100
        if n >= 1000 and group < #suffixes then
            n = n / 1000
            group += 1
        end
        local text = string.format("%.2f", n):gsub("0+$", ""):gsub("%.$", "")
        return text .. suffixes[group]
    end
end

local function StartLoop(key, tick, interval, firstDelay)
    if not Hub.current() then return end
    local worker = Hub.workers[key]
    if not settings[key] then
        if worker then worker.job = nil end
        Motion.restoreCollisions(true)
        return
    end

    local running = worker ~= nil
    worker = worker or {}
    local job = { tick = tick, interval = interval or 0, firstDelay = firstDelay }
    function job.active()
        return Hub.current() and not Hub.restoring and not Hub.stopping
            and Hub.workers[key] == worker and worker.job == job and settings[key] == true
            and (key == "AntiAFK" or not Hub.sledPriority()) and not Motion.blockedBySpeed(key)
    end
    worker.job = job
    Motion.restoreCollisions(true)
    if running then return end
    Hub.workers[key] = worker
    task.defer(function()
        local previous, failures = nil, 0
        while Hub.current() and not Hub.stopping and worker.job and settings[key] == true do
            local current = worker.job
            if not Hub.ready or Hub.restoring or (key ~= "AntiAFK" and Hub.sledPriority()) or Motion.blockedBySpeed(key) then
                task.wait(0.25)
                continue
            end
            if current ~= previous then
                previous, failures = current, 0
                if current.firstDelay then
                    task.wait(current.firstDelay)
                    continue
                end
            end
            local ok, err
            if Motion.workers[key] then
                ok, err = Motion.worker(current.active, current.tick)
            else
                ok, err = pcall(current.tick, current.active)
            end
            if ok then
                failures = 0
            else
                failures = math.min(failures + 1, 5)
                Diagnostics.warn("Worker " .. key, err)
            end
            if current.active() then task.wait(current.interval + failures) end
        end
        if Hub.workers[key] == worker then Hub.workers[key] = nil end
        Motion.restoreCollisions(true)
    end)
end

function Hub.loopToggle(key, interval, tick, immediate)
    return function(enabled)
        settings[key] = enabled
        local firstDelay = interval
        if immediate then firstDelay = nil end
        StartLoop(key, tick, interval, firstDelay)
    end
end

do
    local LP = Players.LocalPlayer
    local Breakables = workspace.__THINGS:WaitForChild("Breakables")
    local DealDamage = Net:WaitForChild("Breakables_PlayerDealDamage")
    local TeleportReq = Net:WaitForChild("Teleports_RequestTeleport")
    local myName = LP.Name

    local byName, byZone, healthOf, gifts, bidOf, posOf, allM = {}, {}, {}, {}, {}, {}, {}
    Farm = { breakables = Breakables, models = allM, byZone = byZone, ready = false, bad = {}, fails = {}, lastZone = {} }

    Farm.events = { Comet = {}, Pinata = {}, LuckyBlock = {} }
    Farm.chests = {}
    function Farm.indexEvent(name, model, id)
        local bucket
        if id:find("comet", 1, true) then bucket = Farm.events.Comet
        elseif id:find("pinata", 1, true) or id:find("piata", 1, true) then bucket = Farm.events.Pinata
        elseif id:find("luckyblock", 1, true) then bucket = Farm.events.LuckyBlock
        elseif id:find("chest", 1, true) or (id == "" and model:GetAttribute("BreakableClass") == "Chest") then
            bucket = Farm.chests
        end
        local entry = byName[name]
        if entry.eventBucket == bucket then return end
        if entry.eventBucket then entry.eventBucket[name] = nil end
        entry.eventBucket = bucket
        if bucket then bucket[name] = model end
        if bucket == Farm.chests and Farm.chestAdded then Farm.chestAdded(model) end
    end

    local lastSend, lastTarget, lastCount = 0, nil, 0
    local lastPick, lastPickT = nil, 0
    local cachedClosest, cachedClosestAt, cachedClosestPos = nil, 0, nil
    local indexedName = {}
    local function cacheRemove(name, model)
        -- A model may have been renamed by the time ChildRemoved fires.
        if model then name = indexedName[model] end
        local e = byName[name]
        if not e or (model and e.model ~= model) then return end
        indexedName[e.model] = nil
        if e.watch then e.watch:Disconnect() end
        if lastTarget == e.model then lastTarget = nil end
        if Farm.focusChest == e.model then Farm.focusChest = nil end
        if lastPick == e.model then lastPick = nil end
        if cachedClosest == e.model then cachedClosest, cachedClosestPos = nil, nil end
        if e.eventBucket then e.eventBucket[name] = nil end
        local z = byZone[e.zone]
        if z then
            z[name] = nil
            if not next(z) then byZone[e.zone] = nil end
        end
        byName[name] = nil
        healthOf[name] = nil; gifts[name] = nil; bidOf[name] = nil; posOf[name] = nil; allM[name] = nil
        if e.eventBucket == Farm.chests and Farm.chestRemoved then Farm.chestRemoved(e.model) end
    end

    -- A model can replicate ahead of its metadata. Watch only incomplete
    -- entries and release the connection on completion, replacement or unload.
    local function cacheAdd(m, refresh)
        if not Hub.current() or Hub.stopping or m.Parent ~= Breakables or not m:IsA("Model") then return end
        local name = m.Name
        local old = indexedName[m]
        if refresh and not old then return end
        if old and old ~= name then
            cacheRemove(old, m)
            if byName[name] then return end
            refresh = false
        end
        local previous = byName[name]
        if not refresh and previous and previous.model == m then return end
        local class = m:GetAttribute("BreakableClass")
        if class == "ChristmasRngStationBlock" or name == "Highlight" then
            if refresh then cacheRemove(name, m) end
            return
        end
        local owner = m:GetAttribute("OwnerUsername")
        if owner and owner ~= myName then
            if refresh then cacheRemove(name, m) end
            return
        end
        if previous then cacheRemove(name) end
        local parent, bid = m:GetAttribute("ParentID"), m:GetAttribute("BreakableID")
        local zone = parent or "?"
        local e = { model = m, zone = zone }
        byName[name] = e
        indexedName[m] = name
        if not parent or not bid or bid == "" or not class then
            e.watch = m.AttributeChanged:Connect(function(key)
                if key == "BreakableID" or key == "ParentID" or key == "BreakableClass" or key == "OwnerUsername" then
                    cacheAdd(m, true)
                end
            end)
            if not parent and (not bid or bid == "") and class ~= "Chest" then return end
        end
        local z = byZone[zone]
        if not z then z = {}; byZone[zone] = z end
        z[name] = m
        allM[name] = m
        if not cachedClosest then cachedClosestPos = nil end
        bidOf[name] = bid and Reg.norm(bid) or ""
        Farm.indexEvent(name, m, bidOf[name])
        if owner == myName and bid and string.find(bid, "Gift", 1, true) then gifts[name] = m end
    end

    function Farm.closeIndex()
        for _, e in pairs(byName) do
            if e.watch then e.watch:Disconnect() e.watch = nil end
        end
        Farm.chestAdded, Farm.chestRemoved = nil, nil
    end

    if not Hub.current() then return end
    Hub.disconnectAll(Hub.env.__BreakConns)
    Hub.env.__BreakConns = Hub.connections
    Hub.listen(Breakables.ChildAdded, function(m) cacheAdd(m) end)
    Hub.listen(Breakables.ChildRemoved, function(m) cacheRemove(m.Name, m) end)

    local function characterChanged()
        if not Hub.current() then return end
        if QuestBot and QuestBot.cancel then QuestBot.cancel("character changed") end
        Motion.invalidate()
        Motion.trip = nil
        bestZoneCache.t = -math.huge
        if Farm.resetTravel then Farm.resetTravel() end
    end
    Hub.listen(LP.CharacterRemoving, characterChanged)
    Hub.listen(LP.CharacterAdded, characterChanged)

    task.spawn(function()
        local n = 0
        for _, m in ipairs(Breakables:GetChildren()) do
            if not Hub.current() then return end
            cacheAdd(m)
            n += 1
            if n % 1500 == 0 then task.wait() end
        end
        if Hub.current() then Farm.ready = true end
    end)

    local function getHRP()
        local c = LP.Character
        return c and c:FindFirstChild("HumanoidRootPart")
    end

    local function coinInfo(name)
        local ok, info = pcall(GetIdCoin, name)
        return ok and info or nil
    end

    local function coinHealth(name)
        local h = healthOf[name]
        if h == nil then
            local info = coinInfo(name)
            h = info and info.health or math.huge
            healthOf[name] = h
        end
        return h
    end

    local blockVip = false
    local function refreshVip() blockVip = not OwnsVIP() end

    local function matchWords(bid, words)
        if not bid or bid == "" then return false end
        if blockVip and bid:find("vip", 1, true) then return false end
        for _, w in ipairs(words) do
            if not bid:find(w, 1, true) then return false end
        end
        return true
    end

    function Farm.FindZoneFor(words, ignoreLock)
        refreshVip()
        local counts = {}
        for name, e in pairs(byName) do
            if matchWords(bidOf[name], words) then
                local m = byZone[e.zone] and byZone[e.zone][name]
                if m and m.Parent then counts[e.zone] = (counts[e.zone] or 0) + 1 end
            end
        end
        local best, bn = nil, 0
        for z, n in pairs(counts) do
            if n > bn and (ignoreLock or z == "?" or Zone_Unlocked(z)) and not (Farm.bad[z] and Farm.bad[z] > os.clock()) then best, bn = z, n end
        end
        return best, bn
    end

    local function zoneHas(zoneId, words)
        local z = byZone[zoneId]
        if not z then return false end
        for name, m in next, z do
            if m.Parent and matchWords(bidOf[name], words) then return true end
        end
        return false
    end

    local hasCache = {}
    function Farm.Has(zoneId, words)
        local key = tostring(zoneId) .. "|" .. table.concat(words, ",")
        local c, now = hasCache[key], os.clock()
        if c and now < c.t then return c.v end
        refreshVip()
        local v = zoneHas(zoneId, words)
        hasCache[key] = { v = v, t = now + 0.4 }
        return v
    end

    local sticky = {}
    function Farm.Sticky(words, ignoreLock)
        local key = table.concat(words, ",")
        local now = os.clock()
        local s = sticky[key]
        refreshVip()
        if s and s.zone then
            if now < s.checkT then return s.zone end
            if zoneHas(s.zone, words) then s.checkT = now + 2 return s.zone end
        elseif s and now < s.checkT then
            return nil
        end
        local zid = Farm.FindZoneFor(words, ignoreLock)
        sticky[key] = { zone = zid, checkT = now + (zid and 2 or 1) }
        if zid then Farm.lastZone[key] = zid end
        return zid
    end

    local SCAN_CAP = 600
    local function scanZone(zoneId, cap)
        local out = {}
        local z = byZone[zoneId]
        if not z then return out end
        for _, m in next, z do
            if m.Parent then out[#out + 1] = m end
            if #out >= cap then break end
        end
        return out
    end

    local function pickTargets(zoneId, mode, n, words, strict)
        refreshVip()
        local list = scanZone(zoneId, (mode == "Normal" and not words) and n or SCAN_CAP)
        if words then
            local f = {}
            for _, m in ipairs(list) do
                if matchWords(bidOf[m.Name], words) then f[#f + 1] = m end
            end
            if #f > 0 then list = f elseif strict then return {} end
        end
        if #list > 1 then
            if mode == "Nearest" then
                local hrp = getHRP()
                if hrp then
                    local pos, d = hrp.Position, {}
                    for _, m in ipairs(list) do d[m] = (m:GetPivot().Position - pos).Magnitude end
                    table.sort(list, function(a, b) return d[a] < d[b] end)
                end
            elseif mode == "Highest Health" then
                table.sort(list, function(a, b) return coinHealth(a.Name) > coinHealth(b.Name) end)
            elseif mode == "Smallest Health" then
                table.sort(list, function(a, b) return coinHealth(a.Name) < coinHealth(b.Name) end)
            elseif mode == "Bonus/Midas" then
                local bonus = {}
                for _, m in ipairs(list) do
                    local info = coinInfo(m.Name)
                    if info and (info.randomCoinMultiplier or (info.modifier and info.modifier["Midas Touch"])) then
                        bonus[#bonus + 1] = m
                    end
                end
                if #bonus > 0 then list = bonus end
            end
        end
        local out = {}
        for i = 1, math.min(n, #list) do out[i] = list[i] end
        return out
    end

    local function zoneModel(walkName)
        if not walkName then return nil end
        for _, mapName in ipairs({ "Map", "Map2", "Map3", "Map4", "Map5" }) do
            local mp = workspace:FindFirstChild(mapName)
            local z = mp and mp:FindFirstChild(walkName)
            if z then return z end
        end
        return nil
    end

    local zmCache = {}
    local function zoneModelById(id)
        if not id or id == "?" then return nil end
        local c = zmCache[id]
        if c and c.Parent then return c end
        for _, mapName in ipairs({ "Map", "Map2", "Map3", "Map4", "Map5" }) do
            local mp = workspace:FindFirstChild(mapName)
            if mp then
                for _, v in ipairs(mp:GetChildren()) do
                    local n = v.Name
                    if n == id or (#n > #id and n:sub(-#id) == id and n:sub(-#id - 1, -#id - 1) == " ") then
                        zmCache[id] = v
                        return v
                    end
                end
            end
        end
        return nil
    end

    local function breakZonePart(zm)
        local i = zm and zm:FindFirstChild("INTERACT")
        local bz = i and i:FindFirstChild("BREAK_ZONES")
        return bz and (bz:FindFirstChild("BREAK_ZONE") or bz:FindFirstChildWhichIsA("BasePart"))
    end

    local centered, nextMove, trip = nil, 0, nil

    -- Both regular farming and VIP use this single outstanding request.
    -- Arrival is verified by the caller, not by an InvokeServer return value.
    local function requestZone(zoneId, cf)
        if not Motion.allowed() then return false, "cancelled", "movement" end
        while trip and trip.zone ~= zoneId and GetCurrentZone() ~= trip.zone and os.clock() < trip.deadline do
            task.wait(0.15)
            if not Motion.allowed() then return false, "cancelled", "movement" end
        end
        if trip and (GetCurrentZone() == trip.zone or os.clock() >= trip.deadline) then trip = nil end
        if trip or GetCurrentZone() == zoneId then return true, "waiting for zone travel" end
        local pending = { zone = zoneId, deadline = os.clock() + 6 }
        trip, centered = pending, nil
        if cf then
            if not Motion.set(getHRP(), cf) then trip = nil return false, "no character", "movement" end
        else
            local ok, result = pcall(TeleportReq.InvokeServer, TeleportReq, zoneId)
            if not ok or result == false then
                if trip == pending then trip = nil end
                if not ok then error(result, 0) end
                return false, "zone travel rejected", "rejected"
            end
        end
        return true
    end

    function Farm.Ensure(zoneId, walkName, force)
        local root = getHRP()
        if not root or not Motion.allowed() then return false, "no character", "movement" end
        if not zoneId or zoneId == "?" then return false, "unknown zone", "targets" end
        local method = force and "Teleport" or settings.WalkMethod
        local zm = zoneModel(walkName) or zoneModelById(zoneId)
        local bz = breakZonePart(zm)
        if GetCurrentZone() ~= zoneId then
            if not force and not Zone_Unlocked(zoneId) then return false, "zone locked", "resource" end
            local cf
            if method == "Teleport" and bz then cf = bz.CFrame * CFrame.new(0, 3, 0) end
            local ok, why, category = requestZone(zoneId, cf)
            if not ok then return false, why, category end
            local deadline = trip and trip.deadline or os.clock()
            while Motion.allowed() and GetCurrentZone() ~= zoneId and os.clock() < deadline do
                task.wait(0.15)
            end
            if not Motion.allowed() then return false, "cancelled", "movement" end
            if GetCurrentZone() ~= zoneId then
                Farm.fails[zoneId] = (Farm.fails[zoneId] or 0) + 1
                if Farm.fails[zoneId] >= 3 then
                    Farm.bad[zoneId], Farm.fails[zoneId] = os.clock() + 30, 0
                end
                return false, "zone arrival timed out", "movement"
            end
            Farm.fails[zoneId], trip = 0, nil
            bz = breakZonePart(zoneModel(walkName) or zoneModelById(zoneId))
        end
        if trip and trip.zone == zoneId then trip = nil end
        if not bz then return true end
        local distance = (root.Position - bz.Position).Magnitude
        if force then
            if distance > 70 or (centered ~= zoneId and distance > 15) then
                if not Motion.set(root, bz.CFrame * CFrame.new(0, 3, 0)) then return false, "cannot center", "movement" end
                if not Motion.wait(0.2) then return false, "cancelled", "movement" end
            end
            centered = zoneId
        elseif distance > 30 and os.clock() >= nextMove then
            nextMove = os.clock() + 2
            if method == "Teleport" then
                Motion.set(root, bz.CFrame)
            else
                Motion.walk(LP.Character:FindFirstChildOfClass("Humanoid"), bz.Position)
            end
        end
        return Motion.allowed()
    end

    function Farm.ResetCenter() centered = nil end

    local function setPetTarget(pet, target)
        if type(pet.SetTarget) == "function" then return pet:SetTarget(target) end
        if type(pet.SetTargetWithoutNetworking) == "function" then return pet:SetTargetWithoutNetworking(target) end
        return false
    end
    function Farm.SendPets(targets)
        if not Motion.allowed() or #targets == 0 then return end
        local now = os.clock()
        if targets[1] == lastTarget and #targets == lastCount and now - lastSend < 0.5 then return end
        lastTarget, lastCount, lastSend = targets[1], #targets, now
        local pets = PetModule.GetByPlayer(LP)
        if not pets then return 0 end
        local i, assigned = 0, 0
        for _, pet in pairs(pets) do
            if not Motion.allowed() then return end
            i += 1
            local t = targets[(i - 1) % #targets + 1]
            local ok, result = pcall(setPetTarget, pet, t)
            if ok and result ~= false then assigned += 1 end
        end
        return assigned
    end

    function Farm.eventInZone(kind, zone, words)
        local bucket = Farm.events[kind]
        if not bucket then return Farm.Has(zone, words) end
        for _, model in pairs(bucket) do
            if model.Parent == Breakables and model:GetAttribute("ParentID") == zone then
                local owner = model:GetAttribute("OwnerUsername")
                if not owner or owner == myName then return true end
            end
        end
        return false
    end

    function Farm.nearEvent(kind, zone)
        local root = getHRP()
        if not root or not zone or GetCurrentZone() ~= zone then return end
        local target, distance = nil, 100
        local origin = root.Position
        for _, model in pairs(Farm.events[kind]) do
            if model.Parent ~= Breakables or model:GetAttribute("ParentID") ~= zone then continue end
            local owner = model:GetAttribute("OwnerUsername")
            if owner and owner ~= myName then continue end
            local d = (model:GetPivot().Position - origin).Magnitude
            if d <= distance then target, distance = model, d end
        end
        return target
    end

    function Farm.focusEvent(kind, zone, assist)
        if not Motion.allowed() then return false end
        local model = Farm.nearEvent(kind, zone)
        if not model then return false end
        DealDamage:FireServer(model.Name)
        if not assist then Farm.SendPets({model}) end
        return true
    end

    function Farm.sendSingle(coinId)
        local m = Breakables:FindFirstChild(coinId)
        if m then Farm.SendPets({ m }) end
    end

    local function coinPos(m, t, n)
        local p = posOf[n]
        local e = byName[n]
        if not p or t >= e.refreshAt then
            p = m:GetPivot().Position
            posOf[n] = p
            e.refreshAt = t + (e.eventBucket and 0.2 or 1)
        end
        return p
    end

    function Farm.Nearest(n, words, zoneId)
        local hrp = getHRP()
        if not hrp then return {} end
        refreshVip()
        local pos, t = hrp.Position, os.clock()
        local src
        if zoneId then src = byZone[zoneId] or {} else src = allM end
        local best, bd = {}, {}
        for name, m in next, src do
            if m.Parent and (not words or matchWords(bidOf[name], words)) then
                local d = (coinPos(m, t, name) - pos).Magnitude
                local k = #best
                if k < n or d < bd[best[k]] then
                    local i = (k < n) and (k + 1) or k
                    best[i] = m; bd[m] = d
                    while i > 1 and bd[best[i - 1]] > d do
                        best[i], best[i - 1] = best[i - 1], best[i]
                        i -= 1
                    end
                end
            end
        end
        return best
    end

    local VIP_ID = "vipdiamondpile"
    local vip = {}
    local VIP = { range = 60, arrival = 6, targets = 8, attempts = 2, recover = 10 }

    function Farm.resetTravel()
        vip, centered, nextMove, trip = {}, nil, 0, nil
        lastPick, cachedClosest, cachedClosestPos = nil, nil, nil
        table.clear(sticky)
        table.clear(hasCache)
    end

    local function pileZone(model)
        if model.Parent ~= Breakables then return end
        local owner = model:GetAttribute("OwnerUsername")
        if owner and owner ~= myName then return end
        if Reg.norm(model:GetAttribute("BreakableID")) ~= VIP_ID then return end
        local zone = model:GetAttribute("ParentID")
        if type(zone) == "string" and zone ~= "?" and zone:find("%S") then return zone end
    end

    local function scanVip(now, root)
        if now >= vip.scanAt then
            vip.scanAt, vip.piles = now + 0.5, {}
            for name, model in pairs(allM) do
                local id = bidOf[name]
                if (id == VIP_ID or not id or id == "") and pileZone(model) then
                    table.insert(vip.piles, model)
                end
            end
        end
        local nearest, distance, zone
        for _, model in ipairs(vip.piles) do
            local liveZone = pileZone(model)
            if liveZone then
                local d = (model:GetPivot().Position - root.Position).Magnitude
                if not distance or d < distance or (d == distance and model.Name < nearest.Name) then
                    nearest, distance, zone = model, d, liveZone
                end
            end
        end
        return nearest, distance, zone
    end

    local function firstZone()
        local name
        for i = 2, #zoneList do
            if zoneList[i]:lower():find("spawn", 1, true) then name = zoneList[i] break end
        end
        name = name or zoneList[2]
        return name and (name:match("%u.*") or name)
    end

    local function vipFailure(now, why, category)
        vip.phase, vip.pending, vip.waitSince = "RECOVER", nil, nil
        -- Foreground retries belong exclusively to the scheduler.
        vip.recoverAt, vip.reason = now + (Motion.owner and 0 or VIP.recover), why
        vip.attempts = 0
        return false, why, category
    end

    local function vipTick(batch, forcepet)
        local now, root = os.clock(), getHRP()
        if not root or not Motion.allowed() then return false, "no character", "movement" end
        if vip.root ~= root then
            vip = { root = root, phase = "LOCATE", scanAt = 0, attempts = 0, piles = {} }
        end
        if vip.phase == "RECOVER" then
            if now < vip.recoverAt then return false, vip.reason, "movement" end
            vip.phase, vip.scanAt = "LOCATE", 0
        end

        -- Pile ownership, ParentID and physical distance are stronger evidence
        -- than a delayed zone label. Spawn is only a way to load missing piles.
        local nearest, distance, zone = scanVip(now, root)
        if nearest and distance <= VIP.range then
            vip.phase, vip.pending, vip.waitSince, vip.attempts = "FARM", nil, nil, 0
            vip.zone, vip.anchor = zone, nearest:GetPivot().Position
            local targets = {}
            for _, model in ipairs(vip.piles) do
                if #targets >= batch then break end
                if pileZone(model) == zone and (model:GetPivot().Position - root.Position).Magnitude <= VIP.range then
                    table.insert(targets, model)
                end
            end
            if forcepet then Farm.SendPets(targets) end
            for _, model in ipairs(targets) do
                if not Motion.allowed() then return false, "cancelled", "movement" end
                if pileZone(model) == zone then DealDamage:FireServer(model.Name) end
            end
            return true
        end

        local spawn = firstZone()
        local atSpawn = spawn and GetCurrentZone() == spawn
        if atSpawn then vip.spawnPosition = root.Position end
        local nearSpawn = vip.spawnPosition and (root.Position - vip.spawnPosition).Magnitude <= VIP.range
        local atAnchor = vip.anchor and (root.Position - vip.anchor).Magnitude <= VIP.range
        if vip.pending then
            local arrived = (vip.pending == "spawn" and (atSpawn or nearest)) or (vip.pending == "pile" and atAnchor)
            if arrived then
                if vip.pending == "spawn" and trip and trip.zone == spawn then trip = nil end
                vip.phase, vip.pending, vip.attempts = "CONFIRM", nil, 0
            elseif now < vip.deadline then
                return true, "waiting for VIP arrival"
            elseif vip.attempts >= VIP.attempts then
                return vipFailure(now, "VIP travel timed out", "movement")
            else
                vip.phase, vip.pending = "LOCATE", nil
            end
        end

        if not nearest and (atAnchor or nearSpawn or not spawn or vip.phase == "WAIT_TARGETS") then
            vip.phase, vip.waitSince = "WAIT_TARGETS", vip.waitSince or now
            if now - vip.waitSince >= VIP.targets then
                return vipFailure(now, "no verified VIP piles", "targets")
            end
            return true, "waiting for VIP piles"
        end
        if vip.attempts >= VIP.attempts then return vipFailure(now, "VIP travel limit", "movement") end
        vip.phase, vip.waitSince = "REQUEST", nil
        vip.attempts += 1
        vip.deadline = now + VIP.arrival
        if nearest then
            vip.anchor, vip.zone, vip.pending = nearest:GetPivot().Position, zone, "pile"
            if not Motion.set(root, CFrame.new(vip.anchor + Vector3.new(0, 3, 0))) then
                return vipFailure(now, "VIP positioning failed", "movement")
            end
            centered = nil
        else
            vip.pending = "spawn"
            local ok, why, category = requestZone(spawn)
            if not Motion.allowed() then return false, "cancelled", "movement" end
            if not ok then return vipFailure(os.clock(), why, category) end
        end
        vip.phase = "WAIT_ARRIVAL"
        return true, "confirming VIP travel"
    end

    function Farm.DiamondTick(batch, forcepet, words)
        if not Motion.allowed() then return false, "cancelled", "movement" end
        local owned = OwnsVIP()
        if owned == nil then return false, "VIP ownership pending", "temporary" end
        if owned then return vipTick(batch or 8, forcepet) end
        local root = getHRP()
        if not root then return false, "no character", "movement" end
        local best = GetBestZone()
        if not best.id then return false, "no best zone", "temporary" end
        if GetCurrentZone() ~= best.id then
            local ok, why, category = Farm.Ensure(best.id, tostring(best.walk), true)
            if not ok then return false, why, category end
        end
        local targets = Farm.Nearest(batch or 8, words or { "diamond" }, best.id)
        if #targets == 0 then return false, "no diamond targets", "targets" end
        if (root.Position - targets[1]:GetPivot().Position).Magnitude > 60 then
            if not Motion.set(root, targets[1]:GetPivot() * CFrame.new(0, 3, 0)) then return false, "positioning failed", "movement" end
        end
        if forcepet then Farm.SendPets(targets) end
        for _, model in ipairs(targets) do
            if Motion.allowed() and model.Parent == Breakables then DealDamage:FireServer(model.Name) end
        end
        return true
    end

    local ftKey, ftList, ftAt = nil, {}, 0
    function Farm.ForceTick(batch, forcepet, words, zoneId, walk, ignoreLock)
        local hrp = getHRP()
        if not hrp then return false end
        batch = batch or 8
        if not Motion.allowed() then return false, "cancelled", "movement" end
        if words and not zoneId then
            zoneId = Farm.Sticky(words, ignoreLock)
            if not zoneId then return false, "no zone with matching targets", "targets" end
        end
        if zoneId and zoneId ~= "?" then
            local zm = (not walk) and zoneModelById(zoneId)
            local w = walk or (zm and zm.Name)
            local ok, why, category = Farm.Ensure(zoneId, w, true)
            if not ok then return false, why, category end
        end
        local now = os.clock()
        local key = tostring(zoneId) .. "|" .. (words and table.concat(words, ",") or "")
        local list = {}
        if ftKey == key then
            for _, m in ipairs(ftList) do if m.Parent then list[#list + 1] = m end end
        end
        if ftKey ~= key or #list < math.ceil(batch / 2) or now - ftAt > 0.5 then
            list = Farm.Nearest(batch, words, zoneId)
            ftKey, ftAt = key, now
        end
        ftList = list
        if #list == 0 then return false, "no matching breakables", "targets" end
        if not Motion.allowed() then return false, "cancelled", "movement" end
        for _, m in ipairs(list) do DealDamage:FireServer(m.Name) end
        if forcepet then Farm.SendPets(list) end
        return true
    end

    function Farm.Debug()
        local seen, kinds, unknown = {}, {}, {}
        for name, e in pairs(byName) do
            local bid = bidOf[name] or ""
            local k = tostring(e.zone) .. " | " .. tostring(bid)
            seen[k] = (seen[k] or 0) + 1
            for _, kd in ipairs(Reg.KINDS) do
                if matchWords(bid, kd[2]) then kinds[kd[1]] = (kinds[kd[1]] or 0) + 1 end
            end
            if bid ~= "" and not Reg.ids[bid] then unknown[bid] = true end
        end
        local function counts(title, values)
            local rows = {}
            for k, n in pairs(values) do table.insert(rows, tostring(k) .. " x" .. n) end
            Diagnostics.rows(title, rows)
        end
        counts("Breakables by zone and ID", seen)
        counts("Kinds (cached)", kinds)
        local ids = {}
        for id in pairs(unknown) do table.insert(ids, tostring(id)) end
        Diagnostics.rows("Not in Directory", ids)
        print("OwnsVIP:", OwnsVIP(), "| registered zone:", tostring(GetCurrentZone() or "unknown"),
            "| detected:", tostring(vip.zone), VIP_ID, "| anchor:", tostring(vip.anchor), "| state:", vip.phase or "idle")
    end

    function Farm.Closest()
        local hrp = getHRP()
        if not hrp then return nil end
        local pos, now = hrp.Position, os.clock()
        -- The chest worker already checks for stalled damage. While inside
        -- its ring, keep Nearest on that target even after eight seconds.
        local focus = Farm.focusChest
        if focus and focus.Parent == Breakables and (pos - Farm.focusCenter).Magnitude <= Farm.focusRange then
            local owner = focus:GetAttribute("OwnerUsername")
            if not owner or owner == myName then return focus end
        end
        if now - cachedClosestAt < 0.2 and cachedClosestPos and (pos - cachedClosestPos).Magnitude < 12 then
            if not cachedClosest then return end
            if cachedClosest.Parent == Breakables and not (Hub.rollSpeedZone and Farm.chests[cachedClosest.Name]) then
                local owner = cachedClosest:GetAttribute("OwnerUsername")
                if not owner or owner == myName then return cachedClosest end
            end
        end
        if lastPick and now - lastPickT > 8 then
            local e = byName[indexedName[lastPick]]
            if e and e.model == lastPick then e.skipUntil = now + 15 end
            lastPick = nil
        end
        local best, bd
        for name, m in pairs(allM) do
            local e = byName[name]
            if (e.skipUntil or 0) > now or m.Parent ~= Breakables then continue end
            if Hub.rollSpeedZone and e.eventBucket == Farm.chests then continue end
            local d = (coinPos(m, now, name) - pos).Magnitude
            if not bd or d < bd then
                local owner = m:GetAttribute("OwnerUsername")
                if not owner or owner == myName then best, bd = m, d end
            end
        end
        if best ~= lastPick then lastPick, lastPickT = best, now end
        cachedClosest, cachedClosestAt, cachedClosestPos = best, now, pos
        return best
    end

    local current, curKey, lastRefresh = {}, nil, 0

    function Farm.Tick(zoneId, walkName, mode, batch, forcepet, anywhere, words, strict)
        mode, batch = mode or "Normal", batch or 3
        if mode == "Nearest" and anywhere and not words then
            local m = Farm.Closest()
            if not m then task.wait(0.25) return false end
            DealDamage:FireServer(m.Name)
            if forcepet then Farm.SendPets({ m }) end
            task.wait(0.05)
            return true
        end
        if not zoneId then return false end
        if not Farm.Ensure(zoneId, walkName) then task.wait(0.5); return false end

        local alive = {}
        for _, m in ipairs(current) do if m.Parent then alive[#alive + 1] = m end end
        current = alive

        local now = os.clock()
        local key = zoneId .. "|" .. mode .. "|" .. (words and table.concat(words, ",") or "") .. (strict and "s" or "")
        if curKey ~= key or #current < math.ceil(batch / 2) or now - lastRefresh > 1.5 then
            current = pickTargets(zoneId, mode, batch, words, strict)
            curKey, lastRefresh = key, now
        end
        if #current == 0 then task.wait(0.25); return false end

        if not Motion.allowed() then return false end
        for _, m in ipairs(current) do DealDamage:FireServer(m.Name) end
        if forcepet then Farm.SendPets(current) end
        return true
    end

    function GetCoinsBALL()
        local out = {}
        for name, m in pairs(gifts) do
            if m.Parent then out[#out + 1] = m else gifts[name] = nil end
        end
        return out
    end

    function Farm.obbyReady(arg)
        local current = CurrentActive()
        if current and current.Name == arg then return true end
        local item = workspace.__THINGS.Instances:FindFirstChild(arg)
        local portal = item and Find(item, "PortalBillboard")
        local label = portal and portal:FindFirstChild("Label")
        return label and label.Text == ""
    end

    local function doObby(arg)
        local instance = CurrentActive()
        if not instance or instance.Name ~= arg then return false, "obby not loaded", "movement" end
        local start, goal = Find(instance, "StartLine"), Find(instance, "Goal")
        if start then
            local pos
            if start:IsA("Model") then pos = start:GetModelCFrame().Position + Vector3.new(0, 5, -5)
            elseif start:IsA("BasePart") then pos = start.Position + Vector3.new(-5, 5, 0) end
            if pos and (not Teleport(pos) or not Motion.wait(10)) then return false, "cancelled", "movement" end
        end
        if settings.AutoOpenObbyChest then
            local chests = Find(instance, "Chests")
            for _, chest in ipairs(chests and chests:GetChildren() or {}) do
                if chest.Billboard.ChestTimer.Timer.Text == "Claim!" then
                    if not Teleport(chest:GetModelCFrame().Position + Vector3.new(5, 5, 5)) or not Motion.wait(1) then
                        return false, "cancelled", "movement"
                    end
                    local claim = Net:WaitForChild("InstanceChests_Claim", 5)
                    if claim and Motion.allowed() and instance.Parent then claim:InvokeServer(chest.Name, instance.Name) end
                end
            end
        end
        if goal and goal.Parent and Motion.wait(1) then
            if not Teleport(goal.Pad.Position) or not Motion.wait(0.5) then return false, "cancelled", "movement" end
            local complete = Net:WaitForChild("Instancing_InvokeCustomFromClient", 5)
            if not complete or not Motion.allowed() then return false, "obby unavailable", "temporary" end
            if complete:InvokeServer(arg, "ObbyCompleted") == false then return false, "obby rejected", "rejected" end
        end
        return true
    end

    function Farm.runObby(arg)
        if not arg or not Farm.obbyReady(arg) then return false, "obby not ready", "resource" end
        local ok, why, category = Motion.instance(arg)
        if not ok then return false, why, category end
        if arg == "Minefield" then
            for _ = 1, 10 do
                if not Motion.allowed() then return false end
                DoMinefield()
                if not Motion.wait(0.1) then return false end
            end
        elseif arg == "Atlantis" then
            local atl = CurrentActive()
            local rings = atl and atl:WaitForChild("Rings", 5)
            local ready, message, failure = doObby(arg)
            if not ready then return false, message, failure end
            if not rings then return false, "missing rings", "targets" end
            for _ = 1, 31 do
                for _, ring in pairs(rings:GetChildren()) do
                    if not Motion.set(getHRP(), ring:GetPivot()) then return false end
                end
                if not Motion.wait(0.5) then return false end
            end
        else
            for _ = 1, 2 do
                local ready, message, failure = doObby(arg)
                if not ready then return false, message, failure end
                if not Motion.wait(0.5) then return false end
            end
        end
        return true
    end

    local clickBusy, lastHatch, hatchBusy, warnedEgg = false, 0, false, 0
    local eggCache = {}

    local function findEggModel(q)
        local c = eggCache[q.id]
        if c and c.Parent then return c end
        local ed = Directory.Eggs[q.id]
        local scriptName = ed and ed._script
        local num = q.number
        local function hit(v)
            if not (v:IsA("Model") or v:IsA("BasePart")) then return false end
            local n = v.Name
            if n == q.id or (scriptName and n == scriptName) then return true end
            return num and n:lower():find("egg", 1, true) and tonumber(n:match("^(%d+)%D")) == num or false
        end
        local roots = {}
        local th = workspace:FindFirstChild("__THINGS")
        if th then
            for _, nm in ipairs({ "Eggs", "CustomEggs" }) do
                local r = th:FindFirstChild(nm)
                if r then roots[#roots + 1] = r end
            end
        end
        for _, mn in ipairs({ "Map", "Map2", "Map3", "Map4" }) do
            local r = workspace:FindFirstChild(mn)
            if r then roots[#roots + 1] = r end
        end
        local n = 0
        for _, r in ipairs(roots) do
            for _, v in ipairs(r:GetDescendants()) do
                if hit(v) then eggCache[q.id] = v return v end
                n += 1
                if n % 4000 == 0 then
                    task.wait()
                    if not Motion.allowed() then return end
                end
            end
        end
        for _, v in ipairs(workspace:GetChildren()) do
            if hit(v) then eggCache[q.id] = v return v end
        end
    end

    local function toCF(x)
        local t = typeof(x)
        if t == "Instance" then
            local ok, cf = pcall(function() return x:GetPivot() end)
            return ok and cf or nil
        elseif t == "CFrame" then return x
        elseif t == "Vector3" then return CFrame.new(x) end
    end

    local fallbackAt = 0
    local function eggPivot(q)
        local cf, tried = nil, {}
        setthreadidentity(2)
        for _, fn in ipairs({ "GetEggPart", "GetEggPosition" }) do
            local f = EggsUtil[fn]
            if type(f) == "function" then
                for _, arg in ipairs({ q.number, q.id }) do
                    local ok, r = pcall(f, arg)
                    tried[#tried + 1] = fn .. "(" .. tostring(arg) .. ")=" .. (ok and typeof(r) or "err")
                    if ok and r then cf = toCF(r) end
                    if cf then break end
                end
            end
            if cf then break end
        end
        setthreadidentity(8)
        if not cf and (q.part or eggCache[q.id] or os.clock() > fallbackAt) then
            fallbackAt = os.clock() + 30
            local m = q.part or findEggModel(q)
            cf = m and toCF(m)
        end
        return cf, table.concat(tried, " ")
    end

    function Farm.hatchEgg(eggId, part, amount)
        if not Motion.allowed() then return false, "cancelled", "movement" end
        if not eggId then return false, "missing egg", "resource" end
        local hrp = getHRP()
        if not hrp then return false end
        if os.clock() - lastHatch < 0.6 or (hatchBusy and os.clock() - lastHatch < 5) then return true end
        local toopen = math.min(GetMaxEggOpen(), CalcMaxEggOpen(eggId) or 0)
        if amount then toopen = math.min(toopen, amount) end
        if toopen <= 0 then return false, "cannot afford egg", "resource" end
        local cf = part and toCF(part)
        if cf and (hrp.Position - cf.Position).Magnitude > 15 then
            if not Motion.set(hrp, cf * CFrame.new(5, 0, 0)) then return false, "egg position", "movement" end
            Farm.ResetCenter()
            task.wait(0.25)
        end
        local purchase = Net:FindFirstChild("Eggs_RequestPurchase")
        if not purchase or not Motion.allowed() then return false, "hatch unavailable", "temporary" end
        lastHatch, hatchBusy = os.clock(), true
        local ok, result, reason = pcall(purchase.InvokeServer, purchase, eggId, toopen)
        hatchBusy = false
        if not ok then error(result, 0) end
        if result == false then return false, tostring(reason or "hatch rejected"), "rejected" end
        if not Motion.allowed() then return false, "cancelled" end
        local s = settings
        if not s.egganim and not s.starplatinum and not clickBusy then
            clickBusy = true
            local ticket = Motion.contexts[coroutine.running()]
            task.spawn(function()
                for _ = 1, 20 do
                    task.wait(0.05)
                    if not Motion.valid(ticket) then break end
                    game:GetService("VirtualUser"):ClickButton1(Vector2.new(9e9, 9e9))
                end
                clickBusy = false
            end)
        end
        return true
    end

    function Farm.hatchBestEgg()
        local q = Quest_GetBestEgg()
        if not q or not q.id then return false end
        local cf, tried = eggPivot(q)
        if not cf then
            local b = GetBestZone()
            local ok, why, category = Farm.Ensure(b.id, tostring(b.walk), true)
            if not ok then return false, why, category end
            cf, tried = eggPivot(q)
        end
        if not cf and os.clock() - warnedEgg > 20 then
            warnedEgg = os.clock()
            warn("[Hatch] no egg position for " .. tostring(q.id) .. " (#" .. tostring(q.number) .. ") | " .. tostring(tried))
        end
        if not cf then return false, "missing egg position", "targets" end
        return Farm.hatchEgg(q.id, cf)
    end
end

function ResolveFarm()
    local s = settings
    local useBest = (not s.someshit) or s.someshit == "Best Zone" or not s.tofarm
    local zoneId, walk = s.tofarm, s.towalk
    if useBest or not zoneId or not walk or not Zone_Unlocked(zoneId) then
        local b = GetBestZone()
        zoneId, walk = b.id, tostring(b.walk)
    end
    return zoneId, walk, nil
end

do
    local LP = Players.LocalPlayer
    local RanksUtil = safeRequire(Library, "Util.RanksUtil", "optional")

    QuestBot = { status = "idle" }
    RankBot = {}

    local inv = Hub.inventory
    local function clean(t) return (tostring(t):gsub("<[^>]+>", "")) end

    local MULT = { K = 1e3, M = 1e6, B = 1e9, T = 1e12 }
    local function parseAmount(title)
        for w in title:gmatch("%S+") do
            local n, suf = w:match("^(%d[%d,%.]*)(%a?)$")
            if n then
                local v = tonumber((n:gsub(",", "")))
                if v then return v * (MULT[suf:upper()] or 1) end
            end
        end
        return 1
    end

    local QuestCmds = safeRequire(Library, "Client.QuestCmds")
    local Config = {
        interval = 0.15, report = 20, replication = 4,
        retry = { temporary = 4, resource = 15, targets = 12, movement = 10,
            rejected = 12, exception = 5, stall = 30 },
        maxRetry = { exception = 40, stall = 120 },
        stall = { default = 60, Farm = 45, BreakKw = 50, Diamonds = 55, event = 75,
            Hatch = 75, craft = 90, Fishing = 120, Digsite = 150, Obby = 240 },
    }
    QuestBot.config = Config
    QuestBot.records, QuestBot.goals, QuestBot.generation = {}, {}, 0
    local DONE_KEYS = { "Completed", "Complete", "Done", "Finished", "Claimed", "Redeemed", "Expired" }

    local function setStatus(txt)
        if QuestBot.status ~= txt then
            QuestBot.status = txt
            if QuestBot.onStatus then pcall(QuestBot.onStatus, txt) end
        end
    end

    local function log(q, topic, text, delay, warning)
        local now = os.clock()
        local owner = q or QuestBot
        owner.logAt = owner.logAt or {}
        if now < (owner.logAt[topic] or 0) then return end
        owner.logAt[topic] = now + (delay or 3)
        local prefix = "[QuestBot]"
        if q then
            prefix = ("%s [%s*] %s %s"):format(prefix, tostring(q.stars),
                q.handler and q.handler.name or "goal", q.id)
        end
        local emit = warning and warn or print
        emit(prefix .. " | " .. topic .. " | " .. tostring(text))
    end

    -- Charge time only while this goal has a turn. Preemption and retry waits
    -- pause the clock. A handler acknowledging a request never resets it.
    local function elapsed(q, now)
        return q.spent + (q.since and math.max(0, now - q.since) or 0)
    end

    local function pauseClock(q)
        q.spent, q.since = elapsed(q, os.clock()), nil
    end

    -- Keep the lifetime of a yielding call separate from permission to publish
    -- its result. Even a retired goal ID cannot start a replacement until the
    -- original call returns; cancelling a thread cannot retract a sent request.
    local tasks, taskCount = {}, 0
    local MAX_TASKS = 2 -- one foreground turn and one optional assist

    local function releaseTask(q, request)
        if tasks[request.id] == request then
            tasks[request.id], taskCount = nil, taskCount - 1
        end
        if q.pending == request then q.pending = nil end
        if q.assistRequest == request then q.assistRequest = nil end
        if request.thread then Motion.contexts[request.thread] = nil end
        request.thread, request.goal = nil, nil
    end

    local function startTask(q, assist, run, finish)
        if QuestBot.stopped or q.pending or tasks[q.id] or taskCount >= MAX_TASKS then return end
        local request = { id = q.id, goal = q }
        tasks[request.id], q.pending = request, request
        taskCount += 1
        if assist then q.assistRequest = request end
        local scheduled, thread = pcall(task.defer, function()
            local result = table.pack(pcall(run, request))
            releaseTask(q, request)
            if not request.cancelled and not QuestBot.stopped and QuestBot.records[q.id] == q then
                finish(table.unpack(result, 1, result.n))
            end
        end)
        if scheduled then request.thread = thread
        else
            releaseTask(q, request)
            error(thread, 0)
        end
    end

    local function stopAssist(reason)
        local q = QuestBot.assist
        if not q then return end
        QuestBot.assist = nil
        if q.assistRequest then q.assistRequest.cancelled = true end
        pauseClock(q)
        q.state = "READY"
        log(q, "assist stopped", reason)
    end

    function QuestBot.cancel(reason)
        stopAssist(reason)
        local q = QuestBot.foreground
        QuestBot.generation += 1
        QuestBot.foreground = nil
        if not q then return end
        if Motion.owner == q.ticket then Motion.invalidate() end
        pauseClock(q)
        if q.pending then q.pending.cancelled = true end
        q.state, q.ticket, q.result = "CANCELLED", nil, nil
        log(q, "released movement", reason, 1)
    end

    function QuestBot.stop()
        QuestBot.stopped = true
        QuestBot.cancel("unload")
        for _, request in pairs(tasks) do
            request.cancelled = true
            local thread = request.thread
            if thread and thread ~= coroutine.running() then
                local ok = pcall(task.cancel, thread)
                if ok then releaseTask(request.goal, request) end
            end
        end
        table.clear(QuestBot.records)
        table.clear(QuestBot.goals)
    end

    local function cooldown(q, category, reason)
        if QuestBot.foreground == q then QuestBot.cancel(reason) end
        if QuestBot.assist == q then stopAssist(reason) end
        q.failures += 1
        category = category or "temporary"
        local delay = Config.retry[category] or Config.retry.temporary
        local cap = Config.maxRetry[category]
        if category == "stall" then
            q.stalls += 1
            q.spent = 0
        end
        if cap then
            local count = category == "stall" and q.stalls or q.failures
            delay = math.min(cap, delay * 2 ^ math.min(count - 1, 5))
        end
        q.retryAt, q.failure, q.reason = os.clock() + delay, category, tostring(reason or category)
        q.state = category == "stall" and "STALLED" or "COOLDOWN"
        log(q, category, ("%s, retry in %ds"):format(q.reason, delay), 3, true)
    end

    local function observe(q, progress, now)
        if q.progress ~= nil and progress > q.progress then
            q.confirmedAt, q.failures, q.stalls, q.spent = now, 0, 0, 0
            if q.since then q.since = now end
            q.craft, q.nextAction = nil, nil
            log(q, "progress", ("%s -> %s"):format(q.progress, progress), 2)
        end
        q.progress = progress
    end

    local function record(id, key, stars)
        local q = QuestBot.records[id]
        if not q then
            q = { id = id, state = "READY", retryAt = 0, failures = 0, stalls = 0, spent = 0 }
            QuestBot.records[id] = q
        end
        q.key, q.stars = key, stars
        return q
    end

    local function describe(key, raw)
        local progress = tonumber(raw.Progress or 0)
        if not progress or progress ~= progress then error("invalid Progress") end
        local amount = tonumber(raw.Amount)
        if amount and progress >= amount then return end
        for _, field in ipairs(DONE_KEYS) do if raw[field] == true then return end end
        local text = QuestCmds.MakeTitle(raw)
        if type(text) ~= "string" then error("missing quest title") end
        local title = clean(text)
        if title:find("Quest Complete", 1, true) then return end
        if title == "" then error("empty quest title") end
        return {
            key = key, raw = raw, title = title, lower = title:lower(), progress = progress,
            amount = amount, id = raw.UID and tostring(raw.UID) or (tostring(key) .. "|" .. title),
        }
    end

    local function readGoals(active)
        local rawGoals = Hub.data().Goals
        if type(rawGoals) ~= "table" then error("goal data unavailable") end
        local list, seen, byKey = {}, {}, {}
        for _, q in pairs(QuestBot.records) do byKey[q.key] = q end
        for key, raw in pairs(rawGoals) do
            local stars = type(raw) == "table" and tonumber(raw.Stars)
            if stars and stars >= 1 and stars <= 4 and stars % 1 == 0 then
                local ok, goal = pcall(describe, key, raw)
                if not active() then return end
                if not ok then
                    local id = raw.UID and tostring(raw.UID) or (byKey[key] and byKey[key].id) or tostring(key)
                    local q = record(id, key, stars)
                    seen[id] = true
                    if os.clock() >= q.retryAt then cooldown(q, "exception", "progress read: " .. tostring(goal)) end
                elseif goal and not seen[goal.id] then
                    local previous = byKey[key]
                    if not raw.UID and previous and not previous.goal and previous.id ~= goal.id then
                        QuestBot.records[previous.id] = nil
                        previous.id, QuestBot.records[goal.id] = goal.id, previous
                    end
                    local q = record(goal.id, key, stars)
                    seen[q.id], q.goal = true, goal
                    observe(q, goal.progress, os.clock())
                    table.insert(list, q)
                end
            end
        end
        for id, q in pairs(QuestBot.records) do
            if not seen[id] then
                if QuestBot.foreground == q then QuestBot.cancel("completed or removed") end
                if QuestBot.assist == q then stopAssist("completed or removed") end
                if q.pending then q.pending.cancelled = true end
                q.goal, q.handler, q.param, q.result, q.craft = nil, nil, nil, nil, nil
                q.state, QuestBot.records[id] = "COMPLETED", nil
            end
        end
        local current = QuestBot.foreground
        table.sort(list, function(a, b)
            if a.stars ~= b.stars then return a.stars > b.stars end
            if (a == current) ~= (b == current) then return a == current end
            return a.id < b.id
        end)
        QuestBot.goals = list
        return list
    end

    function QuestBot.Dump()
        local rows = {}
        for k, g in pairs(Hub.data().Goals or {}) do
            local ok, t = pcall(QuestCmds.MakeTitle, g)
            local parts = {}
            for fk, fv in pairs(g) do
                if type(fv) ~= "table" and type(fv) ~= "function" then parts[#parts + 1] = tostring(fk) .. "=" .. tostring(fv) end
            end
            table.sort(parts)
            local title = ok and clean(t) or ("[title error: " .. tostring(t) .. "]")
            table.insert(rows, ("goal %s | %s | %s"):format(tostring(k), title, table.concat(parts, " ")))
        end
        Diagnostics.rows("Quest goals", rows)
    end

    local handlers = {}
    local function add(name, match, run, stall, kind)
        table.insert(handlers, {
            name = name, match = match, run = run, kind = kind,
            stall = stall or Config.stall[name] or Config.stall.default,
        })
    end

    local OBBY = {
        ["classic obby"] = "SpawnObby", ["hacker obby"] = "HackerObby",
        ["hoverboard obby"] = "HoverBoardTechObby", ["hoverboard tech obby"] = "HoverBoardTechObby",
        ["ice obby"] = "IceObby", ["jungle obby"] = "JungleObby", ["pyramid obby"] = "PyramidObby",
        ["minefield"] = "Minefield", ["atlantis minigame"] = "Atlantis", ["atlantis"] = "Atlantis",
    }
    add("Obby",
        function(t)
            local n = t:match("^Complete the (.-)%s*%(x[%w%.,]+%)$") or t:match("^Complete the (.+)$")
            return n and OBBY[n:lower()] or nil
        end,
        function(id) return Farm.runObby(id) end, Config.stall.Obby, "instance")

    add("Digsite",
        function(t, l)
            if l:find("chest") and l:find("digsite") then
                if settings.SkipDigQuests then return nil end
                return l:find("advanced digsite") and "AdvancedDigsite" or "Digsite"
            end
        end,
        function(area, _, active) return Dig(active, area) end, Config.stall.Digsite, "instance")

    add("UsePotion",
        function(t, l)
            if l:find("^use") and l:find("potion") then
                local r = t:match("[Tt]ier%s+([IVXLC]+)")
                return (r and romanToArabic(r)) or 0
            end
        end,
        function(tier, t, active)
            local lower, bestUid, bestScore = t:lower()
            for uid, v in pairs(inv("Potion")) do
                local tn = v.tn or 1
                if (v._am or 1) > 0 and tn >= tier then
                    local named = lower:find(tostring(v.id):lower(), 1, true) ~= nil
                    local score = (named and 0 or 1000) + (tn - tier)
                    if not bestScore or score < bestScore then bestUid, bestScore = uid, score end
                end
            end
            if not bestUid then return false, "no matching potion", "resource" end
            local consume = Net:WaitForChild("Potions: Consume", 5)
            if not consume or not active() then return false, "potion unavailable", "temporary" end
            consume:FireServer(bestUid)
            return true, "waiting for potion progress"
        end, nil, "inventory")

    add("UseFlag",
        function(t, l) if l:find("^use") and l:find("flag") then return true end end,
        function()
            local flags = Quest_GetFlags()
            if #flags == 0 then return false, "no flags", "resource" end
            local best = GetBestZone()
            local ready, why, category = Farm.Ensure(best.id, tostring(best.walk), true)
            if not ready then return false, why, category end
            local pick = flags[1]
            local active = GetActiveFlag(GetCurrentZone())
            if active ~= "No flag" and active ~= nil then
                local nm
                if type(active) == "string" then nm = active end
                for _, get in ipairs({
                    function() return active.ZoneFlag.Name end,
                    function() return active.ZoneFlag._id end,
                    function() return active.FlagId end,
                    function() return active.Id end,
                    function() return active.Name end,
                    function() return active._id end,
                }) do
                    if nm then break end
                    local ok, v = pcall(get)
                    if ok and type(v) == "string" then nm = v end
                end
                if nm then
                    local ln = nm:lower()
                    for _, f in ipairs(flags) do
                        local lf = tostring(f.id):lower()
                        if lf == ln or lf:find(ln, 1, true) or ln:find(lf, 1, true) then pick = f break end
                    end
                end
            end
            local remote = Net:WaitForChild("Flags: Consume", 5)
            if not remote or not Motion.allowed() then return false, "flag unavailable", "temporary" end
            if remote:InvokeServer(pick.id, pick.uid) == false then return false, "flag rejected", "rejected" end
            task.wait(1)
            return true
        end, 90)

    add("UseFruit",
        function(t, l)
            if l:find("^use") and not l:find("potion") and not l:find("flag") then
                if l:find("fruit") then return "any" end
                for _, v in pairs(inv("Fruits")) do
                    if l:find(tostring(v.id):lower(), 1, true) then return v.id end
                end
            end
        end,
        function(which)
            for uid, v in pairs(inv("Fruits")) do
                if (which == "any" or v.id == which) and (v._am or 1) >= 1 then
                    local consume = Net:WaitForChild("Fruits: Consume", 5)
                    if not consume or not Motion.allowed() then return false, "fruit unavailable", "temporary" end
                    consume:FireServer(uid, 1)
                    task.wait(0.7)
                    return true
                end
            end
            return false, "no matching fruit", "resource"
        end, nil, "inventory")

    add("Hatch",
        function(t, l)
            if not l:find("^hatch") then return nil end
            if l:find("best egg") or l:find("legendary") then return "best" end
            local n = l:match("egg%s+(%d+)%s*$")
            if n then return tonumber(n) end
            if l:match("^hatch%s+%S+%s+eggs$") or l:match("^hatch an egg$")
                or l:match("^hatch%s+%S+%s+pets$") or l:match("^hatch a pet$") then
                return "best"
            end
        end,
        function(p)
            if p == "best" then return Farm.hatchBestEgg() end
            local id = GetAllEggs().byNumber[p]
            return Farm.hatchEgg(id, GetEggModelByNumber(p))
        end)

    do
        local function machineRoot(category)
            local character = Players.LocalPlayer.Character
            local root = character and character:FindFirstChild("HumanoidRootPart")
            if not root or not maps then return end
            local nearest, distance
            for _, zone in ipairs(maps:GetChildren()) do
                local interact = zone:FindFirstChild("INTERACT")
                local folder = interact and interact:FindFirstChild("Machines")
                if not folder then continue end
                for _, machine in ipairs(folder:GetChildren()) do
                    local name = Reg.norm(machine.Name):gsub("%d+$", "")
                    local key = category:lower()
                    if name ~= "upgrade" .. key .. "smachine" and name ~= "upgrade" .. key .. "machine"
                        and name ~= key .. "supgrademachine" and name ~= key .. "upgrademachine" then continue end
                    if not (machine:IsA("Model") or machine:IsA("BasePart")) then continue end
                    local pad = machine:FindFirstChild("Pad", true)
                    local pos = pad and pad:IsA("BasePart") and pad.Position or machine:GetPivot().Position
                    local d = (root.Position - pos).Magnitude
                    if not distance or d < distance then nearest, distance = pos, d end
                end
            end
            return root, nearest, distance
        end

        function Hub.craftReady()
            return not Hub.crafting and os.clock() >= (Hub.nextCraft or 0)
        end

        function Hub.craft(remote, uid, count)
            if not Hub.craftReady() then return nil end
            Hub.crafting = true
            local ok, result, reason = pcall(remote.InvokeServer, remote, uid, count)
            Hub.crafting = false
            local message = tostring(reason or result):lower()
            local limited = message:find("too quickly", 1, true) or message:find("cooldown", 1, true)
            Hub.nextCraft = os.clock() + (limited and 6 or 3)
            return ok, result, reason, limited
        end
        local function pickStack(items, calc, blocked)
            local failure
            local selected, amount, lowest = nil, 0, math.huge
            for uid, item in pairs(items) do
                local tier = tonumber(item.tn) or 1
                if tier > lowest or item._lk == true or blocked[uid] then continue end
                local cost
                do
                    setthreadidentity(2)
                    local ok, value = pcall(calc, tier)
                    if not ok then failure = failure or tostring(value) end
                    cost = ok and type(value) == "number" and value > 0 and value or false
                    setthreadidentity(8)
                end
                if not cost then continue end
                local count = math.floor((tonumber(item._am) or 1) / cost)
                if count > 0 and (tier < lowest or count > amount) then
                    selected, amount, lowest = uid, count, tier
                end
            end
            return selected, amount, lowest, failure
        end
        local function register(category, calc, verb)
            local remoteName = "Upgrade" .. category .. "sMachine_Activate"
            local function run(_, _, active, goal, q)
                if not Hub.craftReady() then return true, "machine busy" end
                local now = os.clock()
                local state = q.craft or { blocked = {} }
                q.craft = state
                if state.sent then
                    if now - state.sent < Config.replication then return true, "waiting for upgrade progress" end
                    -- A missing acknowledgement is not proof of success or rejection.
                    state.sent = nil
                    return false, "unconfirmed upgrade", "temporary"
                end
                local uid, amount, tier, failure = pickStack(Hub.inventory(category), calc, state.blocked)
                if not uid then
                    if failure then return false, "tier cost: " .. failure, "resource" end
                    if next(state.blocked) then
                        table.clear(state.blocked)
                        return false, "no accepted upgrade stacks", "rejected"
                    end
                    if active() then collectSupplies(category == "Enchant" and "Ench" or category, active) end
                    return false, "waiting for " .. category .. " inventory", "resource"
                end
                local remote = Net:FindFirstChild(remoteName)
                if not remote then return false, "missing " .. remoteName, "temporary" end
                if not workspace:FindFirstChild("Map4") then
                    local root, pos, distance = machineRoot(category)
                    if not pos then return false, "no loaded " .. category .. " machine", "targets" end
                    if distance > 20 then
                        if not Motion.set(root, CFrame.new(pos + Vector3.new(0, 3, 0))) or not Motion.wait(0.5)
                            or (root.Position - pos).Magnitude > 20 then return false, "machine out of range", "movement" end
                        uid, amount, tier, failure = pickStack(Hub.inventory(category), calc, state.blocked)
                        if not uid then return false, failure or "inventory changed", "resource" end
                    end
                end
                if not active() then return false end
                local current = Hub.data().Goals[goal.key]
                if not current or (tonumber(current.Progress) or 0) ~= goal.progress then return true, "refreshing goal" end
                if current ~= goal.raw and (not current.UID or tostring(current.UID) ~= goal.id) then return true, "goal changed" end
                local total = tonumber(current.Amount)
                if not total then return false, "missing live quest amount", "temporary" end
                local count = math.min(amount, math.floor(total - goal.progress))
                if count < 1 or not active() then return true, "refreshing goal" end
                local ok, result, reason, limited = Hub.craft(remote, uid, count)
                if ok == nil then return true, "machine busy" end
                if limited then return false, "machine rate limit", "rejected" end
                if not ok then error(result, 0) end
                if result == false then
                    state.blocked[uid] = true
                    return false, ("tier %s: %s"):format(tier, tostring(reason or "upgrade rejected")), "rejected"
                end
                state.sent = os.clock()
                return true, "waiting for upgrade progress"
            end
            add(verb .. category, function(_, lower)
                if lower:find("^" .. verb:lower()) and lower:find(category:lower()) then return true end
            end, run, Config.stall.craft)
        end
        for _, verb in ipairs({"Collect", "Upgrade"}) do
            register("Potion", CalcPotionsPerTierRequired, verb)
            register("Enchant", CalcEnchantsPerTierRequired, verb)
        end
    end
    add("FreeGift",
        function(t, l) if l:find("redeem") and l:find("free gift") then return true end end,
        function(_, _, active)
            local red = Hub.data().FreeGiftsRedeemed or {}
            local did = false
            for i = 1, 12 do
                if red[i] == nil then
                    local gift = Net:WaitForChild("Redeem Free Gift", 5)
                    if not gift or not active() then return false, "gift unavailable", "temporary" end
                    if gift:InvokeServer(i) ~= false then did = true end
                    task.wait(0.4)
                end
            end
            if not did then return false, "no redeemable gifts", "resource" end
            return true
        end, nil, "inventory")

    local function petConvert(kind, p)
        local filter = p.best and EggPetSet(true) or nil
        if p.best and not filter then return false end
        local remote = Net:WaitForChild(kind == "Golden" and "GoldMachine_Activate" or "RainbowMachine_Activate", 5)
        if not remote or not Motion.allowed() then return false, "conversion unavailable", "temporary" end
        local want = kind == "Golden" and "Normal" or 1
        for _, v in ipairs(GetPetsTiers(filter)) do
            if v.tier == want and v.amount >= 10 then
                if not Motion.allowed() then return false, "cancelled", "temporary" end
                if remote:InvokeServer(v.id, math.min(p.n, math.floor(v.amount / 10))) == false then
                    return false, "conversion rejected", "rejected"
                end
                task.wait(0.5)
                return true
            end
        end
        return false
    end
    for _, kind in ipairs({ "Golden", "Rainbow" }) do
        local word = kind:lower() .. " pet"
        add(kind,
            function(t, l)
                if l:find("^make") and l:find(word, 1, true) then
                    return { n = parseAmount(t), best = l:find("best egg", 1, true) ~= nil }
                end
            end,
            function(p)
                local ok, why, category = petConvert(kind, p)
                if not ok and not why and kind == "Rainbow" then ok, why, category = petConvert("Golden", p) end
                if not ok then return false, why or "no convertible pets", category or "resource" end
                return true
            end, Config.stall.craft, "inventory")
    end

    add("Fishing",
        function(t, l)
            if settings.SkipFishQuests then return nil end
            if l:find("fish") and (l:find("^catch") or l:find("^fish")) then return true end
        end,
        function(param, title, active)
            return FishBot.Tick(active, true)
        end, Config.stall.Fishing, "instance")

    local STOP = {}
    for w in ("break in the your best area an of breakables breakable coins coin and or at with any different event events"):gmatch("%S+") do STOP[w] = true end
    local function kwWords(l)
        l = l:gsub("ñ", "n"):gsub("Ñ", "n"):gsub("%b()", " "):gsub("[%d,%.]+%a?", " ")
        local out = {}
        for w in l:gmatch("%a+") do
            if #w > 2 and not STOP[w] then
                if w:sub(-1) == "s" and w:sub(-2) ~= "ss" then w = w:sub(1, -2) end
                out[#out + 1] = w
            end
        end
        return out
    end
    local EVK = { comet = "Comet", lucky = "LuckyBlock", pinata = "Pinata", jar = "Jar", party = "PartyBox" }
    local function eventKind(words)
        for _, w in ipairs(words) do if EVK[w] then return EVK[w] end end
    end
    local function bestZ()
        local b = GetBestZone()
        return b.id, tostring(b.walk)
    end

    local function useEvent(q, kind, wanted, eligible)
        if q.nextAction and os.clock() < q.nextAction then return true, "waiting for event replication" end
        local ok, why, category = UseEventItem(kind, wanted, eligible)
        if ok then
            if not eligible() then return false, "cancelled", "temporary" end
            q.nextAction = os.clock() + Config.replication
            return true, "waiting for event replication"
        end
        if why == "wait" then return true, "waiting for event item" end
        if why == "active" then return false, "another event is active", "temporary" end
        return false, why, category
    end

    add("Diamonds",
        function(_, lower)
            if not (lower:find("^earn%s") or lower:find("^break%s")) then return nil end
            if lower:find("%f[%a]diamonds?%f[%A]") then
                if lower:find("^break%s") then return kwWords(lower) end
                return { "diamond" }
            end
        end,
        function(words)
            return Farm.DiamondTick(settings.FarmBatch or 8, settings.forcepet, words)
        end)

    add("BreakKw",
        function(_, lower)
            if not lower:find("^break") then return nil end
            local words = kwWords(lower)
            if #words == 0 then return nil end
            local kind, wanted = eventKind(words), nil
            if kind == "Jar" and not (lower:find("giant") or lower:find("huge") or lower:find("mega") or lower:find("mini")) then
                wanted = "Basic Coin Jar"
            end
            return { words = words, best = lower:find("best area") ~= nil, event = kind, wanted = wanted }
        end,
        function(p, _, active, _, q)
            local batch, force = settings.FarmBatch or 8, settings.forcepet
            local id, walk = bestZ()
            if not id or not Farm.ready then return false, "loading zone data", "temporary" end
            local kind = p.event
            if kind then
                local ok, why, category = Farm.Ensure(id, walk, true)
                if not ok then return false, why, category end
                if not active() or GetCurrentZone() ~= id then return false, "best zone unconfirmed", "movement" end
                if Farm.events[kind] then
                    if Farm.focusEvent(kind, id) then return true end
                elseif Farm.Has(id, p.words) then
                    return Farm.ForceTick(batch, force, p.words, id, walk)
                end
                return useEvent(q, kind, p.wanted, function()
                    return active() and not InstancingCmds.IsInInstance() and GetCurrentZone() == id
                end)
            end
            if p.best or Farm.Has(id, p.words) then return Farm.ForceTick(batch, force, p.words, id, walk) end
            return Farm.ForceTick(batch, force, p.words, nil, nil, OwnsVIP())
        end)

    add("Farm",
        function(_, lower)
            local l = lower:gsub("in your best area", "in best area"):gsub("in the best area", "in best area")
            if l:find("breakables in best area") or l:find("something in best area")
                or l:match("^break%s+%S+%s+breakables$") or l:find("critical hit") or l:find("lootbag")
                or ((l:find("^earn") or l:find("^get")) and l:find("coin")) then
                return true
            end
        end,
        function()
            local id, walk = bestZ()
            if not id or not Farm.ready then return false, "loading best zone", "temporary" end
            return Farm.ForceTick(settings.FarmBatch or 8, settings.forcepet, nil, id, walk)
        end)

    local function ready(q, now)
        return q.goal ~= nil and q.handler ~= nil and now >= q.retryAt and QuestBot.records[q.id] == q
    end

    function QuestBot.eventBlocked(kind)
        if not settings.starplatinum then return false end
        for _, q in pairs(QuestBot.records) do
            if q.event == kind and os.clock() < q.retryAt then return true end
        end
        return false
    end

    local function match(q)
        local goal = q.goal
        for _, handler in ipairs(handlers) do
            local ok, param = pcall(handler.match, goal.title, goal.lower)
            if not ok then
                q.handler = handler
                cooldown(q, "exception", "matching: " .. tostring(param))
                return
            end
            if param ~= nil then
                if QuestBot.foreground == q and q.handler ~= handler then QuestBot.cancel("handler changed") end
                q.handler, q.param = handler, param
                q.event = handler.name == "BreakKw" and param.event or nil
                q.limit = q.event and Config.stall.event or handler.stall
                if not q.since then q.state = "READY" end
                return
            end
        end
        if QuestBot.foreground == q then QuestBot.cancel("no eligible handler") end
        if QuestBot.assist == q then stopAssist("no eligible handler") end
        q.state, q.handler, q.param, q.event = "UNSUPPORTED", nil, nil, nil
    end

    -- Probe off-zone events before preempting the current owner. An empty
    -- inventory must not make a fishing or diamond quest travel every retry.
    local function available(q)
        if not q.event or q == QuestBot.foreground then return true end
        local id = bestZ()
        if not id or not Farm.ready then return false, "loading zone data", "temporary" end
        if not InstancingCmds.IsInInstance() and GetCurrentZone() == id then return true end
        if eventItem(q.event, q.param.wanted) or Farm.eventInZone(q.event, id, q.param.words) then return true end
        return false, "no " .. q.event .. " target or item", "resource"
    end

    local function choose(goals, now)
        local best
        for _, q in ipairs(goals) do
            -- This gate applies before matching, executing or assisting.
            if now >= q.retryAt then
                match(q)
                if ready(q, now) then
                    if elapsed(q, now) >= q.limit then
                        cooldown(q, "stall", ("no confirmed progress in %ds"):format(q.limit))
                    elseif not best then
                        local ok, eligible, reason, category = pcall(available, q)
                        if not ok then cooldown(q, "exception", "resource check: " .. tostring(eligible))
                        elseif not eligible then cooldown(q, category, reason)
                        else best = q end
                    end
                end
            end
        end
        return best
    end

    local function acquire(q, active)
        if QuestBot.foreground == q then return end
        QuestBot.cancel("higher priority or eligibility changed")
        Motion.invalidate()
        local generation = QuestBot.generation
        local ticket = Motion.ticket(function()
            return active() and QuestBot.generation == generation and QuestBot.foreground == q
        end)
        q.ticket, q.generation, q.since = ticket, generation, os.clock()
        q.state, q.reason, q.failure = "RUNNING", nil, nil
        Motion.owner, QuestBot.foreground = ticket, q
        log(q, "acquired movement", q.goal.title, 1)
    end

    local function canAssist(foreground, q)
        if not Motion.valid(foreground.ticket) or QuestBot.foreground ~= foreground or foreground.handler.name ~= "Farm"
            or q == foreground or not ready(q, os.clock()) or q.event ~= "Pinata"
            or q.stars > foreground.stars or not Farm.ready or InstancingCmds.IsInInstance() then return end
        -- Read the live maximum here. A newly unlocked area can invalidate a
        -- background action before the ordinary farming cache refreshes.
        local best = ZoneCmds.GetMaximumZone()
        if best and best._id and GetCurrentZone() == best._id then return best._id end
    end

    -- A slow item request must not hold up breakable farming. This task gets
    -- no movement context, and only its own still-current request can publish.
    local function requestPinata(foreground, q, id)
        if q.nextAction and os.clock() < q.nextAction then return end
        local ticket = foreground.ticket
        local function current(request)
            return not request.cancelled and not QuestBot.stopped and QuestBot.assist == q
                and q.assistRequest == request and QuestBot.records[q.id] == q
                and QuestBot.foreground == foreground and foreground.ticket == ticket and Motion.valid(ticket)
        end
        startTask(q, true, function(request)
            if not current(request) then return end
            return useEvent(q, "Pinata", nil, function()
                return current(request) and canAssist(foreground, q) == id
            end)
        end, function(ok, handled, why, category)
            if QuestBot.assist ~= q or foreground.ticket ~= ticket or not Motion.valid(ticket) then return end
            if not ok then cooldown(q, "exception", "pinata request: " .. tostring(handled))
            elseif why == "cancelled" then stopAssist("location changed")
            elseif not handled then cooldown(q, category, why) end
        end)
    end

    local function assistPinata(foreground, q)
        local id = canAssist(foreground, q)
        if not id then stopAssist("incompatible location") return true end
        local target = Farm.nearEvent("Pinata", id)
        if not target and not q.pending and not (q.nextAction and os.clock() < q.nextAction) then
            if Farm.eventInZone("Pinata", id, q.param.words) then
                stopAssist("pinata out of range")
                return true
            end
            if not eventItem("Pinata") then return false, "no nearby pinata or item", "resource" end
        end
        if QuestBot.assist ~= q then
            stopAssist("changed pinata")
            QuestBot.assist, q.since, q.state = q, os.clock(), "RUNNING"
            log(q, "assist started", "alongside " .. foreground.id)
        end
        if target then
            if canAssist(foreground, q) == id then Farm.focusEvent("Pinata", id, true) end
            return true
        end
        requestPinata(foreground, q, id)
        return true
    end

    local function eventAssist(foreground)
        for _, q in ipairs(QuestBot.goals) do
            if q.event == "Pinata" and q.stars <= foreground.stars and ready(q, os.clock()) then
                local ok, handled, why, category = pcall(assistPinata, foreground, q)
                if not Motion.allowed() or QuestBot.records[q.id] ~= q then return end
                if not ok then cooldown(q, "exception", "assist: " .. tostring(handled))
                elseif not handled then cooldown(q, category, why) end
                return
            end
        end
        stopAssist("no eligible pinata")
    end

    local function runTurn(q, goal, handler, param)
        if handler.kind ~= "instance" and handler.kind ~= "inventory" and (Motion.trip or InstancingCmds.IsInInstance()) then
            local ok, why, category = Motion.instance(nil)
            if not ok then return false, why, category end
        end
        if not Motion.allowed() then return false, "cancelled" end
        local handled, why, category = handler.run(param, goal.title, Motion.allowed, goal, q)
        if Motion.allowed() and handler.name == "Farm" then
            if handled then eventAssist(q) else stopAssist("foreground stopped farming") end
        end
        return handled, why, category
    end

    -- Keep the scheduler responsive while an instance or a server call yields.
    -- A single in-flight turn can publish only to the generation that issued it.
    local function dispatch(q)
        if not ready(q, os.clock()) then return end
        local ticket, goal, handler, param = q.ticket, q.goal, q.handler, q.param
        startTask(q, false, function()
            if not Motion.valid(ticket) then return end
            local ok, handled, why, category = Motion.call(ticket, runTurn, q, goal, handler, param)
            if not ok then error(handled, 0) end
            return handled, why, category
        end, function(ok, handled, why, category)
            if not Motion.valid(ticket) then return end
            if not ok then
                q.result = { category = "exception", reason = tostring(handled) }
            elseif not handled then
                q.result = { category = category or "temporary", reason = why or "handler unavailable" }
            else
                q.state, q.reason = why and "WAITING" or "RUNNING", why
            end
        end)
    end

    local function step(active)
        if not active() then return end
        local current = QuestBot.foreground
        if current and not Motion.valid(current.ticket) then
            QuestBot.cancel("execution invalidated")
        elseif current and current.result then
            cooldown(current, current.result.category, current.result.reason)
        end
        local character = LP.Character
        if not character or not character:FindFirstChild("HumanoidRootPart") then
            if QuestBot.foreground then QuestBot.cancel("waiting for character") end
            setStatus("waiting for character")
            return
        end
        local goals = readGoals(active)
        if not goals or not active() then return end
        local q = choose(goals, os.clock())
        if not active() or LP.Character ~= character then return end
        if not q then
            if QuestBot.foreground then QuestBot.cancel("no eligible goals") end
            setStatus(#goals == 0 and "no active goals" or "waiting for eligible goals")
            return
        end
        acquire(q, active)
        setStatus(("[%d*] %s | %s"):format(q.stars, q.handler.name, q.goal.title))
        dispatch(q)
    end

    function QuestBot.Step(active)
        local ok, err = pcall(step, active)
        if not ok and active() then
            local q = QuestBot.foreground
            if q then cooldown(q, "exception", err)
            else log(nil, "scheduler", err, 5, true) end
            setStatus("waiting for goal data")
        end
    end

    function QuestBot.reset(on)
        QuestBot.cancel(on and "starting" or "disabled")
        QuestBot.nextReport = 0
        -- Keep unexpired deadlines across toggles. A fresh snapshot retires
        -- records that disappeared while the bot was off.
        setStatus(on and "checking goals" or "idle")
    end

    function QuestBot.report()
        local now = os.clock()
        if not settings.starplatinum or now < (QuestBot.nextReport or 0) then return end
        QuestBot.nextReport = now + Config.report
        local parts = { "[QuestBot]", QuestBot.status }
        for _, q in ipairs(QuestBot.goals) do
            local detail = q.state
            if q.retryAt > now then detail = detail .. (" %.1fs"):format(q.retryAt - now)
            elseif q.since then detail = detail .. (" %.1fs unchanged"):format(elapsed(q, now)) end
            table.insert(parts, ("%d* %s %s/%s %s"):format(q.stars, q.goal.title, q.progress,
                tostring(q.goal.amount or "?"), detail))
        end
        print(table.concat(parts, " | "))
    end

    local function guiClaim(remote)
        local pg = LP:FindFirstChild("PlayerGui")
        local unlocks = pg and pg:FindFirstChild("Rank") and pg.Rank:FindFirstChild("Frame")
        unlocks = unlocks and unlocks:FindFirstChild("Rewards")
        unlocks = unlocks and unlocks:FindFirstChild("Items")
        unlocks = unlocks and unlocks:FindFirstChild("Unlocks")
        if not unlocks then return end
        for _, v in ipairs(unlocks:GetChildren()) do
            if v.Name == "ClaimSlot" then
                local titleObj = v:FindFirstChild("Title")
                local tierNum = titleObj and tonumber(string.match(tostring(titleObj.Text), "%d+") or "")
                local statusObj = v:FindFirstChild("Status")
                local claimed = statusObj and statusObj:IsA("TextLabel") and string.find(string.lower(statusObj.Text), "claimed", 1, true)
                if tierNum and not claimed then
                    pcall(function() remote:FireServer(tierNum) end)
                    task.wait(.35)
                end
            end
        end
    end

    function RankBot.ClaimTick()
        local remote = Net:FindFirstChild("Ranks_ClaimReward") or Net:FindFirstChild("Ranks_ClaimReward_Claim")
        if not remote then return end
        local s = Save.Get()
        local ok = false
        if s and RanksUtil then
            ok = pcall(function()
                local rid = RanksUtil.RankIDFromNumber(s.Rank)
                local rank = rid and Directory.Ranks[rid]
                if not rank or not rank.Rewards then error("no rank data") end
                local redeemed = s.RedeemedRankRewards or {}
                local need = 0
                for i, reward in ipairs(rank.Rewards) do
                    need += reward.StarsRequired
                    if (s.RankStars or 0) < need then break end
                    if not redeemed[tostring(i)] then
                        remote:FireServer(i)
                        task.wait(0.4)
                    end
                end
            end)
        end
        if not ok then guiClaim(remote) end
    end
end

local loaded, OrionLib = pcall(function()
    local source = game:HttpGet("https://raw.githubusercontent.com/jensonhirst/Orion/main/source")
    -- Orion's drag and slider listeners are attached to a service that outlives the UI.
    if source:find("local function AddConnection(Signal, Function)", 1, true) then
        source = source:gsub("UserInputService%.InputChanged:Connect%(function%(",
            "AddConnection(UserInputService.InputChanged, function(")
    end
    local init, err = loadstring(source)
    if not init then error(err, 0) end
    return init()
end)
if loaded and type(OrionLib) == "table" then Hub.ui = OrionLib end
if not Hub.current() then Hub.closeUI() return end
if not loaded or type(OrionLib) ~= "table" then
    Hub.env.scriptreexecuting = false
    Hub.stop()
    warn("[nowait hub] UI library unavailable: " .. tostring(OrionLib))
    return
end

local Network = safeRequire(Client, "Network")
FishBot = {}
do
    local LP = Players.LocalPlayer
    local FishCmds = safeRequire(Library, "Client.EventFishingCmds", "optional")
    local ToolUtil = safeRequire(Library, "Util.ToolUtil")
    local FishUtil = safeRequire(Library, "Util.EventFishingUtil")
    local CatchItem = safeRequire(Library, "Items.CatchItem")
    local lastPos, warned = nil, false
    local RODS = { "Basic", "Sturdy", "Stone", "Iron", "Golden", "Platinum", "Emerald", "Frozen" }

    local function waterAt(p)
        local model = InstancingCmds.GetModel()
        if not model then return nil end
        local params = RaycastParams.new()
        params.IgnoreWater = false
        params.FilterType = Enum.RaycastFilterType.Include
        params.FilterDescendantsInstances = { workspace.Terrain, model }
        local r = workspace:Raycast(p + Vector3.new(0, 20, 0), Vector3.new(0, -100, 0), params)
        if r and r.Material == Enum.Material.Water then return r.Position end
    end

    local function validSpot(w, hrp, maxd)
        return w and (hrp.Position - w).Magnitude < maxd and FishCmds.FindRegion(CFrame.new(w)) ~= nil
    end

    local function findSpot(hrp, maxd)
        if lastPos and validSpot(waterAt(lastPos), hrp, maxd) then return lastPos end
        for _, frac in ipairs({ 0.5, 0.75, 0.9 }) do
            for a = 0, 330, 30 do
                local r = math.rad(a)
                local p = hrp.Position + Vector3.new(math.cos(r), 0, math.sin(r)) * maxd * frac
                local w = waterAt(p)
                if validSpot(w, hrp, maxd) then lastPos = w return w end
            end
        end
    end

    local function equipBestRod()
        local bestUid, bestRank = nil, 0
        for _, cat in pairs(Hub.data().Inventory or {}) do
            if type(cat) == "table" then
                for uid, v in pairs(cat) do
                    if type(v) == "table" and type(v.id) == "string" and v.id:find("Fishing Rod") then
                        local rank = 1
                        for i, n in ipairs(RODS) do if v.id:find(n, 1, true) then rank = i end end
                        if rank > bestRank then bestUid, bestRank = uid, rank end
                    end
                end
            end
        end
        if not bestUid then return false end
        if not Motion.allowed() then return false end
        return Network.Invoke("Tools_SetSelectedTool", "Rod", bestUid) ~= false
    end

    local function sellFish()
        local ids = {}
        for uid in pairs(CatchItem:All()) do ids[#ids + 1] = uid end
        if #ids > 0 then pcall(function() Network.Invoke("EB_Redeem", ids) end) end
    end

    function FishBot.Tick(active, quest)
        local function cancelled()
            return not Motion.allowed() or (active and not active()) or (quest and settings.SkipFishQuests)
        end
        if cancelled() then return false end
        if quest and not FishCmds then return false, "fishing module unavailable" end
        local entered, why, category = Motion.instance("FishingEvent")
        if not entered then return false, why, category end
        if not FishCmds then
            if not warned then warn("[AutoFish] EventFishingCmds not found"); warned = true end
            task.wait(5)
            return
        end
        if FishCmds.IsLocalFishing() then task.wait(0.5) return true end
        local hrp = LP.Character and LP.Character:FindFirstChild("HumanoidRootPart")
        if not hrp then task.wait(1) return end
        if not ToolUtil.GetSelectedTool(LP, "Rod") then
            if not equipBestRod() then
                if quest then return false, "no fishing rod in inventory", "resource" end
                OrionLib:MakeNotification({ Name = "Auto Fishing", Content = "No fishing rod in inventory.", Time = 3 })
                task.wait(3)
                return
            end
            task.wait(2)
        end
        if cancelled() then return false end
        local rod = FishCmds.LocalRod()
        if not rod then task.wait(1) return end
        if not FishUtil.InventoryHasSpace(LP) then
            if quest and not settings.AutoFish then return false, "fish inventory full", "resource" end
            sellFish()
            task.wait(1)
            if not FishUtil.InventoryHasSpace(LP) then task.wait(3) return end
        end
        local maxd = FishUtil.GetRodDirectory(rod.Item).MaxCastDistance
        local pos = findSpot(hrp, maxd)
        if not pos then task.wait(2) return false, "no fishing spot", "targets" end
        if cancelled() then return false end
        setthreadidentity(2)
        local ok, result = pcall(FishCmds.LocalCast, pos, true)
        setthreadidentity(8)
        if not ok then error(result, 0) end
        if result == false then return false, "cast rejected", "rejected" end
        return true
    end
end

function Check(zone)
    local unlocked = Zone_Unlocked(zone)
    if unlocked == false then
        OrionLib:MakeNotification({ Name = "Nuh uh!", Content = "This zone is locked.", Image = "rbxassetid://15257082607", Time = 5 })
    end
    return unlocked
end

if not Hub.current() then return end
local Window = OrionLib:MakeWindow({
    Name = "nowait hub V7 + V9 UI", HidePremium = false, IntroText = "nowait loader",
    IntroIcon = "rbxassetid://17208636609", Icon = "rbxassetid://17208636609",
    SaveConfig = false, ConfigFolder = "nowaithub/ps99",
})

do
    local UIS = { reg = {}, order = {}, counts = {}, toggles = {}, building = true }
    Hub.controls = UIS
    Hub.env.__UIS = UIS
    Store.initial = Store.readProfile()
    if not settings.AutoLoad then Store.initial = nil end
    UIS.mainId = 8
    pcall(function() if getthreadidentity then UIS.mainId = getthreadidentity() end end)
    if type(UIS.mainId) ~= "number" or UIS.mainId < 3 then UIS.mainId = 8 end
    function UIS.fixId() pcall(function() if setthreadidentity then setthreadidentity(UIS.mainId) end end) end

    local function encode(v)
        if typeof(v) == "Color3" then return { __c3 = { v.R, v.G, v.B } } end
        if typeof(v) == "EnumItem" then return { __enum = tostring(v.EnumType), name = v.Name } end
        return v
    end
    local function decode(v)
        if type(v) == "table" then
            if v.__c3 then return Color3.new(v.__c3[1], v.__c3[2], v.__c3[3]) end
            if v.__enum then
                local ok, e = pcall(function() return Enum[v.__enum][v.name] end)
                if ok then return e end
            end
        end
        return v
    end
    function UIS.save()
        Store.schedule()
    end

    function UIS.count()
        local count = 0
        for _ in pairs(settings.UI) do count += 1 end
        return count
    end

    local priority = { dropdown = 1, slider = 2, textbox = 2, color = 2, bind = 2, toggle = 3 }

    local function normalized(r, value)
        local v = decode(value)
        if r.setting == "AmountEgg" and type(v) == "number" then v = tostring(v) end
        if r.kind == "toggle" then
            if type(v) ~= "boolean" then return nil end
        elseif r.kind == "slider" then
            local n = tonumber(v)
            if not n or n ~= n or math.abs(n) == math.huge then return nil end
            local step = math.max(0, r.increment or 1)
            if step > 0 then n = math.round(n / step) * step end
            return math.clamp(n, r.min or 0, r.max or 100)
        elseif r.kind == "textbox" then
            if type(v) ~= "number" and type(v) ~= "string" then return nil end
            local text = tostring(v)
            return r.normalize and r.normalize(text) or text
        elseif r.kind == "bind" and type(v) == "string" then
            local ok, item = pcall(function() return Enum.KeyCode[v] end)
            if ok and item then return item end
            return Enum.UserInputType[v]
        elseif r.kind == "dropdown" then
            if type(v) ~= "string" and type(v) ~= "number" then return nil end
        end
        return v
    end

    local function applyValue(r, raw)
        local value = normalized(r, raw)
        if value == nil then return false end
        if r.last == value and not r.failed and (not r.setting or settings[r.setting] == value) then return true end
        local revision = r.revision
        local initialized = r.initialValue == value
        r.initialValue = nil
        if not initialized and r.el and type(r.el.Set) == "function" then
            local ok, err = pcall(r.el.Set, r.el, value)
            if not ok then
                if r.kind == "bind" or r.revision ~= revision then error(err, 0) end
                warn("[nowait hub] Could not refresh " .. r.key .. " display: " .. tostring(err))
            end
        end
        if r.kind ~= "bind" and r.revision == revision then r.callback(value) end
        return true
    end

    local function syncToggle(r, value)
        if not r.setting or UIS.syncing then return end
        local peers = UIS.toggles[r.setting]
        if not peers or #peers < 2 then return end
        UIS.syncing = true
        for _, peer in ipairs(peers) do
            if peer ~= r then
                local ok, err = pcall(applyValue, peer, value)
                if not ok then warn("[nowait hub] " .. peer.key .. ": " .. tostring(err)) end
            end
        end
        UIS.syncing = false
    end

    function UIS.snapshot()
        if UIS.building or Hub.restoring then return end
        local current = {}
        for _, r in ipairs(UIS.order) do
            local value = r.last
            if (value == nil or r.kind == "bind") and r.el and r.el.Value ~= nil then value = r.el.Value end
            if value ~= nil then current[r.key] = encode(value) end
        end
        settings.UI = current
    end

    local function savedValue(r, profile, ui)
        local raw = ui[r.key]
        if raw == nil and r.key == "Christmas/Craft dice (visits table)" then
            raw = ui["Christmas/Craft dice (at open dice table)"]
            if raw == nil then raw = ui["Christmas/Craft dice (teleports to table)"] end
        elseif raw == nil and r.key == "Christmas/Chests - Mega first" then
            raw = ui["Christmas/Luck chests - focus pets"]
        elseif raw == nil and r.key == "Christmas/Elf Workshop - 3 Icey, then Lucky I" then
            raw = ui["Christmas/Elf workshop: take the best item"]
        elseif raw == nil and r.key == "Christmas/Follow roll speed only (Peppermint)" then
            raw = ui["Christmas/Follow best buff zone"]
        end
        if profile and r.setting then
            if r.setting == "AutoGift" and raw == nil and ui["Consumables/Auto Open All Bundles"] ~= nil then
                raw = false
            end
            local peers = UIS.toggles[r.setting]
            if raw == nil or (peers and #peers > 1 and profile[r.setting] ~= nil) then
                raw = profile[r.setting]
            end
        end
        return raw
    end

    function UIS.restore(profile)
        for _, r in ipairs(UIS.order) do
            local raw = savedValue(r, profile, settings.UI)
            if raw ~= nil then
                local ok, value = pcall(normalized, r, raw)
                if not ok or value == nil then error("Invalid saved value for " .. r.key, 0) end
            end
        end
        local failures = 0
        for pass = 1, 3 do
            for _, r in ipairs(UIS.order) do
                if not Hub.current() then return end
                if priority[r.kind] == pass then
                    local raw = savedValue(r, profile, settings.UI)
                    if raw ~= nil then
                        local ok, applied = pcall(applyValue, r, raw)
                        if not ok or not applied then
                            failures += 1
                            warn("[nowait hub] " .. r.key .. ": " .. (ok and "Invalid saved value" or tostring(applied)))
                        end
                    end
                end
            end
        end
        if failures > 0 then error(tostring(failures) .. " controls failed to load", 0) end
    end

    local KINDS = { AddToggle = "toggle", AddSlider = "slider", AddDropdown = "dropdown",
                    AddColorpicker = "color", AddTextbox = "textbox", AddBind = "bind" }
    local IS_MOBILE = getgenv().NOWAIT_MOBILE
    if IS_MOBILE == nil then
        local uis = game:GetService("UserInputService")
        IS_MOBILE = uis.TouchEnabled and not uis.KeyboardEnabled
    end
    local function mobileSliders(obj)
        if not IS_MOBILE then return end
        local origSlider, textbox = obj.AddSlider, obj.AddTextbox
        if type(origSlider) ~= "function" or type(textbox) ~= "function" then return end
        obj.AddSlider = function(self, cfg, ...)
            if type(cfg) ~= "table" then return origSlider(self, cfg, ...) end
            local min, max = cfg.Min or 0, cfg.Max or 100
            local inc = (cfg.Increment and cfg.Increment > 0) and cfg.Increment or 1
            local cb = cfg.Callback
            local proxy = { Value = cfg.Default or min }
            local el, updating
            local function apply(v)
                if updating then return end
                local n = tonumber(v)
                if n and n == n and math.abs(n) < math.huge then
                    n = math.clamp(math.round(n / inc) * inc, min, max)
                    proxy.Value = math.round(n * 10000) / 10000
                else
                    n = nil
                end
                if el and el.Set then
                    updating = true
                    pcall(el.Set, el, tostring(proxy.Value))
                    updating = false
                end
                if n and cb then return cb(proxy.Value) end
            end
            el = textbox(self, { Name = cfg.Name, Default = tostring(proxy.Value), TextDisappear = false, Callback = apply })
            function proxy:Set(value) apply(value) end
            return setmetatable(proxy, { __index = function(_, k) return el and el[k] end })
        end
    end
    local function prepareControl(tab, kind, cfg)
        local base = tab .. "/" .. cfg.Name
        local count = (UIS.counts[base] or 0) + 1
        UIS.counts[base] = count
        local r = {
            key = count > 1 and (base .. "#" .. count) or base,
            kind = kind, setting = cfg.Setting, revision = 0,
            min = cfg.Min, max = cfg.Max, increment = cfg.Increment, normalize = cfg.Normalize,
        }
        if kind == "toggle" and r.setting then
            local group = UIS.toggles[r.setting] or {}
            UIS.toggles[r.setting] = group
            table.insert(group, r)
        end

        local profile = Store.initial
        if profile and kind ~= "bind" then
            local raw = savedValue(r, profile, profile.UI or {})
            local ok, value = pcall(normalized, r, raw)
            if ok and value ~= nil then
                cfg.Default = value
                r.initialValue = value
            end
        end
        if kind == "bind" then return r end

        local original = cfg.Callback
        if not original and r.setting and settings[r.setting] == nil then
            settings[r.setting] = cfg.Default
        end
        function r.callback(value, ...)
            if not Hub.current() then return end
            if UIS.building and r.initialValue ~= nil then return end
            if r.normalize then
                local canonical = normalized(r, value)
                if canonical == nil then return end
                if canonical ~= tostring(value) then
                    local revision = r.revision + 1
                    task.defer(function()
                        if Hub.current() and r.revision == revision and r.el and type(r.el.Set) == "function" then
                            pcall(r.el.Set, r.el, canonical)
                        end
                    end)
                end
                value = canonical
            end
            r.revision += 1
            if (kind == "toggle" or kind == "slider") and not r.failed and r.last == value
                and (not r.setting or settings[r.setting] == value) then return end
            r.failed = true
            if original then
                original(value, ...)
            elseif r.setting then
                settings[r.setting] = value
            end
            r.last, r.failed = value, false
            if not UIS.building and not Hub.restoring then
                settings.UI[r.key] = encode(value)
                Store.pendingChanges = true
                Store.schedule()
            end
            if kind == "toggle" and not UIS.building and not Hub.restoring then syncToggle(r, value) end
        end
        cfg.Callback = r.callback
        return r
    end

    local wrapped = setmetatable({}, { __mode = "k" })
    local function wrapElements(obj, tabName)
        if type(obj) ~= "table" or wrapped[obj] then return end
        wrapped[obj] = true
        mobileSliders(obj)
        for method, kind in pairs(KINDS) do
            local create = obj[method]
            if type(create) ~= "function" then continue end
            obj[method] = function(self, cfg, ...)
                if type(cfg) ~= "table" or type(cfg.Name) ~= "string" then return create(self, cfg, ...) end
                local r = prepareControl(tabName, kind, cfg)
                UIS.fixId()
                local element = create(self, cfg, ...)
                UIS.fixId()
                if type(element) == "table" then r.el = element end
                UIS.reg[r.key] = r
                table.insert(UIS.order, r)
                return element
            end
        end
        local addSection = obj.AddSection
        if type(addSection) == "function" then
            obj.AddSection = function(self, cfg, ...)
                local section = addSection(self, cfg, ...)
                wrapElements(section, tabName)
                return section
            end
        end
    end

    local skipTabs = { Settings = true }
    local makeTab = Window.MakeTab
    function Window:MakeTab(cfg, ...)
        local tab = makeTab(self, cfg, ...)
        if type(cfg) == "table" and not skipTabs[cfg.Name] then wrapElements(tab, tostring(cfg.Name)) end
        return tab
    end
end

local Main = Window:MakeTab({Name = "Auto Farm", Icon = "rbxassetid://15257082607", PremiumOnly = false})
local EggTab = Window:MakeTab({Name = "Eggs", Icon = "rbxassetid://15057348341", PremiumOnly = false})
local MiniTab = Window:MakeTab({Name = "Minigames", Icon = "rbxassetid://13813506545", PremiumOnly = false})
local DigFish = Window:MakeTab({Name = "Digsite/Fishing", Icon = "rbxassetid://16717409986", PremiumOnly = false})
local Quest = Window:MakeTab({Name = "Auto Quests", Icon = "rbxassetid://15055562843", PremiumOnly = false})
local MachTab = Window:MakeTab({Name = "Machines", Icon = "rbxassetid://15092228954", PremiumOnly = false})
local ConsTab = Window:MakeTab({Name = "Consumables", Icon = "rbxassetid://15057347575", PremiumOnly = false})
local MiscTab = Window:MakeTab({Name = "Misc", Icon = "rbxassetid://15057347941", PremiumOnly = false})
local SettingsTab = Window:MakeTab({Name = "Settings", Icon = "rbxassetid://15048277045", PremiumOnly = false})
local TimeTrialTab = Window:MakeTab({Name = "Time Trial", Icon = "rbxassetid://13813506545", PremiumOnly = false})
local ChristmasTab = Window:MakeTab({Name = "Christmas", Icon = "rbxassetid://15057347941", PremiumOnly = false})

function Hub.selectZone(zone)
    settings.someshit = zone
    if zone == "Best Zone" then
        local best = GetBestZone()
        settings.tofarm, settings.towalk = best.id, tostring(best.walk)
    elseif type(zone) == "string" and zone ~= "" then
        settings.tofarm, settings.towalk = zone:match("%u.*") or zone, zone
    else
        settings.tofarm, settings.towalk = nil, nil
    end
end

Main:AddSection({ Name = "Auto Farm" })
Main:AddDropdown({
    Setting = "someshit",
    Name = "Select Farming Zone", Default = "", Options = zoneList,
    Callback = Hub.selectZone,
})

Main:AddDropdown({
    Setting = "FarmingType",
    Name = "Select Farming Type", Default = "Normal", Options = {"Normal","Nearest","Bonus/Midas","Highest Health", "Smallest Health"}
})

Main:AddDropdown({
    Setting = "WalkMethod",
    Name = "Select Walking To Area Method", Default = settings.WalkMethod or "Walk", Options = {"Walk","Teleport"}
})

Main:AddToggle({
    Setting = "autofarm",
    Name = "Auto Farm", Default = false,
    Callback = function(on)
        local s = settings
        s.autofarm = on
        if on and s.tofarm then Check(s.tofarm) end
        StartLoop("autofarm", function()
            local s2 = settings
            if s2.AutoBreakType or s2.AutoDiamonds then task.wait(0.5) return end
            if s2.FarmingType == "Nearest" then
                Farm.Tick(nil, nil, "Nearest", s2.FarmBatch, s2.forcepet, true)
                return
            end
            local zoneId, walk, pref = ResolveFarm()
            Farm.Tick(zoneId, walk, s2.FarmingType or "Normal", s2.FarmBatch or 8, s2.forcepet, true, pref and { pref } or nil)
        end, 0)
    end
})

Main:AddSlider({
    Setting = "FarmBatch", Name = "Coins Per Tick (damage batch)", Min = 1, Max = 30, Default = 8,
    Color = Color3.fromRGB(255, 255, 255), Increment = 1, ValueName = "coins"
})

local defKind = table.find(Reg.kindNames, "Superior Mini-Chests") and "Superior Mini-Chests" or (Reg.kindNames[1] or "Diamonds")
Main:AddDropdown({
    Setting = "BreakType",
    Name = "Breakable Type To Farm", Default = defKind, Options = (#Reg.kindNames > 0 and Reg.kindNames or { "Diamonds" })
})
Main:AddToggle({
    Setting = "AutoBreakType",
    Name = "Auto Break Selected Type", Default = false,
    Callback = function(on)
        settings.AutoBreakType = on
        StartLoop("AutoBreakType", function()
            local s = settings
            local words = Reg.Words(s.BreakType or defKind)
            if not words then task.wait(1) return end
            local batch, vip = s.FarmBatch or 8, OwnsVIP()
            if words[1] == "diamond" then Farm.DiamondTick(batch, s.forcepet, words) task.wait(0.15) return end
            if Farm.ForceTick(batch, s.forcepet, words, nil, nil, vip) then return end
            local b = GetBestZone()
            if not Farm.ForceTick(batch, s.forcepet, nil, b.id, tostring(b.walk)) then task.wait(0.5) end
        end, 0)
    end
})

Main:AddToggle({
    Setting = "AutoDiamonds",
    Name = "Auto Farm Diamonds (VIP: spawn, else best zone)", Default = false,
    Callback = function(on)
        settings.AutoDiamonds = on
        StartLoop("AutoDiamonds", function()
            local s = settings
            if s.AutoBreakType then task.wait(0.5) return end
            Farm.DiamondTick(s.FarmBatch or 8, s.forcepet)
        end, 0.15)
    end
})

Main:AddToggle({
    Setting = "balon",
    Name = "Auto Shoot Balloons", Default = false,
    Callback = Hub.loopToggle("balon", 0.1, function(active)
        Shotballs()
        for _, v in pairs(GetCoinsBALL()) do
            if not active() then break end
            if not Motion.set(Players.LocalPlayer.Character.HumanoidRootPart, v:GetPivot()) then return end
            repeat
                task.wait()
                if not active() then return end
                Net.Breakables_PlayerDealDamage:FireServer(v.Name)
                Farm.sendSingle(v.Name)
            until not workspace.__THINGS.Breakables:FindFirstChild(v.Name)
        end
    end),
})

Main:AddSection({ Name = "Settings" })
Main:AddToggle({ Setting = "forcepet", Name = "Force Pet To Farm Coin", Default = false })

Main:AddToggle({
    Setting = "autoCollect_orb",
    Name = "Auto Collect Orbs/lootbags", Default = false,
    Callback = function(v)
        local a = OrbCmds
        settings.autoCollect_orb = v
        settings.AutoLootBag = v
        if v then
            a.DefaultPickUpDistance = math.huge
            a.CollectDistance = math.huge
        else
            a.DefaultPickUpDistance = settings.oldCollect2 or 500
            a.CollectDistance = settings.oldCollect1 or 500
        end
        if Lootbag and Lootbag.Claim then
            StartLoop("AutoLootBag", function(active)
                for _, bag in ipairs(workspace.__THINGS.Lootbags:GetChildren()) do
                    if not active() then break end
                    pcall(Lootbag.Claim, bag.Name)
                    task.wait(0.25)
                end
            end, 1, 1)
        end
    end
})

Main:AddToggle({
    Setting = "petsped",
    Name = "Inf pet speed", Default = settings.petsped or false,
    Callback = function(v)
        settings.petsped = v
        local PM = PetModule
        if not getgenv().OriginalCalcSpeed then getgenv().OriginalCalcSpeed = PM.CalculateSpeedMultiplier end
        if settings.petsped == true then
            PM.CalculateSpeedMultiplier = function(...) if settings.petsped then return 9e9 else return getgenv().OriginalCalcSpeed(...) end end
        elseif getgenv().OriginalCalcSpeed then
            PM.CalculateSpeedMultiplier = getgenv().OriginalCalcSpeed
        end
    end
})

Main:AddSection({ Name = "Area Progression" })
Main:AddToggle({
    Setting = "autobuy_zone",
    Name = "Auto Buy Next Zone", Default = false,
    Callback = function(v)
        settings.autobuy_zone = v
        StartLoop("autobuy_zone", function()
            local nz = GetNextZone()
            if nz then pcall(function() Net:WaitForChild("Zones_RequestPurchase"):InvokeServer(nz) end) end
        end, 2)
    end
})
Main:AddToggle({
    Setting = "AutoTPZone",
    Name = "Auto TP To Best Unlocked Zone", Default = false,
    Callback = function(v)
        settings.AutoTPZone = v
        StartLoop("AutoTPZone", function()
            local s = settings
            if s.autofarm or s.AutoBreakType or s.AutoDiamonds then task.wait(2) return end
            local b = GetBestZone()
            Farm.Ensure(b.id, tostring(b.walk))
        end, 3)
    end
})

Main:AddSection({ Name = "Auto Ultimate" })
function Hub.useUltimate()
    local id = GetUlt_Name()
    if id and ultimate_func.IsCharged(id) then
        Net:WaitForChild("Ultimates: Activate"):InvokeServer(id)
    end
end

Main:AddToggle({
    Setting = "autoult",
    Name = "Auto Use Equipped Ultimate", Default = false,
    Callback = Hub.loopToggle("autoult", 1, Hub.useUltimate),
})

EggTab:AddSection({ Name = "Auto Egg" })
-- Resolve label values independently of the auto-hatch worker.
function Hub.eggText(egg, opened)
    local entry = Directory.Eggs[egg]
    if not entry and not opened then return nil, "Unknown egg: " .. tostring(egg) end
    local id = entry and entry._id or egg
    local n
    if opened then
        local purchased = Hub.data().PurchasedEggs
        if type(purchased) ~= "table" then return nil, "PurchasedEggs unavailable" end
        local number = entry and tonumber(entry.eggNumber)
        local value = purchased[id]
        if value == nil then value = purchased[egg] end
        if value == nil and number then
            value = purchased[number]
            if value == nil then value = purchased[tostring(number)] end
        end
        n = tonumber(value == nil and 0 or value)
    else
        local price = Hub.eggCost(entry)
        if not price then return nil, "Egg price unavailable" end
        local function balance(currency)
            if currency == nil then return nil end
            local ok, value = pcall(CurrencyCmds.Get, currency)
            if ok then return tonumber(value) end
        end
        local coins = balance(entry.currency)
        if coins == nil then coins = balance(Directory.Currency[entry.currency]) end
        if coins == nil then return nil, "Currency balance unavailable" end
        n = math.floor(coins / price)
    end
    if not n or n ~= n or math.abs(n) == math.huge then
        return nil, "Invalid egg count"
    end
    local amount = formatAmount(n)
    if opened then return egg .. " Opened: " .. amount .. " Times" end
    return "Can Open: " .. amount .. " " .. egg
end

local openAmountLabel = EggTab:AddLabel("Can Open: ...")
local openedAmountLabel = EggTab:AddLabel("Opened: ...")

EggTab:AddDropdown({
    Setting = "egg",
    Name = "Select Egg", Default = "Cracked Egg", Options = GetAllEggs()["name"],
    Callback = function(value)
        settings.egg = value
        if Hub.showEgg then Hub.showEgg() end
    end,
})

local AmtOptions = {"max"}
for i = 1,99 do table.insert(AmtOptions, tostring(i)) end

EggTab:AddDropdown({
    Setting = "AmountEgg",
    Name = "Amount", Default = "", Options = AmtOptions
})

EggTab:AddToggle({
    Setting = "AutoHatch",
    Name = "Auto Hatch Eggs", Default = false,
    Callback = function(Value)
        settings.AutoHatch = Value
        StartLoop("AutoHatch", function()
            local s = settings
            local egg = s.egg or "Cracked Egg"
            local amt = tonumber(s.AmountEgg)
            if s.AmountEgg == "max" then amt = nil end
            local num = GetEggNumberByName(egg)
            local part = num and GetEggModelByNumber(num)
            if not Farm.hatchEgg(egg, part, amt) then task.wait(1) end
        end, 0.1)
    end
})

local EggsAnim = game.Players.LocalPlayer.PlayerScripts.Scripts.Game['Egg Opening Frontend']
local oldEggAnim = getsenv(EggsAnim).PlayEggAnimation

function Hub.restoreClient()
    if settings.autoCollect_orb then
        OrbCmds.CollectDistance = settings.oldCollect1
        OrbCmds.DefaultPickUpDistance = settings.oldCollect2
    end
    if settings.egganim or settings.starplatinum then
        getsenv(EggsAnim).PlayEggAnimation = oldEggAnim
    end
    if settings.petsped and Hub.env.OriginalCalcSpeed then
        PetModule.CalculateSpeedMultiplier = Hub.env.OriginalCalcSpeed
    end
end

EggTab:AddSection({ Name = "Settings" })
function SetEggAnim(off)
    pcall(function()
        if off then getsenv(EggsAnim).PlayEggAnimation = function() return end
        else getsenv(EggsAnim).PlayEggAnimation = oldEggAnim end
    end)
end
EggTab:AddToggle({
    Setting = "egganim",
    Name = "Remove Egg Animation", Default = false,
    Callback = function(anim)
        settings.egganim = anim
        SetEggAnim(anim or settings.starplatinum)
    end
})

MiniTab:AddSection({ Name = "Auto Do Obbys" })
MiniTab:AddDropdown({
    Setting = "WantedObby",
    Name = "Choice Obby To Do", Default = "", Options = (Instances)
})
MiniTab:AddToggle({
    Setting = "AutoOpenObbyChest",
    Name = "Auto Claim Obby Chest", Default = false
})
MiniTab:AddToggle({
    Setting = "AutoObby",
    Name = "Auto Complete This Obby", Default = false,
    Callback = Hub.loopToggle("AutoObby", 1, function()
        Farm.runObby(settings.WantedObby)
    end),
})

DigFish:AddDropdown({
    Setting = "DigArea",
    Name = "Select Digsite Area", Default = "Digsite", Options = {"Digsite", "AdvancedDigsite"}
})
DigFish:AddToggle({
    Setting = "AutoDig",
    Name = "Auto Digsite", Default = false,
    Callback = function(v)
        settings.AutoDig = v
        StartLoop("AutoDig", Dig, 0, 0)
    end
})
DigFish:AddToggle({
    Setting = "ignorebelow4tier",
    Name = "Ignore Chests Below 4 tier", Default = false
})
DigFish:AddToggle({
    Setting = "DigChest",
    Name = "Toggle Farm Chest", Default = false
})
DigFish:AddToggle({
    Setting = "CollectMagic",
    Name = "Toggle Farm Magic Pool", Default = false
})
local depthLabel = DigFish:AddLabel("Current Depth: ENTER DIGSITE")
DigFish:AddSlider({
    Setting = "GoUpAt",
    Name = "Depth To Go Top", Min = 1, Max = 255, Default = 255, Color = Color3.fromRGB(255,255,255), Increment = 1, ValueName = "Depth"
})
DigFish:AddParagraph("What does this do?","when auto dig reaches this depth script will teleport you to the top of digsite max is 255")

DigFish:AddSection({ Name = "Fishing" })
DigFish:AddToggle({
    Setting = "AutoFish",
    Name = "Auto Fishing", Default = false,
    Callback = Hub.loopToggle("AutoFish", 0.2, FishBot.Tick, true),
})

local questStatusLabel = Quest:AddLabel("Status: idle")

Quest:AddToggle({
    Setting = "starplatinum",
    Name = "Auto Quests (priority 4* > 3* > 2* > 1*)", Default = false,
    Callback = function(on)
        settings.starplatinum = on
        QuestBot.reset(on)
        SetEggAnim(on or settings.egganim)
        StartLoop("starplatinum", QuestBot.Step, QuestBot.config.interval)
    end
})
Quest:AddToggle({
    Setting = "AutoRankRewards",
    Name = "Auto Claim Rank Rewards", Default = false,
    Callback = Hub.loopToggle("AutoRankRewards", 1, RankBot.ClaimTick, true),
})
Quest:AddToggle({
    Setting = "SkipDigQuests",
    Name = "Ignore Digsite Quests", Default = true
})
Quest:AddToggle({
    Setting = "SkipFishQuests",
    Name = "Ignore Fishing Quests", Default = true
})
Quest:AddButton({ Name = "Print Breakable IDs / VIP info (F9 console)", Callback = function() Diagnostics.run("Breakable report", Farm.Debug) end })
Quest:AddButton({ Name = "Print Quest Goals (F9 console)", Callback = function() Diagnostics.run("Quest dump", QuestBot.Dump) end })

do
    local function addUpgrade(category, key, rarityKey, amountKey, machine, required, remote)
        local label = "Auto Upgrade " .. category .. "s"
        MachTab:AddSection({ Name = label })
        MachTab:AddDropdown({
            Setting = rarityKey, Name = "Select Rarity To Upgrade", Default = "Basic", Options = rarity,
            Callback = function(value) settings[rarityKey] = value end,
        })
        MachTab:AddToggle({
            Setting = key, Name = label, Default = false,
            Callback = Hub.loopToggle(key, 1, function(active)
                if not machine or not Hub.craftReady() then return end
                for uid, item in pairs(Hub.inventory(category)) do
                    if not Hub.craftReady() then return end
                    if not active() then return end
                    if not item.tn or rarity[item.tn] ~= settings[rarityKey] then continue end
                    local character = Players.LocalPlayer.Character
                    local root = character and character:FindFirstChild("HumanoidRootPart")
                    if not root then return end
                    setthreadidentity(2)
                    local ok, err = pcall(function()
                        local cost = required(item.tn)
                        if not cost or cost <= 0 then return end
                        local count = math.floor((item._am or 1) / cost)
                        local limit = tonumber(settings[amountKey])
                        if limit then count = math.min(count, math.floor(limit)) end
                        if count < 1 then return end
                        if (root.Position - machine.Position).Magnitude > 25 then
                            if not Motion.set(root, machine) then return end
                            task.wait(0.5)
                        end
                        if active() and root.Parent == character then
                            local sent, result = Hub.craft(Net:WaitForChild(remote), uid, count)
                            if sent == false then error(result, 0) end
                        end
                    end)
                    setthreadidentity(8)
                    if not ok then error(err, 0) end
                end
            end),
        })
        MachTab:AddTextbox({
            Setting = amountKey, Name = "Write New " .. category .. " Amount", Default = 1, TextDisappear = false,
            Callback = function(value) settings[amountKey] = tonumber(value) end,
        })
    end

    addUpgrade("Potion", "AutoUpgradePot", "PotionR2", "PotAmount", PotMachine,
        CalcPotionsPerTierRequired, "UpgradePotionsMachine_Activate")
    addUpgrade("Enchant", "AutoUpgradeEnch", "EnchantR", "EnchAmount", EnchMachine,
        CalcEnchantsPerTierRequired, "UpgradeEnchantsMachine_Activate")
end

MachTab:AddSection({ Name = "Auto Make Golden/Rainbow Pets" })
MachTab:AddToggle({
    Setting = "GRBestOnly",
    Name = "Only Pets From Best Egg", Default = false
})
MachTab:AddDropdown({
    Setting = "GREgg",
    Name = "Egg Used For Pet List", Default = "Best Egg", Options = { "Best Egg", "Selected Egg" }
})
MachTab:AddToggle({
    Setting = "GRSkipShiny",
    Name = "Skip Shiny Pets", Default = true
})
MachTab:AddTextbox({ Setting = "GRKeep", Name = "Keep At Least X Of Each Pet (unconverted)", Default = 0, TextDisappear = false, Callback = function(Value) settings.GRKeep = tonumber(Value) or 0 end })
MachTab:AddToggle({
    Setting = "AutoGolden",
    Name = "Auto Make Golden Pets", Default = false,
    Callback = Hub.loopToggle("AutoGolden", 1, function() GRTick("Golden") end, true),
})
MachTab:AddToggle({
    Setting = "AutoRainbow",
    Name = "Auto Make Rainbow Pets", Default = false,
    Callback = Hub.loopToggle("AutoRainbow", 1, function() GRTick("Rainbow") end, true),
})
MachTab:AddTextbox({ Setting = "PetaAmount", Name = "Write New Pets Amount (max conversions per pet per pass)", Default = 1, TextDisappear = false, Callback = function(Value) settings.PetaAmount = tonumber(Value) end })

ConsTab:AddSection({ Name = "TNT" })
do
    local function addTimedItem(id, key, intervalKey, remote)
        ConsTab:AddToggle({
            Setting = key, Name = "Auto " .. id, Default = false,
            Callback = Hub.loopToggle(key, 0, function()
                if not Hub.miscUid(id) then task.wait(0.5) return end
                Net:WaitForChild(remote):InvokeServer()
                task.wait(settings[intervalKey])
            end),
        })
        ConsTab:AddSlider({
            Setting = intervalKey, Name = id .. " Interval (seconds)", Min = 0.1, Max = 20, Default = 5,
            Color = Color3.fromRGB(0, 0, 200), Increment = 0.1, ValueName = "seconds",
            Callback = function(value) settings[intervalKey] = value end,
        })
    end
    addTimedItem("TNT Crate", "AutoTNTCrate", "TNTCrateInterval", "TNT_Crate_Consume")
    addTimedItem("TNT", "AutoTNT", "TNTInterval", "TNT_Consume")
end

ConsTab:AddSection({ Name = "Auto Flags" })
ConsTab:AddDropdown({ Setting = "Flag", Name = "Flag To Use", Default = "Coins Flag", Options = GetFlags2() })
ConsTab:AddToggle({
    Setting = "AutoFlag", Name = "Auto Use Flags", Default = false,
    Callback = Hub.loopToggle("AutoFlag", 1, function()
        if not settings.Flag or GetActiveFlag(GetCurrentZone()) ~= "No flag" then return end
        local uid = GetFlags(settings.Flag)
        if uid then Net:WaitForChild("Flags: Consume"):InvokeServer(settings.Flag, uid) end
    end),
})

ConsTab:AddSection({ Name = "Auto Sprinkler" })
ConsTab:AddToggle({
    Setting = "AutoSprinkler", Name = "Auto Use Sprinkler ", Default = false,
    Callback = Hub.loopToggle("AutoSprinkler", 0.1, function()
        if GetActiveSprinkler(GetCurrentZone()) ~= "No Sprinkler" then return end
        local uid = GetSprinklerUid()[1]
        if uid then Net:WaitForChild("Sprinklers: Consume"):InvokeServer("Breakable Sprinkler", uid) end
    end),
})

ConsTab:AddSection({ Name = "Auto Potions" })
ConsTab:AddDropdown({ Setting = "Potion", Name = "Potion To Use", Default = "Coins", Options = PotsTable() })
ConsTab:AddDropdown({ Setting = "PotionR", Name = "Potion Rarity To Use", Default = "Basic", Options = rarity })
ConsTab:AddToggle({
    Setting = "AutoPot", Name = "Auto Use Potion", Default = false,
    Callback = Hub.loopToggle("AutoPot", 1, function(active)
        local effects = Hub.data().Potions
        if not effects or effects[settings.Potion] then return end
        for uid, item in pairs(Hub.inventory("Potion")) do
            if not active() or effects[settings.Potion] then break end
            if item.id == settings.Potion and rarity[item.tn] == settings.PotionR then
                Net:WaitForChild("Potions: Consume"):FireServer(uid)
            end
        end
    end),
})

ConsTab:AddSection({ Name = "Auto Fruits" })
for _, fruit in ipairs({ "Banana", "Apple", "Orange", "Pineapple", "Watermelon" }) do
    local key = "AutoFruit_" .. fruit
    ConsTab:AddToggle({
        Setting = key, Name = "Auto Eat " .. fruit, Default = false,
        Callback = Hub.loopToggle(key, 1, function()
            local effects = Hub.data().Fruits
            if not effects or effects[fruit] then return end
            for uid, item in pairs(Hub.inventory("Fruits")) do
                if item.id == fruit and item._am and item._am >= 1 then
                    Net:WaitForChild("Fruits: Consume"):FireServer(uid, 1)
                    break
                end
            end
        end),
    })
end

ConsTab:AddSection({ Name = "Auto Random Events" })
for i,v in pairs(GetJarUid()) do if not table.find(jartab, v.id) then table.insert(jartab, v.id) end end
ConsTab:AddToggle({
    Setting = "AutoEventItems", Name = "Auto Use ALL Event Items (Party Box/Comet/Lucky Block/Pinata/Jar)", Default = false,
    Callback = function(on)
        settings.AutoEventItems = on
        StartLoop("AutoEventItems", function()
            for _, k in ipairs({ "PartyBox", "Comet", "LuckyBlock", "Pinata", "Jar" }) do
                if UseEventItem(k, k == "Jar" and settings.Jar or nil) then break end
            end
        end, 0.2)
    end
})
ConsTab:AddDropdown({
    Setting = "Jar", Name = "Jar To Use", Default = "Any", Options = jartab,
    Callback = function(Value) if Value == "Any" then settings.Jar = nil else settings.Jar = Value end end
})
do
    local function eventToggle(label, key, kind)
        ConsTab:AddToggle({
            Setting = key, Name = label, Default = false,
            Callback = Hub.loopToggle(key, 0.2, function()
                UseEventItem(kind, kind == "Jar" and settings.Jar or nil)
            end, true),
        })
    end
    eventToggle("Auto Use Coin Jar", "AutoJar", "Jar")
    eventToggle("Auto Use Party Box", "AutoPartyBox", "PartyBox")
    eventToggle("Auto Use Comet", "AutoComet", "Comet")
    eventToggle("Auto Use Lucky Block", "AutoLBlock", "LuckyBlock")
    eventToggle("Auto Use Pinata", "AutoPinata", "Pinata")
end

ConsTab:AddSection({ Name = "Auto Toys" })
for i,v in pairs(GetToys()) do table.insert(toytab, v.id) end
ConsTab:AddDropdown({ Setting = "Toy", Name = "Toy To Use", Default = "Toy Ball", Options = toytab })
ConsTab:AddToggle({
    Setting = "AutoToy", Name = "Auto Use Toys", Default = false,
    Callback = Hub.loopToggle("AutoToy", 1, function()
        local id = settings.Toy
        local remote = toyremote[id]
        if remote and CheckBuff(id) and Hub.miscUid(id) then remote:InvokeServer() end
    end),
})

ConsTab:AddSection({ Name = "Auto Gifts" })
do
    local function openItems(getItems)
        return function(active)
            local items = getItems()
            if #items == 0 then task.wait(0.2) return end
            for _, item in ipairs(items) do
                if not active() then return end
                Net:WaitForChild("GiftBag_Open"):InvokeServer(item.id, item.amount)
            end
        end
    end
    ConsTab:AddToggle({
        Setting = "AutoGift", Name = "Auto Open All Gifts", Default = false,
        Callback = Hub.loopToggle("AutoGift", 1, openItems(GetGifts)),
    })
    ConsTab:AddToggle({
        Setting = "AutoBundle", Name = "Auto Open All Bundles", Default = false,
        Callback = Hub.loopToggle("AutoBundle", 0, openItems(GetBundles)),
    })
end

do
    local modes = {}
    local healthFrames = { Progress = true, BottomProgress = true, DPS = true, Damages = true }
    local rewardSounds = {
        ["131714731070047"] = true, -- Christmas station claim
        ["14820013815"] = true, -- Chest open
    }

    local function writeProperty(object, property, value)
        object[property] = value
    end

    local function undoMask(object, property, record)
        if object[property] == record.mask then object[property] = record.original end
    end

    local function restore(state, object)
        local properties = state.hidden[object]
        if not properties then return end
        state.hidden[object] = nil
        for property, record in pairs(properties) do
            if record.changed then record.changed:Disconnect() end
            pcall(undoMask, object, property, record)
        end
    end

    local function reveal(object, previous)
        if object.LocalTransparencyModifier == 1 then object.LocalTransparencyModifier = previous end
    end

    -- Release a large world incrementally when the switch is turned off.
    -- Unloading or re-enabling always finishes the old pass before taking ownership.
    local retiring
    local function finishGraphics(state, sliced)
        if retiring ~= state then return end
        local deadline = os.clock() + 0.00125
        local function stillOwner()
            if sliced and os.clock() >= deadline then
                task.wait()
                deadline = os.clock() + 0.00125
            end
            return retiring == state
        end
        for object in pairs(state.hidden) do
            restore(state, object)
            if not stillOwner() then return end
        end
        for object, previous in pairs(state.faded) do
            state.faded[object] = nil
            pcall(reveal, object, previous)
            if not stillOwner() then return end
        end
        retiring = nil
    end

    local function stop(key, immediate)
        local state = modes[key]
        if not state then return end
        modes[key] = nil
        Hub.disconnectAll(state.connections)
        for i = #(state.hooks or {}), 1, -1 do
            local record = state.hooks[i]
            local ok, problem = pcall(hookfunction, record.target, record.original)
            if not ok then Diagnostics.warn("Restore local effects", problem) end
        end
        if state.hooks then table.clear(state.hooks) end
        for i = #(state.cleanup or {}), 1, -1 do
            local ok, problem = pcall(state.cleanup[i])
            if not ok then Diagnostics.warn("Restore local effects", problem) end
        end
        if state.cleanup then table.clear(state.cleanup) end
        if state.faded then
            retiring = state
            if immediate or Hub.stopping then finishGraphics(state, false)
            else task.spawn(finishGraphics, state, true) end
        else
            for object in pairs(state.hidden) do restore(state, object) end
        end
        if state.soundGroup then state.soundGroup:Destroy() end
    end

    function Hub.restoreFeedback()
        for key in pairs(modes) do stop(key, true) end
        if retiring then finishGraphics(retiring, false) end
    end

    local function mask(state, object, property, value, enforce)
        local properties = state.hidden[object]
        local existing = properties and properties[property]
        local original = object[property]
        if existing then
            -- A pooled instance can return before its delayed undo is due.
            if original ~= existing.mask then
                existing.original = original
                object[property] = existing.mask
            end
            return
        end
        if not enforce and original == value then return end
        if not properties then properties = {}; state.hidden[object] = properties end
        local entry = { mask = value, original = original }
        properties[property] = entry
        -- An immediate change signal can remove the object or unload the hub.
        -- Publish the undo record first, rolling it back on a denied write.
        if original ~= value then
            local ok, err = pcall(writeProperty, object, property, value)
            if not ok then
                properties[property] = nil
                if not next(properties) and state.hidden[object] == properties then state.hidden[object] = nil end
                error(err, 0)
            end
            if state.hidden[object] ~= properties or modes[state.key] ~= state then return end
        end
        if enforce then
            entry.changed = object:GetPropertyChangedSignal(property):Connect(function()
                if modes[state.key] ~= state or state.hidden[object] ~= properties then return end
                local current = object[property]
                if current ~= value then
                    entry.original = current
                    object[property] = value
                end
            end)
        end
    end

    local function watch(state, root, direct, apply)
        if not root then return end
        local added = direct and root.ChildAdded or root.DescendantAdded
        local removing = direct and root.ChildRemoved or root.DescendantRemoving
        table.insert(state.connections, added:Connect(function(object)
            if modes[state.key] == state and object:IsDescendantOf(root) then apply(object) end
        end))
        table.insert(state.connections, removing:Connect(function(object)
            if modes[state.key] == state then restore(state, object) end
        end))
    end

    local function feedbackModule(name, root)
        local identity = 8
        if type(getthreadidentity) == "function" then
            local ok, value = pcall(getthreadidentity)
            if ok and type(value) == "number" then identity = value end
        end
        if type(setthreadidentity) == "function" then pcall(setthreadidentity, 2) end
        local ok, value = pcall(function()
            local module = (root or Client):FindFirstChild(name)
            assert(module and module:IsA("ModuleScript"), "Missing feedback module " .. name)
            return require(module)
        end)
        if type(setthreadidentity) == "function" then pcall(setthreadidentity, identity) end
        if not ok then error(value, 0) end
        return value
    end

    local function suppressFeedback(state, target, numericReturn, filter, suppressed)
        assert(modes[state.key] == state and Hub.current() and not Hub.stopping, "Local effects cancelled")
        assert(type(hookfunction) == "function", "Source suppression requires hookfunction")
        assert(type(target) == "function", "Feedback entry point unavailable")
        state.hooks = state.hooks or {}
        local record = { target = target }
        local replacement = function(...)
            if modes[state.key] == state and Hub.current() and not Hub.stopping then
                local skip = filter == nil
                if filter then
                    -- Function-library dispatchers can sit between the effect and its caller.
                    for level = 2, 8 do
                        local caller = debug.info(level, "s")
                        if not caller then break end
                        if filter(caller, ...) then skip = true; break end
                    end
                end
                if skip then
                    if suppressed then return suppressed(...) end
                    if numericReturn then return 0 end
                    return
                end
            end
            return record.original(...)
        end
        record.original = hookfunction(target, replacement)
        table.insert(state.hooks, record)
        return record
    end

    local function currency(state)
        local burst = feedbackModule("CurrencyBurst")
        local effects = feedbackModule("WorldFX")
        -- These entry points only create reward visuals and temporary displayed-balance holds.
        -- Returning zero skips their animation delay; the HUD continues reading CurrencyCmds.
        suppressFeedback(state, burst.Orbs, true)
        suppressFeedback(state, burst.Play, true)
        suppressFeedback(state, effects.AddCurrency, false)
        local gui = Players.LocalPlayer:FindFirstChildOfClass("PlayerGui")
        if not gui then return end
        local function apply(object)
            if object.Name == "CurrencyBurstLayer" and object:IsA("ScreenGui") then
                mask(state, object, "Enabled", false, true)
            end
        end
        watch(state, gui, true, apply)
        for _, object in ipairs(gui:GetChildren()) do apply(object) end
    end

    local function breakableFeedback(state)
        local effects = feedbackModule("WorldFX")
        suppressFeedback(state, effects.Damage, false)
        local frontend = feedbackModule("BreakableFrontend")
        local environment = getfenv(frontend.Get)
        local update = environment and environment.updateBreakable
        local source = type(update) == "function" and debug.info(update, "s")
        local function fromFrontend(caller) return caller == source end
        -- The unique numeric upvalue is the frontend's cosmetic quality tier (1–3).
        -- Tier 1 takes the direct bar-update branch and never creates DAMAGE_TAKEN labels.
        if type(update) == "function" and type(debug.getupvalues) == "function"
            and type(debug.setupvalue) == "function" and type(debug.getupvalue) == "function" then
            local slot, previous, count = nil, nil, 0
            for i, value in pairs(debug.getupvalues(update)) do
                if type(value) == "number" then slot, previous, count = i, value, count + 1 end
            end
            assert(count == 1 and previous >= 1 and previous <= 3, "Breakable quality layout changed")
            assert(modes[state.key] == state and Hub.current(), "Local effects cancelled")
            state.cleanup = state.cleanup or {}
            table.insert(state.cleanup, function()
                if debug.getupvalue(update, slot) == 1 then debug.setupvalue(update, slot, previous) end
            end)
            debug.setupvalue(update, slot, 1)
            local functions = feedbackModule("Functions", Library)
            suppressFeedback(state, functions.GraphicsQuality, false, fromFrontend, function() return 1 end)
        end
        local things = workspace:FindFirstChild("__THINGS")
        local root = things and things:FindFirstChild("Breakables")
        if not root then return end
        local function apply(object)
            if not healthFrames[object.Name] or not object:IsA("Frame") then return end
            local hud = object.Parent
            local breakable = hud and hud.Parent
            if breakable and breakable.Parent == root and hud.Name == "HUD" and hud:IsA("BillboardGui") then
                mask(state, object, "Visible", false, true)
            end
        end
        watch(state, root, false, apply)
        for _, breakable in ipairs(root:GetChildren()) do
            local hud = breakable:FindFirstChild("HUD")
            if hud and hud:IsA("BillboardGui") then
                for _, frame in ipairs(hud:GetChildren()) do apply(frame) end
            end
        end
    end

    local function rewardAudio(state)
        local soundService = game:GetService("SoundService")
        local quiet = Instance.new("SoundGroup")
        quiet.Name, quiet.Volume = "NowaitMutedRewardSounds", 0
        quiet.Parent = soundService
        state.soundGroup = quiet
        local function apply(object)
            if object:IsA("Sound") and rewardSounds[object.SoundId:match("^rbxassetid://(%d+)$")] then
                mask(state, object, "SoundGroup", quiet, false)
            end
        end
        local things = workspace:FindFirstChild("__THINGS")
        local function attach(root)
            if not root then return end
            watch(state, root, false, apply)
            for _, object in ipairs(root:GetDescendants()) do apply(object) end
        end
        attach(workspace:FindFirstChild("__DEBRIS"))
        attach(things and things:FindFirstChild("Sounds"))
        attach(soundService)
    end

    local function breakableEffects(state)
        local frontend = feedbackModule("BreakableFrontend")
        local effects = feedbackModule("WorldFX")
        local functions = feedbackModule("Functions", Library)
        local audio = feedbackModule("Audio", Library)
        local environment = getfenv(frontend.Get)
        local source = debug.info(environment.updateBreakable, "s")
        local function fromBreakables(caller)
            return caller == source or (type(caller) == "string"
                and caller:find(".PlayerScripts.Scripts.Game.Breakable VFX (Enchants, etc.)", 1, true) ~= nil)
        end
        local function breakableModel(caller, model)
            if fromBreakables(caller) then return true end
            if typeof(model) ~= "Instance" then return false end
            local things = workspace:FindFirstChild("__THINGS")
            local root = things and things:FindFirstChild("Breakables")
            return root ~= nil and model:IsDescendantOf(root)
        end
        suppressFeedback(state, effects.ModelFlash, false, breakableModel)
        suppressFeedback(state, effects.ModelShake, false, breakableModel)
        suppressFeedback(state, environment.bonusAnimation, false)
        suppressFeedback(state, environment.AutoTapEffect, false)
        -- Keep the hit notification consumed by other client systems.
        local hitSignal, matches = nil, 0
        for _, value in pairs(debug.getupvalues(environment.playHitAnimation)) do
            if type(value) == "table" and type(value.FireAsync) == "function"
                and type(value.Connect) == "function" then
                hitSignal, matches = value, matches + 1
            end
        end
        assert(matches == 1, "Breakable hit signal layout changed")
        suppressFeedback(state, environment.playHitAnimation, false, nil, function(breakable)
            hitSignal:FireAsync(breakable)
        end)
        local function emptyParticles() return {}, {} end
        suppressFeedback(state, functions.Emit, false, fromBreakables, emptyParticles)
        suppressFeedback(state, functions.EmitFast, false, fromBreakables, emptyParticles)
        local silent = Instance.new("Sound")
        state.cleanup = { function() silent:Destroy() end }
        suppressFeedback(state, audio.Play, false, fromBreakables, function() return silent end)
    end

    local function findCosmeticFunction(roots, name, source, maxDepth)
        local seen = {}
        local function search(fn, depth)
            if type(fn) ~= "function" or seen[fn] or depth > (maxDepth or 3) then return nil end
            seen[fn] = true
            if debug.info(fn, "s") ~= source then return nil end
            if debug.info(fn, "n") == name then return fn end
            for _, value in pairs(debug.getupvalues(fn)) do
                if type(value) == "function" then
                    local found = search(value, depth + 1)
                    if found then return found end
                end
            end
        end
        for _, fn in pairs(roots) do
            local found = search(fn, 0)
            if found then return found end
        end
    end

    local function itemFlights(state)
        local root = Client:FindFirstChild("ChristmasRngCmds")
        assert(root, "Christmas item effects unavailable")
        local stations = feedbackModule("Stations", root)
        local present = feedbackModule("Present", root)
        local source = root.Present:GetFullName()
        local scatter = findCosmeticFunction(present.Networking, "scatter", source)
        assert(type(scatter) == "function", "Present scatter layout changed")
        -- Both paths animate rewards after they have already been credited.
        suppressFeedback(state, stations.FlyItem, false)
        suppressFeedback(state, scatter, false)
        local effects = feedbackModule("WorldFX")
        local function rewardCaller(caller)
            return type(caller) == "string" and (caller:find(".Client.ChristmasRngCmds.", 1, true) ~= nil
                or caller == "ReplicatedStorage.Library.Client.WorldFX.RewardItem")
        end
        suppressFeedback(state, effects.RewardItem, false, rewardCaller)
        suppressFeedback(state, effects.RewardImage, false, rewardCaller)
        local notifications = feedbackModule("Item", Client.NotificationCmds)
        local animate = findCosmeticFunction({ notifications.Bottom }, "animateInnerFrame",
            Client.NotificationCmds.Item:GetFullName())
        assert(type(animate) == "function", "Item notification animation layout changed")
        -- Keep the actual notification and its Claim routing; skip only its repeated glow echoes.
        suppressFeedback(state, animate, false)
    end

    local function rollerCosmetics(state)
        local root = Client:FindFirstChild("ChristmasRngCmds")
        assert(root, "Christmas roller effects unavailable")
        local commands = feedbackModule("ChristmasRngCmds")
        local event = feedbackModule("ChristmasRng", Library.Types)
        assert(type(commands.Instance) == "function", "Christmas instance lookup unavailable")
        state.cleanup = state.cleanup or {}
        local function stopRenderer(name)
            local renderer = feedbackModule(name, root)
            assert(type(renderer.OnLeave) == "function", "Christmas " .. name .. " teardown unavailable")
            local join = suppressFeedback(state, renderer.OnJoin, false)
            table.insert(state.cleanup, function()
                local active = InstancingCmds.Get()
                if active and active.instanceID == event.INSTANCE then
                    local identity = 8
                    if type(getthreadidentity) == "function" then
                        local ok, value = pcall(getthreadidentity)
                        if ok and type(value) == "number" then identity = value end
                    end
                    if setthreadidentity then pcall(setthreadidentity, 2) end
                    local ok, problem = pcall(function()
                        -- Fetch at restoration time; a zone change can replace the instance and model.
                        local instance = commands.Instance()
                        if instance then join.original(instance) end
                    end)
                    if setthreadidentity then pcall(setthreadidentity, identity) end
                    if not ok then error(problem, 0) end
                end
            end)
            -- These modules own only their renderers; keep their networking and state handlers.
            renderer.OnLeave()
        end
        for _, name in ipairs({ "RollerFX", "Combo", "Reveal" }) do stopRenderer(name) end
        local bells = feedbackModule("Bells", root)
        -- Bell state and readiness update before these optional HUD and sound effects run.
        suppressFeedback(state, bells.Effect, false)
        suppressFeedback(state, bells.PresentEffect, false)
    end

    local function rollAnimations(state)
        local frontend = feedbackModule("RngEggFrontend")
        local source = Client.RngEggFrontend:GetFullName()
        local animate = findCosmeticFunction({ frontend.PlayAnimation, frontend.PlayRolled },
            "playEggAnimationInternal", source)
        if not animate then
            animate = getfenv(frontend.PlayAnimation).playEggAnimationInternal
        end
        assert(type(animate) == "function", "Roll animation entry point unavailable")
        -- The public wrappers still release hidden inventory items and finish
        -- sled power accounting after the visual function returns.
        suppressFeedback(state, animate, false)
        pcall(frontend.CutRolled)
        mask(state, feedbackModule("Variables", Library), "PotatoMode", true)

        local root = Client:FindFirstChild("NightSledCmds")
        if root and root:FindFirstChild("Raid") then
            local raid = feedbackModule("Raid", root)
            local spawn = findCosmeticFunction({ raid.Begin }, "spawnRolled", root.Raid:GetFullName())
            local join = spawn and findCosmeticFunction({ spawn }, "joinPack", root.Raid:GetFullName())
            if join then
                suppressFeedback(state, join, false, nil, function() return false end)
            end
            local roots = { raid.Begin }
            for _, fn in pairs(raid.Networking or {}) do roots[#roots + 1] = fn end
            -- These functions create or animate presentation only. Keep the
            -- lane simulation, power banking, collision and reward handlers.
            for _, name in ipairs({ "healthBar", "showHealth", "showDamage", "stepSnowman" }) do
                local visual = findCosmeticFunction(roots, name, root.Raid:GetFullName(), 8)
                if visual then suppressFeedback(state, visual, false) end
            end
            local sleds = root:FindFirstChild("Sleds")
            if root:FindFirstChild("Models") then
                local models = feedbackModule("Models", root)
                local record
                record = suppressFeedback(state, models.Get, false, nil, function(name, ...)
                    -- CourseTrack accepts absent scenery templates. Filter
                    -- before its initial stream, not after the first ride frame.
                    if name == "CourseBackdrop" then return nil end
                    return record.original(name, ...)
                end)
            end
            local sceneScript = sleds and sleds:FindFirstChild("StartScene")
            if sceneScript then
                local scene = feedbackModule("StartScene", sleds)
                local freeze = findCosmeticFunction({ scene.new }, "freeze", sceneScript:GetFullName(), 3)
                -- Leave arch placement, collision/query setup and scene
                -- cleanup intact; skip only the three decorative frozen pets.
                if freeze then suppressFeedback(state, freeze, false) end
            end
            if root:FindFirstChild("Ride") and root:FindFirstChild("Run") then
                local ride = feedbackModule("Ride", root)
                local run = feedbackModule("Run", root)
                local record
                record = suppressFeedback(state, ride.LineUp, false, nil, function(...)
                    -- With no countdown this preview would be destroyed and
                    -- rebuilt by Play immediately. Keep Raid.LineUp's course.
                    if Hub.sledPriority() and run.COUNTDOWN == 0 and not raid.Active() then return end
                    return record.original(...)
                end)
            end
        end
    end

    function Hub.setRollAnimationsSuppressed(enabled)
        local key = "rollAnimations"
        if not enabled then stop(key) return end
        if modes[key] then return end
        local state = { key = key, connections = {}, hidden = {} }
        modes[key] = state
        local ok, problem = pcall(rollAnimations, state)
        if not ok then
            stop(key)
            Diagnostics.warn("Roll animations", problem, 30)
        end
    end

    local function lowDetail(state)
        if retiring then finishGraphics(retiring, false) end
        local lighting, terrain = game:GetService("Lighting"), workspace.Terrain
        local owner = Players.LocalPlayer
        local gui = owner:FindFirstChildOfClass("PlayerGui")
        local function active()
            return modes[state.key] == state and Hub.current() and not Hub.stopping
        end
        local applying
        local function writable()
            return applying ~= false and modes[state.key] == state
        end
        local function set(object, property, value, lock)
            -- Optional properties differ across client versions.
            if not writable() then return false end
            return pcall(mask, state, object, property, value, lock)
        end
        set(lighting, "GlobalShadows", false, true)
        set(lighting, "EnvironmentSpecularScale", 0)
        set(lighting, "EnvironmentDiffuseScale", 0)
        set(terrain, "Decoration", false)
        set(terrain, "WaterReflectance", 0)
        set(terrain, "WaterWaveSize", 0)
        set(terrain, "WaterWaveSpeed", 0)
        set(terrain, "WaterTransparency", 1)
        pcall(function()
            set(UserSettings():GetService("UserGameSettings"), "SavedQualityLevel", Enum.SavedQualitySetting.QualityLevel1)
        end)

        -- One number per ordinary part or decal, no per-part signals. Keep materials,
        -- collision, hit testing and texture IDs (including dig chest tiers) intact.
        local faded = {}
        state.faded = faded
        local function hide(object)
            if not writable() then return false end
            -- These two decorations explicitly rewrite their own local fade.
            local name = object.Name
            if name == "SleighLight" or (name and name:match("^Gift_0%d_")) then
                return set(object, "LocalTransparencyModifier", 1, true)
            end
            local previous = object.LocalTransparencyModifier
            if previous == 1 then return true end
            faded[object] = previous
            if pcall(writeProperty, object, "LocalTransparencyModifier", 1) then return true end
            faded[object] = nil
            return false
        end
        local function disable(object)
            set(object, "Enabled", false, true)
        end
        local function invisible(object)
            set(object, "Visible", false, true)
        end
        local function light(object)
            -- Some decorative scripts pulse and cache Brightness for later use.
            local dimmed = set(object, "Range", 0)
            set(object, "Enabled", false, not dimmed or object.Range ~= 0)
        end
        local zero = NumberRange.new(0)
        local function particles(object)
            -- Lifetime also blocks manual Emit() and survives Enabled toggles.
            -- A local fade covers pools which subsequently replace the lifetime.
            set(object, "Enabled", false)
            set(object, "Lifetime", zero, object.ClassName == "ParticleEmitter2D")
            if writable() then object:Clear() end
            if object.ClassName == "ParticleEmitter" then hide(object) end
        end
        local function ribbon(object)
            -- No per-beam or per-trail listener when the client supports a local fade.
            local ok, hidden = pcall(hide, object)
            set(object, "Enabled", false, not (ok and hidden))
            if object.ClassName == "Trail" then
                set(object, "Lifetime", 0)
                if writable() then object:Clear() end
            end
        end
        local function worldGui(object)
            if object.Active or object:FindFirstChildWhichIsA("GuiButton", true)
                or object:FindFirstChildWhichIsA("TextBox", true)
                or object:FindFirstChildWhichIsA("ScrollingFrame", true) then return end
            -- Zero means unlimited. A small positive distance keeps reused signs
            -- culled without installing a listener on every breakable.
            local culled = set(object, "MaxDistance", 1 / 64)
            set(object, "Enabled", false, not culled)
        end
        local function keepControl(object)
            -- A world panel can be parented before its buttons are built.
            local panel = object:FindFirstAncestorWhichIsA("LayerCollector")
            if panel and state.hidden[panel] then restore(state, panel) end
        end
        local handlers = {
            Terrain = false, ParticleEmitter = particles, ParticleEmitter2D = particles,
            Beam = ribbon, Trail = ribbon, Smoke = disable, Fire = disable, Sparkles = disable,
            Highlight = disable, Clouds = disable, ForceField = invisible, Explosion = invisible,
            BillboardGui = worldGui, SurfaceGui = worldGui,
            ImageButton = keepControl, TextButton = keepControl, TextBox = keepControl, ScrollingFrame = keepControl,
            Atmosphere = function(object)
                set(object, "Density", 0, true)
                set(object, "Haze", 0, true)
                set(object, "Glare", 0, true)
            end,
            Sky = function(object)
                set(object, "CelestialBodiesShown", false)
                set(object, "StarCount", 0)
            end,
            Humanoid = function(object)
                set(object, "DisplayDistanceType", Enum.HumanoidDisplayDistanceType.None)
            end,
        }
        local function classify(object)
            local class = object.ClassName
            local handler = handlers[class]
            if handler == nil then
                -- Cache misses too. UI, attachments and folders are very common.
                if object:IsA("BasePart") or object:IsA("Decal") then handler = hide
                elseif object:IsA("Light") then handler = light
                elseif object:IsA("PostEffect") then handler = disable
                elseif object:IsA("GuiBase3d") then handler = invisible
                else handler = false end
                handlers[class] = handler
            end
            return handler
        end

        local function apply(handler, object)
            applying = object
            local ok, hidden = pcall(handler, object)
            if handler == hide and not (ok and hidden) and writable() then
                -- A client that denies local fading can still reduce mesh detail.
                if object:IsA("MeshPart") then
                    set(object, "RenderFidelity", Enum.RenderFidelity.Performance)
                elseif object:IsA("Decal") then
                    set(object, "Transparency", 1)
                end
            end
            applying = nil
        end

        -- Short-lived effects take priority over streamed geometry and the
        -- initial walk. All three share one worker and one frame budget.
        local stack = { { workspace, lighting, gui } }
        local effects, parts, slots = {}, {}, {}
        local working, oversized, turn = false, false, 0
        local remaining, resetAt = 0, 0
        -- Walk each batch backwards even if newer objects arrive during a
        -- yield. Fill holes from the end so cancelling a pending item is O(1).
        local function take(queue, index)
            local object, last = queue[index], table.remove(queue)
            if last ~= object then queue[index], slots[last] = last, index end
            slots[object] = nil
            return object
        end
        local function pop(queue)
            local index = math.min(queue.cursor or #queue, #queue)
            queue.cursor = index > 1 and index - 1 or nil
            return take(queue, index)
        end
        local function unmask(object)
            local previous = faded[object]
            if previous ~= nil then
                faded[object] = nil
                pcall(reveal, object, previous)
            end
            if state.hidden[object] then restore(state, object) end
        end
        local function inside(object)
            return object:IsDescendantOf(workspace) or object:IsDescendantOf(lighting)
                or (gui and object:IsDescendantOf(gui))
        end
        local guiMatches
        local function guiEffects()
            return gui:QueryDescendants("ParticleEmitter2D, ViewportFrame, BillboardGui, SurfaceGui")
        end
        local function childrenOf(object)
            if object == gui then
                -- Skip ordinary HUD descendants when the engine supports selective queries.
                local ok, matches = pcall(guiEffects)
                if ok and type(matches) == "table" then
                    if #matches > 0 then guiMatches = matches end
                    return matches
                end
            end
            return object:GetChildren()
        end
        local function scanOne()
            local siblings = stack[#stack]
            local object = table.remove(siblings)
            local matched = siblings == guiMatches
            if #siblings == 0 then
                stack[#stack] = nil
                if matched then guiMatches = nil end
            end
            if object ~= workspace and object ~= lighting and object ~= gui and not inside(object) then return end
            local handler = classify(object)
            if handler and handler ~= keepControl and not slots[object]
                and not state.hidden[object] and faded[object] == nil then
                apply(handler, object)
            end
            -- The query already found nested HUD effects. Only previews need
            -- a further walk to reach their 3D models.
            if matched and object.ClassName ~= "ViewportFrame" then return end
            local children = childrenOf(object)
            if #children > 0 then stack[#stack + 1] = children end
        end
        local function process(object)
            if inside(object) then apply(handlers[object.ClassName], object)
            else unmask(object) end
        end
        local function drain()
            while active() and (#effects > 0 or #parts > 0 or #stack > 0) do
                local deadline = os.clock() + 0.00125
                repeat
                    -- Under continuous effects, reserve turns for both models and
                    -- the initial walk. Empty queues donate their turns.
                    turn = turn % 8 + 1
                    if #stack > 0 and (turn == 8 or (#effects == 0 and #parts == 0)) then
                        pcall(scanOne)
                    elseif #parts > 0 and (turn % 3 == 0 or #effects == 0) then
                        pcall(process, pop(parts))
                    elseif #effects > 0 then
                        pcall(process, pop(effects))
                    else
                        break
                    end
                until os.clock() >= deadline or modes[state.key] ~= state
                if oversized then
                    if effects.large and #effects == 0 then effects = {} end
                    if parts.large and #parts == 0 then parts = {} end
                    if #effects == 0 and #parts == 0 then slots, oversized = {}, false end
                end
                -- Coalesce more same-frame arrivals instead of starting a fresh budget.
                task.wait()
                remaining, resetAt = 64, os.clock() + 1 / 60
            end
            if oversized then effects, parts, slots, oversized = {}, {}, {}, false end
            working = false
        end
        local function schedule()
            if working then return end
            working = true
            task.defer(drain)
        end
        local function enqueue(object)
            local handler = classify(object)
            if not handler or slots[object] or not active() then return end
            if handler == keepControl then
                keepControl(object)
                return
            end
            local queue = handler == hide and parts or effects
            local index = #queue + 1
            if index == 4096 then queue.large, oversized = true, true end
            slots[object], queue[index] = index, object
            schedule()
        end
        local function removing(object)
            local inProgress = applying == object
            if inProgress then applying = false end
            local index = slots[object]
            if index then
                local queue = handlers[object.ClassName] == hide and parts or effects
                take(queue, index)
                if #queue == 0 then queue.cursor = nil end
            end
            if faded[object] == nil and not state.hidden[object] then return end
            -- Restore ordinary pool returns immediately. During map unloads,
            -- pass excess writes to the same budgeted worker. It rechecks
            -- membership in case an object has already come back.
            local t = os.clock()
            if t >= resetAt then remaining, resetAt = 64, t + 1 / 60 end
            if remaining > 0 or inProgress then
                remaining -= 1
                unmask(object)
            else
                enqueue(object)
            end
        end
        local function playerAdded(object)
            if object.ClassName == "PlayerGui" then gui = object
            elseif gui and classify(object) and object:IsDescendantOf(gui) then enqueue(object) end
        end
        local function playerRemoving(object)
            if object == gui then gui = nil end
            removing(object)
        end
        state.cleanup = { function()
            guiMatches = nil
            table.clear(stack)
            table.clear(effects)
            table.clear(parts)
            table.clear(slots)
        end }
        if not active() then return end
        for _, root in ipairs({ workspace, lighting }) do
            table.insert(state.connections, root.DescendantAdded:Connect(enqueue))
            table.insert(state.connections, root.DescendantRemoving:Connect(removing))
        end
        -- Watch the owner so replacing a PlayerGui on respawn cannot leave a
        -- detached GUI or any of its property connections behind.
        table.insert(state.connections, owner.DescendantAdded:Connect(playerAdded))
        table.insert(state.connections, owner.DescendantRemoving:Connect(playerRemoving))
        schedule()
    end

    local function toggle(key, name, start)
        MiscTab:AddToggle({
            Setting = key, Name = name, Default = false,
            Callback = function(enabled)
                settings[key] = enabled
                if not enabled then stop(key) return end
                if modes[key] then return end
                local state = { key = key, connections = {}, hidden = {} }
                modes[key] = state
                local ok, problem = pcall(start, state)
                if not ok and modes[key] == state then
                    stop(key)
                    Diagnostics.warn("Local effects " .. name, problem)
                end
            end,
        })
    end

    MiscTab:AddSection({ Name = "Local Effects" })
    toggle("hideCurrencyBurst", "Hide coin pickup popups", currency)
    toggle("hideBreakableFeedback", "Hide breakable health and damage", breakableFeedback)
    toggle("muteRewardAudio", "Mute chest and station reward sounds", rewardAudio)
    toggle("stopBreakableEffects", "Stop breakable VFX and SFX", breakableEffects)
    toggle("lowDetailModels", "Low detail models and effects", lowDetail)
    toggle("stopItemFlights", "Stop flying item reward effects", itemFlights)
    toggle("stopRollerCosmetics", "Stop overhead dice and bell effects", rollerCosmetics)
end




do
    local inputService = game:GetService("UserInputService")
    local input, keyDown
    local key = Enum.KeyCode.F15

    local function queueRelease(heldInput)
        local environment = Hub.env
        local pending = environment.__NowaitAntiIdleRelease
        if type(pending) == "table" and pending.input then return end
        local record = { input = heldInput }
        environment.__NowaitAntiIdleRelease = record
        -- A blocked key-up must survive disabling or replacing this hub. Share
        -- one cleanup across reloads and let it drain after CoreGui releases focus.
        task.spawn(function()
            local delay = 2
            while record.input do
                task.wait(delay)
                local released = pcall(function() record.input:SendKey(false, key, false) end)
                if released then
                    record.input = nil
                    if environment.__NowaitAntiIdleRelease == record then
                        environment.__NowaitAntiIdleRelease = nil
                    end
                    return
                end
                delay = math.min(30, delay * 2)
            end
        end)
    end

    local function releaseKey()
        if not keyDown or not input then return true end
        local heldInput = input
        keyDown = false
        local released, problem = pcall(function() heldInput:SendKey(false, key, false) end)
        if not released then
            input = nil
            queueRelease(heldInput)
        end
        return released, problem
    end

    function Hub.stopAntiIdle()
        local released, problem = releaseKey()
        if not released then Diagnostics.warn("Anti AFK key release", problem, 300) end
        if not keyDown then input = nil end
    end

    local function pulse(active)
        if not active() or inputService:GetFocusedTextBox() then return end
        if Hub.env.__NowaitAntiIdleRelease then return end
        if keyDown then
            local released, problem = releaseKey()
            if not released then Diagnostics.warn("Anti AFK key release", problem, 300) return end
        end
        if not input then
            local created, value = pcall(function() return inputService:CreateVirtualInput() end)
            if not created or not value then
                Diagnostics.warn("Anti AFK", created and "Virtual input is unavailable" or value, 300)
                return
            end
            input = value
        end
        if not active() or Hub.env.__NowaitAntiIdleRelease then return end
        -- The game's Idle Tracking accepts keyboard input. F15 avoids jump/click actions.
        keyDown = true
        local pressed, problem = pcall(function() input:SendKey(true, key, false) end)
        if not pressed then
            keyDown = false
            input = nil
            Diagnostics.warn("Anti AFK input", problem, 300)
            return
        end
        task.wait()
        local released, releaseProblem = releaseKey()
        if not released then Diagnostics.warn("Anti AFK key release", releaseProblem, 300) end
    end

    MiscTab:AddSection({ Name = "Anti AFK" })
    MiscTab:AddToggle({
        Setting = "AntiAFK", Name = "Anti AFK (input keepalive)", Default = true,
        Callback = function(enabled)
            settings.AntiAFK = enabled
            if not enabled then Hub.stopAntiIdle() end
            StartLoop("AntiAFK", pulse, 60)
        end,
    })
end

MiscTab:AddSection({ Name = "Auto Gifts" })
MiscTab:AddToggle({
    Setting = "FreeGifts", Name = "Auto Free Gifts", Default = false,
    Callback = Hub.loopToggle("FreeGifts", 1, function(active)
        local redeemed = Hub.data().FreeGiftsRedeemed
        if not redeemed then return end
        for i = 1, 12 do
            if not active() then break end
            if redeemed[i] == nil then Net:WaitForChild("Redeem Free Gift"):InvokeServer(i) end
        end
    end),
})
MiscTab:AddToggle({
    Setting = "AutoTimeRewards", Name = "Auto Time Rewards", Default = false,
    Callback = Hub.loopToggle("AutoTimeRewards", 0.1, ClaimDaily),
})

MiscTab:AddSection({ Name = "Misc" })
MiscTab:AddButton({
    Name = "Collect Shiny Relics",
    Callback = function()
        for _, relic in ipairs(workspace.__THINGS.ShinyRelics:GetChildren()) do
            if relic:IsA("BasePart") and relic.Transparency == 0 then RelicClicked(getShiny(relic)) end
        end
    end,
})
MiscTab:AddToggle({
    Setting = "HiddenSh", Name = "Auto Find Hidden Presents", Default = false,
    Callback = Hub.loopToggle("HiddenSh", 0, function(active)
        local character = Players.LocalPlayer.Character
        if not character or not character.PrimaryPart then task.wait(0.5) return end
        local origin = character:GetPivot()
        for _, present in ipairs(workspace.__THINGS.HiddenPresents:GetChildren()) do
            if present:IsA("BasePart") and present.Transparency == 0 then
                if not Motion.pivot(character, present.CFrame) then return end
                task.wait(0.5)
                local ok, err = pcall(function()
                    if active() and present.Parent then Clicked(GetPresentTable(present)) end
                end)
                if active() and character.Parent and character.PrimaryPart then Motion.pivot(character, origin) end
                if not ok then error(err, 0) end
                break
            end
        end
        task.wait(5)
    end),
})

MiscTab:AddButton({ Name = "Debug: runtime errors (F9)", Callback = Diagnostics.summary })
MiscTab:AddButton({ Name = "Debug: toggle periodic quest logs", Callback = function()
    Diagnostics.questReports = not Diagnostics.questReports
    print("[nowait hub] Periodic quest logs " .. (Diagnostics.questReports and "on" or "off"))
end })

function Diagnostics.memory()
    local Stats = game:GetService("Stats")
    local rows = {}
    local function measure(label, read, scale)
        local ok, value = pcall(read)
        local text = ok and type(value) == "number" and ("%.1f MB"):format(value / scale) or "unavailable"
        table.insert(rows, label .. ": " .. text)
    end
    measure("Total client", function() return Stats:GetTotalMemoryUsageMb() end, 1)
    measure("Lua heap", function() return collectgarbage("count") end, 1024)
    local missing = 0
    for _, tag in ipairs(Enum.DeveloperMemoryTag:GetEnumItems()) do
        local ok, mb = pcall(function() return Stats:GetMemoryUsageMbForTag(tag) end)
        if not ok or type(mb) ~= "number" then missing += 1
        elseif mb > 20 then table.insert(rows, ("%s: %.1f MB"):format(tag.Name, mb)) end
    end
    if missing > 0 then table.insert(rows, "Unavailable memory tags: " .. missing) end
    table.insert(rows, "UI elements tracked: " .. #Hub.controls.order)
    Diagnostics.rows("[Mem] Snapshot", rows)
end
MiscTab:AddButton({ Name = "Debug: memory (F9)", Callback = function()
    Diagnostics.run("Memory report", Diagnostics.memory)
end })
MiscTab:AddSection({ Name = "Auto Rebirth" })
MiscTab:AddToggle({
    Setting = "AutoReb", Name = "Auto Rebirth", Default = false,
    Callback = Hub.loopToggle("AutoReb", 1, function()
        local rebirth = safeRequire(Client, "RebirthCmds")
        local nextRebirth = rebirth.GetNextRebirth()
        local number = nextRebirth and nextRebirth.RebirthNumber
        if not number then return end
        local info = rebirth.RebirthDirectoryFromNumber(number)
        if info and Zone_Unlocked(ZonesUtil.GetZoneFromNumber(info.ZoneNumberRequired)) then
            if Motion.allowed() then rebirth.Rebirth(tostring(number)) end
        end
    end),
})

MiscTab:AddSection({ Name = "Auto Buy" })
MiscTab:AddToggle({ Setting = "AutoVend", Name = "Auto Buy All Vending Machines", Default = false, Callback = Hub.loopToggle("AutoVend", 1, BuyVenders) })
MiscTab:AddToggle({ Setting = "AutoMerch", Name = "Auto Buy All Merchant", Default = false, Callback = Hub.loopToggle("AutoMerch", 1, BuyMerch) })

MiscTab:AddSection({ Name = "Auto Spinny Wheel" })
do
    local wheels = {
        Map = { zone = "3 | Castle", id = "StarterWheel", ticket = "Spinny Wheel Ticket" },
        Map2 = { zone = "100 | Tech Spawn", id = "TechWheel", ticket = "Tech Spinny Wheel Ticket" },
        Map3 = { zone = "200 | Prison Tower", id = "VoidWheel", ticket = "Void Spinny Wheel Ticket" },
    }
    MiscTab:AddToggle({
        Setting = "AutoCollectSpinny", Name = "Auto Collect Spinny Wheel Ticket", Default = false,
        Callback = Hub.loopToggle("AutoCollectSpinny", 1, function()
            for name, wheel in pairs(wheels) do
                local map = workspace:FindFirstChild(name)
                local zone = map and map:FindFirstChild(wheel.zone)
                local machine = zone and Find(zone, "SpinnyWheel")
                local timer = machine and Find(machine, "Timer")
                if timer and timer.Text == "Free Ticket Available!" then
                    Net:WaitForChild("Spinny Wheel: Request Ticket"):FireServer(wheel.id)
                end
            end
        end),
    })
    MiscTab:AddToggle({
        Setting = "AutoSpin", Name = "Auto Spin Spinny Wheel", Default = false,
        Callback = Hub.loopToggle("AutoSpin", 1, function(active)
            local tickets = SpinnyList()
            for name, wheel in pairs(wheels) do
                if not workspace:FindFirstChild(name) then continue end
                for _, id in ipairs(tickets) do
                    if not active() then return end
                    if id == wheel.ticket then Net:WaitForChild("Spinny Wheel: Request Spin"):InvokeServer(wheel.id) end
                end
            end
        end),
    })
end

function discoverKeyTypes()
    local groups = {}
    local misc = Hub.inventory("Misc")
    for _, item in pairs(misc) do
        local base = item.id:match("^(.-) Upper Half$") or item.id:match("^(.-) Lower Half$")
        if base then
            groups[base] = groups[base] or { upper = 0, lower = 0 }
            local amt = item._am or 1
            if string.find(item.id, "Upper Half", 1, true) then groups[base].upper = groups[base].upper + amt
            else groups[base].lower = groups[base].lower + amt end
        end
    end
    return groups
end

function findCombineRemote(baseName)
    local cleaned = baseName:gsub("%s+", "")
    local Network = ReplicatedStorage:FindFirstChild("Network")
    if not Network then return nil end
    for _, name in ipairs({ cleaned .. "_Combine", cleaned .. "Key_Combine", baseName .. "_Combine" }) do
        local r = Network:FindFirstChild(name)
        if r then return r end
    end
    for _, child in ipairs(Network:GetChildren()) do
        if string.find(child.Name, cleaned, 1, true) and string.find(child.Name, "_Combine", 1, true) then return child end
    end
    return nil
end

MiscTab:AddSection({ Name = "Auto Combine Keys" })
MiscTab:AddToggle({
    Setting = "AutoCombineKeys", Name = "Auto Combine All Keys", Default = settings.AutoCombineKeys,
    Callback = Hub.loopToggle("AutoCombineKeys", 1, function(active)
        for baseName, counts in pairs(discoverKeyTypes()) do
            if not active() then break end
            if counts.upper >= 1 and counts.lower >= 1 then
                local remote = findCombineRemote(baseName)
                if remote then
                    pcall(function() remote:InvokeServer(counts.upper, counts.lower) end)
                    task.wait(0.5)
                end
            end
        end
    end),
})

TimeTrialTab:AddSection({ Name = "Auto Farm" })
TimeTrialTab:AddToggle({
    Setting = "AutoTimeTrial",
    Name = "Auto Farm Time Trial Breakables", Default = false,
    Callback = Hub.loopToggle("AutoTimeTrial", 0, function(active)
        local breakables = Farm.breakables
        local targets = {}
        for _, model in pairs(Farm.byZone.TimeTrial or {}) do
            if model.Parent == breakables then
                local info = GetIdCoin(model.Name)
                table.insert(targets, { health = info and info.health or math.huge, model = model })
            end
        end
        if #targets == 0 then task.wait(1) return end
        table.sort(targets, function(a, b) return a.health < b.health end)
        for _, target in ipairs(targets) do
            if not active() then break end
            local model = target.model
            if model.Parent ~= breakables then continue end
            local character = Players.LocalPlayer.Character
            local root = character and character:FindFirstChild("HumanoidRootPart")
            if not Motion.set(root, model:GetPivot() + Vector3.new(0, 3, 0)) then return end
            while model.Parent == breakables do
                task.wait()
                if not active() or model.Parent ~= breakables then break end
                Net.Breakables_PlayerDealDamage:FireServer(model.Name)
                if settings.forcepet then Farm.sendSingle(model.Name) end
            end
        end
    end),
})
TimeTrialTab:AddToggle({
    Setting = "forcepet", Name = "Force Pet To Farm Coin", Default = settings.forcepet or false
})
TimeTrialTab:AddToggle({
    Setting = "autoultTimeTrial", Name = "Auto Use Equipped Ultimate", Default = false,
    Callback = Hub.loopToggle("autoultTimeTrial", 1, Hub.useUltimate),
})

local function initializeChristmas()
    local P, Inst = Players.LocalPlayer, InstancingCmds
    local genv = Hub.env
    local DEFAULTS = {
        paused = false,
        roll = true,
        keepNativeRoll = true,
        tree = true,
        zones = true,
        dice = true,
        potions = true,
        followBuff = true,
        craft = true,
        useDiceMegaII = true,
        useDiceMega = true,
        useDiceLuckyIII = false,
        useDiceLuckyII = true,
        useDiceLucky = true,
        useDiceIcey = true,
        craftDiceMegaII = true,
        craftDiceMega = true,
        craftDiceLuckyIII = false,
        craftDiceLuckyII = true,
        craftDiceLucky = true,
        craftDiceIcey = true,
        gigaReserveCount = 1,
        sledAuto = false,
        autoDiceMerchant = true,
        merchantInstant = false,
        merchantTeleport = true,
        merchantLogReplies = true,
        sledSteer = true,
        sledBoost = true,
        sledUpgrades = false,
        sledEquipBest = false,
        sledBuyBest = false,
        sledCoinsPotion = false,
        sledGiga = false,
        sledNight = 1,
        sledKeepCoins = 0,
        bossJoin = false,
        autoMittens = false,
        mittenTier = 1,
        mittensKeep = 0,
        elfTradeSelected = false,
        elfTradeMode = "Trade",
        elfTradeUIDs = "",
        elfTokensKeep = 0,
        craftPotions = true,
        potionCraftMinutes = 30,
        potionLimit = 0,
        stationTeleport = true,
        sell = false,
        stationClaim = true,
        stationFill = true,
        stationUpgrade = true,
        chest = true,
        elf = true,
        pass = true,
        errands = true,
        autoEnter = true,
        freeTree = false,
        decorate = false,
        claimTree = false,
        treeRebirth = false,
        hiddenPresents = false,
        presentKeys = false,
        presentPick = false,
        wheelSpin = false,
        workshopPick = false,
        craftBalanced = true,
        keepTop = 8,
        minSell = 5,
        errandInterval = 10,
        stationMinutes = 5,
        saveSeconds = 120,
        webhookMinute = false,
        webhookHourly = false,
        webhookMinuteUrl = "",
        webhookHourlyUrl = "",
    }

    local cfg = genv.PS99ChristmasRng
    if type(cfg) ~= "table" then
        cfg = {}
        genv.PS99ChristmasRng = cfg
    end
    if cfg.station ~= nil then
        if cfg.stationClaim == nil then cfg.stationClaim = cfg.station end
        if cfg.stationFill == nil then cfg.stationFill = cfg.station end
        cfg.station = nil
    end
    for k, v in pairs(DEFAULTS) do
        if cfg[k] == nil then cfg[k] = v end
    end
    -- The older build forced Icey off on every load. Enable the new timed
    -- control once, then preserve later choices made with that control.
    if cfg.iceySmartV1 ~= true then
        cfg.useDiceIcey = true
        cfg.iceySmartV1 = true
    end
    if cfg.goldBellMegaV1 ~= true then
        -- New controls have new saved UI names. Enable this requested behavior
        -- once, then keep later choices made with the Gold Bell controls.
        cfg.useDiceMegaII, cfg.useDiceMega = true, true
        cfg.goldBellMegaV1 = true
    end
    local savedWebhookConfig = Store.read("christmas_webhooks")
    local hasSavedWebhookConfig = false
    if type(savedWebhookConfig) == "string" then
        local ok, saved = pcall(HttpService.JSONDecode, HttpService, savedWebhookConfig)
        if ok and type(saved) == "table" then
            hasSavedWebhookConfig = true
            for _, key in ipairs({ "webhookMinute", "webhookHourly" }) do
                if type(saved[key]) == "boolean" then cfg[key] = saved[key] end
            end
            for _, key in ipairs({ "webhookMinuteUrl", "webhookHourlyUrl" }) do
                if type(saved[key]) == "string" then cfg[key] = saved[key] end
            end
        end
    end
    for _, key in ipairs({ "webhookMinuteUrl", "webhookHourlyUrl" }) do
        cfg[key] = type(cfg[key]) == "string"
            and cfg[key]:match("^%s*(.-)%s*$"):sub(1, 500) or ""
    end
    cfg.webhookMinute = cfg.webhookMinute == true
    cfg.webhookHourly = cfg.webhookHourly == true
    local function saveWebhookConfig()
        local ok, raw = pcall(HttpService.JSONEncode, HttpService, {
            webhookMinute = cfg.webhookMinute == true,
            webhookHourly = cfg.webhookHourly == true,
            webhookMinuteUrl = cfg.webhookMinuteUrl,
            webhookHourlyUrl = cfg.webhookHourlyUrl,
        })
        if not ok or not Store.write("christmas_webhooks", raw) then
            Diagnostics.warn("Christmas webhooks", "Could not save webhook settings", 30)
        end
    end
    if hasSavedWebhookConfig and type(Store.initial) == "table" then
        Store.initial.UI = Store.initial.UI or {}
        local ui = Store.initial.UI
        ui["Christmas/1 minute roll webhook"] = cfg.webhookMinute
        ui["Christmas/Hourly leaderboard webhook"] = cfg.webhookHourly
        ui["Christmas/1 minute webhook URL"] = cfg.webhookMinuteUrl
        ui["Christmas/Hourly webhook URL"] = cfg.webhookHourlyUrl
    end
    if cfg.enabled == false then cfg.paused = true end
    cfg.enabled = true

    -- Controls register synchronously. Each feature only needs its own modules.
    local Webhook
    local Mod, loading, failures = {}, {}, {}
    local Sled, Extras, Merchant
    local sources = {
        Event = "Types.ChristmasRng",
        Egg = "Client.RngEggCmds",
        EggDirectory = "Directory.RngEggs",
        EggFrontend = "Client.RngEggFrontend",
        Signal = "Signal",
        Variables = "Variables",
        Tree = "Client.ChristmasRngTreeCmds",
        TreeNodes = "Util.ChristmasRngTree",
        Zones = "Util.ChristmasRngZones",
        InstanceZones = "Client.InstanceZoneCmds",
        ChestData = "Client.BreakableFrontend",
        Dice = "Client.LuckyDiceCmds",
        LuckyDice = "Types.LuckyDice",
        Bells = "Util.ChristmasRngBells",
        BellTree = "Util.ChristmasRngTree",
        Consumables = "Client.ConsumableCmds",
        Merch = "Util.ChristmasRngMerchant",
        MerchantDirectory = "Directory.Merchants",
        MerchantItems = "Items",
        MerchantMastery = "Client.MasteryCmds",
        MerchantCommands = "Client.ChristmasRngCmds.DiceMerchant",
        MerchantTree = "Util.ChristmasRngTree",
        Stations = "Util.ChristmasRngStations",
        StationDamage = "Modules.RngInstanceDamage",
        StationTypes = "Items.Types",
        Elf = "Util.ChristmasRngElf",
        Perks = "Util.ChristmasRngPerks",
        Weather = "Util.ChristmasRngWeather",
        World = "Types.ChristmasRng.World",
        Pass = "Client.EventPassCmds",
        PetItem = "Items.PetItem",
        MiscItem = "Items.MiscItem",
        ConsumableItem = "Items.ConsumableItem",
        Inventory = "Client.InventoryCmds",
        Recipes = "Directory.HalloweenCraftingMachines",
        Tabs = "Client.TabController",
        Machines = "Client.MachineCmds",
        Flags = "Client.FFlags",
        Orn = "Util.ChristmasRngOrnaments",
        Hidden = "Util.ChristmasRngHidden",
        Part = "Util.ChristmasRngPart",
        RoomsU = "Util.ChristmasRngRooms",
        SledClient = "Client.NightSledCmds",
        SledTypes = "Types.NightSled",
        SledWorld = "Types.NightSled.World",
        SledDeck = "Client.ChristmasRngCmds.SledDeck",
        SledNight = "Client.ChristmasRngCmds.SledNight",
        SledSleds = "Util.NightSledSleds",
        SledUpgrades = "Util.NightSledUpgrades",
        SledRaidRules = "Util.NightSledRaid",
        SledGlide = "Client.NightSledCmds.Sleds.SledGlide",
        RideItems = "Client.NightSledCmds.RideItems",
        EventUpgrades = "Client.EventUpgradeCmds",
        UpgradeDirectory = "Directory.EventUpgrades",
        BossGate = "Client.ChristmasRngCmds.BossGate",
        Raid = "Client.NightSledCmds.Raid",
        Trader = "Client.ElfTraderCmds",
        TraderUtil = "Util.ChristmasRngElfTrader",
        TraderStand = "Client.ChristmasRngCmds.ElfTrader",
        Mittens = "Util.NightSledMittens",
        Effects = "Client.EffectCmds",
    }
    local needs = {
        roll = { "Egg", "EggDirectory" },
        keepNativeRoll = { "Egg", "EggDirectory", "EggFrontend", "Signal" },
        tree = { "Tree", "TreeNodes" },
        zones = { "InstanceZones", "Zones" },
        stationClaim = { "InstanceZones", "Stations", "World" },
        stationFill = { "InstanceZones", "Stations", "World", "StationDamage", "PetItem" },
        stationUpgrade = { "StationTypes" },
        followBuff = { "Weather", "InstanceZones" },
        potions = { "Weather", "Perks", "ConsumableItem", "Consumables" },
        dice = { "LuckyDice", "Dice" },
        craftPotions = { "World", "Recipes", "Flags" },
        craft = { "World", "Dice", "Tabs", "LuckyDice" },
        sell = { "Merch", "Stations", "StationDamage", "PetItem", "InstanceZones" },
        autoDiceMerchant = { "MerchantDirectory", "MerchantItems", "MerchantMastery" },
        merchantInstant = { "MerchantDirectory", "MerchantItems", "MerchantMastery", "MerchantCommands", "MerchantTree" },
        elf = { "Elf" },
        pass = { "Pass" },
        freeTree = { "Orn", "World" },
        decorate = { "Orn" },
        claimTree = { "Orn" },
        treeRebirth = { "Orn" },
        hiddenPresents = { "Hidden", "Part" },
        presentKeys = { "RoomsU", "Inventory", "MiscItem" },
        presentPick = { "RoomsU" },
        wheelSpin = { "RoomsU" },
        workshopPick = { "RoomsU" },
        sledAuto = { "SledClient", "SledTypes", "SledWorld", "SledDeck", "SledNight", "Raid", "Egg", "Tabs", "Variables" },
        sledSteer = { "SledRaidRules", "SledGlide" },
        sledBoost = { "SledClient", "SledTypes", "Raid", "SledRaidRules" },
        sledUpgrades = { "SledClient", "SledTypes", "SledWorld", "SledUpgrades", "SledRaidRules", "EventUpgrades", "UpgradeDirectory" },
        sledEquipBest = { "SledClient", "SledTypes", "SledWorld", "SledSleds" },
        sledBuyBest = { "SledClient", "SledTypes", "SledWorld", "SledSleds", "SledUpgrades" },
        sledCoinsPotion = { "SledClient", "SledTypes", "Raid", "RideItems" },
        sledGiga = { "SledClient", "SledTypes", "Raid", "RideItems", "LuckyDice", "Dice" },
        bossJoin = { "SledDeck", "BossGate", "Raid", "SledClient", "SledTypes" },
        autoMittens = { "Raid", "Mittens", "Effects", "ConsumableItem", "Consumables" },
        elfTradeSelected = { "Trader", "TraderUtil", "TraderStand" },
    }
    local parents = { sell = "errands", sledBoost = "sledAuto", sledSteer = "sledAuto", stationUpgrade = "stationFill" }
    local function requested(key)
        return cfg[key] == true and (not parents[key] or cfg[parents[key]] == true)
    end

    local function now() return os.clock() end

    -- Game modules refuse calls from the executor's normal identity ("non-RobloxScript"), so module and
    -- network calls run at identity 2 and the hub's identity (8) is restored right after.
    -- Calls can nest (a protected read inside a protected call). The inner call must hand identity 2 back to
    -- the outer one, otherwise everything after it runs at the executor identity and the game says access denied.
    local xpDepth = setmetatable({}, { __mode = "k" })
    local function xp(fn, handler, ...)
        local co = coroutine.running()
        local depth = xpDepth[co] or 0
        local prev = 2
        if depth == 0 then
            prev = 8
            pcall(function()
                local cur = getthreadidentity and getthreadidentity()
                if type(cur) == "number" then prev = cur end
            end)
        end
        xpDepth[co] = depth + 1
        pcall(setthreadidentity, 2)
        local r = table.pack(xpcall(fn, handler, ...))
        xpDepth[co] = depth > 0 and depth or nil
        pcall(setthreadidentity, prev)
        return table.unpack(r, 1, r.n)
    end
    local function pc(fn, ...)
        return xp(fn, function(e) return e end, ...)
    end
    local status = {
        action = "Ready", potionCraft = "Checking potion queue", diceCraft = "Checking dice recipes",
    }
    local holds, heldFor = {}, {}
    local function held(key)
        local untilAt = holds[key]
        if not untilAt then return false end
        if now() < untilAt then return true end
        holds[key], heldFor[key] = nil, nil
        return false
    end

    local function hold(key, seconds, reason)
        local untilAt = now() + seconds
        if untilAt > (holds[key] or 0) then
            holds[key], heldFor[key] = untilAt, reason
        end
    end

    local function on(key)
        if not requested(key) or held(key) then return false end
        local list = needs[key]
        if list then
            for _, name in ipairs(list) do
                if not Mod[name] then return false end
            end
        end
        return true
    end

    local Trace = {}
    local Clock = { jobs = {}, order = {}, epoch = 0, due = 0, tokens = setmetatable({}, { __mode = "k" }) }

    Clock.jobFor = {
        keepNativeRoll = "nativeRoll",
        bossJoin = "boss", autoMittens = "mittens", elfTradeSelected = "trader",
        tree = "upgrades", zones = "upgrades", followBuff = "weather",
        autoDiceMerchant = "merchant", merchantInstant = "merchant", merchantTeleport = "merchant",
        sledAuto = "sled", sledBoost = "sled", sledUpgrades = "sled", sledEquipBest = "sled",
        sledBuyBest = "sled", sledCoinsPotion = "sled", sledGiga = "sled",
    }
    function Clock.wake(name)
        local job = Clock.jobs[Clock.jobFor[name] or name]
        -- Roll has its own frame callback. Frequent stat signals should only
        -- wake the travel scheduler when a job can actually run.
        if not job or job.name == "roll" then return end
        job.wake = true
        if not job.busy then Clock.due = math.min(Clock.due, job.blocked) end
    end

    function Clock.refresh()
        Clock.wake("modules")
        Clock.wake("sample")
        Clock.wake("display")
    end

    -- Shared by Christmas Status and the webhook reports.
    local function validNumber(n)
        return type(n) == "number" and n == n and math.abs(n) < math.huge
    end

    local function comma(value)
        if not validNumber(value) then return "—" end
        if math.abs(value) >= 1e15 then return ("%.3g"):format(value) end
        local digits = ("%.0f"):format(math.abs(value))
        local grouped = #digits <= 3 and digits or digits:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
        return (value < 0 and "−" or "") .. grouped
    end

    Webhook = { minuteStatus = "Off", hourlyStatus = "Off" }
    do
        local HOUR, MINUTE = 3600, 60
        local BOARD, BOARD_LABEL = "ChristmasRngRolls3", "Board 3"
        do
            local ok, definitions = pc(function() return require(Library.Util.ChristmasRngBoard) end)
            local newest = 0
            for key, id in pairs(ok and type(definitions) == "table" and definitions or {}) do
                local version = type(key) == "string" and tonumber(key:match("^ROLLS(%d+)_ID$"))
                local open = version and definitions["Open" .. version]
                if version and version > newest and type(id) == "string" and type(open) == "function" then
                    local read, activeBoard = pc(open)
                    if read and activeBoard then BOARD, BOARD_LABEL, newest = id, "Board " .. version, version end
                end
            end
        end
        local SMASHED_BOARD = "NightSledGates"
        local MINUTE_PREFIX = "christmas_rolls_heartbeat_" .. BOARD .. "_"
        local MINUTE_STATE_FILE = MINUTE_PREFIX .. "state.json"
        local HOURLY_STATE_FILE = "christmas_rolls_hourly_" .. BOARD .. "_state.json"
        local MAX_SAMPLE_GAP, RATE_WINDOW, NAME_AGE = 300, 3600, 86400
        local UserService = game:GetService("UserService")
        local me = Players.LocalPlayer
        local env = Hub.env

        -- Stop a separately injected reporter only when its hub replacement is enabled.
        local function stopStandalone(mode)
            local key = mode == "minute" and "ChristmasRollsHeartbeat" or "ChristmasRngWebhookLogger"
            local old = env[key]
            if type(old) == "table" then
                if type(old.stop) == "function" then pcall(old.stop) end
                old.running = false
            end
        end
        if cfg.webhookMinute then stopStandalone("minute") end
        if cfg.webhookHourly then stopStandalone("hourly") end

        local function validId(n)
            return validNumber(n) and n > 0 and n % 1 == 0
        end
        local function validUrl(url)
            return type(url) == "string" and url:match("^https://discord%.com/api/") ~= nil
        end
        local function status(mode, message)
            local field = mode == "minute" and "minuteStatus" or "hourlyStatus"
            if Webhook[field] ~= message then
                Webhook[field] = message
                Clock.wake("display")
            end
        end
        local function readText(path)
            if type(readfile) ~= "function" then return nil end
            local ok, raw = pcall(readfile, path)
            return ok and type(raw) == "string" and raw or nil
        end
        local function readJson(path)
            local raw = readText(path)
            if not raw then return nil end
            local decoded, value = pcall(HttpService.JSONDecode, HttpService, raw)
            return decoded and type(value) == "table" and value or nil
        end
        local function writeJson(path, value, valid)
            if type(writefile) ~= "function" or not valid() then return false end
            local encoded, raw = pcall(HttpService.JSONEncode, HttpService, value)
            if not encoded or not valid() then return false end
            return pcall(writefile, path, raw)
        end
        local function utcDay(t) return os.date("!%Y-%m-%d", t) end
        local function dayPath(key) return MINUTE_PREFIX .. key .. ".json" end
        local function journalPath(key) return MINUTE_PREFIX .. key .. ".jsonl" end
        local appendHistory = type(appendfile) == "function" and appendfile or nil

        local saved = readJson(MINUTE_STATE_FILE)
        if type(saved) ~= "table" or saved.version ~= 2 then saved = {} end
        local minute = {
            version = 2,
            firstAt = validNumber(saved.firstAt) and saved.firstAt or nil,
            lastSampleAt = validNumber(saved.lastSampleAt) and saved.lastSampleAt or nil,
            sampleCount = validNumber(saved.sampleCount) and math.max(0, saved.sampleCount) or 0,
            totalGain = validNumber(saved.totalGain) and math.max(0, saved.totalGain) or 0,
            activeSeconds = validNumber(saved.activeSeconds) and math.max(0, saved.activeSeconds) or 0,
            lastRollSample = type(saved.lastRollSample) == "table" and saved.lastRollSample or nil,
            recent = type(saved.recent) == "table" and saved.recent or {},
            names = type(saved.names) == "table" and saved.names or {},
            boardSnapshot = type(saved.boardSnapshot) == "table" and saved.boardSnapshot or nil,
            lastDay = type(saved.lastDay) == "string" and saved.lastDay or nil,
            smashed = type(saved.smashed) == "table" and saved.smashed or {},
        }
        -- Both boards share the journal/name cache, but never a rate baseline.
        local smashed = minute.smashed
        smashed.totalGain = validNumber(smashed.totalGain) and math.max(0, smashed.totalGain) or 0
        smashed.activeSeconds = validNumber(smashed.activeSeconds) and math.max(0, smashed.activeSeconds) or 0
        smashed.recent = type(smashed.recent) == "table" and smashed.recent or {}
        smashed.lastRollSample = type(smashed.lastRollSample) == "table" and smashed.lastRollSample or nil
        smashed.boardSnapshot = type(smashed.boardSnapshot) == "table" and smashed.boardSnapshot or nil
        local function boardTrack(board) return board == SMASHED_BOARD and smashed or minute end
        local boards = {
            { id = BOARD, title = "Most Rolls", label = BOARD_LABEL, key = "rolls" },
            { id = SMASHED_BOARD, title = "Most Smashed", label = "NightSledGates", key = "smashed" },
        }
        local NAME_CACHE_LIMIT, nameCount = 256, 0
        local function validUsername(name)
            return type(name) == "string" and #name > 0 and #name <= 128
                and name:find("%c") == nil
        end
        local function trimNames(t, keep, normalize)
            local count = 0
            for key, cached in pairs(minute.names) do
                local id = type(key) == "string" and tonumber(key) or nil
                local valid = validId(id) and tostring(id) == key and type(cached) == "table"
                    and validUsername(cached.name) and validNumber(cached.at)
                    and cached.at >= 0 and cached.at <= t + 60
                local usedAt = valid and validNumber(cached.usedAt)
                    and cached.usedAt >= cached.at and cached.usedAt <= t + 60
                    and cached.usedAt or (valid and cached.at)
                if valid and ((keep and keep[key]) or t - usedAt < NAME_AGE) then
                    if normalize then
                        minute.names[key] = { name = cached.name, at = cached.at, usedAt = usedAt }
                    else
                        cached.usedAt = usedAt
                    end
                    count += 1
                else
                    minute.names[key] = nil
                end
            end
            if count > NAME_CACHE_LIMIT then
                local keys = {}
                for key in pairs(minute.names) do keys[#keys + 1] = key end
                table.sort(keys, function(a, b)
                    local aKeep, bKeep = keep and keep[a] == true, keep and keep[b] == true
                    if aKeep ~= bKeep then return aKeep end
                    local left, right = minute.names[a], minute.names[b]
                    if left.usedAt ~= right.usedAt then return left.usedAt > right.usedAt end
                    if left.at ~= right.at then return left.at > right.at end
                    return a < b
                end)
                for i = NAME_CACHE_LIMIT + 1, #keys do minute.names[keys[i]] = nil end
            end
            nameCount = math.min(count, NAME_CACHE_LIMIT)
        end
        local function cacheName(key, name, t, keep)
            if not minute.names[key] then
                if nameCount >= NAME_CACHE_LIMIT then
                    local oldestKey, oldest
                    for candidate, cached in pairs(minute.names) do
                        if not keep[candidate] and (not oldest or cached.usedAt < oldest.usedAt
                            or (cached.usedAt == oldest.usedAt and candidate < oldestKey)) then
                            oldestKey, oldest = candidate, cached
                        end
                    end
                    if not oldestKey then return end
                    minute.names[oldestKey] = nil
                    nameCount -= 1
                end
                nameCount += 1
            end
            minute.names[key] = { name = name, at = t, usedAt = t }
        end
        trimNames(os.time(), nil, true)
        local dayKey, dayData, minuteNextAt = nil, nil, 0
        local function pruneRecent(t, track)
            local recent = (track or minute).recent
            local length, write = #recent, 1
            for read = 1, length do
                local row = recent[read]
                if type(row) == "table" and validNumber(row.t) and validNumber(row.rolls)
                    and row.t >= t - RATE_WINDOW and row.t <= t + 60 then
                    if read ~= write then recent[write] = row end
                    write += 1
                end
            end
            for i = write, length do recent[i] = nil end
        end
        local function applyBoardSample(track, t, score)
            if validNumber(score) then
                local before = track.lastRollSample
                if type(before) == "table" and validNumber(before.t) and validNumber(before.rolls) then
                    -- These boards are cumulative. A lagging observation must
                    -- never lower the rate baseline and count its rebound twice.
                    if score < before.rolls then pruneRecent(t, track) return end
                    local elapsed = t - before.t
                    if elapsed > 0 and elapsed <= MAX_SAMPLE_GAP and score >= before.rolls then
                        track.totalGain += score - before.rolls
                        track.activeSeconds += elapsed
                    end
                end
                local row = { t = t, rolls = score }
                track.lastRollSample = row
                track.recent[#track.recent + 1] = row
            end
            pruneRecent(t, track)
        end
        local function applySample(sample, key)
            if type(sample) ~= "table" or not validNumber(sample.t) then return end
            local seq = validNumber(sample.seq) and sample.seq or minute.sampleCount + 1
            if seq <= minute.sampleCount then return end
            minute.sampleCount = seq
            minute.firstAt = minute.firstAt or sample.t
            minute.lastSampleAt, minute.lastDay = sample.t, key
            applyBoardSample(minute, sample.t, sample.boardRolls)
            applyBoardSample(smashed, sample.t, sample.boardSmashed)
            return true
        end
        local function replayDay(key)
            local pending, ordered = {}, true
            local function collect(sample)
                if type(sample) == "table" and validNumber(sample.seq) and sample.seq > minute.sampleCount then
                    local previous = pending[#pending]
                    if previous and sample.seq <= previous.seq then ordered = false end
                    -- Journal records can contain full ranks and names. Only these
                    -- board scores are enough to reconstruct both rate histories.
                    pending[#pending + 1] = {
                        seq = sample.seq, t = sample.t, boardRolls = sample.boardRolls,
                        boardSmashed = sample.boardSmashed,
                    }
                end
            end
            local day = readJson(dayPath(key))
            if type(day) == "table" and type(day.samples) == "table" then
                for _, sample in ipairs(day.samples) do collect(sample) end
            end
            local journal = readText(journalPath(key))
            if journal then
                for line in journal:gmatch("[^\r\n]+") do
                    local ok, sample = pcall(HttpService.JSONDecode, HttpService, line)
                    if ok then collect(sample) end
                end
            end
            if not ordered then table.sort(pending, function(a, b) return a.seq < b.seq end) end
            for _, sample in ipairs(pending) do applySample(sample, key) end
        end
        local replayed = false
        local function replayHistory(t)
            if replayed then return end
            replayed = true
            local today, yesterday = utcDay(t), utcDay(t - 86400)
            local lastDay = minute.lastDay
            if lastDay and lastDay < yesterday then replayDay(lastDay) end
            if not lastDay or lastDay <= yesterday then replayDay(yesterday) end
            replayDay(today)
        end
        local function loadDay(key)
            if key ~= dayKey then
                local old = readJson(dayPath(key))
                dayData = type(old) == "table" and type(old.samples) == "table" and old
                    or { version = 2, day = key, samples = {} }
                dayKey = key
            end
            return dayData
        end
        local function saveSample(sample, key, valid)
            if not valid() then return false end
            if appendHistory then
                local path = journalPath(key)
                local ok, line = pcall(HttpService.JSONEncode, HttpService, sample)
                if not ok or not valid() then return false end
                local existsOK, exists = false, true
                if type(isfile) == "function" then existsOK, exists = pcall(isfile, path) end
                if not valid() then return false end
                if existsOK and not exists then
                    return pcall(writefile, path, line)
                end
                -- A leading newline keeps a new record separate after a partial write.
                return pcall(appendHistory, path, "\n" .. line)
            end
            local day = loadDay(key)
            day.samples[#day.samples + 1] = sample
            return writeJson(dayPath(key), day, valid)
        end
        local function rates(track)
            -- Only authoritative leaderboard score deltas enter either pace.
            local avg = track.activeSeconds > 0 and track.totalGain * HOUR / track.activeSeconds or nil
            local gain, seconds, before = 0, 0, nil
            for _, after in ipairs(track.recent) do
                if not before then
                    before = after
                elseif after.rolls >= before.rolls then
                    local elapsed = after.t - before.t
                    if elapsed > 0 and elapsed <= MAX_SAMPLE_GAP then
                        gain += after.rolls - before.rolls
                        seconds += elapsed
                    end
                    before = after
                end
            end
            return avg, seconds > 0 and gain * HOUR / seconds or nil, seconds > 0 and seconds or nil
        end

        local hourlySaved = readJson(HOURLY_STATE_FILE)
        local oldHourly = env.PS99ChristmasWebhookHourly
        if type(oldHourly) ~= "table" or oldHourly.boardId ~= BOARD then oldHourly = nil end
        local diskLastHour = type(hourlySaved) == "table" and validNumber(hourlySaved.lastHour)
            and hourlySaved.lastHour or nil
        local memoryLastHour = type(oldHourly) == "table" and validNumber(oldHourly.lastHour)
            and oldHourly.lastHour or nil
        local useMemoryHourly = type(oldHourly) == "table" and type(oldHourly.history) == "table"
            and (memoryLastHour or -1) >= (diskLastHour or -1)
        local selectedHourly = useMemoryHourly and oldHourly or hourlySaved
        local hourly = {
            boardId = BOARD,
            history = type(selectedHourly) == "table" and type(selectedHourly.history) == "table"
                and selectedHourly.history or {},
            lastHour = type(selectedHourly) == "table" and validNumber(selectedHourly.lastHour)
                and selectedHourly.lastHour or nil,
            initialUrl = type(oldHourly) == "table" and oldHourly.initialUrl or nil,
            initialHour = type(oldHourly) == "table" and oldHourly.initialHour or nil,
            startedHour = type(oldHourly) == "table" and validNumber(oldHourly.startedHour)
                and oldHourly.startedHour or math.floor(os.time() / HOUR),
        }
        env.PS99ChristmasWebhookHourly = hourly
        local function saveHourly(valid)
            local saved = writeJson(HOURLY_STATE_FILE, {
                version = 1, boardId = BOARD, history = hourly.history, lastHour = hourly.lastHour,
            }, valid)
            if not saved and valid() then
                Diagnostics.warn("Christmas webhook data", "Could not save hourly baseline", 30)
            end
            return saved
        end
        if useMemoryHourly and (memoryLastHour or -1) > (diskLastHour or -1) then
            saveHourly(function() return Hub.current() and not Hub.stopping end)
        end

        local LeaderboardCmds
        local function leaderboard()
            if LeaderboardCmds then return LeaderboardCmds end
            local module = Client:FindFirstChild("LeaderboardCmds")
            if not module then return nil end
            local ok, value = pc(require, module)
            if ok and type(value) == "table" then LeaderboardCmds = value end
            return LeaderboardCmds
        end
        local function myRowScore(rows)
            if type(rows) ~= "table" then return nil end
            for _, row in pairs(rows) do
                if type(row) == "table" and row.UserId == me.UserId and validNumber(row.Score) then
                    return row.Score
                end
            end
            return nil
        end
        local function ownData(boardId)
            local rolls
            local cmds = leaderboard()
            local boardOK, board
            if cmds then boardOK, board = pc(cmds.Get, boardId) end
            local own = boardOK and type(board) == "table" and board.LocalPlayer
            local score = type(own) == "table" and validNumber(own.Score) and own.Score or nil
            if boardOK and type(board) == "table" then
                -- Both personal channels can refresh before the global chunk.
                -- Cumulative boards must retain the higher personal observation.
                local localScore = myRowScore(board.Local)
                if validNumber(localScore) and (not validNumber(score) or localScore > score) then
                    score = localScore
                end
                score = score or myRowScore(board.Global)
            end
            rolls = score
            local globalRank = type(own) == "table" and validNumber(own.GlobalRank)
                and own.GlobalRank > 0 and own.GlobalRank or nil
            local estimate = type(own) == "table" and validNumber(own.EstimatedRank)
                and own.EstimatedRank > 0 and own.EstimatedRank or nil
            return rolls, score, globalRank, estimate
        end

        local firstPages, firstBusy = {}, {}
        local function fetchPage(boardId, page, size)
            local ok, success, response = pc(Network.Invoke, "Leaderboards: Request Chunk", boardId, page)
            if not ok or not success or type(response) ~= "table" or type(response.Chunk) ~= "table" then
                return nil
            end
            local chunk = response.Chunk
            size = size or #chunk
            if size < 1 then return nil end
            local rows = {}
            for position, row in ipairs(chunk) do
                if type(row) == "table" and validId(row.UserId) and validNumber(row.Score) then
                    rows[#rows + 1] = {
                        userId = row.UserId, score = row.Score,
                        rank = (page - 1) * size + position,
                    }
                end
            end
            return #rows > 0 and rows or nil, size, response.TotalChunks
        end
        local function getFirstPage(boardId, valid, requireFresh, notBefore)
            local t, firstPage = os.clock(), firstPages[boardId]
            if firstPage and t - firstPage.clock < 10
                and (not notBefore or firstPage.at >= notBefore) then
                return firstPage.rows, firstPage.size, firstPage.total, firstPage.at, true
            end
            if firstBusy[boardId] then
                local untilAt = t + 3
                while valid() and firstBusy[boardId] and os.clock() < untilAt do task.wait(0.1) end
                firstPage = firstPages[boardId]
                if firstPage and os.clock() - firstPage.clock < 10
                    and (not notBefore or firstPage.at >= notBefore) then
                    return firstPage.rows, firstPage.size, firstPage.total, firstPage.at, true
                end
                if firstBusy[boardId] then return nil end
            end
            if not valid() then return nil end
            firstBusy[boardId] = true
            local requestedAt = os.time()
            local rows, size, total = fetchPage(boardId, 1)
            firstBusy[boardId] = nil
            if rows and valid() then
                firstPage = { rows = rows, size = size, total = total, at = requestedAt, clock = os.clock() }
                firstPages[boardId] = firstPage
                boardTrack(boardId).boardSnapshot = {
                    rows = rows, pageSize = size, totalPages = total, t = firstPage.at,
                }
                return rows, size, total, firstPage.at, true
            end
            if requireFresh then return nil end
            local fallback = boardTrack(boardId).boardSnapshot
            if type(fallback) == "table" and type(fallback.rows) == "table" and #fallback.rows > 0 then
                return fallback.rows, fallback.pageSize, fallback.totalPages, fallback.t, false
            end
            return nil
        end
        local function findOwn(rows)
            for i, row in ipairs(rows or {}) do
                if row.userId == me.UserId then return i end
            end
        end
        local function namesFor(ids, t)
            local missing, keep, names = {}, {}, {}
            for _, id in ipairs(ids) do
                if validId(id) and names[id] == nil then
                    local key = tostring(id)
                    local cached = minute.names[key]
                    keep[key] = true
                    names[id] = cached and cached.name or ("UserId " .. key)
                    if cached then cached.usedAt = t end
                    if not cached or t - cached.at >= NAME_AGE then
                        missing[#missing + 1] = id
                    end
                end
            end
            trimNames(t, keep)
            if #missing > 0 then
                local ok, users = pcall(UserService.GetUserInfosByUserIdsAsync, UserService, missing)
                if ok and type(users) == "table" then
                    for _, user in ipairs(users) do
                        if type(user) == "table" and validId(user.Id) and names[user.Id] ~= nil
                            and validUsername(user.Username) then
                            names[user.Id] = user.Username
                            cacheName(tostring(user.Id), user.Username, t, keep)
                        end
                    end
                end
            end
            for id in pairs(names) do
                local cached = minute.names[tostring(id)]
                if cached then names[id] = cached.name end
            end
            return names
        end

        local function minuteBoard(boardId, localScore, globalRank, estimatedRank, t, valid, limit, notBefore)
            local comparisonScore = localScore
            local comparisonSource = validNumber(localScore) and "leaderboard" or nil
            local first, size, total, asOf, fresh = getFirstPage(boardId, valid, false, notBefore)
            if not first then
                return {}, nil, nil, globalRank or estimatedRank,
                    globalRank == nil and estimatedRank ~= nil, localScore, nil, false,
                    comparisonSource, false, false
            end
            size = validNumber(size) and size > 0 and size or #first
            local rows, page, ownIndex = first, 1, findOwn(first)
            local rowsFresh = fresh
            local hint = globalRank or estimatedRank
            if not ownIndex and validNumber(hint) and hint > size then
                local targetPage = math.ceil(hint / size)
                local found = fetchPage(boardId, targetPage, size)
                if found then
                    rows, page, ownIndex = found, targetPage, findOwn(found)
                    rowsFresh = true
                end
            end
            local rank = hint
            local estimated = globalRank == nil and estimatedRank ~= nil
            local ahead, behind, approximate
            local ownRow = ownIndex and rows[ownIndex]
            local ownRowLagging = ownRow ~= nil and validNumber(localScore) and ownRow.score < localScore
            if ownIndex and not ownRowLagging and (rowsFresh or not validNumber(localScore)) then
                local own = rows[ownIndex]
                rank, estimated, localScore = own.rank, false, own.score
                comparisonScore = own.score
                comparisonSource = rowsFresh and "leaderboard" or "leaderboard snapshot"
                approximate = not rowsFresh
                ahead, behind = rows[ownIndex - 1], rows[ownIndex + 1]
                if not ahead and page > 1 then
                    local prev = fetchPage(boardId, page - 1, size)
                    ahead = prev and prev[#prev] or nil
                end
                if not behind and validNumber(total) and page < total then
                    local nextRows = fetchPage(boardId, page + 1, size)
                    behind = nextRows and nextRows[1] or nil
                end
            elseif validNumber(comparisonScore) then
                for _, row in ipairs(rows) do
                    if row.userId == me.UserId then continue end
                    local difference = row.score - comparisonScore
                    if difference > 0 and (not ahead or row.score < ahead.score) then
                        ahead = row
                    elseif difference < 0 and (not behind or row.score > behind.score) then
                        behind = row
                    elseif difference == 0 and validNumber(hint) then
                        if row.rank < hint and (not ahead or row.rank > ahead.rank) then ahead = row end
                        if row.rank > hint and (not behind or row.rank < behind.rank) then behind = row end
                    end
                end
                if page == 1 and validNumber(hint) and hint > size + 1 and not behind then
                    ahead = nil
                end
                -- With a newer personal score these are comparisons against
                -- the sampled chunk, not the neighbors of its older own row.
                approximate = ownRowLagging or ahead ~= nil or behind ~= nil
            end

            local top, ids = {}, {}
            for i = 1, math.min(limit or 5, #first) do
                local row = first[i]
                top[#top + 1] = {
                    userId = row.userId, rank = row.rank, score = row.score,
                    olderOwnScore = row.userId == me.UserId and validNumber(localScore) and row.score < localScore,
                }
                ids[#ids + 1] = row.userId
            end
            if ahead then ids[#ids + 1] = ahead.userId end
            if behind then ids[#ids + 1] = behind.userId end
            local names = namesFor(ids, t)
            for _, row in ipairs(top) do row.name = names[row.userId] end
            local function rival(row, isAhead)
                return row and {
                    userId = row.userId, rank = row.rank, score = row.score,
                    name = names[row.userId],
                    gap = validNumber(comparisonScore) and math.max(0,
                        isAhead and row.score - comparisonScore or comparisonScore - row.score) or nil,
                } or nil
            end
            return top, rival(ahead, true), rival(behind, false), rank,
                estimated, localScore, validNumber(asOf) and math.max(0, t - asOf) or nil,
                approximate == true, comparisonSource, ownRowLagging, fresh == true
        end

        local function boardReport(definition, t, valid, limit, notBefore)
            local _, score, globalRank, estimatedRank = ownData(definition.id)
            local top, ahead, behind, rank, estimated, boardScore, age, approximate, source, ownRowLagging, topFresh =
                minuteBoard(definition.id, score, globalRank, estimatedRank, t, valid, limit, notBefore)
            return {
                t = t, leaderboardScore = boardScore, rank = rank, rankEstimated = estimated,
                top = top, ahead = ahead, behind = behind, boardAge = age, topFresh = topFresh,
                approximate = approximate, ownSource = source, ownRowLagging = ownRowLagging,
                sampleScore = source == "leaderboard" and boardScore or nil,
            }
        end
        local function hourlyScores(valid, notBefore)
            local records, available = {}, false
            for _, definition in ipairs(boards) do
                local rows = getFirstPage(definition.id, valid, true, notBefore)
                if not valid() then return nil end
                local report = boardReport(definition, os.time(), valid, 10, notBefore)
                if not valid() then return nil end
                report.scores = {}
                -- A missing global page must not discard a legitimate current
                -- personal broadcast. Saved top rows remain display-only.
                if report.topFresh then
                    for _, row in ipairs(rows or report.top) do report.scores[row.userId] = row.score end
                end
                if validNumber(report.sampleScore) then
                    report.scores[me.UserId] = report.sampleScore
                else
                    report.scores[me.UserId] = nil
                end
                if report.topFresh or validNumber(report.sampleScore) then
                    records[definition.key], available = report, true
                end
            end
            return available and records or nil
        end

        local function interval(seconds)
            if not validNumber(seconds) then return "—" end
            if seconds < 60 then return ("%ds"):format(seconds) end
            if seconds < 3600 then return ("%dm"):format(math.floor(seconds / 60)) end
            return ("%dh %dm"):format(math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
        end
        local function label(name, id)
            local text = tostring(name or ("UserId " .. tostring(id or "?"))):gsub("[`%c]", " ")
            return "`" .. text:sub(1, 24) .. "`"
        end
        local function rankText(rank)
            return validNumber(rank) and rank > 0 and ("#" .. comma(rank)) or "—"
        end
        local function relative(t)
            return validNumber(t) and t > 0 and ("<t:%d:R>"):format(t) or "—"
        end
        local function rivalText(row, above, rank, estimated)
            if not row then
                if above and rank == 1 and not estimated then return "↑  **Leading the board**" end
                return above and "↑  No higher sampled score" or "↓  No lower sampled score"
            end
            local gap = row.gap == 0 and "Tied" or ("**" .. comma(row.gap) .. "** "
                .. (above and "ahead" or "behind"))
            return (above and "↑  " or "↓  ") .. rankText(row.rank) .. "  "
                .. label(row.name, row.userId) .. "  ·  " .. gap
        end
        local function boardDescription(definition, r, t)
            local rank = rankText(r and r.rank)
            return label(me.Name, me.UserId) .. "  ·  **" .. rank .. "**"
                .. (r and r.rankEstimated and rank ~= "—" and " (est.)" or "")
                .. "  ·  " .. relative(t)
                .. "\n" .. definition.label .. "  ·  Leaderboard score  **"
                .. comma(r and r.leaderboardScore) .. "**"
                .. (r and r.ownSource == "leaderboard snapshot"
                    and ("\nSaved leaderboard snapshot · " .. interval(r.boardAge) .. " old") or "")
                .. (r and r.ownRowLagging
                    and "\nPersonal leaderboard score is ahead of the global snapshot; gaps are sampled" or "")
        end
        local function topText(top)
            local leaders = {}
            for _, row in ipairs(top or {}) do
                leaders[#leaders + 1] = "**" .. rankText(row.rank) .. "**  "
                    .. label(row.name, row.userId) .. "  ·  **" .. comma(row.score) .. "**"
                    .. (row.userId == me.UserId and (row.olderOwnScore
                        and "  ← you · older global score/rank" or "  ← you") or "")
            end
            return #leaders > 0 and table.concat(leaders, "\n") or "Leaderboard unavailable"
        end
        local function gapField(r)
            return {
                name = r.approximate and "🎯 Leaderboard gaps · sampled" or "🎯 Around you",
                value = validNumber(r.leaderboardScore)
                    and (rivalText(r.ahead, true, r.rank, r.rankEstimated) .. "\n"
                        .. rivalText(r.behind, false, r.rank, r.rankEstimated))
                    or "Waiting for your personal leaderboard score", inline = false,
            }
        end
        local function minutePayload(reports, t)
            local embeds = {}
            for _, definition in ipairs(boards) do
                local r = reports[definition.key]
                local delta = validNumber(r.deltaPoints)
                    and ((r.deltaPoints > 0 and "+" or "") .. comma(r.deltaPoints)
                        .. " leaderboard points in " .. interval(r.deltaSeconds))
                    or "Collecting the next leaderboard score sample"
                local topName = validNumber(r.boardAge) and r.boardAge > 90
                    and ("🏆 Top 5 · " .. interval(r.boardAge) .. " old") or "🏆 Top 5"
                embeds[#embeds + 1] = {
                    color = 0x32D6A0, title = "🟢 Alive  ·  " .. definition.title,
                    description = boardDescription(definition, r, t),
                    timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ", t),
                    fields = {
                        { name = "📈 Leaderboard points per hour", inline = false,
                            value = "**" .. comma(r.currentPerHour) .. " points/h** now  ·  **"
                                .. comma(r.avgPerHour) .. " points/h** sampled avg\n" .. delta
                                .. "  ·  Window " .. interval(r.currentWindow) },
                        gapField(r),
                        { name = topName, value = topText(r.top), inline = false },
                        { name = "Session", value = comma(minute.sampleCount) .. " samples  ·  Started "
                            .. relative(minute.firstAt), inline = false },
                    },
                }
            end
            return { allowed_mentions = { parse = {} }, embeds = embeds }
        end
        local function hourlyRecord(records, key)
            if type(records) ~= "table" then return nil end
            if type(records[key]) == "table" then return records[key] end
            -- Old Rolls-only history has no timed baseline; retain its scores
            -- for display without inventing an elapsed hour or a smashed score.
            if key == "rolls" and type(records.scores) == "table" then return records end
            return nil
        end
        local function timedScore(record, id)
            if type(record) ~= "table" then return nil end
            local samples = record.rateSamples
            local sample = type(samples) == "table" and (samples[id] or samples[tostring(id)])
            if type(sample) == "table" and validNumber(sample.score) and validNumber(sample.t) then
                return sample
            end
            local score = type(record.scores) == "table" and (record.scores[id] or record.scores[tostring(id)])
            if validNumber(score) and validNumber(record.t) then return { score = score, t = record.t } end
            return nil
        end
        local function hourlyBaselines(records, baseline)
            for _, definition in ipairs(boards) do
                local r = hourlyRecord(records, definition.key)
                local before = hourlyRecord(baseline, definition.key)
                if not r then continue end
                r.rateSamples = {}
                for id, score in pairs(r.scores) do
                    local prior = timedScore(before, id)
                    -- Preserve the accepted cumulative baseline if a chunk lags.
                    -- The report still displays the newly observed score.
                    r.rateSamples[tostring(id)] = prior and score < prior.score and prior
                        or { score = score, t = r.t }
                end
            end
        end
        local function hourlyPayload(records, baseline, initial, t)
            local embeds = {}
            for _, definition in ipairs(boards) do
                local r = hourlyRecord(records, definition.key)
                local before = hourlyRecord(baseline, definition.key)
                if not r then
                    embeds[#embeds + 1] = {
                        color = 0x32D6A0, title = "❄️ " .. definition.title .. " · Hourly",
                        description = definition.label .. " · Leaderboard unavailable",
                        timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ", t),
                    }
                    continue
                end
                local function change(id, score)
                    local prior = timedScore(before, id)
                    local old = prior and prior.score
                    local elapsed = prior and r.t - prior.t
                    if initial or not validNumber(old) or not validNumber(elapsed) or elapsed <= 0 then
                        return "collecting a timed leaderboard baseline"
                    end
                    if score < old then return "score decreased; waiting for cumulative score to recover" end
                    local delta = score - old
                    return "+" .. comma(delta) .. " in " .. interval(elapsed)
                        .. "  ·  **" .. comma(delta * HOUR / elapsed) .. " points/h**"
                end
                local ownPace = validNumber(r.sampleScore)
                    and change(me.UserId, r.sampleScore) or "Waiting for your current personal leaderboard score"
                local lines = {}
                for _, row in ipairs(r.top) do
                    lines[#lines + 1] = "**" .. rankText(row.rank) .. "**  "
                        .. label(row.name, row.userId) .. "  ·  **" .. comma(row.score) .. "**"
                        .. (row.userId == me.UserId and (row.olderOwnScore
                            and "  ← you · older global score/rank" or "  ← you") or "")
                        .. "\n" .. (row.olderOwnScore and "Personal pace shown above; global snapshot is older"
                            or not r.topFresh and "Saved leaderboard snapshot; rate unavailable"
                            or change(row.userId, row.score))
                end
                -- Split top rows so the full ten fit Discord's 1,024-character field limit.
                local first, second = {}, {}
                for i, line in ipairs(lines) do
                    local target = i <= 5 and first or second
                    target[#target + 1] = line
                end
                local topName = "🏆 Top 10"
                if not r.topFresh then
                    topName ..= #r.top > 0 and (" · saved snapshot · " .. interval(r.boardAge) .. " old")
                        or " · unavailable"
                end
                local fields = {
                    { name = initial and "📈 Leaderboard points per hour · initial"
                        or "📈 Leaderboard points per hour", value = ownPace, inline = false },
                    gapField(r),
                    { name = topName .. " · 1–5", value = #first > 0 and table.concat(first, "\n")
                        or "Leaderboard unavailable", inline = false },
                }
                if #second > 0 then
                    fields[#fields + 1] = { name = topName .. " · 6–10",
                        value = table.concat(second, "\n"), inline = false }
                end
                embeds[#embeds + 1] = {
                    color = 0x32D6A0, title = "❄️ " .. definition.title .. " · Hourly",
                    description = boardDescription(definition, r, t), fields = fields,
                    timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ", t),
                }
            end
            return { allowed_mentions = { parse = {} }, embeds = embeds }
        end

        local requestFn = request or http_request or (syn and syn.request)
            or (http and http.request)
        local sending, backoffByUrl = false, {}
        local function waitUrl(url)
            if url:find("[?&]wait=") then
                return (url:gsub("([?&])wait=[^&]*", "%1wait=true", 1))
            end
            return url .. (url:find("?", 1, true) and "&wait=true" or "?wait=true")
        end
        local function retryAfter(response)
            if type(response.Headers) == "table" then
                for name, value in pairs(response.Headers) do
                    if type(name) == "string" and name:lower() == "retry-after" then
                        local seconds = tonumber(value)
                        if seconds and seconds > 0 then return seconds end
                    end
                end
            end
            if type(response.Body) == "string" then
                local ok, value = pcall(HttpService.JSONDecode, HttpService, response.Body)
                local seconds = ok and type(value) == "table" and tonumber(value.retry_after)
                if seconds and seconds > 0 then return seconds end
            end
            return MINUTE
        end
        local function post(url, payload, valid)
            if type(requestFn) ~= "function" then return false, 60, "HTTP unavailable" end
            local delay = (backoffByUrl[url] or 0) - os.clock()
            if delay > 0 then return false, delay, "Rate limited" end
            if sending then return false, 2, "Waiting to send" end
            local encoded, body = pcall(HttpService.JSONEncode, HttpService, payload)
            if not encoded or not valid() then return false, 30, "Message unavailable" end
            sending = true
            local ok, response = pcall(requestFn, {
                Url = waitUrl(url), Method = "POST",
                Headers = { ["Content-Type"] = "application/json" },
                Body = body,
            })
            sending = false
            if not valid() then return false, 30, "Stopped" end
            if not ok or type(response) ~= "table" then
                return false, 60, "Request failed"
            end
            local code = tonumber(response.StatusCode or response.Status)
            if (code and code >= 200 and code < 300) or (not code and response.Success == true) then
                return true
            end
            if code == 429 then
                local pause = retryAfter(response)
                backoffByUrl[url] = os.clock() + pause
                return false, pause, "Rate limited"
            end
            return false, 60, "HTTP " .. tostring(code or "unknown")
        end

        local function reporterValid(mode, url)
            return Hub.current() and not Hub.stopping and not Hub.restoring
                and Hub.ready
                and cfg[mode == "minute" and "webhookMinute" or "webhookHourly"] == true
                and cfg[mode == "minute" and "webhookMinuteUrl" or "webhookHourlyUrl"] == url
        end

        function Webhook.minuteStep()
            if cfg.webhookMinute ~= true then
                status("minute", "Off")
                minuteNextAt = 0
                return 30
            end
            local url = cfg.webhookMinuteUrl
            if not validUrl(url) then status("minute", "Set webhook URL") return 30 end
            if os.clock() < minuteNextAt then return minuteNextAt - os.clock() end
            local function valid() return reporterValid("minute", url) end
            local t = os.time()
            replayHistory(t)
            local reports = {}
            for _, definition in ipairs(boards) do
                local report = boardReport(definition, t, valid)
                if not valid() then return 30 end
                local last = boardTrack(definition.id).lastRollSample
                if validNumber(report.sampleScore) and type(last) == "table"
                    and validNumber(last.t) and validNumber(last.rolls) then
                    local elapsed = t - last.t
                    if report.sampleScore < last.rolls then
                        report.sampleScore = nil
                    elseif elapsed > 0 and elapsed <= MAX_SAMPLE_GAP then
                        report.deltaPoints, report.deltaSeconds = report.sampleScore - last.rolls, elapsed
                    end
                end
                reports[definition.key] = report
            end
            local rolls, smash = reports.rolls, reports.smashed
            local sample = {
                seq = minute.sampleCount + 1, t = t,
                boardRolls = rolls.sampleScore, leaderboardScore = rolls.leaderboardScore,
                rank = rolls.rank, rankEstimated = rolls.rankEstimated,
                top = rolls.top, ahead = rolls.ahead, behind = rolls.behind,
                gapsApproximate = rolls.approximate, gapSource = rolls.ownSource,
                boardSmashed = smash.sampleScore,
                smashed = {
                    leaderboardScore = smash.leaderboardScore,
                    rank = smash.rank, rankEstimated = smash.rankEstimated,
                    top = smash.top, ahead = smash.ahead, behind = smash.behind,
                    gapsApproximate = smash.approximate, gapSource = smash.ownSource,
                },
            }
            local key = utcDay(t)
            if not applySample(sample, key) then
                pruneRecent(t, minute)
                pruneRecent(t, smashed)
            end
            local daySaved = saveSample(sample, key, valid)
            trimNames(t)
            local stateSaved = daySaved and writeJson(MINUTE_STATE_FILE, minute, valid)
            if valid() and not stateSaved then
                Diagnostics.warn("Christmas webhook data", "Could not save minute history", 30)
            end
            if not valid() then return 30 end
            for _, definition in ipairs(boards) do
                local report = reports[definition.key]
                report.avgPerHour, report.currentPerHour, report.currentWindow = rates(boardTrack(definition.id))
                if not validNumber(report.sampleScore) then
                    report.currentPerHour, report.currentWindow = nil, nil
                end
            end
            local payload = minutePayload(reports, t)
            local sent, retry, problem = post(url, payload, valid)
            if sent then
                status("minute", "Sent " .. os.date("!%H:%M UTC", os.time())
                    .. (stateSaved and "" or " · save failed"))
                minuteNextAt = os.clock() + MINUTE
            else
                status("minute", problem or "Send failed")
                -- A busy webhook can delay delivery, but must not create extra samples.
                minuteNextAt = os.clock() + math.max(MINUTE, retry or 0)
            end
            return math.max(0.2, minuteNextAt - os.clock())
        end

        local function secondsToBoundary()
            return math.max(1, (math.floor(os.time() / HOUR) + 1) * HOUR - os.time())
        end
        local pendingHour, pendingScores
        function Webhook.hourlyStep()
            if cfg.webhookHourly ~= true then
                status("hourly", "Off")
                return 30
            end
            local url = cfg.webhookHourlyUrl
            if not validUrl(url) then status("hourly", "Set webhook URL") return 30 end
            local function valid() return reporterValid("hourly", url) end
            local hour = math.floor(os.time() / HOUR)

            if hourly.initialUrl ~= url then
                local scores = hourlyScores(valid)
                if not valid() then return 30 end
                if not scores then status("hourly", "Waiting for scores") return 15 end
                hourlyBaselines(scores, hourly.history[tostring(hour)] or hourly.history[tostring(hour - 1)])
                local sent, retry, problem = post(url,
                    hourlyPayload(scores, nil, true, os.time()), valid)
                if not sent then status("hourly", problem or "Send failed") return retry or 30 end
                hourly.initialUrl, hourly.initialHour = url, hour
                -- The initial report is a real timestamped baseline too.
                hourly.history[tostring(hour)] = scores
                saveHourly(valid)
                status("hourly", "Initial sent " .. os.date("!%H:%M UTC", os.time()))
                return secondsToBoundary()
            end

            if hour <= (hourly.lastHour or -1) or hour <= hourly.startedHour
                or hour <= (hourly.initialHour or -1) then
                return secondsToBoundary()
            end
            if not pendingScores or pendingHour ~= hour then
                -- The UTC hourly sample must be fetched at or after this boundary.
                local scores = hourlyScores(valid, hour * HOUR)
                if not valid() then return 30 end
                if not scores then status("hourly", "Waiting for fresh scores") return 15 end
                hourlyBaselines(scores, hourly.history[tostring(hour - 1)])
                pendingHour, pendingScores = hour, scores
                hourly.history[tostring(hour)] = pendingScores
                for key in pairs(hourly.history) do
                    if tonumber(key) and tonumber(key) < hour - 2 then hourly.history[key] = nil end
                end
                saveHourly(valid)
            end
            local before = hourly.history[tostring(hour - 1)]
            local payload = hourlyPayload(pendingScores, before, false, os.time())
            local sent, retry, problem = post(url, payload, valid)
            if not sent then status("hourly", problem or "Send failed") return retry or 30 end
            hourly.lastHour = hour
            pendingHour, pendingScores = nil, nil
            saveHourly(valid)
            status("hourly", "Sent " .. os.date("!%H:%M UTC", os.time()))
            return secondsToBoundary()
        end

        function Webhook.changed(mode)
            if mode == "minute" or mode == "webhookMinute" or mode == "webhookMinuteUrl" then
                if cfg.webhookMinute then stopStandalone("minute") end
                minuteNextAt = 0
                Clock.wake("webhookMinute")
            elseif mode == "hourly" or mode == "webhookHourly" or mode == "webhookHourlyUrl" then
                if cfg.webhookHourly then stopStandalone("hourly") end
                hourly.initialUrl = nil
                hourly.initialHour = nil
                pendingHour, pendingScores = nil, nil
                Clock.wake("webhookHourly")
            else
                minuteNextAt = 0
                Clock.wake("webhookMinute")
                Clock.wake("webhookHourly")
            end
            Clock.wake("display")
        end
    end

    local function say(s)
        if status.action == s then return end
        status.action = s
        Clock.wake("display")
    end

    Trace.site = Diagnostics.line

    function Trace.record(operation, text, caller)
        local first = text:match("[^\r\n]+") or "Unknown error"
        local line = first:match(":(%d+):") or first:match("%f[%a][Ll]ine (%d+)")
        if not line and text ~= first and not first:find("caller L", 1, true) then
            line = text:match(":(%d+)[%s:]") or text:match("[Ll]ine (%d+)")
        end
        caller = first:match("caller L(%d+)") or caller
        local where = line and ("L" .. line) or (caller and ("caller L" .. caller) or "line unavailable")
        Diagnostics.warn("Christmas " .. operation, where .. " | " .. first, 15)
    end

    local function note(s, key, operation, caller)
        local text = tostring(s)
        local reason = (text:match("[^\r\n]+") or text):lower()
        if key and cfg[key] ~= nil then
            if reason:find("non-robloxscript", 1, true) or reason:find("lacking capability", 1, true) then
                hold(key, 60, "Module access denied")
            elseif reason:find("too far", 1, true) then
                hold(key, key == "craftPotions" and 1 or 5, "Move closer to the machine")
            elseif reason:find("too fast", 1, true) or reason:find("rate limit", 1, true)
                or reason:find("slow down", 1, true) then
                hold(key, 30, "Rate limited")
                if key == "stationClaim" or key == "stationFill" then
                    hold("stationClaim", 30, "Rate limited")
                    hold("stationFill", 30, "Rate limited")
                end
            elseif reason:find("already hatching", 1, true) or reason:find("transaction already in progress", 1, true) then
                hold(key, 3, "Waiting for current action")
            end
        end
        Trace.record(operation or key or "event", text, caller or Trace.site(2))
    end

    -- Optional reads can fail independently without losing their source line.
    function Trace.read(operation, fn, ...)
        local ok, value, second, third = xp(fn, traceProblem, ...)
        if not ok then note(value, nil, operation, Trace.site(2)) end
        return ok, value, second, third
    end

    local function resultOf(key, operation, ok, value, reason, extra, caller)
        if not ok then
            note(value, key, operation, caller or Trace.site(2))
            return false, value, nil, false
        end
        if value == false or (value == nil and type(reason) == "string" and reason ~= "") then
            note(reason or "Request declined", key, operation, caller or Trace.site(2))
        end
        return value, reason, extra, true
    end

    local function running()
        return Hub.current() and not Hub.stopping
    end

    local function controlsActive()
        local epoch = Clock.tokens[coroutine.running()]
        return (not epoch or epoch == Clock.epoch) and running() and Hub.ready and not Hub.restoring and cfg.enabled ~= false
            and not cfg.paused
    end

    local function active()
        return Mod.Event ~= nil and controlsActive()
    end

    local function inEvent()
        local i = Inst.Get()
        return Mod.Event ~= nil and i ~= nil and i.instanceID == Mod.Event.INSTANCE
    end

    local function num(key)
        return tonumber(cfg[key]) or DEFAULTS[key] or 0
    end

    local function invoke(key, verb, ...)
        if not active() or not on(key) then return false end
        local i = Inst.Get()
        if not i or i.instanceID ~= Mod.Event.INSTANCE then return false end
        local ok, value, reason, extra = xp(i.InvokeCustom, traceProblem, i, verb, ...)
        local caller
        if not ok or not value then caller = Trace.site(2) end
        return resultOf(key, verb, ok, value, reason, extra, caller)
    end

    local function net(key, remote, ...)
        if not active() or not on(key) or not inEvent() then return false end
        local ok, value, reason, extra = xp(Network.Invoke, traceProblem, remote, ...)
        local caller
        if not ok or not value then caller = Trace.site(2) end
        return resultOf(key, remote, ok, value, reason, extra, caller)
    end

    local function hrp()
        local c = P.Character
        return c and c:FindFirstChild("HumanoidRootPart")
    end

    local function tp(pos)
        local p = hrp()
        if not (p and pos) then return false end
        return Motion.set(p, CFrame.new(pos + Vector3.new(0, 4, 0)))
    end

    local function partOf(model)
        return model and (model.PrimaryPart or model:FindFirstChildWhichIsA("BasePart", true))
    end

    local function machinePos(name)
        local i = Inst.Get()
        local part = partOf(i and i.model.INTERACT.Machines:FindFirstChild(name))
        return part and part.Position
    end

    local function stationPos(z, fill)
        local i = Inst.Get()
        if not i or not i.model then return end
        local pad = Mod.World.CollectPad(i.model, z)
        if pad and not fill then return pad.Position, pad end
        local manage = Mod.World.ManagePiece(i.model, z)
        if not manage then return nil, pad end
        if not pad then return manage.Position end
        -- The machine's primary part can be the automatic loot pad. Stand
        -- on the management side, beyond the pad's 2.5-stud trigger margin.
        local offset = pad.CFrame:PointToObjectSpace(manage.Position)
        local side = (offset.X < 0 and -1 or 1) * (pad.Size.X / 2 + 5)
        return pad.CFrame:PointToWorldSpace(Vector3.new(side, pad.Size.Y / 2, 0)), pad
    end

    local function zonePos(n)
        local i = Inst.Get()
        local ground = i and i.model and i.model:FindFirstChild("ZONE_GROUND")
        local g = ground and ground:FindFirstChild(tostring(n))
        if not g and i and i.model and Mod.World and type(Mod.World.Ground) == "function" then
            local ok, part = Trace.read("Zone ground", Mod.World.Ground, i.model, n)
            if ok then g = part end
        end
        return g and (g.Position + Vector3.new(0, 5, 0))
    end

    local function enterZone(z)
        local pos = zonePos(z)
        local p = hrp()
        if not (p and pos) then return false end
        local params = RaycastParams.new()
        params.FilterType = Enum.RaycastFilterType.Exclude
        params.FilterDescendantsInstances = { P.Character }
        local hit = workspace:Raycast(Vector3.new(pos.X, pos.Y + 200, pos.Z), Vector3.new(0, -400, 0), params)
        local land = hit and hit.Position or (pos + Vector3.new(0, 20, 0))
        if not Motion.set(p, CFrame.new(land + Vector3.new(0, 5, 0))) then return false end
        say("zone " .. z)
        return true
    end

    -- The server only lets you leave a zone when you stand at its portal ("Walk up to the portal first!").
    -- Find the portal part nearest to the player, preferring one that is named for the hub.
    local portalCache = {}
    local function portalSpot()
        local z = tonumber(P:GetAttribute("ChristmasRngZone")) or 0
        local cached = portalCache[z]
        if cached and cached.Parent then return cached end
        local i = Inst.Get()
        local root = i and i.model
        local p = hrp()
        if not (root and p) then return nil end
        local best, bestScore
        for _, d in ipairs(root:GetDescendants()) do
            local low = d.Name:lower()
            if low:find("portal", 1, true) then
                local part = d:IsA("BasePart") and d or (d:IsA("Model") and partOf(d)) or nil
                if part then
                    local dist = (part.Position - p.Position).Magnitude
                    local score = dist - (low:find("hub", 1, true) and 100000 or 0)
                    if not bestScore or score < bestScore then best, bestScore = part, score end
                end
            end
        end
        if best then portalCache[z] = best end
        return best
    end

    local function leaveZone()
        if not Motion.allowed() then return end
        for attempt = 1, 3 do
            if tonumber(P:GetAttribute("ChristmasRngZone")) == 1 then return true end
            local portal = portalSpot()
            if portal then
                say("Walking to the portal")
                tp(portal.Position)
                if not Motion.wait(0.3) then return false end
            elseif attempt == 1 then
                note("No portal found in the event area", "errands", "Hub portal")
            end
            local sent = invoke("errands", "ChristmasRng_Hub")
            if sent ~= false then
                for _ = 1, 8 do
                    if tonumber(P:GetAttribute("ChristmasRngZone")) == 1 then return true end
                    if not Motion.wait(0.15) then return false end
                end
            end
            portalCache[tonumber(P:GetAttribute("ChristmasRngZone")) or 0] = nil
        end
        return tonumber(P:GetAttribute("ChristmasRngZone")) == 1
    end

    local function bestZone()
        if not (Mod.InstanceZones and Mod.Event.ZONES) then
            return tonumber(P:GetAttribute("ChristmasRngZone")) or 1
        end
        local z = 1
        for i = 2, #Mod.Event.ZONES do
            if Mod.InstanceZones.IsUnlocked(i) then z = i end
        end
        return z
    end

    local function nextZone()
        if not Mod.Event.ZONES then return end
        for i = 2, #Mod.Event.ZONES do
            if not Mod.InstanceZones.IsUnlocked(i) then return i end
        end
    end

    local function coins()
        if not Mod.Event or not Mod.Event.COIN then return end
        return tonumber(CurrencyCmds.Get(Mod.Event.COIN))
    end

    local function countOf(id)
        if not (Mod.Inventory and Mod.MiscItem) then return nil end
        local containerOK, c = Trace.read("Item inventory", Mod.Inventory.Container)
        if not containerOK or not c then return nil end
        local countOK, n = Trace.read("Item count", function() return c:CountAny(Mod.MiscItem(id)) end)
        if not countOK then return nil end
        n = tonumber(n)
        if not n or n ~= n or n < 0 or n == math.huge then return nil end
        return n
    end

    local function diceOwned(data, id)
        local inventory = type(data.Inventory) == "table" and data.Inventory.Misc
        if type(inventory) ~= "table" then return nil end
        local total = 0
        for _, item in pairs(inventory) do
            if type(item) == "table" and item.id == id then
                local amount = tonumber(item._am or 1)
                if not amount or amount ~= amount or amount < 0 or amount == math.huge then return nil end
                total += amount
            end
        end
        return total
    end

    local income = { last = nil, t = 0, rate = 0 }

    function income.reset()
        income.last, income.t, income.rate, income.currency = nil, 0, 0, nil
    end

    local function sampleIncome(c)
        local t = now()
        local currency = Mod.Event and Mod.Event.COIN
        if not income.last or income.currency ~= currency or t - income.t > 60 then
            income.last, income.t, income.rate, income.currency = c, t, 0, currency
            return
        end
        local dt = t - income.t
        if dt < 1 then return end
        local d = c - income.last
        if d >= 0 then
            local r = d / dt
            income.rate = income.rate == 0 and r or (income.rate * 0.8 + r * 0.2)
        end
        income.last, income.t = c, t
    end

    local Lock = { owner = nil, chestPending = false }

    function Lock.take(name)
        if Lock.owner or (Hub.rollSpeedZone and name ~= "chest") then return false end
        Lock.owner = name
        return true
    end

    function Lock.drop(name)
        if Lock.owner == name then Lock.owner = nil end
    end

    function Lock.yield(name)
        if Hub.rollSpeedZone and name ~= "chest" then return true end
        if name == "room" or name == "stationFill" then return Lock.megaPending and on("chest") end
        return name ~= "chest" and Lock.chestPending and on("chest")
    end

    -- Home = the exact spot a trip (errands, chest) started from. Trips never go back to a zone, only to this spot.
    local Home = {}
    function Home.mark()
        if Home.cf then return end
        local p = hrp()
        if p then Home.cf = p.CFrame end
    end
    function Home.back()
        local cf = Home.cf
        if not cf or not Motion.allowed() then return false end
        Home.cf = nil
        local p = hrp()
        if p then return Motion.set(p, cf) end
        return false
    end

    local function stationActive()
        return on("stationClaim") or on("stationFill")
    end

    local Peppermint = { kind = "loading" }

    function Peppermint.refresh(force)
        local t = now()
        if not force and Peppermint.sampled and t - Peppermint.sampled < 1 then return Peppermint end
        Peppermint.sampled = t
        Peppermint.kind, Peppermint.ends, Peppermint.nextAt = "loading", nil, nil
        local weather, zones = Mod.Weather, Mod.Event and Mod.Event.ZONES
        if not weather or type(zones) ~= "table" then return Peppermint end
        local zone
        for z = 2, #zones do
            if zones[z].Perk == "RollFaster" then zone = z break end
        end
        if not zone then Peppermint.kind = "unavailable" return Peppermint end
        Peppermint.zone = zone
        local enabledOK, enabled = Trace.read("Peppermint weather enabled", weather.Enabled)
        if not enabledOK or type(enabled) ~= "boolean" then
            Peppermint.kind = "unknown"
            return Peppermint
        end
        if not enabled then Peppermint.kind = "disabled" return Peppermint end
        local serverTime = workspace:GetServerTimeNow()
        local activeOK, live, ends = Trace.read("Peppermint active weather", weather.Active, zone, serverTime)
        if not activeOK then Peppermint.kind = "unknown" return Peppermint end
        if live ~= nil and (type(live) ~= "string" or not validNumber(ends) or ends <= serverTime) then
            Peppermint.kind = "unknown"
            return Peppermint
        end
        if live then
            Peppermint.kind, Peppermint.ends = "active", ends
        end
        if type(weather.NextIn) == "function" then
            local nextOK, seconds = Trace.read("Peppermint next weather", weather.NextIn, zone, serverTime)
            if nextOK and validNumber(seconds) and seconds >= 0 then
                Peppermint.nextAt = serverTime + seconds
            end
        end
        -- NextIn may report the current turn for its first three seconds.
        if Peppermint.ends and Peppermint.nextAt and Peppermint.nextAt <= Peppermint.ends then
            Peppermint.nextAt = nil
            if type(weather.NextTurn) == "function" then
                local nextOK, nextTurn = Trace.read("Peppermint following turn", weather.NextTurn, zone, serverTime)
                if nextOK and validNumber(nextTurn) and nextTurn > Peppermint.ends then
                    Peppermint.nextAt = nextTurn
                end
            end
        end
        if Peppermint.kind ~= "active" then
            Peppermint.kind = Peppermint.nextAt and "scheduled" or "unknown"
        end
        return Peppermint
    end

    local function peppermintClock(seconds)
        local rounded = math.max(0, math.ceil(seconds))
        return ("%d:%02d"):format(math.floor(rounded / 60), rounded % 60)
    end

    function Peppermint.text()
        local kind = Peppermint.kind
        if kind == "loading" then return "Peppermint  |  Loading weather" end
        if kind == "disabled" then return "Peppermint  |  Weather disabled" end
        if kind == "unavailable" then return "Peppermint  |  Zone unavailable" end
        local serverTime = workspace:GetServerTimeNow()
        local nextTime = Peppermint.nextAt and peppermintClock(Peppermint.nextAt - serverTime)
        if kind == "active" then
            return "Peppermint  |  Active " .. peppermintClock(Peppermint.ends - serverTime)
                .. " left  ·  Next in " .. (nextTime or "unknown")
        end
        return "Peppermint  |  Next buff in " .. (nextTime or "unknown")
    end

    -- Only an unlocked zone with active RollFaster weather can own travel.
    local Buff = { nextMove = 0, watched = {} }
    local perkNames = {
        RollFaster = "Roll speed", GoldRainbow = "Golden/rainbow",
        Shiny = "Shiny", MoreCoins = "Coins",
    }

    function Buff.current()
        local z = tonumber(P:GetAttribute("ChristmasRngZone"))
        if not z and Mod.Zones and type(Mod.Zones.ZoneAt) == "function" then
            local ok, value = Trace.read("Current zone", Mod.Zones.ZoneAt, P)
            if ok then z = tonumber(value) end
        end
        return z
    end

    function Buff.choose(zones, current, serverTime)
        local target, expires
        for z = 2, #zones do
            if zones[z].Perk == "RollFaster" and Mod.InstanceZones.IsUnlocked(z) then
                local live, ends = Mod.Weather.Active(z, serverTime)
                if live and validNumber(ends) and ends > serverTime then
                    if current == z then return z, ends end
                    if not expires or ends > expires then target, expires = z, ends end
                end
            end
        end
        return target, expires
    end

    function Buff.clear()
        Hub.rollSpeedZone = nil
        Buff.sampled, Buff.expires, Buff.character = nil, nil, nil
        Buff.origin, Buff.tracking, Buff.nextMove = nil, nil, 0
    end

    -- Weather can start while a machine visit is waiting for a response.
    -- Keep the pre-visit position instead of adopting the machine as home.
    function Buff.keepOrigin(root, origin)
        if not origin or not root or root ~= hrp() or Buff.character ~= P.Character
            or not Hub.rollSpeedZone or not inEvent() then return false end
        Buff.origin = Buff.origin or Home.cf or origin
        Clock.wake("travel")
        return true
    end

    function Buff.update()
        if not on("followBuff") or not inEvent() then return end
        local clock = workspace:GetServerTimeNow()
        local target, expires = Buff.choose(Mod.Event.ZONES, Buff.current(), clock)
        if Buff.character ~= P.Character then Buff.clear() end
        Buff.character, Buff.sampled, Buff.expires = P.Character, now(), expires
        if Hub.rollSpeedZone ~= target then
            Hub.rollSpeedZone, Buff.nextMove = target, 0
            Farm.focusChest = nil
            if target and QuestBot and QuestBot.foreground then QuestBot.cancel("Roll speed weather") end
            Clock.wake("travel")
            Clock.wake("display")
            if not target then
                Clock.wake("merchant")
                Clock.wake("craft")
                Clock.wake("craftPotions")
            end
        end
    end

    function Buff.destination()
        if not on("followBuff") then
            Hub.rollSpeedZone, Buff.sampled, Buff.expires = nil, nil, nil
            return
        end
        if Buff.character ~= P.Character or not Buff.sampled or now() - Buff.sampled >= 1
            or (Buff.expires and Buff.expires <= workspace:GetServerTimeNow()) then
            Buff.update()
        end
        return Hub.rollSpeedZone
    end

    -- Weather.ForPlayer uses ZoneAt. The replicated zone attribute can
    -- still describe the previous location for a moment after moving.
    function Buff.inside(z, point)
        if Mod.Zones and type(Mod.Zones.ZoneAt) == "function" then
            local ok, found = pcall(Mod.Zones.ZoneAt, P, point)
            if ok and type(found) == "number" then return found == z end
        end
        local playerCheck = point == nil
        if playerCheck then
            local root = hrp()
            point = root and root.Position
        end
        local instance = Inst.Get()
        if point and instance and Mod.World and type(Mod.World.Inside) == "function" then
            local ok, inside = pcall(Mod.World.Inside, instance.model, z, point)
            if ok and type(inside) == "boolean" then return inside end
        end
        return playerCheck and Buff.current() == z
    end

    function Buff.watch()
        local weather, event = Mod.Weather, Mod.Event
        if not weather or not event or type(weather.AttributeName) ~= "function" then return end
        for z, zone in ipairs(event.ZONES) do
            if zone.Perk == "RollFaster" and not Buff.watched[z] then
                local attribute = weather.AttributeName(z)
                Clock.listen("Roll speed weather", workspace:GetAttributeChangedSignal(attribute), function()
                    Peppermint.sampled = nil
                    Clock.wake("peppermint")
                    if not requested("followBuff") then return end
                    Buff.sampled = nil
                    Clock.wake("weather")
                    Clock.wake("travel")
                end)
                Buff.watched[z] = true
            end
        end
    end

    local Station = { zone = 2, nextAt = 0, pending = {}, fillAfter = {}, claimAfter = {} }

    -- The best owned damage-ladder entry sets the baseline for every Huge.
    -- Read the live rank because the panel caches BestDamage for two seconds.
    function Station.baseline()
        local damage = Mod.StationDamage
        local ladder = damage.Ladder()
        if type(ladder) ~= "table" or #ladder == 0 then return end
        local rank = damage.FirstOwnedRank(P)
        if rank ~= nil and not ladder[rank] then return end
        -- Without an owned ladder pet only Huges are eligible.
        local best = 0
        if rank then best = damage.DamageAtRank(rank) end
        local minimum = damage.DamageAtRank(#ladder)
        local share = Mod.Stations.HUGE_STATION_SHARE
        if not validNumber(best) or (rank and best <= 0) or not validNumber(minimum) or minimum < 0
            or not validNumber(share) or share <= 0 then return end
        return { rank = rank, best = best, minimum = minimum, huge = math.max(1, minimum, best * share) }
    end

    -- The station record and inventory can arrive in either order. Check
    -- both inventory views before another station or Sell reuses a stack.
    function Station.settled(batch)
        if not next(Station.pending) then return true end
        local inventory = Hub.inventory("Pet")
        local done = true
        for uid in pairs(batch or Station.pending) do
            local after = Station.pending[uid]
            if after then
                local data = inventory[uid]
                local amount = data and tonumber(data._am or 1) or 0
                local ok, item = pcall(Mod.PetItem.Get, Mod.PetItem, uid)
                if ok and amount <= after and (not item or item:GetAmount() <= after) then
                    Station.pending[uid] = nil
                else
                    done = false
                end
            end
        end
        return done
    end

    function Station.send(debits, key, action, ...)
        for uid, after in pairs(debits) do Station.pending[uid] = after end
        local accepted, reason, _, delivered = invoke(key, action, ...)
        -- A lost reply leaves the debit uncertain. A rejection can be retried.
        if delivered ~= false and (accepted == false or (accepted == nil and type(reason) == "string")) then
            for uid in pairs(debits) do Station.pending[uid] = nil end
        end
        return accepted, reason
    end

    local function sellablePet(uid, data)
        if Station.pending[uid] or (Station.swap and uid == Station.swap.uid)
            or type(data) ~= "table" or data._lk == true then return end
        local ok, item = Trace.read("Pet inventory", Mod.PetItem.Get, Mod.PetItem, uid)
        if not ok or not item or item:IsLocked() or Mod.Merch.Refusal(item) then return end
        local amount = item:GetAmount()
        if amount > 0 and amount == tonumber(data._am or 1) and (Mod.Merch.Price(item) or 0) > 0 then return item end
    end

    local function sellList()
        local inv = Hub.inventory("Pet")
        local dmg = Mod.Stations.BestDamage(P)
        local z = math.max(2, bestZone())
        local list = {}
        for uid, data in pairs(inv) do
            local item = sellablePet(uid, data)
            if item then
                local okF, str = Trace.read("Merchant pet value", Mod.Stations.PetFactor, data, z, dmg)
                list[#list + 1] = { uid = uid, item = item, str = okF and tonumber(str) or 0 }
            end
        end
        table.sort(list, function(a, b)
            if a.str ~= b.str then return a.str > b.str end
            return tostring(a.uid) < tostring(b.uid)
        end)
        return list
    end

    local function sellRun()
        local baseline = Station.baseline()
        if not baseline or not baseline.rank then return end
        Station.settled()
        local list = sellList()
        local keep = math.max(0, num("keepTop"))
        local map, total, debits = {}, 0, {}
        for _, e in ipairs(list) do
            local amt = e.item:GetAmount()
            local held = math.min(amt, keep)
            keep -= held
            local rank = Mod.StationDamage.RankOf(e.item)
            if rank == baseline.rank then held = math.max(held, 1) end
            amt -= held
            if amt > 0 then
                map[e.uid] = amt
                total += amt
                if rank == baseline.rank then debits[e.uid] = held end
            end
        end
        if total > 0 then
            local ok = Station.send(debits, "sell", "ChristmasRng_SellPets", map)
            say(ok and "sold pets" or "sell failed")
        end
    end

    local function sellDue()
        Station.settled()
        local baseline = Station.baseline()
        if not baseline or not baseline.rank then return false end
        local need = math.max(1, num("minSell"))
        local keep = math.max(0, num("keepTop"))
        local count, copies, spare = 0, 0, false
        for uid, data in pairs(Hub.inventory("Pet")) do
            local item = sellablePet(uid, data)
            if item then
                local amount = item:GetAmount()
                count += 1
                copies += amount
                spare = spare or amount > 1 or Mod.StationDamage.RankOf(item) ~= baseline.rank
                if count >= need and copies > keep and spare then return true end
            end
        end
        return false
    end

    local DICE = {
        {
            id = "Mega Lucky Dice II V3", name = "Mega Lucky Dice II",
            numberKey = "Mega2", useKey = "useDiceMegaII", craftKey = "craftDiceMegaII", mode = "roll", bellName = "Mega II", order = 2,
            buffs = { "Mega Lucky Dice II V3", "Mega Lucky Dice II" },
        },
        {
            id = "Mega Lucky Dice V3", name = "Mega Lucky Dice",
            numberKey = "Mega1", useKey = "useDiceMega", craftKey = "craftDiceMega", mode = "roll", bellName = "Mega I", order = 1,
            buffs = { "Mega Lucky Dice V3", "Mega Lucky Dice" },
        },
        {
            id = "Lucky Dice III V3", name = "Lucky Dice III",
            numberKey = "LD3", useKey = "useDiceLuckyIII", craftKey = "craftDiceLuckyIII", mode = "time",
            buffs = { "Lucky Dice III V3", "Lucky Dice III" },
        },
        {
            id = "Lucky Dice II V3", name = "Lucky Dice II",
            numberKey = "LD2", useKey = "useDiceLuckyII", craftKey = "craftDiceLuckyII", mode = "time",
            buffs = { "Lucky Dice II V3", "Lucky Dice II" },
        },
        {
            id = "Lucky Dice V3", name = "Lucky Dice",
            numberKey = "LD1", useKey = "useDiceLucky", craftKey = "craftDiceLucky", mode = "time",
            buffs = { "Lucky Dice V3", "Lucky Dice" },
        },
        {
            -- The dice table calls this slot Fire; its item ID comes from LuckyDice.Numbers.IDS.Fire.
            id = "Fire Dice V3", name = "Icey Dice",
            numberKey = "Fire", useKey = "useDiceIcey", craftKey = "craftDiceIcey", mode = "time",
            buffs = { "Fire Dice V3", "Fire Dice", "Icey Dice" },
        },
    }
    local Dice = { next = 0, pending = nil, message = "Waiting for dice", useCursor = 0, craftCursor = 0 }
    local ICEY_INDEX = 6
    local ICEY_DIE = DICE[ICEY_INDEX]
    local MEGA_DICE = { DICE[1], DICE[2] }
    local registerDiscoveredDie
    local diceCatalog = "Dice catalog  |  Loading game data"

    local function normalizedBuffName(value)
        if type(value) ~= "string" then return end
        return value:lower():gsub("[^%w]", "")
    end

    local diceAliases = {}
    local function addDiceAlias(alias, die)
        local name = normalizedBuffName(alias)
        if not name then return end
        diceAliases[name] = die
        diceAliases["christmasrng" .. name] = die
        diceAliases["rng" .. name] = die
    end

    for _, die in ipairs(DICE) do
        for _, alias in ipairs(die.buffs) do addDiceAlias(alias, die) end
    end

    local function dieUseLabel(die)
        if die.numberKey == "Fire" then return "Smart auto use Icey Dice" end
        local label = (die.mode == "roll" and "Use on Gold Bell: " or "Auto use ") .. die.name
        return die.discovered and "Detected: " .. label or label
    end

    local function dieCraftLabel(die)
        local label = "Craft " .. die.name
        return die.discovered and "Detected: " .. label or label
    end

    local function updateDiceIds(lucky)
        local ids = lucky.Numbers.IDS
        local known, keysById = {}, {}
        for key, id in pairs(ids) do
            if type(key) == "string" and type(id) == "string" and id ~= "" then
                keysById[id] = key
            end
        end
        for _, die in ipairs(DICE) do
            local id = die.numberKey and ids[die.numberKey]
            if type(id) == "string" and id ~= "" and not die.discovered then
                die.id = id
                addDiceAlias(id, die)
            end
            known[die.id] = true
        end

        local info = type(lucky.ItemInfo) == "table" and lucky.ItemInfo or {}
        for _, die in ipairs(DICE) do
            local group = die.mode == "roll" and info.Mega or info.Standard
            local entry = type(group) == "table" and group[die.id]
            if type(entry) == "table" then
                die.order = tonumber(entry.Order) or die.order
                die.power = tonumber(entry.Power) or die.power
            end
        end
        local craftable = {}
        if type(lucky.CRAFTABLE) == "table" then
            for _, id in pairs(lucky.CRAFTABLE) do
                if type(id) == "string" then craftable[id] = true end
            end
        end
        local additions = {}
        for _, category in ipairs({ "Standard", "Mega" }) do
            local group = type(info[category]) == "table" and info[category] or {}
            for id, metadata in pairs(group) do
                if type(id) == "string" and id ~= "" and type(metadata) == "table"
                    and not known[id] then
                    local directory = type(Directory) == "table" and rawget(Directory, "MiscItems")
                    local item = type(directory) == "table" and rawget(directory, id)
                    local displayName = type(item) == "table" and item.DisplayName
                    local buffs = { id, id:gsub(" V%d+$", "") }
                    if type(displayName) == "string" then buffs[#buffs + 1] = displayName end
                    if keysById[id] then buffs[#buffs + 1] = keysById[id] end
                    local die = {
                        id = id, name = id, numberKey = keysById[id],
                        useKey = "useDice:" .. id, craftKey = "craftDice:" .. id,
                        mode = category == "Mega" and "roll" or "time",
                        order = tonumber(metadata.Order) or 0,
                        power = tonumber(metadata.Power) or 0,
                        craftable = craftable[id] == true,
                        discovered = true,
                        buffs = buffs,
                    }
                    additions[#additions + 1] = die
                    known[id] = true
                end
            end
        end
        table.sort(additions, function(a, b)
            if a.mode ~= b.mode then return a.mode == "roll" end
            if a.order ~= b.order then return a.order > b.order end
            return a.id < b.id
        end)
        for _, die in ipairs(additions) do
            local savedUI = type(settings.UI) == "table" and settings.UI or {}
            local savedUse = savedUI["Christmas/" .. dieUseLabel(die)]
            local savedCraft = savedUI["Christmas/" .. dieCraftLabel(die)]
            if type(savedUse) == "boolean" then
                cfg[die.useKey] = savedUse
            else
                cfg[die.useKey] = cfg[die.useKey] == true
            end
            if type(savedCraft) == "boolean" then
                cfg[die.craftKey] = savedCraft
            else
                cfg[die.craftKey] = cfg[die.craftKey] == true
            end
            DICE[#DICE + 1] = die
            if die.mode == "roll" then MEGA_DICE[#MEGA_DICE + 1] = die end
            for _, alias in ipairs(die.buffs) do addDiceAlias(alias, die) end
            if registerDiscoveredDie then
                local ok, problem = pcall(registerDiscoveredDie, die)
                if not ok then note(problem, "dice", "Dice controls") end
            end
        end
        table.sort(MEGA_DICE, function(a, b)
            local mega = type(info.Mega) == "table" and info.Mega or {}
            local aOrder = type(mega[a.id]) == "table" and tonumber(mega[a.id].Order) or a.order or 0
            local bOrder = type(mega[b.id]) == "table" and tonumber(mega[b.id].Order) or b.order or 0
            if aOrder ~= bOrder then return aOrder > bOrder end
            return a.id < b.id
        end)
        local unsupported, unseen = {}, {}
        for category, group in pairs(info) do
            if category ~= "Standard" and category ~= "Mega" and type(group) == "table" then
                for id in pairs(group) do
                    if type(id) == "string" and not known[id] then unseen[id] = true end
                end
            end
        end
        for key, id in pairs(ids) do
            if type(id) == "string" and not known[id]
                and (id:lower():find("dice", 1, true)
                    or type(key) == "string" and key:lower():find("dice", 1, true)) then
                unseen[id] = true
            end
        end
        for id in pairs(unseen) do unsupported[#unsupported + 1] = id end
        table.sort(unsupported)
        diceCatalog = "Dice catalog  |  " .. #DICE .. " supported"
            .. (#unsupported > 0 and ("  |  Unclassified: " .. table.concat(unsupported, ", ", 1, math.min(2, #unsupported))
                .. (#unsupported > 2 and "…" or "")) or "")
        Clock.wake("display")
        Clock.wake("dice")
        Clock.wake("craft")
        Clock.wake("roll")
        if Dice.refresh then Dice.refresh() end
        if Dice.refreshReserves then Dice.refreshReserves() end
    end

    -- LuckyDice_Updated owns remaining charges in the released update. Do not
    -- infer Giga's lifetime from roll presses or the legacy single Mega slot.
    function Dice.refresh()
        if not Mod.LuckyDice or not Mod.Dice or type(Mod.Dice.GetAmountForMegaIndex) ~= "function" then return end
        local slots, ready, current = {}, true, nil
        for _, die in ipairs(MEGA_DICE) do
            local ok, amount = pc(Mod.Dice.GetAmountForMegaIndex, die.order)
            if not ok or not validNumber(amount) or amount < 0 then
                ready = false
                break
            end
            if amount > 0 then
                local slot = { Item = die.id, Order = die.order, Amount = amount, Power = die.power or 1 }
                slots[die.id] = slot
                if not current then current = slot end
            end
        end
        if ready then
            Dice.megaSlots, Dice.megaReady, Dice.activeMega = slots, true, current
        end
        Clock.wake("dice")
        Clock.wake("display")
    end

    function Dice.amount(die)
        local slot = Dice.megaSlots and Dice.megaSlots[die.id]
        return slot and slot.Amount or 0
    end

    function Dice.refreshReserves()
        Dice.reserveItems, Dice.reserveCoins, Dice.gigaId = {}, 0, nil
        local lucky = Mod.LuckyDice
        local ids = lucky and lucky.Numbers.IDS
        local id = ids and ids.Giga
        if not id then return end
        for _, die in ipairs(DICE) do
            if die.id == id and cfg[die.craftKey] then Dice.gigaId = id break end
        end
        local count = math.clamp(math.floor(tonumber(cfg.gigaReserveCount) or 1), 0, 100)
        if not Dice.gigaId or count == 0 or type(lucky.Recipes) ~= "table" then return end
        local ok, items, coinCost = pc(function()
            local reserved, price = {}, 0
            for _, ingredient in ipairs(lucky.Recipes[id] or {}) do
                local ingredientId, amount = ingredient:GetId(), ingredient:GetAmount() * count
                if ingredientId == (Mod.Event and Mod.Event.COIN or "ChristmasRngCoins") then
                    price += amount
                else
                    reserved[ingredientId] = (reserved[ingredientId] or 0) + amount
                end
            end
            return reserved, price
        end)
        if ok then Dice.reserveItems, Dice.reserveCoins = items, coinCost end
    end

    function Dice.spendable(die, owned)
        return math.max(0, (owned or 0) - (Dice.reserveItems and Dice.reserveItems[die.id] or 0))
    end

    function Dice.craftAmount(die, amount)
        if die.id == Dice.gigaId or not Dice.reserveItems or (Dice.reserveCoins or 0) == 0 then return amount end
        local ok, adjusted = pc(function()
            local data = Save.Get()
            for _, ingredient in ipairs(Mod.LuckyDice.Recipes[die.id] or {}) do
                local id, needed = ingredient:GetId(), ingredient:GetAmount()
                local reserve = Dice.reserveItems[id]
                local available
                if id == Mod.Event.COIN then
                    available = math.max(0, (coins() or 0) - Dice.reserveCoins)
                elseif reserve then
                    local owned = diceOwned(data, id)
                    available = owned and math.max(0, owned - reserve) or 0
                end
                if available and needed > 0 then amount = math.min(amount, math.floor(available / needed)) end
            end
            return amount
        end)
        return ok and adjusted or 0
    end

    local function diceBuffs(data)
        local states = {}
        for key, entry in pairs(data.Buffs) do
            local die = diceAliases[normalizedBuffName(key)]
            if not die and type(entry) == "table" then
                die = diceAliases[normalizedBuffName(entry.id or entry.Id or entry.name or entry.Name or entry.DisplayName)]
            end
            if die then
                local state = states[die.id]
                if not state then
                    state = {}
                    states[die.id] = state
                end
                local remaining
                if type(entry) == "table" then
                    remaining = tonumber(entry.remaining or entry.Remaining)
                elseif type(entry) == "number" then
                    remaining = entry
                end
                if remaining and (remaining ~= remaining or math.abs(remaining) == math.huge) then
                    remaining = nil
                end
                if not remaining or remaining > 0 then
                    if not state.active or (remaining and (not state.left or remaining > state.left)) then
                        state.left = remaining
                    end
                    state.active = true
                end
            end
        end
        return states
    end

    local function diceTableOpen()
        local id = Mod.World and Mod.World.MACHINE.DiceTable or "ChristmasRngDiceTable"
        return Mod.Tabs and Mod.Tabs.IsOpen(id) == true
    end

    function Dice.iceyAllowed()
        if not hrp() then return false, "Waiting for Icey Dice weather check" end
        local forecast = Peppermint.refresh(true)
        if forecast.kind == "disabled" then return true end
        if forecast.kind == "active" then
            return false, "Saving Icey Dice during Peppermint weather"
        end
        if forecast.nextAt then
            local untilNext = forecast.nextAt - workspace:GetServerTimeNow()
            if untilNext > 64 then return true end
            return false, "Saving Icey Dice · Peppermint in " .. peppermintClock(untilNext)
        end
        return false, "Waiting for Peppermint forecast"
    end

    function Dice.iceyNeedsRefresh(effect)
        return effect and validNumber(effect.deadline) and effect.deadline - now() <= 5
    end

    local function consumeDie(die)
        local remote = die.numberKey == "Fire" and "ZY_Process"
            or die.mode == "roll" and "HZ_Batch" or "WV_Submit"
        local ok, value, reason
        if die.numberKey == "Fire" then
            ok, value, reason = xp(Network.Invoke, traceProblem, remote, 1)
        else
            ok, value, reason = xp(Network.Invoke, traceProblem, remote, die.id, 1)
        end
        local result, message = resultOf("dice", die.name .. " use", ok, value, reason)
        local accepted = ok and result ~= false and not (result == nil and type(message) == "string" and message ~= "")
        return accepted, ok and result == false
    end

    local function sendDie(die)
        if Dice.using then return nil end
        Dice.using = true
        local ok, accepted, declined = xpcall(consumeDie, traceProblem, die)
        Dice.using = false
        if not ok then note(accepted, "dice", die.name .. " use") return false end
        return accepted, declined
    end

    local NativeRoll = { message = "Checking", retryAt = 0 }

    function NativeRoll.step()
        if not cfg.keepNativeRoll then NativeRoll.message = "Off" return 2 end
        if not controlsActive() then NativeRoll.message = "Paused" return 1 end

        local current = Inst.Get()
        local eggId = Mod.Event and Mod.Event.EGG or "ChristmasRng"
        local definition = Mod.EggDirectory and rawget(Mod.EggDirectory, eggId)
        local inRng = current and definition and (current.instanceID == definition.InstanceId
            or table.find(definition.AlsoInstances or {}, current.instanceID) ~= nil)
        if not inRng then
            NativeRoll.message = "Waiting for RNG instance"
            return 2
        end
        if not (Mod.Egg and Mod.EggFrontend and Mod.Signal) then
            NativeRoll.message = "Waiting for game Auto Roll"
            return 2
        end

        local powerOK, power = pc(Mod.Egg.GetPower, definition, "AutoRoll")
        if not powerOK then
            NativeRoll.message = "Checking Auto Roll upgrade"
            return 5
        end
        if (tonumber(power) or 0) <= 0 then
            NativeRoll.message = "Auto Roll upgrade locked"
            return 10
        end

        local frontendOn = Mod.EggFrontend.AutoRolling == true
        local saveOK, save = pc(Save.Get)
        local latched = saveOK and type(save) == "table" and save.RngAutoRolling
        if type(latched) ~= "boolean" then
            local attributeOK, attribute = pc(P.GetAttribute, P, "RngAutoRolling")
            if attributeOK then latched = attribute end
        end
        if frontendOn and latched ~= false then
            NativeRoll.message = latched == true and "On" or "On · save pending"
            return 1
        end
        if now() < NativeRoll.retryAt then
            NativeRoll.message = frontendOn and "On · waiting for latch" or "Restarting"
            return 1
        end
        NativeRoll.retryAt = now() + 5

        if not frontendOn then
            -- The game's own UI listener starts its native roll loop and sends GQ_Latch.
            local fired, problem = pc(Mod.Signal.Fire, "Migration_InitAutoRoll")
            NativeRoll.message = fired and "Starting" or "Start failed"
            if not fired then note(problem, nil, "Built-in Auto Roll") end
        else
            -- The loop is still running, but its saved server latch was cleared.
            local fired, problem = pc(Network.Fire, "GQ_Latch")
            NativeRoll.message = fired and "On · restoring latch" or "Latch failed"
            if not fired then note(problem, nil, "Built-in Auto Roll latch") end
        end
        return 1
    end

    local Roll = { inflight = 0, generation = 0, idle = {}, active = {} }
    -- Keep normal one-per-frame dispatch unchanged. A stalled server can leave
    -- every Invoke waiting forever; cap only that exceptional backlog so it
    -- cannot exhaust the client before replies resume.
    local MAX_ROLL_BACKLOG = 256

    -- Grand is displayed as Gold. The save signal and the roll job share a
    -- single attempt per bell, keyed by the next boundary in BellRolls.
    local GoldBell = { refreshAt = 0 }

    function GoldBell.enabled()
        for _, die in ipairs(MEGA_DICE) do
            if cfg[die.useKey] == true then return true end
        end
        return false
    end

    function GoldBell.reset()
        GoldBell.refreshAt = 0
        GoldBell.latestPress = nil
        GoldBell.observedTotal, GoldBell.observedPress = nil, nil
        GoldBell.priorTotal, GoldBell.priorPress = nil, nil
        GoldBell.message, GoldBell.messageUntil = nil, nil
        -- Keep the current attempt through pauses and character changes.
    end

    function GoldBell.report(message)
        if GoldBell.message == message and now() < GoldBell.messageUntil then return end
        GoldBell.message, GoldBell.messageUntil = message, now() + 6
        Clock.wake("display")
    end

    local function megaSlot(event)
        if Dice.megaReady then return Dice.activeMega end
        local mega = event and type(event.Mega) == "table" and event.Mega
        local power = mega and tonumber(mega.Power)
        if power and power > 0 and power < math.huge then return mega end
        return nil
    end

    local function megaTier(slot)
        if slot then
            for _, die in ipairs(MEGA_DICE) do
                if slot.Item == die.id then return die.bellName or die.name end
            end
        end
        return nil
    end

    local function lastGold(target, outcome)
        GoldBell.lastTarget = target
        GoldBell.lastOutcome = "Last Gold " .. tostring(target) .. " | " .. outcome
        Clock.wake("display")
    end

    -- Only the last crossing is kept. Never attribute a post-roll slot to
    -- the preceding roll, or call a multi-press update an extra pet.
    local function observeGoldBell(data, event, total, presses)
        local previous, target = GoldBell.observedTotal, GoldBell.nextTarget
        if previous == total and GoldBell.observedInterval == GoldBell.interval then
            -- The Mega slot can replicate separately. Stop attributing it to
            -- this window as soon as either counter advances again.
            local bell = GoldBell.current
            if bell and bell.checkLate == total and not bell.declined then
                if presses ~= GoldBell.observedPress then
                    bell.checkLate = nil
                elseif megaTier(megaSlot(event)) == bell.die then
                    bell.checkLate = nil
                    lastGold(bell.target, bell.die .. " first seen after Gold")
                end
            end
            return
        end
        if previous and target and total >= target and GoldBell.observedInterval == GoldBell.interval then
            local bell = GoldBell.current
            if bell and bell.target ~= target then bell = nil end
            local delta, left = total - previous, target - previous
            local steps = presses and GoldBell.observedPress and presses - GoldBell.observedPress
            local batch, maximum = GoldBell.observedBatch, GoldBell.observedMax
            local single = delta >= batch and delta <= maximum
                and (steps == 1 or (not steps and delta < batch * 2))
            local outcome
            if total >= target + GoldBell.interval then
                target = total - total % GoldBell.interval
                outcome = "Multiple bells in one update"
            elseif single and maximum > batch and left == maximum and delta == maximum then
                outcome = "Extra pet triggered Gold"
            elseif bell and bell.die and not bell.declined and single and megaTier(megaSlot(event)) == bell.die then
                outcome = bell.die .. ((bell.armed or bell.lateTier) and " still active after Gold" or " first seen after Gold")
            elseif bell and bell.armed then
                outcome = bell.armed .. (single and not megaSlot(event) and " armed, then cleared" or " armed before Gold")
            elseif bell and bell.die then
                -- A stack change is visible even if a short buff was missed.
                -- It cannot establish which roll received the multiplier.
                local after = diceOwned(data, bell.item)
                if single and presses and not bell.declined and not bell.lateTier and not megaSlot(event) then
                    bell.checkLate = total
                end
                if bell.declined then
                    outcome = bell.die .. " declined"
                elseif bell.lateTier then
                    outcome = bell.lateTier .. " seen after roll request"
                elseif after and after == bell.before - 1 then
                    outcome = bell.die .. " stock -1, timing unknown"
                else
                    outcome = bell.die .. " requested, unconfirmed"
                end
            elseif bell and bell.reason then
                outcome = bell.reason
            elseif left > batch then
                outcome = "Counter jumped past Gold"
            else
                outcome = "No confirmed Mega"
            end
            lastGold(target, outcome)
        end
        GoldBell.priorTotal, GoldBell.priorPress = previous, GoldBell.observedPress
        GoldBell.observedTotal, GoldBell.observedPress = total, presses
        GoldBell.observedInterval = GoldBell.interval
        GoldBell.observedBatch, GoldBell.observedMax = GoldBell.batch, GoldBell.maximum
    end

    -- A roll result can precede the save. Only an explicit Grand in the
    -- result or its pet rows can close a bell, never a predicted pet count.
    local function rangGold(row)
        return type(row) == "table" and type(row.Bells) == "table" and table.find(row.Bells, "Grand") ~= nil
    end

    local function hasGoldRow(rows)
        if type(rows) ~= "table" then return false end
        for _, row in ipairs(rows) do
            if rangGold(row) then return true end
        end
        return false
    end

    function GoldBell.result(result)
        local target, total = GoldBell.nextTarget, GoldBell.observedTotal
        if type(result) ~= "table" or not total or not target or target == GoldBell.rang then return end
        -- Ignore results received after the counter has moved to the next interval.
        if target - total > (Roll.inflight + 1) * GoldBell.maximum then return end
        if rangGold(result) or hasGoldRow(result.Results) or hasGoldRow(result.Extra) then
            GoldBell.rang = target
        end
    end

    function GoldBell.onEgg(egg, result)
        if not cfg.roll or not GoldBell.enabled() then return end
        if type(egg) == "table" then egg = egg._id end
        if egg == "ChristmasRng" then GoldBell.result(result) end
    end

    -- A successful reply can precede its save update. Count accepted presses
    -- since the last settled snapshot, including any that crossed in a burst.
    -- Never use the estimate to predict a bell, only to reject a stale save.
    function GoldBell.settled(presses, total)
        if Roll.inflight > 0 then return false end
        if GoldBell.minimum then
            if total < GoldBell.minimum then return false end
            if GoldBell.presses then
                if not presses or presses < GoldBell.presses then return false end
            elseif total <= GoldBell.maximumSeen - GoldBell.maximum then
                -- Without a press counter, an extra pet could hide a missing press.
                return false
            end
        end
        GoldBell.minimum, GoldBell.maximumSeen, GoldBell.presses = total, total, presses
        return true
    end

    function GoldBell.rollFinished(ok, accepted, reason, extra)
        if ok and accepted == true then
            if type(reason) == "table" then GoldBell.result(reason) end
            if type(extra) == "table" then GoldBell.result(extra) end
            -- the save has to show at least this much before it is trusted near a Gold
            if not GoldBell.minimum and GoldBell.total then
                GoldBell.minimum, GoldBell.maximumSeen = GoldBell.total, GoldBell.total
            end
            if GoldBell.minimum then
                GoldBell.minimum += GoldBell.batch
                GoldBell.maximumSeen += GoldBell.maximum
                if GoldBell.presses then GoldBell.presses += 1 end
            end
        end
    end

    local function goldBellRead()
        GoldBell.left = nil
        if not Mod.Bells or not Mod.BellTree then return end
        local t = now()
        if t >= GoldBell.refreshAt then
            local read, state = pc(Mod.Bells.State, P)
            local grand = read and type(state) == "table" and state.Grand
            local interval = type(grand) == "table" and tonumber(grand.Interval)
            local countOK, count = pc(Mod.BellTree.RollCount, P)
            local extraOK, extra = pc(Mod.BellTree.Power, P, "ExtraRollChance")
            if not interval or interval < 1 or interval % 1 ~= 0
                or not countOK or type(count) ~= "number" or count < 1 or count % 1 ~= 0
                or not extraOK then return end
            extra = tonumber(extra) or 0
            -- A possible bonus pet is not a guaranteed Gold roll.
            GoldBell.batch = count + (extra >= 100 and 1 or 0)
            GoldBell.maximum = count + (extra > 0 and 1 or 0)
            GoldBell.interval, GoldBell.refreshAt = interval, t + 2
        end

        local ok, data = pc(Save.Get)
        local event = ok and type(data) == "table" and data.ChristmasRng
        if type(event) ~= "table" then return end
        local total = tonumber(event.BellRolls)
        if not total then
            local gotTotal, value = pc(Mod.Bells.Total, P)
            total = gotTotal and tonumber(value)
            -- Older saves reconstruct a position that can wrap to zero.
            if total and GoldBell.legacyTotal and total < GoldBell.legacyTotal then
                GoldBell.current, GoldBell.minimum = nil, nil
                GoldBell.observedTotal, GoldBell.observedPress = nil, nil
                GoldBell.rang = nil
            end
            GoldBell.legacyTotal = total
        else
            GoldBell.legacyTotal = nil
        end
        if not total or total < 0 or total % 1 ~= 0 then return end
        local left = GoldBell.interval - total % GoldBell.interval
        -- Rolls and BellRolls may replicate separately. Use the latest press
        -- count for dispatch even when the pet count has not moved again.
        local presses = tonumber(event.Rolls)
        if presses and (presses < 0 or presses % 1 ~= 0) then presses = nil end
        GoldBell.latestPress = presses
        observeGoldBell(data, event, total, presses)
        local settled = GoldBell.settled(presses, total)
        GoldBell.nextTarget = total + left
        GoldBell.left, GoldBell.isSettled, GoldBell.total = left, settled, total
        if left > GoldBell.batch then return end
        return data, event, total + left, settled
    end

    local function bellFor(target)
        local bell = GoldBell.current
        if not bell or bell.target ~= target then
            bell = { target = target }
            GoldBell.current = bell
        end
        return bell
    end

    -- Highest Mega order first. Returns once the die shows up in the save (or the server accepted it).
    function GoldBell.arm(bell, epoch, generation)
        -- Catalog loading can reorder tiers while this task waits for a server reply.
        for _, die in ipairs(table.clone(MEGA_DICE)) do
            local read, data = pc(Save.Get)
            if not read or type(data) ~= "table" then break end
            local slot = megaSlot(data.ChristmasRng)
            if slot then
                bell.armed = megaTier(slot) or "Mega"
                GoldBell.report("Gold Bell | " .. bell.armed .. " armed")
                return
            end
            local before = cfg[die.useKey] and diceOwned(data, die.id)
            if before and Dice.spendable(die, before) > 0 then
                bell.die, bell.item, bell.before = die.bellName or die.name, die.id, before
                bell.declined = nil
                Dice.megaRevision = (Dice.megaRevision or 0) + 1
                for _ = 1, 3 do
                    if epoch ~= Clock.epoch or generation ~= Roll.generation or Hub.sledPriority() or not cfg[die.useKey]
                        or not active() or not cfg.roll or not inEvent() or GoldBell.current ~= bell
                        or GoldBell.nextTarget ~= bell.target or Roll.inflight > 0 then
                        bell.reason = "Skipped uncertain Gold"
                        return
                    end
                    GoldBell.report("Gold Bell | using " .. bell.die)
                    local accepted = sendDie(die)
                    local untilAt = now() + (accepted and 1.2 or 0.4)
                    repeat
                        local ok, fresh = pc(Save.Get)
                        if ok and type(fresh) == "table" then
                            local armed = megaSlot(fresh.ChristmasRng)
                            local stock = diceOwned(fresh, die.id)
                            -- either sign means the die is in: never send a second one
                            if armed or (stock and stock < before) then
                                bell.armed = megaTier(armed) or bell.die
                                GoldBell.report("Gold Bell | " .. bell.armed .. " armed")
                                return
                            end
                        end
                        task.wait(0.05)
                    until now() >= untilAt
                    if accepted then return end
                    if not cfg[die.useKey] or not active() then return end
                    task.wait(0.2)
                end
                bell.declined = true
                GoldBell.report("Gold Bell | " .. bell.die .. " declined")
            end
        end
        if not bell.die then bell.reason = "No selected Mega in stock" end
    end

    -- Observe save changes without holding up the frame dispatcher.
    function GoldBell.automatic()
        local data, _, target, settled = goldBellRead()
        if not data or not settled or Roll.inflight > 0 then return end
        local bell = bellFor(target)
        if bell.handled or GoldBell.rang == target or Dice.using or Dice.crafting then return end
        bell.handled = true
        task.spawn(GoldBell.arm, bell, Clock.epoch, Roll.generation)
    end

    function GoldBell.watch()
        if Hub.sledPriority() or not cfg.roll or not GoldBell.enabled() or not active() or not inEvent() then return end
        local ok, problem = pcall(GoldBell.automatic)
        if not ok then note(problem, "dice", "Gold Bell") end
    end

    local function submitDiceCraft(die, index, amount)
        if not active() or not on("craft") or not inEvent() or not Motion.allowed() then return end
        local machine = Mod.World.MACHINE.DiceTable
        local posOK, pos = false, nil
        if machine then posOK, pos = Trace.read("Dice table position", machinePos, machine) end
        if not posOK or not pos then status.diceCraft = "Waiting for dice table" return end
        if Lock.yield("craft") then status.diceCraft = "Waiting for chest" return end
        if not Lock.take("craft") then status.diceCraft = "Waiting for travel" return end
        local root = hrp()
        local origin = root and root.CFrame
        local ok, err = xpcall(function()
            if not root then status.diceCraft = "Waiting for character" return end
            if (root.Position - pos).Magnitude > 12 then
                status.diceCraft = "Moving to dice table"
                if not tp(pos) or not Motion.wait(1.5) then
                    status.diceCraft = "Waiting for dice table"
                    return
                end
            end
            local current = hrp()
            if not current or (current.Position - pos).Magnitude > 15 or not active()
                or not on("craft") or not inEvent() or not Motion.allowed() then
                status.diceCraft = "Waiting for dice table"
                return
            end
            -- A Gold Bell can use a Mega during the trip. Only lock the
            -- inventory for the final quantity check and the craft itself.
            if Dice.using then
                status.diceCraft = "Waiting for dice use"
                Clock.wake("craft")
                return
            end
            Dice.crafting = true
            local read, available = Trace.read("Dice quantity", Mod.Dice.ComputeMaxCraftable, die.id)
            available = read and tonumber(available)
            if not available or available < 1 or available ~= available or available == math.huge then
                status.diceCraft = "Dice stock changed"
                Clock.wake("craft")
                return
            end
            Dice.refreshReserves()
            amount = Dice.craftAmount(die, math.min(amount, math.floor(available)))
            if amount < 1 then status.diceCraft = "Saving ingredients for Giga Dice" return end
            Dice.craftCursor = index
            status.diceCraft = "Crafting " .. die.name .. " x" .. amount
            local result, reason = resultOf("craft", "Dice craft",
                xp(Mod.Dice.Craft, traceProblem, die.id, amount))
            if result then
                status.diceCraft = "Crafted " .. die.name .. " x" .. amount
                say("crafted " .. die.name)
            elseif result == false or (type(reason) == "string" and reason ~= "") then
                status.diceCraft = "Craft rejected | " .. die.name
            else
                status.diceCraft = "Craft unconfirmed | " .. die.name
            end
        end, traceProblem)
        Dice.crafting = false
        if origin and root.Parent == P.Character and not (Hub.rollSpeedZone and Buff.keepOrigin(root, origin)) then
            local restored, moved = pcall(Motion.set, root, origin)
            if (not restored or not moved) and not Motion.owner then
                pcall(function() root.CFrame = origin end)
            end
        end
        Lock.drop("craft")
        if not ok then
            note(err, "craft", "Dice craft")
            status.diceCraft = "Craft failed | " .. die.name
        end
    end

    local function diceCraft()
        Dice.refreshReserves()
        local selected, readFailed, missingRecipe, hasRecipe = false, false, nil, false
        local recipes = Mod.LuckyDice.Recipes
        local limit = Mod.LuckyDice.MAX_AMOUNT
        if type(recipes) ~= "table" or type(limit) ~= "number" or limit < 1 or limit ~= limit
            or limit == math.huge then
            status.diceCraft = "Waiting for dice recipes or craft limit"
            return
        end
        limit = math.floor(limit)
        local megaLimit = tonumber(Mod.LuckyDice.MEGA_MAX_AMOUNT)
        if not megaLimit or megaLimit < 1 or megaLimit ~= megaLimit or megaLimit == math.huge then
            megaLimit = limit
        else
            megaLimit = math.min(limit, math.floor(megaLimit))
        end
        for step = 1, #DICE do
            local index = (Dice.craftCursor + step - 1) % #DICE + 1
            local die = DICE[index]
            if cfg[die.craftKey] and (not die.discovered or die.craftable) then
                selected = true
                if not recipes[die.id] then
                    missingRecipe = missingRecipe or die.name
                else
                    hasRecipe = true
                    local ok, max = Trace.read("Dice quantity", Mod.Dice.ComputeMaxCraftable, die.id)
                    if not ok then readFailed = true end
                    local amount = ok and math.min(math.floor(tonumber(max) or 0),
                        die.mode == "roll" and megaLimit or limit) or 0
                    amount = Dice.craftAmount(die, amount)
                    if amount > 0 then
                        submitDiceCraft(die, index, amount)
                        return -- Craft one dice type per pass; rotate so later types get a turn.
                    end
                end
            end
        end
        status.diceCraft = not selected and "No dice selected" or readFailed and "Unable to check dice recipes"
            or not hasRecipe and missingRecipe and ("Recipe unavailable | " .. missingRecipe)
            or "No selected dice craftable"
    end

    local function diceUse()
        if now() < Dice.next then return end
        Dice.next = now() + 1
        local luckyOn = on("dice")
        local iceyOn = cfg.roll == true and cfg.useDiceIcey == true and not held("dice")
        if (not luckyOn and not iceyOn) or not inEvent() then return end
        local read, data = Trace.read("Dice buffs", Save.Get)
        if not read or type(data) ~= "table" or type(data.Buffs) ~= "table" then
            Dice.message = "Waiting for dice buff data"
            return
        end

        local diceState = Dice.snapshot(data)
        if Dice.iceyAwaitUntil then
            local effect = diceState.effects[ICEY_DIE.id]
            if now() >= Dice.iceyAwaitUntil
                or effect and validNumber(effect.left)
                    and effect.left > (Dice.iceyAwaitLeft or 0) + 10 then
                Dice.iceyAwaitUntil, Dice.iceyAwaitLeft = nil, nil
            end
        end
        if Dice.pending then
            local pending = Dice.pending
            local stillOwned = diceOwned(data, pending.id)
            local effect = diceState.effects[pending.id]
            local refreshed = effect and (not pending.previousLeft
                or validNumber(effect.left) and effect.left > pending.previousLeft + 10)
            local stockChanged = stillOwned and stillOwned < pending.before
            if refreshed or stockChanged then
                Dice.pending = nil
                if pending.icey and stockChanged and not refreshed then
                    Dice.iceyAwaitUntil = pending.previousDeadline
                        and math.max(now() + 3, pending.previousDeadline + 1) or now() + 60
                    Dice.iceyAwaitLeft = pending.previousLeft or 0
                    Dice.message = "Icey consumed · waiting for buff timer"
                else
                    Dice.message = refreshed and (pending.name .. " active")
                        or (pending.name .. " use confirmed")
                end
                say("used " .. pending.name)
                return
            elseif now() - pending.at < 15 then
                Dice.message = "Confirming " .. pending.name
                return
            else
                Dice.pending = nil
                if pending.icey then
                    Dice.iceyAwaitUntil = pending.previousDeadline
                        and math.max(now() + 3, pending.previousDeadline + 1) or now() + 60
                    Dice.iceyAwaitLeft = pending.previousLeft or 0
                end
                Dice.next = now() + 15
                Dice.message = "Use unconfirmed | " .. pending.name
                return
            end
        end

        local selected, buffActive, inventoryUnknown, iceyBlocked, megaSelected = false, false, false, nil, false
        local iceyRefreshIn
        -- Icey gets the first attempt in its five-second refresh window.
        -- Other selected dice still rotate normally once Icey is covered.
        local icey = ICEY_DIE
        local iceyEffect = icey and diceState.effects[icey.id]
        local cursor = icey and cfg[icey.useKey]
            and (not iceyEffect or Dice.iceyNeedsRefresh(iceyEffect)) and (ICEY_INDEX - 1) or Dice.useCursor
        for step = 1, #DICE do
            local index = (cursor + step - 1) % #DICE + 1
            local die = DICE[index]
            if cfg[die.useKey] and (die.numberKey == "Fire" and iceyOn
                or die.numberKey ~= "Fire" and luckyOn) then
                selected = true
                if die.mode == "roll" then
                    megaSelected = true
                    continue -- Mega dice are spent only on the next Gold Bell roll.
                end
                local effect = diceState.effects[die.id]
                if effect and (die.numberKey ~= "Fire" or not Dice.iceyNeedsRefresh(effect)) then
                    buffActive = true
                    if die.numberKey == "Fire" and validNumber(effect.deadline) then
                        local left = effect.deadline - now()
                        if left > 5 and left < 6 then iceyRefreshIn = left - 5 end
                    end
                else
                    local count = diceOwned(data, die.id)
                    if count == nil then
                        inventoryUnknown = true
                    elseif Dice.spendable(die, count) > 0 then
                        if die.numberKey == "Fire" then
                            if Dice.iceyAwaitUntil then
                                iceyBlocked = "Icey consumed · waiting for buff timer"
                                continue
                            end
                            local allowed, reason = Dice.iceyAllowed()
                            if not allowed then iceyBlocked = reason; continue end
                        end
                        if not active() or not inEvent() or (die.numberKey == "Fire" and not iceyOn)
                            or (die.numberKey ~= "Fire" and not on("dice")) then return end
                        if Dice.using then return end
                        Dice.useCursor = index
                        local accepted = sendDie(die)
                        if accepted then
                            Dice.pending = {
                                id = die.id, name = die.name, before = count, at = now(),
                                icey = die.numberKey == "Fire",
                                previousLeft = effect and effect.left,
                                previousDeadline = effect and effect.deadline,
                            }
                            Dice.message = "Confirming " .. die.name
                        else
                            Dice.message = "Use rejected | " .. die.name
                            Dice.next = now() + 5
                        end
                        return -- Never submit a second die while the first is being confirmed.
                    end
                end
            end
        end
        Dice.message = not selected and "No dice selected" or inventoryUnknown and "Waiting for dice inventory"
            or iceyBlocked or buffActive and "Selected dice buffs active"
            or megaSelected and (Mod.Bells and Mod.BellTree and "Saving Mega Dice for Gold Bell"
                or "Waiting for Gold Bell data") or "No selected dice available"
        if iceyRefreshIn then
            local delay = math.max(0.1, iceyRefreshIn)
            Dice.next = now() + delay
            return delay
        end
    end

    local POTION_PERK = {
        ["ChristmasRng RollFaster Potion"] = "RollFaster",
        ["ChristmasRng MoreCoins Potion"] = "MoreCoins",
        ["ChristmasRng GoldRainbow Potion"] = "GoldRainbow",
        ["ChristmasRng Shiny Potion"] = "Shiny",
    }
    local POTION_PRIORITY = { RollFaster = 4, GoldRainbow = 3, Shiny = 2, MoreCoins = 1 }
    -- Any Christmas potion counts, also ones that come from other sources (elf rewards, events) under a
    -- different item id. The exact table wins, the name decides otherwise.
    local POTION_WORDS = {
        { "rollfaster", "RollFaster" }, { "roll faster", "RollFaster" }, { "rollspeed", "RollFaster" },
        { "goldrainbow", "GoldRainbow" }, { "gold rainbow", "GoldRainbow" }, { "rainbow", "GoldRainbow" }, { "golden", "GoldRainbow" },
        { "morecoins", "MoreCoins" }, { "more coins", "MoreCoins" }, { "coins", "MoreCoins" },
        { "shiny", "Shiny" },
    }
    local function potionKind(id)
        if type(id) ~= "string" then return nil end
        local exact = POTION_PERK[id]
        if exact then return exact end
        local low = id:lower()
        if not (low:find("potion", 1, true) and low:find("christmas", 1, true)) then return nil end
        for _, w in ipairs(POTION_WORDS) do
            if low:find(w[1], 1, true) then return w[2] end
        end
        return nil
    end
    local PotionCraft = { revision = 0, due = 0 }
    local Potion = { message = "Waiting for rolls", nextCheck = 0 }
    local function itemTier(data)
        local tier = tonumber(data.tn or data.Tier or data.tier or 1)
        if tier and tier >= 1 and tier < math.huge and tier == math.floor(tier) then return tier end
    end

    -- Save counters must actually advance. An enabled toggle by itself does
    -- not justify using a consumable during loading, travel or an idle session.
    function Potion.observe(rolls, inside)
        local count = tonumber(rolls)
        if not inside or not active() or not on("roll") or not count or count ~= count then
            Potion.rolls, Potion.lastRoll = nil, nil
            return
        end
        if Potion.rolls and count > Potion.rolls then Potion.lastRoll = now() end
        if Potion.rolls and count < Potion.rolls then Potion.lastRoll = nil end
        Potion.rolls = count
    end

    function Potion.pick(inventory, covered)
        local uid, perk, tier, rank
        for id, item in pairs(inventory) do
            if type(item) == "table" then
                local kind = potionKind(item.id)
                local level = itemTier(item)
                local owned = tonumber(item._am or 1)
                if not kind and type(item.id) == "string" and item.id:lower():find("christmas", 1, true)
                    and item.id:lower():find("potion", 1, true) then
                    Potion.unknown = item.id
                end
                if kind and level and owned and owned > 0 and not covered[kind] then
                    local score = POTION_PRIORITY[kind] or 0
                    if not rank or score > rank or (score == rank and level > tier) then
                        uid, perk, tier, rank = id, kind, level, score
                    end
                end
            end
        end
        return uid, perk, tier
    end

    -- Buff durations are seconds left. Weather ends at a server timestamp.
    -- Convert both to local deadlines once per sample, never in the display task.
    local effectOrder = { "RollFaster", "GoldRainbow", "Shiny", "MoreCoins" }
    local weatherWindow = 10

    function Dice.snapshot(data)
        local ready = type(data) == "table" and type(data.Buffs) == "table"
        local previous = Dice.effects
        local state = { at = now(), ready = ready or Dice.megaReady == true, effects = {} }
        local observed = ready and diceBuffs(data) or {}
        local event = type(data) == "table" and type(data.ChristmasRng) == "table" and data.ChristmasRng
        local mega = megaSlot(event)
        local megaItem = mega and mega.Item
        for _, die in ipairs(DICE) do
            if die.mode == "roll" then
                local slot = Dice.megaReady and Dice.megaSlots[die.id]
                    or (megaItem == die.id and mega)
                if slot then
                    local remaining = tonumber(slot.Amount)
                    state.effects[die.id] = {
                        label = remaining and (tostring(remaining) .. " rolls left"
                            .. (megaItem ~= die.id and " (queued)" or "")) or "Next roll",
                    }
                end
            else
                local seen = observed[die.id]
                if die.order and Mod.Dice and type(Mod.Dice.GetTimerForStandardIndex) == "function" then
                    local ok, left = pc(Mod.Dice.GetTimerForStandardIndex, die.order)
                    if ok and validNumber(left) and left > 0 then seen = { active = true, left = left } end
                end
                if seen and seen.active then
                    local left = seen.left
                    local effect = { left = left }
                    if left and left > 0 then
                        local old = previous and previous[die.id]
                        effect.deadline = old and old.left == left and old.deadline and old.deadline > state.at
                            and old.deadline or state.at + left
                    end
                    state.effects[die.id] = effect
                elseif not seen then
                    local old = previous and previous[die.id]
                    if old and old.deadline and old.deadline > state.at then
                        state.effects[die.id] = old
                    end
                end
            end
        end
        Dice.effects = state.effects
        return state
    end

    function Buff.here(z)
        if not z or not Mod.Event or not Mod.Event.ZONES then return end
        local zone = Mod.Event.ZONES[z]
        if not zone or not Mod.Weather then return end
        if not zone.Perk then return {} end
        local clock = workspace:GetServerTimeNow()
        local live, ends = Mod.Weather.Active(z, clock)
        if live then
            local left = type(ends) == "number" and ends - clock
            if left and left <= 0 then return end
            local timed = left and left > 0 and left < math.huge
            return { perk = zone.Perk, deadline = timed and now() + left or nil }
        end
        if type(Mod.Weather.NextIn) == "function" then
            local ok, wait = Trace.read("Next weather", Mod.Weather.NextIn, z, clock)
            if ok and type(wait) == "number" and wait >= 0 and wait <= weatherWindow then
                return { soon = zone.Perk, deadline = now() + wait }
            end
        end
        return {}
    end

    -- Only match Christmas potions. Dice and unrelated timed buffs can coexist.
    local function potionTimers(buffs)
        local timers = {}
        for key, entry in pairs(buffs) do
            local row = type(entry) == "table" and entry or {}
            local id = row.id or key
            local perk = POTION_PERK[key] or POTION_PERK[id]
            if not perk and type(id) == "string" then perk = POTION_PERK[id .. " Potion"] end
            if perk then
                local left = tonumber(row.remaining or row.Remaining)
                if not left or left ~= left or left < 0 or left == math.huge then left = nil end
                local prior = timers[perk]
                if not prior or (prior.left and (not left or left > prior.left)) then
                    local tier = (row.tn or row.Tier or row.tier) and itemTier(row)
                    timers[perk] = { left = left, tier = tier }
                end
            end
        end
        return timers
    end

    function Potion.snapshot(data)
        local buffs = type(data) == "table" and data.Buffs
        local known = type(buffs) == "table"
        local timers = known and potionTimers(buffs) or {}
        local previous = Potion.effects
        local state = { at = now(), ready = known }
        local readTier = Mod.Perks and Mod.Perks.PotionTier
        if state.at < (Potion.tierRetry or 0) then readTier = nil end
        for _, perk in ipairs(effectOrder) do
            local level
            if type(readTier) == "function" then
                local ok, value = xp(readTier, traceProblem, perk)
                if ok then
                    level = tonumber(value)
                else
                    note(value, "potions", "Potion tier")
                    Potion.tierRetry = now() + (heldFor.potions == "Module access denied" and 60 or 10)
                    readTier = nil
                end
            end
            if not level or level ~= level or level < 0 or level >= math.huge or level ~= math.floor(level) then
                state.ready, level = false, nil
            end
            local timer = timers[perk]
            local old = previous and previous[perk]
            local tier = level and level > 0 and level or nil
            local timed = timer and (not timer.left or timer.left > 0)
            local effect
            if timed or tier then
                effect = { tier = tier or (timed and timer.tier or nil) }
                if timed and timer.left then
                    -- The same replicated value can be read several times.
                    -- Never restart a countdown just because it was sampled again.
                    effect.left = timer.left
                    effect.deadline = old and old.left == timer.left and old.deadline or state.at + timer.left
                end
                local pending = Potion.pending
                local confirmed = tier or (timed and timer.left and timer.tier)
                if pending and pending.perk == perk and pending.tier == confirmed
                    and not (timed and timer.tier and timer.tier ~= confirmed) then
                    Potion.pending = nil
                end
            end
            -- Keep the last known time across a missing packet. An explicit zero
            -- can end it early, but a positive tier still counts as active.
            if not timer and old and old.deadline and old.deadline > state.at then
                effect = effect or { tier = old.tier }
                effect.left, effect.deadline = old.left, old.deadline
            end
            if effect then state[perk], state.active = effect, true end
        end
        if state.active or not state.ready then Potion.clearSince = nil end
        Potion.effects = state
        return state
    end

    function Potion.inspect(z, finalCheck)
        local state = Potion.effects
        if finalCheck or not state or now() - state.at >= 1 then
            local ok, data = Trace.read("Active effects", Save.Get)
            state = Potion.snapshot(ok and data)
        end
        if state.active then return nil, "Waiting for active potions" end
        if not state.ready then return nil, "Waiting for boost data" end
        if Potion.pending then return nil, "Waiting for confirmation | " .. Potion.pending.label end

        local read, weather = xp(Buff.here, traceProblem, z)
        if not read then
            note(weather, "potions", "ChristmasRngWeather.Active")
            return nil, "Cannot read zone boost"
        end
        if not weather then return nil, "Checking zone boost" end
        local covered = {}
        if weather.perk then
            if weather.deadline and weather.deadline - now() <= weatherWindow then
                return nil, "Zone boost ending soon"
            end
            covered[weather.perk] = true
        elseif weather.soon then
            covered[weather.soon] = true
        end
        for _, perk in ipairs(effectOrder) do
            local ok, effective = xp(Mod.Perks.Get, traceProblem, P, perk)
            if not ok then
                note(effective, "potions", "ChristmasRngPerks.Get " .. perk)
                return nil, "Cannot read effective boost"
            end
            if type(effective) ~= "number" or effective ~= effective then return nil, "Waiting for buff data" end
            if effective > 1 then covered[perk] = true end
        end
        return covered
    end

    function Potion.idle()
        local z = Buff.current()
        if not z or z < 2 or not on("roll") or not Potion.lastRoll or now() - Potion.lastRoll > 6 then
            return nil, "Waiting for active rolls"
        end
        if Lock.owner or not Motion.allowed() or PotionCraft.windowOpen() ~= false then return nil, "Waiting for travel or crafting" end
        local dest = Buff.destination()
        if requested("followBuff") and dest and dest ~= z then return nil, "Waiting for buff zone" end
        return z
    end

    local function potionUse()
        if now() < Potion.nextCheck then return end
        Potion.nextCheck = now() + 1
        local z, problem = Potion.idle()
        local covered
        if z then covered, problem = Potion.inspect(z) end
        if not covered then
            Potion.clearSince, Potion.message = nil, problem
            return
        end
        -- Observe a stable empty slot before spending. A pending use survives
        -- a toggle, so a delayed acknowledgement cannot spend a second bottle.
        Potion.clearSince = Potion.clearSince or now()
        if now() - Potion.clearSince < 3 then Potion.message = "Checking active effects" return end
        local uid, perk, tier = Potion.pick(Hub.inventory("Consumable"), covered)
        if not uid then
            Potion.message = Potion.unknown and ("No known use for " .. Potion.unknown) or "No useful potion needed"
            return
        end
        local ok, item = xp(Mod.ConsumableItem.Get, traceProblem, Mod.ConsumableItem, uid)
        if not ok then note(item, "potions", "Potion inventory") return end
        if not item or not active() or not on("potions") or not inEvent() or Potion.idle() ~= z then return end
        local latest = Hub.inventory("Consumable")[uid]
        if not latest or potionKind(latest.id) ~= perk or itemTier(latest) ~= tier
            or (tonumber(latest._am or 1) or 0) <= 0 then return end
        covered, problem = Potion.inspect(z, true)
        if not covered or covered[perk] then
            Potion.clearSince, Potion.message = nil, problem or "Buff already covered"
            return
        end
        if not Potion.clearSince or now() - Potion.clearSince < 3 then return end
        if not active() or not on("potions") or not inEvent() or Potion.idle() ~= z then return end
        local label = perkNames[perk] .. " T" .. tier
        Potion.pending = { perk = perk, tier = tier, label = label }
        Potion.clearSince, Potion.message = nil, "Confirming " .. label
        local sent, result, reason = xp(Mod.Consumables.Consume, traceProblem, item, 1)
        resultOf("potions", "Potion use", sent, result, reason)
        if heldFor.potions == "Module access denied" then
            Potion.pending, Potion.message = nil, "Use manually | " .. label
        elseif sent and result == false then
            Potion.pending, Potion.message = nil, "Use rejected"
            Potion.nextCheck = now() + 15
        elseif sent and result then
            say("Used " .. label)
        else
            Potion.message = "Unconfirmed | " .. label
        end
    end

    -- Open machine panels pause movement. They never trigger potion crafting.
    function PotionCraft.windowOpen()
        if not Mod.Tabs then return false end
        if PotionCraft.unreadable and now() < PotionCraft.unreadable then return nil end
        local ok, open = xp(function()
            if diceTableOpen() then return true end
            return Mod.Recipes and Mod.Tabs.IsOpen(Mod.Recipes.MachineName)
        end, traceProblem)
        if not ok then
            PotionCraft.unreadable = now() + 10
            note(open, nil, "Machine window")
            return nil
        end
        PotionCraft.unreadable = nil
        return open == true
    end

    function PotionCraft.allowed()
        return not Hub.rollSpeedZone and active() and on("craftPotions") and inEvent()
    end

    function PotionCraft.positive(value)
        local n = tonumber(value)
        if n and n > 0 and n < math.huge then return n end
    end

    -- Keep both sides of a recipe typed. A T1 bottle and a T2 bottle can
    -- have the same item ID and must never share an ingredient balance.
    function PotionCraft.describe(item)
        local data = item._data or item.Data or item
        if type(data) ~= "table" then data = item end
        local id = data.id or item.id
        if not id and type(item.GetId) == "function" then id = item:GetId() end
        local class = item.Class
        if type(class) == "table" then class = class.Name end
        local tier = itemTier(data)
        if not (data.tn or data.Tier or data.tier) and type(item.GetTier) == "function" then
            tier = itemTier({ tn = item:GetTier() })
        end
        return id, tier, class
    end

    -- Count the same typed item as the crafting screen. This also covers
    -- ingredients whose save representation is not a normal inventory stack.
    function PotionCraft.owned(item, balances)
        local typed = item:Clone()
        if not typed:IsStackable() or typed:IsA("Pet") then return end
        local id, tier, class = PotionCraft.describe(typed)
        local key = item
        if id and tier then key = tostring(class or "Item") .. "/" .. tostring(id) .. "/" .. tier end
        if balances[key] == nil then
            local count = typed:CountAny()
            if not PotionCraft.finite(count) then return end
            balances[key] = math.max(0, math.floor(count))
        end
        return key, balances[key], tier or 1
    end

    function PotionCraft.finite(value)
        return type(value) == "number" and value == value and math.abs(value) < math.huge
    end

    function PotionCraft.cost(machine, recipe, ingredient)
        local amount = ingredient.Amount or 1
        local flag = ingredient.AmountFFlag or ingredient.FFlag
        local key = flag and Mod.Flags.Keys[flag]
        if key then
            local value = Mod.Flags.Get(key)
            if ingredient.AmountFFlag and type(value) == "string" and ingredient.AmountIndex then
                local ok, data = Trace.read("Ingredient price flag", HttpService.JSONDecode, HttpService, value)
                value = ok and type(data) == "table" and data[ingredient.AmountIndex] or nil
            end
            if PotionCraft.finite(value) then amount = value end
        end
        if not PotionCraft.finite(amount) then return end
        amount = math.max(1, math.ceil(amount))
        if machine.IngredientAmount and not recipe.DisableUpgradesEffectPrice and not ingredient.NoDiscount then
            local ok, value = Trace.read("Ingredient discount", machine.IngredientAmount, nil, amount)
            if ok and PotionCraft.finite(value) then amount = math.max(1, math.ceil(value)) end
        end
        return amount
    end

    function PotionCraft.units(machine, recipe, limit, balances)
        if recipe.RequiredUpgradeId ~= nil then
            if not machine.HasUpgrade then return 0, "Upgrade check unavailable" end
            local ok, unlocked = Trace.read("Recipe upgrade", machine.HasUpgrade, nil, recipe.RequiredUpgradeId)
            if not ok then return 0, "Cannot verify recipe upgrade" end
            if unlocked ~= true then return 0, "Upgrade required" end
        end
        local ingredients = recipe.Ingredients
        if type(ingredients) ~= "table" or #ingredients == 0 then return 0, "No ingredients listed" end
        local costs = {}
        for _, ingredient in ipairs(ingredients) do
            if not ingredient.Item then return 0, "Ingredient unavailable" end
            local amount = PotionCraft.cost(machine, recipe, ingredient)
            local key, owned, tier = PotionCraft.owned(ingredient.Item, balances)
            if not key or not amount then return 0, "Ingredient unavailable" end
            costs[key] = (costs[key] or 0) + amount
            limit = math.min(limit, math.floor(owned / costs[key]))
            if limit < 1 then return 0, "Waiting for T" .. tier .. " ingredients" end
        end
        return limit
    end

    function PotionCraft.candidate(machine, index, limit, balances)
        local recipe = machine.Recipes[index]
        if recipe.Hidden or not recipe.Result then return end
        local id, tier = PotionCraft.describe(recipe.Result)
        local perk = POTION_PERK[id]
        local name = perkNames[perk] or recipe.Result:GetName()
        tier = tier or 1
        local units, reason = PotionCraft.units(machine, recipe, limit, balances)
        if units == 0 then return nil, reason end
        local okHave, _, have = pcall(PotionCraft.owned, recipe.Result, balances)
        return {
            index = index, amount = units, tier = tier, rank = POTION_PRIORITY[perk] or 0, have = okHave and tonumber(have) or 0,
            label = name .. " T" .. tier,
        }
    end

    function PotionCraft.limit(machine)
        local cap = 1
        if machine.Batch then
            local ok, value = Trace.read("Potion batch limit", machine.Batch, nil)
            if ok and PotionCraft.finite(value) then
                cap = math.max(1, math.floor(value))
            else
                if ok then note("Invalid batch limit", nil, "Potion batch limit") end
            end
        end
        local manual = math.floor(PotionCraft.positive(cfg.potionLimit) or 0)
        return manual > 0 and math.min(manual, cap) or cap
    end

    function PotionCraft.pick(machine, queued)
        local limit = PotionCraft.limit(machine)
        local balances, best, message, problem = {}
        for index = 1, #machine.Recipes do
            if not queued[index] then
                local ok, choice, reason = Trace.read("Potion recipe " .. index, PotionCraft.candidate, machine, index, limit, balances)
                if not ok then
                    problem = problem or ("Cannot read recipe " .. index)
                elseif choice then
                    local better
                    if not best then
                        better = true
                    elseif cfg.craftBalanced ~= false then
                        -- every type and tier gets crafted: lowest stock of the result first
                        if choice.have ~= best.have then better = choice.have < best.have
                        elseif choice.tier ~= best.tier then better = choice.tier < best.tier
                        else better = choice.rank > best.rank end
                    else
                        better = choice.amount > best.amount
                            or (choice.amount == best.amount and choice.tier > best.tier)
                            or (choice.amount == best.amount and choice.tier == best.tier and choice.rank > best.rank)
                    end
                    if better then best = choice end
                elseif reason and reason ~= "Upgrade required" then
                    message = message or reason
                end
            end
        end
        if not best then return nil, problem or message or "No unlocked recipe" end
        return best
    end

    function PotionCraft.queue(machine, queue)
        local ready, wait, queued = nil, nil, {}
        local claims = PotionCraft.claims
        local seen = claims and {} or nil
        for _, job in pairs(queue) do
            if type(job) == "table" and job.MachineId == machine._id then
                if not job.UID or not machine.Recipes[job.RecipeIndex] then
                    return nil, nil, "Check the current potion queue"
                end
                if seen then seen[job.UID] = true end
                queued[job.RecipeIndex] = true
                local left = tonumber(job.Remaining or 0)
                if not left or left ~= left or math.abs(left) == math.huge then
                    return nil, nil, "Waiting for queue data"
                end
                local created = tonumber(job.CreationTime) or 0
                if left > 0 then
                    wait = math.min(wait or left, left)
                else
                    local claim = claims and claims[job.UID]
                    if claim and (claim.confirmed or now() - claim.at < 30) then
                        wait = math.min(wait or 0.5, 0.5)
                    else
                        if claim then claims[job.UID] = nil end
                        if not ready or created < (tonumber(ready.CreationTime) or 0)
                            or (created == (tonumber(ready.CreationTime) or 0) and tostring(job.UID) < tostring(ready.UID)) then
                            ready = job
                        end
                    end
                end
            end
        end
        if claims then
            for uid in pairs(claims) do
                if not seen[uid] then claims[uid] = nil end
            end
        end
        return ready, wait, nil, queued
    end

    function PotionCraft.retry(message)
        status.potionCraft, PotionCraft.due, PotionCraft.queueCheckAt = message, now() + 5, 0
        return 5
    end

    -- The server only accepts claim/start near the machine. Visit for that
    -- request when needed, then return to the previous position.
    function PotionCraft.near(fn, ...)
        local name = Mod.World and Mod.World.MACHINE and Mod.World.MACHINE.Potions or "ChristmasRngPotions"
        local pos = machinePos(name)
        local p = hrp()
        if not pos or not p or not Motion.allowed() or not Lock.take("craft") then return false end
        local args = table.pack(...)
        local origin = p.CFrame
        local moved = (p.Position - pos).Magnitude > 15
        local r = table.pack(pcall(function()
            if moved and (not tp(pos) or not Motion.wait(0.25)) then return false end
            return fn(table.unpack(args, 1, args.n))
        end))
        local h = hrp()
        if moved and h == p and origin and not (Hub.rollSpeedZone and Buff.keepOrigin(p, origin)) then
            Motion.set(h, origin)
        end
        Lock.drop("craft")
        if not r[1] then note(r[2], "craftPotions", "Potion machine trip") return false end
        return table.unpack(r, 2, r.n)
    end

    function PotionCraft.step()
        if not on("craftPotions") or not inEvent() then return 0.5 end
        local ticket, machine, instance = PotionCraft.revision, Mod.Recipes, Inst.Get()
        local function valid()
            return ticket == PotionCraft.revision and machine == Mod.Recipes and active()
                and on("craftPotions") and instance == Inst.Get() and inEvent()
        end
        local allowedAt = math.max(PotionCraft.due, PotionCraft.cooldown or 0)
        if now() < allowedAt then return allowedAt - now() end
        -- Inventory and zone events can wake this job many times per second.
        -- Keep queue reads sparse between rounds, but never delay a due round
        -- or an unconfirmed request.
        if not PotionCraft.round and not PotionCraft.submitted and PotionCraft.lastRound
            and now() < (PotionCraft.queueCheckAt or 0) then
            local nextRound = PotionCraft.lastRound + math.max(0.1, num("potionCraftMinutes")) * 60
            if now() < nextRound then
                return math.min(PotionCraft.queueCheckAt :: number, nextRound) - now()
            end
        end
        if not PotionCraft.allowed() or not valid() then return 1 end

        -- Read one queue before each mutation. A timeout is not a rejection.
        PotionCraft.due = now() + 0.5
        local queue, reason = net("craftPotions", "HalloweenCraftingMachine_GetQueue")
        if not valid() then return 0.5 end
        if type(queue) ~= "table" then
            if queue ~= false and not reason then note("Queue unavailable", "craftPotions", "Potion queue") end
            return PotionCraft.retry("Queue unavailable")
        end
        local job, wait, problem, queued = PotionCraft.queue(machine, queue)
        if problem then
            note(problem, "craftPotions", "Potion queue")
            return PotionCraft.retry(problem)
        end
        PotionCraft.queueCheckAt = now() + (wait and math.clamp(wait, 2, 10) or 30)
        if PotionCraft.submitted and queued[PotionCraft.submitted.index] then
            local round = PotionCraft.round
            if round and not round.attempted[PotionCraft.submitted.index] then
                round.attempted[PotionCraft.submitted.index] = true
                round.crafted += 1
            end
            PotionCraft.submitted = nil
        end
        if job then
            if not PotionCraft.allowed() or not valid() then return 1 end
            local collected = 0
            local function collectReady()
                local ready = job
                PotionCraft.claims = PotionCraft.claims or {}
                for _ = 1, #machine.Recipes do
                    if not ready then return true end
                    if not valid() or not Motion.allowed() then return false, "Collection interrupted" end
                    status.potionCraft = "Collecting finished batch " .. (collected + 1)
                    local record = { at = now() }
                    PotionCraft.claims[ready.UID] = record
                    local accepted, reason, _, answered = net("craftPotions", "HalloweenCraftingMachine_Claim", ready.UID)
                    if accepted then
                        record.confirmed = true
                        collected += 1
                    elseif answered then
                        PotionCraft.claims[ready.UID] = nil
                    end
                    if not valid() or not Motion.allowed() then return false, "Collection interrupted" end
                    if not accepted then return false, reason or "Collection unconfirmed" end
                    local fresh, queueReason = net("craftPotions", "HalloweenCraftingMachine_GetQueue")
                    if not valid() or not Motion.allowed() then return false, "Collection interrupted" end
                    if type(fresh) ~= "table" then return false, queueReason or "Queue unavailable" end
                    local queueProblem
                    ready, _, queueProblem = PotionCraft.queue(machine, fresh)
                    if queueProblem then return false, queueProblem end
                end
                return true
            end
            local ok, reason = PotionCraft.near(collectReady)
            if not valid() then return 1 end
            if not ok then return PotionCraft.retry(reason or "Collection unconfirmed") end
            PotionCraft.due, PotionCraft.queueCheckAt = now(), now() + 0.5
            status.potionCraft = ("Collected %d potion batches"):format(collected)
            Clock.wake("sample")
            return 0.5
        end
        if PotionCraft.submitted then
            if now() - PotionCraft.submitted.at < 30 then
                status.potionCraft = "Waiting for batch confirmation"
                return 2
            end
            -- The fresh queue still does not show this request. Skip this
            -- recipe for the round so an uncertain response cannot duplicate it.
            local round = PotionCraft.round
            if round then
                round.attempted[PotionCraft.submitted.index] = true
                round.unconfirmed += 1
            end
            PotionCraft.submitted = nil
        end

        local round: {
            instance: typeof(instance), machine: typeof(machine), attempted: { [number]: boolean },
            crafted: number, declined: number, unconfirmed: number,
        }? = PotionCraft.round
        if round and (round.instance ~= instance or round.machine ~= machine) then
            PotionCraft.round, round = nil, nil
        end
        local nextRound = (PotionCraft.lastRound or 0) + math.max(0.1, num("potionCraftMinutes")) * 60
        local remaining = nextRound - now()
        if not round and PotionCraft.lastRound and remaining > 0 then
            status.potionCraft = remaining >= 60 and ("Next craft in %dm"):format(math.ceil(remaining / 60))
                or ("Next craft in %ds"):format(math.ceil(remaining))
            return math.min(3, remaining)
        end

        if not PotionCraft.allowed() or not valid() then return 1 end
        local blocked = table.clone(queued)
        if round then
            for index in pairs(round.attempted) do blocked[index] = true end
        end
        local choice, reason = PotionCraft.pick(machine, blocked)
        if not choice then
            if round then
                PotionCraft.lastRound, PotionCraft.round = now(), nil
                PotionCraft.queueCheckAt = now() + 1
                status.potionCraft = round.crafted > 0 and ("Started %d potion recipes"):format(round.crafted)
                    or (round.unconfirmed > 0 and "Potion request unconfirmed"
                        or (round.declined > 0 and "Potion recipes declined" or (reason or "No recipes available")))
                return 1
            end
            if wait then
                status.potionCraft = ("Batch in progress | %ds left"):format(math.ceil(wait))
                return math.clamp(wait, 0.5, 3)
            end
            PotionCraft.lastRound = now()
            status.potionCraft = reason
            return 1
        end

        if not round then
            round = { instance = instance, machine = machine, attempted = {}, crafted = 0, declined = 0, unconfirmed = 0 }
            PotionCraft.round = round
        end

        -- Stay at the machine for this whole round. Recheck the queue and
        -- ingredients before each recipe, and try each recipe at most once.
        local function craftRound()
            for _ = 1, #machine.Recipes do
                if not valid() or not Motion.allowed() then return false, "Crafting interrupted" end
                local fresh, queueReason = net("craftPotions", "HalloweenCraftingMachine_GetQueue")
                if not valid() or not Motion.allowed() then return false, "Crafting interrupted" end
                if type(fresh) ~= "table" then return false, queueReason or "Queue unavailable" end
                local _, _, queueProblem, inQueue = PotionCraft.queue(machine, fresh)
                if queueProblem then return false, queueProblem end
                for index in pairs(round.attempted) do inQueue[index] = true end
                local selected, pickReason = PotionCraft.pick(machine, inQueue)
                if not selected then return true, pickReason end

                local index = selected.index
                -- Prepare the next recipe during the preceding craft's cooldown.
                local remainingCooldown = (PotionCraft.cooldown or 0) - now()
                if remainingCooldown > 0 and not Motion.wait(remainingCooldown) then
                    return false, "Crafting interrupted"
                end
                if not valid() or not Motion.allowed() then return false, "Crafting interrupted" end
                -- The game's Max button recalculates the chosen recipe at send time.
                local amount = PotionCraft.units(machine, machine.Recipes[index], PotionCraft.limit(machine), {})
                if amount < 1 then
                    round.attempted[index] = true
                else
                    local request = { index = index, at = now() }
                    PotionCraft.submitted = request
                    status.potionCraft = "Submitting " .. selected.label .. " x" .. amount
                    local started, response, _, answered = net("craftPotions", "HalloweenCraftingMachine_StartCraft",
                        machine._id, index, amount > 1 and amount or nil)
                    if started then
                        PotionCraft.submitted = nil
                        round.attempted[index], round.crafted = true, round.crafted + 1
                        local seconds = PotionCraft.positive(machine.Cooldowns and machine.Cooldowns[1]) or 0
                        PotionCraft.cooldown = now() + seconds
                        Clock.wake("sample")
                        if not valid() or not Motion.allowed() then return false, "Crafting interrupted" end
                    elseif answered then
                        PotionCraft.submitted = nil
                        if not valid() then return false, tostring(response or "Batch declined") end
                        round.attempted[index], round.declined = true, round.declined + 1
                    else
                        if not valid() then PotionCraft.submitted = nil end
                        return false, "Batch unconfirmed"
                    end
                end
            end
            return true
        end

        local finished, why = PotionCraft.near(craftRound)
        if not valid() then return 1 end
        if not finished then return PotionCraft.retry(why or "Potion machine visit unavailable") end
        PotionCraft.lastRound, PotionCraft.round = now(), nil
        PotionCraft.queueCheckAt = now() + 1
        status.potionCraft = round.crafted > 0 and ("Started %d potion recipes"):format(round.crafted)
            or (round.unconfirmed > 0 and "Potion request unconfirmed"
                or (round.declined > 0 and "Potion recipes declined" or (why or "No recipes available")))
        return 1
    end

    local ZONE_SCORE = 92

    local PRIORITY = {
        RollSpeed = 100, AutoRoll = 99, AutoRollSpeed = 98, HideRolls = 97,
        ExtraEggs = 90, RollCount = 88, Luck = 85, EggFloor = 82,
        AutoDiceBuy = 70, HugeLuck = 64, HugeGate = 63, TitanicGate = 62, GargGate = 61,
        ShinyChance = 60, SerialAdvantage = 58, StationSlots = 56, StationSpeed = 55, StationRate = 54,
        CraftBatch = 52, CraftSpeed = 51, CraftExtra = 50,
        Potion_RollFaster = 48, Potion_MoreCoins = 46, Potion_GoldRainbow = 44, Potion_Shiny = 42,
        PotionLength = 41, WeatherBoost = 40, WeatherLength = 39,
        MerchantStock = 31, MerchantDouble = 30, MerchantSlots = 29, MerchantRestock = 28, MerchantDiscount = 27,
        GoldBellPower = 20, SilverBellPower = 19, GrandBellPower = 18,
        GoldBellInterval = 17, SilverBellInterval = 16, GrandBellInterval = 15,
    }
    for z = 2, 5 do
        PRIORITY["StationSlotsZ" .. z] = 53
    end

    local function nodeScore(n, memo)
        local id = n.NodeId or n
        local cachedScore = memo[id]
        if cachedScore then return cachedScore end
        memo[id] = 0
        local best = 0
        for power in pairs(n.Powers or {}) do
            best = math.max(best, PRIORITY[power] or 10)
        end
        for _, c in ipairs(n.ChildrenArray or {}) do
            best = math.max(best, nodeScore(c, memo) * 0.92)
        end
        memo[id] = best
        return best
    end

    local function buildTree(util)
        local nodes, memo = {}, {}
        for id, n in pairs(util.All()) do
            if not n.Root then
                nodes[#nodes + 1] = { id = id, name = tostring(n.DisplayName or id), score = nodeScore(n, memo) }
            end
        end
        return nodes
    end

    -- Failed imports retry with a capped backoff so a temporary load error
    -- cannot leave a feature unavailable for the rest of the session.
    local function readModule(name)
        if name == "MerchantDirectory" and type(rawget(Directory, "Merchants")) == "table" then
            return rawget(Directory, "Merchants")
        end
        if name == "Recipes" then
            local expected = Mod.World.MACHINE.Potions
            if not expected then return nil, "Missing potion machine ID" end
            for _, machine in pairs(Directory.HalloweenCraftingMachines or {}) do
                if machine.MachineName == expected and machine._id and type(machine.Recipes) == "table" then
                    return machine
                end
            end
            return nil, "Missing potion recipes for " .. tostring(expected)
        end
        local value, issue = safeRequire(Library, sources[name], "handled")
        if not value then return nil, issue or "No data" end
        if name == "Event" then
            if type(value) ~= "table" or not value.INSTANCE then return nil, "Invalid event" end
        elseif name == "StationDamage" then
            if type(value) ~= "table" then return nil, "Missing station damage data" end
            for _, method in ipairs({ "FirstOwnedRank", "RankOf", "DamageAtRank", "Ladder", "Compute" }) do
                if type(value[method]) ~= "function" then return nil, "Missing damage method " .. method end
            end
        elseif name == "LuckyDice" then
            if type(value) ~= "table" then return nil, "Missing dice data" end
            local ids = type(value.Numbers) == "table" and value.Numbers.IDS
            if type(ids) ~= "table" or type(value.ItemInfo) ~= "table" then
                return nil, "Missing dice catalog"
            end
        elseif name == "Bells" and type(value.State) ~= "function" then
            return nil, "Missing Gold Bell state"
        elseif name == "BellTree" and (type(value.RollCount) ~= "function" or type(value.Power) ~= "function") then
            return nil, "Missing Gold Bell roll count"
        elseif name == "Weather" and type(value.Active) ~= "function" then
            return nil, "Missing weather data"
        elseif name == "TreeNodes" then
            return buildTree(value)
        elseif name == "World" and type(value.MACHINE) ~= "table" then
            return nil, "Missing event machine names"
        elseif name == "Machines" and type(value.CanUse) ~= "function" then
            return nil, "Missing machine access check"
        elseif name == "Tabs" and type(value.IsOpen) ~= "function" then
            return nil, "Missing machine UI"
        elseif name == "Flags" and (not value.Keys or type(value.Get) ~= "function") then
            return nil, "Missing ingredient costs"
        elseif name == "Inventory" and type(value.Container) ~= "function" then
            return nil, "Missing inventory"
        end
        return value
    end

    local dirty, retryAt, retryFailures = true, {}, {}
    local function requestModule(name)
        if name == "Recipes" and not Mod.World then return end
        if Mod[name] or loading[name] or (failures[name] and now() < (retryAt[name] or math.huge)) then return end
        loading[name], failures[name] = now(), nil
        task.defer(function()
            if not running() then return end
            local ok, value, reason = xpcall(readModule, traceProblem, name)
            if not running() then return end
            loading[name] = nil
            if ok and value then
                Mod[name] = value
                retryAt[name], retryFailures[name] = nil, nil
                if name == "LuckyDice" then
                    local catalogOK, problem = pcall(updateDiceIds, value)
                    if not catalogOK then
                        diceCatalog = "Dice catalog  |  Unable to read game data"
                        note(problem, "dice", "Dice catalog")
                    end
                elseif name == "Dice" then
                    Dice.refresh()
                end
                Trace.read("Watch " .. name, Clock.watchModule, name, value)
                for key, list in pairs(needs) do
                    if table.find(list, name) then Clock.wake(key) end
                end
                if name == "MerchantDirectory" or name == "MerchantItems" or name == "MerchantMastery"
                    or name == "MerchantCommands" or name == "MerchantTree" then
                    Clock.wake("merchant")
                end
                if name == "EggDirectory" or name == "Raid" or name == "SledRaidRules" then
                    Clock.wake("roll")
                end
                Clock.wake("travel")
            else
                local detail = tostring(ok and reason or value)
                if detail:lower():find("non%-robloxscript") then
                    failures[name] = "Access denied"
                else
                    failures[name] = detail:find("Missing", 1, true) and "Missing" or "Load error"
                end
                retryFailures[name] = math.min((retryFailures[name] or 0) + 1, 4)
                retryAt[name] = now() + math.min(300, 30 * 2 ^ retryFailures[name])
                note(detail, nil, sources[name])
            end
            dirty = true
            Clock.refresh()
        end)
    end

    local function syncModules()
        if not dirty then
            for name, due in pairs(retryAt) do
                if failures[name] and now() >= due then dirty = true break end
            end
            if not dirty then return end
        end
        dirty = false
        requestModule("LuckyDice")
        if requested("dice") or requested("craft") or GoldBell.enabled()
            or cfg.roll and cfg.useDiceIcey then requestModule("Dice") end
        local current = Inst.Get()
        local inSled = current and current.instanceID == "NightSled"
        if inSled then
            requestModule("SledClient")
            requestModule("SledTypes")
            requestModule("Raid")
            requestModule("SledRaidRules")
        end
        if requested("sledAuto") then
            for _, name in ipairs(needs.sledAuto) do requestModule(name) end
        end
        if requested("roll") then
            for _, name in ipairs(needs.roll) do requestModule(name) end
        elseif inSled and requested("sledAuto") then
            requestModule("Egg")
        end
        if requested("keepNativeRoll") then
            for _, name in ipairs(needs.keepNativeRoll) do requestModule(name) end
        end
        requestModule("Event")
        requestModule("Weather")
        if requested("followBuff") then
            for _, name in ipairs(needs.followBuff) do requestModule(name) end
            requestModule("World")
            requestModule("Zones")
            requestModule("Tabs")
            requestModule("Recipes")
            if requested("chest") then requestModule("ChestData") end
        end
        if Hub.sledPriority() then
            if requested("autoDiceMerchant") then
                for _, name in ipairs(needs.autoDiceMerchant) do requestModule(name) end
            end
            if requested("merchantInstant") then
                for _, name in ipairs(needs.merchantInstant) do requestModule(name) end
            end
            for key, list in pairs(needs) do
                if requested(key) and (key:sub(1, 4) == "sled" or key == "autoMittens") then
                    for _, name in ipairs(list) do requestModule(name) end
                end
            end
            return
        end
        if Mod.Event then
            -- Zone unlocks help locate ordinary chests. The hub Mega can be targeted while they load.
            if requested("chest") then
                requestModule("InstanceZones")
                requestModule("ChestData")
                requestModule("World")
            end
            if requested("roll") and GoldBell.enabled() then
                requestModule("Bells")
                requestModule("BellTree")
            end
            if requested("dice") and cfg.useDiceIcey then requestModule("Weather") end
            if requested("potions") or requested("craftPotions") then requestModule("World") end
            if requested("potions") then requestModule("Zones") end
            if requested("sell") then requestModule("Machines") end
            if requested("potions") then
                requestModule("Recipes")
                requestModule("Tabs")
            end
            for key, list in pairs(needs) do
                if requested(key) then
                    for _, name in ipairs(list) do requestModule(name) end
                end
            end
        end
    end

    local function openOffers()
        local offers = {}
        if on("tree") then
            for _, n in ipairs(Mod.TreeNodes) do
                if not Mod.Tree.IsUnlocked(n.id) and Mod.Tree.IsUnlockable(n.id) then
                    offers[#offers + 1] = { kind = "node", node = n, name = n.name, score = n.score, price = Mod.Tree.Price(n.id) }
                end
            end
        end
        if on("zones") then
            local z = nextZone()
            local price = z and Mod.Zones.PriceForZone(z)
            if price then
                offers[#offers + 1] = { kind = "zone", zone = z, name = "zone " .. z, score = ZONE_SCORE, price = price }
            end
        end
        return offers
    end

    local function better(a, b)
        if not b then return true end
        if a.score ~= b.score then return a.score > b.score end
        return a.price < b.price
    end

    local function chooseOffer(offers, bal)
        local goal
        for _, o in ipairs(offers) do
            if better(o, goal) then goal = o end
        end
        if not goal then return nil end
        if goal.price <= bal then return goal end
        local eta = income.rate > 0 and (goal.price - bal) / income.rate or math.huge
        if eta <= num("saveSeconds") then return nil end
        local pick
        for _, o in ipairs(offers) do
            if o ~= goal and o.price <= bal and (o.price <= goal.price * 0.25 or o.score >= goal.score * 0.8) then
                if better(o, pick) then pick = o end
            end
        end
        return pick
    end

    local function buyOffer(o)
        if o.kind == "zone" then
            local ok, reason = net("zones", "InstanceZones_RequestPurchase", Mod.Event.INSTANCE, o.zone, o.price)
            if not ok then
                if not reason then note("Zone purchase unconfirmed", "zones") end
                return false
            end
            say("Requested zone " .. o.zone)
            return true
        end
        local ok, done, why = xp(Mod.Tree.Unlock, traceProblem, o.node.id)
        if ok and done then
            say("bought " .. o.name)
            return true
        end
        note(ok and (why or "Upgrade unconfirmed") or done, "tree", "Tree upgrade")
        return false
    end

    local function treeTick()
        local balance = coins()
        if not balance then return end
        sampleIncome(balance)
        balance = math.max(0, balance - (Dice.reserveCoins or 0))
        local offer = chooseOffer(openOffers(), balance)
        if offer and active() and inEvent() then buyOffer(offer) end
    end

    local function stationRec(z)
        local s = Save.Get()
        local st = s and s.ChristmasRng and s.ChristmasRng.Stations
        local rec = st and st[Mod.Stations.Key(z)]
        return type(rec) == "table" and rec or nil
    end

    -- StationFarm.petHit uses the same share for all Huge variants.
    -- PetFactor grows with damage but stops at 2x, so rank by hit directly.
    function Station.candidate(uid, data, baseline)
        if type(data) ~= "table" or Station.pending[uid] then return end
        local item = Mod.PetItem:Get(uid)
        if not item or not Mod.Stations.CanStation(item) then return end
        local amount = item:GetAmount()
        if not validNumber(amount) or amount < 1 or amount % 1 ~= 0 or amount ~= tonumber(data._am or 1) then return end
        local locked = data._lk == true or item:IsLocked() == true
        local level = item:GetExclusiveLevel()
        local hit, variant, rank = baseline.huge, 0, nil
        if level == 4 then
            if locked then return end
            variant = (item:IsShiny() and 4 or 0) + (item:IsRainbow() and 2 or item:IsGolden() and 1 or 0)
        elseif level <= 0 and baseline.rank then
            rank = Mod.StationDamage.RankOf(item)
            if not rank or rank < baseline.rank then return end
            if locked and rank ~= baseline.rank then return end
            hit = Mod.StationDamage.Compute(item, baseline.best)
            if not validNumber(hit) or hit <= baseline.huge then return end
        else
            return
        end
        return { uid = uid, hit = hit, variant = variant, amount = amount, rank = rank, locked = locked }
    end

    function Station.stronger(a, b)
        if a.hit ~= b.hit then return a.hit > b.hit end
        if a.locked ~= b.locked then return a.locked end
        if a.variant ~= b.variant then return a.variant < b.variant end
        return a.uid < b.uid
    end

    function Station.rankPets(baseline, allowed)
        Station.settled()
        local ranked = {}
        -- Inventory changes while rolling. Scan a shallow snapshot in small
        -- slices, then recheck selected stacks immediately before each bind.
        local snapshot = table.clone(Hub.inventory("Pet"))
        local slice = now()
        for uid, data in pairs(snapshot) do
            local ok, entry = pcall(Station.candidate, uid, data, baseline)
            if ok and entry then ranked[#ranked + 1] = entry end
            if now() - slice >= 0.001 then
                task.wait()
                if not allowed() or not on("stationFill") then return end
                slice = now()
            end
        end
        table.sort(ranked, Station.stronger)
        return ranked
    end

    function Station.batch(ranked, baseline, free)
        local inventory = Hub.inventory("Pet")
        local uids, debits, reserved, first = {}, {}, false, nil
        for _, entry in ipairs(ranked) do
            if #uids >= free then break end
            local uid = entry.uid
            local ok, live = pcall(Station.candidate, uid, inventory[uid], baseline)
            if not ok or not live or live.hit ~= entry.hit or live.rank ~= entry.rank then continue end
            -- Count a locked best pet as the reserve. Otherwise keep one
            -- copy across all stacks sharing the best owned damage rank.
            local available = live.amount
            if not reserved and live.rank and live.rank == baseline.rank then
                reserved = true
                available -= 1
            end
            if live.locked or available < 1 then continue end
            first = first or live
            uids[#uids + 1] = uid
            debits[uid] = live.amount - 1
            -- The native selector accepts each UID once. Give another copy
            -- of a higher-damage stack the next slot before any weaker pet.
            if available > 1 then break end
        end
        return uids, debits, first
    end

    -- A held station pet is serialized item data, not an inventory UID.
    -- Evaluate it against the current best stat pet, including the hit floor.
    function Station.heldHit(entry, baseline)
        if type(entry) ~= "table" or entry.State ~= "held" or tonumber(entry.Amount or 1) ~= 1 then return end
        local data = entry.Pet
        if type(data) ~= "table" or data._lk or tonumber(data._am or 1) ~= 1 then return end
        local item = Mod.StationTypes.From("Pet", table.clone(data))
        if not item or not Mod.Stations.CanStation(item) or item:IsLocked() then return end
        local level = item:GetExclusiveLevel()
        if level == 4 then return baseline.huge end
        if level > 0 then return end
        local hit = Mod.StationDamage.Compute(item, baseline.best)
        if validNumber(hit) and hit >= 0 then return math.max(1, hit, baseline.minimum) end
    end

    function Station.bestSpare(ranked, baseline)
        local _, _, spare = Station.batch(ranked, baseline, 1)
        return spare
    end

    -- Reuse the vacancy selector and its best-copy reserve. Any one spare
    -- gives the largest damage gain in the weakest eligible occupied slot.
    function Station.planUpgrade(t, first, last)
        if Station.swap or not on("stationUpgrade") or t < (Station.auditAt or 0) then return end
        Station.lastAudit, Station.auditAt = t, t + 15
        if not Mod.StationTypes or not Station.settled() then
            Station.auditAt, Station.auditText = t + 2, "Waiting for pet data"
            return
        end
        local baseline = Station.baseline()
        if not baseline or not baseline.rank then
            Station.auditText = "Waiting for a stat pet"
            return
        end
        local weakest, unreadable, slice = nil, 0, now()
        local function allowed()
            return active() and Motion.allowed() and inEvent() and on("stationUpgrade") and on("stationFill")
                and not Lock.yield("stationFill")
        end
        for z = first, last do
            if not Mod.InstanceZones.IsUnlocked(z) or t < (Station.fillAfter[z] or 0) then continue end
            local record = stationRec(z)
            local entries = record and record.Entries
            if type(entries) ~= "table" then unreadable += 1 continue end
            for id, entry in pairs(entries) do
                local ok, hit = pcall(Station.heldHit, entry, baseline)
                if not ok or not hit or type(id) ~= "string" or id == "" then
                    unreadable += 1
                elseif not weakest or hit < weakest.hit or (hit == weakest.hit and z == weakest.z and id < weakest.id) then
                    weakest = { z = z, id = id, hit = hit }
                end
                if now() - slice >= 0.001 then
                    task.wait()
                    if not allowed() then return end
                    slice = now()
                end
            end
        end
        Station.auditText = unreadable > 0 and "Skipped unreadable or protected pets" or "Best copy reserved · No stronger spare"
        if not weakest or not allowed() then return end
        local ranked = Station.rankPets(baseline, allowed)
        if not ranked or not allowed() then return end
        local spare = Station.bestSpare(ranked, baseline)
        if not spare or spare.hit <= weakest.hit then return end
        weakest.uid, weakest.newHit, weakest.ranked = spare.uid, spare.hit, ranked
        weakest.baseline = baseline
        return weakest
    end

    function Station.upgrade(plan, allowed, arrive)
        local z = plan.z
        if Station.swap or not on("stationUpgrade") then return false end
        local ready, reason = arrive()
        if not ready then return false, reason end
        -- A roll, a manual swap, or a changed lock during travel invalidates
        -- the old comparison. Never free a slot on stale data.
        local record, baseline = stationRec(z), Station.baseline()
        local entry = record and record.Entries and record.Entries[plan.id]
        if not baseline or baseline.rank ~= plan.baseline.rank or baseline.best ~= plan.baseline.best
            or baseline.huge ~= plan.baseline.huge then return false, "Rechecking damage" end
        if not entry or not Station.settled()
            or Mod.Stations.Used(record) ~= Mod.Stations.Slots(P, z) then return false, "Rechecking station" end
        local hit = Station.heldHit(entry, baseline)
        local spare = Station.bestSpare(plan.ranked, baseline)
        if hit ~= plan.hit or not spare or spare.uid ~= plan.uid or spare.hit ~= plan.newHit or spare.hit <= hit
            or not allowed() or not on("stationUpgrade") or PotionCraft.windowOpen() ~= false then
            return false, "Rechecking damage"
        end
        -- Pick Up and Fill are separate operations. Keep the spare reserved
        -- until the entry is actually gone and its vacancy has been filled.
        Station.swap = { z = z, id = plan.id, uid = spare.uid, hit = hit, newHit = spare.hit, at = now() }
        local accepted, why, _, delivered = invoke("stationFill", "JW_Unbind", z, plan.id)
        if delivered ~= false and (accepted == false or (accepted == nil and type(why) == "string")) then
            Station.swap = nil
            return false, why or "Pet return declined"
        end
        return true
    end

    function Station.fill(z, allowed, arrive, oneBatch)
        local slots = Mod.Stations.Slots(P, z)
        if Mod.Stations.Used(stationRec(z)) >= slots then return true end
        local baseline = Station.baseline()
        if not baseline then return false, "Waiting for pet damage" end
        local ranked = Station.rankPets(baseline, allowed)
        if not ranked then return false end
        -- Choose before moving, then revalidate the live counts on arrival.
        -- There is no reason to visit four machines with no eligible stock.
        if arrive then
            local spare = Station.bestSpare(ranked, baseline)
            if not spare then return true, "No spare Huge or stronger stat pet" end
            if Station.swap and Station.swap.z == z and spare.hit < Station.swap.hit then
                return true, "Waiting for replacement pet"
            end
            local ready, reason = arrive()
            if not ready then return false, reason end
        end
        local readyAt = 0
        for _ = 1, slots do
            local delay = readyAt - now()
            if delay > 0 and not Motion.wait(delay, allowed) then return false end
            if not allowed() or not on("stationFill") or PotionCraft.windowOpen() ~= false then return false end
            local used = Mod.Stations.Used(stationRec(z))
            if used >= slots then return true end
            local fresh = Station.baseline()
            if not fresh or fresh.rank ~= baseline.rank or fresh.best ~= baseline.best or fresh.huge ~= baseline.huge then
                return false
            end
            local uids, debits, first = Station.batch(ranked, baseline, slots - used)
            if #uids == 0 then
                return true, "No spare Huge or stronger stat pet"
            end
            if Station.swap and Station.swap.z == z and first.hit < Station.swap.hit then
                return true, "Waiting for replacement pet"
            end
            local accepted, reason = Station.send(debits, "stationFill", "YB_Bind", z, uids)
            if accepted ~= true then return false, reason or "Deposit not confirmed" end
            readyAt = now() + 2
            local untilAt = now() + 3
            while not Station.settled(debits) or Mod.Stations.Used(stationRec(z)) < used + #uids do
                if not allowed() or not on("stationFill") or not Motion.wait(0.1) then return false end
                if now() >= untilAt then return false, "Waiting for inventory" end
            end
            if used + #uids >= slots then return true end
            if oneBatch then return true end
        end
        return true
    end

    function Station.hasLoot(z, record)
        if not record then return false end
        local rates = Mod.Stations.Rates(P, record, z)
        local a, b = Mod.Stations.Integrate(record, rates, workspace:GetServerTimeNow())
        return (tonumber(a) or 0) >= 1 or (tonumber(b) or 0) >= 1
    end

    function Station.onPad(pad, root)
        if not pad or not root then return false end
        local pos = pad.CFrame:PointToObjectSpace(root.Position)
        return math.abs(pos.X) <= pad.Size.X / 2 + 2.5 and math.abs(pos.Z) <= pad.Size.Z / 2 + 2.5
            and math.abs(pos.Y) <= 7
    end

    function Station.collect(z, pad, teleported, allowed)
        if not Station.hasLoot(z, stationRec(z)) then return true end
        -- Entering CollectPad already starts the game's collection call.
        -- Only use the manual action when the pad wasn't entered.
        if not pad or (not teleported and not Station.onPad(pad, hrp())) then
            local ok, why = invoke("stationClaim", "FQ_Commit", z)
            if not ok then return false, why or "Collection not confirmed" end
        end
        local untilAt = now() + 3
        repeat
            if not allowed() or not on("stationClaim") then return false end
            local record = stationRec(z)
            if record and not Station.hasLoot(z, record) then return true end
        until now() >= untilAt or not Motion.wait(0.2)
        return false, "Collection not confirmed"
    end

    function Station.restart(key)
        Station.zone, Station.nextAt, Station.message, Station.counts = 2, 0, nil, nil
        Station.auditAt, Station.auditText, Station.lastAudit = 0, nil, nil
        if key ~= "stationClaim" and key ~= "stationMinutes" then
            if key ~= "stationUpgrade" then table.clear(Station.fillAfter) end
            Station.stockAt = nil
        end
        if key ~= "stationFill" and key ~= "stationUpgrade" then table.clear(Station.claimAfter) end
    end

    function Station.inventoryChanged()
        -- Roll results can arrive every frame. Only move the next inspection
        -- forward, with one shared deadline for the whole burst.
        if not cfg.stationFill or not (Station.stockAt or Station.auditAt) then return end
        local t = now()
        local check = math.max(t + 0.15, (Station.lastAudit or 0) + 3)
        if (Station.stockAt or 0) <= check and (Station.auditAt or 0) <= check then return end
        if Station.stockAt and Station.stockAt > check then Station.stockAt = check end
        if Station.auditAt and Station.auditAt > check then Station.auditAt = check end
        if Station.nextAt > check then Station.nextAt = check end
    end

    function Station.snapshot(highest)
        local parts = {}
        for z = 2, highest do
            if Mod.InstanceZones.IsUnlocked(z) then
                parts[#parts + 1] = ("Z%d %d/%d"):format(z, Mod.Stations.Used(stationRec(z)), Mod.Stations.Slots(P, z))
            end
        end
        Station.counts = table.concat(parts, "   ")
    end

    -- The collection interval only applies to loot. Vacancies get their
    -- own checks, even after a rejected request or an incomplete sweep.
    function Station.pick(t, first, last, fillsOnly)
        local count = last - first + 1
        local start = math.clamp(Station.zone, first, last)
        local fill = on("stationFill") and t >= (Station.stockAt or 0)
        local claim = not fillsOnly and on("stationClaim")
        local loot, vacancy
        local swap = Station.swap
        if swap and fill and swap.z >= first and swap.z <= last and Mod.InstanceZones.IsUnlocked(swap.z) then
            local rec = stationRec(swap.z)
            if rec and type(rec.Entries) == "table" and not rec.Entries[swap.id] then
                swap.returned = true
                if Mod.Stations.Used(rec) < Mod.Stations.Slots(P, swap.z) then
                    if t >= (Station.fillAfter[swap.z] or 0) then return swap.z, true end
                else
                    Station.swap, Station.auditAt, swap = nil, 0, nil
                end
            end
        end
        for offset = 0, count - 1 do
            local z = first + (start - first + offset) % count
            if not Mod.InstanceZones.IsUnlocked(z) then continue end
            local rec = stationRec(z)
            if fill and Mod.Stations.Used(rec) < Mod.Stations.Slots(P, z) then
                vacancy = true
                if not swap and t >= (Station.fillAfter[z] or 0) then return z, true end
            end
            if claim and not loot and t >= (Station.claimAfter[z] or 0) then
                if Station.hasLoot(z, rec) then
                    loot = z
                else
                    Station.claimAfter[z] = t + math.max(0.1, num("stationMinutes")) * 60
                end
            end
        end
        if fill and not vacancy and not Station.swap then
            local plan = Station.planUpgrade(t, first, last)
            if plan then return plan.z, true, plan end
        end
        return loot, false
    end

    local function stationTick(fillsOnly)
        local t = now()
        if not stationActive() or t < Station.nextAt or t < (Station.readyAt or 0) then return end
        if fillsOnly and not on("stationFill") then return end
        local zone = tonumber(P:GetAttribute("ChristmasRngZone")) or 0
        local highest = bestZone()
        local travel = on("stationTeleport")
        if highest < 2 or (not travel and (zone < 2 or zone > highest)) then
            Station.message = highest < 2 and "No stations unlocked" or "Visit a zone or enable station teleport"
            Station.nextAt = t + 3
            return
        end
        local z, fill, plan = Station.pick(t, travel and 2 or zone, travel and highest or zone, fillsOnly)
        if not z then
            Station.snapshot(highest)
            Station.nextAt = t + (Station.swap and 0.5 or 3)
            if Station.auditAt and Station.auditAt > t then Station.nextAt = math.min(Station.nextAt, Station.auditAt) end
            if Station.stockAt and Station.stockAt > t then Station.nextAt = math.min(Station.nextAt, Station.stockAt) end
            if Station.swap and Station.swap.returned then
                Station.message = ("Z%d · Waiting for replacement"):format(Station.swap.z)
            elseif Station.swap then
                Station.message = ("Z%d · %s"):format(Station.swap.z, t - Station.swap.at >= 15
                    and "Pet return unconfirmed" or "Waiting for pet return")
            elseif not Station.stockAt or t >= Station.stockAt then
                Station.message = on("stationUpgrade") and Station.auditText or nil
            end
            return
        end
        local borrowed = fillsOnly and Lock.owner == "chest"
        if not borrowed and not Lock.take("station") then return end

        local key = fill and "stationFill" or "stationClaim"
        Station.message = ("Z%d · %s"):format(z, plan and "Upgrading" or fill and "Filling" or "Collecting")
        local original, originRoot, pad
        local function allowed()
            return active() and Motion.allowed() and not Lock.yield(fill and "stationFill" or "station")
                and inEvent() and on(key) and Mod.InstanceZones.IsUnlocked(z)
                and travel == on("stationTeleport")
                and (travel or tonumber(P:GetAttribute("ChristmasRngZone")) == z)
                and (not originRoot or hrp() == originRoot)
        end
        local function arrive()
            if not allowed() or PotionCraft.windowOpen() ~= false then return false end
            local pos
            pos, pad = stationPos(z, fill)
            originRoot = hrp()
            if not originRoot then return false end
            if travel then
                if not pos then return false, "Station not loaded" end
                original = originRoot.CFrame
                if not tp(pos) or not Motion.wait(0.4) then return false end
            end
            if not allowed() or PotionCraft.windowOpen() ~= false then return false end
            if fill and Station.onPad(pad, originRoot) then return false, "Standing on loot pad" end
            return true
        end
        local ok, done, why = xpcall(function()
            if not allowed() or PotionCraft.windowOpen() ~= false then return false end
            if plan then return Station.upgrade(plan, allowed, arrive) end
            if fill then return Station.fill(z, allowed, arrive, fillsOnly) end
            local ready, reason = arrive()
            if not ready then return false, reason end
            return Station.collect(z, pad, travel, allowed)
        end, traceProblem)
        if original and not (Hub.rollSpeedZone and Buff.keepOrigin(originRoot, original)) then
            Trace.read("Station return", function()
                if Motion.allowed() and hrp() == originRoot and inEvent() then Motion.set(originRoot, original) end
            end)
        end
        if not borrowed then Lock.drop("station") end
        Station.snapshot(highest)
        t = now()
        Station.zone, Station.readyAt = z < highest and z + 1 or 2, t + 2
        local schedule = fill and Station.fillAfter or Station.claimAfter
        if not ok then
            note(done, key, "Station")
            done, why = false, "Visit interrupted"
        end
        if not done then
            -- on(key) already observes server backoff. A second timer could
            -- make a claim win the first tick after that backoff expires.
            schedule[z] = held(key) and t or t + (why == "Rechecking damage" and 2 or 10)
            if plan then Station.auditAt = t + 2 end
            Station.message = ("Z%d · %s"):format(z, tostring(why or "Retrying"):sub(1, 65))
        elseif plan then
            Station.message = ("Z%d · Upgrading %.3g → %.3g hit"):format(z, plan.hit, plan.newHit)
        elseif fill then
            Station.stockAt = why and t + 30 or nil
            if why then Station.lastAudit = t end
            Station.auditAt = 0
            if Station.swap and Station.swap.z == z and Mod.Stations.Used(stationRec(z)) >= Mod.Stations.Slots(P, z) then
                Station.swap = nil
                Station.message = ("Z%d · Upgrade filled"):format(z)
            else
                Station.message = why or (Mod.Stations.Used(stationRec(z)) < Mod.Stations.Slots(P, z)
                    and ("Z%d · Filling"):format(z) or ("Z%d filled"):format(z))
            end
        else
            schedule[z] = t + math.max(0.1, num("stationMinutes")) * 60
            Station.message = ("Z%d collected"):format(z)
        end
        return true
    end

    local elfDoneUntil = 0
    local function elfUrgency()
        if now() < elfDoneUntil then return 0 end
        if Mod.Elf.FoundToday(P) then
            local ok, left = pc(Mod.Elf.SecondsToNextDay)
            left = ok and tonumber(left) or 60
            elfDoneUntil = now() + math.clamp(left + 1, 5, 3600)
            return 0
        end
        return 3
    end

    local function elfRun()
        local i = Inst.Get()
        local interact = i and i.model and i.model:FindFirstChild("INTERACT")
        local folder = interact and interact:FindFirstChild("ElfSpots")
        if not folder then note("ElfSpots folder not found", "elf", "Elf") return end
        local list = folder:GetChildren()
        if #list == 0 then note("ElfSpots is empty", "elf", "Elf") return end
        for n, spot in ipairs(list) do
            if not Motion.allowed() or not on("elf") or Lock.yield("errand") then return end
            local part = spot:IsA("BasePart") and spot or partOf(spot)
            if part then
                say(("Looking for elf %d/%d"):format(n, #list))
                if not tp(part.Position) or not Motion.wait(0.15) or Lock.yield("errand") then return end
                invoke("elf", "ChristmasRng_ElfFind")
                Motion.wait(0.25)
                -- the save flag is the truth, whatever the remote returned
                local ok, found = pc(Mod.Elf.FoundToday, P)
                if ok and found then
                    elfDoneUntil = 0
                    say("Found elf")
                    return
                end
            end
        end
        say("Elf not found at any spot")
    end

    -- Straight to the elf spots from wherever you stand, then back to the exact same spot.
    local function elfTrip()
        if not Lock.take("errand") then return end
        local ok, err = xpcall(function()
            Home.mark()
            elfRun()
            if not Lock.yield("errand") then Home.back() end
        end, traceProblem)
        Lock.drop("errand")
        if not ok then note(err, "elf", "Elf trip") Home.back() end
    end

    local function passBuyable()
        local ok, r = Trace.read("Pass data", Mod.Pass.Read)
        if not ok or type(r) ~= "table" or type(r.Cards) ~= "string" or r.Cards == "" then return nil end
        local okJ, cards = Trace.read("Pass cards", HttpService.JSONDecode, HttpService, r.Cards)
        if not okJ or type(cards) ~= "table" then return nil end
        for key, state in pairs(cards) do
            if state == "buy" then return key end
        end
        return nil
    end

    local function passRun()
        local key = passBuyable()
        if not key or not active() or not on("pass") or not inEvent() then return false end
        local bought = resultOf("pass", "Season pass", xp(Mod.Pass.Buy, traceProblem, key))
        return bought
    end

    local function errandsDue()
        if not on("sell") then return false end
        local ok, due = Trace.read("Pet sell check", sellDue)
        return ok and due == true
    end

    local function hubRun()
        if not Motion.allowed() or Lock.yield("errand") or not on("sell") then return end
        local machine = "ChristmasRngPetMerchant"
        local pos = machinePos(machine)
        if not pos then return end
        local M = Mod.Machines
        if M and M.PreventOpen then pc(M.PreventOpen, machine) end
        local arrived = tp(pos) and Motion.wait(0.15)
        if arrived and not Lock.yield("errand") then Trace.read("Pet sell errand", sellRun) end
        if M and M.AllowOpen then pc(M.AllowOpen, machine) end
    end

    local function errandSweep()
        if not Lock.take("errand") then return end
        local ok, err = xpcall(function()
            Home.mark()
            local z = tonumber(P:GetAttribute("ChristmasRngZone")) or 1
            if z < 2 then
                local b = bestZone()
                if b >= 2 then z = b end
            end
            if z >= 2 and not leaveZone() then Home.back() return end
            if on("errands") and Motion.allowed() then hubRun() end
            if not Lock.yield("errand") then Home.back() end
        end, traceProblem)
        Lock.drop("errand")
        if not ok then note(err, "errands") Home.back() end
    end

    local Chest = {}
    Chest.retryAt = setmetatable({}, { __mode = "k" })
    Chest.visited = {}
    local chestFolder = Farm.breakables
    function Chest.rank(c)
        local event = Mod.Event
        if not event or not c or c.Parent ~= chestFolder or c:GetAttribute("BreakableClass") ~= "Chest" then return 0 end
        local owner = c:GetAttribute("OwnerUsername")
        if owner and owner ~= P.Name then return 0 end
        local id = c:GetAttribute("BreakableID")
        if not id then return 0 end
        local speed = Hub.rollSpeedZone
        if id == event.MEGA_CHEST then
            if not speed then return 2, 1 end
            return 0
        end
        if event.LUCK_CHESTS then
            for z, name in pairs(event.LUCK_CHESTS) do
                if id == name and (not speed or z == speed) then return 1, z end
            end
        end
        return 0
    end

    -- Never abandon damage in progress for another ordinary chest. On a
    -- fresh choice, all Luck chests have the same advertised dice reward.
    function Chest.pick(t)
        local best, rank, zone, expires, health = nil, 0, nil, math.huge, math.huge
        if Chest.target and (Chest.retryAt[Chest.target] or 0) <= t then
            rank, zone = Chest.rank(Chest.target)
            if rank == 2 then return Chest.target, rank, zone end
            if rank == 1 then best = Chest.target end
        end
        for _, c in pairs(Farm.chests) do
            if c == best or (Chest.retryAt[c] or 0) > t then continue end
            local score, z = Chest.rank(c)
            if score == 2 then return c, score, z end
            if score == 1 and (not best or best ~= Chest.target) then
                local untilAt = tonumber(P:GetAttribute("ChristmasRngLeavesAt" .. z)) or math.huge
                if untilAt <= 0 then untilAt = math.huge end
                local info = Chest.read(c)
                local hp = info and tonumber(info.health)
                if not validNumber(hp) or hp <= 0 then hp = math.huge end
                if not best or hp < health or (hp == health and untilAt < expires) then
                    best, rank, zone, expires, health = c, score, z, untilAt, hp
                end
            end
        end
        return best, rank, zone
    end

    function Chest.read(c)
        local api = Mod.ChestData
        if not api or type(api.Get) ~= "function" then return end
        local ok, info = pcall(api.Get, c.Name)
        if ok and type(info) == "table" and (not info.model or info.model == c) then return info end
    end

    function Chest.matches(info)
        local c = Chest.target
        if not c or type(info) ~= "table" then return false end
        if info.model then return info.model == c end
        return info.uid ~= nil and info.uid == (Chest.uid or c.Name)
    end

    function Chest.gone(info)
        if not Chest.matches(info) then return end
        -- Models can remain visible for the break animation after cleanup.
        Farm.focusChest = nil
        Chest.retryAt[Chest.target] = math.huge
        Clock.wake("travel")
    end

    function Chest.watch(api)
        Clock.listen("Chest destroyed", api.Destroyed, Chest.gone)
        Clock.listen("Chest cleanup", api.Cleanup, Chest.gone)
        Clock.listen("Chest damage", api.Damaged, function(info)
            if not Chest.hasHp and Chest.matches(info) then Chest.progressAt = now() end
        end)
        Clock.listen("Chest stage", api.StageChange, function(info)
            if Chest.matches(info) then Chest.progressAt = now() end
        end)
    end

    -- Use the countdown shown by the event. Visit each imminent spawn once,
    -- even if a streamed-out marker keeps its old timestamp for several ticks.
    function Chest.upcoming(t)
        if Hub.rollSpeedZone then return end
        if t < (status.nextChestCheck or 0) then return end
        status.nextChestCheck = t + 0.5
        local world, instance = Mod.World, Inst.Get()
        if not world or not instance or not instance.model then return end
        local serverNow = workspace:GetServerTimeNow()
        local things = workspace:FindFirstChild("__THINGS")
        local instances = things and things:FindFirstChild("Instances")
        local folder = instances and instances:FindFirstChild(instance.instanceID)
        local spawns = folder and folder:FindFirstChild(world.BREAKABLE_SPAWNS or "BREAKABLE_SPAWNS")
        local mega = spawns and world.MegaChestAnchor and world.MegaChestAnchor(spawns)
        for z = 1, #Mod.Event.ZONES do
            local due
            if z == 1 then
                due = mega and mega:GetAttribute("ChristmasRngNextAt")
            else
                due = P:GetAttribute("ChristmasRngNextAt" .. z)
            end
            if not validNumber(due) or due == Chest.visited[z] or due < serverNow - 1 or due > serverNow + 1 then continue end
            if z > 1 and (not Mod.InstanceZones or not Mod.InstanceZones.IsUnlocked(z)) then continue end
            local marker = z == 1 and mega or world.LuckChest and world.LuckChest(instance.model, z)
            if marker then return marker.Position, z, due end
        end
    end

    -- The event sets AutoTapMaxDistance to three times the ring radius.
    -- Stand just outside the model when possible, without leaving the ring.
    function Chest.approach(c, info, first)
        local attrs = info and info.clientAttributes
        local reach = type(attrs) == "table" and tonumber(attrs.ChristmasRngReach)
        if not validNumber(reach) or reach <= 0 then
            reach = (tonumber(c:GetAttribute("AutoTapMaxDistance")) or 0) / 3
        end
        if not first and (not validNumber(reach) or reach <= 0) then return true, false end
        local center = info and info.position
        if typeof(center) ~= "Vector3" then center = c:GetPivot().Position end
        local root = hrp()
        if not root then return false end
        local speed = Hub.rollSpeedZone
        if speed and not Buff.inside(speed, center) then return false end
        if not validNumber(reach) or reach <= 0 then return tp(center), true end
        Farm.focusChest, Farm.focusCenter, Farm.focusRange = c, center, reach
        local delta = root.Position - center
        local flat = Vector3.new(delta.X, 0, delta.Z)
        local distance = flat.Magnitude
        local radius = tonumber(c:GetAttribute("RadiusOverride")) or 0
        local offset = math.min(reach * 0.75, math.max(radius + 2, 4))
        if distance <= reach * 0.95 and distance + 0.25 >= math.min(radius, offset)
            and math.abs(delta.Y) <= 8 then return true, false end
        local side = distance > 0.01 and flat.Unit or Vector3.new(1, 0, 0)
        local landing = center + side * offset
        if speed and not Buff.inside(speed, landing) then landing = center end
        return tp(landing), true
    end

    function Chest.show(text)
        if Chest.message ~= text then
            Chest.message = text
            say(text)
        end
    end

    function Chest.reset(clear)
        Farm.focusChest = nil
        if clear then
            table.clear(Chest.retryAt)
            table.clear(Chest.visited)
        end
        if Chest.message and status.action == Chest.message then say("Ready") end
        Chest.message, Chest.target, Chest.uid, Chest.waitUntil = nil, nil, nil, nil
        Chest.hp, Chest.hasHp, Chest.maxHp, Chest.assigned, Chest.noticeUntil = nil, nil, nil, nil, nil
        Lock.chestPending, Lock.megaPending = false, nil
        Lock.drop("chest")
        if Chest.marked then
            if not inEvent() or Chest.character ~= P.Character then
                Chest.marked, Chest.character, Home.cf = false, nil, nil
            elseif Motion.allowed() then
                Chest.marked, Chest.character = false, nil
                Home.back()
            end
        end
    end

    function Chest.defer(c, untilAt, reason)
        Farm.focusChest = nil
        Chest.retryAt[c] = untilAt
        if Chest.pick(now()) then
            -- Hand off without returning home between consecutive chests.
            Clock.wake("travel")
        else
            Chest.reset()
            if reason then
                Chest.show(reason)
                Chest.noticeUntil = now() + 5
            end
        end
        return true
    end

    -- One travel job owns the trip. Only a lack of progress expires a live
    -- target. A long break that's still losing health keeps its pets.
    function Chest.tick(c, rank, zone)
        -- A station check may have yielded since the caller selected a chest.
        if Hub.rollSpeedZone and (rank ~= 1 or zone ~= Hub.rollSpeedZone) then return false end
        if not on("chest") or not Motion.allowed() or not inEvent() then Chest.reset() return false end
        local t = now()
        if Chest.noticeUntil and (c or t >= Chest.noticeUntil) then Chest.reset() end
        if not c and Chest.target then Chest.reset() return true end
        if not c and Chest.waitUntil then
            if t >= Chest.waitUntil then Chest.reset() end
            return true
        end
        Lock.chestPending, Lock.megaPending = c ~= nil, rank == 2 and c or nil
        if Lock.owner ~= "chest" then
            local marker, due
            if not c then
                marker, zone, due = Chest.upcoming(t)
                if not marker then return false end
            end
            if not Lock.take("chest") then return false end
            Home.mark()
            Chest.marked, Chest.character = true, P.Character
            if marker then
                if not tp(marker) then Chest.reset() return false end
                Chest.visited[zone], Chest.waitUntil = due, t + 3
                Chest.show("Waiting for chest")
                return true
            end
        end
        if not c then Chest.reset() return false end
        local first = c ~= Chest.target
        if not first and t < Chest.sampleAt then return true end
        if first and zone and zone > 1 and Mod.InstanceZones and not Mod.InstanceZones.IsUnlocked(zone) then
            return Chest.defer(c, t + 10)
        end
        local info = Chest.read(c)
        local hp = info and tonumber(info.health)
        if not validNumber(hp) then hp = nil end
        if info and info.isDeleted then return Chest.defer(c, math.huge) end
        if hp and hp <= 0 then return Chest.defer(c, t + 3) end
        if first then
            Farm.focusChest = nil
            Chest.target, Chest.waitUntil = c, nil
            Chest.uid, Chest.hp, Chest.maxHp, Chest.assigned = nil, nil, nil, nil
            Chest.progressAt, Chest.retarget, Chest.moveAt, Chest.displayAt = t, 0, 0, 0
        end
        Chest.sampleAt = t + 0.4
        if info then
            Chest.uid = info.uid or Chest.uid
            local maximum = tonumber(info.maxHealth)
            if validNumber(maximum) and maximum > 0 then Chest.maxHp = maximum end
        end
        -- An intermittent missing read must not turn the same HP value into
        -- apparent progress each time the data comes back.
        Chest.hasHp = hp ~= nil
        if hp then
            if not Chest.hp or hp < Chest.hp then Chest.progressAt = t end
            Chest.hp = hp
        end
        local idle = t - Chest.progressAt
        local name = rank == 2 and "Mega Chest" or "Luck chest"
        if idle >= (hp and 8 or 20) then
            local reason = hp and "No HP change" or "No health or damage updates"
            if Chest.assigned == 0 then reason ..= " · no pet targets set" end
            return Chest.defer(c, t + 10, name .. "  |  " .. reason .. " · retrying later")
        end
        if t >= Chest.moveAt then
            local ok, moved = Chest.approach(c, info, first)
            if not ok then
                if Hub.rollSpeedZone then return Chest.defer(c, t + 2) end
                Chest.reset()
                return false
            end
            Chest.moveAt = t + (moved and 2 or 0.8)
            if moved then Chest.retarget = 0 end
        end
        if t >= Chest.retarget then
            local assigned = Farm.SendPets({ c })
            if assigned ~= nil then Chest.assigned = assigned end
            Chest.retarget = t + (idle < 1 and not first and Chest.assigned ~= 0 and 3 or 1)
        end
        if t >= Chest.displayAt then
            local text = name
            if hp and Chest.maxHp then
                text ..= ("  |  %.1f%% HP"):format(math.clamp(100 * hp / Chest.maxHp, 0, 100))
            end
            if idle >= 2 then
                if zone and zone > 1 and P:GetAttribute("ChristmasRngStationOn" .. zone) == false then
                    text ..= "  |  Station inactive"
                elseif Chest.assigned == 0 then
                    text ..= "  |  No pet targets set"
                else
                    text ..= "  |  Checking damage"
                end
            end
            Chest.show(text)
            Chest.displayAt = t + 1
        end
        return true
    end

    -- Keep the original return point across a chest -> weather -> chest
    -- handoff. Returning from a local chest must never leave the speed zone.
    function Buff.takeTrip()
        if Home.cf and (not Chest.marked or Chest.character == P.Character) then
            Buff.origin = Buff.origin or Home.cf
        end
        Home.cf, Chest.marked, Chest.character = nil, false, nil
        Chest.reset()
    end

    function Buff.travel()
        -- Let the initial weather sample win over a visible hub chest. A
        -- failed or stalled module load must not freeze unrelated travel.
        if requested("followBuff") then
            local started = loading.Weather or loading.InstanceZones
            if started and now() - started < 2 then return true end
        end
        local z = Buff.destination()
        if not z and not Buff.tracking and not Buff.origin then return false end
        if Lock.owner and Lock.owner ~= "chest" then return true end
        local p = hrp()
        if not p or not Motion.allowed() then return true end
        if not z then
            local restore = Buff.character == P.Character and Buff.origin
            if restore then Buff.takeTrip() else Chest.reset() end
            Buff.origin, Buff.tracking, Buff.nextMove = nil, nil, 0
            if restore then Motion.set(p, restore) end
            say("Ready")
            return true
        end
        if Buff.tracking ~= z then
            Buff.takeTrip()
            Buff.tracking = z
        end
        if not Buff.inside(z) then
            if Chest.marked or Lock.owner == "chest" then Buff.takeTrip() end
            Buff.origin = Buff.origin or p.CFrame
            if now() >= Buff.nextMove then
                Buff.nextMove = now() + 1
                enterZone(z)
            end
            say("Moving to roll speed zone")
            return true
        end
        Buff.nextMove = 0
        if on("chest") and PotionCraft.windowOpen() == false then
            local chest, rank, zone = Chest.pick(now())
            if chest and zone == z and Chest.tick(chest, rank, zone) then return true end
        end
        if Chest.marked or Lock.owner == "chest" then Chest.reset() end
        say("Roll speed · " .. Mod.Event.ZONES[z].Name)
        return true
    end

    local spawnTask, deferTask = task.spawn, task.defer

    function Roll.reset()
        -- Replies from the previous run cannot change current roll tracking.
        Roll.generation += 1
        table.clear(Roll.idle)
    end

    local function cancelThread(thread)
        if thread and thread ~= coroutine.running() and type(task.cancel) == "function" then
            pcall(task.cancel, thread)
        end
    end

    function Roll.release(thread)
        if not Roll.active[thread] then return end
        Roll.active[thread] = nil
        Roll.inflight -= 1
    end

    function Roll.shutdown()
        if Roll.closed then return end
        Roll.closed = true
        Roll.generation += 1
        for thread in pairs(Roll.active) do cancelThread(thread) end
        for _, thread in ipairs(Roll.idle) do cancelThread(thread) end
        table.clear(Roll.active)
        table.clear(Roll.idle)
        -- A late reply after an unsupported/failed cancellation no longer owns
        -- a slot, so release() cannot decrement teardown accounting twice.
        Roll.inflight = 0
    end
    Hub.stopRollPool = Roll.shutdown

    function Roll.recoverMemory(problem)
        if type(problem) == "string" and problem:lower():find("not enough memory", 1, true) then
            -- Ordinary rejected requests and dispatch errors retry next frame.
            Roll.memoryPauseUntil = now() + 2
        end
    end

    function Roll.invoke(epoch, generation, current, custom)
        if epoch ~= Clock.epoch or generation ~= Roll.generation or not controlsActive()
            or Inst.Get() ~= current then return end
        if not cfg.roll and not (cfg.sledAuto and current.instanceID == "NightSled") then return end
        if custom then
            if not Mod.Raid or not Mod.Raid.Active() then return end
            return current:InvokeCustom(custom)
        end
        if not cfg.roll then return end
        if current.instanceID == "NightSled" and Mod.Raid and Mod.Raid.Active() then return end
        return Network.Invoke("QW_Tick")
    end

    function Roll.request(epoch, generation, current, custom)
        local ok, accepted, reason, extra = xp(Roll.invoke, traceProblem, epoch, generation, current, custom)
        Roll.release(coroutine.running())
        if epoch ~= Clock.epoch or generation ~= Roll.generation or not controlsActive() then return end
        if not ok then
            local t = now()
            Roll.recoverMemory(accepted)
            if t >= (Roll.reportAt or 0) then
                Roll.reportAt = t + 10
                note(accepted, nil, "Roll request")
            end
        elseif not custom and GoldBell.enabled() then
            GoldBell.rollFinished(ok, accepted, reason, extra)
        end
    end

    function Roll.worker(epoch, generation, current, custom)
        while true do
            Roll.request(epoch, generation, current, custom)
            local reusable = not Roll.closed and epoch == Clock.epoch and generation == Roll.generation and running()
            -- A parked coroutine must not retain the previous instance or its
            -- request arguments. Only completed calls reach this idle list.
            epoch, generation, current, custom = nil, nil, nil, nil
            if not reusable or #Roll.idle >= 16 then return end
            Roll.idle[#Roll.idle + 1] = coroutine.running()
            epoch, generation, current, custom = coroutine.yield()
        end
    end

    function Roll.dispatch(epoch, generation, current, custom)
        if Roll.closed then return end
        local worker = table.remove(Roll.idle) or coroutine.create(Roll.worker)
        Roll.active[worker] = true
        Roll.inflight += 1
        local scheduled, problem = pcall(spawnTask, worker, epoch, generation, current, custom)
        if not scheduled then
            Roll.release(worker)
            cancelThread(worker)
            error(problem, 0)
        end
    end

    local function rollTick()
        if Roll.closed or not controlsActive() then return end
        if Roll.memoryPauseUntil then
            if now() < Roll.memoryPauseUntil then return end
            Roll.memoryPauseUntil = nil
        end
        local current = Inst.Get()
        if not current then return end
        local custom
        if current.instanceID == "NightSled" then
            if not cfg.roll and not cfg.sledAuto then return end
            if not Mod.Raid then return end
            if Mod.Raid.Active() then
                if not Mod.SledRaidRules then return end
                custom = Mod.SledRaidRules.NET.Roll
            end
        end
        if not custom then
            if not cfg.roll then return end
            local eggId = Mod.Event and Mod.Event.EGG or "ChristmasRng"
            local definition = Mod.EggDirectory and rawget(Mod.EggDirectory, eggId)
            if not definition then return end
            if current.instanceID ~= definition.InstanceId
                and not table.find(definition.AlsoInstances or {}, current.instanceID) then return end
        end
        if Roll.inflight >= MAX_ROLL_BACKLOG then return end
        Roll.dispatch(Clock.epoch, Roll.generation, current, custom)
    end

    local function createNightSledAutomation(host)
        local cfg, mods, call = host.cfg, host.modules, host.call
        local self = { message = "Sled automation off", nextVisitAt = 0, nextBoostAt = 0 }
        local run, raid, source
        local savedAuto, ownsAuto = nil, false
        local cachedSleds

        local function finite(value)
            return type(value) == "number" and value == value and math.abs(value) < math.huge
        end

        local function read(fn, ...)
            if type(fn) ~= "function" then return nil end
            local ok, value = call(fn, ...)
            if ok then return value end
            return nil
        end

        local function features()
            if source ~= mods.SledClient then
                source, run, raid, cachedSleds = mods.SledClient, nil, nil, nil
            end
            if source and type(source.Feature) == "function" then
                run = run or read(source.Feature, "Run")
                raid = raid or read(source.Feature, "Raid")
            end
            return run, raid
        end

        local function instance()
            return read(host.currentInstance)
        end

        function self.inside()
            local current = instance()
            local id = mods.SledTypes and mods.SledTypes.INSTANCE or "NightSled"
            return current ~= nil and current.instanceID == id
        end

        function self.observeRide(rolls)
            local commands = mods.Raid or raid
            if not commands then return nil end
            local riding = read(commands.Active) == true
            local ride = self.rideStats
            if riding then
                local id = self.statsRideId
                if not ride or not ride.active or (id ~= nil and ride.id ~= nil and ride.id ~= id) then
                    ride = { id = id, active = true }
                    self.rideStats = ride
                end
                ride.id = ride.id or id
                local smashed = read(commands.Hud)
                if finite(smashed) and smashed >= 0 then
                    ride.smashed, ride.smashSource = math.floor(smashed), "hud"
                end
                if finite(rolls) and rolls >= 0 then
                    if not ride.firstRolls or rolls < ride.lastRolls then ride.firstRolls = rolls end
                    ride.lastRolls = rolls
                end
            else
                local result = read(commands.Result)
                if ride then ride.active = false end
                local id = ride and ride.id or self.statsRideId
                -- The HUD can predict a pass the server later rejects. Only a
                -- result for the observed ride confirms its final smash count.
                if type(result) == "table" and id ~= nil and result.Id == id then
                    local smashed = tonumber(result.Smashed)
                    if finite(smashed) and smashed >= 0 then
                        ride = ride or { id = id, active = false }
                        ride.smashed, ride.smashSource = math.floor(smashed), "result"
                        self.rideStats = ride
                    end
                end
            end
            if ride then
                local delta = ride.firstRolls and ride.lastRolls - ride.firstRolls
                return ride.smashed, delta, ride.active, ride.smashSource
            end
            return nil
        end

        function self.busy()
            features()
            return (run and read(run.Launching) == true)
                or (raid and (read(raid.Active) == true or read(raid.Waiting) == true
                    or read(raid.Rescuing) == true)) or false
        end

        local function state()
            features()
            local value = run and read(run.State)
            if type(value) == "table" then return value end
            local current = instance()
            if not current or not mods.SledTypes then return nil end
            if self.stateContext ~= current then
                self.stateContext, self.cachedState, self.stateAt = current, nil, 0
            end
            if host.now() >= (self.stateAt or 0) then
                self.stateAt = host.now() + 3
                local reply = read(current.InvokeCustom, current, mods.SledTypes.NET.State)
                if type(reply) == "table" then self.cachedState = reply end
            end
            return self.cachedState
        end

        local function setAuto(value)
            if not run or type(run.SetAuto) ~= "function" then return false end
            local ok = call(run.SetAuto, value)
            return ok
        end

        function self.syncNight(best)
            local night = mods.SledNight
            if not night or not finite(best) or best < 1 then return end
            -- The game can set a night for a particular launch or lobby.
            if read(night.Dialed) then return end
            local selected = tonumber(cfg.sledNight) or 0
            local chosen = selected > 0 and selected or best
            chosen = math.clamp(math.floor(chosen), 1, math.floor(best))
            if read(night.Night) ~= chosen then call(night.SetNight, chosen, best) end
        end

        function self.tuneLaunch(enabled)
            local saved = self.launchTuning
            if saved and (not enabled or saved.module ~= run) then
                for key, entry in pairs(saved.values) do
                    call(function()
                        if saved.module[key] == entry.applied then saved.module[key] = entry.original end
                    end)
                end
                self.launchTuning = nil
            end
            if not enabled or not run or self.launchTuning then return end
            saved = { module = run, values = {} }
            self.launchTuning = saved
            for key, value in pairs({ COUNTDOWN = 0, AUTO_DELAY = math.huge }) do
                local original = run[key]
                if type(original) == "number" and call(function() run[key] = value end) then
                    saved.values[key] = { original = original, applied = value }
                end
            end
        end

        function self.syncNativeRoll()
            local rules, player = mods.SledRaidRules, host.player
            if not rules or not player or type(player.GetAttribute) ~= "function" then return end
            local desired = cfg.roll == true or cfg.sledAuto == true
            if player:GetAttribute(rules.AUTO_ATTRIBUTE) == desired or self.rollSyncBusy
                or host.now() < (self.nextRollSyncAt or 0) then return end
            self.nextRollSyncAt, self.rollSyncBusy = host.now() + 1, true
            if self.nativeRollOriginal == nil then
                self.nativeRollOriginal = player:GetAttribute(rules.AUTO_ATTRIBUTE) == true
            end
            task.spawn(function()
                local current = instance()
                if host.currentHub() and host.controlsActive() and self.inside() and current then
                    call(current.InvokeCustom, current, rules.NET.Auto, desired)
                end
                self.rollSyncBusy = false
            end)
        end

        local function acquireAuto()
            if not run or type(run.Auto) ~= "function" then return false end
            self.tuneLaunch(true)
            local ok, value = call(run.Auto)
            if not ok then return false end
            if not ownsAuto then savedAuto = value == true end
            if value ~= true then
                if host.now() < (self.autoRetryAt or 0) then return false end
                self.autoRetryAt = host.now() + 2
                setAuto(true)
                if read(run.Auto) ~= true then return false end
            end
            ownsAuto = true
            return true
        end

        function self.keepInside()
            local deck = mods.SledDeck
            if self.returnHook or not deck or type(deck.Return) ~= "function"
                or type(host.hook) ~= "function" then return end
            local record = { target = deck.Return }
            record.original = host.hook(record.target, function(...)
                if cfg.sledAuto and host.merchantPending and host.merchantPending()
                    and self.busy() == false then
                    return record.original(...)
                end
                if cfg.sledAuto and host.currentHub() and self.inside() then
                    self.nextLaunchAt = host.now() + 1
                    self.message = "Sled | Retrying launch here"
                    return
                end
                return record.original(...)
            end)
            self.returnHook = record
        end

        function self.restoreReturn()
            if self.changedIntent then
                if self.changedIntent.intent == "ride" then self.changedIntent.intent = "boss" end
                self.changedIntent = nil
            end
            local record = self.returnHook
            if not record then return end
            local ok = call(host.hook, record.target, record.original)
            if ok then self.returnHook = nil end
        end

        function self.dismissSummary()
            if not cfg.sledAuto or not host.controlsActive() or not self.inside() then return false end
            local tabs = mods.Tabs
            if not tabs or read(tabs.IsOpen, "NightSledSummary") ~= true then return false end
            local ok = call(tabs.CloseTab)
            if ok and read(tabs.IsOpen, "NightSledSummary") ~= true then
                self.nextLaunchAt = 0
                return true
            end
            return false
        end

        function self.launchHere()
            local t = host.now()
            self.dismissSummary()
            if host.merchantPending and host.merchantPending() then
                self.message = "Sled | Merchant trip after this ride"
                return
            end
            if self.busy() or t < (self.nextLaunchAt or 0) then return end
            local current = instance()
            local deck = mods.SledDeck
            if not current or not deck then return end
            if read(deck.FromDeck) ~= true then
                local boss = mods.SledClient and read(mods.SledClient.Feature, "Boss")
                if boss and read(boss.Active) == true then
                    self.message = "Sled | Waiting for Evil Santa"
                    return
                end
                local values = host.upvalues and read(host.upvalues, deck.Intent)
                for _, value in pairs(type(values) == "table" and values or {}) do
                    if type(value) == "table" and value.intent == "boss" and typeof(value.cframe) == "CFrame" then
                        value.intent = "ride"
                        self.changedIntent = value
                        break
                    end
                end
                if read(deck.FromDeck) ~= true then
                    self.message = "Sled | Waiting for ride entry"
                    return
                end
            end
            if read(run.AtLaunchPad) ~= true then
                local world = mods.SledWorld
                local pad = world and read(world.LaunchPad, current.model)
                local character = host.player.Character
                local root = character and character:FindFirstChild("HumanoidRootPart")
                if not pad or not root then self.message = "Sled | Loading launch circle" return end
                local delta = root.Position - pad.Position
                local offCircle = Vector3.new(delta.X, 0, delta.Z).Magnitude > 5 or math.abs(delta.Y) > 10
                if offCircle and host.moveTo and (not host.motionAllowed or host.motionAllowed()) then
                    self.nextLaunchAt = t + 0.5
                    host.moveTo(pad.Position + Vector3.new(0, pad.Size.Y / 2, 0))
                    self.message = "Sled | Moving to launch circle"
                    return
                end
                if read(run.AtLaunchPad) ~= true then
                    self.message = "Sled | Waiting for launch readiness"
                    return
                end
            end
            local saved = read(run.State)
            if type(saved) == "table" then self.syncNight(tonumber(saved.RaidNight)) end
            if not acquireAuto() then self.message = "Sled | Enabling Auto Ride" return end
            self.nextLaunchAt = 0
            call(run.PressLaunch)
            self.message = "Sled | Launching"
        end

        function self.stop()
            self.tuneLaunch(false)
            if self.nativeRollOriginal ~= nil then
                local original = self.nativeRollOriginal
                self.nativeRollOriginal = nil
                local current = instance()
                local rules = mods.SledRaidRules
                if current and rules and self.inside() then call(current.InvokeCustom, current, rules.NET.Auto, original) end
            end
            -- Restore the user's prior built-in Auto Ride choice only while we own it.
            if ownsAuto and run and read(run.Auto) == true and savedAuto == false then
                setAuto(false)
            end
            ownsAuto, savedAuto = false, nil
            self.autoRetryAt = nil
        end

        function self.step()
            local inside = self.inside()
            if cfg.sledAuto then self.keepInside() else self.restoreReturn() end
            if inside then self.pendingEntry = nil end
            if inside or self.transitionUntil and host.now() >= self.transitionUntil then
                self.transitionUntil = nil
            end
            if (inside and not host.controlsActive()) or (not inside and not host.active()) then
                self.stop()
                return
            end
            if not (cfg.sledAuto or cfg.sledUpgrades
                or cfg.sledEquipBest or cfg.sledBuyBest or cfg.sledCoinsPotion or cfg.sledGiga) then
                self.stop()
                self.message = "Sled automation off"
                return
            end
            features()
            if not run or not raid then self.message = "Waiting for sled modules" return end
            if not cfg.sledAuto then self.stop() end
            if not self.inside() then
                self.message = cfg.sledAuto and (self.entryMessage or "Waiting for sled visit") or "Sled ready"
                return
            end
            self.entryMessage = nil
            if cfg.sledAuto then self.syncNativeRoll() end
            if cfg.sledAuto then self.dismissSummary() end
            if cfg.sledAuto then acquireAuto() end
            local activeRide = read(raid.Active) == true
            if cfg.sledAuto and not activeRide then
                local current = read(run.State)
                if type(current) == "table" then self.syncNight(tonumber(current.RaidNight)) end
                self.launchHere()
            end
            if activeRide and mods.RideItems and host.now() >= (self.nextItemAt or 0)
                and (cfg.sledCoinsPotion or cfg.sledGiga) then
                self.nextItemAt = host.now() + 1
                local choices = read(mods.RideItems.Choices)
                local activeMega = false
                for _, choice in ipairs(type(choices) == "table" and choices or {}) do
                    if choice.Big and (tonumber(choice.Charges) or 0) > 0 then activeMega = true break end
                end
                local pending = self.pendingItem
                if pending then
                    local confirmed = false
                    for _, choice in ipairs(type(choices) == "table" and choices or {}) do
                        if choice.Key == pending.key and ((tonumber(choice.Left) or 0) > (pending.left or 0) + 0.5
                            or (tonumber(choice.Charges) or 0) > 0
                            or (tonumber(choice.Count) or 0) < pending.count) then confirmed = true break end
                    end
                    if confirmed or host.now() - pending.at >= 15 then
                        self.pendingItem = nil
                        self.itemNotBefore = self.itemNotBefore or {}
                        self.itemNotBefore[pending.key] = host.now() + (confirmed and 15 or 60)
                    end
                else
                    local giga = mods.LuckyDice and mods.LuckyDice.Numbers.IDS.Giga
                    for _, key in ipairs({ giga or "", "MoreCoins" }) do
                        if self.pendingItem then break end
                        for _, choice in ipairs(type(choices) == "table" and choices or {}) do
                            local selected = cfg.sledCoinsPotion and key == "MoreCoins"
                                or cfg.sledGiga and key == giga and not activeMega
                            if choice.Key == key and selected and (tonumber(choice.Count) or 0) > 0
                                and host.now() >= (self.itemNotBefore and self.itemNotBefore[key] or 0)
                                and (tonumber(choice.Left) or 0) <= 0
                                and (tonumber(choice.Charges) or 0) <= 0 then
                                self.pendingItem = { at = host.now(), key = key, count = choice.Count,
                                    left = tonumber(choice.Left) or 0 }
                                call(mods.RideItems.Use, choice)
                                break
                            end
                        end
                    end
                end
            end
            if activeRide then
                local nextGate = read(raid.Next)
                self.message = type(nextGate) == "table" and ("Sled | " .. tostring(nextGate.Name))
                    or "Sled | Riding"
            elseif read(run.Launching) then
                self.message = "Sled | Starting ride"
            elseif not cfg.sledAuto then
                self.message = "Sled | Waiting for next ride"
            end
        end

        local function availableCoins()
            local amount = host.spendableCoins and host.spendableCoins()
            if not finite(amount) then return 0 end
            return math.max(0, amount - math.max(0, tonumber(cfg.sledKeepCoins) or 0))
        end

        local function upgradeEligible(definition, current)
            local tier = read(mods.EventUpgrades.GetTier, definition)
            if not finite(tier) or type(definition.TierPowers) ~= "table"
                or tier >= #definition.TierPowers then return nil end
            tier = math.floor(tier) + 1
            local rules = mods.SledRaidRules
            if rules and type(rules.UPGRADES) == "table" and table.find(rules.UPGRADES, definition._id) then
                local requirements = rules.UPGRADE_SANTAS
                if type(requirements) ~= "table" then return nil end
                local needed = requirements[tier] or requirements[#requirements]
                if not finite(needed) or (tonumber(current.Santas) or 0) < needed then return nil end
            end
            local cost = read(mods.SledUpgrades.Cost, definition, tier)
            if not cost then return nil end
            local amount = read(cost.GetAmount, cost)
            local owned = read(cost.CountExact, cost)
            if not finite(amount) or amount < 0 or not finite(owned) or owned < amount
                or amount > availableCoins() then return nil end
            return amount, tier
        end

        local function bestOwned(current)
            if not mods.SledSleds then return nil end
            if not cachedSleds then
                cachedSleds = {}
                local list = read(mods.SledSleds.List)
                for _, id in ipairs(type(list) == "table" and list or {}) do
                    local definition = read(mods.SledSleds.Get, id)
                    if type(definition) == "table" and type(definition.Id) == "string"
                        and finite(definition.Speed) then cachedSleds[#cachedSleds + 1] = definition end
                end
                table.sort(cachedSleds, function(a, b)
                    if a.Speed ~= b.Speed then return a.Speed > b.Speed end
                    return a.Id < b.Id
                end)
            end
            for _, sled in ipairs(cachedSleds) do
                if sled.Id == "Classic" or table.find(current.Sleds or {}, sled.Id) then return sled end
            end
        end

        local function machinePosition(name, current)
            -- SledShop builds fallback pads outside the instance model in workspace.
            local node = current.model and current.model:FindFirstChild(name, true)
            local folder = workspace:FindFirstChild("ChristmasRngSledShop")
            node = node or folder and folder:FindFirstChild(name)
            if not node then return nil end
            local part = node:IsA("BasePart") and node
                or node:FindFirstChild("Pad", true) or node:FindFirstChildWhichIsA("BasePart", true)
            return part and part:IsA("BasePart") and part.Position or nil
        end

        local function launchReady(closeSelector)
            if mods.Variables and mods.Variables.IsUsingCannon then return false, "Waiting for cannon" end
            if host.instanceBusy and read(host.instanceBusy) == true then return false, "Waiting for travel" end
            if mods.Tabs and read(mods.Tabs.IsOpen) then
                local launchTab = mods.SledNight and mods.SledNight.TAB
                if not launchTab or not read(mods.Tabs.IsOpen, launchTab) then
                    return false, "Close the open game panel to launch"
                end
                if not closeSelector then return true end
                local ok = call(mods.Tabs.CloseTab)
                if not ok or read(mods.Tabs.IsOpen) then return false, "Waiting for the sled selector to close" end
            end
            return true
        end

        function self.nextVisit()
            if host.merchantPending and host.merchantPending() then return nil end
            if not host.active() or self.inside() or self.busy() or host.now() < self.nextVisitAt then return nil end
            local current = instance()
            if not current or not mods.SledTypes then return nil end
            local shopping = cfg.sledUpgrades or cfg.sledEquipBest or cfg.sledBuyBest
            local names = mods.SledWorld and mods.SledWorld.NAMES
            local currentState = shopping and type(names) == "table" and not self.rideNext and state()
            local function plan(kind, position, payload)
                if not position then return nil end
                self.nextVisitAt = host.now() + 5
                return { kind = kind, position = position, payload = payload,
                    instance = current, character = host.player.Character, expires = host.now() + 10 }
            end
            if currentState and not self.rideNext then
                local best = bestOwned(currentState)
                if cfg.sledEquipBest and best and best.Id ~= currentState.Sled then
                    local visit = plan("equip", machinePosition(names.MERCHANT_MACHINE, current), best.Id)
                    if visit then return visit end
                end
                if cfg.sledUpgrades and mods.EventUpgrades and mods.UpgradeDirectory and mods.SledUpgrades then
                    local selected, price
                    for _, id in ipairs(mods.SledUpgrades.Tracks or {}) do
                        local definition = rawget(mods.UpgradeDirectory, id)
                        local amount = definition and upgradeEligible(definition, currentState)
                        if amount and (not price or amount < price) then selected, price = definition, amount end
                    end
                    if selected then
                        local visit = plan("upgrade", machinePosition(names.UPGRADE_MACHINE, current), selected)
                        if visit then return visit end
                    end
                end
                if cfg.sledBuyBest and best and mods.SledUpgrades then
                    for _, sled in ipairs(cachedSleds or {}) do
                        local price = read(mods.SledUpgrades.SledPrice, sled)
                        if sled.Speed > best.Speed and (tonumber(currentState.Level) or 0) >= (tonumber(sled.UnlockLevel) or math.huge)
                            and not table.find(currentState.Sleds or {}, sled.Id)
                            and finite(price) and price <= availableCoins() then
                            local visit = plan("buy", machinePosition(names.MERCHANT_MACHINE, current), sled.Id)
                            if visit then return visit end
                        end
                    end
                end
            end
            if cfg.sledAuto and mods.SledDeck then
                local ok, eligible = call(host.canEnter, mods.SledTypes.INSTANCE)
                if not ok or not eligible then
                    self.entryMessage, self.nextVisitAt = "Sled | Entry unavailable", host.now() + 5
                    return nil
                end
                local ready, reason = launchReady(false)
                if not ready then
                    self.entryMessage, self.nextVisitAt = "Sled | " .. reason, host.now() + 2
                    return nil
                end
                local character = host.player.Character
                local root = character and character:FindFirstChild("HumanoidRootPart")
                if root then return plan("ride", root.Position) end
                self.entryMessage = "Sled | Waiting for character"
            end
            self.nextVisitAt = host.now() + 10
            return nil
        end

        function self.performVisit(plan, origin)
            local current = instance()
            local character = host.player.Character
            local root = character and character:FindFirstChild("HumanoidRootPart")
            if not host.active() or current ~= plan.instance or character ~= plan.character
                or host.now() > plan.expires or not root or (root.Position - plan.position).Magnitude > 15 then
                return false, "Sled visit cancelled"
            end
            if plan.kind == "ride" then
                if not cfg.sledAuto or not mods.SledDeck then return false end
                local ok, eligible = call(host.canEnter, mods.SledTypes.INSTANCE)
                if not ok or not eligible then return false, "Sled | Entry unavailable" end
                local ready, reason = launchReady(true)
                if not ready then return false, "Sled | " .. reason end
                if not host.active() or instance() ~= current or host.player.Character ~= character then return false end
                features()
                local saved = run and read(run.State)
                local selected = tonumber(cfg.sledNight) or 0
                local best = type(saved) == "table" and tonumber(saved.RaidNight)
                    or math.max(1, selected)
                self.syncNight(best)
                self.keepInside()
                if not acquireAuto() then return false, "Sled | Enabling Auto Ride" end
                local accepted, result = call(mods.SledDeck.Enter, "ride", origin)
                if accepted and result == true then
                    self.nextVisitAt, self.rideNext = host.now() + 10, nil
                    self.nextLaunchAt = host.now() + 3
                    return true, "Sled | Entering", true
                end
                self.stop()
                self.nextVisitAt = host.now() + 3
                return false, "Sled | Game did not start travel"
            end
            if cfg.sledAuto then self.rideNext = true end
            local currentState = state()
            if not currentState or self.busy() then return false end
            if plan.kind == "upgrade" then
                if not cfg.sledUpgrades or not upgradeEligible(plan.payload, currentState) then return false end
                local ok, result, reason = call(mods.EventUpgrades.Purchase, plan.payload)
                return ok and result == true, reason
            end
            local id, action = plan.payload
            if plan.kind == "equip" and cfg.sledEquipBest
                and (id == "Classic" or table.find(currentState.Sleds or {}, id)) then
                action = mods.SledTypes.NET.EquipSled
            elseif plan.kind == "buy" and cfg.sledBuyBest then
                local definition = read(mods.SledSleds.Get, id)
                local price = definition and read(mods.SledUpgrades.SledPrice, definition)
                if not definition or not finite(price) or price > availableCoins()
                    or (tonumber(currentState.Level) or 0) < (tonumber(definition.UnlockLevel) or math.huge) then return false end
                action = mods.SledTypes.NET.BuySled
            end
            if not action then return false end
            local ok, result, reason = call(current.InvokeCustom, current, action, id)
            return ok and result == true, reason
        end

        return self
    end

    local function createChristmasExtras(host)
        local extra = { bossNext = 0, tradeNext = 0, mittenNext = 0 }
        local cfg, call = host.cfg, host.call

        local function finite(value)
            return type(value) == "number" and value == value and math.abs(value) < math.huge
        end

        local function say(kind, text)
            if host.onStatus then host.onStatus(kind, text) end
        end

        local function switch(key, value)
            cfg[key] = value
            if host.changed then host.changed(key, value) end
        end

        local function busy()
            return host.busy and host.busy() == true
        end

        function extra.bossStep()
            if cfg.bossJoin ~= true or not host.enabled() then return 3 end
            local t = host.clock()
            if t < extra.bossNext then return extra.bossNext - t end
            extra.bossNext = t + 2
            if not host.inChristmas() or busy() then return 2 end
            local m = host.mods()
            if not m.Deck or not m.BossGate or not m.Raid then
                say("boss", "Waiting for boss data")
                return 3
            end
            local activeOK, active = call(m.Raid.Active)
            local waitingOK, waiting = call(m.Raid.Waiting)
            local holdingOK, holding = call(m.Raid.Holding)
            local deckOK, deckHolding = call(m.Deck.Holding)
            if not activeOK or not waitingOK or not holdingOK or not deckOK then return 3 end
            if active or waiting or holding or deckHolding then return 2 end
            local openOK, open = call(m.BossGate.IsOpen)
            if not openOK or open ~= true then
                say("boss", "Waiting for Evil Santa")
                return 3
            end
            local origin = host.origin()
            if typeof(origin) ~= "CFrame" then return 2 end
            local darkOK, dark = call(m.BossGate.IsDark)
            if not darkOK or not host.enabled() or not host.inChristmas() or busy() then return 2 end
            extra.bossNext = t + 10
            local ok, accepted = call(m.Deck.Enter, "boss", origin, dark == true)
            if ok and accepted == true and host.onBossEntry then host.onBossEntry() end
            say("boss", ok and accepted == true and "Joining Evil Santa" or "Waiting for gate travel")
            return 3
        end

        -- Only selected UIDs are ever candidates. Names and "all Huge" discovery do
        -- not grant permission to consume any pet outside this list.
        local function selectedUIDs(value)
            if type(value) ~= "string" or #value > 8192 then return nil end
            local list, seen = {}, {}
            for uid in value:gmatch("[^,%s;]+") do
                if seen[uid] or #list >= 200 then return nil end
                seen[uid] = true
                list[#list + 1] = uid
            end
            return #list > 0 and list or nil
        end

        function extra.tradeStep()
            if cfg.elfTradeSelected ~= true or not host.enabled() then return 5 end
            local t = host.clock()
            if t < extra.tradeNext then return extra.tradeNext - t end
            extra.tradeNext = t + 5
            if not host.inChristmas() or busy() then return 5 end
            local m = host.mods()
            if not m.Trader or not m.TraderUtil or not m.TraderStand then
                say("trader", "Waiting for Elf Trader data")
                return 5
            end
            local mode = cfg.elfTradeMode
            if mode ~= "Trade" and mode ~= "Roll" then
                say("trader", "Choose Trade or Workshop Roll")
                return 5
            end
            local ids = selectedUIDs(cfg.elfTradeUIDs)
            if not ids then
                say("trader", "Select explicit pet UIDs")
                return 5
            end
            local stateOK, state = call(m.Trader.State)
            if not stateOK or type(state) ~= "table" or state.Open ~= true then
                say("trader", "Elf Trader closed")
                return 5
            end
            if mode == "Roll" then
                local cost, tokens, left = tonumber(state.RollCost), tonumber(state.Tokens), tonumber(state.RollsLeft)
                local keep = math.max(0, math.floor(tonumber(cfg.elfTokensKeep) or 0))
                local oddsOK, odds = call(m.Trader.Odds)
                if not finite(cost) or cost < 1 or cost % 1 ~= 0 or #ids ~= cost
                    or not finite(tokens) or tokens <= keep or not finite(left) or left < 1
                    or not oddsOK or type(odds) ~= "table" then
                    say("trader", "Check exact pet count, token reserve and daily roll limit")
                    return 5
                end
            else
                local left, rate = tonumber(state.TradesLeft), tonumber(state.Rate)
                if not finite(left) or #ids > left or not finite(rate) or rate < 1 then
                    say("trader", "Trade unavailable or daily limit reached")
                    return 5
                end
            end
            local allOK, all = call(m.Trader.Huges)
            if not allOK or type(all) ~= "table" then return 5 end
            for _, uid in ipairs(ids) do
                local pet = all[uid]
                if not pet then
                    say("trader", "A selected UID is unavailable")
                    return 5
                end
                local refusalOK, reason = call(m.Trader.Refusal, pet)
                if not refusalOK or reason ~= nil then
                    say("trader", type(reason) == "string" and reason or "Selected pet is not eligible")
                    return 5
                end
            end
            local serialOK, low = call(m.Trader.LowSerials, ids)
            if not serialOK or type(low) ~= "table" or #low > 0 then
                say("trader", "Low serial pets are protected")
                return 5
            end
            -- Respect the ordinary interaction range; this helper never travels to
            -- the trader or interrupts a ride in order to spend pets.
            local spotOK, spot = call(m.TraderStand.Spot)
            local origin = host.origin()
            if not spotOK or typeof(spot) ~= "CFrame" or typeof(origin) ~= "CFrame"
                or (origin.Position - spot.Position).Magnitude > 14 then
                say("trader", "Visit the Elf Trader with the selected pets")
                return 5
            end
            if not host.enabled() or not host.inChristmas() or busy() then return 5 end
            -- One explicitly selected batch, including an uncertain reply, disarms
            -- the control. Re-enabling is a new user choice; there is no retry loop.
            switch("elfTradeSelected", false)
            local fn = mode == "Roll" and m.Trader.Roll or m.Trader.Trade
            local ok, accepted, reason = call(fn, ids, {})
            say("trader", ok and accepted == true and "Selected trade completed"
                or type(reason) == "string" and reason or "Trade unconfirmed; check inventory")
            return 5
        end

        function extra.mittensStep()
            if cfg.autoMittens ~= true or not host.enabled() then return 2 end
            local t = host.clock()
            if t < extra.mittenNext then return extra.mittenNext - t end
            extra.mittenNext = t + 1
            local m = host.mods()
            if not m.Raid or not m.Mittens or not m.ConsumableItem or not m.Consumables
                or type(host.mittenCharges) ~= "function" then
                say("mittens", "Waiting for mitten effect data")
                return 2
            end
            local activeOK, riding = call(m.Raid.Active)
            if not activeOK or riding ~= true then return 2 end
            local countOK, count = pcall(host.mittenCharges)
            if not countOK or not finite(count) or count < 0 then return 2 end
            if count > 0 then
                extra.mittenPending = nil
                say("mittens", "Rescue Mittens ready")
                return 2
            end
            if extra.mittenPending then
                if t - extra.mittenPending < 20 then return 1 end
                switch("autoMittens", false)
                extra.mittenPending = nil
                say("mittens", "Activation unconfirmed; check effects before re-enabling")
                return 2
            end
            local tier = tonumber(cfg.mittenTier)
            if tier ~= 1 and tier ~= 2 then return 2 end
            local keep = math.max(0, math.floor(tonumber(cfg.mittensKeep) or 0))
            local uid, best, total = nil, 0, 0
            for key, row in pairs(host.inventory("Consumable") or {}) do
                if type(row) == "table" and row.id == m.Mittens.ID
                    and tonumber(row.tn or row.Tier or row.tier or 1) == tier then
                    local amount = tonumber(row._am or 1)
                    if finite(amount) and amount > 0 then
                        total += amount
                        if amount > best then uid, best = key, amount end
                    end
                end
            end
            if not uid or total <= keep then
                say("mittens", "No selected mittens above reserve")
                return 2
            end
            local itemOK, item = call(m.ConsumableItem.Get, m.ConsumableItem, uid)
            if not itemOK or not item or not host.enabled() then return 2 end
            local checkOK, latest = pcall(host.mittenCharges)
            if not checkOK or not finite(latest) or latest ~= 0 then return 2 end
            extra.mittenPending = t
            local ok, accepted, reason = call(m.Consumables.Consume, item, 1)
            if ok and accepted == false then
                extra.mittenPending = nil
                extra.mittenNext = t + 15
            end
            say("mittens", ok and accepted == false and (type(reason) == "string" and reason or "Mittens rejected")
                or "Confirming Rescue Mittens")
            return 1
        end

        return extra
    end

    Sled = createNightSledAutomation({
        cfg = cfg, modules = Mod, player = P, call = pc, now = now,
        currentInstance = Inst.Get, canEnter = Inst.DoesMeetRequirement, active = active,
        controlsActive = controlsActive,
        instanceBusy = Inst.IsBusy,
        currentHub = running, hook = hookfunction, upvalues = debug.getupvalues,
        merchantPending = function() return Merchant and Merchant.blocksSled() end,
        motionAllowed = function() return Motion.owner == nil end,
        moveTo = function(position)
            local ok, moved = Motion.worker(function()
                return controlsActive() and cfg.sledAuto and Sled.inside() and not Sled.busy()
            end, function() return tp(position) end)
            return ok and moved == true
        end,
        spendableCoins = function() return math.max(0, (coins() or 0) - (Dice.reserveCoins or 0)) end,
    })
    Merchant = {
        id = "ChristmasRngDiceMerchant", pending = false, nextCheck = 0,
        message = "Waiting for dice restock", offersSeed = nil, offers = nil,
        replies = {}, replyHead = 0, replyCount = 0,
    }

    function Merchant.enabled()
        return cfg.autoDiceMerchant == true or cfg.merchantInstant == true
    end

    function Merchant.blocksSled()
        return Merchant.pending == true and cfg.merchantTeleport ~= false
            and Merchant.nativeActive ~= true
    end

    function Merchant.mode()
        return cfg.merchantTeleport == false and "Direct" or "Travel"
    end

    -- Logs are bounded independently of the server's return size. Preserve nil
    -- positions and all top-level returns; abbreviate large/cyclic table values.
    function Merchant.formatReply(value, seen, depth)
        seen, depth = seen or { remaining = 1000 }, depth or 0
        if seen.remaining <= 0 then return "<truncated>" end
        local kind = type(value)
        if kind ~= "table" then
            local text = kind == "string" and string.format("%q", value:sub(1, 240))
                .. (#value > 240 and "<truncated>" or "") or tostring(value):sub(1, 240)
            text = text:sub(1, seen.remaining)
            seen.remaining -= #text
            return text
        end
        if seen[value] then return "<cycle>" end
        if depth >= 3 then return "<table truncated>" end
        seen[value] = true
        local parts, count = {}, 0
        for key, child in pairs(value) do
            count += 1
            if count > 8 or seen.remaining <= 0 then parts[#parts + 1] = "<truncated>" break end
            parts[#parts + 1] = Merchant.formatReply(key, seen, depth + 1) .. "="
                .. Merchant.formatReply(child, seen, depth + 1)
        end
        seen[value] = nil
        return ("{" .. table.concat(parts, ", ") .. "}"):sub(1, 1024)
    end

    function Merchant.recordReply(remote, context, elapsed, result)
        context = context or {}
        local values, budget = {}, 2800
        for index = 2, math.min(result.n, 65) do
            local formatted = budget > 0 and Merchant.formatReply(result[index]) or "<truncated>"
            if #formatted > budget and budget > 0 then formatted = formatted:sub(1, budget) .. "<truncated>" end
            values[index - 1] = formatted
            budget -= #formatted
        end
        if result.n > 65 then values[#values + 1] = "<additional return values truncated>" end
        local outcome = not result[1] and "Call error" or result[2] == true and "Accepted"
            or result[2] == false and "Rejected" or type(result[2]) == "table" and "Returned data"
            or "No data returned"
        local entry = {
            at = now(), remote = remote, mode = context.mode or Merchant.mode(),
            slot = context.slot, seed = context.seed, elapsedMs = elapsed * 1000,
            callOK = result[1] == true, returnCount = result.n - 1, values = values,
            accepted = result[1] == true and result[2] == true,
        }
        Merchant.lastReply = entry.mode .. " " .. remote .. (entry.slot and (" #" .. entry.slot) or "")
            .. " | " .. outcome .. " | " .. math.floor(entry.elapsedMs + 0.5) .. " ms"
        if cfg.merchantLogReplies ~= false then
            Merchant.replyHead = (Merchant.replyHead or 0) % 32 + 1
            Merchant.replies = Merchant.replies or {}
            Merchant.replies[Merchant.replyHead] = entry
            Merchant.replyCount = math.min(32, (Merchant.replyCount or 0) + 1)
            print(("[Dice Merchant] %s %s slot=%s seed=%s callOK=%s %.1fms returns(%d)=[%s]"):format(
                entry.mode, remote, tostring(entry.slot or "-"), tostring(entry.seed or "-"),
                tostring(entry.callOK), entry.elapsedMs, entry.returnCount,
                table.concat(values, "; ")):sub(1, 3000))
        end
        Clock.wake("display")
    end

    function Merchant.call(remote, context, fn, ...)
        context = context or {}
        context.mode = context.mode or Merchant.mode()
        local started = now()
        local result = table.pack(pc(fn, ...))
        Merchant.recordReply(remote, context, now() - started, result)
        return table.unpack(result, 1, result.n)
    end

    function Merchant.invoke(remote, context, ...)
        return Merchant.call(remote, context, Network.Invoke, remote, ...)
    end

    function Merchant.nativeTicket(adopt)
        local environment = Hub.env
        local ticket = environment and environment.__NowaitMerchantNativeOwner
        if type(ticket) ~= "table" or ticket.original ~= false then return nil end
        Merchant.ownerToken = Merchant.ownerToken or {}
        if adopt and environment.__NowaitHub == Hub then ticket.owner = Merchant.ownerToken end
        if ticket.owner == Merchant.ownerToken then
            Merchant.nativeOriginal, Merchant.nativeOwned = false, ticket.owned == true
        end
        return ticket
    end

    function Merchant.queueNativeRestore(ticket)
        if not ticket or ticket.scheduled or not ticket.owned then return end
        ticket.scheduled = true
        task.defer(function()
            ticket.scheduled = nil
            local successor = Hub.env.__NowaitHub
            local nextConfig = Hub.env.PS99ChristmasRng
            if successor and successor ~= Hub and type(nextConfig) == "table"
                and nextConfig.merchantInstant == true then return end
            if ticket.owner ~= Merchant.ownerToken then return end
            Merchant.nativeRetryAt = 0
            Merchant.restoreNative(ticket)
        end)
    end

    function Merchant.restoreNative(ticket)
        ticket = ticket or Merchant.nativeTicket(false)
        if ticket and ticket.owner ~= Merchant.ownerToken then return false end
        if Merchant.nativeOriginal ~= false or not (Merchant.nativeOwned or ticket and ticket.owned) then return false end
        if not inEvent() or Inst.IsBusy() or not Mod.MerchantCommands then
            Merchant.lastReply = "Native restore deferred; return to Christmas"
            if cfg.merchantLogReplies ~= false and not Merchant.restoreReported then
                Merchant.restoreReported = true
                print("[Dice Merchant] Native restore deferred; no request sent outside the Christmas instance")
            end
            return false
        end
        if now() < (Merchant.nativeRetryAt or 0) then return false end
        Merchant.nativeRetryAt = now() + 15
        local ok, accepted = Merchant.call("UV_Configure", { mode = "Native restore API" },
            Mod.MerchantCommands.SetAutoDiceBuy, false)
        if ok and accepted == true then
            Merchant.nativeOriginal, Merchant.nativeOwned, Merchant.nativeEnableUntil = nil, nil, nil
            Merchant.restoreReported = nil
            if ticket then
                ticket.owned = nil
                if Hub.env.__NowaitMerchantNativeOwner == ticket then Hub.env.__NowaitMerchantNativeOwner = nil end
            end
            return true
        end
        return false
    end

    function Merchant.syncNative(stopping)
        Merchant.nativeActive, Merchant.nativePending = false, false
        local ticket = Merchant.nativeTicket(true)
        local desired = not stopping and cfg.merchantInstant == true and Merchant.enabled()
        if ticket and ticket.owner == Merchant.ownerToken and ticket.inflight then
            Merchant.nativePending = desired
            return false
        end
        if not desired then
            if Merchant.nativeOriginal == true then
                Merchant.nativeOriginal, Merchant.nativeOwned, Merchant.nativeEnableUntil = nil, nil, nil
            elseif Merchant.nativeOwned then
                -- A successful enable can precede Save replication. Restore
                -- our acknowledged server change even while Save still says false.
                Merchant.restoreNative()
            else
                Merchant.nativeOriginal, Merchant.nativeEnableUntil = nil, nil
            end
            return false
        end
        local saveOK, data = pc(Save.Get)
        local event = saveOK and type(data) == "table" and data.ChristmasRng
        if type(event) ~= "table" then return false end
        local activeAuto = event.AutoDiceBuy == true
        if desired then
            if not Mod.MerchantTree or not Mod.MerchantCommands then return false end
            local readOK, power = pc(Mod.MerchantTree.Power, P, "AutoDiceBuy")
            if not readOK or not validNumber(power) or power <= 0 then return false end
            if Merchant.nativeOriginal == nil then Merchant.nativeOriginal = activeAuto end
            if activeAuto then
                Merchant.nativeActive, Merchant.nativeEnableUntil = true, nil
                return true
            end
            if Merchant.nativeEnableUntil then
                if now() < Merchant.nativeEnableUntil then Merchant.nativePending = true return false end
                Merchant.nativeEnableUntil, Merchant.nativeRetryAt = nil, now() + 60
            end
        end
        if not inEvent() or Inst.IsBusy() or now() < (Merchant.nativeRetryAt or 0)
            or not Mod.MerchantCommands then return false end
        Merchant.nativeRetryAt = now() + 15
        if Merchant.nativeOriginal == false and Hub.env then
            Merchant.ownerToken = Merchant.ownerToken or {}
            ticket = { owner = Merchant.ownerToken, original = false,
                owned = Merchant.nativeOwned == true, inflight = true }
            Hub.env.__NowaitMerchantNativeOwner = ticket
        end
        local ok, accepted = Merchant.call("UV_Configure", { mode = "Native API" },
            Mod.MerchantCommands.SetAutoDiceBuy, desired)
        if ticket then ticket.inflight = nil end
        if desired and ok and accepted == true then
            Merchant.nativeOwned, Merchant.nativePending, Merchant.nativeEnableUntil = true, true, now() + 2
            if ticket then
                ticket.owned = true
                if Merchant.stopped or cfg.merchantInstant ~= true then Merchant.queueNativeRestore(ticket) end
            end
        elseif ticket and not ticket.owned and Hub.env.__NowaitMerchantNativeOwner == ticket then
            Hub.env.__NowaitMerchantNativeOwner = nil
        end
        return false
    end

    function Merchant.signal()
        Merchant.nextCheck = 0
        Clock.wake("merchant")
        local job = Clock.jobs and Clock.jobs.merchant
        if cfg.merchantInstant ~= true or not controlsActive() or not Merchant.enabled()
            or not job or job.busy or not Clock.dispatch then return end
        if (job.failures or 0) > 0 and now() < (job.blocked or 0) then return end
        -- Claim the existing job before deferring it. A second stock signal or
        -- heartbeat cannot launch another merchant worker while this one waits.
        Clock.dispatch(job)
    end

    function Merchant.optionsChanged()
        Merchant.handledSeed, Merchant.directAttemptsSeed = nil, nil
        Merchant.directAttempts = nil
        Merchant.pending = false
        Merchant.nativeRetryAt = 0
        Merchant.signal()
    end

    Hub.stopMerchant = function()
        Merchant.stopped = true
        local ticket = Merchant.nativeTicket(false)
        if not ticket and Merchant.nativeOriginal == false and Merchant.nativeOwned and Hub.env then
            Merchant.ownerToken = Merchant.ownerToken or {}
            ticket = { owner = Merchant.ownerToken, original = false, owned = true }
            Hub.env.__NowaitMerchantNativeOwner = ticket
        end
        Merchant.queueNativeRestore(ticket)
    end

    function Merchant.affordable(price)
        if not price or type(price.GetAmount) ~= "function" or type(price.CountExact) ~= "function" then
            return false
        end
        local amountOK, amount = pc(price.GetAmount, price)
        local ownedOK, owned = pc(price.CountExact, price)
        local currencyOK, currency = pc(price.IsA, price, "Currency")
        if amountOK and validNumber(amount) and currencyOK and currency and Mod.MerchantMastery then
            local perkOK, discount = pc(Mod.MerchantMastery.GetPerkPower,
                "Economy", "CheaperMerchants")
            if perkOK and validNumber(discount) then
                amount = math.ceil(amount * (1 - math.clamp(discount, 0, 100) / 100))
            end
        end
        return amountOK and ownedOK and validNumber(amount) and validNumber(owned)
            and amount >= 0 and owned >= amount
    end

    function Merchant.localOffers()
        local directory = Mod.MerchantDirectory and rawget(Mod.MerchantDirectory, Merchant.id)
        if not directory then return nil end
        local saveOK, data = pc(Save.Get)
        local saved = saveOK and type(data) == "table" and data.MerchantPurchases
        if type(saved) ~= "table" then return nil end
        local current = saved[Merchant.id]
        local seed = type(current) == "table" and current.Seed
        if not validNumber(seed) then return nil end
        if Merchant.offersSeed ~= seed then
            local offersOK, offers = pc(directory.GetOffers, P, seed)
            if not offersOK or type(offers) ~= "table" then return nil end
            Merchant.offersSeed, Merchant.offers = seed, offers
        end
        local purchases = current.Purchases
        local slots, remaining = {}, false
        for slot, offer in ipairs(Merchant.offers) do
            local bought = type(purchases) == "table" and tonumber(purchases[tostring(slot)] or purchases[slot]) or 0
            if Merchant.localBoughtSeed == seed then
                bought = math.max(bought, tonumber(Merchant.localBought and Merchant.localBought[slot]) or 0)
            end
            if type(offer) == "table" and offer.Item and (tonumber(offer.Stock) or 0) > bought then
                local itemOK, id = pc(offer.Item.GetId, offer.Item)
                if itemOK and type(id) == "string" and id:find("Dice", 1, true) then
                    remaining = true
                    if Merchant.affordable(offer.Price) then slots[#slots + 1] = slot end
                end
            end
        end
        return seed, slots, remaining and "coins" or "sold"
    end

    function Merchant.predicted()
        local saveOK, data = pc(Save.Get)
        local current = saveOK and type(data) == "table"
            and type(data.MerchantPurchases) == "table"
            and data.MerchantPurchases[Merchant.id]
        local savedSeed = type(current) == "table" and current.Seed
        local cache = Merchant.cache
        if type(cache) == "table" and (cache.Seed == savedSeed
            or savedSeed == Merchant.cacheSavedSeed) then
            local _, slots, reason = Merchant.encodedOffers(cache)
            if slots then return cache.Seed, #slots > 0, reason end
        end
        local seed, slots, reason = Merchant.localOffers()
        if not seed then return nil end
        return seed, #slots > 0, reason
    end

    function Merchant.updateCache(entry)
        if type(entry) ~= "table" or type(entry.Offers) ~= "table"
            or not validNumber(entry.Seed) then return end
        local stock = {}
        for key, offer in pairs(entry.Offers) do
            stock[key] = type(offer) == "table" and tonumber(offer.Stock) or 0
        end
        local previous = Merchant.cacheStock
        local changed = not previous or previous.seed ~= entry.Seed
        if not changed then
            for key, amount in pairs(stock) do
                if previous.stock[key] ~= amount then changed = true break end
            end
            if not changed then
                for key in pairs(previous.stock) do
                    if stock[key] == nil then changed = true break end
                end
            end
        end
        if changed and Merchant.localBoughtSeed == entry.Seed then Merchant.localBought = {} end
        Merchant.cacheStock = { seed = entry.Seed, stock = stock }
        Merchant.cache = entry
        local saveOK, data = pc(Save.Get)
        local saved = saveOK and type(data) == "table" and data.MerchantPurchases
        local current = type(saved) == "table" and saved[Merchant.id]
        Merchant.cacheSavedSeed = type(current) == "table" and current.Seed
        Merchant.cacheRevision = (Merchant.cacheRevision or 0) + 1
        if cfg.merchantLogReplies ~= false and Merchant.nativeActive and changed then
            print("[Dice Merchant] Native stock update (replicated; no client purchase reply) seed="
                .. tostring(entry.Seed) .. " stock=" .. Merchant.formatReply(stock))
        end
    end

    function Merchant.encodedOffers(entry)
        if type(entry) ~= "table" or type(entry.Offers) ~= "table"
            or not validNumber(entry.Seed) then return nil end
        local slots, remaining = {}, false
        for key, offer in pairs(entry.Offers) do
            local slot = tonumber(key)
            local item = type(offer) == "table" and offer.ItemData
            local id = type(item) == "table" and type(item.data) == "table" and item.data.id
            local priceData = type(offer) == "table" and offer.PriceData
            local locallyBought = Merchant.localBoughtSeed == entry.Seed
                and tonumber(Merchant.localBought and Merchant.localBought[slot]) or 0
            if slot and slot >= 1 and slot % 1 == 0 and type(id) == "string"
                and id:find("Dice", 1, true) and (tonumber(offer.Stock) or 0) > locallyBought then
                remaining = true
                if type(priceData) == "table" and Mod.MerchantItems then
                    local decoded, price = pc(Mod.MerchantItems.From, priceData.class, priceData.data)
                    if decoded and Merchant.affordable(price) then slots[#slots + 1] = slot end
                end
            end
        end
        table.sort(slots)
        return entry.Seed, slots, remaining and "coins" or "sold"
    end

    function Merchant.savedSeed()
        local ok, data = pc(Save.Get)
        local all = ok and type(data) == "table" and data.MerchantPurchases
        local entry = type(all) == "table" and all[Merchant.id]
        return type(entry) == "table" and entry.Seed or nil
    end

    function Merchant.queryOffers(context)
        local revision, before = Merchant.cacheRevision or 0, Merchant.savedSeed()
        local ok, all = Merchant.invoke("Merchant_GetOffers", context)
        local entry = ok and type(all) == "table" and all[Merchant.id]
        if type(entry) ~= "table" or type(entry.Offers) ~= "table" or not validNumber(entry.Seed) then return nil end
        local after, cache = Merchant.savedSeed(), Merchant.cache
        local superseded = (Merchant.cacheRevision or 0) ~= revision
            and type(cache) == "table" and cache.Seed ~= entry.Seed
        local saveAdvanced = before ~= after and validNumber(after) and entry.Seed ~= after
        if superseded or saveAdvanced then return nil end
        Merchant.updateCache(entry)
        return entry
    end

    function Merchant.serverOffers()
        local savedSeed = Merchant.predictedSeed or Merchant.offersSeed
        local cache = Merchant.cache
        if type(cache) == "table" and cache.Seed == savedSeed then
            return Merchant.encodedOffers(cache)
        end
        if now() >= (Merchant.nextServerQuery or 0) then
            local entry = Merchant.queryOffers({ seed = savedSeed })
            if type(entry) == "table" then
                return Merchant.encodedOffers(entry)
            end
            Merchant.nextServerQuery = now() + 60
        end
        return Merchant.localOffers()
    end

    function Merchant.finish(message, retry, handled)
        Merchant.pending, Merchant.sawRide, Merchant.endedAt = false, false, nil
        if handled ~= false then
            Merchant.handledSeed = Merchant.predictedSeed
            Merchant.restockAt = nil
            Merchant.checkRestock(now(), Merchant.predictedSeed)
        end
        Merchant.returnAt, Merchant.bought = nil, 0
        Merchant.restockProbe, Merchant.probeSeed, Merchant.probeUntil = nil, nil, nil
        Merchant.probeQueried, Merchant.probeReadySeed, Merchant.probeCacheRevision = nil, nil, nil
        Merchant.message = message
        Merchant.nextCheck = now() + (retry or 5)
        Clock.wake("travel")
        Clock.wake("display")
    end

    function Merchant.buy()
        if not inEvent() or not controlsActive() or Inst.IsBusy() then return 1 end
        local currentSeed = Merchant.probeReadySeed or Merchant.predicted()
        if not currentSeed then return 2 end
        Merchant.predictedSeed = currentSeed
        if not Lock.take("merchant") then return 0.25 end
        local function valid()
            return not Hub.rollSpeedZone and Merchant.enabled() and cfg.merchantTeleport ~= false
                and controlsActive() and inEvent() and Lock.owner == "merchant"
        end
        local ok, workerOK, result, made = xpcall(function()
            return Motion.worker(valid, function()
                local seed, slots = Merchant.serverOffers()
                if not seed then return "retry" end
                if #slots == 0 then return "empty" end
                local origin, root, character = nil, hrp(), P.Character
                if not root then return "retry" end
                origin = root.CFrame
                local found, pos = pc(machinePos, Merchant.id)
                if not found or typeof(pos) ~= "Vector3" then return "retry" end
                local moved = (root.Position - pos).Magnitude <= 12 or tp(pos)
                local settled = moved and Motion.wait(0.15)
                local purchased = 0
                local attemptResult = settled and "empty" or "retry"
                if settled and valid() and P.Character == character and (root.Position - pos).Magnitude <= 15 then
                    -- Re-read the server's seed and stock after approaching the machine.
                    seed, slots = Merchant.serverOffers()
                    if not seed then
                        attemptResult = "retry"
                    else
                        if Merchant.localBoughtSeed ~= seed then
                            Merchant.localBoughtSeed, Merchant.localBought = seed, {}
                        end
                        for _, slot in ipairs(slots) do
                            if not valid() or P.Character ~= character then
                                attemptResult = "retry"
                                break
                            end
                            local accepted, bought = Merchant.invoke("Merchant_RequestPurchase",
                                { mode = "Travel", slot = slot, seed = seed }, Merchant.id, slot, false, seed)
                            if accepted and bought == true then
                                purchased += 1
                                Merchant.localBought[slot] = (Merchant.localBought[slot] or 0) + 1
                            else
                                attemptResult = "retry"
                            end
                        end
                        if attemptResult ~= "retry" then
                            local refreshed, left = Merchant.serverOffers()
                            if not refreshed or #left > 0 then attemptResult = "retry" end
                        end
                    end
                elseif settled then
                    attemptResult = "retry"
                end
                if origin and P.Character == character and inEvent()
                    and not (Hub.rollSpeedZone and Buff.keepOrigin(root, origin)) and Motion.allowed() then
                    Motion.set(root, origin)
                end
                return attemptResult, purchased
            end)
        end, traceProblem)
        Lock.drop("merchant")
        if not ok then
            note(workerOK, "autoDiceMerchant", "Dice merchant")
            result = "retry"
        elseif workerOK ~= true then
            result = "retry"
        end
        Merchant.bought = (Merchant.bought or 0) + (tonumber(made) or 0)
        if result == nil or result == "retry" then
            Merchant.failures = (Merchant.failures or 0) + 1
            if Merchant.failures < 3 then
                Merchant.message = "Checking remaining dice stock"
                return 2
            end
            Merchant.failures = 0
            local count = Merchant.bought or 0
            Merchant.finish(count > 0 and ("Bought " .. count .. "; retry later")
                or "Merchant unavailable; farming", 30, false)
            return 1
        end
        Merchant.failures = 0
        local count = Merchant.bought or 0
        Merchant.finish(count > 0 and ("Bought " .. count .. " dice offers")
            or "No affordable dice in stock")
        return 0.25
    end

    function Merchant.buyDirect()
        if not controlsActive() or not Merchant.enabled() or cfg.merchantTeleport ~= false then return 1 end
        local seed = Merchant.probeReadySeed or Merchant.predicted()
        if not seed then Merchant.finish("Waiting for fresh merchant stock", 10, false) return 1 end
        Merchant.predictedSeed = seed
        local currentSeed, slots = Merchant.serverOffers()
        if not currentSeed then
            Merchant.finish("Waiting for fresh merchant stock", 10, false)
            return 1
        end
        seed, Merchant.predictedSeed = currentSeed, currentSeed
        if Merchant.directAttemptsSeed ~= seed then
            Merchant.directAttemptsSeed, Merchant.directAttempts = seed, {}
        end
        if Merchant.localBoughtSeed ~= seed then
            Merchant.localBoughtSeed, Merchant.localBought = seed, {}
        end
        local purchased, rejected = 0, 0
        for _, slot in ipairs(slots) do
            if not controlsActive() or not Merchant.enabled() or cfg.merchantTeleport ~= false then break end
            if not Merchant.directAttempts[slot] then
                -- Only the server can accept a purchase from this position.
                -- One attempt per real slot/seed prevents distance rejection spam.
                Merchant.directAttempts[slot] = true
                local ok, accepted = Merchant.invoke("Merchant_RequestPurchase",
                    { mode = "Direct", slot = slot, seed = seed }, Merchant.id, slot, false, seed)
                if ok and accepted == true then
                    purchased += 1
                    Merchant.localBought[slot] = (Merchant.localBought[slot] or 0) + 1
                else
                    rejected += 1
                end
            end
        end
        Merchant.finish(rejected > 0 and ("Direct: " .. purchased .. " bought, " .. rejected .. " rejected; see replies")
            or purchased > 0 and ("Direct: bought " .. purchased .. " dice offers")
            or "Direct: no untried dice in stock")
        return 1
    end

    function Merchant.checkRestock(t, seed)
        local deadline, priorSeed = Merchant.restockAt, Merchant.restockSeed
        local changed = validNumber(seed) and seed ~= priorSeed
        if deadline and t < deadline - 1 and not changed then return false end
        local directory = rawget(Mod.MerchantDirectory, Merchant.id)
        if type(directory) ~= "table" or type(directory.GetRefreshIn) ~= "function" then return false end
        local ok, seconds = pc(directory.GetRefreshIn)
        if not ok or not validNumber(seconds) or seconds <= 0 then return false end
        local nextDeadline = t + seconds
        if not deadline or changed then
            Merchant.restockAt = nextDeadline
            Merchant.restockSeed = seed or Merchant.offersSeed or Merchant.handledSeed
            return false
        end
        -- A wrapped countdown proves a new stock cycle even when instance-
        -- scoped merchant replication still holds the previous sold-out seed.
        if t >= deadline and nextDeadline > deadline + 1 then
            Merchant.restockAt, Merchant.restockSeed = nextDeadline, seed
            return true, priorSeed
        end
        return false
    end

    function Merchant.awaitFreshStock()
        local t = now()
        Merchant.probeUntil = Merchant.probeUntil or t + 10
        if not Merchant.probeQueried then
            Merchant.probeQueried = true
            Merchant.queryOffers({ mode = Merchant.mode() })
        end
        local knownPrevious = validNumber(Merchant.probeSeed)
        local seed = knownPrevious and Merchant.predicted() or nil
        local cache = Merchant.cache
        if type(cache) == "table" and validNumber(cache.Seed)
            and (knownPrevious and cache.Seed ~= Merchant.probeSeed
                or not knownPrevious and (Merchant.cacheRevision or 0) > (Merchant.probeCacheRevision or 0)) then
            seed = cache.Seed
        end
        if validNumber(seed) and (not knownPrevious or seed ~= Merchant.probeSeed) then
            Merchant.probeReadySeed, Merchant.predictedSeed = seed, seed
            Merchant.restockProbe = nil
            return true
        end
        if t >= Merchant.probeUntil then
            Merchant.finish("Stock unavailable; farming until next update", 30, false)
        else
            Merchant.message = "Waiting for fresh merchant stock"
        end
        return false
    end

    function Merchant.step()
        if controlsActive() then Merchant.syncNative() end
        if not Merchant.enabled() or not controlsActive() then
            Merchant.pending, Merchant.sawRide, Merchant.endedAt = false, false, nil
            Merchant.restockProbe, Merchant.probeSeed, Merchant.probeUntil = nil, nil, nil
            Merchant.probeQueried, Merchant.probeReadySeed, Merchant.probeCacheRevision = nil, nil, nil
            Merchant.message = "Off"
            return 3
        end
        if Merchant.nativeActive then
            Merchant.pending, Merchant.restockProbe = false, nil
            Merchant.message = "Game Auto Dice Buy active"
            return 3
        end
        if Merchant.nativePending then
            Merchant.pending = false
            Merchant.message = "Confirming game Auto Dice Buy"
            return 0.5
        end
        local missing = not Mod.MerchantDirectory and "MerchantDirectory"
            or not Mod.MerchantItems and "MerchantItems"
        if missing then
            requestModule(missing)
            Merchant.message = failures[missing] and "Merchant unavailable; retrying"
                or missing == "MerchantDirectory" and "Loading dice merchant"
                or "Loading dice prices"
            return loading[missing] and 0.5 or 3
        end
        local t = now()
        local current = Inst.Get()
        if current and current.instanceID == "NightSled" then
            if Mod.Raid then
                local activeOK, riding = pc(Mod.Raid.Active)
                if activeOK and riding == true then Merchant.sawRide, Merchant.endedAt = true, nil end
            end
        end
        if not Merchant.pending and (t >= Merchant.nextCheck
            or Merchant.restockAt and t >= Merchant.restockAt) then
            Merchant.nextCheck = t + 3
            local seed, available, reason = Merchant.predicted()
            local restocked, oldSeed = Merchant.checkRestock(t, seed)
            if restocked and cfg.merchantTeleport == false then
                Merchant.pending, Merchant.restockProbe = true, true
                Merchant.probeSeed = oldSeed or seed or Merchant.offersSeed or Merchant.handledSeed
                    or Merchant.cache and Merchant.cache.Seed
                Merchant.probeCacheRevision = Merchant.cacheRevision or 0
                Merchant.probeUntil, Merchant.probeQueried, Merchant.probeReadySeed = nil, nil, nil
                Merchant.message = "Direct: checking fresh restock data"
            elseif seed and seed ~= Merchant.handledSeed and available ~= false then
                Merchant.pending, Merchant.predictedSeed = true, seed
                Merchant.bought, Merchant.failures = 0, 0
                Merchant.message = cfg.merchantTeleport == false and "Direct: buying restocked dice"
                    or current and current.instanceID == "NightSled"
                        and "Dice restocked; finishing this ride" or "Dice restocked; checking stock"
                Clock.wake("travel")
                Clock.wake("display")
            elseif restocked and cfg.sledAuto and current and current.instanceID == "NightSled" then
                Merchant.pending, Merchant.restockProbe = true, true
                Merchant.probeSeed = oldSeed or seed or Merchant.offersSeed or Merchant.handledSeed
                    or Merchant.cache and Merchant.cache.Seed
                Merchant.probeCacheRevision = Merchant.cacheRevision or 0
                Merchant.probeUntil, Merchant.probeQueried, Merchant.probeReadySeed = nil, nil, nil
                Merchant.bought, Merchant.failures = 0, 0
                Merchant.message = "Restock due; checking after this ride"
                Clock.wake("travel")
                Clock.wake("display")
            elseif (seed and seed == Merchant.handledSeed) or reason == "sold" then
                Merchant.message = "Sold out; waiting for restock"
                local directory = rawget(Mod.MerchantDirectory, Merchant.id)
                local countdownOK, seconds = pc(directory.GetRefreshIn)
                if countdownOK and validNumber(seconds) and seconds > 5 then
                    Merchant.nextCheck = t + math.min(60, math.max(3, seconds - 2))
                end
            elseif reason == "coins" then
                Merchant.message = "Not enough coins for remaining dice"
                Merchant.nextCheck = t + 10
            elseif not seed then
                Merchant.message = "Waiting for merchant stock"
            end
        end
        if not Merchant.pending then return 3 end
        if cfg.merchantTeleport == false then
            if Merchant.restockProbe and not Merchant.awaitFreshStock() then return 0.5 end
            return Merchant.buyDirect()
        end
        if Hub.rollSpeedZone then
            Merchant.message = "Waiting for roll speed weather to end"
            return 1
        end
        if current and current.instanceID == "NightSled" then
            if cfg.sledAuto and Sled.busy() == false and not Inst.IsBusy() then
                Merchant.endedAt = Merchant.endedAt or t
                if t - Merchant.endedAt >= 2 and t >= (Merchant.returnAt or 0)
                    and Mod.SledDeck then
                    Merchant.returnAt = t + 5
                    pc(Mod.SledDeck.Return)
                end
            end
            return 0.5
        end
        if not inEvent() then
            Merchant.message = "Returning to Dice Merchant"
            return 0.5
        end
        Merchant.sawRide, Merchant.endedAt = false, nil
        if Merchant.restockProbe and not Merchant.awaitFreshStock() then return 0.5 end
        return Merchant.buy()
    end
    function Sled.releaseSteer()
        if not Sled.heldKey or not Sled.steerInput then return true end
        local ok = pcall(function() Sled.steerInput:SendKey(false, Sled.heldKey, false) end)
        if ok then Sled.heldKey, Sled.heldSince = nil, nil end
        return ok
    end

    function Sled.resetSteer()
        Sled.releaseSteer()
        Sled.steerSample, Sled.lastSteerGate, Sled.steerTarget, Sled.preview = nil, nil, nil, nil
        Sled.nextSteerAt, Sled.previewPower, Sled.steerDecision = nil, nil, nil
        Sled.followingGate, Sled.forecastTrack, Sled.forecastFor = nil, nil, nil
        Sled.forecastGrowthGate, Sled.forecastGrowth = nil, nil
        Sled.nextWallReserve = nil
        Sled.laneState = nil
    end

    function Sled.watchRaid(raid)
        if type(raid.On) ~= "function" then return end
        Sled.raidListeners = {}
        local function watch(name, callback)
            local ok, disconnect = pc(raid.On, name, callback)
            if ok and type(disconnect) == "function" then
                table.insert(Sled.raidListeners, disconnect)
            end
        end
        local function rideEvent(event)
            if Sled.rideId == event.Id then return end
            Sled.rideId, Sled.rideFrame, Sled.obstacle, Sled.lastObstacle = event.Id, nil, nil, nil
            Sled.observedNight, Sled.observedHealthScale = nil, nil
            Sled.resetSteer()
        end
        watch("Step", function(frame)
            if Sled.statsRideId ~= frame.Id then
                Sled.statsRideId = frame.Id
                Clock.wake("sample")
                Clock.wake("roll")
            end
            if not cfg.sledAuto then return end
            rideEvent(frame)
            Sled.rideFrame, Sled.rideFrameAt = frame, now()
        end)
        watch("Approach", function(event)
            if not cfg.sledAuto or not event.Vault then return end
            rideEvent(event)
            local gate = raid.Next()
            Sled.obstacle = { Gate = event.Gate, Name = "Evil Snowman" }
            if type(gate) == "table" and gate.Gate == event.Gate then Sled.obstacle.Cost = gate.Cost end
            Clock.wake("sledSteer")
        end)
        local function collision(event, blocked)
            if not cfg.sledAuto then return end
            rideEvent(event)
            local hit = event.Hit
            if blocked and type(raid.Result) == "function" then
                local result = raid.Result()
                if type(result) == "table" and type(result.Hit) == "table" and result.Hit.Gate == event.Gate then
                    hit = result.Hit
                end
            end
            Sled.lastObstacle = {
                gate = event.Gate, cost = event.Cost, snowman = event.Vault,
                short = blocked and event.Short or nil,
                lane = type(hit) == "table" and hit.Gate == event.Gate and tonumber(hit.Lane) or nil,
                target = Sled.lastSteerGate == event.Gate and Sled.steerTarget or nil,
                at = now(),
            }
            Sled.obstacle = nil
            Clock.wake("sledSteer")
            Clock.wake("display")
        end
        watch("Contact", function(event) collision(event, false) end)
        watch("Blocked", function(event) collision(event, true) end)
        watch("Teardown", function(event)
            Clock.wake("sled")
            if event.Id == Sled.statsRideId then
                Sled.statsRideId = nil
                Roll.reset()
                Clock.wake("sample")
                Clock.wake("roll")
            end
            if event.Id ~= Sled.rideId then return end
            Sled.rideId, Sled.rideFrame, Sled.obstacle = nil, nil, nil
            Sled.resetSteer()
        end)
    end

    -- Contact timing and spring steering adapted from the user-provided
    -- SaveChristmasFarm.luau. Choose the cheap lane before rolls fund its hit.
    -- Seconds until the sled contacts the gate ahead (same formula as the raid's contactIn).
    local function sledSecondsToContact(raid)
        local NightSledRaid=Mod.SledRaidRules
        if raid.pendingShatter then return 0 end
        local arrival = NightSledRaid.ArriveAt(raid.startAt, raid.head, raid.nextGate - raid.from, raid.due)
            - workspace:GetServerTimeNow()
        local ok, left = pcall(function()
            local zones = raid.zones
            local z = zones and zones[("%d:%d"):format(raid.nextGate or 0, 3)]
            if z and not z.done then
                return math.max(0, NightSledRaid.TimeOf(raid.due, z.contactPos - raid.from)
                    - NightSledRaid.TimeOf(raid.due, raid.pos - raid.from) - (raid.late or 0))
            end
        end)
        if ok and type(left) == "number" then
            return math.max(0, math.min(left / math.max(1, raid.rate or 1), arrival))
        end
        return math.max(0, arrival)
    end

    -- Save power on every gate, even while waiting for the next roll to fund it.
    local function sledPickLane(raid, nxt, cur)
        local NightSledRaid=Mod.SledRaidRules
        if not nxt then return nil end
        local lanes = nxt.Lanes
        -- Snowmen span the track; the game's glide guide forces the centre lane.
        if NightSledRaid.IsSanta(nxt.Gate) then
            return 2, type(lanes) == "table" and tonumber(lanes[2]) or tonumber(nxt.Cost)
        end
        if type(lanes) ~= "table" then
            local cheap = raid.cheap and raid.cheap[nxt.Gate]
                or raid.seed and NightSledRaid.CheapLane(raid.seed, nxt.Gate)
            return cheap, tonumber(nxt.Cost)
        end
        local best, bestCost = cur, tonumber(lanes[cur]) or math.huge
        for i = 1, 3 do
            local c = tonumber(lanes[i])
            if c and c >= 0 and c < bestCost then
                best, bestCost = i, c
            end
        end
        return best, bestCost
    end

    local function sledSwipeFrom(glide)
        local SledGlide=Mod.SledGlide
        return math.clamp(math.round((glide.aim or glide.x) / SledGlide.LANE_W) + 2, 1, 3)
    end

    -- Use the game's spring, leaving time for the server's 0.5s lane confirmation.
    local function sledCanReachLane(raid, target, left)
        local SledGlide=Mod.SledGlide
        local remaining = math.min(2, left - 0.6)
        if remaining <= 0 then return false end
        local glide = table.clone(raid.glide)
        SledGlide.Swipe(glide, target - sledSwipeFrom(glide))
        local lane = raid.lane or 2
        local slip = raid.run and tonumber(raid.run.slip) or 0
        while remaining > 0 do
            local dt = math.min(1 / 30, remaining)
            SledGlide.Step(glide, dt, 0, slip, math.huge, 0, -math.huge, math.huge)
            lane = SledGlide.Lane(glide, lane, left)
            remaining -= dt
        end
        return lane == target
    end

    function Sled.currentRide()
        local module=Mod.Raid
        local state=Sled.laneState
        if Sled.laneModule==module and state and not state.ended then return state end
        Sled.laneState,Sled.laneModule=nil,module
        if not module or type(debug.getupvalues)~="function" then return nil end
        for _,value in pairs(debug.getupvalues(module.Active)) do
            if type(value)=="table" and value.id and type(value.glide)=="table" and value.gates~=nil then
                Sled.laneState=value
                return value
            end
        end
    end

    function Sled.steerRide(t,steering,boosting)
        local raid=Sled.currentRide()
        local commands,rules,glide=Mod.Raid,Mod.SledRaidRules,Mod.SledGlide
        local nxt=commands.Next()
        if not raid or not nxt or raid.crashed or raid.ended or raid.failHold or raid.pendingEnd then
            Sled.preview=nil
            return 0.05
        end
        local currentGate=nxt.Gate==raid.nextGate and not raid.pendingShatter
        local left=currentGate and sledSecondsToContact(raid) or 0
        local cur=raid.lane or 2
        local target,cost=sledPickLane(raid,nxt,cur)
        Sled.preview,Sled.previewHasLanes=nxt,type(nxt.Lanes)=="table" and not rules.IsSanta(nxt.Gate)
        Sled.previewPower=tonumber(raid.pool) or 0
        Sled.lastSteerGate,Sled.steerTarget=nxt.Gate,target
        Sled.steerDecision=nil
        if currentGate and steering and raid.piloting and raid.glide and (raid.stick or 0)==0
            and t>=(Sled.nextSwipeAt or 0) and target then
            Sled.nextSwipeAt=t+0.06
            if target~=sledSwipeFrom(raid.glide) and left>0.7 then
                glide.Swipe(raid.glide,target-sledSwipeFrom(raid.glide))
                glide.Step(raid.glide,1.5,0,0,math.huge,0,-math.huge,math.huge)
            end
        end
        -- Only a ready Boost needs a reach simulation. The spring and the
        -- normal game frame still own lane confirmation and server updates.
        local nowServer=workspace:GetServerTimeNow()
        local ready=boosting and (tonumber(raid.meter) or 0)>=1 and not raid.boostPending
            and nowServer>=(tonumber(raid.boostUntil) or 0)
        if not (steering and target and raid.glide and
            (target==cur or ready and sledCanReachLane(raid,target,left))) then
            cost=type(nxt.Lanes)=="table" and tonumber(nxt.Lanes[cur]) or tonumber(nxt.Cost)
        end
        local pool=tonumber(raid.pool) or 0
        if cost and pool<cost+1 then Sled.steerDecision="Building power for the next hit" end
        if ready and t>=Sled.nextBoostAt and cost then
            Sled.nextBoostAt=t+0.1
            local arrival=rules.ArriveAt(raid.startAt,raid.head,nxt.Gate-raid.from,raid.due)
            local duration=tonumber(raid.boost) or rules.BOOST_SECONDS
            if arrival>nowServer and arrival-nowServer<duration-0.2 and pool<cost+1 then
                pc(commands.Boost)
                Sled.steerDecision="Boosting the reachable lane"
            end
        end
        if not Sled.steerDecision and target then Sled.steerDecision="Lane "..target end
        return 0.03
    end

    function Sled.steerStep()
        if not controlsActive() or not cfg.sledAuto then Sled.resetSteer() return 0.5 end
        local steering=requested("sledSteer") and Mod.SledGlide~=nil and Mod.SledRaidRules~=nil
        local boosting=requested("sledBoost") and Mod.SledRaidRules~=nil
        local current=Inst.Get()
        if not current or current.instanceID~="NightSled" or not (steering or boosting) or not Mod.Raid then
            Sled.resetSteer()
            return 0.5
        end
        Sled.releaseSteer()
        local ok,delay=pc(Sled.steerRide,now(),steering,boosting)
        if not ok then error(delay,0) end
        return delay
    end

    Hub.stopSled = function()
        for _, disconnect in ipairs(Sled.raidListeners or {}) do pcall(disconnect) end
        Sled.raidListeners = nil
        Sled.resetSteer()
        Sled.stop()
        Sled.restoreReturn()
    end

    function Sled.travel()
        if not (cfg.sledAuto or cfg.sledUpgrades or cfg.sledEquipBest or cfg.sledBuyBest) then return false end
        if not inEvent() or Lock.owner then return false end
        local plan = Sled.nextVisit()
        if not plan or not Lock.take("sled") then return false end
        local root = hrp()
        local origin = root and root.CFrame
        local character = P.Character
        local transferred = false
        local ok, problem = xpcall(function()
            if not root or not Motion.allowed() then return end
            if plan.kind ~= "ride" and (root.Position - plan.position).Magnitude > 12 then
                if not tp(plan.position) or not Motion.wait(0.2) then return end
            end
            if Hub.rollSpeedZone then return end
            local accepted, reason, entering = Sled.performVisit(plan, origin)
            transferred = accepted and entering == true
            if transferred then
                Sled.transitionUntil = now() + 15
                Sled.pendingEntry = {
                    instance = plan.instance, character = character, origin = origin,
                    deadline = Sled.transitionUntil,
                }
            end
            if type(reason) == "string" and reason ~= "" then
                Sled.message = reason
                if plan.kind == "ride" then Sled.entryMessage = reason end
            end
        end, traceProblem)
        if not transferred and origin and P.Character == character and inEvent() and Motion.allowed() then
            pcall(Motion.set, root, origin)
        end
        Lock.drop("sled")
        if not ok then note(problem, nil, "Sled visit") end
        return true
    end

    function Sled.finishEntry(current)
        local entry = Sled.pendingEntry
        if not entry then return true end
        if now() < entry.deadline or Inst.IsBusy() then return false end
        Sled.pendingEntry, Sled.transitionUntil = nil, nil
        if current ~= entry.instance or P.Character ~= entry.character then return true end
        Sled.nextVisitAt = now() + 2
        Sled.entryMessage = "Sled | Travel timed out, retrying"
        local root = hrp()
        if entry.origin and root and Mod.SledDeck and Motion.allowed() then
            local ok, pad = pc(Mod.SledDeck.FindPad)
            if ok and pad then
                local checked, onPad = pc(Mod.SledDeck.OnPad, pad, root.Position)
                if checked and onPad then pcall(Motion.set, root, entry.origin) end
            end
        end
        return true
    end

    Extras = createChristmasExtras({
        cfg = cfg, player = P, clock = now, enabled = active, inChristmas = inEvent, call = pc,
        mods = function()
            return { Deck = Mod.SledDeck, BossGate = Mod.BossGate, Raid = Mod.Raid,
                Trader = Mod.Trader, TraderUtil = Mod.TraderUtil, TraderStand = Mod.TraderStand,
                Mittens = Mod.Mittens, ConsumableItem = Mod.ConsumableItem, Consumables = Mod.Consumables }
        end,
        busy = function()
            return Hub.rollSpeedZone ~= nil or Lock.owner ~= nil or Motion.owner ~= nil or Dice.using or Dice.crafting
                or (Sled.transitionUntil and now() < Sled.transitionUntil)
                or (Clock.jobs.travel and Clock.jobs.travel.busy)
                or (Clock.jobs.craftPotions and Clock.jobs.craftPotions.busy) or false
        end,
        origin = function() local root = hrp(); return root and root.CFrame end,
        inventory = Hub.inventory,
        mittenCharges = function()
            if not Mod.Effects or not Mod.Mittens then return nil end
            local aOK, a = pc(Mod.Effects.GetTier, Mod.Mittens.ID, 1)
            local bOK, b = pc(Mod.Effects.GetTier, Mod.Mittens.ID, 2)
            if aOK and bOK and validNumber(a) and validNumber(b) then return a + b end
            return nil
        end,
        changed = function(key, value)
            local control = Extras and Extras.controls and Extras.controls[key]
            if control and type(control.Set) == "function" then pcall(control.Set, control, value) end
        end,
        onBossEntry = function() Sled.transitionUntil = now() + 15 end,
        onStatus = function(kind, text) status[kind] = text; Clock.wake("display") end,
    })
    Extras.controls = {}

    -- ================= Christmas update: trees, hidden presents, present rooms, mega present =================
    local Xmas = { nextHidden = 0, retry = {}, trees = {} }

    local function treeCount()
        return tonumber(Mod.Event and Mod.Event.TREES) or 0
    end

    -- Tree data lives in attributes of the event instance. UserId 0 = free tree, otherwise the owner.
    local function treeState(n)
        local i = Inst.Get()
        if not (i and Mod.Orn) then return nil end
        local ok, raw = pc(function() return i:GetAttribute(Mod.Orn.AttrName(n)) end)
        if not ok or raw == nil then return nil end
        local cached = Xmas.trees[n]
        if cached and cached.raw == raw then return cached.state end
        local ok2, st = pc(Mod.Orn.Decode, raw)
        if ok2 and type(st) == "table" then
            Xmas.trees[n] = { raw = raw, state = st }
            return st
        end
    end

    local function treePad(n)
        local folder = workspace:FindFirstChild("ChristmasRngTrees")
        local tree = folder and folder:FindFirstChild("PersonalTree" .. n)
        local pad = tree and tree:FindFirstChild("Pad")
        pad = pad and pad:FindFirstChild("Pad")
        if pad and pad:IsA("BasePart") then return pad end
    end

    local function myTreeIndex()
        local last = Xmas.myTree
        if last then
            local st = treeState(last)
            if st and st.UserId == P.UserId then return last, st end
            Xmas.myTree = nil
        end
        for n = 1, treeCount() do
            if n == last then continue end
            local st = treeState(n)
            if st and st.UserId == P.UserId then
                Xmas.myTree = n
                return n, st
            end
        end
    end

    local function ornData()
        local s = Save.Get()
        local raw = s and s.ChristmasRng and s.ChristmasRng.Ornaments
        local ok, data = pc(Mod.Orn.Read, raw)
        return ok and type(data) == "table" and data or nil
    end

    local function ornStage()
        local data = ornData()
        if not data then return nil end
        local ok, stage = pc(Mod.Orn.Stage, data)
        return ok and stage or nil, data
    end

    local function farFrom(pos, dist)
        local p = hrp()
        return not p or (p.Position - pos).Magnitude > dist
    end

    local function enterYard()
        local i, W = Inst.Get(), Mod.World
        if not (i and W and type(W.YardTeleport) == "function") then return false end
        local ok, arrive = pc(W.YardTeleport, i.model, W.YARD_ARRIVE)
        if not (ok and typeof(arrive) == "Instance" and arrive:IsA("BasePart")) then return false end
        pc(i.InvokeCustom, i, "AZ_Transit")
        return tp(arrive.Position)
    end

    -- A paid room may borrow an ordinary chest trip. Keep the original home
    -- and pet target so there is no extra round trip or second travel worker.
    local function trip(fn, kind)
        local p = hrp()
        if not p or not Motion.allowed() or not inEvent() then return false end
        kind = kind or "errand"
        local borrowed = kind == "room" and Lock.owner == "chest"
        if Lock.yield(kind) or (not borrowed and not Lock.take(kind)) then return false end
        local origin = p.CFrame
        local started, target = now(), Chest.target
        if borrowed then Farm.focusChest = nil end
        local ok, res = pcall(fn, p)
        if hrp() == p and inEvent() and Motion.allowed()
            and Lock.owner == (borrowed and "chest" or kind) then
            Motion.set(p, origin)
            if borrowed and target and Chest.target == target then
                Chest.progressAt = math.min(now(), Chest.progressAt + now() - started)
                Chest.sampleAt, Chest.moveAt, Chest.retarget, Chest.displayAt = 0, 0, 0, 0
                Chest.message = nil
            end
        end
        if not borrowed then Lock.drop(kind) end
        if not ok then warn("[nowait hub] Christmas trip: " .. tostring(res)) return true end
        return res ~= false
    end

    -- 1) Claim a free tree: step on its pad. The free tree that already has the most decoration goes first.
    function Xmas.freeTree()
        if not on("freeTree") or now() < (Xmas.nextFree or 0) then return false end
        if Xmas.myTree and myTreeIndex() then Xmas.nextFree = now() + 2 return false end
        local best
        local p = hrp()
        for n = 1, treeCount() do
            local st = treeState(n)
            if st and st.UserId == P.UserId then
                Xmas.myTree, Xmas.nextFree = n, now() + 2
                return false
            end
            if st and st.UserId == 0 then
                local pad = treePad(n)
                if pad then
                    local score = tonumber(st.Placed) or 0
                    local d = p and (p.Position - pad.Position).Magnitude or 0
                    if not best or score > best.score or (score == best.score and d < best.d) then
                        best = { n = n, pad = pad, score = score, d = d }
                    end
                end
            end
        end
        if not best then Xmas.nextFree = now() + 2 return false end
        local done, interrupted
        local ran = trip(function()
            say("Claiming free tree " .. best.n)
            if not tp(best.pad.Position) or not Motion.wait(0.5) then interrupted = true return end
            if not myTreeIndex() then
                if Lock.yield("errand") or not on("freeTree") then interrupted = true return end
                enterYard()
                if not Motion.wait(0.4) or Lock.yield("errand") or not on("freeTree")
                    or not tp(best.pad.Position) or not Motion.wait(0.5) then interrupted = true return end
            end
            done = myTreeIndex() ~= nil
        end)
        if not ran or interrupted then return ran end
        Xmas.nextFree = now() + (done and 1 or 15)
        if not done then note("Free tree pad did not respond", "freeTree", "Free tree") end
        return true
    end

    -- 2) Tree cycle: decorate -> claim rewards -> rebirth, over and over. It reads the real stage of the tree
    -- (1 = decorating, 2 = rewards ready, 3 = rebirth) and only acts when that step is possible. The server
    -- only accepts these next to the tree, so the player is moved onto the pad and sent back afterwards.
    local function ornPayload(data)
        local cap = math.huge
        for _, key in ipairs({ "KindNeed", "Need" }) do
            local v = tonumber(data[key])
            if v and v > 0 and v < cap then cap = v end
        end
        if cap == math.huge then return nil, 0 end
        local placed = type(data.Kinds) == "table" and data.Kinds or {}
        local s = Save.Get()
        local misc = s and s.Inventory and s.Inventory.Misc or {}
        -- KindOf is table.find on the event's ornament IDs. Build the
        -- reverse lookup once instead of calling a module per inventory row.
        local ids = Mod.Event.ORNAMENTS
        if Xmas.ornamentIds ~= ids then
            Xmas.ornamentIds, Xmas.kindById = ids, nil
            if type(ids) == "table" and #ids > 0 then
                Xmas.kindById = {}
                for i, id in ipairs(ids) do Xmas.kindById[id] = i end
            end
        end
        local byKind = {}
        for uid, v in pairs(misc) do
            if type(v) == "table" and v.id then
                local kind
                if Xmas.kindById then
                    kind = Xmas.kindById[v.id]
                else
                    local ok, value = pc(Mod.Orn.KindOf, v.id)
                    if ok then kind = value end
                end
                if kind then
                    byKind[kind] = byKind[kind] or {}
                    table.insert(byKind[kind], { uid = uid, n = tonumber(v._am) or 1 })
                end
            end
        end
        local order = {}
        for kind in pairs(byKind) do order[#order + 1] = kind end
        -- most decorated kinds first, so they are completed first
        table.sort(order, function(a, b)
            local pa, pb = placed[a] or 0, placed[b] or 0
            if pa ~= pb then return pa > pb end
            return tostring(a) < tostring(b)
        end)
        local payload, total = {}, 0
        for _, kind in ipairs(order) do
            local need = cap - (placed[kind] or 0)
            for _, e in ipairs(byKind[kind]) do
                if need <= 0 then break end
                local take = math.min(e.n, need)
                if take > 0 then
                    payload[e.uid] = take
                    need -= take
                    total += take
                end
            end
        end
        return payload, total
    end

    -- which step can be done right now? returns key, verb, payload
    local function treeStep(stage, data)
        local okE, enabled = pc(Mod.Orn.Enabled)
        if okE and enabled == false then return nil end
        if stage == 1 and on("decorate") then
            local payload, total = ornPayload(data)
            if total > 0 then return "decorate", "HX_Deposit", payload, "Decorating tree (" .. total .. ")" end
        elseif stage == 2 and on("claimTree") then
            return "claimTree", "OF_Drain", nil, "Claiming tree rewards"
        elseif stage == 3 and on("treeRebirth") then
            return "treeRebirth", "WY_Cycle", nil, "Rebirthing tree"
        end
    end

    function Xmas.tree()
        if not (on("decorate") or on("claimTree") or on("treeRebirth")) then return false end
        if now() < (Xmas.nextTreeTry or 0) then return false end
        local n = myTreeIndex()
        if not n then Xmas.nextTreeTry = now() + 1 return false end
        local stage, data = ornStage()
        if not data then Xmas.nextTreeTry = now() + 0.5 return false end
        local previous = Xmas.treePending
        if previous and previous.index == n and previous.stage == stage and previous.placed == data.Placed
            and previous.resets == data.Resets and now() < previous.untilAt then return false end
        Xmas.treePending = nil
        local key, verb, payload, text = treeStep(stage, data)
        if not key then Xmas.nextTreeTry = now() + 0.5 return false end
        local pad = treePad(n)
        if not pad then Xmas.nextTreeTry = now() + 3 return false end
        -- Submit one step, return home, then wait for the new save state
        -- outside the trip. A chest or room can run in the meantime.
        return trip(function()
            if farFrom(pad.Position, 5) and (not tp(pad.Position) or not Motion.wait(0.15)) then return end
            if not on(key) or Lock.yield("errand") then return end
            say(text)
            if invoke(key, verb, payload) then
                Xmas.treePending = { index = n, stage = stage, placed = data.Placed,
                    resets = data.Resets, untilAt = now() + 2 }
                Xmas.nextTreeTry = now() + 0.15
            else
                Xmas.nextTreeTry = now() + 4
            end
        end)
    end

    -- 3) Hidden presents: report every spot that is not found yet, in one trip.
    function Xmas.hidden()
        if not on("hiddenPresents") or now() < (Xmas.nextHidden or 0) then return false end
        local H = Mod.Hidden
        local okE, enabled = pc(H.Enabled)
        local okP, part = pc(Mod.Part.Current)
        if not (okE and enabled and okP and (tonumber(part) or 0) >= 2) then
            Xmas.nextHidden = now() + 5
            return false
        end
        local okS, spots = pc(H.Spots)
        if not (okS and type(spots) == "table" and #spots > 0) then
            Xmas.nextHidden = now() + 5
            return false
        end
        local okL, list = pc(H.List, P)
        list = okL and type(list) == "table" and list or {}
        -- the game counts each valid id once and caps it at the event total
        local okT, total = pc(H.Total)
        total = okT and tonumber(total) or 0
        local okC, count = pc(H.Count, list, total > 0 and total or #spots)
        if okC and total > 0 and (tonumber(count) or 0) >= total then
            Xmas.nextHidden = now() + 30
            return false
        end
        local foundSet = {}
        for _, id in pairs(list) do foundSet[id] = true end
        local p = hrp()
        local targets = {}
        for _, sp in ipairs(spots) do
            if not foundSet[sp.Id] and (Xmas.retry[sp.Id] or 0) <= now() then
                sp.d = p and (p.Position - sp.CFrame.Position).Magnitude or 0
                targets[#targets + 1] = sp
            end
        end
        if #targets == 0 then Xmas.nextHidden = now() + 3 return false end
        -- nearest first, so one trip covers the most spots
        table.sort(targets, function(x, y) return x.d < y.d end)
        while #targets > 8 do table.remove(targets) end
        trip(function()
            for _, t in ipairs(targets) do
                if not on("hiddenPresents") or Lock.yield("errand") then break end
                Xmas.retry[t.Id] = now() + 10
                say("Hidden present " .. tostring(t.Id))
                tp(t.CFrame.Position)
                Motion.wait(0.15)
                if invoke("hiddenPresents", "VJ_Report", t.Id) then Xmas.retry[t.Id] = nil end
                Motion.wait(0.1)
            end
        end)
        return true
    end

    -- 4) Rooms (present pick / christmas wheel / elf workshop). Each room is opened with a Workshop Key (optional),
    -- the player walks into it, does the one action the room offers, and is sent back to the zone.
    local ROOM_DEFS = { { "Workshop", "workshopPick" }, { "Wheel", "wheelSpin" }, { "PresentPick", "presentPick" } }
    Xmas.roomRetry, Xmas.roomDone, Xmas.unopened, Xmas.nextRoom = {}, {}, {}, 0

    local function roomModel(r)
        local i = Inst.Get()
        local y = i and i.model and i.model:FindFirstChild("Yard")
        local rooms = y and y:FindFirstChild("Rooms")
        return rooms and rooms:FindFirstChild(r)
    end
    local function roomDoor(r)
        local m = roomModel(r)
        local f = m and m:FindFirstChild("Facade")
        local d = f and f:FindFirstChild("Door")
        if d and d:IsA("BasePart") then return d end
    end
    local function roomCenter(r)
        local m = roomModel(r)
        local int = m and m:FindFirstChild("Interior")
        if int and int:IsA("Model") then
            local ok, cf = pc(function() return (int:GetBoundingBox()) end)
            if ok and typeof(cf) == "CFrame" then return cf.Position end
        end
    end
    local function heldOf(r)
        local ok, h = pc(Mod.RoomsU.Held, P, r)
        if ok then return h, true end
        return nil, false
    end

    -- Keep the dice preference separate from the fallback score. Even a Titanic
    -- or an unusually large currency stack must not outscore a preferred die.
    local function offerScore(offer, ids)
        local item = type(offer) == "table" and offer.Item
        local data = type(item) == "table" and item.data
        if type(data) ~= "table" or type(data.id) ~= "string" or data.id == "" then return end
        local amount = tonumber(data._am or 1)
        if not validNumber(amount) or amount < 1 or amount % 1 ~= 0 then return end
        if data.id == ids.Fire and amount == 3 then return 2, amount end
        if data.id == ids.LD1 then return 1, amount end
        local id = data.id:lower()
        local tier = tonumber(data.tn) or 1
        local score = amount * tier
        if item.class == "Pet" then score += 1e5 end
        if id:find("huge", 1, true) then score += 1e7 end
        if id:find("titanic", 1, true) then score += 1e9 end
        return 0, score
    end
    local function bestOffer(held)
        local offers = type(held) == "table" and held.Offers
        if type(offers) ~= "table" then return end
        local ids = Mod.Event.DICE
        local best, priority, score, complete = nil, -1, 0, true
        for i = 1, 3 do
            local rank, value = offerScore(offers[i], ids)
            if rank == 2 then return i end
            if not rank then
                complete = false
            elseif rank > priority or (rank == priority and value > score) then
                best, priority, score = i, rank, value
            end
        end
        -- A missing third slot can still turn out to be the 3-Icey offer.
        if complete then return best end
    end

    -- Compare accepted picks (including non-dice outcomes) with the player's
    -- Wheel preview. Three Workshop offers need not be independent draws.
    Xmas.roomDice = { picks = 0, icey = 0, lucky = 0, previewAt = 0 }
    function Xmas.recordPick(id, amount, receipt)
        -- Some replies include the actual item. Otherwise use the snapshot
        -- taken before the successful selection removed the room from Save.
        local item = type(receipt) == "table" and receipt.Item
        local data = type(item) == "table" and item.data
        if type(data) == "table" and type(data.id) == "string" and data.id ~= "" then
            local qty = tonumber(data._am or 1)
            if validNumber(qty) and qty >= 1 and qty % 1 == 0 then id, amount = data.id, qty end
        end
        local stats, ids = Xmas.roomDice, Mod.Event.DICE
        stats.picks += 1
        if id == ids.Fire then stats.icey += amount end
        if id == ids.LD1 then stats.lucky += amount end
        Clock.wake("display")
    end

    function Xmas.wheelPreview(t)
        local stats, ids = Xmas.roomDice, Mod.Event.DICE
        if t < stats.previewAt then return end
        stats.previewAt = t + 60
        local ok, rows = pc(Mod.RoomsU.Board, P, "Wheel")
        stats.wheel = nil
        if not ok or type(rows) ~= "table" or #rows == 0 then return end
        local icey, lucky, total = 0, 0, 0
        for _, row in ipairs(rows) do
            if row.Bonus then continue end
            local chance, amount = tonumber(row.Chance), tonumber(row.Amount)
            if not validNumber(chance) or not validNumber(amount) or chance < 0 or amount < 1 then return end
            total += chance
            if row.Item == ids.Fire then icey += chance * amount end
            if row.Item == ids.LD1 then lucky += chance * amount end
        end
        if math.abs(total - 1) < 0.001 then
            stats.wheel = ("%.2f Icey + %.2f Lucky I"):format(icey, lucky)
        end
    end

    function Xmas.roomComparison()
        local s = Xmas.roomDice
        local picks = s.picks > 0 and ("%.2f Icey + %.2f Lucky I"):format(s.icey / s.picks, s.lucky / s.picks)
            or "No picks"
        return ("Workshop avg (%d)  %s  |  Wheel expected  %s"):format(s.picks, picks, s.wheel or "-")
    end

    function Xmas.visitRoom(room, key, door)
        return trip(function(root)
            local function canContinue()
                return hrp() == root and Motion.allowed() and inEvent() and on(key) and not Lock.yield("room")
            end
            if door then
                say("Opening " .. room)
                if not tp(door.Position) or not Motion.wait(0.2) or not canContinue() then return end
                local alreadyOpen, readOK = heldOf(room)
                if not readOK then Xmas.roomRetry[room] = now() + 2 return end
                if not alreadyOpen then
                    if not on("presentKeys") or (countOf(Mod.Event.KEY) or 0) < 1 or not canContinue() then return end
                    local opened = invoke("presentKeys", "JQ_Open", room)
                    if opened ~= true then Xmas.roomRetry[room] = now() + 10 return end
                    -- Keep a separate spending guard. A late save update can
                    -- finish this paid room immediately, even during the guard.
                    Xmas.opening, Xmas.openingUntil = room, now() + 10
                    local deadline = now() + 0.4
                    while not heldOf(room) do
                        if now() >= deadline or not canContinue() or not Motion.wait(0.05) then return end
                    end
                end
            end
            if not canContinue() then return end
            local center = roomCenter(room)
            if not center then Xmas.roomRetry[room] = now() + 1 return end
            say(room)
            if not tp(center) or not Motion.wait(0.3) or not canContinue() then return end
            -- Read again at the point of selection. Never use a stale slot
            -- from before the trip, or default to the first slot on a failed read.
            local held = heldOf(room)
            if not held then Xmas.roomRetry[room] = now() + 0.5 return end
            local ok
            if room == "PresentPick" then
                ok = invoke("presentPick", "FZ_Select", math.random(1, 3))
            elseif room == "Wheel" then
                ok = invoke("wheelSpin", "XG_Advance")
            else
                local index = bestOffer(held)
                if not index then Xmas.roomRetry[room] = now() + 0.25 return end
                local data = held.Offers[index].Item.data
                local id, amount = data.id, tonumber(data._am or 1)
                local accepted, _, receipt = invoke("workshopPick", "BJ_Accept", index)
                ok = accepted
                if accepted == true then Xmas.recordPick(id, amount, receipt) end
            end
            if ok == true then
                if Xmas.opening == room then Xmas.opening = nil end
                Xmas.roomDone[room] = now() + 30
                Xmas.nextRoom = now() + 0.3
            else
                Xmas.roomRetry[room] = now() + 10
            end
        end, "room")
    end

    function Xmas.rooms()
        local t = now()
        if t < Xmas.nextRoom or not (on("workshopPick") or on("wheelSpin") or on("presentPick")) then return false end
        Xmas.nextRoom = t + 0.25
        if Xmas.opening and t >= Xmas.openingUntil then Xmas.opening = nil end
        if on("workshopPick") or on("wheelSpin") then Xmas.wheelPreview(t) end
        -- Finish paid rooms before considering a new key. Avoid building
        -- loot boards or reading inventory in a loop when there is no key.
        local unopened = Xmas.unopened
        table.clear(unopened)
        for _, def in ipairs(ROOM_DEFS) do
            local room, key = def[1], def[2]
            if not on(key) or (Xmas.roomRetry[room] or 0) > t then continue end
            local held, readOK = heldOf(room)
            if not readOK then
                Xmas.roomRetry[room] = t + 2
            elseif not held then
                Xmas.roomDone[room] = nil
                if on("presentKeys") and Mod.Event.KEY then
                    table.insert(unopened, def)
                end
            elseif (Xmas.roomDone[room] or 0) <= t then
                if room ~= "Workshop" or bestOffer(held) then return Xmas.visitRoom(room, key) end
                Xmas.roomRetry[room] = t + 0.25
            end
        end
        if Xmas.opening or #unopened == 0 or t < (Xmas.nextKeyCheck or 0) then return false end
        if (countOf(Mod.Event.KEY) or 0) < 1 then
            Xmas.nextKeyCheck = t + 1
            return false
        end
        for _, def in ipairs(unopened) do
            local room, key = def[1], def[2]
            local door = roomDoor(room)
            if not door then continue end
            local ok, board = pc(Mod.RoomsU.Board, P, room)
            if ok and type(board) == "table" and #board > 0 then return Xmas.visitRoom(room, key, door) end
            Xmas.roomRetry[room] = t + 60
        end
        return false
    end

    -- Only lower priority trips reach this point.
    function Xmas.travel()
        if Xmas.tree() then return true end
        if Xmas.freeTree() then return true end
        if Xmas.hidden() then return true end
        return false
    end

    local timers = { enter = 0, errand = 0 }
    function Clock.optionChanged(key)
        -- Recheck newly enabled work without erasing server holds, pending
        -- purchases, per-room retries or a machine's own cooldown.
        if cfg[key] then
            if key == "elf" then timers.elf = 0
            elseif key == "keepNativeRoll" then NativeRoll.retryAt = 0
            elseif key == "autoEnter" then timers.enter = 0
            elseif key == "errands" or key == "sell" then timers.errand = 0
            elseif key == "freeTree" then Xmas.nextFree = 0
            elseif key == "decorate" or key == "claimTree" or key == "treeRebirth" then Xmas.nextTreeTry = 0
            elseif key == "hiddenPresents" then Xmas.nextHidden = 0
            elseif key == "presentKeys" or key == "workshopPick" or key == "wheelSpin" or key == "presentPick" then
                Xmas.nextRoom, Xmas.nextKeyCheck = 0, 0
            end
        end
        Clock.wake(key)
        Clock.wake("travel")
    end

    local function travelTick()
        local current = Inst.Get()
        if current and current.instanceID == "NightSled"
            or Sled and Sled.transitionUntil and now() < Sled.transitionUntil then
            return 0.5
        end
        if Sled and not Sled.finishEntry(current) then return 0.5 end
        if not inEvent() then
            Chest.reset()
            Buff.clear()
            Potion.lastRoll, Potion.clearSince = nil, nil
            local enterForSled = not current and (requested("sledAuto")
                or Merchant and Merchant.blocksSled())
            if (on("autoEnter") or enterForSled) and Motion.allowed() and now() >= timers.enter then
                timers.enter = now() + 10
                say("Joining event")
                resultOf("autoEnter", "Join event", xp(Inst.Enter, traceProblem, Mod.Event.INSTANCE, nil, true, "Joining the event!"))
            end
            return 0.5
        end
        if status.action == "Joining event" then say("Ready") end
        if not Motion.allowed() then return end
        if Buff.travel() then
            -- Zone changes and new chests already wake this job. Avoid
            -- repeating the geometry check at chest speed while parked.
            if not Hub.rollSpeedZone then return 0.1 end
            if Chest.target or Buff.nextMove > 0 then return 0.2 end
            return 0.5
        end
        if Merchant and Merchant.blocksSled() then
            -- The merchant needs the same travel lock as a chest trip.
            if Lock.owner == "chest" then Chest.reset() end
            return 0.25
        end
        local chest, rank, zone
        if on("chest") then chest, rank, zone = Chest.pick(now()) end
        if Chest.marked and not Lock.owner then Chest.reset() end
        if rank == 2 or (Lock.owner == "chest" and (not chest or requested("sledAuto"))) then
            if PotionCraft.windowOpen() ~= false then Chest.reset() return end
            Chest.tick(chest, rank, zone)
            return 0.2
        end
        if requested("sledAuto") then
            if not Lock.owner then Sled.travel() end
            return 0.25
        end
        if PotionCraft.windowOpen() ~= false then Chest.reset() return end
        -- Auto-roll runs separately on Heartbeat. Among travel actions,
        -- service key rewards before committing to a long ordinary chest.
        Lock.megaPending = nil
        if (not Lock.owner or Lock.owner == "chest") and Xmas.rooms() then return 0.05 end
        if chest or Lock.owner == "chest" then
            if (not Lock.owner or Lock.owner == "chest") and on("stationFill") then
                local started = now()
                if stationTick(true) then
                    if Chest.target then
                        Chest.progressAt = math.min(now(), Chest.progressAt + now() - started)
                        Chest.sampleAt, Chest.moveAt, Chest.retarget = 0, 0, 0
                    end
                    return 0.05
                end
                -- A sliced inventory scan may have yielded to a new Mega.
                if Lock.megaPending or (chest and chest.Parent ~= Farm.breakables) then return 0.05 end
            end
            Chest.tick(chest, rank, zone)
            return 0.2
        end
        if on("elf") and not Lock.owner and now() >= (timers.elf or 0) then
            local okU, u = Trace.read("elf priority", elfUrgency)
            if okU and (tonumber(u) or 0) > 0 then
                timers.elf = now() + 15
                Chest.reset()
                elfTrip()
                return 0.2
            end
            timers.elf = now() + 5
        end
        if Chest.tick(chest, rank, zone) then return 0.2 end
        if Lock.owner then return end
        if not cfg.sledAuto and Sled and Sled.travel() then return 0.5 end
        if Xmas.travel() then return 0.05 end
        if on("errands") and now() >= timers.errand then
            timers.errand = now() + num("errandInterval")
            if errandsDue() then errandSweep() return end
        end
        stationTick()
    end

    -- One heartbeat, one in-flight call per feature. An event marks a job
    -- dirty immediately, but cannot shorten an error backoff or machine timer.
    function Clock.add(name, fn, interval, mode, feature, gap)
        local job = {
            name = name, fn = fn, interval = interval, mode = mode, feature = feature,
            gap = gap or 0, due = 0, blocked = 0, failures = 0,
        }
        Clock.jobs[name] = job
        table.insert(Clock.order, job)
    end

    -- A craft and a use can draw on the same stock. Let the first finish
    -- before the other reads inventory, even when both wake on one signal.
    local peers = { potions = "craftPotions", craftPotions = "potions", dice = "craft", craft = "dice" }
    local sledJobs = {
        roll = true, nativeRoll = true, sled = true, sledSteer = true, merchant = true, travel = true, mittens = true, weather = true,
        modules = true, sample = true, display = true, peppermint = true,
        webhookMinute = true, webhookHourly = true,
    }

    function Clock.enabled(job)
        if Clock.closed or not running() or not Hub.ready or Hub.restoring then return false end
        if Hub.sledPriority() and not sledJobs[job.name] then return false end
        if job.mode == "ui" then return true end
        if job.name == "roll" then
            return controlsActive() and (cfg.roll == true or cfg.sledAuto == true)
        end
        if Hub.rollSpeedZone and (job.name == "craft" or job.name == "craftPotions") then return false end
        local iceyJob = job.name == "dice" and cfg.roll == true and cfg.useDiceIcey == true
            and not held("dice")
        if job.feature and not requested(job.feature) and not iceyJob then return false end
        if job.mode == "motion" then
            local current = Inst.Get()
            if current and current.instanceID == "NightSled"
                or Sled and Sled.transitionUntil and now() < Sled.transitionUntil then return false end
        end
        if job.name == "craft" and Dice.using then return false end
        local peer = Clock.jobs[peers[job.name]]
        if peer and peer.busy then return false end
        if not active() then return false end
        if job.feature and not on(job.feature) and not iceyJob then return false end
        if job.mode == "motion" and (Motion.owner or not P.Character) then return false end
        return true
    end

    function Clock.invoke(job, epoch)
        local function valid()
            return epoch == Clock.epoch and Clock.enabled(job)
        end
        if not valid() then return end
        if job.mode ~= "ui" and job.name ~= "travel" and not inEvent() then return 0.5 end
        if job.mode == "ui" then return job.fn() end
        if job.mode ~= "motion" then
            local r = table.pack(xp(job.fn, traceProblem))
            if not r[1] then error(r[2], 0) end
            return table.unpack(r, 2, r.n)
        end
        local ok, ran, value = Motion.worker(valid, function()
            return xp(job.fn, traceProblem)
        end)
        if not ok then error(ran, 0) end
        if ran == false then error(value, 0) end
        return value
    end

    function Clock.run(job, epoch)
        local thread = coroutine.running()
        job.thread = thread
        Clock.tokens[thread] = epoch
        local ok, delay = xpcall(Clock.invoke, traceProblem, job, epoch)
        Clock.tokens[thread] = nil
        if job.thread == thread then job.thread = nil end
        local t = now()
        job.busy = false
        if Clock.closed or not running() then return end
        if epoch ~= Clock.epoch then
            Clock.wake(job.name)
            return
        end
        if not ok then
            job.failures = math.min(5, job.failures + 1)
            job.blocked = t + math.min(30, 2 ^ job.failures)
            job.due = job.blocked
            if job.name == "travel" then
                Lock.owner = nil
                Chest.reset()
            end
            note(delay, job.feature, job.name)
        else
            job.failures = 0
            job.blocked = t + job.gap
            if not PotionCraft.finite(delay) or delay < 0 then delay = job.interval end
            job.due = t + delay
        end
        if job.name == "craftPotions" or job.name == "travel" or job.name == "potions" then
            Clock.wake("display")
        end
        if job.name ~= "roll" then Clock.due = 0 end
    end

    function Clock.dispatch(job)
        if Clock.closed or job.busy then return false end
        job.wake, job.busy = false, true
        local scheduled, thread = pcall(deferTask, Clock.run, job, Clock.epoch)
        if scheduled then
            job.thread = thread
            return true
        end
        job.thread, job.busy = nil, false
        job.failures = math.min(5, job.failures + 1)
        job.blocked = now() + math.min(30, 2 ^ job.failures)
        job.due = job.blocked
        note(thread, job.feature, job.name .. " dispatch")
        return false
    end

    function Clock.shutdown()
        if Clock.closed then return end
        Clock.closed = true
        Clock.epoch += 1
        for _, job in ipairs(Clock.order) do
            cancelThread(job.thread)
            job.thread, job.busy = nil, false
        end
        table.clear(Clock.tokens)
    end
    Hub.stopChristmasClock = Clock.shutdown

    -- Dispatch once per frame without waiting for earlier requests.
    function Clock.pollRoll(job, t)
        if not (cfg.roll or cfg.sledAuto) or not Clock.enabled(job) then return end
        local ok, problem = xp(job.fn, traceProblem)
        if not ok then
            Roll.recoverMemory(problem)
            if t >= (job.reportAt or 0) then
                job.reportAt = t + 10
                note(problem, nil, "Roll dispatcher")
            end
        end
    end

    function Clock.pulse()
        if not Hub.ready or Hub.restoring or not running() then return end
        local t = now()
        local sledPriority = Hub.sledPriority()
        if Clock.sledPriority ~= sledPriority then
            Clock.sledPriority = sledPriority
            if sledPriority then
                if QuestBot and QuestBot.cancel then QuestBot.cancel("Auto sled priority") end
                Motion.invalidate()
            end
            Clock.reset()
        end
        local roll = Clock.jobs.roll
        Clock.pollRoll(roll, t)
        if t < Clock.due then return end
        if Motion.owner and Lock.owner == "chest" then Chest.reset() end
        local due = t + 0.25
        for _, job in ipairs(Clock.order) do
            if job ~= roll and not job.busy then
                local at = math.max(job.blocked, job.wake and 0 or job.due)
                if t >= at then
                    if Clock.enabled(job) then
                        Clock.dispatch(job)
                    end
                else
                    due = math.min(due, at)
                end
            end
        end
        Clock.due = due
    end

    function Clock.reset()
        if Sled then
            Sled.resetSteer()
        end
        income.reset()
        dirty = true
        Clock.epoch += 1
        Clock.due = 0
        PotionCraft.revision += 1
        PotionCraft.due, PotionCraft.unreadable, PotionCraft.queueCheckAt = 0, nil, 0
        Buff.clear()
        Potion.lastRoll, Potion.rolls, Potion.clearSince = nil, nil, nil
        GoldBell.reset()
        Roll.reset()
        NativeRoll.retryAt = 0
        Lock.owner = nil
        status.nextChestCheck = 0
        Chest.reset(true)
        for _, job in ipairs(Clock.order) do job.wake = true end
    end

    function Clock.listen(name, signal, fn)
        if not signal then return end
        Trace.read(name .. " listener", Hub.listen, signal, function(...)
            if not running() then return end
            local ok, err = xpcall(fn, traceProblem, ...)
            if not ok then note(err, nil, name) end
        end)
    end

    function Clock.watchModule(name, value)
        if name == "Weather" or name == "Event" then
            Buff.watch()
            Peppermint.sampled = nil
            Clock.wake("peppermint")
        end
        if name == "ChestData" then
            Chest.watch(value)
        elseif requested("stationFill") and table.find(needs.stationFill, name) and on("stationFill") then
            Station.restart("stationFill")
        elseif name == "Dice" then
            Clock.listen("Dice charges updated", value.Updated, function()
                Dice.refresh()
            end)
        elseif name == "Raid" then
            Sled.watchRaid(value)
        elseif name == "Egg" then
            Clock.listen("Christmas roll result", value.Rolled, GoldBell.onEgg)
            Clock.listen("Christmas press result", value.Pressed, GoldBell.onEgg)
        elseif name == "Machines" then
            local function machineChanged(machine)
                if Mod.Recipes and machine and machine.MachineName == Mod.Recipes.MachineName then
                    PotionCraft.revision += 1
                    PotionCraft.due, PotionCraft.queueCheckAt = 0, 0
                    Clock.wake("craftPotions")
                end
            end
            Clock.listen("Machine loaded", value.MachineLoaded, machineChanged)
            Clock.listen("Machine removed", value.MachineRemoved, machineChanged)
        elseif name == "Tabs" then
            local function tabChanged()
                if Sled and Sled.dismissSummary() then
                    Clock.wake("sled")
                    Clock.wake("roll")
                end
                Clock.wake("craft")
                Clock.wake("craftPotions")
                Clock.wake("travel")
            end
            Clock.listen("Tab opened", value.Opened, tabChanged)
            Clock.listen("Tab closed", value.Closed, tabChanged)
        elseif name == "Pass" then
            Clock.listen("Pass update", value.Changed, function() Clock.wake("pass") end)
        elseif name == "Tree" then
            Clock.listen("Tree unlock", value.Unlocked, function()
                GoldBell.refreshAt = 0
                Clock.wake("upgrades")
                Clock.wake("craftPotions")
                Clock.wake("weather")
            end)
        end
    end

    local display = Hub.display("Christmas")
    local labels, put = display.labels, display.put

    local function pauseText(key)
        local untilAt = holds[key]
        if not untilAt or now() >= untilAt then return end
        local reason = heldFor[key] or "Waiting"
        if untilAt == math.huge then return reason end
        return reason .. " | " .. math.max(1, math.ceil(untilAt - now())) .. "s"
    end

    local function potionCraftText()
        if not requested("craftPotions") then return "Off" end
        if held("craftPotions") then return pauseText("craftPotions") or "Checking queue" end
        if not on("craftPotions") then return "Waiting for modules" end
        return status.potionCraft
    end

    local function diceCraftText()
        if not requested("craft") then return "Off" end
        if held("craft") then return pauseText("craft") or "Checking dice recipes" end
        if not on("craft") then return "Waiting for modules" end
        return status.diceCraft
    end

    local function useText()
        if not requested("potions") then return "Off" end
        if heldFor.potions == "Module access denied" then return "Access denied | Use potions manually" end
        if held("potions") then return pauseText("potions") or "Checking potions" end
        if not on("potions") then return "Waiting for potion data" end
        return Potion.message
    end

    local function diceUseText()
        if requested("roll") and GoldBell.enabled() then
            if GoldBell.message and now() < GoldBell.messageUntil then return GoldBell.message end
            if not requested("dice") and not (cfg.roll and cfg.useDiceIcey) then
                if held("dice") then return pauseText("dice") or "Checking dice" end
                return Mod.Bells and Mod.BellTree and "Mega Dice on Gold Bell only" or "Waiting for Gold Bell data"
            end
        end
        if not requested("dice") and not (cfg.roll and cfg.useDiceIcey) then return "Off" end
        if held("dice") then return pauseText("dice") or "Checking dice" end
        if requested("dice") and not on("dice") and not cfg.useDiceIcey then return "Waiting for dice data" end
        return Dice.message
    end

    local function sec(name) ChristmasTab:AddSection({ Name = name }) end
    local function tog(name, key, invert)
        local default = cfg[key] == true
        if invert then default = not default end
        return ChristmasTab:AddToggle({
            Name = name,
            Default = default,
            Callback = function(value)
                if invert then cfg[key] = not value else cfg[key] = value end
                if not cfg[key] and holds[key] == math.huge then
                    holds[key], heldFor[key] = nil, nil
                end
                if key == "followBuff" or key == "enabled" then
                    Buff.sampled, Hub.rollSpeedZone = nil, nil
                    if key == "enabled" and not cfg.enabled then Buff.clear() end
                end
                if key == "potions" then Potion.tierRetry = nil end
                if key == "potions" or key == "roll" or key == "paused" then
                    Potion.clearSince, Potion.lastRoll, Potion.rolls = nil, nil, nil
                    Potion.message = "Waiting for rolls"
                end
                if key == "craftPotions" or key == "paused" then
                    PotionCraft.revision += 1
                    PotionCraft.due, PotionCraft.queueCheckAt = 0, 0
                    status.potionCraft = "Checking potion queue"
                end
                dirty = true
                if key == "autoDiceMerchant" or key == "merchantInstant" or key == "merchantTeleport" then
                    Merchant.optionsChanged()
                end
                if key == "paused" then Clock.reset() end
                if key == "sledAuto" or key == "sledSteer" then
                    Sled.resetSteer()
                    Clock.wake("sledSteer")
                end
                if key == "roll" or key == "sledAuto" then
                    Hub.setRollAnimationsSuppressed(cfg.roll or cfg.sledAuto)
                end
                local bellChanged = key == "dice"
                if not bellChanged then
                    for _, die in ipairs(MEGA_DICE) do
                        if key == die.useKey then bellChanged = true break end
                    end
                end
                if key == "roll" or bellChanged then GoldBell.reset() end
                if key == "roll" then Roll.reset() end
                if bellChanged then Clock.wake("roll") end
                if key == "chest" and not cfg.chest then Chest.reset() end
                if key == "stationFill" or key == "stationUpgrade" or key == "stationClaim" or key == "stationTeleport" then
                    Station.restart(key)
                end
                Clock.optionChanged(key)
                if key:sub(1, 7) == "useDice" then Clock.wake("dice") end
                if key:sub(1, 9) == "craftDice" then
                    Dice.refreshReserves()
                    Clock.wake("craft")
                end
                Clock.wake("weather")
                Clock.wake("upgrades")
                Clock.refresh()
            end,
        })
    end

    local function numBox(name, key, min, max, fractional)
        local function valid(value)
            local n = tonumber(value)
            if not n or n ~= n or n < 0 or n == math.huge then return end
            if not fractional then n = math.floor(n) end
            return math.clamp(n, min, max or math.huge)
        end
        cfg[key] = valid(cfg[key]) or DEFAULTS[key]
        ChristmasTab:AddTextbox({
            Name = name,
            Default = tostring(cfg[key]),
            TextDisappear = false,
            Normalize = function(text) return tostring(valid(text) or cfg[key]) end,
            Callback = function(text)
                local n = valid(text)
                if n then
                    cfg[key] = n
                    if key == "potionLimit" then
                        PotionCraft.revision += 1
                        Clock.wake("craftPotions")
                    elseif key == "potionCraftMinutes" then
                        Clock.wake("craftPotions")
                    elseif key == "gigaReserveCount" then
                        Dice.refreshReserves()
                        Clock.wake("craft")
                    elseif key == "errandInterval" then
                        timers.errand = 0
                    elseif key == "stationMinutes" then
                        Station.restart(key)
                    elseif key == "sledNight" then
                        Clock.wake("sled")
                    end
                    Clock.wake("travel")
                    Clock.wake("display")
                end
            end,
        })
    end

    sec("Status")
    labels.action = ChristmasTab:AddLabel("Starting Christmas automation")
    labels.coins = ChristmasTab:AddLabel("Coins  -   |   Rolls  -")
    labels.rollPace = ChristmasTab:AddLabel("Rolls  |  Measuring")
    labels.nativeRoll = ChristmasTab:AddLabel("Built-in Auto Roll  |  Checking")
    labels.previousPace = ChristmasTab:AddLabel("Previous  |  Switch Auto roll to compare")
    labels.rollComparison = ChristmasTab:AddLabel("Ride comparison  |  Collecting completed rolls")
    labels.sledProgress = ChristmasTab:AddLabel("Sled progress  |  Waiting for a ride")
    labels.peppermint = ChristmasTab:AddLabel("Peppermint  |  Loading weather")
    labels.drink = ChristmasTab:AddLabel("Potion use  |  Waiting")
    labels.diceUse = ChristmasTab:AddLabel("Dice use  |  Waiting")
    labels.diceCatalog = ChristmasTab:AddLabel(diceCatalog)
    labels.megaCharges = ChristmasTab:AddLabel("Mega / Giga charges  |  Waiting")
    labels.sled = ChristmasTab:AddLabel("Night Sled  |  Off")
    labels.diceMerchant = ChristmasTab:AddLabel("Dice Merchant  |  Waiting")
    labels.merchantReply = ChristmasTab:AddLabel("Merchant reply  |  No requests yet")
    labels.sledObstacle = ChristmasTab:AddLabel("Sled obstacle  |  Off")
    labels.boss = ChristmasTab:AddLabel("Evil Santa  |  Off")
    labels.mittens = ChristmasTab:AddLabel("Rescue Mittens  |  Off")
    labels.trader = ChristmasTab:AddLabel("Elf Trader  |  Off")
    labels.lastGold = ChristmasTab:AddLabel("Last Gold  |  Waiting for next bell")
    labels.potionCraft = ChristmasTab:AddLabel("Potion crafting  |  Waiting")
    labels.diceCraft = ChristmasTab:AddLabel("Dice crafting  |  Waiting")

    sec("Farm")
    tog("Running", "paused", true)
    tog("Follow roll speed only (Peppermint)", "followBuff")
    tog("Auto roll", "roll")
    tog("Keep built-in Auto Roll enabled", "keepNativeRoll")
    tog("Tree upgrades", "tree")
    tog("Unlock zones", "zones")
    tog("Chests - Mega first", "chest")
    tog("Season pass", "pass")
    tog("Join event automatically", "autoEnter")
    numBox("Save for goal up to (s)", "saveSeconds", 0)

    sec("Christmas update")
    tog("Claim free tree", "freeTree")
    tog("Decorate tree (most decorated first)", "decorate")
    tog("Claim tree rewards", "claimTree")
    tog("Rebirth tree after claiming", "treeRebirth")
    tog("Find hidden presents", "hiddenPresents")
    tog("Spend Workshop Keys to open the rooms", "presentKeys")
    tog("Present room: pick a random present", "presentPick")
    tog("Christmas wheel: spin once, then go back", "wheelSpin")
    tog("Elf Workshop - 3 Icey, then Lucky I", "workshopPick")
    labels.roomDice = ChristmasTab:AddLabel(Xmas.roomComparison())
    tog("Craft every potion type and tier evenly (T1-T3)", "craftBalanced")

    sec("Station")
    tog("Teleport to station", "stationTeleport")
    tog("Claim station", "stationClaim")
    tog("Fill station", "stationFill")
    tog("Upgrade weaker station pets", "stationUpgrade")
    numBox("Collect all stations every (min)", "stationMinutes", 0.1, nil, true)
    labels.station = ChristmasTab:AddLabel("Stations  |  Checking slots")

    sec("Night Sled")
    tog("Auto sled runs (stay in event)", "sledAuto")
    tog("Buy Dice Merchant stock on restock", "autoDiceMerchant")
    tog("Instant merchant buy (prefers game Auto Dice Buy)", "merchantInstant")
    tog("Teleport to Dice Merchant (off = direct requests)", "merchantTeleport")
    tog("Log merchant requests and server replies", "merchantLogReplies")
    tog("Steer early to the cheapest sled lane", "sledSteer")
    tog("Boost at difficult obstacles during auto sled", "sledBoost")
    tog("Buy sled upgrades", "sledUpgrades")
    tog("Equip fastest owned sled", "sledEquipBest")
    tog("Buy faster unlocked sleds", "sledBuyBest")
    tog("Use Giga Dice early during sled rides", "sledGiga")
    tog("Use Coins Potion during sled rides", "sledCoinsPotion")
    numBox("Sled night (0 = highest unlocked)", "sledNight", 0, 1000000)
    numBox("Keep coins after sled purchases", "sledKeepCoins", 0)

    sec("Evil Santa and rescues")
    tog("Join Evil Santa when gate opens", "bossJoin")
    Extras.controls.autoMittens = tog("Auto use selected Rescue Mittens", "autoMittens")
    ChristmasTab:AddDropdown({
        Name = "Mittens type", Default = cfg.mittenTier == 2 and "Ghost" or "Rescue",
        Options = { "Rescue", "Ghost" },
        Callback = function(value) cfg.mittenTier = value == "Ghost" and 2 or 1 end,
    })
    numBox("Keep selected mittens", "mittensKeep", 0)

    sec("Elf Trader | consumes selected pets")
    ChristmasTab:AddDropdown({
        Name = "Elf trade action", Default = cfg.elfTradeMode == "Roll" and "Workshop Roll" or "Mega Dice trade",
        Options = { "Mega Dice trade", "Workshop Roll" },
        Callback = function(value) cfg.elfTradeMode = value == "Workshop Roll" and "Roll" or "Trade" end,
    })
    ChristmasTab:AddTextbox({
        Name = "Pet UIDs to trade (comma separated)", Default = cfg.elfTradeUIDs,
        TextDisappear = false,
        Callback = function(value) cfg.elfTradeUIDs = tostring(value):sub(1, 8192) end,
    })
    numBox("Keep Elf Tokens", "elfTokensKeep", 0)
    Extras.controls.elfTradeSelected = tog("Trade selected UIDs once (at trader)", "elfTradeSelected")

    sec("Consumables")
    tog("Lucky dice", "dice")
    tog("Potions", "potions")
    tog("Craft dice (visits table)", "craft")
    sec("Dice types")
    for _, die in ipairs(DICE) do
        tog(dieCraftLabel(die), die.craftKey)
        if die.mode ~= "roll" then tog(dieUseLabel(die), die.useKey) end
    end
    sec("Mega Dice | Gold Bell only")
    for _, die in ipairs(MEGA_DICE) do
        tog(dieUseLabel(die), die.useKey)
    end
    local newDiceSection = false
    registerDiscoveredDie = function(die)
        if die.controlsAdded then return end
        if not newDiceSection then
            sec("New dice found in game")
            newDiceSection = true
        end
        if die.craftable then tog(dieCraftLabel(die), die.craftKey) end
        tog(dieUseLabel(die), die.useKey)
        die.controlsAdded = true
    end
    for _, die in ipairs(DICE) do
        if die.discovered then registerDiscoveredDie(die) end
    end
    numBox("Save ingredients for Giga crafts (0 = off)", "gigaReserveCount", 0, 100)
    sec("Potion crafting")
    tog("Bulk craft potions", "craftPotions")
    numBox("Craft potions every (min)", "potionCraftMinutes", 0.1, nil, true)
    numBox("Potion limit (0 = game max)", "potionLimit", 0)

    sec("Webhooks")
    local function webhookBox(name, key, mode)
        ChristmasTab:AddTextbox({
            Name = name,
            Default = cfg[key],
            TextDisappear = false,
            Normalize = function(value)
                return tostring(value):match("^%s*(.-)%s*$"):sub(1, 500)
            end,
            Callback = function(value)
                local url = tostring(value):match("^%s*(.-)%s*$"):sub(1, 500)
                if cfg[key] == url then return end
                cfg[key] = url
                saveWebhookConfig()
                if Webhook then Webhook.changed(mode) end
            end,
        })
    end
    local function webhookToggle(name, key, mode)
        ChristmasTab:AddToggle({
            Name = name,
            Default = cfg[key] == true,
            Callback = function(value)
                if cfg[key] == value then return end
                cfg[key] = value
                saveWebhookConfig()
                if Webhook then Webhook.changed(mode) end
            end,
        })
    end
    webhookBox("1 minute webhook URL", "webhookMinuteUrl", "minute")
    webhookToggle("1 minute roll webhook", "webhookMinute", "minute")
    webhookBox("Hourly webhook URL", "webhookHourlyUrl", "hourly")
    webhookToggle("Hourly leaderboard webhook", "webhookHourly", "hourly")
    labels.webhookMinute = ChristmasTab:AddLabel("1 minute webhook  |  Off")
    labels.webhookHourly = ChristmasTab:AddLabel("Hourly webhook  |  Off")

    sec("Hub")
    tog("Hub errands", "errands")
    tog("Sell pets", "sell")
    tog("Find elf", "elf")
    numBox("Keep best pets", "keepTop", 0)
    numBox("Sell when pets >=", "minSell", 1)
    numBox("Errand check (s)", "errandInterval", 1)

    -- Measure completed rolls from the same save counter for every input method.
    -- The existing one-second status job is the only sampler, even with Auto roll off.
    local RollPace = {}
    do
        local WINDOW, CAPACITY = 60, 62
        local times, counts = table.create(CAPACITY, 0), table.create(CAPACITY, 0)
        local first, last, mode, comparable = 1, 0, nil, nil
        local minuteCounts = table.create(60, 0)
        local started, minute, lastHour
        local phases, previousSample = {}, nil

        function RollPace.mode()
            if cfg.paused or cfg.enabled == false then return "Hub off" end
            if cfg.roll then return "Max speed" end
            if cfg.sledAuto then return "Sled auto" end
            return "Hub off"
        end

        function RollPace.observe(at, count, current, phase)
            local valid = validNumber(count) and count >= 0 and count % 1 == 0
            local before = previousSample
            if valid and before and phase and before.phase == phase and before.mode == current
                and at > before.at and at - before.at < 10 and count >= before.count then
                local totals = phases[phase]
                if not totals or totals.mode ~= current then
                    totals = { mode = current, seconds = 0, rolls = 0 }
                    phases[phase] = totals
                end
                totals.seconds += at - before.at
                totals.rolls += count - before.count
            end
            previousSample = valid and { at = at, count = count, mode = current, phase = phase } or nil
            if not valid or (last > 0 and (at <= times[last] or at - times[last] >= 10
                or count < counts[last])) then
                first, last, comparable = 1, 0, nil
                if not valid then return nil end
            end
            if current ~= mode then
                if comparable then RollPace.previous = "Prev  ·  " .. comparable end
                first, last, mode, comparable = 1, 0, current, nil
            end

            -- Once a full hour in this mode is available, also show the actual
            -- counter difference. Minute checkpoints stay aligned to the start.
            if last == 0 then started, minute, lastHour = at, -1, nil end
            local bucket = math.floor((at - started) / 60)
            if bucket ~= minute then
                local slot = bucket % 60 + 1
                if bucket >= 60 then lastHour = "   |   Last hour  " .. comma(count - minuteCounts[slot]) end
                minuteCounts[slot], minute = count, bucket
            end

            -- Keep the sample just before the minute boundary. Use elapsed time
            -- rather than assuming the scheduler ran exactly once per second.
            local index = last % CAPACITY + 1
            if last > 0 and index == first then first = first % CAPACITY + 1 end
            last = index
            times[last], counts[last] = at, count
            while first ~= last and at - times[first % CAPACITY + 1] >= WINDOW do
                first = first % CAPACITY + 1
            end
            local elapsed = at - times[first]
            if elapsed < 1 then return "Rolls  ·  " .. mode .. "  |  Measuring" end
            local gain = count - counts[first]
            local rate = gain / elapsed
            local line = ("%s  |  %.2f/s  ·  ~"):format(mode, rate) .. comma(rate * 3600)
                .. "/h  ·  " .. gain .. " in " .. math.floor(elapsed + 0.5) .. "s"
            if elapsed >= 5 and rate > 0 then comparable = line end
            return "Rolls  ·  " .. line, lastHour
        end

        function RollPace.comparison()
            local ride = phases.Sled
            local base = phases.Christmas
            local label = "Christmas"
            if not base or base.seconds < 10 then base, label = phases["Between rides"], "between rides" end
            if not ride or ride.seconds < 10 or not base or base.seconds < 10 then
                return "Ride comparison  |  Collecting completed rolls in both areas"
            end
            local rideRate, baseRate = ride.rolls / ride.seconds, base.rolls / base.seconds
            local line = ("Ride comparison  |  Sled %.2f/s · %s %.2f/s"):format(rideRate, label, baseRate)
            if baseRate > 0 then line ..= (" · %+.1f%%"):format((rideRate / baseRate - 1) * 100) end
            return line
        end
    end

    local function amount(value)
        local n = tonumber(value)
        if not validNumber(n) then return "-" end
        return formatAmount(n)
    end

    -- The display task only formats values and writes Orion labels. All game
    -- reads run separately and publish a complete sample with no Instance references.
    local sample = {}
    local function readStatus()
        local dataOK, data = Trace.read("Save data", Save.Get)
        local save = dataOK and type(data) == "table" and data
        local event = save and save.ChristmasRng
        local rolls = type(event) == "table" and event.Rolls
        local at = now()
        local balanceOK, balance = Trace.read("Coin balance", coins)
        local stateOK, current = Trace.read("Event status", Inst.Get)
        local instanceId = stateOK and current and current.instanceID
        local inside = Mod.Event ~= nil and instanceId == Mod.Event.INSTANCE
        local inSled = instanceId == "NightSled"
        local smashed, sledRolls, riding, smashSource
        if inSled then smashed, sledRolls, riding, smashSource = Sled.observeRide(tonumber(rolls)) end
        local phase = inSled and (riding and "Sled" or "Between rides") or (inside and "Christmas" or nil)
        local mode = RollPace.mode() .. (phase and " / " .. phase or "")
        Potion.observe(rolls, inside)
        -- Disabled or unavailable potion automation has no consumer for this snapshot.
        -- Continue checking an outstanding use until its confirmation is observed.
        if (inside and active() and on("potions")) or Potion.pending then
            Potion.snapshot(dataOK and data)
        end
        return {
            at = at,
            mode = mode,
            rolls = tonumber(rolls),
            coins = amount(balanceOK and balance),
            known = stateOK,
            inside = inside,
            sled = inSled,
            riding = riding,
            smashed = smashed,
            smashSource = smashSource,
            sledRolls = sledRolls,
            phase = phase,
        }
    end

    local function requestStatus()
        local result = readStatus()
        if not running() or Hub.restoring then return end
        result.pace, result.lastHour = RollPace.observe(result.at,
            (result.inside or result.sled) and result.rolls, result.mode, result.phase)
        result.comparison = RollPace.comparison()
        result.rolls = amount(result.rolls)
        sample = result
        Clock.wake("display")
    end

    -- The sample drives the progress counters. Automation state can update
    -- between samples without reformatting the counters.
    local emptyView, shown = {}, { nextClock = 0 }
    local function render(force)
        local t = now()
        local view = sample.at and t - sample.at < 10 and sample or emptyView
        local paused = cfg.paused or cfg.enabled == false
        local inactive
        if paused then inactive = "Paused"
        elseif Hub.sledPriority() and not Hub.rollSpeedZone then inactive = "Auto sleigh priority"
        elseif view.sled then inactive = "In Night Sled"
        elseif not view.inside then inactive = "Waiting for event" end

        local full = force or view ~= shown.view or t >= shown.nextClock
            or inactive ~= shown.inactive or shown.speed ~= Hub.rollSpeedZone
        local travelHold = inactive or (Hub.rollSpeedZone and "Waiting for roll speed to end")
        if full then
            shown.speed = Hub.rollSpeedZone
            shown.view, shown.inactive, shown.nextClock = view, inactive, t + 1
            put("coins", "Coins  " .. (view.coins or "-") .. "   |   Rolls  " .. (view.rolls or "-")
                .. (view.lastHour or ""))
            if view.sled and view.riding ~= nil then
                local prefix = view.riding and "Sled" or "Last sled"
                local smashed = "Smashes pending"
                if view.smashed ~= nil then
                    smashed = comma(view.smashed) .. " smashed"
                        .. (view.smashSource == "result" and " (confirmed)" or " (HUD estimate)")
                end
                local rolls = view.sledRolls and "Christmas rolls +" .. comma(view.sledRolls) .. " observed"
                    or "Christmas roll count unavailable"
                put("sledProgress", prefix .. "  |  " .. smashed .. "  ·  " .. rolls)
            else
                put("sledProgress", "Sled progress  |  Waiting for a ride")
            end
            local rollStatus = view.sled and "Night Sled" or "Waiting for event data"
            put("rollPace", view.pace or ("Rolls  |  " .. rollStatus))
            put("nativeRoll", "Built-in Auto Roll  |  " .. NativeRoll.message)
            put("rollComparison", view.comparison or "Ride comparison  |  Collecting completed rolls")
            put("previousPace", RollPace.previous or "Previous  |  Switch Auto roll to compare")
            put("peppermint", Peppermint.text())
        end

        if full or shown.action ~= status.action then
            shown.action = status.action
            local action = status.action
            if paused then
                action = "Paused"
            elseif view.sled then
                action = cfg.sledAuto and Sled.message or "Night Sled"
            elseif not Mod.Event then
                action = failures.Event and "Event unavailable" or "Waiting for event data"
            elseif not view.known then
                action = "Waiting for game status"
            elseif Sled and Sled.transitionUntil and now() < Sled.transitionUntil then
                action = "Entering Night Sled"
            elseif not view.inside then
                action = on("autoEnter") and "Waiting to join the event" or "Outside the event"
            elseif Hub.rollSpeedZone and Buff.expires then
                local zone = Mod.Event.ZONES[Hub.rollSpeedZone]
                local left = math.max(0, math.ceil(Buff.expires - workspace:GetServerTimeNow()))
                local heading = Buff.tracking ~= Hub.rollSpeedZone or Buff.nextMove > 0
                local label = heading and "Heading to " or "Roll speed · "
                action = ("%s%s · %d:%02d"):format(label, zone.Name, math.floor(left / 60), left % 60)
                if Chest.target and Chest.message then action ..= "  |  " .. Chest.message end
            end
            put("action", action)
        end
        if full or shown.potionCraft ~= status.potionCraft then
            shown.potionCraft = status.potionCraft
            put("potionCraft", "Potion crafting  |  " .. (requested("craftPotions") and travelHold or potionCraftText()))
        end
        if full or shown.station ~= Station.message or shown.slots ~= Station.counts then
            shown.station, shown.slots = Station.message, Station.counts
            local enabled = requested("stationFill") or requested("stationClaim")
            local detail = not enabled and "Off" or travelHold or pauseText("stationFill")
                or pauseText("stationClaim") or Station.message
            local counts = enabled and Station.counts or nil
            put("station", (counts or "Stations") .. (detail and ("  |  " .. detail) or (not counts and "  |  Checking slots" or "")))
        end
        if full or shown.diceCraft ~= status.diceCraft then
            shown.diceCraft = status.diceCraft
            put("diceCraft", "Dice crafting  |  " .. (requested("craft") and travelHold or diceCraftText()))
        end
        if full or shown.drink ~= Potion.message then
            shown.drink = Potion.message
            put("drink", "Potion use  |  " .. (inactive or useText()))
        end
        if full or shown.diceUse ~= Dice.message or shown.bell ~= GoldBell.message then
            shown.diceUse, shown.bell = Dice.message, GoldBell.message
            put("diceUse", "Dice use  |  " .. (inactive or diceUseText()))
        end
        if full or shown.diceCatalog ~= diceCatalog then
            shown.diceCatalog = diceCatalog
            put("diceCatalog", diceCatalog)
        end
        if shown.picks ~= Xmas.roomDice.picks or shown.wheel ~= Xmas.roomDice.wheel then
            shown.picks, shown.wheel = Xmas.roomDice.picks, Xmas.roomDice.wheel
            put("roomDice", Xmas.roomComparison())
        end
        if full then
            local charges = {}
            for _, die in ipairs(MEGA_DICE) do
                local amount = Dice.amount(die)
                if amount > 0 then charges[#charges + 1] = die.name .. ": " .. tostring(amount) end
            end
            put("megaCharges", "Mega / Giga charges  |  " .. (#charges > 0 and table.concat(charges, "  ·  ") or "None"))
            put("sled", cfg.paused and "Night Sled  |  Paused" or Sled.message)
            put("diceMerchant", "Dice Merchant  |  " .. (Merchant.message or "Waiting"))
            put("merchantReply", "Merchant reply  |  " .. (Merchant.lastReply or "No requests yet"))
            local gate, hit = Sled.preview, Sled.lastObstacle
            local wall = "Off"
            if cfg.sledAuto and (cfg.sledSteer or cfg.sledBoost) then
                if hit and (hit.short or not gate) then
                    local name = hit.snowman and "Evil Snowman" or ("Gate " .. hit.gate)
                    wall = name .. "  |  " .. comma(hit.cost) .. " power"
                    if hit.short then wall ..= "  |  Short by " .. comma(hit.short) end
                    if hit.target and hit.lane and hit.target ~= hit.lane then
                        wall ..= "  |  Hit lane " .. hit.lane .. ", aimed for " .. hit.target
                    end
                elseif gate then
                    if Sled.previewHasLanes and type(gate.Lanes) == "table" then
                        local lane = Sled.steerTarget
                        local target = lane and ({ "left", "center", "right" })[lane]
                        wall = "Gate " .. gate.Gate .. "  |  L " .. comma(gate.Lanes[1])
                            .. " / C " .. comma(gate.Lanes[2]) .. " / R " .. comma(gate.Lanes[3])
                        if target then wall ..= "  |  Aim " .. target end
                    else
                        wall = tostring(gate.Name or "Gate " .. gate.Gate)
                        if validNumber(gate.Cost) then wall ..= "  |  " .. comma(gate.Cost) .. " power" end
                        if Sled.previewHasLanes == false then wall ..= "  |  Required gate" end
                    end
                    if validNumber(Sled.previewPower) then wall ..= "  |  Power " .. comma(Sled.previewPower) end
                    if Sled.followingGate and Sled.followingGate.id == gate.Gate + 1 and validNumber(Sled.nextWallReserve) then
                        wall ..= "  |  Next est. " .. comma(Sled.nextWallReserve)
                    end
                    if Sled.steerDecision then wall ..= "  |  " .. Sled.steerDecision end
                else
                    wall = "Waiting for a ride"
                end
            end
            put("sledObstacle", "Sled obstacle  |  " .. wall)
            put("boss", "Evil Santa  |  " .. (cfg.bossJoin and (status.boss or "Checking gate") or "Off"))
            put("mittens", "Rescue Mittens  |  " .. (cfg.autoMittens and (status.mittens or "Waiting for ride") or "Off"))
            put("trader", "Elf Trader  |  " .. (status.trader or "Off"))
        end
        if full or shown.lastGold ~= GoldBell.lastOutcome then
            shown.lastGold = GoldBell.lastOutcome
            put("lastGold", GoldBell.lastOutcome or (requested("roll") and GoldBell.enabled()
                and "Last Gold  |  Waiting for next bell" or "Last Gold  |  Mega timing off"))
        end
        local minuteStatus = cfg.webhookMinute and Webhook and Webhook.minuteStatus or "Off"
        if full or shown.webhookMinute ~= minuteStatus then
            shown.webhookMinute = minuteStatus
            put("webhookMinute", "1 minute webhook  |  " .. minuteStatus)
        end
        local hourlyStatus = cfg.webhookHourly and Webhook and Webhook.hourlyStatus or "Off"
        if full or shown.webhookHourly ~= hourlyStatus then
            shown.webhookHourly = hourlyStatus
            put("webhookHourly", "Hourly webhook  |  " .. hourlyStatus)
        end
    end

    Hub.setRollAnimationsSuppressed(cfg.roll or cfg.sledAuto)
    Clock.add("modules", syncModules, 1, "ui")
    Clock.add("peppermint", function() Peppermint.refresh() end, 1, "ui")
    Clock.add("weather", Buff.update, 0.5, "event", "followBuff")
    Clock.add("travel", travelTick, 0.25, "motion")
    Clock.add("sled", Sled.step, 0.1, "ui", nil, 0.05)
    Clock.add("sledSteer", Sled.steerStep, 0.1, "ui", nil, 0.03)
    Clock.add("merchant", function()
        local ok, delay = xp(Merchant.step, traceProblem)
        if not ok then error(delay, 0) end
        return delay
    end, 3, "ui", nil, 0.25)
    Clock.add("boss", Extras.bossStep, 2, "ui", nil, 1)
    Clock.add("mittens", Extras.mittensStep, 1, "ui", nil, 0.5)
    Clock.add("trader", Extras.tradeStep, 5, "ui", nil, 2)
    Clock.add("sample", requestStatus, 1, "ui", nil, 1)
    Clock.add("display", render, 0.5, "ui", nil, 0.25)
    Clock.add("webhookMinute", Webhook.minuteStep, 60, "ui", nil, 1)
    Clock.add("webhookHourly", Webhook.hourlyStep, 30, "ui", nil, 1)
    Clock.add("nativeRoll", NativeRoll.step, 1, "ui", nil, 0.25)
    Clock.add("roll", rollTick, 0, "event", "roll")
    Clock.add("craftPotions", PotionCraft.step, 1, "motion", "craftPotions", 0.5)
    Clock.add("upgrades", function()
        if on("tree") or on("zones") then treeTick() end
    end, 1, "event", nil, 0.5)
    Clock.add("dice", diceUse, 1, "event", "dice", 0.1)
    Clock.add("craft", function()
        if Lock.owner then status.diceCraft = "Waiting for travel" return 0.5 end
        diceCraft()
        return num("errandInterval")
    end, 1, "motion", "craft", 1)
    Clock.add("pass", passRun, 30, "event", "pass", 2)
    Clock.add("potions", potionUse, 0.5, "motion", "potions", 0.2)

    local merchantEventOK, merchantUpdated = pc(Network.Fired, "Merchant_Updated")
    if merchantEventOK and merchantUpdated then
        Clock.listen("Dice Merchant stock", merchantUpdated, function(all)
            if type(all) ~= "table" then return end
            Merchant.updateCache(all[Merchant.id])
            Merchant.signal()
        end)
    end

    local function locationChanged()
        Clock.wake("sample")
        Clock.wake("weather")
        Clock.wake("travel")
        Clock.wake("craftPotions")
        Clock.wake("potions")
        Clock.wake("dice")
    end
    Clock.listen("Zone changed", P:GetAttributeChangedSignal("ChristmasRngZone"), locationChanged)
    Clock.listen("Character added", P.CharacterAdded, Clock.reset)
    Clock.listen("Character removed", P.CharacterRemoving, Clock.reset)
    Clock.listen("Instance enter", Inst.InstanceEnter, Clock.reset)
    Clock.listen("Instance leave", Inst.InstanceLeave, Clock.reset)
    Clock.listen("Built-in roll changed", P:GetAttributeChangedSignal("RngAutoRolling"), function()
        Clock.wake("nativeRoll")
        Clock.wake("roll")
    end)
    if type(Save.GetStatChangedSignal) == "function" then
        local function watchStat(key, fn)
            local ok, signal = Trace.read("Watch " .. key, Save.GetStatChangedSignal, key)
            if ok then Clock.listen(key, signal, fn) end
        end
        watchStat("ChristmasRng", function()
            Clock.wake("sample")
            GoldBell.watch()
        end)
        watchStat("RngAutoRolling", function()
            Clock.wake("nativeRoll")
            Clock.wake("roll")
            GoldBell.watch()
        end)
        watchStat("Inventory", function()
            if cfg.potions then Clock.wake("potions") end
            if cfg.dice then Clock.wake("dice") end
            -- A new key invalidates the short empty-inventory cache. The
            -- normal travel tick coalesces bursts of unrelated item changes.
            Xmas.nextKeyCheck = 0
            Station.inventoryChanged()
        end)
        watchStat("MerchantPurchases", function()
            Merchant.signal()
        end)
        watchStat("Buffs", function()
            Clock.wake("sample")
            if cfg.potions then Clock.wake("potions") end
            if cfg.dice or cfg.useDiceIcey then Clock.wake("dice") end
        end)
    end
    if chestFolder then
        -- Reuse the model index so metadata arriving after ChildAdded wakes
        -- the same travel job, without a second pair of folder listeners.
        function Farm.chestAdded(c)
            if Chest.retryAt[c] then Chest.retryAt[c] = nil end
            if not active() or not on("chest") then return end
            local rank = Chest.rank(c)
            if rank > 0 then
                Lock.chestPending = true
                if rank == 2 then Lock.megaPending = c end
                Clock.wake("travel")
            end
        end
        function Farm.chestRemoved(c)
            if c == Chest.target or Chest.retryAt[c] or Lock.chestPending then
                Chest.retryAt[c] = nil
                if Lock.megaPending == c then Lock.megaPending = nil end
                Lock.chestPending = Lock.megaPending ~= nil or (Chest.target ~= nil and Chest.target ~= c)
                Clock.wake("travel")
            end
        end
    end
    Clock.listen("Heartbeat", game:GetService("RunService").Heartbeat, Clock.pulse)
end



Diagnostics.run("Christmas setup", initializeChristmas)

function loadsettings(profile)
    if not Hub.current() or Hub.restoring or Hub.controls.building then return false end
    if not profile then profile = Store.readProfile() end
    if type(profile) ~= "table" or not Hub.current() then return false end
    local webhookRaw = Store.read("christmas_webhooks")
    if type(webhookRaw) == "string" then
        local decoded, saved = pcall(HttpService.JSONDecode, HttpService, webhookRaw)
        if decoded and type(saved) == "table" then
            profile = table.clone(profile)
            profile.UI = table.clone(profile.UI or {})
            local mapping = {
                webhookMinute = "Christmas/1 minute roll webhook",
                webhookHourly = "Christmas/Hourly leaderboard webhook",
                webhookMinuteUrl = "Christmas/1 minute webhook URL",
                webhookHourlyUrl = "Christmas/Hourly webhook URL",
            }
            for key, uiKey in pairs(mapping) do
                local value = saved[key]
                if type(value) == (key:find("Url", 1, true) and "string" or "boolean") then
                    profile.UI[uiKey] = value
                end
            end
        end
    end
    profile = table.clone(profile)
    profile.UI = table.clone(profile.UI or {})
    Store.due = nil
    Store.dirty, Store.pendingChanges = false, false
    QuestBot.cancel("loading settings")
    Motion.invalidate()
    Hub.restoring = true
    local ok, err = pcall(function()
        settings.UI = table.clone(profile.UI or {})
        Hub.controls.restore(profile)
    end)
    Hub.restoring = false
    if Hub.ready then Hub.refreshEggs() end
    if ok then
        Store.protected = false
    else
        Store.protected = true
        warn("[nowait hub] Cannot load settings: " .. tostring(err))
    end
    return ok
end

pcall(function() if setthreadidentity then setthreadidentity(8) end end)
do
    local flagControls = {}
    local function notify(message)
        OrionLib:MakeNotification({
            Name = "Settings", Content = message, Image = "rbxassetid://17208636609", Time = 4,
        })
    end

    local function reset()
        if Hub.restoring or not Hub.current() or not Hub.ready then return end
        Store.due = nil
        Store.dirty, Store.pendingChanges = false, false
        Store.resetting = true
        settings.UI = {}
        local function remove(name)
            local path = Store.folder .. name .. ".txt"
            if isfile(path) then delfile(path) end
        end
        local cleared = pcall(function()
            remove("settings")
            remove("christmas_webhooks")
        end)
        Store.protected = not cleared
        for key, name in pairs(Store.flags) do
            settings[key] = false
            local control = flagControls[key]
            if control and control.Set then pcall(control.Set, control, false) end
            if not pcall(remove, name) then cleared = false end
        end
        Store.resetting = false
        notify(cleared and "Saved settings deleted. Current controls stay active."
            or "Some saved settings could not be deleted.")
    end

    local function flag(label, key)
        flagControls[key] = SettingsTab:AddToggle({
            Name = label, Default = settings[key],
            Callback = function(value)
                if not Hub.ready or not Hub.current() or Store.resetting or settings[key] == value then return end
                settings[key] = value
                if not Store.write(Store.flags[key], tostring(value)) then notify("Could not save " .. label) end
                if key == "AutoSave" then
                    if value and Store.pendingChanges then Store.schedule()
                    elseif not value then Store.due = nil end
                end
                if key == "AutoLoad" and value then loadsettings() end
            end,
        })
    end

    SettingsTab:AddButton({
        Name = "Save Settings",
        Callback = function()
            if saveSettings() then
                notify(("Saved (%d UI values)"):format(Hub.controls.count()))
            else
                notify("Could not save settings. Check file access and the console.")
            end
        end,
    })
    SettingsTab:AddButton({
        Name = "Load Settings",
        Callback = function()
            if not loadsettings() then notify("Settings load incomplete. Check the console.") end
        end,
    })
    SettingsTab:AddButton({ Name = "Delete Saved Settings", Callback = reset })
    flag("Auto Save Settings", "AutoSave")
    flag("Auto Load Settings", "AutoLoad")
end

if not Hub.current() then return end
Hub.env.scriptreexecuting = false
do
    local display = Hub.display("Hub")
    display.labels = {
        opened = openedAmountLabel, open = openAmountLabel,
        depth = depthLabel, quest = questStatusLabel,
    }
    local frame, revision, activeReader = {}, 0, false
    local nextEggRead = 0
    local flushQueued = false
    local function flushLabels()
        if not Hub.current() or not Hub.ready or Hub.restoring or Hub.stopping then return end
        for key, text in pairs(frame) do display.put(key, text) end
    end
    local function flushPublished()
        flushQueued = false
        flushLabels()
    end
    local function publish(key, text)
        if frame[key] == text then return end
        frame[key] = text
        if flushQueued then return end
        flushQueued = true
        task.defer(flushPublished)
    end
    QuestBot.onStatus = function(text) publish("quest", "Status: " .. text) end

    local function eggValue(egg, opened)
        local ok, text, problem = pcall(Hub.eggText, egg, opened)
        if ok and text then return text end
        Diagnostics.warn(opened and "Egg opened" or "Egg open", ok and problem or text, 30)
        return egg .. (opened and " opened" or " can open") .. ": unavailable"
    end

    local function sampleEggs(ticket, egg)
        if type(egg) ~= "string" or egg == "" then egg = "Cracked Egg" end
        local opened = eggValue(egg, true)
        if ticket ~= revision or not Hub.current() then return end
        local available = eggValue(egg, false)
        if ticket ~= revision or not Hub.current() or Hub.restoring then return end
        publish("opened", opened)
        publish("open", available)
    end

    function Hub.refreshEggs()
        if activeReader or not Hub.current() or Hub.restoring then return end
        activeReader = true
        task.defer(function()
            local ticket = revision
            if Hub.current() and not Hub.restoring then
                nextEggRead = os.clock() + 3
                Diagnostics.run("Egg display", sampleEggs, ticket, settings.egg)
            end
            activeReader = false
            if ticket ~= revision and Hub.current() then Hub.refreshEggs() end
        end)
    end

    function Hub.showEgg()
        revision += 1
        Hub.refreshEggs()
    end

    local function readDepth()
        local block = GetBlock()
        local coord = block and block:GetAttribute("Coord")
        publish("depth", "Current Depth: " .. (coord and tostring(coord.Y) or "JOIN DIGSITE"))
    end

    local reading = false
    local function sampleOther()
        if not Hub.current() or Hub.restoring then return end
        if settings.starplatinum and Diagnostics.questReports then Diagnostics.run("Quest report", QuestBot.report) end
        if settings.someshit == "Best Zone" then Diagnostics.run("Zone refresh", Hub.selectZone, settings.someshit) end
        Diagnostics.run("Depth display", readDepth)
    end

    local function readOther()
        Diagnostics.run("Status data", sampleOther)
        reading = false
    end

    task.defer(function()
        while Hub.current() and not Hub.stopping do
            if Hub.ready and not Hub.restoring then
                if os.clock() >= nextEggRead then Hub.refreshEggs() end
                if not reading then
                    reading = true
                    task.defer(readOther)
                end
                -- The periodic pass also retries transient label failures.
                if not flushQueued then flushLabels() end
            end
            task.wait(1)
        end
    end)
end
-- Keep one forwarding wrapper across hub replacements. Clearing its target on
-- unload leaves any subsequently installed third-party wrapper in place.
do
    local environment = Hub.env
    local record = environment.__NowaitNamecallFilter
    if type(record) ~= "table" or type(record.wrapper) ~= "function"
        or type(record.previous) ~= "function" then
        record = {}
        -- This closure captures only the shared record, never the owning hub.
        record.wrapper = function(self, ...)
            if record.target then
                if self == record.target and getnamecallmethod() == "FireServer" then return nil end
                if self == record.target and getnamecallmethod() == "InvokeServer" then return nil end
            end
            return record.previous(self, ...)
        end
        record.previous = hookmetamethod(game, "__namecall", record.wrapper)
        environment.__NowaitNamecallFilter = record
    end
    local owner = {}
    record.owner, record.target = owner, game:GetService("ReplicatedStorage").Network.Turing_Report
    local setupThread, setupDone
    function Hub.stopNamecallFilter()
        if record.owner == owner then record.owner, record.target = nil, nil end
        local thread = setupThread
        setupThread = nil
        if thread and thread ~= coroutine.running() then pcall(task.cancel, thread) end
    end
    setupThread = task.spawn(function()
        local ok, problem = pcall(function()
            if not Hub.current() or Hub.stopping then return end
            local Turing = require(game:GetService("ReplicatedStorage").Library.Client.Turing)
            if not Hub.current() or Hub.stopping then return end
            for key in pairs(Turing) do
                Turing[key] = nil
                print(key, "nil now")
            end
        end)
        setupDone, setupThread = true, nil
        if not ok then Diagnostics.warn("Client setup", problem) end
    end)
    if setupDone then setupThread = nil end
end

-- Preserve the original once-per-minute Space keepalive with one reusable
-- input and an owned worker. A denied key-up gets one shared cleanup retry.
do
    local environment, key = Hub.env, Enum.KeyCode.Space
    local previous = environment.__NowaitSpaceKeepalive
    if type(previous) == "table" and type(previous.stop) == "function" then pcall(previous.stop) end
    local record = { stopped = false, keyDown = false }
    local function queueRelease(input)
        if environment.__NowaitSpaceRelease then return end
        local pending = { input = input }
        environment.__NowaitSpaceRelease = pending
        -- This retry owns only the held input and can outlive its hub safely.
        task.spawn(function()
            local delay = 2
            while pending.input do
                task.wait(delay)
                if pcall(function() pending.input:SendKey(false, key, false) end) then
                    pending.input = nil
                    if environment.__NowaitSpaceRelease == pending then environment.__NowaitSpaceRelease = nil end
                    return
                end
                delay = math.min(30, delay * 2)
            end
        end)
    end
    local function releaseKey()
        if not record.keyDown or not record.input then return end
        local input = record.input
        record.keyDown = false
        local ok, problem = pcall(function() input:SendKey(false, key, false) end)
        if not ok then
            record.input = nil
            queueRelease(input)
            Diagnostics.warn("Space keepalive key release", problem, 300)
        end
    end
    function Hub.stopSpaceKeepalive()
        record.stopped = true
        local thread = record.thread
        record.thread = nil
        if thread and thread ~= coroutine.running() then pcall(task.cancel, thread) end
        releaseKey()
        record.input = nil
        if environment.__NowaitSpaceKeepalive == record then environment.__NowaitSpaceKeepalive = nil end
        record.stop = nil
    end
    record.stop = Hub.stopSpaceKeepalive
    environment.__NowaitSpaceKeepalive = record
    record.thread = task.spawn(function()
        local ok, problem = pcall(function()
            while task.wait() do
                if record.stopped or not Hub.current() or Hub.stopping then return end
                if not environment.__NowaitSpaceRelease then
                    if not record.input then
                        record.input = game:GetService("UserInputService"):CreateVirtualInput()
                    end
                    record.keyDown = true
                    record.input:SendKey(true, key, false)
                    task.wait()
                    releaseKey()
                    if record.stopped or not Hub.current() or Hub.stopping then return end
                end
                task.wait(60)
            end
        end)
        Hub.stopSpaceKeepalive()
        if not ok then Diagnostics.warn("Space keepalive", problem, 300) end
    end)
end

if not Hub.current() then return end
local initialized, initError = pcall(function() OrionLib:Init() end)
if not Hub.current() then return end
if not initialized then
    Hub.stop()
    warn("[nowait hub] UI initialization failed: " .. tostring(initError))
    return
end
Hub.controls.building = false
if Store.initial then loadsettings(Store.initial) end
Store.initial = nil
if not Hub.current() then return end
Hub.ready = true
Hub.refreshEggs()
Hub.env.scriptloaded = true
print("[nowait hub] V7 + V9 UI ready")
OrionLib:MakeNotification({
    Name = "Script Loaded",
    Content = "Initialization successful!",
    Image = "rbxassetid://17208636609",
    Time = 5,
})
end)
if not startupOk then
    local cleaned, cleanupError = pcall(Hub.stop)
    warn("[nowait hub] Initialization failed: " .. tostring(startupError))
    if not cleaned then warn("[nowait hub] Initialization cleanup failed: " .. tostring(cleanupError)) end
end

