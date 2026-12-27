-- The launcher: lists the tools, by their presets, and those opened from elsewhere before, and opens the one the user chooses (DESIGN 13), or says
-- how to get a tool while there is none, and under them OpenECS's folders, which it opens in the system's file manager. It is built with the ui standard plugin.

local ecs = require("ecs")

local ui = require("ui")

-- ui's own styles, which the first-party views share so they look alike
local STYLES = ui.styles()

-- version of a list's saved state: the entry that was chosen, by its name, its folder's or its link's; ui keeps whether Folders is closed
-- beside it
local STATE_VERSION = 5

-- the page of the template, which a new tool starts from
local TEMPLATE = "https://github.com/omerfuyar/OpenECS-template"

-- OpenECS's folders and its log, as ecs.path.known names them, in the order the section shows them (DESIGN 16)
local FOLDERS = {
  { folder = "openecs", title = "OpenECS's folder", tooltip = "OpenECS data folder (settings, presets, plugins, logs, and tools)" },
  { folder = "tool", title = "This tool's folder", tooltip = "This tool's settings, session, and data folder" },
  { folder = "presets", title = "Your presets" },
  { folder = "plugins", title = "Your plugins", tooltip = "Plugins that every tool can use" },
  { folder = "log", title = "The log", tooltip = "Log file from this session" },
  { folder = "install", title = "OpenECS's program" },
}

-- the way to a tool whose preset is anywhere on the computer, which ends the tools
local OPEN = { link = "preset", icon = "fileCode", title = "Open a preset…", detail = "any preset.lua on this computer" }

local lists = {} -- every open list's state, by its panel handle

