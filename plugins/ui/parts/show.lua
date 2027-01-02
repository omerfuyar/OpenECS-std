-- ui's events, ids, anchored lists, the show, and the services of ui's panels (DESIGN 5).

local shared = require("parts.shared")
local vars = shared.vars

local ecs, clearTable, drawn, draw, size = shared.ecs, shared.clearTable, shared.drawn, shared.draw, shared.size
local readSizes, styles, TAKES_TYPING, panels = shared.readSizes, shared.styles, shared.TAKES_TYPING, shared.panels
local panelState, board, onGpu, inside, changedAreas = shared.panelState, shared.board, shared.onGpu, shared.inside, shared.changedAreas
local movedAreas, movedScroll, reportChanged, replay = shared.movedAreas, shared.movedScroll, shared.reportChanged, shared.replay
local clamp, shallowCopy, spare, elements, measure = shared.clamp, shared.shallowCopy, shared.spare, shared.elements, shared.measure
local listKept, rowHeight, rowOf, itemSpan, arrange = shared.listKept, shared.rowHeight, shared.rowOf, shared.itemSpan, shared.arrange
local cursorRect, paint, find, interactive, scrollable = shared.cursorRect, shared.paint, shared.find, shared.interactive, shared.scrollable
local isList, findById, findAround, firstWhere = shared.isList, shared.findById, shared.findAround, shared.firstWhere
local stopEditing, leaveField = shared.stopEditing, shared.leaveField
local startEditing, revealItem, handleTyping = shared.startEditing, shared.revealItem, shared.handleTyping
local openDropdown, openColorPicker = shared.openDropdown, shared.openColorPicker
local scrollIntoView, rowParts, keyList, handleKeyDown = shared.scrollIntoView, shared.rowParts, shared.keyList, shared.handleKeyDown
local scrollableAcross, scrollTo, viewHeightOf = shared.scrollableAcross, shared.scrollTo, shared.viewHeightOf
local hideTooltip, followTooltip, inspected = shared.hideTooltip, shared.followTooltip, shared.inspected
local paintInspector, handlePointerMove, handlePointerDown = shared.paintInspector, shared.handlePointerMove, shared.handlePointerDown
local handlePointerUp, handleMenuDown, handleMenuUp = shared.handlePointerUp, shared.handleMenuDown, shared.handleMenuUp
local handleDrop, context, isOpen = shared.handleDrop, shared.context, shared.isOpen

-- reads the sizes and the fonts again once a setting changed
local function readSettings()
  if vars.settingsChanged then
    vars.settingsChanged = false
    vars.fonts, vars.measured, vars.measuredCount, vars.wrapped, vars.wrappedCount = {}, {}, 0, {}, 0
    vars.textSizeSetting = nil
    readSizes()
  end
end

-- keeps whether a button is held in a panel, also for a press that the panel takes before ui: a strip of time keeps its zoom until the release
local function hold(state, event)
  if event.type == "pointerDown" or event.type == "pointerUp" then
    state.held = event.type == "pointerDown" or nil
  end
end

