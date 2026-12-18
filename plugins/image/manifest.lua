---@type ecs.Manifest
return {
  name = "image",
  version = "0.1.0",
  api = 10,
  description = "Loads and saves PNG, JPG, BMP, TGA, GIF, PSD, HDR, PNM, and SVG images",
  depends = { draw = "0.1", fs = "0.1" },
  type = "native",
}
