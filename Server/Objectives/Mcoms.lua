-- The plant / defuse objectives (Rush MCOMs, Airborne guns), read 4x a second from the game's interaction entities.
-- Each objective is two interactions on one spot: the attackers' arming one (ID_M_PLANT_EXPLOSIVES) and the defenders'
-- defusing one (ID_GAMEMODE_DEFEND_THE_OBJECTIVE). There is no armed flag: armed = the defusing one is enabled.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local GameMode = require('GameMode')

local Mcoms = {}

local PLANT_HINT = "ID_M_PLANT_EXPLOSIVES"
local DEFUSE_HINT = "ID_GAMEMODE_DEFEND_THE_OBJECTIVE"
-- Not every tick: a per-tick scan cost about half the bots' tick time.
local REFRESH = 0.25
local FRONTLINES_HOLD = 5.0 -- (GameRemixerDatabase Frontlines_ObjectiveArmTime / _ObjectiveDefuseTime)

local list = {}
local refreshTimer = 0.0
local lastState = {} -- entity uniqueId -> state string, for the change log
local dataCache = {} -- entity uniqueId -> { kind, holdTime } (data never changes)
-- Arming interaction state: "off" (not yet active), "active" (can be armed), "armed", "destroyed". Changes are logged.
local objectiveState = {} -- arming interaction uniqueId -> { state, since }
local destroyedCount = 0

function Mcoms.Reset()
    list, lastState, dataCache, objectiveState = {}, {}, {}, {}
    refreshTimer = 0.0
    destroyedCount = 0
end

-- Armed = its defusing partner (same spot) is open to the defenders. Not "attackers can't arm it": in Airborne only
-- the bomb carrier can arm, so that test reads every gun as armed.
local function objectiveStateOf(m, defenderTeam, defuseAt)
    if m.destroyed then
        return "destroyed"
    elseif not m.enabled then
        return "off"
    end
    local partner = defuseAt[m]
    local def = defenderTeam ~= 0 and defenderTeam or (m.ownerTeam == 1 and 2 or m.ownerTeam == 2 and 1 or 0)
    return partner ~= nil and def ~= 0 and partner.usable[def] == true and "armed" or "active"
end

