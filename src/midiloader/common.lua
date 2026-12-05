-- midiloader/common.lua
-- Shared FFI definitions and helpers. Loaded by the main thread, the
-- coordinator thread and every worker thread (each has its own Lua state).

local ffi = require("ffi")

local common = {}

-- Guard against double cdef if the user loads two copies of the library.
if not pcall(ffi.typeof, "mml_note") then
    ffi.cdef [[
        /* One note. 12 bytes. While a track is being parsed the unions hold
           ticks; after conversion they hold seconds. */
        typedef struct {
            union { float start;  uint32_t startTick; };
            union { float finish; uint32_t endTick;   };
            uint8_t key;       /* 0..127 */
            uint8_t channel;   /* 0..15 */
            uint8_t velocity;  /* 1..127 */
            uint8_t flags;     /* bit 0: note was never released (closed at track end) */
        } mml_note;

        /* One channel message for synth playback. 8 bytes.
           msg is packed exactly like a Windows short MIDI message /
           KDMAPI SendDirectData: status | data1 << 8 | data2 << 16. */
        typedef struct {
            union { float time; uint32_t tick; };
            uint32_t msg;
        } mml_event;

        /* One tempo change. */
        typedef struct {
            double tick;
            double uspq;     /* microseconds per quarter note */
            double seconds;  /* absolute time of this change */
        } mml_tempo;
    ]]
end

common.NOTE_SIZE  = ffi.sizeof("mml_note")
common.EVENT_SIZE = ffi.sizeof("mml_event")
common.TEMPO_SIZE = ffi.sizeof("mml_tempo")

-- Notes are grouped in blocks of BLOCK_SIZE; for every block we store the
-- largest note end time seen so far (a running maximum). That lets a range
-- query skip every note that ended before the window in O(log n).
common.BLOCK_SIZE = 256

common.PENDING_TICK = 0xFFFFFFFF
common.MAX_TICK     = 0xFFFFFFFE

common.FLAG_UNTERMINATED = 1

common.notePtrType  = ffi.typeof("mml_note*")
common.eventPtrType = ffi.typeof("mml_event*")
common.tempoPtrType = ffi.typeof("mml_tempo*")
common.floatPtrType = ffi.typeof("float*")

function common.cast(ptrType, data)
    if data == nil then return nil end
    return ffi.cast(ptrType, data:getFFIPointer())
end

-- First index i in [0, n) with notes[i].start > t (n if none).
function common.upperBoundStart(notes, n, t)
    local lo, hi = 0, n
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if notes[mid].start > t then hi = mid else lo = mid + 1 end
    end
    return lo
end

-- First index i in [0, n) with notes[i].start >= t (n if none).
function common.lowerBoundStart(notes, n, t)
    local lo, hi = 0, n
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if notes[mid].start >= t then hi = mid else lo = mid + 1 end
    end
    return lo
end

-- First block b in [0, nb) with blocks[b] > t (nb if none).
function common.firstBlockEndingAfter(blocks, nb, t)
    local lo, hi = 0, nb
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if blocks[mid] > t then hi = mid else lo = mid + 1 end
    end
    return lo
end

-- First index i in [0, n) with events[i].time > t (n if none).
function common.upperBoundEvent(events, n, t)
    local lo, hi = 0, n
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if events[mid].time > t then hi = mid else lo = mid + 1 end
    end
    return lo
end

-- First index i in [0, n) with events[i].time >= t (n if none).
function common.lowerBoundEvent(events, n, t)
    local lo, hi = 0, n
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if events[mid].time >= t then hi = mid else lo = mid + 1 end
    end
    return lo
end

return common
