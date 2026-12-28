--[[
   ALT Combo Coconut Thrower (Firebase v7.1 - Fixed, Compact GUI)
   Delta-совместим, Lua 5.1.
--]]

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players           = game:GetService("Players")
local Workspace         = game:GetService("Workspace")

-- ====================== НАСТРОЙКИ ======================
local FIREBASE_URL        = "https://fb-proxy-sigma.vercel.app"
local ACCOUNT_ID          = 1
local TOTAL_ACCOUNTS      = 2
local START_DELAY         = 10
local COMBO_DELAY         = 11
local CYCLE_COUNT         = 14
local CYCLE_DELAY         = 10
local COCONUT_INTERVAL    = 10
local QUEUE_POLL_INTERVAL = 1 -- Единый GET /.json раз в 1 сек (экономия запросов)
local STATUS_HEARTBEAT    = 15 -- PUT /status раз в 15 сек (или сразу при смене статуса)
local SKIP_DELAY          = 0.2
local COCONUT_SCAN        = 0.1
local CHAIN_TIMEOUT       = 100
local VALUE_HISTORY_SIZE  = 20
local PREDICT_MIN_POINTS  = 4
local PREDICT_MAX_NEEDED  = 25

local LP = Players.LocalPlayer

local Events               = ReplicatedStorage:WaitForChild("Events")
local PlayerAbilityEvent   = Events:WaitForChild("PlayerAbilityEvent")
local PlayerActivesCommand = Events:WaitForChild("PlayerActivesCommand")
local ItemPackageEvent     = Events:WaitForChild("ItemPackageEvent")

-- ====================== СОСТОЯНИЕ ======================
local lastValue               = -1
local lastValueChangeTime     = tick()
local hasCanister             = false
local hasPorcelain            = false
local comboThread             = nil
local cycleThread             = nil
local totalThrows             = 0
local cycleActive             = false
local firstUpdateReceived     = false
local canThrow                = false
local startTime               = tick()
local skipping                = false
local comboLock               = false
local comboStarting           = false
local comboInCriticalWrite    = false
local lastEquipTime           = 0
local comboThrownBy           = 0
local comboLockTime           = 0
local cycleStartTime          = 0
local skippingTime            = 0
local ourCycleActive          = false

local coconutPresent          = false
local coconutSeenWhileMyQueue = false
local waitingCoconutGone      = false

local comboTimerStart         = 0
local comboTimerDuration      = 0
local comboTimerActive        = false

local lastThrowTime           = 0
local chainWatchActive        = false

local guiMinimized            = false

-- GUI размеры — без строк аккаунтов
local GUI_W = 200
local GUI_H = 141  -- точно под контент с кнопкой Replace Backpack

local cachedQueue          = 0
local cachedValues         = {}
local cachedLastUpdateTime = nil
local cachedLastThrowTime  = 0
local cachedPause          = nil
local lastQueueCheck       = 0
local lastSnapshotTime     = 0
local lastStatusPushTime   = 0
local lastStatusSentKey    = ""
local fbStatus             = "--"

local serverTimeDelta     = 0
local isPaused            = false
local pauseWriteInFlight  = false
local lastPauseToggleTime = 0

local valueHistory     = {}
local lastWrittenValue = -1

-- Queue safety / arbitration
local queueWriteBusy      = false
local queueWriteBusySince = 0
local queueClaimBlocked   = false -- после броска не позволяем тому же аккаунту сразу вернуть очередь
local lastQueueOwnerWrite = 0

local addLog
local logLines = {"", "", ""}

local fbWriteQueue = {}
local myValueUrl   = FIREBASE_URL .. "/accountValues/" .. ACCOUNT_ID .. ".json"
local myValueSeq   = 0

-- ====================== СЕРВЕРНОЕ ВРЕМЯ ======================
local function serverNow()
    return os.time() + serverTimeDelta
end

-- ====================== FIREBASE WORKER ======================
local function safeRequest(url, method, body)
    local result = nil
    for attempt = 1, 3 do
        local ok, res = pcall(function()
            return request({
                Url     = url,
                Method  = method,
                Headers = method ~= "GET" and {["Content-Type"] = "application/json"} or nil,
                Body    = body
            })
        end)
        if ok and res and res.StatusCode == 200 and res.Body then
            fbStatus = "OK"
            result   = res.Body
            break
        end
        fbStatus = "ERR" .. attempt
        task.wait(attempt * 0.8)
    end
    if not result then fbStatus = "FAIL" end
    return result
end

local function purgeQueuedWritesForUrl(url)
    for i = #fbWriteQueue, 1, -1 do
        if fbWriteQueue[i].url == url then
            table.remove(fbWriteQueue, i)
        end
    end
end

local function fbWriteAsync(url, method, body, seq)
    -- Если уже есть более свежая отложенная запись по тому же URL — заменяем её
    purgeQueuedWritesForUrl(url)
    table.insert(fbWriteQueue, {url = url, method = method, body = body, seq = seq})
end

task.spawn(function()
    while true do
        if #fbWriteQueue > 0 then
            local item = table.remove(fbWriteQueue, 1)
            -- Не перезаписываем более свежее критическое значение accountValues
            if item.url == myValueUrl and item.seq and item.seq < myValueSeq then
                continue
            end
            safeRequest(item.url, item.method, item.body)
        else
            task.wait(0.05)
        end
    end
end)

-- ====================== БЛОКИРОВКА ЗАПИСИ ОЧЕРЕДИ ======================
local function acquireQueueLock(timeoutSec)
    local deadline = tick() + (timeoutSec or 5)
    while queueWriteBusy do
        -- Защита от вечного зависания флага после сбоя/отмены потока
        if queueWriteBusySince > 0 and (tick() - queueWriteBusySince) > 15 then
            queueWriteBusy = false
            queueWriteBusySince = 0
            break
        end
        if tick() >= deadline then
            return false
        end
        task.wait(0.05)
    end
    queueWriteBusy = true
    queueWriteBusySince = tick()
    return true
end

local function releaseQueueLock()
    queueWriteBusy = false
    queueWriteBusySince = 0
end

local function cancelComboThreadSafe()
    if comboThread and not comboInCriticalWrite then
        pcall(task.cancel, comboThread)
        comboThread = nil
    end
end

-- ====================== FIREBASE ФУНКЦИИ ======================
local SV_TIMESTAMP = '{".sv":"timestamp"}'

local function writeThrowBatch(nextQueue)
    nextQueue = math.floor(tonumber(nextQueue) or 0)
    if not acquireQueueLock(5) then
        return false
    end

    local ok = false
    local callOk, res = pcall(function()
        local data = string.format(
            '{"comboQueue":%d,"comboThrownBy":%d,"lastThrowTime":{".sv":"timestamp"},"comboQueueLastUpdate":{".sv":"timestamp"}}',
            nextQueue, ACCOUNT_ID
        )
        return safeRequest(FIREBASE_URL .. "/.json", "PATCH", data)
    end)

    if callOk and res ~= nil then
        ok                  = true
        cachedQueue         = nextQueue
        lastQueueCheck      = tick()
        comboThrownBy       = ACCOUNT_ID
        lastThrowTime       = serverNow()
        lastQueueOwnerWrite = tick()
    end

    releaseQueueLock()
    return ok
