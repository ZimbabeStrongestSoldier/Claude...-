-- Minimal Verfall: Auto-Pin Buffs + NoGrab/NoBite + Nape Extender  (stability + lag fix)
--
-- Hotkeys (unchanged):  F1/F2/F3 = buff tiers   F4 = NoGrab   F5 = Nape Extender   F6 = everything on/off
--                       HOLD F7 (0.6 s) = Gas Bar on/off (on from load). Hold Shift and drag it with the mouse to move it.
--
-- WHAT WAS CRASHING IT
--   Matcha is an EXTERNAL VM: an instance it hands you is just a memory address, it does not keep
--   the object alive. Once a titan despawns, any stored part reference points at freed memory, and
--   reading anything through it (even .Parent) is a raw read of that memory. That cannot be caught
--   by pcall and takes the whole VM down. The previous revision's "liveness check" did exactly that:
--   alive(part) read .Parent through stored references of despawned titans every 0.5s
--   (pruneHitboxes, on from load because NoGrab/NoBite default on) and 25x/sec with the nape
--   extender on (pruneTracker). Titans spawn and die in waves, so it was only a matter of time.
--
--   Fix: NOTHING here stores an instance any more. The stores hold address strings and plain
--   values only. Every pass re-lists World.Titans with GetChildren (which only ever returns live
--   children) and matches by address; anything that did not turn up is forgotten without ever
--   being touched. Restores go through those fresh references too.
--
-- WHAT WAS LAGGING IT
--   * Nape extender ran a 25Hz pass even while you were NOT swinging, reading every tracked nape
--     twice per pass. Now idle costs nothing: one shrink pass when the swing ends, then nothing.
--   * Every swing pass looked up and read the position of EVERY titan on the map (25x/sec while
--     M1 is held). Now a sweep picks the titans within reach + 150 studs, at the start of each
--     swing and every 0.5s during it, and the 25Hz pass only touches those.
--   * IsA() returns true for EVERYTHING on Matcha, so "disable welds" wrote Enabled on every child
--     of the nape. Now matched by ClassName.
--   * Removed the "Running" toast that fired every 10s forever.
--   * Your character is re-read when needed instead of cached, so dying/respawning can't leave a
--     stale reference either.
--
-- Uses _G.VERFALL_MINI (was _G.VERFALL, which the full Verfall script also uses - loading one
-- unloaded the other). An old copy of this script is still detected and unloaded. For a fully
-- clean start after the crashy version, rejoin before running this.
--
-- Settings: the Verfall Settings app writes VF/config.json in Matcha's workspace. It is read at load and
-- checked once a second, so a save applies without re-injecting. No file, or an unreadable one, means
-- the defaults in this script / your last good settings. Every value is range-checked.
-- The keys above are the defaults. Hotkeys only work while Roblox is the active window.

-- ============================================================
-- TIERS  -  defaults; the settings app overrides them
-- ============================================================
--   HookRange           hook reach in studs
--   OdmHookVeloGain     speed gained while hooked
--   OdmPassiveVeloGain  speed gained while not hooked
--   GasConservation     gas saving
--   OdmVeloCap = nil  ->  hand the cap back to the game (write captured
--                         original once, then leave it alone)
--   OdmVeloCap = <n>  ->  pin cap to n (overrides game every cycle)
-- startup = pinned from the moment the script loads, until you pick a tier (NOT the same as t1).
local TIERS = {
    startup = { name = "Startup",  HookRange = 150, OdmHookVeloGain = 3, OdmPassiveVeloGain = 3, GasConservation = 0.6, OdmVeloCap = nil },
    t1      = { name = "Subtle",   HookRange = 150, OdmHookVeloGain = 4, OdmPassiveVeloGain = 3, GasConservation = 0.5, OdmVeloCap = nil },
    t2      = { name = "Balanced", HookRange = 200, OdmHookVeloGain = 4, OdmPassiveVeloGain = 3, GasConservation = 0.7, OdmVeloCap = nil },
    t3      = { name = "Sweaty",   HookRange = 200, OdmHookVeloGain = 5, OdmPassiveVeloGain = 3, GasConservation = 1,   OdmVeloCap = 1   },
}

if _G.VERFALL and _G.VERFALL.session and _G.VERFALL.unload then pcall(_G.VERFALL.unload) end
if _G.VERFALL_MINI and _G.VERFALL_MINI.unload then pcall(_G.VERFALL_MINI.unload) end

local Players = game:GetService("Players")
local Workspace = game:GetService("Workspace")
local RunService = game:GetService("RunService")
local LocalPlayer = Players.LocalPlayer

-- Unique identity for THIS injection. Old threads compare against their own copy,
-- so they exit even if a new script has already re-populated _G.VERFALL_MINI.
local SESSION = {}
local function running() return _G.VERFALL_MINI ~= nil and _G.VERFALL_MINI.session == SESSION end

-- ============================================================
-- HELPERS
-- ============================================================

local function toast(msg)
    pcall(function() notify(msg, "Verfall", 2) end)
end

local function addrOf(inst)
    local ok, a = pcall(function() return inst.Address end)
    if not ok or not a then return "" end
    return tostring(a)
end

-- World.Titans lives for the whole server, so this one folder reference is safe to keep; it is
-- re-resolved every few seconds anyway. Titans INSIDE it are never kept between passes.
local titansFolder, titansFolderAt = nil, -1
local function getTitans()
    local now = os.clock()
    if titansFolder == nil or now - titansFolderAt > 3 then
        titansFolderAt = now
        titansFolder = nil
        pcall(function()
            local world = Workspace:FindFirstChild("World")
            titansFolder = world and world:FindFirstChild("Titans") or nil
        end)
    end
    return titansFolder
end

local function liveTitans()
    local folder = getTitans()
    if not folder then return {} end
    local ok, kids = pcall(function() return folder:GetChildren() end)
    return (ok and kids) or {}
