-- The tool's offered functions as the protocol's tools (DESIGN 36): their names and schemas, and what a call takes and gives, which JSON carries.

local ecs = require("ecs")
local parse = require("parse")

local tools = {}

-- an offered function, and the name of its tool
---@class mcp.Tool
---@field name string
---@field offered ecs.OfferedFunction

-- each type of a signature as a JSON schema, but struct, whose fields are an object's; a value may be anything
local SCHEMAS = {
  bool = { type = "boolean" },
  int = { type = "integer" },
  int64 = { type = "integer" },
  float = { type = "number" },
  double = { type = "number" },
  color = { type = "string", pattern = "^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$" },
  string = { type = "string" },
  buffer = { type = "string", contentEncoding = "base64" },
  value = {},
}

-- the plain Lua types that a signature may name for a value; another, such as a class, says nothing here
local LUA_TYPES = { boolean = "boolean", integer = "integer", number = "number", string = "string" }

-- how the bytes of files that an agent sees or hears start
local MEDIA = {
  { pattern = "^\x89PNG\r\n", type = "image", mimeType = "image/png" },
  { pattern = "^\xff\xd8\xff", type = "image", mimeType = "image/jpeg" },
  { pattern = "^GIF8", type = "image", mimeType = "image/gif" },
  { pattern = "^RIFF....WEBP", type = "image", mimeType = "image/webp" },
  { pattern = "^RIFF....WAVE", type = "audio", mimeType = "audio/wav" },
}

local describe

-- the schema of an object of named entries, which are what a function takes or gives, or a struct's fields
local function describeEntries(entries, given)
  local properties, required = {}, {}

  for _, entry in ipairs(entries) do
    properties[entry.name] = describe(entry, given)

    -- a value that a function gives may be nil, which leaves it out
    if not entry.optional and not (given and entry.type == "value") then
      required[#required + 1] = entry.name
    end
  end

  -- an empty list is left out, as parse writes an empty table as {}
  return { type = "object", properties = properties, required = #required > 0 and required or nil, additionalProperties = false }
end

local function describeLuaType(luaType)
  local type = luaType:gsub("%?$", "")
  local item = type:match("^(.*)%[%]$")

  if item then
    return { type = "array", items = describeLuaType(item) }
  end

  return { type = LUA_TYPES[type] }
end

-- the schema of an entry; what a function gives is as its signature says only when the core has checked it, so a value's Lua type stays out of that
function describe(entry, given)
  local fields = entry.fields
  local schema = {}

  if fields and not fields[1].name then
    -- a struct that is one list, such as a matrix
    schema = describe(fields[1], given)
  elseif fields then
    schema = describeEntries(fields, given)
  elseif entry.luaType and not given then
    schema = describeLuaType(entry.luaType)
  else
    for name, value in pairs(SCHEMAS[entry.type]) do
      schema[name] = value
    end
  end

  if entry.count then
    schema = { type = "array", items = schema, minItems = entry.count, maxItems = entry.count }
  end

  schema.description = entry.description or schema.description

  if entry.path and not given then
    schema.description = ("%sa relative path starts at the folder where the tool was started"):format(entry.description and entry.description .. "; " or "")
  end

  return schema
end

-- a function that gives bytes gives them as they are, so its result has no schema
local function givesBytes(offered)
  for _, result in ipairs(offered.results) do
    if result.type == "buffer" then
      return true
    end
  end

  return false
end

-- gives every function that the tool offers, but the plugin's own; a tool's name has _ for the points of its function's, as many programs take only
-- letters, digits, _ and - in one
---@return mcp.Tool[]
function tools.list()
  local list, taken = {}, {}

  for _, offered in ipairs(ecs.service.listOffered()) do
    if not offered.name:find("^mcp%.") then
      local plain = offered.name:gsub("%.", "_")
      local name, number = plain, 1

      while taken[name] do
        number += 1
        name = ("%s_%d"):format(plain, number)
      end

      taken[name] = true
      list[#list + 1] = { name = name, offered = offered }
    end
  end

  return list
end

---@return mcp.Tool? tool nil if no tool has the name.
function tools.find(name)
  for _, tool in ipairs(tools.list()) do
    if tool.name == name then
      return tool
    end
  end

  return nil
end

-- what tools/list says of a tool; many programs show an agent no more than the description and what the tool takes, so what it gives is in the first too
---@param tool mcp.Tool
function tools.describe(tool)
  local offered = tool.offered
  local lines = { offered.description or offered.name }

  for _, result in ipairs(offered.results) do
    if result.description then
      lines[#lines + 1] = ("Gives %s: %s"):format(result.name, result.description)
    end
  end

  return {
    name = tool.name,
    description = table.concat(lines, "\n"),
    inputSchema = describeEntries(offered.parameters, false),
    outputSchema = #offered.results > 0 and not givesBytes(offered) and describeEntries(offered.results, true) or nil,
  }
end

-- gives the arguments of a call for its function: bytes come in base64, and all else as it is, which the core checks
---@param tool mcp.Tool
---@return table? arguments
---@return string? message Why there are none.
function tools.readArguments(tool, arguments)
  local read = {}

  for name, argument in pairs(arguments) do
    read[name] = argument
  end

  for _, parameter in ipairs(tool.offered.parameters) do
    local text = arguments[parameter.name]

    if parameter.type == "buffer" and type(text) == "string" then
      local data, why = parse.base64.read(text)

      if not data then
        return nil, ("the argument '%s' of '%s' cannot be read: %s"):format(parameter.name, tool.offered.name, why)
      end

      read[parameter.name] = data
    end
  end

  return read
end

-- bytes as an agent takes them: a picture or a sound, a text, or a file
local function writeBytes(name, data)
  for _, media in ipairs(MEDIA) do
    if data:find(media.pattern) then
      return { type = media.type, mimeType = media.mimeType, data = parse.base64.write(data) }
    end
  end

  if tools.isText(data) then
    return { type = "text", text = data }
  end

  return { type = "resource", resource = { uri = "result:" .. name, mimeType = "application/octet-stream", blob = parse.base64.write(data) } }
end

-- whether bytes are a text, in UTF-8
function tools.isText(data)
  return utf8.len(data) ~= nil and not data:find("\0", 1, true)
end

-- gives what a call gave as the protocol's result: what an agent reads, and the same as data by its names, but for a function that gives bytes
---@param tool mcp.Tool
---@param given any What ecs.service.callOffered gave.
---@return table? result
---@return string? message Why JSON cannot hold it, such as an infinite number.
function tools.writeResult(tool, given)
  local results = tool.offered.results
  local values = #results == 1 and { [results[1].name] = given } or given or {}
  local content, data = {}, {}
  local texts = 0

  for _, result in ipairs(results) do
    if result.type == "buffer" then
      content[#content + 1] = writeBytes(result.name, values[result.name] or "")
    else
      data[result.name] = values[result.name]
      texts += 1
    end
  end

  if texts > 0 then
    local text, why

    -- one text goes as it is, and one value without its name
    if #results == 1 and type(given) == "string" then
      text = given
    elseif #results == 1 then
      text, why = parse.json.write(given, false)
    else
      text, why = parse.json.write(data, false)
    end

    if not text then
      return nil, ("what '%s' gave cannot be written: %s"):format(tool.offered.name, why)
    end

    table.insert(content, 1, { type = "text", text = text })
  elseif #content == 0 then
    content[1] = { type = "text", text = "Done." }
  end

  return { content = content, structuredContent = #results > 0 and not givesBytes(tool.offered) and data or nil }
end

return tools
