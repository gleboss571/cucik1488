-- BeesmasLightTracker v2 (Server-driven: PlayerAbilityEvent + RetrievePlayerStats)
-- Считает прогресс 0/25 напрямую по серверным обновлениям пассивки, а не по пропаже Part.
-- Вкл/выкл окна: F9 | Полная выгрузка: getgenv().__beesmasLightStop()

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local LocalPlayer = Players.LocalPlayer
local PlayerGui = LocalPlayer:WaitForChild("PlayerGui")
local Events = ReplicatedStorage:WaitForChild("Events")

if getgenv().__beesmasLightStop then
	pcall(getgenv().__beesmasLightStop)
end

local COOLDOWN_TIME = 20
local TARGET_AMOUNT = 25
local CD_CHECK_INTERVAL = 1
local LOGS = true -- оставь true на первый тест, чтобы увидеть точный tag/поля из PlayerAbilityEvent

local currentCount = 0
local timerActive = false
local endTime = 0
local lastCooldownState = nil

local conns = {}
local pollThread = nil

local function log(...)
	if LOGS then
		print("[BeesmasLights]", ...)
	end
end

-- ============================================================
-- SERVER DATA PARSERS
-- ============================================================

local function extractCountFromTable(tbl)
	if type(tbl) ~= "table" then return nil end
	local vals = rawget(tbl, "Values")
	if type(vals) == "table" then
		local v = tonumber(vals[1])
		if v then return v end
	end
	for _, key in ipairs({ "Count", "Progress", "Stacks", "Val", "Value", "Tokens" }) do
		local v = tonumber(rawget(tbl, key))
		if v then return v end
	end
	return nil
end

local function findBeesmasLights(data, visited, depth)
	visited = visited or {}
	depth = depth or 0
	if depth > 20 or type(data) ~= "table" or visited[data] then
		return nil
	end
	visited[data] = true

	local direct = rawget(data, "Beesmas Lights")
	if type(direct) == "table" then
		return direct
	end
	for k, v in pairs(data) do
		if k == "Beesmas Lights" and type(v) == "table" then
			return v
		end
		if type(v) == "table" then
			local found = findBeesmasLights(v, visited, depth + 1)
			if found then return found end
		end
	end
	return nil
end

local function getBeesmasLightsStats()
	local fn = Events:FindFirstChild("RetrievePlayerStats")
	if not fn or not fn:IsA("RemoteFunction") then
		return nil
	end
	local ok, stats = pcall(function()
		return fn:InvokeServer()
	end)
	if not ok or type(stats) ~= "table" then
		return nil
	end
	return findBeesmasLights(stats)
end

-- ============================================================
-- GUI (компактная)
-- ============================================================

local oldGui = PlayerGui:FindFirstChild("BeesmasLightTracker")
if oldGui then
	oldGui:Destroy()
end

local sg = Instance.new("ScreenGui")
sg.Name = "BeesmasLightTracker"
sg.ResetOnSpawn = false
sg.IgnoreGuiInset = true
sg.Parent = PlayerGui

local main = Instance.new("Frame")
main.Size = UDim2.new(0, 180, 0, 100)
main.Position = UDim2.new(0.5, -90, 0.92, -50)
main.BackgroundColor3 = Color3.fromRGB(25, 25, 35)
main.BackgroundTransparency = 0.15
main.BorderSizePixel = 0
main.Active = true
main.Draggable = true
main.Parent = sg
Instance.new("UICorner", main).CornerRadius = UDim.new(0, 6)

local cdLabel = Instance.new("TextLabel")
cdLabel.Size = UDim2.new(1, -24, 0, 16)
cdLabel.Position = UDim2.new(0, 6, 0, 4)
cdLabel.BackgroundTransparency = 1
cdLabel.Text = "⏳ ..."
cdLabel.TextColor3 = Color3.new(1, 1, 1)
cdLabel.Font = Enum.Font.GothamBold
cdLabel.TextSize = 11
cdLabel.TextXAlignment = Enum.TextXAlignment.Left
cdLabel.Parent = main

local closeBtn = Instance.new("TextButton")
closeBtn.Size = UDim2.new(0, 16, 0, 16)
closeBtn.Position = UDim2.new(1, -20, 0, 4)
closeBtn.BackgroundColor3 = Color3.fromRGB(180, 50, 50)
closeBtn.Text = "X"
closeBtn.TextColor3 = Color3.new(1, 1, 1)
closeBtn.Font = Enum.Font.GothamBold
closeBtn.TextSize = 10
closeBtn.Parent = main
Instance.new("UICorner", closeBtn).CornerRadius = UDim.new(0, 4)
table.insert(conns, closeBtn.MouseButton1Click:Connect(function()
	sg.Enabled = false
end))

local counterLabel = Instance.new("TextLabel")
counterLabel.Size = UDim2.new(1, 0, 0, 22)
counterLabel.Position = UDim2.new(0, 0, 0, 22)
counterLabel.BackgroundTransparency = 1
counterLabel.Text = "0/" .. TARGET_AMOUNT
counterLabel.TextColor3 = Color3.new(1, 1, 1)
counterLabel.Font = Enum.Font.GothamBold
counterLabel.TextSize = 18
counterLabel.Parent = main

local progressBg = Instance.new("Frame")
progressBg.Size = UDim2.new(0.88, 0, 0, 8)
progressBg.Position = UDim2.new(0.06, 0, 0, 48)
progressBg.BackgroundColor3 = Color3.fromRGB(40, 40, 50)
progressBg.BorderSizePixel = 0
progressBg.Parent = main
Instance.new("UICorner", progressBg).CornerRadius = UDim.new(0, 4)

