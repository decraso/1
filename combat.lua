if getgenv and getgenv()._CraftHubCleanup then
	pcall(getgenv()._CraftHubCleanup)
end

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Stats = game:GetService("Stats")
local CoreGui = game:GetService("CoreGui")

local LocalPlayer = Players.LocalPlayer

local Modules = ReplicatedStorage:WaitForChild("Modules")
local BridgeKet = require(Modules.Packages.BridgeKet)
local HotbarAPI = require(ReplicatedStorage:WaitForChild("HotbarAPI"))
local CombatConfig = require(Modules.Shared.CombatConfig)
local CombatShared = require(Modules.Shared.CombatShared)
local AbilityConfig = require(Modules.Shared.AbilityConfig)
local CraftingData = require(Modules.Shared.CraftingData)
local DataController = require(Modules.Client.Core.DataController)
local CombatController = require(Modules.Client.Game.CombatController)
local MovementController = require(Modules.Client.Game.MovementController)
local AbilityController = require(Modules.Client.Game.AbilityController)
local AbilityFX = require(Modules.Client.Game.AbilityController.FX)

local CombatBridge = BridgeKet.get("Combat")
local AbilityBridge = BridgeKet.get("Ability")
local CraftingBridge = BridgeKet.get("Crafting")

local Config = {
	AutoBlock = false,
	BlockLeadMs = 100,
	AutoCounter = true,
	AutoTurn = true,
	SkillAutoAim = false,
	AutoPunch = false,
	ManualPunchAim = false,
	ManualSmoothing = 0.0,
	AutoDash = false,
	AutoJump = false,
	AutoSpellTiming = true,
	AutoCraftLoop = false,
	TargetDummies = true,
}

local Connections = {}
local Alive = true
local ManualBlockHeld = false
local LastDashTime = 0
local LastJumpTime = 0
local LastAutoPunchTime = 0
local LastAutoCounterTime = 0
local WasInCombatZone = false

local ActiveBlock = {
	Active = false,
	Until = 0,
	LastSend = 0,
	FaceTarget = nil,
	FacePos = nil,
}
local PendingBlockUntil = 0

local EnemyCounters = {}
local ActiveEnemyCasts = {}
local ActiveSpinners = {}
local OpenRecasts = {}

local ForceLook = { Until = 0, Dir = nil }
local AntiBackstab = { Until = 0, Target = nil, Point = nil }

local ActiveManualAim = { Until = 0, Target = nil }
local ActiveSkillCast = { Id = nil, StartedAt = 0, Until = 0, Target = nil, Dir = nil }

local TimingState = {
	BlackFlashToken = 0,
	BlackFlashFired = false,
	ChargeShotToken = 0,
	Yank = nil,
	TimeBomb = nil,
	Burrow = nil,
	RockDome = nil,
	ShadowAmbush = nil,
	IceBlock = nil,
	Asteroids = nil,
	Guardian = nil,
	Awakening = nil,
}

local function trackConn(conn)
	table.insert(Connections, conn)
	return conn
end

local PracticeBoundsCache = { CF = nil, Half = nil, CheckedAt = 0 }

local function getPracticeBounds()
	local now = os.clock()
	if PracticeBoundsCache.CF and (now - PracticeBoundsCache.CheckedAt) < 10 then
		return PracticeBoundsCache.CF, PracticeBoundsCache.Half
	end
	PracticeBoundsCache.CheckedAt = now
	local gameFolder = workspace:FindFirstChild("Game")
	local mapFolder = gameFolder and gameFolder:FindFirstChild("Map")
	local pz = mapFolder and mapFolder:FindFirstChild("PracticeZone")
	if pz and pz:IsA("Model") then
		local ok, cf, size = pcall(function()
			return pz:GetBoundingBox()
		end)
		if ok and cf and size then
			PracticeBoundsCache.CF = cf
			PracticeBoundsCache.Half = size * 0.5
			return cf, PracticeBoundsCache.Half
		end
	end
	return nil, nil
end

local function getCombatZoneName()
	if LocalPlayer:GetAttribute("InArena") == true then
		return "ARENA"
	end
	if LocalPlayer:GetAttribute("Duel") ~= nil then
		return "DUEL"
	end
	local char = LocalPlayer.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if hrp then
		local cf, half = getPracticeBounds()
		if cf and half then
			local rel = cf:PointToObjectSpace(hrp.Position)
			local padXZ = 10
			if math.abs(rel.X) <= (half.X + padXZ)
				and math.abs(rel.Z) <= (half.Z + padXZ)
				and rel.Y >= -(half.Y + 12)
				and rel.Y <= (half.Y + 55) then
				return "PRACTICE"
			end
		end
	end
	return nil
end

local function isInCombatZone()
	return getCombatZoneName() ~= nil
end

local function releaseAutoBlock()
	if not ActiveBlock.Active then return end
	ActiveBlock.Active = false
	ActiveBlock.Until = 0
	ActiveBlock.FaceTarget = nil
	ActiveBlock.FacePos = nil
	if not ManualBlockHeld then
		local c = LocalPlayer.Character
		if c and c:GetAttribute("Blocking") then
			CombatBridge:FireServer("Block", false)
		end
	end
end

local function resetCombatState()
	ActiveManualAim.Until = 0
	ActiveManualAim.Target = nil
	ActiveSkillCast.Id = nil
	ActiveSkillCast.Until = 0
	ActiveSkillCast.Target = nil
	AntiBackstab.Until = 0
	AntiBackstab.Target = nil
	AntiBackstab.Point = nil
	ForceLook.Until = 0
	ForceLook.Dir = nil
	PendingBlockUntil = 0
	TimingState.Yank = nil
	TimingState.TimeBomb = nil
	TimingState.Burrow = nil
	TimingState.RockDome = nil
	TimingState.ShadowAmbush = nil
	TimingState.IceBlock = nil
	TimingState.Asteroids = nil
	TimingState.Guardian = nil
	TimingState.Awakening = nil
	table.clear(ActiveEnemyCasts)
	releaseAutoBlock()
end

local SmoothedRTT = 0.06

local function getRTT()
	local rtt = nil
	local ok, val = pcall(function()
		return Stats.Network.ServerStatsItem["Data Ping"]:GetValue()
	end)
	if ok and type(val) == "number" and val > 0 then
		rtt = val / 1000
	else
		local ok2, netPing = pcall(function()
			return LocalPlayer:GetNetworkPing()
		end)
		if ok2 and type(netPing) == "number" and netPing > 0 then
			rtt = netPing * 2
		end
	end
	if rtt then
		SmoothedRTT = SmoothedRTT * 0.7 + math.clamp(rtt, 0.01, 0.6) * 0.3
	end
	return SmoothedRTT
end

local function getOneWayPing()
	return getRTT() * 0.5
end

local function flatUnit(v)
	local f = Vector3.new(v.X, 0, v.Z)
	if f.Magnitude < 0.001 then
		return Vector3.new(0, 0, 1)
	end
	return f.Unit
end

local function getMyParts()
	local char = LocalPlayer.Character
	if not char then return nil, nil, nil end
	local hum = char:FindFirstChildOfClass("Humanoid")
	local hrp = char:FindFirstChild("HumanoidRootPart")
	if not (hum and hrp and hum.Health > 0) then
		return nil, nil, nil
	end
	return char, hum, hrp
end

local function isAlly(model)
	if typeof(model) ~= "Instance" then return false end
	local mark = model:FindFirstChild("RivalsTeamMark")
	if mark and mark:IsA("Highlight") then
		if mark.OutlineColor.G > mark.OutlineColor.R then
			return true
		end
	end
	return false
end

local function isCounteringOrSafe(model)
	local exp = EnemyCounters[model]
	if exp and os.clock() < exp then
		return true
	end
	if model:GetAttribute("Countering") == true then
		return true
	end
	return false
end

local function isValidTarget(model, allowDummies)
	local myChar = LocalPlayer.Character
	if not model or model == myChar or not model.Parent then return false end
	local hum = model:FindFirstChildOfClass("Humanoid")
	local hrp = model:FindFirstChild("HumanoidRootPart")
	if not (hum and hrp and hum.Health > 0) then return false end
	if model:GetAttribute("Hidden") then return false end
	if isAlly(model) then return false end

	local plr = Players:GetPlayerFromCharacter(model)
	if plr then
		if CombatConfig.PvPOnlyInArena and LocalPlayer:GetAttribute("Duel") == nil then
			if LocalPlayer:GetAttribute("InArena") ~= true or plr:GetAttribute("InArena") ~= true then
				return false
			end
		end
		return true
	end

	return allowDummies == true
end

local function getAllEnemies(allowDummies)
	local list = {}
	local seen = {}

	for _, plr in ipairs(Players:GetPlayers()) do
		if plr ~= LocalPlayer and plr.Character then
			local m = plr.Character
			if not seen[m] and isValidTarget(m, false) then
				seen[m] = true
				table.insert(list, { Model = m, IsPlayer = true })
			end
		end
	end

	if allowDummies then
		local gameFolder = workspace:FindFirstChild("Game")
		if gameFolder then
			for _, folderName in ipairs({ "CombatDummies", "TrainingDummies", "NPCFighters" }) do
				local folder = gameFolder:FindFirstChild(folderName)
				if folder then
					for _, m in ipairs(folder:GetChildren()) do
						if m:IsA("Model") and not seen[m] and isValidTarget(m, true) then
							seen[m] = true
							table.insert(list, { Model = m, IsPlayer = false })
						end
					end
				end
			end
		end
	end

	return list
end

local function hasEnemyNear(pos, radius, skipImmune)
	for _, entry in ipairs(getAllEnemies(Config.TargetDummies)) do
		local m = entry.Model
		local hrp = m:FindFirstChild("HumanoidRootPart")
		if hrp then
			if skipImmune and (m:GetAttribute("Immune") or m:GetAttribute("Ragdolled") or isCounteringOrSafe(m)) then
				continue
			end
			if (hrp.Position - pos).Magnitude <= radius then
				return m
			end
		end
	end
	return nil
end

local function raycastGround(origin, maxDown, ignoreList)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = ignoreList or {}
	params.RespectCanCollide = true
	local res = workspace:Raycast(origin, Vector3.new(0, -(maxDown or 60), 0), params)
	return res and res.Position or nil
end

local function predictPosition(targetModel, dt)
	local hrp = targetModel:FindFirstChild("HumanoidRootPart")
	local hum = targetModel:FindFirstChildOfClass("Humanoid")
	if not hrp then return nil end

	dt = math.clamp(dt, 0, 2.2)
	local pos = hrp.Position
	local vel = hrp.AssemblyLinearVelocity

	if hum and hum.FloorMaterial == Enum.Material.Air then
		local pred = pos + vel * dt + Vector3.new(0, -0.5 * workspace.Gravity * dt * dt, 0)
		if pred.Y < pos.Y then
			local ground = raycastGround(Vector3.new(pred.X, math.max(pos.Y, pred.Y) + 4, pred.Z), 80, { targetModel, LocalPlayer.Character })
			if ground and pred.Y < ground.Y + 3 then
				pred = Vector3.new(pred.X, ground.Y + 3, pred.Z)
			end
		end
		return pred
	else
		local damp = dt > 0.45 and (0.45 + (dt - 0.45) * 0.65) or dt
		return pos + Vector3.new(vel.X, 0, vel.Z) * damp
	end
end

