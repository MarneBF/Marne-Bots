-- Problem reports (!bots report, init.lua), after Tonga-Bots' Report.lua: a file in plugins\MARNE-Bots\data with the
-- map, the reporter's spot, the bots near them, perf, the round's totals and the recent bot events.

local Clock = require('Clock')
local Log = require('Log')
local Perf = require('Perf')
local Stats = require('Stats')

local Report = {}

local NEAR_BOTS = 8
local COOLDOWN = 10.0 -- s between one player's reports
local MAX_REPORTS = 50 -- report files kept

local getBots = function() return {} end
local lastReportAt = {} -- player id -> Clock.now

local function reply(player, message)
    player:SendMessage("[MARNE-Bots] " .. message)
end

-- Where a player is: their vehicle's position when mounted, else their soldier's; nil when dead or not spawned.
local function position(player)
    if not (player and player.isValid) then
        return nil
    end
    if player.inVehicle then
        local vehicle = player.vehicle
        local transform = vehicle and vehicle.isValid and vehicle.transform
        if transform and transform.trans then
            return transform.trans
        end
    end
    local soldier = player.soldier
    return soldier and soldier.isValid and soldier.position or nil
end

local function describe(bot, from)
    local player = bot.handle
    -- (A ServerPlayer; plain integer handles of the old CreatePlayer form have no fields to describe.)
    if type(player) == "number" or type(player) == "nil" or not player.isValid then
        return string.format("bot %s (gone)", tostring(bot.id))
    end
    local parts = { string.format("%s team %d", tostring(player.name), bot.team or player.teamId) }
    local p = position(player)
    local soldier = player.soldier
    if not p then
        table.insert(parts, "dead")
    else
        table.insert(parts, string.format("at [%.1f, %.1f, %.1f]%s", p.x, p.y, p.z,
            from and string.format(" %.0f m away", vector.magnitude(p - from)) or ""))
        if soldier and soldier.isValid and soldier.isInteractiveManDown then
            table.insert(parts, "downed")
        end
    end
    table.insert(parts, "order " .. tostring(bot.order and bot.order.id))
    if bot.flag and bot.flag.id ~= nil and not (bot.order and bot.order.id == bot.flag.id) then
        table.insert(parts, "flag " .. tostring(bot.flag.id))
    end
    if player.inVehicle then
        local vehicle = player.vehicle
        local kind = vehicle and vehicle.isValid and vehicle.controllableType
        table.insert(parts, string.format("in %s seat %s", kind and string.match(kind, "([^/]+)$") or "a vehicle",
            tostring(player.controlledEntryId)))
        if bot.drive then
            table.insert(parts, "driving")
        end
    end
    if bot.visible and bot.target then
        table.insert(parts, "has a target")
    end
    if bot.rescue or bot.patient then
        table.insert(parts, "reviving")
    end
    local steer = bot.steer
    if steer and (steer.stuckStreak or 0) > 0 then
        table.insert(parts, string.format("stuck (streak %d)", steer.stuckStreak))
    end
    if bot.trappedAt then
        table.insert(parts, "trapped")
    end
    return table.concat(parts, ", ")
end

local function write(player, text)
    local from = position(player)
    local bots = getBots()
    local alive = 0
    for _, bot in bots do
        if bot.alive then alive += 1 end
    end
    local lines = {
        "MARNE-Bots report",
        "time: " .. os.date("%Y-%m-%d %H:%M:%S"),
        "by: " .. tostring(player.name),
        "what happened: " .. (text ~= "" and text or "(nothing typed)"),
        string.format("map: %s, mode: %s, %.0f s since the plugin loaded", tostring(Game.GetMapName and Game:GetMapName()),
            tostring(Game.GetGameMode and Game:GetGameMode()), Clock.now),
        from and string.format("reporter at [%.1f, %.1f, %.1f], team %d", from.x, from.y, from.z, player.teamId)
            or string.format("reporter dead or not spawned, team %d", player.teamId),
        "",
        "== perf ==",
    }
    for _, line in ipairs(Perf.last or { "(no perf period finished yet)" }) do
        table.insert(lines, line)
    end
    table.insert(lines, "")
    table.insert(lines, "== round ==")
    table.insert(lines, string.format("bots %d, alive %d", #bots, alive))
    table.insert(lines, Stats.Summary({}))

    -- Up to NEAR_BOTS (8) nearest bots (the first 8 in list order when the reporter has no soldier).
    local list = {}
    for _, bot in bots do
        local p = type(bot.handle) ~= "number" and bot.handle and bot.handle.isValid and position(bot.handle) or nil
        table.insert(list, { bot = bot, distance = (from and p) and vector.magnitude(p - from) or math.huge })
    end
    table.sort(list, function(a, b)
        return a.distance < b.distance
    end)
    table.insert(lines, "")
    table.insert(lines, string.format("== bots (%d, nearest %d) ==", #list, math.min(#list, NEAR_BOTS)))
    for i = 1, math.min(#list, NEAR_BOTS) do
        table.insert(lines, describe(list[i].bot, from))
    end

    table.insert(lines, "")
    table.insert(lines, "== recent bot events (seconds since the plugin loaded) ==")
    for _, line in ipairs(Log.Recent()) do
        table.insert(lines, line)
    end

    -- Any player can type the command: only the newest MAX_REPORTS files are kept (the names sort by date).
    local old = {}
    for _, file in ipairs(File:List()) do
        if string.match(file, "^report%-.*%.txt$") then
            table.insert(old, file)
        end
    end
    table.sort(old)
    for i = 1, #old - (MAX_REPORTS - 1) do
        File:Delete(old[i])
    end
    local name = string.format("report-%s-%d.txt", os.date("%Y%m%d-%H%M%S"), player.id) -- (two players in one second)
    File:Write(name, table.concat(lines, "\n") .. "\n")
    Log.Notice(string.format("report from %s saved to plugins\\MARNE-Bots\\data\\%s: %s", tostring(player.name), name, text))
    return name
end

-- !bots report <what happened>
function Report.Save(player, text)
    local now = Clock.now
    for id, at in pairs(lastReportAt) do
        if now - at >= COOLDOWN then
            lastReportAt[id] = nil
        end
    end
    local last = lastReportAt[player.id]
    if last and now - last < COOLDOWN then
        reply(player, "a report was just saved - wait a few seconds")
        return
    end
    lastReportAt[player.id] = now
    -- (Player text: one line, so it can't fake lines in the log or the file.)
    local name = write(player, string.sub(string.gsub(text, "%c", " "), 1, 300))
    reply(player, "saved plugins\\MARNE-Bots\\data\\" .. name .. " - send that file. Thanks!")
end

-- !bots perf: the bots' milliseconds a tick over the last summary period.
function Report.Perf(player)
    local t = Perf.lastTotal
    if not t then
        reply(player, "no numbers yet - ask again in a minute")
        return
    end
    reply(player, string.format("%d bots: %.1f ms a tick on average, %.1f ms worst, %.0f ticks/s, longest gap %.0f ms",
        t.bots, t.avg, t.worst, t.tickRate, t.worstGap))
end

-- bots: a function returning init.lua's bot list.
function Report.Install(bots)
    getBots = bots
end

return Report
