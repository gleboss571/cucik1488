-- Petal TP v10.5 (Event Scanner + Early Return + RED_URGENT Bypass + Clean Unload)
-- Нажми TOGGLE_KEY (G) для вкл/выкл | Полная выгрузка: getgenv().__petalStop() или PT.Stop()
-- НЕ телепортируется пока все пчёлы не в заданной зоне

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")

local LP = Players.LocalPlayer
local Events = ReplicatedStorage:FindFirstChild("Events")

if getgenv().__petalStop then
	pcall(getgenv().__petalStop)
end

-- ===============================
-- НАСТРОЙКИ
-- ===============================
local TOGGLE_KEY          = Enum.KeyCode.G
local TP_INTERVAL         = 3.5
local PETAL_WAIT          = 0.11 -- максимальное ожидание (обычно возвращается раньше по Apply / пропаже)
local RED_URGENT          = 3
local RED_URGENT_COOLDOWN = 0.25 -- минимальная пауза между срочными RED_URGENT ТП
local REFRESH_THRESHOLD   = 2
local BUFF_CAP            = 4
local LOGS                = false
local DEBUG_LOGS          = false

-- ЗОНА ПЧЁЛ (XZ прямоугольник, Y игнорируется)
local BEE_ZONE = {
	minX = -537.67,
	maxX = -444.33,
	minZ = 476.75,
	maxZ = 590.94,
}

-- ПОЛЯ С ИМЕНАМИ
local HEIGHT_ZONES = {
	{ min = 20,  max = 30,  tpMin = 27, minX = -254.52, maxX = -166.23, minZ = 105.47, maxZ = 244.76, name = "Sunflower" },
	{ min = 36,  max = 47,  tpMin = 43, minX = -403,    maxX = -258,    minZ = 83,     maxZ = 175,    name = "Rose" },
	{ min = 44,  max = 50,  tpMin = 44, minX = -222.51, maxX = -136.08, minZ = -62.96, maxZ = 40.55,  name = "Strawberry" },
	{ min = 87,  max = 100, tpMin = 94, name = "Coconut" },
	{ min = 115, max = 150, interval = 1.5, name = "Pepper" },
}

local PETAL_COLORS = {
	["Blue Petal"]       = Color3.fromRGB(33, 66, 249),
	["Black Petal"]      = Color3.fromRGB(11, 11, 11),
	["White Petal"]      = Color3.fromRGB(249, 249, 249),
	["Green Petal"]      = Color3.fromRGB(35, 232, 5),
	["Cyan Petal"]       = Color3.fromRGB(29, 196, 222),
	["Violet Petal"]     = Color3.fromRGB(94, 38, 177),
	["Yellow Petal"]     = Color3.fromRGB(238, 204, 79),
	["Scarlet Petal"]    = Color3.fromRGB(171, 19, 19),
	["Merigold Petal"]   = Color3.fromRGB(218, 168, 28),
	["Red Petal"]        = Color3.fromRGB(249, 34, 34),
	["Grey Petal"]       = Color3.fromRGB(127, 127, 127),
	["Pink Petal"]       = Color3.fromRGB(255, 130, 201),
	["Periwinkle Petal"] = Color3.fromRGB(150, 156, 236),
}

local COLOR_PRIORITY = {
	["Red Petal"]        = 1,
	["Pink Petal"]       = 2,
	["Merigold Petal"]   = 3,
	["Periwinkle Petal"] = 4,
	["Violet Petal"]     = 5,
	["Scarlet Petal"]    = 6,
	["Green Petal"]      = 7,
	["Yellow Petal"]     = 8,
	["Black Petal"]      = 9,
	["Grey Petal"]       = 10,
	["Blue Petal"]       = 11,
	["Cyan Petal"]       = 12,
	["White Petal"]      = 13,
}

local VIP_PETALS = {
	["Red Petal"]        = true,
	["Pink Petal"]       = true,
	["Periwinkle Petal"] = true,
	["Scarlet Petal"]    = true,
	["Violet Petal"]     = true,
}

local CAM_BIND_NAME = "TPv10_CamLock"

local enabled = false
local busy = false
local trackedPetals = {} -- [BasePart] = true (событийный трекер)
local hasFestiveBlessing = false
local lastTPTime = 0
local lastZoneInterval = TP_INTERVAL
local beesInZone = false