local function solveProjectileIntercept(origin, targetModel, speed, launchDelay)
	local hrp = targetModel:FindFirstChild("HumanoidRootPart")
	if not hrp then return nil end
	if not speed or speed <= 1 then
		return predictPosition(targetModel, launchDelay)
	end

	local flightTime = (hrp.Position - origin).Magnitude / speed
	local predicted = hrp.Position
	for _ = 1, 5 do
		predicted = predictPosition(targetModel, launchDelay + flightTime)
		local dist = (predicted - origin).Magnitude
		flightTime = math.clamp(dist / speed, 0, 2.0)
	end
	return predicted
end

local function findBestTarget(maxRange, preferCursor, requirePunchable)
	local _, _, myHrp = getMyParts()
	if not myHrp then return nil end

	local cam = workspace.CurrentCamera
	local mouseLoc = UserInputService:GetMouseLocation()
	local bestModel = nil
	local bestScore = math.huge

	for _, entry in ipairs(getAllEnemies(Config.TargetDummies)) do
		local m = entry.Model
		local hrp = m:FindFirstChild("HumanoidRootPart")
		if hrp then
			if requirePunchable then
				if m:GetAttribute("Ragdolled") or m:GetAttribute("Immune") or isCounteringOrSafe(m) then
					continue
				end
			end

			local dist = (hrp.Position - myHrp.Position).Magnitude
			if dist <= maxRange then
				local score = dist
				if preferCursor and cam then
					local vp, onScreen = cam:WorldToViewportPoint(hrp.Position)
					local cursorDist = onScreen and (Vector2.new(vp.X, vp.Y) - mouseLoc).Magnitude or 900
					score = cursorDist * 0.12 + dist
				end
				if not entry.IsPlayer then
					score = score + 250
				end

				if score < bestScore then
					bestScore = score
					bestModel = m
				end
			end
		end
	end

	return bestModel
end

local function faceDirection(dir, smoothing, dt)
	local _, hum, hrp = getMyParts()
	if not (hum and hrp) or hrp.Anchored then return end
	local targetDir = flatUnit(dir)
	if targetDir.Magnitude < 0.01 then return end

	local alpha = 1
	if smoothing and smoothing > 0.001 then
		local speed = 32 * (1 - math.clamp(smoothing, 0, 0.96)) + 3.5
		alpha = 1 - math.exp(-(dt or 0.016) * speed)
	end

	local desiredCF = CFrame.lookAt(hrp.Position, hrp.Position + targetDir)
	if alpha >= 0.99 then
		hrp.CFrame = desiredCF
	else
		hrp.CFrame = hrp.CFrame:Lerp(desiredCF, alpha)
	end

	if MovementController.IsShiftLocked and MovementController.IsShiftLocked() then
		local cam = workspace.CurrentCamera
		if cam and cam.CameraType ~= Enum.CameraType.Scriptable then
			local camPos = cam.CFrame.Position
			local camLook = cam.CFrame.LookVector
			local pitchY = camLook.Y
			local flatScale = math.sqrt(math.max(0.01, 1 - pitchY * pitchY))
			local newLook = (targetDir * flatScale + Vector3.new(0, pitchY, 0)).Unit
			local desiredCam = CFrame.lookAt(camPos, camPos + newLook)
			if alpha >= 0.99 then
				cam.CFrame = desiredCam
			else
				cam.CFrame = cam.CFrame:Lerp(desiredCam, alpha)
			end
		end
	end
end

local TrulyUnblockable = {
	IronFist = true, Telefrag = true, WorldSlash = true, Feint = true,
	Curse = true, Grab = true, BearHug = true, SeismicToss = true,
	TimeStop = true, GojoVoid = true, DomainExpansion = true, Anvil = true,
	Crusher = true, Sinkhole = true, DragUnder = true, Graveyard = true,
	Possess = true, GammaRay = true, BlackHole = true, PocketDimension = true,
	Banish = true, Skyfall = true, Nullify = true, StonePillars = true,
}

local PreferDashAbilities = {
	HollowPurple = true, Nuke = true, Supernova = true, SpiritBomb = true,
	GiantFist = true, Meteor = true, Railgun = true, Kamehameha = true,
	SeriousPunch = true, KillerPunch = true, AlmightyPush = true,
	CrossBomb = true, Airstrike = true, ThousandCuts = true,
}

local function isSkillUnblockable(id)
	if TrulyUnblockable[id] then return true end
	local cfg = AbilityConfig.Abilities[id]
	if cfg and cfg.BlockPush ~= nil then
		return false
	end
	return false
end

local CounterWorthyAbilities = {
	IronFist = true, BlackFlash = true, FocusPunch = true, SeriousPunch = true,
	KillerPunch = true, WorldSlash = true, ThousandCuts = true, CutInHalf = true,
	PalmStrike = true, Uppercut = true, DashPunch = true, FirePunch = true,
	IcePunch = true, ThunderPunch = true, IceHammer = true, Tackle = true,
	Backstab = true, Execute = true, Feint = true, ShadowSneak = true,
	TimeSkip = true, InstantTransmission = true, PortalPunch = true,
	Barrage = true, NormalPunches = true, RubberGatling = true, YoYo = true,
	AlmightyPush = true, GroundPound = true, Overload = true, FireAndIce = true,
	BrainFreeze = true, Headbutt = true, Revenge = true, KeepAway = true,
	Fireball = true, HollowPurple = true, Railgun = true, GammaRay = true,
	Kamehameha = true, GojoRed = true, FireArrow = true, AirSlash = true,
	LightningBolt = true, PlasmaBall = true, LightningSpear = true,
	RocketPunch = true, StretchPunch = true, ChargeShot = true, Snowball = true,
	BowlingBall = true, ThunderHammer = true, TriAttack = true, StarBeam = true,
	Comet = true, WarpBolt = true, Grudge = true, Supernova = true,
	SpiritBomb = true, GiantFist = true, Meteor = true, Anvil = true,
	WindBlast = true, IceShotgun = true,
}

local ProjectileAbilities = {
	Fireball = true, AirSlash = true, Snowball = true, HollowPurple = true,
	PlasmaBall = true, LightningSpear = true, RocketPunch = true, ChargeShot = true,
	BowlingBall = true, ThunderHammer = true, TriAttack = true, Comet = true,
	WarpBolt = true, HomingStars = true, DarkStar = true, Ricochet = true,
	AcidSpit = true, BlackFire = true, Grudge = true, GojoRed = true,
	FireArrow = true, Supernova = true, SpiritBomb = true, Thorns = true,
}

local TeleportBehindEffects = {
	TimeSkip = "Skip",
	ShadowStep = "Blink",
	InstantTransmission = "Vanish",
	Blink = "Blink",
	BlinkFists = "Blink",
	FlashStep = "Blink",
	Tag = "Blink",
	BorrowedTime = "Blink",
	BlinkBarrage = "Blink",
	LightningDash = "Dash",
	Swap = "Swap",
	PortalPunch = "Punch",
}

local EffectDrivenAbilities = {
	Anvil = true, Nuke = true, Airstrike = true, CrossBomb = true,
	GammaRay = true, WorldSlash = true, ThousandCuts = true, Crusher = true,
	StonePillars = true, Graveyard = true, GravityCrush = true, Sinkhole = true,
	Meteor = true, Geyser = true, Thunderstorm = true, IceAge = true,
	Earthquake = true, FloorIsLava = true, ShadowWave = true, Spinner = true,
	Supernova = true, SpiritBomb = true, GiantFist = true, BeamBarrage = true,
	GojoRed = true, FireArrow = true, Bluff = true, FistRain = true,
}

local NoAutoAimAbilities = {
	Heal = true, Rest = true, Cleanse = true, Recharge = true, DarkDeal = true,
	BulkUp = true, DoubleCast = true, Regeneration = true, IceBlock = true,
	SafeZone = true, PlayDead = true, Shield = true, Endure = true,
	Overcharge = true, Invisibility = true, Phase = true, PassThrough = true,
	RockShield = true, Barrier = true, UltraInstinct = true, Rewind = true,
	PowerUp = true, Shrink = true, Giant = true, IronBody = true,
	MoonJump = true, DoubleJump = true, Levitate = true, FrostArmor = true,
	Counter = true, LightningReflexes = true, PortalGuard = true,
	Underdog = true, SoulHarvest = true, UnseenShots = true, Disguise = true,
	RandomAbility = true, Copy = true, Momentum = true,
	Jet = true, Updraft = true, AirDash = true, Wraith = true,
	DodgeRoll = true, FlashStep = true, IcePillar = true, Burrow = true,
}

local CounterAbilitySet = {
	Counter = true, LightningReflexes = true, PortalGuard = true,
	UltraInstinct = true, FrostArmor = true, StaticShield = true,
	Infinity = true, IceBlock = true, Phase = true, StarPower = true,
	PlayDead = true, Burrow = true,
}

local computeSkillAim

local function engageAutoBlockNow(faceTarget, facePos, holdSec)
	if not Alive or not Config.AutoBlock or not isInCombatZone() then return end
	local char, _, hrp = getMyParts()
	if not char or CombatShared.Incapacitated(char) then return end

	local now = os.clock()
	ActiveBlock.Active = true
	ActiveBlock.Until = math.max(ActiveBlock.Until, now + math.max(0.18, holdSec))
	if typeof(faceTarget) == "Instance" then
		ActiveBlock.FaceTarget = faceTarget
	end
	if typeof(facePos) == "Vector3" then
		ActiveBlock.FacePos = facePos
	end

	local lookPos = facePos
	if typeof(faceTarget) == "Instance" and faceTarget.Parent then
		local tHrp = faceTarget:FindFirstChild("HumanoidRootPart")
		if tHrp then lookPos = tHrp.Position end
	end
	if lookPos and not (ForceLook.Dir and now < ForceLook.Until) then
		faceDirection(lookPos - hrp.Position, 0)
	end

	if char:GetAttribute("Blocking") ~= true and (now - ActiveBlock.LastSend) >= 0.03 then
		ActiveBlock.LastSend = now
		CombatBridge:FireServer("Block", true)
	end
end

local function scheduleAutoBlock(faceTarget, facePos, delaySec, holdSec, verifyFn)
	if not Config.AutoBlock or not isInCombatZone() then return end
	local now = os.clock()
	local d = math.max(0, delaySec)
	PendingBlockUntil = math.max(PendingBlockUntil, now + d + holdSec)

	if d <= 0.01 then
		if not verifyFn or verifyFn() then
			engageAutoBlockNow(faceTarget, facePos, holdSec)
		end
	else
		task.delay(d, function()
			if not Alive or not Config.AutoBlock or not isInCombatZone() then return end
			if verifyFn and not verifyFn() then return end
			engageAutoBlockNow(faceTarget, facePos, holdSec)
		end)
	end
end

local function triggerAntiBackstab(targetModel, pointPos, duration)
	if not Config.AutoTurn or not isInCombatZone() then return end
	local _, _, myHrp = getMyParts()
	if not myHrp then return end

	local lookAtPos = pointPos
	if not lookAtPos and typeof(targetModel) == "Instance" then
		local tHrp = targetModel:FindFirstChild("HumanoidRootPart")
		lookAtPos = tHrp and tHrp.Position or nil
	end
	if not lookAtPos then return end

	AntiBackstab.Target = (typeof(targetModel) == "Instance") and targetModel or nil
	AntiBackstab.Point = lookAtPos
	AntiBackstab.Until = os.clock() + (duration or 0.45)

	if not (ForceLook.Dir and os.clock() < ForceLook.Until) then
		faceDirection(lookAtPos - myHrp.Position, 0)
	end
end

