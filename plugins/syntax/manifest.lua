---@type ecs.Manifest
return {
  name = "syntax",
  version = "0.1.0",
  api = 6,
  description = "Syntax highlighting of C, Lua, JSON and GLSL with tree-sitter: highlighted ranges, or ui's spans for each line",
  depends = { fs = "0.1" },
  type = "native",
}
