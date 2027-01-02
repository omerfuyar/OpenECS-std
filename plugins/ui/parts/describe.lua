-- ui's descriptions, for plugins in C: building their elements and taking what their callbacks got (DESIGN 5).

local shared = require("parts.shared")

local ecs, PROPS, panelState, shallowCopy = shared.ecs, shared.PROPS, shared.panelState, shared.shallowCopy
local elements, services = shared.elements, shared.services

-- the functions of plugins in C that call their C callbacks, by the number ui.dispatcher gave each, which their descriptions name
services.callers = {}

-- a Lua function for a C function that a description gives as { caller, token }: it gives the C plugin's caller the token
-- and a table of what the callback gets, and gives back what the C function answered; nil for anything else
function services.callC(given)
  if type(given) ~= "table" then
    return nil
  end

  local call, token = services.callers[given.caller], given.token
  ecs.check(call ~= nil and type(token) == "string", "A described callback names a caller that ui.dispatcher gave, and its token.")
  return function(args)
    return call(token, args)
  end
end

-- a described element's C functions, as the Lua functions that its element takes: a list, a table and a tree give an item and where; another
-- element gives the place
function services.describedFunctions(props, items, board)
  local onDrag, onDragOver, onDrop, onMenu = services.callC(props.onDrag), services.callC(props.onDragOver), services.callC(props.onDrop), services.callC(props.onMenu)
  local onDraw = services.callC(props.onDraw)
  local id = props.id

  props.onDraw = onDraw and function(surface, room)
    onDraw({ surface = surface, room = room })
  end or nil

  -- an item's drag gives the item, and another element's its id
  props.onDrag = onDrag and function(item)
    local got = onDrag({ item = items and item or id })

    if got then
      return got.type, got.value
    end
  end or nil

  -- a C function's refusal that says why is a table of why, which Lua's gives as false and why
  local function answered(answer)
    if type(answer) == "table" then
      return false, answer.why
    end
    return answer
  end

  if items then
    props.onDragOver = onDragOver and function(item, where, dataType, value)
      return answered(onDragOver({ item = item, where = where, dataType = dataType, value = value }))
    end
    props.onDrop = onDrop and function(item, where, dataType, value)
      onDrop({ item = item, where = where, dataType = dataType, value = value })
    end
    props.onMenu = onMenu and function(item, x, y)
      onMenu({ item = item, x = x, y = y })
    end
  else
    -- a board gives the block under the place as the item, or none beside the blocks, as Lua gets nil, and another element its id, and where
    -- data lands beside it with dropBeside
    local function item(block)
      if board then
        return block
      end
      return id
    end
    props.onDragOver = onDragOver and function(dataType, value, x, y, at)
      return answered(onDragOver({ item = item(at), where = not board and at or nil, dataType = dataType, value = value, x = x, y = y }))
    end
    props.onDrop = onDrop and function(dataType, value, x, y, at)
      onDrop({ item = item(at), where = not board and at or nil, dataType = dataType, value = value, x = x, y = y })
    end
    props.onMenu = onMenu and function(x, y, block)
      onMenu({ item = item(block), x = x, y = y })
    end
  end
end

-- the callbacks of each type of element; a described element with an id keeps what they get, for ui.take, as its macro takes them at the next draw
local CALLBACKS = {
  button = { "onClick" },
  toggle = { "onChange" },
  slider = { "onChange", "onSubmit" },
  selector = { "onChange" },
  tabs = { "onChange" },
  dropdown = { "onChange" },
  number = { "onChange", "onSubmit" },
  key = { "onChange" },
  field = { "onChange", "onSubmit" },
  path = { "onChange", "onSubmit" },
  search = { "onChange", "onSubmit" },
  list = { "onSelect" },
  table = { "onSelect" },
  tree = { "onSelect", "onToggle", "onMark", "onRename" },
  board = { "onSelect", "onMove" },
  section = { "onChange" },
  color = { "onChange" },
  curve = { "onChange", "onSubmit" },
  gradient = { "onSelect", "onChange", "onSubmit" },
  timeline = { "onSelect", "onChange", "onSubmit", "onSeek" },
}

