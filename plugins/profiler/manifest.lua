---@type ecs.Manifest
return {
  name = "profiler",
  version = "0.1.0",
  api = 10,
  description = "Frame, plugin, panel, and Lua profiler",
  depends = { ui = "0.1" },
  type = "lua",
}
