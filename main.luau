local Players = game:GetService("Players")
local UIS = game:GetService("UserInputService")
local TS = game:GetService("TweenService")
local Debris = game:GetService("Debris")

local player = Players.LocalPlayer
local character = player.Character or player.CharacterAdded:Wait()
local humanoid = character:WaitForChild("Humanoid")
local root = character:WaitForChild("HumanoidRootPart")
local cc = workspace.CurrentCamera

local gui = player:WaitForChild("PlayerGui"):WaitForChild("ScreenGui")
local dashLabel = gui:WaitForChild("dashLabel")
local jumpLabel = gui:WaitForChild("jumpLabel")

local DASH_SPEED = 50
local DASH_TIME = 0.2
local DASH_COOLDOWN = 1
local DASH_FOV_TIME = 0.2

local JUMP_POWER = 60

local canDash = true

local function setup(char)
	character = char
	humanoid = char:WaitForChild("Humanoid")
	root = char:WaitForChild("HumanoidRootPart")
end

player.CharacterAdded:Connect(setup)

UIS.InputBegan:Connect(function(input, gpe)
	if gpe then return end

	if input.KeyCode == Enum.KeyCode.Space then
		humanoid:ChangeState(Enum.HumanoidStateType.Jumping)

		root.AssemblyLinearVelocity = Vector3.new(
			root.AssemblyLinearVelocity.X,
			JUMP_POWER,
			root.AssemblyLinearVelocity.Z
		)
	end
end)

local function dash()
	if not canDash then return end
	canDash = false

	local direction = humanoid.MoveDirection
	if direction.Magnitude == 0 then
		direction = root.CFrame.LookVector
	end

	script.Dash:Play()

	TS:Create(cc, TweenInfo.new(DASH_FOV_TIME), {FieldOfView = 100}):Play()
	task.delay(DASH_FOV_TIME, function()
		TS:Create(cc, TweenInfo.new(DASH_FOV_TIME), {FieldOfView = 70}):Play()
	end)

	local bodyVelocity = Instance.new("BodyVelocity")
	bodyVelocity.MaxForce = Vector3.new(1, 0, 1) * 100000
	bodyVelocity.Velocity = direction.Unit * DASH_SPEED
	bodyVelocity.Parent = root

	Debris:AddItem(bodyVelocity, DASH_TIME)

	task.spawn(function()
		for i = DASH_COOLDOWN, 0, -0.1 do
			dashLabel.Text = "Dash: " .. string.format("%.1f", i)
			task.wait(0.1)
		end
		dashLabel.Text = "Dash: READY"
	end)

	task.delay(DASH_COOLDOWN, function()
		canDash = true
	end)
end

UIS.InputBegan:Connect(function(input, gpe)
	if gpe then return end

	if input.KeyCode == Enum.KeyCode.Q then
		dash()
	end
end)
