local config = require("../Shared/Config")
local Log = require("./Log")
local Stats = require("./Stats")
-- A driver's throttle and steering along a grid route, after TONGA-Bots' Movement/Driving.lua (ground vehicles only):
-- pure-pursuit look-ahead, damped steering, three bumper rays, braking for bends, slopes and obstacles, a K-turn back-off
-- that blocks the spot on the navmesh, and getting out of a vehicle that stays stuck.
--
-- Counted for TEST SUMMARY (whole units: the summary is parsed as integers): driveSeconds / driveMovingSeconds (over
-- 1.5 m/s) / driveMeters while heading for a goal, driveBackOffs, driveLastTries, driveHolds, driveBails, and the routes
-- (driveRoutesReady / Partial / Failed, driveRoutesNarrow for soldier-sized ones). Last tries, holds and bails are also
-- "drive stuck" lines with the spot.
local driving = {}

-- Adds amount of a fractional counter (seconds, metres) to Stats in whole units, keeping the rest on d.
local function addWhole(d, name, amount)
    local total = (d[name] or 0) + amount
    local whole = math.floor(total)
    if whole > 0 then Stats.Add(name, whole) end
    d[name] = total - whole
end

local WAYPOINT_REACHED = 6.5
local LOOK_BASE, LOOK_SPEED_GAIN, LOOK_MAX = 5.5, 0.9, 14.5
local STEER_KP, STEER_KD = 1.75, 0.20
local PROBE_MIN, PROBE_MAX, PROBE_TTL = 5.5, 12, 0.14
local AVOID_GAIN = 0.95
local PROGRESS_PERIOD = 2
local FIGHT_RANGE = 120
-- A stop to shoot lasts at most FIGHT_HOLD s, then the driver moves on (firing) for FIGHT_MOVE s: infantry is always
-- within range of a flag, and holding whenever it was left Amiens' tanks standing 44% of the time.
local FIGHT_HOLD, FIGHT_MOVE = 5, 5

-- Hull sizes (BF1 vehicle names): where probes start (outside the hull), their half width, and whether it pivots in place.
local HEAVY = {"MarkV", "A7V", "Saint-Chamond", "StChamond", "Char2C"}
local LIGHT = {"FT17", "Renault", "Mle1918"}
local function hull(name)
    for _, part in HEAVY do
        if string.find(name, part, 1, true) then return {start = 3.9, half = 1.6, tracked = true} end
    end
    for _, part in LIGHT do
        if string.find(name, part, 1, true) then return {start = 2.4, half = 0.9, tracked = true} end
    end
    return {start = 2.6, half = 1.0, tracked = string.find(name, "Tank", 1, true) ~= nil}
end

-- Whether EIAYaw > 0 swings the nose left (heading down) per vehicle type, while a turn input has held its sign 0.5 s
-- and the hull moves forwards: logged every 60 s, not acted on. (Per-tick checks flipped back and forth: the hull keeps
-- turning a moment after the input reverses. TONGA calibrates EIAYaw against EIAStrafe per type with a test drive.)
local steerVotes = {}

-- Vehicles a bot got out of because they were stuck: skipped while they stay where they were left.
driving.abandoned = {}

local function wrap(a)
    return (a + math.pi) % (2 * math.pi) - math.pi
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function ray(x, y, z, dx, dz, length, slope)
    local from = vector.create(x, y, z)
    local hit = RaycastManager:Raycast(from, vector.create(x + dx * length, y + slope * length, z + dz * length), nil, 0.98)
    return hit and hit.fraction * length or length
end

function driving.reset(bot)
    bot.drive = nil
end

local function state(bot, me)
    local v = me.player.vehicle
    local name = v and v.controllableType or ""
    local d = bot.drive
    if not d or d.vehicle ~= (v and v.uniqueId) then
        d = {vehicle = v and v.uniqueId, name = name, hull = hull(name), speed = 0, yawRate = 0, avoid = 0,
            reverse = 0, pivot = 0, turnSide = 1, reverses = 0, progressTimer = 0, progressMark = me.position,
            stuckTimer = 0, bestGoal = math.huge, narrow = false, outsideTries = 0}
        bot.drive = d
    end
    return d
end