local conns = {}
local threads = {}

-- ===============================
-- BUFF TRACKING (Apply + Remove + GetServerTimeNow)
-- ===============================
local liveBuffs = {}
local buffApplySeq = {} -- [buffName] = count (для досрочного возврата из tpCollect)

local function getServerNow()
	local ok, v = pcall(function()
		return Workspace:GetServerTimeNow()
	end)
	if ok and type(v) == "number" then
		return v
	end
	return os.time()
end

local function recordBuff(name, remaining)
	if remaining > 0 then
		liveBuffs[name] = tick() + remaining
	end
end

local function getBuffRemaining(name)
	local exp = liveBuffs[name]
	if exp and tick() < exp then
		return exp - tick()
	end
	return 0
end

local function countActiveBuffs()
	local count = 0
	for name in pairs(PETAL_COLORS) do
		if getBuffRemaining(name) > 0 then
			count += 1
		end
	end
	return count
end

local SBE = Events and Events:FindFirstChild("ServerBuffEvent")
if SBE then
	table.insert(conns, SBE.OnClientEvent:Connect(function(action, buffName, arg3, arg4)
		if PETAL_COLORS[buffName] then
			if action == "Apply" then
				local dur = 8
				if type(arg4) == "number" then
					dur = arg4
				elseif type(arg3) == "number" and arg3 < 1000 then
					dur = arg3
				end
				recordBuff(buffName, dur)
				buffApplySeq[buffName] = (buffApplySeq[buffName] or 0) + 1
				if DEBUG_LOGS then
					print("[SBE] Apply " .. buffName .. " dur=" .. dur)
				end
			elseif action == "Remove" then
				liveBuffs[buffName] = nil
				if DEBUG_LOGS then
					print("[SBE] Remove " .. buffName)
				end
			end
		end
		if buffName == "Festive Blessing" then
			if action == "Apply" then
				hasFestiveBlessing = true
			elseif action == "Remove" then
				hasFestiveBlessing = false
			end
		end
	end))
end

table.insert(threads, task.spawn(function()
	while true do
		local fn = Events and Events:FindFirstChild("RetrievePlayerStats")
		if fn then
			local ok, stats = pcall(fn.InvokeServer, fn)
			if ok and type(stats) == "table" then
				local nowServer = getServerNow()
				local festive = false
				local function scan(data, visited)
					if type(data) ~= "table" or visited[data] then return end
					visited[data] = true
					if data.Src and data.Start and data.Dur then
						if PETAL_COLORS[data.Src] then
							local rem = (data.Start + data.Dur) - nowServer
							if rem > 0 and rem > getBuffRemaining(data.Src) then
								recordBuff(data.Src, rem)
							end
						end
						if data.Src == "Festive Blessing" then
							local rem = (data.Start + data.Dur) - nowServer
							if rem > 0 then festive = true end
						end
					end
					for _, v in pairs(data) do
						if type(v) == "table" then scan(v, visited) end
					end
				end
				scan(stats, {})
				hasFestiveBlessing = festive
			end
		end
		task.wait(10)
	end
end))

-- ===============================
-- BEE ZONE CHECK
-- ===============================
local function areAllBeesInZone()
	local beesFolder = Workspace:FindFirstChild("Bees")
	if not beesFolder then return false end
	local beeModels = beesFolder:GetChildren()
	if #beeModels == 0 then return false end
	for _, bee in ipairs(beeModels) do
		local pos = nil
		if bee:IsA("Model") then
			local pp = bee.PrimaryPart
			if pp then
				pos = pp.Position
			else
				local bp = bee:FindFirstChildWhichIsA("BasePart")
				if bp then pos = bp.Position end
			end
		elseif bee:IsA("BasePart") then
			pos = bee.Position
		end
		if not pos then return false end
		if pos.X < BEE_ZONE.minX or pos.X > BEE_ZONE.maxX
			or pos.Z < BEE_ZONE.minZ or pos.Z > BEE_ZONE.maxZ then
			return false
		end
	end
	return true
end

table.insert(threads, task.spawn(function()
	while true do
		beesInZone = areAllBeesInZone()
		task.wait(0.2)
	end
end))

