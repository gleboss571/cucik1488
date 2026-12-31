-- LobSparkles Auto Loot (TP -> touch -> instant return)
-- Клавиша вкл/выкл: H | Остановка: getgenv().__lobLootStop()

local Players = game:GetService("Players")
local Workspace = game:GetService("Workspace")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local LP = Players.LocalPlayer

if getgenv().__lobLootStop then
	pcall(getgenv().__lobLootStop)
end

-- ===============================
-- НАСТРОЙКИ
-- ===============================
local CFG = {
	targetName = "LobSparkles",
	toggleKey = Enum.KeyCode.H,
	enabled = true,
	maxWait = 0.25,       -- макс. время удержания на цели (обычно возвращается раньше)
	yOffset = 0,          -- смещение по Y относительно LobSparkles
	cooldown = 0.15,      -- пауза между разными ТП
	retryCooldown = 1.0,  -- повторная попытка, если объект не пропал после касания
	maxRetries = 2,       -- сколько раз пробовать один и тот же LobSparkles
	lockCamera = true,    -- не дёргать камеру при ТП
	logs = true,
}

local CAM_BIND = "LobSparklesLoot_CamLock"
local conns = {}
local threads = {}
local tracked = {}    -- [Instance] = { retries = 0, nextTry = 0 }
local busy = false
local lastTP = 0

local function log(fmt, ...)
	if CFG.logs then
		print(string.format("[LobLoot] " .. fmt, ...))
	end
end

local function getHRP()
	local char = LP.Character
	if not char then return nil, nil end
	return char:FindFirstChild("HumanoidRootPart"), char:FindFirstChildOfClass("Humanoid")
end

-- Находит BasePart для LobSparkles (сам объект, потомок или родитель)
local function getLobPart(inst)
	if typeof(inst) ~= "Instance" or not inst:IsDescendantOf(Workspace) then
		return nil
	end
	if inst:IsA("BasePart") then
		return inst
	end
	local child = inst:FindFirstChildWhichIsA("BasePart", true)
	if child then
		return child
	end
	local p = inst.Parent
	while p and p ~= Workspace do
		if p:IsA("BasePart") then
			return p
		elseif p:IsA("Model") then
			return p.PrimaryPart or p:FindFirstChildWhichIsA("BasePart", true)
		end
		p = p.Parent
	end
	return nil
end

local function trackLob(inst)
	if typeof(inst) == "Instance" and inst.Name == CFG.targetName and not tracked[inst] then
		tracked[inst] = { retries = 0, nextTry = 0 }
	end
end

local particles = Workspace:FindFirstChild("Particles")
if particles then
	for _, ch in ipairs(particles:GetChildren()) do
		trackLob(ch)
	end
end
table.insert(conns, Workspace.DescendantAdded:Connect(trackLob))
table.insert(conns, Workspace.DescendantRemoving:Connect(function(inst)
	tracked[inst] = nil
end))

