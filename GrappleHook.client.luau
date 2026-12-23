-- udimtwo | Roblox username: UDimTwo
--!strict
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")

local FIRE_KEY = Enum.KeyCode.E
local RANGE = 85
local COOLDOWN = 0.85
local LAUNCH_SPEED = 130
local RETURN_SPEED = 175
local LIGHT_MASS_LIMIT = 12
local WALL_TRAVEL = 6
local PULL_TIMEOUT = 1.35

-- A shot owns the visible hook for its whole trip. It only holds a Pull while
-- it's attached, so it can let go and still show the cable on the way back.
type Pull = {
	target: BasePart,
	offset: Vector3,
	mover: BasePart,
	start: Vector3,
	travel: number,
	speed: number,
	gap: number,
	deadline: number,
	drive: LinearVelocity,
}
type Shot = {
	root: BasePart,
	humanoid: Humanoid,
	muzzle: Attachment,
	tip: Part,
	params: RaycastParams,
	direction: Vector3,
	remaining: number,
	pull: Pull?,
	returning: boolean,
}

local player = Players.LocalPlayer
local course = Instance.new("Folder")
course.Name = "GrappleRange"
course.Parent = workspace
-- Loose blocks belong to this client. Keep track of them so the grapple
-- leaves other players and server-owned moving parts alone.
local targets: {[BasePart]: boolean} = {}
local active: Shot? = nil
local nextFire = 0

local function makeTargets(): ()
	-- Keep the heavy blocks the same size so you can compare them by weight.
	local definitions = {
		{
			name = "Light", size = Vector3.new(3, 3, 3), x = -10,
			density = 0.2, color = Color3.fromRGB(80, 220, 160),
		},
		{
			name = "Heavy", size = Vector3.new(4, 4, 4), x = 0,
			density = 0.5, color = Color3.fromRGB(255, 195, 78),
		},
		{
			name = "Heavier", size = Vector3.new(4, 4, 4), x = 10,
			density = 1.5, color = Color3.fromRGB(255, 119, 83),
		},
		{
			name = "Wall", size = Vector3.new(10, 10, 2), x = 23,
			density = 0, color = Color3.fromRGB(110, 132, 158),
		},
	}
	-- Put the range in front of the spawn so you can try it without walking first.
	local spawn = workspace:FindFirstChildOfClass("SpawnLocation")
	local floorY = if spawn then spawn.Position.Y - spawn.Size.Y / 2 else 0
	local origin = if spawn then spawn.Position else Vector3.zero

	for _, definition in definitions do
		local part = Instance.new("Part")
		part.Name = definition.name
		part.Size = definition.size
		part.Position = Vector3.new(origin.X + definition.x, floorY + part.Size.Y / 2, origin.Z - 34)
		part.Color = definition.color
		local density = definition.density
		part.Anchored = density == 0
		if not part.Anchored then
			part.CustomPhysicalProperties = PhysicalProperties.new(density, 0.35, 0, 1, 1)
			targets[part] = true
		end
		part.Parent = course

		local sign = Instance.new("BillboardGui")
		sign.Size = UDim2.fromOffset(130, 24)
		sign.StudsOffsetWorldSpace = Vector3.yAxis * (part.Size.Y / 2 + 0.7)
		sign.MaxDistance = RANGE
		sign.Parent = part

		local label = Instance.new("TextLabel")
		label.Size = UDim2.fromScale(1, 1)
		label.BackgroundTransparency = 1
		label.Font = Enum.Font.GothamBold
		label.Text = definition.name
		label.TextSize = 16
		label.TextColor3 = part.Color
		label.TextStrokeTransparency = 0.3
		label.Parent = sign
	end
end

