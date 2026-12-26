--[[---------------------------------------------------------------------------
  Faceposer+ Shared Loader & Diagnostics (sh_flexext_loader.lua)
  Target: Garry's Mod 2026.12.03 default branch (win64 / x86_64)
  Supports arbitrary flex counts (>96, >128, up to 1024) with safe fallback.
-----------------------------------------------------------------------------]]

FaceposerExt = FaceposerExt or {}
FaceposerExt.VERSION = "1.3.3"
FaceposerExt.EXPECTED_BUILD = "2026.12.03"
FaceposerExt.MAXSTUDIOFLEXCTRL = 96
FaceposerExt.DEFAULT_MAX_FLEXES = 512

FaceposerExt.ConVars = FaceposerExt.ConVars or {}
FaceposerExt.ConVars.MaxFlexes = CreateConVar(
  "faceposer_ext_max_flexes",
  tostring(FaceposerExt.DEFAULT_MAX_FLEXES),
  FCVAR_ARCHIVE + FCVAR_REPLICATED,
  "Maximum flex controller index allowed by Faceposer+ (default 512, max 1024).",
  96,
  1024
)

FaceposerExt.ConVars.DebugLevel = CreateConVar(
  "faceposer_ext_debug",
  "2",
  FCVAR_ARCHIVE,
  "Console debug verbosity: 0=Off, 1=Errors, 2=Info, 3=Verbose slider trace.",
  0,
  3
)

-- Disabled by default: calling ent:SetFlexWeight(idx >= 96) can corrupt/twitch other flexes
-- in GMod's fixed 96-slot CBaseFlex::m_flexWeight array when no live RunFlexRules hook is attached.
FaceposerExt.ConVars.AllowNativeGt96 = CreateConVar(
  "faceposer_ext_allow_native_gt96",
  "0",
  FCVAR_ARCHIVE + FCVAR_REPLICATED,
  "Unsafe debug toggle: allow calling stock ent:SetFlexWeight for indices >= 96.",
  0,
  1
)

FaceposerExt.ModuleLoaded = false
FaceposerExt.ModuleError = nil
FaceposerExt.HookActive = false
FaceposerExt.ShadowWeights = FaceposerExt.ShadowWeights or {}
FaceposerExt.WokeEntities = FaceposerExt.WokeEntities or {}

function FaceposerExt.Log(level, fmt, ...)
  local threshold = FaceposerExt.ConVars.DebugLevel and FaceposerExt.ConVars.DebugLevel:GetInt() or 2
  if threshold < level then return end

  local side = SERVER and "SV" or "CL"
  local tag = (level == 1 and "ERR") or (level == 2 and "INF") or "VRB"
  local ok, msg = pcall(string.format, fmt, ...)
  if not ok then msg = tostring(fmt) end

  local color = Color(96, 165, 250)
  if level == 1 then
    color = Color(248, 113, 113)
  elseif level == 3 then
    color = Color(148, 163, 184)
  end

  MsgC(color, string.format("[Faceposer+][%s][%s] ", side, tag), Color(230, 237, 243), msg .. "\n")
end

function FaceposerExt.DrainNativeLogs()
  if not FaceposerExt.ModuleLoaded or not flexext or not flexext.drain_logs then return end
  local logs = flexext.drain_logs()
  if not istable(logs) then return end
  for _, line in ipairs(logs) do
    MsgC(Color(245, 158, 11), "[flexext] ", Color(230, 237, 243), tostring(line) .. "\n")
  end
end

-- Reads the Windows PE header in pure GLua to catch 64-bit vs 32-bit DLL mismatches.
function FaceposerExt.InspectDllPE(relPath)
  local f = file.Open(relPath, "rb", "MOD")
  if not f then return nil, "cannot_open" end

  local mz = f:Read(2)
  if mz ~= "MZ" then
    f:Close()
    return nil, "not_pe_mz"
  end

  f:Seek(0x3C)
  local peOffset = f:ReadULong()
  if not peOffset or peOffset <= 0 or peOffset > f:Size() - 6 then
    f:Close()
    return nil, "bad_pe_offset"
  end

  f:Seek(peOffset)
  local sig = f:Read(4)
  if sig ~= "PE\0\0" then
    f:Close()
    return nil, "bad_pe_sig"
  end

  local machine = f:ReadUShort()
  f:Close()

  if machine == 0x014C then
    return "x86", "pe32"
  elseif machine == 0x8664 then
    return "x64", "ok_pe64"
  else
    return string.format("0x%04X", machine or 0), "unknown_machine"
  end
end

