-- ui's typing in fields, Tab, and the keys of lists, scrolls and controls (DESIGN 5).

local shared = require("parts.shared")

local ecs, TAKES_TYPING, fontSize, fontOf = shared.ecs, shared.TAKES_TYPING, shared.fontSize, shared.fontOf
local board, inside, lineHeight, clamp = shared.board, shared.inside, shared.lineHeight, shared.clamp
local isEnter, nextCharacter, previousCharacter = shared.isEnter, shared.nextCharacter, shared.previousCharacter
local wordStartBefore, wordEndAfter, snapNumber = shared.wordStartBefore, shared.wordEndAfter, shared.snapNumber
local formatNumber, readNumber, CONTAINERS, paddingOf = shared.formatNumber, shared.readNumber, shared.CONTAINERS, shared.paddingOf
local listKept, rowOf, itemSpan, selection = shared.listKept, shared.rowOf, shared.itemSpan, shared.selection
local choiceRects, sliderValue, linkSpans = shared.choiceRects, shared.sliderValue, shared.linkSpans
local movedCursor = shared.movedCursor
local interactive, linkAt, scrollable, isListItem = shared.interactive, shared.linkAt, shared.scrollable, shared.isListItem
local scrollableAcross, scrollTo, viewHeightOf = shared.scrollableAcross, shared.scrollTo, shared.viewHeightOf
local isList, findById, findAround, call, stopEditing = shared.isList, shared.findById, shared.findAround, shared.call, shared.stopEditing
local leaveField, combination, MODIFIER_KEYS = shared.leaveField, shared.combination, shared.MODIFIER_KEYS
local textChanged = shared.textChanged
local openDropdown, openColorPicker = shared.openDropdown, shared.openColorPicker