end

-- ====================== СНАПШОТ FIREBASE (1 ЗАПРОС ВМЕСТО 5) ======================
local function parseAccountValuesJson(raw)
    local values = {}
    if not raw or raw == "null" then
        return values
    end
    local trimmed = raw:match("^%s*(.-)%s*$")
    if trimmed:sub(1, 1) == "[" then
        -- Firebase RTDB возвращает числовые ключи 1,2 как JSON-массив: [null, 16, 39]
        local inner = trimmed:sub(2, -2)
        local idx   = 0
        for token in inner:gmatch("[^,]+") do
            local t   = token:match("^%s*(.-)%s*$")
            local num = tonumber(t)
            if num then
                values[idx] = num
            end
            idx = idx + 1
        end
    else
        -- Обычный JSON-объект: {"1":16,"2":39}
        for id, val in trimmed:gmatch('"(%d+)"%s*:%s*(-?%d+)') do
            values[tonumber(id)] = tonumber(val)
        end
    end
    return values
end

local function refreshSnapshot(force)
    if not force and lastSnapshotTime > 0 and (tick() - lastSnapshotTime) < (QUEUE_POLL_INTERVAL * 0.8) then
        return true
    end

    local body = safeRequest(FIREBASE_URL .. "/.json", "GET")
    if body == nil then
        return false
    end

    local now = tick()
    lastSnapshotTime = now
    lastQueueCheck   = now

    local trimmed = body:match("^%s*(.-)%s*$")
    if trimmed == "null" or trimmed == "" then
        cachedQueue          = 0
        cachedValues         = {}
        cachedLastUpdateTime = nil
        cachedLastThrowTime  = 0
        cachedPause          = false
        return true
    end

    -- comboQueue
    local qStr = trimmed:match('"comboQueue"%s*:%s*(-?%d+)')
    if qStr then
        cachedQueue = tonumber(qStr) or 0
    elseif trimmed:find('"comboQueue"%s*:%s*null') or not trimmed:find('"comboQueue"%s*:') then
        cachedQueue = 0
    end

    -- comboThrownBy
    local tbStr = trimmed:match('"comboThrownBy"%s*:%s*(-?%d+)')
    if tbStr then
        comboThrownBy = tonumber(tbStr) or 0
    end

    -- comboQueueLastUpdate (ms -> sec)
    local luStr = trimmed:match('"comboQueueLastUpdate"%s*:%s*(%d+)')
    if luStr then
        local ms = tonumber(luStr)
        cachedLastUpdateTime = ms and math.floor(ms / 1000) or nil
    end

    -- lastThrowTime (ms -> sec)
    local ltStr = trimmed:match('"lastThrowTime"%s*:%s*(%d+)')
    if ltStr then
        local ms = tonumber(ltStr)
        local sec = ms and math.floor(ms / 1000) or 0
        cachedLastThrowTime = sec
        if sec > 0 then
            lastThrowTime = math.max(lastThrowTime, sec)
        end
    end

    -- globalPause
    local gpStr = trimmed:match('"globalPause"%s*:%s*(%a+)')
    cachedPause = (gpStr == "true")

    -- accountValues (поддерживает и {...}, и [...])
    local avObj = trimmed:match('"accountValues"%s*:%s*(%b{})')
    if avObj then
        cachedValues = parseAccountValuesJson(avObj)
    else
        local avArr = trimmed:match('"accountValues"%s*:%s*(%b[])')
        if avArr then
            cachedValues = parseAccountValuesJson(avArr)
        else
            cachedValues = {}
        end
    end

    return true
end

local function readQueue()
    if refreshSnapshot(false) then
        return cachedQueue
    end
    -- Только при реальной сетевой ошибке оставляем кэш
    return cachedQueue > 0 and cachedQueue or nil
end

local function readQueueFresh()
    if refreshSnapshot(true) then
        return cachedQueue
    end
    return cachedQueue > 0 and cachedQueue or nil
end

local function writeQueue(value)
    value = math.floor(tonumber(value) or 0)
    if not acquireQueueLock(5) then
        return false
    end

    local ok = false
    local callOk, res = pcall(function()
        local data = string.format(
            '{"comboQueue":%d,"comboQueueLastUpdate":{".sv":"timestamp"}}',
            value
        )
        return safeRequest(FIREBASE_URL .. "/.json", "PATCH", data)
    end)

    if callOk and res ~= nil then
        ok                  = true
        cachedQueue         = value
        lastQueueCheck      = tick()
        lastQueueOwnerWrite = tick()
    end

    releaseQueueLock()
    return ok
end

local function readLastUpdateTime()
    if lastSnapshotTime == 0 then
        refreshSnapshot(true)
    end
    return cachedLastUpdateTime
end

local function readLastThrowTime()
    if lastSnapshotTime == 0 then
        refreshSnapshot(true)
    end
    return cachedLastThrowTime
end

local function writeMyValue(value)
    myValueSeq = myValueSeq + 1
    local seq = myValueSeq

    -- Значения 39 и выход из 39 критичны для очереди, поэтому для них
    -- очищаем старые отложенные записи и ждём подтверждение Firebase.
    local critical = (value == 39) or (lastWrittenValue == 39 and value ~= 39)
    if critical then
        purgeQueuedWritesForUrl(myValueUrl)
        safeRequest(myValueUrl, "PUT", tostring(value))
    else
        fbWriteAsync(myValueUrl, "PUT", tostring(value), seq)
    end
    lastWrittenValue = value
    if value >= 0 then
        cachedValues[ACCOUNT_ID] = value
    end
end

local function writeMyValueIfSignificant(value)
    local sig = (value == 39)
        or (lastWrittenValue == 39 and value ~= 39)
        or (math.abs(value - lastWrittenValue) >= 5)
        or (lastWrittenValue == -1)
    if sig then writeMyValue(value) end
end

local function readAllValues(force)
    if force or lastSnapshotTime == 0 then
        refreshSnapshot(true)
    end
    return cachedValues
end

local function writePauseFlagSync(paused)
    pauseWriteInFlight  = true
    lastPauseToggleTime = tick()
    local pauseUrl = FIREBASE_URL .. "/globalPause.json"
    purgeQueuedWritesForUrl(pauseUrl)
    local ok = safeRequest(pauseUrl, "PUT", paused and "true" or "false") ~= nil
    if ok then
        cachedPause = paused
    end
    lastPauseToggleTime = tick()
    pauseWriteInFlight  = false
    return ok
end

local function readPauseFlag()
    if lastSnapshotTime == 0 then
        refreshSnapshot(true)
    end
    return cachedPause
end

local function writeMyStatus(state, force)
    local safeVal = math.max(0, lastValue >= 0 and lastValue or 0)
    local st      = state or "idle"
    local key     = string.format("%d|%s|%s|%s", safeVal, tostring(cachedQueue == ACCOUNT_ID), tostring(comboLock), st)
    if not force and key == lastStatusSentKey and (tick() - lastStatusPushTime) < STATUS_HEARTBEAT then
        return
    end
    lastStatusSentKey  = key
    lastStatusPushTime = tick()
    local data = string.format(
        '{"value":%d,"queue":%s,"lock":%s,"state":"%s"}',
        safeVal,
        tostring(cachedQueue == ACCOUNT_ID),
        tostring(comboLock),
        st
    )
    fbWriteAsync(FIREBASE_URL .. "/status/" .. ACCOUNT_ID .. ".json", "PUT", data)