local function pickReadyCounter(isRanged, isClose)
	local priority
	if isRanged then
		priority = { "Counter", "Reflect", "LightningReflexes", "UltraInstinct" }
	else
		priority = isClose
			and { "Counter", "LightningReflexes", "UltraInstinct", "PortalGuard" }
			or  { "Counter", "LightningReflexes", "PortalGuard", "UltraInstinct" }
	end

	local equipped = {}
	for i = 1, HotbarAPI.SLOT_COUNT do
		local slot = HotbarAPI.GetSlot(i)
		if slot and type(slot.Id) == "string" and not HotbarAPI.IsOnCooldown(i) then
			if AbilityController.Remaining(slot.Id) <= 0.05 then
				equipped[slot.Id] = true
			end
		end
	end

	for _, id in ipairs(priority) do
		if equipped[id] then
			return id, AbilityConfig.Abilities[id]
		end
	end
	return nil, nil
end

local function tryAutoCounter(abilityId, facePos, impactTime, isRanged, dist)
	if not Config.AutoCounter or not isInCombatZone() then return false end
	if not CounterWorthyAbilities[abilityId] then return false end
	if os.clock() - LastAutoCounterTime < 0.35 then return false end

	local char = getMyParts()
	if not char or CombatShared.Incapacitated(char) then return false end
	if char:GetAttribute("Silenced") or char:GetAttribute("Encased") or char:GetAttribute("Iced") then
		return false
	end

	local isClose = (dist ~= nil and dist <= 16)
	local counterId, counterCfg = pickReadyCounter(isRanged, isClose)
	if not (counterId and counterCfg) then return false end

	local rtt = getRTT()
	local startup = counterCfg.Startup or 0.05
	if impactTime < (startup + rtt * 0.45) then
		return false
	end

	local delaySec = math.max(0, impactTime - startup - rtt - 0.05)
	LastAutoCounterTime = os.clock()

	local function activate()
		if not Alive or not Config.AutoCounter or not isInCombatZone() then return end
		local c, _, h = getMyParts()
		if not c or CombatShared.Incapacitated(c) then return end

		if facePos then
			faceDirection(facePos - h.Position, 0)
		end

		if c:GetAttribute("Blocking") or ActiveBlock.Active then
			releaseAutoBlock()
			CombatBridge:FireServer("Block", false)
			task.delay(math.min(rtt * 0.5, 0.06), function()
				if Alive and isInCombatZone() then
					pcall(AbilityController.Use, counterId)
				end
			end)
		else
			pcall(AbilityController.Use, counterId)
		end
	end

	if delaySec <= 0.005 then
		activate()
	else
		task.delay(delaySec, activate)
	end
	return true
end

local function fireSmartRecast(id, targetModel)
	if not isInCombatZone() then return false end
	local char, _, myHrp = getMyParts()
	if not char then return false end

	local cfg = AbilityConfig.Abilities[id] or {}
	local predPoint, predDir = nil, nil
	if targetModel and targetModel.Parent then
		predPoint, predDir = computeSkillAim(id, targetModel, cfg.Startup or 0)
		if predDir then
			faceDirection(predDir, 0)
		end
	end

	if OpenRecasts[id] and os.clock() < OpenRecasts[id] then
		local ok, used = pcall(AbilityController.Use, id)
		if ok and used then
			OpenRecasts[id] = nil
			return true
		end
	end

	local payload = { Id = id }
	if cfg.RecastAim or predPoint then
		payload.Point = predPoint
		payload.Dir = predDir or flatUnit(myHrp.CFrame.LookVector)
		payload.Target = targetModel
	end
	AbilityBridge:FireServer("Recast", payload)
	return true
end

local function isSafeDashSpot(origin, dir, dist)
	local myChar = LocalPlayer.Character
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { myChar }
	params.RespectCanCollide = true
	if workspace:Raycast(origin, dir * (dist * 0.65), params) then
		return false
	end
	local checkPos = origin + dir * dist + Vector3.new(0, 3, 0)
	return raycastGround(checkPos, 28, { myChar }) ~= nil
end

local function isDashReady()
	return (os.clock() - LastDashTime) >= (CombatConfig.Dash.Side.Cooldown + 0.05)
end

local function performSmartDash(escapeDir)
	if not isInCombatZone() or not isDashReady() then return end
	local sideCfg = CombatConfig.Dash.Side
	local char, hum, hrp = getMyParts()
	if not char or CombatShared.Incapacitated(char) then return end

	if char:GetAttribute("Blocking") or ActiveBlock.Active then
		releaseAutoBlock()
		CombatBridge:FireServer("Block", false)
	end

	local baseDir = flatUnit(escapeDir)
	local perp = baseDir:Cross(Vector3.new(0, 1, 0))
	local candidates = { baseDir, -baseDir, perp, -perp }

	local chosenDir = baseDir
	for _, cand in ipairs(candidates) do
		local u = flatUnit(cand)
		if isSafeDashSpot(hrp.Position, u, sideCfg.Distance) then
			chosenDir = u
			break
		end
	end

	LastDashTime = os.clock()

	local att = hrp:FindFirstChild("RootAttachment") or hrp:FindFirstChildOfClass("Attachment")
	if att then
		local lv = Instance.new("LinearVelocity")
		lv.Name = "CombatDrive"
		lv.Attachment0 = att
		lv.RelativeTo = Enum.ActuatorRelativeTo.World
		lv.VelocityConstraintMode = Enum.VelocityConstraintMode.Plane
		lv.PrimaryTangentAxis = Vector3.new(1, 0, 0)
		lv.SecondaryTangentAxis = Vector3.new(0, 0, 1)
		lv.MaxForce = hrp.AssemblyMass * 6000
		local speed = 2 * sideCfg.Distance / sideCfg.Time
		local velVec = chosenDir * speed
		lv.PlaneVelocity = Vector2.new(velVec.X, velVec.Z)
		lv.Parent = hrp

		local startT = os.clock()
		local hb
		hb = RunService.Heartbeat:Connect(function()
			local alpha = (os.clock() - startT) / sideCfg.Time
			if alpha < 1 and lv.Parent and not (char and char:GetAttribute("Ragdolled")) then
				local s = 1 - alpha
				lv.PlaneVelocity = Vector2.new(velVec.X * s, velVec.Z * s)
			else
				hb:Disconnect()
				lv:Destroy()
			end
		end)
	end

	CombatShared.PlayAnimation(hum, "DashRight", 0.05)
	CombatBridge:FireServer("Dash", "Right")
end

local function scheduleDash(escapeDir, delaySec, verifyFn)
	if not Config.AutoDash or not isInCombatZone() then return end
	local function run()
		if not Alive or not Config.AutoDash or not isInCombatZone() then return end
		if verifyFn and not verifyFn() then return end
		performSmartDash(escapeDir)
	end
	if delaySec <= 0.005 then
		run()
	else
		task.delay(delaySec, run)
	end
end

local function performJump()
	if not isInCombatZone() then return end
	local now = os.clock()
	if now - LastJumpTime < 0.32 then return end
	local char, hum = getMyParts()
	if not char or CombatShared.Incapacitated(char) then return end
	if hum.FloorMaterial ~= Enum.Material.Air then
		LastJumpTime = now
		if char:GetAttribute("Blocking") or ActiveBlock.Active then
			releaseAutoBlock()
			CombatBridge:FireServer("Block", false)
		end
		hum.Jump = true
		hum:ChangeState(Enum.HumanoidStateType.Jumping)
	end
end

local function scheduleJump(delaySec, verifyFn)
	if not Config.AutoJump or not isInCombatZone() then return end
	local function run()
		if not Alive or not Config.AutoJump or not isInCombatZone() then return end
		if verifyFn and not verifyFn() then return end
		performJump()
	end
	if delaySec <= 0.005 then
		run()
	else
		task.delay(delaySec, run)
	end
end

local function dodgeCircleHazard(center, radius, delaySec, abilityId, casterModel)
	if not isInCombatZone() then return end
	local _, _, myHrp = getMyParts()
	if not myHrp then return end
	local delta = myHrp.Position - center
	local flatDist = Vector3.new(delta.X, 0, delta.Z).Magnitude
	if flatDist > radius + 3.5 then return end

	if abilityId and tryAutoCounter(abilityId, center, delaySec, ProjectileAbilities[abilityId] == true, flatDist) then
		return
	end

	local rtt = getRTT()
	local lead = Config.BlockLeadMs / 1000
	local unblockable = abilityId and isSkillUnblockable(abilityId) or false
	local wantDash = Config.AutoDash and (unblockable or (abilityId and PreferDashAbilities[abilityId])) and isDashReady()

	local stillIn = function()
		local _, _, h = getMyParts()
		if not h then return false end
		local d = h.Position - center
		return Vector3.new(d.X, 0, d.Z).Magnitude <= radius + 3.5
	end

	if wantDash then
		local esc = flatDist > 0.2 and flatUnit(delta) or Vector3.new(1, 0, 0)
		scheduleDash(esc, delaySec - rtt - 0.14, stillIn)
	elseif not unblockable and Config.AutoBlock then
		local waitT = delaySec - rtt - lead
		local holdT = math.max(0.28, lead + rtt + 0.18)
		scheduleAutoBlock(casterModel, center, waitT, holdT, stillIn)
	end
end

local function dodgeLineHazard(origin, dir, length, halfWidth, delaySec, abilityId, casterModel)
	if not isInCombatZone() then return end
	local _, _, myHrp = getMyParts()
	if not myHrp then return end
	local dUnit = flatUnit(dir)
	local toMe = Vector3.new(myHrp.Position.X - origin.X, 0, myHrp.Position.Z - origin.Z)
	local along = toMe:Dot(dUnit)
	local perpVec = toMe - dUnit * along
	if along < -3 or along > length + 4 or perpVec.Magnitude > halfWidth + 3.5 then return end

	if abilityId and tryAutoCounter(abilityId, origin, delaySec, ProjectileAbilities[abilityId] == true, toMe.Magnitude) then
		return
	end

	local rtt = getRTT()
	local lead = Config.BlockLeadMs / 1000
	local unblockable = abilityId and isSkillUnblockable(abilityId) or false
	local wantDash = Config.AutoDash and (unblockable or (abilityId and PreferDashAbilities[abilityId])) and isDashReady()

	local stillIn = function()
		local _, _, h = getMyParts()
		if not h then return false end
		local tm = Vector3.new(h.Position.X - origin.X, 0, h.Position.Z - origin.Z)
		local al = tm:Dot(dUnit)
		local pv = tm - dUnit * al
		return al >= -3 and al <= length + 4 and pv.Magnitude <= halfWidth + 3.5
	end

	if wantDash then
		local esc = perpVec.Magnitude > 0.2 and flatUnit(perpVec) or dUnit:Cross(Vector3.new(0, 1, 0))
		scheduleDash(esc, delaySec - rtt - 0.14, stillIn)
	elseif not unblockable and Config.AutoBlock then
		local waitT = delaySec - rtt - lead
		local holdT = math.max(0.28, lead + rtt + 0.18)
		scheduleAutoBlock(casterModel, origin, waitT, holdT, stillIn)
	end
end

