---@type ecs.Manifest
return {
  name = "git",
  version = "0.1.0",
  api = 10,
  type = "lua",
  description = "Git panel for commits, push/pull, branches, history, and conflicts",
  depends = { ui = "0.1", fs = "0.1", process = "0.1", files = "0.1" },
}
