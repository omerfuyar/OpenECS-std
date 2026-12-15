-- The files panel: the files of one folder, apart from what starts with a dot, as a tree of its folders beside a grid of the chosen
-- folder's folders and files. It makes folders and files, renames and moves them, and deletes them after asking. fs's kinds of file say
-- what each file is: its picture, how it opens and which files New makes (DESIGN 10). The tool that uses it gives the folder, and says
-- with handlers what a click and a rename do besides (DESIGN 29). Each change it makes is a record of history's, so Ctrl+Z takes it back
-- (DESIGN 29, 34).

local ecs = require("ecs")
local ui = require("ui")
local fs = require("fs")
local process = require("process")
local history = require("history")

local STYLES = ui.styles()
local STATE_VERSION = 2

local folder = "" -- the shown folder, ending with a slash
local watching = nil -- the watch of the folder, or nil
local panels = {} ---@type table<ecs.Panel, table>

local handlers = {} ---@type files.Handlers
local menu
local given = nil -- the history that the tool gives (setHistory), or nil for the tool's default one

-- the marks that plugins give files and folders, each plugin's by the source it names (setMarks), and of them, the mark of each full path
-- and the colour of a dot for each folder that holds a marked file (DESIGN 29)
local marksBy = {} ---@type table<string, files.Marks>
local marked = {} ---@type table<string, files.Mark>
local dots = {} ---@type table<string, string>

-- whether a file opens: a plugin opens its kind (DESIGN 10), or the tool's open does
local function opens(path)
  return fs.kindOf(path)?.opens == true or handlers.open ~= nil
end

-- every files panel draws again when it comes (redrawOn)
ecs.event.declare("changed", "The shown folder's files changed, or another folder is shown")

-- each folder's entries without the hidden ones, folders first, then files, each by name; listed once, and again when its watch fires
local listed = {}

