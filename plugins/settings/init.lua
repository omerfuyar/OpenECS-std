-- The settings window: lists every setting with its value, and changes it in the user's settings file (DESIGN 12).
-- It is built with the ui standard plugin.

local ecs = require("ecs")
local ui = require("ui")

-- ui's own styles, which the first-party views share so they look alike
local STYLES = ui.styles()

-- version of a window's saved state: the setting that was chosen; ui keeps the closed sections beside it
local STATE_VERSION = 2

local windows = {} -- every open window's state, by its panel handle

-- the core's settings first, then each plugin's, each by name
local function readSettings()
  local settings = {}

  for _, settingName in ipairs(ecs.setting.list() or {}) do
    local info = ecs.setting.explain(settingName)
    if info and not info.hidden then
      settings[#settings + 1] = info
    end
  end

  table.sort(settings, function(a, b)
    if (a.owner == "ecs") ~= (b.owner == "ecs") then
      return a.owner == "ecs"
    end

    return a.name < b.name
  end)

  return settings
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

-- reads typed text as a value of a setting's type
-- returns the value, or nil and what the value must be
local function read(setting, typed)
  if setting.type == "integer" then
    -- a number is whole when it has no fraction, as LuaJIT's numbers are all doubles
    local value = tonumber(typed)
    value = value and value % 1 == 0 and value or nil
    return value, value == nil and "a whole number" or nil
  elseif setting.type == "number" then
    local value = tonumber(typed)
    return value, value == nil and "a number" or nil
  elseif setting.type == "color" then
    local valid = typed:match("^#%x%x%x%x%x%x$") or typed:match("^#%x%x%x%x%x%x%x%x$")
    return valid and typed or nil, "a colour, such as #18191C or #18191CFF"
  elseif setting.type == "list" or setting.type == "table" then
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

-- each panel's state is an object of Settings, whose functions are methods
local Settings = {}
Settings.__index = Settings

-- whether a setting matches the window's search, by its name, description, owner or value
function Settings:matches(setting)
  return ui.matches(self.query, table.concat({ setting.name, setting.description or "", setting.owner or "", show(setting.value) }, "\n"))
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

function Settings:set(setting, value)
  local ok, message = ecs.setting.set(setting.name, value)

  if not ok then
    ecs.log.warn(message or ("'%s' is not changed."):format(setting.name))
  end

  self.invalid[setting.name] = nil
  self:refresh()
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
  elseif setting.type == "integer" then
    return value + direction
  elseif setting.type == "number" then
    return value + direction
  end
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
    return ui.key(setting.value, { id = id, grow = 1, onChange = function(key) self:set(setting, key) end })
  elseif setting.type == "path" or setting.type == "folder" then
    -- a path is typed, or chosen with the file or folder dialog, which gives it as if it were typed
    return ui.path(setting.value, {
      id = id,
      grow = 1,
      dialog = setting.type == "folder" and "openFolder" or "openFile",
      onSubmit = function(path)
        self:set(setting, path)
      end,
    })
  end

  -- the other types are typed; a text that cannot be read shows as not valid, and Return saves one that can
  local fieldElement = ui.field(show(setting.value), {
    id = id,
    grow = 1,
    valid = not self.invalid[setting.name],
    onChange = function(typed)
      self.invalid[setting.name] = read(setting, typed) == nil
    end,
    onSubmit = function(typed)
      local value, expected = read(setting, typed)

      -- a text that cannot be read is reported, and typing goes on
      if value == nil then
        ecs.log.warn(("'%s' needs %s."):format(setting.name, expected))
        self.invalid[setting.name] = true
        return false
      end

      self:set(setting, value)
    end,
  })

  -- a colour has a picker beside its field
  if setting.type == "color" then
    local picker = ui.color(setting.value, {
      id = "color:" .. setting.name,
      alpha = #setting.value == 9,
      onChange = function(color)
        self:set(setting, color)
      end,
    })
    return ui.row({ gap = 6, grow = 1 }, { picker, fieldElement })
  end

  return fieldElement
end

-- the value a setting has without the user's: the preset's, the theme's or the default
local function valueBelowUser(setting)
  local layers = setting.layers or {}

  if layers.preset ~= nil then
    return layers.preset
  elseif layers.theme ~= nil then
    return layers.theme
  end

  return layers.default
end

function Settings:settingRow(setting)
  -- a setting that the user changed shows its name in the accent, and a button after its control that takes the change away
  local changed = setting.layer == "user"
  local reset = changed and ui.button({ ui.icon("reset") }, {
    id = "reset:" .. setting.name,
    slot = "end",
    tooltip = "Reset: back to " .. show(valueBelowUser(setting)),
    onClick = function()
      self:set(setting, nil)
    end,
  }) or false

  -- a property row, as every panel's, with the setting's description under it: the names of a section line up, and so do the controls
  return ui.property({ { text = setting.name, color = changed and "accent" or nil } }, { id = "row:" .. setting.name, padding = 6, note = setting.description },
    { self:control(setting), reset })
end

-- changes the chosen setting one step, in the user's settings file
function Settings:change(direction)
  local setting = self:chosenSetting()
  local value = setting and step(setting, direction)

  if value ~= nil then
    self:set(setting, value)
  end
end

-- toggles or cycles the chosen setting, or starts typing its value
function Settings:edit()
  local setting = self:chosenSetting()

  if not setting then
    return
  elseif setting.type == "bool" or setting.type == "choice" then
    self:change(1)
  else
    ui.edit(self.panel, "value:" .. setting.name)
  end
end

-- the window's elements: the search, then each owner's settings in a section of its name, with a list of its own; ui keeps which sections
-- are closed, and a search shows them all open (DESIGN 5)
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
    sections[1] = ui.text("No setting matches the search.", { style = STYLES.note })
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
    ui.search(self.query, {
      placeholder = "Search settings",
      results = self.settings[1] and "list:" .. self.settings[1].owner or nil,
      onChange = function(query)
        self.query = query
        self:refresh()
      end,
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
  local window = setmetatable({ panel = panel, settings = {}, invalid = {}, query = "" }, Settings)
  windows[panel] = window

  if version == STATE_VERSION and saved then
    window.chosen = saved.selected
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
  return { selected = self.chosen }
end

-- what a test reads of the panel, which the session does not keep (OpenECS DESIGN, test.panel)
function Settings:testState()
  local chosen = self:chosenSetting()

  -- whether the chosen setting's row shows whole in the window, which a test reads
  local row, list = chosen and ui.rect(self.panel, "row:" .. chosen.name), ui.rect(self.panel, "list")
  local inView = row ~= nil and list ~= nil and row.y >= list.y and row.y + row.height <= list.y + list.height
  return { selected = self.chosen, inView = inView }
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
