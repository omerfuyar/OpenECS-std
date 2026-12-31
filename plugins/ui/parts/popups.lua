-- ui's what events share, and the popups of dropdowns and colours (DESIGN 5).

local shared = require("parts.shared")

local ecs, ffi, draw, size, panelState, fontSizeOf = shared.ecs, shared.ffi, shared.draw, shared.size, shared.panelState, shared.fontSizeOf
local fontOf, matchesQuery, board, inside, lineHeight = shared.fontOf, shared.matchesQuery, shared.board, shared.inside, shared.lineHeight
local clamp, shallowCopy, isEnter, element, elements = shared.clamp, shared.shallowCopy, shared.isEnter, shared.element, shared.elements
local contains, readColor, findById, context, isOpen = shared.contains, shared.readColor, shared.findById, shared.context, shared.isOpen

-- calls a callback of an element, if it has one
local function call(callback, ...)
  if callback then
    callback(...)
  end
end

-- calls a callback of an element from what the element opened, such as a popup, a menu or the screen's colour, as an event of the element's own panel
-- does: ui.panel gives that panel there, and ui.redraw draws it (DESIGN 5)
local function callIn(panel, callback, value)
  context.within(panel, call, callback, value)
end

-- asks the core for the next key press, before the prefix and the bindings (OpenECS DESIGN 7.4), for a key element that waits for one, or for a drag
-- that Escape ends, or says that the panel waits no more. A popup has the keys as it is
function inside.waitForKey(panel, state, waits)
  if not state.popup then
    panel:takeNextKey(waits)
  end
end

-- ends the editing of a field or key element
local function stopEditing(panel, state)
  if state.editing then
    -- a field with more lines than it shows starts at its first one again
    state.scroll[state.editing] = nil
    state.editing, state.typed, state.cursorPosition, state.anchor, state.selecting = nil, nil, nil, nil, nil
    state.typedAcross, state.cursorMoved, state.textBefore, state.asked = nil, nil, nil, nil
    panel:setTextInput(false)
    inside.waitForKey(panel, state, false)
    panel:redraw()
  end
end

-- whether an edited field's text is another than it was. A plugin that keeps each edit has the text, so the field says no then, unless it has
-- onCancel, as each of its edits ends in onSubmit or in onCancel
local function textChanged(state, field)
  return state.typed ~= (field.onCancel and state.textBefore or field.text)
end

-- ends the editing of a field that the user leaves, by a press elsewhere, the focus of another panel or another field: a changed text
-- goes to onSubmit, as Return gives it, after the editing ends, so a text that onSubmit refuses is dropped; a search's goes nowhere, as
-- its Return goes to a result. Escape and Return end it otherwise. onCancel runs when no text was taken.
local function leaveField(panel, state)
  local edited = state.editing and findById(state.root, state.editing)
  local typed, changed = state.typed, edited and textChanged(state, edited)
  stopEditing(panel, state)

  if edited and edited.type == "field" and not edited.isSearch then
    local submits = edited.onSubmit and changed

    if not submits or edited.onSubmit(typed) == false then
      call(edited.onCancel)
    end
  end
end

