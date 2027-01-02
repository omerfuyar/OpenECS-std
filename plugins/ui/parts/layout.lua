-- ui's layout: measuring elements and arranging them (DESIGN 5).

local shared = require("parts.shared")

local clearTable, draw, size, GRAPH_HEIGHT = shared.clearTable, shared.draw, shared.size, shared.GRAPH_HEIGHT
local TAKES_TYPING, fontSizeOf, fontOf, measureText = shared.TAKES_TYPING, shared.fontSizeOf, shared.fontOf, shared.measureText
local board, inside, lineHeight, clamp, ellipsize = shared.board, shared.inside, shared.lineHeight, shared.clamp, shared.ellipsize
local wrapKept, layoutSpans, loadImageCached, spare = shared.wrapKept, shared.layoutSpans, shared.loadImageCached, shared.spare
local widestOf = shared.widestOf

-- Layout keeps its results in each node's layout table: its natural size, its rectangle in the surface, and what was measured to draw it.
-- The node's own fields stay the props it was described with.

local CONTAINERS = { column = true, row = true, scroll = true, block = true, frame = true }

-- the controls that show nothing once a row squeezes them, so a row with one goes on to a second line instead (measureNarrow)
local CONTROLS = { field = true, key = true, dropdown = true, slider = true, selector = true, color = true }

-- a colour's digits, whose widest gives the width of its code
local HEX_DIGITS = { "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F" }

-- elements that take the whole width of a column when nothing says otherwise
local WIDE = { field = true, key = true, dropdown = true, selector = true, slider = true, separator = true, graph = true, curve = true, gradient = true, timeline = true, canvas = true }

-- the scroll elements that are measured again beside their scroll bar, while they are (arrange)
local besideBar = setmetatable({}, { __mode = "k" })

-- the axis of a container: true for a row
local function horizontal(node)
  return node.type == "row"
end

local function paddingOf(node)
  return node.padding or 0
end

-- the room that a scroll bar takes from what scrolls beside it, or above it
local function barRoom()
  return size.scrollbarWidth + 4
end

-- the height that what scrolls in an element shows in: the element's, less the bar below what scrolls sideways
local function viewHeightOf(node)
  return node.layout.viewHeight or node.layout.height
end

-- an element's part of the room that its parent has left; 0 for one that does not grow
local function growOf(node)
  return node.grow == true and 1 or node.grow or 0
end

-- whether an element can be narrower than it needs, as it is then taller: a text or a field that wraps, and a column, unless they have a width
local function bends(node)
  return not node.width and (((node.type == "text" or node.type == "field") and node.wrap) or (CONTAINERS[node.type] and not horizontal(node))) or false
end

-- whether an element takes the whole cross size of its parent when nothing says otherwise:
-- containers always, separators always, and wide elements across a column
local function stretches(node, row)
  if node.stretch ~= nil then
    return node.stretch
  end

  -- a slider that stands is as tall as its row, and as wide as it needs in a column
  if node.type == "slider" and node.vertical then
    return row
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

local measure, measureRowWidths, measureNarrow

-- what ui keeps of a list between shows: the height of each of its rows when it was last shown, by its number, with their sum and count, the
-- height and gap of the list's view, and how many items are in a row: 1, or the columns of a list that has some
local function listKept(state, id)
  local kept = state.lists[id]

  if not kept then
    kept = { heights = {}, known = 0, total = 0, view = 0, gap = 0, columns = 1 }
    state.lists[id] = kept
  end

  return kept
end

-- forgets the heights of a list's rows, but for their average, once other items are in them
local function forgetHeights(kept)
  kept.average = kept.known > 0 and kept.total / kept.known or kept.average
  kept.heights, kept.known, kept.total = {}, 0, 0
end

-- a row's height as it was last shown, or else the average of those shown, or else a line of text with room around it
local function rowHeight(kept, row)
  return kept.heights[row] or (kept.known > 0 and kept.total / kept.known) or kept.average or (lineHeight(fontOf({}), fontSizeOf({})) + 2 * size.paddingY)
