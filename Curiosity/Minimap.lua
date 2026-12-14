-- Minimap button: left-click opens the Curiosity window, right-click opens the settings menu, drag moves it.

local _, ns = ...

-- Keep the game's AddOns list compact without touching loading, permissions or saved state.
-- Forever rebuilds this tree on search and checkbox changes. Only edit the current view.
local function compactAddonList()
  local box = AddonList and AddonList.ScrollBox
  local tree = box and box.GetDataProvider and box:GetDataProvider()
  if not (tree and tree.GetRootNode and tree.ForEach and tree.Invalidate
      and C_AddOns and C_AddOns.GetAddOnName) then return end
  local slots = {}
  tree:ForEach(function(node)
    local data = node:GetData()
    local index = data and data.addonIndex
    local name = index and C_AddOns.GetAddOnName(index)
    if name and name:match("^Curiosity_Ring_%d%d%d%d+$") and node.nodes and #node.nodes == 0 then
      slots[#slots + 1] = node
    end
  end, false)
  -- Collect first: removing while iterating skips adjacent entries. Refresh just once.
  for i = #slots, 1, -1 do
    local node = slots[i]
    local parent = node:GetParent()
    if parent and parent.Remove then parent:Remove(node, true) end
  end
  if #slots > 0 then tree:Invalidate() end
end

-- The search box can hold the original AddonList_Update callback, bypassing a
-- global post-hook. Catch the actual tree replacement and already-built lists.
local hookedBox, hookedList, hookedUpdate
local function hookAddonList()
  local list = AddonList
  local box = list and list.ScrollBox
  if list and list.HookScript and hookedList ~= list then
    list:HookScript("OnShow", compactAddonList)
    hookedList = list
  end
  if box and type(box.SetDataProvider) == "function" then
    if hookedBox ~= box then
      hooksecurefunc(box, "SetDataProvider", compactAddonList)
      hookedBox = box
    end
    compactAddonList()
    return true
  end
  if not hookedUpdate and type(AddonList_Update) == "function" then
    hooksecurefunc("AddonList_Update", compactAddonList)
    hookedUpdate = true
  end
  return false
end

if not hookAddonList() then
  local loader = CreateFrame("Frame")
  loader:RegisterEvent("ADDON_LOADED")
  loader:SetScript("OnEvent", function(self, _, name)
    if name == "Blizzard_AddOnList" and hookAddonList() then
      self:UnregisterEvent("ADDON_LOADED")
    end
  end)
end
local M = {}
ns.Minimap = M

local ICON = "Interface\\Icons\\INV_Misc_Note_01"
local MODES = {
  { "chat", "Chat window (as a whisper)" },
  { "window", "Curiosity window" },
  { "both", "Both" },
}
local MODE_SHORT = { chat = "chat window", window = "Curiosity window", both = "chat + Curiosity window" }

local function place(b)
  local angle = math.rad(CuriosityDB.minimap.angle or 200)
  local radius = (Minimap:GetWidth() / 2) + 5
  b:ClearAllPoints()
  b:SetPoint("CENTER", Minimap, "CENTER", math.cos(angle) * radius, math.sin(angle) * radius)
end

function M:Init()
  if self.button then return end
  local b = CreateFrame("Button", "CuriosityMinimapButton", Minimap)
  b:SetSize(31, 31)
  b:SetFrameStrata("MEDIUM")
  b:SetFrameLevel(8)
  b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  b:RegisterForDrag("LeftButton")
  b:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")

  local bg = b:CreateTexture(nil, "BACKGROUND")
  bg:SetSize(20, 20)
  bg:SetTexture("Interface\\Minimap\\UI-Minimap-Background")
  bg:SetPoint("TOPLEFT", 7, -5)
  local icon = b:CreateTexture(nil, "ARTWORK")
  icon:SetSize(17, 17)
  icon:SetTexture(ICON)
  icon:SetTexCoord(0.06, 0.94, 0.06, 0.94)
  icon:SetPoint("TOPLEFT", 7, -6)
  local border = b:CreateTexture(nil, "OVERLAY")
  border:SetSize(53, 53)
  border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
  border:SetPoint("TOPLEFT")

  b:SetScript("OnClick", function(self, button)
    if button == "RightButton" then
      M:OpenMenu(self)
    elseif ns.Window then
      ns.Window:Toggle()
    end
  end)
  b:SetScript("OnDragStart", function(self)
    self:LockHighlight()
    self:SetScript("OnUpdate", function()
      local mx, my = Minimap:GetCenter()
      local px, py = GetCursorPosition()
      local scale = Minimap:GetEffectiveScale()
      CuriosityDB.minimap.angle = math.deg(math.atan2(py / scale - my, px / scale - mx))
      place(self)
    end)
  end)
  b:SetScript("OnDragStop", function(self)
    self:SetScript("OnUpdate", nil)
    self:UnlockHighlight()
  end)
  b:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:AddLine("|cfff2b23cCuriosity|r")
    GameTooltip:AddLine("Replies appear in: " .. MODE_SHORT[ns.Mode()], 0.8, 0.8, 0.8)
    if ns.IsWaiting() then GameTooltip:AddLine("Curiosity is thinking...", 0.6, 0.6, 0.6) end
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Left-click: open / close the Curiosity window", 1, 1, 1)
    GameTooltip:AddLine("Right-click: settings", 1, 1, 1)
    GameTooltip:AddLine("Shift+Enter: ask Curiosity (change under Key Bindings > AddOns)", 1, 1, 1)
    GameTooltip:AddLine("Drag: move this button", 1, 1, 1)
    GameTooltip:Show()
  end)
  b:SetScript("OnLeave", function() GameTooltip:Hide() end)

  -- Icon pulses while the AI is thinking.
  local pulse = icon:CreateAnimationGroup()
  pulse:SetLooping("BOUNCE")
  local fade = pulse:CreateAnimation("Alpha")
  fade:SetFromAlpha(1)
  fade:SetToAlpha(0.3)
  fade:SetDuration(0.6)
  self.pulse = pulse

  self.button = b
  place(b)
  b:SetShown(not CuriosityDB.minimap.hide)