local function evaluateCastThreat(attacker, id, cfg, dir, remainingStartup)
	local myChar, _, myHrp = getMyParts()
	local aHrp = attacker and attacker:FindFirstChild("HumanoidRootPart")
	if not (myChar and aHrp) then return false end

	local hasThreat = (cfg.Damage or cfg.TickDamage or cfg.HitDamage or cfg.MinDamage or cfg.BlastDamage or cfg.Freeze or cfg.Hold or cfg.Open or TrulyUnblockable[id])
	if not hasThreat then return false end

	local rtt = getRTT()
	local lead = Config.BlockLeadMs / 1000
	local toMe = myHrp.Position - aHrp.Position
	local dist = toMe.Magnitude
	local dUnit = (typeof(dir) == "Vector3" and dir.Magnitude > 0.01) and flatUnit(dir) or flatUnit(aHrp.CFrame.LookVector)

	if cfg.Radius and not cfg.Reach and not cfg.Range and not cfg.Length and not cfg.Ahead then
		if dist <= cfg.Radius + 4 then
			local travel = cfg.WaveSpeed and (dist / cfg.WaveSpeed) or 0
			dodgeCircleHazard(aHrp.Position, cfg.Radius, remainingStartup + travel, id, attacker)
			return true
		end
		return false
	end

	local extraReach = (cfg.Lunge or 0) + (cfg.BlastRadius or 0) + 5
	local reach = (cfg.Range or cfg.Length or cfg.Distance or cfg.Reach or 14) + extraReach
	local halfW = (cfg.Width or (cfg.HitSize and cfg.HitSize.X) or (cfg.Radius and cfg.Radius * 2) or (cfg.BallSize and cfg.BallSize * 2) or 10) * 0.5 + 3.5

	local flatToMe = Vector3.new(toMe.X, 0, toMe.Z)
	local along = flatToMe:Dot(dUnit)
	local perpVec = flatToMe - dUnit * along

	local inPath = (dist <= 11 and reach >= 8) or (along >= -2 and along <= reach and perpVec.Magnitude <= halfW)
	if not inPath then return false end

	local travel = 0
	if cfg.Speed and cfg.Speed > 5 then
		local hitDist = math.max(0, along - (cfg.Radius or cfg.BallSize or 3) - 2)
		travel = hitDist / cfg.Speed
	elseif cfg.WaveSpeed and cfg.WaveSpeed > 5 then
		travel = math.max(0, along / cfg.WaveSpeed)
	end

	local impactTime = math.max(0, remainingStartup) + travel
	local isRanged = ProjectileAbilities[id] == true

	if tryAutoCounter(id, aHrp.Position, impactTime, isRanged, dist) then
		return true
	end

	local unblockable = isSkillUnblockable(id)
	local wantDash = Config.AutoDash and (unblockable or PreferDashAbilities[id]) and isDashReady()

	if wantDash then
		local esc = perpVec.Magnitude > 0.2 and flatUnit(perpVec) or dUnit:Cross(Vector3.new(0, 1, 0))
		scheduleDash(esc, impactTime - rtt - 0.14)
		return true
	elseif not unblockable and Config.AutoBlock then
		local waitT = impactTime - rtt - lead
		local holdT = math.max(0.30, lead + rtt + 0.18)
		if cfg.Duration and (cfg.Hits or cfg.Tick or cfg.TickInterval or cfg.Ticks) then
			holdT = math.min(cfg.Duration + 0.25, 2.6)
		end
		scheduleAutoBlock(attacker, aHrp.Position, waitT, holdT)
		return true
	end

	return false
end

trackConn(AbilityBridge:On("Recast", function(data)
	if typeof(data) == "table" and type(data.Id) == "string" then
		OpenRecasts[data.Id] = os.clock() + (tonumber(data.Window) or 0)
	end
end))

trackConn(AbilityBridge:On("RecastEnd", function(data)
	if typeof(data) == "table" and type(data.Id) == "string" then
		OpenRecasts[data.Id] = nil
	end
end))

trackConn(CombatBridge:On("Dash", function(data)
	if not Config.AutoTurn or not isInCombatZone() then return end
	if typeof(data) ~= "table" or typeof(data.Character) ~= "Instance" then return end
	local attacker = data.Character
	local myChar, _, myHrp = getMyParts()
	if not (myChar and attacker ~= myChar) or isAlly(attacker) then return end

	local aHrp = attacker:FindFirstChild("HumanoidRootPart")
	if not aHrp then return end

	if (aHrp.Position - myHrp.Position).Magnitude <= 30 then
		triggerAntiBackstab(attacker, aHrp.Position, 0.45)
	end
end))

trackConn(CombatBridge:On("Swing", function(data)
	if not isInCombatZone() or typeof(data) ~= "table" then return end
	local attacker = data.Character
	local myChar, _, myHrp = getMyParts()
	if not (myChar and typeof(attacker) == "Instance" and attacker ~= myChar) then return end
	if isAlly(attacker) then return end

	local aHrp = attacker:FindFirstChild("HumanoidRootPart")
	if not aHrp then return end

	local toMe = myHrp.Position - aHrp.Position
	local dist = toMe.Magnitude
	if dist > 20 then return end
	if dist > 16 then
		local lookDot = flatUnit(aHrp.CFrame.LookVector):Dot(flatUnit(toMe))
		if lookDot < 0.25 then return end
	end

	if Config.AutoTurn then
		local myDot = flatUnit(myHrp.CFrame.LookVector):Dot(flatUnit(aHrp.Position - myHrp.Position))
		if myDot < 0.45 then
			triggerAntiBackstab(attacker, aHrp.Position, 0.32)
		end
	end

	if not Config.AutoBlock then return end

	local rtt = getRTT()
	local holdTime = CombatConfig.M1.Startup + rtt * 0.65 + 0.10
	PendingBlockUntil = math.max(PendingBlockUntil, os.clock() + holdTime)
	engageAutoBlockNow(attacker, aHrp.Position, holdTime)
end))

trackConn(AbilityBridge:On("Cast", function(data)
	if not isInCombatZone() then return end
	if typeof(data) ~= "table" or typeof(data.Character) ~= "Instance" then return end
	local attacker = data.Character
	local id = data.Id
	local myChar, _, myHrp = getMyParts()
	if not (myChar and attacker ~= myChar and type(id) == "string") then return end
	if isAlly(attacker) then return end

	local cfg = AbilityConfig.Abilities[id]
	local aHrp = attacker:FindFirstChild("HumanoidRootPart")
	if not (cfg and aHrp) then return end

	if CounterAbilitySet[id] then
		EnemyCounters[attacker] = os.clock() + (cfg.Startup or 0.2) + (cfg.Window or cfg.Duration or 2.5)
	end

	if id == "Medusa" and (Config.AutoBlock or Config.AutoDash or Config.AutoTurn) then
		local dist = (myHrp.Position - aHrp.Position).Magnitude
		if dist <= (cfg.Radius or 28) + 4 then
			local rtt = getRTT()
			local turnDelay = math.max(0, (cfg.Startup or 0.4) - rtt - 0.10)
			task.delay(turnDelay, function()
				if not Alive or not isInCombatZone() then return end
				local _, _, h = getMyParts()
				if h and aHrp.Parent then
					local away = flatUnit(h.Position - aHrp.Position)
					ForceLook.Dir = away
					ForceLook.Until = os.clock() + 0.30
					faceDirection(away, 0)
				end
			end)
		end
		return
	end

	if EffectDrivenAbilities[id] then return end
	if not (Config.AutoBlock or Config.AutoDash or Config.AutoCounter) then return end

	local startup = cfg.Startup or 0.25
	local handled = evaluateCastThreat(attacker, id, cfg, data.Dir, startup)

	ActiveEnemyCasts[attacker] = {
		Id = id,
		Cfg = cfg,
		CastAt = os.clock(),
		Startup = startup,
		Handled = handled,
	}
end))

trackConn(AbilityBridge:On("CastAim", function(data)
	if not isInCombatZone() then return end
	if not (Config.AutoBlock or Config.AutoDash or Config.AutoCounter) then return end
	if typeof(data) ~= "table" or typeof(data.Character) ~= "Instance" then return end

	local entry = ActiveEnemyCasts[data.Character]
	if not entry or entry.Handled then return end

	local elapsed = os.clock() - entry.CastAt
	if elapsed > (entry.Startup + 0.15) then
		ActiveEnemyCasts[data.Character] = nil
		return
	end

	local rem = math.max(0, entry.Startup - elapsed)
	if evaluateCastThreat(data.Character, entry.Id, entry.Cfg, data.Dir, rem) then
		entry.Handled = true
	end
end))

