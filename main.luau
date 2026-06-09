--!strict
-- Connected Discord-GitHub
-- This LocalScript owns only the local player's ragdoll. Keeping the effect client-side makes the F-key toggle feel instant,
-- while the character attribute still gives the rest of this script a single source of truth for the current ragdoll state.
local ContextActionService = game:GetService("ContextActionService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

-- Janitor is used heavily because the character is recreated on every respawn. Anything created for one character
-- should disappear with that character instead of leaking constraints, event connections, or invisible collider parts.
local Janitor = require(ReplicatedStorage:WaitForChild("Janitor"))
local Promise = require(ReplicatedStorage.Janitor:WaitForChild("Promise"))

-- These constants collect the names and timings that must stay consistent across the setup, toggle, and cleanup paths.
-- Keeping them here avoids hidden string mismatches when the controller stores runtime objects or binds input.
local LOCAL_PLAYER = Players.LocalPlayer
local RUNTIME_FOLDER_NAME = "LocalR15RagdollRuntime"
local RAGDOLL_ATTRIBUTE = "ClientRagdolled"
local TOGGLE_KEY = Enum.KeyCode.F
local TOGGLE_ACTION_NAME = "ToggleLocalR15Ragdoll"
local TOGGLE_ACTION_PRIORITY = 3000
local SETUP_TIMEOUT = 12
local PHYSICS_PULSE_INTERVAL = 0.2

-- Wait for these parts because an R15 character can finish loading over several frames.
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

-- Joint limits keep the ragdoll from twisting into angles that look completely broken.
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

-- Small invisible colliders on hands and feet give the limb ends better contact with floors and walls.
local END_COLLIDER_SPECS: {[string]: {name: string, scale: Vector3, minSize: Vector3, offset: CFrame}} = {
	LeftHand = { name = "LeftHandEndCollider", scale = Vector3.new(1.15, 1.15, 1.15), minSize = Vector3.new(0.55, 0.55, 0.55), offset = CFrame.new(0, -0.05, 0) },
	RightHand = { name = "RightHandEndCollider", scale = Vector3.new(1.15, 1.15, 1.15), minSize = Vector3.new(0.55, 0.55, 0.55), offset = CFrame.new(0, -0.05, 0) },
	LeftFoot = { name = "LeftFootEndCollider", scale = Vector3.new(1.1, 1, 1.25), minSize = Vector3.new(0.75, 0.45, 0.95), offset = CFrame.new(0, -0.08, -0.08) },
	RightFoot = { name = "RightFootEndCollider", scale = Vector3.new(1.1, 1, 1.25), minSize = Vector3.new(0.75, 0.45, 0.95), offset = CFrame.new(0, -0.08, -0.08) },
}

-- DriverRecord remembers each original animation driver and whether it was enabled before ragdolling.
-- That lets recovery restore the avatar's previous rig state instead of assuming every joint should be re-enabled.
type DriverRecord = {
	name: string,
	instance: Instance,
	kind: "Motor6D" | "AnimationConstraint",
	originalEnabled: boolean,
}

-- Controller groups every piece of state for one character model. The script creates a new controller per respawn,
-- so all ragdoll constraints, colliders, and event connections can be cleaned up together.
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

local activeController: Controller? = nil

-- rootJanitor lives for the whole LocalScript, while characterJanitor is reset on each respawn.
local rootJanitor = Janitor.new()
local characterJanitor = Janitor.new()

-- Unknown supported joints fall back to conservative limits. This keeps custom or renamed joints usable without
-- allowing them to swing so freely that the body becomes unstable.
local function getJointLimits(jointName: string)
	return JOINT_LIMITS[jointName] or { upper = 45, twistLower = -45, twistUpper = 45, friction = 40, radius = 0.06 }
end

-- Only joints with known physical limits are converted into ragdoll sockets. This avoids accidentally disabling
-- non-body motors that might belong to tools, accessories, or unrelated character scripts.
local function isSupportedJointName(jointName: string): boolean
	return jointName == "Root" or JOINT_LIMITS[jointName] ~= nil
end

-- Collider sizing is based on avatar body proportions but clamped to a minimum size. Tiny hands or feet need enough
-- contact surface to stop them from tunneling through the ground during local physics simulation.
local function maxVector3(left: Vector3, right: Vector3): Vector3
	return Vector3.new(math.max(left.X, right.X), math.max(left.Y, right.Y), math.max(left.Z, right.Z))
end

local function scaledColliderSize(sourceSize: Vector3, scale: Vector3, minimum: Vector3): Vector3
	return maxVector3(Vector3.new(sourceSize.X * scale.X, sourceSize.Y * scale.Y, sourceSize.Z * scale.Z), minimum)
end

-- Character lookup helpers return typed parts only after validating class names. R15 avatars can contain attachments,
-- accessories, or folders with similar names, and those should not be treated as physics bodies.
local function getBasePart(character: Model, partName: string): BasePart?
	local object = character:FindFirstChild(partName)
	if object and object:IsA("BasePart") then
		return object
	end
	return nil
end

local function allRequiredPartsReady(character: Model): boolean
	for _, partName in REQUIRED_R15_PARTS do
		if not getBasePart(character, partName) then
			return false
		end
	end
	return true
end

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

-- Newer R15 rigs can use AnimationConstraint joints, so attachment reads are wrapped in pcall.
local function safeGetAnimationAttachment(animationConstraint: Instance, propertyName: string): Attachment?
	local ok, value = pcall(function()
		return (animationConstraint :: any)[propertyName]
	end)
	if ok and typeof(value) == "Instance" and value:IsA("Attachment") then
		return value
	end
	return nil
end

-- A Motor6D is useful for ragdolling only when it connects two real body parts and maps to a body joint we know how
-- to limit. Filtering here keeps the later build step simple and predictable.
local function isRagdollMotor(object: Instance): boolean
	if not object:IsA("Motor6D") then
		return false
	end
	return object.Part0 ~= nil and object.Part1 ~= nil and isSupportedJointName(object.Name)
end

-- Some newer avatar rigs drive animation through AnimationConstraint instances instead of classic Motor6Ds. This check
-- accepts those rigs only when both attachments are readable, because the ragdoll socket depends on those exact anchors.
local function isRagdollAnimationConstraint(object: Instance): boolean
	if object.ClassName ~= "AnimationConstraint" then
		return false
	end
	if not isSupportedJointName(object.Name) then
		return false
	end
	return safeGetAnimationAttachment(object, "Attachment0") ~= nil and safeGetAnimationAttachment(object, "Attachment1") ~= nil
end

-- Driver collection is sorted by name so the runtime setup is deterministic. That makes debugging easier when Studio
-- shows many generated attachments and sockets under the character.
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

local function hasAnyRigDriver(character: Model): boolean
	return #collectMotorDrivers(character) > 0 or #collectAnimationDrivers(character) > 0
end

-- The same BallSocket setup works for both old Motor6D rigs and newer constraint-based rigs.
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

-- Sockets are matched by their actual attachments, not just by name. Names can collide on custom avatars, while the
-- attachment pair proves the socket controls the same joint the animation driver uses.
local function socketUsesAttachments(socket: Instance, attachment0: Attachment, attachment1: Attachment): boolean
	return socket:IsA("BallSocketConstraint") and socket.Attachment0 == attachment0 and socket.Attachment1 == attachment1
end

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

-- Roblox already creates some BallSockets for upgraded avatar joints, so reuse them when possible.
local function findExistingAnimationSocket(character: Model, driver: Instance): BallSocketConstraint?
	local attachment0 = safeGetAnimationAttachment(driver, "Attachment0")
	local attachment1 = safeGetAnimationAttachment(driver, "Attachment1")
	if not attachment0 or not attachment1 then
		return nil
	end
	local socketName = driver.Name .. "BallSocket"
	return findSocketNearAttachment(attachment1.Parent, socketName, attachment0, attachment1)
		or findSocketNearAttachment(attachment0.Parent, socketName, attachment0, attachment1)
		or (function(): BallSocketConstraint?
			for _, object in character:GetDescendants() do
				if object.Name == socketName and socketUsesAttachments(object, attachment0, attachment1) then
					return object :: BallSocketConstraint
				end
			end
			return nil
		end)()
end

-- Motor6D rigs do not already have physics attachments at the animated joint pivots, so this path creates temporary
-- attachments from C0 and C1. When the motor is disabled, the BallSocket takes over at the same pivot points.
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

-- AnimationConstraint rigs often ship with reusable BallSockets already placed on the avatar. Reusing them avoids
-- duplicate constraints fighting over the same attachments, while still applying this script's limits.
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

-- Driver toggles are wrapped because Motor6D and AnimationConstraint expose Enabled similarly but not identically.
-- A failed toggle should warn and leave the rest of the ragdoll running instead of breaking the whole input path.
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

-- During normal animation, body parts should not collide with the world because the Humanoid controller handles motion.
-- In ragdoll mode, collisions are enabled so physics, not animation, decides how limbs settle.
local function setPartRagdollCollision(part: BasePart, enabled: boolean)
	part.CanCollide = enabled
	part.CanTouch = enabled
	part.CanQuery = enabled
end

local function configureCharacterPart(part: BasePart)
	part.CanCollide = false
	part.CanTouch = true
	part.CanQuery = true
	part.Massless = false
end

-- Hands and feet are small, so invisible welded colliders make their contact more forgiving without changing the avatar's
-- visible appearance. They stay disabled until ragdoll mode to avoid interfering with normal movement.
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

-- Recovery dampens accumulated ragdoll velocity before giving control back to the Humanoid. Without this, the character
-- can pop upright while still carrying the momentum from the physics simulation.
local function setCharacterAssemblyVelocity(character: Model, multiplier: number)
	for _, object in character:GetDescendants() do
		if object:IsA("BasePart") then
			object.AssemblyLinearVelocity *= multiplier
			object.AssemblyAngularVelocity *= multiplier
		end
	end
end

local function alignRootUpright(rootPart: BasePart)
	local _, yaw = rootPart.CFrame:ToEulerAnglesYXZ()
	rootPart.CFrame = CFrame.new(rootPart.Position + Vector3.new(0, 1.5, 0)) * CFrame.Angles(0, yaw, 0)
end

-- Do not build ragdoll data until the avatar, Humanoid, and joint drivers actually exist.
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

-- Construction creates all per-character resources immediately, then stores their cleanup handlers on the controller.
-- If the character disappears mid-game, LinkToInstance lets Janitor tear down those resources automatically.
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

function RagdollController:build()
	-- Runtime objects live under the character, so temporary parts and constraints follow its lifetime.
	self.character:SetAttribute(RAGDOLL_ATTRIBUTE, false)
	self.humanoid.BreakJointsOnDeath = false
	self.humanoid.RequiresNeck = false

	-- The original avatar parts start non-collidable so walking, jumping, and animations remain Humanoid-driven until
	-- the ragdoll state explicitly hands control to physics.
	for _, object in self.character:GetDescendants() do
		if object:IsA("BasePart") then
			configureCharacterPart(object)
		end
	end

	-- Classic Motor6D rigs need generated sockets because their animation joints are not physical constraints by default.
	-- Each saved driver record lets disable/enable swap control between animation and ragdoll physics.
	for _, motor in collectMotorDrivers(self.character) do
		local socket = createMotorSocket(self, motor)
		table.insert(self.sockets, socket)
		table.insert(self.drivers, { name = motor.Name, instance = motor, kind = "Motor6D", originalEnabled = motor.Enabled })
	end

	-- Constraint-based rigs reuse or create sockets around existing animation attachments. The same driver list is used
	-- later so recovery can restore the exact enabled state captured during setup.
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

	-- End colliders are created once during setup and toggled later. Creating them ahead of time avoids runtime hitches
	-- when the player presses the ragdoll key or dies.
	for limbName, spec in END_COLLIDER_SPECS do
		local limb = getBasePart(self.character, limbName)
		if limb then
			createEndCollider(self, limb, spec)
		end
	end

	-- Death forces ragdoll on because the Humanoid should stop trying to recover, but the body should still fall naturally.
	self.janitor:Add(self.humanoid.Died:Connect(function()
		self:enable()
	end), "Disconnect")

	-- The attribute is treated as the requested state, so input, death, or future systems can all drive the same transition
	-- path without duplicating enable/disable logic.
	self.janitor:Add(self.character:GetAttributeChangedSignal(RAGDOLL_ATTRIBUTE):Connect(function()
		local requested = self.character:GetAttribute(RAGDOLL_ATTRIBUTE) == true
		if requested then
			self:enable()
		else
			self:disable()
		end
	end), "Disconnect")

	-- Heartbeat keeps the Humanoid in Physics while ragdolled. Roblox can occasionally push live humanoids back toward
	-- controlled states, so the controller refreshes the state at a low frequency instead of every frame.
	self.janitor:Add(RunService.Heartbeat:Connect(function()
		self:heartbeat()
	end), "Disconnect")
end

function RagdollController:heartbeat()
	if not self.ragdolled then
		return
	end
	local now = os.clock()
	if now - self.lastPhysicsPulse < PHYSICS_PULSE_INTERVAL then
		return
	end
	self.lastPhysicsPulse = now
	if self.humanoid.Health > 0 then
		self.humanoid:ChangeState(Enum.HumanoidStateType.Physics)
	end
end

-- These three setters separate the pieces of the state transition: sockets provide physical motion, drivers provide
-- animation control, and end colliders provide contact stability. Keeping them separate makes enable/disable ordering clear.
function RagdollController:setSocketsEnabled(enabled: boolean)
	for _, socket in self.sockets do
		if socket.Parent then
			socket.Enabled = enabled
		end
	end
end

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

function RagdollController:enable()
	-- When ragdoll starts, animation drivers turn off and physics sockets take over the body.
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

function RagdollController:disable()
	-- When recovering, restore the joint drivers first, then damp velocity and bring the Humanoid back up.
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
	setCharacterAssemblyVelocity(self.character, 0.35)
	alignRootUpright(self.rootPart)
	self.humanoid.PlatformStand = false
	self.humanoid.AutoRotate = true
	self.humanoid:ChangeState(Enum.HumanoidStateType.GettingUp)
	self.character:SetAttribute(RAGDOLL_ATTRIBUTE, false)
end

-- Toggle delegates to enable/disable so all guard clauses stay in one place. For example, disable refuses to recover
-- a dead Humanoid, while enable ignores repeated requests.
function RagdollController:toggle()
	if self.ragdolled then
		self:disable()
	else
		self:enable()
	end
end

-- Cleanup restores normal character control before destroying generated objects. This matters when respawning while
-- ragdolled, because the old controller should not leave animation drivers disabled on a still-live character.
function RagdollController:destroy()
	self:disabledBeforeDestroy()
	self.janitor:Destroy()
end

function RagdollController:disabledBeforeDestroy()
	if self.humanoid and self.humanoid.Parent and self.humanoid.Health > 0 then
		self:setDriversEnabled(true)
		self:setSocketsEnabled(false)
		self:setEndCollidersEnabled(false)
		self.humanoid.PlatformStand = false
		self.humanoid.AutoRotate = true
	end
end

-- Each respawn gets a fresh ragdoll setup for the new Character model.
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

-- Input can arrive before the asynchronous character setup finishes. This guard prevents a nil controller error and
-- gives a useful warning if the player presses the key too early after spawning.
local function toggleActiveController()
	if activeController then
		activeController:toggle()
	else
		warn("Ragdoll toggle was pressed before the local R15 controller finished setup")
	end
end

-- ContextActionService handles window focus changes more reliably than raw InputBegan here.
local function bindToggleAction()
	ContextActionService:UnbindAction(TOGGLE_ACTION_NAME)
	ContextActionService:BindActionAtPriority(TOGGLE_ACTION_NAME, function(_, inputState)
		if inputState ~= Enum.UserInputState.Begin then
			return Enum.ContextActionResult.Sink
		end
		toggleActiveController()
		return Enum.ContextActionResult.Sink
	end, false, TOGGLE_ACTION_PRIORITY, TOGGLE_KEY)
end

-- The script may start after the character already exists, so handle both the current character and future respawns.
-- Both paths flow through attachCharacter to keep setup and cleanup behavior identical.
if LOCAL_PLAYER.Character then
	attachCharacter(LOCAL_PLAYER.Character)
end

rootJanitor:Add(LOCAL_PLAYER.CharacterAdded:Connect(function(character)
	attachCharacter(character)
end), "Disconnect")

bindToggleAction()
rootJanitor:Add(function()
	ContextActionService:UnbindAction(TOGGLE_ACTION_NAME)
end, true)

rootJanitor:Add(UserInputService.WindowFocused:Connect(function()
	-- After alt-tab or minimizing, Studio can lose input bindings, so refresh this one on focus.
	bindToggleAction()
end), "Disconnect")
