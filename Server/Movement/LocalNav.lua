-- Local navigation layer on top of TONGA's native NavMesh:
--   1. 4-state non-polluting stuck classifier (traffic / door_leaf / cliff / blocked) so friendly queues and doorways
--      never trigger NavMesh:MarkObstacle / MarkBlocked.
--   2. Doorway centerline threading using each barrier's world forward vector so bots cross door frames squarely.
--   3. Lightweight 2D reciprocal friendly separation (ORCA-style shoulder passing) with a shared 5 Hz team snapshot.
--   4. Floor-locked monotonic waypoint cursor & same-floor corner lead for multi-story buildings (Rotterdam, Underground).
--   5. Squad-shared corridor cache so squadmates moving to the same objective reuse a fresh path instead of issuing
--      redundant NavMesh:RequestPath calls.
--   6. Multi-band smart climb / vault assist (0.55 m low step, 1.10 m sandbag/fence, 1.55-2.05 m BFV high mantle)
--      running before chest detour, with facing alignment, 0.20 s vault hold, per-spot failure cooldown, and calm-only
--      low-obstacle shortcut gating.
--   7. Context-aware anti-clumping spacing (1.35 m doorways, 2.5 m elsewhere).

local Clock = require('../Clock')
local Stats = require('../Stats')
local Doors = require('Doors')

local LocalNav = {}

local MAX_FLOOR_DY = 1.85       -- vertical tolerance for same-floor waypoint/friendly checks (m)
local TEAM_CACHE_TTL = 0.20     -- refresh team positions at 5 Hz across all bots on that team
local TRAFFIC_DIST = 2.15       -- friendly ahead within this range counts as body-block traffic, not a solid wall
local TRAFFIC_COS = 0.42        -- ~65 deg half-cone ahead
local ORCA_RADIUS = 2.20        -- lateral yield radius in open corridors
local ORCA_DOOR_RADIUS = 1.65   -- tighter yield radius near doorways
local DOOR_GUIDE_RANGE = 3.00   -- approach distance where doorway centerline alignment engages
local DOOR_STANDOFF = 1.15      -- alignment point distance along the door's normal (m)
local SQUAD_PATH_TTL = 6.0      -- max age (s) of a shared squad corridor
local SQUAD_GOAL_TOL = 10.0     -- max flat distance between shared goal and requesting bot's goal
local SQUAD_ENTRY_DIST = 14.0   -- max flat distance from bot to the shared corridor's nearest waypoint

local teamSnapshots = {}        -- teamId -> { at = number, entries = { { id, x, y, z, fx, fz }, ... } }
local squadCorridors = {}       -- "team:squad" -> { at = number, goal = vec, path = { vec, ... } }

local function clamp(x, lo, hi)
    if x < lo then return lo end
    if x > hi then return hi end
    return x
end

local function flatDistSq(ax, az, bx, bz)
    local dx = ax - bx
    local dz = az - bz
    return dx * dx + dz * dz
end

local function flatDist(ax, az, bx, bz)
    return math.sqrt(flatDistSq(ax, az, bx, bz))
end

local function refreshTeamSnapshot(team)
    local now = Clock.now
    local snap = teamSnapshots[team]
    if snap and (now - snap.at) < TEAM_CACHE_TTL then
        return snap.entries
    end
    local entries = {}
    if PlayerManager and PlayerManager.GetPlayersByTeam then
        local players = PlayerManager:GetPlayersByTeam(team)
        if players then
            for i = 1, #players do
                local p = players[i]
                local sol = p and p.soldier
                if sol and sol.isAlive then
                    local tf = sol.worldTransform
                    local tr = tf and tf.trans
                    if tr then
                        local fwd = tf.forward
                        local fx, fz = 0.0, 1.0
                        if fwd then
                            local fl = math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
                            if fl > 1e-3 then
                                fx, fz = fwd.x / fl, fwd.z / fl
                            end
                        end
                        entries[#entries + 1] = {
                            id = p.id or i,
                            x = tr.x,
                            y = tr.y,
                            z = tr.z,
                            fx = fx,
                            fz = fz,
                        }
                    end
                end
            end
        end
    end
    teamSnapshots[team] = { at = now, entries = entries }
    return entries
