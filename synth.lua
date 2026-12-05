-- synth.lua (part of the example player, not of the library)
-- Plays a loaded MIDI through KDMAPI (OmniMIDI and compatible synths) on its
-- own thread. The audio thread owns an event cursor and its own clock, so
-- audio timing does not depend on the frame rate. The main thread only
-- sends play / pause / seek commands.
--
--   local Synth = require("synth")
--   local synth, err = Synth.start("src.midiloader")   -- library module name
--   synth:setMidi(midi)                                  -- needs { events = true }
--   synth:play(time, speed)  synth:pause(time)  synth:stop()

local Synth = {}
Synth.__index = Synth

local THREAD_CODE = [[
local MODULE, libName, cmdCh, replyCh = ...
require("love.timer")
local ffi = require("ffi")
local MidiLoader = require(MODULE)

local ok, lib = pcall(ffi.load, libName)
if not ok then replyCh:push({ ok = false, err = "could not load " .. libName .. ": " .. tostring(lib) }); return end
pcall(ffi.cdef, [=[
    int IsKDMAPIAvailable(void);
    int InitializeKDMAPIStream(void);
    int TerminateKDMAPIStream(void);
    void SendDirectData(unsigned int data);
]=])
if lib.IsKDMAPIAvailable() == 0 or lib.InitializeKDMAPIStream() == 0 then
    replyCh:push({ ok = false, err = "KDMAPI is not available" })
    return
end
replyCh:push({ ok = true })

local function allNotesOff()
    for ch = 0, 15 do lib.SendDirectData(0xB0 + ch + 123 * 256) end
end

local cursor, playing = nil, false
local baseTime, baseClock, speed = 0, 0, 1
local function now() return baseTime + (love.timer.getTime() - baseClock) * speed end

while true do
    local cmd = playing and cmdCh:pop() or cmdCh:demand(0.1)
    while cmd do
        if cmd.type == "midi" then
            allNotesOff()
            cursor = cmd.data and MidiLoader.newEventCursor(cmd.data, cmd.count) or nil
            playing = false
        elseif cmd.type == "play" or cmd.type == "pause" then
            baseTime, baseClock, speed = cmd.time, love.timer.getTime(), cmd.speed or speed
            playing = cmd.type == "play"
            if cursor then
                if cmd.seek then cursor:seek(baseTime) end
                if cmd.seek or not playing then allNotesOff() end
            end
        elseif cmd.type == "stop" then
            allNotesOff()
            lib.TerminateKDMAPIStream()
            return
        end
        cmd = cmdCh:pop()
    end

    if playing and cursor then
        local first, last = cursor:advanceRange(now())
        local events = cursor.events
        for i = first, last - 1 do lib.SendDirectData(events[i].msg) end
        love.timer.sleep(0.001)
    end
end
]]

-- Starts the audio thread. Returns a Synth, or nil and an error message.
-- WARNING: a synth that crashes natively inside InitializeKDMAPIStream takes
-- the whole process down; that cannot be caught from Lua. That is why the
-- example only starts audio when asked to (--audio).
function Synth.start(libraryModule, libName)
    local self = setmetatable({
        cmd = love.thread.newChannel(),
        reply = love.thread.newChannel(),
        thread = love.thread.newThread(THREAD_CODE),
    }, Synth)
    self.thread:start(libraryModule, libName or "OmniMIDI", self.cmd, self.reply)
    local r = self.reply:demand(10)
    if not r then return nil, self.thread:getError() or "synth thread did not answer" end
    if not r.ok then return nil, r.err end
    return self
end

function Synth:setMidi(midi)
    self.cmd:push({ type = "midi", data = midi and midi.eventData, count = midi and midi.eventCount or 0 })
end

-- seek = true when the time jumped (re-positions the cursor, silences notes)
function Synth:play(time, speed, seek)
    self.cmd:push({ type = "play", time = time, speed = speed, seek = seek })
end

function Synth:pause(time, seek)
    self.cmd:push({ type = "pause", time = time, seek = seek })
end

function Synth:stop()
    self.cmd:push({ type = "stop" })
    self.thread:wait()
end

return Synth
