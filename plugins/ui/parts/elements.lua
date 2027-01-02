-- ui's numbers, and the element constructors and their props (DESIGN 5).

local shared = require("parts.shared")
local vars = shared.vars

local ecs, newTable, clearTable, size, PROPS = shared.ecs, shared.newTable, shared.clearTable, shared.size, shared.PROPS
local styles, fontSizeOf, fontOf, measureText, inside = shared.styles, shared.fontSizeOf, shared.fontOf, shared.measureText, shared.inside
local clamp, snap, shallowCopy, ellipsize, widestOf = shared.clamp, shared.snap, shared.shallowCopy, shared.ellipsize, shared.widestOf
local panelState, isOpen, context = shared.panelState, shared.isOpen, shared.context

-- a number field's or slider's number, kept from min to max and rounded to step from min, or from 0
local function snapNumber(node, number)
  return snap(number, node.min or -math.huge, node.max or math.huge, node.step, node.min or 0)
end

-- the number of a value that an element is given, or nil for none, which is a NAN in C
local function numberOf(value)
  local number = tonumber(value)
  return number == number and number or nil
end

-- a number as a field shows it: 14 digits keep what a user types, such as 0.1, and leave out the float's last digits
local function formatNumber(number)
  return ("%.14g"):format(number)
end

-- a number with at most some digits after its point, a half rounded away from 0, and without the zeros at the end, so 120.0004 gives 120
-- with 3, and 128.25 gives 128.3 with 1
local function roundedText(number, digits)
  local scaled = math.abs(number) * 10 ^ digits

  -- a number too large for a double's 53 bits to hold a digit after its point stays as it is
  if scaled < 2 ^ 52 then
    number = (number < 0 and -1 or 1) * math.floor(scaled + 0.5) / 10 ^ digits
  end

  local text = ("%." .. digits .. "f"):format(number)

  if digits > 0 then
    text = text:gsub("0+$", ""):gsub("%.$", "")
  end

  return text == "-0" and "0" or text
end

local DIGITS = { "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" }

-- the room that a number field's unit takes beside the number, 0 without one
function inside.unitWidth(node)
  return node.unit and measureText(fontOf(node), node.unit, fontSizeOf(node)) + size.paddingX / 2 or 0
end

-- the width that four digits and a sign take in a control, with its padding: a number field that shares a row is never narrower (DESIGN 5)
function inside.digitsWidth(node)
  local font, textSize = fontOf(node), fontSizeOf(node)
  return 4 * widestOf(font, DIGITS, textSize) + measureText(font, "-", textSize) + 2 * size.paddingX
end

-- a number with as many of its field's digits after the point as fit in a width; nil when not even its whole part does
local function fittedText(node, number, room)
  local font, textSize = fontOf(node), fontSizeOf(node)

  for digits = node.digits, 0, -1 do
    local text = roundedText(number, digits)

    if measureText(font, text, textSize) <= room then
      return text
    end
  end

  return nil
end

-- a number as its field shows it while it is not typed in: where the field has no room for all of it, its digits after the point go first,
-- then its unit, and only then is it cut (DESIGN 5). Gives the text, and the unit if it shows beside it; typing in the field shows the
-- whole number, as formatNumber gives it
function inside.shownNumber(node, number)
  if number == nil then
    return "", node.unit
  end

  local room = node.layout.width - 2 * size.paddingX
  local text = fittedText(node, number, room - inside.unitWidth(node))

  if text then
    return text, node.unit
  end

  return fittedText(node, number, room) or ellipsize(fontOf(node), roundedText(number, 0), fontSizeOf(node), room), nil
end

-- the whole number of a field that shows less of it, with its unit, for its tooltip (DESIGN 5); nil for another element, and while the
-- number shows whole, or is typed in, as the field shows all of it then
function inside.hiddenNumber(node, state)
  if not node.isNumber or node.value == nil or state.editing == node.id then
    return nil
  end

  local text, unit = inside.shownNumber(node, node.value)
  local whole = formatNumber(node.value)

  if unit == node.unit and tonumber(text) == tonumber(whole) then
    return nil
  end

  return whole .. (node.unit and " " .. node.unit or "")
end

-- element constructors -------------------------------------------------------

-- the tables of elements that a panel's next show left behind, cleared, which new elements are made from, as an arena is reused each
-- frame: so each draw makes little garbage. An element lives until its panel's next show, which recycles it
-- spare.trees holds the trees whose rows are not built yet: the show builds those in view (inside.fillTrees)
local spare = { nodes = {}, layouts = {}, lists = {}, trees = {} }

-- the last of a list of cleared tables, taken from it, or nil
function spare.take(list)
  local count = #list
  local taken = list[count]

  if taken then
    list[count] = nil
  end

  return taken
end

