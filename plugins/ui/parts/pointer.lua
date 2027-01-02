-- ui's tooltips, the inspector, the pointer's presses and moves, and drops (DESIGN 5).

local shared = require("parts.shared")
local vars = shared.vars

local ecs, draw, size, NUMBER_DRAG_START, styles = shared.ecs, shared.draw, shared.size, shared.NUMBER_DRAG_START, shared.styles
local TOOLTIP_DELAY, TAKES_TYPING, measureText, board = shared.TOOLTIP_DELAY, shared.TAKES_TYPING, shared.measureText, shared.board
local inside, lineHeight, clamp, snapNumber = shared.inside, shared.lineHeight, shared.clamp, shared.snapNumber
local formatNumber, thumb, choiceRects, find = shared.formatNumber, shared.thumb, shared.choiceRects, shared.find
local interactive, scrollable, isListItem, isList = shared.interactive, shared.scrollable, shared.isListItem, shared.isList
local scrollableAcross, scrollSpan, scrollTo, viewHeightOf = shared.scrollableAcross, shared.scrollSpan, shared.scrollTo, shared.viewHeightOf
local findById, call, leaveField, startEditing = shared.findById, shared.call, shared.leaveField, shared.startEditing
local activate, positionAt, slide, chooses, context = shared.activate, shared.positionAt, shared.slide, shared.chooses, shared.context
local setSlider = shared.setSlider

-- gives back the pointer that a number's drag held, which shows again where it was
local function letPointerGo(panel, drag)
  if drag and drag.held then
    panel:unlockPointer()
  end
end

-- whether a number, a slider, a curve, a gradient or a timeline's mark is dragged, which Escape ends
function inside.dragsValue(state)
  return (state.numberDrag or state.sliding or state.curveDrag or state.gradientDrag or state.roomDrag and state.roomDrag.mark) ~= nil
end

-- Escape while a number, a slider, a curve, a gradient or a mark is dragged ends the drag: onCancel runs, or, without it, onSubmit gets the value that the
-- press started from, so a panel that showed the drag's values shows the old one again; the release then gives nothing. Whether a drag was cancelled
function inside.cancelDrag(panel, state)
  if state.roomDrag then
    inside.strip.cancel(state)
    panel:redraw()
    return true
  end

  local drag, sliding, curveDrag, gradientDrag = state.numberDrag, state.sliding, state.curveDrag, state.gradientDrag
  local dragged = drag and findById(state.root, drag.id)
  local slid = sliding and findById(state.root, sliding)
  local curve = curveDrag and findById(state.root, curveDrag.id)
  local ramp = gradientDrag and findById(state.root, gradientDrag.id)
  state.curveDrag, state.gradientDrag = nil, nil

  -- a number that went during its drag, as when the view changed, has no value to put back, but still holds the pointer
  if drag and not dragged then
    state.pressed, state.numberDrag = nil, nil
    letPointerGo(panel, drag)
    return true
  end

  if ramp or curve then
    state.pressed = nil

    if (ramp or curve).onCancel then
      call((ramp or curve).onCancel)
    elseif ramp then
      inside.gradientGive(ramp, gradientDrag.start, false, true)
    else
      inside.curveGive(curve, curveDrag.start, false, true)
    end

    panel:redraw()
    return true
  end

  if not (dragged or slid) then
    return false
  end

  state.pressed, state.numberDrag, state.sliding, state.slid = nil, nil, nil, nil
  letPointerGo(panel, drag)

  if dragged and drag.moved then
    if dragged.onCancel then
      call(dragged.onCancel)
    else
      dragged.onSubmit(formatNumber(drag.value))
    end
  elseif slid and slid.type == "slider" then
    -- nil for a slider that had no value
    slid.value = state.slideStart

    if slid.onCancel then
      call(slid.onCancel)
    else
      call(slid.onSubmit, slid.value)
    end
  end

  state.slideStart = nil
  panel:redraw()
  return true
end

-- the inspector: whether ui outlines every element of every panel and names the one under the pointer, for the person who builds a panel
vars.inspecting = false

-- in a tree whose chosen node has the ring on itself, Right opens it when it is closed and Left closes it when it is open, through onToggle; whether it did
function inside.foldWithKey(list, right)
  local tree = list.tree
  local index = list.selected

  if not (tree and index and tree.onToggle and tree.folders[index] == (right and "closed" or "open")) then
    return false
  end

  tree.onToggle(tree.ids[index], right)
  return true
end

-- a click on a list's item itself, not on a part of it such as a tree's arrow or mark: a second one on the same item, whose press is the second
-- of a row of quick presses as the system counts them (clicks), a double click, gives the item to the list's onOpen, as Return does (5)
function inside.openOnSecondClick(state, node, clicks)
  local list = node.list

  if not (list and list.onOpen and node.itemIndex) then
    return
  end

  local last = state.lastClick

  if (clicks or 1) >= 2 and last and last.list == list.id and last.item == node.id then
    state.lastClick = nil
    list.onOpen(node.itemIndex)
    return
  end

  state.lastClick = { list = list.id, item = node.id }
end

-- what the tooltip of a field of several lines says last, as Return keeps the text there as in every field (DESIGN 5)
local NEW_LINE = "Shift+Enter starts a new line"

