local BadGoals = require("./Movement/BadGoals")
local Log = require("./Log")
local modes = {}
local currentLevel = ""
local focusLogged = ""
local gameLimits = {}

-- Called on Level:Loaded; lets the planner recognise the Harbor-style water maps for focused objective play.
function modes.setLevel(level)
    currentLevel = level or ""
    gameLimits = {} -- read the mode's player count again for the new level
    focusLogged = ""
end

-- Fallback when the game's own mode config can't be read.
local limits = {
    conquest0 = 64, teamdeathmatch0 = 24, domination0 = 24, rush0 = 24,
    tugofwar0 = 32, breakthrough0 = 40, breakthroughlarge0 = 64,
    possession0 = 24, zonecontrol0 = 24, airassault0 = 24,
}

-- The mode's player count from the game, as Tonga-Bots' modePlayerCount: the GameModeConfiguration asset
-- (BF1 gameplay/gamemodes/gamemodeconfig) lists a GameModeSize per mode (Name / MetaIdentifier, PlayerCount).
local function gameLimit(mode)
    local ok, count = pcall(function()
        local container = ResourceManager:SearchForDataContainer("Gameplay/GameModes/GameModeConfig")
        if not container or not GameModeConfiguration or not container:Is("GameModeConfiguration") then return nil end
        local base = string.gsub(mode, "%d+$", "")
        for _, information in ipairs(GameModeConfiguration(container).Information or {}) do
            for _, size in ipairs(information.Sizes or {}) do
                local name = string.lower(size.Name or "")
                local meta = string.lower(size.MetaIdentifier or "")
                if (name == base or meta == base or meta == mode) and (size.PlayerCount or 0) > 0 then
                    return size.PlayerCount
                end
            end
        end
        return nil
    end)
    return ok and count or nil
end

function modes.limit(mode)
    if gameLimits[mode] == nil then
        local count = gameLimit(mode)
        gameLimits[mode] = count or false
        Log.Info(string.format("mode %s: %d players (%s)", mode, count or limits[mode] or 64,
            count and "GameModeConfig" or "built-in table"))
    end
    return gameLimits[mode] or limits[mode] or 64
end

-- Rush exposes sector bases, but no crate iterator on BF1. Match the active
-- defender base on Amiens to recorded interaction spots (Bf1RushObjectives
-- and rush0.crate-spots). The server still decides whether Use is accepted.
local v = vector.create
local amiens = {
    {v(52,65,83), v(105.03,66.57,112.19), v(138.30,64.41,67.42)},
    {v(93,64,8), v(118.30,67.97,69.16), v(158.70,64.19,23.62)},
    {v(3,64,4), v(38.17,65.38,54.55), v(72.84,64.37,20.98)},
    {v(9,64,21), v(41.41,65.11,57.45), v(85.45,64.42,33.22)},
    {v(-14,64,-121), v(-9.63,68.01,-23.30), v(14.25,68,-57.25)},
    {v(-9,64,-113), v(2.70,68.03,-16.30), v(3.30,64.12,7.02)},
    {v(-158,64,-94), v(-78.19,63.95,-112.06), v(-75.12,67.88,-74.95),
        v(-72.70,64.25,-94.93), v(-57.20,64.12,-114.54)},
    {v(-255,66,-58), v(-184.52,66.29,-62.37), v(-175.80,63.05,-102.77)},
}

function modes.rush(level, base)
    local targets = {}
    if not base or not string.find(string.lower(level), "mp_amiens", 1, true) then return targets end
    for i, sector in amiens do
        if vector.magnitude(base - sector[1]) > 3 then continue end
        for j = 2, #sector do
            local pos = sector[j]
            if Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(pos, 1) then continue end
            table.insert(targets, {id = "rush" .. i .. "/" .. j, position = pos, team = 2,
                radius = 1.4, interact = true, interactTeam = 1, attacker = 1, defender = 2,
                armed = false, source = "recorded"})
        end
        break
    end
    return targets
end

-- Before the first supply drop, approach the middle of the playable lanes.
-- These rally points are discarded as soon as a real capture point activates.
function modes.rally(bases)
    local result = {}
    for i, own in bases[1] do
        local closest, distance = nil, math.huge
        for _, other in bases[2] do
            local d = vector.magnitude(own - other)
            if d < distance then closest, distance = other, d end
        end
        if closest then
            table.insert(result, {id = "rally" .. i, team = 0, radius = 20,
                position = (own + closest) * 0.5})
        end
    end
    return result