-- the callbacks that an element keeps only when its props have them as true, since they change how it behaves: a clicked column or row is
-- a button, a list with onClick or onOpen highlights the item under the pointer and gives Return to them, a dropdown with onOpen opens no
-- choices, a field with onCancel submits a changed text also when the user leaves it, a drag with onCancel gives nothing back at Escape, and a
-- graph with onHover lights the bar under the pointer
local ASKED = {
  column = { "onClick" },
  row = { "onClick" },
  list = { "onClick", "onOpen" },
  table = { "onClick", "onOpen", "onSort" },
  tree = { "onClick", "onOpen" },
  board = { "onOpen", "onConnect" },
  dropdown = { "onOpen" },
  field = { "onCancel" },
  number = { "onCancel" },
  slider = { "onCancel" },
  curve = { "onCancel" },
  gradient = { "onCancel" },
  timeline = { "onCancel" },
  graph = { "onHover" },
}

-- what each type's element function takes besides its props: its children, a value, choices, columns and rows, or nodes; the others take a value
local TAKES = {
  column = "children", row = "children", scroll = "children", list = "children",
  selector = "choices", tabs = "choices", dropdown = "choices",
  table = "table", tree = "tree", section = "section", property = "property", notice = "notice", separator = "none", space = "none", board = "board", block = "block", frame = "block",
  timeline = "timeline",
}

