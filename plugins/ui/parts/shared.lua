-- What ui's parts share (DESIGN 5). Each part is a module of the plugin's folder, which init.lua loads in order: a part puts in this table
-- the locals that later parts use, and takes as its own locals those of the parts before it, so each function reads them as upvalues, as
-- it did when ui was one file. A value that a part assigns again after it is made, such as the show's recorded calls or the text's scale,
-- is in vars, so every part sees the one value.

return { vars = {} }
