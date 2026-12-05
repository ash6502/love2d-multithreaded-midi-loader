-- midiloader: multithreaded MIDI loader for LÖVE 11.3+ (LuaJIT)
-- Built for Black MIDI: notes are stored in packed FFI arrays (12 bytes per
-- note) that are filled by a pool of worker threads, never as Lua tables.
--
--   local MidiLoader = require("midiloader")
--   local job = MidiLoader.load("song.mid", { events = true })
--   -- every frame:  MidiLoader.update()
--   -- when job:isDone(): local midi = job:getResult()
--
-- See docs/API.md for the full reference.

local MODULE = (...):gsub("%.init$", "")
local DIR = MODULE:gsub("%.", "/")

local ffi = require("ffi")
local bit = require("bit")
local common = require(MODULE .. ".common")

local floor, max, min = math.floor, math.max, math.min
local band, rshift = bit.band, bit.rshift

local MidiLoader = {
    _VERSION = "1.0.0",
    BLOCK_SIZE = common.BLOCK_SIZE,
    FLAG_UNTERMINATED = common.FLAG_UNTERMINATED,
}

-- Rough share of total load time per stage; used for getProgress().
local STAGES = {
    { name = "reading", weight = 0.10 },
    { name = "parsing", weight = 0.55 },
    { name = "converting", weight = 0.20 },
    { name = "merging", weight = 0.15 },
}
local STAGE_INDEX = {}
for i, s in ipairs(STAGES) do STAGE_INDEX[s.name] = i end

---------------------------------------------------------------------------
-- Midi (the loaded result)
---------------------------------------------------------------------------

local Midi = {}
Midi.__index = Midi
MidiLoader.Midi = Midi

local function newMidi()
    return setmetatable({ tracks = {}, trackCount = 0, noteCount = 0, eventCount = 0,
        tempoCount = 0, duration = 0, _released = false }, Midi)
end

-- First/last (exclusive) 0-based note indices of track `ti` that may be
-- visible in the time window [t0, t1]. Every note in the range starts at or
-- before t1; notes before the range are guaranteed to end at or before t0.
-- A few notes inside the range may still end before t0: check note.finish.
function Midi:getVisibleRange(ti, t0, t1)
    local tr = self.tracks[ti]
    local n = tr.noteCount
    if n == 0 then return 0, 0 end
    local b = common.firstBlockEndingAfter(tr.blocks, tr.blockCount, t0)
    local first = b * common.BLOCK_SIZE
    if first >= n then return n, n end
    local last = common.upperBoundStart(tr.notes, n, t1)
    if last < first then last = first end
    return first, last
end

-- Calls fn(note, trackIndex) for every note overlapping [t0, t1], track by
-- track, each track in start order. `note` is an mml_note cdata reference:
-- note.start, note.finish, note.key, note.channel, note.velocity, note.flags.
-- Do not keep `note` around after the callback returns.
function Midi:forEachNote(t0, t1, fn)
    for ti = 1, self.trackCount do
        local notes = self.tracks[ti].notes
        local first, last = self:getVisibleRange(ti, t0, t1)
        for i = first, last - 1 do
            local note = notes[i]
            if note.finish >= t0 then fn(note, ti) end
        end
    end
end

-- Number of notes whose start lies in [t0, t1).
-- countNotes(0, t) = notes played so far; countNotes(t - 1, t) = NPS.
function Midi:countNotes(t0, t1)
    local total = 0
    for ti = 1, self.trackCount do
        local tr = self.tracks[ti]
        if tr.noteCount > 0 then
            total = total + common.lowerBoundStart(tr.notes, tr.noteCount, t1)
                - common.lowerBoundStart(tr.notes, tr.noteCount, t0)
        end
    end
    return total
end

-- Number of notes sounding at time t (start <= t < finish): polyphony.
function Midi:countActiveNotes(t)
    local total = 0
    for ti = 1, self.trackCount do
        local notes = self.tracks[ti].notes
        local first, last = self:getVisibleRange(ti, t, t)
        for i = first, last - 1 do
            if notes[i].finish > t then total = total + 1 end
        end
    end
    return total
end

-- Unpacked copy of one note (0-based index). Convenient, not fast.
function Midi:getNote(ti, i)
    local note = self.tracks[ti].notes[i]
    return note.start, note.finish, note.key, note.channel, note.velocity, note.flags
end

-- Tempo helpers ----------------------------------------------------------

local function tempoIndexAtSeconds(self, t)
    local tempo, n = self.tempos, self.tempoCount
    local lo, hi = 0, n -- first index with seconds > t
    while lo < hi do
        local mid = floor((lo + hi) / 2)
        if tempo[mid].seconds > t then hi = mid else lo = mid + 1 end
    end
    return lo - 1
end

local function tempoIndexAtTick(self, tick)
    local tempo, n = self.tempos, self.tempoCount
    local lo, hi = 0, n
    while lo < hi do
        local mid = floor((lo + hi) / 2)
        if tempo[mid].tick > tick then hi = mid else lo = mid + 1 end
    end
    return lo - 1
