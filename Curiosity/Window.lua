-- the dedicated Curiosity window: message history, input box, "thinking" line.
-- Movable, resizable, remembers its place and size; Escape only clears input focus.

local _, ns = ...
local Window = {}
ns.Window = Window

local DEFAULT_W, DEFAULT_H = 440, 320
local NAME = "|cfff2b23cCuriosity|r"
local YOU = "|cffffffffYou|r"

local function stamp(at)
  return "|cff7f7f7f" .. date("%H:%M", at or time()) .. "|r "
end

local function format(kind, text, at)
  if kind == "in" then
    local r, g, b = ns.chatColor("WHISPER")
    return stamp(at) .. NAME .. ": " .. text, r, g, b
  elseif kind == "out" then
    local r, g, b = ns.chatColor("WHISPER_INFORM")
    return stamp(at) .. YOU .. ": " .. text, r, g, b
  end
  return stamp(at) .. text, 0.6, 0.6, 0.6
end

local function save(f)
  local db = CuriosityDB.window
  local point, _, rel, x, y = f:GetPoint()
  db.point, db.rel, db.x, db.y = point, rel, x, y
  db.w, db.h = f:GetSize()
end

-- Like the normal chat box: after sending (or Enter on an empty box) the cursor leaves the input, so
-- keys move the character again; the window stays open. A refused send keeps the text and the cursor.
local function submit()
  local input = Window.input
  local text = input:GetText()
  if ns.Send(text) then
    ns.Count("ask_window")
    input:AddHistoryLine(text)
    input:SetText("")
    input:ClearFocus()
  elseif strtrim(text) == "" then
    input:ClearFocus()
  end
end

