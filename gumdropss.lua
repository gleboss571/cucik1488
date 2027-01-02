-- Star Aura Tracker + Gumdrops Counter
-- Только отслеживание аур (Gummy / Scorch) и подсчёт использованных Gumdrops

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LP = Players.LocalPlayer
local Events = ReplicatedStorage:WaitForChild("Events")

-- ===============================
-- НАСТРОЙКИ
-- ===============================
local AURA_DURATION = 45
local COOLDOWN      = 15

-- ===============================
-- СОСТОЯНИЕ
-- ===============================
local gummyRemaining  = 0
local scorchRemaining = 0
local gummyVisible    = false
local scorchVisible   = false
local gummyApplied    = false
local scorchApplied   = false
local gummyEndTime    = 0
local scorchEndTime   = 0

-- Gumdrops
local gumdropsCount      = 0
local counting           = false
local cooldownEnd        = 0
local phase              = "IDLE"
local lastGumdropsResult = -1

-- ===============================
-- HOOK: GUMDROPS
-- ===============================
local function argsMentionGumdrop(args)
    for i = 1, #args do
        local a = args[i]
        if type(a) == "string" and a:find("Gumdrop") then return true end
        if type(a) == "table" then
            for _, v in pairs(a) do
                if type(v) == "string" and v:find("Gumdrop") then return true end
            end
        end
    end
    return false
end

local oldNamecall
oldNamecall = hookmetamethod(game, "__namecall", function(self, ...)
    if getnamecallmethod() == "FireServer" and counting then
        local args = {...}
        if argsMentionGumdrop(args) then
            gumdropsCount = gumdropsCount + 1
        end
    end
    return oldNamecall(self, ...)
end)

-- ===============================
-- SERVER BUFF EVENT
-- ===============================
local SBE = Events and Events:FindFirstChild("ServerBuffEvent")
if SBE then
    SBE.OnClientEvent:Connect(function(action, buffName, arg3, arg4)
        if action == "Apply" then
            local dur = AURA_DURATION
            if type(arg4) == "number" and arg4 > 0 then
                dur = arg4
            elseif type(arg3) == "number" and arg3 > 0 and arg3 < 1000 then
                dur = arg3
            end
            if buffName == "Gummy Star Aura" and not gummyVisible then
                gummyApplied = true
                gummyVisible = true
                gummyEndTime = tick() + dur
                gummyRemaining = dur
            end
            if buffName == "Scorching Star Aura" and not scorchVisible then
                scorchApplied = true
                scorchVisible = true
                scorchEndTime = tick() + dur
                scorchRemaining = dur
            end
        end
        if action == "Remove" then
            if buffName == "Gummy Star Aura" then
                gummyApplied = false
                gummyEndTime = 0
                gummyRemaining = 0
                gummyVisible = false
            end
            if buffName == "Scorching Star Aura" then
                scorchApplied = false
                scorchEndTime = 0
                scorchRemaining = 0
                scorchVisible = false
            end
        end
    end)
end

-- ===============================
-- GUI
-- ===============================
local playerGui = LP:WaitForChild("PlayerGui")
local oldGui = playerGui:FindFirstChild("StarAuraGUI")
if oldGui then oldGui:Destroy() end

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "StarAuraGUI"
screenGui.ResetOnSpawn = false
screenGui.Parent = playerGui

local frame = Instance.new("Frame")
frame.Size = UDim2.new(0, 220, 0, 88)
frame.Position = UDim2.new(1, -230, 0, 10)
frame.BackgroundColor3 = Color3.fromRGB(15, 15, 20)
frame.BackgroundTransparency = 0.15
frame.BorderSizePixel = 0
frame.Active = true
frame.Draggable = true
frame.Parent = screenGui

local gummyLabel = Instance.new("TextLabel")
gummyLabel.Size = UDim2.new(1, -10, 0, 16)
gummyLabel.Position = UDim2.new(0, 5, 0, 4)
gummyLabel.BackgroundTransparency = 1
gummyLabel.Text = ""
gummyLabel.TextColor3 = Color3.fromRGB(100, 220, 100)
gummyLabel.Font = Enum.Font.GothamBold
gummyLabel.TextSize = 12
gummyLabel.TextXAlignment = Enum.TextXAlignment.Left
gummyLabel.Visible = false
gummyLabel.Parent = frame

local gummyBarBg = Instance.new("Frame")
gummyBarBg.Size = UDim2.new(1, -10, 0, 5)
gummyBarBg.Position = UDim2.new(0, 5, 0, 21)
gummyBarBg.BackgroundColor3 = Color3.fromRGB(40, 40, 45)
gummyBarBg.BorderSizePixel = 0
gummyBarBg.Visible = false
gummyBarBg.Parent = frame

local gummyBarFill = Instance.new("Frame")
gummyBarFill.Size = UDim2.new(0, 0, 1, 0)
gummyBarFill.BackgroundColor3 = Color3.fromRGB(100, 220, 100)
gummyBarFill.BorderSizePixel = 0
gummyBarFill.Parent = gummyBarBg

local scorchLabel = Instance.new("TextLabel")
scorchLabel.Size = UDim2.new(1, -10, 0, 16)
scorchLabel.Position = UDim2.new(0, 5, 0, 29)
scorchLabel.BackgroundTransparency = 1
scorchLabel.Text = ""
scorchLabel.TextColor3 = Color3.fromRGB(255, 140, 40)
scorchLabel.Font = Enum.Font.GothamBold
scorchLabel.TextSize = 12
scorchLabel.TextXAlignment = Enum.TextXAlignment.Left
scorchLabel.Visible = false
scorchLabel.Parent = frame

