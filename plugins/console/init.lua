-- The console: a log of entries that other plugins add, each a box with its level's colour, its time and its text. An entry
-- may name a file and a line, such as "components/coin.lua:12", and a click on it runs the command of the setting
-- console.editor, which opens the file there in the user's code editor. A setting or a folder that an entry names is a link too,
-- to the Settings window or the file manager (DESIGN 31). An entry equal to the one before it stacks on it.
-- Each entry has a source, such as what a tool's program prints or a plugin whose log line it is: the core's event ecs.logged
-- brings every line of the log. Each panel's Show dropdown shows the entries from a level up, from the setting console.show at
-- first, and its checkboxes some sources only. Its Sort dropdown orders them, from the setting console.sort at first: the newest first,
-- the oldest first, by level or by source. A console that is not shown counts the entries it would show in a badge after its title.

local ecs = require("ecs")
local ui = require("ui")
local process = require("process")
local fs = require("fs")
local settings = require("settings")

local STYLES = ui.styles()
local LIMIT = 2000
-- the levels that the Show dropdown offers, from the highest, each showing the entries of its level and the levels above
local LEVELS = { "error", "warn", "info", "debug" }
local NAMES = { "Error", "Warning", "Info", "Debug" }
local RANKS = { error = 1, warn = 2, info = 3, debug = 4 }
-- an entry's frame and text by its level: debug in the text's colour, info in the theme's info blue
local COLORS = { info = "info", warn = "warning", error = "error" }
-- the orders that the Sort dropdown offers; the list keeps the edge where new entries come, so they show while it is there
local SORTS = { "newest", "oldest", "level", "source" }
local SORT_NAMES = { "Newest first", "Oldest first", "Level", "Source" }
local SORT_RANKS = { newest = 1, oldest = 2, level = 3, source = 4 }
-- the colour of a console's badge, by the worst level of the entries it counts, as an entry's frame: info's is the theme's info blue,
-- and debug's the text colour
local BADGE_COLORS = { info = "info", warn = "warning", error = "error" }
-- how much larger than the text an entry's count is, so an entry added many times stands out
local COUNT_SIZE = 1.25

local entries = {} ---@type console.Entry[]
local added = 0 -- grows with each add, so a panel knows when its filtered entries are old
local panels = {} ---@type table<ecs.Panel, table>
local folder = "" -- the folder that the files that entries name are in
local DEFAULT_SOURCE = "output" -- the source of an entry whose adder names none
ecs.setting.declare({
  name = "editor",
  type = "string",
  description = "Command template to open a file at a line in an editor ({file} and {line} placeholders)",
  default = "code --goto {file}:{line}",
})
ecs.setting.declare({
  name = "show",
  type = "choice",
  description = "Default minimum log level shown when opening a new Console",
  choices = NAMES,
  default = "Warning",
})

ecs.setting.declare({
  name = "sort",
  type = "choice",
  description = "Default entry sort order when opening a new Console",
  choices = SORT_NAMES,
  default = "Newest first",
})

local warned = false -- the user was told that the code editor did not start
local add

local function redraw()
  for panel in pairs(panels) do
    panel:redraw()
  end
end

-- the badge after a console's title: how many of the entries it shows came since it was last shown, in the colour of the worst of them
local function showBadge(state)
  state.panel:setBadge(state.unseen > 0 and tostring(state.unseen) or nil, state.unseen > 0 and BADGE_COLORS[state.worst] or nil)
end

-- counts an entry in the badge of each console that is not shown and would show it
local function countUnseen(level, source)
  for _, state in pairs(panels) do
    if not state.visible and RANKS[level] <= RANKS[state.show] and not state.hiddenSources[source] then
      state.worst = (state.unseen == 0 or RANKS[level] < RANKS[state.worst]) and level or state.worst
      state.unseen += 1
      showBadge(state)
    end
  end
end

local isWindows = package.config:sub(1, 1) == "\\"

local function isFile(path)
  local info = fs.info(path)
  return info ~= nil and info.type == "file"
end

