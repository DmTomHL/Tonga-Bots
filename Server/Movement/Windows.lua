-- The level's vaultable windows: VaultModifierVolumeEntity boxes (type VaultWindow / VaultWindowBasic) the size of the
-- opening, forward = vault direction, minus those inside a VaultDisable box. The game vaults the nearest one ahead
-- within 1.7 m of height when facing within MaxApproachAngle of its forward and two rays (to it, 1 m past) are clear.

local Log = require('../Log')
local Clock = require('../Clock')

local Windows = {}

local REFRESH = 5.0

local windows = {}  -- { position, fx, fz }
local refreshTimer = 0.0
local reported = false
-- Windows don't move: scanned every 5 s until two scans find the same count (level streamed in), then never again -
-- a scan of a few thousand volumes can take 100+ ms.
local lastCount = -1
local settled = false
-- The windows by 10 m cell ("x:z" -> list), so a lookup reads a few cells, not thousands of windows.
local CELL = 10.0
local grid = {}
-- Windows a bot tried and failed to get through (glass that didn't break, a ledge it couldn't land on): key -> until.
local failedUntil = {}

local function cellKey(cx, cz)
    return cx .. ":" .. cz
end

local function keyOf(window)
    return string.format("%.1f:%.1f:%.1f", window.position.x, window.position.y, window.position.z)
end

-- Every window whose cell lies within `radius` of (x, z).
local function nearby(x, z, radius)
    local out = {}
    for cx = math.floor((x - radius) / CELL), math.floor((x + radius) / CELL) do
        for cz = math.floor((z - radius) / CELL), math.floor((z + radius) / CELL) do
            local cell = grid[cellKey(cx, cz)]
            if cell then
                for _, window in ipairs(cell) do
                    table.insert(out, window)
                end
            end
        end
    end
    return out
end

function Windows.Reset()
    windows = {}
    grid = {}
    failedUntil = {}
    refreshTimer = 0.0
    reported = false
    lastCount = -1
    settled = false
end

-- VaultWindow (1) or VaultWindowBasic (2), however the reflected enum reads.
local function isWindowType(value)
    if type(value) == "number" then
        return value == 1 or value == 2
    end
    return string.find(tostring(value), "Window") ~= nil
end

-- VaultDisable (0): the game skips every window inside one of these.
local function isDisableType(value)
    if type(value) == "number" then
        return value == 0
    end
    return string.find(tostring(value), "Disable") ~= nil
end

-- Whether `p` is inside a VaultDisable box (Dimensions are full sizes along right / up / forward).
local function insideBox(box, p)
    local d = p - box.trans
    local function along(axis, size)
        return math.abs(d.x * axis.x + d.y * axis.y + d.z * axis.z) <= size * 0.5
    end
    return along(box.right, box.size.x) and along(box.up, box.size.y) and along(box.forward, box.size.z)
end

