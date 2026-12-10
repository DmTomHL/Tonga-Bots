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
local FINE_RADIUS = 45.0
local FINE_STEP = 7.5

local timer = 0.0
local centre = { nil, nil }   -- team -> the inside part's centre (vector) or nil
local levelStart = nil

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

function FinalStand.Reset()
    timer, centre, levelStart = 0.0, { nil, nil }, nil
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

local function scanGrid(origin, radius, step, team)
    local count, total, cx, cz = 0, 0, 0, 0
    local x = -radius
    while x <= radius do
        local z = -radius
        while z <= radius do
            local p = vector.create(origin.x + x, origin.y, origin.z + z)
            total += 1
            if not Game:IsOutsideCombatArea(p, team) then
                count += 1
                cx, cz = cx + p.x, cz + p.z
            end
            z += step
        end
        x += step
    end
    return count, total, count > 0 and vector.create(cx / count, origin.y, cz / count) or nil
end

local function probe()
    local mid = middle()
    if not mid then
        return
    end
    for team = 1, 2 do
        local count, total, found = scanGrid(mid, GRID_RADIUS, GRID_STEP, team)
        -- Refine with a finer local grid once the circle shrinks small (or if the coarse grid slipped past it).
        local refineOrigin = found or centre[team]
        if refineOrigin and (count == 0 or count <= 9) then
            local fineCount, _, fineCentre = scanGrid(refineOrigin, FINE_RADIUS, FINE_STEP, team)
            if fineCount > 0 then
                found = fineCentre
            end
        end
        if found then
            centre[team] = found
        elseif centre[team] and Game:IsOutsideCombatArea(centre[team], team) then
            centre[team] = nil
        end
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
local SPOT_SHIFT_DIST = 10.0
local SPOT_ARRIVED = 6.0

local function pickSpot(bot, c, feetY)
    local angle = (bot.player.id * 2.39996) % (2 * math.pi)
    local r = CENTRE_SPREAD * ((bot.player.id * 0.618) % 1)
    local spot = vector.create(c.x + math.cos(angle) * r, feetY, c.z + math.sin(angle) * r)
    local snapped = NavMesh:Snap(spot)
    spot = snapped or spot
    if Game:IsOutsideCombatArea(spot, bot.player.teamId) then
        local fallback = vector.create(c.x, feetY, c.z)
        spot = NavMesh:Snap(fallback) or fallback
    end
    return spot
end

-- Edge within EDGE_MARGIN: walk to the bot's own spot near the centre (so the team doesn't stack). False if it has room
-- or has already arrived safely inside the combat area.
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
        state = { checkAt = 0, closing = false, outsideNow = false, spot = nil, centreAt = nil }
        bot.finalStand = state
    end
    if Clock.now >= state.checkAt then
        state.checkAt = Clock.now + 1.0
        local outsideNow = Game:IsOutsideCombatArea(feet, team)
        local probeAt = d > 1 and vector.create(feet.x + dx / d * EDGE_MARGIN, feet.y, feet.z + dz / d * EDGE_MARGIN) or feet
        local closing = outsideNow or Game:IsOutsideCombatArea(probeAt, team)
        local needSpot = not state.spot
            or not state.centreAt
            or flat(state.centreAt, c) > SPOT_SHIFT_DIST
            or Game:IsOutsideCombatArea(state.spot, team)
        if closing and (not state.closing or needSpot) then
            state.spot = pickSpot(bot, c, feet.y)
            state.centreAt = c
            if not state.closing then
                Stats.Add("finalStandMovesIn")
                Log.Limited("final stand in", string.format("%s: the edge within %.0f m - heading in, %.0f m to the centre", bot.name,
                    EDGE_MARGIN, d))
            end
        end
        state.closing = closing
        state.outsideNow = outsideNow
    end
    if not state.closing or not state.spot then
        return false
    end
    if flat(feet, state.spot) <= SPOT_ARRIVED and not state.outsideNow then
        return false
    end
    bot.objective.why = "final stand - the area closes, heading in"
    bot.objective.activity = string.format("%.0f m from the centre", d)
    Navigator.NavigateTo(bot, transform, state.spot, deltaTime, true)
    return true
end

return FinalStand
