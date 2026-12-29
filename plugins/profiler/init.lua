-- The profiler: a panel of where the main thread's time goes, by step of the main loop, by plugin, by panel and by Lua function (DESIGN 32).
-- The core measures while the setting ecs.profile is on (OpenECS DESIGN 3.5); the panel shows what it measured, built with the ui standard plugin.

local ecs = require("ecs")

local ui = require("ui")

local STYLES = ui.styles()

local REFRESH = 0.5 -- seconds between the panel's readings of the profile
local STATE_VERSION = 1 -- version of a panel's saved state: the chosen tab, and whether it is paused
local STEPS = { "wait", "input", "timers", "events", "layout", "panels", "upload", "interface", "present" }

local PLUGIN_COLUMNS = {
  { id = "name", title = "Plugin" },
  { id = "share", title = "Of a second" },
  { id = "seconds", title = "ms each second" },
  { id = "longest", title = "Longest ms" },
  { id = "calls", title = "Calls" },
}

local PANEL_COLUMNS = {
  { id = "name", title = "Panel" },
  { id = "share", title = "Of a second" },
  { id = "seconds", title = "ms each second" },
  { id = "longest", title = "Longest ms" },
  { id = "calls", title = "Draws" },
}

local FUNCTION_COLUMNS = {
  { id = "name", title = "Function" },
  { id = "plugin", title = "Plugin" },
  { id = "share", title = "Of a second" },
  { id = "seconds", title = "ms each second" },
  { id = "samples", title = "Samples" },
}

local STEP_COLUMNS = {
  { id = "name", title = "Step" },
  { id = "average", title = "Average ms" },
  { id = "longest", title = "Longest ms" },
}

-- the graph stacks each pass's steps in four groups, each in its colour; the wait is left out
local GROUPS = {
  { name = "input, timers and events", color = "#e5c07b", steps = { "input", "timers", "events" } },
  { name = "layout", color = "#c678dd", steps = { "layout" } },
  { name = "panels", color = "accent", steps = { "panels", "upload" } },
  { name = "interface and present", color = "#98c379", steps = { "interface", "present" } },
}

local FRAME_BUDGET = 1000 / 60 -- milliseconds of a frame at 60 Hz, the graph's line

local function milliseconds(seconds)
  return ("%.2f"):format(seconds * 1000)
end

local function percent(seconds)
  return ("%.1f%%"):format(seconds * 100)
end

-- a pass's time without its wait: what the main thread did in it
local function busy(pass)
  local total = 0

  for _, step in ipairs(STEPS) do
    if step ~= "wait" then
      total += pass[step]
    end
  end

  return total
end

-- the passes that drew a frame, and their average and longest time without the wait
local function summarize(profile)
  local frames, total, longest = 0, 0, 0

  for _, pass in ipairs(profile.passes) do
    if pass.panels + pass.interface + pass.present > 0 then
      local time = busy(pass)
      frames += 1
      total += time
      longest = math.max(longest, time)
    end
  end

  return frames, frames > 0 and total / frames or 0, longest
end

-- each pass's time without the wait, in milliseconds, in the graph's groups
local function graphValues(profile)
  local values = {}

  for i, pass in ipairs(profile.passes) do
    local parts = {}

    for j, group in ipairs(GROUPS) do
      parts[j] = 0

      for _, step in ipairs(group.steps) do
        parts[j] += pass[step] * 1000
      end
    end

    values[i] = parts
  end

  return values
end

