-- The key list: every key binding of the tool, by the plugin whose function it runs, to change, remove or add one for every tool or for this one
-- alone, in the user's settings files (DESIGN 33).
-- It reads and changes the bindings with ecs.key (OpenECS DESIGN 7.8), and is built with the ui standard plugin.

local ecs = require("ecs")

local ui = require("ui")

local STYLES = ui.styles()

-- version of a list's saved state: whether changes are for this tool alone; ui keeps the closed sections beside it
local STATE_VERSION = 2

-- what a change is for, as the bar shows it: each is a settings file of the user's, as in the settings window (DESIGN 12)
local SCOPES = { "Every tool", "This tool" }
local SCOPE_TOOLTIPS = { "Your changes are for every tool", "Your changes are for this tool alone" }

local PREFIX = "prefix"
-- what sets a plugin's folder apart from its scopes in the dropdown of Add a key
local SCOPE_FOLDER = " › "
local TOOL = "" -- the whole tool's scope, in tables keyed by scope; ecs.key takes nil for it

local lists = {} -- every open list's state, by its panel handle

-- the scope that ecs.key takes
local function keyScope(scope)
  return scope ~= TOOL and scope or nil
end

-- the core prefix as the user's keyboard labels it
local function prefixLabel()
  return ecs.key.label(tostring(ecs.setting.get("ecs.prefix")))
end

-- a section's title: the whole tool, the keys after the core prefix, all of a plugin's panels, or a panel type's title;
-- a plugin's name has no dot, and a panel type's has one
local function scopeTitle(scope, titles)
  if scope == TOOL then
    return "Everywhere"
  elseif scope == PREFIX then
    return ("After the prefix, %s"):format(prefixLabel())
  elseif not scope:find(".", 1, true) then
    return ("Every panel of %s"):format(scope)
  end

  return titles[scope] and ("%s (%s)"):format(titles[scope], scope) or scope
end

-- where a binding works, as its row says it: everywhere, after the prefix, in every panel of a plugin, or in a panel type's panels
local function scopeWhere(scope, titles)
  if scope == TOOL then
    return "everywhere"
  elseif scope == PREFIX then
    return ("after the prefix, %s"):format(prefixLabel())
  elseif not scope:find(".", 1, true) then
    return ("in every panel of %s"):format(scope)
  end

  return ("in %s"):format(titles[scope] or scope)
end

-- the plugin whose function a binding runs, which names its section: "ecs" for the core's, and a removed key's under its own section
local REMOVED = "~removed"

local function ownerOf(binding)
  local func = binding["function"]
  return func == false and REMOVED or tostring(func):match("^[^.]+") or tostring(func)
end

-- a section's title: the core, a plugin, or the keys that are taken away
local function ownerTitle(owner)
  return owner == "ecs" and "Core" or owner == REMOVED and "Removed keys" or owner
end

-- the core's section first, then the plugins' by name, and the removed keys last
local function ownerOrder(owner)
  return owner == "ecs" and "" or owner
end

-- sorts plugins and panel types by name, with each plugin just before its own panel types, whatever other plugins' names hold
local function byScope(a, b)
  return (a:gsub("%.", "\1")) < (b:gsub("%.", "\1"))
end

-- each panel's state is an object of Keys, whose functions are methods
local Keys = {}
Keys.__index = Keys

