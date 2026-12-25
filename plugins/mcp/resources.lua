-- The files that the setting mcp.resources names, as the protocol's resources (DESIGN 36): an agent lists them, and reads one by its address.

local ecs = require("ecs")
local fs = require("fs")
local parse = require("parse")
local tools = require("tools")

local resources = {}

-- the types of files that a program shows in a way of its own; every other text is plain
local TYPES = {
  css = "text/css",
  csv = "text/csv",
  gif = "image/gif",
  html = "text/html",
  jpeg = "image/jpeg",
  jpg = "image/jpeg",
  json = "application/json",
  md = "text/markdown",
  pdf = "application/pdf",
  png = "image/png",
  svg = "image/svg+xml",
  xml = "application/xml",
}

-- a file's address: its full path, whose letters that no address holds go by their bytes
local function addressOf(path)
  local full = ecs.path.full(path)
  local escaped = full:gsub("[^%w/:._~-]", function(character)
    return ("%%%02X"):format(character:byte())
  end)
  return "file://" .. (full:sub(1, 1) == "/" and "" or "/") .. escaped
end

local function typeOf(path)
  return TYPES[(path:match("%.(%w+)$") or ""):lower()]
end

-- gives the files' paths, without what is no path
local function paths()
  local list = {}

  for _, path in ipairs(ecs.setting.get("mcp.resources")) do
    if type(path) == "string" then
      list[#list + 1] = path
    end
  end

  return list
end

-- what resources/list says of each file; one that is not there is left out
function resources.list()
  local list = {}

  for _, path in ipairs(paths()) do
    local info = fs.info(path)

    if info and info.type == "file" then
      list[#list + 1] = { uri = addressOf(path), name = path:match("[^/\\]*$"), mimeType = typeOf(path), size = info.size }
    end
  end

  return list
end

-- reads the file at an address, which must be one of the setting's
---@return table? contents What resources/read says of it.
---@return string? message Why it cannot be read.
function resources.read(address)
  for _, path in ipairs(paths()) do
    if addressOf(path) == address then
      local data, why = fs.read(path)

      if not data then
        return nil, why
      end

      if tools.isText(data) then
        return { uri = address, mimeType = typeOf(path) or "text/plain", text = data }
      end

      return { uri = address, mimeType = typeOf(path) or "application/octet-stream", blob = parse.base64.write(data) }
    end
  end

  return nil, ("no resource has the address '%s'"):format(address)
end

return resources
