-- The bot list: creates and removes bots (PlayerManager:CreatePlayer / DeletePlayer), respawns dead ones and runs
-- every living bot's brain each server tick.

local Config = require('../Shared/Config')
local Clock = require('Clock')
local Log = require('Log')
local Stats = require('Stats')
local Bot = require('Bot')
local BotSpawner = require('BotSpawner')
local BotNames = require('BotNames')
local TankDeploys = require('TankDeploys')
local Perception = require('Combat/Perception')
local ShotTracer = require('Combat/ShotTracer')
local Objectives = require('Objectives')
local Revive = require('Revive')
local Perf = require('Perf')
local Governor = require('Governor')
local Heat = require('Heat')
local NavMapExport = require('NavMapExport')
local GameMode = require('Objectives/GameMode')
local Combat = require('Combat/Combat')
local Mcoms = require('Objectives/Mcoms')
local Driving = require('Movement/Driving')
local Navigator = require('Movement/Navigator')
local LocalNav = require('Movement/LocalNav')

local AIRBORNE_DEFENDER_GIVE_UP = 25.0 -- seconds a downed Airborne defender waits for a revive (Config.GiveUpSeconds 15 elsewhere)

-- Seconds between bots' first spawns. Final Stand takes deploys only for a few seconds of pre-round, so all go in ~2 s.
local function loginStagger()
    return GameMode.IsFinalStand() and 0.03 or 0.2
end

local BotManager = {}