end

-- Resets per-level caches on Level:Loaded.
function LocalNav.Reset()
    teamSnapshots = {}
    squadCorridors = {}
end

-- Allows unit tests or custom callers to inject a team snapshot directly.
function LocalNav.SetTeamSnapshotForTest(team, entries, atTime)
    teamSnapshots[team] = { at = atTime or Clock.now, entries = entries or {} }
end

-- 1. 4-State Non-Polluting Stuck Classifier.
-- Returns: kind ("traffic" | "door_leaf" | "cliff" | "blocked"), yieldSide (-1 or +1 when kind == "traffic").
function LocalNav.ClassifyStuck(bot, feet, dx, dz, goalDy)
    -- (a) Check for a friendly soldier directly ahead on the same floor (doorway/corridor traffic jam).
    local player = bot and bot.player
    local team = player and player.teamId
    local selfId = (player and player.id) or 0
    if team then
        local mates = refreshTeamSnapshot(team)
        local bestD2 = TRAFFIC_DIST * TRAFFIC_DIST
        local blockerCross = 0.0
        local blockerId = 0
        local blockerAlign = 0.0
        local found = false
        for i = 1, #mates do
            local m = mates[i]
            if m.id ~= selfId and math.abs(m.y - feet.y) <= MAX_FLOOR_DY then
                local rx = m.x - feet.x
                local rz = m.z - feet.z
                local d2 = rx * rx + rz * rz
                if d2 > 1e-4 and d2 < bestD2 then
                    local d = math.sqrt(d2)
                    local dot = (rx * dx + rz * dz) / d
                    if dot >= TRAFFIC_COS then
                        bestD2 = d2
                        blockerCross = dx * rz - dz * rx
                        blockerId = m.id
                        blockerAlign = dx * m.fx + dz * m.fz
                        found = true
                    end
                end
            end
        end
        if found then
            -- Steer away from blocker's side; on exact head-on both keep right (opposite world sides),
            -- on same-direction overtaking split deterministically by player.id.
            local yieldSide
            if math.abs(blockerCross) > 0.15 then
                yieldSide = blockerCross > 0 and -1 or 1
            elseif blockerAlign < -0.3 then
                yieldSide = -1
            else
                yieldSide = (selfId < blockerId) and 1 or -1
            end
            Stats.Add("navTrafficYields")
            return "traffic", yieldSide
        end
    end

    -- (b) Standing inside/against a doorway: never poison a door with NavMesh:MarkObstacle.
    if Doors and Doors.Near and Doors.Near(feet, 2.0) then
        Stats.Add("navDoorBlocksAvoided")
        return "door_leaf", 0
    end

    -- (c) Steep vertical mismatch with target/waypoint: handle via drop-vault/repath, not flat obstacle marking.
    if goalDy and (goalDy > 1.75 or goalDy < -2.20) then
        return "cliff", 0
    end

    -- (d) Confirmed static obstruction.
    return "blocked", 0
end

