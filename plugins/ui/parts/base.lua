-- ui's settings and sizes, styles, each panel's state, fonts, and measuring texts (DESIGN 5).

local shared = require("parts.shared")
local vars = shared.vars

-- The ui standard plugin: user-interface elements with layout (DESIGN 5).
-- A panel describes its elements in draw, each time, and ui lays them out, draws them with the draw plugin into pixels or with the gpu plugin
-- on the GPU, as the panel's surface is, and calls their callbacks on events.
-- Its elements are generic, so that plugins build their own views from them.

local ecs = require("ecs")
local ffi = require("ffi")
local newTable = require("table.new")
local clearTable = require("table.clear")
-- the draw plugin's functions; draw records calls while a show records them, and draws the others through drawn (DESIGN 5)
local drawn = require("draw")
local draw = setmetatable({}, { __index = drawn })
local image = require("image")

-- a triangle's points, as draw takes them; one array is filled for each triangle, as draw copies the points or draws them at once
local triangle

do
  local points = ffi.new("float[6]")

  function triangle(surface, x1, y1, x2, y2, x3, y3, color)
    points[0], points[1], points[2], points[3], points[4], points[5] = x1, y1, x2, y2, x3, y3
    draw.triangles(surface, points, "", color)
  end
end

-- sizes in layout units, which the user can change as settings of the plugin: each with its default, and its least and greatest value, at which a
-- panel can still be used
local SIZES = {
  { "paddingX",       8,   0,  40,   "Horizontal padding inside buttons, fields, and lists" },
  { "paddingY",       3,   0,  40,   "Vertical padding inside buttons, fields, and lists" },
  { "checkSize",      14,  6,  60,   "Size of checkboxes and slider knobs" },
  { "fieldWidth",     120, 20, 1000, "Default width of text fields and sliders" },
  { "numberWidth",    64,  20, 1000, "Default width of number fields" },
  { "scrollbarWidth", 8,   4,  40,   "Width of scrollbars" },
  { "radius",         3,   0,  30,   "Corner radius for widgets and popups (0 for square)" },
  { "thumbMin",       24,  8,  200,  "Minimum length of scrollbar thumbs" },
  { "wheelStep",      48,  1,  1000, "Scroll distance per mouse wheel step" },
}

local size = {}

-- how far, in layout units, a press on a number moves before it drags the number, so a click that shakes is still a click
local NUMBER_DRAG_START = 3

-- a graph's height, in layout units, when it gives none
local GRAPH_HEIGHT = 80

local function readSizes()
  for _, entry in ipairs(SIZES) do
    size[entry[1]] = ecs.setting.get("ui." .. entry[1]) or entry[2]
  end
end

for _, entry in ipairs(SIZES) do
  ecs.setting.declare({ name = entry[1], type = "number", default = entry[2], min = entry[3], max = entry[4], description = entry[5] })
end

-- whether the panels of ui.panelType draw on the GPU, where gpu can draw; a panel type takes it when it is registered, as its surface cannot
-- change after
ecs.setting.declare({
  name = "gpu",
  type = "bool",
  default = true,
  description = "Render UI panels on the GPU when available (takes effect on restart)",
})

readSizes()

-- every prop an element may have, in one place (DESIGN 5): "look" for a prop of its look, which a style gives too; "lua" for one that only
-- Lua's elements take, which a description of a plugin in C never holds, as C gets what they give with its macros; true for the others. A
-- prop that is not here is a mistake, such as onchange for onChange
local PROPS = {}

for kind, names in pairs({
  look = "width height grow stretch padding gap align background hoverBackground border color size textScale font",
  lua = "open up x y wires arrows onSeek onChange onSubmit onSelect onToggle onMark onRename onLink onMove",
  all = "id style tooltip tooltips keys selectable title selected colors lines sort ascending vertical wrap label look min max step level reset digits optional smooth columns columnWidth rows valid "
    .. "alpha secret disabled placeholder dialog pattern location results folders count first wrapMark maxLines selectTo renaming gutter slot icon fold fill fills unit note cursor "
    .. "maxHeight horizontal marquee anchor side shape grid minZoom maxZoom fitZoom length at contentWidth contentHeight fit asks scope mixed onClick onOpen onCancel onSort onHover onConnect onMenu onDrop onDragOver onDrag onDraw dropBeside",
}) do
  for name in names:gmatch("%S+") do
    PROPS[name] = kind == "all" or kind
  end
end

-- ui's own styles, which its views and the first-party views use so they look alike; ui.styles gives copies of them
local styles = {
  view = { padding = 8, gap = 8, background = "panel" },
  item = { padding = 8, gap = 12 },
  title = { textScale = 1.4 },
  heading = { color = "accent" },
  note = { textScale = 0.9, color = "textDim" },
  bar = { padding = 4, gap = 4, background = "tabRow", stretch = true },
  section = { padding = 8, gap = 6, background = "card", stretch = true },
}

-- how long, in seconds, the pointer rests on an element before its tooltip shows; it stays until the pointer leaves the element, or a
-- press or a key hides it
local TOOLTIP_DELAY = 0.5

-- the elements that take the pointer
local INTERACTIVE = { button = true, toggle = true, selector = true, dropdown = true, slider = true, field = true, key = true, color = true, pin = true, curve = true, gradient = true }

-- the elements that take typing while they have the keys
local TAKES_TYPING = { field = true, key = true }

