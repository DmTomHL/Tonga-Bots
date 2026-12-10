-- Shot tracer (TEST AIM): traces each round along the gun's shoot space with its muzzle speed and gravity against the
-- target's position on arrival, and reports per range bucket how far rounds pass high/low and right/left, and hit rates.
-- A consistent offset is the aim math, a wide spread is added error or recoil, few hits with no offset is gun spread.

local Clock = require('../Clock')
local Log = require('../Log')
local Perception = require('Perception')

local ShotTracer = {}

local RANGES = { "Under15", "15to40", "40to80", "Over80" }
local RANGE_NAMES = { Under15 = "<15 m", ["15to40"] = "15-40 m", ["40to80"] = "40-80 m", Over80 = ">80 m" }
local MAX_SAMPLES = 4000 -- per sample list, per bucket

local shots = {}   -- shooter id -> { shot, ... } in firing order
local buckets = {}
local sampleLogs = 0
local earlyHits = {} -- shooter id -> { count, at }: hits that came before their round was recorded

local function newBucket()
    return { rounds = 0, hits = 0, traced = 0, targetGone = 0, untraced = 0, firstRounds = 0, firstHits = 0, laterRounds = 0,
        laterHits = 0, stillRounds = 0, stillHits = 0, movingRounds = 0, movingHits = 0, walkingRounds = 0, walkingHits = 0,
        addedSum = 0, addedN = 0, vertical = {}, lateral = {}, verticalFirst = {}, verticalLater = {}, leadN = 0, leadSum = 0 }
end

function ShotTracer.Reset()
    shots, buckets, sampleLogs, earlyHits = {}, {}, 0, {}
    for _, name in ipairs(RANGES) do
        buckets[name] = newBucket()
    end
end
ShotTracer.Reset()

local function addSample(list, value)
    if #list < MAX_SAMPLES then
        table.insert(list, value)
    end
end

-- Rounds just left bot's gun at target (a snapshot entry). gun: this tick's shoot space { muzzle, forward } or nil
-- (untraced); speed / gravity: the gun's projectile (m/s, m/s^2); addedError: the aim error in effect (metres at range).
function ShotTracer.Record(bot, target, distance, rounds, firstOfBurst, gun, speed, gravity, addedError, shooterMoving)
    local id = bot.player.id
    local list = shots[id]
    if not list then
        list = {}
        shots[id] = list
    end
    if #list > 64 then
        table.remove(list, 1)
    end
    local f = gun and gun.forward
    local length = f and math.sqrt(f.x * f.x + f.y * f.y + f.z * f.z) or 0
    local early = earlyHits[id]
    local earlyCount = (early and Clock.now - early.at <= 0.25) and math.min(early.count, rounds) or 0
    earlyHits[id] = nil
    table.insert(list, {
        targetId = target.id, targetAt = target.position, targetPose = target.pose or 0, rounds = rounds, hits = earlyCount,
        distance = distance, firedAt = Clock.now, flight = distance / math.max(speed, 1), muzzle = gun and gun.muzzle,
        speed = speed, gravity = gravity,
        forward = length > 1e-3 and vector.create(f.x / length, f.y / length, f.z / length) or nil,
        firstOfBurst = firstOfBurst, addedError = addedError, shooterMoving = shooterMoving, resolved = false,
    })
end

-- A server-accepted bullet hit by shooter id now: the round due about now (later rounds fly longer, so the window
-- widens with the flight time), else nothing (it landed in the tick it left - the next recorded round takes it).
function ShotTracer.OnHit(shooterId)
    local list = shots[shooterId]
    if list then
        local best, bestGap, bestWindow = nil, math.huge, 0
        for _, shot in ipairs(list) do
            if shot.hits < shot.rounds then
                local gap = math.abs(Clock.now - (shot.firedAt + shot.flight))
                if gap < bestGap then
                    best, bestGap, bestWindow = shot, gap, 0.1 + shot.flight * 0.5
                end
            end
        end
        if best and bestGap < bestWindow then
            best.hits += 1
            return
        end
    end
    -- No round due now (or no shots recorded yet): at close range the hit can land before the round is recorded,
    -- so the next recorded round takes it.
    local early = earlyHits[shooterId]
    if not early or Clock.now - early.at > 0.25 then
        early = { count = 0, at = Clock.now }
        earlyHits[shooterId] = early
    end
    early.count += 1
    early.at = Clock.now
end

