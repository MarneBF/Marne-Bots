-- Soldier names with a rank for each nation. BF1 player names hold at most
-- 15 bytes, so ranks are abbreviated and every name is plain ASCII.
local names = {}

-- Ranks with weights: mostly enlisted men, a few officers.
local nations = {
    gbr = {
        ranks = {{"Pte", 30}, {"LCpl", 14}, {"Cpl", 12}, {"Sgt", 9}, {"CSM", 2}, {"2Lt", 5}, {"Lt", 5}, {"Capt", 3}, {"Maj", 1}},
        surnames = {"Smith", "Jones", "Taylor", "Brown", "Williams", "Wilson", "Johnson", "Davies", "Robinson",
            "Wright", "Thompson", "Evans", "Walker", "White", "Roberts", "Green", "Hall", "Wood", "Jackson",
            "Clarke", "Hughes", "Edwards", "Turner", "Harris", "Cooper", "Ward", "Morris", "King", "Baker", "Hill"},
    },
    usa = {
        ranks = {{"Pvt", 30}, {"PFC", 14}, {"Cpl", 12}, {"Sgt", 9}, {"1Sgt", 2}, {"2Lt", 5}, {"1Lt", 5}, {"Capt", 3}, {"Maj", 1}},
        surnames = {"Miller", "Davis", "Anderson", "Moore", "Martin", "Clark", "Lewis", "Young", "Allen", "Scott",
            "Nelson", "Carter", "Mitchell", "Parker", "Collins", "Stewart", "Murphy", "Rogers", "Reed", "Cook",
            "Bailey", "Kelly", "Howard", "Peterson", "Gray", "Hayes", "Sullivan", "Russell", "Foster", "Bennett"},
    },
    fra = {
        ranks = {{"Sdt", 30}, {"Cpl", 14}, {"Sgt", 12}, {"SgtChef", 4}, {"Adj", 4}, {"SLt", 5}, {"Lt", 5}, {"Cne", 3}, {"Cdt", 1}},
        surnames = {"Martin", "Bernard", "Dubois", "Thomas", "Robert", "Richard", "Petit", "Durand", "Leroy",
            "Moreau", "Simon", "Laurent", "Lefebvre", "Michel", "Garcia", "David", "Bertrand", "Roux", "Vincent",
            "Fournier", "Morel", "Girard", "Andre", "Mercier", "Dupont", "Lambert", "Bonnet", "Francois", "Martinez", "Rousseau"},
    },
    ita = {
        ranks = {{"Sol", 30}, {"Cpl", 14}, {"CMag", 8}, {"Serg", 9}, {"SMag", 2}, {"STen", 5}, {"Ten", 5}, {"Cap", 3}, {"Mag", 1}},
        surnames = {"Rossi", "Russo", "Ferrari", "Esposito", "Bianchi", "Romano", "Colombo", "Ricci", "Marino",
            "Greco", "Bruno", "Gallo", "Conti", "DeLuca", "Mancini", "Costa", "Giordano", "Rizzo", "Lombardi",
            "Moretti", "Barbieri", "Fontana", "Santoro", "Mariani", "Rinaldi", "Caruso", "Ferrara", "Galli", "Martini", "Leone"},
    },
    ru = {
        ranks = {{"Ryad", 30}, {"Efr", 14}, {"MlUntr", 10}, {"StUntr", 6}, {"Fldf", 2}, {"Prap", 5}, {"Podpor", 4}, {"Por", 4}, {"Kpt", 2}},
        surnames = {"Ivanov", "Smirnov", "Kuznetsov", "Popov", "Vasilyev", "Petrov", "Sokolov", "Mikhailov",
            "Novikov", "Fedorov", "Morozov", "Volkov", "Alekseev", "Lebedev", "Semenov", "Egorov", "Pavlov",
            "Kozlov", "Stepanov", "Nikolaev", "Orlov", "Andreev", "Makarov", "Nikitin", "Zakharov", "Zaitsev",
            "Soloviev", "Borisov", "Yakovlev", "Grigoriev"},
    },
    ger = {
        ranks = {{"Musk", 30}, {"Gefr", 14}, {"Uffz", 10}, {"Sergt", 4}, {"Vfw", 4}, {"Fw", 2}, {"Lt", 5}, {"Oblt", 3}, {"Hptm", 2}, {"Maj", 1}},
        surnames = {"Muller", "Schmidt", "Schneider", "Fischer", "Weber", "Meyer", "Wagner", "Becker", "Schulz",
            "Hoffmann", "Koch", "Richter", "Klein", "Wolf", "Neumann", "Schwarz", "Braun", "Krueger", "Hofmann",
            "Hartmann", "Lange", "Werner", "Krause", "Lehmann", "Koehler", "Maier", "Herrmann", "Walter", "Kaiser", "Fuchs"},
    },
    ahu = {
        ranks = {{"Inf", 30}, {"Gefr", 14}, {"Korp", 12}, {"Zgf", 8}, {"Fw", 2}, {"Fhnr", 3}, {"Lt", 5}, {"Oblt", 3}, {"Hptm", 2}},
        surnames = {"Gruber", "Huber", "Bauer", "Wagner", "Pichler", "Steiner", "Moser", "Mayer", "Hofer", "Leitner",
            "Novak", "Horvath", "Kovacs", "Szabo", "Toth", "Nagy", "Svoboda", "Dvorak", "Kowalski", "Nowak",
            "Kovac", "Horak", "Varga", "Molnar", "Berger", "Fuchs", "Eder", "Schmid", "Winkler", "Weber"},
    },
    otm = {
        ranks = {{"Nefer", 30}, {"Onbasi", 14}, {"Cavus", 12}, {"Bascavus", 3}, {"Mulazim", 8}, {"Yuzbasi", 3}, {"Binbasi", 1}},
        surnames = {"Yilmaz", "Kaya", "Demir", "Sahin", "Celik", "Yildiz", "Aydin", "Ozturk", "Arslan", "Dogan",
            "Kilic", "Aslan", "Cetin", "Kara", "Koc", "Kurt", "Ozkan", "Simsek", "Polat", "Erdogan",
            "Korkmaz", "Ozdemir", "Tekin", "Aksoy", "Bulut", "Gunes", "Keskin", "Unal", "Bozkurt", "Tas"},
    },
}