end

-- Keep the interaction spot free for a teammate. Only one pair follows
-- each player and only in modes where the host lacks a crate/carrier API.
local function escort(mode, bots, rows, flags)
    local owned, assigned = {}, {}
    for _, bot in bots do owned[bot.id] = true end
    for id, player in rows do
        if owned[id] or player.health == 0 or player.inVehicle or not player.position then continue end
        local near
        for _, flag in ipairs(flags) do
            if flag.interact and vector.magnitude(flag.position - player.position) < 14 then
                near = flag
                break
            end
        end
        if not near and #flags > 0 and mode ~= "possession0" then continue end
        if not near and mode == "possession0" and #flags > 0 then
            -- The marker can remain at the pickup point. Retain the escort
            -- only while a bot is still close enough to follow the player.
            local following = false
            for _, bot in bots do
                local me = rows[bot.id]
                if bot.escort == id and me and vector.magnitude(me.position - player.position) < 24 then
                    following = true
                    break
                end
            end
            if not following then continue end
        end
        for _, bot in bots do
            local me = rows[bot.id]
            if bot.team ~= player.team or not me or me.health == 0 or me.inVehicle then continue end
            if near and bot.order and bot.order.interact and bot.order.id == near.id then
                bot.order = {id = near.id .. "/cover", position = near.position, radius = 15}
            end
        end
        for side = -1, 1, 2 do
            local best, distance = nil, 55
            for _, bot in bots do
                local me = rows[bot.id]
                if assigned[bot] or bot.team ~= player.team or not me or me.health == 0 or me.inVehicle then continue end
                local d = vector.magnitude(me.position - player.position)
                if bot.escort == id then d -= 8 end
                if d < distance then best, distance = bot, d end
            end
            if not best then break end
            local center = near and near.position or player.position
            local offset = v(player.fwdZ or 1, 0, -(player.fwdX or 0)) * (side * 6)
            local pos = center + offset
            if Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(pos, player.team) then continue end
            assigned[best] = id
            best.order = {id = "escort/" .. id .. "/" .. side, position = pos, radius = 5}
        end
    end
    for _, bot in bots do bot.escort = assigned[bot] end
end

-- A single active Frontlines flag can attract both full teams. Spread
-- approaches within its radius, preserving the original ID for reassignment.
local function approaches(flag, team)
    local result = {flag}
    if not flag.radius or flag.radius < 6 or flag.interact or not NavMesh or not NavMesh.Snap
        or not NavMesh:IsAvailable() then return result end
    local offset = math.min(10, flag.radius * 0.5)
    for _, axis in {v(1,0,0), v(0,0,1), v(-1,0,0), v(0,0,-1)} do
        local pos = NavMesh:Snap(flag.position + axis * offset)
        if not pos or math.abs(pos.y - flag.position.y) > 2
            or vector.magnitude(pos - flag.position) > flag.radius * 0.6
            or (Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(pos, team)) then continue end
        if not NavMesh:CanGoStraight(pos, flag.position) then continue end
        local point = table.clone(flag)
        point.position, point.radius = pos, flag.radius * 0.55
        table.insert(result, point)
    end
    return result
end

