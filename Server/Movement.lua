local config = require("../Shared/Config")
local driving = require("./Driving")
-- On foot, out of a fight, bots walk with TONGA's navigation (Server/Movement, see Movement/TONGA_SOURCE.txt):
-- Navigator (paths) over Steering (stuck handling, detours, view), LocalNav (corners, crowds), Water, Doors, Windows.
local Clock = require("./Clock")
local Log = require("./Log")
local Perf = require("./Perf")
local Governor = require("./Governor")
local Stats = require("./Stats")
local Navigator = require("./Movement/Navigator")
local Steering = require("./Movement/Steering")
local LocalNav = require("./Movement/LocalNav")
local Water = require("./Movement/Water")
local Doors = require("./Movement/Doors")
local Windows = require("./Movement/Windows")
local BadGoals = require("./Movement/BadGoals")
local Mcoms = require("./Objectives/Mcoms")
local ai = {}
local eye = vector.create(0, 1.4, 0)

local function clearPath(bot)
    if bot.request then NavMesh:CancelPath(bot.request) end
    bot.path, bot.request, bot.route = nil, nil, 0
end

local function horizontal(a, b)
    local dx, dz = a.x - b.x, a.z - b.z
    return math.sqrt(dx * dx + dz * dz)
end

local function markObstacle(me, goal)
    if not NavMesh.MarkObstacle then return end
    local point = me.position
    if goal then
        local dx, dz = goal.x - me.position.x, goal.z - me.position.z
        local length = math.sqrt(dx * dx + dz * dz)
        if length > 0.1 then
            point = vector.create(me.position.x + dx / length * 2, me.position.y, me.position.z + dz / length * 2)
        end
    end
    NavMesh:MarkObstacle(point, config.ObstacleMarkRadius, config.ObstacleMarkTime)
end

-- Only the team an interaction belongs to may press Use for it. Rush orders
-- carry interactTeam (attackers arm, defenders defuse); older orders omit it.
local function canInteract(order, team)
    return order ~= nil and order.interact == true
        and (order.interactTeam == nil or order.interactTeam == team)
end

local function inUseRange(me, order)
    if not canInteract(order, me.team) or me.inVehicle then return false end
    local dx = order.position.x - me.position.x
    local dz = order.position.z - me.position.z
    local dy = order.position.y - me.position.y
    -- BF1 interaction eligibility is a 3D sphere around the interaction entity
    -- (sub_14163D720: squared 3D distance <= use radius squared). Crates on a
    -- table sit 1.2-1.7 m above the bot's feet, so a horizontal check lets the
    -- bot stop just outside that sphere and the native hold never starts.
    local radius = (order.useRadius or 1.85) - 0.05
    return dx * dx + dy * dy + dz * dz < radius * radius
end

function ai.reset(bot)
    if bot.patient then bot.patient:EndRevive(false) end
    clearPath(bot)
    -- TONGA's per-bot state (bot.steer, bot.nav) and this tick's movement (bot.move): as its Bot does for a new life.
    Steering.Reset(bot)
    Navigator.Reset(bot)
    bot.move = {forward = 0, strafe = 0, sprint = false, jump = false, crouch = false, prone = false}
    bot.previous, bot.target, bot.patient, bot.flag = nil, nil, nil, nil
    bot.scan, bot.pitch, bot.recover, bot.reloadAt = 0, 0, 0, 0
    bot.busy, bot.ammo, bot.reserve, bot.origin = false, nil, nil, nil
    bot.visible, bot.rescue, bot.car, bot.boarded = false, false, nil, false
    bot.provider, bot.supplyAt, bot.driverless = nil, 0, nil
    bot.tankGoal = nil
    bot.useId, bot.useUntil = nil, 0
    bot.useSide, bot.useAngleAt, bot.useOrder = nil, nil, nil
    bot.progressPos, bot.progressAt, bot.stuckCount = nil, nil, 0
    bot.bargeState, bot.bargePoint, bot.bargeUntil = nil, nil, 0
    bot.depot, bot.magazine = nil, 0
    bot.fallStart, bot.fallAt = nil, nil
    bot.reverseUntil, bot.escapeTurn, bot.driveStart = 0, nil, nil
    bot.driveTime, bot.driveReverses = 0, 0
    bot.avoidVehicle, bot.avoidUntil = nil, 0
    bot.flightBaseY, bot.lastY, bot.vy, bot.airTurn = nil, nil, 0, nil
    bot.airInside, bot.airCeil, bot.airBandAt, bot.airCenterLogged = nil, nil, 0, nil
    bot.airHeading, bot.airYawRate = nil, 0
    bot.boatHeading, bot.boatYawRate, bot.boatGoal, bot.boatGoalBest, bot.boatGoalAt = nil, 0, nil, nil, nil
    bot.boatExitGoal, bot.boatExitBest, bot.boatExitAt = nil, nil, 0
    bot.airTraceAt, bot.airFightTraceAt, bot.airOnGround, bot.airSpeed = nil, nil, nil, 0
    bot.chuteUntil, bot.chutePulseUntil, bot.chuteNext = nil, nil, nil
    bot.vehicleInput = nil
    bot.vehNudge = nil
    bot.safe, bot.returning, bot.inner = nil, false, nil
    driving.reset(bot)
end

function ai.log(...)
    if not config.Debug then return end
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    print("info", "[Bots] " .. table.concat(parts, " "))
end

-- Why on-foot bots get stuck (debug only): each stuck check is classified at that moment, and a summary is logged every
-- 30 s. no-path / pending: walking straight at the goal without a route (bot logic); grid-blocked: the grid itself says
-- the next waypoint isn't straight ahead (off the route or a cut corner); grid-clear-ray-hit: the grid says clear but a
-- knee or chest ray hits something within 2 m (the grid is wrong there); clear: both clear and still no movement.
local stuck = {counts = {}, checks = 0, total = 0, examples = 0, nextLog = 0}

local function classifyStuck(bot, me)
    local nav = bot.nav
    local waypoint = nav and nav.path[nav.index]
    local kind
    if not waypoint then
        kind = nav and nav.request ~= 0 and "pending" or "no-path"
    elseif not NavMesh:CanGoStraight(me.position, waypoint) then
        kind = "grid-blocked"
    else
        local flat = vector.create(waypoint.x - me.position.x, 0, waypoint.z - me.position.z)
        local length = vector.magnitude(flat)
        local hit = false
        if length > 0.1 then
            local reach = flat / length * math.min(2, length)
            for _, height in {0.5, 1.2} do
                local from = me.position + vector.create(0, height, 0)
                if RaycastManager:Raycast(from, from + reach) then hit = true end
            end
        end
        kind = hit and "grid-clear-ray-hit" or "clear"
    end
    stuck.counts[kind] = (stuck.counts[kind] or 0) + 1
    stuck.total += 1
    if stuck.examples < 12 then
        stuck.examples += 1
        local snapped = NavMesh:Snap(me.position)
        ai.log(string.format("stuck %s at %.1f %.1f %.1f waypoint %s path %s %d/%d on-grid %s", kind,
            me.position.x, me.position.y, me.position.z,
            waypoint and string.format("%.1f %.1f %.1f (%.1f m)", waypoint.x, waypoint.y, waypoint.z,
                vector.magnitude(waypoint - me.position)) or "-",
            tostring(nav and nav.status), nav and nav.index or 0, nav and #nav.path or 0,
            snapped and string.format("%.1f m", vector.magnitude(snapped - me.position)) or "no"))
    end
end

local function stuckSummary(now)
    if now < stuck.nextLog then return end
    stuck.nextLog = now + 30
    if stuck.checks == 0 then return end
    local parts = {}
    for kind, count in stuck.counts do table.insert(parts, kind .. "=" .. count) end
    table.sort(parts)
    ai.log(string.format("stuck summary %d of %d on-foot checks (%.0f%%): %s", stuck.total, stuck.checks,
        100 * stuck.total / stuck.checks, table.concat(parts, " ")))
end

local function matches(name, patterns)
    for _, pattern in patterns do
        if string.find(name, pattern, 1, true) then return true end
    end
    return false
end

function ai.isBehemoth(name)
    return type(name) == "string" and matches(name, config.BehemothVehicles)
end

-- Classify a vehicle asset as "ground", "boat", "aircraft", "train" or
-- "horse". Special kinds are matched first so a shared fragment cannot
-- shadow their kind.
local kindByName = {} -- vehicle name -> kind (false: none); the config lists don't change while the plugin runs

local function vehicleKindOf(name)
    if matches(name, config.AircraftVehicles) then return "aircraft" end
    if matches(name, config.BoatVehicles) then return "boat" end
    if matches(name, config.TrainVehicles) then return "train" end
    if matches(name, config.HorseVehicles) then return "horse" end
    if not matches(name, config.NotGround) and matches(name, config.GroundVehicles) then
        return "ground"
    end
    return nil
end

function ai.vehicleKind(name)
    if type(name) ~= "string" then return nil end
    local kind = kindByName[name]
    if kind == nil then
        kind = vehicleKindOf(name) or false
        kindByName[name] = kind
    end
    return kind or nil
end

function ai.vehicleEnabled(kind, name)
    if not config.Vehicles then return false end
    if name and ai.isBehemoth(name) and config.Behemoths == false then return false end
    if kind == "ground" then return true end
    if kind == "boat" then return config.Boats ~= false end
    if kind == "aircraft" then return config.Aircraft ~= false end
    if kind == "train" then return config.Behemoths ~= false end
    if kind == "horse" then return config.Horses ~= false end
    return false
end

function ai.isGround(name)
    return ai.vehicleKind(name) == "ground"
end

function ai.isBoat(name)
    return ai.vehicleKind(name) == "boat"
end

function ai.isAircraft(name)
    return ai.vehicleKind(name) == "aircraft"
end

function ai.isTrain(name)
    return ai.vehicleKind(name) == "train"
end

function ai.isHorse(name)
    return ai.vehicleKind(name) == "horse"
end

local function controlledKind(me)
    -- (Cached on the snapshot row, new each tick: player.vehicle and its type are native reads.)
    if me.kind then return me.kind end
    local v = me.player and me.player.vehicle
    local kind = "ground" -- (some test and early-spawn snapshots have no vehicle asset name yet)
    if v and v.controllableType ~= nil then
        kind = ai.vehicleKind(v.controllableType) or "other"
    end
    me.kind = kind
    return kind
end

-- Aircraft: BF1 answers negative EIAPitch by raising the nose. Air Assault
-- spawns planes on the airfield, so the controller first rolls level with full
-- throttle until rotate speed, then climbs to a floor that respects the
-- terrain below and 120 m ahead (a target chase may never dive below it).
local MIN_AGL, AHEAD_AGL = 85, 130
local ROTATE_SPEED, LIFT_AGL = 24, 8
local NEAR_LOOK, FAR_LOOK = 160, 340

local function groundHit(from, to)
    local hit = RaycastManager:Raycast(from, to, nil, 0.999)
    if type(hit) == "table" and hit.position then return hit.position.y end
    return nil
end

-- Start 8 m below the plane so the ray does not hit its own hull; near the
-- ground (takeoff roll) fall back to a short ray just below the wheels.
local function groundBelow(position)
    local y = groundHit(position + vector.create(0, -8, 0), position - vector.create(0, 1000, 0))
    if y then return y end
    return groundHit(position + vector.create(0, 0.5, 0), position - vector.create(0, 9, 0))
