-- The plugin list: every plugin in the plugin folders, loaded or not, in sections by where it comes from, with buttons that enable, disable
-- and reload each (OpenECS DESIGN 9.10).
-- It is built with the ui standard plugin, as the panel list is.

local ecs = require("ecs")

local ui = require("ui")

-- ui's own styles, which the first-party views share so they look alike
local STYLES = ui.styles()

-- version of a list's saved state: the plugin that was chosen, and the sections closed
local STATE_VERSION = 2

local lists = {} -- every open list's state, by its panel handle

---A plugin as the list shows it: OpenECS's information, and the enabled plugins that depend on it.
---@class plugins.Entry: ecs.PluginInfo
---@field neededBy string[]

-- every plugin but the list's own and the ones it needs, through others too, as disabling them would close the list itself; each with
-- neededBy, the enabled plugins that depend on it, which keep it enabled
local function readPlugins()
  local all, byName = ecs.plugins.list() --[[@as plugins.Entry[] ]], {}

  for _, entry in ipairs(all) do
    byName[entry.name] = entry
    entry.neededBy = {}
  end

  local needed = {}

  local function need(name)
    if not needed[name] then
      needed[name] = true

      for _, dependency in ipairs(byName[name] and byName[name].depends or {}) do
        need(dependency)
      end
    end
  end

  need(ecs.plugin.name)
  local plugins = {}

  for _, entry in ipairs(all) do
    if not needed[entry.name] then
      plugins[#plugins + 1] = entry
    end

    for _, dependency in ipairs(entry.enabled and entry.depends or {}) do
      if byName[dependency] then
        table.insert(byName[dependency].neededBy, entry.name)
      end
    end
  end

  for _, entry in ipairs(plugins) do
    table.sort(entry.neededBy)
  end

  table.sort(plugins, function(a, b)
    return a.name < b.name
  end)

  return plugins
end

-- the sections, by where the plugins come from: the tool's own first, then the user's, then those that OpenECS ships
local ORIGINS = {
  { origin = "tool", title = "This tool" },
  { origin = "user", title = "Your plugins" },
  { origin = "openecs", title = "OpenECS" },
}

local function stateText(entry)
  return entry.failed and "failed" or entry.enabled and "enabled" or "disabled"
end

-- names as a sentence: "a", "a and b", "a, b and c"
local function names(list)
  return #list < 2 and (list[1] or "") or table.concat(list, ", ", 1, #list - 1) .. " and " .. list[#list]
end

-- each panel's state is an object of Plugins, whose functions are methods
local Plugins = {}
Plugins.__index = Plugins

-- whether an origin's section shows open: while the list searches, every section with a plugin that matches does
function Plugins:isOpen(origin)
  return self.query ~= "" or not self.closed[origin]
end

-- the plugins that match the list's search, by name, description, state or the plugins they need and that need them; the list's items are
-- the plugins of the open sections, in the sections' order, which Up and Down choose
function Plugins:refresh()
  local chosen = self.items[self.selected]
  self.plugins, self.items = {}, {}

  for _, entry in ipairs(readPlugins()) do
    local texts = { entry.name, entry.description or "", entry.version or "", stateText(entry), table.concat(entry.depends or {}, " "), table.concat(entry.neededBy, " ") }

    if ui.matches(self.query, table.concat(texts, "\n")) then
      self.plugins[#self.plugins + 1] = entry
    end
  end

  for _, section in ipairs(ORIGINS) do
    for _, entry in ipairs(self.plugins) do
      if entry.origin == section.origin and self:isOpen(section.origin) then
        self.items[#self.items + 1] = entry
      end
    end
  end

  self.selected = math.min(math.max(self.selected, 1), math.max(#self.items, 1))

  for i, entry in ipairs(self.items) do
    if chosen and entry.name == chosen.name then
      self.selected = i
    end
  end

  self.panel:redraw()
end

-- a plugin's buttons, at the right of its row: Enable or Disable, and Reload; the core makes the change when the current pass of the main
-- loop ends, then emits ecs.pluginsChanged, which refreshes every list. A button that cannot act now is dimmed, and its tooltip says why
local function buttons(entry)
  local toggle

  if entry.enabled then
    local blocked = #entry.neededBy > 0
    toggle = ui.button("Disable", {
      id = "disable:" .. entry.name,
      disabled = blocked,
      tooltip = blocked and ("Needed by %s, which %s enabled: disable %s first"):format(names(entry.neededBy), #entry.neededBy == 1 and "is" or "are",
        #entry.neededBy == 1 and "it" or "them") or ("Disable " .. entry.name .. ", and close its panels"),
      onClick = function()
        ecs.plugins.disable(entry.name)
      end,
    })
  else
    toggle = ui.button("Enable", {
      id = "enable:" .. entry.name,
      tooltip = #(entry.depends or {}) > 0 and ("Enable " .. entry.name .. ", and " .. names(entry.depends) .. ", which it needs") or ("Enable " .. entry.name),
      onClick = function()
        ecs.plugins.enable(entry.name)
      end,
    })
  end

  local reloads = entry.enabled or entry.failed
  local reload = ui.button("Reload", {
    id = "reload:" .. entry.name,
    disabled = not reloads,
    tooltip = reloads and ("Read " .. entry.name .. "'s files again, and the plugins that need it") or "Only an enabled plugin reloads: enable it first",
    onClick = function()
      ecs.plugins.reload(entry.name)
    end,
  })

  return ui.row({ gap = 6 }, { toggle, reload })
end

-- what Return in the search does to the chosen plugin: Disable or Enable, as its button does, unless the button is dimmed
local function toggle(entry)
  if entry and entry.enabled and #entry.neededBy == 0 then
    ecs.plugins.disable(entry.name)
  elseif entry and not entry.enabled then
    ecs.plugins.enable(entry.name)
  end
end

-- a plugin's row: its name, version and state, and its buttons at the right; under them its description, the plugins it needs and the
-- enabled ones that need it. An enabled plugin's state and plugins are in colour, a disabled one's row is dimmed, and a failed one's state
-- is in the error's colour
local function row(entry)
  local dim = not entry.enabled and not entry.failed
  local color = dim and "textDim" or nil
  local depends = entry.depends or {}

  local children = {
    ui.row({ gap = 12 }, {
      ui.text(entry.name, { color = color }),
      ui.text(entry.version, { style = STYLES.note }),
      ui.text(stateText(entry), { style = not dim and not entry.failed and STYLES.heading or nil, color = entry.failed and "error" or color }),
      ui.space(),
      buttons(entry),
    }),
  }

  if entry.description ~= "" then
    children[#children + 1] = ui.text(entry.description, { style = STYLES.note, wrap = true })
  end

  if #depends > 0 then
    children[#children + 1] = ui.text("Needs " .. names(depends), { style = not dim and STYLES.heading or nil, color = color, wrap = true })
  end

  if #entry.neededBy > 0 then
    children[#children + 1] = ui.text("Needed by " .. names(entry.neededBy), { style = not dim and STYLES.heading or nil, color = color, wrap = true })
  end

  return ui.column({ style = STYLES.item, gap = 6 }, children)
end

-- the list's elements: the title, the search, then a section for each origin that has plugins, which a click on its heading opens and closes
function Plugins:view()
  local sections = {}

  for _, section in ipairs(ORIGINS) do
    local rows = {}

    for _, entry in ipairs(self.plugins) do
      if entry.origin == section.origin then
        rows[#rows + 1] = row(entry)
      end
    end

    if #rows > 0 then
      sections[#sections + 1] = ui.section(section.title, {
        id = "origin:" .. section.origin,
        open = self:isOpen(section.origin),
        onChange = function(open)
          self.closed[section.origin] = not open or nil
          self:refresh()
        end,
      }, rows)
    end
  end

  if #sections == 0 then
    local empty = self.query ~= "" and "No plugin matches the search." or "No other plugin is in the plugin folders."
    sections[1] = ui.text(empty, { color = "textDim", selectable = false })
  end

  return ui.column({ style = STYLES.view }, {
    ui.text("Plugins", { style = STYLES.title }),
    ui.search(self.query, {
      placeholder = "Search plugins",
      results = "list",
      onChange = function(query)
        self.query = query
        self:refresh()
      end,
      -- Return enables or disables the chosen plugin, as its first button does; a click on a row only chooses it
      onSubmit = function()
        toggle(self.items[self.selected])
      end,
    }),
    ui.list({
      id = "list",
      selected = self.selected,
      onSelect = function(index)
        self.selected = index
        self.panel:redraw()
      end,
    }, sections),
  })
end

function Plugins.create(panel, saved, version)
  local list = setmetatable({ panel = panel, plugins = {}, items = {}, selected = 1, closed = {}, query = "" }, Plugins)
  lists[panel] = list

  if version == STATE_VERSION and saved then
    for _, origin in ipairs(saved.closed or {}) do
      list.closed[origin] = true
    end
  end

  list:refresh()

  -- the list has the keys from the start, so Up, Down and Return work at once
  ui.edit(panel, "list")

  -- the plugin chosen last time is chosen again
  if version == STATE_VERSION and saved and saved.selected then
    for i, entry in ipairs(list.items) do
      if entry.name == saved.selected then
        list.selected = i
      end
    end
  end

  return list
end

function Plugins:destroy()
  lists[self.panel] = nil
end

function Plugins:saveState()
  local chosen, closed = self.items[self.selected], {}

  for origin in pairs(self.closed) do
    closed[#closed + 1] = origin
  end

  table.sort(closed)
  return { selected = chosen and chosen.name or nil, closed = closed }
end

function Plugins:event(event)
  -- plugins may have been installed since the list was drawn
  if event.type == "shown" then
    self:refresh()
  end
end

ecs.panel.registerType(ui.panelType({
  name = "list",
  title = "Plugins",
  stateVersion = STATE_VERSION,
  create = Plugins.create,
  destroy = Plugins.destroy,
  saveState = Plugins.saveState,
  view = Plugins.view,
  event = Plugins.event,
}))

ecs.event.subscribe("ecs.pluginsChanged", function()
  for _, list in pairs(lists) do
    list:refresh()
  end
end)

local services = {}

-- opens the plugin list, or shows the one that is open
function services.open()
  local openList = next(lists)

  if openList then
    lists[openList]:refresh()
    ecs.layout.focus(openList)
    return
  end

  local panel, message = ecs.layout.open("plugins.list")

  if not panel then
    ecs.log.warn(message or "Cannot open the plugin list.")
  end
end

ecs.service.register({
  open = { sig = "void()", doc = "Open Plugins", fn = services.open },
})

-- its key after the prefix, and its entry in the title bar's menu Tools
ecs.key.bind("prefix", ";", "plugins.open")
ecs.app.addMenuEntry("plugins.open")