-- handles a panel's event: calls the callbacks of the elements it reaches
local function handleEventIn(panel, event)
  local state = panelState(panel)
  hold(state, event)

  if not state.root then
    return false
  end

  vars.surfaceScale = state.scale

  -- a tooltip goes when anything but a move happens, such as the pointer leaving the panel, and follows the pointer onto other elements
  if event.type == "pointerMove" then
    followTooltip(panel, state, (event.x or 0) / state.scale, (event.y or 0) / state.scale)
  else
    hideTooltip(state)
  end

  -- the key presses of a drag are its own: Escape ends it, and another does nothing
  if event.type == "keyDown" and inside.dragsValue(state) then
    if event.key ~= "Escape" then
      inside.waitForKey(panel, state, true)
      return true
    elseif inside.cancelDrag(panel, state) then
      return true
    end
  end

  -- Tab leaves a field too, and a key element, which takes it with Ctrl, Alt or Super as any other key
  local typed = event.type == "text" or event.type == "keyDown" or event.type == "keyUp"

  if state.editing and typed and event.type == "keyDown" and event.key == "Tab" then
    local edited = findById(state.root, state.editing)
    typed = edited ~= nil and edited.type == "key" and (event.ctrl or event.alt or event.super)
  end

  if state.editing and typed then
    return handleTyping(panel, state, event)
  end

  if event.type == "keyDown" then
    return handleKeyDown(panel, state, event)
  end

  -- pointer positions come in surface pixels, and the layout is in layout units
  local x, y = (event.x or 0) / state.scale, (event.y or 0) / state.scale

  if event.type == "pointerMove" then
    return inside.cursor(panel, state, handlePointerMove(panel, state, x, y, (event.moveX or 0) / state.scale, event.shift))
  elseif event.type == "pointerDown" and event.button == 1 then
    return inside.cursor(panel, state, handlePointerDown(panel, state, event, x, y))
  elseif event.type == "pointerUp" and event.button == 1 then
    return inside.cursor(panel, state, handlePointerUp(panel, state, x, y))
  elseif event.type == "pointerDown" and event.button == 3 then
    return handleMenuDown(panel, state, x, y)
  elseif event.type == "pointerUp" and event.button == 3 then
    return handleMenuUp(panel, state, x, y)
  elseif event.type == "drop" or event.type == "dragOver" or event.type == "dragLeave" then
    return handleDrop(panel, state, x, y, event)
  elseif event.type == "pointerDown" and event.button == 2 then
    -- the middle button moves a board's view, a strip of time's and a canvas's
    local node = find(state.root, x, y, function(node)
      return node.type == "board" or inside.rooms.TYPES[node.type] ~= nil
    end)

    if node and node.type ~= "board" then
      return inside.rooms.pan(panel, state, node, x, y)
    end

    return node ~= nil and board.pan(panel, state, node, x, y)
  elseif event.type == "pointerUp" and event.button == 2 then
    local panned = state.boardDrag ~= nil or state.roomDrag ~= nil
    state.boardDrag, state.roomDrag = nil, nil
    return panned
  elseif event.type == "wheel" then
    -- the wheel scrolls the innermost scroll element under the pointer, or zooms the board; across, as Shift turns it, it moves a board's
    -- view sideways, or a scroll element that scrolls sideways, and passes the others by; over tabs, both ways choose another one, and over a
    -- strip of time both move along it; a canvas zooms as a board does
    local across, down = event.scrollX or 0, event.scrollY or 0
    local tabs = find(state.root, x, y, function(node)
      return node.look == "tabs" and interactive(node)
    end)

    if tabs then
      inside.turnTabs(state, tabs, across - down)
      panel:redraw()
      return true
    end

    state.tabTurn = nil
    local roomy = inside.rooms.at(state.root, x, y)

    if roomy then
      return inside.rooms.wheel(panel, state, roomy, event, x, y)
    end

    local scroll = down ~= 0 and find(state.root, x, y, function(node)
      return scrollable(node) or node.type == "board"
    end)

    if scroll and scroll.type == "board" then
      return board.zoom(panel, scroll, x, y, down)
    end

    -- a swipe on a touchpad may go down and across at once
    local aside = across ~= 0 and find(state.root, x, y, function(node)
      return scrollableAcross(node) or node.type == "board"
    end)

    if aside and aside.type == "board" then
      return board.slide(panel, aside, across * size.wheelStep)
    elseif aside then
      scrollTo(state, aside, (state.across[aside.id] or 0) + across * size.wheelStep, true)
    end

    if scroll then
      scrollTo(state, scroll, (state.scroll[scroll.id] or 0) - down * size.wheelStep)
    end

    if scroll or aside then
      panel:redraw()
      return true
    end
  elseif event.type == "pointerUnlocked" and state.holding then
    -- the pointer that a number's drag held is free again; when the core took it, such as for a key after the prefix, the drag goes on with it
    state.holding = nil

    if state.numberDrag then
      state.numberDrag.held = nil
    end

    return true
  elseif event.type == "pointerLeave" then
    -- the pointer left the panel: no element is under it, and its tooltip went above
    state.pointerX, state.pointerY, state.overMark = nil, nil, nil
    inside.hoverBar(panel, state)

    local lit = board.hover(state, nil)

    if state.hover or state.overBar or lit then
      state.hover, state.overBar, state.overAcross = nil, nil, nil
      panel:redraw()
    end

    return true
  elseif event.type == "unfocused" or event.type == "hidden" then
    leaveField(panel, state)
    -- a click in another panel comes between, so the next click here is a first one, not the second of a double click
    state.lastClick = nil

    if event.type == "hidden" then
      inside.stopEdge(state)
    end
  end

  return false
end

-- the callbacks run in the panel's context, so a component's callback calls ui.redraw and ui.panel (DESIGN 5)
local function handleEvent(panel, event)
  return context.within(panel, handleEventIn, panel, event)
end

-- services -------------------------------------------------------------------

local services = {}

-- gives each element without an id one from its parent's id and its place, so it stays the same from one draw to the next. An id that two
-- elements have is a misuse: clicks and keys would reach only the first. An element is shown once: one that a show had already, or that a
-- show recycled, is a misuse. It walks the tree with a stack, without recursion, which LuaJIT's traces would unroll
local assignIds

do
  local pending = {}

  function assignIds(root, seen)
    root.id = root.id or "root"
    pending[1] = root
    local count = 1

    while count > 0 do
      local node = pending[count]
      pending[count] = nil
      count -= 1

      if node.shown or node.type == nil then
        ecs.check(false, "An element is shown once, and lives until its panel's next show: a panel makes its elements again at each draw, and keeps none.")
      end

      node.shown = true
      local id = node.id

      if seen[id] then
        ecs.check(false, "Two elements of a panel have the id '" .. tostring(id) .. "'. Give each its own id.")
      end

      seen[id] = true
      local children = node.children

      -- the last child is pushed first, so the first is taken first, as a walk in order takes them
      if children then
        for i = #children, 1, -1 do
          local child = children[i]
          child.id = child.id or inside.placeId(id, child.place or i)
          count += 1
          pending[count] = child
        end
      end
    end
  end

  -- a section's body that is a function gets its ids when the show builds it (inside.prepare)
  inside.assignIds = assignIds
end

