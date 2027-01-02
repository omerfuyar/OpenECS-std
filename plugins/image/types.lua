---@meta
-- The types of image's tables, for editors. image never runs this file: OpenECS --definitions adds it to image's definitions (OpenECS DESIGN 10.10).

---A frame of an animated GIF or an Aseprite file.
---@class image.Frame
---@field image ecs.Handle An image of type draw.image.
---@field seconds number How long it shows.