local scorchBarBg = Instance.new("Frame")
scorchBarBg.Size = UDim2.new(1, -10, 0, 5)
scorchBarBg.Position = UDim2.new(0, 5, 0, 46)
scorchBarBg.BackgroundColor3 = Color3.fromRGB(40, 40, 45)
scorchBarBg.BorderSizePixel = 0
scorchBarBg.Visible = false
scorchBarBg.Parent = frame

local scorchBarFill = Instance.new("Frame")
scorchBarFill.Size = UDim2.new(0, 0, 1, 0)
scorchBarFill.BackgroundColor3 = Color3.fromRGB(255, 140, 40)
scorchBarFill.BorderSizePixel = 0
scorchBarFill.Parent = scorchBarBg

local gumdropsLabel = Instance.new("TextLabel")
gumdropsLabel.Size = UDim2.new(1, -10, 0, 14)
gumdropsLabel.Position = UDim2.new(0, 5, 0, 54)
gumdropsLabel.BackgroundTransparency = 1
gumdropsLabel.Text = ""
gumdropsLabel.TextColor3 = Color3.fromRGB(220, 100, 220)
gumdropsLabel.Font = Enum.Font.GothamBold
gumdropsLabel.TextSize = 11
gumdropsLabel.TextXAlignment = Enum.TextXAlignment.Left
gumdropsLabel.Visible = false
gumdropsLabel.Parent = frame

local statusLabel = Instance.new("TextLabel")
statusLabel.Size = UDim2.new(1, -10, 0, 14)
statusLabel.Position = UDim2.new(0, 5, 0, 70)
statusLabel.BackgroundTransparency = 1
statusLabel.Text = "WAIT"
statusLabel.TextColor3 = Color3.fromRGB(180, 180, 180)
statusLabel.Font = Enum.Font.Gotham
statusLabel.TextSize = 10
statusLabel.TextXAlignment = Enum.TextXAlignment.Left
statusLabel.Parent = frame

-- ===============================
-- GUI UPDATE
-- ===============================
task.spawn(function()
    while true do
        if gummyVisible then
            gummyRemaining = math.max(0, gummyEndTime - tick())
            if gummyRemaining <= 0 then
                gummyVisible = false
                gummyApplied = false
            end
        end
        if scorchVisible then
            scorchRemaining = math.max(0, scorchEndTime - tick())
            if scorchRemaining <= 0 then
                scorchVisible = false
                scorchApplied = false
            end
        end

        gummyLabel.Visible = gummyVisible
        gummyBarBg.Visible = gummyVisible
        if gummyVisible then
            gummyLabel.Text = string.format("Gummy: %.1fs", gummyRemaining)
            gummyBarFill.Size = UDim2.new(math.min(1, gummyRemaining / AURA_DURATION), 0, 1, 0)
        end

        scorchLabel.Visible = scorchVisible
        scorchBarBg.Visible = scorchVisible
        if scorchVisible then
            scorchLabel.Text = string.format("Scorch: %.1fs", scorchRemaining)
            scorchBarFill.Size = UDim2.new(math.min(1, scorchRemaining / AURA_DURATION), 0, 1, 0)
        end

        if phase == "COUNTING" then
            gumdropsLabel.Visible = true
            gumdropsLabel.Text = string.format("Gumdrops: %d", gumdropsCount)
            gumdropsLabel.TextColor3 = Color3.fromRGB(220, 100, 220)
        elseif lastGumdropsResult >= 0 then
            gumdropsLabel.Visible = true
            gumdropsLabel.Text = string.format("Last: %d Gumdrops", lastGumdropsResult)
            gumdropsLabel.TextColor3 = Color3.fromRGB(150, 150, 150)
        else
            gumdropsLabel.Visible = false
        end

        if phase == "AURA" then
            statusLabel.Text = "AURA"
        elseif phase == "COOLDOWN" then
            statusLabel.Text = string.format("CD: %.0fs", math.max(0, cooldownEnd - tick()))
        elseif phase == "COUNTING" then
            statusLabel.Text = "COUNT"
        else
            statusLabel.Text = "WAIT"
        end

        task.wait(0.1)
    end
end)

-- ===============================
-- STATE MACHINE (Gumdrops)
-- ===============================
task.spawn(function()
    local wasGummyActive = false
    while true do
        local gummyNow = gummyApplied and gummyVisible and gummyRemaining > 0
        if not wasGummyActive and gummyNow then
            if counting then
                lastGumdropsResult = gumdropsCount
            end
            counting = false
            gumdropsCount = 0
            cooldownEnd = 0
            phase = "AURA"
        end
        if wasGummyActive and not gummyNow then
            lastGumdropsResult = -1
            counting = false
            cooldownEnd = tick() + COOLDOWN
            phase = "COOLDOWN"
        end
        if phase == "COOLDOWN" and tick() >= cooldownEnd then
            counting = true
            gumdropsCount = 0
            phase = "COUNTING"
        end
        wasGummyActive = gummyNow
        task.wait(0.2)
    end
end)

-- ===============================
-- RESPAWN RESET
-- ===============================
LP.CharacterAdded:Connect(function()
    gumdropsCount = 0
    counting = false
    cooldownEnd = 0
    lastGumdropsResult = -1
    phase = "IDLE"
    gummyVisible = false
    scorchVisible = false
    gummyApplied = false
    scorchApplied = false
    gummyEndTime = 0
    scorchEndTime = 0
end)

print("[StarAuraTracker] ready")