-- 2. Doorway Centerline Threading.
-- When a bot's line to (goalX, goalZ) crosses a nearby door, aligns the bot through the door's centerline axis
-- (`door.position +/- normal * DOOR_STANDOFF`) so it walks straight through instead of snagging on the frame.
-- Returns adjusted (targetX, targetZ, active).
function LocalNav.DoorCenterlineTarget(feet, goalX, goalZ, goalY)
    if not Doors or not Doors.NearestInfo then
        return goalX, goalZ, false
    end
    local door = Doors.NearestInfo(feet, DOOR_GUIDE_RANGE)
    if not door or not door.position then
        return goalX, goalZ, false
    end
    local dp = door.position
    if math.abs(dp.y - feet.y) > 2.2 then
        return goalX, goalZ, false
    end
    if goalY and math.abs(goalY - dp.y) > 2.5 then
        return goalX, goalZ, false
    end
    -- Don't override when already right at the final goal next to the door.
    if flatDist(feet.x, feet.z, goalX, goalZ) < 1.2 then
        return goalX, goalZ, false
    end

    -- Pick the axis (door forward vs orthogonal) that actually separates feet and goal across the doorway.
    local ax, az = door.fx or 0.0, door.fz or 1.0
    local al = math.sqrt(ax * ax + az * az)
    if al < 1e-3 then
        return goalX, goalZ, false
    end
    ax, az = ax / al, az / al

    local function evalAxis(nx, nz)
        local fAlong = (feet.x - dp.x) * nx + (feet.z - dp.z) * nz
        local gAlong = (goalX - dp.x) * nx + (goalZ - dp.z) * nz
        local fLat = (feet.x - dp.x) * (-nz) + (feet.z - dp.z) * nx
        local gLat = (goalX - dp.x) * (-nz) + (goalZ - dp.z) * nx
        -- Crossing: feet and goal are on opposite sides of the door plane and the segment passes near the jamb.
        if (fAlong * gAlong) < -0.15 and math.abs(fAlong) < 2.65 then
            local t = math.abs(fAlong) / (math.abs(fAlong) + math.abs(gAlong) + 1e-4)
            local crossLat = fLat + (gLat - fLat) * t
            if math.abs(crossLat) <= 1.25 then
                return true, fAlong, fLat, gAlong
            end
        end
        return false, 0, 0, 0
    end

    local ok, fAlong, fLat, gAlong = evalAxis(ax, az)
    local nx, nz = ax, az
    if not ok then
        local ox, oz = -az, ax
        ok, fAlong, fLat, gAlong = evalAxis(ox, oz)
        if ok then
            nx, nz = ox, oz
        end
    end
    if not ok then
        return goalX, goalZ, false
    end

    local exitSign = gAlong >= 0 and 1.0 or -1.0
    -- Approaching off-center before the threshold: aim at the entry centerline first; once lined up or inside the
    -- threshold, aim straight through to the opposite-side exit centerline.
    local tx, tz
    if math.abs(fAlong) > 0.65 and math.abs(fLat) > 0.30 then
        local entrySign = -exitSign
        local off = math.min(DOOR_STANDOFF, math.abs(fAlong) * 0.75)
        tx = dp.x + nx * (entrySign * off)
        tz = dp.z + nz * (entrySign * off)
    else
        tx = dp.x + nx * (exitSign * DOOR_STANDOFF)
        tz = dp.z + nz * (exitSign * DOOR_STANDOFF)
    end
    Stats.Add("navDoorAligns")
    return tx, tz, true
end

