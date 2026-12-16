---@meta
-- The types of viewer's tables, for editors. viewer never runs this file: OpenECS --definitions adds it to viewer's definitions (OpenECS DESIGN 10.10).

---A view that is registered, as viewer.views gives it.
---@class viewer.ViewInfo
---@field name string Its name, which a kind's view gives, such as "image".
---@field plugin string The plugin that registered it.