end

local function keepRowHeight(kept, row, height)
  local old = kept.heights[row]
  kept.known, kept.total = kept.known + (old and 0 or 1), kept.total - (old or 0) + height
  kept.heights[row] = height
end

-- the row that an item stands in, with a number of items in each
local function rowOf(index, columns)
  return math.floor((index - 1) / columns) + 1
end

-- the top of an item's row in its list's content, and its height, from the heights the list keeps
local function itemSpan(kept, index, padding)
  local top, row = padding, rowOf(index, kept.columns)

  for i = 1, row - 1 do
    top = top + rowHeight(kept, i) + kept.gap
  end

  return top, rowHeight(kept, row)
end

-- the place of a row's lines, below each other, and the row's size: as wide as its widest line
local function stackLines(node, lines)
  local widest, height = 0, 0

  for i, line in ipairs(lines) do
    line.y = height + (i > 1 and node.gap or 0)
    widest, height = math.max(widest, line.width), line.y + line.height
  end

  node.layout.lines = lines
  return widest, height
end

-- the lines of a row with wrap = true: each line takes the children that fit its width after the ones before, and a child wider than the width
-- has a line of its own; each line is { first, last, width, height, y }
local function measureWrapped(node, state, rowRoom)
  local gap = node.gap or 0
  local lines, line = {}, nil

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

  return stackLines(node, lines)
end

-- the width that an element's children, or its wrapped text, take: its own; but an element of width 0 that grows starts from no width, and its
-- share of a row is the room it is measured in again (measureRowWidths)
local function innerWidthOf(node, room)
  return (node.width == 0 and growOf(node) > 0 and room) or node.width or room
end

-- whether a row holds a control, or a row in it does, such as a path's
local function holdsControl(node)
  for _, child in ipairs(node.children) do
    if CONTROLS[child.type] or horizontal(child) and holdsControl(child) then
      return true
    end
  end

  return false
end

-- whether a row goes on to further lines when its children have too little room beside each other: with wrap, or when it holds a control,
-- unless its height is fixed
local function breaks(node)
  return node.wrap or not node.height and holdsControl(node)
end

-- the least width that a row gives a child when it has too little for all of them, the child measured before: a control's is as wide as four
-- digits, a selector's and a button's choices are not cut, and what a text loses shows as its ellipsis, so it has none. A row's is that of
-- its children beside each other, or, with broken, below each other where it may go on to further lines
local function leastOf(node, broken)
  -- a control of width 0 that grows starts from no width, and needs its room as another does
  local own = node.width == 0 and CONTROLS[node.type] and growOf(node) > 0 and math.huge or node.layout.naturalWidth

  if growOf(node) == 0 and not bends(node) and not (broken and horizontal(node)) then
    return own
  elseif horizontal(node) then
    local below, least = node.wrap or broken and breaks(node), 0

    for i, child in ipairs(node.children) do
      local each = node.wrap and child.layout.naturalWidth or leastOf(child, broken)
      least = below and math.max(least, each) or least + each + (i > 1 and node.gap or 0)
    end

    return math.min(own, least + 2 * paddingOf(node))
  elseif node.type == "color" then
    return math.min(own, lineHeight(fontOf(node), fontSizeOf(node)))
  elseif node.type == "dropdown" then
    -- its arrow and the padding beside it are not the text's
    return math.min(own, inside.digitsWidth(node) + size.paddingX + lineHeight(fontOf(node), fontSizeOf(node)) / 2)
  elseif node.type == "selector" or node.type == "button" or node.type == "toggle" then
    return own
  end

  return (CONTROLS[node.type] or bends(node)) and math.min(own, inside.digitsWidth(node)) or 0
end

