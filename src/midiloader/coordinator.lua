-- midiloader/coordinator.lua
-- One coordinator thread per load. It reads the file, finds the track
-- chunks, runs a pool of worker threads through these stages, and streams
-- the results back to the main thread over statusCh:
--   reading    -> file into memory (one copy, shared with every worker)
--   parsing    -> every track parsed in parallel (largest tracks first)
--   converting -> global tempo map built, ticks -> seconds in parallel
--   merging    -> (only if events were requested) per-track event lists
--                 merged pairwise in parallel into one time-sorted list

local MODULE, source, opts, statusCh, cancelCh = ...

require("love.thread")
require("love.timer")
require("love.system")
require("love.data")

local ffi = require("ffi")
local bit = require("bit")
local common = require(MODULE .. ".common")
local fileio = require(MODULE .. ".fileio")

local DIR = MODULE:gsub("%.", "/")
local CANCELLED = {}

local startTime = love.timer.getTime()
local jobCh = love.thread.newChannel()
local resultCh = love.thread.newChannel()
local workers = {}

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------

local lastSent = -1
local function progress(stage, fraction, force)
    local now = love.timer.getTime()
    if force or now - lastSent >= 1 / 30 then
        lastSent = now
        statusCh:push({ type = "progress", stage = stage, progress = math.min(1, fraction) })
    end
end

local function checkCancel()
    if cancelCh:peek() ~= nil then error(CANCELLED, 0) end
end

-- Waits for `expected` job results. onResult(msg) for each result,
-- onBytes(n) for each worker progress message.
local function collect(expected, onResult, onBytes)
    local got = 0
    while got < expected do
        checkCancel()
        local msg = resultCh:demand(0.1)
        if msg then
            if msg.type == "progress" then
                if onBytes then onBytes(msg.bytes) end
            elseif msg.type == "error" then
                error(msg.message, 0)
            else
                got = got + 1
                onResult(msg)
            end
        else
            for _, w in ipairs(workers) do
                local err = w:getError()
                if err then error("worker thread crashed: " .. err, 0) end
            end
        end
    end
end

local function startWorkers(count)
    for i = 1, count do
        local w = love.thread.newThread(DIR .. "/worker.lua")
        w:start(MODULE, jobCh, resultCh, cancelCh)
        workers[i] = w
    end
end

local function stopWorkers()
    jobCh:clear()
    for _ = 1, #workers do jobCh:push({ type = "quit" }) end
    for _, w in ipairs(workers) do w:wait() end
end

---------------------------------------------------------------------------
-- header / chunk scanning
---------------------------------------------------------------------------

