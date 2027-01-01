-- The files panel: the files of one folder, apart from what starts with a dot, as a tree of its folders beside a grid of the chosen
-- folder's folders and files. It makes folders and files, renames and moves them, and deletes them after asking. fs's kinds of file say
-- what each file is: its picture, how it opens and which files New makes (DESIGN 10). The tool that uses it gives the folder, and says
-- with handlers what a click and a rename do besides (DESIGN 29). Each change it makes is a record of history's, so Ctrl+Z takes it back
-- (DESIGN 29, 34).

local ecs = require("ecs")
local ui = require("ui")
local fs = require("fs")
local image = require("image")
local process = require("process")
local history = require("history")

local STYLES = ui.styles()
local STATE_VERSION = 2

local folder = "" -- the shown folder, ending with a slash
local watching = nil -- the watch of the folder, or nil
local panels = {} ---@type table<ecs.Panel, table>

-- what the tool does with the files, each a function or nil (setHandlers), and what takes each other type of dropped data (acceptDrops)
local handlers = {} ---@type { choose?: fun(path: string, paths: string[]), open?: fun(path: string), rename?: (fun(from: string, to: string, change: integer): boolean?, string?), deleteNote?: (fun(path: string): string?), changed?: fun(gone: string[], came: string[], change: integer) }
local drops = {} ---@type table<string, fun(data: any, folder: string): boolean?, string?>
-- the entries that tools add to the menu of a file or a folder, in the order that they came (setMenuEntry)
local added = {} ---@type { label: string, tooltip: string, run: fun(path: string, panel: ecs.Panel) }[]
-- what a new file of a kind may start with, by the kind's name: the templates' labels and the function that makes the file (setTemplates)
local templates = {} ---@type table<string, { labels: string[], make: fun(path: string, template: string): boolean?, string? }>
local menu
local given = nil -- the history that the tool gives (setHistory), or nil for the tool's default one

-- the marks that plugins give files and folders, each plugin's by the source it names (setMarks), and of them, the mark of each full path
-- and the colour of a dot for each folder that holds a marked file (DESIGN 29)
local marksBy = {} ---@type table<string, files.Marks>
local marked = {} ---@type table<string, files.Mark>
local dots = {} ---@type table<string, string>

-- every files panel draws again when it comes (redrawOn)
ecs.event.declare("changed", "The shown folder's files changed, or another folder is shown")

-- each folder's entries without the hidden ones, folders first, then files, each by name; listed once, and again when its watch fires;
-- listing counts what changed in them, so a panel works its files out again only then (Files:list)
local listed = {}
local listing = 0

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

-- forgets the entries of a folder and of the folders in it, so they are listed again; every folder's without one
---@param dir? string
local function forget(dir)
  listing += 1
  if not dir then
    listed = {}
    return
  end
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
      forget()
    else
      listed[dir], listing = nil, listing + 1
      if kind == "removed" then
        forget(pathOf(dir, name))
      end
    end
    ecs.event.emit("files.changed")
  end, true)
  -- what came before the watch started is listed after it, so no change falls between
  forget()
end

local function setFolder(path)
  local switching = folder ~= "" and path ~= folder
  if watching then
    watching:stop()
    watching = nil
  end
  forget()
  folder = path
  if switching then
    for _, state in pairs(panels) do
      state.dir, state.selected, state.chosen, state.treeChosen = "", nil, {}, nil
      state.history, state.historyAt = { "" }, 1
    end
  end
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

-- The mark of a file or a folder (setMarks): its own, or a dot for a folder that holds a marked file; nil for none.
local function markOf(path)
  local full = folder .. path
  return marked[full] or dots[full] and { letter = "•", color = dots[full] } or nil
end

-- a folder's name in the tree with its mark after it, in the mark's colour
local function markedLabel(path, name)
  local mark = markOf(path)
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

