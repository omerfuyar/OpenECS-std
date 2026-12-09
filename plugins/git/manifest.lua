---@type ecs.Manifest
return {
  name = "git",
  version = "0.1.0",
  api = 6,
  type = "lua",
  description = "A folder's version control with the git program: its changes, commits, pulls and pushes, history and branches, and the files panel's marks",
  depends = { ui = "0.1", fs = "0.1", process = "0.1", files = "0.1" },
}
