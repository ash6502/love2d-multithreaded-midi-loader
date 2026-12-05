-- Example Black MIDI player built on midiloader.
--
--   love . path/to/song.mid        (or drag and drop a .mid onto the window)
--
--   love . --audio path/to/song.mid  (audio through KDMAPI / OmniMIDI)
--
-- Space play/pause · Left/Right seek 5 s · Up/Down zoom · +/- speed
-- R restart · Esc cancel loading / quit
--
-- Notes are drawn as one dynamic Mesh whose vertices are written straight
-- into a ByteData through the FFI, so millions of notes per frame are fine.
-- With --audio, events go to a KDMAPI synth on its own thread (synth.lua).

local ffi = require("ffi")
local MidiLoader = require("src.midiloader")
local Synth = require("synth")

local MAX_QUADS = 1000000 -- notes drawn per frame at most
local MIN_QUADS = 65536   -- starting buffer size; doubles when a frame needs more

ffi.cdef [[
    typedef struct { float x, y; uint8_t r, g, b, a; } demo_vertex;
]]

---------------------------------------------------------------------------
-- state
---------------------------------------------------------------------------

local job, midi            -- current load job / loaded midi
local fileName = nil
local playTime, playing, speed, zoom = 0, false, 1, 3
local synth, synthError    -- Synth (audio thread) when started with --audio
local stats = { drawn = 0, poly = 0, capped = false }

-- render buffers (capacity = quads the current mesh can hold)
local mesh, vertexData, verts, capacity
local allocateMesh
local keyX = ffi.new("float[128]")
local keyW = ffi.new("float[128]")
local keyIsBlack = ffi.new("uint8_t[128]")
local keyColor = ffi.new("int32_t[128]") -- palette index of the topmost active note, -1 if none
local palette                         -- uint8_t[(tracks*16) * 3]
local paletteSize = 0
local W, H, noteBottom = 0, 0, 0

---------------------------------------------------------------------------
-- layout and colors
---------------------------------------------------------------------------

local BLACK_KEYS = { [1] = true, [3] = true, [6] = true, [8] = true, [10] = true }

local function layout()
    W, H = love.graphics.getDimensions()
    noteBottom = math.floor(H * 0.86)
    local whiteCount = 0
    for k = 0, 127 do
        if not BLACK_KEYS[k % 12] then whiteCount = whiteCount + 1 end
    end
    local ww = W / whiteCount
    local white = 0
    for k = 0, 127 do
        if BLACK_KEYS[k % 12] then
            keyIsBlack[k] = 1
            keyW[k] = ww * 0.6
            keyX[k] = white * ww - ww * 0.3
        else
            keyIsBlack[k] = 0
            keyW[k] = ww
            keyX[k] = white * ww
            white = white + 1
        end
    end
end

local function hsv(h, s, v)
    local i = math.floor(h * 6)
    local f = h * 6 - i
    local p, q, t = v * (1 - s), v * (1 - f * s), v * (1 - (1 - f) * s)
    local c = ({ { v, t, p }, { q, v, p }, { p, v, t }, { p, q, v }, { t, p, v }, { v, p, q } })[i % 6 + 1]
    return c[1], c[2], c[3]
end

-- one color per (track, channel), the classic black MIDI scheme
local function buildPalette(trackCount)
    paletteSize = trackCount * 16
    palette = ffi.new("uint8_t[?]", paletteSize * 3)
    for i = 0, paletteSize - 1 do
        local r, g, b = hsv((i * 0.61803398875) % 1, 0.75, 1)
        palette[i * 3], palette[i * 3 + 1], palette[i * 3 + 2] = r * 255, g * 255, b * 255
    end
end

---------------------------------------------------------------------------
-- loading
---------------------------------------------------------------------------

local function startLoad(source)
    if job and not job:isDone() then job:cancel() end
    if synth then synth:setMidi(nil) end
    -- release() only drops this thread's reference: the audio thread keeps
    -- the event data alive until it has processed setMidi(nil)
    if midi then midi:release() end
    midi = nil
    fileName = type(source) == "string" and source or source:getFilename()
    fileName = fileName:match("[^/\\]+$") or fileName

    job = MidiLoader.load(source, {
        events = synth ~= nil, -- the merged event list is only needed for audio
        onComplete = function(result)
            midi = result
            buildPalette(midi.trackCount)
            playTime, playing = -1, true
            if synth then
                synth:setMidi(midi)
                synth:play(playTime, speed, true)
            end
            print(("loaded %s: %d notes, %d tracks in %.2fs"):format(
                fileName, midi.noteCount, midi.trackCount, midi.loadTime))
        end,
        onError = function(message)
            if message ~= "cancelled" then print("load failed: " .. message) end
        end,
    })
end

-- tells the audio thread about play state / time jumps
local function syncSynth(jumped)
    if not synth then return end
    if playing then synth:play(playTime, speed, jumped) else synth:pause(playTime, jumped) end
end

