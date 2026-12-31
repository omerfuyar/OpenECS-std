---@meta
-- The types of git's tables, for editors. git never runs this file: OpenECS --definitions adds it to git's definitions (OpenECS DESIGN
-- 10.10).

---A value that both sides of a merge changed, each in its own way, which the merger of a tool found (git.setMerger).
---@class git.Clash
---@field key string Names it in its file, for the picks
---@field label string What it is, such as Door › Width
---@field mine string The user's value as a text, or what became of it, such as deleted
---@field theirs string The other side's

---The side that the user chose of each clash, by its key: "mine" or "theirs".
---@alias git.Picks table<string, "mine"|"theirs">