-- Rush orders are role-aware: attackers arm unarmed crates (one runner per
-- pair, the partner covers) and guard armed charges; defenders defuse an
-- armed charge and otherwise guard the unarmed crates without pressing Use.
-- Every crate site comes from the live interaction entities (Objectives/Rush),
-- with the recorded Amiens spots or the active base as fallback.
local function planRush(bots, rows, flags)
    local attacker = flags.attacker or (flags[1] and flags[1].attacker) or 1
    local defender = flags.defender or (flags[1] and flags[1].defender) or (3 - attacker)
    for team = 1, 2 do
        local teamBots = {}
        for _, bot in bots do
            if bot.team == team then table.insert(teamBots, bot) end
        end
        local previous = {}
        for _, bot in teamBots do
            previous[bot] = bot.order and bot.order.site
            bot.order = nil
        end
        local choices, armedExists = {}, false
        for _, site in ipairs(flags) do
            if site.armed then armedExists = true end
        end
        for _, site in ipairs(flags) do
            if team == attacker or not armedExists or site.armed then
                table.insert(choices, {site = site, assigned = 0})
            end
        end
        if #choices > 0 then
            local groups = {}
            for i = 1, #teamBots, 2 do
                local pair = {teamBots[i]}
                if teamBots[i + 1] then pair[2] = teamBots[i + 1] end
                table.insert(groups, pair)
            end
            for _, pair in ipairs(groups) do
                local best, bestCost
                for _, choice in ipairs(choices) do
                    local site = choice.site
                    local cost, count = 0, 0
                    for _, bot in ipairs(pair) do
                        local row = rows[bot.id]
                        if row and row.health ~= 0 and row.position then
                            cost += vector.magnitude(row.position - site.position)
                            count += 1
                        end
                    end
                    cost = count > 0 and cost / count or 1000
                    for _, bot in ipairs(pair) do
                        if previous[bot] == site.id then cost -= 12 end
                    end
                    -- Split pairs across the crates; an armed charge draws both
                    -- teams: attackers to guard it, defenders to defuse it now.
                    cost += choice.assigned * (team == defender and 60 or 85)
                    if site.base then cost -= 20 end
                    if site.armed then cost -= team == defender and 40 or 30 end
                    if not bestCost or cost < bestCost then best, bestCost = choice, cost end
                end
                if best then
                    best.assigned += 1
                    local site = best.site
                    local runner
                    if site.interact and not site.base and team == (site.interactTeam or attacker) then
                        local nearest
                        for index, bot in ipairs(pair) do
                            local row = rows[bot.id]
                            if row and row.health ~= 0 and row.position and not row.inVehicle then
                                local d = vector.magnitude(row.position - site.position)
                                if not nearest or d < nearest then runner, nearest = index, d end
                            end
                        end
                    end
                    for index, bot in ipairs(pair) do
                        local slot = ((best.assigned - 1) * 2 + index - 1) % 8
                        if site.base then
                            bot.order = {id = site.id, site = site.id, position = site.position,
                                radius = site.radius or 12}
                        elseif team == attacker then
                            if site.armed then
                                bot.order = {id = site.id .. "/guard", site = site.id,
                                    position = site.position, radius = 8}
                            elseif index == runner then
                                bot.order = {id = site.id, site = site.id, position = site.position,
                                    radius = site.radius or 1.4, useRadius = site.useRadius, interact = true,
                                    interactTeam = site.interactTeam or attacker, interactWindow = 25,
                                    approachSide = slot, team = site.defender, armed = false}
                            else
                                bot.order = {id = site.id .. "/cover", site = site.id,
                                    position = site.position, radius = 15}
                            end
                        elseif site.armed and not site.base then
                            -- An armed charge is urgent: every defender near it
                            -- holds Use on the disarm interaction (which can sit
                            -- slightly apart from the arm entity) so the first
                            -- one to arrive can defuse.
                            bot.order = {id = site.id, site = site.id,
                                position = site.disarmPosition or site.position,
                                radius = site.radius or 1.4, useRadius = site.useRadius, interact = true,
                                interactTeam = site.interactTeam or defender, interactWindow = 25,
                                approachSide = slot, team = site.attacker, armed = true, urgent = true}
                        else
                            -- Defenders wait on the crate itself: a short Rush fuse
                            -- often leaves no time to run back from a wide guard ring.
                            bot.order = {id = site.id .. "/guard", site = site.id,
                                position = site.position, radius = team == defender and 2.2 or 9}
                        end
                    end
                end
            end
        end
    end
end

