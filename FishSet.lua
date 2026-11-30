local name, Addon = ...

-- Global Variables --
-- Casts per hour used to estimate hourly earnings. Midnight zones have
-- faster fishing, so they use a higher rate.
local HOURLY_CATCH_MIDNIGHT = 500
local HOURLY_CATCH_DEFAULT = 300

local EXPANSION_MIDNIGHT = LE_EXPANSION_MIDNIGHT or 11

local GetItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

-- Expansion an item belongs to (GetItemInfo's 15th return). Saved on the item
-- stats so it only has to be looked up once; if the item isn't cached yet,
-- ask the client to load it and try again on a later refresh.
local function GetItemExpansion(itemStats)
  if itemStats.expansionID == nil and itemStats.itemID then
    local expansionID = select(15, GetItemInfo(itemStats.itemID))
    if expansionID then
      itemStats.expansionID = expansionID
    elseif C_Item and C_Item.RequestLoadItemDataByID then
      C_Item.RequestLoadItemDataByID(itemStats.itemID)
    end
  end
  return itemStats.expansionID
end

-- A region counts as a Midnight zone when most of what was caught there
-- (weighted by count, junk included) are Midnight items. This needs no list
-- of zone names and works with any client language.
local function IsMidnightRegion(regionStats)
  local midnightCount, knownCount = 0, 0
  for _, itemStats in pairs(regionStats.fishCounts or {}) do
    local expansionID = GetItemExpansion(itemStats)
    if expansionID then
      local count = itemStats.count or 0
      knownCount = knownCount + count
      if expansionID == EXPANSION_MIDNIGHT then
        midnightCount = midnightCount + count
      end
    end
  end
  return knownCount > 0 and midnightCount * 2 > knownCount
end

-- Measured fishing speed. A cast that lands within CAST_GAP_MAX seconds of
-- the previous one counts as continuous fishing: the gap is added to the
-- region's timed seconds and the cast's item count to its timed count.
-- Longer gaps (re-applying a lure, moving, AFK) are ignored.
-- The rate is in items per hour (not casts), so multi-fish casts are covered.
local CAST_GAP_MAX = 23           -- 20s max channel + cast/loot overhead
local MIN_TIMED_SECONDS = 300     -- need 5 min of data before trusting it

local lastCastTime, lastCastRegion -- in-memory only; GetTime() resets per session

local function GetHourlyCatchTarget(regionStats)
  local seconds = regionStats.timedSeconds or 0
  if seconds >= MIN_TIMED_SECONDS then
    return (regionStats.timedCount or 0) / seconds * 3600, true
  end
  -- Not enough measured data yet: fall back to a per-expansion estimate.
  return IsMidnightRegion(regionStats) and HOURLY_CATCH_MIDNIGHT or HOURLY_CATCH_DEFAULT, false
end

local function NormalizeRegionName(regionName)
  if type(regionName) ~= "string" then
    return "Unknown Region"
  end

  local normalized = regionName
  if strtrim then
    normalized = strtrim(normalized)
  end

  if normalized == "" then
    return "Unknown Region"
  end

  return normalized
end

local function IsZeroHourlyItem(itemName)
  return itemName == "杂项" or itemName == "垃圾"
end

function Addon.GetItemPriceFromSource(source, itemID)
  if not itemID then return nil end
  if source == "Auctionator" then
    if Auctionator and Auctionator.API and Auctionator.API.v1 then
      return Auctionator.API.v1.GetAuctionPriceByItemID("FishingStats", itemID)
    end
  elseif source == "TSM" then
    if TSM_API then
      return TSM_API.GetCustomPriceValue("DBMinBuyout", "i:" .. itemID)
    end
  end
  return nil
end

function Addon.GetItemPrice(itemID)
  if not itemID then return 0 end
  local cfg = FishingStatsDB.config or {}
  local primary   = cfg.primarySource   or "Auctionator"
  local secondary = cfg.secondarySource or "TSM"
  local price = Addon.GetItemPriceFromSource(primary, itemID)
  if (not price or price == 0) and secondary ~= "None" and secondary ~= primary then
    price = Addon.GetItemPriceFromSource(secondary, itemID)
  end
  return price or 0
end

-- Item price cache; points at FishingStatsDB.prices once InitDB() has run.
local priceCache

local function GetCurrentItemPrice(itemID)
  if not itemID then return 0 end
  if priceCache[itemID] then return priceCache[itemID] end
  local price = Addon.GetItemPrice(itemID)
  if price and price > 0 then
    priceCache[itemID] = price
  end
  return price or 0
end
Addon.GetCachedItemPrice = GetCurrentItemPrice

local function SortRegionItems(items)
  table.sort(items, function(a, b)
    if a.estimatedHourlyEarn ~= b.estimatedHourlyEarn then
      return a.estimatedHourlyEarn > b.estimatedHourlyEarn
    end

    if a.count ~= b.count then
      return a.count > b.count
    end

    return a.itemName < b.itemName
  end)
end

local function SortRegions(regions)
  table.sort(regions, function(a, b)
    if a.estimatedHourlyEarn ~= b.estimatedHourlyEarn then
      return a.estimatedHourlyEarn > b.estimatedHourlyEarn
    end

    if a.totalEarn ~= b.totalEarn then
      return a.totalEarn > b.totalEarn
    end

    return a.regionName < b.regionName
  end)
end

-- Init --
local function InitDB()
  FishingStatsDB = FishingStatsDB or {}
  FishingStatsDB.fishCounts = FishingStatsDB.fishCounts or {}
  FishingStatsDB.prices = FishingStatsDB.prices or {}
  FishingStatsDB.earn = FishingStatsDB.earn or 0
  FishingStatsDB.regionStats = FishingStatsDB.regionStats or {}
  FishingStatsDB.dailyStats = FishingStatsDB.dailyStats or {}
  FishingStatsDB.meta = FishingStatsDB.meta or {}
  FishingStatsDB.meta.dataVersion = 2
  FishingStatsDB.config = FishingStatsDB.config or {}
  FishingStatsDB.config.primarySource   = FishingStatsDB.config.primarySource   or "Auctionator"
  FishingStatsDB.config.secondarySource = FishingStatsDB.config.secondarySource or "TSM"
  priceCache = FishingStatsDB.prices
end

local f = CreateFrame("Frame")
f:RegisterEvent("ADDON_LOADED")
f:RegisterEvent("AUCTION_HOUSE_CLOSED")
f:SetScript("OnEvent", function(_, event, addonName)
  if event == "ADDON_LOADED" and addonName == "FishingStats" then
    InitDB()
  elseif event == "AUCTION_HOUSE_CLOSED" then
    wipe(priceCache)
    Addon.PreloadFishPrices()
    if Addon.RefreshRegionWindow then
      Addon.RefreshRegionWindow()
    end
  end
end)

function Addon.GetCurrentFishingRegion()
  local regionName = nil

  if GetRealZoneText then
    regionName = GetRealZoneText()
  end

  if NormalizeRegionName(regionName) == "Unknown Region" and GetZoneText then
    regionName = GetZoneText()
  end

  return NormalizeRegionName(regionName)
end

function Addon.EnsureRegionStats(regionName)
  local resolvedRegionName = NormalizeRegionName(regionName)
  local regionStats = FishingStatsDB.regionStats[resolvedRegionName]

  if not regionStats then
    regionStats = {
      regionName = resolvedRegionName,
      totalCount = 0,
      totalEarn = 0,
      fishCounts = {},
    }
    FishingStatsDB.regionStats[resolvedRegionName] = regionStats
  end

  regionStats.regionName = regionStats.regionName or resolvedRegionName
  regionStats.totalCount = regionStats.totalCount or 0
  regionStats.totalEarn = regionStats.totalEarn or 0
  regionStats.fishCounts = regionStats.fishCounts or {}

  return regionStats, resolvedRegionName
end

function Addon.RecordRegionCatch(regionName, itemID, itemName, count, totalEarn, expansionID)
  if not itemName then
    return
  end

  local safeCount = count or 0
  local safeEarn = totalEarn or 0
  local regionStats = Addon.EnsureRegionStats(regionName)
  local itemStats = regionStats.fishCounts[itemName]

  if not itemStats then
    itemStats = {
      itemID = itemID,
      count = 0,
      totalEarn = 0,
    }
    regionStats.fishCounts[itemName] = itemStats
  end

  if itemID and not itemStats.itemID then
    itemStats.itemID = itemID
  end
  if expansionID and itemStats.expansionID == nil then
    itemStats.expansionID = expansionID
  end

  itemStats.count = (itemStats.count or 0) + safeCount
  itemStats.totalEarn = (itemStats.totalEarn or 0) + safeEarn
  regionStats.totalCount = (regionStats.totalCount or 0) + safeCount
  regionStats.totalEarn = (regionStats.totalEarn or 0) + safeEarn
end

-- Called once per fishing loot session with the number of items recorded.
function Addon.RecordCastTiming(regionName, itemCount)
  local regionStats, resolvedRegionName = Addon.EnsureRegionStats(regionName)
  local now = GetTime()

  if lastCastTime and lastCastRegion == resolvedRegionName then
    local gap = now - lastCastTime
    if gap > 0 and gap <= CAST_GAP_MAX then
      regionStats.timedSeconds = (regionStats.timedSeconds or 0) + gap
      regionStats.timedCount = (regionStats.timedCount or 0) + (itemCount or 0)
    end
  end

  lastCastTime, lastCastRegion = now, resolvedRegionName
end

function Addon.RecordDailyEarn(count, earn)
  local dateKey = date("%Y-%m-%d")
  local daily = FishingStatsDB.dailyStats
  if not daily[dateKey] then
    daily[dateKey] = { totalCount = 0, totalEarn = 0 }
  end
  daily[dateKey].totalCount = (daily[dateKey].totalCount or 0) + count
  daily[dateKey].totalEarn  = (daily[dateKey].totalEarn  or 0) + earn
end

function Addon.GetDailyEarnData()
  local result = {}
  for dateKey, stats in pairs(FishingStatsDB.dailyStats or {}) do
    table.insert(result, {
      dateKey    = dateKey,
      totalCount = stats.totalCount or 0,
      totalEarn  = stats.totalEarn  or 0,
    })
  end
  table.sort(result, function(a, b) return a.dateKey > b.dateKey end)
  return result
end

function Addon.DeleteRegionStats(regionName)
  local resolvedRegionName = NormalizeRegionName(regionName)

  if not FishingStatsDB.regionStats[resolvedRegionName] then
    return false
  end

  FishingStatsDB.regionStats[resolvedRegionName] = nil
  return true
end

function Addon.GetRegionMetrics(regionName)
  local resolvedRegionName = NormalizeRegionName(regionName)
  local regionStats = FishingStatsDB.regionStats[resolvedRegionName]

  if not regionStats then
    return {
      regionName = resolvedRegionName,
      totalCount = 0,
      totalEarn = 0,
      estimatedHourlyEarn = 0,
      items = {},
    }
  end

  local totalCount = regionStats.totalCount or 0
  local totalEarn = regionStats.totalEarn or 0
  local estimatedHourlyEarn = 0
  local items = {}
  local hourlyCatchTarget, catchRateMeasured = GetHourlyCatchTarget(regionStats)

  for itemName, itemStats in pairs(regionStats.fishCounts or {}) do
    local itemCount = itemStats.count or 0
    local itemTotalEarn = itemStats.totalEarn or 0
    local itemCatchPercent = 0
    local itemHourlyEarn = 0
    local itemHourlyValue = 0

    if totalCount > 0 then
      itemCatchPercent = itemCount / totalCount * 100
      if not IsZeroHourlyItem(itemName) then
        itemHourlyValue = GetCurrentItemPrice(itemStats.itemID) * itemCount
        itemHourlyEarn = itemHourlyValue / totalCount * hourlyCatchTarget
      end
    end

    estimatedHourlyEarn = estimatedHourlyEarn + itemHourlyEarn

    table.insert(items, {
      itemID = itemStats.itemID,
      itemName = itemName,
      count = itemCount,
      totalEarn = itemTotalEarn,
      catchPercent = itemCatchPercent,
      estimatedHourlyEarn = itemHourlyEarn,
    })
  end

  SortRegionItems(items)

  return {
    regionName = regionStats.regionName or resolvedRegionName,
    totalCount = totalCount,
    totalEarn = totalEarn,
    estimatedHourlyEarn = estimatedHourlyEarn,
    hourlyCatchRate = hourlyCatchTarget,     -- items per hour used above
    catchRateMeasured = catchRateMeasured,   -- true = measured, false = estimate
    timedSeconds = regionStats.timedSeconds or 0,
    items = items,
  }
end

function Addon.GetRegionOverviewData()
  local overview = {}

  for regionName in pairs(FishingStatsDB.regionStats or {}) do
    local metrics = Addon.GetRegionMetrics(regionName)
    table.insert(overview, {
      regionName = metrics.regionName,
      totalCount = metrics.totalCount,
      totalEarn = metrics.totalEarn,
      estimatedHourlyEarn = metrics.estimatedHourlyEarn,
    })
  end

  SortRegions(overview)
  return overview
end

function Addon.GetRegionDetailData(regionName)
  return Addon.GetRegionMetrics(regionName)
end

--- Load Fish Price ---

function Addon.PreloadFishPrices()
  local cfg = FishingStatsDB.config or {}
  if cfg.primarySource == "None" and cfg.secondarySource == "None" then
    print("FishingStats: No price source configured. Prices will be unavailable.")
    return
  end

  -- Preload prices for every item that has actually been caught.
  for _, regionStats in pairs(FishingStatsDB.regionStats or {}) do
    for itemName, itemStats in pairs(regionStats.fishCounts or {}) do
      local itemID = itemStats.itemID
      if itemID and not IsZeroHourlyItem(itemName) and not priceCache[itemID] then
        local price = Addon.GetItemPrice(itemID)
        if price and price > 0 then
          priceCache[itemID] = price
        end
      end
    end
  end
  print("FishingStats: Price preload complete.")
end
