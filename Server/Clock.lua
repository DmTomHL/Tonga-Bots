-- Game time in seconds since the plugin loaded, advanced by BotManager once per simulation tick (so it stops with
-- the game and follows its tick rate, unlike a wall clock).

local Clock = {
    now = 0.0,
}

local tickRate = nil -- the server's ticks per second, once read

function Clock.Advance(deltaTime)
    Clock.now += deltaTime
end

-- The server's simulation ticks per second (Game:GetTickrate), read once: it doesn't change while the server runs.
function Clock.TickRate()
    tickRate = tickRate or Game:GetTickrate()
    return tickRate
end

return Clock
