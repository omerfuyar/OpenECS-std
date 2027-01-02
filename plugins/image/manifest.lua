---@type ecs.Manifest
return {
  name = "image",
  version = "0.1.0",
  api = 10,
  description = "Loads PNG, JPG, BMP, TGA, GIF, PSD, HDR, PNM, SVG, and Aseprite images, and saves PNG, JPG, BMP, and TGA",
  depends = { draw = "0.1", fs = "0.1" },
  type = "native",
}
