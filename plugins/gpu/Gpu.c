// The gpu standard plugin: draws into the GPU surface of another plugin's panel, on the GPU (DESIGN 15).
// A panel's Draw passes its surface to gpu's functions, as to draw's. gpu draws shapes, lines, textures and text as draw does, all with one pipeline of its own, and vertex buffers with a
// plugin's own shaders, through pipelines, with OpenECS's GPU functions (OpenECS DESIGN 5.5). draw gives it the glyphs of text, so both draw the same text. It compiles shaders from GLSL
// with glslang, to SPIR-V, which Vulkan takes, and turns SPIR-V into DXBC for Direct3D 12, through HLSL from SPIRV-Cross and Windows' own HLSL compiler.
// It holds no scene: the plugin that draws keeps its buffers and says what to draw each frame.

#include "OpenECS.h"

#include "Common.h"
#include "ShapeShaders.h"

#include "glslang/Include/glslang_c_interface.h"
#include "glslang/Public/resource_limits_c.h"
#include "spirv_cross_c.h"

#include <math.h>

#ifdef _WIN32
#include <windows.h>

#include <d3dcompiler.h>
#endif

#define STB_DS_IMPLEMENTATION
#include "stbDS.h"

#pragma region Source Only

/// @brief The most vertex attributes a pipeline takes.
#define GPU_ATTRIBUTES 16

/// @brief The width and height of each texture that keeps glyphs, in pixels.
#define GPU_ATLAS_SIZE 1024

/// @brief The width and height of the white square in the corner of each texture that keeps glyphs, whose middle solid shapes sample.
#define GPU_ATLAS_WHITE 4

/// @brief The most points a corner of a rounded shape has.
#define GPU_CORNER_POINTS 33

/// @brief Half a turn, in radians.
#define GPU_PI 3.14159265f

/// @brief A vertex of a shape, as the vertex shader reads it.
typedef struct GpuVertex
{
    f32 x; // in pixels
    f32 y;
    f32 u; // in the texture, from 0 to 1
    f32 v;
    u32 color; // red, green, blue and alpha, a byte each, not premultiplied
} GpuVertex;

/// @brief A rectangle in pixels.
typedef struct GpuRect
{
    i32 x;
    i32 y;
    i32 width;
    i32 height;
} GpuRect;

/// @brief What the shapes that are drawn together share.
typedef struct GpuLook
{
    ECSGpuTexture texture;
    bool nearest;  // the texture's filter
    bool straight; // the texture is not premultiplied
    bool replaces; // the shapes replace what is under them, as a clear does, and do not blend
    GpuRect clip;
} GpuLook;

/// @brief A texture on the GPU, whose handle is gpu.texture.
typedef struct GpuTexture
{
    ECSGpuTexture texture;
    i32 width;
    i32 height;
    bool nearest; // its filter is "nearest", else "linear"
} GpuTexture;

/// @brief A buffer on the GPU of vertices or of indices, 32-bit numbers, whose handle is gpu.buffer.
typedef struct GpuBuffer
{
    ECSGpuBuffer buffer;
    usz size; // in bytes
    bool index;
} GpuBuffer;

/// @brief A texture that keeps glyphs, in rows from its top. It starts with a white square.
typedef struct GpuAtlas
{
    ECSGpuTexture texture;
    i32 x; // where the next glyph of the row goes
    i32 y;
    i32 rowHeight;
} GpuAtlas;

/// @brief Where a glyph's picture is.
typedef struct GpuGlyph
{
    i32 atlas; // the atlas's number, from 1, or 0 before the glyph is first drawn, or -1 if it cannot be
    i32 x;
    i32 y;
} GpuGlyph;

/// @brief Where a glyph of a text goes, as draw.glyphs gives it.
typedef struct GpuPlace
{
    i32 glyph; // its number, or 0 for a filled rectangle
    i32 x;     // in pixels, from the text's top left
    i32 y;
    i32 width;
    i32 height;
    i32 colored; // 1 for a glyph with colours of its own
} GpuPlace;

static struct
{
    ECSPlugin plugin;
    bool started;                                                                                // GpuStart ran, whether gpu can draw or not
    ECSGpuPipeline shapes;                                                                       // draws shapes, images and text, or nullptr when gpu cannot draw
    ECSGpuPipeline replaces;                                                                     // draws a clear inside a clip, or nullptr before the first
    ECSSurface *surface;                                                                         // the surface that a Draw draws into now, or nullptr
    bool clipped;                                                                                // a clip is on: everything is drawn only inside clip
    GpuRect clip;                                                                                // in pixels, empty when the clips do not overlap
    GpuLook look;                                                                                // of the shapes that are not drawn yet
    GpuVertex *vertices;                                                                         // stb_ds array: theirs
    u32 *indices;                                                                                // stb_ds array: theirs, three for each triangle
    GpuAtlas *atlases;                                                                           // stb_ds array
    GpuGlyph *glyphs;                                                                            // stb_ds array, by the numbers that draw gave them
    SHUSlice (*Glyphs)(void *font, const char *text, f32 pixels, f32 *retWidth, f32 *retHeight); // draw.glyphs, which gives where a text's glyphs go
    SHUSlice (*Glyph)(i32 number, i32 *retWidth, i32 *retHeight);                                // draw.glyph, which gives a glyph's picture
    bool glslangStarted;
    void *compiled; // the SPIR-V that gpu.compile gave last, kept until its next call
#ifdef _WIN32
    HMODULE d3dcompiler; // Windows' HLSL compiler, d3dcompiler_47.dll, loaded the first time a shader needs DXBC
#endif
} GPU = {0};

/// @brief Frees what gpu holds; the plugin's Destroy, after the handles of its textures, buffers, shaders and pipelines are gone.
static void GpuFree(void *data)
{
    (void)data;

    for (usz i = 0; i < arrlenu(GPU.atlases); i++)
    {
        ECSGpu_DestroyTexture(&GPU.atlases[i].texture);
    }

    ECSGpu_DestroyPipeline(&GPU.shapes);
    ECSGpu_DestroyPipeline(&GPU.replaces);

    if (GPU.glslangStarted)
    {
        glslang_finalize_process();
    }

#ifdef _WIN32
    if (GPU.d3dcompiler != nullptr)
    {
        FreeLibrary(GPU.d3dcompiler);
    }
#endif

    free(GPU.compiled);
    arrfree(GPU.vertices);
    arrfree(GPU.indices);
    arrfree(GPU.atlases);
    arrfree(GPU.glyphs);
    memset(&GPU, 0, sizeof(GPU));
}

#pragma region Shaders

/// @brief Compiles a vertex or fragment shader from GLSL to SPIR-V with glslang, for Vulkan 1.0. Gives the SPIR-V, which free frees, and its
/// size in bytes; or nullptr, and why, which free frees too.
static u32 *GpuCompileGlsl(const char *source, bool vertex, usz *retSize, char **retError)
{
    *retSize = 0;
    *retError = nullptr;

    if (!GPU.glslangStarted)
    {
        GPU.glslangStarted = glslang_initialize_process() != 0;
    }

    const glslang_input_t input = {
        .language = GLSLANG_SOURCE_GLSL,
        .stage = vertex ? GLSLANG_STAGE_VERTEX : GLSLANG_STAGE_FRAGMENT,
        .client = GLSLANG_CLIENT_VULKAN,
        .client_version = GLSLANG_TARGET_VULKAN_1_0,
        .target_language = GLSLANG_TARGET_SPV,
        .target_language_version = GLSLANG_TARGET_SPV_1_0,
        .code = source,
        .default_version = 450,
        .default_profile = GLSLANG_NO_PROFILE,
        .messages = GLSLANG_MSG_DEFAULT_BIT,
        .resource = glslang_default_resource(),
    };

    glslang_shader_t *shader = glslang_shader_create(&input);
    glslang_program_t *program = nullptr;
    u32 *spirv = nullptr;

    if (shader == nullptr || !glslang_shader_preprocess(shader, &input) || !glslang_shader_parse(shader, &input))
    {
        *retError = strdup(shader == nullptr ? "glslang cannot make a shader" : glslang_shader_get_info_log(shader));
    }
    else
    {
        program = glslang_program_create();
        glslang_program_add_shader(program, shader);

        if (!glslang_program_link(program, (int)((unsigned)GLSLANG_MSG_SPV_RULES_BIT | (unsigned)GLSLANG_MSG_VULKAN_RULES_BIT)))
        {
            *retError = strdup(glslang_program_get_info_log(program));
        }
        else
        {
            glslang_program_SPIRV_generate(program, input.stage);
            usz words = glslang_program_SPIRV_get_size(program);
            spirv = malloc(words * sizeof(u32));

            if (spirv != nullptr)
            {
                glslang_program_SPIRV_get(program, spirv);
                *retSize = words * sizeof(u32);
            }
            else
            {
                *retError = strdup("there is not enough memory for the SPIR-V");
            }
        }
    }

    if (program != nullptr)
    {
        glslang_program_delete(program);
    }

    if (shader != nullptr)
    {
        glslang_shader_delete(shader);
    }

    return spirv;
}

/// @brief Counts the uniform blocks and the sampled textures of SPIR-V, as a shader's description may leave them out; 0 if SPIRV-Cross cannot read it.
static void GpuCountResources(const u32 *spirv, usz size, u32 *retUniformCount, u32 *retSamplerCount)
{
    spvc_context context = nullptr;
    spvc_parsed_ir parsed = nullptr;
    spvc_compiler compiler = nullptr;
    spvc_resources resources = nullptr;
    const spvc_reflected_resource *list = nullptr;
    usz count = 0;
    *retUniformCount = 0;
    *retSamplerCount = 0;

    if (spvc_context_create(&context) != SPVC_SUCCESS)
    {
        return;
    }

    if (spvc_context_parse_spirv(context, spirv, size / sizeof(u32), &parsed) == SPVC_SUCCESS &&
        spvc_context_create_compiler(context, SPVC_BACKEND_NONE, parsed, SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, &compiler) == SPVC_SUCCESS &&
        spvc_compiler_create_shader_resources(compiler, &resources) == SPVC_SUCCESS)
    {
        if (spvc_resources_get_resource_list_for_type(resources, SPVC_RESOURCE_TYPE_UNIFORM_BUFFER, &list, &count) == SPVC_SUCCESS)
        {
            *retUniformCount = (u32)count;
        }

        if (spvc_resources_get_resource_list_for_type(resources, SPVC_RESOURCE_TYPE_SAMPLED_IMAGE, &list, &count) == SPVC_SUCCESS)
        {
            *retSamplerCount = (u32)count;
        }
    }

    spvc_context_destroy(context);
}

