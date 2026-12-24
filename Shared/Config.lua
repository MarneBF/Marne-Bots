-- MARNE-Bots settings. Restart the server after changing one here, or change them in game with
-- "!bots set <setting> <value>" (saved to data\settings.txt, which wins over this file).

local Config = {
    ---------------------------------------------------------------------------------------------------------------
    -- Chat commands
    ---------------------------------------------------------------------------------------------------------------

    -- Players who may change settings and add or remove bots in chat, by name or online ID, e.g. { "MyName", 123456789 }.
    -- Empty = everyone (fine for friends; set names on a public server).
    Admins = {},

    ---------------------------------------------------------------------------------------------------------------
    -- Bots
    ---------------------------------------------------------------------------------------------------------------

    -- How many bots play. "auto": fill up to the mode's normal player count (Conquest 64, Team Deathmatch 24, ...).
    -- A number: that many bots on every map, e.g. 32. 0 = no bots. Never more than the server has slots.
    AutoBotCount = "auto",
    -- Seconds after the map loads before they join. Not below 5: the game sets up its squads first.
    AutoBotDelay = 10,
    -- true: bots wait until a real player has loaded in. false: bots start on an empty server.
    AutoBotsWaitForHuman = false,
    -- Seconds between two bots joining. Many at once can crash joining players' games.
    CreateEvery = 0.25,
    -- Player slots kept free of bots. 0 is fine: a bot leaves when a real player joins.
    ReserveSlots = 0,

    -- true: names with a rank for the team's nation (Lt Smith, Gefr Weber). false: NamePrefix and a number.
    SoldierNames = true,
    NamePrefix = "MARNE-", -- up to 9 characters

    -- Seconds before a dead bot spawns again, and between two tries when a spawn fails.
    RespawnDelay = 5,
    SpawnRetry = 3,
    -- true: spread spawns over the team's spawn points, near the objective and away from enemies and crowds.
    SmartSpawns = true,

    -- true: capture and defend the mode's objectives. false: only hunt enemies.
    Objectives = true,
    ObjectiveInterval = 1, -- seconds between two looks at the objectives and vehicles

    -- Metres a bot on foot sees, and in a vehicle.
    SightRange = 80,
    VehicleSightRange = 150,

    ---------------------------------------------------------------------------------------------------------------
    -- Reviving and supplies
    ---------------------------------------------------------------------------------------------------------------

    -- true: medic bots revive downed teammates this close (metres), which takes them ReviveTime seconds.
    Revives = true,
    ReviveRange = 30,
    ReviveTime = 1.5,
    -- Seconds a downed bot waits before giving up, and while a medic bot is on the way.
    GiveUpDelay = 6,
    ReviveWait = 15,
    -- Hurt bots and bots without ammo walk to a teammate this close (metres) who can help.
    SupplyRange = 18,

    ---------------------------------------------------------------------------------------------------------------
    -- Vehicles
    ---------------------------------------------------------------------------------------------------------------

    -- true: bots use vehicles. The four below switch off single kinds.
    Vehicles = true,
    Boats = true,
    Aircraft = true,
    Behemoths = true,
    Horses = true,

    CrewChance = 0.3,       -- chance a respawning bot takes a free vehicle
    MaxCrewsPerTeam = 3,    -- drivers per team
    MaxGunners = 2,         -- gunners per vehicle
    MaxMountedShare = 0.35, -- share of a team's bots that may sit in vehicles
    SquadVehicles = true,   -- spawn into a squadmate's vehicle
    EnterRange = 8,         -- metres from which bots on foot board a friendly vehicle

    VehicleBailHealth = 0.15, -- leave a vehicle below this share of its health
    DriverlessExit = 8,       -- seconds a gunner stays without a driver
    StuckBailCount = 4,       -- failed tries to back out before a stuck driver leaves
    StuckBailCooldown = 30,   -- seconds a bot stays away from a vehicle it left
    AircraftAltitude = 45,    -- lowest flying height in metres above the start

    VehicleKits = {},        -- per team: a crew kit or vehicle bundle; empty = one that fits the vehicle
    VehiclePreferences = {}, -- parts of vehicle unlock names bots prefer, e.g. { "37mm" }

    -- Which vehicles are which, by parts of their asset names.
    GroundVehicles = {"MarkV", "MkV", "MkIV", "A7V", "FT17", "Renault", "Saint-Chamond", "StChamond",
        "ArmoredCar", "ArmoredTruck", "PierceArrow", "Putilov", "Garford", "AssaultTruck", "Lancia",
        "Mle1918", "Char2C", "Tank", "StaffCar", "Motorcycle", "Sidecar", "Lorry", "Truck"},
    AircraftVehicles = {"Aircraft", "Airship", "Plane", "Bomber", "Fighter", "Scout",
        "Zeppelin", "2Seater", "HeavyBomber", "Bristol", "Halberstadt", "Albatros",
        "Fokker", "SPAD", "Sopwith", "Camel", "SE5", "Gotha", "Caproni", "Airco",
        "Handley", "Rumpler", "DFW", "Salmson", "Nieuport", "Breguet", "AEG",
        "Friedrichshafen", "Eindecker"},
    BoatVehicles = {"Boat", "Submarine", "Destroyer", "Dreadnought", "Battleship",
        "Cruiser", "Torpedo", "LandingCraft", "HMS_", "IronDuke", "Lance", "Type_UEII", "Ship"},
    -- Behemoth assets (airship, dreadnought, armored train, Char 2C). Their
    -- driving kind still follows AircraftVehicles/BoatVehicles/TrainVehicles/
    -- GroundVehicles; Behemoths = false excludes all of them.
    BehemothVehicles = {"Behemoth", "Airship", "Zeppelin", "Dreadnought", "IronDuke",
        "Battleship", "ArmoredTrain", "Armored_Train", "Train", "Locomotive", "Char2C"},
    TrainVehicles = {"Train", "Locomotive"},
    HorseVehicles = {"Horse"},
    NotGround = {"Aircraft", "Airship", "Plane", "Bomber", "Fighter", "Scout", "Zeppelin",
        "Destroyer", "Submarine", "Boat", "Dreadnought", "Horse"},

    ---------------------------------------------------------------------------------------------------------------
    -- Performance
    ---------------------------------------------------------------------------------------------------------------

    -- Milliseconds of work per second the bots may use. Above it they look around and plan less often.
    BotWorkBudgetMs = 300,
    ThinkInterval = 0.25, -- seconds between two looks for enemies
    SightChecks = 3,      -- nearest enemies checked for a clear line of sight each time

    ---------------------------------------------------------------------------------------------------------------
    -- Getting around
    ---------------------------------------------------------------------------------------------------------------

    -- A bot that moves less than StuckDistance metres in StuckInterval seconds is stuck.
    StuckInterval = 0.6,
    StuckDistance = 0.35,
    ObstacleMarkRadius = 1.2, -- metres around a stuck spot that new paths avoid
    ObstacleMarkTime = 8,     -- seconds they avoid it

    VehicleObstacles = true,  -- walk around parked vehicles and wrecks
    ParkedObstacleDelay = 5,  -- seconds a vehicle stands empty before bots plan around it
    VehicleObstacleTime = 4,  -- seconds such a mark lasts; renewed while the vehicle is there
    WreckObstacleTime = 35,   -- seconds a wreck stays marked after it disappears

    -- Check new paths for walls the map's navigation data misses. Costs time.
    PathWallMarks = false,

    ---------------------------------------------------------------------------------------------------------------
    -- Logging
    ---------------------------------------------------------------------------------------------------------------

    -- true: log everything the bots do (for developers; the log gets very long). Problem reports (!bots report) work
    -- either way.
    DebugLog = false,
    LogLimit = 40,      -- with DebugLog: lines per kind of event before that kind goes quiet
    SummaryPeriod = 60, -- with DebugLog: seconds between summary lines
    Debug = false,      -- log vehicle, revive and give-up decisions
}

return Config
