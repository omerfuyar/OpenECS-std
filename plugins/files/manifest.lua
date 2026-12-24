---@type ecs.Manifest
return {
  name = "files",
  version = "0.1.0",
  api = 10,
  type = "lua",
  description = "File browser with create, rename, move, trash, and undo",
  depends = { ui = "0.1", fs = "0.1", image = "0.1", process = "0.1", history = "0.1" },
}