/// @brief Turns SPIR-V into HLSL of shader model 5.1 with SPIRV-Cross. Its uniform blocks and textures keep their sets as register spaces, as
/// OpenECS takes them for Direct3D 12, and a vertex attribute of location n is TEXCOORDn. Gives the HLSL, which free frees, or nullptr.
static char *GpuSpirvToHlsl(const u32 *spirv, usz size)
{
    spvc_context context = nullptr;
    spvc_parsed_ir parsed = nullptr;
    spvc_compiler compiler = nullptr;
    spvc_compiler_options options = nullptr;
    const char *hlsl = nullptr;
    char *copy = nullptr;

    if (spvc_context_create(&context) != SPVC_SUCCESS)
    {
        return nullptr;
    }

    if (spvc_context_parse_spirv(context, spirv, size / sizeof(u32), &parsed) == SPVC_SUCCESS &&
        spvc_context_create_compiler(context, SPVC_BACKEND_HLSL, parsed, SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, &compiler) == SPVC_SUCCESS &&
        spvc_compiler_create_compiler_options(compiler, &options) == SPVC_SUCCESS)
    {
        spvc_compiler_options_set_uint(options, SPVC_COMPILER_OPTION_HLSL_SHADER_MODEL, 51);
        spvc_compiler_options_set_bool(options, SPVC_COMPILER_OPTION_HLSL_NONWRITABLE_UAV_TEXTURE_AS_SRV, SPVC_TRUE);
        spvc_compiler_options_set_bool(options, SPVC_COMPILER_OPTION_HLSL_FLATTEN_MATRIX_VERTEX_INPUT_SEMANTICS, SPVC_TRUE);
        spvc_compiler_options_set_bool(options, SPVC_COMPILER_OPTION_HLSL_USE_ENTRY_POINT_NAME, SPVC_TRUE);
        spvc_compiler_options_set_bool(options, SPVC_COMPILER_OPTION_HLSL_POINT_SIZE_COMPAT, SPVC_TRUE);

        if (spvc_compiler_install_compiler_options(compiler, options) == SPVC_SUCCESS && spvc_compiler_compile(compiler, &hlsl) == SPVC_SUCCESS)
        {
            copy = strdup(hlsl);
        }
    }

    if (copy == nullptr)
    {
        ECS_LogError(GPU.plugin, "SPIRV-Cross cannot turn a shader into HLSL: %s", spvc_context_get_last_error_string(context));
    }

    spvc_context_destroy(context);
    return copy;
}

