-- The collections whose books get a row of their own ("From your collections"), kept in KOReader's settings (`settings` is G_reader_settings,
-- or any object with readSetting / saveSetting / delSetting). No KOReader in here.
local Collections = {}

local KEY = "afterword_collections"                -- { [collection name] = true }
local OLD_ONE = "afterword_collection"             -- before: the one collection to suggest from; now one of the chosen
local OLD_SKIPPED = "afterword_skipped_collections" -- before: collections to never suggest from; dropped (a collection is shown or not)

-- The chosen collections, { [name] = true }. Settings from before are carried over once.
function Collections.chosen(settings)
    local set = settings:readSetting(KEY)
    set = type(set) == "table" and set or {}
    local old = settings:readSetting(OLD_ONE)
    if type(old) == "string" and old ~= "" then
        set[old] = true
        settings:saveSetting(KEY, set)
    end
    if old ~= nil then settings:delSetting(OLD_ONE) end
    if settings:readSetting(OLD_SKIPPED) ~= nil then settings:delSetting(OLD_SKIPPED) end
    return set
end

function Collections.set(settings, name, on)
    local set = Collections.chosen(settings)
    set[name] = on and true or nil
    if next(set) then settings:saveSetting(KEY, set) else settings:delSetting(KEY) end
end

-- The names of the chosen ones, in alphabetical order.
function Collections.names(settings)
    local names = {}
    for name in pairs(Collections.chosen(settings)) do names[#names + 1] = name end
    table.sort(names, function(a, b) return a:lower() < b:lower() end)
    return names
end

return Collections
