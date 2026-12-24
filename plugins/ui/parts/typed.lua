-- ui's typed text: the lines of a field's text, where they show, and the cursor's place in them (DESIGN 5).

local shared = require("parts.shared")

local size, fontSize, fontOf, measureText, inside = shared.size, shared.fontSize, shared.fontOf, shared.measureText, shared.inside
local lineHeight, clamp, isSpace, typedLines = shared.lineHeight, shared.clamp, shared.isSpace, shared.typedLines
local nextCharacter, previousCharacter = shared.nextCharacter, shared.previousCharacter
local wordStartBefore, wordEndAfter = shared.wordStartBefore, shared.wordEndAfter

-- what a field shows of a text: a secret's is a dot for each character, so its widths and its cursor's places are the dots'
function inside.shown(node, text)
  return node.secret and (text:gsub("[^\128-\191][\128-\191]*", "•")) or text
end

-- the width of what a field shows of a text, from one byte to another
local function widthOf(node, text, first, last)
  return last < first and 0 or measureText(fontOf(node), inside.shown(node, text:sub(first, last)), node.size or fontSize())
end

-- the width that the text of a field as wide as given may take: the field's less its padding, or less the scroll bar where it wraps, when
-- that is wider
local function roomOf(node, width)
  return math.max(width - size.paddingX - (node.wrap and math.max(size.paddingX, size.scrollbarWidth) or size.paddingX), 1)
end

-- the lines that a field with wrap = true, as wide as given, shows its text in: what is typed while it is edited, else the text it was given
function inside.fieldLines(node, state, width)
  local text = state.editing == node.id and state.typed or node.text
  return typedLines(fontOf(node), text, node.size or fontSize(), roomOf(node, width))
end

-- how a field shows its text: the text, its lines, one unless it wraps, where the first one starts, x and y, and the height of each. A line
-- that is edited moves left when the cursor would leave the field, and several lines move up as the field scrolls
local function fieldView(node, state)
  local box, editing = node.layout, state.editing == node.id
  local text, height = editing and state.typed or node.text, lineHeight(fontOf(node), node.size or fontSize())
  local view = { text = text, height = height, x = box.x + size.paddingX }

  if node.wrap then
    view.lines, view.y = inside.fieldLines(node, state, box.width), box.y + size.paddingY - (box.offset or 0)
  else
    local before = editing and widthOf(node, text, 1, state.cursorPosition - 1) or 0
    view.lines, view.y = { { first = 1, last = #text } }, box.y + (box.height - height) / 2
    view.x -= math.max(before - roomOf(node, box.width), 0)
  end

  return view
end

-- how many of its lines a field with wrap = true shows whole
local function shownLines(node, view)
  return math.max(math.floor((node.layout.height - 2 * size.paddingY) / view.height + 0.01), 1)
end

-- the line of a field's view that a byte position is in; the one after a line that goes on in the next is the next one's start
local function lineAt(view, position)
  local index = 1

  while view.lines[index + 1] and view.lines[index + 1].first <= position do
    index += 1
  end

  return index
end

-- how far across a field's line a byte position is; blanks at the end of a line that wraps may reach beyond the field, whose cursor does not
local function acrossOf(node, view, index, position)
  local across = widthOf(node, view.text, view.lines[index].first, position - 1)
  return node.wrap and math.min(across, roomOf(node, node.layout.width)) or across
end

-- the last place that the cursor has in a line: its end, or, where the line goes on in the next, before the blanks or the character at its
-- end, as the place after them is the next line's start
local function endOf(view, index)
  local line, at = view.lines[index], view.lines[index].last + 1

  if line.broken then
    at = previousCharacter(view.text, at)

    while at > line.first and isSpace(view.text, at) and isSpace(view.text, at - 1) do
      at -= 1
    end
  end

  return at
end

-- the byte position in a line of a field's view that is nearest to a place across it
local function placeAcross(node, view, index, across)
  local at, left, last = view.lines[index].first, 0, endOf(view, index)

  while at < last do
    local after = nextCharacter(view.text, at)
    local right = widthOf(node, view.text, view.lines[index].first, after - 1)

    if across < (left + right) / 2 then
      return at
    end

    at, left = after, right
  end

  return at
end

-- the byte position in a field's text nearest to a point
local function positionAt(node, state, x, y)
  local view = fieldView(node, state)
  return placeAcross(node, view, clamp(math.floor((y - view.y) / view.height) + 1, 1, #view.lines), x - view.x)
end

-- the rectangle of an edited field's cursor, in layout units
local function cursorRect(node, state)
  local view = fieldView(node, state)
  local index = lineAt(view, state.cursorPosition)
  return { x = view.x + acrossOf(node, view, index, state.cursorPosition), y = view.y + (index - 1) * view.height, width = 2, height = view.height }
end

-- how many lines the keys that go through a field's lines move the cursor by; a page is what the field shows, less a line, as a scroll
-- element's
local LINE_KEYS = { Up = -1, Down = 1, PageUp = -1, PageDown = 1 }

-- the cursor's place some lines on, at the place across them where the first of the moves in a row began; past the first line it is the
-- text's start, and past the last its end
local function movedLines(node, state, key)
  local view = fieldView(node, state)
  local index = lineAt(view, state.cursorPosition)
  state.typedAcross = state.typedAcross or acrossOf(node, view, index, state.cursorPosition)
  index += LINE_KEYS[key] * ((key == "PageUp" or key == "PageDown") and math.max(shownLines(node, view) - 1, 1) or 1)

  if index < 1 then
    return 1
  end

  return index > #view.lines and #view.text + 1 or placeAcross(node, view, index, state.typedAcross)
end

-- the cursor's place after a move key in an edited field, or nil for another key: Up, Down and the page keys go through the lines of a field
-- that wraps; Home and End go to the ends of a line, or with Ctrl of the text; Ctrl moves by words, and the arrows by characters
local function movedCursor(node, state, key, ctrl)
  local text, at = state.typed, state.cursorPosition

  if node.wrap and LINE_KEYS[key] then
    return movedLines(node, state, key)
  end

  -- another key ends the moves up and down in a row
  state.typedAcross = nil

  if key == "Home" or key == "End" then
    local view = fieldView(node, state)
    local index = lineAt(view, at)

    if key == "Home" then
      return ctrl and 1 or view.lines[index].first
    end

    return ctrl and #text + 1 or endOf(view, index)
  elseif key == "Right" then
    return ctrl and wordEndAfter(text, at) or at <= #text and nextCharacter(text, at) or at
  elseif key == "Left" then
    return ctrl and wordStartBefore(text, at) or at > 1 and previousCharacter(text, at) or 1
  end
end

shared.widthOf, shared.fieldView, shared.shownLines = widthOf, fieldView, shownLines
shared.positionAt, shared.cursorRect, shared.movedCursor = positionAt, cursorRect, movedCursor
