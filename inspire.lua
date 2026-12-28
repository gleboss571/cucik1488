--[[
    Inspire Auto Refresh v3.2 + Star Shower FIFO (по схеме Marmot Z + Atlas)
    - Star Shower (Workspace.Particles -> WarningDisk, Size.X < 10, не Royal purple, dist <= 90):
        * строгая FIFO-очередь по спавну;
        * прилёт на SHOWER_ARRIVE_AT = 1.45с (успевает до удара звезды на сервере с учётом пинга);
        * БЕЗ 60fps CFrame-лока на диске: один чистый ТП на (disk.X, root.Y, disk.Z) + Humanoid:MoveTo
          (как в Atlas collectObject и Marmot Z), и ожидание ровно до not disk.Parent (потолок 2.0с).
    - Duped Inspire: XZ-lock на уровне поля (Y свободен), прерывание ради диска при life > 7с.
    - Стены для Token Link: только при buff > 0.5с ИЛИ inspireCount >= 2.
    - Token Link при buff <= 0.5с лутается ТОЛЬКО при inspireCount == 1.
    - Бинд вкл/выкл: F6 (сменить: InspireShower.SetBind("G")).
    - Авто-детект AM / DGL + Raycast isDuped + детект picked по подъёму вверх.
    - Остановить полностью: getgenv().__inspireShowerStop()
]]

local Workspace = game:GetService("Workspace")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local LocalPlayer = Players.LocalPlayer
local Events = ReplicatedStorage:WaitForChild("Events")
local ServerBuffEvent = Events:WaitForChild("ServerBuffEvent")

if getgenv().__inspireShowerStop then
	pcall(getgenv().__inspireShowerStop)
end

-- ============================================================
-- SETTINGS
-- ============================================================

local TOGGLE_KEY = Enum.KeyCode.F6
local enabled = true

-- Перезаписываются авто-детектом из RetrievePlayerStats
local ABILITY_TOKEN_MULTIPLIER = 1.21
local DIGITAL_BEE_LEVEL = 23
local STATS_REFRESH_INTERVAL = 30

local INSPIRE_BASE_LIFETIME = 8
local TOKEN_LINK_BASE_LIFETIME = 4

local DUPED_HEIGHT_THRESHOLD = 5
local DUPED_RAYCAST_DEPTH = 30

local INSPIRE_BUFF_REFRESH_THRESHOLD = 0.5
local INSPIRE_TOKEN_URGENT_THRESHOLD = 0.5
local DUPED_BUFF_REFRESH_THRESHOLD = 1.6

local NORMAL_INSPIRE_HOLD = 0.1
local DUPED_INSPIRE_HOLD = 1.1

-- Прерывание DUPED_INSPIRE ради диска Star Shower
local DUPED_INTERRUPT_MIN_TOKEN_LIFE = 7.0
local DUPED_INTERRUPT_MIN_BUFF = 0.8

-- Детект подобранного токена
local TOKEN_PICKED_RISE_THRESHOLD = 0.15
local TOKEN_PICKED_TRANSPARENCY = 0.25
local TOKEN_PICKED_GRACE = 0.3

-- Star Shower settings (Marmot Z + Atlas)
local SHOWER_ENABLED = true
local SHOWER_MAX_SIZE_X = 10.0           -- Atlas: n.Size.X < 10
local SHOWER_MAX_DIST = 90               -- Marmot Z: отсев чужих дисков на других полях
local SHOWER_ARRIVE_AT = 1.45            -- прилетаем за ~0.5с до удара звезды (под конец, но с запасом на пинг)
local SHOWER_MAX_HOLD = 2.0              -- потолок ожидания пропажи диска (как в Marmot Z)
local SHOWER_MAX_AGE = 3.5               -- запас в очереди (удаляется сразу по DescendantRemoving)
local SHOWER_EMERGENCY_BUFF_REM = 0.6
local SHOWER_VS_INSPIRE_THRESHOLD = 2.0

local TELEPORT_COOLDOWN = 0

-- Усиленные невидимые стены
local PROTECTED_RADIUS = 5.5
local WALL_SEGMENTS = 16
local WALL_HEIGHT = 30
local WALL_THICKNESS = 1.6
local WALL_ARC_SCALE = 1.15

local LOGS = true

-- ============================================================
-- TOKEN IDS
-- ============================================================

local INSPIRE_ID = 2000457501
local TOKEN_LINK_ID = 1629547638

-- ============================================================
-- STATE
-- ============================================================

local conns = {}
local statsThread = nil
local walls = {}
local activeTokens = {}

local showerQueue = {}   -- FIFO массив { part, seq, spawnTime, expiresAt, teleported }
local showerByPart = {}  -- [BasePart] = entry
local nextShowerSeq = 0

local inspireBuffEnd = 0
local inspireBuffActive = false
local inspireApplyCount = 0

local lastTeleport = 0
local teleportBusy = false

local multiInspireHoldUntil = 0
local multiInspireTargetPart = nil
local multiInspireMode = false

-- Состояние активного удержания (DUPED_INSPIRE — XZ freeze; SHOWER — свободный MoveTo до not Parent)
local holdMode = nil     -- nil | "DUPED_INSPIRE" | "NORMAL" | "SHOWER"
local holdUntil = 0
local holdStartedAt = 0
local holdPart = nil
local holdData = nil
local holdShowerSeq = 0
local showerApplySeq = 0

-- Heartbeat XZ lock только для DUPED_INSPIRE
local freezeActive = false
local freezeLabel = ""
local freezeLockPos = nil
local freezeConnection = nil