end

-- ====================== СИНХРОНИЗАЦИЯ ВРЕМЕНИ ======================
local function syncServerTime()
    local body = safeRequest(
        FIREBASE_URL .. "/serverTimeSync/" .. ACCOUNT_ID .. ".json",
        "PUT", SV_TIMESTAMP
    )
    if body and body ~= "null" then
        local ms = tonumber(body)
        if ms then
            serverTimeDelta = math.floor(ms / 1000) - os.time()
            return true
        end
    end
    return false
end

-- ====================== УМНАЯ ОЧЕРЕДЬ ======================
-- Возвращает другой аккаунт, который действительно имеет 39.
-- 0 = никто не готов; не назначаем очередь случайному аккаунту.
local function findAccountWith39()
    local values = readAllValues() or {}

    for offset = 1, TOTAL_ACCOUNTS do
        local checkId = (ACCOUNT_ID - 1 + offset) % TOTAL_ACCOUNTS + 1
        if checkId ~= ACCOUNT_ID and values[checkId] == 39 then
            return checkId
        end
    end

    return 0
end

local function claimQueueIfReady(reason)
    if lastValue ~= 39 or queueClaimBlocked or isPaused or not canThrow then
        return false
    end

    if cachedQueue == ACCOUNT_ID then
        return true
    end

    local values = readAllValues() or {}

    -- Если текущий владелец очереди всё ещё реально имеет 39, не перетягиваем очередь.
    if cachedQueue >= 1 and cachedQueue <= TOTAL_ACCOUNTS and cachedQueue ~= ACCOUNT_ID then
        if values[cachedQueue] == 39 then
            return false
        end
    end

    -- Если очередь свободна и несколько аккаунтов одновременно готовы, выбираем
    -- детерминированно наименьший ID, чтобы они не перетягивали очередь друг у друга.
    if cachedQueue <= 0 then
        for id = 1, ACCOUNT_ID - 1 do
            if values[id] == 39 then
                return false
            end
        end
    end

    local ok = writeQueue(ACCOUNT_ID)
    if ok then
        addLog("39 → Queue me" .. (reason and (" (" .. reason .. ")") or ""))
    end
    return ok
end

-- ====================== ПРЕДСКАЗАНИЕ ======================
local function addValueHistory(value)
    table.insert(valueHistory, {t = tick(), v = value})
    while #valueHistory > VALUE_HISTORY_SIZE do
        table.remove(valueHistory, 1)
    end
end

