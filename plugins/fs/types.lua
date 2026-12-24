---@meta
-- The types of fs's tables, for editors. fs never runs this file: OpenECS --definitions adds it to fs's definitions (OpenECS DESIGN 10.10).

---What a path is.
---@class fs.Info
---@field type "file"|"folder"|"other"
---@field size integer In bytes.
---@field modified number When it last changed, in seconds since 1970, with parts of a second.

---An entry of a folder: its name, and what it is.
---@class fs.Entry: fs.Info
---@field name string

---A kind of file, as a plugin registers it with fs.registerKind: the files it holds, and how tools show them.
---@class fs.Kind: fs.KindFields
---@field name string The plugin's name, or that, a dot and more, such as "image" or "notes.dried"; the kind goes when that plugin stops.
---@field label string What a person calls its files, such as "Image" or "Node file".
---@field extensions? string[] The endings of its files, in lower case and without the dot, such as { "png", "jpg" }; none for a kind of folders, and maybe none with names.
---@field names? string[] The names of its files, such as { "manifest.lua" }, in any folder, which win over any kind of their ending; for a kind of folders, its folders' names.
---@field folder? string The folder whose files, as deep as they are, it holds alone, wherever the folder is in a path, ending with /, such as "nodes/"; empty or nil for every folder.
---@field folders? boolean It holds folders, in place of files: those directly inside its folder, such as packages/ holds packages, or those of its names.

---The fields that a plugin gives a kind, its own or another plugin's with fs.extendKind; each is given by one plugin only.
---@class fs.KindFields
---@field label? string
---@field icon? string The name of one of ui's icons, such as "fileImage".
---@field color? string The icon's colour: a colour of the theme, such as "accent", or "#rrggbb".
---@field view? string The view of the viewer's that shows its files, such as "image", "sound" or "text" (OpenECS-std DESIGN 30).

---A kind as fs.kindOf and fs.listKinds give it, with the fields that extensions give.
---@class fs.KindInfo: fs.Kind
---@field folder string
---@field folders boolean
---@field extensions string[]
---@field names string[]
---@field opens boolean A plugin opens its files, with fs.openFile.
---@field makes boolean A plugin makes its files, with fs.makeFile.
