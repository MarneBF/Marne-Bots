local config = require("../Shared/Config")
if not PlayerManager.CreatePlayer then
    print("warn", "MARNE-Bots requires MARNE_BOTS=ON")
    return
end
local ai = require("./Movement")
local Log = require("./Log")
local Perf = require("./Perf")
local Governor = require("./Governor")
local Stats = require("./Stats")
local Clock = require("./Clock")
local names = require("./Names")
local loadout = require("./Loadout")
local modes = require("./Modes")
local Rush = require("./Objectives/Rush")
local Report = require("./Report")
local Commands = require("./Commands")
local bots = {}
Report.Install(function() return bots end)
local now, nextBalance, serial = 0, 0, 0
local tickIndex, loggedStride = 0, nil -- simulation ticks (which bots think this tick); the stride last logged
local active, mode, level = false, "", ""
local levelStart, humanLoaded, nextCreate = 0, {}, 0
local rushLogged, rushAttacker, flagsLogged = "", nil, ""
local flags, vehicles, nextFlags = {}, {}, 0
local spawnUsage = {}
local badSpawns = {} -- alternate spot key -> true: a deploy there trapped a bot this level (the deploy loop)
local spawnerKind = {} -- vehicle spawner uniqueId -> "ground" | "boat" | "aircraft" | "train" | "horse" | "other"
local spawnerBehemoth = {} -- vehicle spawner uniqueId -> true for a Behemoth asset
local spawnerBoatClosed = {} -- water maps: spawners learned as non-boats (aircraft/ground) are skipped for crews
local kitChecked = {} -- team -> a spawned player's kit has set its nation this level
local canMount = {} -- team -> below MaxMountedShare this update
-- Water/landing maps (Harbor, Beachhead, Naval): objectives lie beyond deep water, so boats are the way to fight.
local BOAT_MAPS = {"mp_harbor", "mp_beachhead", "mp_naval"}
local function boatMap()
    local lower = string.lower(level or "")
    for _, name in ipairs(BOAT_MAPS) do
        if string.find(lower, name, 1, true) then return true end
    end
    return false
end
local override = nil -- bots wanted until the next map (!bots add / kickall), over config.AutoBotCount
local extra = {0, 0} -- bots a team gets beyond an even split (!bots add <count> <team>)
local humansNow, availableNow = 0, 64 -- as of the last balance
local deployAfter = 0
local capacity = nil -- the server's max player count, read once per level (balance)

local function remove(index)
    local bot = bots[index]
    ai.reset(bot)
    if not bot.handle.isValid or PlayerManager:DeletePlayer(bot.handle) then
        table.remove(bots, index)
    end
end

local function clear()
    active = false
    for i = #bots, 1, -1 do remove(i) end
    if ai.resetObstacles then ai.resetObstacles() end
end

Events:Subscribe("Extension:Unloading", clear)
Events:Subscribe("Server:RoundOver", clear)
Events:Subscribe("Vehicle:Damage", function(vehicle, damage, giver, isBullet, position)
    if config.Debug then
        local kind = ""
        local ok, v = pcall(VehicleEntity, vehicle)
        if ok and v and v.controllableType then
            kind = tostring(v.controllableType)
        end
        Log.Limited("vehicle damage", string.format("vehicle damage %s %.1f bullet=%s giver=%s",
            kind, tonumber(damage) or -1, tostring(isBullet), tostring(giver and giver.name)))
    end
end)
-- A human whose client has the level (Tonga-Bots counts a human for AutoBotsWaitForHuman only from then).
Events:Subscribe("Player:LevelLoaded", function(player)
    if player and player.id then humanLoaded[player.id] = true end
end)

Events:Subscribe("Level:Loaded", function(levelName, gameMode)
    clear()
    ai.levelReset()
    loadout.reset()
    Governor.Reset()
    capacity = nil
    ai.log("nations", names.level(levelName))
    kitChecked = {}
    level = levelName or ""
    modes.setLevel(level)
    mode = string.lower(gameMode or "")
    flags, vehicles, nextFlags = {}, {}, now
    rushLogged, rushAttacker, flagsLogged = "", nil, ""
    spawnUsage = {}
    badSpawns = {}
    spawnerKind, spawnerBehemoth, spawnerBoatClosed = {}, {}, {}
    nextBalance = now
    levelStart, humanLoaded = now, {}
    override, extra = nil, {0, 0}
    -- Wait for the new sector's deployment points after a level transition.
    deployAfter = now + ((mode == "breakthrough0" or mode == "breakthroughlarge0"
        or mode == "zonecontrol0") and 2 or 0)
    active = true
end)

-- How many bots should play, before the server's free slots: "auto" fills up to the mode's player count.
local function wantedBots()
    if override then return override end
    return config.AutoBotCount == "auto" and math.max(0, modes.limit(mode) - humansNow) or config.AutoBotCount
end