local inspireLifetimeQueueMode = false
local inspireLifetimeLastPart = nil
local inspireLifetimeHoldUntil = 0

local lastDecision = ""
local statsLoaded = false

-- ============================================================
-- HELPERS
-- ============================================================

local function log(...)
	if LOGS then
		print("[InspireShower]", ...)
	end
end

local function getRoot()
	local character = LocalPlayer and LocalPlayer.Character
	if not character then return nil end
	return character:FindFirstChild("HumanoidRootPart")
end

local function getHumanoid()
	local character = LocalPlayer and LocalPlayer.Character
	if not character then return nil end
	return character:FindFirstChildOfClass("Humanoid")
end

local function getServerNow()
	local ok, value = pcall(function() return Workspace:GetServerTimeNow() end)
	if ok and type(value) == "number" then return value end
	return os.time()
end

local function getTextureId(texture)
	if type(texture) ~= "string" then return nil end
	local id = texture:match("id=(%d+)") or texture:match("rbxassetid://(%d+)")
	return id and tonumber(id)
end

local function getTokenId(obj)
	if not obj or obj.Name ~= "C" or not obj:IsA("BasePart") then return nil end
	local front = obj:FindFirstChild("FrontDecal")
	if not front or not front:IsA("Decal") then return nil end
	local id = getTextureId(front.Texture)
	if id == INSPIRE_ID or id == TOKEN_LINK_ID then return id end
	return nil
end

local function isShowerDisk(obj)
	if not obj or obj.Name ~= "WarningDisk" or not obj:IsA("BasePart") then
		return false
	end
	if obj.Size.X >= SHOWER_MAX_SIZE_X then
		return false
	end
	if obj.BrickColor and obj.BrickColor.Name == "Royal purple" then
		return false
	end
	return true
end

local groundRayParams = RaycastParams.new()
groundRayParams.FilterType = Enum.RaycastFilterType.Exclude
groundRayParams.IgnoreWater = true

local function buildExcludeList(extraPart)
	local exclude = {}
	if extraPart then table.insert(exclude, extraPart) end
	local char = LocalPlayer and LocalPlayer.Character
	if char then table.insert(exclude, char) end
	local collectibles = Workspace:FindFirstChild("Collectibles")
	if collectibles then table.insert(exclude, collectibles) end
	local particles = Workspace:FindFirstChild("Particles")
	if particles then table.insert(exclude, particles) end
	local flowers = Workspace:FindFirstChild("Flowers")
	if flowers then table.insert(exclude, flowers) end
	for _, group in pairs(walls) do
		for _, wp in ipairs(group) do
			table.insert(exclude, wp)
		end
	end
	return exclude
end

local function getTargetPos(targetPos, extraExclude)
	local root = getRoot()
	if root and math.abs(targetPos.Y - root.Position.Y) <= 12 then
		return Vector3.new(targetPos.X, root.Position.Y, targetPos.Z)
	end

	groundRayParams.FilterDescendantsInstances = buildExcludeList(extraExclude)
	local origin = Vector3.new(targetPos.X, targetPos.Y + 4, targetPos.Z)
	local res = Workspace:Raycast(origin, Vector3.new(0, -DUPED_RAYCAST_DEPTH, 0), groundRayParams)
	if res then
		return Vector3.new(targetPos.X, res.Position.Y + 2.0, targetPos.Z)
	end
	return Vector3.new(targetPos.X, root and root.Position.Y or targetPos.Y, targetPos.Z)
end

local function isDuped(part)
	groundRayParams.FilterDescendantsInstances = buildExcludeList(part)
	local res = Workspace:Raycast(part.Position, Vector3.new(0, -DUPED_RAYCAST_DEPTH, 0), groundRayParams)
	if res then
		local h = part.Position.Y - res.Position.Y
		return h > DUPED_HEIGHT_THRESHOLD, h, "RAY"
	end
	local root = getRoot()
	if not root then return false, 0, "NONE" end
	local h = part.Position.Y - root.Position.Y
	return h > DUPED_HEIGHT_THRESHOLD, h, "ROOT_FALLBACK"
end

local function calculateLifetime(id, duped)
	local base
	if id == INSPIRE_ID then
		base = INSPIRE_BASE_LIFETIME
	elseif id == TOKEN_LINK_ID then
		base = TOKEN_LINK_BASE_LIFETIME
	else
		return 0
	end
	local normal = base * ABILITY_TOKEN_MULTIPLIER
	if not duped then return normal end
	local dupedMultiplier = 2 + 0.05 * (DIGITAL_BEE_LEVEL - 1)
	return normal * dupedMultiplier
end

local function getRemaining(data)
	return math.max(0, data.expiresAt - tick())
end

local function tokenKind(id)
	if id == INSPIRE_ID then
		return "Inspire"
	elseif id == TOKEN_LINK_ID then
		return "Token Link"
	end
	return "Unknown"
end

local function isTokenUsable(part, data)
	return data ~= nil
		and not data.teleported
		and not data.picked
		and part ~= nil
		and part.Parent ~= nil
		and getRemaining(data) > 0
end

local function getBuffRemaining()
	if not inspireBuffActive then return 0 end
	local remaining = inspireBuffEnd - getServerNow()
	if remaining <= 0 then
		inspireBuffActive = false
		inspireBuffEnd = 0
		return 0
	end
	return remaining
end

-- ============================================================
-- AUTO STATS (AbilityTokenLifespan & Digital Bee Level из Marmot Z)
-- ============================================================

local function refreshActiveTokenLifetimes()
	for part, data in pairs(activeTokens) do
		if data and not data.picked and not data.teleported and part and part.Parent then
			local newLife = calculateLifetime(data.id, data.duped)
			if newLife > 0 then
				data.totalLifetime = newLife
				data.expiresAt = data.startTime + newLife
			end
		end
	end
