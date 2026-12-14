-- Marketplace default. The companion replaces this file on a fresh install.
-- A manager may replace the whole main folder without touching sibling slots.
Curiosity_RingSize = 0
if C_AddOns and C_AddOns.GetNumAddOns and C_AddOns.GetAddOnName then
  local count = 0
  for i = 1, C_AddOns.GetNumAddOns() do
    local name = C_AddOns.GetAddOnName(i)
    local k = name and tonumber(name:match("^Curiosity_Ring_(%d%d%d%d)$"))
    if k and k >= 1 and k <= 50 then count = count + 1 end
  end
  if count == 50 then Curiosity_RingSize = count; Curiosity_WavReady = true end
end