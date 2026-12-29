-- The viewer: it shows a file as what it is, through views that plugins register by name, which a file's kind of fs's names (DESIGN 10, 30).
-- It registers the standard views itself: an image with image, through ui, a sound with audio and mixer, and a text with syntax. It knows
-- nothing of the tool that uses it.

local ecs = require("ecs")
local ui = require("ui")
local fs = require("fs")
local audio = require("audio")
local image = require("image")
local mixer = require("mixer")
local syntax = require("syntax")

local STYLES = ui.styles()
local STATE_VERSION = 1
-- A text of more lines shows its start only.
local LINES = 2000
-- the height that a header is taken to have before it was shown
local HEADER_HEIGHT = 26

local panels = {} ---@type table<ecs.Panel, table>
-- the views by name, each with the plugin that registered it and its functions (DESIGN 30)
local views = {} ---@type table<string, table>

-- the view of a file: its kind's view; a file of no kind is tried as text
local function viewOf(path)
  local kind = fs.kindOf(path)
  if kind then
    return kind.view
  end
  return "text"
end

-- A text's lines as spans, in syntax's colours when syntax knows its language; nothing for a file that is not text.
local function textLines(path)
  local text = fs.readPart(path, 0, 1024 * 1024)
  if not text then
    return nil
  end
  if text:find("\0", 1, true) then
    return nil
  end
  text = text:gsub("\r", "")
  local language = syntax.languageOf(path)
  local lines = language and syntax.spans(language, text)
  if not lines then
    lines = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
      lines[#lines + 1] = line ~= "" and { { text = line } } or {}
    end
  end
  for i = #lines, LINES + 1, -1 do
    lines[i] = nil
  end
  return lines
end

-- each panel's state is an object of Viewer, whose functions are methods
local Viewer = {}
Viewer.__index = Viewer

-- lets the data of the file shown go, as another file shows, the panel closes or its view changes
function Viewer:unload()
  local view = self.view
  if view and view.unload then
    view.unload(self.data)
  end
  self.view, self.data = nil, nil
end

function Viewer:load(path)
  self:unload()
  self.path, self.viewName, self.error, self.size = path, nil, nil, nil
  self.panel.title = path and path:match("[^/\\]*$") or "Viewer"
  self.panel:redraw()
  if not path then
    return
  end
  local info = fs.info(path)
  if not info or info.type ~= "file" then
    self.error = "No such file."
    return
  end
  self.size = info.size
  self.viewName = viewOf(path)
  local view = self.viewName and views[self.viewName]
  if view then
    -- false is a file that the view does not show, which shows its size; nil and why, one that it cannot read
    local data, err = view.load(path, self.panel)
    if err then
      self.error = err
    elseif data ~= false then
      self.view, self.data = view, data
    end
  end
end

-- a size as a user reads it, such as 812 bytes or 1.4 MB, a KB being 1024 bytes
local function sizeText(bytes)
  if bytes < 1024 then
    return ("%d %s"):format(bytes, bytes == 1 and "byte" or "bytes")
  end
  local unit = 0
  while bytes >= 1024 and unit < 4 do
    bytes, unit = bytes / 1024, unit + 1
  end
  return ("%.1f %s"):format(bytes, ({ "KB", "MB", "GB", "TB" })[unit])
end

function Viewer:show(surface)
  -- a view fits what it shows below the header by the header's height at the last show, a line's before the first (fit)
  local header = ui.rect(self.panel, "header")
  self.headerHeight = header and header.height or HEADER_HEIGHT
  if not self.path then
    return ui.column({ padding = 8, gap = 6 }, { ui.text("No file open.", { style = STYLES.note }) })
  end
  local view = self.view
  local shown
  if self.error then
    shown = ui.text(self.error, { color = "error", wrap = true })
  elseif view then
    -- a view in C gives a description of its elements, which ui builds; one in Lua gives the elements
    shown = ui.build(self.panel, view.view(self.data, self.panel, surface))
  else
    shown = ui.text("No preview available for this file type.", { style = STYLES.note, wrap = true })
  end
  -- a file that is not there has no size; the caption comes after the view, which may have changed what it shows, as a click does
  local size = self.size
  local text = size and ("%s, %s"):format(self.path, sizeText(size)) or self.path
  local caption = view and view.caption and view.caption(self.data, surface)
  if caption and caption ~= "" then
    text = text .. ", " .. caption
  end
  return ui.column({ padding = 8, gap = 6 }, {
    ui.text(text, { id = "header", style = STYLES.note, wrap = true, tooltip = size and size >= 1024 and ("%d bytes"):format(size) or nil }), shown })
end

-- a header taller than the view took it to be, as a long path's that wraps, shows again, so the view fits below it; a shorter one does not, as
-- a caption that changes with the size could make it wrap and not wrap in turn
function Viewer:afterShow()
  local header = ui.rect(self.panel, "header")
  if header and header.height > self.headerHeight then
    self.panel:redraw()
  end
end

function Viewer.create(panel, saved, version)
  local state = setmetatable({ panel = panel }, Viewer)
  panels[panel] = state
  if version == STATE_VERSION and type(saved) == "table" and saved.path then
    state:load(saved.path)
  end
  return state
end

function Viewer:saveState()
  return { path = self.path }
end

function Viewer:destroy()
  self:unload()
  panels[self.panel] = nil
end

-- the panels whose file's view changed read it again: its kind names another, or its view came, went or was replaced, as plugins register them
-- and stop; the others keep what they show, such as a sound that plays
local function refresh()
  for _, state in pairs(panels) do
    if state.path then
      local name = viewOf(state.path)
      if name ~= state.viewName or (state.view or false) ~= (name and views[name] or false) then
        state:load(state.path)
      end
    end
  end
end

local function registerView(plugin, name, load, view, unload, caption)
  ecs.check(name ~= "", "A view has a name.")
  ecs.check(load ~= nil and view ~= nil, "A view has load and view.")
  local old = views[name]
  ecs.check(not old or old.plugin == plugin, ("The view '%s' is %s's, not %s's."):format(name, old and old.plugin or "", plugin))
  views[name] = { plugin = plugin, load = load, view = view, unload = unload, caption = caption }
  refresh()
end

-- a view goes when the plugin that registered it stops, and kinds of files come and go with their plugins (DESIGN 10)
ecs.event.subscribe("ecs.pluginsChanged", function()
  local running = {}
  for _, plugin in ipairs(ecs.plugins.list()) do
    running[plugin.name] = plugin.enabled and not plugin.failed
  end
  for name, view in pairs(views) do
    if not running[view.plugin] then
      views[name] = nil
    end
  end
  refresh()
end)

-- The standard views (DESIGN 30). An image fills the panel below its header: a big one whole, and a small one by a whole number of times,
-- at most 16. The header's height is the last show's, as a long path wraps (Viewer:show).
local function fit(data, surface, panel)
  local w, h = data.width, data.height
  local state = panels[panel]
  local roomW = surface.width / surface.scale - 16
  local roomH = surface.height / surface.scale - 16 - 6 - (state and state.headerHeight or HEADER_HEIGHT)
  if w > 0 and h > 0 and roomW > 0 and roomH > 0 then
    local scale = math.min(roomW / w, roomH / h)
    return scale >= 1 and math.min(16, math.floor(scale)) or scale
  end
end

-- An image's picture is read in the background, as large as it shows, so a photo does not hold the tool up, and is as clear as its size allows;
-- the last one shows, stretched, until then. A file of few pixels is read at once too, so its picture comes with its header.
local FEW_PIXELS = 512 * 512

registerView("viewer", "image", function(path)
  local width, height, why = image.size(path)
  if why then
    return nil, why
  end
  local data = { path = path, width = width, height = height, longest = math.max(width, height), svg = path:lower():find("%.svg$") ~= nil }
  if width * height <= FEW_PIXELS then
    data.picture, why = image.load(path, 1)
    if not data.picture then
      return nil, why
    end
    data.side = data.longest
  end
  return data
end, function(data, panel, surface)
  -- the caption, which the header shows after the view is made, says the scale that the view took
  local scale = fit(data, surface, panel)
  data.shown = scale
  if data.error then
    return ui.text(data.error, { color = "error", wrap = true })
  end
  -- the longest side of what shows, in whole pixels, so the picture's fall on them; ui stretches a small file's, and an SVG file is drawn so large
  local across = math.max(1, math.floor(data.longest * (scale or 1) * surface.scale + 0.001))
  local side = data.svg and across or math.min(across, data.longest)
  if data.side ~= side and not data.reading then
    data.side = side
    data.reading = image.loadThumbnail(data.path, side, function(picture, why)
      data.reading = nil
      if picture then
        -- a photo takes much memory, which Lua's collector knows nothing of, so it does not wait for it
        if data.picture then
          data.picture:free()
        end
        data.picture = picture
      else
        data.error = why
      end
      panel:redraw()
    end)
  end
  if not data.picture then
    return ui.column({}, {})
  end
  local length = across / surface.scale
  return ui.image(data.picture, data.width >= data.height and { width = length } or { height = length })
end, function(data)
  if data.reading then
    data.reading:stop()
  end
  if data.picture then
    data.picture:free()
  end
end, function(data, surface)
  local scale = data.shown or fit(data, surface)
  return scale and ("%d × %d, shown at %d%%"):format(data.width, data.height, math.floor(scale * 100 + 0.5)) or ""
end)

registerView("viewer", "sound", function(path)
  local sound, err = audio.load(path)
  if not sound then
    return nil, tostring(err)
  end
  return { sound = sound }
end, function(data)
  return ui.row({ gap = 8, align = "center" }, {
    ui.button("Play", { id = "play", onClick = function()
      if data.voice then
        mixer.stop(data.voice)
      end
      data.voice = data.sound:play(1, false)
    end }),
    ui.button("Stop", { id = "stop", onClick = function()
      if data.voice then
        mixer.stop(data.voice)
        data.voice = nil
      end
    end }),
    ui.text(("%.2f seconds"):format(data.sound:length()), {}),
  })
end, function(data)
  if data.voice then
    mixer.stop(data.voice)
  end
end)

registerView("viewer", "text", function(path)
  return textLines(path) or false
end, function(lines)
  -- each line starts with its number, dim and right-aligned in a column; the rows a long line wraps into show a dim mark in that column
  -- instead, so they read as its rest, as in code editors
  local items = {}
  local number = "%" .. #tostring(#lines) .. "d "
  for i, spans in ipairs(lines) do
    items[i] = ui.text(#spans > 0 and spans or " ", { font = "mono", wrap = true, wrapMark = "↪ ", gutter = number:format(i) })
  end
  return ui.scroll({ id = "text" }, items)
end)

ecs.panel.registerType(ui.panelType({
  name = "file",
  title = "Viewer",
  category = "Project",
  stateVersion = STATE_VERSION,
  create = Viewer.create,
  view = Viewer.show,
  afterShow = Viewer.afterShow,
  saveState = Viewer.saveState,
  destroy = Viewer.destroy,
}))

ecs.service.register({
  open = { sig = "void(string path)", doc = "Show a file in a viewer: the one that shows it, the first one open, or a new one\n@param path The file's path", fn = function(path)
    local free
    for panel, state in pairs(panels) do
      if state.path == path then
        state:load(path)
        ecs.layout.focus(panel)
        return
      end
      free = free or state
    end
    if free then
      free:load(path)
      ecs.layout.focus(free.panel)
    else
      ecs.layout.open("viewer.file", { path = path })
    end
  end },
  show = { sig = "void(string path)", doc = "Show a file in the viewer that shows it, or the first one open, as a preview; with no viewer open, do nothing\n@param path The file's path", fn = function(path)
    local free
    for _, state in pairs(panels) do
      if state.path == path then
        return
      end
      free = free or state
    end
    if free then
      free:load(path)
    end
  end },
  reload = { sig = "void(string path)", doc = "Read a file again in the viewers that show it, or for a folder, each file of it that a viewer shows\n"
    .. "@param path The path of the file, or of the folder, such as one that is gone", fn = function(path)
    local inside = path:gsub("/*$", "/", 1)
    for _, state in pairs(panels) do
      local shown = state.path
      if shown and (shown == path or shown:sub(1, #inside) == inside) then
        state:load(shown)
      end
    end
  end },
  registerView = {
    sig = "void(string plugin, string name, keep fn<void(string path, handle<ecs.panel> panel, out value data, out string error)> load, "
        .. "keep fn<void(value data, handle<ecs.panel> panel, handle<ecs.surface> surface, out value elements)> view, keep fn<void(value data)> unload, "
        .. "keep fn<string(value data, handle<ecs.surface> surface)> caption)",
    doc = "Register a view, which shows the files of the kinds of fs's whose view names it; the plugin that registered it registers it again to replace it, "
        .. "and it goes when that plugin stops\n"
        .. "@param plugin The plugin that registers it, which owns its name\n"
        .. "@param name Its name, which a kind's view gives, such as image\n"
        .. "@param load Reads a file for a panel, and gives the data that the other functions get: false for a file that the view does not show, which shows its size, or nil and why it cannot read it\n"
        .. "@param view Gives the elements that show a file's data below the panel's header: from Lua, a ui element; from C, a description, as UI_DESCRIBE of ui.h gives it\n"
        .. "@param unload Lets a file's data go, when its panel shows another file or closes, or its view is replaced; nil for none\n"
        .. "@param caption Gives a text that the panel's header shows after the file's path and size, such as an image's size; nil for none",
    fn = registerView,
  },
  views = {
    sig = "value<viewer.ViewInfo[]>()",
    doc = "List the views that are registered, by name\n@return Each view's name and the plugin that registered it",
    fn = function()
      local list = {}
      for name, view in pairs(views) do
        list[#list + 1] = { name = name, plugin = view.plugin }
      end
      table.sort(list, function(a, b)
        return a.name < b.name
      end)
      return list
    end,
  },
})
