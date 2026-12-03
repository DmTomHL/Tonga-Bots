-- Window test for a dedicated server (Config.WindowTest, no humans): every 25 s a bot is put in front of a window and
-- sent past it; 12 s later it logs whether the bot vaulted through, went round, or didn't cross. Sides alternate, as
-- the window data doesn't say which side is indoors.

local Config = require('../Shared/Config')
local Log = require('Log')
local Stats = require('Stats')
local BotManager = require('BotManager')
local Navigator = require('Movement/Navigator')
local Windows = require('Movement/Windows')

local WindowTest = {}

local START_DISTANCE = 1.5
local GOAL_DISTANCE = 9.0 -- (10.5 m from the start: over the Navigator's 8 m, so it plans a path)
local INTERVAL = 25.0
local DURATION = 12.0

local timer = INTERVAL
local running = nil -- { bot, window, start, goal, side, startedAt, vaultsBefore, previousOrder, elapsed }
local nextWindow = 1
local side = 1

function WindowTest.Reset()
    timer = INTERVAL
    running = nil
    nextWindow = 1
end

-- Signed distance of `p` past the window's plane, along (dx, dz).
local function past(p, window, dx, dz)
    return (p.x - window.position.x) * dx + (p.z - window.position.z) * dz
end

local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- What the straight line from start to goal meets: at sill height (0.9 m) and chest height (1.5 m) above the start.
-- "window" = the sill blocks and the chest passes (a wall with an opening: the shape BFV's soldiers vault through).
local function shapeOf(start, goal)
    local function blocked(height)
        local from, to = start + vector.create(0, height, 0), goal + vector.create(0, height, 0)
        return RaycastManager:Raycast(from, to, OBSTACLE_FLAGS) ~= nil
    end
    local sill, chest = blocked(0.9), blocked(1.5)
    return sill and not chest and "window" or not sill and not chest and "open" or sill and chest and "wall" or "chest-high only"
end

local function finish(test)
    local bot = test.bot
    local soldier = bot:Soldier()
    local at = soldier and soldier.worldTransform.trans
    local dx, dz = test.dx, test.dz
    local crossed = at and past(at, test.window, dx, dz) > 0.5
    local nearWindow = at and math.sqrt((at.x - test.window.position.x) ^ 2 + (at.z - test.window.position.z) ^ 2)
    local windowVaults = (bot.windowVaults or 0) - test.windowVaultsBefore
    local vaults = (bot.vaults or 0) - test.vaultsBefore
    local result = not at and "died" or crossed and (windowVaults > 0 and "OUT THROUGH THE WINDOW" or "across another way") or "not across"
    Stats.Add("windowTests")
    Stats.Add("windowTest_" .. result:gsub("%s", ""))
    Log.Info(string.format("window test: %s at window [%.1f, %.1f, %.1f] (side %d, line through it: %s) -> %s; now %s, %.1f m past the window plane, %.1f m from it; this bot %d vault(s), %d at a window, %.1f m walked, path %d waypoint(s)",
        bot.name, test.window.position.x, test.window.position.y, test.window.position.z, test.side, test.shape, result,
        at and string.format("[%.1f, %.1f, %.1f]", at.x, at.y, at.z) or "-", at and past(at, test.window, dx, dz) or 0,
        nearWindow or 0, vaults, windowVaults, test.walked, bot.nav and #bot.nav.path or 0))
    bot.passive = false
    bot.order = test.previousOrder
    Navigator.Reset(bot)
end

-- Once per simulation tick.
function WindowTest.Update(deltaTime)
    if not Config.WindowTest then
        return
    end
    if running then
        running.elapsed += deltaTime
        -- How far the bot actually walked (a detour round the house walks far more than the 7.5 m straight through).
        local soldier = running.bot:IsValid() and running.bot:Soldier()
        if soldier then
            local at = soldier.worldTransform.trans
            if running.last then
                running.walked += math.sqrt((at.x - running.last.x) ^ 2 + (at.z - running.last.z) ^ 2)
            end
            running.last = at
        end
        if running.elapsed >= DURATION or not running.bot:IsValid() then
            if running.bot:IsValid() then
                finish(running)
            end
            running = nil
        end
        return
    end
    timer -= deltaTime
    if timer > 0 then
        return
    end
    timer = INTERVAL
    if BotManager.HumanPresent() then
        return
    end
    local windows = Windows.All()
    local bots = BotManager.GetBots()
    if #windows == 0 or #bots == 0 then
        return
    end
    -- A random window with navmesh on both sides, at most 8 tries a round.
    for _ = 1, 8 do
        local window = windows[math.random(#windows)]
        nextWindow += 1
        side = -side
        local dx, dz = window.fx * side, window.fz * side
        local p = window.position
        local start = NavMesh:Snap(vector.create(p.x - dx * START_DISTANCE, p.y, p.z - dz * START_DISTANCE))
        local goal = NavMesh:Snap(vector.create(p.x + dx * GOAL_DISTANCE, p.y, p.z + dz * GOAL_DISTANCE))
        -- The window must lie between the snapped ends (a snap can land behind it).
        if start and goal and math.abs(start.y - p.y) < 2.5 and math.abs(goal.y - p.y) < 3 and Windows.Across(start, goal) then
            -- A living bot, a different one each time, whose combat area has both ends (outside it the game kills it).
            for k = 1, #bots do
                local bot = bots[(nextWindow + k) % #bots + 1]
                local soldier = bot:Soldier()
                local team = bot.player.teamId
                if soldier and not Game:IsOutsideCombatArea(start, team) and not Game:IsOutsideCombatArea(goal, team) then
                    running = {
                        bot = bot, window = window, dx = dx, dz = dz, side = side, elapsed = 0.0, walked = 0.0, last = nil,
                        vaultsBefore = bot.vaults or 0, windowVaultsBefore = bot.windowVaults or 0,
                        previousOrder = bot.order, shape = shapeOf(start, goal),
                    }
                    soldier:SetPosition(start + vector.create(0, 0.2, 0))
                    Navigator.Reset(bot)
                    bot.steer.progressMark = nil
                    bot.passive = true
                    bot.order = { kind = "goto", position = goal }
                    Log.Info(string.format("window test: %s put at [%.1f, %.1f, %.1f], %.1f m in front of the window at [%.1f, %.1f, %.1f], sent %.1f m past it to [%.1f, %.1f, %.1f]",
                        bot.name, start.x, start.y, start.z, START_DISTANCE, p.x, p.y, p.z, GOAL_DISTANCE, goal.x, goal.y, goal.z))
                    return
                end
            end
            return
        end
    end
end

return WindowTest