/// @brief Compiles HLSL of shader model 5.1 to DXBC with Windows' own compiler, d3dcompiler_47.dll, which Windows ships. Gives the DXBC, which
/// free frees, or nullptr; elsewhere than on Windows, always nullptr.
static void *GpuHlslToDxbc(const char *hlsl, const char *entry, bool vertex, usz *retSize)
{
    *retSize = 0;

#ifdef _WIN32
    if (GPU.d3dcompiler == nullptr)
    {
        GPU.d3dcompiler = LoadLibraryExA("d3dcompiler_47.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    }

    pD3DCompile compile = GPU.d3dcompiler == nullptr ? nullptr : (pD3DCompile)(void *)GetProcAddress(GPU.d3dcompiler, "D3DCompile");

    if (compile == nullptr)
    {
        ECS_LogError(GPU.plugin, "Cannot load Windows' HLSL compiler, d3dcompiler_47.dll: error %lu", GetLastError());
        return nullptr;
    }

    ID3DBlob *code = nullptr;
    ID3DBlob *errors = nullptr;
    HRESULT result = compile(hlsl, strlen(hlsl), nullptr, nullptr, nullptr, entry, vertex ? "vs_5_1" : "ps_5_1", 0, 0, &code, &errors);
    void *dxbc = nullptr;

    if (result < 0 || code == nullptr)
    {
        ECS_LogError(GPU.plugin, "Windows' HLSL compiler cannot compile a shader: %s",
                     errors != nullptr ? (const char *)errors->lpVtbl->GetBufferPointer(errors) : "it does not tell why");
    }
    else
    {
        *retSize = code->lpVtbl->GetBufferSize(code);
        dxbc = malloc(*retSize);

        if (dxbc != nullptr)
        {
            memcpy(dxbc, code->lpVtbl->GetBufferPointer(code), *retSize);
        }
    }

    if (code != nullptr)
    {
        code->lpVtbl->Release(code);
    }

    if (errors != nullptr)
    {
        errors->lpVtbl->Release(errors);
    }

    return dxbc;
#else
    (void)hlsl;
    (void)entry;
    (void)vertex;
    return nullptr;
#endif
}

/// @brief The Destroy function of the handle type gpu.shader.
static void GpuShaderDestroy(void *object)
{
    ECSGpuShader shader = object;
    ECSGpu_DestroyShader(&shader);
}

/// @brief Reads a shader's stage: "vertex" or "fragment".
/// @return false for another word.
static bool GpuReadStage(const char *stage, bool *retVertex)
{
    *retVertex = strcmp(stage, "vertex") == 0;
    return *retVertex || strcmp(stage, "fragment") == 0;
}

/// @brief Finds the code that a shader's description gives of a kind the GPU's driver takes: SPIR-V for Vulkan, DXIL for Direct3D 12, MSL for Metal; the first one given that it takes.
/// @param taken The kinds that the driver takes, as ECSGpu_GetShaderCodes gives them.
/// @return The code's kind, or 0 when the description gives no code that the driver takes.
static u32 GpuFindGivenCode(const ECSValue *desc, u32 taken, SHUSlice *retCode)
{
    const struct
    {
        const char *field;
        u32 kind;
    } codes[] = {{"spirv", ECSGpuShaderCode_Spirv}, {"dxil", ECSGpuShaderCode_Dxil}, {"msl", ECSGpuShaderCode_Msl}};

    for (usz i = 0; i < COUNT(codes); i++)
    {
        *retCode = ECSValue_GetBuffer(ECSValue_GetTableField(desc, codes[i].field), cs(nullptr, 0));

        if (retCode->size > 0 && (taken & codes[i].kind) != 0)
        {
            return codes[i].kind;
        }
    }

    return 0;
}

/// @brief Copies SPIR-V into words, aligned as SPIRV-Cross reads them.
/// @return The words, which the caller frees, or nullptr when the SPIR-V is empty, is not whole words, or cannot be copied.
static u32 *GpuCopySpirvWords(SHUSlice spirv)
{
    if (spirv.size == 0 || spirv.size % sizeof(u32) != 0)
    {
        return nullptr;
    }

    u32 *words = malloc(spirv.size);

    if (words != nullptr)
    {
        memcpy(words, spirv.data, spirv.size);
    }

    return words;
}

/// @brief Makes DXBC, for Direct3D 12, from SPIR-V words, through HLSL.
/// @return The DXBC, which the caller frees, or nullptr when it cannot be made.
static void *GpuSpirvToDxbc(const u32 *words, usz size, const char *entry, bool vertex, usz *retSize)
{
    char *hlsl = GpuSpirvToHlsl(words, size);
    void *dxbc = hlsl == nullptr ? nullptr : GpuHlslToDxbc(hlsl, entry, vertex, retSize);
    free(hlsl);
    return dxbc;
}

static void *GpuNewShader(const ECSValue *desc, const char **retError)
{
    const char *stage = ECSValue_GetString(ECSValue_GetTableField(desc, "stage"), "");
    bool vertex = false;
    *retError = nullptr;

    if (!ECS_Check(GPU.plugin, GpuReadStage(stage, &vertex), "A shader's stage is \"vertex\" or \"fragment\", not '%s'.", stage))
    {
        return nullptr;
    }

    if (!ECSGpu_IsAvailable())
    {
        ECS_Fail(GPU.plugin, retError, "gpu cannot make a shader: OpenECS has no GPU device");
        return nullptr;
    }

    u32 taken = ECSGpu_GetShaderCodes();
    SHUSlice code = {0};
    u32 kind = GpuFindGivenCode(desc, taken, &code);

    const char *entry = ECSValue_GetString(ECSValue_GetTableField(desc, "entry"), "main");
    const char *glsl = ECSValue_GetString(ECSValue_GetTableField(desc, "glsl"), nullptr);
    SHUSlice spirv = ECSValue_GetBuffer(ECSValue_GetTableField(desc, "spirv"), cs(nullptr, 0));
    void *made = nullptr; // code that gpu made, from GLSL or from SPIR-V, which it frees
    u32 uniformCount = 0;
    u32 samplerCount = 0;

    // GLSL compiles to SPIR-V, which serves a driver that takes it as it is; it and SPIR-V that was given also tell the counts a description leaves out
    if (kind == 0 && glsl != nullptr)
    {
        usz size = 0;
        char *error = nullptr;
        made = GpuCompileGlsl(glsl, vertex, &size, &error);

        if (made == nullptr)
        {
            ECS_Fail(GPU.plugin, retError, "Cannot compile a %s shader from GLSL: %s", stage, error != nullptr ? error : "glslang does not tell why");
            free(error);
            return nullptr;
        }

        spirv = cs(made, size);
        code = spirv;
        kind = taken & (u32)ECSGpuShaderCode_Spirv;
    }

    u32 *words = GpuCopySpirvWords(spirv);

    if (words != nullptr)
    {
        GpuCountResources(words, spirv.size, &uniformCount, &samplerCount);
    }

    // a driver that does not take SPIR-V, such as Direct3D 12's, gets DXBC made from it
    if (kind == 0 && words != nullptr && (taken & (u32)ECSGpuShaderCode_Dxbc) != 0)
    {
        usz size = 0;
        void *dxbc = GpuSpirvToDxbc(words, spirv.size, entry, vertex, &size);

        if (dxbc != nullptr)
        {
            free(made);
            made = dxbc;
            code = cs(dxbc, size);
            kind = ECSGpuShaderCode_Dxbc;
        }
    }

    free(words);

    if (kind == 0)
    {
        ECS_Fail(GPU.plugin, retError, "A shader needs code that the GPU's driver takes, or GLSL or SPIR-V that gpu turns into it: glsl, spirv, dxil or msl");
        free(made);
        return nullptr;
    }

    const ECSValue *givenUniforms = ECSValue_GetTableField(desc, "uniforms");
    const ECSValue *givenSamplers = ECSValue_GetTableField(desc, "samplers");
    const ECSGpuShaderDesc shaderDesc = {
        .stage = vertex ? ECSGpuStage_Vertex : ECSGpuStage_Fragment,
        .code = (ECSGpuShaderCode)kind,
        .bytes = csv(code),
        .entry = entry,
        .uniformCount = givenUniforms == nullptr ? uniformCount : (u32)SHUMax(0, ECSValue_GetInteger(givenUniforms, 0)),
        .samplerCount = givenSamplers == nullptr ? samplerCount : (u32)SHUMax(0, ECSValue_GetInteger(givenSamplers, 0)),
    };
    // a draw gives a stage no more than that (OpenECS DESIGN 5.5)
    if (shaderDesc.uniformCount > 1 || shaderDesc.samplerCount > (vertex ? 0U : 1U))
    {
        ECS_Fail(GPU.plugin, retError, "A %s shader reads one uniform block at most and %s, but this one reads %u and %u", stage,
                 vertex ? "no texture" : "one texture at most", shaderDesc.uniformCount, shaderDesc.samplerCount);
        free(made);
        return nullptr;
    }

    ECSGpuShader shader = nullptr;
    SHUResult result = ECSGpu_CreateShader(GPU.plugin, &shader, &shaderDesc, retError);
    free(made);
    return result ? nullptr : shader;
}

/// @brief gpu.compile: compiles GLSL to SPIR-V, so a plugin finds a shader's errors, or keeps the SPIR-V, which is kept until the next call.
static SHUSlice GpuCompile(const char *source, const char *stage, const char **retError)
{
    free(GPU.compiled);
    GPU.compiled = nullptr;
    *retError = nullptr;

    bool vertex = false;

    if (!ECS_Check(GPU.plugin, GpuReadStage(stage, &vertex), "A shader's stage is \"vertex\" or \"fragment\", not '%s'.", stage))
    {
        return cs(nullptr, 0);
    }

    usz size = 0;
    char *problem = nullptr;
    GPU.compiled = GpuCompileGlsl(source, vertex, &size, &problem);

    // a failure always says why, even when there was no memory for the reason
    if (GPU.compiled == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "%s", problem != nullptr ? problem : "gpu cannot compile the shader");
    }

    free(problem);
    return cs(GPU.compiled, size);
}

#pragma endregion Shaders

#pragma region Shapes

/// @brief One of the shapes' shaders.
typedef struct GpuShapeShader
{
    const char *stage;
    const char *glsl;
    SHUSliceView spirv; // what the GLSL compiles to
} GpuShapeShader;

#ifndef NDEBUG
/// @brief Checks that the SPIR-V in ShapeShaders.h is what its GLSL compiles to. If it is not, the program stops, and the log has the words to put there.
static void GpuCheckShapeShader(const GpuShapeShader *shader)
{
    usz size = 0;
    char *error = nullptr;
    u32 *spirv = GpuCompileGlsl(shader->glsl, strcmp(shader->stage, "vertex") == 0, &size, &error);

    if (spirv == nullptr)
    {
        ECS_LogError(GPU.plugin, "The shapes' %s shader does not compile: %s", shader->stage, error != nullptr ? error : "glslang does not tell why");
    }
    else if (size != shader->spirv.size || memcmp(spirv, shader->spirv.data, size) != 0)
    {
        char *words = nullptr;

        for (usz i = 0; i < size / sizeof(u32); i++)
        {
            // each word is as long as the next: 0x, eight digits, a comma and a space
            char word[13];
            (void)snprintf(word, sizeof(word), "0x%08X, ", spirv[i]);
            memcpy(arraddnptr(words, sizeof(word) - 1), word, sizeof(word) - 1);
        }

        ECS_LogError(GPU.plugin, "The SPIR-V of the shapes' %s shader in ShapeShaders.h is not what its GLSL compiles to: %.*s", shader->stage, (int)arrlen(words), words);
        arrfree(words);
        assert(false && "ShapeShaders.h needs the SPIR-V that the log has");
    }

    free(spirv);
    free(error);
}
#endif

/// @brief Makes a pipeline of the shapes' shaders.
/// @param blend How shapes mix with what is under them.
/// @return The pipeline, or nullptr if it cannot be made, which is logged.
static ECSGpuPipeline GpuMakeShapePipeline(ECSGpuBlend blend)
{
    static const ECSGpuAttribute attributes[] = {ECSGpuAttribute_Float2, ECSGpuAttribute_Float2, ECSGpuAttribute_Color};
    const GpuShapeShader sources[] = {
        {"vertex", GPU_VERTEX_SHADER, {GPU_VERTEX_SPIRV, sizeof(GPU_VERTEX_SPIRV)}},
        {"fragment", GPU_FRAGMENT_SHADER, {GPU_FRAGMENT_SPIRV, sizeof(GPU_FRAGMENT_SPIRV)}},
    };
    ECSGpuShader shaders[COUNT(sources)] = {0};
    ECSGpuPipeline pipeline = nullptr;
    const char *error = nullptr;

    for (usz i = 0; i < COUNT(sources) && error == nullptr; i++)
    {
#ifndef NDEBUG
        GpuCheckShapeShader(&sources[i]);
#endif

        ECSValue *desc = nullptr;
        ECSValue *stage = nullptr;
        ECSValue *spirv = nullptr;

        if (ECSValue_Create(&desc) || ECSValue_SetTableField(desc, "stage", &stage) || ECSValue_SetString(stage, sources[i].stage) || ECSValue_SetTableField(desc, "spirv", &spirv) ||
            ECSValue_SetBuffer(spirv, sources[i].spirv))
        {
            error = "out of memory";
        }
        else
        {
            shaders[i] = GpuNewShader(desc, &error);
        }

        ECSValue_Destroy(&desc);
    }

    const ECSGpuPipelineDesc pipelineDesc = {.vertex = shaders[0], .fragment = shaders[1], .attributes = attributes, .attributeCount = COUNT(attributes), .blend = blend};

    if (error != nullptr || ECSGpu_CreatePipeline(GPU.plugin, &pipeline, &pipelineDesc, &error))
    {
        ECS_LogError(GPU.plugin, "gpu cannot draw: %s", error);
    }

    ECSGpu_DestroyShader(&shaders[0]);
    ECSGpu_DestroyShader(&shaders[1]);
    return pipeline;
}

/// @brief Makes one more texture that keeps glyphs, clear but for its white square.
/// @return Its number, from 1, or -1 if it cannot be made, which is logged.
static i32 GpuAddAtlas(void)
{
    const usz size = (usz)GPU_ATLAS_SIZE * GPU_ATLAS_SIZE;
    u32 *pixels = calloc(size, sizeof(u32));

    if (pixels == nullptr)
    {
        return -1;
    }

    for (usz i = 0; i < (usz)GPU_ATLAS_WHITE * GPU_ATLAS_WHITE; i++)
    {
        pixels[i / GPU_ATLAS_WHITE * GPU_ATLAS_SIZE + i % GPU_ATLAS_WHITE] = 0xFFFFFFFF;
    }

    ECSGpuTexture texture = nullptr;
    SHUResult result = ECSGpu_CreateTexture(GPU.plugin, &texture, GPU_ATLAS_SIZE, GPU_ATLAS_SIZE, (SHUSliceView){pixels, size * sizeof(u32)}, nullptr);
    free(pixels);

    if (result)
    {
        return -1;
    }

    arrput(GPU.atlases, ((GpuAtlas){.texture = texture, .x = GPU_ATLAS_WHITE + 1, .rowHeight = GPU_ATLAS_WHITE}));
    return (i32)arrlen(GPU.atlases);
}

/// @brief Makes what gpu draws with, once, when something is first drawn. So the plugin loads without a GPU device, with its users, and a headless run that draws nothing waits for none.
/// @return true if gpu can draw.
static bool GpuStart(void)
{
    if (!GPU.started)
    {
        GPU.started = true;
        GPU.shapes = ECSGpu_IsAvailable() ? GpuMakeShapePipeline(ECSGpuBlend_Premultiplied) : nullptr;

        if (GPU.shapes != nullptr && GpuAddAtlas() < 0)
        {
            ECSGpu_DestroyPipeline(&GPU.shapes);
        }
    }

    return GPU.shapes != nullptr;
}

/// @brief Draws the shapes that wait, all at once.
static void GpuFlush(void)
{
    if (arrlenu(GPU.indices) > 0)
    {
        if (GPU.look.replaces && GPU.replaces == nullptr)
        {
            GPU.replaces = GpuMakeShapePipeline(ECSGpuBlend_None);
        }

        const f32 size[4] = {(f32)GPU.surface->width, (f32)GPU.surface->height};
        const f32 straight[4] = {GPU.look.straight ? 1.0f : 0.0f};
        const ECSGpuDraw draw = {
            .pipeline = GPU.look.replaces ? GPU.replaces : GPU.shapes,
            .vertexBytes = {GPU.vertices, arrlenu(GPU.vertices) * sizeof(GpuVertex)},
            .indexBytes = {GPU.indices, arrlenu(GPU.indices) * sizeof(u32)},
            .vertexUniforms = {size, sizeof(size)},
            .fragmentUniforms = {straight, sizeof(straight)},
            .texture = GPU.look.texture,
            .nearest = GPU.look.nearest,
            .clipped = true,
            .clip = {GPU.look.clip.x, GPU.look.clip.y, GPU.look.clip.width, GPU.look.clip.height},
        };

        if (draw.pipeline != nullptr && ECSGpu_Draw(GPU.surface, &draw))
        {
            ECS_LogWarn(GPU.plugin, "Some shapes are not drawn.");
        }
    }

    arrsetlen(GPU.vertices, 0);
    arrsetlen(GPU.indices, 0);
}

/// @brief Draws the shapes that wait when they sample a texture that is about to change or go.
static void GpuRelease(const GpuTexture *texture)
{
    if (GPU.look.texture == texture->texture)
    {
        GpuFlush();
    }
}

/// @brief Ends drawing into a surface once its Draw returns, before OpenECS sends what was drawn.
static void GpuFinish(ECSSurface *surface, void *data)
{
    (void)surface;
    (void)data;
    GpuFlush();
    GPU.surface = nullptr;
}

/// @brief Starts drawing into a GPU surface when the first call of a Draw draws into it; OpenECS ends it when the Draw returns.
/// @return false if the surface is not a GPU surface, or gpu cannot draw, which is logged.
static bool GpuBegin(ECSSurface *surface)
{
    if (GPU.surface == surface)
    {
        return true;
    }

    if (!ECS_Check(GPU.plugin, surface->type == ECSSurfaceType_Gpu, "gpu draws only into GPU surfaces."))
    {
        return false;
    }

    if (!GpuStart())
    {
        ECS_LogWarn(GPU.plugin, "gpu cannot draw: OpenECS has no GPU device.");
        return false;
    }

    if (ECSSurface_OnDrawn(surface, GpuFinish, nullptr))
    {
        ECS_LogError(GPU.plugin, "Cannot draw into a GPU surface: out of memory");
        return false;
    }

    GPU.surface = surface;
    GPU.clipped = false;
    return true;
}

/// @brief Adds vertices to the shapes that wait, once those that look otherwise are drawn.
/// @param look What the shape samples and how; its clip is filled in here.
/// @param count How many vertices the shape has.
/// @param retFirst Gets the number of the first one, for the shape's indices.
/// @return The vertices, to fill in.
static GpuVertex *GpuAddVertices(GpuLook look, usz count, u32 *retFirst)
{
    const GpuRect whole = {0, 0, GPU.surface->width, GPU.surface->height};
    look.clip = GPU.clipped ? GPU.clip : whole;
    const GpuLook *waiting = &GPU.look;

    if (arrlenu(GPU.vertices) > 0 && (waiting->texture != look.texture || waiting->nearest != look.nearest || waiting->straight != look.straight || waiting->replaces != look.replaces ||
                                      memcmp(&waiting->clip, &look.clip, sizeof(look.clip)) != 0))
    {
        GpuFlush();
    }

    GPU.look = look;
    *retFirst = (u32)arrlenu(GPU.vertices);
    return arraddnptr(GPU.vertices, count);
}

/// @brief The look of shapes in plain colours: they sample a white pixel of the first texture of glyphs, so shapes and text wait together.
static GpuLook GpuPlain(void)
{
    return (GpuLook){.texture = GPU.atlases[0].texture, .straight = true};
}

/// @brief A colour as vertices hold it.
static u32 GpuToVertexColor(ECSColor color)
{
    return (color & 0xFF00FF00U) | ((color >> 16U) & 0xFFU) | ((color & 0xFFU) << 16U);
}

/// @brief A vertex of a plain shape.
static GpuVertex GpuPlainVertex(f32 x, f32 y, u32 vertexColor)
{
    const f32 middle = (f32)GPU_ATLAS_WHITE / 2.0f / (f32)GPU_ATLAS_SIZE;
    return (GpuVertex){x, y, middle, middle, vertexColor};
}

/// @brief Adds the two triangles of four corners that go round.
static void GpuAddQuad(u32 first)
{
    const u32 quad[] = {first, first + 1, first + 2, first, first + 2, first + 3};
    memcpy(arraddnptr(GPU.indices, COUNT(quad)), quad, sizeof(quad));
}

/// @brief Adds a plain rectangle in pixels.
static void GpuAddRect(GpuLook look, f32 x, f32 y, f32 width, f32 height, ECSColor color)
{
    u32 first = 0;
    u32 vertexColor = GpuToVertexColor(color);
    GpuVertex *vertices = GpuAddVertices(look, 4, &first);
    vertices[0] = GpuPlainVertex(x, y, vertexColor);
    vertices[1] = GpuPlainVertex(x + width, y, vertexColor);
    vertices[2] = GpuPlainVertex(x + width, y + height, vertexColor);
    vertices[3] = GpuPlainVertex(x, y + height, vertexColor);
    GpuAddQuad(first);
}

// without a GPU device, gpu draws nothing, and a plugin chooses pixels instead
static bool GpuAvailable(void)
{
    return GpuStart();
}

static void GpuClear(ECSSurface *surface, ECSColor color)
{
    if (!GpuBegin(surface))
    {
        return;
    }

    if (GPU.clipped)
    {
        GpuLook look = GpuPlain();
        look.replaces = true;
        GpuAddRect(look, (f32)GPU.clip.x, (f32)GPU.clip.y, (f32)GPU.clip.width, (f32)GPU.clip.height, color);
        return;
    }

    // it covers the shapes that wait
    arrsetlen(GPU.vertices, 0);
    arrsetlen(GPU.indices, 0);
    ECSGpu_Clear(surface, color);
}

static void GpuFill(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, ECSColor color)
{
    if (GpuBegin(surface))
    {
        // whole pixels, as draw's fill, so the two draw the same edges
        f32 scale = surface->scale;
        GpuAddRect(GpuPlain(), roundf(x * scale), roundf(y * scale), roundf(width * scale), roundf(height * scale), color);
    }
}

static void GpuLine(ECSSurface *surface, f32 startX, f32 startY, f32 endX, f32 endY, f32 thickness, ECSColor color)
{
    f32 scale = surface->scale;
    f32 directionX = (endX - startX) * scale;
    f32 directionY = (endY - startY) * scale;
    f32 length = sqrtf(directionX * directionX + directionY * directionY);

    if (!GpuBegin(surface) || length <= 0.0f)
    {
        return;
    }

    // a line is a rectangle around it, of its thickness, in two triangles; the normal is half the thickness across it
    f32 normalX = -directionY / length * thickness * scale / 2.0f;
    f32 normalY = directionX / length * thickness * scale / 2.0f;
    u32 first = 0;
    u32 vertexColor = GpuToVertexColor(color);
    GpuVertex *vertices = GpuAddVertices(GpuPlain(), 4, &first);
    vertices[0] = GpuPlainVertex(startX * scale + normalX, startY * scale + normalY, vertexColor);
    vertices[1] = GpuPlainVertex(endX * scale + normalX, endY * scale + normalY, vertexColor);
    vertices[2] = GpuPlainVertex(endX * scale - normalX, endY * scale - normalY, vertexColor);
    vertices[3] = GpuPlainVertex(startX * scale - normalX, startY * scale - normalY, vertexColor);
    GpuAddQuad(first);
}

/// @brief Adds triangles.
/// @param points The points, x and y floats each, in layout units.
/// @param indices 32-bit numbers of the points, three for each triangle; a triangle with one past the points is left out. Without any, the points go in threes.
/// @param colors A colour for each point, or nullptr for one colour.
/// @param color The one colour.
static void GpuAddTriangles(SHUSlice points, SHUSlice indices, const ECSColor *colors, ECSColor color)
{
    usz count = points.size / (2 * sizeof(f32));
    usz indexCount = indices.size / sizeof(u32);

    if (count == 0 || count > INT32_MAX || indexCount > INT32_MAX)
    {
        return;
    }

    u32 first = 0;
    f32 scale = GPU.surface->scale;
    const f32 *places = points.data;
    const u32 *numbers = indices.data;
    GpuVertex *vertices = GpuAddVertices(GpuPlain(), count, &first);

    for (usz i = 0; i < count; i++)
    {
        vertices[i] = GpuPlainVertex(places[2 * i] * scale, places[2 * i + 1] * scale, GpuToVertexColor(colors == nullptr ? color : colors[i]));
    }

    for (usz i = 0; i + 2 < (indexCount == 0 ? count : indexCount); i += 3)
    {
        const u32 triangle[] = {indexCount == 0 ? (u32)i : numbers[i], indexCount == 0 ? (u32)i + 1 : numbers[i + 1], indexCount == 0 ? (u32)i + 2 : numbers[i + 2]};

        if (triangle[0] < count && triangle[1] < count && triangle[2] < count)
        {
            u32 *added = arraddnptr(GPU.indices, 3);
            added[0] = first + triangle[0];
            added[1] = first + triangle[1];
            added[2] = first + triangle[2];
        }
    }
}

static void GpuTriangles(ECSSurface *surface, SHUSlice points, SHUSlice indices, ECSColor color)
{
    if (GpuBegin(surface))
    {
        GpuAddTriangles(points, indices, nullptr, color);
    }
}

// each colour is ARGB, not premultiplied, as a colour text is, and blends across its triangles
static void GpuMesh(ECSSurface *surface, SHUSlice points, SHUSlice colors, SHUSlice indices)
{
    usz count = points.size / (2 * sizeof(f32));

    if (GpuBegin(surface) && ECS_Check(GPU.plugin, count > 0 && colors.size / sizeof(ECSColor) >= count, "A mesh needs points, and a colour for each of them."))
    {
        GpuAddTriangles(points, indices, colors.data, 0);
    }
}

static void GpuOutline(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, f32 thickness, ECSColor color)
{
    if (!GpuBegin(surface))
    {
        return;
    }

    // whole pixels, as draw's outline, so the two draw the same edge
    f32 scale = surface->scale;
    f32 left = roundf(x * scale);
    f32 top = roundf(y * scale);
    f32 w = roundf(width * scale);
    f32 h = roundf(height * scale);
    f32 edge = SHUMax(1.0f, roundf(thickness * scale));
    edge = SHUMin(edge, floorf(SHUMin(w, h) / 2.0f) + 1.0f);

    if (w <= 0.0f || h <= 0.0f)
    {
        return;
    }

    const f32 rects[][4] = {{left, top, w, edge}, {left, top + h - edge, w, edge}, {left, top + edge, edge, h - 2.0f * edge}, {left + w - edge, top + edge, edge, h - 2.0f * edge}};

    for (usz i = 0; i < COUNT(rects); i++)
    {
        if (rects[i][2] > 0.0f && rects[i][3] > 0.0f)
        {
            GpuAddRect(GpuPlain(), rects[i][0], rects[i][1], rects[i][2], rects[i][3], color);
        }
    }
}

/// @brief A rectangle with rounded corners in pixels, whose edges are drawn as rings of points around it.
typedef struct GpuRounded
{
    f32 centerX;
    f32 centerY;
    f32 halfWidth;
    f32 halfHeight;
    f32 radius;   // of the corners, at most half the shorter side
    u32 segments; // of each corner, the same for every ring, so rings pair point by point
} GpuRounded;

/// @brief Puts the points of the shape's edge moved outward by a distance, inward when negative, at vertices, 4 * (segments + 1) of them; the corners grow or shrink with it, and a
/// corner that would shrink past nothing stays sharp.
static void GpuRoundedRing(const GpuRounded *shape, f32 distance, GpuVertex *vertices, u32 vertexColor)
{
    f32 halfWidth = SHUMax(shape->halfWidth + distance, 0.0f);
    f32 halfHeight = SHUMax(shape->halfHeight + distance, 0.0f);
    f32 radius = CLAMP(shape->radius + distance, 0.0f, SHUMin(halfWidth, halfHeight));
    // the corners' centres, going round from the bottom right, as the angles go with y down
    const f32 signs[4][2] = {{1.0f, 1.0f}, {-1.0f, 1.0f}, {-1.0f, -1.0f}, {1.0f, -1.0f}};

    for (u32 corner = 0; corner < 4; corner++)
    {
        f32 cornerX = shape->centerX + signs[corner][0] * (halfWidth - radius);
        f32 cornerY = shape->centerY + signs[corner][1] * (halfHeight - radius);

        for (u32 i = 0; i <= shape->segments; i++)
        {
            f32 angle = ((f32)corner + (f32)i / (f32)shape->segments) * GPU_PI / 2.0f;
            *vertices++ = GpuPlainVertex(cornerX + cosf(angle) * radius, cornerY + sinf(angle) * radius, vertexColor);
        }
    }
}

/// @brief Adds the triangles that join a ring to the one before it, two for each pair of points.
/// @param ring The number of the ring's first vertex.
static void GpuRoundedJoin(u32 ring, u32 ringPoints)
{
    const usz count = (usz)ringPoints * 6;
    u32 *indices = arraddnptr(GPU.indices, count);

    for (u32 i = 0; i < ringPoints; i++)
    {
        u32 outerHere = ring - ringPoints + i;
        u32 outerNext = ring - ringPoints + (i + 1) % ringPoints;
        u32 innerHere = ring + i;
        u32 innerNext = ring + (i + 1) % ringPoints;
        const u32 quad[] = {outerHere, outerNext, innerNext, outerHere, innerNext, innerHere};
        memcpy(indices + (usz)i * COUNT(quad), quad, sizeof(quad));
    }
}

/// @brief Adds the triangles that fan from the middle point to a ring's points.
static void GpuRoundedFan(u32 ring, u32 ringPoints, u32 middle)
{
    const usz count = (usz)ringPoints * 3;
    u32 *indices = arraddnptr(GPU.indices, count);

    for (u32 i = 0; i < ringPoints; i++)
    {
        const u32 fan[] = {middle, ring + i, ring + (i + 1) % ringPoints};
        memcpy(indices + (usz)i * COUNT(fan), fan, sizeof(fan));
    }
}

/// @brief Draws a rounded rectangle in pixels, or a ring of one inward from its edge, with edges half a pixel soft on each side, as draw's are: rings of points at each soft edge, the
/// inner points of the colour and the outer clear, joined by triangles.
static void GpuRoundedPixels(f32 x, f32 y, f32 width, f32 height, f32 radius, f32 thickness, ECSColor color)
{
    if (width <= 0.0f || height <= 0.0f)
    {
        return;
    }

    GpuRounded shape = {x + width / 2.0f, y + height / 2.0f, width / 2.0f, height / 2.0f, CLAMP(radius, 0.0f, SHUMin(width, height) / 2.0f), 1};
    // a point about every two pixels of the corner's curve, for the widest ring
    shape.segments = (u32)CLAMP(ceilf((shape.radius + 0.5f) * GPU_PI / 4.0f), 1.0f, (f32)(GPU_CORNER_POINTS - 1));
    // a ring that reaches the middle is the whole shape
    bool filled = thickness <= 0.0f || thickness >= SHUMin(shape.halfWidth, shape.halfHeight);

    // the rings' distances out from the edge, and whether their points are clear; the solid rings of a band, half a pixel inside each of its edges, meet in its middle when it is thin; a
    // fill has a point in the middle too
    const f32 rings[4] = {0.5f, filled ? -0.5f : SHUMax(-0.5f, -thickness / 2.0f), filled ? 0.0f : SHUMin(0.5f - thickness, -thickness / 2.0f), -thickness - 0.5f};
    const bool clear[4] = {true, false, false, true};
    u32 ringCount = filled ? 2 : 4;
    u32 ringPoints = 4 * (shape.segments + 1);
    u32 first = 0;
    GpuVertex *vertices = GpuAddVertices(GpuPlain(), (usz)ringCount * ringPoints + (filled ? 1 : 0), &first);

    for (u32 ring = 0; ring < ringCount; ring++)
    {
        GpuRoundedRing(&shape, rings[ring], vertices + (usz)ring * ringPoints, GpuToVertexColor(clear[ring] ? color & 0x00FFFFFFU : color));

        if (ring > 0)
        {
            GpuRoundedJoin(first + ring * ringPoints, ringPoints);
        }
    }

    // a fill: the inner ring's points fan from the middle
    if (filled)
    {
        u32 middle = ringCount * ringPoints;
        vertices[middle] = GpuPlainVertex(shape.centerX, shape.centerY, GpuToVertexColor(color));
        GpuRoundedFan(first + ringPoints, ringPoints, first + middle);
    }
}

// a circle is a square whose corners are rounded by half its size, as draw's
static void GpuCircle(ECSSurface *surface, f32 x, f32 y, f32 radius, f32 thickness, ECSColor color)
{
    if (GpuBegin(surface))
    {
        f32 scale = surface->scale;
        f32 pixelRadius = radius * scale;
        GpuRoundedPixels(x * scale - pixelRadius, y * scale - pixelRadius, 2.0f * pixelRadius, 2.0f * pixelRadius, pixelRadius, thickness > 0.0f ? SHUMax(thickness * scale, 1.0f) : 0.0f, color);
    }
}

static void GpuRoundedFill(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, f32 radius, ECSColor color)
{
    if (GpuBegin(surface))
    {
        f32 scale = surface->scale;
        GpuRoundedPixels(x * scale, y * scale, width * scale, height * scale, radius * scale, 0.0f, color);
    }
}

static void GpuRoundedOutline(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, f32 radius, f32 thickness, ECSColor color)
{
    if (GpuBegin(surface))
    {
        f32 scale = surface->scale;
        GpuRoundedPixels(x * scale, y * scale, width * scale, height * scale, radius * scale, SHUMax(thickness * scale, 1.0f), color);
    }
}

/// @brief Draws only inside a rectangle while a function runs, and inside the clip around it; the clip before comes back when it returns.
static void GpuClipTo(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, void (*body)(void))
{
    if (body == nullptr || !GpuBegin(surface))
    {
        return;
    }

    bool wasClipped = GPU.clipped;
    GpuRect before = GPU.clip;
    GpuRect outer = wasClipped ? before : (GpuRect){0, 0, surface->width, surface->height};
    f32 scale = surface->scale;
    i32 left = SHUMax(outer.x, (i32)roundf(x * scale));
    i32 top = SHUMax(outer.y, (i32)roundf(y * scale));
    i32 right = SHUMin(outer.x + outer.width, (i32)roundf(x * scale) + (i32)roundf(width * scale));
    i32 bottom = SHUMin(outer.y + outer.height, (i32)roundf(y * scale) + (i32)roundf(height * scale));

    // an empty overlap leaves nothing to draw into
    GPU.clipped = true;
    GPU.clip = right > left && bottom > top ? (GpuRect){left, top, right - left, bottom - top} : (GpuRect){0};

    // an error in the function is reported, and the clip still ends here
    body();

    GPU.clipped = wasClipped;
    GPU.clip = before;
}

#pragma endregion Shapes

#pragma region Textures

/// @brief The Destroy function of the handle type gpu.texture.
static void GpuTextureDestroy(void *object)
{
    GpuTexture *texture = object;
    GpuRelease(texture);
    ECSGpu_DestroyTexture(&texture->texture);
    free(texture);
}

static void *GpuNewTexture(i32 width, i32 height, SHUSlice pixels, const char **retError)
{
    *retError = nullptr;

    if (!ECS_Check(GPU.plugin, width >= 1 && height >= 1 && pixels.size == (usz)width * (usz)height * 4, "A texture needs a size of at least 1 by 1, and 4 bytes of pixels for each pixel."))
    {
        return nullptr;
    }

    GpuTexture *texture = calloc(1, sizeof(GpuTexture));

    if (texture == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "out of memory");
        return nullptr;
    }

    // its pixels are ARGB with premultiplied alpha, and blend so; draw's images are not premultiplied
    texture->width = width;
    texture->height = height;

    if (ECSGpu_CreateTexture(GPU.plugin, &texture->texture, width, height, csv(pixels), retError))
    {
        free(texture);
        return nullptr;
    }

    return texture;
}