-- 3. Lightweight 2D Reciprocal Friendly Separation (ORCA-style shoulder yield).
-- Gently biases desired unit direction (dx, dz) around close same-floor teammates with deterministic head-on
-- tie-breaking by player.id so two bots in a tunnel pass cleanly without ping-ponging.
-- Returns: outDx, outDz, yielded (bool), speedScale (0.65..1.0).
function LocalNav.ApplyFriendlyYield(bot, feet, dx, dz, nearDoor)
    local player = bot and bot.player
    local team = player and player.teamId
    local selfId = (player and player.id) or 0
    if not team then
        return dx, dz, false, 1.0
    end

    local mates = refreshTeamSnapshot(team)
    local radius = nearDoor and ORCA_DOOR_RADIUS or ORCA_RADIUS
    local r2 = radius * radius
    local rxSum, rzSum = 0.0, 0.0
    local yielded = false
    local speedScale = 1.0

    -- Left perpendicular of travel direction (dx, dz)
    local lx, lz = -dz, dx

    for i = 1, #mates do
        local m = mates[i]
        if m.id ~= selfId and math.abs(m.y - feet.y) <= MAX_FLOOR_DY then
            local ox = m.x - feet.x
            local oz = m.z - feet.z
            local d2 = ox * ox + oz * oz
            if d2 > 1e-4 and d2 < r2 then
                local d = math.sqrt(d2)
                local ahead = (ox * dx + oz * dz) / d
                -- Only yield to teammates ahead or right alongside (ignore teammates trailing behind).
                if ahead > -0.15 then
                    local weight = (radius - d) / radius
                    local lat = (ox * lx + oz * lz) / d
                    local sideSign
                    if math.abs(lat) > 0.18 then
                        -- Push away from the side the teammate occupies.
                        sideSign = lat > 0 and -1.0 or 1.0
                    elseif (dx * m.fx + dz * m.fz) < -0.3 then
                        -- Head-on approach: both keep to their own right -> opposite world sides!
                        sideSign = -1.0
                    else
                        -- Same-direction overtaking: deterministic left/right split by player.id.
                        sideSign = (selfId < m.id) and 1.0 or -1.0
                    end
                    local push = weight * (nearDoor and 0.45 or 0.68)
                    rxSum = rxSum + lx * (sideSign * push)
                    rzSum = rzSum + lz * (sideSign * push)
                    yielded = true

                    -- If a teammate is directly in front at a tight doorway, ease throttle briefly so they clear.
                    if nearDoor and d < 1.25 and ahead > 0.72 and selfId > m.id then
                        speedScale = math.min(speedScale, 0.65)
                    end
                end
            end
        end
    end

    if not yielded then
        return dx, dz, false, 1.0
    end

    local nx = dx + rxSum
    local nz = dz + rzSum
    local nl = math.sqrt(nx * nx + nz * nz)
    if nl < 1e-3 then
        return dx, dz, false, speedScale
    end
    nx, nz = nx / nl, nz / nl

    -- Clamp max steering deflection to +/-55 deg so friendly yield never reverses a bot into a wall.
    local dot = nx * dx + nz * dz
    if dot < 0.57 then
        local cross = dx * nz - dz * nx
        local s = cross >= 0 and 0.819 or -0.819
        nx = dx * 0.573 - dz * s
        nz = dx * s + dz * 0.573
    end

    Stats.Add("navOrcaYields")
    return nx, nz, true, speedScale
end

-- 4. Floor-Locked Monotonic Waypoint Cursor & Same-Floor Corner Lead.
-- Advances nav.index past reached/passed waypoints ONLY on the same elevation layer (|dy| <= MAX_FLOOR_DY),
-- preventing multi-story buildings (Underground, Rotterdam, Devastation) from falsely skipping upper/lower waypoints.
function LocalNav.AdvanceFloorLockedCursor(nav, feet, reachDist)
    local path = nav.path
    local n = #path
    while nav.index < n do
        local current = path[nav.index]
        local nextPoint = path[nav.index + 1]
        local dy = math.abs(current.y - feet.y)
        if dy > MAX_FLOOR_DY then
            Stats.Add("navFloorLocks")
            break
        end
        local toCurrent = flatDist(current.x, current.z, feet.x, feet.z)
        local laneReached = nav.laneTarget and nav.laneIndex == nav.index and nav.lanePath == path
            and math.abs(nav.laneTarget.y - feet.y) <= MAX_FLOOR_DY
            and flatDist(nav.laneTarget.x, nav.laneTarget.z, feet.x, feet.z) < reachDist
        local reached = (toCurrent < reachDist) or laneReached
        local nextSameFloor = math.abs(nextPoint.y - feet.y) <= MAX_FLOOR_DY
        local passed = nextSameFloor and toCurrent < 4.0
            and flatDist(nextPoint.x, nextPoint.z, feet.x, feet.z) < flatDist(nextPoint.x, nextPoint.z, current.x, current.z)
        if not reached and not passed then
            break
        end
        nav.index = nav.index + 1
    end
end