trackConn(AbilityBridge:On("Effect", function(pkt)
	if not isInCombatZone() then return end
	if typeof(pkt) ~= "table" or type(pkt.Id) ~= "string" or type(pkt.Kind) ~= "string" then return end
	local id = pkt.Id
	local kind = pkt.Kind
	local data = pkt.Data or {}
	local cfg = AbilityConfig.Abilities[id]
	if not cfg then return end

	local myChar, _, myHrp = getMyParts()
	local caster = data.Character
	local isMine = (myChar ~= nil and caster == myChar)
	local now = os.clock()

	if isMine and Config.AutoSpellTiming then
		if id == "BlackFlash" and kind == "Window" then
			if not TimingState.BlackFlashFired then
				TimingState.BlackFlashFired = true
				fireSmartRecast("BlackFlash")
			end
			return
		elseif id == "ChargeShot" then
			if kind == "Charge" then
				TimingState.ChargeShotToken += 1
				local tok = TimingState.ChargeShotToken
				local waitT = math.max(0.05, (cfg.MaxCharge or 2.5) - getRTT() + 0.03)
				task.delay(waitT, function()
					if not Alive or not Config.AutoSpellTiming or not isInCombatZone() or TimingState.ChargeShotToken ~= tok then return end
					local target = findBestTarget((cfg.Range or 95) + 15, true, false)
					fireSmartRecast("ChargeShot", target)
				end)
			elseif kind == "Fire" or kind == "Fizzle" then
				TimingState.ChargeShotToken += 1
			end
			return
		elseif id == "Yank" then
			if kind == "Tether" and typeof(data.Target) == "Instance" then
				local pullT = tonumber(data.PullTime) or cfg.PullTime or 0.3
				TimingState.Yank = {
					Target = data.Target,
					ReadyAt = now + math.max(0.03, pullT - getRTT() + 0.02),
					Expire = now + (cfg.UppercutWindow or 0.9),
				}
			elseif kind == "Uppercut" or kind == "Whiff" then
				TimingState.Yank = nil
			end
			return
		elseif id == "TimeBomb" then
			if kind == "Stick" then
				local fuse = tonumber(data.Fuse) or cfg.Window or 8
				TimingState.TimeBomb = {
					Target = (typeof(data.Target) == "Instance") and data.Target or nil,
					Pos = (typeof(data.Position) == "Vector3") and data.Position or nil,
					PlacedAt = now,
					Expire = now + fuse - 0.15,
				}
			elseif kind == "Explode" or kind == "Click" then
				TimingState.TimeBomb = nil
			end
			return
		elseif id == "Burrow" then
			if kind == "Dive" then
				TimingState.Burrow = { StartedAt = now, Expire = now + (tonumber(data.Duration) or cfg.Duration or 3) - 0.15 }
			elseif kind == "Emerge" then
				TimingState.Burrow = nil
			end
			return
		elseif id == "ShadowAmbush" then
			if kind == "Hidden" and typeof(data.Position) == "Vector3" then
				TimingState.ShadowAmbush = { Pos = data.Position, PlacedAt = now, Expire = now + (tonumber(data.Duration) or cfg.Window or 12) - 0.2 }
			elseif kind == "Blink" then
				TimingState.ShadowAmbush = nil
			end
			return
		elseif id == "IceBlock" then
			if kind == "On" then
				TimingState.IceBlock = { StartedAt = now, Expire = now + (tonumber(data.Duration) or cfg.Duration or 3) - 0.15 }
			elseif kind == "Off" then
				TimingState.IceBlock = nil
			end
			return
		elseif id == "Asteroids" then
			if kind == "Orbit" then
				TimingState.Asteroids = { Left = tonumber(data.Rocks) or cfg.Rocks or 4, NextShot = now + 0.30, Expire = now + (tonumber(data.Duration) or cfg.Duration or 8) - 0.2 }
			elseif kind == "End" then
				TimingState.Asteroids = nil
			end
			return
		elseif id == "Guardian" then
			if kind == "On" then
				TimingState.Guardian = { SwingsLeft = cfg.Swings or 3, NextSwing = now + 0.25, Expire = now + (tonumber(data.Duration) or cfg.Duration or 10) - 0.25 }
			elseif kind == "Off" then
				TimingState.Guardian = nil
			end
			return
		elseif id == "Awakening" then
			if kind == "On" then
				TimingState.Awakening = { Expire = now + (tonumber(data.Duration) or cfg.Duration or 12), Fired = false }
			elseif kind == "Off" or kind == "Rush" then
				TimingState.Awakening = nil
			end
			return
		end
	end

	if id == "RockDome" and Config.AutoSpellTiming then
		if kind == "Raise" and typeof(data.Position) == "Vector3" and myHrp and (myHrp.Position - data.Position).Magnitude < 6 then
			TimingState.RockDome = { Pos = data.Position, StartedAt = now, Expire = now + (cfg.Duration or 5) - 0.2 }
			return
		elseif kind == "Break" and TimingState.RockDome and typeof(data.Position) == "Vector3" and (TimingState.RockDome.Pos - data.Position).Magnitude < 6 then
			TimingState.RockDome = nil
			return
		end
	end

	if CounterAbilitySet[id] and typeof(caster) == "Instance" and caster ~= myChar then
		if kind == "Brace" or kind == "On" or kind == "Start" or kind == "Dive" then
			local dur = tonumber(data.Duration) or tonumber(data.Window) or cfg.Duration or cfg.Window or 3
			EnemyCounters[caster] = now + dur + 0.15
		elseif kind == "Off" or kind == "End" or kind == "Expire" or kind == "Counter" or kind == "Dodge" or kind == "Up" or kind == "Emerge" then
			EnemyCounters[caster] = nil
		end
	end

	if id == "Bluff" then return end
	if typeof(caster) == "Instance" and (caster == myChar or isAlly(caster)) then return end
	if not myHrp then return end

	local rtt = getRTT()

	if TeleportBehindEffects[id] == kind then
		local tpPos = (typeof(data.To) == "Vector3") and data.To or nil
		if id == "Swap" and data.Target == myChar and typeof(data.A) == "Vector3" then
			tpPos = data.A
		elseif id == "PortalPunch" and data.Target == myChar then
			tpPos = myHrp.Position - flatUnit(myHrp.CFrame.LookVector) * 4
		end

		local isNearTp = (tpPos and (tpPos - myHrp.Position).Magnitude <= 22) or (data.Target == myChar)
		if isNearTp then
			triggerAntiBackstab(caster, tpPos, 0.50)

			if id == "TimeSkip" or id == "InstantTransmission" then
				local strikeDelay = cfg.StrikeDelay or cfg.Delay or 0.12
				if not tryAutoCounter(id, tpPos, strikeDelay, false, 4) and Config.AutoBlock then
					engageAutoBlockNow(caster, tpPos, strikeDelay + rtt + 0.22)
				end
			end
		end
	end

	if id == "Spinner" then
		if kind == "Spin" and type(data.Key) == "string" and typeof(data.Position) == "Vector3" then
			ActiveSpinners[data.Key] = {
				Pos = data.Position,
				Length = cfg.Length or 13,
				Spin = cfg.Spin or 2.6,
				Start = now - getOneWayPing(),
				Expire = now + (cfg.Duration or 6) + 0.5,
				LastJump = 0,
			}
		elseif kind == "ZoneEnd" and type(data.Key) == "string" then
			ActiveSpinners[data.Key] = nil
		end
		return
	end

	if Config.AutoJump then
		if id == "IceAge" and kind == "Wave" and typeof(data.Position) == "Vector3" then
			local rad = tonumber(data.Radius) or cfg.Radius or 30
			local dist = (myHrp.Position - data.Position).Magnitude
			if dist <= rad + 4 then
				scheduleJump(dist / (cfg.WaveSpeed or 70) - rtt - 0.12)
			end
			return
		elseif id == "Earthquake" and kind == "Quake" and typeof(data.Position) == "Vector3" then
			local pos = data.Position
			local rings = cfg.Rings or 3
			local step = cfg.RingStep or 9
			local every = cfg.RingEvery or 0.4
			for r = 1, rings do
				local ringR = r * step + 1
				scheduleJump((r - 1) * every - rtt - 0.10, function()
					local _, _, h = getMyParts()
					if not h then return false end
					local d = (h.Position - pos).Magnitude
					return d <= ringR + 3 and d >= (ringR - step - 2)
				end)
			end
			return
		elseif id == "FloorIsLava" and kind == "Lava" and typeof(data.Position) == "Vector3" then
			local pos = data.Position
			local rad = tonumber(data.Radius) or cfg.Radius or 20
			local dur = tonumber(data.Duration) or cfg.Duration or 4
			task.spawn(function()
				local endT = os.clock() + dur
				while Alive and Config.AutoJump and isInCombatZone() and os.clock() < endT do
					local _, _, h = getMyParts()
					if h and (Vector3.new(h.Position.X - pos.X, 0, h.Position.Z - pos.Z)).Magnitude <= rad + 2 then
						performJump()
					end
					task.wait(0.38)
				end
			end)
			return
		elseif id == "ShadowWave" and kind == "Wave" and typeof(data.From) == "Vector3" and typeof(data.Dir) == "Vector3" then
			local dUnit = flatUnit(data.Dir)
			local toMe = Vector3.new(myHrp.Position.X - data.From.X, 0, myHrp.Position.Z - data.From.Z)
			local along = toMe:Dot(dUnit)
			local perp = (toMe - dUnit * along).Magnitude
			if along >= -2 and along <= (cfg.Length or 40) + 4 and perp <= (cfg.Width or 12) * 0.5 + 3 then
				scheduleJump(math.max(0, along) / (cfg.Speed or 45) - rtt - 0.12)
			end
			return
		end
	end

	if not (Config.AutoDash or Config.AutoBlock or Config.AutoCounter) then return end

	if id == "Anvil" and kind == "Lock" and typeof(data.Position) == "Vector3" then
		dodgeCircleHazard(data.Position, (cfg.Radius or 4.5) + 1.5, tonumber(data.Delay) or cfg.Lock or 0.3, id, caster)

	elseif id == "Nuke" and kind == "Lock" and typeof(data.Position) == "Vector3" then
		dodgeCircleHazard(data.Position, tonumber(data.Radius) or cfg.Radius or 34, tonumber(data.Delay) or cfg.AimLock or 0.5, id, caster)

	elseif id == "Airstrike" and kind == "Mark" and type(data.Points) == "table" then
		local baseDelay = tonumber(data.Delay) or cfg.Delay or 1.1
		local rad = cfg.Radius or 8
		local every = cfg.Every or 0.14
		for i, pt in ipairs(data.Points) do
			if typeof(pt) == "Vector3" then
				dodgeCircleHazard(pt, rad, baseDelay + (i - 1) * every, id, caster)
			end
		end

	elseif id == "CrossBomb" and kind == "Bomb" and typeof(data.Position) == "Vector3" then
		local fuse = tonumber(data.Fuse) or cfg.Fuse or 0.9
		local gap = cfg.Gap or 0.6
		local len = cfg.Length or 24
		dodgeCircleHazard(data.Position, len * 0.65, fuse, id, caster)
		dodgeCircleHazard(data.Position, len * 0.65, fuse + gap, id, caster)

	elseif id == "Thunderstorm" and kind == "Warn" and typeof(data.Position) == "Vector3" then
		dodgeCircleHazard(data.Position, cfg.StrikeRadius or 5, tonumber(data.Delay) or cfg.Warn or 0.45, id, caster)

	elseif (id == "Meteor" or id == "Geyser" or id == "GravityCrush" or id == "Sinkhole" or id == "StonePillars") and kind == "Mark" and typeof(data.Position) == "Vector3" then
		dodgeCircleHazard(data.Position, tonumber(data.Radius) or cfg.Radius or 11, tonumber(data.Delay) or cfg.Delay or 0.5, id, caster)

	elseif id == "Graveyard" and kind == "Warn" and typeof(data.Position) == "Vector3" then
		dodgeCircleHazard(data.Position, tonumber(data.Radius) or cfg.Radius or 10, tonumber(data.Delay) or cfg.Warn or 0.35, id, caster)

	elseif id == "FistRain" and kind == "Fist" and typeof(data.Position) == "Vector3" then
		dodgeCircleHazard(data.Position, cfg.HitRadius or 5.5, tonumber(data.Fall) or cfg.Fall or 0.4, id, caster)

	elseif id == "Crusher" and kind == "Walls" and typeof(data.Position) == "Vector3" and typeof(data.Dir) == "Vector3" then
		dodgeCircleHazard(data.Position, math.max(cfg.Gap or 9, cfg.Width or 10), tonumber(data.Delay) or cfg.Delay or 0.7, id, caster)

	elseif id == "GammaRay" and kind == "Warn" and typeof(data.From) == "Vector3" and typeof(data.Dir) == "Vector3" then
		dodgeLineHazard(data.From, data.Dir, cfg.Range or 140, (cfg.Width or 7) * 0.5, tonumber(data.Delay) or cfg.Startup or 1.0, id, caster)

	elseif (id == "WorldSlash" or id == "ThousandCuts") and kind == "Line" and typeof(data.From) == "Vector3" and typeof(data.Dir) == "Vector3" then
		dodgeLineHazard(data.From, data.Dir, tonumber(data.Range) or cfg.Range or 80, (cfg.Width or 10) * 0.5, tonumber(data.Time) or cfg.Startup or 0.5, id, caster)

	elseif (id == "Supernova" or id == "SpiritBomb") and kind == "Throw" and typeof(data.To) == "Vector3" then
		dodgeCircleHazard(data.To, tonumber(data.Radius) or cfg.Radius or 24, tonumber(data.Time) or 0.6, id, caster)

	elseif id == "GiantFist" and kind == "Slam" and typeof(data.To) == "Vector3" then
		dodgeCircleHazard(data.To, tonumber(data.Radius) or cfg.Radius or 20, tonumber(data.Time) or cfg.Drop or 0.3, id, caster)

	elseif id == "BeamBarrage" and kind == "Rain" and typeof(data.To) == "Vector3" then
		dodgeCircleHazard(data.To, tonumber(data.Radius) or cfg.Radius or 16, 0.15, id, caster)

	elseif (id == "GojoRed" and kind == "Orb") or (id == "FireArrow" and kind == "Arrow") then
		if typeof(data.To) == "Vector3" then
			dodgeCircleHazard(data.To, tonumber(data.Radius) or cfg.BlastRadius or 12, tonumber(data.Time) or 0.35, id, caster)
		end

	elseif id == "TableFlip" and kind == "Flip" and typeof(data.From) == "Vector3" and typeof(data.Dir) == "Vector3" then
		dodgeLineHazard(data.From, data.Dir, tonumber(data.Reach) or cfg.Range or 50, (tonumber(data.Width) or cfg.Width or 16) * 0.5, 0.08, id, caster)
	end
end))

