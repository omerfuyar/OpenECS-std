-- ui's layout: measuring elements and arranging them (DESIGN 5).

local shared = require("parts.shared")

local clearTable, draw, size, GRAPH_HEIGHT = shared.clearTable, shared.draw, shared.size, shared.GRAPH_HEIGHT
local TAKES_TYPING, fontSize, fontOf, measureText = shared.TAKES_TYPING, shared.fontSize, shared.fontOf, shared.measureText
local board, inside, lineHeight, clamp, ellipsize = shared.board, shared.inside, shared.lineHeight, shared.clamp, shared.ellipsize
local wrapKept, layoutSpans, loadImageCached, spare = shared.wrapKept, shared.layoutSpans, shared.loadImageCached, shared.spare

-- Layout keeps its results in each node's layout table: its natural size, its rectangle in the surface, and what was measured to draw it.
-- The node's own fields stay the props it was described with.

local CONTAINERS = { column = true, row = true, scroll = true, block = true, frame = true }

-- elements that take the whole width of a column when nothing says otherwise
local WIDE = { field = true, key = true, dropdown = true, selector = true, slider = true, separator = true, graph = true, curve = true, gradient = true }

-- the scroll elements that are measured again beside their scroll bar, while they are (arrange)
local besideBar = setmetatable({}, { __mode = "k" })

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

  -- a column's children may take its width less its padding, and a scroll element's less its scroll bar too when its content does not fit,
  -- which arrange finds; a row's take what they need
  local inner = nil

  if not horizontal(node) and width then
    inner = width - 2 * paddingOf(node) - (besideBar[node] and size.scrollbarWidth + 4 or 0)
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

    -- a colour's code: "#" and its digits at the widest hex digit, with the field's padding and the cursor (elements.color)
    if node.codeDigits then
      local widest = 0

      for digit in ("0123456789ABCDEF"):gmatch(".") do
        widest = math.max(widest, measureText(font, digit, textSize))
      end

      width = measureText(font, "#", textSize) + node.codeDigits * widest + 2 * size.paddingX + 2
    end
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

    -- a scroll element shows a part of its content, so it needs little room; one with maxHeight needs its content's up to that, and one
    -- inside another shows its content whole
    if node.type == "scroll" then
      layout.contentHeight = height
      height = math.min(height, node.maxHeight or node.nested and math.huge or 0)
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

  -- the content of a scroll element is as tall as it needs, and moves up by the offset; content that does not fit is measured again beside
  -- the scroll bar, which takes its room only then, so content that fits keeps the whole width
  if node.type == "scroll" then
    if layout.contentHeight > height and not layout.besideBar then
      besideBar[node], layout.measured = true, false
      measure(node, state, layout.room or width)
      besideBar[node] = nil
      layout.besideBar = true
      layout.x, layout.y, layout.width, layout.height = x, y, width, height
    end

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

    -- a scroll's growing children share the room that its view has beyond its content, as a column's do, so a bar in a scroll fills it;
    -- a list's items keep their heights
    if grows > 0 and grow > 0 and not (node.type == "scroll" and (node.items or room < 0)) then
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

shared.CONTAINERS, shared.paddingOf, shared.choiceWidths, shared.measure = CONTAINERS, paddingOf, choiceWidths, measure
shared.listKept, shared.itemHeight, shared.itemSpan, shared.arrange = listKept, itemHeight, itemSpan, arrange
