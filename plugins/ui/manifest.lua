---@type ecs.Manifest
return {
  name = "ui",
  version = "0.1.0",
  api = 10,
  description = "UI widgets, layout engine, and panel helpers",
  depends = { draw = "0.1", fs = "0.1", gpu = "0.1", image = "0.1" },
  type = "lua",
}
