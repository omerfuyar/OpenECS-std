-- ui's key elements that ask before they take a key that runs something already (DESIGN 5).

local shared = require("parts.shared")

local ecs, elements, inside, call = shared.ecs, shared.elements, shared.inside, shared.call
local findById, findAround, stopEditing = shared.findById, shared.findAround, shared.stopEditing

-- the most functions that a question names, before it counts the others
local NAMED = 3

-- where a binding of a scope works, as a question says it: everywhere, in every panel of a plugin, or in a panel type's panels
local function whereWorks(scope)
  if scope == nil then
    return "everywhere"
  elseif not scope:find(".", 1, true) then
    return "in every panel of " .. scope
  end

  for _, panelType in ipairs(ecs.panel.listTypes()) do
    if panelType.name == scope then
      return "in " .. panelType.title
    end
  end

  return "in " .. scope
end

-- what a key element with asks says of a key that it could take: what the key runs already where the element's scope works, or nil when it runs
-- nothing there; and true after it for a key that it cannot have, the core prefix, which comes before every other key but the one after it
function inside.askAbout(node, key)
  local label = ecs.key.label(key)

  if not node.asks then
    return nil
  elseif node.scope ~= "prefix" and label == ecs.key.label("{ecs.prefix}") then
    return ("Not used: %s is the prefix, which comes before every other key."):format(label), true
  end

  local uses, descriptions, does = ecs.key.uses(node.scope, key), {}, {}

  if #uses == 0 then
    return nil
  end

  for _, listed in ipairs(ecs.key.functions()) do
    descriptions[listed.name] = listed.description
  end

  -- a function that has the key in the element's own scope alone needs no place
  for i, use in ipairs(uses) do
    local name = use["function"]
    local text = descriptions[name] and descriptions[name] ~= "" and '"' .. descriptions[name] .. '"' or name
    does[i] = (#uses == 1 and use.scope == node.scope) and text or text .. " " .. whereWorks(use.scope)
  end

  if #does > NAMED then
    does[NAMED] = ("%d more"):format(#does - NAMED + 1)
  end

  local last = math.min(#does, NAMED)
  local first = table.concat(does, ", ", 1, last - 1)
  return ("%s runs %s."):format(label, first ~= "" and first .. " and " .. does[last] or does[last])
end

-- answers what a key element asks, as Return and Escape do, and the question's buttons: the element takes the key, or keeps the one it had. It has
-- the keys again, which a press on a button took from it
function inside.answer(panel, state, node, takes)
  local key = state.asked.key
  stopEditing(panel, state)
  state.keyTarget, state.showRing = node.id, false

  if takes then
    call(node.onChange, key)
  end
end

-- puts what a key element asks under the row that the element stands in, as a notice with the buttons that answer it; a key that it cannot have
-- needs no answer
function inside.placeQuestion(root, state, panel)
  local asked = state.asked
  local node = asked and findById(root, asked.id)
  local around = node and findAround(root, node.id, function(candidate)
    return candidate.type ~= "row"
  end, nil)

  if not around then
    return
  end

  -- a press on one of these buttons does not leave the element, whose question would go before the release, and Tab passes them by, as Return
  -- and Escape do the same (captureKey)
  local answers = asked.key and {
    elements.button("Use it here", { id = asked.id .. ":use", keys = "Return", onClick = function()
      inside.answer(panel, state, node, true)
    end }),
    elements.button("Cancel", { id = asked.id .. ":cancel", keys = "Escape", onClick = function()
      inside.answer(panel, state, node, false)
    end }),
  } or {}

  for _, button in ipairs(answers) do
    button.answers = true
  end

  local question = elements.notice(asked.key and "info" or "error", asked.text, { id = asked.id .. ":question", align = "center" }, answers)
  inside.assignIds(question, state.ids)

  for i, child in ipairs(around.children) do
    if findById(child, node.id) then
      table.insert(around.children, i + 1, question)
      return
    end
  end
end