-- clears an element of a show before the last, with its children and its layout, and keeps their tables for new elements
function spare.recycle(node)
  local children, layout = node.children, node.layout

  if children then
    for i = 1, #children do
      spare.recycle(children[i])
    end

    clearTable(children)
    spare.lists[#spare.lists + 1] = children
  end

  if layout then
    clearTable(layout)
    spare.layouts[#spare.layouts + 1] = layout
  end

  clearTable(node)
  spare.nodes[#spare.nodes + 1] = node
end

-- an element is a copy of its props, so the plugin's table stays as it gave it; room for the fields that ui adds is made at once
local function element(elementType, props, children)
  local node = spare.take(spare.nodes) or newTable(0, 12)

  for name, value in pairs(props or node) do
    if not PROPS[name] then
      ecs.check(false, ("ui does not know the prop '%s' of a %s."):format(tostring(name), elementType))
    end

    node[name] = value
  end

  -- an id that the props give, in ui.scope, starts with the scope's ids, so a component shown twice keeps its ids apart (DESIGN 5); a
  -- disabled container's elements are disabled with it at the show, which passes disabled down the whole tree (inside.prepare)
  if node.id ~= nil and props ~= nil and props.id ~= nil and vars.prefix ~= "" then
    node.id = vars.prefix .. node.id
  end

  -- the element takes each prop of its style that it does not give itself; a style's own style comes after it, so the nearer one wins
  local style, depth = node.style, 0
  node.style = nil

  while style ~= nil do
    ecs.check(type(style) == "table" and depth < 16, "A style is a table of look props, and styles build on fewer than 16 others.")
    -- size and textScale both say how large the text is, so a textScale that is nearer wins over a style's size
    local scaled = node.textScale ~= nil

    for name, value in pairs(style) do
      if name ~= "style" then
        if PROPS[name] ~= "look" then
          ecs.check(false, ("A style gives only an element's look, not '%s'."):format(tostring(name)))
        end

        if node[name] == nil and not (scaled and name == "size") then
          node[name] = value
        end
      end
    end

    style, depth = style.style, depth + 1
  end

  node.type = elementType

  -- a child that is false is left out, so a list of children may hold `shown and ui.text(...)`; each child keeps its place in the list for its id,
  -- so the children after one that is left out keep theirs
  if children then
    node.children = spare.take(spare.lists) or {}

    for place = 1, #children do
      local child = children[place]

      if child then
        child.place = place
        node.children[#node.children + 1] = child
      end
    end
  end

  return node
end

-- ui's own clicks on the elements it makes, such as a list's items and a section's heading: each takes the element and the clicks, and an
-- element whose onClick is one of them has acts = true, so no function is made for each element at each draw (DESIGN 5)
local acts = {}

-- a click on a list's item, which gives its number to the list's onClick
function acts.item(node)
  local list = node.list

  if list.onItemClick then
    list.onItemClick(node.itemIndex)
  end
end

-- a click on a section's heading opens or closes it: one that ui keeps is kept as false while closed, and open, as at first, is not kept
function acts.fold(heading)
  local node, state = heading.foldOf, heading.foldState
  local section = node.section

  if section.open == nil then
    if section.shownOpen then
      state.folds[node.id] = false
    else
      state.folds[node.id] = nil
    end

    heading.foldPanel:redraw()
  elseif section.onChange then
    section.onChange(not section.shownOpen)
  end
end

-- a click on the arrow of a tree's node opens or closes the node
function acts.arrow(node)
  local tree, index = node.tree, node.treeIndex

  if tree.onToggle then
    tree.onToggle(tree.ids[index], tree.folders[index] ~= "open")
  end
end

-- a click on a mark of a tree's node gives the mark's new state
function acts.mark(node)
  local tree, mark = node.tree, node.mark

  if tree.onMark then
    tree.onMark(tree.ids[node.treeIndex], mark.id, not mark.on)
  end
end

-- a click on a table's title gives its column to the table's onSort
function acts.title(node)
  node.sortBy(node.column)
end

-- the id of an element that gives none: its parent's, and its place among the parent's children. A character that no name holds is between them,
-- as a plugin's ids are often names, such as those of the files log and log.1
function inside.placeId(parent, place)
  return parent .. "\1" .. place
end

local elements = {}

function elements.column(props, children)
  return element("column", props, children or {})
end

function elements.row(props, children)
  return element("row", props, children or {})
end

function elements.scroll(props, children)
  local node = element("scroll", props, children or {})
  ecs.check(node.id, "A scroll element needs an id, which keeps its offset.")

  if node.grow == nil then
    node.grow = 1
  end

  return node
end

-- a scroll element whose children are items to choose; children with selectable = false, such as headings, are not items. A window of
-- sections gives each section a list of its own, and Up and Down go on from one list to the next (DESIGN 5).
-- A long list gives count, its number of items, and only the items that ui.range names, from first: the others take their room without being built.
-- With columns, or columnWidth, the items stand beside each other, in rows, as tiles do
function elements.list(props, children)
  local node = elements.scroll(props, children)
  ecs.check(not node.horizontal, "A list does not scroll sideways; put it in a scroll element that does.")
  local columns, columnWidth = node.columns, node.columnWidth
  ecs.check(columns == nil or type(columns) == "number" and columns >= 1 and columns % 1 == 0, "A list's columns are a whole number, from 1.")
  ecs.check(columnWidth == nil or type(columnWidth) == "number" and columnWidth > 0, "A list's columnWidth is a width in layout units, above 0.")
  ecs.check(columns == nil or columnWidth == nil, "A list takes columns, for as many, or columnWidth, for as many as fit, not both.")
  -- a list with columns shows its items beside each other, in rows (measureTiles)
  node.tiled = columns ~= nil or columnWidth ~= nil
  -- a list's onClick gets a clicked item, not a click on the list, so the list itself is not clicked as a container with onClick is
  node.onItemClick, node.onClick = node.onClick, nil
  node.items = {}
  node.first = node.first or 1

  -- selected is the chosen item's number, or a list of the chosen ones' numbers, each highlighted; Up and Down move from the first
  local chosen = {}

  if type(node.selected) == "table" then
    for _, index in ipairs(node.selected) do
      chosen[index] = true
    end

    node.selected, node.chosenCount = node.selected[1], #node.selected
  elseif node.selected then
    chosen[node.selected] = true
  end

  -- 0, as C gives it, chooses none, as nil does, so Up and Down go on from another list's chosen item
  if node.selected and node.selected < 1 then
    node.selected = nil
  end

  local built = 0

  for _, child in ipairs(node.children) do
    if child.selectable ~= false then
      local index = node.first + built
      built += 1
      node.items[index] = child
      child.list, child.itemIndex = node, index

      -- an item of a long list keeps its id from its number, not from its place among the items built
      if node.count and child.place == nil then
        child.place = index
      end

      -- an item takes the list's whole width, so its highlight does
      if child.stretch == nil then
        child.stretch = true
      end

      child.chosen = chosen[index]

      if chosen[index] and child.background == nil then
        child.background = "selected"
      end

      if node.onSelect or node.onItemClick or node.onOpen then
        child.hoverBackground = child.hoverBackground or "hover"
      end

      if (node.onItemClick or node.onOpen) and child.onClick == nil then
        child.onClick, child.acts = acts.item, true
      end
    else
      ecs.check(not node.tiled or built == 0, "In a list with columns, what is no item stands before the items.")
    end
  end

  -- the items not built take their room in two spaces, before and after the built ones, whose heights measure gives
  if node.count and node.tiled then
    node.last = node.first + built - 1
  elseif node.count then
    node.last = node.first + built - 1

    if node.first > 1 then
      table.insert(node.children, 1, elements.space({ grow = 0 }))
      node.children[1].place, node.spaceBefore = "before", node.children[1]
    end

    if node.last < node.count then
      node.children[#node.children + 1] = elements.space({ grow = 0 })
      node.children[#node.children].place, node.spaceAfter = "after", node.children[#node.children]
    end
  else
    node.count = built
  end

  return node
end

-- a tree: a list whose items are the shown nodes, each below its parent and indented by its depth;
-- a node is { id, label, children }, and one with children, even none, has an arrow that a click opens and closes;
-- open names the open nodes by id, selected is the chosen node's id or a list of the chosen ones' ids, onSelect and onClick get a node's id,
-- and onToggle(id, open) its new state; a node's label is a text or spans, and its marks are short labels at the end of its row, such as an eye and a lock, each on or off,
-- and a click on one gives onMark(id, mark, on) its new state without choosing the node;
-- renaming is the id of a node whose name is typed in its row, in a field that gets the keys at once, and onRename(id, name) gets the name, or
-- nil when the user leaves it as it was;
-- every tree builds only the rows in view and near it, as ui.range names them when its panel shows, in Lua and in C alike
function elements.tree(nodes, props)
  props = props or {}
  ecs.check(props.id, "A tree needs an id, which keeps its offset.")
  ecs.check(props.columns == nil and props.columnWidth == nil, "A tree's nodes stand below each other, so it takes no columns.")
  local open = props.open or {}
  local ids, parents, folders, items, depths = {}, {}, {}, {}, {}

  -- the shown nodes, in order: each node, then its children when it is open
  local function add(list, depth, parent)
    for _, item in ipairs(list) do
      local folder = item.children ~= nil
      local shown = folder and open[item.id] == true
      local index = #ids + 1
      ids[index], parents[index], folders[index] = item.id, parent, folder and (shown and "open" or "closed") or nil
      items[index], depths[index] = item, depth

      if shown then
        add(item.children, depth + 1, index)
      end
    end
  end

  add(nodes or {}, 0, nil)
  local treeInfo = { ids = ids, parents = parents, folders = folders, onToggle = props.onToggle, onMark = props.onMark }

  -- the field that a node's name is typed in, all of it selected
  local function nameField(item)
    local name = item.name or (type(item.label) == "string" and item.label) or tostring(item.id)

    local field = elements.field(name, {
      id = props.id .. ":" .. tostring(item.id) .. ":name",
      grow = 1,
      selectTo = #name,
      onSubmit = function(text)
        return props.onRename and props.onRename(item.id, text)
      end,
      onCancel = function()
        if props.onRename then
          props.onRename(item.id, nil)
        end
      end,
    })
    -- a press in it keeps the list's choice, and drags nothing
    field.keepsChoice = true
    return field
  end

  -- the row of a shown node
  local function buildRow(index)
    local item, depth = items[index], depths[index]
    local folder = item.children ~= nil
    local shown = folders[index] == "open"

    -- the arrow is a row with onClick, so a press on it toggles, and a press beside it only chooses; it lights under the pointer and while
    -- pressed, as a clickable row does. As a press on a mark, one on it keeps the list's choice, and drags nothing, so a user looks inside a
    -- node while the one that they work on stays chosen (DESIGN 5)
    local arrow = elements.space({ width = size.checkSize, grow = 0 })

    if folder then
      arrow = elements.row({ id = props.id .. ":" .. tostring(item.id) .. ":arrow", hoverBackground = "hover", onClick = acts.arrow },
        { element("disclosure", { open = shown }) })
      arrow.acts, arrow.tree, arrow.treeIndex, arrow.keepsChoice = true, treeInfo, index, true
    end

    -- the row's padding makes room for the field's own, so the rows below stay nearly where they are
    local renamed, padding = item.id == props.renaming, 2

    -- with marks, the label takes the room that they leave, so they stand at the row's end, and a label that is too long is cut, and not they
    local marks = item.marks
    local marked = marks ~= nil and #marks > 0

    local cells = {
      elements.space({ width = depth * size.checkSize + (renamed and padding or 0), grow = 0 }),
      arrow,
      renamed and nameField(item) or elements.text(item.label or tostring(item.id), { color = item.color, grow = marked and 1 or nil }),
    }

    -- the marks are rows with onClick, as the arrow is, so a press on one turns it and does not choose the node, and they light as it does
    if marks and marked then
      for _, mark in ipairs(marks) do
        local cell = elements.row({
          id = props.id .. ":" .. tostring(item.id) .. ":" .. tostring(mark.id),
          tooltip = mark.tooltip,
          keys = mark.keys,
          hoverBackground = "hover",
          onClick = acts.mark,
        }, { elements.text(mark.label, { color = mark.on and "accent" or "textDim" }) })
        cell.acts, cell.tree, cell.treeIndex, cell.mark = true, treeInfo, index, mark
        -- a press on a mark keeps the list's choice, and drags nothing
        cell.keepsChoice = true
        cells[#cells + 1] = cell
      end
    end

    return elements.row({ id = props.id .. ":" .. tostring(item.id), gap = 4, padding = renamed and 0 or padding }, cells)
  end

  -- the list works with indexes, and the tree with ids
  local listProps = shallowCopy(props)
  listProps.open, listProps.onToggle, listProps.selected, listProps.onMark, listProps.renaming, listProps.onRename = nil, nil, nil, nil, nil, nil
  listProps.count = #ids

  local indexOf, selected = {}, {}

  for index, id in ipairs(ids) do
    indexOf[id] = index
  end

  for _, id in ipairs(type(props.selected) == "table" and props.selected or { props.selected }) do
    selected[#selected + 1] = indexOf[id]
  end

  listProps.selected = #selected > 0 and selected or nil

  listProps.onSelect = props.onSelect and function(index, how, between)
    local betweenIds = nil

    if between then
      betweenIds = {}

      for i, other in ipairs(between) do
        betweenIds[i] = ids[other]
      end
    end

    props.onSelect(ids[index], how, betweenIds)
  end

  listProps.onClick = props.onClick and function(index)
    props.onClick(ids[index])
  end

  listProps.onOpen = props.onOpen and function(index)
    props.onOpen(ids[index])
  end

  listProps.onMenu = props.onMenu and function(index, x, y)
    props.onMenu(index and ids[index], x, y)
  end

  listProps.onDrag = props.onDrag and function(index)
    return props.onDrag(ids[index])
  end

  listProps.onDrop = props.onDrop and function(index, where, dataType, value)
    props.onDrop(index and ids[index], where, dataType, value)
  end

  listProps.onDragOver = props.onDragOver and function(index, where, dataType, value)
    return props.onDragOver(index and ids[index], where, dataType, value)
  end

  -- the rows are built when the panel shows, for the shown nodes that ui.range names then: the list, whose id has its scope, stands in for them
  -- until then
  local node = elements.list(listProps, {})
  node.tree, node.dropInto = treeInfo, true
  spare.trees[#spare.trees + 1] = {
    id = node.id,
    count = #ids,
    renaming = props.renaming ~= nil and indexOf[props.renaming] and { node = props.renaming, index = indexOf[props.renaming],
      field = vars.prefix .. props.id .. ":" .. tostring(props.renaming) .. ":name" } or nil,
    prefix = vars.prefix,
    fill = function(first, last)
      local rows = {}

      for index = first, last do
        rows[#rows + 1] = buildRow(index)
      end

      listProps.first = first
      local built = elements.list(listProps, rows)
      clearTable(node)

      for key, value in pairs(built) do
        node[key] = value
      end

      -- the rows are items of the list that stands in the tree
      for _, item in pairs(node.items) do
        item.list = node
      end

      -- data dropped on the middle of a node goes into it
      node.tree, node.dropInto = treeInfo, true
    end,
  }
  return node
end

-- a table: a header of its columns' titles over a list of its rows, whose cells line up below the titles;
-- a column is { id, title, width }, and a row is a table of the cells' values by column id; a column is as wide as its widest cell unless it gives a width;
-- selected is the chosen row's number, onSelect and onClick get a row's number, and a click on a title gives the column's id to onSort;
-- sort names the column the rows are sorted by, which shows an arrow, up with ascending = true; a title's id is the table's id, ":title:" and the column's id
function elements.table(columns, rows, props)
  props = props or {}
  ecs.check(props.id, "A table needs an id, which keeps its offset.")
  ecs.check(not props.horizontal, "A table does not scroll sideways; put it in a scroll element that does.")
  ecs.check(props.columns == nil and props.columnWidth == nil, "A table's rows stand below each other; its columns are its first argument.")
  columns, rows = columns or {}, rows or {}
  local font, textSize = fontOf(props), fontSizeOf(props)
  local widths = {}

  local function title(column)
    return tostring(column.title or column.id)
  end

  for i, column in ipairs(columns) do
    local widest = measureText(font, title(column), textSize) + (props.sort == column.id and size.checkSize or 0)

    for _, values in ipairs(rows) do
      widest = math.max(widest, measureText(font, tostring(values[column.id] or ""), textSize))
    end

    widths[i] = column.width or widest + 2 * size.paddingX
  end

  -- a cell is a row of a column's width, with room before its text; a title cell is clicked to sort
  local function cells(values)
    local list = {}

    for i, column in ipairs(columns) do
      local children = {
        elements.space({ width = size.paddingX, grow = 0 }),
        elements.text(values and tostring(values[column.id] or "") or title(column), { grow = 1, size = props.size, textScale = props.textScale, font = props.font, color = not values and "textDim" or nil }),
      }

      if not values and props.sort == column.id then
        children[3] = element("disclosure", { open = not props.ascending, up = props.ascending == true })
      end

      local cell = elements.row({ id = not values and props.id .. ":title:" .. tostring(column.id) or nil, width = widths[i] }, children)

      if not values and props.onSort then
        cell.onClick, cell.acts, cell.sortBy, cell.column = acts.title, true, props.onSort, column.id
      end

      list[i] = cell
    end

    return list
  end

  local items = {}

  for i, values in ipairs(rows) do
    items[i] = elements.row({ id = props.id .. ":" .. i, padding = 2 }, cells(values))
  end

  -- the list scrolls its rows below the header, and takes the room the table has, or its rows' up to maxHeight
  local list = elements.list({ id = props.id, grow = 1, maxHeight = props.maxHeight, selected = props.selected, onSelect = props.onSelect, onClick = props.onClick, onOpen = props.onOpen, onMenu = props.onMenu, onDrag = props.onDrag, onDrop = props.onDrop, onDragOver = props.onDragOver }, items)
  local header = elements.row({ id = props.id .. ":header", padding = 2, background = "tabRow", stretch = true }, cells(nil))
  return elements.column({ width = props.width, height = props.height, grow = props.grow, stretch = props.stretch, border = props.border }, { header, list })
end

-- a section: a box that folds, in the theme's card colour (DESIGN 5). Its heading is an arrow, an icon and its title, and the children with
-- slot = "heading" at its right, such as a lock or a menu's button; the other children show under it while it is open. With open, the panel
-- keeps whether it is open, and onChange(open) gets the new state, as a toggle's does; without, ui keeps it by the section's id in the panel's
-- saved state, open at first. fold = false makes a box with a heading that does not fold. onDrag drags it by its heading. The children may be a function that gives them,
-- which the show calls only while the section is open, in the scope it was made in (inside.prepare), so a closed section builds nothing
function elements.section(title, props, children)
  props = props or {}
  local columnProps = shallowCopy(props)
  columnProps.open, columnProps.onChange, columnProps.icon, columnProps.fold, columnProps.onDrag = nil, nil, nil, nil, nil
  local node = element("column", columnProps, {})
  local boxed = node.background == nil and node.border == nil

  for name, value in pairs(styles.section) do
    if node[name] == nil then
      node[name] = value
    end
  end

  node.section = { open = props.open, onChange = props.onChange, fold = props.fold ~= false, boxed = boxed }
  local heading, body = {}, {}

  if type(children) == "function" then
    node.section.body, node.section.prefix, children = children, vars.prefix, nil
  end

  for place = 1, #(children or {}) do
    local child = children[place]

    if child then
      child.place = place + 1
      local into = child.slot == "heading" and heading or body
      into[#into + 1] = child
    end
  end

  local parts = { node.section.fold and element("disclosure", { open = props.open ~= false }) or false }

  if props.icon then
    parts[#parts + 1] = elements.icon(props.icon, { color = "accent" })
  end

  parts[#parts + 1] = elements.text(type(title) == "table" and title or tostring(title or ""), { style = styles.heading, grow = 1 })

  for _, child in ipairs(heading) do
    parts[#parts + 1] = child
  end

  node.children[1] = elements.row({ id = props.id and props.id .. ":heading" or nil, gap = 4, align = "center", selectable = false, stretch = true, onDrag = props.onDrag }, parts)
  node.children[1].place = 1

  for _, child in ipairs(body) do
    node.children[#node.children + 1] = child
  end

  return node
end

-- the pass over the elements before a show (DESIGN 5): it passes disabled down to every element inside a disabled one; it opens or closes
-- each section, one that its panel keeps as its open says, and one that ui keeps as the panel's saved state says, open at first, and
-- builds a section's body that is a function while it is open, in the scope it was made in, giving its elements their ids; a closed
-- section shows only its heading, and gives what it does not show back to be made again. A section of ui's look inside another is framed,
-- not filled, as the one around it has the same colour. It marks a scroll element inside another, such as a list in a section of a
-- scrolled window, which shows its whole content, as the outer one scrolls it; an element between them with a height of its own ends that,
-- as the inner one scrolls in it. around is the section around the element, as context.section gives it, or nil
function inside.prepare(node, state, panel, around, inScroll, disabled)
  local section = node.section

  if disabled then
    node.disabled = true
  end

  if node.type == "scroll" then
    node.nested = inScroll
  end

  if section and around and section.boxed then
    node.background, node.border = nil, "frame"
  end

  if section then
    local kept = section.open == nil
    local open = not section.fold or (kept and state.folds[node.id] ~= false) or (not kept and section.open ~= false)
    local heading = node.children[1]
    heading.children[1] = heading.children[1] and heading.children[1].type == "disclosure" and element("disclosure", { open = open }) or heading.children[1]
    section.shownOpen = open
    around = context.section(state, node.id, around, open)

    if section.fold then
      heading.hoverBackground = heading.hoverBackground or "hover"
      heading.onClick, heading.acts, heading.foldOf, heading.foldState, heading.foldPanel = acts.fold, true, node, state, panel
    end

    if not open then
      for i = #node.children, 2, -1 do
        spare.recycle(node.children[i])
        node.children[i] = nil
      end
    elseif section.body then
      local prefix, section0 = vars.prefix, vars.section
      vars.prefix, vars.section = section.prefix, around
      local body = section.body()
      vars.prefix, vars.section = prefix, section0
      ecs.check(type(body) == "table", "A section's body function gives a list of its elements.")
      inside.fillTrees(panel)

      for place = 1, #body do
        local child = body[place]

        if child then
          child.place = place + 1
          child.id = child.id or inside.placeId(node.id, child.place)
          inside.assignIds(child, state.ids)
          node.children[#node.children + 1] = child
        end
      end
    end
  end

  local children = node.children

  if children then
    for i = 1, #children do
      inside.prepare(children[i], state, panel, around, node.type == "scroll" or (inScroll and not node.height), node.disabled)
    end
  end
end

-- a colour, "#RRGGBB" or "#RRGGBBAA": a swatch, which a click opens in a picker, and at its right a field of its code, as wide as the
-- code, where a code typed and Return set it (DESIGN 5); onChange(color) gets the colour that a press in the picker ends on, or that is
-- typed, with its alpha only when alpha = true. An empty text shows an empty swatch and field, as values that differ show
function elements.color(value, props)
  props = props or {}
  ecs.check(props.id, "A colour needs an id, which keeps what is typed in its code.")
  local shown = tostring(value or "")
  local rowProps, swatchProps = { id = props.id .. ":color", gap = 4, align = "center" }, { grow = 1 }

  -- the row takes the place the colour has in its parent, as a path's does, and the swatch the rest of its props and the row's room beside
  -- the code, so it grows when the row does, given grow or filling a property
  for name, given in pairs(props) do
    if name == "width" or name == "grow" or name == "stretch" or name == "slot" or name == "fills" then
      rowProps[name] = given
    else
      swatchProps[name] = given
    end
  end

  rowProps.disabled = props.disabled
  local swatch = element("color", swatchProps)
  swatch.value = shown
  local code = elements.field(shown:upper(), {
    id = props.id .. ":code",
    fills = false,
    disabled = props.disabled,
    tooltip = props.alpha and "Colour code, #RRGGBB or #RRGGBBAA" or "Colour code, #RRGGBB",
    -- a text that is not a colour keeps the field typing, as a number's does
    onSubmit = function(text)
      local color = inside.typedColor(text, props.alpha)

      if color == nil then
        return false
      end

      if color ~= shown:upper() and props.onChange then
        props.onChange(color)
      end
    end,
  })
  -- the field is as wide as the longest code it takes, so it does not grow
  code.codeDigits = props.alpha and 8 or 6
  local node = elements.row(rowProps, { swatch, code })
  node.fills = node.fills ~= false
  return node
end

-- A board shows blocks at their places, which its view moves and zooms, wires between their pins, and arrows between the blocks (DESIGN 5).
-- The plugin keeps the places, the wires, the arrows and which are chosen, and gives them at each show: selected is the chosen block's or
-- arrow's id or a list of the chosen ones' ids, as a tree's. The board does not move its blocks: a drag gives the new places to onMove at the
-- release, and one from a block's edge the two blocks of a new arrow to onConnect
function elements.board(props, blocks)
  local node = element("board", props, blocks or {})
  ecs.check(node.id, "A board needs an id, which keeps its view.")

  if node.grow == nil then
    node.grow = 1
  end

  for _, block in ipairs(node.children) do
    ecs.check(block.type == "block" or block.type == "frame", "A board holds blocks and frames, which ui.block and ui.frame make.")
  end

  for _, arrow in ipairs(node.arrows or {}) do
    ecs.check(arrow.id ~= nil and arrow.from ~= nil and arrow.to ~= nil, "An arrow of a board needs an id, and the ids of its blocks as from and to.")
  end

  return node
end

-- A strip of time shows a ruler of seconds over a room that the panel draws with onDraw, with marks in a row between them, and lines of where
-- something plays (DESIGN 5). Its view scrolls and zooms, and the panel keeps the length, the marks and the places, and gives them at each show
function elements.timeline(marks, props)
  local node = element("timeline", props)
  node.marks = marks

  if node.grow == nil and node.height == nil then
    node.grow = 1
  end

  if node.size == nil and node.textScale == nil then
    node.textScale = styles.note.textScale
  end

  inside.strip.check(node)
  return node
end

-- A canvas shows an image of draw, or what the panel draws with onDraw, in units of its own, such as the image's pixels, which its view moves and
-- zooms (DESIGN 5)
function elements.canvas(source, props)
  local node = element("canvas", props)
  ecs.check(node.id, "A canvas needs an id, which keeps its view.")
  ecs.check(source ~= nil or (node.contentWidth and node.contentHeight), "A canvas needs an image, or how large what it shows is, as contentWidth and contentHeight.")
  node.picture = source

  if node.grow == nil and node.height == nil then
    node.grow = 1
  end

  return node
end

-- a block of a board: a title bar, and its children below it at x, y of the board; without a title, its children alone
function elements.block(props, children)
  local node = element("block", props, {})
  ecs.check(node.id and type(node.x) == "number" and type(node.y) == "number", "A block needs an id, and its place on the board as x and y.")
  node.background, node.border = node.background or "overlay", node.border or "frame"
  -- the title's row, with the children of slot = "title", such as a small button, at its end, as a section's heading holds those of "heading"
  local title, body = { elements.text(node.title or "", { grow = 1 }) }, {}

  for _, child in ipairs(children or {}) do
    if type(child) == "table" and child.slot == "title" then
      title[#title + 1] = child
    else
      body[#body + 1] = child
    end
  end

  if node.title ~= nil or #title > 1 then
    node.children[1] = elements.row({ id = props.id .. ":title", padding = size.paddingY, gap = size.paddingY, align = "center", background = node.color or "tabRow" }, title)
  end

  node.children[#node.children + 1] = elements.column({ id = props.id .. ":body", padding = node.padding or styles.item.padding, gap = node.gap or styles.item.padding / 2 }, body)
  node.padding, node.gap = nil, nil
  return node
end

-- a frame of a board: a titled box behind the blocks, at x, y of the board and of its width and height, whose title bar moves it with the
-- blocks wholly inside it, and whose corner sizes it (DESIGN 5). It holds no elements: the blocks inside it are the board's
function elements.frame(props)
  local node = element("frame", props, {})
  ecs.check(node.id and type(node.x) == "number" and type(node.y) == "number" and type(node.width) == "number" and type(node.height) == "number",
    "A frame needs an id, its place on the board as x and y, and its width and height.")
  node.children[1] = elements.row({ id = props.id .. ":title", padding = size.paddingY, align = "center", background = node.color or "tabRow" },
    { elements.text(node.title or "", { grow = 1 }) })
  return node
end

-- a pin of a block, where wires leave and arrive: an element placed anywhere in the block, which drags as other elements do (DESIGN 5)
function elements.pin(id, props)
  local node = element("pin", props, nil)
  node.id = id
  ecs.check(id ~= nil, "A pin needs an id, which wires name.")
  ecs.check(node.side == nil or node.side == "in" or node.side == "out", "A pin's side is \"in\" or \"out\".")
  ecs.check(node.shape == nil or node.shape == "dot" or node.shape == "triangle", "A pin's shape is \"dot\" or \"triangle\".")
  return node
end

function elements.separator(props)
  return element("separator", props)
end

-- bars of numbers from the left; a value that is a list stacks its parts, each in its colour; onHover gets the bar under the pointer
function elements.graph(values, props)
  ecs.check(type(values) == "table", "A graph takes a list of values: numbers, or lists of numbers that stack.")
  local node = element("graph", props)
  node.values = values
  node.colors = node.colors or { "accent" }
  node.lines = node.lines or {}
  ecs.check(type(node.colors) == "table" and #node.colors > 0, "A graph's colors is a list of colours, one for each part of a bar.")
  return node
end

-- an icon's name is one that is registered; the message lists the names, so it is made only for a name that is not
local function checkIcon(name)
  if inside.icons[name] == nil then
    ecs.check(false, ("'%s' is not an icon: %s."):format(tostring(name), inside.iconNames()))
  end
end

-- a span of a text: a text, a table of its text and its style, or a picture a line high, an icon or an image, given as its element or
-- as a table with its icon's name, or its image, a file's path or an image of draw; a picture's text is empty
function inside.span(span)
  if type(span) ~= "table" then
    return { text = tostring(span) }
  elseif span.type == "icon" then
    return { text = "", icon = span.name, color = span.color }
  elseif span.type == "image" then
    return { text = "", image = span.path or span.picture }
  end

  if span.icon ~= nil then
    checkIcon(span.icon)
  end

  return setmetatable({ text = (span.icon or span.image) and "" or tostring(span.text or "") }, { __index = span })
end

-- a label's spans and its plain text; a label is a text, or a list of spans, so it can hold icons and images beside its words, and a text
-- alone has no spans
local function readLabel(label)
  if type(label) ~= "table" then
    return nil, tostring(label)
  end

  local spans, plain = {}, {}

  for i, span in ipairs(label) do
    spans[i] = inside.span(span)
    plain[i] = spans[i].text
  end

  return spans, table.concat(plain)
end

-- reads the maxLines of a text or a field, which wraps then, and shows at most that many lines
local function readMaxLines(node)
  if node.maxLines ~= nil then
    ecs.check(type(node.maxLines) == "number" and node.maxLines >= 1, "maxLines is a number of lines, 1 or more.")
    node.maxLines, node.wrap = math.floor(node.maxLines), true
  end
end

-- a text, or a list of spans; text keeps the plain text either way
function elements.text(text, props)
  local node = element("text", props)
  node.spans, node.text = readLabel(text)
  readMaxLines(node)

  -- a wrapMark is drawn where spans break, and a gutter before them, so a plain text that has one is one span
  if (node.wrapMark or node.gutter) and not node.spans then
    node.spans = { { text = node.text } }
  end

  return node
end

-- a button whose label is a text, or a list of spans, as a text takes
function elements.button(label, props)
  local node = element("button", props)
  node.spans, node.label = readLabel(label)
  return node
end

-- on or off: a check box, or a switch with look = "switch"; mixed, for things of which some are on and some are off, shows a dash, or the
-- switch's knob in the middle, and a click then turns it on
function elements.toggle(on, props)
  local node = element("toggle", props)
  node.on = on == true and node.mixed ~= true
  return node
end

-- a number between min and max, 0 and 1 if missing, which a drag changes; step rounds it
-- onChange gets each value of a drag, with true second, and onSubmit the one that its release ends on; Left and Right give theirs to both,
-- with false second. With vertical it stands, with min at its bottom, and Up and Down change it. level, a number from min to max that the user does
-- not set, shows in a bar beside it, such as how loud a channel is now. A double click sets it to reset
function elements.slider(value, props)
  local node = element("slider", props)
  node.fills = node.fills ~= false and not node.vertical
  node.min, node.max = node.min or 0, node.max or 1
  -- without a number, nil, it shows no knob, as for things whose numbers differ, until a press gives it one
  local number = numberOf(value)
  node.value = number and clamp(number, node.min, node.max)
  return node
end

-- a curve: points, each { x = , y = , blend = , slope = }, from x 0 at its left to 1 at its right, and y from min at its bottom to max at its
-- top, 0 and 1 if missing. Lines divide its field into columns equal parts across and rows up, 4 each if missing. A point's blend is the way to the next point, "smooth", "linear" or "steps"; without one, smooth makes it
-- "smooth", else "linear". Its slope is the slope of a smooth way at it, automatic without one. A press on a point drags it, and on the empty
-- part adds a point there and drags it; a double click on a point, or Delete after a press on it, takes it away. The chosen point shows a
-- handle on its smooth sides, whose drag gives it a slope, and a right click on a point opens its menu. The first and the last points stay
-- at x 0 and 1. onChange gets the points at each change, with true second while a drag gives them, and onSubmit those that an edit ends on
function elements.curve(points, props)
  local node = element("curve", props)
  ecs.check(node.id, "A curve needs an id, which keeps its drag.")
  node.min, node.max = node.min or 0, node.max or 1
  node.columns, node.rows = node.columns or 4, node.rows or 4
  ecs.check(type(node.columns) == "number" and node.columns >= 1 and node.columns % 1 == 0, "A curve's columns is a whole number, 1 or more.")
  ecs.check(type(node.rows) == "number" and node.rows >= 1 and node.rows % 1 == 0, "A curve's rows is a whole number, 1 or more.")
  node.points = inside.curvePoints(points, node)
  return node
end

-- a colour ramp: stops, each { position = , color = }, from position 0 at its left to 1 at its right, each colour a text as a colour
-- element's, "#RRGGBB" or "#RRGGBBAA"; a bar of the colours, smooth between the stops, or with look = "steps" each stop's colour held to the
-- next, and a marker under the bar for each stop. A press on the bar adds a stop there, in the colour that the bar shows, and drags it; a
-- press on a marker chooses it and drags it; a marker dragged down off the bar, or Delete after it is chosen, takes the stop away, while two
-- stay. The plugin keeps which stop is chosen, as selected, its number, which onSelect gets at a press, so it shows that stop's colour and
-- place beside the ramp. onChange gets the stops at each change, with true second while a drag gives them, and onSubmit those that an edit
-- ends on (DESIGN 5)
function elements.gradient(stops, props)
  local node = element("gradient", props)
  ecs.check(node.id, "A gradient needs an id, which keeps its drag.")
  node.stops = inside.gradientStops(stops)
  return node
end

-- one of a few choices, side by side, or of a list of them in a popup
-- selected is the chosen one's number, from 1, and onChange gets the number of the one the user chooses, when it is another; two choices may
-- show the same, as their numbers tell them apart
local function choiceElement(elementType, selected, choices, props)
  local node = element(elementType, props)
  node.choices = choices or {}
  node.value = node.choices[selected]
  node.selected = node.value ~= nil and selected or nil

  -- a selector's or tabs' tooltips and keys may be lists, one for each choice, which its tooltip shows over that choice
  ecs.check(node.tooltips == nil or (type(node.tooltips) == "table" and elementType == "selector"), "A selector's or tabs' tooltips are a list of texts, one for each choice.")
  ecs.check(type(node.keys) ~= "table" or elementType == "selector", "A dropdown's keys are a text.")

  -- a selector's or tabs' choice is a label: a text, or a list of spans, which a node of its own lays out and draws as a button's, with
  -- the element's font, size and colour; a dropdown's choices are texts
  for i, choice in ipairs(node.choices) do
    if type(choice) == "table" then
      ecs.check(elementType == "selector", "A dropdown's choices are texts.")
      node.labels = node.labels or {}
      node.labels[i] = { spans = readLabel(choice), font = node.font, size = node.size, textScale = node.textScale, layout = {} }
    end
  end

  return node
end

function elements.selector(selected, choices, props)
  return choiceElement("selector", selected, choices, props)
end

-- tabs: a selector whose choices are headers of their natural widths from the left, with a line under the chosen one;
-- the panel shows below them what the chosen tab holds
function elements.tabs(selected, choices, props)
  local node = elements.selector(selected, choices, props)
  node.look = "tabs"
  return node
end

-- one of a list of choices, which a click opens in a popup
function elements.dropdown(selected, choices, props)
  local node = choiceElement("dropdown", selected, choices, props)
  node.fills = node.fills ~= false
  return node
end

-- a text that the user types: a line, or with wrap or maxLines as many as it takes at the field's width
function elements.field(text, props)
  local node = element("field", props)
  node.fills = node.fills ~= false
  node.text = tostring(text or "")
  readMaxLines(node)
  ecs.check(node.id, "A field needs an id, which keeps what is typed.")
  ecs.check(not (node.wrap and node.secret), "A secret holds one line, so it has no wrap.")
  return node
end

-- the number that a number field's text gives: a number, or a sum of numbers such as 32*4 or (10+2)/3, which Lua works out with
-- nothing else in reach; nil for any other text
local function readNumber(text)
  local number = tonumber(text)

  if number == nil and text:find("^[%d%.%s%+%-%*/%%%^%(%)eE]+$") then
    local chunk = load("return " .. text, "=number", "t", {})
    local ok, result = false, nil

    if chunk then
      ok, result = pcall(chunk)
    end

    if ok and type(result) == "number" and result == result and result ~= math.huge and result ~= -math.huge then
      number = result
    end
  end

  return number
end

-- a field for a number. What the user makes of it is kept from min to max if they are given and rounded to step if it is given: onChange
-- gets the number at each edit that is a number or a sum, and onSubmit at Return; Up and Down change it by step, or by 1, and give it to
-- both. A drag sideways gives onChange each number with true second, so a tool can show a value that is dragged and wait for the typed one's
-- Return. Without a number, nil, the field is empty, as for things whose numbers differ: what is typed is given as ever, and Up, Down and a drag,
-- which need a number to start from, do nothing. With optional = true the user may take the number away: onSubmit gets nil for an emptied field
function elements.number(value, props)
  local node = elements.field("", props)
  ecs.check(not node.wrap, "A number holds one line, so it has no wrap.")
  local onChange, onSubmit = node.onChange, node.onSubmit
  node.isNumber = true
  -- a number shows at most 3 digits after the point, unless the panel says otherwise, at the field's left as every field's text (DESIGN 5)
  node.digits = node.digits or 3
  ecs.check(node.digits == nil or (type(node.digits) == "number" and node.digits >= 0 and node.digits <= 14 and node.digits % 1 == 0),
    "A number's digits are a whole number from 0 to 14.")
  -- the field shows the number that it is given, also one that its limits and its step leave out, as a file may hold one
  node.value = numberOf(value)
  node.text = node.value and formatNumber(node.value) or ""

  node.onChange = function(text, dragging)
    local number = readNumber(text)

    if number ~= nil and onChange and snapNumber(node, number) ~= node.value then
      onChange(snapNumber(node, number), dragging == true)
    end
  end

  -- a text that is not a number keeps the field typing, as does an onSubmit that gives false, as a field's
  node.onSubmit = function(text)
    local number = readNumber(text)

    if number == nil then
      -- an empty field that is left empty changes nothing, and one that is emptied gives no number where it may
      local empty = not text:find("%S")

      if not empty or node.value == nil or not node.optional then
        return empty and node.value == nil
      end
    end

    if onSubmit then
      return onSubmit(number and snapNumber(node, number))
    end
  end

  return node
end

-- a field for the path of a file, with a button that opens the system's file dialog; dialog is "openFile", "saveFile" or "openFolder", and pattern
-- the extensions the dialog shows, such as "ttf;otf"; location is where the dialog starts, a folder or a file, else at the field's path; the
-- chosen path goes to onChange and onSubmit, as if it were typed and Return pressed, unless the panel closed while the dialog waited
function elements.path(text, props)
  props = props or {}
  ecs.check(props.id, "A path needs an id, which keeps what is typed.")
  local rowProps, fieldProps = { id = props.id .. ":path", gap = 4 }, { grow = 1 }

  -- the row takes the place the path has in its parent, and the field the rest of its props
  for name, value in pairs(props) do
    if name == "width" or name == "grow" or name == "stretch" or name == "slot" or name == "disabled" or name == "fills" then
      rowProps[name] = value
    elseif name ~= "dialog" and name ~= "pattern" and name ~= "location" then
      fieldProps[name] = value
    end
  end

  local function choose(path)
    if path ~= text and props.onChange then
      props.onChange(path)
    end

    if props.onSubmit then
      props.onSubmit(path)
    end
  end

  local browse = elements.button("…", { id = props.id .. ":browse", tooltip = "Browse", onClick = function()
    local host = vars.host
    local state = panelState(host)
    local filters = props.pattern and { { name = props.pattern, pattern = props.pattern } } or nil
    local location = props.location or (text ~= nil and text ~= "" and text) or nil
    local ok, message = ecs.dialog.show({ type = props.dialog or "openFile", filters = filters, location = location }, function(files)
      -- the panel may be closed by now, or another since its plugin reloaded
      if files and files[1] and isOpen(host, state) then
        context.within(host, choose, files[1])
      end
    end)

    if not ok then
      ecs.log.warn(message or "Cannot show the file dialog.")
    end
  end })

  local node = elements.row(rowProps, { elements.field(text, fieldProps), browse })
  node.fills = node.fills ~= false
  return node
end

-- a field that narrows what a view shows, with a button that clears it while it holds a text; onChange gets the query at each edit, and
-- ui.matches tells the view which texts match it. The key of ui.find gives it the keys, and Escape clears it before taking them away.
-- results names the list that shows what matches, which Up and Down choose in while the search has the keys
function elements.search(query, props)
  props = props or {}
  local id = props.id or "search"
  query = tostring(query or "")
  local rowProps = { id = id .. ":search", gap = 4 }
  local fieldProps = { id = id, grow = 1, placeholder = "Search", tooltip = "Filter by typed words", keys = "{ui.find}" }

  -- the row takes the place the search has in its parent, and the field the rest of its props
  for name, value in pairs(props) do
    if name == "width" or name == "grow" or name == "stretch" or name == "slot" or name == "disabled" then
      rowProps[name] = value
    elseif name ~= "id" then
      fieldProps[name] = value
    end
  end

  fieldProps.placeholder ..= " ({ui.find})"
  local field = elements.field(query, fieldProps)
  ecs.check(not field.wrap, "A search holds one line, so it has no wrap.")
  field.isSearch = true
  local children = { field }

  if query ~= "" then
    children[2] = elements.button("\u{00D7}", { id = id .. ":clear", tooltip = "Clear the search", keys = "Escape", onClick = function()
      -- a search whose edits are kept is clear then; onSubmit may also open what is chosen, as Return does, so it gets the clear only without onChange
      if props.onChange then
        props.onChange("")
      elseif props.onSubmit then
        props.onSubmit("")
      end
    end })
  end

  return elements.row(rowProps, children)
end

function elements.key(combination, props)
  local node = element("key", props)
  -- as the user's keyboard labels it
  node.text = ecs.key.label(tostring(combination or ""))
  ecs.check(node.id, "A key element needs an id.")
  return node
end

function elements.image(source, props)
  local node = element("image", props)

  -- a path is read from its file; anything else is an image of draw, which the plugin made
  if type(source) == "string" then
    node.path = source
  else
    ecs.check(source ~= nil, "An image element needs a path or an image of draw.")
    node.picture = source
  end

  return node
end

-- a small picture, a line of text high, in its colour: one of the icons registered, ui's own, such as an eye, a padlock or a tool's mark,
-- or another plugin's (DESIGN 5)
function elements.icon(name, props)
  checkIcon(name)
  local node = element("icon", props)
  node.name = name
  return node
end

-- a property: a label and its controls on one row (DESIGN 5). The row is split at a fixed share, the label's part on the left, two fifths,
-- and the controls' part on the right, so the controls of every property start at one place, whatever the labels. A field, a number, a
-- path, a dropdown, a slider and a colour grow to fill the controls' part, sharing it when there are several; a check box or a button keeps
-- its width, at the part's right when nothing grows. A child with slot = "start", such as a lock, stands before the label, in the label's
-- part, and one with slot = "end", such as a reset, after the controls, taking its room from them. A label too long for its part goes on to a second line, and
-- is cut at its end; beside a column of controls, it stands beside the first. The tooltip is the label's, such as what the property means. A note, such as a setting's description, is a dimmed line under the row,
-- which wraps: the property is then a column of the two, which takes the id, the padding and the background
function elements.property(label, props, children)
  props = props or {}
  local rowProps = shallowCopy(props)
  rowProps.tooltip, rowProps.note = nil, nil

  -- with a note, the column of the row and the note is the property, which takes what is about the whole of it: data dropped anywhere on
  -- it goes to its onDrop, as on its row without one
  if props.note then
    rowProps.id, rowProps.padding, rowProps.background, rowProps.hoverBackground, rowProps.border = nil, nil, nil, nil, nil
    rowProps.disabled, rowProps.onDrop, rowProps.onDragOver, rowProps.onMenu, rowProps.grow = nil, nil, nil, nil, nil
  end

  rowProps.gap = rowProps.gap or 6
  rowProps.align = rowProps.align or "center"

  if rowProps.stretch == nil then
    rowProps.stretch = true
  end

  local gap = rowProps.gap
  local left = element("row", { width = 0, grow = 2, gap = gap, align = "center" }, {})
  local right = element("row", { width = 0, grow = 3, gap = gap, align = "center" }, {})
  local node = element("row", rowProps, { left, right })
  local middle, finish, grows = {}, {}, false
  local count = #(children or {})

  for place = 1, count do
    local child = children[place]

    if child then
      child.place = place

      if child.slot == "start" then
        left.children[#left.children + 1] = child
      else
        local into = child.slot == "end" and finish or middle

        if into == middle and child.grow == nil and child.width == nil
          and child.fills then
          child.grow = 1
        end

        child.leads = child.type == "column" or nil
        grows = grows or (into == middle and child.grow ~= nil and child.grow ~= 0 and child.grow ~= false)
        into[#into + 1] = child
      end
    end
  end

  local text = elements.text(type(label) == "table" and label or tostring(label or ""), { tooltip = props.tooltip, maxLines = 2, width = 0, grow = 1 })
  text.place = count + 1
  left.children[#left.children + 1] = text

  -- with nothing that grows, the controls stand at the part's right
  if not grows then
    local space = elements.space()
    space.place = count + 2
    right.children[#right.children + 1] = space
  end

  for _, child in ipairs(middle) do
    right.children[#right.children + 1] = child
  end

  for _, child in ipairs(finish) do
    right.children[#right.children + 1] = child
  end

  if props.note then
    return element("column", { id = props.id, padding = props.padding, background = props.background, hoverBackground = props.hoverBackground,
      border = props.border, gap = 2, stretch = true, grow = props.grow, disabled = props.disabled, onDrop = props.onDrop, onDragOver = props.onDragOver,
      onMenu = props.onMenu }, { node, elements.text(props.note, { style = styles.note, wrap = true }) })
  end

  return node
end

-- a notice's kinds: the icon it shows, and the colour of its icon and its text
inside.NOTICES = {
  info = { icon = "info", color = "textDim", text = "text" },
  done = { icon = "done", color = "accent", text = "text" },
  warning = { icon = "warning", color = "warning", text = "warning" },
  error = { icon = "error", color = "error", text = "error" },
}

-- a notice: a line of a kind, info, done, warning or error, with the kind's icon and colour, and its children, such as buttons that act on
-- it, at its right (DESIGN 5)
function elements.notice(kind, text, props, children)
  local look = inside.NOTICES[kind]
  ecs.check(look ~= nil, ("'%s' is not a notice's kind: info, done, warning or error."):format(tostring(kind)))
  props = props or {}
  local rowProps = shallowCopy(props)
  rowProps.gap = rowProps.gap or 6
  rowProps.align = rowProps.align or "start"

  if rowProps.stretch == nil then
    rowProps.stretch = true
  end

  local count = #(children or {})
  local node = element("row", rowProps, {})
  local icon = elements.icon(look.icon, { color = look.color })
  local words = elements.text(type(text) == "table" and text or tostring(text or ""), { color = look.text, wrap = true, grow = 1 })
  icon.place, words.place = count + 1, count + 2
  node.children[1], node.children[2] = icon, words

  for place = 1, count do
    local child = children[place]

    if child then
      child.place = place
      node.children[#node.children + 1] = child
    end
  end

  return node
end

function elements.space(props)
  local node = element("space", props)

  if node.grow == nil then
    node.grow = 1
  end

  return node
end

shared.snapNumber, shared.formatNumber, shared.spare, shared.element, shared.elements = snapNumber, formatNumber, spare, element, elements
shared.readNumber = readNumber
