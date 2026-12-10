-- Objective play: what a bot does with nobody to fight - the mode's objectives (flags, MCOMs, sectors, towers ...).
-- Per tick: BeginTick once, then per bot Think before combat (returns where it heads), Commit when an enemy is in
-- view (keep at the objective anyway), and Move when combat leaves the bot to its order.

local Stats = require('../Stats')
local Log = require('../Log')
local Perception = require('../Combat/Perception')
local Vehicles = require('../Vehicles')
local Navigator = require('../Movement/Navigator')
local Steering = require('../Movement/Steering')
local BadGoals = require('../Movement/BadGoals')
local GameMode = require('GameMode')
local Points = require('Points')
local Mcoms = require('Mcoms')
local Director = require('Director')
local Conquest = require('Conquest')
local Rush = require('Rush')
local Airborne = require('Airborne')
local Outpost = require('Outpost')
local Fortify = require('Fortify')
local FinalStand = require('FinalStand')
local SquadLead = require('SquadLead')
local Sectors = require('Sectors')
local Reinforcements = require('Reinforcements')

local Objectives = {}

-- This tick's counts: assigned[team][flagKey] bots going for a flag, insideByTeam[flagKey][team] of them inside it.
local tick = { assigned = {}, insideByTeam = {} }

function Objectives.OnLevelLoaded()
    Points.Reset()
    Mcoms.Reset()
    Conquest.Reset()
    Rush.Reset()
    Airborne.Reset()
    Outpost.Reset()
    Fortify.Reset()
    FinalStand.Reset()
    Reinforcements.Reset()
end

-- Frontlines' end phase plays as Rush: the team that may arm the objectives attacks them (Mcoms.ArmingTeam).
local function rushLike()
    return GameMode.IsRushLike()
end

-- The flag modes (Conquest, the sector modes): their stations round held flags are built (Fortify.lua).
local function flagMode()
    return not GameMode.HasPlantObjectives() and not GameMode.IsOutpost() and not GameMode.IsAirborne()
end