static bool GpuUpdateTexture(void *textureHandle, SHUSlice pixels, const char **retError)
{
    GpuTexture *texture = textureHandle;
    *retError = nullptr;

    if (!ECS_Check(GPU.plugin, pixels.size == (usz)texture->width * (usz)texture->height * 4, "A %dx%d texture takes %d bytes of pixels.", texture->width, texture->height, texture->width * texture->height * 4))
    {
        return false;
    }

    GpuRelease(texture);
    return ECSGpu_UpdateTexture(texture->texture, 0, 0, texture->width, texture->height, csv(pixels), retError) == SHUResult_Ok;
}

static void GpuTextureSize(void *textureHandle, i32 *retWidth, i32 *retHeight)
{
    GpuTexture *texture = textureHandle;

    *retWidth = texture->width;
    *retHeight = texture->height;
}

static void GpuSetTextureFilter(void *textureHandle, const char *filter)
{
    GpuTexture *texture = textureHandle;
    bool nearest = strcmp(filter, "nearest") == 0;

    if (ECS_Check(GPU.plugin, nearest || strcmp(filter, "linear") == 0, "A texture's filter is \"linear\" or \"nearest\", not \"%s\".", filter))
    {
        texture->nearest = nearest;
    }
}

static const char *GpuTextureFilter(void *textureHandle)
{
    GpuTexture *texture = textureHandle;

    return texture->nearest ? "nearest" : "linear";
}

