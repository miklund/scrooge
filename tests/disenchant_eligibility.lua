-- Run from the repository root with Lua: lua tests/disenchant_eligibility.lua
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

SlashCmdList, ScroogeDB, ScroogeLog = {}, {}, {}
date = os.date
function GetTime() return 0 end
function UnitGUID() return "player" end
C_Item = {
  GetItemInfo = function(link)
    return "Gear", link, 2, 10, 1, "", "", 1, "INVTYPE_RANGEDRIGHT", "", 100, 2, 19
  end,
}
C_AuctionHouse = {
  GetNumItemSearchResults = function() return 1 end,
  GetItemSearchResultInfo = function(key)
    return { itemLink = "item:" .. key.itemID, auctionID = key.itemID, quantity = 1, buyoutAmount = 1 }
  end,
}
local bagItems = {}
C_Container = {
  GetContainerNumSlots = function(bag) return bag == 0 and #bagItems or 0 end,
  GetContainerItemInfo = function(_, slot) return { hyperlink = "item:" .. bagItems[slot] } end,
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
local process = upvalue(tick, "processItemResults")
local addDisenchantDeal = upvalue(process, "addDisenchantDeal")
local deEntries = upvalue(addDisenchantDeal, "deEntries")
local deals = upvalue(upvalue(process, "addDeal"), "deals")

for _, id in ipairs({ 11287, 11288, 11289, 11290, 247789, 249385, 20406, 260806 }) do
  assert(not deEntries("item:" .. id), "non-disenchantable item was accepted: " .. id)
end
assert(deEntries("item:12345"), "ordinary wands should not be excluded")

ds.matPrice, ds.matBrowse, ds.searched = { [10940] = 100, [10938] = 100 }, {}, 0
for _, id in ipairs({ 11287, 12345 }) do
  ds.cur = { entry = { id = id, key = { itemID = id }, vendor = 100 } }
  process()
end
assert(#deals.de == 1 and deals.de[1].itemId == 12345, "only the disenchantable wand should appear")
assert(#deals.buyout == 2, "disenchant exclusions must not hide vendor buyouts")

local deCmd = upvalue(SlashCmdList.SCROOGE, "deCmd")
local refreshNext = upvalue(deCmd.run, "refreshNext")
local findNext = upvalue(refreshNext, "findNext")
bagItems = { 11287, 12345 }
local item, count = findNext()
assert(count == 1 and item.id == 12345, "the bag action must skip the excluded wand")
