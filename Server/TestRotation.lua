-- Test rotation for a dedicated test server: after Config.TestRotationMinutes on a level in Config.TestRotation, the
-- last TEST SUMMARY of that level is logged and the server switches to the next entry (Server:SwitchMap), so one run
-- tests every mode. Only while no human is on the server; the last entry stays loaded.

local Config = require('../Shared/Config')
local Log = require('Log')
local BotManager = require('BotManager')

local TestRotation = {}

local timer = nil

-- The current level's place in the list, or nil.
local function currentIndex()
    local map, mode = Game:GetMapName(), Game:GetGameMode()
    for i, entry in ipairs(Config.TestRotation) do
        if entry[1] == map and entry[2] == mode then
            return i
        end
    end
    return nil
end

-- Level:Loaded: arm the switch when this level is in the list and has a next entry.
function TestRotation.OnLevelLoaded()
    timer = nil
    local index = currentIndex()
    if not index then
        return
    end
    local nextEntry = Config.TestRotation[index + 1]
    if nextEntry then
        timer = Config.TestRotationMinutes * 60
        Log.Info(string.format("test rotation %d/%d: %s %s, next %s %s in %.0f min", index, #Config.TestRotation,
            Game:GetMapName(), Game:GetGameMode(), nextEntry[1], nextEntry[2], Config.TestRotationMinutes))
    else
        Log.Info(string.format("test rotation %d/%d: %s %s, the last entry - staying", index, #Config.TestRotation,
            Game:GetMapName(), Game:GetGameMode()))
    end
end

-- Server:RoundOver: the round ended before the switch - switch now, or the game loads MapList.txt's next level instead.
function TestRotation.OnRoundOver()
    if timer then
        timer = 0
    end
end

function TestRotation.Update(deltaTime)
    if not timer then
        return
    end
    timer -= deltaTime
    if timer > 0 then
        return
    end
    timer = nil
    local human, player = BotManager.HumanPresent()
    if human then
        Log.Info("test rotation stopped: a human (" .. player.name .. ") is on the server")
        return
    end
    local index = currentIndex()
    local nextEntry = index and Config.TestRotation[index + 1]
    if not nextEntry then
        return
    end
    BotManager.LogSummary()
    Log.Info(string.format("test rotation: switching to %s %s", nextEntry[1], nextEntry[2]))
    Server:SwitchMap(nextEntry[1], nextEntry[2])
end

return TestRotation
