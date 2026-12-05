-- tools/genmidi.lua
-- Generates a synthetic "black MIDI" for testing and benchmarking.
--
--   luajit tools/genmidi.lua out.mid [tracks] [notesPerTrack] [seed]
--
-- Defaults: 64 tracks x 200000 notes = 12.8 million notes. Uses running
-- status, note-on velocity 0 as note-off, overlapping notes on the same key
-- and tempo changes, like real black MIDIs do. Works with Lua 5.1+ and LuaJIT.

local path = arg[1] or "test.mid"
local trackCount = tonumber(arg[2]) or 64
local notesPerTrack = tonumber(arg[3]) or 200000
local seed = tonumber(arg[4]) or 1234
local PPQ = 960

math.randomseed(seed)

local char, floor = string.char, math.floor

local function u32(n)
    return char(floor(n / 16777216) % 256, floor(n / 65536) % 256, floor(n / 256) % 256, n % 256)
end
local function u16(n) return char(floor(n / 256) % 256, n % 256) end

local function vlq(n)
    if n < 128 then return char(n) end
    local bytes = { char(n % 128) }
    n = floor(n / 128)
    while n > 0 do
        table.insert(bytes, 1, char(n % 128 + 128))
        n = floor(n / 128)
    end
    return table.concat(bytes)
end

local function chunk(id, body) return id .. u32(#body) .. body end

local out = assert(io.open(path, "wb"))
out:write(chunk("MThd", u16(1) .. u16(trackCount + 1) .. u16(PPQ)))

-- Track 0: tempo map. 120 BPM, speeding up to 240 BPM every 8 bars and back.
do
    local parts = {}
    local function meta(delta, mtype, data)
        parts[#parts + 1] = vlq(delta) .. char(0xFF, mtype) .. vlq(#data) .. data
    end
    meta(0, 0x03, "Tempo map")
    local bpms = { 120, 180, 240, 150 }
    for i = 0, 63 do
        local uspq = floor(60000000 / bpms[i % #bpms + 1])
        meta(i == 0 and 0 or PPQ * 4 * 8, 0x51, char(floor(uspq / 65536) % 256, floor(uspq / 256) % 256, uspq % 256))
    end
    meta(0, 0x2F, "")
    out:write(chunk("MTrk", table.concat(parts)))
end

for t = 1, trackCount do
    -- events as {tick, order, bytes}; order puts note-offs before note-ons
    local evs = {}
    local tick = 0
    local channel = (t - 1) % 16
    local base = 24 + (t * 7) % 60
    local n = 0
    while n < notesPerTrack do
        tick = tick + math.random(0, 12) * 10
        local chord = math.random(1, 8)
        for _ = 1, chord do
            local key = base + math.random(0, 40)
            local len = math.random(10, 960)
            local vel = math.random(1, 127)
            evs[#evs + 1] = { tick, 1, key, vel }
            evs[#evs + 1] = { tick + len, 0, key, 0 }
            n = n + 1
            if n >= notesPerTrack then break end
        end
    end
    table.sort(evs, function(a, b)
        if a[1] ~= b[1] then return a[1] < b[1] end
        return a[2] < b[2]
    end)

    local parts = { vlq(0) .. char(0xFF, 0x03) .. vlq(#("Track " .. t)) .. "Track " .. t }
    local last = 0
    local status = 0x90 + channel
    parts[#parts + 1] = vlq(0) .. char(0xC0 + channel, (t * 5) % 128) -- program change
    local first = true
    for i = 1, #evs do
        local e = evs[i]
        local delta = e[1] - last
        last = e[1]
        if first then
            parts[#parts + 1] = vlq(delta) .. char(status, e[3], e[4])
            first = false
        else
            parts[#parts + 1] = vlq(delta) .. char(e[3], e[4]) -- running status
        end
    end
    parts[#parts + 1] = vlq(0) .. char(0xFF, 0x2F, 0x00)
    out:write(chunk("MTrk", table.concat(parts)))
    io.stderr:write(("\rtrack %d/%d"):format(t, trackCount))
end
out:close()
io.stderr:write(("\nwrote %s: %d tracks, %d notes\n"):format(path, trackCount + 1, trackCount * notesPerTrack))
