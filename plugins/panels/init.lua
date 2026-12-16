-- The panel list: every panel type of the tool, by the plugin that registered it, and opens the one the user chooses (DESIGN 14).
-- It also gives the spacer, a plain panel that fills a place in the layout, such as a split's other side.
-- It is built with the ui standard plugin.

local ecs = require("ecs")

local ui = require("ui")

-- ui's own styles, which the first-party views share so they look alike
local STYLES = ui.styles()

-- version of a list's saved state: the panel type that was chosen; ui keeps the closed sections beside it
local STATE_VERSION = 2

local lists = {} -- every open list's state, by its panel handle
local target -- the panel that had the focus when the list was opened; a chosen type opens in its group

-- every panel type but the list's own, by plugin, then by title
local function readTypes()
  local types = {}

  for _, entry in ipairs(ecs.panel.listTypes()) do
    if entry.name ~= "panels.list" then
      types[#types + 1] = entry
    end
  end

  return types
end

-- each panel's state is an object of Panels, whose functions are methods
local Panels = {}
Panels.__index = Panels

-- reads the types again, those that match the search by title, name, plugin or description; the chosen one stays chosen while it shows,
-- or the first is chosen
function Panels:refresh()
  self.types = {}
  local shown = false

  for _, entry in ipairs(readTypes()) do
    if ui.matches(self.query, table.concat({ entry.title or "", entry.name, entry.plugin or "", entry.description or "" }, "\n")) then
      self.types[#self.types + 1] = entry
      shown = shown or entry.name == self.chosen
    end
  end

  if not shown then
    self.chosen = self.types[1] and self.types[1].name
  end

  self.panel:redraw()
end

-- the chosen type, or nil when none matches the search
function Panels:chosenType()
  for _, entry in ipairs(self.types) do
    if entry.name == self.chosen then
      return entry
    end
  end
end

-- opens a panel of a type in the group of the panel that had the focus, or where the core places new panels if that panel is gone
local function open(entry)
  if not entry then
    return
  end

  local ok, panel, message = pcall(ecs.layout.open, entry.name, nil, target, "center")

  if not ok or not panel then
    panel, message = ecs.layout.open(entry.name)
  end

  if not panel then
    ecs.log.warn(message or ("Cannot open a panel of '" .. entry.name .. "'."))
  end
end

-- the list's elements: the search, then for each plugin a section of its name, with its description and a list of its panel types, which a
-- click, or Return on the chosen one, opens; ui keeps which sections are closed, and a search shows them all open (DESIGN 5)
function Panels:view()
  local sections, group = {}, {}
  local searching = self.query ~= "" or nil

  for i, entry in ipairs(self.types) do
    group[#group + 1] = entry

    -- a section takes its children when it is made, so each plugin's is made once its types are known
    if i == #self.types or entry.plugin ~= self.types[i + 1].plugin then
      local types, rows, chosen = group, {}, nil

      for index, each in ipairs(types) do
        rows[index] = ui.row({ style = STYLES.item }, {
          ui.text(each.title),
          ui.text(each.name, { style = STYLES.note }),
        })
        chosen = each.name == self.chosen and index or chosen
      end

      local children = {}

      if entry.description ~= "" then
        children[1] = ui.text(entry.description, { style = STYLES.note, wrap = true })
      end

      children[#children + 1] = ui.list({
        id = "list:" .. entry.plugin,
        selected = chosen,
        onSelect = function(index)
          self.chosen = types[index].name
          self.panel:redraw()
        end,
        onClick = function(index)
          open(types[index])
        end,
      }, rows)
      sections[#sections + 1] = ui.section(entry.plugin, { id = "plugin:" .. entry.plugin, open = searching }, children)
      group = {}
    end
  end

  if #sections == 0 then
    local empty = self.query ~= "" and "No panel type matches the search." or "The tool's plugins have no panel types."
    sections[1] = ui.text(empty, { color = "textDim" })
  end

  return ui.column({ style = STYLES.view }, {
    ui.search(self.query, {
      placeholder = "Search panels",
      results = self.types[1] and "list:" .. self.types[1].plugin or nil,
      onChange = function(query)
        self.query = query
        self:refresh()
      end,
      -- Return opens the chosen type, so a search and Return open a panel
      onSubmit = function()
        open(self:chosenType())
      end,
    }),
    ui.scroll({ id = "list", grow = 1, gap = 8 }, sections),
  })
end

function Panels.create(panel, saved, version)
  local list = setmetatable({ panel = panel, types = {}, query = "" }, Panels)
  lists[panel] = list

  -- the type chosen last time is chosen again
  if version == STATE_VERSION and saved then
    list.chosen = saved.selected
  end

  list:refresh()

  -- the chosen type's list has the keys from the start, so Up, Down and Return work at once
  local chosen = list:chosenType()

  if chosen then
    ui.edit(panel, "list:" .. chosen.plugin)
  end

  return list
end

function Panels:destroy()
  lists[self.panel] = nil
end

function Panels:saveState()
  return { selected = self.chosen }
end

function Panels:event(event)
  -- plugins may have registered types since the list was drawn
  if event.type == "shown" then
    self:refresh()
  end
end

ecs.panel.registerType(ui.panelType({
  name = "list",
  title = "Panels",
  category = "Tool",
  -- the menu Panel opens the list as its key does, so a type chosen in it opens beside the panel that had the focus
  open = "panels.open",
  stateVersion = STATE_VERSION,
  create = Panels.create,
  destroy = Panels.destroy,
  saveState = Panels.saveState,
  view = Panels.view,
  event = Panels.event,
}))

-- the spacer is a plain panel of the theme's panel colour, which fills a place in the layout, such as a split's other side
local Spacer = {}
Spacer.__index = Spacer

function Spacer.create(panel)
  return setmetatable({ panel = panel }, Spacer)
end

function Spacer:view()
  return ui.column({ style = STYLES.view }, {})
end

ecs.panel.registerType(ui.panelType({
  name = "spacer",
  title = "Spacer",
  category = "Layout",
  create = Spacer.create,
  view = Spacer.view,
}))

-- the panel types of a plugin that is enabled or disabled show at once
ecs.event.subscribe("ecs.pluginsChanged", function()
  for _, list in pairs(lists) do
    list:refresh()
  end
end)

local services = {}

-- opens the panel list, or shows the one that is open; the panel that had the focus is where a chosen type opens
function services.open()
  local focus = ecs.layout.getFocus()

  if focus and not lists[focus] then
    target = focus
  end

  -- the open one, in this workspace first, or a new one (OpenECS DESIGN 6.11)
  local panel, message = ecs.layout.openOrFocus("panels.list")

  if panel and lists[panel] then
    lists[panel]:refresh()
  elseif not panel then
    ecs.log.warn(message or "Cannot open the panel list.")
  end
end

ecs.service.register({
  open = { sig = "void()", doc = "Open Panels", fn = services.open },
})

-- its key after the prefix; the list is in the menu Panel too, as every panel type is
ecs.key.bind("prefix", ".", "panels.open")

