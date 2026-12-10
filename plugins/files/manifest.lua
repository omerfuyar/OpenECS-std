---@type ecs.Manifest
return {
  name = "files",
  version = "0.1.0",
  api = 6,
  type = "lua",
  description = "A folder's files: it makes, renames, moves and deletes them, with undo, and shows and opens them by their kinds of fs's",
  depends = { ui = "0.1", fs = "0.1", process = "0.1", history = "0.1" },
}