local bots = {}
local summaryTimer = 0.0
-- One spawn attempt per 30 Hz step: every second tick at 60 Hz (scaled by the brain's stride). The rest wait their turn.
local SPAWN_EVERY_TICKS = 2
local lastSpawnTick = -1000
local squadTimer = 0.0
local tickIndex = 0        -- simulation ticks (which half of the bots thinks)
local loggedStride = nil   -- the stride last logged (the tick rate line)
local lastAlive = nil      -- the last perception snapshot (taken every other tick)
local objectivesTime = 0.0 -- time since the objectives' last tick

-- Live world position of a living player: vehicle transform while seated (a seated soldier's transform can stay at the
-- boarding spot), else the soldier's feet.
local function livePosition(player, soldier)
    if player.inVehicle then
        local vehicle = player.vehicle
        local transform = vehicle and vehicle.isValid and vehicle.transform
        if transform and transform.trans then
            return transform.trans
        end
    end
    return soldier.worldTransform.trans
end

-- Every human's flat position this tick (players with a real online id and a living soldier).
local function humanPositions()
    local list = {}
    for _, player in ipairs(PlayerManager:GetPlayers()) do
        local soldier = player.onlineId ~= 0 and player.soldier
        if soldier and soldier.isAlive then
            table.insert(list, livePosition(player, soldier))
        end
    end
    return list
end

-- More than 150 m (flat) from every human in `humans` (true with none: nobody to see it).
local function farFromHumans(at, humans)
    for _, human in ipairs(humans) do
        if (human.x - at.x) ^ 2 + (human.z - at.z) ^ 2 < 150 * 150 then
            return false
        end
    end
    return true
end

-- The counters TEST SUMMARY lists first, in this order.
local SUMMARY_ORDER = { "bots", "alive", "botsMadeRoom", "botsRefilled", "spawns", "slowSpawns",
    -- Combat (Combat/*): shots and hits (the hit rate line comes first), engagements, ammo, range holds, stance.
    "shots", "hits", "pelletHits", "sidearmShots", "sidearmHits", "fireTicks", "fightTicks", "noticed", "targetsAcquired",
    "targetsLost", "threatTargets", "sightGraceReacquires", "attackerThroughCover", "sightChestBlocked", "sightHeadChecks", "sightHeadOnly", "hitsTaken", "unseenHitReactions",
    "heardShots", "lastSeenTicks", "suppressFireTicks", "suppressTeammateHolds", "reloads", "safeReloads", "outOfAmmo",
    "sidearmHolds", "lowAmmo", "resupplied", "closingIn", "closingInTicks", "closingInFlips", "ammoSavingHolds",
    "proneHolds", "crouches", "crouchNoCover", "strafes", "fireChecks", "fireTeammate", "fireOtherSoldier", "fireMaterial",
    "firePenetrable", "sightSeeThrough", "weaponDataMissing", "pitchTrimLearns", "pitchTrimSkips", "pitchTrimAtCap", "gunPitchErrorMrad", "recoilBurstCuts",
    "coverSearches", "coverEngageSearches", "coverFound", "coverCorners", "coverReached", "coverTimeouts", "coverDucks",
    "coverPeeks", "coverTicks", "coverRejectOffMesh", "coverRejectNoCover", "coverRejectNoPeek", "coverRejectNotStraight",
    -- Movement.
    "movingTicks", "pathsReady", "pathsPartial", "pathsFailed", "pathsStale", "pathWaitTicks",
    "repathGoalMoved", "repathStuck", "repathRetry", "stuckMoves", "longStucks", "ledgeJumps", "dropHops", "backtracks",
    "obstacleBlocks", "chokepointBlocks", "obstaclesLifted", "roamArrivals", "sprintTicks", "sprintAllowedTicks", "jumps",
    "navDoorAligns", "navTrafficYields", "navDoorBlocksAvoided", "navSquadPathsReused", "navOrcaYields", "navFloorLocks",
    "navSmartVaults", "navHighMantles", "navVaultFailed",
    "navAntiClumpPushes", "navUrbanFlanks", "navDangerAvoided", "navStairTicks",
    "navWireBuildsSkipped", "navWireOracleMarks", "navWireAvoids", "navWireBlastsStarted",
    "badGoals", "goalsUnreachableByPath", "goalsOffBad", "badGoalsNoMove", "badGoalHolds",
    -- Objectives (Objectives/*): flags, the director, Rush's MCOMs, sectors.
    "objectiveTicks", "attackChoices", "defendChoices", "directorChoices", "directorAssignments", "flagRescues", "flagChanges",
    "captureTicks", "holdTicks", "defendTicks", "defenseSpots", "defenseCover", "windowSpots", "supportSpots", "flankRoutes",
    "securedHolds", "huntTicks", "sectorFalls", "sectorMoves", "nativeRetreats", "retreatTicks", "mcomChanges", "mcomPicks",
    "mcomArmTries", "mcomDefuseTries", "interactTicks", "mcomGuardTicks", "mcomYields", "mcomCloseIns", "mcomSideMoves",
    "mcomOuterSpots", "mcomCommits", "mcomCommitTicks", "defuseRuns", "defenseRallies", "defenseGatherTicks", "defuseFirstTicks",
    "spawnsOnSquadmate", "spawnsOnFlag", "spawnsAtHQ", "spawnsAtTeamSpawner","spawnsOnAttackedFlag", "gaveUp", "giveUpNotDowned",
    -- Revives (Revive.lua).
    "reviveAssignedMedic", "reviveAssignedSquad", "revivesStartedMedic", "revivesStartedSquad", "revivesDone", "reviveRefusals",
    "reviveRetries", "reviveStalls", "reviveTimeouts", "giveUpHeldForReviver", "reviveFromShort",
    -- Grenades (Combat/Grenades.lua) and the explosion damage bots dealt.
    "grenadeThrowsStarted", "grenadeThrows_frag", "grenadeThrows_fire", "grenadeThrowsLeftHand", "grenadeThrowsPressedNotThrown",
    "grenadeThrowsNeverPressed", "grenadeTeamHolds", "explosionHitsEnemy", "explosionHitsTeam",
    -- Supplies (Supplies.lua).
    "gear_ownPouch", "gear_pouch", "gear_crate", "gearAborts", "medPouchDelivered", "medPouchNoChange", "medPouchNotThrown",
    "medPouchUnavailable", "ammoPouchDelivered", "ammoPouchNoChange", "ammoPouchNotThrown", "ammoPouchUnavailable",
    "cratesPlaced", "cratesNotPlaced", "ammoSeeks", "ammoSeekTimeouts",
    -- Smoke (Combat/Grenades.lua) and sight lines it hid (Perception).
    "smokeThrows", "smokeLaunches", "smokeThrowsLeftHand", "smokeThrowsPressedNotThrown", "smokeThrowsNeverPressed", "sightSmokeChecks", "sightSmoke",
    -- Anti-tank (Combat/AntiTank.lua).
    "rocketsStarted", "rocketsLeftTube", "rocketsNotFired", "atGrenadesAtArmour", "grenadeThrows_antitank", "lungeCharges",
    "lungeStrikes", "lungeMissed", "minePlacements", "minesPlaced", "minesNotPlaced",
    -- Spawn beacons (Combat/AntiTank.lua placing, BotSpawner deploying on them).
    "beaconPlacements", "beaconsPlaced", "beaconsNotPlaced", "beaconsSeen", "beaconsNotSeen", "spawnsOnBeacon", "beaconSpawnRefused", "beaconsRemoved",
    -- Airborne (Objectives/Airborne.lua): plane deploys and jumps, the bombs.
    "spawnsInPlane", "planeSpawnWaits", "planeSpawnRefused", "planeTicks", "planeJumps", "planeJumpsRefused",
    "bombChanges", "bombsGone", "bombFetchTicks", "bombStepOffs", "bombCarryTicks", "carriersKilled", "carrierTargetScans", "carrierHoldTicks", "bombEscortTicks", "gunPressTicks", "bombDestroyTicks",
    "bombDestroyTries", "bombDestroyRuns", "gunDefuseTicks", "gunDefuseRuns", "gatherSplitLogs", "defuseHoldBreaks", "defuseHoldKeptTicks", "guardSpotsCovered", "guardSpotsClear", "guardSpotsCrowded", "guardSpotsNoSight", "carrierRetraces", "carrierRetraceTicks", "carrierRetracesTimedOut", "escortBackOffTicks", "walkOntoStraights", "bombFetchCommitTicks", "reviveSkipBombFetcher", "reviveDropBombFetcher", "bombApproachStalls", "bombStepOutsDone", "bombStepOutsTimedOut", "bombEntryTrailTicks", "bombTargetsSpread", "bombHumanClaims", "bombHumanClaimsLapsed", "buildTicks", "buildHits", "buildAimSteps", "outpostOwnerChanges", "outpostJobs_build", "outpostJobs_upgrade",
    "outpostJobs_plant", "outpostJobs_defuse", "outpostPiecesFinished", "outpostPiecesSkipped", "outpostGuards", "outpostPushes", "outpostJobFightBreaks", "outpostBuildGlanceTicks", "outpostInteractTicks", "outpostCommitTicks", "bombWayInSearches", "bombWayInNone", "bombWayInsReached", "bombWayInsClear", "bombWayInsTimedOut", "plantedHoldCloseTicks", "plantedHoldWideTicks", "retakeRallies", "retakePushes", "retakeRallyTicks", "retakeRallyPushTicks", "gunGuardTicks", "gunsThreatened", "gunGatherTicks", "gunStageTicks", "gunStageHolds", "airborneCommitTicks",
    -- Vehicles (Movement/Driving.lua).
    "driveClaims", "rideClaims", "driveEntered", "rideEntered", "drivePaths", "drivePathsFailed", "driveArrived",
    "driveReverses", "driveBailed", "rideEnded", "rideMissed", "driveWalkTimeouts", "driveBlockedWaits", "crewArrived", "crewHolds", "crewHunts", "vehicleDismounts", "parkedVehicleBlocks",
    -- Tank deploys (TankDeploys.lua).
    "tankTargets", "tankSightChecks", "tankShots", "tankShotsAtArmour", "tankShotsAtInfantry", "tankTeamHolds", "tankHitsEnemy", "tankHitsTeam", "gunnerBursts", "gunnerHitsEnemy", "gunnerHitsTeam", "tankShellNear", "tankShellMissed", "worldDamageEvents", "worldDamageFromVehicles", "roadkillsEnemy", "roadkillsTeam", "armourHits", "armourHits_rocket", "armourHits_ATgrenade",
    "armourHits_lungemine", "armourHits_tankshell", "armourHits_ATmine", "armourDamage",
    "tankDeploysStarted", "tankDeploysSpawned", "tankDeploysFailed", "tankDeploysTimedOut", "tankDeploysRefused", "tankDeploysNone" }

-- Infantry hit-rate line: hits / shots overall, by range (shots by target distance, hits by impact distance) and sidearm.
local function infantryLine()
    local shots, hits = Stats.Get("shots"), Stats.Get("hits")
    local columns = {}
    for _, bucket in ipairs({ "Under15", "15to40", "40to80", "Over80" }) do
        table.insert(columns, string.format("%d/%d", Stats.Get("hits" .. bucket), Stats.Get("shots" .. bucket)))
    end
    return string.format("infantry %d/%d hits (%.1f%%) [by range <15/15-40/40-80/>80 m: %s; sidearm %d/%d; extra pellet hits %d]",
        hits, shots, shots > 0 and 100 * hits / shots or 0, table.concat(columns, ", "), Stats.Get("sidearmHits"),
        Stats.Get("sidearmShots"), Stats.Get("pelletHits"))
end

local levelStart = 0.0

-- Every live ticket counter (Game:GetTicketCounters), e.g. "team 1 42/75, team 2 75/75 LOST".
local function ticketLine()
    local parts = {}
    for _, counter in ipairs(Game:GetTicketCounters()) do
        table.insert(parts, string.format("team %d %.0f/%d%s", counter.teamId, counter.tickets, counter.initialTickets,
            counter.lost and " LOST" or ""))
    end
    table.sort(parts)
    -- (It answers outside Rush too, so the label says which.)
    local rushLeft, rushMapStart = Game:GetRushAttackerTickets()
    if rushLeft then
        table.insert(parts, string.format("%s %d left of %d", GameMode.IsRush() and "Rush attackers" or "ticket counter", rushLeft,
            rushMapStart))
    end
    return #parts > 0 and table.concat(parts, ", ") or "no ticket counters"
end

-- The TEST SUMMARY line's text (a `!bots report` file holds it too).
function BotManager.SummaryText()
    local alive = 0
    for _, bot in ipairs(bots) do
        alive += bot:Soldier() and 1 or 0
    end
    Stats.counts.bots = #bots
    Stats.counts.alive = alive
    return string.format("TEST SUMMARY: %.0f s, %s %s, navmesh %s, load %.2f (scan %.2f s, %d sight checks, far bots every %d), tickets %s - %s - %s",
        Clock.now - levelStart, tostring(Game:GetMapName()), tostring(Game:GetGameMode()), tostring(NavMesh:IsAvailable()),
        Governor.Load(), Governor.ScanInterval(), Governor.LosChecks(), Governor.FarThinkEvery(), ticketLine(), infantryLine(),
        Stats.Summary(SUMMARY_ORDER))
end

local function logSummary()
    Log.Info(BotManager.SummaryText())
    ShotTracer.Report()
    Heat.Report()
end

-- The TEST SUMMARY now (the last one of a level, before a test rotation switches it).
function BotManager.LogSummary()
    logSummary()
end

function BotManager.GetBots()
    return bots
end

-- The bot of player, or nil: by player id (a list search per call was too slow), checked against the handle.
local botsById = {}
function BotManager.GetBot(player)
    local bot = player and botsById[player.id]
    if bot and bot.player == player then
        return bot
    end
    return nil
end

local function indexBots()
    botsById = {}
    for _, bot in ipairs(bots) do
        botsById[bot.player.id] = bot
    end
end

-- A random WW2 name (with the prefix) no current player has, 32 tries; then "Bot-N".
local nameCounter = 0
local function nextName()
    local used = {}
    for _, player in ipairs(PlayerManager:GetPlayers()) do
        used[player.name] = true
    end
    for _ = 1, 32 do
        local candidate = Config.NamePrefix .. BotNames.Generate()
        if not used[candidate] then
            return candidate
        end
    end
    nameCounter += 1
    return (Config.NamePrefix == "" and "Bot-" or Config.NamePrefix) .. nameCounter
end

-- Every 2 s and after each spawn: a bot with no squad, or in an overfull one (team balance dumps moved players into
-- squad 1), goes to a human's squad with room, else a partly filled bot squad, else an empty one.
local function assignSquad(bot)
    local player = bot.player
    local team, mine = player.teamId, player.squadId
    local members, human = {}, {}
    for _, other in ipairs(PlayerManager:GetPlayersByTeam(team)) do
        local squad = other.squadId
        if other ~= player and squad >= 1 and squad <= Config.MaxSquads then
            members[squad] = (members[squad] or 0) + 1
            if other.onlineId ~= 0 then
                human[squad] = true
            end
        end
    end
    local inSquad = mine >= 1 and mine <= Config.MaxSquads
    local overfull = inSquad and (members[mine] or 0) >= Config.SquadSize
    if inSquad and not overfull then
        return
    end
    local target = nil
    for squad = 1, Config.MaxSquads do
        if squad ~= mine and human[squad] and (members[squad] or 0) < Config.SquadSize then
            target = squad
            break
        end
    end
    for squad = 1, target and 0 or Config.MaxSquads do
        local count = members[squad] or 0
        if squad ~= mine and not human[squad] and count > 0 and count < Config.SquadSize then
            target = squad
            break
        end
    end
    for squad = 1, target and 0 or Config.MaxSquads do
        if squad ~= mine and (members[squad] or 0) == 0 then
            target = squad
            break
        end
    end
    if not target then
        return
    end
    player:SetSquad(target)
    Stats.Add("squadMoves")
    Log.Limited("squad", string.format("put %s (team %d) into %s squad %d%s", bot.name, team, human[target] and "human" or "bot", target,
        overfull and string.format(" - out of squad %d, which had %d members", mine, (members[mine] or 0) + 1) or ""))
end

-- One leader per squad, every 2 s: extra leaders (team balance can move a leader with its flag) step down, a leaderless
-- squad gets one; a human always comes first.
local function fixSquadLeaders()
    for team = 1, 2 do
        local leaders, firstHuman, firstMember = {}, {}, {}
        for _, player in ipairs(PlayerManager:GetPlayersByTeam(team)) do
            local squad = player.squadId
            if squad >= 1 and squad <= 32 then
                firstMember[squad] = firstMember[squad] or player
                if not firstHuman[squad] and player.onlineId ~= 0 then
                    firstHuman[squad] = player
                end
                if player.isSquadLeader then
                    leaders[squad] = leaders[squad] or {}
                    if #leaders[squad] < 4 then
                        table.insert(leaders[squad], player)
                    end
                end
            end
        end
        for squad, member in pairs(firstMember) do
            local list = leaders[squad]
            -- A squad with a human in it is led by a human: a bot leading it steps down.
            local human = firstHuman[squad]
            local handed = false
            if list and human then
                local humanLeads = false
                for _, leader in ipairs(list) do
                    humanLeads = humanLeads or leader.onlineId ~= 0
                end
                if not humanLeads then
                    for _, leader in ipairs(list) do
                        leader:SetSquadLeader(false)
                    end
                    human:SetSquadLeader(true)
                    Stats.Add("squadLeadersToHuman")
                    Log.Info(string.format("team %d squad %d: %s joined - the human leads it now (%s stepped down)", team, squad, human.name,
                        list[1].name))
                    handed = true
                end
            end
            if handed then
                -- (the human leads it now)
            elseif not list then
                local chosen = firstHuman[squad] or member
                chosen:SetSquadLeader(true)
                Stats.Add("squadLeadersSet")
                Log.Limited("squad leader", string.format("team %d squad %d had no leader - %s leads it", team, squad, chosen.name))
            elseif #list >= 2 then
                local keep = list[1]
                for _, leader in ipairs(list) do
                    if leader.onlineId ~= 0 then
                        keep = leader
                        break
                    end
                end
                for _, leader in ipairs(list) do
                    if leader ~= keep then
                        leader:SetSquadLeader(false)
                    end
                end
                Stats.Add("squadLeadersDropped")
                Log.Limited("squad leader", string.format("team %d squad %d had %d leaders - %s keeps it", team, squad, #list, keep.name))
            end
        end
    end
end

-- The team a new bot balances: the one with fewer players (humans and bots).
local function balancedTeam()
    local first, second = #PlayerManager:GetPlayersByTeam(1), #PlayerManager:GetPlayersByTeam(2)
    if first ~= second then
        return first < second and 1 or 2
    end
    return 1 -- (a tie goes to team 1)
end

-- Adds count bots, filling squads up to Config.SquadSize, and spawns them: all on teamId, or with teamId nil each on
-- the team with fewer players. Returns how many were made and how many went to team 1 and team 2.
function BotManager.Add(count, teamId)
    local made = 0
    local perTeam = { 0, 0 }
    for _ = 1, count do
        if #bots >= Config.MaxBots then
            Log.Warn(string.format("MaxBots (%d) reached", Config.MaxBots))
            break
        end
        local team = teamId or balancedTeam()
        local player = PlayerManager:CreatePlayer(nextName(), team, 0)
        if not player then
            Log.Warn("CreatePlayer returned nil (server full?)")
            break
        end
        if perTeam[team] then
            perTeam[team] += 1
        end
        local bot = Bot.new(player)
        table.insert(bots, bot)
        botsById[player.id] = bot
        assignSquad(bot)
        -- Spawned by the tick loop, not here (64 spawns in one tick stall the server). Logins are staggered and the
        -- respawn timer starts at a random point, so bots don't all land on the same spawn spots.
        bot.deadTime = math.random() * Config.RespawnDelay - made * loginStagger()
        made += 1
    end
    return made, perTeam[1], perTeam[2]
end

-- A bot leaving lets go of what it holds for others: its path search, vehicle seat claim, a revive (else the teammate
-- stays BeingRevived) and a tank deploy under way.
local function letGo(bot)
    Navigator.Reset(bot)
    Revive.Reset(bot)
    Driving.Forget(bot)
    TankDeploys.Forget(bot)
end

-- Removes every bot (also on Extension:Unloading, before a reload). Returns how many were removed.
function BotManager.RemoveAll()
    local removed = 0
    -- (A copy: each delete raises Player:Left, which removes the bot from `bots` mid-loop.)
    for _, bot in ipairs(table.clone(bots)) do
        letGo(bot)
        if bot:IsValid() then
            bot.player.input = nil
            removed += PlayerManager:DeletePlayer(bot.player) and 1 or 0
        end
    end
    bots = {}
    indexBots()
    return removed
end

-- The automatic bot count: Config.AutoBotCount when it is a number, else ("auto") the mode's own player count from
-- Gameplay/MP/GameModeConfig (e.g. Rush 32, Conquest 64), else Config.MaxBots; never above Config.MaxBots. The game
-- doesn't cap it itself.
local autoBotCount = 0

local function modePlayerCount()
    local mode = tostring(Game:GetGameMode()) -- "Rush0", "BreakthroughLarge0", ...
    local container = ResourceManager:SearchForDataContainer("Gameplay/MP/GameModeConfig")
    if not container or not GameModeConfiguration or not container:Is("GameModeConfiguration") then
        return nil, "GameModeConfig not readable"
    end
    local information = GameModeConfiguration(container).Information
    local sizes = information and information[1] and information[1].Sizes
    local base = mode:gsub("%d+$", "")
    for _, name in ipairs({ base, (base:gsub("Large$", "")) }) do
        for _, size in ipairs(sizes or {}) do
            if size.Name == name or size.MetaIdentifier == name then
                return size.PlayerCount, name
            end
        end
    end
    return nil, "no entry for " .. mode
end

-- Config.AutoBotCount: seconds left until the bots are added on their own (nil = not pending).
local autoBotTimer = nil
local autoBotsAdded = false -- (room for humans starts once they are in)
local autoBotsWaitLogged = false

-- Sets autoBotCount from Config.AutoBotCount (a number, or "auto" for the mode's count). Returns why, for the log.
local function resolveAutoBotCount()
    local wanted = tonumber(Config.AutoBotCount) -- (nil: "auto")
    if wanted then
        wanted = math.max(0, math.floor(wanted))
        autoBotCount = math.min(wanted, Config.MaxBots)
        return "Config.AutoBotCount " .. wanted
    end
    local count, why = modePlayerCount()
    autoBotCount = math.min((count and count > 0) and count or Config.MaxBots, Config.MaxBots)
    return count and ("the mode's " .. why .. " player count " .. count) or (why .. " - Config.MaxBots")
end

-- "!bots set AutoBotCount": the new count on this map. Missing bots are added; extra ones leave one at a time through
-- room for humans (BotsMakeRoomForHumans), dead and downed bots first. Returns the count.
function BotManager.ApplyAutoBotCount()
    local why = resolveAutoBotCount()
    Log.Notice(string.format("automatic bots: now %d for %s (%s)", autoBotCount, tostring(Game:GetGameMode()), why))
    if autoBotsAdded then
        autoBotTimer = (#bots < autoBotCount) and 0 or nil
    elseif not autoBotTimer and autoBotCount > 0 then
        autoBotTimer = Config.AutoBotDelay
    end
    return autoBotCount
end

-- Level:Loaded: arm the automatic bots (a dedicated test server has nobody to type !bots add).
function BotManager.OnLevelLoaded()
    BotManager.SetRoundOver(false)
    local why = resolveAutoBotCount()
    if autoBotCount > 0 then
        Log.Notice(string.format("automatic bots: %d for %s (%s)", autoBotCount, tostring(Game:GetGameMode()), why))
    end
    autoBotTimer = autoBotCount > 0 and Config.AutoBotDelay or nil
    autoBotsAdded, autoBotsWaitLogged = false, false
    -- Each level is its own round in the log: totals, event lines and the summary clock start again.
    Stats.Reset()
    Heat.Reset()
    NavMapExport.Reset()
    Log.ResetLimits()
    ShotTracer.Reset()
    levelStart = Clock.now
    summaryTimer = 0.0
    -- A level change clears every kit selection, so each bot picks a kit again; nothing a bot carried is kept, and the
    -- deploys are staggered as at the start.
    for index, bot in ipairs(bots) do
        bot.kit = nil
        bot.downTime = 0.0
        bot:ForgetLevel()
        bot.deadTime = math.random() * Config.RespawnDelay - (index - 1) * loginStagger()
    end
end

-- True when a human (a player with a real online id) is on the server.
function BotManager.HumanPresent()
    for _, player in ipairs(PlayerManager:GetPlayers()) do
        if player.onlineId ~= 0 then
            return true, player
        end
    end
    return false
end

-- Per human (by id): when its player was made, and whether it has loaded in (its client said so, or it had a soldier).
-- player.isInGame is no use: it turns true while the client is still loading.
local humanCreated = {}
local humanLoaded = {}

function BotManager.OnPlayerCreated(player)
    if player.onlineId ~= 0 then
        humanCreated[player.id], humanLoaded[player.id] = Clock.now, nil
        Log.Notice(string.format("human %s joining (team %d)", player.name, player.teamId))
    end
end

local function noteLoaded(player, how)
    if humanLoaded[player.id] then
        return
    end
    humanLoaded[player.id] = true
    local created = humanCreated[player.id]
    Log.Notice(string.format("human %s has loaded in (team %d, %s)%s", player.name, player.teamId, how,
        created and string.format(", %.1f s after joining", Clock.now - created) or ""))
end

-- Player:LevelLoaded, or the client script's TongaBots:Loaded.
function BotManager.OnClientLoaded(player, how)
    if player.onlineId ~= 0 then
        noteLoaded(player, how or "its client entered the game")
    end
end

-- Humans on team 1 and team 2 that have loaded in, and their total.
local function humansByTeam()
    local counts = { 0, 0 }
    for _, player in ipairs(PlayerManager:GetPlayers()) do
        if player.onlineId ~= 0 and not humanLoaded[player.id] and player.soldier then
            noteLoaded(player, "first soldier - no word from its client")
        end
        if player.onlineId ~= 0 and humanLoaded[player.id] then
            if counts[player.teamId] then
                counts[player.teamId] += 1
            end
        end
    end
    return counts, counts[1] + counts[2]
end

-- Bots join one at a time, CREATE_EVERY s apart, on every path (automatic, room for humans, "!bots add"), as BF1's bot
-- DLL does (one per 6 ticks). Several in one tick flood joining clients with create-messages: 31 at once crashed a
-- tester's game on TeamDeathMatch, and 4 a tick still crashed players.
local CREATE_EVERY = 0.2
local nextCreate = 0.0

-- Creates one bot (on `team`, or balanced) unless one was created less than CREATE_EVERY s ago. Returns how many.
local function createPaced(team)
    if Clock.now < nextCreate then
        return 0
    end
    nextCreate = Clock.now + CREATE_EVERY
    return (BotManager.Add(1, team))
end

-- "!bots add": the teams (false = balanced) of bots still to create, one at a time.
local addQueue = {}

function BotManager.QueueAdd(count, team)
    for _ = 1, count do
        table.insert(addQueue, team or false)
    end
end

-- Adds bots up to the automatic count, balanced over the teams, one per call; with Config.BotsMakeRoomForHumans
-- humans count towards it. Re-arms the auto-bot timer until the target is reached.
local function addAutoBots()
    autoBotsAdded = true
    local humans = humansByTeam()
    local target = math.min(autoBotCount - (Config.BotsMakeRoomForHumans and humans[1] + humans[2] or 0), Config.MaxBots)
    if #bots < target then
        createPaced(nil)
    end
    if #bots < target then
        autoBotTimer = CREATE_EVERY -- more to add
    elseif target > 0 then
        Log.Notice(string.format("automatic bots: %d in (humans team 1 %d, team 2 %d)", #bots, humans[1], humans[2]))
    end
end

-- "!bots kickall": no automatic bots, none still queued and no room-for-humans changes until the next level.
function BotManager.StopAutoBots()
    autoBotTimer, autoBotsAdded = nil, false
    addQueue = {}
end

-- Raise the maintained bot count to `n` (capped at MaxBots), so room-for-humans keeps bots an admin added with
-- "!bots add" instead of trimming back to the mode's count. Without this, adding past the mode's player count made
-- the extra bots leave one a second.
function BotManager.RaiseTarget(n)
    autoBotCount = math.min(math.max(autoBotCount, n), Config.MaxBots)
    autoBotsAdded = true
    return autoBotCount
end

-- Takes one bot off the server (as RemoveAll, for one).
local function removeBot(bot)
    letGo(bot)
    bot.player.input = nil
    PlayerManager:DeletePlayer(bot.player)
    for i = #bots, 1, -1 do
        if bots[i] == bot then
            table.remove(bots, i)
        end
    end
    indexBots()
end

-- How much leaving now would break off (lower goes first): dead, downed, on foot, squad leader, and last a crew member,
-- a tank on its way in or a bot holding an MCOM's button.
local function leaveCost(bot)
    local player = bot.player
    if player.vehicle or bot.tankDeploy or (bot.objective and (bot.objective.activity or ""):find("^holding interact")) then
        return 4
    end
    if not player.soldier then
        return 0
    end
    if not bot:Soldier() then
        return 1
    end
    return player.isSquadLeader and 3 or 2
end

-- Room for humans (Config.BotsMakeRoomForHumans), every second: a team over its share loses one bot, one under it gets
-- one - one change a check, so a whole team switching over goes a bot a second. A team with no dead or downed bot waits
-- up to ROOM_WAIT s for one before a living bot leaves.
local ROOM_PERIOD, ROOM_WAIT = 1.0, 15.0
local roomTimer, roomWait = 0.0, 0.0
local function makeRoomForHumans(deltaTime)
    roomTimer -= deltaTime
    if roomTimer > 0 then
        return
    end
    roomTimer = ROOM_PERIOD
    local humans = humansByTeam()
    local botCounts = { 0, 0 }
    for _, bot in ipairs(bots) do
        if bot:IsValid() and botCounts[bot.player.teamId] then
            botCounts[bot.player.teamId] += 1
        end
    end
    local share = { math.ceil(autoBotCount / 2), math.floor(autoBotCount / 2) }
    for team = 1, 2 do
        local over = humans[team] + botCounts[team] - share[team]
        if over > 0 and botCounts[team] > 0 then
            local best, bestCost = nil, math.huge
            for _, bot in ipairs(bots) do
                if bot:IsValid() and bot.player.teamId == team then
                    local cost = leaveCost(bot)
                    if cost < bestCost then
                        best, bestCost = bot, cost
                    end
                end
            end
            roomWait += ROOM_PERIOD
            if bestCost <= 1 or (bestCost <= 3 and roomWait >= ROOM_WAIT) or roomWait >= 2 * ROOM_WAIT then
                roomWait = 0.0
                Stats.Add("botsMadeRoom")
                Log.Info(string.format("room for humans: team %d has %d humans and %d bots (its share %d) - %s leaves (%s)",
                    team, humans[team], botCounts[team], share[team], best.name,
                    ({ [0] = "dead", "downed", "alive", "squad leader", "busy" })[bestCost]))
                removeBot(best)
            end
            return
        elseif over < 0 and #bots < Config.MaxBots then
            local made = createPaced(team)
            Stats.Add("botsRefilled")
            Log.Info(string.format("room for humans: team %d has %d humans and %d bots (its share %d) - %d bot added",
                team, humans[team], botCounts[team], share[team], made))
            return
        end
    end
    roomWait = 0.0
end

-- Round over (Server:RoundOver, till Server:RoundReset or a new level): bots stop thinking and spawning, keys released.
local roundOver = false

function BotManager.SetRoundOver(over)
    if over == roundOver then
        return
    end
    roundOver = over
    Combat.SetRoundOver(over)
    Log.Notice(over and "round over - bots hold still" or "new round - bots play again")
    if over then
        -- Why it ended (a side's tickets at 0, else time or objectives), and per team who gave up and who got revived.
        Log.Info(string.format("ROUND END: %.0f s into the level, tickets %s; spawns team 1 %d, team 2 %d; deaths attacker %d, defender %d, team 1 %d, team 2 %d; gave up team 1 %d, team 2 %d (held for a reviver team 1 %d, team 2 %d); revives done team 1 %d, team 2 %d; MCOMs armed %d, defused %d, destroyed %d, sectors fallen %d",
            Clock.now - levelStart, ticketLine(), Stats.Get("spawnsTeam1"), Stats.Get("spawnsTeam2"), Stats.Get("deaths_attacker"),
            Stats.Get("deaths_defender"), Stats.Get("deaths_team1"), Stats.Get("deaths_team2"), Stats.Get("gaveUpTeam1"),
            Stats.Get("gaveUpTeam2"), Stats.Get("giveUpHeldTeam1"), Stats.Get("giveUpHeldTeam2"), Stats.Get("revivesDoneTeam1"),
            Stats.Get("revivesDoneTeam2"), Stats.Get("mcomArmed"), Stats.Get("mcomDefused"), Stats.Get("mcomDestroyed"),
            Stats.Get("sectorsFallen")))
    end
    if over then
        for _, bot in ipairs(bots) do
            bot:ReleaseInput()
        end
    end
end

-- Every PreSim tick: advances the clock, logs TEST SUMMARY, drops bots whose player is gone, respawns dead ones after
-- Config.RespawnDelay and runs the brain of living ones.
function BotManager.OnEngineUpdate(deltaTime)
    Clock.Advance(deltaTime)
    if roundOver then
        return
    end
    if autoBotTimer then
        autoBotTimer -= deltaTime
        if autoBotTimer <= 0 then
            -- (Waiting for a human: asked again every second.)
            local _, humans = humansByTeam()
            if not Config.AutoBotsWaitForHuman or humans > 0 then
                autoBotTimer = nil
                addAutoBots()
            else
                if not autoBotsWaitLogged then
                    autoBotsWaitLogged = true
                    Log.Notice("automatic bots: waiting for a human to finish loading in")
                end
                autoBotTimer = 1.0
            end
        end
    end
    if #addQueue > 0 and Clock.now >= nextCreate then
        if createPaced(addQueue[1] or nil) > 0 then
            table.remove(addQueue, 1)
        else
            addQueue = {} -- MaxBots reached or the server is full
        end
    end
    if Config.BotsMakeRoomForHumans and autoBotsAdded and autoBotCount > 0 then
        makeRoomForHumans(deltaTime)
    end
    if #bots > 0 then
        summaryTimer += deltaTime
        if summaryTimer >= Config.SummaryPeriod then
            summaryTimer = 0
            logSummary()
        end
    end
    for i = #bots, 1, -1 do
        if not bots[i]:IsValid() then
            Log.Limited("lost", bots[i].name .. " is gone - dropped from the bot list")
            letGo(bots[i])
            table.remove(bots, i)
            indexBots()
        end
    end
    -- The brain thinks at 30 Hz: `stride` ticks make one think (30 Hz -> 1, 60 -> 2), bots spread over them by player id,
    -- keeping their last input in between.
    local stride = math.max(1, math.floor(Clock.TickRate() / 30 + 0.5))
    if stride ~= loggedStride then
        loggedStride = stride
        Log.Info(string.format("server tick rate %.0f Hz (Game:GetTickrate) - the brain thinks every %d tick(s)", Clock.TickRate(), stride))
    end
    local tickStart = os.clock()
    local spawnWork = 0.0
    tickIndex += 1
    -- Squads: every bot every 2 s, then one leader a squad.
    squadTimer -= deltaTime
    if squadTimer <= 0 then
        squadTimer = 2.0
        for _, bot in ipairs(bots) do
            assignSquad(bot)
        end
        fixSquadLeaders()
    end
    local even = tickIndex % stride == 0
    -- Every living soldier, for all bots' perception, once per 30 Hz think; the objectives and director tick with it.
    local start = Perf.Start()
    if even or not lastAlive then
        lastAlive = #bots > 0 and Perception.Snapshot() or {}
        LocalNav.UpdateAliveGrid(lastAlive)
        ShotTracer.Update() -- (rounds resolved against the fresh snapshot)
    end
    local alive = lastAlive
    Heat.Update(alive, deltaTime, bots)
    NavMapExport.Update()
    Perf.Stop("snapshot", start)
    start = Perf.Start()
    objectivesTime += deltaTime
    if even and #bots > 0 then
        Objectives.BeginTick(bots, objectivesTime, alive) -- (the snapshot is taken this same tick)
        Revive.Assign(bots, alive, objectivesTime)
        objectivesTime = 0.0
    end
    Perf.Stop("objectivesTick", start)
    -- Governor, distance part: under load, a bot more than 150 m from every human thinks only every 2nd / 3rd time.
    local farEvery = Governor.FarThinkEvery()
    local humans = farEvery > 1 and humanPositions() or nil
    if humans and #humans == 0 then
        humans = nil -- (only with humans on the server)
    end
    for _, bot in ipairs(bots) do
        bot.thinkTime = (bot.thinkTime or 0) + deltaTime
        local slot = bot.player.id % stride
        local thinks = (tickIndex + slot) % stride == 0
        start = Perf.Start()
        -- The soldier from this tick's snapshot (living or downed) when fresh, saving calls into the game; else ask it.
        local soldier, body = nil, nil
        if thinks then
            local entry = even and Perception.Find(alive, bot.player.id) or nil
            local down = even and not entry and Perception.Find(Perception.Downed(), bot.player.id) or nil
            if entry then
                soldier, body = entry.soldier, entry.soldier
            elseif down then
                body = down.soldier
            else
                soldier, body = bot:Soldier(), bot.player.soldier
            end
        end
        Perf.Stop("soldierRead", start)
        if soldier and humans and farEvery > 1 then
            bot.farTurn = (bot.farTurn or math.random(1, 7)) + 1 -- (each bot its own slot)
            if bot.farTurn % farEvery ~= 0 and farFromHumans(livePosition(bot.player, soldier), humans) then
                Stats.Add("farThinksSkipped")
                thinks = false
            end
        end
        -- A calm bot (Bot:IsCalm) thinks every other time while it only walks its order (Config.CalmBotsHalfRate).
        if Config.CalmBotsHalfRate and thinks and soldier and bot.calm then
            bot.calmTurn = (bot.calmTurn or 0) + 1
            if bot.calmTurn % 2 == 1 then
                Stats.Add("calmThinksSkipped")
                thinks = false
            end
        end
        local thinkDelta = math.min(bot.thinkTime, 0.25)
        if not thinks then
            -- (keeps last tick's input)
        elseif soldier then
            bot.thinkTime = 0.0
            bot.deadTime = 0.0
            if bot.wasDown then
                bot.wasDown = false
                bot.reviveStandWindow = 10.0 -- (a squad revive's 6 s + 4 s - Bot:ApplyPose stands it up)
            end
            bot.downTime = 0.0
            bot.heldForReviver = false
            bot:Update(thinkDelta, soldier, alive)
            bot.calm = bot:IsCalm()
        elseif body then
            -- Downed: no revive within Config.GiveUpSeconds, it gives up so it can respawn - up to 25 s later while a
            -- reviver is on its way.
            bot.downTime += bot.thinkTime
            bot.thinkTime = 0.0
            if not bot.wasDown then
                local tf = body.worldTransform
                if tf and tf.trans then
                    LocalNav.NoteDangerSpot(bot.player.teamId, tf.trans, 1.0)
                end
            end
            bot.wasDown = true
            -- (Final Stand: no respawn, so a downed bot never gives up; the game's own man-down time ends it.)
            local giveUpAfter = GameMode.IsFinalStand() and math.huge or Config.GiveUpSeconds
            -- (Airborne's defenders wait longer: they gave up far more often, leaving the guns unguarded.)
            if GameMode.IsAirborne() and bot.player.teamId ~= Mcoms.Teams() then
                giveUpAfter = AIRBORNE_DEFENDER_GIVE_UP
            end
            local waiting = Revive.IsIncoming(bot.player) and bot.downTime < giveUpAfter + 25
            if bot.downTime >= giveUpAfter and waiting and not bot.heldForReviver then
                bot.heldForReviver = true
                Stats.Add("giveUpHeldForReviver")
                Stats.Add("giveUpHeldTeam" .. tostring(bot.player.teamId))
            end
            if bot.downTime >= giveUpAfter and not waiting then
                bot.heldForReviver = false
                bot.downTime = 0.0
                local gaveUp = body:GiveUp()
                Stats.Add(gaveUp and "gaveUp" or "giveUpNotDowned")
                if gaveUp then
                    Stats.Add("gaveUpTeam" .. tostring(bot.player.teamId))
                end
                Log.Limited("giveup", string.format("%s downed for %.0f s with no revive - %s", bot.name,
                    Config.GiveUpSeconds, gaveUp and "gave up" or "not man-down, nothing to give up"))
            end
        else
            bot.downTime = 0.0
            bot.wasDown = false
            local elapsed = bot.thinkTime
            bot.deadTime += elapsed
            bot.thinkTime = 0.0
            -- (Over this tick's spawns: it keeps its time and goes on a later tick.)
            if bot.tankDeploy then
                -- A tank deploy under way: in once its blueprint is in (TankDeploys).
                TankDeploys.Continue(bot, elapsed)
            elseif bot.deadTime >= Config.RespawnDelay and tickIndex - lastSpawnTick >= SPAWN_EVERY_TICKS * stride / 2 then
                -- Up to 3 bot tanks a team from the HQ spawners, else on foot. Every spawn waits until the game allows
                -- the bot to deploy, up to 10 s more.
                if not bot.player.isSpawnAllowed and bot.deadTime < Config.RespawnDelay + 10 then
                    Stats.Add("spawnWaitsForGame")
                else
                    -- (Asked only once the bot may spawn: it walks every vehicle, and bots wait seconds for the game.)
                    local tank = TankDeploys.Wanted(bot, BotManager.GetBot)
                    if not bot.player.isSpawnAllowed then
                        Stats.Add("spawnsForced") -- 10 s past the delay and the game still says no
                    end
                    bot.deadTime = 0.0
                    lastSpawnTick = tickIndex -- (a failed attempt counts too)
                    start = Perf.Start()
                    local spawnStart = os.clock()
                    if not (tank and TankDeploys.Begin(bot)) then
                        if BotSpawner.Spawn(bot) then
                            bot.spawnedOnLevel = true -- (TankDeploys.Wanted)
                            assignSquad(bot)
                        end
                    end
                    spawnWork += os.clock() - spawnStart
                    Perf.Stop("spawn", start)
                end
            elseif bot.deadTime >= Config.RespawnDelay then
                Stats.Add("spawnsDeferred")
            end
        end
    end
    -- The load governor measures this tick's bot work (thinking and path searches, not spawns).
    Governor.Update(os.clock() - tickStart - spawnWork, deltaTime)
end

-- Gives every bot the order (see Bot.order). Returns how many got it.
function BotManager.OrderAll(order)
    for _, bot in ipairs(bots) do
        bot.order = order
        bot.roamGoal = nil
    end
    return #bots
end

-- Player:Left: a bot whose player was removed some other way (kicked) leaves the list.
function BotManager.OnPlayerLeft(player)
    humanCreated[player.id], humanLoaded[player.id] = nil, nil
    for i = #bots, 1, -1 do
        if bots[i].player == player then
            letGo(bots[i])
            table.remove(bots, i)
        end
    end
    indexBots()
    -- A human leaving with none left (and bots set to wait for a human): clear the bots and re-arm, so they come back
    -- when a human rejoins. Without this they linger on the server's player list - a listen host back at the menu keeps
    -- its server up, so the bots from the match stay there.
    if player.onlineId ~= 0 and Config.AutoBotsWaitForHuman and #bots > 0 and not BotManager.HumanPresent() then
        Log.Notice("last human left - clearing bots until one returns")
        BotManager.RemoveAll()
        addQueue = {}
        autoBotTimer = autoBotCount > 0 and Config.AutoBotDelay or nil
        autoBotsAdded = false
    end
end

return BotManager
