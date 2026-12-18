---@type ecs.Manifest
return {
  name = "launcher",
  version = "0.1.0",
  api = 10,
  description = "Launcher for presets, saved sessions, and data folders",
  depends = { ui = "0.1" },
  type = "lua",
}