function Window:Init()
  if self.frame then return end
  local db = CuriosityDB.window

  local f = CreateFrame("Frame", "CuriosityWindow", UIParent, "BackdropTemplate")
  f:SetSize(db.w or DEFAULT_W, db.h or DEFAULT_H)
  if db.point then
    f:SetPoint(db.point, UIParent, db.rel, db.x, db.y)
  else
    f:SetPoint("CENTER", UIParent, "CENTER", 0, 80)
  end
  f:SetFrameStrata("MEDIUM")
  f:SetToplevel(true)
  f:SetClampedToScreen(true)
  f:SetMovable(true)
  f:SetResizable(true)
  if f.SetResizeBounds then f:SetResizeBounds(300, 180, 1000, 800) else f:SetMinResize(300, 180) end
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(self) self:StopMovingOrSizing(); save(self) end)
  f:SetBackdrop({
    bgFile = "Interface\\ChatFrame\\ChatFrameBackground",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
    edgeSize = 14,
    insets = { left = 3, right = 3, top = 3, bottom = 3 },
  })
  f:SetBackdropColor(0.05, 0.05, 0.07, 0.85)
  f:SetBackdropBorderColor(0.85, 0.47, 0.34, 0.9)
  f:SetScript("OnShow", function() CuriosityDB.window.shown = true end)
  f:SetScript("OnHide", function() CuriosityDB.window.shown = false end)
  -- Stay out of UISpecialFrames: Escape must not dismiss the conversation.

  local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  title:SetPoint("TOPLEFT", 12, -9)
  title:SetText(NAME)

  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", 1, 1)
  close:SetSize(26, 26)

  -- Messages
  local msg = CreateFrame("ScrollingMessageFrame", nil, f)
  msg:SetPoint("TOPLEFT", 12, -28)
  msg:SetPoint("BOTTOMRIGHT", -12, 52)
  msg:SetFontObject(ChatFontNormal)
  msg:SetJustifyH("LEFT")
  msg:SetFading(false)
  msg:SetMaxLines(500)
  msg:SetHyperlinksEnabled(true)
  if msg.SetIndentedWordWrap then msg:SetIndentedWordWrap(true) end
  msg:EnableMouseWheel(true)
  msg:SetScript("OnMouseWheel", function(self, delta)
    if IsShiftKeyDown() then
      if delta > 0 then self:ScrollToTop() else self:ScrollToBottom() end
    elseif delta > 0 then
      self:ScrollUp(); self:ScrollUp()
    else
      self:ScrollDown(); self:ScrollDown()
    end
  end)
  -- Same behaviour as links in chat: click = tooltip, shift-click = insert, ctrl-click = try on.
  msg:SetScript("OnHyperlinkClick", function(self, link, text, button)
    if link:find("^addon:Curiosity:") then
      ns.HandleLink(link)
    else
      SetItemRef(link, text, button, self)
    end
  end)
  msg:SetScript("OnHyperlinkEnter", function(self, link)
    local kind = link:match("^(%a+):")
    local ours = ns.LinkTooltip and ns.LinkTooltip(link)
    if ours then
      GameTooltip:SetOwner(self, "ANCHOR_CURSOR")
      GameTooltip:SetText(ours, 1, 1, 1, 1, true)
      GameTooltip:Show()
    elseif kind == "item" or kind == "spell" or kind == "enchant" or kind == "quest" then
      GameTooltip:SetOwner(self, "ANCHOR_CURSOR")
      GameTooltip:SetHyperlink(link)
      GameTooltip:Show()
    end
  end)
  msg:SetScript("OnHyperlinkLeave", function() GameTooltip:Hide() end)

  -- "Curiosity is thinking..." line
  local thinking = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  thinking:SetPoint("BOTTOMLEFT", 14, 38)
  thinking:Hide()

  -- Input
  local input = CreateFrame("EditBox", "CuriosityWindowInput", f, "InputBoxTemplate")
  input:SetPoint("BOTTOMLEFT", 18, 12)
  input:SetPoint("BOTTOMRIGHT", -84, 12)
  input:SetHeight(22)
  input:SetAutoFocus(false)
  input:SetFontObject(ChatFontNormal)
  input:SetMaxLetters(255)
  input:SetHistoryLines(30)
  input:SetAltArrowKeyMode(false)
  input:SetScript("OnEnterPressed", submit)
  input:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)

  local hint = input:CreateFontString(nil, "OVERLAY", "GameFontDisable")
  hint:SetPoint("LEFT", 2, 0)
  hint:SetText("Ask Curiosity... (shift-click items to link them)")
  local function updateHint() hint:SetShown(input:GetText() == "" and not input:HasFocus()) end
  input:SetScript("OnTextChanged", updateHint)
  input:SetScript("OnEditFocusGained", updateHint)
  input:SetScript("OnEditFocusLost", updateHint)

  local send = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  send:SetSize(58, 22)
  send:SetPoint("BOTTOMRIGHT", -22, 12)
  send:SetText("Send")
  send:SetScript("OnClick", submit)

  -- Resize grip
  local grip = CreateFrame("Button", nil, f)
  grip:SetSize(14, 14)
  grip:SetPoint("BOTTOMRIGHT", -3, 3)
  grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
  grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
  grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
  grip:SetScript("OnMouseDown", function() f:StartSizing("BOTTOMRIGHT") end)
  grip:SetScript("OnMouseUp", function() f:StopMovingOrSizing(); save(f) end)

  self.frame, self.messages, self.input, self.thinking = f, msg, input, thinking

  for i, m in ipairs(CuriosityDB.history or {}) do
    if m.k == "out" and i > 1 then msg:AddMessage(" ") end -- gap before each question
    local line, r, g, b = format(m.k, m.t, m.at)
    msg:AddMessage(line, r, g, b)
  end
  if #(CuriosityDB.history or {}) > 0 then
    msg:AddMessage("|cff7f7f7f--- earlier conversation above ---|r")
  end

  if not ns.NeedsSetup() and db.shown and ns.Mode() ~= "chat" then f:Show() else f:Hide() end
  updateHint()
end

function Window:Add(kind, text, at, autoShow)
  if not self.frame then return end
  if kind == "out" and self.messages:GetNumMessages() > 0 then
    self.messages:AddMessage(" ") -- small gap: a new question starts here
  end
  local line, r, g, b = format(kind, text, at)
  self.messages:AddMessage(line, r, g, b)
  if autoShow and not self.frame:IsShown() then self.frame:Show() end
end

-- Small "Curiosity is thinking..." line above the main chat frame, for chat mode.
local chatIndicator
local function getChatIndicator()
  if chatIndicator then return chatIndicator end
  local f = CreateFrame("Frame", nil, UIParent)
  f:SetSize(260, 16)
  f:SetPoint("BOTTOMRIGHT", DEFAULT_CHAT_FRAME or ChatFrame1, "TOPRIGHT", 0, 28) -- above the chat tabs
  f:SetFrameStrata("MEDIUM")
  local text = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  text:SetAllPoints()
  text:SetJustifyH("RIGHT")
  f.text = text
  f:Hide()
  chatIndicator = f
  return f