-- Puts the files and folders of a folder into a grid's list, tiles, by their paths, and into folders those that are folders: with a search,
-- every one under it whose name matches (ui.matches), and without one those in it.
local function addTiles(dir, search, tiles, folders)
  for _, entry in ipairs(entriesOf(dir)) do
    local path = pathOf(dir, entry.name)
    if not search or ui.matches(search, entry.name) then
      tiles[#tiles + 1] = path
      folders[path] = entry.type == "folder" or nil
    end
    if search and entry.type == "folder" then
      addTiles(path, search, tiles, folders)
    end
  end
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

-- the history that a change goes into: the tool's own for the files, or the tool's default one, which every tool has
local function historyOf()
  return given or history.getDefault()
end

local keeping = nil -- this run's folder of the copies, made when the first is kept
local keptCount = 0 -- how many copies were kept, which names each one's folder

-- A free path for a copy that the plugin keeps, of a file or a folder of this name, or nil when the tool has no data folder. Each run of the
-- tool has a folder for its copies, named by its process id; the first copy removes the folders of the runs that ended without removing theirs.
local function keepPath(name)
  if not keeping then
    local data = ecs.path.data()
    if not data then
      return nil
    end
    local kept = data .. "files/kept/"
    for _, entry in ipairs(fs.info(kept) and fs.list(kept, "") or {}) do
      local id = tonumber(entry.name)
      if not id or id == process.id() or not process.runs(id) then
        fs.remove(kept .. entry.name)
      end
    end
    keeping = ("%s%d/"):format(kept, process.id())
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

local changes = 0 -- how many changes the panels made, which numbers each

local function nextChange()
  changes += 1
  return changes
end

-- Tells the tool what a change, or an undo or a redo of it, took away and brought (setHandlers), by full paths, of which it gets those in the
-- shown folder. The tool is called at once, and not by an event, since a click in the History panel undoes many changes in a row, and an older
-- one may be of a file that this one brings back.
local function tell(change, gone, came)
  local function inFolder(paths)
    local list = {}
    for _, path in ipairs(paths) do
      if folder ~= "" and path:sub(1, #folder) == folder then
        list[#list + 1] = path:sub(#folder + 1)
      end
    end
    return list
  end
  gone, came = inFolder(gone), inFolder(came)
  if handlers.changed and #gone + #came > 0 then
    handlers.changed(gone, came, change)
  end
end

-- Records a change in the history, with the functions that take it back and make it again, each of which gives the full paths of what it took
-- away and of what it brought. The panels list the folder again after each.
---@param change integer? its number, when it has one already
---@return integer change
local function record(label, undo, redo, change)
  change = change or nextChange()
  local function step(fn)
    return function()
      local gone, came = fn()
      forget()
      tell(change, gone, came)
      ecs.event.emit("files.changed")
    end
  end
  history.push(historyOf(), label, "", {}, step(undo), step(redo), nil)
  return change
end

-- Renames or moves a file of the folder, with the tool's rename when it gives one, which gets the number of the change that it is part of.
local function moveIn(from, to, change)
  if handlers.rename then
    return handlers.rename(from, to, change)
  end
  return fs.move(folder .. from, folder .. to)
end

-- Drops duplicates, empty paths, and paths nested inside another path in the same list.
local function topItems(paths)
  local have, out = {}, {}
  for _, path in ipairs(paths or {}) do
    if type(path) == "string" and path ~= "" and not have[path] then
      have[path] = true
    end
  end
  for _, path in ipairs(paths or {}) do
    if have[path] then
      have[path] = false
      local nested = false
      local parent = path:match("^(.*)/[^/]*$")
      while parent and parent ~= "" do
        if have[parent] ~= nil then
          nested = true
          break
        end
        parent = parent:match("^(.*)/[^/]*$")
      end
      if not nested then
        out[#out + 1] = path
      end
    end
  end
  return out
end

-- Records one or more renames/moves in the folder at, the change of that number: its undo moves them back in reverse order, with the tool's rename
-- while the folder shows, and the panels take their folders and selections along. It gives the number, and the full paths that the change took away
-- and brought.
local function recordMoves(at, moves, change)
  local function paths(reverse)
    local from, to = {}, {}
    for i, move in ipairs(moves) do
      from[i], to[i] = at .. move.from, at .. move.to
    end
    if reverse then
      return to, from
    end
    return from, to
  end
  local function run(reverse)
    local first, last, step = reverse and #moves or 1, reverse and 1 or #moves, reverse and -1 or 1
    for i = first, last, step do
      local a = reverse and moves[i].to or moves[i].from
      local b = reverse and moves[i].from or moves[i].to
      if at == folder then
        must(moveIn(a, b, change))
      else
        must(fs.move(at .. a, at .. b))
      end
      for _, state in pairs(panels) do
        state:moved(a, b)
      end
    end
    return paths(reverse)
  end
  local label
  if #moves == 1 then
    local from, to = moves[1].from, moves[1].to
    local fromDir, toDir = from:match("^(.*/)[^/]*$") or "", to:match("^(.*/)[^/]*$") or ""
    label = fromDir == toDir and ("Rename %s to %s"):format(from, to:match("[^/]*$"))
      or ("Move %s into %s"):format(from, toDir == "" and "the top" or toDir:sub(1, -2))
  else
    local toDir = moves[1].to:match("^(.*/)[^/]*$") or ""
    label = ("Move %d items into %s"):format(#moves, toDir == "" and "the top" or toDir:sub(1, -2))
  end
  return record(label, function()
    return run(true)
  end, function()
    return run(false)
  end, change), paths()
end

-- Records files and folders that were made, by their full paths: an undo moves each into a kept folder, and a redo moves it back. It gives the
-- change's number.
local function recordMade(label, made)
  if not ecs.path.data() then
    return nextChange()
  end
  local kept = {}
  return record(label, function()
    for i, path in ipairs(made) do
      kept[i] = keepPath(path:match("[^/]*$"))
      must(kept[i] ~= nil, "The tool has no data folder to keep " .. path .. " in.")
      must(fs.move(path, kept[i]))
    end
    return made, {}
  end, function()
    for i, path in ipairs(made) do
      must(fs.move(kept[i], path))
    end
    return {}, made
  end)
end

-- Records a delete of one or more full paths whose copies were kept: an undo copies them back, under a free name when needed, and a redo
-- keeps new copies and sends them to the trash again. It gives the change's number.
local function recordDeleted(label, deleted)
  local function paths()
    local list = {}
    for i, item in ipairs(deleted) do
      list[i] = item.path
    end
    return list
  end
  return record(label, function()
    for _, item in ipairs(deleted) do
      item.path = freeFull(item.path)
      must(fs.copy(item.copy, item.path))
    end
    return {}, paths()
  end, function()
    for _, item in ipairs(deleted) do
      must(fs.remove(item.copy))
      must(fs.copy(item.path, item.copy))
      must(fs.trash(item.path))
    end
    return paths(), {}
  end)
end

-- The deepest folder of a path that is there: the path up to it, which ends with a slash or is empty for the top.
local function deepest(path)
  local at = ""
  for part in path:gmatch("([^/]+)/") do
    if not isFolder(at .. part) then
      break
    end
    at ..= part .. "/"
  end
  return at
end

-- The folder that New makes a kind's file in, chosen in the folder into: into itself when such a file is of the kind there, else the nearest
-- folder of the kind's, in into or in one above it, else the kind's at the top, which New makes with the file (DESIGN 29).
local function folderFor(kind, into)
  local name = kind.names[1] or kind.extensions[1] and "a." .. kind.extensions[1] or "a"
  if kind.folder == "" or fs.kindOf(into .. name .. (kind.folders and "/" or ""))?.name == kind.name then
    return into
  end
  local above = into
  while not isFolder(above .. kind.folder:sub(1, -2)) do
    if above == "" then
      break
    end
    above = above:match("^(.*/)[^/]*/$") or ""
  end
  return above .. kind.folder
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
  forget()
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
-- the tree scrolls to it after the next show. Records the step in folder history unless fromHistory is true.
function Files:showFolder(dir, fromHistory)
  if not fromHistory and dir ~= self.dir then
    self.history = self.history or { self.dir or "" }
    self.historyAt = self.historyAt or #self.history
    while #self.history > self.historyAt do
      self.history[#self.history] = nil
    end
    self.history[#self.history + 1] = dir
    self.historyAt = #self.history
  end
  self.dir, self.selected, self.chosen, self.treeChosen = dir, nil, {}, nil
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

-- Steps backward (-1) or forward (1) through folder navigation history, skipping folders that no longer exist.
function Files:stepHistory(delta)
  local list = self.history or { self.dir }
  local i = (self.historyAt or 1) + delta
  while i >= 1 and i <= #list do
    local dir = list[i]
    if dir == "" or isFolder(dir:sub(1, -2)) then
      self.historyAt = i
      self:showFolder(dir, true)
      self.panel:redraw()
      return true
    end
    i += delta
  end
  return false
end

function Files:canBack()
  local list = self.history or {}
  for i = (self.historyAt or 1) - 1, 1, -1 do
    local dir = list[i]
    if dir == "" or isFolder(dir:sub(1, -2)) then
      return true
    end
  end
  return false
end

function Files:canForward()
  local list = self.history or {}
  for i = (self.historyAt or 1) + 1, #list do
    local dir = list[i]
    if dir == "" or isFolder(dir:sub(1, -2)) then
      return true
    end
  end
  return false
end

-- A rename or a move of a folder takes the grid's folder, selection, open folders, and history along.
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
  local chosen = {}
  for path in pairs(self.chosen or {}) do
    chosen[along(path)] = true
  end
  self.chosen = chosen
  local open = {}
  for path in pairs(self.open) do
    open[along(path)] = true
  end
  self.open = open
  for i, h in ipairs(self.history or {}) do
    if h ~= "" then
      self.history[i] = along(h:sub(1, -2)) .. "/"
    end
  end
end

-- Renames or moves a file or a folder of the folder, as Rename and a drag do, and records it (History); false when it cannot.
function Files:rename(from, to)
  if to == "" or to == from then
    return true
  end
  if fs.info(folder .. to) then
    self:say(false, to .. " is there already.")
    return false
  end
  local change = nextChange()
  local ok, why = moveIn(from, to, change)
  self:say(ok, why)
  if not ok then
    return false
  end
  for _, state in pairs(panels) do
    state:moved(from, to)
  end
  tell(recordMoves(folder, { { from = from, to = to } }, change))
  ecs.event.emit("files.changed")
  return true
end

-- Files dropped on a folder of the panel's, dir, which ends with a slash or is empty: files of the folder move there, with the
-- tool's rename when it has one, and files from elsewhere are copied there, under free names.
function Files:dropFiles(paths, dir)
  if type(paths) ~= "table" or folder == "" then
    return
  end
  local root = ecs.path.full(folder)
  local internal, external = {}, {}
  for _, path in ipairs(paths) do
    -- full paths, so a path that leaves the folder through .. is not taken for one in it (OpenECS DESIGN 16)
    path = ecs.path.full(tostring(path))
    local name = path:match("([^/]+)$")
    if name and path:sub(1, #root) == root then
      internal[#internal + 1] = path:sub(#root + 1)
    elseif name then
      external[#external + 1] = { path = path, name = name }
    end
  end
  local moved, copied, picked, anyChanged, change = {}, {}, {}, false, nextChange()
  for _, from in ipairs(topItems(internal)) do
    local name = from:match("([^/]+)$")
    local to = dir .. name
    if to ~= from and dir:sub(1, #from + 1) ~= from .. "/" then
      if fs.info(folder .. to) then
        self:say(false, to .. " is there already.")
      else
        local ok, why = moveIn(from, to, change)
        self:say(ok, why)
        if ok then
          for _, state in pairs(panels) do
            state:moved(from, to)
          end
          moved[#moved + 1] = { from = from, to = to }
          picked[#picked + 1] = to
          anyChanged = true
        end
      end
    end
  end
  for _, item in ipairs(external) do
    local to = freePath(dir, item.name)
    local ok, why = fs.copy(item.path, folder .. to)
    self:say(ok, why)
    if ok then
      copied[#copied + 1] = folder .. to
      picked[#picked + 1] = to
    end
    anyChanged = true
  end
  if #moved > 0 then
    tell(recordMoves(folder, moved, change))
  end
  if #copied > 0 then
    tell(recordMade(#copied == 1 and "Add " .. copied[1]:sub(#folder + 1) or ("Add %d files"):format(#copied), copied), {}, copied)
  end
  if #picked > 0 then
    self.chosen = {}
    for _, path in ipairs(picked) do
      self.chosen[path] = true
    end
    self.selected = picked[#picked]
  end
  if anyChanged then
    if dir ~= "" then
      self.open[dir:sub(1, -2)] = true
    end
    ecs.event.emit("files.changed")
  end
end

-- Data dropped on a folder of the panel's, dir: a list of files as dropFiles takes it, and another type through what takes it, which gets the
-- data and the folder (DESIGN 29).
function Files:drop(dataType, value, dir)
  if dataType == "file-list" then
    self:dropFiles(value, dir)
  elseif drops[dataType] and folder ~= "" then
    self:say(drops[dataType](value, dir))
  end
end

-- The types of data that a files panel takes: lists of files, and those that a plugin takes, in the order of their names.
local function dropTypes()
  local types = { "file-list" }
  for dataType in pairs(drops) do
    types[#types + 1] = dataType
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

-- Deletes one or more files or folders after asking once: they go to the system's trash, and copies are kept for one atomic undo (History).
function Files:delete(target)
  local list = topItems(type(target) == "table" and target or { target })
  if #list == 0 then
    return
  end
  local notes, seenNote = {}, {}
  for _, path in ipairs(list) do
    local note = handlers.deleteNote and handlers.deleteNote(path)
    if note and note ~= "" and not seenNote[note] then
      seenNote[note] = true
      notes[#notes + 1] = note
    end
  end
  local title = #list == 1 and ("Delete " .. list[1]) or ("Delete %d items"):format(#list)
  local question = #list == 1 and ("Delete %s?\nIt goes to the system's trash."):format(list[1]) or ("Delete %d items?\nThey go to the system's trash."):format(#list)
  local body = question .. (#notes > 0 and ("\n" .. table.concat(notes, "\n")) or "")
  if ecs.dialog.showMessage(title, body, { "Delete", "Cancel" }) ~= 1 then
    return
  end
  local deleted, gone, change = {}, {}, nil
  -- what went to the trash without a copy, which no undo brings back, and why the first of it has none
  local lost, lostWhy = {}, nil
  for _, path in ipairs(list) do
    local full = folder .. path
    local copy = keepPath(path:match("[^/]*$"))
    local copied, copyErr = false, "The tool has no data folder to keep a copy in."
    if copy then
      copied, copyErr = fs.copy(full, copy)
    end
    local ok, why = fs.trash(full)
    if ok then
      gone[#gone + 1] = full
      if copied then
        deleted[#deleted + 1] = { path = full, copy = copy }
      else
        lost[#lost + 1], lostWhy = path, lostWhy or copyErr
      end
      if self.chosen then
        self.chosen[path] = nil
      end
      if self.selected == path then
        self.selected = nil
      end
      if self.treeChosen == path then
        self.treeChosen = nil
      end
    else
      if copied then
        fs.remove(copy)
      end
      self:say(false, why)
    end
  end
  if #gone > 0 and not self.selected then
    self.selected = self:selectedList()[1]
  end
  -- an undo brings back what was kept, also when others of the chosen could not go or be kept
  if #deleted > 0 then
    change = recordDeleted(#deleted == 1 and ("Delete " .. deleted[1].path:sub(#folder + 1)) or ("Delete %d items"):format(#deleted), deleted)
  end
  if #lost > 0 then
    self:say(false, ("%s in the trash, and no undo brings %s back: %s"):format(#list == 1 and "It is" or #lost == 1 and lost[1] .. " is" or #lost .. " items are",
      #lost == 1 and "it" or "them", tostring(lostWhy)))
  end
  tell(change or nextChange(), gone, {})
  ecs.event.emit("files.changed")
end

-- makes a file of a kind, or renames the asked file, with the name that was typed; false when it cannot, so the field stays with what was typed,
-- and the panel says why
function Files:finish(asking, name)
  if name == "" then
    self:say(false, "Type a name first.")
    return false
  end
  local ok
  if asking.kind == "rename" then
    ok = self:rename(asking.path, name:find("/", 1, true) and name or ((asking.path:match("^(.*/)[^/]*$") or "") .. name))
  else
    ok = self:make(asking, name)
  end
  if ok ~= false and self.asking == asking then
    self.asking = nil
  end
  return ok
end

-- makes a folder or a file of a kind of a name, and chooses it unless the user chose another tile meanwhile; false when it cannot
function Files:make(asking, name)
  local path = asking.folder .. name
  -- what the deepest folder that was there holds after it, and not before, is what New made: a kind's make may add an ending, and New makes
  -- the folders of the path that are not there
  local at = deepest(path)
  local before = namesIn(at)
  local ok, why
  if (asking.kind == "folder" or asking.kind == "file") and fs.info(folder .. path) then
    self:say(false, path .. " is there already.")
    return false
  elseif asking.kind == "folder" then
    ok, why = fs.makeFolder(folder .. path)
  elseif asking.kind == "file" then
    ok, why = fs.write(folder .. path, "")
  elseif asking.template and templates[asking.kind] then
    ok, why = templates[asking.kind].make(path, asking.template)
  else
    ok, why = fs.makeFile(asking.kind, path)
  end
  self:say(ok, why)
  if ok then
    local made = {}
    for entry in pairs(namesIn(at)) do
      if not before[entry] then
        made[#made + 1] = folder .. at .. entry
      end
    end
    table.sort(made)
    if #made > 0 then
      tell(recordMade(asking.label .. " " .. name, made), {}, made)
    end
    if made[1] and self.dir == asking.dir and not self.selected then
      -- a name with folders may have put it deeper
      if at ~= self.dir then
        self:showFolder(at)
      end
      self.revealing = made[1]:sub(#folder + 1)
      self:choose(self.revealing)
    end
  end
  ecs.event.emit("files.changed")
  -- fs gives nil with a why, and false keeps the field
  return ok or false
end

-- asks for a name where it shows: a file's new name in its tile, or a folder's in its row of the tree, and a new file's in a tile of its own after
-- the folder's others, which the grid shows. The field gets the keys
function Files:ask(asking)
  self.asking, self.message = asking, nil
  if asking.kind == "rename" then
    self.revealing = not asking.inTree and asking.path or nil
  else
    -- a kind's folder that is not there yet comes with the file, and the grid shows the one above it meanwhile
    asking.dir = deepest(asking.folder)
    if self.dir ~= asking.dir or self.search then
      self.search = nil
      self:showFolder(asking.dir)
    end
    self:choose(nil)
    self.revealingNew = true
  end
  if not asking.inTree then
    ui.edit(self.panel, "name")
  end
  self.panel:redraw()
end

-- the field that a file's name is typed in, in its tile, as wide as the tile's text: a name starts chosen up to its ending, which most renames keep
function Files:nameField(asking)
  local text = asking.kind == "rename" and asking.path:match("[^/]*$") or ""
  local ending = asking.kind == "rename" and not isFolder(asking.path) and text:match("^.+(%.[^.]*)$") or ""
  return ui.field(text, { id = "name", stretch = true, maxLines = 4, selectTo = #text - #ending, textScale = STYLES.note.textScale,
    tooltip = "Return takes the name, and Escape leaves it; with slashes, it names folders too",
    onSubmit = function(typed)
      return self:finish(asking, typed)
    end, onCancel = function()
      self.asking = nil
    end })
end

-- the menu of a right click: about the file or folder under it, id, or beside the files about the folder; New's submenu makes a folder, a
-- file of each kind of fs's that a plugin makes, from one of its templates when it has some, or a file, in the folder into, which ends with a slash or is empty for the top, or in the
-- kind's own (folderFor); the tools' entries (setMenuEntry) stand between those that show a file and those that change it
menu = function(state, id, into)
  local made = {
    { label = "Folder", onClick = function() state:ask({ kind = "folder", folder = into, label = "New folder" }) end },
  }
  for _, kind in ipairs(fs.listKinds()) do
    local function make(label, template)
      return { label = label, onClick = function()
        state:ask({ kind = kind.name, template = template, folder = folderFor(kind, into), label = "New " .. kind.label:lower() })
      end }
    end
    if templates[kind.name] then
      local choices = {}
      for i, label in ipairs(templates[kind.name].labels) do
        choices[i] = make(label, label)
      end
      made[#made + 1] = { label = kind.label, entries = choices }
    elseif kind.makes then
      made[#made + 1] = make(kind.label)
    end
  end
  made[#made + 1] = { label = "File", onClick = function() state:ask({ kind = "file", folder = into, label = "New file" }) end }
  local entries = { { label = "New", entries = made } }
  if id then
    local count = state:hasKeys("grid") and state.chosen[id] and #state:selectedList() or 1
    entries[#entries + 1] = { line = true }
    entries[#entries + 1] = { label = "Open", enabled = count == 1, onClick = function() state:openEntry(id) end }
    entries[#entries + 1] = { label = "Show in file manager", enabled = count == 1, onClick = function() state:reveal(id) end }
    for _, entry in ipairs(added) do
      entries[#entries + 1] = { label = entry.label, tooltip = entry.tooltip ~= "" and entry.tooltip or nil, enabled = count == 1, onClick = function()
        entry.run(id, state.panel)
      end }
    end
    -- Rename and Delete run the functions that their keys run, on what the right click chose, so the menu shows the keys (keys below)
    entries[#entries + 1] = { label = "Rename", enabled = count == 1, run = "files.rename" }
    entries[#entries + 1] = { label = count > 1 and ("Delete (%d)"):format(count) or "Delete", run = "files.delete" }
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

-- opens a tile: a folder shows in the grid and is chosen in the tree, and a file opens with its kind's opener, else with the program that the user chose
-- for its ending, the tool's handler, or the system's program for it (DESIGN 29)
function Files:openEntry(id)
  if isFolder(id) then
    self.search = nil
    self:showFolder(id .. "/")
  elseif fs.kindOf(id)?.opens then
    fs.openFile(id)
  elseif handlers.open and process.programOf(id) == "" then
    handlers.open(id)
  else
    -- nothing changed in the folder, so its entries need no new look
    local opened, err = process.openPath(folder .. id)
    self.message = not opened and ("%s did not open: %s"):format(id:match("[^/]*$"), tostring(err)) or nil
    self.panel:redraw()
  end
end

-- Returns the chosen paths in the grid in displayed tile order, then any off-view chosen path.
function Files:selectedList()
  local list, seen = {}, {}
  for _, id in ipairs(self.tiles or {}) do
    if self.chosen and self.chosen[id] then
      list[#list + 1] = id
      seen[id] = true
    end
  end
  for id in pairs(self.chosen or {}) do
    if not seen[id] then
      list[#list + 1] = id
    end
  end
  return list
end

-- Sends the current file selection to handlers.choose: the primary file first and all selected non-folder files second.
function Files:notifyChoose()
  if not handlers.choose then
    return
  end
  local list = {}
  for _, id in ipairs(self:selectedList()) do
    if not isFolder(id) then
      list[#list + 1] = id
    end
  end
  if #list > 0 then
    local primary = (self.selected and self.chosen and self.chosen[self.selected] and not isFolder(self.selected)) and self.selected or list[1]
    handlers.choose(primary, list)
  end
end

-- Chooses a single tile (or nil to clear), and notifies handlers.choose when a file is chosen.
function Files:choose(id)
  self.selected = id
  self.chosen = id and { [id] = true } or {}
  if id then
    self:notifyChoose()
  end
end

-- Toggles a tile in the multi-selection (Ctrl+Click).
function Files:toggleChoose(id)
  self.chosen = self.chosen or {}
  if self.chosen[id] then
    self.chosen[id] = nil
    if self.selected == id then
      self.selected = self:selectedList()[1]
    end
  else
    self.chosen[id] = true
    self.selected = id
  end
  self:notifyChoose()
end

-- a press on a tile, or an arrow, chooses it, as in every list of ui's: alone, or with Ctrl into the choice or out of it, or with Shift every tile
-- between, from the one that was chosen first. The tile of a new file has no path, and is not chosen
function Files:select(i, how, between)
  local id = self.tiles[i]
  if not id then
    return
  elseif how == "toggle" then
    self:toggleChoose(id)
  elseif how == "range" then
    self.selected, self.chosen = self.tiles[between[1]], {}
    for _, other in ipairs(between) do
      self.chosen[self.tiles[other] or id] = true
    end
    self:notifyChoose()
  else
    self:choose(id)
  end
end

-- Selects all tiles shown in the grid (Ctrl+A).
function Files:selectAll()
  local tiles = self.tiles or {}
  if #tiles == 0 then
    return
  end
  self.chosen = {}
  for _, id in ipairs(tiles) do
    self.chosen[id] = true
  end
  if not (self.selected and self.chosen[self.selected]) then
    self.selected = tiles[1]
  end
  self:notifyChoose()
end

local PADDING = 8 -- the room around what the panel shows
local TILE = 84
local TILE_GAP = 4 -- the room between tiles
local ICON = 48
local TREE_WIDTH = 160 -- the tree's width at first, in layout units
local DIVIDER = 6 -- the divider's width
local BODY_GAP = 2 -- the room between the tree, the divider and the grid
local NARROWEST = 60 -- the narrowest that a drag of the divider leaves the tree, and the grid

-- The grid's small pictures of image files, which image reads in the background, by a file's full path and their longest side in pixels.
-- Each keeps its picture, false for a file that cannot be read, and what the file was then: once that changed, it is read again, and the
-- old picture shows meanwhile. A show asks only for those of the tiles that it builds, and at most three are read at once, so a tile that
-- scrolled away is not read before those in view, and other plugins' work in the background does not wait for them all. Past
-- THUMBNAILS_KEPT, those that the last two shows did not use go.
local THUMBNAILS_KEPT, THUMBNAILS_AT_ONCE = 500, 3
local thumbnails = {} ---@type table<string, { picture?: ecs.Handle|false, size?: integer, modified?: number, listing?: integer, reading?: boolean, usedAt: integer }>
local thumbnailCount, readingCount, showCount = 0, 0, 0

local function readThumbnail(path, side, kept)
  kept.reading = true
  readingCount += 1
  local started = image.loadThumbnail(path, side, function(picture)
    readingCount -= 1
    kept.picture, kept.reading = picture or false, nil
    for panel in pairs(panels) do
      panel:redraw()
    end
  end)
  if not started then
    readingCount -= 1
    kept.picture, kept.reading = false, nil
  end
end

-- the small picture of an image file as it is known now, or nil while there is none; it is read when it is missing or the file changed
local function thumbnailOf(path, side)
  local key = path .. "@" .. side
  local kept = thumbnails[key]
  if not kept then
    if thumbnailCount >= THUMBNAILS_KEPT then
      for old, entry in pairs(thumbnails) do
        if entry.usedAt < showCount - 1 and not entry.reading then
          thumbnails[old], thumbnailCount = nil, thumbnailCount - 1
        end
      end
    end
    kept = {}
    thumbnails[key], thumbnailCount = kept, thumbnailCount + 1
  end
  kept.usedAt = showCount
  -- the file is looked at once after each change in the folder (listing)
  if kept.listing ~= listing and not kept.reading then
    local file = fs.info(path)
    local same = kept.picture ~= nil and kept.size == file?.size and kept.modified == file?.modified
    if same or readingCount < THUMBNAILS_AT_ONCE then
      kept.listing, kept.size, kept.modified = listing, file?.size, file?.modified
      if not same then
        readThumbnail(path, side, kept)
      end
    end
  end
  return kept.picture or nil
end

-- a file's or a folder's icon in the grid, from its kind of fs's (DESIGN 10), its label and its colour: the kind's, a file's dimmed and a
-- folder's in the accent if it gives none; a folder of no kind is ui's folder, and a file of no kind, or of a kind without an icon, a page
-- with its ending on it. And whether it is a file that a viewer shows as an image, whose small picture shows in place of the icon
local function iconOf(path, dir)
  local kind = fs.kindOf(dir and path .. "/" or path)
  local name = kind?.icon or dir and "folder" or "file"
  local label = name == "file" and (path:match("%.(%w+)$") or ""):upper():sub(1, 4) or nil
  return name, label, kind?.color or dir and "accent" or "textDim", not dir and kind?.view == "image"
end

-- the tree of the folder's folders, the folder itself at its top; a double click on one, or Return, shows it in the grid
function Files:tree()
  local open = self.open
  local top = folderNodes("", open)
  local nodes = { { id = "", label = folder:match("([^/\\]+)[/\\]$") or "/", children = #top > 0 and top or nil } }
  return ui.tree(nodes, {
    id = "tree", open = open, selected = self.treeChosen or (self.dir == "" and "" or self.dir:sub(1, -2)), width = self.treeWidth, grow = 0, stretch = true,
    tooltip = "Right-click for options",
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
    renaming = self.asking?.inTree and self.asking.path or nil,
    onRename = function(_, name)
      local asking = self.asking
      if name and asking then
        return self:finish(asking, name)
      end
      self.asking = nil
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
      self.dropTarget = id and ("tree:" .. id) or "tree:"
      return id ~= nil and "into" or true
    end,
    onDrop = function(id, _, dataType, value)
      self.dropTarget = nil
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

-- Works out what the grid shows, in order, once the shown folder, the search or a file changed: the paths, tiles, which are folders, and the
-- number of each.
function Files:list()
  local dir, search = self.dir, self.search
  if self.listing ~= listing or self.listedDir ~= dir or self.listedSearch ~= search then
    self.tiles, self.folders, self.numbers = {}, {}, {}
    addTiles(dir:sub(1, -2), search, self.tiles, self.folders)
    for i, id in ipairs(self.tiles) do
      self.numbers[id] = i
    end
    self.listing, self.listedDir, self.listedSearch = listing, dir, search
  end
end

-- the room over a name that is typed: less by the field's own, so the name's first line stays where it was
local function nameGap()
  return math.max(4 - (tonumber(ecs.setting.get("ui.paddingY")) or 3), 0)
end

-- the tile of a file or a folder: its icon over its name
function Files:tile(id)
  local isDir = self.folders[id] == true
  local asking = self.asking and not self.asking.inTree and self.asking.path == id and self.asking or nil
  local name, label, color, pictured = iconOf(id, isDir)
  local thumbnail = pictured and thumbnailOf(folder .. id, math.ceil(ICON * self.scale))
  local picture = thumbnail and ui.image(thumbnail, { width = ICON, height = ICON }) or ui.icon(name, { width = ICON, height = ICON, label = label, color = color })
  local mark = markOf(id)
  -- a mark stands at the icon's top right, with as much room at its left, so the icon stays in the tile's middle (setMarks)
  if mark then
    picture = ui.row({ align = "start" }, {
      ui.space({ width = 12, grow = 0 }),
      picture,
      ui.text({ { text = mark.letter, bold = true, color = mark.color } }, { width = 12 }),
    })
  end
  return ui.column({
    id = "tile:" .. id, padding = 4, gap = asking and nameGap() or 4, align = "center", tooltip = not asking and id or nil,
    onDragOver = isDir and function()
      self.dropTarget = "tile:" .. id
      return true
    end or nil,
    onDrop = isDir and function(dataType, value)
      self.dropTarget = nil
      self:drop(dataType, value, id .. "/")
    end or nil,
  }, {
    picture,
    asking and self:nameField(asking) or ui.text(id:match("[^/]*$"), { textScale = STYLES.note.textScale, maxLines = 2 }),
  })
end

-- the tile of a file or a folder that New makes once its name is typed in it
function Files:newTile(asking)
  local dir = asking.kind == "folder"
  local kind = nil
  for _, each in ipairs(fs.listKinds()) do
    kind = each.name == asking.kind and each or kind
  end
  return ui.column({ id = "newTile", padding = 4, gap = nameGap(), align = "center", background = "selected" }, {
    ui.icon(kind?.icon or dir and "folder" or "file", { width = ICON, height = ICON, color = kind?.color or dir and "accent" or "textDim" }),
    self:nameField(asking),
  })
end

-- the chosen tiles' numbers, the one chosen first at the front, from which the arrows go on and Shift chooses (ui's DESIGN 5)
function Files:chosenNumbers()
  local numbers = { self.chosen[self.selected] and self.numbers[self.selected] or nil }
  for id in pairs(self.chosen) do
    if id ~= self.selected then
      numbers[#numbers + 1] = self.numbers[id]
    end
  end
  return numbers
end

-- the grid: the path of the shown folder as a row of folders to click and to drop files on, then a tile for each of its files, in a list with as many
-- columns as fit, which builds those in view (DESIGN 5); a search shows every file under the folder whose name matches it
function Files:grid()
  local dir = self.dir
  -- a file dropped on a folder of the path moves there, so a file leaves the shown folder without the tree
  local crumbs = { ui.button(folder:match("([^/\\]+)[/\\]$") or "/", { id = "crumb:", tooltip = "Open this folder", onClick = function()
    self:showFolder("")
  end, onDragOver = function()
    self.dropTarget = "crumb:"
    return true
  end, onDrop = function(dataType, value)
    self.dropTarget = nil
    self:drop(dataType, value, "")
  end }) }
  local walked = ""
  for part in dir:gmatch("([^/]+)/") do
    walked ..= part .. "/"
    local at = walked
    crumbs[#crumbs + 1] = ui.text("›", { style = STYLES.note })
    crumbs[#crumbs + 1] = ui.button(part, { id = "crumb:" .. at, tooltip = "Open this folder", onClick = function()
      self:showFolder(at)
    end, onDragOver = function()
      self.dropTarget = "crumb:" .. at
      return true
    end, onDrop = function(dataType, value)
      self.dropTarget = nil
      self:drop(dataType, value, at)
    end })
  end
  self:list()
  -- each folder, and each search in one, has a list of its own, so ui keeps its place: a new one starts at its top, and Back finds one where it was
  local listID = "tiles:" .. dir .. (self.search and "?" .. self.search or "")
  -- the grid keeps the keys in another folder
  if self.listID ~= listID and not self.asking and self:hasKeys("grid") then
    ui.edit(self.panel, listID)
  end
  self.listID = listID
  local tiles = self.tiles
  -- a new file's tile stands after the others, so none of them moves
  local new = self.asking and self.asking.dir == dir and not self.search and self.asking or nil
  local shown = #tiles + (new and 1 or 0)
  local first, last = ui.range(self.panel, listID, shown)
  local items, built = {}, {}
  for i = first, last do
    built[#built + 1] = tiles[i]
    items[#items + 1] = tiles[i] and self:tile(tiles[i]) or self:newTile(new)
  end
  if shown == 0 then
    items[1] = ui.text(self.search and "No matching files." or "Empty folder.", { style = STYLES.note, selectable = false })
  end
  self.built = built
  local marquee = self.marquee and self.marquee.active and {
    x = math.min(self.marquee.startX, self.marquee.x),
    y = math.min(self.marquee.startY, self.marquee.y),
    width = math.abs(self.marquee.x - self.marquee.startX),
    height = math.abs(self.marquee.y - self.marquee.startY),
  } or nil
  return ui.column({ id = "files", grow = 1, stretch = true, gap = 6, padding = 0 }, {
    ui.row({ gap = 4, align = "center", wrap = true }, crumbs),
    -- what a drop beside the folders' tiles gets is around the list, since a list's own is before or after an item
    ui.column({ id = "grid", grow = 1, onDragOver = function()
      self.dropTarget = "grid"
      return true
    end, onDrop = function(dataType, value)
      self.dropTarget = nil
      self:drop(dataType, value, dir)
    end }, {
      ui.list({
        id = listID, columnWidth = TILE, gap = TILE_GAP, marquee = marquee, count = shown, first = first, selected = self:chosenNumbers(),
        onSelect = function(i, how, between)
          self:select(i, how, between)
        end,
        onOpen = function(i)
          -- a press on a new file's tile takes the tile away, and the second press of a double click may come before the panel shows it
          if tiles[i] then
            self:openEntry(tiles[i])
          end
        end,
        onMenu = function(i)
          local id = i and tiles[i]
          menu(self, id, id and dropFolder(id) or dir)
        end,
        -- files are dragged out of the grid as a list of paths, as another application's files come; not one that Ctrl just took out of the choice
        onDrag = function(i)
          if self.chosen[tiles[i]] then
            local paths = {}
            for _, id in ipairs(self:selectedList()) do
              paths[#paths + 1] = folder .. id
            end
            return "file-list", paths
          end
        end,
      }, items),
    }),
  })
end

-- scrolls the grid to a file's or a folder's tile, when it shows one
function Files:revealTile(id)
  if self.numbers[id] then
    ui.revealItem(self.panel, self.listID, self.numbers[id])
  end
end

function Files:view(surface)
  self.scale = surface.scale
  showCount += 1
  local children = {}
  if folder == "" then
    children[1] = ui.text("No folder open.", { style = STYLES.note })
  else
    -- the grid's folder goes up to the nearest that is there, after a delete or a move outside the tool
    while self.dir ~= "" and not isFolder(self.dir:sub(1, -2)) do
      self.dir = self.dir:sub(1, -2):match("^(.*/)[^/]*$") or ""
    end
    if self.message then
      children[#children + 1] = ui.text(tostring(self.message), { color = "error", wrap = true })
    end
    -- Back and Forward stand first, as in a file manager
    children[#children + 1] = ui.row({ gap = 6, align = "center" }, {
      ui.button("‹", { id = "back", disabled = not self:canBack(), tooltip = "Back", keys = "{files.back}", onClick = function()
        self:stepHistory(-1)
      end }),
      ui.button("›", { id = "forward", disabled = not self:canForward(), tooltip = "Forward", keys = "{files.forward}", onClick = function()
        self:stepHistory(1)
      end }),
      ui.toggle(self.treeShown, { id = "folders", label = "Folders", tooltip = "Show folder tree", onChange = function(on)
        self.treeShown = on
      end }),
      ui.search(self.search or "", { grow = 1, placeholder = "Search files", onChange = function(text)
        self.search = text ~= "" and text or nil
      end }),
      -- Lock is at the right end, as every lockable panel's is
      ui.toggle(self.locked, { id = "lock", label = "Lock", tooltip = "Keep current folder when other panels select a file", onChange = function(on)
        self.locked = on
      end }),
    })
    -- the tree, the divider that a drag moves, and the grid, side by side
    local body = {}
    if self.treeShown then
      body[1] = self:tree()
      -- the divider is clickable, so it lights up under the pointer, which shows two arrows across, as over a divider between side-by-side
      -- panels (OpenECS DESIGN 4); Files.beforeEvent takes its drag
      body[2] = ui.row({ id = "divider", width = DIVIDER, stretch = true, align = "center", hoverBackground = "hover", cursor = "resizeX",
        tooltip = "Drag to resize folder tree", onClick = function() end }, { ui.separator({ id = "dividerLine", vertical = true, stretch = true }) })
    end
    body[#body + 1] = self:grid()
    children[#children + 1] = ui.row({ id = "body", grow = 1, stretch = true, gap = BODY_GAP }, body)
  end
  return ui.column({ padding = PADDING, gap = 6 }, children)
end

function Files:afterShow()
  -- a file that files.reveal showed, and a folder that the grid opened, are scrolled to once the folders above them are laid out open
  if self.revealing then
    self:revealTile(self.revealing)
    self.revealing = nil
  end
  if self.revealingNew then
    ui.revealItem(self.panel, self.listID, #self.tiles + 1)
    self.revealingNew = nil
  end
  if self.revealingFolder then
    if self.treeShown then
      ui.reveal(self.panel, "tree", self.revealingFolder)
    end
    self.revealingFolder = nil
  end
end

function Files.create(panel, saved, version)
  local state = setmetatable({ panel = panel, open = { [""] = true }, dir = "", tiles = {}, folders = {}, numbers = {}, built = {}, chosen = {}, locked = false, treeShown = true,
    treeWidth = TREE_WIDTH, history = { "" }, historyAt = 1 }, Files)
  if version == STATE_VERSION and type(saved) == "table" then
    state.locked = saved.locked == true
    state.open = type(saved.open) == "table" and saved.open or state.open
    state.dir = type(saved.dir) == "string" and saved.dir or ""
    state.selected = type(saved.selected) == "string" and saved.selected or nil
    if type(saved.chosen) == "table" then
      for _, path in ipairs(saved.chosen) do
        if type(path) == "string" then
          state.chosen[path] = true
        end
      end
    end
    if state.selected then
      state.chosen[state.selected] = true
    end
    state.treeShown = saved.treeShown ~= false
    state.treeWidth = tonumber(saved.treeWidth) or TREE_WIDTH
    state.treeChosen = type(saved.treeChosen) == "string" and saved.treeChosen or nil
    state.history = { state.dir }
    state.historyAt = 1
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

-- whether the pointer is over one of the grid's tiles, a new file's among them
function Files:tileAt(event)
  for _, id in ipairs(self.built) do
    if self:within("tile:" .. id, event) then
      return true
    end
  end
  return self:within("newTile", event)
end

-- whether the grid or the tree, by its id, has the keys, or a name that is typed in it
function Files:hasKeys(id)
  return ui.hasKeys(self.panel, id)
end

-- What Delete and F2 act on, by its path in the folder: the file or folder chosen in the grid while the grid has the keys, or the folder
-- chosen in the tree while the tree has them, or nil; never the folder itself, the tree's top.
function Files:target()
  local chosen = nil
  if self:hasKeys("grid") then
    chosen = self.selected
  elseif self:hasKeys("tree") then
    chosen = self.treeChosen or self.dir:sub(1, -2)
  end
  return chosen ~= "" and chosen or nil
end

-- All chosen paths in the grid (or the tree's chosen folder) for multi-item actions such as Delete.
function Files:targets()
  if self:hasKeys("grid") then
    return self:selectedList()
  elseif self:hasKeys("tree") then
    local chosen = self.treeChosen or self.dir:sub(1, -2)
    return (chosen and chosen ~= "") and { chosen } or {}
  end
  return {}
end

-- the drags that the panel starts itself, of the divider and of a rectangle over the grid's tiles, and Ctrl+A, before ui sees them; true takes the
-- event
function Files:beforeEvent(event)
  if event.type == "dragLeave" or event.type == "drop" then
    if self.dropTarget ~= nil then
      self.dropTarget = nil
      self.panel:redraw()
    end
  elseif event.type == "pointerDown" then
    self.marquee, self.pressX, self.pressY = nil, event.x, event.y
    -- a press on the divider starts a drag of the tree's width
    if event.button == 1 and self.treeShown and self:within("divider", event) then
      self.resizing = self.treeWidth
    end
    -- a press in the grid beside its tiles starts a rectangle that chooses those it covers
    if event.button == 1 and self:within("grid", event) and not self:tileAt(event) then
      local gridRect = ui.rect(self.panel, "grid")
      local scale = self.scale or 1
      local lx, ly = event.x / scale, event.y / scale
      if gridRect and lx < gridRect.x + gridRect.width - (ecs.setting.get("ui.scrollbarWidth") or 8) - 4 then -- beside the grid's bar
        local base = {}
        for path in pairs(self.chosen or {}) do
          base[path] = true
        end
        self.marquee = {
          startX = lx, startY = ly, x = lx, y = ly, active = false,
          mode = event.ctrl and "toggle" or event.shift and "add" or "replace",
          base = base,
        }
      end
    end
  elseif event.type == "pointerMove" and self.resizing then
    local body = ui.rect(self.panel, "body")
    local widest = body and body.width - DIVIDER - NARROWEST or math.huge
    self.treeWidth = math.floor(math.max(NARROWEST, math.min(widest, self.resizing + (event.x - self.pressX) / (self.scale or 1))))
    self.panel:redraw()
    return true
  elseif event.type == "pointerMove" and self.marquee then
    local scale = self.scale or 1
    local m = self.marquee
    m.x, m.y = event.x / scale, event.y / scale
    if not m.active and math.abs(event.x - self.pressX) + math.abs(event.y - self.pressY) > 6 then
      m.active = true
    end
    if m.active then
      local left, right = math.min(m.startX, m.x), math.max(m.startX, m.x)
      local top, bottom = math.min(m.startY, m.y), math.max(m.startY, m.y)
      self.chosen = {}
      local first, rects = nil, {}
      for _, id in ipairs(self.built) do
        rects[id] = ui.rect(self.panel, "tile:" .. id)
      end
      for _, id in ipairs(self.tiles) do
        local rect = rects[id]
        local hits = rect ~= nil and rect.x < right and rect.x + rect.width > left and rect.y < bottom and rect.y + rect.height > top
        local on
        if m.mode == "add" then
          on = m.base[id] == true or hits
        elseif m.mode == "toggle" then
          on = (m.base[id] == true) ~= hits
        else
          on = hits
        end
        if on then
          self.chosen[id] = true
          first = first or id
        end
      end
      if not (self.selected and self.chosen[self.selected]) then
        self.selected = first
      end
      self.panel:redraw()
      return true
    end
  elseif event.type == "pointerUp" then
    if self.marquee then
      if not self.marquee.active and self.marquee.mode == "replace" then
        self:choose(nil)
      elseif self.marquee.active then
        self:notifyChoose()
      end
      self.marquee = nil
      self.panel:redraw()
    end
    self.resizing = nil
  elseif event.type == "keyDown" and event.ctrl and not (event.alt or event.shift or event.super) and (event.key == "a" or event.key == "A")
    and self:hasKeys("grid") and not ui.focus(self.panel) then
    self:selectAll()
    self.panel:redraw()
    return true
  end
end

-- what the panel reads back when it opens again
function Files:saveState()
  return { open = self.open, dir = self.dir, locked = self.locked, selected = self.selected, chosen = self:selectedList(), treeShown = self.treeShown,
    treeWidth = self.treeWidth, treeChosen = self.treeChosen }
end

-- what a test reads of the panel, which the session does not keep (OpenECS DESIGN, test.panel)
function Files:testState()
  local icons, marks, tileRects, treeRects = {}, {}, {}, {}
  for _, id in ipairs(self.tiles) do
    local name, _, _, pictured = iconOf(id, self.folders[id] == true)
    local thumbnail = pictured and thumbnails[folder .. id .. "@" .. math.ceil(ICON * (self.scale or 1))]
    icons[id], marks[id] = thumbnail and thumbnail.picture and "image" or name, markOf(id)?.letter
  end
  for _, id in ipairs(self.built) do
    tileRects[id] = ui.rect(self.panel, "tile:" .. id)
  end
  for _, entry in ipairs(folder ~= "" and entriesOf("") or {}) do
    treeRects[entry.name] = ui.rect(self.panel, "tree:" .. entry.name)
  end
  return { open = self.open, dir = self.dir, locked = self.locked, selected = self.selected, chosen = self:selectedList(),
    tileRects = tileRects, treeRects = treeRects,
    treeShown = self.treeShown, treeWidth = self.treeWidth, treeChosen = self.treeChosen, icons = icons, marks = marks, count = #self.tiles, built = #self.built,
    naming = self.asking and { field = ui.rect(self.panel, self.asking.inTree and "tree:" .. self.asking.path .. ":name" or "name"),
      tile = ui.rect(self.panel, self.asking.path and "tile:" .. self.asking.path or "newTile") } or nil,
    message = self.message, canBack = self:canBack(), canForward = self:canForward(), dropTarget = self.dropTarget,
    marquee = self.marquee and self.marquee.active or nil, cursor = self.panel.cursor,
    bar = { folders = ui.rect(self.panel, "folders"), search = ui.rect(self.panel, "search"), back = ui.rect(self.panel, "back"), forward = ui.rect(self.panel, "forward"),
      lock = ui.rect(self.panel, "lock") } }
end

function Files:destroy()
  panels[self.panel] = nil
end

ecs.panel.registerType(ui.panelType({
  name = "tree",
  title = "Files",
  category = "Project",
  stateVersion = STATE_VERSION,
  -- the kinds of file come and go with their plugins
  redrawOn = { "files.changed", "ecs.pluginsChanged" },
  create = Files.create,
  view = Files.view,
  afterShow = Files.afterShow,
  beforeEvent = Files.beforeEvent,
  saveState = Files.saveState,
  testState = Files.testState,
  destroy = Files.destroy,
}))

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
      state.chosen = { [path] = true }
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

-- takes a type of dropped data besides files, or takes it no more
local function acceptDrops(dataType, drop)
  ecs.check(type(dataType) == "string" and dataType ~= "file-list", "files.acceptDrops takes a type of data besides file-list, which the panels take themselves.")
  ecs.check(drop == nil or type(drop) == "function", "files.acceptDrops takes the function that gets the dropped data.")
  drops[dataType] = drop
  for panel in pairs(panels) do
    panel:acceptDrops(dropTypes())
  end
end

-- adds a tool's entry to the menu of a file or a folder, or puts it in the place of the one that its label had, or takes that one out
local function setMenuEntry(label, tooltip, run)
  ecs.check(type(label) == "string" and label ~= "", "files.setMenuEntry takes the entry's label.")
  ecs.check(run == nil or type(run) == "function", "files.setMenuEntry takes the function that the entry runs.")
  local at = #added + 1
  for i, entry in ipairs(added) do
    if entry.label == label then
      at = i
    end
  end
  if run then
    added[at] = { label = label, tooltip = tooltip or "", run = run }
  elseif added[at] then
    table.remove(added, at)
  end
end

-- gives a kind's new files templates to start from, in place of those that it had, or takes them away
local function setTemplates(kind, labels, make)
  ecs.check(type(kind) == "string" and kind ~= "", "files.setTemplates takes the name of a kind of file, as fs.registerKind does.")
  ecs.check(labels == nil or type(labels) == "table", "files.setTemplates takes a list of labels.")
  local list = {}
  for i, label in ipairs(labels or {}) do
    ecs.check(type(label) == "string" and label ~= "", "files.setTemplates takes labels that are texts.")
    list[i] = label
  end
  ecs.check(#list == 0 or type(make) == "function", "files.setTemplates takes the function that makes a file from a template.")
  templates[kind] = #list > 0 and { labels = list, make = make } or nil
end

-- what the tool gave goes with the plugin that gave it, so the panels do what they do without it, such as the rename of a file
ecs.event.subscribe("ecs.pluginsChanged", function()
  local isGone = ecs.service.isGone
  for name, handler in pairs(handlers) do
    handlers[name] = not isGone(handler) and handler or nil
  end
  for dataType, drop in pairs(drops) do
    if isGone(drop) then
      acceptDrops(dataType, nil)
    end
  end
  for i = #added, 1, -1 do
    if isGone(added[i].run) then
      table.remove(added, i)
    end
  end
  for kind, given in pairs(templates) do
    templates[kind] = not isGone(given.make) and given or nil
  end
end)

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
  setHandlers = {
    sig = "void(keep fn<void(string path, value<string[]> paths)> choose, keep fn<void(string path)> open, "
      .. "keep fn<bool(string from, string to, int change, out string error)> rename, keep fn<string(string path)> deleteNote, "
      .. "keep fn<void(value<string[]> gone, value<string[]> came, int change)> changed)",
    doc = "Say what the tool does with the files of the files panels, which get each file's path in the shown folder; nil for what it does not do\n"
      .. "@param choose Shows the files that a click, a key or a rectangle chose, such as in a preview: the first, and all of them\n"
      .. "@param open Opens a file whose kind no plugin opens (fs.registerKind), at a double click\n"
      .. "@param rename Renames or moves a file in place of the panel, and gives false and why when it cannot; change is the number of the change that it "
      .. "is part of, as changed gets it\n"
      .. "@param deleteNote Gives a text that the question before a delete adds, such as the files that name the file; empty for none\n"
      .. "@param changed Follows what New, a drop, a rename, a move or a delete, or an undo or a redo of one, took away and brought: the files and "
      .. "folders that are gone, those that came, and the change's number, which its undo and redo have too",
    fn = function(choose, open, rename, deleteNote, changed)
      handlers = { choose = choose, open = open, rename = rename, deleteNote = deleteNote, changed = changed }
      for name, handler in pairs(handlers) do
        ecs.check(type(handler) == "function", ("files.setHandlers takes functions, and its %s is a %s."):format(name, type(handler)))
      end
    end,
  },
  acceptDrops = {
    sig = "void(string dataType, keep fn<bool(value data, string folder, out string error)> drop)",
    doc = "Take a type of dropped data besides files in the files panels, such as what a panel of the tool drags\n"
      .. "@param dataType The type of the data\n"
      .. "@param drop Gets the data and the folder that it lands in, a path in the shown folder that ends with a slash or is empty, and gives false and why "
      .. "when it cannot, which the panel shows; nil to take the type no more",
    fn = acceptDrops,
  },
  setMenuEntry = {
    sig = "void(string label, string tooltip, keep fn<void(string path, handle<ecs.panel> panel)> run)",
    doc = "Add an entry of the tool's to the menu of a right click on a file or a folder, in place of the one that its label had\n"
      .. "@param label What the entry says, such as Show uses\n"
      .. "@param tooltip What it does, which shows when the pointer rests on it; an empty text shows none\n"
      .. "@param run Gets the path of the file or folder, in the shown folder, and the files panel, on which it may open a menu; nil takes the entry out",
    fn = setMenuEntry,
  },
  setTemplates = {
    sig = "void(string kind, value<string[]?> labels, keep fn<bool(string path, string template, out string error)> make)",
    doc = "Give the new files of a kind templates to start from, which New lists under the kind's label, in place of those that it had\n"
      .. "@param kind The kind's name (fs.registerKind)\n"
      .. "@param labels The templates by what New calls them, in its order, with the plain one if there is one; nil or none for New to make the kind's files with fs.makeFile\n"
      .. "@param make Makes the file from the chosen template, at a path in the shown folder, to which it may add the kind's ending, and gives false and why when it cannot; nil with no labels",
    fn = setTemplates,
  },
  setMarks = {
    sig = "void(string source, value<files.Marks> marks)",
    doc = "Mark files with a letter in a colour, such as a change that version control sees, in place of the marks that the source gave before\n"
      .. "@param source Who gives the marks, such as the plugin's name\n@param marks Each mark by its file's full path: a letter and a colour; an empty table takes the source's marks away",
    fn = setMarks,
  },
  setHistory = {
    sig = "void(handle<history.history>? history)",
    doc = "Record the files panels' changes in a history, which undo and redo act on in them\n@param history The history; nothing records them in the tool's default history",
    fn = function(h)
      given = h
      for panel in pairs(panels) do
        history.use(panel, h)
      end
    end,
  },
  rename = { sig = "void(handle<ecs.panel> panel)", doc = "Rename the chosen file or folder of a files panel, in its tile or in its row of the tree\n@param panel The files panel, as its keys pass the focused panel", fn = function(panel)
    local state = panels[panel]
    local path = state and state:target()
    if path then
      state:ask({ kind = "rename", path = path, inTree = state:hasKeys("tree") })
    end
  end },
  delete = { sig = "void(handle<ecs.panel> panel)", doc = "Delete the chosen files or folders of a files panel, after asking: they go to the system's trash\n@param panel The files panel, as its keys pass the focused panel", fn = function(panel)
    local state = panels[panel]
    local targets = state and state:targets() or {}
    if #targets > 0 then
      state:delete(targets)
      panel:redraw()
    end
  end },
  back = { sig = "void(handle<ecs.panel> panel)", doc = "Show the previous folder in a files panel's navigation history\n@param panel The files panel", fn = withPanel(function(state)
    state:stepHistory(-1)
  end) },
  forward = { sig = "void(handle<ecs.panel> panel)", doc = "Show the next folder in a files panel's navigation history\n@param panel The files panel", fn = withPanel(function(state)
    state:stepHistory(1)
  end) },
  selected = { sig = "string(handle<ecs.panel> panel)", doc = "The primary chosen file or folder in a files panel's grid\n@param panel The files panel\n@return Its path in the folder, or an empty text", fn = function(panel)
    return panels[panel] and panels[panel].selected or ""
  end },
  selectedAll = { sig = "value<string[]>(handle<ecs.panel> panel)", doc = "Every chosen file or folder in a files panel's grid\n@param panel The files panel\n@return Their paths in the folder, in displayed order", fn = function(panel)
    return panels[panel] and panels[panel]:selectedList() or {}
  end },
})

-- the keys of every file browser, while a files panel has the focus; they act on what the grid or the tree chose (target). A field that has
-- the keys takes them, as typing skips the bindings (OpenECS DESIGN 7.8)
ecs.key.bind("files.tree", "Delete", "files.delete")
ecs.key.bind("files.tree", "F2", "files.rename")
ecs.key.bind("files.tree", "Alt+Left", "files.back")
ecs.key.bind("files.tree", "Alt+Right", "files.forward")
ecs.key.bind("files.tree", "MouseBack", "files.back")
ecs.key.bind("files.tree", "MouseForward", "files.forward")
