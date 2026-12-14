-- Curiosity core: transport and message routing.
-- Game -> PC: a strip of coloured cells in the top-left corner (read by the companion).
-- PC -> Game: load-on-demand "ring" addons whose chunk.lua the companion rewrites.
-- The addon never sends input anywhere; it only draws pixels and loads its own files.
-- Window.lua (Curiosity window) and Minimap.lua (button + settings menu) build on ns.* below.

local ADDON_NAME, ns = ...
local HISTORY_MAX = 100

---------------------------------------------------------------------------
-- Pixel protocol. MUST match companion/curiosity/pixel.py
---------------------------------------------------------------------------
local CELL, COLS, ROWS = 4, 96, 4
local SYNC = {
  {3,0,3}, {0,3,0}, {1,1,1}, {2,2,2},
  {3,0,3}, {0,3,0}, {1,2,1}, {2,1,2},
}
local NSYNC = #SYNC
local CAPACITY = math.floor((COLS * ROWS - NSYNC) * 6 / 8) -- 282 bytes per frame
local MAGIC = 0xC1
local MAX_PAYLOAD = CAPACITY - 6                            -- magic, seq, len(2), crc(2)

local HOLD_MSG, HOLD_HB = 0.6, 0.5   -- seconds a frame stays on screen
local HOLD_STATE = 0.4                -- background state frames (a lost one is resent on the next change)
local REPLY_TIMEOUT = 120
-- Every chunk the app writes says which questions it has heard. Not heard this long after asking: the
-- app isn't running (or can't see the game).
local HEARD_TIMEOUT = 30

-- Seconds between ring loads, by how long the newest question has waited.
-- A typical reply takes 3-10 s, so this costs about 5-8 slots per question.
local function pollInterval(age)
  if age < 2.5 then return nil end
  if age < 20 then return 1.0 end
  if age < 60 then return 3.0 end
  return 8.0
end
local PART_SIZE = 240

local band, rshift = bit.band, bit.rshift
-- Forever uses the modern namespaced API; fall back to old globals for other clients.
local LoadAddOnFn = (C_AddOns and C_AddOns.LoadAddOn) or LoadAddOn
local GetItemInfoFn = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetSpellLinkFn = (C_Spell and C_Spell.GetSpellLink) or GetSpellLink

local state = {
  nonce = nil,
  seq = 0,
  nextMsgId = 1,
  ringNext = 1,
  outQueue = {},
  stateQueue = {},   -- background player-state frames (quests, bags, recipes)
  stateVer = 0,
  sinceHeartbeat = 0,
  waiting = {},      -- msgId -> GetTime() when sent
  seen = {},         -- reply ids already shown
  lastRecv = 0,
  heard = 0,
  lastPoll = 0,
  stats = { frames = 0, loads = 0, stale = 0, replies = 0 },
}


---------------------------------------------------------------------------
-- Usage counters (anonymous telemetry). Counts only: no text, names or places.
-- Sent as a U| frame (see sendUsage below); the app turns increases into events.
-- Codes MUST match FEATURES in native/crates/curiosity-core/src/telemetry.rs.
---------------------------------------------------------------------------
local FEATURE_CODE = {
  ask_slash = "s", ask_window = "w", window_open = "o", new_conversation = "n",
  macro_create = "m", map_waypoint = "p", npc_link = "l", npc_target = "t",
  settings_apply = "g", bars_place = "b", bind_apply = "k", undo = "u",
  mode_chat = "c", mode_window = "x", mode_both = "y",
}
local MAX_ERRORS = 4
local usage = { counts = {}, errors = {}, errorOrder = {}, errorsOther = 0, dirty = false }

function ns.Count(feature)
  local code = FEATURE_CODE[feature]
  if not code then return end
  usage.counts[code] = (usage.counts[code] or 0) + 1
  usage.dirty = true
end

-- A short hash of the error message with numbers stripped: groups the same error, never sends its text.
local function fingerprint(msg)
  local h = 5381
  for i = 1, #msg do h = (h * 33 + msg:byte(i)) % 65536 end
  return string.format("%04x", h)
end

local function errorType(msg)
  if msg:find("attempt to index", 1, true) then return "index" end
  if msg:find("attempt to call", 1, true) then return "call" end
  if msg:find("arithmetic", 1, true) then return "arith" end
  if msg:find("nil value", 1, true) then return "nil" end
  return "other"
end