end

local function getTitanPos(titan)
    local ok, pos = pcall(function()
        local hrp = titan:FindFirstChild("HumanoidRootPart")
        return hrp and hrp.Position or nil
    end)
    return ok and pos or nil
end

local function napeOf(titan)
    local ok, nape = pcall(function()
        local dp = titan:FindFirstChild("DamagePoints")
        return dp and dp:FindFirstChild("Nape") or nil
    end)
    return ok and nape or nil
end

local function myPosition()
    local ok, pos = pcall(function()
        local char = LocalPlayer.Character
        local hrp = char and (char:FindFirstChild("HumanoidRootPart") or char.PrimaryPart)
        return hrp and hrp.Position or nil
    end)
    return ok and pos or nil
end

local JOINT_CLASSES = { WeldConstraint = true, Weld = true, Motor6D = true }
local function setJoints(p, enabled)
    pcall(function()
        for _, j in ipairs(p:GetChildren()) do
            if JOINT_CLASSES[j.ClassName] then
                pcall(function() j.Enabled = enabled end)
            end
        end
    end)
end

-- Buffer state: your target values
-- target ~= nil  ->  pin this value every cycle
-- target == nil  ->  hand the attribute back to the game (write original once)
local BuffsState = {
    HookRange          = { target = TIERS.startup.HookRange },
    GasConservation    = { target = TIERS.startup.GasConservation },
    OdmHookVeloGain    = { target = TIERS.startup.OdmHookVeloGain },
    OdmPassiveVeloGain = { target = TIERS.startup.OdmPassiveVeloGain },
    OdmVeloCap         = { target = TIERS.startup.OdmVeloCap },
}

local Pins = {
    AntiTitan = nil,
    AutoPin = nil,
    NapeFollow = nil,
}

local Features = {
    NoGrab = true,
    NoBite = true,
    AutoPin = true,
    NapeFollow = false,  -- toggle with F5
    ExtendNape = true,
}

local AutoPinEvery = 5
local NapeFollowRange = 60  -- change this to adjust range (30-900)
local MAX_NAPES = 8         -- napes extended per pass, closest first
local SWEEP_MARGIN = 150    -- studs past NapeFollowRange a titan may be and still be checked per pass
local MAX_TRACKED = 128     -- backstop against runaway growth

-- ============================================================
-- NAPE EXTENDER
-- ============================================================

-- TrackedTitans[titanAddr] = napeAddr     titans whose nape we have changed
-- NapeOriginals[napeAddr]  = { size, transparency, massless, state, sized }
-- Address strings and plain values only - no instance is ever stored (see header).
local TrackedTitans = {}
local NapeOriginals = {}
local Candidates = {}       -- [titanAddr] = true: within reach + margin at the last sweep

local function forgetTitan(tk)
    local nk = TrackedTitans[tk]
    if nk then NapeOriginals[nk] = nil end
    TrackedTitans[tk] = nil
end

-- Re-picks which titans are close enough to bother with, and forgets despawned ones by address.
local function sweepCandidates(myPos)
    local fresh, live = {}, {}
    local reach = NapeFollowRange + SWEEP_MARGIN
    local n = 0
    for _, t in ipairs(liveTitans()) do
        local tk = addrOf(t)
        if tk ~= "" then
            live[tk] = true
            local p = getTitanPos(t)
            if p and (myPos - p).Magnitude <= reach then fresh[tk] = true end
        end
    end
    Candidates = fresh
    for tk in pairs(TrackedTitans) do
        if live[tk] then n = n + 1 else forgetTitan(tk) end
    end
    if n > MAX_TRACKED then TrackedTitans, NapeOriginals = {}, {} end
end

local function setBig(p, nk, size, target)
    local s = NapeOriginals[nk]
    if not s then
        local ok, snap = pcall(function()
            return { size = p.Size, transparency = p.Transparency, massless = p.Massless }
        end)
        s = (ok and snap) or {}
        NapeOriginals[nk] = s
    end
    if s.state ~= "big" then
        s.state = "big"
        s.sized = nil
        pcall(function() p.Anchored = true end)
        pcall(function() p.CanCollide = false end)
        pcall(function() p.CanQuery = true end)
        pcall(function() p.CanTouch = true end)
        pcall(function() p.Massless = true end)
        pcall(function() p.Transparency = 1 end)
        pcall(function() p.LocalTransparencyModifier = 1 end)
        setJoints(p, false)
    end
    if s.sized ~= size then
        s.sized = size
        pcall(function() p.Size = Vector3.new(size, size, size) end)
    end
    pcall(function() p.CFrame = CFrame.new(target) end)
end

local function setTiny(p, s)
    if not s then return end
    if s.state ~= "tiny" then
        s.state = "tiny"
        pcall(function() p.CanTouch = false end)
    end
    if s.sized ~= 0.5 then
        s.sized = 0.5
        pcall(function() p.Size = Vector3.new(0.5, 0.5, 0.5) end)
    end
end

local function restoreOneNape(p, snap)
    -- unanchor first, and give every write its own pcall so one failure
    -- cannot leave the nape anchored / detached for the rest of the round
    pcall(function() p.Anchored = false end)
    pcall(function() p.CanCollide = false end)
    pcall(function() p.CanTouch = true end)
    pcall(function() p.CanQuery = true end)
    pcall(function() p.LocalTransparencyModifier = 0 end)
    if snap then
        if snap.size then pcall(function() p.Size = snap.size end) end
        if snap.transparency then pcall(function() p.Transparency = snap.transparency end) end
        if snap.massless ~= nil then pcall(function() p.Massless = snap.massless end) end
    end
    setJoints(p, true)
end

