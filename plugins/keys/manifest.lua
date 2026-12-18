---@type ecs.Manifest
return {
  name = "keys",
  version = "0.1.0",
  api = 10,
  description = "Key bindings viewer and editor",
  depends = { ui = "0.1", draw = "0.1" },
  type = "lua",
}