end

local function loadPlayerStats()
	local rps = Events and Events:FindFirstChild("RetrievePlayerStats")
	if not rps or not rps:IsA("RemoteFunction") then
		return false
	end
	local ok, res = pcall(function()
		return rps:InvokeServer()
	end)
	if not ok or type(res) ~= "table" then
		return false
	end

	local seen = {}
	local function findVal(t, depth)
		if type(t) ~= "table" or seen[t] or depth > 8 then
			return nil, nil
		end
		seen[t] = true

		local foundAM = nil
		local atl = rawget(t, "AbilityTokenLifespan")
		if type(atl) == "table" then
			local v = tonumber(rawget(atl, "_"))
			if v and v > 0 then
				foundAM = v
			end
		end

		local foundDGL = nil
		if rawget(t, "Type") == "Digital" then
			local lvl = tonumber(rawget(t, "Lvl"))
			if lvl and lvl > 0 then
				foundDGL = lvl
			end
		end

		for _, v in pairs(t) do
			if type(v) == "table" then
				local a, d = findVal(v, depth + 1)
				if not foundAM and a then foundAM = a end
				if not foundDGL and d then foundDGL = d end
				if foundAM and foundDGL then break end
			end
		end
		return foundAM, foundDGL
	end

	local foundAM, foundDGL = findVal(res, 0)
	local changed = false
	if foundAM and foundAM > 0 and foundAM ~= ABILITY_TOKEN_MULTIPLIER then
		ABILITY_TOKEN_MULTIPLIER = foundAM
		changed = true
	end
	if foundDGL and foundDGL > 0 and foundDGL ~= DIGITAL_BEE_LEVEL then
		DIGITAL_BEE_LEVEL = foundDGL
		changed = true
	end

	if changed then
		refreshActiveTokenLifetimes()
	end

	if not statsLoaded or changed then
		statsLoaded = true
		log(string.format("STATS -> AM=%.2f | DGL=%d", ABILITY_TOKEN_MULTIPLIER, DIGITAL_BEE_LEVEL))
	end
	return true
end

statsThread = task.spawn(function()
	while true do
		pcall(loadPlayerStats)
		task.wait(STATS_REFRESH_INTERVAL)
	end
end)

-- ============================================================
-- CHARACTER FREEZE / UNFREEZE (только для DUPED_INSPIRE, XZ Lock)
-- ============================================================

local function freezeCharacter(lockPosition, label)
	local root = getRoot()
	local hum = getHumanoid()
	if not root then return end

	freezeActive = true
	freezeLabel = label or "LOCK"
	freezeLockPos = lockPosition

	if hum then
		hum.AutoRotate = false
	end

	if freezeConnection then
		freezeConnection:Disconnect()
	end
	freezeConnection = RunService.Heartbeat:Connect(function()
		if not freezeActive or not freezeLockPos then return end
		local r = getRoot()
		if r then
			r.CFrame = CFrame.new(freezeLockPos.X, r.Position.Y, freezeLockPos.Z) * r.CFrame.Rotation
			local vel = r.AssemblyLinearVelocity
			r.AssemblyLinearVelocity = Vector3.new(0, vel.Y, 0)
			r.AssemblyAngularVelocity = Vector3.zero
		end
	end)

	root.CFrame = CFrame.new(lockPosition.X, root.Position.Y, lockPosition.Z) * root.CFrame.Rotation
	local vel = root.AssemblyLinearVelocity
	root.AssemblyLinearVelocity = Vector3.new(0, vel.Y, 0)
	root.AssemblyAngularVelocity = Vector3.zero

	log(string.format("FREEZE ON [%s] | XZ=(%.1f,%.1f)", freezeLabel, lockPosition.X, lockPosition.Z))
end

local function unfreezeCharacter()
	if not freezeActive then return end
	local root = getRoot()
	local hum = getHumanoid()

	freezeActive = false
	freezeLockPos = nil

	if freezeConnection then
		freezeConnection:Disconnect()
		freezeConnection = nil
	end

	if root then
		local vel = root.AssemblyLinearVelocity
		root.AssemblyLinearVelocity = Vector3.new(0, vel.Y, 0)
		root.AssemblyAngularVelocity = Vector3.zero
	end

	if hum then
		hum.AutoRotate = true
		hum:ChangeState(Enum.HumanoidStateType.Running)
	end

	log("FREEZE OFF [" .. freezeLabel .. "]")
	freezeLabel = ""
end

local function clearHold()
	unfreezeCharacter()
	holdMode = nil
	holdUntil = 0
	holdPart = nil
	holdData = nil
	holdShowerSeq = 0
	teleportBusy = false
end

-- ============================================================
-- INVISIBLE WALLS
-- ============================================================

local function destroyWall(part)
	local group = walls[part]
	if not group then return end
	for _, wallPart in ipairs(group) do
		if wallPart and wallPart.Parent then
			wallPart:Destroy()
		end
	end
	walls[part] = nil
end

local function destroyAllWalls()
	for part in pairs(walls) do
		destroyWall(part)
	end
end