-- Per-life objective state (bot.objective). previous: the last life's, for what is drawn once per bot.
function Objectives.NewState(previous)
    -- The objective state belongs to the bot, not the life: flag, role and Rush state carry over death.
    if previous then
        return previous
    end
    return {
        flag = Conquest.NewState(),
        rush = Rush.NewState(),
        point = nil,            -- the flag chosen this tick (Points entry) or nil
        roleAssigned = false,
        defenderRole = false,   -- garrison role (a fifth of the bots; the director's guards once it runs)
        directorKey = nil, directorRole = 0, directorBest = math.huge, directorProgressAt = 0.0, directorArrivedAt = nil,
        retreating = false, retreatTimer = 0.0, retreatPickTimer = 0.0, retreatTo = nil,
        rushCommitting = false,
        sweepPhase = nil,
        why = "starting",       -- why it goes where it goes, for !bots objectives
        activity = "",          -- what it is doing there
    }
end

-- Once per simulation tick, before the bots think. alive: this tick's soldier snapshot (cheaper than asking the game).
function Objectives.BeginTick(bots, deltaTime, alive)
    Points.Update(deltaTime)
    -- Frontlines: its objectives are read all round; the end phase is on while a team may arm one.
    if GameMode.IsFrontlines() then
        Mcoms.Update(deltaTime)
        local arming = Mcoms.ArmingTeam()
        if (arming ~= 0) ~= GameMode.HasPlantObjectives() then
            Stats.Add(arming ~= 0 and "frontlinesPlantPhases" or "frontlinesPlantPhaseEnds")
            Log.Info(arming ~= 0 and string.format("frontlines: the plant phase - team %d may arm the objectives", arming)
                or "frontlines: the plant phase is over")
        end
        GameMode.SetFrontlinesPlantPhase(arming ~= 0)
    end
    local plantMode = GameMode.HasPlantObjectives()
    if plantMode and not GameMode.IsFrontlines() then -- (Frontlines read them above)
        Mcoms.Update(deltaTime)
    end
    if GameMode.IsAirborne() then
        Airborne.Update(deltaTime, alive)
    elseif GameMode.IsOutpost() then
        Outpost.Update(deltaTime, alive)
    elseif GameMode.IsFinalStand() then
        FinalStand.Update(deltaTime)
    elseif flagMode() then
        local botsById = {}
        for _, bot in ipairs(bots) do
            botsById[bot.player.id] = bot
        end
        Fortify.Update(deltaTime, alive, botsById)
    end
    local assigned, insideByTeam = { {}, {} }, {}
    for _, bot in ipairs(bots) do
        local o = bot.objective
        local team = bot.player.teamId
        local key = o and o.flag.key
        -- (Crews count too, or a driver's own flag would count -1.)
        if key and assigned[team] and (Perception.Find(alive, bot.player.id) or Vehicles.CrewPosition(bot)) then
            assigned[team][key] = (assigned[team][key] or 0) + 1
            local p = Points.Get(key)
            if p and Points.IsInside(p, bot.player) then
                insideByTeam[key] = insideByTeam[key] or { 0, 0 }
                insideByTeam[key][team] += 1
            end
        end
    end
    tick.assigned, tick.insideByTeam = assigned, insideByTeam
    if not plantMode then -- (the flag director: Conquest and the sector modes)
        Director.Update(bots, deltaTime, alive)
    end
    Reinforcements.Update(bots, deltaTime, alive)
end

-- Before combat: the retreat check and the flag choice. Returns where the bot heads (Targeting hears gunfire toward it
-- further), or nil.
function Objectives.Think(bot, transform, deltaTime)
    local o = bot.objective
    Sectors.NoteRetreat(bot, deltaTime)
    -- Airborne: its guns and bombs only (its A-D capture points are the guns' markers, not flags to take).
    if GameMode.IsAirborne() then
        o.point = nil
        return Airborne.Hint(bot, transform)
    end
    -- Outpost: its towers only (its A-D capture points are the towers' markers, built - not taken by standing on them).
    if GameMode.IsOutpost() then
        o.point = nil
        return Outpost.Hint(bot)
    end
    if GameMode.IsRush() or rushLike() then
        local hint = Rush.Hint(bot, transform, deltaTime)
        if hint then
            return hint
        end
    end
    -- In a human-led squad: the leader's flag, else with the leader (SquadLead; not in the plant modes or Final Stand).
    local leaderGoal = nil
    if not GameMode.HasPlantObjectives() and not GameMode.IsFinalStand() then
        leaderGoal = SquadLead.Think(bot)
    else
        o.escort = nil
    end
    o.point = Conquest.Choose(bot, transform.trans, deltaTime, tick)
    if o.escort then
        return leaderGoal
    end
    local station = flagMode() and Fortify.Hint(bot)
    if station then
        return station
    end
    return o.point and Conquest.Hint(bot, o.point) or nil
end

-- Combat owns the bot this tick. True when the objective takes it over anyway (keep arming / defusing, building),
-- then the fight's trigger, sights and stance are let go. A defender with its objective armed within 120 m defuses first.
function Objectives.Commit(bot, transform, deltaTime, alive)
    local combat = bot.combat
    -- Outpost: a bot at its tower job (building, or holding a plant / defuse / upgrade) keeps at it with an enemy in view.
    if GameMode.IsOutpost() then
        local enemy = combat.targetVisible and Perception.Find(alive, combat.targetId) or nil
        if not Outpost.Commit(bot, transform, enemy) then
            return false
        end
        local move, action = bot.move, bot.action
        move.forward, move.strafe, move.sprint, move.prone = 0, 0, false, false
        action.fire, action.zoom, action.reload = false, false, false
        bot.wantCrouch = false
        local taken = Outpost.Move(bot, transform, deltaTime, alive)
        if taken then
            Stats.Add("outpostCommitTicks")
        end
        return taken
    end
    -- Flag modes: a bot building a station by a held flag keeps at it while the enemy in view is far (Fortify.Commit).
    if flagMode() then
        local enemy = combat.targetVisible and Perception.Find(alive, combat.targetId) or nil
        if not Fortify.Commit(bot, transform, enemy) then
            return false
        end
        local move, action = bot.move, bot.action
        move.forward, move.strafe, move.sprint, move.prone = 0, 0, false, false
        action.fire, action.zoom, action.reload = false, false, false
        bot.wantCrouch = false
        local taken = Fortify.Move(bot, transform, deltaTime)
        if taken then
            Stats.Add("fortifyCommitTicks")
        end
        return taken
    end
    if not GameMode.HasPlantObjectives() then
        return false
    end
    local enemy = combat.targetVisible and Perception.Find(alive, combat.targetId) or nil
    if GameMode.IsAirborne() then
        -- (As Rush below, with Airborne's rules for who goes in.)
        if enemy then
            if not Airborne.Commit(bot, transform, enemy, alive) then
                return false
            end
        elseif not Mcoms.NearestArmedOwn(bot.player.teamId, transform.trans, 120) then
            return false
        else
            combat.lastSeenTimer = 0
        end
        local move, action = bot.move, bot.action
        local forward, strafe, sprint, prone = move.forward, move.strafe, move.sprint, move.prone
        local fire, zoom, reload, crouch = action.fire, action.zoom, action.reload, bot.wantCrouch
        move.forward, move.strafe, move.sprint, move.prone = 0, 0, false, false
        action.fire, action.zoom, action.reload = false, false, false
        bot.wantCrouch = false
        local taken = Airborne.Move(bot, transform, deltaTime, alive)
        if taken then
            Stats.Add("airborneCommitTicks")
        else
            move.forward, move.strafe, move.sprint, move.prone = forward, strafe, sprint, prone
            action.fire, action.zoom, action.reload = fire, zoom, reload
            bot.wantCrouch = crouch
        end
        return taken
    end
    -- (A bot that yields the button still enters the MCOM task, as a guard.)
    if enemy then
        if not Rush.Commit(bot, transform, enemy, alive) then
            return false
        end
    elseif not Mcoms.NearestArmedOwn(bot.player.teamId, transform.trans, 120) then
        return false
    else
        combat.lastSeenTimer = 0 -- (an armed own objective within 120 m: nothing is watched)
    end
    -- Clear the fight's input for the MCOM task; put it back if the task doesn't take the bot.
    local move, action = bot.move, bot.action
    local forward, strafe, sprint, prone = move.forward, move.strafe, move.sprint, move.prone
    local fire, zoom, reload, crouch = action.fire, action.zoom, action.reload, bot.wantCrouch
    move.forward, move.strafe, move.sprint, move.prone = 0, 0, false, false
    action.fire, action.zoom, action.reload = false, false, false
    bot.wantCrouch = false
    local taken
    if enemy then
        taken = Rush.Update(bot, transform, deltaTime, alive)
        if taken then
            Stats.Add("mcomCommitTicks")
        end
    else
        taken = Rush.DefuseFirst(bot, transform, deltaTime, alive)
    end
    if not taken then
        move.forward, move.strafe, move.sprint, move.prone = forward, strafe, sprint, prone
        action.fire, action.zoom, action.reload = fire, zoom, reload
        bot.wantCrouch = crouch
    end
    return taken
end

-- Nothing to fight: the objective moves the bot this tick. False when there is no objective (the caller hunts / roams).
function Objectives.Move(bot, transform, deltaTime, alive)
    local o = bot.objective
    o.activity = ""
    if GameMode.IsAirborne() then
        if Airborne.Move(bot, transform, deltaTime, alive) then
            Stats.Add("objectiveTicks")
            return true
        end
        return false
    end
    if GameMode.IsOutpost() then
        if Outpost.Move(bot, transform, deltaTime, alive) then
            Stats.Add("objectiveTicks")
            return true
        end
        return false
    end
    if GameMode.IsRush() or rushLike() then
        if bot.objective.rushCommitting then
            bot.objective.rushCommitting = false
        end
        -- (The armed own objective - Rush.DefuseFirst - has already had its turn this tick: Objectives.Commit.)
        if Rush.Update(bot, transform, deltaTime, alive) then
            return true
        end
    elseif GameMode.HasSectors() and Sectors.UpdateRetreat(bot, transform, deltaTime) then
        return true
    end
    if SquadLead.Move(bot, transform, deltaTime, Navigator, Steering) then
        Stats.Add("objectiveTicks")
        return true
    end
    if GameMode.IsFinalStand() and FinalStand.Move(bot, transform, deltaTime, Navigator) then
        Stats.Add("objectiveTicks")
        return true
    end
    if flagMode() and Fortify.Move(bot, transform, deltaTime) then
        Stats.Add("objectiveTicks")
        return true
    end
    if o.point then
        Conquest.Move(bot, transform, o.point, deltaTime, tick)
        Stats.Add("objectiveTicks")
        return true
    end
    return false
end

-- No objective: hunt the nearest enemy on a navmesh path. True when there was one.
function Objectives.Hunt(bot, transform, deltaTime, alive)
    local enemy = Perception.Find(alive, bot.combat.targetId)
    if not enemy then
        return false
    end
    bot.objective.why = "no objective - hunting the nearest enemy"
    bot.objective.activity = string.format("hunting %s", tostring(enemy.player.name))
    -- (Not up onto a roof its paths just said it can't reach: it holds where it is.)
    if BadGoals.TargetUnreachable(bot, enemy.position) then
        bot.objective.activity = string.format("holding - %s stands where no path reaches", tostring(enemy.player.name))
        return true
    end
    Stats.Add("huntTicks")
    Navigator.NavigateTo(bot, transform, enemy.position, deltaTime, true, true)
    return true
end

-- One line on what the bot goes for and why, for !bots objectives.
function Objectives.Describe(bot)
    local o = bot.objective
    if not o then
        return "no objective state"
    end
    local parts = { o.why }
    if o.activity ~= "" then
        table.insert(parts, o.activity)
    end
    if o.directorKey then
        local p = Points.Get(o.directorKey)
        table.insert(parts, string.format("director: %s %s", o.directorRole == 1 and "attack" or o.directorRole == 2 and "guard" or "patrol",
            p and p.name or "?"))
    end
    if o.retreating then
        table.insert(parts, "ON the retreat list")
    end
    return table.concat(parts, "; ")
end

-- A summary of the mode's objectives, for !bots objectives.
function Objectives.Summary()
    local lines = { string.format("mode %s (%s), %d capture point(s), sectors fallen %d, defending team %d", GameMode.Current(),
        tostring(Game:GetGameMode()), #Points.List(), Points.SectorFalls(), Points.DefenderTeam()) }
    for _, p in ipairs(Points.List()) do
        local state = {}
        if Points.IsBase(p) then
            table.insert(state, "HQ")
        end
        if Points.IsCapturable(p) then
            table.insert(state, "capturable")
        elseif Points.IsStaging(p) then
            table.insert(state, "next sector")
        end
        if p.contested then
            table.insert(state, "contested")
        end
        table.insert(lines, string.format("  %s: owner %d%s, %d inside%s", p.name, p.team, p.controlled and " (held)" or "",
            p.insideCount, #state > 0 and (", " .. table.concat(state, ", ")) or ""))
    end
    if GameMode.HasPlantObjectives() then
        for _, m in ipairs(Mcoms.List()) do
            table.insert(lines, string.format("  %s %s at [%.0f, %.0f]: team 1 %s, team 2 %s%s", GameMode.ObjectiveName(), m.kind == 1 and "arm" or "defuse",
                m.position.x, m.position.z, m.usable[1] and "can" or "can't", m.usable[2] and "can" or "can't", m.destroyed and ", destroyed" or ""))
        end
    end
    return lines
end

return Objectives