-- whether an element is a field of several lines that takes typing
local function takesLines(node)
  return node.type == "field" and node.wrap == true and not node.disabled
end

-- the text and the keys of an element's tooltip, or of its choice's: a selector's or tabs' tooltips and keys may be lists, one for each
-- choice, and a choice's missing or empty text is the element's tooltip; a number that its field has no room for comes first, whole, and how a
-- field of several lines takes a new one last
function inside.tooltipOf(node, choice, state)
  local placed = choice and node.type == "board" and node.layout.arrows[choice]
  local flag = choice and node.type == "timeline" and node.layout.flags[choice]
  local text = placed and placed.arrow.tooltip or flag and (flag.mark.tooltip or flag.cut) or choice and node.tooltips and node.tooltips[choice]
  local keys = node.keys

  if type(keys) == "table" then
    keys = choice and keys[choice]
  end

  text = (text ~= nil and text ~= "") and text or node.tooltip
  keys = keys ~= "" and keys or nil
  local number = inside.hiddenNumber(node, state)

  if number then
    text = text and text ~= "" and number .. "\n" .. tostring(text) or number
  elseif takesLines(node) then
    text = text and text ~= "" and tostring(text) .. "\n" .. NEW_LINE or NEW_LINE
  end

  return text, keys
end

-- the number of a selector's choice at x, when its tooltips or keys are lists, one for each choice, or of a board's arrow at a point; nil for
-- another element; a timeline's flag too
function inside.tooltipChoice(node, x, y)
  if node.type == "timeline" then
    local over = inside.strip.flagAt(node, board.toPanel(node, x, y))

    for i, flag in ipairs(node.layout.flags) do
      if flag == over then
        return i
      end
    end

    return nil
  elseif node.type == "board" then
    return (select(2, board.arrowAt(node, x, y)))
  end

  if node.type ~= "selector" or not (node.tooltips or type(node.keys) == "table") then
    return nil
  end

  for i, rect in ipairs(choiceRects(node)) do
    if x >= rect.x and x < rect.x + rect.width then
      return i
    end
  end
end

-- hides a tooltip, shown or waiting
local function hideTooltip(state)
  if state.tooltipTimer then
    state.tooltipTimer:stop()
  end

  if state.tooltipShown and state.tooltipHost then
    state.tooltipHost:hideTooltip()
  end

  state.tooltip, state.tooltipChoice, state.tooltipTimer, state.tooltipShown, state.tooltipHost = nil, nil, nil, false, nil
end

-- shows the tooltip of the element that the pointer rests on, as the core shows the tool's tooltip (OpenECS DESIGN 4.7), below and right of the
-- pointer, or above it if there is no room below; in a popup too, which shows it over itself. The inspector shows no tooltip
local function showTooltip(host, state)
  local node = not vars.inspecting and findById(state.root, state.tooltip)

  if not node then
    return
  end

  -- the keys that do the same come last, dimmed
  local text, keys = inside.tooltipOf(node, state.tooltipChoice, state)
  text, keys = text and tostring(text), keys and tostring(keys)
  local scale, pointerX, pointerY = state.scale, state.pointerX or 0, state.pointerY or 0

  -- the anchor runs from 6 above the pointer to 18 below it, and starts 12 right of it
  state.tooltipShown = host:showTooltip((pointerX + 12) * scale, (pointerY - 6) * scale, 24 * scale, text, keys)
  state.tooltipHost = state.tooltipShown and host or nil
end

-- starts waiting to show the tooltip of the element under the pointer, unless it shows already;
-- the pointer rests before a tooltip shows, so each move starts the wait again
local function followTooltip(panel, state, x, y)
  local node = find(state.root, x, y, function(candidate)
    return candidate.tooltip ~= nil or candidate.keys ~= nil or candidate.tooltips ~= nil or takesLines(candidate)
      or inside.hiddenNumber(candidate, state) ~= nil or candidate.type == "board" and candidate.arrows ~= nil and board.blockAt(candidate, x, y) == nil
      or candidate.type == "timeline" and inside.strip.flagAt(candidate, x, y) ~= nil
  end)
  local choice = node and inside.tooltipChoice(node, board.into(node, x, y))

  if node and node.id == state.tooltip and choice == state.tooltipChoice and state.tooltipShown then
    return
  end

  hideTooltip(state)

  -- a choice may have nothing to show, when its element has no tooltip of its own
  local text, keys

  if node then
    text, keys = inside.tooltipOf(node, choice, state)
  end

  if not (text or keys) then
    node = nil
  end

  if node then
    state.tooltip, state.tooltipChoice = node.id, choice
    state.tooltipTimer = ecs.timer.start(TOOLTIP_DELAY, false, function()
      state.tooltipTimer = nil
      showTooltip(panel, state)
    end)
  end
end


-- the element under the pointer, the innermost one; a scroll element's children outside it are not under the pointer
local function inspected(state)
  if not (state.root and state.pointerX) then
    return nil
  end

  return find(state.root, state.pointerX, state.pointerY, function()
    return true
  end)
end

local paintOutlines

