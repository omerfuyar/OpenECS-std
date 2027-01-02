-- ui's elements that have a room which the panel draws: the strip of time, with its ruler, marks and lines of where something plays, and the canvas,
-- such as a picture that moves and zooms; their views, and the pointer on them (DESIGN 5).

local shared = require("parts.shared")
local vars = shared.vars

local ecs, draw, size, board, inside = shared.ecs, shared.draw, shared.size, shared.board, shared.inside
local clamp, lineHeight, ellipsize, measureText = shared.clamp, shared.lineHeight, shared.ellipsize, shared.measureText
local fontOf, fontSizeOf, findById, call, leaveField = shared.fontOf, shared.fontSizeOf, shared.findById, shared.call, shared.leaveField

-- rooms holds what both elements do, and what the other parts of ui call
local rooms, strip, canvas = {}, {}, {}
inside.rooms, inside.strip, inside.canvas = rooms, strip, canvas

-- the types of the elements that have a room
rooms.TYPES = { timeline = strip, canvas = canvas }

-- the view that an element keeps under its id: what is at its room's left edge, a strip's time or a canvas's x, at its top, a canvas's y, the
-- zoom, and zoomed once the user chose them, as everything shows until then
function rooms.viewOf(state, id)
  state.views = state.views or {}
  state.views[id] = state.views[id] or {}
  return state.views[id]
end

-- the zoom of the board that an element is on, or 1
function rooms.boardZoom(node)
  return node.layout.board and node.layout.board.layout.view.zoom or 1
end

-- an element's room in the panel's units, as onDraw and ui.room give it, which a board's view moves and zooms; a new table, which the panel may
-- keep
function rooms.roomOf(node)
  local room, zoom = node.layout.room, rooms.boardZoom(node)
  local x, y = board.toPanel(node, room.x, room.y)
  return { x = x, y = y, width = room.width * zoom, height = room.height * zoom, left = room.left, top = room.top, zoom = room.zoom * zoom }
end

-- whether ui.fit asked for everything again, which it gives once
function rooms.asked(node, state, view)
  if state.fits and state.fits[node.id] then
    state.fits[node.id], view.zoomed = nil, nil
  end
end

function rooms.arrange(node, state)
  rooms.TYPES[node.type].arrange(node, state)
end

-- the room that the panel draws
function rooms.paintRoom()
  local node, surface = inside.arguments()
  local room = node.layout.room
  draw.own(surface, room.x, room.y, room.width, room.height, node.onDraw, rooms.roomOf(node))
end

-- paints an element inside its box, the panel's drawing inside its room
function rooms.paint(node, surface, state)
  local box = node.layout
  inside.clip(surface, box.x, box.y, box.width, box.height, rooms.TYPES[node.type].paintInside, node, state)
end

function rooms.paintOwn(node, surface, state)
  local room = node.layout.room

  if node.onDraw and room.width > 0 and room.height > 0 then
    inside.clip(surface, room.x, room.y, room.width, room.height, rooms.paintRoom, node, state)
  end
end

-- the element with a room at a point, or nil
function rooms.at(root, x, y)
  return shared.find(root, x, y, function(node)
    return rooms.TYPES[node.type] ~= nil
  end)
end

-- a press of the middle button, or of the first with Alt, starts to move the view
function rooms.pan(panel, state, node, x, y)
  local room = node.layout.room
  state.roomDrag = { id = node.id, pan = true, x = x, y = y, left = room.left, top = room.top }
  panel:redraw()
  return true
end

-- a press of the first button: with Alt it moves the view, and on a strip's ruler or marks it is the strip's; the rest is the panel's, as it draws
-- the room. Whether the element took the press
function rooms.press(panel, state, event, node, x, y)
  if event.alt then
    return rooms.pan(panel, state, node, x, y)
  end

  return node.type == "timeline" and strip.press(panel, state, node, x, y)
end

-- a move of the pointer during a drag of the view, or of a strip's ruler or mark
function rooms.drag(panel, state, x, y)
  local drag = state.roomDrag
  local node = findById(state.root, drag.id)

  if not node then
    state.roomDrag = nil
    return false
  end

  if drag.pan then
    local view, zoom = rooms.viewOf(state, node.id), rooms.roomOf(node).zoom
    view.left, view.top = drag.left - (x - drag.x) / zoom, drag.top - (y - drag.y) / zoom
    view.zoomed = view.zoomed or node.type == "canvas" or nil
    rooms.TYPES[node.type].keepInside(node, view)
  else
    strip.drag(node, drag, x, y)
  end

  panel:redraw()
  return true