-- the least widths of a row's children, together
local function leastsOf(node)
  local sum = 0

  for _, child in ipairs(node.children) do
    sum += leastOf(child)
  end

  return sum
end

-- how many columns a list has in a width, and the width of each: as many as it says, which share the width, or as many as fit of its columnWidth.
-- Without a width, in a row that asks how wide the list is, a columnWidth gives one column, which grows with the list
local function columnsIn(node, width)
  local gap = node.gap or 0

  if node.columnWidth then
    return width and math.max(1, math.floor((width + gap) / (node.columnWidth + gap))) or 1, math.min(node.columnWidth, width or math.huge)
  end

  return node.columns, width and math.max(0, (width - gap * (node.columns - 1)) / node.columns)
end

-- measures the items of a list with columns, which stand beside each other in rows, each row as tall as its tallest item, and gives the height and
-- the width of them all; what is no item, such as a note, stands above them. The layout keeps the rows for arrange, with the top of each built
-- one; the others are as tall as they were last shown, as in every long list
local function measureTiles(node, state, width)
  local columns, each = columnsIn(node, width)
  local kept, gap = listKept(state, node.id), node.gap or 0
  local tiles = { columns = columns, each = each, width = width, above = 0, heights = {}, tops = {} }
  local widest = each or 0

  for _, child in ipairs(node.children) do
    local childWidth, childHeight = measure(child, state, child.itemIndex and each or width)

    if child.itemIndex then
      local row = rowOf(child.itemIndex, columns)
      tiles.heights[row] = math.max(tiles.heights[row] or 0, childHeight)
      widest = each or math.max(widest, childWidth)
    else
      tiles.above += childHeight + gap
    end
  end

  local rows, sum = 0, 0

  for _, height in pairs(tiles.heights) do
    rows, sum = rows + 1, sum + height
  end

  local top, same = tiles.above, kept.columns == columns

  for row = 1, rowOf(node.count, columns) do
    tiles.tops[row] = tiles.heights[row] and top
    top += (tiles.heights[row] or same and kept.heights[row] or rows > 0 and sum / rows or rowHeight(kept, row)) + gap
  end

  node.layout.tiles = tiles
  return math.max(0, top - gap), columns * widest + (columns - 1) * gap
end

-- keeps the heights of a list's rows as they show. With another number of columns than at its last show, the list stays about where it was, and a
-- long one, whose items were chosen for the columns of then, shows again
local function keepTiles(node, state)
  local kept, tiles = listKept(state, node.id), node.layout.tiles
  kept.gap = node.gap or 0

  if kept.columns ~= tiles.columns then
    state.scroll[node.id] = (state.scroll[node.id] or 0) * kept.columns / tiles.columns
    forgetHeights(kept)
    kept.columns, tiles.changed = tiles.columns, true
  end

  for row, height in pairs(tiles.heights) do
    keepRowHeight(kept, row, height)
  end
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
  -- which arrange finds; a row's take what they need, and those of a scroll element that scrolls sideways too
  local inner = nil

  if not horizontal(node) and width and not node.horizontal then
    inner = width - 2 * paddingOf(node) - (besideBar[node] and barRoom() or 0)
  end

  -- whether a control of a row starts from no width, so the row may be too narrow for its controls though the widths have room
  local shares = false

  for _, child in ipairs(node.children) do
    local childWidth, childHeight = measure(child, state, inner)

    if horizontal(node) then
      along, across = along + childWidth, math.max(across, childHeight)
      shares = shares or child.width == 0 and CONTROLS[child.type] ~= nil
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

  if rowRoom and (along > rowRoom or shares and leastsOf(node) > rowRoom) and breaks(node) then
    return measureNarrow(node, state, rowRoom + gaps)
  elseif rowRoom then
    along, across = measureRowWidths(node, state, rowRoom, along)
  end

  return along + gaps, across
end

