-- Undo and redo for any tool (DESIGN 34): histories of records that plugins push, each with the functions that take a change back and make it
-- again; the keys and functions that act on the focused panel's history, or the tool's default one; and the History panel, which lists the
-- records.
-- It is built with the ui standard plugin.

local ecs = require("ecs")
local ui = require("ui")

local STYLES = ui.styles()

ecs.setting.declare({
  name = "mergeTime",
  type = "number",
  description = "Time window in seconds to merge consecutive edits (e.g. a drag) into one undo step",
  default = 1,
  min = 0,
  max = 60,
  step = 0.1,
})
ecs.setting.declare({
  name = "limit",
  type = "integer",
  description = "Maximum undo entries kept per history (oldest entries are dropped first)",
  default = 1000,
  min = 1,
  max = 100000,
})

ecs.event.declare("changed", "A history's records changed: a push, an undo, a redo, a drop or a clear; the value names the history")
ecs.handle.registerType("history")

---A history: its records, the oldest first, and how many are done.
---@class history.Kept
---@field name string
---@field handle any its handle, which open gives each time
---@field records table[] each { label, merge, tags, undo, redo, undoData, redoData, given }, where given is the function of the plugin that made it
---@field position integer
---@field mergeOpen boolean whether the last record still takes a record with its merge key
---@field mergeTimer any? the timer that closes the last record to merging

local histories = {} ---@type table<string, history.Kept> every open history, by name
local byPanel = {} ---@type table<integer, history.Kept> the history of each panel that uses one, by the panel's id
local current ---@type history.Kept? the history of the panel that had the focus last and has one, or the default one it followed to
local default ---@type history.Kept? the tool's default history, for a panel without one of its own, which a plugin named
local own ---@type history.Kept? the default history of a tool whose plugins name none, once one of them asked for it (getDefault)
local lists = {} ---@type table<ecs.Panel, table> every open History panel's state, by its panel
local busy = false -- an undo or a redo runs, so a push is refused

local function changed(kept)
  ecs.event.emit("history.changed", { name = kept.name })
end

local function stopMerging(kept)
  if kept.mergeTimer then
    kept.mergeTimer:stop()
  end

  kept.mergeTimer, kept.mergeOpen = nil, false
end

-- the history of a handle that open gave
local function historyOf(handle)
  local kept = handle and ecs.handle.value(handle, "history")
  ecs.check(kept ~= nil and histories[kept.name] == kept, "A history's handle names a history that is open.")
  return kept
end

local services = {}

function services.open(name)
  ecs.check(type(name) == "string" and name ~= "", "history.open takes a history's name.")
  local kept = histories[name]

  if not kept then
    kept = { name = name, records = {}, position = 0, mergeOpen = false }
    kept.handle = ecs.handle.new("history", kept)
    histories[name] = kept
  end

  return kept.handle
end

function services.close(handle)
  local kept = historyOf(handle)
  stopMerging(kept)
  histories[kept.name] = nil

  for id, used in pairs(byPanel) do
    if used == kept then
      byPanel[id] = nil
    end
  end

  if current == kept then
    current = nil
  end

  if default == kept then
    default = nil
  end

  if own == kept then
    own = nil
  end

  kept.records, kept.position = {}, 0
  changed(kept)
end

function services.use(panel, handle)
  local kept = handle and historyOf(handle) or nil
  byPanel[panel.id] = kept
  local focus = ecs.layout.getFocus()

  -- the first history in use shows until a panel with one gets the focus
  if kept and (not current or (focus and focus.id == panel.id)) then
    current = kept
  end
end

-- what the panel with the focus undoes: its own history, for a History panel the one it shows, or else the default one
local function focused()
  local focus = ecs.layout.getFocus()
  local list = focus and lists[focus]
  return (focus and byPanel[focus.id]) or (list and list:shown()) or default or own
end