-- Fallback when the engine does not name the teams (Game:GetTeamName):
-- the two nations of each map. Which side is team 1 differs per map
-- (Amiens: team 1 is BFTeamData_GER), so the engine's answer wins, and
-- kits seen in the match correct the table as well.
local maps = {
    MP_Amiens = {"ger", "gbr"}, MP_Chateau = {"usa", "ger"}, MP_Desert = {"gbr", "otm"},
    MP_FaoFortress = {"gbr", "otm"}, MP_Forest = {"usa", "ger"}, MP_ItalianCoast = {"ita", "ahu"},
    MP_MountainFort = {"ita", "ahu"}, MP_Scar = {"gbr", "ger"}, MP_Suez = {"gbr", "otm"},
    MP_Giant = {"gbr", "ger"}, MP_Fields = {"fra", "ger"}, MP_Graveyard = {"fra", "ger"},
    MP_Underworld = {"fra", "ger"}, MP_Verdun = {"fra", "ger"}, MP_ShovelTown = {"fra", "ger"},
    MP_Trench = {"fra", "ger"}, MP_Bridge = {"ru", "ahu"},
    MP_Ravines = {"ru", "ahu"}, MP_Tsaritsyn = {"ru", "ru"}, MP_Valley = {"ru", "ahu"},
    MP_Volga = {"ru", "ru"}, MP_Beachhead = {"gbr", "otm"}, MP_Harbor = {"gbr", "ger"},
    MP_Naval = {"gbr", "ger"}, MP_Ridge = {"gbr", "otm"}, MP_Alps = {"ita", "ahu"},
    MP_Blitz = {"gbr", "ger"}, MP_Hell = {"gbr", "ger"}, MP_London = {"gbr", "ger"},
    MP_Offensive = {"gbr", "ger"}, MP_River = {"ita", "ahu"},
}

