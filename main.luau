local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")

local player = Players.LocalPlayer or Players.PlayerAdded:Wait()
local char = player.Character or player.CharacterAdded:Wait()
if not player then warn("LocalPlayer missing") return end

local Camera = Workspace.CurrentCamera

local Hoverboard = workspace:WaitForChild("Hoverboard")

local config = {
	HoverHeight = 4,
	HoverForce = 140,
	HoverDamping = 16,
	MoveForce = 110,
	MaxSpeed = 70,
	TurnSpeed = 10,
	LinearDrag = 3,
	TiltAmount = 0.2,
	RaycastLength = 14,
	AttachmentOffset = 3.2,
	Responsiveness = 35,
	MaxTorque = 1000000,
	SamplePadding = 0.7,
	CameraOffset = Vector3.new(3, 2.5, 8),
	CameraLerp = 0.18,
}

local controller = {}
controller.__index = controller

function controller.new(plr: Player, board: Model)
	-- makes the hoverboard controller
	if not plr then warn("Player missing") return end
	if not board then warn("Hoverboard missing") return end
	if not board.PrimaryPart then warn("Hoverboard PrimaryPart missing") return end

	local self = setmetatable({}, controller)

	self.Player = plr
	self.Board = board
	self.Root = board.PrimaryPart
	self.Character = nil
	self.Humanoid = nil
	self.HRP = nil

	self.Attachment = nil
	self.VectorForce = nil
	self.AlignOrientation = nil
	self.Weld = nil

	self.Connection = nil
	self.InputConnection = nil
	self.InputEndConnection = nil

	self.MoveVector = Vector3.zero
	self.MoveX = 0
	self.MoveZ = 0
	self.Enabled = false
	self.Mass = 0

	self.Original = {
		AutoRotate = true,
		PlatformStand = false
	}

	self.Filter = RaycastParams.new()
	self.Filter.FilterType = Enum.RaycastFilterType.Exclude
	self.Filter.IgnoreWater = true

	return self
end

function controller:GetCharacter()
	-- gets the character parts we need
	local char = self.Player.Character
	if not char then warn("Character missing") return end

	local hum = char:FindFirstChildOfClass("Humanoid")
	if not hum then warn("Humanoid missing") return end

	local hrp = char:FindFirstChild("HumanoidRootPart")
	if not hrp then warn("HumanoidRootPart missing") return end

	self.Character = char
	self.Humanoid = hum
	self.HRP = hrp

	return char, hum, hrp
end

function controller:CreateInstances()
	-- creates the force stuff on the board
	local root = self.Root
	if not root then warn("Board root missing") return end

	local attachment = root:FindFirstChild("HoverAttachment")
	if not attachment then
		attachment = Instance.new("Attachment")
		attachment.Name = "HoverAttachment"
		attachment.Parent = root
	end

	local vectorForce = root:FindFirstChild("HoverVectorForce")
	if not vectorForce then
		vectorForce = Instance.new("VectorForce")
		vectorForce.Name = "HoverVectorForce"
		vectorForce.Attachment0 = attachment
		vectorForce.RelativeTo = Enum.ActuatorRelativeTo.World
		vectorForce.ApplyAtCenterOfMass = true
		vectorForce.Force = Vector3.zero
		vectorForce.Parent = root
	end

	local align = root:FindFirstChild("HoverAlignOrientation")
	if not align then
		align = Instance.new("AlignOrientation")
		align.Name = "HoverAlignOrientation"
		align.Attachment0 = attachment
		align.Mode = Enum.OrientationAlignmentMode.OneAttachment
		align.RigidityEnabled = false
		align.MaxTorque = config.MaxTorque
		align.Responsiveness = config.Responsiveness
		align.Parent = root
	end

	self.Attachment = attachment
	self.VectorForce = vectorForce
	self.AlignOrientation = align
	self.Mass = root.AssemblyMass
	if not self.Mass or self.Mass <= 0 then warn("Board mass missing") return end
end

function controller:BindInputs()
	-- handles wasd input
	if self.InputConnection then
		self.InputConnection:Disconnect()
		self.InputConnection = nil
	end

	if self.InputEndConnection then
		self.InputEndConnection:Disconnect()
		self.InputEndConnection = nil
	end

	self.InputConnection = UserInputService.InputBegan:Connect(function(input, gp)
		if gp then return end

		if input.KeyCode == Enum.KeyCode.W then
			self.MoveZ = 1
		elseif input.KeyCode == Enum.KeyCode.S then
			self.MoveZ = -1
		elseif input.KeyCode == Enum.KeyCode.A then
			self.MoveX = -1
		elseif input.KeyCode == Enum.KeyCode.D then
			self.MoveX = 1
		end
	end)

	self.InputEndConnection = UserInputService.InputEnded:Connect(function(input, gp)
		if gp then return end

		if input.KeyCode == Enum.KeyCode.W and self.MoveZ > 0 then
			self.MoveZ = 0
		elseif input.KeyCode == Enum.KeyCode.S and self.MoveZ < 0 then
			self.MoveZ = 0
		elseif input.KeyCode == Enum.KeyCode.A and self.MoveX < 0 then
			self.MoveX = 0
		elseif input.KeyCode == Enum.KeyCode.D and self.MoveX > 0 then
			self.MoveX = 0
		end
	end)
