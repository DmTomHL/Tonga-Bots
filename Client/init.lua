-- Client side: tells the server this player is in the game, so the bots start counting them.
-- Off (plugin.json ClientFiles) until TONGA sends client scripts; the server uses Player:LevelLoaded instead.

Events:Subscribe("Client:EnteredIngame", function()
    NetEvents:Send("TongaBots:Loaded")
end)