function Windows.Update(deltaTime)
    refreshTimer -= deltaTime
    if settled or refreshTimer > 0 then
        return
    end
    refreshTimer = REFRESH
    local found, disables, volumes = {}, {}, 0
    local iterator = EntityManager:GetIterator("ServerVaultModifierVolumeEntity")
    local entity = iterator:Next()
    while entity do
        volumes += 1
        local data = entity.data
        local transform = entity.transform
        if transform and data and data:Is("VaultModifierVolumeEntityData") then
            local volume = VaultModifierVolumeEntityData(data)
            if volume.Enabled ~= false and isWindowType(volume.ModifierType) then
                local forward = transform.forward
                local length = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
                if length > 1e-3 then
                    -- The game's limits: facing within MaxApproachAngle of the window's forward (either way), centre
                    -- within Dimensions.x of the soldier's facing line (less at an angle).
                    table.insert(found, {
                        position = transform.trans, fx = forward.x / length, fz = forward.z / length,
                        width = volume.Dimensions.x, depth = volume.Dimensions.z, cosMax = math.cos(math.rad(volume.MaxApproachAngle)),
                    })
                end
            elseif volume.Enabled ~= false and isDisableType(volume.ModifierType) then
                table.insert(disables, { trans = transform.trans, right = transform.right, up = transform.up,
                    forward = transform.forward, size = volume.Dimensions })
            end
        end
        entity = iterator:Next()
    end
    -- Each box in every 10 m cell its bounding circle touches, so a window only tests the boxes near it.
    -- (Boxes over 50 m across go in one list every window tests.)
    local boxCells, bigBoxes = {}, {}
    for _, box in ipairs(disables) do
        local radius = 0.5 * math.sqrt(box.size.x ^ 2 + box.size.y ^ 2 + box.size.z ^ 2)
        local p = box.trans
        if radius > 25 then
            table.insert(bigBoxes, box)
            continue
        end
        for cx = math.floor((p.x - radius) / CELL), math.floor((p.x + radius) / CELL) do
            for cz = math.floor((p.z - radius) / CELL), math.floor((p.z + radius) / CELL) do
                local key = cellKey(cx, cz)
                boxCells[key] = boxCells[key] or {}
                table.insert(boxCells[key], box)
            end
        end
    end
    local list, disabled = {}, 0
    for _, window in ipairs(found) do
        local blocked = false
        local p = window.position
        for _, box in ipairs(boxCells[cellKey(math.floor(p.x / CELL), math.floor(p.z / CELL))] or {}) do
            if insideBox(box, p) then
                blocked = true
                break
            end
        end
        if not blocked then
            for _, box in ipairs(bigBoxes) do
                if insideBox(box, p) then
                    blocked = true
                    break
                end
            end
        end
        if blocked then
            disabled += 1
        else
            table.insert(list, window)
        end
    end
    windows = list
    grid = {}
    for _, window in ipairs(list) do
        local key = cellKey(math.floor(window.position.x / CELL), math.floor(window.position.z / CELL))
        grid[key] = grid[key] or {}
        table.insert(grid[key], window)
    end
    settled = volumes > 0 and volumes == lastCount
    lastCount = volumes
    if settled and not reported then
        reported = true
        Log.Info(string.format("windows: %d vault volume(s) on this level, %d of them windows (%d more inside a VaultDisable volume, left out), %d VaultDisable",
            volumes, #list, disabled, #disables))
    end
end

-- Every window volume found on this level: { position, fx, fz } (fx, fz: its vault direction).
function Windows.All()
    return windows
end

-- A window on the line from `from` to `to` (feet heights), facing along it, 0.3-2.2 m up, not failed in the last 60 s.
-- Returns the opening point (at `from`'s height), the window's vault normal oriented toward `to`, the key and the window; or nil.
function Windows.Across(from, to)
    local dx, dz = to.x - from.x, to.z - from.z
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 1.5 then
        return nil
    end
    dx, dz = dx / length, dz / length
    local now = Clock.now
    local best, bestAlong, bestDot = nil, math.huge, 0.0
    for _, window in ipairs(nearby((from.x + to.x) * 0.5, (from.z + to.z) * 0.5, length * 0.5 + 2)) do
        local p = window.position
        local ox, oz = p.x - from.x, p.z - from.z
        local along = ox * dx + oz * dz
        local aside = math.abs(ox * dz - oz * dx)
        local rise = p.y - from.y
        local dot = window.fx * dx + window.fz * dz
        local minCos = math.max(0.6, window.cosMax or 0.6)
        if along > 0.5 and along < length - 0.5 and aside < 1.2 and rise > 0.3 and rise < 2.2
            and math.abs(dot) > minCos and (failedUntil[keyOf(window)] or 0) < now and along < bestAlong then
            best, bestAlong, bestDot = window, along, dot
        end
    end
    if not best then
        return nil
    end
    local sign = bestDot >= 0 and 1.0 or -1.0
    return vector.create(best.position.x, from.y, best.position.z), best.fx * sign, best.fz * sign, keyOf(best), best
end

-- For test logs: why Windows.Across found nothing, described for the window nearest the line's middle.
function Windows.Explain(from, to)
    local dx, dz = to.x - from.x, to.z - from.z
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 1e-3 then
        return "no line"
    end
    dx, dz = dx / length, dz / length
    local mx, mz = (from.x + to.x) * 0.5, (from.z + to.z) * 0.5
    local nearest, nearestDistance = nil, math.huge
    for _, window in ipairs(nearby(mx, mz, length * 0.5 + 4)) do
        local d = math.sqrt((window.position.x - mx) ^ 2 + (window.position.z - mz) ^ 2)
        if d < nearestDistance then
            nearest, nearestDistance = window, d
        end
    end
    if not nearest then
        return "no window near the line"
    end
    local p = nearest.position
    local ox, oz = p.x - from.x, p.z - from.z
    return string.format("nearest window [%.1f, %.1f, %.1f]: along %.1f of %.1f m, aside %.1f m, %.1f m above the feet, direction match %.2f%s",
        p.x, p.y, p.z, ox * dx + oz * dz, length, math.abs(ox * dz - oz * dx), p.y - from.y, math.abs(nearest.fx * dx + nearest.fz * dz),
        (failedUntil[keyOf(nearest)] or 0) >= Clock.now and ", marked failed" or "")
end

-- A bot couldn't get through window `key` (or over a low obstacle, keyed "vault:x:z"): left out for 60 s.
function Windows.MarkFailed(key)
    failedUntil[key] = Clock.now + 60
end

function Windows.IsFailed(key)
    return (failedUntil[key] or 0) >= Clock.now
end

return Windows
