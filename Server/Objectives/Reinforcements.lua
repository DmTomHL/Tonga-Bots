-- Squad call-ins (TONGA SquadManager API): bot squad leaders spend requisition points on
-- supply drops, smoke barrages, sector artillery, reinforcement vehicles, and V-1 / JB-2 rockets.
-- Guarded by `if not SquadManager` so the plugin remains compatible on builds without SquadManager.
-- Limited to bot-led squads (player.onlineId == 0) so human squad requisition points are untouched.

local Config = require('../../Shared/Config')
local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Points = require('Points')
local Water = require('../Movement/Water')
local Perception = require('../Combat/Perception')

local Reinforcements = {}

local CHECK_PERIOD = 8.0 -- seconds for a full sweep across bot squad leaders
local STEP_PERIOD = 0.6 -- minimum seconds between staggered leader evaluation steps
local SQUAD_COOLDOWN = 45.0 -- minimum seconds between consecutive call-ins by the same bot squad
local FAIL_COOLDOWN = 20.0 -- backoff seconds after a refused call-in
local INITIAL_TIMER = 2.0 -- initial delay seconds after level load
local INITIAL_STATUS_LOG_TIMER = 15.0 -- initial delay seconds before first status summary
local STATUS_LOG_PERIOD = 45.0 -- seconds between periodic status summaries
local MAX_SQUAD_ID = 64

local SKY_START_OFFSET = 1.5 -- meters above ground for sky clearance ray origin
local SKY_CHECK_HEIGHT = 45.0 -- meters upward to confirm open sky
local WALK_LINE_HEIGHT = 1.15 -- chest-height meters for supply reachability ray
local PROBE_REACH = 0.98 -- raycast fraction threshold
local DEEP_WATER_DEPTH = 1.2 -- meters of water depth treated as impassable
local SNAP_UP_OFFSET = 1.0 -- meters above query point for initial navmesh snap
local SNAP_MAX_FLAT = 12.0 -- max horizontal drift in meters accepted from navmesh snap
local SNAP_SCAN_STEP = 4.0 -- downward scan increment in meters for elevated flag markers
local SNAP_SCAN_MAX = 12.0 -- max downward scan depth in meters

local ARTILLERY_COST_SPLIT = 12000 -- cost threshold separating smoke from sector artillery
local HEAVY_VEHICLE_COST_SPLIT = 15000 -- cost threshold separating light from heavy vehicles
local ROCKET_BLAST_RADIUS = 30.0 -- meters
local ARTILLERY_BLAST_RADIUS = 24.0 -- meters
local ROCKET_FRIENDLY_CLEAR = 36.0 -- meters (includes arrival-delay safety margin)
local ARTILLERY_FRIENDLY_CLEAR = 31.0 -- meters (includes arrival-delay safety margin)
local ROCKET_MIN_ENEMIES = 3
local ARTILLERY_MIN_ENEMIES = 2

local SMOKE_MIN_RANGE = 22.0 -- meters
local SMOKE_CLUSTER_MAX_RANGE = 95.0 -- meters
local SMOKE_CONTACT_MAX_RANGE = 85.0 -- meters
local SMOKE_FLAG_MIN_RANGE = 25.0 -- meters
local SMOKE_FLAG_MAX_RANGE = 220.0 -- meters
local SMOKE_CLUSTER_RADIUS = 18.0 -- meters
local SMOKE_CONTACT_FRAC = 0.58 -- interpolation fraction toward lone enemy contact

local SUPPLY_MAX_DY = 2.2 -- max vertical delta in meters from leader
local SUPPLY_MAX_DIST = 16.0 -- max horizontal distance in meters from leader
local SUPPLY_ENEMY_CLEAR = 20.0 -- min enemy clearance in meters for immediate drop
local SUPPLY_ENEMY_NEAR = 30.0 -- enemy proximity penalty radius in meters
local SUPPLY_MATE_RADIUS = 25.0 -- teammate bonus radius in meters
local SUPPLY_FLAG_ENEMY_CLEAR = 28.0 -- min enemy clearance in meters at fallback held flag
local VEHICLE_NEAR_OFFSET = 12.0 -- meters from leader for fallback vehicle spot

-- Item states from TONGA's SquadManager: 0 Disabled, 1 Idle, 2 Reserved, 3 InUse, 4 CoolDown (ready = idle and affordable).
local STATE_DISABLED = 0
local STATE_IDLE = 1
local ARTILLERY_PROMOTE_FRAC = 0.75 -- fraction of artillery cost that promotes a smoke goal to artillery
local ARTILLERY_DEFAULT_COST = 17750
local FALLBACK_MIN_COST_FRAC = 0.40 -- min cost ratio for fallback when desired item is cooling or capped

local MANUAL_STRIKE_DIST = 45.0 -- meters ahead of requester for manual artillery or rocket
local MANUAL_NEAR_DIST = 20.0 -- meters ahead of requester for manual supply, smoke, or vehicle
local MAX_STATUS_LINES = 6