-- The path of a command's program: a path as it is, and a name in the folders of PATH. On Windows, a name may lack its ending,
-- such as code for code.cmd, so each ending of PATHEXT is tried too; Windows starts a .cmd or .bat found so through cmd itself.
local function resolve(program)
  local endings = { "" }
  if isWindows then
    -- Windows starts only a file with one of PATHEXT's endings, so a name without one, such as code, takes the first of them, code.cmd,
    -- and never a file of no ending beside it, such as VS Code's script for other systems
    local given = program:match("%.[^./\\]+$")
    endings = {}
    for ending in (os.getenv("PATHEXT") or ".COM;.EXE;.BAT;.CMD"):gmatch("[^;]+") do
      if given and given:lower() == ending:lower() then
        endings = { "" }
        break
      end
      endings[#endings + 1] = ending
    end
  end
  local function withEnding(path)
    for _, ending in ipairs(endings) do
      if isFile(path .. ending) then
        return path .. ending
      end
    end
  end
  if program:find("[/\\]") then
    return withEnding(program)
  end
  for dir in (os.getenv("PATH") or ""):gmatch(isWindows and "[^;]+" or "[^:]+") do
    local path = withEnding(dir .. (isWindows and "\\" or "/") .. program)
    if path then
      return path
    end
  end
end

-- The words of a command, split at spaces; a word in double quotes keeps its spaces, such as a path in Program Files.
local function words(command)
  local out, at = {}, 1
  while true do
    at = command:find("%S", at)
    if not at then
      return out
    end
    local last
    if command:sub(at, at) == '"' then
      last = command:find('"', at + 1, true) or #command + 1
      out[#out + 1] = command:sub(at + 1, last - 1)
    else
      last = (command:find("%s", at) or #command + 1) - 1
      out[#out + 1] = command:sub(at, last)
    end
    at = last + 1
  end
end

-- The path of a file that an entry names. A relative one starts at the console's folder, or else at a plugin's name, as an error in a
-- plugin's code names its file, such as ui/init.lua (OpenECS DESIGN 9.6). A line of the log is about a plugin's file first.
local function pathOf(file, logged)
  if file:match("^/") or file:match("^%a:[/\\]") then
    return file
  end
  local plugin, rest = file:match("^([%w_]+)[/\\](.+)$")
  if plugin and (logged or not isFile(folder .. file)) then
    for _, info in ipairs(ecs.plugins.list()) do
      if info.name == plugin and isFile(info.folder .. rest) then
        return info.folder .. rest
      end
    end
  end
  return folder .. file
end

---Opens a file at a line in the user's code editor.
---@param file string a path, as pathOf takes it
---@param line integer?
---@param logged boolean? the log names it
local function openFile(file, line, logged)
  file = pathOf(file, logged)
  local command = {}
  for _, word in ipairs(words(tostring(ecs.setting.get("console.editor")))) do
    command[#command + 1] = (word:gsub("{file}", function()
      return file
    end):gsub("{line}", tostring(line or 1)))
  end
  local program = command[1] and resolve(command[1])
  if program then
    command[1] = program
    if process.launch(command, "", {}) then
      return
    end
  end
  -- Without the code editor, the system opens the file with the program that it has for such files.
  local started, err = process.openPath(file)
  if not warned then
    warned = true
    add(("The code editor did not start: %s. The setting console.editor names its command."):format(tostring(command[1])), "warn")
  end
  if not started then
    add("The system did not open the file either: " .. tostring(err), "error")
  end
end

-- Opens a folder in the system's file manager, as the system opens a file that the code editor cannot.
local function openFolder(path)
  local started, err = process.openPath(path)
  if not started then
    add("The system did not open the folder: " .. tostring(err), "error")
  end
end

-- An entry's links: those that its adder gave, then those that its text gives of itself: the first setting that it names, declared by a
-- plugin, such as console.editor, which the Settings window opens at, and the first folder that it names, which the system's file manager
-- opens, each unless the adder gave a link of the same text; nil for none.
local function linksOf(text, given)
  local out, texts = {}, {}
  for _, link in ipairs(given or {}) do
    ecs.check(type(link) == "table" and type(link.text) == "string", "console.add takes links with a text.")
    out[#out + 1], texts[link.text] = { text = link.text, tooltip = link.tooltip, link = link.link }, true
  end
  for name in text:gmatch("[%a_][%w_]*%.[%w_.]*[%w_]") do
    if ecs.setting.explain(name) then
      local label = "Open the setting " .. name
      if not texts[label] then
        out[#out + 1] = { text = label, tooltip = "Open Settings at " .. name, setting = name }
      end
      break
    end
  end
  for word in text:gmatch("[^%s'\"`()<>,;]+") do
    -- the stops after a path, and the slash that ends a folder's path, which fs does not take
    local path = word:gsub("[.:]+$", ""):gsub("(.)[/\\]+$", "%1")
    if path:find("[/\\]") then
      -- a relative path starts at the console's folder, or else at the working folder, as the program that printed it may have
      local full = (path:match("^/") or path:match("^%a:[/\\]") or path:match("^\\\\")) and path or folder .. path
      local info = fs.info(full)
      if not (info and info.type == "folder") and full ~= path then
        full, info = path, fs.info(path)
      end
      if info and info.type == "folder" then
        if not texts["Open the folder"] then
          out[#out + 1] = { text = "Open the folder", tooltip = "Open " .. full .. " in the file manager", folder = full }
        end
        break
      end
    end
  end
  return #out > 0 and out or nil
end

-- what a click on a link of an entry's adder calls, by the entry: beside the entry, as console.entries gives it as a value
local followers = setmetatable({}, { __mode = "k" }) ---@type table<console.Entry, fun(link: any)>

-- Goes where a link of an entry leads: to the setting or the folder that the text names, or where its adder takes it.
local function follow(entry, link)
  if link.setting then
    settings.show(link.setting)
  elseif link.folder then
    openFolder(link.folder)
  else
    followers[entry](link.link)
  end
end

-- time is given for a line of the log, and is now for what a plugin adds
function add(text, level, links, source, onLink, time)
  text = tostring(text):gsub("\r?\n$", "")
  source = source and source ~= "" and source or DEFAULT_SOURCE
  local logged = time ~= nil
  time = time or tostring(os.date("%H:%M:%S"))
  local last = entries[#entries]
  if last and last.text == text and last.level == level and last.source == source then
    last.count, last.time = last.count + 1, time
    if links then
      last.links, followers[last] = linksOf(text, links), onLink
    end
  else
    local file, number = text:match("([%w_%-./\\]+%.%a+):(%d+)")
    local entry = { text = text, level = level, source = source, logged = logged, time = time, count = 1, file = file, line = tonumber(number), links = linksOf(text, links), serial = added + 1 }
    entries[#entries + 1], followers[entry] = entry, onLink
  end
  added += 1
  countUnseen(level, source)
  while #entries > LIMIT do
    table.remove(entries, 1)
  end
  redraw()
end

-- every line of the log, which the core's setting ecs.log chooses, with its plugin as its source; the Show dropdown hides the
-- lower levels
ecs.event.subscribe("ecs.logged", function(_, line)
  add(line.message, line.level, nil, line.plugin, nil, (line.time:gsub("%.%d+$", "")))
end)

-- An entry's links in a row.
local function linkRow(entry)
  if not entry.links then
    return false
  end
  local out = {}
  for _, link in ipairs(entry.links) do
    out[#out + 1] = ui.text({ { text = link.text, link = "action" } }, {
      style = STYLES.note, tooltip = link.tooltip, onLink = function()
        follow(entry, link)
      end,
    })
  end
  return ui.row({ gap = 8 }, out)
end

-- An entry's box: its time, the place it names as a link, and its count, above its text, framed in its level's colour.
local function entryBox(entry, chosen)
  local color = COLORS[entry.level]
  return ui.column({ id = "entry" .. entry.serial, padding = 4, gap = 2, background = chosen and "selected" or "tabRow", border = color or "frame" }, {
    ui.row({ gap = 8, wrap = true }, {
      ui.text(entry.time, { style = STYLES.note }),
      ui.text(entry.source, { style = STYLES.note, tooltip = "Where this entry comes from" }),
      entry.file and ui.text({ { text = entry.file .. ":" .. (entry.line or 1), link = "open" } }, {
        style = STYLES.note, tooltip = "Open in code editor", onLink = function()
          openFile(entry.file, entry.line, entry.logged)
        end,
      }) or false,
      linkRow(entry),
      ui.space(),
      -- the count of an entry added again in a row, bold, larger, in its level's colour or the accent, so it stands out
      entry.count > 1 and ui.text({ { text = "×" .. entry.count, bold = true, color = color or "accent" } },
        { id = "count" .. entry.serial, size = (ecs.setting.get("ecs.fontSize") or 14) * COUNT_SIZE, tooltip = "Repeated this many times" }) or false,
    }),
    ui.text(entry.text, { font = "mono", color = color, wrap = true }),
  })
end

-- Goes to what an entry is about: the file and line it names, or else its first link, such as the object that raised it.
local function goTo(entry)
  if entry.file then
    openFile(entry.file, entry.line, entry.logged)
  elseif entry.links then
    follow(entry, entry.links[1])
  end
end

-- Puts an entry's text on the clipboard, with the times it was added in a row when it stacked.
local function copy(entry)
  ecs.clipboard.setText(entry.count > 1 and ("%s (×%d)"):format(entry.text, entry.count) or entry.text)
end

-- each panel's state is an object of Console, whose functions are methods
local Console = {}
Console.__index = Console

-- The menu of a right click on an entry, which the click chose.
function Console:menu(entry)
  self.chosen = entry
  self.panel:openMenu({
    { label = "Go to", enabled = entry.file ~= nil or entry.links ~= nil, onClick = function()
      goTo(entry)
    end },
    { label = "Copy", keys = "Ctrl+C", onClick = function()
      copy(entry)
    end },
  })
end

-- a new panel shows from the level of the setting console.show, and a restored one from its own
function Console.create(panel, saved)
  local state = setmetatable({ panel = panel, follow = true, show = "warn", sort = "newest", hiddenSources = {}, visible = false, unseen = 0 }, Console)
  for i, name in ipairs(NAMES) do
    if ecs.setting.get("console.show") == name then
      state.show = LEVELS[i]
    end
  end
  for i, name in ipairs(SORT_NAMES) do
    if ecs.setting.get("console.sort") == name then
      state.sort = SORTS[i]
    end
  end
  if type(saved) == "table" and RANKS[saved.show] then
    state.show = saved.show
  end
  if type(saved) == "table" and SORT_RANKS[saved.sort] then
    state.sort = saved.sort
  end
  if type(saved) == "table" and type(saved.hiddenSources) == "table" then
    state.hiddenSources = saved.hiddenSources
  end
  panels[panel] = state
  return state
end

-- the entries that the panel's Show dropdown, checkboxes and search show in the order of its Sort, how many each level has, and the sources
-- in order of their first entry, with how many each has of the level shown; they are kept until an entry is added, the entries are cleared, or the
-- search, the level or a checkbox changes, as a draw that only a hover asks for filters the same entries
function Console:filter()
  local rank = RANKS[self.show]
  local key = self.show .. "\0" .. self.sort .. "\0" .. (self.search or "")
  for source in pairs(self.hiddenSources) do
    key = key .. "\0" .. source
  end
  local kept = self.filtered

  if kept and kept.entries == entries and kept.added == added and kept.key == key then
    return kept
  end

  kept = { entries = entries, added = added, key = key, shown = {}, places = {}, bySerial = {}, counts = { debug = 0, info = 0, warn = 0, error = 0 }, sources = {}, bySource = {} }
  local shown, counts, sources, bySource = kept.shown, kept.counts, kept.sources, kept.bySource

  for _, entry in ipairs(entries) do
    counts[entry.level] = (counts[entry.level] or 0) + entry.count
    if not bySource[entry.source] then
      sources[#sources + 1], bySource[entry.source] = entry.source, 0
    end
    -- a source counts the entries of the level shown and the levels above, as Show shows them
    bySource[entry.source] += RANKS[entry.level] <= rank and entry.count or 0
    if RANKS[entry.level] <= rank and not self.hiddenSources[entry.source] and ui.matches(self.search or "", entry.text) then
      shown[#shown + 1] = entry
    end
  end

  -- the Sort dropdown's order: by arrival, either way, or by level, the worst first, or by source, A to Z, each the newest first
  local sort = self.sort
  if sort ~= "oldest" then
    table.sort(shown, function(a, b)
      if sort == "level" and a.level ~= b.level then
        return RANKS[a.level] < RANKS[b.level]
      elseif sort == "source" and a.source ~= b.source then
        return a.source < b.source
      end
      return a.serial > b.serial
    end)
  end
  for place, entry in ipairs(shown) do
    kept.places[entry], kept.bySerial[entry.serial] = place, entry
  end

  self.filtered = kept
  return kept
end

function Console:view()
  local filtered = self:filter()
  local counts, shown = filtered.counts, filtered.shown
  local items, selected = {}, self.chosen and filtered.places[self.chosen]
  -- the entry being read stays in place as entries come before it: ui learns its place now, and a long console builds only the
  -- entries in view, around it
  local anchored = ui.anchored(self.panel, "entries")
  local reading = anchored and filtered.bySerial[tonumber(anchored:match("^entry(%d+)$"))]
  if reading then
    ui.anchorMoved(self.panel, "entries", filtered.places[reading])
  end
  local first, last = ui.range(self.panel, "entries", #shown)
  -- oldest first, a console whose newest entry, its last, was in view keeps it in view as entries come, as a terminal does, also one that
  -- was too short to scroll; one scrolled away from it stays where it is. Newest first, the entry being read stays in place (above)
  local following = self.sort == "oldest" and self.atEnd ~= false and #shown > (self.endCount or 0)
  self.atEnd = following or #shown == 0 or last >= #shown
  self.endCount, self.following = #shown, following
  for index = first, last do
    items[#items + 1] = entryBox(shown[index], shown[index] == self.chosen)
  end
  self.shown, self.built = #shown, #items
  if #shown == 0 then
    items[1] = ui.text(#entries == 0 and "No log entries yet." or "All entries are hidden by the filters.", { style = STYLES.note, selectable = false })
  end
  -- the search shows only the entries that hold each word typed
  local header = {}
  header[#header + 1] = ui.search(self.search or "", { width = 200, placeholder = "Search logs", onChange = function(text)
    self.search = text ~= "" and text or nil
  end })
  header[#header + 1] = ui.space()
  -- the Show dropdown shows the entries from a level up, and how many each choice shows; a level without entries is left out, as a tool built
  -- without debug lines has none, but the one shown stays
  local choices, levels, chosen, total = {}, {}, 0, 0
  for i, level in ipairs(LEVELS) do
    total += counts[level] or 0
    if (counts[level] or 0) > 0 or level == self.show then
      choices[#choices + 1] = ("%s (%d)"):format(NAMES[i], total)
      levels[#levels + 1] = level
      chosen = level == self.show and #levels or chosen
    end
  end
  self.offered = levels
  -- a dropdown wraps with its name, and is as wide as its longest choice
  local function named(name, dropdown)
    header[#header + 1] = ui.row({ gap = 8, align = "center" }, { ui.text(name, { style = STYLES.note }), dropdown })
  end
  named("Show", ui.dropdown(chosen, choices, {
    id = "show", tooltip = "Minimum log level to show (empty levels are hidden)", onChange = function(choice)
      self.show = levels[choice]
    end,
  }))
  -- the Sort dropdown orders the entries; a change shows the edge where new ones come
  named("Sort", ui.dropdown(SORT_RANKS[self.sort], SORT_NAMES, {
    id = "sort", onChange = function(choice)
      self.sort, self.follow = SORTS[choice], true
    end,
  }))
  header[#header + 1] = ui.button("Clear", { id = "clear", onClick = function()
    entries = {}
    redraw()
  end })
  -- a checkbox for each source shows its entries or hides them
  local sources = { ui.text("Sources", { style = STYLES.note }) }
  for _, source in ipairs(filtered.sources) do
    sources[#sources + 1] = ui.row({ gap = 8, align = "center" }, {
      ui.toggle(not self.hiddenSources[source], {
        id = "source:" .. source, look = "check", label = source, tooltip = "Show the entries of this source",
        onChange = function(on)
          self.hiddenSources[source] = not on or nil
        end,
      }),
      -- its count, bold in the accent, so it stands out from the name
      ui.text({ { text = tostring(filtered.bySource[source]), bold = true, color = "accent" } }, { id = "count:" .. source }),
    })
  end
  if #filtered.sources == 0 then
    sources[#sources + 1] = ui.text("none yet", { style = STYLES.note })
  end
  -- the search, the Show dropdown and Clear are a bar along the top, over the sources and the entries
  return ui.column({}, {
    ui.row({ style = STYLES.bar, gap = 8, align = "center", wrap = true }, header),
    ui.row({ style = STYLES.bar, gap = 8, align = "center", wrap = true }, sources),
    -- a click chooses an entry, a double click or Return goes to what it is about, as in every list (OpenECS-std DESIGN 5), and a right
    -- click opens its menu
    -- the list stays at the edge where new entries come while it is there, and elsewhere keeps the entry at its top in place
    ui.list({ id = "entries", padding = 8, gap = 4, grow = 1, anchor = self.sort == "oldest" and "end" or "start", count = #shown, first = first, selected = selected, onSelect = function(index)
      self.chosen = shown[index]
    end, onOpen = function(index)
      if shown[index] then
        goTo(shown[index])
      end
    end, onMenu = function(index)
      if index and shown[index] then
        self:menu(shown[index])
      end
    end }, items),
  })
end

-- a new console, and a change of Sort, show the edge where new entries come
function Console:afterShow()
  if self.follow and self.shown > 0 then
    self.follow = false
    ui.revealItem(self.panel, "entries", self.sort == "oldest" and self.shown or 1)
  elseif self.following then
    ui.revealItem(self.panel, "entries", self.shown)
  end
end

-- a console that shows clears its badge; one that is hidden counts the entries that come
function Console:event(event)
  if event.type == "shown" or event.type == "hidden" then
    self.visible = event.type == "shown"
    self.unseen = self.visible and 0 or self.unseen
    showBadge(self)
  end
end

-- what the panel reads back when it opens again: the level it shows from, its order and the sources it hides
function Console:saveState()
  return { show = self.show, sort = self.sort, hiddenSources = self.hiddenSources }
end

-- what a test reads of the panel, which the session does not keep (OpenECS DESIGN 4.1): that too, how many entries show and are built, each
-- source's count, the first ten entries' texts, and where the bar's dropdowns and Clear are
function Console:testState()
  local filtered = self:filter()
  local order, count = {}, nil
  for i = 1, math.min(10, #filtered.shown) do
    order[i] = filtered.shown[i].text
    -- the first shown entry's count of repeats, for a test of its look
    count = count or (filtered.shown[i].count > 1 and ui.rect(self.panel, "count" .. filtered.shown[i].serial)) or nil
  end
  return { show = self.show, offered = self.offered, sort = self.sort, hiddenSources = self.hiddenSources, shown = self.shown, built = self.built, chosen = self.chosen and self.chosen.text or nil,
    sources = filtered.bySource, order = order, rects = { show = ui.rect(self.panel, "show"), sort = ui.rect(self.panel, "sort"), clear = ui.rect(self.panel, "clear"), count = count } }
end

function Console:destroy()
  panels[self.panel] = nil
end

ecs.panel.registerType(ui.panelType({
  name = "log",
  title = "Console",
  category = "Debug",
  create = Console.create,
  view = Console.view,
  afterShow = Console.afterShow,
  event = Console.event,
  saveState = Console.saveState,
  testState = Console.testState,
  destroy = Console.destroy,
}))

ecs.service.register({
  add = {
    sig = "void(string text, string level, value<console.Link[]?> links, string source, keep fn<void(value link)> onLink)",
    doc = "Add an entry to the console, which stacks on the last one when it is equal, from the same source\n"
      .. "@param text The entry's text, which may hold many lines\n@param level debug, info, warn or error; info when empty or nil\n"
      .. "@param links Links to show after the place that the entry names, such as to the object that raised an error; nil for none\n"
      .. "@param source Where it comes from, such as \"game\", which the console's checkboxes show or hide; \"output\" when empty or nil\n"
      .. "@param onLink What a click on one of the links calls, with that one's link; needed with links",
    fn = function(text, level, links, source, onLink)
      level = level and level ~= "" and level or "info"
      ecs.check(RANKS[level], "console.add takes the level debug, info, warn or error.")
      links = type(links) == "table" and #links > 0 and links or nil
      ecs.check(not links or type(onLink) == "function", "console.add takes, with links, the function that gets a clicked one's link.")
      add(text, level, links, source, onLink)
    end,
  },
  clear = { sig = "void()", doc = "Clear the console", fn = function()
    entries = {}
    redraw()
  end },
  entries = { sig = "value<console.Entry[]>()", doc = "The console's entries\n@return The entries, each a table of its text, level, time, count, and the file and line it names (console.Entry)", fn = function()
    return entries
  end },
  setFolder = { sig = "void(string folder)", doc = "Say which folder the files that the entries name are in\n@param folder The folder's path, ending with a slash", fn = function(path)
    folder = path
  end },
  open = { sig = "void(string file, int line)", doc = "Open a file at a line in the code editor\n@param file The file's path; a relative one starts at the console's folder, or at a plugin's name, as in ui/init.lua\n@param line The line, from 1", fn = function(file, line)
    openFile(file, line)
  end },
  copy = { sig = "void(handle<ecs.panel> panel)", doc = "Copy the chosen entry's text, as Ctrl+C does in the console\n@param panel The console, as its keys pass the focused panel; nothing happens without a chosen entry or while its search has the keys", fn = function(panel)
    local state = panels[panel]
    if state and state.chosen and not ui.focus(panel) then
      copy(state.chosen)
    end
  end },
})

-- a badge in a colour of the theme takes the theme's new colour
ecs.event.subscribe("ecs.settingChanged", function(_, changed)
  if changed.name:match("^ecs%.color") then
    for _, state in pairs(panels) do
      showBadge(state)
    end
  end
end)

-- the console's default key; presets and the user's settings can change it
ecs.key.bind("console.log", "Ctrl+C", "console.copy")