-- Runs fn(nape, snapshot, titanAddr) for every tracked titan still alive, via FRESH references.
-- Tracked titans that did not turn up are forgotten untouched.
local function forEachTrackedNape(fn)
    if next(TrackedTitans) == nil then return end
    local live = {}
    for _, t in ipairs(liveTitans()) do
        local tk = addrOf(t)
        local nk = TrackedTitans[tk]
        if nk then
            live[tk] = true
            local nape = napeOf(t)
            if nape and addrOf(nape) == nk then fn(nape, NapeOriginals[nk], tk) end
        end
    end
    for tk in pairs(TrackedTitans) do
        if not live[tk] then forgetTitan(tk) end
    end
end

local function shrinkTracked()
    forEachTrackedNape(function(nape, snap) setTiny(nape, snap) end)
end

local function swingPass(myPos)
    local range = NapeFollowRange
    local size = math.max(20, range / 2)
    local clamp = math.max(15, range * 0.45)

    -- Freeze the sort keys BEFORE sorting. Reading live positions inside the
    -- comparator lets a titan move or despawn mid-sort, which breaks the
    -- ordering contract and takes the client with it.
    local scored = {}
    for _, t in ipairs(liveTitans()) do
        local tk = addrOf(t)
        if Candidates[tk] then
            local p = getTitanPos(t)
            if p then
                local d = (myPos - p).Magnitude
                if d <= range then
                    scored[#scored + 1] = { titan = t, tk = tk, pos = p, d = d }
                end
            end
        end
    end
    table.sort(scored, function(a, b) return a.d < b.d end)

    local hit = 0
    for i = 1, #scored do
        local e = scored[i]
        local nape = napeOf(e.titan)
        local nk = nape and addrOf(nape) or ""
        if nk ~= "" then
            -- a titan whose address now belongs to a different nape must not reuse the old snapshot
            local prev = TrackedTitans[e.tk]
            if prev and prev ~= nk then NapeOriginals[prev] = nil end
            TrackedTitans[e.tk] = nk

            local delta = myPos - e.pos
            if delta.Magnitude > clamp then delta = delta.Unit * clamp end
            if Features.ExtendNape then
                setBig(nape, nk, size, e.pos + delta)
            else
                setTiny(nape, NapeOriginals[nk])
            end
            hit = hit + 1
            if hit >= MAX_NAPES then break end
        end
    end
end

local function restoreNapeFollow()
    if Pins.NapeFollow then
        pcall(function() Pins.NapeFollow:Disconnect() end)
        Pins.NapeFollow = nil
    end
    forEachTrackedNape(function(nape, snap) pcall(restoreOneNape, nape, snap) end)
    TrackedTitans, NapeOriginals, Candidates = {}, {}, {}
end

local function applyNapeFollow()
    restoreNapeFollow()
    local swingUntil = 0
    local passAccum, sweepAccum = 0, 99
    local swingAccum, swingAttr = 0, false
    local wasTouchable = false

    local function tick(dt)
        -- IsSwinging at 20Hz; M1 is free to read (executor-local) so it stays per-frame and
        -- gives the swing its head start.
        swingAccum = swingAccum + dt
        if swingAccum >= 0.05 then
            swingAccum = 0
            swingAttr = false
            pcall(function()
                local char = LocalPlayer.Character
                if char and char:GetAttribute("IsSwinging") then swingAttr = true end
            end)
        end
        local active = swingAttr
        if not active then
            local ok, down = pcall(ismouse1pressed)
            active = ok and down or false
        end
        if active then swingUntil = os.clock() + 0.4 end
        local touchable = os.clock() < swingUntil

        local rising = touchable and not wasTouchable
        local falling = wasTouchable and not touchable
        wasTouchable = touchable

        -- swing just ended: shrink what we extended, once, then idle costs nothing
        if falling then
            passAccum = 0
            shrinkTracked()
            return
        end
        if not touchable then return end

        passAccum = passAccum + dt
        sweepAccum = sweepAccum + dt
        if not rising and passAccum < 0.04 then return end
        passAccum = 0

        local myPos = myPosition()
        if not myPos then return end
        if rising or sweepAccum >= 0.5 then
            sweepAccum = 0
            sweepCandidates(myPos)
        end
        swingPass(myPos)
    end

    Pins.NapeFollow = RunService.Heartbeat:Connect(function(dt)
        if not Features.NapeFollow then return end
        pcall(tick, dt or 0.016)
    end)
end

-- ============================================================
-- TITAN ANTI-HITBOX (NoGrab + NoBite only)
-- ============================================================

local TITAN_TINY = Vector3.new(0.01, 0.01, 0.01)

-- HitboxOriginals[partAddr] = { size = <original Vector3 or nil>, name = <lowercase name> }
local HitboxOriginals = {}

local function shouldDisableHitbox(lname)
    if (lname == "leftgrab" or lname == "rightgrab") and Features.NoGrab then return true end
    if lname == "bite" and Features.NoBite then return true end
    return false
end

-- One pass over every LIVE titan: shrinks the hitboxes whose toggle is on, puts back the ones whose
-- toggle went off, and forgets (without touching) any part whose titan has gone. This one function
-- covers apply, toggle-off restore and pruning, so nothing ever reaches through a stored reference.
local function syncTitans()
    local seen = {}
    for _, titan in ipairs(liveTitans()) do
        local ok, parts = pcall(function()
            local hb = titan:FindFirstChild("Hitboxes")
            return hb and hb:GetChildren() or nil
        end)
        if ok and parts then
            for _, part in ipairs(parts) do
                local okN, name = pcall(function() return part.Name end)
                local lname = okN and string.lower(name or "") or ""
                if lname == "leftgrab" or lname == "rightgrab" or lname == "bite" then
                    local k = addrOf(part)
                    if k ~= "" then
                        seen[k] = true
                        local entry = HitboxOriginals[k]
                        if entry and entry.name ~= lname then   -- recycled address
                            HitboxOriginals[k] = nil
                            entry = nil
                        end
                        if shouldDisableHitbox(lname) then
                            if not entry then
                                local okS, sz = pcall(function() return part.Size end)
                                -- already tiny (left over from a crashed run) -> nothing real to restore
                                if okS and sz and sz.X <= 0.02 then sz = nil end
                                HitboxOriginals[k] = { size = (okS and sz) or nil, name = lname }
                            end
                            pcall(function() part.Size = TITAN_TINY end)
                        elseif entry then
                            if entry.size then pcall(function() part.Size = entry.size end) end
                            HitboxOriginals[k] = nil
                        end
                    end
                end
            end
        end
    end
    for k in pairs(HitboxOriginals) do
        if not seen[k] then HitboxOriginals[k] = nil end
    end
end

-- What the titans' grab hitboxes REALLY look like right now (reads only).
-- Returns: titans that have grab hitboxes, how many have ALL of them shrunk, how many have ANY shrunk,
-- and the set of part addresses looked at. `only` (such a set) limits it to those parts, so a titan
-- that spawned since can't skew a later check. Addresses only - no instance is kept (see header).
local function grabState(only)
    local total, all, any, keys = 0, 0, 0, {}
    for _, titan in ipairs(liveTitans()) do
        local parts, small, found = 0, 0, {}
        local ok = pcall(function()
            local hb = titan:FindFirstChild("Hitboxes")
            if not hb then return end
            for _, part in ipairs(hb:GetChildren()) do
                local lname = string.lower(part.Name)
                if lname == "leftgrab" or lname == "rightgrab" then
                    local k = addrOf(part)
                    if k ~= "" and (only == nil or only[k]) then
                        local isSmall = part.Size.X <= 0.02
                        parts = parts + 1
                        found[k] = true
                        if isSmall then small = small + 1 end
                    end
                end
            end
        end)
        if ok and parts > 0 then
            total = total + 1
            if small == parts then all = all + 1 end
            if small > 0 then any = any + 1 end
            for k in pairs(found) do keys[k] = true end
        end
    end
    return total, all, any, keys
end

local function startTitanRefresh()
    if Pins.AntiTitan then return end
    local accum = 0
    Pins.AntiTitan = RunService.Heartbeat:Connect(function(dt)
        if not (Features.NoGrab or Features.NoBite) then return end
        accum = accum + (dt or 0.016)
        if accum < 0.5 then return end
        accum = 0
        pcall(syncTitans)
    end)
end

local function stopTitanRefresh()
    if Pins.AntiTitan then
        pcall(function() Pins.AntiTitan:Disconnect() end)
        Pins.AntiTitan = nil
    end
end

-- ============================================================
-- AUTO PIN BUFFS
-- ============================================================

-- Game values captured ONCE, immediately before our first write.
-- nil entry  ->  the attribute did not exist at that point.
local OriginalBuffs = nil

-- Per-key pin state:
--   LastWritten[key] = <value>   -> currently pinning that value every cycle
--   LastWritten[key] = RELEASED  -> attribute handed back to the game; do not
--                                   write it again (except unload skips it too)
--   LastWritten[key] = nil       -> never acted on yet
local RELEASED = {}
local LastWritten = {}

local function captureOriginalBuffs()
    if OriginalBuffs then return end
    local ci = LocalPlayer:FindFirstChild("ClientInformation")
    if not ci then return end
    local snap = {}
    for key in pairs(BuffsState) do
        local ok, v = pcall(function() return ci:GetAttribute(key) end)
        snap[key] = ok and v or nil
    end
    OriginalBuffs = snap
end

local function pinAllBuffsOnce()
    local ci = LocalPlayer:FindFirstChild("ClientInformation")
    if not ci then return 0 end
    captureOriginalBuffs()   -- snapshot game values before our first write

    local n = 0
    for key, b in pairs(BuffsState) do
        local v = b.target
        if v == nil then
            -- Released tier: write the captured game value exactly once on the
            -- transition out of a pinned tier (undoing the Sweaty pin), then
            -- never touch the attribute again. If the game raises the cap
            -- afterwards, we don't fight it.
            if LastWritten[key] ~= RELEASED then
                local orig = OriginalBuffs and OriginalBuffs[key] or nil
                if pcall(function() ci:SetAttribute(key, orig) end) then
                    n = n + 1
                end
                LastWritten[key] = RELEASED
            end
        else
            -- Pinned tier: write every cycle, same as before, so the game
            -- can't silently reset the value between cycles.
            if pcall(function() ci:SetAttribute(key, v) end) then
                n = n + 1
            end
            LastWritten[key] = v
        end
    end
    return n
end

local function restoreOriginalBuffs()
    if not OriginalBuffs then return end
    local ci = LocalPlayer:FindFirstChild("ClientInformation")
    if not ci then return end
    for key, v in pairs(OriginalBuffs) do
        -- Skip attributes we've handed back to the game — writing the original
        -- on unload would fight whatever the game decided to do with them.
        if LastWritten[key] ~= RELEASED then
            pcall(function() ci:SetAttribute(key, v) end)
        end
    end
end

local function restoreAutoPin()
    if Pins.AutoPin then
        pcall(function() Pins.AutoPin:Disconnect() end)
        Pins.AutoPin = nil
    end
end

local function applyAutoPin()
    restoreAutoPin()
    local accum = 0
    pcall(pinAllBuffsOnce)
    Pins.AutoPin = RunService.Heartbeat:Connect(function(dt)
        if not Features.AutoPin then return end
        accum = accum + (dt or 0.016)
        if accum < (AutoPinEvery or 5) then return end
        accum = 0
        pcall(pinAllBuffsOnce)
    end)
end

-- ============================================================
-- GAS BAR (F7)
-- ============================================================
-- Your gear's gas, bottom centre of the screen: "Gas  87 / 100" over a bar that goes green -> amber -> red.
-- Current gas = the "Gas" attribute on your character (Workspace.World.Characters.<you>): the game sends
-- every change to the server ("UpdateMetadata") and the server mirrors it there.
-- Max gas = OdmClass: MaxGas = <gear's MaxGas> + a bonus from the server. The per-gear MaxGas values
-- below were read live (2026-11-30): the gear modules aren't kept in the game tree, so they are written
-- here. The bonus is taken as ClientInformation.MaxGasAdditive (0 when read). If gas ever reads above the
-- max, the max follows it, so the bar never overflows.
-- Read-only, 10 times a second; the gear and the bonus are re-checked every 2 s. Nothing is stored but
-- strings and numbers (see header), and the bar hides with no character or no gear equipped.
local GEAR_MAX_GAS = {
    ["Prototype Gear"] = 75, ["Prototype Mark 2 Gear"] = 85,
    ["Generation 0 Gear"] = 100, ["Generation 1 Gear"] = 100, ["Generation 2 Gear"] = 100,
    ["Generation 3 Gear"] = 100, ["Generation 4 Gear"] = 100, ["Sickle Gear"] = 100,
    ["APG Generation 0"] = 100, ["APG Generation 1"] = 100,
}
local GasBar = { on = true, gear = nil, bonus = 0, checkAt = -1, els = nil,
    px = nil, py = nil,                  -- your position (top-left of the bar); nil = default spot
    drag = nil, wasDown = false }        -- drag = { ox, oy } while Shift-dragging
local GB_W, GB_H = 260, 14
local GB_AMBER, GB_RED = 50, 20          -- percent: at or below these the bar turns amber / red
local GB_FILE = "VerfallMini_GasBar.txt"  -- "x,y", written when a drag ends, read at load
local gbMouse = LocalPlayer:GetMouse()

pcall(function()
    if type(isfile) == "function" and isfile(GB_FILE) then
        local x, y = string.match(readfile(GB_FILE), "^%s*(-?[%d%.]+)%s*,%s*(-?[%d%.]+)")
        GasBar.px, GasBar.py = tonumber(x), tonumber(y)
    end
end)

-- Hold Shift (either one) and drag the bar or its text with the left mouse button. Free the cursor
-- first if the game has it locked. Saved to GB_FILE when you let go, so it stays put next time.
local function gbShift()
    for _, vk in ipairs({ 0x10, 0xA0, 0xA1 }) do
        local ok, d = pcall(iskeypressed, vk)
        if ok and d then return true end
    end
    return false
end

local function gbDrag(x, y, vw, vh)
    local okD, down = pcall(ismouse1pressed)
    down = okD and down or false
    local mx, my = gbMouse.X, gbMouse.Y
    if GasBar.drag then
        if down then
            GasBar.px = math.clamp(mx - GasBar.drag.ox, 0, math.max(0, vw - GB_W))
            GasBar.py = math.clamp(my - GasBar.drag.oy, 20, math.max(20, vh - GB_H))
        else
            GasBar.drag = nil
            pcall(function()
                if type(writefile) == "function" then
                    writefile(GB_FILE, string.format("%d,%d", GasBar.px or x, GasBar.py or y))
                end
            end)
        end
    elseif down and not GasBar.wasDown and gbShift()
        and mx >= x and mx <= x + GB_W and my >= y - 20 and my <= y + GB_H then
        -- only a press that STARTS on the bar picks it up (not a held click dragged onto it)
        GasBar.drag = { ox = mx - x, oy = my - y }
    end
    GasBar.wasDown = down
end

local function gbMake()
    if GasBar.els then return GasBar.els end
    local e = {}
    pcall(function()
        e.bg = Drawing.new("Square")
        e.bg.Filled, e.bg.Color, e.bg.Transparency, e.bg.ZIndex = true, Color3.fromRGB(15, 15, 18), 0.75, 50
        e.fill = Drawing.new("Square")
        e.fill.Filled, e.fill.Transparency, e.fill.ZIndex = true, 0.95, 51
        e.edge = Drawing.new("Square")
        e.edge.Filled, e.edge.Thickness, e.edge.Color, e.edge.Transparency, e.edge.ZIndex =
            false, 1, Color3.fromRGB(0, 0, 0), 1, 52
        e.text = Drawing.new("Text")
        e.text.Size, e.text.Center, e.text.Outline, e.text.Color, e.text.ZIndex =
            15, true, true, Color3.fromRGB(240, 240, 240), 53
    end)
    GasBar.els = e
    return e
end

local function gbHide()
    if not GasBar.els then return end
    for _, d in pairs(GasBar.els) do pcall(function() d.Visible = false end) end
end

local function gbDestroy()
    if not GasBar.els then return end
    for _, d in pairs(GasBar.els) do pcall(function() d:Remove() end) end
    GasBar.els = nil
end

-- the equipped gear's name (a string), found among the character's children
local function gbGear(char)
    if GasBar.gear and char:FindFirstChild(GasBar.gear) then return GasBar.gear end
    for name in pairs(GEAR_MAX_GAS) do
        if char:FindFirstChild(name) then return name end
    end
    return nil
end

local function gbTick()
    local char = LocalPlayer.Character
    if not char then gbHide(); return end
    local now = os.clock()
    if now - GasBar.checkAt >= 2 then
        GasBar.checkAt = now
        GasBar.gear = gbGear(char)
        local b = 0
        pcall(function()
            local ci = LocalPlayer:FindFirstChild("ClientInformation")
            b = ci and tonumber(ci:GetAttribute("MaxGasAdditive")) or 0
        end)
        GasBar.bonus = b or 0
    end
    local gas = tonumber(char:GetAttribute("Gas"))
    if not (GasBar.gear and gas) then gbHide(); return end
    local max = (GEAR_MAX_GAS[GasBar.gear] or 100) + (GasBar.bonus or 0)
    if gas > max then max = gas end
    if max <= 0 then gbHide(); return end
    local frac = math.clamp(gas / max, 0, 1)

    local vw, vh = 1920, 1080
    pcall(function() local vp = Workspace.CurrentCamera.ViewportSize; vw, vh = vp.X, vp.Y end)
    -- default spot: bottom centre, 200 px up (clear of the game's velocity readout)
    local x = GasBar.px or math.floor(vw / 2 - GB_W / 2)
    local y = GasBar.py or math.floor(vh - 200)
    pcall(gbDrag, x, y, vw, vh)
    x, y = math.floor(GasBar.px or x), math.floor(GasBar.py or y)
    local col = frac * 100 <= GB_RED and Color3.fromRGB(235, 70, 60)
        or frac * 100 <= GB_AMBER and Color3.fromRGB(240, 180, 60) or Color3.fromRGB(80, 220, 120)

    local e = gbMake()
    if not (e.bg and e.fill and e.edge and e.text) then return end
    e.bg.Position, e.bg.Size, e.bg.Visible = Vector2.new(x, y), Vector2.new(GB_W, GB_H), true
    e.fill.Position, e.fill.Size, e.fill.Color = Vector2.new(x, y), Vector2.new(math.floor(GB_W * frac + 0.5), GB_H), col
    e.fill.Visible = frac > 0
    e.edge.Position, e.edge.Size, e.edge.Visible = Vector2.new(x, y), Vector2.new(GB_W, GB_H), true
    e.text.Text = string.format("Gas  %d / %d", math.floor(gas + 0.5), math.floor(max + 0.5))
    e.text.Position, e.text.Visible = Vector2.new(x + GB_W / 2, y - 18), true
end

local function toggleGasBar()
    GasBar.on = not GasBar.on
    if not GasBar.on then gbHide() end
    toast(GasBar.on and "Gas Bar: ON" or "Gas Bar: OFF")
end

-- ============================================================
-- APPLYING A TIER (values live in TIERS at the top of the file)
-- ============================================================

local activeTier = "startup"

local function setTargets(t)
    BuffsState.HookRange.target          = t.HookRange
    BuffsState.OdmHookVeloGain.target    = t.OdmHookVeloGain
    BuffsState.OdmPassiveVeloGain.target = t.OdmPassiveVeloGain
    BuffsState.GasConservation.target    = t.GasConservation
    BuffsState.OdmVeloCap.target         = t.OdmVeloCap
end

local function applyPreset(id)
    local t = TIERS[id]
    if not t then return end
    activeTier = id
    setTargets(t)
    pinAllBuffsOnce()
    toast("Tier " .. string.sub(id, 2) .. " (" .. t.name .. ") - Pinned")
end

-- ============================================================
-- ACTIONS + HOTKEYS
-- ============================================================

local allOn = true

local function toggleNape()
    Features.NapeFollow = not Features.NapeFollow
    if Features.NapeFollow then
        applyNapeFollow()
        toast("Nape Extender: ON")
    else
        restoreNapeFollow()
        toast("Nape Extender: OFF")
    end
end

-- The refresh loop has to be running whenever NoGrab is on: F6 (all off) stops it, and F4 used to
-- turn NoGrab back on without it, so it said ON while titans that spawned later were never shrunk.
local function setNoGrab(on)
    Features.NoGrab = on
    if on then startTitanRefresh() end
    pcall(syncTitans)   -- shrinks grab hitboxes when on, puts them back when off
end

-- The NoGrab message is read back from the titans, not from the setting. The wait gives the game time
-- to undo the change if it's going to. Only hitboxes that were there at the press are checked. A newer
-- press (or an unload) cancels an older check, so messages can't arrive out of order.
local grabReport = 0
local function reportNoGrab()
    grabReport = grabReport + 1
    local id, on = grabReport, Features.NoGrab
    local _, _, _, keys = grabState()
    task.spawn(function()
        task.wait(0.3)
        if id ~= grabReport or Features.NoGrab ~= on or not running() then return end
        local total, all, any = grabState(keys)
        local label = on and "NoGrab: ON" or "NoGrab: OFF"
        if total == 0 then
            toast(label .. " (no titans to check)")
        elseif on and all < total then
            toast(string.format("%s, but %d of %d titans NOT shrunk", label, total - all, total))
        elseif not on and any > 0 then
            toast(string.format("%s, but %d of %d titans STILL shrunk", label, any, total))
        else
            toast(label)
        end
    end)
end

-- First press: go by what the titans show, not by what the setting says. All shrunk = it's on, so
-- turn it off; otherwise turn it on. If NoGrab is meant to be on, titans that spawned in the last half
-- second are shrunk first, or one of them would make it look off. No titans = trust the setting.
-- After that first check, each press just alternates.
local grabChecked = false
local function toggleNoGrab()
    local isOn = Features.NoGrab
    if not grabChecked then
        if isOn then pcall(syncTitans) end
        local total, all = grabState()
        if total > 0 then
            grabChecked = true
            isOn = all == total
        end
    end
    setNoGrab(not isOn)
    reportNoGrab()
end

local function toggleAll()
    allOn = not allOn
    if allOn then
        Features.NoGrab = true
        Features.NoBite = true
        Features.AutoPin = true
        pcall(syncTitans)
        startTitanRefresh()
        applyAutoPin()
        toast("All Features: ON")
    else
        Features.NoGrab = false
        Features.NoBite = false
        Features.AutoPin = false
        Features.NapeFollow = false
        restoreAutoPin()
        stopTitanRefresh()
        pcall(syncTitans)
        restoreNapeFollow()
        toast("All Features: OFF")
    end
end

-- key = the name shown in messages, code = its Windows key code, hold = must be held for HOLD_TIME.
-- These are the defaults; the settings app can change all three.
local HOLD_TIME = 0.6
local keysChanged = false   -- tells the hotkey thread to start fresh after a rebind
local HOTKEYS = {
    { id = "t1",     key = "F1", code = 0x70, hold = false, fn = function() applyPreset("t1") end },
    { id = "t2",     key = "F2", code = 0x71, hold = false, fn = function() applyPreset("t2") end },
    { id = "t3",     key = "F3", code = 0x72, hold = false, fn = function() applyPreset("t3") end },
    { id = "noGrab", key = "F4", code = 0x73, hold = false, fn = toggleNoGrab },
    { id = "nape",   key = "F5", code = 0x74, hold = false, fn = toggleNape },
    { id = "all",    key = "F6", code = 0x75, hold = false, fn = toggleAll },
    { id = "gas",    key = "F7", code = 0x76, hold = true,  fn = toggleGasBar },  -- held, so a stray tap can't hide the bar
}

local function keyName(id)
    for _, k in ipairs(HOTKEYS) do
        if k.id == id then return (k.hold and "Hold " or "") .. k.key end
    end
    return "?"
end

-- ============================================================
-- SETTINGS FILE (VF/config.json, written by the Verfall Settings app)
-- ============================================================

local CONFIG_FILE = "VF/config.json"
local configText = nil      -- the last text looked at, good or bad, so it's only decoded when it changes

-- Returns the decoded settings when the file is new and valid. Second value: true if it's new but bad.
-- The type checks matter: Matcha's pcall can report success on a failure.
local function readConfig()
    local text
    pcall(function()
        if isfile(CONFIG_FILE) then text = readfile(CONFIG_FILE) end
    end)
    if type(text) ~= "string" or text == configText then return nil, false end
    configText = text
    if not (string.match(text, "^%s*{") and string.match(text, "}%s*$")) then return nil, true end
    local cfg
    pcall(function() cfg = game:GetService("HttpService"):JSONDecode(text) end)
    if type(cfg) ~= "table" then return nil, true end
    return cfg, false
end

-- Each picker returns the old value when the setting is missing, the wrong type or not a real number.
local function pickTable(t, k)
    if type(t) == "table" and type(t[k]) == "table" then return t[k] end
    return {}
end
local function pickNum(t, k, lo, hi, old)
    local v = t[k]
    if type(v) ~= "number" or v ~= v then return old end
    return math.clamp(v, lo, hi)
end
local function pickBool(t, k, old)
    if type(t[k]) == "boolean" then return t[k] end
    return old
end
local function pickText(t, k, old)
    if type(t[k]) ~= "string" then return old end
    local v = string.match(t[k], "^%s*(.-)%s*$")
    if v == "" or #v > 48 then return old end
    return v
end

local function tierText(t)
    return table.concat({ tostring(t.HookRange), tostring(t.OdmHookVeloGain), tostring(t.OdmPassiveVeloGain),
        tostring(t.GasConservation), tostring(t.OdmVeloCap) }, "|")
end

-- The on/off settings. When one CHANGES in the file it's switched right away. The others are left
-- alone, so saving something else doesn't undo what you switched in game with a key.
local START = { noGrab = true, noBite = true, autoPin = true, nape = false, gas = true }
local SWITCH = {
    noGrab = function(v)
        if Features.NoGrab ~= v then setNoGrab(v); reportNoGrab() end
    end,
    noBite = function(v)
        Features.NoBite = v
        if v then startTitanRefresh() end
        pcall(syncTitans)
    end,
    autoPin = function(v)
        Features.AutoPin = v
        if v then applyAutoPin() else restoreAutoPin() end
    end,
    nape = function(v) if Features.NapeFollow ~= v then toggleNape() end end,
    gas = function(v) if GasBar.on ~= v then toggleGasBar() end end,
}

-- live = false at load (nothing is running yet: only set the values), true for a save while running
local function applyConfig(cfg, live)
    -- tiers
    local before = tierText(TIERS[activeTier])
    local tiers = pickTable(cfg, "tiers")
    for id, t in pairs(TIERS) do
        local c = pickTable(tiers, id)
        if id ~= "startup" then t.name = pickText(c, "name", t.name) end
        t.HookRange          = pickNum(c, "HookRange", 0, 500, t.HookRange)
        t.OdmHookVeloGain    = pickNum(c, "OdmHookVeloGain", 0, 20, t.OdmHookVeloGain)
        t.OdmPassiveVeloGain = pickNum(c, "OdmPassiveVeloGain", 0, 20, t.OdmPassiveVeloGain)
        t.GasConservation    = pickNum(c, "GasConservation", 0, 2, t.GasConservation)
        if pickBool(c, "gameCap", t.OdmVeloCap == nil) then
            t.OdmVeloCap = nil
        else
            t.OdmVeloCap = pickNum(c, "OdmVeloCap", 0, 20, t.OdmVeloCap or 1)
        end
    end
    if not live or tierText(TIERS[activeTier]) ~= before then
        setTargets(TIERS[activeTier])
        if live and allOn then pcall(pinAllBuffsOnce) end   -- not while F6 has everything off
    end

    -- numbers
    local f, n, g = pickTable(cfg, "features"), pickTable(cfg, "nape"), pickTable(cfg, "gas")
    AutoPinEvery        = pickNum(f, "pinEvery", 1, 30, AutoPinEvery)
    Features.ExtendNape = pickBool(n, "extend", Features.ExtendNape)
    NapeFollowRange     = pickNum(n, "range", 30, 900, NapeFollowRange)
    MAX_NAPES           = math.floor(pickNum(n, "max", 1, 20, MAX_NAPES))
    SWEEP_MARGIN        = pickNum(n, "margin", 0, 500, SWEEP_MARGIN)
    GB_W                = math.floor(pickNum(g, "width", 120, 500, GB_W))
    GB_H                = math.floor(pickNum(g, "height", 6, 40, GB_H))
    GB_AMBER            = pickNum(g, "amber", 1, 100, GB_AMBER)
    GB_RED              = pickNum(g, "red", 0, 99, GB_RED)

    -- keys
    local keys = pickTable(cfg, "keys")
    HOLD_TIME = pickNum(keys, "holdTime", 0.2, 2, HOLD_TIME)
    for _, k in ipairs(HOTKEYS) do
        local c = pickTable(keys, k.id)
        local code = math.floor(pickNum(c, "code", 1, 254, k.code))
        local hold = k.hold
        if c.mode == "Hold" then hold = true elseif c.mode == "Tap" then hold = false end
        k.key = pickText(c, "key", k.key)
        if code ~= k.code or hold ~= k.hold then
            k.code, k.hold = code, hold
            keysChanged = true
        end
    end

    -- on/offs
    local want = {
        noGrab  = pickBool(f, "noGrab", START.noGrab),
        noBite  = pickBool(f, "noBite", START.noBite),
        autoPin = pickBool(f, "autoPin", START.autoPin),
        nape    = pickBool(n, "on", START.nape),
        gas     = pickBool(g, "on", START.gas),
    }
    for name, v in pairs(want) do
        if v ~= START[name] then
            START[name] = v
            if live then pcall(SWITCH[name], v) end
        end
    end
    if not live then
        Features.NoGrab, Features.NoBite, Features.AutoPin = START.noGrab, START.noBite, START.autoPin
        Features.NapeFollow = START.nape
        GasBar.on = START.gas
    end
end

-- ============================================================
-- UNLOAD
-- ============================================================

local function UnloadScript()
    restoreAutoPin()
    stopTitanRefresh()
    Features.NoGrab, Features.NoBite = false, false
    pcall(syncTitans)          -- with both off, this puts every live hitbox back
    restoreNapeFollow()
    -- Restore the game's original buff values for anything we're still pinning
    -- (released attributes are skipped inside restoreOriginalBuffs).
    restoreOriginalBuffs()
    gbDestroy()
    _G.VERFALL_MINI = nil
end

_G.VERFALL_MINI = { unload = UnloadScript, session = SESSION }

-- ============================================================
-- STARTUP
-- ============================================================

local savedCfg, badCfg = readConfig()
if savedCfg then applyConfig(savedCfg, false) end

pcall(syncTitans)
startTitanRefresh()
-- Auto Pin off still applies the Startup values once; it just doesn't keep re-applying them
if Features.AutoPin then applyAutoPin() else pcall(pinAllBuffsOnce) end
if Features.NapeFollow then applyNapeFollow() end

-- Settings loop: a save in the app applies within about a second
task.spawn(function()
    while running() do
        task.wait(1)
        if not running() then break end
        local cfg, bad = readConfig()
        if cfg then
            pcall(applyConfig, cfg, true)
            toast("Settings updated")
        elseif bad then
            toast("Couldn't read the settings file - keeping your last settings")
        end
    end
end)

-- Gas Bar loop: started here, after _G.VERFALL_MINI is set, or running() would end it at once
task.spawn(function()
    while running() do
        if GasBar.on then pcall(gbTick) end
        -- 10 Hz normally; smooth (~100 Hz) only while Shift is held, so dragging follows the mouse
        if GasBar.on and (GasBar.drag or gbShift()) then task.wait(0.01) else task.wait(0.1) end
    end
    gbDestroy()
end)

print("[Verfall Minimal] Started with " .. (savedCfg and "your saved settings" or "default settings"))
if badCfg then toast("Couldn't read the settings file - using the defaults") end
toast(string.format("Online - %s/%s/%s: Tiers | %s: NoGrab | %s: Nape | %s: Toggle All | %s: Gas Bar",
    keyName("t1"), keyName("t2"), keyName("t3"), keyName("noGrab"), keyName("nape"), keyName("all"), keyName("gas")))

-- ============================================================
-- HOTKEY THREAD (one thread polls every key)
-- ============================================================

task.spawn(function()
    local ready = false
    local wasDown = {}
    local lastFire = {}                   -- tap keys: a second press within 0.2 s is ignored (flicker)
    local heldSince, holdFired = {}, {}   -- hold keys: when the press started, and whether it fired
    while running() do
        -- iskeypressed reads the whole PC, not just Roblox: without this, typing in another window (or
        -- picking a key in the settings app) would trigger actions. Coming back, or a rebind, waits for
        -- every key to be let go first, so a key that's still held down doesn't fire.
        local okF, focused = pcall(isrbxactive)
        local active = not okF or focused ~= false
        if keysChanged or not active then
            keysChanged, ready = false, false
            wasDown, heldSince, holdFired = {}, {}, {}
        end
        local anyDown = not active
        for _, k in ipairs(HOTKEYS) do
            local ok, down = pcall(iskeypressed, k.code)
            down = active and ok and down or false
            if down then anyDown = true end
            if k.hold then
                -- fires ONCE when held for HOLD_TIME; letting go re-arms it
                if ready and down then
                    if not wasDown[k.id] then heldSince[k.id], holdFired[k.id] = os.clock(), false end
                    if not holdFired[k.id] and os.clock() - (heldSince[k.id] or os.clock()) >= HOLD_TIME then
                        holdFired[k.id] = true
                        pcall(k.fn)
                    end
                end
            elseif ready and down and not wasDown[k.id]
                and os.clock() - (lastFire[k.id] or -1) >= 0.2 then
                lastFire[k.id] = os.clock()
                pcall(k.fn)
            end
            wasDown[k.id] = down
        end
        if not ready and not anyDown then ready = true end
        task.wait(0.05)
    end
end)