local SKY_FLAGS = bit32.bor(
    RayCastFlags.CheckDetailMesh,
    RayCastFlags.DontCheckWater,
    RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter,
    RayCastFlags.DontCheckPhantoms
)

local OPEN_SKY_OFFSETS = {
    { 2.5, 0.0 },
    { -2.5, 0.0 },
    { 0.0, 2.5 },
    { 0.0, -2.5 },
    { 6.0, 0.0 },
    { -6.0, 0.0 },
    { 0.0, 6.0 },
    { 0.0, -6.0 },
    { 9.0, 9.0 },
    { -9.0, -9.0 },
}

local ROLE_CYCLE = {
    supplydrop = "smoke",
    smoke = "artillery",
    vehicle_light = "artillery",
    artillery = "vehicle_heavy",
    vehicle_heavy = "rocket",
    rocket = "artillery",
}

local INITIAL_GOAL_ORDERS = {
    { "rocket", "artillery", "vehicle_heavy", "smoke", "supplydrop" }, -- mod 0: rocket saver
    { "supplydrop", "smoke", "artillery", "vehicle_light" }, -- mod 1: early supply then smoke
    { "artillery", "smoke", "vehicle_light", "supplydrop" }, -- mod 2: sector artillery
    { "vehicle_heavy", "vehicle_light", "artillery", "smoke", "supplydrop" }, -- mod 3: heavy vehicle
    { "smoke", "artillery", "supplydrop" }, -- mod 4: smoke screen
    { "supplydrop", "vehicle_light", "smoke", "artillery" }, -- mod 5: early supply then light vehicle
}

local SMOKE_ENEMY_FRACS = { 0.58, 0.45, 0.72 }
local SMOKE_FLAG_FRACS = { 0.65, 0.50, 0.78 }

local SUPPLY_OFFSETS = {
    { -6.0, 0.0 },
    { -8.0, 0.0 },
    { -8.0, 4.5 },
    { -8.0, -4.5 },
    { -4.0, 6.0 },
    { -4.0, -6.0 },
    { -11.0, 4.0 },
    { -11.0, -4.0 },
    { 3.5, 6.0 },
    { 3.5, -6.0 },
}

local VEHICLE_NEAR_ANGLES = { 3.14, 2.2, -2.2, 0.0 }
local FALLBACK_ROLES = { "artillery", "vehicle_heavy", "vehicle_light", "smoke" }

local timer = INITIAL_TIMER
local leaderCursor = 1
local statusLogTimer = INITIAL_STATUS_LOG_TIMER
local sweepCatalogSeen = 0
local sweepTopPts = -1
local sweepTopInfo = "none"
local lastCatalogSeen = 0
local lastTopPts = -1
local lastTopInfo = "none"
local squadGoals = {} -- "team:squad" -> desired role string
local squadNextTry = {} -- "team:squad" -> Clock.now timestamp
local loggedCatalog = {} -- teamId -> true once faction items have been logged

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function isValidTeam(teamId)
    return teamId == 1 or teamId == 2
end

local function squadKey(teamId, squadId)
    return tostring(teamId) .. ":" .. tostring(squadId)
end

local function byCostAsc(a, b)
    return (a.cost or 0) < (b.cost or 0)
end

local function byPtsDesc(a, b)
    return a.pts > b.pts
end

function Reinforcements.Reset()
    timer = INITIAL_TIMER
    leaderCursor = 1
    statusLogTimer = INITIAL_STATUS_LOG_TIMER
    sweepCatalogSeen = 0
    sweepTopPts = -1
    sweepTopInfo = "none"
    lastCatalogSeen = 0
    lastTopPts = -1
    lastTopInfo = "none"
    squadGoals = {}
    squadNextTry = {}
    loggedCatalog = {}
end

-- Broadcast a concise status line to human players when DebugLog is enabled so normal play stays quiet.
local function notifyHumans(msg)
    if not Config or not Config.DebugLog or not PlayerManager or not PlayerManager.GetPlayers then
        return
    end
    for _, p in ipairs(PlayerManager:GetPlayers()) do
        if p and p.isValid and p.onlineId ~= 0 and p.SendMessage then
            p:SendMessage("[SquadCallIn] " .. msg)
        end
    end
end

-- True when sky overhead is unobstructed so crates, strikes, and smoke do not land on roofs.
local function hasClearSky(pos)
    if not RaycastManager or not RaycastManager.Raycast then
        return true
    end
    local from = vector.create(pos.x, pos.y + SKY_START_OFFSET, pos.z)
    local to = vector.create(pos.x, pos.y + SKY_CHECK_HEIGHT, pos.z)
    return RaycastManager:Raycast(from, to, SKY_FLAGS, PROBE_REACH) == nil
end

-- True when no solid wall blocks chest-height line of sight between leader and drop spot.
local function hasWalkLine(fromPos, toPos)
    if not RaycastManager or not RaycastManager.Raycast then
        return true
    end
    local a = vector.create(fromPos.x, fromPos.y + WALK_LINE_HEIGHT, fromPos.z)
    local b = vector.create(toPos.x, toPos.y + WALK_LINE_HEIGHT, toPos.z)
    return RaycastManager:Raycast(a, b, SKY_FLAGS, PROBE_REACH) == nil
