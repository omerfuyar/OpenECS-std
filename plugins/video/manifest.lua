---@type ecs.Manifest
return {
  name = "video",
  version = "0.1.0",
  api = 10,
  description = "MPEG-1 video and MP2 audio decoder",
  depends = { draw = "0.1", mixer = "0.1", fs = "0.1" },
  type = "native",
}