-- how tall the first line of a row is that goes on to further lines, the tallest among a row's children from first to last; nil if none does.
-- The row passes it on as its own, so what stands beside it is aligned with that line
local function firstLineOf(node, first, last)
  local tallest = nil

  for i = first, last do
    local its = node.children[i].layout.firstLine
    tallest = its and math.max(tallest or 0, its) or tallest
  end

  return tallest
end

-- takes a width from the children of a line, each by its part, which partOf gives, and none below its least; gives what they could not give
local function takeWidth(node, line, partOf, lack)
  local widths, leasts, children = line.widths, line.leasts, node.children
  local parts = 1

  -- a child at its least gives no more, and what it could not give is asked of the others again
  while lack > 0.001 and parts > 0 do
    parts = 0

    for i = line.first, line.last do
      parts += (widths[i] - leasts[i] > 0.001 and partOf(children[i]) or 0)
    end

    local share = parts > 0 and lack / parts or 0

    for i = line.first, line.last do
      local taken = math.min(widths[i] - leasts[i], share * partOf(children[i]))
      widths[i], lack = widths[i] - taken, lack - taken
    end
  end

  return lack
end

-- the part of what a line lacks that a child which bends gives: the same for each
local function bendOf(node)
  return bends(node) and 1 or 0
end