end

function Midi:tickToSeconds(tick)
    if self.secondsPerTick then return tick * self.secondsPerTick end
    local j = tempoIndexAtTick(self, tick)
    if j < 0 then return tick * 500000 / (self.ppq * 1e6) end
    local tp = self.tempos[j]
    return tp.seconds + (tick - tp.tick) * tp.uspq / (self.ppq * 1e6)
end

function Midi:secondsToTick(t)
    if self.secondsPerTick then return t / self.secondsPerTick end
    local j = tempoIndexAtSeconds(self, t)
    if j < 0 then return t * self.ppq * 1e6 / 500000 end
    local tp = self.tempos[j]
    return tp.tick + (t - tp.seconds) * self.ppq * 1e6 / tp.uspq
end

-- Tempo in BPM at time t (seconds).
function Midi:getTempoAt(t)
    if self.secondsPerTick then return nil end
    local j = tempoIndexAtSeconds(self, t)
    if j < 0 then return 120 end
    return 60e6 / self.tempos[j].uspq
end

-- Event cursor -----------------------------------------------------------

local EventCursor = {}
EventCursor.__index = EventCursor
MidiLoader.EventCursor = EventCursor

-- A cursor walks a time-sorted event list. Works in any thread: pass the
-- ByteData (midi.eventData) and count (midi.eventCount) through a Channel,
-- require the library there and call MidiLoader.newEventCursor.
function MidiLoader.newEventCursor(eventData, eventCount, t)
    local c = setmetatable({ eventData = eventData, events = common.cast(common.eventPtrType, eventData),
        count = eventData and eventCount or 0, index = 0, time = -math.huge }, EventCursor)
    c:seek(t or -math.huge)
    return c
end

-- Requires the file to have been loaded with { events = true }.
function Midi:newEventCursor(t)
    assert(self.hasEvents,
        "this MIDI was loaded without events; pass { events = true } to MidiLoader.load")
    local c = MidiLoader.newEventCursor(self.eventData, self.eventCount, t)
    c.midi = self
    return c
end

-- Moves the cursor so the next event delivered is the first at time >= t.
function EventCursor:seek(t)
    self.time = t
    self.index = self.count > 0 and common.lowerBoundEvent(self.events, self.count, t) or 0
end

-- Delivers every event with time <= t (in order) to fn(msg, time) and
-- returns how many were delivered. msg is the packed short message
-- (status | data1 << 8 | data2 << 16), ready for KDMAPI's SendDirectData.
function EventCursor:advance(t, fn)
    local first, last = self:advanceRange(t)
    local events = self.events
    for i = first, last - 1 do
        local e = events[i]
        fn(e.msg, e.time)
    end
    return last - first
end

-- Like advance, but returns the 0-based range [first, last) of
-- cursor.events instead of calling a function: the fastest way to drain.
function EventCursor:advanceRange(t)
    local events, n = self.events, self.count
    local first, i = self.index, self.index
    while i < n and events[i].time <= t do i = i + 1 end
    self.index = i
    self.time = t
    return first, i
end

function EventCursor:isFinished()
    return self.index >= self.count
end

-- Releasing --------------------------------------------------------------

-- Frees all memory right away instead of waiting for the garbage collector.
-- The Midi object (and every pointer taken from it) is unusable afterwards.
function Midi:release()
    if self._released then return end
    self._released = true
    for _, tr in ipairs(self.tracks) do
        if tr.noteData then tr.noteData:release() end
        if tr.blockData then tr.blockData:release() end
        tr.notes, tr.blocks, tr.noteData, tr.blockData = nil, nil, nil, nil
    end
    if self.eventData then self.eventData:release() end
    if self.tempoData then self.tempoData:release() end
    self.events, self.tempos, self.eventData, self.tempoData = nil, nil, nil, nil
end

---------------------------------------------------------------------------
-- Job (an in-flight load)
---------------------------------------------------------------------------

local Job = {}
Job.__index = Job
MidiLoader.Job = Job

local activeJobs = {}

local function finish(job, ok, value)
    job.done = true
    activeJobs[job] = nil
    if ok then
        job.result = value
        job.stage, job.stageProgress, job.progress = "done", 1, 1
        if job.onComplete then job.onComplete(value, job) end
    else
        job.error = value
        if job.onError then job.onError(value, job) end
    end
end

