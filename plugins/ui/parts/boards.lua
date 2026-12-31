-- ui's boards: their view, blocks, pins and wires (DESIGN 5); arrows.lua has their arrows.

local shared = require("parts.shared")

local ecs, ffi, draw, triangle, size, styles = shared.ecs, shared.ffi, shared.draw, shared.triangle, shared.size, shared.styles
local panels, board, inside, clamp, isEnter = shared.panels, shared.board, shared.inside, shared.clamp, shared.isEnter
local arrange, paint, firstWhere, find, interactive = shared.arrange, shared.paint, shared.firstWhere, shared.find, shared.interactive
local findById, call, stopEditing, leaveField = shared.findById, shared.call, shared.stopEditing, shared.leaveField
local startEditing = shared.startEditing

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

-- a frame's least size, in the board's units, which a drag of its corner keeps, and the side of its corner's square that the drag takes
board.FRAME_MIN_WIDTH, board.FRAME_MIN_HEIGHT, board.FRAME_CORNER = 64, 48, 12

-- a frame's box, seen through, in its colour: a theme colour's name is looked up, as draw looks it up, and a fifth of it shows
function board.tint(color)
  local hex = color or "tabRow"

  if type(hex) == "string" and hex:sub(1, 1) ~= "#" then
    hex = ecs.setting.get("ecs.color" .. hex:sub(1, 1):upper() .. hex:sub(2))
  end

  if type(hex) ~= "string" or not hex:match("^#%x%x%x%x%x%x") then
    return nil
  end

  return hex:sub(1, 7) .. "33"
end

-- whether a box lies wholly inside another
local function within(inner, outer)
  return inner.x >= outer.x and inner.y >= outer.y and inner.x + inner.width <= outer.x + outer.width and inner.y + inner.height <= outer.y + outer.height
end

-- the frame at a point of the board, the last one on top, and the part of it there: "title", its title bar, or "corner", the square at its
-- bottom right that sizes it; nil elsewhere, where a press is beside the blocks
function board.frameAt(node, bx, by)
  for i = #node.children, 1, -1 do
    local frame = node.children[i]
    local box = frame.layout

    if frame.type == "frame" and bx >= box.x and by >= box.y and bx <= box.x + box.width and by <= box.y + box.height then
      local title = frame.children[1].layout

      if by <= title.y + title.height then
        return frame, "title"
      elseif bx >= box.x + box.width - board.FRAME_CORNER and by >= box.y + box.height - board.FRAME_CORNER then
        return frame, "corner"
      end
    end
  end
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

  -- an arrow's label stands beside the blocks, as a loop's does
  for _, one in ipairs(not wanted and node.layout.arrows or {}) do
    left, top = math.min(left, one.x), math.min(top, one.y)
    right, bottom = math.max(right, one.x + one.width), math.max(bottom, one.y + one.height)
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

  local sizing = drag and drag.board == node.id and drag.moved and drag.resize

  for _, block in ipairs(node.children) do
    local box = block.layout
    local moved = moving and moving[block.id]
    local x, y = block.x + (moved and drag.dx or 0), block.y + (moved and drag.dy or 0)

    -- a frame is as large as its width and height, which a drag of its corner changes while it drags
    if block.type == "frame" then
      local sized = sizing == block.id
      arrange(block, x, y, math.max(board.FRAME_MIN_WIDTH, block.width + (sized and drag.dx or 0)),
        math.max(board.FRAME_MIN_HEIGHT, block.height + (sized and drag.dy or 0)), state)
    else
      arrange(block, x, y, box.naturalWidth, box.naturalHeight, state)
    end

    board.adopt(block, node, layout.pins)
  end

  board.arrangeArrows(node)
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
  local left, top = view.x, view.y
  local right, bottom = left + box.width / zoom, top + box.height / zoom

  -- the frames first, under the wires and the blocks: a box seen through, its title bar, and the mark of its corner
  for _, frame in ipairs(node.children) do
    local at = frame.layout

    if frame.type == "frame" and at.x < right and at.x + at.width > left and at.y < bottom and at.y + at.height > top then
      frame.background = board.tint(frame.color)
      paint(frame, surface, state)
      local c = board.FRAME_CORNER
      triangle(surface, at.x + at.width - 2, at.y + at.height - c, at.x + at.width - 2, at.y + at.height - 2, at.x + at.width - c, at.y + at.height - 2,
        frame.color or "tabRow")

      if box.chosen[frame.id] then
        draw.roundedOutline(surface, at.x - 1, at.y - 1, at.width + 2, at.height + 2, size.radius + 1, 2, "accent")
      end
    end
  end

  for _, wire in ipairs(node.wires or {}) do
    local from, to = pins[wire.from], pins[wire.to]

    if from and to then
      local x1, y1 = board.pinCentre(from)
      local x2, y2 = board.pinCentre(to)
      board.paintWire(surface, x1, y1, from.side ~= "in", x2, y2, to.side == "out", wire.color or from.color or "accent")
    end
  end

  board.paintArrows(node, surface, state)

  for _, block in ipairs(node.children) do
    local at = block.layout

    if block.type ~= "frame" and at.x < right and at.x + at.width > left and at.y < bottom and at.y + at.height > top then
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

  board.paintConnecting(node, surface, state)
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