function FaceposerExt.CheckDllFiles()
  local isWin = system.IsWindows()
  local arch = jit and jit.arch or "unknown"
  local suffix = (isWin and arch == "x86") and "win32" or (isWin and "win64" or arch)
  local expectedName = (SERVER and "gmsv_flexext_" or "gmcl_flexext_") .. suffix .. ".dll"
  local relPath = "lua/bin/" .. expectedName

  local inRootMod = file.Exists(relPath, "MOD")
  local inAddon = file.Exists("addons/Face Poser (Rust)/" .. relPath, "GAME")
  local allFlexDlls = file.Find("lua/bin/*flexext*", "GAME") or {}
  local isInstalled = util.IsBinaryModuleInstalled and util.IsBinaryModuleInstalled("flexext") or false

  FaceposerExt.Log(2, "DLL Check: expected=garrysmod/%s | exists_in_MOD=%s | util.IsBinaryModuleInstalled=%s",
    relPath, tostring(inRootMod), tostring(isInstalled))

  if #allFlexDlls > 0 then
    FaceposerExt.Log(2, "Found in lua/bin/: %s", table.concat(allFlexDlls, ", "))
  else
    FaceposerExt.Log(1, "No *flexext* files found in garrysmod/lua/bin/. Create that folder and place %s there.", expectedName)
  end

  if inAddon then
    FaceposerExt.Log(1, "WRONG LOCATION: Found %s inside addons/Face Poser (Rust)/lua/bin/. Move it to <GarrysMod>/garrysmod/lua/bin/!", expectedName)
  end

  local peArch, peStatus = nil, nil
  if inRootMod then
    peArch, peStatus = FaceposerExt.InspectDllPE(relPath)
    FaceposerExt.Log(2, "PE Header check for %s: arch=%s status=%s", expectedName, tostring(peArch), tostring(peStatus))

    if arch == "x64" and peArch == "x86" then
      FaceposerExt.Log(1, "ARCH MISMATCH: %s is a 32-bit (x86) DLL, NOT 64-bit! GMod's default branch is now 64-bit (win64).", expectedName)
      FaceposerExt.Log(1, "Rebuild with: cargo build --release --target x86_64-pc-windows-msvc")
    elseif arch == "x86" and peArch == "x64" then
      FaceposerExt.Log(1, "ARCH MISMATCH: %s is 64-bit (x86_64) but you launched the legacy 32-bit client. Switch to default 64-bit GMod or rebuild with i686-pc-windows-msvc.", expectedName)
    end
  end

  return {
    expectedName = expectedName,
    relPath = relPath,
    inRootMod = inRootMod,
    inAddon = inAddon,
    isInstalled = isInstalled,
    peArch = peArch,
    peStatus = peStatus,
    arch = arch,
  }
end