-- Where the round was when it reached the target (by the target's snapshot position then). False if the target is gone.
-- Keeps newly downed targets whose position is still valid so lethal hits aren't discarded as targetGone.
local function resolve(shot)
    local entry = Perception.Last(shot.targetId)
    if not entry or not entry.position or not shot.muzzle or not shot.forward then
        return false
    end
    local now = entry.position
    local elapsed = math.max(Clock.now - shot.firedAt, 1e-3)
    if vector.magnitude(now - shot.targetAt) > 20 * math.max(elapsed, 0.1) + 2 then
        return false
    end
    local vel = (now - shot.targetAt) / elapsed
    shot.targetMoving = math.sqrt(vel.x * vel.x + vel.z * vel.z) > 1
    local horizontalSpeed = shot.speed * math.max(math.sqrt(shot.forward.x ^ 2 + shot.forward.z ^ 2), 0.05)
    local pose = entry.manDown and (shot.targetPose or 0) or entry.pose
    local t, chest = shot.flight, nil
    for _ = 1, 2 do
        chest = shot.targetAt + vel * t + vector.create(0, Perception.ChestHeight(pose), 0)
        t = math.sqrt((chest.x - shot.muzzle.x) ^ 2 + (chest.z - shot.muzzle.z) ^ 2) / horizontalSpeed
    end
    local bullet = shot.muzzle + shot.forward * (shot.speed * t) - vector.create(0, 0.5 * shot.gravity * t * t, 0)
    local lx, lz = chest.x - shot.muzzle.x, chest.z - shot.muzzle.z
    local ll = math.max(math.sqrt(lx * lx + lz * lz), 1e-3)
    local rx, rz = lz / ll, -lx / ll
    shot.vertical = bullet.y - chest.y
    shot.lateral = (bullet.x - chest.x) * rx + (bullet.z - chest.z) * rz
    local across = vel.x * rx + vel.z * rz
    shot.crossing = math.abs(across) > 1
    shot.lead = shot.crossing and (across > 0 and shot.lateral or -shot.lateral) or 0
    return true
end

local function fold(shot)
    local b = buckets[Perception.RangeBucket(shot.distance)]
    local hits = math.min(shot.hits, shot.rounds)
    b.rounds += shot.rounds
    b.hits += hits
    if shot.firstOfBurst then
        b.firstRounds += shot.rounds
        b.firstHits += hits
    else
        b.laterRounds += shot.rounds
        b.laterHits += hits
    end
    if shot.shooterMoving then
        b.walkingRounds += shot.rounds
        b.walkingHits += hits
    end
    b.addedSum += shot.addedError
    b.addedN += 1
    if not shot.muzzle then
        b.untraced += 1
        return
    end
    if not shot.resolvedOk then
        b.targetGone += 1
        return
    end
    if shot.targetMoving then
        b.movingRounds += shot.rounds
        b.movingHits += hits
    else
        b.stillRounds += shot.rounds
        b.stillHits += hits
    end
    b.traced += 1
    addSample(b.vertical, shot.vertical)
    addSample(b.lateral, shot.lateral)
    addSample(shot.firstOfBurst and b.verticalFirst or b.verticalLater, shot.vertical)
    if shot.crossing then
        b.leadN += 1
        b.leadSum += shot.lead
    end
end

-- Each tick: resolve rounds whose flight time is up, fold them once a hit can no longer arrive (0.5 s after).
function ShotTracer.Update()
    for id, list in pairs(shots) do
        local i = 1
        while i <= #list do
            local shot = list[i]
            local arrive = shot.firedAt + shot.flight
            if not shot.resolved and Clock.now >= arrive then
                shot.resolved = true
                shot.resolvedOk = resolve(shot)
            end
            if Clock.now < arrive + 0.5 then
                i += 1
            else
                if sampleLogs < 40 and shot.resolvedOk then
                    sampleLogs += 1
                    Log.Info(string.format("AimTrace: %d round(s) at %.1f m - %s, round passed %.2f m %s, %.2f m %s%s | %s, target %s, shooter %s, our added error %.2f m",
                        shot.rounds, shot.distance, shot.hits > 0 and "HIT" or "miss", math.abs(shot.vertical), shot.vertical >= 0 and "high" or "low",
                        math.abs(shot.lateral), shot.lateral >= 0 and "right" or "left",
                        shot.crossing and string.format(", %s the crossing target by %.2f m", shot.lead >= 0 and "ahead of" or "behind", math.abs(shot.lead)) or "",
                        shot.firstOfBurst and "first of burst" or "follow-up", shot.targetMoving and "moving" or "still",
                        shot.shooterMoving and "moving" or "still", shot.addedError))
                end
                fold(shot)
                table.remove(list, i)
            end
        end
        if #list == 0 then
            shots[id] = nil
        end
    end
end

local function pct(hits, rounds)
    return rounds > 0 and 100 * hits / rounds or 0
end

local function quartiles(samples)
    if #samples == 0 then
        return "n/a"
    end
    local sorted = table.clone(samples)
    table.sort(sorted)
    local function at(q)
        return sorted[math.floor(q * (#sorted - 1)) + 1]
    end
    return string.format("%.2f [%.2f .. %.2f]", at(0.5), at(0.25), at(0.75))
end

-- The TEST AIM line (with every TEST SUMMARY).
function ShotTracer.Report()
    local parts = {}
    for _, name in ipairs(RANGES) do
        local b = buckets[name]
        local line = string.format("%s: %d/%d hit (%.1f%%), %d traced", RANGE_NAMES[name], b.hits, b.rounds, pct(b.hits, b.rounds), b.traced)
        if b.traced > 0 then
            line = line .. string.format(" | high/low median %s m: first round %s, follow-ups %s | right/left median %s m",
                quartiles(b.vertical), quartiles(b.verticalFirst), quartiles(b.verticalLater), quartiles(b.lateral))
        end
        if b.leadN > 0 then
            line = line .. string.format(" | crossing targets (%d): %.2f m ahead", b.leadN, b.leadSum / b.leadN)
        end
        line = line .. string.format(" | first round %.1f%% (%d), follow-ups %.1f%% | target still %.1f%% (%d), moving %.1f%% | shooter moving %.1f%% (%d) | our added error %.2f m | target gone %d, untraced %d",
            pct(b.firstHits, b.firstRounds), b.firstRounds, pct(b.laterHits, b.laterRounds), pct(b.stillHits, b.stillRounds), b.stillRounds,
            pct(b.movingHits, b.movingRounds), pct(b.walkingHits, b.walkingRounds), b.walkingRounds,
            b.addedN > 0 and b.addedSum / b.addedN or 0, b.targetGone, b.untraced)
        table.insert(parts, line)
    end
    Log.Info("TEST AIM: " .. table.concat(parts, " || "))
end

return ShotTracer