end

-- the release that ends a drag
function rooms.release(state, drag)
  local node = findById(state.root, drag.id)

  if node and not drag.pan then
    strip.release(node, drag)
  end
end

-- the wheel on an element with a room
function rooms.wheel(panel, state, node, event, x, y)
  local view = rooms.viewOf(state, node.id)
  x, y = board.into(node, x, y)
  rooms.TYPES[node.type].wheel(node, view, event, x, y)
  view.zoomed = true
  rooms.TYPES[node.type].keepInside(node, view)
  panel:redraw()
  return true
end

-- the views that the user chose, which a panel's saved state keeps, or nil
function rooms.saved(state)
  local saved = nil

  for id, view in pairs(state.views or {}) do
    if view.zoomed and type(id) == "string" then
      saved = saved or {}
      saved[id] = { left = view.left, top = view.top, zoom = view.zoom }
    end
  end

  return saved
end

function rooms.restore(state, saved)
  for id, view in pairs(type(saved) == "table" and saved or {}) do
    if type(view) == "table" and type(view.left) == "number" and type(view.zoom) == "number" and view.zoom > 0 then
      rooms.viewOf(state, id).zoomed = true
      state.views[id].left, state.views[id].top, state.views[id].zoom = view.left, tonumber(view.top) or 0, view.zoom
    end
  end
end

-- a strip of time

-- the room at a strip's ends, in layout units; the least width between two numbers of its ruler; its greatest zoom without maxZoom, in layout
-- units for each second; the widest that a mark's label grows, and the room at the label's sides; and how far a press moves before it moves
-- its mark, so a click that shakes is still a click
strip.SIDE, strip.APART, strip.ZOOM, strip.LABEL, strip.PAD, strip.START = 12, 60, 20000, 110, 5, 3
-- the steps between the ruler's numbers, in seconds, of which it takes the first that leaves them room
strip.STEPS = { 0.001, 0.002, 0.005, 0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 30, 60, 300, 600, 1800, 3600 }

-- the zoom at which the whole length shows, which fitZoom keeps from growing too large, as for a length of a few frames
function strip.least(node)
  local width = math.max(node.layout.width - 2 * strip.SIDE, 1)
  return math.min(width / math.max(node.length, 0.001), node.fitZoom or math.huge, node.maxZoom or strip.ZOOM)
end

-- keeps the view on the length, with the room at its ends
function strip.keepInside(node, view)
  local side = strip.SIDE / view.zoom
  view.left, view.top = clamp(view.left, -side, math.max(-side, node.length + side - node.layout.width / view.zoom)), 0
end

-- where a time is in the strip, and the time at a place, in the units that the strip is laid out in
function strip.placeOf(node, time)
  local room = node.layout.room
  return room.x + (time - room.left) * room.zoom
end

function strip.timeAt(node, x)
  local room = node.layout.room
  return room.left + (x - room.x) / room.zoom
end

-- the flags of the marks in their row: each at its mark's time, or before it for the end of a part, and after the flag before it where
-- both would stand at one place, so the marks at one time can all be read and dragged
function strip.placeFlags(node, top, height)
  local font, textSize = fontOf(node), fontSizeOf(node)
  local flags, order = {}, {}

  for i, mark in ipairs(node.marks or {}) do
    order[i] = { mark = mark, index = i }
  end

  table.sort(order, function(a, b)
    return a.mark.at < b.mark.at or a.mark.at == b.mark.at and a.index < b.index
  end)

  local free = -math.huge

  for i, one in ipairs(order) do
    local mark = one.mark
    local label = tostring(mark.label or mark.id)
    local text = ellipsize(font, label, textSize, strip.LABEL)
    local width = measureText(font, text, textSize) + 2 * strip.PAD
    local line = math.floor(strip.placeOf(node, mark.at))
    local x = math.max(free, mark.before and line - width + 1 or line)
    flags[i] = { mark = mark, index = one.index, text = text, cut = text ~= label and label or nil, line = line, x = x, y = top, width = width, height = height }
    free = x + width + 1
  end

  return flags