local function createWall(part)
	if not enabled or not part or not part.Parent or walls[part] then return end
	local group = {}
	local circumference = 2 * math.pi * PROTECTED_RADIUS
	local segmentLength = (circumference / WALL_SEGMENTS) * WALL_ARC_SCALE
	local centerY = part.Position.Y
	for i = 1, WALL_SEGMENTS do
		local angle = ((i - 1) / WALL_SEGMENTS) * (2 * math.pi)
		local x = math.cos(angle) * PROTECTED_RADIUS
		local z = math.sin(angle) * PROTECTED_RADIUS
		local wallPart = Instance.new("Part")
		wallPart.Name = "InspireRefreshWall"
		wallPart.Anchored = true
		wallPart.CanCollide = true
		wallPart.CanTouch = false
		wallPart.CanQuery = false
		wallPart.CastShadow = false
		wallPart.Transparency = 1
		wallPart.Size = Vector3.new(segmentLength, WALL_HEIGHT, WALL_THICKNESS)
		wallPart.CFrame = CFrame.new(part.Position.X + x, centerY, part.Position.Z + z)
			* CFrame.Angles(0, angle + math.pi / 2, 0)
		wallPart.Parent = Workspace
		group[#group + 1] = wallPart
	end
	walls[part] = group
end

local function updateWallPositions()
	for tokenPart, group in pairs(walls) do
		local data = activeTokens[tokenPart]
		if not tokenPart or not tokenPart.Parent then
			destroyWall(tokenPart)
		elseif data and not data.teleported and not data.picked then
			local tokenPos = tokenPart.Position
			for i, wallPart in ipairs(group) do
				if not wallPart or not wallPart.Parent then
					destroyWall(tokenPart)
					createWall(tokenPart)
					break
				end
				local angle = ((i - 1) / WALL_SEGMENTS) * (2 * math.pi)
				local x = math.cos(angle) * PROTECTED_RADIUS
				local z = math.sin(angle) * PROTECTED_RADIUS
				wallPart.CFrame = CFrame.new(tokenPos.X + x, tokenPos.Y, tokenPos.Z + z)
					* CFrame.Angles(0, angle + math.pi / 2, 0)
			end
		else
			destroyWall(tokenPart)
		end
	end
end

local function countUsableInspires()
	local count = 0
	for part, data in pairs(activeTokens) do
		if data and data.kind == "Inspire" and isTokenUsable(part, data) then
			count += 1
		end
	end
	return count
end

local function shouldWallToken(data, buffRemaining, inspireCount)
	if data.kind == "Inspire" then
		return buffRemaining > INSPIRE_BUFF_REFRESH_THRESHOLD
	elseif data.kind == "Token Link" then
		return (buffRemaining > INSPIRE_BUFF_REFRESH_THRESHOLD) or (inspireCount >= 2)
	end
	return false
end

local function syncWalls(buffRemaining)
	if not enabled then
		destroyAllWalls()
		return
	end
	local inspireCount = countUsableInspires()
	for part, data in pairs(activeTokens) do
		if not isTokenUsable(part, data) then
			destroyWall(part)
		else
			if shouldWallToken(data, buffRemaining, inspireCount) then
				if not walls[part] then createWall(part) end
			else
				destroyWall(part)
			end
		end
	end
	updateWallPositions()
end

-- ============================================================
-- TOKEN & SHOWER REGISTRATION + PICKED DETECTION
-- ============================================================

local function unregisterToken(part)
	activeTokens[part] = nil
	destroyWall(part)
end

local function registerToken(part)
	if activeTokens[part] then return end
	local id = getTokenId(part)
	if not id then return end
	local duped, heightAbove, src = isDuped(part)
	if duped and id == TOKEN_LINK_ID then return end
	local lifetime = calculateLifetime(id, duped)
	if lifetime <= 0 then return end
	local now = tick()
	local startY = part.Position.Y
	local okTr, tr = pcall(function() return part.Transparency end)
	local alreadyPicked = okTr and tr >= TOKEN_PICKED_TRANSPARENCY
	local data = {
		part = part,
		id = id,
		kind = tokenKind(id),
		startTime = now,
		totalLifetime = lifetime,
		expiresAt = now + lifetime,
		duped = duped,
		teleported = false,
		picked = alreadyPicked,
		minY = startY,
	}
	activeTokens[part] = data

	if enabled and not alreadyPicked then
		if shouldWallToken(data, getBuffRemaining(), countUsableInspires()) then
			createWall(part)
		end
		log(string.format("TOKEN + %s | life=%.2fs | %s (h=%.1f via %s)", data.kind, lifetime, duped and "DUPED" or "NORMAL", heightAbove, src))
	end
end

local function updatePickedTokens()
	local now = tick()
	for part, data in pairs(activeTokens) do
		if not part or not part.Parent then
			unregisterToken(part)
		elseif not data.picked then
			local curY = part.Position.Y
			if curY < data.minY then
				data.minY = curY
			end

			local okTr, tr = pcall(function() return part.Transparency end)
			if okTr and tr >= TOKEN_PICKED_TRANSPARENCY then
				data.picked = true
				destroyWall(part)
				log(string.format("TOKEN PICKED | %s | T=%.2f", data.kind, tr))
			elseif (now - data.startTime) >= TOKEN_PICKED_GRACE then
				local rise = curY - data.minY
				if rise >= TOKEN_PICKED_RISE_THRESHOLD then
					data.picked = true
					destroyWall(part)
					log(string.format("TOKEN PICKED | %s | rise=+%.2f (minY=%.2f -> y=%.2f)", data.kind, rise, data.minY, curY))
				end
			end
		end
	end
end

local function registerShower(part)
	if not SHOWER_ENABLED or showerByPart[part] then return end
	if not isShowerDisk(part) then return end

	-- Отсев чужих дисков на других полях (как в Marmot Z < 80 и Atlas currentField)
	local root = getRoot()
	local dist = root and (part.Position - root.Position).Magnitude or 0
	if root and dist > SHOWER_MAX_DIST then
		return
	end

	local now = tick()
	nextShowerSeq += 1
	local entry = {
		part = part,
		seq = nextShowerSeq,
		spawnTime = now,
		expiresAt = now + SHOWER_MAX_AGE,
		teleported = false,
	}
	showerByPart[part] = entry
	showerQueue[#showerQueue + 1] = entry
	log(string.format("SHOWER + #%d | dist=%.1f | queue=%d | sx=%.1f", entry.seq, dist, #showerQueue, part.Size.X))
end

local function unregisterShower(part)
	local entry = showerByPart[part]
	if not entry then return end
	showerByPart[part] = nil
	for i = #showerQueue, 1, -1 do
		if showerQueue[i] == entry then
			table.remove(showerQueue, i)
			break
		end
	end
end

local function inspectAddedObject(obj)
	if not obj then return end
	if isShowerDisk(obj) then
		registerShower(obj)
		return
	end
	if obj:IsA("BasePart") and obj.Name == "C" then
		registerToken(obj)
		return
	end
	if obj:IsA("Decal") and obj.Name == "FrontDecal" then
		local parent = obj.Parent
		if parent and parent:IsA("BasePart") and parent.Name == "C" then
			registerToken(parent)
		end
		return
	end
	local parent = obj.Parent
	if parent and parent:IsA("BasePart") and parent.Name == "C" then
		registerToken(parent)
	end
end

table.insert(conns, Workspace.DescendantAdded:Connect(inspectAddedObject))
table.insert(conns, Workspace.DescendantRemoving:Connect(function(obj)
	if activeTokens[obj] then unregisterToken(obj) end
	if showerByPart[obj] then unregisterShower(obj) end
	if obj:IsA("Decal") and obj.Name == "FrontDecal" then
		local parent = obj.Parent
		if parent and activeTokens[parent] then unregisterToken(parent) end
	end
end))

for _, obj in ipairs(Workspace:GetDescendants()) do
	if isShowerDisk(obj) then
		registerShower(obj)
	elseif obj:IsA("BasePart") and obj.Name == "C" then
		registerToken(obj)
	end
end

-- ============================================================
-- INSPIRE BUFF (ловим любой action ~= "Remove": Apply/Update/Refresh)
-- ============================================================

table.insert(conns, ServerBuffEvent.OnClientEvent:Connect(function(action, buffName, arg3, arg4, ...)
	if buffName ~= "Inspire" then return end
	if action == "Remove" then
		inspireBuffEnd = 0
		inspireBuffActive = false
		log("INSPIRE REMOVE")
		return
	end

	local startTime = tonumber(arg3)
	local duration = tonumber(arg4)
	if not startTime or not duration then
		local args = { ... }
		for _, value in ipairs(args) do
			if type(value) == "table" then
				if not startTime then startTime = tonumber(value.Start) end
				if not duration then duration = tonumber(value.Dur) end
			end
		end
	end
	if startTime and duration then
		inspireBuffEnd = startTime + duration
		inspireBuffActive = true
		inspireApplyCount += 1
		log(string.format("INSPIRE %s #%d | dur=%.2fs | rem=%.2fs", tostring(action), inspireApplyCount, duration, math.max(0, inspireBuffEnd - getServerNow())))
	end
end))

-- ============================================================
-- CLEANUP & STRICT FIFO
-- ============================================================

local function cleanupExpiredTokens()
	local now = tick()
	for part, data in pairs(activeTokens) do
		if not part or not part.Parent then
			unregisterToken(part)
		elseif now >= data.expiresAt then
			unregisterToken(part)
		end
	end
end

local function cleanupExpiredShowers()
	local now = tick()
	for i = #showerQueue, 1, -1 do
		local entry = showerQueue[i]
		if not entry or not entry.part or not entry.part.Parent or entry.teleported or now >= entry.expiresAt then
			if entry and entry.part and showerByPart[entry.part] == entry then
				showerByPart[entry.part] = nil
			end
			table.remove(showerQueue, i)
		end
	end
end

local function getOldestShower()
	local root = getRoot()
	local best = nil
	for i = 1, #showerQueue do
		local entry = showerQueue[i]
		if entry and not entry.teleported and entry.part and entry.part.Parent then
			if not root or (entry.part.Position - root.Position).Magnitude <= SHOWER_MAX_DIST then
				if not best or entry.seq < best.seq then
					best = entry
				end
			end
		end
	end
	return best
end

-- ============================================================
-- TARGET SELECTION (пропускает picked=true)
-- ============================================================

local function getNextNormalInspire(excludePart)
	local best, bestRemaining = nil, math.huge
	for part, data in pairs(activeTokens) do
		if data and data.kind == "Inspire" and not data.duped and isTokenUsable(part, data) and part ~= excludePart then
			local remaining = getRemaining(data)
			if remaining < bestRemaining then
				best = data
				bestRemaining = remaining
			end
		end
	end
	return best
end

local function getLowestLifetimeToken(kind)
	local best, bestRemaining = nil, math.huge
	for part, data in pairs(activeTokens) do
		if data and data.kind == kind and isTokenUsable(part, data) then
			local remaining = getRemaining(data)
			if remaining < bestRemaining then
				best = data
				bestRemaining = remaining
			end
		end
	end
	return best
end

local function getMostExpiringInspire(excludePart)
	local best, bestRemaining = nil, math.huge
	for part, data in pairs(activeTokens) do
		if data and data.kind == "Inspire" and isTokenUsable(part, data) and part ~= excludePart then
			local remaining = getRemaining(data)
			if remaining < bestRemaining then
				best = data
				bestRemaining = remaining
			end
		end
	end
	return best
end

-- ============================================================
-- TELEPORTS
-- ============================================================

local function teleportToToken(data, reason)
	if teleportBusy then return false end
	if not data or not isTokenUsable(data.part, data) then return false end
	local now = tick()
	if TELEPORT_COOLDOWN > 0 and (now - lastTeleport) < TELEPORT_COOLDOWN then return false end
	local root = getRoot()
	if not root then return false end

	teleportBusy = true
	data.teleported = true
	destroyWall(data.part)

	local lockPos = getTargetPos(data.part.Position, data.part)

	if data.duped and data.kind == "Inspire" then
		pcall(function() root.CFrame = CFrame.new(lockPos.X, root.Position.Y, lockPos.Z) * root.CFrame.Rotation end)
		freezeCharacter(lockPos, "DUPED_INSPIRE")
		holdMode = "DUPED_INSPIRE"
		holdPart = data.part
		holdData = data
		holdStartedAt = now
		holdUntil = now + DUPED_INSPIRE_HOLD

		log(string.format("TP -> %s DUPED | reason=%s | FREEZE %.1fs | XZ=(%.1f,%.1f)",
			data.kind, tostring(reason), DUPED_INSPIRE_HOLD, lockPos.X, lockPos.Z))
	else
		pcall(function() root.CFrame = CFrame.new(lockPos.X, root.Position.Y, lockPos.Z) * root.CFrame.Rotation end)
		local vel = root.AssemblyLinearVelocity
		root.AssemblyLinearVelocity = Vector3.new(0, vel.Y, 0)
		root.AssemblyAngularVelocity = Vector3.zero
		holdMode = "NORMAL"
		holdPart = nil
		holdData = nil
		holdStartedAt = now
		holdUntil = now + NORMAL_INSPIRE_HOLD

		log(string.format("TP -> %s NORMAL | reason=%s | hold=%.1fs",
			data.kind, tostring(reason), NORMAL_INSPIRE_HOLD))
	end

	lastTeleport = now

	if data.kind == "Inspire" and not data.duped then
		local remainingNormalAfter = 0
		for part, other in pairs(activeTokens) do
			if other and other.kind == "Inspire" and not other.duped and isTokenUsable(part, other) and part ~= data.part then
				remainingNormalAfter += 1
			end
		end
		if remainingNormalAfter >= 1 then
			multiInspireMode = true
			multiInspireTargetPart = data.part
			local buffRemainingNow = getBuffRemaining()
			local nextInspire = getNextNormalInspire(data.part)
			local nextUrgentAt = math.huge
			if nextInspire then
				nextUrgentAt = math.max(0, nextInspire.expiresAt - INSPIRE_TOKEN_URGENT_THRESHOLD - tick())
			end
			local buffWait = buffRemainingNow > 0 and buffRemainingNow or math.huge
			multiInspireHoldUntil = tick() + math.min(buffWait, nextUrgentAt)
		else
			multiInspireMode = false
			multiInspireTargetPart = nil
			multiInspireHoldUntil = 0
		end
	end

	task.delay(NORMAL_INSPIRE_HOLD, function()
		if holdMode ~= "SHOWER" then
			teleportBusy = false
		end
	end)
	return true
end

-- Лут Star Shower по схеме Marmot Z + Atlas:
-- один чистый ТП на (disk.X, root.Y, disk.Z) + Humanoid:MoveTo (без 60fps freeze!) и ждём not disk.Parent
local function teleportToShower(entry, reason, buffRemaining)
	if teleportBusy then return false end
	if not entry or not entry.part or not entry.part.Parent then return false end
	local now = tick()
	if TELEPORT_COOLDOWN > 0 and (now - lastTeleport) < TELEPORT_COOLDOWN then return false end
	local root = getRoot()
	if not root then return false end

	teleportBusy = true
	entry.teleported = true

	local targetPos = getTargetPos(entry.part.Position, entry.part)
	local age = now - entry.spawnTime

	pcall(function() root.CFrame = CFrame.new(targetPos.X, root.Position.Y, targetPos.Z) * root.CFrame.Rotation end)
	local vel = root.AssemblyLinearVelocity
	root.AssemblyLinearVelocity = Vector3.new(0, vel.Y, 0)
	root.AssemblyAngularVelocity = Vector3.zero

	local hum = getHumanoid()
	if hum then
		hum:MoveTo(Vector3.new(targetPos.X, root.Position.Y, targetPos.Z))
	end

	holdMode = "SHOWER"
	holdPart = entry.part
	holdData = nil
	holdShowerSeq = entry.seq
	holdStartedAt = now
	holdUntil = now + SHOWER_MAX_HOLD
	showerApplySeq = inspireApplyCount
	lastTeleport = now

	log(string.format("TP -> SHOWER #%d | reason=%s | age=%.2fs | XZ=(%.1f,%.1f) | buff=%.2fs",
		entry.seq, tostring(reason), age, targetPos.X, targetPos.Z, buffRemaining))

	return true
end

-- ============================================================
-- DECISION (Inspire vs Star Shower FIFO)
-- ============================================================

local function makeDecision()
	cleanupExpiredTokens()
	cleanupExpiredShowers()

	local now = tick()
	local buffRemaining = getBuffRemaining()
	local oldestShower = SHOWER_ENABLED and getOldestShower() or nil
	local inspireCount = countUsableInspires()
	local bestInspire = getMostExpiringInspire(nil)
	local bestInspireRem = bestInspire and getRemaining(bestInspire) or 0

	if holdMode then
		-- 1) SHOWER (как Marmot Z + Atlas): держим центр диска через MoveTo и ждём not disk.Parent
		if holdMode == "SHOWER" then
			local diskGone = (not holdPart or not holdPart.Parent or not holdPart:IsDescendantOf(Workspace))
			local timedOut = now >= holdUntil
			local gotBuff = inspireApplyCount > showerApplySeq

			if diskGone or timedOut then
				local seq = holdShowerSeq
				local held = now - holdStartedAt
				clearHold()
				log(string.format("SHOWER#%d RELEASE | diskGone=%s gotBuff=%s timeout=%s held=%.2fs",
					seq, tostring(diskGone), tostring(gotBuff), tostring(timedOut), held))
			else
				-- Поддерживаем позицию в центре диска без 60fps CFrame-дёрганья
				local r = getRoot()
				local h = getHumanoid()
				if r and h and holdPart and holdPart.Parent then
					local flatDist = (Vector3.new(holdPart.Position.X - r.Position.X, 0, holdPart.Position.Z - r.Position.Z)).Magnitude
					if flatDist > 2.5 then
						h:MoveTo(Vector3.new(holdPart.Position.X, r.Position.Y, holdPart.Position.Z))
					end
				end
				return nil, nil, "HOLD_SHOWER#" .. tostring(holdShowerSeq)
			end
		-- 2) Досрочный выход из DUPED_INSPIRE, если токен собран/удалён
		elseif holdMode == "DUPED_INSPIRE" and (not holdPart or not holdPart.Parent or (holdData and holdData.picked)) then
			clearHold()
		-- 3) Прерывание DUPED_INSPIRE ради диска Star Shower (после SHOWER_ARRIVE_AT или экстренно)
		elseif holdMode == "DUPED_INSPIRE" and oldestShower and holdData and not holdData.picked then
			local dupedLife = getRemaining(holdData)
			local showerAge = now - oldestShower.spawnTime
			local canInterrupt = dupedLife > DUPED_INTERRUPT_MIN_TOKEN_LIFE
				and (buffRemaining >= DUPED_INTERRUPT_MIN_BUFF or buffRemaining <= 0)
				and (showerAge >= SHOWER_ARRIVE_AT or (buffRemaining > 0 and buffRemaining <= SHOWER_EMERGENCY_BUFF_REM))

			if canInterrupt then
				holdData.teleported = false
				clearHold()
				log(string.format("INTERRUPT DUPED (life=%.1fs) -> SHOWER #%d (age=%.2fs, buff=%.2fs)",
					dupedLife, oldestShower.seq, showerAge, buffRemaining))
				return "shower", oldestShower, "INTERRUPT_DUPED_FOR_SHOWER"
			end
		end

		if holdMode then
			if now < holdUntil then
				return nil, nil, "HOLD_" .. holdMode
			end
			clearHold()
		end
	end

	-- 1) Нет активного баффа Inspire — ждём SHOWER_ARRIVE_AT по FIFO
	if buffRemaining <= 0 then
		multiInspireMode = false
		multiInspireTargetPart = nil
		multiInspireHoldUntil = 0
		inspireLifetimeQueueMode = false
		inspireLifetimeLastPart = nil
		inspireLifetimeHoldUntil = 0

		if oldestShower then
			if (now - oldestShower.spawnTime) >= SHOWER_ARRIVE_AT then
				return "shower", oldestShower, "SHOWER_NO_BUFF_ARRIVE"
			end
			return nil, nil, string.format("WAIT_SHOWER_NO_BUFF_#%d_%.1f/%.2f", oldestShower.seq, math.floor((now - oldestShower.spawnTime) * 10) / 10, SHOWER_ARRIVE_AT)
		end
		return nil, nil, "NO_ACTIVE_INSPIRE_BUFF"
	end

	-- 2) Самый старый диск дошёл до SHOWER_ARRIVE_AT (1.45с) — забираем и ждём пропажи диска
	if oldestShower and (now - oldestShower.spawnTime) >= SHOWER_ARRIVE_AT then
		return "shower", oldestShower, "SHOWER_FIFO_ARRIVE"
	end

	-- 3) Бафф вот-вот упадёт (<= 0.6с): если Inspire нет ИЛИ он живёт > 2.0с — берём диск раньше
	local preferDiskOverInspire = (oldestShower ~= nil) and (not bestInspire or bestInspireRem > SHOWER_VS_INSPIRE_THRESHOLD)
	if preferDiskOverInspire and buffRemaining <= SHOWER_EMERGENCY_BUFF_REM then
		return "shower", oldestShower, "SHOWER_EMERGENCY_BEFORE_INSPIRE"
	end

	-- 4) Если есть диск и Inspire живёт > 2.0с — НЕ тратим Inspire, ждём диск
	if preferDiskOverInspire then
		return nil, nil, string.format("WAIT_SHOWER_PREFER_DISK_#%d_%.1f/%.2f", oldestShower.seq, math.floor((now - oldestShower.spawnTime) * 10) / 10, SHOWER_ARRIVE_AT)
	end

	-- 5) Очередь продления Inspire
	if buffRemaining <= DUPED_BUFF_REFRESH_THRESHOLD then
		local nextInspire
		if inspireLifetimeQueueMode then
			nextInspire = getMostExpiringInspire(inspireLifetimeLastPart)
			if not nextInspire then
				inspireLifetimeQueueMode = false
				inspireLifetimeLastPart = nil
				inspireLifetimeHoldUntil = 0
			else
				inspireLifetimeLastPart = nextInspire.part
				inspireLifetimeHoldUntil = now + 1.1
				return "token", nextInspire, "INSPIRE_LIFETIME_QUEUE_NEXT"
			end
		else
			nextInspire = bestInspire
			if nextInspire then
				inspireLifetimeQueueMode = true
				inspireLifetimeLastPart = nextInspire.part
				return "token", nextInspire, "INSPIRE_LIFETIME_QUEUE_FIRST"
			end
		end
	end

	-- 6) Окончание баффа (<= 0.5с): Token Link ТОЛЬКО если ровно 1 Inspire (inspireCount == 1)
	if buffRemaining <= INSPIRE_BUFF_REFRESH_THRESHOLD then
		if inspireCount == 1 then
			local link = getLowestLifetimeToken("Token Link")
			if link then
				return "token", link, "BUFF_<=0.5_TOKEN_LINK_EXACTLY_1_INSPIRE"
			end
		end
		if bestInspire then
			return "token", bestInspire, "BUFF_<=0.5_INSPIRE"
		end
		if oldestShower then
			return "shower", oldestShower, "BUFF_<=0.5_FALLBACK_SHOWER"
		end
		return nil, nil, "BUFF_<=0.5_NO_TOKEN"
	end

	return nil, nil, oldestShower
		and string.format("WAIT_SHOWER_#%d_%.1f/%.2f", oldestShower.seq, math.floor((now - oldestShower.spawnTime) * 10) / 10, SHOWER_ARRIVE_AT)
		or "INSPIRE_BUFF_ACTIVE_WAIT"