-- the text of a key press as a key combination, such as "Ctrl+Shift+P"
local function combination(event)
  local parts = {}

  for _, modifier in ipairs({ "ctrl", "shift", "alt", "super" }) do
    if event[modifier] then
      parts[#parts + 1] = modifier:sub(1, 1):upper() .. modifier:sub(2)
    end
  end

  parts[#parts + 1] = event.key
  return table.concat(parts, "+")
end

-- the keys that are only modifiers, by SDL's names; ModeSwitch is AltGr
local MODIFIER_KEYS = { ["Left Ctrl"] = true, ["Right Ctrl"] = true, ["Left Shift"] = true, ["Right Shift"] = true, ["Left Alt"] = true, ["Right Alt"] = true, ["Left GUI"] = true, ["Right GUI"] = true, ModeSwitch = true }

-- the text that a key adds to a dropdown's search: a key of one character, or Space; Shift gives - as _
local function searchCharacter(event)
  if event.key == "Space" then
    return " "
  elseif #event.key == 1 and not event.ctrl and not event.alt and not event.super then
    return event.shift and event.key == "-" and "_" or event.key:lower()
  end
end

-- opens a dropdown's choices below it, in a popup of ui's elements (ui.popup): a list of rows, which a click or Return chooses one of, as
-- a list's item. Typing searches: the popup shows what is typed in its first row, and below it only the choices that hold it, whatever
-- their case; Backspace takes a character off. With `folders`, a separator such as ".", the choices are paths: a panel's dropdown opens
-- the core's menu by folder instead, and a popup's shows one folder at a time, its folders first, which a click, Return or Right opens in
-- place, and a first row that goes back to the folder above, as Left and Backspace do; a search looks in every folder, and shows the whole
-- paths. A panel's dropdown with onOpen opens nothing itself: it gives the place below it, where its tool opens a menu of its own
local function openDropdown(panel, state, node)
  -- the popup outlives the element, which the panel's next show recycles, so it keeps a copy
  node = shallowCopy(node)
  node.layout = shallowCopy(node.layout)

  if node.onOpen and not state.popup then
    local x, y, _, height = board.panelRect(node)
    call(node.onOpen, x * state.scale, (y + height) * state.scale)
    return
  end

  local all = node.choices

  if #all == 0 then
    return
  end

  local box = node.layout
  -- a dropdown on a board shows its choices at the board's zoom, as wide as it shows and in its text's size there
  local zoom = box.board and box.board.layout.view.zoom or 1
  local textSize = fontSizeOf(node) * zoom
  node.size = textSize
  local font = fontOf(node)
  -- a row is a line of text with paddingY above and below it, as the row element that shows it measures
  local rowHeight = lineHeight(font, textSize) + 2 * size.paddingY
  local width = box.width * zoom
  local scale = state.scale
  local separator = type(node.folders) == "string" and node.folders ~= "" and node.folders or nil

  -- with folders, in a panel, the choices are the core's menu below the dropdown, a submenu for each folder, its folders before its choices,
  -- as every long list of the tool is, where typing searches every folder (DESIGN 5); a popup has no such menu, and shows a folder at a time
  if separator and not state.popup then
    local function level()
      return { folders = {}, byName = {}, leaves = {} }
    end

    local root = level()

    for index, choice in ipairs(all) do
      local text, at, start = tostring(choice), root, 1

      while true do
        local found = text:find(separator, start, true)

        if not found then
          break
        end

        local name = text:sub(start, found - 1)

        if not at.byName[name] then
          at.byName[name] = level()
          at.folders[#at.folders + 1] = name
        end

        at, start = at.byName[name], found + #separator
      end

      at.leaves[#at.leaves + 1] = {
        label = text:sub(start),
        checked = index == node.selected or nil,
        onClick = function()
          if index ~= node.selected then
            callIn(panel, node.onChange, index)
          end

          panel:redraw()
        end,
      }
    end

    local function entries(from)
      local list = {}

      for _, name in ipairs(from.folders) do
        list[#list + 1] = { label = name, entries = entries(from.byName[name]) }
      end

      for _, leaf in ipairs(from.leaves) do
        list[#list + 1] = leaf
      end

      return list
    end

    local x, y, _, height = board.panelRect(node)
    panel:openMenuAt(entries(root), x * scale, (y + height) * scale)
    return
  end

  local hover = 1
  local typed = ""
  local folder = ""
  -- the rows below the search's: { label, choice } for a choice, by its number, { label, folder } for a folder, and { label, back = true }
  local rows = {}
  local popup
  -- a popup no taller than the room above or below the dropdown in its window, whichever is larger: it shows `limit` rows, and its
  -- list scrolls the others, with the wheel and the keys, as every list does
  local limit = math.huge
  -- a dropdown in a popup does not know where the popup is in its window, and shows every row
  local place = not state.popup and panel.place or nil

  if place and place.windowHeight > 0 then
    local _, shownY, _, shownHeight = board.panelRect(node)
    local below = place.windowHeight - place.y - (shownY + shownHeight) * scale
    local above = place.y + shownY * scale
    limit = math.max(1, math.floor(math.max(below, above) / scale / rowHeight))
  end

  -- the folder that holds a path, "" for the top, and the path's last part
  local function split(path)
    local at, last = path:find(separator, 1, true), nil

    while at do
      last = at
      at = path:find(separator, at + 1, true)
    end

    if not last then
      return "", path
    end

    return path:sub(1, last - 1), path:sub(last + #separator)
  end

  -- the parts of a choice's path below the open folder, or nil for a choice outside it
  local function below(choice)
    local text = tostring(choice)

    if folder == "" then
      return text
    end

    local start = folder .. separator
    return text:sub(1, #start) == start and text:sub(#start + 1) or nil
  end

  local function fill()
    rows = {}

    if typed ~= "" or not separator then
      for index, choice in ipairs(all) do
        if matchesQuery(typed, choice) then
          rows[#rows + 1] = { label = tostring(choice), choice = index }
        end
      end

      return
    end

    if folder ~= "" then
      local above, name = split(folder)
      rows[#rows + 1] = { label = name, back = true, folder = above }
    end

    local seen, leaves = {}, {}

    for index, choice in ipairs(all) do
      local rest = below(choice)

      if rest then
        local at = rest:find(separator, 1, true)

        if at then
          local name = rest:sub(1, at - 1)

          if not seen[name] then
            seen[name] = true
            rows[#rows + 1] = { label = name, folder = folder == "" and name or folder .. separator .. name }
          end
        else
          leaves[#leaves + 1] = { label = rest, choice = index }
        end
      end
    end

    for _, leaf in ipairs(leaves) do
      rows[#rows + 1] = leaf
    end
  end

  -- the rows above the choices: one for what is typed, while something is, and one that says that nothing matches it, while nothing does
  local function top()
    return typed ~= "" and (#rows == 0 and 2 or 1) or 0
  end

  local function height()
    return rowHeight * math.max(1, math.min(#rows + top(), limit))
  end

  -- the list's offset that shows the hovered row, the list being as tall as the rows that fit below the search's
  local function showHover()
    local room = math.max(1, limit - top())
    local skip = clamp(0, math.max(0, hover - room), math.max(0, #rows - room))
    panelState(popup).scroll.choices = skip * rowHeight
  end

  -- shows the rows again, hovering the first that is not the way back, or the given one
  local function refill(hovered)
    fill()
    hover = hovered or ((rows[1] and rows[1].back and rows[2]) and 2 or 1)
    showHover()
    popup:setSize(width, height())
    popup:redraw()
  end

  local function open(to)
    local from = folder
    folder = to
    fill()
    local hovered

    -- back in the folder above, the folder that was open is hovered
    for i, row in ipairs(rows) do
      if not row.back and row.folder == from then
        hovered = i
      end
    end

    refill(hovered)
  end

  local function choose(index)
    local row = rows[index]

    if row == nil then
      return
    elseif row.choice == nil then
      open(row.folder)
      return
    end

    popup:close()

    if row.choice ~= node.selected then
      callIn(panel, node.onChange, row.choice)
    end

    panel:redraw()
  end

  -- a row: the way back has a mark that points left before its folder's name, a folder one that points right at its end, and the
  -- chosen value is in the accent colour
  local function rowElement(row)
    local children = { elements.space({ width = size.paddingX - size.paddingY, grow = 0 }) }

    if row.back then
      local mark = element("disclosure", nil)
      mark.left = true
      children[#children + 1] = mark
    end

    local color = row.back and "textDim" or row.choice ~= nil and row.choice == node.selected and "accent" or nil
    children[#children + 1] = elements.text(row.label, { color = color, size = node.size, font = node.font, grow = 1 })

    if row.choice == nil and not row.back then
      children[#children + 1] = element("disclosure", { open = false })
    end

    children[#children + 1] = elements.space({ width = size.paddingX - size.paddingY, grow = 0 })
    return elements.row({ padding = size.paddingY }, children)
  end

  -- the chosen one's folder is open first, with it hovered
  if separator and node.value ~= nil then
    folder = split(tostring(node.value))
  end

  fill()

  for i, row in ipairs(rows) do
    if row.choice ~= nil and row.choice == node.selected then
      hover = i
    end
  end

  local message
  local anchor = board.anchor(node, scale)
  popup, message = inside.popup(panel, {
    anchor = anchor,
    width = width,
    height = height(),
    -- the list has the keys: Up and Down move the hover, and Return chooses
    edit = "choices",
    closed = function()
      if state.dropdown and state.dropdown.popup == popup then
        state.dropdown = nil
      end
    end,
    view = function()
      local items, shown = {}, {}

      -- the rows it shows, which a test reads
      for i, row in ipairs(rows) do
        items[i] = { label = row.label, chosen = i == hover }
        shown[i] = rowElement(row)
      end

      popup:setItems(items)
      local list = elements.list({ id = "choices", selected = hover, onSelect = function(index)
        hover = index
      end, onClick = choose }, shown)

      return elements.column({ grow = 1 }, {
        typed ~= "" and elements.row({ id = "typed", padding = size.paddingY }, {
          elements.space({ width = size.paddingX - size.paddingY, grow = 0 }),
          elements.text(typed, { color = "textDim", size = node.size, font = node.font, grow = 1 }),
        }),
        typed ~= "" and #rows == 0 and elements.row({ id = "none", padding = size.paddingY }, {
          elements.space({ width = size.paddingX - size.paddingY, grow = 0 }),
          elements.text("Nothing matches", { color = "textDim", size = node.size, font = node.font, grow = 1 }),
        }),
        list,
      })
    end,
    -- the keys that the list does not take: Right opens a folder, Left and Backspace go up, and the others search
    event = function(event)
      if event.type ~= "keyDown" then
        return
      elseif event.key == "Right" and rows[hover] and rows[hover].choice == nil and not rows[hover].back then
        choose(hover)
      elseif (event.key == "Left" or event.key == "Backspace") and typed == "" and separator and folder ~= "" then
        open(rows[1].folder)
      elseif event.key == "Backspace" and typed ~= "" then
        typed = typed:sub(1, -2)
        refill()
      elseif searchCharacter(event) then
        typed ..= searchCharacter(event)
        refill()
      end
    end,
  })

  if not popup then
    ecs.log.warn(message or "Cannot open the choices.")
    return
  end

  -- the choices close when the dropdown moves or goes, as when its panel scrolls or its board pans or zooms (services.show)
  state.dropdown = { popup = popup, id = node.id, anchor = anchor }
  showHover()
end

-- a colour typed in the picker as "#RRGGBB", with alpha "#RRGGBBAA", or "#RGB", with or without "#", as readColor reads it, or nil
function inside.typedColor(typed, withAlpha)
  local hex = tostring(typed):gsub("%s", ""):gsub("^#", "")

  if hex:match("^%x%x%x$") then
    hex = hex:gsub("%x", "%0%0")
  end

  if hex:match("^%x%x%x%x%x%x$") or (withAlpha and hex:match("^%x%x%x%x%x%x%x%x$")) then
    return "#" .. hex:upper()
  end

  return nil
end

-- red, green and blue from 0 to 1 of a hue, a saturation and a value, each from 0 to 1
local function hsvToRgb(hue, saturation, value)
  local sector = (hue % 1) * 6
  local whole = math.floor(sector)
  local low, falling, rising = value * (1 - saturation), value * (1 - saturation * (sector - whole)), value * (1 - saturation * (1 - sector + whole))
  local channels = ({
    { value, rising, low }, { falling, value, low }, { low, value, rising }, { low, falling, value }, { rising, low, value }, { value, low, falling },
  })[whole % 6 + 1]
  return channels[1], channels[2], channels[3]
end

-- a hue, a saturation and a value, each from 0 to 1, of red, green and blue from 0 to 1
local function rgbToHsv(red, green, blue)
  local high, low = math.max(red, green, blue), math.min(red, green, blue)
  local range = high - low
  local hue = 0

  if range > 0 and high == red then
    hue = ((green - blue) / range) % 6
  elseif range > 0 and high == green then
    hue = (blue - red) / range + 2
  elseif range > 0 then
    hue = (red - green) / range + 4
  end

  return hue / 6, high > 0 and range / high or 0, high
end

-- a picker's sizes, in layout units: the square of saturation and value, the bars of hue and alpha beside and below it, and the room between
-- them; how far an arrow key moves in the square or a bar, of its length; and the arrow keys' directions, down being positive, as in the surface
local PICKER = { square = 160, bar = 16, gap = 8, step = 1 / 32, arrows = { Left = { -1, 0 }, Right = { 1, 0 }, Up = { 0, -1 }, Down = { 0, 1 } } }

-- a pixel of an image of draw, from red, green and blue from 0 to 1
local function pixelOf(red, green, blue)
  return 0xFF000000 | math.floor(red * 255 + 0.5) << 16 | math.floor(green * 255 + 0.5) << 8 | math.floor(blue * 255 + 0.5)
end

-- the pictures of a colour element's picker, each an image of draw with a pixel for each of the surface's, which an image element shows at
-- its size: the square of saturation and value at the hue, saturation growing to the right and value upwards, with a ring at the colour;
-- the hue bar, from red at the top round to red at the bottom, with a line at the hue; and the alpha bar, which fades the colour from
-- transparent on its left to opaque on its right, over white and black halves, with a line at the alpha. The ring is dark on a light colour
-- and light on a dark one, and the lines are in the colour of text
local function pickerImages(hue, saturation, value, alpha, scale)
  local side, bar = math.floor(PICKER.square * scale + 0.5), math.floor(PICKER.bar * scale + 0.5)
  local long = math.floor((PICKER.square + PICKER.gap + PICKER.bar) * scale + 0.5)
  local thin = math.max(1, math.floor(scale + 0.5))
  local red, green, blue = readColor(ecs.setting.get("ecs.colorText"))
  local line = pixelOf((red or 255) / 255, (green or 255) / 255, (blue or 255) / 255)

  local square = ffi.new("uint32_t[?]", side * side)
  local ringX, ringY = saturation * (side - 1), (1 - value) * (side - 1)
  local outer, inner = 5 * scale, 3 * scale
  local ring = value > 0.5 and 0xFF000000 or 0xFFFFFFFF

  for y = 0, side - 1 do
    for x = 0, side - 1 do
      local distance = math.sqrt((x - ringX) ^ 2 + (y - ringY) ^ 2)
      square[y * side + x] = (distance <= outer and distance >= inner) and ring or pixelOf(hsvToRgb(hue, x / (side - 1), 1 - y / (side - 1)))
    end
  end

  local hues = ffi.new("uint32_t[?]", bar * side)
  local hueY = math.floor(hue * side)

  for y = 0, side - 1 do
    local pixel = math.abs(y - hueY) < thin and line or pixelOf(hsvToRgb(y / side, 1, 1))

    for x = 0, bar - 1 do
      hues[y * bar + x] = pixel
    end
  end

  local alphas = ffi.new("uint32_t[?]", long * bar)
  local alphaX = math.floor(alpha / 255 * long)
  local r, g, b = hsvToRgb(hue, saturation, value)

  for x = 0, long - 1 do
    local opacity, under = x / (long - 1), x < long / 2 and 1 or 0
    local pixel = math.abs(x - alphaX) < thin and line or pixelOf(under + (r - under) * opacity, under + (g - under) * opacity, under + (b - under) * opacity)

    for y = 0, bar - 1 do
      alphas[y * long + x] = pixel
    end
  end

  return draw.newImage(side, side, square), draw.newImage(bar, side, hues), draw.newImage(long, bar, alphas)
end

-- opens a colour element's picker below it, in a popup of ui's elements (ui.popup): a square of saturation and value, a hue bar beside it,
-- an alpha bar below it with alpha = true, each an image element, and a field of the colour's text, which takes a typed colour at Return; a press and a drag change the colour, which the
-- popup shows, and the colour a press ends on goes to onChange. The arrows move saturation and value, and with Shift, Up and Down the hue and
-- Left and Right the alpha; each goes to onChange. Return closes it. The button beside the field lets the user take a colour from the screen
local function openColorPicker(panel, state, node)
  -- the popup outlives the element, which the panel's next show recycles, so it keeps a copy
  node = shallowCopy(node)
  node.layout = shallowCopy(node.layout)

  local red, green, blue, alpha = readColor(node.value)
  red, green, blue, alpha = red or 0, green or 0, blue or 0, alpha or 255
  local hue, saturation, value = rgbToHsv(red / 255, green / 255, blue / 255)
  alpha = node.alpha and alpha or 255
  local width = PICKER.square + PICKER.gap + PICKER.bar + 2 * PICKER.gap
  local textSize = fontSizeOf(node)
  local line = lineHeight(fontOf(node), textSize)
  local height = PICKER.square + 3 * PICKER.gap + line + 2 * size.paddingY + (node.alpha and PICKER.bar + PICKER.gap or 0)
  local box, scale = node.layout, state.scale
  -- the pictures, and what they were made for, so they are made again only when the colour or the scale changes
  local pictures, madeFor = {}, nil
  local dragging
  local popup
  -- whether the hex field's typed text is a colour, which its outline shows
  local typedValid = true

  local function text()
    local r, g, b = hsvToRgb(hue, saturation, value)
    local color = ("#%02X%02X%02X"):format(math.floor(r * 255 + 0.5), math.floor(g * 255 + 0.5), math.floor(b * 255 + 0.5))
    return node.alpha and color .. ("%02X"):format(alpha) or color
  end

  -- the colour onChange gave last, so a press that ends on the same colour gives nothing
  local given = node.value:upper()

  local function change()
    if text() ~= given then
      given = text()
      callIn(panel, node.onChange, given)
    end
  end

  local open = true

  local function free()
    open = false

    for _, picture in ipairs(pictures) do
      draw.freeImage(picture)
    end
  end

  -- takes a colour that was typed or picked from the screen; the alpha stays when it has none
  local function take(red8, green8, blue8, alpha8)
    hue, saturation, value = rgbToHsv(red8 / 255, green8 / 255, blue8 / 255)
    alpha = node.alpha and (alpha8 or alpha) or 255
    typedValid = true
    change()
    panel:redraw()

    if open then
      popup:redraw()
    end
  end

  -- lets the user take a colour from the screen with the next click; the picker, and even the panel or the popup of its element, may be closed by then
  local function pickFromScreen()
    local shown, why = ecs.dialog.pickColor(function(color)
      if color and isOpen(panel, state) then
        local r, g, b = readColor(color)
        take(r, g, b)
      end
    end)

    if not shown then
      ecs.log.warn(why or "Cannot pick a colour.")
    end
  end

  -- a press chooses the part it is on: the square, the hue bar or the alpha bar; the press and a drag after it change that part, by where
  -- the pointer is on it
  local function pick(pixelX, pixelY)
    local root = panelState(popup).root
    local x, y = pixelX / scale, pixelY / scale

    if not dragging then
      for _, part in ipairs({ "square", "hue", "alpha" }) do
        local found = root and findById(root, part)
        dragging = dragging or (found and contains(found, x, y) and part) or nil
      end
    end

    local part = dragging and findById(root, dragging)

    if not part then
      return
    end

    local partX, partY = (x - part.layout.x) / part.layout.width, (y - part.layout.y) / part.layout.height

    if dragging == "square" then
      saturation, value = clamp(partX, 0, 1), clamp(1 - partY, 0, 1)
    elseif dragging == "hue" then
      hue = clamp(partY, 0, 0.9999)
    else
      alpha = math.floor(clamp(partX, 0, 1) * 255 + 0.5)
    end

    popup:redraw()
  end

  local message
  popup, message = inside.popup(panel, {
    anchor = board.anchor(node, scale),
    width = width,
    height = height,
    view = function(surface)
      scale = surface.scale
      local wanted = ("%s %s %s %s %s"):format(hue, saturation, value, alpha, scale)

      -- the new pictures are made before the old are freed, so the show never meets a freed one
      if wanted ~= madeFor then
        local old = pictures
        pictures, madeFor = { pickerImages(hue, saturation, value, alpha, scale) }, wanted

        for _, picture in ipairs(old) do
          draw.freeImage(picture)
        end
      end

      local square, hues, alphas = element("image", { id = "square" }), element("image", { id = "hue" }), node.alpha and element("image", { id = "alpha" })
      square.picture, hues.picture = pictures[1], pictures[2]

      if alphas then
        alphas.picture = pictures[3]
      end

      return elements.column({ padding = PICKER.gap, gap = PICKER.gap, grow = 1 }, {
        elements.row({ gap = PICKER.gap }, { square, hues }),
        alphas,
        elements.row({ gap = PICKER.gap }, {
          -- the colour's text, as onChange will get it, which takes a typed colour too: #RRGGBB, #RRGGBBAA or #RGB, with or without #
          elements.field(text(), { id = "hex", grow = 1, size = textSize, font = node.font, valid = typedValid,
            tooltip = "Hex colour (#RRGGBB" .. (node.alpha and " or #RRGGBBAA" or "") .. "); press Enter to apply",
            onChange = function(typed)
              typedValid = inside.typedColor(typed, node.alpha) ~= nil
            end,
            onSubmit = function(typed)
              local r, g, b, a = readColor(inside.typedColor(typed, node.alpha))

              if not r then
                return false
              end

              take(r, g, b, a or 255)
            end }),
          elements.button({ elements.icon("eyedropper") }, { id = "screen", size = textSize, font = node.font, tooltip = "Pick a colour from the screen",
            onClick = pickFromScreen }),
        }),
      })
    end,
    event = function(event)
      if event.type == "pointerDown" and event.button == 1 then
        dragging = nil
        pick(event.x, event.y)
      elseif event.type == "pointerMove" and dragging then
        pick(event.x, event.y)
      elseif event.type == "pointerUp" and event.button == 1 and dragging then
        dragging = nil
        change()
        panel:redraw()
      elseif event.type == "keyDown" and isEnter(event) then
        popup:close()
      elseif event.type == "keyDown" and PICKER.arrows[event.key] then
        local dx, dy = PICKER.arrows[event.key][1] * PICKER.step, PICKER.arrows[event.key][2] * PICKER.step

        if event.shift and dy ~= 0 then
          hue = clamp(hue + dy, 0, 0.9999)
        elseif event.shift and node.alpha then
          alpha = math.floor(clamp(alpha / 255 + dx, 0, 1) * 255 + 0.5)
        elseif not event.shift then
          saturation, value = clamp(saturation + dx, 0, 1), clamp(value - dy, 0, 1)
        end

        change()
        popup:redraw()
        panel:redraw()
      end
    end,
    closed = free,
  })

  if not popup then
    ecs.log.warn(message or "Cannot open the colour picker.")
  end
end

shared.textChanged = textChanged
shared.call, shared.stopEditing, shared.leaveField, shared.combination = call, stopEditing, leaveField, combination
shared.MODIFIER_KEYS, shared.openDropdown, shared.openColorPicker = MODIFIER_KEYS, openDropdown, openColorPicker