-- the History panels that follow the focus show the default history, when a panel without one of its own has the focus and is not a History
-- panel
local function followDefault()
  local focus = ecs.layout.getFocus()
  local kept = default or own

  if not kept or not focus or byPanel[focus.id] or lists[focus] then
    return
  end

  current = kept

  for _, list in pairs(lists) do
    list.chosen = nil
    list.panel:redraw()
  end
end

function services.useDefault(handle)
  default = handle and historyOf(handle) or nil
  followDefault()
end

-- the default history, for a change that belongs to no other: when no plugin named one, history opens its own
function services.getDefault()
  if not default and not own then
    own = historyOf(services.open("tool"))
    followDefault()
  end

  return (default or own).handle
end

-- calls a record's undo or redo; a failure clears the history, as its records may no longer match the data
local function run(kept, fn, data, what)
  busy = true
  local ok, problem = pcall(fn, data)
  busy = false

  if not ok then
    ecs.log.error(("The %s of a change in the history %s failed, so the history is cleared: %s"):format(what, kept.name, tostring(problem)))
    stopMerging(kept)
    kept.records, kept.position = {}, 0
  end

  return ok
end

-- undoes the last record done, or redoes the next one; false when there is none, or it failed
local function step(kept, back)
  stopMerging(kept)
  local record = kept.records[back and kept.position or kept.position + 1]

  if not record then
    return false
  end

  local ok

  if back then
    ok = run(kept, record.undo, record.undoData, "undo")
  else
    ok = run(kept, record.redo, record.redoData, "redo")
  end

  if ok then
    kept.position = kept.position + (back and -1 or 1)
  end

  return ok
end

-- records a change; one with the merge key of the last record, while it still merges, joins it and keeps its undo
-- given is the plugin's own function, which tells whether the plugin still runs
local function record(kept, label, merge, tags, undo, redo, undoData, redoData, given)
  if busy then
    return
  end

  merge = merge ~= "" and merge or nil
  local last = kept.records[kept.position]

  if merge and last and kept.position == #kept.records and kept.mergeOpen and last.merge == merge then
    last.redo, last.redoData, last.label = redo, redoData, label or last.label
  else
    for i = #kept.records, kept.position + 1, -1 do
      kept.records[i] = nil
    end

    local copied = {}

    for i, tag in ipairs(type(tags) == "table" and tags or {}) do
      copied[i] = tostring(tag)
    end

    kept.records[#kept.records + 1] = {
      label = label or "", merge = merge, tags = copied, undo = undo, redo = redo, undoData = undoData, redoData = redoData, given = given,
    }
    kept.position = #kept.records
    local limit = ecs.setting.get("history.limit")

    while #kept.records > limit do
      table.remove(kept.records, 1)
      kept.position = kept.position - 1
    end
  end

  stopMerging(kept)

  if merge then
    kept.mergeOpen = true
    kept.mergeTimer = ecs.timer.start(ecs.setting.get("history.mergeTime"), false, function()
      kept.mergeTimer, kept.mergeOpen = nil, false
    end)
  end

  changed(kept)
end

function services.push(handle, label, merge, tags, undo, redo, data)
  local kept = historyOf(handle)
  ecs.check(type(undo) == "function" and type(redo) == "function", "history.push takes the record's undo and redo functions.")
  record(kept, label, merge, tags, undo, redo, data, data, undo)
end

function services.change(handle, label, merge, old, new, apply, data)
  local kept = historyOf(handle)
  ecs.check(type(apply) == "function", "history.change takes the function that sets the value.")

  -- undo gives apply the old value, and redo the new one, each with data
  local function set(value)
    apply(value, data)
  end

  set(new)
  record(kept, label, merge, nil, set, set, old, new, apply)
end