-- After a refresh: the arming interactions' transitions - armed, defused (armed -> active), destroyed, and a sector falling
-- (both of a sector's objectives destroyed: the next ones turn active).
local function noteObjectiveChanges(mcoms)
    local attackerTeam = 0
    for _, m in ipairs(mcoms) do
        if m.kind == 1 and attackerTeam == 0 then
            attackerTeam = m.ownerTeam
        end
    end
    -- (Frontlines: both teams own arming interactions - the one that may arm now is attacking. Keep updating states
    -- even when attackerTeam == 0 so the last destroyed MCOM records mcomDestroyed and deactivated ones turn "off".)
    local frontlines = GameMode.IsFrontlines()
    if frontlines then
        attackerTeam = 0
        for _, m in ipairs(mcoms) do
            if m.kind == 1 and m.enabled and not m.destroyed and attackerTeam == 0 then
                attackerTeam = m.ownerTeam
            end
        end
    end
    if not frontlines and attackerTeam ~= 1 and attackerTeam ~= 2 then
        return
    end
    local defenderTeam = attackerTeam == 1 and 2 or attackerTeam == 2 and 1 or 0
    -- Each arming interaction's defusing partner: the defusing one on the same spot.
    local defuseAt = {}
    for _, m in ipairs(mcoms) do
        if m.kind == 1 then
            for _, other in ipairs(mcoms) do
                if other.kind == 2 and math.abs(other.position.x - m.position.x) < 1 and math.abs(other.position.z - m.position.z) < 1 then
                    defuseAt[m] = other
                end
            end
        end
    end
    local name = GameMode.ObjectiveName()
    local newlyActive = 0
    for _, m in ipairs(mcoms) do
        if m.kind == 1 then
            local state = objectiveStateOf(m, defenderTeam, defuseAt)
            local previous = objectiveState[m.key]
            if not previous then
                objectiveState[m.key] = { state = state, since = Clock.now }
            elseif previous.state ~= state then
                local held = Clock.now - previous.since
                local where = string.format("[%.0f, %.0f]", m.position.x, m.position.z)
                if state == "armed" then
                    Stats.Add("mcomArmed")
                    -- Log who can stop it (living defenders near it when armed) and the attackers holding it.
                    local near, nearest, holders = { 0, 0, 0 }, math.huge, 0
                    local att = attackerTeam ~= 0 and attackerTeam or m.ownerTeam
                    local def = defenderTeam ~= 0 and defenderTeam or (att == 1 and 2 or att == 2 and 1 or 0)
                    for _, s in ipairs(PlayerManager:GetSoldierSnapshot()) do
                        if not s.inVehicle and not s.manDown and s.position then
                            local d = math.sqrt((s.position.x - m.position.x) ^ 2 + (s.position.z - m.position.z) ^ 2)
                            if s.team == def then
                                nearest = math.min(nearest, d)
                                near[1] += d <= 10 and 1 or 0
                                near[2] += d <= 20 and 1 or 0
                                near[3] += d <= 40 and 1 or 0
                            elseif s.team == att and d <= 20 then
                                holders += 1
                            end
                        end
                    end
                    Stats.Add(near[2] > 0 and "mcomArmedDefendersNear" or "mcomArmedNoDefenderNear")
                    Log.Info(string.format("%s %s ARMED (was %s for %.0f s) - defenders within 10 / 20 / 40 m: %d / %d / %d, nearest %s; attackers within 20 m: %d",
                        name, where, previous.state, held, near[1], near[2], near[3],
                        nearest < math.huge and string.format("%.0f m", nearest) or "none", holders))
                elseif previous.state == "armed" and state == "active" then
                    Stats.Add("mcomDefused")
                    Log.Info(string.format("%s %s DEFUSED after %.1f s armed", name, where, held))
                elseif state == "destroyed" then
                    Stats.Add("mcomDestroyed")
                    destroyedCount += 1
                    Log.Info(string.format("%s %s DESTROYED after %.1f s %s (%d this level)", name, where, held, previous.state, destroyedCount))
                elseif previous.state == "off" and state == "active" then
                    newlyActive += 1
                else
                    Log.Info(string.format("%s %s %s -> %s after %.0f s", name, where, previous.state, state, held))
                end
                objectiveState[m.key] = { state = state, since = Clock.now }
            end
        end
    end
    if newlyActive > 0 and destroyedCount == 0 then
        Log.Info(string.format("objectives: %d objective(s) turned active (the round's first sector)", newlyActive))
    elseif newlyActive > 0 then
        Stats.Add("sectorsFallen")
        Log.Info(string.format("SECTOR FELL: %d new objective(s) active (%d destroyed so far)", newlyActive, destroyedCount))
    end
end

-- 1 arming, 2 defusing, 0 not a Rush objective interaction; and the data's hold time.
local function classify(entity)
    local data = entity.data
    if not data or not data:Is("GameInteractionEntityData") then
        return 0, 0
    end
    local gameData = GameInteractionEntityData(data)
    local hint = tostring(gameData.FriendlyTextSid or "")
    local hold = gameData.HoldToInteractTime
    if type(hold) ~= "number" or hold <= 0 or hold >= 30 then
        hold = 2.0
    end
    -- The data's UseWithinRadius (6.5 m on Rush objectives), not the entity's live useRadius (3.5).
    local radius = gameData.UseWithinRadius
    radius = (type(radius) == "number" and radius > 0.5 and radius < 30) and radius or 6.5
    -- Frontlines: the mode's own 5 s arm / defuse times replace the prefab's 2.5 s, which is too short to arm.
    if GameMode.IsFrontlines() and (hint == PLANT_HINT or hint == DEFUSE_HINT) then
        hold = FRONTLINES_HOLD
    end
    if hint == PLANT_HINT then
        return 1, hold, radius
    elseif hint == DEFUSE_HINT then
        return 2, hold, radius
    end
    return 0, hold, radius
end

local function refresh()
    local mcoms = {}
    local iterator = EntityManager:GetIterator("ServerInteractionEntity")
    local entity = iterator:Next()
    while entity do
        local interaction = InteractionEntity(entity)
        local transform = interaction and interaction.transform
        if transform then
            local position = transform.trans
            -- Keyed by entity, not place + team: the prefab's never-enabled interaction shares both with the real ones.
            local id = interaction.uniqueId
            local cached = dataCache[id]
            if not cached then
                local kind, hold, radius = classify(interaction)
                cached = { kind = kind, holdTime = hold, useRadius = radius }
                dataCache[id] = cached
            end
            local kind = cached.kind
            if kind ~= 0 then
                local enabled = interaction.isEnabled == true
                local m = {
                    key = id,
                    kind = kind,
                    position = position,
                    enabled = enabled,
                    usable = { enabled and interaction:IsEnabledForTeam(1), enabled and interaction:IsEnabledForTeam(2) },
                    ownerTeam = interaction.team or 0,
                    holdTime = cached.holdTime,
                    -- UseWithinRadius (6.5 m on every Rush objective); the game's real reach is tighter - Rush.lua closes in.
                    useRadius = cached.useRadius,
                    -- A destroyed objective's arming interaction is left with only the enemy bit set.
                    destroyed = kind == 1 and not enabled and not interaction.isEnabledForFriendly and interaction.isEnabledForEnemy == true,
                }
                -- Frontlines: enabled interactions read usable for both teams, but only the owner (TeamId) can use one.
                if GameMode.IsFrontlines() and (m.ownerTeam == 1 or m.ownerTeam == 2) then
                    m.usable[3 - m.ownerTeam] = false
                end
                table.insert(mcoms, m)
                local state = string.format("%s team1 %s team2 %s%s", enabled and "enabled" or "off", m.usable[1] and "CAN" or "can't",
                    m.usable[2] and "CAN" or "can't", m.destroyed and " DESTROYED" or "")
                if lastState[m.key] ~= state then
                    Stats.Add("mcomChanges")
                    Log.Limited("mcom change", string.format("objectives: %s interaction at [%.1f, %.1f, %.1f] (owner team %d, hold %.1f s, use within %.1f m): %s%s",
                        kind == 1 and "ARM" or "DEFUSE", position.x, position.y, position.z, m.ownerTeam, m.holdTime, m.useRadius, state,
                        lastState[m.key] == nil and " (first seen)" or ""))
                    lastState[m.key] = state
                end
            end
        end
        entity = iterator:Next()
    end
    list = mcoms
    noteObjectiveChanges(mcoms)
end

-- Once per simulation tick (Rush only).
function Mcoms.Update(deltaTime)
    refreshTimer -= deltaTime
    if refreshTimer > 0 then
        return
    end
    refreshTimer = REFRESH
    refresh()
end

function Mcoms.List()
    return list
end

-- How many objectives were destroyed this level (the round's phase: 0 = MCOM A and B both up, 1 = one down, ...).
function Mcoms.DestroyedCount()
    return destroyedCount
end

-- The team that may use an arming interaction now (Frontlines' end phase: either team can be the one that got there), or 0.
-- By owner, not usability: an armed one's arming interaction reads usable for the other team.
function Mcoms.ArmingTeam()
    for _, m in ipairs(list) do
        if m.kind == 1 and m.enabled and not m.destroyed and (m.ownerTeam == 1 or m.ownerTeam == 2) then
            return m.ownerTeam
        end
    end
    return 0
end

-- The attacking and defending teams, from the interactions' own TeamId: the arming ones are the attackers'.
function Mcoms.Teams()
    -- (Frontlines: the team that may arm now attacks - both teams own objectives A-C, so the first one's owner says nothing.)
    if GameMode.IsFrontlines() then
        local arming = Mcoms.ArmingTeam()
        if arming ~= 0 then
            return arming, 3 - arming
        end
    end
    local attacker, defender = 0, 0
    for _, m in ipairs(list) do
        if m.kind == 1 and attacker == 0 then
            attacker = m.ownerTeam
        end
        if m.kind == 2 and defender == 0 then
            defender = m.ownerTeam
        end
    end
    if attacker ~= 1 and attacker ~= 2 then
        attacker = defender == 1 and 2 or 1
    end
    return attacker, attacker == 1 and 2 or 1
end

-- Armed = the defenders may use its defusing interaction.
function Mcoms.IsArmed(m, defenderTeam)
    return m.kind == 2 and m.usable[defenderTeam] == true
end

-- The armed objective of `team`'s (its own defusing interaction usable) nearest `position` within `range`, or nil.
function Mcoms.NearestArmedOwn(team, position, range)
    local best = nil
    for _, m in ipairs(list) do
        local d = math.sqrt((m.position.x - position.x) ^ 2 + (m.position.z - position.z) ^ 2)
        if m.kind == 2 and m.ownerTeam == team and m.usable[team] and d < range then
            range = d
            best = m
        end
    end
    return best
end

return Mcoms
