-- The viewer: it shows a file as what it is, through views that plugins register by name, which a file's kind of fs's names (DESIGN 10, 30).
-- It registers the standard views itself: an image with image, through ui, a sound with audio and mixer, and a text with syntax. It knows
-- nothing of the tool that uses it.

local ecs = require("ecs")
local ui = require("ui")
local fs = require("fs")
local ffi = require("ffi")
local gpu = require("gpu")
local draw = require("draw")
local audio = require("audio")
local image = require("image")
local mixer = require("mixer")
local syntax = require("syntax")

local STYLES = ui.styles()
local STATE_VERSION = 1
-- A text of more lines shows its start only.
local LINES = 2000
-- the id of the image view's canvas, whose view a panel keeps
local PICTURE = "picture"
-- the id of the sound view's strip of time, and the units from one bar of its wave to the next
local WAVE, WAVE_STEP = "wave", 3
-- the most pixels across that an SVG file is drawn with, however large it shows
local MOST_PIXELS = 4096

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

-- plays a sound of the view from a time, or moves the voice that plays it there; while it plays, the panel shows where
local function playFrom(data, panel, seconds)
  if data.voice and mixer.playing(data.voice) then
    mixer.seek(data.voice, seconds)
  else
    data.voice, data.why = data.sound:play(1, false)
    mixer.seek(data.voice, seconds)
  end
  data.timer = data.timer or ecs.timer.start(1 / 30, true, function()
    if not mixer.playing(data.voice) then
      data.timer:stop()
      data.timer, data.voice = nil, nil
    end
    panel:redraw()
  end)
  panel:redraw()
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
  if self.path and path ~= self.path then
    -- another picture or sound shows whole, and the same one, read again, stays as the user moved and zoomed it
    ui.fit(self.panel, PICTURE)
    ui.fit(self.panel, WAVE)
  end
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
  self.scale = surface.scale
  -- a header that took another line keeps its room while the file and the panel's width stay: its caption says how large an image shows, which the room
  -- below it decides, so it could wrap and not wrap in turn
  if self.headerOf ~= self.path or self.headerWidth ~= surface.width then
    self.headerOf, self.headerWidth, self.headerHeight = self.path, surface.width, 0
  end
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
    ui.row({}, {
      ui.space({ width = 0, height = self.headerHeight, grow = 0 }),
      ui.text(text, { id = "header", grow = 1, style = STYLES.note, wrap = true, tooltip = size and size >= 1024 and ("%d bytes"):format(size) or nil }),
    }),
    shown,
  })
end

function Viewer:afterShow()
  local header = ui.rect(self.panel, "header")
  self.headerHeight = math.max(self.headerHeight or 0, header and header.height or 0)
end

-- F shows a picture or a sound whole again, as on a canvas of a tool's own, and a press on a sound's wave plays from there, as on its ruler
function Viewer:event(event)
  local room = event.type == "pointerDown" and event.button == 1 and self.data and ui.room(self.panel, WAVE)
  if room then
    local x, y = event.x / self.scale, event.y / self.scale
    if x >= room.x and x < room.x + room.width and y >= room.y and y < room.y + room.height then
      playFrom(self.data, self.panel, math.max(0, math.min(room.left + (x - room.x) / room.zoom, self.data.length)))
    end
  elseif event.type == "keyDown" and event.key == "F" and not (event.ctrl or event.alt or event.shift) then
    ui.fit(self.panel, PICTURE)
    ui.fit(self.panel, WAVE)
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

-- what a test reads, which no session keeps (OpenECS DESIGN 4.1): where a sound's buttons and its wave are, in the panel
function Viewer:testState()
  return { rects = { play = ui.rect(self.panel, "play"), stop = ui.rect(self.panel, "stop"), wave = ui.room(self.panel, WAVE) } }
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

-- registers a view, or takes one out, without load and view; one that is there is not replaced, so two plugins that take the same name hear of it
local function registerView(name, load, view, unload, caption)
  ecs.check(name ~= "", "A view has a name.")
  ecs.check((load ~= nil) == (view ~= nil), "A view has load and view, or neither, which takes it out.")
  local old = views[name]
  ecs.check(not load or not old or ecs.service.isGone(old.load), ("There is a view '%s' already: its plugin takes it out before it registers another."):format(name))
  views[name] = load and { load = load, view = view, unload = unload, caption = caption } or nil
  refresh()