-- ===============================
-- CORE FUNCTIONS
-- ===============================
local function getHRP()
	local c = LP.Character
	if not c then return nil, nil end
	return c:FindFirstChild("HumanoidRootPart"), c:FindFirstChildOfClass("Humanoid")
end

local function getZoneForPos(pos)
	local y, x, z = pos.Y, pos.X, pos.Z
	for _, zone in ipairs(HEIGHT_ZONES) do
		if y >= zone.min and y <= zone.max then
			if zone.minX then
				if x >= zone.minX and x <= zone.maxX and z >= zone.minZ and z <= zone.maxZ then
					return zone
				end
			else
				return zone
			end
		end
	end
	return nil
end

local function isInZone(pos)
	return getZoneForPos(pos) ~= nil
end

local function getZoneInterval(pos)
	local zone = getZoneForPos(pos)
	if zone then return zone.interval or TP_INTERVAL end
	return TP_INTERVAL
end

local function getTPHeight(pos)
	local zone = getZoneForPos(pos)
	if zone then return zone.tpMin or zone.min end
	return pos.Y + 3
end

local function getColorName(color)
	for name, col in pairs(PETAL_COLORS) do
		if math.abs(col.R - color.R) < 0.02
			and math.abs(col.G - color.G) < 0.02
			and math.abs(col.B - color.B) < 0.02 then
			return name
		end
	end
	return nil
end

-- ===============================
-- EVENT-DRIVEN PETAL TRACKER (0 нагрузки в простое)
-- ===============================
local function trackPetal(obj)
	if obj and obj.Name == "PetalPart" and obj:IsA("BasePart") then
		trackedPetals[obj] = true
	end
end

local function untrackPetal(obj)
	trackedPetals[obj] = nil
end

local function hookParticlesFolder(folder)
	if not folder then return end
	for _, obj in ipairs(folder:GetChildren()) do
		trackPetal(obj)
	end
	table.insert(conns, folder.ChildAdded:Connect(trackPetal))
	table.insert(conns, folder.ChildRemoved:Connect(untrackPetal))
end

local particlesFolder = Workspace:FindFirstChild("Particles")
if particlesFolder then
	hookParticlesFolder(particlesFolder)
else
	table.insert(conns, Workspace.ChildAdded:Connect(function(ch)
		if ch.Name == "Particles" and not particlesFolder then
			particlesFolder = ch
			hookParticlesFolder(ch)
		end
	end))
end

