-- ui's boards: the arrows between their blocks, and the drag from a block's edge that makes one (DESIGN 5).

local shared = require("parts.shared")

local ffi, draw, triangle, size, styles = shared.ffi, shared.draw, shared.triangle, shared.size, shared.styles
local board, lineHeight, measureText, fontSizeOf = shared.board, shared.lineHeight, shared.measureText, shared.fontSizeOf

-- An arrow goes straight from the middle of a block to that of another, and shows from the one's edge to the other's, with its label in its
-- middle. The arrows between the same two blocks, either way, bow apart, so each label has room, and one from a block to itself is a loop on
-- the block's top. board.arrangeArrows works out where they are at each show, in the board's units, as the blocks move

-- how many parts an arrow's curve is drawn with; its head's length and half its width; how near a press takes it; the room around its label, and
-- between two arrows' labels
local STEPS, HEAD, HEAD_HALF, NEAR, LABEL_X, LABEL_Y, APART = 24, 10, 5, 5, 5, 1, 6
-- how far inside and outside a block's edge a press starts an arrow, and how large the dots are that show where
local RIM_IN, RIM_OUT, DOT = 6, 5, 4

-- the size of an arrow's label with the room around it, or none without a label
local function labelSize(arrow)
  if arrow.label == nil or arrow.label == "" then
    return 0, 0
  end

  local font, textSize = draw.font("ui"), fontSizeOf(styles.note)
  return measureText(font, arrow.label, textSize) + 2 * LABEL_X, lineHeight(font, textSize) + 2 * LABEL_Y
end

local function centre(box)
  return box.x + box.width / 2, box.y + box.height / 2
end

-- whether a box holds a point, wider by a distance on each side
local function holds(box, x, y, by)
  return x >= box.x - by and y >= box.y - by and x <= box.x + box.width + by and y <= box.y + box.height + by
end

-- the point of a curve of three points, from 0 to 1
local function onCurve(curve, t)
  local u = 1 - t
  return u * u * curve[1] + 2 * u * t * curve[3] + t * t * curve[5], u * u * curve[2] + 2 * u * t * curve[4] + t * t * curve[6]
end

-- where a curve crosses a box's edge, between a place inside it and one outside
local function crossing(curve, box, inner, outer)
  for _ = 1, 12 do
    local middle = (inner + outer) / 2
    local x, y = onCurve(curve, middle)

    if holds(box, x, y, 0) then
      inner = middle
    else
      outer = middle
    end
  end

  return outer
end

-- the part of a curve between two boxes, from the last place in the first to the first place in the second after it; nil when they leave none
local function between(curve, from, to)
  local first, last = nil, nil

  for i = 1, STEPS do
    local x, y = onCurve(curve, i / STEPS)

    if first == nil and not holds(from, x, y, 0) then
      first = crossing(curve, from, (i - 1) / STEPS, i / STEPS)
    end

    if first ~= nil and holds(to, x, y, 0) then
      last = crossing(curve, to, i / STEPS, (i - 1) / STEPS)
      break
    end
  end

  if first == nil or last == nil or last <= first then
    return nil
  end

  return first, last
end

