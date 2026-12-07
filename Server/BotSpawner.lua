-- Gives a bot a kit, a random look and a random loadout, and spawns it (SelectUnlockAssets, CreateSoldier +
-- SpawnSoldierAt). Weapons go through soldier:ApplyCustomization right after the spawn, or the gun has no model.

local Config = require('../Shared/Config')
local Log = require('Log')
local Stats = require('Stats')
local GameMode = require('Objectives/GameMode')
local Sectors = require('Objectives/Sectors')
local Mcoms = require('Objectives/Mcoms')
local Airborne = require('Objectives/Airborne')
local Vehicles = require('Vehicles')
local Clock = require('Clock')
local Perf = require('Perf')
local Perception = require('Combat/Perception')
local Water = require('Movement/Water')
local Navigator = require('Movement/Navigator')
local Flying = require('Movement/Flying')
local Driving = require('Movement/Driving')

local onLand = Water.OnLand

-- Ashore: on land and 60 m+ from every one of the team's HQ points (`hqs`) - ships' decks have soldier navmesh too.
local function ashore(position, hqs)
    for _, hq in ipairs(hqs) do
        if (hq.x - position.x) ^ 2 + (hq.z - position.z) ^ 2 < 60 * 60 then
            return false
        end
    end
    return onLand(position)
end

-- A team whose HQ spawns all stand over water: its HQ is ships. Cached per level and team.
local shipBorneCache = {}
local function hqAfloat(teamId, points)
    local key = (Game:GetMapName() or "") .. ":" .. teamId
    if shipBorneCache[key] == nil then
        local any, afloat = false, true
        for _, point in ipairs(points) do
            if point.hq and point.position then
                any = true
                afloat = afloat and Water.Surface(point.position) ~= nil and not onLand(point.position)
            end
        end
        shipBorneCache[key] = any and afloat
        Log.Info(string.format("spawns: team %d's HQ is %s", teamId, shipBorneCache[key] and "ships (squad spawns on squadmates ashore)" or "on land"))
    end
    return shipBorneCache[key]
end

-- Flat distance from `position` to the nearest live Rush objective (its arming or defusing interaction enabled:
-- armable or armed), or math.huge when none is live.
local function liveMcomDistance(position)
    local best = math.huge
    for _, m in ipairs(Mcoms.List()) do
        if m.enabled then
            best = math.min(best, math.sqrt((m.position.x - position.x) ^ 2 + (m.position.z - position.z) ^ 2))
        end
    end
    return best
end

local BotSpawner = {}

-- What a spawn spot's rays stop on (Steering's obstacle flags): the world, not soldiers.
local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)
-- A hit in the last few percent of a ray counts as none (segment tests 0.97, headroom probes 0.98).
local SEGMENT_REACH = 0.97
local PROBE_REACH = 0.98

-- BFV's class kits: <Allied|Axis><Class>_Base[_US|_JPN|_Dakar] and each class's second combat role (_CombatRole2,
-- e.g. assault anti-tank). Only the ones the level loaded resolve, and SelectUnlockAssets refuses the other team's.
local KIT_NAMES = {}
for _, side in ipairs({ { "Allied", "_US" }, { "Axis", "_JPN" } }) do
    for _, class in ipairs({ "Assault", "Medic", "Support", "Recon" }) do
        for _, variant in ipairs({ "", side[2], "_Dakar", "_CombatRole2", "_CombatRole2" .. side[2] }) do
            table.insert(KIT_NAMES, { side = side[1], class = class, name = "Gameplay/Kits/CombatRoles/" .. side[1] .. class .. "_Base" .. variant })
        end
    end
end

-- The side ("Allied" / "Axis") each team's kits were accepted from, learned from the first accepted kit.
local teamSides = {}

-- The spawn points / team spawners read for each team, kept a second (spawnPoints / teamSpawners below).
local pointsCache, spawnersCache = {}, {}
local basePoints, basePointCount = {}, -1 -- (noteBasePoints below)

function BotSpawner.OnLevelLoaded()
    teamSides = {}
    pointsCache, spawnersCache = {}, {}
    basePoints, basePointCount = {}, -1
end

-- The loaded kits as { side, class, kit }.
local function loadedKits()
    local kits = {}
    for _, entry in ipairs(KIT_NAMES) do
        local container = ResourceManager:SearchForDataContainer(entry.name)
        if container then
            table.insert(kits, { side = entry.side, class = entry.class, kit = VeniceSoldierCustomizationAsset(container) })
        end
    end
    return kits
end

-- A random look as the loadout screen builds one: a character from the kit's CharacterList, then one random part per
-- mesh slot. Picks come from the bot's own seed (seed * 2654435761 + 1), so a bot keeps its look across deploys.
local function mul32(a, b)
    local high, low = a // 65536, a % 65536
    return ((high * b) % 4294967296 * 65536 + low * b) % 4294967296
end