-- ===============================
-- TP COLLECT (досрочный возврат + защита камеры)
-- ===============================
local function tpCollect(petal, colorName)
	if busy then return end
	if not petal or not petal.Parent then return end
	local hrp, hum = getHRP()
	if not hrp or not hum then return end

	busy = true
	local cam = Workspace.CurrentCamera
	local savedCF = hrp.CFrame
	local camCF = cam and cam.CFrame or nil
	local camType = cam and cam.CameraType or Enum.CameraType.Custom

	local hbConn, psConn
	local camBound = false
	local startSeq = buffApplySeq[colorName] or 0
	local t0 = tick()
	local heldTime = 0
	local tpY = getTPHeight(petal.Position)

	local ok, err = pcall(function()
		if cam and camCF then
			cam.CameraType = Enum.CameraType.Scriptable
			cam.CFrame = camCF
			RunService:BindToRenderStep(CAM_BIND_NAME, 0, function()
				local c = Workspace.CurrentCamera
				if c then c.CFrame = camCF end
			end)
			camBound = true
		end

		if hum then
			hum.AutoRotate = false
		end

		local petalCF = CFrame.new(petal.Position.X, tpY, petal.Position.Z)

		hbConn = RunService.Heartbeat:Connect(function()
			if hrp and hrp.Parent then
				hrp.CFrame = petalCF
				hrp.AssemblyLinearVelocity = Vector3.zero
				hrp.AssemblyAngularVelocity = Vector3.zero
			end
		end)

		psConn = RunService.PostSimulation:Connect(function()
			if hrp and hrp.Parent then
				hrp.CFrame = savedCF
				hrp.AssemblyLinearVelocity = Vector3.zero
				hrp.AssemblyAngularVelocity = Vector3.zero
			end
		end)

		-- Досрочный возврат: выходим сразу, как только пришёл Apply или петал пропал
		while (tick() - t0) < PETAL_WAIT do
			if not petal.Parent or (buffApplySeq[colorName] or 0) > startSeq or not hrp.Parent then
				break
			end
			RunService.Heartbeat:Wait()
		end
		heldTime = tick() - t0
	end)

	-- Гарантированная очистка даже при ошибке / смерти персонажа
	if hbConn then hbConn:Disconnect() end
	if psConn then psConn:Disconnect() end
	if camBound then
		pcall(function() RunService:UnbindFromRenderStep(CAM_BIND_NAME) end)
	end

	if hrp and hrp.Parent then
		hrp.CFrame = savedCF
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.AssemblyAngularVelocity = Vector3.zero
	end

	local curCam = Workspace.CurrentCamera
	if curCam then
		curCam.CameraType = camType
	end
	if hum and hum.Parent then
		hum.AutoRotate = true
		hum:ChangeState(Enum.HumanoidStateType.Running)
	end

	lastTPTime = tick()
	if petal and petal.Parent then
		lastZoneInterval = getZoneInterval(petal.Position)
	end

	if not ok and DEBUG_LOGS then
		warn("[Petal] tpCollect error:", err)
	end

	if LOGS then
		local fb = hasFestiveBlessing and " [FB]" or ""
		local zi = lastZoneInterval ~= TP_INTERVAL and (" [zone=" .. lastZoneInterval .. "s]") or ""
		local zn = petal and getZoneForPos(petal.Position) or nil
		local fieldName = zn and zn.name and (" [" .. zn.name .. "]") or ""
		print(string.format("[Petal] %s%s%s%s wait=%.3fs Y=%.0f buffs=%d/%d",
			colorName, fieldName, fb, zi, heldTime, tpY, countActiveBuffs(), BUFF_CAP))
	end

	busy = false
end