function FaceposerExt.TryLoadModule(forceRequire)
  local isWin = system.IsWindows()
  local arch = jit and jit.arch or "unknown"
  local suffix = (isWin and arch == "x86") and "win32" or (isWin and "win64" or arch)
  local expectedName = (SERVER and "gmsv_flexext_" or "gmcl_flexext_") .. suffix .. ".dll"

  FaceposerExt.Log(2, "Runtime check: Branch=%s | Version=%s | OS=%s | Arch=%s | Expected=%s",
    tostring(BRANCH), tostring(VERSIONSTR), isWin and "Windows" or "Non-Windows", arch, expectedName)

  if arch == "x86" then
    FaceposerExt.Log(1, "Detected legacy 32-bit GMod client (%s). Default GMod is now 64-bit (win64) and expects %s on 64-bit.", arch, expectedName)
  end

  local check = FaceposerExt.CheckDllFiles()

  -- Avoid GMod's misleading "Couldn't include file 'includes/modules/flexext.lua'" error
  -- when the binary module isn't placed correctly or has the wrong PE architecture.
  if not forceRequire then
    if not check.inRootMod then
      FaceposerExt.ModuleLoaded = false
      FaceposerExt.ModuleError = "missing_in_garrysmod_lua_bin"
      FaceposerExt.Log(1, "Skipping require(\"flexext\") because garrysmod/lua/bin/%s does not exist.", expectedName)
      if file.Exists("lua/bin/" .. (SERVER and "gmsv_flexext_win32.dll" or "gmcl_flexext_win32.dll"), "MOD") and arch == "x64" then
        FaceposerExt.Log(1, "FOUND _win32.dll instead! This GMod build is 64-bit (win64). Rename/rebuild as %s (x86_64-pc-windows-msvc).", expectedName)
      end
      return
    end
    if check.peStatus == "pe32" and check.arch == "x64" then
      FaceposerExt.ModuleLoaded = false
      FaceposerExt.ModuleError = "wrong_arch_x86_in_win64"
      FaceposerExt.Log(1, "Skipping require(\"flexext\") because the DLL is 32-bit (PE32). Compile with --target x86_64-pc-windows-msvc.")
      return
    end
    if check.peStatus == "ok_pe64" and check.arch == "x86" then
      FaceposerExt.ModuleLoaded = false
      FaceposerExt.ModuleError = "wrong_arch_x64_in_win32"
      FaceposerExt.Log(1, "Skipping require(\"flexext\") because the DLL is 64-bit (PE64) on a legacy 32-bit client.")
      return
    end
    if not check.isInstalled then
      FaceposerExt.ModuleLoaded = false
      FaceposerExt.ModuleError = "binary_module_not_recognized"
      FaceposerExt.Log(1, "File exists at garrysmod/lua/bin/%s, but util.IsBinaryModuleInstalled(\"flexext\") returned false.", expectedName)
      FaceposerExt.Log(2, "Common causes: (1) compiled as 32-bit instead of x86_64, (2) filename typo (e.g. .dll.dll), (3) missing VC++ runtime if built without +crt-static, or (4) antivirus/SmartScreen block.")
      return
    end
  end

  local ok, err = pcall(require, "flexext")
  if ok and istable(flexext) then
    FaceposerExt.ModuleLoaded = true
    FaceposerExt.ModuleError = nil
    local status = flexext.get_status and flexext.get_status() or {}
    if flexext.set_debug then
      flexext.set_debug(FaceposerExt.ConVars.DebugLevel:GetInt() >= 2)
    end
    local hstats = flexext.get_hook_stats and flexext.get_hook_stats() or {}
    FaceposerExt.HookActive = (status.hook_state == "hook_active" or status.hook_state == "hook_partial")
    FaceposerExt.ClientUpdated = status.client_updated == true
    FaceposerExt.AutoAdapted = status.auto_adapted == true
    FaceposerExt.DiffSummary = tostring(status.diff_summary or "")
    FaceposerExt.Log(2, "Loaded Rust module flexext v%s (arch=%s, max_flexes=%s, hook_state=%s)",
      tostring(status.version or "?"),
      tostring(status.arch or "?"),
      tostring(status.max_flexes or "?"),
      tostring(status.hook_state or "unknown"))
    FaceposerExt.DrainNativeLogs()
    local peChanged, peDiffs = FaceposerExt.CheckAndUpdateBaseline(status, hstats)
    if status.auto_adapted then
      FaceposerExt.Log(2, "GMod client.dll updated (%d value(s) shifted vs %s baseline): %s",
        tonumber(status.diff_count) or 0,
        tostring(status.expected_build or FaceposerExt.EXPECTED_BUILD),
        tostring(status.diff_summary or ""))
      FaceposerExt.Log(2, "Rust auto-update safeguard: re-bound & hooked the new addresses into Lua seamlessly!")
    elseif peChanged then
      if #peDiffs > 0 then
        FaceposerExt.Log(2, "GMod client.dll changed since last run: %s", table.concat(peDiffs, " | "))
      end
      if FaceposerExt.HookActive then
        FaceposerExt.Log(2, "Rust auto-update safeguard: all flex hooks matched & bound into Lua seamlessly!")
      else
        FaceposerExt.Log(1, "SAFEGUARD: client.dll changed and signatures missed (%s). Do NOT overwrite GMod with an old client.dll — falling back safely so slots 0..95 stay working.",
          tostring(status.hook_state))
      end
    elseif status.client_updated then
      FaceposerExt.Log(1, "SAFEGUARD: client.dll changed or signatures missed (%s). Do NOT overwrite GMod with an old client.dll — falling back safely so slots 0..95 stay working.",
        tostring(status.hook_state))
    elseif status.pe_size_of_image and status.pe_size_of_image > 0 then
      FaceposerExt.Log(2, "client.dll fingerprint: SizeOfImage=0x%X | TimeDateStamp=0x%X | CheckSum=0x%X | GMod=%s",
        tonumber(status.pe_size_of_image) or 0,
        tonumber(status.pe_timestamp) or 0,
        tonumber(status.pe_checksum) or 0,
        tostring(VERSIONSTR))
    end
    FaceposerExt.DrainNativeLogs()
  else
    FaceposerExt.ModuleLoaded = false
    FaceposerExt.ModuleError = tostring(err)
    FaceposerExt.Log(1, "require(\"flexext\") failed: %s", FaceposerExt.ModuleError)
    FaceposerExt.Log(2, "Note: GMod prints 'includes/modules/flexext.lua not found' whenever LoadLibrary rejects %s (wrong arch, missing dependency, or wrong folder).", expectedName)
  end
end

function FaceposerExt.SafeRemap(val, inMin, inMax, outMin, outMax)
  if inMax == inMin then return outMin end
  return outMin + ((val - inMin) / (inMax - inMin)) * (outMax - outMin)