-- every panel's state, by its panel handle: the last layout, the element under the pointer, the pressed element, the edited field and the scroll offsets
local panels = {}

local function panelState(panel)
  local state = panels[panel]

  if not state then
    state = { scroll = {}, across = {}, scale = 1, taken = {}, lists = {}, revealed = {}, folds = {}, sections = {}, generation = 0 }
    panels[panel] = state
  end

  return state
end

-- whether the panel or popup of a state is still open: ui forgets each one that closes, but for a panel whose plugin does not call ui.forget
local function isOpen(panel, state)
  return panels[panel] == state and (state.id == nil or ecs.layout.findPanel(state.id) ~= nil)
end

-- what ui keeps until a setting changes: the font size, the fonts by name, what texts measure, and the lines of wrapped texts; draw keeps
-- the fonts themselves
vars.textSizeSetting = nil
vars.fonts = {}
vars.measured, vars.measuredCount = {}, 0
vars.wrapped, vars.wrappedCount = {}, 0
local MEASURED_MOST = 8192
vars.settingsChanged = true

local function fontSize()
  vars.textSizeSetting = vars.textSizeSetting or ecs.setting.get("ecs.fontSize") or 14
  return vars.textSizeSetting
end

-- how large a text is that is textScale times as large as the interface's, in layout units: a whole number, as letters are sharpest there, but
-- for a textScale of 1 the interface's size, as the user gave it
local function scaledSize(textScale)
  return textScale == 1 and fontSize() or math.max(math.floor(fontSize() * textScale + 0.5), 1)
end

-- the size of an element's text: its own, or by its textScale, so a note and a title keep their size beside the text when the user changes
-- ecs.fontSize (DESIGN 5)
local function fontSizeOf(node)
  return node.size or scaledSize(node.textScale or 1)
end

local function fontOf(node)
  local name = node.font or "ui"
  local font = vars.fonts[name]

  if font == nil then
    -- draw says why a font cannot be opened, and the interface's font takes its place until a setting changes
    font = draw.font(name) or draw.font("ui")
    vars.fonts[name] = font
  end

  return font
end

-- the scale of the surface that the panel being shown or handled draws into: text is measured at the size it is drawn at
vars.surfaceScale = 1

-- what ui keeps of the texts measured at a font and a size, at the scale: each one's width and line height, by the text
local function keptAt(font, textSize)
  local bySize = vars.measured[font]

  if bySize == nil then
    bySize = {}
    vars.measured[font] = bySize
  end

  local key = textSize * 1024 + vars.surfaceScale
  local byText = bySize[key]

  if byText == nil then
    byText = {}
    bySize[key] = byText
  end

  return byText
end

-- a text's width and line height at a font, size and scale, kept, since each show measures the same texts again
local function measureKept(font, text, textSize)
  local byText = keptAt(font, textSize)
  local kept = byText[text]

  if kept == nil then
    -- texts that change all the time, such as a clock's, would fill the memory
    if vars.measuredCount >= MEASURED_MOST then
      vars.measured, vars.measuredCount = {}, 0
      return measureKept(font, text, textSize)
    end

    kept = { draw.measure(font, text, textSize, vars.surfaceScale) }
    byText[text] = kept
    vars.measuredCount += 1
  end

  return kept[1], kept[2]
end

-- the width of a text alone; measureKept gives the line height too, which a call such as math.max(...) would take as well
local function measureText(font, text, textSize)
  local width = measureKept(font, text, textSize)
  return width
end

-- the width of the widest of a list of characters, such as a number's digits; it is kept beside the texts' widths, by the list itself
local function widestOf(font, characters, textSize)
  local byText = keptAt(font, textSize)
  local widest = byText[characters]

  if widest == nil then
    widest = 0

    for _, character in ipairs(characters) do
      widest = math.max(widest, measureText(font, character, textSize))
    end

    -- the texts kept may have been cleared to measure these
    keptAt(font, textSize)[characters] = widest
  end

  return widest
end

-- whether a text matches a search: each word of the query, whatever its case, is somewhere in it; an empty query matches every text.
-- A view that searches several texts of an item joins them with new lines, so that no word matches across two of them
local function matchesQuery(query, text)
  text = tostring(text or ""):lower()

  for word in tostring(query or ""):lower():gmatch("%S+") do
    if not text:find(word, 1, true) then
      return false
    end
  end

  return true
end

shared.ecs, shared.ffi, shared.newTable, shared.clearTable, shared.drawn, shared.draw = ecs, ffi, newTable, clearTable, drawn, draw
shared.image, shared.triangle, shared.size, shared.NUMBER_DRAG_START = image, triangle, size, NUMBER_DRAG_START
shared.GRAPH_HEIGHT, shared.readSizes, shared.PROPS, shared.styles = GRAPH_HEIGHT, readSizes, PROPS, styles
shared.TOOLTIP_DELAY, shared.INTERACTIVE, shared.TAKES_TYPING, shared.panels = TOOLTIP_DELAY, INTERACTIVE, TAKES_TYPING, panels
shared.panelState, shared.isOpen, shared.MEASURED_MOST = panelState, isOpen, MEASURED_MOST
shared.fontSize, shared.scaledSize, shared.fontSizeOf, shared.fontOf = fontSize, scaledSize, fontSizeOf, fontOf
shared.measureKept, shared.measureText, shared.widestOf, shared.matchesQuery = measureKept, measureText, widestOf, matchesQuery