-- ===============================
-- SELECT TARGET
-- ===============================
local function selectTarget(onlyRedUrgent)
	local hrp = getHRP()
	if not hrp then return nil end

	local activeCount = countActiveBuffs()
	local overCap = activeCount >= BUFF_CAP

	local byColor = {}
	for obj in pairs(trackedPetals) do
		if not obj or not obj.Parent then
			trackedPetals[obj] = nil
		elseif isInZone(obj.Position) then
			local name = getColorName(obj.Color)
			if name and COLOR_PRIORITY[name] then
				local dist = (obj.Position - hrp.Position).Magnitude
				if not byColor[name] or dist < byColor[name].dist then
					byColor[name] = { part = obj, dist = dist, name = name }
				end
			end
		end
	end

	-- RED URGENT (всегда вне очереди и вне lastZoneInterval)
	local redRem = getBuffRemaining("Red Petal")
	if redRem > 0 and redRem < RED_URGENT and byColor["Red Petal"] then
		if DEBUG_LOGS then
			print("[D] !!! RED URGENT rem=" .. string.format("%.1f", redRem) .. "s !!!")
		end
		return byColor["Red Petal"].part, "Red Petal", true
	end

	if onlyRedUrgent then
		return nil
	end

	if DEBUG_LOGS then
		print("[D] --- selectTarget --- buffs=" .. activeCount .. "/" .. BUFF_CAP .. (overCap and " OVER" or " UNDER"))
	end

	-- OVER CAP → только VIP
	if overCap then
		local vipCandidates = {}
		for colorName, data in pairs(byColor) do
			if VIP_PETALS[colorName] then
				local rem = getBuffRemaining(colorName)
				if rem == 0 or rem < REFRESH_THRESHOLD then
					vipCandidates[#vipCandidates + 1] = data
					if DEBUG_LOGS then print("[D] + [VIP/CAP] " .. colorName .. " d=" .. math.floor(data.dist)) end
				end
			else
				if DEBUG_LOGS then print("[D] BLOCKED " .. colorName .. " (over cap)") end
			end
		end
		if #vipCandidates > 0 then
			table.sort(vipCandidates, function(a, b)
				local pa = COLOR_PRIORITY[a.name] or 999
				local pb = COLOR_PRIORITY[b.name] or 999
				if pa ~= pb then return pa < pb end
				return a.dist < b.dist
			end)
			return vipCandidates[1].part, vipCandidates[1].name, false
		end
		return nil
	end

	-- UNDER CAP → новые > продление
	local newCandidates = {}
	local refreshCandidates = {}
	for colorName, data in pairs(byColor) do
		local rem = getBuffRemaining(colorName)
		if rem == 0 then
			newCandidates[#newCandidates + 1] = data
		elseif rem < REFRESH_THRESHOLD then
			refreshCandidates[#refreshCandidates + 1] = data
		end
	end

	local candidates = #newCandidates > 0 and newCandidates or refreshCandidates
	if #candidates == 0 then return nil end

	table.sort(candidates, function(a, b)
		local pa = COLOR_PRIORITY[a.name] or 999
		local pb = COLOR_PRIORITY[b.name] or 999
		if pa ~= pb then return pa < pb end
		return a.dist < b.dist
	end)

	return candidates[1].part, candidates[1].name, false
end

-- ===============================
-- MAIN LOOP (RED_URGENT обходит lastZoneInterval!)
-- ===============================
table.insert(threads, task.spawn(function()
	while true do
		if enabled and not busy then
			if not beesInZone then
				if DEBUG_LOGS and tick() % 2 < 0.2 then
					print("[D] Waiting for bees to enter zone...")
				end
			else
				local elapsed = tick() - lastTPTime
				if elapsed >= lastZoneInterval then
					local petal, colorName = selectTarget(false)
					if petal then
						tpCollect(petal, colorName)
					end
				elseif elapsed >= RED_URGENT_COOLDOWN then
					-- Даже если lastZoneInterval (3.5с) ещё идёт — спасаем горящий Red Petal!
					local petal, colorName = selectTarget(true)
					if petal then
						tpCollect(petal, colorName)
					end
				end
			end
		end
		task.wait(0.1)
	end
end))

-- ===============================
-- TOGGLE & RESPAWN
-- ===============================
table.insert(conns, UserInputService.InputBegan:Connect(function(input, gp)
	if gp then return end
	if input.KeyCode == TOGGLE_KEY then
		enabled = not enabled
		if enabled then lastTPTime = 0 end
		print(enabled and "[Petal] ON" or "[Petal] OFF")
	end
end))

table.insert(conns, LP.CharacterAdded:Connect(function()
	busy = false
	lastTPTime = 0
	liveBuffs = {}
	lastZoneInterval = TP_INTERVAL
	pcall(function() RunService:UnbindFromRenderStep(CAM_BIND_NAME) end)
	local cam = Workspace.CurrentCamera
	if cam and cam.CameraType == Enum.CameraType.Scriptable then
		cam.CameraType = Enum.CameraType.Custom
	end
end))

-- ===============================
-- CLEAN UNLOAD & STATUS / API
-- ===============================
local function stopAll()
	enabled = false
	busy = false
	for _, c in ipairs(conns) do
		pcall(function() c:Disconnect() end)
	end
	table.clear(conns)
	for _, th in ipairs(threads) do
		pcall(task.cancel, th)
	end
	table.clear(threads)
	pcall(function() RunService:UnbindFromRenderStep(CAM_BIND_NAME) end)
	local cam = Workspace.CurrentCamera
	if cam and cam.CameraType == Enum.CameraType.Scriptable then
		cam.CameraType = Enum.CameraType.Custom
	end
	table.clear(trackedPetals)
	getgenv().__petalStop = nil
	getgenv().PT = nil
	print("[Petal] v10.5 STOPPED")
end

getgenv().__petalStop = stopAll

local function printStatus()
	print("=== Petal v10.5 ===")
	print("  Toggle: " .. tostring(TOGGLE_KEY))
	print("  Cap: " .. BUFF_CAP .. " | Red urgent: <" .. RED_URGENT .. "s (bypasses interval)")
	print("  Active: " .. countActiveBuffs() .. "/" .. BUFF_CAP)
	print("  Bee Zone: X[" .. BEE_ZONE.minX .. ".." .. BEE_ZONE.maxX .. "] Z[" .. BEE_ZONE.minZ .. ".." .. BEE_ZONE.maxZ .. "]")
	print("  Bees in zone: " .. tostring(beesInZone))
	print("  Fields:")
	for i, z in ipairs(HEIGHT_ZONES) do
		local xz = z.minX and string.format(" X[%.0f..%.0f] Z[%.0f..%.0f]", z.minX, z.maxX, z.minZ, z.maxZ) or ""
		local intv = z.interval and (" int=" .. z.interval) or ""
		local tp = z.tpMin and (" tp=" .. z.tpMin) or ""
		print(string.format("    [%d] %-12s Y[%d..%d]%s%s%s", i, z.name or "?", z.min, z.max, tp, xz, intv))
	end
	local sorted = {}
	for name, prio in pairs(COLOR_PRIORITY) do sorted[#sorted + 1] = { name, prio } end
	table.sort(sorted, function(a, b) return a[2] < b[2] end)
	for _, e in ipairs(sorted) do
		local vip = VIP_PETALS[e[1]] and " [VIP]" or ""
		local rem = getBuffRemaining(e[1])
		local rs = rem > 0 and (" =" .. string.format("%.1f", rem) .. "s") or ""
		print("    #" .. e[2] .. " " .. e[1] .. vip .. rs)
	end
	print("================")
end

getgenv().PT = {
	Add = function(min, max) HEIGHT_ZONES[#HEIGHT_ZONES + 1] = { min = min, max = max } printStatus() end,
	Set = function(...) HEIGHT_ZONES = {} local a = { ... } for i = 1, #a, 2 do HEIGHT_ZONES[#HEIGHT_ZONES + 1] = { min = a[i], max = a[i + 1] } end printStatus() end,
	List = printStatus,
	Speed = function(t) TP_INTERVAL = t printStatus() end,
	Wait = function(t) PETAL_WAIT = t printStatus() end,
	Urgent = function(t) RED_URGENT = t printStatus() end,
	Refresh = function(t) REFRESH_THRESHOLD = t printStatus() end,
	Cap = function(t) BUFF_CAP = t printStatus() end,
	Key = function(k) TOGGLE_KEY = Enum.KeyCode[k:upper()] or TOGGLE_KEY printStatus() end,
	ZoneSpeed = function(i, t) if HEIGHT_ZONES[i] then HEIGHT_ZONES[i].interval = t end printStatus() end,
	Log = function(on) LOGS = on == nil and not LOGS or on end,
	Debug = function(on) DEBUG_LOGS = on == nil and not DEBUG_LOGS or on print("Debug: " .. tostring(DEBUG_LOGS)) end,
	Buffs = printStatus,
	Stop = stopAll,
	BeeZone = function(x1, z1, x2, z2)
		BEE_ZONE.minX = math.min(x1, x2)
		BEE_ZONE.maxX = math.max(x1, x2)
		BEE_ZONE.minZ = math.min(z1, z2)
		BEE_ZONE.maxZ = math.max(z1, z2)
		printStatus()
	end,
	BeeCheck = function()
		print("Bees in zone: " .. tostring(areAllBeesInZone()))
		local beesFolder = Workspace:FindFirstChild("Bees")
		if beesFolder then
			for _, bee in ipairs(beesFolder:GetChildren()) do
				local pos = nil
				if bee:IsA("Model") then
					local pp = bee.PrimaryPart or bee:FindFirstChildWhichIsA("BasePart")
					if pp then pos = pp.Position end
				elseif bee:IsA("BasePart") then
					pos = bee.Position
				end
				if pos then
					local inZ = pos.X >= BEE_ZONE.minX and pos.X <= BEE_ZONE.maxX
						and pos.Z >= BEE_ZONE.minZ and pos.Z <= BEE_ZONE.maxZ
					print("  " .. bee:GetFullName() .. " X=" .. string.format("%.1f", pos.X) .. " Z=" .. string.format("%.1f", pos.Z) .. (inZ and " ✓" or " ✗ OUTSIDE"))
				end
			end
		else
			print("  No Bees folder found in Workspace")
		end
	end,
}

printStatus()
print(tostring(TOGGLE_KEY):match("%w+$") .. " = toggle | PT.Key(\"R\") | PT.Debug() | PT.Buffs() | PT.BeeCheck() | PT.Stop()")