computeSkillAim = function(id, targetModel, elapsed)
	local _, _, myHrp = getMyParts()
	if not (myHrp and targetModel) then return nil, nil end

	local cfg = AbilityConfig.Abilities[id] or {}
	local oneWay = getOneWayPing()
	local startupLeft = math.max(0, (cfg.Startup or 0.25) - (elapsed or 0))
	local origin = myHrp.Position + Vector3.new(0, 0.5, 0)

	local predPoint
	if cfg.Speed and not (cfg.WalkSpeed and not cfg.Range) then
		predPoint = solveProjectileIntercept(origin, targetModel, cfg.Speed, startupLeft + oneWay)
	elseif cfg.Delay or cfg.Flight or cfg.Warn then
		local extra = cfg.Delay or cfg.Flight or cfg.Warn or 0
		predPoint = predictPosition(targetModel, startupLeft + extra + oneWay)
	elseif cfg.WaveSpeed then
		predPoint = solveProjectileIntercept(origin, targetModel, cfg.WaveSpeed, startupLeft + oneWay)
	else
		predPoint = predictPosition(targetModel, startupLeft + oneWay)
	end

	if not predPoint then return nil, nil end

	if cfg.Range then
		local delta = predPoint - myHrp.Position
		if delta.Magnitude > cfg.Range then
			predPoint = myHrp.Position + delta.Unit * cfg.Range
		end
	end

	return predPoint, flatUnit(predPoint - myHrp.Position)
end

local OrigFXDash = AbilityFX.Dash
AbilityFX.Dash = function(hrp, velVec, duration)
	if Alive and isInCombatZone() and Config.SkillAutoAim and ActiveSkillCast.Id == "Tackle" and os.clock() <= ActiveSkillCast.Until and ActiveSkillCast.Dir then
		local _, _, myHrp = getMyParts()
		if hrp == myHrp and typeof(velVec) == "Vector3" and velVec.Magnitude > 1 then
			velVec = ActiveSkillCast.Dir * velVec.Magnitude
		end
	end
	return OrigFXDash(hrp, velVec, duration)
end

local OrigAbilityFireServer = AbilityBridge.FireServer

AbilityBridge.FireServer = function(self, topic, payload, ...)
	if Alive and isInCombatZone() and type(payload) == "table" then
		if topic == "Use" and payload.Id == "BlackFlash" and Config.AutoSpellTiming then
			TimingState.BlackFlashToken += 1
			TimingState.BlackFlashFired = false
			local tok = TimingState.BlackFlashToken
			local bfCfg = AbilityConfig.Abilities.BlackFlash
			local predDelay = ((bfCfg and bfCfg.Startup or 0.55) - (bfCfg and bfCfg.Window or 0.20)) + 0.035
			task.delay(predDelay, function()
				if not Alive or not Config.AutoSpellTiming or not isInCombatZone() then return end
				if TimingState.BlackFlashToken ~= tok or TimingState.BlackFlashFired then return end
				local c = LocalPlayer.Character
				if c and not c:GetAttribute("Ragdolled") then
					TimingState.BlackFlashFired = true
					fireSmartRecast("BlackFlash")
				end
			end)
		end

		if Config.SkillAutoAim then
			if topic == "Use" and type(payload.Id) == "string" then
				local id = payload.Id
				if not NoAutoAimAbilities[id] then
					local cfg = AbilityConfig.Abilities[id] or {}
					local searchRange = math.max(cfg.Range or cfg.Length or cfg.Distance or cfg.Reach or 30, 35)
					if cfg.Radius and cfg.Radius > searchRange then
						searchRange = cfg.Radius + 15
					end
					searchRange = math.min(searchRange + 25, 220)

					local target = findBestTarget(searchRange, true, false)
					if target then
						local predPoint, predDir = computeSkillAim(id, target, 0)
						if predPoint and predDir then
							payload.Dir = predDir
							if payload.Point ~= nil or cfg.Aim == "Mouse" or cfg.Aim == "Track" then
								payload.Point = predPoint
								payload.Target = target
							end

							faceDirection(predDir, 0)

							local lockDur = (cfg.CastTime or cfg.Startup or 0.35) + (cfg.Stream or 0) + 0.15
							ActiveSkillCast.Id = id
							ActiveSkillCast.StartedAt = os.clock()
							ActiveSkillCast.Until = os.clock() + lockDur
							ActiveSkillCast.Target = target
							ActiveSkillCast.Dir = predDir

							if payload.Point ~= nil then
								AbilityFX.Lock = {
									Target = target,
									Until = ActiveSkillCast.Until,
								}
							end
						end
					end
				end
			elseif topic == "Aim" then
				if ActiveSkillCast.Id and os.clock() <= ActiveSkillCast.Until and ActiveSkillCast.Target and ActiveSkillCast.Target.Parent then
					local elapsed = os.clock() - ActiveSkillCast.StartedAt
					local predPoint, predDir = computeSkillAim(ActiveSkillCast.Id, ActiveSkillCast.Target, elapsed)
					if predPoint and predDir then
						ActiveSkillCast.Dir = predDir
						if payload.Point ~= nil then payload.Point = predPoint end
						if payload.Dir ~= nil then payload.Dir = predDir end
						if payload.Target ~= nil or payload.Point ~= nil then
							payload.Target = ActiveSkillCast.Target
						end
						faceDirection(predDir, 0)
					end
				end
			elseif topic == "Recast" and type(payload.Id) == "string" then
				local id = payload.Id
				local cfg = AbilityConfig.Abilities[id] or {}
				if cfg.RecastAim or payload.Point ~= nil or payload.Dir ~= nil or id == "PortalJabs" then
					local range = math.min((cfg.Range or 70) + 20, 180)
					local target = findBestTarget(range, true, false)
					if target then
						local predPoint, predDir = computeSkillAim(id, target, cfg.Startup or 0)
						if predPoint and predDir then
							payload.Point = predPoint
							payload.Dir = predDir
							payload.Target = target
							faceDirection(predDir, 0)
						end
					end
				end
			end
		end
	end

	return OrigAbilityFireServer(self, topic, payload, ...)
end

local OrigCombatFireServer = CombatBridge.FireServer

CombatBridge.FireServer = function(self, topic, payload, ...)
	if Alive and isInCombatZone() and Config.ManualPunchAim and topic == "M1" then
		local target = findBestTarget(CombatConfig.M1.Reach + 4, true, true)
		if target then
			ActiveManualAim.Target = target
			ActiveManualAim.Until = os.clock() + CombatConfig.M1.Startup + 0.10 + getOneWayPing()
			if Config.ManualSmoothing <= 0.001 then
				local _, _, myHrp = getMyParts()
				local pred = predictPosition(target, CombatConfig.M1.Startup + getOneWayPing())
				if myHrp and pred then
					faceDirection(pred - myHrp.Position, 0)
				end
			end
		end
	end
	return OrigCombatFireServer(self, topic, payload, ...)
end

trackConn(UserInputService.InputBegan:Connect(function(input, gp)
	if gp then return end
	if input.KeyCode == Enum.KeyCode.F or input.KeyCode == Enum.KeyCode.ButtonL2 then
		ManualBlockHeld = true
	end
end))

trackConn(UserInputService.InputEnded:Connect(function(input)
	if input.KeyCode == Enum.KeyCode.F or input.KeyCode == Enum.KeyCode.ButtonL2 then
		ManualBlockHeld = false
	end
end))

local RENDER_BIND = "CraftHubAimStep"
RunService:BindToRenderStep(RENDER_BIND, Enum.RenderPriority.Camera.Value + 4, function(dt)
	if not Alive then return end
	local inZone = isInCombatZone()
	if not inZone then
		if WasInCombatZone then
			WasInCombatZone = false
			resetCombatState()
		end
		return
	end
	WasInCombatZone = true

	local now = os.clock()
	local myChar, _, myHrp = getMyParts()
	if not myChar then return end

	if ForceLook.Dir and now < ForceLook.Until then
		faceDirection(ForceLook.Dir, 0, dt)
		return
	end

	if ActiveBlock.Active and now < ActiveBlock.Until and not CombatShared.Incapacitated(myChar) then
		local lookPos = ActiveBlock.FacePos
		if ActiveBlock.FaceTarget and ActiveBlock.FaceTarget.Parent then
			local tHrp = ActiveBlock.FaceTarget:FindFirstChild("HumanoidRootPart")
			if tHrp then lookPos = tHrp.Position end
		end
		if lookPos then
			faceDirection(lookPos - myHrp.Position, 0, dt)
			return
		end
	end

	if Config.AutoTurn and not CombatShared.Incapacitated(myChar) then
		if now < AntiBackstab.Until then
			local lookPos = AntiBackstab.Point
			if AntiBackstab.Target and AntiBackstab.Target.Parent then
				local tHrp = AntiBackstab.Target:FindFirstChild("HumanoidRootPart")
				if tHrp and (tHrp.Position - myHrp.Position).Magnitude <= 30 then
					lookPos = tHrp.Position
				end
			end
			if lookPos then
				faceDirection(lookPos - myHrp.Position, 0, dt)
				return
			end
		end

		if myChar:GetAttribute("Blocking") == true or ManualBlockHeld then
			local closest = findBestTarget(16, false, false)
			if closest then
				local cHrp = closest:FindFirstChild("HumanoidRootPart")
				if cHrp then
					local toEnemy = flatUnit(cHrp.Position - myHrp.Position)
					local myLook = flatUnit(myHrp.CFrame.LookVector)
					if myLook:Dot(toEnemy) < 0.60 then
						faceDirection(toEnemy, 0, dt)
						return
					end
				end
			end
		end
	end

	if Config.ManualPunchAim and now < ActiveManualAim.Until then
		local t = ActiveManualAim.Target
		if t and isValidTarget(t, Config.TargetDummies) then
			local rem = math.max(0.02, ActiveManualAim.Until - now)
			local pred = predictPosition(t, rem)
			if pred then
				faceDirection(pred - myHrp.Position, Config.ManualSmoothing, dt)
			end
		end
	end

	if Config.SkillAutoAim and ActiveSkillCast.Id and now < ActiveSkillCast.Until then
		local t = ActiveSkillCast.Target
		if t and t.Parent and isValidTarget(t, Config.TargetDummies) then
			local cfg = AbilityConfig.Abilities[ActiveSkillCast.Id] or {}
			if cfg.Aim == "Track" or cfg.Stream or (now - ActiveSkillCast.StartedAt) < (cfg.Startup or 0.2) then
				local _, dir = computeSkillAim(ActiveSkillCast.Id, t, now - ActiveSkillCast.StartedAt)
				if dir then
					ActiveSkillCast.Dir = dir
					faceDirection(dir, 0, dt)
				end
			end
		end
	end
end)

