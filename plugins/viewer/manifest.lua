---@type ecs.Manifest
return {
  name = "viewer",
  version = "0.1.0",
  api = 10,
  type = "lua",
  description = "File previewer for images, audio, text, and custom views",
  depends = { ui = "0.1", draw = "0.1", gpu = "0.1", image = "0.1", audio = "0.1", mixer = "0.1", syntax = "0.1", fs = "0.1" },
}