-- ===============================
-- ТЕЛЕПОРТ И ВОЗВРАТ
-- ===============================
local function collectLob(target)
	if busy then return end
	local hrp, hum = getHRP()
	local part = getLobPart(target)
	if not hrp or not hum or not part or not part.Parent then
		return
	end

	busy = true
	local cam = Workspace.CurrentCamera
	local savedCF = hrp.CFrame
	local savedCamCF = cam and cam.CFrame or nil
	local savedCamType = cam and cam.CameraType or Enum.CameraType.Custom
	local camBound = false
	local touched = false

	local hbConn, psConn, touchConn
	local t0 = tick()

	local ok, err = pcall(function()
		if CFG.lockCamera and cam and savedCamCF then
			cam.CameraType = Enum.CameraType.Scriptable
			cam.CFrame = savedCamCF
			RunService:BindToRenderStep(CAM_BIND, 0, function()
				local c = Workspace.CurrentCamera
				if c then c.CFrame = savedCamCF end
			end)
			camBound = true
		end

		hum.AutoRotate = false

		-- Отслеживаем фактическое касание
		touchConn = hrp.Touched:Connect(function(hit)
			if hit == part or (target:IsA("Instance") and (hit == target or hit:IsDescendantOf(target))) then
				touched = true
			end
		end)

		local targetCF = CFrame.new(part.Position + Vector3.new(0, CFG.yOffset, 0))

		hbConn = RunService.Heartbeat:Connect(function()
			if hrp and hrp.Parent and part and part.Parent then
				targetCF = CFrame.new(part.Position + Vector3.new(0, CFG.yOffset, 0))
				hrp.CFrame = targetCF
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

		-- Дополнительно триггерим touchinterest, если эксплойт поддерживает
		if typeof(firetouchinterest) == "function" then
			pcall(firetouchinterest, hrp, part, 0)
			pcall(firetouchinterest, hrp, part, 1)
		end

		-- Ждём касания, исчезновения объекта или таймаута
		while (tick() - t0) < CFG.maxWait do
			if not target.Parent or not part.Parent or not hrp.Parent then
				break
			end
			if touched and (tick() - t0) >= 0.03 then
				break
			end
			RunService.Heartbeat:Wait()
		end
	end)

	-- Гарантированный возврат и очистка
	if hbConn then hbConn:Disconnect() end
	if psConn then psConn:Disconnect() end
	if touchConn then touchConn:Disconnect() end
	if camBound then
		pcall(function() RunService:UnbindFromRenderStep(CAM_BIND) end)
	end

	if hrp and hrp.Parent then
		hrp.CFrame = savedCF
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.AssemblyAngularVelocity = Vector3.zero
	end

	local curCam = Workspace.CurrentCamera
	if curCam and CFG.lockCamera then
		curCam.CameraType = savedCamType
	end
	if hum and hum.Parent then
		hum.AutoRotate = true
		hum:ChangeState(Enum.HumanoidStateType.Running)
	end

	lastTP = tick()
	local meta = tracked[target]
	if meta then
		meta.retries += 1
		meta.nextTry = lastTP + CFG.retryCooldown
	end

	if not ok then
		log("error: %s", tostring(err))
	else
		log("collected=%s touched=%s gone=%s time=%.3fs",
			tostring(target.Name),
			tostring(touched),
			tostring(not target.Parent),
			tick() - t0)
	end

	busy = false
end

-- ===============================
-- ОСНОВНОЙ ЦИКЛ
-- ===============================
table.insert(threads, task.spawn(function()
	while true do
		if CFG.enabled and not busy and (tick() - lastTP) >= CFG.cooldown then
			local now = tick()
			local bestTarget, bestDist = nil, math.huge
			local hrp = getHRP()

			if hrp then
				for inst, meta in pairs(tracked) do
					if not inst.Parent or not inst:IsDescendantOf(Workspace) then
						tracked[inst] = nil
					elseif meta.retries < CFG.maxRetries and now >= meta.nextTry then
						local part = getLobPart(inst)
						if part then
							local d = (part.Position - hrp.Position).Magnitude
							if d < bestDist then
								bestDist = d
								bestTarget = inst
							end
						end
					end
				end
			end

			if bestTarget then
				collectLob(bestTarget)
			end
		end
		task.wait(0.05)
	end
end))

-- ===============================
-- TOGGLE / RESPAWN / STOP
-- ===============================
table.insert(conns, UserInputService.InputBegan:Connect(function(input, gp)
	if gp then return end
	if input.KeyCode == CFG.toggleKey then
		CFG.enabled = not CFG.enabled
		log(CFG.enabled and "ON" or "OFF")
	end
end))

table.insert(conns, LP.CharacterAdded:Connect(function()
	busy = false
	pcall(function() RunService:UnbindFromRenderStep(CAM_BIND) end)
	local cam = Workspace.CurrentCamera
	if cam and cam.CameraType == Enum.CameraType.Scriptable then
		cam.CameraType = Enum.CameraType.Custom
	end
end))

local function stopAll()
	CFG.enabled = false
	busy = false
	for _, c in ipairs(conns) do
		pcall(function() c:Disconnect() end)
	end
	table.clear(conns)
	for _, th in ipairs(threads) do
		pcall(task.cancel, th)
	end
	table.clear(threads)
	table.clear(tracked)
	pcall(function() RunService:UnbindFromRenderStep(CAM_BIND) end)
	local cam = Workspace.CurrentCamera
	if cam and cam.CameraType == Enum.CameraType.Scriptable then
		cam.CameraType = Enum.CameraType.Custom
	end
	getgenv().__lobLootStop = nil
	getgenv().LobLoot = nil
	print("[LobLoot] STOPPED")
end

getgenv().__lobLootStop = stopAll
getgenv().LobLoot = {
	Stop = stopAll,
	Toggle = function(state)
		CFG.enabled = state == nil and not CFG.enabled or state == true
		log(CFG.enabled and "ON" or "OFF")
	end,
	SetWait = function(t) if type(t) == "number" then CFG.maxWait = t end end,
	SetYOffset = function(y) if type(y) == "number" then CFG.yOffset = y end end,
	SetLogs = function(on) CFG.logs = on == true end,
	SetKey = function(k) CFG.toggleKey = Enum.KeyCode[k:upper()] or CFG.toggleKey end,
}

log("ready | key=H | enabled=%s | maxWait=%.2fs", tostring(CFG.enabled), CFG.maxWait)
