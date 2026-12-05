-- Minimal Verfall: Auto-Pin Buffs + NoGrab/NoBite + Nape Extender  (stability + lag fix)
--
-- Hotkeys (unchanged):  F1/F2/F3 = buff tiers   F4 = NoGrab   F5 = Nape Extender   F6 = everything on/off
--                       HOLD F7 (0.6 s) = Gas Bar on/off (on from load). Hold Shift and drag it with the mouse to move it.
--
-- Shifter Grab Warning: warns when a nearby PLAYER shifter starts a grab and draws the estimated reach.
-- It doesn't block the grab. It's the only part that reads memory, and nothing here writes to memory directly.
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
-- The keys above are the defaults. Hotkeys only work while Roblox is the active window and Shift isn't
-- held, so Roblox's own shortcuts (like Shift+F5) don't trigger them. Auto Pin keeps running either way.

-- ============================================================
-- TIERS  -  defaults; the settings app overrides them
-- ============================================================
-- Formulas from the game's OdmClass (read 2026-11-30), before talents and buffs:
--   HookRange           studs ADDED to the gear's own range
--   OdmHookVeloGain     burst each time a hook lands: gear's burst * (1 + this) * (hook distance / total
--                       range, 0.2 to 1) - so more HookRange means a smaller burst at the same distance
--   OdmPassiveVeloGain  speed gained the whole time you're hooked: gear's gain * (1 + this)
--   GasConservation     gas burn while hooked: gear's drain * (1 - this), down to 5% of it, and never
--                       under 0.0035 a tick (60 ticks a second)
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
-- Your gear's gas in the style of RQ's gas bar: rounded black track, gradient fill, and the text inside
-- it ("GAS   87%   87 / 100"). Drawing has no gradient fill, so the fill is a row of 2 px strips. Each
-- one is placed once, and after that only the strips whose state changes are touched.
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
local GB_W, GB_H = 240, 14
local GB_GRAD = { { 45, 125, 255 }, { 170, 80, 255 } }   -- 2-5 colours, empty end first
local GB_SLICE = 2                       -- strip width in px
local GB_FILE = "VerfallMini_GasBar.txt"  -- "x,y", written when a drag ends, read at load
local gbMouse = LocalPlayer:GetMouse()

pcall(function()
    if type(isfile) == "function" and isfile(GB_FILE) then
        local x, y = string.match(readfile(GB_FILE), "^%s*(-?[%d%.]+)%s*,%s*(-?[%d%.]+)")
        GasBar.px, GasBar.py = tonumber(x), tonumber(y)
    end
end)

-- Hold Shift (either one) and drag the bar with the left mouse button. Free the cursor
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
            GasBar.py = math.clamp(my - GasBar.drag.oy, 0, math.max(0, vh - GB_H))
        else
            GasBar.drag = nil
            pcall(function()
                if type(writefile) == "function" then
                    writefile(GB_FILE, string.format("%d,%d", GasBar.px or x, GasBar.py or y))
                end
            end)
        end
    elseif down and not GasBar.wasDown and gbShift()
        and mx >= x and mx <= x + GB_W and my >= y and my <= y + GB_H then
        -- only a press that STARTS on the bar picks it up (not a held click dragged onto it)
        GasBar.drag = { ox = mx - x, oy = my - y }
    end
    GasBar.wasDown = down
end

