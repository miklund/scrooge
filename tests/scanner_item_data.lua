-- Run from the repository root with Lua: lua tests/scanner_item_data.lua
local frames = {}
local function frame()
  local f = { scripts = {} }
  return setmetatable(f, { __index = function(_, name)
    if name == "SetScript" then return function(self, event, fn) self.scripts[event] = fn end end
    if name == "CreateFontString" then return function() return frame() end end
    return function() end
  end })
end
function CreateFrame()
  local f = frame()
  frames[#frames + 1] = f
  return f
end
SlashCmdList = {}
ScroogeDB, ScroogeLog = {}, {}
date = os.date
local now, loaded, classes, messages = 0, {}, {}, {}
function GetTime() return now end
function GetMoney() return 10000 end
function UnitGUID() return "player" end
function print(message) messages[#messages + 1] = message end
C_Item = {
  GetItemInfo = function(link)
    local id = tonumber(link:match("item:(%d+)"))
    if loaded[id] then return "item", link, 2, 10, 1, "", "", 1, "", "", 100, classes[id] or 4 end
  end,
  RequestLoadItemDataByID = function() end,
}
C_AuctionHouse = {
  MakeItemKey = function(id) return { itemID = id } end,
  GetItemCommodityStatus = function() return 0 end,
  SendSearchQuery = function() end,
  GetNumItemSearchResults = function() return 1 end,
  GetItemSearchResultInfo = function()
    return { itemLink = "item:1", auctionID = 1, quantity = 1, minBid = 5, buyoutAmount = 10 }
  end,
}

dofile("Scrooge.lua")
local function upvalue(fn, wanted)
  for i = 1, math.huge do
    local name, value = debug.getupvalue(fn, i)
    if not name then break end
    if name == wanted then return value end
  end
  error("missing upvalue: " .. wanted)
end
local tick = upvalue(frames[#frames].scripts.OnUpdate, "dsTick")
local ds = upvalue(tick, "ds")
local vendorCache = upvalue(upvalue(tick, "vendorById"), "vendorCache")
local processResults = upvalue(tick, "processItemResults")
local deals = upvalue(upvalue(processResults, "addDeal"), "deals")

local function reset(count)
  for key in pairs(ds) do ds[key] = nil end
  for key in pairs(vendorCache) do vendorCache[key] = nil end
  loaded, classes, messages, now = {}, {}, {}, 0
  ds.phase, ds.waitStart, ds.lastItemProgress, ds.nextCheck = "itemdata", 0, 0, 0
  ds.results, ds.matPrice, ds.matBrowse, ds.skipped, ds.searched = {}, {}, {}, 0, 0
  for id = 1, count do
    ds.results[id] = { itemKey = { itemID = id }, minPrice = 10 }
  end
end

reset(2)
tick()
now = 9
tick()
assert(ds.phase == "itemdata", "cold data should not be discarded after eight seconds")
now, loaded[1] = 20, true
tick()
now = 40
tick()
assert(ds.phase == "itemdata", "progress should extend the idle deadline")
now, loaded[2] = 45, true
tick()
assert(ds.phase == "search" and ds.skipped == 0, "late-loaded items should enter the scan")
assert(ds.queue[#ds.queue - 1].id == 1 and ds.queue[#ds.queue].id == 2 or
  ds.queue[#ds.queue - 1].id == 2 and ds.queue[#ds.queue].id == 1)
tick()
assert(ds.status:match("enchanting material"), "material searches should be identified")
ds.cur = { entry = ds.queue[#ds.queue] }
processResults()
assert(#deals.bid == 1 and #deals.buyout == 1, "late-loaded items should produce deals")

reset(1)
tick()
now = 30
tick()
assert(ds.phase == "search" and ds.skipped == 1, "stalled data should not block the scan indefinitely")
assert(messages[1] and messages[1]:match("1 item groups still have uncached data"), "missing timeout warning")

reset(6)
tick()
for i = 1, 5 do
  now, loaded[i] = i * 20, true
  tick()
end
now = 120
tick()
assert(ds.phase == "search" and ds.skipped == 1, "maximum wait should bound continued progress")
assert(messages[1] and messages[1]:match("uncached data"), "maximum wait should warn")

reset(4)
for i = 1, 4 do loaded[i] = true end
classes[2], classes[4] = 0, 0
ds.results[1].minPrice, ds.results[2].minPrice = 1, 50
ds.results[3].minPrice, ds.results[4].minPrice = 80, 20
ScroogeDB.watch, ScroogeDB.maxSearches = { [3] = true }, 3
tick()
local last = #ds.queue
assert(ds.queue[last - 2].id == 3, "watched items should remain first")
assert(ds.queue[last - 1].id == 4 and ds.queue[last].id == 2,
  "consumables should be prioritized and ordered by price before the search cap")