end

-- places a strip's ruler, the row of its marks and the room under them, which the panel draws, and brings its view up to date: the whole
-- length, until the user zooms. While a button is held the zoom stays, so a drag that changes the length keeps what is under the pointer there
function strip.arrange(node, state)
  local box = node.layout
  local line = lineHeight(fontOf(node), fontSizeOf(node))
  local ruler, row = line + 6, node.marks and line + 4 or 0
  local view, least = rooms.viewOf(state, node.id), strip.least(node)
  rooms.asked(node, state, view)

  if not state.held or not view.zoom then
    if not view.zoomed or view.zoom <= least then
      view.zoom, view.left, view.zoomed = least, -strip.SIDE / least, nil
    end

    view.zoom = math.min(view.zoom, node.maxZoom or strip.ZOOM)
    strip.keepInside(node, view)
  end

  box.ruler = ruler
  box.room = { x = box.x, y = box.y + ruler + row, width = box.width, height = math.max(0, box.height - ruler - row), left = view.left, top = 0, zoom = view.zoom }
  box.flags = strip.placeFlags(node, box.y + ruler, row)
end

-- a time as the ruler writes it, to its step: as seconds, or as minutes and seconds for a length of a minute or more
local function timeText(time, step, length)
  if length < 60 then
    return ("%.4g"):format(time)
  end

  local digits = step >= 1 and 0 or math.max(1, math.ceil(-math.log10(step) - 1e-9))
  return ("%%d:%%0%d.%df"):format(digits > 0 and digits + 3 or 2, digits):format(math.floor(time / 60 + 1e-9), math.max(0, time - 60 * math.floor(time / 60 + 1e-9)))
end

