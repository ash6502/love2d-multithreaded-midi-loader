-- midiloader/worker.lua
-- Worker thread. Pulls jobs from a shared channel:
--   parse   : parse one MTrk chunk into note/event/tempo arrays (in ticks)
--   convert : convert one track's ticks into seconds using the tempo map
--   merge   : merge two time-sorted event arrays into one
--   quit    : exit
-- Every job's result is pushed to the result channel. Errors are reported
-- as {type = "error"} messages, never thrown out of the thread.

local MODULE, jobCh, resultCh, cancelCh = ...

require("love.data")
require("love.thread")

local ffi = require("ffi")
local bit = require("bit")
local common = require(MODULE .. ".common")

local band, bor, lshift = bit.band, bit.bor, bit.lshift
local floor, min, max = math.floor, math.min, math.max

local PENDING_TICK = common.PENDING_TICK
local MAX_TICK = common.MAX_TICK
local FLAG_UNTERMINATED = common.FLAG_UNTERMINATED
local BLOCK_SIZE = common.BLOCK_SIZE

local CANCELLED = {} -- unique error value
local REPORT_EVERY = 4 * 1024 * 1024 -- bytes between progress reports

local function checkpoint(bytes)
    if cancelCh:peek() ~= nil then error(CANCELLED, 0) end
    resultCh:push({ type = "progress", bytes = bytes })
end

local function newBuffer(count, size)
    if count <= 0 then return nil end
    return love.data.newByteData(count * size)
end

---------------------------------------------------------------------------
-- parse
---------------------------------------------------------------------------

-- Scans one track. When `out` is nil it only counts; when `out` is given it
-- fills out.notes / out.events / out.tempo. Both passes run the exact same
-- code so the counts from pass one always match pass two.
local function scanTrack(base, pos, stop, wantEvents, lifo, out)
    local tick, running = 0, 0
    local nNotes, nEvents, nTempo = 0, 0, 0
    local name = nil
    local reported = pos
    local nextReport = pos + REPORT_EVERY

    local notes, events, tempo, head, tail, nextp
    if out then
        notes, events, tempo = out.notes, out.events, out.tempo
        head, tail, nextp = out.head, out.tail, out.nextp
    end

    while pos < stop do
        if pos >= nextReport then
            checkpoint(pos - reported)
            reported = pos
            nextReport = pos + REPORT_EVERY
        end

        -- delta time (variable-length quantity)
        local b = base[pos]; pos = pos + 1
        local delta = band(b, 0x7F)
        if b >= 0x80 then
            repeat
                if pos >= stop then delta = -1; break end
                b = base[pos]; pos = pos + 1
                delta = delta * 128 + band(b, 0x7F)
            until b < 0x80
            if delta < 0 then break end
        end
        tick = tick + delta
        if pos >= stop then break end

        -- status byte (with running status)
        local status = base[pos]
        if status >= 0x80 then
            pos = pos + 1
            if status < 0xF0 then running = status end
        else
            status = running
            if status == 0 then break end -- data byte with no running status: corrupt
        end

        if status < 0xF0 then
            -- channel message
            local hi = band(status, 0xF0)
            local d1, d2
            if hi == 0xC0 or hi == 0xD0 then
                if pos >= stop then break end
                d1, d2 = band(base[pos], 0x7F), 0
                pos = pos + 1
            else
                if pos + 2 > stop then break end
                d1, d2 = band(base[pos], 0x7F), band(base[pos + 1], 0x7F)
                pos = pos + 2
            end

            if hi == 0x90 and d2 > 0 then
                if out then
                    local ch = band(status, 0x0F)
                    local k = ch * 128 + d1
                    local n = notes[nNotes]
                    n.startTick = tick < MAX_TICK and tick or MAX_TICK
                    n.endTick = PENDING_TICK
                    n.key, n.channel, n.velocity, n.flags = d1, ch, d2, 0
                    if lifo then
                        nextp[nNotes] = head[k]
                        head[k] = nNotes
                    else
                        nextp[nNotes] = -1
                        local t = tail[k]
                        if t >= 0 then nextp[t] = nNotes else head[k] = nNotes end
                        tail[k] = nNotes
                    end
                end
                nNotes = nNotes + 1
            elseif hi == 0x80 or hi == 0x90 then
                if out then
                    local k = band(status, 0x0F) * 128 + d1
                    local h = head[k]
                    if h >= 0 then
                        notes[h].endTick = tick < MAX_TICK and tick or MAX_TICK
                        local nh = nextp[h]
                        head[k] = nh
                        if nh < 0 then tail[k] = -1 end
                    end
                end
            end

            if wantEvents then
                if out then
                    local e = events[nEvents]
                    e.tick = tick < MAX_TICK and tick or MAX_TICK
                    e.msg = bor(status, lshift(d1, 8), lshift(d2, 16))
                end
                nEvents = nEvents + 1
            end
        elseif status == 0xFF then
            -- meta event: type, length (VLQ), data
            if pos >= stop then break end
            local mtype = base[pos]; pos = pos + 1
            local len = 0
            repeat
                if pos >= stop then len = -1; break end
                b = base[pos]; pos = pos + 1
                len = len * 128 + band(b, 0x7F)
            until b < 0x80
            if len < 0 or pos + len > stop then break end

            if mtype == 0x51 and len >= 3 then
                local uspq = base[pos] * 65536 + base[pos + 1] * 256 + base[pos + 2]
                if uspq > 0 then
                    if out then
                        local t = tempo[nTempo]
                        t.tick, t.uspq, t.seconds = tick, uspq, 0
                    end
                    nTempo = nTempo + 1
                end
            elseif mtype == 0x03 and name == nil and out then
                name = ffi.string(base + pos, min(len, 256))
            end
            pos = pos + len
            if mtype == 0x2F then break end -- end of track
        elseif status == 0xF0 or status == 0xF7 then
            -- sysex: length (VLQ), data
            local len = 0
            repeat
                if pos >= stop then len = -1; break end
                b = base[pos]; pos = pos + 1
                len = len * 128 + band(b, 0x7F)
            until b < 0x80
            if len < 0 then break end
            pos = pos + len
        elseif status == 0xF2 then
            pos = pos + 2
        elseif status == 0xF1 or status == 0xF3 then
            pos = pos + 1
        end
        -- other system messages carry no data bytes
    end

    -- report the rest of the chunk as done even if the track ended early
    return nNotes, nEvents, nTempo, tick, name, stop - reported