-- the lines of a row whose children have too little room, each { first, last, leasts, less }: a child goes on to the next line when the least
-- widths of the line's (leastOf) have no room beside each other, so a row in it goes there whole, and breaks only when it is wider than a
-- line. The children at the row's end, slot = "end", such as a property's reset button, stand beside the first line, in one of their own,
-- unless they leave too little for the others; less is the room they take of each line
local function breakLines(node, rowRoom)
  local children, gap = node.children, node.gap or 0
  local last, less, widest = #children, 0, 0

  while last > 1 and children[last].slot == "end" do
    less += children[last].layout.naturalWidth + gap
    last -= 1
  end

  for i = 1, last do
    widest = math.max(widest, leastOf(children[i], true))
  end

  if rowRoom - less < widest then
    last, less = #children, 0
  end

  local lines, line, room, leasts = {}, nil, rowRoom - less, {}

  for i = 1, last do
    leasts[i] = math.min(leastOf(children[i]), math.max(room, 1))

    if line and line.width + gap + leasts[i] > room then
      line = nil
    end

    if not line then
      line = { first = i, width = -gap, leasts = leasts, less = less }
      lines[#lines + 1] = line
    end

    line.last, line.width = i, line.width + gap + leasts[i]
  end

  return lines, last, less
end

-- gives the children of a narrow row's line their widths, in a room, and measures again those that a width makes taller: what bends, and a
-- row, which may go on to further lines too
local function fitLine(node, state, line, room)
  local children, gap = node.children, node.gap or 0
  local widths, used, grows = {}, -gap, 0
  line.widths, line.height = widths, 0

  for i = line.first, line.last do
    widths[i] = math.max(children[i].layout.naturalWidth, line.leasts[i])
    used, grows = used + gap + widths[i], grows + growOf(children[i])
  end

  if used > room then
    -- what bends gives way first, as in every row, and then the growing children
    used = room + takeWidth(node, line, growOf, takeWidth(node, line, bendOf, used - room))
  elseif grows > 0 then
    for i = line.first, line.last do
      widths[i] += (room - used) * growOf(children[i]) / grows
    end

    used = room
  end

  line.width = used

  for i = line.first, line.last do
    local child = children[i]

    if widths[i] ~= child.layout.naturalWidth and (bends(child) or horizontal(child) or child.width == 0) then
      measure(child, state, widths[i])
    end

    line.height = math.max(line.height, child.layout.naturalHeight)
  end
end

-- a row whose children need more than its room, and whose controls would show nothing if they only gave way (DESIGN 5): each gives what the
-- others lack, down to its least, and what has no room then goes on to the next line. The lines keep their children's widths for arrange
function measureNarrow(node, state, rowRoom)
  local children, layout = node.children, node.layout
  local lines, last, less = breakLines(node, rowRoom)

  for _, line in ipairs(lines) do
    fitLine(node, state, line, rowRoom - less)
  end

  local along, across = stackLines(node, lines)
  local first = firstLineOf(node, lines[1].first, lines[1].last) or (#lines > 1 and lines[1].height) or nil
  layout.firstLine = first and first + 2 * paddingOf(node)

  -- what stands at the row's end is as tall as the first line, or taller
  if less > 0 then
    local ending = { first = last + 1, last = #children, width = less - (node.gap or 0), height = first or lines[1].height, y = 0, atEnd = true }

    for i = ending.first, ending.last do
      ending.height = math.max(ending.height, children[i].layout.naturalHeight)
    end

    lines[#lines + 1] = ending
    along, across = along + less, math.max(across, ending.height)
  end

  return along, across
end

-- the children of a row whose width is known get the widths that arrange gives them, and their wrapped text breaks at those widths:
-- the children that can be narrower, wrapped text and columns, share what the others leave when the row's children need more than its width,
-- each taking no more than it needs; then the growing ones among them get their part of what is left, as arrange shares it
function measureRowWidths(node, state, rowRoom, along)
  local fixed, open, widths = 0, {}, {}

  for _, child in ipairs(node.children) do
    if child.width == 0 and growOf(child) > 0 then
      -- it starts from no width, and is measured again at its share
      widths[child] = 0
    elseif bends(child) then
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
    grows += growOf(child)
  end

  local across = 0
  along = 0

  for _, child in ipairs(node.children) do
    local width = widths[child]
    local grow = growOf(child)

    if width and grows > 0 and grow > 0 and rowRoom > used then
      width += (rowRoom - used) * grow / grows
    end

    if width and width ~= child.layout.naturalWidth then
      measure(child, state, width)
    end

    along, across = along + child.layout.naturalWidth, math.max(across, child.layout.naturalHeight)
  end

  node.layout.firstLine = firstLineOf(node, 1, #node.children)

  if node.layout.firstLine then
    node.layout.firstLine += 2 * paddingOf(node)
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

  local textSize = fontSizeOf(node)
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
    local across = size.checkSize + (node.level and inside.SLIDER.lane or 0)
    width, height = size.fieldWidth, math.max(across, line)

    if node.vertical then
      width, height = across, size.fieldWidth
    end
  elseif node.type == "curve" then
    width, height = size.fieldWidth, inside.CURVE.height
  elseif node.type == "gradient" then
    width, height = size.fieldWidth, inside.GRADIENT.bar + inside.GRADIENT.marker + 2
  elseif node.type == "field" and node.wrap then
    -- its text breaks at the width that its row or its column gives it, or at a field's own, and it is as tall as its lines; what stands
    -- beside it is centred on the first
    width = innerWidthOf(node, room) or size.fieldWidth
    width = node.stretch == false and growOf(node) == 0 and not node.width and math.min(width, size.fieldWidth) or width
    local count = #inside.fieldLines(node, state, width)
    height = math.min(count, node.maxLines or count) * line + 2 * size.paddingY
    layout.firstLine = (node.height or height) > boxed and boxed or nil
    -- the edited field scrolls the lines that it has no room for; another passes the wheel on, and shows its first lines
    layout.contentHeight = state.editing == node.id and count * line + 2 * size.paddingY or nil
  elseif TAKES_TYPING[node.type] then
    width, height = node.isNumber and math.max(size.numberWidth, inside.digitsWidth(node) + inside.unitWidth(node)) or size.fieldWidth, boxed

    -- a colour's code: "#" and its digits at the widest hex digit, with the field's padding and the cursor (elements.color)
    if node.codeDigits then
      width = measureText(font, "#", textSize) + node.codeDigits * widestOf(font, HEX_DIGITS, textSize) + 2 * size.paddingX + 2
    end
  elseif node.type == "image" then
    -- an image of draw, or the image of a file's path
    layout.picture = node.picture or loadImageCached(node.path, state.scale)
    width, height = 0, 0

    if layout.picture then
      width, height = draw.imageSize(layout.picture)
      width, height = width / state.scale, height / state.scale

      -- with a width or a height alone, the other is as the image's shape gives
      if node.width and not node.height then
        height = node.width * height / width
      elseif node.height and not node.width then
        width = node.height * width / height
      end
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
  elseif node.type == "timeline" or node.type == "canvas" then
    width, height = 0, GRAPH_HEIGHT
  elseif node.type == "board" then
    -- each block is as large as it needs, at any place; the board shows a part of them, so it needs little room
    for _, block in ipairs(node.children) do
      measure(block, state, nil)
    end

    width, height = 0, 0
  else
    -- the spaces of a long list's items that are not built are as tall as those items were when they were last shown
    local kept = node.items and not node.tiled and listKept(state, node.id)

    if node.items and node.last and (node.first > 1 or node.last < node.count) then
      state.longLists = state.longLists or {}
      state.longLists[#state.longLists + 1] = node
    end

    if kept then
      kept.gap = node.gap or 0

      if node.spaceBefore then
        node.spaceBefore.height = itemSpan(kept, node.first, 0) - kept.gap
      end

      if node.spaceAfter then
        local top, height = itemSpan(kept, node.count, 0)
        node.spaceAfter.height = top + height - itemSpan(kept, node.last + 1, 0)
      end
    end

    local along, across

    if node.tiled then
      local inner = innerWidthOf(node, room)
      along, across = measureTiles(node, state, inner and math.max(0, inner - 2 * paddingOf(node) - (besideBar[node] and barRoom() or 0)))
    else
      along, across = measureChildren(node, state, room)
    end

    for index, item in pairs(kept and node.items or {}) do
      keepRowHeight(kept, index, item.layout.naturalHeight)
    end

    if node.items and (node.anchor == "start" or node.anchor == "end") then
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

      -- one that scrolls sideways needs little width too, and room below its content for the bar when that does not fit
      if node.horizontal then
        local given = innerWidthOf(node, room)
        layout.contentWidth = width
        height += (given and width > given) and barRoom() or 0
        width = 0
      end

      height = math.min(height, node.maxHeight or node.nested and math.huge or 0)
    end
  end

  layout.naturalWidth = node.width or width
  layout.naturalHeight = node.height or height

  -- a column of controls in a property: its first child is what the property's label stands beside
  if node.leads and node.children[1] then
    layout.firstLine = math.min(node.children[1].layout.naturalHeight + 2 * paddingOf(node), layout.naturalHeight)
  end
  layout.measured, layout.room = true, room
  return layout.naturalWidth, layout.naturalHeight
end

local arrange

-- how far down its content an element that scrolls shows, up to as far as the content goes
local function offsetOf(node, state)
  return clamp(state.scroll[node.id] or 0, 0, math.max(0, node.layout.contentHeight - viewHeightOf(node)))
end

-- the part of a scroll element that its content shows in, when it scrolls sideways: a bar takes its room only from content that does not fit,
-- and what it takes may make the other bar needed
local function arrangeView(node, state, width, height)
  local layout, bar = node.layout, barRoom()
  local wide = layout.contentWidth > width
  local tall = layout.contentHeight > height - (wide and bar or 0)
  wide = wide or (tall and layout.contentWidth > width - bar)
  tall = tall or (wide and layout.contentHeight > height - bar)
  layout.viewWidth, layout.viewHeight = width - (tall and bar or 0), height - (wide and bar or 0)
  layout.across = clamp(state.across[node.id] or 0, 0, math.max(0, layout.contentWidth - layout.viewWidth))
end

-- places the children of a row from first to last beside each other, from x: the growing ones share the room that the children leave of the
-- width, or give what they need beyond it, and each is aligned in the height by the row's align. used is what the children take, with the
-- gaps between them, and widths their widths where the row gave them others than their own (measureNarrow)
local function arrangeLine(node, state, first, last, widths, used, x, y, width, height)
  local children, gap, align = node.children, node.gap or 0, node.align or "center"
  local firstLine = align == "center" and firstLineOf(node, first, last) or nil
  local room, along, grows = width - used, x, 0

  for i = first, last do
    grows += growOf(children[i])
  end

  for i = first, last do
    local child = children[i]
    local layout, grow = child.layout, growOf(child)
    local childWidth = widths and widths[i] or layout.naturalWidth

    if grow > 0 then
      childWidth = math.max(0, childWidth + room * grow / grows)
    end

    -- the whole height, or the natural one aligned in it; an element without a fixed height is no taller than the row. Beside a row that goes
    -- on to further lines, the others are centred on its first, so a label stands beside the first of its property's controls
    local across, cross, top = height, layout.naturalHeight, y

    if firstLine and not layout.firstLine and (horizontal(child) or not stretches(child, true)) then
      across = math.min(height, math.max(firstLine, cross))
    end

    if stretches(child, true) and not child.height then
      cross = across
    else
      if not child.height then
        cross = math.min(cross, math.max(0, across))
      end

      top += (align == "center" and (across - cross) / 2 or align == "end" and across - cross or 0)
    end

    -- a separator stands up in a row, and lies across a column, unless its vertical prop says otherwise
    layout.vertical = child.vertical == nil or child.vertical
    arrange(child, along, top, childWidth, cross, state)
    along += childWidth + gap
  end
end

-- places the items of a list with columns, in rows from a place, and above them what is no item. An item is as wide as its column, unless it gives a
-- width of its own, and as tall as it needs
local function arrangeTiles(node, state, x, y)
  local tiles, gap = node.layout.tiles, node.gap or 0
  local above = y

  for _, child in ipairs(node.children) do
    local childHeight = child.layout.naturalHeight

    if child.itemIndex then
      local row = rowOf(child.itemIndex, tiles.columns)
      local left = x + (child.itemIndex - 1 - (row - 1) * tiles.columns) * (tiles.each + gap)
      local childWidth = child.width and math.min(child.width, tiles.each) or tiles.each

      if node.align == "center" then
        left += (tiles.each - childWidth) / 2
      elseif node.align == "end" then
        left += tiles.each - childWidth
      end

      arrange(child, left, y + tiles.tops[row], childWidth, childHeight, state)
    else
      arrange(child, x, above, tiles.width, childHeight, state)
      above += childHeight + gap
    end
  end
end

-- places an element and its children in a rectangle; measure ran first
-- a scroll element's content moves up by its offset, which is kept from 0 to as far as the content goes
function arrange(node, x, y, width, height, state)
  local layout = node.layout
  layout.x, layout.y, layout.width, layout.height = x, y, width, height

  if node.type == "board" then
    return board.arrange(node, state)
  elseif inside.rooms.TYPES[node.type] then
    return inside.rooms.arrange(node, state)
  end

  if not CONTAINERS[node.type] then
    layout.offset = layout.contentHeight and offsetOf(node, state)
    return
  end

  local padding = paddingOf(node)
  local innerX, innerY = x + padding, y + padding
  local innerWidth, innerHeight = width - 2 * padding, height - 2 * padding
  local gap = node.gap or 0

  -- a row's lines are below each other, and what stands at its end is beside the first (measureNarrow); a line alone has the whole height
  if horizontal(node) and layout.lines then
    local lines = layout.lines
    local alone = not layout.firstLine and (#lines == 1 or lines[2].atEnd)

    for _, line in ipairs(lines) do
      local lineX, lineWidth = innerX, innerWidth - (line.less or 0)

      if line.atEnd then
        lineX, lineWidth = innerX + innerWidth - line.width, line.width
      end

      arrangeLine(node, state, line.first, line.last, line.widths, line.width, lineX, innerY + line.y, lineWidth, alone and innerHeight or line.height)
    end

    return
  elseif horizontal(node) then
    local used = -gap

    for _, child in ipairs(node.children) do
      used += child.layout.naturalWidth + gap
    end

    return arrangeLine(node, state, 1, #node.children, nil, used, innerX, innerY, innerWidth, innerHeight)
  end

  -- the content of a scroll element is as tall as it needs, and moves up by the offset; content that does not fit is measured again beside
  -- the scroll bar, which takes its room only then, so content that fits keeps the whole width
  if node.type == "scroll" then
    if node.horizontal then
      arrangeView(node, state, width, height)
    elseif layout.contentHeight > height and not layout.besideBar then
      besideBar[node], layout.measured = true, false
      measure(node, state, layout.room or width)
      besideBar[node] = nil
      layout.besideBar = true
      layout.x, layout.y, layout.width, layout.height = x, y, width, height
    end

    -- a list with columns has as many as fit the width that it gets, also where a row measured it without one
    if node.tiled then
      innerWidth = math.max(0, innerWidth - (layout.besideBar and barRoom() or 0))

      if layout.tiles.width ~= innerWidth then
        layout.contentHeight = measureTiles(node, state, innerWidth) + 2 * padding
      end

      keepTiles(node, state)
      layout.offset = offsetOf(node, state)
      return arrangeTiles(node, state, innerX, innerY - layout.offset)
    end

    layout.offset = offsetOf(node, state)

    if node.horizontal then
      innerX, innerWidth = innerX - layout.across, math.max(layout.contentWidth, layout.viewWidth) - 2 * padding
      innerHeight = layout.viewHeight - 2 * padding
    elseif layout.contentHeight > height then
      innerWidth -= barRoom()
    end

    innerY -= layout.offset
    innerHeight = math.max(layout.contentHeight - 2 * padding, innerHeight)
  end

  -- down the column: the natural heights, then the room that is left, shared by the growing children
  local used, grows = 0, 0

  for i, child in ipairs(node.children) do
    used = used + child.layout.naturalHeight + (i > 1 and gap or 0)
    grows += growOf(child)
  end

  local room, along = innerHeight - used, innerY

  for _, child in ipairs(node.children) do
    local grow, childHeight = growOf(child), child.layout.naturalHeight

    -- a scroll's growing children share the room that its view has beyond its content, as a column's do, so a bar in a scroll fills it;
    -- a list's items keep their heights
    if grow > 0 and not (node.type == "scroll" and (node.items or room < 0)) then
      childHeight = math.max(0, childHeight + room * grow / grows)
    end

    -- across it: the whole width, or the natural one aligned in it; an element without a fixed width is no wider than the column, so a text
    -- that does not fit is cut with an ellipsis rather than drawn over its neighbours
    local childWidth, childX = child.layout.naturalWidth, innerX

    if stretches(child, false) and not child.width then
      childWidth = innerWidth
    else
      if not child.width then
        childWidth = math.min(childWidth, math.max(0, innerWidth))
      end

      childX += (node.align == "center" and (innerWidth - childWidth) / 2 or node.align == "end" and innerWidth - childWidth or 0)
    end

    child.layout.vertical = child.vertical ~= nil and child.vertical
    arrange(child, childX, along, childWidth, childHeight, state)
    along = along + childHeight + gap
  end
end

shared.CONTAINERS, shared.paddingOf, shared.choiceWidths, shared.measure = CONTAINERS, paddingOf, choiceWidths, measure
shared.viewHeightOf = viewHeightOf
shared.listKept, shared.rowHeight, shared.rowOf, shared.itemSpan, shared.arrange = listKept, rowHeight, rowOf, itemSpan, arrange
shared.forgetHeights = forgetHeights