end

function controller:Flatten(vec: Vector3)
	-- removes the y from a vector
	local flat = Vector3.new(vec.X, 0, vec.Z)
	if flat.Magnitude <= 0 then
		return Vector3.zero
	end
	return flat.Unit
end

function controller:GetMoveVector()
	-- gets movement direction from camera
	local cam = Workspace.CurrentCamera
	if not cam then warn("CurrentCamera missing") return Vector3.zero end

	local look = self:Flatten(cam.CFrame.LookVector)
	local right = self:Flatten(cam.CFrame.RightVector)

	local move = (right * self.MoveX) + (look * self.MoveZ)
	if move.Magnitude > 1 then
		move = move.Unit
	end

	return move
end

function controller:GetBoardSize()
	-- gets the board area for raycasts
	local size = self.Root.Size
	local x = math.max(1, size.X * config.SamplePadding)
	local z = math.max(1, size.Z * config.SamplePadding)

	return x * 0.5, z * 0.5
end

function controller:GetSamplePoints()
	-- gets the 4 raycast points on the board
	local root = self.Root
	if not root then warn("Board root missing") return {} end

	local halfX, halfZ = self:GetBoardSize()

	local localPoints = {
		Vector3.new(-halfX, 0, -halfZ),
		Vector3.new(halfX, 0, -halfZ),
		Vector3.new(-halfX, 0, halfZ),
		Vector3.new(halfX, 0, halfZ)
	}

	local worldPoints = {}

	for _, point in ipairs(localPoints) do
		table.insert(worldPoints, root.CFrame:PointToWorldSpace(point))
	end

	return worldPoints
end

function controller:BuildFilter()
	-- updates what the raycast ignores
	local list = {self.Board}

	if self.Character then
		table.insert(list, self.Character)
	end

	self.Filter.FilterDescendantsInstances = list
end

function controller:CastDown(origin: Vector3)
	-- raycasts straight down
	local direction = Vector3.new(0, -config.RaycastLength, 0)
	return Workspace:Raycast(origin, direction, self.Filter)
end

function controller:GetAverageNormal(points)
	-- gets average ground normal from all hits
	local total = Vector3.zero
	local hits = 0

	for _, point in ipairs(points) do
		local result = self:CastDown(point)
		if result then
			total += result.Normal
			hits += 1
		end
	end

	if hits <= 0 then
		return Vector3.yAxis
	end

	return total.Unit
end

function controller:GetHoverForce(points)
	-- handles the hover lift force
	local root = self.Root
	if not root then warn("Board root missing") return Vector3.zero end

	local totalLift = 0
	local hits = 0

	for _, point in ipairs(points) do
		local result = self:CastDown(point)
		if result then
			local dist = (point - result.Position).Magnitude
			local errorAmount = config.HoverHeight - dist
			local lift = (errorAmount * config.HoverForce) - (root.AssemblyLinearVelocity.Y * config.HoverDamping)
			if lift > 0 then
				totalLift += lift
			end
			hits += 1
		end
	end

	if hits <= 0 then
		return Vector3.zero
	end

	local gravityForce = Workspace.Gravity * self.Mass
	local hoverForce = gravityForce + (totalLift * self.Mass)

	return Vector3.new(0, hoverForce, 0)
end

function controller:GetMoveForce(moveDir: Vector3)
	-- handles movement force and drag
	local root = self.Root
	if not root then warn("Board root missing") return Vector3.zero end

	local flatVelocity = Vector3.new(root.AssemblyLinearVelocity.X, 0, root.AssemblyLinearVelocity.Z)
	local desiredVelocity = moveDir * config.MaxSpeed
	local delta = desiredVelocity - flatVelocity

	local accel = delta * config.MoveForce
	local drag = -flatVelocity * config.LinearDrag

	return (accel + drag) * self.Mass
end

