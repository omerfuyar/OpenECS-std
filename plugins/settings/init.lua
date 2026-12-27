-- The settings window: lists every setting with its value, and changes it for every tool or for this one alone, in the user's settings
-- files (DESIGN 12).
-- It is built with the ui standard plugin.

local ecs = require("ecs")
local ui = require("ui")

-- ui's own styles, which the first-party views share so they look alike
local STYLES = ui.styles()

-- version of a window's saved state: the setting that was chosen, and whether changes are for this tool alone; ui keeps the closed sections
-- beside it
local STATE_VERSION = 2

-- what a change is for, as the bar shows it: each is a settings file of the user's (OpenECS DESIGN 12.3)
local SCOPES = { "Every tool", "This tool" }
local SCOPE_TOOLTIPS = { "Your changes are for every tool", "Your changes are for this tool alone" }

-- the layers that give a setting its value, the highest first, but for a value set for the run (OpenECS DESIGN 12)
local LAYERS = { "tool", "user", "preset", "theme", "default" }

local windows = {} -- every open window's state, by its panel handle

-- the core's settings first, then each plugin's, by the plugins' names; an owner's are in the order that it declared them, so it puts first what
-- users look for most
local function readSettings()
  local settings, order = {}, {}

  for i, settingName in ipairs(ecs.setting.list() or {}) do
    local info = ecs.setting.explain(settingName)
    if info and not info.hidden then
      settings[#settings + 1], order[info] = info, i
    end
  end

  table.sort(settings, function(a, b)
    if (a.owner == "ecs") ~= (b.owner == "ecs") then
      return a.owner == "ecs"
    elseif a.owner ~= b.owner then
      return a.owner < b.owner
    end

    return order[a] < order[b]
  end)

  return settings
end

-- words that are written in capitals
local CAPITALS = { api = true, cpu = true, fps = true, gpu = true, id = true, jdk = true, sdk = true, ui = true, url = true }

-- a setting's name in words, without its plugin's, which its section shows: "Font size" for ecs.fontSize
local function inWords(name)
  local words = {}

  -- a word starts at a capital, or after a point or an underscore; capitals beside each other are one word
  for word in name:match("[^.]*$"):gsub("(%l)(%u)", "%1 %2"):gsub("(%u)(%u%l)", "%1 %2"):gmatch("[^%s_]+") do
    local small = word:lower()
    words[#words + 1] = (CAPITALS[small] or word:match("^%u%u+$")) and word:upper() or small
  end

  local text = table.concat(words, " ")
  return text:sub(1, 1):upper() .. text:sub(2)
end

-- a list or table as a Lua table, which the user can type back
local function literal(value)
  if type(value) == "string" then
    return ("%q"):format(value)
  elseif type(value) ~= "table" then
    return tostring(value)
  end

  local parts = {}

  for _, item in ipairs(value) do
    parts[#parts + 1] = literal(item)
  end

  local keys = {}

  for key in pairs(value) do
    if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > #value then
      keys[#keys + 1] = key
    end
  end

  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)

  for _, key in ipairs(keys) do
    local shown = type(key) == "string" and key:match("^[%a_][%w_]*$") and key or ("[%s]"):format(literal(key))
    parts[#parts + 1] = shown .. " = " .. literal(value[key])
  end

  return #parts == 0 and "{}" or "{ " .. table.concat(parts, ", ") .. " }"
end

-- a value as the text of its field
local function show(value)
  if type(value) == "table" then
    return literal(value)
  elseif type(value) == "number" and value % 1 ~= 0 then
    return ("%g"):format(value)
  end

  return tostring(value)
end

-- a setting's limits as its field's tooltip says them, such as "From 0.5 to 4", or nil when it has none
local function limits(setting)
  if setting.min and setting.max then
    return ("From %s to %s"):format(show(setting.min), show(setting.max))
  end

  return setting.min and show(setting.min) .. " or more" or setting.max and show(setting.max) .. " or less" or nil
end

-- reads typed text as a value of a setting's type
-- returns the value, or nil and what the value must be
local function read(setting, typed)
  if setting.type == "list" or setting.type == "table" then
    -- a Lua table, read without access to anything
    local chunk = load("return " .. typed, "=" .. setting.name, "t", {})
    local ok, value = false, nil

    if chunk then
      ok, value = pcall(chunk)
    end

    if ok and type(value) == "table" then
      return value
    end

    return nil, "a Lua table, such as { 1, 2 }"
  end

  return typed
end

-- whether a list, or a table, holds nothing but texts; an empty one does
local function holdsTexts(value, named)
  for key, item in pairs(value) do
    if type(item) ~= "string" or (type(key) == "string") ~= named then
      return false
    end
  end

  return true
end

-- whether each entry of a setting has a row of its own: the setting is a list or a table, and its value and its default hold nothing but texts
local function hasEntries(setting)
  local named = setting.type == "table"
  return (named or setting.type == "list") and holdsTexts(setting.value, named) and holdsTexts((setting.layers or {}).default or {}, named)
end

-- each panel's state is an object of Settings, whose functions are methods
local Settings = {}
Settings.__index = Settings

-- whether a setting matches the window's search, by its name, as shown and as a file has it, its description, owner or value, or by "this tool"
-- when the value is its own
function Settings:matches(setting)
  local own = setting.layer == "tool" and "this tool" or ""
  return ui.matches(self.query, table.concat({ inWords(setting.name), setting.name, setting.description or "", setting.owner or "", show(setting.value), own }, "\n"))
end

-- reads the settings again: those that match the search; the chosen one stays chosen while it shows, or the first is chosen
function Settings:refresh()
  self.settings = {}
  local shown = false

  for _, setting in ipairs(readSettings()) do
    if self:matches(setting) then
      self.settings[#self.settings + 1] = setting
      shown = shown or setting.name == self.chosen
    end
  end

  if not shown then
    self.chosen = self.settings[1] and self.settings[1].name
  end

  self.panel:redraw()
end

-- the chosen setting, or nil when none matches the search
function Settings:chosenSetting()
  for _, setting in ipairs(self.settings) do
    if setting.name == self.chosen then
      return setting
    end
  end
end

-- says why a setting did not take what was typed, under its control, until it is typed or set again; the list scrolls so that the reason shows
function Settings:refuse(setting, why)
  self.problems[setting.name] = why
  ui.reveal(self.panel, "list", "row:" .. setting.name)
  self.panel:redraw()
end

-- shows the settings again after a change, or why it was refused
function Settings:changed(setting, ok, message)
  if not ok then
    self:refuse(setting, message or "it is not changed")
    return
  end

  self.problems[setting.name] = nil
  self:refresh()
end

-- gives a setting a value where the bar says: for this tool alone, or for every tool, this one among them, so its own value goes first
function Settings:set(setting, value)
  local own = (setting.layers or {}).tool ~= nil
  -- the tool's own value goes only once the setting took the new one
  local ok, message = (self.forTool and ecs.setting.setForTool or ecs.setting.set)(setting.name, value)

  if ok and own and not self.forTool then
    ecs.setting.setForTool(setting.name, nil)
    ok, message = ecs.setting.set(setting.name, value)
  end

  self:changed(setting, ok, message)
  return ok ~= nil
end

-- takes the user's value in effect away: this tool's own, or the one for every tool
function Settings:reset(setting)
  local set = setting.layer == "tool" and ecs.setting.setForTool or ecs.setting.set
  self:changed(setting, set(setting.name, nil))
end

-- the next value of a setting one step forward or back, or nil if the window does not step its type
local function step(setting, direction)
  local value = setting.value

  if setting.type == "bool" then
    return not value
  elseif setting.type == "choice" then
    local choices = setting.choices or {}

    for i, choice in ipairs(choices) do
      if choice == value then
        return choices[(i - 1 + direction) % #choices + 1]
      end
    end

    return choices[1]
  elseif setting.type == "integer" or setting.type == "number" then
    -- the setting's step, or 1, within its limits; 14 digits give the number that a user would type, such as 1.15, not 1.1500000000000001
    local stepped = tonumber(("%.14g"):format(value + direction * (setting.step or 1)))
    return math.max(setting.min or -math.huge, math.min(setting.max or math.huge, stepped))
  end
end

-- the id of a part of an entry's row: its "value", its "name" or its button to "remove" it. An entry may have any name, so it comes last; the row that
-- Add asks for has none
local function entryId(setting, part, name)
  return name and ("value:%s:%s:%s"):format(setting.name, part, name) or ("value:%s:new:%s"):format(setting.name, part)
end

-- puts an empty row at the end of a setting's entries, and gives it the keys; it is an entry once its value, and in a table its name, is typed
function Settings:add(setting)
  if not self.adding or self.adding.setting ~= setting.name then
    self.adding = { setting = setting.name, name = "", value = "" }
  end

  ui.edit(self.panel, entryId(setting, setting.type == "table" and "name" or "value"))
  self.panel:redraw()
end

-- the entries of a list or a table of texts: a row for each, whose fields change it and whose × takes it away, then Add
function Settings:entries(setting)
  local id, named = "value:" .. setting.name, setting.type == "table"
  local names, rows = {}, {}

  for name in pairs(setting.value) do
    names[#names + 1] = name
  end

  table.sort(names)

  -- sets the setting with the entry of one name taken away, and a text put at another; each may be nil
  local function change(from, to, text)
    local value = {}

    for name, each in pairs(setting.value) do
      value[name] = each
    end

    if from and not named then
      table.remove(value, from)
    elseif from then
      value[from] = nil
    end

    if text and named then
      value[to] = text
    elseif text then
      table.insert(value, to, text)
    end

    return self:set(setting, value)
  end

  -- a row of an entry, or of the one that Add asks for, which has no name in the value yet
  local function row(name, text)
    local adding = self.adding

    -- sets the row's entry, once it has a name and a value that can be taken
    local function put(to, typed)
      if to == "" or typed == "" then
        self:refuse(setting, to == "" and "it needs a name" or "it needs a value")
        return false
      elseif named and to ~= name and setting.value[to] then
        self:refuse(setting, ("'%s' is there already"):format(to))
        return false
      end

      local set = change(name, to, typed)

      -- the new row goes, and Return on Add adds the next
      if set and not name then
        self.adding = nil
        ui.edit(self.panel, id)
      end

      return set
    end

    return ui.row({ gap = 4, align = "center" }, {
      named and ui.field(name or adding.name, {
        id = entryId(setting, "name", name),
        grow = 1,
        placeholder = "Name",
        onChange = not name and function(typed)
          adding.name = typed
        end or nil,
        onSubmit = function(typed)
          if name then
            return put(typed, text)
          end

          -- Return in the new row's name goes on to its value; false, as the field that types is that one now
          if adding.value == "" and typed ~= "" then
            ui.edit(self.panel, entryId(setting, "value"))
            return false
          end

          return put(typed, adding.value)
        end,
      }) or false,
      ui.field(text, {
        id = entryId(setting, "value", name),
        grow = named and 2 or 1,
        placeholder = "Value",
        onSubmit = function(typed)
          -- a value that was typed before its name waits for it
          if not name and named and adding.name == "" then
            adding.value = typed
            self.panel:redraw()
            return
          end

          return put(name or named and adding.name or #setting.value + 1, typed)
        end,
      }),
      ui.button("×", {
        id = entryId(setting, "remove", name),
        tooltip = "Remove",
        onClick = function()
          self.problems[setting.name] = nil

          if name then
            change(name)
          else
            self.adding = nil
            self.panel:redraw()
          end
        end,
      }),
    })
  end

  for index, name in ipairs(names) do
    rows[index] = row(name, setting.value[name])
  end

  if self.adding and self.adding.setting == setting.name then
    rows[#rows + 1] = row(nil, self.adding.value)
  end

  rows[#rows + 1] = ui.row({}, {
    ui.button("Add", {
      id = id,
      onClick = function()
        self:add(setting)
      end,
    }),
  })
  return ui.column({ grow = 1, gap = 4 }, rows)
end

-- the control that shows and changes a setting's value
function Settings:control(setting)
  local id = "value:" .. setting.name

  if setting.type == "bool" then
    return ui.toggle(setting.value, { id = id, look = setting.name == "ecs.titleBar" and "switch" or nil, onChange = function(on) self:set(setting, on) end })
  elseif setting.type == "choice" then
    local selected = 0

    for i, choice in ipairs(setting.choices) do
      selected = choice == setting.value and i or selected
    end

    return ui.dropdown(selected, setting.choices, { id = id, grow = 1, onChange = function(choice) self:set(setting, setting.choices[choice]) end })
  elseif setting.type == "key" then
    return ui.key(setting.value, { id = id, grow = 1, asks = true, onChange = function(key) self:set(setting, key) end })
  elseif setting.type == "color" then
    -- a colour is a swatch, as in every panel; its picker takes a typed colour too
    return ui.color(setting.value, { id = id, grow = 1, alpha = #setting.value == 9, onChange = function(color) self:set(setting, color) end })
  elseif hasEntries(setting) then
    return self:entries(setting)
  elseif setting.type == "path" or setting.type == "folder" then
    -- a path is typed, or chosen with the file or folder dialog, which gives it as if it were typed
    return ui.path(setting.value, {
      id = id,
      grow = 1,
      dialog = setting.type == "folder" and "openFolder" or "openFile",
      valid = not self.problems[setting.name],
      onChange = function()
        self.problems[setting.name] = nil
      end,
      -- a path that the setting refuses can be typed on
      onSubmit = function(path)
        return self:set(setting, path)
      end,
    })
  elseif setting.type == "integer" or setting.type == "number" then
    -- what is typed, dragged or stepped stays within the setting's limits, so no slip makes the tool unusable
    local whole = setting.type == "integer"

    return ui.number(setting.value, {
      id = id,
      grow = 1,
      min = setting.min,
      max = setting.max,
      step = setting.step or whole and 1 or nil,
      digits = whole and 0 or 3,
      tooltip = limits(setting),
      valid = not self.problems[setting.name],
      onChange = function()
        self.problems[setting.name] = nil
      end,
      -- a number that the setting refuses can be typed on
      onSubmit = function(value)
        return self:set(setting, value)
      end,
    })
  end

  -- the other types are typed; a text that cannot be read shows as not valid, and Return saves one that can
  local fieldElement = ui.field(show(setting.value), {
    id = id,
    grow = 1,
    valid = not self.problems[setting.name],
    onChange = function(typed)
      local value, expected = read(setting, typed)
      self.problems[setting.name] = value == nil and ("it needs %s"):format(expected) or nil
    end,
    onSubmit = function(typed)
      local value, expected = read(setting, typed)

      -- a text that cannot be read, or that the setting refuses, can be typed on
      if value == nil then
        self:refuse(setting, ("it needs %s"):format(expected))
        return false
      end

      return self:set(setting, value)
    end,
  })

  return fieldElement
end

-- the value that a setting has once the one in effect is taken away: that of the next layer below it
local function valueBelow(setting)
  local layers, below = setting.layers or {}, false

  for _, layer in ipairs(LAYERS) do
    if below and layers[layer] ~= nil then
      return layers[layer]
    end

    below = below or layer == setting.layer
  end
end

function Settings:settingRow(setting)
  -- a setting that the user changed shows its name in the accent, with "this tool" beside it when the value is this tool's own, and a button
  -- after its control that takes the value away; while changes are for this tool alone, a value for every tool has none
  local own = setting.layer == "tool"
  local changed = own or setting.layer == "user"
  local reset = (own or changed and not self.forTool) and ui.button({ ui.icon("reset") }, {
    id = "reset:" .. setting.name,
    slot = "end",
    tooltip = "Reset to " .. show(valueBelow(setting)),
    onClick = function()
      self:reset(setting)
    end,
  }) or false

  local name = { { text = inWords(setting.name), color = changed and "accent" or nil }, own and { text = "  this tool", color = "textDim" } or nil }

  -- why the setting did not take the value that was typed last, or the one that a settings file gives it
  local problem = self.problems[setting.name] or setting.refused
  local note = problem and { { text = ("Not used: %s."):format(problem), color = "error" } } or setting.description

  -- a property row, as every panel's, with the setting's description under it, or what is wrong with its value: the names of a section line up, and so do the controls; the
  -- name's tooltip is the name that a preset or a settings file gives the setting
  return ui.property(name, { id = "row:" .. setting.name, padding = 6, note = note, tooltip = setting.name }, { self:control(setting), reset })
end

-- changes the chosen setting one step
function Settings:change(direction)
  local setting = self:chosenSetting()
  local value = setting and step(setting, direction)

  if value ~= nil then
    self:set(setting, value)
  end
end

-- toggles or cycles the chosen setting, adds an entry to it, or starts typing its value
function Settings:edit()
  local setting = self:chosenSetting()

  if not setting then
    return
  elseif setting.type == "bool" or setting.type == "choice" then
    self:change(1)
  elseif hasEntries(setting) then
    self:add(setting)
  else
    ui.edit(self.panel, "value:" .. setting.name)
  end
end

-- the window's elements: the search and what a change is for, then each owner's settings in a section of its name, with a list of its own; ui
-- keeps which sections are closed, and a search shows them all open (DESIGN 5)
function Settings:view()
  local sections, group = {}, {}
  local searching = self.query ~= "" or nil

  for i, setting in ipairs(self.settings) do
    group[#group + 1] = setting

    -- a section takes its children when it is made, so each owner's is made once its settings are known
    if i == #self.settings or setting.owner ~= self.settings[i + 1].owner then
      local owner, settings, rows, chosen = setting.owner, group, {}, nil

      for index, each in ipairs(settings) do
        rows[index] = self:settingRow(each)
        chosen = each.name == self.chosen and index or chosen
      end

      -- a press on a row chooses its setting, and the row's control gets the press too; Up and Down choose a setting, and go on to the
      -- next section's list at the end of one
      sections[#sections + 1] = ui.section(owner == "ecs" and "Core" or owner, { id = "owner:" .. owner, open = searching }, {
        ui.list({
          id = "list:" .. owner,
          gap = 4,
          selected = chosen,
          onSelect = function(index)
            self.chosen = settings[index].name
            self.panel:redraw()
          end,
        }, rows),
      })
      group = {}
    end
  end

  if #sections == 0 then
    sections[1] = ui.text("No matching settings.", { style = STYLES.note })
  end

  -- a setting that settings.show named is scrolled to once the list has a layout: the first draw of a new window lays it out, and the next scrolls
  local chosen = self:chosenSetting()

  if self.revealing and chosen then
    local list = "list:" .. chosen.owner

    if ui.rect(self.panel, list) then
      for index, setting in ipairs(self.settings) do
        if setting.name == chosen.name then
          local first = index

          while first > 1 and self.settings[first - 1].owner == chosen.owner do
            first -= 1
          end

          ui.revealItem(self.panel, list, index - first + 1)
        end
      end

      self.revealing = nil
    else
      self.panel:redraw()
    end
  end

  return ui.column({ style = STYLES.view }, {
    ui.row({ gap = 6, align = "center", wrap = true }, {
      ui.search(self.query, {
        grow = 1,
        placeholder = "Search settings",
        results = self.settings[1] and "list:" .. self.settings[1].owner or nil,
        onChange = function(query)
          self.query = query
          self:refresh()
        end,
      }),
      ui.selector(self.forTool and 2 or 1, SCOPES, {
        id = "scope",
        tooltips = SCOPE_TOOLTIPS,
        onChange = function(scope)
          self.forTool = scope == 2
          self.panel:redraw()
        end,
      }),
    }),
    ui.scroll({ id = "list", grow = 1, gap = 8 }, sections),
  })
end

-- gives the chosen setting's list the keys, so Up, Down and Return work at once
function Settings:giveKeys()
  local chosen = self:chosenSetting()

  if chosen then
    ui.edit(self.panel, "list:" .. chosen.owner)
  end
end

function Settings.create(panel, saved, version)
  local window = setmetatable({ panel = panel, settings = {}, problems = {}, query = "" }, Settings)
  windows[panel] = window

  if version == STATE_VERSION and saved then
    window.chosen, window.forTool = saved.selected, saved.forTool
  end

  window:refresh()
  window:giveKeys()
  return window
end

function Settings:destroy()
  windows[self.panel] = nil
end

-- what the panel reads back when it opens again
function Settings:saveState()
  return { selected = self.chosen, forTool = self.forTool or nil }
end

-- for a test: where the parts of an entry's row are, or without a name those of the row that Add puts there
function Settings:entryRects(setting, name)
  return {
    name = ui.rect(self.panel, entryId(setting, "name", name)),
    value = ui.rect(self.panel, entryId(setting, "value", name)),
    remove = ui.rect(self.panel, entryId(setting, "remove", name)),
  }
end

-- what a test reads of the panel, which the session does not keep (OpenECS DESIGN, test.panel)
function Settings:testState()
  local chosen = self:chosenSetting()

  -- the chosen setting's name as shown and what is wrong with its value, whether its row shows whole in the window, what a key's row asks, and where the
  -- row, its control, its Reset and the bar's choice of what a change is for are
  local row, list = chosen and ui.rect(self.panel, "row:" .. chosen.name), ui.rect(self.panel, "list")
  local inView = row ~= nil and list ~= nil and row.y >= list.y and row.y + row.height <= list.y + list.height
  local entries

  -- the rows of a setting with entries, by an entry's name in a table or its place in a list
  if chosen and type(chosen.value) == "table" then
    entries = {}

    for name in pairs(chosen.value) do
      entries[name] = self:entryRects(chosen, name)
    end
  end

  return {
    selected = self.chosen,
    name = chosen and inWords(chosen.name),
    problem = chosen and (self.problems[chosen.name] or chosen.refused),
    inView = inView,
    question = ui.question(self.panel),
    row = row,
    control = chosen and ui.rect(self.panel, "value:" .. chosen.name),
    entries = entries,
    adding = entries and self:entryRects(chosen),
    reset = chosen and ui.rect(self.panel, "reset:" .. chosen.name),
    scope = ui.rect(self.panel, "scope"),
  }
end

function Settings:event(event)
  if event.type == "shown" then
    self:refresh()
  end

  -- Return edits the chosen setting, when no element of the window takes it
  if event.type == "keyDown" and (event.key == "Return" or event.key == "Keypad Enter") and self:chosenSetting() then
    self:edit()
  end
end

ecs.panel.registerType(ui.panelType({
  name = "window",
  title = "Settings",
  category = "Tool",
  stateVersion = STATE_VERSION,
  create = Settings.create,
  destroy = Settings.destroy,
  saveState = Settings.saveState,
  testState = Settings.testState,
  view = Settings.view,
  event = Settings.event,
}))

-- a setting that another plugin or the user's file changes, and the settings of a plugin that is enabled or disabled, show at once
local function refreshAll()
  for _, window in pairs(windows) do
    window:refresh()
  end
end

ecs.event.subscribe("ecs.settingChanged", refreshAll)
ecs.event.subscribe("ecs.pluginsChanged", refreshAll)

local services = {}

-- opens the settings window, or shows the one that is open
function services.open()
  -- the open one, in this workspace first, or a new one (OpenECS DESIGN 6.11)
  local panel, message = ecs.layout.openOrFocus("settings.window")

  if not panel then
    ecs.log.warn(message or "Cannot open the settings window.")
  end
end

-- opens the settings window at a setting: the search is cleared and the setting's section opened, so it shows, and the setting is chosen,
-- scrolled to, and the list has the keys
function services.show(name)
  local info = type(name) == "string" and ecs.setting.explain(name) or nil
  ecs.check(info ~= nil and not info.hidden, ("settings.show needs the name of a declared setting, not '%s'."):format(tostring(name)))
  services.open()
  local panel = next(windows)
  local window = panel and windows[panel]

  if not window then
    return
  end

  window.query = ""
  local folds = ui.folds(window.panel)
  folds["owner:" .. ecs.setting.explain(name).owner] = nil
  ui.setFolds(window.panel, folds)
  window.chosen = name
  window:refresh()
  window.revealing = true
  window:giveKeys()
  window.panel:redraw()
end

-- each function acts on the settings window it gets, unless one of its fields has the keys
local function forWindow(act)
  return function(panel)
    local window = windows[panel]

    if window and window:chosenSetting() and not ui.focus(panel) then
      act(window)
    end
  end
end

services.previous = forWindow(function(window)
  window:change(-1)
end)

services.next = forWindow(function(window)
  window:change(1)
end)

ecs.service.register({
  open = { sig = "void()", doc = "Open Settings", fn = services.open },
  show = {
    sig = "void(string name)",
    doc = "Open Settings at a setting: choose it and scroll to it\n"
        .. "@param name The setting's full name, such as \"console.show\"; a name that no plugin declared is a misuse",
    fn = services.show,
  },
  previous = {
    sig = "void(handle<ecs.panel> panel)",
    doc = "Change the chosen setting one step back\n"
        .. "@param panel The settings window, as its keys pass the focused panel; nothing happens while one of its fields has the keys",
    fn = services.previous,
  },
  next = {
    sig = "void(handle<ecs.panel> panel)",
    doc = "Change the chosen setting one step forward\n"
        .. "@param panel The settings window, as its keys pass the focused panel; nothing happens while one of its fields has the keys",
    fn = services.next,
  },
})

-- its key after the prefix; the window is in the menu Panel, as every panel type is
ecs.key.bind("prefix", ",", "settings.open")

-- default keys for the window; presets and the user's settings can change them
for service, key in pairs({ previous = "Left", next = "Right" }) do
  ecs.key.bind("settings.window", key, "settings." .. service)
end
