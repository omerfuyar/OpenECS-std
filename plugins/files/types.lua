---@meta
-- The types of the files panel's tables, for editors. The files panel never runs this file: OpenECS --definitions adds it to its
-- definitions (OpenECS DESIGN 10.10).

---What the tool gives the files panel. Every field may be left out.
---@class files.Handlers
---@field open? fun(path: string) opens a file whose kind no plugin opens (fs.registerKind), by its path in the folder, at a double click
---@field choose? fun(path: string, paths: string[]) shows the files that a click, marquee or key chose, with the primary path first and all selected non-folder paths second, such as in a preview
---@field rename? fun(from: string, to: string): boolean?, string? renames or moves a file in place of the panel
---@field deleteNote? fun(path: string): string? a text for the question before a file is deleted, such as the files that name it
---@field drops? table<string, fun(value: any, folder: string): boolean?, string?> other types of data that the panel takes, each dropped value with the folder that it lands in, a path in the folder that ends with a slash or is empty; a false result's text shows in the panel

---A mark of a file or a folder in the files panel, which another plugin gives (files.setMarks), such as a change that version control sees.
---@class files.Mark
---@field letter string A short text, such as M, that shows before the file's name
---@field color? ecs.Color Its colour, a theme's colour's name or a text such as "#RRGGBB"; the accent if missing

---Marks by the full paths of the files and folders that they mark.
---@alias files.Marks table<string, files.Mark>
