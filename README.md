# love2d-multithreaded-midi-loader

A multithreaded MIDI loader for [LÖVE](https://love2d.org) that is easy to
interface with, built for **Black MIDI** players.

- **Fast**: tracks are parsed in parallel on a pool of worker threads.
  12.8 million notes load in about 0.4 s on 8 threads.
- **Compact**: notes live in packed FFI arrays (12 bytes per note), not Lua
  tables, so files with tens of millions of notes fit in memory and don't
  strain the garbage collector.
- **Non-blocking**: loading never stalls your game loop. You get progress
  and callbacks, and you can cancel.
- **Ready to render**: times are already in seconds, there is an
  O(log n) "which notes are on screen" query per track, and helpers for
  NPS, polyphony and tempo.
- **Ready to play**: an optional merged, time-sorted event list whose
  messages are already packed for KDMAPI / OmniMIDI `SendDirectData`.
- **Robust**: wrong track counts, running status, stacked notes on one key,
  missing note-offs, truncated or corrupt files, RIFF/RMID, SMPTE timing.

Requires LÖVE 11.3+ (tested on 11.5).

## Quick start

Copy `src/midiloader` into your game, then:

```lua
local MidiLoader = require("src.midiloader")
local midi, time = nil, 0

function love.load()
    MidiLoader.load("song.mid", {
        onComplete = function(result) midi = result end,
        onError = function(message) print(message) end,
    })
end

function love.update(dt)
    MidiLoader.update()            -- pumps loading jobs, fires callbacks
    time = time + dt
end

function love.draw()
    if not midi then return end
    for ti = 1, midi.trackCount do
        local notes = midi.tracks[ti].notes                 -- FFI array, 0-based
        local first, last = midi:getVisibleRange(ti, time, time + 3)
        for i = first, last - 1 do
            local n = notes[i]   -- n.start, n.finish (seconds), n.key, n.channel, n.velocity
            if n.finish >= time then
                -- draw it (see main.lua for a Mesh renderer that handles millions)
            end
        end
    end
    love.graphics.print(("NPS %d"):format(midi:countNotes(time - 1, time)), 10, 10)
end
```

The full reference is in **[docs/API.md](docs/API.md)**.

## Example player

This repository is itself a runnable LÖVE project: a small Black MIDI player.

```sh
love . path/to/song.mid            # or drop a .mid file onto the window
love . --audio path/to/song.mid    # also play through KDMAPI (OmniMIDI)
```

Space play/pause · ←/→ seek · ↑/↓ zoom · +/− speed · R restart · Esc quit

It draws notes with one dynamic `Mesh` filled through the FFI, highlights
keys on a piano, and shows NPS, polyphony, BPM and notes played. With
`--audio` it feeds a KDMAPI synth from its own thread (`synth.lua`).

No Black MIDI at hand? Generate one:

```sh
luajit tools/genmidi.lua test.mid 64 200000   # 64 tracks x 200k notes
```

## Layout

| path | |
|------|---|
| `src/midiloader/init.lua` | public API (main thread) |
| `src/midiloader/coordinator.lua` | per-load thread: reads the file, schedules work |
| `src/midiloader/worker.lua` | worker threads: parse, tick→seconds, event merge |
| `src/midiloader/common.lua` | FFI structs and shared helpers |
| `src/midiloader/fileio.lua` | reads files from LÖVE's filesystem or any OS path |
| `main.lua`, `conf.lua` | example player |
| `synth.lua` | example KDMAPI playback thread |
| `tools/genmidi.lua` | test MIDI generator |
| `docs/API.md` | API documentation |

## License

MIT, see [LICENSE](LICENSE).
