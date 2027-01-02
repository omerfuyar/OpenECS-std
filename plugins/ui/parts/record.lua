-- ui's partial drawing: the draw calls a show records, drawing on the GPU, clips, and the areas that changed (DESIGN 5).

local shared = require("parts.shared")
local vars = shared.vars

local ecs, ffi, newTable, drawn, draw, measureKept = shared.ecs, shared.ffi, shared.newTable, shared.drawn, shared.draw, shared.measureKept

-- A show records its draw calls, each with the rectangle it may change, and compares them with the last show's. While the surface keeps
-- its pixels, only the rectangle around the calls that changed is drawn again, and the core shows only it: a hover changes a few elements,
-- and drawing every pixel of a large panel for it would be slow.

vars.recording = nil -- the calls of the show that records them, or nil; its tables are reused from the show before the last
vars.recorded = 0 -- how many calls the show has recorded
vars.recordClip = nil -- the clip of the calls now, { left, top, right, bottom, x, y, width, height, outer, scroll }, or nil
vars.recordScroll = nil -- the scroll element whose children the calls now draw, { id, outer }, or nil

-- A board's blocks are laid out in the board's own units, which its view moves and zooms (DESIGN 5): while a board draws them, view is
-- { x, y, zoom }, and draw below puts a point x, y of the board at view.x + x * zoom, view.y + y * zoom of the panel, and scales sizes,
-- thicknesses and text; it is nil out of a board. The table also holds the board's functions (boards.lua)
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
  local clip = vars.recordClip

  if clip then
    left, top, right, bottom = math.max(left, clip[1]), math.max(top, clip[2]), math.min(right, clip[3]), math.min(bottom, clip[4])
  end

  vars.recorded += 1
  local call = vars.recording[vars.recorded]

  if call == nil then
    call = newTable(6, 8)
    vars.recording[vars.recorded] = call
  end

  call.name, call.clip, call.key, call.scroll = name, clip, nil, vars.recordScroll
  call.left, call.top, call.right, call.bottom = left - CALL_EDGE, top - CALL_EDGE, right + CALL_EDGE, bottom + CALL_EDGE
  return call
end

-- draws on a GPU surface: gpu's functions take draw's arguments, but for images, which become textures. It also holds what ui asks gpu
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
      gpu.setTextureFilter(kept.texture, drawn.imageFilter(picture))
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

-- what disabled elements draw takes half its colour's alpha, so it reads as dimmed (DESIGN 5); depth is how many of them paint is inside,
-- in ui's own draw, which no other plugin sees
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

  if not vars.recording then
    return onGpu.painterOf(surface).fill(surface, x, y, width, height, color)
  end

  local call = record("fill", x, y, x + width, y + height)
  call[1], call[2], call[3], call[4], call[5], call.n = x, y, width, height, color, 5
end

function draw.outline(surface, x, y, width, height, thickness, color)
  color = draw.disabled.color(color)
  x, y, width, height = board.rect(x, y, width, height)
  thickness = board.length(thickness)

  if not vars.recording then
    return onGpu.painterOf(surface).outline(surface, x, y, width, height, thickness, color)
  end

  local call = record("outline", x, y, x + width, y + height)
  call[1], call[2], call[3], call[4], call[5], call[6], call.n = x, y, width, height, thickness, color, 6
end

function draw.rounded(surface, x, y, width, height, radius, color)
  color = draw.disabled.color(color)
  x, y, width, height = board.rect(x, y, width, height)
  radius = board.length(radius)

  if not vars.recording then
    return onGpu.painterOf(surface).rounded(surface, x, y, width, height, radius, color)
  end

  local call = record("rounded", x, y, x + width, y + height)
  call[1], call[2], call[3], call[4], call[5], call[6], call.n = x, y, width, height, radius, color, 6
end