end

local ticker
function Window:SetThinking(on)
  local t = self.thinking
  local chat = ns.Mode() ~= "window" and getChatIndicator() or nil
  if chatIndicator and chatIndicator ~= chat then chatIndicator:Hide() end
  if ticker then ticker:Cancel(); ticker = nil end
  if ns.Minimap and ns.Minimap.SetThinking then ns.Minimap:SetThinking(on) end

  if not on then
    if t then t:Hide() end
    if chatIndicator then chatIndicator:Hide() end
    return
  end

  local started, dots = GetTime(), 0
  local function update()
    dots = (dots + 1) % 4
    local secs = math.floor(GetTime() - started)
    local tail = "is thinking" .. string.rep(".", dots) .. string.rep(" ", 3 - dots)
    if secs >= 3 then tail = tail .. " " .. secs .. "s" end
    if t then t:SetText("Curiosity " .. tail) end
    if chat then chat.text:SetText(NAME .. " |cffaaaaaa" .. tail .. "|r") end
  end
  update()
  if t then t:Show() end
  if chat then chat:Show() end
  ticker = C_Timer.NewTicker(0.4, update)
end

-- Never open a browser, write the clipboard or queue a question during setup.
function Window:ShowSetup(toggle)
  if self.setup then
    if toggle and self.setup:IsShown() then self.setup:Hide() else self.setup:Show() end
    return
  end
  local f = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
  self.setup = f
  f:SetSize(388, 232)
  f:SetPoint("CENTER")
  f:SetFrameStrata("DIALOG")
  f:EnableMouse(true)
  f:SetBackdrop({ bgFile = "Interface\\ChatFrame\\ChatFrameBackground",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 16 })
  f:SetBackdropColor(0.04, 0.07, 0.12, 0.97)
  f:SetBackdropBorderColor(0.90, 0.69, 0.31, 1)
  local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", -3, -3)
  close:SetScript("OnClick", function() f:Hide() end)
  local function line(y, font, value)
    local label = f:CreateFontString(nil, "OVERLAY", font)
    label:SetPoint("TOP", 0, -y)
    label:SetWidth(354)
    label:SetText(value)
  end
  line(20, "GameFontNormalLarge", "Finish Curiosity setup")
  line(50, "GameFontHighlight", "|cff79e4a5Addon installed|r  •  Desktop app required")
  line(78, "GameFontHighlight", "Open the Curiosity app or get it here:")
  local url = "https://curiosity.progresak.cz/curseforge/"
  local box = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
  box:SetSize(306, 28)
  box:SetPoint("TOP", 0, -99)
  box:SetAutoFocus(false)
  box:SetText(url)
  box:SetScript("OnTextChanged", function(b, user) if user then b:SetText(url); b:HighlightText() end end)
  box:SetScript("OnMouseUp", function(b) b:HighlightText() end)
  box:SetScript("OnEscapePressed", function(b) b:ClearFocus() end)
  box:SetScript("OnEnterPressed", function(b) b:ClearFocus() end)
  local selectLink = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  selectLink:SetSize(158, 26)
  selectLink:SetPoint("TOP", 0, -133)
  selectLink:SetText("Select address")
  selectLink:SetScript("OnClick", function() box:SetFocus(); box:HighlightText() end)
  line(165, "GameFontHighlightSmall", "Copy with Ctrl+C or Cmd+C. Paste in your browser.")
  line(193, "GameFontNormal", "Finish setup, then type /reload out of combat.")
  f:Show()
end

function Window:Show()
  if ns.NeedsSetup() then return self:ShowSetup() end
  if self.frame then self.frame:Show() end
end

function Window:Toggle()
  if ns.NeedsSetup() then return self:ShowSetup(true) end
  if not self.frame then return end
  self.frame:SetShown(not self.frame:IsShown())
  if self.frame:IsShown() then
    ns.Count("window_open")
    self.input:SetFocus()
  end
end

