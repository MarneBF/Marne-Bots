-- Rush M-COM sites from BF1's live ServerInteractionEntity pool.
--
-- Every crate site has one arm interaction (InteractionEntityType 1) and two
-- disarm interactions (type 2) at the same x/z: the real one at the arm
-- entity's height and an always-on fallback about 0.5 m below it. The active
-- arm entity is usable by the attackers while unarmed; after arming its
-- friendly/enemy bits clear and the colocated disarm entity becomes usable by
-- the defenders. Future sectors and staging copies have neither side usable.
--
-- These entities exist on every Rush map, so the plugin no longer needs a
-- hard-coded Amiens table to know where the active crates are. The recorded
-- Amiens spots remain as a fallback for hosts without the interaction pool.

local Rush = {}

-- Optional cast override for isolated tests (real hosts use InteractionEntity).
Rush.cast = nil

local function castInteraction(raw)
    local cast = Rush.cast or InteractionEntity
    return cast(raw)
end

local IET_RUSH_CRATE_ARM = 1
local IET_RUSH_CRATE_DISARM = 2

local function flatDistance(a, b)
    local dx, dz = a.x - b.x, a.z - b.z
    return math.sqrt(dx * dx + dz * dz)
end

-- Active crates lie inside the current combat area. Staging copies near the
-- origin and crates of future sectors do not. When the query is unavailable,
-- keep the site so a host without combat-area queries still gets objectives.
local function inCombatArea(position)
    if not (Game and Game.IsOutsideCombatArea) then return true end
    for team = 1, 2 do
        local ok, outside = pcall(Game.IsOutsideCombatArea, Game, position, team)
        if ok and outside ~= true then return true end
    end
    return false
end

-- Entity.data is an untyped DataContainer (reflected fields read nil on it);
-- cast it to the reflected interaction class before reading the crate type.
local function interactionData(entity)
    local okData, raw = pcall(function() return entity.data end)
    if not okData or not raw then return nil end
    local caster = GameInteractionEntityData or InteractionEntityData
    if caster then
        local okCast, cast = pcall(caster, raw)
        if okCast and cast then return cast end
    end
    -- Isolated tests provide the data as a plain table.
    if type(raw) == "table" then return raw end
    return nil
end

local function readInteractions()
    local arms, disarms = {}, {}
    if not (EntityManager and EntityManager.GetIterator and InteractionEntity) then
        return arms, disarms
    end
    local ok, iterator = pcall(function() return EntityManager:GetIterator("ServerInteractionEntity") end)
    if not ok or not iterator then return arms, disarms end
    while true do
        local okNext, raw = pcall(function() return iterator:Next() end)
        if not okNext or not raw then break end
        local okCast, entity = pcall(castInteraction, raw)
        if okCast and entity and entity.isValid then
            local data = interactionData(entity)
            local kind = data and data.InteractionEntityType
            if kind == IET_RUSH_CRATE_ARM or kind == IET_RUSH_CRATE_DISARM then
                local okTransform, transform = pcall(function() return entity.transform end)
                local position = okTransform and transform and transform.trans
                if position then
                    local function enabledFor(team)
                        local okTeam, value = pcall(function() return entity:IsEnabledForTeam(team) end)
                        return okTeam and value == true
                    end
                    local item = {
                        id = entity.uniqueId,
                        position = position,
                        enabled = entity.isEnabled == true,
                        friendly = entity.isEnabledForFriendly == true,
                        enemy = entity.isEnabledForEnemy == true,
                        radius = entity.useRadius,
                        ok1 = enabledFor(1),
                        ok2 = enabledFor(2),
                    }
                    if kind == IET_RUSH_CRATE_ARM then
                        table.insert(arms, item)
                    else
                        table.insert(disarms, item)
                    end
                end
            end
        end
    end
    return arms, disarms
end

-- Available for a team: the engine's enabled bit, at least one team bit, and
-- IsEnabledForTeam. (IsEnabledForTeam alone answers true for team 0 entities
-- whose friendly and enemy bits are both clear, i.e. an armed/consumed crate.)
local function usableBy(item, team)
    if not item or not item.enabled or not (item.friendly or item.enemy) then return false end
    return team == 1 and item.ok1 or team == 2 and item.ok2
end