end

local function inCombatArea(pos, teamId)
    if Game and Game.IsOutsideCombatArea then
        return not Game:IsOutsideCombatArea(pos, teamId)
    end
    return true
end

local function isDeepWater(pos)
    if Water and Water.IsDeep and Water.IsDeep(pos) then
        return true
    end
    if Water and Water.Surface then
        local surf = Water.Surface(pos)
        if surf and (surf - pos.y) >= DEEP_WATER_DEPTH then
            return true
        end
    end
    return false
end

local function isDryOpenGround(pos, teamId)
    return pos ~= nil and inCombatArea(pos, teamId) and hasClearSky(pos) and not isDeepWater(pos)
end

local function snapGround(pos)
    if NavMesh and NavMesh.IsAvailable and NavMesh:IsAvailable() and NavMesh.Snap then
        local snapped = NavMesh:Snap(vector.create(pos.x, pos.y + SNAP_UP_OFFSET, pos.z))
        if snapped and flat(snapped, pos) < SNAP_MAX_FLAT then
            return snapped
        end
        -- Flag markers often float 5-11 m above the capture floor; scan downward if the first snap missed.
        for drop = SNAP_SCAN_STEP, SNAP_SCAN_MAX, SNAP_SCAN_STEP do
            local low = NavMesh:Snap(vector.create(pos.x, pos.y - drop, pos.z))
            if low and flat(low, pos) < SNAP_MAX_FLAT then
                return low
            end
        end
    end
    return pos
end

-- Nudges a covered point into the nearest adjacent open-sky dry navmesh spot.
local function findOpenSkySpot(pos, teamId)
    local base = snapGround(pos)
    if isDryOpenGround(base, teamId) then
        return base
    end
    for _, off in ipairs(OPEN_SKY_OFFSETS) do
        local cand = snapGround(vector.create(pos.x + off[1], pos.y, pos.z + off[2]))
        if isDryOpenGround(cand, teamId) then
            return cand
        end
    end
    return nil
end

