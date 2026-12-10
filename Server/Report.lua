-- Problem reports (!bots report, Commands.lua): a file in plugins\Tonga-Bots\data with the map, the reporter's spot,
-- the bots near them, perf, the round's totals and the recent bot events.

local Clock = require('Clock')
local Log = require('Log')
local Perf = require('Perf')

local Report = {}

local NEAR_BOTS = 8
local COOLDOWN = 10.0 -- s between one player's reports
local MAX_REPORTS = 50 -- report files kept (~0.3 MB each)

local BotManager = nil
local lastReportAt = {} -- player id -> Clock.now

local function reply(player, message)
    player:SendMessage("[Tonga-Bots] " .. message)
end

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
    return soldier and soldier.isValid and soldier.worldTransform.trans or nil
end

local function describe(bot, from)
    if not bot:IsValid() then
        return string.format("%s (invalid)", tostring(bot.name))
    end
    local p = position(bot.player)
    local parts = { string.format("%s team %d", bot.name, bot.player.teamId) }
    if not p then
        table.insert(parts, "dead")
    else
        table.insert(parts, string.format("at [%.1f, %.1f, %.1f]%s", p.x, p.y, p.z,
            from and string.format(" %.0f m away", vector.magnitude(p - from)) or ""))
        table.insert(parts, string.format("alive %.0f s", bot.lifeTime))
        if bot:Soldier() == nil then
            table.insert(parts, "downed")
        end
    end
    table.insert(parts, "order " .. tostring(bot.order and bot.order.kind))
    if bot.objective and bot.objective.activity and bot.objective.activity ~= "" then
        table.insert(parts, "doing " .. tostring(bot.objective.activity))
    end
    if bot.flight then
        table.insert(parts, "flying")
    elseif bot.drive then
        table.insert(parts, "vehicle " .. tostring(bot.drive.phase))
    elseif bot.player.inVehicle then
        table.insert(parts, "in a vehicle")
    end
    if bot.combat and bot.combat.targetVisible then
        table.insert(parts, "has a target")
    end
    if bot.nav and bot.nav.stuck then
        table.insert(parts, "stuck")
    end
    if bot.bounds and bot.bounds.outside then
        table.insert(parts, "OUTSIDE the combat area")
    end
    return table.concat(parts, ", ")
end

local function write(player, text)
    local from = position(player)
    local lines = {
        "Tonga-Bots report",
        "time: " .. os.date("%Y-%m-%d %H:%M:%S"),
        "by: " .. tostring(player.name),
        "what happened: " .. (text ~= "" and text or "(nothing typed)"),
        string.format("map: %s, mode: %s, %.0f s since the plugin loaded", tostring(Game:GetMapName()), tostring(Game:GetGameMode()), Clock.now),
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
    table.insert(lines, BotManager.SummaryText())

    -- Up to NEAR_BOTS (8) nearest bots (the first 8 in list order when the reporter has no soldier).
    local list = {}
    for _, bot in ipairs(BotManager.GetBots()) do
        if bot:IsValid() then
            local p = position(bot.player)
            table.insert(list, { bot = bot, distance = (from and p) and vector.magnitude(p - from) or math.huge })
        end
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
        if file:match("^report%-.*%.txt$") then
            table.insert(old, file)
        end
    end
    table.sort(old)
    for i = 1, #old - (MAX_REPORTS - 1) do
        File:Delete(old[i])
    end
    local name = string.format("report-%s-%d.txt", os.date("%Y%m%d-%H%M%S"), player.id) -- (two players in one second)
    File:Write(name, table.concat(lines, "\n") .. "\n")
    Log.Notice(string.format("report from %s saved to plugins\\Tonga-Bots\\data\\%s: %s", tostring(player.name), name, text))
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
    local name = write(player, text:gsub("%c", " "):sub(1, 300))
    reply(player, "saved plugins\\Tonga-Bots\\data\\" .. name .. " - send that file. Thanks!")
end

-- !bots perf: the bots' milliseconds a tick over the last minute.
function Report.Perf(player)
    local t = Perf.lastTotal
    if not t then
        reply(player, "no numbers yet - ask again in a minute")
        return
    end
    reply(player, string.format("%d bots: %.1f ms a tick on average, %.1f ms worst, %.0f ticks/s, longest gap %.0f ms (last minute)",
        t.bots, t.avg, t.worst, t.tickRate, t.worstGap))
end

function Report.Install(botManager)
    BotManager = botManager
end

return Report