-- an element from a description, built with the element functions, as Lua code builds it
local function build(panel, description)
  local props = shallowCopy(description.props)

  -- a prop ui does not know is a mistake of the code that describes, such as a name that ui.h and ui no longer share
  for name in pairs(props) do
    if not PROPS[name] or PROPS[name] == "lua" then
      ecs.check(false, ("A described '%s' has the prop '%s', which ui does not know."):format(tostring(description.type), tostring(name)))
    end
  end

  local elementType = description.type

  -- a pin's id is its value, which its callbacks give C as the item
  if elementType == "pin" then
    props.id = description.value
  end

  services.describedFunctions(props, elementType == "list" or elementType == "table" or elementType == "tree", elementType == "board" or elementType == "timeline")
  -- a list that C gives no place for its chosen item chooses nothing
  local callbacks = shallowCopy(description.chooses ~= false and CALLBACKS[elementType] or {})

  for _, callback in ipairs(ASKED[elementType] or {}) do
    if props[callback] == true then
      callbacks[#callbacks + 1] = callback
    end
  end

  -- a field, a number or a path with valid = false refuses the submit, as a Lua onSubmit that returns false does
  local refuses = (elementType == "field" or elementType == "number" or elementType == "path") and props.valid == false

  for _, callback in ipairs(callbacks) do
    local id = props.id
    props[callback] = nil

    if refuses and callback == "onSubmit" then
      props.onSubmit = function()
        return false
      end
    elseif id then
      -- onToggle gets a node's new state second, onRename its name, onChange whether a drag gave the value, and onMark a mark's id second and
      -- its new state third
      props[callback] = function(value, second, third, fourth)
        local taken = panelState(panel).taken

        if callback == "onMark" then
          taken[id .. "\0" .. callback] = { value = value, mark = second, on = third }
        elseif callback == "onRename" then
          taken[id .. "\0" .. callback] = { value = value, name = second }
        elseif elementType == "timeline" and callback ~= "onSeek" then
          -- a mark's id, and its time
          taken[id .. "\0" .. callback] = { value = value, at = second }
        elseif callback == "onSelect" then
          -- a choice: an item's number, or a node's or a block's id, how the press chose it, and those between
          taken[id .. "\0" .. callback] = { value = value, how = second, between = third }
        elseif callback == "onConnect" then
          taken[id .. "\0" .. callback] = { from = value, to = second, x = third, y = fourth }
        elseif elementType == "dropdown" and callback == "onOpen" then
          taken[id .. "\0" .. callback] = { x = value, y = second }
        elseif (elementType == "slider" or elementType == "number") and value == nil then
          -- Escape during the drag of a slider that had no value, or an emptied number that is optional: none, which is a NAN in C
          taken[id .. "\0" .. callback] = { value = 0 / 0 }
        elseif callback == "onChange" or callback == "onSeek" then
          taken[id .. "\0" .. callback] = { value = value, dragging = second == true }
        else
          taken[id .. "\0" .. callback] = { value = value, open = second }
        end

        panel:redraw()
      end
    end
  end

  -- a described text with a link keeps the link a click gave, under its id, or under "" without one, so a panel takes the links of every text,
  -- such as markdown's; a text without a link takes no keys
  if elementType == "text" and type(description.value) == "table" then
    for _, span in ipairs(description.value) do
      if type(span) == "table" and span.link then
        local key = (props.id or "") .. "\0onLink"

        props.onLink = function(value)
          panelState(panel).taken[key] = { value = value }
          panel:redraw()
        end

        break
      end
    end
  end

  local takes = TAKES[elementType]
  local make = elements[elementType]
  if not make then
    ecs.check(false, ("There is no element of type '%s'."):format(tostring(elementType)))
  end

  if takes == "children" then
    local children = {}

    for i, child in ipairs(description.children or {}) do
      children[i] = build(panel, child)
    end

    -- a list of which several items may be chosen gives them all, as a table does below
    props.selected = elementType == "list" and description.selected or props.selected
    return make(props, children)
  elseif takes == "choices" then
    return make(description.selected, description.choices, props)
  elseif takes == "table" then
    props.selected = description.selected or props.selected
    return make(description.columns, description.rows, props)
  elseif takes == "tree" then
    props.open, props.selected = description.open, description.selected
    return make(description.nodes, props)
  elseif takes == "section" then
    local children = {}

    for i, child in ipairs(description.children or {}) do
      children[i] = build(panel, child)
    end

    props.open = description.open
    return make(description.value, props, children)
  elseif takes == "property" or takes == "notice" then
    local children = {}

    for i, child in ipairs(description.children or {}) do
      children[i] = build(panel, child)
    end

    if takes == "notice" then
      return make(description.kind, description.value, props, children)
    end

    return make(description.value, props, children)
  elseif takes == "none" then
    return make(props)
  elseif takes == "timeline" then
    -- a strip that C gives no place for where it plays takes no time from its ruler
    props.onSeek = props.at ~= nil and props.onSeek or nil
    props.length = props.length or 0
    return make(description.marks, props)
  elseif takes == "board" or takes == "block" then
    -- a block's place is in its description, and a board's chosen blocks are those whose descriptions say so
    local children, chosen = {}, {}

    for i, child in ipairs(description.children or {}) do
      children[i] = build(panel, child)

      if child.chosen then
        chosen[#chosen + 1] = child.props and child.props.id
      end
    end

    if takes == "board" then
      -- an arrow says whether it is chosen, as a block does
      for _, arrow in ipairs(description.arrows or {}) do
        if arrow.chosen then
          chosen[#chosen + 1] = arrow.id
        end
      end

      props.wires, props.arrows, props.selected = description.wires, description.arrows, chosen
    else
      props.x, props.y = description.x, description.y
    end

    return make(props, children)
  end

  return make(description.value, props)
end

-- builds the elements of a description and shows them
function services.showDescription(panel, surface, description)
  services.show(panel, surface, build(panel, description))
end

-- the element of a description, which UI_DESCRIBE gives, so another plugin places it among its own elements, as the viewer places a view's;
-- an element is given as it is, as a description always has props and an element never has
function services.build(panel, root)
  if type(root) == "table" and root.props ~= nil then
    return build(panel, root)
  end
  return root
end

-- takes what a callback of a described element got since the last draw, or nil if it did not run
function services.take(panel, id, callback)
  local taken = panelState(panel).taken
  local key = (id or "") .. "\0" .. callback
  local got = taken[key]
  taken[key] = nil
  return got
end