local function balance()
    local owned, teams = {}, {0, 0}
    for i = #bots, 1, -1 do
        local bot = bots[i]
        local id = bot.handle.isValid and bot.handle.id
        if id then
            owned[id] = true
            bot.id = id
            local actual = type(bot.handle) == "userdata" and bot.handle.teamId
            if teams[actual] and actual ~= bot.team then
                ai.reset(bot)
                bot.team, bot.order, bot.depot = actual, nil, nil
            end
        else
            ai.reset(bot)
            table.remove(bots, i)
        end
    end
    local humans, loadedHumans, taken = 0, 0, {}
    for _, player in PlayerManager:GetPlayers() do
        if player.name then taken[player.name] = true end
        if not player.isSpectator then
            if not owned[player.id] then
                humans += 1
                if humanLoaded[player.id] or player.hasSoldier then loadedHumans += 1 end
            end
            if teams[player.teamId] then teams[player.teamId] += 1 end
            if config.SoldierNames and teams[player.teamId] and not kitChecked[player.teamId] and player.alive then
                -- The deployed kit (Gameplay/Kits/GERAssault) names the team's nation.
                local ok, kit = pcall(function() return Asset(player.selectedKit).Name end)
                if ok and kit then
                    kitChecked[player.teamId] = true
                    if names.observe(player.teamId, kit) then
                        ai.log("nation", player.teamId, names.nation(player.teamId), kit)
                    end
                end
            end
        end
    end
    -- (Settings:Get walks the type registry: once per level, not every balance.)
    if not capacity then
        local game = Settings:Get("Game")
        capacity = math.min(64, (game and game.MaxPlayerCount) or 64)
    end
    local available = math.max(0, capacity - humans - config.ReserveSlots)
    humansNow, availableNow = humans, available
    local target = wantedBots()
    if config.AutoBotCount == "auto" and not override and config.AutoBotsWaitForHuman and loadedHumans == 0 then
        target = 0
    end
    target = math.clamp(target, 0, available)
    -- The teams' sizes without the bots one was given on purpose: these are kept even.
    local size = {teams[1] - extra[1], teams[2] - extra[2]}
    if #bots > target then
        local larger = size[1] > size[2] and 1 or 2
        for i = #bots, 1, -1 do
            if bots[i].team == larger then return remove(i) end
        end
        remove(#bots)
    elseif #bots == target and math.abs(size[1] - size[2]) > 1 then
        -- Refill the smaller team on the next tick without interrupting live players.
        local larger = size[1] > size[2] and 1 or 2
        for i = #bots, 1, -1 do
            local bot = bots[i]
            if bot.team == larger and not bot.alive and bot.downAt
                and now >= bot.spawnAt and type(bot.handle) == "userdata"
                and not bot.handle.hasSoldier and not bot.handle.inVehicle then
                return remove(i)
            end
        end
    elseif #bots < target and now >= levelStart + (config.AutoBotDelay or 10) and now >= nextCreate then
        nextCreate = now + (config.CreateEvery or 0.25)
        local team = size[1] <= size[2] and 1 or 2
        serial += 1
        local name = config.SoldierNames and names.next(team, taken)
            or string.sub(config.NamePrefix, 1, 9) .. tostring(serial % 1000000)
        local squad = math.floor(teams[team] / 5) + 1
        local handle = PlayerManager:CreatePlayer(name, team, squad)
        if handle then
            table.insert(bots, {handle = handle, id = handle.id, team = team, seed = teams[team],
                airBattle = mode == "airassault0", phase = (serial * 0.618034) % 1, spawnAt = now + 0.25})
        end
    end
end

-- The population side of the chat commands (Commands.lua).
Commands.Install({
    Count = function() return #bots end,
    -- A changed AutoBotCount applies at once. Returns the bots wanted now.
    Apply = function()
        override, extra, nextBalance = nil, {0, 0}, now
        return math.clamp(wantedBots(), 0, availableNow)
    end,
    -- Up to count more bots until the next map, on one team when named. Returns how many fit and the bots wanted now.
    Add = function(count, team)
        local wanted = math.clamp(wantedBots(), 0, availableNow)
        count = math.min(count, availableNow - wanted)
        if count > 0 then
            override, nextBalance = wanted + count, now
            if team then extra[team] += count end
        end
        return count, wanted + count
    end,
    -- No bots until the next map. Returns how many left.
    KickAll = function()
        local before = #bots
        override, extra = 0, {0, 0}
        for i = #bots, 1, -1 do remove(i) end
        return before - #bots
    end,
})

-- More than 150 m (flat) from every human in humans (TONGA's BotManager).
local function farFromHumans(at, humans)
    for _, human in humans do
        if (human.x - at.x) ^ 2 + (human.z - at.z) ^ 2 < 150 * 150 then
            return false
        end
    end
    return true
end

local function each(typeName, cast, fn)
    local it = EntityManager:GetIterator(typeName)
    while true do
        local raw = it:Next()
        if not raw then return end
        local entity = cast(raw)
        if entity and entity.isValid then fn(entity) end
    end
end

-- Capture points (Conquest, Domination, Operations, Frontlines; Rush has its
-- own objectives) and the vehicles infantry may board.
local function objectives()
    flags, vehicles = {}, {}
    if not EntityManager then return end
    if config.Objectives and mode == "rush0" then
        -- Live M-COM interactions identify the active crates on every Rush map.
        -- Fall back to the recorded Amiens crate spots, then to the active
        -- defender base, when the host exposes no crate interactions.
        local base
        each("ServerCapturePointEntity", CapturePointEntity, function(cp)
            if cp.isEnabled and not cp.isCaptureEnabled and cp.team == 2 and cp.transform then
                base = cp
            end
        end)
        local state = Rush.Sites(level, base and (3 - (base.team or 2)) or nil, rushAttacker)
        local source = "entities"
        if #state.sites > 0 then
            rushAttacker = rushAttacker or state.attacker
            flags = state.sites
            flags.attacker, flags.defender = state.attacker, state.defender
        elseif base then
            local goals = modes.rush(level, base.transform.trans)
            if #goals > 0 then
                flags, source = goals, "recorded"
                flags.attacker, flags.defender = 1, 2
            else
                -- No crate data for this map or sector: still send both teams
                -- to the active sector so attackers push and defenders hold.
                flags = {{id = "rushbase/" .. tostring(base.uniqueId), base = true,
                    position = ai.captureGround(base.transform.trans), team = base.team, radius = 12}}
                source = "base"
                flags.attacker, flags.defender = 1, base.team or 2
            end
        else
            flags = {}
        end
        local signature = source .. ":" .. tostring(flags.attacker) .. ":" .. tostring(flags.defender)
        for _, site in ipairs(flags) do
            signature ..= ":" .. tostring(site.id) .. (site.armed and "A" or "U")
        end
        if signature ~= rushLogged then
            rushLogged = signature
            Log.Limited("rush sites", string.format("rush: %s attacker=%s defender=%s crates=%d (%s)",
                source, tostring(flags.attacker), tostring(flags.defender), #flags,
                table.concat((function()
                    local parts = {}
                    for i, site in ipairs(flags) do
                        parts[i] = string.format("%s%s@%.0f,%.0f,%.0f", tostring(site.id),
                            site.armed and " armed" or "", site.position.x, site.position.y, site.position.z)
                    end
                    return parts
                end)(), ", ")))
        end
    elseif config.Objectives then
        local bases = {{}, {}}
        each("ServerCapturePointEntity", CapturePointEntity, function(cp)
            if mode == "zonecontrol0" and cp.isEnabled and not cp.isCaptureEnabled
                and bases[cp.team] and cp.transform then
                table.insert(bases[cp.team], cp.transform.trans)
            end
            -- War Pigeons reports an enabled neutral marker with capture disabled.
            -- Its LocationNameSid varies by map, so accept any such neutral
            -- point as well as the historical "A" name.
            local marker = mode == "possession0"
                and (cp.name == "A" or (cp.team == 0 and not cp.isCaptureEnabled))
            local transform = cp.isEnabled and (cp.isCaptureEnabled or marker) and cp.transform
            if transform then
                -- Capture point transforms sit at the top of the pole; flags
                -- and the War Pigeons marker are interacted with on the ground.
                table.insert(flags, {id = cp.uniqueId, position = ai.captureGround(transform.trans),
                    team = cp.team, contested = cp.isContested, radius = marker and 1.4 or math.max(3, cp.radius or 6),
                    interact = marker})
            end
        end)
        if mode == "zonecontrol0" and #flags == 0 then flags = modes.rally(bases) end
        -- Frontlines' final phase and any Operations end sector can fall back
        -- to plant/defuse objectives when no capture point is active.
        if #flags == 0 and (mode == "tugofwar0" or mode == "breakthrough0"
            or mode == "breakthroughlarge0") then
            local state = Rush.Sites(level, nil)
            if #state.sites > 0 then
                flags = state.sites
                flags.attacker, flags.defender = state.attacker, state.defender
                flags.plant = true
                Log.Limited("plant sites", string.format("plant objectives: attacker=%d defender=%d crates=%d",
                    flags.attacker, flags.defender, #flags))
            end
        end
    end
    if config.DebugLog and mode ~= "rush0" then
        local parts = {}
        for _, flag in ipairs(flags) do
            parts[#parts + 1] = string.format("%s:team%s%s", tostring(flag.id), tostring(flag.team),
                flag.contested and "*" or "")
        end
        local signature = mode .. "|" .. table.concat(parts, ",")
        if #parts > 0 and signature ~= flagsLogged then
            flagsLogged = signature
            Log.Limited("objective state", "objective state " .. signature)
        end
    end
    local groundVehicles
    if config.VehicleObstacles then groundVehicles = {} end
    if config.Vehicles or groundVehicles then
        each("ServerVehicleEntity", VehicleEntity, function(v)
            local transform = v.transform
            if not transform or not transform.trans then return end
            local kind = ai.vehicleKind(v.controllableType)
            if groundVehicles and kind == "ground" then
                local health, maximum = v.health, v.maxHealth
                local dead = health ~= nil and health <= 0
                local empty = dead
                if not dead then
                    local count = v.entryCount or 0
                    empty = count > 0
                    for seat = 0, count - 1 do
                        if v:GetPlayerInEntry(seat) then empty = false; break end
                    end
                end
                table.insert(groundVehicles, {id = v.uniqueId, position = transform.trans,
                    forward = transform.forward, empty = empty, health = health, maxHealth = maximum})
            end
            if config.Vehicles and v.acceptsPlayers and ai.vehicleEnabled(kind, v.controllableType) then
                table.insert(vehicles, {entity = v, team = v.team, position = transform.trans,
                    seats = v.entryCount or 0, kind = kind})
            end
        end)
    end
    if groundVehicles then ai.updateVehicleObstacles(groundVehicles, now) end
    -- Drivers steer around every ground vehicle, also while their team can't board more.
    ai.allVehicles = vehicles
end

-- BF1's vehicle spawner data has no readable Blueprint, so a spawner's
-- vehicle is only known after a bot spawned with it (checkCrew).
local function classify(spawn)
    return spawnerKind[spawn.uniqueId] or "unknown"
end

local function crews(team)
    local count = 0
    for _, bot in bots do
        if bot.team == team and bot.alive and type(bot.handle) == "userdata"
            and bot.handle.inVehicle and bot.handle.controlledEntryId == 0 then count += 1 end
    end
    return count
end

-- A crew kit or vehicle customization for the team: the configured one,
-- else an enabled bundle matching the spawner's known kind (ground until
-- the spawner's vehicle is known). The spawner decides the vehicle.
local function crewName(spawn, team)
    local kit = config.VehicleKits[team]
    if kit then return kit end
    return ai.chooseVehicleBundle(spawn:GetVehicleBundles(team),
        mode == "airassault0" and "aircraft" or spawnerKind[spawn.uniqueId])
end

local function deployVehicle(bot)
    if not config.Vehicles or not canMount[bot.team] or not EntityManager or type(bot.handle) ~= "userdata" then
        return false
    end
    -- On water maps almost every objective is across deep water; give the crew slots to boats: higher crew chance
    -- and cap, known boat spawners first, unknown spawners probed once to learn them (checkCrew closes non-boats).
    local boats = boatMap()
    local chance = boats and 0.85 or config.CrewChance
    local maxCrews = boats and 10 or config.MaxCrewsPerTeam
    if mode ~= "airassault0" and (math.random() >= chance or crews(bot.team) >= maxCrews) then
        return false
    end
    local spawn, probe = nil, nil
    local it = EntityManager:GetIterator("ServerBFSoldierSpawnEntity")
    while true do
        local raw = it:Next()
        if not raw then break end
        local candidate = VehicleSpawnerEntity(raw)
        if candidate and candidate.isValid then
            local known = spawnerKind[candidate.uniqueId]
            if candidate.team == bot.team and candidate.isEnabled and candidate.offersVehicles
                and candidate.vehicleReady and not candidate.reservedBy and (known or classify(candidate)) ~= "other"
                and (not known or (ai.vehicleEnabled(known)
                    and (not spawnerBehemoth[candidate.uniqueId] or config.Behemoths ~= false))) then
                -- Supply Drop leaves some cavalry/vehicle spawners enabled
                -- beyond the current play area on MP_Valley.
                if mode == "zonecontrol0" and Game and Game.IsOutsideCombatArea and candidate.transform
                    and Game:IsOutsideCombatArea(candidate.transform.trans, bot.team) then
                elseif boats then
                    if known == "boat" then
                        spawn = spawn or candidate
                    elseif not known and not spawnerBoatClosed[candidate.uniqueId] then
                        probe = probe or candidate
                    end
                else
                    spawn = spawn or candidate
                end
            end
        end
    end
    spawn = spawn or probe
    if not spawn then return false end
    local name = crewName(spawn, bot.team)
    local unlocks = name and loadout.selectCrew(bot, name, config.VehiclePreferences)
    local result = unlocks and bot.handle:SpawnInVehicle(spawn)
    ai.log("crew", bot.id, spawn.uniqueId, spawnerKind[spawn.uniqueId], name, unlocks, result)
    if result == 0 then
        bot.crewSpawner = spawn.uniqueId
        return true
    end
    return false
end

-- Enabled foot spawn candidates (vehicle spawners are left to deployVehicle).
-- BF1 stores the actual deployment positions of a team's spawn entity in its
-- AlternateSpawns links; use those so multiple bots are distributed instead
-- of all using the native single selection.
local function spawnCandidates(team)
    if not config.SmartSpawns or not EntityManager or not SpawnEntity then return {} end
    local list = {}
    local it = EntityManager:GetIterator("ServerCharacterSpawnEntity")
    while true do
        local raw = it:Next()
        if not raw then break end
        local typeName
        if type(raw) == "userdata" or type(raw) == "table" then
            local ok, info = pcall(function() return raw.typeInfo end)
            if ok and info then typeName = info.name end
        end
        if typeName ~= "ServerBFSoldierSpawnEntity" then
            local spawn = SpawnEntity(raw)
            if spawn and spawn.isValid and spawn.team == team and spawn.isEnabled
                and spawn.transform and spawn.transform.trans then
                local alts = spawn.alternateSpawns
                local count = 0
                if alts then
                    for i, alt in ipairs(alts) do
                        local tr = alt.transform
                        if alt.enabled ~= false
                            and (alt.team == nil or alt.team == 0 or alt.team == team)
                            and tr and tr.trans then
                            count += 1
                            table.insert(list, {entity = spawn, team = team, enabled = true,
                                position = tr.trans, forward = tr.forward, index = i,
                                priority = alt.priority or 1, fallback = alt.useAsFallback == true,
                                key = tostring(spawn.uniqueId) .. ":" .. tostring(i)})
                        end
                    end
                end
                if count == 0 then
                    table.insert(list, {entity = spawn, team = team, enabled = true,
                        position = spawn.transform.trans, index = nil,
                        priority = 1, fallback = false,
                        key = tostring(spawn.uniqueId) .. ":0"})
                end
            end
        end
    end
    return list
end

-- Pick a distributed spawn point: avoid enemies and crowded points, rotate
-- through recently used points, and keep objective modes near the objective.
local function chooseSpawn(bot, soldiers, now)
    if type(bot.handle) ~= "userdata" or not bot.handle.SpawnOnSpawnPoint then return nil end
    local list = spawnCandidates(bot.team)
    if #list == 0 then return nil end
    local objective = bot.order and bot.order.position
    if not objective and #flags > 0 and flags[1] then objective = flags[1].position end
    local pool = list
    if objective then
        local nearest = math.huge
        for _, c in list do
            local d = vector.magnitude(c.position - objective)
            if d < nearest then nearest = d end
        end
        local near = {}
        local limit = nearest + 80
        for _, c in list do
            if vector.magnitude(c.position - objective) <= limit then table.insert(near, c) end
        end
        if #near > 0 then pool = near end
    end
    local best, bestScore
    for idx, c in pool do
        if Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(c.position, bot.team) then continue end
        if badSpawns[c.key] then continue end
        local score = objective and (vector.magnitude(c.position - objective) * 3) or 0
        if soldiers then
            local nearestEnemy, nearestMate, mates = 80, 80, 0
            for _, row in soldiers do
                if row.health ~= 0 and row.position then
                    local d = vector.magnitude(row.position - c.position)
                    if row.team == bot.team then
                        if d < 8 then mates += 1 end
                        if d < nearestMate then nearestMate = d end
                    elseif row.team and row.team > 0 then
                        if d < nearestEnemy then nearestEnemy = d end
                    end
                end
            end
            if nearestEnemy < 30 then score += (30 - nearestEnemy) * 10 end
            if mates > 0 then score += mates * 160 end
            if nearestMate < 6 then score += (6 - nearestMate) * 35 end
        end
        local last = spawnUsage[c.key]
        if last and now - last < 20 then score += (20 - (now - last)) * 25 end
        if c.fallback then score += 900 end
        score -= math.min(c.priority or 1, 10) * 3
        score += ((idx * 37 + (bot.seed or 0) * 17) % 23) * 0.01
        if not bestScore or score < bestScore then best, bestScore = c, score end
    end
    return best
end

-- An infantry deploy on one of the team's spawn points: distributed alternate
-- points where available, else the seed-picked spawn loop as a fallback. The
-- spawn is native (the spawner picks its own point); the bot is then moved to
-- the alternate point chosen here, as TONGA's BotSpawner places its bots.
local function deployInfantry(bot, soldiers, now)
    if not EntityManager or not loadout.selectInfantry(bot) then return false end
    if config.SmartSpawns then
        local choice = chooseSpawn(bot, soldiers, now)
        if choice then
            local result = bot.handle:SpawnOnSpawnPoint(choice.entity, bot.seed)
            if result == 0 then
                -- Moved on its first update: until then the new soldier has no position, so the player has no soldier.
                bot.place = choice.index and {position = choice.position, key = choice.key} or nil
                spawnUsage[choice.key] = now
                return true
            end
        end
    end
    local spawns, it = {}, EntityManager:GetIterator("ServerCharacterSpawnEntity")
    while #spawns < 128 do
        local raw = it:Next()
        if not raw then break end
        local spawn = SpawnEntity(raw)
        if spawn and spawn.isValid and spawn.team == bot.team and spawn.isEnabled then
            table.insert(spawns, spawn)
        end
    end
    for attempt = 0, math.min(#spawns, 16) - 1 do
        local spawn = spawns[(bot.seed + attempt) % #spawns + 1]
        if bot.handle:SpawnOnSpawnPoint(spawn) == 0 then return true end
    end
    return false
end

-- A spawner whose asset could not be read may still hand out a different
-- vehicle. Learn its kind from the spawned vehicle; leave disabled or
-- unsupported vehicles at once and do not use that spawner again.
local function checkCrew(bot)
    local id = bot.crewSpawner
    if not id then return end
    if not bot.handle.inVehicle then
        bot.crewSpawner = nil
        return
    end
    local v = bot.handle.vehicle
    if not v or not v.isValid then return end
    bot.crewSpawner = nil
    local name = v.controllableType
    local kind = ai.vehicleKind(name)
    ai.log("crew vehicle", bot.id, id, name, kind)
    spawnerKind[id] = kind or "other"
    spawnerBehemoth[id] = ai.isBehemoth(name)
    -- On water maps only boats move toward the objectives across the water; don't spend more crews on airships,
    -- aircraft or ground spawners once they have been identified. Leave those vehicles at once: airship/aircraft
    -- crews flew out of the combat area and died as Deserters (6 on Harbor Conquest0), ground hulls are useless.
    if boatMap() and kind ~= "boat" then
        spawnerBoatClosed[id] = true
        -- Ground hulls and fixed-wing aircraft (Bristol/Halberstadt at the Harbor airfields) are useless for the
        -- water objectives and their crews bailed at y~235 only to die as SoldierCollision on Harbor Conquest0
        -- (3 suicides 4 s after wrecked exits). Get those crews out at spawn; keep only the behemoth airship
        -- crew inside (exiting at y~175 stranded soldiers on its hull).
        if kind ~= "aircraft" or not ai.isBehemoth(name) then
            ai.log("crew skip", bot.id, id, name, kind or "other")
            bot.handle:ExitVehicle()
            return
        end
    end
    if not ai.vehicleEnabled(kind, name) then bot.handle:ExitVehicle() end
end

-- How long a downed bot waits: longer while a medic bot is on its way.
local function rescued(id)
    for _, bot in bots do
        if bot.rescue and bot.target == id then return true end
    end
    return false
end

-- BF1 may omit mounted players from GetSoldierSnapshot entirely.
local function addCrew(soldiers, player)
    local vehicle = player.vehicle
    local transform = vehicle and vehicle.transform or player.seatTransform
    if not transform then return end
    local f = transform.forward
    soldiers[player.id] = {id = player.id, player = player, team = player.teamId,
        inVehicle = true, position = transform.trans, fwdX = f.x, fwdY = f.y, fwdZ = f.z}
end

local function joinCrew(bot, soldiers)
    if not config.Vehicles or not config.SquadVehicles or not canMount[bot.team]
        or type(bot.handle) ~= "userdata" then return false end
    local squad = bot.handle.squadId
    if not squad or squad == 0 or not loadout.selectInfantry(bot) then return false end
    for _, row in soldiers do
        if row.inVehicle and row.team == bot.team and row.player.squadId == squad
            and row.player.controlledEntryId == 0 then
            if mode == "zonecontrol0" and Game and Game.IsOutsideCombatArea
                and Game:IsOutsideCombatArea(row.position, bot.team) then continue end
            local v = row.player.vehicle
            if v and v.isValid and v.team == bot.team and v.acceptsPlayers and v.entryCount > 1
                and ai.vehicleEnabled(ai.vehicleKind(v.controllableType), v.controllableType)
                and (v.health or 0) > 0 and ai.gunners(v, v.entryCount) < config.MaxGunners
                and bot.handle:SpawnOnVehicle(v) == 0 then
                ai.log("squad vehicle", bot.id, v.controllableType)
                return true
            end
        end
    end
    return false
end

-- The bots' tick. Perf times its parts (TEST PERF every Config.SummaryPeriod, with DebugLog), as TONGA's init.lua does.
local function update(dt)
    local start = Perf.Start()
    now += dt
    if now >= nextBalance then
        nextBalance = now + 0.25
        balance()
    end
    Perf.Stop("balance", start)
    if #bots == 0 then return end
    start = Perf.Start()
    local refresh = now >= nextFlags
    if refresh then
        nextFlags = now + config.ObjectiveInterval
        objectives()
    end
    Perf.Stop("objectives", start)
    start = Perf.Start()
    local soldiers = {}
    for _, soldier in PlayerManager:GetSoldierSnapshot() do soldiers[soldier.id] = soldier end
    for _, player in PlayerManager:GetPlayers() do
        -- (A snapshot row already has inVehicle: only players without one need the native read.)
        if not soldiers[player.id] and player.inVehicle then addCrew(soldiers, player) end
    end
    Perf.Stop("snapshot", start)
    start = Perf.Start()
    ai.tick(dt, soldiers)
    Perf.Stop("ai.tick", start)
    start = Perf.Start()
    if refresh then
        modes.plan(config.Objectives and mode or "", bots, soldiers, flags)
        if config.Objectives and config.Debug and (mode == "rush0" or (flags and flags.plant)) then
            local arm, defuse, guard, cover = 0, 0, 0, 0
            for _, bot in bots do
                local order = bot.order
                if order and order.site then
                    if order.interact then
                        if order.armed then defuse += 1 else arm += 1 end
                    elseif order.id and string.sub(order.id, -6) == "/cover" then
                        cover += 1
                    else
                        guard += 1
                    end
                end
            end
            Log.Limited("rush orders", string.format("rush orders: arm=%d defuse=%d guard=%d cover=%d sites=%d",
                arm, defuse, guard, cover, #flags))
        end
    end
    Perf.Stop("modes", start)
    -- Keep most of each team on foot: vehicles alone do not hold flags.
    local mounted, members = {0, 0}, {0, 0}
    for _, bot in bots do
        local row = soldiers[bot.id]
        if members[bot.team] then
            members[bot.team] += 1
            if row and row.inVehicle then mounted[bot.team] += 1 end
        end
    end
    local function updateCapacity(team)
        -- Water maps live from boats/landing craft: allow a larger share of the team to crew them.
        local share = boatMap() and 0.5 or config.MaxMountedShare
        canMount[team] = mode == "airassault0" or mounted[team] + 1 <= math.max(1, members[team] * share)
    end
    updateCapacity(1)
    updateCapacity(2)
    -- Governor, distance part (TONGA's BotManager): under load, a bot more than 150 m from every human thinks only every
    -- 2nd / 3rd time, keeping its last input in between. Only with humans on the server.
    local farEvery = Governor.FarThinkEvery()
    local humans = nil
    if farEvery > 1 then
        local botIds = {}
        for _, bot in bots do botIds[bot.id] = true end
        humans = {}
        for id, row in soldiers do
            if not botIds[id] and row.health ~= 0 then table.insert(humans, row.position) end
        end
        if #humans == 0 then humans = nil end
    end
    -- TONGA's BotManager: the brain thinks at 30 Hz, `stride` ticks a think (30 Hz -> 1, 60 -> 2), bots spread over
    -- them by player id, keeping their last input in between (the C++ feed steps them every stride ticks too).
    local stride = math.max(1, math.floor(Clock.TickRate() / 30 + 0.5))
    if stride ~= loggedStride then
        loggedStride = stride
        Log.Info(string.format("server tick rate %.0f Hz - the brain thinks every %d tick(s)", Clock.TickRate(), stride))
    end
    tickIndex += 1
    local spawnWork = 0
    local deploys = 0 -- (at most 2 a tick, as TONGA paces its spawns: a wave's deploys don't land on one tick)
    for _, bot in bots do
        local me = soldiers[bot.id]
        if me and me.health ~= 0 then
            bot.alive = true
            -- (TONGA's BotManager: a bot leaving man-down gets 10 s to stand up - a revived soldier comes back prone.)
            if bot.wasDown then
                bot.wasDown = false
                bot.reviveStandUntil = now + 10
            end
            if bot.reviveStandUntil then
                if now >= bot.reviveStandUntil then
                    bot.reviveStandUntil = nil
                elseif me.soldier and me.pose == CharacterPoseType.CharacterPoseType_Prone
                    and not (bot.move and bot.move.prone) then
                    me.soldier:SetPose(CharacterPoseType.CharacterPoseType_Stand, true, true)
                    bot.reviveStandUntil = nil
                    Stats.Add("stoodUpAfterRevive")
                end
            end
            if ai.fellThroughWorld and ai.fellThroughWorld(bot, me, now) and me.soldier and me.soldier.Despawn then
                ai.log("invalid deployment", bot.id, me.position.y)
                ai.reset(bot)
                me.soldier:Despawn()
                continue
            end
            -- A deploy on a chosen alternate point (deployInfantry): the soldier moves there on its first update.
            if bot.place and me.soldier then
                local from = me.soldier.position
                local moved = me.soldier:SetPosition(bot.place.position)
                Log.Limited("spawn place", string.format("spawn place %s: alternate %s %s, moved %.1f m",
                    tostring(bot.handle.name), bot.place.key, moved and "ok" or "REFUSED",
                    from and vector.magnitude(from - bot.place.position) or -1))
                bot.spawnSpot = moved and {key = bot.place.key, position = bot.place.position, at = Clock.now} or nil -- (Steering's clock: trappedAt)
                bot.trappedAt = nil
                bot.place = nil
            end
            -- A deploy spot that traps: repeatedly long-stuck soon after deploying there and still beside it. The spot is
            -- never chosen again this level and the bot deploys elsewhere (MP_Amiens' Conquest alternate at (-55.8, -107.3)
            -- sits in a barrel pile: three bots stood stuck there for minutes, RE/Investigations/BakedNavmesh.md).
            local spot = bot.spawnSpot
            if spot and bot.trappedAt and me.soldier and me.soldier.Despawn then
                if bot.trappedAt - spot.at < 150 and vector.magnitude(me.position - spot.position) < 4 then
                    badSpawns[spot.key] = true
                    Stats.Add("spawnSpotsTrapped")
                    Log.Limited("spawn trap", string.format("spawn trap %s: stuck beside alternate %s at [%.1f, %.1f, %.1f] - spot dropped, redeploying",
                        tostring(bot.handle.name), spot.key, spot.position.x, spot.position.y, spot.position.z))
                    bot.spawnSpot, bot.trappedAt = nil, nil
                    ai.reset(bot)
                    me.soldier:Despawn()
                    continue
                end
                bot.spawnSpot = nil -- got away from it, or stuck elsewhere later: not the spot's fault
            end
            -- Wedged for good: repeated long stucks at one spot (within 1 m) for over 60 s. A soldier clipped into static
            -- collision (MP_Amiens (135.6, 64.7, 90.2): rubble all round, a ceiling 0.33 m over its feet) gets out by no
            -- route or vault. As a fallen-through soldier: redeployed, and the spot hard-blocked so routes keep off it.
            local wedge = bot.wedge
            if wedge and bot.trappedAt and bot.trappedAt - wedge.since > 60 and me.soldier and me.soldier.Despawn
                and vector.magnitude(me.position - wedge.position) < 1.5 then
                NavMesh:MarkHardBlocked(wedge.position, 2.0, 600)
                Stats.Add("wedgedRedeploys")
                Log.Limited("wedged", string.format("wedged %s: stuck at [%.1f, %.1f, %.1f] for %.0f s - spot blocked, redeploying",
                    tostring(bot.handle.name), wedge.position.x, wedge.position.y, wedge.position.z, bot.trappedAt - wedge.since))
                bot.wedge, bot.trappedAt, bot.spawnSpot = nil, nil, nil
                ai.reset(bot)
                me.soldier:Despawn()
                continue
            end
            -- Each new soldier gets its kit's weapons once.
            if me.soldier and bot.armed ~= me.soldier then
                bot.armed = me.soldier
                loadout.arm(bot)
            end
            if bot.crewSpawner then checkCrew(bot) end
            -- (TONGA's think time: a skipped bot's next think gets the time since its last, capped at 0.25 s.)
            bot.thinkTime = (bot.thinkTime or 0) + dt
            local thinks = (tickIndex + bot.id) % stride == 0
            if thinks and humans then
                bot.farTurn = (bot.farTurn or math.random(1, 7)) + 1 -- (each bot its own slot)
                if bot.farTurn % farEvery ~= 0 and farFromHumans(me.position, humans) then
                    thinks = false
                    bot.farSkipped = (bot.farSkipped or 0) + 1
                end
            end
            if not thinks then
                continue -- (keeps last tick's input)
            end
            local thinkDt = math.min(bot.thinkTime, 0.25)
            bot.thinkTime = 0
            start = Perf.Start()
            ai.update(bot, me, soldiers, now, thinkDt, flags, canMount[bot.team] and vehicles or nil)
            Perf.Stop(me.inVehicle and "ai.update vehicle" or "ai.update foot", start)
            if bot.boarded then
                mounted[bot.team] += 1
                updateCapacity(bot.team)
            end
        elseif type(bot.handle) == "userdata" and bot.handle.inVehicle then
            -- Wait for the first valid vehicle transform instead of redeploying.
            continue
        elseif bot.alive then
            bot.alive = false
            bot.wasDown = false
            bot.reviveStandUntil = nil
            ai.reset(bot)
            bot.crewSpawner = nil
            bot.downAt = now
            bot.spawnAt = now + config.RespawnDelay
        elseif me and me.soldier and me.soldier.isInteractiveManDown then
            bot.wasDown = true
            local wait = rescued(bot.id) and config.ReviveWait or config.GiveUpDelay
            if now >= (bot.downAt or 0) + wait and not me.soldier.isBeingRevived then
                ai.log("give up", bot.id, wait)
                me.soldier:GiveUp()
                bot.downAt = now + config.SpawnRetry - wait
            end
        elseif now >= bot.spawnAt and now >= deployAfter and deploys < 2 then
            deploys += 1
            bot.wasDown = false
            bot.reviveStandUntil = nil
            start = Perf.Start()
            bot.spawnAt = now + config.SpawnRetry
            if joinCrew(bot, soldiers) or deployVehicle(bot) then
                mounted[bot.team] += 1
                updateCapacity(bot.team)
            elseif mode ~= "airassault0" then
                deployInfantry(bot, soldiers, now)
            end
            bot.seed += 1
            spawnWork += os.clock() - start
            Perf.Stop("deploy", start)
        end
    end
    return spawnWork
end

local governorLogAt = 0

Events:Subscribe("Engine:Update", function(dt)
    if not active then return end
    local total = Perf.Start()
    local spawnWork = update(dt) or 0
    Perf.Stop("total", total)
    -- The governor sees the bots' work without deploys, as TONGA's leaves out spawn work.
    Governor.Update(os.clock() - total - spawnWork, dt)
    Perf.EndTick(dt, #bots)
    if now >= governorLogAt then
        governorLogAt = now + math.max(config.SummaryPeriod or 60, 1)
        Log.Info(string.format("governor: load %.2f, scan interval %.2f s, sight checks %d, far bots think every %d (tick rate %s)",
            Governor.Load(), Governor.ScanInterval(), Governor.LosChecks(), Governor.FarThinkEvery(), tostring(Game:GetTickrate())))
        if config.DebugLog then Log.Info("TEST SUMMARY: " .. Stats.Summary({"reviveInRange", "reviveManDown", "reviveCan", "reviveStarted"})) end
    end
end)
