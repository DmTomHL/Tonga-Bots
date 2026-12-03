-- The level's recorded routes as points (Shared/RecordedRoutes.lua, from RouteRecorder walks), for Routes (following them).

local RecordedRouteData = require('../../Shared/RecordedRoutes')

local RoutePoints = {}

-- The level's and mode's routes - { name, points = { vector }, along = { metres from the start } } - built once a level.
local cacheKey, cached = nil, {}
function RoutePoints.Level()
    local level, mode = Game:GetMapName(), Game:GetGameMode()
    local key = tostring(level) .. "|" .. tostring(mode)
    if key ~= cacheKey then
        cacheKey, cached = key, {}
        local byMode = RecordedRouteData[level or ""]
        for _, route in ipairs(byMode and byMode[mode or ""] or {}) do
            local points, along = {}, {}
            for i, p in ipairs(route.points) do
                local point = vector.create(p[1], p[2], p[3])
                table.insert(points, point)
                along[i] = i == 1 and 0 or along[i - 1] + vector.magnitude(point - points[i - 1])
            end
            table.insert(cached, { name = route.name, points = points, along = along })
        end
    end
    return cached
end

return RoutePoints
