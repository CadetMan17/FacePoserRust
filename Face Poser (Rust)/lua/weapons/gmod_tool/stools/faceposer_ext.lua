--[[---------------------------------------------------------------------------
  Face Poser (Rust) STool (faceposer_ext.lua)
  Drop into: garrysmod/addons/Face Poser (Rust)/lua/weapons/gmod_tool/stools/
  Matches stock Face Poser's layout & presets while unlocking >96 / >128 / 512+
  flex controllers via the flexext win64 Rust module.
-----------------------------------------------------------------------------]]

TOOL.Category = "Poser"
TOOL.Name = "Face Poser (Rust)"
TOOL.FaceTimer = 0
TOOL.Information = {
  { name = "left" },
  { name = "right" }
}

local MAXSTUDIOFLEXCTRL = 96

-- Keep stock useless-flex filter available behind a toggle for full debugging.
local USELESS_FLEXES = {
  gesture_rightleft = true,
  gesture_updown = true,
  head_forwardback = true,
  chest_rightleft = true,
  body_rightleft = true,
  eyes_rightleft = true,
  eyes_updown = true,
  head_tilt = true,
  head_updown = true,
  head_rightleft = true
}

local function IsUselessFaceFlex(strName)
  return USELESS_FLEXES[strName] == true
end

function TOOL:FacePoserEntity()
  return self:GetWeapon():GetNWEntity(1)
end

function TOOL:SetFacePoserEntity(ent)
  if IsValid(ent) and ent:GetClass() == "prop_effect" then
    ent = ent.AttachedEntity
  end
  return self:GetWeapon():SetNWEntity(1, ent)
end