-- the tools whose presets a name finds, and those of presets in other folders that were opened before; in each, those used before come first, the
-- most recently used first, then the others by name
local function readTools()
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

  local tools, opened = {}, {}

  for _, preset in ipairs(presets) do
    -- no name finds a preset outside the presets' folders, so its tool says where it is
    local folder = preset.name == preset.path and preset.path:match("^.*/") or nil
    local detail = folder or preset.name

    if preset.lastUsed then
      detail = "used " .. os.date("%Y-%m-%d %H:%M", preset.lastUsed) .. (folder and ", " .. folder or "")
    end

    local list = folder and opened or tools
    list[#list + 1] = { name = preset.name, path = preset.path, icon = "window", title = preset.appName, detail = detail, tooltip = preset.path }
  end

  return tools, opened
end

-- the ways to a first tool, which stand above Open a preset… while there is no tool: the template's page, and the examples, where OpenECS came
-- with them
local function readLinks()
  local examples = ecs.path.known("examples")
  local links = { { link = "template", icon = "folderPackage", title = "The template on GitHub", detail = TEMPLATE } }

  if examples then
    links[#links + 1] = { link = "examples", icon = "folder", title = "The folder of the examples", detail = examples, tooltip = examples }
  end

  return links
end

-- the folders that OpenECS has, each with its path; one it does not have, as OpenECS's own folders in a test, is left out
local function readFolders()
  local folders = {}

  for _, folder in ipairs(FOLDERS) do
    local path = ecs.path.known(folder.folder)

    if path then
      folders[#folders + 1] = { folder = folder.folder, icon = folder.folder == "log" and "fileText" or "folder", title = folder.title, tooltip = (folder.tooltip and folder.tooltip .. "\n" or "") .. path, detail = path }
    end
  end

  return folders
end

-- each panel's state is an object of Launcher, whose functions are methods
local Launcher = {}
Launcher.__index = Launcher

-- what names an entry where it is chosen: a tool's name, a folder's or a link's
local function nameOf(entry)
  return { name = entry.name, folder = entry.folder, link = entry.link }
end

-- whether an entry is the same as one chosen before
local function same(entry, chosen)
  return chosen ~= nil and entry.name == chosen.name and entry.folder == chosen.folder and entry.link == chosen.link
end

-- reads the tools and the folders again, and shows them
function Launcher:refresh()
  self.tools, self.opened = readTools()
  self.places = readFolders()
  self:search()
end

-- the entries that match the search by title, name, date or path
function Launcher:matching(entries)
  local found = {}

  for _, entry in ipairs(entries) do
    if ui.matches(self.query, table.concat({ entry.title, entry.name or "", entry.detail }, "\n")) then
      found[#found + 1] = entry
    end
  end

  return found
end

-- shows the tools, or while there is none the ways to one, and the folders, as the search finds them; the way to another tool ends the last
-- section of tools. The chosen entry stays chosen if it is still there, or else the first is
function Launcher:search()
  self.linked = #self.tools == 0 and #self.opened == 0 and self.query == ""
  local tools, opened = self.linked and readLinks() or { unpack(self.tools) }, { unpack(self.opened) }
  local last = #self:matching(opened) > 0 and opened or tools
  last[#last + 1] = OPEN
  self.entries, self.before, self.folders = self:matching(tools), self:matching(opened), self:matching(self.places)
  self.failure = nil

  if not self:chosenEntry() then
    local first = self.entries[1] or self.before[1] or self.folders[1]
    self.chosen = first and nameOf(first)
  end

  self.panel:redraw()
end

-- the chosen entry, a tool, a link or a folder, and the list that it is in, or nil when none matches the search
function Launcher:chosenEntry()
  for _, section in ipairs({ { "tools", self.entries }, { "opened", self.before }, { "folders", self.folders } }) do
    for _, entry in ipairs(section[2]) do
      if same(entry, self.chosen) then
        return entry, "list:" .. section[1]
      end
    end
  end
end

-- opens a folder in the system's file manager, or a file, such as the log, with the system's program for it; gives whether it could
local function openPath(path)
  -- a file:// URL has a full path with slashes, which starts with one: /home on Linux, /C:/ on Windows. What a URL does not hold, such as a blank
  -- or #, goes by its bytes
  local full = ecs.path.full(path)
  local escaped = full:gsub("[^%w/:._~-]", function(character)
    return ("%%%02X"):format(character:byte())
  end)
  return ecs.app.openURL("file://" .. (full:sub(1, 1) == "/" and "" or "/") .. escaped)
end

-- shows above the list why an entry is not opened, until the next one is; the core's messages start small, as they go into others
function Launcher:tell(ok, message)
  self.failure = not ok and message:sub(1, 1):upper() .. message:sub(2) .. "." or nil
  self.panel:redraw()
end

-- asks for a preset's file, and opens its tool; the dialog starts at the examples, which show what a preset is
function Launcher:choosePreset()
  local desc = { type = "openFile", filters = { { name = "Presets", pattern = "lua" } }, location = ecs.path.known("examples") }

  self:tell(ecs.dialog.show(desc, function(files)
    -- the panel may be closed while the dialog waits
    if files and lists[self.panel] == self then
      self:tell(ecs.session.openPreset(files[1]))
    end
  end))
end

-- opens an entry: a tool, which starts from its last session if it keeps one, a folder or the log, or a link
function Launcher:open(entry)
  if not entry then
    return
  elseif entry.link == "preset" then
    self:choosePreset()
  elseif entry.link == "template" then
    self:tell(ecs.app.openURL(TEMPLATE), ("the system did not open %s"):format(TEMPLATE))
  elseif entry.folder or entry.link then
    self:tell(openPath(entry.detail), ("the system did not open %s"):format(entry.detail))
  else
    self:tell(ecs.session.openPreset(entry.path))
  end
end

-- opens the menu of a tool that was opened before, which takes it out of the list; its preset, and what the tool keeps, stay
function Launcher:openMenu(entry)
  self.panel:openMenu({
    { label = "Remove from the list", onClick = function()
      local ok, message = ecs.session.forgetPreset(entry.path)
      self:refresh()
      self:tell(ok, message)
    end },
  })
end

-- a section of entries, with a list of its own, whose rows a click, or Return on the chosen one, opens; note is a text above the list, if any
function Launcher:section(title, id, entries, props, note)
  local rows, chosen = {}, nil

  for index, entry in ipairs(entries) do
    chosen = same(entry, self.chosen) and index or chosen
    rows[index] = ui.row({ style = STYLES.item, tooltip = entry.tooltip }, {
      ui.icon(entry.icon, { color = "accent" }),
      ui.text(entry.title),
      -- one line, which ends with an ellipsis where the row is too narrow; the tooltip has the whole path
      ui.text(entry.detail, { style = STYLES.note, maxLines = 1 }),
    })
  end

  props.id = id
  return ui.section(title, props, {
    note and ui.text(note, { color = "textDim", wrap = true }) or false,
    ui.list({
      id = "list:" .. id,
      selected = chosen,
      onSelect = function(index)
        self.chosen = nameOf(entries[index])
        self.panel:redraw()
      end,
      onClick = function(index)
        self:open(entries[index])
      end,
      onMenu = id == "opened" and function(index)
        if index and entries[index].path then
          self:openMenu(entries[index])
        end
      end or nil,
    }, rows),
  })
end

-- the list's elements: the search, a section of the tools, or of the ways to a first one, one of those opened before, then a section of OpenECS's
-- folders, each with a list of its own; ui keeps whether Folders is closed, and a search shows it open (DESIGN 5)
function Launcher:view()
  local sections = {}

  if self.failure then
    sections[1] = ui.notice("error", self.failure)
  end

  if #self.entries > 0 then
    local note = self.linked and (ecs.path.known("examples") and "No tools yet. Make one from the template, or open an example's preset.lua:"
      or "No tools yet. Make one from the template:") or nil
    sections[#sections + 1] = self:section("Tools", "tools", self.entries, { fold = false }, note)
  elseif #self.before == 0 then
    sections[#sections + 1] = ui.text(#self.folders > 0 and "No tool matches the search." or "Nothing matches the search.", { color = "textDim" })
  end

  if #self.before > 0 then
    sections[#sections + 1] = self:section("Opened before", "opened", self.before, { fold = false })
  end

  if #self.folders > 0 then
    sections[#sections + 1] = self:section("Folders", "folders", self.folders, { open = self.query ~= "" or nil })
  end

  return ui.column({ style = STYLES.view }, {
    ui.search(self.query, {
      placeholder = "Search tools and folders",
      results = #self.entries > 0 and "list:tools" or #self.before > 0 and "list:opened" or "list:folders",
      onChange = function(query)
        self.query = query
        self:search()
      end,
      -- Return opens the chosen entry, so a search and Return open a tool or a folder
      onSubmit = function()
        self:open(self:chosenEntry())
      end,
    }),
    ui.scroll({ id = "list", grow = 1, gap = 8 }, sections),
  })
end

function Launcher.create(panel, saved, version)
  local list = setmetatable({ panel = panel, query = "" }, Launcher)
  lists[panel] = list

  -- the entry chosen last time is chosen again
  if version == STATE_VERSION and saved then
    list.chosen = saved.selected
  end

  list:refresh()

  -- the chosen entry's list has the keys from the start, so Up, Down and Return work at once
  local chosen, inList = list:chosenEntry()

  if chosen then
    ui.edit(panel, inList)
  end

  return list
end

function Launcher:destroy()
  lists[self.panel] = nil
end

function Launcher:saveState()
  return { selected = self.chosen }
end

-- what a test reads of the panel (OpenECS DESIGN 4.1)
function Launcher:testState()
  local function read(entries)
    local shown = {}

    for i, entry in ipairs(entries) do
      shown[i] = { title = entry.title, detail = entry.detail }
    end

    return shown
  end

  return {
    failure = self.failure,
    entries = read(self.entries),
    before = read(self.before),
    rects = { tools = ui.rect(self.panel, "list:tools"), opened = ui.rect(self.panel, "list:opened"), folders = ui.rect(self.panel, "list:folders") },
  }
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
  testState = Launcher.testState,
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