-- kind is "blocked" for ADDON_ACTION_BLOCKED/FORBIDDEN, otherwise derived from the message.
function ns.CountError(msg, kind)
  msg = tostring(msg or "")
  local file, line = msg:match("([%w_]+%.lua):(%d+):")
  local key = string.format("%s:%s:%s:%s", file or "?", line or "0", kind or errorType(msg),
    fingerprint((msg:gsub("%d+", ""))))
  if usage.errors[key] then
    usage.errors[key] = usage.errors[key] + 1
  elseif #usage.errorOrder < MAX_ERRORS then
    usage.errorOrder[#usage.errorOrder + 1] = key
    usage.errors[key] = 1
  else
    usage.errorsOther = usage.errorsOther + 1
  end
  usage.dirty = true
end

-- Lua errors in Curiosity's own files; every other error goes on to the previous handler untouched.
if geterrorhandler and seterrorhandler then
  local previous = geterrorhandler()
  seterrorhandler(function(msg, ...)
    if type(msg) == "string" and msg:find("AddOns[/\\]Curiosity[/\\]") then pcall(ns.CountError, msg) end
    if previous then return previous(msg, ...) end
  end)
end

-- U|nonce|v=<addon version>|u=s:2,m:1|e=Core.lua:812:nil:3fa9:1;...|eo=<other errors>
-- Counts are cumulative for this UI session (nonce): a lost frame loses nothing.
local function usageFrame()
  local u = {}
  for code, n in pairs(usage.counts) do u[#u + 1] = code .. ":" .. n end
  table.sort(u)
  local e = {}
  for _, key in ipairs(usage.errorOrder) do e[#e + 1] = key .. ":" .. usage.errors[key] end
  local version = (C_AddOns and C_AddOns.GetAddOnMetadata or GetAddOnMetadata)(ADDON_NAME, "Version") or "?"
  return string.format("U|%s|v=%s|u=%s|e=%s|eo=%d", state.nonce, version, table.concat(u, ","),
    table.concat(e, ";"), usage.errorsOther)
end

-- Command output: always the chat frame.
local function say(msg)
  DEFAULT_CHAT_FRAME:AddMessage("|cfff2b23cCuriosity:|r " .. tostring(msg))
end
ns.say = say

---------------------------------------------------------------------------
-- Output routing: chat frame (whisper look), Curiosity window, or both
---------------------------------------------------------------------------
local NAME = "|cfff2b23c[Curiosity]|r"

local function chatColor(kind)
  local info = ChatTypeInfo and ChatTypeInfo[kind]
  if info then return info.r, info.g, info.b end
  return 1, 0.5, 1
end
ns.chatColor = chatColor

function ns.Mode()
  return (CuriosityDB and CuriosityDB.output) or "chat"
end

-- kind: "in" (the AI), "out" (player), "note" (timing, errors, notices about the conversation)
function ns.Output(kind, text)
  local mode = ns.Mode()
  if mode ~= "window" or not ns.Window then
    if kind == "in" then
      DEFAULT_CHAT_FRAME:AddMessage(NAME .. " whispers: " .. text, chatColor("WHISPER"))
    elseif kind == "out" then
      DEFAULT_CHAT_FRAME:AddMessage(" ") -- small gap: a new question starts here
      DEFAULT_CHAT_FRAME:AddMessage("To " .. NAME .. ": " .. text, chatColor("WHISPER_INFORM"))
    else
      say(text)
    end
  end
  -- Keep the window's conversation complete even when replies are routed to chat.
  if ns.Window and (kind ~= "note" or mode ~= "chat") then
    ns.Window:Add(kind, text, time(), kind == "in" and mode ~= "chat")
  end
  if CuriosityDB and kind ~= "note" then
    local h = CuriosityDB.history
    h[#h + 1] = { k = kind, t = text, at = time() }
    while #h > HISTORY_MAX do table.remove(h, 1) end
  end
end

local function whisperIn(text) ns.Output("in", text) end
local function whisperOut(text) ns.Output("out", text) end
local function notice(text) ns.Output("note", text) end

---------------------------------------------------------------------------
-- Map waypoints: {map:Zone,x,y,Label} -> clickable [Show on map] link
---------------------------------------------------------------------------
local mapIdByName

local function mapIdForZone(zone)
  if not (C_Map and C_Map.GetMapChildrenInfo) then return nil end
  if not mapIdByName then
    mapIdByName = {}
    -- Azeroth, Kalimdor, Eastern Kingdoms and Forever's extra roots (same list Attune uses).
    for _, root in ipairs({ 947, 1414, 1415, 1463, 1464 }) do
      local children = C_Map.GetMapChildrenInfo(root, nil, true)
      for _, info in ipairs(children or {}) do
        local key = info.name and info.name:lower()
        if key and not mapIdByName[key] then mapIdByName[key] = info.mapID end
      end
    end
  end
  local key = strtrim(zone):lower()
  return mapIdByName[key] or mapIdByName["the " .. key] or mapIdByName[(key:gsub("^the ", ""))]
end

local WAY_COLOR = "|cff4fb3ff"

local function mapLink(zone, x, y, label)
  local mapID = mapIdForZone(zone)
  if not mapID then return "" end -- coordinates are already in the text
  label = (label or zone):gsub("[:|]", "")
  return string.format(" %s|Haddon:Curiosity:way:%d:%s:%s:%s|h[Show on map]|h|r", WAY_COLOR, mapID, x, y, label)
end

local function setWaypoint(mapID, x, y, label)
  local where = string.format("%s (%.1f, %.1f)", label, x, y)
  local info = C_Map and C_Map.GetMapInfo and C_Map.GetMapInfo(mapID)
  if info then where = string.format("%s, %s (%.1f, %.1f)", label, info.name, x, y) end

  local set = false
  if C_Map and C_Map.SetUserWaypoint and UiMapPoint
      and (not C_Map.CanSetUserWaypointOnMap or C_Map.CanSetUserWaypointOnMap(mapID)) then
    C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(mapID, x / 100, y / 100))
    if C_SuperTrack and C_SuperTrack.SetSuperTrackedUserWaypoint then
      C_SuperTrack.SetSuperTrackedUserWaypoint(true)
    end
    set = true
  end
  if TomTom and TomTom.AddWaypoint then
    TomTom:AddWaypoint(mapID, x / 100, y / 100, { title = label, from = "Curiosity" })
    set = true
  end
  -- Never open or move the world map from addon code (OpenWorldMap / SetMapID): that taints the
  -- map's pins, and Blizzard's own pin updates later get blocked in combat
  -- (ADDON_ACTION_BLOCKED Button:SetPassThroughButtons). The player opens the map with M.
  if set then
    if SOUNDKIT and SOUNDKIT.UI_MAP_WAYPOINT_CONTROL_CLICK then PlaySound(SOUNDKIT.UI_MAP_WAYPOINT_CONTROL_CLICK) end
    say("Waypoint set: " .. where .. ". Follow the arrow on your screen, or press M to see it on the map.")
  else
    say("Can't place a waypoint on this map. " .. where)
  end
end

---------------------------------------------------------------------------
-- NPC tags: {npc:Name,ID} -> "Name [Target]" in the text; the portrait button itself
-- lives in Bar.lua.
---------------------------------------------------------------------------
local NPC_COLOR = "|cffffd100"
local function npcLink(name)
  return string.format("%s%s|r %s|Haddon:Curiosity:npc:%s|h[Target]|h|r", NPC_COLOR, name, NPC_COLOR, name)
end

---------------------------------------------------------------------------
-- Macros: {macro:Name:<percent-encoded body>} -> the macro text + [Create macro] link.
-- Creating happens only on the player's click; never in combat (the game forbids it then).
---------------------------------------------------------------------------
local MACRO_ICON = 134400 -- question mark; with #showtooltip the icon follows the spell
local MACRO_TEXT_COLOR, MACRO_LINK_COLOR = "|cffc8c8c8", "|cff4fb3ff"
local pendingMacro

local function decodeMacro(s)
  return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function macroBlock(name, enc)
  local out = { MACRO_TEXT_COLOR .. "Macro \"" .. name .. "\":|r" }
  for line in (decodeMacro(enc) .. "\n"):gmatch("(.-)\n") do
    out[#out + 1] = MACRO_TEXT_COLOR .. "      " .. line:gsub("|", "||") .. "|r"
  end
  out[#out + 1] = string.format("%s|Haddon:Curiosity:macro:%s:%s|h[Create macro]|h|r", MACRO_LINK_COLOR, name, enc)
  return "\n" .. table.concat(out, "\n") .. "\n"
end

local macroEvents = CreateFrame("Frame")

function ns.MakeMacro(name, enc, replace, deferred)
  if not (CreateMacro and GetMacroIndexByName and GetNumMacros) then
    say("This client doesn't let addons create macros. Copy the text into /macro by hand.")
    return
  end
  if InCombatLockdown() then
    pendingMacro = { name, enc, replace }
    macroEvents:RegisterEvent("PLAYER_REGEN_ENABLED")
    say("You're in combat: the macro \"" .. name .. "\" will be created when combat ends.")
    return
  end
  local body = decodeMacro(enc)
  local index = GetMacroIndexByName(name)
  local verb
  if index and index > 0 then
    if not replace then
      say(string.format("You already have a macro named \"%s\". %s|Haddon:Curiosity:macroreplace:%s:%s|h[Replace it]|h|r",
        name, MACRO_LINK_COLOR, name, enc))
      return
    end
    local _, icon = GetMacroInfo(index)
    local ok, err = pcall(EditMacro, index, name, icon or MACRO_ICON, body)
    if not ok then say("Couldn't change the macro: " .. tostring(err)); return end
    verb = "updated"
  else
    local numAccount, numChar = GetNumMacros()
    local perChar = (numChar or 0) < (MAX_CHARACTER_MACROS or 18)
    if not perChar and (numAccount or 0) >= (MAX_ACCOUNT_MACROS or 120) then
      say("All your macro slots are full. Delete one in /macro and click [Create macro] again.")
      return
    end
    local ok, res = pcall(CreateMacro, name, MACRO_ICON, body, perChar)
    if not (ok and res) then ok, res = pcall(CreateMacro, name, "INV_MISC_QUESTIONMARK", body, perChar) end
    if not (ok and res) then say("Couldn't create the macro: " .. tostring(res)); return end
    index = res
    verb = perChar and "created (character macro)" or "created (account macro, your character slots are full)"
  end
  if not deferred and PickupMacro then
    pcall(PickupMacro, index)
    say("Macro \"" .. name .. "\" " .. verb .. ". It's on your cursor: click an action bar slot to place it.")
  else
    say("Macro \"" .. name .. "\" " .. verb .. ". Drag it from /macro onto an action bar.")
  end
end

macroEvents:SetScript("OnEvent", function(self)
  self:UnregisterEvent("PLAYER_REGEN_ENABLED")
  local p = pendingMacro
  pendingMacro = nil
  if p then ns.MakeMacro(p[1], p[2], p[3], true) end
end)

-- Handles |Haddon:Curiosity:...|h links (chat frame, via EventRegistry, and the Curiosity window).
function ns.HandleLink(link)
  if ns.Setup and ns.Setup.HandleLink(link) then return true end
  local mname, menc = link:match("^addon:Curiosity:macro:([^:]+):(.+)$")
  if mname then ns.Count("macro_create"); ns.MakeMacro(mname, menc, false); return true end
  mname, menc = link:match("^addon:Curiosity:macroreplace:([^:]+):(.+)$")
  if mname then ns.Count("macro_create"); ns.MakeMacro(mname, menc, true); return true end
  local mapID, x, y, label = link:match("^addon:Curiosity:way:(%d+):([%d.]+):([%d.]+):?(.*)$")
  if mapID then
    ns.Count("map_waypoint")
    setWaypoint(tonumber(mapID), tonumber(x), tonumber(y), label ~= "" and label or "Waypoint")
    return true
  end
  local npc = link:match("^addon:Curiosity:npc:(.+)$")
  if npc then
    ns.Count("npc_link")
    if ns.Bar then ns.Bar:Arm(npc) end
    return true
  end
end

function ns.LinkTooltip(link)
  local setupTip = ns.Setup and ns.Setup.Tooltip(link)
  if setupTip then return setupTip end
  local mname = link:match("^addon:Curiosity:macro:([^:]+):") or link:match("^addon:Curiosity:macroreplace:([^:]+):")
  if mname then
    return "Macro \"" .. mname .. "\"\nClick: save it in your macros and put it on your cursor,\nthen click an action bar slot to place it"
  end
  local npc = link:match("^addon:Curiosity:npc:(.+)$")
  if npc then return npc .. "\nClick: highlight " .. npc .. "'s portrait next to the chat (click the portrait to target)" end
  local mapID, x, y, label = link:match("^addon:Curiosity:way:(%d+):([%d.]+):([%d.]+):?(.*)$")
  if not mapID then return nil end
  local info = C_Map and C_Map.GetMapInfo and C_Map.GetMapInfo(tonumber(mapID))
  return string.format("%s\n%s (%s, %s)\nClick: set a waypoint (press M to see it on the map)", label,
    info and info.name or "", x, y)
end

if EventRegistry and EventRegistry.RegisterCallback then
  EventRegistry:RegisterCallback("SetItemRef", function(_, link)
    if type(link) ~= "string" or (issecretvalue and issecretvalue(link)) then return end
    if link:find("addon:Curiosity:", 1, true) then ns.HandleLink(link) end
  end)
end

-- Replies use tags like {item:2678}, {spell:2550} and {map:Zone,x,y,Label}; turn them into real links.
local function renderTags(text)
  if ns.Setup then text = ns.Setup.Render(text) end
  text = text:gsub("{macro:([^:{}]+):([^{}]*)}", macroBlock)
  text = text:gsub("{map:([^,{}]+),([%d.]+),([%d.]+),?([^{}]*)}", function(zone, x, y, label)
    return mapLink(zone, x, y, label ~= "" and label or zone)
  end)
  text = text:gsub("{npc:([^,{}]+),?%d*}", npcLink)
  text = text:gsub("{item:(%d+)}", function(id)
    local _, link = GetItemInfoFn(tonumber(id))
    return link or ("[item " .. id .. "]")
  end)
  text = text:gsub("{spell:(%d+)}", function(id)
    local link = GetSpellLinkFn and GetSpellLinkFn(tonumber(id))
    return link or ("[spell " .. id .. "]")
  end)
  return text
end

local function showReply(text)
  local ids = {}
  for id in text:gmatch("{item:(%d+)}") do ids[#ids + 1] = tonumber(id) end

  local done, pending = false, 0
  local function finish()
    if done or pending > 0 then return end
    done = true
    local ok, out = pcall(renderTags, text)
    if not ok then
      notice("|cffff4040could not render links:|r " .. tostring(out))
      out = text
    end
    -- One chat entry per reply; list lines indented under the first line.
    local lines = {}
    for line in (out .. "\n"):gmatch("(.-)\n") do
      line = strtrim(line)
      if line ~= "" then
        if #lines > 0 and line:sub(1, 1) == "-" then line = "   " .. line end
        lines[#lines + 1] = line
      end
    end
    if #lines > 0 then whisperIn(table.concat(lines, "\n")) end
    if ns.Bar then pcall(ns.Bar.FromReply, ns.Bar, text) end
  end

  if Item and Item.CreateFromItemID then
    for _, id in ipairs(ids) do
      if not GetItemInfoFn(id) then
        local item = Item:CreateFromItemID(id)
        if not item:IsItemEmpty() then
          pending = pending + 1
          item:ContinueOnItemLoad(function() pending = pending - 1; finish() end)
        end
      end
    end
  end
  if pending > 0 then
    C_Timer.After(3, function() pending = 0; finish() end) -- unknown ids never load
  end
  finish()
end

---------------------------------------------------------------------------
-- Context snapshot sent with every question
---------------------------------------------------------------------------
local SKIP_HEADERS = { "weapon", "armor", "language", "class" }

local function contextLine()
  local parts = {}
  local function add(k, v)
    if v ~= nil and v ~= "" then parts[#parts + 1] = k .. "=" .. tostring(v) end
  end
  add("name", UnitName("player"))
  add("lvl", UnitLevel("player"))
  add("class", (UnitClass("player")))
  add("race", (UnitRace("player")))
  add("faction", (UnitFactionGroup("player")))
  add("zone", GetRealZoneText())
  add("sub", GetSubZoneText())
  pcall(function()
    local mapID = C_Map.GetBestMapForUnit("player")
    if mapID then
      add("map", mapID)
      local pos = C_Map.GetPlayerMapPosition(mapID, "player")
      if pos then add("pos", string.format("%.1f,%.1f", pos.x * 100, pos.y * 100)) end
    end
  end)
  add("copper", GetMoney())
  pcall(function()
    local skills, skip = {}, false
    for i = 1, GetNumSkillLines() do
      local name, isHeader, _, rank, _, _, maxRank = GetSkillLineInfo(i)
      if isHeader then
        local lower = (name or ""):lower()
        skip = false
        for _, s in ipairs(SKIP_HEADERS) do if lower:find(s) then skip = true end end
      elseif name and not skip then
        skills[#skills + 1] = name .. ":" .. tostring(rank) .. "/" .. tostring(maxRank)
      end
    end
    add("skills", table.concat(skills, ","))
  end)
  local _, build, _, toc = GetBuildInfo()
  add("build", build)
  add("toc", toc)
  return table.concat(parts, ";")
end

---------------------------------------------------------------------------
-- Pixel strip
---------------------------------------------------------------------------
local strip = CreateFrame("Frame", "CuriosityStrip", nil)
strip:SetFrameStrata("TOOLTIP")
strip:SetFrameLevel(9999)
strip:SetSize(COLS * CELL, ROWS * CELL)

local cells = {}
for i = 0, COLS * ROWS - 1 do
  local t = strip:CreateTexture(nil, "OVERLAY")
  t:SetSize(CELL, CELL)
  t:SetPoint("TOPLEFT", strip, "TOPLEFT", (i % COLS) * CELL, -math.floor(i / COLS) * CELL)
  if t.SetSnapToPixelGrid then t:SetSnapToPixelGrid(true) end
  t:SetColorTexture(0, 0, 0, 1)
  cells[i] = t
end

local LEVEL = { 0, 1 / 3, 2 / 3, 1 }
local function paintCell(i, r, g, b)
  cells[i]:SetColorTexture(LEVEL[r + 1], LEVEL[g + 1], LEVEL[b + 1], 1)
end

for i, c in ipairs(SYNC) do paintCell(i - 1, c[1], c[2], c[3]) end

-- One UI unit == one physical pixel, regardless of the user's UI scale.
local function placeStrip()
  local _, h = GetPhysicalScreenSize()
  if h and h > 0 then strip:SetScale(768 / h) end
  strip:ClearAllPoints()
  strip:SetPoint("TOPLEFT", UIParent, "TOPLEFT", 0, 0)
end

local function fletcher16(bytes, n)
  local s1, s2 = 0, 0
  for i = 1, n do
    s1 = (s1 + bytes[i]) % 255
    s2 = (s2 + s1) % 255
  end
  return s2 * 256 + s1
end

local function paintFrame(payload)
  state.seq = (state.seq + 1) % 256
  local n = #payload
  if n > MAX_PAYLOAD then payload = payload:sub(1, MAX_PAYLOAD); n = MAX_PAYLOAD end
  local bytes = { MAGIC, state.seq, rshift(n, 8), band(n, 255) }
  for i = 1, n do bytes[#bytes + 1] = payload:byte(i) end
  local c = fletcher16(bytes, #bytes)
  bytes[#bytes + 1] = rshift(c, 8)
  bytes[#bytes + 1] = band(c, 255)
  for i = #bytes + 1, CAPACITY do bytes[i] = 0 end

  local cell = NSYNC
  for i = 1, CAPACITY, 3 do
    local v = bytes[i] * 65536 + bytes[i + 1] * 256 + bytes[i + 2]
    for s = 3, 0, -1 do
      local x = band(rshift(v, s * 6), 63)
      paintCell(cell, rshift(x, 4), band(rshift(x, 2), 3), band(x, 3))
      cell = cell + 1
    end
  end
  state.stats.frames = state.stats.frames + 1
end

local function countWaiting()
  local n = 0
  for _ in pairs(state.waiting) do n = n + 1 end
  return n
end

local function heartbeat()
  return string.format("H|%s|%d|%d|%d", state.nonce, state.ringNext, countWaiting(), state.lastRecv)
end

---------------------------------------------------------------------------
-- Ring (PC -> game)
---------------------------------------------------------------------------
local function ringName(k) return string.format("Curiosity_Ring_%04d", k) end

-- Readiness: a short silent control must finish while a long one still plays.
local function wavProbe(folder, name, cb)
  if not (C_Sound and C_Sound.IsPlaying and PlaySoundFile and StopSound) then cb(nil); return end
  local handles = {}
  for i, file in ipairs({'idle','ready',name}) do
    local ok, played, h = pcall(PlaySoundFile, 'Interface\\AddOns\\'..folder..'\\'..file..'.wav', 'Master')
    if ok and played and h then handles[i] = h end
  end
  C_Timer.After(0.12, function()
    local result = {}
    for i, h in pairs(handles) do
      local ok, active = pcall(C_Sound.IsPlaying, h)
      if ok then result[i] = active end
      pcall(StopSound, h)
    end
    if result[1] ~= false or result[2] ~= true then cb(nil); return end
    -- An empty signal file may return no sound handle. Only controls must play.
    cb(result[3] == true)
  end)
end
-- End WAV probe
local wavBusy, wavFailures, wavBank = false, 0, 0
local function loadNextChunk(manual)
  local size = Curiosity_RingSize or 0
  if size == 0 then
    if manual then say("No ring installed. Run the companion's install command.") end
    return
  end
  if state.ringNext > size then
    if not state.ringWarned then
      state.ringWarned = true
      say("All " .. size .. " message slots are used up. Type /cur reload (out of combat) to continue.")
    end
    return
  end
  if state.ringNext == math.floor(size * 0.9) then
    say("Message slots almost used up (" .. state.ringNext .. "/" .. size .. "). /cur reload when convenient.")
  end
  local name = ringName(state.ringNext)
  state.ringNext = state.ringNext + 1
  state.stats.loads = state.stats.loads + 1
  local ok, reason = LoadAddOnFn(name)
  if not ok and manual then say("Loading " .. name .. " failed: " .. tostring(reason)) end
end

-- Called by the companion-written chunk.lua files.
-- heard: the highest message id the app has heard (newer apps); it ends the "is the app running" wait.
function Curiosity_Inbox(chunk, nonce, entries, heard)
  state.lastChunk = chunk
  if nonce ~= state.nonce then
    state.stats.stale = state.stats.stale + 1
    return
  end
  if type(heard) == "number" and heard > state.heard then state.heard = heard end
  for _, e in ipairs(entries or {}) do
    local sent = e.re and state.waiting[e.re]
    if e.re then state.waiting[e.re] = nil end -- any reply to a message ends its wait
    if e.id and not state.seen[e.id] then
      state.seen[e.id] = true
      if e.id > state.lastRecv then state.lastRecv = e.id end
      state.stats.replies = state.stats.replies + 1
      local ok, err = pcall(showReply, e.text or "")
      if not ok then
        -- Never lose a reply silently: show it raw plus the error.
        notice("|cffff4040could not render reply:|r " .. tostring(err))
        whisperIn((e.text or ""):gsub("\n", " "))
      end
      if sent and CuriosityDB.showTiming then
        notice(string.format("round trip %.1f s (chunk %d)", GetTime() - sent, chunk))
      end
    end
  end
end

---------------------------------------------------------------------------
-- Sending
---------------------------------------------------------------------------
function ns.NeedsSetup()
  return (Curiosity_RingSize or 0) == 0
end

local function sendMessage(text)
  if ns.NeedsSetup() then
    if ns.Window then ns.Window:ShowSetup() end
    return false
  end
  text = strtrim(text or "")
  if text == "" then return false end
  if not state.nonce then
    say("Not ready yet, try again in a moment.")
    return false
  end
  if state.ringNext > (Curiosity_RingSize or 0) then
    say("Reload your UI outside combat with /cur reload before asking another question.")
    return false
  end
  local id = state.nextMsgId
  state.nextMsgId = id + 1
  local ctx = contextLine()
  if ns.FlushRewards then
    local ok, active = pcall(ns.FlushRewards)
    ctx = ctx .. ";rewards=" .. (ok and (active and "open" or "closed") or "unknown")
  end
  if ns.QueueGearLinks and text:find("|Hitem:", 1, true) then
    local token = state.nonce .. ":" .. id
    local ok, linked = pcall(ns.QueueGearLinks, text, token)
    if ok and linked then ctx = ctx .. ";compare_gear=link:" .. token .. ":1" end
  end
  local data = "ctx:" .. ctx .. "\n" .. text
  local total = math.ceil(#data / PART_SIZE)
  for p = 1, total do
    state.outQueue[#state.outQueue + 1] =
      string.format("M|%d|%d|%d|", id, p, total) .. data:sub((p - 1) * PART_SIZE + 1, p * PART_SIZE)
  end
  state.waiting[id] = GetTime()
  whisperOut(text)
  return true
end
ns.Send = sendMessage

-- Player state (quest log, bags, bank, recipes) goes out in the background, between
-- chat messages and heartbeats. A newer version of a kind replaces its queued parts.
local STATE_PART = 230
function ns.SendState(kind, data, urgent)
  if ns.NeedsSetup() then return end
  local keep = {}
  for _, f in ipairs(state.stateQueue) do
    if f.kind ~= kind then keep[#keep + 1] = f end
  end
  state.stateQueue = keep
  state.stateVer = (state.stateVer % 9999) + 1
  local total = math.max(1, math.ceil(#data / STATE_PART))
  for p = 1, total do
    local frame = string.format("S|%s|%d|%d|%d|", kind, state.stateVer, p, total)
      .. data:sub((p - 1) * STATE_PART + 1, p * STATE_PART)
    if urgent then
      state.outQueue[#state.outQueue + 1] = frame
    elseif kind == "rewards" or kind == "gear" then
      table.insert(keep, p, { kind = kind, frame = frame })
    else
      keep[#keep + 1] = { kind = kind, frame = frame }
    end
  end
end

function ns.IsWaiting()
  return next(state.waiting) ~= nil
end

-- The AI keeps one conversation for as long as the companion runs. This asks the companion
-- to forget it and start fresh (C|new frame); the visible history is kept.
function ns.NewConversation()
  if not state.nonce then return end
  state.outQueue[#state.outQueue + 1] = "C|new"
  ns.Count("new_conversation")
  notice("--- new conversation: Curiosity has forgotten the earlier messages ---")
end

local function sendTestPattern()
  local t = {}
  for b = 0, 255 do t[#t + 1] = string.char(b) end
  state.outQueue[#state.outQueue + 1] = "T|" .. table.concat(t)
  say("Test pattern queued. The companion should log 'test pattern OK'.")
end

---------------------------------------------------------------------------
-- Main loop
---------------------------------------------------------------------------
local driver = CreateFrame("Frame") -- keeps running when the strip is hidden
local holdLeft = 0
driver:SetScript("OnUpdate", function(_, elapsed)
  if not state.nonce or ns.NeedsSetup() then return end
  holdLeft = holdLeft - elapsed
  if holdLeft <= 0 then
    local p = table.remove(state.outQueue, 1)
    if p then
      holdLeft = HOLD_MSG
    elseif #state.stateQueue > 0 and state.sinceHeartbeat < 2 then
      p = table.remove(state.stateQueue, 1).frame
      holdLeft = HOLD_STATE
      state.sinceHeartbeat = state.sinceHeartbeat + 1
    elseif (usage.dirty and GetTime() - (usage.lastSent or 0) >= 30)
        or GetTime() - (usage.lastSent or -300) >= 300 then
      p = usageFrame(); holdLeft = HOLD_STATE
      usage.dirty = false
      usage.lastSent = GetTime()
    else
      p = heartbeat(); holdLeft = HOLD_HB
      state.sinceHeartbeat = 0
    end
    paintFrame(p)
  end

  -- Every load uses up a slot, so poll fast only while a reply is likely, then back off.
  local now = GetTime()
  local newest
  for _, sent in pairs(state.waiting) do
    if not newest or sent > newest then newest = sent end
  end
  if newest and Curiosity_WavReady then
    local k = state.ringNext
    if k > Curiosity_RingSize then
      loadNextChunk(false)
    elseif not wavBusy and now - state.lastPoll >= 1 then
      state.lastPoll, wavBusy = now, true
      wavProbe(ADDON_NAME, string.format('ready%04d', wavBank * 50 + k), function(ready)
        wavBusy = false
        if k ~= state.ringNext or not next(state.waiting) then return end
        wavFailures = ready == nil and (wavFailures + 1) or 0
        -- Muted audio: use sparse reads. A missed positive must not strand a reply.
        local age = now - newest
        local delay = wavFailures >= 2 and (age < 20 and 5 or 12) or (age >= 90 and 12 or math.huge)
        if ready or now - math.max(newest, state.lastRead or 0) >= delay then
          state.lastRead = now
          loadNextChunk(false)
        end
      end)
    end
  elseif newest then
    local interval = pollInterval(now - newest)
    if interval and now - state.lastPoll >= interval then
      state.lastPoll = now
      loadNextChunk(false)
    end
  end
  local notRunning = false
  for id, sent in pairs(state.waiting) do
    local heard = id <= state.heard
    if not Curiosity_WavReady and not heard and now - sent > HEARD_TIMEOUT then
      state.waiting[id] = nil
      notRunning = true
    elseif now - sent > REPLY_TIMEOUT then
      state.waiting[id] = nil
      notice("No answer came. If the Curiosity app on your PC was closed, start it and ask again.")
    end
  end
  if notRunning then
    if state.ringNext > (Curiosity_RingSize or 0) then
      notice("Curiosity can't receive answers until you /reload. Then ask again.")
    else
      notice("The Curiosity app on your PC isn't running. Start it, then ask again.")
    end
  end

  local waiting = next(state.waiting) ~= nil
  if waiting ~= state.wasWaiting then
    state.wasWaiting = waiting
    if ns.Window then ns.Window:SetThinking(waiting) end
  end
end)

local DEFAULTS = {
  output = "chat",          -- "chat", "window" or "both"
  showTiming = false,
  minimap = { angle = 200, hide = false },
  window = {},
}

local function applyDefaults(db, defaults)
  for k, v in pairs(defaults) do
    if db[k] == nil then
      db[k] = type(v) == "table" and CopyTable(v) or v
    elseif type(v) == "table" and type(db[k]) == "table" then
      applyDefaults(db[k], v)
    end
  end
end

-- If the game ever blocks something we did, say which function, so it can be fixed.
local blocked = CreateFrame("Frame")
blocked:RegisterEvent("ADDON_ACTION_FORBIDDEN")
blocked:RegisterEvent("ADDON_ACTION_BLOCKED")
local reportedBlocks = {}
blocked:SetScript("OnEvent", function(_, event, addon, func)
  if addon == ADDON_NAME then ns.CountError(tostring(func), "blocked") end
  if addon == ADDON_NAME and not reportedBlocks[tostring(func)] then
    reportedBlocks[tostring(func)] = true -- once per function per session, not a flood
    say(string.format("|cffff4040the game blocked %s|r (%s). Please report this.", tostring(func), event))
  end
end)

driver:RegisterEvent("PLAYER_LOGIN")
driver:RegisterEvent("DISPLAY_SIZE_CHANGED")
driver:RegisterEvent("UI_SCALE_CHANGED")
driver:SetScript("OnEvent", function(_, event)
  if event == "PLAYER_LOGIN" then
    CuriosityDB = CuriosityDB or {}
    applyDefaults(CuriosityDB, DEFAULTS)
    if (CuriosityDB.dbVersion or 1) < 2 then
      CuriosityDB.showTiming = false -- timing is now off by default (debug info)
      CuriosityDB.dbVersion = 2
    end
    CuriosityDB.history = CuriosityDB.history or {}
    state.nonce = string.format("%08x", math.random(0, 0x7FFFFFFF))
    if Curiosity_WavReady then
      wavBank = ((tonumber(CuriosityDB.wavBank) or -1) + 1) % 4
      CuriosityDB.wavBank = wavBank
      state.nonce = 'w' .. wavBank .. state.nonce
    end
    placeStrip()
    if ns.Window then ns.Window:Init() end
    if ns.Minimap then ns.Minimap:Init() end
    if ns.NeedsSetup() then
      strip:Hide()
      if not CuriosityDB.setupHintSeen then
        say("Finish setup: click the minimap button or type /cur.")
        CuriosityDB.setupHintSeen = true
      end
    else
      CuriosityDB.setupHintSeen = nil
      say("loaded. Type /cur <question>, or click the minimap button.")
    end
  else
    placeStrip()
  end
end)

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
SLASH_CURIOSITY1 = "/cur"
SLASH_CURIOSITY2 = "/curiosity"
SlashCmdList.CURIOSITY = function(msg)
  msg = strtrim(msg or "")
  local cmd = msg:lower()
  if ns.NeedsSetup() and cmd ~= "minimap" and cmd ~= "help" then
    if ns.Window then ns.Window:ShowSetup(msg == "" or cmd == "window") end
    return
  end
  if msg == "" or cmd == "window" then
    if ns.Window then ns.Window:Toggle() end
  elseif cmd == "help" then
    say("/cur <question> | /cur (open window) | /cur new (new conversation) | /cur mode chat||window||both | /cur minimap | /cur status | "
      .. "/cur reload | /cur test | /cur load | /cur strip | /cur timing | /cur ctx")
  elseif cmd == "mode" or cmd:match("^mode%s") then
    local mode = cmd:match("^mode%s+(%a+)")
    if mode == "chat" or mode == "window" or mode == "both" then
      ns.SetMode(mode)
    else
      say("Replies appear in: " .. ns.Mode() .. ". Use /cur mode chat, /cur mode window or /cur mode both.")
    end
  elseif cmd == "new" then
    ns.NewConversation()
  elseif cmd == "minimap" then
    if ns.Minimap then ns.Minimap:SetHidden(not CuriosityDB.minimap.hide) end
  elseif cmd == "status" then
    local s = state.stats
    say(string.format("nonce %s, ring next %d/%d, frames %d, loads %d, stale %d, replies %d, waiting %d, queue %d",
      tostring(state.nonce), state.ringNext, Curiosity_RingSize or 0, s.frames, s.loads, s.stale,
      s.replies, countWaiting(), #state.outQueue))
  elseif cmd == "test" then
    sendTestPattern()
  elseif cmd == "reload" then
    if InCombatLockdown() then
      say("In combat. Try again after combat.")
    else
      ReloadUI()
    end
  elseif cmd == "load" then
    loadNextChunk(true)
  elseif cmd == "strip" then
    strip:SetShown(not strip:IsShown())
    say("strip " .. (strip:IsShown() and "shown" or "hidden (companion cannot hear you)"))
  elseif cmd == "timing" then
    CuriosityDB.showTiming = not CuriosityDB.showTiming
    say("timing " .. (CuriosityDB.showTiming and "on" or "off"))
  elseif cmd == "ctx" then
    say(contextLine())
  else
    local sent = sendMessage(msg)
    if sent then ns.Count("ask_slash") end
    if sent and ns.Mode() == "window" and ns.Window then ns.Window:Show() end
  end
end

local MODE_LABEL = { chat = "the chat window", window = "the Curiosity window", both = "chat and the Curiosity window" }
function ns.SetMode(mode)
  CuriosityDB.output = mode
  ns.Count("mode_" .. mode)
  say("Curiosity's replies now appear in " .. MODE_LABEL[mode] .. ".")
  if mode ~= "chat" and ns.Window then ns.Window:Show() end
end