-- what paintOutlines clips for a scroll element: its children in view
function inside.outlines()
  local node, surface = inside.arguments()
  local box = node.layout

  for _, child in ipairs(node.children) do
    if child.layout.y + child.layout.height > box.y and child.layout.y < box.y + box.height then
      paintOutlines(child, surface)
    end
  end
end

-- outlines an element and its children; those of a scroll element only inside it, as they are drawn
function paintOutlines(node, surface)
  local box = node.layout
  draw.outline(surface, box.x, box.y, box.width, box.height, 1, "frame")

  if node.type == "scroll" then
    inside.clip(surface, box.x, box.y, box.width, box.height, inside.outlines, node, nil)
  else
    for _, child in ipairs(node.children or {}) do
      paintOutlines(child, surface)
    end
  end
end

-- a number as the inspector shows it: whole, or with one decimal
local function inspectNumber(number)
  return number == math.floor(number) and ("%d"):format(number) or ("%.1f"):format(number)
end

-- draws the inspector over a panel's elements: every element's outline, and the type, id, place and size of the one under the pointer, in layout units
local function paintInspector(surface, state, width, height)
  paintOutlines(state.root, surface)
  local node = inspected(state)

  if not node then
    return
  end

  local box = node.layout
  draw.outline(surface, box.x, box.y, box.width, box.height, 2, "accent")

  local lines = {
    ("%s  id = %q"):format(node.type, node.id),
    ("at %s, %s  size %s x %s"):format(inspectNumber(box.x), inspectNumber(box.y), inspectNumber(box.width), inspectNumber(box.height)),
  }

  local set = {}

  for _, name in ipairs({ "width", "height", "grow", "stretch", "padding", "gap", "align" }) do
    if node[name] ~= nil then
      set[#set + 1] = name .. " = " .. tostring(node[name])
    end
  end

  if #set > 0 then
    lines[#lines + 1] = table.concat(set, ", ")
  end

  local font, textSize = draw.font("ui"), shared.fontSizeOf(styles.note)
  local line = lineHeight(font, textSize)
  local boxWidth, boxHeight = 0, #lines * line + 2 * size.paddingY

  for _, text in ipairs(lines) do
    boxWidth = math.max(boxWidth, measureText(font, text, textSize))
  end

  boxWidth += 2 * size.paddingX
  local x = clamp(state.pointerX + 12, 0, math.max(0, width - boxWidth))
  local y = state.pointerY + 18

  -- a label that does not fit below the pointer goes above it
  if y + boxHeight > height then
    y = math.max(0, state.pointerY - 6 - boxHeight)
  end

  draw.rounded(surface, x, y, boxWidth, boxHeight, size.radius + 1, "overlay")
  draw.roundedOutline(surface, x, y, boxWidth, boxHeight, size.radius + 1, 1, "accent")

  for i, text in ipairs(lines) do
    draw.text(surface, font, text, x + size.paddingX, y + size.paddingY + (i - 1) * line, textSize, "text")
  end
end

-- the pointer's shape: what the element under it says, or two arrows across over a number that a drag changes and over a slider, and while
-- either drags, as a divider's between side-by-side panels (DESIGN 5, OpenECS DESIGN 4); gives back what the event's handler gave
function inside.cursor(panel, state, ...)
  local over = state.numberDrag and findById(state.root, state.numberDrag.id) or state.sliding and findById(state.root, state.sliding) or state.hover
  local drags = over and ((over.isNumber and over.value ~= nil and state.editing ~= over.id) or over.type == "slider")
  -- a cross on a block's edge, where a drag makes an arrow, and while one does
  local connects = state.boardDrag and state.boardDrag.connect or state.onEdge and not state.boardDrag
  -- a timeline's mark moves along it
  local marked = state.roomDrag and state.roomDrag.mark or state.overMark and not state.roomDrag
  local wanted = connects and "crosshair" or marked and "resizeX" or over and over.cursor or drags and (over.vertical and "resizeY" or "resizeX") or "default"

  -- a popup of ui's has no shape of its own: the core keeps its panel's
  if state.cursor ~= wanted and not state.popup then
    state.cursor = wanted
    panel.cursor = wanted
  end

  return ...
end

-- a graph with onHover is read by pointing at its bars: onHover gets the number of the bar under the pointer, as the pointer comes over another
-- one, and nil once it is over none, also when the graph is gone since. x and y are nil once the pointer left the panel. A show asks again, as what
-- is under a pointer that rests may be another bar then, or none (services.show)
function inside.hoverBar(panel, state, x, y)
  local graph = x and find(state.root, x, y, function(node)
    return node.type == "graph" and node.onHover ~= nil and not node.disabled
  end)
  local count, was = graph and #graph.values or 0, state.graphBar
  local id, bar = nil, nil

  if count > 0 then
    id, bar = graph.id, clamp(math.floor((board.into(graph, x, y) - graph.layout.x) / graph.layout.width * count) + 1, 1, count)
  end

  if was and was.id ~= id then
    state.graphBar = nil
    was.onHover(nil)
    panel:redraw()
  end

  if id and not (was and was.id == id and was.bar == bar) then
    state.graphBar = { id = id, bar = bar, onHover = graph.onHover }
    graph.onHover(bar)
    panel:redraw()
  end
end

-- the same for a pointer that rests where it was last
function inside.hoverRested(panel, state)
  inside.hoverBar(panel, state, state.pointerX, state.pointerY)
end

-- the scroll bar at a place: its element, whether it is the one across, along the bottom, and where along it the place is. The corner between the
-- two bars of an element that scrolls both ways is no bar's
local function barAt(root, x, y)
  local down = find(root, x, y, scrollable)

  if down then
    local box, alongX, alongY = down.layout, board.into(down, x, y)

    if alongX >= box.x + box.width - size.scrollbarWidth and alongY < box.y + viewHeightOf(down) then
      return down, false, alongY
    end
  end

  local across = find(root, x, y, scrollableAcross)

  if across then
    local box, alongX, alongY = across.layout, board.into(across, x, y)

    if alongY >= box.y + box.height - size.scrollbarWidth and alongX < box.x + box.viewWidth then
      return across, true, alongX
    end
  end
end

-- a sideways move while a number is dragged. The number changes by a step each unit, or a tenth of one with Shift. The pointer is held where it
-- is meanwhile, so no edge of the screen ends the drag, and the field shows the number; where it cannot be held, as in a popup, it moves along
local function dragNumber(panel, state, drag, node, across, shift)
  drag.travel += across
  drag.steps += across * (shift and 0.1 or 1)

  -- a drag of a few units, so a click that shakes is still a click
  if not drag.moved and math.abs(drag.travel) <= NUMBER_DRAG_START then
    return
  end

  if not drag.moved then
    drag.moved = true
    drag.held = not state.popup and panel:lockPointer() or nil
    state.holding = drag.held
  end

  -- a move past a limit counts for nothing, so the way back changes the number at once
  local step = (node.step and node.step > 0) and node.step or 1
  local number = clamp(drag.value + drag.steps * step, node.min or -math.huge, node.max or math.huge)
  drag.steps = (number - drag.value) / step
  number = snapNumber(node, number)

  if number ~= drag.shown then
    drag.shown = number
    node.onChange(formatNumber(number), true)
    panel:redraw()
  end
end

-- a move of the pointer: a drag of a scroll bar, of a field's selection or of a slider goes on; otherwise the element under it is hovered.
-- moveX is how far it moved to the right, also while it is held
local function handlePointerMove(panel, state, x, y, moveX, shift)
  local root = state.root
  state.pointerX, state.pointerY = x, y

  -- the inspector names the element under the pointer, which may be another now
  if vars.inspecting then
    panel:redraw()
  end

  -- the element whose bar is dragged may be gone since the press, or scroll no longer, when the view changed; the drag ends then
  local dragged = state.dragging and findById(root, state.dragging)
  dragged = dragged and (state.dragAcross and scrollableAcross or scrollable)(dragged) and dragged or nil
  state.dragging = dragged and state.dragging or nil

  if dragged then
    x, y = board.into(dragged, x, y)
    inside.dragThumb(state, dragged, (state.dragAcross and x or y) - state.grab, state.dragAcross)

    panel:redraw()
    return true
  end

  -- a gradient's stop follows the pointer
  if state.gradientDrag then
    local node = findById(root, state.gradientDrag.id)

    if node then
      inside.gradientMove(state, node, board.into(node, x, y))
      panel:redraw()
    end

    return true
  end

  -- a curve's point follows the pointer
  if state.curveDrag then
    local node = findById(root, state.curveDrag.id)

    if node then
      inside.curveMove(state, node, board.into(node, x, y))
      panel:redraw()
    end

    return true
  end

  local drag = state.numberDrag

  if drag then
    local node = findById(root, drag.id)

    if node then
      dragNumber(panel, state, drag, node, board.into(node, x, y) - board.into(node, x - moveX, y), shift)
    else
      -- the number is gone since the press, so its drag ends and gives the pointer and the keys back
      state.numberDrag = nil
      letPointerGo(panel, drag)
      inside.waitForKey(panel, state, false)
    end

    return true
  end

  if state.selecting then
    local node = findById(root, state.selecting)

    if node and state.editing == node.id then
      state.cursorPosition, state.cursorMoved = positionAt(node, state, board.into(node, x, y)), true
    end

    panel:redraw()
    return true
  end

  if state.sliding then
    local node = findById(root, state.sliding)

    if node then
      slide(state, node, board.into(node, x, y))
    end

    panel:redraw()
    return true
  end

  if state.boardDrag then
    return board.drag(panel, state, x, y)
  elseif state.roomDrag then
    return inside.rooms.drag(panel, state, x, y)
  end

  local roomy = inside.rooms.at(root, x, y)
  local flag = roomy and inside.strip.flagAt(roomy, x, y)
  state.overMark = flag and inside.strip.moves(roomy, flag.mark) or nil

  -- a press on an item of a list with onDrag, or on another element with onDrag, and a move of the drag threshold, drag what onDrag gives as
  -- the core's data; a pin's drag draws its wire to the pointer
  local itemDrag = state.itemDrag

  if itemDrag and math.abs(x - itemDrag.x) + math.abs(y - itemDrag.y) > (tonumber(ecs.setting.get("ecs.dragThreshold")) or 8) then
    local source = findById(root, itemDrag.element or itemDrag.list)
    state.itemDrag = nil
    local dataType, value = nil, nil

    if source and itemDrag.element then
      dataType, value = source.onDrag()
    elseif source and source.onDrag then
      dataType, value = source.onDrag(itemDrag.index)
    end

    -- a popup's elements drag as a panel's do, from the popup (OpenECS DESIGN 4.6)
    if dataType then
      state.pressed = nil

      if source.type == "pin" and source.layout.board then
        board.startWire(state, source, dataType, value)
      end

      panel:startDrag(dataType, value)
      return true
    end
  end

  inside.hoverBar(panel, state, x, y)
  local hover = find(root, x, y, interactive)
  local bar, across = barAt(root, x, y)
  local overBar = bar and bar.id or nil
  local onBoard = find(root, x, y, function(candidate)
    return candidate.type == "board"
  end)

  -- a board's arrow under the pointer lights, and a block shows where a drag from it makes one
  if board.hover(state, onBoard, x, y, hover ~= nil) then
    panel:redraw()
  end

  -- the bar under the pointer lights, as a button does
  if hover ~= state.hover or (hover and hover.type == "selector") or overBar ~= state.overBar or across ~= state.overAcross then
    state.hover, state.overBar, state.overAcross = hover, overBar, across
    panel:redraw()
  end

  return hover ~= nil or flag ~= nil
end

-- scrolls an element so that its thumb starts at a place along its height, or along its width across
function inside.dragThumb(state, scroll, start, across)
  local view, farthest = scrollSpan(scroll, across)
  local _, length = thumb(scroll, across)
  local travel = view - length

  if travel > 0 then
    scrollTo(state, scroll, (start - (across and scroll.layout.x or scroll.layout.y)) / travel * farthest, across)
  end
end

-- a press on a scroll bar grabs its thumb, or moves the thumb there first; at is where along the bar the press is
local function grabScrollbar(panel, state, scroll, at, across)
  local start, length = thumb(scroll, across)

  if at < start or at >= start + length then
    local first, view = across and scroll.layout.x or scroll.layout.y, (scrollSpan(scroll, across))
    start = clamp(at - length / 2, first, first + view - length)
    inside.dragThumb(state, scroll, start, across)
  end

  state.dragging, state.dragAcross, state.grab = scroll.id, across, at - start
  panel:redraw()
  return true
end

-- gives a list's onSelect an item that a press chose, and how: "toggle" with Ctrl, to add it to the chosen ones or take it out,
-- and "range" with Shift, with the items from the first chosen one to it, in the order shown
local function selectItem(list, index, how)
  local between = nil

  if how == "range" then
    local from = list.selected or index
    between = {}

    for other = from, index, from <= index and 1 or -1 do
      between[#between + 1] = other
    end
  end

  call(list.onSelect, index, how, between)
end

-- a press of the first button: a list's item under it is chosen and its list gets the keys, and the element under it is pressed and gets them
local function handlePointerDown(panel, state, event, x, y)
  local root = state.root
  -- a press with Ctrl, Shift or Alt changes the choice, so its click is no part of a double click
  state.pressModified = event.ctrl or event.shift or event.alt
  -- the press's place in a row of quick presses, as the system counts them, which makes a double click: not a timer of ui's own, so a test's
  -- clicks count alike on a slow computer
  state.pressClicks = event.clicks or 1
  local bar, across, at = barAt(root, x, y)

  if bar then
    return grabScrollbar(panel, state, bar, at, across)
  end

  local roomy = inside.rooms.at(root, x, y)

  if roomy and inside.rooms.press(panel, state, event, roomy, x, y) then
    if inside.dragsValue(state) then
      inside.waitForKey(panel, state, true)
    end

    return true
  end

  -- a press on a board chooses and moves its blocks, but on an element in a block, which takes it as elsewhere
  local onBoard = find(root, x, y, function(candidate)
    return candidate.type == "board"
  end)

  if onBoard and board.press(panel, state, event, onBoard, x, y) then
    return true
  end

  -- a press on a list's item chooses it, also one that is chosen already, so a tool that shows the choice elsewhere shows it again; the element under
  -- the pointer still gets the press. A tree's arrow and its marks keep the choice.
  local item = find(root, x, y, function(node)
    return isListItem(node) and not node.list.disabled
  end)
  local keeps = find(root, x, y, function(node)
    return node.keepsChoice == true
  end)

  -- a press in a field, on a slider or on another element of an item that has a drag of its own is the element's: it chooses the item alone, and
  -- does not drag it
  local node = find(root, x, y, interactive)
  local own = node and (TAKES_TYPING[node.type] or node.type == "slider" or node.type == "curve" or node.type == "gradient") or false
  local how = not own and (event.shift and "range" or event.ctrl and "toggle") or nil
  -- a plain press on one of several chosen items that drag keeps them chosen, so a drag carries them all, as a board's blocks; its release
  -- without a drag chooses it alone (DESIGN 5)
  local among = item and not how and item.list.onDrag and item.chosen and (item.list.chosenCount or 1) > 1

  if item and not keeps and not among and not (own and item.chosen) then
    selectItem(item.list, item.itemIndex, how)
  end

  state.itemDrag = item and not keeps and not own and item.list.onDrag and { list = item.list.id, index = item.itemIndex, x = x, y = y, alone = among or nil } or nil

  -- another element with onDrag, such as a board's pin, drags as an item does
  local source = not state.itemDrag and find(root, x, y, function(candidate)
    return candidate.onDrag ~= nil and not isList(candidate) and not candidate.disabled
  end)

  if source then
    state.itemDrag = { element = source.id, x = x, y = y }
  end

  if not node or not (TAKES_TYPING[node.type] or node.answers) then
    leaveField(panel, state)
  end

  -- the pressed element gets the keys, without a ring, so Tab goes on from it; a press on an item, or beside the items, gives the keys to its list
  local target = (node and not isListItem(node)) and node or item and item.list or node or find(root, x, y, chooses) or find(root, x, y, scrollable)
  state.pressed = node
  state.keyTarget, state.showRing, state.keyColumn = target and target.id, false, 0

  if node and node.isNumber and node.value ~= nil and state.editing ~= node.id then
    -- a press on a number that is not typed in waits: a drag sideways changes the number, and a release without one types in it
    leaveField(panel, state)
    state.numberDrag = { id = node.id, x = (board.into(node, x, y)), value = node.value, travel = 0, steps = 0, moved = false }
  elseif node and node.type == "field" then
    -- the press puts the cursor where it is, with Shift it selects up to there, and a drag selects
    local edited = state.editing == node.id
    local to = positionAt(node, state, board.into(node, x, y))
    startEditing(panel, state, node)
    state.anchor = (edited and event.shift) and (state.anchor or state.cursorPosition) or to
    state.cursorPosition, state.cursorMoved, state.selecting, state.typedAcross = to, nil, node.id, nil
  elseif node and node.type == "key" then
    startEditing(panel, state, node)
  elseif node and node.type == "slider" then
    -- a double click gives it its reset, and drags nothing
    if node.reset and (state.pressClicks or 1) >= 2 then
      setSlider(node, clamp(node.reset, node.min, node.max))
    else
      local slideX, slideY = board.into(node, x, y)
      state.sliding, state.slid, state.slideStart = node.id, nil, node.value
      state.slideHold = inside.sliderHold(node, slideX, slideY)
      slide(state, node, slideX, slideY)
    end
  elseif node and node.type == "curve" then
    local curveX, curveY = board.into(node, x, y)
    inside.curvePress(state, node, curveX, curveY, state.pressClicks or 1)
  elseif node and node.type == "gradient" then
    inside.gradientPress(state, node, (board.into(node, x, y)))
  end

  -- the next key press is the drag's, so Escape ends it also in a tool that binds Escape
  if inside.dragsValue(state) then
    inside.waitForKey(panel, state, true)
  end

  if node or item then
    panel:redraw()
  end

  return node ~= nil or item ~= nil
end

-- a release of the first button: a click is a press and a release on the same element
local function handlePointerUp(panel, state, x, y)
  local boardDrag, roomDrag = state.boardDrag, state.roomDrag
  state.boardDrag, state.wire = nil, nil

  if roomDrag then
    if roomDrag.mark then
      inside.waitForKey(panel, state, false)
    end

    state.roomDrag = nil
    inside.rooms.release(state, roomDrag)
    panel:redraw()
    return true
  end

  if boardDrag then
    board.release(state, boardDrag)
    panel:redraw()
    return true
  end

  if inside.dragsValue(state) then
    inside.waitForKey(panel, state, false)
  end

  local pressed = state.pressed
  local drag = state.numberDrag
  local slid = state.sliding and findById(state.root, state.sliding)
  -- a curve's drag gives the points that it ends on to onSubmit
  local curveDrag = state.curveDrag
  local curve = curveDrag and findById(state.root, curveDrag.id)
  state.curveDrag = nil

  if curve and curveDrag.moved then
    inside.curveGive(curve, curveDrag.points, false, true)
  end
  -- a gradient's drag gives the stops that it ends on, without the one dragged off the bar
  local gradientDrag = state.gradientDrag
  local ramp = gradientDrag and findById(state.root, gradientDrag.id)
  state.gradientDrag = nil

  if ramp and gradientDrag.moved then
    inside.gradientGive(ramp, inside.gradientKept(gradientDrag), false, true)

    if gradientDrag.off then
      call(ramp.onSelect, nil)
    end
  end
  -- a press on one of several chosen items that did not drag chooses it alone
  local unmoved = state.itemDrag
  state.pressed, state.dragging, state.sliding, state.selecting, state.numberDrag, state.itemDrag = nil, nil, nil, nil, nil, nil
  local node = find(state.root, x, y, interactive)
  local pressedList = unmoved and unmoved.alone and findById(state.root, unmoved.list)

  if pressedList then
    selectItem(pressedList, unmoved.index, nil)
    panel:redraw()
  end

  -- a drag gives its last number to onSubmit; a press that did not drag types in the number, with the cursor where it was pressed
  letPointerGo(panel, drag)
  local dragged = drag and findById(state.root, drag.id)

  -- a slider gives the value that its press ended on to onSubmit
  if slid and slid.type == "slider" then
    call(slid.onSubmit, state.slid or slid.value)
  end

  state.slid = nil

  if dragged and drag.moved then
    dragged.onSubmit(formatNumber(drag.shown or drag.value))
  elseif dragged then
    startEditing(panel, state, dragged)
    state.cursorPosition = positionAt(dragged, state, drag.x, dragged.layout.y)
  end

  if pressed and node and node.id == pressed.id and node.type == pressed.type and not TAKES_TYPING[node.type] and node.type ~= "slider" and node.type ~= "curve" and node.type ~= "gradient" then
    activate(panel, state, node, x, y, state.pressClicks)

    if state.pressModified then
      state.lastClick = nil
    else
      inside.openOnSecondClick(state, node, state.pressClicks)
    end
  end

  panel:redraw()
  return pressed ~= nil
end

-- a press of the right button on a list's item that is not chosen chooses it alone, so the menu that the release opens is about it, and gives its
-- list the keys, as the menu may run what a key does
local function handleMenuDown(panel, state, x, y)
  local item = find(state.root, x, y, isListItem)
  local list = item and item.list or find(state.root, x, y, chooses)

  if list and chooses(list) and state.keyTarget ~= list.id then
    leaveField(panel, state)
    state.keyTarget, state.showRing, state.keyColumn = list.id, false, 0
    panel:redraw()
  end

  local onBoard = not item and find(state.root, x, y, function(node)
    return node.type == "board"
  end)

  -- so does a press on a board's block
  if onBoard then
    local block = board.itemAt(onBoard, x, y)

    if block and not onBoard.layout.chosen[block] then
      call(onBoard.onSelect, block, nil, nil)
      panel:redraw()
      return true
    end
  end

  if item and not item.chosen then
    selectItem(item.list, item.itemIndex, nil)
    panel:redraw()
  end

  return item ~= nil
end

-- a release of the right button on a curve's point opens ui's menu of the point; elsewhere it gives the place to the innermost element under
-- it with onMenu, such as to open a menu there; a list gives its item under the place first, or nil beside its items
local function handleMenuUp(panel, state, x, y)
  if inside.curveMenu(panel, state, x, y) then
    return true
  end

  local node = find(state.root, x, y, function(node)
    return node.onMenu ~= nil or (isListItem(node) and node.list.onMenu ~= nil)
  end)

  if not node then
    return false
  end

  if node.onMenu == nil then
    node.list.onMenu(node.itemIndex, x, y)
  elseif isList(node) then
    node.onMenu(nil, x, y)
  elseif node.type == "board" then
    -- a board gives the block or the arrow under the place too, or nil beside them
    node.onMenu(x, y, board.itemAt(node, x, y))
  elseif node.type == "timeline" then
    -- a strip of time gives the mark whose flag is under the place, or nil
    local flag = inside.strip.flagAt(node, x, y)
    node.onMenu(x, y, flag and flag.mark.id)
  else
    node.onMenu(x, y)
  end

  return true
end

-- ends the scrolling of dragged data at an edge
function inside.stopEdge(state)
  if state.edgeTimer then
    state.edgeTimer:stop()
    state.edgeTimer, state.edgeDrag = nil, nil
  end
end

-- says why dragged data may not land where it is, by the pointer, as a tooltip, while the data is over that place (similar to Unreal's drag
-- notes); nil takes it away. It follows the pointer, so it shows again at each move
local function noteDrop(panel, state, text, x, y)
  if text == nil and state.dropNote == nil then
    return
  end

  hideTooltip(state)
  state.dropNote = text

  if text then
    local scale = state.scale
    state.tooltipShown = panel:showTooltip((x + 12) * scale, (y - 6) * scale, 24 * scale, text, nil)
    state.tooltipHost = state.tooltipShown and panel or nil
  end
end

-- the innermost element at a place that takes drops and has not let the data pass, and the one whose onDrop it is, itself or its list; where the
-- data lands on it: before or after an item, in its upper or its lower half, or its left or its right one in a list with columns, or for a tree
-- before it in its upper quarter, after it in its lower quarter and into it between; or before or after an element with dropBeside, by its
-- halves; then the place in the element's own units, which are a board's for a board and what its blocks hold, and the block there
local function landing(state, x, y, refused)
  local takes = nil
  local node = find(state.root, x, y, function(node)
    takes = node.onDrop and not refused[node] and node or isListItem(node) and node.list.onDrop and not refused[node.list] and node.list or nil
    return takes ~= nil
  end)

  if not node then
    return nil
  end

  local block = node.type == "board" and board.blockAt(node, x, y) or nil
  x, y = board.into(node, x, y)
  local box = node.layout
  local part = box.height > 0 and (y - box.y) / box.height or 0.5
  local where = nil

  if takes ~= node then
    -- the items of a list with columns stand beside each other
    if node.list.tiled then
      part = box.width > 0 and (x - box.x) / box.width or 0.5
    end

    where = part < 0.5 and "before" or "after"

    if node.list.dropInto then
      where = part < 0.25 and "before" or part >= 0.75 and "after" or "into"
    end
  elseif node.dropBeside and not isList(node) and node.type ~= "board" then
    where = part < 0.5 and "before" or "after"
  end

  return node, takes, where, x, y, block
end

-- how near an edge of an element that scrolls dragged data scrolls it, in layout units; how far it scrolls at most in a second, right at the edge;
-- and how often in a second
local DRAG_EDGE, DRAG_SPEED, DRAG_STEPS = 24, 720, 60

-- the innermost element that data dragged to a place scrolls, since the place is near one of its edges with more beyond it; how fast, from -1 to
-- 1, faster the nearer the edge; and whether across
local function edgeAt(state, x, y)
  local speed, across = 0, false

  local function look(node, sideways)
    local view, travel, offset = scrollSpan(node, sideways)
    local pointX, pointY = board.into(node, x, y)
    local at = sideways and pointX - node.layout.x or pointY - node.layout.y
    local edge = math.min(DRAG_EDGE, view / 4)

    if at < edge and offset > 0 then
      speed, across = at / edge - 1, sideways
    elseif at > view - edge and offset < travel then
      speed, across = 1 - (view - at) / edge, sideways
    end

    return speed ~= 0
  end

  local node = find(state.root, x, y, function(node)
    return scrollable(node) and look(node, false) or scrollableAcross(node) and look(node, true)
  end)

  return node, speed, across
end

local handleDrop

-- while dragged data rests near an edge of an element that scrolls, the element scrolls that way, so data goes to what was out of view; what is
-- under it changes, so the drop is asked again each time. It ends where nothing is beyond the edge, and when the data goes on
local function followEdge(panel, state, x, y, event)
  if event.type ~= "dragOver" or not edgeAt(state, x, y) then
    inside.stopEdge(state)
    return
  end

  local function scroll()
    local drag = state.edgeDrag
    handleDrop(panel, state, drag.x, drag.y, drag.event)
    local node, speed, across = edgeAt(state, drag.x, drag.y)

    if node and state.edgeTimer then
      local offsets = across and state.across or state.scroll
      scrollTo(state, node, (offsets[node.id] or 0) + speed * DRAG_SPEED / DRAG_STEPS, across)
      panel:redraw()
    end
  end

  state.edgeDrag = { x = x, y = y, event = event }
  -- each step is as an event of the panel's: at the panel's scale, and with the panel for what onDragOver calls (DESIGN 5)
  state.edgeTimer = state.edgeTimer or ecs.timer.start(1 / DRAG_STEPS, true, function()
    vars.surfaceScale = state.scale
    context.within(panel, scroll)
  end)
end

-- data dropped on the panel goes to the innermost element under it that takes it, with what landing gives; a list gives its item under the place,
-- or nil beside its items. The element's onDragOver, with what onDrop would get, refuses the landing with false, or gives an item another place.
-- While data is dragged over the panel, the same element keeps the mark of where it would land, which paint draws, until the data leaves
function handleDrop(panel, state, x, y, event)
  local pointerX, pointerY = x, y
  followEdge(panel, state, x, y, event)

  -- a pin's wire follows the pointer over its panel
  if state.wire and event.type ~= "drop" then
    state.wire.x, state.wire.y = event.type == "dragOver" and x or nil, y
    panel:redraw()
  end

  -- the tool's answer: nil or true takes the landing as it is; false refuses it, with why after it if it says, and without why lets the data pass to
  -- the element around, as a row in a section does with what is not its kind; and an item, or an element with dropBeside, takes another place
  local node, takes, where, block = nil, nil, nil, nil
  local answer = false ---@type boolean|string|nil
  local why = nil
  local refused = {}

  while event.type ~= "dragLeave" and answer == false and why == nil do
    node, takes, where, x, y, block = landing(state, pointerX, pointerY, refused)

    if not node or not takes then
      break
    end

    if not takes.onDragOver then
      answer = nil
    elseif isList(takes) then
      answer, why = takes.onDragOver(takes ~= node and node.itemIndex or nil, where, event.dataType, event.value)
    else
      answer, why = takes.onDragOver(event.dataType, event.value, x, y, where or block)
    end

    refused[takes] = true
  end

  ecs.check(answer == nil or answer == true or answer == false or answer == "before" or answer == "after" or answer == "into",
    "onDragOver gives nothing, true, false, \"before\", \"after\" or \"into\".")
  ecs.check(why == nil or (answer == false and type(why) == "string"), "onDragOver gives why only after false, as a text.")
  noteDrop(panel, state, event.type == "dragOver" and answer == false and why ~= "" and why or nil, pointerX, pointerY)

  if answer == false then
    node = nil
  elseif where and type(answer) == "string" then
    where = answer
  end

  if event.type ~= "drop" then
    local mark = state.dropMark
    local shown = where or "into"

    if mark == nil and node or mark ~= nil and (node == nil or mark.id ~= node.id or mark.where ~= shown) then
      state.dropMark = node and { id = node.id, where = shown } or nil
      panel:redraw()
    end

    return node ~= nil
  end

  if not node or not takes then
    return false
  elseif isList(takes) then
    takes.onDrop(takes ~= node and node.itemIndex or nil, where, event.dataType, event.value)
  else
    takes.onDrop(event.dataType, event.value, x, y, where or block)
  end

  return true
end

shared.hideTooltip, shared.followTooltip, shared.inspected, shared.paintInspector = hideTooltip, followTooltip, inspected, paintInspector
shared.handlePointerMove, shared.handlePointerDown, shared.handlePointerUp = handlePointerMove, handlePointerDown, handlePointerUp
shared.handleMenuDown, shared.handleMenuUp, shared.handleDrop = handleMenuDown, handleMenuUp, handleDrop
