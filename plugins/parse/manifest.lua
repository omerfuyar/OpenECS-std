---@type ecs.Manifest
return {
  name = "parse",
  version = "0.1.0",
  api = 6,
  description = "Reads and writes JSON, TOML, INI, .env, CSV and XML texts as Lua tables; a standard plugin",
  depends = { fs = "0.1" },
  type = "native",
}