function draw.roundedOutline(surface, x, y, width, height, radius, thickness, color)
  color = draw.disabled.color(color)
  x, y, width, height = board.rect(x, y, width, height)
  radius, thickness = board.length(radius), board.length(thickness)

  if not vars.recording then
    return onGpu.painterOf(surface).roundedOutline(surface, x, y, width, height, radius, thickness, color)
  end

  local call = record("roundedOutline", x, y, x + width, y + height)
  call[1], call[2], call[3], call[4], call[5], call[6], call[7], call.n = x, y, width, height, radius, thickness, color, 7
end

function draw.circle(surface, x, y, radius, thickness, color)
  color = draw.disabled.color(color)
  x, y = board.rect(x, y, 0, 0)
  radius, thickness = board.length(radius), board.length(thickness)

  if not vars.recording then
    return onGpu.painterOf(surface).circle(surface, x, y, radius, thickness, color)
  end

  local call = record("circle", x - radius, y - radius, x + radius, y + radius)
  call[1], call[2], call[3], call[4], call[5], call.n = x, y, radius, thickness, color, 5
end

function draw.image(surface, picture, x, y, width, height)
  x, y, width, height = board.rect(x, y, width, height)

  if not vars.recording then
    return onGpu.painterOf(surface).image(surface, picture, x, y, width, height)
  end

  -- the image's version and its filter are compared too, so an image whose pixels or filter changed is drawn again
  local call = record("image", x, y, x + width, y + height)
  call[1], call[2], call[3], call[4], call[5], call[6], call[7], call.n = picture, x, y, width, height, drawn.imageVersion(picture), drawn.imageFilter(picture), 7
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

  if not vars.recording then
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

  if not vars.recording then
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

-- what a panel draws itself in an element, with a function of the surface and its room there; ui does not know what the function draws, so it
-- counts as changed at every show
function draw.own(surface, x, y, width, height, body, room)
  x, y, width, height = board.rect(x, y, width, height)

  if not vars.recording then
    return body(surface, room)
  end

  local call = record("own", x, y, x + width, y + height)
  call[1], call[2], call.n = body, room, 2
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

  if not vars.recording then
    return onGpu.painterOf(surface).clip(surface, x, y, width, height, body)
  end

  local outer = vars.recordClip
  local clipped = inside.clipped + 1
  local clip = inside.clips[clipped]
  inside.clipped = clipped

  if clip == nil then
    clip = newTable(4, 6)
    inside.clips[clipped] = clip
  end

  clip[1], clip[2], clip[3], clip[4] = x, y, x + width, y + height
  clip.x, clip.y, clip.width, clip.height, clip.outer, clip.scroll = x, y, width, height, outer, vars.recordScroll

  if outer then
    clip[1], clip[2], clip[3], clip[4] = math.max(clip[1], outer[1]), math.max(clip[2], outer[2]), math.min(clip[3], outer[3]), math.min(clip[4], outer[4])
  end

  vars.recordClip = clip
  local ok, message = pcall(body)
  vars.recordClip = outer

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

  if a.name ~= b.name or n ~= b.n or a.key ~= b.key or a.name == "own" then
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
    -- one that scrolls sideways shows its content beside its bars
    local width, height = layout.viewWidth or layout.width, layout.viewHeight or layout.height

    if layout.x ~= was.x or layout.y ~= was.y or layout.width ~= was.width or layout.height ~= was.height or math.abs(shift) >= height
      or layout.viewWidth ~= was.viewWidth or layout.viewHeight ~= was.viewHeight or layout.across ~= was.across
      or math.abs(pixels - math.floor(pixels + 0.5)) > 1e-3 then
      return nil
    end

    return found, shift, { layout.x, layout.y, layout.x + width, layout.y + height }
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
      elseif name == "own" then
        call[1](surface, call[2])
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

shared.board, shared.onGpu, shared.inside, shared.changedAreas, shared.movedAreas = board, onGpu, inside, changedAreas, movedAreas
shared.reportChanged, shared.movedScroll, shared.replay = reportChanged, movedScroll, replay