-- the ruler: a line at each step of the time, with the time beside it while there is room
function strip.paintRuler(node, surface)
  local box, room = node.layout, node.layout.room
  local font, textSize = fontOf(node), fontSizeOf(node)
  local step = strip.STEPS[#strip.STEPS]

  for _, one in ipairs(strip.STEPS) do
    if one * room.zoom >= strip.APART then
      step = one
      break
    end
  end

  draw.fill(surface, box.x, box.y, box.width, box.ruler, "card")
  local last = math.min(node.length, strip.timeAt(node, box.x + box.width))

  for i = math.max(0, math.floor(room.left / step)), math.floor(last / step + 1e-6) do
    local x, text = math.floor(strip.placeOf(node, i * step)), timeText(i * step, step, node.length)
    draw.fill(surface, x, box.y + box.ruler - 5, 1, 5, "textDim")

    if x + 3 + measureText(font, text, textSize) <= box.x + box.width then
      draw.text(surface, font, text, x + 3, box.y + 1, textSize, "textDim")
    end
  end
end

-- what a strip's box clips: the panel's drawing, then over it the marks' lines and flags, and the lines of where something plays
function strip.paintInside()
  local node, surface, state = inside.arguments()
  local box = node.layout
  local font, textSize = fontOf(node), fontSizeOf(node)
  rooms.paintOwn(node, surface, state)
  strip.paintRuler(node, surface)

  for _, flag in ipairs(box.flags) do
    draw.fill(surface, flag.line, flag.y, 1, box.y + box.height - flag.y, flag.mark.color or "text")
  end

  for _, flag in ipairs(box.flags) do
    draw.fill(surface, flag.x, flag.y, flag.width, flag.height, flag.mark.color or "text")
    draw.text(surface, font, flag.text, flag.x + strip.PAD, flag.y + 2, textSize, "background")
  end

  for _, at in ipairs(type(node.at) == "table" and node.at or { node.at }) do
    if at == at then
      local x = strip.placeOf(node, at)
      shared.triangle(surface, x - 4, box.y + box.ruler - 6, x + 6, box.y + box.ruler - 6, x + 1, box.y + box.ruler, "warning")
      draw.fill(surface, x, box.y + box.ruler, 2, box.height - box.ruler, "warning")
    end
  end
end

-- the flag at a point of the panel, the last one on top, or nil
function strip.flagAt(node, x, y)
  x, y = board.into(node, x, y)
  local box = node.layout

  if x < box.x or x >= box.x + box.width then
    return nil
  end

  -- a canvas has none
  for i = #(box.flags or {}), 1, -1 do
    local flag = box.flags[i]

    if x >= flag.x and x < flag.x + flag.width and y >= flag.y and y < flag.y + flag.height then
      return flag
    end
  end
end

-- whether a drag moves a mark
function strip.moves(node, mark)
  return not mark.fixed and not node.disabled and (node.onChange ~= nil or node.onSubmit ~= nil)
end

-- a press of the first button: on a mark's flag it chooses the mark and starts to move it, and on the ruler it gives the time there. Whether the
-- strip took the press
function strip.press(panel, state, node, x, y)
  local flag = strip.flagAt(node, x, y)
  local placeX, placeY = board.into(node, x, y)

  if node.disabled or not flag and (placeY >= node.layout.y + node.layout.ruler or not node.onSeek) then
    return false
  end

  leaveField(panel, state)

  if flag then
    call(node.onSelect, flag.mark.id)

    if strip.moves(node, flag.mark) then
      state.roomDrag = { id = node.id, mark = flag.mark.id, start = flag.mark.at, x = x, hold = strip.timeAt(node, placeX) - flag.mark.at }
    end
  else
    state.roomDrag = { id = node.id, seek = true }
    rooms.drag(panel, state, x, y)
  end

  panel:redraw()
  return true
end

-- a move of the pointer during a drag of the ruler or a mark, which stays on the length
function strip.drag(node, drag, x, y)
  local time = strip.timeAt(node, (board.into(node, x, y)))

  if drag.seek then
    drag.at = clamp(time, 0, node.length)
    call(node.onSeek, drag.at, true)
  elseif drag.at or math.abs(x - drag.x) > strip.START then
    drag.at = clamp(time - drag.hold, 0, node.length)
    call(node.onChange, drag.mark, drag.at)
  end
end

-- the release that ends a drag: a mark that moved goes to onSubmit, and the ruler's time to onSeek once more
function strip.release(node, drag)
  if drag.at and drag.seek then
    call(node.onSeek, drag.at, false)
  elseif drag.at then
    call(node.onSubmit, drag.mark, drag.at)
  end
end

-- Escape during a mark's drag: onCancel runs, or, without it, onSubmit gets the time that the drag started from
function strip.cancel(state)
  local drag = state.roomDrag
  local node = findById(state.root, drag.id)
  state.roomDrag = nil

  if node and drag.at then
    if node.onCancel then
      call(node.onCancel, drag.mark)
    else
      call(node.onSubmit, drag.mark, drag.start)
    end
  end
end

-- the wheel moves along the time, across or not, and with Ctrl zooms around the pointer, a step by a fifth, as on a board
function strip.wheel(node, view, event, x)
  local across, down = event.scrollX or 0, event.scrollY or 0

  if event.ctrl then
    local time, least = strip.timeAt(node, x), strip.least(node)
    view.zoom = clamp(view.zoom * 1.2 ^ (down ~= 0 and down or across), least, math.max(least, node.maxZoom or strip.ZOOM))
    view.left = time - (x - node.layout.x) / view.zoom
  else
    view.left = view.left + (across - down) * size.wheelStep / view.zoom
  end
end

-- the flag of an id, the strip's and its mark's with a colon between, as an item of a list is named
function strip.flagBox(root, id)
  local found = nil

  shared.firstWhere(root, function(node)
    for _, flag in ipairs(node.type == "timeline" and node.layout.flags or {}) do
      if ("%s:%s"):format(node.id, flag.mark.id) == id then
        local x, y = board.toPanel(node, flag.x, flag.y)
        local zoom = rooms.boardZoom(node)
        found = { x = x, y = y, width = flag.width * zoom, height = flag.height * zoom }
        return true
      end
    end

    return false
  end)

  return found
end

-- checks a strip's marks and its length, which ui.timeline gives
function strip.check(node)
  ecs.check(node.id, "A timeline needs an id, which keeps its view.")
  ecs.check(type(node.length) == "number" and node.length >= 0, "A timeline needs its length, in seconds.")

  for _, mark in ipairs(node.marks or {}) do
    ecs.check(type(mark) == "table" and mark.id ~= nil and type(mark.at) == "number", "A timeline's mark needs an id and its time as at.")
  end
end

-- a canvas

-- the room around what a canvas shows whole, in layout units; the least of it that stays in view; the greatest zoom at which it shows whole, and
-- its greatest zoom, each when the canvas gives none
canvas.SIDE, canvas.STAYS, canvas.FIT, canvas.ZOOM = 8, 32, 16, 32

-- the zoom at which everything shows, or its whole width with fit = "width": by a whole number of times above its own size, so each pixel of a
-- picture is as large as the others
function canvas.whole(node)
  local box, content = node.layout, node.layout.content
  local across = math.max(box.width - 2 * canvas.SIDE, 1) / math.max(content.width, 1)
  local down = math.max(box.height - 2 * canvas.SIDE, 1) / math.max(content.height, 1)
  local zoom = math.min(node.fit == "width" and across or math.min(across, down), node.fitZoom or canvas.FIT, node.maxZoom or canvas.ZOOM)
  return zoom >= 1 and math.floor(zoom) or zoom
end

-- keeps a part of what the canvas shows in view
function canvas.keepInside(node, view)
  local box, content = node.layout, node.layout.content

  local function kept(at, length, room)
    local stays = math.min(canvas.STAYS / view.zoom, length)
    return clamp(at, stays - room / view.zoom, length - stays)
  end

  view.left, view.top = kept(view.left, content.width, box.width), kept(view.top, content.height, box.height)
end

-- a canvas's room is its box; until the user moves or zooms it, it shows everything in its middle, and what has no room from its start
function canvas.arrange(node, state)
  local box, view = node.layout, rooms.viewOf(state, node.id)
  local pictureWidth, pictureHeight = 0, 0

  if node.picture then
    pictureWidth, pictureHeight = draw.imageSize(node.picture)
  end

  box.content = { width = node.contentWidth or pictureWidth, height = node.contentHeight or pictureHeight }
  rooms.asked(node, state, view)

  local function placed(length, room)
    return length * view.zoom <= room and (length - room / view.zoom) / 2 or -canvas.SIDE / view.zoom
  end

  if not view.zoomed or not view.zoom then
    view.zoom = canvas.whole(node)
    view.left, view.top, view.wanted = placed(box.content.width, box.width), placed(box.content.height, box.height), nil
  end

  canvas.keepInside(node, view)

  -- what it shows starts on a whole pixel of the surface, so a picture's pixels are as sharp as they can be
  local scale = vars.surfaceScale or 1

  local function snapped(at, start)
    return (start - math.floor((start - at * view.zoom) * scale + 0.5) / scale) / view.zoom
  end

  box.room = { x = box.x, y = box.y, width = box.width, height = box.height, left = snapped(view.left, box.x), top = snapped(view.top, box.y), zoom = view.zoom }
end

-- what a canvas's box clips: its picture, and the panel's drawing over it
function canvas.paintInside()
  local node, surface, state = inside.arguments()
  local room, content = node.layout.room, node.layout.content

  if node.picture then
    draw.image(surface, node.picture, room.x - room.left * room.zoom, room.y - room.top * room.zoom, content.width * room.zoom, content.height * room.zoom)
  end

  rooms.paintOwn(node, surface, state)
end

-- the wheel zooms around the pointer, as on a board: by a fifth a step below its own size, and by whole numbers above it, of which a step takes at
-- least one; what a touchpad's small steps add up to is kept in wanted. Across, as Shift turns it, it moves the view
function canvas.wheel(node, view, event, x, y)
  local across, down = event.scrollX or 0, event.scrollY or 0
  local room = node.layout.room

  if down ~= 0 then
    local least, most = node.minZoom or math.min(1, canvas.whole(node)), node.maxZoom or canvas.ZOOM
    local wanted = clamp((view.wanted or view.zoom) * 1.2 ^ down, least, most)
    local zoom = wanted >= 1 and math.floor(wanted + 0.5) or wanted

    if zoom == view.zoom and math.abs(down) >= 1 then
      zoom = clamp(zoom + (down > 0 and 1 or -1), least, most)
      wanted = zoom
    end

    local atX, atY = room.left + (x - room.x) / view.zoom, room.top + (y - room.y) / view.zoom
    view.zoom, view.wanted = zoom, wanted
    view.left, view.top = atX - (x - room.x) / zoom, atY - (y - room.y) / zoom
  end

  view.left = view.left + across * size.wheelStep / view.zoom
end
