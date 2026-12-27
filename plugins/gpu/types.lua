---@meta
-- The types of gpu's descriptions, for editors. gpu never runs this file: OpenECS --definitions adds it to gpu's definitions,
-- and the value<...> types of gpu's signatures name these classes (OpenECS DESIGN 10.10).

-- the handle types that these descriptions name; gpu's definitions declare them with their methods too
---@class gpu.shader
---@class gpu.buffer
---@class gpu.texture

---A shader: compiled code for one stage. The GPU's driver takes one kind of code, SPIR-V for Vulkan, DXIL for Direct3D 12 or MSL for Metal;
---gpu uses the first one given that it takes, so a plugin gives the kinds of the systems it runs on.
---@class gpu.ShaderDesc
---@field stage "vertex"|"fragment"
---@field glsl? string GLSL source, version 450 for Vulkan, which gpu compiles to SPIR-V. Uniform blocks are in set 1 for vertex shaders and set 3 for fragment shaders, and samplers in set 2, as OpenECS sets them.
---@field spirv? string|string.buffer|ffi.cdata* SPIR-V bytes. Uniform blocks are in set 1 for vertex shaders and set 3 for fragment shaders, and samplers in set 2, as OpenECS sets them.
---@field dxil? string|string.buffer|ffi.cdata* DXIL bytes.
---@field msl? string MSL source.
---@field entry? string The function the stage starts in; "main" if missing.
---@field uniforms? integer How many uniform blocks it reads, one at most; counted from GLSL or SPIR-V if missing, else 0.
---@field samplers? integer How many textures it samples, one at most, and none in a vertex shader; counted from GLSL or SPIR-V if missing, else 0.

---A pipeline: two shaders, and how vertices and primitives are drawn.
---@class gpu.PipelineDesc
---@field vertex gpu.shader
---@field fragment gpu.shader
---@field attributes ("float"|"float2"|"float3"|"float4"|"color")[] The attributes of a vertex, in order, at locations from 0; a color is 4 bytes, 0 to 255.
---@field primitive? "triangles"|"triangleStrip"|"lines"|"lineStrip"|"points" "triangles" if missing.
---@field depth? boolean Whether its primitives test and write the depth of what the panel's draw drew, so nearer ones cover farther ones; true if missing.
---@field cull? "none"|"front"|"back" Which triangles it leaves out; front faces are counter-clockwise. "none" if missing.
---@field blend? "none"|"alpha"|"premultiplied"|"add" How its colours mix with what is under them: "alpha" covers it by their alpha, "premultiplied" does so for colours that are multiplied by it already, such as those of gpu.texture, and "add" adds them; "none" if missing.

---What a draw draws.
---@class gpu.Draw
---@field vertices gpu.buffer A vertex buffer.
---@field indices? gpu.buffer An index buffer; without one, the vertices are drawn in order.
---@field count? integer How many indices, or vertices without indices, it draws; all if missing.
---@field vertexUniforms? string|string.buffer|ffi.cdata* The vertex shader's first uniform block, as std140 lays it out, such as an FFI array of floats or a string.buffer of structs.
---@field fragmentUniforms? string|string.buffer|ffi.cdata* The fragment shader's first uniform block.
---@field texture? gpu.texture The fragment shader's first sampler.
---@field atlas? integer A texture of the text's glyphs as the fragment shader's first sampler, by the number gpu.glyphs gave, if there is no texture.

---The glyphs of a text, which a plugin draws with a pipeline of its own.
---@class gpu.Glyphs
---@field width number The text's width in pixels.
---@field height number Its height in pixels, a line's for each line.
---@field parts gpu.GlyphPart[] One for each texture that holds some of its glyphs.

---The glyphs of a text that are in one texture of glyphs. The texture is white, with each glyph's coverage as its alpha, or has a glyph's own colours, as an emoji's, not premultiplied.
---@class gpu.GlyphPart
---@field atlas integer The texture's number, which a draw's atlas takes.
---@field vertices string Four floats for each vertex: x and y in pixels from the text's top left, y going down, then u and v in the texture.
---@field indices string 32-bit indices, three for each triangle, two triangles for each glyph, or line under or through the text.
---@field count integer How many indices it has.
