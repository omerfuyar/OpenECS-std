-- The ui standard plugin: user-interface elements with layout (DESIGN 5).
-- A panel describes its elements in draw, each time, and ui lays them out, draws them with the draw plugin into pixels or with the gpu plugin
-- on the GPU, as the panel's surface is, and calls their callbacks on events.
-- Its elements are generic, so that plugins build their own views from them.

local ecs = require("ecs")
local ffi = require("ffi")
local newTable = require("table.new")
local clearTable = require("table.clear")
local draw = require("draw")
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

-- sizes in layout units, which the user can change as settings of the plugin
local SIZES = {
  { "paddingX",       8,  "Room left and right of the text of buttons, fields and lists" },
  { "paddingY",       3,  "Room above and below the text of buttons, fields and lists" },
  { "checkSize",      14, "Size of a toggle's box, and of a slider's knob" },
  { "fieldWidth",     120, "Width of a field or slider that is not stretched" },
  { "numberWidth",    64, "Width of a number field that is not stretched" },
  { "scrollbarWidth", 8,  "Width of a scroll bar" },
  { "radius",         3,  "Radius of the corners of buttons, fields, check boxes and popups; 0 makes them square" },
  { "thumbMin",       24, "Shortest length of a scroll bar's thumb" },
  { "wheelStep",      48, "Distance a wheel step scrolls" },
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
  ecs.setting.declare({ name = entry[1], type = "number", default = entry[2], description = entry[3] })
end

-- whether the panels of ui.panelType draw on the GPU, where gpu can draw; a panel type takes it when it is registered, as its surface cannot
-- change after
ecs.setting.declare({
  name = "gpu",
  type = "bool",
  default = true,
  description = "Draw ui's panels on the GPU, where there is one, else into pixels; panels take it when their plugin loads, so at the next start",
})

readSizes()

-- the props of an element's look, which a style gives (DESIGN 5)
local LOOK = {}

for name in ("width height grow stretch padding gap align background hoverBackground border color size font"):gmatch("%S+") do
  LOOK[name] = true
end

-- ui's own styles, which its views and the first-party views use so they look alike; ui.styles gives copies of them
local styles = {
  view = { padding = 8, gap = 8, background = "panel" },
  item = { padding = 8, gap = 12 },
  title = { size = 18 },
  heading = { color = "accent" },
  note = { size = 12, color = "textDim" },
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
    state = { scroll = {}, scale = 1, taken = {}, lists = {}, revealed = {}, folds = {} }
    panels[panel] = state
  end

  return state
end

-- what ui keeps until a setting changes: the font size, the fonts by name, what texts measure, and the lines of wrapped texts; draw keeps
-- the fonts themselves
local textSizeSetting
local fonts = {}
local measured, measuredCount = {}, 0
local wrapped, wrappedCount = {}, 0
local MEASURED_MOST = 8192
local settingsChanged = true

local function fontSize()
  textSizeSetting = textSizeSetting or ecs.setting.get("ecs.fontSize") or 14
  return textSizeSetting
end

local function fontOf(node)
  local name = node.font or "ui"
  local font = fonts[name]

  if font == nil then
    font = draw.font(name)

    -- a name that no font has yet is asked again, since a plugin may add the font later
    if font == nil then
      return fontOf({ font = name ~= "ui" and "ui" or nil })
    end

    fonts[name] = font
  end

  return font
end

-- the scale of the surface that the panel being shown or handled draws into: text is measured at the size it is drawn at
local textScale = 1

-- the width of a text alone; draw.measure gives the line height too, which a call such as math.max(...) would take as well
-- a text's width and line height at a font, size and scale, kept, since each show measures the same texts again
local function measureKept(font, text, textSize)
  local bySize = measured[font]

  if bySize == nil then
    bySize = {}
    measured[font] = bySize
  end

  local key = textSize * 1024 + textScale
  local byText = bySize[key]

  if byText == nil then
    byText = {}
    bySize[key] = byText
  end

  local kept = byText[text]

  if kept == nil then
    -- texts that change all the time, such as a clock's, would fill the memory
    if measuredCount >= MEASURED_MOST then
      measured, measuredCount = {}, 0
      return measureKept(font, text, textSize)
    end

    kept = { draw.measure(font, text, textSize, textScale) }
    byText[text] = kept
    measuredCount += 1
  end

  return kept[1], kept[2]
end

local function measureText(font, text, textSize)
  local width = measureKept(font, text, textSize)
  return width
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

-- partial drawing ---------------------------------------------------------------------------------------------------------------------

-- A show records its draw calls, each with the rectangle it may change, and compares them with the last show's. While the surface keeps
-- its pixels, only the rectangle around the calls that changed is drawn again, and the core shows only it: a hover changes a few elements,
-- and drawing every pixel of a large panel for it would be slow.

local drawn = draw -- the draw plugin's functions; draw below records calls while a show records them
local recording -- the calls of the show that records them, or nil; its tables are reused from the show before the last
local recorded = 0 -- how many calls the show has recorded
local recordClip -- the clip of the calls now, { left, top, right, bottom, x, y, width, height, outer, scroll }, or nil
local recordScroll -- the scroll element whose children the calls now draw, { id, outer }, or nil

-- A board's blocks are laid out in the board's own units, which its view moves and zooms (DESIGN 5): while a board draws them, view is
-- { x, y, zoom }, and draw below puts a point x, y of the board at view.x + x * zoom, view.y + y * zoom of the panel, and scales sizes,
-- thicknesses and text; it is nil out of a board. The table also holds the board's functions, as the main chunk has room for few more locals
local board = { view = nil }

-- a rectangle of the board that draws now, in the panel's layout units
function board.rect(x, y, width, height)
  local view = board.view

  if not view then
    return x, y, width, height
  end

  local zoom = view.zoom
  return view.x + x * zoom, view.y + y * zoom, width * zoom, height * zoom
end

-- a length of the board that draws now, such as a radius or a thickness, in the panel's layout units
function board.length(length)
  local view = board.view
  return view and length * view.zoom or length
end

-- room around a call's rectangle, in layout units, for smooth edges and slanted letters
local CALL_EDGE = 2

-- the show's next call, with its rectangle and clip; the caller puts its arguments after the surface in it, from 1 to n
local function record(name, left, top, right, bottom)
  local clip = recordClip

  if clip then
    left, top, right, bottom = math.max(left, clip[1]), math.max(top, clip[2]), math.min(right, clip[3]), math.min(bottom, clip[4])
  end

  recorded += 1
  local call = recording[recorded]

  if call == nil then
    call = newTable(6, 8)
    recording[recorded] = call
  end

  call.name, call.clip, call.key, call.scroll = name, clip, nil, recordScroll
  call.left, call.top, call.right, call.bottom = left - CALL_EDGE, top - CALL_EDGE, right + CALL_EDGE, bottom + CALL_EDGE
  return call
end

-- draws on a GPU surface: gpu's functions take draw's arguments, but for images, which become textures. It also holds what ui asks gpu, as
-- the main chunk has room for few more locals
local onGpu

do
  local gpu = require("gpu")

  onGpu = {
    fill = gpu.fill,
    outline = gpu.outline,
    rounded = gpu.rounded,
    roundedOutline = gpu.roundedOutline,
    circle = gpu.circle,
    text = gpu.text,
    triangles = gpu.triangles,
    clip = gpu.clip,
    available = gpu.available,
  }

  -- each image's texture, with the image's version that its pixels are of, and how many panels' last shows drew it. A texture is made the
  -- first time a show draws its image, its pixels are copied again when the image's version changes, and it is freed when no panel's last
  -- show drew it, so a plugin that gives a new image at each change, or changes one image's pixels, keeps one texture for what it shows
  local textures = setmetatable({}, { __mode = "k" })

  -- the images that the show being drawn drew, or nil outside a show
  onGpu.shown = nil

  -- an image's pixels as gpu's textures take them, with their colours premultiplied by their alpha: draw's images are not premultiplied
  function onGpu.premultiplied(picture)
    local imageWidth, imageHeight = drawn.imageSize(picture)
    local count = imageWidth * imageHeight
    local pixels = ffi.new("uint8_t[?]", count * 4)
    ffi.copy(pixels, drawn.imagePixels(picture), count * 4)

    -- ARGB in the native byte order, little-endian: blue, green, red, then alpha
    for at = 0, count * 4 - 1, 4 do
      local alpha = pixels[at + 3]

      if alpha < 255 then
        pixels[at] = math.floor(pixels[at] * alpha / 255 + 0.5)
        pixels[at + 1] = math.floor(pixels[at + 1] * alpha / 255 + 0.5)
        pixels[at + 2] = math.floor(pixels[at + 2] * alpha / 255 + 0.5)
      end
    end

    return ffi.string(pixels, count * 4)
  end

  function onGpu.image(surface, picture, x, y, width, height)
    local kept = textures[picture]
    local version = drawn.imageVersion(picture)

    if kept == nil then
      local imageWidth, imageHeight = drawn.imageSize(picture)
      kept = { texture = gpu.texture(imageWidth, imageHeight, onGpu.premultiplied(picture)) or false, version = version, users = 0 }
      textures[picture] = kept
    elseif kept.version ~= version then
      kept.version = version

      if kept.texture and not gpu.updateTexture(kept.texture, onGpu.premultiplied(picture)) then
        gpu.freeTexture(kept.texture)
        kept.texture = false
      end
    end

    if onGpu.shown then
      onGpu.shown[picture] = true
    end

    if kept.texture then
      gpu.image(surface, kept.texture, x, y, width, height)
    end
  end

  -- a panel's show drew the images of shown, and its show before drew those of before: the textures of the images that no panel's last
  -- show drew are freed
  function onGpu.keep(before, shown)
    for picture in pairs(shown or {}) do
      local kept = textures[picture]

      if kept and not (before and before[picture]) then
        kept.users += 1
      end
    end

    for picture in pairs(before or {}) do
      local kept = textures[picture]

      if kept and not (shown and shown[picture]) then
        kept.users -= 1

        if kept.users <= 0 then
          if kept.texture then
            gpu.freeTexture(kept.texture)
          end

          textures[picture] = nil
        end
      end
    end
  end
end

-- the functions that draw on a surface: draw's for pixels, gpu's for a GPU surface
function onGpu.painterOf(surface)
  return surface.type == "gpu" and onGpu or drawn
end

draw = setmetatable({}, { __index = drawn })

-- what disabled elements draw takes half its colour's alpha, so it reads as dimmed (DESIGN 5); depth is how many of them paint is inside
-- in ui's own draw, which no other plugin sees, as ui's main chunk has room for no more locals
draw.disabled = { depth = 0 }

-- a colour as a disabled element draws it: a theme colour's name is looked up, as draw looks it up, and its alpha halved
function draw.disabled.color(color)
  if draw.disabled.depth == 0 or type(color) ~= "string" then
    return color
  end

  local hex = color

  if color:sub(1, 1) ~= "#" then
    hex = ecs.setting.get("ecs.color" .. color:sub(1, 1):upper() .. color:sub(2))
  end

  if type(hex) ~= "string" or not hex:match("^#%x%x%x%x%x%x") then
    return color
  end

  local alpha = #hex >= 9 and tonumber(hex:sub(8, 9), 16) or 255
  return ("%s%02X"):format(hex:sub(1, 7), math.floor(alpha / 2))
end

function draw.fill(surface, x, y, width, height, color)
  color = draw.disabled.color(color)
  x, y, width, height = board.rect(x, y, width, height)

  if not recording then
    return onGpu.painterOf(surface).fill(surface, x, y, width, height, color)
  end

  local call = record("fill", x, y, x + width, y + height)
  call[1], call[2], call[3], call[4], call[5], call.n = x, y, width, height, color, 5
end

function draw.outline(surface, x, y, width, height, thickness, color)
  color = draw.disabled.color(color)
  x, y, width, height = board.rect(x, y, width, height)
  thickness = board.length(thickness)

  if not recording then
    return onGpu.painterOf(surface).outline(surface, x, y, width, height, thickness, color)
  end

  local call = record("outline", x, y, x + width, y + height)
  call[1], call[2], call[3], call[4], call[5], call[6], call.n = x, y, width, height, thickness, color, 6
end

function draw.rounded(surface, x, y, width, height, radius, color)
  color = draw.disabled.color(color)
  x, y, width, height = board.rect(x, y, width, height)
  radius = board.length(radius)

  if not recording then
    return onGpu.painterOf(surface).rounded(surface, x, y, width, height, radius, color)
  end

  local call = record("rounded", x, y, x + width, y + height)
  call[1], call[2], call[3], call[4], call[5], call[6], call.n = x, y, width, height, radius, color, 6
end

function draw.roundedOutline(surface, x, y, width, height, radius, thickness, color)
  color = draw.disabled.color(color)
  x, y, width, height = board.rect(x, y, width, height)
  radius, thickness = board.length(radius), board.length(thickness)

  if not recording then
    return onGpu.painterOf(surface).roundedOutline(surface, x, y, width, height, radius, thickness, color)
  end

  local call = record("roundedOutline", x, y, x + width, y + height)
  call[1], call[2], call[3], call[4], call[5], call[6], call[7], call.n = x, y, width, height, radius, thickness, color, 7
end

function draw.circle(surface, x, y, radius, thickness, color)
  color = draw.disabled.color(color)
  x, y = board.rect(x, y, 0, 0)
  radius, thickness = board.length(radius), board.length(thickness)

  if not recording then
    return onGpu.painterOf(surface).circle(surface, x, y, radius, thickness, color)
  end

  local call = record("circle", x - radius, y - radius, x + radius, y + radius)
  call[1], call[2], call[3], call[4], call[5], call.n = x, y, radius, thickness, color, 5
end

function draw.image(surface, picture, x, y, width, height)
  x, y, width, height = board.rect(x, y, width, height)

  if not recording then
    return onGpu.painterOf(surface).image(surface, picture, x, y, width, height)
  end

  -- the image's version is compared too, so an image whose pixels changed is drawn again
  local call = record("image", x, y, x + width, y + height)
  call[1], call[2], call[3], call[4], call[5], call[6], call.n = picture, x, y, width, height, drawn.imageVersion(picture), 6
end

function draw.text(surface, font, text, x, y, textSize, color)
  color = draw.disabled.color(color)
  local view = board.view
  x, y = board.rect(x, y, 0, 0)

  -- a font's letters do not scale evenly with its size, so a zoomed text is drawn no wider than its laid out width zoomed, by which
  -- the elements beside it were placed
  if view and view.zoom ~= 1 then
    local size = textSize * view.zoom
    local room, width = measureKept(font, text, textSize) * view.zoom, measureKept(font, text, size)
    textSize = width > room and size * room / width or size
  end

  if not recording then
    return onGpu.painterOf(surface).text(surface, font, text, x, y, textSize, color)
  end

  local width, line = measureKept(font, text, textSize)
  local call = record("text", x, y, x + width, y + line)
  call[1], call[2], call[3], call[4], call[5], call[6], call.n = font, text, x, y, textSize, color, 6
end

-- a buffer's bytes as a string: a buffer is a string, a string.buffer or an FFI array
local function bytesOf(buffer)
  return type(buffer) == "cdata" and ffi.string(buffer, ffi.sizeof(buffer)) or tostring(buffer)
end

-- triangles compare by the bytes of their buffers, which a plugin may fill again in place, so their call keeps the bytes as its key
function draw.triangles(surface, points, indices, color)
  color = draw.disabled.color(color)
  local view = board.view

  -- a board's points are put where the board shows them, in a copy, as the buffer is the plugin's
  if view then
    local bytes = bytesOf(points)
    local count = #bytes / 4
    local from, to = ffi.cast("const float *", bytes), ffi.new("float[?]", count)

    for i = 0, count - 2, 2 do
      to[i], to[i + 1] = view.x + from[i] * view.zoom, view.y + from[i + 1] * view.zoom
    end

    points = to
  end

  if not recording then
    return onGpu.painterOf(surface).triangles(surface, points, indices, color)
  end

  local left, top, right, bottom = math.huge, math.huge, -math.huge, -math.huge
  local pointBytes = bytesOf(points)
  local xy = ffi.cast("const float *", pointBytes)

  for i = 0, #pointBytes / 8 - 1 do
    local x, y = xy[i * 2], xy[i * 2 + 1]
    left, top, right, bottom = math.min(left, x), math.min(top, y), math.max(right, x), math.max(bottom, y)
  end

  -- the call keeps the bytes, as the plugin may fill its buffers again before the show is drawn
  local indexBytes = bytesOf(indices)
  local call = record("triangles", left, top, right, bottom)
  call[1], call[2], call[3], call.n = pointBytes, indexBytes, color, 3
  call.key = pointBytes .. indexBytes .. tostring(color)
end

-- What ui's own clips paint: ui pushes the element, the surface and the interaction state on inside.stack, then clips a body, a function of
-- inside, that reads them from its top, so a show makes no closure for its clips; clips nest as the elements do. A show also records its
-- clips as it does its calls, in inside.clips, the tables of the show before the last, and counts them in inside.clipped.
local inside = { stack = { top = 0 }, clips = nil, clipped = 0 }

-- clips a body of inside, which paints an element on a surface with the interaction state
function inside.clip(surface, x, y, width, height, body, node, state)
  local stack = inside.stack
  local top = stack.top
  stack[top + 1], stack[top + 2], stack[top + 3], stack.top = node, surface, state, top + 3
  draw.clip(surface, x, y, width, height, body)
  stack.top = top
end

-- the element, surface and state of the clip that runs now
function inside.arguments()
  local stack = inside.stack
  local top = stack.top
  return stack[top - 2], stack[top - 1], stack[top]
end

function draw.clip(surface, x, y, width, height, body)
  x, y, width, height = board.rect(x, y, width, height)

  if not recording then
    return onGpu.painterOf(surface).clip(surface, x, y, width, height, body)
  end

  local outer = recordClip
  local clipped = inside.clipped + 1
  local clip = inside.clips[clipped]
  inside.clipped = clipped

  if clip == nil then
    clip = newTable(4, 6)
    inside.clips[clipped] = clip
  end

  clip[1], clip[2], clip[3], clip[4] = x, y, x + width, y + height
  clip.x, clip.y, clip.width, clip.height, clip.outer, clip.scroll = x, y, width, height, outer, recordScroll

  if outer then
    clip[1], clip[2], clip[3], clip[4] = math.max(clip[1], outer[1]), math.max(clip[2], outer[2]), math.min(clip[3], outer[3]), math.min(clip[4], outer[4])
  end

  recordClip = clip
  local ok, message = pcall(body)
  recordClip = outer

  if not ok then
    error(message, 0)
  end
end

-- whether two clips are the same: the same rectangles, inside the same clips
local function sameClip(a, b)
  while a ~= b do
    if a == nil or b == nil or a.x ~= b.x or a.y ~= b.y or a.width ~= b.width or a.height ~= b.height then
      return false
    end

    a, b = a.outer, b.outer
  end

  return true
end

-- whether two calls draw the same: the same function, clip and arguments. A handle is the same object each time, so rawequal compares all
local function sameCall(a, b)
  local n = a.n

  if a.name ~= b.name or n ~= b.n or a.key ~= b.key then
    return false
  end

  local clipA, clipB = a.clip, b.clip

  if clipA ~= clipB and not sameClip(clipA, clipB) then
    return false
  end

  if a.key then
    return true
  end

  for i = 1, n do
    if not rawequal(a[i], b[i]) then
      return false
    end
  end

  return true
end

-- a rectangle grown to hold a call's, when the call's has an area
local function grow(call, left, top, right, bottom)
  if call.right > call.left and call.bottom > call.top then
    return math.min(left, call.left), math.min(top, call.top), math.max(right, call.right), math.max(bottom, call.bottom)
  end

  return left, top, right, bottom
end

local changedAreas

do
  -- room between two changed rectangles, in layout units, under which they are drawn again as one; and the most rectangles a show draws
  local AREA_NEAR, AREA_MOST = 16, 4

  -- adds a rectangle to a list of rectangles to draw again: it joins one it is near, and the joined one is checked again; past
  -- AREA_MOST rectangles, it joins the one whose rectangle around both grows the least
  local function addArea(areas, left, top, right, bottom)
    if right <= left or bottom <= top then
      return
    end

    local i = 1

    while i <= #areas do
      local area = areas[i]

      if left - AREA_NEAR < area[3] and right + AREA_NEAR > area[1] and top - AREA_NEAR < area[4] and bottom + AREA_NEAR > area[2] then
        left, top, right, bottom = math.min(left, area[1]), math.min(top, area[2]), math.max(right, area[3]), math.max(bottom, area[4])
        table.remove(areas, i)
        i = 1
      else
        i += 1
      end
    end

    if #areas < AREA_MOST then
      areas[#areas + 1] = { left, top, right, bottom }
      return
    end

    local best, growth = 1, math.huge

    for k, area in ipairs(areas) do
      local width = math.max(right, area[3]) - math.min(left, area[1])
      local height = math.max(bottom, area[4]) - math.min(top, area[2])
      local grown = width * height - (area[3] - area[1]) * (area[4] - area[2])

      if grown < growth then
        best, growth = k, grown
      end
    end

    local area = table.remove(areas, best)
    addArea(areas, math.min(left, area[1]), math.min(top, area[2]), math.max(right, area[3]), math.max(bottom, area[4]))
  end

  -- the rectangles around the calls that differ between two shows, a list of { left, top, right, bottom }; nil when none differs, and
  -- false when some differ but change no pixel. The calls the shows start and end with alike are left out: a call between them that
  -- changed covers every pixel it changed, old or new, so the pixels outside the rectangles are drawn by the same calls in the same order.
  -- When as many calls are left in both, the calls are compared in pairs and only the pairs that differ are bounded; otherwise one
  -- rectangle bounds all that are left
  function changedAreas(old, oldCount, new, newCount)
    local first, most = 1, math.min(oldCount, newCount)

    while first <= most and sameCall(old[first], new[first]) do
      first += 1
    end

    if first > oldCount and first > newCount then
      return nil
    end

    local lastOld, lastNew = oldCount, newCount

    while lastOld >= first and lastNew >= first and sameCall(old[lastOld], new[lastNew]) do
      lastOld, lastNew = lastOld - 1, lastNew - 1
    end

    local areas = {}

    if lastOld == lastNew then
      for i = first, lastOld do
        if not sameCall(old[i], new[i]) then
          local left, top, right, bottom = grow(old[i], math.huge, math.huge, -math.huge, -math.huge)
          addArea(areas, grow(new[i], left, top, right, bottom))
        end
      end

      return #areas > 0 and areas
    end

    local left, top, right, bottom = math.huge, math.huge, -math.huge, -math.huge

    for i = first, lastOld do
      left, top, right, bottom = grow(old[i], left, top, right, bottom)
    end

    for i = first, lastNew do
      left, top, right, bottom = grow(new[i], left, top, right, bottom)
    end

    addArea(areas, left, top, right, bottom)
    return #areas > 0 and areas
  end
end

-- a scroll whose offset alone changed moves its pixels, and only what they do not show is drawn again: the strip that comes into view,
-- what changed inside it, and what is drawn over it. Its calls are compared with the offset taken off their position.
local movedAreas, movedScroll, reportChanged

do
  -- the argument of each function that is its top; triangles are compared by their bytes, so a moved one differs
  local TOP_ARGUMENT = { fill = 2, outline = 2, circle = 2, image = 3, text = 4 }

  -- whether a call or clip is drawn inside a scroll element's children, at any depth
  local function insideScroll(scroll, id)
    while scroll do
      if scroll.id == id then
        return true
      end

      scroll = scroll.outer
    end

    return false
  end

  local function near(a, b)
    return math.abs(a - b) < 1e-4
  end

  -- whether two clips are the same, those inside the scroll element moved up by shift
  local function sameMovedClip(a, b, id, shift)
    if a == b then
      return true
    elseif a == nil or b == nil then
      return false
    elseif not insideScroll(b.scroll, id) then
      return sameClip(a, b)
    end

    return a.x == b.x and a.width == b.width and a.height == b.height and near(a.y - shift, b.y) and sameMovedClip(a.outer, b.outer, id, shift)
  end

  -- whether a call inside the scroll element draws the same as an earlier one, moved up by shift
  local function sameMovedCall(a, b, id, shift)
    local top, n = TOP_ARGUMENT[a.name], a.n

    if top == nil or a.name ~= b.name or n ~= b.n or not sameMovedClip(a.clip, b.clip, id, shift) then
      return false
    end

    for i = 1, n do
      if i == top then
        if not near(a[i] - shift, b[i]) then
          return false
        end
      elseif not rawequal(a[i], b[i]) then
        return false
      end
    end

    return true
  end

  -- the first and last of the calls drawn inside the scroll element; they follow each other, as its children are drawn at once
  local function scrollCalls(calls, count, id)
    local first, last

    for i = 1, count do
      if insideScroll(calls[i].scroll, id) then
        first = first or i
        last = i
      elseif first then
        break
      end
    end

    return first, last
  end

  local function overlaps(call, box)
    return call.left < box[3] and call.right > box[1] and call.top < box[4] and call.bottom > box[2]
  end

  -- whether a call's clip leaves the whole box
  local function clipHolds(call, box)
    local clip = call.clip
    return clip == nil or (clip[1] <= box[1] and clip[2] <= box[2] and clip[3] >= box[3] and clip[4] >= box[4])
  end

  -- whether a call fills the whole box with one colour, so moving the box's pixels keeps it as it is
  local function fillsBox(call, box)
    return call.name == "fill" and call[1] <= box[1] and call[2] <= box[2] and call[1] + call[3] >= box[3] and call[2] + call[4] >= box[4]
      and clipHolds(call, box)
  end

  -- whether a call is an outline around the box, such as a list's border: its sides look the same at every height, so only its top
  -- and bottom lines move with the pixels
  local function outlinesBox(call, box)
    return call.name == "outline" and call[1] == box[1] and call[2] == box[2] and call[1] + call[3] == box[3] and call[2] + call[4] == box[4]
      and clipHolds(call, box)
  end

  -- grows a rectangle, { left, top, right, bottom } or nil, to hold another, or a call's moved down by shift, cut to a box if one is given
  local function boundArea(rect, left, top, right, bottom, box)
    if box then
      left, top, right, bottom = math.max(left, box[1]), math.max(top, box[2]), math.min(right, box[3]), math.min(bottom, box[4])
    end

    if right <= left or bottom <= top then
      return rect
    elseif rect == nil then
      return { left, top, right, bottom }
    end

    rect[1], rect[2], rect[3], rect[4] = math.min(rect[1], left), math.min(rect[2], top), math.max(rect[3], right), math.max(rect[4], bottom)
    return rect
  end

  local function bound(rect, call, shift, box)
    return boundArea(rect, call.left, call.top + shift, call.right, call.bottom + shift, box)
  end

  -- where the old and new calls inside the scroll element meet: the items that left the view start the old ones, and those that came
  -- into view start the new ones, when a long list builds only the items in view
  local function meet(old, oldFirst, oldLast, new, newFirst, newLast, id, shift)
    for skip = 0, math.max(oldLast - oldFirst, newLast - newFirst) do
      if oldFirst + skip <= oldLast and sameMovedCall(old[oldFirst + skip], new[newFirst], id, shift) then
        return oldFirst + skip, newFirst
      elseif newFirst + skip <= newLast and sameMovedCall(old[oldFirst], new[newFirst + skip], id, shift) then
        return oldFirst, newFirst + skip
      end
    end

    return oldLast + 1, newLast + 1
  end

  -- the rectangles to draw again after the pixels of a scroll element's box moved up by shift, or nil when moving them would not do:
  -- what is under the box must be one colour, and the calls before and after the scroll element's own must be found in both shows
  function movedAreas(old, oldCount, new, newCount, id, shift, box)
    local oldFirst, oldLast = scrollCalls(old, oldCount, id)
    local newFirst, newLast = scrollCalls(new, newCount, id)

    if not oldFirst or not newFirst or oldFirst ~= newFirst then
      return nil
    end

    -- an outline around the box is drawn again at its top and bottom lines, where they were drawn and where they moved to
    local topEdge, bottomEdge

    for i = 1, newFirst - 1 do
      local call = new[i]

      if not sameCall(old[i], call) then
        return nil
      elseif overlaps(call, box) and not fillsBox(call, box) then
        if not outlinesBox(call, box) then
          return nil
        end

        local edge = call[5] + CALL_EDGE
        topEdge = boundArea(topEdge, box[1], box[2], box[3], box[2] + edge, box)
        topEdge = boundArea(topEdge, box[1], box[2] - shift, box[3], box[2] + edge - shift, box)
        bottomEdge = boundArea(bottomEdge, box[1], box[4] - edge, box[3], box[4], box)
        bottomEdge = boundArea(bottomEdge, box[1], box[4] - edge - shift, box[3], box[4] - shift, box)
      end
    end

    -- the strip that comes into view, with room for the smooth edges of what it cuts
    local strip = shift > 0 and { box[1], box[4] - shift - CALL_EDGE, box[3], box[4] } or { box[1], box[2], box[3], box[2] - shift + CALL_EDGE }

    -- the calls inside that differ: those before the old and new meet, and those between the run that is the same and the calls the two
    -- end with alike; the old ones where their pixels moved to
    local oldAt, newAt = meet(old, oldFirst, oldLast, new, newFirst, newLast, id, shift)
    local leading, trailing

    for i = oldFirst, oldAt - 1 do
      leading = bound(leading, old[i], -shift, box)
    end

    for i = newFirst, newAt - 1 do
      leading = bound(leading, new[i], 0, box)
    end

    while oldAt <= oldLast and newAt <= newLast and sameMovedCall(old[oldAt], new[newAt], id, shift) do
      oldAt, newAt = oldAt + 1, newAt + 1
    end

    local lastOld, lastNew = oldLast, newLast

    while lastOld >= oldAt and lastNew >= newAt and sameMovedCall(old[lastOld], new[lastNew], id, shift) do
      lastOld, lastNew = lastOld - 1, lastNew - 1
    end

    for i = oldAt, lastOld do
      trailing = bound(trailing, old[i], -shift, box)
    end

    for i = newAt, lastNew do
      trailing = bound(trailing, new[i], 0, box)
    end

    -- the calls after it: those that differ, and those over the box, whose pixels moved with it
    local after, afterOld, afterNew = 1, oldCount - oldLast, newCount - newLast
    local later, over

    while after <= afterOld and after <= afterNew and sameCall(old[oldLast + after], new[newLast + after]) do
      after += 1
    end

    local tailOld, tailNew = oldCount, newCount

    while tailOld >= oldLast + after and tailNew >= newLast + after and sameCall(old[tailOld], new[tailNew]) do
      tailOld, tailNew = tailOld - 1, tailNew - 1
    end

    for i = oldLast + 1, oldCount do
      if i - oldLast >= after and i <= tailOld then
        later = bound(later, old[i], 0)
      end

      if overlaps(old[i], box) then
        over = bound(over, old[i], -shift, box)
      end
    end

    for i = newLast + 1, newCount do
      if i - newLast >= after and i <= tailNew then
        later = bound(later, new[i], 0)
      end

      if overlaps(new[i], box) then
        over = bound(over, new[i], 0, box)
      end
    end

    local rects = { strip }

    for _, rect in ipairs({ topEdge or false, bottomEdge or false, leading or false, trailing or false, later or false, over or false }) do
      if rect then
        rects[#rects + 1] = rect
      end
    end

    return rects
  end

  -- the scroll element whose offset alone changed since the last show, the only one that changed, by whole pixels, with its box as
  -- { left, top, right, bottom }; nil when none or more than one changed, or its box moved
  function movedScroll(before, now, scale)
    local found

    for id, layout in pairs(now) do
      local was = before and before[id]

      if was and was.offset ~= layout.offset then
        if found then
          return nil
        end

        found = id
      end
    end

    if not found then
      return nil
    end

    local layout, was = now[found], before[found]
    local shift = layout.offset - was.offset
    local pixels = shift * scale

    if layout.x ~= was.x or layout.y ~= was.y or layout.width ~= was.width or layout.height ~= was.height or math.abs(shift) >= layout.height
      or math.abs(pixels - math.floor(pixels + 0.5)) > 1e-3 then
      return nil
    end

    return found, shift, { layout.x, layout.y, layout.x + layout.width, layout.y + layout.height }
  end

  -- tells the core the rectangle of the surface that changed, in layout units
  function reportChanged(surface, left, top, right, bottom)
    local scale = surface.scale
    left, top = math.max(0, math.floor(left * scale)), math.max(0, math.floor(top * scale))
    right, bottom = math.min(surface.width, math.ceil(right * scale)), math.min(surface.height, math.ceil(bottom * scale))
    surface:changed(left, top, math.max(0, right - left), math.max(0, bottom - top))
  end
end

-- what a replay draws, and with which functions: their clip takes a function, so the replay's functions read it here, made once, and not from closures made each show
local replaying = { surface = nil, calls = nil, count = 0, area = nil, from = 1, to = 0, paint = drawn }

-- makes the recorded calls from replaying.from to replaying.to that reach the area, or all of them
local function replayGroup()
  local surface, calls, area, painter = replaying.surface, replaying.calls, replaying.area, replaying.paint

  for k = replaying.from, replaying.to do
    local call = calls[k]

    if not area or (call.left < area[3] and call.right > area[1] and call.top < area[4] and call.bottom > area[2]) then
      local name = call.name

      if name == "fill" then
        painter.fill(surface, call[1], call[2], call[3], call[4], call[5])
      elseif name == "text" then
        painter.text(surface, call[1], call[2], call[3], call[4], call[5], call[6])
      elseif name == "outline" then
        painter.outline(surface, call[1], call[2], call[3], call[4], call[5], call[6])
      elseif name == "circle" then
        painter.circle(surface, call[1], call[2], call[3], call[4], call[5])
      elseif name == "rounded" then
        painter.rounded(surface, call[1], call[2], call[3], call[4], call[5], call[6])
      elseif name == "roundedOutline" then
        painter.roundedOutline(surface, call[1], call[2], call[3], call[4], call[5], call[6], call[7])
      elseif name == "image" then
        painter.image(surface, call[1], call[2], call[3], call[4], call[5])
      else
        painter.triangles(surface, call[1], call[2], call[3])
      end
    end
  end
end

-- makes the recorded calls, each group of calls with the same clip inside it; a group that does not reach the area is passed over
local function replayCalls()
  local surface, calls, count, area = replaying.surface, replaying.calls, replaying.count, replaying.area
  local i = 1

  while i <= count do
    local clip, last = calls[i].clip, i
    local reaches = not area

    while true do
      local call = calls[last]
      reaches = reaches or (call.left < area[3] and call.right > area[1] and call.top < area[4] and call.bottom > area[2])

      if last >= count or calls[last + 1].clip ~= clip then
        break
      end

      last += 1
    end

    replaying.from, replaying.to = i, last

    if reaches and clip then
      replaying.paint.clip(surface, clip[1], clip[2], clip[3] - clip[1], clip[4] - clip[2], replayGroup)
    elseif reaches then
      replayGroup()
    end

    i = last + 1
  end
end

-- makes the recorded calls that reach an area, or all of them, each inside its clip
local function replay(surface, calls, count, area)
  replaying.surface, replaying.calls, replaying.count, replaying.area = surface, calls, count, area
  -- a GPU surface keeps nothing of its last draw, but a show fills the whole surface first, so nothing of it shows
  replaying.paint = onGpu.painterOf(surface)

  if area then
    replaying.paint.clip(surface, area[1], area[2], area[3] - area[1], area[4] - area[2], replayCalls)
  else
    replayCalls()
  end

  replaying.surface, replaying.calls, replaying.area = nil, nil, nil
end

local function lineHeight(font, textSize)
  local _, line = measureKept(font, "Ag", textSize)
  return line
end

local function clamp(value, low, high)
  return math.min(math.max(value, low), high)
end

-- a value rounded to a step from a start, when the step is above 0, and kept from low to high
local function snap(value, low, high, step, start)
  if step and step > 0 then
    value = start + math.floor((value - start) / step + 0.5) * step
  end

  return clamp(value, low, high)
end

-- a copy of a table's fields, so the copy changes without the table
local function shallowCopy(source)
  local copy = {}

  for key, value in pairs(source or {}) do
    copy[key] = value
  end

  return copy
end

local function isEnter(event)
  return event.key == "Return" or event.key == "Keypad Enter"
end

-- whether a byte continues a UTF-8 character
local function continues(text, at)
  local byte = text:byte(at)
  return byte ~= nil and byte >= 0x80 and byte < 0xC0
end

-- the byte position of the character after the one at a position; unlike utf8.offset, a text that is not valid UTF-8 raises no error
local function nextCharacter(text, at)
  at += 1

  while continues(text, at) do
    at += 1
  end

  return at
end

-- the byte position of the character before a position
local function previousCharacter(text, at)
  at -= 1

  while at > 1 and continues(text, at) do
    at -= 1
  end

  return at
end

local function isSpace(text, at)
  return text:sub(at, at):match("%s") ~= nil
end

-- the byte position of the start of the word before a position; words are what lies between spaces
local function wordStartBefore(text, at)
  while at > 1 and isSpace(text, at - 1) do
    at -= 1
  end

  while at > 1 and not isSpace(text, at - 1) do
    at -= 1
  end

  return at
end

-- the byte position after the end of the word after a position
local function wordEndAfter(text, at)
  while at <= #text and isSpace(text, at) do
    at += 1
  end

  while at <= #text and not isSpace(text, at) do
    at += 1
  end

  return at
end

-- the first characters of a text
local function prefix(text, count)
  local at = 1

  for _ = 1, count do
    if at > #text then
      break
    end

    at = nextCharacter(text, at)
  end

  return text:sub(1, at - 1)
end

-- the text that fits a width, ended with an ellipsis when it is cut; with cut, it ends with one even when it fits, as the last line that a
-- text with maxLines shows of more
local function ellipsize(font, text, textSize, width, cut)
  if not cut and measureText(font, text, textSize) <= width then
    return text
  end

  local low, high = 0, utf8.len(text) or #text

  while low < high do
    local middle = math.floor((low + high + 1) / 2)
    local cut = prefix(text, middle) .. "…"

    if measureText(font, cut, textSize) <= width then
      low = middle
    else
      high = middle - 1
    end
  end

  return prefix(text, low) .. "…"
end

-- the parts of a word that may each start a line: a word wider than the width breaks after its slashes, so a path breaks between its folders,
-- and a part still wider breaks between characters
local function wordParts(font, word, textSize, width)
  if measureText(font, word, textSize) <= width then
    return { word }
  end

  local parts = {}

  for part in word:gmatch("[^/\\]*[/\\]?") do
    local rest = part

    while rest ~= "" do
      local low, high = 1, utf8.len(rest) or #rest

      while low < high do
        local middle = math.floor((low + high + 1) / 2)

        if measureText(font, prefix(rest, middle), textSize) <= width then
          low = middle
        else
          high = middle - 1
        end
      end

      local fits = prefix(rest, low)
      parts[#parts + 1] = fits
      rest = rest:sub(#fits + 1)
    end
  end

  return parts
end

-- the lines of a text that wraps at a width: it breaks at spaces, and at its own new lines; a word wider than the width breaks into parts (wordParts),
-- and a line keeps the blanks it starts with, so indented text stays indented
local function wrap(font, text, textSize, width)
  local lines = {}

  for paragraph in (text .. "\n"):gmatch("(.-)\n") do
    local current = paragraph:match("^%s+")

    for word in paragraph:gmatch("%S+") do
      for i, part in ipairs(wordParts(font, word, textSize, width)) do
        local words = current and current:find("%S")
        local joined = current and (words and i == 1 and current .. " " or current) .. part or part

        if words and measureText(font, joined, textSize) > width then
          lines[#lines + 1] = current
          current = part
        else
          current = joined
        end
      end
    end

    lines[#lines + 1] = current or ""
  end

  return lines
end

-- the lines of a text that wraps at a width, and the width of the widest, kept as measured texts are: each show wraps the same texts again,
-- and wrapping measures many texts, each line so far with the next word, which would fill the kept measures
local function wrapKept(font, text, textSize, width)
  local bySize = wrapped[font]

  if bySize == nil then
    bySize = {}
    wrapped[font] = bySize
  end

  local key = (textSize * 1024 + textScale) .. ":" .. width
  local byText = bySize[key]

  if byText == nil then
    byText = {}
    bySize[key] = byText
  end

  local kept = byText[text]

  if kept == nil then
    if wrappedCount >= MEASURED_MOST then
      wrapped, wrappedCount = {}, 0
      return wrapKept(font, text, textSize, width)
    end

    kept = { lines = wrap(font, text, textSize, width), width = 0 }

    for _, line in ipairs(kept.lines) do
      kept.width = math.max(kept.width, measureText(font, line, textSize))
    end

    byText[text] = kept
    wrappedCount += 1
  end

  return kept.lines, kept.width
end

local spanFont, layoutSpans

do
  -- the styled fonts by name, then by the bits of their style; they are made again when ui's fonts are, after a setting changes
  local STYLE_WORDS = { "bold", "italic", "underline", "strike" }
  local styledFor, styled = nil, {}

  -- a span's style as bits, from STYLE_WORDS: 1 bold, 2 italic, 4 underline, 8 strike; a link is underlined
  local function styleBits(span)
    return (span.bold and 1 or 0) + (span.italic and 2 or 0) + ((span.underline or span.link) and 4 or 0) + (span.strike and 8 or 0)
  end

  -- a span's font: mono for code, else the text's; draw makes bold, italic, underline and struck text from the font itself
  function spanFont(node, span)
    if styledFor ~= fonts then
      styledFor, styled = fonts, {}
    end

    local name = span.mono and "mono" or node.font or "ui"
    local bits = styleBits(span)

    if bits == 0 then
      return fontOf({ font = name })
    end

    local byBits = styled[name]

    if byBits == nil then
      byBits = {}
      styled[name] = byBits
    end

    local font = byBits[bits]

    if font == nil then
      local words = {}

      for i, word in ipairs(STYLE_WORDS) do
        if bits & (1 << (i - 1)) ~= 0 then
          words[#words + 1] = word
        end
      end

      font = draw.styledFont(name, table.concat(words, " ")) or fontOf(node)
      byBits[bits] = font
    end

    return font
  end

  -- the lines of a text of spans: each line is runs of one span, by its index in the spans, at x from the line's start; with a width, it
  -- breaks between words as wrap does, and a line after a break leaves out the blanks it would start with. With a wrapMark, a line after a
  -- break is marked wrapped and starts after the mark's width, where the mark is drawn. With a gutter, every line starts after the gutter's
  -- width, and the mark of a line after a break is drawn in the gutter
  local function lay(node, textSize, width)
    local gutter = node.gutter and measureText(fontOf(node), node.gutter, textSize) or 0
    local lines, x, broke = { { runs = {}, width = gutter } }, gutter, false
    local indent = node.wrapMark and width and (node.gutter and gutter or measureText(fontOf(node), node.wrapMark, textSize)) or gutter

    -- a line after a break, which starts after the mark
    local function breakLine()
      lines[#lines + 1] = { runs = {}, width = indent, wrapped = node.wrapMark and width and true or nil }
      x, broke = indent, true
      return lines[#lines]
    end

    local function add(text, span, index, blank)
      local font = spanFont(node, span)
      local runWidth = measureText(font, text, textSize)
      local line = lines[#lines]

      if not blank and width and #line.runs > 0 and x + runWidth > width then
        line = breakLine()
      end

      if blank and #line.runs == 0 and broke then
        return
      end

      local last = line.runs[#line.runs]

      -- runs of one span in a row are one run, so it is drawn with one call
      if last and last.index == index then
        last.text ..= text
        last.width += runWidth
      else
        line.runs[#line.runs + 1] = { x = x, text = text, index = index, width = runWidth }
      end

      x += runWidth

      if not blank then
        line.width = x
      end
    end

    for index, span in ipairs(node.spans) do
      local first = true

      -- an icon or an image is a square a line high, which wraps as a word does
      if span.icon or span.image then
        local side = lineHeight(spanFont(node, span), textSize)
        local line = lines[#lines]

        if width and #line.runs > 0 and x + side > width then
          line = breakLine()
        end

        line.runs[#line.runs + 1] = { x = x, text = "", index = index, width = side, picture = true }
        x += side
        line.width = x
      end

      for part in ((span.icon or span.image) and "" or span.text .. "\n"):gmatch("(.-)\n") do
        if not first then
          lines[#lines + 1] = { runs = {}, width = gutter }
          x, broke = gutter, false
        end

        first = false

        for blanks, word in part:gmatch("(%s*)(%S*)") do
          if blanks ~= "" then
            add(blanks, span, index, true)
          end

          -- a word wider than the width breaks into parts, as in wrap
          if word ~= "" then
            for _, wordPart in ipairs(width and wordParts(spanFont(node, span), word, textSize, width - indent) or { word }) do
              add(wordPart, span, index, false)
            end
          end
        end
      end
    end

    return lines
  end

  -- the lines of texts of spans, kept by their font, size, scale, width and the spans' texts and styles, as wrapped texts are: each show
  -- lays out the same texts again. The lines are shared, so no one changes them
  local spannedFor, spanned, spannedCount = nil, {}, 0
  local keyParts = {}

  function layoutSpans(node, textSize, width)
    if spannedFor ~= fonts then
      spannedFor, spanned, spannedCount = fonts, {}, 0
    end

    keyParts[1], keyParts[2], keyParts[3], keyParts[4] = textSize * 1024 + textScale, width or "", node.font or "", node.wrapMark or ""
    keyParts[5] = node.gutter or ""
    local parts = 5

    for _, span in ipairs(node.spans) do
      keyParts[parts + 1] = (span.mono and 16 or 0) + styleBits(span)
      keyParts[parts + 2] = span.icon and "\1icon:" .. span.icon or span.image and "\1image:" .. span.image or span.text
      parts += 2
    end

    local key = table.concat(keyParts, "\0", 1, parts)
    local kept = spanned[key]

    if kept == nil then
      if spannedCount >= MEASURED_MOST then
        spanned, spannedCount = {}, 0
      end

      kept = lay(node, textSize, width)
      spanned[key] = kept
      spannedCount += 1
    end

    return kept
  end
end

-- images read once for each path and scale, so that they are drawn sharp.
-- When the cache is full, it drops the images that no show used since the show before the last, so a panel that shows many keeps them all.
-- A file that could not be read is tried again after a while, so an image that is saved later shows.
local IMAGES_KEPT = 64
local IMAGE_RETRY_SECONDS = 2
local images = {}
local imageCount = 0
local showCount = 0 -- grows with each show, of any panel

local function loadImageCached(path, scale)
  local key = path .. "@" .. scale
  local found = images[key]

  if found and not found.picture and os.time() - found.triedAt >= IMAGE_RETRY_SECONDS then
    images[key], found, imageCount = nil, nil, imageCount - 1
  end

  if not found then
    if imageCount >= IMAGES_KEPT then
      for kept, entry in pairs(images) do
        if entry.usedAt < showCount - 1 then
          images[kept], imageCount = nil, imageCount - 1
        end
      end
    end

    found = { picture = image.load(path, scale), triedAt = os.time() }
    images[key] = found
    imageCount += 1
  end

  found.usedAt = showCount
  return found.picture
end

-- numbers ----------------------------------------------------------------------

-- a number field's or slider's number, kept from min to max and rounded to step from min, or from 0
local function snapNumber(node, number)
  return snap(number, node.min or -math.huge, node.max or math.huge, node.step, node.min or 0)
end

-- a number as a field shows it: 14 digits keep what a user types, such as 0.1, and leave out the float's last digits
local function formatNumber(number)
  return ("%.14g"):format(number)
end

-- a number as a number field shows it while it is not typed in: with digits, at most that many after the point, without the zeros at the
-- end, so 120.0004 shows 120 with 3; typing in it shows the whole number, as formatNumber gives it
function inside.numberText(node, number)
  if not node.digits then
    return formatNumber(number)
  end

  local text = ("%." .. node.digits .. "f"):format(number)

  if node.digits > 0 then
    text = text:gsub("0+$", ""):gsub("%.$", "")
  end

  return text == "-0" and "0" or text
end

-- element constructors -------------------------------------------------------

-- every prop an element may have; one that is not here is a mistake, such as onchange for onChange
local PROPS = {}

for name in ("id style width height grow stretch padding gap align background hoverBackground border color size font tooltip tooltips keys selectable title selected "
  .. "sort ascending vertical wrap label look min max step digits smooth columns rows valid open up alpha secret disabled placeholder dialog pattern results colors lines folders count first wrapMark maxLines gutter "
  .. "slot icon fold fill unit note marquee "
  .. "anchor x y side shape wires grid minZoom maxZoom onClick onChange onSubmit onSelect onOpen onSort onToggle onLink onMenu onDrop onDragOver onDrag "
  .. "onMove"):gmatch("%S+") do
  PROPS[name] = true
end

-- the tables of elements that a panel's next show left behind, cleared, which new elements are made from, as an arena is reused each
-- frame: so each draw makes little garbage. An element lives until its panel's next show, which recycles it
-- spare.trees holds the trees made since the last show, whose rows the next show builds once it knows which are in view; a main chunk of
-- LuaJIT has at most 200 locals, which this file reaches
local spare = { nodes = {}, layouts = {}, lists = {}, trees = {} }

-- the last of a list of cleared tables, taken from it, or nil
function spare.take(list)
  local count = #list
  local taken = list[count]

  if taken then
    list[count] = nil
  end

  return taken
end

-- clears an element of a show before the last, with its children and its layout, and keeps their tables for new elements
function spare.recycle(node)
  local children, layout = node.children, node.layout

  if children then
    for i = 1, #children do
      spare.recycle(children[i])
    end

    clearTable(children)
    spare.lists[#spare.lists + 1] = children
  end

  if layout then
    clearTable(layout)
    spare.layouts[#spare.layouts + 1] = layout
  end

  clearTable(node)
  spare.nodes[#spare.nodes + 1] = node
end

-- an element is a copy of its props, so the plugin's table stays as it gave it; room for the fields that ui adds is made at once
local function element(elementType, props, children)
  local node = spare.take(spare.nodes) or newTable(0, 12)

  for name, value in pairs(props or node) do
    if not PROPS[name] then
      ecs.check(false, ("ui does not know the prop '%s' of a %s."):format(tostring(name), elementType))
    end

    node[name] = value
  end

  -- a disabled container's elements are disabled with it, so none of them takes the pointer or the keys (DESIGN 5)
  if node.disabled then
    local function disable(list)
      for _, child in ipairs(list or {}) do
        child.disabled = true
        disable(child.children)
      end
    end

    disable(children)
  end

  -- the element takes each prop of its style that it does not give itself; a style's own style comes after it, so the nearer one wins
  local style, depth = node.style, 0
  node.style = nil

  while style ~= nil do
    ecs.check(type(style) == "table" and depth < 16, "A style is a table of look props, and styles build on fewer than 16 others.")

    for name, value in pairs(style) do
      if name ~= "style" then
        if not LOOK[name] then
          ecs.check(false, ("A style gives only an element's look, not '%s'."):format(tostring(name)))
        end

        if node[name] == nil then
          node[name] = value
        end
      end
    end

    style, depth = style.style, depth + 1
  end

  node.type = elementType

  -- a child that is false is left out, so a list of children may hold `shown and ui.text(...)`; each child keeps its place in the list for its id,
  -- so the children after one that is left out keep theirs
  if children then
    node.children = spare.take(spare.lists) or {}

    for place = 1, #children do
      local child = children[place]

      if child then
        child.place = place
        node.children[#node.children + 1] = child
      end
    end
  end

  return node
end

local elements = {}

function elements.column(props, children)
  return element("column", props, children or {})
end

function elements.row(props, children)
  return element("row", props, children or {})
end

function elements.scroll(props, children)
  local node = element("scroll", props, children or {})
  ecs.check(node.id, "A scroll element needs an id, which keeps its offset.")

  if node.grow == nil then
    node.grow = 1
  end

  return node
end

-- a scroll element whose children are items to choose; children with selectable = false, such as headings, are not items. A window of
-- sections gives each section a list of its own, and Up and Down go on from one list to the next (DESIGN 5).
-- A long list gives count, its number of items, and only the items that ui.range names, from first: the others take their room without being built
function elements.list(props, children)
  local node = elements.scroll(props, children)
  -- a list's onClick gets a clicked item, not a click on the list, so the list itself is not clicked as a container with onClick is
  node.onItemClick, node.onClick = node.onClick, nil
  node.items = {}
  node.first = node.first or 1

  -- selected is the chosen item's number, or a list of the chosen ones' numbers, each highlighted; Up and Down move from the first
  local chosen = {}

  if type(node.selected) == "table" then
    for _, index in ipairs(node.selected) do
      chosen[index] = true
    end

    node.selected, node.chosenCount = node.selected[1], #node.selected
  elseif node.selected then
    chosen[node.selected] = true
  end

  -- 0, as C gives it, chooses none, as nil does, so Up and Down go on from another list's chosen item
  if node.selected and node.selected < 1 then
    node.selected = nil
  end

  local built = 0

  for _, child in ipairs(node.children) do
    if child.selectable ~= false then
      local index = node.first + built
      built += 1
      node.items[index] = child
      child.list, child.itemIndex = node, index

      -- an item of a long list keeps its id from its number, not from its place among the items built
      if node.count and child.place == nil then
        child.place = index
      end

      -- an item takes the list's whole width, so its highlight does
      if child.stretch == nil then
        child.stretch = true
      end

      child.chosen = chosen[index]

      if chosen[index] and child.background == nil then
        child.background = "selected"
      end

      if node.onSelect or node.onItemClick or node.onOpen then
        child.hoverBackground = child.hoverBackground or "hover"
      end

      if node.onItemClick or node.onOpen then
        child.onClick = child.onClick or function()
          if node.onItemClick then
            node.onItemClick(index)
          end
        end
      end
    end
  end

  -- the items not built take their room in two spaces, before and after the built ones, whose heights measure gives
  if node.count then
    node.last = node.first + built - 1

    if node.first > 1 then
      table.insert(node.children, 1, elements.space({ grow = 0 }))
      node.children[1].place, node.spaceBefore = "before", node.children[1]
    end

    if node.last < node.count then
      node.children[#node.children + 1] = elements.space({ grow = 0 })
      node.children[#node.children].place, node.spaceAfter = "after", node.children[#node.children]
    end
  else
    node.count = built
  end

  return node
end

-- a tree: a list whose items are the shown nodes, each below its parent and indented by its depth;
-- a node is { id, label, children }, and one with children, even none, has an arrow that a click opens and closes;
-- open names the open nodes by id, selected is the chosen node's id or a list of the chosen ones' ids, onSelect and onClick get a node's id,
-- and onToggle(id, open) its new state; a node's label is a text or spans, and its marks are short labels at the end of its row, such as an eye and a lock, each on or off,
-- and a click on one gives onMark(id, mark, on) its new state without choosing the node;
-- every tree builds only the rows in view and near it, as ui.range names them when its panel shows, in Lua and in C alike
function elements.tree(nodes, props)
  props = props or {}
  ecs.check(props.id, "A tree needs an id, which keeps its offset.")
  local open = props.open or {}
  local ids, parents, folders, items, depths = {}, {}, {}, {}, {}

  -- the shown nodes, in order: each node, then its children when it is open
  local function add(list, depth, parent)
    for _, item in ipairs(list) do
      local folder = item.children ~= nil
      local shown = folder and open[item.id] == true
      local index = #ids + 1
      ids[index], parents[index], folders[index] = item.id, parent, folder and (shown and "open" or "closed") or nil
      items[index], depths[index] = item, depth

      if shown then
        add(item.children, depth + 1, index)
      end
    end
  end

  add(nodes or {}, 0, nil)

  -- the row of a shown node
  local function buildRow(index)
    local item, depth = items[index], depths[index]
    local folder = item.children ~= nil
    local shown = folders[index] == "open"

    -- the arrow is a row with onClick, so a press on it toggles, and a press beside it only chooses
    local arrow = elements.space({ width = size.checkSize, grow = 0 })

    if folder then
      arrow = elements.row({ onClick = function()
        if props.onToggle then
          props.onToggle(item.id, not shown)
        end
      end }, { element("disclosure", { open = shown }) })
    end

    local cells = {
      elements.space({ width = depth * size.checkSize, grow = 0 }),
      arrow,
      elements.text(item.label or tostring(item.id), { color = item.color }),
    }

    -- the marks are rows with onClick, as the arrow is, so a press on one turns it and does not choose the node
    if item.marks and #item.marks > 0 then
      cells[#cells + 1] = elements.space({ grow = 1 })

      for _, mark in ipairs(item.marks) do
        local cell = elements.row({
          id = props.id .. ":" .. tostring(item.id) .. ":" .. tostring(mark.id),
          tooltip = mark.tooltip,
          keys = mark.keys,
          onClick = function()
            if props.onMark then
              props.onMark(item.id, mark.id, not mark.on)
            end
          end,
        }, { elements.text(mark.label, { color = mark.on and "accent" or "textDim" }) })
        -- a press on a mark keeps the list's choice, and drags nothing
        cell.keepsChoice = true
        cells[#cells + 1] = cell
      end
    end

    return elements.row({ id = props.id .. ":" .. tostring(item.id), gap = 4, padding = 2 }, cells)
  end

  -- the list works with indexes, and the tree with ids
  local listProps = shallowCopy(props)
  listProps.open, listProps.onToggle, listProps.selected, listProps.onMark = nil, nil, nil, nil
  listProps.count = #ids

  local indexOf, selected = {}, {}

  for index, id in ipairs(ids) do
    indexOf[id] = index
  end

  for _, id in ipairs(type(props.selected) == "table" and props.selected or { props.selected }) do
    selected[#selected + 1] = indexOf[id]
  end

  listProps.selected = #selected > 0 and selected or nil

  listProps.onSelect = props.onSelect and function(index, how, between)
    local betweenIds = nil

    if between then
      betweenIds = {}

      for i, other in ipairs(between) do
        betweenIds[i] = ids[other]
      end
    end

    props.onSelect(ids[index], how, betweenIds)
  end

  listProps.onClick = props.onClick and function(index)
    props.onClick(ids[index])
  end

  listProps.onOpen = props.onOpen and function(index)
    props.onOpen(ids[index])
  end

  listProps.onMenu = props.onMenu and function(index, x, y)
    props.onMenu(index and ids[index], x, y)
  end

  listProps.onDrag = props.onDrag and function(index)
    return props.onDrag(ids[index])
  end

  listProps.onDrop = props.onDrop and function(index, where, dataType, value)
    props.onDrop(index and ids[index], where, dataType, value)
  end

  listProps.onDragOver = props.onDragOver and function(index, where, dataType, value)
    return props.onDragOver(index and ids[index], where, dataType, value)
  end

  -- the rows are built when the panel shows, for the shown nodes that ui.range names then: the list stands in for them until then
  local node = elements.list(listProps, {})
  local treeInfo = { ids = ids, parents = parents, folders = folders, onToggle = props.onToggle }
  node.tree, node.dropInto = treeInfo, true
  spare.trees[#spare.trees + 1] = {
    node = node,
    id = props.id,
    count = #ids,
    fill = function(first, last)
      local rows = {}

      for index = first, last do
        rows[#rows + 1] = buildRow(index)
      end

      listProps.first = first
      local built = elements.list(listProps, rows)
      clearTable(node)

      for key, value in pairs(built) do
        node[key] = value
      end

      -- the rows are items of the list that stands in the tree
      for _, item in pairs(node.items) do
        item.list = node
      end

      -- data dropped on the middle of a node goes into it
      node.tree, node.dropInto = treeInfo, true
    end,
  }
  return node
end

-- a table: a header of its columns' titles over a list of its rows, whose cells line up below the titles;
-- a column is { id, title, width }, and a row is a table of the cells' values by column id; a column is as wide as its widest cell unless it gives a width;
-- selected is the chosen row's number, onSelect and onClick get a row's number, and a click on a title gives the column's id to onSort;
-- sort names the column the rows are sorted by, which shows an arrow, up with ascending = true; a title's id is the table's id, ":title:" and the column's id
function elements.table(columns, rows, props)
  props = props or {}
  ecs.check(props.id, "A table needs an id, which keeps its offset.")
  columns, rows = columns or {}, rows or {}
  local font, textSize = fontOf(props), props.size or fontSize()
  local widths = {}

  local function title(column)
    return tostring(column.title or column.id)
  end

  for i, column in ipairs(columns) do
    local widest = measureText(font, title(column), textSize) + (props.sort == column.id and size.checkSize or 0)

    for _, values in ipairs(rows) do
      widest = math.max(widest, measureText(font, tostring(values[column.id] or ""), textSize))
    end

    widths[i] = column.width or widest + 2 * size.paddingX
  end

  -- a cell is a row of a column's width, with room before its text; a title cell is clicked to sort
  local function cells(values)
    local list = {}

    for i, column in ipairs(columns) do
      local children = {
        elements.space({ width = size.paddingX, grow = 0 }),
        elements.text(values and tostring(values[column.id] or "") or title(column), { grow = 1, size = props.size, font = props.font, color = not values and "textDim" or nil }),
      }

      if not values and props.sort == column.id then
        children[3] = element("disclosure", { open = not props.ascending, up = props.ascending == true })
      end

      list[i] = elements.row({ id = not values and props.id .. ":title:" .. tostring(column.id) or nil, width = widths[i], onClick = not values and props.onSort and function()
        props.onSort(column.id)
      end or nil }, children)
    end

    return list
  end

  local items = {}

  for i, values in ipairs(rows) do
    items[i] = elements.row({ id = props.id .. ":" .. i, padding = 2 }, cells(values))
  end

  -- the list scrolls its rows below the header, and takes the room the table has
  local list = elements.list({ id = props.id, grow = 1, selected = props.selected, onSelect = props.onSelect, onClick = props.onClick, onOpen = props.onOpen, onMenu = props.onMenu, onDrag = props.onDrag, onDrop = props.onDrop, onDragOver = props.onDragOver }, items)
  local header = elements.row({ id = props.id .. ":header", padding = 2, background = "tabRow", stretch = true }, cells(nil))
  return elements.column({ width = props.width, height = props.height, grow = props.grow, stretch = props.stretch, border = props.border }, { header, list })
end

-- a section: a box that folds, in the theme's card colour (DESIGN 5). Its heading is an arrow, an icon and its title, and the children with
-- slot = "heading" at its right, such as a lock or a menu's button; the other children show under it while it is open. With open, the panel
-- keeps whether it is open, and onChange(open) gets the new state, as a toggle's does; without, ui keeps it by the section's id in the panel's
-- saved state, open at first. fold = false makes a box with a heading that does not fold
function elements.section(title, props, children)
  props = props or {}
  local columnProps = shallowCopy(props)
  columnProps.open, columnProps.onChange, columnProps.icon, columnProps.fold = nil, nil, nil, nil
  local node = element("column", columnProps, {})
  local boxed = node.background == nil and node.border == nil

  for name, value in pairs(styles.section) do
    if node[name] == nil then
      node[name] = value
    end
  end

  node.section = { open = props.open, onChange = props.onChange, fold = props.fold ~= false, boxed = boxed }
  local heading, body = {}, {}

  for place = 1, #(children or {}) do
    local child = children[place]

    if child then
      child.place = place + 1
      local into = child.slot == "heading" and heading or body
      into[#into + 1] = child
    end
  end

  local parts = { node.section.fold and element("disclosure", { open = props.open ~= false }) or false }

  if props.icon then
    parts[#parts + 1] = elements.icon(props.icon, { color = "accent" })
  end

  parts[#parts + 1] = elements.text(type(title) == "table" and title or tostring(title or ""), { style = styles.heading, grow = 1 })

  for _, child in ipairs(heading) do
    parts[#parts + 1] = child
  end

  node.children[1] = elements.row({ id = node.id and node.id .. ":heading" or nil, gap = 4, align = "center", selectable = false, stretch = true }, parts)
  node.children[1].place = 1

  for _, child in ipairs(body) do
    node.children[#node.children + 1] = child
  end

  return node
end

-- opens or closes each section before a show: one whose panel keeps it is as its open says, and one that ui keeps is as the panel's saved
-- state says, open at first; a closed section shows only its heading, and a click on the heading turns it. A section of ui's look inside
-- another is framed, not filled, as the one around it has the same colour (DESIGN 5)
-- folds the sections, and marks a scroll element inside another, such as a list in a section of a scrolled window, which shows its whole
-- content, as the outer one scrolls it (DESIGN 5)
function inside.foldSections(node, state, panel, inSection, inScroll)
  local section = node.section

  if node.type == "scroll" then
    node.nested = inScroll
  end

  if section and inSection and section.boxed then
    node.background, node.border = nil, "frame"
  end

  if section then
    local kept = section.open == nil
    local open = not section.fold or (kept and state.folds[node.id] ~= false) or (not kept and section.open ~= false)
    local heading = node.children[1]
    heading.children[1] = heading.children[1] and heading.children[1].type == "disclosure" and element("disclosure", { open = open }) or heading.children[1]

    if section.fold then
      heading.hoverBackground = heading.hoverBackground or "hover"
      heading.onClick = function()
        if kept then
          -- a closed section is kept as false, and an open one, as at first, is not kept
          if open then
            state.folds[node.id] = false
          else
            state.folds[node.id] = nil
          end

          panel:redraw()
        elseif section.onChange then
          section.onChange(not open)
        end
      end
    end

    if not open then
      for i = #node.children, 2, -1 do
        node.children[i] = nil
      end
    end
  end

  for _, child in ipairs(node.children or {}) do
    inside.foldSections(child, state, panel, inSection or section ~= nil, inScroll or node.type == "scroll")
  end
end

-- a colour, "#RRGGBB" or "#RRGGBBAA": a swatch, which a click opens in a picker; onChange(color) gets the colour that a press
-- in the picker ends on, with its alpha only when alpha = true. An empty text shows an empty swatch, as values that differ show
function elements.color(value, props)
  local node = element("color", props)
  node.value = tostring(value or "")
  return node
end

-- A board shows blocks at their places, which its view moves and zooms, and wires between their pins (DESIGN 5). The plugin keeps the
-- places, the wires and which blocks are chosen, and gives them at each show: selected is the chosen block's id or a list of the chosen
-- ones' ids, as a tree's. The board does not move its blocks: a drag gives the new places to onMove at the release
function elements.board(props, blocks)
  local node = element("board", props, blocks or {})
  ecs.check(node.id, "A board needs an id, which keeps its view.")

  if node.grow == nil then
    node.grow = 1
  end

  for _, block in ipairs(node.children) do
    ecs.check(block.type == "block", "A board holds blocks, which ui.block makes.")
  end

  return node
end

-- a block of a board: a title bar, and its children below it at x, y of the board
function elements.block(props, children)
  local node = element("block", props, {})
  ecs.check(node.id and type(node.x) == "number" and type(node.y) == "number", "A block needs an id, and its place on the board as x and y.")
  node.background, node.border = node.background or "overlay", node.border or "frame"
  -- the title's row, with the children of slot = "title", such as a small button, at its end, as a section's heading holds those of "heading"
  local title, body = { elements.text(node.title or "", { grow = 1 }) }, {}

  for _, child in ipairs(children or {}) do
    if type(child) == "table" and child.slot == "title" then
      title[#title + 1] = child
    else
      body[#body + 1] = child
    end
  end

  node.children[1] = elements.row({ id = node.id .. ":title", padding = size.paddingY, gap = size.paddingY, align = "center", background = node.color or "tabRow" }, title)
  node.children[2] = elements.column({ id = node.id .. ":body", padding = node.padding or styles.item.padding, gap = node.gap or styles.item.padding / 2 }, body)
  node.padding, node.gap = nil, nil
  return node
end

-- a pin of a block, where wires leave and arrive: an element placed anywhere in the block, which drags as other elements do (DESIGN 5)
function elements.pin(id, props)
  local node = element("pin", props, nil)
  node.id = id
  ecs.check(id ~= nil, "A pin needs an id, which wires name.")
  ecs.check(node.side == nil or node.side == "in" or node.side == "out", "A pin's side is \"in\" or \"out\".")
  ecs.check(node.shape == nil or node.shape == "dot" or node.shape == "triangle", "A pin's shape is \"dot\" or \"triangle\".")
  return node
end

function elements.separator(props)
  return element("separator", props)
end

-- bars of numbers from the left; a value that is a list stacks its parts, each in its colour
function elements.graph(values, props)
  ecs.check(type(values) == "table", "A graph takes a list of values: numbers, or lists of numbers that stack.")
  local node = element("graph", props)
  node.values = values
  node.colors = node.colors or { "accent" }
  node.lines = node.lines or {}
  ecs.check(type(node.colors) == "table" and #node.colors > 0, "A graph's colors is a list of colours, one for each part of a bar.")
  return node
end

-- a span of a text: a text, a table of its text and its style, or a picture a line high, an icon or an image, given as its element or
-- as a table with its icon's name or its image's path; a picture's text is empty
function inside.span(span)
  if type(span) ~= "table" then
    return { text = tostring(span) }
  elseif span.type == "icon" then
    return { text = "", icon = span.name, color = span.color }
  elseif span.type == "image" then
    return { text = "", image = span.path }
  end

  ecs.check(span.icon == nil or inside.icons[span.icon] ~= nil, ("'%s' is not an icon: %s."):format(tostring(span.icon), inside.iconNames()))
  return setmetatable({ text = (span.icon or span.image) and "" or tostring(span.text or "") }, { __index = span })
end

-- a label: a text, or a list of spans, as a text takes, so it can hold icons and images beside its words
-- a text, or a list of spans; text keeps the plain text either way
function elements.text(text, props)
  local node = element("text", props)

  if type(text) == "table" then
    local plain = {}
    node.spans = {}

    for i, span in ipairs(text) do
      node.spans[i] = inside.span(span)
      plain[i] = node.spans[i].text
    end

    node.text = table.concat(plain)
  else
    node.text = tostring(text)
  end

  -- a text with maxLines wraps, and shows at most that many lines
  ecs.check(node.maxLines == nil or (type(node.maxLines) == "number" and node.maxLines >= 1), "A text's maxLines is a number of lines, 1 or more.")

  if node.maxLines then
    node.maxLines, node.wrap = math.floor(node.maxLines), true
  end

  -- a wrapMark is drawn where spans break, and a gutter before them, so a plain text that has one is one span
  if (node.wrapMark or node.gutter) and not node.spans then
    node.spans = { { text = node.text } }
  end

  return node
end

-- a button whose label is a text, or a list of spans, as a text takes
function elements.button(label, props)
  local node = element("button", props)

  if type(label) == "table" then
    node.spans = elements.text(label).spans
    local plain = {}

    for i, span in ipairs(node.spans) do
      plain[i] = span.text
    end

    node.label = table.concat(plain)
  else
    node.label = tostring(label)
  end

  return node
end

-- on or off: a check box, or a switch with look = "switch"
function elements.toggle(on, props)
  local node = element("toggle", props)
  node.on = on == true
  return node
end

-- a number between min and max, 0 and 1 if missing, which a drag changes; step rounds it
-- onChange gets each value of a drag, with true second, and onSubmit the one that its release ends on; Left and Right give theirs to both,
-- with false second
function elements.slider(value, props)
  local node = element("slider", props)
  node.min, node.max = node.min or 0, node.max or 1
  node.value = clamp(tonumber(value) or node.min, node.min, node.max)
  return node
end

-- a curve: points, each { x = , y = , blend = , slope = }, from x 0 at its left to 1 at its right, and y from min at its bottom to max at its
-- top, 0 and 1 if missing. Lines divide its field into columns equal parts across and rows up, 4 each if missing. A point's blend is the way to the next point, "smooth", "linear" or "steps"; without one, smooth makes it
-- "smooth", else "linear". Its slope is the slope of a smooth way at it, automatic without one. A press on a point drags it, and on the empty
-- part adds a point there and drags it; a double click on a point, or Delete after a press on it, takes it away. The chosen point shows a
-- handle on its smooth sides, whose drag gives it a slope, and a right click on a point opens its menu. The first and the last points stay
-- at x 0 and 1. onChange gets the points at each change, with true second while a drag gives them, and onSubmit those that an edit ends on
function elements.curve(points, props)
  local node = element("curve", props)
  ecs.check(node.id, "A curve needs an id, which keeps its drag.")
  node.min, node.max = node.min or 0, node.max or 1
  node.columns, node.rows = node.columns or 4, node.rows or 4
  ecs.check(type(node.columns) == "number" and node.columns >= 1 and node.columns % 1 == 0, "A curve's columns is a whole number, 1 or more.")
  ecs.check(type(node.rows) == "number" and node.rows >= 1 and node.rows % 1 == 0, "A curve's rows is a whole number, 1 or more.")
  node.points = inside.curvePoints(points, node)
  return node
end

-- a colour ramp: stops, each { position = , color = }, from position 0 at its left to 1 at its right, each colour a text as a colour
-- element's, "#RRGGBB" or "#RRGGBBAA"; a bar of the colours, smooth between the stops, or with look = "steps" each stop's colour held to the
-- next, and a marker under the bar for each stop. A press on the bar adds a stop there, in the colour that the bar shows, and drags it; a
-- press on a marker chooses it and drags it; a marker dragged down off the bar, or Delete after it is chosen, takes the stop away, while two
-- stay. The plugin keeps which stop is chosen, as selected, its number, which onSelect gets at a press, so it shows that stop's colour and
-- place beside the ramp. onChange gets the stops at each change, with true second while a drag gives them, and onSubmit those that an edit
-- ends on (DESIGN 5)
function elements.gradient(stops, props)
  local node = element("gradient", props)
  ecs.check(node.id, "A gradient needs an id, which keeps its drag.")
  node.stops = inside.gradientStops(stops)
  return node
end

-- one of a few choices, side by side, or of a list of them in a popup
-- selected is the chosen one's number, from 1, and onChange gets the number of the one the user chooses, when it is another
local function choiceElement(elementType, selected, choices, props)
  local node = element(elementType, props)
  local onChange = node.onChange
  node.choices = choices or {}
  node.value, node.selected = node.choices[selected], nil

  -- a selector's or tabs' tooltips and keys may be lists, one for each choice, which its tooltip shows over that choice
  ecs.check(node.tooltips == nil or (type(node.tooltips) == "table" and elementType == "selector"), "A selector's or tabs' tooltips are a list of texts, one for each choice.")
  ecs.check(type(node.keys) ~= "table" or elementType == "selector", "A dropdown's keys are a text.")

  -- a selector's or tabs' choice is a label: a text, or a list of spans, which a node of its own lays out and draws as a button's, with
  -- the element's font, size and colour; a dropdown's choices are texts
  for i, choice in ipairs(node.choices) do
    if type(choice) == "table" then
      ecs.check(elementType == "selector", "A dropdown's choices are texts.")
      node.labels = node.labels or {}
      node.labels[i] = { spans = elements.text(choice).spans, font = node.font, size = node.size, layout = {} }
    end
  end

  -- a dropdown's popup calls it after the panel's next show recycled the element, so it keeps the choices, not the element
  local kept = node.choices

  node.onChange = onChange and function(choice)
    for i, each in ipairs(kept) do
      if each == choice then
        onChange(i)
        return
      end
    end
  end

  return node
end

function elements.selector(selected, choices, props)
  return choiceElement("selector", selected, choices, props)
end

-- tabs: a selector whose choices are headers of their natural widths from the left, with a line under the chosen one;
-- the panel shows below them what the chosen tab holds
function elements.tabs(selected, choices, props)
  local node = elements.selector(selected, choices, props)
  node.look = "tabs"
  return node
end

-- one of a list of choices, which a click opens in a popup
function elements.dropdown(selected, choices, props)
  return choiceElement("dropdown", selected, choices, props)
end

function elements.field(text, props)
  local node = element("field", props)
  node.text = tostring(text or "")
  ecs.check(node.id, "A field needs an id, which keeps what is typed.")
  return node
end

-- the number that a number field's text gives: a number, or a sum of numbers such as 32*4 or (10+2)/3, which Lua works out with
-- nothing else in reach; nil for any other text
local function readNumber(text)
  local number = tonumber(text)

  if number == nil and text:find("^[%d%.%s%+%-%*/%%%^%(%)eE]+$") then
    local chunk = load("return " .. text, "=number", "t", {})
    local ok, result = false, nil

    if chunk then
      ok, result = pcall(chunk)
    end

    if ok and type(result) == "number" and result == result and result ~= math.huge and result ~= -math.huge then
      number = result
    end
  end

  return number
end

-- a field for a number, kept from min to max if they are given and rounded to step if it is given; onChange gets the number at each edit
-- that is a number or a sum, and onSubmit at Return; Up and Down change it by step, or by 1, and give it to both. A drag sideways gives
-- onChange each number with true second, so a tool can show a value that is dragged and wait for the typed one's Return
function elements.number(value, props)
  local node = elements.field("", props)
  local onChange, onSubmit = node.onChange, node.onSubmit
  node.isNumber = true
  -- a number shows at most 3 digits after the point, unless the panel says otherwise, at the field's left as every field's text (DESIGN 5)
  node.digits = node.digits or 3
  ecs.check(node.digits == nil or (type(node.digits) == "number" and node.digits >= 0 and node.digits <= 14 and node.digits % 1 == 0),
    "A number's digits are a whole number from 0 to 14.")
  node.value = snapNumber(node, tonumber(value) or 0)
  node.text = formatNumber(node.value)

  node.onChange = function(text, dragging)
    local number = readNumber(text)

    if number ~= nil and onChange and snapNumber(node, number) ~= node.value then
      onChange(snapNumber(node, number), dragging == true)
    end
  end

  -- a text that is not a number keeps the field typing
  node.onSubmit = function(text)
    local number = readNumber(text)

    if number == nil then
      return false
    end

    if onSubmit then
      onSubmit(snapNumber(node, number))
    end
  end

  return node
end

-- a field for the path of a file, with a button that opens the system's file dialog; dialog is "openFile", "saveFile" or "openFolder", and pattern
-- the extensions the dialog shows, such as "ttf;otf"; location is where the dialog starts, a folder or a file, else at the field's path; the
-- chosen path goes to onChange and onSubmit, as if it were typed and Return pressed
function elements.path(text, props)
  props = props or {}
  ecs.check(props.id, "A path needs an id, which keeps what is typed.")
  local rowProps, fieldProps = { id = props.id .. ":path", gap = 4 }, { grow = 1 }

  -- the row takes the place the path has in its parent, and the field the rest of its props
  for name, value in pairs(props) do
    if name == "width" or name == "grow" or name == "stretch" or name == "slot" then
      rowProps[name] = value
    elseif name ~= "dialog" and name ~= "pattern" and name ~= "location" then
      fieldProps[name] = value
    end
  end

  local browse = elements.button("…", { id = props.id .. ":browse", tooltip = "Choose with the file dialog", onClick = function()
    local filters = props.pattern and { { name = props.pattern, pattern = props.pattern } } or nil
    local location = props.location or (text ~= nil and text ~= "" and text) or nil
    local ok, message = ecs.dialog.show({ type = props.dialog or "openFile", filters = filters, location = location }, function(files)
      if files and files[1] and files[1] ~= text and props.onChange then
        props.onChange(files[1])
      end

      if files and files[1] and props.onSubmit then
        props.onSubmit(files[1])
      end
    end)

    if not ok then
      ecs.log.warn(message or "Cannot show the file dialog.")
    end
  end })

  local node = elements.row(rowProps, { elements.field(text, fieldProps), browse })
  node.isPath = true
  return node
end

-- a field that narrows what a view shows, with a button that clears it while it holds a text; onChange gets the query at each edit, and
-- ui.matches tells the view which texts match it. Ctrl+F in the panel gives it the keys, and Escape clears it before taking them away.
-- results names the list that shows what matches, which Up and Down choose in while the search has the keys
function elements.search(query, props)
  props = props or {}
  local id = props.id or "search"
  query = tostring(query or "")
  local rowProps = { id = id .. ":search", gap = 4 }
  local fieldProps = { id = id, grow = 1, placeholder = "Search", tooltip = "Shows only what holds each word typed", keys = "Ctrl+F" }

  -- the row takes the place the search has in its parent, and the field the rest of its props
  for name, value in pairs(props) do
    if name == "width" or name == "grow" or name == "stretch" then
      rowProps[name] = value
    elseif name ~= "id" then
      fieldProps[name] = value
    end
  end

  fieldProps.placeholder ..= " (Ctrl+F)"
  local field = elements.field(query, fieldProps)
  field.isSearch = true
  local children = { field }

  if query ~= "" then
    children[2] = elements.button("\u{00D7}", { id = id .. ":clear", tooltip = "Clear the search", keys = "Escape", onClick = function()
      if props.onChange then
        props.onChange("")
      end

      if props.onSubmit then
        props.onSubmit("")
      end
    end })
  end

  return elements.row(rowProps, children)
end

function elements.key(combination, props)
  local node = element("key", props)
  node.text = tostring(combination or "")
  ecs.check(node.id, "A key element needs an id.")
  return node
end

function elements.image(source, props)
  local node = element("image", props)

  -- a path is read from its file; anything else is an image of draw, which the plugin made
  if type(source) == "string" then
    node.path = source
  else
    ecs.check(source ~= nil, "An image element needs a path or an image of draw.")
    node.picture = source
  end

  return node
end

-- a small picture, a line of text high, in its colour: one of the icons registered, ui's own, such as an eye, a padlock or a tool's mark,
-- or another plugin's (DESIGN 5)
function elements.icon(name, props)
  ecs.check(inside.icons[name] ~= nil, ("'%s' is not an icon: %s."):format(tostring(name), inside.iconNames()))
  local node = element("icon", props)
  node.name = name
  return node
end

-- a property: a label and its controls on one row (DESIGN 5). The row is split at a fixed share, the label's part on the left, two fifths,
-- and the controls' part on the right, so the controls of every property start at one place, whatever the labels. A field, a number, a
-- path, a dropdown and a slider grow to fill the controls' part, sharing it when there are several; a check box, a colour or a button keeps
-- its width, at the part's right when nothing grows. A child with slot = "start", such as a lock, stands before the label, in the label's
-- part, and one with slot = "end", such as a reset, after the controls, taking its room from them. A label too long for its part is cut;
-- the tooltip is the label's, such as what the property means. A note, such as a setting's description, is a dimmed line under the row,
-- which wraps: the property is then a column of the two, which takes the id, the padding and the background
function elements.property(label, props, children)
  props = props or {}
  local rowProps = shallowCopy(props)
  rowProps.tooltip, rowProps.note = nil, nil

  if props.note then
    rowProps.id, rowProps.padding, rowProps.background, rowProps.hoverBackground, rowProps.border = nil, nil, nil, nil, nil
  end

  rowProps.gap = rowProps.gap or 6
  rowProps.align = rowProps.align or "center"

  if rowProps.stretch == nil then
    rowProps.stretch = true
  end

  local gap = rowProps.gap
  local left = element("row", { width = 0, grow = 2, gap = gap, align = "center" }, {})
  local right = element("row", { width = 0, grow = 3, gap = gap, align = "center" }, {})
  local node = element("row", rowProps, { left, right })
  local middle, finish, grows = {}, {}, false
  local count = #(children or {})

  for place = 1, count do
    local child = children[place]

    if child then
      child.place = place

      if child.slot == "start" then
        left.children[#left.children + 1] = child
      else
        local into = child.slot == "end" and finish or middle

        if into == middle and child.grow == nil and child.width == nil
          and (child.type == "field" or child.type == "dropdown" or child.type == "slider" or child.isPath) then
          child.grow = 1
        end

        grows = grows or (into == middle and child.grow ~= nil and child.grow ~= 0 and child.grow ~= false)
        into[#into + 1] = child
      end
    end
  end

  local text = elements.text(type(label) == "table" and label or tostring(label or ""), { tooltip = props.tooltip, maxLines = 1, width = 0, grow = 1 })
  text.place = count + 1
  left.children[#left.children + 1] = text

  -- with nothing that grows, the controls stand at the part's right
  if not grows then
    local space = elements.space()
    space.place = count + 2
    right.children[#right.children + 1] = space
  end

  for _, child in ipairs(middle) do
    right.children[#right.children + 1] = child
  end

  for _, child in ipairs(finish) do
    right.children[#right.children + 1] = child
  end

  if props.note then
    return element("column", { id = props.id, padding = props.padding, background = props.background, hoverBackground = props.hoverBackground,
      border = props.border, gap = 2, stretch = true, grow = props.grow }, { node, elements.text(props.note, { style = styles.note, wrap = true }) })
  end

  return node
end

-- a notice's kinds: the icon it shows, and the colour of its icon and its text
inside.NOTICES = {
  info = { icon = "info", color = "textDim", text = "text" },
  done = { icon = "done", color = "accent", text = "text" },
  warning = { icon = "warning", color = "warning", text = "warning" },
  error = { icon = "error", color = "error", text = "error" },
}

-- a notice: a line of a kind, info, done, warning or error, with the kind's icon and colour, and its children, such as buttons that act on
-- it, at its right (DESIGN 5)
function elements.notice(kind, text, props, children)
  local look = inside.NOTICES[kind]
  ecs.check(look ~= nil, ("'%s' is not a notice's kind: info, done, warning or error."):format(tostring(kind)))
  props = props or {}
  local rowProps = shallowCopy(props)
  rowProps.gap = rowProps.gap or 6
  rowProps.align = rowProps.align or "start"

  if rowProps.stretch == nil then
    rowProps.stretch = true
  end

  local count = #(children or {})
  local node = element("row", rowProps, {})
  local icon = elements.icon(look.icon, { color = look.color })
  local words = elements.text(type(text) == "table" and text or tostring(text or ""), { color = look.text, wrap = true, grow = 1 })
  icon.place, words.place = count + 1, count + 2
  node.children[1], node.children[2] = icon, words

  for place = 1, count do
    local child = children[place]

    if child then
      child.place = place
      node.children[#node.children + 1] = child
    end
  end

  return node
end

function elements.space(props)
  local node = element("space", props)

  if node.grow == nil then
    node.grow = 1
  end

  return node
end

-- layout ---------------------------------------------------------------------
-- Layout keeps its results in each node's layout table: its natural size, its rectangle in the surface, and what was measured to draw it.
-- The node's own fields stay the props it was described with.

local CONTAINERS = { column = true, row = true, scroll = true, block = true }

-- elements that take the whole width of a column when nothing says otherwise
local WIDE = { field = true, key = true, dropdown = true, selector = true, slider = true, separator = true, graph = true, curve = true, gradient = true }

-- the axis of a container: true for a row
local function horizontal(node)
  return node.type == "row"
end

local function paddingOf(node)
  return node.padding or 0
end

-- whether an element takes the whole cross size of its parent when nothing says otherwise:
-- containers always, separators always, and wide elements across a column
local function stretches(node, row)
  if node.stretch ~= nil then
    return node.stretch
  end

  return CONTAINERS[node.type] or node.type == "board" or node.type == "separator" or (not row and WIDE[node.type])
end

-- the widths of a selector's choices
local function choiceWidths(node, font, textSize)
  local widths = {}

  for i, choice in ipairs(node.choices) do
    local label = node.labels and node.labels[i]

    -- a label of spans is as wide as its line, so a choice of an icon alone is a square with padding beside it
    if label then
      label.layout.spanLines = layoutSpans(label, textSize, nil)
      widths[i] = label.layout.spanLines[1].width + 2 * size.paddingX
    else
      widths[i] = measureText(font, tostring(choice), textSize) + 2 * size.paddingX
    end
  end

  return widths
end

local measure, measureRowWidths

-- what ui keeps of a list between shows: the height of each item when it was last shown, by its number, with their sum and count, and the
-- height and gap of the list's view
local function listKept(state, id)
  local kept = state.lists[id]

  if not kept then
    kept = { heights = {}, known = 0, total = 0, view = 0, gap = 0 }
    state.lists[id] = kept
  end

  return kept
end

-- an item's height as it was last shown, or else the average of those shown, or else a line of text with room around it
local function itemHeight(kept, index)
  return kept.heights[index] or (kept.known > 0 and kept.total / kept.known) or (lineHeight(fontOf({}), fontSize()) + 2 * size.paddingY)
end

local function keepItemHeight(kept, index, height)
  local old = kept.heights[index]
  kept.known, kept.total = kept.known + (old and 0 or 1), kept.total - (old or 0) + height
  kept.heights[index] = height
end

-- the top of an item in its list's content, and its height, from the heights the list keeps
local function itemSpan(kept, index, padding)
  local top = padding

  for i = 1, index - 1 do
    top = top + itemHeight(kept, i) + kept.gap
  end

  return top, itemHeight(kept, index)
end

-- the lines of a row with wrap = true: each line takes the children that fit its width after the ones before, and a child wider than the width
-- has a line of its own; each line is { first, last, height }, and the row is as wide as its widest line
local function measureWrapped(node, state, rowRoom)
  local gap = node.gap or 0
  local lines, widest, height = {}, 0, 0
  local line = nil

  for i, child in ipairs(node.children) do
    local childWidth, childHeight = measure(child, state, nil)

    if line and line.width + gap + childWidth > rowRoom then
      line = nil
    end

    if not line then
      line = { first = i, width = -gap, height = 0 }
      lines[#lines + 1] = line
    end

    line.last, line.width, line.height = i, line.width + gap + childWidth, math.max(line.height, childHeight)
  end

  for i, each in ipairs(lines) do
    widest, height = math.max(widest, each.width), height + each.height + (i > 1 and gap or 0)
  end

  node.layout.lines = lines
  return widest, height
end

-- the width that an element's children, or its wrapped text, take: its own; but an element of width 0 that grows starts from no width, and its
-- share of a row is the room it is measured in again (measureRowWidths)
local function innerWidthOf(node, room)
  local grows = node.grow == true or (node.grow or 0) > 0
  return (node.width == 0 and grows and room) or node.width or room
end

-- the size of a container's children, along and across its direction
local function measureChildren(node, state, room)
  local along, across = 0, 0
  local width = innerWidthOf(node, room)

  -- a row with wrap = true in a column breaks its children into lines at the column's width
  if horizontal(node) and node.wrap and width then
    return measureWrapped(node, state, width - 2 * paddingOf(node))
  end

  -- a column's children may take its width less its padding, and a scroll element's less its scroll bar too; a row's take what they need
  local inner = nil

  if not horizontal(node) and width then
    inner = width - 2 * paddingOf(node) - (node.type == "scroll" and size.scrollbarWidth + 4 or 0)
  end

  for _, child in ipairs(node.children) do
    local childWidth, childHeight = measure(child, state, inner)

    if horizontal(node) then
      along, across = along + childWidth, math.max(across, childHeight)
    else
      along, across = along + childHeight, math.max(across, childWidth)
    end
  end

  -- an image with fill = true is as wide as the column's room, or, in a column without one, such as a block's, as its widest child, itself
  -- too, so it is never narrower than its picture there; it is as tall as its picture's shape gives
  if not horizontal(node) then
    local widest = inner or across

    for _, child in ipairs(node.children) do
      local fitted = child.layout

      if child.type == "image" and child.fill and widest and widest > 0 and not child.width and not child.height then
        local height = fitted.naturalWidth > 0 and widest * fitted.naturalHeight / fitted.naturalWidth or widest
        along = along - fitted.naturalHeight + height
        fitted.naturalWidth, fitted.naturalHeight = widest, height
        across = math.max(across, widest)
      end
    end

    -- a child that holds a fill image deeper, such as a block's body, is measured again at the column's width once that is known, so its
    -- image fills the whole column, and not only the child's other children
    local target = inner or across

    for _, child in ipairs(node.children) do
      if child.layout.fills and stretches(child, false) and not child.width and child.layout.naturalWidth < target then
        local before = child.layout.naturalHeight
        local _, height = measure(child, state, target)
        along = along - before + height
      end
    end
  end

  -- the column or row says that it holds a fill image, for the column around it
  for _, child in ipairs(node.children) do
    if (child.type == "image" and child.fill) or child.layout.fills then
      node.layout.fills = true
      break
    end
  end

  local gaps = math.max(0, #node.children - 1) * (node.gap or 0)
  local rowRoom = horizontal(node) and width and width - 2 * paddingOf(node) - gaps

  if rowRoom then
    along, across = measureRowWidths(node, state, rowRoom, along)
  end

  return along + gaps, across
end

-- the children of a row whose width is known get the widths that arrange gives them, and their wrapped text breaks at those widths:
-- the children that can be narrower, wrapped text and columns, share what the others leave when the row's children need more than its width,
-- each taking no more than it needs; then the growing ones among them get their part of what is left, as arrange shares it
function measureRowWidths(node, state, rowRoom, along)
  local fixed, open, widths = 0, {}, {}

  for _, child in ipairs(node.children) do
    if child.width == 0 and (child.grow == true or (child.grow or 0) > 0) then
      -- it starts from no width, and is measured again at its share
      widths[child] = 0
    elseif not child.width and ((child.type == "text" and child.wrap) or (CONTAINERS[child.type] and not horizontal(child))) then
      open[#open + 1] = child
      widths[child] = child.layout.naturalWidth
    else
      fixed += child.layout.naturalWidth
    end
  end

  if along > rowRoom then
    local left = rowRoom - fixed
    local narrowed = true

    -- a child that needs less than an even share keeps what it needs, and the others share the rest
    while narrowed and #open > 0 do
      narrowed = false

      for i = #open, 1, -1 do
        if open[i].layout.naturalWidth <= left / #open then
          left -= open[i].layout.naturalWidth
          table.remove(open, i)
          narrowed = true
        end
      end
    end

    for _, child in ipairs(open) do
      widths[child] = math.max(left / #open, 1)
    end
  end

  local used, grows = 0, 0

  for _, child in ipairs(node.children) do
    used += (widths[child] or child.layout.naturalWidth)
    grows += (child.grow == true and 1 or child.grow or 0)
  end

  local across = 0
  along = 0

  for _, child in ipairs(node.children) do
    local width = widths[child]
    local grow = child.grow == true and 1 or child.grow or 0

    if width and grows > 0 and grow > 0 and rowRoom > used then
      width += (rowRoom - used) * grow / grows
    end

    if width and width ~= child.layout.naturalWidth then
      measure(child, state, width)
    end

    along, across = along + child.layout.naturalWidth, math.max(across, child.layout.naturalHeight)
  end

  return along, across
end

-- the first count of a text's lines, as a text with maxLines shows them, at most width wide: a text's last line ends with an ellipsis, and a
-- last line of spans keeps in cut where its runs end, and is as wide as they are with the ellipsis that inside.runs draws after them. The
-- lines are shared, so the shown ones are kept on them by count, and no one changes them
function inside.cutLines(lines, count, font, textSize, width)
  if #lines <= count then
    return lines
  end

  lines.cuts = lines.cuts or {}
  local shown = lines.cuts[count]

  if shown == nil then
    shown = table.move(lines, 1, count, 1, {})
    local last = shown[count]

    if type(last) == "string" then
      shown[count] = ellipsize(font, (last:gsub("%s+$", "")), textSize, width or math.huge, true)
    else
      local dots = measureText(font, "…", textSize)
      shown[count] = { runs = last.runs, width = math.min(last.width + dots, width or math.huge), wrapped = last.wrapped, cut = last.width }
    end

    lines.cuts[count] = shown
  end

  return shown
end

-- the size an element needs, without growing, which it keeps in its layout; containers measure their children first
-- room is the width a column gives its children, which text that wraps breaks at; nil in a row
function measure(node, state, room)
  local layout = node.layout

  -- a row measures a child again at its width; measured at the same room, the child keeps what it measured, and its subtree is not measured again
  if layout and layout.measured and layout.room == room then
    return layout.naturalWidth, layout.naturalHeight
  elseif layout then
    clearTable(layout)
  else
    layout = spare.take(spare.layouts) or {}
    node.layout = layout
  end

  local textSize = node.size or fontSize()
  local font = fontOf(node)
  local line = lineHeight(font, textSize)
  local boxed = line + 2 * size.paddingY
  local width, height

  if node.type == "text" and node.spans then
    -- spans that wrap break at the room that their text is given, as a plain text's do, a width of 0 that grows being the room
    layout.spanLines = layoutSpans(node, textSize, node.wrap and innerWidthOf(node, room) or nil)

    if node.maxLines then
      layout.spanLines = inside.cutLines(layout.spanLines, node.maxLines, font, textSize, node.wrap and innerWidthOf(node, room) or nil)
    end

    width, height = 0, #layout.spanLines * line

    for _, spanLine in ipairs(layout.spanLines) do
      width = math.max(width, spanLine.width)
    end
  elseif node.type == "text" and node.wrap and innerWidthOf(node, room) then
    layout.lines, width = wrapKept(font, node.text, textSize, innerWidthOf(node, room))

    -- a text with maxLines shows its first lines, and is as wide as the widest of them
    if node.maxLines and #layout.lines > node.maxLines then
      layout.lines, width = inside.cutLines(layout.lines, node.maxLines, font, textSize, innerWidthOf(node, room)), 0

      for _, text in ipairs(layout.lines) do
        width = math.max(width, measureText(font, text, textSize))
      end
    end

    height = #layout.lines * line
  elseif node.type == "text" and node.text:find("\n") then
    -- a text of many lines without wrap keeps its own lines, each cut with an ellipsis when it is drawn
    layout.lines = {}
    width = 0

    for text in (node.text .. "\n"):gmatch("(.-)\n") do
      layout.lines[#layout.lines + 1] = text
    end

    layout.lines = node.maxLines and inside.cutLines(layout.lines, node.maxLines, font, textSize, room) or layout.lines

    for _, text in ipairs(layout.lines) do
      width = math.max(width, measureText(font, text, textSize))
    end

    height = #layout.lines * line
  elseif node.type == "text" then
    width, height = measureText(font, node.text, textSize), line
  elseif node.type == "button" and node.spans then
    layout.spanLines = layoutSpans(node, textSize, nil)
    width, height = layout.spanLines[1].width + 2 * size.paddingX, boxed
  elseif node.type == "button" then
    width, height = measureText(font, node.label, textSize) + 2 * size.paddingX, boxed
  elseif node.type == "color" then
    width, height = 2 * boxed, boxed
  elseif node.type == "dropdown" then
    local widest = 0

    for _, choice in ipairs(node.choices) do
      widest = math.max(widest, measureText(font, tostring(choice), textSize))
    end

    width, height = widest + 3 * size.paddingX + line / 2, boxed
  elseif node.type == "selector" then
    width, height = 0, boxed

    for _, choiceWidth in ipairs(choiceWidths(node, font, textSize)) do
      width += choiceWidth
    end
  elseif node.type == "toggle" then
    local box = node.look == "switch" and 2 * size.checkSize or size.checkSize
    width, height = box, math.max(size.checkSize, line)

    if node.label then
      width = width + size.paddingX + measureText(font, node.label, textSize)
    end
  elseif node.type == "slider" then
    width, height = size.fieldWidth, math.max(size.checkSize, line)
  elseif node.type == "curve" then
    width, height = size.fieldWidth, inside.CURVE.height
  elseif node.type == "gradient" then
    width, height = size.fieldWidth, inside.GRADIENT.bar + inside.GRADIENT.marker + 2
  elseif TAKES_TYPING[node.type] then
    width, height = node.isNumber and size.numberWidth or size.fieldWidth, boxed
  elseif node.type == "image" then
    -- an image of draw, or the image of a file's path
    layout.picture = node.picture or loadImageCached(node.path, state.scale)
    width, height = 0, 0

    if layout.picture then
      width, height = draw.imageSize(layout.picture)
      width, height = width / state.scale, height / state.scale
    end
  elseif node.type == "separator" then
    width, height = 1, 1
  elseif node.type == "graph" then
    width, height = 0, GRAPH_HEIGHT
  elseif node.type == "space" then
    width, height = 0, 0
  elseif node.type == "icon" then
    width, height = line, line
  elseif node.type == "disclosure" then
    width, height = size.checkSize, line
  elseif node.type == "pin" then
    width, height = size.checkSize, size.checkSize
  elseif node.type == "board" then
    -- each block is as large as it needs, at any place; the board shows a part of them, so it needs little room
    for _, block in ipairs(node.children) do
      measure(block, state, nil)
    end

    width, height = 0, 0
  else
    -- the spaces of a long list's items that are not built are as tall as those items were when they were last shown
    local kept = node.items and listKept(state, node.id)

    if kept then
      kept.gap = node.gap or 0

      if node.spaceBefore or node.spaceAfter then
        state.longLists = state.longLists or {}
        state.longLists[#state.longLists + 1] = node
      end

      if node.spaceBefore then
        node.spaceBefore.height = itemSpan(kept, node.first, 0) - kept.gap
      end

      if node.spaceAfter then
        local top, height = itemSpan(kept, node.count, 0)
        node.spaceAfter.height = top + height - itemSpan(kept, node.last + 1, 0)
      end
    end

    local along, across = measureChildren(node, state, room)

    for index, item in pairs(kept and node.items or {}) do
      keepItemHeight(kept, index, item.layout.naturalHeight)
    end

    if kept and (node.anchor == "start" or node.anchor == "end") then
      state.anchored[node] = true
    end
    local padding = paddingOf(node)
    width, height = across + 2 * padding, along + 2 * padding

    if horizontal(node) then
      width, height = along + 2 * padding, across + 2 * padding
    end

    -- a scroll element shows a part of its content, so it needs little room; one inside another shows it whole
    if node.type == "scroll" then
      layout.contentHeight = height
      height = node.nested and height or 0
    end
  end

  layout.naturalWidth = node.width or width
  layout.naturalHeight = node.height or height
  layout.measured, layout.room = true, room
  return layout.naturalWidth, layout.naturalHeight
end

local arrangeLine

-- places an element and its children in a rectangle; measure ran first
-- a scroll element's content moves up by its offset, which is kept from 0 to as far as the content goes
local function arrange(node, x, y, width, height, state)
  local layout = node.layout
  layout.x, layout.y, layout.width, layout.height = x, y, width, height

  if node.type == "board" then
    return board.arrange(node, state)
  end

  if not CONTAINERS[node.type] then
    return
  end

  local padding = paddingOf(node)
  local innerX, innerY = x + padding, y + padding
  local innerWidth, innerHeight = width - 2 * padding, height - 2 * padding
  local gap = node.gap or 0
  local row = horizontal(node)

  -- the content of a scroll element is as tall as it needs, and moves up by the offset
  if node.type == "scroll" then
    layout.offset = clamp(state.scroll[node.id] or 0, 0, math.max(0, layout.contentHeight - height))

    if layout.contentHeight > height then
      innerWidth = innerWidth - size.scrollbarWidth - 4
    end

    innerY -= layout.offset
    innerHeight = math.max(layout.contentHeight - 2 * padding, innerHeight)
  end

  -- a wrapped row places each of its lines as a row of its own, below the line before
  if node.layout.lines then
    local lineY = innerY

    for _, line in ipairs(node.layout.lines) do
      arrangeLine(node, line, innerX, lineY, innerWidth, state)
      lineY = lineY + line.height + gap
    end

    return
  end

  -- the main axis: the natural sizes, then the room that is left, shared by the growing children
  local used, grows = 0, 0

  for i, child in ipairs(node.children) do
    used = used + (row and child.layout.naturalWidth or child.layout.naturalHeight) + (i > 1 and gap or 0)
    grows += (child.grow == true and 1 or child.grow or 0)
  end

  local room = (row and innerWidth or innerHeight) - used
  local along = row and innerX or innerY

  for _, child in ipairs(node.children) do
    local grow = child.grow == true and 1 or child.grow or 0
    local childSize = row and child.layout.naturalWidth or child.layout.naturalHeight

    if grows > 0 and grow > 0 and node.type ~= "scroll" then
      childSize = math.max(0, childSize + room * grow / grows)
    end

    -- the cross axis: the whole room, or the natural size aligned in it; an element without a fixed size across is no larger than the room,
    -- so a text that does not fit is cut with an ellipsis rather than drawn over its neighbours
    local crossRoom = row and innerHeight or innerWidth
    local cross = row and child.layout.naturalHeight or child.layout.naturalWidth
    local crossAt = row and innerY or innerX
    local fixed = row and child.height or not row and child.width

    if stretches(child, row) and not fixed then
      cross = crossRoom
    else
      if not fixed then
        cross = math.min(cross, math.max(0, crossRoom))
      end

      local align = node.align or (row and "center" or "start")
      crossAt += (align == "center" and (crossRoom - cross) / 2 or align == "end" and crossRoom - cross or 0)
    end

    -- a separator stands up in a row, and lies across a column, unless its vertical prop says otherwise
    if child.vertical == nil then
      child.layout.vertical = row
    else
      child.layout.vertical = child.vertical
    end

    if row then
      arrange(child, along, crossAt, childSize, cross, state)
    else
      arrange(child, crossAt, along, cross, childSize, state)
    end

    along = along + childSize + gap
  end
end

-- places the children of one line of a wrapped row, from its left: the room the line leaves is shared by its growing children, and each child
-- is aligned in the line's height by the row's align
function arrangeLine(node, line, x, y, width, state)
  local gap, grows = node.gap or 0, 0

  for i = line.first, line.last do
    local grow = node.children[i].grow
    grows += (grow == true and 1 or grow or 0)
  end

  local room, along = width - line.width, x

  for i = line.first, line.last do
    local child = node.children[i]
    local grow = child.grow == true and 1 or child.grow or 0
    local childWidth = child.layout.naturalWidth + (grows > 0 and room > 0 and room * grow / grows or 0)
    local cross, crossAt = child.layout.naturalHeight, y

    if stretches(child, true) and not child.height then
      cross = line.height
    else
      local align = node.align or "center"
      crossAt = y + (align == "center" and (line.height - cross) / 2 or align == "end" and line.height - cross or 0)
    end

    child.layout.vertical = child.vertical == nil or child.vertical
    arrange(child, along, crossAt, childWidth, cross, state)
    along = along + childWidth + gap
  end
end

-- drawing --------------------------------------------------------------------

local function contains(node, x, y)
  local box = node.layout

  -- a block and what it holds are placed on their board, whose view moves and zooms them
  if box.board then
    x, y = board.point(box.board, x, y)
  end

  return x >= box.x and x < box.x + box.width and y >= box.y and y < box.y + box.height
end

-- whether a scroll element's content is taller than it, so it scrolls
local function overflows(node)
  return node.layout.contentHeight > node.layout.height
end

-- the top and the length of a scroll element's thumb, along its height
local function thumb(node)
  local box = node.layout
  local length = math.max(math.min(size.thumbMin, box.height), box.height * box.height / box.contentHeight)
  local travel = box.contentHeight - box.height
  local start = travel > 0 and (box.height - length) * box.offset / travel or 0
  return box.y + start, length
end

-- the first and the last byte positions of the selection of the edited field, or nil when nothing is selected; last is the position after it
local function selection(state)
  if state.anchor and state.anchor ~= state.cursorPosition then
    return math.min(state.anchor, state.cursorPosition), math.max(state.anchor, state.cursorPosition)
  end
end

-- the left edges and widths of a selector's choices, shared out over its width
local function choiceRects(node)
  local widths = choiceWidths(node, fontOf(node), node.size or fontSize())
  local total = 0

  for _, width in ipairs(widths) do
    total += width
  end

  local rects, x = {}, node.layout.x

  for i, width in ipairs(widths) do
    local shared = node.look == "tabs" and width or total > 0 and width * node.layout.width / total or 0
    rects[i] = { x = x, width = shared }
    x += shared
  end

  return rects
end

-- the slider's value at a position across it
local function sliderValue(node, x)
  local box = node.layout
  local radius = size.checkSize / 2
  local travel = box.width - 2 * radius
  local progress = travel > 0 and clamp((x - box.x - radius) / travel, 0, 1) or 0
  return snapNumber(node, node.min + progress * (node.max - node.min))
end

-- what a field shows of a text: a secret's is a dot for each character, so its widths and its cursor's places are the dots'
function inside.shown(node, text)
  return node.secret and (text:gsub("[^\128-\191][\128-\191]*", "•")) or text
end

-- the text an edited field shows, where it starts, and the width before the cursor: the text moves left when the cursor would leave the field,
-- so the cursor stays in view
local function fieldText(node, state)
  local font, textSize = fontOf(node), node.size or fontSize()
  local room = node.layout.width - 2 * size.paddingX
  local before = measureText(font, inside.shown(node, state.typed:sub(1, state.cursorPosition - 1)), textSize)
  local textX = node.layout.x + size.paddingX - (before > room and before - room or 0)
  return textX, before
end

-- the rectangle of an edited field's cursor, in layout units
local function cursorRect(node, state)
  local line = lineHeight(fontOf(node), node.size or fontSize())
  local textX, before = fieldText(node, state)
  return { x = textX + before, y = node.layout.y + (node.layout.height - line) / 2, width = 2, height = line }
end

-- a small triangle that points down, centred on a point
local function arrow(surface, x, y, half, color)
  triangle(surface, x - half, y - half / 2, x + half, y - half / 2, x, y + half / 2, color)
end

-- draws a choice's label of spans in its rectangle, in the middle and cut at its padding, as a button's label is drawn
function inside.choiceLabel(node, index, rect, surface, state, color)
  local label = node.labels[index]
  local box = label.layout
  box.x, box.y, box.width, box.height = rect.x, node.layout.y, rect.width, node.layout.height
  label.color = color
  inside.clip(surface, rect.x + size.paddingX, box.y, rect.width - 2 * size.paddingX, box.height, inside.label, label, state)
end

local function paintSelector(node, surface, state, hover)
  local box = node.layout
  local font, textSize = fontOf(node), node.size or fontSize()
  local textY = box.y + (box.height - lineHeight(font, textSize)) / 2

  draw.rounded(surface, box.x, box.y, box.width, box.height, size.radius, "button")

  for i, rect in ipairs(choiceRects(node)) do
    local choice = node.choices[i]
    local over = hover and (state.pointerX or 0) >= rect.x and (state.pointerX or 0) < rect.x + rect.width

    if choice == node.value or over then
      draw.rounded(surface, rect.x, box.y, rect.width, box.height, size.radius, choice == node.value and "selected" or "buttonHover")
    end

    if node.labels and node.labels[i] then
      inside.choiceLabel(node, i, rect, surface, state, node.color)
    else
      local shown = ellipsize(font, tostring(choice), textSize, rect.width - 2 * size.paddingX)
      local width = measureText(font, shown, textSize)
      draw.text(surface, font, shown, rect.x + (rect.width - width) / 2, textY, textSize, node.color or "text")
    end
  end
end

-- what paintTabs clips: a line under the whole row, and a thicker one in the accent colour under the chosen tab
function inside.tabs()
  local node, surface, state = inside.arguments()
  local box = node.layout
  local font, textSize = fontOf(node), node.size or fontSize()
  local textY = box.y + (box.height - lineHeight(font, textSize)) / 2
  local hover = state.hover == node
  draw.fill(surface, box.x, box.y + box.height - 1, box.width, 1, "frame")

  for i, rect in ipairs(choiceRects(node)) do
    local choice = node.choices[i]
    local over = hover and (state.pointerX or 0) >= rect.x and (state.pointerX or 0) < rect.x + rect.width

    if over and choice ~= node.value then
      draw.rounded(surface, rect.x, box.y, rect.width, box.height - 1, size.radius, "hover")
    end

    if choice == node.value then
      draw.fill(surface, rect.x, box.y + box.height - 3, rect.width, 3, "accent")
    end

    local color = choice == node.value and (node.color or "text") or "textDim"

    if node.labels and node.labels[i] then
      inside.choiceLabel(node, i, rect, surface, state, color)
    else
      local shown = ellipsize(font, tostring(choice), textSize, rect.width - 2 * size.paddingX)
      draw.text(surface, font, shown, rect.x + size.paddingX, textY, textSize, color)
    end
  end
end

-- tabs past the element's width are cut at its edge
local function paintTabs(node, surface, state)
  local box = node.layout
  inside.clip(surface, box.x, box.y, box.width, box.height, inside.tabs, node, state)
end

local function paintToggle(node, surface, hover)
  local box = node.layout
  local font, textSize = fontOf(node), node.size or fontSize()
  local check = size.checkSize
  local checkY = box.y + (box.height - check) / 2
  local labelX = box.x + check

  if node.look == "switch" then
    draw.rounded(surface, box.x, checkY, 2 * check, check, check / 2, node.on and "accent" or "field")
    draw.roundedOutline(surface, box.x, checkY, 2 * check, check, check / 2, 1, hover and "accent" or "frame")
    draw.circle(surface, box.x + (node.on and check or 0) + check / 2, checkY + check / 2, check / 2 - 3, 0, "text")
    labelX = box.x + 2 * check
  else
    draw.rounded(surface, box.x, checkY, check, check, size.radius, node.on and "accent" or "field")
    draw.roundedOutline(surface, box.x, checkY, check, check, size.radius, 1, hover and "accent" or "frame")

    -- a check mark, in the colour of the box when off, so it reads on the accent in both themes; it is triangles, which a show records
    if node.on then
      local half = math.max(0.75, check / 16)
      local x1, y1 = box.x + check * 0.22, checkY + check * 0.5
      local x2, y2 = box.x + check * 0.42, checkY + check * 0.72
      local x3, y3 = box.x + check * 0.8, checkY + check * 0.28

      -- each stroke is two triangles, offset by half its thickness across it
      local length = math.sqrt((x2 - x1) ^ 2 + (y2 - y1) ^ 2)
      local nx, ny = -(y2 - y1) / length * half, (x2 - x1) / length * half
      triangle(surface, x1 + nx, y1 + ny, x2 + nx, y2 + ny, x2 - nx, y2 - ny, "field")
      triangle(surface, x1 + nx, y1 + ny, x2 - nx, y2 - ny, x1 - nx, y1 - ny, "field")
      length = math.sqrt((x3 - x2) ^ 2 + (y3 - y2) ^ 2)
      nx, ny = -(y3 - y2) / length * half, (x3 - x2) / length * half
      triangle(surface, x2 + nx, y2 + ny, x3 + nx, y3 + ny, x3 - nx, y3 - ny, "field")
      triangle(surface, x2 + nx, y2 + ny, x3 - nx, y3 - ny, x2 - nx, y2 - ny, "field")
    end
  end

  if node.label then
    local textY = box.y + (box.height - lineHeight(font, textSize)) / 2
    draw.text(surface, font, ellipsize(font, node.label, textSize, box.x + box.width - labelX - size.paddingX), labelX + size.paddingX, textY, textSize, node.color or "text")
  end
end

-- what paintTyped clips: the edited one's text, selection and cursor, a key element's request for a key, or the text or placeholder
function inside.typed()
  local node, surface, state = inside.arguments()
  local box = node.layout
  local font, textSize = fontOf(node), node.size or fontSize()
  local line = lineHeight(font, textSize)
  local textY = box.y + (box.height - line) / 2
  local editing = state.editing == node.id
  local room = box.width - 2 * size.paddingX

  if editing and node.type == "field" then
    local textX, before = fieldText(node, state)
    local first, last = selection(state)

    if first then
      local left = textX + measureText(font, inside.shown(node, state.typed:sub(1, first - 1)), textSize)
      draw.fill(surface, left, textY, textX + measureText(font, inside.shown(node, state.typed:sub(1, last - 1)), textSize) - left, line, "selected")
    end

    draw.text(surface, font, inside.shown(node, state.typed), textX, textY, textSize, node.color or "text")
    draw.fill(surface, textX + before, textY, 2, line, "accent")
  elseif editing then
    draw.text(surface, font, "Press a key", box.x + size.paddingX, textY, textSize, "textDim")
  else
    -- a dragged number shows the number the drag gives, before the panel has taken it
    local drag = state.numberDrag
    local shown = drag and drag.id == node.id and drag.shown and inside.numberText(node, drag.shown) or node.isNumber and inside.numberText(node, node.value) or node.text
    -- an empty field shows its placeholder, dimmed, until it is typed in
    if shown == "" and node.placeholder then
      draw.text(surface, font, ellipsize(font, tostring(node.placeholder), textSize, room), box.x + size.paddingX, textY, textSize, "textDim")
    else
      -- a number's unit, dimmed, at the field's right end, and the number before it
      local unitWidth = 0

      if node.unit then
        unitWidth = measureText(font, node.unit, textSize) + size.paddingX / 2
        draw.text(surface, font, node.unit, box.x + box.width - size.paddingX - unitWidth + size.paddingX / 2, textY, textSize, "textDim")
      end

      -- with align "end", the text that is not typed in stands at the field's right
      local text = ellipsize(font, inside.shown(node, shown), textSize, room - unitWidth)
      local x = node.align == "end" and box.x + box.width - size.paddingX - unitWidth - measureText(font, text, textSize) or box.x + size.paddingX
      draw.text(surface, font, text, x, textY, textSize, node.color or "text")
    end
  end
end

-- a field or a key element; the edited one shows what is typed, its selection and its cursor, and a key element asks for a key
local function paintTyped(node, surface, state)
  local box = node.layout
  local editing = state.editing == node.id
  draw.rounded(surface, box.x, box.y, box.width, box.height, size.radius, "field")

  inside.clip(surface, box.x + 1, box.y + 1, box.width - 2, box.height - 2, inside.typed, node, state)

  -- a number field marks a typed text that is not a number
  local valid = node.valid ~= false and not (editing and node.isNumber and readNumber(state.typed) == nil)
  draw.roundedOutline(surface, box.x, box.y, box.width, box.height, size.radius, 1, not valid and "error" or editing and "accent" or "frame")
end

-- down when open, right when closed, and up with up
-- the sum of a graph's value: a number, or the parts of a stacked bar
local function graphTotal(value)
  if type(value) == "number" then
    return value
  end

  local total = 0

  for _, part in ipairs(value) do
    total += part
  end

  return total
end

-- a graph's bars fill its width, the oldest value on the left, each part stacked on the one before it in its colour; a line across it marks each
-- of its lines' values; what goes above the top of its scale is cut there
local function paintGraph(node, surface)
  local box, values = node.layout, node.values
  local top = node.max

  if not top then
    top = 0

    for _, value in ipairs(values) do
      top = math.max(top, graphTotal(value))
    end
  end

  if top <= 0 or #values == 0 then
    return
  end

  local bar, bottom = box.width / #values, box.y + box.height

  for i, value in ipairs(values) do
    local x, height = box.x + (i - 1) * bar, 0

    for j, part in ipairs(type(value) == "number" and { value } or value) do
      local partHeight = math.min(part / top * box.height, box.height - height)

      if partHeight > 0 then
        draw.fill(surface, x, bottom - height - partHeight, bar, partHeight, node.colors[(j - 1) % #node.colors + 1])
        height += partHeight
      end
    end
  end

  for _, line in ipairs(node.lines) do
    if line.value >= 0 and line.value <= top then
      draw.fill(surface, box.x, bottom - line.value / top * box.height, box.width, 1, line.color or "textDim")
    end
  end
end

-- icons: grids of characters registered by name, ui's own and other plugins' alike (DESIGN 5). Each is drawn as an image of one colour, a
-- whole number of pixels a cell, on whole pixels, so its edges stay sharp, and kept for the next draw. The main chunk is at
-- Lua's 200 locals, so the registry is a field of inside and draw.icon is a function of ui's draw
do
  -- each icon by its name: side, the cells across and down, and cells, 1 for a covered cell and 0 for an empty one, row after row
  inside.icons = {}

  -- the images made, by the icon's name, its side in pixels and its colour; they are dropped together when there are too many, or when an
  -- icon is registered again, and made again as they are drawn
  local made, madeCount = {}, 0
  local MADE = 512

  -- reads a grid: a row a line, '#' a covered cell and '.' an empty one; spaces and tabs are left out, so the rows can be indented; gives
  -- nil and why when it is not a square of 4 to 64 cells a side
  local function readIcon(rows)
    local cells, side, count = {}, nil, 0

    for line in rows:gsub("[ \t\r]", ""):gmatch("[^\n]+") do
      count = count + 1

      if line:find("[^#.]") then
        return nil, ("row %d has a character other than # and ."):format(count)
      end

      side = side or #line

      if #line ~= side then
        return nil, ("row %d has %d cells, not %d as the first"):format(count, #line, side)
      end

      for i = 1, side do
        local cell = line:byte(i)
        cells[#cells + 1] = cell == 35 and 1 or 0
      end
    end

    if not side or count ~= side or side < 4 or side > 64 then
      return nil, ("it has %d rows of %d cells, not a square of 4 to 64"):format(count, side or 0)
    end

    return { side = side, cells = cells }
  end

  -- an SVG icon: its text, and the side of its square, from its width or else its viewBox, which image's decode scales from (DESIGN 5)
  local function readSvgIcon(text)
    local tag = text:match("<svg[^>]*>")
    local x, y, w, h = (tag or ""):match('viewBox="%s*([%d.%-]+)[%s,]+([%d.%-]+)[%s,]+([%d.]+)[%s,]+([%d.]+)%s*"')
    if not tag or not w then
      return nil, "an SVG icon needs a viewBox"
    end

    if tonumber(w) ~= tonumber(h) or tonumber(w) <= 0 then
      return nil, ("its viewBox is %s by %s, not a square"):format(w, h)
    end

    local width = tonumber(tag:match('%swidth="([%d.]+)"') or w)
    return { svg = text, side = width, x = tonumber(x), y = tonumber(y) }
  end

  -- registers an icon, or replaces the one of its name, as a plugin that reloads does
  function inside.registerIcon(name, rows)
    ecs.check(type(name) == "string" and name ~= "", "An icon needs a name.")
    ecs.check(type(rows) == "string", ("The icon '%s' needs its rows as a text."):format(name))
    local icon, message
    if rows:match("^%s*<svg") then
      icon, message = readSvgIcon(rows)
    else
      icon, message = readIcon(rows)
    end
    ecs.check(icon ~= nil, ("The icon '%s' cannot be read: %s."):format(name, message))
    inside.icons[name] = icon
    clearTable(made)
    madeCount = 0
  end

  -- the names of the icons, for a misuse's message
  function inside.iconNames()
    local names = {}

    for name in pairs(inside.icons) do
      names[#names + 1] = name
    end

    table.sort(names)
    return table.concat(names, ", ")
  end

  -- the pixels of an SVG icon of pixels a side, in a colour of #RRGGBB and its alpha: currentColor is the colour, and the alpha a group's
  -- opacity around it all, which image's decode draws smooth at the scale that makes it pixels a side
  local function svgImage(icon, pixels, hex, alpha)
    local text = icon.svg:gsub("currentColor", hex)

    if alpha < 255 then
      text = text:gsub("(<svg[^>]*>)", ('%%1<g opacity="%.3f">'):format(alpha / 255), 1):gsub("</svg>%s*$", "</g></svg>")
    end

    return image.decode(text, pixels / icon.side)
  end

  -- the pixels of an icon of pixels a side, in a colour of #RRGGBB and its alpha: each pixel takes the cell under its middle, so it is
  -- covered or empty, and a side that is a whole number of cells' pixels gives every cell the same square
  local function iconImage(icon, pixels, red, green, blue, alpha)
    local side, cells = icon.side, icon.cells
    local bytes = ffi.new("uint8_t[?]", pixels * pixels * 4)
    local step = side / pixels

    for py = 0, pixels - 1 do
      local top, bottom = py * step, (py + 1) * step

      for px = 0, pixels - 1 do
        local cx, cy = math.min(side - 1, math.floor((px + 0.5) * step)), math.min(side - 1, math.floor((top + bottom) / 2))
        local covered = cells[cy * side + cx + 1]

        -- ARGB in the native byte order, which is little-endian on every platform OpenECS builds for
        local at = (py * pixels + px) * 4
        bytes[at], bytes[at + 1], bytes[at + 2] = blue, green, red
        bytes[at + 3] = covered * alpha
      end
    end

    return drawn.newImage(pixels, pixels, ffi.string(bytes, pixels * pixels * 4))
  end

  -- an icon by its name, in a square of side s whose top left is at x, y; a name that is not registered draws nothing. An SVG icon fills
  -- the square's whole pixels, at any scale. A grid takes the most pixels that are a whole number of them a cell and fit, centred on whole
  -- pixels, so every cell is a sharp square; a square smaller than the grid takes a pixel for each cell that its middle falls on
  function draw.icon(surface, name, x, y, s, color)
    local icon = inside.icons[name]
    local zoom = board.view and board.view.zoom or 1
    local scale = (surface.scale or 1) * zoom
    local room = math.floor(s * scale + 0.5)

    if not icon or room < 1 then
      return
    end

    local pixels = (icon.svg or room < icon.side) and room or icon.side * math.floor(room / icon.side)
    local shown = pixels / scale
    x, y = x + (s - shown) / 2, y + (s - shown) / 2

    -- on whole pixels of the surface, where no board's view moves it
    if zoom == 1 then
      local unit = surface.scale or 1
      x, y = math.floor(x * unit + 0.5) / unit, math.floor(y * unit + 0.5) / unit
    end

    -- a theme colour's name is looked up, as draw looks it up, and a disabled element's is faded
    local hex = draw.disabled.color(color)

    if type(hex) == "string" and hex:sub(1, 1) ~= "#" then
      hex = ecs.setting.get("ecs.color" .. hex:sub(1, 1):upper() .. hex:sub(2))
    end

    if type(hex) ~= "string" or not hex:match("^#%x%x%x%x%x%x") then
      hex = "#FFFFFF"
    end

    local key = name .. "@" .. pixels .. hex
    local picture = made[key]

    if not picture then
      if madeCount >= MADE then
        clearTable(made)
        madeCount = 0
      end

      local alpha = #hex >= 9 and tonumber(hex:sub(8, 9), 16) or 255
      if icon.svg then
        picture = svgImage(icon, pixels, hex:sub(1, 7), alpha)
      else
        picture = iconImage(icon, pixels, tonumber(hex:sub(2, 3), 16), tonumber(hex:sub(4, 5), 16), tonumber(hex:sub(6, 7), 16), alpha)
      end
      made[key], madeCount = picture or false, madeCount + 1
    end

    if picture then
      draw.image(surface, picture, x, y, shown, shown)
    end
  end
end

-- ui's own icons, from the file beside this one, registered as another plugin's are
for name, rows in pairs(dofile(ecs.plugin.folder .. "icons.lua")) do
  inside.registerIcon(name, rows)
end

local function paintDisclosure(node, surface)
  local box = node.layout
  local half, x, y = size.checkSize / 4, box.x + box.width / 2, box.y + box.height / 2

  if node.up then
    triangle(surface, x - half, y + half / 2, x + half, y + half / 2, x, y - half / 2, "textDim")
  elseif node.left then
    triangle(surface, x + half / 2, y - half, x + half / 2, y + half, x - half / 2, y, "textDim")
  elseif node.open then
    arrow(surface, x, y, half, "textDim")
  else
    triangle(surface, x - half / 2, y - half, x - half / 2, y + half, x + half / 2, y, "textDim")
  end
end

local paint

-- what paintScroll clips: the children in view
function inside.scroll()
  local node, surface, state = inside.arguments()
  local box = node.layout
  local outer = recordScroll
  recordScroll = recording and { id = node.id, outer = outer }

  for _, child in ipairs(node.children) do
    if child.layout.y + child.layout.height > box.y and child.layout.y < box.y + box.height then
      paint(child, surface, state)
    end
  end

  if type(node.marquee) == "table" and (node.marquee.width or 0) > 0 and (node.marquee.height or 0) > 0 then
    local accent = ecs.setting.get("ecs.colorAccent")
    local fill = type(accent) == "string" and accent:match("^#%x%x%x%x%x%x") and (accent:sub(1, 7) .. "33") or "#88C0D033"
    draw.fill(surface, node.marquee.x, node.marquee.y, node.marquee.width, node.marquee.height, fill)
    draw.outline(surface, node.marquee.x, node.marquee.y, node.marquee.width, node.marquee.height, 1, "accent")
  end

  recordScroll = outer
end

-- the children of a scroll element draw inside it only, and its scroll bar over them
local function paintScroll(node, surface, state)
  local box = node.layout
  inside.clip(surface, box.x, box.y, box.width, box.height, inside.scroll, node, state)

  if overflows(node) then
    -- no track: a pill in the bar's width, as editors draw it
    local start, length = thumb(node)
    local x = box.x + box.width - size.scrollbarWidth
    local width = size.scrollbarWidth - 2
    local over = state.hover == node and (state.pointerX or 0) >= x
    local color = state.dragging == node.id and "accent" or over and "buttonHover" or "button"
    draw.rounded(surface, x + 1, start + 1, width, length - 2, width / 2, color)
  end
end

-- the spans of a text that have a link, in their order; Tab stops at each
local function linkSpans(node)
  local spans, seen = {}, {}

  for _, spanLine in ipairs(node.layout.spanLines or {}) do
    for _, run in ipairs(spanLine.runs) do
      local span = node.spans[run.index]

      if span.link and not seen[span] then
        seen[span] = true
        spans[#spans + 1] = span
      end
    end
  end

  return spans
end

-- what a text of spans clips: its runs, line after line
function inside.spans()
  local node, surface = inside.arguments()
  inside.runs(node, surface, node.layout.x, node.layout.y)
end

-- what a button whose label is spans clips: its label in the middle, or from its padding when it is wider
function inside.label()
  local node, surface = inside.arguments()
  local box = node.layout
  local line = lineHeight(fontOf(node), node.size or fontSize())
  local x = box.x + math.max(size.paddingX, (box.width - box.spanLines[1].width) / 2)
  inside.runs(node, surface, x, box.y + (box.height - line) / 2)
end

-- the runs of a text of spans, or of a button's label, from x, y: words, and icons and images a line high
function inside.runs(node, surface, x, y)
  local textSize = node.size or fontSize()
  local line = lineHeight(fontOf(node), textSize)

  for i, spanLine in ipairs(node.layout.spanLines) do
    -- the first line starts with the text's gutter, dimmed, and a line after a break with its wrapMark: at the gutter's end when it has
    -- one, so the mark stands where the gutter's text would
    if i == 1 and node.gutter then
      draw.text(surface, fontOf(node), node.gutter, x, y, textSize, "textDim")
    elseif spanLine.wrapped then
      local markX = node.gutter and math.max(0, measureText(fontOf(node), node.gutter, textSize) - measureText(fontOf(node), node.wrapMark, textSize)) or 0
      draw.text(surface, fontOf(node), node.wrapMark, x + markX, y + (i - 1) * line, textSize, "textDim")
    end

    -- the last line that a text with maxLines shows of more ends with an ellipsis: its runs stop where one still fits, and a word that
    -- crosses there is cut with it
    local stop = spanLine.cut and math.min(spanLine.cut, node.layout.width - measureText(fontOf(node), "…", textSize))
    local dotsX = spanLine.cut

    for _, run in ipairs(spanLine.runs) do
      local span = node.spans[run.index]
      local color = span.color or (span.link and "accent") or node.color or "text"
      local runX, runY = x + run.x, y + (i - 1) * line

      if stop and run.x + run.width > stop then
        if not run.picture and run.x < stop then
          draw.text(surface, spanFont(node, span), ellipsize(spanFont(node, span), (run.text:gsub("%s+$", "")), textSize, node.layout.width - run.x, true), runX, runY,
            textSize, color)
          dotsX = nil
        else
          dotsX = math.min(dotsX, run.x)
        end

        break
      elseif span.icon then
        draw.icon(surface, span.icon, runX, runY, run.width, color)
      elseif span.image then
        local picture = loadImageCached(span.image, textScale)

        if picture then
          local imageWidth, imageHeight = draw.imageSize(picture)
          local fit = math.min(run.width / imageWidth, line / imageHeight)
          draw.image(surface, picture, runX + (run.width - imageWidth * fit) / 2, runY + (line - imageHeight * fit) / 2, imageWidth * fit, imageHeight * fit)
        end
      else
        draw.text(surface, spanFont(node, span), run.text, runX, runY, textSize, color)
      end
    end

    if dotsX then
      draw.text(surface, fontOf(node), "…", x + dotsX, y + (i - 1) * line, textSize, node.color or "text")
    end
  end
end

-- the corners of an element's background, border and ring: those of controls, but an element as wide as its surface, such as a bar or a view's
-- root, meets the panel's edges and stays square; a popup's are round, as its window is see-through
local function cornerOf(node, state)
  return (state.root and node.layout.width >= state.root.layout.width and not state.popup) and 0 or size.radius
end

-- a colour's text read as red, green, blue and alpha from 0 to 255, or nil for a text that is not "#RRGGBB" or "#RRGGBBAA"
local function readColor(text)
  local hex = type(text) == "string" and (text:match("^#(%x%x%x%x%x%x%x%x)$") or text:match("^#(%x%x%x%x%x%x)$"))

  if not hex then
    return nil
  end

  return tonumber(hex:sub(1, 2), 16), tonumber(hex:sub(3, 4), 16), tonumber(hex:sub(5, 6), 16), #hex == 8 and tonumber(hex:sub(7, 8), 16) or 255
end

-- draws an element and its children; it reads the interaction state, and changes none of it
function paint(node, surface, state)
  if node.disabled then
    draw.disabled.depth += 1
  end

  local box = node.layout
  local font, textSize = fontOf(node), node.size or fontSize()
  local line = lineHeight(font, textSize)
  local textY = box.y + (box.height - line) / 2
  local hover = state.hover == node
  local pressed = state.pressed == node
  local clickable = pressed and (node.hoverBackground ~= nil or node.onClick ~= nil or node.itemIndex ~= nil)
  local background = clickable and ((node.chosen or node.background == "selected") and "accent" or "selected")
    or (hover and node.hoverBackground)
    or node.background

  local corner = cornerOf(node, state)

  if background then
    draw.rounded(surface, box.x, box.y, box.width, box.height, corner, background)
  end

  if node.border then
    draw.roundedOutline(surface, box.x, box.y, box.width, box.height, corner, 1, node.border)
  end

  -- the element that Tab gave the keys shows a ring, which fields and key elements show as their outline; a list shows it on its chosen item
  if state.showRing and state.keyTarget == node.id and node.type == "text" and box.spanLines then
    -- a text shows it on the link that Tab stopped at
    local span = linkSpans(node)[state.keyLink or 1]

    for i, spanLine in ipairs(box.spanLines) do
      for _, run in ipairs(spanLine.runs) do
        if node.spans[run.index] == span then
          draw.roundedOutline(surface, box.x + run.x - 1, box.y + (i - 1) * line - 1, run.width + 2, line + 2, size.radius, 1, "accent")
        end
      end
    end
  elseif state.showRing and state.keyTarget == node.id and not TAKES_TYPING[node.type] and not (node.items and node.items[node.selected]) then
    draw.roundedOutline(surface, box.x - 2, box.y - 2, box.width + 4, box.height + 4, corner > 0 and corner + 2 or 0, 2, "accent")
  elseif state.showRing and state.keyPart == node.id then
    -- inside the part, as the list's edge would cut a ring around one at the end of a row
    draw.roundedOutline(surface, box.x, box.y, box.width, box.height, corner, 2, "accent")
  elseif state.showRing and not state.keyPart and node.list and state.keyTarget == node.list.id and node.itemIndex == node.list.selected then
    draw.roundedOutline(surface, box.x, box.y, box.width, box.height, corner, 2, "accent")
  end

  if node.type == "text" and box.spanLines then
    -- runs past the box are cut at its edge
    inside.clip(surface, box.x, box.y, box.width, box.height, inside.spans, node, state)
  elseif node.type == "text" and box.lines then
    for i, text in ipairs(box.lines) do
      draw.text(surface, font, ellipsize(font, text, textSize, box.width), box.x, box.y + (i - 1) * line, textSize, node.color or "text")
    end
  elseif node.type == "text" then
    draw.text(surface, font, ellipsize(font, node.text, textSize, box.width), box.x, textY, textSize, node.color or "text")
  elseif node.type == "button" then
    draw.rounded(surface, box.x, box.y, box.width, box.height, size.radius, pressed and "accent" or hover and "buttonHover" or "button")

    if box.spanLines then
      -- a label of spans, in the middle, cut at the button's padding
      inside.clip(surface, box.x + size.paddingX, box.y, box.width - 2 * size.paddingX, box.height, inside.label, node, state)
    else
      local shown = ellipsize(font, node.label, textSize, box.width - 2 * size.paddingX)
      local width = measureText(font, shown, textSize)
      draw.text(surface, font, shown, box.x + (box.width - width) / 2, textY, textSize, node.color or "text")
    end
  elseif node.type == "color" then
    -- the swatch shows a colour with alpha over a light and a dark half, so its alpha shows
    draw.rounded(surface, box.x, box.y, box.width, box.height, size.radius, pressed and "accent" or hover and "buttonHover" or "button")
    local inset = size.paddingY
    local width, height = box.width - 2 * inset, box.height - 2 * inset
    if readColor(node.value) then
      draw.fill(surface, box.x + inset, box.y + inset, width / 2, height, "#FFFFFF")
      draw.fill(surface, box.x + inset + width / 2, box.y + inset, width / 2, height, "#000000")
      draw.fill(surface, box.x + inset, box.y + inset, width, height, node.value)
    end
    draw.outline(surface, box.x + inset, box.y + inset, width, height, 1, "textDim")
  elseif node.type == "dropdown" then
    draw.rounded(surface, box.x, box.y, box.width, box.height, size.radius, pressed and "accent" or hover and "buttonHover" or "button")
    local room = box.width - 3 * size.paddingX - line / 2
    -- with nothing chosen, it shows its placeholder, dimmed, as a field does
    local shown, color = tostring(node.value or ""), node.color or "text"

    if node.value == nil and node.placeholder then
      shown, color = tostring(node.placeholder), "textDim"
    end

    -- with folders, the chosen path's folders are dimmed before its name, so the eye finds the name, and two of one name still differ;
    -- a path too long cuts its folders first (DESIGN 5)
    local separator = node.value ~= nil and type(node.folders) == "string" and node.folders ~= "" and node.folders or nil
    local last = separator and select(2, shown:find(".*" .. separator:gsub("%p", "%%%0")))

    if last and last < #shown then
      local name = shown:sub(last + 1)
      local nameWidth = measureText(font, name, textSize)
      local folders = room > nameWidth and ellipsize(font, shown:sub(1, last), textSize, room - nameWidth) or ""
      local foldersWidth = folders ~= "" and measureText(font, folders, textSize) or 0
      draw.text(surface, font, folders, box.x + size.paddingX, textY, textSize, "textDim")
      draw.text(surface, font, ellipsize(font, name, textSize, room - foldersWidth), box.x + size.paddingX + foldersWidth, textY, textSize, color)
    else
      draw.text(surface, font, ellipsize(font, shown, textSize, room), box.x + size.paddingX, textY, textSize, color)
    end

    arrow(surface, box.x + box.width - size.paddingX - line / 4, box.y + box.height / 2, line / 4, "textDim")
  elseif node.type == "selector" and node.look == "tabs" then
    paintTabs(node, surface, state)
  elseif node.type == "selector" then
    paintSelector(node, surface, state, hover)
  elseif node.type == "toggle" then
    paintToggle(node, surface, hover)
  elseif node.type == "curve" then
    inside.paintCurve(node, surface, state, hover)
  elseif node.type == "gradient" then
    inside.paintGradient(node, surface, state, hover)
  elseif node.type == "slider" then
    local radius = size.checkSize / 2
    local centerY = box.y + box.height / 2
    local span = node.max - node.min
    local value = state.sliding == node.id and state.slid or node.value
    local knobX = box.x + radius + (span > 0 and (value - node.min) / span or 0) * (box.width - 2 * radius)
    draw.rounded(surface, box.x + radius, centerY - 2, box.width - 2 * radius, 4, 2, "field")
    draw.rounded(surface, box.x + radius, centerY - 2, knobX - box.x - radius, 4, 2, "accent")
    draw.circle(surface, knobX, centerY, radius, 0, (hover or state.sliding == node.id) and "accent" or "text")
  elseif TAKES_TYPING[node.type] then
    paintTyped(node, surface, state)
  elseif node.type == "image" and box.picture then
    -- an image with a width or a height fits inside its box, keeping its shape, in the middle of it
    local width, height = box.width, box.height

    if node.width or node.height then
      local imageWidth, imageHeight = draw.imageSize(box.picture)
      local fit = math.min(box.width / imageWidth, box.height / imageHeight)
      width, height = imageWidth * fit, imageHeight * fit
    end

    draw.image(surface, box.picture, box.x + (box.width - width) / 2, box.y + (box.height - height) / 2, width, height)
  elseif node.type == "icon" then
    local side = math.min(box.width, box.height)
    local x, y = box.x + (box.width - side) / 2, box.y + (box.height - side) / 2
    draw.icon(surface, node.name, x, y, side, node.color or "text")

    -- a label is written small inside the picture, below its middle, as a file's ending on its page
    if node.label and node.label ~= "" then
      local font, textSize = fontOf(node), math.max(8, side * 0.2)
      local shown = ellipsize(font, node.label, textSize, side * 0.56)
      draw.text(surface, font, shown, x + (side - measureText(font, shown, textSize)) / 2, y + side * 0.6 - lineHeight(font, textSize) / 2, textSize,
        node.color or "text")
    end
  elseif node.type == "disclosure" then
    paintDisclosure(node, surface)
  elseif node.type == "graph" then
    paintGraph(node, surface)
  elseif node.type == "separator" and box.vertical then
    draw.fill(surface, box.x + box.width / 2 - 0.5, box.y, 1, box.height, node.color or "frame")
  elseif node.type == "separator" then
    draw.fill(surface, box.x, box.y + box.height / 2 - 0.5, box.width, 1, node.color or "frame")
  elseif node.type == "scroll" then
    paintScroll(node, surface, state)
  elseif node.type == "board" then
    board.paint(node, surface, state)
  elseif node.type == "pin" then
    board.paintPin(node, surface, state, hover)
  end

  if node.type ~= "scroll" and node.type ~= "board" then
    for _, child in ipairs(node.children or {}) do
      paint(child, surface, state)
    end
  end

  -- where dragged data would land: a line along the top or the bottom of the item it lands before or after, or a box around what it goes into
  local mark = state.dropMark

  if mark and mark.id == node.id then
    if mark.where == "before" then
      draw.fill(surface, box.x, box.y, box.width, 2, "accent")
    elseif mark.where == "after" then
      draw.fill(surface, box.x, box.y + box.height - 2, box.width, 2, "accent")
    else
      draw.roundedOutline(surface, box.x, box.y, box.width, box.height, corner, 2, "accent")
    end
  end

  if node.disabled then
    draw.disabled.depth -= 1
  end
end

-- the first element, in the order they are shown, that passes a test
local function firstWhere(node, test)
  if test(node) then
    return node
  end

  for _, child in ipairs(node.children or {}) do
    local found = firstWhere(child, test)

    if found then
      return found
    end
  end
end

-- the innermost element at a point that passes a test; scrolled content counts only where it shows
local function find(node, x, y, test)
  if not contains(node, x, y) then
    return nil
  end

  for i = #(node.children or {}), 1, -1 do
    local found = find(node.children[i], x, y, test)

    if found then
      return found
    end
  end

  return test(node) and node or nil
end

-- Tells the core where the controls near the panel's top edge are, within ecs.gripZone, so its grip shows only beside them and a press on
-- one works it (OpenECS's ECSPanel_SetControls; DESIGN 5). A board's blocks are its own, under its view, and are left out; the list goes to the
-- core only when it changes.
function inside.reportControls(panel, state, root, scale, isControl)
  local band = ecs.setting.get("ecs.gripZone") or 24
  local rects = {}

  local function walk(node)
    local box = node.layout

    if not box or box.y >= band or box.y + box.height <= 0 then
      return
    end

    if isControl(node) then
      rects[#rects + 1] = { x = box.x * scale, y = box.y * scale, width = box.width * scale, height = box.height * scale }
    elseif node.type ~= "board" then
      for _, child in ipairs(node.children or {}) do
        walk(child)
      end
    end
  end

  walk(root)
  local last = state.controls or {}
  local same = #last == #rects

  for i = 1, same and #rects or 0 do
    local a, b = rects[i], last[i]
    same = same and a.x == b.x and a.y == b.y and a.width == b.width and a.height == b.height
  end

  if not same then
    state.controls = rects
    panel:setControls(rects)
  end
end

-- the elements that take the pointer: buttons, fields and the like, and containers with onClick
local function interactive(node)
  -- a disabled element takes nothing, so the pointer and the keys pass it by (DESIGN 5)
  if node.disabled then
    return false
  end

  return INTERACTIVE[node.type] == true or (CONTAINERS[node.type] == true and (node.onClick ~= nil or (node.itemIndex ~= nil and node.hoverBackground ~= nil))) or (node.type == "text" and node.onLink ~= nil)
end

-- the link of a text's span at a place, or of its first link without one
local function linkAt(node, x, y)
  local box = node.layout
  local lines = box.spanLines or {}
  local line = #lines > 0 and box.height / #lines or 0

  for i, spanLine in ipairs(lines) do
    for _, run in ipairs(spanLine.runs) do
      local inside = x and y and x >= box.x + run.x and x < box.x + run.x + run.width and y >= box.y + (i - 1) * line and y < box.y + i * line

      local link = node.spans[run.index].link

      if link and (inside or not x) then
        return link
      end
    end
  end
end

local function scrollable(node)
  return node.type == "scroll" and overflows(node)
end

local function isListItem(node)
  return node.itemIndex ~= nil
end

local function isList(node)
  return node.items ~= nil
end

local function findById(node, id)
  if node.id == id then
    return node
  end

  for _, child in ipairs(node.children or {}) do
    local found = findById(child, id)

    if found then
      return found
    end
  end
end

-- the innermost element that holds an element of an id and passes a test, or nil
local function findAround(node, id, test, around)
  if node.id == id then
    return around
  end

  for _, child in ipairs(node.children or {}) do
    local found = findAround(child, id, test, test(node) and node or around)

    if found ~= nil then
      return found
    end
  end
end

-- events ---------------------------------------------------------------------

-- calls a callback of an element, if it has one
local function call(callback, ...)
  if callback then
    callback(...)
  end
end

-- ends the editing of a field or key element
local function stopEditing(panel, state)
  if state.editing then
    state.editing, state.typed, state.cursorPosition, state.anchor, state.selecting = nil, nil, nil, nil, nil
    panel:setTextInput(false)
    panel:redraw()
  end
end

-- ends the editing of a field that the user leaves, by a press elsewhere, the focus of another panel or another field: a changed text
-- goes to onSubmit, as Return gives it, after the editing ends, so a text that onSubmit refuses is dropped; a search's goes nowhere, as
-- its Return goes to a result. Escape and Return end it otherwise.
local function leaveField(panel, state)
  local edited = state.editing and findById(state.root, state.editing)
  local typed = state.typed
  stopEditing(panel, state)

  if edited and edited.type == "field" and not edited.isSearch and edited.onSubmit and typed ~= edited.text then
    edited.onSubmit(typed)
  end
end

-- the text of a key press as a key combination, such as "Ctrl+Shift+P"
local function combination(event)
  local parts = {}

  for _, modifier in ipairs({ "ctrl", "shift", "alt", "super" }) do
    if event[modifier] then
      parts[#parts + 1] = modifier:sub(1, 1):upper() .. modifier:sub(2)
    end
  end

  parts[#parts + 1] = event.key
  return table.concat(parts, "+")
end

local MODIFIER_KEYS = { ["Left Ctrl"] = true, ["Right Ctrl"] = true, ["Left Shift"] = true, ["Right Shift"] = true, ["Left Alt"] = true, ["Right Alt"] = true, ["Left GUI"] = true, ["Right GUI"] = true }

-- the text that a key adds to a dropdown's search: a key of one character, or Space; Shift gives - as _
local function searchCharacter(event)
  if event.key == "Space" then
    return " "
  elseif #event.key == 1 and not event.ctrl and not event.alt and not event.super then
    return event.shift and event.key == "-" and "_" or event.key:lower()
  end
end

-- opens a dropdown's choices below it, in a popup of ui's elements (ui.popup): a list of rows, which a click or Return chooses one of, as
-- a list's item. Typing searches: the popup shows what is typed in its first row, and below it only the choices that hold it, whatever
-- their case; Backspace takes a character off. With `folders`, a separator such as ".", the choices are paths: a panel's dropdown opens
-- the core's menu by folder instead, and a popup's shows one folder at a time, its folders first, which a click, Return or Right opens in
-- place, and a first row that goes back to the folder above, as Left and Backspace do; a search looks in every folder, and shows the whole
-- paths
local function openDropdown(panel, state, node)
  -- the popup outlives the element, which the panel's next show recycles, so it keeps a copy
  node = shallowCopy(node)
  node.layout = shallowCopy(node.layout)

  local all = node.choices

  if #all == 0 then
    return
  end

  local box = node.layout
  -- a dropdown on a board shows its choices at the board's zoom, as wide as it shows and in its text's size there
  local zoom = box.board and box.board.layout.view.zoom or 1
  local textSize = (node.size or fontSize()) * zoom
  node.size = textSize
  local font = fontOf(node)
  -- a row is a line of text with paddingY above and below it, as the row element that shows it measures
  local rowHeight = lineHeight(font, textSize) + 2 * size.paddingY
  local width = box.width * zoom
  local scale = state.scale
  local separator = type(node.folders) == "string" and node.folders ~= "" and node.folders or nil

  -- with folders, in a panel, the choices are the core's menu below the dropdown, a submenu for each folder, its folders before its choices,
  -- as every long list of the tool is, where typing searches every folder (DESIGN 5); a popup has no such menu, and shows a folder at a time
  if separator and not state.popup then
    local function level()
      return { folders = {}, byName = {}, leaves = {} }
    end

    local root = level()

    for _, choice in ipairs(all) do
      local text, at, start = tostring(choice), root, 1

      while true do
        local found = text:find(separator, start, true)

        if not found then
          break
        end

        local name = text:sub(start, found - 1)

        if not at.byName[name] then
          at.byName[name] = level()
          at.folders[#at.folders + 1] = name
        end

        at, start = at.byName[name], found + #separator
      end

      at.leaves[#at.leaves + 1] = {
        label = text:sub(start),
        checked = choice == node.value or nil,
        onClick = function()
          if choice ~= node.value then
            call(node.onChange, choice)
          end

          panel:redraw()
        end,
      }
    end

    local function entries(from)
      local list = {}

      for _, name in ipairs(from.folders) do
        list[#list + 1] = { label = name, entries = entries(from.byName[name]) }
      end

      for _, leaf in ipairs(from.leaves) do
        list[#list + 1] = leaf
      end

      return list
    end

    local x, y, _, height = board.panelRect(node)
    panel:openMenuAt(entries(root), x * scale, (y + height) * scale)
    return
  end

  local hover = 1
  local typed = ""
  local folder = ""
  -- the rows below the search's: { label, choice } for a choice, { label, folder } for a folder, and { label, back = true }
  local rows = {}
  local popup
  -- a popup no taller than the room above or below the dropdown in its window, whichever is larger: it shows `limit` rows, and its
  -- list scrolls the others, with the wheel and the keys, as every list does
  local limit = math.huge
  -- a dropdown in a popup does not know where the popup is in its window, and shows every row
  local place = not state.popup and panel.place or nil

  if place and place.windowHeight > 0 then
    local _, shownY, _, shownHeight = board.panelRect(node)
    local below = place.windowHeight - place.y - (shownY + shownHeight) * scale
    local above = place.y + shownY * scale
    limit = math.max(1, math.floor(math.max(below, above) / scale / rowHeight))
  end

  -- the folder that holds a path, "" for the top, and the path's last part
  local function split(path)
    local at, last = path:find(separator, 1, true), nil

    while at do
      last = at
      at = path:find(separator, at + 1, true)
    end

    if not last then
      return "", path
    end

    return path:sub(1, last - 1), path:sub(last + #separator)
  end

  -- the parts of a choice's path below the open folder, or nil for a choice outside it
  local function below(choice)
    local text = tostring(choice)

    if folder == "" then
      return text
    end

    local start = folder .. separator
    return text:sub(1, #start) == start and text:sub(#start + 1) or nil
  end

  local function fill()
    rows = {}

    if typed ~= "" or not separator then
      for _, choice in ipairs(all) do
        if matchesQuery(typed, choice) then
          rows[#rows + 1] = { label = tostring(choice), choice = choice }
        end
      end

      return
    end

    if folder ~= "" then
      local above, name = split(folder)
      rows[#rows + 1] = { label = name, back = true, folder = above }
    end

    local seen, leaves = {}, {}

    for _, choice in ipairs(all) do
      local rest = below(choice)

      if rest then
        local at = rest:find(separator, 1, true)

        if at then
          local name = rest:sub(1, at - 1)

          if not seen[name] then
            seen[name] = true
            rows[#rows + 1] = { label = name, folder = folder == "" and name or folder .. separator .. name }
          end
        else
          leaves[#leaves + 1] = { label = rest, choice = choice }
        end
      end
    end

    for _, leaf in ipairs(leaves) do
      rows[#rows + 1] = leaf
    end
  end

  -- the rows above the choices: one for what is typed, while something is, and one that says that nothing matches it, while nothing does
  local function top()
    return typed ~= "" and (#rows == 0 and 2 or 1) or 0
  end

  local function height()
    return rowHeight * math.max(1, math.min(#rows + top(), limit))
  end

  -- the list's offset that shows the hovered row, the list being as tall as the rows that fit below the search's
  local function showHover()
    local room = math.max(1, limit - top())
    local skip = clamp(0, math.max(0, hover - room), math.max(0, #rows - room))
    panelState(popup).scroll.choices = skip * rowHeight
  end

  -- shows the rows again, hovering the first that is not the way back, or the given one
  local function refill(hovered)
    fill()
    hover = hovered or ((rows[1] and rows[1].back and rows[2]) and 2 or 1)
    showHover()
    popup:setSize(width, height())
    popup:redraw()
  end

  local function open(to)
    local from = folder
    folder = to
    fill()
    local hovered

    -- back in the folder above, the folder that was open is hovered
    for i, row in ipairs(rows) do
      if not row.back and row.folder == from then
        hovered = i
      end
    end

    refill(hovered)
  end

  local function choose(index)
    local row = rows[index]

    if row == nil then
      return
    elseif row.choice == nil then
      open(row.folder)
      return
    end

    popup:close()

    if row.choice ~= node.value then
      call(node.onChange, row.choice)
    end

    panel:redraw()
  end

  -- a row: the way back has a mark that points left before its folder's name, a folder one that points right at its end, and the
  -- chosen value is in the accent colour
  local function rowElement(row)
    local children = { elements.space({ width = size.paddingX - size.paddingY, grow = 0 }) }

    if row.back then
      local mark = element("disclosure", nil)
      mark.left = true
      children[#children + 1] = mark
    end

    local color = row.back and "textDim" or row.choice ~= nil and row.choice == node.value and "accent" or nil
    children[#children + 1] = elements.text(row.label, { color = color, size = node.size, font = node.font, grow = 1 })

    if row.choice == nil and not row.back then
      children[#children + 1] = element("disclosure", { open = false })
    end

    children[#children + 1] = elements.space({ width = size.paddingX - size.paddingY, grow = 0 })
    return elements.row({ padding = size.paddingY }, children)
  end

  -- the chosen one's folder is open first, with it hovered
  if separator and node.value ~= nil then
    folder = split(tostring(node.value))
  end

  fill()

  for i, row in ipairs(rows) do
    if row.choice ~= nil and row.choice == node.value then
      hover = i
    end
  end

  local message
  local anchor = board.anchor(node, scale)
  popup, message = inside.popup(panel, {
    anchor = anchor,
    width = width,
    height = height(),
    -- the list has the keys: Up and Down move the hover, and Return chooses
    edit = "choices",
    closed = function()
      if state.dropdown and state.dropdown.popup == popup then
        state.dropdown = nil
      end
    end,
    view = function()
      local items, shown = {}, {}

      -- the rows it shows, which a test reads
      for i, row in ipairs(rows) do
        items[i] = { label = row.label, chosen = i == hover }
        shown[i] = rowElement(row)
      end

      popup:setItems(items)
      local list = elements.list({ id = "choices", selected = hover, onSelect = function(index)
        hover = index
      end, onClick = choose }, shown)

      return elements.column({ grow = 1 }, {
        typed ~= "" and elements.row({ id = "typed", padding = size.paddingY }, {
          elements.space({ width = size.paddingX - size.paddingY, grow = 0 }),
          elements.text(typed, { color = "textDim", size = node.size, font = node.font, grow = 1 }),
        }),
        typed ~= "" and #rows == 0 and elements.row({ id = "none", padding = size.paddingY }, {
          elements.space({ width = size.paddingX - size.paddingY, grow = 0 }),
          elements.text("Nothing matches", { color = "textDim", size = node.size, font = node.font, grow = 1 }),
        }),
        list,
      })
    end,
    -- the keys that the list does not take: Right opens a folder, Left and Backspace go up, and the others search
    event = function(event)
      if event.type ~= "keyDown" then
        return
      elseif event.key == "Right" and rows[hover] and rows[hover].choice == nil and not rows[hover].back then
        choose(hover)
      elseif (event.key == "Left" or event.key == "Backspace") and typed == "" and separator and folder ~= "" then
        open(rows[1].folder)
      elseif event.key == "Backspace" and typed ~= "" then
        typed = typed:sub(1, -2)
        refill()
      elseif searchCharacter(event) then
        typed ..= searchCharacter(event)
        refill()
      end
    end,
  })

  if not popup then
    ecs.log.warn(message or "Cannot open the choices.")
    return
  end

  -- the choices close when the dropdown moves or goes, as when its panel scrolls or its board pans or zooms (services.show)
  state.dropdown = { popup = popup, id = node.id, anchor = anchor }
  showHover()
end

-- a colour typed in the picker as "#RRGGBB", with alpha "#RRGGBBAA", or "#RGB", with or without "#", as readColor reads it, or nil
function inside.typedColor(typed, withAlpha)
  local hex = tostring(typed):gsub("%s", ""):gsub("^#", "")

  if hex:match("^%x%x%x$") then
    hex = hex:gsub("%x", "%0%0")
  end

  if hex:match("^%x%x%x%x%x%x$") or (withAlpha and hex:match("^%x%x%x%x%x%x%x%x$")) then
    return "#" .. hex:upper()
  end

  return nil
end

-- red, green and blue from 0 to 1 of a hue, a saturation and a value, each from 0 to 1
local function hsvToRgb(hue, saturation, value)
  local sector = (hue % 1) * 6
  local whole = math.floor(sector)
  local low, falling, rising = value * (1 - saturation), value * (1 - saturation * (sector - whole)), value * (1 - saturation * (1 - sector + whole))
  local channels = ({
    { value, rising, low }, { falling, value, low }, { low, value, rising }, { low, falling, value }, { rising, low, value }, { value, low, falling },
  })[whole % 6 + 1]
  return channels[1], channels[2], channels[3]
end

-- a hue, a saturation and a value, each from 0 to 1, of red, green and blue from 0 to 1
local function rgbToHsv(red, green, blue)
  local high, low = math.max(red, green, blue), math.min(red, green, blue)
  local range = high - low
  local hue = 0

  if range > 0 and high == red then
    hue = ((green - blue) / range) % 6
  elseif range > 0 and high == green then
    hue = (blue - red) / range + 2
  elseif range > 0 then
    hue = (red - green) / range + 4
  end

  return hue / 6, high > 0 and range / high or 0, high
end

-- a picker's sizes, in layout units: the square of saturation and value, the bars of hue and alpha beside and below it, and the room between
-- them; how far an arrow key moves in the square or a bar, of its length; and the arrow keys' directions, down being positive, as in the surface
local PICKER = { square = 160, bar = 16, gap = 8, step = 1 / 32, arrows = { Left = { -1, 0 }, Right = { 1, 0 }, Up = { 0, -1 }, Down = { 0, 1 } } }

-- a pixel of an image of draw, from red, green and blue from 0 to 1
local function pixelOf(red, green, blue)
  return 0xFF000000 | math.floor(red * 255 + 0.5) << 16 | math.floor(green * 255 + 0.5) << 8 | math.floor(blue * 255 + 0.5)
end

-- the pictures of a colour element's picker, each an image of draw with a pixel for each of the surface's, which an image element shows at
-- its size: the square of saturation and value at the hue, saturation growing to the right and value upwards, with a ring at the colour;
-- the hue bar, from red at the top round to red at the bottom, with a line at the hue; and the alpha bar, which fades the colour from
-- transparent on its left to opaque on its right, over white and black halves, with a line at the alpha. The ring is dark on a light colour
-- and light on a dark one, and the lines are in the colour of text
local function pickerImages(hue, saturation, value, alpha, scale)
  local side, bar = math.floor(PICKER.square * scale + 0.5), math.floor(PICKER.bar * scale + 0.5)
  local long = math.floor((PICKER.square + PICKER.gap + PICKER.bar) * scale + 0.5)
  local thin = math.max(1, math.floor(scale + 0.5))
  local red, green, blue = readColor(ecs.setting.get("ecs.colorText"))
  local line = pixelOf((red or 255) / 255, (green or 255) / 255, (blue or 255) / 255)

  local square = ffi.new("uint32_t[?]", side * side)
  local ringX, ringY = saturation * (side - 1), (1 - value) * (side - 1)
  local outer, inner = 5 * scale, 3 * scale
  local ring = value > 0.5 and 0xFF000000 or 0xFFFFFFFF

  for y = 0, side - 1 do
    for x = 0, side - 1 do
      local distance = math.sqrt((x - ringX) ^ 2 + (y - ringY) ^ 2)
      square[y * side + x] = (distance <= outer and distance >= inner) and ring or pixelOf(hsvToRgb(hue, x / (side - 1), 1 - y / (side - 1)))
    end
  end

  local hues = ffi.new("uint32_t[?]", bar * side)
  local hueY = math.floor(hue * side)

  for y = 0, side - 1 do
    local pixel = math.abs(y - hueY) < thin and line or pixelOf(hsvToRgb(y / side, 1, 1))

    for x = 0, bar - 1 do
      hues[y * bar + x] = pixel
    end
  end

  local alphas = ffi.new("uint32_t[?]", long * bar)
  local alphaX = math.floor(alpha / 255 * long)
  local r, g, b = hsvToRgb(hue, saturation, value)

  for x = 0, long - 1 do
    local opacity, under = x / (long - 1), x < long / 2 and 1 or 0
    local pixel = math.abs(x - alphaX) < thin and line or pixelOf(under + (r - under) * opacity, under + (g - under) * opacity, under + (b - under) * opacity)

    for y = 0, bar - 1 do
      alphas[y * long + x] = pixel
    end
  end

  return draw.newImage(side, side, square), draw.newImage(bar, side, hues), draw.newImage(long, bar, alphas)
end

-- opens a colour element's picker below it, in a popup of ui's elements (ui.popup): a square of saturation and value, a hue bar beside it,
-- an alpha bar below it with alpha = true, each an image element, and a field of the colour's text, which takes a typed colour at Return; a press and a drag change the colour, which the
-- popup shows, and the colour a press ends on goes to onChange. The arrows move saturation and value, and with Shift, Up and Down the hue and
-- Left and Right the alpha; each goes to onChange. Return closes it
local function openColorPicker(panel, state, node)
  -- the popup outlives the element, which the panel's next show recycles, so it keeps a copy
  node = shallowCopy(node)
  node.layout = shallowCopy(node.layout)

  local red, green, blue, alpha = readColor(node.value)
  red, green, blue, alpha = red or 0, green or 0, blue or 0, alpha or 255
  local hue, saturation, value = rgbToHsv(red / 255, green / 255, blue / 255)
  alpha = node.alpha and alpha or 255
  local width = PICKER.square + PICKER.gap + PICKER.bar + 2 * PICKER.gap
  local textSize = node.size or fontSize()
  local line = lineHeight(fontOf(node), textSize)
  local height = PICKER.square + 3 * PICKER.gap + line + 2 * size.paddingY + (node.alpha and PICKER.bar + PICKER.gap or 0)
  local box, scale = node.layout, state.scale
  -- the pictures, and what they were made for, so they are made again only when the colour or the scale changes
  local pictures, madeFor = {}, nil
  local dragging
  local popup
  -- whether the hex field's typed text is a colour, which its outline shows
  local typedValid = true

  local function text()
    local r, g, b = hsvToRgb(hue, saturation, value)
    local color = ("#%02X%02X%02X"):format(math.floor(r * 255 + 0.5), math.floor(g * 255 + 0.5), math.floor(b * 255 + 0.5))
    return node.alpha and color .. ("%02X"):format(alpha) or color
  end

  -- the colour onChange gave last, so a press that ends on the same colour gives nothing
  local given = node.value:upper()

  local function change()
    if text() ~= given then
      given = text()
      call(node.onChange, given)
    end
  end

  local function free()
    for _, picture in ipairs(pictures) do
      draw.freeImage(picture)
    end
  end

  -- a press chooses the part it is on: the square, the hue bar or the alpha bar; the press and a drag after it change that part, by where
  -- the pointer is on it
  local function pick(pixelX, pixelY)
    local root = panelState(popup).root
    local x, y = pixelX / scale, pixelY / scale

    if not dragging then
      for _, part in ipairs({ "square", "hue", "alpha" }) do
        local found = root and findById(root, part)
        dragging = dragging or (found and contains(found, x, y) and part) or nil
      end
    end

    local part = dragging and findById(root, dragging)

    if not part then
      return
    end

    local partX, partY = (x - part.layout.x) / part.layout.width, (y - part.layout.y) / part.layout.height

    if dragging == "square" then
      saturation, value = clamp(partX, 0, 1), clamp(1 - partY, 0, 1)
    elseif dragging == "hue" then
      hue = clamp(partY, 0, 0.9999)
    else
      alpha = math.floor(clamp(partX, 0, 1) * 255 + 0.5)
    end

    popup:redraw()
  end

  local message
  popup, message = inside.popup(panel, {
    anchor = board.anchor(node, scale),
    width = width,
    height = height,
    view = function(surface)
      scale = surface.scale
      local wanted = ("%s %s %s %s %s"):format(hue, saturation, value, alpha, scale)

      -- the new pictures are made before the old are freed, so the show never meets a freed one
      if wanted ~= madeFor then
        local old = pictures
        pictures, madeFor = { pickerImages(hue, saturation, value, alpha, scale) }, wanted

        for _, picture in ipairs(old) do
          draw.freeImage(picture)
        end
      end

      local square, hues, alphas = element("image", { id = "square" }), element("image", { id = "hue" }), node.alpha and element("image", { id = "alpha" })
      square.picture, hues.picture = pictures[1], pictures[2]

      if alphas then
        alphas.picture = pictures[3]
      end

      return elements.column({ padding = PICKER.gap, gap = PICKER.gap, grow = 1 }, {
        elements.row({ gap = PICKER.gap }, { square, hues }),
        alphas,
        -- the colour's text, as onChange will get it, which takes a typed colour too: #RRGGBB, #RRGGBBAA or #RGB, with or without #
        elements.field(text(), { id = "hex", stretch = true, size = node.size, font = node.font, valid = typedValid,
          tooltip = "The colour as #RRGGBB" .. (node.alpha and " or #RRGGBBAA" or "") .. "; Return takes a typed one",
          onChange = function(typed)
            typedValid = inside.typedColor(typed, node.alpha) ~= nil
          end,
          onSubmit = function(typed)
            local r, g, b, a = readColor(inside.typedColor(typed, node.alpha))

            if not r then
              return false
            end

            hue, saturation, value = rgbToHsv(r / 255, g / 255, b / 255)
            alpha = node.alpha and a or 255
            typedValid = true
            change()
            popup:redraw()
            panel:redraw()
          end }),
      })
    end,
    event = function(event)
      if event.type == "pointerDown" and event.button == 1 then
        dragging = nil
        pick(event.x, event.y)
      elseif event.type == "pointerMove" and dragging then
        pick(event.x, event.y)
      elseif event.type == "pointerUp" and event.button == 1 and dragging then
        dragging = nil
        change()
        panel:redraw()
      elseif event.type == "keyDown" and isEnter(event) then
        popup:close()
      elseif event.type == "keyDown" and PICKER.arrows[event.key] then
        local dx, dy = PICKER.arrows[event.key][1] * PICKER.step, PICKER.arrows[event.key][2] * PICKER.step

        if event.shift and dy ~= 0 then
          hue = clamp(hue + dy, 0, 0.9999)
        elseif event.shift and node.alpha then
          alpha = math.floor(clamp(alpha / 255 + dx, 0, 1) * 255 + 0.5)
        elseif not event.shift then
          saturation, value = clamp(saturation + dx, 0, 1), clamp(value - dy, 0, 1)
        end

        change()
        popup:redraw()
        panel:redraw()
      end
    end,
    closed = free,
  })

  if not popup then
    ecs.log.warn(message or "Cannot open the colour picker.")
  end
end

-- starts editing a field or key element, as a click on it does
local function startEditing(panel, state, node)
  if state.editing ~= node.id then
    leaveField(panel, state)
    state.editing, state.typed, state.cursorPosition = node.id, node.text, #node.text + 1
    panel:setTextInput(node.type == "field")
  end
end

-- does what a click on an element does; x and y are where, for a selector and a text's links, and nil for a key, and clicks is the press's
-- place in a row of quick presses, which a clickable element's onClick gets: 2 for a double click, and 1 for a key
local function activate(panel, state, node, x, y, clicks)
  x, y = board.into(node, x, y)

  if node.type == "text" then
    -- a key gives the link that Tab stopped at
    local span = not x and linkSpans(node)[state.keyLink or 1]
    local link = span and span.link or linkAt(node, x, y)

    if link then
      call(node.onLink, link)
    end
  elseif node.type == "button" or CONTAINERS[node.type] then
    call(node.onClick, clicks or 1)
  elseif node.type == "toggle" then
    call(node.onChange, not node.on)
  elseif node.type == "selector" then
    for i, rect in ipairs(choiceRects(node)) do
      if x >= rect.x and x < rect.x + rect.width and node.choices[i] ~= node.value then
        call(node.onChange, node.choices[i])
      end
    end
  elseif node.type == "dropdown" then
    openDropdown(panel, state, node)
  elseif node.type == "color" then
    openColorPicker(panel, state, node)
  elseif TAKES_TYPING[node.type] then
    startEditing(panel, state, node)
  end
end

-- puts text in place of the selection, or at the cursor
local function replace(state, text)
  local first, last = selection(state)
  first, last = first or state.cursorPosition, last or state.cursorPosition
  state.typed = state.typed:sub(1, first - 1) .. text .. state.typed:sub(last)
  state.cursorPosition, state.anchor = first + #text, nil
end

-- the byte position in a field's text nearest to a position across it, in layout units
local function positionAt(node, text, textX, x)
  local font, textSize = fontOf(node), node.size or fontSize()
  local at, left = 1, textX

  while at <= #text do
    local after = nextCharacter(text, at)
    local right = textX + measureText(font, inside.shown(node, text:sub(1, after - 1)), textSize)

    if x < (left + right) / 2 then
      return at
    end

    at, left = after, right
  end

  return at
end

-- where an edited field's text starts, or a field's that is not edited
local function textStart(node, state)
  if state.editing == node.id then
    return (fieldText(node, state))
  end

  return node.layout.x + size.paddingX
end

-- a key element that is edited takes the next key press as its combination; Escape keeps the one it had
local function captureKey(panel, state, node, event)
  if event.type ~= "keyDown" or MODIFIER_KEYS[event.key] then
    return event.type == "keyUp" or event.type == "text"
  end

  if event.key ~= "Escape" and combination(event) ~= node.text then
    call(node.onChange, combination(event))
  end

  stopEditing(panel, state)
  return true
end

-- Up and Down change an edited number field's number by its step, or by 1, from what is typed, or from its value if that is not a number, and give it at once
local function stepNumber(node, state, up)
  local number = snapNumber(node, (readNumber(state.typed) or node.value) + (up and 1 or -1) * ((node.step and node.step > 0) and node.step or 1))
  state.typed = formatNumber(number)
  state.cursorPosition, state.anchor = #state.typed + 1, nil
  node.onChange(state.typed)
  node.onSubmit(state.typed)
end

-- the cursor's place after a move key in an edited field: Home and End go to the ends, Ctrl moves by words, and the arrows by characters
local function movedCursor(text, at, key, ctrl)
  if key == "Home" then
    return 1
  elseif key == "End" then
    return #text + 1
  elseif ctrl and key == "Right" then
    return wordEndAfter(text, at)
  elseif ctrl then
    return wordStartBefore(text, at)
  elseif key == "Left" then
    return at > 1 and previousCharacter(text, at) or 1
  end

  return at <= #text and nextCharacter(text, at) or at
end

local MOVE_KEYS = { Left = true, Right = true, Home = true, End = true }

-- handles a key or text event while a field is edited
local moveSelection -- chooses another item of a list; defined with the list's keys
local revealItem -- scrolls a list so that an item shows; defined with scrollIntoView

local function editField(panel, state, node, event)
  -- the cursor is a byte position before which text goes; a character may take several bytes
  -- the selection lies between the anchor and the cursor, and what is typed replaces it
  local typed, at = state.typed, state.cursorPosition
  local first, last = selection(state)
  local key = event.type == "keyDown" and event.key or nil
  local edited = false

  if event.type == "text" then
    replace(state, event.text)
    edited = true
  elseif (key == "Backspace" or key == "Delete") and first then
    replace(state, "")
    edited = true
  elseif key == "Backspace" and at > 1 then
    local previous = event.ctrl and wordStartBefore(typed, at) or previousCharacter(typed, at)
    state.typed, state.cursorPosition = typed:sub(1, previous - 1) .. typed:sub(at), previous
    edited = true
  elseif key == "Delete" and at <= #typed then
    state.typed = typed:sub(1, at - 1) .. typed:sub(event.ctrl and wordEndAfter(typed, at) or nextCharacter(typed, at))
    edited = true
  elseif (key == "Left" or key == "Right") and first and not event.shift and not event.ctrl then
    -- an arrow ends a selection at its side
    state.cursorPosition, state.anchor = key == "Left" and first or last, nil
  elseif MOVE_KEYS[key] then
    -- Shift keeps the anchor, so the move selects
    state.anchor = event.shift and (state.anchor or at) or nil
    state.cursorPosition = movedCursor(typed, at, key, event.ctrl)
  elseif key == "A" and event.ctrl then
    state.anchor, state.cursorPosition = 1, #typed + 1
  elseif (key == "C" or key == "X") and event.ctrl and node.secret then
    -- a secret is not copied, nor cut, so it reaches no clipboard
  elseif (key == "C" or key == "X") and event.ctrl and first then
    ecs.clipboard.setText(typed:sub(first, last - 1))

    if key == "X" then
      replace(state, "")
      edited = true
    end
  elseif key == "V" and event.ctrl then
    -- a field holds one line, so the lines of the pasted text are joined by spaces
    local pasted = (ecs.clipboard.getText() or ""):gsub("\r?\n", " ")

    if pasted ~= "" then
      replace(state, pasted)
      edited = true
    end
  elseif key and isEnter(event) then
    -- onSubmit gives false to keep typing, such as for a text it cannot read
    if not (node.onSubmit and node.onSubmit(state.typed) == false) then
      stopEditing(panel, state)
    end
  elseif node.isSearch and node.results and (key == "Up" or key == "Down") then
    local results = findById(state.root, node.results)

    if results then
      -- the search keeps the keys, and walks its results' list and the lists after it, from the one whose item is chosen
      moveSelection(state, results, key == "Up" and -1 or 1, true)
    end
  elseif key == "Escape" and node.isSearch and state.typed ~= "" then
    state.typed, state.cursorPosition, state.anchor = "", 1, nil
    edited = true
  elseif key == "Escape" then
    stopEditing(panel, state)
  elseif node.isNumber and (key == "Up" or key == "Down") then
    stepNumber(node, state, key == "Up")
  elseif event.type ~= "keyUp" and event.type ~= "keyDown" then
    return false
  end

  if edited then
    call(node.onChange, state.typed)
  end

  panel:redraw()
  return true
end

-- handles a key or text event while a field or key element is edited
local function handleTyping(panel, state, event)
  local node = state.root and findById(state.root, state.editing)

  if not node then
    stopEditing(panel, state)
    return false
  end

  if node.type == "key" then
    return captureKey(panel, state, node, event)
  end

  return editField(panel, state, node, event)
end

-- the elements that Tab goes through, in the order of the tree: the interactive ones, each list once, in place of its items and what is in
-- them, which Left and Right reach, and each scroll element with more than it shows, which the keys scroll
local function tabOrder(node, list)
  -- Tab goes through the elements of a board's chosen blocks only
  if node.type == "block" and not board.chosen(node) then
    return list
  end

  -- a pin is dragged, and takes no keys
  if isList(node) or scrollable(node) or node.type == "board" or (interactive(node) and node.type ~= "pin" and not isListItem(node)) then
    list[#list + 1] = node
  end

  if isListItem(node) then
    return list
  end

  for _, child in ipairs(node.children or {}) do
    tabOrder(child, list)
  end

  return list
end

-- scrolls a scroll element so that an element in it shows whole, or its top when it is taller than the scroll element
local function scrollIntoView(state, scroll, node)
  local top = node.layout.y - scroll.layout.y + scroll.layout.offset
  local offset = state.scroll[scroll.id] or 0
  state.scroll[scroll.id] = math.min(math.max(offset, top + node.layout.height - scroll.layout.height), top)
end

-- scrolls a list so that an item shows: one that is built as it is, and another by the heights the list keeps, and again at the next show,
-- where the item is built
function revealItem(state, list, index)
  if list.items[index] then
    scrollIntoView(state, list, list.items[index])

    -- a list in a section shows all its items, and the scroll element around it scrolls them into view
    local around = list.layout and not overflows(list) and findAround(state.root, list.id, function(node)
      return node.type == "scroll" and node ~= list
    end, nil)

    if around then
      scrollIntoView(state, around, list.items[index])
    end

    return
  end

  local kept = listKept(state, list.id)
  local top, height = itemSpan(kept, index, paddingOf(list))
  local offset = state.scroll[list.id] or 0
  state.scroll[list.id] = math.min(math.max(offset, top + height - kept.view), top)
  state.revealed[list.id] = index
end

-- gives the keys to the next interactive element, or to the one before; a field or key element takes typing then
local function moveKeyTarget(panel, state, back)
  local list = tabOrder(state.root, {})

  if #list == 0 then
    return false
  end

  local index = 0

  for i, node in ipairs(list) do
    index = node.id == state.keyTarget and i or index
  end

  if back then
    index = index <= 1 and #list or index - 1
  else
    index = index % #list + 1
  end

  -- Tab leaves an edited field as Return does: what was typed goes to onSubmit, which gives false to keep typing; a search, whose
  -- Return goes to a result, and a text that did not change submit nothing
  local edited = state.editing and findById(state.root, state.editing)

  if edited and edited.type == "field" and not edited.isSearch and edited.onSubmit and state.typed ~= edited.text then
    if edited.onSubmit(state.typed) == false then
      return true
    end
  end

  local node = list[index]
  stopEditing(panel, state)
  state.keyTarget, state.showRing = node.id, true
  state.keyLink, state.keyColumn = 1, 0

  if TAKES_TYPING[node.type] then
    startEditing(panel, state, node)
  end

  local scroll = findAround(state.root, node.id, function(candidate)
    return candidate.type == "scroll"
  end, nil)

  if scroll then
    scrollIntoView(state, scroll, node)
  end

  panel:redraw()
  return true
end

-- the next choice of a selector, one way along it
local function nudgeSelector(node, forward)
  local index = 0

  for i, choice in ipairs(node.choices) do
    index = choice == node.value and i or index
  end

  local choice = node.choices[clamp(index + (forward and 1 or -1), 1, #node.choices)]

  if choice ~= nil and choice ~= node.value then
    call(node.onChange, choice)
  end
end

-- the next value of a slider, one way along it: a step, or a twentieth of its span
local function nudgeSlider(node, forward)
  local amount = (node.step and node.step > 0) and node.step or (node.max - node.min) / 20
  local value = clamp(node.value + (forward and amount or -amount), node.min, node.max)

  if value ~= node.value then
    call(node.onChange, value, false)
    call(node.onSubmit, value)
  end
end

-- chooses the item of a list a number of items away from the chosen one, and scrolls it into view; a search that keeps the keys gives
-- searching, and starts from the list of the panel whose item is chosen, its results' list or one after it
function moveSelection(state, list, step, searching)
  local lists, at = {}, nil

  local function collect(node)
    if isList(node) then
      lists[#lists + 1] = node
      return
    end

    for _, child in ipairs(node.children or {}) do
      collect(child)
    end
  end

  collect(state.root)

  for i, other in ipairs(lists) do
    at = other == list and i or at
  end

  if searching and not list.selected then
    for i = at or 1, #lists do
      if lists[i].selected then
        list, at = lists[i], i
        break
      end
    end
  end

  -- Down on the last item, or Up on the first, gives the keys to the next list of the panel, or the one before, that has items, and
  -- chooses its first item, or its last, so a window of sections, each with a list, is walked as one list (DESIGN 5)
  if list.selected and (list.selected + step < 1 or list.selected + step > list.count) then
    local index = at and at + step

    while index and lists[index] and lists[index].count == 0 do
      index += step
    end

    local other = index and lists[index]

    if other then
      local item = step > 0 and 1 or other.count

      if not searching then
        state.keyTarget, state.showRing = other.id, true
      end

      call(other.onSelect, item)
      revealItem(state, other, item)
    end

    return
  end

  if list.count == 0 then
    return
  end

  local index = clamp(list.selected and list.selected + step or (step > 0 and 1 or list.count), 1, list.count)
  call(list.onSelect, index)
  revealItem(state, list, index)
end

-- the parts of a list's chosen item that Left and Right go through: the interactive elements in it, in the order of the tree, such as a tree
-- node's arrow and marks
local function rowParts(list, parts)
  local function collect(node)
    for _, child in ipairs(node.children or {}) do
      if interactive(child) then
        parts[#parts + 1] = child
      end

      collect(child)
    end
  end

  local item = list.selected and list.items[list.selected]

  if item then
    collect(item)
  end

  return parts
end

-- the list that Up, Down and Return act on: the one that has the keys or holds the element that has them
local function keyList(state)
  local target = state.keyTarget and findById(state.root, state.keyTarget)

  if target and isList(target) then
    return target
  end

  return target and findAround(state.root, target.id, isList, nil)
end

-- what Return does on a list's chosen item: the list's onOpen, as a double click does, or its onClick, or else the item's own onClick
local function activateItem(list)
  local item = list.selected and list.items[list.selected]

  if list.selected and list.onOpen then
    list.onOpen(list.selected)
    return true
  elseif list.selected and list.onItemClick then
    list.onItemClick(list.selected)
    return true
  elseif item and item.onClick then
    item.onClick(1)
    return true
  end

  return false
end

-- scrolls the scroll element that has the keys, or holds the element that has them: the arrows by a line, Page Up and Page Down by a page less a line,
-- and Home and End to its ends; a list's arrows choose its items instead
local function scrollWithKey(state, node, key)
  local function isScroll(candidate)
    return candidate.type == "scroll"
  end

  local scroll = node and (isScroll(node) and node or findAround(state.root, node.id, isScroll, nil))

  if not scroll or not overflows(scroll) then
    return false
  end

  local line = lineHeight(fontOf(scroll), fontSize())
  local page = math.max(scroll.layout.height - line, line)
  local steps = { Up = -line, Down = line, PageUp = -page, PageDown = page, Home = -math.huge, End = math.huge }

  if not steps[key] then
    return false
  end

  local farthest = scroll.layout.contentHeight - scroll.layout.height
  state.scroll[scroll.id] = clamp((state.scroll[scroll.id] or 0) + steps[key], 0, farthest)
  return true
end

-- handles a key press when no field is edited: Tab moves the keys, Return or Space presses the element that has them, Left and Right change a
-- selector or a slider, and go through a text's links, Escape takes the keys away. In a list, Up and Down choose an item, Left and Right go
-- through the parts of the chosen one, Space presses the part, and Return opens or activates the item; in a tree, Right opens the chosen
-- node and Left closes it first, while the ring is on the node itself
local function handleKeyDown(panel, state, event)
  if event.key == "Tab" then
    return moveKeyTarget(panel, state, event.shift)
  end

  local node = state.keyTarget and findById(state.root, state.keyTarget)

  if node and node.type == "board" and board.key(node, event) then
    panel:redraw()
    return true
  end

  local list = keyList(state)
  local enter = isEnter(event) or event.key == "Space"
  local leftOrRight = event.key == "Left" or event.key == "Right"
  local links = node and node.type == "text" and #linkSpans(node) or 0
  local parts = list and node == list and rowParts(list, {})
  local column = parts and math.min(state.keyColumn or 0, #parts)

  if event.key == "Escape" and node then
    state.keyTarget, state.showRing = nil, false
  elseif parts and leftOrRight and column == 0 and inside.foldWithKey(list, event.key == "Right") then
    state.showRing = true
  elseif parts and leftOrRight and #parts > 0 then
    state.keyColumn, state.showRing = clamp(column + (event.key == "Right" and 1 or -1), 0, #parts), true
  elseif parts and event.key == "Space" then
    if column == 0 then
      return false
    end

    activate(panel, state, parts[column], nil)
  elseif links > 1 and leftOrRight then
    state.keyLink = clamp((state.keyLink or 1) + (event.key == "Right" and 1 or -1), 1, links)
  elseif node and node.type == "selector" and leftOrRight then
    nudgeSelector(node, event.key == "Right")
  elseif node and node.type == "slider" and leftOrRight then
    nudgeSlider(node, event.key == "Right")
  elseif node and node.type == "curve" and (event.key == "Delete" or event.key == "Backspace") and state.curveChosen and state.curveChosen.id == node.id then
    inside.curveRemove(state, node, state.curveChosen.index)
  elseif node and node.type == "gradient" and (event.key == "Delete" or event.key == "Backspace") and node.selected then
    inside.gradientRemove(node, node.selected)
  elseif node and enter and node.type ~= "selector" and node.type ~= "slider" and node.type ~= "scroll" then
    activate(panel, state, node, node.type ~= "text" and node.layout.x or nil)
  elseif list and (event.key == "Up" or event.key == "Down") then
    moveSelection(state, list, event.key == "Up" and -1 or 1)
  elseif not (list and isEnter(event) and activateItem(list)) and not scrollWithKey(state, node, event.key) then
    return false
  end

  panel:redraw()
  return true
end

-- sets a slider from the pointer, and calls onChange if its value changes, with true second as a drag gave it; the drag keeps the value,
-- which the slider shows until the release, also when the panel takes it only at onSubmit
local function slide(state, node, x)
  local value = sliderValue(node, x)

  if value ~= (state.slid or node.value) then
    state.slid, node.value = value, value
    call(node.onChange, value, true)
  end
end

-- a curve's height, when it has none of its own, the room around its points, how near a press finds a point or a handle's end, how many
-- samples across the box draw its smooth ways, and how long a handle is each side of its point, in layout units
inside.CURVE = { height = 80, inset = 5, reach = 7, steps = 64, handle = 16 }

-- the ways from a curve's point to the next that a point keeps
inside.CURVE_BLENDS = { smooth = true, linear = true, steps = true }

-- a curve's points, copied, each kept from min to max, in the order of their x from 0 to 1, with the first at 0 and the last at 1, with
-- their blend and slope when they are valid; a straight line from min to max when there are fewer than two
function inside.curvePoints(points, node)
  local copied = {}

  for _, point in ipairs(type(points) == "table" and points or {}) do
    if type(point) == "table" and type(point.x) == "number" and type(point.y) == "number" then
      local slope = point.slope
      copied[#copied + 1] = {
        x = clamp(point.x, 0, 1),
        y = clamp(point.y, node.min, node.max),
        blend = inside.CURVE_BLENDS[point.blend] and point.blend or nil,
        slope = type(slope) == "number" and slope == slope and slope > -math.huge and slope < math.huge and slope or nil,
      }
    end
  end

  if #copied < 2 then
    return { { x = 0, y = node.min }, { x = 1, y = node.max } }
  end

  table.sort(copied, function(a, b)
    return a.x < b.x
  end)
  copied[1].x, copied[#copied].x = 0, 1
  return copied
end

-- the way from a curve's point to the next: its blend, else "smooth" with smooth, else "linear"
function inside.curveBlend(points, k, smooth)
  return points[k].blend or (smooth and "smooth" or "linear")
end

-- the slope at a curve's point, dy/dx with y in the curve's units and x from 0 to 1: its own, else the harmonic mean of the slopes of the
-- lines to its neighbours, 0 where they differ in sign, and the one line's at an end, whatever the ways' blends are
function inside.curveSlope(points, k)
  local count = #points

  if type(points[k].slope) == "number" then
    return points[k].slope
  end

  local before = k > 1 and (points[k].y - points[k - 1].y) / math.max(points[k].x - points[k - 1].x, 1e-9) or nil
  local after = k < count and (points[k + 1].y - points[k].y) / math.max(points[k + 1].x - points[k].x, 1e-9) or nil

  if not before or not after then
    return before or after or 0
  end

  return before * after > 0 and 2 * before * after / (before + after) or 0
end

-- a curve's y at an x, by the blend of the point before it: steps holds that point's y until the next point's x, linear is straight to the
-- next point, and smooth is a cubic Hermite between the two with the slope at each, which without slopes of their own is Fritsch and
-- Carlson's monotone cubic that never goes past them; a point's own slope may take the curve past its points and past min and max. A
-- program that reads the curve computes it so
function inside.curveAt(points, x, smooth)
  local count = #points

  if count == 0 then
    return 0
  elseif x <= points[1].x then
    return points[1].y
  elseif x >= points[count].x then
    return points[count].y
  end

  local i = 1

  while points[i + 1].x < x do
    i = i + 1
  end

  local a, b = points[i], points[i + 1]
  local width = b.x - a.x

  if width <= 0 then
    return b.y
  end

  local t = (x - a.x) / width
  local blend = inside.curveBlend(points, i, smooth)

  if blend == "steps" then
    return a.y
  elseif blend == "linear" then
    return a.y + (b.y - a.y) * t
  end

  local t2, t3 = t * t, t * t * t
  return (2 * t3 - 3 * t2 + 1) * a.y + (t3 - 2 * t2 + t) * width * inside.curveSlope(points, i) + (-2 * t3 + 3 * t2) * b.y
    + (t3 - t2) * width * inside.curveSlope(points, i + 1)
end

-- where a place of a curve, x from 0 to 1 and y in its units, is in its box, and the place at a point of the box, kept in the curve unless
-- free
function inside.curvePlace(node, x, y)
  local box, inset = node.layout, inside.CURVE.inset
  local span = node.max - node.min
  return box.x + inset + x * (box.width - 2 * inset), box.y + inset + (1 - (span > 0 and (y - node.min) / span or 0)) * (box.height - 2 * inset)
end

function inside.curvePoint(node, x, y, free)
  local box, inset = node.layout, inside.CURVE.inset
  local across, up = (x - box.x - inset) / math.max(box.width - 2 * inset, 1), 1 - (y - box.y - inset) / math.max(box.height - 2 * inset, 1)

  if not free then
    across, up = clamp(across, 0, 1), clamp(up, 0, 1)
  end

  return { x = across, y = node.min + up * (node.max - node.min) }
end

-- the points that a curve shows: those of its drag, while it is dragged
function inside.curveShown(node, state)
  local drag = state.curveDrag
  return drag and drag.id == node.id and drag.points or node.points
end

-- the handle of a curve's chosen point: the point's number and its place in the box, and the handle's ends, one on each side whose way is
-- smooth, side -1 before it and 1 after it, along the tangent as the box shows it, CURVE.handle from the point; nil when no point is chosen
function inside.curveHandles(node, state, points)
  local chosen = state.curveChosen
  local index = chosen and chosen.id == node.id and chosen.index or nil
  local point = index and points[index]

  if not point then
    return nil
  end

  local box, inset = node.layout, inside.CURVE.inset
  local span, slope, reach = node.max - node.min, inside.curveSlope(points, index), inside.CURVE.handle
  local dx, dy = box.width - 2 * inset, -(box.height - 2 * inset) * (span > 0 and slope / span or 0)
  local length = math.sqrt(dx * dx + dy * dy)
  dx, dy = length > 0 and dx / length * reach or reach, length > 0 and dy / length * reach or 0
  local x, y = inside.curvePlace(node, point.x, point.y)
  local ends = {}

  if index > 1 and inside.curveBlend(points, index - 1, node.smooth) == "smooth" then
    ends[#ends + 1] = { side = -1, x = x - dx, y = y - dy }
  end

  if index < #points and inside.curveBlend(points, index, node.smooth) == "smooth" then
    ends[#ends + 1] = { side = 1, x = x + dx, y = y + dy }
  end

  return index, x, y, ends
end

-- the curve's line in the box, as x and y after each other: a steps way flat to the next point's x and then straight up or down to it, a
-- straight way one line, and a smooth way sampled, about CURVE.steps samples across the box
function inside.curveLine(node, points)
  local line = {}

  local function add(x, y)
    local placedX, placedY = inside.curvePlace(node, x, y)
    line[#line + 1], line[#line + 2] = placedX, placedY
  end

  add(points[1].x, points[1].y)

  for i = 1, #points - 1 do
    local a, b = points[i], points[i + 1]
    local blend = inside.curveBlend(points, i, node.smooth)

    if blend == "steps" then
      add(b.x, a.y)
    elseif blend == "smooth" then
      local samples = math.max(1, math.ceil((b.x - a.x) * inside.CURVE.steps))

      for s = 1, samples - 1 do
        local x = a.x + (b.x - a.x) * s / samples
        add(x, inside.curveAt(points, x, node.smooth))
      end
    end

    add(b.x, b.y)
  end

  return line
end

-- lines through places, as x and y after each other, half thick each side, each line with square ends so that corners close, as
-- triangles
function inside.strokes(surface, line, half, color)
  local count = 0

  for i = 1, #line - 3, 2 do
    if line[i] ~= line[i + 2] or line[i + 1] ~= line[i + 3] then
      count = count + 1
    end
  end

  if count == 0 then
    return
  end

  local corners, indices = ffi.new("float[?]", count * 8), ffi.new("uint32_t[?]", count * 6)
  local made = 0

  for i = 1, #line - 3, 2 do
    local x1, y1, x2, y2 = line[i], line[i + 1], line[i + 2], line[i + 3]
    local length = math.sqrt((x2 - x1) ^ 2 + (y2 - y1) ^ 2)

    if length > 0 then
      local ux, uy = (x2 - x1) / length * half, (y2 - y1) / length * half
      x1, y1, x2, y2 = x1 - ux, y1 - uy, x2 + ux, y2 + uy
      local at, first, place = made * 8, made * 4, made * 6
      corners[at], corners[at + 1], corners[at + 2], corners[at + 3] = x1 - uy, y1 + ux, x1 + uy, y1 - ux
      corners[at + 4], corners[at + 5], corners[at + 6], corners[at + 7] = x2 - uy, y2 + ux, x2 + uy, y2 - ux
      indices[place], indices[place + 1], indices[place + 2] = first, first + 1, first + 2
      indices[place + 3], indices[place + 4], indices[place + 5] = first + 1, first + 3, first + 2
      made = made + 1
    end
  end

  draw.triangles(surface, corners, indices, color)
end

-- what paintCurve clips to the box: the curve's line, which a point's own slope may take past min and max, and the chosen point's handle
function inside.curveStroke()
  local node, surface, state = inside.arguments()
  local points = inside.curveShown(node, state)
  inside.strokes(surface, inside.curveLine(node, points), 0.75, "accent")
  local _, x, y, ends = inside.curveHandles(node, state, points)

  for _, handle in ipairs(ends or {}) do
    inside.strokes(surface, { x, y, handle.x, handle.y }, 0.5, "textDim")
    draw.circle(surface, handle.x, handle.y, 2.5, 0, "text")
  end
end

-- the field, the lines that divide it into columns and rows, the curve, its points, the one last pressed in the accent colour, and that point's handle
function inside.paintCurve(node, surface, state, hover)
  local box = node.layout
  local points = inside.curveShown(node, state)
  draw.rounded(surface, box.x, box.y, box.width, box.height, size.radius, "field")

  for i = 1, node.columns - 1 do
    local x = inside.curvePlace(node, i / node.columns, node.min)
    draw.fill(surface, x, box.y + 1, 1, box.height - 2, "frame")
  end

  for i = 1, node.rows - 1 do
    local _, y = inside.curvePlace(node, 0, node.min + i / node.rows * (node.max - node.min))
    draw.fill(surface, box.x + 1, y, box.width - 2, 1, "frame")
  end

  inside.clip(surface, box.x + 1, box.y + 1, box.width - 2, box.height - 2, inside.curveStroke, node, state)
  local chosen = state.curveChosen

  for index, point in ipairs(points) do
    local x, y = inside.curvePlace(node, point.x, point.y)
    local picked = chosen and chosen.id == node.id and chosen.index == index
    draw.circle(surface, x, y, 3.5, 0, picked and "accent" or "text")
  end

  draw.roundedOutline(surface, box.x, box.y, box.width, box.height, size.radius, 1, (hover or state.curveDrag) and "accent" or "frame")
end

-- gives a curve's points to onChange, with whether a drag gave them, and to onSubmit when the edit ends
function inside.curveGive(node, points, dragging, ends)
  call(node.onChange, inside.curvePoints(points, node), dragging)

  if ends then
    call(node.onSubmit, inside.curvePoints(points, node))
  end
end

-- the point of a curve nearest to a place in its box, within CURVE.reach, or nil
function inside.curveNearest(node, points, x, y)
  local nearest, distance = nil, inside.CURVE.reach

  for index, point in ipairs(points) do
    local px, py = inside.curvePlace(node, point.x, point.y)
    local away = math.sqrt((px - x) ^ 2 + (py - y) ^ 2)

    if away <= distance then
      nearest, distance = index, away
    end
  end

  return nearest
end

-- a press on a curve: on an end of the chosen point's handle it drags the handle; on a point it drags it, or with a double click takes it
-- away; on the empty part it adds a point, whose way to the next is the way it was added on, and drags it
function inside.curvePress(state, node, x, y, clicks)
  local points = inside.curvePoints(node.points, node)
  local start = inside.curvePoints(node.points, node)

  local chosen, _, _, ends = inside.curveHandles(node, state, points)

  for _, handle in ipairs(ends or {}) do
    if math.sqrt((handle.x - x) ^ 2 + (handle.y - y) ^ 2) <= inside.CURVE.reach then
      state.curveDrag = { id = node.id, index = chosen, handle = handle.side, start = start, points = points, moved = false }
      return
    end
  end

  local nearest = inside.curveNearest(node, points, x, y)

  if nearest and clicks >= 2 then
    inside.curveRemove(state, node, nearest)
    return
  end

  if not nearest then
    local added = inside.curvePoint(node, x, y)
    nearest = #points

    for index = 2, #points do
      if added.x < points[index].x then
        nearest = index
        break
      end
    end

    added.blend = points[nearest - 1].blend
    table.insert(points, nearest, added)
    inside.curveGive(node, points, true, false)
  end

  state.curveDrag = { id = node.id, index = nearest, start = start, points = points, moved = start ~= nil and #start ~= #points }
  state.curveChosen = { id = node.id, index = nearest }
end

-- a drag of a curve's point: the first and the last stay at x 0 and 1, and the others between their neighbours; a drag of a handle gives
-- the point the slope from it to the pointer, either side of it, never steeper than a layout unit across gives
function inside.curveMove(state, node, x, y)
  local drag = state.curveDrag
  local points, index = drag.points, drag.index
  local point = points[index]

  if drag.handle then
    local to = inside.curvePoint(node, x, y, true)
    local dx, dy = to.x - point.x, to.y - point.y
    local least = 1 / math.max(node.layout.width - 2 * inside.CURVE.inset, 1)

    if math.abs(dx) < least then
      dx = (dx < 0 or (dx == 0 and drag.handle < 0)) and -least or least
    end

    point.slope, drag.moved = dy / dx, true
    inside.curveGive(node, points, true, false)
    return
  end

  local moved = inside.curvePoint(node, x, y)

  if index == 1 or index == #points then
    moved.x = index == 1 and 0 or 1
  else
    moved.x = clamp(moved.x, points[index - 1].x + 0.001, points[index + 1].x - 0.001)
  end

  point.x, point.y, drag.moved = moved.x, moved.y, true
  inside.curveGive(node, points, true, false)
end

-- takes a point away from a curve, but its first and its last, as one edit
function inside.curveRemove(state, node, index)
  local points = inside.curvePoints(node.points, node)

  if index <= 1 or index >= #points then
    return false
  end

  table.remove(points, index)
  state.curveChosen = nil
  inside.curveGive(node, points, false, true)
  return true
end

-- a right click on a curve's point chooses it, and opens ui's menu of it at the pointer: the way to the next point, but on the last point,
-- its slope, automatic or flat, and Delete, but on the ends; each choice is one edit. A popup has no such menu. Whether it opened
function inside.curveMenu(panel, state, x, y)
  local node = not state.popup and find(state.root, x, y, function(node)
    return node.type == "curve"
  end)

  if not node then
    return false
  end

  local curveX, curveY = board.into(node, x, y)
  local points = inside.curvePoints(node.points, node)
  local index = inside.curveNearest(node, points, curveX, curveY)

  if not index then
    return false
  end

  local id, point = node.id, points[index]
  state.curveChosen = { id = id, index = index }

  -- an entry that changes the point, as one edit, of the curve that the show then holds, as a show makes its elements again
  local function entry(label, checked, change)
    return {
      label = label,
      checked = checked or nil,
      onClick = function()
        local curve = findById(state.root, id)
        local changed = curve and curve.type == "curve" and inside.curvePoints(curve.points, curve)

        if changed and changed[index] then
          change(changed[index])
          inside.curveGive(curve, changed, false, true)
          panel:redraw()
        end
      end,
    }
  end

  local entries = {}

  if index < #points then
    local blend = inside.curveBlend(points, index, node.smooth)

    for _, way in ipairs({ { "Smooth", "smooth" }, { "Straight", "linear" }, { "Steps", "steps" } }) do
      entries[#entries + 1] = entry(way[1], blend == way[2], function(changed)
        changed.blend = way[2]
      end)
    end

    entries[#entries + 1] = { line = true }
  end

  entries[#entries + 1] = entry("Auto slope", point.slope == nil, function(changed)
    changed.slope = nil
  end)
  entries[#entries + 1] = entry("Flat", false, function(changed)
    changed.slope = 0
  end)

  if index > 1 and index < #points then
    entries[#entries + 1] = {
      label = "Delete",
      onClick = function()
        local curve = findById(state.root, id)

        if curve and curve.type == "curve" then
          inside.curveRemove(state, curve, index)
          panel:redraw()
        end
      end,
    }
  end

  panel:openMenu(entries)
  panel:redraw()
  return true
end

-- a gradient's bar and the markers under it, and how near a press finds a marker and how far below the markers a drag takes a stop away,
-- in layout units, and the strips that draw a smooth bar
inside.GRADIENT = { bar = 20, marker = 10, reach = 6, away = 24, strips = 96 }

-- a gradient's stops, copied, each place kept from 0 to 1 and each colour "#RRGGBBAA", in the order of their places; black to white when there
-- are fewer than two
function inside.gradientStops(stops)
  local copied = {}

  for _, stop in ipairs(type(stops) == "table" and stops or {}) do
    local red, green, blue, alpha = readColor(type(stop) == "table" and stop.color)

    if red and type(stop.position) == "number" then
      copied[#copied + 1] = { position = clamp(stop.position, 0, 1), color = ("#%02X%02X%02X%02X"):format(red, green, blue, alpha) }
    end
  end

  if #copied < 2 then
    return { { position = 0, color = "#000000FF" }, { position = 1, color = "#FFFFFFFF" } }
  end

  table.sort(copied, function(a, b)
    return a.position < b.position
  end)
  return copied
end

-- a gradient's colour at a place, as numbers from 0 to 255: the first stop's before it and the last one's after it, and between two stops a
-- straight blend, or with steps the colour of the stop before, as a shader that reads the ramp computes it
function inside.gradientAt(stops, at, steps)
  local count = #stops

  if at <= stops[1].position then
    return readColor(stops[1].color)
  end

  for i = 2, count do
    local before, after = stops[i - 1], stops[i]

    if at < after.position then
      local r1, g1, b1, a1 = readColor(before.color)

      if steps then
        return r1, g1, b1, a1
      end

      local r2, g2, b2, a2 = readColor(after.color)
      local t = (at - before.position) / math.max(after.position - before.position, 1e-9)
      return r1 + (r2 - r1) * t, g1 + (g2 - g1) * t, b1 + (b2 - b1) * t, a1 + (a2 - a1) * t
    end
  end

  return readColor(stops[count].color)
end

-- a colour of numbers from 0 to 255 as a text
function inside.gradientColor(red, green, blue, alpha)
  local function byte(n)
    return clamp(math.floor(n + 0.5), 0, 255)
  end

  return ("#%02X%02X%02X%02X"):format(byte(red), byte(green), byte(blue), byte(alpha))
end

-- the left and the width of a gradient's bar, where a place from 0 to 1 is
function inside.gradientSpan(node)
  local box, inset = node.layout, inside.GRADIENT.marker / 2
  return box.x + inset, math.max(box.width - 2 * inset, 1)
end

-- the stops that a gradient shows: those of its drag, while it is dragged, without one dragged off the bar
function inside.gradientShown(node, state)
  local drag = state.gradientDrag
  return drag and drag.id == node.id and inside.gradientKept(drag) or node.stops
end

-- a drag's stops, without the one that is dragged off the bar
function inside.gradientKept(drag)
  if not drag.off then
    return drag.stops
  end

  local kept = {}

  for i, stop in ipairs(drag.stops) do
    if i ~= drag.index then
      kept[#kept + 1] = stop
    end
  end

  return kept
end

-- the bar over light and dark squares, so a colour's alpha shows, as strips of the colours; and a marker under it for each stop, a point up
-- over a square of its colour, the chosen one outlined in the accent
function inside.paintGradient(node, surface, state, hover)
  local box = node.layout
  local stops = inside.gradientShown(node, state)
  local left, width = inside.gradientSpan(node)
  local bar = inside.GRADIENT.bar
  local half = bar / 2

  for i = 0, math.ceil(width / half) - 1 do
    for row = 0, 1 do
      local x = left + i * half
      draw.fill(surface, x, box.y + row * half, math.min(half, left + width - x), half, (i + row) % 2 == 0 and "#FFFFFF" or "#BFBFBF")
    end
  end

  local strips = inside.GRADIENT.strips
  local steps = node.look == "steps"

  for i = 0, strips - 1 do
    local x = left + i * width / strips
    draw.fill(surface, x, box.y, width / strips + 0.5, bar, inside.gradientColor(inside.gradientAt(stops, (i + 0.5) / strips, steps)))
  end

  draw.outline(surface, left, box.y, width, bar, 1, (hover or state.gradientDrag) and "accent" or "frame")
  local marker = inside.GRADIENT.marker

  for index, stop in ipairs(stops) do
    local x, y = left + stop.position * width, box.y + bar + 2
    local chosen = node.selected == index
    draw.fill(surface, x - 1, y, 2, marker / 2, chosen and "accent" or "text")
    draw.fill(surface, x - marker / 2, y + marker / 2 - 1, marker, marker / 2 + 1, chosen and "accent" or "text")
    draw.fill(surface, x - marker / 2 + 1.5, y + marker / 2 + 0.5, marker - 3, marker / 2 - 2, stop.color)
  end
end

-- gives a gradient's stops to onChange, with whether a drag gave them, and to onSubmit when the edit ends
function inside.gradientGive(node, stops, dragging, ends)
  call(node.onChange, inside.gradientStops(stops), dragging)

  if ends then
    call(node.onSubmit, inside.gradientStops(stops))
  end
end

-- a press on a gradient: on a marker it chooses its stop and drags it; on the bar it adds a stop there, in the colour the bar shows, chooses
-- it and drags it
function inside.gradientPress(state, node, x)
  local stops = inside.gradientStops(node.stops)
  local left, width = inside.gradientSpan(node)
  local nearest, distance = nil, inside.GRADIENT.reach

  for index, stop in ipairs(stops) do
    local away = math.abs(left + stop.position * width - x)

    if away <= distance then
      nearest, distance = index, away
    end
  end

  local start = inside.gradientStops(node.stops)
  local added = false

  if not nearest then
    local at = clamp((x - left) / width, 0, 1)
    local stop = { position = at, color = inside.gradientColor(inside.gradientAt(stops, at, node.look == "steps")) }
    nearest = #stops + 1

    for index, other in ipairs(stops) do
      if at < other.position then
        nearest = index
        break
      end
    end

    table.insert(stops, nearest, stop)
    added = true
  end

  state.gradientDrag = { id = node.id, index = nearest, start = start, stops = stops, moved = added }
  node.selected = nearest
  call(node.onSelect, nearest)

  if added then
    inside.gradientGive(node, stops, true, false)
  end
end

-- a drag of a gradient's stop: along the bar it moves, and below the markers it is taken away, while two others stay
function inside.gradientMove(state, node, x, y)
  local drag = state.gradientDrag
  local left, width = inside.gradientSpan(node)
  local stop = drag.stops[drag.index]
  stop.position = clamp((x - left) / width, 0, 1)
  drag.off = #drag.stops > 2 and y > node.layout.y + node.layout.height + inside.GRADIENT.away
  drag.moved = true
  local kept = inside.gradientKept(drag)
  inside.gradientGive(node, kept, true, false)

  -- the stops stay in the order of their places, and the dragged one keeps its number in the drag
  table.sort(drag.stops, function(a, b)
    return a.position < b.position
  end)

  for index, other in ipairs(drag.stops) do
    if other == stop then
      drag.index = index
    end
  end

  if not drag.off and node.selected ~= drag.index then
    node.selected = drag.index
    call(node.onSelect, drag.index)
  end
end

-- takes a stop away from a gradient, as one edit, while two others stay
function inside.gradientRemove(node, index)
  local stops = inside.gradientStops(node.stops)

  if #stops <= 2 or not stops[index] then
    return false
  end

  table.remove(stops, index)
  call(node.onSelect, nil)
  inside.gradientGive(node, stops, false, true)
  return true
end

-- Escape while a number or a slider is dragged ends the drag and puts the value back: onSubmit gets the value the press started from, so a
-- panel that showed the drag's values shows the old one again; the release then gives nothing. Whether a drag was cancelled
function inside.cancelDrag(panel, state)
  local drag, sliding, curveDrag, gradientDrag = state.numberDrag, state.sliding, state.curveDrag, state.gradientDrag
  local dragged = drag and findById(state.root, drag.id)
  local slid = sliding and findById(state.root, sliding)
  local curve = curveDrag and findById(state.root, curveDrag.id)
  local ramp = gradientDrag and findById(state.root, gradientDrag.id)
  state.curveDrag, state.gradientDrag = nil, nil

  if ramp then
    state.pressed = nil
    inside.gradientGive(ramp, gradientDrag.start, false, true)
    panel:redraw()
    return true
  end

  if curve then
    state.pressed = nil
    inside.curveGive(curve, curveDrag.start, false, true)
    panel:redraw()
    return true
  end

  if not (dragged or slid) then
    return false
  end

  state.pressed, state.numberDrag, state.sliding, state.slid = nil, nil, nil, nil

  if dragged and drag.moved then
    dragged.onSubmit(formatNumber(drag.value))
  elseif slid and slid.type == "slider" then
    slid.value = state.slideStart or slid.value
    call(slid.onSubmit, slid.value)
  end

  state.slideStart = nil
  panel:redraw()
  return true
end

-- the inspector: whether ui outlines every element of every panel and names the one under the pointer, for the person who builds a panel
local inspecting = false

-- in a tree whose chosen node has the ring on itself, Right opens it when it is closed and Left closes it when it is open, through onToggle; whether it did
function inside.foldWithKey(list, right)
  local tree = list.tree
  local index = list.selected

  if not (tree and index and tree.onToggle and tree.folders[index] == (right and "closed" or "open")) then
    return false
  end

  tree.onToggle(tree.ids[index], right)
  return true
end

-- a click on a list's item itself, not on a part of it such as a tree's arrow or mark: a second one on the same item, whose press is the second
-- of a row of quick presses as the system counts them (clicks), a double click, gives the item to the list's onOpen, as Return does (5)
function inside.openOnSecondClick(state, node, clicks)
  local list = node.list

  if not (list and list.onOpen and node.itemIndex) then
    return
  end

  local last = state.lastClick

  if (clicks or 1) >= 2 and last and last.list == list.id and last.index == node.itemIndex then
    state.lastClick = nil
    list.onOpen(node.itemIndex)
    return
  end

  state.lastClick = { list = list.id, index = node.itemIndex }
end

-- the text and the keys of an element's tooltip, or of its choice's: a selector's or tabs' tooltips and keys may be lists, one for each
-- choice, and a choice's missing or empty text is the element's tooltip
function inside.tooltipOf(node, choice)
  local text = choice and node.tooltips and node.tooltips[choice]
  local keys = node.keys

  if type(keys) == "table" then
    keys = choice and keys[choice]
  end

  text = (text ~= nil and text ~= "") and text or node.tooltip
  keys = keys ~= "" and keys or nil
  return text, keys
end

-- the number of a selector's choice at x, when its tooltips or keys are lists, one for each choice; nil for another element
function inside.tooltipChoice(node, x)
  if node.type ~= "selector" or not (node.tooltips or type(node.keys) == "table") then
    return nil
  end

  for i, rect in ipairs(choiceRects(node)) do
    if x >= rect.x and x < rect.x + rect.width then
      return i
    end
  end
end

-- hides a tooltip, shown or waiting
local function hideTooltip(state)
  if state.tooltipTimer then
    state.tooltipTimer:stop()
  end

  if state.tooltipShown and state.tooltipHost then
    state.tooltipHost:hideTooltip()
  end

  state.tooltip, state.tooltipChoice, state.tooltipTimer, state.tooltipShown, state.tooltipHost = nil, nil, nil, false, nil
end

-- shows the tooltip of the element that the pointer rests on, as the core shows the tool's tooltip (OpenECS DESIGN 4.7), below and right of the
-- pointer, or above it if there is no room below; in a popup too, which shows it over itself. The inspector shows no tooltip
local function showTooltip(host, state)
  local node = not inspecting and findById(state.root, state.tooltip)

  if not node then
    return
  end

  -- the keys that do the same come last, dimmed
  local text, keys = inside.tooltipOf(node, state.tooltipChoice)
  text, keys = text and tostring(text), keys and tostring(keys)
  local scale, pointerX, pointerY = state.scale, state.pointerX or 0, state.pointerY or 0

  -- the anchor runs from 6 above the pointer to 18 below it, and starts 12 right of it
  state.tooltipShown = host:showTooltip((pointerX + 12) * scale, (pointerY - 6) * scale, 24 * scale, text, keys)
  state.tooltipHost = state.tooltipShown and host or nil
end

-- starts waiting to show the tooltip of the element under the pointer, unless it shows already;
-- the pointer rests before a tooltip shows, so each move starts the wait again
local function followTooltip(panel, state, x, y)
  local node = find(state.root, x, y, function(candidate)
    return candidate.tooltip ~= nil or candidate.keys ~= nil or candidate.tooltips ~= nil
  end)
  local choice = node and inside.tooltipChoice(node, x)

  if node and node.id == state.tooltip and choice == state.tooltipChoice and state.tooltipShown then
    return
  end

  hideTooltip(state)

  -- a choice may have nothing to show, when its element has no tooltip of its own
  local text, keys

  if node then
    text, keys = inside.tooltipOf(node, choice)
  end

  if not (text or keys) then
    node = nil
  end

  if node then
    state.tooltip, state.tooltipChoice = node.id, choice
    state.tooltipTimer = ecs.timer.start(TOOLTIP_DELAY, false, function()
      state.tooltipTimer = nil
      showTooltip(panel, state)
    end)
  end
end


-- the element under the pointer, the innermost one; a scroll element's children outside it are not under the pointer
local function inspected(state)
  if not (state.root and state.pointerX) then
    return nil
  end

  return find(state.root, state.pointerX, state.pointerY, function()
    return true
  end)
end

local paintOutlines

-- what paintOutlines clips for a scroll element: its children in view
function inside.outlines()
  local node, surface = inside.arguments()
  local box = node.layout

  for _, child in ipairs(node.children) do
    if child.layout.y + child.layout.height > box.y and child.layout.y < box.y + box.height then
      paintOutlines(child, surface)
    end
  end
end

-- outlines an element and its children; those of a scroll element only inside it, as they are drawn
function paintOutlines(node, surface)
  local box = node.layout
  draw.outline(surface, box.x, box.y, box.width, box.height, 1, "frame")

  if node.type == "scroll" then
    inside.clip(surface, box.x, box.y, box.width, box.height, inside.outlines, node, nil)
  else
    for _, child in ipairs(node.children or {}) do
      paintOutlines(child, surface)
    end
  end
end

-- a number as the inspector shows it: whole, or with one decimal
local function inspectNumber(number)
  return number == math.floor(number) and ("%d"):format(number) or ("%.1f"):format(number)
end

-- draws the inspector over a panel's elements: every element's outline, and the type, id, place and size of the one under the pointer, in layout units
local function paintInspector(surface, state, width, height)
  paintOutlines(state.root, surface)
  local node = inspected(state)

  if not node then
    return
  end

  local box = node.layout
  draw.outline(surface, box.x, box.y, box.width, box.height, 2, "accent")

  local lines = {
    ("%s  id = %q"):format(node.type, node.id),
    ("at %s, %s  size %s x %s"):format(inspectNumber(box.x), inspectNumber(box.y), inspectNumber(box.width), inspectNumber(box.height)),
  }

  local set = {}

  for _, name in ipairs({ "width", "height", "grow", "stretch", "padding", "gap", "align" }) do
    if node[name] ~= nil then
      set[#set + 1] = name .. " = " .. tostring(node[name])
    end
  end

  if #set > 0 then
    lines[#lines + 1] = table.concat(set, ", ")
  end

  local font, textSize = draw.font("ui"), styles.note.size
  local line = lineHeight(font, textSize)
  local boxWidth, boxHeight = 0, #lines * line + 2 * size.paddingY

  for _, text in ipairs(lines) do
    boxWidth = math.max(boxWidth, measureText(font, text, textSize))
  end

  boxWidth += 2 * size.paddingX
  local x = clamp(state.pointerX + 12, 0, math.max(0, width - boxWidth))
  local y = state.pointerY + 18

  -- a label that does not fit below the pointer goes above it
  if y + boxHeight > height then
    y = math.max(0, state.pointerY - 6 - boxHeight)
  end

  draw.rounded(surface, x, y, boxWidth, boxHeight, size.radius + 1, "overlay")
  draw.roundedOutline(surface, x, y, boxWidth, boxHeight, size.radius + 1, 1, "accent")

  for i, text in ipairs(lines) do
    draw.text(surface, font, text, x + size.paddingX, y + size.paddingY + (i - 1) * line, textSize, "text")
  end
end

-- a move of the pointer: a drag of a scroll bar, of a field's selection or of a slider goes on; otherwise the element under it is hovered
-- the pointer's shape: two arrows across over a number that a drag changes and over a slider, and while either drags, as a divider's between
-- side-by-side panels (DESIGN 5, OpenECS DESIGN 4); gives back what the event's handler gave
function inside.cursor(panel, state, ...)
  local over = state.numberDrag and findById(state.root, state.numberDrag.id) or state.sliding and findById(state.root, state.sliding) or state.hover
  local wanted = over and ((over.isNumber and state.editing ~= over.id) or over.type == "slider") and "resizeX" or "default"

  -- a popup of ui's has no shape of its own: the core keeps its panel's
  if state.cursor ~= wanted and not state.popup then
    state.cursor = wanted
    panel.cursor = wanted
  end

  return ...
end

local function handlePointerMove(panel, state, x, y, shift)
  local root = state.root
  state.pointerX, state.pointerY = x, y

  -- the inspector names the element under the pointer, which may be another now
  if inspecting then
    panel:redraw()
  end

  -- the dragged scroll element may be gone since the press, when the view changed; the drag ends then
  local dragged = state.dragging and findById(root, state.dragging)
  state.dragging = dragged and state.dragging or nil

  if dragged then
    local node = dragged
    x, y = board.into(node, x, y)
    local _, length = thumb(node)
    local travel = node.layout.height - length

    if travel > 0 then
      state.scroll[node.id] = (y - node.layout.y - state.grab) / travel * (node.layout.contentHeight - node.layout.height)
    end

    panel:redraw()
    return true
  end

  -- a gradient's stop follows the pointer
  if state.gradientDrag then
    local node = findById(root, state.gradientDrag.id)

    if node then
      inside.gradientMove(state, node, board.into(node, x, y))
      panel:redraw()
    end

    return true
  end

  -- a curve's point follows the pointer
  if state.curveDrag then
    local node = findById(root, state.curveDrag.id)

    if node then
      inside.curveMove(state, node, board.into(node, x, y))
      panel:redraw()
    end

    return true
  end

  local drag = state.numberDrag

  if drag then
    local node = findById(root, drag.id)
    local moved = node and board.into(node, x, y) - drag.x or 0

    -- a drag of a few units, so a click that shakes is still a click; then each unit is a step, or a tenth of one with Shift
    if node and (drag.moved or math.abs(moved) > NUMBER_DRAG_START) then
      drag.moved = true
      local step = (node.step and node.step > 0) and node.step or 1
      local number = snapNumber(node, drag.value + moved * step * (shift and 0.1 or 1))

      if number ~= drag.shown then
        drag.shown = number
        node.onChange(formatNumber(number), true)
        panel:redraw()
      end
    end

    return true
  end

  if state.selecting then
    local node = findById(root, state.selecting)

    if node and state.editing == node.id then
      state.cursorPosition = positionAt(node, state.typed, textStart(node, state), (board.into(node, x, y)))
    end

    panel:redraw()
    return true
  end

  if state.sliding then
    local node = findById(root, state.sliding)

    if node then
      slide(state, node, (board.into(node, x, y)))
    end

    panel:redraw()
    return true
  end

  if state.boardDrag then
    return board.drag(panel, state, x, y)
  end

  -- a press on an item of a list with onDrag, or on another element with onDrag, and a move of the drag threshold, drag what onDrag gives as
  -- the core's data; a pin's drag draws its wire to the pointer
  local itemDrag = state.itemDrag

  if itemDrag and math.abs(x - itemDrag.x) + math.abs(y - itemDrag.y) > (tonumber(ecs.setting.get("ecs.dragThreshold")) or 8) then
    local source = findById(root, itemDrag.element or itemDrag.list)
    state.itemDrag = nil
    local dataType, value = nil, nil

    if source and itemDrag.element then
      dataType, value = source.onDrag()
    elseif source and source.onDrag then
      dataType, value = source.onDrag(itemDrag.index)
    end

    -- a popup's elements drag as a panel's do, from the popup (OpenECS DESIGN 4.6)
    if dataType then
      state.pressed = nil

      if source.type == "pin" and source.layout.board then
        board.startWire(state, source, dataType, value)
      end

      panel:startDrag(dataType, value)
      return true
    end
  end

  local hover = find(root, x, y, interactive)

  if hover ~= state.hover or (hover and hover.type == "selector") then
    state.hover = hover
    panel:redraw()
  end

  return hover ~= nil
end

-- a press on a scroll bar grabs its thumb, or moves the thumb there first
local function grabScrollbar(panel, state, scroll, y)
  local box = scroll.layout
  local start, length = thumb(scroll)

  if y < start or y >= start + length then
    local travel = box.height - length
    state.scroll[scroll.id] = travel > 0 and (y - box.y - length / 2) / travel * (box.contentHeight - box.height) or 0
    start = box.y + (y - box.y - length / 2)
  end

  state.dragging, state.grab = scroll.id, y - start
  panel:redraw()
  return true
end

-- gives a list's onSelect an item that a press chose, and how: "toggle" with Ctrl, to add it to the chosen ones or take it out,
-- and "range" with Shift, with the items from the first chosen one to it, in the order shown
local function selectItem(list, index, how)
  local between = nil

  if how == "range" then
    local from = list.selected or index
    between = {}

    for other = from, index, from <= index and 1 or -1 do
      between[#between + 1] = other
    end
  end

  call(list.onSelect, index, how, between)
end

-- a press of the first button: a list's item under it is chosen and its list gets the keys, and the element under it is pressed and gets them
local function handlePointerDown(panel, state, event, x, y)
  local root = state.root
  -- a press with Ctrl, Shift or Alt changes the choice, so its click is no part of a double click
  state.pressModified = event.ctrl or event.shift or event.alt
  -- the press's place in a row of quick presses, as the system counts them, which makes a double click: not a timer of ui's own, so a test's
  -- clicks count alike on a slow computer
  state.pressClicks = event.clicks or 1
  local scroll = find(root, x, y, scrollable)
  local scrollX, scrollY = x, y

  if scroll then
    scrollX, scrollY = board.into(scroll, x, y)
  end

  if scroll and scrollX >= scroll.layout.x + scroll.layout.width - size.scrollbarWidth then
    return grabScrollbar(panel, state, scroll, scrollY)
  end

  -- a press on a board chooses and moves its blocks, but on an element in a block, which takes it as elsewhere
  local onBoard = find(root, x, y, function(candidate)
    return candidate.type == "board"
  end)

  if onBoard and board.press(panel, state, event, onBoard, x, y) then
    return true
  end

  -- a press on a list's item chooses it; the element under the pointer still gets the press. A tree's mark keeps the choice.
  local item = find(root, x, y, isListItem)
  local keeps = find(root, x, y, function(node)
    return node.keepsChoice == true
  end)

  local how = event.shift and "range" or event.ctrl and "toggle" or nil
  -- a plain press on one of several chosen items that drag keeps them chosen, so a drag carries them all, as a board's blocks; its release
  -- without a drag chooses it alone (DESIGN 5)
  local among = item and not how and item.list.onDrag and item.chosen and (item.list.chosenCount or 1) > 1

  if item and not keeps and not among and (how or item.itemIndex ~= item.list.selected or (item.list.chosenCount or 1) > 1) then
    selectItem(item.list, item.itemIndex, how)
  end

  state.itemDrag = item and not keeps and item.list.onDrag and { list = item.list.id, index = item.itemIndex, x = x, y = y, alone = among or nil } or nil

  -- another element with onDrag, such as a board's pin, drags as an item does
  local source = not state.itemDrag and find(root, x, y, function(candidate)
    return candidate.onDrag ~= nil and not isList(candidate)
  end)

  if source then
    state.itemDrag = { element = source.id, x = x, y = y }
  end

  local node = find(root, x, y, interactive)

  if not node or not TAKES_TYPING[node.type] then
    leaveField(panel, state)
  end

  -- the pressed element gets the keys, without a ring, so Tab goes on from it; a press on an item gives the keys to its list
  local target = (node and not isListItem(node)) and node or item and item.list or node or scroll
  state.pressed = node
  state.keyTarget, state.showRing, state.keyColumn = target and target.id, false, 0

  if node and node.isNumber and state.editing ~= node.id then
    -- a press on a number that is not typed in waits: a drag sideways changes the number, and a release without one types in it
    leaveField(panel, state)
    state.numberDrag = { id = node.id, x = (board.into(node, x, y)), value = node.value, moved = false }
  elseif node and node.type == "field" then
    -- the press puts the cursor where it is, with Shift it selects up to there, and a drag selects
    local edited = state.editing == node.id
    local textX = textStart(node, state)
    startEditing(panel, state, node)
    local to = positionAt(node, state.typed, textX, (board.into(node, x, y)))
    state.anchor = (edited and event.shift) and (state.anchor or state.cursorPosition) or to
    state.cursorPosition, state.selecting = to, node.id
  elseif node and node.type == "key" then
    startEditing(panel, state, node)
  elseif node and node.type == "slider" then
    state.sliding, state.slid, state.slideStart = node.id, nil, node.value
    slide(state, node, (board.into(node, x, y)))
  elseif node and node.type == "curve" then
    local curveX, curveY = board.into(node, x, y)
    inside.curvePress(state, node, curveX, curveY, state.pressClicks or 1)
  elseif node and node.type == "gradient" then
    inside.gradientPress(state, node, (board.into(node, x, y)))
  end

  if node or item then
    panel:redraw()
  end

  return node ~= nil or item ~= nil
end

-- a release of the first button: a click is a press and a release on the same element
local function handlePointerUp(panel, state, x, y)
  local boardDrag = state.boardDrag
  state.boardDrag, state.wire = nil, nil

  if boardDrag then
    board.release(state, boardDrag)
    panel:redraw()
    return true
  end

  local pressed = state.pressed
  local drag = state.numberDrag
  local slid = state.sliding and findById(state.root, state.sliding)
  -- a curve's drag gives the points that it ends on to onSubmit
  local curveDrag = state.curveDrag
  local curve = curveDrag and findById(state.root, curveDrag.id)
  state.curveDrag = nil

  if curve and curveDrag.moved then
    inside.curveGive(curve, curveDrag.points, false, true)
  end
  -- a gradient's drag gives the stops that it ends on, without the one dragged off the bar
  local gradientDrag = state.gradientDrag
  local ramp = gradientDrag and findById(state.root, gradientDrag.id)
  state.gradientDrag = nil

  if ramp and gradientDrag.moved then
    inside.gradientGive(ramp, inside.gradientKept(gradientDrag), false, true)

    if gradientDrag.off then
      call(ramp.onSelect, nil)
    end
  end
  -- a press on one of several chosen items that did not drag chooses it alone
  local unmoved = state.itemDrag
  state.pressed, state.dragging, state.sliding, state.selecting, state.numberDrag, state.itemDrag = nil, nil, nil, nil, nil, nil
  local node = find(state.root, x, y, interactive)
  local pressedList = unmoved and unmoved.alone and findById(state.root, unmoved.list)

  if pressedList then
    selectItem(pressedList, unmoved.index, nil)
    panel:redraw()
  end

  -- a drag gives its last number to onSubmit; a press that did not drag types in the number, with the cursor where it was pressed
  local dragged = drag and findById(state.root, drag.id)

  -- a slider gives the value that its press ended on to onSubmit
  if slid and slid.type == "slider" then
    call(slid.onSubmit, state.slid or slid.value)
  end

  state.slid = nil

  if dragged and drag.moved then
    dragged.onSubmit(formatNumber(drag.shown or drag.value))
  elseif dragged then
    startEditing(panel, state, dragged)
    state.cursorPosition = positionAt(dragged, state.typed, textStart(dragged, state), drag.x)
  end

  if pressed and node and node.id == pressed.id and node.type == pressed.type and not TAKES_TYPING[node.type] and node.type ~= "slider" and node.type ~= "curve" and node.type ~= "gradient" then
    activate(panel, state, node, x, y, state.pressClicks)

    if state.pressModified then
      state.lastClick = nil
    else
      inside.openOnSecondClick(state, node, state.pressClicks)
    end
  end

  panel:redraw()
  return pressed ~= nil
end

-- a press of the right button on a list's item that is not chosen chooses it alone, so the menu that the release opens is about it
local function handleMenuDown(panel, state, x, y)
  local item = find(state.root, x, y, isListItem)
  local onBoard = not item and find(state.root, x, y, function(node)
    return node.type == "board"
  end)

  -- so does a press on a board's block
  if onBoard then
    local block = board.blockAt(onBoard, x, y)

    if block and not onBoard.layout.chosen[block] then
      call(onBoard.onSelect, block, nil, nil)
      panel:redraw()
      return true
    end
  end

  if item and not item.chosen then
    selectItem(item.list, item.itemIndex, nil)
    panel:redraw()
  end

  return item ~= nil
end

-- a release of the right button on a curve's point opens ui's menu of the point; elsewhere it gives the place to the innermost element under
-- it with onMenu, such as to open a menu there; a list gives its item under the place first, or nil beside its items
local function handleMenuUp(panel, state, x, y)
  if inside.curveMenu(panel, state, x, y) then
    return true
  end

  local node = find(state.root, x, y, function(node)
    return node.onMenu ~= nil or (isListItem(node) and node.list.onMenu ~= nil)
  end)

  if not node then
    return false
  end

  if node.onMenu == nil then
    node.list.onMenu(node.itemIndex, x, y)
  elseif isList(node) then
    node.onMenu(nil, x, y)
  elseif node.type == "board" then
    -- a board gives the block under the place too, or nil beside its blocks
    node.onMenu(x, y, board.blockAt(node, x, y))
  else
    node.onMenu(x, y)
  end

  return true
end

-- data dropped on the panel goes to the innermost element under it with onDrop; a list gives its item under the place, or nil beside its
-- items, and where on the item it landed: before it in its upper half and after it in its lower half, or for a tree before it in its upper
-- quarter, after it in its lower quarter and into it between. The element's onDragOver, with what onDrop would get, refuses the landing with
-- false, or gives an item another place. While data is dragged over the panel, the same element keeps the mark of where it would land, which
-- paint draws, until the data leaves
local function handleDrop(panel, state, x, y, event)
  local node = event.type ~= "dragLeave" and find(state.root, x, y, function(node)
    return node.onDrop ~= nil or (isListItem(node) and node.list.onDrop ~= nil)
  end) or nil
  local where = nil
  -- a board gives the block under the place too, or nil beside its blocks
  local block = node and node.type == "board" and board.blockAt(node, x, y) or nil

  -- a pin's wire follows the pointer over its panel
  if state.wire and event.type ~= "drop" then
    state.wire.x, state.wire.y = event.type == "dragOver" and x or nil, y
    panel:redraw()
  end

  -- the place in the element's own units, which are a board's for a board and what its blocks hold
  if node then
    x, y = board.into(node, x, y)
  end

  if node and node.onDrop == nil then
    local box = node.layout
    local part = box.height > 0 and (y - box.y) / box.height or 0.5
    where = part < 0.5 and "before" or "after"

    if node.list.dropInto then
      where = part < 0.25 and "before" or part >= 0.75 and "after" or "into"
    end
  end

  -- the tool's answer: nil or true takes the landing as it is, false refuses it, and an item takes another place
  local answer = nil

  if not node then
    answer = false
  elseif where then
    answer = node.list.onDragOver and node.list.onDragOver(node.itemIndex, where, event.dataType, event.value)
  elseif isList(node) then
    answer = node.onDragOver and node.onDragOver(nil, nil, event.dataType, event.value)
  else
    answer = node.onDragOver and node.onDragOver(event.dataType, event.value, x, y, block)
  end

  ecs.check(answer == nil or answer == true or answer == false or answer == "before" or answer == "after" or answer == "into",
    "onDragOver gives nothing, true, false, \"before\", \"after\" or \"into\".")

  if answer == false then
    node = nil
  elseif where and type(answer) == "string" then
    where = answer
  end

  if event.type ~= "drop" then
    local mark = state.dropMark
    local shown = where or "into"

    if mark == nil and node or mark ~= nil and (node == nil or mark.id ~= node.id or mark.where ~= shown) then
      state.dropMark = node and { id = node.id, where = shown } or nil
      panel:redraw()
    end

    return node ~= nil
  end

  if not node then
    return false
  elseif where then
    node.list.onDrop(node.itemIndex, where, event.dataType, event.value)
  elseif isList(node) then
    node.onDrop(nil, nil, event.dataType, event.value)
  else
    node.onDrop(event.dataType, event.value, x, y, block)
  end

  return true
end

-- boards ---------------------------------------------------------------------

-- A board (DESIGN 5) keeps its view under its id: the point of the board at its top left, and its zoom. Its blocks are laid out at their
-- places in the board's units, and what they hold in the same units, each with layout.board, its board; contains and board.point move
-- a point of the panel into them, and the draw functions above move what they draw out of them

-- the grid's step of a board, or nil without one
function board.grid(node)
  if node.grid == nil then
    return 16
  end

  return node.grid and node.grid > 0 and node.grid or nil
end

-- the view that a board keeps under its id, made at its first show
function board.viewOf(state, id)
  state.boards = state.boards or {}
  local view = state.boards[id]

  if view == nil then
    view = { x = 0, y = 0, zoom = 1 }
    state.boards[id] = view
  end

  return view
end

-- a point of the panel as a point of a board
function board.point(on, x, y)
  local box = on.layout
  local view = box.view
  return view.x + (x - box.x) / view.zoom, view.y + (y - box.y) / view.zoom
end

-- a point of the panel in an element's own units: a board's and what its blocks hold are the board's, and the others' the panel's
function board.into(node, x, y)
  local on = node.type == "board" and node or node.layout.board

  -- a key gives no place
  if on and x and y then
    return board.point(on, x, y)
  end

  return x, y
end

-- an element's rectangle in the panel's units, where the board's view puts it
function board.panelRect(node)
  local box = node.layout
  local on = box.board

  if not on then
    return box.x, box.y, box.width, box.height
  end

  local at, view = on.layout, on.layout.view
  local zoom = view.zoom
  return at.x + (box.x - view.x) * zoom, at.y + (box.y - view.y) * zoom, box.width * zoom, box.height * zoom
end

-- a point in an element's units as a point of the panel
function board.toPanel(node, x, y)
  local on = node.layout.board

  if not on then
    return x, y
  end

  local at, view = on.layout, on.layout.view
  return at.x + (x - view.x) * view.zoom, at.y + (y - view.y) * view.zoom
end

-- where a popup of an element opens, below it or above it, in the panel's pixels
function board.anchor(node, scale)
  local x, y, _, height = board.panelRect(node)
  return { x = x * scale, y = y * scale, height = height * scale }
end

-- whether a block of a board is chosen
function board.chosen(block)
  local on = block.layout.board
  return on ~= nil and on.layout.chosen[block.id] == true
end

-- marks an element and what it holds as placed on a board, and keeps the board's pins by id
function board.adopt(node, on, pins)
  node.layout.board = on

  if node.type == "pin" then
    pins[node.id] = node
  end

  for _, child in ipairs(node.children or {}) do
    board.adopt(child, on, pins)
  end
end

-- a board's view moved and zoomed so that blocks show whole in the middle of it: the blocks of ids, or all
function board.fitView(node, view, ids)
  local wanted = nil

  if type(ids) == "table" then
    wanted = {}

    for _, id in ipairs(ids) do
      wanted[id] = true
    end
  end

  local left, top, right, bottom = math.huge, math.huge, -math.huge, -math.huge

  for _, block in ipairs(node.children) do
    if not wanted or wanted[block.id] then
      local box = block.layout
      left, top = math.min(left, box.x), math.min(top, box.y)
      right, bottom = math.max(right, box.x + box.width), math.max(bottom, box.y + box.height)
    end
  end

  if left > right then
    return
  end

  -- a margin of a grid's step, or of a block's padding without a grid, around them
  local margin = board.grid(node) or styles.item.padding
  local box = node.layout
  local width, height = right - left + 2 * margin, bottom - top + 2 * margin
  view.zoom = clamp(math.min(box.width / width, box.height / height), node.minZoom or 0.25, node.maxZoom or 2)
  view.x = (left + right) / 2 - box.width / view.zoom / 2
  view.y = (top + bottom) / 2 - box.height / view.zoom / 2
end

-- places the blocks of a board at their places, those that a drag moves where it moves them, and fits the view that ui.fit asked
function board.arrange(node, state)
  local layout = node.layout
  local view = board.viewOf(state, node.id)
  local chosen, selected = {}, node.selected

  if type(selected) == "table" then
    for _, id in ipairs(selected) do
      chosen[id] = true
    end
  elseif selected ~= nil then
    chosen[selected] = true
  end

  local drag = state.boardDrag
  local moving = drag and drag.board == node.id and drag.moved and drag.ids
  layout.chosen, layout.pins, layout.view = chosen, {}, view
  view.zoom = clamp(view.zoom, node.minZoom or 0.25, node.maxZoom or 2)

  for _, block in ipairs(node.children) do
    local box = block.layout
    local moved = moving and moving[block.id]
    arrange(block, block.x + (moved and drag.dx or 0), block.y + (moved and drag.dy or 0), box.naturalWidth, box.naturalHeight, state)
    board.adopt(block, node, layout.pins)
  end

  local fit = state.fits and state.fits[node.id]

  if fit then
    state.fits[node.id] = nil
    board.fitView(node, view, fit)
  end
end

-- the middle of a pin, in its board's units
function board.pinCentre(pin)
  local box = pin.layout
  return box.x + box.width / 2, box.y + box.height / 2
end

-- a wire's curve: it leaves its first point and reaches its last sideways, the way each side's pin faces, as a strip of triangles
board.WIRE_STEPS = 24

function board.paintWire(surface, x1, y1, out1, x2, y2, out2, color)
  local steps = board.WIRE_STEPS
  local reach = math.max(math.abs(x2 - x1) / 2, 2 * size.checkSize)
  local cx1, cx2 = x1 + (out1 and reach or -reach), x2 + (out2 and reach or -reach)
  local points, indices = ffi.new("float[?]", (steps + 1) * 4), ffi.new("uint32_t[?]", steps * 6)
  -- half its width: 1, and never below what keeps it 1.5 pixels wide when the board is zoomed out, else a nearly level wire's thin
  -- strip misses the pixels' middles along part of its length, and breaks
  local zoom = board.view and board.view.zoom or 1
  local half = math.max(1, 0.75 / zoom)

  -- a point of the curve, from 0 to 1
  local function at(t)
    local u = 1 - t
    local a, b, c, d = u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t
    return a * x1 + b * cx1 + c * cx2 + d * x2, (a + b) * y1 + (c + d) * y2
  end

  for i = 0, steps do
    local x, y = at(i / steps)
    -- across the curve, along the line between the points before and after
    local beforeX, beforeY = at(math.max(0, i - 1) / steps)
    local afterX, afterY = at(math.min(steps, i + 1) / steps)
    local dx, dy = afterX - beforeX, afterY - beforeY
    local length = math.sqrt(dx * dx + dy * dy)
    local nx, ny = 0, half

    if length > 0 then
      nx, ny = -dy / length * half, dx / length * half
    end

    points[i * 4], points[i * 4 + 1], points[i * 4 + 2], points[i * 4 + 3] = x + nx, y + ny, x - nx, y - ny

    if i > 0 then
      local first, place = (i - 1) * 2, (i - 1) * 6
      indices[place], indices[place + 1], indices[place + 2] = first, first + 1, first + 2
      indices[place + 3], indices[place + 4], indices[place + 5] = first + 1, first + 3, first + 2
    end
  end

  draw.triangles(surface, points, indices, color)
end

-- the lines of a board's grid, across its view; lines closer than a grid's step at zoom 1 are drawn every second step, or fourth, and so on
function board.paintGrid(node, surface)
  local box, view = node.layout, node.layout.view
  local step = board.grid(node)

  if not step or step <= 0 then
    return
  end

  while step * view.zoom < board.grid(node) do
    step = step * 2
  end

  local across = step * view.zoom
  local x = box.x + (math.ceil(view.x / step) * step - view.x) * view.zoom
  local y = box.y + (math.ceil(view.y / step) * step - view.y) * view.zoom

  while x < box.x + box.width do
    draw.fill(surface, x, box.y, 1, box.height, "tabRow")
    x = x + across
  end

  while y < box.y + box.height do
    draw.fill(surface, box.x, y, box.width, 1, "tabRow")
    y = y + across
  end
end

-- what board.paint clips: the grid, then, where the view puts them, the wires, the blocks in view with a frame around the chosen ones, the
-- wire that a pin's drag draws, and the rectangle that a drag chooses with
function inside.board()
  local node, surface, state = inside.arguments()
  local box, view = node.layout, node.layout.view
  local zoom = view.zoom
  board.paintGrid(node, surface)
  board.view = { x = box.x - view.x * zoom, y = box.y - view.y * zoom, zoom = zoom }
  local pins = box.pins

  for _, wire in ipairs(node.wires or {}) do
    local from, to = pins[wire.from], pins[wire.to]

    if from and to then
      local x1, y1 = board.pinCentre(from)
      local x2, y2 = board.pinCentre(to)
      board.paintWire(surface, x1, y1, from.side ~= "in", x2, y2, to.side == "out", wire.color or from.color or "accent")
    end
  end

  local left, top = view.x, view.y
  local right, bottom = left + box.width / zoom, top + box.height / zoom

  for _, block in ipairs(node.children) do
    local at = block.layout

    if at.x < right and at.x + at.width > left and at.y < bottom and at.y + at.height > top then
      paint(block, surface, state)

      if box.chosen[block.id] then
        draw.roundedOutline(surface, at.x - 1, at.y - 1, at.width + 2, at.height + 2, size.radius + 1, 2, "accent")
      end
    end
  end

  -- a pin's drag draws its wire to the pointer: from it when it is an output, and to it when it is an input
  local wire = state.wire
  local from = wire and wire.board == node.id and wire.x and pins[wire.from]

  if from then
    local x1, y1 = board.pinCentre(from)
    local x2, y2 = board.point(node, wire.x, wire.y)

    if from.side == "in" then
      board.paintWire(surface, x2, y2, true, x1, y1, false, from.color or "accent")
    else
      board.paintWire(surface, x1, y1, true, x2, y2, false, from.color or "accent")
    end
  end

  local drag = state.boardDrag

  if drag and drag.board == node.id and drag.rect then
    local x, y = math.min(drag.x, drag.toX), math.min(drag.y, drag.toY)
    draw.outline(surface, x, y, math.abs(drag.toX - drag.x), math.abs(drag.toY - drag.y), 1 / zoom, "accent")
  end

  board.view = nil
end

function board.paint(node, surface, state)
  local box = node.layout
  inside.clip(surface, box.x, box.y, box.width, box.height, inside.board, node, state)
  board.view = nil
end

-- a pin: a dot, or a triangle that points along the flow, larger under the pointer. While a pin's wire is dragged, the pins that would take
-- it show a ring, and the others are dimmed
function board.paintPin(node, surface, state, hover)
  local box = node.layout
  local x, y = box.x + box.width / 2, box.y + box.height / 2
  local wire = state.wire
  local accepted = wire and wire.accepted
  local color = node.color or "accent"
  local half = box.width * ((hover or state.pressed == node) and 0.4 or 0.3)

  if accepted and node.id ~= wire.from then
    if accepted[node.id] then
      draw.circle(surface, x, y, box.width / 2, 1, "text")
    else
      color = "textDim"
    end
  end

  if node.shape == "triangle" then
    triangle(surface, x - half, y - half, x - half, y + half, x + half, y, color)
  else
    draw.circle(surface, x, y, half, 0, color)
  end
end

-- a press of the first button on a board, but on an element in a block, which takes it as it would elsewhere: with Alt it moves the view, on
-- a block it chooses it and starts to move the chosen blocks, and beside the blocks it starts a rectangle that chooses. A press on an element in
-- a block chooses the block too. Whether the board took the press
function board.press(panel, state, event, node, x, y)
  local block = find(node, x, y, function(candidate)
    return candidate.type == "block"
  end)
  local control = find(node, x, y, interactive)
  local chosen = node.layout.chosen
  local how = (event.shift or event.ctrl) and "toggle" or nil

  -- an element in a block takes its press with Alt too, such as a pin that a click with Alt unwires
  if event.alt and not (control and control.type ~= "block") then
    return board.pan(panel, state, node, x, y)
  end

  if control and control.type ~= "block" then
    if block and not chosen[block.id] then
      call(node.onSelect, block.id, how, nil)
    end

    return false
  end

  leaveField(panel, state)
  state.keyTarget, state.showRing, state.pressed = node.id, false, nil
  local bx, by = board.point(node, x, y)

  if block then
    call(node.onSelect, block.id, how, nil)

    if how or not chosen[block.id] then
      chosen = {}
    end

    -- the blocks that move: this one, with the chosen ones when it is one of them; a toggle that takes it out moves none
    if not (how and node.layout.chosen[block.id]) then
      local ids = { [block.id] = true }

      for id in pairs(chosen) do
        ids[id] = true
      end

      state.boardDrag = { board = node.id, block = block.id, ids = ids, x = bx, y = by, fromX = block.x, fromY = block.y, dx = 0, dy = 0,
        moved = false, alone = how == nil and chosen[block.id] == true, clicks = event.clicks or 1, modified = event.ctrl or event.shift }
    end
  else
    state.boardDrag = { board = node.id, rect = true, x = bx, y = by, toX = bx, toY = by, add = event.shift or event.ctrl }
  end

  panel:redraw()
  return true
end

-- a press of the middle button, or of the first with Alt, on a board starts to move its view
function board.pan(panel, state, node, x, y)
  local view = node.layout.view
  state.boardDrag = { board = node.id, pan = true, x = x, y = y, viewX = view.x, viewY = view.y }
  panel:redraw()
  return true
end

-- a move of the pointer while a press on a board drags: the view moves, the rectangle grows, or the blocks move, by whole grid steps
function board.drag(panel, state, x, y)
  local drag = state.boardDrag
  local node = findById(state.root, drag.board)

  if not node then
    state.boardDrag = nil
    return false
  end

  local view = node.layout.view

  if drag.pan then
    view.x, view.y = drag.viewX - (x - drag.x) / view.zoom, drag.viewY - (y - drag.y) / view.zoom
  elseif drag.rect then
    drag.toX, drag.toY = board.point(node, x, y)
  else
    local bx, by = board.point(node, x, y)
    local dx, dy = bx - drag.x, by - drag.y

    if not drag.moved and (math.abs(dx) + math.abs(dy)) * view.zoom <= (tonumber(ecs.setting.get("ecs.dragThreshold")) or 8) then
      return true
    end

    -- the pressed block lands on the grid, and the others move as far
    local grid = board.grid(node)

    if grid and grid > 0 then
      dx = math.floor((drag.fromX + dx) / grid + 0.5) * grid - drag.fromX
      dy = math.floor((drag.fromY + dy) / grid + 0.5) * grid - drag.fromY
    end

    drag.moved, drag.dx, drag.dy = true, dx, dy
  end

  panel:redraw()
  return true
end

-- the release that ends a drag on a board: the moved blocks' places go to onMove, the rectangle's blocks to onSelect, and a click on a
-- chosen block chooses it alone, as a second click opens it
function board.release(state, drag)
  local node = findById(state.root, drag.board)

  if not node or drag.pan then
    return
  end

  if drag.rect then
    local left, right = math.min(drag.x, drag.toX), math.max(drag.x, drag.toX)
    local top, bottom = math.min(drag.y, drag.toY), math.max(drag.y, drag.toY)
    local clicked = (right - left + bottom - top) * node.layout.view.zoom <= (tonumber(ecs.setting.get("ecs.dragThreshold")) or 8)
    local ids, seen = {}, {}

    -- with Shift or Ctrl, the rectangle adds its blocks to the chosen ones
    if drag.add then
      for _, block in ipairs(node.children) do
        if node.layout.chosen[block.id] then
          ids[#ids + 1], seen[block.id] = block.id, true
        end
      end
    end

    for _, block in ipairs(node.children) do
      local box = block.layout

      if not clicked and not seen[block.id] and box.x < right and box.x + box.width > left and box.y < bottom and box.y + box.height > top then
        ids[#ids + 1] = block.id
      end
    end

    if not (clicked and drag.add) then
      call(node.onSelect, ids[1], "range", ids)
    end
  elseif drag.moved then
    local places = {}

    for _, block in ipairs(node.children) do
      if drag.ids[block.id] then
        places[block.id] = { x = block.x + drag.dx, y = block.y + drag.dy }
      end
    end

    call(node.onMove, places)
  else
    if drag.alone then
      call(node.onSelect, drag.block, nil, nil)
    end

    if drag.clicks >= 2 and not drag.modified then
      call(node.onOpen, drag.block)
    end
  end
end

-- the wheel on a board zooms it around the pointer, a step of a wheel by a fifth
function board.zoom(panel, node, x, y, steps)
  local view = node.layout.view
  local bx, by = board.point(node, x, y)
  local zoom = clamp(view.zoom * 1.2 ^ steps, node.minZoom or 0.25, node.maxZoom or 2)
  view.x, view.y, view.zoom = bx - (x - node.layout.x) / zoom, by - (y - node.layout.y) / zoom, zoom
  panel:redraw()
  return true
end

-- a key on a board that has the keys: the arrows move the chosen blocks a grid's step, or a unit without a grid, through onMove, and
-- Return gives the first chosen block to onOpen. Whether the board took it
board.ARROWS = { Left = { -1, 0 }, Right = { 1, 0 }, Up = { 0, -1 }, Down = { 0, 1 } }

function board.key(node, event)
  local chosen = node.layout.chosen
  local arrow = board.ARROWS[event.key]

  if arrow and not (event.ctrl or event.alt or event.shift) then
    local step = board.grid(node) or 1
    local places = nil

    for _, block in ipairs(node.children) do
      if chosen[block.id] then
        places = places or {}
        places[block.id] = { x = block.x + arrow[1] * step, y = block.y + arrow[2] * step }
      end
    end

    if places then
      call(node.onMove, places)
    end

    return places ~= nil
  elseif isEnter(event) then
    for _, block in ipairs(node.children) do
      if chosen[block.id] then
        call(node.onOpen, block.id)
        return true
      end
    end
  end

  return false
end

-- the id of a board's block at a point of the panel, or nil
function board.blockAt(node, x, y)
  local block = find(node, x, y, function(candidate)
    return candidate.type == "block"
  end)

  return block and block.id
end

-- a pin's drag draws its wire to the pointer, and asks each pin of its board with onDrop, once, whether it takes the dragged data there
function board.startWire(state, pin, dataType, value)
  local on = pin.layout.board
  local accepted = {}

  for id, other in pairs(on.layout.pins) do
    if other ~= pin and other.onDrop then
      local x, y = board.pinCentre(other)
      accepted[id] = not (other.onDragOver and other.onDragOver(dataType, value, x, y) == false)
    end
  end

  state.wire = { board = on.id, from = pin.id, accepted = accepted, x = state.pointerX, y = state.pointerY }
end

-- gives the keys to a panel's search field, the first if it has several, as ui.find does for the focused panel on its key, Ctrl+F
function inside.find(panel)
  local state = panel and panels[panel]
  local search = state and state.root and firstWhere(state.root, function(node)
    return node.isSearch == true
  end)

  if search then
    stopEditing(panel, state)
    state.keyTarget, state.showRing = search.id, false
    startEditing(panel, state, search)
    panel:redraw()
  end
end

-- handles a panel's event: calls the callbacks of the elements it reaches
local function handleEvent(panel, event)
  local state = panelState(panel)

  if not state.root then
    return false
  end

  textScale = state.scale

  -- a tooltip goes when anything but a move happens, such as the pointer leaving the panel, and follows the pointer onto other elements
  if event.type == "pointerMove" then
    followTooltip(panel, state, (event.x or 0) / state.scale, (event.y or 0) / state.scale)
  else
    hideTooltip(state)
  end

  if event.type == "keyDown" and event.key == "Escape" and inside.cancelDrag(panel, state) then
    return true
  end

  -- Tab leaves a field too
  if state.editing and (event.type == "text" or event.type == "keyDown" or event.type == "keyUp") and not (event.type == "keyDown" and event.key == "Tab") then
    return handleTyping(panel, state, event)
  end

  if event.type == "keyDown" then
    return handleKeyDown(panel, state, event)
  end

  -- pointer positions come in surface pixels, and the layout is in layout units
  local x, y = (event.x or 0) / state.scale, (event.y or 0) / state.scale

  if event.type == "pointerMove" then
    return inside.cursor(panel, state, handlePointerMove(panel, state, x, y, event.shift))
  elseif event.type == "pointerDown" and event.button == 1 then
    return inside.cursor(panel, state, handlePointerDown(panel, state, event, x, y))
  elseif event.type == "pointerUp" and event.button == 1 then
    return inside.cursor(panel, state, handlePointerUp(panel, state, x, y))
  elseif event.type == "pointerDown" and event.button == 3 then
    return handleMenuDown(panel, state, x, y)
  elseif event.type == "pointerUp" and event.button == 3 then
    return handleMenuUp(panel, state, x, y)
  elseif event.type == "drop" or event.type == "dragOver" or event.type == "dragLeave" then
    return handleDrop(panel, state, x, y, event)
  elseif event.type == "pointerDown" and event.button == 2 then
    -- the middle button moves a board's view
    local node = find(state.root, x, y, function(node)
      return node.type == "board"
    end)

    return node ~= nil and board.pan(panel, state, node, x, y)
  elseif event.type == "pointerUp" and event.button == 2 then
    local panned = state.boardDrag ~= nil
    state.boardDrag = nil
    return panned
  elseif event.type == "wheel" then
    -- the wheel scrolls the innermost scroll element under the pointer, or zooms the board
    local scroll = find(state.root, x, y, function(node)
      return scrollable(node) or node.type == "board"
    end)

    if scroll and scroll.type == "board" then
      return board.zoom(panel, scroll, x, y, event.scrollY)
    elseif scroll then
      state.scroll[scroll.id] = (state.scroll[scroll.id] or 0) - event.scrollY * size.wheelStep
      panel:redraw()
      return true
    end
  elseif event.type == "pointerLeave" then
    -- the pointer left the panel: no element is under it, and its tooltip went above
    state.pointerX, state.pointerY = nil, nil

    if state.hover then
      state.hover = nil
      panel:redraw()
    end

    return true
  elseif event.type == "unfocused" or event.type == "hidden" then
    leaveField(panel, state)
    -- a click in another panel comes between, so the next click here is a first one, not the second of a double click
    state.lastClick = nil
  end

  return false
end

-- services -------------------------------------------------------------------

local services = {}

-- gives each element without an id one from its parent's id and its place, so it stays the same from one draw to the next. An id that two
-- elements have is a misuse: clicks and keys would reach only the first. An element is shown once: one that a show had already, or that a
-- show recycled, is a misuse. It walks the tree with a stack, without recursion, which LuaJIT's traces would unroll
local assignIds

do
  local pending = {}

  function assignIds(root, seen)
    root.id = root.id or "root"
    pending[1] = root
    local count = 1

    while count > 0 do
      local node = pending[count]
      pending[count] = nil
      count -= 1

      if node.shown or node.type == nil then
        ecs.check(false, "An element is shown once, and lives until its panel's next show: a panel makes its elements again at each draw, and keeps none.")
      end

      node.shown = true
      local id = node.id

      if seen[id] then
        ecs.check(false, "Two elements of a panel have the id '" .. tostring(id) .. "'. Give each its own id.")
      end

      seen[id] = true
      local children = node.children

      -- the last child is pushed first, so the first is taken first, as a walk in order takes them
      if children then
        for i = #children, 1, -1 do
          local child = children[i]
          child.id = child.id or id .. "." .. (child.place or i)
          count += 1
          pending[count] = child
        end
      end
    end
  end
end

-- A list with anchor keeps its place when its items change, as a browser's scroll anchoring does: at its anchor's edge, "start" or
-- "end", it stays there, so new items there show, and anywhere else the item at the top of its view stays where it was. A scroll of
-- the user's since the last show wins. Whether a list moved, so the panel is arranged again
function inside.anchorLists(state)
  state.anchors = state.anchors or {}
  local moved = false

  for list in pairs(state.anchored) do
    local was, layout = state.anchors[list.id], list.layout
    local farthest = math.max(0, (layout.contentHeight or 0) - layout.height)

    if was and was.offset == layout.offset and not was.atEdge then
      local item = was.item and findById(list, was.item)
      local offset = item and clamp(layout.offset + item.layout.y - was.y, 0, farthest) or layout.offset

      if offset ~= layout.offset then
        state.scroll[list.id], moved = offset, true
      end
    elseif was and was.offset == layout.offset and was.atEdge and list.anchor == "end" and layout.offset ~= farthest then
      state.scroll[list.id], moved = farthest, true
    end
  end

  return moved
end

-- what each list with anchor shows after a show: its offset, whether it is at its anchor's edge, and the item at the top of its view
function inside.keepAnchors(state)
  for list in pairs(state.anchored) do
    local layout = list.layout
    local farthest = math.max(0, (layout.contentHeight or 0) - layout.height)
    local atEdge = list.anchor == "end" and layout.offset >= farthest - 0.5 or list.anchor == "start" and layout.offset <= 0.5
    local top, topIndex

    for index, item in pairs(list.items) do
      if item.layout.y + item.layout.height > layout.y and (not topIndex or index < topIndex) then
        top, topIndex = item, index
      end
    end

    state.anchors[list.id] = { offset = layout.offset, atEdge = atEdge, item = top and top.id, index = topIndex, y = top and top.layout.y }
  end
end

-- the item that a list with anchor keeps in place, while it is scrolled away from its anchor's edge and the user did not scroll it since
function services.anchored(panel, id)
  local state = panelState(panel)
  local was = state.anchors and state.anchors[id]

  if was and not was.atEdge and was.item and (state.scroll[id] or 0) == was.offset then
    return was.item
  end
end

-- the item that ui.anchored named is the list's item of a number now, as items came or went before it: the list's offset and the
-- heights it keeps move with it, so a long list builds the items around it, which ui.range gives
function services.anchorMoved(panel, id, index)
  local state = panelState(panel)
  local was = state.anchors and state.anchors[id]

  if not services.anchored(panel, id) or type(index) ~= "number" or index < 1 or index == was.index then
    return
  end

  local kept = listKept(state, id)
  local shift = index - was.index
  local before = itemSpan(kept, was.index, 0)
  local heights = {}

  for i, height in pairs(kept.heights) do
    if i + shift >= 1 then
      heights[i + shift] = height
    end
  end

  kept.heights, kept.known, kept.total = heights, 0, 0

  for _, height in pairs(heights) do
    kept.known, kept.total = kept.known + 1, kept.total + height
  end

  state.scroll[id] = math.max(0, was.offset + itemSpan(kept, index, 0) - before)
  was.offset, was.index = state.scroll[id], index
end

-- keeps each scroll element's offset as the layout kept it, from 0 to as far as its content goes, and the height of each list's view
local function keepScrollOffsets(node, state)
  if node.type == "scroll" then
    state.scroll[node.id] = node.layout.offset

    -- a scroll element on a board moves where the board's view puts it, so its pixels are not moved as it scrolls
    if not node.layout.board then
      state.scrolls[node.id] = node.layout
    end
  end

  if node.items then
    listKept(state, node.id).view = node.layout.height
  end

  for _, child in ipairs(node.children or {}) do
    keepScrollOffsets(child, state)
  end
end

-- lays out the elements in the panel's surface and draws them; call it from the panel's draw
-- what a show paints: the background, the elements, and the inspector over them
function inside.show(root, surface, state, width, height)
  draw.fill(surface, 0, 0, width, height, "panel")
  paint(root, surface, state)

  if inspecting then
    paintInspector(surface, state, width, height)
  end
end

function services.show(panel, surface, root)
  local state = panelState(panel)

  -- what the callbacks of described elements got and no one took is forgotten, so each draw takes only what came since the last: their
  -- macros took it while they described, before the show
  if next(state.taken) then
    state.taken = {}
  end

  -- a popup's elements are inside its background and its border, which its host chose: overlay and frame unless it gave others, as ui's
  -- other popups have, and none for false
  if state.popup then
    local look = state.popup
    local background, border = look.background, look.border
    background = background == nil and "overlay" or background or nil
    border = border == nil and "frame" or border or nil
    root = elements.column({ background = background, border = border, grow = 1 }, { root })
  end
  local width, height = surface.width / surface.scale, surface.height / surface.scale
  state.scale = surface.scale
  textScale = surface.scale

  if settingsChanged then
    settingsChanged = false
    fonts, measured, measuredCount, wrapped, wrappedCount = {}, {}, 0, {}, 0
    textSizeSetting = nil
    readSizes()
  end

  -- each tree made for this show builds its rows in view, which ui.range gives for its panel
  for _, tree in ipairs(spare.trees) do
    local first, last = services.range(panel, tree.id, tree.count)
    tree.fill(first, last)
  end

  clearTable(spare.trees)
  showCount += 1
  state.ids = state.ids or {}
  clearTable(state.ids)
  assignIds(root, state.ids)
  inside.foldSections(root, state, panel)
  state.anchored = state.anchored or {}
  clearTable(state.anchored)
  measure(root, state, width)
  arrange(root, 0, 0, width, height, state)

  -- a list with anchor keeps its place among items that came or went, so it is placed again where it was
  if inside.anchorLists(state) then
    arrange(root, 0, 0, width, height, state)
  end

  inside.keepAnchors(state)
  state.scrolls = {}
  keepScrollOffsets(root, state)
  state.height = height

  -- a long list whose built items do not reach the edges of its view, as items were shorter than the list guessed, is built again
  for _, list in ipairs(state.longLists or {}) do
    local top, bottom = list.items[list.first], list.items[list.last]
    local box = list.layout

    if top and bottom and ((list.first > 1 and top.layout.y > box.y) or (list.last < list.count and bottom.layout.y + bottom.layout.height < box.y + box.height)) then
      panel:redraw()
    end
  end

  state.longLists = nil

  -- an item that ui.revealItem scrolled to by its list's kept heights shows now, so it is scrolled to where it really is
  for id, index in pairs(state.revealed) do
    local list = findById(root, id)
    local item = list and list.items and list.items[index]

    if item or not list or index > (list.count or 0) then
      state.revealed[id] = nil
    end

    if item then
      local offset = state.scroll[id]
      scrollIntoView(state, list, item)

      if state.scroll[id] ~= offset then
        panel:redraw()
      end
    end
  end

  -- a popup has no grip, so only a panel tells the core where its controls are
  if not state.popup then
    inside.reportControls(panel, state, root, surface.scale, interactive)
  end

  -- the element under the pointer and the pressed element are found again in the new layout
  state.hover = state.hover and state.pointerX and find(root, state.pointerX, state.pointerY, interactive) or nil
  state.pressed = state.pressed and findById(root, state.pressed.id) or nil
  local previous = state.root
  state.root = root

  -- a dropdown's open choices close when the dropdown moves or goes, so they never hang where it was (openDropdown)
  local dropdown = state.dropdown
  if dropdown then
    local now = findById(root, dropdown.id)
    local anchor = now and board.anchor(now, state.scale)
    local was = dropdown.anchor

    if not anchor or math.abs(anchor.x - was.x) > 0.5 or math.abs(anchor.y - was.y) > 0.5 or math.abs(anchor.height - was.height) > 0.5 then
      state.dropdown = nil
      dropdown.popup:close()
    end
  end

  -- the part of the chosen item that Left and Right reached in the list that has the keys, which shows the ring; the column is kept as the
  -- choice moves, and an item with fewer parts shows it on its last
  local keyed = (state.keyColumn or 0) > 0 and keyList(state)
  local parts = keyed and keyed.id == state.keyTarget and rowParts(keyed, {})
  local part = parts and parts[math.min(state.keyColumn, #parts)]
  state.keyPart = part and part.id

  -- an element that ui.edit named before it was shown gets the keys now, or never
  if state.editAtShow then
    local id = state.editAtShow
    services.edit(panel, id)
    state.editAtShow = nil
  end

  -- the show is recorded, then drawn: all of it on a new surface, else only the rectangles around what changed since the last show
  local last, lastCount, lastClips = state.calls, state.callCount, state.clips
  recording, recorded, recordClip = state.spare or {}, 0, nil
  inside.clips, inside.clipped, inside.stack.top = state.spareClips or {}, 0, 0
  state.calls, state.spare, state.clips, state.spareClips = nil, nil, nil, nil

  local ok, message = pcall(inside.show, root, surface, state, width, height)

  local calls, count, clips = recording, recorded, inside.clips
  recording, recorded, recordClip, recordScroll, inside.clips, inside.clipped = nil, 0, nil, nil, nil, 0
  clearTable(inside.stack)
  inside.stack.top = 0

  if not ok then
    error(message, 0)
  end

  -- a scroll element that only scrolled moves its pixels, and the rest of the surface is compared as usual
  local moved, shift, box = movedScroll(state.shownScrolls, state.scrolls, surface.scale)
  local rects = surface.kept and last and moved and movedAreas(last, lastCount, calls, count, moved, shift, box)
  local areas = surface.kept and last and not rects and changedAreas(last, lastCount, calls, count)

  -- on the GPU, the images that the show draws keep their textures, and those that it no longer draws let them go (onGpu.keep)
  onGpu.shown = surface.type == "gpu" and {} or nil

  if not surface.kept or not last then
    replay(surface, calls, count, nil)
  elseif rects and box then
    drawn.move(surface, box[1], box[2], box[3] - box[1], box[4] - box[2], 0, -shift)
    local left, top, right, bottom = box[1], box[2], box[3], box[4]

    for _, rect in ipairs(rects) do
      replay(surface, calls, count, rect)
      left, top, right, bottom = math.min(left, rect[1]), math.min(top, rect[2]), math.max(right, rect[3]), math.max(bottom, rect[4])
    end

    reportChanged(surface, left, top, right, bottom)
  elseif areas then
    for _, area in ipairs(areas) do
      replay(surface, calls, count, area)
      reportChanged(surface, area[1], area[2], area[3], area[4])
    end
  else
    surface:changed(0, 0, 0, 0)
  end

  if onGpu.shown then
    local shown = onGpu.shown
    onGpu.shown = nil
    onGpu.keep(state.textures, shown)
    state.textures = shown
  end

  -- the last show's calls are compared with the next's, and the tables of the one before are reused for the next
  state.calls, state.callCount, state.spare, state.shownScrolls = calls, count, last, state.scrolls
  state.clips, state.spareClips = clips, lastClips

  -- an input method shows its candidates at the edited field's cursor
  local edited = state.editing and findById(root, state.editing)

  if edited and edited.type == "field" then
    local rect, scale = cursorRect(edited, state), surface.scale
    local zoom = edited.layout.board and edited.layout.board.layout.view.zoom or 1
    local x, y = board.toPanel(edited, rect.x, rect.y)
    panel:setTextInput(true, x * scale, y * scale, rect.width * zoom * scale, rect.height * zoom * scale)
  end

  -- the elements of the show before are no one's now, so new elements are made from their tables
  if previous then
    spare.recycle(previous)
  end
end

-- a setting may change a size or a font, so the next show reads them again
ecs.event.subscribe("ecs.settingChanged", function()
  settingsChanged = true
end)

-- turns the inspector on or off, for every panel that ui shows
-- gives copies of ui's own styles, so a plugin that changes one changes only its own
function services.styles()
  local copies = {}

  for name, style in pairs(styles) do
    copies[name] = shallowCopy(style)
  end

  return copies
end

function services.inspect()
  inspecting = not inspecting

  -- a panel whose plugin did not call ui.forget may be gone
  for panel in pairs(panels) do
    pcall(panel.redraw, panel)
  end
end

-- the element under the pointer in a panel, as the inspector names it, or nil
function services.inspected(panel)
  local node = inspected(panelState(panel))

  if not node then
    return nil
  end

  local box = node.layout
  return { type = node.type, id = node.id, x = box.x, y = box.y, width = box.width, height = box.height }
end

-- forgets a panel's state; call it from the panel's destroy
-- the sections of a panel that ui keeps closed, by id, which a panel that does not use ui.panelType saves and gives back itself (DESIGN 5)
function services.folds(panel)
  return panelState(panel).folds
end

function services.setFolds(panel, folds)
  panelState(panel).folds = type(folds) == "table" and folds or {}
  panel:redraw()
end

function services.forget(panel)
  -- the core closes a closing panel's tooltip, so its timer only stops
  if panels[panel] and panels[panel].tooltipTimer then
    panels[panel].tooltipTimer:stop()
  end

  -- the textures of the images that only this panel showed are freed
  if panels[panel] then
    onGpu.keep(panels[panel].textures, nil)
  end

  panels[panel] = nil
end

-- opens a popup below an anchor of a panel, as a panel's openPopup does, that shows elements as a panel of ui.panelType does: its draw shows
-- what desc.view gives, its event gives each event to ui first and desc.event the events ui did not take, and desc.closed runs when it closes,
-- after ui forgets it. It is a menu, so it takes the keys while it is the newest, Escape closes it, and a press outside it too; desc.edit
-- names the element that gets the keys at its first show, such as a field, which then takes typed text (5). The popup is the host of its
-- elements, in place of a panel: ui's functions that take a panel take it as popupEdit, popupTake and the others do
function services.popup(panel, desc)
  ecs.check(type(desc) == "table" and type(desc.view) == "function", "ui.popup needs view, a function that gives the popup's elements.")
  local popup, message
  popup, message = panel:openPopup({
    type = "menu",
    anchor = desc.anchor,
    width = desc.width,
    height = desc.height,
    draw = function(surface)
      services.show(popup, surface, desc.view(surface))
    end,
    event = function(event)
      if not handleEvent(popup, event) and desc.event then
        desc.event(event)
      end
    end,
    closed = function()
      services.forget(popup)

      if desc.closed then
        desc.closed()
      end
    end,
  })

  if popup then
    services.hostPopup(popup, desc)
  end

  return popup, message
end

-- the dropdown's choices and the colour picker, above, are ui.popup's too
inside.popup = services.popup

-- marks a popup as the host of ui's elements, as ui.popup and Ui_OpenPopup open it, with its look: its background and its border, a colour,
-- nil for overlay and frame, or false for none; and gives look.edit, an element of it, the keys at its first show
function services.hostPopup(popup, look)
  look = look or {}
  panelState(popup).popup = { background = look.background, border = look.border }

  if look.edit then
    services.edit(popup, look.edit)
  end
end

-- completes a panel type's description with ui's part: its draw shows what view gives, its event gives each event to ui first and the
-- type's own event the events ui did not take, and its destroy forgets the panel before the type's own destroy. Each panel's state is the
-- type's own, which its create gives, kept with the panel, so the type's functions get their own state, as C's Ui_PanelType does. The plugin
-- registers what it gives with ecs.panel.registerType, so the type is the plugin's own.
-- the surface that ui.panelType gives its panels now: "gpu" when the setting ui.gpu is on and gpu can draw, else "pixels"
function services.surfaceType()
  return ecs.setting.get("ui.gpu") and onGpu.available() and "gpu" or "pixels"
end

function services.panelType(desc)
  ecs.check(type(desc) == "table" and type(desc.view) == "function", "ui.panelType needs view, a function that gives the panel's elements.")
  ecs.check(desc.draw == nil, "ui.panelType draws the panel itself; a panel type built with it gives view, not draw.")
  local completed = {}

  for key, value in pairs(desc) do
    completed[key] = value
  end

  local create, view, event, destroy, saveState, save = desc.create, desc.view, desc.event, desc.destroy, desc.saveState, desc.save
  completed.view = nil

  -- the setting ui.gpu puts the panels on the GPU, where gpu can draw; a type that asks for the GPU itself is on it either way
  if services.surfaceType() == "gpu" then
    completed.surface = "gpu"
  end

  -- the panel's saved state holds ui's part, which sections are closed, beside the type's own, once a section is closed (DESIGN 5)
  function completed.create(panel, saved, version)
    if type(saved) == "table" and type(saved.ui) == "table" then
      panelState(panel).folds = type(saved.ui.folds) == "table" and saved.ui.folds or {}
      saved = saved.own
    end

    return { panel = panel, own = create and create(panel, saved, version) }
  end

  function completed.draw(made, surface)
    services.show(made.panel, surface, view(made.own, surface))
  end

  function completed.event(made, panelEvent)
    if not handleEvent(made.panel, panelEvent) and event then
      event(made.own, panelEvent)
    end
  end

  function completed.destroy(made)
    services.forget(made.panel)

    if destroy then
      destroy(made.own)
    end
  end

  function completed.saveState(made)
    local own = saveState and saveState(made.own)
    local folds = panelState(made.panel).folds

    if next(folds) == nil then
      return own
    end

    return { ui = { folds = folds }, own = own }
  end

  completed.save = save and function(made)
    return save(made.own)
  end

  return completed
end

-- the rectangle of an element in the last layout, in layout units
function services.rect(panel, id)
  local root = panelState(panel).root
  local node = root and findById(root, id)

  if not node then
    return nil
  end

  local x, y, width, height = board.panelRect(node)
  return { x = x, y = y, width = width, height = height }
end

-- moves and zooms a board's view at its next show so that blocks show whole in it: those of ids, or all of them (DESIGN 5)
function services.fit(panel, id, ids)
  local state = panelState(panel)
  state.fits = state.fits or {}
  state.fits[id] = ids or true
  panel:redraw()
end

-- a point of a panel as a point of its board, such as where onMenu's menu opens, to put a block there; the point itself without the board
function services.boardPoint(panel, id, x, y)
  local root = panelState(panel).root
  local node = root and findById(root, id)

  if not (node and node.type == "board" and node.layout.view) then
    return x, y
  end

  return board.point(node, x, y)
end

-- the id of the field or key element that is edited, or nil
function services.focus(panel)
  return panelState(panel).editing
end

-- the id of the element whose tooltip shows, or nil
function services.tooltip(panel)
  local state = panelState(panel)
  return state.tooltipShown and state.tooltip or nil
end

-- gives a field, a key element or a list the keys, as a click on it does; before the panel's first show, the element gets them at that show
function services.edit(panel, id)
  local state = panelState(panel)
  local node = state.root and findById(state.root, id)
  state.editAtShow = not node and id or nil

  -- the keyboard's target follows, without its ring, as after a click
  if node and TAKES_TYPING[node.type] then
    textScale = state.scale
    state.keyTarget, state.showRing, state.keyColumn = node.id, false, 0
    startEditing(panel, state, node)
    panel:redraw()
  elseif node and isList(node) then
    stopEditing(panel, state)
    state.keyTarget, state.showRing, state.keyColumn = node.id, false, 0
    panel:redraw()
  end
end

-- scrolls a scroll element so that one of its children shows, or a tree so that one of its nodes does
function services.reveal(panel, scrollId, childId)
  local state = panelState(panel)
  local scroll = state.root and findById(state.root, scrollId)
  local child = scroll and findById(scroll, childId)

  if not child and scroll and scroll.tree then
    for index, id in ipairs(scroll.tree.ids) do
      -- a node of a long tree that is not built is scrolled to by its number
      if id == childId and not scroll.items[index] then
        revealItem(state, scroll, index)
        panel:redraw()
        return
      end

      child = child or (id == childId and scroll.items[index]) or nil
    end
  end

  if child then
    scrollIntoView(state, scroll, child)
    panel:redraw()
  end
end

-- the items of a long list that are in view, or near it, so a panel builds only those: first and last are numbers from 1, and last is less than
-- first when none shows
function services.range(panel, id, count)
  local state = panelState(panel)
  local kept = listKept(state, id)
  local offset, view = state.scroll[id] or 0, kept.view > 0 and kept.view or state.height
  local first, last, top = 1, 0, 0

  -- a panel not shown yet builds every item once, so the list learns its heights
  if not view then
    return 1, count
  end

  for i = 1, count do
    local bottom = top + itemHeight(kept, i)

    if bottom < offset - view / 2 then
      first = i + 1
    elseif top > offset + view * 1.5 then
      break
    end

    last, top = i, bottom + kept.gap
  end

  return first, math.max(last, first - 1)
end

-- scrolls a list so that an item shows, by its number, whether it is built or not
function services.revealItem(panel, id, index)
  local state = panelState(panel)
  local list = state.root and findById(state.root, id)

  if list and list.items and index >= 1 and index <= list.count then
    revealItem(state, list, index)
    panel:redraw()
  end
end

-- descriptions, for plugins in C -------------------------------------------

-- the functions of plugins in C that call their C callbacks, by the number ui.dispatcher gave each, which their descriptions name
services.callers = {}

-- a Lua function for a C function that a description gives as { caller, token }: it gives the C plugin's caller the token
-- and a table of what the callback gets, and gives back what the C function answered; nil for anything else
function services.callC(given)
  if type(given) ~= "table" then
    return nil
  end

  local call, token = services.callers[given.caller], given.token
  ecs.check(call ~= nil and type(token) == "string", "A described callback names a caller that ui.dispatcher gave, and its token.")
  return function(args)
    return call(token, args)
  end
end

-- a described element's C functions, as the Lua functions that its element takes: a list, a table and a tree give an item and where; another
-- element gives the place
function services.describedFunctions(props, items)
  local onDrag, onDragOver, onDrop, onMenu = services.callC(props.onDrag), services.callC(props.onDragOver), services.callC(props.onDrop), services.callC(props.onMenu)
  local id = props.id

  -- an item's drag gives the item, and another element's its id
  props.onDrag = onDrag and function(item)
    local got = onDrag({ item = items and item or id })

    if got then
      return got.type, got.value
    end
  end or nil

  if items then
    props.onDragOver = onDragOver and function(item, where, dataType, value)
      return onDragOver({ item = item, where = where, dataType = dataType, value = value })
    end
    props.onDrop = onDrop and function(item, where, dataType, value)
      onDrop({ item = item, where = where, dataType = dataType, value = value })
    end
    props.onMenu = onMenu and function(item, x, y)
      onMenu({ item = item, x = x, y = y })
    end
  else
    -- a board gives the block under the place as the item, and another element its id
    props.onDragOver = onDragOver and function(dataType, value, x, y, block)
      return onDragOver({ item = block or id, dataType = dataType, value = value, x = x, y = y })
    end
    props.onDrop = onDrop and function(dataType, value, x, y, block)
      onDrop({ item = block or id, dataType = dataType, value = value, x = x, y = y })
    end
    props.onMenu = onMenu and function(x, y, block)
      onMenu({ item = block or id, x = x, y = y })
    end
  end
end

-- the callbacks of each type of element; a described element with an id keeps what they get, for ui.take, as its macro takes them at the next draw
local CALLBACKS = {
  button = { "onClick" },
  toggle = { "onChange" },
  slider = { "onChange", "onSubmit" },
  selector = { "onChange" },
  tabs = { "onChange" },
  dropdown = { "onChange" },
  number = { "onChange", "onSubmit" },
  key = { "onChange" },
  field = { "onChange", "onSubmit" },
  path = { "onChange", "onSubmit" },
  search = { "onChange", "onSubmit" },
  list = { "onSelect" },
  table = { "onSelect" },
  tree = { "onSelect", "onToggle", "onMark" },
  board = { "onSelect", "onMove" },
  section = { "onChange" },
  color = { "onChange" },
  curve = { "onChange", "onSubmit" },
  gradient = { "onSelect", "onChange", "onSubmit" },
}

-- the callbacks that an element keeps only when its props have them as true, since they change how it behaves: a clicked column or row is
-- a button, and a list with onClick or onOpen highlights the item under the pointer and gives Return to them
local ASKED = {
  column = { "onClick" },
  row = { "onClick" },
  list = { "onClick", "onOpen" },
  table = { "onClick", "onOpen", "onSort" },
  tree = { "onClick", "onOpen" },
  board = { "onOpen" },
}

-- what each type's element function takes besides its props: its children, a value, choices, columns and rows, or nodes; the others take a value
local TAKES = {
  column = "children", row = "children", scroll = "children", list = "children",
  selector = "choices", tabs = "choices", dropdown = "choices",
  table = "table", tree = "tree", section = "section", property = "property", notice = "notice", separator = "none", space = "none", board = "board", block = "block",
}

-- the props a description may have: those of ui.Props and of each element's, without the callbacks, and what asks for one
local DESCRIBED = {}

for name in ("id style width height grow stretch padding gap align background hoverBackground border color size font tooltip tooltips keys selectable title selected "
  .. "sort ascending vertical wrap label look min max step digits smooth columns rows valid alpha secret disabled placeholder dialog pattern results folders count first wrapMark maxLines gutter anchor onClick onOpen onSort "
  .. "slot icon fold fill unit note marquee "
  .. "side shape grid minZoom maxZoom onDrag onDragOver onDrop onMenu"):gmatch("%S+") do
  DESCRIBED[name] = true
end

-- an element from a description, built with the element functions, as Lua code builds it
local function build(panel, description)
  local props = shallowCopy(description.props)

  -- a prop ui does not know is a mistake of the code that describes, such as a name that ui.h and ui no longer share
  for name in pairs(props) do
    if not DESCRIBED[name] then
      ecs.check(false, ("A described '%s' has the prop '%s', which ui does not know."):format(tostring(description.type), tostring(name)))
    end
  end

  local elementType = description.type

  -- a pin's id is its value, which its callbacks give C as the item
  if elementType == "pin" then
    props.id = description.value
  end

  services.describedFunctions(props, elementType == "list" or elementType == "table" or elementType == "tree")
  local callbacks = shallowCopy(CALLBACKS[elementType] or {})

  for _, callback in ipairs(ASKED[elementType] or {}) do
    if props[callback] == true then
      callbacks[#callbacks + 1] = callback
    end
  end

  -- a field with valid = false refuses the submit, as a Lua onSubmit that returns false does
  local refuses = (elementType == "field" or elementType == "path") and props.valid == false

  for _, callback in ipairs(callbacks) do
    local id = props.id
    props[callback] = nil

    if refuses and callback == "onSubmit" then
      props.onSubmit = function()
        return false
      end
    elseif id then
      -- onToggle gets a node's new state second, onChange whether a drag gave the value, and onMark a mark's id second and its new state third
      props[callback] = function(value, second, third)
        local taken = panelState(panel).taken

        if callback == "onMark" then
          taken[id .. "\0" .. callback] = { value = value, mark = second, on = third }
        elseif elementType == "board" and callback == "onSelect" then
          -- a board's choice: a block's id, how it chose, and the blocks between
          taken[id .. "\0" .. callback] = { value = value, how = second, between = third }
        elseif callback == "onChange" then
          taken[id .. "\0" .. callback] = { value = value, dragging = second == true }
        else
          taken[id .. "\0" .. callback] = { value = value, open = second }
        end

        panel:redraw()
      end
    end
  end

  -- a described text with a link keeps the link a click gave, under its id, or under "" without one, so a panel takes the links of every text,
  -- such as markdown's; a text without a link takes no keys
  if elementType == "text" and type(description.value) == "table" then
    for _, span in ipairs(description.value) do
      if type(span) == "table" and span.link then
        local key = (props.id or "") .. "\0onLink"

        props.onLink = function(value)
          panelState(panel).taken[key] = { value = value }
          panel:redraw()
        end

        break
      end
    end
  end

  local takes = TAKES[elementType]
  local make = elements[elementType]
  if not make then
    ecs.check(false, ("There is no element of type '%s'."):format(tostring(elementType)))
  end

  if takes == "children" then
    local children = {}

    for i, child in ipairs(description.children or {}) do
      children[i] = build(panel, child)
    end

    return make(props, children)
  elseif takes == "choices" then
    return make(description.selected, description.choices, props)
  elseif takes == "table" then
    return make(description.columns, description.rows, props)
  elseif takes == "tree" then
    props.open, props.selected = description.open, description.selected
    return make(description.nodes, props)
  elseif takes == "section" then
    local children = {}

    for i, child in ipairs(description.children or {}) do
      children[i] = build(panel, child)
    end

    props.open = description.open
    return make(description.value, props, children)
  elseif takes == "property" or takes == "notice" then
    local children = {}

    for i, child in ipairs(description.children or {}) do
      children[i] = build(panel, child)
    end

    if takes == "notice" then
      return make(description.kind, description.value, props, children)
    end

    return make(description.value, props, children)
  elseif takes == "none" then
    return make(props)
  elseif takes == "board" or takes == "block" then
    -- a block's place is in its description, and a board's chosen blocks are those whose descriptions say so
    local children, chosen = {}, {}

    for i, child in ipairs(description.children or {}) do
      children[i] = build(panel, child)

      if child.chosen then
        chosen[#chosen + 1] = child.props and child.props.id
      end
    end

    if takes == "board" then
      props.wires, props.selected = description.wires, chosen
    else
      props.x, props.y = description.x, description.y
    end

    return make(props, children)
  end

  return make(description.value, props)
end

-- builds the elements of a description and shows them
function services.showDescription(panel, surface, description)
  services.show(panel, surface, build(panel, description))
end

-- the element of a description, which UI_DESCRIBE gives, so another plugin places it among its own elements, as the viewer places a view's;
-- an element is given as it is, as a description always has props and an element never has
function services.build(panel, root)
  if type(root) == "table" and root.props ~= nil then
    return build(panel, root)
  end
  return root
end

-- takes what a callback of a described element got since the last draw, or nil if it did not run
function services.take(panel, id, callback)
  local taken = panelState(panel).taken
  local key = (id or "") .. "\0" .. callback
  local got = taken[key]
  taken[key] = nil
  return got
end

ecs.service.register({
  find = {
    sig = "void(handle<ecs.panel> panel)",
    doc = "Search in the focused panel: give the keys to its search field, the first if it has several\n@param panel The focused panel",
    fn = inside.find,
  },
  show = {
    sig = "void(handle<ecs.panel> panel, handle<ecs.surface> surface, value<ui.Element> root)",
    doc = "Lay out elements in a panel and draw them\n"
        .. "@param panel The panel, as its draw gets it\n"
        .. "@param surface The panel's surface, as its draw gets it; ui fills it with the theme's background first\n"
        .. "@param root The element that takes the whole surface, with the others inside it; elements without an id get one from their place",
    fn = services.show,
  },
  event = {
    sig = "bool(handle<ecs.panel> panel, value<ecs.PanelEvent> event)",
    doc = "Handle a panel's event, and call the callbacks of the elements it reaches\n"
        .. "@param panel The panel, as its event gets it\n"
        .. "@param event The event, as the panel's event gets it\n"
        .. "@return True if ui handled the event, false if it reached no element or the panel was not shown yet",
    fn = handleEvent,
  },
  dispatcher = {
    sig = "int(keep fn<void(buffer token, value args, out value result)> call)",
    doc = "Keep the function of a plugin in C that calls its C callbacks, which ui.h's Ui_Init gives; descriptions name it by the number this gives\n"
        .. "@param call Calls the C function of a token that a description gave, with what the callback gets, and fills what ui gets back\n"
        .. "@return The number that names the function in descriptions",
    fn = function(call)
      local callers = services.callers
      callers[#callers + 1] = call
      return #callers
    end,
  },
  folds = {
    sig = "value(handle<ecs.panel> panel)",
    doc = "The sections that ui keeps closed in a panel, by id, which a panel's saved state holds; ui.panelType saves them itself\n"
        .. "@param panel The panel\n"
        .. "@return A table of the closed sections' ids, each false",
    fn = services.folds,
  },
  setFolds = {
    sig = "void(handle<ecs.panel> panel, value folds)",
    doc = "Give a panel back the sections that ui keeps closed, as folds gave them, such as from its saved state\n"
        .. "@param panel The panel\n"
        .. "@param folds The table that folds gave",
    fn = services.setFolds,
  },
  forget = {
    sig = "void(handle<ecs.panel> panel)",
    doc = "Forget a panel's state\n"
        .. "@param panel The panel, as its destroy gets it",
    fn = services.forget,
  },
  popup = {
    sig = "handle<ecs.popup>(handle<ecs.panel> panel, value<ui.PopupDesc> desc)",
    doc = "Open a popup below an anchor of a panel that shows elements, as a panel of ui.panelType does: a menu, which takes the keys while it is the newest, "
        .. "and which Escape or a press outside it closes; from C, Ui_OpenPopup of ui's header does the same\n"
        .. "@param panel The panel it belongs to, which may be any shown panel; the anchor is in its surface pixels\n"
        .. "@param desc Its anchor, width and height, as a panel's openPopup takes them; view(surface), which gives its elements at each draw; "
        .. "event(event), which gets the events ui did not take; closed(), which runs when it closes; and edit, the id of the element that gets the keys "
        .. "at its first show, such as a field (ui.PopupDesc)\n"
        .. "@return The popup, which redraw, setSize and close act on; nil if the panel is not shown",
    fn = services.popup,
  },
  hostPopup = {
    sig = "void(handle<ecs.popup> popup, value<ui.PopupLook> look)",
    doc = "Make a popup the host of ui's elements, as ui.popup does; ui.h's Ui_OpenPopup calls it for a popup that it opened in C\n"
        .. "@param popup The popup\n"
        .. "@param look Its background and border, colours, nil for overlay and frame or false for none, and edit, the id of the element that gets the keys at its first show (ui.PopupLook)",
    fn = services.hostPopup,
  },
  popupShow = {
    sig = "void(handle<ecs.popup> popup, handle<ecs.surface> surface, value<ui.Description> root)",
    doc = "Build the elements of a description and show them in a popup, as showDescription does in a panel; ui.h's Ui_OpenPopup calls it\n"
        .. "@param popup The popup, as its draw gets it\n"
        .. "@param surface The popup's surface\n"
        .. "@param root The description of the element that takes the whole surface (ui.Description)",
    fn = services.showDescription,
  },
  popupEvent = {
    sig = "bool(handle<ecs.popup> popup, value<ecs.PanelEvent> event)",
    doc = "Handle a popup's event, as event does a panel's\n"
        .. "@param popup The popup, as its event gets it\n"
        .. "@param event The event\n"
        .. "@return True if ui handled the event",
    fn = handleEvent,
  },
  popupTake = {
    sig = "value<ui.Taken?>(handle<ecs.popup> popup, string id, string callback)",
    doc = "Take what a callback of a described element of a popup got since the last draw, as take does in a panel\n"
        .. "@param popup The popup that showed the description\n"
        .. "@param id The described element's id\n"
        .. "@param callback The callback's name, such as \"onClick\"\n"
        .. "@return What the callback got; nil if it did not run or was taken already",
    fn = services.take,
  },
  popupEdit = {
    sig = "void(handle<ecs.popup> popup, string id)",
    doc = "Give an element of a popup the keys, as edit does in a panel\n"
        .. "@param popup The popup that shows the element\n"
        .. "@param id The id of a field, a key element or a list",
    fn = services.edit,
  },
  popupRect = {
    sig = "value<ui.Rect?>(handle<ecs.popup> popup, string id)",
    doc = "Give the rectangle of an element of a popup in the last layout, as rect does in a panel\n"
        .. "@param popup The popup that showed the element\n"
        .. "@param id The element's id\n"
        .. "@return The rectangle, in layout units, or nil if no element has the id or the popup was not shown yet",
    fn = services.rect,
  },
  popupForget = {
    sig = "void(handle<ecs.popup> popup)",
    doc = "Forget a popup's state; ui.h's Ui_OpenPopup calls it when the popup closes\n"
        .. "@param popup The popup, as its closed function gets it",
    fn = services.forget,
  },
  panelType = {
    sig = "value<ecs.PanelTypeDesc>(value<ui.PanelTypeDesc> desc)",
    doc = "Complete a panel type's description with ui's part, for ecs.panel.registerType: its draw shows what view gives, its event gives each event to ui first, "
        .. "and its destroy forgets the panel; from C, Ui_PanelType of ui's header does the same\n"
        .. "@param desc The panel type, as ecs.panel.registerType takes it, with view in place of draw: view(state, surface) gives the panel's elements; "
        .. "its event gets only the events that ui did not take, and its functions get the state that its create gives (ui.PanelTypeDesc)\n"
        .. "@return The description, with draw, event and destroy, and the functions that get each panel's state given it with its panel",
    fn = services.panelType,
  },
  surfaceType = {
    sig = "string()",
    doc = "Give the surface that ui.panelType and Ui_PanelType give a panel type now: gpu when the setting ui.gpu is on and the gpu plugin can draw, "
        .. "else pixels; a panel type takes it when it is completed, as its plugin loads\n"
        .. "@return \"gpu\" or \"pixels\"",
    fn = services.surfaceType,
  },
  rect = {
    sig = "value<ui.Rect?>(handle<ecs.panel> panel, string id)",
    doc = "Give an element's rectangle in the last layout, a table of x, y, width and height, or nil if no element has the id\n"
        .. "@param panel The panel that showed the element\n"
        .. "@param id The element's id\n"
        .. "@return The rectangle, in layout units, or nil if no element has the id or the panel was not shown yet",
    fn = services.rect,
  },
  focus = {
    sig = "value<string?>(handle<ecs.panel> panel)",
    doc = "Give the id of the edited field\n"
        .. "@param panel The panel that shows the field\n"
        .. "@return The id of the field or key element that takes typing, or nil if none does",
    fn = services.focus,
  },
  tooltip = {
    sig = "value<string?>(handle<ecs.panel> panel)",
    doc = "Give the id of the element whose tooltip shows\n"
        .. "@param panel The panel that shows the element\n"
        .. "@return The element's id, or nil if no tooltip shows",
    fn = services.tooltip,
  },
  styles = {
    sig = "value<ui.Styles>()",
    doc = "Give ui's own styles, which its views and the first-party views use so they look alike\n"
        .. "@return Copies of the styles view, item, title, heading, note and bar, which an element's style prop takes",
    fn = services.styles,
  },
  inspect = {
    sig = "void()",
    doc = "Turn the inspector on or off: it outlines every element of every panel that ui shows, and names the one under the pointer "
        .. "with its type, id, place and size in layout units, and the layout props it has",
    fn = services.inspect,
  },
  inspected = {
    sig = "value<ui.Inspected?>(handle<ecs.panel> panel)",
    doc = "Give the element under the pointer in a panel, the innermost one, as the inspector names it\n"
        .. "@param panel The panel that shows the elements\n"
        .. "@return The element's type, id, place and size in layout units, or nil if the pointer is over none",
    fn = services.inspected,
  },
  edit = {
    sig = "void(handle<ecs.panel> panel, string id)",
    doc = "Give an element the keys\n"
        .. "@param panel The panel that shows the element, often the focused panel that a key passes\n"
        .. "@param id The id of a field, a key element or a list, tree or table in the last layout, or else in the next one, such as an element"
        .. " that shows from the next draw; another id does nothing",
    fn = services.edit,
  },
  anchored = {
    sig = "value(handle<ecs.panel> panel, string list)",
    doc = "Give the item that a list with anchor keeps in place: the one at the top of its view, while it is scrolled away from its anchor's edge\n"
        .. "@param panel The panel that shows the list\n"
        .. "@param list The list's id\n"
        .. "@return The item's id, or nil while the list is at its edge, or the user scrolled it since the last show",
    fn = services.anchored,
  },
  anchorMoved = {
    sig = "void(handle<ecs.panel> panel, string list, int index)",
    doc = "Say that the item that ui.anchored named is now the long list's item of a number, as items came or went before it, so the list moves with it; call it before ui.range\n"
        .. "@param panel The panel that shows the list\n"
        .. "@param list The list's id\n"
        .. "@param index The item's number now, from 1",
    fn = services.anchorMoved,
  },
  range = {
    sig = "void(handle<ecs.panel> panel, string list, int count, out int first, out int last)",
    doc = "Give the items of a long list that are in view or near it, so the panel builds only those and gives the list count and first\n"
        .. "@param panel The panel that shows the list\n"
        .. "@param list The list's id\n"
        .. "@param count The number of the list's items\n"
        .. "@param first The number of the first item to build, from 1\n"
        .. "@param last The number of the last item to build; less than first when there is none",
    fn = services.range,
  },
  revealItem = {
    sig = "void(handle<ecs.panel> panel, string list, int index)",
    doc = "Scroll a list so an item shows, by its number, whether the last draw built it or not\n"
        .. "@param panel The panel that shows the list\n"
        .. "@param list The list's id, in the last layout; nothing happens if no list has it\n"
        .. "@param index The item's number, from 1",
    fn = services.revealItem,
  },
  reveal = {
    sig = "void(handle<ecs.panel> panel, string scroll, string child)",
    doc = "Scroll so a child shows\n"
        .. "@param panel The panel that shows the scroll element\n"
        .. "@param scroll The id of the scroll element, or of a list, tree or table\n"
        .. "@param child The id of an element inside it, or of a tree's node, in the last layout; nothing happens if it has none",
    fn = services.reveal,
  },
  column = {
    sig = "value<ui.Element>(value<ui.ContainerProps?> props, value<ui.Child[]?> children)",
    doc = "Elements below each other\n"
        .. "@param props The column's properties (ui.ContainerProps); with onClick, it is clicked like a button\n"
        .. "@param children The elements, from the top; one that is false is left out; none if nil\n"
        .. "@return The column",
    fn = elements.column,
  },
  row = {
    sig = "value<ui.Element>(value<ui.ContainerProps?> props, value<ui.Child[]?> children)",
    doc = "Elements beside each other\n"
        .. "@param props The row's properties (ui.ContainerProps); with onClick, it is clicked like a button\n"
        .. "@param children The elements, from the left; one that is false is left out; none if nil\n"
        .. "@return The row",
    fn = elements.row,
  },
  scroll = {
    sig = "value<ui.Element>(value<ui.ScrollProps?> props, value<ui.Child[]?> children)",
    doc = "Elements below each other, which scroll\n"
        .. "@param props The scroll element's properties (ui.ScrollProps), which must have an id; it grows unless grow says otherwise\n"
        .. "@param children The elements, from the top; one that is false is left out; none if nil\n"
        .. "@return The scroll element",
    fn = elements.scroll,
  },
  list = {
    sig = "value<ui.Element>(value<ui.ListProps?> props, value<ui.Child[]?> children)",
    doc = "Items below each other, which scroll; selected is the chosen one, a press chooses one for onSelect, a click gives it to onClick, and a double click or Return to onOpen\n"
        .. "@param props The list's properties (ui.ListProps), which must have an id\n"
        .. "@param children The items, from the top; those with selectable = false, such as headings, are not items; none if nil\n"
        .. "@return The list",
    fn = elements.list,
  },
  section = {
    sig = "value<ui.Element>(value<ui.Text> title, value<ui.SectionProps?> props, value<ui.Child[]?> children)",
    doc = "A box that folds: a heading with an arrow, an icon and a title over elements, which a click on the heading shows and hides\n"
        .. "@param title The heading: a text, or spans, as a text takes\n"
        .. "@param props The section's properties (ui.SectionProps); with open, the panel keeps it and onChange gets the new state, else ui keeps it in the panel's saved state\n"
        .. "@param children The elements, from the top, below the heading while it is open, and those with slot = \"heading\" at the heading's right; none if nil\n"
        .. "@return The section",
    fn = elements.section,
  },
  property = {
    sig = "value<ui.Element>(value<ui.Text> label, value<ui.Props?> props, value<ui.Child[]?> children)",
    doc = "A label and its control on one row, the control at the row's right edge; the labels of a column's properties share the widest one's width\n"
        .. "@param label The label: a text, or spans, as a text takes\n"
        .. "@param props The row's properties (ui.Props); its tooltip is the label's\n"
        .. "@param children The control and what goes with it; slot = \"start\" stands before the label, and slot = \"end\" after the others\n"
        .. "@return The property",
    fn = elements.property,
  },
  notice = {
    sig = "value<ui.Element>(string kind, value<ui.Text> text, value<ui.Props?> props, value<ui.Child[]?> children)",
    doc = "A line of a kind, with the kind's icon and colour, and elements that act on it at its right\n"
        .. "@param kind \"info\", \"done\", \"warning\" or \"error\"\n"
        .. "@param text The text, or spans, as a text takes\n"
        .. "@param props The row's properties (ui.Props)\n"
        .. "@param children The elements at its right, such as buttons; none if nil\n"
        .. "@return The notice",
    fn = elements.notice,
  },
  color = {
    sig = "value<ui.Element>(string color, value<ui.ColorProps?> props)",
    doc = "A colour, as a swatch, which a click opens in a picker\n"
        .. "@param color The colour, \"#RRGGBB\" or \"#RRGGBBAA\"; an empty text shows an empty swatch\n"
        .. "@param props The element's properties (ui.ColorProps); onChange gets the colour a press in the picker ends on\n"
        .. "@return The colour element",
    fn = elements.color,
  },
  table = {
    sig = "value<ui.Element>(value<ui.TableColumn[]?> columns, value<ui.TableRow[]?> rows, value<ui.TableProps?> props)",
    doc = "Rows of cells below a header of the columns' titles, which scroll; selected is the chosen row, and a click on a title gives its column to onSort\n"
        .. "@param columns The columns, from the left (ui.TableColumn); none if nil\n"
        .. "@param rows The rows, from the top, in the order given, each a table of its cells' values by column id; none if nil\n"
        .. "@param props The table's properties (ui.TableProps), which must have an id\n"
        .. "@return The table",
    fn = elements.table,
  },
  tree = {
    sig = "value<ui.Element>(value<ui.TreeNode[]?> nodes, value<ui.TreeProps?> props)",
    doc = "A list of nodes, each below its parent and indented, which open and close; onSelect, onClick, onOpen and onToggle get a node's id\n"
        .. "@param nodes The top nodes, each with its children (ui.TreeNode); none if nil\n"
        .. "@param props The tree's properties (ui.TreeProps), which must have an id; open names the open nodes\n"
        .. "@return The tree",
    fn = elements.tree,
  },
  board = {
    sig = "value<ui.Element>(value<ui.BoardProps> props, value<ui.Element[]?> blocks)",
    doc = "Blocks at their places, which the view moves and zooms, and wires between their pins; the plugin keeps the places, the wires and the chosen blocks\n"
        .. "@param props The board's properties (ui.BoardProps), which must have an id\n"
        .. "@param blocks The blocks, which ui.block makes, the last on top; none if nil\n"
        .. "@return The board",
    fn = elements.board,
  },
  block = {
    sig = "value<ui.Element>(value<ui.BlockProps> props, value<ui.Child[]?> children)",
    doc = "A block of a board: a title bar over its children, at its place on the board\n"
        .. "@param props The block's properties (ui.BlockProps), which must have an id, x and y\n"
        .. "@param children The elements below the title bar, from the top; one that is false is left out; none if nil\n"
        .. "@return The block",
    fn = elements.block,
  },
  pin = {
    sig = "value<ui.Element>(string id, value<ui.PinProps?> props)",
    doc = "A pin of a block, anywhere in it, where the board's wires leave and arrive; it drags with onDrag and takes a wire with onDrop\n"
        .. "@param id The pin's id, which wires name\n"
        .. "@param props The pin's properties (ui.PinProps)\n"
        .. "@return The pin",
    fn = elements.pin,
  },
  fit = {
    sig = "void(handle<ecs.panel> panel, string board, value<string[]?> blocks)",
    doc = "Move and zoom a board's view at its next show so that blocks show whole in it\n"
        .. "@param panel The panel that shows the board\n"
        .. "@param board The board's id\n"
        .. "@param blocks The ids of the blocks; all of them if nil",
    fn = services.fit,
  },
  boardPoint = {
    sig = "void(handle<ecs.panel> panel, string board, double x, double y, out double boardX, out double boardY)",
    doc = "Give a point of a panel as a point of a board, such as the place of a board's onMenu, to put a block there\n"
        .. "@param panel The panel that shows the board\n"
        .. "@param board The board's id, in the last layout\n"
        .. "@param x The point's x, in the panel's layout units\n"
        .. "@param y The point's y\n"
        .. "@param boardX The point's x on the board; x itself if no board has the id\n"
        .. "@param boardY The point's y on the board",
    fn = services.boardPoint,
  },
  graph = {
    sig = "value<ui.Element>(value<ui.GraphValue[]> values, value<ui.GraphProps?> props)",
    doc = "Bars of numbers, such as times; Lua only\n"
        .. "@param values The bars, the oldest on the left: each a number, or a list of numbers that stack, each in its colour\n"
        .. "@param props The graph's properties (ui.GraphProps)\n"
        .. "@return The graph",
    fn = elements.graph,
  },
  separator = {
    sig = "value<ui.Element>(value<ui.SeparatorProps?> props)",
    doc = "A line across a column, or up a row\n"
        .. "@param props The separator's properties (ui.SeparatorProps)\n"
        .. "@return The separator",
    fn = elements.separator,
  },
  text = {
    sig = "value<ui.Element>(value<ui.Text> text, value<ui.TextProps?> props)",
    doc = "A line of text, or of spans in their own styles\n"
        .. "@param text The text, or a list of spans (ui.Span), each a text or a table of its text and style; cut with an ellipsis, or at the edge for spans, when it does not fit unless props has wrap = true; with maxLines, it wraps and shows at most that many lines, the last ending with an ellipsis when more follow\n"
        .. "@param props The text's properties (ui.TextProps)\n"
        .. "@return The text element",
    fn = elements.text,
  },
  button = {
    sig = "value<ui.Element>(value<ui.Text> label, value<ui.ButtonProps?> props)",
    doc = "A button; onClick runs when it is clicked\n"
        .. "@param label The button's label: a text, or spans with icons and images, as a text takes\n"
        .. "@param props The button's properties (ui.ButtonProps)\n"
        .. "@return The button",
    fn = elements.button,
  },
  toggle = {
    sig = "value<ui.Element>(bool on, value<ui.ToggleProps?> props)",
    doc = "On or off: a check box, or a switch with look = \"switch\"; onChange gets the new state\n"
        .. "@param on Whether it shows as on\n"
        .. "@param props The toggle's properties (ui.ToggleProps), with its label and look\n"
        .. "@return The toggle",
    fn = elements.toggle,
  },
  slider = {
    sig = "value<ui.Element>(double value, value<ui.SliderProps?> props)",
    doc = "A number from min to max, which a drag changes, rounded to step; onChange gets each value of a drag, with true second, and onSubmit the one its release ends on\n"
        .. "@param value The number it shows, kept from min to max\n"
        .. "@param props The slider's properties (ui.SliderProps); min and max are 0 and 1 if missing\n"
        .. "@return The slider",
    fn = elements.slider,
  },
  curve = {
    sig = "value<ui.Element>(value<ui.CurvePoint[]> points, value<ui.CurveProps> props)",
    doc = "A curve through points from x 0 to 1, y from min to max, which a press on a point drags, a press on the empty part adds a point to, and a double click "
        .. "or Delete takes a point from; the chosen point's handle sets its slope, and a right click on a point opens a menu of its blend, its slope and Delete; "
        .. "onChange gets the points at each change, with true second during a drag, and onSubmit those an edit ends on\n"
        .. "@param points Its points, each { x = , y = , blend = , slope = }; a straight line from min to max with fewer than two\n"
        .. "@param props The curve's properties (ui.CurveProps); it needs an id, and min and max are 0 and 1 if missing\n"
        .. "@return The curve",
    fn = elements.curve,
  },
  gradient = {
    sig = "value<ui.Element>(value<ui.GradientStop[]> stops, value<ui.GradientProps> props)",
    doc = "A colour ramp: a bar of its stops' colours from 0 to 1, smooth between them or held with look = \"steps\", and a marker for each stop; a press on the bar "
        .. "adds a stop, a press on a marker chooses it, which onSelect gets, and drags it, and a marker dragged off below or Delete takes it away while two stay; onChange "
        .. "gets the stops at each change, with true second during a drag, and onSubmit those an edit ends on\n"
        .. "@param stops Its stops, each { position = , color = \"#RRGGBBAA\" }; black to white with fewer than two\n"
        .. "@param props The gradient's properties (ui.GradientProps); it needs an id, and selected is the chosen stop's number, from 1\n"
        .. "@return The gradient",
    fn = elements.gradient,
  },
  selector = {
    sig = "value<ui.Element>(int selected, value<ui.Text[]?> choices, value<ui.ChoiceProps?> props)",
    doc = "One of a few choices, side by side; onChange gets the number of the clicked one\n"
        .. "@param selected The chosen one's number, from 1; 0 for none\n"
        .. "@param choices The labels to choose from, from the left, each a text or spans with icons, as a button's; none if nil\n"
        .. "@param props The selector's properties (ui.ChoiceProps)\n"
        .. "@return The selector",
    fn = elements.selector,
  },
  tabs = {
    sig = "value<ui.Element>(int selected, value<ui.Text[]?> choices, value<ui.ChoiceProps?> props)",
    doc = "Tabs: headers of the choices, with a line under the chosen one; onChange gets the number of the clicked one\n"
        .. "@param selected The chosen tab's number, from 1\n"
        .. "@param choices The tabs' labels, from the left, each a text or spans with icons, as a button's; none if nil\n"
        .. "@param props The tabs' properties (ui.ChoiceProps)\n"
        .. "@return The tabs",
    fn = elements.tabs,
  },
  dropdown = {
    sig = "value<ui.Element>(int selected, value<string[]?> choices, value<ui.ChoiceProps?> props)",
    doc = "One of a list of choices, which a click opens; onChange gets the number of the chosen one\n"
        .. "@param selected The chosen one's number, from 1, whose text the closed dropdown shows; 0 for none\n"
        .. "@param choices The texts to choose from, from the top; none if nil\n"
        .. "@param props The dropdown's properties (ui.ChoiceProps)\n"
        .. "@return The dropdown",
    fn = elements.dropdown,
  },
  field = {
    sig = "value<ui.Element>(string text, value<ui.FieldProps?> props)",
    doc = "A text field; onChange gets each edit and onSubmit the text when Return is pressed\n"
        .. "@param text The field's text, which typing starts from; empty if nil\n"
        .. "@param props The field's properties (ui.FieldProps), which must have an id\n"
        .. "@return The field",
    fn = elements.field,
  },
  number = {
    sig = "value<ui.Element>(double value, value<ui.NumberProps?> props)",
    doc = "A number that the user types, from min to max, rounded to step; onChange gets it at each edit, with true second while a drag sideways gives it, and onSubmit at Return; Up and Down give it to both\n"
        .. "@param value The number it shows, kept from min to max and rounded to step; 0 if it is not a number\n"
        .. "@param props The field's properties (ui.NumberProps), which must have an id\n"
        .. "@return The number field",
    fn = elements.number,
  },
  path = {
    sig = "value<ui.Element>(string text, value<ui.PathProps?> props)",
    doc = "A field for the path of a file, with a button that opens the system's file dialog; onChange and onSubmit get the chosen path as a typed one\n"
        .. "@param text The path, which typing starts from; empty if nil\n"
        .. "@param props The path's properties (ui.PathProps), which must have an id; dialog chooses the dialog, and pattern the extensions it shows\n"
        .. "@return The path element",
    fn = elements.path,
  },
  search = {
    sig = "value<ui.Element>(string query, value<ui.SearchProps?> props)",
    doc = "A field that narrows what a view shows, with a button that clears it; onChange gets the query at each edit, Ctrl+F types in it, Escape clears it\n"
        .. "@param query The query it shows; empty if nil\n"
        .. "@param props The search's properties (ui.SearchProps); its id is \"search\" if it has none\n"
        .. "@return The search element",
    fn = elements.search,
  },
  matches = {
    sig = "bool(string query, string text)",
    doc = "Tell whether a text matches a search: each word of the query, whatever its case, is somewhere in it; an empty query matches every text\n"
        .. "@param query The search's query, as ui.search gives it\n"
        .. "@param text The text to search; several texts of an item are joined with new lines, so that no word matches across two of them\n"
        .. "@return True if every word is in the text",
    fn = matchesQuery,
  },
  key = {
    sig = "value<ui.Element>(string combination, value<ui.KeyProps?> props)",
    doc = "A key combination, which a click and a key press change; onChange gets it\n"
        .. "@param combination The key combination it shows, such as \"Ctrl+S\"; empty if nil\n"
        .. "@param props The key element's properties (ui.KeyProps), which must have an id\n"
        .. "@return The key element",
    fn = elements.key,
  },
  image = {
    sig = "value<ui.Element>(value<ui.ImageSource> source, value<ui.Props?> props)",
    doc = "An image file, or an image of draw\n"
        .. "@param source The image file's path, read with image at the surface's scale and kept, where one that cannot be read takes no room; or an image of draw, such as one that draw.newImage made, a pixel of it to a pixel of the surface, drawn again when draw.setImagePixels changes its pixels\n"
        .. "@param props The image's properties (ui.Props), such as fill, which makes it as wide as its column\n"
        .. "@return The image element",
    fn = elements.image,
  },
  icon = {
    sig = "value<ui.Element>(string name, value<ui.Props?> props)",
    doc = "A small picture, a line of text high, of a registered icon in its color, the text's colour if missing\n"
        .. "@param name The icon's name: one of ui's, eye, eyeClosed, lock, lockOpen, move, turn, scale, rect, shape, play, playNode, pause, step, stop, grid, window, axes, target, sparkle, motion, folder, folderPackage, file, fileText, fileCode, fileData, fileNode, fileSound, fileFont, fileShader, fileSettings, fileImage, fileVideo, fileModel, info, done, warning, error and reset, or one that a plugin registered with registerIcon\n"
        .. "@param props The icon's properties (ui.Props), such as color, tooltip, and label, a short text written small inside it, such as a file's ending on a page\n"
        .. "@return The icon element",
    fn = elements.icon,
  },
  registerIcon = {
    sig = "void(string name, string rows)",
    doc = "Register an icon, which icon elements and spans name, or replace the one of its name, as a plugin that reloads does; name a plugin's own icons after it, such as sketch.brush\n"
        .. "@param name The icon's name\n"
        .. "@param rows Its picture: an SVG text, as ui's own are, square, in currentColor, which ui draws smooth at any size in the element's colour; or a grid, a row a line, # a covered cell and . an empty one, a square of 4 to 64 cells a side, spaces and tabs left out, which ui draws sharp, a whole number of pixels a cell",
    fn = inside.registerIcon,
  },
  space = {
    sig = "value<ui.Element>(value<ui.Props?> props)",
    doc = "Empty room, which grows by default\n"
        .. "@param props The space's properties (ui.Props); it grows unless grow says otherwise\n"
        .. "@return The space",
    fn = elements.space,
  },
  build = {
    sig = "value<ui.Element>(handle<ecs.panel> panel, value root)",
    doc = "Build the element of a description, as UI_DESCRIBE of ui.h gives it, for a plugin that places it among its own elements; an element is given as it is\n"
        .. "@param panel The panel that shows it, whose callbacks keep what they get, for take\n"
        .. "@param root A description (ui.Description), or an element (ui.Element)\n"
        .. "@return The element",
    fn = services.build,
  },
  showDescription = {
    sig = "void(handle<ecs.panel> panel, handle<ecs.surface> surface, value<ui.Description> root)",
    doc = "Build the elements of a description, as C plugins give them, and show them; a described element with an id keeps what its callbacks get, for take\n"
        .. "@param panel The panel, as its draw gets it\n"
        .. "@param surface The panel's surface, as its draw gets it\n"
        .. "@param root The description of the element that takes the whole surface, with the others as its children (ui.Description)",
    fn = services.showDescription,
  },
  take = {
    sig = "value<ui.Taken?>(handle<ecs.panel> panel, string id, string callback)",
    doc = "Take what a callback of a described element got since the last draw, such as onClick or onChange, or nil if it did not run\n"
        .. "@param panel The panel that showed the description\n"
        .. "@param id The described element's id; \"\" for the link that a click gave in a described text without an id\n"
        .. "@param callback The callback's name, such as \"onClick\", \"onChange\" or \"onToggle\"\n"
        .. "@return What the callback got, as value and, for onToggle, open, for onChange, dragging, for onMark, mark and on, and for a board's onSelect, how and between; nil if it did not run or was taken already",
    fn = services.take,
  },
})

-- Ctrl+F searches in any panel of the tool that has a search field; a panel type's own key wins over it, and the preset or the user may move it
ecs.key.bind(nil, "Ctrl+F", "ui.find")