-- A list with anchor keeps its place when its items change, as a browser's scroll anchoring does: at its anchor's edge, "start" or
-- "end", it stays there, so new items there show, and anywhere else the item at the top of its view stays where it was. A scroll of
-- the user's since the last show wins. Whether a list moved, so the panel is arranged again
function inside.anchorLists(state)
  state.anchors = state.anchors or {}
  local moved = false

  for list in pairs(state.anchored) do
    local was, layout = state.anchors[list.id], list.layout
    local farthest = math.max(0, (layout.contentHeight or 0) - layout.height)

    if was and was.offset == layout.offset and not was.atEdge then
      local item = was.item and findById(list, was.item)
      local offset = item and clamp(layout.offset + item.layout.y - was.y, 0, farthest) or layout.offset

      if offset ~= layout.offset then
        state.scroll[list.id], moved = offset, true
      end
    elseif was and was.offset == layout.offset and was.atEdge and list.anchor == "end" and layout.offset ~= farthest then
      state.scroll[list.id], moved = farthest, true
    end
  end

  return moved
end

-- the innermost element that scrolls around an element; on a board, a scroll element around the board is not measured as what is on it
local function scrollAround(root, node)
  return findAround(root, node.id, function(candidate)
    return (scrollable(candidate) or scrollableAcross(candidate)) and candidate.layout.board == node.layout.board
  end, nil)
end

-- scrolls a scroll element, if there is one, so that a rectangle in it shows. Whether it moved, so the panel is arranged again
local function follow(state, scroll, rect)
  if not scroll or not (scrollable(scroll) or scrollableAcross(scroll)) then
    return false
  end

  local offset, across = scroll.layout.offset, scroll.layout.across
  scrollIntoView(state, scroll, { layout = rect })
  scroll.layout.offset, scroll.layout.across = state.scroll[scroll.id], across and state.across[scroll.id]
  return scroll.layout.offset ~= offset or scroll.layout.across ~= across
end

-- The question of a key element (inside.placeQuestion) shows whole when it comes, also below the last row of a view, and with it what holds it, such
-- as an item with a note below its row, if that has room. Whether something scrolled for it, so the panel is arranged again
function inside.followQuestion(state, root)
  local asked = state.asked

  if not asked or asked.followed then
    return false
  end

  local question = findById(root, asked.id .. ":question")
  local scroll = question and scrollAround(root, question)

  if not question or not scroll then
    return false
  end

  asked.followed = true
  local holder = findAround(root, question.id, function()
    return true
  end, nil)
  local whole = holder ~= scroll and holder.layout.height <= viewHeightOf(scroll)
  return follow(state, scroll, (whole and holder or question).layout)
end

-- An edited field that wraps scrolls to its cursor after a key or a drag moved it, and so does the scroll element around the field, which may
-- show a part of the field only. Whether one of them scrolled, so the panel is arranged again
function inside.followCursor(state, root)
  local field = state.cursorMoved and findById(root, state.editing)
  state.cursorMoved = nil

  if not (field and field.wrap) then
    return false
  end

  -- the cursor's line, with the room that a field has above its first line and below its last, and beside its text; the field's own scroll moves
  -- it, so it is found again for the scroll around the field
  local function line()
    local cursor = cursorRect(field, state)
    return { x = cursor.x - size.paddingX, y = cursor.y - size.paddingY, width = cursor.width + 2 * size.paddingX, height = cursor.height + 2 * size.paddingY }
  end

  local moved = follow(state, field, line())
  return follow(state, scrollAround(root, field), line()) or moved
end

-- what each list with anchor shows after a show: its offset, whether it is at its anchor's edge, and the item at the top of its view
function inside.keepAnchors(state)
  for list in pairs(state.anchored) do
    local layout = list.layout
    local farthest = math.max(0, (layout.contentHeight or 0) - layout.height)
    local atEdge = list.anchor == "end" and layout.offset >= farthest - 0.5 or list.anchor == "start" and layout.offset <= 0.5
    local top, topIndex

    for index, item in pairs(list.items) do
      if item.layout.y + item.layout.height > layout.y and (not topIndex or index < topIndex) then
        top, topIndex = item, index
      end
    end

    state.anchors[list.id] = { offset = layout.offset, atEdge = atEdge, item = top and top.id, index = topIndex, y = top and top.layout.y }
  end
end

-- the item that a list with anchor keeps in place, while it is scrolled away from its anchor's edge and the user did not scroll it since
function services.anchored(panel, id)
  local state = panelState(panel)
  local was = state.anchors and state.anchors[id]

  if was and not was.atEdge and was.item and (state.scroll[id] or 0) == was.offset then
    return was.item
  end
end

-- the item that ui.anchored named is the list's item of a number now, as items came or went before it: the list's offset and the
-- heights it keeps move with it, so a long list builds the items around it, which ui.range gives
function services.anchorMoved(panel, id, index)
  local state = panelState(panel)
  local was = state.anchors and state.anchors[id]

  if not services.anchored(panel, id) or type(index) ~= "number" or index < 1 or index == was.index then
    return
  end

  local kept = listKept(state, id)
  local shift = index - was.index
  local before = itemSpan(kept, was.index, 0)
  local heights = kept.heights
  shared.forgetHeights(kept)

  -- in a list with columns, other items stand beside each other now, but for a move of whole rows
  for row, height in pairs(shift % kept.columns == 0 and heights or {}) do
    local to = row + shift / kept.columns

    if to >= 1 then
      kept.heights[to], kept.known, kept.total = height, kept.known + 1, kept.total + height
    end
  end

  state.scroll[id] = math.max(0, was.offset + itemSpan(kept, index, 0) - before)
  was.offset, was.index = state.scroll[id], index
