local T = dofile((debug.getinfo(1, "S").source:match("^@(.*)/[^/]+$") or ".") .. "/helper.lua")
local Collections = require("afterword/collections")

print("collections")

local function fake(initial)
    local data = initial or {}
    return {
        readSetting = function(_, k) return data[k] end,
        saveSetting = function(_, k, v) data[k] = v end,
        delSetting = function(_, k) data[k] = nil end,
        data = data,
    }
end

T.test("switching collections on and off, in alphabetical order", function()
    local s = fake()
    Collections.set(s, "Zebra", true); Collections.set(s, "apple", true)
    T.eq(table.concat(Collections.names(s), ","), "apple,Zebra")
    Collections.set(s, "Zebra", false)
    T.eq(table.concat(Collections.names(s), ","), "apple")
    Collections.set(s, "apple", false)
    T.eq(s.data.afterword_collections, nil)
end)
T.test("the one collection of before is carried over, and skipped ones are forgotten", function()
    local s = fake({ afterword_collection = "To read", afterword_skipped_collections = { Cookbooks = true } })
    T.eq(table.concat(Collections.names(s), ","), "To read")
    T.eq(s.data.afterword_collection, nil)
    T.eq(s.data.afterword_skipped_collections, nil)
    T.eq(s.data.afterword_collections["To read"], true)
end)
