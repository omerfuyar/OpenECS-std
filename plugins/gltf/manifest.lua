---@type ecs.Manifest
return {
  name = "gltf",
  version = "0.1.0",
  api = 6,
  description = "Reads glTF 2.0 models and gives their parts and vertex data; a standard plugin",
  depends = { fs = "0.1" },
  type = "native",
}