end

local function parseJob(job)
    local data = job.data
    local base = ffi.cast("const uint8_t*", data:getFFIPointer())
    local start, stop = job.offset, job.offset + job.length
    local wantEvents, lifo = job.events, job.lifo

    -- pass 1: count, so every array is allocated exactly once
    local nNotes, nEvents, nTempo, _, _, rest = scanTrack(base, start, stop, wantEvents, lifo, nil)
    checkpoint(rest)

    local notesData = newBuffer(nNotes, common.NOTE_SIZE)
    local eventsData = newBuffer(nEvents, common.EVENT_SIZE)
    local tempoData = newBuffer(nTempo, common.TEMPO_SIZE)
    local nextpData = newBuffer(nNotes, 4)

    local out = {
        notes = common.cast(common.notePtrType, notesData),
        events = common.cast(common.eventPtrType, eventsData),
        tempo = common.cast(common.tempoPtrType, tempoData),
        nextp = nextpData and ffi.cast("int32_t*", nextpData:getFFIPointer()),
        head = ffi.new("int32_t[2048]"),
        tail = ffi.new("int32_t[2048]"),
    }
    ffi.fill(out.head, 2048 * 4, 0xFF) -- all -1
    ffi.fill(out.tail, 2048 * 4, 0xFF)

    -- pass 2: fill
    local _, _, _, endTick, name
    _, _, _, endTick, name, rest = scanTrack(base, start, stop, wantEvents, lifo, out)
    checkpoint(rest)

    -- close notes that were never released at the end of the track
    local endT = endTick < MAX_TICK and endTick or MAX_TICK
    local notes, head, nextp = out.notes, out.head, out.nextp
    for k = 0, 2047 do
        local h = head[k]
        while h >= 0 do
            notes[h].endTick = endT
            notes[h].flags = FLAG_UNTERMINATED
            h = nextp[h]
        end
    end
    if nextpData then nextpData:release() end

    return {
        type = "parsed",
        track = job.track,
        name = name,
        endTick = endTick,
        noteCount = nNotes, notes = notesData,
        eventCount = nEvents, events = eventsData,
        tempoCount = nTempo, tempo = tempoData,
    }
end

---------------------------------------------------------------------------
-- convert (ticks -> seconds)
---------------------------------------------------------------------------