local function randomLook(kit, seed)
    local items = kit.CharacterList and kit.CharacterList.Characters or {}
    if #items == 0 then
        return {}
    end
    seed = (mul32(seed, 2654435761) + 1) % 4294967296
    local character = items[seed % #items + 1].Character
    if not character then
        -- Some CharacterList items have no Character asset (unresolved for this team/faction, e.g. "!bots add <n> <team>"):
        -- a default look instead of indexing nil every tick and never finishing the loadout.
        return {}
    end
    local visual = { character.UnlockData }
    for _, slot in ipairs(character.Slots or {}) do
        local options = {}
        if slot.typeInfo.name == "MeshSlot" then
            for _, mesh in ipairs(MeshSlot(slot).Meshes or {}) do
                local unlocks = mesh.UnlockAssets
                if unlocks and unlocks[1] then
                    table.insert(options, unlocks[1])
                end
            end
        end
        seed = (mul32(seed, 2654435761) + 1) % 4294967296
        if #options > 0 then
            table.insert(visual, options[(seed // 256) % #options + 1])
        end
    end
    return visual
end

-- A random loadout from the kit's WeaponTable: one weapon per Config.LoadoutSlots slot, skipping leftover assets
-- (Z_Obsolete, BF1_) and "No..." placeholders. Returns the CustomizeSoldierData, a "slot:name" summary and the names.
local function randomLoadout(kit, class)
    local customization = CustomizeSoldierData()
    customization.activeSlot = WeaponSlot.WeaponSlot_0
    local parts = kit.WeaponTable and kit.WeaponTable.UnlockParts or {}
    local summary = {}
    local names = {} -- kit slot -> the asset's name
    for _, slot in ipairs(Config.LoadoutSlots) do
        local part = parts[slot + 1]
        local options, empty = {}, {}
        for _, unlock in ipairs(part and part.SelectableUnlocks or {}) do
            if unlock:Is("SoldierWeaponUnlockAsset") then
                local weapon = SoldierWeaponUnlockAsset(unlock)
                local name = tostring(weapon.Name)
                if not name:find("Z_Obsolete", 1, true) and not name:find("/BF1_", 1, true) then
                    table.insert((name:match("[^/]+$") or ""):find("^No") and empty or options, weapon)
                end
            end
        end
        -- (A slot with only "No..." entries is left alone.)
        if #options > 0 then
            -- (Not the anti-air launcher when the kit offers another: bots need launchers against armour.)
            if slot == 2 then
                local notAir = {}
                for _, weapon in ipairs(options) do
                    if not tostring(weapon.Name):find("AntiAir", 1, true) then
                        table.insert(notAir, weapon)
                    end
                end
                if #notAir > 0 then
                    options = notAir
                end
            end
            local pick = options[math.random(#options)]
            -- Slot 5: one assault / support deploy in three takes the AT mine, another assault one in three the lunge
            -- mine, and two scouts in three the spawn beacon (a plain random pick gave almost no mine carriers).
            if slot == 5 then
                local roll = math.random(0, 2)
                local prefer = (class == "Assault" or class == "Support") and roll == 0 and "AntiTank_Mine"
                    or class == "Assault" and roll == 1 and "LungeMine"
                    or class == "Recon" and roll ~= 2 and "SpawnBeacon" or nil
                if prefer then
                    local preferred = {}
                    for _, weapon in ipairs(options) do
                        if tostring(weapon.Name):find(prefer, 1, true) then
                            table.insert(preferred, weapon)
                        end
                    end
                    if #preferred > 0 then
                        pick = preferred[math.random(#preferred)]
                    end
                end
            end
            local entry = UnlockWeaponAndSlot()
            entry.slot = slot
            entry.weapon = pick
            customization.weapons:add(entry)
            names[slot] = tostring(entry.weapon.Name)
            table.insert(summary, slot .. ":" .. (names[slot]:match("[^/]+$") or "?"))
        end
    end
    -- The kit's fixed items (parts with a single choice): the medic's syringe (without it the game refuses a medic
    -- revive), the squad leader radio, the MCOM arming satchel.
    local chosen = {}
    for _, slot in ipairs(Config.LoadoutSlots) do
        chosen[slot] = true
    end
    for index, part in ipairs(parts) do
        local slot = index - 1
        local unlocks = part.SelectableUnlocks or {}
        if not chosen[slot] and #unlocks == 1 and unlocks[1]:Is("SoldierWeaponUnlockAsset") then
            local entry = UnlockWeaponAndSlot()
            entry.slot = slot
            entry.weapon = SoldierWeaponUnlockAsset(unlocks[1])
            customization.weapons:add(entry)
            names[slot] = tostring(entry.weapon.Name)
            table.insert(summary, slot .. ":" .. (names[slot]:match("[^/]+$") or "?"))
        end
    end
    return customization, table.concat(summary, " "), names
end

-- Balanced class mix: target shares of the team's infantry, humans included.
local CLASSES = { "Assault", "Medic", "Support", "Recon" }
local CLASS_TARGETS = { Assault = 0.35, Medic = 0.25, Support = 0.25, Recon = 0.15 }
local ARMOUR_CLASS_TARGETS = { Assault = 0.50, Medic = 0.22, Support = 0.20, Recon = 0.08 }

-- The class of a player's kit by its name, or nil (tanker, pilot, no kit). selectedKit is a plain DataContainer: Name
-- reads only through the asset cast.
local function kitClassOf(kit)
    local name = kit and kit:Is("VeniceSoldierCustomizationAsset") and tostring(VeniceSoldierCustomizationAsset(kit).Name) or ""
    for _, class in ipairs(CLASSES) do
        if name:find(class, 1, true) then
            return class
        end
    end
    return nil
end

-- The classes in the order this deploy wants them: the one furthest below its share of the team first, with a little
-- noise (0..0.08) so squads aren't filled strictly in turn.
local function classesByNeed(player)
    local counts, total = {}, 0
    for _, other in ipairs(PlayerManager:GetPlayers()) do
        if other.id ~= player.id and other.teamId == player.teamId then
            local class = kitClassOf(other.selectedKit)
            if class then
                counts[class] = (counts[class] or 0) + 1
                total += 1
            end
        end
    end
    -- Enemy armour crewed: more assaults (the only class with a rocket launcher) and fewer scouts.
    local targets = CLASS_TARGETS
    for _, v in ipairs(Vehicles.List()) do
        if v.armour and v.crewTeam ~= 0 and v.crewTeam ~= player.teamId then
            targets = ARMOUR_CLASS_TARGETS
            break
        end
    end
    local order = {}
    for _, class in ipairs(CLASSES) do
        table.insert(order, { class = class, need = targets[class] - (counts[class] or 0) / (total + 1) + math.random() * 0.08 })
    end
    table.sort(order, function(a, b)
        return a.need > b.need
    end)
    return order
end

-- Selects a kit with a random look: a variant of the class the team needs most, else any class; once a team's side is
-- known, the other side's kits are skipped (they're refused). True when one was accepted.
function BotSpawner.SelectKit(bot)
    local player = bot.player
    local kits = loadedKits()
    local side = teamSides[player.teamId]
    local wanted = classesByNeed(player)[1].class
    bot.lookSeed = bot.lookSeed or math.random(0, 268435455) -- (one per bot)
    local function try(class)
        local variants = {}
        for _, entry in ipairs(kits) do
            if (not class or entry.class == class) and (not side or entry.side == side) then
                table.insert(variants, entry)
            end
        end
        while #variants > 0 do
            local entry = table.remove(variants, math.random(#variants))
            if player:SelectUnlockAssets(entry.kit, randomLook(entry.kit, bot.lookSeed), {}) then
                teamSides[player.teamId] = entry.side
                bot.kit = entry.kit
                bot.kitClass = entry.class -- "Assault" / "Medic" / "Support" / "Recon"
                return true
            end
        end
        return false
    end
    if try(wanted) or try(nil) then
        return true
    end
    Log.Limited("no kit", string.format("%s: no kit of team %d accepted (%d kits loaded)", bot.name, player.teamId, #kits))
    return false
end

-- readSpawnPoints: the game's spawn spots teamId may use, per HQ or held, in-play flag: { name, hq, spots, spawner,
-- position }; also per point why it gave none, and the flags the team doesn't hold ({ position }, to face).
-- HQ bases: the capture points already owned and captured when the point set appears (a new set = a new count). In
-- Rush every point starts owned, so no Rush point is a spawn flag. (OnLevelLoaded clears basePoints / basePointCount.)
local function noteBasePoints()
    local list = {}
    local iterator = EntityManager:GetIterator("ServerCapturePointEntity")
    local entity = iterator:Next()
    while entity do
        table.insert(list, CapturePointEntity(entity))
        entity = iterator:Next()
    end
    if #list ~= basePointCount then
        basePointCount = #list
        basePoints = {}
        for _, point in ipairs(list) do
            if (point.team or 0) ~= 0 and point.isControlled then
                basePoints[point.uniqueId] = true
            end
        end
    end
end

local function readSpawnPoints(teamId)
    noteBasePoints()
    local points, why, others = {}, {}, {}
    local iterator = EntityManager:GetIterator("ServerCapturePointEntity")
    local entity = iterator:Next()
    while entity do
        local point = CapturePointEntity(entity)
        local hq = basePoints[point.uniqueId] == true
        -- A "base" the game makes capturable is a flag (a team can start holding real flags). Not in sector modes,
        -- where it kept the next sector from opening.
        if hq and point.isCaptureEnabled and point.isEnabled and not point.isLocked and not GameMode.HasSectors() then
            basePoints[point.uniqueId] = nil
            hq = false
        end
        local spawner = point:GetSpawner(teamId)
        local spots, total = {}, 0
        if spawner then
            for _, spot in ipairs(spawner.alternateSpawns) do
                total += 1
                if spot.enabled and (spot.team == 0 or spot.team == teamId) then
                    table.insert(spots, spot.transform)
                end
            end
        end
        local heldFlag = not hq and point.team == teamId and point.isControlled and point.isEnabled
        local usable = (hq or heldFlag) and spawner and spawner.isEnabled and spawner.team == teamId
        -- The game's flag name, else its flag id (some names read empty), for the log lines.
        local name = point.name
        if type(name) ~= "string" or name == "" then
            name = "flag#" .. tostring(point.flagId)
        end
        local position = point.transform and point.transform.trans
        if usable and #spots > 0 then
            table.insert(points, { name = name, hq = hq, spots = spots, spawner = spawner, position = position })
        elseif not hq and not heldFlag and position then
            table.insert(others, { position = position })
        end
        table.insert(why, string.format("%s (%s, owner %s): spawner %s%s, %d of %d spots usable", name,
            hq and "HQ" or "flag", tostring(point.team), spawner and "yes" or "none",
            spawner and string.format(" team %s enabled %s", tostring(spawner.team), tostring(spawner.isEnabled)) or "",
            #spots, total))
        entity = iterator:Next()
    end
    return points, why, others
end

-- readSpawnPoints, cached per team for POINTS_CACHE_S (reading it on every spawn caused tick spikes). A flag that
-- changed hands meanwhile is refused by the engine and the next point is tried.
local POINTS_CACHE_S = 1.0 -- (pointsCache: teamId -> { at, points, why, others })
local function spawnPoints(teamId)
    local cache = pointsCache[teamId]
    if not cache or Clock.now - cache.at > POINTS_CACHE_S or Clock.now < cache.at then
        local start = Perf.Start()
        local points, why, others = readSpawnPoints(teamId)
        Perf.Stop("spawnPoints", start)
        cache = { at = Clock.now, points = points, why = why, others = others }
        pointsCache[teamId] = cache
    end
    return cache.points, cache.why, cache.others
end

-- The team's enabled soldier spawners that aren't a capture point's: what modes without spawn flags (TDM, Domination)
-- deploy on. Same shape as spawnPoints' list.
local function readTeamSpawners(teamId)
    local list = {}
    local iterator = EntityManager:GetIterator("ServerCharacterSpawnEntity")
    local entity = iterator:Next()
    while entity do
        local spawner = SpawnEntity(entity)
        if spawner and spawner.isEnabled and spawner.team == teamId then
            local spots = {}
            for _, spot in ipairs(spawner.alternateSpawns) do
                if spot.enabled and (spot.team == 0 or spot.team == teamId) then
                    table.insert(spots, spot.transform)
                end
            end
            local transform = spawner.transform
            table.insert(list, { name = "team spawner " .. tostring(spawner.uniqueId), hq = true, spots = spots, spawner = spawner,
                position = transform and transform.trans })
        end
        entity = iterator:Next()
    end
    if #list == 0 then
        Log.Limited("no team spawners " .. teamId, string.format("team %d: no enabled soldier spawner of its own either", teamId))
    end
    return list
end

-- readTeamSpawners, kept per team for POINTS_CACHE_S like spawnPoints.
local function teamSpawners(teamId)
    local cache = spawnersCache[teamId]
    if not cache or Clock.now - cache.at > POINTS_CACHE_S or Clock.now < cache.at then
        local start = Perf.Start()
        cache = { at = Clock.now, list = readTeamSpawners(teamId) }
        Perf.Stop("spawnPoints", start)
        spawnersCache[teamId] = cache
    end
    return cache.list
end

-- Whether `position` is within `radius` m of one of `teamId`'s usable spawn spots (read at most every 5 s per team).
-- For beacons: the game seems not to take a beacon near a spawn.
local spotCache = {} -- teamId -> { at, spots = { position } }
function BotSpawner.NearOwnSpawn(teamId, position, radius)
    local cache = spotCache[teamId]
    if not cache or Clock.now - cache.at > 5 or Clock.now < cache.at then
        cache = { at = Clock.now, spots = {} }
        for _, point in ipairs((spawnPoints(teamId))) do
            for _, transform in ipairs(point.spots) do
                table.insert(cache.spots, transform.trans)
            end
        end
        spotCache[teamId] = cache
    end
    local r2 = radius * radius
    for _, p in ipairs(cache.spots) do
        if (p.x - position.x) ^ 2 + (p.z - position.z) ^ 2 < r2 then
            return true
        end
    end
    return false
end

-- Near a held flag, when the flag's own spawn refuses: 24 tries 4-14 m around it (golden-angle spread) on navmesh, clear
-- of soldiers, with ground and headroom, facing the nearest flag the team doesn't hold. nil when no try passes.
local function nearFlag(flag, others)
    local at = flag.position
    if not at then
        return nil
    end
    local facing, facingDistance = nil, math.huge
    for _, other in ipairs(others) do
        local d = math.sqrt((other.position.x - at.x) ^ 2 + (other.position.z - at.z) ^ 2)
        if d < facingDistance then
            facing, facingDistance = other, d
        end
    end
    local occupied = {}
    for _, entry in ipairs(PlayerManager:GetSoldierSnapshot()) do
        table.insert(occupied, entry.position)
    end
    local startAngle = math.random() * 6.283
    local radiusSeed = math.random(0, 10)
    for attempt = 0, 23 do
        local angle = startAngle + 2.39996 * attempt
        local radius = 4.0 + 10.0 * ((attempt * 7 + radiusSeed) % 11) / 10.0
        local spot = NavMesh:Snap(vector.create(at.x + math.cos(angle) * radius, at.y, at.z + math.sin(angle) * radius))
        if spot and math.abs(spot.y - at.y) <= 12.0 then
            local crowded = false
            for _, p in ipairs(occupied) do
                crowded = crowded or (p.x - spot.x) ^ 2 + (p.z - spot.z) ^ 2 < 1.5 * 1.5
            end
            local groundHit = RaycastManager:Raycast(spot + vector.create(0, 1.0, 0), spot - vector.create(0, 1.5, 0), OBSTACLE_FLAGS, SEGMENT_REACH)
            local spawnY = groundHit and (math.max(spot.y, groundHit.position.y) + 0.3) or nil
            local head = spawnY and RaycastManager:RaycastHits(OBSTACLE_FLAGS,
                vector.create(spot.x, spawnY, spot.z), vector.create(spot.x, spawnY + 1.8, spot.z), SEGMENT_REACH)
            if not crowded and groundHit and math.abs(groundHit.position.y - spot.y) <= 0.8 and not Water.IsDeep(spot) and head == false then
                local fx = facing and facing.position.x - spot.x or -math.cos(angle)
                local fz = facing and facing.position.z - spot.z or -math.sin(angle)
                local fl = math.max(math.sqrt(fx * fx + fz * fz), 1e-3)
                fx, fz = fx / fl, fz / fl
                local transform = { right = vector.create(fz, 0, -fx), up = vector.create(0, 1, 0),
                    forward = vector.create(fx, 0, fz), trans = vector.create(spot.x, spawnY, spot.z) }
                Log.Limited("flag spawn", string.format("flag spawn at the flag %s [%.1f, %.1f] %.1f m out, facing a flag %.0f m away",
                    flag.name, at.x, at.z, radius, facingDistance))
                return transform
            end
        end
    end
    return nil
end

-- The team's own spawn points through the engine: each in turn from a rotating start, the first that spawns.
-- points = all, or one flag's. 0 = spawned, else the last result.
local spawnRotation = 0
local function nativeSpawn(player, points)
    local result = 4
    if #points == 0 then
        return result
    end
    if #points > 1 then
        spawnRotation += 1 -- (only rotated with more than one candidate; -2 = not accepted, the next is tried)
    end
    for i = 0, #points - 1 do
        local point = points[(spawnRotation + i) % #points + 1]
        local start = Perf.Start()
        result = player:SpawnOnSpawnPoint(point.spawner) -- (TEST PERF spawnNative: the engine's own deploy)
        Perf.Stop("spawnNative", start)
        Log.Limited("native spawn", string.format("%s: native spawn at %s %s -> %d", player.name,
            point.hq and "HQ" or "flag", point.name, result))
        if result ~= 3 and result ~= 4 and result ~= -2 then
            break
        end
    end
    return result
end

-- Beside a teammate: a squadmate (squadOnly), or anyone on the team. nil when there is none or no spot.
local function besideTeammate(player, squadOnly, atArmed, ashoreOnly)
    if squadOnly and player.squadId == 0 then
        return nil -- no squad
    end
    local nearObjective = GameMode.HasPlantObjectives()
    local mates = {}
    local candidates = squadOnly and PlayerManager:GetPlayersBySquad(player.teamId, player.squadId)
        or PlayerManager:GetPlayersByTeam(player.teamId)
    for _, mate in ipairs(candidates) do
        -- Living teammate on foot inside the combat area, not in combat (game's own 5 s rule; never block
        -- enemy-flag / proximity spawns, which starved Breakthrough/Frontlines attackers).
        if mate ~= player and mate.soldier and mate.soldier.isAlive and not mate.inVehicle then
            local at = mate.soldier.worldTransform and mate.soldier.worldTransform.trans
            if not at or Game:IsOutsideCombatArea(at, player.teamId) then
                -- Skip teammates outside the combat area (prevents instant deserter spawns).
            elseif Perception.InCombat(mate.id) then
                Stats.Add("squadSpawnSkippedInCombat")
            elseif not ashoreOnly or ashore(at, ashoreOnly) then
                table.insert(mates, mate)
            end
        end
    end
    -- atArmed (Rush, an own armed MCOM): the living squadmate nearest one of the team's own armed MCOMs (within 80 m of it),
    -- as a player deploys on the one at the MCOM the moment it is armed. None that close: nil (the usual spawn).
    if atArmed then
        local best, bestDistance = nil, math.huge
        for _, mate in ipairs(mates) do
            if mate.soldier.isAlive then
                local at = mate.soldier.worldTransform.trans
                local armed = Mcoms.NearestArmedOwn(player.teamId, at, 80)
                    or (GameMode.IsAirborne() and Airborne.ThreatenedGunNear(at, 80))
                    or (GameMode.IsAirborne() and atArmed == "anyGun" and Airborne.LiveGunNear(at, 80))
                local d = armed and math.sqrt((armed.position.x - at.x) ^ 2 + (armed.position.z - at.z) ^ 2) or math.huge
                if d < bestDistance then
                    best, bestDistance = mate, d
                end
            end
        end
        if not best then
            return nil
        end
        mates = { best }
    end
    -- Rush: one of the two teammates nearest a live objective first, as a player would - the HQ is far behind the sector.
    local first = nil
    if nearObjective and #mates > 1 then
        local byDistance = {}
        for _, mate in ipairs(mates) do
            table.insert(byDistance, { mate = mate, distance = liveMcomDistance(mate.soldier.worldTransform.trans) })
        end
        table.sort(byDistance, function(a, b) return a.distance < b.distance end)
        if byDistance[1].distance < math.huge then
            first = byDistance[math.random(math.min(2, #byDistance))].mate
            Stats.Add("rushSquadSpawnsNearObjective")
        end
    end
    -- Drop teammates currently swimming/submerged or trapped in a NavMesh dead-end (prevents spawning squadmates
    -- into flooded pits or turning a long-stuck teammate into a corner spawn-magnet).
    for i = #mates, 1, -1 do
        local mPos = mates[i].soldier and mates[i].soldier.worldTransform and mates[i].soldier.worldTransform.trans
        if not mPos or Water.InWater(mPos.x, mPos.y, mPos.z) then
            table.remove(mates, i)
        elseif Navigator.IsTrapped and Navigator.IsTrapped(mates[i].id) then
            Stats.Add("squadSpawnSkippedTrapped")
            table.remove(mates, i)
        end
    end
    if #mates == 0 then
        return nil
    end
    -- A spot in rings of 2 / 3 / 4 m round one squadmate: nobody within 1.2 m, a clear line from its chest (else bots
    -- land behind walls), real ground height via raycast, navmesh within 0.8 m up / 0.6 m across, 1.8 m headroom.
    local mate = first or mates[math.random(#mates)]
    if first then
        local fPos = first.soldier and first.soldier.worldTransform and first.soldier.worldTransform.trans
        if not fPos or Water.InWater(fPos.x, fPos.y, fPos.z) or (Navigator.IsTrapped and Navigator.IsTrapped(first.id)) then
            mate = mates[math.random(#mates)]
        end
    end
    local transform = mate.soldier.worldTransform
    local at = transform.trans
    local occupied = {}
    for _, entry in ipairs(PlayerManager:GetSoldierSnapshot()) do
        table.insert(occupied, entry.position)
    end
    local chest = at + vector.create(0, 1.3, 0)
    local startAngle = math.random() * 2 * math.pi
    for ring = 0, 2 do
        local radius = 2 + ring
        for i = 0, 7 do
            local angle = startAngle + 0.785398 * i
            local x, z = at.x + math.cos(angle) * radius, at.z + math.sin(angle) * radius
            local crowded = false
            for _, p in ipairs(occupied) do
                crowded = crowded or (p.x - x) ^ 2 + (p.z - z) ^ 2 < 1.2 * 1.2
            end
            if not crowded then
                local wall = RaycastManager:RaycastHits(OBSTACLE_FLAGS, chest, vector.create(x, at.y + 1.3, z), SEGMENT_REACH)
                local groundHit = wall == false
                    and RaycastManager:Raycast(vector.create(x, at.y + 1.3, z), vector.create(x, at.y - 2.0, z), OBSTACLE_FLAGS, SEGMENT_REACH)
                    or nil
                local groundY = groundHit and groundHit.position.y or nil
                local spot = groundY and NavMesh:Snap(vector.create(x, groundY, z)) or nil
                if spot and math.abs(spot.y - at.y) <= 0.8 and math.abs(spot.y - groundY) <= 0.6
                    and (spot.x - x) ^ 2 + (spot.z - z) ^ 2 <= 0.6 * 0.6 and not Water.IsDeep(spot) then
                    local spawnY = math.max(spot.y, groundY) + 0.3
                    if RaycastManager:RaycastHits(OBSTACLE_FLAGS, vector.create(x, spawnY, z), vector.create(x, spawnY + 1.8, z), PROBE_REACH) == false then
                        -- Always place above both the physical ground hit and navmesh (never use stale mate at.y on slopes/stairs).
                        transform.trans = vector.create(x, spawnY, z)
                        return transform, mate.name
                    end
                end
            end
        end
    end
    Stats.Add("squadSpawnNoSpot")
    return nil
end

-- Where a bot spawns, in this order:
--  - squad spawn: a coin flip once the team holds a flag (always allowed in sector modes); never for first-sector defenders;
--  - flag spawn (when the coin missed): a random held flag via its own spawner, else (not Rush) a placed spot near it;
--  - neither, the team holding a flag: beside any teammate;
--  - else the team's own spawn points through the engine, each in turn.
-- Returns the transform (nil when the engine already spawned the soldier, spawned = true) and where it is.
local refusedBeacons = {} -- beacon id -> Clock.now until which it is skipped
-- The spawn points with no crewed enemy armour within 80 m and fewer than 2 enemy soldiers within 40 m - all of them
-- when every one is under fire. HQs are never dropped: the game protects them.
local function notUnderFire(points, teamId)
    local safe, enemies = {}, Perception.Alive()
    for _, p in ipairs(points) do
        local danger = false
        if p.position and not p.hq then
            for _, v in ipairs(Vehicles.List()) do
                danger = danger or (v.armour and v.crewTeam ~= 0 and v.crewTeam ~= teamId
                    and (v.position.x - p.position.x) ^ 2 + (v.position.z - p.position.z) ^ 2 < 80 * 80)
            end
            local near = 0
            for _, e in ipairs(enemies) do
                if e.team ~= teamId and (e.position.x - p.position.x) ^ 2 + (e.position.z - p.position.z) ^ 2 < 40 * 40 then
                    near += 1
                end
            end
            danger = danger or near >= 2
        end
        if not danger then
            table.insert(safe, p)
        end
    end
    if #safe > 0 and #safe < #points then
        Stats.Add("flagSpawnsAvoided")
        return safe
    end
    return points
end

local function spawnTransform(bot)
    local player = bot.player
    local teamId = player.teamId
    bot.shipBorneAt = nil -- (set below for a spawn on the HQ ships: Driving's swim ashore)
    bot._pendingSpawnBoat = nil
    -- Airborne's attackers have no ground spawn: they deploy into the transport planes (Objectives/Airborne.lua).
    if GameMode.IsAirborne() then
        local spawned, why = Airborne.SpawnAttacker(bot)
        if spawned then
            return nil, "a paratroop plane", true
        elseif spawned == false then
            Log.Limited("no plane spawn", string.format("%s: no plane spawn - %s", bot.name, tostring(why)))
            return nil
        end
    end
    local flags = {}
    local points, why, others = spawnPoints(teamId)
    for _, point in ipairs(points) do
        if not point.hq then
            table.insert(flags, point)
        end
    end
    local sectorMode = GameMode.HasSectors()
    local firstSectorDefender = Sectors.IsFirstSectorDefender(teamId)
    -- A defender whose own MCOM (or Airborne gun) is armed deploys on the squadmate nearest it, so it can reach the
    -- fuse in time - the HQ is too far. Not first-sector defenders: theirs are the flags.
    if GameMode.HasPlantObjectives() and not firstSectorDefender then
        local ownArmed = false
        for _, m in ipairs(Mcoms.List()) do
            ownArmed = ownArmed or (m.ownerTeam == teamId and Mcoms.IsArmed(m, teamId))
        end
        -- (Airborne: a gun a bomb is coming for counts too.)
        ownArmed = ownArmed or (GameMode.IsAirborne() and teamId ~= Mcoms.Teams() and Airborne.AnyThreatened())
        -- (Airborne's defenders: beside the squadmate nearest any live gun, every spawn - not only once one is threatened.)
        local airborneDefender = GameMode.IsAirborne() and teamId ~= Mcoms.Teams()
        if ownArmed or airborneDefender then
            local transform, mate = besideTeammate(player, true, (airborneDefender and not ownArmed) and "anyGun" or true) -- (own squad only, as a player deploys)
            if transform then
                Stats.Add("spawnsAtArmedMcom")
                Log.Limited("armed spawn", string.format("%s deploys beside %s at its armed %s", bot.name, tostring(mate), GameMode.ObjectiveName()))
                return transform, "beside teammate " .. tostring(mate) .. " at the armed " .. GameMode.ObjectiveName()
            end
        end
    end
    -- A team on its HQ ships with no flag yet: always on a squadmate who got ashore (else every life starts with a long
    -- boat ride or swim). None ashore: the ships, and the bot is marked for Driving's swim. Sector modes too.
    local shipBorne = #flags == 0 and hqAfloat(teamId, points)
    if shipBorne then
        bot.shipBorneAt = Clock.now
    end
    if shipBorne and player.squadId ~= 0 then
        -- (The HQ's own spawn spots - its spawner entity stands 80-150 m from the decks they are on.)
        local hqs = {}
        for _, point in ipairs(points) do
            if point.hq then
                for _, spot in ipairs(point.spots or {}) do
                    table.insert(hqs, spot.trans)
                end
                if point.position then
                    table.insert(hqs, point.position)
                end
            end
        end
        local transform, mate = besideTeammate(player, true, nil, hqs)
        if transform then
            bot.shipBorneAt = nil
            Stats.Add("squadSpawnsAshore")
            Log.Limited("ashore spawn", string.format("%s deploys beside %s, who got ashore", bot.name, tostring(mate)))
            return transform, "beside squadmate " .. tostring(mate) .. " ashore"
        end
    end
    if shipBorne then
        local boatV, boatSeat = Driving.PickSpawnBoat(teamId)
        if boatV and boatSeat ~= nil then
            bot._pendingSpawnBoat = { v = boatV, seat = boatSeat }
        end
    end
    local squadSpawn = not firstSectorDefender and (#flags > 0 or sectorMode) and math.random() < Config.SquadSpawnChance
    local flagSpawn = not squadSpawn and #flags > 0 and (sectorMode or math.random(0, #flags) ~= 0)
    -- A squad spawn may go into the free gunner seat of a squadmate bot's plane in the air (the deploy screen offers a
    -- squad's vehicles) - the game's own spawn-on-vehicle decides.
    if squadSpawn and player.squadId ~= 0 then
        local plane = Flying.GunnerSeatPlane(player)
        if plane then
            local result = player:SpawnOnVehicle(plane)
            Log.Limited("plane seat spawn", string.format("%s deploys into a seat of its squadmate's %s -> %d", bot.name,
                tostring(plane.controllableType):match("[^/]+$") or "?", result))
            if result == 0 then
                Stats.Add("spawnsInPlaneSeat")
                return nil, "a gunner seat of a squadmate's plane", true
            end
            Stats.Add("planeSeatSpawnRefused")
            Flying.GunnerSeatRefused(plane)
        end
    end
    if squadSpawn and player.squadId ~= 0 then
        -- A squad spawn may go on a squadmate's (or its own) beacon; the game's deploy applies its rules (0 = spawned).
        -- A beacon the game refused is skipped for 30 s.
        for _, beacon in ipairs(Vehicles.Beacons()) do
            local creator = beacon.creator
            local left = beacon.entity.isValid and beacon.entity.mobileSpawnsLeft
            if creator and creator.teamId == teamId and creator.squadId == player.squadId and left and left ~= 0
                and Clock.now >= (refusedBeacons[beacon.id] or 0) then
                local result = player:SpawnOnVehicle(beacon.entity)
                Log.Limited("beacon spawn", string.format("%s deploys on %s's spawn beacon at [%.0f, %.0f] (%d left) -> %d%s", bot.name,
                    tostring(creator.name), beacon.position.x, beacon.position.z, left, result,
                    result == 0 and "" or " (4 squad/team, 6 combat area, 9 none left / not yet)"))
                if result == 0 then
                    Stats.Add("spawnsOnBeacon")
                    return nil, "beacon of " .. tostring(creator.name), true
                end
                Stats.Add("beaconSpawnRefused")
                refusedBeacons[beacon.id] = Clock.now + 30
                break
            end
        end
    end
    if squadSpawn then
        local transform, mate = besideTeammate(player, true)
        if transform then
            Stats.Add("spawnsOnSquadmate")
            return transform, "beside squadmate " .. tostring(mate)
        end
    end
    if flagSpawn then
        flags = notUnderFire(flags, teamId)
        local point = flags[math.random(#flags)]
        local result = nativeSpawn(player, { point })
        if result == 0 then
            Stats.Add("spawnsOnFlag")
            return nil, "flag " .. point.name .. " (the flag's own spawn point)", true
        end
        Stats.Add("nativeFlagSpawnRefused")
        Log.Limited("native flag refused", string.format("%s: native flag spawn at %s -> result %d - placing near the flag instead",
            bot.name, point.name, result))
        local transform = not GameMode.IsRush() and nearFlag(flags[math.random(#flags)], others)
        if transform then
            Stats.Add("spawnsNearFlag")
            return transform, "near a captured flag"
        end
    end
    if #flags > 0 and not flagSpawn and not firstSectorDefender then
        local transform, mate = besideTeammate(player, false)
        if transform then
            Stats.Add("spawnsOnTeammate")
            return transform, "beside teammate " .. tostring(mate)
        end
    end
    -- No capture point gives the team a spot: the level's own team spawners (modes that spawn without flags).
    local teamSpawn = false
    if #points == 0 then
        points = teamSpawners(teamId)
        teamSpawn = #points > 0
    end
    if #points > 0 then
        -- (The danger check here too, or this rotation spawns bots on the flags it kept them off.)
        local result = nativeSpawn(player, teamSpawn and points or notUnderFire(points, teamId))
        if result == 0 then
            Stats.Add(teamSpawn and "spawnsAtTeamSpawner" or "spawnsAtSpawnPoint")
            return nil, teamSpawn and "a team spawner (no capture point)" or "a team spawn point", true
        end
        Stats.Add("nativeSpawnRefused")
        Log.Limited("native refused", string.format("%s: no team spawn point took the spawn (%d point(s), last result %d)",
            bot.name, #points, result))
        return nil
    end
    Log.Limited("no spawn spots team " .. teamId, string.format("team %d: no usable spawn spot among %d capture point(s): %s", teamId,
        #why, #why > 0 and table.concat(why, "; ") or "none found"))
    return nil
end

-- Not on top of another soldier (the game reuses a few spawn spots): within 1.2 m of one, the first free spot on rings
-- of 1.5 / 3 / 4.5 m. selfId: the bot's own player id, once its soldier is in the world (a native spawn).
local function awayFromOthers(transform, selfId)
    local at = transform.trans
    local others = {}
    for _, entry in ipairs(PlayerManager:GetSoldierSnapshot()) do
        if entry.id ~= selfId and math.abs(entry.position.y - at.y) < 2.0 then
            table.insert(others, entry.position)
        end
    end
    local function crowded(x, z)
        for _, p in ipairs(others) do
            if (p.x - x) ^ 2 + (p.z - z) ^ 2 < 1.2 * 1.2 then
                return true
            end
        end
        return false
    end
    if not crowded(at.x, at.z) then
        return transform
    end
    local chest = vector.create(at.x, at.y + 1.2, at.z)
    for ring = 1, 3 do
        local radius = 1.5 * ring
        for i = 0, 7 do
            local angle = 0.785398 * i + 0.3 * ring
            local x, z = at.x + math.cos(angle) * radius, at.z + math.sin(angle) * radius
            if not crowded(x, z) then
                -- Require clear line of sight from chest, real physical ground within +-1.0 m, dry surface, and headroom
                -- so separating a crowded spawn never pushes a soldier through a tunnel wall or below a rising floor/stairs.
                local wall = RaycastManager:RaycastHits(OBSTACLE_FLAGS, chest, vector.create(x, at.y + 1.2, z), SEGMENT_REACH)
                local groundHit = wall == false
                    and RaycastManager:Raycast(vector.create(x, at.y + 1.5, z), vector.create(x, at.y - 2.0, z), OBSTACLE_FLAGS, SEGMENT_REACH)
                    or nil
                local groundY = groundHit and groundHit.position.y or nil
                if groundY and math.abs(groundY - at.y) <= 1.0 and not Water.IsDeep(vector.create(x, groundY, z)) then
                    local spawnY = groundY + 0.25
                    if RaycastManager:RaycastHits(OBSTACLE_FLAGS, vector.create(x, spawnY, z), vector.create(x, spawnY + 1.8, z), PROBE_REACH) == false then
                        transform.trans = vector.create(x, spawnY, z)
                        Stats.Add("spawnsSeparated")
                        return transform
                    end
                end
            end
        end
    end
    Stats.Add("spawnsCrowded")
    return transform
end

-- Spawns the bot with its kit and a random loadout. True when it has a living soldier afterwards.
-- Each step is timed for TEST PERF (spawnKit / spawnSpot / ...), with a line for a spawn over SLOW_SPAWN_MS.
local SLOW_SPAWN_MS = 20
local spawnSteps = {}
local function step(name, start)
    local now = os.clock()
    Perf.Stop(name, start)
    table.insert(spawnSteps, string.format("%s %.1f", name, (now - start) * 1000))
    return now
end

function BotSpawner.Spawn(bot)
    table.clear(spawnSteps)
    local began = os.clock()
    local ok = BotSpawner.SpawnSteps(bot)
    local total = (os.clock() - began) * 1000
    if total > SLOW_SPAWN_MS then
        Stats.Add("slowSpawns")
        Log.Limited("slow spawn", string.format("%s: spawn took %.1f ms (%s)%s", bot.name, total, table.concat(spawnSteps, ", "),
            ok and "" or " - failed"))
    end
    return ok
end

function BotSpawner.SpawnSteps(bot)
    local mark = os.clock()
    -- A class every deploy, so the mix follows the team as bots die.
    local kitOk = BotSpawner.SelectKit(bot)
    mark = step("spawnKit", mark)
    if not kitOk then
        return false
    end
    local transform, where, spawned = spawnTransform(bot)
    mark = step("spawnSpot", mark)
    if spawned then
        local soldier = bot.player.soldier
        if not soldier then
            Log.Limited("spawn failed", bot.name .. ": native spawn reported 0 but the player has no soldier")
            return false
        end
        local before = soldier.worldTransform
        local x, z = before.trans.x, before.trans.z
        transform = awayFromOthers(before, bot.player.id)
        -- (Not a soldier seated by its deploy - a paratroop plane's: the seat holds it.)
        if not bot.player.inVehicle and (transform.trans.x ~= x or transform.trans.z ~= z) then
            soldier:SetPosition(transform.trans)
        end
        mark = step("spawnPlace", mark)
    elseif not transform then
        Log.Limited("no spawn", bot.name .. ": no spawn spot for team " .. bot.player.teamId .. " and no living human to spawn beside")
        return false
    else
        transform = awayFromOthers(transform)
        local soldier = bot.player:CreateSoldier(nil, transform)
        if not soldier or not bot.player:SpawnSoldierAt(soldier, transform, CharacterPoseType.CharacterPoseType_Stand) then
            Log.Limited("spawn failed", bot.name .. ": CreateSoldier / SpawnSoldierAt failed")
            return false
        end
        mark = step("spawnCreate", mark)
    end
    local loadout, summary, names = randomLoadout(bot.kit, bot.kitClass)
    bot.player.soldier:ApplyCustomization(loadout)
    bot.loadoutNames = names
    mark = step("spawnLoadout", mark)
    bot:ResetLife()
    local pendingBoat = bot._pendingSpawnBoat
    bot._pendingSpawnBoat = nil
    if pendingBoat then
        if Driving.AttachSpawnBoat(bot, pendingBoat.v, pendingBoat.seat) then
            where = string.format("%s (seat %d)", (pendingBoat.v.type or "?"):match("[^/]+$") or "boat", pendingBoat.seat)
        end
    end
    step("spawnReset", mark)
    Stats.Add("spawns")
    -- Per team: each spawn after the first costs the team a ticket (a revive doesn't) - with the round-end line, how fast
    -- the attackers spend theirs.
    Stats.Add("spawnsTeam" .. tostring(bot.player.teamId))
    local at = transform.trans
    Stats.Add("spawnClass_team" .. bot.player.teamId .. "_" .. tostring(bot.kitClass))
    Log.Limited("spawned", string.format("%s spawned on team %d at %s [%.1f, %.1f, %.1f] as %s with [%s]", bot.name,
        bot.player.teamId, where, at.x, at.y, at.z, tostring(bot.kit.KitId), summary))
    return true
end

return BotSpawner