-- whether a press, with nothing held, is on one of several chosen blocks and frames: it keeps them chosen, so a drag moves them all, and its release
-- without a move chooses the one alone, as in a list
local function amongChosen(chosen, id, how)
  return not how and chosen[id] ~= nil and next(chosen, (next(chosen))) ~= nil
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
  local frame, part, arrow = nil, nil, nil
  -- a press on a block's edge, a little outside it too, chooses the block, and its drag makes an arrow
  local edged, onEdge = board.edgeAt(node, bx, by)
  block = onEdge and edged or block

  if not block then
    frame, part = board.frameAt(node, bx, by)
    arrow = not frame and board.arrowAt(node, bx, by) or nil
  end

  if frame and part == "corner" then
    -- a drag of a frame's corner sizes it, its corner on the grid
    state.boardDrag = { board = node.id, resize = frame.id, x = bx, y = by, fromX = frame.x + frame.width, fromY = frame.y + frame.height,
      dx = 0, dy = 0, moved = false }
  elseif frame then
    local among = amongChosen(chosen, frame.id, how)

    if not among then
      call(node.onSelect, frame.id, how, nil)
    end

    -- a frame moves with the blocks and the frames wholly inside it, and with the chosen ones when it is one of them
    if not (how and chosen[frame.id]) then
      local ids = { [frame.id] = true }

      for _, other in ipairs(node.children) do
        if other ~= frame and within(other.layout, frame.layout) then
          ids[other.id] = true
        end
      end

      for id in pairs(not how and chosen[frame.id] and chosen or {}) do
        ids[id] = true
      end

      state.boardDrag = { board = node.id, block = frame.id, ids = ids, x = bx, y = by, fromX = frame.x, fromY = frame.y, dx = 0, dy = 0,
        moved = false, alone = among, clicks = event.clicks or 1, modified = event.ctrl or event.shift }
    end
  elseif arrow then
    -- an arrow is chosen and opened as a block, and does not move by itself
    local among = amongChosen(chosen, arrow.id, how)

    if not among then
      call(node.onSelect, arrow.id, how, nil)
    end

    state.boardDrag = { board = node.id, block = arrow.id, still = true, alone = among, clicks = event.clicks or 1, modified = event.ctrl or event.shift }
  elseif block then
    local among = amongChosen(chosen, block.id, how)

    if not among then
      call(node.onSelect, block.id, how, nil)
    end

    if onEdge and not how then
      state.boardDrag = { board = node.id, block = block.id, connect = true, x = bx, y = by, moved = false, alone = among, clicks = event.clicks or 1 }
      panel:redraw()
      return true
    end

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
        moved = false, alone = among, clicks = event.clicks or 1, modified = event.ctrl or event.shift }
    end
  else
    state.boardDrag = { board = node.id, rect = true, x = bx, y = by, toX = bx, toY = by, add = event.shift or event.ctrl }
  end

  panel:redraw()
  return true
end

-- moves a board's view sideways by a distance in the panel's units, to the right for a positive one, as a wheel across does
function board.slide(panel, node, distance)
  local view = node.layout.view
  view.x = view.x + distance / view.zoom
  panel:redraw()
  return distance ~= 0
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
  elseif drag.still then
    return true
  else
    local bx, by = board.point(node, x, y)
    local dx, dy = bx - drag.x, by - drag.y

    if not drag.moved and (math.abs(dx) + math.abs(dy)) * view.zoom <= (tonumber(ecs.setting.get("ecs.dragThreshold")) or 8) then
      return true
    end

    if drag.connect then
      local over = board.edgeAt(node, bx, by)
      drag.moved, drag.toX, drag.toY, drag.over = true, bx, by, over and over.id
      panel:redraw()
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

-- the release that ends a drag on a board: the moved blocks' places go to onMove, the rectangle's blocks to onSelect, and a click on one of
-- several chosen blocks chooses it alone, as a second click opens it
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

      for _, one in ipairs(node.layout.arrows) do
        if node.layout.chosen[one.arrow.id] then
          ids[#ids + 1] = one.arrow.id
        end
      end
    end

    for _, block in ipairs(node.children) do
      local box = block.layout

      -- a rectangle chooses blocks, not the frames behind them
      if block.type ~= "frame" and not clicked and not seen[block.id] and box.x < right and box.x + box.width > left and box.y < bottom and box.y + box.height > top then
        ids[#ids + 1] = block.id
      end
    end

    if not (clicked and drag.add) then
      call(node.onSelect, ids[1], "range", ids)
    end
  elseif drag.resize then
    for _, frame in ipairs(node.children) do
      if drag.moved and frame.id == drag.resize then
        call(node.onMove, { [frame.id] = { x = frame.x, y = frame.y, width = math.max(board.FRAME_MIN_WIDTH, frame.width + drag.dx),
          height = math.max(board.FRAME_MIN_HEIGHT, frame.height + drag.dy) } })
      end
    end
  elseif drag.connect and drag.moved then
    local view, box = node.layout.view, node.layout
    -- the pointer left the block where the drag began, whose dots show again once it moves over one
    state.overEdges, state.onEdge = nil, false

    -- an arrow let go outside the board is given up
    if drag.toX >= view.x and drag.toY >= view.y and drag.toX <= view.x + box.width / view.zoom and drag.toY <= view.y + box.height / view.zoom then
      call(node.onConnect, drag.block, drag.over, drag.toX, drag.toY)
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

    for _, one in ipairs(node.layout.arrows) do
      if chosen[one.arrow.id] then
        call(node.onOpen, one.arrow.id)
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

  -- a frame's title bar is its block there, for a menu and a drop
  if not block then
    local bx, by = board.point(node, x, y)
    local frame, part = board.frameAt(node, bx, by)
    block = part == "title" and frame or nil
  end

  return block and block.id
end

-- the id of a board's block at a point of the panel, else of its arrow there, for a menu, or nil
function board.itemAt(node, x, y)
  local block = board.blockAt(node, x, y)
  local arrow = not block and board.arrowAt(node, board.point(node, x, y))
  return block or arrow and arrow.id or nil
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
