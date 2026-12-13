-- Bots in a human-led squad play with the human: they go for the flag the leader ordered, else the flag the leader is
-- at, else escort the leader on their own spot round it. Not in plant modes, Outpost or Final Stand.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Points = require('Points')

local SquadLead = {}

local LEADER_FLAG_RANGE = 50.0
local ESCORT_RADIUS = { 6.0, 14.0 }
local ESCORT_LEASH = 20.0  -- the spot is picked again when the leader is this far from it
local CACHE_TIME = 1.0
local ORDER_FLAG_RANGE = 30.0 -- m from the ordered entity to the flag it is taken for

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local orders = {} -- "team:squad" -> the flag (capture point) its human leader ordered

-- A level: the old level's orders go.
function SquadLead.Reset()
    orders = {}
end

-- A human squad leader ordered the entity at x, y, z: a capturable flag there becomes the squad's order, else none.
function SquadLead.OnSquadOrder(player, x, y, z)
    if player.onlineId == 0 or player.squadId == 0 or not player.isSquadLeader then
        return
    end
    local at = vector.create(x, y, z)
    local best, bestDistance = nil, ORDER_FLAG_RANGE
    for _, p in ipairs(Points.List()) do
        local d = flat(p.position, at)
        if Points.IsCapturable(p) and d < bestDistance then
            best, bestDistance = p, d
        end
    end
    orders[player.teamId .. ":" .. player.squadId] = best
    Stats.Add(best and "squadOrders" or "squadOrdersNotFlag")
    Log.Notice(string.format("squad order: %s (team %d squad %d) -> %s", tostring(player.name), player.teamId,
        player.squadId, best and ("flag " .. best.name) or string.format("not a flag, at [%.0f, %.0f]", x, z)))
end

-- The bot's squad's human leader with a living soldier on foot, or nil (cached CACHE_TIME s per bot).
local function leaderOf(bot)
    local s = bot.squadLead
    if not s then
        s = { at = -1e9, leader = nil }
        bot.squadLead = s
    end
    local me = bot.player
    if Clock.now - s.at >= CACHE_TIME then
        s.at = Clock.now
        s.leader = nil
        if me.squadId ~= 0 then
            for _, mate in ipairs(PlayerManager:GetPlayersBySquad(me.teamId, me.squadId)) do
                if mate ~= me and mate.onlineId ~= 0 and mate.isSquadLeader then
                    s.leader = mate
                end
            end
        end
    end
    local leader = s.leader
    if not leader or not leader.isValid or leader.teamId ~= me.teamId or leader.squadId ~= me.squadId or not leader.isSquadLeader then
        s.leader = nil
        return nil
    end
    if leader.inVehicle then
        return nil
    end
    local soldier = leader.soldier
    return soldier and soldier.isAlive and leader or nil
end

-- The live capturable non-base flag the bot's human squad leader ordered, or nil.
function SquadLead.OrderedFlag(bot)
    local me = bot and bot.player
    if not me or me.squadId == 0 then
        return nil
    end
    leaderOf(bot)
    local humanLeader = bot.squadLead and bot.squadLead.leader
    if not humanLeader or not humanLeader.isValid then
        return nil
    end
    local orderKey = me.teamId .. ":" .. me.squadId
    local ordered = orders[orderKey]
    if not ordered then
        return nil
    end
    local live = Points.Get(ordered.key)
    if live and Points.IsCapturable(live) and not Points.IsBase(live) then
        return live
    end
    orders[orderKey] = nil
    return nil
end

-- True when the bot is locked to a valid active human squad order or following a living human leader at a flag.
function SquadLead.HasActiveOrder(bot)
    local o = bot and bot.objective
    local me = bot and bot.player
    if not o or not me or me.squadId == 0 then
        return false
    end
    if SquadLead.OrderedFlag(bot) then
        return true
    end
    local leader = leaderOf(bot)
    if leader and o.squadLeadFlag then
        local live = Points.Get(o.squadLeadFlag)
        if live and Points.IsCapturable(live) and not Points.IsBase(live) then
            return true
        end
    end
    return false
end

local function clearSquadLeadFlag(o)
    if o.squadLeadFlag then
        if o.directorKey == o.squadLeadFlag then
            o.directorKey = nil
        end
        o.squadLeadFlag = nil
    end