end

-- ============================================================
-- TOGGLE & BIND MANAGEMENT
-- ============================================================

local function setEnabled(state)
	enabled = state == true
	if not enabled then
		clearHold()
		destroyAllWalls()
		lastDecision = "PAUSED"
		log("PAUSED")
	else
		lastDecision = ""
		syncWalls(getBuffRemaining())
		log("ENABLED")
	end
	return enabled
end

local function resolveKeyCode(key)
	if typeof(key) == "EnumItem" and key.EnumType == Enum.KeyCode then
		return key
	end
	if type(key) == "string" then
		local clean = key:gsub("^Enum%.KeyCode%.", "")
		for _, item in ipairs(Enum.KeyCode:GetEnumItems()) do
			if item.Name:lower() == clean:lower() then
				return item
			end
		end
	end
	return nil
end

table.insert(conns, UserInputService.InputBegan:Connect(function(input, gameProcessed)
	if gameProcessed then return end
	if input.UserInputType == Enum.UserInputType.Keyboard and input.KeyCode == TOGGLE_KEY then
		setEnabled(not enabled)
	end
end))

-- ============================================================
-- MAIN LOOP (каждый кадр Heartbeat)
-- ============================================================

table.insert(conns, RunService.Heartbeat:Connect(function()
	updatePickedTokens()

	if not enabled then return end

	local buffRemaining = getBuffRemaining()
	syncWalls(buffRemaining)

	if teleportBusy and holdMode ~= "SHOWER" then
		return
	end

	local kind, target, reason = makeDecision()
	if target then
		if reason ~= lastDecision then
			lastDecision = reason
			if kind == "shower" then
				log(string.format("DECISION -> %s | shower=#%d | age=%.2fs | buff=%.2fs",
					tostring(reason), target.seq, tick() - target.spawnTime, buffRemaining))
			else
				log(string.format("DECISION -> %s | target=%s | token=%.2fs | buff=%.2fs",
					tostring(reason), target.kind, getRemaining(target), buffRemaining))
			end
		end
		if kind == "shower" then
			teleportToShower(target, reason, buffRemaining)
		else
			teleportToToken(target, reason)
		end
	elseif reason ~= lastDecision then
		lastDecision = reason
		log(string.format("DECISION -> %s | buff=%.2fs | showers=%d", tostring(reason), buffRemaining, #showerQueue))
	end
end))

-- ============================================================
-- RESPAWN & API
-- ============================================================

table.insert(conns, LocalPlayer.CharacterAdded:Connect(function()
	clearHold()
	lastTeleport = 0
	multiInspireHoldUntil = 0
	multiInspireTargetPart = nil
	multiInspireMode = false
	inspireLifetimeQueueMode = false
	inspireLifetimeLastPart = nil
	inspireLifetimeHoldUntil = 0
	destroyAllWalls()
end))

local function stopAll()
	if statsThread then
		pcall(task.cancel, statsThread)
		statsThread = nil
	end
	for _, c in ipairs(conns) do
		pcall(function() c:Disconnect() end)
	end
	table.clear(conns)
	clearHold()
	destroyAllWalls()
	table.clear(showerQueue)
	table.clear(showerByPart)
	table.clear(activeTokens)
	getgenv().__inspireShowerStop = nil
	getgenv().InspireShower = nil
	log("STOPPED")
end

getgenv().__inspireShowerStop = stopAll
getgenv().InspireShower = {
	SetBind = function(key)
		local kc = resolveKeyCode(key)
		if kc then
			TOGGLE_KEY = kc
			log("BIND -> " .. kc.Name)
			return kc
		end
		log("INVALID BIND:", tostring(key))
		return nil
	end,
	GetBind = function()
		return TOGGLE_KEY
	end,
	Toggle = function()
		return setEnabled(not enabled)
	end,
	SetEnabled = setEnabled,
	IsEnabled = function()
		return enabled
	end,
	Stop = stopAll,
}

print("========================================")
print(string.format("[InspireShower] v3.2 ACTIVE | Bind=%s", TOGGLE_KEY.Name))
print(string.format("[InspireShower] Shower: arrive=%.2fs | dist<=%d | MoveTo until diskGone (max=%.1fs)", SHOWER_ARRIVE_AT, SHOWER_MAX_DIST, SHOWER_MAX_HOLD))
print("========================================")