end

-- keeps the offset of each element that scrolls as the layout kept it, from 0 to as far as its content goes, and the height of each list's view
local function keepScrollOffsets(node, state)
  if node.layout.contentHeight then
    state.scroll[node.id] = node.layout.offset
  end

  if node.layout.contentWidth then
    state.across[node.id] = node.layout.across
  end

  -- a scroll element on a board moves where the board's view puts it, so its pixels are not moved as it scrolls
  if node.type == "scroll" and not node.layout.board then
    state.scrolls[node.id] = node.layout
  end

  if node.items then
    listKept(state, node.id).view = node.layout.height
  end

  for _, child in ipairs(node.children or {}) do
    keepScrollOffsets(child, state)
  end
end

-- what a show paints: the background, the elements, and the inspector over them
function inside.show(root, surface, state, width, height)
  draw.fill(surface, 0, 0, width, height, "panel")
  vars.behind = "panel"
  paint(root, surface, state)

  if vars.inspecting then
    paintInspector(surface, state, width, height)
  end
end

-- gives the field of a tree's node that starts to be renamed the keys, once its row is built; a row out of view is scrolled to first. The tree
-- has the keys again after
function inside.startRenaming(panel, tree, first, last)
  local state = panelState(panel)
  local field = tree.renaming and tree.renaming.field
  state.renaming = state.renaming or {}
  local was = state.renaming[tree.id]

  if field == was then
    return
  elseif was and state.keyTarget == was then
    state.keyTarget = tree.id
  end

  if field and (tree.renaming.index < first or tree.renaming.index > last) then
    services.reveal(panel, tree.id, tree.renaming.node)
    panel:redraw()
  else
    state.renaming[tree.id], state.editAtShow = field, field or state.editAtShow
  end
end

-- builds the rows in view, which ui.range gives for the panel, of each tree that waits for them, in the scope that it was made in: the trees of a
-- panel's view before its show, and those of a section's body once the show built it (inside.prepare)
function inside.fillTrees(panel)
  for _, tree in ipairs(spare.trees) do
    local first, last = services.range(panel, tree.id, tree.count)
    local prefix = vars.prefix
    vars.prefix = tree.prefix
    tree.fill(first, last)
    vars.prefix = prefix
    inside.startRenaming(panel, tree, first, last)
  end

  clearTable(spare.trees)
end

