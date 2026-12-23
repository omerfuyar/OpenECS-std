---@meta
-- The types of the files panel's tables, for editors. The files panel never runs this file: OpenECS --definitions adds it to its
-- definitions (OpenECS DESIGN 10.10).

---A mark of a file or a folder in the files panel, which another plugin gives (files.setMarks), such as a change that version control sees.
---@class files.Mark
---@field letter string A short text, such as M, that shows before the file's name
---@field color? ecs.Color Its colour, a theme's colour's name or a text such as "#RRGGBB"; the accent if missing

---Marks by the full paths of the files and folders that they mark.
---@alias files.Marks table<string, files.Mark>
