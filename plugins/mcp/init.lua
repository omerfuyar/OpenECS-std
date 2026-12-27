-- Serves what a tool offers outside it to an AI agent, over the Model Context Protocol, on the standard input and output (DESIGN 36). It knows no tool: the
-- functions are those that the tool's plugins offer (OpenECS DESIGN 10.12), and the files those that a preset names.
--
-- Each message is a line of JSON-RPC. The protocol has two forms: since VERSION, each request says its version and nothing comes before it; before, a
-- first request, initialize, agrees on the version. Both are served, as programs of either age start servers.

local ecs = require("ecs")
local fs = require("fs")
local parse = require("parse")
local resources = require("resources")
local tools = require("tools")

local VERSION = "2026-07-28"

-- the versions that start with initialize, the newest first
local OLD_VERSIONS = { "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05" }

local PREFIX = "io.modelcontextprotocol/" -- before the protocol's names in a message's _meta

-- JSON-RPC's errors, and the protocol's own
local PARSE_ERROR = -32700
local INVALID_REQUEST = -32600
local METHOD_NOT_FOUND = -32601
local INVALID_PARAMS = -32602
local INTERNAL_ERROR = -32603
local UNSUPPORTED_VERSION = -32022

ecs.setting.declare({
  name = "instructions",
  type = "path",
  default = "",
  description = "File whose text tells an agent how to use the tool, before it calls a function (empty for none)",
})

ecs.setting.declare({
  name = "resources",
  type = "list",
  default = {},
  description = "Files that an agent can read, such as the tool's guide, each by its path",
})

local finished -- what the end of the serving calls, or nil while nothing is served
local isOld = false -- whether the program began with initialize
local isEnded = false -- whether the input ended
local running = {} -- the calls that have not ended, by their request's id

local function send(text)
  io.stdout:write(text, "\n")
  io.stdout:flush()
end

-- a request that cannot be read has no id, and the id of its answer is null, as JSON-RPC asks
local function refuse(id, code, message, data)
  local text = assert(parse.json.write({ code = code, message = message, data = data }, false))
  send(('{"jsonrpc":"2.0","id":%s,"error":%s}'):format(id == nil and "null" or parse.json.write(id, false), text))
end

-- answers a request; a list that may be empty comes by its name beside the result, as parse writes an empty table as {}
local function answer(id, result, name, list)
  result.resultType = "complete"
  result._meta = { [PREFIX .. "serverInfo"] = { name = ecs.app.name, version = ecs.app.version } }
  local text, why = parse.json.write(result, false)
  local items = {}

  for i, item in ipairs(list or {}) do
    items[i], why = parse.json.write(item, false)

    if why then
      break
    end
  end

  if why then
    return refuse(id, INTERNAL_ERROR, why)
  end

  if name then
    text = ('%s,"%s":[%s]}'):format(text:sub(1, -2), name, table.concat(items, ","))
  end

  send(('{"jsonrpc":"2.0","id":%s,"result":%s}'):format(parse.json.write(id, false), text))
end

