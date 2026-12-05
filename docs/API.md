# midiloader API reference

`midiloader` loads Standard MIDI Files on a pool of LÖVE threads and hands
you the notes as packed FFI arrays. It is built for **Black MIDI**: tens of
millions of notes, thousands of tracks, tempo spam, broken files.

- [Requirements](#requirements)
- [Installation](#installation)
- [Quick start](#quick-start)
- [How it works](#how-it-works)
- [Data layout](#data-layout)
- [Module: `MidiLoader`](#module-midiloader)
- [`Job`: a load in progress](#job-a-load-in-progress)
- [`Midi`: the loaded file](#midi-the-loaded-file)
- [Tracks](#tracks)
- [`EventCursor`: synth playback](#eventcursor-synth-playback)
- [Recipes](#recipes)
- [MIDI parsing behavior](#midi-parsing-behavior)
- [Performance notes](#performance-notes)
- [Limitations](#limitations)

---

## Requirements

- LÖVE **11.3 or newer** (it uses `Data:getFFIPointer`). Tested on 11.5.
- LuaJIT with the FFI, which is what LÖVE ships on desktop. On platforms
  where the JIT is disabled (iOS), it still works, only slower.

## Installation

Copy the `src/midiloader` folder anywhere inside your game and `require` it
by its module path. The library finds its own thread files from that path,
so any location works:

```lua
local MidiLoader = require("src.midiloader")   -- this repository's layout
local MidiLoader = require("lib.midiloader")   -- or wherever you put it
```

## Quick start

### Asynchronous with callbacks (recommended)

```lua
local MidiLoader = require("src.midiloader")
local midi

function love.load()
    MidiLoader.load("song.mid", {
        onProgress = function(progress, stage)
            print(("%s %d%%"):format(stage, progress * 100))
        end,
        onComplete = function(result) midi = result end,
        onError = function(message) print("failed: " .. message) end,
    })
end

function love.update(dt)
    MidiLoader.update() -- pumps every active load; callbacks fire from here
end
```

### Asynchronous with polling

```lua
local job = MidiLoader.load("song.mid")

function love.update(dt)
    if job and job:update() then           -- true once finished
        local midi, err = job:getResult()
        job = nil
    end
end

function love.draw()
    if job then
        local progress, stage = job:getProgress()
        love.graphics.print(("%s %d%%"):format(stage, progress * 100))
    end
end
```

### Blocking

Still uses all worker threads, but the caller waits:

```lua
local midi, err = MidiLoader.loadSync("song.mid")
```

### Reading the notes

```lua
-- notes overlapping the next 3 seconds, the easy way
midi:forEachNote(time, time + 3, function(note, trackIndex)
    -- note.start, note.finish (seconds), note.key, note.channel, note.velocity
end)

-- the fast way: direct FFI access with a range query per track
for ti = 1, midi.trackCount do
    local notes = midi.tracks[ti].notes          -- mml_note* (0-based)
    local first, last = midi:getVisibleRange(ti, time, time + 3)
    for i = first, last - 1 do
        local n = notes[i]
        if n.finish >= time then
            -- draw n
        end
    end
end
```

---

## How it works

```
               ┌──────────── coordinator thread ────────────┐
 load(path) ─► │ read file ─► find MTrk chunks ─► dispatch  │ ─► status channel ─► Job:update()
               └───────────────────┬────────────────────────┘
                     job channel   │   result channel
        ┌──────────────┬───────────┴──┬──────────────┐
     worker 1       worker 2       worker 3   ...  worker N
```

1. **reading**: the coordinator thread reads the whole file into one
   `ByteData` (via the C runtime for OS paths, so there is only one copy).
   All workers share that memory; nothing is copied per thread.
2. **parsing**: every `MTrk` chunk is one job, and the largest tracks are
   queued first. A worker scans its track twice: once to count, so every
   array is allocated exactly once at the right size, and once to fill.
   Note-on/off pairing uses per-key linked lists in a scratch buffer, so it
   is O(1) per event no matter how many notes are stacked on one key.
3. **converting**: tempo events from all tracks are merged into one global
   tempo map. Each track's ticks are then turned into seconds in parallel.
   The same pass builds a small per-track index used by range queries.
4. **merging** (only with `events = true`): each track's channel events are
   merged pairwise in parallel (a merge tree) into one time-sorted list.

Results stream back to the main thread as LÖVE objects over a `Channel`.
The main thread only casts pointers, so it never stalls, however big the
file is.

---

## Data layout

Every array is a plain C array inside a `ByteData`. Indices are
**0-based**, as with any FFI array.

### `mml_note` (12 bytes)

| field      | type      | meaning                                         |
|------------|-----------|-------------------------------------------------|
| `start`    | `float`   | note-on time in seconds                         |
| `finish`   | `float`   | note-off time in seconds (`end` is a Lua keyword) |
| `key`      | `uint8_t` | 0–127                                           |
| `channel`  | `uint8_t` | 0–15                                            |
| `velocity` | `uint8_t` | 1–127                                           |
| `flags`    | `uint8_t` | bit 0 (`MidiLoader.FLAG_UNTERMINATED`): the note never got a note-off and was closed at the end of its track |

Within a track, notes are **sorted by `start`**.

### `mml_event` (8 bytes, only with `events = true`)

| field  | type       | meaning |
|--------|------------|---------|
| `time` | `float`    | seconds |
| `msg`  | `uint32_t` | packed short message: `status | data1 << 8 | data2 << 16` |

`msg` uses exactly the format of Windows `midiOutShortMsg` and KDMAPI
`SendDirectData`, so you can pass it straight to a synth. Events hold every
channel message (note on/off, CC, program change, pitch bend, aftertouch);
meta and SysEx events are not included. The merged list is sorted by time;
events at the same time keep file order (lower track index first).

### `mml_tempo` (24 bytes)

| field     | type     | meaning |
|-----------|----------|---------|
| `tick`    | `double` | tick of the tempo change |
| `uspq`    | `double` | microseconds per quarter note (BPM = 60e6 / uspq) |
| `seconds` | `double` | absolute time of the change |

### Memory use

| what                     | cost                              |
|--------------------------|-----------------------------------|
| notes                    | 12 bytes/note (+ 4 bytes per 256 notes of index) |
| events (`events = true`) | 8 bytes/event, ~16 bytes/note     |
| while loading            | the file itself, plus 4 bytes/note of scratch per track being parsed; with events, the merge briefly holds two copies of the event list |

A 100 million note file therefore needs about 1.2 GB for its notes, or about
2.8 GB if you also load events.

---

## Module: `MidiLoader`

### `MidiLoader.load(source, options) → Job`

Starts loading in the background and returns immediately.

`source` can be:

- a **path string**. If it exists in LÖVE's virtual filesystem (your game
  folder or save folder), it is read from there. Otherwise it is opened as a
  normal OS path, absolute or relative to the working directory. Paths from
  the command line therefore just work. UTF-8 paths work on Windows too.
- a **`File` / `DroppedFile`**, e.g. from `love.filedropped`. Its file name
  is used.
- any **`Data`** object (`FileData`, `ByteData`, ...) that already holds the
  file's bytes. It is not released by the loader.

`options` (all optional):

| option       | default | meaning |
|--------------|---------|---------|
| `threads`    | CPU cores − 1 (min 1) | worker thread count (capped at the track count) |
| `events`     | `false` | also build the merged, time-sorted event list for synth playback |
| `pairing`    | `"fifo"`| when a key is held several times: `"fifo"` ends the oldest note first, `"lifo"` the newest |
| `onProgress` | –       | `function(progress, stage, stageProgress, job)` |
| `onComplete` | –       | `function(midi, job)` |
| `onError`    | –       | `function(message, job)`; `message` is `"cancelled"` after `job:cancel()` |

Callbacks fire from `job:update()` / `MidiLoader.update()` /
`job:wait()`, always on the main thread.

### `MidiLoader.loadSync(source, options) → midi | nil, err`

Same as `load(...):wait()`.

### `MidiLoader.update()`

Updates every active job. Call it once per frame.

### `MidiLoader.newEventCursor(eventData, eventCount, time) → EventCursor`

Creates an event cursor from raw data. This works **in any thread**: send
`midi.eventData` and `midi.eventCount` through a `Channel`, `require` the
library in the thread and call this. See
[audio on its own thread](#play-audio-on-its-own-thread).

### `MidiLoader.unpackMessage(msg) → status, data1, data2`

Splits a packed event message.

### Constants

| name | value |
|------|-------|
| `MidiLoader.BLOCK_SIZE` | 256: notes per range-index block |
| `MidiLoader.FLAG_UNTERMINATED` | 1 |
| `MidiLoader._VERSION` | library version string |

---

## `Job`: a load in progress

| method | returns | |
|--------|---------|---|
| `job:update()` | `boolean` | processes messages from the loader threads and fires callbacks; `true` once finished |
| `job:wait()` | `midi` or `nil, err` | blocks until finished |
| `job:isDone()` | `boolean` | finished, successfully or not |
| `job:getProgress()` | `progress, stage, stageProgress` | `progress` is overall 0–1; `stage` is `"reading"`, `"parsing"`, `"converting"`, `"merging"` or `"done"` |
| `job:getResult()` | `midi` or `nil, err` | |
| `job:getError()` | `string` or `nil` | |
| `job:cancel()` | – | asks the threads to stop; the job then finishes with the error `"cancelled"` (keep calling `update`) |

`job.midi` is filled in progressively. `midi.trackCount` is known as soon
as the header has been read, and `midi.tracks[i]` appears as each track
finishes converting. Do not use it before `onComplete` unless you only need
a preview.

---

## `Midi`: the loaded file

### Fields

| field | |
|-------|---|
| `tracks` | array of [tracks](#tracks), 1-based, in file order (tracks without notes included) |
| `trackCount` | number of `MTrk` chunks |
| `noteCount` | total notes |
| `eventCount` | total events (0 unless loaded with `events = true`) |
| `hasEvents` | whether events were loaded |
| `events` | `mml_event*`: merged, time-sorted, 0-based (or `nil`) |
| `eventData` | the `ByteData` behind `events`, to send to other threads |
| `tempos`, `tempoCount`, `tempoData` | merged tempo map (`mml_tempo*`, 0-based) |
| `duration` | seconds until the last note-off / event / end of track |
| `format` | SMF format 0, 1 or 2 |
| `division` | raw time division from the header |
| `ppq` | ticks per quarter note (`nil` for SMPTE timing) |
| `secondsPerTick` | only for SMPTE timing |
| `fileSize` | bytes |
| `loadTime` | seconds the load took |
| `source` | the path, if loaded from a path |

### Note queries

#### `midi:getVisibleRange(trackIndex, t0, t1) → first, last`

The 0-based half-open range `[first, last)` of `tracks[trackIndex].notes`
that can overlap the window `[t0, t1]`. Every note in the range starts at or
before `t1`. Every note **before** the range ends at or before `t0`. A few
notes **inside** the range may also have ended already, so check
`note.finish >= t0`. Costs O(log n).

This is the function to build a renderer on. See
[draw a piano roll](#draw-a-piano-roll-fast).

#### `midi:forEachNote(t0, t1, fn)`

Calls `fn(note, trackIndex)` for every note overlapping `[t0, t1]`, track by
track, in start order within a track. `note` is a cdata reference: read
fields from it, but don't keep it after the callback returns.

#### `midi:countNotes(t0, t1) → n`

Notes whose `start` lies in `[t0, t1)`. O(tracks · log n).

- notes played so far: `midi:countNotes(-math.huge, time)`
- **NPS** (notes per second): `midi:countNotes(time - 1, time)`

#### `midi:countActiveNotes(t) → n`

Notes sounding at `t` (`start <= t < finish`): the **polyphony**.

#### `midi:getNote(trackIndex, i) → start, finish, key, channel, velocity, flags`

One note (0-based `i`), unpacked. Convenient but slow in loops.

### Time and tempo

| method | |
|--------|---|
| `midi:tickToSeconds(tick)` | |
| `midi:secondsToTick(seconds)` | e.g. for bar lines: bars are every `ppq * 4` ticks in 4/4 |
| `midi:getTempoAt(seconds)` | BPM (`nil` for SMPTE files) |

### `midi:newEventCursor(time) → EventCursor`

Needs `events = true`, otherwise it raises an error.

### `midi:release()`

Frees the memory now instead of waiting for the garbage collector. Every
pointer taken from this `Midi` becomes invalid. Black MIDIs are big, so
release the old file before loading the next one. Another thread holding
`eventData` or `noteData` keeps that memory alive until it lets go of it.

---

## Tracks

`midi.tracks[i]`:

| field | |
|-------|---|
| `index` | track number (1-based, file order) |
| `name` | track name meta event, or `nil` |
| `noteCount` | |
| `notes` | `mml_note*`, 0-based, sorted by start (`nil` if no notes) |
| `noteData` | the `ByteData` behind `notes`, to send to other threads |
| `blocks`, `blockCount`, `blockData` | range-query index: `blocks[b]` is the latest `finish` among notes `0 .. (b+1)*256-1` |
| `duration` | end time of this track in seconds |

---

## `EventCursor`: synth playback

A cursor walks the merged event list forward in time.

| method | |
|--------|---|
| `cursor:advance(t, fn) → count` | calls `fn(msg, time)` for every event up to and including `t` |
| `cursor:advanceRange(t) → first, last` | same, but returns the 0-based range of `cursor.events` instead; the fastest way to drain |
| `cursor:seek(t)` | the next event delivered is the first with `time >= t` (O(log n)) |
| `cursor:isFinished()` | |
| `cursor.events`, `cursor.count`, `cursor.index`, `cursor.time` | raw access |

---

## Recipes

### Load a dropped file

```lua
function love.filedropped(file)
    if midi then midi:release(); midi = nil end
    MidiLoader.load(file, { onComplete = function(m) midi = m end })
end
```

### Show a progress bar

```lua
function love.draw()
    if job and not job:isDone() then
        local p, stage = job:getProgress()
        love.graphics.rectangle("line", 100, 100, 400, 20)
        love.graphics.rectangle("fill", 100, 100, 400 * p, 20)
        love.graphics.print(stage, 100, 80)
    end
end
```

### Draw a piano roll (fast)

Don't call `love.graphics.rectangle` per note: Black MIDIs put hundreds of
thousands of notes on screen. Write the quads straight into a `ByteData`
through the FFI and draw them with one `Mesh`. `main.lua` contains a full,
tested version (dynamic buffer, white/black key layering, key highlights).
This is the core of it:

```lua
local ffi = require("ffi")
ffi.cdef "typedef struct { float x, y; uint8_t r, g, b, a; } vtx;"

local MAX = 200000 -- quads (notes) per frame
local vdata = love.data.newByteData(MAX * 4 * ffi.sizeof("vtx"))
local v = ffi.cast("vtx*", vdata:getFFIPointer())
local mesh = love.graphics.newMesh({ { "VertexPosition", "float", 2 },
    { "VertexColor", "byte", 4 } }, MAX * 4, "triangles", "stream")

-- two triangles per quad, built once. With a Data argument the indices are
-- 0-based (with a table they would be 1-based).
local map = love.data.newByteData(MAX * 6 * 4)
local idx = ffi.cast("uint32_t*", map:getFFIPointer())
for q = 0, MAX - 1 do
    local a, i = q * 4, q * 6
    idx[i], idx[i + 1], idx[i + 2], idx[i + 3], idx[i + 4], idx[i + 5] = a, a + 1, a + 2, a, a + 2, a + 3
end
mesh:setVertexMap(map, "uint32")

local function drawNotes(midi, time, window, keyWidth, height)
    local scale, q = height / window, 0
    for ti = 1, midi.trackCount do
        local notes = midi.tracks[ti].notes
        local first, last = midi:getVisibleRange(ti, time, time + window)
        for i = first, last - 1 do
            local n = notes[i]
            if n.finish >= time and q < MAX then
                local x0, x1 = n.key * keyWidth, (n.key + 1) * keyWidth
                local y0 = height - (n.finish - time) * scale
                local y1 = height - (n.start - time) * scale
                local p = v + q * 4
                p[0].x, p[0].y = x0, y0; p[1].x, p[1].y = x1, y0
                p[2].x, p[2].y = x1, y1; p[3].x, p[3].y = x0, y1
                for k = 0, 3 do p[k].r, p[k].g, p[k].b, p[k].a = 255, 120, 40, 255 end
                q = q + 1
            end
        end
    end
    if q == 0 then return end
    local view = love.data.newDataView(vdata, 0, q * 4 * ffi.sizeof("vtx"))
    mesh:setVertices(view) -- upload only what was written
    view:release()
    mesh:setDrawRange(1, q * 6)
    love.graphics.draw(mesh)
end
```

Keep the vertex buffer only as big as you need. Uploading into a huge
`"stream"` mesh costs time every frame, even when you write only a few
vertices. The example grows its buffer on demand.

### Statistics for an overlay

```lua
local played   = midi:countNotes(-math.huge, time)
local nps      = midi:countNotes(time - 1, time)
local poly     = midi:countActiveNotes(time)
local bpm      = midi:getTempoAt(time)
```

### Send events to a synth

Load with `events = true`, then:

```lua
local cursor = midi:newEventCursor(0)

function love.update(dt)
    time = time + dt
    local first, last = cursor:advanceRange(time)
    for i = first, last - 1 do
        sendShortMessage(cursor.events[i].msg)   -- your synth here
    end
end

-- after a seek: reposition, and silence hanging notes (CC 123 on every channel)
cursor:seek(newTime)
for ch = 0, 15 do sendShortMessage(0xB0 + ch + 123 * 256) end
```

### Play audio on its own thread

For real playback, give the synth its own thread with its own clock, so a
slow frame doesn't delay audio. The audio thread gets the events through a
`Channel` and makes its own cursor:

```lua
-- main thread
cmd:push({ data = midi.eventData, count = midi.eventCount })

-- audio thread
local MidiLoader = require("src.midiloader")
local msg = cmd:demand()
local cursor = MidiLoader.newEventCursor(msg.data, msg.count)
local t0 = love.timer.getTime()
while true do
    local first, last = cursor:advanceRange(love.timer.getTime() - t0)
    for i = first, last - 1 do lib.SendDirectData(cursor.events[i].msg) end
    love.timer.sleep(0.001)
end
```

`synth.lua` in this repository is a complete version for **KDMAPI**
(OmniMIDI and compatible synths) with play, pause, seek and speed control.
Use it, or copy it.

> Some KDMAPI implementations create their own GPU context. Calling
> `InitializeKDMAPIStream` on LÖVE's main thread can then crash the process
> natively (seen with maestro: EGL `BadAccess`). Initialize the synth on its
> own thread, as `synth.lua` does.

### Use the notes in another thread

`track.noteData` is a `ByteData`. Push it through a `Channel`, then in the
other thread `require` the library (for the `mml_note` type) and cast it:

```lua
local ffi = require("ffi")
require("src.midiloader")  -- defines mml_note
local notes = ffi.cast("mml_note*", noteData:getFFIPointer())
```

The memory is shared, not copied. Treat it as read-only.

---

## MIDI parsing behavior

- **Formats 0, 1 and 2** are read the same way: one result track per `MTrk`
  chunk.
- **Every chunk is scanned**; the header's track count is ignored (many
  Black MIDIs get it wrong). Unknown chunks are skipped. RIFF `RMID`
  wrappers are supported.
- **Running status** is supported. Meta and SysEx events don't cancel it,
  matching what most players accept.
- **Note-on with velocity 0** is a note-off.
- **Overlapping notes on the same key and channel** are paired FIFO by
  default (the first note-on is ended by the first note-off), or LIFO with
  `pairing = "lifo"`. A note-off with no matching note is ignored.
- **Notes with no note-off** end at their track's last tick and get
  `FLAG_UNTERMINATED`.
- **Zero-length notes** (on and off on the same tick) are kept; give them a
  minimum height when drawing.
- **Tempo**: tempo events from all tracks form one tempo map, so they don't
  have to be in track 0. At the same tick, the event later in the file wins.
  The default is 120 BPM before the first tempo event. SMPTE time division
  is supported.
- **Corrupt or truncated files**: a chunk length beyond the end of the file
  is clamped. Parsing a track stops at the first impossible event, and
  everything before it is kept. Nothing reads outside the file's memory.
- Times are stored as 32-bit floats: precision is better than 0.07 ms for
  the first 17 minutes and 0.25 ms at one hour, which is plenty for drawing
  and playback. Ticks are limited to 2³² − 2 (over 600 hours at 960 PPQ
  and 120 BPM).

## Performance notes

Measured on an 8-thread Linux machine (LÖVE 11.5) with a generated file of
65 tracks and 12.8 million notes (`tools/genmidi.lua`):

| | time |
|---|---|
| notes, 1 worker thread | 1.25 s |
| notes, 2 worker threads | 0.72 s |
| notes, 4 worker threads | 0.42 s |
| notes, default (7 workers) | 0.40 s |
| notes + events (25.6 M events) | 1.66 s |
| 100 range queries returning 2.7 M notes in total | 0.05 s |

- Parsing runs in parallel **per track**. A file whose notes sit in one
  giant track can't be split up, so it loads at single-thread speed.
- Load `events` only if you play audio: it more than doubles memory and
  adds the merge stage.
- Call `midi:release()` before loading the next file.

## Limitations

- Needs LuaJIT's FFI (all desktop LÖVE builds have it).
- The whole file is in memory while parsing, so files larger than your free
  RAM can't load.
- SysEx and meta events other than tempo and track name are skipped (they
  are not in the event list).
