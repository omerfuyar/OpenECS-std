---@type ecs.Manifest
return {
  name = "parse",
  version = "0.1.0",
  api = 10,
  description = "Parsers and serializers for JSON, TOML, INI, .env, CSV, and XML",
  depends = { fs = "0.1" },
  type = "native",
}