-- Kit name prefixes (Gameplay/Kits/GERAssault) for each nation.
local kitPrefixes = {
    {"GBR", "gbr"}, {"UK", "gbr"}, {"USA", "usa"}, {"US", "usa"}, {"FRA", "fra"}, {"ITA", "ita"},
    {"RUS", "ru"}, {"RU", "ru"}, {"GER", "ger"}, {"AHU", "ahu"}, {"AUH", "ahu"}, {"AH", "ahu"},
    {"OTM", "otm"}, {"OTT", "otm"}, {"TUR", "otm"},
    {"BOL", "ru"}, {"WA", "ru"}, -- Red and White Army (Tsaritsyn, Volga River)
}

local current = {"gbr", "ger"}
local fromEngine = {} -- team -> nation read from the level's TeamData asset

-- The nation in a kit or team asset name: "Gameplay/Kits/GERAssault" and
-- "Gameplay/Teams/BFTeamData_UK" share the nation codes.
function names.kitNation(kitName)
    local base = type(kitName) == "string" and string.upper(string.match(kitName, "([^/]+)$") or "")
    if not base or base == "" then return nil end
    base = string.gsub(base, "^BFTEAMDATA_", "")
    for _, entry in kitPrefixes do
        if string.sub(base, 1, #entry[1]) == entry[1] then return entry[2] end
    end
    return nil
end

-- The level's TeamData asset name of a team, nil without one.
function names.teamAsset(team)
    if not (Game and Game.GetTeamName) then return nil end
    local ok, asset = pcall(Game.GetTeamName, Game, team)
    return ok and asset or nil
end

local function engineNation(team)
    if fromEngine[team] then return end
    local nation = names.kitNation(names.teamAsset(team))
    if nation then
        current[team] = nation
        fromEngine[team] = true
    end
end

-- Start of a level: the nations of its two teams from the engine, else the
-- map table, else the default pair.
function names.level(levelName)
    local key = type(levelName) == "string" and string.match(levelName, "([^/]+)$")
    local pair = key and maps[key]
    current = pair and {pair[1], pair[2]} or {"gbr", "ger"}
    fromEngine = {}
    engineNation(1)
    engineNation(2)
    return current[1], current[2]
end

function names.nation(team) return current[team] end

-- A spawned player's kit tells the team's real nation. Returns true when
-- the nation changed, so later bots of that team get fitting names.
function names.observe(team, kitName)
    local nation = names.kitNation(kitName)
    if not nation or (team ~= 1 and team ~= 2) or current[team] == nation then return false end
    current[team] = nation
    return true
end

local function pickRank(ranks)
    local total = 0
    for _, rank in ranks do total += rank[2] end
    local roll = math.random() * total
    for _, rank in ranks do
        roll -= rank[2]
        if roll < 0 then return rank[1] end
    end
    return ranks[1][1]
end

-- A free name for the team, "Rank Surname" in at most 15 bytes. taken maps
-- names already on the server to true.
function names.next(team, taken)
    engineNation(team) -- the level may not have been live at Level:Loaded
    local nation = nations[current[team] or "gbr"] or nations.gbr
    for _ = 1, 40 do
        local name = pickRank(nation.ranks) .. " " .. nation.surnames[math.random(#nation.surnames)]
        if #name <= 15 and not taken[name] then return name end
    end
    -- Every combination tried is taken: number the surname instead.
    for i = 2, 999 do
        local name = string.sub(nation.surnames[math.random(#nation.surnames)], 1, 11) .. " " .. i
        if not taken[name] then return name end
    end
    return nil
end

return names
