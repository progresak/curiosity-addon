-- Changes the AI proposes for the player: game settings (CVars), action bar layouts and keybindings.
-- Reply tags (encoded by the companion as key=value;key=value with %XX escapes):
--   {settings:autoLootDefault=1}   {bars:1=Lightning Bolt;12=-}   {bind:SHIFT-F=slot 5}
-- Each renders as a preview plus a link. Nothing changes until the player clicks it, never in combat,
-- and every change prints an [Undo] link.

local _, ns = ...
local S = {}
ns.Setup = S

local LINK, TEXT = "|cff4fb3ff", "|cffc8c8c8"
local function say(msg) ns.say(msg) end

---------------------------------------------------------------------------
-- Encoding helpers
---------------------------------------------------------------------------
local function dec(s) return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)) end
local function enc(s)
  return (tostring(s):gsub("[%%{}|:=;\n]", function(c) return string.format("%%%02X", c:byte()) end))
end
local function esc(s) return (tostring(s):gsub("|", "||")) end

local function parse(data)
  local list = {}
  for part in data:gmatch("[^;]+") do
    local k, v = part:match("^([^=]*)=(.*)$")
    if k then list[#list + 1] = { dec(k), dec(v) } end
  end
  return list
end

local function pack(list)
  local t = {}
  for _, e in ipairs(list) do t[#t + 1] = enc(e[1]) .. "=" .. enc(e[2]) end
  return table.concat(t, ";")
end

local function link(kind, data, label)
  return string.format("%s|Haddon:Curiosity:%s:%s|h[%s]|h|r", LINK, kind, data, label)
end

local function inCombat(what)
  if InCombatLockdown() then
    say("You're in combat, so " .. what .. " can't be changed now. Click the link again after combat.")
    return true
  end
end

---------------------------------------------------------------------------
-- Spells, macros, items and action slots
---------------------------------------------------------------------------
local BOOK = BOOKTYPE_SPELL or "spell"
local BANK = Enum and Enum.SpellBookSpellBank and Enum.SpellBookSpellBank.Player

-- Known, non-passive spells: name -> { id = spellID, pick = function }; later (higher) ranks win.
-- Also returns the names in spellbook order.
function S.Spellbook()
  local book, order = {}, {}
  local function add(name, id, passive, pick)
    if not name or name == "" or passive then return end
    if not book[name] then order[#order + 1] = name end
    book[name] = { id = id, pick = pick }
  end
  if C_SpellBook and C_SpellBook.GetNumSpellBookSkillLines and C_SpellBook.GetSpellBookItemInfo and BANK then
    for line = 1, C_SpellBook.GetNumSpellBookSkillLines() do
      local li = C_SpellBook.GetSpellBookSkillLineInfo(line)
      if li and not li.shouldHide then
        for i = li.itemIndexOffset + 1, li.itemIndexOffset + li.numSpellBookItems do
          local info = C_SpellBook.GetSpellBookItemInfo(i, BANK)
          local isSpell = info and (not Enum.SpellBookItemType or info.itemType == Enum.SpellBookItemType.Spell)
          if isSpell and not info.isOffSpec then
            add(info.name, info.spellID, info.isPassive, function() C_SpellBook.PickupSpellBookItem(i, BANK) end)
          end
        end
      end
    end
  elseif GetNumSpellTabs and GetSpellTabInfo then
    local nameOf = GetSpellBookItemName or GetSpellName
    for tab = 1, GetNumSpellTabs() do
      local _, _, offset, num = GetSpellTabInfo(tab)
      for i = (offset or 0) + 1, (offset or 0) + (num or 0) do
        local name = nameOf(i, BOOK)
        local id = GetSpellBookItemInfo and select(2, GetSpellBookItemInfo(i, BOOK))
        local passive = IsPassiveSpell and IsPassiveSpell(i, BOOK)
        add(name, id, passive, function() (PickupSpellBookItem or PickupSpell)(i, BOOK) end)
      end
    end
  end
  return book, order
end

local function macroIndex(name)
  local i = GetMacroIndexByName and GetMacroIndexByName(name)
  return i and i > 0 and i or nil
end

local function bagItemId(name)
  local C = C_Container
  local num = (C and C.GetContainerNumSlots) or GetContainerNumSlots
  local lower = name:lower()
  local bags = { 0, 1, 2, 3, 4 }
  if Enum and Enum.BagIndex and Enum.BagIndex.ReagentBag then bags[#bags + 1] = Enum.BagIndex.ReagentBag end
  for _, bag in ipairs(bags) do
    for slot = 1, (num(bag) or 0) do
      local link, id
      if C and C.GetContainerItemInfo then
        local info = C.GetContainerItemInfo(bag, slot)
        if info then link, id = info.hyperlink, info.itemID end
      elseif GetContainerItemLink then
        link = GetContainerItemLink(bag, slot)
        id = link and tonumber(link:match("item:(%d+)"))
      end
      local n = link and link:match("%[(.-)%]")
      if n and n:lower() == lower then return id end
    end
  end
end

local PickupItemFn = (C_Item and C_Item.PickupItem) or PickupItem
local PickupSpellFn = (C_Spell and C_Spell.PickupSpell) or PickupSpell

-- Resolves a name to something that can be put on the cursor: macro, spell, then an item in the bags.
local function resolve(name, book)
  local clean = name:gsub("%s*%(Rank %d+%)%s*$", "")
  if macroIndex(clean) then return "macro " .. clean, function() PickupMacro(macroIndex(clean)) end end
  local s = book[clean]
  if s then return clean, s.pick end
  local id = bagItemId(clean)
  if id then return clean .. " (item)", function() PickupItemFn(id) end end
end

local function spellName(id)
  if C_Spell and C_Spell.GetSpellName then return C_Spell.GetSpellName(id) end
  if C_Spell and C_Spell.GetSpellInfo then local i = C_Spell.GetSpellInfo(id); return i and i.name end
  return GetSpellInfo and (GetSpellInfo(id))
end

local function itemName(id)
  if C_Item and C_Item.GetItemNameByID then return C_Item.GetItemNameByID(id) end
  return GetItemInfo and (GetItemInfo(id))
end

-- What a slot holds, as text (nil when empty).
function S.ActionName(slot)
  if not HasAction(slot) then return nil end
  local kind, id = GetActionInfo(slot)
  if kind == "spell" then return spellName(id) or ("spell " .. tostring(id)) end
  if kind == "macro" then return "macro " .. (GetActionText(slot) or (GetMacroInfo(id)) or "?") end
  if kind == "item" then return (itemName(id) or ("item " .. tostring(id))) .. " (item)" end
  return kind or "?"
end

-- Binding command of an action slot, or nil (13-24 and stance pages have no own keys).
function S.SlotCommand(slot)
  if slot >= 1 and slot <= 12 then return "ACTIONBUTTON" .. slot end
  if slot >= 25 and slot <= 36 then return "MULTIACTIONBAR3BUTTON" .. (slot - 24) end
  if slot >= 37 and slot <= 48 then return "MULTIACTIONBAR4BUTTON" .. (slot - 36) end
  if slot >= 49 and slot <= 60 then return "MULTIACTIONBAR2BUTTON" .. (slot - 48) end
  if slot >= 61 and slot <= 72 then return "MULTIACTIONBAR1BUTTON" .. (slot - 60) end
end

function S.SlotKey(slot)
  local cmd = S.SlotCommand(slot)
  return cmd and GetBindingKey(cmd) or nil
end

-- A cursor-picker that puts the slot's current action back (used for undo).
local function snapshot(slot)
  if not HasAction(slot) then return false end
  local kind, id = GetActionInfo(slot)
  if kind == "spell" or kind == "macro" or kind == "item" then return { kind, id } end
  return nil -- something we can't restore (e.g. a companion): leave the slot alone on undo
end

local function placeFromCursor(slot)
  if not GetCursorInfo() then return false end
  PlaceAction(slot)
  ClearCursor() -- PlaceAction leaves the old action on the cursor
  return true
end

local function clearSlot(slot)
  ClearCursor()
  PickupAction(slot)
  ClearCursor()
end

---------------------------------------------------------------------------
-- Settings (CVars)
---------------------------------------------------------------------------
local function getCVar(n)
  if C_CVar and C_CVar.GetCVar then return C_CVar.GetCVar(n) end
  return GetCVar and GetCVar(n)
end
local function setCVar(n, v)
  if C_CVar and C_CVar.SetCVar then return C_CVar.SetCVar(n, v) end
  return SetCVar(n, v)
end

local function renderSettings(data)
  local out = { TEXT .. "Settings:|r" }
  for _, e in ipairs(parse(data)) do
    local now = getCVar(e[1])
    out[#out + 1] = TEXT .. "      " .. esc(e[1]) .. " = " .. esc(e[2]) ..
      (now == nil and " (unknown in this client)" or (" (now " .. esc(now) .. ")")) .. "|r"
  end
  out[#out + 1] = link("settings", data, "Apply settings")
  return out
end

function S.ApplySettings(data)
  if inCombat("settings") then return end
  local undo, done, unknown = {}, {}, {}
  for _, e in ipairs(parse(data)) do
    local name, value = e[1], e[2]
    local old = getCVar(name)
    if old == nil then
      unknown[#unknown + 1] = name
    elseif tostring(old) ~= value then
      local ok = pcall(setCVar, name, value)
      if ok then
        undo[#undo + 1] = { name, tostring(old) }
        done[#done + 1] = name .. " = " .. value
      else
        unknown[#unknown + 1] = name .. " (refused)"
      end
    end
  end
  local msg = #done > 0 and ("Settings changed: " .. esc(table.concat(done, ", ")) .. ". " ..
    link("settings", pack(undo), "Undo")) or "Nothing to change, those settings were already set."
  if #unknown > 0 then msg = msg .. " Not changed: " .. esc(table.concat(unknown, ", ")) .. "." end
  say(msg)
end

---------------------------------------------------------------------------
-- Action bars
---------------------------------------------------------------------------
-- Macro names created by a [Create macro] link in the same reply (they don't exist yet while previewing).
local pendingMacros = {}
local PENDING = " |cffffd100(click Create macro first)|r"

local function renderBars(data)
  local book = S.Spellbook()
  local out = { TEXT .. "Action bars:|r" }
  for _, e in ipairs(parse(data)) do
    local slot, want = tonumber(e[1]), e[2]
    local key = slot and S.SlotKey(slot)
    local now = slot and S.ActionName(slot)
    local what
    if want == "-" then
      what = "empty"
    elseif resolve(want, book) then
      what = esc(want)
    elseif pendingMacros[want] then
      what = "macro " .. esc(want) .. PENDING .. TEXT
    else
      what = esc(want) .. " |cffff6060(not found)|r" .. TEXT
    end
    out[#out + 1] = TEXT .. string.format("      slot %s%s: %s%s|r", e[1], key and (" [" .. key .. "]") or "",
      what, now and (" (now " .. esc(now) .. ")") or "")
  end
  out[#out + 1] = link("bars", data, "Place on bars")
  return out
end

function S.ApplyBars(data)
  if inCombat("action bars") then return end
  local book = S.Spellbook()
  local undo, placed, missing = {}, 0, {}
  for _, e in ipairs(parse(data)) do
    local slot, want = tonumber(e[1]), e[2]
    if slot then
      local before = snapshot(slot)
      local ok = false
      if want == "-" then
        clearSlot(slot); ok = true
      else
        local _, pick = resolve(want, book)
        if pick then
          ClearCursor()
          ok = pcall(pick) and placeFromCursor(slot)
        end
        if not ok then missing[#missing + 1] = want end
      end
      if ok then
        if before ~= nil and undo[slot] == nil then undo[slot] = before end
        placed = placed + 1
      end
    end
  end
  ClearCursor()
  CuriosityDB.barsUndo = undo
  local msg = placed > 0 and string.format("Placed %d action%s. %s", placed, placed == 1 and "" or "s",
    link("barsundo", "1", "Undo")) or "Nothing was placed."
  if #missing > 0 then msg = msg .. " Not found (not learned, or not in your bags): " .. esc(table.concat(missing, ", ")) .. "." end
  say(msg)
end

function S.UndoBars()
  if inCombat("action bars") then return end
  local undo = CuriosityDB.barsUndo
  if not undo or not next(undo) then say("Nothing to undo."); return end
  for slot, before in pairs(undo) do
    if before == false then
      clearSlot(slot)
    else
      ClearCursor()
      local kind, id = before[1], before[2]
      if kind == "spell" then pcall(PickupSpellFn, id)
      elseif kind == "macro" then pcall(PickupMacro, id)
      elseif kind == "item" then pcall(PickupItemFn, id) end
      placeFromCursor(slot)
    end
  end
  ClearCursor()
  CuriosityDB.barsUndo = nil
  say("Action bars put back the way they were.")
end

---------------------------------------------------------------------------
-- Keybindings
---------------------------------------------------------------------------
local function bindingLabel(action)
  if not action or action == "" then return "nothing" end
  local slot = action:match("^ACTIONBUTTON(%d+)$")
  if slot then return "slot " .. slot end
  local label = _G["BINDING_NAME_" .. action]
  if label then return label end
  local s = action:gsub("^SPELL ", ""):gsub("^MACRO ", "macro "):gsub("^ITEM ", "")
  return s
end

-- "slot 5" / "TOGGLEAUTORUN" / a macro, spell or item name -> binding action string
local function bindAction(target, book)
  local n = tonumber(target:match("^[Ss]lot%s*(%d+)$"))
  if n then return S.SlotCommand(n) end
  if target:match("^[A-Z][A-Z0-9_]+$") then return target end
  local clean = target:gsub("%s*%(Rank %d+%)%s*$", "")
  if macroIndex(clean) then return "MACRO " .. clean end
  if book[clean] then return "SPELL " .. clean end
  if bagItemId(clean) then return "ITEM " .. clean end
end

local function setBinding(key, action)
  if not action or action == "" then return SetBinding(key) end
  local kind, rest = action:match("^(%u+) (.+)$")
  if kind == "SPELL" and SetBindingSpell then return SetBindingSpell(key, rest) end
  if kind == "MACRO" and SetBindingMacro then return SetBindingMacro(key, rest) end
  if kind == "ITEM" and SetBindingItem then return SetBindingItem(key, rest) end
  return SetBinding(key, action)
end

local function saveBindings()
  local set = GetCurrentBindingSet and GetCurrentBindingSet()
  if set and SaveBindings then SaveBindings(set) end
end

local function renderBind(data)
  local book = S.Spellbook()
  local out = { TEXT .. "Keybindings:|r" }
  for _, e in ipairs(parse(data)) do
    local action = bindAction(e[2], book)
    local now = GetBindingAction(e[1])
    out[#out + 1] = TEXT .. "      " .. esc(e[1]) .. " -> " .. esc(e[2]) ..
      (action and "" or (pendingMacros[e[2]] and (PENDING .. TEXT) or " (not found)")) ..
      ((now and now ~= "" and now ~= action) and (" (replaces " .. esc(bindingLabel(now)) .. ")") or "") .. "|r"
  end
  out[#out + 1] = link("bind", data, "Apply keybindings")
  return out
end

-- raw: values are binding action strings (used by Undo), not names.
function S.ApplyBind(data, raw)
  if inCombat("keybindings") then return end
  local book = not raw and S.Spellbook() or nil
  local undo, done, failed = {}, {}, {}
  for _, e in ipairs(parse(data)) do
    local key, target = e[1], e[2]
    local action = raw and target or bindAction(target, book)
    if not action and not raw then
      failed[#failed + 1] = target
    else
      local old = GetBindingAction(key) or ""
      local ok, res = pcall(setBinding, key, action)
      if ok and res ~= false then
        undo[#undo + 1] = { key, old }
        done[#done + 1] = key .. " = " .. bindingLabel(action)
      else
        failed[#failed + 1] = key
      end
    end
  end
  if #done > 0 then saveBindings() end
  local msg = #done > 0 and ("Keys set: " .. esc(table.concat(done, ", ")) .. ". " .. link("bindraw", pack(undo), "Undo"))
    or "No keys were changed."
  if #failed > 0 then msg = msg .. " Couldn't bind: " .. esc(table.concat(failed, ", ")) .. "." end
  say(msg)
end

---------------------------------------------------------------------------
-- Hooks used by Core.lua
---------------------------------------------------------------------------
local RENDER = { settings = renderSettings, bars = renderBars, bind = renderBind }

function S.Render(text)
  wipe(pendingMacros)
  for name in text:gmatch("{macro:([^:{}]+):") do
    if not macroIndex(name) then pendingMacros[name] = true end
  end
  return (text:gsub("{(%a+):([^{}]*)}", function(kind, data)
    local fn = RENDER[kind]
    if not fn then return nil end -- not ours: leave it for the other tag handlers
    local ok, lines = pcall(fn, data)
    if not ok then return "(could not show the proposed " .. kind .. ": " .. esc(lines) .. ")" end
    return "\n" .. table.concat(lines, "\n") .. "\n"
  end))
end

function S.HandleLink(link)
  local kind, data = link:match("^addon:Curiosity:(%a+):(.*)$")
  local feature = ({ settings = "settings_apply", bars = "bars_place", barsundo = "undo", bind = "bind_apply",
    bindraw = "undo" })[kind]
  if feature then ns.Count(feature) end
  if kind == "settings" then S.ApplySettings(data)
  elseif kind == "bars" then S.ApplyBars(data)
  elseif kind == "barsundo" then S.UndoBars()
  elseif kind == "bind" then S.ApplyBind(data, false)
  elseif kind == "bindraw" then S.ApplyBind(data, true)
  else return false end
  return true
end

local TIPS = {
  settings = "Click: change these game settings (you get an Undo link)",
  bars = "Click: put these on your action bars (you get an Undo link)",
  barsundo = "Click: put your action bars back the way they were",
  bind = "Click: set these keys (you get an Undo link)",
  bindraw = "Click: put these keys back the way they were",
}

function S.Tooltip(link)
  local kind = link:match("^addon:Curiosity:(%a+):")
  return kind and TIPS[kind] and (TIPS[kind] .. "\nNot in combat.") or nil
end
