-- The launcher: lists the presets, and opens the tool of the one the user chooses (DESIGN 13), and under them OpenECS's folders, which it
-- opens in the system's file manager. It is built with the ui standard plugin.

local ecs = require("ecs")

local ui = require("ui")

-- ui's own styles, which the first-party views share so they look alike
local STYLES = ui.styles()

-- version of a list's saved state: the entry that was chosen, by its name or its folder's; ui keeps whether Folders is closed beside it
local STATE_VERSION = 5

-- OpenECS's folders and its log, as ecs.path.known names them, in the order the section shows them (DESIGN 16)
local FOLDERS = {
  { folder = "openecs", title = "OpenECS's folder", tooltip = "Everything of yours: settings, presets, plugins, the log and the tools' folders" },
  { folder = "tool", title = "This tool's folder", tooltip = "This tool's settings, its last session and its data" },
  { folder = "presets", title = "Your presets", tooltip = "The presets that you add, which the launcher lists" },
  { folder = "plugins", title = "Your plugins", tooltip = "The plugins that you add, which every tool finds" },
  { folder = "log", title = "The log", tooltip = "What OpenECS reported since it started" },
  { folder = "install", title = "OpenECS's program", tooltip = "The program, with the plugins and presets that it ships" },
}

local lists = {} -- every open list's state, by its panel handle