-- takes the records that a test names out of a history
local function take(kept, isOut)
  stopMerging(kept)
  local records, position = {}, kept.position

  for i, record in ipairs(kept.records) do
    if not isOut(record) then
      records[#records + 1] = record
    elseif i <= kept.position then
      position = position - 1
    end
  end

  kept.records, kept.position = records, position
  changed(kept)
end

function services.drop(handle, tag)
  take(historyOf(handle), function(record)
    for _, own in ipairs(record.tags) do
      if own == tag then
        return true
      end
    end

    return false
  end)
end

-- a plugin's records go with it: its functions run nothing any more, so an undo would do nothing and say nothing
ecs.event.subscribe("ecs.pluginsChanged", function()
  local function isOut(record)
    return ecs.service.isGone(record.given)
  end

  for _, kept in pairs(histories) do
    for _, record in ipairs(kept.records) do
      if isOut(record) then
        take(kept, isOut)
        break
      end
    end
  end
end)

function services.clear(handle)
  local kept = historyOf(handle)
  stopMerging(kept)
  kept.records, kept.position = {}, 0
  changed(kept)
end

function services.goTo(handle, position)
  local kept = historyOf(handle)
  position = math.max(0, math.min(#kept.records, math.floor(tonumber(position) or 0)))

  while kept.position > position and step(kept, true) do
  end

  while kept.position < position and step(kept, false) do
  end

  changed(kept)
end

function services.undoIn(handle)
  services.goTo(handle, historyOf(handle).position - 1)
end

function services.redoIn(handle)
  services.goTo(handle, historyOf(handle).position + 1)
end

function services.undo()
  local kept = focused()

  if kept then
    services.undoIn(kept.handle)
  end
end

function services.redo()
  local kept = focused()

  if kept then
    services.redoIn(kept.handle)
  end
end

function services.state(handle)
  local kept = historyOf(handle)
  local records = {}

  for i, record in ipairs(kept.records) do
    records[i] = { label = record.label, tags = record.tags }
  end

  return { name = kept.name, records = records, position = kept.position }
end

-- the History panel ----------------------------------------------------------------------------------------------------------------------

local List = {}
List.__index = List

function List.create(panel)
  local self = setmetatable({ panel = panel }, List)
  lists[panel] = self
  return self
end

function List:destroy()
  lists[self.panel] = nil
end

-- the history that the panel shows: the one its dropdown chose, the focused panel's, or the default one
function List:shown()
  local chosen = self.chosen and histories[self.chosen]
  return chosen or current or default or own
end

function List:view()
  local kept = self:shown()
  local names = {}

  for name in pairs(histories) do
    names[#names + 1] = name
  end

  table.sort(names)

  if not kept then
    return ui.column({ style = STYLES.view }, {
      ui.text("No undo history yet. Changes from the focused panel appear here.", { style = STYLES.note, wrap = true }),
    })
  end

  local selected = 1

  for i, name in ipairs(names) do
    if name == kept.name then
      selected = i
    end
  end

  -- the newest record is at the top, where the eye starts, and the state before every change at the bottom: row 1 is the last record, and
  -- the record of row r is count + 1 - r, 0 for the state before every change
  local count = #kept.records
  local first, last = ui.range(self.panel, "records", count + 1)
  local rows = {}
  self.rows, self.first = {}, first

  for row = first, last do
    local number = count + 1 - row
    local record = kept.records[number]
    local spans = { record and record.label or "Before every change" }

    -- a record's tags follow its label, dimmed
    if record and #record.tags > 0 then
      spans[2] = { text = "    " .. table.concat(record.tags, ", "), color = "textDim" }
    end

    -- the records after the last one done are undone, and Redo or a click brings them back
    rows[#rows + 1] = ui.text(spans, { id = "record:" .. number, color = number > kept.position and "textDim" or nil })
    self.rows[#self.rows + 1] = spans[1] .. (spans[2] and spans[2].text or "")
  end

  -- the history's dropdown and Clear are a bar along the top, as the console's search and Clear are, over the records
  return ui.column({}, {
    ui.row({ style = STYLES.bar, gap = 8, align = "center", wrap = true }, {
      ui.dropdown(selected, names, {
        id = "history",
        grow = 1,
        tooltip = "History to inspect (follows focused panel by default)",
        onChange = function(index)
          self.chosen = names[index]
        end,
      }),
      ui.button("Clear", { id = "clear", disabled = count == 0, tooltip = "Forget every change of this history", onClick = function()
        local what = count == 1 and ("the change in %s?\nIt cannot be undone or redone after this."):format(kept.name)
          or ("the %d changes in %s?\nNone of them can be undone or redone after this."):format(count, kept.name)

        if ecs.dialog.showMessage("Clear the history", "Forget " .. what, { "Clear", "Cancel" }) == 1 then
          services.clear(kept.handle)
        end
      end }),
    }),
    ui.column({ style = STYLES.view, grow = 1 }, {
      ui.list({
        id = "records", grow = 1, selected = count + 1 - kept.position, count = count + 1, first = first,
        tooltip = "Click to jump to this state",
        onSelect = function(item)
          services.goTo(kept.handle, count + 1 - item)
        end,
      }, rows),
    }),
  })
end

-- a test reads what shows: the history, the texts of the rows built, from the row first, and where the list of records and Clear are, in
-- layout units; the session keeps nothing of the list
function List:testState()
  local kept = self:shown()
  return { shown = kept and kept.name or nil, rows = self.rows, first = self.first, records = ui.rect(self.panel, "records"), before = ui.rect(self.panel, "record:0"),
    clear = ui.rect(self.panel, "clear") }
end

ecs.panel.registerType(ui.panelType({
  name = "list",
  title = "History",
  category = "Debug",
  redrawOn = { "history.changed", "ecs.focusChanged" },
  create = List.create,
  view = List.view,
  testState = List.testState,
  destroy = List.destroy,
}))

-- the history of the panel that gets the focus, if it has one, shows, or else the default one; a History panel that follows it forgets its
-- own choice
ecs.event.subscribe("ecs.focusChanged", function(_, value)
  local kept = type(value) == "table" and value.panel and byPanel[value.panel]

  if not kept then
    followDefault()
    return
  end

  current = kept

  for _, list in pairs(lists) do
    list.chosen = nil
  end
end)

ecs.event.subscribe("ecs.panelClosed", function(_, value)
  if type(value) == "table" and value.panel then
    byPanel[value.panel] = nil
  end
end)

function services.show()
  -- the open one, in this workspace first, or a new one (OpenECS DESIGN 6.11)
  local panel, message = ecs.layout.openOrFocus("history.list")

  if not panel then
    ecs.log.warn(message or "Cannot open the History panel.")
  end
end

local HISTORY = "handle<history.history> history"

ecs.service.register({
  open = {
    sig = "handle<history.history>(string name)",
    doc = "Give the history of a name, and make it the first time\n@param name The history's name, such as \"notes:\" .. path, or the tool's own\n@return The history; the same name gives the same one",
    fn = services.open,
  },
  close = { sig = "void(" .. HISTORY .. ")", doc = "Drop a history and its records\n@param history The history, as open gives it", fn = services.close },
  use = {
    sig = "void(handle<ecs.panel> panel, handle<history.history>? history)",
    doc = "Make a panel's undo and redo act on a history\n@param panel The panel\n@param history The history, or nothing to take it away",
    fn = services.use,
  },
  useDefault = {
    sig = "void(handle<history.history>? history)",
    doc = "Make undo and redo act on a history in a panel without one of its own, and when no panel has the focus\n"
        .. "@param history The tool's default history, or nothing to take it away, so history's own takes its place",
    fn = services.useDefault,
  },
  getDefault = {
    sig = "handle<history.history>()",
    doc = "Give the tool's default history, which undo and redo act on in a panel without one of its own; ask at each change, as a plugin may name another meanwhile\n"
        .. "@return The history that useDefault made the default, else history's own, which it opens when it is first asked for",
    fn = services.getDefault,
  },
  push = {
    sig = "void(" .. HISTORY .. ", string label, string merge, value<string[]> tags, keep fn<void(value data)> undo, keep fn<void(value data)> redo, value data)",
    doc = "Record a change that the plugin has made\n@param history The history\n@param label What the change was, as the History panel shows it\n"
        .. "@param merge A key, such as \"A.x\": a change with the same key as the last one, within history.mergeTime seconds, joins it; empty never merges\n"
        .. "@param tags Texts, such as the files the change touches, which drop names\n@param undo Takes the change back; it gets data\n"
        .. "@param redo Makes the change again; it gets data\n@param data What undo and redo get, such as the change's values",
    fn = services.push,
  },
  change = {
    sig = "void(" .. HISTORY .. ", string label, string merge, value old, value new, keep fn<void(value value, value data)> apply, value data)",
    doc = "Change one value and record it: apply gets the new value now, the old one at an undo and the new one at a redo\n@param history The history\n"
        .. "@param label What the change was\n@param merge A merge key, as push takes it\n@param old The value before\n@param new The value after\n"
        .. "@param apply Sets the value; it gets the value and data\n@param data What apply gets after the value, such as what the value belongs to",
    fn = services.change,
  },
  drop = {
    sig = "void(" .. HISTORY .. ", string tag)",
    doc = "Remove the records with a tag, such as a file that changed on disk\n@param history The history\n@param tag The tag",
    fn = services.drop,
  },
  clear = { sig = "void(" .. HISTORY .. ")", doc = "Remove every record of a history\n@param history The history", fn = services.clear },
  undo = { sig = "void()", doc = "Undo the last change of the focused panel's history, or of the default one", fn = services.undo },
  redo = { sig = "void()", doc = "Redo the last undone change of the focused panel's history, or of the default one", fn = services.redo },
  undoIn = { sig = "void(" .. HISTORY .. ")", doc = "Undo the last change of a history\n@param history The history", fn = services.undoIn },
  redoIn = { sig = "void(" .. HISTORY .. ")", doc = "Redo the last undone change of a history\n@param history The history", fn = services.redoIn },
  goTo = {
    sig = "void(" .. HISTORY .. ", int position)",
    doc = "Undo or redo until a number of records are done\n@param history The history\n@param position How many records are done after it; 0 for none",
    fn = services.goTo,
  },
  state = {
    sig = "value<history.State>(" .. HISTORY .. ")",
    doc = "Give a history's records and how many are done\n@param history The history\n@return Its name, its records, each a label and tags, the oldest first, and position",
    fn = services.state,
  },
  show = { sig = "void()", doc = "Open History", fn = services.show },
})

-- its key after the prefix; its panel is in the menu Panel, as every panel type is
ecs.key.bind("prefix", "H", "history.show")

-- undo and redo, for the whole tool: they act on the history of the focused panel, and do nothing in a panel without one (DESIGN 34)
ecs.key.bind(nil, "Ctrl+Z", "history.undo")
ecs.key.bind(nil, "Ctrl+Y", "history.redo")
ecs.key.bind(nil, "Ctrl+Shift+Z", "history.redo")

-- the menu Edit, when the tool's preset names it, starts with them, each dimmed while the focused history has nothing to take back or do again,
-- and named by the change it acts on
local function editItem(service, label, step)
  ecs.menu.add("Edit", {
    "history." .. service, group = "history", order = step > 0 and 2 or 1,
    label = function()
      local kept = focused()
      local record = kept and kept.records[step > 0 and kept.position + 1 or kept.position]
      return record and record.label ~= "" and ("%s: %s"):format(label, record.label) or label
    end,
    enabled = function()
      local kept = focused()
      local position = kept and kept.position + step
      return (kept and position >= 0 and position <= #kept.records) or ("Nothing to %s."):format(label:lower())
    end,
  })
end

editItem("undo", "Undo", -1)
editItem("redo", "Redo", 1)
