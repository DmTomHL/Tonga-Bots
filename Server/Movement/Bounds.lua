-- Keeping bots inside their team's combat area (the navmesh runs past the border). Twice a second a bot remembers its
-- last spot inside; a point 8 m ahead that is outside is blocked for paths (5 min); a bot outside walks straight back
-- (the game kills it after TimeToReturn otherwise).

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Steering = require('Steering')
local Water = require('Water')

local Bounds = {}

local CHECK_PERIOD = 0.5
local LOOK_AHEAD = 8.0
local RETURN_DEPTH = 6.0 -- m past the last inside spot a bot outside walks back to
local MOVED_RINGS = { 10, 20, 35, 50, 70, 95, 125, 180 } -- m out the area-moved search looks for a spot inside
local PING_PONG_WINDOW = 15.0 -- s window for consecutive OOB returns to escalate into an area bypass
local AHEAD_BLOCK_WINDOW = 4.0 -- s window for consecutive ahead-OOB blocks to escalate into an area bypass
local BYPASS_ESCALATE_COUNT = 2 -- repeated blocks or returns before requesting an area bypass

local function newState()
    return { timer = 0.0, lastInside = nil, outside = false, aheadBlocks = 0, lastAheadBlockAt = -1e9, pingPongCount = 0, lastReturnAt = -1e9 }
end

function Bounds.Reset(bot)
    bot.bounds = newState()
end

function Bounds.IsOutside(position, teamId)
    return Game:IsOutsideCombatArea(position, teamId)
end

-- Where a route leaves the team's combat area: walking `points` from `from` (the first, points[first]), a sample every
-- `step` m up to `range` m. Returns the first outside spot and the index of the last waypoint before it, or nil.
function Bounds.FirstOutside(points, first, from, teamId, step, range)
    local walked = 0
    for k = first, #points do
        local to = points[k]
        local length = math.sqrt((to.x - from.x) ^ 2 + (to.z - from.z) ^ 2)
        local steps = math.max(1, math.ceil(length / step))
        for s = 1, steps do
            local t = s / steps
            local at = vector.create(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t, from.z + (to.z - from.z) * t)
            if Bounds.IsOutside(at, teamId) then
                return at, k - 1
            end
        end
        walked += length
        if walked > range then
            return nil
        end
        from = to
    end
    return nil
end

local BOUNDS_STEER_OPTS = { boundsReturn = true }
local DrivingModule = nil

-- True when the bot is on foot outside the combat area with a known return spot.
function Bounds.IsOutsideOnFoot(bot)
    local state = bot and bot.bounds
    if not state or not state.outside or not state.lastInside then
        return false
    end
    if bot.player and bot.player.inVehicle then
        return false
    end
    return true
end

-- Steers an out-of-bounds bot back inside once per tick, preserving combat aim only when actively engaging a visible target.
function Bounds.SteerBack(bot, transform, deltaTime)
    if not Bounds.IsOutsideOnFoot(bot) then
        return false
    end
    local state = bot.bounds
    local feet = transform.trans
    local engaged = bot.combat ~= nil and bot.combat.targetVisible == true
    if not engaged then
        bot.move.prone = false
        bot.wantCrouch = false
        bot.action.interact = false
    end
    Stats.Add("boundsReturnTicks")
    local back = state.returnTo or state.lastInside
    Steering.Steer(bot, transform, back, deltaTime, true, false, BOUNDS_STEER_OPTS)
    -- With a visible target the view stays on it, so "forward" would walk at it: move on the body's own axes instead.
    if engaged then
        local f, r = transform.forward, transform.right
        local dx, dz = back.x - feet.x, back.z - feet.z
        local d = math.sqrt(dx * dx + dz * dz)
        local rowF, rowR = math.sqrt(f.x * f.x + f.z * f.z), math.sqrt(r.x * r.x + r.z * r.z)
        if d > 0.35 and rowF > 1e-3 and rowR > 1e-3 then
            bot.move.forward = (dx * f.x + dz * f.z) / (d * rowF)
            bot.move.strafe = -(dx * r.x + dz * r.z) / (d * rowR)
            bot.move.sprint = false
            Stats.Add("boundsReturnOnRows")
        end
    end
    return true
end