-- presets of tools used before come first, the most recently used first, then the others by name
local function readEntries()
  local presets = ecs.session.listPresets()

  table.sort(presets, function(a, b)
    if (a.lastUsed ~= nil) ~= (b.lastUsed ~= nil) then
      return a.lastUsed ~= nil
    end

    if a.lastUsed ~= b.lastUsed then
      return a.lastUsed > b.lastUsed
    end

    return a.name < b.name
  end)

  local entries = {}

  for _, preset in ipairs(presets) do
    local detail = preset.lastUsed and ("used " .. os.date("%Y-%m-%d %H:%M", preset.lastUsed)) or preset.name
    entries[#entries + 1] = { name = preset.name, path = preset.path, title = preset.appName, detail = detail }
  end

  return entries
end

-- the folders that OpenECS has, each with its path; one it does not have, as OpenECS's own folders in a test, is left out
local function readFolders()
  local folders = {}

  for _, folder in ipairs(FOLDERS) do
    local path = ecs.path.known(folder.folder)

    if path then
      folders[#folders + 1] = { folder = folder.folder, title = folder.title, tooltip = folder.tooltip, detail = path }
    end
  end

  return folders
end

-- each panel's state is an object of Launcher, whose functions are methods
local Launcher = {}
Launcher.__index = Launcher

-- whether an entry is the same as one chosen before: a tool by its name, a folder by which it is
local function same(entry, chosen)
  return chosen ~= nil and (entry.folder ~= nil and entry.folder == chosen.folder or entry.folder == nil and chosen.folder == nil and entry.name == chosen.name)
end

-- reads the list again, the tools and the folders that match the search by title, name, date or path, and keeps the chosen entry chosen
-- if it is still there, or chooses the first
function Launcher:refresh()
  self.entries, self.folders = {}, {}
  local shown = false

  for _, entry in ipairs(readEntries()) do
    if ui.matches(self.query, table.concat({ entry.title or "", entry.name or "", entry.detail or "" }, "\n")) then
      self.entries[#self.entries + 1] = entry
      shown = shown or same(entry, self.chosen)
    end
  end

  for _, folder in ipairs(readFolders()) do
    if ui.matches(self.query, table.concat({ folder.title, folder.detail }, "\n")) then
      self.folders[#self.folders + 1] = folder
      shown = shown or same(folder, self.chosen)
    end
  end

  if not shown then
    local first = self.entries[1] or self.folders[1]
    self.chosen = first and { name = first.name, folder = first.folder }
  end

  self.panel:redraw()
end

-- the chosen entry, a tool or a folder, or nil when none matches the search
function Launcher:chosenEntry()
  for _, entries in ipairs({ self.entries, self.folders }) do
    for _, entry in ipairs(entries) do
      if same(entry, self.chosen) then
        return entry
      end
    end
  end
end

-- opens an entry: a tool, which starts from its last session if it keeps one, or a folder in the system's file manager, or the log with
-- the system's program for it
local function open(entry)
  if not entry then
    return
  end

  if entry.folder then
    -- a file:// URL has a full path with slashes, which starts with one: /home on Linux, /C:/ on Windows
    local path = ecs.path.full(entry.detail)
    ecs.app.openURL("file://" .. (path:sub(1, 1) == "/" and "" or "/") .. path)
    return
  end

  local ok, message = ecs.session.openPreset(entry.path)

  if not ok then
    ecs.log.warn(message or "The entry is not opened.")
  end
end

-- a section of entries, with a list of its own, whose rows a click, or Return on the chosen one, opens
function Launcher:section(title, id, entries, rows, props)
  local chosen

  for index, entry in ipairs(entries) do
    chosen = same(entry, self.chosen) and index or chosen
  end

  props.id = id
  return ui.section(title, props, {
    ui.list({
      id = "list:" .. id,
      selected = chosen,
      onSelect = function(index)
        self.chosen = { name = entries[index].name, folder = entries[index].folder }
        self.panel:redraw()
      end,
      onClick = function(index)
        open(entries[index])
      end,
    }, rows),
  })
end

-- the list's elements: the search, a section of the tools, then a section of OpenECS's folders, each with a list of its own; ui keeps
-- whether Folders is closed, and a search shows it open (DESIGN 5)
function Launcher:view()
  local rows, sections = {}, {}

  for _, entry in ipairs(self.entries) do
    rows[#rows + 1] = ui.row({ style = STYLES.item }, {
      ui.text(entry.title),
      ui.text(entry.detail, { style = STYLES.note }),
    })
  end

  if #rows > 0 then
    sections[#sections + 1] = self:section("Tools", "tools", self.entries, rows, { fold = false })
  else
    local empty = self.query ~= "" and "No tool matches the search." or "There are no presets."
    sections[#sections + 1] = ui.text(empty, { color = "textDim" })
  end

  if #self.folders > 0 then
    local folderRows = {}

    for _, folder in ipairs(self.folders) do
      folderRows[#folderRows + 1] = ui.row({ style = STYLES.item, tooltip = folder.tooltip }, {
        ui.icon(folder.folder == "log" and "fileText" or "folder", { color = "accent" }),
        ui.text(folder.title),
        ui.text(folder.detail, { style = STYLES.note }),
      })
    end

    sections[#sections + 1] = self:section("Folders", "folders", self.folders, folderRows, { open = self.query ~= "" or nil })
  end

  return ui.column({ style = STYLES.view }, {
    ui.search(self.query, {
      placeholder = "Search tools",
      results = #self.entries > 0 and "list:tools" or "list:folders",
      onChange = function(query)
        self.query = query
        self:refresh()
      end,
      -- Return opens the chosen entry, so a search and Return open a tool or a folder
      onSubmit = function()
        open(self:chosenEntry())
      end,
    }),
    ui.scroll({ id = "list", grow = 1, gap = 8 }, sections),
  })
end

function Launcher.create(panel, saved, version)
  local list = setmetatable({ panel = panel, entries = {}, folders = {}, query = "" }, Launcher)
  lists[panel] = list

  -- the entry chosen last time is chosen again
  if version == STATE_VERSION and saved then
    list.chosen = saved.selected
  end

  list:refresh()

  -- the chosen entry's list has the keys from the start, so Up, Down and Return work at once
  local chosen = list:chosenEntry()

  if chosen then
    ui.edit(panel, chosen.folder and "list:folders" or "list:tools")
  end

  return list
end

function Launcher:destroy()
  lists[self.panel] = nil
end

function Launcher:saveState()
  return { selected = self.chosen }
end

function Launcher:event(event)
  if event.type == "shown" then
    self:refresh()
  end
end

ecs.panel.registerType(ui.panelType({
  name = "list",
  title = "Launcher",
  category = "Tool",
  stateVersion = STATE_VERSION,
  create = Launcher.create,
  destroy = Launcher.destroy,
  saveState = Launcher.saveState,
  view = Launcher.view,
  event = Launcher.event,
}))

local services = {}

-- every tool loads the launcher, so the user can go to another tool from any of them; an open list gets the focus instead of a second one
function services.open()
  -- the open one, in this workspace first, or a new one (OpenECS DESIGN 6.11)
  local panel, message = ecs.layout.openOrFocus("launcher.list")

  if not panel then
    ecs.log.warn(message or "Cannot open the launcher.")
  end
end

ecs.service.register({
  open = { sig = "void()", doc = "Open Launcher", fn = services.open },
})

-- its key after the prefix; the launcher is in the menu Panel, as every panel type is
ecs.key.bind("prefix", "/", "launcher.open")