-- starts editing a field or key element, as a click on it does
local function startEditing(panel, state, node)
  if state.editing ~= node.id then
    leaveField(panel, state)
    state.editing, state.typed, state.cursorPosition, state.cursorMoved = node.id, node.text, #node.text + 1, true
    -- what a change is told from (textChanged)
    state.textBefore = node.text

    -- a field that asks for it starts with its text selected up to a byte, such as a file's name without its ending; a press puts the cursor
    -- elsewhere
    if node.selectTo then
      state.anchor, state.cursorPosition = 1, clamp(node.selectTo, 0, #node.text) + 1
    end

    panel:setTextInput(node.type == "field")
  end

  -- another press on a key element that asks about a key waits for another one
  if node.type == "key" then
    state.asked = nil
    inside.waitForKey(panel, state, true)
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
    if node.acts then
      node.onClick(node, clicks or 1)
    else
      call(node.onClick, clicks or 1)
    end
  elseif node.type == "toggle" then
    call(node.onChange, not node.on)
  elseif node.type == "selector" then
    for i, rect in ipairs(choiceRects(node)) do
      if x >= rect.x and x < rect.x + rect.width and i ~= node.selected then
        call(node.onChange, i)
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

-- a key element that is edited takes the next key press as its combination, whatever the key runs, as the panel asked the core for it; Escape
-- keeps the one it had. With asks, a key that runs something already is asked about first (DESIGN 5), and the element goes on waiting: Return
-- takes it, Escape does not, and another key is taken, or asked about, in its place
local function captureKey(panel, state, node, event)
  -- a key with AltGr held is no key combination (OpenECS DESIGN 7.3)
  if event.type ~= "keyDown" or MODIFIER_KEYS[event.key] or event.altGr then
    return true
  end

  local key = combination(event)
  local asked = state.asked and state.asked.key

  if asked and (key == "Return" or key == "Keypad Enter") then
    inside.answer(panel, state, node, true)
    return true
  end

  -- the element shows its key's label, which may be another text of the same key, such as Comma
  local changes = key ~= "Escape" and ecs.key.label(key) ~= node.text
  local question, refused

  if changes then
    question, refused = inside.askAbout(node, key)
  end

  if question then
    state.asked = { id = node.id, text = question, key = not refused and key or nil }
    inside.waitForKey(panel, state, true)
    panel:redraw()
    return true
  end

  stopEditing(panel, state)

  if changes then
    call(node.onChange, key)
  end

  return true
end

-- Up and Down change an edited number field's number by its step, or by 1, from what is typed, or from its value if that is not a number, and give it
-- at once; an empty field that has no number has none to start from
local function stepNumber(node, state, up)
  local from = readNumber(state.typed) or node.value

  if from == nil then
    return
  end

  local number = snapNumber(node, from + (up and 1 or -1) * ((node.step and node.step > 0) and node.step or 1))
  state.typed = formatNumber(number)
  state.cursorPosition, state.anchor = #state.typed + 1, nil
  node.onChange(state.typed)
  node.onSubmit(state.typed)
end

-- handles a key or text event while a field is edited
local moveSelection -- chooses another item of a list; defined with the list's keys
local revealItem -- scrolls a list so that an item shows; defined with scrollIntoView

local function editField(panel, state, node, event)
  -- the cursor is a byte position before which text goes; a character may take several bytes
  -- the selection lies between the anchor and the cursor, and what is typed replaces it
  local typed, at = state.typed, state.cursorPosition
  local first, last = selection(state)
  local key = event.type == "keyDown" and event.key or nil
  local moved = key and movedCursor(node, state, key, event.ctrl)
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
  elseif moved then
    -- Shift keeps the anchor, so the move selects
    state.anchor = event.shift and (state.anchor or at) or nil
    state.cursorPosition = moved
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
    -- a field without wrap holds one line, so the lines of the pasted text are joined by spaces
    local pasted = (ecs.clipboard.getText() or ""):gsub("\r?\n", node.wrap and "\n" or " ")

    if pasted ~= "" then
      replace(state, pasted)
      edited = true
    end
  elseif key and isEnter(event) and node.wrap and event.shift then
    -- Return submits every field, so a new line takes Shift
    replace(state, "\n")
    edited = true
  elseif key and isEnter(event) then
    -- onSubmit gives false to keep typing, such as for a text it cannot read; one that gives another element the keys (ui.edit) ended the typing
    local keeps = node.onSubmit ~= nil and node.onSubmit(state.typed) == false

    if not keeps and state.editing == node.id then
      -- an empty number that is left empty gives nothing, and each edit ends in onSubmit or in onCancel
      local gaveNothing = node.isNumber and node.value == nil and not state.typed:find("%S")
      stopEditing(panel, state)

      if gaveNothing then
        call(node.onCancel)
      end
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
    call(node.onCancel)
  elseif node.isNumber and (key == "Up" or key == "Down") then
    stepNumber(node, state, key == "Up")
  elseif event.type ~= "keyUp" and event.type ~= "keyDown" then
    return false
  end

  -- the next show brings the cursor into view
  state.cursorMoved = state.cursorMoved or edited or moved ~= nil

  if edited then
    state.typedAcross = nil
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

-- whether a press, or Up and Down, choose an item of a list; one without onSelect is to the keys what a scroll element is
local function chooses(node)
  return isList(node) and node.onSelect ~= nil
end

-- the elements that Tab goes through, in the order of the tree: the interactive ones, each list that chooses once, in place of its items and
-- what is in them, which Left and Right reach, and each scroll element with more than it shows, which the keys scroll; and before, how many of
-- them come before the element that has the keys, target, from which Tab goes on also when it is none of them
local function tabOrder(node, list, target)
  -- Tab goes through the elements of a board's chosen blocks only
  if node.type == "block" and not board.chosen(node) then
    return list
  end

  local item = isListItem(node)

  if item and chooses(node.list) then
    -- a part of an item, which a press gave the keys, stands where its list does
    list.before = target and findById(node, target) and #list or list.before
    return list
  end

  if node.id == target then
    list.before = #list
  end

  -- a pin is dragged, and takes no keys, an item that no click acts on is no more than its text, and a question's buttons have keys of their own
  if chooses(node) or scrollable(node) or scrollableAcross(node) or node.type == "board"
    or (interactive(node) and node.type ~= "pin" and not node.answers and (not item or node.onClick ~= nil)) then
    list[#list + 1] = node
  end

  for _, child in ipairs(node.children or {}) do
    tabOrder(child, list, target)
  end

  return list
end

-- scrolls a scroll element so that an element in it shows whole, or its top when it is taller than the scroll element; one that scrolls
-- sideways shows it whole across too, and stays where it is for an element that is wider than it
local function scrollIntoView(state, scroll, node)
  local top = node.layout.y - scroll.layout.y + scroll.layout.offset
  local offset = state.scroll[scroll.id] or 0
  state.scroll[scroll.id] = math.min(math.max(offset, top + node.layout.height - viewHeightOf(scroll)), top)

  if scroll.layout.across and node.layout.width <= scroll.layout.viewWidth then
    local left = node.layout.x - scroll.layout.x + scroll.layout.across
    local across = state.across[scroll.id] or 0
    state.across[scroll.id] = math.min(math.max(across, left + node.layout.width - scroll.layout.viewWidth), left)
  end
end

-- scrolls a list so that an item shows: one that is built as it is, and another by the heights the list keeps, and again at the next show,
-- where the item is built
function revealItem(state, list, index)
  if list.items[index] then
    scrollIntoView(state, list, list.items[index])

    -- a list in a section shows all its items, and the scroll element around it scrolls them into view
    local around = list.layout and not scrollable(list) and findAround(state.root, list.id, function(node)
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

-- scrolls what holds an element so that it shows, such as one that got the keys; a list in a section shows all its items, so what is around it scrolls
function inside.showAround(state, node)
  local scroll = findAround(state.root, node.id, function(candidate)
    return candidate.type == "scroll" and (scrollable(candidate) or scrollableAcross(candidate))
  end, nil)

  if scroll then
    scrollIntoView(state, scroll, node)
  end
end

-- gives the keys to the next interactive element, or to the one before; a field or key element takes typing then
local function moveKeyTarget(panel, state, back)
  local list = tabOrder(state.root, {}, state.keyTarget)

  if #list == 0 then
    return false
  end

  local before = list.before or 0
  local current = list.before and list[before + 1]
  local index = back and before or before + (current and current.id == state.keyTarget and 2 or 1)

  -- Tab leaves an edited field as Return does: what was typed goes to onSubmit, which gives false to keep typing; a search, whose
  -- Return goes to a result, and a text that did not change submit nothing
  local edited = state.editing and findById(state.root, state.editing)
  local cancels = edited and edited.type == "field" and not edited.isSearch

  if cancels and edited.onSubmit and textChanged(state, edited) then
    if edited.onSubmit(state.typed) == false then
      return true
    end

    cancels = false
  end

  local node = list[(index - 1) % #list + 1]
  stopEditing(panel, state)

  if cancels then
    call(edited.onCancel)
  end

  state.keyTarget, state.showRing = node.id, true
  state.keyLink, state.keyColumn = 1, 0

  if TAKES_TYPING[node.type] then
    startEditing(panel, state, node)
  end

  inside.showAround(state, node)
  panel:redraw()
  return true
end

-- the next choice of a selector, one way along it
local function nudgeSelector(node, forward)
  local index = clamp((node.selected or 0) + (forward and 1 or -1), 1, #node.choices)

  if node.choices[index] ~= nil and index ~= node.selected then
    call(node.onChange, index)
  end
end

-- turns the wheel over tabs by a part of a step, to the right for a positive one: a whole step chooses the next tab that way, as over the
-- core's tab rows, where a touchpad's parts add up to a step too
function inside.turnTabs(state, node, steps)
  local turned = (state.tabTurn and state.tabTurn.id == node.id and state.tabTurn.steps or 0) + steps

  if turned >= 1 or turned <= -1 then
    nudgeSelector(node, turned > 0)
    turned = 0
  end

  state.tabTurn = { id = node.id, steps = turned }
end

-- gives a slider a value at once, without a drag
local function setSlider(node, value)
  if value ~= node.value then
    node.value = value
    call(node.onChange, value, false)
    call(node.onSubmit, value)
  end
end

-- the next value of a slider, one way along it: a step, or a twentieth of its span; one without a value has none to start from
local function nudgeSlider(node, forward)
  if node.value == nil then
    return
  end

  local amount = (node.step and node.step > 0) and node.step or (node.max - node.min) / 20
  setSlider(node, clamp(node.value + (forward and amount or -amount), node.min, node.max))
end

-- how many items a list shows beside each other: 1, or its columns
local function columnsOf(list)
  return list.tiled and list.layout.tiles.columns or 1
end

-- chooses the item of a list below the chosen one, with step 1, or above it, with -1, or in a list with columns the one after or before it, with
-- sideways, and scrolls it into view; a search that keeps the keys gives searching, and starts from the list of the panel whose item is chosen, its
-- results' list or one after it
function moveSelection(state, list, step, searching, sideways)
  local lists, at = {}, nil

  local function collect(node)
    if isList(node) then
      lists[#lists + 1] = chooses(node) and node or nil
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

  -- the item to choose: Down from the row before the last, where the last has none below, goes to the last item
  local columns = sideways and 1 or columnsOf(list)
  local to = (list.selected or 0) + step * columns

  if list.selected and to > list.count and rowOf(list.selected, columns) < rowOf(list.count, columns) then
    to = list.count
  end

  -- Down on the last row, or Up on the first, gives the keys to the next list of the panel, or the one before, that has items, and
  -- chooses its first item, or its last, in the same column, so a window of sections, each with a list, is walked as one list (DESIGN 5)
  if list.selected and (to < 1 or to > list.count) then
    local index = at and at + step

    while index and lists[index] and lists[index].count == 0 do
      index += step
    end

    local other = index and lists[index]

    if other then
      local across = sideways and 1 or columnsOf(other)
      local column = math.min((list.selected - 1) % columns, across - 1)
      local row = step > 0 and 1 or rowOf(other.count, across)
      local item = math.min((row - 1) * across + 1 + column, other.count)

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

  local index = list.selected and to or (step > 0 and 1 or list.count)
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

-- what Return does on a list's item of a number, the chosen one or one that Tab stopped at: the list's onOpen, as a double click does, or its
-- onClick, or else the item's own onClick
local function activateItem(list, index)
  local item = index and list.items[index]

  if index and list.onOpen then
    list.onOpen(index)
    return true
  elseif index and list.onItemClick then
    list.onItemClick(index)
    return true
  elseif item and item.onClick then
    if item.acts then
      item.onClick(item, 1)
    else
      item.onClick(1)
    end
    return true
  end

  return false
end

-- scrolls the scroll element that has the keys, or holds the element that has them: the arrows by a line, Page Up and Page Down by a page less a line,
-- and Home and End to its ends; Left and Right scroll one that scrolls sideways; a list's arrows choose its items instead
local function scrollWithKey(state, node, key)
  local across = key == "Left" or key == "Right"
  local scrolls = across and scrollableAcross or scrollable

  local function isScroll(candidate)
    return candidate.type == "scroll" and (not across or scrolls(candidate))
  end

  local scroll = node and (isScroll(node) and node or findAround(state.root, node.id, isScroll, nil))

  if not scroll or not scrolls(scroll) then
    return false
  end

  local line = lineHeight(fontOf(scroll), fontSize())
  local page = math.max(viewHeightOf(scroll) - line, line)
  local steps = { Up = -line, Down = line, PageUp = -page, PageDown = page, Home = -math.huge, End = math.huge, Left = -line, Right = line }

  if not steps[key] then
    return false
  end

  scrollTo(state, scroll, ((across and state.across or state.scroll)[scroll.id] or 0) + steps[key], across)
  return true
end

-- handles a key press when no field is edited: Tab moves the keys, Return or Space presses the element that has them, Left and Right change a
-- selector or a slider, and go through a text's links, Escape takes the keys away. In a list, Up and Down choose an item, Left and Right go
-- through the parts of the chosen one, Space presses the part, and Return opens or activates the item; in a list with columns, Left and Right
-- choose the item beside it; in a tree, Right opens the chosen node and Left closes it first, while the ring is on the node itself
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
  local parts = list and node == list and not list.tiled and rowParts(list, {})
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
  elseif node and node.type == "slider" and not node.vertical and leftOrRight then
    nudgeSlider(node, event.key == "Right")
  elseif node and node.type == "slider" and node.vertical and (event.key == "Up" or event.key == "Down") then
    nudgeSlider(node, event.key == "Up")
  elseif node and node.type == "curve" and (event.key == "Delete" or event.key == "Backspace") and state.curveChosen and state.curveChosen.id == node.id then
    inside.curveRemove(state, node, state.curveChosen.index)
  elseif node and node.type == "gradient" and (event.key == "Delete" or event.key == "Backspace") and node.selected then
    inside.gradientRemove(node, node.selected)
  elseif node and isListItem(node) and isEnter(event) then
    activateItem(node.list, node.itemIndex)
  elseif node and enter and node.type ~= "selector" and node.type ~= "slider" and node.type ~= "scroll" then
    activate(panel, state, node, node.type ~= "text" and node.layout.x or nil)
  elseif list and chooses(list) and (event.key == "Up" or event.key == "Down") then
    moveSelection(state, list, event.key == "Up" and -1 or 1)
  elseif list and list.tiled and chooses(list) and leftOrRight then
    moveSelection(state, list, event.key == "Left" and -1 or 1, false, true)
  elseif not (list and isEnter(event) and activateItem(list, list.selected)) and not scrollWithKey(state, node, event.key) then
    return false
  end

  panel:redraw()
  return true
end

-- sets a slider from the pointer, and calls onChange if its value changes, with true second as a drag gave it; the drag keeps the value,
-- which the slider shows until the release, also when the panel takes it only at onSubmit
local function slide(state, node, x, y)
  local hold = state.slideHold or 0
  local value = sliderValue(node, node.vertical and x or x + hold, node.vertical and y - hold or y)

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

shared.startEditing, shared.activate = startEditing, activate
shared.revealItem, shared.handleTyping, shared.scrollIntoView, shared.rowParts = revealItem, handleTyping, scrollIntoView, rowParts
shared.keyList, shared.handleKeyDown, shared.slide, shared.chooses, shared.setSlider = keyList, handleKeyDown, slide, chooses, setSlider