-- Runs the periodic combat-area check (every CHECK_PERIOD) and updates bounds state / ahead blocks / vehicle ejects.
function Bounds.Update(bot, transform, deltaTime, inVehicle)
    local state = bot.bounds
    local feet = transform.trans
    local teamId = bot.player.teamId

    state.timer -= deltaTime
    if state.timer <= 0 then
        state.timer = CHECK_PERIOD
        if not Bounds.IsOutside(feet, teamId) then
            if state.outside then
                Log.Limited("bounds back", string.format("%s back inside the combat area at [%.1f, %.1f]", bot.name, feet.x, feet.z))
                bot.nav.stuck = true -- a fresh path from here
                local recentReturn = Clock.now - (state.lastReturnAt or -1e9) < PING_PONG_WINDOW
                state.pingPongCount = recentReturn and ((state.pingPongCount or 0) + 1) or 1
                state.lastReturnAt = Clock.now
                -- (Not from a vehicle: the request would wait for the next walk on foot with a stale cut point.)
                if state.pingPongCount >= BYPASS_ESCALATE_COUNT and bot.nav and not bot.player.inVehicle then
                    bot.nav.areaBypassWanted = true
                    bot.nav.areaCutAt = state.outsideAt or feet
                end
            end
            state.outside = false
            state.lastInside, state.returnTo = feet, nil
            -- Look ahead along the body's facing: the way on leaves the area there.
            local forward = transform.forward
            local length = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
            if length > 1e-3 then
                local ahead = feet + vector.create(forward.x / length * LOOK_AHEAD, 0, forward.z / length * LOOK_AHEAD)
                if Bounds.IsOutside(ahead, teamId) then
                    NavMesh:MarkBlocked(ahead, 6.0, 300)
                    bot.nav.stuck = true
                    if bot.drive then
                        bot.drive.repathTimer = 0.0 -- (a vehicle's route too)
                    end
                    local recentBlock = Clock.now - (state.lastAheadBlockAt or -1e9) < AHEAD_BLOCK_WINDOW
                    state.aheadBlocks = recentBlock and ((state.aheadBlocks or 0) + 1) or 1
                    state.lastAheadBlockAt = Clock.now
                    if state.aheadBlocks >= BYPASS_ESCALATE_COUNT and bot.nav and bot.nav.goal and not bot.player.inVehicle
                        and not Bounds.IsOutside(bot.nav.goal, teamId) then
                        bot.nav.areaBypassWanted = true
                        bot.nav.areaCutAt = ahead
                    end
                    Stats.Add("boundsAheadBlocks")
                else
                    state.aheadBlocks = 0
                end
            end
        elseif state.lastInside then
            -- The area itself moved (a fallen sector): the remembered spot is outside too.
            if Bounds.IsOutside(state.lastInside, teamId) then
                -- Walk to the nearest spot inside the area as it is now (MOVED_RINGS); none: follow the goal.
                -- (The goal alone can be too far to reach before TimeToReturn.)
                local inside = nil
                for _, r in ipairs(MOVED_RINGS) do
                    for k = 0, 15 do
                        local a = k * math.pi / 8
                        local p = vector.create(feet.x + math.cos(a) * r, feet.y, feet.z + math.sin(a) * r)
                        if not Bounds.IsOutside(p, teamId) then
                            inside = p
                            break
                        end
                    end
                    if inside then
                        break
                    end
                end
                if inside then
                    if not state.outside and (not state.outsideSince or Clock.now - (state.lastOutsideAt or 0) > 10) then
                        state.outsideSince, state.outsideAt = Clock.now, feet
                    else
                        state.outsideSince = state.outsideSince or Clock.now
                        state.outsideAt = state.outsideAt or feet
                    end
                    state.lastOutsideAt = Clock.now
                    state.lastInside, state.returnTo = inside, inside
                    state.outside = true
                    state.outsideAt = feet
                    Stats.Add("boundsMovedBackIn")
                    Log.Limited("bounds moved", string.format("%s outside the combat area at [%.1f, %.1f] and its last inside spot is outside too (the area moved) - back to the nearest inside spot [%.1f, %.1f], %.0f m",
                        bot.name, feet.x, feet.z, inside.x, inside.z, math.sqrt((inside.x - feet.x) ^ 2 + (inside.z - feet.z) ^ 2)))
                else
                    Log.Limited("bounds moved", string.format("%s outside the combat area at [%.1f, %.1f] and its last inside spot is outside too (the area moved), nothing inside within %.0f m - following its goal",
                        bot.name, feet.x, feet.z, MOVED_RINGS[#MOVED_RINGS]))
                    state.lastInside = nil
                    state.outside = false
                end
                bot.nav.stuck = true
            else
                -- In a land vehicle outside for 5 s, moving or not: get out and walk back (the game's TimeToReturn is
                -- 10 s; the vehicle's own stuck exit is too slow). Not in planes or at sea: crews thrown out there die.
                if inVehicle == true and Water.OnLand(feet) and state.outside and state.outsideSince and Clock.now - state.outsideSince > 5 then
                    Stats.Add("boundsVehicleExits")
                    Log.Limited("bounds vehicle exit", string.format("%s's vehicle stuck outside the combat area at [%.1f, %.1f] for %.0f s - getting out to walk back",
                        bot.name, feet.x, feet.z, Clock.now - state.outsideSince))
                    bot.player:ExitVehicle(true)
                    if not DrivingModule then
                        DrivingModule = require('Driving')
                    end
                    if DrivingModule and DrivingModule.Forget then
                        DrivingModule.Forget(bot)
                    end
                    state.outsideSince = Clock.now
                end
                -- (Out again within 10 s keeps the first exit's clock and spot: the game's timer doesn't reset either.)
                if not state.outside and (not state.outsideSince or Clock.now - (state.lastOutsideAt or 0) > 10) then
                    state.outsideSince, state.outsideAt = Clock.now, feet
                end
                state.lastOutsideAt = Clock.now
                if not state.outside then
                    -- Aim RETURN_DEPTH m past the last inside spot (if inside): that spot sits right at the border, and
                    -- bots heading for it drifted along the line and stayed out.
                    local dx, dz = state.lastInside.x - feet.x, state.lastInside.z - feet.z
                    local d = math.sqrt(dx * dx + dz * dz)
                    state.returnTo = nil
                    if d > 0.1 then
                        local deeper = vector.create(state.lastInside.x + dx / d * RETURN_DEPTH, state.lastInside.y,
                            state.lastInside.z + dz / d * RETURN_DEPTH)
                        if not Bounds.IsOutside(deeper, teamId) then
                            state.returnTo = deeper
                        end
                    end
                    local back = state.returnTo or state.lastInside
                    Log.Limited("bounds left", string.format("%s left the combat area at [%.1f, %.1f] - heading back to [%.1f, %.1f]",
                        bot.name, feet.x, feet.z, back.x, back.z))
                    NavMesh:MarkBlocked(feet, 8.0, 300)
                    if bot.drive then
                        bot.drive.repathTimer = 0.0
                    end
                    Stats.Add("boundsLeft")
                end
                state.outside = true
            end
        end
    end

end

return Bounds
