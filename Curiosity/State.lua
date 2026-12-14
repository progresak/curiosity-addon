-- Player state for the companion: quest log, completed quests, bags, bank, known recipes and talents.
-- Read-only use of normal game APIs; sent in the background through the pixel strip
-- (ns.SendState) so the AI can answer "what next?", "what can I craft?", "do I have...?".
-- Bank and recipes are only readable while that window is open, so they are kept per
-- character in CuriosityDB.chars and resent at login.

local _, ns = ...
local State = {}
ns.State = State

local REFRESH = 300 -- resend everything this often (seconds), in case a frame was missed

local C = C_Container
local NumSlots = (C and C.GetContainerNumSlots) or GetContainerNumSlots
local DIFF = { optimal = "o", medium = "y", easy = "g", trivial = "x", difficult = "x" }

local function charKey()
  local name = UnitName("player") or "?"
  local realm = (GetNormalizedRealmName and GetNormalizedRealmName()) or GetRealmName() or ""
  return realm ~= "" and (name .. "-" .. realm) or name
end

local function charDB()
  CuriosityDB.chars = CuriosityDB.chars or {}
  local key = charKey()
  local chars = CuriosityDB.chars
  local legacy = (UnitName("player") or "?") .. "-"   -- 0.3.0 saved "Name-" when the realm was empty
  if not chars[key] and chars[legacy] then chars[key], chars[legacy] = chars[legacy], nil end
  chars[key] = chars[key] or {}
  local db = chars[key]
  if db.bankVersion ~= 2 then -- 0.3.0 stored the reagent bag as "bank": drop it, the next bank visit refills it
    db.bank, db.bankVersion = nil, 2
  end
  return db
end

local function header() return "char=" .. charKey() .. "\n" end

local function clean(s) return (tostring(s or ""):gsub("[\t\n|]", " ")) end

