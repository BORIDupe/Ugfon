local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local Hub = { env = getgenv(), workers = {}, connections = {}, ready = false, closed = false }
local settings = {
    TNTCrateInterval = 5, TNTInterval = 5, GoUpAt = 255, FarmBatch = 8, UI = {},
}

function Hub.current()
    return not Hub.closed and Hub.env.__NowaitHub == Hub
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

function Motion.wait(seconds)
    local deadline = os.clock() + seconds
    while Motion.allowed() do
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
    if Hub.stopAntiIdle then pcall(Hub.stopAntiIdle) end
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
if queueonteleport then queueonteleport("loadstring(readfile('hub.lua'))()") end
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
        setthreadidentity(2)
        local a = require(module)
        setthreadidentity(8)
        return a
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
    local a = math.huge
    local closest = nil
    local me = game.Players.LocalPlayer
    local hrp = me.Character and me.Character:FindFirstChild("HumanoidRootPart")
    if not hrp then return nil end
    for i,v in pairs(workspace.__THINGS.Breakables:GetChildren()) do
        if v.Name ~= "Highlight" then
            local o = v:GetAttribute("OwnerUsername")
            if not o or o == me.Name then
                local m = (v:GetPivot().Position - hrp.Position).Magnitude
                if m < a then a = m closest = v.Name end
            end
        end
    end
    return closest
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
    end
    worker.job = job
    Motion.restoreCollisions(true)
    if running then return end
    Hub.workers[key] = worker
    task.defer(function()
        local previous, failures = nil, 0
        while Hub.current() and not Hub.stopping and worker.job and settings[key] == true do
            local current = worker.job
            if not Hub.ready or Hub.restoring then
                task.wait(0.1)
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
    Farm = { breakables = Breakables, byZone = byZone, ready = false, bad = {}, fails = {}, lastZone = {} }

    Farm.events = { Comet = {}, Pinata = {}, LuckyBlock = {} }
    function Farm.indexEvent(name, model, id)
        local bucket
        if id:find("comet", 1, true) then bucket = Farm.events.Comet
        elseif id:find("pinata", 1, true) or id:find("piata", 1, true) then bucket = Farm.events.Pinata
        elseif id:find("luckyblock", 1, true) then bucket = Farm.events.LuckyBlock end
        if bucket then
            bucket[name] = model
            byName[name].eventBucket = bucket
        end
    end

    local function cacheRemove(name, model)
        if model and allM[name] ~= model then return end
        local e = byName[name]
        if e then
            if e.eventBucket then e.eventBucket[name] = nil end
            local z = byZone[e.zone]
            if z then
                z[name] = nil
                if not next(z) then byZone[e.zone] = nil end
            end
            byName[name] = nil
        end
        healthOf[name] = nil; gifts[name] = nil; bidOf[name] = nil; posOf[name] = nil; allM[name] = nil
    end

    local function cacheAdd(m, retried)
        if not Hub.current() or m.Parent ~= Breakables or not m:IsA("Model") then return end
        local owner = m:GetAttribute("OwnerUsername")
        if owner and owner ~= myName then return end
        local zone = m:GetAttribute("ParentID")
        if not zone then
            if not retried then
                task.delay(0.3, function() if m.Parent == Breakables then cacheAdd(m, true) end end)
                return
            end
            zone = "?"
        end
        local name = m.Name
        if allM[name] == m then return end
        if byName[name] then cacheRemove(name) end
        local z = byZone[zone]
        if not z then z = {}; byZone[zone] = z end
        z[name] = m
        byName[name] = { zone = zone }
        allM[name] = m
        local bid = m:GetAttribute("BreakableID")
        bidOf[name] = bid and Reg.norm(bid) or ""
        Farm.indexEvent(name, m, bidOf[name])
        if bidOf[name] == "" and Farm.ready then
            task.delay(0.5, function()
                if not Hub.current() or allM[name] ~= m then return end
                bidOf[name] = Reg.norm(m:GetAttribute("BreakableID") or "")
                Farm.indexEvent(name, m, bidOf[name])
            end)
        end
        if owner == myName and bid and string.find(bid, "Gift", 1, true) then gifts[name] = m end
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

    task.spawn(function()
        while Hub.current() do
            task.wait(15)
            if not Hub.current() then break end
            for name, model in pairs(allM) do
                if model.Parent ~= Breakables then cacheRemove(name, model) end
            end
        end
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

    local lastSend, lastSig = 0, ""
    function Farm.SendPets(targets)
        if not Motion.allowed() or #targets == 0 then return end
        local now = os.clock()
        local sig = targets[1].Name .. "|" .. #targets
        if sig == lastSig and now - lastSend < 0.5 then return end
        lastSig, lastSend = sig, now
        local pets = PetModule.GetByPlayer(LP)
        if not pets then return end
        local i = 0
        for _, pet in pairs(pets) do
            if not Motion.allowed() then return end
            i += 1
            local t = targets[(i - 1) % #targets + 1]
            pcall(function()
                if type(pet.SetTarget) == "function" then pet:SetTarget(t)
                elseif type(pet.SetTargetWithoutNetworking) == "function" then pet:SetTargetWithoutNetworking(t) end
            end)
        end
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

    local function coinPos(m)
        local n = m.Name
        local p = posOf[n]
        if not p then p = m:GetPivot().Position; posOf[n] = p end
        return p
    end

    function Farm.Nearest(n, words, zoneId)
        local hrp = getHRP()
        if not hrp then return {} end
        refreshVip()
        local pos = hrp.Position
        local src
        if zoneId then src = byZone[zoneId] or {} else src = allM end
        local best, bd = {}, {}
        for name, m in next, src do
            if m.Parent and (not words or matchWords(bidOf[name], words)) then
                local d = (coinPos(m) - pos).Magnitude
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

    local liveAt = 0
    function Farm.LiveScan(n, words, zoneId)
        if os.clock() < liveAt then return {} end
        liveAt = os.clock() + 1
        local hrp = getHRP()
        if not hrp then return {} end
        refreshVip()
        local pos, list, d = hrp.Position, {}, {}
        for _, m in ipairs(Breakables:GetChildren()) do
            if m:IsA("Model") then
                local owner = m:GetAttribute("OwnerUsername")
                if not owner or owner == myName then
                    local bid = m:GetAttribute("BreakableID")
                    local lb = bid and Reg.norm(bid) or ""
                    if (not words or matchWords(lb, words)) and (not zoneId or m:GetAttribute("ParentID") == zoneId) then
                        list[#list + 1] = m
                        d[m] = (m:GetPivot().Position - pos).Magnitude
                    end
                end
            end
        end
        table.sort(list, function(a, b) return d[a] < d[b] end)
        local out = {}
        for i = 1, math.min(n, #list) do out[i] = list[i] end
        return out
    end

    local VIP_ID = "vipdiamondpile"
    local vip = {}
    local VIP = { range = 60, arrival = 6, targets = 8, attempts = 2, recover = 10 }

    function Farm.resetTravel()
        vip, centered, nextMove, trip = {}, nil, 0, nil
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
        if #targets == 0 then targets = Farm.LiveScan(batch or 8, words or { "diamond" }, best.id) end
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
            if #list == 0 then list = Farm.LiveScan(batch, words, zoneId) end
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

    local skipUntil, lastPick, lastPickT = {}, nil, 0
    local cachedClosest, cachedClosestAt, cachedClosestPos = nil, 0, nil
    function Farm.Closest()
        local hrp = getHRP()
        if not hrp then return nil end
        local pos, now = hrp.Position, os.clock()
        if cachedClosest and now - cachedClosestAt < 0.2 and cachedClosest.Parent == Breakables
            and cachedClosestPos and (pos - cachedClosestPos).Magnitude < 12
            and (not skipUntil[cachedClosest.Name] or skipUntil[cachedClosest.Name] <= now) then
            local owner = cachedClosest:GetAttribute("OwnerUsername")
            if not owner or owner == myName then return cachedClosest end
        end
        local best, bd
        for _, m in ipairs(Breakables:GetChildren()) do
            if m:IsA("Model") and not (skipUntil[m.Name] and skipUntil[m.Name] > now) then
                local owner = m:GetAttribute("OwnerUsername")
                if not owner or owner == myName then
                    local d = (m:GetPivot().Position - pos).Magnitude
                    if not bd or d < bd then best, bd = m, d end
                end
            end
        end
        if best then
            if best == lastPick then
                if now - lastPickT > 8 then skipUntil[best.Name] = now + 15; lastPick = nil end
            else
                lastPick, lastPickT = best, now
            end
        end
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
        -- Keep settings for controls supplied by other selectable scripts.
        local current = table.clone(settings.UI)
        for _, r in ipairs(UIS.order) do
            local value = r.last
            if (value == nil or r.kind == "bind") and r.el and r.el.Value ~= nil then value = r.el.Value end
            if value ~= nil then current[r.key] = encode(value) end
        end
        settings.UI = current
    end

    local function savedValue(r, profile, ui)
        local raw = ui[r.key]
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
        local breakables = workspace.__THINGS.Breakables
        local targets = {}
        for _, model in ipairs(breakables:GetChildren()) do
            if model:IsA("Model") and model:GetAttribute("ParentID") == "TimeTrial" then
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

function loadsettings(profile)
    if not Hub.current() or Hub.restoring or Hub.controls.building then return false end
    if not profile then profile = Store.readProfile() end
    if type(profile) ~= "table" or not Hub.current() then return false end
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
task.spawn(function()
local target = game:GetService("ReplicatedStorage").Network.Turing_Report

local oldNamecall

oldNamecall = hookmetamethod(game, "__namecall", function(self, ...)
    if self == target and getnamecallmethod() == "FireServer" then
        return nil
    end
    if self == target and getnamecallmethod() == "InvokeServer" then
        return nil
    end

    return oldNamecall(self, ...)
end)

local Turing = require(game:GetService("ReplicatedStorage").Library.Client.Turing)

for key in pairs(Turing) do
    Turing[key] = nil
    print(key, "nil now")
end

end)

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