local function convertJob(job)
    local nT = job.tempoCount
    local tempo = common.cast(common.tempoPtrType, job.tempo)
    local smpteSpt = job.secondsPerTick -- non-nil for SMPTE time division
    local ppq = job.ppq
    local defaultSpt = 500000 / (ppq * 1e6) -- 120 BPM before the first tempo event

    -- tempo segment j covers ticks >= tempo[j].tick; j = -1 is the default
    local function seg(j, t)
        while j + 1 < nT and tempo[j + 1].tick <= t do
            j = j + 1
            -- gallop: many tempo changes ahead -> binary search instead
            if j + 8 < nT and tempo[j + 8].tick <= t then
                local lo, hi = j + 8, nT - 1
                while lo < hi do
                    local mid = floor((lo + hi + 1) / 2)
                    if tempo[mid].tick <= t then lo = mid else hi = mid - 1 end
                end
                return lo
            end
        end
        return j
    end

    local function toSeconds(j, t)
        if smpteSpt then return t * smpteSpt end
        if j < 0 then return t * defaultSpt end
        local tp = tempo[j]
        return tp.seconds + (t - tp.tick) * tp.uspq / (ppq * 1e6)
    end

    local result = { type = "converted", track = job.track }
    local maxTime = 0

    -- notes: starts are sorted, so the tempo segment only moves forward
    local n = job.noteCount
    if n > 0 then
        local notes = common.cast(common.notePtrType, job.notes)
        local nBlocks = floor((n + BLOCK_SIZE - 1) / BLOCK_SIZE)
        local blocksData = love.data.newByteData(nBlocks * 4)
        local blocks = ffi.cast("float*", blocksData:getFFIPointer())
        local j = -1
        local runMax = -math.huge
        local reportAt = 1048576
        for i = 0, n - 1 do
            local note = notes[i]
            local st, et = note.startTick, note.endTick
            j = seg(j, st)
            local s = toSeconds(j, st)
            local e = toSeconds(seg(j, et), et)
            note.start, note.finish = s, e
            local fe = note.finish -- read back as float so comparisons match
            if fe > runMax then runMax = fe end
            if band(i, BLOCK_SIZE - 1) == BLOCK_SIZE - 1 or i == n - 1 then
                blocks[floor(i / BLOCK_SIZE)] = runMax
            end
            if i == reportAt then
                checkpoint(0)
                reportAt = reportAt + 1048576
            end
        end
        maxTime = max(maxTime, runMax)
        result.blocks, result.blockCount = blocksData, nBlocks
    end
    result.notes, result.noteCount = job.notes, n

    -- events: sorted by tick
    local ne = job.eventCount
    if ne > 0 then
        local events = common.cast(common.eventPtrType, job.events)
        local j = -1
        for i = 0, ne - 1 do
            local e = events[i]
            local t = e.tick
            j = seg(j, t)
            e.time = toSeconds(j, t)
        end
        maxTime = max(maxTime, events[ne - 1].time)
    end
    result.events, result.eventCount = job.events, ne

    result.endTime = max(maxTime, toSeconds(seg(-1, job.endTick), job.endTick))
    return result
end

---------------------------------------------------------------------------
-- merge (two sorted event arrays; ties keep `a` first -> stable by track)
---------------------------------------------------------------------------

local function mergeJob(job)
    local na, nb = job.countA, job.countB
    local A = common.cast(common.eventPtrType, job.a)
    local B = common.cast(common.eventPtrType, job.b)
    local outData = love.data.newByteData((na + nb) * common.EVENT_SIZE)
    local out = ffi.cast("mml_event*", outData:getFFIPointer())
    local i, j, k = 0, 0, 0
    local nextReport = 4194304
    while i < na and j < nb do
        if B[j].time < A[i].time then
            out[k] = B[j]; j = j + 1
        else
            out[k] = A[i]; i = i + 1
        end
        k = k + 1
        if k == nextReport then
            checkpoint(0)
            nextReport = nextReport + 4194304
        end
    end
    if i < na then ffi.copy(out + k, A + i, (na - i) * common.EVENT_SIZE); k = k + na - i end
    if j < nb then ffi.copy(out + k, B + j, (nb - j) * common.EVENT_SIZE); k = k + nb - j end
    job.a:release()
    job.b:release()
    return { type = "merged", slot = job.slot, events = outData, eventCount = k }
end

---------------------------------------------------------------------------

local handlers = { parse = parseJob, convert = convertJob, merge = mergeJob }

while true do
    local job = jobCh:demand()
    if job.type == "quit" then break end
    local handler = handlers[job.type]
    local ok, result = pcall(handler, job)
    if ok then
        resultCh:push(result)
    elseif result ~= CANCELLED then
        resultCh:push({ type = "error", message = "worker (" .. job.type .. "): " .. tostring(result) })
    end
    job = nil
    result = nil
    collectgarbage("step", 0)
end