-- lays out the elements in the panel's surface and draws them; call it from the panel's draw
function services.show(panel, surface, root)
  local state = panelState(panel)

  -- what the callbacks of described elements got and no one took is forgotten, so each draw takes only what came since the last: their
  -- macros took it while they described, before the show
  if next(state.taken) then
    state.taken = {}
  end

  -- a popup's elements are inside its background and its border, which its host chose: overlay and frame unless it gave others, as ui's
  -- other popups have, and none for false
  if state.popup then
    local look = state.popup
    local background, border = look.background, look.border
    background = background == nil and "overlay" or background or nil
    border = border == nil and "frame" or border or nil
    root = elements.column({ background = background, border = border, grow = 1 }, { root })
  end

  -- a panel's number finds it once its handle may be gone, for isOpen
  if not state.popup then
    state.id = panel.id
  end

  local width, height = surface.width / surface.scale, surface.height / surface.scale
  state.scale, state.height = surface.scale, height
  vars.surfaceScale = surface.scale

  readSettings()

  inside.fillTrees(panel)
  vars.showCount += 1
  state.ids = state.ids or {}
  clearTable(state.ids)
  assignIds(root, state.ids)

  -- a section's body builds in the panel's context, as its view does
  local host = vars.host
  vars.host = panel
  inside.prepare(root, state, panel)
  vars.host = host
  inside.placeQuestion(root, state, panel)
  state.anchored = state.anchored or {}
  clearTable(state.anchored)
  measure(root, state, width)
  arrange(root, 0, 0, width, height, state)

  -- a list with anchor keeps its place among items that came or went, and the cursor of an edited field and a key element's question show, so they
  -- are placed again there
  local anchored, followed, asked = inside.anchorLists(state), inside.followCursor(state, root), inside.followQuestion(state, root)

  if anchored or followed or asked then
    arrange(root, 0, 0, width, height, state)
  end

  inside.keepAnchors(state)
  state.scrolls = {}
  keepScrollOffsets(root, state)

  -- a long list whose built items do not reach the edges of its view, as items were shorter than the list guessed, is built again, and so is one
  -- with other columns than at its last show
  for _, list in ipairs(state.longLists or {}) do
    local top, bottom = list.items[list.first], list.items[list.last]
    local box = list.layout

    if top and bottom and (list.tiled and box.tiles.changed or (list.first > 1 and top.layout.y > box.y) or (list.last < list.count and bottom.layout.y + bottom.layout.height < box.y + box.height)) then
      panel:redraw()
    end
  end

  state.longLists = nil

  -- an item that ui.revealItem scrolled to by its list's kept heights shows now, so it is scrolled to where it really is
  for id, index in pairs(state.revealed) do
    local list = findById(root, id)
    local item = list and list.items and list.items[index]

    if item or not list or index > (list.count or 0) then
      state.revealed[id] = nil
    end

    if item then
      local offset = state.scroll[id]
      scrollIntoView(state, list, item)

      if state.scroll[id] ~= offset then
        panel:redraw()
      end
    end
  end

  -- a popup has no grip, so only a panel tells the core where its controls are
  if not state.popup then
    inside.reportControls(panel, state, root, surface.scale, interactive)
  end

  -- the element under the pointer and the pressed element are found again in the new layout
  state.hover = state.hover and state.pointerX and find(root, state.pointerX, state.pointerY, interactive) or nil
  local pressed = state.pressed ---@type table?
  state.pressed = pressed and findById(root, pressed.id) or nil
  local previous = state.root
  state.root = root

  -- what is under a pointer that rests changes with the show too, as when the graph scrolled, or has fewer bars; the drag of another element reads none
  if state.graphBar then
    context.within(panel, inside.hoverRested, panel, state)
  end

  -- a key element that waits for a key and is gone waits no more, so the next key is the tool's again, and its question goes with it
  local waited = previous and state.editing and not state.ids[state.editing] and findById(previous, state.editing)

  if waited and waited.type == "key" then
    stopEditing(panel, state)
  end

  -- the keys of an element that is gone stay with the list that held it, as of a field in one of its items once a name was typed there
  if previous and state.keyTarget and not state.ids[state.keyTarget] then
    local list = findAround(previous, state.keyTarget, isList, nil)
    state.keyTarget = list and state.ids[list.id] and list.id or state.keyTarget
  end

  -- a dropdown's open choices close when the dropdown moves or goes, so they never hang where it was (openDropdown)
  local dropdown = state.dropdown
  if dropdown then
    local now = findById(root, dropdown.id)
    local anchor = now and board.anchor(now, state.scale)
    local was = dropdown.anchor

    if not anchor or math.abs(anchor.x - was.x) > 0.5 or math.abs(anchor.y - was.y) > 0.5 or math.abs(anchor.height - was.height) > 0.5 then
      state.dropdown = nil
      dropdown.popup:close()
    end
  end

  -- the part of the chosen item that Left and Right reached in the list that has the keys, which shows the ring; the column is kept as the
  -- choice moves, and an item with fewer parts shows it on its last
  local keyed = (state.keyColumn or 0) > 0 and keyList(state)
  local parts = keyed and keyed.id == state.keyTarget and rowParts(keyed, {})
  local part = parts and parts[math.min(state.keyColumn, #parts)]
  state.keyPart = part and part.id

  -- an element that ui.edit named before it was shown gets the keys now, or never
  if state.editAtShow then
    local id = state.editAtShow
    services.edit(panel, id)
    state.editAtShow = nil
  end

  -- the show is recorded, then drawn: all of it on a new surface, else only the rectangles around what changed since the last show
  local last, lastCount, lastClips = state.calls, state.callCount, state.clips
  vars.recording, vars.recorded, vars.recordClip = state.spare or {}, 0, nil
  inside.clips, inside.clipped, inside.stack.top = state.spareClips or {}, 0, 0
  state.calls, state.spare, state.clips, state.spareClips = nil, nil, nil, nil

  local ok, message = pcall(inside.show, root, surface, state, width, height)

  local calls, count, clips = vars.recording, vars.recorded, inside.clips
  vars.recording, vars.recorded, vars.recordClip, vars.recordScroll, inside.clips, inside.clipped = nil, 0, nil, nil, nil, 0
  clearTable(inside.stack)
  inside.stack.top = 0

  if not ok then
    error(message, 0)
  end

  -- a scroll element that only scrolled moves its pixels, and the rest of the surface is compared as usual
  local moved, shift, box = movedScroll(state.shownScrolls, state.scrolls, surface.scale)
  local rects = surface.kept and last and moved and movedAreas(last, lastCount, calls, count, moved, shift, box)
  local areas = surface.kept and last and not rects and changedAreas(last, lastCount, calls, count)

  -- on the GPU, the images that the show draws keep their textures, and those that it no longer draws let them go (onGpu.keep)
  onGpu.shown = surface.type == "gpu" and {} or nil

  if not surface.kept or not last then
    replay(surface, calls, count, nil)
  elseif rects and box then
    drawn.move(surface, box[1], box[2], box[3] - box[1], box[4] - box[2], 0, -shift)
    local left, top, right, bottom = box[1], box[2], box[3], box[4]

    for _, rect in ipairs(rects) do
      replay(surface, calls, count, rect)
      left, top, right, bottom = math.min(left, rect[1]), math.min(top, rect[2]), math.max(right, rect[3]), math.max(bottom, rect[4])
    end

    reportChanged(surface, left, top, right, bottom)
  elseif areas then
    for _, area in ipairs(areas) do
      replay(surface, calls, count, area)
      reportChanged(surface, area[1], area[2], area[3], area[4])
    end
  else
    surface:changed(0, 0, 0, 0)
  end

  if onGpu.shown then
    local shown = onGpu.shown
    onGpu.shown = nil
    onGpu.keep(state.textures, shown)
    state.textures = shown
  end

  -- the last show's calls are compared with the next's, and the tables of the one before are reused for the next
  state.calls, state.callCount, state.spare, state.shownScrolls = calls, count, last, state.scrolls
  state.clips, state.spareClips = clips, lastClips

  -- the tables that this show had no call for let go of what an earlier show put in them, such as an image
  for i = count + 1, #calls do
    if calls[i].name == nil then
      break
    end

    clearTable(calls[i])
  end

  -- an input method shows its candidates at the edited field's cursor
  local edited = state.editing and findById(root, state.editing)

  if edited and edited.type == "field" then
    local rect, scale = cursorRect(edited, state), surface.scale
    local zoom = edited.layout.board and edited.layout.board.layout.view.zoom or 1
    local x, y = board.toPanel(edited, rect.x, rect.y)
    panel:setTextInput(true, x * scale, y * scale, rect.width * zoom * scale, rect.height * zoom * scale)
  end

  -- the elements of the show before are no one's now, so new elements are made from their tables
  if previous then
    spare.recycle(previous)
  end

  -- the components that this show's build did not ask for are no longer shown, so their states go
  context.sweep(state)
end

-- a setting may change a size or a font, so the next show reads them again
ecs.event.subscribe("ecs.settingChanged", function()
  vars.settingsChanged = true
end)

-- gives copies of ui's own styles, so a plugin that changes one changes only its own
function services.styles()
  local copies = {}

  for name, style in pairs(styles) do
    copies[name] = shallowCopy(style)
  end

  return copies
end

-- how large a text with a textScale is, for a panel that draws its text itself
function services.textSize(textScale)
  ecs.check(textScale > 0, "A textScale is more than 0.")
  readSettings()
  return shared.scaledSize(textScale)
end

-- turns the inspector on or off, for every panel that ui shows
function services.inspect()
  vars.inspecting = not vars.inspecting

  for panel, state in pairs(panels) do
    if isOpen(panel, state) then
      panel:redraw()
    end
  end
end

-- the element under the pointer in a panel, as the inspector names it, or nil
function services.inspected(panel)
  local node = inspected(panelState(panel))

  if not node then
    return nil
  end

  local box = node.layout
  return { type = node.type, id = node.id, x = box.x, y = box.y, width = box.width, height = box.height }
end

-- the sections of a panel that ui keeps closed, by id, which a panel that does not use ui.panelType saves and gives back itself (DESIGN 5)
function services.folds(panel)
  return panelState(panel).folds
end

function services.setFolds(panel, folds)
  panelState(panel).folds = type(folds) == "table" and folds or {}
  panel:redraw()
end

-- forgets a panel's state; call it from the panel's destroy
function services.forget(panel)
  -- the core closes a closing panel's tooltip, so its timer only stops
  if panels[panel] and panels[panel].tooltipTimer then
    panels[panel].tooltipTimer:stop()
  end

  if panels[panel] then
    inside.stopEdge(panels[panel])
  end

  -- the textures of the images that only this panel showed are freed, and its components' states go
  if panels[panel] then
    onGpu.keep(panels[panel].textures, nil)
    context.unmountAll(panels[panel])
  end

  panels[panel] = nil
end

-- opens a popup below an anchor of a panel, as a panel's openPopup does, that shows elements as a panel of ui.panelType does: its draw shows
-- what desc.view gives, its event gives each event to ui first and desc.event the events ui did not take, and desc.closed runs when it closes,
-- after ui forgets it. It is a menu, so it takes the keys while it is the newest, Escape closes it, and a press outside it too; desc.edit
-- names the element that gets the keys at its first show, such as a field, which then takes typed text (5). The popup is the host of its
-- elements, in place of a panel: ui's functions that take a panel take it as popupEdit, popupTake and the others do
function services.popup(panel, desc)
  ecs.check(type(desc) == "table" and type(desc.view) == "function", "ui.popup needs view, a function that gives the popup's elements.")
  local popup, message
  popup, message = panel:openPopup({
    type = "menu",
    anchor = desc.anchor,
    width = desc.width,
    height = desc.height,
    draw = function(surface)
      services.show(popup, surface, context.within(popup, desc.view, surface))
    end,
    event = function(event)
      if not handleEvent(popup, event) and desc.event then
        desc.event(event)
      end
    end,
    closed = function()
      services.forget(popup)

      if desc.closed then
        desc.closed()
      end
    end,
  })

  if popup then
    services.hostPopup(popup, desc)
  end

  return popup, message
end

-- the dropdown's choices and the colour picker, above, are ui.popup's too
inside.popup = services.popup

-- marks a popup as the host of ui's elements, as ui.popup and Ui_OpenPopup open it, with its look: its background and its border, a colour,
-- nil for overlay and frame, or false for none; and gives look.edit, an element of it, the keys at its first show
function services.hostPopup(popup, look)
  look = look or {}
  panelState(popup).popup = { background = look.background, border = look.border }

  if look.edit then
    services.edit(popup, look.edit)
  end
end

-- the surface that ui.panelType gives its panels now: "gpu" when the setting ui.gpu is on and gpu can draw, else "pixels". A headless run makes no
-- panels, so it does not wait for the GPU
function services.surfaceType()
  return ecs.setting.get("ui.gpu") and not ecs.app.isHeadless() and onGpu.available() and "gpu" or "pixels"
end

-- ui's part of a panel's saved state: the sections it keeps closed, the components' states that persist, and how the user moved and zoomed its
-- timelines and canvases, or nil when it has none
function services.saved(panel)
  local state = panelState(panel)
  local states, views = context.saved(state), inside.rooms.saved(state)

  if next(state.folds) == nil and states == nil and views == nil then
    return nil
  end

  return { folds = next(state.folds) ~= nil and state.folds or nil, states = states, views = views }
end

-- gives a panel ui's part of its saved state back, as saved gave it
function services.restore(panel, saved)
  local state = panelState(panel)
  saved = type(saved) == "table" and saved or {}
  state.folds = type(saved.folds) == "table" and saved.folds or {}
  context.restore(state, saved.states)
  inside.rooms.restore(state, saved.views)
end

-- completes a panel type's description with ui's part: its draw shows what view gives, then runs the type's afterShow, its event gives each
-- event to the type's beforeEvent, then to ui, then to the type's own event, the events that neither took, and its destroy forgets the
-- panel before the type's own destroy. Each panel's state is the type's own, which its create gives, kept with the panel, so the type's
-- functions get their own state, as C's Ui_PanelType does; its saved state holds ui's part, the closed sections, the components' states
-- that persist and the views of timelines and canvases, beside the type's own, once there is one (DESIGN 5). The plugin registers what it gives with ecs.panel.registerType, so
-- the type is the plugin's own
function services.panelType(desc)
  ecs.check(type(desc) == "table" and type(desc.view) == "function", "ui.panelType needs view, a function that gives the panel's elements.")
  ecs.check(desc.draw == nil, "ui.panelType draws the panel itself; a panel type built with it gives view, not draw.")
  local completed = {}

  for key, value in pairs(desc) do
    completed[key] = value
  end

  local create, view, event, destroy, saveState, save, testState = desc.create, desc.view, desc.event, desc.destroy, desc.saveState, desc.save,
    desc.testState
  local afterShow, beforeEvent = desc.afterShow, desc.beforeEvent
  completed.view, completed.afterShow, completed.beforeEvent = nil, nil, nil

  -- the setting ui.gpu puts the panels on the GPU, where gpu can draw; a type that asks for the GPU itself is on it either way
  if services.surfaceType() == "gpu" then
    completed.surface = "gpu"
  end

  function completed.create(panel, saved, version)
    if type(saved) == "table" and type(saved.ui) == "table" then
      services.restore(panel, saved.ui)
      saved = saved.own
    end

    return { panel = panel, own = create and create(panel, saved, version) }
  end

  function completed.draw(made, surface)
    local panel = made.panel
    services.show(panel, surface, context.within(panel, view, made.own, surface))

    if afterShow then
      context.within(panel, afterShow, made.own)
    end
  end

  function completed.event(made, panelEvent)
    local panel = made.panel
    hold(panelState(panel), panelEvent)

    if beforeEvent and context.within(panel, beforeEvent, made.own, panelEvent) then
      return
    end

    if not handleEvent(panel, panelEvent) and event then
      context.within(panel, event, made.own, panelEvent)
    end
  end

  function completed.destroy(made)
    services.forget(made.panel)

    if destroy then
      destroy(made.own)
    end
  end

  function completed.saveState(made)
    local own = saveState and saveState(made.own)
    local kept = services.saved(made.panel)

    if kept == nil then
      return own
    end

    return { ui = kept, own = own }
  end

  completed.save = save and function(made)
    return save(made.own)
  end

  -- what a test reads is the type's own alone, as ui's part is saved data that the session keeps
  completed.testState = testState and function(made)
    return testState(made.own)
  end

  return completed
end

-- the rectangle of an element in the last layout, in layout units
function services.rect(panel, id)
  local root = panelState(panel).root
  local node = root and findById(root, id)

  if not node then
    -- a board's arrow is where its label is
    local on = root and firstWhere(root, function(candidate)
      return candidate.type == "board" and candidate.layout.arrows ~= nil and board.arrowBox(candidate, id) ~= nil
    end)
    local box = on and board.arrowBox(on, id)

    -- and a timeline's mark where its flag is
    if not box then
      return root and inside.strip.flagBox(root, id)
    end

    local at, view = on.layout, on.layout.view
    return { x = at.x + (box.x - view.x) * view.zoom, y = at.y + (box.y - view.y) * view.zoom, width = box.width * view.zoom, height = box.height * view.zoom }
  end

  local x, y, width, height = board.panelRect(node)
  return { x = x, y = y, width = width, height = height }
end

-- the room that a panel draws itself in an element with onDraw, in the last layout, as onDraw gets it, or nil
function services.room(panel, id)
  local root = panelState(panel).root
  local node = root and findById(root, id)
  return node and inside.rooms.TYPES[node.type] and node.layout.room and inside.rooms.roomOf(node) or nil
end

-- moves and zooms a board's view at its next show so that blocks show whole in it: those of ids, or all of them (DESIGN 5); a timeline shows
-- its whole length again, and a canvas everything
function services.fit(panel, id, ids)
  local state = panelState(panel)
  state.fits = state.fits or {}
  state.fits[id] = ids or true
  panel:redraw()
end

-- a point of a panel as a point of its board, such as where onMenu's menu opens, to put a block there; the point itself without the board
function services.boardPoint(panel, id, x, y)
  local root = panelState(panel).root
  local node = root and findById(root, id)

  if not (node and node.type == "board" and node.layout.view) then
    return x, y
  end

  return board.point(node, x, y)
end

-- the id of the field or key element that is edited, or nil
function services.focus(panel)
  return panelState(panel).editing
end

-- whether an element of an id, or one in it, has the keys
function services.hasKeys(panel, id)
  local state = panelState(panel)
  local node = state.root and state.keyTarget and findById(state.root, id)
  return node ~= nil and node ~= false and findById(node, state.keyTarget) ~= nil
end

-- why the data dragged over the panel may not land where it is, as onDragOver said, or nil
function services.dropNote(panel)
  return panelState(panel).dropNote
end

-- what a key element asks before it takes a key that runs something already, or nil
function services.question(panel)
  local asked = panelState(panel).asked
  return asked and asked.text
end

-- the id of the element whose tooltip shows, or nil
function services.tooltip(panel)
  local state = panelState(panel)
  return state.tooltipShown and state.tooltip or nil
end

-- gives a field, a key element or a list the keys, as a click on it does, and opens a dropdown's or a colour's popup, as Return on it does;
-- before the panel's first show, the element gets them at that show
function services.edit(panel, id)
  local state = panelState(panel)
  local node = state.root and findById(state.root, id)
  state.editAtShow = not node and id or nil

  -- the keyboard's target follows, without its ring, as after a click
  if node and TAKES_TYPING[node.type] then
    vars.surfaceScale = state.scale
    state.keyTarget, state.showRing, state.keyColumn = node.id, false, 0
    startEditing(panel, state, node)
    inside.showAround(state, node)
    panel:redraw()
  elseif node and isList(node) then
    stopEditing(panel, state)
    state.keyTarget, state.showRing, state.keyColumn = node.id, false, 0
    panel:redraw()
  elseif node and (node.type == "dropdown" or node.type == "color") then
    stopEditing(panel, state)
    state.keyTarget, state.showRing, state.keyColumn = node.id, false, 0

    if node.type == "dropdown" then
      openDropdown(panel, state, node)
    else
      openColorPicker(panel, state, node)
    end
  elseif node and interactive(node) then
    -- any other element that Tab reaches, such as a button, with its ring, as nothing else shows that the keys are there
    stopEditing(panel, state)
    state.keyTarget, state.showRing, state.keyColumn = node.id, true, 0
    inside.showAround(state, node)
    panel:redraw()
  end
end

-- scrolls a scroll element so that one of its children shows, or a tree so that one of its nodes does
function services.reveal(panel, scrollId, childId)
  local state = panelState(panel)
  local scroll = state.root and findById(state.root, scrollId)
  local child = scroll and findById(scroll, childId)

  if not child and scroll and scroll.tree then
    for index, id in ipairs(scroll.tree.ids) do
      -- a node of a long tree that is not built is scrolled to by its number
      if id == childId and not scroll.items[index] then
        revealItem(state, scroll, index)
        panel:redraw()
        return
      end

      child = child or (id == childId and scroll.items[index]) or nil
    end
  end

  if child then
    scrollIntoView(state, scroll, child)
    panel:redraw()
  end
end

-- the items of a long list that are in view, or near it, so a panel builds only those: first and last are numbers from 1, and last is less than
-- first when none shows
function services.range(panel, id, count)
  if count <= 0 then
    return 1, 0
  end

  local state = panelState(panel)
  local kept = listKept(state, id)
  -- a panel not shown yet builds as many as its window would show, and a popup, which has no place in a window, every one
  local view = kept.view > 0 and kept.view or state.height or not state.popup and panel.place.windowHeight or 0
  local first, last, top = 1, 0, 0

  if view <= 0 then
    return 1, count
  end

  local lastTop, lastHeight = itemSpan(kept, count, 0)
  local offset = clamp(state.scroll[id] or 0, 0, math.max(0, lastTop + lastHeight - view))

  -- a list with columns builds whole rows, of as many items as at its last show
  for row = 1, rowOf(count, kept.columns) do
    local bottom = top + rowHeight(kept, row)

    if bottom < offset - view / 2 then
      first = row * kept.columns + 1
    elseif top > offset + view * 1.5 then
      break
    end

    last, top = math.min(row * kept.columns, count), bottom + kept.gap
  end

  return first, math.max(last, first - 1)
end

-- scrolls a list so that an item shows, by its number, whether it is built or not
function services.revealItem(panel, id, index)
  local state = panelState(panel)
  local list = state.root and findById(state.root, id)

  if list and list.items and index >= 1 and index <= list.count then
    revealItem(state, list, index)
    panel:redraw()
  end
end

shared.handleEvent, shared.services = handleEvent, services
