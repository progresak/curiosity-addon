-- Action bar next to the chat (in the spirit of RestedXP's guide buttons):
--  * NPC portraits from the last reply: click = /targetexact + star marker
--  * usable items from that reply that are in your bags: click = use the item
-- Targeting, markers and item use are protected, so every button is a Blizzard
-- SecureActionButton and the player's own click does the work. Buttons can only be
-- created or changed out of combat; updates during combat wait for PLAYER_REGEN_ENABLED.

local _, ns = ...
local Bar = {}
ns.Bar = Bar

local MAX_BUTTONS = 8
local SIZE = 38
local FALLBACK_ICON = "Interface\\Icons\\INV_Misc_QuestionMark"

local GetItemCountFn = (C_Item and C_Item.GetItemCount) or GetItemCount
local GetItemSpellFn = (C_Item and C_Item.GetItemSpell) or GetItemSpell
local GetItemIconFn = (C_Item and C_Item.GetItemIconByID) or GetItemIcon
local GetItemCooldownFn = (C_Container and C_Container.GetItemCooldown) or GetItemCooldown

local bar, buttons, queued = nil, {}, nil
-- One non-interactive hint, never a chat message. Repeated clicks refresh it in place.
local hint, hideHint
local function targetHint(message, success)
  if not hint then
    hint = CreateFrame("Frame", nil, UIParent)
    hint:SetFrameStrata("DIALOG")
    hint:SetClampedToScreen(true)
    hint:EnableMouse(false)
    local bg = hint:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.05, 0.07, 0.94)
    hint.label = hint:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    hint.label:SetPoint("CENTER")
  end
  local window = ns.Window and ns.Window.frame
  local visible = window and window:IsVisible()
  local width = visible and math.min(window:GetWidth(), 380) or 320
  hint:ClearAllPoints()
  if visible then
    hint:SetPoint("BOTTOM", window, "TOP", 0, 4)
  else
    hint:SetPoint("TOP", UIParent, "TOP", 0, -100)
  end
  hint.label:SetWidth(width - 24)
  hint.label:SetTextColor(success and 0.45 or 1, success and 1 or 0.82, success and 0.55 or 0.3)
  hint.label:SetText(message)
  hint:SetSize(width, hint.label:GetStringHeight() + 16)
  hint:Show()
  if hideHint then hideHint:Cancel() end
  hideHint = C_Timer.NewTimer(success and 1.5 or 3, function()
    hint:Hide()
    hideHint = nil
  end)
end

local function secret(v) return issecretvalue and issecretvalue(v) end

local function sameName(a, b)
  if not a or not b or secret(a) then return false end
  return a:lower() == b:lower()
end

local function savePos(f)
  local point, _, rel, x, y = f:GetPoint()
  CuriosityDB.targets = { point = point, rel = rel, x = x, y = y }
end

local function placeBar()
  bar:ClearAllPoints()
  local p = CuriosityDB.targets
  if p and p.point then
    bar:SetPoint(p.point, UIParent, p.rel, p.x, p.y)
  elseif CuriosityWindow and CuriosityWindow:IsShown() then
    bar:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", CuriosityWindow:GetRight() + 6, CuriosityWindow:GetTop())
  else
    local cf = DEFAULT_CHAT_FRAME or ChatFrame1
    bar:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", cf:GetRight() + 10, cf:GetBottom())
  end
end

-- Registered for up and down clicks; only the half matching the CVar runs the action.
local function isActingClick(down)
  return (down and true or false) == (GetCVarBool("ActionButtonUseKeyDown") and true or false)
end

local function updateItem(b)
  if b.kind ~= "item" then return end
  local count = GetItemCountFn(b.itemId) or 0
  b.count:SetText(count > 1 and count or "")
  b.icon:SetDesaturated(count == 0)
  local start, duration, enable = GetItemCooldownFn(b.itemId)
  if start and duration and duration > 1.5 and enable ~= 0 and enable ~= false then
    b.cooldown:SetCooldown(start, duration)
  else
    b.cooldown:Clear()
  end
end

