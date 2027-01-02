-- ui's drawing the elements, and the icons (DESIGN 5).

local shared = require("parts.shared")
local vars = shared.vars

local ecs, ffi, clearTable, drawn, draw, image = shared.ecs, shared.ffi, shared.clearTable, shared.drawn, shared.draw, shared.image
local triangle, size, INTERACTIVE, TAKES_TYPING = shared.triangle, shared.size, shared.INTERACTIVE, shared.TAKES_TYPING
local fontSizeOf, fontOf, measureText, board, inside = shared.fontSizeOf, shared.fontOf, shared.measureText, shared.board, shared.inside
local lineHeight, clamp, ellipsize, spanFont = shared.lineHeight, shared.clamp, shared.ellipsize, shared.spanFont
local loadImageCached, snapNumber, readNumber, CONTAINERS = shared.loadImageCached, shared.snapNumber, shared.readNumber, shared.CONTAINERS
local choiceWidths, fieldView, shownLines = shared.choiceWidths, shared.fieldView, shared.shownLines
local widthOf, cursorRect, viewHeightOf = shared.widthOf, shared.cursorRect, shared.viewHeightOf

local function contains(node, x, y)
  local box = node.layout

  -- a block and what it holds are placed on their board, whose view moves and zooms them
  if box.board then
    x, y = board.point(box.board, x, y)
  end

  return x >= box.x and x < box.x + box.width and y >= box.y and y < box.y + box.height
end

-- whether an element scrolls: a scroll element whose content is taller than it, or a field that is edited and has more lines than it shows
local function scrollable(node)
  return node.layout.contentHeight ~= nil and node.layout.contentHeight > viewHeightOf(node)
end

-- whether a scroll element scrolls sideways: one with horizontal = true whose content is wider than it
local function scrollableAcross(node)
  return node.layout.contentWidth ~= nil and node.layout.contentWidth > node.layout.viewWidth
end

-- the length of what an element that scrolls shows, how far its content goes on beyond it, and where it is there, down its height, or across
-- its width
local function scrollSpan(node, across)
  local box = node.layout

  if across then
    return box.viewWidth, math.max(0, box.contentWidth - box.viewWidth), box.across
  end

  local view = viewHeightOf(node)
  return view, math.max(0, box.contentHeight - view), box.offset
end

-- scrolls an element to a place in its content, from its start to as far as it goes, down or across
local function scrollTo(state, node, offset, across)
  local _, farthest = scrollSpan(node, across)
  local offsets = across and state.across or state.scroll
  offsets[node.id] = clamp(offset, 0, farthest)
end

-- the start and the length of the thumb of an element that scrolls, along its height, or along its width across
local function thumb(node, across)
  local box = node.layout
  local view, travel, offset = scrollSpan(node, across)
  local length = math.max(math.min(size.thumbMin, view), view * view / (view + travel))
  local start = travel > 0 and (view - length) * offset / travel or 0
  return (across and box.x or box.y) + start, length
end

-- the first and the last byte positions of the selection of the edited field, or nil when nothing is selected; last is the position after it
local function selection(state)
  if state.anchor and state.anchor ~= state.cursorPosition then
    return math.min(state.anchor, state.cursorPosition), math.max(state.anchor, state.cursorPosition)
  end
end

-- how wide a row of tabs fades at an edge that hides tabs, in layout units; a row narrower than four of them fades over a quarter of its width
local TAB_FADE = 24

