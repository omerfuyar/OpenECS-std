---@meta
-- The types of parse's tables, for editors. parse never runs this file: OpenECS --definitions adds it to parse's definitions (OpenECS DESIGN 10.10).

---The keys of a .env text, each with its value.
---@alias parse.Env table<string, string>

---An XML element, as parse.xml.read gives it and parse.xml.write takes it.
---@class parse.XmlElement
---@field name string The element's name, such as "map"; a prefix stays in it, as in "xlink:href".
---@field attributes table<string, string> Each attribute's value, by its name; xml.write also takes numbers and booleans, and nil for none.
---@field children (parse.XmlElement|string)[] The elements and the texts in it, in their order; xml.write also takes numbers and booleans, and nil for none.
