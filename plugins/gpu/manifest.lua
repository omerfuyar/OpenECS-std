---@type ecs.Manifest
return {
  name = "gpu",
  version = "0.1.0",
  api = 10,
  description = "GPU-accelerated 2D drawing and GLSL shaders",
  depends = { draw = "0.1" },
  type = "native",
}