-- how far tabs that are wider together than their element are moved to the left, so the chosen one shows whole beside the fades of those that
-- are hidden around it, and how wide those fades are; one wider than the element shows its start
local function tabsScroll(node, widths, total)
  local room = node.layout.width
  local fade, start = math.min(TAB_FADE, room / 4), 0

  for i = 1, (node.selected or 1) - 1 do
    start += widths[i] or 0
  end

  local chosen = node.selected or 1
  local last = start + (widths[chosen] or 0) + (chosen < #widths and fade or 0)
  return clamp(math.min(last - room, start - (chosen > 1 and fade or 0)), 0, math.max(0, total - room)), fade
end

-- the left edges and widths of a selector's choices, shared out over its width, or of tabs, each at its own width; and for tabs how far they
-- are moved to the left, how far they go on past the element's right edge, and how wide the row fades at such an edge
local function choiceRects(node)
  local widths = choiceWidths(node, fontOf(node), fontSizeOf(node))
  local total = 0

  for _, width in ipairs(widths) do
    total += width
  end

  local scroll, fade = 0, 0

  if node.look == "tabs" then
    scroll, fade = tabsScroll(node, widths, total)
  end

  local rects, x = {}, node.layout.x - scroll

  for i, width in ipairs(widths) do
    local shared = node.look == "tabs" and width or total > 0 and width * node.layout.width / total or 0
    rects[i] = { x = x, width = shared }
    x += shared
  end

  return rects, scroll, total - scroll - node.layout.width, fade
end

-- how thick a slider's track and the bar of its level are, and the room across that the bar takes beside the knob, in layout units
inside.SLIDER = { track = 4, lane = 7 }

-- where a slider's knob is for a value along its track, from the box's edge at min, and how far it goes
local function sliderAt(node, value)
  local box, radius, span = node.layout, size.checkSize / 2, node.max - node.min
  local travel = math.max(0, (node.vertical and box.height or box.width) - 2 * radius)
  return radius + (span > 0 and clamp((value - node.min) / span, 0, 1) or 0) * travel, travel
end

-- how far a position is along a slider, from its edge at min: its left, or the bottom of one that stands
local function sliderAlong(node, x, y)
  local box = node.layout
  return node.vertical and box.y + box.height - y or x - box.x
end

-- the slider's value at a position
local function sliderValue(node, x, y)
  local radius = size.checkSize / 2
  local _, travel = sliderAt(node, node.min)
  local progress = travel > 0 and clamp((sliderAlong(node, x, y) - radius) / travel, 0, 1) or 0
  return snapNumber(node, node.min + progress * (node.max - node.min))
end

-- how far a slider's knob is from a position on it, along the slider, or 0 for one beside the knob: a press on the knob holds it where it is
function inside.sliderHold(node, x, y)
  local offset = node.value and sliderAt(node, node.value) - sliderAlong(node, x, y) or math.huge
  return math.abs(offset) <= size.checkSize / 2 and offset or 0
end

-- a slider: its track up to the knob, and beside it a bar of its level, if it has one. One without a value is its bar alone
local function paintSlider(node, surface, state, hover)
  local box, radius, thick = node.layout, size.checkSize / 2, inside.SLIDER.track
  local lane = node.level and inside.SLIDER.lane or 0
  local value = state.sliding == node.id and state.slid or node.value
  -- the middle of the track across, which leaves the lane beside the knob to the level
  local middle = (node.vertical and box.x + box.width / 2 or box.y + box.height / 2) - lane / 2
  local _, travel = sliderAt(node, node.min)

  -- a bar along the slider, from its edge at min
  local function bar(across, length, color)
    if node.vertical then
      draw.rounded(surface, across - thick / 2, box.y + box.height - radius - length, thick, length, 2, color)
    else
      draw.rounded(surface, box.x + radius, across - thick / 2, length, thick, 2, color)
    end
  end

  bar(middle, travel, "field")

  if node.level then
    local beside = middle + radius + lane - thick / 2
    local level = sliderAt(node, node.level) - radius
    bar(beside, travel, "field")
    bar(beside, level, node.level >= node.max and "error" or "accent")
  end

  if value then
    local at = sliderAt(node, value)
    local color = (hover or state.sliding == node.id) and "accent" or "text"
    bar(middle, at - radius, node.level and "textDim" or "accent")
    draw.circle(surface, node.vertical and middle or box.x + at, node.vertical and box.y + box.height - at or middle, radius, 0, color)
  end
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
  local font, textSize = fontOf(node), fontSizeOf(node)
  local textY = box.y + (box.height - lineHeight(font, textSize)) / 2

  local pointerX = hover and board.into(node, state.pointerX, state.pointerY) or 0
  draw.rounded(surface, box.x, box.y, box.width, box.height, size.radius, "button")

  for i, rect in ipairs(choiceRects(node)) do
    local chosen = i == node.selected
    local over = hover and pointerX >= rect.x and pointerX < rect.x + rect.width

    -- the choice under the pointer lights, and takes the accent while it is pressed, as a button does
    if chosen or over then
      local pressed = over and state.pressed == node
      draw.rounded(surface, rect.x, box.y, rect.width, box.height, size.radius, pressed and "accent" or chosen and "selected" or "buttonHover")
    end

    if node.labels and node.labels[i] then
      inside.choiceLabel(node, i, rect, surface, state, node.color)
    else
      local shown = ellipsize(font, tostring(node.choices[i]), textSize, rect.width - 2 * size.paddingX)
      local width = measureText(font, shown, textSize)
      draw.text(surface, font, shown, rect.x + (rect.width - width) / 2, textY, textSize, node.color or "text")
    end
  end
end

-- what paintTabs clips: a line under the whole row, and a thicker one in the accent colour under the chosen tab
function inside.tabs()
  local node, surface, state = inside.arguments()
  local box = node.layout
  local font, textSize = fontOf(node), fontSizeOf(node)
  local textY = box.y + (box.height - lineHeight(font, textSize)) / 2
  local hover = state.hover == node
  local pointerX = hover and board.into(node, state.pointerX, state.pointerY) or 0
  local rects, before, after, fade = choiceRects(node)
  draw.fill(surface, box.x, box.y + box.height - 1, box.width, 1, "frame")

  for i, rect in ipairs(rects) do
    local chosen = i == node.selected
    local over = hover and pointerX >= rect.x and pointerX < rect.x + rect.width

    -- the tab under the pointer lights, more while it is pressed, as a list's row does
    if over and not chosen then
      draw.rounded(surface, rect.x, box.y, rect.width, box.height - 1, size.radius, state.pressed == node and "selected" or "hover")
    end

    if chosen then
      draw.fill(surface, rect.x, box.y + box.height - 3, rect.width, 3, "accent")
    end

    local color = chosen and (node.color or "text") or "textDim"

    if node.labels and node.labels[i] then
      inside.choiceLabel(node, i, rect, surface, state, color)
    else
      local shown = ellipsize(font, tostring(node.choices[i]), textSize, rect.width - 2 * size.paddingX)
      draw.text(surface, font, shown, rect.x + size.paddingX, textY, textSize, color)
    end
  end

  -- the row fades into what is behind it at an edge that hides tabs, so it shows that it goes on there
  if before >= 1 then
    inside.fade(surface, box.x, box.y, fade, box.height, vars.behind, false)
  end

  if after >= 1 then
    inside.fade(surface, box.x + box.width - fade, box.y, fade, box.height, vars.behind, true)
  end
end

-- tabs past the element's width are cut at its edge
local function paintTabs(node, surface, state)
  local box = node.layout
  inside.clip(surface, box.x, box.y, box.width, box.height, inside.tabs, node, state)
end

local function paintToggle(node, surface, hover, pressed)
  local box = node.layout
  local font, textSize = fontOf(node), fontSizeOf(node)
  local check = size.checkSize
  local checkY = box.y + (box.height - check) / 2
  local labelX = box.x + check

  if node.look == "switch" then
    draw.rounded(surface, box.x, checkY, 2 * check, check, check / 2, node.on and "accent" or pressed and "selected" or "field")

    -- a mixed one is on up to its knob, which stands in the middle
    if node.mixed then
      draw.rounded(surface, box.x, checkY, 1.5 * check, check, check / 2, "accent")
    end

    draw.roundedOutline(surface, box.x, checkY, 2 * check, check, check / 2, 1, hover and "accent" or "frame")
    draw.circle(surface, box.x + (node.mixed and 0.5 or node.on and 1 or 0) * check + check / 2, checkY + check / 2, check / 2 - 3, 0, "text")
    labelX = box.x + 2 * check
  else
    draw.rounded(surface, box.x, checkY, check, check, size.radius, (node.on or node.mixed) and "accent" or pressed and "selected" or "field")
    draw.roundedOutline(surface, box.x, checkY, check, check, size.radius, 1, hover and "accent" or "frame")

    -- a mixed one has a dash, in the colour of the check mark below
    if node.mixed then
      local thick = math.max(1.5, check / 8)
      draw.fill(surface, box.x + check * 0.24, checkY + (check - thick) / 2, check * 0.52, thick, "field")
    end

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

-- the bar of an element that scrolls, over what it shows: no track, a pill in the bar's width, as editors draw it
local function paintThumb(node, surface, state)
  local box = node.layout
  local start, length = thumb(node)
  local x = box.x + box.width - size.scrollbarWidth
  local width = size.scrollbarWidth - 2
  local over = state.overBar == node.id and not state.overAcross
  local color = state.dragging == node.id and not state.dragAcross and "accent" or over and "buttonHover" or "button"
  draw.rounded(surface, x + 1, start + 1, width, length - 2, width / 2, color)
end

-- the bar along the bottom of an element that scrolls sideways, as the one at its right
local function paintThumbAcross(node, surface, state)
  local box = node.layout
  local start, length = thumb(node, true)
  local height = size.scrollbarWidth - 2
  local over = state.overBar == node.id and state.overAcross
  local color = state.dragging == node.id and state.dragAcross and "accent" or over and "buttonHover" or "button"
  draw.rounded(surface, start + 1, box.y + box.height - size.scrollbarWidth + 1, length - 2, height, height / 2, color)
end

-- the lines of a field in view, with the selection and the cursor of the edited one; the last line that a field shows of more while it is not
-- edited ends with an ellipsis, as a text's with maxLines does
local function paintLines(node, surface, state)
  local box, view = node.layout, fieldView(node, state)
  local font, textSize = fontOf(node), fontSizeOf(node)
  local editing = state.editing == node.id
  local first, last = selection(state)
  local top = math.max(math.floor((box.y - view.y) / view.height) + 1, 1)
  local final = math.min(editing and math.ceil((box.y + box.height - view.y) / view.height) or shownLines(node, view), #view.lines)

  for index = top, final do
    local line, y = view.lines[index], view.y + (index - 1) * view.height

    -- a new line that is chosen shows as a blank does
    if editing and first and first <= line.last + 1 and last > line.first then
      local left = widthOf(node, view.text, line.first, first - 1)
      local right = widthOf(node, view.text, line.first, math.min(last - 1, line.last))
      right += (not line.broken and last > line.last + 1) and measureText(font, " ", textSize) or 0
      draw.fill(surface, view.x + left, y, right - left, view.height, "selected")
    end

    local text = inside.shown(node, view.text:sub(line.first, line.last))

    if not editing and index == final and final < #view.lines then
      text = ellipsize(font, (text:gsub("%s+$", "")), textSize, box.width - 2 * size.paddingX, true)
    end

    draw.text(surface, font, text, view.x, y, textSize, node.color or "text")
  end

  if editing then
    local cursor = cursorRect(node, state)
    draw.fill(surface, cursor.x, cursor.y, cursor.width, cursor.height, "accent")
  end
end

-- what paintTyped clips: the edited one's text, selection and cursor, a key element's request for a key, or the text or placeholder
function inside.typed()
  local node, surface, state = inside.arguments()
  local box = node.layout
  local font, textSize = fontOf(node), fontSizeOf(node)
  -- the placeholder of a field that wraps stands where its first line does
  local textY = node.wrap and box.y + size.paddingY or box.y + (box.height - lineHeight(font, textSize)) / 2
  local editing = state.editing == node.id
  local room = box.width - 2 * size.paddingX

  if node.type == "field" and (editing or node.wrap and node.text ~= "") then
    paintLines(node, surface, state)
  elseif editing then
    -- the key that the element asks about, or its request for one
    local asked = state.asked and state.asked.key
    local text = ellipsize(font, asked and ecs.key.label(asked) .. " ?" or "Press a key", textSize, room)
    draw.text(surface, font, text, box.x + size.paddingX, textY, textSize, asked and "text" or "textDim")
  else
    local shown, unit = node.text, node.unit

    -- a dragged number shows the number the drag gives, before the panel has taken it
    if node.isNumber then
      local drag = state.numberDrag
      shown, unit = inside.shownNumber(node, drag and drag.id == node.id and drag.shown or node.value)
    end

    -- an empty field shows its placeholder, dimmed, until it is typed in
    if shown == "" and node.placeholder then
      draw.text(surface, font, ellipsize(font, ecs.key.text(tostring(node.placeholder)), textSize, room), box.x + size.paddingX, textY, textSize, "textDim")
    else
      -- a number's unit, dimmed, at the field's right end, and the number before it
      local unitWidth = unit and inside.unitWidth(node) or 0

      if unit then
        draw.text(surface, font, unit, box.x + box.width - size.paddingX - unitWidth + size.paddingX / 2, textY, textSize, "textDim")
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

  if scrollable(node) then
    paintThumb(node, surface, state)
  end

  -- a number field marks a typed text that is not a number, but for none in one that has no number or needs none
  local empty = node.isNumber and (node.value == nil or node.optional) and editing and not state.typed:find("%S")
  local valid = node.valid ~= false and not (editing and node.isNumber and not empty and readNumber(state.typed) == nil)
  draw.roundedOutline(surface, box.x, box.y, box.width, box.height, size.radius, 1, not valid and "error" or editing and "accent" or "frame")
end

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
-- of its lines' values, with its label small at its right end; what goes above the top of its scale is cut there. The bar that onHover got last
-- stands on a strip as high as the graph, so the eye finds it among thin and low ones
local function paintGraph(node, surface, state)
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

  -- every edge lies on a whole pixel, so no seam shows between two parts or two bars, and a part above 0 is at least a pixel high and wide
  local pixel, over = 1 / (surface.scale or 1), state.graphBar

  local function across(i)
    local left = inside.onPixels(surface, box.x + (i - 1) * box.width / #values, 0)
    return left, math.max(inside.onPixels(surface, box.x + i * box.width / #values, 0) - left, pixel)
  end

  local function up(value)
    return (select(2, inside.onPixels(surface, 0, box.y + box.height - math.min(value / top, 1) * box.height)))
  end

  if over and over.id == node.id and over.bar <= #values then
    local x, width = across(over.bar)
    draw.fill(surface, x, box.y, width, box.height, "buttonHover")
  end

  for i, value in ipairs(values) do
    local x, width = across(i)
    local total, edge = 0, up(0)

    local parts = type(value) == "table" and value or nil

    for j = 1, parts and #parts or 1 do
      local part = parts and parts[j] or value

      if part > 0 and edge - pixel >= box.y then
        total += part
        local y = math.min(up(total), edge - pixel)
        draw.fill(surface, x, y, width, edge - y, node.colors[(j - 1) % #node.colors + 1])
        edge = y
      end
    end
  end

  for _, line in ipairs(node.lines) do
    if line.value >= 0 and line.value <= top then
      -- a line at 0 stands on the graph's bottom, inside it
      local y = math.min(up(line.value), box.y + box.height - 1)
      draw.fill(surface, box.x, y, box.width, 1, line.color or "textDim")

      if line.label then
        -- above the line, or below it where the graph's top leaves no room
        local font, textSize = draw.font("ui"), fontSizeOf(shared.styles.note)
        local label = ellipsize(font, tostring(line.label), textSize, math.max(0, box.width - 8))
        local height = lineHeight(font, textSize)
        draw.text(surface, font, label, box.x + box.width - measureText(font, label, textSize) - 4, y - height >= box.y and y - height or y + 1, textSize,
          line.color or "textDim")
      end
    end
  end
end

-- icons: grids of characters registered by name, ui's own and other plugins' alike (DESIGN 5). Each is drawn as an image of one colour, a
-- whole number of pixels a cell, on whole pixels, so its edges stay sharp, and kept for the next draw. The registry is a field of
-- inside, and draw.icon a function of ui's draw
do
  -- each icon by its name: side, the cells across and down, and cells, 1 for a covered cell and 0 for an empty one, row after row
  inside.icons = {}

  -- the images made, by the icon's name, its side in pixels and its colour, and those of a row's fades; they are dropped together when there
  -- are too many, or when an icon is registered again, and made again as they are drawn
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

  -- a place on whole pixels of a surface, so a picture drawn at its own size stays sharp; a board's view that is zoomed moves it as it is
  function inside.onPixels(surface, x, y)
    if board.view and board.view.zoom ~= 1 then
      return x, y
    end

    local unit = surface.scale or 1
    return math.floor(x * unit + 0.5) / unit, math.floor(y * unit + 0.5) / unit
  end

  -- a colour as "#RRGGBB" or "#RRGGBBAA": a theme colour's name is looked up, as draw looks it up, and a disabled element's is faded
  local function hexOf(color)
    local hex = draw.disabled.color(color)

    if type(hex) == "string" and hex:sub(1, 1) ~= "#" then
      hex = ecs.setting.get("ecs.color" .. hex:sub(1, 1):upper() .. hex:sub(2))
    end

    return type(hex) == "string" and hex:match("^#%x%x%x%x%x%x") and hex or "#FFFFFF"
  end

  -- the image kept under a key, which make gives when none is kept; nil if it could not be made
  local function keptImage(key, make, ...)
    if made[key] == nil then
      if madeCount >= MADE then
        clearTable(made)
        madeCount = 0
      end

      made[key], madeCount = make(...) or false, madeCount + 1
    end

    return made[key] or nil
  end

  -- a line of pixels that fades into a colour, towards its right end or its left one
  local function fadeImage(pixels, hex, right)
    local red, green, blue = tonumber(hex:sub(2, 3), 16), tonumber(hex:sub(4, 5), 16), tonumber(hex:sub(6, 7), 16)
    local bytes = ffi.new("uint8_t[?]", pixels * 4)

    for i = 0, pixels - 1 do
      local part = (i + 0.5) / pixels
      bytes[i * 4], bytes[i * 4 + 1], bytes[i * 4 + 2] = blue, green, red
      bytes[i * 4 + 3] = 255 * (right and part or 1 - part)
    end

    return drawn.newImage(pixels, 1, ffi.string(bytes, pixels * 4))
  end

  -- fades what is drawn in a rectangle into a colour, towards its right edge or its left one
  function inside.fade(surface, x, y, width, height, color, right)
    local pixels = math.floor(width * (surface.scale or 1) * (board.view and board.view.zoom or 1) + 0.5)

    if pixels >= 1 then
      local hex = hexOf(color):sub(1, 7)
      local picture = keptImage((right and "fade>" or "fade<") .. pixels .. hex, fadeImage, pixels, hex, right)

      if picture then
        draw.image(surface, picture, x, y, width, height)
      end
    end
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
    x, y = inside.onPixels(surface, x + (s - shown) / 2, y + (s - shown) / 2)

    local hex = hexOf(color)
    local alpha = #hex >= 9 and tonumber(hex:sub(8, 9), 16) or 255
    local picture

    if icon.svg then
      picture = keptImage(name .. "@" .. pixels .. hex, svgImage, icon, pixels, hex:sub(1, 7), alpha)
    else
      picture = keptImage(name .. "@" .. pixels .. hex, iconImage, icon, pixels, tonumber(hex:sub(2, 3), 16), tonumber(hex:sub(4, 5), 16),
        tonumber(hex:sub(6, 7), 16), alpha)
    end

    if picture then
      draw.image(surface, picture, x, y, shown, shown)
    end
  end

  -- ui.drawIcon: an icon in a panel that draws itself, on its surface at once, as no show records it; false for a name that is not registered
  function inside.drawIcon(surface, name, x, y, s, color)
    if not inside.icons[name] then
      return false
    end

    draw.icon(surface, name, x, y, s, color)
    return true
  end
end

-- ui's own icons, from the file beside this one, registered as another plugin's are
for name, rows in pairs(dofile(ecs.plugin.folder .. "icons.lua")) do
  inside.registerIcon(name, rows)
end

-- a small triangle: down when open, right when closed, up with up and left with left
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
  local outer = vars.recordScroll
  vars.recordScroll = vars.recording and { id = node.id, outer = outer }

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

  vars.recordScroll = outer
end

-- the children of a scroll element draw inside it only, and its scroll bar over them
local function paintScroll(node, surface, state)
  local box = node.layout
  inside.clip(surface, box.x, box.y, box.viewWidth or box.width, viewHeightOf(node), inside.scroll, node, state)

  if scrollable(node) then
    paintThumb(node, surface, state)
  end

  if scrollableAcross(node) then
    paintThumbAcross(node, surface, state)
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
  local line = lineHeight(fontOf(node), fontSizeOf(node))
  local x = box.x + math.max(size.paddingX, (box.width - box.spanLines[1].width) / 2)
  inside.runs(node, surface, x, box.y + (box.height - line) / 2)
end

-- the runs of a text of spans, or of a button's label, from x, y: words, and icons and images a line high
function inside.runs(node, surface, x, y)
  local textSize = fontSizeOf(node)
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
        local picture = span.image

        if type(picture) == "string" then
          picture = loadImageCached(picture, vars.surfaceScale)
        end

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
  local font, textSize = fontOf(node), fontSizeOf(node)
  local line = lineHeight(font, textSize)
  local textY = box.y + (box.height - line) / 2
  local hover = state.hover == node
  local pressed = state.pressed == node
  local clickable = pressed and (node.hoverBackground ~= nil or node.onClick ~= nil or node.itemIndex ~= nil)
  local background = clickable and ((node.chosen or node.background == "selected") and "accent" or "selected")
    or (hover and node.hoverBackground)
    or node.background

  local corner = cornerOf(node, state)
  -- the colour behind what the element holds, which a row of tabs fades into
  local behind = vars.behind

  if background then
    draw.rounded(surface, box.x, box.y, box.width, box.height, corner, background)
    vars.behind = background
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
      shown, color = ecs.key.text(tostring(node.placeholder)), "textDim"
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
    paintToggle(node, surface, hover, state.pressed == node)
  elseif node.type == "curve" then
    inside.paintCurve(node, surface, state, hover)
  elseif node.type == "gradient" then
    inside.paintGradient(node, surface, state, hover)
  elseif node.type == "slider" then
    paintSlider(node, surface, state, hover)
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

    local x, y = inside.onPixels(surface, box.x + (box.width - width) / 2, box.y + (box.height - height) / 2)
    draw.image(surface, box.picture, x, y, width, height)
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
    paintGraph(node, surface, state)
  elseif node.type == "separator" and box.vertical then
    draw.fill(surface, box.x + box.width / 2 - 0.5, box.y, 1, box.height, node.color or "frame")
  elseif node.type == "separator" then
    draw.fill(surface, box.x, box.y + box.height / 2 - 0.5, box.width, 1, node.color or "frame")
  elseif node.type == "scroll" then
    paintScroll(node, surface, state)
  elseif node.type == "board" then
    board.paint(node, surface, state)
  elseif inside.rooms.TYPES[node.type] then
    inside.rooms.paint(node, surface, state)
  elseif node.type == "pin" then
    board.paintPin(node, surface, state, hover)
  end

  if node.type ~= "scroll" and node.type ~= "board" then
    for _, child in ipairs(node.children or {}) do
      paint(child, surface, state)
    end
  end

  vars.behind = behind

  -- where dragged data would land: a line along the top or the bottom of the item it lands before or after, or its left or right side in a list with
  -- columns, or a box around what it goes into
  local mark = state.dropMark

  if mark and mark.id == node.id then
    if node.list and node.list.tiled and mark.where ~= "into" then
      draw.fill(surface, mark.where == "before" and box.x or box.x + box.width - 2, box.y, 2, box.height, "accent")
    elseif mark.where == "before" then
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

-- whether a point in a scroll element that scrolls sideways is on one of its bars, or the room beside it, where its content does not show
local function onBars(node, x, y)
  local box = node.layout

  if not box.viewWidth then
    return false
  elseif box.board then
    x, y = board.point(box.board, x, y)
  end

  return x >= box.x + box.viewWidth or y >= box.y + box.viewHeight
end

-- the innermost element at a point that passes a test; scrolled content counts only where it shows
local function find(node, x, y, test)
  if not contains(node, x, y) then
    return nil
  end

  for i = onBars(node, x, y) and 0 or #(node.children or {}), 1, -1 do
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

shared.contains, shared.thumb, shared.selection, shared.choiceRects = contains, thumb, selection, choiceRects
shared.sliderValue, shared.paint = sliderValue, paint
shared.linkSpans, shared.readColor, shared.firstWhere, shared.find, shared.interactive = linkSpans, readColor, firstWhere, find, interactive
shared.linkAt, shared.scrollable, shared.isListItem, shared.isList, shared.findById = linkAt, scrollable, isListItem, isList, findById
shared.findAround, shared.scrollableAcross, shared.scrollSpan, shared.scrollTo = findAround, scrollableAcross, scrollSpan, scrollTo