end

-- a view goes when the plugin that registered it stops, and kinds of files come and go with their plugins (DESIGN 10)
ecs.event.subscribe("ecs.pluginsChanged", function()
  for name, view in pairs(views) do
    if ecs.service.isGone(view.load) then
      views[name] = nil
    end
  end
  refresh()
end)

-- The standard views (DESIGN 30). An image shows on a canvas, whole at first, which the user moves and zooms. Its picture is read in the background, as
-- large as it shows, so a photo does not hold the tool up, and is as clear as its size allows; the last one shows, stretched, until then. A file of few
-- pixels is read at once too, so its picture comes with its header. An animated GIF or an Aseprite file plays, once its frames are read in the
-- background.
local FEW_PIXELS = 512 * 512

-- reads an image's picture of a number of pixels across in the background, unless it has it: no more than a file's own, which ui stretches
local function readPicture(data, panel, across)
  local side = math.min(across, data.svg and MOST_PIXELS or data.longest)
  if data.side == side or data.reading or data.error then
    return
  end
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

-- plays a file's frames, from the one that shows; the panel's own draws go on, so one that nobody sees stands still
local function playFrames(data, panel)
  if data.frames and data.playing and not data.timer then
    -- a GIF may give a frame no time, and browsers show such a one for a tenth of a second
    local seconds = data.frames[data.at].seconds
    data.timer = ecs.timer.start(seconds > 0.01 and seconds or 0.1, false, function()
      data.timer = nil
      data.at = data.at % #data.frames + 1
      panel:redraw()
    end)
  end
end