static void GpuFreeTexture(void *texture)
{
    ECSHandle_Free(GPU.plugin, "texture", texture);
}

static void GpuImageTransformed(ECSSurface *surface, void *textureHandle, f32 x, f32 y, f32 width, f32 height, f32 angle, ECSColor color)
{
    GpuTexture *texture = textureHandle;

    if (!GpuBegin(surface))
    {
        return;
    }

    // the corners go round from the top left, and turn around the middle; the colour multiplies each pixel's
    f32 scale = surface->scale;
    f32 halfWidth = width * scale / 2.0f;
    f32 halfHeight = height * scale / 2.0f;
    f32 cosine = angle == 0.0f ? 1.0f : cosf(angle * GPU_PI / 180.0f);
    f32 sine = angle == 0.0f ? 0.0f : sinf(angle * GPU_PI / 180.0f);
    const f32 corners[4][2] = {{0.0f, 0.0f}, {1.0f, 0.0f}, {1.0f, 1.0f}, {0.0f, 1.0f}};
    u32 first = 0;
    GpuVertex *vertices = GpuAddVertices((GpuLook){.texture = texture->texture, .nearest = texture->nearest}, 4, &first);

    for (usz i = 0; i < COUNT(corners); i++)
    {
        f32 fromX = (corners[i][0] * 2.0f - 1.0f) * halfWidth;
        f32 fromY = (corners[i][1] * 2.0f - 1.0f) * halfHeight;
        vertices[i] = (GpuVertex){x * scale + halfWidth + fromX * cosine - fromY * sine, y * scale + halfHeight + fromX * sine + fromY * cosine, corners[i][0], corners[i][1], GpuToVertexColor(color)};
    }

    GpuAddQuad(first);
}

static void GpuImage(ECSSurface *surface, void *texture, f32 x, f32 y, f32 width, f32 height)
{
    GpuImageTransformed(surface, texture, x, y, width, height, 0.0f, 0xFFFFFFFF);
}

#pragma endregion Textures

#pragma region Text

/// @brief Puts a glyph's picture, which draw gives, in a texture of glyphs: in the row that is being filled, else in a row below it, else in one more texture. A pixel is left clear around
/// it, so a glyph that is drawn larger or smaller takes nothing from its neighbours.
/// @return Where it is; its atlas is -1 if it cannot be put anywhere.
static GpuGlyph GpuPlaceGlyph(i32 number)
{
    i32 width = 0;
    i32 height = 0;
    SHUSlice picture = GPU.Glyph(number, &width, &height);

    if (picture.size == 0 || width + 2 > GPU_ATLAS_SIZE || height + 2 > GPU_ATLAS_SIZE)
    {
        return (GpuGlyph){.atlas = -1};
    }

    GpuAtlas *atlas = &arrlast(GPU.atlases);

    if (atlas->x + width + 1 > GPU_ATLAS_SIZE)
    {
        atlas->y += atlas->rowHeight + 1;
        atlas->x = 1;
        atlas->rowHeight = 0;
    }

    if (atlas->y + height + 1 > GPU_ATLAS_SIZE)
    {
        if (GpuAddAtlas() < 0)
        {
            return (GpuGlyph){.atlas = -1};
        }

        atlas = &arrlast(GPU.atlases);
    }

    GpuGlyph glyph = {.atlas = (i32)arrlen(GPU.atlases), .x = atlas->x, .y = atlas->y};

    if (ECSGpu_UpdateTexture(atlas->texture, glyph.x, glyph.y, width, height, csv(picture), nullptr))
    {
        return (GpuGlyph){.atlas = -1};
    }

    atlas->x += width + 1;
    atlas->rowHeight = SHUMax(atlas->rowHeight, height);
    return glyph;
}