-- Shift+Enter (or the key set under Key Bindings > AddOns > Curiosity): start typing to Curiosity.
-- Curiosity window mode: open the window with the cursor in its input. Chat mode: open the normal
-- chat input with "/cur " already typed.
function Curiosity_QuickOpen()
  if ns.NeedsSetup() then return Window:ShowSetup() end
  if ns.Mode() ~= "chat" and Window.frame then
    Window.frame:Show()
    Window.input:SetFocus()
  elseif ChatFrameUtil and ChatFrameUtil.OpenChat then
    ChatFrameUtil.OpenChat("/cur ")
  elseif ChatFrame_OpenChat then
    ChatFrame_OpenChat("/cur ")
  end
end

BINDING_HEADER_CURIOSITY = "Curiosity"
BINDING_NAME_CURIOSITY_OPEN = "Ask Curiosity (open input)"

local DEFAULT_KEY = "SHIFT-ENTER"

-- Default key without touching the player's saved bindings: an override binding that only
-- applies while the key is free and the player hasn't chosen their own key for it.
function Window:ApplyKey()
  local owner = self.keyOwner or CreateFrame("Frame")
  self.keyOwner = owner
  if InCombatLockdown() then return end
  -- Only change something when needed: binding changes fire UPDATE_BINDINGS again.
  local ownKey = false
  for _, key in ipairs({ GetBindingKey("CURIOSITY_OPEN") }) do
    if key ~= DEFAULT_KEY or not self.keyActive then ownKey = true end
  end
  if ownKey then -- the player picked a key in Key Bindings: step aside
    if self.keyActive then ClearOverrideBindings(owner); self.keyActive = false end
    return
  end
  if self.keyActive then return end
  local current = GetBindingAction(DEFAULT_KEY)
  if current == nil or current == "" then
    SetOverrideBinding(owner, false, DEFAULT_KEY, "CURIOSITY_OPEN")
    self.keyActive = true
  elseif not CuriosityDB.keyWarned then
    CuriosityDB.keyWarned = true
    ns.say("Shift+Enter is already used by " .. current .. ". Pick a key for Curiosity under "
      .. "Key Bindings > AddOns.")
  end
end

local keyEvents = CreateFrame("Frame")
keyEvents:RegisterEvent("PLAYER_LOGIN")
keyEvents:RegisterEvent("UPDATE_BINDINGS")
keyEvents:SetScript("OnEvent", function(_, event)
  if event == "PLAYER_LOGIN" then
    C_Timer.After(1, function() Window:ApplyKey() end)
  elseif Window.keyOwner then
    -- The player changed bindings: re-check (deferred, UPDATE_BINDINGS also fires for our own override).
    C_Timer.After(0, function() Window:ApplyKey() end)
  end
end)

function Window:Clear()
  CuriosityDB.history = {}
  if self.messages then self.messages:Clear() end
  ns.say("Conversation history cleared.")
end

-- Shift-clicking an item while our input box has focus inserts the link there
-- Keep the modern Blizzard path as a secure post-hook.
local function insertLink(text)
  local input = Window.input
  if input and input:IsVisible() and input:HasFocus() then
    input:Insert(text)
    return true
  end
end
if ChatFrameUtil and ChatFrameUtil.InsertLink then
  hooksecurefunc(ChatFrameUtil, "InsertLink", insertLink)
  -- Forever copies the legacy alias before our hook. OneForAll opens chat
  -- unless that alias returns true; a post-hook cannot change its result.
  local function enableLegacyLinks()
    local previous = ChatEdit_InsertLink
    if type(previous) ~= "function" then return false end
    ChatEdit_InsertLink = function(text, ...)
      if type(text) == "string" and text ~= "" and insertLink(text) then return true end
      return previous(text, ...)
    end
    return true
  end
  local loaded = C_AddOns and C_AddOns.IsAddOnLoaded or IsAddOnLoaded
  if not (loaded and loaded("OneForAll") and enableLegacyLinks()) then
    local listener = CreateFrame("Frame")
    listener:RegisterEvent("ADDON_LOADED")
    listener:SetScript("OnEvent", function(self, _, name)
      if (name == "OneForAll" or (name == "Blizzard_DeprecatedChatInfo" and loaded and loaded("OneForAll")))
          and enableLegacyLinks() then
        self:UnregisterEvent("ADDON_LOADED")
      end
    end)
  end
elseif ChatEdit_InsertLink then
  hooksecurefunc("ChatEdit_InsertLink", insertLink)
end