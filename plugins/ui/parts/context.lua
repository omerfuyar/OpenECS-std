-- ui's context of a build, for custom components (DESIGN 5): the host whose elements are built or whose events are handled, which ui.panel
-- gives and ui.redraw draws again; the scope of ids, which ui.scope adds to; and the state of components, which ui.state keeps on the host
-- under the scope and a key, and drops once a show no longer asks for it, unless a closed section hides its component.

local shared = require("parts.shared")
local vars = shared.vars

local ecs, ffi, panelState = shared.ecs, shared.ffi, shared.panelState

-- the panel or popup whose elements are built or whose events are handled now, or nil; the scope's prefix of ids, "" outside any scope; and the
-- section whose body is built now, as context.section gives it, or nil
vars.host, vars.prefix, vars.section = nil, "", nil

local context = {}

-- runs fn(a, b) while host's elements are built or its events handled, with no scope, and puts back what was before. An error leaves the
-- host until the next build, as nothing reads it then; it keeps fn's own traceback, which a protected call would lose
function context.within(host, fn, a, b)
  local host0, prefix0, section0 = vars.host, vars.prefix, vars.section
  vars.host, vars.prefix, vars.section = host, "", nil
  local result = fn(a, b)
  vars.host, vars.prefix, vars.section = host0, prefix0, section0
  return result
end

local function leaveScope(prefix, ...)
  vars.prefix = prefix
  return ...
end

-- the host whose elements are built now, as ui.panel gives it, or a misuse
local function hostOf(what)
  if vars.host == nil then
    ecs.check(false, what .. " is called while a panel's elements are built or its events are handled: in ui.panelType's view, a popup's "
      .. "view, a section's body, or a callback.")
  end

  return vars.host
end

-- each host's components' states, by their scoped key: { value, used, section }, the section being the last whose body asked for it, and for C
-- { bytes, size, used }
local function statesOf(state)
  local states = state.states

  if not states then
    states = {}
    state.states, state.restored = states, state.restored or {}
  end

  return states
end

-- a section that the show lays out now: whether it is open, and the section around it, as this gave it, or nil. The host keeps each by its id, for
-- the states of the components inside
function context.section(state, id, around, open)
  local section = state.sections[id]

  if not section then
    section = {}
    state.sections[id] = section
  end

  section.around, section.open, section.shown = around, open, state.generation
  return section
end

-- whether a closed section hides what is in a section, which is closed itself or in one that is; not when it, or one around it, is gone
local function isHidden(section, generation)
  while section do
    if section.shown == generation then
      return not section.open
    end

    section = section.around
  end

  return false
end

-- the state of a component under the scope and key: made from init the first time, a table, or a function that gives one; with persist, a
-- panel of ui.panelType saves it with its state, and gives it back when it opens. A show that no longer asks for it drops it, after
-- onUnmount(state), but folding only hides a component: a closed section, whose body is not built, keeps the states inside
local function componentState(key, init, options)
  ecs.check(key ~= nil, "ui.state needs a key.")
  local state = panelState(hostOf("ui.state"))
  local states = statesOf(state)
  local name = vars.prefix .. tostring(key)
  local entry = states[name]

  if not entry then
    local value = state.restored[name]
    state.restored[name] = nil

    if type(value) ~= "table" then
      if type(init) == "function" then
        value = init()
      else
        value = init
      end
    end

    ecs.check(type(value) == "table", "A component's state is a table: ui.state's init is one, or a function that gives one.")
    entry = { value = value }
    states[name] = entry
  end

  if entry.bytes ~= nil then
    ecs.check(false, "The state '" .. name .. "' is a C plugin's bytes, not a table.")
  end

  entry.used, entry.section = state.generation, vars.section or entry.section
  entry.persist = options ~= nil and options.persist == true
  entry.onUnmount = options and options.onUnmount
  return entry.value
end

-- a C plugin's state: size bytes kept by ui, zero or a copy of init the first time, whose address C gets; as componentState, but in a
-- given panel or popup, as C describes outside Lua's build
function context.bytes(host, key, size, init, persist)
  ecs.check(type(size) == "number" and size > 0, "A C state has a size of 1 byte or more.")
  local state = panelState(host)
  local states = statesOf(state)
  local entry = states[key]

  if entry and entry.size ~= size then
    states[key], entry = nil, nil
  end

  if not entry then
    local bytes = ffi.new("uint8_t[?]", size)
    local restored = state.restored[key]
    state.restored[key] = nil
    local from = type(restored) == "string" and #restored == size and restored or init

    if type(from) == "string" and #from > 0 then
      ffi.copy(bytes, from, math.min(#from, size))
    end

    entry = { bytes = bytes, size = size }
    states[key] = entry
  end

  entry.used = state.generation
  entry.persist = persist == true
  -- an int64, not a number: a double would cut an address above 53 bits
  return ffi.cast("int64_t", ffi.cast("intptr_t", entry.bytes))
end

-- after a show: the states that its build did not ask for go, but for those that a closed section hides, and the next build starts a new
-- generation
function context.sweep(state)
  local states, sections, generation = state.states or {}, state.sections, state.generation

  for name, entry in pairs(states) do
    if entry.used ~= generation and not isHidden(entry.section, generation) then
      states[name] = nil

      if entry.onUnmount then
        entry.onUnmount(entry.value)
      end
    end
  end

  for id, section in pairs(sections) do
    if section.shown ~= generation and not isHidden(section, generation) then
      sections[id] = nil
    end
  end

  state.generation = generation + 1
end

-- when a panel is forgotten, its components go with it
function context.unmountAll(state)
  for _, entry in pairs(state.states or {}) do
    if entry.onUnmount then
      entry.onUnmount(entry.value)
    end
  end

  state.states = nil
end

-- the states to save with a panel: those with persist, a C state's bytes as a text, and those given back that no show asked for yet, such as
-- in a closed section; nil if none
function context.saved(state)
  local saved

  for name, value in pairs(state.restored or {}) do
    saved = saved or {}
    saved[name] = value
  end

  for name, entry in pairs(state.states or {}) do
    if entry.persist then
      saved = saved or {}
      saved[name] = entry.bytes and ffi.string(entry.bytes, entry.size) or entry.value
    end
  end

  return saved
end

-- gives a panel the states that saved gave, which ui.state takes when a component asks for them
function context.restore(state, saved)
  state.restored = type(saved) == "table" and saved or {}
end

-- the services of custom components ------------------------------------------------------------------------------------------------------

local services = {}

-- the panel or popup whose elements are built or whose events are handled now, or nil
function services.panel()
  return vars.host
end

-- draws the panel or popup of the build or the event again, at its next frame
function services.redraw()
  hostOf("ui.redraw"):redraw()
end

-- runs build with the scope's id before the ids of the elements it makes and the keys of their states, and gives what it gives
function services.scope(id, build, ...)
  ecs.check((type(id) == "string" or type(id) == "number") and type(build) == "function", "ui.scope takes an id, a text or a number, and a "
    .. "function that builds the scoped elements.")
  local prefix = vars.prefix
  vars.prefix = prefix .. id .. "."
  return leaveScope(prefix, build(...))
end

services.state = componentState

shared.context, shared.componentServices = context, services