/// @brief Finds a glyph's picture in the textures of glyphs, and puts it there the first time.
/// @return Where it is; its atlas is -1 if it cannot be drawn.
static GpuGlyph GpuFindOrPlaceGlyph(i32 number)
{
    while (arrlen(GPU.glyphs) <= number)
    {
        arrput(GPU.glyphs, (GpuGlyph){0});
    }

    if (GPU.glyphs[number].atlas == 0)
    {
        GPU.glyphs[number] = GpuPlaceGlyph(number);
    }

    return GPU.glyphs[number];
}

/// @brief Makes the four vertices of a glyph of a text, whose colour is left out.
/// @return false for a glyph that cannot be drawn.
static bool GpuGlyphCorners(const GpuPlace *place, GpuGlyph glyph, f32 left, f32 top, GpuVertex *retVertices)
{
    const i32 corners[4][2] = {{0, 0}, {1, 0}, {1, 1}, {0, 1}};

    for (usz i = 0; i < COUNT(corners); i++)
    {
        i32 x = corners[i][0] * place->width;
        i32 y = corners[i][1] * place->height;
        retVertices[i] = (GpuVertex){left + (f32)(place->x + x), top + (f32)(place->y + y), (f32)(glyph.x + x) / (f32)GPU_ATLAS_SIZE, (f32)(glyph.y + y) / (f32)GPU_ATLAS_SIZE, 0xFFFFFFFF};
    }

    return glyph.atlas > 0;
}

// each glyph is a rectangle of its picture, between the shapes drawn before and after, so text and shapes keep their order
static f32 GpuText(ECSSurface *surface, void *font, const char *text, f32 x, f32 y, f32 size, ECSColor color)
{
    if (text[0] == '\0' || !GpuBegin(surface))
    {
        return 0.0f;
    }

    f32 width = 0.0f;
    f32 height = 0.0f;
    SHUSlice glyphs = GPU.Glyphs(font, text, size * surface->scale, &width, &height);
    const GpuPlace *places = glyphs.data;
    f32 left = roundf(x * surface->scale);
    f32 top = roundf(y * surface->scale);

    for (usz i = 0; i < glyphs.size / sizeof(GpuPlace); i++)
    {
        const GpuPlace *place = &places[i];

        if (place->glyph == 0)
        {
            GpuAddRect(GpuPlain(), left + (f32)place->x, top + (f32)place->y, (f32)place->width, (f32)place->height, color);
            continue;
        }

        GpuGlyph glyph = GpuFindOrPlaceGlyph(place->glyph);
        GpuVertex corners[4];

        if (GpuGlyphCorners(place, glyph, left, top, corners))
        {
            // a glyph with colours of its own keeps them, and only fades with the text
            u32 first = 0;
            u32 vertexColor = GpuToVertexColor(place->colored != 0 ? color | 0x00FFFFFFU : color);
            GpuVertex *vertices = GpuAddVertices((GpuLook){.texture = GPU.atlases[glyph.atlas - 1].texture, .straight = true}, COUNT(corners), &first);

            for (usz j = 0; j < COUNT(corners); j++)
            {
                vertices[j] = corners[j];
                vertices[j].color = vertexColor;
            }

            GpuAddQuad(first);
        }
    }

    return width / surface->scale;
}

/// @brief Makes a value a part of a glyphs value: the number of a texture of glyphs, and vertices and indices of the text's glyphs in it.
static SHUResult GpuFillGlyphPart(ECSValue *retPart, i64 atlas, const f32 *vertices, const u32 *indices)
{
    ECSValue *field = nullptr;
    ECSValue_SetTable(retPart);
    SHU_ReturnResult(ECSValue_SetTableField(retPart, "atlas", &field));
    ECSValue_SetInteger(field, atlas);
    SHU_ReturnResult(ECSValue_SetTableField(retPart, "count", &field));
    ECSValue_SetInteger(field, arrlen(indices));
    SHU_ReturnResult(ECSValue_SetTableField(retPart, "vertices", &field));
    SHU_ReturnResult(ECSValue_SetBuffer(field, (SHUSliceView){vertices, arrlenu(vertices) * sizeof(f32)}));
    SHU_ReturnResult(ECSValue_SetTableField(retPart, "indices", &field));
    return ECSValue_SetBuffer(field, (SHUSliceView){indices, arrlenu(indices) * sizeof(u32)});
}

/// @brief Adds a part to a glyphs value's list of parts, for one texture of glyphs, if it holds some of the text's.
/// @param atlas The texture's number, from 1. The first one holds the text's filled rectangles too, as it is white in its corner.
static SHUResult GpuAddGlyphPart(ECSValue *parts, SHUSlice glyphs, i32 atlas)
{
    const GpuPlace *places = glyphs.data;
    f32 *vertices = nullptr;
    u32 *indices = nullptr;

    for (usz i = 0; i < glyphs.size / sizeof(GpuPlace); i++)
    {
        const GpuPlace *place = &places[i];
        GpuGlyph glyph = place->glyph == 0 ? (GpuGlyph){.atlas = 1} : GpuFindOrPlaceGlyph(place->glyph);
        GpuVertex corners[4];

        if (glyph.atlas != atlas || !GpuGlyphCorners(place, glyph, 0.0f, 0.0f, corners))
        {
            continue;
        }

        // a vertex is x, y, u and v, four floats
        u32 first = (u32)(arrlenu(vertices) / 4);
        const u32 quad[] = {first, first + 1, first + 2, first, first + 2, first + 3};
        memcpy(arraddnptr(indices, COUNT(quad)), quad, sizeof(quad));

        for (usz j = 0; j < COUNT(corners); j++)
        {
            GpuVertex corner = place->glyph == 0 ? GpuPlainVertex(corners[j].x, corners[j].y, 0) : corners[j];
            const f32 vertex[] = {corner.x, corner.y, corner.u, corner.v};
            memcpy(arraddnptr(vertices, COUNT(vertex)), vertex, sizeof(vertex));
        }
    }

    ECSValue *part = nullptr;
    SHUResult result = arrlenu(indices) == 0 ? SHUResult_Ok : ECSValue_AddListItem(parts, &part);

    if (part != nullptr)
    {
        result = GpuFillGlyphPart(part, atlas, vertices, indices);
    }

    arrfree(vertices);
    arrfree(indices);
    return result;
}

/// @brief Makes a value a glyphs value: the text's size, and a part for each texture that holds some of its glyphs.
static SHUResult GpuFillGlyphs(ECSValue *retGlyphs, SHUSlice glyphs, f32 width, f32 height)
{
    const GpuPlace *places = glyphs.data;
    ECSValue *field = nullptr;
    ECSValue *parts = nullptr;
    ECSValue_SetTable(retGlyphs);
    SHU_ReturnResult(ECSValue_SetTableField(retGlyphs, "width", &field));
    ECSValue_SetNumber(field, width);
    SHU_ReturnResult(ECSValue_SetTableField(retGlyphs, "height", &field));
    ECSValue_SetNumber(field, height);
    SHU_ReturnResult(ECSValue_SetTableField(retGlyphs, "parts", &parts));
    ECSValue_SetTable(parts);

    // glyphs that are new take their places first, as they may need one more texture
    for (usz i = 0; i < glyphs.size / sizeof(GpuPlace); i++)
    {
        // an underline or a strike is a filled rectangle, and no glyph
        if (places[i].glyph != 0)
        {
            (void)GpuFindOrPlaceGlyph(places[i].glyph);
        }
    }

    for (i32 atlas = 1; atlas <= arrlen(GPU.atlases); atlas++)
    {
        SHU_ReturnResult(GpuAddGlyphPart(parts, glyphs, atlas));
    }

    return SHUResult_Ok;
}

/// @brief Gives the glyphs of a text for a plugin's own pipeline: the rectangles of its glyphs in the textures of glyphs, which a draw samples by number.
static void GpuGlyphs(void *font, const char *text, f32 size, ECSValue *retGlyphs, const char **retError)
{
    ECSValue_SetNil(retGlyphs);
    *retError = nullptr;

    if (text[0] == '\0')
    {
        return;
    }

    if (!GpuStart())
    {
        ECS_Fail(GPU.plugin, retError, "gpu cannot give glyphs: OpenECS has no GPU device");
        return;
    }

    f32 width = 0.0f;
    f32 height = 0.0f;
    SHUSlice glyphs = GPU.Glyphs(font, text, size, &width, &height);

    if (height <= 0.0f || GpuFillGlyphs(retGlyphs, glyphs, width, height))
    {
        ECSValue_SetNil(retGlyphs);
        ECS_Fail(GPU.plugin, retError, "The glyphs of a text cannot be made: %s", height <= 0.0f ? "the font cannot be opened" : "out of memory");
    }
}

#pragma endregion Text

#pragma region Pipelines

/// @brief The Destroy function of the handle type gpu.buffer.
static void GpuBufferDestroy(void *object)
{
    GpuBuffer *buffer = object;
    ECSGpu_DestroyBuffer(&buffer->buffer);
    free(buffer);
}

/// @brief Checks the bytes that a buffer is given.
static bool GpuCheckBytes(bool index, SHUSlice bytes)
{
    return ECS_Check(GPU.plugin, bytes.size > 0 && bytes.size <= UINT32_MAX && (!index || bytes.size % sizeof(u32) == 0),
                     index ? "An index buffer needs 32-bit indices, 4 bytes each." : "A buffer needs bytes.");
}

static bool GpuUpdateBuffer(void *bufferHandle, SHUSlice bytes, const char **retError)
{
    GpuBuffer *buffer = bufferHandle;
    *retError = nullptr;

    if (!GpuCheckBytes(buffer->index, bytes) || ECSGpu_UpdateBuffer(buffer->buffer, csv(bytes), retError))
    {
        return false;
    }

    buffer->size = bytes.size;
    return true;
}

static void *GpuNewBuffer(const char *usage, SHUSlice bytes, const char **retError)
{
    bool index = strcmp(usage, "index") == 0;
    *retError = nullptr;

    if (!ECS_Check(GPU.plugin, index || strcmp(usage, "vertex") == 0, "A buffer is for \"vertex\" or \"index\" data, not '%s'.", usage) || !GpuCheckBytes(index, bytes))
    {
        return nullptr;
    }

    GpuBuffer *buffer = calloc(1, sizeof(GpuBuffer));

    if (buffer == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "out of memory");
        return nullptr;
    }

    buffer->index = index;
    buffer->size = bytes.size;

    if (ECSGpu_CreateBuffer(GPU.plugin, &buffer->buffer, index ? ECSGpuBufferUsage_Indices : ECSGpuBufferUsage_Vertices, csv(bytes), retError))
    {
        free(buffer);
        return nullptr;
    }

    return buffer;
}