end

-- Look-ahead samples are hundreds of metres away horizontally, so they cannot
-- hit the plane; start high above them to measure rising ridges.
local function aheadGroundBelow(position, fx, fz, distance)
    local ahead = vector.create(position.x + fx * distance, position.y, position.z + fz * distance)
    return groundHit(ahead + vector.create(0, 400, 0), ahead - vector.create(0, 1200, 0))
end

local function intercept(me, target)
    -- The primary aircraft machine gun projectile travels at 750 m/s; the target cruises near 52 m/s.
    local lead = math.min(30, horizontal(me.position, target.position) * 0.07)
    return target.position + vector.create(target.fwdX or 0, target.fwdY or 0, target.fwdZ or 0) * lead
end

function ai.aircraftPitch(bot, me, dt, target)
    local position = me.position
    if not bot.flightBaseY then
        bot.flightBaseY = position.y
        bot.lastY, bot.lastX, bot.lastZ = position.y, position.x, position.z
        bot.vy, bot.airSpeed = 0, 0
    end
    local elapsed = dt > 0.001 and dt or 0.03
    -- Heading rate for the aircraft's PD steering (EIAYaw > 0 decreases heading in BF1).
    local heading = math.atan2(me.fwdX or 0, me.fwdZ or 1)
    if bot.airHeading and elapsed > 0 then
        local dh = heading - bot.airHeading
        while dh > math.pi do dh -= 2 * math.pi end
        while dh < -math.pi do dh += 2 * math.pi end
        bot.airYawRate = (bot.airYawRate or 0) * 0.7 + (dh / elapsed) * 0.3
    else
        bot.airYawRate = bot.airYawRate or 0
    end
    bot.airHeading = heading
    local vy = (position.y - (bot.lastY or position.y)) / elapsed
    local dx = position.x - (bot.lastX or position.x)
    local dz = position.z - (bot.lastZ or position.z)
    local groundSpeed = math.sqrt(dx * dx + dz * dz) / elapsed
    bot.vy = (bot.vy or 0) * 0.7 + vy * 0.3
    bot.airSpeed = (bot.airSpeed or 0) * 0.6 + groundSpeed * 0.4
    bot.lastY, bot.lastX, bot.lastZ = position.y, position.x, position.z

    local ground = groundBelow(position)
    local fx, fz = me.fwdX or 0, me.fwdZ or 1
    local flat = math.sqrt(fx * fx + fz * fz)
    if flat > 1e-3 then fx, fz = fx / flat, fz / flat end
    local nearGround = aheadGroundBelow(position, fx, fz, NEAR_LOOK)
    local farGround = aheadGroundBelow(position, fx, fz, FAR_LOOK)
    local agl = ground and math.max(0, position.y - ground) or nil
    local speed = bot.airSpeed or 0

    -- Flight ceiling of the combat area (Air Assault): above it the game counts the pilot as a Deserter. Terrain
    -- clearance floors and target climbs pushed planes over it (Blitz: bots climbed past ~1150 m and deserted).
    -- Probe the vertical band above/below the plane once a second and cap every climb to it.
    local ceiling = nil
    if bot.airBattle and Game and Game.IsOutsideCombatArea then
        if Clock.now >= (bot.airBandAt or 0) then
            bot.airBandAt = Clock.now + 1.0
            local probe = vector.create(position.x, position.y, position.z)
            if Game:IsOutsideCombatArea(probe, me.team) == true then
                local found = nil
                for i = 1, 30 do
                    local y = position.y - i * 20
                    if y <= 0 then break end
                    probe = vector.create(position.x, y, position.z)
                    if Game:IsOutsideCombatArea(probe, me.team) ~= true then found = y; break end
                end
                bot.airCeil = found
            else
                local top = position.y
                for i = 1, 50 do
                    local y = position.y + i * 10
                    probe = vector.create(position.x, y, position.z)
                    if Game:IsOutsideCombatArea(probe, me.team) == true then break end
                    top = y
                end
                -- Keep a generous margin below the highest inside sample: plane inertia and 1 s probe
                -- lag overshot a ceiling set right at the boundary by 20-40 m and triggered Deserter.
                bot.airCeil = top
            end
        end
        ceiling = bot.airCeil
    end

    local desired = bot.flightBaseY + (config.AircraftAltitude or 45)
    if ground then desired = math.max(desired, ground + MIN_AGL) end
    if nearGround then desired = math.max(desired, nearGround + AHEAD_AGL) end
    if farGround then desired = math.max(desired, farGround + AHEAD_AGL + 25) end
    if ceiling then desired = math.min(desired, ceiling - 45) end

    local onGround = agl ~= nil and agl < 4
    bot.airOnGround = onGround and speed < ROTATE_SPEED + 4
    local climb, command, aiming, aimCommand = nil, nil, false, nil
    if onGround and speed < ROTATE_SPEED then
        -- Takeoff roll: full throttle, wings level, no target dive and no
        -- rudder turn. fwdY > 0 means the nose is high, so push it back down.
        climb = 0
        command = math.clamp((me.fwdY or 0) * 1.5, -0.15, 0.15)
    else
        climb = math.clamp((desired - position.y) * 0.25, -7, 9)
        if onGround then climb = math.max(climb, LIFT_AGL) end
        if bot.airBattle and target and target.inVehicle and not bot.returning and (agl or 999) > 35 then
            local point = intercept(me, target)
            local delta = point - position
            local range = math.sqrt(delta.x * delta.x + delta.y * delta.y + delta.z * delta.z)
            local aheadness = me.fwdX * delta.x + me.fwdZ * delta.z
            if range > 55 and range < 500 and aheadness > range * 0.3 then
                local floor = bot.flightBaseY - 30
                if ground then floor = math.max(floor, ground + MIN_AGL + 5) end
                if nearGround then floor = math.max(floor, nearGround + AHEAD_AGL) end
                if farGround then floor = math.max(floor, farGround + AHEAD_AGL + 25) end
                local topAlt = ceiling and math.max(position.y, ceiling - 45) or (desired + 140)
                if floor > topAlt then floor = topAlt end
                local altitude = math.clamp(point.y, floor, topAlt)
                -- Directly drive the nose toward the lead point while a target is ahead. A climbing or diving
                -- target is tracked by the pitch angle error, with terrain floors still clipping the aim point.
                local flatRange = math.max(1, math.sqrt(delta.x * delta.x + delta.z * delta.z))
                local desiredPitch = math.atan2(altitude - position.y, flatRange)
                local currentPitch = math.atan2(me.fwdY or 0, math.max(1e-3, math.sqrt((me.fwdX or 0) ^ 2 + (me.fwdZ or 0) ^ 2)))
                aimCommand = math.clamp(-(desiredPitch - currentPitch) * 8, -1, 1)
                local closing = math.max(35, (speed or 50) * 95 / math.max(range, 55))
                climb = math.clamp((altitude - position.y) * closing / math.max(range, 70), -22, 20)
                aiming = true
            end
        end
        -- Vertical separation from other aircraft: a head-on merge at the same altitude ends in a mid-air collision
        -- for both pilots. Climb above the nearest traffic when it is close and within the same altitude band.
        local threatY, threatDist = nil, math.huge
        if ai.alive then
            for _, row in ipairs(ai.alive) do
                if row.id ~= me.id and row.inVehicle and row.position then
                    local tx, tz = row.position.x - position.x, row.position.z - position.z
                    local hd = math.sqrt(tx * tx + tz * tz)
                    if hd > 3 and hd < 65 and math.abs(row.position.y - position.y) < 12 and hd < threatDist then
                        threatY, threatDist = row.position.y, hd
                    end
                end
            end
        end
        if threatY then
            aiming = false
            local over = threatY + 18
            if ceiling then over = math.min(over, ceiling - 45) end
            climb = math.clamp((over - position.y) * 0.45, -4, 16)
        end
        -- Hard terrain floor: never let a target dive or a lagging altitude
        -- hold fly into the ground. Sample far enough ahead (about 6 s at
        -- cruise speed) for the plane to out-climb a rising ridge. Near the
        -- airspace ceiling these floors must not push the plane out of it.
        local room = not ceiling or position.y < ceiling - 50
        if ground then
            local groundAgl = math.max(0, position.y - ground)
            if groundAgl < MIN_AGL - 10 and room then climb = math.max(climb, 10); aiming = false end
            if groundAgl < 6 then climb = math.max(climb, LIFT_AGL); aiming = false end
            if bot.vy < -1 and position.y + bot.vy * 2.5 < ground + 40 and room then climb = math.max(climb, 14); aiming = false end
        end
        if nearGround and position.y - nearGround < AHEAD_AGL - 10 and room then climb = math.max(climb, 14); aiming = false end
        if farGround and position.y - farGround < AHEAD_AGL + 10 and room then climb = math.max(climb, 14); aiming = false end
        -- Never climb out of the top of the combat area: stay level or descend instead of deserting. The pull-down
        -- must be strong: a slow climb at speed 45 m/s takes ~15 s to reverse and left planes 10-20 m above the
        -- boundary long enough for the Deserter timer (bot 7: climb -3, y still rose 1120 -> 1161).
        if ceiling and position.y >= ceiling - 35 then
            climb = math.min(climb, -12)
            aiming = false
        end
        if aiming and aimCommand then
            command = aimCommand
        else
            command = math.clamp((bot.vy - climb) * 0.07, -0.8, 0.6)
        end
        if ceiling and position.y >= ceiling - 30 then
            command = math.max(command, 0.55)
        end
    end
    if config.Debug and Clock.now >= (bot.airTraceAt or 0) then
        bot.airTraceAt = Clock.now + 2
        local vehicle = me.player and me.player.vehicle
        local dC, outTxt = "-", "-"
        if bot.airCenter then
            dC = string.format("%.0f", math.sqrt((position.x - bot.airCenter.x) ^ 2 + (position.z - bot.airCenter.z) ^ 2))
            outTxt = (Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(position, me.team) == true) and "yes" or "no"
        end
        ai.log("air", me.id, vehicle and vehicle.controllableType or "?",
            string.format("y=%.1f agl=%s spd=%.0f vy=%.1f ground=%s near=%s far=%s desired=%.1f climb=%.1f pitch=%.2f groundRoll=%s dC=%s out=%s",
                position.y, agl and string.format("%.1f", agl) or "-", speed, bot.vy or 0,
                ground and string.format("%.1f", ground) or "-",
                nearGround and string.format("%.1f", nearGround) or "-",
                farGround and string.format("%.1f", farGround) or "-", desired, climb, command,
                tostring(onGround and speed < ROTATE_SPEED), dC, outTxt))
    end
    return command
end