local function readHeader(data)
    local p = ffi.cast("const uint8_t*", data:getFFIPointer())
    local size = data:getSize()
    local function u32(o) return p[o] * 16777216 + p[o + 1] * 65536 + p[o + 2] * 256 + p[o + 3] end
    local function u16(o) return p[o] * 256 + p[o + 1] end
    local function id(o) return ffi.string(p + o, 4) end

    local hpos = 0
    -- RIFF "RMID" wrapper: the SMF lives in the "data" chunk
    if size >= 12 and id(0) == "RIFF" and id(8) == "RMID" then
        local pos = 12
        hpos = nil
        while pos + 8 <= size do
            local len = p[pos + 4] + p[pos + 5] * 256 + p[pos + 6] * 65536 + p[pos + 7] * 16777216
            if id(pos) == "data" then hpos = pos + 8; break end
            pos = pos + 8 + len + (len % 2)
        end
        if not hpos then error("RIFF MIDI file has no data chunk", 0) end
    end

    if size < hpos + 14 or id(hpos) ~= "MThd" then
        error("not a standard MIDI file (missing MThd header)", 0)
    end

    local hlen = u32(hpos + 4)
    local header = {
        format = u16(hpos + 8),
        declaredTracks = u16(hpos + 10),
        division = u16(hpos + 12),
    }
    if header.division >= 0x8000 then
        local fps = 256 - bit.rshift(header.division, 8)
        local tpf = bit.band(header.division, 0xFF)
        if fps == 29 then fps = 29.97 end
        if tpf == 0 then error("invalid SMPTE time division", 0) end
        header.secondsPerTick = 1 / (fps * tpf)
    else
        if header.division == 0 then error("invalid time division (0 ticks per quarter note)", 0) end
        header.ppq = header.division
    end

    -- Scan every chunk instead of trusting the declared track count:
    -- plenty of black MIDIs have a wrong count in the header.
    local tracks = {}
    local pos = hpos + 8 + hlen
    while pos + 8 <= size do
        local cid, len = id(pos), u32(pos + 4)
        local dataStart = pos + 8
        if dataStart + len > size then len = size - dataStart end -- truncated file
        if cid == "MTrk" then
            tracks[#tracks + 1] = { index = #tracks + 1, offset = dataStart, length = len }
        end
        pos = dataStart + len
    end
    return header, tracks
end

---------------------------------------------------------------------------
-- tempo map
---------------------------------------------------------------------------

local function buildTempoMap(parsed, header)
    local entries, total = {}, 0
    for i = 1, #parsed do
        local t = parsed[i]
        if t.tempoCount > 0 then
            local src = common.cast(common.tempoPtrType, t.tempo)
            for j = 0, t.tempoCount - 1 do
                total = total + 1
                entries[total] = { tick = src[j].tick, uspq = src[j].uspq, seq = total }
            end
            t.tempo:release()
            t.tempo = nil
        end
    end
    if total == 0 then return nil, 0 end

    -- stable order: by tick, then by track order / position within track
    table.sort(entries, function(a, b)
        if a.tick ~= b.tick then return a.tick < b.tick end
        return a.seq < b.seq
    end)

    local data = love.data.newByteData(total * common.TEMPO_SIZE)
    local out = common.cast(common.tempoPtrType, data)
    local ppq = header.ppq or 1
    local sec, prevTick, prevUspq = 0, 0, 500000
    for i = 1, total do
        local e = entries[i]
        sec = sec + (e.tick - prevTick) * prevUspq / (ppq * 1e6)
        local o = out[i - 1]
        o.tick, o.uspq, o.seconds = e.tick, e.uspq, sec
        prevTick, prevUspq = e.tick, e.uspq
    end
    return data, total
end

---------------------------------------------------------------------------
-- main
---------------------------------------------------------------------------

local ownsData = type(source) == "string"

local function run()
    -- reading ------------------------------------------------------------
    progress("reading", 0, true)
    local data, err = fileio.read(source, function(done, size)
        checkCancel()
        progress("reading", done / size)
    end)
    if not data then error(err, 0) end
    progress("reading", 1, true)

    local header, tracks = readHeader(data)
    statusCh:push({ type = "header", trackCount = #tracks, format = header.format,
        division = header.division, fileSize = data:getSize() })

    -- workers ------------------------------------------------------------
    local threads = opts.threads
    if not threads or threads < 1 then
        threads = math.max(1, love.system.getProcessorCount() - 1)
    end
    threads = math.max(1, math.min(threads, #tracks))
    startWorkers(threads)

    -- parsing ------------------------------------------------------------
    local order = {}
    local totalBytes = 0
    for i, t in ipairs(tracks) do
        order[i] = t
        totalBytes = totalBytes + t.length * 2 -- two passes
    end
    table.sort(order, function(a, b) return a.length > b.length end) -- biggest first

    for _, t in ipairs(order) do
        jobCh:push({
            type = "parse", data = data, track = t.index,
            offset = t.offset, length = t.length,
            events = opts.events and true or false,
            lifo = opts.pairing == "lifo",
        })
    end

    local parsed = {}
    local doneBytes = 0
    progress("parsing", 0, true)
    collect(#tracks, function(msg)
        parsed[msg.track] = msg
    end, function(bytes)
        doneBytes = doneBytes + bytes
        progress("parsing", totalBytes > 0 and doneBytes / totalBytes or 1)
    end)
    progress("parsing", 1, true)
    if ownsData then data:release() end
    data = nil

    -- converting ---------------------------------------------------------
    local tempoData, tempoCount = buildTempoMap(parsed, header)

    local totalWork, doneWork = 0, 0
    order = {}
    for i = 1, #tracks do
        local t = parsed[i]
        t.work = t.noteCount + t.eventCount + 1
        totalWork = totalWork + t.work
        order[i] = t
    end
    table.sort(order, function(a, b) return a.work > b.work end)
    for _, t in ipairs(order) do
        jobCh:push({
            type = "convert", track = t.track, endTick = t.endTick,
            notes = t.notes, noteCount = t.noteCount,
            events = t.events, eventCount = t.eventCount,
            tempo = tempoData, tempoCount = tempoCount,
            ppq = header.ppq or 1, secondsPerTick = header.secondsPerTick,
        })
    end

    local noteCount, duration = 0, 0
    local runs = {}
    progress("converting", 0, true)
    collect(#tracks, function(msg)
        local t = parsed[msg.track]
        statusCh:push({
            type = "track", index = msg.track, name = t.name,
            noteCount = msg.noteCount, notes = msg.notes,
            blocks = msg.blocks, blockCount = msg.blockCount or 0,
            endTime = msg.endTime,
        })
        noteCount = noteCount + msg.noteCount
        if msg.endTime > duration then duration = msg.endTime end
        if msg.eventCount > 0 then
            runs[msg.track] = { events = msg.events, count = msg.eventCount }
        end
        parsed[msg.track] = nil
        doneWork = doneWork + t.work
        progress("converting", doneWork / totalWork)
    end)
    progress("converting", 1, true)

    -- merging ------------------------------------------------------------
    local list = {}
    for i = 1, #tracks do
        if runs[i] then list[#list + 1] = runs[i] end
    end
    runs = nil

    local rounds = list[2] and math.ceil(math.log(#list) / math.log(2)) or 0
    local round = 0
    if opts.events then progress("merging", 0, true) end
    while #list > 1 do
        local nextList, pending = {}, 0
        for k = 1, #list - 1, 2 do
            local slot = (k + 1) / 2
            jobCh:push({
                type = "merge", slot = slot,
                a = list[k].events, countA = list[k].count,
                b = list[k + 1].events, countB = list[k + 1].count,
            })
            pending = pending + 1
        end
        if #list % 2 == 1 then nextList[(#list + 1) / 2] = list[#list] end
        list = nil
        collect(pending, function(msg)
            nextList[msg.slot] = { events = msg.events, count = msg.eventCount }
        end)
        list = nextList
        round = round + 1
        progress("merging", round / rounds, true)
    end

    local events = list[1]
    statusCh:push({
        type = "done",
        format = header.format,
        division = header.division,
        ppq = header.ppq,
        secondsPerTick = header.secondsPerTick,
        trackCount = #tracks,
        noteCount = noteCount,
        tempo = tempoData, tempoCount = tempoCount,
        events = events and events.events, eventCount = events and events.count or 0,
        duration = duration,
        loadTime = love.timer.getTime() - startTime,
    })
end

local ok, err = pcall(run)
if not ok then
    if err == CANCELLED then
        statusCh:push({ type = "cancelled" })
    else
        cancelCh:push("abort") -- make busy workers bail out quickly
        statusCh:push({ type = "error", message = tostring(err) })
    end
end
stopWorkers()