static i32 GpuBufferSize(void *bufferHandle)
{
    GpuBuffer *buffer = bufferHandle;

    return (i32)buffer->size;
}

static void GpuFreeBuffer(void *buffer)
{
    ECSHandle_Free(GPU.plugin, "buffer", buffer);
}

/// @brief The Destroy function of the handle type gpu.pipeline.
static void GpuPipelineDestroy(void *object)
{
    ECSGpuPipeline pipeline = object;
    ECSGpu_DestroyPipeline(&pipeline);
}

/// @brief Finds a word in a list of names, which are in the order of their values.
/// @note The index is written only when the word is found, so it stays below the count and an index into the names' values never reads outside them.
static bool GpuFindName(const char *word, const char *const *names, usz count, usz *retIndex)
{
    for (usz i = 0; i < count; i++)
    {
        if (strcmp(word, names[i]) == 0)
        {
            *retIndex = i;
            return true;
        }
    }

    return false;
}

static void *GpuNewPipeline(const ECSValue *desc, const char **retError)
{
    // the names of the enums' values, in their order
    static const char *const attributeNames[] = {"float", "float2", "float3", "float4", "color"};
    static const char *const primitiveNames[] = {"triangles", "triangleStrip", "lines", "lineStrip", "points"};
    static const char *const cullNames[] = {"none", "front", "back"};
    static const char *const blendNames[] = {"none", "alpha", "premultiplied", "add"};
    ECSGpuShader vertex = ECSValue_GetHandle(ECSValue_GetTableField(desc, "vertex"), "gpu.shader");
    ECSGpuShader fragment = ECSValue_GetHandle(ECSValue_GetTableField(desc, "fragment"), "gpu.shader");
    const ECSValue *given = ECSValue_GetTableField(desc, "attributes");
    usz count = ECSValue_GetListCount(given);
    *retError = nullptr;

    if (!ECS_Check(GPU.plugin, vertex != nullptr && fragment != nullptr && count > 0 && count <= GPU_ATTRIBUTES, "A pipeline needs a vertex shader, a fragment shader, and from 1 to 16 attributes."))
    {
        return nullptr;
    }

    ECSGpuAttribute attributes[GPU_ATTRIBUTES] = {0};

    for (usz i = 0; i < count; i++)
    {
        const char *name = ECSValue_GetString(ECSValue_GetListItem(given, i), "");
        usz chosen = 0;

        if (!ECS_Check(GPU.plugin, GpuFindName(name, attributeNames, COUNT(attributeNames), &chosen), "A vertex attribute is float, float2, float3, float4 or color, not '%s'.", name))
        {
            return nullptr;
        }

        attributes[i] = (ECSGpuAttribute)chosen;
    }

    usz primitive = 0;
    usz cull = 0;
    usz blend = 0;
    bool found = GpuFindName(ECSValue_GetString(ECSValue_GetTableField(desc, "primitive"), "triangles"), primitiveNames, COUNT(primitiveNames), &primitive);
    found = GpuFindName(ECSValue_GetString(ECSValue_GetTableField(desc, "cull"), "none"), cullNames, COUNT(cullNames), &cull) && found;
    found = GpuFindName(ECSValue_GetString(ECSValue_GetTableField(desc, "blend"), "none"), blendNames, COUNT(blendNames), &blend) && found;

    if (!ECS_Check(GPU.plugin, found, "A pipeline's primitive is triangles, triangleStrip, lines, lineStrip or points; its cull none, front or back; its blend none, alpha, premultiplied or add."))
    {
        return nullptr;
    }

    const ECSGpuPipelineDesc pipelineDesc = {
        .vertex = vertex,
        .fragment = fragment,
        .attributes = attributes,
        .attributeCount = count,
        .primitive = (ECSGpuPrimitive)primitive,
        .cull = (ECSGpuCull)cull,
        .blend = (ECSGpuBlend)blend,
        .depth = ECSValue_GetBool(ECSValue_GetTableField(desc, "depth"), true),
    };
    ECSGpuPipeline pipeline = nullptr;
    return ECSGpu_CreatePipeline(GPU.plugin, &pipeline, &pipelineDesc, retError) ? nullptr : pipeline;
}

static void GpuDraw(ECSSurface *surface, void *pipeline, const ECSValue *draw)
{
    if (!GpuBegin(surface))
    {
        return;
    }

    GpuBuffer *vertices = ECSValue_GetHandle(ECSValue_GetTableField(draw, "vertices"), "gpu.buffer");
    GpuBuffer *indices = ECSValue_GetHandle(ECSValue_GetTableField(draw, "indices"), "gpu.buffer");
    GpuTexture *texture = ECSValue_GetHandle(ECSValue_GetTableField(draw, "texture"), "gpu.texture");
    i64 atlas = ECSValue_GetInteger(ECSValue_GetTableField(draw, "atlas"), 0);

    if (!ECS_Check(GPU.plugin, vertices != nullptr && !vertices->index && (indices == nullptr || indices->index), "A draw needs a vertex buffer as its vertices, and an index buffer as its indices, if it has any."))
    {
        return;
    }

    // a texture of glyphs, by the number that gpu.glyphs gave, in place of a texture; OpenECS takes a count of 0 as all
    bool glyphs = texture == nullptr && atlas > 0 && atlas <= arrlen(GPU.atlases);
    i64 count = ECSValue_GetInteger(ECSValue_GetTableField(draw, "count"), INT64_MAX);
    SHUSlice vertexUniforms = ECSValue_GetBuffer(ECSValue_GetTableField(draw, "vertexUniforms"), cs(nullptr, 0));
    SHUSlice fragmentUniforms = ECSValue_GetBuffer(ECSValue_GetTableField(draw, "fragmentUniforms"), cs(nullptr, 0));
    const ECSGpuDraw drawn = {
        .pipeline = pipeline,
        .vertices = vertices->buffer,
        .indices = indices == nullptr ? nullptr : indices->buffer,
        .count = (usz)SHUMax(count, 0),
        .vertexUniforms = {vertexUniforms.data, vertexUniforms.size},
        .fragmentUniforms = {fragmentUniforms.data, fragmentUniforms.size},
        .texture = texture != nullptr ? texture->texture : glyphs ? GPU.atlases[atlas - 1].texture
                                                                  : nullptr,
        .nearest = texture != nullptr && texture->nearest,
        .clipped = GPU.clipped,
        .clip = {GPU.clip.x, GPU.clip.y, GPU.clip.width, GPU.clip.height},
    };

    if (count > 0)
    {
        GpuFlush();

        if (ECSGpu_Draw(surface, &drawn))
        {
            ECS_LogWarn(GPU.plugin, "A pipeline does not draw.");
        }
    }
}

#pragma endregion Pipelines

#pragma endregion Source Only

