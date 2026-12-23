---@type ecs.Manifest
return {
  name = "launcher",
  version = "0.1.0",
  api = 10,
  description = "Launcher for tools, and for the folders that OpenECS keeps",
  depends = { ui = "0.1" },
  type = "lua",
}