local progressBar = Instance.new("Frame")
progressBar.Size = UDim2.new(0, 0, 1, 0)
progressBar.BackgroundColor3 = Color3.fromRGB(80, 220, 80)
progressBar.BorderSizePixel = 0
progressBar.Parent = progressBg
Instance.new("UICorner", progressBar).CornerRadius = UDim.new(0, 4)

local timerLabel = Instance.new("TextLabel")
timerLabel.Size = UDim2.new(1, 0, 0, 28)
timerLabel.Position = UDim2.new(0, 0, 0, 60)
timerLabel.BackgroundTransparency = 1
timerLabel.Text = ""
timerLabel.TextColor3 = Color3.fromRGB(255, 200, 60)
timerLabel.Font = Enum.Font.GothamBold
timerLabel.TextSize = 20
timerLabel.Parent = main

local function updateDisplay()
	counterLabel.Text = string.format("%d/%d", currentCount, TARGET_AMOUNT)
	progressBar.Size = UDim2.new(math.clamp(currentCount / TARGET_AMOUNT, 0, 1), 0, 1, 0)
	if timerActive then
		local rem = endTime - tick()
		if rem <= 0 then
			timerLabel.Text = ""
			timerActive = false
		else
			timerLabel.Text = string.format("%.1fs", rem)
		end
	else
		timerLabel.Text = ""
	end
end

local function triggerCooldown(customDur)
	local dur = (type(customDur) == "number" and customDur > 0) and customDur or COOLDOWN_TIME
	timerActive = true
	endTime = tick() + dur
	currentCount = 0
	cdLabel.Text = "🔴 КД"
	cdLabel.TextColor3 = Color3.fromRGB(255, 80, 80)
	updateDisplay()
end

-- ============================================================
-- 1) PlayerAbilityEvent (точный серверный счётчик пассивки)
-- ============================================================

local pae = Events:FindFirstChild("PlayerAbilityEvent")
if pae and pae:IsA("RemoteEvent") then
	table.insert(conns, pae.OnClientEvent:Connect(function(data)
		if type(data) ~= "table" then return end
		for tag, info in pairs(data) do
			if type(tag) == "string" and type(info) == "table" then
				local lower = tag:lower()
				if lower:find("beesmas", 1, true) or lower:find("light", 1, true) then
					local action = rawget(info, "Action")
					local val = extractCountFromTable(info)
					log("PAE", tag, "action=" .. tostring(action), "val=" .. tostring(val), "cd=" .. tostring(rawget(info, "OnCooldown")))

					if rawget(info, "OnCooldown") == true or action == "Cooldown" or action == "Trigger" then
						triggerCooldown(tonumber(rawget(info, "Dur")) or tonumber(rawget(info, "Duration")))
					elseif val ~= nil then
						currentCount = math.clamp(math.floor(val), 0, TARGET_AMOUNT)
						if currentCount >= TARGET_AMOUNT then
							triggerCooldown(COOLDOWN_TIME)
						else
							updateDisplay()
						end
					end
				end
			end
		end
	end))
	log("Hooked PlayerAbilityEvent")
else
	log("WARNING: PlayerAbilityEvent not found in ReplicatedStorage.Events")
end

-- ============================================================
-- 2) RetrievePlayerStats (синхронизация КД и прогресса)
-- ============================================================

pollThread = task.spawn(function()
	while true do
		local bl = getBeesmasLightsStats()
		if type(bl) == "table" then
			local onCooldown = bl.OnCooldown
			local statCount = extractCountFromTable(bl)
			if statCount ~= nil and not onCooldown then
				currentCount = math.clamp(math.floor(statCount), 0, TARGET_AMOUNT)
			end

			if onCooldown == true then
				cdLabel.Text = "🔴 КД"
				cdLabel.TextColor3 = Color3.fromRGB(255, 80, 80)
				if lastCooldownState ~= true then
					log("Beesmas Lights КД -> таймер", COOLDOWN_TIME .. "с")
					triggerCooldown(COOLDOWN_TIME)
				end
			elseif onCooldown == false then
				cdLabel.Text = "🟢 ГОТОВ"
				cdLabel.TextColor3 = Color3.fromRGB(80, 255, 80)
			else
				cdLabel.Text = "❌ ?"
				cdLabel.TextColor3 = Color3.fromRGB(255, 220, 80)
			end
			lastCooldownState = onCooldown
		else
			cdLabel.Text = "❌ ?"
			cdLabel.TextColor3 = Color3.fromRGB(255, 220, 80)
		end
		updateDisplay()
		task.wait(CD_CHECK_INTERVAL)
	end
end)

table.insert(conns, RunService.Heartbeat:Connect(updateDisplay))

table.insert(conns, UserInputService.InputBegan:Connect(function(input, gp)
	if gp then return end
	if input.KeyCode == Enum.KeyCode.F9 then
		sg.Enabled = not sg.Enabled
	end
end))

getgenv().__beesmasLightStop = function()
	if pollThread then
		pcall(task.cancel, pollThread)
		pollThread = nil
	end
	for _, c in ipairs(conns) do
		pcall(function() c:Disconnect() end)
	end
	table.clear(conns)
	if sg and sg.Parent then
		sg:Destroy()
	end
	getgenv().__beesmasLightStop = nil
	log("Stopped")
end

updateDisplay()
log("Ready | F9 = toggle")
