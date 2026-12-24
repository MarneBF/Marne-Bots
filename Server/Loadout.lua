-- A bot's loadout, picked from the level's own data the way the deploy screen offers it, then sent with the deploy
-- screen's messages: player:SelectUnlockAssets for the kit (and a vehicle with its unlocks), player:SelectWeapon for
-- each weapon slot. The server only deploys with what is selected here.
local loadout = {}

local function lower(text)
    return string.lower(text or "")
end

-- PlayerKitCategory: an infantry spawn takes only a Default kit, a vehicle spawner only a VehicleOperator (crew) kit;
-- BF1 refuses any other with spawn code 5 (its spawn check 0x1415825B0).
local KIT_DEFAULT, KIT_VEHICLE_OPERATOR = 0, 2

-- The level's TeamData of a team (Gameplay/Teams/BFTeamData_GER), or nil.
local function teamData(team)
    local name = Game:GetTeamName(team)
    local container = name and name ~= "" and ResourceManager:SearchForDataContainer(name)
    return container and TeamData(container)
end

local function nameOf(asset)
    local ok, name = pcall(function() return Asset(asset).Name end)
    return ok and name or nil
end

local function category(kit)
    local ok, value = pcall(function() return VeniceSoldierCustomizationAsset(kit).Category end)
    return ok and value or nil
end

-- The team's kits (SoldierCustomizationAssets) and vehicle customizations.
function loadout.kits(team)
    local data = teamData(team)
    return data and data.SoldierCustomization or {}
end

function loadout.vehicles(team)
    local data = teamData(team)
    return data and data.VehicleCustomization or {}
end

-- BF1's four infantry classes. PlayerKitCategory.Default also includes the special class kits (AntiTank, Sentinel,
-- ...), so select the main classes by name for a predictable, balanced team mix.
local CLASSES = {"Assault", "Medic", "Support", "Scout"}
local CLASS_TARGETS = {Assault = 0.35, Medic = 0.25, Support = 0.25, Scout = 0.15}

local function classOf(kit)
    local name = lower(nameOf(kit) or "")
    if string.find(name, "medic", 1, true) then return "Medic" end
    if string.find(name, "assault", 1, true) then return "Assault" end
    if string.find(name, "support", 1, true) then return "Support" end
    if string.find(name, "scout", 1, true) or string.find(name, "recon", 1, true) then return "Scout" end
    return nil
end

-- Level data is cached per team until the next Level:Loaded (resources change with the level).
local kitsCache = {}
function loadout.reset()
    kitsCache = {}
end

local function teamKits(team)
    local cached = kitsCache[team]
    if cached then return cached end
    local kits, byClass = {}, {}
    for _, kit in loadout.kits(team) do
        if category(kit) == KIT_DEFAULT then
            table.insert(kits, kit)
            local class = classOf(kit)
            if class then
                byClass[class] = byClass[class] or {}
                table.insert(byClass[class], kit)
            end
        end
    end
    if #kits == 0 then
        local all = loadout.kits(team)
        if #all > 0 then kits = all end
    end
    cached = {kits = kits, byClass = byClass}
    kitsCache[team] = cached
    return cached
end

