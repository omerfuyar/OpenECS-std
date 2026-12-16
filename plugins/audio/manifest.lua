---@type ecs.Manifest
return {
  name = "audio",
  version = "0.1.0",
  api = 9,
  description = "Decodes WAV, MP3, FLAC, and OGG audio files",
  depends = { mixer = "0.1", fs = "0.1" },
  type = "native",
}
