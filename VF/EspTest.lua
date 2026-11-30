-- VF ESP test (run it once by hand, in a PD server)
-- Question: does Matcha's RegisterModel() put Matcha's OWN ESP on a Verfall character?
-- Outside PD everyone already has Matcha's ESP, so the test only means something in PD. There, the game
-- takes everyone else out of the normal player list, but their characters should still be in the world.
-- It registers the 5 nearest other characters for 20 seconds, then removes them. It changes nothing in the
-- game, draws nothing itself and sends nothing. Results (no usernames) go to VF/esp_test.txt.
-- No model is used again after it's registered: characters are matched by address in a fresh list, so
-- one that leaves or respawns is unregistered without touching its old model.

if type(_G.VF_ESP_TEST) == "table" and type(_G.VF_ESP_TEST.stop) == "function" then
    pcall(_G.VF_ESP_TEST.stop)
end

local SECONDS, MAX = 20, 5
local localPlayer = game:GetService("Players").LocalPlayer
local handles = {}          -- [character address] = what RegisterModel returned
local stopped = false
local log = {}

local function say(text)
    log[#log + 1] = text
    print("[VF ESP test] " .. text)
end
local function toast(text)
    pcall(function() notify(text, "VF ESP test", 6) end)
end
local function saveLog()
    pcall(function()
        if not isfolder("VF") then makefolder("VF") end
        writefile("VF/esp_test.txt", table.concat(log, "\n"))
    end)
end
local function addrOf(inst)
    local ok, a = pcall(function() return inst.Address end)
    if ok and a then return tostring(a) end
    return nil
end
local function characters()
    local list = {}
    pcall(function()
        local world = game:GetService("Workspace"):FindFirstChild("World")
        local folder = world and world:FindFirstChild("Characters")
        if folder then list = folder:GetChildren() end
    end)
    return list
end

local function pdOn()
    local on
    pcall(function()
        on = game:GetService("Workspace").World.Values.Permanent_Death.Value
    end)
    return on
end
local function positionOf(model)
    local x, y, z
    pcall(function()
        local pos = model:FindFirstChild("HumanoidRootPart").Position
        x, y, z = pos.X, pos.Y, pos.Z
    end)
    return x, y, z
end

-- Everyone but you, nearest first (no position = last). Also counts how the characters are named, because
-- the game can look up a character's username from a PlayerName attribute instead of the model's name.
local function nearest()
    local me = localPlayer.Name
    local all, others = characters(), {}
    local mx, my, mz
    local withAttr, different = 0, 0
    for _, model in ipairs(all) do
        local name, playerName
        pcall(function() name = model.Name end)
        pcall(function() playerName = model:GetAttribute("PlayerName") end)
        local x, y, z = positionOf(model)
        if type(playerName) == "string" and playerName ~= "" then
            withAttr = withAttr + 1
            if playerName ~= name then different = different + 1 end
        end
        if name == me or playerName == me then
            mx, my, mz = x, y, z
        elseif type(name) == "string" then
            local address = addrOf(model)
            if address then
                others[#others + 1] = { model = model, address = address, x = x, y = y, z = z, dist = math.huge }
            end
        end
    end
    for _, o in ipairs(others) do
        if mx and o.x then
            o.dist = math.sqrt((o.x - mx) ^ 2 + (o.y - my) ^ 2 + (o.z - mz) ^ 2)
        end
    end
    table.sort(others, function(a, b) return a.dist < b.dist end)
    local listed = "unknown"
    pcall(function() listed = #game:GetService("Players"):GetChildren() end)
    say("characters: " .. #all .. ", others: " .. #others .. ", found you: " .. tostring(mx ~= nil)
        .. ", in the normal player list: " .. tostring(listed))
    say("with a PlayerName: " .. withAttr .. ", where it isn't the model's name: " .. different)
    return others
end

-- Returns false when the handle has no Remove, so the log says when something couldn't be removed.
local function unregister(address)
    local h = handles[address]
    handles[address] = nil
    local canRemove = false
    pcall(function() canRemove = h ~= nil and h.Remove ~= nil end)
    if not canRemove then return false end
    pcall(function() h:Remove() end)
    return true
end

local function stop()
    if stopped then return end
    stopped = true
    local called, failed = 0, 0
    local left = {}
    for address in pairs(handles) do left[#left + 1] = address end
    for _, address in ipairs(left) do
        if unregister(address) then called = called + 1 else failed = failed + 1 end
    end
    say("finished: called Remove on " .. called .. ", had no Remove: " .. failed)
    saveLog()
    if called + failed > 0 then toast("Test finished. Check that the ESP is gone from them") end
end
_G.VF_ESP_TEST = { stop = stop }

local function run()
    if type(RegisterModel) ~= "function" then
        say("RegisterModel isn't in this version of Matcha")
        toast("RegisterModel isn't in this version of Matcha")
        return
    end
    local pd = pdOn()
    say("PD: " .. tostring(pd))
    if pd == false then
        toast("This isn't a PD server. Run the test in PD")
        return
    end
    local tried, count = 0, 0
    for _, o in ipairs(nearest()) do
        if tried >= MAX then break end
        tried = tried + 1
        local ok, h = pcall(RegisterModel, { entry = o.model })
        local fields = {}
        pcall(function()
            for k, v in pairs(h) do fields[#fields + 1] = tostring(k) .. ":" .. type(v) end
        end)
        say("character " .. tried .. " (" .. (o.dist < math.huge and math.floor(o.dist) .. " studs" or "distance unknown")
            .. "): call ok " .. tostring(ok) .. ", returned " .. type(h)
            .. (#fields > 0 and " (" .. table.concat(fields, ", ") .. ")" or ""))
        if ok and h ~= nil then
            handles[o.address] = h
            count = count + 1
        end
    end
    saveLog()
    if tried == 0 then
        say("no other characters found")
        toast("No other characters found. Run this again when other players are in the server")
        return
    end
    if count == 0 then
        toast("RegisterModel didn't return anything. Tell Claude the test failed")
        return
    end
    toast("Testing the " .. count .. " nearest for " .. SECONDS .. "s. Does Matcha's ESP show on them?")

    local started = os.clock()
    while not stopped and os.clock() - started < SECONDS do
        task.wait(0.25)
        local live = {}
        for _, model in ipairs(characters()) do
            local address = addrOf(model)
            if address then live[address] = true end
        end
        local gone = {}
        for address in pairs(handles) do
            if not live[address] then gone[#gone + 1] = address end
        end
        for _, address in ipairs(gone) do
            say("a character left or respawned, called Remove: " .. tostring(unregister(address)))
        end
    end
end

task.spawn(function()
    local ok, err = pcall(run)
    if not ok then say("error: " .. tostring(err)) end
    stop()
end)