if SERVER then
  util.AddNetworkString("FPExt_SetFlex")
  util.AddNetworkString("FPExt_SetBatch")
  util.AddNetworkString("FPExt_SetScale")
  util.AddNetworkString("FPExt_RequestSample")
  util.AddNetworkString("FPExt_SampleResponse")
  util.AddNetworkString("FPExt_SyncFlex")
  util.AddNetworkString("FPExt_SyncBatch")

  -- Per-entity weight table avoids registering 512+ client ConVars.
  FaceposerExt.ServerEntityWeights = FaceposerExt.ServerEntityWeights or {}

  local function ApplyFlexOnServer(ply, ent, idx, val)
    if not IsValid(ent) then return end
    local flexNum = ent:GetFlexNum() or 0
    local maxAllowed = FaceposerExt.ConVars.MaxFlexes:GetInt()
    if idx < 0 or idx >= math.min(flexNum, maxAllowed) then
      FaceposerExt.Log(3, "SV ignored out-of-range flex #%d (flexNum=%d, max=%d)", idx, flexNum, maxAllowed)
      return
    end

    local ok, route = FaceposerExt.SetFlexWeight(ent, idx, val)
    local entIdx = ent:EntIndex()
    FaceposerExt.ServerEntityWeights[entIdx] = FaceposerExt.ServerEntityWeights[entIdx] or {}
    FaceposerExt.ServerEntityWeights[entIdx][idx] = val

    if idx >= MAXSTUDIOFLEXCTRL then
      FaceposerExt.Log(3, "SV ext flex #%d (%s) = %.3f [route=%s, ok=%s]",
        idx, tostring(ent:GetFlexName(idx)), val, tostring(route), tostring(ok))
    end
  end

  net.Receive("FPExt_SetFlex", function(_, ply)
    local ent = net.ReadEntity()
    local idx = net.ReadUInt(12) -- Supports up to 4095 flex indices
    local val = net.ReadFloat()
    ApplyFlexOnServer(ply, ent, idx, val)
    if IsValid(ent) and idx >= MAXSTUDIOFLEXCTRL then
      net.Start("FPExt_SyncFlex")
        net.WriteEntity(ent)
        net.WriteUInt(idx, 12)
        net.WriteFloat(val)
      net.SendOmit(ply)
    end
  end)

  net.Receive("FPExt_SetBatch", function(_, ply)
    local ent = net.ReadEntity()
    local count = net.ReadUInt(12)
    if not IsValid(ent) or count > 1024 then return end
    local extList = {}
    for _ = 1, count do
      local idx = net.ReadUInt(12)
      local val = net.ReadFloat()
      ApplyFlexOnServer(ply, ent, idx, val)
      if idx >= MAXSTUDIOFLEXCTRL then
        extList[#extList + 1] = { id = idx, val = val }
      end
    end
    if #extList > 0 then
      net.Start("FPExt_SyncBatch")
        net.WriteEntity(ent)
        net.WriteUInt(#extList, 12)
        for _, entry in ipairs(extList) do
          net.WriteUInt(entry.id, 12)
          net.WriteFloat(entry.val)
        end
      net.SendOmit(ply)
    end
    FaceposerExt.Log(2, "SV applied batch of %d flex weights to %s", count, tostring(ent:GetModel()))
  end)

  net.Receive("FPExt_SetScale", function(_, ply)
    local ent = net.ReadEntity()
    local scale = math.Clamp(net.ReadFloat(), -5, 5)
    if not IsValid(ent) then return end
    ent:SetFlexScale(scale)
    FaceposerExt.Log(3, "SV SetFlexScale(%.2f) on %s", scale, tostring(ent:GetModel()))
  end)

  net.Receive("FPExt_RequestSample", function(_, ply)
    local ent = net.ReadEntity()
    if not IsValid(ent) then return end
    local flexNum = math.min(ent:GetFlexNum() or 0, FaceposerExt.ConVars.MaxFlexes:GetInt())
    net.Start("FPExt_SampleResponse")
      net.WriteEntity(ent)
      net.WriteFloat(ent:GetFlexScale() or 1)
      net.WriteUInt(flexNum, 12)
      for i = 0, flexNum - 1 do
        local mn, mx = ent:GetFlexBounds(i)
        local w = 0
        if ent.HasFlexManipulatior and ent:HasFlexManipulatior() and mx ~= mn then
          local norm = select(1, FaceposerExt.GetFlexWeight(ent, i))
          w = FaceposerExt.SafeRemap(norm, 0, 1, mn, mx)
        end
        net.WriteFloat(w)
      end
    net.Send(ply)
    FaceposerExt.Log(2, "SV sampled %d flexes from %s for %s", flexNum, tostring(ent:GetModel()), ply:Nick())
  end)
end

local LastFPEntity = NULL
local LastFPEntityValid = false

function TOOL:Think()
  if CLIENT then
    local current = self:FacePoserEntity()
    if current == LastFPEntity and IsValid(LastFPEntity) == LastFPEntityValid then return end
    LastFPEntity = current
    LastFPEntityValid = IsValid(LastFPEntity)
    if IsValid(current) then
      FaceposerExt.Log(2, "Selected entity %s (%d flex controllers, max allowed %d)",
        tostring(current:GetModel()), current:GetFlexNum() or 0, FaceposerExt.ConVars.MaxFlexes:GetInt())
    end
    self:RebuildControlPanel(current)
    return
  end

  if self.FaceTimer > CurTime() then return end
  if (self.NextExtTick or 0) > CurTime() then return end
  self.NextExtTick = CurTime() + 0.1

  local ent = self:FacePoserEntity()
  if not IsValid(ent) then return end

  -- Keep extended slots applied on server at 10Hz only when unsafe native >=96 writes are enabled
  -- or a real detour hook is active.
  local allowUnsafe = FaceposerExt.ConVars.AllowNativeGt96 and FaceposerExt.ConVars.AllowNativeGt96:GetBool()
  local stored = FaceposerExt.ServerEntityWeights and FaceposerExt.ServerEntityWeights[ent:EntIndex()]
  if stored and allowUnsafe then
    for idx, val in pairs(stored) do
      if idx >= MAXSTUDIOFLEXCTRL then
        FaceposerExt.SetFlexWeight(ent, idx, val)
      end
    end
  end
end

function TOOL:LeftClick(trace)
  local ent = trace.Entity
  if IsValid(ent) and ent:GetClass() == "prop_effect" then ent = ent.AttachedEntity end
  if not IsValid(ent) then return false end
  if (ent:GetFlexNum() or 0) == 0 then
    if SERVER then
      FaceposerExt.Log(1, "LeftClick rejected: %s has 0 flex controllers.", tostring(ent:GetModel()))
    end
    return false
  end

  self.FaceTimer = 0
  self:SetFacePoserEntity(ent)
  if SERVER then
    FaceposerExt.Log(2, "Targeting %s (flexNum=%d, manipulator=%s)",
      tostring(ent:GetModel()), ent:GetFlexNum(), tostring(ent.HasFlexManipulatior and ent:HasFlexManipulatior()))
  end
  return true
end

function TOOL:RightClick(trace)
  local ent = trace.Entity
  if IsValid(ent) and ent:GetClass() == "prop_effect" then ent = ent.AttachedEntity end

  if SERVER then
    self:SetFacePoserEntity(ent)
  end
  if not IsValid(ent) then return true end
  local flexNum = ent:GetFlexNum() or 0
  if flexNum == 0 then return false end

  if SERVER then
    self.FaceTimer = CurTime() + 0.5
    if game.SinglePlayer() then
      self:GetOwner():ConCommand("faceposer_ext_pull_sample")
    end
    return true
  end

  net.Start("FPExt_RequestSample")
    net.WriteEntity(ent)
  net.SendToServer()
  return true
end

if SERVER then return end

-- Client-side dynamic state (no 96-ConVar limit)
TOOL.ClientConVar["scale"] = "1.0"
TOOL.ClientConVar["show_hidden"] = "0"

local ClientWeights = {}     -- [entIndex][flexId] = float
local SliderRefs = {}        -- [flexId] = DNumSlider
local PendingNet = {}        -- [entIndex] = { ent = Entity, values = { [flexId] = float } }
local CurrentTarget = NULL
local IsBuildingPanel = false

local function QueueFlexNet(ent, idx, val)
  if not IsValid(ent) then return end
  local entIdx = ent:EntIndex()
  local bucket = PendingNet[entIdx]
  if not bucket then
    bucket = { ent = ent, values = {} }
    PendingNet[entIdx] = bucket
  end
  bucket.ent = ent
  bucket.values[idx] = val
end

-- Flush dragged slider updates at ~30Hz instead of flooding net messages every frame.
timer.Create("FPExt_NetFlush", 0.033, 0, function()
  for entIdx, bucket in pairs(PendingNet) do
    PendingNet[entIdx] = nil
    local ent = bucket.ent
    if IsValid(ent) then
      local list = {}
      for idx, val in pairs(bucket.values) do
        list[#list + 1] = { id = idx, val = val }
      end
      if #list == 1 then
        net.Start("FPExt_SetFlex")
          net.WriteEntity(ent)
          net.WriteUInt(list[1].id, 12)
          net.WriteFloat(list[1].val)
        net.SendToServer()
      elseif #list > 1 then
        for startIdx = 1, #list, 256 do
          local endIdx = math.min(startIdx + 255, #list)
          net.Start("FPExt_SetBatch")
            net.WriteEntity(ent)
            net.WriteUInt(endIdx - startIdx + 1, 12)
            for k = startIdx, endIdx do
              net.WriteUInt(list[k].id, 12)
              net.WriteFloat(list[k].val)
            end
          net.SendToServer()
        end
      end
    end
  end
end)

local function ScheduleRebuild(faceEntity)
  timer.Create("FPExt_RebuildCP", 0.05, 1, function()
    local ply = LocalPlayer()
    if not IsValid(ply) then return end
    local wep = ply:GetActiveWeapon()
    if IsValid(wep) and wep:GetClass() == "gmod_tool" then
      local tool = wep:GetToolObject()
      if tool and tool.RebuildControlPanel then
        tool:RebuildControlPanel(faceEntity)
      end
    end
  end)
end

local PRESET_DIR = "extended_faceposer_presets"

local QUICK_FACES = {
  { label = "#faceposer.clear", fallback = "Clear", mat = "vgui/face/clear", clearAll = true },
  { label = "#faceposer.openeyes", fallback = "Open Eyes", mat = "vgui/face/open_eyes", values = {
    [0] = 1, [1] = 1, [2] = 0, [3] = 0, [4] = 0, [5] = 0, [6] = 0, [7] = 0, [8] = 0, [9] = 0,
  } },
  { label = "#faceposer.closeeyes", fallback = "Close Eyes", mat = "vgui/face/close_eyes", values = {
    [0] = 0, [1] = 0, [2] = 1, [3] = 1, [4] = 1, [5] = 1, [6] = 1, [7] = 1, [8] = 1, [9] = 1,
  } },
  { label = "#faceposer.angryeyebrows", fallback = "Angry Eyebrows", mat = "vgui/face/angry_eyebrows", values = {
    [10] = 0, [11] = 0, [12] = 1, [13] = 1, [14] = 0.5, [15] = 0.5,
  } },
  { label = "#faceposer.normaleyebrows", fallback = "Normal Eyebrows", mat = "vgui/face/normal_eyebrows", values = {
    [10] = 0, [11] = 0, [12] = 0, [13] = 0, [14] = 0, [15] = 0,
  } },
  { label = "#faceposer.sorryeyebrows", fallback = "Sorry Eyebrows", mat = "vgui/face/sorry_eyebrows", values = {
    [10] = 1, [11] = 1, [12] = 0, [13] = 0, [14] = 0, [15] = 0,
  } },
  { label = "#faceposer.grin", fallback = "Grin", mat = "vgui/face/grin", values = {
    [20] = 1, [21] = 1, [22] = 1, [23] = 1, [24] = 0, [25] = 0, [26] = 0, [27] = 1, [28] = 1,
    [29] = 0, [30] = 0, [31] = 0, [32] = 0, [33] = 1, [34] = 1, [35] = 0, [36] = 0, [37] = 0,
    [38] = 0, [39] = 1, [40] = 0, [41] = 0, [42] = 1, [43] = 1,
  } },
  { label = "#faceposer.sad", fallback = "Sad", mat = "vgui/face/sad", values = {
    [20] = 0, [21] = 0, [22] = 0, [23] = 0, [24] = 1, [25] = 1, [26] = 0, [27] = 0, [28] = 0,
    [29] = 0, [30] = 0, [31] = 0, [32] = 0, [33] = 0, [34] = 0, [35] = 0, [36] = 0, [37] = 0,
    [38] = 0.5, [39] = 0, [40] = 0, [41] = 0, [42] = 0, [43] = 0,
  } },
  { label = "#faceposer.smile", fallback = "Smile", mat = "vgui/face/smile", values = {
    [20] = 1, [21] = 1, [22] = 1, [23] = 1, [24] = 0, [25] = 0, [26] = 0, [27] = 0.6, [28] = 0.4,
    [29] = 0, [30] = 0, [31] = 0, [32] = 0, [33] = 1, [34] = 1, [35] = 0, [36] = 0, [37] = 0,
    [38] = 0, [39] = 0, [40] = 1, [41] = 1, [42] = 0, [43] = 0, [44] = 0,
  } },
}

local function PhraseOr(key, fallback)
  local txt = language and language.GetPhrase and language.GetPhrase(key) or ""
  if not txt or txt == "" or txt == key or txt == ("#" .. key) then
    return fallback
  end
  return txt
end

local function SanitizePresetFilename(name)
  local cleaned = tostring(name or ""):gsub("[^%w%-%_ ]", ""):Trim():gsub("%s+", "_")
  if cleaned == "" then return nil end
  return cleaned:sub(1, 64)
end

local function LoadCustomPresets()
  local out = {}
  local files = file.Find(PRESET_DIR .. "/*.json", "DATA") or {}
  for _, fname in ipairs(files) do
    local raw = file.Read(PRESET_DIR .. "/" .. fname, "DATA")
    if raw then
      local parsed = util.JSONToTable(raw)
      if istable(parsed) and isstring(parsed.name) and istable(parsed.flexes) then
        out[parsed.name] = {
          name = parsed.name,
          file = fname,
          scale = tonumber(parsed.scale) or 1,
          flexes = parsed.flexes,
          custom = true,
        }
      end
    end
  end
  return out
end

local function SaveCustomPreset(name, ent, flexNum, scale)
  local slug = SanitizePresetFilename(name)
  if not slug then return false, "invalid_name" end
  file.CreateDir(PRESET_DIR)

  local entIdx = ent:EntIndex()
  local stored = ClientWeights[entIdx] or {}
  local flexes = {}
  for i = 0, flexNum - 1 do
    local v = stored[i]
    if v == nil then v = 0 end
    if math.abs(v) > 0.0001 then
      flexes[tostring(i)] = tonumber(string.format("%.4f", v)) or v
    end
  end

  local payload = {
    name = name,
    scale = tonumber(string.format("%.3f", scale or 1)) or 1,
    flexes = flexes,
  }
  local json = util.TableToJSON(payload, true)
  if not json then return false, "encode_failed" end
  file.Write(PRESET_DIR .. "/" .. slug .. ".json", json)
  return true, slug .. ".json"
end

local function DeleteCustomPreset(entry)
  if not entry or not entry.file then return false end
  local path = PRESET_DIR .. "/" .. entry.file
  if file.Exists(path, "DATA") then
    file.Delete(path)
    return true
  end
  return false
end

local function FormatFlexLabel(item)
  local base = string.NiceName(item.name)
  if item.min == item.max then
    return base .. " [0]"
  end
  return base
end

local function SendFlexUpdate(ent, idx, val)
  if not IsValid(ent) then return end
  local entIdx = ent:EntIndex()
  ClientWeights[entIdx] = ClientWeights[entIdx] or {}
  ClientWeights[entIdx][idx] = val

  local ok, route = FaceposerExt.SetFlexWeight(ent, idx, val)
  QueueFlexNet(ent, idx, val)

  if idx >= MAXSTUDIOFLEXCTRL and not ok and route == "engine_clamped" then
    FaceposerExt.Log(3, "CL flex #%d (%s) = %.2f -> engine_clamped",
      idx, tostring(ent:GetFlexName(idx)), val)
  end
end

local function SendBatchUpdate(ent, pairsList)
  if not IsValid(ent) or #pairsList == 0 then return end
  local entIdx = ent:EntIndex()
  ClientWeights[entIdx] = ClientWeights[entIdx] or {}

  -- Chunk at 256 flexes per net message to stay safely under 64KB net limit.
  local chunkSize = 256
  for startIdx = 1, #pairsList, chunkSize do
    local endIdx = math.min(startIdx + chunkSize - 1, #pairsList)
    local chunkCount = endIdx - startIdx + 1
    net.Start("FPExt_SetBatch")
      net.WriteEntity(ent)
      net.WriteUInt(chunkCount, 12)
      for k = startIdx, endIdx do
        local entry = pairsList[k]
        ClientWeights[entIdx][entry.id] = entry.val
        FaceposerExt.SetFlexWeight(ent, entry.id, entry.val)
        net.WriteUInt(entry.id, 12)
        net.WriteFloat(entry.val)
      end
    net.SendToServer()
  end
end

local function ApplyFlexTable(ent, flexNum, valuesMap, clearUnspecified)
  if not IsValid(ent) then return end
  local batch = {}
  for i = 0, flexNum - 1 do
    local v = valuesMap[i]
    if v == nil then
      v = valuesMap[tostring(i)]
    end
    if v ~= nil or clearUnspecified then
      local num = tonumber(v) or 0
      local mn, mx = ent:GetFlexBounds(i)
      if mx ~= mn then
        num = math.Clamp(num, mn, mx)
      end
      batch[#batch + 1] = { id = i, val = num }
      if IsValid(SliderRefs[i]) then
        SliderRefs[i].FPExtSilent = true
        SliderRefs[i]:SetValue(num)
        SliderRefs[i].FPExtSilent = false
      end
    end
  end
  SendBatchUpdate(ent, batch)
end

local function ApplyScaleValue(ent, scaleSlider, scale)
  if not IsValid(ent) then return end
  local clamped = math.Clamp(tonumber(scale) or 1, -5, 5)
  if IsValid(scaleSlider) then
    scaleSlider.FPExtSilent = true
    scaleSlider:SetValue(clamped)
    scaleSlider.FPExtSilent = false
  end
  RunConsoleCommand("faceposer_ext_scale", string.format("%.2f", clamped))
  net.Start("FPExt_SetScale")
    net.WriteEntity(ent)
    net.WriteFloat(clamped)
  net.SendToServer()
end

net.Receive("FPExt_SampleResponse", function()
  local ent = net.ReadEntity()
  local scale = net.ReadFloat()
  local count = net.ReadUInt(12)
  if not IsValid(ent) then return end

  local entIdx = ent:EntIndex()
  ClientWeights[entIdx] = ClientWeights[entIdx] or {}
  for i = 0, count - 1 do
    local val = net.ReadFloat()
    ClientWeights[entIdx][i] = val
    if IsValid(SliderRefs[i]) then
      SliderRefs[i].FPExtSilent = true
      SliderRefs[i]:SetValue(val)
      SliderRefs[i].FPExtSilent = false
    end
  end

  RunConsoleCommand("faceposer_ext_scale", string.format("%.2f", scale))
  FaceposerExt.Log(2, "CL sampled %d flex weights from %s (scale=%.2f)", count, tostring(ent:GetModel()), scale)
end)

net.Receive("FPExt_SyncFlex", function()
  local ent = net.ReadEntity()
  local idx = net.ReadUInt(12)
  local val = net.ReadFloat()
  if not IsValid(ent) then return end
  ClientWeights[ent:EntIndex()] = ClientWeights[ent:EntIndex()] or {}
  ClientWeights[ent:EntIndex()][idx] = val
  FaceposerExt.SetFlexWeight(ent, idx, val)
end)

net.Receive("FPExt_SyncBatch", function()
  local ent = net.ReadEntity()
  local count = net.ReadUInt(12)
  if not IsValid(ent) or count > 1024 then return end
  local entIdx = ent:EntIndex()
  ClientWeights[entIdx] = ClientWeights[entIdx] or {}
  for _ = 1, count do
    local idx = net.ReadUInt(12)
    local val = net.ReadFloat()
    ClientWeights[entIdx][idx] = val
    FaceposerExt.SetFlexWeight(ent, idx, val)
  end
end)

concommand.Add("faceposer_ext_pull_sample", function()
  if not IsValid(CurrentTarget) then return end
  net.Start("FPExt_RequestSample")
    net.WriteEntity(CurrentTarget)
  net.SendToServer()
end)

local function BuildCPanelInner(CPanel, faceEntity)
  if IsValid(CPanel.FPExtRoot) then
    CPanel.FPExtRoot:Remove()
  end

  SliderRefs = {}
  CurrentTarget = faceEntity

  local root = vgui.Create("DPanel", CPanel)
  root.Paint = nil
  root:DockPadding(4, 2, 4, 8)
  root:SetWide(math.max(CPanel:GetWide() - 8, 220))
  CPanel.FPExtRoot = root
  CPanel:AddItem(root)

  local function RefreshLayout()
    timer.Create("FPExt_LayoutRefresh", 0, 1, function()
      if not IsValid(root) then return end
      local totalH = 12
      for _, child in ipairs(root:GetChildren()) do
        if IsValid(child) and child:IsVisible() then
          if child.InvalidateLayout then child:InvalidateLayout(true) end
          local _, t, _, b = child:GetDockMargin()
          totalH = totalH + child:GetTall() + (t or 0) + (b or 0)
        end
      end
      local targetH = math.max(totalH, 48)
      if root:GetTall() ~= targetH then
        root:SetTall(targetH)
      end
      root:InvalidateLayout(true)
      if IsValid(CPanel) then
        CPanel:InvalidateLayout(true)
      end
    end)
  end

  -- Stock description line
  local desc = vgui.Create("DLabel", root)
  desc:SetText(PhraseOr("tool.faceposer.desc", "Alter the expressions of NPCs and Ragdolls"))
  desc:SetWrap(true)
  desc:SetAutoStretchVertical(true)
  desc:SetTextColor(Color(45, 45, 45))
  desc:Dock(TOP)
  desc:DockMargin(2, 2, 2, 6)

  if not IsValid(faceEntity) or (faceEntity:GetFlexNum() or 0) == 0 then
    RefreshLayout()
    return
  end

  local flexNum = faceEntity:GetFlexNum() or 0
  local scaleCvar = GetConVar("faceposer_ext_scale")
  local scaleSlider = nil

  -- Presets dropdown row (loads both stock "face" presets and custom >96 JSON presets)
  local presetRow = vgui.Create("DPanel", root)
  presetRow.Paint = nil
  presetRow:SetTall(22)
  presetRow:Dock(TOP)
  presetRow:DockMargin(0, 0, 0, 6)

  local presetCombo = vgui.Create("DComboBox", presetRow)
  presetCombo:SetSortItems(true)
  presetCombo:Dock(FILL)
  presetCombo:DockMargin(0, 0, 4, 0)

  local savePresetBtn = vgui.Create("DImageButton", presetRow)
  savePresetBtn:SetImage("icon16/add.png")
  savePresetBtn:SetKeepAspect(true)
  savePresetBtn:SetSize(20, 20)
  savePresetBtn:SetTooltip("Save Preset (supports >96 flexes)")
  savePresetBtn:Dock(RIGHT)
  savePresetBtn:DockMargin(0, 1, 2, 1)

  local settingsBtn = vgui.Create("DImageButton", presetRow)
  settingsBtn:SetImage("icon16/cog.png")
  settingsBtn:SetKeepAspect(true)
  settingsBtn:SetSize(20, 20)
  settingsBtn:SetTooltip("Face Poser (Rust) Settings & Module Status")
  settingsBtn:Dock(RIGHT)
  settingsBtn:DockMargin(0, 1, 2, 1)

  local managePresetBtn = vgui.Create("DImageButton", presetRow)
  managePresetBtn:SetImage("icon16/wrench.png")
  managePresetBtn:SetKeepAspect(true)
  managePresetBtn:SetSize(20, 20)
  managePresetBtn:SetTooltip("Manage Saved Presets")
  managePresetBtn:Dock(RIGHT)
  managePresetBtn:DockMargin(2, 1, 2, 1)

  local function OpenSettingsWindow()
    if IsValid(FaceposerExt.SettingsFrame) then
      FaceposerExt.SettingsFrame:MakePopup()
      return
    end

    local fr = vgui.Create("DFrame")
    fr:SetTitle("Face Poser (Rust) — Settings")
    fr:SetSize(340, 300)
    fr:Center()
    fr:MakePopup()
    FaceposerExt.SettingsFrame = fr

    local modOk = FaceposerExt.ModuleLoaded == true
    local status = (modOk and flexext and flexext.get_status and flexext.get_status()) or {}
    local hstats = (modOk and flexext and flexext.get_hook_stats and flexext.get_hook_stats()) or {}
    local hookState = tostring(status.hook_state or "not_loaded")
    local clientUpdated = status.client_updated == true
    local autoAdapted = status.auto_adapted == true
    local diffCount = tonumber(status.diff_count) or 0
    local diffSummary = tostring(status.diff_summary or "")

    local statusBox = vgui.Create("DPanel", fr)
    statusBox:Dock(TOP)
    statusBox:DockMargin(4, 4, 4, 6)
    statusBox:DockPadding(8, 6, 8, 6)
    statusBox:SetTall((autoAdapted or clientUpdated) and 82 or 52)
    statusBox.Paint = function(_, w, h)
      local bg = (modOk and hookState == "hook_active")
        and Color(24, 58, 38) or (modOk and Color(70, 50, 18) or Color(72, 28, 28))
      draw.RoundedBox(4, 0, 0, w, h, bg)
    end

    local titleLbl = vgui.Create("DLabel", statusBox)
    titleLbl:SetText(modOk and "Rust Module: INSTALLED" or "Rust Module: NOT DETECTED")
    titleLbl:SetTextColor(Color(240, 245, 250))
    titleLbl:Dock(TOP)
    titleLbl:SetTall(18)

    local detailLbl = vgui.Create("DLabel", statusBox)
    if modOk then
      detailLbl:SetText(string.format("Hook: %s", hookState))
    else
      detailLbl:SetText("Install gmcl_flexext_win64.dll & gmsv_flexext_win64.dll in garrysmod/lua/bin/")
    end
    detailLbl:SetWrap(true)
    detailLbl:SetAutoStretchVertical(true)
    detailLbl:SetTextColor(Color(210, 220, 232))
    detailLbl:Dock(TOP)

    if autoAdapted then
      local adaptLbl = vgui.Create("DLabel", statusBox)
      adaptLbl:SetText(string.format("GMod client.dll updated — Rust auto-adapted %d value(s) seamlessly! %s", diffCount, diffSummary))
      adaptLbl:SetWrap(true)
      adaptLbl:SetAutoStretchVertical(true)
      adaptLbl:SetTextColor(Color(134, 239, 172))
      adaptLbl:Dock(TOP)
    elseif clientUpdated then
      local warnLbl = vgui.Create("DLabel", statusBox)
      warnLbl:SetText("GMod client.dll changed — safe fallback active. Update flexext DLL.")
      warnLbl:SetWrap(true)
      warnLbl:SetAutoStretchVertical(true)
      warnLbl:SetTextColor(Color(255, 210, 110))
      warnLbl:Dock(TOP)
    end

    -- Debug level selector
    local dbgRow = vgui.Create("DPanel", fr)
    dbgRow.Paint = nil
    dbgRow:SetTall(24)
    dbgRow:Dock(TOP)
    dbgRow:DockMargin(6, 4, 6, 4)

    local dbgLbl = vgui.Create("DLabel", dbgRow)
    dbgLbl:SetText("Console Debug:")
    dbgLbl:SetWide(115)
    dbgLbl:Dock(LEFT)

    local dbgCombo = vgui.Create("DComboBox", dbgRow)
    dbgCombo:SetSortItems(false)
    dbgCombo:Dock(FILL)
    dbgCombo:AddChoice("Off (0)", 0)
    dbgCombo:AddChoice("Errors (1)", 1)
    dbgCombo:AddChoice("Info (2)", 2)
    dbgCombo:AddChoice("Verbose (3)", 3)
    local curDbg = FaceposerExt.ConVars.DebugLevel and FaceposerExt.ConVars.DebugLevel:GetInt() or 2
    dbgCombo:ChooseOptionID(math.Clamp(curDbg + 1, 1, 4))
    dbgCombo.OnSelect = function(_, _, _, lvl)
      RunConsoleCommand("flexext_debug", tostring(lvl))
    end

    -- Hook mode selector
    local modeRow = vgui.Create("DPanel", fr)
    modeRow.Paint = nil
    modeRow:SetTall(24)
    modeRow:Dock(TOP)
    modeRow:DockMargin(6, 2, 6, 4)

    local modeLbl = vgui.Create("DLabel", modeRow)
    modeLbl:SetText("Hook Mode:")
    modeLbl:SetWide(115)
    modeLbl:Dock(LEFT)

    local modeCombo = vgui.Create("DComboBox", modeRow)
    modeCombo:SetSortItems(false)
    modeCombo:Dock(FILL)
    local modes = { "hybrid", "replace", "setup_only", "passthrough" }
    local curMode = tostring(hstats.hook_mode or "hybrid")
    for idx, m in ipairs(modes) do
      modeCombo:AddChoice(m, m, m == curMode)
    end
    modeCombo:SetEnabled(modOk and flexext and flexext.set_hook_mode ~= nil)
    modeCombo.OnSelect = function(_, _, _, m)
      RunConsoleCommand("flexext_hook_mode", tostring(m))
    end

    local function AddToolAction(label, fn)
      local b = vgui.Create("DButton", fr)
      b:SetText(label)
      b:SetTall(24)
      b:Dock(TOP)
      b:DockMargin(6, 2, 6, 2)
      b.DoClick = fn
      return b
    end

    AddToolAction("Check DLL & GMod Update Status", function()
      RunConsoleCommand("flexext_check_dll")
      RunConsoleCommand("flexext_check_update")
      RunConsoleCommand("flexext_hook_stats")
    end)

    AddToolAction("Dump Selected Model Diagnostics", function()
      if IsValid(faceEntity) then
        FaceposerExt.DumpModel(faceEntity)
      else
        FaceposerExt.Log(1, "Select or look at a model first.")
      end
    end)

    AddToolAction("Self-Test All Flexes (>96)", function()
      RunConsoleCommand("flexext_selftest")
    end)

    AddToolAction("Refresh Module Scan", function()
      RunConsoleCommand("flexext_diag")
      fr:Close()
    end)
  end

  settingsBtn.DoClick = OpenSettingsWindow

  local customPresets = {}

  local function PopulatePresets()
    presetCombo:Clear()
    customPresets = LoadCustomPresets()

    local stock = (presets and presets.GetTable and presets.GetTable("face")) or {}
    for name, data in pairs(stock) do
      if istable(data) and not customPresets[name] then
        presetCombo:AddChoice(name, { stock = true, name = name, data = data })
      end
    end
    for name, entry in pairs(customPresets) do
      presetCombo:AddChoice(name, entry)
    end
  end

  PopulatePresets()

  presetCombo.OnSelect = function(_, _, _, data)
    if not IsValid(faceEntity) or not istable(data) then return end
    if data.custom then
      ApplyFlexTable(faceEntity, flexNum, data.flexes, true)
      ApplyScaleValue(faceEntity, scaleSlider, data.scale)
      return
    end
    if data.stock and istable(data.data) then
      local map = {}
      local targetScale = 1
      for k, v in pairs(data.data) do
        local idxStr = string.match(tostring(k), "^faceposer_flex(%d+)$")
        if idxStr then
          map[tonumber(idxStr)] = tonumber(v) or 0
        elseif k == "faceposer_scale" then
          targetScale = tonumber(v) or 1
        end
      end
      ApplyFlexTable(faceEntity, flexNum, map, true)
      ApplyScaleValue(faceEntity, scaleSlider, targetScale)
    end
  end

  savePresetBtn.DoClick = function()
    if not IsValid(faceEntity) then return end
    Derma_StringRequest(
      "Save Face Preset",
      "Enter a name for this expression preset (saves all " .. flexNum .. " flexes):",
      "",
      function(name)
        name = (name or ""):Trim()
        if name == "" then return end
        local curScale = IsValid(scaleSlider) and scaleSlider:GetValue() or 1
        local ok = SaveCustomPreset(name, faceEntity, flexNum, curScale)
        if ok then
          PopulatePresets()
          presetCombo:SetValue(name)
        end
      end
    )
  end

  managePresetBtn.DoClick = function()
    local menu = DermaMenu()
    menu:AddOption("Save Current Pose...", function()
      savePresetBtn:DoClick()
    end):SetIcon("icon16/add.png")

    local hasCustom = next(customPresets) ~= nil
    if hasCustom then
      local sub, subPnl = menu:AddSubMenu("Delete Custom Preset")
      subPnl:SetIcon("icon16/delete.png")
      for name, entry in SortedPairs(customPresets) do
        sub:AddOption(name, function()
          if DeleteCustomPreset(entry) then
            PopulatePresets()
          end
        end):SetIcon("icon16/cross.png")
      end
    end

    menu:Open()
  end

  -- Quick Face expression thumbnail grid (stock vgui/face/* materials, 64x32)
  local quickGrid = vgui.Create("DIconLayout", root)
  quickGrid:SetSpaceX(1)
  quickGrid:SetSpaceY(1)
  quickGrid:Dock(TOP)
  quickGrid:DockMargin(0, 0, 0, 8)

  local function UpdateQuickGridHeight(w)
    local cols = math.max(1, math.floor((math.max(w, 65) + 1) / 65))
    local rows = math.ceil(#QUICK_FACES / cols)
    local targetH = rows * 33 + 1
    if quickGrid:GetTall() ~= targetH then
      quickGrid:SetTall(targetH)
    end
  end

  for _, entry in ipairs(QUICK_FACES) do
    local btn = quickGrid:Add("DImageButton")
    btn:SetSize(64, 32)
    btn:SetImage(entry.mat)
    btn:SetKeepAspect(false)
    btn:SetTooltip(PhraseOr(entry.label, entry.fallback))
    btn.DoClick = function()
      if not IsValid(faceEntity) then return end
      if entry.clearAll then
        ApplyFlexTable(faceEntity, flexNum, {}, true)
      elseif entry.values then
        ApplyFlexTable(faceEntity, flexNum, entry.values, false)
      end
    end
  end

  UpdateQuickGridHeight(root:GetWide() - 8)
  root.PerformLayout = function(pnl, w)
    UpdateQuickGridHeight(w - 8)
    RefreshLayout()
  end

  -- Flex Scale slider + stock blue help text
  scaleSlider = vgui.Create("DNumSlider", root)
  scaleSlider:SetText(PhraseOr("tool.faceposer.scale", "Flex Scale:"))
  scaleSlider:SetMin(-5)
  scaleSlider:SetMax(5)
  scaleSlider:SetDecimals(2)
  scaleSlider:SetDefaultValue(1)
  scaleSlider:SetDark(true)
  scaleSlider:SetTall(18)
  scaleSlider:Dock(TOP)
  scaleSlider:DockMargin(2, 2, 2, 1)
  scaleSlider.FPExtSilent = true
  scaleSlider:SetValue(scaleCvar and scaleCvar:GetFloat() or 1)
  scaleSlider.FPExtSilent = false
  scaleSlider.OnValueChanged = function(pnl, val)
    if pnl.FPExtSilent or not IsValid(faceEntity) then return end
    RunConsoleCommand("faceposer_ext_scale", string.format("%.2f", val))
    net.Start("FPExt_SetScale")
      net.WriteEntity(faceEntity)
      net.WriteFloat(val)
    net.SendToServer()
  end

  local scaleHelp = vgui.Create("DLabel", root)
  scaleHelp:SetText(PhraseOr("tool.faceposer.scale.help", "The face will become distorted if you set this too high. Leave it at 1 if you're not sure!"))
  scaleHelp:SetWrap(true)
  scaleHelp:SetAutoStretchVertical(true)
  scaleHelp:SetTextColor(Color(35, 100, 220))
  scaleHelp:Dock(TOP)
  scaleHelp:DockMargin(14, 0, 4, 8)

  -- Stock Randomize button
  local randBtn = vgui.Create("DButton", root)
  randBtn:SetText(PhraseOr("tool.faceposer.randomize", "Randomize"))
  randBtn:SetTall(24)
  randBtn:Dock(TOP)
  randBtn:DockMargin(0, 0, 0, 6)
  randBtn.DoClick = function()
    if not IsValid(faceEntity) then return end
    local batch = {}
    for i = 0, flexNum - 1 do
      local mn, mx = faceEntity:GetFlexBounds(i)
      if mx ~= mn then
        local r = math.Rand(mn, mx)
        batch[#batch + 1] = { id = i, val = r }
        if IsValid(SliderRefs[i]) then
          SliderRefs[i].FPExtSilent = true
          SliderRefs[i]:SetValue(r)
          SliderRefs[i].FPExtSilent = false
        end
      end
    end
    SendBatchUpdate(faceEntity, batch)
  end

  -- Stock inline Quick Filter row
  local filterRow = vgui.Create("DPanel", root)
  filterRow.Paint = nil
  filterRow:SetTall(22)
  filterRow:Dock(TOP)
  filterRow:DockMargin(0, 0, 0, 6)

  local filterLbl = vgui.Create("DLabel", filterRow)
  filterLbl:SetText(PhraseOr("spawnmenu.quick_filter_tool", "Quick Filter:"))
  filterLbl:SetTextColor(Color(40, 40, 40))
  filterLbl:SetWide(80)
  filterLbl:Dock(LEFT)
  filterLbl:DockMargin(2, 0, 4, 0)

  local filter = vgui.Create("DTextEntry", filterRow)
  filter:Dock(FILL)
  filter:SetUpdateOnType(true)

  -- Group flex controllers just like stock Face Poser, keeping >=96 in Extended (96+).
  local flexGroups = {}
  local groupCount = 0
  local entIdx = faceEntity:EntIndex()
  ClientWeights[entIdx] = ClientWeights[entIdx] or {}

  for i = 0, flexNum - 1 do
    local name = faceEntity:GetFlexName(i) or ("flex_" .. i)
    if not IsUselessFaceFlex(name) then
      local group = faceEntity:GetFlexType(i)
      if group == name or not group or group == "" then
        group = PhraseOr("spawnmenu.category.other", "Other")
      end
      if i >= MAXSTUDIOFLEXCTRL then
        group = "Extended (96+)"
      end

      local mn, mx = faceEntity:GetFlexBounds(i)
      if not flexGroups[group] then
        groupCount = groupCount + 1
        flexGroups[group] = {
          sortId = (i >= MAXSTUDIOFLEXCTRL) and 0 or groupCount,
          items = {},
        }
      end
      table.insert(flexGroups[group].items, {
        id = i,
        name = name,
        min = mn,
        max = mx,
        default = 0,
        searchKey = string.format("%03d %s", i, name):lower(),
      })
    end
  end

  local categories = {}
  local moreThanOneGroup = table.Count(flexGroups) > 1

  for group, groupData in SortedPairsByMemberValue(flexGroups, "sortId") do
    table.sort(groupData.items, function(a, b) return a.id < b.id end)

    local cat = vgui.Create("DCollapsibleCategory", root)
    cat:SetLabel(string.NiceName(group))
    cat:Dock(TOP)
    cat:DockMargin(0, 3, 0, 0)
    if cat.SetAnimTime then cat:SetAnimTime(0) end

    local list = vgui.Create("DListLayout", cat)
    list:DockPadding(4, 2, 4, 4)
    cat:SetContents(list)

    local catEntry = {
      cat = cat,
      list = list,
      items = groupData.items,
      built = false,
      sliders = {},
    }

    -- Lazy-build DNumSliders on expand so 128-512+ flex models stay snappy.
    local function EnsureBuilt()
      if catEntry.built then return end
      catEntry.built = true

      for _, item in ipairs(catEntry.items) do
        local ctrl = vgui.Create("DNumSlider", list)
        ctrl:SetTall(18)
        ctrl:SetText(FormatFlexLabel(item))
        ctrl:SetMin(item.min)
        ctrl:SetMax(item.max == item.min and item.min + 1 or item.max)
        ctrl:SetDecimals(2)
        ctrl:SetDefaultValue(item.default)
        ctrl:SetDark(true)
        ctrl:SetValue(ClientWeights[entIdx][item.id] or 0)
        ctrl:SetEnabled(item.min ~= item.max)

        if item.min == item.max then
          ctrl:SetTooltip("Zero bounds (min == max). Disabled to prevent math.Remap NaN.")
        end

        ctrl.OnValueChanged = function(pnl, val)
          if pnl.FPExtSilent then return end
          SendFlexUpdate(faceEntity, item.id, val)
        end

        ctrl.searchKey = item.searchKey
        list:Add(ctrl)
        SliderRefs[item.id] = ctrl
        catEntry.sliders[#catEntry.sliders + 1] = ctrl
      end

      if moreThanOneGroup then
        local btnRow = vgui.Create("DPanel", list)
        btnRow.Paint = nil
        btnRow:SetTall(22)

        local btnClear = vgui.Create("DButton", btnRow)
        btnClear:SetText(PhraseOr("faceposer.clear", "Clear"))
        btnClear:SetWide(60)
        btnClear:DockMargin(6, 2, 0, 0)
        btnClear:Dock(RIGHT)
        btnClear.DoClick = function()
          local batch = {}
          for _, item in ipairs(catEntry.items) do
            batch[#batch + 1] = { id = item.id, val = item.default }
            if IsValid(SliderRefs[item.id]) then
              SliderRefs[item.id].FPExtSilent = true
              SliderRefs[item.id]:SetValue(item.default)
              SliderRefs[item.id].FPExtSilent = false
            end
          end
          SendBatchUpdate(faceEntity, batch)
        end

        local btnRnd = vgui.Create("DButton", btnRow)
        btnRnd:SetText(PhraseOr("tool.faceposer.randomize", "Randomize"))
        btnRnd:DockMargin(0, 2, 0, 0)
        btnRnd:Dock(FILL)
        btnRnd.DoClick = function()
          local batch = {}
          for _, item in ipairs(catEntry.items) do
            if item.max ~= item.min then
              local r = math.Rand(item.min, item.max)
              batch[#batch + 1] = { id = item.id, val = r }
              if IsValid(SliderRefs[item.id]) then
                SliderRefs[item.id].FPExtSilent = true
                SliderRefs[item.id]:SetValue(r)
                SliderRefs[item.id].FPExtSilent = false
              end
            end
          end
          SendBatchUpdate(faceEntity, batch)
        end

        list:Add(btnRow)
      end
    end

    catEntry.ensureBuilt = EnsureBuilt

    local startOpen = (flexNum <= 64) or (group == "Extended (96+)") or (groupData.sortId == 1)
    cat:SetExpanded(startOpen)
    if startOpen then
      EnsureBuilt()
    end

    cat.OnToggle = function(_, expanded)
      if expanded then
        EnsureBuilt()
      end
      RefreshLayout()
    end

    categories[#categories + 1] = catEntry
  end

  -- Debounced Quick Filter (matches name or flex index)
  filter.OnValueChange = function(_, txt)
    local query = (txt or ""):lower():Trim()
    timer.Create("FPExt_FilterDebounce", 0.12, 1, function()
      if not IsValid(root) then return end
      for _, entry in ipairs(categories) do
        local anyMatch = false
        for _, item in ipairs(entry.items) do
          if query == "" or item.searchKey:find(query, 1, true) ~= nil then
            anyMatch = true
            break
          end
        end

        if IsValid(entry.cat) then
          entry.cat:SetVisible(anyMatch)
          if query ~= "" and anyMatch then
            entry.ensureBuilt()
            entry.cat:SetExpanded(true)
          end
        end

        if entry.built then
          for _, ctrl in ipairs(entry.sliders) do
            if IsValid(ctrl) then
              local show = (query == "") or (ctrl.searchKey:find(query, 1, true) ~= nil)
              ctrl:SetVisible(show)
            end
          end
          if IsValid(entry.list) then
            entry.list:InvalidateLayout(true)
          end
        end
      end
      RefreshLayout()
    end)
  end

  RefreshLayout()
end

function TOOL.BuildCPanel(CPanel, faceEntity)
  if IsBuildingPanel or not IsValid(CPanel) then return end
  IsBuildingPanel = true
  local ok, err = pcall(BuildCPanelInner, CPanel, faceEntity)
  IsBuildingPanel = false
  if not ok then
    FaceposerExt.Log(1, "BuildCPanel error: %s", tostring(err))
  end
end

local FacePoserTex = surface.GetTextureID("gui/faceposer_indicator")

function TOOL:DrawHUD()
  if GetConVar("gmod_drawtooleffects"):GetInt() == 0 then return end
  local selected = self:FacePoserEntity()
  if not IsValid(selected) or selected:IsWorld() or (selected:GetFlexNum() or 0) == 0 then return end

  local pos = selected:GetPos()
  local eyeAttachment = selected:LookupAttachment("eyes")
  if eyeAttachment and eyeAttachment ~= 0 then
    local att = selected:GetAttachment(eyeAttachment)
    if att then pos = att.Pos end
  else
    for i = 0, selected:GetBoneCount() - 1 do
      local bname = selected:GetBoneName(i)
      if bname and bname:lower():find("head", 1, true) then
        local bpos = selected:GetBonePosition(i)
        if bpos then pos = bpos end
        break
      end
    end
  end

  local scr = pos:ToScreen()
  if not scr.visible then return end
  local side = (pos + LocalPlayer():EyeAngles():Right() * 20):ToScreen()
  local size = math.max(12, math.abs(side.x - scr.x))

  surface.SetDrawColor(255, 255, 255, 255)
  surface.SetTexture(FacePoserTex)
  surface.DrawTexturedRect(scr.x - size, scr.y - size, size * 2, size * 2)
end