local function makeButton(i)
  local b = CreateFrame("Button", "CuriosityAction" .. i, bar, "SecureActionButtonTemplate,BackdropTemplate")
  b:SetSize(SIZE, SIZE)
  b:SetPoint("TOPLEFT", bar, "TOPLEFT", 4, -18 - (i - 1) * (SIZE + 4))
  b:RegisterForClicks("AnyUp", "AnyDown")
  b:SetBackdrop({ edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 10 })

  b.icon = b:CreateTexture(nil, "BACKGROUND")
  b.icon:SetPoint("TOPLEFT", 3, -3)
  b.icon:SetPoint("BOTTOMRIGHT", -3, 3)
  b.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)

  -- 3D face of the NPC (needs its id and the game's creature cache); the icon shows through when blank.
  b.model = CreateFrame("PlayerModel", nil, b)
  b.model:SetPoint("TOPLEFT", 3, -3)
  b.model:SetPoint("BOTTOMRIGHT", -3, 3)

  b.cooldown = CreateFrame("Cooldown", nil, b, "CooldownFrameTemplate")
  b.cooldown:SetAllPoints(b.icon)

  b.count = b:CreateFontString(nil, "OVERLAY", "NumberFontNormal")
  b.count:SetPoint("BOTTOMRIGHT", -3, 3)

  b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
  b.flash = b:CreateAnimationGroup()
  b.flash:SetLooping("BOUNCE")
  local a = b.flash:CreateAnimation("Alpha")
  a:SetFromAlpha(1); a:SetToAlpha(0.35); a:SetDuration(0.3)

  b:HookScript("PostClick", function(self, button, down)
    if button ~= "LeftButton" or not isActingClick(down) then return end
    self.flash:Stop()
    if self.kind == "npc" then
      local name = self.npcName
      if UnitExists("target") and sameName(UnitName("target"), name) then
        SetPortraitTexture(self.icon, "target") -- real face from now on, even without an id
        ns.Count("npc_target")
        targetHint("Targeted " .. name .. ".", true)
      else
        targetHint(name .. " not found nearby. Move closer and try again.")
      end
    elseif self.kind == "item" then
      C_Timer.After(0.2, function() updateItem(self) end)
    end
  end)
  b:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    if self.kind == "item" then
      GameTooltip:SetItemByID(self.itemId)
      GameTooltip:AddLine("Click: use it", 0.4, 0.8, 1)
    else
      GameTooltip:AddLine(self.npcName or "", 1, 0.82, 0)
      GameTooltip:AddLine("Click: target and mark with a star (must be nearby)", 1, 1, 1, true)
    end
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)
  return b
end

local function getBar()
  if bar then return bar end
  bar = CreateFrame("Frame", "CuriosityTargets", UIParent, "BackdropTemplate")
  bar:SetWidth(SIZE + 8)
  bar:SetFrameStrata("MEDIUM")
  bar:SetClampedToScreen(true)
  bar:SetMovable(true)
  bar:EnableMouse(true)
  bar:RegisterForDrag("LeftButton")
  bar:SetScript("OnDragStart", function(self) if not InCombatLockdown() then self:StartMoving() end end)
  bar:SetScript("OnDragStop", function(self) self:StopMovingOrSizing(); savePos(self) end)
  bar:SetBackdrop({
    bgFile = "Interface\\ChatFrame\\ChatFrameBackground",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 12,
    insets = { left = 2, right = 2, top = 2, bottom = 2 },
  })
  bar:SetBackdropColor(0.05, 0.05, 0.07, 0.8)
  bar:SetBackdropBorderColor(0.85, 0.47, 0.34, 0.9)
  local close = CreateFrame("Button", nil, bar, "UIPanelCloseButton")
  close:SetSize(18, 18)
  close:SetPoint("TOPRIGHT", 2, 2)
  close:SetScript("OnClick", function() if not InCombatLockdown() then bar:Hide() end end)
  bar:Hide()
  placeBar()
  return bar
end

local function setupNpc(b, t)
  b.kind, b.npcName, b.npcId, b.itemId = "npc", t.name, t.id, nil
  b:SetBackdropBorderColor(1, 0.82, 0, 0.9)
  b:SetAttribute("type1", "macro")
  b:SetAttribute("item1", nil)
  -- /cleartarget first so a missed /targetexact can't star whatever you had targeted;
  -- /tm 0 then /tm 1 always ends on a star (a plain /tm 1 toggles it off on a second click).
  b:SetAttribute("macrotext1", "/cleartarget\n/targetexact " .. t.name .. "\n/tm [exists] 0\n/tm [exists] 1")
  b.icon:SetTexture(FALLBACK_ICON)
  b.icon:SetDesaturated(false)
  b.count:SetText("")
  b.cooldown:Clear()
  b.model:ClearModel()
  b.model:Show()
  if t.id and t.id > 0 then
    b.model:SetCreature(t.id)
    b.model:SetPortraitZoom(1)
  end
