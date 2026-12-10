-- Logs the soldier navmesh as a height map for the trails page (Config.NavMapExport), spread over ticks: one
-- "NAVMAP row <z> x0 <x> step <m> <cells>" line per row, "." no navmesh, else a height letter ("A" = base, one per `per` m).
-- "auto": the objectives' area padded 200 m on a 2 m grid, base 30 m under the lowest objective, 2 m letters.
-- A table { x0, x1, z0, z1, step, y } is a fixed area (base 50 m, 1 m letters).

local Config = require('../Shared/Config')
local Log = require('Log')
local Mcoms = require('Objectives/Mcoms')
local Points = require('Objectives/Points')

local NavMapExport = {}

local SNAPS_PER_TICK = 800
local RAYS_PER_TICK = 400
local BLOCK_FROM = 2.2 -- (under a 2.5-3 m ceiling, so a room's ceiling isn't an obstacle)
local BLOCK_MIN = 0.4  -- (over a step or a kerb the navmesh smooths)
local BLOCK_MARK_RADIUS = 1.0 -- (a 2 m cell's own circle)
local LETTERS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
local AUTO_PAD = 200
local AUTO_STEP = 2
local STATIC_FLAGS = bit32.bor(RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

local job = nil
local isBlockedLevel = nil -- cached per level (cleared on Reset)

-- Levels (part of the level path) whose blocked cells become path obstacles: rubble and bricked-up doors the navmesh
-- leaves out, which halved stucks there. Blocked-cell scanning runs on these even with Config.NavMapExport off.
local BLOCKED_LEVELS = { "MP_Devastation" }

local function blockedLevel()
    if isBlockedLevel == nil then
        local raw = Game:GetMapName()
        if not raw or raw == "" then
            return false
        end
        local level = tostring(raw)
        isBlockedLevel = false
        for _, part in ipairs(BLOCKED_LEVELS) do
            if level:find(part, 1, true) then
                isBlockedLevel = true
                break
            end
        end
    end
    return isBlockedLevel
end

function NavMapExport.Reset()
    job = nil
    isBlockedLevel = nil
end

-- The "auto" area from the level's objectives, or nil while none are known yet.
local function autoArea()
    -- (Rush levels ship two spare, never-armed MCOM interactions near the world origin; left out.)
    local function spare(p)
        return p.y < 3 and math.abs(p.z + 105.6) < 2 and p.x > -3 and p.x < 11
    end
    local all = {}
    for _, m in ipairs(Mcoms.List()) do
        if not spare(m.position) then
            table.insert(all, m.position)
        end
    end
    if #all == 0 then
        for _, p in ipairs(Points.List()) do
            table.insert(all, p.position)
        end
    end
    if #all == 0 then
        return nil
    end
    -- Objectives more than 400 m from the median one are left out (stray ones would stretch the area and height base).
    local xs, zs = {}, {}
    for _, p in ipairs(all) do
        table.insert(xs, p.x)
        table.insert(zs, p.z)
    end
    table.sort(xs)
    table.sort(zs)
    local mx, mz = xs[(#xs + 1) // 2], zs[(#zs + 1) // 2]
    local spots = {}
    for _, p in ipairs(all) do
        if (p.x - mx) ^ 2 + (p.z - mz) ^ 2 < 400 * 400 then
            table.insert(spots, p)
        end
    end
    if #spots == 0 then
        spots = all
    end
    local x0, x1, z0, z1, ySum, yMin = 1e9, -1e9, 1e9, -1e9, 0, 1e9
    for _, p in ipairs(spots) do
        x0, x1, z0, z1 = math.min(x0, p.x), math.max(x1, p.x), math.min(z0, p.z), math.max(z1, p.z)
        ySum += p.y
        yMin = math.min(yMin, p.y)
    end
    local function snap(v)
        return math.floor(v / AUTO_STEP + 0.5) * AUTO_STEP
    end
    return { x0 = snap(x0 - AUTO_PAD), x1 = snap(x1 + AUTO_PAD), z0 = snap(z0 - AUTO_PAD), z1 = snap(z1 + AUTO_PAD),
        step = AUTO_STEP, y = math.floor(ySum / #spots + 0.5), base = math.floor(yMin - 30), per = 2 }
end

function NavMapExport.Update()
    local rawSetting = Config.NavMapExport
    local exportEnabled = rawSetting == "auto" or rawSetting == true or type(rawSetting) == "table"
    local blocked = blockedLevel()
    if not exportEnabled and not blocked then
        return
    end
    local setting = exportEnabled and (rawSetting == true and "auto" or rawSetting) or "auto"
    if job and exportEnabled and not job.export then
        -- Export was enabled while or after the silent blocked-cell scan ran: run the full export now.
        job = nil
    end
    if not job then
        if not NavMesh:IsAvailable() then
            return
        end
        local area = setting == "auto" and autoArea() or setting
        if type(area) ~= "table" then
            return -- (auto: the objectives aren't read yet)
        end
        area.base, area.per = area.base or 50, area.per or 1
        job = { area = area, z = area.z1, x = area.x0, row = {}, done = false, rows = 0, walk = {}, export = exportEnabled }
        if job.export then
            Log.Info(string.format("NAVMAP start: x %d..%d, z %d..%d, step %g m, query height %d, base %d per %g", area.x0, area.x1,
                area.z0, area.z1, area.step, area.y, area.base, area.per))
        end
    end
    if job.done then
        -- Second pass, the top surface (roofs, terrain): a ray down at each grid point, from 150 m over the query height
        -- to 80 m under it; "SURFACE row ..." lines in the same letters ("." no hit). Skipped when only marking blocked cells.
        local s = job.surface
        if not s then
            if not job.export then
                s = { done = true }
                job.surface = s
            else
                s = { z = job.area.z1, x = job.area.x0, row = {}, rows = 0 }
                job.surface = s
                Log.Info("SURFACE start")
            end
        end
        if s.done then
            -- Third pass, solid things on walkable navmesh: a ray down from BLOCK_FROM m over each walkable cell's floor;
            -- a hit more than BLOCK_MIN m over it is an obstacle. "BLOCKED x,z x,z ..." lines, 150 cells each.
            local b = job.blocked
            if not b then
                b = { i = 1, found = {}, total = 0, cells = {} }
                job.blocked = b
                if job.export then
                    Log.Info(string.format("BLOCKED start: %d walkable cells", #job.walk))
                end
            end
            if b.done then
                return
            end
            for _ = 1, RAYS_PER_TICK do
                local p = job.walk[b.i]
                if not p then
                    if job.export then
                        if #b.found > 0 then
                            Log.Info("BLOCKED " .. table.concat(b.found, " "))
                        end
                        Log.Info(string.format("BLOCKED done: %d of %d walkable cells blocked", b.total, #job.walk))
                    end
                    b.done = true
                    job.walk = nil
                    -- On BLOCKED_LEVELS every blocked cell becomes a soft path cost for the round, not a hard block.
                    if blocked then
                        for _, cell in ipairs(b.cells) do
                            NavMesh:MarkObstacle(cell, BLOCK_MARK_RADIUS, 100000)
                        end
                        Log.Info(string.format("BLOCKED marked: %d cells are path obstacles on %s", #b.cells,
                            tostring(Game:GetMapName())))
                    end
                    b.cells = nil
                    return
                end
                b.i += 1
                local hit = RaycastManager:Raycast(vector.create(p.x, p.y + BLOCK_FROM, p.z), vector.create(p.x, p.y + 0.1, p.z), STATIC_FLAGS)
                if hit and hit.position.y > p.y + BLOCK_MIN then
                    table.insert(b.cells, p)
                    b.total += 1
                    if job.export then
                        table.insert(b.found, string.format("%d,%d", math.floor(p.x + 0.5), math.floor(p.z + 0.5)))
                        if #b.found >= 150 then
                            Log.Info("BLOCKED " .. table.concat(b.found, " "))
                            b.found = {}
                        end
                    end
                end
            end
            return
        end
        local area = job.area
        local top, bottom = area.y + 150, area.y - 80
        for _ = 1, RAYS_PER_TICK do
            local hit = RaycastManager:Raycast(vector.create(s.x, top, s.z), vector.create(s.x, bottom, s.z), STATIC_FLAGS)
            local char = "."
            if hit then
                local level = math.clamp(math.floor((hit.position.y - area.base) / area.per + 0.5), 0, #LETTERS - 1)
                char = string.sub(LETTERS, level + 1, level + 1)
            end
            table.insert(s.row, char)
            s.x += area.step
            if s.x > area.x1 then
                Log.Info(string.format("SURFACE row %g x0 %d step %g %s", s.z, area.x0, area.step, table.concat(s.row)))
                s.rows += 1
                s.row, s.x = {}, area.x0
                s.z -= area.step
                if s.z < area.z0 then
                    s.done = true
                    Log.Info(string.format("SURFACE done: %d rows", s.rows))
                    return
                end
            end
        end
        return
    end
    local area = job.area
    local budget = SNAPS_PER_TICK
    while budget > 0 do
        local query = vector.create(job.x, area.y, job.z)
        local onMesh = NavMesh:Snap(query)
        local char = "."
        if onMesh and math.sqrt((onMesh.x - job.x) ^ 2 + (onMesh.z - job.z) ^ 2) <= 0.5 then
            if job.export then
                local level = math.clamp(math.floor((onMesh.y - area.base) / area.per + 0.5), 0, #LETTERS - 1)
                char = string.sub(LETTERS, level + 1, level + 1)
            end
            table.insert(job.walk, onMesh) -- (the blocked-spot pass's cells, with their exact floor height)
        end
        if job.export then
            table.insert(job.row, char)
        end
        budget -= 1
        job.x += area.step
        if job.x > area.x1 then
            if job.export then
                Log.Info(string.format("NAVMAP row %g x0 %d step %g %s", job.z, area.x0, area.step, table.concat(job.row)))
                job.row = {}
            end
            job.rows += 1
            job.x = area.x0
            job.z -= area.step
            if job.z < area.z0 then
                job.done = true
                if job.export then
                    Log.Info(string.format("NAVMAP done: %d rows", job.rows))
                end
                return
            end
        end
    end
end

return NavMapExport
