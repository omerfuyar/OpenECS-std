-- ui's the curve and gradient elements' editing (DESIGN 5).

local shared = require("parts.shared")

local ffi, draw, size, board, inside, clamp = shared.ffi, shared.draw, shared.size, shared.board, shared.inside, shared.clamp
local readColor, find, findById, call, context = shared.readColor, shared.find, shared.findById, shared.call, shared.context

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
          -- the menu's choice comes after the event that opened it, and its callback runs as one of the panel's all the same (DESIGN 5)
          context.within(panel, function()
            inside.curveGive(curve, changed, false, true)
          end)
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
          context.within(panel, function()
            inside.curveRemove(state, curve, index)
          end)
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