trackConn(RunService.Heartbeat:Connect(function()
	if not Alive or not isInCombatZone() then return end
	local now = os.clock()
	local char, hum, myHrp = getMyParts()
	if not char then return end

	if ActiveBlock.Active then
		if now >= ActiveBlock.Until or not Config.AutoBlock then
			releaseAutoBlock()
		elseif not CombatShared.Incapacitated(char) then
			if char:GetAttribute("Blocking") ~= true and (now - ActiveBlock.LastSend) >= 0.04 then
				ActiveBlock.LastSend = now
				CombatBridge:FireServer("Block", true)
			end
		end
	end

	for m, info in pairs(ActiveEnemyCasts) do
		if not m.Parent or (now - info.CastAt) > (info.Startup + 0.5) then
			ActiveEnemyCasts[m] = nil
		end
	end

	if Config.AutoSpellTiming then
		local yk = TimingState.Yank
		if yk then
			if now > yk.Expire or not (yk.Target and yk.Target.Parent) then
				TimingState.Yank = nil
			else
				local tHrp = yk.Target:FindFirstChild("HumanoidRootPart")
				local reach = (AbilityConfig.Abilities.Yank.UppercutReach or 9)
				if tHrp and (now >= yk.ReadyAt or (tHrp.Position - myHrp.Position).Magnitude <= reach - 1) then
					faceDirection(tHrp.Position - myHrp.Position, 0)
					TimingState.Yank = nil
					fireSmartRecast("Yank", yk.Target)
				end
			end
		end

		local tb = TimingState.TimeBomb
		if tb then
			if now > tb.Expire then
				TimingState.TimeBomb = nil
			elseif now - tb.PlacedAt >= 0.14 then
				local rad = (AbilityConfig.Abilities.TimeBomb.Radius or 9) - 0.8
				if tb.Target and tb.Target.Parent then
					if not tb.Target:GetAttribute("Blocking") and not tb.Target:GetAttribute("Immune") then
						TimingState.TimeBomb = nil
						fireSmartRecast("TimeBomb")
					end
				elseif tb.Pos and hasEnemyNear(tb.Pos, rad, true) then
					TimingState.TimeBomb = nil
					fireSmartRecast("TimeBomb")
				end
			end
		end

		local br = TimingState.Burrow
		if br then
			if now > br.Expire then
				TimingState.Burrow = nil
			elseif now - br.StartedAt >= 0.25 then
				if hasEnemyNear(myHrp.Position, (AbilityConfig.Abilities.Burrow.Radius or 9) - 1.2, true) then
					TimingState.Burrow = nil
					fireSmartRecast("Burrow")
				end
			end
		end

		local rd = TimingState.RockDome
		if rd then
			if now > rd.Expire then
				TimingState.RockDome = nil
			elseif now - rd.StartedAt >= 0.35 then
				if hasEnemyNear(rd.Pos, (AbilityConfig.Abilities.RockDome.BurstRadius or 16) - 2, true) then
					TimingState.RockDome = nil
					fireSmartRecast("RockDome")
				end
			end
		end

		local sa = TimingState.ShadowAmbush
		if sa then
			if now > sa.Expire then
				TimingState.ShadowAmbush = nil
			elseif now - sa.PlacedAt >= 0.20 then
				if hasEnemyNear(sa.Pos, (AbilityConfig.Abilities.ShadowAmbush.Radius or 9) - 1.0, true) then
					TimingState.ShadowAmbush = nil
					fireSmartRecast("ShadowAmbush")
				end
			end
		end

		local ib = TimingState.IceBlock
		if ib then
			if now > ib.Expire then
				TimingState.IceBlock = nil
			elseif now - ib.StartedAt >= 0.35 and hum.Health >= hum.MaxHealth - 1 then
				if hasEnemyNear(myHrp.Position, (AbilityConfig.Abilities.IceBlock.BreakRadius or 9) - 1.0, true) then
					TimingState.IceBlock = nil
					fireSmartRecast("IceBlock")
				end
			end
		end

		local ast = TimingState.Asteroids
		if ast then
			if now > ast.Expire or ast.Left <= 0 then
				TimingState.Asteroids = nil
			elseif now >= ast.NextShot then
				local target = findBestTarget((AbilityConfig.Abilities.Asteroids.Range or 75) - 2, true, true)
				if target then
					ast.Left -= 1
					ast.NextShot = now + 0.28
					fireSmartRecast("Asteroids", target)
				end
			end
		end

		local gd = TimingState.Guardian
		if gd then
			if now > gd.Expire or gd.SwingsLeft <= 0 then
				TimingState.Guardian = nil
			elseif now >= gd.NextSwing then
				local gCfg = AbilityConfig.Abilities.Guardian
				local reach = (gd.SwingsLeft == 1) and (gCfg.SlamReach or 46) or (gCfg.Reach or 36)
				local target = findBestTarget(reach - 2, true, true)
				if target then
					gd.SwingsLeft -= 1
					gd.NextSwing = now + (gCfg.SwingGap or 0.7) + 0.05
					fireSmartRecast("Guardian", target)
				end
			end
		end

		local awk = TimingState.Awakening
		if awk then
			if now > awk.Expire or awk.Fired then
				TimingState.Awakening = nil
			elseif (awk.Expire - now) <= (0.60 + getOneWayPing()) then
				local target = findBestTarget((AbilityConfig.Abilities.Awakening.RushRange or 55) - 2, true, true)
				if target then
					awk.Fired = true
					TimingState.Awakening = nil
					fireSmartRecast("Awakening", target)
				end
			end
		end
	end

	if Config.AutoJump then
		local rtt = getRTT()
		for key, sp in pairs(ActiveSpinners) do
			if now > sp.Expire then
				ActiveSpinners[key] = nil
			else
				local rel = Vector3.new(myHrp.Position.X - sp.Pos.X, 0, myHrp.Position.Z - sp.Pos.Z)
				if rel.Magnitude <= sp.Length + 1.5 and math.abs(myHrp.Position.Y - sp.Pos.Y) < 6 then
					local elapsed = (now - sp.Start) + rtt * 0.5 + 0.10
					local barAngle = elapsed * sp.Spin
					local myAngle = math.atan2(rel.Z, rel.X)
					local diff = ((myAngle - barAngle) % math.pi)
					if diff > math.pi * 0.5 then diff = math.pi - diff end
					if diff < 0.34 and (now - sp.LastJump) > 0.55 then
						sp.LastJump = now
						performJump()
					end
				end
			end
		end
	end

	if not Config.AutoPunch then return end
	if CombatShared.Incapacitated(char) then return end
	if char:GetAttribute("Blocking") or ActiveBlock.Active or ManualBlockHeld or now < PendingBlockUntil then return end
	if ForceLook.Dir and now < ForceLook.Until then return end

	local oneWay = getOneWayPing()
	local m1 = CombatConfig.M1
	local hitboxReach = m1.HitboxOffset + (m1.HitboxSize.Z * 0.5) + 0.8

	local target = findBestTarget(hitboxReach + 3.5, false, true)
	if not target then return end

	local pred = predictPosition(target, m1.Startup + oneWay)
	if not pred then return end

	local myPred = myHrp.Position + Vector3.new(myHrp.AssemblyLinearVelocity.X, 0, myHrp.AssemblyLinearVelocity.Z) * (m1.Startup * 0.6)
	if (pred - myPred).Magnitude <= hitboxReach then
		faceDirection(pred - myHrp.Position, 0)
		ActiveManualAim.Target = target
		ActiveManualAim.Until = now + m1.Startup + 0.08 + oneWay

		if now - LastAutoPunchTime >= 0.08 and not CombatController.IsSwinging() then
			LastAutoPunchTime = now
			CombatController.SetPunchHeld(true)
			task.defer(function()
				CombatController.SetPunchHeld(false)
			end)
		end
	end
end))

local CraftingRunning = false
local UpdateCraftStatus = function(_) end