local function predictWillReach39()
    if lastValue >= 39 then return true end
    if #valueHistory < PREDICT_MIN_POINTS then return true end
    local oldest   = valueHistory[1]
    local newest   = valueHistory[#valueHistory]
    local timeDiff = newest.t - oldest.t
    if timeDiff < 1 then return true end
    local rate = (newest.v - oldest.v) / timeDiff
    if rate <= 0 then return false end
    return ((39 - lastValue) / rate) < PREDICT_MAX_NEEDED
end

-- ====================== GUI ======================
local playerGui = LP:WaitForChild("PlayerGui")
local oldGui = playerGui:FindFirstChild("ComboThrower_" .. ACCOUNT_ID)
if oldGui then oldGui:Destroy() end

local screenGui = Instance.new("ScreenGui")
screenGui.Name         = "ComboThrower_" .. ACCOUNT_ID
screenGui.ResetOnSpawn = false
screenGui.Parent       = playerGui

local frame = Instance.new("Frame")
frame.Size                   = UDim2.new(0, GUI_W, 0, GUI_H)
frame.Position               = UDim2.new(0, 8, 0, 8 + (ACCOUNT_ID - 1) * (GUI_H + 6))
frame.BackgroundColor3       = Color3.fromRGB(22, 22, 28)
frame.BackgroundTransparency = 0.15
frame.BorderSizePixel        = 0
frame.Active                 = true
frame.Draggable              = true
frame.ClipsDescendants       = true
frame.Visible                = true
frame.Parent                 = screenGui

local topBar = Instance.new("Frame")
topBar.Size             = UDim2.new(1, 0, 0, 2)
topBar.Position         = UDim2.new(0, 0, 0, 0)
topBar.BackgroundColor3 = Color3.fromRGB(100, 100, 100)
topBar.BorderSizePixel  = 0
topBar.Parent           = frame

local toggleBtn = Instance.new("TextButton")
toggleBtn.Size                   = UDim2.new(0, 16, 0, 14)
toggleBtn.Position               = UDim2.new(1, -18, 0, 3)
toggleBtn.BackgroundColor3       = Color3.fromRGB(180, 50, 50)
toggleBtn.BackgroundTransparency = 0.3
toggleBtn.Text                   = "×"
toggleBtn.TextColor3             = Color3.fromRGB(255, 255, 255)
toggleBtn.Font                   = Enum.Font.GothamBold
toggleBtn.TextSize               = 11
toggleBtn.BorderSizePixel        = 0
toggleBtn.ZIndex                 = 10
toggleBtn.Parent                 = frame

local statusLabel = Instance.new("TextLabel")
statusLabel.Size                   = UDim2.new(1, -24, 0, 14)
statusLabel.Position               = UDim2.new(0, 4, 0, 3)
statusLabel.BackgroundTransparency = 1
statusLabel.Text                   = "Val:-- | Q:-- | #" .. ACCOUNT_ID
statusLabel.TextColor3             = Color3.fromRGB(220, 220, 220)
statusLabel.Font                   = Enum.Font.GothamBold
statusLabel.TextSize               = 10
statusLabel.TextXAlignment         = Enum.TextXAlignment.Left
statusLabel.Parent                 = frame

local countdownLabel = Instance.new("TextLabel")
countdownLabel.Size                   = UDim2.new(1, -8, 0, 12)
countdownLabel.Position               = UDim2.new(0, 4, 0, 19)
countdownLabel.BackgroundTransparency = 1
countdownLabel.Text                   = "Initializing..."
countdownLabel.TextColor3             = Color3.fromRGB(255, 200, 80)
countdownLabel.Font                   = Enum.Font.Gotham
countdownLabel.TextSize               = 9
countdownLabel.TextXAlignment         = Enum.TextXAlignment.Left
countdownLabel.Parent                 = frame

local throwsLabel = Instance.new("TextLabel")
throwsLabel.Size                   = UDim2.new(1, -8, 0, 11)
throwsLabel.Position               = UDim2.new(0, 4, 0, 33)
throwsLabel.BackgroundTransparency = 1
throwsLabel.Text                   = "Throws: 0 | FB: --"
throwsLabel.TextColor3             = Color3.fromRGB(160, 200, 160)
throwsLabel.Font                   = Enum.Font.Gotham
throwsLabel.TextSize               = 9
throwsLabel.TextXAlignment         = Enum.TextXAlignment.Left
throwsLabel.Parent                 = frame

local valBarBg = Instance.new("Frame")
valBarBg.Size             = UDim2.new(1, -8, 0, 4)
valBarBg.Position         = UDim2.new(0, 4, 0, 46)
valBarBg.BackgroundColor3 = Color3.fromRGB(45, 45, 50)
valBarBg.BorderSizePixel  = 0
valBarBg.Parent           = frame

local valBarFill = Instance.new("Frame")
valBarFill.Size             = UDim2.new(0, 0, 1, 0)
valBarFill.BackgroundColor3 = Color3.fromRGB(255, 120, 0)
valBarFill.BorderSizePixel  = 0
valBarFill.Parent           = valBarBg

local timerBarBg = Instance.new("Frame")
timerBarBg.Size             = UDim2.new(1, -8, 0, 4)
timerBarBg.Position         = UDim2.new(0, 4, 0, 52)
timerBarBg.BackgroundColor3 = Color3.fromRGB(45, 45, 50)
timerBarBg.BorderSizePixel  = 0
timerBarBg.Visible          = false
timerBarBg.Parent           = frame

local timerBarFill = Instance.new("Frame")
timerBarFill.Size             = UDim2.new(1, 0, 1, 0)
timerBarFill.BackgroundColor3 = Color3.fromRGB(255, 200, 0)
timerBarFill.BorderSizePixel  = 0
timerBarFill.Parent           = timerBarBg

local predictLabel = Instance.new("TextLabel")
predictLabel.Size                   = UDim2.new(1, -8, 0, 11)
predictLabel.Position               = UDim2.new(0, 4, 0, 58)
predictLabel.BackgroundTransparency = 1
predictLabel.Text                   = "Pred: --"
predictLabel.TextColor3             = Color3.fromRGB(180, 180, 100)
predictLabel.Font                   = Enum.Font.Code
predictLabel.TextSize               = 8
predictLabel.TextXAlignment         = Enum.TextXAlignment.Left
predictLabel.Parent                 = frame

local logLabels = {}
for i = 1, 3 do
    local lbl = Instance.new("TextLabel")
    lbl.Size                   = UDim2.new(1, -8, 0, 10)
    lbl.Position               = UDim2.new(0, 4, 0, 70 + (i - 1) * 10)
    lbl.BackgroundTransparency = 1
    lbl.Text                   = ""
    lbl.Font                   = Enum.Font.Code
    lbl.TextSize               = 8
    lbl.TextXAlignment         = Enum.TextXAlignment.Left
    lbl.TextColor3             = Color3.fromRGB(
        160 - (i - 1) * 30,
        220 - (i - 1) * 40,
        160 - (i - 1) * 30
    )
    lbl.Parent   = frame
    logLabels[i] = lbl
end

local BTN_Y = 102

local btnReset = Instance.new("TextButton")
btnReset.Size             = UDim2.new(0, 58, 0, 16)
btnReset.Position         = UDim2.new(0, 4, 0, BTN_Y)
btnReset.BackgroundColor3 = Color3.fromRGB(160, 45, 45)
btnReset.Text             = "Reset Q"
btnReset.TextColor3       = Color3.fromRGB(255, 255, 255)
btnReset.Font             = Enum.Font.Gotham
btnReset.TextSize         = 8
btnReset.BorderSizePixel  = 0
btnReset.Parent           = frame

local btnForce = Instance.new("TextButton")
btnForce.Size             = UDim2.new(0, 52, 0, 16)
btnForce.Position         = UDim2.new(0, 66, 0, BTN_Y)
btnForce.BackgroundColor3 = Color3.fromRGB(40, 130, 40)
btnForce.Text             = "Force Me"
btnForce.TextColor3       = Color3.fromRGB(255, 255, 255)
btnForce.Font             = Enum.Font.Gotham
btnForce.TextSize         = 8
btnForce.BorderSizePixel  = 0
btnForce.Parent           = frame

local btnPause = Instance.new("TextButton")
btnPause.Size             = UDim2.new(0, 62, 0, 16)
btnPause.Position         = UDim2.new(0, 122, 0, BTN_Y)
btnPause.BackgroundColor3 = Color3.fromRGB(40, 80, 180)
btnPause.Text             = "⏸ Pause"
btnPause.TextColor3       = Color3.fromRGB(255, 255, 255)
btnPause.Font             = Enum.Font.Gotham
btnPause.TextSize         = 8
btnPause.BorderSizePixel  = 0
btnPause.Parent           = frame

local btnReplaceBag = Instance.new("TextButton")
btnReplaceBag.Size             = UDim2.new(1, -8, 0, 16)
btnReplaceBag.Position         = UDim2.new(0, 4, 0, BTN_Y + 19)
btnReplaceBag.BackgroundColor3 = Color3.fromRGB(110, 75, 160)
btnReplaceBag.Text             = "Replace Backpack"
btnReplaceBag.TextColor3       = Color3.fromRGB(255, 255, 255)
btnReplaceBag.Font             = Enum.Font.Gotham
btnReplaceBag.TextSize         = 8
btnReplaceBag.BorderSizePixel  = 0
btnReplaceBag.Parent           = frame

-- ====================== ЛОГ ======================
function addLog(msg)
    table.insert(logLines, 1, msg)
    if #logLines > 3 then table.remove(logLines, 4) end
    for i = 1, 3 do
        logLabels[i].Text = logLines[i] or ""
    end
end

local function setBarColor(color)
    topBar.BackgroundColor3 = color
end

-- ====================== GUI ОБНОВЛЕНИЕ ======================
local function updateValBar()
    local p = math.max(0, math.min(1, (lastValue >= 0 and lastValue or 0) / 39))
    valBarFill.Size = UDim2.new(p, 0, 1, 0)
    if p >= 1 then
        valBarFill.BackgroundColor3 = Color3.fromRGB(50, 230, 50)
    elseif p > 0.7 then
        valBarFill.BackgroundColor3 = Color3.fromRGB(255, 200, 0)
    else
        valBarFill.BackgroundColor3 = Color3.fromRGB(255, 120, 0)
    end
end

local function updatePredictLabel()
    if lastValue >= 39 then
        predictLabel.Text       = "Pred: READY ✓"
        predictLabel.TextColor3 = Color3.fromRGB(50, 220, 50)
        return
    end
    if #valueHistory < PREDICT_MIN_POINTS then
        predictLabel.Text       = "Pred: collecting..."
        predictLabel.TextColor3 = Color3.fromRGB(120, 120, 120)
        return
    end
    local oldest   = valueHistory[1]
    local newest   = valueHistory[#valueHistory]
    local timeDiff = newest.t - oldest.t
    if timeDiff < 1 then predictLabel.Text = "Pred: --"; return end
    local rate = (newest.v - oldest.v) / timeDiff
    if rate <= 0 then
        predictLabel.Text       = "Pred: not growing ✗"
        predictLabel.TextColor3 = Color3.fromRGB(255, 70, 70)
        return
    end
    local secs = (39 - lastValue) / rate
    if secs < PREDICT_MAX_NEEDED then
        predictLabel.Text       = string.format("Pred: ~%.0fs to 39 ✓", secs)
        predictLabel.TextColor3 = Color3.fromRGB(100, 220, 100)
    else
        predictLabel.Text       = string.format("Pred: ~%.0fs SKIP ✗", secs)
        predictLabel.TextColor3 = Color3.fromRGB(255, 140, 40)
    end
end

local function updateGUI()
    local safeVal = lastValue >= 0 and lastValue or 0

    statusLabel.Text = string.format("Val:%d | Q:%s | #%d%s",
        safeVal, tostring(cachedQueue), ACCOUNT_ID,
        isPaused and " ⏸" or "")
    throwsLabel.Text = string.format("Throws: %d | FB: %s", totalThrows, fbStatus)

    updateValBar()
    updatePredictLabel()

    local isMyQ = (cachedQueue == ACCOUNT_ID)

    if isPaused then
        setBarColor(Color3.fromRGB(80, 80, 200))
        countdownLabel.Text       = "⏸ PAUSED"
        countdownLabel.TextColor3 = Color3.fromRGB(150, 150, 255)
    elseif comboLock then
        setBarColor(Color3.fromRGB(255, 190, 0))
        countdownLabel.TextColor3 = Color3.fromRGB(255, 210, 80)
        if waitingCoconutGone then
            countdownLabel.Text = "Coconut — waiting gone..."
        elseif comboTimerActive then
            local rem = math.max(0, comboTimerDuration - (tick() - comboTimerStart))
            countdownLabel.Text = string.format("Combo delay: %.0fs", rem)
        else
            countdownLabel.Text = "Combo in progress"
        end
    elseif chainWatchActive then
        setBarColor(Color3.fromRGB(220, 40, 40))
        countdownLabel.Text       = "Chain dead — recovering"
        countdownLabel.TextColor3 = Color3.fromRGB(255, 100, 100)
    elseif skipping then
        setBarColor(Color3.fromRGB(255, 100, 0))
        countdownLabel.Text       = "Skipping..."
        countdownLabel.TextColor3 = Color3.fromRGB(255, 160, 60)
    elseif cycleActive then
        setBarColor(Color3.fromRGB(0, 130, 255))
        countdownLabel.Text       = "Cycle active"
        countdownLabel.TextColor3 = Color3.fromRGB(80, 180, 255)
    elseif isMyQ and coconutPresent then
        setBarColor(Color3.fromRGB(255, 190, 0))
        countdownLabel.Text       = "Watching coconut..."
        countdownLabel.TextColor3 = Color3.fromRGB(255, 210, 80)
    elseif isMyQ and lastValue == 39 then
        setBarColor(Color3.fromRGB(0, 220, 0))
        countdownLabel.Text       = "My turn — ready!"
        countdownLabel.TextColor3 = Color3.fromRGB(80, 255, 80)
    elseif isMyQ then
        setBarColor(Color3.fromRGB(255, 140, 0))
        countdownLabel.Text       = "My turn (no 39)"
        countdownLabel.TextColor3 = Color3.fromRGB(255, 170, 60)
    elseif not canThrow then
        setBarColor(Color3.fromRGB(100, 100, 100))
        local rem = math.max(0, START_DELAY - (tick() - startTime))
        countdownLabel.Text       = "Wait " .. math.ceil(rem) .. "s"
        countdownLabel.TextColor3 = Color3.fromRGB(150, 150, 150)
    else
        setBarColor(Color3.fromRGB(70, 70, 80))
        countdownLabel.Text       = "Watching Q=" .. tostring(cachedQueue)
        countdownLabel.TextColor3 = Color3.fromRGB(140, 140, 150)
    end
end

-- ====================== ХАРТБИТ ======================
task.spawn(function()
    writeMyStatus("starting", true)
    while true do
        task.wait(STATUS_HEARTBEAT)
        local state
        if isPaused then
            state = "paused"
        elseif comboLock then
            state = comboTimerActive and "timer" or "lock"
        elseif cycleActive then
            state = "cycle"
        elseif not canThrow then
            state = "starting"
        else
            state = "idle"
        end
        writeMyStatus(state, true)
        if firstUpdateReceived then
            writeMyValueIfSignificant(lastValue >= 0 and lastValue or 0)
        end
    end
end)

-- ====================== ТАЙМЕР ======================
local function startGuiTimer(duration)
    comboTimerStart    = tick()
    comboTimerDuration = duration
    comboTimerActive   = true
    timerBarBg.Visible = true
end

local function stopGuiTimer()
    comboTimerActive   = false
    timerBarBg.Visible = false
    timerBarFill.Size  = UDim2.new(1, 0, 1, 0)
end

task.spawn(function()
    while true do
        task.wait(0.1)
        if comboTimerActive and comboTimerDuration > 0 then
            local elapsed  = tick() - comboTimerStart
            local progress = math.max(0, math.min(1, 1 - elapsed / comboTimerDuration))
            timerBarFill.Size = UDim2.new(progress, 0, 1, 0)
            if progress > 0.5 then
                timerBarFill.BackgroundColor3 = Color3.fromRGB(
                    math.floor((1 - progress) * 2 * 255), 200, 0)
            else
                timerBarFill.BackgroundColor3 = Color3.fromRGB(
                    255, math.floor(progress * 2 * 200), 0)
            end
            if not guiMinimized then updateGUI() end
        end
    end
end)

toggleBtn.MouseButton1Click:Connect(function()
    guiMinimized = not guiMinimized
    if guiMinimized then
        frame.Size = UDim2.new(0, GUI_W, 0, 18)
        toggleBtn.Text = "▼"
        toggleBtn.BackgroundColor3 = Color3.fromRGB(40, 100, 40)
    else
        frame.Size = UDim2.new(0, GUI_W, 0, GUI_H)
        toggleBtn.Text = "×"
        toggleBtn.BackgroundColor3 = Color3.fromRGB(180, 50, 50)
        updateGUI()
    end
end)

-- ====================== ЭКИПИРОВКА ======================
local function isAccessoryEquipped(name)
    local char = LP.Character
    if not char then return false end
    for _, c in ipairs(char:GetChildren()) do
        if c:IsA("Accessory") and c.Name == name then return true end
    end
    return false
end

local function equipAccessory(itemType)
    local ok = pcall(function()
        ItemPackageEvent:InvokeServer("Equip", {Category = "Accessory", Type = itemType})
    end)
    if ok then task.wait(0.5) end
    return ok
end

local function equipCanister()
    hasCanister = isAccessoryEquipped("Coconut Canister")
    if hasCanister then return end
    if tick() - lastEquipTime < 3 then return end
    lastEquipTime = tick()
    if equipAccessory("Coconut Canister") then
        hasCanister  = isAccessoryEquipped("Coconut Canister")
        hasPorcelain = false
    end
end

local function equipPorcelain()
    hasPorcelain = isAccessoryEquipped("Porcelain Port-O-Hive")
    if hasPorcelain then return end
    if tick() - lastEquipTime < 3 then return end
    lastEquipTime = tick()
    if equipAccessory("Porcelain Port-O-Hive") then
        hasPorcelain = isAccessoryEquipped("Porcelain Port-O-Hive")
        hasCanister  = false
    end
end

local function syncEquipByValue(value)
    if value < 0 then return end
    if value <= 34 then equipCanister() else equipPorcelain() end
end

-- ====================== СБРОС ======================
local function resetAllStates(reason)
    cancelComboThreadSafe()
    if cycleThread then pcall(task.cancel, cycleThread); cycleThread = nil end
    comboLock               = false
    comboStarting           = false
    comboLockTime           = 0
    cycleActive             = false
    cycleStartTime          = 0
    ourCycleActive          = false
    skipping                = false
    skippingTime            = 0
    chainWatchActive        = false
    waitingCoconutGone      = false
    coconutSeenWhileMyQueue = false
    queueClaimBlocked       = false
    stopGuiTimer()
    addLog("Reset: " .. (reason or "?"))
    updateGUI()
end

-- ====================== БРОСОК ======================
local function SpawnCoconut()
    pcall(function()
        PlayerActivesCommand:FireServer({Name = "Coconut"})
    end)
    totalThrows   = totalThrows + 1
    lastThrowTime = serverNow()
    updateGUI()
    addLog("Throw! #" .. totalThrows)
end

-- ====================== ЦИКЛ ======================
local function startCycle(count)
    if cycleActive then return end
    cycleActive    = true
    ourCycleActive = true
    cycleStartTime = tick()
    updateGUI()
    cycleThread = task.spawn(function()
        local ok, err = pcall(function()
            task.wait(CYCLE_DELAY)
            for i = 1, count do
                if isPaused then break end
                SpawnCoconut()
                if i < count then task.wait(COCONUT_INTERVAL) end
            end
        end)
        if not ok then addLog("Cycle err: " .. tostring(err)) end
        cycleActive    = false
        ourCycleActive = false
        cycleStartTime = 0
        cycleThread    = nil
        updateGUI()
    end)
end

-- ====================== ПРОПУСК ХОДА ======================
local function skipTurn()
    if skipping or comboLock or not canThrow then return end
    if cachedQueue ~= ACCOUNT_ID then return end
    if coconutPresent or isPaused then return end

    skipping     = true
    skippingTime = tick()
    updateGUI()

    task.spawn(function()
        task.wait(SKIP_DELAY)
        if lastValue == 39 or coconutPresent then
            addLog("Skip abort — got 39")
            skipping, skippingTime = false, 0
            updateGUI()
            return
        end
        local current = readQueueFresh()
        if current ~= ACCOUNT_ID then
            addLog("Skip abort — Q moved")
            skipping, skippingTime = false, 0
            updateGUI()
            return
        end
        local targetQ = findAccountWith39()
        writeQueue(targetQ)
        coconutSeenWhileMyQueue = false
        addLog("Skip → Acc" .. targetQ)
        skipping, skippingTime = false, 0
        updateGUI()
    end)
end

-- ====================== ОСНОВНОЕ КОМБО ======================
local function startCombo()
    if comboStarting or comboLock or not canThrow or isPaused then return end

    if lastValue ~= 39 then
        if not predictWillReach39() then
            addLog("Pred: skip (won't reach 39)")
        else
            addLog("No 39 (val=" .. lastValue .. ") → skip")
        end
        skipTurn()
        return
    end

    comboStarting = true

    local freshQ = readQueueFresh()
    if freshQ ~= ACCOUNT_ID then
        addLog("Combo abort: Q=" .. tostring(freshQ))
        comboStarting = false
        return
    end

    comboLock               = true
    comboStarting           = false
    comboLockTime           = tick()
    coconutSeenWhileMyQueue = false
    writeMyStatus("lock")
    updateGUI()

    comboThread = task.spawn(function()
        local ok, err = pcall(function()
            local timerDone = false
            while not timerDone do
                if isPaused then addLog("Abort: paused"); return end
                if cachedQueue ~= ACCOUNT_ID then addLog("Abort: Q changed"); return end
                if lastValue ~= 39 then
                    addLog("Abort: val dropped")
                    writeQueue(findAccountWith39())
                    return
                end

                addLog("Combo delay " .. COMBO_DELAY .. "s")
                writeMyStatus("timer")
                startGuiTimer(COMBO_DELAY)

                local tStart      = tick()
                local interrupted = false

                while (tick() - tStart) < COMBO_DELAY do
                    task.wait(COCONUT_SCAN)
                    if isPaused then
                        stopGuiTimer()
                        addLog("Abort: paused in timer")
                        writeQueue(findAccountWith39())
                        return
                    end
                    if coconutPresent and not ourCycleActive then
                        interrupted = true
                        break
                    end
                    if lastValue ~= 39 then
                        stopGuiTimer()
                        addLog("Abort: val dropped in timer")
                        writeQueue(findAccountWith39())
                        return
                    end
                    if cachedQueue ~= ACCOUNT_ID then
                        stopGuiTimer()
                        addLog("Abort: Q changed in timer")
                        return
                    end
                end

                stopGuiTimer()

                if interrupted then
                    waitingCoconutGone = true
                    updateGUI()
                    addLog("Coconut mid-timer → restart")
                    while coconutPresent do
                        task.wait(COCONUT_SCAN)
                        if isPaused then
                            waitingCoconutGone = false
                            addLog("Abort: paused (coco)")
                            writeQueue(findAccountWith39())
                            return
                        end
                        if lastValue ~= 39 then
                            waitingCoconutGone = false
                            addLog("Abort: val<39 (coco)")
                            writeQueue(findAccountWith39())
                            return
                        end
                        if cachedQueue ~= ACCOUNT_ID then
                            waitingCoconutGone = false
                            addLog("Abort: Q moved (coco)")
                            return
                        end
                    end
                    waitingCoconutGone = false
                    addLog("Gone → restart delay")
                else
                    timerDone = true
                end
            end

            local freshQueue = readQueueFresh()
            if freshQueue ~= ACCOUNT_ID then addLog("Abort final: Q"); return end
            if lastValue ~= 39 then
                addLog("Abort final: val")
                writeQueue(findAccountWith39())
                return
            end
            if isPaused then
                addLog("Abort final: paused")
                writeQueue(findAccountWith39())
                return
            end

            -- Критическая секция: запрещаем task.cancel, пока идёт PATCH очереди
            comboInCriticalWrite = true
            local nextQ = findAccountWith39()
            SpawnCoconut()
            local writeOk = writeThrowBatch(nextQ)
            if not writeOk then
                -- Повторная попытка освободить очередь, чтобы эстафета не залипла
                writeOk = writeQueue(nextQ)
            end
            comboInCriticalWrite = false

            queueClaimBlocked = writeOk
            coconutSeenWhileMyQueue = false
            writeMyStatus("threw")
            if writeOk then
                addLog("Threw! → Acc" .. tostring(nextQ))
            else
                addLog("Threw! → Q write FAIL")
            end
            startCycle(CYCLE_COUNT)
        end)

        comboInCriticalWrite = false
        waitingCoconutGone   = false
        stopGuiTimer()

        if not ok then
            addLog("Err: " .. tostring(err):sub(1, 22))
            local cur = readQueueFresh()
            if cur == ACCOUNT_ID then writeQueue(findAccountWith39()) end
        end

        comboLock     = false
        comboLockTime = 0
        comboThread   = nil
        writeMyStatus("idle")
        updateGUI()
    end)
end

-- ====================== ДЕТЕКТОР ComboCoconut ======================
task.spawn(function()
    while true do
        local present   = false
        local particles = Workspace:FindFirstChild("Particles")
        if particles then
            present = particles:FindFirstChild("ComboCoconut", true) ~= nil
        end

        if present and not coconutPresent then
            coconutPresent = true
            addLog("Coconut appeared")
            updateGUI()

        elseif not present and coconutPresent then
            coconutPresent = false
            addLog("Coconut gone")

            local queueToUse = cachedQueue

            if queueToUse ~= ACCOUNT_ID then
                task.wait(0.5)
                queueToUse = readQueueFresh()
            end

            if queueToUse == ACCOUNT_ID
                and canThrow
                and not comboLock
                and not comboStarting
                and not skipping
                and not isPaused
            then
                addLog("My turn Q=" .. tostring(queueToUse) .. " → combo")
                startCombo()
            else
                if queueToUse ~= ACCOUNT_ID then
                    addLog("Not my turn Q=" .. tostring(queueToUse))
                elseif comboLock then
                    addLog("Skip: comboLock")
                elseif not canThrow then
                    addLog("Skip: canThrow=false")
                elseif isPaused then
                    addLog("Skip: paused")
                end
            end

            coconutSeenWhileMyQueue = false
            updateGUI()
        end

        task.wait(COCONUT_SCAN)
    end
end)

-- ====================== ЕДИНЫЙ ПОЛЛИНГ (ОЧЕРЕДЬ + ПАУЗА + ЗНАЧЕНИЯ) ======================
local function applyRemotePauseIfChanged()
    if pauseWriteInFlight or (tick() - lastPauseToggleTime) < 8 then
        return
    end
    local serverPaused = cachedPause
    if serverPaused ~= nil and serverPaused ~= isPaused then
        isPaused = serverPaused
        if isPaused then
            cancelComboThreadSafe()
            if cycleThread then pcall(task.cancel, cycleThread); cycleThread = nil end
            stopGuiTimer()
            comboLock      = false
            comboStarting  = false
            cycleActive    = false
            ourCycleActive = false
            skipping       = false
            btnPause.BackgroundColor3 = Color3.fromRGB(180, 130, 0)
            btnPause.Text             = "▶ Resume"
            addLog("Remote pause")
        else
            btnPause.BackgroundColor3 = Color3.fromRGB(40, 80, 180)
            btnPause.Text             = "⏸ Pause"
            addLog("Remote resume")
        end
        updateGUI()
    end
end

task.spawn(function()
    while not canThrow do task.wait(0.5) end
    while true do
        task.wait(QUEUE_POLL_INTERVAL)
        -- Один GET /.json обновляет очередь, значения, паузу, lastThrowTime и lastUpdate
        refreshSnapshot(false)
        applyRemotePauseIfChanged()

        if isPaused then continue end
        if canThrow and not comboLock and not comboStarting
            and not skipping then

            if lastValue == 39 and not queueClaimBlocked then
                claimQueueIfReady("poll")
            end

            updateGUI()
            if cachedQueue == ACCOUNT_ID then
                if coconutPresent then
                    coconutSeenWhileMyQueue = true
                    addLog("My turn, coconut — watch")
                elseif lastValue == 39 then
                    addLog("My turn val=39 → combo")
                    startCombo()
                else
                    skipTurn()
                end
            end
        end
    end
end)

-- ====================== СЛУШАТЕЛЬ ======================
PlayerAbilityEvent.OnClientEvent:Connect(function(data)
    if type(data) ~= "table" then return end
    for tag, info in pairs(data) do
        if type(info) == "table"
            and (tag == "Combo Coconuts" or tag == "ComboCoconuts")
            and info.Action == "Update"
        then
            local value = info.Values and info.Values[1] or 0
            if not firstUpdateReceived then
                firstUpdateReceived = true
                lastValue           = value
                lastValueChangeTime = tick()
                addValueHistory(value)
                writeMyValueIfSignificant(value)
                syncEquipByValue(value)
                updateGUI()
                addLog("Init val=" .. value)
                if value == 39 and not queueClaimBlocked then
                    task.spawn(function()
                        if claimQueueIfReady("init39") and not coconutPresent
                            and cachedQueue == ACCOUNT_ID and not comboLock and not comboStarting
                            and not isPaused then
                            startCombo()
                        end
                    end)
                end
                return
            end
            if value ~= lastValue then
                lastValue           = value
                lastValueChangeTime = tick()
                addValueHistory(value)
                writeMyValueIfSignificant(value)
                updateGUI()
                syncEquipByValue(value)

                if value < 39 then
                    queueClaimBlocked = false

                    if comboLock or comboStarting then
                        cancelComboThreadSafe()
                        waitingCoconutGone = false
                        stopGuiTimer()
                        comboStarting = false
                        comboLock     = false
                        comboLockTime = 0
                    end

                    task.spawn(function()
                        local cur = readQueueFresh()
                        if cur == ACCOUNT_ID then
                            local t = findAccountWith39()
                            writeQueue(t)
                            addLog("Val<39 → Acc" .. tostring(t))
                        end
                        coconutSeenWhileMyQueue = false
                        updateGUI()
                    end)
                elseif value == 39 and not queueClaimBlocked then
                    task.spawn(function()
                        if claimQueueIfReady("39") and not coconutPresent
                            and cachedQueue == ACCOUNT_ID and not comboLock and not comboStarting
                            and not isPaused then
                            startCombo()
                        end
                    end)
                end
            end
        end
    end
end)

-- ====================== КНОПКА ПАУЗЫ ======================
btnPause.MouseButton1Click:Connect(function()
    local targetPause = not isPaused
    isPaused = targetPause

    task.spawn(function()
        writePauseFlagSync(targetPause)
    end)

    if isPaused then
        btnPause.BackgroundColor3 = Color3.fromRGB(180, 130, 0)
        btnPause.Text             = "▶ Resume"
        cancelComboThreadSafe()
        if cycleThread then pcall(task.cancel, cycleThread); cycleThread = nil end
        stopGuiTimer()
        comboLock          = false
        comboStarting      = false
        comboLockTime      = 0
        cycleActive        = false
        ourCycleActive     = false
        skipping           = false
        waitingCoconutGone = false
        task.spawn(function()
            local cur = readQueueFresh()
            if cur == ACCOUNT_ID then
                local t = findAccountWith39()
                writeQueue(t)
                addLog("Paused → Acc" .. tostring(t))
            end
            writeMyStatus("paused")
            updateGUI()
        end)
        addLog("Paused — all stopped")
    else
        btnPause.BackgroundColor3 = Color3.fromRGB(40, 80, 180)
        btnPause.Text             = "⏸ Pause"
        addLog("Resumed")
        writeMyStatus("idle")
        updateGUI()
    end
end)

-- Удалённый синк паузы теперь работает внутри единого GET /.json поллинга (без лишних запросов)

-- ====================== CHARACTERADDED ======================
local function onCharacterAdded()
    addLog("Respawn — reset")
    resetAllStates("respawn")
    task.wait(2)
    hasCanister  = false
    hasPorcelain = false
    if firstUpdateReceived then
        syncEquipByValue(lastValue)
    end
    task.spawn(function()
        local cur = readQueueFresh()
        if cur == ACCOUNT_ID then
            local t = findAccountWith39()
            writeQueue(t)
            addLog("Respawn: Q → Acc" .. tostring(t))
        end
        updateGUI()
    end)
end

LP.CharacterAdded:Connect(onCharacterAdded)
if LP.Character then
    task.spawn(function()
        task.wait(1)
        if firstUpdateReceived then
            syncEquipByValue(lastValue)
        end
    end)
end

-- ====================== ЗАДЕРЖКА СТАРТА ======================
task.spawn(function()
    local jitter = (ACCOUNT_ID - 1) * 3
    task.wait(jitter)

    startTime = tick()

    addLog("Syncing time...")
    if syncServerTime() then
        addLog("Time OK (delta " .. serverTimeDelta .. "s)")
    else
        addLog("Time sync fail — local time")
        serverTimeDelta = 0
    end
    lastThrowTime = serverNow()

    while tick() - startTime < START_DELAY do
        if tick() - lastQueueCheck > 3 then readQueue() end
        local rem = math.max(0, START_DELAY - (tick() - startTime))
        countdownLabel.Text       = "Wait " .. math.ceil(rem) .. "s"
        countdownLabel.TextColor3 = Color3.fromRGB(150, 150, 150)
        task.wait(0.5)
    end

    task.wait((ACCOUNT_ID - 1) * 1.5)
    readQueue()

    local lastUpdate = readLastUpdateTime()
    local startupIdleLimit = 300 + (ACCOUNT_ID - 1) * 30
    if lastUpdate and (serverNow() - lastUpdate) > startupIdleLimit then
        local t = findAccountWith39()
        writeQueue(t)
        addLog("Queue idle >5m → reset to " .. tostring(t))
    end

    local fbLast = readLastThrowTime()
    if fbLast and fbLast > 0 then
        lastThrowTime = fbLast
    end

    local remotePause = readPauseFlag()
    if remotePause ~= nil then
        isPaused = remotePause
    end
    if isPaused then
        btnPause.BackgroundColor3 = Color3.fromRGB(180, 130, 0)
        btnPause.Text             = "▶ Resume"
        addLog("Started paused")
    end

    if firstUpdateReceived then
        writeMyValue(lastValue >= 0 and lastValue or 0)
    end
    writeMyStatus("idle")

    canThrow = true
    addLog("Start #" .. ACCOUNT_ID)
    updateGUI()
    if lastValue == 39 and not queueClaimBlocked then
        task.spawn(function()
            if claimQueueIfReady("startup39") and not coconutPresent
                and cachedQueue == ACCOUNT_ID and not comboLock and not comboStarting
                and not isPaused then
                startCombo()
            end
        end)
    end
end)

-- ====================== ВОТЧДОГ ======================
task.spawn(function()
    task.wait(math.random(5, 15))
    while true do
        task.wait(30)
        if isPaused then continue end

        local lastUpdate = readLastUpdateTime()
        local wdIdleLimit = 180 + (ACCOUNT_ID - 1) * 30
        if lastUpdate and (serverNow() - lastUpdate) > wdIdleLimit then
            local t = findAccountWith39()
            writeQueue(t)
            addLog("WD: Q dead → reset to " .. tostring(t))
        end

        if comboLock and comboLockTime > 0 and (tick() - comboLockTime) > 300 then
            addLog("WD: lock stuck")
            resetAllStates("WD lock")
            task.spawn(function()
                local cur = readQueueFresh()
                if cur == ACCOUNT_ID then writeQueue(findAccountWith39()) end
                updateGUI()
            end)
        end

        local maxCycle = CYCLE_DELAY + (CYCLE_COUNT * COCONUT_INTERVAL) * 2
        if cycleActive and cycleStartTime > 0 and (tick() - cycleStartTime) > maxCycle then
            addLog("WD: cycle stuck")
            cycleActive    = false
            ourCycleActive = false
            cycleStartTime = 0
            updateGUI()
        end

        if skipping and skippingTime > 0 and (tick() - skippingTime) > 30 then
            addLog("WD: skip stuck")
            skipping, skippingTime = false, 0
            updateGUI()
        end

        local char = LP.Character
        if not char or not char:FindFirstChild("Humanoid")
            or char.Humanoid.Health <= 0 then
            addLog("WD: char dead")
            resetAllStates("WD dead")
        end
        updateGUI()
    end
end)

-- ====================== ДЕТЕКТОР ЦЕПОЧКИ ======================
task.spawn(function()
    while not canThrow do task.wait(1) end
    task.wait(15)
    while true do
        task.wait(10)
        if not canThrow or isPaused then continue end

        local fbLast = readLastThrowTime()
        if fbLast and fbLast > 0 then
            lastThrowTime = math.max(lastThrowTime, fbLast)
        end

        local since = serverNow() - lastThrowTime

        if since > CHAIN_TIMEOUT
            and not comboLock and not comboStarting
            and not skipping
            and not chainWatchActive and not isPaused
            and cachedQueue == ACCOUNT_ID and lastValue == 39
        then
            chainWatchActive = true
            updateGUI()
            addLog("Chain dead " .. since .. "s")

            task.spawn(function()
                if coconutPresent then
                    while coconutPresent do
                        task.wait(COCONUT_SCAN)
                        if isPaused or lastValue ~= 39 or cachedQueue ~= ACCOUNT_ID then
                            chainWatchActive = false
                            updateGUI()
                            return
                        end
                    end
                end
                chainWatchActive = false
                if canThrow and not comboLock
                    and cachedQueue == ACCOUNT_ID and lastValue == 39 and not isPaused
                    and not queueClaimBlocked
                then
                    coconutSeenWhileMyQueue = false
                    addLog("Chain recover → combo")
                    startCombo()
                else
                    addLog("Chain: abort")
                    updateGUI()
                end
            end)
        end
    end
end)

-- ====================== GC ======================
task.spawn(function()
    while true do
        task.wait(600)
        local b = gcinfo()
        collectgarbage("collect")
        addLog(string.format("GC: -%dKB", b - gcinfo()))
    end
end)

-- ====================== КНОПКИ ======================
btnReset.MouseButton1Click:Connect(function()
    resetAllStates("manual")
    queueClaimBlocked = false
    local t = (lastValue == 39 and ACCOUNT_ID) or findAccountWith39()
    writeQueue(t)
    addLog("Reset Q=" .. tostring(t))
    updateGUI()
end)

btnForce.MouseButton1Click:Connect(function()
    queueClaimBlocked = false
    writeQueue(ACCOUNT_ID)
    addLog("Force Q=" .. ACCOUNT_ID)
    updateGUI()
end)

btnReplaceBag.MouseButton1Click:Connect(function()
    task.spawn(function()
        lastEquipTime = 0
        if isAccessoryEquipped("Coconut Canister") then
            equipPorcelain()
            addLog("Bag → Porcelain")
        else
            equipCanister()
            addLog("Bag → Canister")
        end
        updateGUI()
    end)
end)

-- ====================== СТАРТ ======================
readQueue()
updateGUI()
addLog("Init #" .. ACCOUNT_ID)