local function stepRows(profile)
  local rows = {}

  for _, step in ipairs(STEPS) do
    local total, longest = 0, 0

    for _, pass in ipairs(profile.passes) do
      total += pass[step]
      longest = math.max(longest, pass[step])
    end

    rows[#rows + 1] = { name = step, average = milliseconds(#profile.passes > 0 and total / #profile.passes or 0), longest = milliseconds(longest) }
  end

  return rows
end

local function timeRow(name, time)
  return { name = name, share = percent(time.seconds), seconds = milliseconds(time.seconds), longest = milliseconds(time.longest), calls = time.calls }
end

local function pluginRows(profile)
  local rows = {}

  for _, time in ipairs(profile.plugins) do
    rows[#rows + 1] = timeRow(time.name, time)
  end

  return rows
end

-- the Lua functions, from the samples of LuaJIT's profiler, which ran its own time and not the functions it called
local function functionRows(profile)
  local rows = {}

  for _, time in ipairs(profile.functions) do
    rows[#rows + 1] = { name = time.name, plugin = time.plugin, share = percent(time.seconds), seconds = milliseconds(time.seconds), samples = time.samples }
  end

  return rows
end

-- a panel is named by its title and type, while it is open
local function panelName(time)
  local panel = ecs.layout.findPanel(time.id)
  return panel and ("%s (%s)"):format(panel.title, time.type) or ("%s #%d"):format(time.type, time.id)
end

local function panelRows(profile)
  local rows = {}

  for _, time in ipairs(profile.panels) do
    rows[#rows + 1] = timeRow(panelName(time), time)
  end

  return rows
end

-- the panel's tables, a tab for each: its columns, what makes its rows of a profile, and how a report names it
local TABLES = {
  { tab = "Plugins", columns = PLUGIN_COLUMNS, rows = pluginRows, report = "Plugins, each one's own time in the last second:" },
  { tab = "Panels", columns = PANEL_COLUMNS, rows = panelRows, report = "Panels, each one's draw in the last second:" },
  { tab = "Functions", columns = FUNCTION_COLUMNS, rows = functionRows, report = "Lua functions, from LuaJIT's samples in the last second:" },
  { tab = "Steps", columns = STEP_COLUMNS, rows = stepRows, report = "Steps of the main loop:" },
}

local TABS = {}

for i, shown in ipairs(TABLES) do
  TABS[i] = shown.tab
end

local function summaryText(profile)
  local frames, average, longest = summarize(profile)
  return ("%d frames in the last %d passes: %s ms on average, %s ms the longest, without waiting."):format(frames, #profile.passes, milliseconds(average),
    milliseconds(longest))
end

-- a plain text of the whole profile, for a report
local function report(profile)
  local lines = { "OpenECS profile", summaryText(profile) }

  for _, shown in ipairs(TABLES) do
    lines[#lines + 1] = ""
    lines[#lines + 1] = shown.report

    for _, row in ipairs(shown.rows(profile)) do
      local cells = {}

      for i, column in ipairs(shown.columns) do
        cells[i] = ("%s %s"):format(column.title, tostring(row[column.id]))
      end

      lines[#lines + 1] = "  " .. table.concat(cells, ", ")
    end
  end

  return table.concat(lines, "\n")
end

-- each panel's state is an object of Profiler, whose functions are methods
local Profiler = {}
Profiler.__index = Profiler

-- what a function makes of the profile, made once for each reading, as every draw until the next one shows the same
function Profiler:make(fn)
  self.made[fn] = self.made[fn] or fn(self.profile)
  return self.made[fn]
end

-- the graph, and a line that names its groups in their colours, with their times in the pass whose bar the pointer is over
function Profiler:graph(values)
  local colors, legend, pointed = {}, {}, values[self.bar]

  for i, group in ipairs(GROUPS) do
    colors[i] = group.color
    legend[i] = { text = (pointed and ("%s %.2f ms   "):format(group.name, pointed[i]) or group.name .. "   "), color = group.color }
  end

  legend[#legend + 1] = { text = "line: a frame at 60 Hz", color = "textDim" }

  return ui.column({ gap = 4 }, {
    ui.graph(values, {
      id = "passes",
      height = 90,
      colors = colors,
      lines = { { value = FRAME_BUDGET, label = ("%.1f ms"):format(FRAME_BUDGET) } },
      onHover = function(bar)
        self.bar = bar
      end,
    }),
    ui.text(legend, { id = "legend", style = STYLES.note, wrap = true, tooltip = "Passes of the main loop, the oldest on the left; point at a bar to read it" }),
  })
end

function Profiler:view()
  local measuring = ecs.setting.get("ecs.profile") == true
  -- its switches and buttons are a bar along the top, over what it shows, which wraps in a narrow panel
  local bar = ui.row({ style = STYLES.bar, gap = 12, align = "center", wrap = true }, {
    ui.toggle(measuring, {
      id = "measure",
      label = "Measure",
      tooltip = "Toggle profiling (ecs.profile); adds small overhead",
      onChange = function(on)
        local ok, message = ecs.setting.set("ecs.profile", on)

        if not ok then
          ecs.log.warn(message or "The setting ecs.profile cannot be set.")
        end
      end,
    }),
    ui.toggle(self.paused, {
      id = "pause",
      label = "Pause",
      tooltip = "Keep the numbers as they are",
      onChange = function(on)
        self.paused = on
      end,
    }),
    ui.button("Copy report", {
      id = "copy",
      tooltip = "Copy the numbers of every tab as text",
      onClick = function()
        if self.profile then
          ecs.clipboard.setText(report(self.profile))
        end
      end,
    }),
  })

  local children = {}

  if not self.profile then
    local hint = measuring and "Measuring; the first numbers show within a second." or "Turn Measure on to see where the time goes."
    children[#children + 1] = ui.text(hint, { color = "textDim", wrap = true, selectable = false })
  else
    local chosen = TABLES[self.tab]
    children[#children + 1] = ui.text(self:make(summaryText), { style = STYLES.note, wrap = true })
    children[#children + 1] = self:graph(self:make(graphValues))
    children[#children + 1] = ui.tabs(self.tab, TABS, {
      id = "tab",
      onChange = function(selected)
        self.tab = selected
      end,
    })
    children[#children + 1] = ui.table(chosen.columns, self:make(chosen.rows), { id = "table:" .. chosen.tab, grow = 1, stretch = true })
  end

  return ui.column({}, { bar, ui.column({ style = STYLES.view, grow = 1 }, children) })
end

-- the panel reads the profile on a timer, not in each draw, so its own drawing stays small
function Profiler:read()
  if self.paused then
    return
  end

  local shown = self.profile
  self.profile, self.made = ecs.profile.get(), {}

  if self.profile or shown then
    self.panel:redraw()
  end
end

local views = {} -- every open profiler's state, by its panel handle

function Profiler.create(panel, saved, version)
  local view = setmetatable({ panel = panel, tab = 1, paused = false }, Profiler)

  if version == STATE_VERSION and saved then
    view.tab = math.min(math.max(saved.tab or 1, 1), #TABS)
    view.paused = saved.paused == true
  end

  view.timer = ecs.timer.start(REFRESH, true, function()
    view:read()
  end)
  view:read()
  views[panel] = view
  return view
end

function Profiler:destroy()
  self.timer:stop()
  views[self.panel] = nil
end

function Profiler:saveState()
  return { tab = self.tab, paused = self.paused }
end

-- what a test reads of the panel: where its graph is, and the numbers of the pass whose bar the pointer is over
function Profiler:testState()
  return { graph = ui.rect(self.panel, "passes"), pass = self.profile and self:make(graphValues)[self.bar] }
end

ecs.panel.registerType(ui.panelType({
  name = "view",
  title = "Profiler",
  category = "Debug",
  stateVersion = STATE_VERSION,
  create = Profiler.create,
  destroy = Profiler.destroy,
  saveState = Profiler.saveState,
  testState = Profiler.testState,
  view = Profiler.view,
}))

-- opens the profiler, or shows the one that is open, so a key can bring it up
local function open()
  -- the open one, in this workspace first, or a new one (OpenECS DESIGN 6.11)
  local panel, message = ecs.layout.openOrFocus("profiler.view")

  if not panel then
    ecs.log.warn(message or "Cannot open the profiler.")
  end
end

ecs.service.register({
  open = { sig = "void()", doc = "Open Profiler", fn = open },
})

-- its key after the prefix; its panel is in the menu Panel, as every panel type is
ecs.key.bind("prefix", "F", "profiler.open")
