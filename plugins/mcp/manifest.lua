---@type ecs.Manifest
return {
  name = "mcp",
  version = "0.1.0",
  api = 10,
  type = "lua",
  description = "Serves the tool's offered functions and files to AI agents, over the Model Context Protocol",
  depends = { fs = "0.1", parse = "0.1" },
}
