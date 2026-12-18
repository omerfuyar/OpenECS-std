---@type ecs.Manifest
return {
  name = "console",
  version = "0.1.0",
  api = 10,
  type = "lua",
  description = "Log panel with clickable file and line links",
  depends = { ui = "0.1", process = "0.1", fs = "0.1", settings = "0.1" },
}