-- keeps where an arrow is: the points of its line, its head's tip and way, and its label's box
local function place(layout, arrow, points, x, y)
  local width, height = labelSize(arrow)
  layout[#layout + 1] = { arrow = arrow, points = points, x = x - width / 2, y = y - height / 2, width = width, height = height }
end

-- a loop on a block's top, the first the lowest
local function loop(layout, arrow, box, number, tallest)
  local x, top = box.x + box.width / 2, box.y
  local out, height = 16 + 4 * number, 32 + (number - 1) * (tallest + APART)
  local points = {}

  for i = 0, STEPS do
    local t = i / STEPS
    local u = 1 - t
    local a, b, c, d = u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t
    points[#points + 1] = a * (x - 8) + b * (x - out - 8) + c * (x + out + 8) + d * (x + 8)
    -- the curve rises to three quarters of its two middle points
    points[#points + 1] = top - (b + c) * height / 0.75
  end

  place(layout, arrow, points, x, top - height)
end

-- the arrows between two blocks, each as far from the next as their labels need across the way between the blocks
local function bundle(layout, arrows, boxes, tallest)
  local a, b = boxes[arrows[1].from], boxes[arrows[1].to]
  local ax, ay = centre(a)
  local bx, by = centre(b)
  local dx, dy = bx - ax, by - ay
  local length = math.max(1, math.sqrt(dx * dx + dy * dy))
  local nx, ny = -dy / length, dx / length
  local widest = 0

  for _, arrow in ipairs(arrows) do
    widest = math.max(widest, (labelSize(arrow)))
  end

  local step = math.abs(nx) * widest + math.abs(ny) * tallest + APART
  -- the ends stand apart too, as far as both blocks' edges have room
  local room = 0.35 * math.min(math.abs(nx) * a.width + math.abs(ny) * a.height, math.abs(nx) * b.width + math.abs(ny) * b.height)

  for i, arrow in ipairs(arrows) do
    local offset = (i - (#arrows + 1) / 2) * step
    local aside = math.max(-room, math.min(room, offset * 0.6))
    local curve = { ax + nx * aside, ay + ny * aside, (ax + bx) / 2 + nx * (2 * offset - aside), (ay + by) / 2 + ny * (2 * offset - aside), bx + nx * aside, by + ny * aside }
    local from, to = a, b

    if arrow.from ~= arrows[1].from then
      curve[1], curve[2], curve[5], curve[6] = curve[5], curve[6], curve[1], curve[2]
      from, to = b, a
    end

    local first, last = between(curve, from, to)
    local points = {}

    for step = 0, first and STEPS or -1 do
      points[#points + 1], points[#points + 2] = onCurve(curve, first + (last - first) * step / STEPS)
    end

    place(layout, arrow, points, onCurve(curve, first and (first + last) / 2 or 0.5))
  end
end

-- works out where a board's arrows are, once its blocks are placed; one that names no block of the board does not show
function board.arrangeArrows(node)
  local layout = {}
  node.layout.arrows = layout

  if not node.arrows then
    return
  end

  local boxes, bundles, order, loops, tallest = {}, {}, {}, {}, 0

  for _, block in ipairs(node.children) do
    if block.type ~= "frame" then
      boxes[block.id] = block.layout
    end
  end

  for _, arrow in ipairs(node.arrows) do
    local from, to = arrow.from, arrow.to
    tallest = math.max(tallest, (select(2, labelSize(arrow))))

    if boxes[from] and boxes[to] and from ~= to then
      -- the arrows of two blocks are one bundle, whichever way each goes
      local list = bundles[from] and bundles[from][to] or bundles[to] and bundles[to][from]

      if not list then
        list = {}
        bundles[from] = bundles[from] or {}
        bundles[from][to], order[#order + 1] = list, list
      end

      list[#list + 1] = arrow
    end
  end

  for _, list in ipairs(order) do
    bundle(layout, list, boxes, tallest)
  end

  for _, arrow in ipairs(node.arrows) do
    if arrow.from == arrow.to and boxes[arrow.from] then
      loops[arrow.from] = (loops[arrow.from] or 0) + 1
      loop(layout, arrow, boxes[arrow.from], loops[arrow.from], tallest)
    end
  end
end

-- how far a point is from a line between two others
local function distance(x, y, x1, y1, x2, y2)
  local dx, dy = x2 - x1, y2 - y1
  local length = dx * dx + dy * dy
  local t = length > 0 and math.max(0, math.min(1, ((x - x1) * dx + (y - y1) * dy) / length)) or 0
  local ox, oy = x1 + t * dx - x, y1 + t * dy - y
  return math.sqrt(ox * ox + oy * oy)
end

-- the arrow at a point of the board: the one whose label is there, the last on top, else the nearest whose line is
function board.arrowAt(node, x, y)
  local placed = node.layout.arrows or {}

  for i = #placed, 1, -1 do
    if placed[i].width > 0 and holds(placed[i], x, y, 0) then
      return placed[i].arrow, i
    end
  end

  local nearest, found, number = math.max(NEAR, NEAR / node.layout.view.zoom), nil, nil

  for i, one in ipairs(placed) do
    for p = 1, #one.points - 3, 2 do
      local far = distance(x, y, one.points[p], one.points[p + 1], one.points[p + 2], one.points[p + 3])

      if far <= nearest then
        nearest, found, number = far, one.arrow, i
      end
    end
  end

  return found, number
end

-- the box of an arrow's label, by the arrow's id, or nil
function board.arrowBox(node, id)
  for _, one in ipairs(node.layout.arrows or {}) do
    if one.arrow.id == id then
      return one
    end
  end
end

-- the block at a point of a board with onConnect, the last on top, and whether the point is on its edge, where a drag makes an arrow
function board.edgeAt(node, x, y)
  for i = node.onConnect and #node.children or 0, 1, -1 do
    local block = node.children[i]
    local box = block.layout

    if block.type ~= "frame" and holds(box, x, y, RIM_OUT) then
      return block, not holds(box, x, y, -RIM_IN)
    end
  end
end

-- draws a line through points as a strip, from its first to its last, but for the last part of it that a head covers
local function paintLine(surface, points, half, color, covered)
  local count = #points / 2
  local tipX, tipY = points[#points - 1], points[#points]

  while covered > 0 and count > 2 and math.sqrt((points[count * 2 - 1] - tipX) ^ 2 + (points[count * 2] - tipY) ^ 2) < covered do
    count = count - 1
  end

  local corners, indices = ffi.new("float[?]", count * 4), ffi.new("uint32_t[?]", (count - 1) * 6)

  for i = 0, count - 1 do
    local before, after = math.max(0, i - 1) * 2, math.min(count - 1, i + 1) * 2
    local dx, dy = points[after + 1] - points[before + 1], points[after + 2] - points[before + 2]
    local length = math.max(0.001, math.sqrt(dx * dx + dy * dy))
    local nx, ny, x, y = -dy / length * half, dx / length * half, points[i * 2 + 1], points[i * 2 + 2]
    corners[i * 4], corners[i * 4 + 1], corners[i * 4 + 2], corners[i * 4 + 3] = x + nx, y + ny, x - nx, y - ny

    if i > 0 then
      local first, at = (i - 1) * 2, (i - 1) * 6
      indices[at], indices[at + 1], indices[at + 2] = first, first + 1, first + 2
      indices[at + 3], indices[at + 4], indices[at + 5] = first + 1, first + 3, first + 2
    end
  end

  draw.triangles(surface, corners, indices, color)
end

-- an arrow through points: its line, and its head, whose tip is the last of them
local function paintArrow(surface, points, half, color)
  local count = #points

  if count < 4 then
    return
  end

  paintLine(surface, points, half, color, HEAD * 0.7)
  local x, y = points[count - 1], points[count]
  local back = count - 3

  -- the head turns as the line does over its length
  while back > 1 and math.sqrt((points[back] - x) ^ 2 + (points[back + 1] - y) ^ 2) < HEAD do
    back = back - 2
  end

  local dx, dy = x - points[back], y - points[back + 1]
  local length = math.max(0.001, math.sqrt(dx * dx + dy * dy))
  dx, dy = dx / length, dy / length
  triangle(surface, x, y, x - dx * HEAD - dy * HEAD_HALF, y - dy * HEAD + dx * HEAD_HALF, x - dx * HEAD + dy * HEAD_HALF, y - dy * HEAD - dx * HEAD_HALF, color)
end

-- draws a board's arrows, under its blocks: each in its colour, a chosen one in the accent and thicker, and the one under the pointer as the text
function board.paintArrows(node, surface, state)
  local chosen, zoom = node.layout.chosen, node.layout.view.zoom
  local half = math.max(1, 0.75 / zoom)
  local font, textSize = draw.font("ui"), fontSizeOf(styles.note)
  local over = state.overBoard == node.id and state.overArrow or nil

  local function colorOf(arrow)
    return chosen[arrow.id] and "accent" or over == arrow.id and "text" or arrow.color or "textDim"
  end

  for _, one in ipairs(node.layout.arrows) do
    paintArrow(surface, one.points, chosen[one.arrow.id] and half * 1.6 or half, colorOf(one.arrow))
  end

  -- the labels over every line, on a plate, so a line that crosses one does not cross its letters
  for _, one in ipairs(node.layout.arrows) do
    if one.width > 0 then
      draw.rounded(surface, one.x, one.y, one.width, one.height, size.radius, "panel")
      draw.roundedOutline(surface, one.x, one.y, one.width, one.height, size.radius, 1, chosen[one.arrow.id] and "accent" or "frame")
      draw.text(surface, font, one.arrow.label, one.x + LABEL_X, one.y + LABEL_Y, textSize, chosen[one.arrow.id] and "accent" or one.arrow.color or "text")
    end
  end
end

-- draws where a drag makes an arrow, over the blocks: dots on the edges of the block under the pointer, and while an arrow is dragged, its
-- line to the pointer and a frame around the block that would take it
function board.paintConnecting(node, surface, state)
  local drag = state.boardDrag

  if drag and drag.board == node.id and drag.connect then
    local from, over = nil, drag.moved and drag.over

    for _, block in ipairs(node.children) do
      from = block.id == drag.block and block.layout or from

      if over and block.id == over then
        local box = block.layout
        draw.roundedOutline(surface, box.x - 1, box.y - 1, box.width + 2, box.height + 2, size.radius + 1, 2, "accent")
      end
    end

    if from and drag.moved and not holds(from, drag.toX, drag.toY, 0) then
      local x, y = centre(from)
      local curve = { x, y, (x + drag.toX) / 2, (y + drag.toY) / 2, drag.toX, drag.toY }
      local first, points = 0, {}

      for i = 1, STEPS do
        local atX, atY = onCurve(curve, i / STEPS)

        if not holds(from, atX, atY, 0) then
          first = crossing(curve, from, (i - 1) / STEPS, i / STEPS)
          break
        end
      end

      for i = 0, STEPS do
        points[#points + 1], points[#points + 2] = onCurve(curve, first + (1 - first) * i / STEPS)
      end

      paintArrow(surface, points, math.max(1, 0.75 / node.layout.view.zoom), "accent")
    end

    return
  end

  if state.overBoard ~= node.id or not state.overEdges or drag then
    return
  end

  for _, block in ipairs(node.children) do
    if block.id == state.overEdges then
      local box = block.layout
      local x, y = centre(box)

      for _, at in ipairs({ { box.x, y }, { box.x + box.width, y }, { x, box.y }, { x, box.y + box.height } }) do
        draw.circle(surface, at[1], at[2], DOT, 0, "accent")
        draw.circle(surface, at[1], at[2], DOT, 1, "frame")
      end
    end
  end
end

-- keeps what of a board is under the pointer that is no element: an arrow, and the block whose edges take a drag; whether it changed
function board.hover(state, node, x, y, covered)
  local arrow, edges, onEdge = nil, nil, false

  if node and x and (node.onConnect or node.arrows) then
    local bx, by = board.point(node, x, y)
    local block, edge = board.edgeAt(node, bx, by)
    edges, onEdge = block and block.id, block ~= nil and edge and not covered

    if not block and not covered and not board.blockAt(node, x, y) then
      local found = board.arrowAt(node, bx, by)
      arrow = found and found.id
    end
  end

  local id = node and node.id
  local changed = state.overBoard ~= id and (state.overArrow or state.overEdges or arrow or edges) or state.overArrow ~= arrow or state.overEdges ~= edges
  state.overBoard, state.overArrow, state.overEdges, state.onEdge = id, arrow, edges, onEdge
  return changed and true or false
end