-- Pure-Pursuit corner lead: when within 2.6 m of an open same-floor corner (not near a door), gently blends toward
-- the following waypoint so bots arc smoothly around corners instead of braking to a sharp stop at each vertex.
function LocalNav.CornerLeadTarget(nav, feet, target)
    local path = nav.path
    if not path or nav.index >= #path then
        return target
    end
    local cur = path[nav.index]
    local nxt = path[nav.index + 1]
    if not cur or not nxt then
        return target
    end
    if math.abs(cur.y - feet.y) > MAX_FLOOR_DY or math.abs(nxt.y - cur.y) > 1.2 then
        return target
    end
    local toCur = flatDist(target.x, target.z, feet.x, feet.z)
    if toCur > 2.6 or toCur < 0.6 then
        return target
    end
    if Doors and Doors.Near and Doors.Near(cur, 2.2) then
        return target
    end
    local segLen = flatDist(nxt.x, nxt.z, cur.x, cur.z)
    if segLen < 1.5 then
        return target
    end
    local alpha = clamp((2.6 - toCur) / 2.6, 0.0, 0.55)
    local lx = target.x + (nxt.x - target.x) * alpha
    local ly = target.y + (nxt.y - target.y) * alpha
    local lz = target.z + (nxt.z - target.z) * alpha
    if vector and vector.create then
        return vector.create(lx, ly, lz)
    end
    return { x = lx, y = ly, z = lz }
end

-- 5. Squad-Shared Corridor Cache.
-- Publishes a verified multi-waypoint path for squadmates heading to the same objective.
function LocalNav.PublishSquadPath(bot, goal, waypoints)
    local player = bot and bot.player
    if not player or not goal or not waypoints or #waypoints < 3 then
        return
    end
    local team = player.teamId
    local squad = player.squadId
    if not team or not squad or squad == 0 then
        return
    end
    local key = tostring(team) .. ":" .. tostring(squad)
    local copy = {}
    for i = 1, #waypoints do
        copy[i] = waypoints[i]
    end
    squadCorridors[key] = {
        at = Clock.now,
        goal = goal,
        path = copy,
    }
end