-- the bindings that run, and those that clash, by the plugin whose function they run: the core's first, then the plugins by name; each
-- plugin's by where they work, the whole tool's first, then by key
function Keys:readBindings()
  local functions, titles = {}, {}

  for _, entry in ipairs(ecs.key.functions()) do
    functions[entry.name] = entry
  end

  for _, entry in ipairs(ecs.panel.listTypes()) do
    titles[entry.name] = entry.title
  end

  local bindings = {}

  for _, binding in ipairs(ecs.key.list()) do
    if binding.active or binding.clash then
      local entry = {
        key = binding.key,
        label = ecs.key.label(binding.key),
        ["function"] = binding["function"],
        scope = binding.scope or TOOL,
        layer = binding.layer,
        clash = binding.clash,
        about = functions[binding["function"]],
      }
      entry.owner = ownerOf(entry)
      bindings[#bindings + 1] = entry
    end
  end

  local function order(scope)
    return scope == TOOL and 0 or scope == PREFIX and 1 or 2
  end

  -- by their words, with numbers by their size, so "F10" and "Workspace 10" come after the second ones
  for _, entry in ipairs(bindings) do
    entry.sortBy = entry.label:gsub("%d+", function(digits)
      return ("%09d"):format(digits)
    end)
  end

  table.sort(bindings, function(a, b)
    if a.owner ~= b.owner then
      return ownerOrder(a.owner) < ownerOrder(b.owner)
    elseif order(a.scope) ~= order(b.scope) then
      return order(a.scope) < order(b.scope)
    elseif a.scope ~= b.scope then
      return byScope(a.scope, b.scope)
    end

    return a.sortBy < b.sortBy
  end)

  self.functions, self.titles, self.all = functions, titles, bindings
end

-- the text a search matches: the key, as the keyboard labels it and as the binding has it, the function's name and description, the scope, and
-- "this tool" when the binding is its own
function Keys:searchText(binding)
  local about = binding.about
  local own = binding.layer == "tool" and "this tool" or ""
  return table.concat({ binding.label, binding.key, tostring(binding["function"]), about and about.description or "", scopeWhere(binding.scope, self.titles),
    ownerTitle(binding.owner), own }, "\n")
end

function Keys:refresh()
  self:readBindings()
  self.bindings = {}

  for _, binding in ipairs(self.all) do
    if ui.matches(self.query, self:searchText(binding)) then
      self.bindings[#self.bindings + 1] = binding
    end
  end

  self.panel:redraw()
end

-- says why a key is not changed
local function report(key, ok, message)
  if not ok then
    ecs.log.warn(message or ("The key '%s' cannot be set."):format(key))
  end
end

-- changes a key where the bar says: for this tool alone, or for every tool, this one among them, so its own binding goes first. nil takes the
-- user's binding away there
function Keys:setKey(scope, key, value)
  local ok, message

  if self.forTool then
    ok, message = ecs.key.setForTool(keyScope(scope), key, value)
  else
    ok, message = ecs.key.setForTool(keyScope(scope), key, nil)

    if ok then
      ok, message = ecs.key.set(keyScope(scope), key, value)
    end
  end

  report(key, ok, message)
end

-- the binding that runs in a scope now for a key that the user's keyboard labels so, or nil: bindings may name one key in several ways
local function boundTo(scope, label)
  for _, binding in ipairs(ecs.key.list()) do
    if binding.active and (binding.scope or TOOL) == scope and ecs.key.label(binding.key) == label then
      return binding
    end
  end
end

-- takes a key away from its function: the user's own binding goes, and a key that a layer below still binds to the function is removed. While
-- changes are for this tool alone, the user's bindings for every tool are below too
function Keys:unbind(binding)
  if binding.layer == "tool" or binding.layer == "user" and not self.forTool then
    self:setKey(binding.scope, binding.key, nil)
  end

  local below = boundTo(binding.scope, binding.label)

  if below and below["function"] == binding["function"] then
    self:setKey(binding.scope, below.key, false)
  end
end

-- names a binding's row and its controls: bindings of one key clash, so their functions tell them apart
local function rowId(binding)
  return binding.scope .. ":" .. binding.key .. (binding.clash and ":" .. tostring(binding["function"]) or "")
end

-- gives a binding's function another key in its scope; its row stays the chosen one, though its key names it
function Keys:rebind(binding, key)
  local label = ecs.key.label(key)
  local chosen = rowId(binding) == self.chosen

  if label ~= binding.label then
    self:setKey(binding.scope, key, binding["function"])
    self:unbind(binding)
  end

  self:refresh()

  for _, other in ipairs(chosen and self.bindings or {}) do
    if other.scope == binding.scope and other.label == label and other["function"] == binding["function"] then
      self.chosen = rowId(other)
    end
  end
end

-- takes the user's binding in effect away: this tool's own, or the one for every tool
function Keys:reset(binding)
  local set = binding.layer == "tool" and ecs.key.setForTool or ecs.key.set
  report(binding.key, set(keyScope(binding.scope), binding.key, nil))
  self:refresh()
end

function Keys:bindingRow(binding)
  local func = binding["function"]
  local own = binding.layer == "tool"
  local changed = own or binding.layer == "user"
  local id = rowId(binding)
  local title, note

  local where = scopeWhere(binding.scope, self.titles)

  if func == false then
    title, note = "Removed", ("The key does nothing %s, as a binding below it is taken away"):format(where)
  else
    title = binding.about and binding.about.description ~= "" and binding.about.description or func
    note = ("%s, %s"):format(binding.about and func or func .. ", which no plugin registers", where)
  end

  -- two plugins that bind one key for the whole tool: neither runs until the user, or the preset, chooses one (OpenECS DESIGN 7.8)
  if binding.clash then
    note = ("%s. Another plugin binds the key too, so neither runs: Use this one binds it in your settings"):format(note)
  end

  -- the key, or that of a binding that was removed, then its buttons: Reset for one that the user's settings changed, and Use this one for a key
  -- that clashes, or a cross that takes the key away; while changes are for this tool alone, a binding for every tool has no Reset
  local controls = {
    func ~= false and ui.key(binding.key, {
      id = "key:" .. id,
      grow = 1,
      -- a key that runs something where the binding works is asked about first (DESIGN 33)
      asks = true,
      scope = keyScope(binding.scope),
      tooltip = "Click, then press a new key",
      onChange = function(key)
        self:rebind(binding, key)
      end,
    }) or ui.text(binding.label, { grow = 1, color = "textDim" }),
  }

  if own or changed and not self.forTool then
    -- ui's reset icon, as a button that gives a value its default again is everywhere (DESIGN 5)
    controls[#controls + 1] = ui.button({ ui.icon("reset") }, {
      id = "reset:" .. id,
      slot = "end",
      tooltip = "Reset to default key",
      onClick = function()
        self:reset(binding)
      end,
    })
  end

  if binding.clash then
    controls[#controls + 1] = ui.button("Use this one", {
      id = "use:" .. id,
      slot = "end",
      onClick = function()
        self:setKey(binding.scope, binding.key, func)
        self:refresh()
      end,
    })
  elseif func ~= false then
    controls[#controls + 1] = ui.button("×", {
      id = "remove:" .. id,
      slot = "end",
      tooltip = "Remove the key",
      onClick = function()
        self:unbind(binding)
        self:refresh()
      end,
    })
  end

  for _, shown in ipairs({ "row:", "key:", "use:", "remove:", "reset:" }) do
    self.shown[#self.shown + 1] = shown .. id
  end

  -- the buttons of the question that the key asks
  self.shown[#self.shown + 1], self.shown[#self.shown + 2] = "key:" .. id .. ":use", "key:" .. id .. ":cancel"

  -- a property row, as every panel's: the names of a section line up, and so do the keys
  local name = { { text = title, color = binding.clash and "error" or changed and "accent" or nil }, own and { text = "  this tool", color = "textDim" } or nil }
  return ui.property(name, { id = "row:" .. id, padding = 6, note = note }, controls)
end

-- the scopes a new key may go to: the whole tool, the prefix, and the panel types, each plugin's before its own
function Keys:scopeChoices()
  local scopes, names, plugins = { TOOL, PREFIX }, {}, {}

  for name in pairs(self.titles) do
    local plugin = name:match("^[^.]+")
    names[#names + 1] = name

    if not plugins[plugin] then
      plugins[plugin] = true
      names[#names + 1] = plugin
    end
  end

  table.sort(names, byScope)

  for _, name in ipairs(names) do
    scopes[#scopes + 1] = name
  end

  -- a panel type's scope and its plugin's are in a folder of the plugin's name, which the dropdown's menu opens as a submenu
  local texts = {}

  for i, scope in ipairs(scopes) do
    local plugin = scope ~= TOOL and scope ~= PREFIX and scope:match("^[^.]+")
    texts[i] = plugin and plugin .. SCOPE_FOLDER .. (scope == plugin and "Every panel" or self.titles[scope] or scope) or scopeTitle(scope, self.titles)
  end

  return scopes, texts
end

-- the row that adds a key: a function, a scope, then a key, which binds it at once
function Keys:addRow()
  local names = {}

  for name in pairs(self.functions) do
    names[#names + 1] = name
  end

  table.sort(names)
  local scopes, scopeTexts = self:scopeChoices()
  local chosen = self.newFunction and names[self.newFunction]

  return ui.section("Add a key", { id = "add", fold = false }, {
    ui.row({ gap = 6 }, {
      ui.dropdown(self.newFunction or 0, names, {
        id = "new:function",
        width = 0,
        grow = 3,
        placeholder = "Function",
        -- the functions' names are in folders by their dots, as ecs.workspace.switch2
        folders = ".",
        onChange = function(selected)
          self.newFunction = selected
        end,
      }),
      ui.dropdown(self.newScope or 1, scopeTexts, {
        id = "new:scope",
        folders = SCOPE_FOLDER,
        width = 0,
        grow = 2,
        onChange = function(selected)
          self.newScope = selected
        end,
      }),
      ui.key("", {
        id = "new:key",
        width = 0,
        grow = 1,
        asks = chosen ~= nil,
        scope = keyScope(scopes[self.newScope or 1]),
        tooltip = chosen and "Click, then press a key for " .. chosen or "Select an action first",
        onChange = function(key)
          if chosen then
            self:setKey(scopes[self.newScope or 1], key, chosen)
            self.newFunction = nil
            self:refresh()
          end
        end,
      }),
    }),
  })
end

-- a list of one plugin's bindings: a press on a row chooses it, and the row's control gets the press too; Up and Down choose a row, and go on to
-- the next section's list at the end of one, as in the settings window, and Return waits for the chosen one's new key, as a click on its key does
function Keys:bindingList(owner, bindings, rows)
  local chosen

  for index, binding in ipairs(bindings) do
    chosen = rowId(binding) == self.chosen and index or chosen
  end

  return ui.list({
    id = "list:" .. owner,
    gap = 4,
    selected = chosen,
    onSelect = function(index)
      self.chosen = rowId(bindings[index])
      self.panel:redraw()
    end,
    onOpen = function(index)
      self:edit(bindings[index])
    end,
  }, rows)
end

-- waits for a binding's new key, as a click on its key does; one that was removed has none to change
function Keys:edit(binding)
  if binding and binding["function"] ~= false then
    ui.edit(self.panel, "key:" .. rowId(binding))
  end
end

function Keys:chosenBinding()
  for _, binding in ipairs(self.bindings) do
    if rowId(binding) == self.chosen then
      return binding
    end
  end
end

-- the list's elements: the search and what a change is for, the row that adds a key, then a section for each plugin whose functions the keys
-- run, the core's first; ui keeps which sections are closed, and a search shows them all open (DESIGN 5)
function Keys:view(surface)
  local sections, group, rows = {}, {}, {}
  self.shown, self.scale = { "scope", "search:clear", "new:key", "new:key:use", "new:key:cancel" }, surface.scale

  for i, binding in ipairs(self.bindings) do
    group[#group + 1], rows[#rows + 1] = binding, self:bindingRow(binding)

    if i == #self.bindings or binding.owner ~= self.bindings[i + 1].owner then
      sections[#sections + 1] = ui.section(ownerTitle(binding.owner), {
        id = "owner:" .. binding.owner,
        open = self.query ~= "" or nil,
      }, { self:bindingList(binding.owner, group, rows) })
      group, rows = {}, {}
    end
  end

  if #sections == 0 then
    sections[1] = ui.text(self.query ~= "" and "No matching key bindings." or "No key bindings registered.", { style = STYLES.note })
  end

  return ui.column({ style = STYLES.view }, {
    ui.row({ gap = 6, align = "center", wrap = true }, {
      ui.search(self.query, {
        grow = 1,
        placeholder = "Search keys",
        results = self.bindings[1] and "list:" .. self.bindings[1].owner or nil,
        onChange = function(query)
          self.query = query
          self:refresh()
        end,
        -- Return waits for the chosen row's new key
        onSubmit = function()
          self:edit(self:chosenBinding())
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
    self:addRow(),
    ui.scroll({ id = "bindings", gap = 8, grow = 1 }, sections),
  })
end

function Keys.create(panel, saved, version)
  local list = setmetatable({ panel = panel, bindings = {}, all = {}, functions = {}, titles = {}, query = "" }, Keys)
  list.forTool = version == STATE_VERSION and saved and saved.forTool or nil
  lists[panel] = list
  list:refresh()
  return list
end

function Keys:destroy()
  lists[self.panel] = nil
end

-- what the panel reads back when it opens again
function Keys:saveState()
  return { forTool = self.forTool or nil }
end

function Keys:event(event)
  -- plugins may have registered functions and panel types since the list was drawn
  if event.type == "shown" then
    self:refresh()
  end
end

-- what a test reads of the panel, which no session keeps (OpenECS DESIGN 4.1): the keys of the rows, as they show, and the rectangles of the
-- rows' keys and buttons in the last show, by id, in the panel's surface pixels; the chosen row's id; and what a key asks
function Keys:testState()
  local rects, keys, scale = {}, {}, self.scale or 1

  for i, binding in ipairs(self.bindings) do
    keys[i] = ecs.key.label(binding.key)
  end

  for _, id in ipairs(self.shown or {}) do
    local rect = ui.rect(self.panel, id)
    rects[id] = rect and { x = rect.x * scale, y = rect.y * scale, width = rect.width * scale, height = rect.height * scale }
  end
  return { rects = rects, keys = keys, chosen = self.chosen, question = ui.question(self.panel) }
end

ecs.panel.registerType(ui.panelType({
  name = "list",
  title = "Keys",
  category = "Tool",
  stateVersion = STATE_VERSION,
  create = Keys.create,
  destroy = Keys.destroy,
  saveState = Keys.saveState,
  view = Keys.view,
  event = Keys.event,
  testState = Keys.testState,
}))

-- the keys of a plugin that is enabled or disabled, and a new prefix, show at once
local function refreshAll()
  for _, list in pairs(lists) do
    list:refresh()
  end
end

ecs.event.subscribe("ecs.pluginsChanged", refreshAll)

ecs.event.subscribe("ecs.settingChanged", function(_, value)
  if value and value.name == "ecs.prefix" then
    refreshAll()
  end
end)

-- opens the key list, or shows the one that is open
local function open()
  -- the open one, in this workspace first, or a new one (OpenECS DESIGN 6.11)
  local panel, message = ecs.layout.openOrFocus("keys.list")

  if panel and lists[panel] then
    lists[panel]:refresh()
  elseif not panel then
    ecs.log.warn(message or "Cannot open the key list.")
  end
end

ecs.service.register({
  open = { sig = "void()", doc = "Open Keys", fn = open },
})

-- its key after the prefix; its panel is in the menu Panel, as every panel type is
ecs.key.bind("prefix", "K", "keys.open")

-- the list of the keys after the prefix: while the core waits for one, a popup at the bottom right of the focused panel's OS window lists them with what they do now,
-- in sections, from the core's event ecs.prefix (OpenECS DESIGN 7.5)
local draw = require("draw")

local PREFIX_SECTIONS = { "Navigation", "Panel", "Layout", "Tool", "More" }

-- the sections of the core's functions, by the start of their names; the core's other functions act on the panel, and the plugins' are More
local SECTION_STARTS = {
  { "ecs.layout.focus", 1 },
  { "ecs.layout.moveToWorkspace", 1 },
  { "ecs.layout.move", 1 },
  { "ecs.layout.nextTab", 1 },
  { "ecs.workspace.", 1 },
  { "ecs.layout.closeGroup", 3 },
  { "ecs.layout.lock", 3 },
  { "ecs.layout.reset", 3 },
  { "ecs.app.", 4 },
}

-- functions that share a line when they run on the four arrows with the same modifiers, and those of each workspace, from the first's key to the last's
local ARROW_FAMILIES = { { "ecs.layout.focus", "Focus to panel" }, { "ecs.layout.move", "Move panel to" } }
local ARROWS = { "Left", "Right", "Up", "Down" }
local WORKSPACE_FAMILIES = { { "ecs.workspace.switch", "Switch to workspace" }, { "ecs.layout.moveToWorkspace", "Move panel to workspace" } }

local prefixPopup

local function sectionOf(name)
  for _, start in ipairs(SECTION_STARTS) do
    if name:sub(1, #start[1]) == start[1] then
      return start[2]
    end
  end

  return name:sub(1, 4) == "ecs." and 2 or 5
end

-- a key's modifiers, as written, and its name: "Shift+Left" gives "Shift+" and "Left", and "Ctrl++" gives "Ctrl+" and "+"
local function splitKey(key)
  local last = key:sub(1, -2):match(".*()%+")
  return last and key:sub(1, last) or "", last and key:sub(last + 1) or key
end

-- folds a key into one line with its arrow family: "Shift+Arrows", with its text and whether none of its keys can run now; or nil
local function foldArrows(keys, index, listed)
  local modifiers = splitKey(keys[index].key)

  for _, family in ipairs(ARROW_FAMILIES) do
    local members = {}

    for i, arrow in ipairs(ARROWS) do
      for j, entry in ipairs(keys) do
        if not listed[j] and entry["function"] == family[1] .. arrow and entry.key:lower() == (modifiers .. arrow):lower() then
          members[i] = j
        end
      end
    end

    if #members == 4 and (members[1] == index or members[2] == index or members[3] == index or members[4] == index) then
      local dim = true

      for _, j in ipairs(members) do
        listed[j] = true
        dim = dim and keys[j].why ~= nil
      end

      return modifiers .. "Arrows", family[2], dim
    end
  end
end

-- folds a workspace family's keys into one line: "1...0", or "Shift+1...0", and whether none of them can run now
local function foldWorkspaces(keys, start, listed)
  local first, last
  local dim = true

  for i, entry in ipairs(keys) do
    local number = entry["function"]:sub(1, #start) == start and tonumber(entry["function"]:sub(#start + 1))

    if number then
      listed[i] = true
      dim = dim and entry.why ~= nil
      first = (not first or number < first.number) and { number = number, key = entry.key } or first
      last = (not last or number > last.number) and { number = number, key = entry.key } or last
    end
  end

  if first.number == last.number then
    return first.key, dim
  end

  local modifiers, name = splitKey(last.key)
  return first.key .. "..." .. (first.key:sub(1, #modifiers) == modifiers and name or last.key), dim
end

-- the list's lines: a heading for each section that has keys, then each key with what it does, dim when it cannot now, and Escape last
local function prefixLines(keys)
  local lines, listed = {}, {}

  for section, heading in ipairs(PREFIX_SECTIONS) do
    local start = #lines
    lines[#lines + 1] = { heading = heading }

    for i, entry in ipairs(keys) do
      local name = entry["function"]

      if not listed[i] and sectionOf(name) == section then
        local key, text, dim

        for _, family in ipairs(WORKSPACE_FAMILIES) do
          if not key and name:sub(1, #family[1]) == family[1] then
            key, dim = foldWorkspaces(keys, family[1], listed)
            text = family[2]
          end
        end

        if not key then
          key, text, dim = foldArrows(keys, i, listed)
        end

        if not key then
          key, text, dim = entry.key, entry.text, entry.why ~= nil
        end

        listed[i] = true
        lines[#lines + 1] = { key = key, text = text, dim = dim }
      end
    end

    if #lines == start + 1 then
      lines[#lines] = nil
    end
  end

  lines[#lines + 1] = { key = "Escape", text = "Cancel" }
  return lines
end

-- how long the notice of a key that ran nothing stays, in seconds
local NOTICE_SECONDS = 1.5

local noticeTimer

-- opens the popup of lines at the bottom right of the panel's OS window: a heading, a key with what it does, or a text in its colour
local function openPrefixPopup(panel, lines)
  local font = draw.font("ui")
  local size = ui.textSize(1)
  local margin, padding, gap = 12, 12, 16
  local keyWidth, textWidth, lineHeight = 0, 0, 0

  for _, line in ipairs(lines) do
    local width, height = draw.measure(font, line.heading or line.text, size, 1)
    lineHeight = math.max(lineHeight, height)
    textWidth = math.max(textWidth, width)

    if line.key then
      keyWidth = math.max(keyWidth, (draw.measure(font, line.key, size, 1)))
    end
  end

  -- the texts of keys stand after the widest key, and lines without a key at the left
  local textLeft = keyWidth > 0 and keyWidth + gap or 0

  -- a heading has room above it, apart from the first
  local step, above = lineHeight + 3, 6
  local tops, y = {}, padding

  for i, line in ipairs(lines) do
    y = y + ((line.heading and i > 1) and above or 0)
    tops[i] = y
    y = y + step
  end

  local boxWidth = 2 * padding + textLeft + textWidth
  local boxHeight = y + padding
  local radius = ecs.setting.get("ui.radius") or 3

  -- the popup's margin stays clear, so the list stands off the window's edges; it opens below its anchor, which is one popup above the
  -- window's bottom right corner, in the panel's surface pixels
  local place, scale = panel.place, ecs.setting.get("ecs.scale") or 1
  local popup
  popup = panel:openPopup({
    type = "tooltip",
    anchor = {
      x = math.max(-place.x, place.windowWidth - place.x - (boxWidth + 2 * margin) * scale),
      y = math.max(-place.y, place.windowHeight - place.y - (boxHeight + 2 * margin) * scale),
      height = 0,
    },
    width = boxWidth + 2 * margin,
    height = boxHeight + 2 * margin,
    draw = function(surface)
      draw.rounded(surface, margin, margin, boxWidth, boxHeight, radius + 1, "overlay")
      draw.roundedOutline(surface, margin, margin, boxWidth, boxHeight, radius + 1, 1, "frame")

      for i, line in ipairs(lines) do
        local top = margin + tops[i]

        if line.heading then
          draw.text(surface, font, line.heading, margin + padding, top, size, "textDim")
        elseif line.key then
          draw.text(surface, font, line.key, margin + padding, top, size, line.dim and "textDim" or "accent")
          draw.text(surface, font, line.text, margin + padding + textLeft, top, size, line.dim and "textDim" or "text")
        else
          draw.text(surface, font, line.text, margin + padding, top, size, line.color or "text")
        end
      end
    end,
    closed = function()
      prefixPopup = prefixPopup ~= popup and prefixPopup or nil
    end,
  })
  prefixPopup = popup
end

-- the list while the core waits; when the key that came ran nothing, a notice in the theme's error colour for a moment, with the prefix, the key
-- and why: "Alt+W, X: the group is locked"
local function showPrefixKeys(value)
  if noticeTimer then
    noticeTimer:stop()
    noticeTimer = nil
  end

  if prefixPopup then
    prefixPopup:close()
    prefixPopup = nil
  end

  local panel = value.panel and ecs.layout.findPanel(value.panel)

  if panel and value.waiting then
    openPrefixPopup(panel, prefixLines(value.keys or {}))
  elseif panel and value.key then
    -- why is a sentence, as a menu's tooltip shows it; here it goes on after the key
    local why = value.why:gsub("^%u", string.lower):gsub("%.$", "")
    openPrefixPopup(panel, { { text = ("%s, %s: %s"):format(prefixLabel(), value.key, why), color = "error" } })

    noticeTimer = ecs.timer.start(NOTICE_SECONDS, false, function()
      noticeTimer = nil

      if prefixPopup then
        prefixPopup:close()
        prefixPopup = nil
      end
    end)
  end
end

ecs.event.subscribe("ecs.prefix", function(_, value)
  showPrefixKeys(value)
end)