-- Colour at t (0 = empty end, 1 = full end), blended in linear light like RQ's, so it doesn't go dull
-- between two colours.
local function gbColorAt(stops, t)
    local x = math.clamp(t, 0, 1) * (#stops - 1)
    local i = math.min(#stops - 2, math.floor(x))
    local u, a, b = x - i, stops[i + 1], stops[i + 2]
    local o = {}
    for k = 1, 3 do
        local la, lb = (a[k] / 255) ^ 2.2, (b[k] / 255) ^ 2.2
        o[k] = math.floor(255 * (la + (lb - la) * u) ^ (1 / 2.2) + 0.5)
    end
    return Color3.fromRGB(o[1], o[2], o[3])
end

local function gbDestroy()
    local e = GasBar.els
    GasBar.els = nil
    if not e then return end
    for _, d in ipairs(e.all) do pcall(function() d:Remove() end) end
end

-- Builds the bar once, and again only when its size changes. Everything made goes in e.all, so even
-- a build that fails half way gets cleaned up. e.ready stays nil then, and it isn't retried each tick.
local function gbMake()
    if GasBar.els and GasBar.els.w == GB_W and GasBar.els.h == GB_H then return GasBar.els end
    gbDestroy()
    local e = { w = GB_W, h = GB_H, all = {}, slices = {}, shown = false }
    GasBar.els = e
    pcall(function()
        local function add(kind, z)
            local d = Drawing.new(kind)
            e.all[#e.all + 1] = d
            d.Visible = false
            d.ZIndex = z
            return d
        end
        local function square(z, color, filled, corner)
            local d = add("Square", z)
            d.Color, d.Filled, d.Transparency, d.Thickness, d.Corner = color, filled, 1, 1, corner
            return d
        end
        e.bg = square(55, Color3.fromRGB(0, 0, 0), true, 4)
        e.bg.Size = Vector2.new(e.w, e.h)
        local sliceH = math.max(1, e.h - 4)
        for i = 1, math.ceil((e.w - 4) / GB_SLICE) do
            local d = square(56, Color3.fromRGB(255, 255, 255), true, 0)
            d.Size = Vector2.new(GB_SLICE, sliceH)
            e.slices[i] = { o = d, x0 = (i - 1) * GB_SLICE, w = GB_SLICE, vis = false }
        end
        e.sliceH = sliceH
        e.border = square(57, Color3.fromRGB(60, 60, 66), false, 4)
        e.border.Size = Vector2.new(e.w, e.h)
        e.text = add("Text", 58)
        e.text.Size, e.text.Center, e.text.Outline, e.text.Color = 12, true, true, Color3.fromRGB(255, 255, 255)
        pcall(function() e.text.Font = Drawing.Fonts.SystemBold end)
        e.ready = true
    end)
    return e
end

local function gbHide()
    local e = GasBar.els
    if not (e and e.shown) then return end
    e.shown = false
    for _, d in ipairs(e.all) do pcall(function() d.Visible = false end) end
    for _, sl in ipairs(e.slices) do sl.vis = false end
end

local function gbDraw(gas, max, x, y)
    local e = gbMake()
    if not e.ready then return end
    local frac = math.clamp(gas / max, 0, 1)
    if e.x ~= x or e.y ~= y then
        e.x, e.y = x, y
        e.bg.Position, e.border.Position = Vector2.new(x, y), Vector2.new(x, y)
        for _, sl in ipairs(e.slices) do sl.o.Position = Vector2.new(x + 2 + sl.x0, y + 2) end
        -- Matcha's Text.Center centres it vertically too
        e.text.Position = Vector2.new(x + math.floor(e.w / 2), y + math.floor(e.h / 2))
    end
    if e.grad ~= GB_GRAD then
        e.grad = GB_GRAD
        for i, sl in ipairs(e.slices) do sl.o.Color = gbColorAt(GB_GRAD, (i - 0.5) / #e.slices) end
    end
    if not e.shown then
        e.shown = true
        e.bg.Visible, e.border.Visible, e.text.Visible = true, true, true
    end
    local fill = math.floor((e.w - 4) * frac + 0.5)
    for _, sl in ipairs(e.slices) do
        local w = math.clamp(fill - sl.x0, 0, GB_SLICE)
        if (w > 0) ~= sl.vis then
            sl.vis = w > 0
            sl.o.Visible = sl.vis
        end
        if w > 0 and w ~= sl.w then
            sl.w = w
            sl.o.Size = Vector2.new(w, e.sliceH)
        end
    end
    local text = string.format("GAS   %d%%   %d / %d", math.floor(frac * 100 + 0.5),
        math.floor(gas + 0.5), math.floor(max + 0.5))
    if text ~= e.label then
        e.label = text
        e.text.Text = text
    end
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
    -- 10 reads a second at most, even while dragging (reading an attribute is the slow part)
    if now - (GasBar.gasAt or -1) >= 0.09 then
        GasBar.gasAt = now
        GasBar.gas = tonumber(char:GetAttribute("Gas"))
    end
    local gas = GasBar.gas
    if not (GasBar.gear and gas) then gbHide(); return end
    local max = (GEAR_MAX_GAS[GasBar.gear] or 100) + (GasBar.bonus or 0)
    if gas > max then max = gas end
    if max <= 0 then gbHide(); return end

    local vw, vh = 1920, 1080
    pcall(function() local vp = Workspace.CurrentCamera.ViewportSize; vw, vh = vp.X, vp.Y end)
    -- default spot: bottom centre, 200 px up (clear of the game's velocity readout)
    local x = GasBar.px or math.floor(vw / 2 - GB_W / 2)
    local y = GasBar.py or math.floor(vh - 200)
    pcall(gbDrag, x, y, vw, vh)
    gbDraw(gas, max, math.floor(GasBar.px or x), math.floor(GasBar.py or y))
end

-- Is the mouse on the bar? (Shift is often just sprinting, so Shift alone doesn't speed the loop up.)
local function gbHover()
    local e = GasBar.els
    if not (e and e.shown and e.x) then return false end
    local mx, my = gbMouse.X, gbMouse.Y
    return mx >= e.x and mx <= e.x + e.w and my >= e.y and my <= e.y + e.h
end

local function toggleGasBar()
    GasBar.on = not GasBar.on
    if not GasBar.on then gbHide() end
    toast(GasBar.on and "Gas Bar: ON" or "Gas Bar: OFF")
end

-- ============================================================
-- SHIFTER GRAB WARNING  (only reads; it doesn't block grabs)
-- ============================================================
-- A player shifter's grab is checked in THEIR game, so nothing here can stop it. This watches for their
-- grab animation, and works out the grab box the way the game does (ShifterClass.ArmHitboxParams):
--   * one straight box per arm, attached to the UpperArm: the widest and deepest arm part, and the
--     length of UpperArm + LowerArm + Hand, plus 7.5 studs on each axis. It doesn't bend at the elbow.
--   * cooldown from the start of the grab: 3 s for the Colossal, 1.25 s for the others.
-- The box is only on for part of the animation (at markers we can't read), so this warns from the start.
-- Lag also means they see you, and you see them, a moment late. Treat it as a guide.
--
-- Playing animations are READ from memory (never written), because GetPlayingAnimationTracks fails here.
-- Same steps as FrQ's Slammer check, tested live on another player 2026-12-01 (~0.26 ms a read):
--   Animator+2336 -> list head; node -> next at +0, AnimationTrack at +16; track+160 -> Animation, +188
--   speed, +192 time; Animation+168 -> id text. Each class is checked (Instance+24 -> descriptor, +8 ->
--   name), so if a Roblox update moves things it should find nothing, and a message says so.
-- A listed animation can be stopped, so a grab only counts if it has just appeared or its time is moving.
-- As everywhere in this script, only addresses and plain values are kept between passes.
local GW = { on = true, box = true, range = 500 }
do
    local ACTIVE, NODE_TRACK, TRACK_ANIM, TRACK_SPEED, TRACK_TIME = 2336, 16, 160, 188, 192
    local ANIM_ID, CLASS_DESC, CLASS_NAME = 168, 24, 8
    local GRABS = {
        ["114285964694499"] = "Left", ["98104933898186"]  = "Right",   -- nine of the types, Colossal included
        ["108204630904109"] = "Left", ["80173314679772"]  = "Right",   -- Jaws
        ["111761477006279"] = "Left", ["128444622069451"] = "Right",   -- Crawler
    }
    local SIDES, ARM = { "Left", "Right" }, { "UpperArm", "LowerArm", "Hand" }
    local EXTRA = 7.5          -- studs the game adds to each axis
    local BODY = 2.5           -- roughly half your height: this close to the box counts as in reach
    local FIND_EVERY = 1       -- seconds between looking for new shifters
    local STALE_AFTER = 5      -- seconds near a shifter without reading one animation = something moved
    local EDGES = { { 1, 2 }, { 3, 4 }, { 5, 6 }, { 7, 8 }, { 1, 3 }, { 2, 4 }, { 5, 7 }, { 6, 8 },
        { 1, 5 }, { 2, 6 }, { 3, 7 }, { 4, 8 } }
    local RED, ORANGE, GREY = Color3.fromRGB(255, 70, 70), Color3.fromRGB(255, 170, 60), Color3.fromRGB(200, 200, 205)

    local shifters = {}        -- [model address] = { type, animator, readAt, Left = {}, Right = {}, ready }
    local anyShifter, foundAt = false, -1
    local folder, folderAt = nil, -1
    local els, shown = nil, false
    local blindTime, lastTick, told = 0, nil, false

    local function rd(kind, a)
        local ok, v = pcall(memory_read, kind, a)
        if ok then return v end
        return nil
    end
    local function rnum(a)
        local v = rd("float", a)
        if type(v) == "number" and v == v and math.abs(v) < 100000 then return v end
        return nil
    end
    local function rptr(a)
        if type(a) ~= "number" or a <= 4096 then return nil end
        local v = rd("uintptr_t", a)
        if type(v) == "number" and v > 4096 then return v end
        return nil
    end
    local function rstr(a)
        if type(a) ~= "number" or a <= 4096 then return nil end
        local v = rd("string", a)
        if type(v) == "string" then return v end
        return nil
    end
    local function classOf(inst)
        local d = rptr(inst and inst + CLASS_DESC)
        return d and rstr(rptr(d + CLASS_NAME)) or nil
    end

    -- Returns the grab animations in the list ({ Left = { time, speed }, ... }) and how many tracks it read.
    local function readGrabs(animator)
        local found, tracks = {}, 0
        local head = rptr(animator + ACTIVE)
        local node, guard = head and rptr(head), 0
        while node and node ~= head and guard < 32 do
            guard = guard + 1
            local track = rptr(node + NODE_TRACK)
            if track and classOf(track) == "AnimationTrack" then
                tracks = tracks + 1
                local anim = rptr(track + TRACK_ANIM)
                if anim and classOf(anim) == "Animation" then
                    local id = rstr(rptr(anim + ANIM_ID))
                    local side = id and GRABS[string.match(id, "%d+") or ""]
                    local at = side and rnum(track + TRACK_TIME)
                    if at then found[side] = { time = at, speed = rnum(track + TRACK_SPEED) or 1 } end
                end
            end
            node = rptr(node)
        end
        return found, tracks
    end

    local function characters()
        local now = os.clock()
        if folder == nil or now - folderAt > 3 then
            folderAt, folder = now, nil
            pcall(function()
                local world = Workspace:FindFirstChild("World")
                folder = world and world:FindFirstChild("Characters") or nil
            end)
        end
        local kids
        if folder then pcall(function() kids = folder:GetChildren() end) end
        return type(kids) == "table" and kids or {}
    end

    -- Shifters have R15-style arms. Verfall's people are R6, so they don't have these parts.
    local function findShifters()
        local live, any = {}, false
        local me, mine = LocalPlayer.Name, nil
        pcall(function() mine = addrOf(LocalPlayer.Character) end)
        for _, m in ipairs(characters()) do
            local k = addrOf(m)
            if k ~= "" and k ~= mine then
                local isOne, kind, animator = false, nil, nil
                pcall(function()
                    if m.Name == me or m:GetAttribute("PlayerName") == me then return end
                    if not (m:FindFirstChild("LeftUpperArm") and m:FindFirstChild("RightUpperArm")) then return end
                    isOne = true
                    kind = m:GetAttribute("ShifterType")
                    local hum = m:FindFirstChildOfClass("Humanoid")
                    local a = hum and hum:FindFirstChildOfClass("Animator")
                    animator = a and tonumber(a.Address) or nil
                end)
                if isOne then
                    local info = shifters[k]
                    if not info or info.animator ~= animator then info = { Left = {}, Right = {} } end
                    info.animator = animator
                    info.kind = type(kind) == "string" and kind ~= "" and kind or nil
                    live[k], any = info, true
                end
            end
        end
        shifters, anyShifter = live, any
    end

    local function updateArm(info, s, g, now)
        if not g then
            s.time, s.active = nil, false
            return
        end
        -- "Just appeared" only means something if this shifter was also read a moment ago
        local appeared = s.time == nil and info.readAt ~= nil and now - info.readAt < 0.5
        local moving = s.time ~= nil and math.abs(g.time - s.time) > 0.0005
        local again = moving and g.time < s.time - 0.05
        s.time = g.time
        if appeared or moving then
            if not s.active or again then
                local slow = info.kind == "Colossal" or (info.kind == nil and g.speed > 0.05 and g.speed < 0.6)
                local began = now - math.clamp(g.time / math.max(g.speed, 0.1), 0, 10)
                info.ready = began + (slow and 3 or 1.25)
            end
            s.active, s.movedAt = true, now
        elseif s.active and now - s.movedAt > 0.25 then
            s.active = false
        end
    end

    -- The arm's grab box: centre, its three directions and half sizes. nil if a part is missing.
    local function armBox(m, side)
        local b
        pcall(function()
            local upper = m:FindFirstChild(side .. "UpperArm")
            local upperSize = upper.Size
            local w, len, d = 0, 0, 0
            for _, n in ipairs(ARM) do
                local part = m:FindFirstChild(side .. n)
                if part then
                    local size = part.Size
                    w, len, d = math.max(w, size.X), len + size.Y, math.max(d, size.Z)
                end
            end
            local cf, p = upper.CFrame, upper.Position
            local r, u, l = cf.RightVector, cf.UpVector, cf.LookVector
            local off = (upperSize.Y - len) * 0.5
            b = { x = p.X + u.X * off, y = p.Y + u.Y * off, z = p.Z + u.Z * off,
                r = r, u = u, l = l, hw = (w + EXTRA) / 2, hl = (len + EXTRA) / 2, hd = (d + EXTRA) / 2 }
        end)
        if type(b) == "table" and b.hl == b.hl then return b end
        return nil
    end

    -- Studs from a point to the closest part of the box (0 = inside it)
    local function distanceTo(b, p)
        local dx, dy, dz = p.X - b.x, p.Y - b.y, p.Z - b.z
        local function past(v, half) return math.max(math.abs(dx * v.X + dy * v.Y + dz * v.Z) - half, 0) end
        local a, c, e = past(b.r, b.hw), past(b.u, b.hl), past(b.l, b.hd)
        return math.sqrt(a * a + c * c + e * e)
    end

    function GW.hide()
        if not (els and shown) then return end
        shown = false
        for _, d in ipairs(els.all) do pcall(function() d.Visible = false end) end
    end
    function GW.destroy()
        local e = els
        els, shown = nil, false
        if not e then return end
        for _, d in ipairs(e.all) do pcall(function() d:Remove() end) end
    end

    -- Made the first time there's something to show. Everything goes in els.all, so it always gets removed.
    local function make()
        if els then return els end
        els = { all = {}, lines = {} }
        pcall(function()
            local function add(kind, z)
                local d = Drawing.new(kind)
                els.all[#els.all + 1] = d
                d.Visible = false
                d.ZIndex = z
                return d
            end
            for i = 1, #EDGES do
                local line = add("Line", 50)
                line.Thickness, line.Transparency = 2, 1
                els.lines[i] = line
            end
            els.title, els.sub = add("Text", 60), add("Text", 60)
            for i, text in ipairs({ els.title, els.sub }) do
                text.Size, text.Center, text.Outline = i == 1 and 26 or 15, true, true
                pcall(function() text.Font = Drawing.Fonts.SystemBold end)
            end
            els.ready = true
        end)
        return els
    end

    local function drawBox(e, b, color)
        local pts = {}
        if b then
            for i = 0, 7 do
                local sx = i % 2 == 0 and -b.hw or b.hw
                local sy = math.floor(i / 2) % 2 == 0 and -b.hl or b.hl
                local sz = i < 4 and -b.hd or b.hd
                local ok, v, on = pcall(WorldToScreen, Vector3.new(
                    b.x + b.r.X * sx + b.u.X * sy + b.l.X * sz,
                    b.y + b.r.Y * sx + b.u.Y * sy + b.l.Y * sz,
                    b.z + b.r.Z * sx + b.u.Z * sy + b.l.Z * sz))
                if ok and on == true and v then pts[i + 1] = v end
            end
        end
        for i, edge in ipairs(EDGES) do
            local line, from, to = e.lines[i], pts[edge[1]], pts[edge[2]]
            if from and to then
                line.From, line.To, line.Color, line.Visible = from, to, color, true
            else
                line.Visible = false
            end
        end
    end

    local function draw(title, sub, color, b)
        local e = make()
        if not e.ready then return end
        local vw, vh = 1920, 1080
        pcall(function() local vp = Workspace.CurrentCamera.ViewportSize; vw, vh = vp.X, vp.Y end)
        shown = true
        local x, y = math.floor(vw / 2), math.floor(vh * 0.2)
        e.title.Visible = title ~= nil
        if title then
            e.title.Text, e.title.Color, e.title.Position = title, color, Vector2.new(x, y)
        end
        e.sub.Text, e.sub.Color, e.sub.Position = sub, title and color or GREY, Vector2.new(x, y + 26)
        e.sub.Visible = true
        drawBox(e, GW.box and b or nil, color)
    end

    -- One pass. Returns how long to wait: slow when no shifter is in range, 20 times a second when one is.
    function GW.tick()
        local now = os.clock()
        local dt = lastTick and math.min(now - lastTick, 0.5) or 0
        lastTick = now
        if now - foundAt >= FIND_EVERY then
            foundAt = now
            findShifters()
        end
        local me = anyShifter and myPosition() or nil
        local okF, focused = pcall(isrbxactive)
        if not me or (okF and focused == false) then
            GW.hide()
            return 0.25
        end

        local best, cool, near, read = nil, nil, false, 0
        for _, m in ipairs(characters()) do
            local info = shifters[addrOf(m)]
            if info and info.animator then
                local far
                pcall(function() far = (m:FindFirstChild("HumanoidRootPart").Position - me).Magnitude end)
                if type(far) == "number" and far <= GW.range then
                    near = true
                    local found, tracks = readGrabs(info.animator)
                    read = read + tracks
                    for _, side in ipairs(SIDES) do
                        local s = info[side]
                        updateArm(info, s, found[side], now)
                        if s.active then
                            local b = armBox(m, side)
                            local gap = b and distanceTo(b, me)
                            if not best or (gap or far) < best.sort then
                                best = { sort = gap or far, gap = gap, far = far, side = side, box = b, info = info }
                            end
                        end
                    end
                    info.readAt = now
                    if info.ready and info.ready > now and (not cool or far < cool.far) then
                        cool = { far = far, left = info.ready - now, info = info }
                    end
                end
            end
        end

        -- A shifter always plays something (idle, walk...), so reading nothing for a while means it can't see them
        if near and read == 0 then blindTime = blindTime + dt else blindTime = 0 end
        if blindTime >= STALE_AFTER and not told then
            told = true
            toast("Grab Warning can't read shifter animations. It may need an update")
        end

        if best then
            local inReach = best.gap ~= nil and best.gap <= BODY
            local title = inReach and ("IN GRAB REACH: " .. string.upper(best.side) .. " ARM")
                or ("GRAB: " .. string.upper(best.side) .. " ARM")
            local sub = (best.info.kind or "Shifter") .. "  |  "
                .. (best.gap and (math.floor(best.gap) .. " studs from its reach") or (math.floor(best.far) .. " studs away"))
            draw(title, sub, inReach and RED or ORANGE, best.box)
        elseif cool then
            draw(nil, string.format("%s grab cooldown: %.1fs", cool.info.kind or "Shifter", cool.left), GREY, nil)
        else
            GW.hide()
        end
        return near and 0.05 or 0.25
    end
end

-- ============================================================
-- VELOCITY DISPLAY CAP  (Velocity Awareness talent)
-- ============================================================
-- The game's VeloCalc module sets the TextLabel every frame on PreRender. Our connection fires
-- after theirs (connected later) and rewrites the text when the real velocity exceeds the cap.
-- Only the display changes; the actual speed is untouched. Other players can't see your readout.
-- The game's GetVeloCap adds BoostVelocity when boosting and ReelSpeed when reeling, so the
-- displayed cap rises with those inputs too: cap + boostAdd (if Shift held) + reelAdd (if Ctrl held).
--
-- GEAR VELOCITY CAPS (before talents; base → base + boost + reel):
--   Game formula: VeloSoftCap(CapVelocity * (1 + OdmVeloCap pin * CapGainMultiplier))
--   then clamped to HardVeloCap; boost and reel are added on top.
--                              BASE CAP BY PIN VALUE            boost  reel
--   Gear         pin 0  .5    1    1.5   2    3     hard       add    add
--   Prototype      90  117  129   136  141  149     150         23     0
--   Mark 2         90  117  129   136  141  149     225         23     0
--   Gen 0          90  125  144   154  162  172     180         20    10
--   Gen 1         125  170  189   200  200  200     200         20    10
--   Gen 2         100  145  164   175  183  194     210         20    10
--   Gen 3         100  150  175   189  198  211     220         20    10
--   Gen 4         270  270  270   270  270  270     270         30    20
--   Sickle        130  188  213   225  225  225     225         20    10
--   APG 0         125  125  125   125  125  125     125         20    10
--   APG 1         140  195  210   210  210  210     210         20    10
--   Set cap to your gear's base cap at your pin level, boostAdd/reelAdd to your gear's values.
--   Example: Gen 1 at pin 1 → cap 189, boostAdd 20, reelAdd 10 → max shown 219.
local VeloCap = { on = true, cap = 150, boostAdd = 20, reelAdd = 10,
    boostKey = 0xA0, reelKey = 0xA2,       -- LeftShift, LeftCtrl
    reelHold = false,                       -- false = toggle (default), true = hold-to-reel
    jitter = 0.15,                          -- 0 = flat cap, 1 = full proportional dip when velo drops
    toggleKey = 0xC0, toggleHold = 2.5,    -- hold ` (backtick) for 2.5s to toggle
    _reelOn = false, _reelWas = false,      -- internal toggle state
    _peak = 0, _lastShown = 0,             -- jitter: peak tracking + smooth transition
    _smooth = false,                        -- true while easing between capped/real display
    conn = nil }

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

local function toggleVeloCap()
    VeloCap.on = not VeloCap.on
    VeloCap._peak, VeloCap._lastShown, VeloCap._smooth = 0, 0, false
    toast("VeloCap: " .. (VeloCap.on and "ON (cap " .. VeloCap.cap .. ")" or "OFF"))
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
    { id = "velo",   key = "`",  code = 0xC0, hold = true,  holdTime = 2.5, fn = toggleVeloCap },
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

-- 2 to 5 colours written as "#RRGGBB"; one bad colour keeps the old gradient
local function pickGradient(t, k, old)
    local list = t[k]
    if type(list) ~= "table" or #list < 2 or #list > 5 then return old end
    local out = {}
    for i = 1, #list do
        if type(list[i]) ~= "string" then return old end
        local r, g, b = string.match(list[i], "^#(%x%x)(%x%x)(%x%x)$")
        if not b then return old end
        out[i] = { tonumber(r, 16), tonumber(g, 16), tonumber(b, 16) }
    end
    return out
end

local function tierText(t)
    return table.concat({ tostring(t.HookRange), tostring(t.OdmHookVeloGain), tostring(t.OdmPassiveVeloGain),
        tostring(t.GasConservation), tostring(t.OdmVeloCap) }, "|")
end

-- The on/off settings. When one CHANGES in the file it's switched right away. The others are left
-- alone, so saving something else doesn't undo what you switched in game with a key.
local START = { noGrab = true, noBite = true, autoPin = true, nape = false, gas = true, grabWarn = true }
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
    grabWarn = function(v)
        GW.on = v
        if not v then GW.hide() end
    end,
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
    GW.box              = pickBool(f, "grabBox", GW.box)
    GW.range            = pickNum(f, "grabRange", 100, 1000, GW.range)
    Features.ExtendNape = pickBool(n, "extend", Features.ExtendNape)
    NapeFollowRange     = pickNum(n, "range", 30, 900, NapeFollowRange)
    MAX_NAPES           = math.floor(pickNum(n, "max", 1, 20, MAX_NAPES))
    SWEEP_MARGIN        = pickNum(n, "margin", 0, 500, SWEEP_MARGIN)
    GB_W                = math.floor(pickNum(g, "width", 120, 500, GB_W))
    GB_H                = math.floor(pickNum(g, "height", 6, 40, GB_H))
    GB_GRAD             = pickGradient(g, "gradient", GB_GRAD)
    local vc = pickTable(cfg, "veloCalc")
    VeloCap.on       = pickBool(vc, "on", VeloCap.on)
    VeloCap.cap      = pickNum(vc, "cap", 1, 999, VeloCap.cap)
    VeloCap.boostAdd = pickNum(vc, "boostAdd", 0, 200, VeloCap.boostAdd)
    VeloCap.reelAdd  = pickNum(vc, "reelAdd", 0, 200, VeloCap.reelAdd)
    VeloCap.boostKey = math.floor(pickNum(vc, "boostKey", 1, 254, VeloCap.boostKey))
    VeloCap.reelKey  = math.floor(pickNum(vc, "reelKey", 1, 254, VeloCap.reelKey))
    VeloCap.reelHold = pickBool(vc, "reelHold", VeloCap.reelHold)
    VeloCap.jitter     = pickNum(vc, "jitter", 0, 1, VeloCap.jitter)
    VeloCap.toggleKey  = math.floor(pickNum(vc, "toggleKey", 1, 254, VeloCap.toggleKey))
    VeloCap.toggleHold = pickNum(vc, "toggleHold", 0.5, 10, VeloCap.toggleHold)
    for _, k in ipairs(HOTKEYS) do
        if k.id == "velo" then k.code, k.holdTime = VeloCap.toggleKey, VeloCap.toggleHold break end
    end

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
        grabWarn = pickBool(f, "grabWarn", START.grabWarn),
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
        GW.on = START.grabWarn
    end
end

-- ============================================================
-- RUNNING SIGNAL  (for the scroll wheel AutoHotkey script)
-- ============================================================
-- Matcha can't start programs, so the AutoHotkey script stays open and watches this file instead. It only
-- works while the file keeps being updated. That stops by itself when Matcha closes or crashes, and
-- unloading deletes the file. Nothing is written outside Verfall.
local SIGNAL_FILE = "VF/running.txt"
local VERFALL_GAME_ID = "9725211000"

local function sendSignal()
    pcall(function()
        if tostring(game.GameId) ~= VERFALL_GAME_ID then return end
        if not isfolder("VF") then makefolder("VF") end
        writefile(SIGNAL_FILE, tostring(os.time()))
    end)
end

local function clearSignal()
    pcall(function()
        if isfile(SIGNAL_FILE) then delfile(SIGNAL_FILE) end
    end)
end

local espConns = {}   -- ESP crash guard connections, populated at startup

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
    GW.destroy()
    if VeloCap.stepName then pcall(function() RunService:UnbindFromRenderStep(VeloCap.stepName) end) end
    pcall(function() for _, c in pairs(espConns) do c:Disconnect() end espConns = {} end)
    _G.VERFALL_MINI = nil
    clearSignal()              -- last, so this copy's signal loop can't write the file again
end

_G.VERFALL_MINI = { unload = UnloadScript, session = SESSION }

-- ============================================================
-- STARTUP
-- ============================================================

local savedCfg, badCfg
local startOk, startErr = xpcall(function()
    savedCfg, badCfg = readConfig()
    if savedCfg then applyConfig(savedCfg, false) end

    pcall(syncTitans)
    startTitanRefresh()
    if Features.AutoPin then applyAutoPin() else pcall(pinAllBuffsOnce) end
    if Features.NapeFollow then applyNapeFollow() end
end, function(err) return tostring(err) .. "\n" .. debug.traceback() end)
if not startOk then warn("[VF] STARTUP ERROR:\n" .. tostring(startErr)) end

-- ESP crash guard: when a player's character is about to be removed (shifting, dying, etc.),
-- destroy any Highlight instances on it so Matcha's ESP doesn't crash on dead references.
local function guardPlayer(player)
    if espConns[player] then return end
    espConns[player] = player.CharacterRemoving:Connect(function(char)
        if not running() then return end
        pcall(function()
            for _, obj in ipairs(char:GetChildren()) do
                if obj:IsA("Highlight") then pcall(obj.Destroy, obj) end
            end
            for _, obj in ipairs(char:GetDescendants()) do
                if obj:IsA("Highlight") then pcall(obj.Destroy, obj) end
            end
        end)
    end)
end
for _, p in ipairs(Players:GetPlayers()) do pcall(guardPlayer, p) end
Players.PlayerAdded:Connect(function(p) pcall(guardPlayer, p) end)
Players.PlayerRemoving:Connect(function(p)
    if espConns[p] then pcall(function() espConns[p]:Disconnect() end); espConns[p] = nil end
end)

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

-- Signal loop: the scroll wheel script turns off about 5 seconds after this stops
task.spawn(function()
    while running() do
        sendSignal()
        task.wait(2)
    end
end)

-- Gas Bar loop: started here, after _G.VERFALL_MINI is set, or running() would end it at once
task.spawn(function()
    while running() do
        if GasBar.on then pcall(gbTick) end
        -- 10 Hz normally; smooth (~100 Hz) only while dragging, or with Shift held over the bar
        if GasBar.on and (GasBar.drag or (gbHover() and gbShift())) then task.wait(0.01) else task.wait(0.1) end
    end
    gbDestroy()
end)

-- Shifter Grab Warning loop: needs memory_read, so it says so and stops if Matcha doesn't have it
task.spawn(function()
    if type(memory_read) ~= "function" then
        if GW.on then toast("Grab Warning needs Unsafe Luau turned on in Matcha") end
        return
    end
    while running() do
        local pause = 0.25
        if GW.on then
            local ok, wait = pcall(GW.tick)
            if ok and type(wait) == "number" then pause = wait else GW.hide() end
        end
        task.wait(pause)
    end
    GW.destroy()
end)

-- Velocity Display Cap: BindToRenderStep at max priority so it always fires AFTER the game's own
-- VeloCalc PreRender callback, guaranteeing our capped text overwrites the real one.
do local ok, e = xpcall(function()
local VELOSTEP = "__VF_VeloCap"
RunService:BindToRenderStep(VELOSTEP, Enum.RenderPriority.Last.Value + 1, function()
    if not running() or not VeloCap.on then return end
    pcall(function()
        local char = LocalPlayer.Character
        if not char then return end
        local hrp = char:FindFirstChild("HumanoidRootPart")
        if not hrp then return end
        local pg = LocalPlayer:FindFirstChild("PlayerGui")
        if not pg then return end
        local gui = pg:FindFirstChild("VeloCalc")
        if not gui or not gui.Enabled then return end
        local label = gui:FindFirstChild("TextLabel")
        if not label then return end
        local velo = hrp.AssemblyLinearVelocity.Magnitude
        local eCap = VeloCap.cap
        local ok1, b = pcall(iskeypressed, VeloCap.boostKey)
        if ok1 and b then eCap = eCap + VeloCap.boostAdd end
        local ok2, rDown = pcall(iskeypressed, VeloCap.reelKey)
        rDown = ok2 and rDown or false
        if VeloCap.reelHold then
            if rDown then eCap = eCap + VeloCap.reelAdd end
        else
            if rDown and not VeloCap._reelWas then VeloCap._reelOn = not VeloCap._reelOn end
            VeloCap._reelWas = rDown
            if velo < 10 then VeloCap._reelOn = false end
            if VeloCap._reelOn then eCap = eCap + VeloCap.reelAdd end
        end
        if velo > eCap then
            if velo > VeloCap._peak then VeloCap._peak = velo end
            local shown = eCap
            if VeloCap.jitter > 0 and VeloCap._peak > eCap then
                local dip = eCap - eCap * (velo / VeloCap._peak)
                shown = eCap - dip * VeloCap.jitter
            end
            if VeloCap._smooth and VeloCap._lastShown > shown then
                VeloCap._lastShown = VeloCap._lastShown + (shown - VeloCap._lastShown) * 0.1
                if VeloCap._lastShown - shown < 1 then
                    VeloCap._smooth = false
                    VeloCap._lastShown = shown
                end
            else
                VeloCap._lastShown = shown
                if VeloCap._smooth then VeloCap._smooth = false end
            end
            label.Text = string.format("[ %d ]", math.round(VeloCap._lastShown))
        elseif VeloCap._lastShown > 0 and VeloCap._lastShown < velo then
            VeloCap._smooth = true
            VeloCap._lastShown = VeloCap._lastShown + (velo - VeloCap._lastShown) * 0.1
            if velo - VeloCap._lastShown < 1 then
                VeloCap._smooth = false
                VeloCap._lastShown = 0
                VeloCap._peak = 0
            else
                label.Text = string.format("[ %d ]", math.round(VeloCap._lastShown))
            end
        else
            VeloCap._lastShown = 0
            VeloCap._peak = 0
            VeloCap._smooth = false
        end
    end)
end)
VeloCap.stepName = VELOSTEP
end, function(err) return tostring(err) .. "\n" .. debug.traceback() end)
if not ok then warn("[VF] VELOCAP BIND ERROR:\n" .. tostring(e)) end end

print("[Verfall Minimal] Started with " .. (savedCfg and "your saved settings" or "default settings"))
if badCfg then toast("Couldn't read the settings file - using the defaults") end
toast(string.format("Online - %s/%s/%s: Tiers | %s: NoGrab | %s: Nape | %s: Toggle All | %s: Gas Bar%s",
    keyName("t1"), keyName("t2"), keyName("t3"), keyName("noGrab"), keyName("nape"), keyName("all"), keyName("gas"),
    VeloCap.on and " | `: VeloCap" or ""))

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
        -- Shift counts as "not active" too: Roblox has its own shortcuts, like Shift+F5.
        local okF, focused = pcall(isrbxactive)
        local active = (not okF or focused ~= false) and not gbShift()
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
                    if not holdFired[k.id] and os.clock() - (heldSince[k.id] or os.clock()) >= (k.holdTime or HOLD_TIME)
                        and not gbShift() then
                        holdFired[k.id] = true
                        pcall(k.fn)
                    end
                end
            elseif ready and down and not wasDown[k.id]
                and os.clock() - (lastFire[k.id] or -1) >= 0.2 and not gbShift() then   -- in case Shift went down since
                lastFire[k.id] = os.clock()
                pcall(k.fn)
            end
            wasDown[k.id] = down
        end
        if not ready and not anyDown then ready = true end
        task.wait(0.05)
    end
end)