local function runAutoCraft()
	if CraftingRunning then return end
	CraftingRunning = true

	task.spawn(function()
		DataController.Wait()
		local data = DataController.Data
		if type(data) ~= "table" then
			UpdateCraftStatus("No profile data")
			CraftingRunning = false
			return
		end

		local owned = {}
		if type(data.owned_fundamentals) == "table" then
			for _, f in ipairs(data.owned_fundamentals) do
				owned[f] = true
			end
		end

		local crafted = {}
		if type(data.crafted_abilities) == "table" then
			for _, id in ipairs(data.crafted_abilities) do
				crafted[id] = true
			end
		end

		local queue = {}
		for _, recipe in ipairs(CraftingData.Recipes) do
			if not recipe.Premium and not crafted[recipe.Id] and type(recipe.Parts) == "table" then
				local okParts = true
				for _, part in ipairs(recipe.Parts) do
					if not owned[part] then
						okParts = false
						break
					end
				end
				if okParts then
					table.insert(queue, recipe)
				end
			end
		end

		if #queue == 0 then
			UpdateCraftStatus("Everything available is already crafted")
			CraftingRunning = false
			return
		end

		local done = 0
		for _, recipe in ipairs(queue) do
			if not Alive then break end
			UpdateCraftStatus(string.format("Crafting %d/%d: %s", done + 1, #queue, recipe.Name))

			for _ = 1, 5 do
				local ok, res = pcall(function()
					return CraftingBridge:InvokeServer("Craft", recipe.Id)
				end)
				if ok and type(res) == "table" and res.Ok then
					done += 1
					break
				end
				local reason = (ok and type(res) == "table") and res.Reason or nil
				if reason == "slow_down" then
					task.wait(1.15)
				else
					break
				end
			end

			task.wait(0.35)
		end

		UpdateCraftStatus(string.format("Done: +%d spells", done))
		CraftingRunning = false
	end)
end

task.spawn(function()
	DataController.Wait()
	if DataController.Replica then
		DataController.Replica:ListenToArrayInsert({ "owned_fundamentals" }, function()
			if Alive and Config.AutoCraftLoop then
				task.delay(0.5, runAutoCraft)
			end
		end)
	end
end)

local function getGuiParent()
	if gethui then
		local ok, h = pcall(gethui)
		if ok and h then return h end
	end
	local ok = pcall(function() local _ = CoreGui.Name end)
	if ok then return CoreGui end
	return LocalPlayer:WaitForChild("PlayerGui")
end

local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "CraftHubMenu"
ScreenGui.ResetOnSpawn = false
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.Parent = getGuiParent()

local FULL_HEIGHT = 516
local Main = Instance.new("Frame")
Main.Name = "Main"
Main.Size = UDim2.fromOffset(282, FULL_HEIGHT)
Main.Position = UDim2.new(0, 24, 0.5, -FULL_HEIGHT / 2)
Main.BackgroundColor3 = Color3.fromRGB(18, 18, 22)
Main.BorderSizePixel = 0
Main.Parent = ScreenGui
Instance.new("UICorner", Main).CornerRadius = UDim.new(0, 8)

local mainStroke = Instance.new("UIStroke")
mainStroke.Color = Color3.fromRGB(62, 62, 74)
mainStroke.Thickness = 1.4
mainStroke.Parent = Main

local Header = Instance.new("Frame")
Header.Size = UDim2.new(1, 0, 0, 32)
Header.BackgroundColor3 = Color3.fromRGB(26, 26, 32)
Header.BorderSizePixel = 0
Header.Parent = Main
Instance.new("UICorner", Header).CornerRadius = UDim.new(0, 8)

local Title = Instance.new("TextLabel")
Title.BackgroundTransparency = 1
Title.Position = UDim2.fromOffset(10, 0)
Title.Size = UDim2.new(1, -140, 1, 0)
Title.Font = Enum.Font.GothamBold
Title.TextSize = 12
Title.TextColor3 = Color3.fromRGB(235, 235, 240)
Title.TextXAlignment = Enum.TextXAlignment.Left
Title.Text = "COMBAT"
Title.Parent = Header

local ZoneLabel = Instance.new("TextLabel")
ZoneLabel.BackgroundTransparency = 1
ZoneLabel.Position = UDim2.new(1, -150, 0, 0)
ZoneLabel.Size = UDim2.fromOffset(60, 32)
ZoneLabel.Font = Enum.Font.GothamBold
ZoneLabel.TextSize = 10
ZoneLabel.TextColor3 = Color3.fromRGB(220, 130, 120)
ZoneLabel.TextXAlignment = Enum.TextXAlignment.Right
ZoneLabel.Text = "LOBBY"
ZoneLabel.Parent = Header

local PingLabel = Instance.new("TextLabel")
PingLabel.BackgroundTransparency = 1
PingLabel.Position = UDim2.new(1, -88, 0, 0)
PingLabel.Size = UDim2.fromOffset(36, 32)
PingLabel.Font = Enum.Font.GothamMedium
PingLabel.TextSize = 10
PingLabel.TextColor3 = Color3.fromRGB(145, 220, 145)
PingLabel.TextXAlignment = Enum.TextXAlignment.Right
PingLabel.Text = "0ms"
PingLabel.Parent = Header

local MinBtn = Instance.new("TextButton")
MinBtn.Size = UDim2.fromOffset(22, 22)
MinBtn.Position = UDim2.new(1, -48, 0, 5)
MinBtn.BackgroundColor3 = Color3.fromRGB(40, 40, 48)
MinBtn.Font = Enum.Font.GothamBold
MinBtn.TextSize = 13
MinBtn.TextColor3 = Color3.fromRGB(220, 220, 225)
MinBtn.Text = "-"
MinBtn.Parent = Header
Instance.new("UICorner", MinBtn).CornerRadius = UDim.new(0, 5)

local CloseBtn = Instance.new("TextButton")
CloseBtn.Size = UDim2.fromOffset(22, 22)
CloseBtn.Position = UDim2.new(1, -24, 0, 5)
CloseBtn.BackgroundColor3 = Color3.fromRGB(130, 45, 45)
CloseBtn.Font = Enum.Font.GothamBold
CloseBtn.TextSize = 12
CloseBtn.TextColor3 = Color3.fromRGB(255, 235, 235)
CloseBtn.Text = "X"
CloseBtn.Parent = Header
Instance.new("UICorner", CloseBtn).CornerRadius = UDim.new(0, 5)

local Body = Instance.new("Frame")
Body.BackgroundTransparency = 1
Body.Position = UDim2.fromOffset(10, 38)
Body.Size = UDim2.new(1, -20, 1, -44)
Body.Parent = Main

local Layout = Instance.new("UIListLayout")
Layout.Padding = UDim.new(0, 5)
Layout.SortOrder = Enum.SortOrder.LayoutOrder
Layout.Parent = Body

local function addToggle(labelText, key, order, onChange)
	local btn = Instance.new("TextButton")
	btn.LayoutOrder = order
	btn.Size = UDim2.new(1, 0, 0, 24)
	btn.BackgroundColor3 = Color3.fromRGB(28, 28, 35)
	btn.AutoButtonColor = false
	btn.Text = ""
	btn.Parent = Body
	Instance.new("UICorner", btn).CornerRadius = UDim.new(0, 6)

	local lbl = Instance.new("TextLabel")
	lbl.BackgroundTransparency = 1
	lbl.Position = UDim2.fromOffset(9, 0)
	lbl.Size = UDim2.new(1, -56, 1, 0)
	lbl.Font = Enum.Font.GothamMedium
	lbl.TextSize = 11
	lbl.TextColor3 = Color3.fromRGB(225, 225, 232)
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.Text = labelText
	lbl.Parent = btn

	local pill = Instance.new("TextLabel")
	pill.Size = UDim2.fromOffset(38, 16)
	pill.Position = UDim2.new(1, -44, 0.5, -8)
	pill.Font = Enum.Font.GothamBold
	pill.TextSize = 10
	pill.Parent = btn
	Instance.new("UICorner", pill).CornerRadius = UDim.new(0, 5)

	local function refresh()
		local state = Config[key]
		pill.Text = state and "ON" or "OFF"
		pill.BackgroundColor3 = state and Color3.fromRGB(65, 175, 95) or Color3.fromRGB(58, 58, 68)
		pill.TextColor3 = state and Color3.fromRGB(15, 25, 15) or Color3.fromRGB(180, 180, 190)
	end
	refresh()

	btn.MouseButton1Click:Connect(function()
		Config[key] = not Config[key]
		refresh()
		if onChange then onChange(Config[key]) end
	end)
end

local function addSlider(labelText, key, minV, maxV, order, formatFn)
	local holder = Instance.new("Frame")
	holder.LayoutOrder = order
	holder.Size = UDim2.new(1, 0, 0, 34)
	holder.BackgroundColor3 = Color3.fromRGB(28, 28, 35)
	holder.BorderSizePixel = 0
	holder.Parent = Body
	Instance.new("UICorner", holder).CornerRadius = UDim.new(0, 6)

	local top = Instance.new("TextLabel")
	top.BackgroundTransparency = 1
	top.Position = UDim2.fromOffset(9, 1)
	top.Size = UDim2.new(1, -18, 0, 15)
	top.Font = Enum.Font.GothamMedium
	top.TextSize = 11
	top.TextColor3 = Color3.fromRGB(210, 210, 220)
	top.TextXAlignment = Enum.TextXAlignment.Left
	top.Parent = holder

	local bar = Instance.new("Frame")
	bar.Position = UDim2.fromOffset(9, 20)
	bar.Size = UDim2.new(1, -18, 0, 7)
	bar.BackgroundColor3 = Color3.fromRGB(48, 48, 58)
	bar.BorderSizePixel = 0
	bar.Parent = holder
	Instance.new("UICorner", bar).CornerRadius = UDim.new(0, 4)

	local fill = Instance.new("Frame")
	fill.Size = UDim2.fromScale(0, 1)
	fill.BackgroundColor3 = Color3.fromRGB(105, 165, 255)
	fill.BorderSizePixel = 0
	fill.Parent = bar
	Instance.new("UICorner", fill).CornerRadius = UDim.new(0, 4)

	local function setVal(v)
		v = math.clamp(v, minV, maxV)
		Config[key] = v
		local pct = (v - minV) / (maxV - minV)
		fill.Size = UDim2.fromScale(pct, 1)
		top.Text = labelText .. ": " .. (formatFn and formatFn(v) or string.format("%.2f", v))
	end
	setVal(Config[key])

	local dragging = false
	local function updateFromX(x)
		local rel = math.clamp((x - bar.AbsolutePosition.X) / math.max(1, bar.AbsoluteSize.X), 0, 1)
		setVal(minV + rel * (maxV - minV))
	end

	bar.InputBegan:Connect(function(inp)
		if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			updateFromX(inp.Position.X)
		end
	end)
	trackConn(UserInputService.InputChanged:Connect(function(inp)
		if dragging and (inp.UserInputType == Enum.UserInputType.MouseMovement or inp.UserInputType == Enum.UserInputType.Touch) then
			updateFromX(inp.Position.X)
		end
	end))
	trackConn(UserInputService.InputEnded:Connect(function(inp)
		if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
			dragging = false
		end
	end))
end

addToggle("AutoBlock (Instant M1 + Skills)", "AutoBlock", 1, function(state)
	if not state then releaseAutoBlock() end
end)
addSlider("Skill Block Lead", "BlockLeadMs", 40, 220, 2, function(v)
	return string.format("%d ms", math.floor(v + 0.5))
end)
addToggle("AutoCounter (Hotbar)", "AutoCounter", 3)
addToggle("AutoTurn (Anti-Backstab)", "AutoTurn", 4)
addToggle("Skill AutoAim (On Cast)", "SkillAutoAim", 5)
addToggle("AutoPunch (Safe)", "AutoPunch", 6)
addToggle("Manual Punch Aim", "ManualPunchAim", 7)
addSlider("Punch Smoothing", "ManualSmoothing", 0, 1, 8, function(v)
	if v <= 0.02 then return "Instant" end
	return string.format("%.2f", v)
end)
addToggle("AutoDash (Telegraphs)", "AutoDash", 9)
addToggle("AutoJump (Waves/Spinner)", "AutoJump", 10)
addToggle("Auto Spell Timing (All)", "AutoSpellTiming", 11)
addToggle("Target Dummies", "TargetDummies", 12)
addToggle("AutoCraft New", "AutoCraftLoop", 13, function(state)
	if state then runAutoCraft() end
end)

local CraftBtn = Instance.new("TextButton")
CraftBtn.LayoutOrder = 14
CraftBtn.Size = UDim2.new(1, 0, 0, 26)
CraftBtn.BackgroundColor3 = Color3.fromRGB(68, 115, 200)
CraftBtn.Font = Enum.Font.GothamBold
CraftBtn.TextSize = 12
CraftBtn.TextColor3 = Color3.fromRGB(245, 248, 255)
CraftBtn.Text = "AutoCraft All Unlocked"
CraftBtn.Parent = Body
Instance.new("UICorner", CraftBtn).CornerRadius = UDim.new(0, 6)
CraftBtn.MouseButton1Click:Connect(runAutoCraft)

local CraftStatus = Instance.new("TextLabel")
CraftStatus.LayoutOrder = 15
CraftStatus.Size = UDim2.new(1, 0, 0, 16)
CraftStatus.BackgroundTransparency = 1
CraftStatus.Font = Enum.Font.Gotham
CraftStatus.TextSize = 11
CraftStatus.TextColor3 = Color3.fromRGB(165, 165, 178)
CraftStatus.Text = "RightShift — hide menu"
CraftStatus.Parent = Body

UpdateCraftStatus = function(msg)
	if CraftStatus and CraftStatus.Parent then
		CraftStatus.Text = msg
	end
end

local draggingWin = false
local dragStart, startPos
Header.InputBegan:Connect(function(inp)
	if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
		draggingWin = true
		dragStart = inp.Position
		startPos = Main.Position
	end
end)
trackConn(UserInputService.InputChanged:Connect(function(inp)
	if draggingWin and (inp.UserInputType == Enum.UserInputType.MouseMovement or inp.UserInputType == Enum.UserInputType.Touch) then
		local delta = inp.Position - dragStart
		Main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
	end
end))
trackConn(UserInputService.InputEnded:Connect(function(inp)
	if inp.UserInputType == Enum.UserInputType.MouseButton1 or inp.UserInputType == Enum.UserInputType.Touch then
		draggingWin = false
	end
end))

local minimized = false
MinBtn.MouseButton1Click:Connect(function()
	minimized = not minimized
	Body.Visible = not minimized
	Main.Size = minimized and UDim2.fromOffset(282, 32) or UDim2.fromOffset(282, FULL_HEIGHT)
	MinBtn.Text = minimized and "+" or "-"
end)

trackConn(UserInputService.InputBegan:Connect(function(inp, gp)
	if gp then return end
	if inp.KeyCode == Enum.KeyCode.RightShift then
		Main.Visible = not Main.Visible
	end
end))

task.spawn(function()
	while Alive do
		local ms = math.floor(getRTT() * 1000 + 0.5)
		local zone = getCombatZoneName()
		if PingLabel and PingLabel.Parent then
			PingLabel.Text = tostring(ms) .. "ms"
		end
		if ZoneLabel and ZoneLabel.Parent then
			if zone then
				ZoneLabel.Text = zone
				ZoneLabel.TextColor3 = Color3.fromRGB(115, 225, 130)
			else
				ZoneLabel.Text = "LOBBY"
				ZoneLabel.TextColor3 = Color3.fromRGB(220, 125, 115)
			end
		end
		task.wait(0.3)
	end
end)

local function cleanup()
	if not Alive then return end
	Alive = false
	pcall(function()
		RunService:UnbindFromRenderStep(RENDER_BIND)
	end)
	AbilityBridge.FireServer = OrigAbilityFireServer
	CombatBridge.FireServer = OrigCombatFireServer
	AbilityFX.Dash = OrigFXDash
	for _, c in ipairs(Connections) do
		pcall(function() c:Disconnect() end)
	end
	table.clear(Connections)
	table.clear(ActiveSpinners)
	table.clear(EnemyCounters)
	table.clear(ActiveEnemyCasts)
	table.clear(OpenRecasts)
	if ScreenGui then
		pcall(function() ScreenGui:Destroy() end)
	end
end

CloseBtn.MouseButton1Click:Connect(cleanup)
if getgenv then
	getgenv()._CraftHubCleanup = cleanup
end