-- Attempts to reuse a fresh squadmate corridor to the same objective.
-- Returns (waypointsSlice, startIndex) if reusable, or nil to let Navigator issue a fresh NavMesh:RequestPath.
function LocalNav.TryReuseSquadPath(bot, feet, goal)
    local player = bot and bot.player
    if not player or not goal then
        return nil
    end
    local team = player.teamId
    local squad = player.squadId
    if not team or not squad or squad == 0 then
        return nil
    end
    local key = tostring(team) .. ":" .. tostring(squad)
    local entry = squadCorridors[key]
    if not entry then
        return nil
    end
    if (Clock.now - entry.at) > SQUAD_PATH_TTL then
        squadCorridors[key] = nil
        return nil
    end
    if flatDist(entry.goal.x, entry.goal.z, goal.x, goal.z) > SQUAD_GOAL_TOL
        or math.abs(entry.goal.y - goal.y) > 2.5 then
        return nil
    end

    local path = entry.path
    local bestIdx, bestD = nil, SQUAD_ENTRY_DIST
    for i = 1, #path do
        local wp = path[i]
        if math.abs(wp.y - feet.y) <= 2.0 then
            local d = flatDist(wp.x, wp.z, feet.x, feet.z)
            if d < bestD then
                bestD = d
                bestIdx = i
            end
        end
    end
    if not bestIdx then
        return nil
    end
    -- Require clear direct navmesh walk to the entry waypoint when more than 2.5 m off the shared corridor.
    if bestD > 2.5 and NavMesh and NavMesh.CanGoStraight then
        if not NavMesh:CanGoStraight(feet, path[bestIdx]) then
            return nil
        end
    end

    local slice = {}
    for i = bestIdx, #path do
        slice[#slice + 1] = path[i]
    end
    if #slice == 0 then
        return nil
    end
    Stats.Add("navSquadPathsReused")
    return slice, 1
end

--------------------------------------------------------------------------------
-- 6. Multi-Band Smart Climb / Vault Assist (0.55 m low / 1.10 m mid / 1.55-2.05 m high mantle)
--------------------------------------------------------------------------------

local VAULT_HOLD_SEC = 0.20       -- sustained EIAJump+EIAVault hold so Frostbite reliably enters vault/mantle
local VAULT_COMMIT_SEC = 0.85     -- window to verify forward/upward progress after starting a vault
local VAULT_FAIL_TTL = 12.0       -- suppress re-vaulting the same failed 1.5 m cell so bots detour cleanly
local VAULT_ALIGN_COS = 0.78      -- ~38 deg cone: square up to the obstacle before pressing vault

local function vec3(x, y, z)
    if vector and vector.create then
        return vector.create(x, y, z)
    end
    return { x = x, y = y, z = z }
end

local function vaultCellKey(feet, dx, dz)
    local ax = feet.x + dx * 0.85
    local az = feet.z + dz * 0.85
    return tostring(math.floor(ax / 1.5)) .. ":" .. tostring(math.floor(az / 1.5))
end

local function isVaultCellFailed(state, key, now)
    local failed = state.vaultFailed
    if not failed then
        return false
    end
    local untilAt = failed[key]
    if not untilAt then
        return false
    end
    if now >= untilAt then
        failed[key] = nil
        return false
    end
    return true
end

local function markVaultCellFailed(state, key, now)
    local failed = state.vaultFailed
    if not failed then
        failed = {}
        state.vaultFailed = failed
    end
    failed[key] = now + VAULT_FAIL_TTL
end

-- Advance vault hold & failure verification timers each Steering tick.
function LocalNav.TickVaultState(state, feet, deltaTime)
    if state.vaultHoldTimer and state.vaultHoldTimer > 0 then
        state.vaultHoldTimer = state.vaultHoldTimer - deltaTime
        if state.vaultHoldTimer < 0 then
            state.vaultHoldTimer = 0
        end
    end
    local commit = state.vaultCommit
    if not commit then
        return
    end
    -- Early success: climbed up >= 0.45 m or cleared >= 0.85 m horizontally.
    local moved = flatDist(feet.x, feet.z, commit.startX, commit.startZ)
    local climbed = feet.y - commit.startY
    if moved >= 0.85 or climbed >= 0.45 then
        state.vaultCommit = nil
        return
    end
    commit.timer = commit.timer - deltaTime
    if commit.timer <= 0 then
        markVaultCellFailed(state, commit.key, Clock.now)
        state.vaultCommit = nil
        Stats.Add("navVaultFailed")
    end
end

-- Probe ahead BEFORE Steering's CHEST_HEIGHT detour so 1.2-1.6 m sandbags/fences and 1.6-2.05 m BFV high mantles
-- are vaulted squarely instead of triggering a sideways detour.
-- probeFn(height, length) -> bool (true if vertical wall hit)
-- hitFn(fromVec, toVec) -> bool (true if solid surface hit)
-- headroomFn(posVec, height) -> bool (true if overhead clearance is free)
-- Returns vaultKind ("low" | "mid" | "high") or nil.
function LocalNav.AnalyzeVault(state, feet, dx, dz, steerGoalY, trustPath, probeFn, hitFn, headroomFn)
    -- Never vault into an openable door frame; let Doors open it cleanly.
    if Doors.Near(feet, 1.6) then
        return nil
    end
    local key = vaultCellKey(feet, dx, dz)
    if isVaultCellFailed(state, key, Clock.now) then
        return nil
    end

    local pathDrop = (trustPath and steerGoalY) and (feet.y - steerGoalY) or 0
    local landDepth = math.min(math.max(1.3, pathDrop + 0.65), 6.0)
    local aheadPos = vec3(feet.x + dx * 0.95, feet.y, feet.z + dz * 0.95)

    -- Band 1: Low step / rubble / curb / half-sandbag (0.45 m - 1.05 m) & hollow railings (0.90 m bar)
    local lowHit = probeFn(0.55, 0.95)
    local midHit = probeFn(1.10, 1.05)
    local railHit = (not lowHit and not midHit) and probeFn(0.90, 0.95) or false
    if (lowHit or railHit) and not midHit then
        -- Quick-path: 0.55 m or 0.90 m railing blocked & 1.10 m clear
        local lx, lz = feet.x + dx * 1.65, feet.z + dz * 1.65
        if hitFn(vec3(lx, feet.y + 0.95, lz), vec3(lx, feet.y - landDepth, lz))
            and headroomFn(feet, 2.15) and headroomFn(aheadPos, 2.15) then
            return "low"
        end
    end

    -- Open ground fast-out: a grounded mid/high wall always blocks at 1.10 m.
    if not midHit then
        return nil
    end

    -- Band 2: Medium wall / sandbag / fence / railing (0.95 m - 1.60 m)
    local highHit = probeFn(1.65, 1.15)
    if not highHit then
        local lx, lz = feet.x + dx * 1.75, feet.z + dz * 1.75
        if hitFn(vec3(lx, feet.y + 1.45, lz), vec3(lx, feet.y - landDepth, lz))
            and headroomFn(feet, 2.25) and headroomFn(aheadPos, 2.25) then
            return "mid"
        end
        return nil
    end

    -- Band 3: BFV high mantle / wall climb (1.60 m - 2.05 m)
    if not probeFn(2.15, 1.20) then
        local wantUp = steerGoalY ~= nil and (steerGoalY - feet.y) > 0.55
        local topX, topZ = feet.x + dx * 1.35, feet.z + dz * 1.35
        local hasClimbTop = hitFn(vec3(topX, feet.y + 2.10, topZ), vec3(topX, feet.y + 0.95, topZ))
        local farX, farZ = feet.x + dx * 2.05, feet.z + dz * 2.05
        local hasFarLand = hitFn(vec3(farX, feet.y + 1.95, farZ), vec3(farX, feet.y - landDepth, farZ))
        if (hasClimbTop or (wantUp and hasFarLand))
            and headroomFn(feet, 2.65) and headroomFn(aheadPos, 2.65) then
            return "high"
        end
    end

    return nil
end

-- Start a sustained vault/mantle input press once body facing is aligned.
function LocalNav.BeginVault(state, feet, dx, dz, vaultKind)
    state.vaultHoldTimer = VAULT_HOLD_SEC
    state.jumpCooldown = (vaultKind == "high") and 1.5 or 1.1
    state.vaultCommit = {
        startX = feet.x,
        startZ = feet.z,
        startY = feet.y,
        timer = VAULT_COMMIT_SEC,
        key = vaultCellKey(feet, dx, dz),
    }
    Stats.Add("navSmartVaults")
    if vaultKind == "high" then
        Stats.Add("navHighMantles")
    end
end

function LocalNav.VaultAlignCos()
    return VAULT_ALIGN_COS
end

-- Safe out-of-combat check for low-obstacle fence/sandbag shortcuts (never vault shortcuts while under fire).
function LocalNav.IsCalmForShortcut(bot)
    local combat = bot and bot.combat
    if not combat then
        return false
    end
    return not combat.targetVisible
        and (combat.lastSeenTimer or 0) <= 0
        and (combat.attackerTimer or 0) <= 0
        and (combat.suppression or 0) <= 0.1
end

--------------------------------------------------------------------------------
-- 7. Context-Aware Anti-Clumping
--------------------------------------------------------------------------------

-- Personal spacing radius for Bot:ApplySeparation: tight 1.35 m in doorways so teams flow through frames without
-- jamming, 2.5 m elsewhere so bots don't bunch up.
function LocalNav.SeparationRadius(bot, feet)
    if Doors.Near(feet, 2.2) then
        return 1.35
    end
    return 2.50
end

return LocalNav