-- A route has arrived: start from its nearest point ahead, and keep it inside the combat area (an outside stretch is
-- blocked on the navmesh and routed again, three times; then the route stops short of it). False: route again now.
function driving.route(bot, me, points, status)
    local d = state(bot, me)
    d.lastRoute = string.format("%s%s/%d", d.narrow and "narrow " or "", status, #points)
    Stats.Add((status == "failed" or #points == 0) and "driveRoutesFailed" or status == "partial" and "driveRoutesPartial" or "driveRoutesReady")
    if d.narrow then Stats.Add("driveRoutesNarrow") end
    -- A failed vehicle search: the next one is soldier-sized (TONGA), and the vehicle keeps heading for the goal.
    if status == "failed" or #points == 0 then
        d.narrow = not d.narrow
        return true
    end
    d.narrow = false
    for i, p in points do
        if Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(p, me.team) then
            if d.outsideTries < 3 then
                d.outsideTries += 1
                NavMesh:MarkBlocked(p, 12, 300)
                return false
            end
            for j = #points, i, -1 do points[j] = nil end
            break
        end
    end
    d.outsideTries = 0
    -- The first point itself can be outside: the trim above then leaves no point to steer by.
    if #points == 0 then
        d.narrow = not d.narrow
        return true
    end
    -- The nearest point, and how far the vehicle is from the route's line (its points are sparse: the search
    -- smooths them).
    local nearest, best, offRoute = 1, math.huge, flat(points[1], me.position)
    for i, p in points do
        local distance = flat(p, me.position)
        if distance < best then nearest, best = i, distance end
        local q = points[i + 1]
        if q then
            local sx, sz = q.x - p.x, q.z - p.z
            local length2 = sx * sx + sz * sz
            local t = length2 > 0 and math.clamp(((me.position.x - p.x) * sx + (me.position.z - p.z) * sz) / length2, 0, 1) or 0
            offRoute = math.min(offRoute, math.sqrt((me.position.x - p.x - sx * t) ^ 2 + (me.position.z - p.z - sz * t) ^ 2))
        end
    end
    -- Far off a route planned from where the vehicle was: plan again once.
    if #points > 1 and offRoute > 12 and not d.replanned then
        d.replanned = true
        return false
    end
    d.replanned = false
    -- Not back to a point behind the hull.
    local p = points[nearest]
    if points[nearest + 1] and (p.x - me.position.x) * me.fwdX + (p.z - me.position.z) * me.fwdZ < 0 then
        nearest += 1
    end
    bot.index = nearest
    return true
end

-- How far a vehicle goal may move in height when snapped: a snapped point on another street level (Amiens'
-- bridge flags over the canal road) would park the vehicle under the flag instead of at the objective.
local GOAL_LEVEL = 2.5
-- Ring radii around a flag for a vehicle point at the flag's own height (bridge approaches, square outside a
-- building): the closest reachable one is used when the plain snap changes level.
local APPROACH_RADII = { 6, 10, 14, 20, 28 }

local function approach(me, goal)
    for _, radius in ipairs(APPROACH_RADII) do
        local best, bestDistance = nil, math.huge
        for i = 0, 11 do
            local angle = i * math.pi / 6
            local point = vector.create(goal.x + math.cos(angle) * radius, goal.y, goal.z + math.sin(angle) * radius)
            local reachable, onMesh = NavMesh:IsReachable(me.position, point, 1)
            if reachable and onMesh then
                local dx, dz = point.x - me.position.x, point.z - me.position.z
                local distance = dx * dx + dz * dz
                if distance < bestDistance then best, bestDistance = point, distance end
            end
        end
        if best then return best end
    end
end

-- The flag point a vehicle can reach: the flag itself, else the closest surveyed point to it on the vehicle layer.
-- A snap that drops or climbs onto another level is rejected; the closest reachable point flanking the flag at its
-- own height is used instead, and nil when there is none (the driver then holds instead of parking below the flag).
function driving.goal(bot, me, goal, now)
    local cache = bot.tankGoal
    if cache and cache.at > now and flat(cache.target, goal) < 1 then return cache.point end
    local reachable, final = NavMesh:IsReachable(me.position, goal, 1)
    local point = goal
    if not reachable and final then
        local snapped = NavMesh:GetClosestReachable(goal, me.position, 1)
        if snapped and math.abs(snapped.y - goal.y) <= GOAL_LEVEL then
            point = snapped
        else
            point = approach(me, goal)
        end
    end
    bot.tankGoal = {target = goal, point = point, at = now + 10}
    return point
end

-- Pure pursuit: the point lookDist metres along the route from the current waypoint.
local function lookAhead(path, index, position, lookDist)
    local x, z, rest = position.x, position.z, lookDist
    local aim = path[index]
    for i = index, #path do
        local p = path[i]
        local sx, sz = p.x - x, p.z - z
        local length = math.sqrt(sx * sx + sz * sz)
        if length >= rest and length > 1e-3 then
            local t = rest / length
            return vector.create(x + sx * t, p.y, z + sz * t)
        end
        rest -= length
        x, z, aim = p.x, p.z, p
    end
    return aim
end

-- Three parallel rays ahead from outside the hull (cached briefly), and which side is more open when the centre is hit.
local function bumpers(d, me, length, slope, now)
    local c = d.probes
    if c and now - c.at < PROBE_TTL and flat(c.position, me.position) < 0.85 and math.abs(c.length - length) < 1.5 then
        return c.left, c.mid, c.right, c.side
    end
    local fx, fz, h = me.fwdX, me.fwdZ, d.hull
    local rx, rz = fz, -fx
    local y = me.position.y + 0.7 + math.max(0, slope) * h.start
    local bx, bz = me.position.x + fx * h.start, me.position.z + fz * h.start
    local mid = ray(bx, y, bz, fx, fz, length, slope)
    local left = ray(bx - rx * h.half, y, bz - rz * h.half, fx, fz, length, slope)
    local right = ray(bx + rx * h.half, y, bz + rz * h.half, fx, fz, length, slope)
    local side = 0
    if mid < length * 0.9 and math.abs(left - right) < length * 0.2 then
        local cs, sn = math.cos(0.55), math.sin(0.55)
        local lx, lz = fx * cs - fz * sn, fx * sn + fz * cs
        local qx, qz = fx * cs + fz * sn, -fx * sn + fz * cs
        local wideLeft = ray(me.position.x + lx * h.start, y, me.position.z + lz * h.start, lx, lz, 10, slope)
        local wideRight = ray(me.position.x + qx * h.start, y, me.position.z + qz * h.start, qx, qz, 10, slope)
        side = wideLeft >= wideRight and 1 or -1
    end
    d.probes = {at = now, position = me.position, length = length, left = left, mid = mid, right = right, side = side}
    return left, mid, right, side
end

-- Another vehicle within 11 m ahead and 3.6 m to the side: steer away from it.
local function vehicleBias(me, vehicles, own)
    local rx, rz = me.fwdZ, -me.fwdX
    local bias, nearest = 0, 11
    for _, other in vehicles or {} do
        if other.entity ~= own then
            local ox, oz = other.position.x - me.position.x, other.position.z - me.position.z
            local distance = math.sqrt(ox * ox + oz * oz)
            local ahead = ox * me.fwdX + oz * me.fwdZ
            local lateral = ox * rx + oz * rz
            if distance > 1.5 and distance < nearest and ahead > 1.5 and math.abs(lateral) < 3.6 then
                nearest = distance
                bias = (lateral >= 0 and 1 or -1) * math.clamp((11 - distance) / 8, 0.25, 0.9)
            end
        end
    end
    return bias, nearest
end

-- Backs off a wedge: the more open side (by two rays, and the side the route turns to) for a K-turn, reversing longer
-- each time; tracked hulls pivot after backing up on every second try. The spot ahead is blocked for 60 s on the grid.
local function backOff(d, me, aim)
    local fx, fz, h = me.fwdX, me.fwdZ, d.hull
    local cs, sn = math.cos(0.58), math.sin(0.58)
    local lx, lz = fx * cs - fz * sn, fx * sn + fz * cs
    local qx, qz = fx * cs + fz * sn, -fx * sn + fz * cs
    local y = me.position.y + 0.7
    local leftRoom = ray(me.position.x + lx * h.start, y, me.position.z + lz * h.start, lx, lz, 14, 0)
    local rightRoom = ray(me.position.x + qx * h.start, y, me.position.z + qz * h.start, qx, qz, 14, 0)
    local tx, tz = aim.x - me.position.x, aim.z - me.position.z
    local error = math.atan2(fx * tz - fz * tx, fx * tx + fz * tz)
    local left, right = leftRoom + (error > 0 and 2.5 or 0), rightRoom + (error < 0 and 2.5 or 0)
    d.turnSide = math.abs(left - right) > 0.8 and (left >= right and 1 or -1) or (math.random() < 0.5 and -1 or 1)
    if d.reverses >= 1 then d.turnSide = -d.turnSide end
    d.reverse = 1.6 + math.min(d.reverses, 2) * 0.6
    if h.tracked and d.reverses % 2 == 1 then
        d.reverse, d.pivot = 1, 1.6
    end
    d.avoid = 0
    d.reverses += 1
    Stats.Add("driveBackOffs")
    NavMesh:MarkBlocked(vector.create(me.position.x + fx * 4, me.position.y, me.position.z + fz * 4),
        h.start >= 3.5 and 5 or 3, 60)
end

-- Gets out of a vehicle that won't move, leaving it marked abandoned and the spot blocked for routes.
local function bail(bot, d, me, now, log)
    NavMesh:MarkBlocked(me.position, d and d.hull and d.hull.start >= 3.5 and 7 or 4, 300)
    local v = me.player.vehicle
    if v then driving.abandoned[v.uniqueId] = {position = me.position, untilTime = now + 300} end
    bot.walkUntil = now + 60
    local left = me.player:ExitVehicle() == true
    log("bail", me.id, d.name, string.format("%.0f %.0f", me.position.x, me.position.z), d.reverses, math.floor(d.stuckTimer), left)
    Stats.Add("driveBails")
    Log.Limited("drive stuck", string.format("%s: drive stuck bail at [%.1f, %.1f, %.1f] in %s (route %s)", bot.name or me.id,
        me.position.x, me.position.y, me.position.z, d.name, d.lastRoute or "-"))
    bot.drive = nil
end

-- A driver's state every 4 s in the debug log (Config.Debug).
-- A drive line (format and its arguments, formatted only when one is due): with Config.Debug, every 4 s.
local function trace(d, me, now, log, format, ...)
    if not config.Debug or now < (d.traceAt or 0) then return end
    d.traceAt = now + 4
    local text = format(...)
    local vehicle = me.player.vehicle
    local goal = vehicle and d.goalMark
    if goal then
        local reachable, final = NavMesh:IsReachable(me.position, goal, 1)
        text ..= string.format(" route=%s reach=%s/%s", d.lastRoute or "-", tostring(reachable), tostring(final))
    end
    if vehicle then text ..= string.format(" vteam=%s hp=%s", tostring(vehicle.team), tostring(vehicle.health)) end
    log("drive", me.id, string.match(d.name, "[^/]+$") or d.name, string.format("%.0f %.0f %.1f m/s", me.position.x,
        me.position.z, d.speed), text)
end

-- Whether the next search should be soldier-sized (the last vehicle-sized one failed).
function driving.narrow(bot)
    return bot.drive ~= nil and bot.drive.narrow
end

-- Whether a vehicle is one bots shouldn't take (left stuck where it still stands).
function driving.isAbandoned(v, position, now)
    local mark = driving.abandoned[v.uniqueId]
    if not mark then return false end
    if now > mark.untilTime or flat(mark.position, position) > 5 then
        driving.abandoned[v.uniqueId] = nil
        return false
    end
    return true
end

-- One tick of driving towards goal along bot.path (nil goal: hold, braking against the roll). fight: an enemy in sight
-- within FIGHT_RANGE - the hull stops for the gun. Returns throttle (-1..1) and turn (-1..1).
function driving.drive(bot, me, goal, fight, vehicles, now, dt, log)
    local d = state(bot, me)
    local position = me.position
    if fight then
        if now >= (d.fightCycle or 0) then d.fightCycle = now + FIGHT_HOLD + FIGHT_MOVE end
        fight = d.fightCycle - now > FIGHT_MOVE
    end
    if d.lastPosition and dt > 1e-4 then
        local along = ((position.x - d.lastPosition.x) * me.fwdX + (position.z - d.lastPosition.z) * me.fwdZ) / dt
        d.speed += (along - d.speed) * 0.3
        local heading = math.atan2(me.fwdX, me.fwdZ)
        d.yawRate += (wrap(heading - (d.heading or heading)) / dt - d.yawRate) * 0.4
        if d.lastTurn and math.abs(d.lastTurn) > 0.5 and d.reverse <= 0 and d.speed > 1.5
            and now - (d.turnSince or now) >= 0.5 then
            local turned = wrap(heading - (d.heading or heading))
            if math.abs(turned) > 0.003 then
                local votes = steerVotes[d.name] or {agree = 0, disagree = 0, at = now + 60}
                steerVotes[d.name] = votes
                if (turned < 0) == (d.lastTurn > 0) then votes.agree += 1 else votes.disagree += 1 end
                if now >= votes.at then
                    log("steer check", d.name, "agree", votes.agree, "disagree", votes.disagree)
                    votes.agree, votes.disagree, votes.at = 0, 0, now + 60
                end
            end
        end
    end
    d.lastPosition, d.heading = position, math.atan2(me.fwdX, me.fwdZ)
    local slope = math.clamp(me.fwdY or 0, -0.05, 0.35)
    local forward, turn = 0, 0
    local path, index = bot.path, bot.index or 1
    if path then
        while path[index] and flat(path[index], position) < WAYPOINT_REACHED do index += 1 end
        bot.index = index
    end
    local parked = not goal or fight
    if not parked and flat(goal, position) <= 8 then parked = true end
    -- TONGA-Bots (Movement/Driving.lua "Route used up, or none at all: park there"): at the end of a route (a partial
    -- route stops where the vehicle mesh ends, short of a flag in town) the vehicle parks and fights from the turret
    -- until Movement's next route comes, instead of driving blind at the goal into what the route went round.
    -- (MARNE: only a used-up route parks here; a pending search without a path yet keeps the half-throttle direct
    -- fallback until Movement.lua provides a local point or the route arrives.)
    local routeDone = path ~= nil and index > #path
    if not parked and goal and routeDone then
        parked = true
        if not d.routeEndParked then
            d.routeEndParked = true
            Stats.Add("driveRouteEndParks")
        end
    else
        d.routeEndParked = nil
    end
    if goal and not fight then
        addWhole(d, "driveSeconds", dt)
        if d.speed > 1.5 then addWhole(d, "driveMovingSeconds", dt) end
        if d.meterMark then addWhole(d, "driveMeters", flat(position, d.meterMark)) end
        d.meterMark = position
    else
        d.meterMark = nil
    end

    -- Progress for the back-off: under 1.5 m in 2 s while trying to drive.
    d.progressTimer += dt
    if parked or d.reverse > 0 or d.pivot > 0 then
        d.progressTimer, d.progressMark = 0, position
    elseif d.progressTimer > PROGRESS_PERIOD then
        if flat(position, d.progressMark) < 1.5 then
            local aim = path and path[index] or goal
            backOff(d, me, aim)
        elseif flat(position, d.progressMark) >= 2 then
            d.reverses = 0
        end
        d.progressMark, d.progressTimer = position, 0
    end

    -- Holding as a gun position (stuck): braked, the seat's gun still fires.
    if d.holdUntil then
        if now < d.holdUntil then
            trace(d, me, now, log, string.format, "hold %.0f s left", d.holdUntil - now)
            return d.speed > 1 and -1 or d.speed < -1 and 1 or 0, 0
        end
        d.holdUntil, d.progressTimer, d.progressMark = nil, 0, position
    end

    -- Wheeled vehicle that does not move at all while being driven (for example the pre-spawned armored cars at
    -- Amiens' British base, which bots board but the game never moves): get out after a few seconds instead of
    -- cycling through back-off, holds and finally bailing after ~100 s. Tracked hulls are left to the normal logic.
    if not d.hull.tracked and not parked then
        d.deadTimer = math.abs(d.speed) < 0.2 and (d.deadTimer or 0) + dt or 0
        if d.deadTimer > 12 then
            log("drive dead", me.id, d.name, string.format("%.0f %.0f", position.x, position.z))
            Log.Limited("drive stuck", string.format("%s: drive stuck dead vehicle at [%.1f, %.1f, %.1f] in %s - getting out",
                bot.name or me.id, position.x, position.y, position.z, d.name))
            Stats.Add("driveDeadBails")
            bail(bot, d, me, now, log)
            return 0, 0
        end
    else
        d.deadTimer = 0
    end

    -- Stuck: 4 back-offs in a row, or 25 s without getting 3 m closer to the goal. First one more route round it, then
    -- (as TONGA's crews) hold 20 s as a gun position, twice; the third time the driver gets out.
    if goal and not fight then
        local distance = flat(goal, position)
        if not d.goalMark or flat(d.goalMark, goal) > 10 then
            d.goalMark, d.bestGoal, d.stuckTimer = goal, distance, 0
        end
        -- Progress as TONGA-Bots counts it: the route used up (parked at its end is not stuck), 3 m closer to the goal than
        -- ever (or within 15 m) after really moving 2.5 m, or 2+ waypoints on and 6 m driven along a route that winds away
        -- from the goal. (Goal distance alone made a winding route look stuck: last tries, holds and bails.)
        if d.markPath ~= path then
            d.markPath, d.markIndex = path, index
        end
        local moved = d.stuckMark and flat(position, d.stuckMark) or 0
        local closer = moved > 2.5 and (distance < d.bestGoal - 3 or distance < 15)
        local advanced = index > (d.markIndex or index) + 1 and moved > 6
        if closer then d.bestGoal = distance end
        if not d.stuckMark or routeDone or closer or advanced then
            if d.stuckMark and not routeDone then d.holds = 0 end
            d.stuckMark, d.markIndex, d.stuckTimer = position, index, 0
        else
            d.stuckTimer += dt
        end
        if d.reverses >= 4 or d.stuckTimer > 25 then
            if not d.lastTry then
                -- One more route round it first. Heavy hulls block a wider spot: a 4 m mark leaves the next waypoint
                -- of the same narrow street open and the tank drives straight back into the choke point (Amiens town).
                d.lastTry, d.stuckTimer, d.reverses = true, 0, 0
                NavMesh:MarkBlocked(position, d.hull.start >= 3.5 and 7 or 4, 300)
                bot.path, bot.route = nil, 0
                log("drive last try", me.id, d.name, string.format("%.0f %.0f", position.x, position.z))
                Stats.Add("driveLastTries")
                Log.Limited("drive stuck", string.format("%s: drive stuck last try at [%.1f, %.1f, %.1f] in %s (route %s)", bot.name or me.id,
                    position.x, position.y, position.z, d.name, d.lastRoute or "-"))
            elseif (d.holds or 0) < 2 then
                d.holds = (d.holds or 0) + 1
                d.holdUntil, d.stuckTimer, d.reverses = now + 20, 0, 0
                log("drive hold", me.id, d.name, string.format("%.0f %.0f", position.x, position.z), d.holds)
                Stats.Add("driveHolds")
                Log.Limited("drive stuck", string.format("%s: drive stuck hold %d at [%.1f, %.1f, %.1f] in %s (route %s)", bot.name or me.id,
                    d.holds, position.x, position.y, position.z, d.name, d.lastRoute or "-"))
                return 0, 0
            else
                bail(bot, d, me, now, log)
                return 0, 0
            end
        end
    end

    if d.reverse > 0 or d.pivot > 0 then d.lastTurn = nil end
    if d.reverse > 0 then
        d.reverse -= dt
        -- Stop backing once the rear is about to touch a wall.
        local rear = ray(position.x - me.fwdX * d.hull.start, position.y + 0.7, position.z - me.fwdZ * d.hull.start,
            -me.fwdX, -me.fwdZ, 3, 0)
        if rear < 1.2 then
            d.reverse = 0
            return d.pivot > 0 and 0 or 0.55, d.turnSide
        end
        trace(d, me, now, log, string.format, "reverse %.1f s left, back-off %d", d.reverse, d.reverses)
        return -0.88, -d.turnSide * 0.95
    elseif d.pivot > 0 then
        d.pivot -= dt
        local l, m, r = bumpers(d, me, 6, slope, now)
        if d.pivot < 1.15 and math.min(l, m, r) >= 4.5 then d.pivot = 0 end
        return 0, d.turnSide
    end

    if parked then
        -- Braked against the roll, not coasting.
        forward = d.speed > 1 and -1 or d.speed < -1 and 1 or 0
        d.lastTurn = 0
        trace(d, me, now, log, string.format, "parked goal=%s fight=%s path=%s", goal and string.format("%.0f m", flat(goal, position))
            or "none", tostring(fight == true), tostring(path ~= nil))
        return forward, 0
    end

    local aim = goal
    if path and path[index] then
        local lookDist = math.clamp(LOOK_BASE + math.max(d.speed, 0) * LOOK_SPEED_GAIN, LOOK_BASE, LOOK_MAX)
        aim = lookAhead(path, index, position, lookDist) or goal
    end
    local gx, gz = aim.x - position.x, aim.z - position.z
    local aimDistance = math.sqrt(gx * gx + gz * gz)
    if aimDistance < 0.5 then return 0, 0 end
    local dirX, dirZ = gx / aimDistance, gz / aimDistance
    local error = math.atan2(me.fwdX * dirZ - me.fwdZ * dirX, me.fwdX * dirX + me.fwdZ * dirZ)

    -- Bumper rays and nearby vehicles -> a smoothed avoidance turn.
    local length = math.clamp(PROBE_MIN + math.max(d.speed, 0) * 0.45, PROBE_MIN, PROBE_MAX)
    local l, m, r, side = bumpers(d, me, length, slope, now)
    local bias, vehicleDistance = vehicleBias(me, vehicles, me.player.vehicle)
    local minClear, centreClear = math.min(l, m, r, vehicleDistance), math.min(m, vehicleDistance)
    local obstacle = minClear < length * 0.96 or vehicleDistance < 10.5
    if minClear < length * 0.95 or math.abs(bias) > 0.05 then
        local diff = (l - r) / length
        if m < length * 0.9 and math.abs(diff) < 0.2 then
            -- Dead ahead: keep the side already chosen, else the more open one.
            diff = (math.abs(d.avoid) > 0.18 and (d.avoid > 0 and 1 or -1) or (side ~= 0 and side or (error >= 0 and 1 or -1))) * 0.95
        end
        local urgency = math.max(0, (length - minClear) / length)
        local instant = math.clamp(diff * AVOID_GAIN * (0.7 + urgency * 1.1) + bias, -1.2, 1.2)
        d.avoid += (instant - d.avoid) * 0.65
    else
        d.avoid *= 1 - math.clamp(dt / 0.55, 0, 1)
    end
    local avoid, scale = d.avoid, 1
    local absError = math.abs(error)
    if (d.hull.tracked and absError > 1.2) or absError > 1.5 then
        avoid = 0
    elseif absError > 1.05 then
        avoid *= math.clamp((1.5 - absError) / 0.45, 0, 1)
    elseif math.abs(avoid) > 0.35 then
        scale = 0.45
    end
    turn = math.clamp(error * STEER_KP * scale + d.yawRate * STEER_KD + avoid, -1, 1)

    -- Throttle: by heading error, obstacles, bends ahead, slopes and speed.
    local throttle = absError < 0.32 and 1 or absError < 0.85 and 0.62 or 0.35
    if d.hull.tracked and absError > 1.3 then
        throttle = 0
    elseif obstacle and (centreClear < 2.8 or minClear < 1.5) then
        throttle = math.min(throttle, d.hull.tracked and 0.24 or 0.34)
    elseif obstacle and (centreClear < 5 or minClear < 3.2) then
        throttle = math.min(throttle, 0.65)
    elseif obstacle and minClear < 7.2 then
        throttle = math.min(throttle, 0.85)
    end
    if path and path[index] and path[index + 1] and flat(position, path[index]) < 18 then
        local a, b = path[index], path[index + 1]
        local lx, lz = b.x - a.x, b.z - a.z
        local ll = math.sqrt(lx * lx + lz * lz)
        if ll > 0.5 and (dirX * lx + dirZ * lz) / ll < 0.65 then
            throttle = math.min(throttle, d.speed > 6 and 0.3 or 0.58)
        end
    end
    if (me.fwdY or 0) < -0.25 then
        throttle = math.min(throttle, d.speed > 5 and 0 or 0.5)
    end
    if d.speed > 13 and absError > 0.22 then
        throttle = math.min(throttle, 0.32)
    end
    -- No route (waiting for one, or the search failed): straight for the goal, at half throttle.
    if not (path and path[index]) then
        throttle = math.min(throttle, 0.5)
    end
    if not d.lastTurn or (d.lastTurn > 0) ~= (turn > 0) then d.turnSince = now end
    d.lastTurn = turn
    trace(d, me, now, log, string.format, "err=%.2f rays=%.1f/%.1f/%.1f of %.1f vehicle=%.1f avoid=%.2f throttle=%.2f turn=%.2f wp=%d/%d goal=%.0f m",
        error, l, m, r, length, vehicleDistance, d.avoid, throttle, turn, index, path and #path or 0, flat(goal, position))
    return throttle, turn
end

driving.FIGHT_RANGE = FIGHT_RANGE
return driving