function controller:GetTargetCFrame(normal: Vector3, moveDir: Vector3)
	-- gets the board tilt and facing
	local root = self.Root
	if not root then warn("Board root missing") return CFrame.identity end

	local velocity = Vector3.new(root.AssemblyLinearVelocity.X, 0, root.AssemblyLinearVelocity.Z)

	local forward = moveDir
	if velocity.Magnitude > 1 then
		forward = velocity.Unit
	elseif forward.Magnitude <= 0.05 then
		forward = self:Flatten(root.CFrame.LookVector)
	end

	if forward.Magnitude <= 0.05 then
		forward = Vector3.zAxis
	end

	local base = CFrame.lookAt(root.Position, root.Position + forward, normal)
	local localVelocity = base:VectorToObjectSpace(velocity)

	local pitch = 0
	local roll = 0

	if velocity.Magnitude > 1 then
		pitch = -math.clamp(localVelocity.Z / config.MaxSpeed, -1, 1) * config.TiltAmount
		roll = math.clamp(localVelocity.X / config.MaxSpeed, -1, 1) * config.TiltAmount
	end

	return base * CFrame.Angles(-pitch, 0, roll)
end

function controller:AttachCharacter()
	-- welds the player onto the board
	local char, hum, hrp = self:GetCharacter()
	if not char or not hum or not hrp then warn("Character setup failed") return end

	self.Original.AutoRotate = hum.AutoRotate
	self.Original.PlatformStand = hum.PlatformStand

	hum.AutoRotate = false
	hum.PlatformStand = true

	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.AssemblyAngularVelocity = Vector3.zero
	hrp.CFrame = self.Root.CFrame + self.Root.CFrame.UpVector * config.AttachmentOffset

	local weld = hrp:FindFirstChild("HoverboardWeld")
	if weld then
		weld:Destroy()
	end

	weld = Instance.new("WeldConstraint")
	weld.Name = "HoverboardWeld"
	weld.Part0 = hrp
	weld.Part1 = self.Root
	weld.Parent = hrp

	self.Weld = weld
end

function controller:DetachCharacter()
	-- removes the weld and resets humanoid stuff
	if self.Humanoid then
		self.Humanoid.AutoRotate = self.Original.AutoRotate
		self.Humanoid.PlatformStand = self.Original.PlatformStand
	end

	if self.Weld then
		self.Weld:Destroy()
		self.Weld = nil
	end
end

function controller:Step()
	-- runs the hoverboard every frame
	local root = self.Root
	if not root then warn("Board root missing") return end
	if not self.VectorForce then warn("VectorForce missing") return end
	if not self.AlignOrientation then warn("AlignOrientation missing") return end

	self:BuildFilter()

	local points = self:GetSamplePoints()
	if #points <= 0 then warn("Sample points missing") return end

	local moveDir = self:GetMoveVector()
	local normal = self:GetAverageNormal(points)

	local hoverForce = self:GetHoverForce(points)
	local moveForce = self:GetMoveForce(moveDir)

	self.VectorForce.Force = hoverForce + moveForce
	self.AlignOrientation.CFrame = self:GetTargetCFrame(normal, moveDir)
end

function controller:Start()
	-- starts the whole controller
	if self.Enabled then warn("Controller already running") return end
	if not self.Board then warn("Hoverboard missing") return end
	if not self.Root then warn("Board root missing") return end

	self:CreateInstances()
	if not self.Attachment or not self.VectorForce or not self.AlignOrientation then warn("Mover setup failed") return end

	self:AttachCharacter()
	if not self.Weld then warn("Character weld missing") return end

	self:BindInputs()

	self.Enabled = true

	self.Connection = RunService.Heartbeat:Connect(function()
		if not self.Enabled then return end

		if not self.Player.Character then warn("Character missing") self:Stop() return end
		if not self.Board.Parent then warn("Hoverboard removed") self:Stop() return end

		self:Step()
	end)
end

function controller:Stop()
	-- stops the controller and cleans up
	if not self.Enabled then warn("Controller not running") return end

	self.Enabled = false

	if self.Connection then
		self.Connection:Disconnect()
		self.Connection = nil
	end

	if self.InputConnection then
		self.InputConnection:Disconnect()
		self.InputConnection = nil
	end

	if self.InputEndConnection then
		self.InputEndConnection:Disconnect()
		self.InputEndConnection = nil
	end

	if self.VectorForce then
		self.VectorForce.Force = Vector3.zero
	end

	self:DetachCharacter()
end

if not Hoverboard then warn("Hoverboard variable missing") return end
if not Hoverboard:IsA("Model") then warn("Hoverboard is not a Model") return end
if not Hoverboard.PrimaryPart then warn("Hoverboard PrimaryPart missing") return end

local hover = controller.new(player, Hoverboard)
if not hover then warn("Hover controller missing") return end

hover:Start()
