-- Chat commands (!bots ...), as Tonga-Bots' Commands.lua. They never show in public chat.
-- Settings changed here are saved to plugins\MARNE-Bots\data\settings.txt and loaded again at the next start, over
-- Shared/Config.lua's values.

local Config = require('../Shared/Config')
local Log = require('Log')
local Report = require('Report')

local Commands = {}

local PREFIX = "!bots"
local SETTINGS_FILE = "settings.txt"
local LINE_LENGTH = 200 -- characters of settings per chat line (the game cuts longer lines)

local population = nil -- init.lua's functions: Count, Apply, Add, KickAll
local defaults = {} -- setting name -> Config.lua's value (only the plain ones: numbers, true / false, text)
local names = {}    -- setting names, sorted

local function reply(player, message)
    player:SendMessage("[MARNE-Bots] " .. message)
end

local function show(value)
    return type(value) == "string" and '"' .. value .. '"' or tostring(value)
end

-- Short names players can type instead of the setting's own ("!bots set amount 20").
local aliases = { amount = "AutoBotCount" }

-- The setting called `name` (any case, or an alias), or nil.
local function findSetting(name)
    name = string.lower(aliases[string.lower(name)] or name)
    for _, key in ipairs(names) do
        if string.lower(key) == name then
            return key
        end
    end
    return nil
end