local function makeShot(
	root: BasePart,
	humanoid: Humanoid,
	direction: Vector3,
	params: RaycastParams
): Shot
	-- Parenting this end to the root lets it follow the player during the shot.
	local muzzle = Instance.new("Attachment")
	muzzle.Position = Vector3.new(1, 0.35, -0.5)
	muzzle.Parent = root

	local tip = Instance.new("Part")
	tip.Name = "GrappleTip"
	tip.Shape = Enum.PartType.Ball
	tip.Size = Vector3.one * 0.45
	tip.Position = muzzle.WorldPosition
	tip.Color = Color3.fromRGB(255, 217, 127)
	tip.Material = Enum.Material.Neon
	tip.Anchored = true
	tip.CanCollide = false
	tip.CanTouch = false
	-- Keep the tip out of the raycasts so it can't hit itself.
	tip.CanQuery = false
	tip.Parent = workspace

	-- The beam lives on the tip so cleaning up the tip also removes the cable.
	local endPoint = Instance.new("Attachment")
	endPoint.Parent = tip

	local cable = Instance.new("Beam")
	cable.Attachment0 = muzzle
	cable.Attachment1 = endPoint
	cable.FaceCamera = true
	cable.Width0 = 0.1
	cable.Width1 = 0.065
	cable.Color = ColorSequence.new(tip.Color)
	cable.Parent = tip

	return {
		root = root, humanoid = humanoid, muzzle = muzzle, tip = tip,
		params = params, direction = direction, remaining = RANGE,
		pull = nil, returning = false,
	}
end

local function releasePull(shot: Shot): ()
	local pull = shot.pull
	if not pull then return end
	local mount = pull.drive.Attachment0
	pull.drive:Destroy()
	-- The block's mount is only for pulling. The muzzle still holds the cable.
	if mount and mount ~= shot.muzzle then mount:Destroy() end
	shot.pull = nil
end

local function clearShot(shot: Shot): ()
	releasePull(shot)
	shot.tip:Destroy()
	shot.muzzle:Destroy()
	active = nil
end

local function beginReturn(shot: Shot): ()
	releasePull(shot)
	shot.returning = true
end

local function latch(shot: Shot, hit: RaycastResult): ()
	local target = hit.Instance
	shot.tip.Position = hit.Position
	if not target:IsA("BasePart") then
		beginReturn(shot)
		return
	end

	-- Walls and ground use the short player pull. The blocks can change who moves
	-- and how far, but they all use the same pull and release code.
	local mover: BasePart = shot.root
	local travel, speed, gap = WALL_TRAVEL, 25, 3.5
	if targets[target] and not target.Anchored then
		local mass = target.AssemblyMass
		if mass < LIGHT_MASS_LIMIT then
			-- Leave a little room so the block stops before it runs into the player.
			mover, travel, speed, gap = target, RANGE, 75, 4
		else
			-- Heavier blocks pull you farther at the same speed.
			travel, speed, gap = math.clamp(8 + mass * 0.16, 8, 26), 42, 4
		end
	elseif not target.Anchored then
		beginReturn(shot)
		return
	end

	local mount = shot.muzzle
	if mover ~= shot.root then
		mount = Instance.new("Attachment")
		mount.Parent = mover
	end
	local drive = Instance.new("LinearVelocity")
	drive.Attachment0 = mount
	drive.RelativeTo = Enum.ActuatorRelativeTo.World
	-- Scale the force with the mass it has to move so heavier avatars can keep up.
	drive.MaxForce = mover.AssemblyMass * 750
	drive.Parent = mover
	shot.pull = {
		target = target,
		-- Save the hit in the part's space to keep the hook on the same spot as it moves.
		offset = target.CFrame:PointToObjectSpace(hit.Position),
		mover = mover,
		start = mover.Position,
		travel = travel,
		speed = speed,
		gap = gap,
		deadline = os.clock() + PULL_TIMEOUT,
		drive = drive,
	}
end