end

FaceposerExt.BASELINE_FILE = "faceposer_rust_client_baseline.json"

function FaceposerExt.CheckAndUpdateBaseline(status, hstats)
  if not CLIENT or not istable(status) then return false, {} end
  local peTs = tonumber(status.pe_timestamp) or 0
  local peImg = tonumber(status.pe_size_of_image) or 0
  local peCsum = tonumber(status.pe_checksum) or 0
  if peImg == 0 and peTs == 0 then return false, {} end

  local gFlex = tonumber(hstats and hstats.g_flex_weight_rva) or 0
  local manipBuf = tonumber(hstats and hstats.manip_flex_buf_rva) or 0
  local diffs = {}
  local changed = false

  if file.Exists(FaceposerExt.BASELINE_FILE, "DATA") then
    local raw = file.Read(FaceposerExt.BASELINE_FILE, "DATA")
    local prev = raw and util.JSONToTable(raw)
    if istable(prev) then
      local function cmpHex(label, oldV, newV)
        oldV = tonumber(oldV) or 0
        if oldV > 0 and newV > 0 and oldV ~= newV then
          changed = true
          diffs[#diffs + 1] = string.format("%s: 0x%X -> 0x%X", label, oldV, newV)
        end
      end
      cmpHex("SizeOfImage", prev.pe_size_of_image, peImg)
      cmpHex("TimeDateStamp", prev.pe_timestamp, peTs)
      cmpHex("CheckSum", prev.pe_checksum, peCsum)
      cmpHex("g_flexWeight", prev.g_flex_weight_rva, gFlex)
      cmpHex("manip_flex_buf", prev.manip_flex_buf_rva, manipBuf)
    end
  end

  if (not file.Exists(FaceposerExt.BASELINE_FILE, "DATA")) or (changed and FaceposerExt.HookActive) then
    local payload = {
      gmod_version = tostring(VERSIONSTR),
      pe_timestamp = peTs,
      pe_size_of_image = peImg,
      pe_checksum = peCsum,
      g_flex_weight_rva = gFlex,
      manip_flex_buf_rva = manipBuf,
      hook_state = tostring(status.hook_state or ""),
      auto_adapted = status.auto_adapted == true,
      diff_summary = tostring(status.diff_summary or ""),
    }
    file.Write(FaceposerExt.BASELINE_FILE, util.TableToJSON(payload, true) or "{}")
  end

  return changed, diffs
end

-- Fresh ragdolls in GMod may not attach C_FlexManipulator or mark their flex/bone cache
-- dirty until a native 0..95 flex write occurs (or the user alt-tabs). Wake them cleanly
-- with a zero-net-change sub-visual bounce on a valid 0..95 slot + client bone cache invalidation.
function FaceposerExt.WakeEntityFlexes(ent)
  if not IsValid(ent) then return end
  local entIdx = ent:EntIndex()
  local flexNum = math.min(ent.GetFlexNum and ent:GetFlexNum() or 0, FaceposerExt.MAXSTUDIOFLEXCTRL)
  if flexNum <= 0 then return end

  local hasManip = ent.HasFlexManipulatior and ent:HasFlexManipulatior() or false
  local needsWake = (not hasManip) or (FaceposerExt.WokeEntities[entIdx] ~= ent)

  if needsWake then
    FaceposerExt.WokeEntities[entIdx] = ent

    if SERVER and ent.SetFlexScale and ent.GetFlexScale then
      ent:SetFlexScale(ent:GetFlexScale() or 1)
    end

    local wakeSlot = nil
    for k = 0, flexNum - 1 do
      local mn, mx = ent:GetFlexBounds(k)
      if mx ~= mn then
        wakeSlot = k
        break
      end
    end
    if wakeSlot ~= nil and ent.GetFlexWeight and ent.SetFlexWeight then
      local cur = math.Clamp(tonumber(ent:GetFlexWeight(wakeSlot)) or 0, 0, 1)
      local nudge = (cur > 0.5) and (cur - 0.001) or (cur + 0.001)
      ent:SetFlexWeight(wakeSlot, nudge)
      ent:SetFlexWeight(wakeSlot, cur)
    end

    FaceposerExt.Log(3, "Woke flex manipulator on %s (ent=%d, slot=%s, had_manip=%s)",
      tostring(ent:GetModel()), entIdx, tostring(wakeSlot or "none"), tostring(hasManip))
  end

  if CLIENT and ent.InvalidateBoneCache then
    ent:InvalidateBoneCache()
  end
end

function FaceposerExt.SetFlexWeight(ent, idx, rawValue)
  if not IsValid(ent) then return false, "invalid_entity" end
  local maxAllowed = FaceposerExt.ConVars.MaxFlexes:GetInt()
  if idx < 0 or idx >= maxAllowed then return false, "index_out_of_range" end

  local mn, mx = ent:GetFlexBounds(idx)
  if mx == mn then
    FaceposerExt.Log(3, "Guard: flex #%d (%s) has zero bounds (%.2f..%.2f) -> skipping NaN remap",
      idx, tostring(ent:GetFlexName(idx)), mn, mx)
    return false, "zero_bounds"
  end

  local clamped = math.Clamp(tonumber(rawValue) or 0, mn, mx)
  local norm = FaceposerExt.SafeRemap(clamped, mn, mx, 0, 1)

  -- Always mirror in shadow buffer so UI and diagnostics know the requested weight.
  local entIdx = ent:EntIndex()
  FaceposerExt.ShadowWeights[entIdx] = FaceposerExt.ShadowWeights[entIdx] or {}
  FaceposerExt.ShadowWeights[entIdx][idx] = clamped

  -- 1. Try native Rust extended buffer for ALL slots (and live hook injection for >= 96).
  local dllUsed = false
  local hookActive = FaceposerExt.HookActive == true
  if FaceposerExt.ModuleLoaded and flexext and flexext.set_weight then
    local ok = flexext.set_weight(entIdx, idx, norm)
    dllUsed = ok == true
  end

  -- 2. For slots >= 96, do NOT call stock ent:SetFlexWeight unless explicitly enabled or hooked.
  -- Calling SetFlexWeight out of bounds (>= 96) can twitch/alias other flex slots on CBaseFlex.
  if idx >= FaceposerExt.MAXSTUDIOFLEXCTRL then
    local allowUnsafe = FaceposerExt.ConVars.AllowNativeGt96 and FaceposerExt.ConVars.AllowNativeGt96:GetBool()
    if hookActive then
      if dllUsed then
        FaceposerExt.WakeEntityFlexes(ent)
      end
      return dllUsed, dllUsed and "hook_active" or "hook_error"
    end
    if not allowUnsafe then
      return false, "gt96_needs_hook"
    end

    ent:SetFlexWeight(idx, norm)
    local readback = ent:GetFlexWeight(idx) or 0
    local delta = math.abs(norm - readback)
    if delta <= 0.05 then
      return true, "native_gt96_unsafe"
    else
      return false, "engine_clamped"
    end
  end

  -- 3. Standard native path for slots 0..95.
  ent:SetFlexWeight(idx, norm)
  return true, "native_ok"
end

function FaceposerExt.GetFlexWeight(ent, idx)
  if not IsValid(ent) then return 0, "invalid" end
  local entIdx = ent:EntIndex()

  if idx >= FaceposerExt.MAXSTUDIOFLEXCTRL then
    if FaceposerExt.ModuleLoaded and flexext and flexext.get_weight then
      local w = flexext.get_weight(entIdx, idx)
      if isnumber(w) then return w, "dll_buffer" end
    end
    local native = ent:GetFlexWeight(idx)
    if isnumber(native) and native ~= 0 then
      return native, "native"
    end
    return 0, "engine_clamped"
  end

  return ent:GetFlexWeight(idx) or 0, "native"
end

function FaceposerExt.DumpModel(ent, probeGt96)
  if not IsValid(ent) then
    FaceposerExt.Log(1, "DumpModel failed: look at a valid entity with flexes first.")
    return
  end

  local flexNum = ent:GetFlexNum() or 0
  local hasManip = ent.HasFlexManipulatior and ent:HasFlexManipulatior() or false
  local dllLabel = FaceposerExt.ModuleLoaded and "LOADED" or "NOT LOADED (fallback)"
  local allowUnsafe = probeGt96 or (FaceposerExt.ConVars.AllowNativeGt96 and FaceposerExt.ConVars.AllowNativeGt96:GetBool())

  print(string.format("[Faceposer+] Model: %s | Entity: %s | Branch: %s (%s %s)",
    tostring(ent:GetModel()), tostring(ent:GetClass()), tostring(BRANCH), tostring(jit.arch), tostring(VERSIONSTR)))
  print(string.format("[Faceposer+] GetFlexNum() = %d | HasFlexManipulatior() = %s | flexext DLL = %s | probe_gt96 = %s",
    flexNum, tostring(hasManip), dllLabel, tostring(allowUnsafe)))

  if FaceposerExt.ModuleLoaded and flexext.scan_signatures then
    local scan = flexext.scan_signatures()
    FaceposerExt.DrainNativeLogs()
    if istable(scan) then
      print(string.format("[Faceposer+] Native scan: hook_state=%s | client_sig=%s | server_sig=%s",
        tostring(scan.hook_state), tostring(scan.client_sig), tostring(scan.server_sig)))
    end
  end

  local okCount, clampedCount, zeroBoundsCount, skippedGt96 = 0, 0, 0, 0
  for i = 0, flexNum - 1 do
    local name = ent:GetFlexName(i) or ("flex_" .. i)
    local ftype = ent:GetFlexType(i) or "unknown"
    local mn, mx = ent:GetFlexBounds(i)
    local prev = ent:GetFlexWeight(i) or 0
    local target = (mx > mn) and (mn + (mx - mn) * 0.5) or mn

    if mx == mn then
      zeroBoundsCount = zeroBoundsCount + 1
      print(string.format("[FLEX] %03d | name=%s | type=%s | bounds=%.2f..%.2f | test=%.2f -> readback=%.2f",
        i, name, ftype, mn, mx, target, prev))
    elseif i >= FaceposerExt.MAXSTUDIOFLEXCTRL and not allowUnsafe then
      skippedGt96 = skippedGt96 + 1
      print(string.format("[FLEX] %03d | name=%s | type=%s | bounds=%.2f..%.2f | skipped_gt96 (run 'flexext_dump_model probe' to test)",
        i, name, ftype, mn, mx))
    else
      local normTest = FaceposerExt.SafeRemap(target, mn, mx, 0, 1)
      ent:SetFlexWeight(i, normTest)
      local readback = ent:GetFlexWeight(i) or 0
      ent:SetFlexWeight(i, prev)

      local diff = math.abs(normTest - readback)
      if diff <= 0.05 then
        okCount = okCount + 1
      else
        clampedCount = clampedCount + 1
      end

      print(string.format("[FLEX] %03d | name=%s | type=%s | bounds=%.2f..%.2f | test=%.2f -> readback=%.2f",
        i, name, ftype, mn, mx, normTest, readback))
    end
  end

  print(string.format("[Faceposer+] Summary: total=%d | native_ok=%d | engine_clamped=%d | skipped_gt96=%d | zero_bounds=%d",
    flexNum, okCount, clampedCount, skippedGt96, zeroBoundsCount))
end

-- Register console commands on both Client and Server
concommand.Add("flexext_diag", function()
  FaceposerExt.TryLoadModule(false)
end)

concommand.Add("flexext_check_dll", function()
  FaceposerExt.CheckDllFiles()
end)

concommand.Add("flexext_force_require", function()
  FaceposerExt.TryLoadModule(true)
end)

concommand.Add("flexext_debug", function(_, _, args)
  local lvl = math.Clamp(tonumber(args[1]) or 2, 0, 3)
  RunConsoleCommand("faceposer_ext_debug", tostring(lvl))
  if FaceposerExt.ModuleLoaded and flexext.set_debug then
    flexext.set_debug(lvl >= 2)
  end
  FaceposerExt.Log(1, "Debug verbosity set to %d", lvl)
end)

concommand.Add("flexext_dump_model", function(ply, _, args)
  local targetPly = CLIENT and LocalPlayer() or ply
  if not IsValid(targetPly) then return end
  local tr = targetPly:GetEyeTrace()
  local probe = args[1] == "probe"
  FaceposerExt.DumpModel(tr.Entity, probe)
end)

-- Checks if writing ent:SetFlexWeight(idx >= 96, 1.0) overwrites/aliases any other flex slot.
concommand.Add("flexext_probe_alias", function(ply, _, args)
  local targetPly = CLIENT and LocalPlayer() or ply
  if not IsValid(targetPly) then return end
  local ent = targetPly:GetEyeTrace().Entity
  if not IsValid(ent) then
    FaceposerExt.Log(1, "probe_alias aborted: aim at a valid entity.")
    return
  end

  local count = ent:GetFlexNum() or 0
  if count <= FaceposerExt.MAXSTUDIOFLEXCTRL then
    FaceposerExt.Log(2, "probe_alias: model only has %d flexes (<= 96).", count)
    return
  end

  local target = tonumber(args[1]) or FaceposerExt.MAXSTUDIOFLEXCTRL
  if target < 0 or target >= count then
    FaceposerExt.Log(1, "probe_alias: index %d out of range (0..%d).", target, count - 1)
    return
  end

  local snap = {}
  for i = 0, count - 1 do
    snap[i] = ent:GetFlexWeight(i) or 0
  end

  ent:SetFlexWeight(target, 1.0)
  local readTarget = ent:GetFlexWeight(target) or 0
  local changed = {}
  for i = 0, count - 1 do
    if i ~= target then
      local after = ent:GetFlexWeight(i) or 0
      if math.abs(after - snap[i]) > 0.001 then
        changed[#changed + 1] = string.format("#%03d(%s): %.3f->%.3f", i, tostring(ent:GetFlexName(i)), snap[i], after)
      end
    end
  end

  for i = 0, count - 1 do
    ent:SetFlexWeight(i, snap[i])
  end

  FaceposerExt.Log(2, "probe_alias target=#%03d(%s) readback=%.3f | other_slots_changed=%d",
    target, tostring(ent:GetFlexName(target)), readTarget, #changed)
  if #changed > 0 then
    FaceposerExt.Log(1, "ALIASING/CORRUPTION DETECTED: %s", table.concat(changed, ", "))
  end
end)

concommand.Add("flexext_selftest", function(ply)
  local targetPly = CLIENT and LocalPlayer() or ply
  if not IsValid(targetPly) then return end
  local ent = targetPly:GetEyeTrace().Entity
  if not IsValid(ent) then
    FaceposerExt.Log(1, "Self-test aborted: aim at a ragdoll or prop with flexes.")
    return
  end

  local count = ent:GetFlexNum() or 0
  FaceposerExt.Log(2, "Running self-test across %d flex controllers on %s...", count, tostring(ent:GetModel()))

  local passNative, passHook, needsHook, clamped, zeroBounds = 0, 0, 0, 0, 0
  for i = 0, count - 1 do
    local mn, mx = ent:GetFlexBounds(i)
    if mx == mn then
      zeroBounds = zeroBounds + 1
    else
      local testVal = mn + (mx - mn) * 0.5
      local ok, route = FaceposerExt.SetFlexWeight(ent, i, testVal)
      if ok and (route == "native_ok" or route == "native_gt96_unsafe") then
        passNative = passNative + 1
      elseif ok and route == "hook_active" then
        passHook = passHook + 1
      elseif route == "gt96_needs_hook" then
        needsHook = needsHook + 1
      else
        clamped = clamped + 1
      end
      -- Restore to neutral after probing
      FaceposerExt.SetFlexWeight(ent, i, 0)
    end
  end

  FaceposerExt.DrainNativeLogs()
  FaceposerExt.Log(2, "Self-test done: total=%d | native_ok=%d | hook_active=%d | needs_hook=%d | clamped=%d | zero_bounds=%d",
    count, passNative, passHook, needsHook, clamped, zeroBounds)
end)

concommand.Add("flexext_set", function(ply, _, args)
  local targetPly = CLIENT and LocalPlayer() or ply
  if not IsValid(targetPly) then return end
  local idx = tonumber(args[1])
  local val = tonumber(args[2])
  if not idx or not val then
    print("Usage: flexext_set <flex_index> <weight>")
    return
  end
  local ent = targetPly:GetEyeTrace().Entity
  local ok, route = FaceposerExt.SetFlexWeight(ent, idx, val)
  FaceposerExt.Log(2, "flexext_set idx=%d val=%.3f -> ok=%s route=%s", idx, val, tostring(ok), tostring(route))
  FaceposerExt.DrainNativeLogs()
end)

concommand.Add("flexext_scan_anchors", function()
  if not FaceposerExt.ModuleLoaded or not flexext or not flexext.find_anchor_strings then
    FaceposerExt.Log(1, "Rebuild win64 DLL to use flexext_scan_anchors (or load gmcl_flexext_win64.dll).")
    return
  end
  local hits = flexext.find_anchor_strings()
  if not istable(hits) or #hits == 0 then
    FaceposerExt.Log(2, "No Source flex anchor strings found.")
    return
  end
  for _, line in ipairs(hits) do
    FaceposerExt.Log(2, "anchor: %s", tostring(line))
  end
end)

concommand.Add("flexext_hook_stats", function()
  if not FaceposerExt.ModuleLoaded or not flexext or not flexext.get_hook_stats then
    FaceposerExt.Log(1, "Hook stats require the updated gmcl_flexext_win64.dll.")
    return
  end
  local st = flexext.get_hook_stats()
  if not istable(st) then return end
  FaceposerExt.HookActive = (st.hook_state == "hook_active" or st.hook_state == "hook_partial")
  FaceposerExt.Log(2, "Hook state=%s | mode=%s | setup_vtables=%s hits=%s ret=%s | manip_patched=%s tramp=%s hits=%s",
    tostring(st.hook_state),
    tostring(st.hook_mode or "?"),
    tostring(st.setup_local_vtables), tostring(st.setup_local_hits), tostring(st.setup_last_ret),
    tostring(st.manip_patched), tostring(st.manip_trampoline_ok), tostring(st.manip_apply_hits))
  FaceposerExt.Log(2, "Manip diag: stage=%s n_weights=%s flex_scale=%.3f orig_nz=%s rules_nz=%s after_nz=%s l2g_bad=%s",
    tostring(st.manip_abort_stage), tostring(st.manip_last_n_weights),
    tonumber(st.manip_last_flex_scale) or 0,
    tostring(st.manip_last_orig_out_nz), tostring(st.manip_last_rules_out_nz),
    tostring(st.manip_last_after_out_nz), tostring(st.manip_last_l2g_bad))
  FaceposerExt.Log(2, "Injected writes=%s | last_ent=%s last_flex_count=%s last_injected=%s last_nonzero=#%s(%.3f)",
    tostring(st.injected_writes),
    tostring(st.last_ent_idx), tostring(st.last_flex_count), tostring(st.last_injected_count),
    tostring(st.last_nonzero_slot), tonumber(st.last_nonzero_val) or 0)
  FaceposerExt.Log(2, "client.dll=0x%X | SizeOfImage=0x%X TimeDateStamp=0x%X updated=%s | g_flexWeight=+0x%X | manip_flex_buf=+0x%X",
    tonumber(st.client_base) or 0,
    tonumber(st.pe_size_of_image) or 0,
    tonumber(st.pe_timestamp) or 0,
    tostring(st.client_updated),
    tonumber(st.g_flex_weight_rva) or 0,
    tonumber(st.manip_flex_buf_rva) or 0)
  FaceposerExt.DrainNativeLogs()
end)

concommand.Add("flexext_check_update", function()
  if not FaceposerExt.ModuleLoaded or not flexext or not flexext.get_status then
    FaceposerExt.Log(1, "Rust module not loaded. Run flexext_check_dll for placement details.")
    return
  end
  local st = flexext.get_status()
  local hst = flexext.get_hook_stats and flexext.get_hook_stats() or {}
  local hooksOk = (st.hook_state == "hook_active" or st.hook_state == "hook_partial" or st.hook_state == "server_relay_ready")
  FaceposerExt.Log(hooksOk and 2 or 1,
    "Update check: GMod=%s (expected %s) | hook_state=%s | client_updated=%s | auto_adapted=%s | diffs=%d | SizeOfImage=0x%X | TimeDateStamp=0x%X | CheckSum=0x%X",
    tostring(VERSIONSTR), tostring(st.expected_build or "?"),
    tostring(st.hook_state), tostring(st.client_updated),
    tostring(st.auto_adapted), tonumber(st.diff_count) or 0,
    tonumber(st.pe_size_of_image) or 0,
    tonumber(st.pe_timestamp) or 0,
    tonumber(st.pe_checksum) or 0)
  if st.diff_summary and st.diff_summary ~= "" then
    FaceposerExt.Log(2, "Changed values: %s", tostring(st.diff_summary))
  end
  if st.auto_adapted then
    FaceposerExt.Log(2, "Rust auto-update safeguard: re-bound & hooked the new addresses into Lua seamlessly!")
  elseif st.client_updated and not hooksOk then
    FaceposerExt.Log(1, "Do NOT copy an old client.dll over an updated GMod. Wait for an updated flexext DLL or run flexext_scan_anchors to inspect the new build.")
  elseif hooksOk and (tonumber(hst.g_flex_weight_rva) or 0) > 0 then
    FaceposerExt.Log(2, "Active RVAs: g_flexWeight=+0x%X | manip_flex_buf=+0x%X",
      tonumber(hst.g_flex_weight_rva) or 0, tonumber(hst.manip_flex_buf_rva) or 0)
  end
  FaceposerExt.DrainNativeLogs()
end)

concommand.Add("flexext_hook_mode", function(_, _, args)
  if not FaceposerExt.ModuleLoaded or not flexext or not flexext.set_hook_mode then
    FaceposerExt.Log(1, "flexext_hook_mode requires gmcl_flexext_win64.dll v1.3.1+.")
    return
  end
  local mode = args[1]
  if not mode or mode == "" then
    local st = flexext.get_hook_stats and flexext.get_hook_stats() or {}
    FaceposerExt.Log(2, "Current hook mode: %s (usage: flexext_hook_mode <hybrid|replace|setup_only|passthrough>)",
      tostring(st.hook_mode or "?"))
    return
  end
  local ok, applied = flexext.set_hook_mode(mode)
  FaceposerExt.Log(ok and 2 or 1, "flexext_hook_mode -> %s (ok=%s)", tostring(applied), tostring(ok))
  FaceposerExt.DrainNativeLogs()
end)

hook.Add("Initialize", "FaceposerExt_AutoLoad", function()
  FaceposerExt.TryLoadModule()
end)

hook.Add("EntityRemoved", "FaceposerExt_CleanupEntity", function(ent)
  if not IsValid(ent) then return end
  local entIdx = ent:EntIndex()
  FaceposerExt.WokeEntities[entIdx] = nil
  FaceposerExt.ShadowWeights[entIdx] = nil
end)

if GAMEMODE then
  FaceposerExt.TryLoadModule()
end