local function seek(t)
    playTime = math.max(-1, midi and math.min(t, midi.duration) or t)
    syncSynth(true)
end

-- (Re)creates the note mesh for `quads` notes. The buffer is kept only as
-- big as needed: uploading into a huge stream buffer costs time every frame
-- even when only a few notes are on screen.
function allocateMesh(quads)
    if mesh then mesh:release(); vertexData:release() end
    capacity = quads
    vertexData = love.data.newByteData(quads * 4 * ffi.sizeof("demo_vertex"))
    verts = ffi.cast("demo_vertex*", vertexData:getFFIPointer())
    mesh = love.graphics.newMesh({
        { "VertexPosition", "float", 2 },
        { "VertexColor", "byte", 4 },
    }, quads * 4, "triangles", "stream")

    -- two triangles per quad
    local indexData = love.data.newByteData(quads * 6 * 4)
    local idx = ffi.cast("uint32_t*", indexData:getFFIPointer())
    for q = 0, quads - 1 do
        local v, i = q * 4, q * 6
        -- raw Data vertex maps are 0-based (table vertex maps are 1-based)
        idx[i], idx[i + 1], idx[i + 2] = v, v + 1, v + 2
        idx[i + 3], idx[i + 4], idx[i + 5] = v, v + 2, v + 3
    end
    mesh:setVertexMap(indexData, "uint32")
    indexData:release()
end

---------------------------------------------------------------------------
-- LÖVE callbacks
---------------------------------------------------------------------------

function love.load(args)
    love.graphics.setBackgroundColor(0.06, 0.06, 0.08)
    layout()

    allocateMesh(MIN_QUADS)
    local file
    for _, a in ipairs(args or {}) do
        if a == "--audio" then
            synth, synthError = Synth.start("src.midiloader")
            if not synth then print("audio disabled: " .. tostring(synthError)) end
        elseif not a:match("^%-") and not file then
            file = a
        end
    end
    if file then startLoad(file) end
end

function love.resize() layout() end

function love.filedropped(file) startLoad(file) end

function love.quit()
    if synth then synth:stop() end
end

function love.keypressed(key)
    if key == "escape" then
        if job and not job:isDone() then job:cancel() else love.event.quit() end
        return
    end
    if not midi then return end
    if key == "space" then
        playing = not playing
        syncSynth(false)
    elseif key == "left" then seek(playTime - 5)
    elseif key == "right" then seek(playTime + 5)
    elseif key == "up" then zoom = math.max(0.25, zoom / 1.25)
    elseif key == "down" then zoom = math.min(30, zoom * 1.25)
    elseif key == "=" or key == "kp+" then speed = math.min(4, speed + 0.25); syncSynth(false)
    elseif key == "-" or key == "kp-" then speed = math.max(0.25, speed - 0.25); syncSynth(false)
    elseif key == "r" then seek(-1)
    end
end

function love.update(dt)
    MidiLoader.update() -- pumps every load job, fires onProgress/onComplete/onError

    if not midi then return end
    if playing then
        playTime = playTime + dt * speed
        if playTime > midi.duration + 1 then
            playing = false
            syncSynth(false)
        end
    end
end

---------------------------------------------------------------------------
-- drawing
---------------------------------------------------------------------------

-- Writes one note quad (gradient from left to right) at vertex offset v.
local function putQuad(v, x, w, yTop, yBot, r, g, b)
    local dr, dg, db = r * 0.55, g * 0.55, b * 0.55
    local p = verts + v
    p[0].x, p[0].y, p[0].r, p[0].g, p[0].b, p[0].a = x, yTop, dr, dg, db, 255
    p[1].x, p[1].y, p[1].r, p[1].g, p[1].b, p[1].a = x + w, yTop, r, g, b, 255
    p[2].x, p[2].y, p[2].r, p[2].g, p[2].b, p[2].a = x + w, yBot, r, g, b, 255
    p[3].x, p[3].y, p[3].r, p[3].g, p[3].b, p[3].a = x, yBot, dr, dg, db, 255
end

-- Fills the vertex buffer: white-key notes from the front, black-key notes
-- from the back, so black-key notes can be drawn on top in a second call.
local function buildNotes()
    local t0, t1 = playTime, playTime + zoom
    local scale = noteBottom / zoom
    local white, black = 0, capacity -- next white quad / first black quad
    local poly = 0
    ffi.fill(keyColor, 128 * 4, 0xFF)

    for ti = 1, midi.trackCount do
        local tr = midi.tracks[ti]
        if tr.noteCount > 0 and white < black then
            local notes = tr.notes
            local first, last = midi:getVisibleRange(ti, t0, t1)
            local colBase = (ti - 1) * 16
            for i = first, last - 1 do
                local n = notes[i]
                local f = n.finish
                if f >= t0 then
                    if white >= black then break end
                    local s, k = n.start, n.key
                    local yBot = noteBottom - (s - t0) * scale
                    local yTop = noteBottom - (f - t0) * scale
                    if yBot - yTop < 1 then yTop = yBot - 1 end
                    if yTop < 0 then yTop = 0 end
                    if yBot > noteBottom then yBot = noteBottom end
                    local c = (colBase + n.channel) * 3
                    local quad
                    if keyIsBlack[k] == 1 then
                        black = black - 1; quad = black
                    else
                        quad = white; white = white + 1
                    end
                    putQuad(quad * 4, keyX[k], keyW[k], yTop, yBot, palette[c], palette[c + 1], palette[c + 2])
                    if s <= t0 then
                        poly = poly + 1
                        keyColor[k] = c
                    end
                end
            end
        end
    end
    stats.capped = white >= black
    stats.drawn = white + (capacity - black)
    stats.poly = poly
    return white, black