local function updatePull(shot: Shot, pull: Pull, dt: number): ()
	-- Let go before updating the cable if the target or its pull is gone.
	local targetPresent = pull.target:IsDescendantOf(workspace)
	if not targetPresent or pull.mover.Anchored or not pull.drive.Parent then
		beginReturn(shot)
		return
	end
	local point = pull.target.CFrame:PointToWorldSpace(pull.offset)
	shot.tip.Position = point
	local haulingTarget = pull.mover ~= shot.root
	local destination = if haulingTarget then shot.root.Position else point
	if not haulingTarget and destination.Y < shot.root.Position.Y then
		-- A low hit should slide you forward without pushing you into the floor.
		destination = Vector3.new(destination.X, shot.root.Position.Y, destination.Z)
	end
	local delta = destination - pull.mover.Position
	local traveled = (pull.mover.Position - pull.start).Magnitude
	-- Stop when we reach the stand-off gap or use up the pull's travel, whichever comes first.
	local remaining = math.min(delta.Magnitude - pull.gap, pull.travel - traveled)
	local outOfRange = (point - shot.muzzle.WorldPosition).Magnitude > RANGE
	-- The deadline also frees the hook if something blocks the way.
	if remaining <= 0.25 or outOfRange or os.clock() >= pull.deadline then
		beginReturn(shot)
		return
	end
	-- Ease off near the end so the pull doesn't overshoot.
	local stepSpeed = remaining / math.max(dt, 1 / 240)
	pull.drive.VectorVelocity = delta.Unit * math.min(pull.speed, remaining * 10, stepSpeed)
end

local function stepShot(dt: number): ()
	local shot = active
	if not shot then return end
	-- There's nowhere to reel back to once the character dies or is removed.
	if shot.humanoid.Health <= 0 or not shot.root:IsDescendantOf(workspace) then
		clearShot(shot)
		return
	end
	if shot.returning then
		-- Aim at the current muzzle so the return follows a player who's still moving.
		local toMuzzle = shot.muzzle.WorldPosition - shot.tip.Position
		local step = dt * RETURN_SPEED
		if toMuzzle.Magnitude <= step then
			clearShot(shot)
		else
			shot.tip.Position += toMuzzle.Unit * step
		end
		return
	end
	if shot.pull then
		updatePull(shot, shot.pull, dt)
		return
	end

	-- A point check could skip right over a thin wall when a frame runs long.
	local step = math.min(shot.remaining, dt * LAUNCH_SPEED)
	local travel = shot.direction * step
	local hit = workspace:Raycast(shot.tip.Position, travel, shot.params)
	if hit then
		latch(shot, hit)
	else
		shot.tip.Position += travel
		shot.remaining -= step
		if shot.remaining <= 0 then beginReturn(shot) end
	end
end

local function fire(): ()
	-- Even a quick miss uses the cooldown. A long pull still owns the hook after it expires.
	if active or os.clock() < nextFire then return end
	-- Ignore the fire key while the player is typing or using the Roblox menu.
	if UserInputService:GetFocusedTextBox() or GuiService.MenuIsOpen then return end
	local camera = workspace.CurrentCamera
	local character = player.Character
	if not character or not camera then return end
	local root = character:FindFirstChild("HumanoidRootPart")
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if not root or not root:IsA("BasePart") or not humanoid or humanoid.Health <= 0 then
		return
	end

	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = {character}
	-- The camera ray finds what the cursor points at. The shot starts at the
	-- muzzle, so the sweep can still hit cover between the player and that point.
	local mouse = UserInputService:GetMouseLocation()
	local ray = camera:ViewportPointToRay(mouse.X, mouse.Y)
	local sightDistance = RANGE + (ray.Origin - root.Position).Magnitude + 2
	local aimHit = workspace:Raycast(ray.Origin, ray.Direction * sightDistance, params)
	local aim = if aimHit then aimHit.Position else ray.Origin + ray.Direction * sightDistance
	local muzzle = root.CFrame:PointToWorldSpace(Vector3.new(1, 0.35, -0.5))
	local direction = aim - muzzle
	if direction.Magnitude < 0.01 then return end

	active = makeShot(root, humanoid, direction.Unit, params)
	nextFire = os.clock() + COOLDOWN
end

makeTargets()
local context = Instance.new("InputContext")
context.Name = "GrappleControls"
local action = Instance.new("InputAction")
action.Name = "FireGrapple"
action.Type = Enum.InputActionType.Bool
action.Parent = context
local binding = Instance.new("InputBinding")
binding.KeyCode = FIRE_KEY
binding.Parent = action
action.Pressed:Connect(fire)
-- Build the binding before putting it in the player's script tree, where it can receive input.
context.Parent = script
-- Update the pull's velocity before physics runs so it uses the latest target position.
RunService.PreSimulation:Connect(stepShot)
