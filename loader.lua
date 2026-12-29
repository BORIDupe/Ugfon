-- Lists every file on the repository's main branch when the picker opens.
local Players = game:GetService("Players")
local CoreGui = game:GetService("CoreGui")
local HttpService = game:GetService("HttpService")
local environment = getgenv()
local owner, repository, branch = "Bori9931", "ugfon", "main"
local treeUrl = ("https://api.github.com/repos/%s/%s/git/trees/%s?recursive=1")
    :format(owner, repository, branch)
local rawBase = ("https://raw.githubusercontent.com/%s/%s/%s/")
    :format(owner, repository, branch)

if environment.__UgfonLoader then
    pcall(function() environment.__UgfonLoader:Destroy() end)
end

local function create(class, parent, properties)
    local object = Instance.new(class)
    for property, value in pairs(properties) do object[property] = value end
    object.Parent = parent
    return object
end

local gui = Instance.new("ScreenGui")
gui.Name = "UgfonScriptLoader"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = true
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
environment.__UgfonLoader = gui

local panel = create("Frame", gui, {
    AnchorPoint = Vector2.new(0.5, 0.5),
    Position = UDim2.fromScale(0.5, 0.5),
    Size = UDim2.new(0.9, 0, 0.75, 0),
    BackgroundColor3 = Color3.fromRGB(22, 25, 32),
    BorderSizePixel = 0,
})
create("UISizeConstraint", panel, {
    MinSize = Vector2.new(260, 260),
    MaxSize = Vector2.new(440, 500),
})
create("UICorner", panel, { CornerRadius = UDim.new(0, 12) })
create("UIStroke", panel, { Color = Color3.fromRGB(63, 72, 88), Thickness = 1 })

create("TextLabel", panel, {
    Position = UDim2.fromOffset(16, 10),
    Size = UDim2.new(1, -112, 0, 28),
    BackgroundTransparency = 1,
    Text = "Choose a file",
    TextColor3 = Color3.fromRGB(244, 247, 255),
    TextSize = 20,
    Font = Enum.Font.GothamBold,
    TextXAlignment = Enum.TextXAlignment.Left,
})
local refreshButton = create("TextButton", panel, {
    AnchorPoint = Vector2.new(1, 0),
    Position = UDim2.new(1, -48, 0, 12),
    Size = UDim2.fromOffset(64, 26),
    BackgroundColor3 = Color3.fromRGB(43, 65, 93),
    BorderSizePixel = 0,
    Text = "Refresh",
    TextColor3 = Color3.fromRGB(247, 249, 255),
    TextSize = 12,
    Font = Enum.Font.GothamSemibold,
})
create("UICorner", refreshButton, { CornerRadius = UDim.new(0, 6) })
local closeButton = create("TextButton", panel, {
    AnchorPoint = Vector2.new(1, 0),
    Position = UDim2.new(1, -12, 0, 10),
    Size = UDim2.fromOffset(28, 28),
    BackgroundTransparency = 1,
    Text = "×",
    TextColor3 = Color3.fromRGB(185, 192, 205),
    TextSize = 22,
    Font = Enum.Font.Gotham,
})
create("TextLabel", panel, {
    Position = UDim2.fromOffset(16, 43),
    Size = UDim2.new(1, -32, 0, 22),
    BackgroundTransparency = 1,
    Text = owner .. "/" .. repository .. " · " .. branch,
    TextColor3 = Color3.fromRGB(160, 171, 190),
    TextSize = 12,
    Font = Enum.Font.Gotham,
    TextXAlignment = Enum.TextXAlignment.Left,
})
local list = create("ScrollingFrame", panel, {
    Position = UDim2.fromOffset(14, 72),
    Size = UDim2.new(1, -28, 1, -108),
    BackgroundColor3 = Color3.fromRGB(28, 33, 43),
    BorderSizePixel = 0,
    ScrollBarThickness = 5,
    CanvasSize = UDim2.fromOffset(0, 0),
    AutomaticCanvasSize = Enum.AutomaticSize.Y,
    ScrollingDirection = Enum.ScrollingDirection.Y,
})
create("UICorner", list, { CornerRadius = UDim.new(0, 8) })
create("UIPadding", list, {
    PaddingTop = UDim.new(0, 7),
    PaddingBottom = UDim.new(0, 7),
    PaddingLeft = UDim.new(0, 7),
    PaddingRight = UDim.new(0, 7),
})
create("UIListLayout", list, {
    Padding = UDim.new(0, 5),
    SortOrder = Enum.SortOrder.LayoutOrder,
})
local status = create("TextLabel", panel, {
    Position = UDim2.new(0, 16, 1, -30),
    Size = UDim2.new(1, -32, 0, 22),
    BackgroundTransparency = 1,
    Text = "Loading repository files...",
    TextColor3 = Color3.fromRGB(160, 171, 190),
    TextSize = 12,
    Font = Enum.Font.Gotham,
    TextXAlignment = Enum.TextXAlignment.Left,
    TextTruncate = Enum.TextTruncate.AtEnd,
})