---------------------------------------------------------------------------
-- Collectors
---------------------------------------------------------------------------
local function questLog()
  local lines = {}
  if GetQuestLogTitle and GetNumQuestLogEntries then
    for i = 1, GetNumQuestLogEntries() do
      local title, level, _, isHeader, _, isComplete, _, questID = GetQuestLogTitle(i)
      if title and not isHeader and questID then
        local objs = {}
        for j = 1, (GetNumQuestLeaderBoards(i) or 0) do
          local text, _, finished = GetQuestLogLeaderBoard(j, i)
          if text then objs[#objs + 1] = clean(text) .. (finished and " (done)" or "") end
        end
        local done = (isComplete == 1 or isComplete == true) and 1 or (isComplete == -1 and -1 or 0)
        lines[#lines + 1] = table.concat({ questID, level or 0, done, clean(title), table.concat(objs, "; ") }, "\t")
      end
    end
  elseif C_QuestLog and C_QuestLog.GetNumQuestLogEntries then
    for i = 1, C_QuestLog.GetNumQuestLogEntries() do
      local info = C_QuestLog.GetInfo(i)
      if info and not info.isHeader and info.questID then
        local objs = {}
        for _, o in ipairs(C_QuestLog.GetQuestObjectives(info.questID) or {}) do
          objs[#objs + 1] = clean(o.text) .. (o.finished and " (done)" or "")
        end
        local done = C_QuestLog.IsComplete(info.questID) and 1 or 0
        lines[#lines + 1] = table.concat({ info.questID, info.level or 0, done, clean(info.title),
          table.concat(objs, "; ") }, "\t")
      end
    end
  end
  return table.concat(lines, "\n")
end

local function completedQuests()
  local ids = {}
  if C_QuestLog and C_QuestLog.GetAllCompletedQuestIDs then
    ids = C_QuestLog.GetAllCompletedQuestIDs() or {}
  elseif GetQuestsCompleted then
    for id in pairs(GetQuestsCompleted() or {}) do ids[#ids + 1] = id end
  end
  table.sort(ids)
  return table.concat(ids, ",")
end

local function slotItem(bag, slot)
  if C and C.GetContainerItemInfo then
    local info = C.GetContainerItemInfo(bag, slot)
    if info then return info.itemID, info.stackCount end
  elseif GetContainerItemInfo then
    local _, count, _, _, _, _, link = GetContainerItemInfo(bag, slot)
    local id = link and tonumber(link:match("item:(%d+)"))
    if id then return id, count end
  end
end

local function countBags(bags)
  local counts = {}
  for _, bag in ipairs(bags) do
    for slot = 1, (NumSlots(bag) or 0) do
      local id, n = slotItem(bag, slot)
      if id then counts[id] = (counts[id] or 0) + (n or 1) end
    end
  end
  local parts = {}
  for id, n in pairs(counts) do parts[#parts + 1] = id .. ":" .. n end
  table.sort(parts)
  return table.concat(parts, ",")
end

-- Backpack + bags, plus the reagent bag on clients that have one (Forever: bag 5).
local function bagIds()
  local t = {}
  for b = 0, (NUM_BAG_SLOTS or 4) do t[#t + 1] = b end
  local reagent = Enum and Enum.BagIndex and Enum.BagIndex.ReagentBag
  if reagent then t[#t + 1] = reagent end
  return t
end

-- Bank slots + bank bags. Bank bags start after ALL equipped bags (incl. the reagent bag).
local function bankIds()
  local idx = Enum and Enum.BagIndex
  if idx and idx.Bank then
    local t = { idx.Bank }
    for i = 1, 12 do
      local id = idx["BankBag_" .. i]
      if id then t[#t + 1] = id end
    end
    if #t > 1 then return t end
  end
  local t = { BANK_CONTAINER or -1 }
  local first = (NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4) + 1
  for b = first, first + (NUM_BANKBAGSLOTS or 6) - 1 do t[#t + 1] = b end
  return t
end

-- Recipes of the open profession window, merged into the saved list (a search filter may hide some).
local function readTradeSkill()
  local prof, rank, maxRank, rows = nil, nil, nil, {}
  if GetTradeSkillLine and GetNumTradeSkills and (GetNumTradeSkills() or 0) > 0 then
    prof, rank, maxRank = GetTradeSkillLine()
    for i = 1, GetNumTradeSkills() do
      local name, kind, avail = GetTradeSkillInfo(i)
      if name and kind ~= "header" and kind ~= "subheader" then rows[name] = (DIFF[kind] or "?") .. (avail or 0) end
    end
  elseif C_TradeSkillUI and C_TradeSkillUI.GetAllRecipeIDs then
    local info = C_TradeSkillUI.GetBaseProfessionInfo and C_TradeSkillUI.GetBaseProfessionInfo()
    if info then prof, rank, maxRank = info.professionName, info.skillLevel, info.maxSkillLevel end
    local rel = { [0] = "o", [1] = "y", [2] = "g", [3] = "x" }
    for _, id in ipairs(C_TradeSkillUI.GetAllRecipeIDs() or {}) do
      local r = C_TradeSkillUI.GetRecipeInfo(id)
      if r and r.learned and r.name then rows[r.name] = (rel[r.relativeDifficulty] or "?") .. (r.numAvailable or 0) end
    end
  end
  return prof, rank, maxRank, rows
end

local function readCraft() -- Enchanting (and Beast Training) use the older Craft API in classic
  if not (GetNumCrafts and GetCraftDisplaySkillLine) or (GetNumCrafts() or 0) == 0 then return end
  local prof, rank, maxRank = GetCraftDisplaySkillLine()
  local rows = {}
  for i = 1, GetNumCrafts() do
    local name, _, kind, avail = GetCraftInfo(i)
    if name and kind ~= "header" then rows[name] = (DIFF[kind] or "?") .. (avail or 0) end
  end
  return prof, rank, maxRank, rows
end

local function saveProfession(prof, rank, maxRank, rows)
  if not prof or not next(rows or {}) then return false end
  local db = charDB()
  db.recipes = db.recipes or {}
  local p = db.recipes[prof] or { list = {} }
  p.rank, p.max, p.at = rank, maxRank, time()
  for name, v in pairs(rows) do p.list[name] = v end
  db.recipes[prof] = p
  return true
end

local function recipesText()
  local out = {}
  for prof, p in pairs(charDB().recipes or {}) do
    out[#out + 1] = string.format("#%s\t%s\t%s", prof, tostring(p.rank or "?"), tostring(p.max or "?"))
    local names = {}
    for name in pairs(p.list or {}) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do out[#out + 1] = clean(name) .. "\t" .. p.list[name] end
  end
  return table.concat(out, "\n")
end

-- Talent trees: readable at any time, the talent window doesn't need to be open.
-- Format: "free=N" then per tree "#Name\tspent" and "tier\tcolumn\trank\tmax\tname" for every talent.
local function talentsText()
  if not (GetNumTalentTabs and GetTalentInfo) then return "" end
  local group = GetActiveTalentGroup and GetActiveTalentGroup() or nil
  local free = UnitCharacterPoints and select(1, UnitCharacterPoints("player")) or nil
  if GetUnspentTalentPoints then
    local ok, v = pcall(GetUnspentTalentPoints, false, false, group)
    if ok and v then free = v end
  end
  local out = { "free=" .. tostring(free or "?") }
  for tab = 1, (GetNumTalentTabs() or 0) do
    -- The return order of GetTalentTabInfo differs between client versions; the first string is the name.
    local tabName
    for _, v in ipairs({ GetTalentTabInfo(tab) }) do
      if type(v) == "string" then tabName = v; break end
    end
    local rows, spent = {}, 0
    local n = GetNumTalents and GetNumTalents(tab) or 0
    for i = 1, n do
      local name, _, tier, column, rank, maxRank = GetTalentInfo(tab, i, false, false, group)
      if name then
        spent = spent + (rank or 0)
        rows[#rows + 1] = table.concat({ tier or 0, column or 0, rank or 0, maxRank or 0, clean(name) }, "\t")
      end
    end
    table.sort(rows, function(a, b)
      local ta, ca = a:match("^(%d+)\t(%d+)")
      local tb, cb = b:match("^(%d+)\t(%d+)")
      ta, ca, tb, cb = tonumber(ta), tonumber(ca), tonumber(tb), tonumber(cb)
      if ta ~= tb then return ta < tb end
      return ca < cb
    end)
    out[#out + 1] = "#" .. clean(tabName or ("Tree " .. tab)) .. "\t" .. spent
    for _, r in ipairs(rows) do out[#out + 1] = r end
  end
  if #out == 1 then return "" end
  return table.concat(out, "\n")
end

-- Action bars: "shown=<extra bars>" then "slot\tname\tkey" for every filled slot or slot with a key.
local function barsText()
  local S = ns.Setup
  if not S then return "" end
  local out = {}
  if GetActionBarToggles then
    local bl, br, r, r2 = GetActionBarToggles()
    local shown = {}
    if bl then shown[#shown + 1] = "bottom left (61-72)" end
    if br then shown[#shown + 1] = "bottom right (49-60)" end
    if r then shown[#shown + 1] = "right (25-36)" end
    if r2 then shown[#shown + 1] = "right 2 (37-48)" end
    out[1] = "shown=" .. table.concat(shown, ", ")
  end
  for slot = 1, 120 do
    local name, key = S.ActionName(slot), S.SlotKey(slot)
    if name or key then out[#out + 1] = table.concat({ slot, clean(name or ""), clean(key or "") }, "\t") end
  end
  return table.concat(out, "\n")
end

local function spellsText()
  if not ns.Setup then return "" end
  local _, order = ns.Setup.Spellbook()
  local names = {}
  for _, n in ipairs(order) do names[#names + 1] = clean(n) end
  return table.concat(names, "\n")
end

---------------------------------------------------------------------------
-- Sending (debounced: many events fire in bursts)
---------------------------------------------------------------------------
-- Gear snapshots use item strings, not IDs: suffixes, sockets and enchants matter.
local Item = C_Item or {}
local infoFor = Item.GetItemInfo or GetItemInfo
local bankOpen, choosing = false, false
local waiting = {}

local function public(v)
  if not (issecretvalue and issecretvalue(v)) then return v end
end

local function field(v)
  return (clean(public(v)):gsub("\r", " "))
end

local function tooltip(item)
  local tip = C_TooltipInfo.GetHyperlink(item)
  local out, size, numbers = {}, 0, {}
  for _, line in ipairs(tip.lines) do
    local text = field(line.leftText) .. " " .. field(line.rightText)
    text = text:gsub("%s+$", "")
    local t = text:lower()
    -- Only parse whole combat-stat lines; never turn proc text into base damage.
    local low, high = t:match("^(%d+)%s*%-%s*(%d+) damage")
    if low then numbers.MIN_DAMAGE, numbers.MAX_DAMAGE = tonumber(low), tonumber(high) end
    local speed = field(line.rightText):lower():match("^speed%s+(%d+%.?%d*)$")
    local dps = t:match("^%((%d+%.?%d*) damage per second%)$")
    local armor = t:match("^(%d+) armor$")
    if speed then numbers.WEAPON_SPEED = tonumber(speed) end
    if dps then numbers.WEAPON_DPS = tonumber(dps) end
    if armor then numbers.ARMOR = tonumber(armor) end
    if t:find("^equip:") or t:find("^use:") or t:find("chance on hit:") or t:find("set:")
        or t:find("%(%d+/%d+%)") or t:find("damage per second") or t:find("%d+ damage")
        or t:find("speed %d") or t:find("enchant") or t:find("socket") or t:find("gem:") then
      if size + #text > 240 then break end
      out[#out + 1], size = text, size + #text + 2
    end
  end
  return table.concat(out, "; "), numbers
end

local function statsFor(item, extra)
  local stats, parts = {}, {}
  local result = (Item.GetItemStats or GetItemStats)(item, stats)
  if not result and not next(stats) then error("stats unavailable") end
  stats = result or stats
  for k, v in pairs(extra or {}) do parts[#parts + 1] = k .. "=" .. v end
  for k, v in pairs(stats) do
    if type(public(v)) == "number" then parts[#parts + 1] = field(k) .. "=" .. v end
  end
  table.sort(parts)
  return table.concat(parts, ",")
end

local function addItem(rows, key, link, gearOnly)
  local item = public(link) and (link:match("|H(item:%d+[^|%s]*)|h") or link:match("^(item:%d+[^|%s]*)$"))
  if not item then rows[1] = "v1:partial"; return end
  local ok, name, _, quality, level, required, _, subtype, _, loc, _, price = pcall(infoFor, item)
  if not ok or not public(name) then
    local known, _, _, _, instantLoc = pcall(Item.GetItemInfoInstant or GetItemInfoInstant, item)
    if gearOnly and known and public(instantLoc) == "" then return end
    rows[1] = "v1:partial"
    name = link:match("|h%[(.-)%]|h")
  elseif gearOnly and field(loc) == "" then return end
  local gotTip, tip, extra = pcall(tooltip, item)
  local gotStats, stats = pcall(statsFor, item, extra)
  if field(loc) ~= "" and (not gotStats or not gotTip) then rows[1] = "v1:partial" end
  local usable, count = "?", nil
  if key:match("^choice:") and GetQuestItemInfo then
    local success, _, _, quantity, _, canUse = pcall(GetQuestItemInfo, "choice", tonumber(key:match("%d+")))
    if success then count = tonumber(public(quantity) or "") end
    if success and public(canUse) ~= nil then usable = canUse and "yes" or "no" end
  end
  rows[#rows + 1] = table.concat({ key, item, field(name), field(loc), field(quality), field(level),
    field(required), field(subtype), field(price), gotStats and stats or "", gotTip and tip or "", usable }, "\t") .. (count and ("\t" .. count) or "")
end

function ns.CaptureGearLinks(text)
  local rows = { "v1" }
  for link in (text or ""):gmatch("|Hitem:%d+[^|%s]*|h.-|h") do
    if #rows > 4 then rows[1] = "v1:partial"; break end
    if not pcall(addItem, rows, "link:" .. #rows, link) then rows[1] = "v1:partial" end
  end
  if #rows > 1 then return table.concat(rows, "\n") end
end

-- Cache misses on Shift-click are common for auction links. Retry only the latest question.
local currentLink
function ns.QueueGearLinks(text, token)
  currentLink = token
  local previous
  local function send(attempt)
    if currentLink ~= token then return end
    local data = ns.CaptureGearLinks(text)
    if not data then return end
    if previous ~= data then
      previous = data
      local tagged = data:gsub("\nlink:", "\nlink:" .. token .. ":")
      ns.SendState("gearlinks", header() .. tagged, attempt == 0)
    end
    if data:match("^v1:partial") and attempt < 3 then
      C_Timer.After(0.5 * (attempt + 1), function() send(attempt + 1) end)
    end
    return true
  end
  return send(0)
end

local function snapshot(kind)
  local rows = { "v1" }
  if kind == "rewards" then
    if not choosing then waiting[kind] = nil; return "v1:closed" end
    local count = GetNumQuestChoices()
    for i = 1, count do addItem(rows, "choice:" .. i, GetQuestItemLink("choice", i)) end
  elseif kind == "gear" then
    for slot = 1, 19 do
      local link = GetInventoryItemLink("player", slot)
      if link or (GetInventoryItemID and GetInventoryItemID("player", slot)) then
        addItem(rows, "eq:" .. slot, link)
      end
    end
  else
    local bank = kind == "bankgear"
    if bank and not bankOpen then return charDB().bankgear end
    local getLink = (C and C.GetContainerItemLink) or GetContainerItemLink
    if not (getLink or (C and C.GetContainerItemInfo) or GetContainerItemInfo) then return end
    local capacity = 0
    for _, bag in ipairs(bank and bankIds() or bagIds()) do
      local slots = NumSlots(bag) or 0
      capacity = capacity + slots
      for slot = 1, slots do
        local link = getLink and getLink(bag, slot)
        local occupied = link
        if not link and C and C.GetContainerItemInfo then
          occupied = C.GetContainerItemInfo(bag, slot)
          link = occupied and occupied.hyperlink
        elseif not link and GetContainerItemInfo then
          local texture, _, _, _, _, _, hyperlink = GetContainerItemInfo(bag, slot)
          occupied, link = texture or hyperlink, hyperlink
        end
        if occupied then addItem(rows, (bank and "bank:" or "bag:") .. bag .. ":" .. slot, link, true) end
      end
    end
    if bank and capacity == 0 then return charDB().bankgear end
  end
  -- An unavailable API cannot be fixed by retrying every unrelated item event forever.
  if rows[1] == "v1" then waiting[kind] = nil
  else waiting[kind] = (waiting[kind] or 0) + 1 end
  local data = table.concat(rows, "\n")
  if kind == "bankgear" then charDB().bankgear = data end
  return data
end

local SENDERS = {
  gear = function() return snapshot("gear") end,
  baggear = function() return snapshot("baggear") end,
  bankgear = function() return snapshot("bankgear") end,
  rewards = function() return snapshot("rewards") end,
  quests = function() return questLog() end,
  done = function() return completedQuests() end,
  bags = function() return countBags(bagIds()) end,
  bank = function() return charDB().bank end,
  recipes = function() return recipesText() end,
  talents = function() return talentsText() end,
  bars = function() return barsText() end,
  spells = function() return spellsText() end,
}

local pending, lastSent = {}, {}
-- A question can arrive before the delayed quest event or before the background queue drains.
-- Flush the active choice list in front of it. Closing a quest invalidates old choices too.
function ns.FlushRewards()
  if not choosing and lastSent.rewards == "v1:closed" then return false end
  local data = snapshot("rewards")
  if choosing or lastSent.rewards then ns.SendState("rewards", header() .. data, true) end
  lastSent.rewards = data
  return choosing
end

-- force: send even if unchanged (periodic refresh, in case a frame was missed).
local function schedule(kind, delay, force)
  if pending[kind] then return end
  pending[kind] = true
  C_Timer.After(delay or 2, function()
    pending[kind] = nil
    local ok, data = pcall(SENDERS[kind])
    if ok and data and data ~= "" and ns.SendState and (force or data ~= lastSent[kind]) then
      lastSent[kind] = data
      ns.SendState(kind, header() .. data)
    end
  end)
end

-- The completed-quest list can be long, so it only goes out at login and after a turn-in.
function State:SendAll(includeDone)
  for kind in pairs(SENDERS) do
    if kind ~= "done" or includeDone then schedule(kind, 3, true) end
  end
end

local events = CreateFrame("Frame")
for _, e in ipairs({ "PLAYER_LOGIN", "PLAYER_EQUIPMENT_CHANGED", "GET_ITEM_INFO_RECEIVED",
  "ITEM_DATA_LOAD_RESULT", "QUEST_COMPLETE", "QUEST_FINISHED", "QUEST_ITEM_UPDATE", "QUEST_LOG_UPDATE", "QUEST_TURNED_IN", "BAG_UPDATE_DELAYED",
  "BANKFRAME_OPENED", "BANKFRAME_CLOSED", "PLAYERBANKSLOTS_CHANGED", "TRADE_SKILL_SHOW", "TRADE_SKILL_UPDATE",
  "CRAFT_SHOW", "CRAFT_UPDATE", "SKILL_LINES_CHANGED",
  "CHARACTER_POINTS_CHANGED", "PLAYER_TALENT_UPDATE", "ACTIVE_TALENT_GROUP_CHANGED", "PLAYER_LEVEL_UP",
  "ACTIONBAR_SLOT_CHANGED", "UPDATE_BINDINGS", "SPELLS_CHANGED", "LEARNED_SPELL_IN_TAB", "UPDATE_MACROS",
  "PLAYER_INTERACTION_MANAGER_FRAME_SHOW", "PLAYER_INTERACTION_MANAGER_FRAME_HIDE" }) do
  pcall(events.RegisterEvent, events, e)
end
local BANKER = Enum and Enum.PlayerInteractionType and Enum.PlayerInteractionType.Banker

local function readBank()
  schedule("bankgear", 0.5)
  local data = countBags(bankIds())
  if data ~= "" then charDB().bank = data; schedule("bank", 2) end
end

events:SetScript("OnEvent", function(_, event, arg1)
  if ns.NeedsSetup and ns.NeedsSetup() then return end
  if event == "PLAYER_LOGIN" then
    C_Timer.After(8, function() State:SendAll(true) end) -- after the UI settles
    C_Timer.NewTicker(REFRESH, function() State:SendAll() end)
  elseif event == "PLAYER_EQUIPMENT_CHANGED" then
    schedule("gear", 0.5)
  elseif event == "GET_ITEM_INFO_RECEIVED" or event == "ITEM_DATA_LOAD_RESULT" then
    for kind, attempts in pairs(waiting) do if attempts <= 3 then schedule(kind, 0.5) end end
  elseif event == "QUEST_COMPLETE" or (event == "QUEST_ITEM_UPDATE" and choosing) then
    choosing = true
    schedule("rewards", 0.1)
  elseif event == "QUEST_FINISHED" then
    choosing = false
    schedule("rewards", 0.1)
  elseif event == "QUEST_LOG_UPDATE" then
    schedule("quests", 3)
  elseif event == "QUEST_TURNED_IN" then
    choosing = false
    schedule("rewards", 0.1)
    schedule("done", 5); schedule("quests", 3)
  elseif event == "BAG_UPDATE_DELAYED" then
    schedule("bags", 3)
    schedule("baggear", 1)
    if bankOpen then readBank() end
  elseif event == "BANKFRAME_OPENED"
      or (event == "PLAYER_INTERACTION_MANAGER_FRAME_SHOW" and BANKER and arg1 == BANKER) then
    bankOpen = true
    pcall(snapshot, "bankgear")
    readBank()
  elseif event == "PLAYERBANKSLOTS_CHANGED" then
    if bankOpen then readBank() end
  elseif event == "BANKFRAME_CLOSED"
      or (event == "PLAYER_INTERACTION_MANAGER_FRAME_HIDE" and BANKER and arg1 == BANKER) then
    bankOpen = false
    waiting.bankgear = nil
  elseif event == "TRADE_SKILL_SHOW" or event == "TRADE_SKILL_UPDATE" then
    local ok, prof, rank, maxRank, rows = pcall(readTradeSkill)
    if ok and saveProfession(prof, rank, maxRank, rows) then schedule("recipes", 3) end
  elseif event == "CHARACTER_POINTS_CHANGED" or event == "PLAYER_TALENT_UPDATE"
      or event == "ACTIVE_TALENT_GROUP_CHANGED" or event == "PLAYER_LEVEL_UP" then
    schedule("talents", 3)
  elseif event == "ACTIONBAR_SLOT_CHANGED" or event == "UPDATE_BINDINGS" or event == "UPDATE_MACROS" then
    schedule("bars", 4)
  elseif event == "SPELLS_CHANGED" or event == "LEARNED_SPELL_IN_TAB" then
    schedule("spells", 5); schedule("bars", 5)
  elseif event == "CRAFT_SHOW" or event == "CRAFT_UPDATE" then
    local ok, prof, rank, maxRank, rows = pcall(readCraft)
    if ok and saveProfession(prof, rank, maxRank, rows) then schedule("recipes", 3) end
  end
end)