end

local function uploadAndDraw(firstQuad, count)
    if count <= 0 then return end
    local size = ffi.sizeof("demo_vertex") * 4
    local view = love.data.newDataView(vertexData, firstQuad * size, count * size)
    mesh:setVertices(view, firstQuad * 4 + 1)
    view:release()
    mesh:setDrawRange(firstQuad * 6 + 1, count * 6)
    love.graphics.draw(mesh)
end

local function drawKeyboard()
    local top = noteBottom
    local h = H - top
    love.graphics.setColor(0.25, 0.25, 0.3)
    love.graphics.rectangle("fill", 0, top - 3, W, 3)
    for pass = 0, 1 do -- white keys first, black keys on top
        for k = 0, 127 do
            if keyIsBlack[k] == pass then
                local c = keyColor[k]
                if c >= 0 then
                    love.graphics.setColor(palette[c] / 255, palette[c + 1] / 255, palette[c + 2] / 255)
                elseif pass == 0 then
                    love.graphics.setColor(0.95, 0.95, 0.95)
                else
                    love.graphics.setColor(0.08, 0.08, 0.08)
                end
                local kh = pass == 0 and h or h * 0.62
                love.graphics.rectangle("fill", keyX[k], top, keyW[k], kh)
                if pass == 0 then
                    love.graphics.setColor(0.3, 0.3, 0.3)
                    love.graphics.rectangle("line", keyX[k] + 0.5, top + 0.5, keyW[k] - 1, kh - 1)
                end
            end
        end
    end
end

local function shadowPrint(text, x, y)
    love.graphics.setColor(0, 0, 0, 0.8)
    love.graphics.print(text, x + 1, y + 1)
    love.graphics.setColor(1, 1, 1)
    love.graphics.print(text, x, y)
end

local function drawLoading()
    local p, stage, sp = job:getProgress()
    local bw, bh = W * 0.6, 18
    local x, y = (W - bw) / 2, H / 2
    love.graphics.setColor(0.2, 0.2, 0.25)
    love.graphics.rectangle("fill", x, y, bw, bh)
    love.graphics.setColor(0.4, 0.7, 1)
    love.graphics.rectangle("fill", x, y, bw * p, bh)
    shadowPrint(("Loading %s - %s %d%%  (overall %d%%)   Esc to cancel"):format(
        fileName, stage, sp * 100, p * 100), x, y - 22)
end

function love.draw()
    if not midi then
        if job and not job:isDone() then
            drawLoading()
        else
            local err = job and job:getError()
            local msg = "Drop a .mid file here, or run:  love . path/to/song.mid"
            if err and err ~= "cancelled" then msg = "Failed to load " .. fileName .. ": " .. err .. "\n\n" .. msg end
            love.graphics.printf(msg, 0, H / 2 - 20, W, "center")
        end
        return
    end

    local white, black = buildNotes()
    love.graphics.setColor(1, 1, 1)
    uploadAndDraw(0, white)
    uploadAndDraw(black, capacity - black)
    drawKeyboard()

    -- ran out of room: grow the buffer for the next frame
    if stats.capped and capacity < MAX_QUADS then
        allocateMesh(math.min(capacity * 2, MAX_QUADS))
    end

    local bpm = midi:getTempoAt(math.max(0, playTime))
    shadowPrint(table.concat({
        ("%s   %s"):format(fileName, playing and "" or "[paused]"),
        ("Time  %.1f / %.1f s   speed %.2fx   window %.2f s"):format(math.max(0, playTime), midi.duration, speed, zoom),
        ("Notes %d / %d   NPS %d   polyphony %d"):format(
            midi:countNotes(-math.huge, playTime), midi.noteCount, midi:countNotes(playTime - 1, playTime), stats.poly),
        ("Drawn %d%s   tracks %d   BPM %s"):format(stats.drawn, (stats.capped and capacity >= MAX_QUADS) and " (capped)" or "",
            midi.trackCount, bpm and ("%.1f"):format(bpm) or "SMPTE"),
        ("Audio %s   FPS %d   loaded in %.2f s"):format(
            synth and "KDMAPI (audio thread)" or (synthError and "off: " .. synthError or "off (start with --audio)"),
            love.timer.getFPS(), midi.loadTime),
    }, "\n"), 10, 10)

    if job and not job:isDone() then drawLoading() end
end
