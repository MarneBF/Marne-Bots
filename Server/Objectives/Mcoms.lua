-- BF1 (MARNE) stand-in for TONGA's Objectives/Mcoms.lua, of which the ported navigation reads only Mcoms.List(): the
-- objectives a path must not get wall marks near (Navigator's nearObjective). BF1's objectives here are capture points.

local Clock = require('../Clock')

local Mcoms = {}

local REFRESH = 10.0
local list = {}
local refreshAt = -math.huge

-- Every capture point on the level: { position, destroyed = false }, refreshed every 10 s.
function Mcoms.List()
    if Clock.now < refreshAt then
        return list
    end
    refreshAt = Clock.now + REFRESH
    local found = {}
    local iterator = EntityManager:GetIterator("ServerCapturePointEntity")
    local entity = iterator:Next()
    while entity do
        local transform = entity.transform
        if transform then
            table.insert(found, { position = transform.trans, destroyed = false })
        end
        entity = iterator:Next()
    end
    list = found
    return list
end

function Mcoms.Reset()
    list, refreshAt = {}, -math.huge
end

return Mcoms