-- Direct steering for boats, aircraft, trains and horses; ground vehicles use
-- Driving.lua's route follower. The input is the same EntryInput object the
-- server applies every frame.
local function vehicleNonGround(bot, me, target, forward, turn, shotClear, now, dt)
    -- Keep one EntryInput for the vehicle seat (as TONGA's Bot does) so held
    -- button actions such as EIAFire are seen as a held trigger, not a new
    -- input object every tick.
    local input, action = bot.vehicleInput, EntryInputActionEnum
    if not input then
        input = EntryInput()
        bot.vehicleInput = input
    end
    local kind = controlledKind(me)
    if kind == "boat" and dt > 0 then
        local heading = math.atan2(me.fwdX or 0, me.fwdZ or 1)
        if bot.boatHeading then
            local dh = heading - bot.boatHeading
            while dh > math.pi do dh -= 2 * math.pi end
            while dh < -math.pi do dh += 2 * math.pi end
            bot.boatYawRate = (bot.boatYawRate or 0) * 0.7 + (dh / dt) * 0.3
        end
        bot.boatHeading = heading
    end
    if config.Debug and kind == "boat" and me.player.controlledEntryId == 0 and Clock.now >= (bot.boatTraceAt or 0) then
        bot.boatTraceAt = Clock.now + 2
        local goal = bot.flag and bot.flag.position or bot.order and bot.order.position
        ai.log("boat", me.id, string.format("x=%.0f y=%.1f z=%.0f forward=%.2f turn=%.2f goalDist=%s visible=%s",
            me.position.x, me.position.y, me.position.z, forward or 0, turn or 0,
            goal and string.format("%.0f", vector.magnitude(goal - me.position)) or "-", tostring(bot.visible)))
    end
    if me.player.controlledEntryId == 0 then
        if kind == "aircraft" then
            local pitch = ai.aircraftPitch(bot, me, dt, target)
            input:SetLevel(action.EIAThrottle, 1)
            -- Keep the rudder neutral during the takeoff roll; once airborne,
            -- steer toward the goal / combat centre / target.
            input:SetLevel(action.EIAYaw, bot.airOnGround and 0 or turn)
            input:SetLevel(action.EIAPitch, pitch)
            input:SetLevel(action.EIARoll, 0)
            input:SetLevel(action.EIABrake, 0)
        else
            local stranded = bot.returning and (kind == "ground" or kind == "horse")
            local progress = bot.driveStart and vector.magnitude(me.position - bot.driveStart) or 0
            if stranded and bot.safe and bot.driveStart then
                progress = horizontal(bot.driveStart, bot.safe) - horizontal(me.position, bot.safe)
            end
            if progress > 2 then bot.driveStart, bot.driveReverses = nil, 0 end
            if not bot.driveStart then bot.driveStart, bot.driveTime = me.position, 0 end
            if now >= bot.reverseUntil and (stranded or forward > 0 or turn ~= 0) then
                bot.driveTime += dt
                if bot.driveTime >= 2 then
                    bot.driveReverses = (bot.driveReverses or 0) + 1
                    if bot.driveReverses >= (stranded and math.min(2, config.StuckBailCount) or config.StuckBailCount) then
                        local stuckVehicle = me.player.vehicle
                        local left = me.player:ExitVehicle() == true
                        ai.log("bail", me.id, kind, bot.driveReverses, left)
                        if left then
                            bot.avoidVehicle = stuckVehicle
                                and (stuckVehicle.uniqueId ~= nil and stuckVehicle.uniqueId or stuckVehicle) or true
                            bot.avoidUntil = now + config.StuckBailCooldown
                            bot.reverseUntil, bot.escapeTurn, bot.driveStart = 0, nil, nil
                            bot.driveTime, bot.driveReverses = 0, 0
                            clearPath(bot)
                            bot.handle.input, bot.boundInput = input, input
                            return
                        end
                    end
                    bot.reverseUntil = now + 2.2
                    bot.escapeTurn = bot.escapeTurn and -bot.escapeTurn or (turn < 0 and -1 or 1)
                    bot.driveStart = nil
                    if kind == "ground" or kind == "horse" then
                        markObstacle(me, target and target.position or nil)
                    end
                    clearPath(bot)
                    bot.route = bot.reverseUntil
                end
            elseif not stranded and not bot.request and not bot.flag then
                bot.driveStart = nil
            end
            local reversing = now < bot.reverseUntil
            if reversing then
                forward, turn = 0, -bot.escapeTurn
            elseif bot.escapeTurn and now < bot.reverseUntil + 1 and not bot.request then
                forward, turn = 0.65, bot.escapeTurn
            end
            input:SetLevel(action.EIAThrottle, forward)
            input:SetLevel(action.EIAYaw, turn)
            input:SetLevel(action.EIABrake, reversing and 1 or 0)
            if kind == "horse" then input:SetLevel(action.EIAJump, reversing and 1 or 0) end
        end
    end
    local fired = false
    if bot.visible and target and shotClear then
        if bot.airBattle and kind == "aircraft" and me.player.controlledEntryId == 0 then
            local diff = intercept(me, target) - me.position
            local axis = vector.create(me.fwdX, me.fwdY or 0, me.fwdZ)
            if vector.dot(axis, diff) > vector.magnitude(diff) * 0.99 then
                input:SetLevel(action.EIAFire, 1)
                fired = true
            end
        else
            local yaw, pitch = me.player:GetVehicleAimAt(target.position + eye)
            if yaw then
                input:SetVehicleAim(yaw, pitch)
                input:SetLevel(action.EIAFire, 1)
                fired = true
            end
        end
    end
    if not fired then input:SetLevel(action.EIAFire, 0) end
    if config.Debug and kind == "aircraft" and Clock.now >= (bot.airFightTraceAt or 0) then
        bot.airFightTraceAt = Clock.now + 2
        local dotText, rangeText = "-", "-"
        if target then
            local diff = intercept(me, target) - me.position
            local length = vector.magnitude(diff)
            local axis = vector.create(me.fwdX, me.fwdY or 0, me.fwdZ)
            dotText = string.format("%.3f", vector.dot(axis, diff) / math.max(length, 1e-3))
            rangeText = string.format("%.0f", length)
        end
        local ammoText = "-"
        if me.player and me.player.vehicle and me.player.vehicle.GetWeaponAmmo then
            local ok, list = pcall(function() return me.player.vehicle:GetWeaponAmmo() end)
            if ok and type(list) == "table" then
                local parts = {}
                for i, w in ipairs(list) do
                    parts[i] = string.format("%s:%s+%s", tostring(w.name), tostring(w.ammo), tostring(w.spare))
                end
                ammoText = table.concat(parts, ",")
            end
        end
        ai.log("airfight", me.id, "tgt", target and target.id or "-", "vis", tostring(bot.visible),
            "fire", tostring(fired), "dot", dotText, "range", rangeText,
            "turn", string.format("%.2f", turn), "fwdY", string.format("%.3f", me.fwdY or 0),
            "hdg", string.format("%.3f", math.atan2(me.fwdX or 0, me.fwdZ or 1)),
            "ammo", ammoText)
    end
    if bot.boundInput ~= input then
        bot.handle.input, bot.boundInput = input, input
    end
end

-- Pick a vehicle bundle for a spawner of the given kind (or ground when the
-- spawner's vehicle is not known yet), falling back to another enabled kind.
function ai.chooseVehicleBundle(bundles, kind)
    if not bundles then return nil end
    if not kind or kind == "unknown" then kind = "ground" end
    local fallback
    for _, name in bundles do
        local k = ai.vehicleKind(name)
        if k and ai.vehicleEnabled(k, name) then
            if k == kind then return name end
            fallback = fallback or name
        end
    end
    return fallback
end

-- Leave a wrecked vehicle, or a gun seat whose vehicle nobody drives.
local function dismount(bot, me, now)
    local player = me.player
    local v = player.vehicle
    if not v or not v.isValid then return false end
    local health, maximum = v.health, v.maxHealth
    local wrecked = health and maximum and maximum > 0 and health / maximum < config.VehicleBailHealth
    -- Air Assault is a pure air battle: a pilot who bails out of a shot-up plane either falls to his death
    -- (SoldierCollision) or lands on the ground away from every aircraft and is out of the round. Staying in the
    -- plane keeps him fighting until it is destroyed; the respawn puts him straight into a new aircraft.
    if wrecked and bot.airBattle and v.controllableType and ai.isAircraft(v.controllableType) then
        wrecked = false
    end
    local stranded = false
    if player.controlledEntryId ~= 0 and v.entryCount and v.entryCount > 0 then
        if v:GetPlayerInEntry(0) then
            bot.driverless = nil
        else
            bot.driverless = bot.driverless or now
            stranded = now - bot.driverless > config.DriverlessExit and ai.isGround(v.controllableType)
        end
    end
    -- Water maps: a boat carries its crew across the harbor but the objectives sit behind quay walls / inland,
    -- where the boat cannot go (HMS_Lance held at 70-90 m or circled). Drop the crew near the objective (or when
    -- the hull stops getting closer for 8 s) so they swim/climb the last stretch and capture on foot.
    local landing = false
    if not wrecked and not stranded and v.controllableType and ai.isBoat(v.controllableType) then
        local goal = (bot.order and bot.order.position) or (bot.flag and bot.flag.position)
        if goal then
            local gx, gz = goal.x - me.position.x, goal.z - me.position.z
            local distance = math.sqrt(gx * gx + gz * gz)
            if not bot.boatExitGoal or vector.magnitude(bot.boatExitGoal - goal) > 12 then
                bot.boatExitGoal, bot.boatExitBest, bot.boatExitAt = goal, distance, now
            elseif distance < (bot.boatExitBest or distance) - 5 then
                bot.boatExitBest, bot.boatExitAt = distance, now
            end
            landing = distance <= 110
                or (now - (bot.boatExitAt or now) > 8 and (bot.boatExitBest or distance) <= 180)
        end
    end
    if not (wrecked or stranded or landing) then return false end
    local left = player:ExitVehicle() == true
    -- A pilot leaving an aircraft in flight is in freefall: pulse the parachute key for a few seconds so the
    -- chute opens (BF1 keeps it open until landing). Without this the pilot died on impact (SoldierCollision).
    if left and v.controllableType and ai.isAircraft(v.controllableType) then
        bot.chuteUntil, bot.chutePulseUntil, bot.chuteNext = now + 4.0, nil, 0
        ai.log("parachute", me.id, v.controllableType, string.format("at y=%.0f", me.position.y))
    end
    ai.log("exit", me.id, wrecked and "wrecked" or landing and "boat-landing" or "driverless", v.controllableType, left)
    return left
end

-- Occupied seats besides the driver's.
function ai.gunners(v, seats)
    local count = 0
    for seat = 1, seats - 1 do
        if v:GetPlayerInEntry(seat) then count += 1 end
    end
    return count
end

-- Board a free seat of a nearby friendly ground vehicle: a gun seat next to
-- a driver, or the driver's seat while the team has few bot drivers.
local function drivers(soldiers, team)
    local count = 0
    for _, row in soldiers do
        if row.inVehicle and row.team == team and row.player and row.player.controlledEntryId == 0 then
            count += 1
        end
    end
    return count
end

local function board(bot, me, vehicles, soldiers, now)
    if not me.player or now < (bot.walkUntil or 0) then return false end
    local crews
    for _, vehicle in vehicles do
        local v = vehicle.entity
        -- On foot only ground vehicles are boarded this way (seats near a base/parked hull). Water maps left foot
        -- bots churning through parked aircraft at the airfield: 55 Halberstadt board/exit loops on MP_Harbor.
        if vehicle.kind == "ground" and (vehicle.team == me.team or vehicle.team == 0) and v.isValid
            and vector.magnitude(vehicle.position - me.position) < config.EnterRange
            and not driving.isAbandoned(v, vehicle.position, now) then
            local driver = v:GetPlayerInEntry(0)
            local last = driver and vehicle.seats - 1 or 0
            if driver and ai.gunners(v, vehicle.seats) >= config.MaxGunners then last = 0 end
            -- Without a driver only the driver's seat is worth taking.
            for seat = driver and 1 or 0, last do
                if seat == 0 and not crews then crews = drivers(soldiers, me.team) end
                if (seat > 0 or crews < config.MaxCrewsPerTeam) and not v:GetPlayerInEntry(seat) then
                    local entered = me.player:EnterVehicle(v, seat) == true
                    ai.log("board", me.id, seat, v.controllableType, entered)
                    return entered
                end
            end
        end
    end
    return false
end

-- Flag transforms can be at the top of the pole, above the grid's ground probe.
function ai.captureGround(position)
    local best
    for _, offset in {vector.create(1.5, 0, 0), vector.create(-1.5, 0, 0), vector.create(0, 0, 1.5)} do
        local start = position + offset
        local hit = RaycastManager:Raycast(start + vector.create(0, 1, 0), start - vector.create(0, 18, 0))
        if hit and hit.normal.y > 0.6 and (not best or hit.position.y < best.y) then
            best = hit.position
        end
    end
    return best or position
end

local function objective(bot, me, flags)
    -- modes.plan assigns the team's current objectives (attack/defend
    -- groups, Frontlines approaches, Rush crates, War Pigeons marker).
    -- Follow that order; the local nearest-flag choice is only a fallback
    -- while no plan exists yet (e.g. right after a level load).
    if bot.order then return bot.order end
    if not flags then return nil end
    local best, score = nil, math.huge
    for _, flag in ipairs(flags) do
        if flag.team ~= me.team or flag.contested then
            local cost = vector.magnitude(flag.position - me.position)
            if flag.contested then cost -= 35 end
            if bot.flag and bot.flag.id == flag.id then cost -= 15 end
            if cost < score then best, score = flag, cost end
        end
    end
    return best
end

-- Approach an eligible teammate. CanSupply only reports eligibility.
local function provider(bot, me, soldiers, now)
    local hurt = me.health and me.maxHealth and me.health < me.maxHealth * 0.45
    local empty = bot.ammo == 0 and bot.reserve == 0
    if me.inVehicle or not me.soldier or not (hurt or empty) then return nil end
    if now >= bot.supplyAt then
        bot.provider, bot.supplyAt = nil, now + 2
        local range = config.SupplyRange
        for _, row in soldiers do
            if row.id ~= me.id and row.team == me.team and row.health ~= 0 and row.soldier and not row.inVehicle then
                local d = vector.magnitude(row.position - me.position)
                if d < range and row.soldier:CanSupply(me.soldier, not empty) == 1 then
                    bot.provider, range = row.id, d
                end
            end
        end
    end
    local row = soldiers[bot.provider]
    if row and row.team == me.team and row.health ~= 0 and not row.inVehicle
        and vector.magnitude(row.position - me.position) <= config.SupplyRange then return row end
    return nil
end

-- A distant or inaccessible destination can occupy the grid for many seconds.
-- On timeout try a nearby stretch of open ground, then route from there.
local function localDrive(me, goal)
    local diff = goal - me.position
    local length = vector.magnitude(diff)
    if length < 6 then return nil end
    local direction = diff / length
    local side = vector.create(-direction.z, 0, direction.x)
    local best, score = nil, 4
    for _, offset in {0, 0.5, -0.5, 1, -1, 2, -2} do
        local axis = vector.normalize(direction + side * offset)
        local point = me.position + axis * math.min(26, length)
        local clear, edge = NavMesh:CanGoStraight(me.position, point, 1)
        local candidate = clear and point or edge
        if candidate then
            local distance = vector.magnitude(candidate - me.position)
            local clearance = distance
            -- A passable centre line can still wedge the hull against a wall.
            local right = vector.create(-axis.z, 0, axis.x) * 1.6
            for _, shift in {right, -right} do
                local wide, limit = NavMesh:CanGoStraight(me.position + shift, candidate + shift, 1)
                if not wide then
                    clearance = math.min(clearance, limit and vector.magnitude(limit - me.position - shift) or 0)
                end
            end
            -- Side probes can start inside a wall. Prefer wide routes but
            -- retain the centre line as a way out of narrow spawn exits.
            local cost = distance * 0.6 + clearance * 0.4 - math.abs(offset) * 3
            if cost > score then
                best, score = candidate, cost
                if clearance >= 25 and offset == 0 then break end
            end
        end
    end
    return best
end

local parkedObstacles, seenVehicles, wrecks, wrecksById = {}, {}, {}, {}

function ai.resetObstacles()
    parkedObstacles, seenVehicles, wrecks, wrecksById = {}, {}, {}, {}
end

local function markHullObstacle(position, forward)
    if not NavMesh or not NavMesh.MarkObstacle then return end
    local fx, fz = 0, 1
    if forward then fx, fz = forward.x, forward.z end
    local length = math.sqrt(fx * fx + fz * fz)
    if length > 0.001 then fx, fz = fx / length, fz / length else fx, fz = 0, 1 end
    for _, along in ipairs({-2, 0, 2}) do
        NavMesh:MarkObstacle(vector.create(position.x + fx * along, position.y, position.z + fz * along),
            config.ObstacleMarkRadius, config.VehicleObstacleTime)
    end
end

local function noteWreck(id, position, forward, now)
    local wreck = wrecksById[id]
    if wreck then
        wreck.position, wreck.forward = position, forward
        wreck.expiresAt = now + config.WreckObstacleTime
        return
    end
    wreck = {id = id, position = position, forward = forward, expiresAt = now + config.WreckObstacleTime}
    wrecksById[id] = wreck
    table.insert(wrecks, wreck)
end

-- Ground vehicles are dynamic obstacles the static navmesh cannot know. Mark
-- empty hulls that have stood still, and fresh wrecks (also after the entity
-- disappeared), so new routes steer around them.
function ai.updateVehicleObstacles(found, now)
    if not config.VehicleObstacles or not NavMesh or not NavMesh.MarkObstacle then return end
    local seen, parked, liveCrewed = {}, {}, {}
    for _, vehicle in ipairs(found or {}) do
        local position = vehicle.position
        if position then
            seen[vehicle.id] = vehicle
            local health = vehicle.health
            local dead = health ~= nil and health <= 0
            if dead then
                noteWreck(vehicle.id, position, vehicle.forward, now)
            elseif not vehicle.empty then
                liveCrewed[#liveCrewed + 1] = position
            end
            if not dead then
                if vehicle.empty then
                    local state = parkedObstacles[vehicle.id]
                    local dx, dz = 0, 0
                    if state then dx, dz = state.x - position.x, state.z - position.z end
                    if not state or dx * dx + dz * dz > 0.25 then
                        state = {x = position.x, z = position.z, since = now}
                    end
                    parked[vehicle.id] = state
                    if now - state.since >= config.ParkedObstacleDelay then
                        markHullObstacle(position, vehicle.forward)
                    end
                end
            end
        end
    end
    for id, old in pairs(seenVehicles) do
        if not seen[id] then
            local health, maximum = old.health, old.maxHealth
            if old.position and ((health ~= nil and health <= 0)
                or (health and maximum and maximum > 0 and health < maximum)) then
                noteWreck(id, old.position, old.forward, now)
            end
        end
    end
    seenVehicles, parkedObstacles = seen, parked
    for i = #wrecks, 1, -1 do
        if now >= wrecks[i].expiresAt then
            wrecksById[wrecks[i].id] = nil
            table.remove(wrecks, i)
        end
    end
    for _, wreck in ipairs(wrecks) do
        local clear = false
        for _, position in ipairs(liveCrewed) do
            if math.abs(position.y - wreck.position.y) < 4 then
                local dx, dz = position.x - wreck.position.x, position.z - wreck.position.z
                if dx * dx + dz * dz < 9 then clear = true; break end
            end
        end
        if not clear then
            NavMesh:MarkObstacle(wreck.position, config.ObstacleMarkRadius, config.VehicleObstacleTime)
        end
    end
end

-- A deployment during a sector load can drop infantry through the world.
-- Ordinary boundary crossings and aircraft must use normal steering instead.
function ai.fellThroughWorld(bot, me, now)
    if me.inVehicle or not bot.returning or not bot.safe then
        bot.fallStart, bot.fallAt = nil, nil
        return false
    end
    if not bot.fallAt or now - bot.fallAt > 4 then
        bot.fallStart, bot.fallAt = me.position.y, now
    end
    return now - bot.fallAt >= 1 and bot.fallStart - me.position.y > 60
        and bot.safe.y - me.position.y > 100
end

local function scan(bot, me, soldiers, now, flags, vehicles)
    -- (Â±25% around the interval, the same on average: bots that started together don't all scan on one tick.)
    bot.scan = now + Governor.ScanInterval() * (0.75 + 0.5 * math.random())
    if me.inVehicle and me.player and dismount(bot, me, now) then return end
    local kind = me.inVehicle and controlledKind(me) or nil
    -- Each weapon property refreshes the native inventory. Sample once per think.
    local component = not me.inVehicle and me.soldier and me.soldier.weaponsComponent
    local weapon = component and component.currentWeapon
    bot.busy, bot.ammo, bot.reserve, bot.origin = false, nil, nil, nil
    if weapon and weapon.isValid then
        bot.busy = weapon.isReloading or weapon.isDoingBoltAction
        bot.ammo = weapon.primaryAmmo
        if bot.ammo and bot.ammo <= 3 then bot.reserve = weapon.secondaryAmmo end
        local origin = weapon:GetShootSpace()
        if origin and vector.magnitude(origin - me.position) < 3 then bot.origin = origin end
    end
    if me.inVehicle then
        local seat = me.player.seatTransform
        if seat then bot.origin = seat.trans end
    end
    local candidates, patient, rescueRange = {}, nil, config.ReviveRange
    local sightChecks = Governor.LosChecks()
    local mePos = me.position
    local mx, my, mz = mePos.x, mePos.y, mePos.z
    -- ai.tick split this tick's snapshot rows by team: the target scan only walks the enemy team instead of every
    -- soldier (O(bots * soldiers) per second: ~63 x 63 rows at 3-4 scans/s). Fallback for ai.update without ai.tick.
    local enemyRows = (me.team == 1 and ai.byTeam and ai.byTeam[2]) or (me.team == 2 and ai.byTeam and ai.byTeam[1])
    if enemyRows then
        for _, row in enemyRows do
            if bot.airBattle and Game and Game.IsOutsideCombatArea and row.position
                and Game:IsOutsideCombatArea(row.position, me.team) == true then continue end
            local rp = row.position
            local dx, dy, dz = rp.x - mx, rp.y - my, rp.z - mz
            local d = math.sqrt(dx * dx + dy * dy + dz * dz)
            local cost = d * (row.id == bot.target and 0.85 or 1)
            if bot.airBattle and me.inVehicle and d > 0 then
                local alignment = (me.fwdX * dx + me.fwdZ * dz) / d
                cost += (1 - alignment) * 170 + math.abs(dy) * 0.6
            end
            local i = #candidates + 1
            while i > 1 and cost < candidates[i-1].cost do i -= 1 end
            if i <= sightChecks then
                table.insert(candidates, i, {row = row, cost = cost, distance = d})
                candidates[sightChecks + 1] = nil
            end
        end
    else
        for _, row in soldiers do
            if row.team ~= me.team and row.team > 0 and row.health ~= 0 then
                if bot.airBattle and Game and Game.IsOutsideCombatArea and row.position
                    and Game:IsOutsideCombatArea(row.position, me.team) == true then continue end
                local rp = row.position
                local dx, dy, dz = rp.x - mx, rp.y - my, rp.z - mz
                local d = math.sqrt(dx * dx + dy * dy + dz * dz)
                local cost = d * (row.id == bot.target and 0.85 or 1)
                if bot.airBattle and me.inVehicle and d > 0 then
                    local alignment = (me.fwdX * dx + me.fwdZ * dz) / d
                    cost += (1 - alignment) * 170 + math.abs(dy) * 0.6
                end
                local i = #candidates + 1
                while i > 1 and cost < candidates[i-1].cost do i -= 1 end
                if i <= sightChecks then
                    table.insert(candidates, i, {row = row, cost = cost, distance = d})
                    candidates[sightChecks + 1] = nil
                end
            end
        end
    end
    if config.Revives and me.soldier and not me.inVehicle then
        local downedRows = ai.downedByTeam and ai.downedByTeam[me.team]
        if downedRows then
            -- Only downed teammates (ai.tick's list): healthy teammates are not scanned at all.
            for _, row in downedRows do
                local rp = row.position
                local dx, dy, dz = rp.x - mx, rp.y - my, rp.z - mz
                local d = math.sqrt(dx * dx + dy * dy + dz * dz)
                -- (Revive funnel for the summary line: downed teammate in range, man-down, revivable by this bot.)
                if d < rescueRange then
                    Stats.Add("reviveInRange")
                    if row.soldier.isInteractiveManDown and not row.soldier.isBeingRevived then
                        Stats.Add("reviveManDown")
                        if me.soldier:CanRevive(row.soldier) == 1 then
                            Stats.Add("reviveCan")
                            patient, rescueRange = row, d
                        end
                    end
                end
            end
        else
            for _, row in soldiers do
                if row.team == me.team and row.health == 0 and row.soldier then
                    local rp = row.position
                    local dx, dy, dz = rp.x - mx, rp.y - my, rp.z - mz
                    local d = math.sqrt(dx * dx + dy * dy + dz * dz)
                    if d < rescueRange then
                        Stats.Add("reviveInRange")
                        if row.soldier.isInteractiveManDown and not row.soldier.isBeingRevived then
                            Stats.Add("reviveManDown")
                            if me.soldier:CanRevive(row.soldier) == 1 then
                                Stats.Add("reviveCan")
                                patient, rescueRange = row, d
                            end
                        end
                    end
                end
            end
        end
    end
    local target, visible = nil, false
    local sight = me.inVehicle and config.VehicleSightRange or config.SightRange
    if bot.airBattle and me.inVehicle then sight = math.max(sight, 360) end
    for _, candidate in candidates do
        if candidate.distance <= sight and not RaycastManager:Raycast(
            bot.origin or me.position + eye, candidate.row.position + eye, nil, 0.97) then
            target, visible = candidate.row, true
            break
        end
    end
    local flag
    local support
    if not visible or (bot.ammo == 0 and bot.reserve == 0) then
        support = not patient and provider(bot, me, soldiers, now) or nil
    end
    if config.Vehicles and not visible and not patient and not support and not me.inVehicle and vehicles then
        if board(bot, me, vehicles, soldiers, now) then
            bot.boarded = true
            bot.scan = now + 1
            return
        end
    end
    local atObjective = inUseRange(me, bot.order)
    -- A terminal can become usable again (e.g. after the other team arms it).
    -- Patrol during the cooldown rather than standing on the same spot.
    if atObjective and (bot.useId ~= bot.order.id or now >= bot.useUntil + 12) then
        bot.useId, bot.useUntil = bot.order.id, now + (bot.order.interactWindow or 6)
    end
    -- A runner must cross the last few metres even when a distant defender
    -- is visible. The partner providing cover continues to engage normally.
    local push = canInteract(bot.order, me.team) and not me.inVehicle
        and not patient and visible and target
        and vector.magnitude(bot.order.position - me.position) < 14
        and vector.magnitude(target.position - me.position) > 5
        and (bot.useId ~= bot.order.id or now < bot.useUntil or now >= bot.useUntil + 12)
    if push or (atObjective and now < bot.useUntil and not patient) then
        visible, target, flag = false, nil, bot.order
    elseif not visible or support then
        visible = false
        target = patient or support
        if not target then flag = objective(bot, me, flags) end
        if flag and flag.interact and flag.id == bot.useId and now >= bot.useUntil and now < bot.useUntil + 12 then
            flag = nil
        end
        if not target and not flag and candidates[1] then target = candidates[1].row end
    end
    if bot.airBattle and me.inVehicle and bot.airCenter and Game and Game.IsOutsideCombatArea then
        -- A rudder turn at full throttle takes several hundred metres. Turn back as soon as the boundary is near,
        -- and steer toward a point that is really inside the combat area: the midpoint of the spawn groups can
        -- itself lie outside (Air Assault maps), which disabled the old return and killed whole formations as
        -- Deserters. Remember our own last inside position as the fallback.
        local pos = me.position
        local outside = Game:IsOutsideCombatArea(pos, me.team) == true
        if config.Debug and not bot.airCenterLogged then
            bot.airCenterLogged = true
            ai.log("air center", me.id, "outside=" .. tostring(Game:IsOutsideCombatArea(bot.airCenter, me.team) == true),
                string.format("dist=%.0f", horizontal(bot.airCenter, pos)))
        end
        local function inside(p)
            return p ~= nil and Game:IsOutsideCombatArea(p, me.team) ~= true
        end
        if not outside then
            local known = bot.airInside
            if not known or horizontal(known, pos) > 60 then bot.airInside = pos end
        end
        local goalPoint = nil
        if inside(bot.airCenter) then
            goalPoint = vector.create(bot.airCenter.x, pos.y, bot.airCenter.z)
        elseif inside(bot.airInside) then
            goalPoint = vector.create(bot.airInside.x, pos.y, bot.airInside.z)
        else
            -- Never been inside yet (spawned out of bounds): search outward for any inside point.
            for r = 100, 900, 100 do
                for k = 0, 11 do
                    local a = k * math.pi / 6
                    local p = vector.create(pos.x + math.cos(a) * r, pos.y, pos.z + math.sin(a) * r)
                    if inside(p) then goalPoint = p; break end
                end
                if goalPoint then break end
            end
        end
        if goalPoint then
            local fx, fz = me.fwdX or 0, me.fwdZ or 0
            local fl = math.sqrt(fx * fx + fz * fz)
            if fl > 1e-3 then fx, fz = fx / fl, fz / fl end
            -- A turn at full rudder takes around 8-10 s (about 450 m at cruise speed), and BF1 starts the Deserter
            -- timer as soon as the hull crosses out: look a full 750 m ahead and only resume fighting when the
            -- whole stretch ahead is back inside.
            local aheadInside = inside(vector.create(pos.x + fx * 750, pos.y, pos.z + fz * 750))
            local distance = horizontal(goalPoint, pos)
            local inbound = (goalPoint.x - pos.x) * fx + (goalPoint.z - pos.z) * fz > 0
            local wasTurning = bot.airTurn
            if outside then
                bot.airTurn = true
            elseif not bot.airTurn then
                if not aheadInside then bot.airTurn = true end
            elseif (inbound and aheadInside) or distance < 250 then
                bot.airTurn = false
            end
            if config.Debug and bot.airTurn ~= wasTurning then
                ai.log("air turn", me.id, bot.airTurn and "back" or "engage", "outside=" .. tostring(outside),
                    string.format("dist=%.0f ahead=%s", distance, tostring(aheadInside)))
            end
            if bot.airTurn then
                bot.safe = goalPoint
                target, visible, flag = nil, false, {id = "airReturn", position = goalPoint, radius = 50}
            end
        end
    elseif me.inVehicle and Game and Game.IsOutsideCombatArea then
        -- Boats, trains and horses steer directly, so keep a last inside point
        -- for them just as the ground vehicle route follower does.
        local outside = Game:IsOutsideCombatArea(me.position, me.team) == true
        if not outside then
            if not bot.safe or horizontal(me.position, bot.safe) > 5 then
                bot.inner, bot.safe = bot.safe, me.position
            end
        elseif not bot.safe or horizontal(me.position, bot.safe) <= 1.5
            or Game:IsOutsideCombatArea(bot.safe, me.team) then
            if bot.inner and not Game:IsOutsideCombatArea(bot.inner, me.team) then
                bot.safe = bot.inner
            elseif bot.order then
                bot.safe = bot.order.position
            else
                for _, row in soldiers do
                    if row.team == me.team and row.health ~= 0 and row.position
                        and not Game:IsOutsideCombatArea(row.position, me.team) then
                        bot.safe = row.position
                        break
                    end
                end
            end
        end
        if outside and bot.safe and horizontal(me.position, bot.safe) > 1.5 then
            target, visible, flag = nil, false, {id = "combatArea", position = bot.safe, radius = 3}
        end
    end
    local returning = ((not bot.airBattle) and me.inVehicle and flag and flag.id == "combatArea") == true
    if returning ~= (bot.returning == true) then clearPath(bot) end
    bot.returning = returning
    local id = target and target.id
    -- On foot the navigator keeps or drops its path itself when the goal changes; this is the vehicle route.
    if me.inVehicle and (visible or bot.target ~= id or (flag and flag.id) ~= (bot.flag and bot.flag.id)) then
        clearPath(bot)
    end
    bot.target, bot.visible, bot.flag, bot.rescue = id, visible, flag, patient ~= nil and patient == target
    local goal = target and target.position or flag and flag.position
    -- An interaction crate sits on a table/counter or inside a room; its centre
    -- snaps to the nearest navmesh node, which can be on a side where the bot
    -- stays just outside the engine's 3D use sphere (e.g. 1.26 m horizontal
    -- with 1.32 m height = 1.83 m > 1.75 m radius). Walk to a point close
    -- around the crate on rotating sides instead, so one side is in reach.
    -- Defenders start on spread bearings; all bots try the next side when a
    -- side did not produce a hold.
    local approach = flag and bot.order and flag == bot.order and flag.interact
        and canInteract(flag, me.team) and not me.inVehicle
    if approach and inUseRange(me, flag) then
        bot.useSide, bot.useAngleAt, bot.useOrder = nil, nil, nil
    elseif approach then
        local hd = horizontal(me.position, flag.position)
        if bot.useOrder ~= flag.id then
            bot.useOrder, bot.useSide, bot.useAngleAt = flag.id, nil, nil
        end
        if hd < 6 then
            if bot.useSide == nil then
                bot.useSide = flag.approachSide or (me.id % 8)
                bot.useAngleAt = now + 4
            elseif now >= bot.useAngleAt then
                bot.useSide = (bot.useSide + 1) % 8
                bot.useAngleAt = now + 4
            end
            local angle = bot.useSide * math.pi / 4
            local dy = flag.position.y - me.position.y
            local radius = flag.useRadius or 1.85
            local maxH = math.sqrt(math.max(radius * radius - dy * dy, 0.09))
            local stand = math.clamp(maxH * 0.55, 0.35, 0.85)
            goal = vector.create(flag.position.x + math.cos(angle) * stand, flag.position.y,
                flag.position.z + math.sin(angle) * stand)
        end
    end
    -- A driver heads for the point of the flag its vehicle can reach (the vehicle layer's islands).
    if goal and flag and not target and me.inVehicle and kind == "ground" and me.player.controlledEntryId == 0 then
        goal = driving.goal(bot, me, goal, now)
    end
    if goal and not (support and vector.magnitude(goal - me.position) <= 3)
        and not (patient and rescueRange <= 2.5) and not (flag and vector.magnitude(goal - me.position) < math.min(flag.radius * 0.55, 7.0))
        -- A driver asks for the next route before this one runs out (a search takes seconds; partial routes end early).
        and not (flag and bot.path and bot.path[(bot.index or 1) + (me.inVehicle and 2 or 0)])
        and not visible and now >= bot.route and not bot.request and NavMesh:IsAvailable()
        and me.inVehicle and kind == "ground" and me.player.controlledEntryId == 0 then
        bot.route = now + 2
        bot.pathStarted = now
        -- A driver's search is priority: it runs first each tick (the grid fallback from an unmapped base would
        -- otherwise queue behind every walking bot's search on the shared tick budget).
        local request = NavMesh:RequestPath(me.position, goal, bot.seed, me.inVehicle == true and not driving.narrow(bot), true, me.team or 0)
        if request ~= 0 then bot.request = request end
    end
end

local function revive(bot, me, target, now)
    local down = target and target.health == 0 and target.soldier
    if not down or not down.isInteractiveManDown or vector.magnitude(target.position - me.position) > 2.5
        or RaycastManager:Raycast(me.position + eye, target.position + vector.create(0, 0.4, 0), nil, 0.97) then
        if bot.patient then ai.reset(bot) end
        return false
    end
    if not bot.patient then
        if not down:BeginRevive(me.player, config.ReviveTime) then
            bot.scan = 0
            return false
        end
        bot.patient, bot.finish = down, now + config.ReviveTime
        Stats.Add("reviveStarted")
        ai.log("revive start", me.id, target.id)
        clearPath(bot)
    elseif not bot.patient.isBeingRevived or (now >= bot.finish and bot.patient:EndRevive(true))
        or now > bot.finish + 1 then
        ai.log("revive end", me.id, target.id, now <= bot.finish + 1)
        if now > bot.finish + 1 then bot.patient:EndRevive(false) end
        bot.patient, bot.scan = nil, 0
    end
    bot.handle.input, bot.boundInput = EntryInput(), nil
    return true
end

-- The view a bot turns with. BF1's infantry reads an absolute view (EntryInputFlags.AuthoritativeAiming): EIAYaw alone
-- turns the weapon aim but not the body. The turn and pitch input is integrated into it each frame, as BF1's client
-- builds it from mouse movement, starting from the soldier's own yaw when the soldier is new.
local VIEW_INPUT_LIMIT = 0.25 -- bot policy, not a BF1 limit (0.25 measured best in the 2026-12-02 TDM A/B)
local VIEW_RADIANS_PER_SECOND = 5
local function view(bot, me, input, turn, pitch, dt)
    local soldier = me.soldier
    if not soldier then return end
    if bot.viewSoldier ~= soldier then
        bot.viewSoldier, bot.viewYaw, bot.viewPitch = soldier, soldier.yaw, 0
    end
    if not bot.viewYaw then return end
    if dt and dt > 0 and dt <= 0.1 then
        local step = dt * VIEW_RADIANS_PER_SECOND
        bot.viewYaw = (bot.viewYaw + math.clamp(turn, -VIEW_INPUT_LIMIT, VIEW_INPUT_LIMIT) * step) % (2 * math.pi)
        bot.viewPitch = math.clamp(bot.viewPitch + math.clamp(pitch, -VIEW_INPUT_LIMIT, VIEW_INPUT_LIMIT) * step,
            -math.pi / 2, math.pi / 2)
    end
    input.flags = EntryInputFlags.AuthoritativeAiming
    input.authoritativeAimingYaw = bot.viewYaw
    input.authoritativeAimingPitch = bot.viewPitch
end

-- Zoom (EIAZoom and the weapon's zoom level) only for a weapon with zoom levels and ammo, and not while reloading,
-- sprinting or jumping: BF1's weapon code drops a zoom it can't use at that moment.
local function zoomLevel(me, zoom, reload, sprint, jump)
    -- (Each weapon property is a native inventory read: none unless it may zoom.)
    if not zoom or reload or sprint or jump then return 0 end
    local components = me.soldier and me.soldier.weaponsComponent
    local weapon = components and components.currentWeapon
    local levels = weapon and weapon.zoomLevels or 0
    local usable = levels > 1 and levels <= 8 and (weapon.primaryAmmo or 0) > 0
    return zoom and usable and not reload and not sprint and not jump and 1 or 0
end

ai.view, ai.zoomLevel = view, zoomLevel

-- One infantry frame as the bot's input (player.input, read by the server each update).
-- steered: TONGA's Steering turned the view this tick (bot.steer.viewYaw / viewPitch), as its Bot:ApplyInput sends it;
-- otherwise the turn and pitch input are integrated here. Either way the other side continues from this view.
-- One level of the bot's on-foot input, sent only when it changed (TONGA's Bot:SetLevel: the input keeps it, and
-- each SetLevel is a native call).
local function setLevel(bot, action, value)
    local sent = bot.sentLevels
    if sent[action] ~= value then
        sent[action] = value
        bot.footInput:SetLevel(action, value)
    end
end

local function submit(bot, me, dt, forward, turn, strafe, pitch, fire, reload, sprint, jump, zoom, crouch, steered, interact)
    -- TONGA's Bot input: one EntryInput per bot, bound to its player once (again after a vehicle's or a revive's).
    if not bot.footInput then bot.footInput, bot.sentLevels = EntryInput(), {} end
    local input, action = bot.footInput, EntryInputActionEnum
    forward, turn, pitch = math.clamp(forward, -1, 1), math.clamp(turn, -1, 1), math.clamp(pitch, -1, 1)
    setLevel(bot, action.EIAThrottle, forward)
    setLevel(bot, action.EIABrake, forward < 0 and -forward or 0)
    setLevel(bot, action.EIAYaw, turn)
    setLevel(bot, action.EIAStrafe, math.clamp(strafe, -1, 1))
    setLevel(bot, action.EIAPitch, pitch)
    setLevel(bot, action.EIAFire, fire and 1 or 0)
    setLevel(bot, action.EIAReload, reload and 1 or 0)
    setLevel(bot, action.EIASprint, sprint and 1 or 0)
    setLevel(bot, action.EIAInteract, interact and 1 or 0)
    setLevel(bot, action.EIAJump, jump and 1 or 0)
    -- As TONGA: the jump key also vaults, and crouch is the short EIAClutch press.
    setLevel(bot, action.EIAVault, jump and 1 or 0)
    setLevel(bot, action.EIAClutch, crouch and 1 or 0)
    -- Parachute after bailing out of an aircraft: EIAToggleParachute pulses (BF1 keeps an opened chute until landing).
    local chute = false
    if bot.chuteUntil and Clock.now < bot.chuteUntil then
        if Clock.now >= (bot.chutePulseUntil or -1) and Clock.now >= (bot.chuteNext or 0) then
            bot.chutePulseUntil, bot.chuteNext = Clock.now + 0.35, Clock.now + 0.6
        end
        chute = Clock.now < (bot.chutePulseUntil or -1)
    end
    setLevel(bot, action.EIAToggleParachute, chute and 1 or 0)
    local zoomed = zoomLevel(me, zoom, reload, sprint, jump)
    setLevel(bot, action.EIAZoom, zoomed)
    if bot.sentZoomLevel ~= zoomed then
        bot.sentZoomLevel = zoomed
        input.zoomLevel = zoomed
    end
    if steered and bot.steer and bot.steer.viewYawKnown then
        bot.viewSoldier, bot.viewYaw, bot.viewPitch = me.soldier, bot.steer.viewYaw, bot.steer.viewPitch
        input.flags = EntryInputFlags.AuthoritativeAiming
        input.authoritativeAimingYaw = bot.viewYaw
        input.authoritativeAimingPitch = bot.viewPitch
    else
        view(bot, me, input, turn, pitch, dt)
        if bot.steer and bot.viewYaw and bot.viewSoldier == me.soldier then
            bot.steer.viewYaw, bot.steer.viewPitch, bot.steer.viewYawKnown = bot.viewYaw, bot.viewPitch, true
        end
    end
    if bot.boundInput ~= input then
        bot.handle.input, bot.boundInput = input, input
    end
end

-- TONGA's Bot:ApplySeparation without its build / melee / cover / order cases: a sidestep away from bodies too close
-- (personal space by context: doorways, streets, fire lines), easing off or stepping back for someone right in front.
local function separate(bot, transform)
    local feet = transform.trans
    local space = LocalNav.SeparationRadius(bot, feet)
    local pushX, pushZ, nearest, yieldAhead = LocalNav.ComputeSeparationPush(bot, feet, space, ai.alive)
    local f, r = transform.forward, transform.right
    local rowF, rowR = math.sqrt(f.x * f.x + f.z * f.z), math.sqrt(r.x * r.x + r.z * r.z)
    if (pushX == 0 and pushZ == 0) or rowF < 1e-3 or rowR < 1e-3 then
        return
    end
    local move = bot.move
    local alongRight = -(pushX * r.x + pushZ * r.z) / rowR
    local alongForward = (pushX * f.x + pushZ * f.z) / rowF
    move.strafe = math.clamp(move.strafe + alongRight * (space > 2.0 and 1.35 or 2.0), -1, 1)
    Stats.Add("separationTicks")
    if alongForward < 0 and yieldAhead and nearest < 1.6 then
        if move.forward > 0 then move.forward = math.max(move.forward + alongForward * 2.0, 0) end
        if nearest < 0.9 then move.forward = math.min(move.forward, -0.5) end
        Stats.Add("separationYields")
    end
end

-- Whether the start of TONGA's view (-atan2(forward.x, forward.z)) matches BF1's replicated soldier.yaw: logged for the
-- first soldiers with Debug (the two must agree, or Steering would turn bots wrong at the start of a life).
local yawChecks = 0

-- A vehicle seat's input: the driver's throttle (negative: reverse, with the brake) and turn (Driving.lua), and the
-- seat's gun at a visible target.
local function vehicle(bot, me, target, forward, turn)
    -- Keep one EntryInput for the seat (as vehicleNonGround does): held vehicle actions (throttle, gear/engine
    -- hand-off in wheeled cars) must persist across ticks instead of arriving as a new input every tick.
    local input, action = bot.vehicleInput, EntryInputActionEnum
    if not input then
        input = EntryInput()
        bot.vehicleInput = input
    end
    if me.player.controlledEntryId == 0 then
        input:SetLevel(action.EIAThrottle, forward)
        input:SetLevel(action.EIABrake, forward < 0 and -forward or 0)
        input:SetLevel(action.EIAYaw, turn)
        -- Wheeled ground vehicle that never moves (Amiens' pre-spawned armored cars stayed at 0.0 m/s for minutes):
        -- try the handbrake twice (releases it if it starts engaged, or restores it) and shift a gear up/down once,
        -- logging what happened. Driving.lua's dead-vehicle check gets the driver out after 12 s if none of it helps.
        local d = bot.drive
        if d and d.hull and not d.hull.tracked and (forward ~= 0 or turn ~= 0) then
            local s = bot.vehNudge
            if not s then
                s = {x = me.position.x, z = me.position.z, since = Clock.now, step = 0, untilAt = 0, action = nil}
                bot.vehNudge = s
            end
            local dx, dz = me.position.x - s.x, me.position.z - s.z
            if dx * dx + dz * dz > 0.36 then
                if s.step > 0 then ai.log("veh nudge moved", me.id, d.name, "after step", s.step) end
                s.x, s.z, s.since, s.step, s.action = me.position.x, me.position.z, Clock.now, 0, nil
            elseif Clock.now - s.since >= 2 and Clock.now >= s.untilAt and s.step < 5 then
                s.step += 1
                s.since, s.untilAt = Clock.now, Clock.now + 0.2
                if s.step <= 2 then s.action = action.EIAHandBrake
                elseif s.step == 3 then s.action = action.EIAGearUp
                elseif s.step == 4 then s.action = action.EIAGearDown
                else s.action = nil end
                ai.log("veh nudge", me.id, d.name, "step", s.step, s.action and "pulse" or "done",
                    string.format("at %.0f %.0f", s.x, s.z))
            end
            if s.action and Clock.now < s.untilAt then input:SetLevel(s.action, 1) end
        elseif bot.vehNudge then
            bot.vehNudge = nil
        end
    end
    if bot.visible and target then
        local yaw, pitch = me.player:GetVehicleAimAt(target.position + eye)
        if yaw then
            input:SetVehicleAim(yaw, pitch)
            input:SetLevel(action.EIAFire, 1)
        else
            input:SetLevel(action.EIAFire, 0)
        end
    else
        input:SetLevel(action.EIAFire, 0)
    end
    bot.handle.input, bot.boundInput = input, input
end

-- The door to barge: the nearest DoorBarge interaction on the level that is
-- available to the bot's team, that the bot stands in front of (the door faces
-- away from it), with its run-up point within reach. The same checks BF1's
-- interaction selector makes (isEnabled, IsEnabledForTeam); the door itself
-- stays native.
local IET_DOOR_BARGE = 5     -- InteractionEntityType
local DOOR_RUN_UP = 1.5      -- metres in front of the door the run-up starts
local DOOR_RANGE = 5         -- the run-up point's furthest distance
-- The level's DoorBarge interactions {entity, at, facing}, refreshed every 10 s (as TONGA's Doors list: one entity
-- pass cost up to 12 ms there); doors don't move, their availability and team are read live.
local doorList, doorListAt = nil, -math.huge

local function bargeDoors(now)
    if doorList and now < doorListAt + 10 then return doorList end
    doorList, doorListAt = {}, now
    local iterator = EntityManager:GetIterator("ServerInteractionEntity")
    local rawDoor = iterator:Next()
    while rawDoor do
        -- Cast to InteractionEntity (IsEnabledForTeam lives on the typed handle)
        -- and to GameInteractionEntityData (Entity.data fields read nil untyped).
        local okDoor, door = pcall(InteractionEntity, rawDoor)
        if okDoor and door and door.isValid then
            local transform = door.transform
            local data = transform and door.data
            if data and GameInteractionEntityData then
                local ok, cast = pcall(GameInteractionEntityData, data)
                if ok and cast then data = cast end
            end
            if data and data.InteractionEntityType == IET_DOOR_BARGE then
                table.insert(doorList, {entity = door, at = transform.trans, facing = transform.forward})
            end
        end
        rawDoor = iterator:Next()
    end
    return doorList
end

local function nearestDoor(me, now)
    if not EntityManager then return nil end
    local px, pz = me.position.x, me.position.z
    local best, bestDistance
    for _, door in bargeDoors(now) do
        local at, facing = door.at, door.facing
        if (at.x - px) * facing.x + (at.z - pz) * facing.z > 0 then
            local ax, az = at.x - DOOR_RUN_UP * facing.x, at.z - DOOR_RUN_UP * facing.z
            local distance = math.sqrt((ax - px) * (ax - px) + (az - pz) * (az - pz))
            if distance <= DOOR_RANGE and (not best or distance < bestDistance)
                and door.entity.isValid and door.entity.isEnabled and door.entity:IsEnabledForTeam(me.team) then
                best, bestDistance = at, distance
            end
        end
    end
    return best
end

-- A teammate right in front of the bot (spawn crowd, doorway queue): the slow progress is traffic, not a door or
-- wall the bot has to barge through. Without this every packed spawn logged "door barge ... no door" and placed
-- obstacle marks in front of the base exits.
local function crowdAhead(me)
    local mates = ai.byTeam and ai.byTeam[me.team]
    if not mates then return false end
    for _, row in ipairs(mates) do
        if row.id ~= me.id and row.position then
            local dx, dz = row.position.x - me.position.x, row.position.z - me.position.z
            if dx * dx + dz * dz < 2.25 and dx * me.fwdX + dz * me.fwdZ > -0.3 then return true end
        end
    end
    return false
end

-- Door barge: a closed door rejects ordinary slow contact and needs the right
-- facing and a run-up. When a DoorBarge interaction is in front of a stuck
-- bot, align to its authored point, back up and
-- sprint in while the native interaction tracking decides whether it opens.
local function doorBarge(bot, me, now, forward, strafe, sprint, jump, crouch)
    local trying = forward > 0.2 or strafe ~= 0
    if not bot.progressPos then
        bot.progressPos, bot.progressAt = me.position, now + config.StuckInterval
    elseif now >= (bot.progressAt or 0) then
        if trying and not bot.bargeState and now > (bot.escapeUntil or 0)
            and horizontal(me.position, bot.progressPos) < config.StuckDistance and not crowdAhead(me) then
            local door = nearestDoor(me, now)
            Log.Limited("door barge", string.format("door barge %s at %.0f %.0f: %s", tostring(bot.handle.name),
                me.position.x, me.position.z, door and string.format("door at %.1f %.1f", door.x, door.z) or "no door"))
            if door then
                bot.bargeState = "align"
                bot.bargeUntil = now + 0.8
                bot.bargePoint = door
            end
            markObstacle(me, bot.flag and bot.flag.position or nil)
            if bot.nav then bot.nav.stuck = true end
        end
        bot.progressPos, bot.progressAt = me.position, now + config.StuckInterval
    end
    if not bot.bargeState then
        return forward, 0, strafe, sprint, jump, crouch, false
    end
    local diff = bot.bargePoint - me.position
    local angle = math.atan2(me.fwdX * diff.z - me.fwdZ * diff.x,
        me.fwdX * diff.x + me.fwdZ * diff.z)
    jump, strafe = false, 0
    local turn = 0
    if bot.bargeState == "align" then
        forward, turn = 0, math.clamp(angle * 2.2, -1, 1)
        if math.abs(angle) < 0.08 or now >= (bot.bargeUntil or 0) then
            bot.bargeState, bot.bargeUntil = "back", now + 0.4
        end
    elseif bot.bargeState == "back" then
        forward, turn = -1, 0
        if now >= (bot.bargeUntil or 0) then
            bot.bargeState, bot.bargeUntil = "run", now + 0.95
        end
    else
        forward, turn = 1, 0
        if now >= (bot.bargeUntil or 0) then
            bot.bargeState, bot.bargePoint, bot.bargeUntil = nil, nil, 0
            bot.progressPos, bot.progressAt = me.position, now + config.StuckInterval
        end
    end
    return forward, turn, strafe, bot.bargeState == "run" or sprint, false, crouch, true
end

function ai.update(bot, me, soldiers, now, dt, flags, vehicles)
    if config.Debug then stuckSummary(now) end
    bot.boarded = false
    if not bot.scan or bot.car ~= me.inVehicle then
        ai.reset(bot)
        bot.car = me.inVehicle
    end
    if not bot.patient and (now >= bot.scan or (bot.target and not soldiers[bot.target])) then
        local start = Perf.Start()
        scan(bot, me, soldiers, now, flags, vehicles)
        Perf.Stop("scan", start)
    end
    local target = soldiers[bot.target]
    if bot.rescue and revive(bot, me, target, now) then return end
    if target and ((target.health == 0) ~= bot.rescue or (bot.visible and target.team == me.team)) then
        ai.reset(bot)
        target = nil
    end
    local kind = me.inVehicle and controlledKind(me) or nil
    if bot.request and me.inVehicle and kind ~= "ground" then clearPath(bot) end
    if bot.request then
        local status, points = NavMesh:TakePath(bot.request)
        -- Native routes answer in the same tick; only the surveyed-grid fallback stays pending (a vehicle search from a
        -- spawn corner the blob has no mesh for, e.g. Amiens Conquest SW, needs several seconds: ~8 clearance rays per
        -- cell and a shared tick budget). Bridge the wait with short local points when found, but keep the request
        -- alive: cancelling it at 3 s restarted the search from scratch each time and left the armour without a route.
        if status == "pending" and me.inVehicle and now - bot.pathStarted > 3 and not (bot.path and bot.path[bot.index]) then
            local destination = target and target.position or bot.flag and bot.flag.position
            local point = destination and localDrive(me, destination)
            if point then bot.path, bot.index = {point}, 1 end
        elseif status ~= "pending" then
            bot.path, bot.index, bot.request, bot.pathStatus = points, 1, nil, status
            if me.inVehicle and me.player.controlledEntryId == 0 and not driving.route(bot, me, points, status) then
                clearPath(bot)
            end
        end
    end
    local goal = target and target.position or bot.flag and bot.flag.position
    -- Objective hold without breaking combat: when a visible enemy is fought close to the assigned objective,
    -- the bot keeps facing/shooting the enemy (goal stays target.position for aim) but stops advancing away
    -- from the objective. (The earlier version set goal=order.position, so bots aimed at the flag and kills
    -- across the whole rotation collapsed, 65 -> 31 per entry.)
    local holdObjective = false
    if not me.inVehicle and target and bot.order and bot.order.position and not bot.order.interact
        and bot.order.id ~= "airReturn" and bot.order.id ~= "combatArea" then
        local ox, oz = bot.order.position.x - me.position.x, bot.order.position.z - me.position.z
        local holdRadius = math.max(8, (bot.order.radius or 8) * 0.8)
        if ox * ox + oz * oz <= holdRadius * holdRadius then holdObjective = true end
    end
    if target and target.team == me.team and not bot.rescue and vector.magnitude(goal - me.position) <= 3 then
        clearPath(bot)
        goal = nil
    end
    -- Stand right on the capture point: the old radius*0.55 stop left bots 14-21 m from Harbor flags (trace:
    -- defenders path=1/0 at 14-18 m; capture contested only when someone walked closer). 7 m lies inside the
    -- capture zone of normal flags; small flags/markers keep their own radius*0.55.
    local standoff = (bot.flag and bot.flag.radius) and math.min(bot.flag.radius * 0.55, 7.0) or 7.0
    if bot.flag and vector.magnitude(goal - me.position) < standoff then
        clearPath(bot)
        goal = nil
    end
    -- Debug: also trace bots in combat/vehicle near their order (the old trace only ran in the quiet on-foot
    -- nav branch, so the 15:14 contested episode had no positions at all).
    if config.Debug and bot.order and bot.order.position and now >= (bot.flagTraceAt or 0) then
        local op = bot.order.position
        local tx, tz = op.x - me.position.x, op.z - me.position.z
        if tx * tx + tz * tz < 3025 then
            bot.flagTraceAt = now + 2.5
            local nav = bot.nav
            ai.log("flag trace", me.id, string.format("pos=%.0f,%.1f,%.0f goal=%.0f,%.1f,%.0f horiz=%.0f dy=%.1f path=%d/%d stuck=%s vis=%s veh=%s",
                me.position.x, me.position.y, me.position.z, op.x, op.y, op.z, math.sqrt(tx * tx + tz * tz), op.y - me.position.y,
                (nav and nav.index) or 0, (nav and nav.path and #nav.path) or 0,
                tostring(nav and nav.stuck), tostring(bot.visible), tostring(me.inVehicle)))
        end
    end
    if me.inVehicle then
        if kind == "ground" then
            local forward, turn = 0, 0
            if me.player.controlledEntryId == 0 then
                local fight = bot.visible and target and vector.magnitude(target.position - me.position) <= driving.FIGHT_RANGE
                local destination = goal
                if destination and bot.flag and not target and bot.tankGoal then destination = bot.tankGoal.point end
                forward, turn = driving.drive(bot, me, destination, fight, ai.allVehicles, now, dt, ai.log)
            end
            return vehicle(bot, me, target, forward, turn)
        end
        -- Boats, aircraft, trains and horses steer directly toward their goal;
        -- the navmesh only covers ground routes.
        local forward, turn = 0, 0
        if bot.airBattle and kind == "aircraft" and target and target.inVehicle and not bot.returning then
            goal = intercept(me, target)
        end
        if goal then
            local diff = goal - me.position
            local range = vector.magnitude(diff)
            local angle = math.atan2(me.fwdX * diff.z - me.fwdZ * diff.x,
                me.fwdX * diff.x + me.fwdZ * diff.z)
            local turnGain = (kind == "aircraft" and not bot.returning) and 15 or 1.8
            if kind == "aircraft" then
                -- PD heading control: BF1 aircraft roll into a turn slowly (full rudder turns only ~0.1-0.3 rad/s),
                -- so the old gain-15 bang-bang always held full rudder, orbited targets and could not turn tightly
                -- enough to stay inside the Air Assault combat area. Damp with the measured heading rate.
                turn = math.clamp(angle * 3.0 + (bot.airYawRate or 0) * 2.5, -1, 1)
            elseif kind == "boat" then
                -- Boats have a wide turning circle: pure P steering overshot and circled the objective at ~140 m
                -- (HMS_Lance trace). Damp with the measured heading rate and slow into turns.
                turn = math.clamp(angle * 1.2 + (bot.boatYawRate or 0) * 2.0, -1, 1)
            else
                turn = math.clamp(angle * turnGain, -1, 1)
            end
            if math.abs(angle) < 1 and (not bot.visible or range > 15) then forward = 1 end
            if me.player.controlledEntryId == 0 then
                if kind == "aircraft" or kind == "train" then
                    forward = 1
                elseif kind == "boat" then
                    -- Remember the closest approach per goal; a hull that cannot get closer (wall/inland flag) holds
                    -- instead of orbiting, so the gunners can fire from the standoff.
                    if not bot.boatGoal or vector.magnitude(bot.boatGoal - goal) > 15 then
                        bot.boatGoal, bot.boatGoalBest, bot.boatGoalAt = goal, range, now
                    elseif range < (bot.boatGoalBest or range) - 5 then
                        bot.boatGoalBest, bot.boatGoalAt = range, now
                    end
                    if range < 6 then forward = 0
                    elseif now - (bot.boatGoalAt or now) > 8 then forward = 0
                    elseif math.abs(angle) > 1.2 then forward = 0.3
                    elseif math.abs(angle) > 0.5 then forward = 0.55
                    else forward = 1 end
                elseif not bot.visible or range > 15 then
                    if math.abs(angle) > 1 then forward = 0
                    elseif math.abs(angle) > 0.35 or range < 7 then forward = 0.45 end
                end
            end
        end
        return vehicleNonGround(bot, me, target, forward, turn, true, now, dt)
    end
    -- A door barge in progress overrides normal movement until the run ends.
    if bot.bargeState then
        local forward, turn, strafe, sprint, jump, crouch, active =
            doorBarge(bot, me, now, 0, 0, false, false, false)
        if active then
            return submit(bot, me, dt, forward, turn, strafe, 0, false, false, sprint, jump, false, crouch, false, false)
        end
    end
    -- Inside the engine's interaction sphere: stand still and hold Use. Walking
    -- further would push into the crate/table and can slide the bot back out of
    -- the sphere, cancelling the native hold and its progress.
    local interacting = bot.flag and canInteract(bot.flag, me.team) and bot.useId == bot.flag.id
        and now < bot.useUntil and inUseRange(me, bot.flag)
    if interacting then
        clearPath(bot)
        return submit(bot, me, dt, 0, 0, 0, 0, false, false, false, false, false, false, false, true)
    end
    -- On foot with no enemy in sight: TONGA's navigation drives this tick (its Bot:Update order: navigate, separation,
    -- water sample, door step), and the input is its bot.move with Steering's view.
    local transform = goal and not bot.visible and me.soldier and me.soldier.worldTransform
    if transform then
        bot.player, bot.id = me.player, me.id
        bot.name = bot.name or (me.player and me.player.name) or tostring(me.id)
        if not bot.steer or not bot.nav or not bot.move then ai.reset(bot) end
        local move = bot.move
        move.forward, move.strafe, move.sprint, move.jump, move.crouch, move.prone = 0, 0, false, false, false, false
        local known = bot.steer.viewYawKnown
        Steering.EnsureView(bot, transform)
        if config.Debug and not known and bot.steer.viewYawKnown and me.soldier.yaw and yawChecks < 8 then
            yawChecks += 1
            ai.log(string.format("yaw check: soldier.yaw %.3f, TONGA view %.3f", me.soldier.yaw % (2 * math.pi),
                bot.steer.viewYaw))
        end
        Navigator.NavigateTo(bot, transform, goal, dt, true, target ~= nil)
        separate(bot, transform)
        Water.Sample(bot, bot.steer.water, transform.trans, dt)
        Steering.DoorStep(bot, transform, dt)
        -- Measurement only (Steering handles a stuck bot): the stuck classifier, once a second while walking.
        if config.Debug and (not bot.previous or now >= bot.check) then
            if bot.previous and move.forward > 0 then
                stuck.checks += 1
                if vector.magnitude(me.position - bot.previous) < 0.6 then classifyStuck(bot, me) end
            end
            bot.previous, bot.check = me.position, now + 1
        end
        local bargeForward, bargeTurn, bargeStrafe, bargeSprint, bargeJump, bargeCrouch, barged =
            doorBarge(bot, me, now, move.forward, move.strafe, move.sprint, move.jump, move.crouch)
        if barged then
            return submit(bot, me, dt, bargeForward, bargeTurn, bargeStrafe, 0, false, false,
                bargeSprint, bargeJump, false, bargeCrouch, false, false)
        end
        local reload = not bot.busy and bot.ammo ~= nil and bot.ammo >= 0 and (bot.reserve or 0) > 0 and bot.ammo <= 3
            and now >= bot.reloadAt and not bot.rescue
        if reload then bot.reloadAt = now + 2 end
        return submit(bot, me, dt, move.forward, 0, move.strafe, 0, false, reload, move.sprint, move.jump, false,
            move.crouch, true)
    end
    local forward, turn, pitch, strafe = 0, 0, 0, 0
    local fire, jump, zoom = false, false, false
    if goal then
        local diff = goal - me.position
        local range = vector.magnitude(diff)
        local angle = math.atan2(me.fwdX * diff.z - me.fwdZ * diff.x,
            me.fwdX * diff.x + me.fwdZ * diff.z)
        turn = math.clamp(angle * 1.8, -1, 1)
        zoom = bot.visible and range > 18
        local elevation = bot.visible and math.atan2(diff.y, math.sqrt(diff.x^2 + diff.z^2)) or 0
        pitch = math.clamp((elevation - bot.pitch) * 2, -1, 1)
        bot.pitch += pitch * dt * 5
        fire = bot.visible and math.abs(angle) < 0.08 and (now + bot.seed) % 1 < 0.65
        if math.abs(angle) < 1 and (not bot.visible or range > 15) then forward = 1 end
        if holdObjective and bot.visible and range > 6 then forward = 0 end
        if me.inVehicle and me.player.controlledEntryId == 0 and (not bot.visible or range > 15) then
            if math.abs(angle) > 1 then forward = 0
            elseif math.abs(angle) > 0.35 or range < 7 then forward = 0.45 end
        elseif not me.inVehicle and (not bot.previous or now >= bot.check) then
            if bot.previous and forward > 0 and vector.magnitude(me.position - bot.previous) < 0.6 then
                bot.recover = now + 0.6
            end
            bot.previous, bot.check = me.position, now + 1
        end
        if now < bot.recover then
            jump, strafe = true, bot.seed % 2 == 0 and 1 or -1
        end
    end
    if me.inVehicle then return vehicle(bot, me, target, forward, turn, now, dt) end
    local bargeForward, bargeTurn, bargeStrafe, bargeSprint, bargeJump, bargeCrouch, barged =
        doorBarge(bot, me, now, forward, strafe, forward > 0 and not bot.visible, jump, false)
    if barged then
        return submit(bot, me, dt, bargeForward, bargeTurn, bargeStrafe, 0, false, false,
            bargeSprint, bargeJump, false, bargeCrouch, false, false)
    end
    local reload = false
    if bot.busy or bot.ammo == 0 then fire = false end
    if not bot.busy and bot.ammo and bot.ammo >= 0 and (bot.reserve or 0) > 0
        and (bot.ammo == 0 or (bot.ammo <= 3 and not bot.visible))
        and now >= bot.reloadAt and not bot.rescue then
        reload, bot.reloadAt = true, now + 2
    end
    submit(bot, me, dt, forward, turn, strafe, pitch, fire, reload, forward > 0 and not bot.visible, jump, zoom)
end

-- Once per server tick, before the bots: TONGA's clock, doors and windows, and the alive grid its crowd code reads
-- (soldiers: this tick's snapshot rows by id).
function ai.tick(dt, soldiers)
    Clock.Advance(dt)
    Doors.Update(dt)
    Windows.Update(dt)
    local alive = ai.alive or {}
    table.clear(alive)
    local byTeam = ai.byTeam
    if not byTeam then
        byTeam = { {}, {} }
        ai.byTeam = byTeam
    end
    local downedByTeam = ai.downedByTeam
    if not downedByTeam then
        downedByTeam = { {}, {} }
        ai.downedByTeam = downedByTeam
    end
    table.clear(byTeam[1]); table.clear(byTeam[2])
    table.clear(downedByTeam[1]); table.clear(downedByTeam[2])
    for _, row in soldiers do
        if row.health ~= 0 and row.position then
            table.insert(alive, row)
            if row.team == 1 or row.team == 2 then table.insert(byTeam[row.team], row) end
        elseif row.health == 0 and row.soldier and (row.team == 1 or row.team == 2) then
            table.insert(downedByTeam[row.team], row)
        end
    end
    ai.alive = alive
    LocalNav.UpdateAliveGrid(alive)
end

-- A new level: TONGA's per-level state (its init.lua's Level:Loaded resets).
function ai.levelReset()
    doorList = nil
    ai.byTeam = nil
    ai.downedByTeam = nil
    Water.Reset()
    Doors.Reset()
    Windows.Reset()
    BadGoals.Reset()
    Navigator.ResetMarks()
    Steering.ResetLevel()
    Mcoms.Reset()
    Stats.Reset()
    Log.ResetLimits()
end

return ai
