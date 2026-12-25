-- Reads the standard input on a thread of its own, and sends each line to the plugin (DESIGN 36). io.read would wait without end, also for a tool that
-- quits, which waits for its workers; so this waits only a moment at a time, and asks in between whether it should stop.

local ecs = require("ecs")
local ffi = require("ffi")

local SIZE = 65536 -- how much is read at a time, in bytes
local bytes = ffi.new("char[?]", SIZE)

-- waits a moment for input, and gives what came, an empty text when nothing did, or nil at the end of the input
local read

if jit.os == "Windows" then
  ffi.cdef([[
    void *GetStdHandle(uint32_t name);
    uint32_t GetFileType(void *file);
    int PeekNamedPipe(void *pipe, void *buffer, uint32_t size, uint32_t *read, uint32_t *available, uint32_t *left);
    int ReadFile(void *file, void *buffer, uint32_t size, uint32_t *read, void *overlapped);
  ]])

  local STANDARD_INPUT = 0xfffffff6 -- STD_INPUT_HANDLE
  local PIPE = 3 -- FILE_TYPE_PIPE
  local PAUSE = 0.01 -- between two looks at a pipe, in seconds, as Windows cannot wait for one

  local input = ffi.C.GetStdHandle(STANDARD_INPUT)
  local isPipe = ffi.C.GetFileType(input) == PIPE
  local count = ffi.new("uint32_t[1]")

  function read()
    if isPipe then
      -- it fails once the other end is closed and everything is read
      if ffi.C.PeekNamedPipe(input, nil, 0, nil, count, nil) == 0 then
        return nil
      end

      if count[0] == 0 then
        ecs.worker.receive(PAUSE)
        return ""
      end
    end

    local worked = ffi.C.ReadFile(input, bytes, SIZE, count, nil) ~= 0
    return worked and count[0] > 0 and ffi.string(bytes, count[0]) or nil
  end
else
  ffi.cdef([[
    struct pollfd { int fd; short events; short revents; };
    int poll(struct pollfd *files, unsigned long count, int milliseconds);
    intptr_t read(int file, void *buffer, size_t size);
  ]])

  local PAUSE = 200 -- the longest wait before it asks whether to stop, in milliseconds
  local EINTR = 4 -- a signal ended the call, which is made again
  local input = ffi.new("struct pollfd", { fd = 0, events = 1 }) -- POLLIN

  -- what a call gave, or nil when a signal ended it
  local function check(result)
    assert(result >= 0 or ffi.errno() == EINTR, "the standard input cannot be read")
    return result >= 0 and result or nil
  end

  function read()
    if (check(ffi.C.poll(input, 1, PAUSE)) or 0) == 0 then
      ecs.worker.receive(0)
      return ""
    end

    local count = check(tonumber(ffi.C.read(0, bytes, SIZE)))
    return count == nil and "" or count > 0 and ffi.string(bytes, count) or nil
  end
end

local function send(line)
  -- a line may end as on Windows, and one without anything holds no message
  if line:find("%S") then
    ecs.worker.send((line:gsub("\r$", "")))
  end
end

local parts = {} -- the start of a line whose end has not come

for part in read do
  local start = 1

  for stop in part:gmatch("()\n") do
    parts[#parts + 1] = part:sub(start, stop - 1)
    send(table.concat(parts))
    parts = {}
    start = stop + 1
  end

  parts[#parts + 1] = part:sub(start)
end

send(table.concat(parts))