-- An infantry kit of the team by seed: a Default one, cycling through the main classes (Medic included on both
-- teams; the old offset scan skipped alternate list entries for one team's IDs).
function loadout.infantryKit(team, seed)
    local kits = teamKits(team).kits
    if #kits == 0 then return nil end
    return kits[(math.floor(seed or 0) % #kits) + 1]
end

-- An infantry kit of one main class (nil class: any) by seed.
function loadout.infantryKitOfClass(team, class, seed)
    local kits = class and teamKits(team).byClass[class] or teamKits(team).kits
    if not kits or #kits == 0 then return loadout.infantryKit(team, seed) end
    return kits[(math.floor(seed or 0) % #kits) + 1]
end

-- Selects the bot's infantry kit before an infantry deploy, balancing the team's main classes (TONGA's class mix):
-- the class furthest below its share gets the next bot, so both teams field medics. False without a kit.
function loadout.selectInfantry(bot)
    local cached = teamKits(bot.team)
    if #cached.kits == 0 then return false end
    local counts, total = {}, 0
    local ok, players = pcall(function() return PlayerManager:GetPlayers() end)
    if ok and players then
        for _, player in players do
            if player.id ~= bot.id and player.teamId == bot.team and not player.isSpectator and player.selectedKit then
                local class = classOf(player.selectedKit)
                if class then
                    counts[class] = (counts[class] or 0) + 1
                    total += 1
                end
            end
        end
    end
    local best, bestNeed
    for index, class in ipairs(CLASSES) do
        if cached.byClass[class] then
            local need = (CLASS_TARGETS[class] or 0.25) - (counts[class] or 0) / (total + 1)
            -- Small deterministic per-bot jitter breaks ties so squads aren't filled strictly in class order.
            need += (((math.floor(bot.id or 0) * (index * 37 + 11)) % 7) * 0.004)
            if not bestNeed or need > bestNeed then best, bestNeed = class, need end
        end
    end
    local kit = loadout.infantryKitOfClass(bot.team, best, bot.id)
    if not (kit and bot.handle:SelectUnlockAssets(kit)) then return false end
    bot.kit, bot.kitClass = kit, classOf(kit)
    return true
end

loadout.classOf = classOf

local function startsWith(text, prefix)
    return text ~= nil and string.sub(text, 1, #prefix) == prefix
end

-- A slot's weapon by seed. The primary slot skips BF1's "no weapon" entry and the vehicle- and field-kit guns (special
-- spawn roles), unless the kit offers nothing else.
local function pickWeapon(part, slot, seed)
    local unlocks = part and CustomizationUnlockParts(part).SelectableUnlocks or {}
    local special
    for offset = 0, #unlocks - 1 do
        local unlock = unlocks[(seed + offset) % #unlocks + 1]
        if unlock:Is("SoldierWeaponUnlockAsset") then
            local name = nameOf(unlock)
            if slot ~= 0 then return unlock end
            if name ~= "Gameplay/Weapons/Common/NoPrimaryWeapon" then
                if not (startsWith(name, "Gameplay/Weapons/VehicleKits/") or startsWith(name, "Gameplay/Weapons/FieldKits/")) then
                    return unlock
                end
                special = special or unlock
            end
        end
    end
    return slot == 0 and special or nil
end

-- The selected kit's weapons, one per slot of its weapon table by seed, for a new soldier (as BF1's own deploy hands
-- out the kit). The first slot starts a new selection; the others extend it. True when the primary was accepted.
function loadout.arm(bot)
    local ok, weaponTable = pcall(function() return CustomizationTable(SoldierCustomizationAsset(bot.kit).WeaponTable) end)
    local parts = ok and weaponTable and weaponTable.UnlockParts or {}
    local primary = false
    for slot = 0, math.min(#parts, 16) - 1 do
        local weapon = pickWeapon(parts[slot + 1], slot, bot.id + slot)
        if weapon then
            local accepted = bot.handle:SelectWeapon(slot, weapon, nil, slot == 0)
            if slot == 0 then primary = accepted end
        end
    end
    return primary
end

-- A crew kit for a vehicle deploy: name is a crew kit (Gameplay/Kits/GERTanker) or one of the team's vehicle
-- customizations, mapped to the crew that drives it (cavalry, pilot, else tanker). Returns the kit and the vehicle
-- customization (nil for a crew kit name).
function loadout.crew(team, name)
    local function matches(asset)
        local full, wanted = lower(nameOf(asset)), lower(name)
        return full == wanted or string.sub(full, -(#wanted + 1)) == "/" .. wanted
    end
    local kits = loadout.kits(team)
    for _, kit in kits do
        if category(kit) == KIT_VEHICLE_OPERATOR and matches(kit) then return kit, nil end
    end
    local vehicle
    for _, asset in loadout.vehicles(team) do
        if matches(asset) then vehicle = asset end
    end
    if not vehicle then return nil end
    local vehicleName = lower(nameOf(vehicle))
    local crew = string.find(vehicleName, "/horse/", 1, true) and "cavalry"
        or (string.find(vehicleName, "aircraft", 1, true) or string.find(vehicleName, "airship", 1, true)) and "pilot"
        or "tanker"
    for _, kit in kits do
        if category(kit) == KIT_VEHICLE_OPERATOR and string.find(lower(nameOf(kit)), crew, 1, true) then
            return kit, vehicle
        end
    end
    return nil
end

-- The vehicle's unlocks, one per part of its CustomizationTable: on Amiens the FT-17's package (37mm, howitzer, ...) and
-- paint, as the deploy screen sends them. Each part takes the unlock matching the earliest prefer fragment
-- (case-insensitive), else a random one.
function loadout.vehicleUnlocks(vehicle, prefer)
    local picks = {}
    local ok, partTable = pcall(function() return CustomizationTable(VehicleCustomizationAsset(vehicle).Customization) end)
    local parts = ok and partTable and partTable.UnlockParts or {}
    for i = 1, math.min(#parts, 32) do
        local unlocks = CustomizationUnlockParts(parts[i]).SelectableUnlocks or {}
        if #unlocks > 0 then
            local pick, best = unlocks[math.random(#unlocks)], #prefer + 1
            for _, unlock in unlocks do
                local name = lower(nameOf(unlock))
                for rank = 1, best - 1 do
                    local fragment = lower(prefer[rank])
                    if fragment ~= "" and string.find(name, fragment, 1, true) then
                        pick, best = unlock, rank
                        break
                    end
                end
            end
            table.insert(picks, pick)
        end
    end
    return picks
end

-- Selects a crew kit (and the vehicle with its unlocks) before a vehicle spawner deploy. Returns how many vehicle unlocks
-- went with it, or nil when the name gives no crew kit or the kit was refused.
function loadout.selectCrew(bot, name, prefer)
    local kit, vehicle = loadout.crew(bot.team, name)
    if not kit then return nil end
    local unlocks = vehicle and loadout.vehicleUnlocks(vehicle, prefer or {}) or {}
    if not bot.handle:SelectUnlockAssets(kit, {}, unlocks, vehicle) then return nil end
    bot.kit = kit
    return #unlocks
end

return loadout
