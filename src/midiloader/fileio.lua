-- midiloader/fileio.lua
-- Reads a whole file into a love ByteData. Paths inside LÖVE's virtual
-- filesystem go through love.filesystem; anything else (absolute paths,
-- dropped files, command-line arguments) is read with the C runtime through
-- the FFI, straight into the ByteData, so there is only ever one copy.

local ffi = require("ffi")
require("love.data")
require("love.filesystem")

local fileio = {}

local isWindows = ffi.os == "Windows"

if not pcall(ffi.typeof, "mml_FILE") then
    ffi.cdef [[
        typedef struct mml_FILE mml_FILE;
        size_t fread(void *ptr, size_t size, size_t count, mml_FILE *stream);
        int fclose(mml_FILE *stream);
    ]]
    if isWindows then
        ffi.cdef [[
            mml_FILE *_wfopen(const wchar_t *path, const wchar_t *mode);
            int _fseeki64(mml_FILE *stream, int64_t offset, int origin);
            int64_t _ftelli64(mml_FILE *stream);
            int MultiByteToWideChar(unsigned int cp, unsigned long flags,
                                    const char *str, int cb, wchar_t *wstr, int cch);
        ]]
    else
        ffi.cdef [[
            mml_FILE *fopen(const char *path, const char *mode);
            int fseeko(mml_FILE *stream, int64_t offset, int whence);
            int64_t ftello(mml_FILE *stream);
        ]]
    end
end

local C = ffi.C
local SEEK_SET, SEEK_END = 0, 2

local function toWide(s)
    local CP_UTF8 = 65001
    local n = C.MultiByteToWideChar(CP_UTF8, 0, s, #s + 1, nil, 0)
    if n <= 0 then return nil end
    local buf = ffi.new("wchar_t[?]", n)
    C.MultiByteToWideChar(CP_UTF8, 0, s, #s + 1, buf, n)
    return buf
end

local function openNative(path)
    if isWindows then
        local wpath, wmode = toWide(path), toWide("rb")
        if not wpath then return nil end
        return C._wfopen(wpath, wmode)
    end
    return C.fopen(path, "rb")
end

local function seek(f, off, whence)
    if isWindows then return C._fseeki64(f, off, whence) end
    return C.fseeko(f, off, whence)
end

local function tell(f)
    if isWindows then return tonumber(C._ftelli64(f)) end
    return tonumber(C.ftello(f))
end

-- progress(bytesRead, totalBytes) is called periodically (may be nil).
local function readNative(path, progress)
    local f = openNative(path)
    if f == nil then
        return nil, "could not open file: " .. tostring(path)
    end
    local ok, result, err = pcall(function()
        if seek(f, 0, SEEK_END) ~= 0 then error("could not seek in file") end
        local size = tell(f)
        if not size or size < 0 then error("could not determine file size") end
        if seek(f, 0, SEEK_SET) ~= 0 then error("could not seek in file") end
        if size == 0 then error("file is empty") end

        local data = love.data.newByteData(size)
        local ptr = ffi.cast("uint8_t*", data:getFFIPointer())
        local CHUNK = 16 * 1024 * 1024
        local done = 0
        while done < size do
            local want = math.min(CHUNK, size - done)
            local got = tonumber(C.fread(ptr + done, 1, want, f))
            if got <= 0 then error("read error after " .. done .. " bytes") end
            done = done + got
            if progress then progress(done, size) end
        end
        return data
    end)
    C.fclose(f)
    if not ok then return nil, result end
    return result, err
end

-- source: a path string (LÖVE filesystem path or native path) or a love Data.
function fileio.read(source, progress)
    if type(source) ~= "string" then
        -- Already a Data object (FileData, ByteData, ...).
        return source
    end
    local info = love.filesystem.getInfo(source, "file")
    if info then
        local data, err = love.filesystem.newFileData(source)
        if not data then return nil, err end
        if progress then progress(data:getSize(), data:getSize()) end
        return data
    end
    return readNative(source, progress)
end

return fileio
