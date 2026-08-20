--!strict

--Connected Discord-GitHub

-- Local R15 ragdoll controller
-- Supports both Motor6D rigs and rigs using AnimationConstraint
-- Runtime objects are rebuilt on respawn and cleaned through Janitor

local ContextActionService = game:GetService("ContextActionService")
local HapticService = game:GetService("HapticService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local Janitor = require(ReplicatedStorage:WaitForChild("Janitor"))
local Promise = require(ReplicatedStorage.Janitor:WaitForChild("Promise"))

-- Input / setup settings
local LOCAL_PLAYER = Players.LocalPlayer
local RUNTIME_FOLDER_NAME = "LocalR15RagdollRuntime"
local RAGDOLL_ATTRIBUTE = "ClientRagdolled"
local TOGGLE_KEY = Enum.KeyCode.F
local TOGGLE_GAMEPAD_KEY = Enum.KeyCode.ButtonX
local TOGGLE_ACTION_NAME = "ToggleLocalR15Ragdoll"
local TOGGLE_ACTION_PRIORITY = 3000
local TOUCH_BUTTON_POSITION = UDim2.fromScale(0.82, 0.72)
local HAPTIC_DURATION = 0.08
local SETUP_TIMEOUT = 12
local PHYSICS_PULSE_INTERVAL = 0.2

-- Wait for the full body before building joints
-- R15 parts do not always arrive in the same frame.
local REQUIRED_R15_PARTS = {
	"HumanoidRootPart",
	"Head",
	"UpperTorso",
	"LowerTorso",
	"LeftUpperArm",
	"LeftLowerArm",
	"LeftHand",
	"RightUpperArm",
	"RightLowerArm",
	"RightHand",
	"LeftUpperLeg",
	"LeftLowerLeg",
	"LeftFoot",
	"RightUpperLeg",
	"RightLowerLeg",
	"RightFoot",
}

-- Joint limits are kept per joint because one set of angles looks bad on elbows/knees
-- Mostly visual tuning. The limits stop elbows and knees from folding backwards.
local JOINT_LIMITS: {[string]: {upper: number, twistLower: number, twistUpper: number, friction: number, radius: number}} = {
	Neck = { upper = 35, twistLower = -35, twistUpper = 35, friction = 70, radius = 0.08 },
	Waist = { upper = 35, twistLower = -25, twistUpper = 25, friction = 85, radius = 0.1 },
	Root = { upper = 25, twistLower = -15, twistUpper = 15, friction = 100, radius = 0.12 },
	LeftShoulder = { upper = 90, twistLower = -65, twistUpper = 65, friction = 45, radius = 0.08 },
	RightShoulder = { upper = 90, twistLower = -65, twistUpper = 65, friction = 45, radius = 0.08 },
	LeftElbow = { upper = 20, twistLower = -5, twistUpper = 135, friction = 35, radius = 0.06 },
	RightElbow = { upper = 20, twistLower = -135, twistUpper = 5, friction = 35, radius = 0.06 },
	LeftWrist = { upper = 35, twistLower = -30, twistUpper = 30, friction = 20, radius = 0.05 },
	RightWrist = { upper = 35, twistLower = -30, twistUpper = 30, friction = 20, radius = 0.05 },
	LeftHip = { upper = 70, twistLower = -45, twistUpper = 45, friction = 55, radius = 0.09 },
	RightHip = { upper = 70, twistLower = -45, twistUpper = 45, friction = 55, radius = 0.09 },
	LeftKnee = { upper = 18, twistLower = -5, twistUpper = 125, friction = 45, radius = 0.07 },
	RightKnee = { upper = 18, twistLower = -125, twistUpper = 5, friction = 45, radius = 0.07 },
	LeftAnkle = { upper = 35, twistLower = -25, twistUpper = 25, friction = 30, radius = 0.06 },
	RightAnkle = { upper = 35, twistLower = -25, twistUpper = 25, friction = 30, radius = 0.06 },
}

-- Extra hand/foot colliders help small limbs stay above the floor
-- minSize is there for small avatar packages
local END_COLLIDER_SPECS: {[string]: {name: string, scale: Vector3, minSize: Vector3, offset: CFrame}} = {
	LeftHand = { name = "LeftHandEndCollider", scale = Vector3.new(1.15, 1.15, 1.15), minSize = Vector3.new(0.55, 0.55, 0.55), offset = CFrame.new(0, -0.05, 0) },
	RightHand = { name = "RightHandEndCollider", scale = Vector3.new(1.15, 1.15, 1.15), minSize = Vector3.new(0.55, 0.55, 0.55), offset = CFrame.new(0, -0.05, 0) },
	LeftFoot = { name = "LeftFootEndCollider", scale = Vector3.new(1.1, 1, 1.25), minSize = Vector3.new(0.75, 0.45, 0.95), offset = CFrame.new(0, -0.08, -0.08) },
	RightFoot = { name = "RightFootEndCollider", scale = Vector3.new(1.1, 1, 1.25), minSize = Vector3.new(0.75, 0.45, 0.95), offset = CFrame.new(0, -0.08, -0.08) },
}

-- Store the old Enabled state so it can be restored after ragdoll
type DriverRecord = {
	name: string,
	instance: Instance,
	kind: "Motor6D" | "AnimationConstraint",
	originalEnabled: boolean,
}

-- Everything tied to one character lives in this controller
type Controller = {
	character: Model,
	humanoid: Humanoid,
	rootPart: BasePart,
	janitor: any,
	runtimeJanitor: any,
	runtimeFolder: Folder,
	drivers: {DriverRecord},
	sockets: {BallSocketConstraint},
	colliders: {BasePart},
	attachments: {Attachment},
	ragdolled: boolean,
	lastPhysicsPulse: number,
}

local RagdollController = {}
RagdollController.__index = RagdollController

-- rootJanitor lives for the script, characterJanitor is reset every respawn
local activeController: Controller? = nil

local rootJanitor = Janitor.new()
local characterJanitor = Janitor.new()

-- Fallback is mainly for custom rigs using one of the supported joint names
local function getJointLimits(jointName: string)
	return JOINT_LIMITS[jointName] or { upper = 45, twistLower = -45, twistUpper = 45, friction = 40, radius = 0.06 }
end

-- Do not touch unrelated Motor6Ds from tools/accessories
local function isSupportedJointName(jointName: string): boolean
	return jointName == "Root" or JOINT_LIMITS[jointName] ~= nil
end

local function maxVector3(left: Vector3, right: Vector3): Vector3
	return Vector3.new(math.max(left.X, right.X), math.max(left.Y, right.Y), math.max(left.Z, right.Z))
end

-- Scale with the limb, but never let the collider get too small
local function scaledColliderSize(sourceSize: Vector3, scale: Vector3, minimum: Vector3): Vector3
	return maxVector3(Vector3.new(sourceSize.X * scale.X, sourceSize.Y * scale.Y, sourceSize.Z * scale.Z), minimum)
end

local function getBasePart(character: Model, partName: string): BasePart?
	local object = character:FindFirstChild(partName)
	if object and object:IsA("BasePart") then
		return object
	end
	return nil
end

-- Missing one limb can leave the constraint chain half-built
local function allRequiredPartsReady(character: Model): boolean
	for _, partName in REQUIRED_R15_PARTS do
		if not getBasePart(character, partName) then
			return false
		end
	end
	return true
end

-- This setup is R15-only
local function getHumanoid(character: Model): Humanoid?
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if humanoid and humanoid.RigType == Enum.HumanoidRigType.R15 then
		return humanoid
	end
	return nil
end

local function getRootPart(character: Model): BasePart?
	return getBasePart(character, "HumanoidRootPart")
end

-- pcall also keeps custom avatar setups from breaking the whole controller
-- AnimationConstraint is newer than Motor6D, so read its attachments defensively.
local function safeGetAnimationAttachment(animationConstraint: Instance, propertyName: string): Attachment?
	local ok, value = pcall(function()
		return (animationConstraint :: any)[propertyName]
	end)
	if ok and typeof(value) == "Instance" and value:IsA("Attachment") then
		return value
	end
	return nil
end

-- Only body joints with both connected parts are useful here
local function isRagdollMotor(object: Instance): boolean
	if not object:IsA("Motor6D") then
		return false
	end
	return object.Part0 ~= nil and object.Part1 ~= nil and isSupportedJointName(object.Name)
end

-- Same filtering as Motor6D, plus both attachments must exist
local function isRagdollAnimationConstraint(object: Instance): boolean
	if object.ClassName ~= "AnimationConstraint" then
		return false
	end
	if not isSupportedJointName(object.Name) then
		return false
	end
	return safeGetAnimationAttachment(object, "Attachment0") ~= nil and safeGetAnimationAttachment(object, "Attachment1") ~= nil
end

-- Sort these so setup order stays predictable while debugging
local function collectMotorDrivers(character: Model): {Motor6D}
	local motors = {}
	for _, object in character:GetDescendants() do
		if isRagdollMotor(object) then
			table.insert(motors, object :: Motor6D)
		end
	end
	table.sort(motors, function(left, right)
		return left.Name < right.Name
	end)
	return motors
end

-- Keep the AnimationConstraint path ordered for the same reason
local function collectAnimationDrivers(character: Model): {Instance}
	local drivers = {}
	for _, object in character:GetDescendants() do
		if isRagdollAnimationConstraint(object) then
			table.insert(drivers, object)
		end
	end
	table.sort(drivers, function(left, right)
		return left.Name < right.Name
	end)
	return drivers
end

-- Parts may exist before the joints finish loading
local function hasAnyRigDriver(character: Model): boolean
	return #collectMotorDrivers(character) > 0 or #collectAnimationDrivers(character) > 0
end

-- All socket tuning goes through here so reused and new sockets match
local function applySocketLimits(socket: BallSocketConstraint, jointName: string)
	local limits = getJointLimits(jointName)
	socket.LimitsEnabled = true
	socket.UpperAngle = limits.upper
	socket.TwistLimitsEnabled = true
	socket.TwistLowerAngle = limits.twistLower
	socket.TwistUpperAngle = limits.twistUpper
	socket.MaxFrictionTorque = limits.friction
	socket.Radius = limits.radius
	socket.Restitution = 0
end

-- Matching the attachments is safer than matching the socket name alone
local function socketUsesAttachments(socket: Instance, attachment0: Attachment, attachment1: Attachment): boolean
	return socket:IsA("BallSocketConstraint") and socket.Attachment0 == attachment0 and socket.Attachment1 == attachment1
end

-- Most rigs keep the socket close to one of its attachments
local function findSocketNearAttachment(parent: Instance?, socketName: string, attachment0: Attachment, attachment1: Attachment): BallSocketConstraint?
	if not parent then
		return nil
	end
	local direct = parent:FindFirstChild(socketName)
	if direct and socketUsesAttachments(direct, attachment0, attachment1) then
		return direct :: BallSocketConstraint
	end
	for _, child in parent:GetChildren() do
		if socketUsesAttachments(child, attachment0, attachment1) then
			return child :: BallSocketConstraint
		end
	end
	return nil
end

-- Only scan the whole character if the nearby lookup failed
-- Usually the socket sits next to an attachment. This is the slower fallback for custom rigs.
local function findSocketInCharacter(
	character: Model,
	socketName: string,
	attachment0: Attachment,
	attachment1: Attachment
): BallSocketConstraint?
	for _, object in character:GetDescendants() do
		if object.Name ~= socketName then
			continue
		end
		if socketUsesAttachments(object, attachment0, attachment1) then
			return object :: BallSocketConstraint
		end
	end
	return nil
end

-- Reuse a matching socket if the avatar already has one
local function findExistingAnimationSocket(character: Model, driver: Instance): BallSocketConstraint?
	local attachment0 = safeGetAnimationAttachment(driver, "Attachment0")
	local attachment1 = safeGetAnimationAttachment(driver, "Attachment1")
	if not attachment0 or not attachment1 then
		return nil
	end
	local socketName = driver.Name .. "BallSocket"
	local nearAttachment1 = findSocketNearAttachment(attachment1.Parent, socketName, attachment0, attachment1)
	if nearAttachment1 then
		return nearAttachment1
	end
	local nearAttachment0 = findSocketNearAttachment(attachment0.Parent, socketName, attachment0, attachment1)
	if nearAttachment0 then
		return nearAttachment0
	end
	return findSocketInCharacter(character, socketName, attachment0, attachment1)
end

-- C0/C1 become the attachment frames used by the BallSocket
-- Motor6D is not a physical joint. These attachments copy its pivot so the socket can take over.
local function createMotorSocket(controller: Controller, motor: Motor6D): BallSocketConstraint
	local attachment0 = Instance.new("Attachment")
	attachment0.Name = motor.Name .. "LocalRagdollAttachment0"
	attachment0.CFrame = motor.C0
	attachment0.Parent = motor.Part0
	controller.runtimeJanitor:Add(attachment0, "Destroy")
	table.insert(controller.attachments, attachment0)

	local attachment1 = Instance.new("Attachment")
	attachment1.Name = motor.Name .. "LocalRagdollAttachment1"
	attachment1.CFrame = motor.C1
	attachment1.Parent = motor.Part1
	controller.runtimeJanitor:Add(attachment1, "Destroy")
	table.insert(controller.attachments, attachment1)

	local socket = Instance.new("BallSocketConstraint")
	socket.Name = motor.Name .. "LocalRagdollSocket"
	socket.Attachment0 = attachment0
	socket.Attachment1 = attachment1
	socket.Enabled = false
	applySocketLimits(socket, motor.Name)
	socket.Parent = controller.runtimeFolder
	controller.runtimeJanitor:Add(socket, "Destroy")
	return socket
end

-- AnimationConstraint already gives us the attachments, so only make a socket if needed
-- Some avatars already have the right socket. Reusing it avoids two constraints fighting each other.
local function createAnimationSocket(controller: Controller, driver: Instance): BallSocketConstraint?
	local existing = findExistingAnimationSocket(controller.character, driver)
	if existing then
		applySocketLimits(existing, driver.Name)
		existing.Enabled = false
		return existing
	end
	local attachment0 = safeGetAnimationAttachment(driver, "Attachment0")
	local attachment1 = safeGetAnimationAttachment(driver, "Attachment1")
	if not attachment0 or not attachment1 then
		return nil
	end
	local socket = Instance.new("BallSocketConstraint")
	socket.Name = driver.Name .. "LocalRagdollSocket"
	socket.Attachment0 = attachment0
	socket.Attachment1 = attachment1
	socket.Enabled = false
	applySocketLimits(socket, driver.Name)
	socket.Parent = controller.runtimeFolder
	controller.runtimeJanitor:Add(socket, "Destroy")
	return socket
end

-- AnimationConstraint access can fail on odd rigs, so keep this guarded
local function setDriverEnabled(record: DriverRecord, enabled: boolean)
	local driver = record.instance
	if not driver.Parent then
		return
	end
	local ok = pcall(function()
		(driver :: any).Enabled = enabled
	end)
	if not ok then
		warn("Ragdoll driver could not be toggled:", driver:GetFullName())
	end
end

local function setPartRagdollCollision(part: BasePart, enabled: boolean)
	part.CanCollide = enabled
	part.CanTouch = enabled
	part.CanQuery = enabled
end

-- Original body parts stay non-collidable; helper colliders handle hands/feet
local function configureCharacterPart(part: BasePart)
	part.CanCollide = false
	part.CanTouch = true
	part.CanQuery = true
	part.Massless = false
end

-- Invisible welded collider used only while ragdolled
local function createEndCollider(controller: Controller, limb: BasePart, spec)
	local collider = Instance.new("Part")
	collider.Name = spec.name
	collider.Size = scaledColliderSize(limb.Size, spec.scale, spec.minSize)
	collider.CFrame = limb.CFrame * spec.offset
	collider.Transparency = 1
	collider.Anchored = false
	collider.Massless = true
	collider.CanCollide = false
	collider.CanTouch = false
	collider.CanQuery = false
	collider.CastShadow = false
	collider.CustomPhysicalProperties = PhysicalProperties.new(0.8, 0.85, 0, 1, 1)
	collider.Parent = controller.runtimeFolder

	local weld = Instance.new("WeldConstraint")
	weld.Name = spec.name .. "Weld"
	weld.Part0 = limb
	weld.Part1 = collider
	weld.Parent = collider

	controller.runtimeJanitor:Add(collider, "Destroy")
	table.insert(controller.colliders, collider)
end

-- Dampen both linear and spin velocity before standing the character back up
local function setCharacterAssemblyVelocity(character: Model, multiplier: number)
	for _, object in character:GetDescendants() do
		if object:IsA("BasePart") then
			object.AssemblyLinearVelocity *= multiplier
			object.AssemblyAngularVelocity *= multiplier
		end
	end
end

-- Keep yaw, remove ragdoll tilt and lift the root a little off the floor
local function alignRootUpright(rootPart: BasePart)
	local _, yaw = rootPart.CFrame:ToEulerAnglesYXZ()
	rootPart.CFrame = CFrame.new(rootPart.Position + Vector3.new(0, 1.5, 0)) * CFrame.Angles(0, yaw, 0)
end

-- Setup can be cancelled by a respawn and has a timeout for broken/incomplete rigs
-- Building before the rig finishes loading leaves missing limbs and joints.
local function waitForCharacterReady(character: Model)
	return Promise.new(function(resolve, reject, onCancel)
		local cancelled = false
		onCancel(function()
			cancelled = true
		end)
		local started = os.clock()
		while character.Parent and not cancelled do
			local humanoid = getHumanoid(character)
			local rootPart = getRootPart(character)
			if humanoid and rootPart and allRequiredPartsReady(character) and hasAnyRigDriver(character) then
				resolve(character, humanoid, rootPart)
				return
			end
			if os.clock() - started > SETUP_TIMEOUT then
				reject("Timed out while waiting for a complete local R15 character rig")
				return
			end
			task.wait()
		end
		if cancelled then
			reject("Character setup promise was cancelled")
		else
			reject("Character was removed before ragdoll setup completed")
		end
	end)
end

-- One controller per spawned character
function RagdollController.new(character: Model, humanoid: Humanoid, rootPart: BasePart): Controller
	local self = setmetatable({}, RagdollController) :: any
	self.character = character
	self.humanoid = humanoid
	self.rootPart = rootPart
	self.janitor = Janitor.new()
	self.runtimeJanitor = Janitor.new()
	self.runtimeFolder = Instance.new("Folder")
	self.runtimeFolder.Name = RUNTIME_FOLDER_NAME
	self.runtimeFolder.Parent = character
	self.drivers = {}
	self.sockets = {}
	self.colliders = {}
	self.attachments = {}
	self.ragdolled = false
	self.lastPhysicsPulse = 0
	self.janitor:Add(self.runtimeJanitor, "Destroy")
	self.janitor:Add(self.runtimeFolder, "Destroy")
	self.janitor:LinkToInstance(character)
	self:build()
	return self
end

-- Build everything once here; enable/disable only flips state later
function RagdollController:build()
	-- Keep joints intact on death so the ragdoll constraints can still use them
	-- Everything made here belongs to this character and gets removed on respawn.
	self.character:SetAttribute(RAGDOLL_ATTRIBUTE, false)
	self.humanoid.BreakJointsOnDeath = false
	self.humanoid.RequiresNeck = false

	for _, object in self.character:GetDescendants() do
		if object:IsA("BasePart") then
			configureCharacterPart(object)
		end
	end

	-- Both joint types are stored the same way after setup
	-- Old rigs use motors; newer ones may use AnimationConstraint. Both end up in the same driver list.
	for _, motor in collectMotorDrivers(self.character) do
		local socket = createMotorSocket(self, motor)
		table.insert(self.sockets, socket)
		table.insert(self.drivers, { name = motor.Name, instance = motor, kind = "Motor6D", originalEnabled = motor.Enabled })
	end

	for _, driver in collectAnimationDrivers(self.character) do
		local socket = createAnimationSocket(self, driver)
		if socket then
			table.insert(self.sockets, socket)
		end
		local ok, enabled = pcall(function()
			return (driver :: any).Enabled
		end)
		table.insert(self.drivers, { name = driver.Name, instance = driver, kind = "AnimationConstraint", originalEnabled = if ok then enabled else true })
	end

	-- These stay disabled until ragdoll is active
	-- Hands and feet are small enough to clip through the floor, so give them larger invisible hitboxes.
	for limbName, spec in END_COLLIDER_SPECS do
		local limb = getBasePart(self.character, limbName)
		if limb then
			createEndCollider(self, limb, spec)
		end
	end

	-- Death should ragdoll even if the player never pressed the toggle
	self.janitor:Add(self.humanoid.Died:Connect(function()
		self:enable()
	end), "Disconnect")

	-- Other local scripts can request ragdoll through the attribute too
	self.janitor:Add(self.character:GetAttributeChangedSignal(RAGDOLL_ATTRIBUTE):Connect(function()
		local requested = self.character:GetAttribute(RAGDOLL_ATTRIBUTE) == true
		if requested then
			self:enable()
		else
			self:disable()
		end
	end), "Disconnect")

	self.janitor:Add(RunService.Heartbeat:Connect(function()
		self:heartbeat()
	end), "Disconnect")
end

-- Roblox can push a living Humanoid out of Physics, so refresh it occasionally
function RagdollController:heartbeat()
	if not self.ragdolled then
		return
	end
	-- Roblox sometimes tries to return a living Humanoid to a controlled state.
	local now = os.clock()
	if now - self.lastPhysicsPulse < PHYSICS_PULSE_INTERVAL then
		return
	end
	self.lastPhysicsPulse = now
	if self.humanoid.Health > 0 then
		self.humanoid:ChangeState(Enum.HumanoidStateType.Physics)
	end
end

function RagdollController:setSocketsEnabled(enabled: boolean)
	for _, socket in self.sockets do
		if socket.Parent then
			socket.Enabled = enabled
		end
	end
end

-- Restore only drivers that were enabled before ragdoll
function RagdollController:setDriversEnabled(enabled: boolean)
	for _, record in self.drivers do
		setDriverEnabled(record, enabled and record.originalEnabled or false)
	end
end

function RagdollController:setEndCollidersEnabled(enabled: boolean)
	for _, collider in self.colliders do
		if collider.Parent then
			setPartRagdollCollision(collider, enabled)
		end
	end
end

-- Disable animation control and let the sockets drive the body
function RagdollController:enable()
	-- Animation drives the body normally; the sockets drive it in ragdoll mode.
	if self.ragdolled then
		return
	end
	self.ragdolled = true
	self.character:SetAttribute(RAGDOLL_ATTRIBUTE, true)
	self.humanoid.AutoRotate = false
	self.humanoid.PlatformStand = true
	self.humanoid:ChangeState(Enum.HumanoidStateType.Physics)
	self:setSocketsEnabled(true)
	self:setDriversEnabled(false)
	self:setEndCollidersEnabled(true)
end

-- Do not recover dead characters; for living ones, reduce momentum first
function RagdollController:disable()
	-- Kill most of the stored momentum first, otherwise standing up can launch the player.
	if not self.ragdolled then
		return
	end
	if self.humanoid.Health <= 0 then
		return
	end
	self.ragdolled = false
	self:setDriversEnabled(true)
	self:setSocketsEnabled(false)
	self:setEndCollidersEnabled(false)
	-- Prevent a fast ragdoll from launching the player when control comes back
	setCharacterAssemblyVelocity(self.character, 0.35)
	alignRootUpright(self.rootPart)
	self.humanoid.PlatformStand = false
	self.humanoid.AutoRotate = true
	self.humanoid:ChangeState(Enum.HumanoidStateType.GettingUp)
	self.character:SetAttribute(RAGDOLL_ATTRIBUTE, false)
end

function RagdollController:toggle()
	if self.ragdolled then
		self:disable()
	else
		self:enable()
	end
end

-- Restore control first, then let Janitor remove objects/connections
function RagdollController:destroy()
	self:disabledBeforeDestroy()
	self.janitor:Destroy()
end

-- Character may already be getting removed, so keep cleanup minimal here
function RagdollController:disabledBeforeDestroy()
	if self.humanoid and self.humanoid.Parent and self.humanoid.Health > 0 then
		self:setDriversEnabled(true)
		self:setSocketsEnabled(false)
		self:setEndCollidersEnabled(false)
		self.humanoid.PlatformStand = false
		self.humanoid.AutoRotate = true
	end
end

-- Cleanup also cancels an old setup Promise if a new character spawned first
-- Every respawn needs a fresh set of attachments and connections.
local function attachCharacter(character: Model)
	characterJanitor:Cleanup()
	activeController = nil
	local setupPromise = waitForCharacterReady(character):andThen(function(readyCharacter: Model, humanoid: Humanoid, rootPart: BasePart)
		if activeController then
			activeController:destroy()
		end
		activeController = RagdollController.new(readyCharacter, humanoid, rootPart)
		characterJanitor:Add(activeController, "destroy")
	end):catch(function(message)
		warn("Local R15 ragdoll setup failed:", message)
	end)
	characterJanitor:AddPromise(setupPromise)
end

-- Setup is async, so input can happen before a controller exists
local function toggleActiveController()
	if activeController then
		activeController:toggle()
	else
		warn("Ragdoll toggle was pressed before the local R15 controller finished setup")
	end
end

local function stopToggleHaptic()
	pcall(HapticService.SetMotor, HapticService, Enum.UserInputType.Gamepad1, Enum.VibrationMotor.Small, 0)
end

-- Haptics are optional and should never block the actual toggle
-- Unsupported controllers simply skip the pulse.
local function pulseToggleHaptic()
	local ok, supported = pcall(
		HapticService.IsVibrationSupported,
		HapticService,
		Enum.UserInputType.Gamepad1,
		Enum.VibrationMotor.Small
	)
	if not ok or not supported then
		return
	end
	pcall(HapticService.SetMotor, HapticService, Enum.UserInputType.Gamepad1, Enum.VibrationMotor.Small, 0.45)
	task.delay(HAPTIC_DURATION, stopToggleHaptic)
end

-- CAS calls this for Begin/Change/End; only toggle once on Begin
local function handleToggleAction(_actionName: string, inputState: Enum.UserInputState): Enum.ContextActionResult
	if inputState ~= Enum.UserInputState.Begin then
		return Enum.ContextActionResult.Sink
	end
	toggleActiveController()
	pulseToggleHaptic()
	return Enum.ContextActionResult.Sink
end

-- Unbind first so calling this again cannot stack duplicate actions
-- One action covers keyboard, gamepad and the touch button created by ContextActionService.
local function bindToggleAction()
	ContextActionService:UnbindAction(TOGGLE_ACTION_NAME)
	ContextActionService:BindActionAtPriority(
		TOGGLE_ACTION_NAME,
		handleToggleAction,
		true,
		TOGGLE_ACTION_PRIORITY,
		TOGGLE_KEY,
		TOGGLE_GAMEPAD_KEY
	)
	ContextActionService:SetTitle(TOGGLE_ACTION_NAME, "Ragdoll")
	ContextActionService:SetPosition(TOGGLE_ACTION_NAME, TOUCH_BUTTON_POSITION)
end

-- Handle the case where this LocalScript starts after the character spawned
if LOCAL_PLAYER.Character then
	attachCharacter(LOCAL_PLAYER.Character)
end

rootJanitor:Add(LOCAL_PLAYER.CharacterAdded:Connect(attachCharacter), "Disconnect")

bindToggleAction()
rootJanitor:Add(function()
	ContextActionService:UnbindAction(TOGGLE_ACTION_NAME)
end, true)

-- Safe to rebind because bindToggleAction removes the old action first
-- Studio can occasionally drop a binding after an alt-tab.
rootJanitor:Add(UserInputService.WindowFocused:Connect(bindToggleAction), "Disconnect")