local function handleMessage(job, msg)
    local midi = job.midi
    local kind = msg.type
    if kind == "progress" then
        job.stage, job.stageProgress = msg.stage, msg.progress
        local idx = STAGE_INDEX[msg.stage]
        local before, total = 0, 0
        for i, s in ipairs(STAGES) do
            if s.name ~= "merging" or job.options.events then
                total = total + s.weight
                if i < idx then before = before + s.weight end
            end
        end
        job.progress = min(1, (before + STAGES[idx].weight * msg.progress) / total)
        if job.onProgress then job.onProgress(job.progress, job.stage, job.stageProgress, job) end
    elseif kind == "header" then
        midi.trackCount = msg.trackCount
        midi.format = msg.format
        midi.division = msg.division
        midi.fileSize = msg.fileSize
    elseif kind == "track" then
        local tr = {
            index = msg.index,
            name = msg.name,
            noteCount = msg.noteCount,
            blockCount = msg.blockCount,
            duration = msg.endTime,
            noteData = msg.notes,
            blockData = msg.blocks,
        }
        tr.notes = common.cast(common.notePtrType, msg.notes)
        tr.blocks = common.cast(common.floatPtrType, msg.blocks)
        midi.tracks[msg.index] = tr
    elseif kind == "done" then
        midi.format = msg.format
        midi.division = msg.division
        midi.ppq = msg.ppq
        midi.secondsPerTick = msg.secondsPerTick
        midi.trackCount = msg.trackCount
        midi.noteCount = msg.noteCount
        midi.eventCount = msg.eventCount
        midi.hasEvents = job.options.events and true or false
        midi.tempoCount = msg.tempoCount
        midi.duration = msg.duration
        midi.loadTime = msg.loadTime
        midi.tempoData = msg.tempo
        midi.tempos = common.cast(common.tempoPtrType, msg.tempo)
        midi.eventData = msg.events
        midi.events = common.cast(common.eventPtrType, msg.events)
        finish(job, true, midi)
    elseif kind == "error" then
        finish(job, false, msg.message)
    elseif kind == "cancelled" then
        finish(job, false, "cancelled")
    end
end

-- Processes pending messages from the loader threads. Fires callbacks.
-- Returns true once the job has finished (successfully or not).
function Job:update()
    if self.done then return true end
    while true do
        local msg = self._status:pop()
        if not msg then break end
        handleMessage(self, msg)
        if self.done then return true end
    end
    local err = self._thread:getError()
    if err then finish(self, false, "loader thread crashed: " .. err) end
    return self.done
end

-- Blocks until the job has finished. Returns midi, or nil and an error.
function Job:wait()
    while not self.done do
        local msg = self._status:demand(0.1)
        if msg then
            handleMessage(self, msg)
        else
            self:update()
        end
    end
    return self:getResult()
end

function Job:isDone() return self.done end

-- overall (0..1), stage name, stage progress (0..1)
function Job:getProgress() return self.progress, self.stage, self.stageProgress end

-- midi, or nil and an error message ("cancelled" if cancelled).
function Job:getResult()
    if self.result then return self.result end
    return nil, self.error
end

function Job:getError() return self.error end

-- Asks the loader to stop. The job finishes with the error "cancelled"
-- shortly afterwards (keep calling update()).
function Job:cancel()
    if not self.done then self._cancel:push(true) end
end

---------------------------------------------------------------------------
-- module functions
---------------------------------------------------------------------------

-- Starts loading `source` in the background and returns a Job.
--   source: a path (inside LÖVE's filesystem, or an absolute/relative OS path),
--           a DroppedFile / File (from love.filedropped), or a love Data object.
--   options (all optional):
--     threads    = number of worker threads (default: CPU cores - 1)
--     events     = true to also build the merged, time-sorted event list
--                  for synth playback (default false; costs 8 bytes/event)
--     pairing    = "fifo" (default) or "lifo": which held note a note-off ends
--     onProgress = function(progress, stage, stageProgress, job)
--     onComplete = function(midi, job)
--     onError    = function(message, job)
function MidiLoader.load(source, options)
    options = options or {}
    if type(source) == "userdata" and source.typeOf and source:typeOf("File") then
        source = source:getFilename()
    end
    assert(type(source) == "string" or (type(source) == "userdata" and source.typeOf and source:typeOf("Data")),
        "MidiLoader.load: source must be a path, a File/DroppedFile or a Data object")

    local job = setmetatable({
        options = options,
        onProgress = options.onProgress,
        onComplete = options.onComplete,
        onError = options.onError,
        done = false,
        progress = 0, stage = "reading", stageProgress = 0,
        midi = newMidi(),
        _status = love.thread.newChannel(),
        _cancel = love.thread.newChannel(),
        _thread = love.thread.newThread(DIR .. "/coordinator.lua"),
    }, Job)
    job.midi.source = type(source) == "string" and source or nil

    -- only flat values may cross a thread boundary
    local threadOpts = {
        threads = options.threads,
        events = options.events and true or false,
        pairing = options.pairing or "fifo",
    }
    job._thread:start(MODULE, source, threadOpts, job._status, job._cancel)
    activeJobs[job] = true
    return job
end

-- Loads on worker threads but blocks the caller until done.
-- Returns midi, or nil and an error message.
function MidiLoader.loadSync(source, options)
    return MidiLoader.load(source, options):wait()
end

-- Updates every active job. Call once per frame (e.g. from love.update).
function MidiLoader.update()
    for job in pairs(activeJobs) do job:update() end
end

-- Splits a packed event message into status, data1, data2.
function MidiLoader.unpackMessage(msg)
    return band(msg, 0xFF), band(rshift(msg, 8), 0xFF), band(rshift(msg, 16), 0xFF)
end

return MidiLoader
