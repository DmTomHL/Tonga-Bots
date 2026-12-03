-- Final Stand: the play area shrinks toward a random end point. Every PROBE_EVERY s a grid round the flags is tested
-- with Game:IsOutsideCombatArea; the inside part's centre is where bots head when the edge closes in.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Points = require('Points')

local FinalStand = {}

local PROBE_EVERY = 20.0
local GRID_RADIUS = 450.0
local GRID_STEP = 30.0

local timer = 0.0
local centre = { nil, nil }   -- team -> the inside part's centre (vector) or nil
local insideCount = { 0, 0 }
local levelStart = nil

function FinalStand.Reset()
    timer, centre, insideCount, levelStart = 0.0, { nil, nil }, { 0, 0 }, nil
end

-- The middle of the level's capture points (Final Stand's two HQ bases), for the grid.
local function middle()
    local sx, sy, sz, n = 0, 0, 0, 0
    for _, p in ipairs(Points.List()) do
        if p.position then
            sx, sy, sz, n = sx + p.position.x, sy + p.position.y, sz + p.position.z, n + 1
        end
    end
    return n > 0 and vector.create(sx / n, sy / n, sz / n) or nil
end

local function probe()
    local mid = middle()
    if not mid then
        return
    end
    for team = 1, 2 do
        local count, total, cx, cz = 0, 0, 0, 0
        local x = -GRID_RADIUS
        while x <= GRID_RADIUS do
            local z = -GRID_RADIUS
            while z <= GRID_RADIUS do
                local p = vector.create(mid.x + x, mid.y, mid.z + z)
                total += 1
                if not Game:IsOutsideCombatArea(p, team) then
                    count += 1
                    cx, cz = cx + p.x, cz + p.z
                end
                z += GRID_STEP
            end
            x += GRID_STEP
        end
        insideCount[team] = count
        centre[team] = count > 0 and vector.create(cx / count, mid.y, cz / count) or nil
        Stats.Add("finalStandProbes")
        Log.Info(string.format("final stand area: %.0f s in, team %d - %d of %d grid points inside (%.0f m2 of a %.0f m square)%s",
            Clock.now - levelStart, team, count, total, count * GRID_STEP * GRID_STEP, 2 * GRID_RADIUS,
            centre[team] and string.format(", centre [%.0f, %.0f]", centre[team].x, centre[team].z) or ""))
    end
end

-- Once a simulation tick (Final Stand only).
function FinalStand.Update(deltaTime)
    levelStart = levelStart or Clock.now
    timer -= deltaTime
    if timer > 0 then
        return
    end
    timer = PROBE_EVERY
    probe()
end

local EDGE_MARGIN = 25.0  -- metres outward from the bot: outside there, it heads in
local CENTRE_SPREAD = 12.0

-- Edge within EDGE_MARGIN: walk to the bot's own spot near the centre (so the team doesn't stack). False if it has room.
function FinalStand.Move(bot, transform, deltaTime, Navigator)
    local team = bot.player.teamId
    local c = centre[team]
    if not c then
        return false
    end
    local feet = transform.trans
    local dx, dz = feet.x - c.x, feet.z - c.z
    local d = math.sqrt(dx * dx + dz * dz)
    local state = bot.finalStand
    if not state then
        state = { checkAt = 0, closing = false, spot = nil }
        bot.finalStand = state
    end
    if Clock.now >= state.checkAt then
        state.checkAt = Clock.now + 1.0
        local probeAt = d > 1 and vector.create(feet.x + dx / d * EDGE_MARGIN, feet.y, feet.z + dz / d * EDGE_MARGIN) or feet
        local closing = Game:IsOutsideCombatArea(feet, team) or Game:IsOutsideCombatArea(probeAt, team)
        if closing and not state.closing then
            local angle = (bot.player.id * 2.39996) % (2 * math.pi)
            local r = CENTRE_SPREAD * ((bot.player.id * 0.618) % 1)
            state.spot = vector.create(c.x + math.cos(angle) * r, feet.y, c.z + math.sin(angle) * r)
            local snapped = NavMesh:Snap(state.spot)
            state.spot = snapped or state.spot
            Stats.Add("finalStandMovesIn")
            Log.Limited("final stand in", string.format("%s: the edge within %.0f m - heading in, %.0f m to the centre", bot.name,
                EDGE_MARGIN, d))
        end
        state.closing = closing
    end
    if not state.closing or not state.spot then
        return false
    end
    bot.objective.why = "final stand - the area closes, heading in"
    bot.objective.activity = string.format("%.0f m from the centre", d)
    Navigator.NavigateTo(bot, transform, state.spot, deltaTime, true)
    return true
end

return FinalStand