-- The real disarm entity is the one colocated with the arm entity; the other
-- sits half a metre lower and is always enabled for the owning team.
local function nearestDisarm(arm, disarms)
    local best, bestDistance
    for _, disarm in ipairs(disarms) do
        local dx = disarm.position.x - arm.position.x
        local dz = disarm.position.z - arm.position.z
        local dy = (disarm.position.y or 0) - (arm.position.y or 0)
        if math.abs(dx) <= 1.5 and math.abs(dz) <= 1.5 and math.abs(dy) <= 1.2 then
            local distance = dx * dx + dz * dz + dy * dy
            if not bestDistance or distance < bestDistance then
                best, bestDistance = disarm, distance
            end
        end
    end
    return best, bestDistance or math.huge
end

local function siteRadius(arm, disarm)
    local radius = arm.radius or (disarm and disarm.radius)
    if type(radius) ~= "number" or radius < 1 then return nil end
    return math.clamp(radius, 1.4, 2.5)
end

local function collect(arms, disarms, attacker)
    local defender = 3 - attacker
    local sites = {}
    for _, arm in ipairs(arms) do
        if arm.inArea then
            local disarm = nearestDisarm(arm, disarms)
            local armUsable = usableBy(arm, attacker)
            local disarmUsable = usableBy(disarm, defender)
            local armed = disarmUsable and not armUsable
            if armUsable or armed then
                local radius = siteRadius(arm, disarm)
                table.insert(sites, {
                    id = "rush/" .. tostring(arm.id),
                    armId = arm.id,
                    disarmId = disarm and disarm.id or nil,
                    position = arm.position,
                    disarmPosition = disarm and disarm.position or arm.position,
                    armRadius = arm.radius,
                    disarmRadius = disarm and disarm.radius or nil,
                    radius = radius or 1.4,
                    useRadius = radius,
                    armed = armed,
                    attacker = attacker,
                    defender = defender,
                    -- Raw fallback objective() checks the current owner. An
                    -- unarmed crate is held by the defenders; an armed charge
                    -- must attract both teams (attackers guard, defenders defuse).
                    team = armed and attacker or defender,
                    contested = armed or nil,
                    interact = true,
                    interactTeam = armed and defender or attacker,
                })
            end
        end
    end
    return sites
end

-- Live sites for the current Rush sector:
--   { attacker = 1|2, defender = 3-attacker, sites = {...}, entities = n }
-- `sites` is empty when the host exposes no active crate interactions.
function Rush.Sites(level, hint, fixedAttacker)
    local arms, disarms = readInteractions()
    -- Cache the combat-area test and the colocated disarm entity per arm:
    -- the attacker-side search below visits every arm for both candidates.
    for _, arm in ipairs(arms) do
        arm.inArea = inCombatArea(arm.position)
        arm.disarm = nearestDisarm(arm, disarms)
    end
    -- Attacker side: whichever candidate has active sites. Tie-break on the
    -- hint from the active defender base, else team 1 (Rush's attacker side).
    -- Once the level's attacker side is known, the caller passes it as
    -- fixedAttacker so a sector transition's transient interaction flags
    -- cannot flip the teams for a tick.
    local attacker = (fixedAttacker == 1 or fixedAttacker == 2) and fixedAttacker or nil
    if not attacker then
        local bestAttacker, bestScore, bestTie = nil, -1, -math.huge
        for candidate = 1, 2 do
            local defender = 3 - candidate
            local score, tie = 0, 0
            for _, arm in ipairs(arms) do
                if arm.inArea then
                    local disarm = arm.disarm
                    if usableBy(arm, candidate) then
                        score += 2
                        tie += 2
                    end
                    if usableBy(disarm, defender) and not usableBy(arm, candidate) then
                        score += 1
                        tie += 1
                    end
                end
            end
            if candidate == (hint or 1) then tie += 0.5 end
            if candidate == 1 then tie += 0.01 end
            if score > bestScore or (score == bestScore and tie > bestTie) then
                bestAttacker, bestScore, bestTie = candidate, score, tie
            end
        end
        attacker = bestAttacker or 1
    end
    local defender = 3 - attacker
    local sites = collect(arms, disarms, attacker)
    return { attacker = attacker, defender = defender, sites = sites,
        entities = #arms + #disarms }
end

-- Exposed for tests and diagnostics: distance between two XZ points.
Rush.Distance = flatDistance

return Rush