end

function M:SetThinking(on)
  if not self.pulse then return end
  if on then self.pulse:Play() else self.pulse:Stop() end
end

function M:SetHidden(hidden)
  CuriosityDB.minimap.hide = hidden
  if self.button then self.button:SetShown(not hidden) end
  ns.say(hidden and "Minimap button hidden. Type /cur minimap to show it again." or "Minimap button shown.")
end

function M:OpenMenu(owner)
  if not (MenuUtil and MenuUtil.CreateContextMenu) then
    ns.say("Settings: /cur mode chat||window||both, /cur timing, /cur minimap. Replies appear in: " .. ns.Mode())
    return
  end
  MenuUtil.CreateContextMenu(owner, function(_, root)
    root:CreateTitle("Curiosity")
    root:CreateTitle("Show conversation in:")
    for _, m in ipairs(MODES) do
      local mode, label = m[1], m[2]
      root:CreateRadio(label, function() return ns.Mode() == mode end, function() ns.SetMode(mode) end)
    end
    root:CreateDivider()
    root:CreateCheckbox("Show reply timing",
      function() return CuriosityDB.showTiming end,
      function() CuriosityDB.showTiming = not CuriosityDB.showTiming end)
    root:CreateButton("Open Curiosity window", function() if ns.Window then ns.Window:Show() end end)
    root:CreateButton("New conversation (forgets earlier messages)", function() ns.NewConversation() end)
    root:CreateButton("Clear conversation history", function() if ns.Window then ns.Window:Clear() end end)
    root:CreateDivider()
    root:CreateButton("Hide minimap button", function() M:SetHidden(true) end)
  end)
end