SHUResult ECSPlugin_Init(ECSPlugin plugin)
{
    GPU.plugin = plugin;

    // a plugin whose Init fails is not destroyed, so it cleans up here
    const ECSPluginDesc desc = {.Destroy = GpuFree};
    SHU_ReturnResult(ECSPlugin_Register(plugin, &desc), GpuFree(nullptr););
    SHU_ReturnResult(ECSService_GetFunction(plugin, (ECSFunction *)&GPU.Glyphs, "draw.glyphs", "buffer(handle<draw.font> font, string text, float pixels, out float width, out float height)"), GpuFree(nullptr););
    SHU_ReturnResult(ECSService_GetFunction(plugin, (ECSFunction *)&GPU.Glyph, "draw.glyph", "buffer(int number, out int width, out int height)"), GpuFree(nullptr););
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "texture", GpuTextureDestroy), GpuFree(nullptr););
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "buffer", GpuBufferDestroy), GpuFree(nullptr););
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "shader", GpuShaderDestroy), GpuFree(nullptr););
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "pipeline", GpuPipelineDestroy), GpuFree(nullptr););

    const struct
    {
        const char *name;
        ECSFunction function;
        const char *signature;
        const char *description;
    } functions[] = {
        {"available", (ECSFunction)GpuAvailable, "bool()",
         "Tell whether gpu can draw: OpenECS has a GPU device; without one, a plugin draws its panels into pixels\n"
         "@return Whether gpu draws"},
        {"clear", (ECSFunction)GpuClear, "void(handle<ecs.surface> surface, color color)",
         "Fill the whole surface with a colour, replacing what it holds\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param color The colour, alpha included, that every pixel takes"},
        {"fill", (ECSFunction)GpuFill, "void(handle<ecs.surface> surface, float x, float y, float width, float height, color color)",
         "Fill a rectangle\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param color The colour, blended by its alpha"},
        {"outline", (ECSFunction)GpuOutline, "void(handle<ecs.surface> surface, float x, float y, float width, float height, float thickness, color color)",
         "Draw the edge of a rectangle, in whole pixels, as draw's outline\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param thickness The edge's thickness inward, in layout units; at least a pixel\n"
         "@param color The colour, blended by its alpha"},
        {"circle", (ECSFunction)GpuCircle, "void(handle<ecs.surface> surface, float x, float y, float radius, float thickness, color color)",
         "Draw a circle with smooth edges: a ring of a thickness, or filled with a thickness of 0\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param x The centre's x, in layout units\n"
         "@param y The centre's y, in layout units\n"
         "@param radius The radius, in layout units\n"
         "@param thickness The ring's thickness inward from the edge, in layout units, and at least a pixel; 0 or less fills the circle\n"
         "@param color The colour, blended by its alpha"},
        {"rounded", (ECSFunction)GpuRoundedFill, "void(handle<ecs.surface> surface, float x, float y, float width, float height, float radius, color color)",
         "Fill a rectangle with corners rounded by a radius, with smooth edges\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param radius The corners' radius, in layout units; at most half the shorter side\n"
         "@param color The colour, blended by its alpha"},
        {"roundedOutline", (ECSFunction)GpuRoundedOutline, "void(handle<ecs.surface> surface, float x, float y, float width, float height, float radius, float thickness, color color)",
         "Draw the edge of a rectangle with corners rounded by a radius, with smooth edges\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param radius The corners' radius, in layout units; at most half the shorter side\n"
         "@param thickness The edge's thickness inward, in layout units; at least a pixel\n"
         "@param color The colour, blended by its alpha"},
        {"clip", (ECSFunction)GpuClipTo, "void(handle<ecs.surface> surface, float x, float y, float width, float height, fn<void()> body)",
         "Draw only inside a rectangle while a function runs: shapes, images, text, clear and pipelines alike\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param x The rectangle's left, in layout units, rounded to whole pixels\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param body Draws inside the rectangle, and inside a clip around this one; the clip ends when it returns, also when it fails, whose error is reported"},
        {"line", (ECSFunction)GpuLine, "void(handle<ecs.surface> surface, float x1, float y1, float x2, float y2, float thickness, color color)",
         "Draw a line\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param x1 The start's x, in layout units\n"
         "@param y1 The start's y, in layout units\n"
         "@param x2 The end's x, in layout units\n"
         "@param y2 The end's y, in layout units\n"
         "@param thickness The line's thickness, in layout units, half on each side; a line whose ends meet draws nothing\n"
         "@param color The colour, blended by its alpha"},
        {"triangles", (ECSFunction)GpuTriangles, "void(handle<ecs.surface> surface, buffer points, buffer indices, color color)",
         "Fill triangles: points are x and y floats, and indices name three points for each triangle, or are empty for the points in threes\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param points The points, x and y 32-bit floats each, in layout units\n"
         "@param indices The 32-bit indices of the points, from 0, three for each triangle; a triangle with an index past the points is left out\n"
         "@param color The colour of every triangle, blended by its alpha"},
        {"mesh", (ECSFunction)GpuMesh, "void(handle<ecs.surface> surface, buffer points, buffer colors, buffer indices)",
         "Fill triangles whose points each have a colour, blended across each triangle: points are x and y floats, colors are one ARGB 32-bit number for each point, and indices name three points for each triangle, or are empty for the points in threes; later triangles cover earlier ones\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param points The points, x and y 32-bit floats each, in layout units\n"
         "@param colors One colour for each point, ARGB without premultiplied alpha; fewer colours than points draw nothing\n"
         "@param indices The 32-bit indices of the points, from 0, three for each triangle; a triangle with an index past the points is left out"},
        {"texture", (ECSFunction)GpuNewTexture, "handle<gpu.texture>(int width, int height, buffer pixels, out string error)",
         "Make a texture on the GPU from pixels, ARGB with premultiplied alpha in native byte order, row after row; draw's images are not premultiplied, so their colours are multiplied by their alpha first\n"
         "@param width The texture's width in pixels, at least 1\n"
         "@param height The texture's height in pixels, at least 1\n"
         "@param pixels Exactly 4 bytes for each pixel, which are copied\n"
         "@param error Why there is no texture, such as without a GPU device; nothing if there is one\n"
         "@return The texture; nothing if it cannot be made"},
        {"updateTexture", (ECSFunction)GpuUpdateTexture, "bool(handle<gpu.texture> texture, buffer pixels, out string error)",
         "Replace a texture's pixels with as many new ones\n"
         "@param texture The texture\n"
         "@param pixels Exactly 4 bytes for each of the texture's pixels, laid out as texture takes them, which are copied\n"
         "@param error Why the pixels were not replaced; nothing if they were\n"
         "@return Whether the pixels were replaced"},
        {"textureSize", (ECSFunction)GpuTextureSize, "void(handle<gpu.texture> texture, out int width, out int height)",
         "Give a texture's size in pixels\n"
         "@param texture The texture\n"
         "@param width Set to the texture's width in pixels\n"
         "@param height Set to the texture's height in pixels"},
        {"setTextureFilter", (ECSFunction)GpuSetTextureFilter, "void(handle<gpu.texture> texture, string filter)",
         "Choose how a texture is sampled when it is drawn larger or smaller than its pixels, by images and pipelines alike: \"linear\" blends the nearest pixels, smooth, and \"nearest\" takes the nearest one, sharp, as pixel art wants; a texture is \"linear\" when made\n"
         "@param texture The texture\n"
         "@param filter \"linear\" or \"nearest\""},
        {"textureFilter", (ECSFunction)GpuTextureFilter, "string(handle<gpu.texture> texture)",
         "Give how a texture is sampled\n"
         "@param texture The texture\n"
         "@return \"linear\" or \"nearest\""},
        {"freeTexture", (ECSFunction)GpuFreeTexture, "void(handle<gpu.texture> texture)",
         "Free a texture now, instead of when no one uses its handle\n"
         "@param texture The texture, which is not used again after this"},
        {"buffer", (ECSFunction)GpuNewBuffer, "handle<gpu.buffer>(string usage, buffer bytes, out string error)",
         "Make a buffer on the GPU of \"vertex\" data, vertices one after another as a pipeline's attributes lay them out, or of \"index\" data, 32-bit indices\n"
         "@param usage What it holds: \"vertex\" or \"index\"\n"
         "@param bytes The buffer's bytes, at least one, which are copied; 4 bytes for each index\n"
         "@param error Why there is no buffer, such as without a GPU device; nothing if there is one\n"
         "@return The buffer; nothing if it cannot be made"},
        {"updateBuffer", (ECSFunction)GpuUpdateBuffer, "bool(handle<gpu.buffer> buffer, buffer bytes, out string error)",
         "Replace a buffer's bytes; bytes of another size make the buffer again\n"
         "@param buffer The buffer\n"
         "@param bytes The new bytes, at least one, which are copied; 4 bytes for each index\n"
         "@param error Why the bytes were not replaced; nothing if they were\n"
         "@return Whether the bytes were replaced"},
        {"bufferSize", (ECSFunction)GpuBufferSize, "int(handle<gpu.buffer> buffer)",
         "Give a buffer's size in bytes\n"
         "@param buffer The buffer\n"
         "@return The number of bytes it holds"},
        {"freeBuffer", (ECSFunction)GpuFreeBuffer, "void(handle<gpu.buffer> buffer)",
         "Free a buffer now, instead of when no one uses its handle\n"
         "@param buffer The buffer, which is not used again after this"},
        {"shader", (ECSFunction)GpuNewShader, "handle<gpu.shader>(value<gpu.ShaderDesc> desc, out string error)",
         "Make a vertex or fragment shader from GLSL, or from compiled code: SPIR-V, DXIL or MSL; gpu turns GLSL and SPIR-V into the code the GPU's driver takes\n"
         "@param desc The shader's stage, its code, its entry, and its numbers of uniforms and samplers, as gpu.ShaderDesc's fields say\n"
         "@param error Why there is no shader, such as code that does not compile; nothing if there is one\n"
         "@return The shader; nothing if it cannot be made"},
        {"compile", (ECSFunction)GpuCompile, "buffer(string source, string stage, out string error)",
         "Compile GLSL to SPIR-V for a vertex or fragment stage; an empty buffer and why if it cannot\n"
         "@param source The GLSL source, version 450 for Vulkan\n"
         "@param stage The shader's stage: \"vertex\" or \"fragment\"\n"
         "@param error Why it does not compile; nothing if it does\n"
         "@return The SPIR-V, kept until the next compile; an empty buffer if it does not compile"},
        {"pipeline", (ECSFunction)GpuNewPipeline, "handle<gpu.pipeline>(value<gpu.PipelineDesc> desc, out string error)",
         "Make a pipeline: a vertex and a fragment shader, the attributes of a vertex, and how its primitives are drawn\n"
         "@param desc The shaders, the attributes, from 1 to 16, the primitive, depth, cull and blend, as gpu.PipelineDesc's fields say\n"
         "@param error Why there is no pipeline, such as without a GPU device; nothing if there is one\n"
         "@return The pipeline; nothing if it cannot be made"},
        {"draw", (ECSFunction)GpuDraw, "void(handle<ecs.surface> surface, handle<gpu.pipeline> pipeline, value<gpu.Draw> draw)",
         "Draw vertices with a pipeline into a frame, after what it drew before, with a depth texture that the frame's draws share\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param pipeline The pipeline that draws them\n"
         "@param draw The vertex and index buffers, the count, the uniforms and the texture or atlas, as gpu.Draw's fields say; a count above what the buffers hold draws all"},
        {"image", (ECSFunction)GpuImage, "void(handle<ecs.surface> surface, handle<gpu.texture> texture, float x, float y, float width, float height)",
         "Draw a texture stretched to a rectangle\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param texture The texture, blended by its premultiplied alpha\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units"},
        {"imageTransformed", (ECSFunction)GpuImageTransformed, "void(handle<ecs.surface> surface, handle<gpu.texture> texture, float x, float y, float width, float height, float angle, color color)",
         "Draw a texture stretched to a rectangle, turned clockwise by an angle in degrees around its centre, with each pixel's colour multiplied by a colour\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param texture The texture, blended by its premultiplied alpha\n"
         "@param x The rectangle's left before it is turned, in layout units\n"
         "@param y The rectangle's top before it is turned, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param angle The turn in degrees, clockwise; 0 leaves it upright\n"
         "@param color The colour each pixel's colour is multiplied by; its alpha fades the whole texture, and white leaves it as it is"},
        {"text", (ECSFunction)GpuText, "float(handle<ecs.surface> surface, handle<draw.font> font, string text, float x, float y, float size, color color)",
         "Draw text in one of draw's fonts, in its style, such as draw.styledFont gives, with its first line's top left at a position, and give its width; a new line in it starts a line below\n"
         "@param surface The GPU panel's surface, as its draw gives it\n"
         "@param font The font, such as draw.font gives\n"
         "@param text The text, in UTF-8\n"
         "@param x The lines' left, in layout units\n"
         "@param y The first line's top, in layout units\n"
         "@param size The font's size, in layout units\n"
         "@param color The text's colour, blended by its alpha\n"
         "@return The text's width in layout units, which is its widest line's; 0 for empty text, or when it cannot draw"},
        {"glyphs", (ECSFunction)GpuGlyphs, "void(handle<draw.font> font, string text, float size, out value<gpu.Glyphs?> glyphs, out string error)",
         "Give the glyphs of a text in one of draw's fonts at a size in pixels, for a pipeline of a plugin's own: for each texture of the glyphs, its number, which a draw's atlas samples, and the glyphs' rectangles as vertices and indices\n"
         "@param font The font, such as draw.font gives\n"
         "@param text The text, in UTF-8\n"
         "@param size The font's size in pixels, rounded to a whole pixel\n"
         "@param glyphs Set to the text's width, its height and its parts, as gpu.Glyphs's fields say; nothing for empty text, or if they cannot be made\n"
         "@param error Why there are no glyphs, such as without a GPU device; nothing if there are"},
    };

    for (usz i = 0; i < COUNT(functions); i++)
    {
        SHU_ReturnResult(ECSService_RegisterFunction(plugin, functions[i].name, functions[i].function, functions[i].signature, functions[i].description), GpuFree(nullptr););
    }

    // Lua calls these on a handle, such as buffer:update(...); C calls the functions themselves (OpenECS DESIGN 10.6)
    const struct
    {
        const char *type;
        const char *method;
        const char *function;
    } methods[] = {
        {"buffer", "update", "updateBuffer"},
        {"buffer", "size", "bufferSize"},
        {"buffer", "free", "freeBuffer"},
        {"texture", "update", "updateTexture"},
        {"texture", "size", "textureSize"},
        {"texture", "setFilter", "setTextureFilter"},
        {"texture", "filter", "textureFilter"},
        {"texture", "free", "freeTexture"},
    };

    for (usz i = 0; i < COUNT(methods); i++)
    {
        SHU_ReturnResult(ECSHandle_AddMethod(plugin, methods[i].type, methods[i].method, methods[i].function), GpuFree(nullptr););
    }

    return SHUResult_Ok;
}
