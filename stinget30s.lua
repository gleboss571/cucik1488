-- Auto Stinger (каждые 30с, вкл/выкл по бинду Z)
-- Полная выгрузка: getgenv().__autoStingerStop()

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")
local PlayerActivesCommand = ReplicatedStorage:WaitForChild("Events"):WaitForChild("PlayerActivesCommand")

if getgenv().__autoStingerStop then
	pcall(getgenv().__autoStingerStop)
end

local TOGGLE_KEY = Enum.KeyCode.Z
local INTERVAL   = 30

local enabled = false
local running = true
local nextUse = 0

local inputConn
inputConn = UserInputService.InputBegan:Connect(function(input, gp)
	if gp then return end
	if input.KeyCode == TOGGLE_KEY then
		enabled = not enabled
		if enabled then
			nextUse = 0 -- при включении сразу юзнёт Stinger
		end
		print(enabled and "[AutoStinger] ON" or "[AutoStinger] OFF")
	end
end)

local function stop()
	running = false
	enabled = false
	if inputConn then
		inputConn:Disconnect()
		inputConn = nil
	end
	getgenv().__autoStingerStop = nil
	print("[AutoStinger] STOPPED")
end

getgenv().__autoStingerStop = stop

task.spawn(function()
	while running do
		if enabled and os.clock() >= nextUse then
			local ok, err = pcall(function()
				PlayerActivesCommand:FireServer({
					["Name"] = "Stinger",
				})
			end)
			if ok then
				print("[AutoStinger] used Stinger")
			else
				warn("[AutoStinger] error:", err)
			end
			nextUse = os.clock() + INTERVAL
		end
		task.wait(0.25)
	end
end)

print("[AutoStinger] ready | Z = toggle | interval=" .. INTERVAL .. "s")