-- what the server can do: an empty table says that it serves the kind, and tells nobody of changes
local function capabilities()
  return { tools = {}, resources = #resources.list() > 0 and {} or nil }
end

local function instructions()
  local path = ecs.setting.get("mcp.instructions")
  return path ~= "" and fs.read(path) or nil
end

-- the protocol asks how long an answer may be kept: a plugin that is reloaded changes what is offered, and asking again costs nothing
local function fresh(result)
  result.ttlMs = 0
  result.cacheScope = "private"
  return result
end

local function endWhenDone()
  if isEnded and next(running) == nil and finished then
    local done = finished
    finished = nil
    done()
  end
end

-- a function that fails is an answer that an agent reads, and no error of the protocol
local function answerCall(id, result, why)
  answer(id, result or { content = { { type = "text", text = why } }, isError = true })
end

local function call(id, parameters)
  local tool = tools.find(parameters.name)

  if not tool then
    return refuse(id, INVALID_PARAMS, ("no tool has the name '%s'"):format(tostring(parameters.name)))
  end

  if parameters.arguments ~= nil and type(parameters.arguments) ~= "table" then
    return refuse(id, INVALID_PARAMS, "a call's arguments are an object")
  end

  local arguments, why = tools.readArguments(tool, parameters.arguments or {})

  if not arguments then
    return answerCall(id, nil, why)
  end

  local marker = {}
  running[id] = marker

  ecs.service.callOffered(tool.offered.name, arguments, function(given, problem)
    -- nothing more is said of a call that was cancelled
    if running[id] == marker then
      running[id] = nil

      if problem then
        answerCall(id, nil, problem)
      else
        answerCall(id, tools.writeResult(tool, given))
      end

      endWhenDone()
    end
  end)
end

-- each kind of request, by its method
local methods = {
  ["server/discover"] = function(id)
    answer(id, fresh({ supportedVersions = { VERSION }, capabilities = capabilities(), instructions = instructions() }))
  end,

  ["initialize"] = function(id, parameters)
    local version = OLD_VERSIONS[1]

    for _, old in ipairs(OLD_VERSIONS) do
      version = old == parameters.protocolVersion and old or version
    end

    isOld = true
    answer(id, {
      protocolVersion = version,
      capabilities = capabilities(),
      serverInfo = { name = ecs.app.name, version = ecs.app.version },
      instructions = instructions(),
    })
  end,

  ["ping"] = function(id)
    answer(id, {})
  end,

  ["tools/list"] = function(id)
    local list = {}

    for i, tool in ipairs(tools.list()) do
      list[i] = tools.describe(tool)
    end

    answer(id, fresh({}), "tools", list)
  end,

  ["tools/call"] = call,

  ["resources/list"] = function(id)
    answer(id, fresh({}), "resources", resources.list())
  end,

  ["resources/templates/list"] = function(id)
    answer(id, fresh({}), "resourceTemplates", {})
  end,

  ["resources/read"] = function(id, parameters)
    local contents, why = resources.read(tostring(parameters.uri))

    if not contents then
      return refuse(id, INVALID_PARAMS, why)
    end

    answer(id, fresh({}), "contents", { contents })
  end,

  -- nothing that the server tells of changes, so it says so, and the request stays open without an answer
  ["subscriptions/listen"] = function(id)
    send(assert(parse.json.write({
      jsonrpc = "2.0",
      method = "notifications/subscriptions/acknowledged",
      params = { _meta = { [PREFIX .. "subscriptionId"] = id }, notifications = {} },
    }, false)))
  end,
}

-- the methods of the older form alone, which need no version
local OLD_METHODS = { ["initialize"] = true, ["ping"] = true }

-- tells whether a request says what its form asks for, and refuses it when it does not
local function isAllowed(id, method, meta)
  local version = meta[PREFIX .. "protocolVersion"]

  if version == nil and (isOld or OLD_METHODS[method]) then
    return true
  end

  if version == nil or type(meta[PREFIX .. "clientCapabilities"]) ~= "table" then
    refuse(id, INVALID_PARAMS, ("a request names its %sprotocolVersion and its %sclientCapabilities in _meta, or comes after initialize"):format(PREFIX, PREFIX))
    return false
  end

  if version ~= VERSION then
    refuse(id, UNSUPPORTED_VERSION, "Unsupported protocol version", { supported = { VERSION }, requested = tostring(version) })
    return false
  end

  return true
end

local function receive(line)
  local message, why = parse.json.read(line)

  if message == nil then
    return refuse(nil, PARSE_ERROR, why or "a message is an object")
  end

  local id = type(message) == "table" and message.id or nil

  if type(message) ~= "table" or type(message.method) ~= "string" or (id ~= nil and type(id) ~= "string" and type(id) ~= "number") then
    return refuse(nil, INVALID_REQUEST, "a message is an object with a method, and an id that is a text or a number")
  end

  local parameters = type(message.params) == "table" and message.params or {}

  -- a message without an id wants no answer
  if id == nil then
    if message.method == "notifications/cancelled" and parameters.requestId ~= nil then
      running[parameters.requestId] = nil
    end

    return
  end

  if isAllowed(id, message.method, type(parameters._meta) == "table" and parameters._meta or {}) then
    local method = methods[message.method]

    if not method then
      return refuse(id, METHOD_NOT_FOUND, ("no method '%s'"):format(message.method))
    end

    method(id, parameters)
  end
end

local function serve(done)
  if finished then
    return ecs.fail("the standard input is served already")
  end

  local worker, why = ecs.worker.start({
    file = "read.lua",
    message = receive,
    done = function(ok, problem)
      isEnded = true

      if ok then
        return endWhenDone()
      end

      finished = nil
      done(ecs.fail(problem))
    end,
  })

  if not worker then
    return ecs.fail(tostring(why))
  end

  -- a program that asks begins anew, whatever the one before it did
  finished, isOld, isEnded, running = done, false, false, {}
end

ecs.service.register({
  serve = {
    sig = "void(keep fn<void(string error)> done, out string error)",
    doc = "Serves the functions that the tool offers, and the files of mcp.resources, to an AI agent on the standard input and output, over the Model "
      .. "Context Protocol, until the input ends; an agent starts the tool with --call mcp.serve\n"
      .. "@param done Called once, when the input has ended and the calls that ran have; its error is why the input cannot be read, or nothing\n"
      .. "@param error Why nothing is served, such as when it is served already; nothing if it is",
    outside = true,
    fn = serve,
  },
})
