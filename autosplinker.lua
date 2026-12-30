-- Sprinkler на FP18-10-13: один раз при запуске (с ожиданием загрузки)

if not game:IsLoaded() then
	game.Loaded:Wait()
end

local Players           = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace         = game:GetService("Workspace")
local RunService        = game:GetService("RunService")

local LocalPlayer = Players.LocalPlayer or Players.PlayerAdded:Wait()
local Camera      = Workspace.CurrentCamera
while not Camera do
	RunService.Heartbeat:Wait()
	Camera = Workspace.CurrentCamera
end

local char    = LocalPlayer.Character or LocalPlayer.CharacterAdded:Wait()
local hrp     = char:WaitForChild("HumanoidRootPart")
local hum     = char:WaitForChild("Humanoid")
local flowers = Workspace:WaitForChild("Flowers")
local flower  = flowers:WaitForChild("FP18-10-13")
local events  = ReplicatedStorage:WaitForChild("Events")
local PAC     = events:WaitForChild("PlayerActivesCommand")

local savedCF = hrp.CFrame
local camType = Camera.CameraType
local camCF   = Camera.CFrame

local ok, err = pcall(function()
	Camera.CameraType = Enum.CameraType.Scriptable
	Camera.CFrame = camCF
	hum.AutoRotate = false

	local target = CFrame.new(flower.Position + Vector3.new(0, 3, 0))

	local t = tick()
	while tick() - t < 0.3 do
		hrp.CFrame = target
		hrp.AssemblyLinearVelocity = Vector3.zero
		RunService.Heartbeat:Wait()
	end

	PAC:FireServer({ Name = "Sprinkler Builder" })

	for _ = 1, 3 do
		hrp.CFrame = target
		hrp.AssemblyLinearVelocity = Vector3.zero
		RunService.Heartbeat:Wait()
	end

	hrp.CFrame = savedCF
	hrp.AssemblyLinearVelocity = Vector3.zero
	task.wait(0.05)
	hrp.CFrame = savedCF
	hrp.AssemblyLinearVelocity = Vector3.zero
end)

if hrp and hrp.Parent then
	hrp.CFrame = savedCF
	hrp.AssemblyLinearVelocity = Vector3.zero
end
if hum and hum.Parent then
	hum.AutoRotate = true
	hum:ChangeState(Enum.HumanoidStateType.Running)
end
if Camera then
	Camera.CameraType = camType
end

if ok then
	print("✅ Sprinkler → FP18-10-13")
else
	warn("❌ Sprinkler error:", err)
end
