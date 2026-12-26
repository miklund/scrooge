-- Scrooge probe build.
-- The client (Interface 16001) uses the modern C_AuctionHouse API, not the legacy
-- QueryAuctionItems/GetAuctionItemInfo. Scanning uses C_AuctionHouse.ReplicateItems().

local MAX_LOG = 2000
local nlog = 0
local ui = {}
local scan = { active = false }
local auctions = {}
local ahShown = false
local ahSession = 0
local pendingBuy
local lastPlace
local lastPlaced
local registered = {}

----------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------

local function money(c)
  if type(c) ~= "number" then return tostring(c) end
  local sign = ""
  if c < 0 then sign = "-"; c = -c end
  local g = math.floor(c / 10000)
  local s = math.floor((c - g * 10000) / 100)
  local cp = c - g * 10000 - s * 100
  local out = {}
  if g > 0 then out[#out + 1] = g .. "g" end
  if s > 0 or (g > 0 and cp > 0) then out[#out + 1] = s .. "s" end
  if cp > 0 or #out == 0 then out[#out + 1] = cp .. "c" end
  return sign .. table.concat(out, " ")
end

local function log(msg)
  msg = tostring(msg)
  if ui.out then ui.out:AddMessage(msg) end
  if type(ScroogeLog) == "table" then
    if nlog >= MAX_LOG then ScroogeLog = {}; nlog = 0 end
    nlog = nlog + 1
    ScroogeLog[nlog] = date("%H:%M:%S") .. " " .. msg
  end
end

local function has(v)
  if v then return "yes" end
  return "NO"
end

local function ahOpen()
  if ahShown then return true end
  return (AuctionHouseFrame and AuctionHouseFrame:IsShown()) or (AuctionFrame and AuctionFrame:IsShown()) or false
end

-- GetItemInfo lives in C_Item on this client; sell price is the 11th return.
local function itemInfo(link)
  if C_Item and C_Item.GetItemInfo then return { C_Item.GetItemInfo(link) } end
  if GetItemInfo then return { GetItemInfo(link) } end
  return nil
end

-- Items some vendors list a sell price for but will not actually buy (e.g. Blinding Powder).
local NO_VENDOR = { [5530] = true }
local CONSUMABLE_CLASS = 0
local REAGENT_CLASS = 5

local function vendorWontBuy(id)
  return id and (NO_VENDOR[id] or (ScroogeDB and ScroogeDB.noVendor and ScroogeDB.noVendor[id])) or false
end

local function vendorPrice(link)
  if not link then return nil end
  local id = tonumber(tostring(link):match("item:(%d+)"))
  if vendorWontBuy(id) then return nil end
  local t = itemInfo(link)
  if t and t[12] == REAGENT_CLASS then return nil end
  return t and t[11]
end

local function nextBid(a)
  if a.bid and a.bid > 0 then return a.bid + (a.minInc or 0) end
  return a.minBid
end

----------------------------------------------------------------------
-- Probes
----------------------------------------------------------------------

local function probeEnvironment()
  log("=== Environment ===")
  local v, b, d, toc = GetBuildInfo()
  log("Build: " .. tostring(v) .. " (" .. tostring(b) .. ", " .. tostring(d) .. ") toc=" .. tostring(toc))
  log("Legacy QueryAuctionItems: " .. has(QueryAuctionItems))
  log("Legacy GetAuctionItemInfo: " .. has(GetAuctionItemInfo))
  log("C_AuctionHouse: " .. has(C_AuctionHouse))
  if C_AuctionHouse then
    local names = { "SendBrowseQuery", "GetBrowseResults", "ReplicateItems", "GetNumReplicateItems",
      "GetReplicateItemInfo", "GetReplicateItemLink", "GetReplicateItemTimeLeft", "SendSearchQuery",
      "GetNumItemSearchResults", "GetItemSearchResultInfo", "PlaceBid", "GetBidInfo",
      "IsThrottledMessageSystemReady", "GetItemCommodityStatus" }
    for _, n in ipairs(names) do log("  C_AuctionHouse." .. n .. ": " .. has(C_AuctionHouse[n])) end
    if C_AuctionHouse.GetNumReplicateItems then
      log("GetNumReplicateItems() now: " .. tostring(C_AuctionHouse.GetNumReplicateItems()))
    end
    if C_AuctionHouse.IsThrottledMessageSystemReady then
      log("IsThrottledMessageSystemReady(): " .. tostring(C_AuctionHouse.IsThrottledMessageSystemReady()))
    end
  end
  log("C_Item.GetItemInfo: " .. has(C_Item and C_Item.GetItemInfo))
  log("AH open (by event flag or frame): " .. has(ahOpen()))
  for name, ok in pairs(registered) do log("Event " .. name .. ": " .. (ok and "registered" or "UNKNOWN")) end
  log("Linen Cloth vendor price (expect 13): " .. tostring(vendorPrice("item:2589:0:0:0")))
end

local function frameCheck()
  log("=== Frame check ===")
  log("ahShown flag (AUCTION_HOUSE_SHOW/CLOSED): " .. tostring(ahShown))
  log("AuctionHouseFrame: " .. has(AuctionHouseFrame) .. ", shown: " .. tostring(AuctionHouseFrame and AuctionHouseFrame:IsShown()))
  log("AuctionFrame: " .. has(AuctionFrame) .. ", shown: " .. tostring(AuctionFrame and AuctionFrame:IsShown()))
end

local function browseOnePage()
  if not ahOpen() then log("Open the auction house first"); return end
  scan = { active = true, kind = "browse", start = GetTime(), waitStart = GetTime() }
  log("Sending SendBrowseQuery (empty search)...")
  C_AuctionHouse.SendBrowseQuery({ searchString = "", sorts = {}, filters = {}, itemClassFilters = {} })
end

local function onBrowseResults()
  local res = C_AuctionHouse.GetBrowseResults()
  log("Browse results: " .. tostring(res and table.getn(res)))
  if res then
    for i = 1, math.min(5, table.getn(res)) do
      local r = res[i]
      local id = r.itemKey and r.itemKey.itemID
      log("  " .. i .. ": itemID=" .. tostring(id) .. " minPrice=" .. tostring(r.minPrice) ..
        " qty=" .. tostring(r.totalQuantity) .. " vendor=" .. tostring(vendorPrice(id and ("item:" .. id))))
    end
  end
  scan.active = false
end

----------------------------------------------------------------------
-- Replicate scan (all auctions at once)
----------------------------------------------------------------------

local function readReplicate(i)
  local r = { C_AuctionHouse.GetReplicateItemInfo(i) }
  local a = { name = r[1], count = r[3], minBid = r[8], minInc = r[9], buyout = r[10],
    bid = r[11], highBidder = r[12], owner = r[14], itemId = r[17] }
  a.link = C_AuctionHouse.GetReplicateItemLink and C_AuctionHouse.GetReplicateItemLink(i)
  if C_AuctionHouse.GetReplicateItemTimeLeft then a.timeLeft = C_AuctionHouse.GetReplicateItemTimeLeft(i) end
  return a
end

local function rank(topN)
  local rows, unknown = {}, 0
  for i = 1, table.getn(auctions) do
    local a = auctions[i]
    local link = a.link or (a.itemId and ("item:" .. a.itemId))
    local vendor = vendorPrice(link)
    local cost = nextBid(a)
    if vendor and cost and a.count then
      local profit = (vendor - cost) * a.count
      rows[table.getn(rows) + 1] = { a = a, profit = profit, vendor = vendor, cost = cost }
    else
      unknown = unknown + 1
      if a.itemId and C_Item and C_Item.RequestLoadItemDataByID and unknown <= 500 then
        C_Item.RequestLoadItemDataByID(a.itemId)
      end
    end
  end
  table.sort(rows, function(x, y) return x.profit > y.profit end)
  local positive = 0
  for i = 1, table.getn(rows) do if rows[i].profit > 0 then positive = positive + 1 end end
  log("=== Ranking: " .. table.getn(rows) .. " priced, " .. unknown .. " without vendor price (uncached), " ..
    positive .. " with next bid < vendor value ===")
  for i = 1, math.min(topN, table.getn(rows)) do
    local r = rows[i]
    log(i .. ". " .. tostring(r.a.name) .. " x" .. tostring(r.a.count) .. " bid " .. money(r.cost) ..
      " vendor " .. money(r.vendor * r.a.count) .. " PROFIT " .. money(r.profit) ..
      " left=" .. tostring(r.a.timeLeft) .. " buyout=" .. money(r.a.buyout))
  end
  if unknown > 0 then log("Press 'Rank results' again in a few seconds to price items that were not cached.") end
end

local function finishReplicate()
  local n = C_AuctionHouse.GetNumReplicateItems() or 0
  auctions = {}
  for i = 0, n - 1 do
    local ok, a = pcall(readReplicate, i)
    if ok and a and a.name then auctions[table.getn(auctions) + 1] = a end
  end
  -- Index base may be 1 on some clients; fall back if 0-based read nothing.
  if table.getn(auctions) == 0 and n > 0 then
    for i = 1, n do
      local ok, a = pcall(readReplicate, i)
      if ok and a and a.name then auctions[table.getn(auctions) + 1] = a end
    end
  end
  log("=== Replicate scan finished ===")
  log("Reported items: " .. n .. ", read: " .. table.getn(auctions) .. ", time: " ..
    string.format("%.1f", GetTime() - scan.start) .. "s")
  scan.active = false
  rank(10)
end

local function startReplicate()
  if scan.active then log("Scan already running"); return end
  if not ahOpen() then log("Open the auction house first"); return end
  scan = { active = true, kind = "replicate", start = GetTime(), waitStart = GetTime(), lastEvent = nil }
  log("Calling ReplicateItems (client may freeze briefly; the server may limit how often this works)...")
  C_AuctionHouse.ReplicateItems()
end

local function onUpdate()
  if not scan.active then return end
  if scan.kind == "replicate" and scan.lastEvent and GetTime() - scan.lastEvent > 2 then
    scan.lastEvent = nil
    local ok, err = pcall(finishReplicate)
    if not ok then log("ERROR: " .. tostring(err)); scan.active = false end
  elseif GetTime() - scan.waitStart > 90 then
    log("Timed out waiting for the auction house")
    scan.active = false
  end
end

local function dumpAuctions(limit)
  local n = table.getn(auctions)
  log("=== Dump: " .. n .. " stored auctions ===")
  if n == 0 then log("No data. Run 'Replicate scan' first."); return end
  local r = { C_AuctionHouse.GetReplicateItemInfo(0) }
  log("Raw GetReplicateItemInfo(0):")
  for i = 1, 19 do log("  [" .. i .. "] " .. tostring(r[i])) end
  for i = 1, math.min(limit, n) do
    local a = auctions[i]
    local v = vendorPrice(a.link or (a.itemId and ("item:" .. a.itemId)))
    log(i .. ": " .. tostring(a.name) .. " x" .. tostring(a.count) .. " minBid=" .. tostring(a.minBid) ..
      " bid=" .. tostring(a.bid) .. " buyout=" .. tostring(a.buyout) .. " owner=" .. tostring(a.owner) ..
      " left=" .. tostring(a.timeLeft) .. " vendor=" .. tostring(v))
  end
end

----------------------------------------------------------------------
-- Deal scanner: browse all item groups, then search each non-commodity item for
-- individual auctions. Commodities have no bids, so only their lowest unit price
-- (from the browse result) is compared with the vendor price.
----------------------------------------------------------------------

local MAX_ROWS = 300
local MAX_MORE_BROWSE = 40
local SEARCH_TIMEOUT = 6
local ITEM_DATA_IDLE_TIMEOUT = 30
local ITEM_DATA_MAX_WAIT = 120
-- Retail rule of thumb: the next bid must be at least 5% above the current bid.
local BID_INCREMENT = 0.05
local deals = { bid = {}, buyout = {}, hot = {}, de = {} }
local ds = { active = false }
local vendorCache = {}
local refreshAll

local function maxSearches()
  return (ScroogeDB and ScroogeDB.maxSearches) or 1000
end

local function vendorById(id)
  local p = vendorCache[id]
  if p ~= nil then return p end
  p = vendorPrice("item:" .. id)
  if p then
    vendorCache[id] = p
  elseif C_Item and C_Item.RequestLoadItemDataByID then
    C_Item.RequestLoadItemDataByID(id)
  end
  return p
end

local function throttleReady()
  local f = C_AuctionHouse.IsThrottledMessageSystemReady
  if f then return f() end
  return true
end

local function setStatus(msg)
  ds.status = msg
  if ui.status then ui.status:SetText(msg) end
end

local timeLeftText = { [0] = "<30m", [1] = "<2h", [2] = "<12h", [3] = "<48h" }
local function fmtTimeLeft(r)
  local s = r.timeLeftSeconds
  if s then
    if s >= 3600 then return math.floor(s / 3600) .. "h" end
    return math.floor(s / 60) .. "m"
  end
  return timeLeftText[r.timeLeft] or "?"
end

local function addDeal(kind, row)
  local list = deals[kind]
  ds.seq = (ds.seq or 0) + 1
  row.seq = ds.seq
  row.session = ahSession
  list[#list + 1] = row
  ui.dirty = true
end

local sortKey, sortAsc

local function sortDeals()
  local function cost(d) return d.price * (d.commodity and 1 or d.qty) end
  -- Best return per copper spent first; deals you cannot afford right now go last.
  local money = GetMoney and GetMoney() or math.huge
  local byProfit = function(a, b)
    if sortKey then
      local va, vb
      if sortKey == "profit" then va, vb = a.profit, b.profit
      else va, vb = a.profit / cost(a), b.profit / cost(b) end
      if va ~= vb then
        if sortAsc then return va < vb end
        return va > vb
      end
      return a.seq < b.seq
    end
    local aa, ab = cost(a) <= money, cost(b) <= money
    if aa ~= ab then return aa end
    local ra, rb = a.profit / cost(a), b.profit / cost(b)
    if ra ~= rb then return ra > rb end
    return a.seq < b.seq
  end
  table.sort(deals.bid, byProfit)
  table.sort(deals.buyout, byProfit)
  table.sort(deals.hot, byProfit)
  table.sort(deals.de, byProfit)
end

local function finishDealScan(msg)
  ds.active = false
  ds.paused = false
  if ui.pauseBtn then ui.pauseBtn:SetText("Pause") end
  setStatus(msg)
  log("=== Deal scan: " .. msg .. " ===")
  ui.dirty = true
end

local function isCommodity(key)
  if not C_AuctionHouse.GetItemCommodityStatus then return false end
  local ok, status = pcall(C_AuctionHouse.GetItemCommodityStatus, key)
  return ok and status == 2
end

local function startDealScan()
  if ds.active then return end
  if not ahOpen() then setStatus("Open the auction house first"); return end
  deals = { bid = {}, buyout = {}, hot = {}, de = {} }
  ds = { active = true, phase = "browse", start = GetTime(), waitStart = GetTime(), moreRequests = 0,
    searched = 0, timeouts = 0, skipped = 0, matPrice = {}, matBrowse = {} }
  ui.dirty = true
  setStatus("Starting...")
  log("=== Deal scan started (max item searches: " .. maxSearches() .. ") ===")
end

local function beginItemData()
  ds.results = C_AuctionHouse.GetBrowseResults() or {}
  ds.phase = "itemdata"
  ds.waitStart = GetTime()
  ds.lastItemProgress = ds.waitStart
  ds.nextCheck = 0
  log("Browse finished: " .. #ds.results .. " item groups")
end

----------------------------------------------------------------------
-- Disenchanting: expected value of the materials an item breaks down into.
-- Tables from https://warcraft.wiki.gg/wiki/Disenchanting_tables (levels up to 200; each row is
-- lo, hi, then triples of material name, probability, average quantity).
----------------------------------------------------------------------
local AH_CUT = 0.05
local MAT_MIN_UNITS = 5 -- materials with fewer listed units are treated as having no reliable market
local DE_SAFETY = 0.8 -- haircut for undercutting, slow sales and prices dropping as you sell several

local M = {
  strange = 10940, soul = 11083, vision = 11137, dream = 11176, illusion = 16204, arcane = 22445, infinite = 34054,
  lmagic = 10938, gmagic = 10939, lastral = 10998, gastral = 11082, lmystic = 11134, gmystic = 11135,
  lnether = 11174, gnether = 11175, leternal = 16202, geternal = 16203, lplanar = 22447, gplanar = 22446,
  lcosmic = 34056, gcosmic = 34055,
  sglimmer = 10978, lglimmer = 11084, sglowing = 11138, lglowing = 11139, sradiant = 11177, lradiant = 11178,
  sbrilliant = 14343, lbrilliant = 14344, sprismatic = 22448, lprismatic = 22449, sdream = 34053, dreamshard = 34052,
  nexus = 20725, void = 22450, abyss = 34057,
}

local function R(lo, hi, ...)
  local row, a = { lo = lo, hi = hi }, { ... }
  for i = 1, #a, 3 do row[#row + 1] = { M[a[i]], a[i + 1], a[i + 2] } end
  return row
end

local DE_ARMOR = {
  R(5, 15, "strange", .8, 1.5, "lmagic", .2, 1.5),
  R(16, 20, "strange", .75, 2.5, "gmagic", .2, 1.5, "sglimmer", .05, 1),
  R(21, 25, "strange", .75, 5, "lastral", .15, 1.5, "sglimmer", .1, 1),
  R(26, 30, "soul", .75, 1.5, "gastral", .2, 1.5, "lglimmer", .05, 1),
  R(31, 35, "soul", .75, 3.5, "lmystic", .2, 1.5, "sglowing", .05, 1),
  R(36, 40, "vision", .75, 1.5, "gmystic", .2, 1.5, "lglowing", .05, 1),
  R(41, 45, "vision", .75, 3.5, "lnether", .2, 1.5, "sradiant", .05, 1),
  R(46, 50, "dream", .75, 1.5, "gnether", .2, 1.5, "lradiant", .05, 1),
  R(51, 55, "dream", .75, 3.5, "leternal", .2, 1.5, "sbrilliant", .05, 1),
  R(56, 60, "illusion", .75, 1.5, "geternal", .2, 1.5, "lbrilliant", .05, 1),
  R(61, 65, "illusion", .75, 3.5, "geternal", .2, 2.5, "lbrilliant", .05, 1),
  R(79, 79, "arcane", .75, 1.5, "lplanar", .22, 1.5, "sprismatic", .03, 1),
  R(80, 99, "arcane", .75, 2.5, "lplanar", .22, 2.5, "sprismatic", .03, 1),
  R(100, 120, "arcane", .75, 3.5, "gplanar", .22, 1.5, "lprismatic", .03, 1),
  R(130, 151, "infinite", .75, 2.5, "lcosmic", .22, 1.5, "sdream", .03, 1),
  R(152, 200, "infinite", .75, 5.5, "gcosmic", .22, 1.5, "dreamshard", .03, 1),
}

local DE_WEAPON = {
  R(6, 15, "strange", .2, 1.5, "lmagic", .8, 1.5),
  R(16, 20, "strange", .2, 2.5, "gmagic", .75, 1.5, "sglimmer", .05, 1),
  R(21, 25, "strange", .15, 5, "lastral", .75, 1.5, "sglimmer", .1, 1),
  R(26, 30, "soul", .2, 1.5, "gastral", .75, 1.5, "lglimmer", .05, 1),
  R(31, 35, "soul", .2, 3.5, "lmystic", .75, 1.5, "sglowing", .05, 1),
  R(36, 40, "vision", .2, 1.5, "gmystic", .75, 1.5, "lglowing", .05, 1),
  R(41, 45, "vision", .2, 3.5, "lnether", .75, 1.5, "sradiant", .05, 1),
  R(46, 50, "dream", .2, 1.5, "gnether", .75, 1.5, "lradiant", .05, 1),
  R(51, 55, "dream", .22, 3.5, "leternal", .75, 1.5, "sbrilliant", .03, 1),
  R(56, 60, "illusion", .22, 1.5, "geternal", .75, 1.5, "lbrilliant", .03, 1),
  R(61, 65, "illusion", .22, 3.5, "geternal", .75, 2.5, "lbrilliant", .03, 1),
  R(80, 99, "arcane", .22, 2.5, "lplanar", .75, 2.5, "sprismatic", .03, 1),
  R(100, 120, "arcane", .22, 3.5, "gplanar", .75, 1.5, "lprismatic", .03, 1),
  R(130, 151, "infinite", .22, 2.5, "lcosmic", .75, 1.5, "sdream", .03, 1),
  R(152, 200, "infinite", .22, 5.5, "gcosmic", .75, 1.5, "dreamshard", .03, 1),
}

local DE_RARE = {
  R(1, 25, "sglimmer", 1, 1), R(26, 30, "lglimmer", 1, 1), R(31, 35, "sglowing", 1, 1),
  R(36, 40, "lglowing", 1, 1), R(41, 45, "sradiant", 1, 1), R(46, 50, "lradiant", 1, 1),
  R(51, 55, "sbrilliant", 1, 1),
  R(56, 65, "lbrilliant", .995, 1, "nexus", .005, 1),
  R(66, 99, "sprismatic", .995, 1, "nexus", .005, 1),
  R(100, 115, "lprismatic", .995, 1, "void", .005, 1),
  R(130, 166, "sdream", 1, 1), R(167, 200, "dreamshard", 1, 1),
}

local DE_EPIC = {
  R(40, 45, "sradiant", 1, 3), R(46, 50, "lradiant", 1, 3), R(51, 55, "sbrilliant", 1, 3),
  R(56, 60, "nexus", 1, 1), R(61, 88, "nexus", 1, 1.5), R(90, 100, "void", 1, 1.5),
  R(105, 164, "void", 1, 5 / 3), R(185, 199, "abyss", 1, 1.5), R(200, 284, "abyss", 1, 1),
}

local DE_MATERIAL_IDS = {}
do
  local seen = {}
  for _, tbl in ipairs({ DE_ARMOR, DE_WEAPON, DE_RARE, DE_EPIC }) do
    for _, row in ipairs(tbl) do
      for _, e in ipairs(row) do
        if not seen[e[1]] then seen[e[1]] = true; DE_MATERIAL_IDS[#DE_MATERIAL_IDS + 1] = e[1] end
      end
    end
  end
end

local function matPriceOf(id)
  local p = ds.matPrice and ds.matPrice[id]
  if p == nil then p = ds.matBrowse and ds.matBrowse[id] end
  return p or 0
end

-- Finds the disenchant table row for an item from its properties. Returns the row, a label for the
-- group it belongs to and a sort key, or nothing when the item cannot be disenchanted or no row covers it.
local function deLookupBy(quality, class, equipLoc, ilvl)
  if class ~= 2 and class ~= 4 then return end
  if equipLoc == "INVTYPE_BODY" or equipLoc == "INVTYPE_TABARD" or equipLoc == "INVTYPE_TRINKET" then return end
  local tbl, name, order
  if quality == 4 then tbl, name, order = DE_EPIC, "Epic", 4
  elseif quality == 3 then tbl, name, order = DE_RARE, "Rare", 3
  elseif quality == 2 then
    if class == 2 then tbl, name, order = DE_WEAPON, "Uncommon weapon", 2
    else tbl, name, order = DE_ARMOR, "Uncommon armor", 1 end
  end
  if not tbl or not ilvl then return end
  for _, row in ipairs(tbl) do
    if ilvl >= row.lo and ilvl <= row.hi then
      -- Epic weapons of item level 76-80 drop 2 crystals two thirds of the time.
      if quality == 4 and class == 2 and ilvl >= 76 and ilvl <= 80 then
        return { lo = 76, hi = 80, { row[1][1], 1, 5 / 3 } }, "Epic weapon 76-80", 5
      end
      return row, name .. " " .. row.lo .. "-" .. row.hi, order
    end
  end
end

-- Returns the list of { materialId, probability, averageQuantity } for gear, or nil if it cannot be disenchanted.
local function deEntries(link)
  local t = itemInfo(link)
  if not t or not t[3] then return end
  local ilvl = t[4]
  if C_Item and C_Item.GetDetailedItemLevelInfo then ilvl = C_Item.GetDetailedItemLevelInfo(link) or ilvl end
  return (deLookupBy(t[3], t[12], t[9], ilvl))
end

local function deValue(entries)
  local total = 0
  for _, e in ipairs(entries) do total = total + e[2] * e[3] * matPriceOf(e[1]) end
  return math.floor(total * DE_SAFETY)
end

-- Items you have bought before. They are searched first so the maxSearches cap never drops them.
local function watchlist()
  if not ScroogeDB.watch then
    ScroogeDB.watch = {}
    for _, e in ipairs(ScroogeDB.ledger or {}) do
      if e.kind ~= "sell" and e.id then ScroogeDB.watch[e.id] = true end
    end
  end
  return ScroogeDB.watch
end

local function buildQueue()
  local queue = {}
  local watch = watchlist()
  local matSet = {}
  for _, id in ipairs(DE_MATERIAL_IDS) do
    matSet[id] = true
    if C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(id) end
  end
  -- Prices from the browse list give a first estimate for ranking gear before the materials are searched.
  for i = 1, #ds.results do
    local r = ds.results[i]
    local id = r.itemKey and r.itemKey.itemID
    if id and matSet[id] and (r.minPrice or 0) > 0 then ds.matBrowse[id] = r.minPrice end
  end
  local money = GetMoney() or 0
  ds.tooExpensive = 0
  for i = 1, #ds.results do
    local r = ds.results[i]
    local key = r.itemKey
    local id = key and key.itemID
    local vendor = id and id > 0 and vendorCache[id]
    if (r.minPrice or 0) > money then
      ds.tooExpensive = ds.tooExpensive + 1
    elseif vendor and vendor > 0 then
      if isCommodity(key) then
        local unit = r.minPrice
        if unit and unit > 0 and unit < vendor then
          addDeal("buyout", { itemId = id, qty = 1, available = r.totalQuantity or 1, commodity = true,
            price = unit, vendorEach = vendor, profit = vendor - unit, timeLeft = "-" })
        end
      else
        local t = itemInfo("item:" .. id)
        -- The commodity status call misses some bulk items, so also keep anything stackable.
        local stackable = t and (t[8] or 1) > 1
        if not (ScroogeDB and ScroogeDB.commoditiesOnly) or stackable then
          local minPrice = r.minPrice or 0
          local entries = deEntries("item:" .. id)
          local deWorthy = entries and minPrice > 0 and minPrice < deValue(entries) * (1 - AH_CUT)
          queue[#queue + 1] = { key = key, id = id, vendor = vendor, ratio = minPrice / vendor,
            watched = watch[id], vendorDeal = minPrice > 0 and minPrice < vendor,
            bulk = stackable or (t and t[12] == CONSUMABLE_CLASS), deWorthy = deWorthy }
        end
      end
    else
      ds.skipped = ds.skipped + 1
    end
  end
  -- Vendor opportunities must not sit behind speculative disenchant candidates.
  table.sort(queue, function(a, b)
    if (a.watched and true or false) ~= (b.watched and true or false) then return a.watched and true or false end
    if a.vendorDeal ~= b.vendorDeal then return a.vendorDeal end
    if (a.bulk and true or false) ~= (b.bulk and true or false) then return a.bulk and true or false end
    if not a.vendorDeal and (a.deWorthy and true or false) ~= (b.deWorthy and true or false) then
      return a.deWorthy and true or false
    end
    if a.ratio ~= b.ratio then return a.ratio < b.ratio end
    return a.vendor > b.vendor
  end)
  local total = #queue
  while #queue > maxSearches() do queue[#queue] = nil end
  -- Enchanting materials are searched before anything else so disenchant values use fresh prices.
  local full = {}
  for _, id in ipairs(DE_MATERIAL_IDS) do
    if ds.matBrowse[id] then
      full[#full + 1] = { key = C_AuctionHouse.MakeItemKey(id), id = id, vendor = 0, material = true }
    end
  end
  for _, e in ipairs(queue) do full[#full + 1] = e end
  queue = full
  ds.queue = queue
  ds.qi = 0
  ds.phase = "search"
  log("Item groups: " .. #ds.results .. ", to search: " .. #queue .. " of " .. total ..
    ", skipped (no vendor price/uncached): " .. ds.skipped .. ", too expensive: " .. ds.tooExpensive)
end

local function sendSearch(key)
  local sorts = {}
  if Enum and Enum.AuctionHouseSortOrder then
    sorts = { { sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false } }
  end
  C_AuctionHouse.SendSearchQuery(key, sorts, true)
end

local HOT_MIN_LISTINGS, HOT_CHEAP = 5, 0.8

-- Cheap listings far below the market median can be bought and relisted at the median.
local function findHotDeal(entry, key, n)
  local list = {}
  for i = 1, n do
    local r = C_AuctionHouse.GetItemSearchResultInfo(key, i)
    if r and not r.containsOwnerItem and (r.buyoutAmount or 0) > 0 then
      list[#list + 1] = { id = r.auctionID, price = r.buyoutAmount, qty = r.quantity or 1, link = r.itemLink }
    end
  end
  if #list < HOT_MIN_LISTINGS then return end
  table.sort(list, function(a, b) return a.price < b.price end)
  local units = 0
  for _, l in ipairs(list) do units = units + l.qty end
  local acc, median = 0, list[1].price
  for _, l in ipairs(list) do
    acc = acc + l.qty
    if acc >= units / 2 then median = l.price; break end
  end
  local cutoff = median * HOT_CHEAP
  local deposit = entry.vendor * 0.15
  local cheapUnits, cost, picked = 0, 0, {}
  for _, l in ipairs(list) do
    if l.price > cutoff then break end
    -- Only keep buying while a unit still nets a profit after the cut and deposit.
    if l.price + deposit >= median * (1 - AH_CUT) then break end
    cheapUnits = cheapUnits + l.qty
    picked[#picked + 1] = l
    cost = cost + l.price * l.qty
  end
  if cheapUnits == 0 then return end
  local net = math.floor(cheapUnits * median * (1 - AH_CUT) - cost - cheapUnits * deposit)
  if net <= 0 then return end
  addDeal("hot", { itemId = entry.id, link = list[1].link, qty = cheapUnits, price = math.floor(cost / cheapUnits),
    vendorEach = median, profit = net, key = key,
    auctions = picked, maxPrice = picked[#picked].price, totalCost = cost, session = ahSession })
end

local function addDisenchantDeal(entry, r, buyout, left)
  local entries = deEntries(r.itemLink or ("item:" .. entry.id))
  if not entries then return end
  local value = math.floor(deValue(entries) * (1 - AH_CUT))
  if value <= buyout then return end
  local mats = {}
  for _, e in ipairs(entries) do mats[#mats + 1] = { e[1], e[2], e[3], matPriceOf(e[1]) } end
  addDeal("de", { itemId = entry.id, link = r.itemLink, qty = 1, price = buyout, vendorEach = value,
    profit = value - buyout, timeLeft = left, auctionId = r.auctionID, key = entry.key, mats = mats })
end

local function processItemResults()
  local entry = ds.cur.entry
  local key = entry.key
  local n = C_AuctionHouse.GetNumItemSearchResults(key) or 0
  pcall(findHotDeal, entry, key, n)
  for i = 1, n do
    local r = C_AuctionHouse.GetItemSearchResultInfo(key, i)
    if r and not r.containsOwnerItem then
      local qty = r.quantity or 1
      -- minBid, bidAmount and buyoutAmount are per item on this client, even for stacks.
      local vendor = entry.vendor
      local minBid, bidAmt, buyout = r.minBid or 0, r.bidAmount or 0, r.buyoutAmount or 0
      local cost = minBid
      if bidAmt > 0 then cost = bidAmt + math.max(1, math.floor(bidAmt * BID_INCREMENT)) end
      local left = fmtTimeLeft(r)
      if qty > 1 and not ds.loggedStack then
        ds.loggedStack = true
        log("Stack sample: item " .. entry.id .. " qty=" .. qty .. " minBid=" .. minBid .. " bidAmount=" ..
          bidAmt .. " buyout=" .. buyout .. " vendor each=" .. vendor)
      end
      local mine = r.bidder ~= nil and r.bidder == UnitGUID("player")
      if not mine and cost > 0 and cost < vendor and (buyout == 0 or cost < buyout) then
        addDeal("bid", { itemId = entry.id, link = r.itemLink, qty = qty, price = cost,
          vendorEach = vendor, profit = (vendor - cost) * qty, timeLeft = left, auctionId = r.auctionID, key = entry.key })
      end
      if buyout > 0 and buyout < vendor then
        addDeal("buyout", { itemId = entry.id, link = r.itemLink, qty = qty, price = buyout,
          vendorEach = vendor, profit = (vendor - buyout) * qty, timeLeft = left, auctionId = r.auctionID, key = entry.key })
      end
      if buyout > 0 and qty == 1 and not entry.material then pcall(addDisenchantDeal, entry, r, buyout, left) end
    end
  end
  ds.cur = nil
  ds.searched = ds.searched + 1
end

local function onItemResults(key)
  local cur = ds.cur
  if not cur or not key or key.itemID ~= cur.entry.id then return end
  local k = cur.entry.key
  local full = C_AuctionHouse.HasFullItemSearchResults and C_AuctionHouse.HasFullItemSearchResults(k)
  if not full and cur.more < 3 and C_AuctionHouse.RequestMoreItemSearchResults then
    cur.more = cur.more + 1
    cur.sentAt = GetTime()
    C_AuctionHouse.RequestMoreItemSearchResults(k)
    return
  end
  processItemResults()
end

local function onCommodityResults(id)
  local cur = ds.cur
  if not cur or id ~= cur.entry.id then return end
  if cur.entry.material then
    local n = C_AuctionHouse.GetNumCommoditySearchResults(id) or 0
    -- Price at the cheapest listing, which is what you must match to sell. A thin market is not trusted.
    local units, price = 0, 0
    for i = 1, n do
      local r = C_AuctionHouse.GetCommoditySearchResultInfo(id, i)
      if r then
        if price == 0 then price = r.unitPrice or 0 end
        units = units + (r.quantity or 0)
      end
    end
    if units < MAT_MIN_UNITS then price = 0 end
    ds.matPrice[id] = price
    ds.cur = nil
    ds.searched = ds.searched + 1
    return
  end
  local info = C_AuctionHouse.GetCommoditySearchResultInfo(id, 1)
  if info and info.unitPrice and info.unitPrice < cur.entry.vendor then
    local avail = C_AuctionHouse.GetCommoditySearchResultsQuantity and C_AuctionHouse.GetCommoditySearchResultsQuantity(id) or 1
    addDeal("buyout", { itemId = id, qty = 1, available = avail, commodity = true, price = info.unitPrice,
      vendorEach = cur.entry.vendor, profit = cur.entry.vendor - info.unitPrice, timeLeft = "-" })
  end
  ds.cur = nil
  ds.searched = ds.searched + 1
end

local function dsOnEvent(e, a1)
  if e == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" or e == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
    if ds.phase == "browse" then
      ds.lastEvent = GetTime()
      ds.waitStart = GetTime()
      ds.gotAny = true
    end
  elseif e == "ITEM_SEARCH_RESULTS_UPDATED" then
    onItemResults(a1)
  elseif e == "COMMODITY_SEARCH_RESULTS_UPDATED" then
    onCommodityResults(a1)
  end
end

local function dsTick()
  local now = GetTime()
  if ds.phase == "browse" then
    if not ds.sent then
      if not throttleReady() then return end
      ds.sent = true
      ds.waitStart = now
      setStatus("Browsing auction house...")
      C_AuctionHouse.SendBrowseQuery({ searchString = "", sorts = {}, filters = {}, itemClassFilters = {} })
    elseif ds.lastEvent and now - ds.lastEvent > 1 then
      local full = C_AuctionHouse.HasFullBrowseResults and C_AuctionHouse.HasFullBrowseResults()
      if full or ds.moreRequests >= MAX_MORE_BROWSE then
        beginItemData()
      elseif throttleReady() then
        ds.moreRequests = ds.moreRequests + 1
        ds.lastEvent = nil
        ds.waitStart = now
        setStatus("Loading more results (" .. ds.moreRequests .. ")...")
        C_AuctionHouse.RequestMoreBrowseResults()
      end
    elseif now - ds.waitStart > 20 then
      if ds.gotAny then beginItemData() else finishDealScan("Browse timed out") end
    end
  elseif ds.phase == "itemdata" then
    if now < ds.nextCheck then return end
    ds.nextCheck = now + 0.5
    local unknown = 0
    for i = 1, #ds.results do
      local key = ds.results[i].itemKey
      local id = key and key.itemID
      if id and id > 0 and vendorById(id) == nil then unknown = unknown + 1 end
    end
    if not ds.bestUnknown or unknown < ds.bestUnknown then
      ds.bestUnknown = unknown
      ds.lastItemProgress = now
    end
    if unknown == 0 or now - ds.lastItemProgress >= ITEM_DATA_IDLE_TIMEOUT or
        now - ds.waitStart >= ITEM_DATA_MAX_WAIT then
      if unknown > 0 then
        local warning = unknown .. " item groups still have uncached data and will be skipped; try another scan."
        log("WARNING: " .. warning)
        print("Scrooge: " .. warning)
      end
      buildQueue()
    else
      setStatus("Loading item data (" .. unknown .. " left)...")
    end
  elseif ds.phase == "search" then
    if ds.paused and not ds.cur then return end
    if ds.cur then
      if now - ds.cur.sentAt > SEARCH_TIMEOUT then
        if ds.cur.more > 0 then
          processItemResults()
        else
          ds.timeouts = ds.timeouts + 1
          ds.cur = nil
        end
      end
      return
    end
    local nxt = ds.queue[ds.qi + 1]
    if not nxt then
      finishDealScan("Done in " .. string.format("%.0f", now - ds.start) .. "s: " .. #deals.bid ..
        " bid deals, " .. #deals.buyout .. " buyout deals, " .. #deals.de .. " disenchant deals (searched " .. ds.searched ..
        ", timeouts " .. ds.timeouts .. ", skipped " .. ds.skipped .. ")")
      return
    end
    if not throttleReady() then return end
    ds.qi = ds.qi + 1
    ds.cur = { entry = nxt, sentAt = now, more = 0 }
    local t = itemInfo("item:" .. nxt.id)
    setStatus("Searching " .. ds.qi .. "/" .. #ds.queue .. (nxt.material and " (enchanting material): " or ": ") ..
      tostring(t and t[1] or nxt.id) ..
      " (" .. #deals.bid .. " bid, " .. #deals.buyout .. " buyout, " .. #deals.de .. " DE deals)")
    sendSearch(nxt.key)
  end
end

----------------------------------------------------------------------
-- UI
----------------------------------------------------------------------

local function makeButton(label, x, y, onClick, parent, width)
  parent = parent or ui.debugPanel
  local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  b:SetWidth(width or 125)
  b:SetHeight(24)
  b:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
  b:SetText(label)
  b:SetScript("OnClick", function()
    local ok, err = pcall(onClick)
    if not ok then log("ERROR: " .. tostring(err)) end
  end)
  return b
end

local function buildDebugPanel()
  local f = ui.debugPanel

  local cb = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
  cb:SetSize(24, 24)
  cb:SetPoint("TOPLEFT", f, "TOPLEFT", 0, -150)
  cb:SetChecked(ScroogeDB.showAHReplies or false)
  cb:SetScript("OnClick", function(self) ScroogeDB.showAHReplies = self:GetChecked() and true or false end)
  local t = f:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  t:SetPoint("LEFT", cb, "RIGHT", 2, 0)
  t:SetText("Print auction house replies to chat")

  makeButton("Environment", 0, 0, probeEnvironment)
  makeButton("Replicate scan", 130, 0, startReplicate)
  makeButton("Browse 1 page", 260, 0, browseOnePage)
  makeButton("Rank results", 390, 0, function() rank(10) end)
  makeButton("Dump 10 auctions", 0, -30, function() dumpAuctions(10) end)
  makeButton("Frame check", 130, -30, frameCheck)
  makeButton("Cancel scan", 260, -30, function()
    if scan.active then scan.active = false; log("Scan cancelled") else log("No scan running") end
  end)
  makeButton("Clear log", 390, -30, function() ui.out:Clear() end)

  local out = CreateFrame("ScrollingMessageFrame", "ScroogeOutput", f)
  out:SetPoint("TOPLEFT", f, "TOPLEFT", 0, -65)
  out:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", 0, 0)
  out:SetFontObject(GameFontHighlightSmall)
  out:SetJustifyH("LEFT")
  out:SetFading(false)
  out:SetMaxLines(500)
  out:EnableMouseWheel(true)
  out:SetScript("OnMouseWheel", function(self, delta)
    if delta > 0 then self:ScrollUp() else self:ScrollDown() end
  end)
  ui.out = out
end

local ROW_H = 18
local COLS = {
  { key = "name", w = 170, label = "Item" },
  { key = "qty", w = 60, label = "Qty" },
  { key = "price", w = 95, label = "Price each" },
  { key = "vendor", w = 95, label = "Vendor each" },
  { key = "profit", w = 95, label = "Total profit" },
  { key = "roi", w = 70, label = "Per 1g spent" },
  { key = "left", w = 45, label = "Left" },
}

local function coin(c)
  return money(c)
end

local function rowName(row)
  if row.link then return row.link end
  local t = itemInfo("item:" .. row.itemId)
  if t and t[2] then return t[2] end
  return "item:" .. row.itemId
end

local function plainName(d)
  return (rowName(d):match("%[(.-)%]")) or rowName(d)
end

local function removeDeal(kind, d)
  local list = deals[kind]
  for i = 1, #list do
    if list[i] == d then
      table.remove(list, i)
      local lists = { bid = ui.bidList, hot = ui.hotList, de = ui.deList, buyout = ui.buyoutList }
      local ul = lists[kind]
      if ul and ul.selected == d then ul.selected = list[i] or list[i - 1] end
      break
    end
  end
  ui.dirty = true
end

local function searchInAH(d)
  if not ahOpen() then print("Scrooge: open the auction house first"); return end
  local name = plainName(d)
  local f = AuctionHouseFrame
  local ok = f and f.SearchBar and f.SearchBar.SearchBox and pcall(function()
    if f.SetDisplayMode and AuctionHouseFrameDisplayMode then f:SetDisplayMode(AuctionHouseFrameDisplayMode.Buy) end
    f.SearchBar.SearchBox:SetText(name)
    f.SearchBar:StartSearch()
  end)
  if ok then print("Scrooge: searching for " .. name) else print("Scrooge: could not drive the auction house search for " .. name) end
end

local function ledgerDB()
  ScroogeDB.ledger = ScroogeDB.ledger or {}
  ScroogeDB.stock = ScroogeDB.stock or {}
  return ScroogeDB.ledger, ScroogeDB.stock
end

-- Records a purchase and adds it to the stock that /scrooge sellall later matches sales against.
local function recordBuy(kind, d, qty, total)
  local log, stock = ledgerDB()
  log[#log + 1] = { time = time(), kind = kind, id = d.itemId, name = rowName(d), qty = qty, total = total }
  local st = stock[d.itemId] or { qty = 0, cost = 0 }
  st.qty, st.cost = st.qty + qty, st.cost + total
  stock[d.itemId] = st
  watchlist()[d.itemId] = true
  ui.dirty = true
end

local function placeDeal(kind, d)
  local what, amount = "Buy out", d.price
  if kind == "bid" then what, amount = "Bid on", d.minBidNext or d.price end
  if not throttleReady() then
    print("Scrooge: auction house is busy, click again in a second")
    return
  end
  lastPlace = GetTime()
  lastPlaced = { kind = kind, d = d }
  C_AuctionHouse.PlaceBid(d.auctionId, amount)
  recordBuy(kind, d, d.qty, amount * d.qty)
  removeDeal(kind, d)
  if kind ~= "bid" then
    -- The same auction can also be listed in the other buyout-priced list.
    for _, k in ipairs({ "buyout", "de" }) do
      for _, o in ipairs(deals[k]) do
        if o ~= d and o.auctionId == d.auctionId and o.session == d.session then removeDeal(k, o); break end
      end
    end
  end
  print("Scrooge: " .. what:lower() .. " sent for " .. rowName(d) .. " x" .. d.qty .. " at " .. coin(amount))
end

local function buyDeal(kind, d, all)
  if not ahOpen() then print("Scrooge: open the auction house first"); return end
  local name = rowName(d)
  if d.commodity then
    if ds.active and not ds.paused then
      ds.paused, ds.autoPaused = true, true
      if ui.pauseBtn then ui.pauseBtn:SetText("Resume") end
    end
    if ds.active and ds.cur then print("Scrooge: pausing the scan, click again in a second"); return end
    if ds.commodity then print("Scrooge: still waiting for the previous purchase"); return end
    if not throttleReady() then print("Scrooge: auction house is busy, try again in a second"); return end
    local qty = 1
    if all and d.buyAllQty then
      ds.waitBuyAll = nil
      local q = d.buyAllQty
      d.buyAllQty = nil
      ds.commodity = { kind = kind, d = d, sentAt = GetTime(), qty = q }
      print("Scrooge: requesting price for " .. q .. " x " .. name .. "...")
      C_AuctionHouse.StartCommoditiesPurchase(d.itemId, q)
      return
    end
    if all then
      ds.commodity = { kind = kind, d = d, sentAt = GetTime(), stage = "search" }
      print("Scrooge: checking how many " .. name .. " are below the vendor price...")
      sendSearch(C_AuctionHouse.MakeItemKey(d.itemId))
      return
    end
    ds.commodity = { kind = kind, d = d, sentAt = GetTime(), qty = qty }
    print("Scrooge: requesting price for " .. qty .. " x " .. name .. "...")
    C_AuctionHouse.StartCommoditiesPurchase(d.itemId, qty)
    return
  end
  if not d.auctionId then print("Scrooge: no auction id for this row"); return end
  if d.session ~= ahSession then
    if not d.key then print("Scrooge: row is stale, rescan"); return end
    pendingBuy = { kind = kind, d = d, sentAt = GetTime() }
    print("Scrooge: re-checking " .. name .. " after reopening the auction house...")
    sendSearch(d.key)
    return
  end
  placeDeal(kind, d)
end

-- Auction IDs change when the AH is reopened, so find the same auction again before buying.
local function onRecheckResults(key)
  local p = pendingBuy
  if not p or not p.d.key or key.itemID ~= p.d.key.itemID then return end
  pendingBuy = nil
  local d = p.d
  local n = C_AuctionHouse.GetNumItemSearchResults(p.d.key) or 0
  for i = 1, n do
    local r = C_AuctionHouse.GetItemSearchResultInfo(p.d.key, i)
    if r and not r.containsOwnerItem and not (p.kind == "bid" and r.bidder and r.bidder == UnitGUID("player")) and (r.quantity or 1) == d.qty then
      local buyout, minBid = r.buyoutAmount or 0, r.minBid or 0
      local hit
      if p.kind ~= "bid" then hit = buyout == d.price
      else
        local b = r.bidAmount or 0
        local cost = minBid
        if b > 0 then cost = b + math.max(1, math.floor(b * BID_INCREMENT)) end
        hit = cost == d.price
      end
      if hit then
        d.auctionId, d.session = r.auctionID, ahSession
        print("Scrooge: auction verified. Click Buyout/Bid again to place it.")
        return
      end
    end
  end
  print("Scrooge: that auction is gone, removed from the list")
  removeDeal(p.kind, d)
end

local function onCommoditySearch(id)
  local c = ds.commodity
  if not c or c.stage ~= "search" or c.d.itemId ~= id then return end
  local d = c.d
  local money = GetMoney() or 0
  local qty, spent = 0, 0
  local n = C_AuctionHouse.GetNumCommoditySearchResults(id) or 0
  for i = 1, n do
    local r = C_AuctionHouse.GetCommoditySearchResultInfo(id, i)
    if not r or r.unitPrice >= d.vendorEach then break end
    local q = r.quantity or 0
    local affordable = math.floor((money - spent) / math.max(1, r.unitPrice))
    if affordable < q then q = affordable end
    qty, spent = qty + q, spent + q * r.unitPrice
    if q < (r.quantity or 0) then break end
  end
  if qty < 1 then
    print("Scrooge: nothing left below the vendor price (or not enough money)")
    removeDeal(c.kind, d)
    ds.commodity = nil
    return
  end
  d.available = qty
  d.buyAllQty = qty
  ds.waitBuyAll = true
  ds.commodity = nil
  print("Scrooge: " .. qty .. " x " .. rowName(d) .. " are below vendor (about " .. coin(spent) .. "). Click Buyout again to buy them.")
  ui.dirty = true
end

local function onCommodityPrice(unitPrice, totalPrice)
  local c = ds.commodity
  if not c or c.stage then return end
  local d = c.d
  if unitPrice >= d.vendorEach then
    print("Scrooge: price is now " .. coin(unitPrice) .. ", no longer below vendor price. Cancelled.")
    pcall(C_AuctionHouse.CancelCommoditiesPurchase)
    removeDeal(c.kind, d)
    ds.commodity = nil
    return
  end
  c.total = totalPrice
  C_AuctionHouse.ConfirmCommoditiesPurchase(d.itemId, c.qty)
end

local function onCommodityDone(ok)
  local c = ds.commodity
  if not c then return end
  ds.commodity = nil
  if ok then
    c.d.available = (c.d.available or 1) - (c.qty or 1)
    recordBuy(c.kind, c.d, c.qty or 1, (c.total and c.total > 0) and c.total or c.d.price * (c.qty or 1))
    if c.d.available <= 0 then removeDeal(c.kind, c.d) else ui.dirty = true end
    print("Scrooge: bought " .. (c.qty or 1) .. " x " .. rowName(c.d))
  else print("Scrooge: purchase failed") end
end

local pendingHot, pendingRelist

local function placeHot(d)
  if not throttleReady() then print("Scrooge: auction house is busy, click again in a second"); return end
  local units, paid = 0, 0
  lastPlace = GetTime()
  for _, a in ipairs(d.auctions) do
    C_AuctionHouse.PlaceBid(a.id, a.price)
    units = units + a.qty
    paid = paid + a.price * a.qty
  end
  ScroogeDB.resell = ScroogeDB.resell or {}
  local old = ScroogeDB.resell[d.itemId]
  ScroogeDB.resell[d.itemId] = { price = d.vendorEach, qty = ((old and old.qty) or 0) + units,
    cost = ((old and old.cost) or 0) + paid, name = rowName(d), key = d.key, listed = old and old.listed or false }
  ui.dirty = true
  removeDeal("hot", d)
  print("Scrooge: buyout sent for " .. #d.auctions .. " auctions (" .. units .. " x " .. rowName(d) ..
    "). Resell price saved: " .. coin(d.vendorEach) .. " each")
end

local function buyHot(d)
  if not ahOpen() then print("Scrooge: open the auction house first"); return end
  if d.session ~= ahSession then
    pendingHot = d
    print("Scrooge: re-checking " .. rowName(d) .. "...")
    sendSearch(d.key)
    return
  end
  placeHot(d)
end

local function onHotRecheck(key)
  local d = pendingHot
  if not d or key.itemID ~= d.key.itemID then return end
  pendingHot = nil
  local fresh, cost = {}, 0
  for i = 1, C_AuctionHouse.GetNumItemSearchResults(d.key) or 0 do
    local r = C_AuctionHouse.GetItemSearchResultInfo(d.key, i)
    local b = r and r.buyoutAmount or 0
    if r and not r.containsOwnerItem and b > 0 and b <= d.maxPrice then
      fresh[#fresh + 1] = { id = r.auctionID, price = b, qty = r.quantity or 1 }
      cost = cost + b * (r.quantity or 1)
    end
  end
  if #fresh == 0 then
    print("Scrooge: those auctions are gone, removed from the list")
    removeDeal("hot", d)
    return
  end
  d.auctions, d.session, d.totalCost = fresh, ahSession, cost
  print("Scrooge: " .. #fresh .. " auctions still available. Click Buy again to buy them.")
end

-- Median buyout per unit of the other sellers' listings, the same market measure the hot deals use.
local function marketMedian(key)
  local list, units = {}, 0
  for i = 1, C_AuctionHouse.GetNumItemSearchResults(key) or 0 do
    local r = C_AuctionHouse.GetItemSearchResultInfo(key, i)
    if r and not r.containsOwnerItem and (r.buyoutAmount or 0) > 0 then
      list[#list + 1] = { price = r.buyoutAmount, qty = r.quantity or 1 }
      units = units + (r.quantity or 1)
    end
  end
  if #list == 0 then return end
  table.sort(list, function(a, b) return a.price < b.price end)
  local acc = 0
  for _, l in ipairs(list) do
    acc = acc + l.qty
    if acc >= units / 2 then return l.price end
  end
end

local function postResell(id, e, price)
  local C = C_Container
  for bag = 0, 4 do
    for slot = 1, (C.GetContainerNumSlots(bag) or 0) do
      local info = C.GetContainerItemInfo(bag, slot)
      if info and info.itemID == id and not info.isBound then
        local count = info.stackCount or 1
        local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
        local ok, status = pcall(C_AuctionHouse.GetItemCommodityStatus, loc)
        if ok and status == 2 then
          C_AuctionHouse.PostCommodity(loc, 2, math.min(count, e.qty), price)
        elseif count == 1 then
          C_AuctionHouse.PostItem(loc, 2, 1, price, price)
        else
          print("Scrooge: cannot list a multi-item stack of a non-bulk item, split it first")
          return
        end
        e.price, e.listed = price, true
        ui.dirty = true
        print("Scrooge: listed " .. (e.name or id) .. " for " .. coin(price) .. " each, 24h")
        return
      end
    end
  end
  print("Scrooge: " .. (e.name or id) .. " is not in your bags (unbound); collect it from the mailbox first")
end

-- First listing uses the saved resell price; a relist re-checks the market first.
local function resellItem(id)
  if not ahOpen() then print("Scrooge: open the auction house first"); return end
  local e = ScroogeDB.resell and ScroogeDB.resell[id]
  if not e then return end
  if pendingRelist then print("Scrooge: still checking prices, click again in a moment"); return end
  if not e.listed then postResell(id, e, e.price); return end
  pendingRelist = { id = id, sentAt = GetTime() }
  print("Scrooge: re-checking the market for " .. (e.name or id) .. "...")
  sendSearch(e.key or C_AuctionHouse.MakeItemKey(id))
end

local function onRelistResults(key)
  local p = pendingRelist
  if not p or key.itemID ~= p.id then return end
  pendingRelist = nil
  local e = ScroogeDB.resell[p.id]
  if not e then return end
  local price = marketMedian(e.key or C_AuctionHouse.MakeItemKey(p.id))
  if not price then
    print("Scrooge: no other listings found, keeping " .. coin(e.price))
    price = e.price
  elseif e.cost and e.qty > 0 and price < (e.cost / e.qty) / (1 - AH_CUT) then
    print("Scrooge: warning, " .. coin(price) .. " is below break-even for " .. (e.name or p.id))
  end
  postResell(p.id, e, price)
end

local function createList(parent, kind, emptyText)
  local list = { kind = kind, rows = {} }
  local x = 0
  for _, c in ipairs(COLS) do
    if not ((c.key == "left" and kind ~= "bid") or (c.key == "roi" and kind == "bid")) then
    local fs = parent:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    fs:SetPoint("TOPLEFT", parent, "TOPLEFT", x + 2, 0)
    fs:SetWidth(c.w)
    fs:SetJustifyH("LEFT")
    local head = c.label
    if c.key == "vendor" then
      if kind == "hot" then head = "Resell each" elseif kind == "de" then head = "DE value" end
    end
    fs:SetText(head)
    if c.key == "profit" or c.key == "roi" then
      local hb = CreateFrame("Button", nil, parent)
      hb:SetAllPoints(fs)
      hb:SetScript("OnClick", function()
        if sortKey == c.key then sortAsc = not sortAsc else sortKey, sortAsc = c.key, true end
        ui.dirty = true
      end)
      hb:SetScript("OnEnter", function() fs:SetTextColor(1, 1, 1) end)
      hb:SetScript("OnLeave", function() fs:SetTextColor(1, 0.82, 0) end)
    end
    x = x + c.w
    end
  end
  local sf = CreateFrame("ScrollFrame", nil, parent, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, -20)
  sf:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", -26, 28)
  local function mkBtn(text, x, w, fn)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(w, 22)
    b:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", x, 2)
    b:SetText(text)
    b:SetScript("OnClick", function()
      local d = list.selected
      if not d then print("Scrooge: select a row first"); return end
      fn(d)
    end)
    return b
  end
  if kind == "hot" then
    mkBtn("Buy", 0, 90, buyHot)
    local af = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    af:SetSize(24, 24)
    af:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 415, 1)
    af:SetChecked(ScroogeDB.hotAffordable ~= false)
    af:SetScript("OnClick", function(self) ScroogeDB.hotAffordable = self:GetChecked() and true or false; ui.dirty = true end)
    local at = parent:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    at:SetPoint("LEFT", af, "RIGHT", 0, 0)
    at:SetText("Filter what I can afford")
  end
  if kind ~= "hot" then
    mkBtn((kind == "buyout" or kind == "de") and "Buyout" or "Bid", 0, 90, function(d)
      -- Bulk rows with more than one unit buy everything below vendor price
      buyDeal(kind, d, kind == "buyout" and d.commodity and (d.available or 1) > 1)
    end)
  end
  mkBtn("Find in AH", 95, 90, searchInAH)
  local clr = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  clr:SetSize(70, 22)
  clr:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", kind == "hot" and 340 or 340, 2)
  clr:SetText("Clear")
  clr:SetScript("OnClick", function()
    deals[kind] = {}
    list.selected = nil
    ui.dirty = true
  end)
  mkBtn("Done", 190, 70, function(d) list.selected = nil; removeDeal(kind, d) end)
  local hint = parent:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
  hint:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 560, 8)
  hint:SetText("Shift-click: find in AH")
  local content = CreateFrame("Frame", nil, sf)
  content:SetWidth(630)
  content:SetHeight(1)
  sf:SetScrollChild(content)
  list.content = content
  list.empty = parent:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
  list.empty:SetPoint("CENTER", parent, "CENTER", 0, 0)
  list.empty:SetText(emptyText)
  return list
end

local function getRow(list, i)
  local row = list.rows[i]
  if row then return row end
  row = CreateFrame("Button", nil, list.content)
  row:SetWidth(630)
  row:SetHeight(ROW_H)
  row:SetPoint("TOPLEFT", list.content, "TOPLEFT", 0, -(i - 1) * ROW_H)
  row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight")
  row.cols = {}
  local x = 0
  for _, c in ipairs(COLS) do
    if not ((c.key == "left" and list.kind ~= "bid") or (c.key == "roi" and list.kind == "bid")) then
    local fs = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    fs:SetPoint("LEFT", row, "LEFT", x + 2, 0)
    fs:SetWidth(c.w - 4)
    fs:SetJustifyH("LEFT")
    if fs.SetWordWrap then fs:SetWordWrap(false) end
    row.cols[c.key] = fs
    x = x + c.w
    end
  end
  row:SetScript("OnEnter", function(self)
    local d = self.data
    if not d then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    pcall(GameTooltip.SetHyperlink, GameTooltip, d.link or ("item:" .. d.itemId))
    if d.mats then
      GameTooltip:AddLine(" ")
      GameTooltip:AddLine("Disenchants into (current prices):")
      for _, m in ipairs(d.mats) do
        local t = itemInfo("item:" .. m[1])
        GameTooltip:AddLine(string.format("%g%% %s x%.1f @ %s", m[2] * 100, t and t[1] or ("item:" .. m[1]), m[3], coin(m[4])), 1, 1, 1)
      end
    end
    GameTooltip:Show()
  end)
  row:SetScript("OnLeave", function() GameTooltip:Hide() end)
  row:SetScript("OnClick", function(self)
    if not self.data then return end
    list.selected = self.data
    if IsShiftKeyDown() then searchInAH(self.data) end
    ui.dirty = true
  end)
  row.sel = row:CreateTexture(nil, "BACKGROUND")
  row.sel:SetAllPoints()
  row.sel:SetColorTexture(0.2, 0.5, 1, 0.3)
  list.rows[i] = row
  return row
end

local function createResellPanel(parent)
  local rp = { rows = {} }
  local heads = { { "Item", 0, 190 }, { "Qty", 190, 50 }, { "Paid each", 240, 100 }, { "Resell each", 340, 100 }, { "Status", 440, 90 } }
  for _, h in ipairs(heads) do
    local fs = parent:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    fs:SetPoint("TOPLEFT", parent, "TOPLEFT", h[2] + 2, 0)
    fs:SetWidth(h[3])
    fs:SetJustifyH("LEFT")
    fs:SetText(h[1])
  end
  local sf = CreateFrame("ScrollFrame", nil, parent, "UIPanelScrollFrameTemplate")
  sf:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, -20)
  sf:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", -26, 28)
  rp.content = CreateFrame("Frame", nil, sf)
  rp.content:SetWidth(630)
  rp.content:SetHeight(1)
  sf:SetScrollChild(rp.content)
  rp.empty = parent:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
  rp.empty:SetPoint("CENTER", parent, "CENTER", 0, 0)
  rp.empty:SetText("Nothing to resell. Items bought with Buy on the Hot deals tab appear here.")
  local rm = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  rm:SetSize(90, 22)
  rm:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 0, 2)
  rm:SetText("Remove")
  rm:SetScript("OnClick", function()
    if rp.selected and ScroogeDB.resell then ScroogeDB.resell[rp.selected] = nil; rp.selected = nil; ui.dirty = true end
  end)
  local hint = parent:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
  hint:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 100, 8)
  hint:SetText("Click an item to list it from your bags at the auction house. Relists re-check the market price.")
  return rp
end

local function getResellRow(rp, i)
  local row = rp.rows[i]
  if row then return row end
  row = CreateFrame("Button", nil, rp.content)
  row:SetWidth(630)
  row:SetHeight(ROW_H)
  row:SetPoint("TOPLEFT", rp.content, "TOPLEFT", 0, -(i - 1) * ROW_H)
  row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight")
  row.cols = {}
  for k, c in ipairs({ { "name", 0, 190 }, { "qty", 190, 50 }, { "paid", 240, 100 }, { "price", 340, 100 }, { "status", 440, 90 } }) do
    local fs = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    fs:SetPoint("LEFT", row, "LEFT", c[2] + 2, 0)
    fs:SetWidth(c[3] - 4)
    fs:SetJustifyH("LEFT")
    if fs.SetWordWrap then fs:SetWordWrap(false) end
    row.cols[c[1]] = fs
  end
  row.sel = row:CreateTexture(nil, "BACKGROUND")
  row.sel:SetAllPoints()
  row.sel:SetColorTexture(0.2, 0.5, 1, 0.3)
  row:SetScript("OnClick", function(self)
    if not self.itemId then return end
    rp.selected = self.itemId
    ui.dirty = true
    resellItem(self.itemId)
  end)
  rp.rows[i] = row
  return row
end

local function refreshResell(rp)
  local ids = {}
  for id in pairs(ScroogeDB.resell or {}) do ids[#ids + 1] = id end
  table.sort(ids)
  local n = math.min(#ids, MAX_ROWS)
  for i = 1, n do
    local id = ids[i]
    local e = ScroogeDB.resell[id]
    local row = getResellRow(rp, i)
    row.itemId = id
    row.cols.name:SetText(e.name or rowName({ itemId = id }))
    row.cols.qty:SetText(tostring(e.qty))
    row.cols.paid:SetText(e.cost and e.qty > 0 and coin(math.floor(e.cost / e.qty)) or "?")
    row.cols.price:SetText(coin(e.price))
    row.cols.status:SetText(e.listed and "listed before" or "new")
    if rp.selected == id then row.sel:Show() else row.sel:Hide() end
    row:Show()
  end
  for i = n + 1, #rp.rows do rp.rows[i]:Hide() end
  rp.content:SetHeight(math.max(1, n * ROW_H))
  if n == 0 then rp.empty:Show() else rp.empty:Hide() end
  return n
end

local function refreshList(list)
  local data = deals[list.kind]
  if list.kind == "hot" and ScroogeDB.hotAffordable ~= false then
    local money, f = GetMoney() or 0, {}
    for _, d in ipairs(data) do if (d.totalCost or 0) <= money then f[#f + 1] = d end end
    data = f
  end
  local n = math.min(#data, MAX_ROWS)
  for i = 1, n do
    local d = data[i]
    local row = getRow(list, i)
    row.data = d
    row.cols.name:SetText(rowName(d))
    row.cols.qty:SetText(tostring(d.available or d.qty))
    row.cols.price:SetText(coin(d.price))
    row.cols.vendor:SetText(coin(d.vendorEach))
    row.cols.profit:SetText(coin(d.profit))
    if row.cols.roi then row.cols.roi:SetText(coin(math.floor(d.profit / (d.price * (d.commodity and 1 or d.qty)) * 10000))) end
    if row.cols.left then row.cols.left:SetText(d.timeLeft or "") end
    if list.selected == d then row.sel:Show() else row.sel:Hide() end
    row:Show()
  end
  for i = n + 1, #list.rows do list.rows[i]:Hide() end
  list.content:SetHeight(math.max(1, n * ROW_H))
  if n == 0 then list.empty:Show() else list.empty:Hide() end
end

local function refreshLedger()
  local w = ui.ledger
  if not w or not ScroogeDB then return end
  local log, stock = ledgerDB()
  local spent, revenue, profit, openCost, openQty = 0, 0, 0, 0, 0
  for _, e in ipairs(log) do
    if e.kind == "sell" then revenue, profit = revenue + e.total, profit + e.profit else spent = spent + e.total end
  end
  for _, st in pairs(stock) do openCost, openQty = openCost + st.cost, openQty + st.qty end
  w.summary:SetText("Spent: " .. coin(spent) .. "   Sold for: " .. coin(revenue) .. "   Realized profit: " ..
    coin(profit) .. "\nStill in stock (not sold, not a loss): " .. openQty .. " items bought for " .. coin(openCost))
  w.log:Clear()
  for _, e in ipairs(log) do
    local when = date("%m-%d %H:%M", e.time)
    if e.kind == "sell" then
      w.log:AddMessage(when .. "  SOLD " .. e.qty .. " x " .. e.name .. " for " .. coin(e.total) .. "  (profit " .. coin(e.profit) .. ")")
    else
      w.log:AddMessage(when .. "  " .. string.upper(e.kind) .. " " .. e.qty .. " x " .. e.name .. " for " .. coin(e.total))
    end
  end
  w.log:ScrollToBottom()
end

refreshAll = function()
  sortDeals()
  refreshLedger()
  refreshList(ui.bidList)
  refreshList(ui.buyoutList)
  refreshList(ui.hotList)
  refreshList(ui.deList)
  local nResell = refreshResell(ui.resellPanel)
  ui.tabs[1]:SetText("Bid deals (" .. #deals.bid .. ")")
  ui.tabs[2]:SetText("Buyout deals (" .. #deals.buyout .. ")")
  ui.tabs[3]:SetText("Hot deals (" .. #deals.hot .. ")")
  ui.tabs[4]:SetText("Disenchant (" .. #deals.de .. ")")
  ui.tabs[5]:SetText("Resell (" .. nResell .. ")")
end

local function selectTab(n)
  for i = 1, 7 do
    if i == n then
      ui.panels[i]:Show()
      ui.tabs[i]:Disable()
    else
      ui.panels[i]:Hide()
      ui.tabs[i]:Enable()
    end
  end
end

local function buildUI()
  local ok, frame = pcall(CreateFrame, "Frame", "ScroogeFrame", UIParent, "BackdropTemplate")
  local f
  if ok then f = frame else f = CreateFrame("Frame", "ScroogeFrame", UIParent) end
  ui.frame = f
  f:SetWidth(790)
  f:SetHeight(520)
  f:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
  f:SetFrameStrata("DIALOG")
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", function() ScroogeFrame:StartMoving() end)
  f:SetScript("OnDragStop", function() ScroogeFrame:StopMovingOrSizing() end)
  f:SetBackdrop({
    bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
    edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
    tile = true, tileSize = 32, edgeSize = 32,
    insets = { left = 11, right = 12, top = 12, bottom = 11 },
  })

  local title = f:CreateFontString(nil, "ARTWORK", "GameFontNormal")
  title:SetPoint("TOP", f, "TOP", 0, -16)
  title:SetText("Scrooge")

  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", f, "TOPRIGHT", -6, -6)

  makeButton("Scan AH", 20, -38, startDealScan, f, 100)
  local pauseBtn
  pauseBtn = makeButton("Pause", 125, -38, function()
    if not ds.active then return end
    if ds.paused and not ahOpen() then setStatus("Open the auction house to resume."); return end
    ds.paused = not ds.paused
    ds.autoPaused, ds.waitBuyAll = nil, nil
    pauseBtn:SetText(ds.paused and "Resume" or "Pause")
    if ds.paused then setStatus("Paused. Buy what you want, then press Resume.") end
  end, f, 70)
  makeButton("Stop", 200, -38, function()
    if ds.active then finishDealScan("Stopped") end
  end, f, 60)
  ui.pauseBtn = pauseBtn
  ui.status = f:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  ui.status:SetPoint("TOPLEFT", f, "TOPLEFT", 270, -44)
  ui.status:SetWidth(290)
  local cb = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
  cb:SetSize(24, 24)
  cb:SetPoint("TOPLEFT", f, "TOPLEFT", 570, -36)
  cb:SetChecked(ScroogeDB and ScroogeDB.commoditiesOnly or false)
  cb:SetScript("OnClick", function(self) ScroogeDB.commoditiesOnly = self:GetChecked() and true or false end)
  local cbt = f:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  cbt:SetPoint("LEFT", cb, "RIGHT", 2, 0)
  cbt:SetText("Commodities only")
  ui.status:SetJustifyH("LEFT")
  ui.status:SetText("Open the auction house and press Scan AH.")

  ui.tabs, ui.panels = {}, {}
  local labels = { "Bid deals (0)", "Buyout deals (0)", "Hot deals (0)", "Disenchant (0)", "Resell (0)", "Ledger", "Debug" }
  for i = 1, 7 do
    ui.tabs[i] = makeButton(labels[i], 20 + (i - 1) * 110, -70, function() selectTab(i) end, f, 106)
    local p = CreateFrame("Frame", nil, f)
    p:SetPoint("TOPLEFT", f, "TOPLEFT", 20, -102)
    p:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -20, 20)
    ui.panels[i] = p
  end
  ui.selectTab = selectTab
  ui.bidList = createList(ui.panels[1], "bid", "No bid deals yet. Items whose next bid is below the vendor price appear here.")
  ui.buyoutList = createList(ui.panels[2], "buyout", "No buyout deals yet. Items whose buyout is below the vendor price appear here.")
  ui.hotList = createList(ui.panels[3], "hot", "No hot deals yet. Items with cheap listings that could be resold for more appear here.")
  ui.deList = createList(ui.panels[4], "de", "No disenchant deals yet. Gear whose materials are worth more than its buyout appears here.")
  ui.resellPanel = createResellPanel(ui.panels[5])
  local lp = ui.panels[6]
  local summary = lp:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
  summary:SetPoint("TOPLEFT", lp, "TOPLEFT", 0, 0)
  summary:SetJustifyH("LEFT")
  local lg = CreateFrame("ScrollingMessageFrame", nil, lp)
  lg:SetPoint("TOPLEFT", lp, "TOPLEFT", 0, -40)
  lg:SetPoint("BOTTOMRIGHT", lp, "BOTTOMRIGHT", 0, 0)
  lg:SetFontObject(GameFontHighlightSmall)
  lg:SetJustifyH("LEFT")
  lg:SetMaxLines(2000)
  lg:SetFading(false)
  lg:EnableMouseWheel(true)
  lg:SetScript("OnMouseWheel", function(self, delta)
    if delta > 0 then self:ScrollUp() else self:ScrollDown() end
  end)
  ui.ledger = { summary = summary, log = lg }
  ui.debugPanel = ui.panels[7]
  buildDebugPanel()
  selectTab(1)
  f:Hide()
end

----------------------------------------------------------------------
-- Disenchant data collection: disenchants gear from the bags one item per click, records what
-- each item gave in ScroogeDB.deLog, and aggregates statistics from that log.
-- Disenchanting is a protected action, so it needs one hardware click per item (a macro
-- running /click ScroogeDEButton). An addon cannot loop it by itself.
----------------------------------------------------------------------
local DE_SPELL = 13262
local deCmd = {}

do
  local deFrame, deButton
  local deView = "stats"
  local deNext, deClicked, deCur

  local function spellName()
    local n
    if C_Spell and C_Spell.GetSpellInfo then
      local i = C_Spell.GetSpellInfo(DE_SPELL)
      n = type(i) == "table" and i.name or i
    elseif GetSpellInfo then
      n = GetSpellInfo(DE_SPELL)
    end
    return n or "Disenchant"
  end

  local function matName(id)
    local t = itemInfo("item:" .. id)
    if t and t[1] then return t[1] end
    if C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(id) end
    return "item:" .. id
  end

  local function itemFields(link)
    local t = itemInfo(link)
    if not t or not t[3] then return end
    local ilvl = t[4]
    if C_Item and C_Item.GetDetailedItemLevelInfo then ilvl = C_Item.GetDetailedItemLevelInfo(link) or ilvl end
    return { id = tonumber(link:match("item:(%d+)")), link = link, name = t[1], quality = t[3], ilvl = ilvl,
      reqLevel = t[5], class = t[12], subclass = t[13], equipLoc = t[9] }
  end

  -- First disenchantable item in the bags (up to the chosen quality) and how many there are.
  local function findNext()
    local C = C_Container
    local maxQ = (ScroogeDB and ScroogeDB.deMaxQuality) or 2
    local first, count
    count = 0
    for bag = 0, 4 do
      for slot = 1, (C.GetContainerNumSlots(bag) or 0) do
        local info = C.GetContainerItemInfo(bag, slot)
        if info and info.hyperlink and not info.isLocked then
          local f = itemFields(info.hyperlink)
          if f and f.quality >= 2 and f.quality <= maxQ and (f.class == 2 or f.class == 4)
              and f.equipLoc ~= "INVTYPE_BODY" and f.equipLoc ~= "INVTYPE_TABARD" and f.equipLoc ~= "INVTYPE_TRINKET" then
            count = count + 1
            if not first then f.bag, f.slot = bag, slot; first = f end
          end
        end
      end
    end
    return first, count
  end

  local refreshView

  local function refreshNext(quiet)
    if InCombatLockdown() or deCur or (deClicked and GetTime() - deClicked.t < 1.5) then return end
    local item, count = findNext()
    deNext = item
    if item then
      if ScroogeDB and ScroogeDB.deMacro then
        deButton:SetAttribute("type", "macro")
        deButton:SetAttribute("macrotext", "/cast " .. spellName() .. "\n/use " .. item.bag .. " " .. item.slot)
      else
        deButton:SetAttribute("type", "spell")
        deButton:SetAttribute("spell", spellName())
        deButton:SetAttribute("target-bag", item.bag)
        deButton:SetAttribute("target-slot", item.slot)
      end
    else
      deButton:SetAttribute("type", nil)
    end
    if deFrame.status then
      deFrame.status:SetText(item and (count .. " item(s) ready, next: " .. item.link) or "No items to disenchant in the bags (up to quality " ..
        ((ScroogeDB and ScroogeDB.deMaxQuality) or 2) .. ").")
    end
    if not quiet then
      print("Scrooge: " .. (item and (count .. " item(s) ready to disenchant, next " .. item.link) or "nothing to disenchant in the bags") ..
        ". Use a macro with /click ScroogeDEButton.")
    end
  end

  local function record(loot)
    ScroogeDB.deLog = ScroogeDB.deLog or {}
    local f = deCur.item
    local entry = { time = time(), id = f.id, name = f.name, link = f.link, ilvl = f.ilvl, reqLevel = f.reqLevel,
      quality = f.quality, class = f.class, subclass = f.subclass, equipLoc = f.equipLoc, loot = loot }
    table.insert(ScroogeDB.deLog, entry)
    return entry
  end

  local function onLoot()
    if not deCur then return end
    local byId, loot = {}, {}
    for i = 1, (GetNumLootItems() or 0) do
      local link = GetLootSlotLink(i)
      local id = link and tonumber(link:match("item:(%d+)"))
      if id then
        local _, _, qty = GetLootSlotInfo(i)
        if not byId[id] then byId[id] = { id = id, qty = 0 }; loot[#loot + 1] = byId[id] end
        byId[id].qty = byId[id].qty + (qty or 1)
      end
    end
    local entry = record(loot)
    local parts = {}
    for _, l in ipairs(loot) do parts[#parts + 1] = l.qty .. " x " .. matName(l.id) end
    print("Scrooge: " .. entry.link .. " (ilvl " .. tostring(entry.ilvl) .. ") gave " ..
      (#parts > 0 and table.concat(parts, ", ") or "nothing") .. ". Disenchants logged: " .. #ScroogeDB.deLog)
    deCur = nil
    refreshNext(true)
    refreshView()
  end

  -- Groups the log by the table row each item belongs to and compares what dropped to the table.
  local function statLines()
    local groups, list = {}, {}
    for _, e in ipairs(ScroogeDB.deLog or {}) do
      local row, label, order = deLookupBy(e.quality, e.class, e.equipLoc, e.ilvl)
      if not label then
        label = "No table row: " .. (e.class == 2 and "weapon" or "armor") .. " quality " .. tostring(e.quality) .. " ilvl " .. tostring(e.ilvl)
        order = 99
      end
      local g = groups[label]
      if not g then
        g = { label = label, row = row, order = order, lo = row and row.lo or e.ilvl or 0, n = 0, mats = {} }
        groups[label] = g
        list[#list + 1] = g
      end
      g.n = g.n + 1
      for _, l in ipairs(e.loot or {}) do
        local m = g.mats[l.id]
        if not m then m = { seen = 0, total = 0, min = l.qty, max = l.qty }; g.mats[l.id] = m end
        m.seen, m.total = m.seen + 1, m.total + l.qty
        if l.qty < m.min then m.min = l.qty end
        if l.qty > m.max then m.max = l.qty end
      end
    end
    table.sort(list, function(a, b)
      if a.order ~= b.order then return a.order < b.order end
      return a.lo < b.lo
    end)
    local lines = {}
    for _, g in ipairs(list) do
      lines[#lines + 1] = "|cffffd100" .. g.label .. "|r   " .. g.n .. " disenchant(s)"
      local ids, expected = {}, {}
      for id in pairs(g.mats) do ids[#ids + 1] = id end
      for _, ex in ipairs(g.row or {}) do
        expected[ex[1]] = ex
        if not g.mats[ex[1]] then ids[#ids + 1] = ex[1] end
      end
      table.sort(ids, function(a, b)
        local sa, sb = g.mats[a] and g.mats[a].seen or 0, g.mats[b] and g.mats[b].seen or 0
        if sa ~= sb then return sa > sb end
        return a < b
      end)
      for _, id in ipairs(ids) do
        local m, ex = g.mats[id], expected[id]
        local seen = m and m.seen or 0
        local txt = "    " .. matName(id) .. ": in " .. seen .. "/" .. g.n .. " (" .. math.floor(seen * 100 / g.n + 0.5) .. "%)"
        if ex then txt = txt .. ", table " .. math.floor(ex[2] * 100 + 0.5) .. "%" end
        if m then
          txt = txt .. "; qty avg " .. string.format("%.2f", m.total / m.seen) .. " (" .. m.min .. "-" .. m.max .. ")"
        end
        if ex then txt = txt .. ", table " .. string.format("%.2f", ex[3]) end
        lines[#lines + 1] = txt
      end
    end
    return lines
  end

  local function logLines()
    local lines = {}
    for _, e in ipairs(ScroogeDB.deLog or {}) do
      local parts = {}
      for _, l in ipairs(e.loot or {}) do parts[#parts + 1] = l.qty .. " x " .. matName(l.id) end
      lines[#lines + 1] = date("%m-%d %H:%M", e.time) .. "  " .. tostring(e.link or e.name) .. "  ilvl " .. tostring(e.ilvl) ..
        " q" .. tostring(e.quality) .. " " .. tostring(e.equipLoc) .. "  ->  " .. (#parts > 0 and table.concat(parts, ", ") or "nothing")
    end
    return lines
  end

  refreshView = function()
    if not deFrame or not deFrame:IsShown() or not ScroogeDB then return end
    local lines = deView == "log" and logLines() or statLines()
    deFrame.text:Clear()
    if #lines == 0 then deFrame.text:AddMessage("No disenchants recorded yet.") end
    for _, l in ipairs(lines) do deFrame.text:AddMessage(l) end
    deFrame.text:ScrollToBottom()
    deFrame.count:SetText(#(ScroogeDB.deLog or {}) .. " disenchants logged")
  end

  local function build()
    deFrame = CreateFrame("Frame", "ScroogeDEFrame", UIParent, "BackdropTemplate")
    deFrame:SetSize(760, 480)
    deFrame:SetPoint("CENTER", UIParent, "CENTER", 40, 0)
    deFrame:SetFrameStrata("DIALOG")
    deFrame:SetMovable(true)
    deFrame:EnableMouse(true)
    deFrame:RegisterForDrag("LeftButton")
    deFrame:SetScript("OnDragStart", function(f) f:StartMoving() end)
    deFrame:SetScript("OnDragStop", function(f) f:StopMovingOrSizing() end)
    deFrame:SetBackdrop({
      bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
      edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
      tile = true, tileSize = 32, edgeSize = 32,
      insets = { left = 11, right = 12, top = 12, bottom = 11 },
    })
    local title = deFrame:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    title:SetPoint("TOP", deFrame, "TOP", 0, -16)
    title:SetText("Scrooge disenchant data")
    local close = CreateFrame("Button", nil, deFrame, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", deFrame, "TOPRIGHT", -6, -6)
    makeButton("Statistics", 20, -38, function() deView = "stats"; refreshView() end, deFrame, 90)
    makeButton("Log", 115, -38, function() deView = "log"; refreshView() end, deFrame, 70)
    deButton = CreateFrame("Button", "ScroogeDEButton", deFrame, "SecureActionButtonTemplate,UIPanelButtonTemplate")
    deButton:SetSize(150, 24)
    deButton:SetPoint("TOPLEFT", deFrame, "TOPLEFT", 200, -38)
    deButton:SetText("Disenchant next")
    deButton:RegisterForClicks("AnyUp")
    -- A plain "/click ScroogeDEButton" is an up-click; with the default useOnKeyDown the button ignores it.
    deButton:SetAttribute("useOnKeyDown", false)
    deButton:SetScript("PreClick", function()
      -- Bag contents may not have been cached when the attributes were last set, so rebuild them first.
      if not InCombatLockdown() and not deCur then refreshNext(true) end
      if not deNext then print("Scrooge: nothing to disenchant in the bags (quality limit " ..
        ((ScroogeDB and ScroogeDB.deMaxQuality) or 2) .. ")") end
      if not deCur then deClicked = deNext and { t = GetTime(), item = deNext } end
      if deNext then print("Scrooge: disenchanting " .. deNext.link .. " (" .. tostring(deButton:GetAttribute("type")) ..
        " " .. tostring(deButton:GetAttribute("spell")) .. " bag " .. tostring(deButton:GetAttribute("target-bag")) ..
        " slot " .. tostring(deButton:GetAttribute("target-slot")) .. ")") end
    end)
    deFrame.count = deFrame:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    deFrame.count:SetPoint("TOPLEFT", deFrame, "TOPLEFT", 365, -44)
    deFrame.status = deFrame:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    deFrame.status:SetPoint("TOPLEFT", deFrame, "TOPLEFT", 22, -68)
    local t = CreateFrame("ScrollingMessageFrame", nil, deFrame)
    t:SetPoint("TOPLEFT", deFrame, "TOPLEFT", 20, -88)
    t:SetPoint("BOTTOMRIGHT", deFrame, "BOTTOMRIGHT", -20, 20)
    t:SetFontObject(GameFontHighlightSmall)
    t:SetJustifyH("LEFT")
    t:SetMaxLines(5000)
    t:SetFading(false)
    t:EnableMouseWheel(true)
    t:SetScript("OnMouseWheel", function(self, delta)
      if delta > 0 then self:ScrollUp() else self:ScrollDown() end
    end)
    deFrame.text = t
    deFrame:SetScript("OnShow", function() refreshNext(true); refreshView() end)
    deFrame:Hide()
  end
  build()

  local dev = CreateFrame("Frame")
  for _, name in ipairs({ "BAG_UPDATE_DELAYED", "PLAYER_REGEN_ENABLED", "PLAYER_ENTERING_WORLD", "LOOT_OPENED",
      "UNIT_SPELLCAST_START", "UNIT_SPELLCAST_INTERRUPTED", "UNIT_SPELLCAST_FAILED" }) do
    pcall(dev.RegisterEvent, dev, name)
  end
  dev:SetScript("OnEvent", function(_, e, unit, guid, spellId)
    if not ScroogeDB then return end
    if e == "LOOT_OPENED" then
      local ok, err = pcall(onLoot)
      if not ok then print("Scrooge: could not record disenchant: " .. tostring(err)); deCur = nil end
    elseif e == "UNIT_SPELLCAST_START" then
      if unit == "player" and spellId == DE_SPELL and deClicked and GetTime() - deClicked.t < 3 then
        deCur = { item = deClicked.item, guid = guid, t = GetTime() }
        deClicked = nil
      end
    elseif e == "UNIT_SPELLCAST_INTERRUPTED" or e == "UNIT_SPELLCAST_FAILED" then
      if unit == "player" and deCur and guid == deCur.guid then deCur = nil; refreshNext(true) end
    else
      if deCur and GetTime() - deCur.t > 15 then deCur = nil end
      refreshNext(true)
    end
  end)

  function deCmd.run() refreshNext(false) end
  function deCmd.toggleMode()
    ScroogeDB.deMacro = not ScroogeDB.deMacro
    print("Scrooge: disenchant button now uses " .. (ScroogeDB.deMacro and "a /cast + /use macro" or "the spell with a bag target"))
    refreshNext(true)
  end
  function deCmd.show(view)
    deView = view
    deFrame:Show()
    refreshView()
  end
  function deCmd.maxQuality(q)
    ScroogeDB.deMaxQuality = q
    print("Scrooge: disenchant will take items up to quality " .. q .. " (2 uncommon, 3 rare, 4 epic)")
    refreshNext(true)
  end
end

----------------------------------------------------------------------
-- Events and slash command
----------------------------------------------------------------------

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")

local probeEvents = {
  "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED", "REPLICATE_ITEM_LIST_UPDATE",
  "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED", "AUCTION_HOUSE_BROWSE_RESULTS_ADDED",
  "ITEM_SEARCH_RESULTS_UPDATED", "COMMODITY_SEARCH_RESULTS_UPDATED",
  "AUCTION_HOUSE_THROTTLED_SYSTEM_READY", "GET_ITEM_INFO_RECEIVED",
  "COMMODITY_PRICE_UPDATED", "COMMODITY_PURCHASE_SUCCEEDED", "COMMODITY_PURCHASE_FAILED",
  "AUCTION_HOUSE_SHOW_ERROR", "UI_ERROR_MESSAGE", "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED", "COMMODITY_PRICE_UNAVAILABLE",
  "AUCTION_HOUSE_SHOW_NOTIFICATION", "AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION", "AUCTION_HOUSE_AUCTION_WON",
}

local noisy = {
  REPLICATE_ITEM_LIST_UPDATE = true, GET_ITEM_INFO_RECEIVED = true,
  AUCTION_HOUSE_BROWSE_RESULTS_ADDED = true, ITEM_SEARCH_RESULTS_UPDATED = true,
  COMMODITY_SEARCH_RESULTS_UPDATED = true, AUCTION_HOUSE_THROTTLED_SYSTEM_READY = true,
}

ev:SetScript("OnEvent", function(self, e, a1, a2)
  if e == "ADDON_LOADED" then
    if not a1 or string.lower(a1) ~= "scrooge" then return end
    if type(ScroogeLog) ~= "table" then ScroogeLog = {} end
    if type(ScroogeDB) ~= "table" then ScroogeDB = {} end
    nlog = 0
    if type(ScroogeDB.stock) == "table" then
      for id in pairs(NO_VENDOR) do ScroogeDB.stock[id] = nil end
    end
    while ScroogeLog[nlog + 1] do nlog = nlog + 1 end
    buildUI()
    for _, name in ipairs(probeEvents) do
      registered[name] = pcall(ev.RegisterEvent, ev, name)
    end
    print("Scrooge 0.7.0 loaded. Type /scrooge.")
    return
  end
  if e == "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED" and lastPlaced and GetTime() - lastPlace < 10 then
    local p = lastPlaced
    lastPlaced = nil
    print("Scrooge: the server dropped the purchase, click again")
    table.insert(deals[p.kind], p.d)
    ui.dirty = true
  elseif (e == "AUCTION_HOUSE_SHOW_NOTIFICATION" or e == "AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION" or e == "AUCTION_HOUSE_AUCTION_WON") and ScroogeDB.showAHReplies and GetTime() - (lastPlace or 0) < 10 then
    print("Scrooge: auction house replied " .. e .. " " .. tostring(a1) .. " " .. tostring(a2))
  end
  if e == "COMMODITY_PRICE_UNAVAILABLE" and ds.commodity then
    print("Scrooge: no price available for " .. rowName(ds.commodity.d) .. " (sold out?), removed")
    removeDeal(ds.commodity.kind, ds.commodity.d)
    ds.commodity = nil
  end
  if e == "COMMODITY_SEARCH_RESULTS_UPDATED" and ds.commodity then
    local ok, err = pcall(onCommoditySearch, a1)
    if not ok then log("ERROR: " .. tostring(err)); ds.commodity = nil end
  end
  if e == "UI_ERROR_MESSAGE" and a2 and GetTime() - (lastPlace or 0) < 5 then print("Scrooge: server says: " .. tostring(a2)) end
  if e == "ITEM_SEARCH_RESULTS_UPDATED" and pendingHot then
    local ok, err = pcall(onHotRecheck, a1)
    if not ok then log("ERROR: " .. tostring(err)); pendingHot = nil end
  end
  if e == "ITEM_SEARCH_RESULTS_UPDATED" and pendingRelist then
    local ok, err = pcall(onRelistResults, a1)
    if not ok then log("ERROR: " .. tostring(err)); pendingRelist = nil end
  end
  if e == "ITEM_SEARCH_RESULTS_UPDATED" and pendingBuy then
    local ok, err = pcall(onRecheckResults, a1)
    if not ok then log("ERROR: " .. tostring(err)); pendingBuy = nil end
  end
  if e == "AUCTION_HOUSE_SHOW" then
    ahShown = true
    ahSession = ahSession + 1
    if not ds.active then setStatus("Auction house open. Old rows are re-checked when you buy.") end
  elseif e == "AUCTION_HOUSE_CLOSED" then
    ahShown = false
    if ds.active then
      if ds.phase == "search" then
        if ds.cur then ds.qi = ds.qi - 1; ds.cur = nil end
        ds.paused = true
        if ui.pauseBtn then ui.pauseBtn:SetText("Resume") end
        setStatus("Auction house closed. Scan paused at " .. ds.qi .. "/" .. #ds.queue .. "; reopen it and press Resume.")
      else
        finishDealScan("Auction house closed")
      end
    end
  end
  if e == "GET_ITEM_INFO_RECEIVED" then ui.dirty = true end
  if e == "COMMODITY_PRICE_UPDATED" then onCommodityPrice(a1, a2 or 0)
  elseif e == "COMMODITY_PURCHASE_SUCCEEDED" then onCommodityDone(true)
  elseif e == "COMMODITY_PURCHASE_FAILED" then onCommodityDone(false)
  elseif e == "AUCTION_HOUSE_SHOW_ERROR" then print("Scrooge: auction house error " .. tostring(a1)) end
  if not noisy[e] and not ds.active then log("Event fired: " .. e) end
  if ds.active then
    local ok, err = pcall(dsOnEvent, e, a1)
    if not ok then log("ERROR: " .. tostring(err)) end
  end
  if e == "REPLICATE_ITEM_LIST_UPDATE" and scan.active and scan.kind == "replicate" then
    scan.lastEvent = GetTime()
    log("Replicate update, items now: " .. tostring(C_AuctionHouse.GetNumReplicateItems()))
  elseif e == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" and scan.active and scan.kind == "browse" then
    local ok, err = pcall(onBrowseResults)
    if not ok then log("ERROR: " .. tostring(err)); scan.active = false end
  end
end)

ev:SetScript("OnUpdate", function()
  onUpdate()
  if ds.autoPaused and ds.active and not ds.commodity and not ds.waitBuyAll and ahOpen() then
    ds.autoPaused, ds.paused = nil, false
    if ui.pauseBtn then ui.pauseBtn:SetText("Pause") end
  end
  if ds.commodity and GetTime() - ds.commodity.sentAt > 6 then
    print("Scrooge: no reply from the auction house for " .. rowName(ds.commodity.d) .. ", purchase abandoned")
    pcall(C_AuctionHouse.CancelCommoditiesPurchase)
    ds.commodity = nil
  end
  if pendingRelist and GetTime() - pendingRelist.sentAt > 8 then
    print("Scrooge: no reply from the auction house, relist abandoned")
    pendingRelist = nil
  end
  if ds.active then
    local ok, err = pcall(dsTick)
    if not ok then
      log("ERROR: " .. tostring(err))
      finishDealScan("Error: " .. tostring(err))
    end
  end
  if ui.dirty and ui.frame and ui.frame:IsShown() and GetTime() >= (ui.nextRefresh or 0) then
    ui.dirty = false
    ui.nextRefresh = GetTime() + 0.7
    local ok, err = pcall(refreshAll)
    if not ok then log("ERROR refreshing list: " .. tostring(err)) end
  end
end)

local function sellAll()
  if not (MerchantFrame and MerchantFrame:IsShown()) then print("Scrooge: open a vendor window first"); return end
  local C = C_Container
  local numSlots = C.GetContainerNumSlots
  local sold, copper = 0, 0
  local log, stock = ledgerDB()
  local tracked, profit = 0, 0
  for bag = 0, 4 do
    for slot = 1, (numSlots(bag) or 0) do
      local info = C.GetContainerItemInfo(bag, slot)
      if info and info.hasNoValue and vendorPrice("item:" .. info.itemID) then
        ScroogeDB.noVendor = ScroogeDB.noVendor or {}
        ScroogeDB.noVendor[info.itemID] = true
        stock[info.itemID] = nil
        vendorCache[info.itemID] = nil
        print("Scrooge: " .. info.hyperlink .. " has no vendor value, it will no longer show up as a deal")
      end
      if info and not info.hasNoValue then
        local price = vendorPrice(info.hyperlink) or 0
        if price > 0 then
          C.UseContainerItem(bag, slot)
          sold = sold + 1
          local count = info.stackCount or 1
          copper = copper + price * count
          local st = stock[info.itemID]
          if st and st.qty > 0 then
            local n = math.min(count, st.qty)
            local cost = math.floor(st.cost * n / st.qty)
            local p = price * n - cost
            log[#log + 1] = { time = time(), kind = "sell", id = info.itemID, name = info.hyperlink, qty = n,
              total = price * n, profit = p }
            st.qty, st.cost = st.qty - n, st.cost - cost
            tracked, profit = tracked + n, profit + p
          end
        end
      end
    end
  end
  print("Scrooge: sold " .. sold .. " stacks for about " .. coin(copper) ..
    (tracked > 0 and (". Tracked items: " .. tracked .. ", profit " .. coin(profit)) or ""))
  ui.dirty = true
end

SLASH_SCROOGE1 = "/scrooge"
SlashCmdList["SCROOGE"] = function(msg)
  if not ui.frame then print("Scrooge: UI not built yet"); return end
  msg = string.lower(msg or "")
  local _, _, n = string.find(msg, "^max%s+(%d+)")
  if n then
    ScroogeDB.maxSearches = tonumber(n)
    print("Scrooge: will search at most " .. n .. " items per scan")
    return
  end
  if msg == "sellall" then sellAll(); return end
  if msg == "de" then deCmd.run(); return end
  if msg == "de mode" then deCmd.toggleMode(); return end
  if msg == "destats" or msg == "delog" then deCmd.show(msg == "delog" and "log" or "stats"); return end
  local _, _, dq = string.find(msg, "^de%s+max%s+([234])")
  if dq then deCmd.maxQuality(tonumber(dq)); return end
  local _, _, wcmd, warg = string.find(msg, "^(%a+)%s*(.*)")
  if wcmd == "watch" or wcmd == "unwatch" then
    local id = tonumber(string.match(warg, "item:(%d+)") or warg)
    if not id then print("Scrooge: usage: /scrooge " .. wcmd .. " [item link or item id]"); return end
    watchlist()[id] = wcmd == "watch" or nil
    print("Scrooge: " .. (wcmd == "watch" and "watching " or "no longer watching ") .. "item " .. id)
    return
  end
  if msg == "watchlist" then
    local n = 0
    for id in pairs(watchlist()) do
      n = n + 1
      local t = itemInfo("item:" .. id)
      print("Scrooge: watching " .. id .. " " .. tostring(t and t[2] or t and t[1] or ""))
    end
    print("Scrooge: " .. n .. " watched items (searched first in every scan)")
    return
  end
  if msg == "debug" then
    ui.frame:Show()
    ui.selectTab(7)
    return
  end
  if ui.frame:IsShown() then ui.frame:Hide() else ui.frame:Show(); ui.dirty = true end
end