-- Rebuild orders from enabled points each objective tick. Work in pairs so
-- reinforcements share a destination without sending everyone to one pole.
function modes.plan(mode, bots, rows, flags)
    if mode == "rush0" or (flags and flags.plant) then
        if flags and #flags > 0 then
            planRush(bots, rows, flags)
        else
            for _, bot in bots do bot.order = nil end
        end
        return
    end
    if mode == "airassault0" then
        -- Estimate the combat centre from both deployment groups once,
        -- before the formations merge. Never anchor to one team's spawn.
        local sum, n, center = {vector.zero,vector.zero}, {0,0}, nil
        for _, bot in bots do
            local row = rows[bot.id]
            center = center or bot.airCenter
            if row and row.inVehicle then
                sum[bot.team] += row.position
                n[bot.team] += 1
            end
        end
        if not center and n[1] > 0 and n[2] > 0 then
            center = (sum[1] / n[1] + sum[2] / n[2]) * 0.5
        end
        for _, bot in bots do bot.airCenter, bot.order = center, nil end
        return
    end
    local compact = mode == "domination0" or mode == "zonecontrol0"
    local sector = mode == "breakthrough0" or mode == "breakthroughlarge0" or mode == "tugofwar0"
        or mode == "rush0"
    for team = 1, 2 do
        local choices, groups, attack = {}, {}, false
        for _, flag in ipairs(flags) do
            if Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(flag.position, team) then continue end
            if flag.team ~= team or flag.contested then attack = true end
            table.insert(choices, {flag = flag, assigned = 0})
        end
        local spread = sector and #choices == 1 and approaches(choices[1].flag, team)
        local owns, sumX, sumZ, count = false, 0, 0, 0
        for _, flag in ipairs(flags) do
            if flag.team == team then owns = true end
        end
        for _, bot in ipairs(bots) do
            if bot.team == team then
                local row = rows[bot.id]
                if row and row.health ~= 0 and row.position then
                    sumX, sumZ, count = sumX + row.position.x, sumZ + row.position.z, count + 1
                end
            end
        end
        -- Harbor Conquest0: attacker pairs all focus ONE reachable enemy flag (mass instead of spreading 7-8
        -- bots per flag, which never out-numbered the defenders) while a team that owns flags keeps guarding
        -- them (the lost flag is still attacked because it is enemy/contested).
        local waterFocus = mode == "conquest0" and count > 0
            and string.find(string.lower(currentLevel), "mp_harbor", 1, true) ~= nil
        if waterFocus and not owns then
            local bestChoice, bestD
            for _, choice in ipairs(choices) do
                local flag = choice.flag
                if not (BadGoals and BadGoals.Near and BadGoals.Near(flag.position)) then
                    local dx, dz = flag.position.x - sumX / count, flag.position.z - sumZ / count
                    local d = dx * dx + dz * dz
                    if not bestD or d < bestD then bestChoice, bestD = choice, d end
                end
            end
            if bestChoice then
                choices = {bestChoice}
                local key = tostring(bestChoice.flag.id)
                if key ~= focusLogged then
                    focusLogged = key
                    Log.Info(string.format("focus flag attacker=%d -> %s at [%.0f, %.0f, %.0f]",
                        team, key, bestChoice.flag.position.x, bestChoice.flag.position.y, bestChoice.flag.position.z))
                end
            end
        end
        for _, bot in bots do
            if bot.team ~= team then continue end
            local pair = groups[#groups]
            if not pair or #pair == 2 then
                pair = {}
                table.insert(groups, pair)
            end
            table.insert(pair, bot)
        end
        for _, pair in groups do
            local best, score = nil, math.huge
            for _, choice in choices do
                local flag = choice.flag
                if attack and flag.team == team and not flag.contested and not (waterFocus and owns) then continue end
                -- A flag whose spot paths keep ending below (Harbor's fort roofs/towers, 11-14 m above the walkable
                -- floor) is marked by BadGoals after two real path failures. Foot pairs skip it and pick the
                -- flags they can actually reach; BadGoals expires entries after 10 minutes.
                if not (pair.mounted == true) and BadGoals and BadGoals.Near and BadGoals.Near(flag.position) then
                    continue
                end
                local cost = 0
                for _, bot in ipairs(pair) do
                    local row = rows[bot.id]
                    if row and row.health ~= 0 then
                        cost += vector.magnitude(row.position - flag.position) / #pair
                    end
                    if bot.order and bot.order.id == flag.id then cost -= 12 end
                end
                cost += choice.assigned * (compact and 45 or sector and 90 or 70)
                if flag.contested then cost -= (flag.team == team and 100 or 45) end
                if cost < score then best, score = choice, cost end
            end
            if best then best.assigned += 1 end
            local runner = pair[1]
            if best and best.flag.interact and pair[2] then
                local first, second = rows[runner.id], rows[pair[2].id]
                if second and second.health ~= 0 and not second.inVehicle
                    and (not first or first.health == 0 or first.inVehicle) then
                    runner = pair[2]
                end
            end
            if best then
                for _, bot in ipairs(pair) do
                    local order = best.flag
                    if spread and best then order = spread[1 + (best.assigned - 1) % #spread] end
                    if mode == "possession0" and best.assigned > 2 then
                        -- Keep patrols moving when the marker does not follow the carrier.
                        order = nil
                    elseif order and order.interact and (bot ~= runner or best.assigned > 2) then
                        -- Cover the approach without blocking the interaction spot.
                        order = {id = order.id .. "/cover", position = order.position, radius = 15}
                    end
                    bot.order = order
                end
            end
        end
    end
    if mode == "rush0" or mode == "possession0" or (mode == "tugofwar0" and #flags == 0) then
        escort(mode, bots, rows, flags)
    end
end

return modes