-- asks for the frames of a file that may have several
local function readFrames(data, panel)
  data.asked = true
  image.loadAnimation(data.path, function(frames)
    -- without them, as of one whose frames are too large together, the first one shows
    for _, frame in ipairs(frames and (data.gone or #frames < 2) and frames or {}) do
      frame.image:free()
    end
    if frames and not data.gone and #frames > 1 then
      data.frames, data.at, data.playing, data.length = frames, 1, true, 0
      for _, frame in ipairs(frames) do
        data.length = data.length + frame.seconds
      end
      panel:redraw()
    end
  end)
end

-- the row over an animation: a button that holds it, and which of its frames shows
local function framesRow(data, panel)
  return ui.row({ gap = 8, align = "center" }, {
    ui.button(data.playing and "Pause" or "Play", { id = "play", onClick = function()
      data.playing = not data.playing
      if data.timer then
        data.timer:stop()
        data.timer = nil
      end
      panel:redraw()
    end }),
    ui.text(("Frame %d of %d, %.2f seconds"):format(data.at, #data.frames, data.length), {}),
  })
end

registerView("image", function(path)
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
end, function(data, panel)
  if data.error then
    return ui.text(data.error, { color = "error", wrap = true })
  end
  if not data.asked then
    readFrames(data, panel)
  end
  playFrames(data, panel)
  local shown = data.frames and data.frames[data.at].image or data.picture
  local canvas = ui.canvas(shown, { id = PICTURE, grow = 1, contentWidth = data.width, contentHeight = data.height, onDraw = function(surface, room)
    -- from twice its size on, an image's pixels are seen one by one, so they stay sharp
    local filter = not data.svg and room.zoom * surface.scale >= 2 and "nearest" or "linear"
    if shown and shown:filter() ~= filter then
      shown:setFilter(filter)
      for _, frame in ipairs(data.frames or {}) do
        frame.image:setFilter(filter)
      end
      panel:redraw()
    end
    if data.zoom ~= room.zoom then
      -- the caption, which the header shows above the canvas, says it
      data.zoom = room.zoom
      panel:redraw()
    end
    if not data.frames then
      readPicture(data, panel, math.max(1, math.floor(data.longest * room.zoom * surface.scale + 0.001)))
    end
  end })
  return data.frames and ui.column({ grow = 1, gap = 6 }, { framesRow(data, panel), canvas }) or canvas
end, function(data)
  data.gone = true
  if data.timer then
    data.timer:stop()
  end
  for _, frame in ipairs(data.frames or {}) do
    frame.image:free()
  end
  if data.reading then
    data.reading:stop()
  end
  if data.picture then
    data.picture:free()
  end
end, function(data)
  local size = ("%d × %d"):format(data.width, data.height)
  return data.zoom and ("%s, shown at %d%%"):format(size, math.floor(data.zoom * 100 + 0.5)) or size
end)

local function stopPlaying(data)
  if data.timer then
    data.timer:stop()
  end
  if data.voice then
    mixer.stop(data.voice)
  end
  data.timer, data.voice = nil, nil
end

-- draws a sound's wave in its strip of time: a bar for each few units, as high as the loudest sample there, each at its own time, so the bars stay on
-- the sound as the view moves. The peaks are kept while the view stays, as it does while the sound plays
local function drawWave(data, surface, room)
  local painter = surface.type == "gpu" and gpu or draw
  local every = WAVE_STEP / room.zoom
  local first, last = math.max(0, math.floor(room.left / every)), math.ceil(math.min(data.length, room.left + room.width / room.zoom) / every)
  if data.every ~= every or data.first ~= first or data.last ~= last then
    data.every, data.first, data.last = every, first, last
    data.peaks = last > first and mixer.peaks(data.sound, first * every, last * every, last - first) or ""
  end
  local peaks = ffi.cast("const float *", data.peaks)
  for i = first, last - 1 do
    local height = math.max(1, math.min(peaks[i - first], 1) * (room.height - 8))
    painter.fill(surface, room.x + (i * every - room.left) * room.zoom, room.y + (room.height - height) / 2, WAVE_STEP - 1, height, "accent")
  end
end

-- A sound shows its wave on a strip of time, with Play and Stop over it; a click on the wave or its ruler plays from there.
registerView("sound", function(path)
  local sound, err = audio.load(path)
  if not sound then
    return nil, tostring(err)
  end
  return { sound = sound, length = sound:length() }
end, function(data, panel)
  local playing = data.voice ~= nil
  return ui.column({ grow = 1, gap = 6 }, {
    ui.row({ gap = 8, align = "center" }, {
      ui.button("Play", { id = "play", onClick = function()
        playFrom(data, panel, 0)
      end }),
      ui.button("Stop", { id = "stop", disabled = not playing, onClick = function()
        stopPlaying(data)
        panel:redraw()
      end }),
      ui.text(("%.2f seconds"):format(data.length), {}),
      data.why and ui.text(data.why, { color = "error", wrap = true, grow = 1 }) or false,
    }),
    ui.timeline(nil, { id = WAVE, grow = 1, length = data.length, at = playing and mixer.position(data.voice) or nil, onSeek = function(at)
      playFrom(data, panel, at)
    end, onDraw = function(surface, room)
      drawWave(data, surface, room)
    end }),
  })
end, stopPlaying)

registerView("text", function(path)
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
  event = Viewer.event,
  saveState = Viewer.saveState,
  testState = Viewer.testState,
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
    if path == "" then
      return
    end
    for _, state in pairs(panels) do
      local shown = state.path
      if shown and (shown == path or fs.isInside(shown, path)) then
        state:load(shown)
      end
    end
  end },
  registerView = {
    sig = "void(string name, keep fn<void(string path, handle<ecs.panel> panel, out value data, out string error)> load, "
        .. "keep fn<void(value data, handle<ecs.panel> panel, handle<ecs.surface> surface, out value elements)> view, keep fn<void(value data)> unload, "
        .. "keep fn<string(value data, handle<ecs.surface> surface)> caption)",
    doc = "Register a view, which shows the files of the kinds of fs's whose view names it, until the plugin that registered it stops\n"
        .. "@param name Its name, which a kind's view gives, such as image, and no other view has\n"
        .. "@param load Reads a file for a panel, and gives the data that the other functions get: false for a file that the view does not show, which shows its size, or nil and why it cannot read it; nil, with view, takes the view out\n"
        .. "@param view Gives the elements that show a file's data below the panel's header: from Lua, a ui element; from C, a description, as UI_DESCRIBE of ui.h gives it\n"
        .. "@param unload Lets a file's data go, when its panel shows another file or closes, or its view is replaced; nil for none\n"
        .. "@param caption Gives a text that the panel's header shows after the file's path and size, such as an image's size; nil for none",
    fn = registerView,
  },
  views = {
    sig = "value<string[]>()",
    doc = "List the views that are registered\n@return Their names, sorted",
    fn = function()
      local list = {}
      for name in pairs(views) do
        list[#list + 1] = name
      end
      table.sort(list)
      return list
    end,
  },
})