end

local function setupItem(b, t)
  b.kind, b.itemId, b.npcName, b.npcId = "item", t.id, nil, nil
  b:SetBackdropBorderColor(0.4, 0.75, 1, 0.9)
  b:SetAttribute("type1", "item")
  b:SetAttribute("macrotext1", nil)
  b:SetAttribute("item1", "item:" .. t.id)
  b.model:ClearModel()
  b.model:Hide()
  b.icon:SetTexture(GetItemIconFn(t.id) or FALLBACK_ICON)
  updateItem(b)
end

-- entries: { {kind="npc", name=, id=}, {kind="item", id=}, ... }
function Bar:Set(entries)
  if InCombatLockdown() then queued = entries; return end
  queued = nil
  getBar()
  local n = math.min(#entries, MAX_BUTTONS)
  for i = 1, MAX_BUTTONS do
    local t, b = entries[i], buttons[i]
    if t then
      b = b or makeButton(i)
      buttons[i] = b
      if t.kind == "item" then setupItem(b, t) else setupNpc(b, t) end
      b:Show()
    elseif b then
      b.kind = nil
      b:Hide()
    end
  end
  if n == 0 then bar:Hide(); return end
  bar:SetHeight(22 + n * (SIZE + 4))
  if not bar:IsShown() then placeBar() end
  bar:Show()
end

local function current()
  local list = {}
  for _, b in ipairs(buttons) do
    if b:IsShown() and b.kind == "npc" then list[#list + 1] = { kind = "npc", name = b.npcName, id = b.npcId } end
    if b:IsShown() and b.kind == "item" then list[#list + 1] = { kind = "item", id = b.itemId } end
  end
  return list
end

-- A usable item (has a "Use:" spell) that is in the bags right now.
local function usableInBags(id)
  return (GetItemCountFn(id) or 0) > 0 and GetItemSpellFn(id) ~= nil
end

-- Fill the bar from a reply's raw text (tags still in it).
function Bar:FromReply(text)
  local entries, seen = {}, {}
  for name, id in text:gmatch("{npc:([^,{}]+),?(%d*)}") do
    local key = "npc:" .. name:lower()
    if not seen[key] then
      seen[key] = true
      entries[#entries + 1] = { kind = "npc", name = name, id = tonumber(id) }
    end
  end
  for rawId in text:gmatch("{item:(%d+)}") do
    local id = tonumber(rawId)
    local key = "item:" .. id
    if not seen[key] and usableInBags(id) then
      seen[key] = true
      entries[#entries + 1] = { kind = "item", id = id }
    end
  end
  if #entries > 0 then self:Set(entries) end
end

-- Clicking [Target] in the text points at the NPC's portrait (an addon can't target by itself).
function Bar:Arm(name)
  for _, b in ipairs(buttons) do
    if b:IsShown() and b.kind == "npc" and sameName(b.npcName, name) then
      if not bar:IsShown() and not InCombatLockdown() then bar:Show() end
      b.flash:Play()
      C_Timer.After(2.5, function() b.flash:Stop() end)
      targetHint("Click the portrait to target " .. name .. ".")
      return
    end
  end
  if InCombatLockdown() then
    targetHint("Click [Target] again after combat.")
    return
  end
  local list = current()
  table.insert(list, 1, { kind = "npc", name = name })
  self:Set(list)
  targetHint("Click the portrait to target " .. name .. ".")
end

local events = CreateFrame("Frame")
events:RegisterEvent("PLAYER_REGEN_ENABLED")
events:RegisterEvent("BAG_UPDATE_DELAYED")
events:RegisterEvent("BAG_UPDATE_COOLDOWN")
events:SetScript("OnEvent", function(_, event)
  if event == "PLAYER_REGEN_ENABLED" then
    if queued then Bar:Set(queued) end
  else
    for _, b in ipairs(buttons) do if b:IsShown() then updateItem(b) end end
  end
end)