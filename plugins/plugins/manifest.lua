---@type ecs.Manifest
return {
  name = "plugins",
  version = "0.1.0",
  api = 10,
  description = "Plugin manager to inspect, enable, disable, and reload plugins",
  depends = { ui = "0.1" },
  type = "lua",
}