local busy = false
local buttons = {}
local function encodedPath(path)
    return (path:gsub("[^/]+", function(segment)
        return HttpService:UrlEncode(segment)
    end))
end
local function runFile(path)
    if busy then return end
    busy = true
    refreshButton.Active = false
    status.Text = "Loading " .. path .. "..."
    task.spawn(function()
        local ok, result = pcall(function()
            local source = game:HttpGet(rawBase .. encodedPath(path))
            if type(source) ~= "string" or source == "" then error("Empty file", 0) end
            local run, compileError = loadstring(source)
            if not run then error(compileError or "This file is not Luau code", 0) end
            environment.__UgfonSelectedScript = path
            gui.Enabled = false
            run()
        end)
        if environment.__UgfonLoader ~= gui or not gui.Parent then return end
        if ok then
            environment.__UgfonLoader = nil
            gui:Destroy()
        else
            gui.Enabled = true
            warn("[ugfon loader] " .. tostring(result))
            status.Text = "Could not run " .. path .. ". Check the console."
            refreshButton.Active = true
            busy = false
        end
    end)
end
local function showFiles(files)
    for _, button in ipairs(buttons) do button:Destroy() end
    table.clear(buttons)
    for index, path in ipairs(files) do
        local button = create("TextButton", list, {
            LayoutOrder = index,
            Size = UDim2.new(1, -3, 0, 36),
            BackgroundColor3 = Color3.fromRGB(43, 65, 93),
            BorderSizePixel = 0,
            Text = "  " .. path,
            TextColor3 = Color3.fromRGB(247, 249, 255),
            TextSize = 14,
            Font = Enum.Font.GothamSemibold,
            TextXAlignment = Enum.TextXAlignment.Left,
            TextTruncate = Enum.TextTruncate.AtEnd,
        })
        create("UICorner", button, { CornerRadius = UDim.new(0, 6) })
        button.Activated:Connect(function() runFile(path) end)
        table.insert(buttons, button)
    end
    status.Text = ("%d files · Select one to run"):format(#files)
end
local function refresh()
    if busy then return end
    busy = true
    refreshButton.Active = false
    status.Text = "Loading repository files..."
    task.spawn(function()
        local ok, result = pcall(function()
            local response = HttpService:JSONDecode(game:HttpGet(treeUrl))
            if type(response) ~= "table" or type(response.tree) ~= "table" then
                error("GitHub did not return a repository file list", 0)
            end
            if response.truncated then error("GitHub returned an incomplete file list", 0) end
            local files = {}
            for _, entry in ipairs(response.tree) do
                if entry.type == "blob" and type(entry.path) == "string" then
                    table.insert(files, entry.path)
                end
            end
            table.sort(files, function(a, b) return a:lower() < b:lower() end)
            return files
        end)
        if environment.__UgfonLoader ~= gui or not gui.Parent then return end
        busy = false
        refreshButton.Active = true
        if ok then
            showFiles(result)
        else
            warn("[ugfon loader] " .. tostring(result))
            status.Text = "Could not list files. Press Refresh to retry."
        end
    end)
end

refreshButton.Activated:Connect(refresh)
closeButton.Activated:Connect(function()
    if environment.__UgfonLoader == gui then environment.__UgfonLoader = nil end
    gui:Destroy()
end)

local parent = CoreGui
if type(gethui) == "function" then
    local ok, result = pcall(gethui)
    if ok and result then parent = result end
end
local ok = pcall(function() gui.Parent = parent end)
if not ok then gui.Parent = Players.LocalPlayer:WaitForChild("PlayerGui") end
refresh()