end

-- Before the flag choice: the leader's flag becomes the bot's pick. Returns the escort spot, or nil.
function SquadLead.Think(bot)
    local leader = leaderOf(bot)
    local o = bot.objective
    -- The leader's order first (a human-led squad only; bot.squadLead.leader is kept while the leader is dead).
    local humanLeader = bot.squadLead.leader
    local orderKey = bot.player.teamId .. ":" .. bot.player.squadId
    local ordered = humanLeader and humanLeader.isValid and orders[orderKey]
    if ordered then
        local live = Points.Get(ordered.key)
        if not live or not Points.IsCapturable(live) or Points.IsBase(live) then
            orders[orderKey] = nil
            ordered = nil
            clearSquadLeadFlag(o)
        else
            ordered = live
        end
    end
    if ordered then
        o.directorKey = ordered.key
        local held = Points.Secured(ordered, bot.player.teamId)
        o.directorRole = held and 2 or 1
        o.defenderRole = held
        o.escort = nil
        if o.squadLeadFlag ~= ordered.key then
            o.squadLeadFlag = ordered.key
            if o.flag then
                o.flag.timer = 0
            end
            Stats.Add("squadOrderFlagPicks")
            Log.Limited("squad order", string.format("%s follows its leader %s's order: flag %s", bot.name,
                tostring(humanLeader.name), ordered.name))
        end
        return nil
    end
    if not leader then
        o.escort = nil
        clearSquadLeadFlag(o)
        return nil
    end
    local at = leader.soldier.worldTransform.trans
    local best, bestDistance = nil, LEADER_FLAG_RANGE
    for _, p in ipairs(Points.List()) do
        if Points.IsCapturable(p) and not Points.IsBase(p) then
            local d = flat(p.position, at)
            if d < bestDistance then
                best, bestDistance = p, d
            end
        end
    end
    if best then
        o.directorKey = best.key
        local held = Points.Secured(best, bot.player.teamId)
        o.directorRole = held and 2 or 1
        o.defenderRole = held
        o.escort = nil
        if o.squadLeadFlag ~= best.key then
            o.squadLeadFlag = best.key
            if o.flag then
                o.flag.timer = 0
            end
            Stats.Add("squadLeadFlagPicks")
            Log.Limited("squad lead flag", string.format("%s goes with its leader %s to flag %s", bot.name, tostring(leader.name), best.name))
        end
        return nil
    end
    clearSquadLeadFlag(o)
    -- Vehicle drivers (tanks/LVTs/cars) skip the 10-25 m pedestrian escort leash when no flag is ordered, so they
    -- keep pushing frontline objectives instead of parking idly behind the human squad leader.
    if bot.drive and bot.drive.phase == "driving" then
        o.escort = nil
        return nil
    end
    -- Its own spot round the leader, picked again once the leader has moved off it.
    local e = o.escort
    if not e or flat(e.around, at) > ESCORT_LEASH then
        local angle = (bot.player.id * 2.39996) % (2 * math.pi)
        local radius = ESCORT_RADIUS[1] + (bot.player.id * 0.618 % 1) * (ESCORT_RADIUS[2] - ESCORT_RADIUS[1])
        local spot = vector.create(at.x + math.cos(angle) * radius, at.y, at.z + math.sin(angle) * radius)
        e = { around = at, spot = NavMesh:Snap(spot) or spot, leader = leader.name }
        o.escort = e
        Stats.Add("squadLeadEscortSpots")
    end
    return e.spot
end

-- Walk to the escort spot round the leader and watch there. False when there's no escort.
function SquadLead.Move(bot, transform, deltaTime, Navigator, Steering)
    local e = bot.objective.escort
    if not e then
        return false
    end
    local feet = transform.trans
    local d = flat(feet, e.spot)
    bot.objective.why = "with its squad leader " .. tostring(e.leader)
    bot.objective.activity = string.format("%.0f m from its spot by the leader", d)
    if d > 3 then
        Navigator.NavigateTo(bot, transform, e.spot, deltaTime, d > 15)
    else
        Steering.LookAround(bot, transform, 2.0, deltaTime)
    end
    Stats.Add("squadLeadEscortTicks")
    return true
end

return SquadLead