-- Lowest value of settings that break the bots or the server at 0; the others may be 0.
local MIN_NUMBER = {
    AutoBotDelay = 5,   -- (a bot given a squad before the level set them up crashed a re-hosted server)
    CreateEvery = 0.1,  -- (many bots in one tick crash joining players' games)
    BotWorkBudgetMs = 1,
    SummaryPeriod = 1,
    ThinkInterval = 0.05,
    ObjectiveInterval = 0.1,
    StuckInterval = 0.1,
    SpawnRetry = 0.5,
}

local BOOLEANS = {
    ["true"] = true, on = true, yes = true, ["1"] = true,
    ["false"] = false, off = false, no = false, ["0"] = false,
}

-- `text` as a value of the setting's type, or nil when it isn't one. Text may stand in double quotes.
local function parse(key, text)
    local clean = string.match(text, '^"(.*)"$') or text
    local number = tonumber(clean)
    if number and not (number >= (MIN_NUMBER[key] or 0) and number < math.huge) then
        number = nil
    end
    if key == "AutoBotCount" then -- "auto" or a count
        return string.lower(clean) == "auto" and "auto" or (number and math.floor(number)) or nil
    end
    local kind = type(defaults[key])
    if kind == "string" then
        return clean
    elseif kind == "boolean" then
        return BOOLEANS[string.lower(clean)]
    end
    return number
end

local function hint(key)
    if key == "AutoBotCount" then
        return "auto or a number, 0 or more"
    elseif type(defaults[key]) == "boolean" then
        return "true or false"
    end
    return string.format("a number, %g or more", MIN_NUMBER[key] or 0)
end

local function save()
    local lines = {}
    for _, key in ipairs(names) do
        if Config[key] ~= defaults[key] then
            table.insert(lines, key .. " " .. show(Config[key]))
        end
    end
    if #lines == 0 then
        File:Delete(SETTINGS_FILE)
    else
        File:Write(SETTINGS_FILE, table.concat(lines, "\n") .. "\n")
    end
end

local function load()
    for line in string.gmatch(File:Read(SETTINGS_FILE) or "", "[^\r\n]+") do
        local name, raw = string.match(line, "^%s*(%S+)%s+(.-)%s*$")
        local key = name and findSetting(name)
        local value = nil
        if key then
            value = parse(key, raw)
        end
        if value ~= nil then
            Config[key] = value
            Log.Notice(string.format("setting %s = %s (from data\\%s)", key, show(value), SETTINGS_FILE))
        else
            Log.Warn(string.format("data\\%s: ignored line \"%s\"", SETTINGS_FILE, line))
        end
    end
end

-- Config.Admins empty: anyone. Otherwise only the players listed there, by name or online ID.
local function isAdmin(player)
    if #Config.Admins == 0 then
        return true
    end
    for _, admin in ipairs(Config.Admins) do
        if type(admin) == "number" then
            if admin == player.onlineId then
                return true
            end
        elseif string.lower(admin) == string.lower(tostring(player.name)) then
            return true
        end
    end
    return false
end

local commands = {}
local adminOnly = { set = true, reset = true, add = true, kickall = true }

function commands.report(player, args)
    Report.Save(player, args)
end

function commands.perf(player)
    Report.Perf(player)
end

function commands.settings(player)
    local line = ""
    for _, key in ipairs(names) do
        local entry = key .. " " .. show(Config[key])
        if line ~= "" and #line + #entry + 2 > LINE_LENGTH then
            reply(player, line)
            line = ""
        end
        line = line == "" and entry or line .. ", " .. entry
    end
    reply(player, line)
end

function commands.set(player, args)
    local name, raw = string.match(args, "^(%S+)%s+(.+)$")
    local key = name and findSetting(name)
    if not key then
        reply(player, "usage: " .. PREFIX .. " set <setting> <value> - " .. PREFIX .. " settings lists them")
        return
    end
    local value = parse(key, raw)
    if value == nil then
        reply(player, string.format("%s takes %s", key, hint(key)))
        return
    end
    Config[key] = value
    save()
    Log.Notice(string.format("%s set %s = %s", tostring(player.name), key, show(value)))
    if key == "AutoBotCount" then
        local wanted, count = population.Apply(), population.Count()
        reply(player, string.format("AutoBotCount = %s: %d bots wanted, %d now%s", show(value), wanted, count,
            wanted > count and " - adding the rest" or wanted < count and " - the extra ones leave one at a time" or ""))
    else
        reply(player, key .. " = " .. show(value))
    end
end

function commands.reset(player, args)
    local all = string.lower(args) == "all"
    local key = findSetting(args)
    if not all and not key then
        reply(player, "usage: " .. PREFIX .. " reset <setting> | all")
        return
    end
    for _, name in ipairs(all and names or { key }) do
        Config[name] = defaults[name]
    end
    save()
    if all or key == "AutoBotCount" then
        population.Apply()
    end
    Log.Notice(string.format("%s reset %s", tostring(player.name), all and "all settings" or key))
    reply(player, all and "all settings back to Config.lua's" or key .. " = " .. show(Config[key]))
end

function commands.add(player, args)
    local count, team = string.match(args, "^(%d+)%s*(%d*)$")
    count, team = tonumber(count), tonumber(team)
    if not count or count < 1 or (team and team ~= 1 and team ~= 2) then
        reply(player, "usage: " .. PREFIX .. " add <count> [team 1 or 2]")
        return
    end
    local added, wanted = population.Add(count, team)
    if added == 0 then
        reply(player, string.format("no free player slots (%d bots wanted)", wanted))
        return
    end
    Log.Notice(string.format("%s added %d bot(s)", tostring(player.name), added))
    reply(player, string.format("%d bot(s) joining one at a time - keeping up to %d", added, wanted))
end

function commands.kickall(player)
    local removed = population.KickAll()
    Log.Notice(string.format("%s removed all bots", tostring(player.name)))
    reply(player, string.format("%d bot(s) removed - they come back on the next map (or %s add)", removed, PREFIX))
end

function commands.help(player)
    reply(player, PREFIX .. " report <what happened> | perf | settings")
    if isAdmin(player) then
        reply(player, PREFIX .. " set amount <count|auto> | set <setting> <value> | reset <setting|all> | add <count> [team] | kickall")
    end
end

function Commands.Install(functions)
    population = functions
    for key, value in pairs(Config) do
        local kind = type(value)
        if kind == "number" or kind == "boolean" or kind == "string" then
            defaults[key] = value
            table.insert(names, key)
        end
    end
    table.sort(names)
    load()

    Events:Subscribe("Player:Chat", function(player, _, text)
        local command, word, args = string.match(text, "^%s*(%S+)%s*(%S*)%s*(.-)%s*$")
        if not command or string.lower(command) ~= PREFIX then
            return nil
        end
        word = string.lower(word)
        if adminOnly[word] and not isAdmin(player) then
            reply(player, "only the server's admins (Admins in Config.lua) can do that")
        else
            (commands[word] or commands.help)(player, args)
        end
        return false
    end)
end

return Commands