-- Classifies items returned by SquadManager:GetReinforcements into tactical roles without hard-coding faction ids.
local function classifyItems(items)
    local byRole = {}
    local arties = {}
    local vehs = {}
    for _, item in ipairs(items) do
        local kind = (item.kind or ""):lower()
        if kind == "rocket" then
            byRole.rocket = item
        elseif kind == "supplydrop" then
            byRole.supplydrop = item
        elseif kind == "artillery" then
            table.insert(arties, item)
        elseif kind == "vehicle" or kind == "vehicledrop" then
            table.insert(vehs, item)
        end
    end
    if #arties == 1 then
        if (arties[1].cost or 0) >= ARTILLERY_COST_SPLIT then
            byRole.artillery = arties[1]
        else
            byRole.smoke = arties[1]
        end
    elseif #arties >= 2 then
        table.sort(arties, byCostAsc)
        byRole.smoke = arties[1]
        byRole.artillery = arties[#arties]
    end
    if #vehs == 1 then
        if (vehs[1].cost or 0) >= HEAVY_VEHICLE_COST_SPLIT then
            byRole.vehicle_heavy = vehs[1]
        else
            byRole.vehicle_light = vehs[1]
        end
    elseif #vehs >= 2 then
        table.sort(vehs, byCostAsc)
        byRole.vehicle_light = vehs[1]
        byRole.vehicle_heavy = vehs[#vehs]
    end
    return byRole
end

local function isEnabledItem(item)
    return item ~= nil and item.state ~= STATE_DISABLED
end

local function pickInitialGoal(squadId, byRole)
    local list = INITIAL_GOAL_ORDERS[(squadId % #INITIAL_GOAL_ORDERS) + 1]
    for _, role in ipairs(list) do
        if isEnabledItem(byRole[role]) then
            return role
        end
    end
    for role, item in pairs(byRole) do
        if isEnabledItem(item) then
            return role
        end
    end
    return nil
end

local function logCatalogOnce(teamId, items)
    if loggedCatalog[teamId] or #items == 0 then
        return
    end
    loggedCatalog[teamId] = true
    local parts = {}
    for _, it in ipairs(items) do
        table.insert(parts, string.format(
            "%s(id=%d,cost=%d,max=%d,state=%d)",
            tostring(it.kind), it.id or -1, it.cost or 0, it.maxPerTeam or 0, it.state or -1
        ))
    end
    Log.Info(string.format("squad reinforcements team %d catalog: %s", teamId, table.concat(parts, ", ")))
end

-- Finds the densest cluster of outdoor living enemies clear of friendlies.
-- Runs pure-math clustering and friendly clearance before sky raycasts to avoid per-enemy raycast overhead.
local function findEnemyCluster(teamId, alive, blastRadius, minEnemies, friendlyClear)
    if not alive or #alive == 0 or not isValidTeam(teamId) then
        return nil, 0
    end
    local enemyTeam = 3 - teamId
    local bestPos, bestCount = nil, 0
    local r2 = blastRadius * blastRadius
    local fr2 = friendlyClear * friendlyClear
    for i = 1, #alive do
        local e = alive[i]
        if e.team == enemyTeam and e.position and inCombatArea(e.position, teamId) then
            local ex, ez = e.position.x, e.position.z
            local count = 0
            local sx, sy, sz = 0.0, 0.0, 0.0
            local safe = true
            for j = 1, #alive do
                local o = alive[j]
                if o.position then
                    local dx, dz = o.position.x - ex, o.position.z - ez
                    local d2 = dx * dx + dz * dz
                    if o.team == teamId then
                        if d2 < fr2 then
                            safe = false
                            break
                        end
                    elseif o.team == enemyTeam and d2 <= r2 then
                        count += 1
                        sx += o.position.x
                        sy += o.position.y
                        sz += o.position.z
                    end
                end
            end
            if safe and count >= minEnemies and count > bestCount and hasClearSky(e.position) then
                local raw = vector.create(sx / count, sy / count, sz / count)
                local cand = findOpenSkySpot(raw, teamId)
                if cand then
                    -- Re-verify friendly clearance around the final grounded centroid for strike travel time.
                    local fNear = 0
                    for j = 1, #alive do
                        local o = alive[j]
                        if o.team == teamId and o.position then
                            local dx, dz = o.position.x - cand.x, o.position.z - cand.z
                            if dx * dx + dz * dz < fr2 then
                                fNear += 1
                                break
                            end
                        end
                    end
                    if fNear == 0 then
                        bestPos, bestCount = cand, count
                    end
                end
            end
        end
    end
    return bestPos, bestCount
end

local function countNear(pos, alive, teamId, radius)
    if not alive then
        return 0
    end
    local r2 = radius * radius
    local n = 0
    for i = 1, #alive do
        local o = alive[i]
        if o.team == teamId and o.position then
            local dx, dz = o.position.x - pos.x, o.position.z - pos.z
            if dx * dx + dz * dz <= r2 then
                n += 1
            end
        end
    end
    return n
end

-- Picks a grounded, in-bounds world target appropriate for `role`.
local function pickTarget(role, leader, leaderTf, alive)
    local teamId = leader.teamId
    if not isValidTeam(teamId) or not leaderTf or not leaderTf.trans or not leaderTf.forward then
        return nil, "invalid leader transform or team"
    end
    local enemyTeam = 3 - teamId
    local pos = leaderTf.trans
    local fwd = leaderTf.forward
    local fl = math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
    local fx = fl > 1e-3 and (fwd.x / fl) or 0.0
    local fz = fl > 1e-3 and (fwd.z / fl) or 1.0

    if role == "rocket" or role == "artillery" then
        local blastR = role == "rocket" and ROCKET_BLAST_RADIUS or ARTILLERY_BLAST_RADIUS
        local clearR = role == "rocket" and ROCKET_FRIENDLY_CLEAR or ARTILLERY_FRIENDLY_CLEAR
        local minEnemies = role == "rocket" and ROCKET_MIN_ENEMIES or ARTILLERY_MIN_ENEMIES
        local cluster, count = findEnemyCluster(teamId, alive, blastR, minEnemies, clearR)
        if cluster then
            return cluster, string.format("enemy cluster (%d)", count)
        end
        -- Fallback: contested or enemy-held open-sky capturable flag with no friendlies inside clearR.
        local bestSpot, bestName, bestScore = nil, nil, -1e9
        for _, p in ipairs(Points.List()) do
            if Points.IsCapturable(p) and not Points.IsBase(p) and not Points.Secured(p, teamId)
                and inCombatArea(p.position, teamId) then
                local cand = findOpenSkySpot(p.position, teamId)
                if cand then
                    local friendlies = countNear(cand, alive, teamId, clearR)
                    local enemies = countNear(cand, alive, enemyTeam, blastR)
                    if friendlies == 0 and (enemies >= 1 or role == "artillery") then
                        local score = enemies * 100.0 + (p.contested and 40.0 or 0.0) - flat(pos, cand) * 0.1
                        if score > bestScore then
                            bestSpot, bestName, bestScore = cand, p.name, score
                        end
                    end
                end
            end
        end
        if bestSpot then
            return bestSpot, "flag " .. tostring(bestName)
        end
        return nil, "no safe open-sky strike target"
    elseif role == "smoke" then
        -- Priority 1: blind an active enemy firing cluster within engagement range.
        local bestEnemyPos, bestEnemyScore = nil, 0
        if alive then
            for i = 1, #alive do
                local e = alive[i]
                if e.team == enemyTeam and e.position then
                    local d = flat(pos, e.position)
                    if d >= SMOKE_MIN_RANGE and d <= SMOKE_CLUSTER_MAX_RANGE then
                        local mates = countNear(e.position, alive, enemyTeam, SMOKE_CLUSTER_RADIUS)
                        local score = mates * 20.0 - d * 0.2
                        if mates >= 2 and score > bestEnemyScore then
                            bestEnemyPos, bestEnemyScore = e.position, score
                        end
                    end
                end
            end
        end
        if bestEnemyPos then
            for _, t in ipairs(SMOKE_ENEMY_FRACS) do
                local raw = vector.create(
                    pos.x + (bestEnemyPos.x - pos.x) * t,
                    (pos.y + bestEnemyPos.y) * 0.5,
                    pos.z + (bestEnemyPos.z - pos.z) * t
                )
                local grounded = findOpenSkySpot(raw, teamId)
                if grounded then
                    return grounded, "screen enemy line"
                end
            end
        end
        -- Priority 2: screen between the advancing leader and the nearest hostile or contested flag.
        local bestFlag, bestD = nil, SMOKE_FLAG_MAX_RANGE
        for _, p in ipairs(Points.List()) do
            if Points.IsCapturable(p) and not Points.IsBase(p) and (not Points.Secured(p, teamId) or p.contested) then
                local d = flat(pos, p.position)
                if d > SMOKE_FLAG_MIN_RANGE and d < bestD then
                    bestFlag, bestD = p, d
                end
            end
        end
        if bestFlag then
            for _, t in ipairs(SMOKE_FLAG_FRACS) do
                local raw = vector.create(
                    pos.x + (bestFlag.position.x - pos.x) * t,
                    (pos.y + bestFlag.position.y) * 0.5,
                    pos.z + (bestFlag.position.z - pos.z) * t
                )
                local grounded = findOpenSkySpot(raw, teamId)
                if grounded then
                    return grounded, "screen toward " .. tostring(bestFlag.name)
                end
            end
        end
        -- Priority 3: lone enemy contact pinning the squad; avoid blind smoke far behind the frontline.
        local nearEnemy, nearD = nil, SMOKE_CONTACT_MAX_RANGE
        if alive then
            for i = 1, #alive do
                local e = alive[i]
                if e.team == enemyTeam and e.position then
                    local d = flat(pos, e.position)
                    if d >= SMOKE_MIN_RANGE and d < nearD then
                        nearEnemy, nearD = e.position, d
                    end
                end
            end
        end
        if nearEnemy then
            local raw = vector.create(
                pos.x + (nearEnemy.x - pos.x) * SMOKE_CONTACT_FRAC,
                (pos.y + nearEnemy.y) * 0.5,
                pos.z + (nearEnemy.z - pos.z) * SMOKE_CONTACT_FRAC
            )
            local grounded = findOpenSkySpot(raw, teamId)
            if grounded then
                return grounded, "screen enemy contact"
            end
        end
        return nil, "no frontline smoke target"
    elseif role == "supplydrop" then
        -- Drop supply crates behind or beside the advancing squad on reachable dry open-sky ground.
        local bestSpot, bestLabel, bestScore = nil, nil, -1e9
        local rx, rz = fz, -fx
        for _, off in ipairs(SUPPLY_OFFSETS) do
            local raw = vector.create(
                pos.x + fx * off[1] + rx * off[2],
                pos.y,
                pos.z + fz * off[1] + rz * off[2]
            )
            local cand = snapGround(raw)
            if isDryOpenGround(cand, teamId) and math.abs(cand.y - pos.y) <= SUPPLY_MAX_DY
                and flat(cand, pos) <= SUPPLY_MAX_DIST and hasWalkLine(pos, cand) then
                local enemiesRightHere = countNear(cand, alive, enemyTeam, SUPPLY_ENEMY_CLEAR)
                if enemiesRightHere == 0 then
                    local enemiesMid = countNear(cand, alive, enemyTeam, SUPPLY_ENEMY_NEAR)
                    local matesNear = countNear(cand, alive, teamId, SUPPLY_MATE_RADIUS)
                    local score = matesNear * 12.0 - enemiesMid * 30.0
                        - (off[1] > 0 and 15.0 or 0.0) - flat(cand, pos) * 0.4
                    if score > bestScore then
                        bestSpot = cand
                        bestLabel = string.format("behind squad (%d mates, %d nearby)", matesNear, enemiesMid)
                        bestScore = score
                    end
                end
            end
        end
        if bestSpot then
            return bestSpot, bestLabel
        end
        -- Fallback: held friendly flag outdoors with no enemies nearby.
        for _, p in ipairs(Points.List()) do
            if Points.IsCapturable(p) and Points.Secured(p, teamId) and inCombatArea(p.position, teamId) then
                local cand = findOpenSkySpot(p.position, teamId)
                if cand and countNear(cand, alive, enemyTeam, SUPPLY_FLAG_ENEMY_CLEAR) == 0 then
                    return cand, "safe held flag " .. tostring(p.name)
                end
            end
        end
        return nil, "no safe clear-sky supply spot"
    elseif role == "vehicle_light" or role == "vehicle_heavy" then
        -- Reinforcement vehicles deploy from base/deploy screen; pass an open dry outdoor friendly ground point.
        for _, p in ipairs(Points.List()) do
            if Points.IsCapturable(p) and Points.Secured(p, teamId) and inCombatArea(p.position, teamId) then
                local cand = findOpenSkySpot(p.position, teamId)
                if cand then
                    return cand, "held flag " .. tostring(p.name)
                end
            end
        end
        for _, ang in ipairs(VEHICLE_NEAR_ANGLES) do
            local c, s = math.cos(ang), math.sin(ang)
            local dx, dz = fx * c - fz * s, fx * s + fz * c
            local cand = findOpenSkySpot(
                vector.create(pos.x + dx * VEHICLE_NEAR_OFFSET, pos.y, pos.z + dz * VEHICLE_NEAR_OFFSET),
                teamId
            )
            if cand then
                return cand, "near leader (clear sky)"
            end
        end
        local selfCand = findOpenSkySpot(pos, teamId)
        if selfCand then
            return selfCand, "leader position"
        end
        return nil, "no vehicle target"
    end
    return nil, "unknown role"
end

-- A squad with a real player in it is the human's to spend, even before the lead passes to them.
local function squadHasHuman(teamId, squadId)
    for _, mate in ipairs(PlayerManager:GetPlayersBySquad(teamId, squadId)) do
        if mate.onlineId ~= 0 then
            return true
        end
    end
    return false
end

-- Executes a reinforcement call for `botLeader` and records stats, logs, and optional debug notice.
local function executeCall(botLeader, role, item, target, reasonLabel, byRole)
    local teamId, squadId = botLeader.teamId, botLeader.squadId
    local ptsBefore = SquadManager:GetRequisitionPoints(teamId, squadId) or 0
    local ok, why = SquadManager:CallReinforcement(botLeader, item.id, target)
    local ptsAfter = SquadManager:GetRequisitionPoints(teamId, squadId) or 0
    local key = squadKey(teamId, squadId)
    if ok then
        Stats.Add("reinforcementsCalled")
        Stats.Add("reinforcements_" .. role)
        squadNextTry[key] = Clock.now + SQUAD_COOLDOWN
        local nextRole = ROLE_CYCLE[role]
        if nextRole and byRole then
            local seen = { [role] = true }
            while nextRole and not isEnabledItem(byRole[nextRole]) and not seen[nextRole] do
                seen[nextRole] = true
                nextRole = ROLE_CYCLE[nextRole]
            end
            if nextRole and not isEnabledItem(byRole[nextRole]) then
                nextRole = nil
            end
        end
        squadGoals[key] = nextRole
        local line = string.format(
            "T%d S%d (%s) called %s (id=%d, cost=%d, pts %d->%d) at [%.0f, %.0f, %.0f] (%s) -> %s",
            teamId, squadId, tostring(botLeader.name), role, item.id, item.cost or 0, ptsBefore, ptsAfter,
            target.x, target.y, target.z, reasonLabel or "?", tostring(why)
        )
        Log.Limited("reinforcement call", "reinforcement: " .. line)
        notifyHumans(line)
    else
        Stats.Add("reinforcementsRefused")
        Stats.Add("reinforcementsRefused_" .. tostring(why))
        squadNextTry[key] = Clock.now + FAIL_COOLDOWN
        Log.Limited("reinforcement fail", string.format(
            "T%d S%d (%s) %s (id=%d, cost=%d, pts=%d) refused: %s",
            teamId, squadId, tostring(botLeader.name), role, item.id, item.cost or 0, ptsBefore, tostring(why)
        ))
    end
    return ok, why
end

-- Periodic server tick: spreads bot squad leader evaluations across CHECK_PERIOD to avoid raycast spikes.
function Reinforcements.Update(bots, deltaTime, alive)
    if not SquadManager then
        return
    end
    statusLogTimer -= deltaTime
    timer -= deltaTime
    if timer > 0 then
        return
    end

    local leaders = {}
    for _, bot in ipairs(bots) do
        local player = bot and bot.player
        if player and player.isValid and player.onlineId == 0 and player.isSquadLeader
            and isValidTeam(player.teamId)
            and player.squadId and player.squadId >= 1 and player.squadId <= MAX_SQUAD_ID
            and not squadHasHuman(player.teamId, player.squadId) then
            table.insert(leaders, player)
        end
    end
    local nLeaders = #leaders
    if nLeaders == 0 then
        timer = CHECK_PERIOD
        return
    end
    local batchSize = math.max(1, math.ceil(nLeaders * STEP_PERIOD / CHECK_PERIOD))
    timer = math.min(CHECK_PERIOD, math.max(STEP_PERIOD, CHECK_PERIOD * batchSize / nLeaders))

    local function finishSweep()
        lastCatalogSeen = sweepCatalogSeen
        lastTopPts = sweepTopPts
        lastTopInfo = sweepTopInfo
        sweepCatalogSeen = 0
        sweepTopPts = -1
        sweepTopInfo = "none"
    end

    local evaluated = 0
    while evaluated < batchSize and evaluated < nLeaders do
        if leaderCursor > nLeaders then
            if sweepTopPts >= 0 or sweepCatalogSeen > 0 then
                finishSweep()
            end
            leaderCursor = 1
        end
        local player = leaders[leaderCursor]
        leaderCursor += 1
        evaluated += 1

        local teamId, squadId = player.teamId, player.squadId
        local key = squadKey(teamId, squadId)
        local pts = SquadManager:GetRequisitionPoints(teamId, squadId)
        local items = SquadManager:GetReinforcements(teamId, squadId)
        if items and #items > 0 then
            sweepCatalogSeen += 1
            logCatalogOnce(teamId, items)
        end
        if pts and pts > sweepTopPts then
            sweepTopPts = pts
            sweepTopInfo = string.format(
                "T%d S%d %s=%d pts (goal=%s, items=%d)",
                teamId, squadId, tostring(player.name), pts,
                tostring(squadGoals[key] or "-"),
                items and #items or 0
            )
        end
        local soldier = player.soldier
        if soldier and soldier.isAlive and items and #items > 0 then
            if Clock.now >= (squadNextTry[key] or 0) then
                local byRole = classifyItems(items)
                local goal = squadGoals[key]
                if not goal or not isEnabledItem(byRole[goal]) then
                    goal = pickInitialGoal(squadId, byRole)
                    squadGoals[key] = goal
                end
                -- Promote a smoke squad to sector artillery once it has saved most of artillery's cost,
                -- leaving supply-drop squads unaffected so early ammo crates remain frequent.
                if goal == "smoke" and byRole.artillery and byRole.artillery.state ~= STATE_DISABLED
                    and (pts or 0) >= math.floor((byRole.artillery.cost or ARTILLERY_DEFAULT_COST) * ARTILLERY_PROMOTE_FRAC) then
                    goal = "artillery"
                    squadGoals[key] = goal
                end
                local item = goal and byRole[goal]
                -- When the desired item is cooling or capped (not idle, i.e. not just saving for points), allow a
                -- comparable-cost fallback.
                if item and not item.ready and item.state ~= STATE_IDLE then
                    local minFbCost = (item.cost or 0) * FALLBACK_MIN_COST_FRAC
                    for _, fb in ipairs(FALLBACK_ROLES) do
                        local fbItem = byRole[fb]
                        if fbItem and fbItem.ready and (fbItem.cost or 0) >= minFbCost then
                            goal, item = fb, fbItem
                            break
                        end
                    end
                end
                if item and item.ready then
                    local tf = soldier.worldTransform
                    if tf and tf.trans and tf.forward then
                        local target, whyTarget = pickTarget(goal, player, tf, alive)
                        if target then
                            executeCall(player, goal, item, target, whyTarget, byRole)
                        else
                            -- (No target: back off instead of repeating the sky search every sweep.)
                            squadNextTry[key] = Clock.now + FAIL_COOLDOWN
                        end
                    end
                end
            end
        end
        if leaderCursor > nLeaders then
            finishSweep()
            leaderCursor = 1
        end
    end
    if statusLogTimer <= 0 then
        statusLogTimer = STATUS_LOG_PERIOD
        local reportCatalog = lastTopPts >= 0 and lastCatalogSeen or sweepCatalogSeen
        local reportTop = lastTopPts >= 0 and lastTopInfo or sweepTopInfo
        Log.Limited("reinforcement status", string.format(
            "squad reinforcements status: SquadManager=active, botLeaders=%d, withCatalog=%d, top=%s",
            nLeaders, reportCatalog, reportTop
        ))
    end
end

-- Chat inspection and manual test helper (`!bots callin`, `!bots callin <role>`, `!bots callin self <role>`).
-- Automatic calls and default `!bots callin <role>` target bot-led squads; `self <role>` calls on the
-- requesting human squad leader's own squad for live verification.
function Reinforcements.Command(requester, args)
    if not SquadManager then
        return "SquadManager API is not available in this TONGA build."
    end
    local w1, w2 = (args or ""):match("^%s*(%S*)%s*(%S*)")
    w1, w2 = (w1 or ""):lower(), (w2 or ""):lower()
    local useSelf = (w1 == "self")
    local wantRole = useSelf and w2 or w1
    if wantRole == "v1" or wantRole == "jb2" then
        wantRole = "rocket"
    elseif wantRole == "supply" or wantRole == "crate" then
        wantRole = "supplydrop"
    elseif wantRole == "arty" then
        wantRole = "artillery"
    elseif wantRole == "tank" or wantRole == "heavy" then
        wantRole = "vehicle_heavy"
    elseif wantRole == "car" or wantRole == "light" then
        wantRole = "vehicle_light"
    end

    local reqTeam = requester and requester.teamId or nil
    local players = PlayerManager and PlayerManager.GetPlayers and PlayerManager:GetPlayers() or {}
    if wantRole == "" or wantRole == "status" then
        local lines = {}
        for _, p in ipairs(players) do
            if p and p.isValid and p.isSquadLeader
                and p.squadId and p.squadId >= 1 and p.squadId <= MAX_SQUAD_ID
                and (not reqTeam or p.teamId == reqTeam) then
                local pts = SquadManager:GetRequisitionPoints(p.teamId, p.squadId)
                local items = SquadManager:GetReinforcements(p.teamId, p.squadId) or {}
                local readyList = {}
                local byRole = classifyItems(items)
                for r, it in pairs(byRole) do
                    if it.ready then
                        table.insert(readyList, r .. "(" .. tostring(it.cost) .. ")")
                    end
                end
                table.sort(readyList)
                local key = squadKey(p.teamId, p.squadId)
                local tag = (p.onlineId == 0) and "" or "[HUMAN]"
                table.insert(lines, {
                    pts = pts or -1,
                    text = string.format(
                        "T%d S%d %s%s: %s pts (items=%d, goal=%s, ready=%s)",
                        p.teamId, p.squadId, tag, tostring(p.name), tostring(pts), #items,
                        tostring(squadGoals[key] or "-"), #readyList > 0 and table.concat(readyList, ",") or "none"
                    ),
                })
            end
        end
        table.sort(lines, byPtsDesc)
        if #lines == 0 then
            return "no squad leaders found (SquadManager=active)."
        end
        local out = {}
        for i = 1, math.min(MAX_STATUS_LINES, #lines) do
            table.insert(out, lines[i].text)
        end
        return table.concat(out, " | ")
    end

    -- Place manual calls ahead of the requester so the drop or strike is immediately visible.
    local reqSol = requester and requester.soldier
    local reqTf = reqSol and reqSol.isAlive and reqSol.worldTransform or nil
    local manualTarget = nil
    if reqTf and reqTf.trans and reqTf.forward then
        local fl = math.sqrt(reqTf.forward.x ^ 2 + reqTf.forward.z ^ 2)
        local fx = fl > 1e-3 and (reqTf.forward.x / fl) or 0.0
        local fz = fl > 1e-3 and (reqTf.forward.z / fl) or 1.0
        local dist = (wantRole == "rocket" or wantRole == "artillery") and MANUAL_STRIKE_DIST or MANUAL_NEAR_DIST
        manualTarget = snapGround(vector.create(reqTf.trans.x + fx * dist, reqTf.trans.y, reqTf.trans.z + fz * dist))
    end

    local candidates = useSelf and { requester } or players
    for _, p in ipairs(candidates) do
        local elig = p and p.isValid and p.isSquadLeader
            and isValidTeam(p.teamId)
            and p.squadId and p.squadId >= 1 and p.squadId <= MAX_SQUAD_ID
            and (not reqTeam or p.teamId == reqTeam)
            and (useSelf or p.onlineId == 0) and p.soldier and p.soldier.isAlive
        if elig then
            local items = SquadManager:GetReinforcements(p.teamId, p.squadId) or {}
            local byRole = classifyItems(items)
            local roleToCall = wantRole
            local item = byRole[wantRole]
            if not item and wantRole == "vehicle" then
                if byRole.vehicle_heavy and byRole.vehicle_heavy.ready then
                    roleToCall, item = "vehicle_heavy", byRole.vehicle_heavy
                elseif byRole.vehicle_light and byRole.vehicle_light.ready then
                    roleToCall, item = "vehicle_light", byRole.vehicle_light
                elseif useSelf then
                    if isEnabledItem(byRole.vehicle_heavy) then
                        roleToCall, item = "vehicle_heavy", byRole.vehicle_heavy
                    elseif isEnabledItem(byRole.vehicle_light) then
                        roleToCall, item = "vehicle_light", byRole.vehicle_light
                    end
                end
            end
            if item and (item.ready or useSelf) then
                local target = manualTarget
                local whyTarget = useSelf and "manual !bots callin self" or "manual !bots callin"
                if not target then
                    -- Requester is dead or unspawned: fall back to tactical targeting instead of the bot's own feet.
                    local tf = p.soldier.worldTransform
                    if tf and tf.trans and tf.forward then
                        local aliveList = Perception and Perception.Alive and Perception.Alive() or {}
                        target, whyTarget = pickTarget(roleToCall, p, tf, aliveList)
                    end
                end
                if not target then
                    return "no valid target found for '" .. roleToCall .. "' while dead/unspawned."
                end
                local ok, why = executeCall(p, roleToCall, item, target, whyTarget, byRole)
                return string.format(
                    "%s T%d S%d (%s) at [%.0f, %.0f, %.0f] -> %s (%s)",
                    roleToCall, p.teamId, p.squadId, tostring(p.name), target.x, target.y, target.z,
                    ok and "OK" or "FAILED", tostring(why)
                )
            end
        end
    end
    return "no eligible squad has '" .. wantRole .. "' ready (use '!bots callin' to see squad points)."
end

return Reinforcements