local function entriesOf(dir)
  local entries = listed[dir]
  if entries then
    return entries
  end
  entries = {}
  for _, entry in ipairs(fs.list(folder .. dir, "") or {}) do
    if entry.name:sub(1, 1) ~= "." then
      entries[#entries + 1] = entry
    end
  end
  table.sort(entries, function(a, b)
    if (a.type == "folder") ~= (b.type == "folder") then
      return a.type == "folder"
    end
    return a.name < b.name
  end)
  listed[dir] = entries
  return entries
end

local function pathOf(dir, name)
  return dir == "" and name or (dir .. "/" .. name)
end

-- forgets the entries of a folder and of the folders in it, so they are listed again
local function forget(dir)
  for listedDir in pairs(listed) do
    if listedDir == dir or listedDir:sub(1, #dir + 1) == dir .. "/" then
      listed[listedDir] = nil
    end
  end
end

-- watches the folder and the folders in it, which fs's recursive watch follows as they come and go; a change's folder is the folder's path and
-- the path in it, ending with a slash, and its name is empty when the whole folder changed, at "overflow" or "gone"
local function watch()
  watching = fs.watch(folder, function(at, name, kind)
    local dir = at:sub(#folder + 1, -2)
    if name == "" then
      listed = {}
    else
      listed[dir] = nil
      if kind == "removed" then
        forget(pathOf(dir, name))
      end
    end
    ecs.event.emit("files.changed")
  end, true)
  -- what came before the watch started is listed after it, so no change falls between
  listed = {}
end

local function setFolder(path)
  if watching then
    watching:stop()
    watching = nil
  end
  listed = {}
  folder = path
  if folder ~= "" then
    watch()
  end
  ecs.event.emit("files.changed")
end

local function isFolder(path)
  local info = fs.info(folder .. path)
  return info ~= nil and info.type == "folder"
end

-- whether a folder holds a folder that the panel shows
local function hasFolders(dir)
  for _, entry in ipairs(entriesOf(dir)) do
    if entry.type == "folder" then
      return true
    end
  end
  return false
end

-- A folder's name in the tree with its mark after it: its own letter, or a dot when it holds a marked file, in the mark's colour (setMarks).
local function markedLabel(path, name)
  local mark = marked[folder .. path] or dots[folder .. path] and { letter = "•", color = dots[folder .. path] }
  return mark and { name, { text = " " .. mark.letter, bold = true, color = mark.color } } or name
end

-- The tree's nodes for a folder: its folders, by name. A folder's children are made only when open names it; a folder without folders
-- has none, so it shows no arrow.
local function folderNodes(dir, open)
  local list = {}
  for _, entry in ipairs(entriesOf(dir)) do
    if entry.type == "folder" then
      local path = pathOf(dir, entry.name)
      local children = nil
      if hasFolders(path) then
        children = open[path] and folderNodes(path, open) or {}
      end
      list[#list + 1] = { id = path, label = markedLabel(path, entry.name), children = children }
    end
  end
  return list
end

-- Every file and folder under a folder whose name matches a search (ui.matches), for the grid's search: each a node of its path and name,
-- and children when it is a folder.
local function found(dir, search, out)
  for _, entry in ipairs(entriesOf(dir)) do
    local path = pathOf(dir, entry.name)
    if ui.matches(search, entry.name) then
      out[#out + 1] = { id = path, label = entry.name, children = entry.type == "folder" and {} or nil }
    end
    if entry.type == "folder" then
      found(path, search, out)
    end
  end
  return out
end

-- a folder's path that ends with a slash, or is empty for the top, from a node's id in the tree, which has no slash at its end
local function dirOf(id)
  return id == "" and "" or id .. "/"
end

-- Takes the marks of a source, and works out every path's mark, the first source's by name where two mark one path, and the dot of each
-- folder above a marked path, in the colour of the first such path by name; every files panel draws again (DESIGN 29).
local function setMarks(source, marks)
  ecs.check(type(source) == "string" and source ~= "", "files.setMarks takes a source's name.")
  ecs.check(type(marks) == "table", "files.setMarks takes a table of marks by path.")
  marksBy[source] = next(marks) and marks or nil
  local sources, paths = {}, {}
  for name in pairs(marksBy) do
    sources[#sources + 1] = name
  end
  table.sort(sources)
  marked, dots = {}, {}
  for _, name in ipairs(sources) do
    for path, mark in pairs(marksBy[name]) do
      if type(path) == "string" and type(mark) == "table" and not marked[path] then
        marked[path] = { letter = tostring(mark.letter or ""), color = mark.color or "accent" }
        paths[#paths + 1] = path
      end
    end
  end
  table.sort(paths)
  for _, path in ipairs(paths) do
    local above = path:match("^(.*)/[^/]*$")
    while above and above ~= "" and not dots[above] do
      dots[above] = marked[path].color
      above = above:match("^(.*)/[^/]*$")
    end
  end
  for panel in pairs(panels) do
    panel:redraw()
  end
end

-- A free full path for a file: its own, or with a number before its ending, "apple 2.png".
local function freeFull(path)
  local dir, name = path:match("^(.*/)([^/]*)$")
  local base, ending = name:match("^(.+)(%.[^.]*)$")
  base, ending = base or name, base and ending or ""
  local n = 1
  while fs.info(path) do
    n += 1
    path = ("%s%s %d%s"):format(dir, base, n, ending)
  end
  return path
end

-- A free path for a file of this name in a folder of the panel's.
local function freePath(dir, name)
  return freeFull(folder .. dir .. name):sub(#folder + 1)
end

-- History (DESIGN 29, 34): each change that a panel makes is a record of the history that the tool gives, or of the tool's default one, so
-- Ctrl+Z takes it back. A delete keeps a copy of what it sends to the trash, and an undone New keeps what it made, in the tool's data folder
-- while the tool runs, so an undo or a redo brings it back.

-- the history that a change goes into: the tool's own for the files, or the tool's default one; nil when there is neither
local function historyOf()
  return given or history.getDefault()
end

local keeping = nil -- the folder of the copies, made when the first is kept
local keptCount = 0 -- how many copies were kept, which names each one's folder

-- A free path for a copy that the plugin keeps, of a file or a folder of this name, or nil when the tool has no data folder. The first one
-- removes the copies that a run before left.
local function keepPath(name)
  if not keeping then
    local data = ecs.path.data()
    if not data then
      return nil
    end
    keeping = data .. "files/kept/"
    fs.remove(keeping)
  end
  keptCount += 1
  return ("%s%d/%s"):format(keeping, keptCount, name)
end

-- the copies go when the plugin stops, as the records that bring them back go with it
ecs.plugin.register({
  destroy = function()
    if keeping then
      fs.remove(keeping)
    end
  end,
})

-- a step of a record that fails raises its why, so history reports it and clears the history, as its records may no longer match the files
local function must(ok, why)
  if not ok then
    error(tostring(why), 0)
  end
end

-- after an undo or a redo, the panels list the folder again
local function changedByHistory()
  listed = {}
  ecs.event.emit("files.changed")
end

-- Records a change in the history, with the functions that take it back and make it again; nothing when there is no history.
local function record(label, undo, redo)
  local into = historyOf()
  if into then
    history.push(into, label, "", {}, function()
      undo()
      changedByHistory()
    end, function()
      redo()
      changedByHistory()
    end, nil)
  end
end

-- Renames or moves a file of the folder, with the tool's rename when it gives one.
local function moveIn(from, to)
  if handlers.rename then
    return handlers.rename(from, to)
  end
  return fs.move(folder .. from, folder .. to)
end

-- Records a rename or a move in the folder at: its undo moves it back, with the tool's rename while the folder shows, and the panels take
-- their folders along.
local function recordMove(at, from, to)
  local function move(a, b)
    if at == folder then
      must(moveIn(a, b))
    else
      must(fs.move(at .. a, at .. b))
    end
    for _, state in pairs(panels) do
      state:moved(a, b)
    end
  end
  local fromDir, toDir = from:match("^(.*/)[^/]*$") or "", to:match("^(.*/)[^/]*$") or ""
  local label = fromDir == toDir and ("Rename %s to %s"):format(from, to:match("[^/]*$"))
    or ("Move %s into %s"):format(from, toDir == "" and "the top" or toDir:sub(1, -2))
  record(label, function()
    move(to, from)
  end, function()
    move(from, to)
  end)
end

-- Records files and folders that were made, by their full paths: an undo moves each into a kept folder, and a redo moves it back.
local function recordMade(label, made)
  if not ecs.path.data() then
    return
  end
  local kept = {}
  record(label, function()
    for i, path in ipairs(made) do
      kept[i] = keepPath(path:match("[^/]*$"))
      must(kept[i] ~= nil, "The tool has no data folder to keep " .. path .. " in.")
      must(fs.move(path, kept[i]))
    end
  end, function()
    for i, path in ipairs(made) do
      must(fs.move(kept[i], path))
    end
  end)
end

-- Records a delete of a full path whose copy was kept: an undo copies it back, beside a file that took its name meanwhile under a free name,
-- and a redo keeps a new copy and sends it to the trash again.
local function recordDelete(label, path, copy)
  record(label, function()
    path = freeFull(path)
    must(fs.copy(copy, path))
  end, function()
    must(fs.remove(copy))
    must(fs.copy(path, copy))
    must(fs.trash(path))
  end)
end

-- The names in a folder of the panel's, which a New compares with those after it to tell what it made.
local function namesIn(dir)
  local names = {}
  for _, entry in ipairs(fs.list(folder .. dir, "") or {}) do
    names[entry.name] = true
  end
  return names
end

-- each panel's state is an object of Files, whose functions are methods
local Files = {}
Files.__index = Files

-- after the panel's own change of the folder, its entries are listed again at once, without waiting for the watch
function Files:say(ok, message)
  listed = {}
  self.message = not ok and message or nil
  self.panel:redraw()
end

-- Shows a file or folder chosen in the system's file manager, with process (DESIGN 20).
function Files:reveal(path)
  local shown, err = process.reveal(folder .. path)
  if not shown then
    self:say(false, "The file manager did not show it: " .. tostring(err))
  end
end

-- Shows a folder in the grid, which ends with a slash or is empty for the top, and chooses it in the tree: the folders above it open, and
-- the tree scrolls to it after the next show.
function Files:showFolder(dir)
  self.dir, self.selected, self.treeChosen = dir, nil, nil
  self.open[""] = true
  local above = ""
  for part in dir:gmatch("([^/]+)/") do
    if above ~= "" then
      self.open[above:sub(1, -2)] = true
    end
    above ..= part .. "/"
  end
  self.revealingFolder = dir == "" and "" or dir:sub(1, -2)
end

-- A rename or a move of a folder takes the grid's folder and the tree's open folders in it along.
function Files:moved(from, to)
  local function along(path)
    if path == from then
      return to
    elseif path:sub(1, #from + 1) == from .. "/" then
      return to .. path:sub(#from + 1)
    end
    return path
  end
  if self.dir ~= "" then
    self.dir = along(self.dir:sub(1, -2)) .. "/"
  end
  if self.treeChosen and self.treeChosen ~= "" then
    self.treeChosen = along(self.treeChosen)
  end
  if self.selected then
    self.selected = along(self.selected)
  end
  local open = {}
  for path in pairs(self.open) do
    open[along(path)] = true
  end
  self.open = open
end

-- Renames or moves a file or a folder of the folder, as Rename and a drag do, and records it (History).
function Files:rename(from, to)
  if to == "" or to == from then
    return
  end
  if fs.info(folder .. to) then
    return self:say(false, to .. " is there already.")
  end
  local ok, why = moveIn(from, to)
  self:say(ok, why)
  if not ok then
    return
  end
  for _, state in pairs(panels) do
    state:moved(from, to)
  end
  self.selected = to
  recordMove(folder, from, to)
  ecs.event.emit("files.changed")
end

-- Files dropped on a folder of the panel's, dir, which ends with a slash or is empty: a file of the folder moves there, with the
-- tool's rename when it has one, and a file from elsewhere is copied there, under a free name.
function Files:dropFiles(paths, dir)
  if type(paths) ~= "table" or folder == "" then
    return
  end
  local changed, copied = false, {}
  for _, path in ipairs(paths) do
    -- full paths, so a path that leaves the folder through .. is not taken for one in it (OpenECS DESIGN 16)
    path = ecs.path.full(tostring(path))
    local name = path:match("([^/]+)$")
    local root = ecs.path.full(folder)
    if name and path:sub(1, #root) == root then
      local from = path:sub(#root + 1)
      local to = dir .. name
      if to ~= from and dir:sub(1, #from + 1) ~= from .. "/" then
        self:rename(from, to)
        changed = true
      end
    elseif name then
      local to = freePath(dir, name)
      local ok, why = fs.copy(path, folder .. to)
      self:say(ok, why)
      if ok then
        self.selected = to
        copied[#copied + 1] = folder .. to
      end
      changed = true
    end
  end
  if #copied > 0 then
    recordMade(#copied == 1 and "Add " .. copied[1]:sub(#folder + 1) or ("Add %d files"):format(#copied), copied)
  end
  if changed then
    if dir ~= "" then
      self.open[dir:sub(1, -2)] = true
    end
    ecs.event.emit("files.changed")
  end
end

-- Data dropped on a folder of the panel's, dir: a list of files as dropFiles takes it, and another type through the tool's handler of
-- that type, which gets the value and the folder (DESIGN 29).
function Files:drop(dataType, value, dir)
  if dataType == "file-list" then
    self:dropFiles(value, dir)
  elseif handlers.drops and handlers.drops[dataType] and folder ~= "" then
    self:say(handlers.drops[dataType](value, dir))
  end
end

-- The types of data that a files panel takes: lists of files, and those that the tool's handlers name, in the order of their names.
local function dropTypes()
  local types = { "file-list" }
  for dataType in pairs(handlers.drops or {}) do
    if dataType ~= "file-list" then
      types[#types + 1] = dataType
    end
  end
  table.sort(types)
  return types
end

-- The folder that a drop on a tile goes into: a folder's own, or the file's folder.
local function dropFolder(id)
  if isFolder(id) then
    return id .. "/"
  end
  return id:match("^(.*/)[^/]*$") or ""
end

-- Deletes a file or a folder of the folder after asking: it goes to the system's trash, and a copy is kept for an undo (History).
function Files:delete(path)
  if not path or path == "" then
    return
  end
  local note = handlers.deleteNote and handlers.deleteNote(path)
  local answer = ecs.dialog.showMessage("Delete " .. path, "Delete " .. path .. "?" .. (note and note ~= "" and ("\n" .. note) or ""),
    { "Delete", "Cancel" })
  if answer ~= 1 then
    return
  end
  local full = folder .. path
  local copy = historyOf() and keepPath(path:match("[^/]*$")) or nil
  local copied, notKept = false, nil
  if copy then
    copied, notKept = fs.copy(full, copy)
  end
  local ok, why = fs.trash(full)
  self:say(ok, why)
  if not ok then
    if copy and copied then
      fs.remove(copy)
    end
    return
  end
  if copy and copied then
    recordDelete("Delete " .. path, full, copy)
  elseif copy then
    self:say(false, "It is in the trash, and no undo brings it back: " .. tostring(notKept))
  end
  if self.selected == path then
    self.selected = nil
  end
  if self.treeChosen == path then
    self.treeChosen = nil
  end
  ecs.event.emit("files.changed")
end

-- makes a file of a kind, or renames the chosen file, with the name that the field took
function Files:finish(asking, name)
  if name == "" then
    return self:say(false, "Type a name first.")
  end
  if asking.kind == "rename" then
    local to = name:find("/", 1, true) and name or ((asking.path:match("^(.*/)[^/]*$") or "") .. name)
    return self:rename(asking.path, to)
  end
  local path = asking.folder .. name
  -- what the folder holds after it, and not before, is what New made: a kind's make may add an ending, and a name with folders makes them
  local before = namesIn(asking.folder)
  local ok, why
  if asking.kind == "folder" then
    ok, why = fs.makeFolder(folder .. path)
  elseif asking.kind == "file" then
    if fs.info(folder .. path) then
      return self:say(false, path .. " is there already.")
    end
    ok, why = fs.write(folder .. path, "")
  else
    ok, why = fs.makeFile(asking.kind, path)
  end
  self:say(ok, why)
  if ok then
    local made = {}
    for entry in pairs(namesIn(asking.folder)) do
      if not before[entry] then
        made[#made + 1] = folder .. asking.folder .. entry
      end
    end
    table.sort(made)
    if #made > 0 then
      recordMade(asking.label .. " " .. name, made)
    end
  end
  ecs.event.emit("files.changed")
end

-- asks for a name in the field above the files, which gets the keys
function Files:ask(asking)
  self.asking, self.message = asking, nil
  ui.edit(self.panel, "name")
  self.panel:redraw()
end

-- the menu of a right click: about the file or folder under it, id, or beside the files about the folder; New's submenu makes a folder, a
-- file of each kind of fs's that a plugin makes, or a file, in the folder into, which ends with a slash or is empty for the top
menu = function(state, id, into)
  local made = {
    { label = "Folder", onClick = function() state:ask({ kind = "folder", folder = into, label = "New folder", text = "" }) end },
  }
  for _, kind in ipairs(fs.listKinds()) do
    if kind.makes then
      made[#made + 1] = { label = kind.label, onClick = function()
        state:ask({ kind = kind.name, folder = into, label = "New " .. kind.label:lower(), text = "" })
      end }
    end
  end
  made[#made + 1] = { label = "File", onClick = function() state:ask({ kind = "file", folder = into, label = "New file", text = "" }) end }
  local entries = { { label = "New", entries = made } }
  if id then
    local isDir = isFolder(id)
    entries[#entries + 1] = { line = true }
    entries[#entries + 1] = { label = "Open", enabled = isDir or opens(id), onClick = function() state:openEntry(id) end }
    entries[#entries + 1] = { label = "Show in file manager", onClick = function() state:reveal(id) end }
    -- Rename and Delete run the functions that their keys run, on what the right click chose, so the menu shows the keys (keys below)
    entries[#entries + 1] = { label = "Rename", run = "files.rename" }
    entries[#entries + 1] = { label = "Delete", run = "files.delete" }
  end
  entries[#entries + 1] = { line = true }
  entries[#entries + 1] = { label = "Show trash", onClick = function()
    local shown, err = process.openTrash()
    if not shown then
      state:say(false, "The trash did not open: " .. tostring(err))
    end
  end }
  state.panel:openMenu(entries)
end

-- opens a tile: a folder shows in the grid and is chosen in the tree, and a file opens with its kind's opener, else with the tool's handler
function Files:openEntry(id)
  if isFolder(id) then
    self.search = nil
    self:showFolder(id .. "/")
  elseif fs.kindOf(id)?.opens then
    fs.openFile(id)
  elseif handlers.open then
    handlers.open(id)
  end
end

-- a click on a tile: a second click on it, whose press is the second of a row of quick presses as the system counts them, a double click,
-- opens it, as in ui's lists (5)
function Files:activate(id, clicks)
  if clicks >= 2 and self.clicked == id then
    self.clicked = nil
    self:openEntry(id)
  else
    self.clicked = id
  end
end

-- chooses a tile, and shows a file with the tool's handler
function Files:choose(id)
  self.selected = id
  if handlers.choose and not isFolder(id) then
    handlers.choose(id)
  end
end

local TILE = 84
local ICON = 48
local TREE_WIDTH = 160 -- the tree's width at first, in layout units
local DIVIDER = 6 -- the divider's width
local NARROWEST = 60 -- the narrowest that a drag of the divider leaves the tree, and the grid

-- a file's or a folder's icon in the grid, from its kind of fs's (DESIGN 10): a small picture of a file that a viewer shows as an image,
-- or its kind's icon in its colour, a file's dimmed and a folder's in the accent if the kind gives none; a folder of no kind is ui's
-- folder, and a file of no kind, or of a kind without an icon, a page with its ending on it
local function icon(path, dir)
  local kind = fs.kindOf(dir and path .. "/" or path)
  if kind and kind.view == "image" and not dir then
    return ui.image(folder .. path, { width = ICON, height = ICON }), "image"
  end
  local name = kind?.icon or dir and "folder" or "file"
  local label = name == "file" and (path:match("%.(%w+)$") or ""):upper():sub(1, 4) or nil
  return ui.icon(name, { width = ICON, height = ICON, label = label, color = kind?.color or dir and "accent" or "textDim" }), name
end

-- the tree of the folder's folders, the folder itself at its top; a double click on one, or Return, shows it in the grid
function Files:tree()
  local open = self.open
  local top = folderNodes("", open)
  local nodes = { { id = "", label = folder:match("([^/\\]+)[/\\]$") or "/", children = #top > 0 and top or nil } }
  return ui.tree(nodes, {
    id = "tree", open = open, selected = self.treeChosen or (self.dir == "" and "" or self.dir:sub(1, -2)), width = self.treeWidth, grow = 0, stretch = true,
    tooltip = "A right click opens a menu",
    -- as in every tree (OpenECS-std DESIGN 5): a press, or Up and Down, chooses a folder, for its menu and keys, and the grid stays where it is;
    -- a double click, or Return, shows it in the grid; its arrow, or Right and Left, opens or closes it
    onSelect = function(id)
      if id then
        self.treeChosen = id
      end
    end,
    onOpen = function(id)
      self:showFolder(dirOf(id))
    end,
    onToggle = function(id, opened)
      self.open[id] = opened or nil
    end,
    -- a folder dragged out of the tree is a list of paths, as another application's files come; the top stays
    onDrag = function(id)
      if id ~= "" then
        return "file-list", { folder .. id }
      end
    end,
    -- files dropped on a folder go into it, and beside the folders into the top
    onDragOver = function(id)
      return id ~= nil and "into" or true
    end,
    onDrop = function(id, _, dataType, value)
      self:drop(dataType, value, id and dirOf(id) or "")
    end,
    -- a right click on a folder chooses it, so its menu's Rename and Delete act on it
    onMenu = function(id)
      if id and id ~= "" then
        self.treeChosen = id
      end
      menu(self, id ~= "" and id or nil, id and dirOf(id) or "")
    end,
  })
end

-- the grid: the path of the shown folder as a row of folders to click and to drop files on, then a tile for each of its files, in rows that wrap; a search shows
-- every file under the folder whose name matches it
function Files:grid()
  local dir = self.dir
  -- a file dropped on a folder of the path moves there, so a file leaves the shown folder without the tree
  local crumbs = { ui.button(folder:match("([^/\\]+)[/\\]$") or "/", { id = "crumb:", tooltip = "Show this folder", onClick = function()
    self:showFolder("")
  end, onDrop = function(dataType, value)
    self:drop(dataType, value, "")
  end }) }
  local walked = ""
  for part in dir:gmatch("([^/]+)/") do
    walked ..= part .. "/"
    local at = walked
    crumbs[#crumbs + 1] = ui.text("›", { style = STYLES.note })
    crumbs[#crumbs + 1] = ui.button(part, { id = "crumb:" .. at, tooltip = "Show this folder", onClick = function()
      self:showFolder(at)
    end, onDrop = function(dataType, value)
      self:drop(dataType, value, at)
    end })
  end
  local tiles = {}
  self.tiles, self.icons, self.marks = {}, {}, {}
  local entries = {}
  if self.search then
    entries = found(dir:sub(1, -2), self.search, {})
  else
    for _, entry in ipairs(entriesOf(dir:sub(1, -2))) do
      local path = pathOf(dir:sub(1, -2), entry.name)
      entries[#entries + 1] = { id = path, label = entry.name, children = entry.type == "folder" and {} or nil }
    end
  end
  for _, entry in ipairs(entries) do
    local id = entry.id
    self.tiles[#self.tiles + 1] = id
    local picture, pictureName = icon(id, entry.children ~= nil)
    self.icons[id] = pictureName
    -- a mark stands at the icon's top right, with as much room at its left, so the icon stays in the tile's middle (setMarks)
    local mark = marked[folder .. id] or dots[folder .. id] and { letter = "•", color = dots[folder .. id] }
    self.marks[id] = mark and mark.letter or nil
    if mark then
      picture = ui.row({ align = "start" }, {
        ui.space({ width = 12, grow = 0 }),
        picture,
        ui.text({ { text = mark.letter, bold = true, color = mark.color } }, { width = 12 }),
      })
    end
    tiles[#tiles + 1] = ui.column({
      id = "tile:" .. id, width = TILE, padding = 4, gap = 4, align = "center", tooltip = id,
      background = self.selected == id and "selected" or nil, hoverBackground = "hover",
      onClick = function(clicks)
        self:activate(id, clicks)
      end,
      onMenu = function()
        self:choose(id)
        menu(self, id, dropFolder(id))
      end,
      onDrop = function(dataType, value)
        self:drop(dataType, value, entry.children and id .. "/" or dir)
      end,
    }, {
      picture,
      ui.text(entry.label, { size = 12, maxLines = 2 }),
    })
  end
  return ui.column({ id = "files", grow = 1, stretch = true, gap = 6, padding = 0 }, {
    ui.row({ gap = 4, align = "center", wrap = true }, crumbs),
    ui.scroll({ id = "grid", grow = 1, onMenu = function()
      menu(self, nil, dir)
    end, onDrop = function(dataType, value)
      self:drop(dataType, value, dir)
    end }, {
      #tiles > 0 and ui.row({ gap = 4, wrap = true }, tiles)
        or ui.text(self.search and "No file's name holds the text." or "The folder is empty.", { style = STYLES.note }),
    }),
  })
end

function Files:draw(surface)
  self.scale = surface.scale
  local children = {}
  if folder == "" then
    children[1] = ui.text("No folder is open.", { style = STYLES.note })
  else
    -- the grid's folder goes up to the nearest that is there, after a delete or a move outside the tool
    while self.dir ~= "" and not isFolder(self.dir:sub(1, -2)) do
      self.dir = self.dir:sub(1, -2):match("^(.*/)[^/]*$") or ""
    end
    -- the name field shows while a menu's New or Rename asks for a name: Return makes the file or renames it
    local asking = self.asking
    if asking then
      children[#children + 1] = ui.row({ gap = 4, align = "center" }, {
        ui.text(asking.label),
        ui.field(asking.text, { id = "name", grow = 1, tooltip = "Return takes the name; a name with folders moves the file", onChange = function(text)
          asking.text = text
        end, onSubmit = function(text)
          self.asking = nil
          self:finish(asking, text)
        end }),
        ui.button("Cancel", { id = "cancel", tooltip = "Close the field", onClick = function()
          self.asking = nil
        end }),
      })
    end
    if self.message then
      children[#children + 1] = ui.text(tostring(self.message), { color = "error", wrap = true })
    end
    children[#children + 1] = ui.row({ gap = 6, align = "center" }, {
      ui.toggle(self.treeShown, { id = "folders", label = "Folders", tooltip = "Show the tree of folders beside the grid", onChange = function(on)
        self.treeShown = on
      end }),
      ui.toggle(self.locked, { id = "lock", label = "Lock", tooltip = "Stay where it is when the tool shows another file", onChange = function(on)
        self.locked = on
      end }),
      ui.search(self.search or "", { grow = 1, placeholder = "Search files", onChange = function(text)
        self.search = text ~= "" and text or nil
      end }),
    })
    -- the tree, the divider that a drag moves, and the grid, side by side
    local body = {}
    if self.treeShown then
      body[1] = self:tree()
      -- the divider is clickable, so it lights up under the pointer; Files.event takes its drag
      body[2] = ui.row({ id = "divider", width = DIVIDER, stretch = true, align = "center", hoverBackground = "hover",
        tooltip = "Drag to change the tree's width", onClick = function() end }, { ui.separator({ id = "dividerLine", vertical = true, stretch = true }) })
    end
    body[#body + 1] = self:grid()
    children[#children + 1] = ui.row({ id = "body", grow = 1, stretch = true, gap = 2 }, body)
  end
  ui.show(self.panel, surface, ui.column({ padding = 8, gap = 6 }, children))
  -- a file that files.reveal showed, and a folder that the grid opened, are scrolled to once the folders above them are laid out open
  if self.revealing then
    ui.reveal(self.panel, "grid", "tile:" .. self.revealing)
    self.revealing = nil
  end
  if self.revealingFolder then
    if self.treeShown then
      ui.reveal(self.panel, "tree", self.revealingFolder)
    end
    self.revealingFolder = nil
  end
end

function Files.create(panel, saved, version)
  local state = setmetatable({ panel = panel, open = { [""] = true }, dir = "", tiles = {}, locked = false, treeShown = true,
    treeWidth = TREE_WIDTH }, Files)
  if version == STATE_VERSION and type(saved) == "table" then
    state.locked = saved.locked == true
    state.open = type(saved.open) == "table" and saved.open or state.open
    state.dir = type(saved.dir) == "string" and saved.dir or ""
    state.selected = type(saved.selected) == "string" and saved.selected or nil
    state.treeShown = saved.treeShown ~= false
    state.treeWidth = tonumber(saved.treeWidth) or TREE_WIDTH
    state.treeChosen = type(saved.treeChosen) == "string" and saved.treeChosen or nil
  end
  panels[panel] = state
  -- Ctrl+Z in the panel acts on the tool's history for the files, when it gives one, and else on the tool's default one (History)
  if given then
    history.use(panel, given)
  end
  -- files from another application, and those that a files panel drags, come as a list of paths; the tool's handlers add their types
  panel:acceptDrops(dropTypes())
  return state
end

-- whether a point of the panel, in surface pixels, is in an element's rectangle
function Files:within(id, event)
  local rect = ui.rect(self.panel, id)
  local scale = self.scale or 1
  local x, y = event.x / scale, event.y / scale
  return rect ~= nil and x >= rect.x and y >= rect.y and x < rect.x + rect.width and y < rect.y + rect.height
end

-- What Delete and F2 act on, by its path in the folder: the file or folder chosen in the grid while the grid has the keys, or the folder
-- chosen in the tree while the tree has them, or nil; never the folder itself, the tree's top.
function Files:target()
  local chosen = nil
  if self.gridKeys then
    chosen = self.selected
  elseif self.treeKeys then
    chosen = self.treeChosen or self.dir:sub(1, -2)
  end
  return chosen ~= "" and chosen or nil
end

-- the grid's keys: Left and Right choose the tile before or after the chosen one, Up and Down the one in the row above or below, and
-- Return opens it; true when it took the key
function Files:gridKey(key)
  local tiles = self.tiles
  if #tiles == 0 then
    return false
  end
  local at = nil
  for i, id in ipairs(tiles) do
    at = at or (id == self.selected and i or nil)
  end
  if key == "Return" then
    if at then
      self:openEntry(tiles[at])
    end
    return true
  end
  -- a row holds as many tiles as have the first one's top
  local first, columns = ui.rect(self.panel, "tile:" .. tiles[1]), 0
  for _, id in ipairs(tiles) do
    local rect = ui.rect(self.panel, "tile:" .. id)
    columns += (rect and first and rect.y == first.y) and 1 or 0
  end
  local step = ({ Left = -1, Right = 1, Up = -math.max(columns, 1), Down = math.max(columns, 1) })[key]
  local to = at and math.max(1, math.min(#tiles, at + step)) or 1
  self:choose(tiles[to])
  ui.reveal(self.panel, "grid", "tile:" .. tiles[to])
  return true
end

local GRID_KEYS = { Left = true, Right = true, Up = true, Down = true, Return = true }

function Files:event(event)
  if event.type == "pointerDown" then
    self.pressed, self.pressX, self.pressY = nil, event.x, event.y
    -- a press in the grid gives it the keys, and one in the tree gives them to the tree, for Delete and F2 (target)
    self.gridKeys = self:within("grid", event)
    self.treeKeys = self.treeShown and self:within("tree", event)
    -- a press on the divider starts a drag of the tree's width
    if event.button == 1 and self.treeShown and self:within("divider", event) then
      self.resizing = self.treeWidth
    end
    -- in the grid, a press chooses the tile under it, which a drag takes
    if event.button == 1 and self.gridKeys then
      for _, id in ipairs(self.tiles) do
        if self:within("tile:" .. id, event) then
          self.pressed = id
          self:choose(id)
          self.panel:redraw()
        end
      end
    end
  elseif event.type == "pointerMove" and self.resizing then
    local body = ui.rect(self.panel, "body")
    local widest = body and body.width - DIVIDER - NARROWEST or math.huge
    self.treeWidth = math.floor(math.max(NARROWEST, math.min(widest, self.resizing + (event.x - self.pressX) / (self.scale or 1))))
    self.panel:redraw()
    return
  elseif event.type == "pointerMove" and self.pressed then
    -- a file is dragged out of the grid as a list of paths, as another application's files come
    if math.abs(event.x - self.pressX) + math.abs(event.y - self.pressY) > 8 then
      self.panel:startDrag("file-list", { folder .. self.pressed })
      self.pressed = nil
    end
  elseif event.type == "pointerUp" then
    self.pressed, self.resizing = nil, nil
  elseif event.type == "keyDown" and self.gridKeys and GRID_KEYS[event.key] and not (event.ctrl or event.alt or event.shift or event.super)
    and not ui.focus(self.panel) and self:gridKey(event.key) then
    self.panel:redraw()
    return
  end
  ui.event(self.panel, event)
end

-- what a restored panel takes back, and the pictures and marks of the grid's tiles by their paths and the message it shows, which a test
-- reads
function Files:saveState()
  return { open = self.open, dir = self.dir, locked = self.locked, selected = self.selected, treeShown = self.treeShown,
    treeWidth = self.treeWidth, treeChosen = self.treeChosen, icons = self.icons, marks = self.marks, message = self.message }
end

function Files:destroy()
  ui.forget(self.panel)
  panels[self.panel] = nil
end

ecs.panel.registerType({
  name = "tree",
  title = "Files",
  stateVersion = STATE_VERSION,
  -- the kinds of file come and go with their plugins
  redrawOn = { "files.changed", "ecs.pluginsChanged" },
  create = Files.create,
  draw = Files.draw,
  event = Files.event,
  saveState = Files.saveState,
  destroy = Files.destroy,
})

-- Shows a file in each files panel that is shown and not locked: chooses it in the grid, without the tool's choose, shows its folder
-- there and chooses that folder in the tree, with the folders above it open, and scrolls to both. A panel that is not shown, such as one
-- in another workspace, stays where it is, as its user did not see the file chosen; its place is zeros then.
local function show(path)
  if folder == "" or not fs.info(folder .. path) then
    return
  end
  local dir = path:match("^(.*/)[^/]*$") or ""
  for panel, state in pairs(panels) do
    -- a panel that shows the file already stays as it is, so a tool that reveals the file at each choice redraws nothing
    if not state.locked and panel.place.windowWidth > 0 and not (state.selected == path and state.dir == dir) then
      state:showFolder(dir)
      state.selected = path
      if state.search and not ui.matches(state.search, path:match("[^/]*$")) then
        state.search = nil
      end
      state.revealing = path
      panel:redraw()
    end
  end
end

-- runs a function on a files panel's state, and draws the panel again
local function withPanel(fn)
  return function(panel)
    local state = panels[panel]
    if state then
      fn(state)
      panel:redraw()
    end
  end
end

ecs.service.register({
  reveal = { sig = "void(string path)", doc = "Show a file in each files panel that is shown and not locked: choose it in the grid, show its folder there and in the tree, and scroll to it\n@param path The file's path in the folder", fn = show },
  lock = { sig = "void(handle<ecs.panel> panel)", doc = "Lock a files panel, so it stays where it is when the tool shows another file, or unlock it\n@param panel The files panel", fn = withPanel(function(state)
    state.locked = not state.locked
  end) },
  toggleTree = { sig = "void(handle<ecs.panel> panel)", doc = "Show or hide a files panel's tree of folders beside its grid\n@param panel The files panel", fn = withPanel(function(state)
    state.treeShown = not state.treeShown
  end) },
  setFolder = { sig = "void(string folder)", doc = "Show a folder in the files panels\n@param folder The folder's path, ending with a slash; an empty text shows none", fn = setFolder },
  folder = { sig = "string()", doc = "The shown folder\n@return The folder's path, ending with a slash, or an empty text", fn = function()
    return folder
  end },
  setHandlers = { sig = "void(value<files.Handlers> handlers)", doc = "Say what a click and a rename do, how a file of no plugin's opens, and what other data a drop takes\n@param handlers The handlers (files.Handlers)", fn = function(given)
    handlers = given or {}
    for panel in pairs(panels) do
      panel:acceptDrops(dropTypes())
    end
  end },
  setMarks = {
    sig = "void(string source, value<files.Marks> marks)",
    doc = "Mark files with a letter in a colour, such as a change that version control sees, in place of the marks that the source gave before\n"
      .. "@param source Who gives the marks, such as the plugin's name\n@param marks Each mark by its file's full path: a letter and a colour; an empty table takes the source's marks away",
    fn = setMarks,
  },
  setHistory = {
    sig = "void(handle<history.history>? history)",
    doc = "Record the files panels' changes in a history, which their Ctrl+Z acts on\n@param history The history; nothing records them in the tool's default history",
    fn = function(h)
      given = h
      for panel in pairs(panels) do
        history.use(panel, h)
      end
    end,
  },
  rename = { sig = "void(handle<ecs.panel> panel)", doc = "Rename the chosen file or folder of a files panel: a field asks for its new name\n@param panel The files panel, as its keys pass the focused panel", fn = function(panel)
    local state = panels[panel]
    local path = state and state:target()
    if path then
      state:ask({ kind = "rename", path = path, label = "Rename", text = path:match("[^/]*$") })
    end
  end },
  delete = { sig = "void(handle<ecs.panel> panel)", doc = "Delete the chosen file or folder of a files panel, after asking: it goes to the system's trash\n@param panel The files panel, as its keys pass the focused panel", fn = function(panel)
    local state = panels[panel]
    local path = state and state:target()
    if path then
      state:delete(path)
      panel:redraw()
    end
  end },
  selected = { sig = "string(handle<ecs.panel> panel)", doc = "The chosen file or folder in a files panel's grid\n@param panel The files panel\n@return Its path in the folder, or an empty text", fn = function(panel)
    return panels[panel] and panels[panel].selected or ""
  end },
})

-- the keys of every file browser, while a files panel has the focus; they act on what the grid or the tree chose (target). A field that has
-- the keys takes them, as typing skips the bindings (OpenECS DESIGN 7.8)
ecs.key.bind("files.tree", "Delete", "files.delete")
ecs.key.bind("files.tree", "F2", "files.rename")
