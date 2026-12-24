// The gpu standard plugin: draws into the GPU surface of another plugin's panel, on the GPU (DESIGN 15).
// A panel's Draw passes its surface to gpu's functions, as to draw's, and gpu sends what they drew to the GPU when the Draw returns. It draws shapes,
// lines, textures and text as draw does, with an offscreen SDL renderer of its own on OpenECS's GPU device, and vertex buffers with a plugin's own
// shaders, through pipelines, with SDL's GPU API. It compiles shaders from GLSL with glslang, to SPIR-V, which Vulkan takes, and turns SPIR-V into
// DXBC for Direct3D 12, through HLSL from SPIRV-Cross and Windows' own HLSL compiler.
// It holds no scene: the plugin that draws keeps its buffers and says what to draw each frame.

#include "OpenECS.h"

#include "SDL3/SDL.h"
#include "SDL3_ttf/SDL_ttf.h"

#include "glslang/Include/glslang_c_interface.h"
#include "glslang/Public/resource_limits_c.h"
#include "spirv_cross_c.h"

#ifdef _WIN32
#include <d3dcompiler.h>
#endif

#define STB_DS_IMPLEMENTATION
#include "stbSDL3.h"

#pragma region Source Only

/// @brief How many depth textures are kept, one for each size of the surfaces drawn into lately.
#define GPU_DEPTH_TEXTURES 4

/// @brief The most vertex attributes a pipeline takes.
#define GPU_ATTRIBUTES 16

/// @brief The width and height of each texture that the text engine keeps glyphs in.
#define GPU_ATLAS_SIZE 1024

/// @brief How many texts gpu.text keeps laid out; past it, those not drawn in the last half of that many draws go.
#define GPU_KEPT_TEXTS 1024

/// @brief Drawing into one GPU surface during its Draw, until the core says the Draw returned. Shapes go through the renderer; pipelines draw in a
/// render pass of their own.
typedef struct GpuFrame
{
    ECSSurface *surface;            // the surface it draws into
    SDL_Texture *target;            // the surface's texture, which the renderer draws into without owning it
    SDL_GPUCommandBuffer *commands; // the command buffer of the open render pass, or nullptr
    SDL_GPURenderPass *pass;        // the render pass that pipelines draw in, or nullptr
    bool depthCleared;              // the frame's first render pass cleared the depth texture
    bool clipped;                   // a clip is on: shapes and pipelines draw only inside clip
    SDL_Rect clip;                  // in pixels, empty when the clips do not overlap
} GpuFrame;

/// @brief A buffer on the GPU of vertices or of indices, 32-bit numbers.
typedef struct GpuBuffer
{
    SDL_GPUBuffer *buffer;
    u32 size; // in bytes
    bool index;
} GpuBuffer;

/// @brief A font file opened at a size in pixels, for the text engine.
typedef struct GpuFont
{
    char *file;
    i32 pixels;
    TTF_FontStyleFlags style;
    TTF_Font *font; // or nullptr if it cannot be opened, which is tried and said once
} GpuFont;

/// @brief A text that gpu.text laid out, kept for its next draws: by its font and its words, as "font pointer, then the words" in the key.
typedef struct GpuKeptText
{
    char *key;
    TTF_Text *text;
    u64 drawn; // the count of gpu.text's draws when it was drawn last
} GpuKeptText;

/// @brief A texture of the text engine's glyphs, and the renderer's view of it.
typedef struct GpuAtlas
{
    SDL_GPUTexture *glyphs;
    SDL_Texture *texture;
} GpuAtlas;

/// @brief A graphics pipeline: shaders, how vertices are laid out, and how triangles are drawn.
typedef struct GpuPipeline
{
    SDL_GPUGraphicsPipeline *pipeline;
    u32 pitch; // bytes from one vertex to the next
} GpuPipeline;

static struct
{
    ECSPlugin plugin;
    SDL_GPUDevice *device;         // OpenECS's GPU device, or nullptr without a GPU renderer
    SDL_Renderer *renderer;        // an offscreen GPU renderer on the device, or nullptr without a GPU renderer
    GpuFrame **frames;             // stb_ds array of the surfaces being drawn into now, such as a panel's while one of its popups draws
    bool rendered;                 // the renderer has commands that are not sent yet, such as shapes or a texture's pixels
    SDL_GPUFence *uploaded;        // signalled once the last upload between frames is done, or nullptr
    SDL_GPUTransferBuffer *pixels; // the one transfer buffer that textures' updates go through, or nullptr before the first
    Uint32 pixelsSize;             // its size in bytes
    SDL_GPUSampler *linear;        // samples a texture of the filter "linear", which pipelines draw
    SDL_GPUSampler *nearest;       // samples a texture of the filter "nearest"
    struct
    {
        i32 width;
        i32 height;
        SDL_GPUTexture *texture;
    } depthTextures[GPU_DEPTH_TEXTURES]; // by size
    usz nextDepthTexture;                // the one a new size replaces
    bool started;                        // GpuStart ran, whether gpu can draw or not
    bool ttfStarted;
    TTF_TextEngine *textEngine;                  // keeps the glyphs of text in textures on the device, or nullptr without a GPU renderer
    const char *(*FontFile)(void *font);         // draw.fontFile, which gives the file of a draw.font
    const char *(*FontStyle)(void *font);        // draw.fontStyle, which gives its style in words
    const char *(*ExpandTabs)(const char *text); // draw.expandTabs, which gives a text as draw draws and measures it
    GpuFont *fonts;                              // stb_ds array of every font file and size that text was drawn in
    GpuAtlas *atlases;                           // stb_ds array of the text engine's textures, as the renderer sees them
    GpuKeptText *keptTexts;                      // stb_ds string map of the texts that gpu.text laid out, by font and words
    u64 textDraws;                               // the count of gpu.text's draws
    char *textKey;                               // stb_ds array: the key of the text being looked for, kept between draws
    SDL_FPoint *textPoints;                      // stb_ds array: the vertices of the text being drawn, kept between draws
    bool glslangStarted;
    SDL_SharedObject *d3dcompiler; // Windows' HLSL compiler, d3dcompiler_47.dll, loaded the first time a shader needs DXBC
    void *compiled;                // the SPIR-V that gpu.compile gave last, kept until its next call
} GPU = {0};

/// @brief Frees the renderer; the plugin's Destroy, after the handles of its frames and textures are gone.
static void GpuFree(void *data)
{
    (void)data;

    // the renderer's views of the glyph textures go before the text engine, which owns the textures
    for (usz i = 0; i < arrlenu(GPU.atlases); i++)
    {
        SDL_DestroyTexture(GPU.atlases[i].texture);
    }

    // the kept texts go before their fonts and the text engine
    for (i64 i = 0; i < shlen(GPU.keptTexts); i++)
    {
        TTF_DestroyText(GPU.keptTexts[i].text);
    }

    shfree(GPU.keptTexts);
    arrfree(GPU.textKey);
    arrfree(GPU.textPoints);

    for (usz i = 0; i < arrlenu(GPU.fonts); i++)
    {
        TTF_CloseFont(GPU.fonts[i].font);
        SDL_free(GPU.fonts[i].file);
    }

    if (GPU.textEngine != nullptr)
    {
        TTF_DestroyGPUTextEngine(GPU.textEngine);
    }

    if (GPU.ttfStarted)
    {
        TTF_Quit();
    }

    if (GPU.glslangStarted)
    {
        glslang_finalize_process();
    }

    if (GPU.d3dcompiler != nullptr)
    {
        SDL_UnloadObject(GPU.d3dcompiler);
    }

    for (usz i = 0; i < GPU_DEPTH_TEXTURES; i++)
    {
        if (GPU.depthTextures[i].texture != nullptr)
        {
            SDL_ReleaseGPUTexture(GPU.device, GPU.depthTextures[i].texture);
        }
    }

    if (GPU.linear != nullptr)
    {
        SDL_ReleaseGPUSampler(GPU.device, GPU.linear);
    }

    if (GPU.nearest != nullptr)
    {
        SDL_ReleaseGPUSampler(GPU.device, GPU.nearest);
    }

    if (GPU.uploaded != nullptr)
    {
        SDL_ReleaseGPUFence(GPU.device, GPU.uploaded);
    }

    if (GPU.pixels != nullptr)
    {
        SDL_ReleaseGPUTransferBuffer(GPU.device, GPU.pixels);
    }

    if (GPU.renderer != nullptr)
    {
        SDL_DestroyRenderer(GPU.renderer);
    }

    SDL_free(GPU.compiled);
    arrfree(GPU.atlases);
    arrfree(GPU.fonts);
    arrfree(GPU.frames);
    SDL_zero(GPU);
}

/// @brief A colour as SDL's float colour, not premultiplied.
static SDL_FColor GpuToFColor(ECSColor color)
{
    return (SDL_FColor){(f32)((color >> 16U) & 0xFFU) / 255.0f, (f32)((color >> 8U) & 0xFFU) / 255.0f, (f32)(color & 0xFFU) / 255.0f, (f32)((color >> 24U) & 0xFFU) / 255.0f};
}

/// @brief Makes the renderer's view of a texture on the GPU, in ARGB, B8G8R8A8_UNORM on the GPU, which it uses without owning it.
/// @return The view, or nullptr if it cannot be made.
static SDL_Texture *GpuWrapTexture(SDL_GPUTexture *texture, SDL_TextureAccess access, i32 width, i32 height)
{
    SDL_PropertiesID properties = SDL_CreateProperties();

    if (properties == 0)
    {
        return nullptr;
    }

    SDL_SetNumberProperty(properties, SDL_PROP_TEXTURE_CREATE_FORMAT_NUMBER, SDL_PIXELFORMAT_ARGB8888);
    SDL_SetNumberProperty(properties, SDL_PROP_TEXTURE_CREATE_ACCESS_NUMBER, access);
    SDL_SetNumberProperty(properties, SDL_PROP_TEXTURE_CREATE_WIDTH_NUMBER, width);
    SDL_SetNumberProperty(properties, SDL_PROP_TEXTURE_CREATE_HEIGHT_NUMBER, height);
    SDL_SetPointerProperty(properties, SDL_PROP_TEXTURE_CREATE_GPU_TEXTURE_POINTER, texture);
    SDL_Texture *view = SDL_CreateTextureWithProperties(GPU.renderer, properties);
    SDL_DestroyProperties(properties);
    return view;
}

/// @brief Ends a frame's render pass and sends its commands, so shapes drawn after it come after it.
static void GpuEndPass(GpuFrame *frame)
{
    if (frame->pass != nullptr)
    {
        SDL_EndGPURenderPass(frame->pass);
        SDL_SubmitGPUCommandBuffer(frame->commands);
    }

    frame->pass = nullptr;
    frame->commands = nullptr;
}

/// @brief Sends what the renderer drew, and the pixels it uploaded, to the GPU, before later commands.
static void GpuSendRendered(void)
{
    if (GPU.rendered)
    {
        // presenting the offscreen renderer submits its commands
        SDL_SetRenderTarget(GPU.renderer, nullptr);
        SDL_RenderPresent(GPU.renderer);
    }

    GPU.rendered = false;
}

/// @brief Lets the device free the uploads that are done. SDL's Vulkan device frees the transfer buffers of finished work only when work that
/// presents to a window is sent, or when a fence is waited for; uploads while no window presents, such as a video's frames while the window is
/// not drawn, would keep every buffer. So each upload is marked with a fence, and the next one waits for the mark before it, which is done by then.
static void GpuFreeUploads(void)
{
    if (GPU.uploaded != nullptr)
    {
        (void)SDL_WaitForGPUFences(GPU.device, true, &GPU.uploaded, 1);
        SDL_ReleaseGPUFence(GPU.device, GPU.uploaded);
        GPU.uploaded = nullptr;
    }

    SDL_GPUCommandBuffer *mark = SDL_AcquireGPUCommandBuffer(GPU.device);
    GPU.uploaded = mark == nullptr ? nullptr : SDL_SubmitGPUCommandBufferAndAcquireFence(mark);
}

/// @brief Draws shapes into a frame's texture from now on, after what its pipelines drew, with a colour, and blends by its alpha.
static void GpuTarget(GpuFrame *frame, ECSColor color)
{
    GpuEndPass(frame);
    GPU.rendered = true;
    SDL_SetRenderTarget(GPU.renderer, frame->target);
    SDL_SetRenderClipRect(GPU.renderer, frame->clipped ? &frame->clip : nullptr);
    SDL_SetRenderDrawColor(GPU.renderer, (u8)((color >> 16U) & 0xFFU), (u8)((color >> 8U) & 0xFFU), (u8)(color & 0xFFU), (u8)((color >> 24U) & 0xFFU));
}

/// @brief The Destroy function of the handle type gpu.texture.
static void GpuTextureDestroy(void *object)
{
    SDL_DestroyTexture(object);
}

/// @brief Ends drawing into a surface once its Draw returns: what it drew reaches the GPU before the core's renderer shows the texture.
static void GpuFinish(ECSSurface *surface, void *data)
{
    (void)surface;
    GpuFrame *frame = data;
    GpuEndPass(frame);
    GpuSendRendered();

    for (usz i = 0; i < arrlenu(GPU.frames); i++)
    {
        if (GPU.frames[i] == frame)
        {
            arrdel(GPU.frames, i);
            break;
        }
    }

    SDL_DestroyTexture(frame->target);
    SDL_free(frame);
}

/// @brief Starts gpu on OpenECS's GPU device, once, when something first needs it: its renderer, the samplers of pipelines and the text engine. So the
/// plugin loads without a GPU device, with its users, and a headless run that draws nothing waits for none.
/// @return true if gpu can draw; else its functions say why they cannot.
static bool GpuStart(void)
{
    if (GPU.started)
    {
        return GPU.renderer != nullptr;
    }

    GPU.started = true;
    SDL_GPUDevice *device = ECSGpu_GetDevice();
    GPU.renderer = device == nullptr ? nullptr : SDL_CreateGPURenderer(device, nullptr);

    if (GPU.renderer == nullptr)
    {
        if (device != nullptr)
        {
            ECS_LogWarn(GPU.plugin, "Cannot make a renderer on the GPU device: %s", SDL_GetError());
        }

        return false;
    }

    // pipelines draw on the same device; a texture is sampled by its filter, linearly or by the nearest pixel, and its edges are clamped
    SDL_SetRenderDrawBlendMode(GPU.renderer, SDL_BLENDMODE_BLEND);
    GPU.device = device;
    SDL_GPUSamplerCreateInfo sampler = {
        .min_filter = SDL_GPU_FILTER_LINEAR,
        .mag_filter = SDL_GPU_FILTER_LINEAR,
        .mipmap_mode = SDL_GPU_SAMPLERMIPMAPMODE_LINEAR,
        .address_mode_u = SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
        .address_mode_v = SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
        .address_mode_w = SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
    };
    GPU.linear = SDL_CreateGPUSampler(device, &sampler);
    sampler.min_filter = SDL_GPU_FILTER_NEAREST;
    sampler.mag_filter = SDL_GPU_FILTER_NEAREST;
    sampler.mipmap_mode = SDL_GPU_SAMPLERMIPMAPMODE_NEAREST;
    GPU.nearest = SDL_CreateGPUSampler(device, &sampler);

    // text keeps its glyphs in textures on the same device
    GPU.ttfStarted = TTF_Init();
    SDL_PropertiesID properties = GPU.ttfStarted ? SDL_CreateProperties() : 0;
    SDL_SetPointerProperty(properties, TTF_PROP_GPU_TEXT_ENGINE_DEVICE_POINTER, device);
    SDL_SetNumberProperty(properties, TTF_PROP_GPU_TEXT_ENGINE_ATLAS_TEXTURE_SIZE_NUMBER, GPU_ATLAS_SIZE);
    GPU.textEngine = properties == 0 ? nullptr : TTF_CreateGPUTextEngineWithProperties(properties);
    SDL_DestroyProperties(properties);

    if (GPU.textEngine == nullptr)
    {
        ECS_LogWarn(GPU.plugin, "Cannot draw text on the GPU device: %s", SDL_GetError());
    }

    return true;
}

/// @brief Gives the frame of a GPU surface, which the first call of a Draw that draws into it starts; the core ends it when the Draw returns.
/// @return The frame, or nullptr if the surface is not a GPU surface or OpenECS has no GPU renderer, which is logged.
static GpuFrame *GpuFrameOf(ECSSurface *surface)
{
    for (usz i = 0; i < arrlenu(GPU.frames); i++)
    {
        if (GPU.frames[i]->surface == surface)
        {
            return GPU.frames[i];
        }
    }

    if (!ECS_Check(GPU.plugin, surface->type == ECSSurfaceType_Gpu && surface->texture != nullptr, "gpu draws only into GPU surfaces."))
    {
        return nullptr;
    }

    if (!GpuStart())
    {
        ECS_LogWarn(GPU.plugin, "gpu cannot draw: OpenECS has no GPU renderer.");
        return nullptr;
    }

    // the renderer views the panel's texture as a target of its own
    SDL_Texture *target = GpuWrapTexture(surface->texture, SDL_TEXTUREACCESS_TARGET, surface->width, surface->height);
    GpuFrame *frame = target == nullptr ? nullptr : SDL_calloc(1, sizeof(GpuFrame));

    if (frame == nullptr || ECSSurface_OnDrawn(surface, GpuFinish, frame))
    {
        ECS_LogError(GPU.plugin, "Cannot draw into a GPU surface: %s", SDL_GetError());
        SDL_free(frame);
        SDL_DestroyTexture(target);
        return nullptr;
    }

    *frame = (GpuFrame){.surface = surface, .target = target};
    arrput(GPU.frames, frame);
    return frame;
}

// without a GPU device, or a renderer on it, gpu draws nothing, and a plugin chooses pixels instead
static bool GpuAvailable(void)
{
    return GpuStart();
}

static void GpuClear(ECSSurface *surface, ECSColor color)
{
    GpuFrame *frame = GpuFrameOf(surface);

    if (frame == nullptr)
    {
        return;
    }

    // clearing replaces the pixels, whatever the blend mode; inside a clip, only the clip's
    GpuTarget(frame, color);

    if (frame->clipped)
    {
        const SDL_FRect rect = {(f32)frame->clip.x, (f32)frame->clip.y, (f32)frame->clip.w, (f32)frame->clip.h};
        SDL_SetRenderDrawBlendMode(GPU.renderer, SDL_BLENDMODE_NONE);
        SDL_RenderFillRect(GPU.renderer, &rect);
        SDL_SetRenderDrawBlendMode(GPU.renderer, SDL_BLENDMODE_BLEND);
    }
    else
    {
        SDL_RenderClear(GPU.renderer);
    }
}

static void GpuFill(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, ECSColor color)
{
    GpuFrame *frame = GpuFrameOf(surface);

    if (frame == nullptr)
    {
        return;
    }

    f32 scale = surface->scale;
    GpuTarget(frame, color);
    const SDL_FRect rect = {x * scale, y * scale, width * scale, height * scale};
    SDL_RenderFillRect(GPU.renderer, &rect);
}

static void GpuLine(ECSSurface *surface, f32 startX, f32 startY, f32 endX, f32 endY, f32 thickness, ECSColor color)
{
    GpuFrame *frame = GpuFrameOf(surface);
    f32 scale = surface->scale;
    f32 directionX = (endX - startX) * scale;
    f32 directionY = (endY - startY) * scale;
    f32 length = SDL_sqrtf(directionX * directionX + directionY * directionY);

    if (frame == nullptr || length <= 0.0f)
    {
        return;
    }

    // a line is a rectangle around it, of its thickness, in two triangles; the normal is half the thickness across it
    f32 normalX = -directionY / length * thickness * scale / 2.0f;
    f32 normalY = directionX / length * thickness * scale / 2.0f;
    const f32 points[] = {startX * scale + normalX, startY * scale + normalY, endX * scale + normalX, endY * scale + normalY,
                          endX * scale - normalX, endY * scale - normalY, startX * scale - normalX, startY * scale - normalY};
    const int indices[] = {0, 1, 2, 0, 2, 3};
    const SDL_FColor fillColor = GpuToFColor(color);
    GpuTarget(frame, color);
    SDL_RenderGeometryRaw(GPU.renderer, nullptr, points, 2 * sizeof(f32), &fillColor, 0, nullptr, 0, 4, indices, 6, sizeof(int));
}

/// @brief Turns points in layout units into pixels, as the renderer takes them: x and y floats each.
/// @return The points, to free with SDL_free, or nullptr if out of memory.
static f32 *GpuScalePoints(SHUSlice points, usz count, f32 scale)
{
    f32 *scaled = SDL_malloc(count * 2 * sizeof(f32));

    for (usz i = 0; scaled != nullptr && i < count * 2; i++)
    {
        scaled[i] = ((const f32 *)points.data)[i] * scale;
    }

    return scaled;
}

/// @brief Gives the indices of the triangles whose three points are among a number of points, as the renderer takes them; the others are left out.
/// @return The indices, to free with SDL_free, and their number in retCount; nullptr without indices, or if out of memory.
static int *GpuKeepTriangles(SHUSlice indices, usz pointCount, int *retCount)
{
    usz indexCount = indices.size / sizeof(u32);
    int *kept = indexCount < 3 ? nullptr : SDL_malloc((indexCount - indexCount % 3) * sizeof(int));
    *retCount = 0;

    for (usz i = 0; kept != nullptr && i + 2 < indexCount; i += 3)
    {
        const u32 *triangle = (const u32 *)indices.data + i;

        if (triangle[0] < pointCount && triangle[1] < pointCount && triangle[2] < pointCount)
        {
            kept[(*retCount)++] = (int)triangle[0];
            kept[(*retCount)++] = (int)triangle[1];
            kept[(*retCount)++] = (int)triangle[2];
        }
    }

    return kept;
}

/// @brief Fills triangles with the renderer, each point with its colour, or all with one when colors holds one; points are in layout units.
static void GpuRenderTriangles(GpuFrame *frame, SHUSlice points, SHUSlice indices, const SDL_FColor *colors, int colorPitch)
{
    usz count = points.size / (2 * sizeof(f32));
    usz indexCount = indices.size / sizeof(u32);

    if (count == 0 || count > (usz)SDL_MAX_SINT32 || indexCount > (usz)SDL_MAX_SINT32)
    {
        return;
    }

    f32 *scaled = GpuScalePoints(points, count, frame->surface->scale);
    int keptCount = 0;
    int *kept = indexCount > 0 ? GpuKeepTriangles(indices, count, &keptCount) : nullptr;

    // without indices, the points go in threes
    if (scaled != nullptr && (indexCount == 0 || kept != nullptr))
    {
        int drawn = (int)(count - (indexCount == 0 ? count % 3 : 0));
        SDL_RenderGeometryRaw(GPU.renderer, nullptr, scaled, 2 * sizeof(f32), colors, colorPitch, nullptr, 0, drawn, kept, keptCount, sizeof(int));
    }

    SDL_free(scaled);
    SDL_free(kept);
}

static void GpuTriangles(ECSSurface *surface, SHUSlice points, SHUSlice indices, ECSColor color)
{
    GpuFrame *frame = GpuFrameOf(surface);

    if (frame == nullptr)
    {
        return;
    }

    const SDL_FColor fillColor = GpuToFColor(color);
    GpuTarget(frame, color);
    GpuRenderTriangles(frame, points, indices, &fillColor, 0);
}

static void GpuMesh(ECSSurface *surface, SHUSlice points, SHUSlice colors, SHUSlice indices)
{
    GpuFrame *frame = GpuFrameOf(surface);
    usz count = points.size / (2 * sizeof(f32));

    if (frame == nullptr)
    {
        return;
    }

    if (!ECS_Check(GPU.plugin, count > 0 && colors.size / sizeof(u32) >= count, "A mesh needs points, and a colour for each of them."))
    {
        return;
    }

    // each colour is ARGB, not premultiplied, as a colour text is, and blends across its triangles
    SDL_FColor *pointColors = SDL_malloc(count * sizeof(SDL_FColor));

    if (pointColors == nullptr)
    {
        return;
    }

    for (usz i = 0; i < count; i++)
    {
        pointColors[i] = GpuToFColor(((const u32 *)colors.data)[i]);
    }

    GpuTarget(frame, 0xFFFFFFFF);
    GpuRenderTriangles(frame, points, indices, pointColors, sizeof(SDL_FColor));
    SDL_free(pointColors);
}

static void GpuOutline(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, f32 thickness, ECSColor color)
{
    GpuFrame *frame = GpuFrameOf(surface);

    if (frame == nullptr)
    {
        return;
    }

    // whole pixels, as draw's outline, so the two draw the same edge
    f32 scale = surface->scale;
    f32 left = SDL_roundf(x * scale);
    f32 top = SDL_roundf(y * scale);
    f32 w = SDL_roundf(width * scale);
    f32 h = SDL_roundf(height * scale);
    f32 edge = SDL_max(1.0f, SDL_roundf(thickness * scale));
    edge = SDL_min(edge, SDL_floorf(SDL_min(w, h) / 2.0f) + 1.0f);

    if (w <= 0.0f || h <= 0.0f)
    {
        return;
    }

    const SDL_FRect rects[] = {{left, top, w, edge}, {left, top + h - edge, w, edge}, {left, top + edge, edge, h - 2.0f * edge}, {left + w - edge, top + edge, edge, h - 2.0f * edge}};
    GpuTarget(frame, color);

    for (usz i = 0; i < SDL_arraysize(rects); i++)
    {
        if (rects[i].w > 0.0f && rects[i].h > 0.0f)
        {
            SDL_RenderFillRect(GPU.renderer, &rects[i]);
        }
    }
}

/// @brief The most points a corner of a rounded shape has.
#define GPU_CORNER_POINTS 33

/// @brief A rectangle with rounded corners in pixels, whose edges are drawn as rings of points around it.
typedef struct GpuRounded
{
    f32 centerX;
    f32 centerY;
    f32 halfWidth;
    f32 halfHeight;
    f32 radius;   // of the corners, at most half the shorter side
    i32 segments; // of each corner, the same for every ring, so rings pair point by point
} GpuRounded;

/// @brief Puts the points of the shape's edge moved outward by a distance, inward when negative, at points, 4 * (segments + 1) of them; the
/// corners grow or shrink with it, and a corner that would shrink past nothing stays sharp.
static void GpuRoundedRing(const GpuRounded *shape, f32 distance, f32 *points)
{
    f32 halfWidth = SDL_max(shape->halfWidth + distance, 0.0f);
    f32 halfHeight = SDL_max(shape->halfHeight + distance, 0.0f);
    f32 radius = SDL_clamp(shape->radius + distance, 0.0f, SDL_min(halfWidth, halfHeight));
    // the corners' centres, going round from the bottom right, as the angles go with y down
    const f32 signs[4][2] = {{1.0f, 1.0f}, {-1.0f, 1.0f}, {-1.0f, -1.0f}, {1.0f, -1.0f}};
    usz written = 0;

    for (i32 corner = 0; corner < 4; corner++)
    {
        f32 cornerX = shape->centerX + signs[corner][0] * (halfWidth - radius);
        f32 cornerY = shape->centerY + signs[corner][1] * (halfHeight - radius);

        for (i32 i = 0; i <= shape->segments; i++)
        {
            f32 angle = ((f32)corner + (f32)i / (f32)shape->segments) * SDL_PI_F / 2.0f;
            points[written++] = cornerX + SDL_cosf(angle) * radius;
            points[written++] = cornerY + SDL_sinf(angle) * radius;
        }
    }
}

/// @brief Puts at indices the triangles that join a ring to the one before it, two for each pair of points, and gives how many indices it put.
static i32 GpuRoundedJoin(int *indices, i32 ring, i32 ringPoints)
{
    for (i32 i = 0; i < ringPoints; i++)
    {
        int outerHere = (ring - 1) * ringPoints + i;
        int outerNext = (ring - 1) * ringPoints + (i + 1) % ringPoints;
        int innerHere = ring * ringPoints + i;
        int innerNext = ring * ringPoints + (i + 1) % ringPoints;
        const int quad[] = {outerHere, outerNext, innerNext, outerHere, innerNext, innerHere};
        SDL_memcpy(indices + (usz)i * 6, quad, sizeof(quad));
    }

    return 6 * ringPoints;
}

/// @brief Puts at indices the triangles that fan from the middle point to a ring's points, and gives how many indices it put.
static i32 GpuRoundedFan(int *indices, i32 ring, i32 ringPoints, int middle)
{
    for (i32 i = 0; i < ringPoints; i++)
    {
        const int fan[] = {middle, ring * ringPoints + i, ring * ringPoints + (i + 1) % ringPoints};
        SDL_memcpy(indices + (usz)i * 3, fan, sizeof(fan));
    }

    return 3 * ringPoints;
}

/// @brief Draws a rounded rectangle in pixels, or a ring of one inward from its edge, with edges half a pixel soft on each side, as draw's
/// are: rings of points at each soft edge, the inner points of the colour and the outer clear, joined by triangles.
static void GpuRoundedPixels(GpuFrame *frame, f32 x, f32 y, f32 width, f32 height, f32 radius, f32 thickness, ECSColor color)
{
    if (width <= 0.0f || height <= 0.0f)
    {
        return;
    }

    GpuRounded shape = {x + width / 2.0f, y + height / 2.0f, width / 2.0f, height / 2.0f, SDL_clamp(radius, 0.0f, SDL_min(width, height) / 2.0f), 1};
    // a point about every two pixels of the corner's curve, for the widest ring
    shape.segments = SDL_clamp((i32)SDL_ceilf((shape.radius + 0.5f) * SDL_PI_F / 4.0f), 1, GPU_CORNER_POINTS - 1);
    // a ring that reaches the middle is the whole shape
    bool filled = thickness <= 0.0f || thickness >= SDL_min(shape.halfWidth, shape.halfHeight);

    // the rings' distances out from the edge, and whether their points are clear; the solid rings of a band, half a pixel inside each of its
    // edges, meet in its middle when it is thin; a fill has a point in the middle too
    const f32 ringsBy[4] = {0.5f, filled ? -0.5f : SDL_max(-0.5f, -thickness / 2.0f), filled ? 0.0f : SDL_min(0.5f - thickness, -thickness / 2.0f), -thickness - 0.5f};
    const bool clear[4] = {true, false, false, true};
    i32 ringCount = filled ? 2 : 4;
    i32 ringPoints = 4 * (shape.segments + 1);
    i32 count = ringCount * ringPoints + (filled ? 1 : 0);
    usz indexCount = (usz)ringPoints * ((usz)ringCount * 6 - 6 + (filled ? 3 : 0));
    f32 *points = SDL_malloc((usz)count * 2 * sizeof(f32));
    SDL_FColor *colors = SDL_malloc((usz)count * sizeof(SDL_FColor));
    int *indices = SDL_malloc(indexCount * sizeof(int));

    if (points != nullptr && colors != nullptr && indices != nullptr)
    {
        const SDL_FColor solid = GpuToFColor(color);
        const SDL_FColor faded = {solid.r, solid.g, solid.b, 0.0f};
        i32 written = 0;

        for (i32 ring = 0; ring < ringCount; ring++)
        {
            GpuRoundedRing(&shape, ringsBy[ring], points + (usz)ring * (usz)ringPoints * 2);

            for (i32 i = 0; i < ringPoints; i++)
            {
                colors[ring * ringPoints + i] = clear[ring] ? faded : solid;
            }

            written += ring > 0 ? GpuRoundedJoin(indices + written, ring, ringPoints) : 0;
        }

        // a fill: the inner ring's points fan from the middle
        if (filled)
        {
            usz middle = (usz)count - 1;
            points[2 * middle] = shape.centerX;
            points[2 * middle + 1] = shape.centerY;
            colors[middle] = solid;
            written += GpuRoundedFan(indices + written, 1, ringPoints, (int)middle);
        }

        GpuTarget(frame, color);
        SDL_RenderGeometryRaw(GPU.renderer, nullptr, points, 2 * sizeof(f32), colors, sizeof(SDL_FColor), nullptr, 0, count, indices, written, sizeof(int));
    }

    SDL_free(points);
    SDL_free(colors);
    SDL_free(indices);
}

// a circle is a square whose corners are rounded by half its size, as draw's
static void GpuCircle(ECSSurface *surface, f32 x, f32 y, f32 radius, f32 thickness, ECSColor color)
{
    GpuFrame *frame = GpuFrameOf(surface);

    if (frame != nullptr)
    {
        f32 scale = surface->scale;
        f32 pixelRadius = radius * scale;
        GpuRoundedPixels(frame, x * scale - pixelRadius, y * scale - pixelRadius, 2.0f * pixelRadius, 2.0f * pixelRadius, pixelRadius, thickness > 0.0f ? SDL_max(thickness * scale, 1.0f) : 0.0f, color);
    }
}

static void GpuRoundedFill(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, f32 radius, ECSColor color)
{
    GpuFrame *frame = GpuFrameOf(surface);

    if (frame != nullptr)
    {
        f32 scale = surface->scale;
        GpuRoundedPixels(frame, x * scale, y * scale, width * scale, height * scale, radius * scale, 0.0f, color);
    }
}

static void GpuRoundedOutline(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, f32 radius, f32 thickness, ECSColor color)
{
    GpuFrame *frame = GpuFrameOf(surface);

    if (frame != nullptr)
    {
        f32 scale = surface->scale;
        GpuRoundedPixels(frame, x * scale, y * scale, width * scale, height * scale, radius * scale, SDL_max(thickness * scale, 1.0f), color);
    }
}

/// @brief Draws only inside a rectangle while a function runs, and inside the clip around it; the clip before comes back when it returns. Shapes
/// take the clip through the renderer's clip rectangle, which GpuTarget sets, and pipelines through the render pass's scissor.
static void GpuClipTo(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, void (*body)(void))
{
    GpuFrame *frame = body == nullptr ? nullptr : GpuFrameOf(surface);

    if (frame == nullptr)
    {
        return;
    }

    bool wasClipped = frame->clipped;
    SDL_Rect before = frame->clip;
    SDL_Rect outer = wasClipped ? before : (SDL_Rect){0, 0, surface->width, surface->height};
    f32 scale = surface->scale;
    SDL_Rect rect = {(int)SDL_roundf(x * scale), (int)SDL_roundf(y * scale), (int)SDL_roundf(width * scale), (int)SDL_roundf(height * scale)};

    // an empty overlap leaves nothing to draw into
    if (!SDL_GetRectIntersection(&rect, &outer, &rect))
    {
        rect = (SDL_Rect){0};
    }

    frame->clipped = true;
    frame->clip = rect;

    // the pipelines' render pass is open, so its scissor changes now
    if (frame->pass != nullptr)
    {
        SDL_SetGPUScissor(frame->pass, &rect);
    }

    // an error in the function is reported, and the clip still ends here
    body();

    frame->clipped = wasClipped;
    frame->clip = before;

    if (frame->pass != nullptr)
    {
        const SDL_Rect whole = {0, 0, surface->width, surface->height};
        SDL_SetGPUScissor(frame->pass, wasClipped ? &before : &whole);
    }
}

static void *GpuNewTexture(i32 width, i32 height, SHUSlice pixels, const char **retError)
{
    *retError = nullptr;

    if (!ECS_Check(GPU.plugin, width >= 1 && height >= 1 && pixels.size == (usz)width * (usz)height * 4, "A texture needs a size of at least 1 by 1, and 4 bytes of pixels for each pixel."))
    {
        return nullptr;
    }

    if (!GpuStart())
    {
        ECS_Fail(GPU.plugin, retError, "gpu cannot make a texture: OpenECS has no GPU renderer");
        return nullptr;
    }

    // its pixels are ARGB with premultiplied alpha, and blend so; draw's images are not premultiplied
    SDL_Texture *texture = SDL_CreateTexture(GPU.renderer, SDL_PIXELFORMAT_ARGB8888, SDL_TEXTUREACCESS_STATIC, width, height);

    if (texture == nullptr || !SDL_UpdateTexture(texture, nullptr, pixels.data, width * 4))
    {
        ECS_Fail(GPU.plugin, retError, "Cannot make a %dx%d texture: %s", width, height, SDL_GetError());
        SDL_DestroyTexture(texture);
        return nullptr;
    }

    // the upload is one of the renderer's commands, which goes before pipelines sample the texture
    GPU.rendered = true;
    SDL_SetTextureBlendMode(texture, SDL_BLENDMODE_BLEND_PREMULTIPLIED);
    return texture;
}

/// @brief Copies a texture's pixels to the GPU through the one transfer buffer, with a copy pass of their own. SDL's renderer would make a transfer
/// buffer for each update, whose memory its Vulkan device gives back only when a window presents, so a texture updated while the window draws
/// nothing, such as a video's or another process's frames, would keep every copy. The buffer cycles: while the GPU still reads a copy, SDL
/// gives the next one other memory of the buffer, which comes back once the copy is done.
/// @return false if the texture is not the GPU's, so the renderer updates it, or if the GPU refused; the reason is in retError.
static bool GpuUploadPixels(SDL_Texture *texture, SHUSlice pixels, bool *retUploaded, const char **retError)
{
    *retUploaded = false;
    SDL_GPUTexture *target = SDL_GetPointerProperty(SDL_GetTextureProperties(texture), SDL_PROP_TEXTURE_GPU_TEXTURE_POINTER, nullptr);

    if (target == nullptr || GPU.device == nullptr)
    {
        return true;
    }

    if (GPU.pixels == nullptr || GPU.pixelsSize < (Uint32)pixels.size)
    {
        if (GPU.pixels != nullptr)
        {
            SDL_ReleaseGPUTransferBuffer(GPU.device, GPU.pixels);
        }

        const SDL_GPUTransferBufferCreateInfo info = {.usage = SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, .size = (Uint32)pixels.size};
        GPU.pixels = SDL_CreateGPUTransferBuffer(GPU.device, &info);
        GPU.pixelsSize = GPU.pixels == nullptr ? 0 : (Uint32)pixels.size;
    }

    void *mapped = GPU.pixels == nullptr ? nullptr : SDL_MapGPUTransferBuffer(GPU.device, GPU.pixels, true);

    if (mapped == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "Cannot update a %dx%d texture: %s", texture->w, texture->h, SDL_GetError());
        return false;
    }

    SDL_memcpy(mapped, pixels.data, pixels.size);
    SDL_UnmapGPUTransferBuffer(GPU.device, GPU.pixels);

    // what the renderer drew before goes to the GPU first, so the copy comes after any earlier use of the texture
    GpuSendRendered();
    SDL_GPUCommandBuffer *commands = SDL_AcquireGPUCommandBuffer(GPU.device);

    if (commands == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "Cannot update a %dx%d texture: %s", texture->w, texture->h, SDL_GetError());
        return false;
    }

    SDL_GPUCopyPass *copy = SDL_BeginGPUCopyPass(commands);
    const SDL_GPUTextureTransferInfo source = {.transfer_buffer = GPU.pixels, .pixels_per_row = (Uint32)texture->w, .rows_per_layer = (Uint32)texture->h};
    const SDL_GPUTextureRegion destination = {.texture = target, .w = (Uint32)texture->w, .h = (Uint32)texture->h, .d = 1};
    SDL_UploadToGPUTexture(copy, &source, &destination, false);
    SDL_EndGPUCopyPass(copy);
    SDL_SubmitGPUCommandBuffer(commands);
    GpuFreeUploads();
    *retUploaded = true;
    return true;
}

static bool GpuUpdateTexture(void *textureHandle, SHUSlice pixels, const char **retError)
{
    SDL_Texture *texture = textureHandle;
    *retError = nullptr;

    if (!ECS_Check(GPU.plugin, pixels.size == (usz)texture->w * (usz)texture->h * 4, "A %dx%d texture takes %d bytes of pixels.", texture->w, texture->h, texture->w * texture->h * 4))
    {
        return false;
    }

    bool uploaded = false;

    if (!GpuUploadPixels(texture, pixels, &uploaded, retError))
    {
        return false;
    }

    if (uploaded)
    {
        return true;
    }

    GPU.rendered = true;

    if (!SDL_UpdateTexture(texture, nullptr, pixels.data, texture->w * 4))
    {
        ECS_Fail(GPU.plugin, retError, "Cannot update a %dx%d texture: %s", texture->w, texture->h, SDL_GetError());
        return false;
    }

    return true;
}

static void GpuTextureSize(void *textureHandle, i32 *retWidth, i32 *retHeight)
{
    SDL_Texture *texture = textureHandle;

    *retWidth = texture->w;
    *retHeight = texture->h;
}

static void GpuSetTextureFilter(void *texture, const char *filter)
{
    bool nearest = SDL_strcmp(filter, "nearest") == 0;

    if (!ECS_Check(GPU.plugin, nearest || SDL_strcmp(filter, "linear") == 0, "A texture's filter is \"linear\" or \"nearest\", not \"%s\".", filter))
    {
        return;
    }

    // the renderer's images and pipelines' samplers both follow the texture's scale mode (DESIGN 15)
    SDL_SetTextureScaleMode(texture, nearest ? SDL_SCALEMODE_NEAREST : SDL_SCALEMODE_LINEAR);
}

static const char *GpuTextureFilter(void *texture)
{
    SDL_ScaleMode mode = SDL_SCALEMODE_LINEAR;
    SDL_GetTextureScaleMode(texture, &mode);
    return mode == SDL_SCALEMODE_NEAREST ? "nearest" : "linear";
}

static void GpuFreeTexture(void *texture)
{
    ECSHandle_Free(GPU.plugin, "texture", texture);
}

static void GpuImageTransformed(ECSSurface *surface, void *texture, f32 x, f32 y, f32 width, f32 height, f32 angle, ECSColor color)
{
    GpuFrame *frame = GpuFrameOf(surface);

    if (frame == nullptr)
    {
        return;
    }

    f32 scale = surface->scale;
    GpuTarget(frame, color);
    const SDL_FRect rect = {x * scale, y * scale, width * scale, height * scale};

    // the colour multiplies each pixel's, which are premultiplied, so its alpha fades them all
    SDL_FColor multiplier = GpuToFColor(color);
    SDL_SetTextureColorModFloat(texture, multiplier.r * multiplier.a, multiplier.g * multiplier.a, multiplier.b * multiplier.a);
    SDL_SetTextureAlphaModFloat(texture, multiplier.a);
    SDL_RenderTextureRotated(GPU.renderer, texture, nullptr, &rect, angle, nullptr, SDL_FLIP_NONE);
}

static void GpuImage(ECSSurface *surface, void *texture, f32 x, f32 y, f32 width, f32 height)
{
    GpuImageTransformed(surface, texture, x, y, width, height, 0.0f, 0xFFFFFFFF);
}

#pragma region Text

/// @brief Reads a style in words, as draw.fontStyle gives it.
static TTF_FontStyleFlags GpuReadStyle(const char *style)
{
    TTF_FontStyleFlags flags = TTF_STYLE_NORMAL;
    flags |= SDL_strstr(style, "bold") != nullptr ? TTF_STYLE_BOLD : 0;
    flags |= SDL_strstr(style, "italic") != nullptr ? TTF_STYLE_ITALIC : 0;
    flags |= SDL_strstr(style, "underline") != nullptr ? TTF_STYLE_UNDERLINE : 0;
    flags |= SDL_strstr(style, "strike") != nullptr ? TTF_STYLE_STRIKETHROUGH : 0;
    return flags;
}

/// @brief Finds a font file at a size in pixels and in a style, and opens it the first time.
/// @return The font, or nullptr if it cannot be opened; the reason is logged once.
static TTF_Font *GpuFindOrOpenFont(const char *file, f32 pixels, TTF_FontStyleFlags style)
{
    i32 size = (i32)SDL_max(1.0f, SDL_roundf(pixels));

    for (usz i = 0; i < arrlenu(GPU.fonts); i++)
    {
        if (GPU.fonts[i].pixels == size && GPU.fonts[i].style == style && SDL_strcmp(GPU.fonts[i].file, file) == 0)
        {
            return GPU.fonts[i].font;
        }
    }

    TTF_Font *opened = TTF_OpenFont(file, (float)size);
    char *copy = SDL_strdup(file);

    if (opened == nullptr || copy == nullptr)
    {
        ECS_LogError(GPU.plugin, "Cannot open the font '%s' at %d pixels: %s", file, size, SDL_GetError());
    }
    else
    {
        TTF_SetFontStyle(opened, style);
    }

    if (copy == nullptr)
    {
        TTF_CloseFont(opened);
        return nullptr;
    }

    arrput(GPU.fonts, ((GpuFont){.file = copy, .pixels = size, .style = style, .font = opened}));
    return opened;
}

/// @brief Finds the number of a texture of the text engine's glyphs in the atlases, from 0, and adds the renderer's view of it the first time.
/// @return The number, or -1 if the view cannot be made; the reason is logged.
static i64 GpuFindOrAddAtlas(SDL_GPUTexture *glyphs)
{
    for (usz i = 0; i < arrlenu(GPU.atlases); i++)
    {
        if (GPU.atlases[i].glyphs == glyphs)
        {
            return (i64)i;
        }
    }

    // the glyphs are white ARGB with straight alpha, so the text's colour multiplies them
    SDL_Texture *texture = GpuWrapTexture(glyphs, SDL_TEXTUREACCESS_STATIC, GPU_ATLAS_SIZE, GPU_ATLAS_SIZE);

    if (texture == nullptr)
    {
        ECS_LogError(GPU.plugin, "Cannot draw from the text's glyphs: %s", SDL_GetError());
        return -1;
    }

    SDL_SetTextureBlendMode(texture, SDL_BLENDMODE_BLEND);
    arrput(GPU.atlases, ((GpuAtlas){.glyphs = glyphs, .texture = texture}));
    return (i64)arrlen(GPU.atlases) - 1;
}

/// @brief Gives the renderer's view of a texture of the text engine's glyphs; nullptr for none, which draws in one colour.
static SDL_Texture *GpuAtlasTexture(SDL_GPUTexture *glyphs)
{
    i64 atlas = glyphs == nullptr ? -1 : GpuFindOrAddAtlas(glyphs);
    return atlas < 0 ? nullptr : GPU.atlases[atlas].texture;
}

/// @brief Makes a text of a draw.font at a size in pixels with the text engine.
/// @return The text, to free with TTF_DestroyText, or nullptr for empty text, without a GPU renderer, or if the font cannot be opened.
static TTF_Text *GpuMakeText(void *font, const char *text, f32 pixels)
{
    if (text[0] == '\0' || GPU.textEngine == nullptr)
    {
        return nullptr;
    }

    TTF_Font *opened = GpuFindOrOpenFont(GPU.FontFile(font), pixels, GpuReadStyle(GPU.FontStyle(font)));
    return opened == nullptr ? nullptr : TTF_CreateText(GPU.textEngine, opened, GPU.ExpandTabs(text), 0);
}

/// @brief Finds the text of a draw.font at a size in pixels that gpu.text laid out before, or lays it out and keeps it. A text is kept until
/// GPU_KEPT_TEXTS are kept, when those not drawn in the last half of that many draws go, so a panel's words are laid out once, and a counter
/// that changes at each frame does not fill the memory.
/// @return The text, owned by the kept texts, or nullptr as GpuMakeText gives it.
static TTF_Text *GpuFindOrKeepText(void *font, const char *text, f32 pixels)
{
    if (text[0] == '\0' || GPU.textEngine == nullptr)
    {
        return nullptr;
    }

    TTF_Font *opened = GpuFindOrOpenFont(GPU.FontFile(font), pixels, GpuReadStyle(GPU.FontStyle(font)));

    if (opened == nullptr)
    {
        return nullptr;
    }

    // the font's pointer, each of its bytes as two letters, since a zero byte would end the key, then the words
    usz length = SDL_strlen(text);
    uintptr_t address = (uintptr_t)opened;
    u8 bytes[sizeof(address)];
    SDL_memcpy(bytes, &address, sizeof(address));
    arrsetlen(GPU.textKey, 2 * sizeof(address) + length + 1);

    for (usz i = 0; i < sizeof(address); i++)
    {
        GPU.textKey[2 * i] = (char)('a' + ((unsigned)bytes[i] >> 4U));
        GPU.textKey[2 * i + 1] = (char)('a' + ((unsigned)bytes[i] & 15U));
    }

    SDL_memcpy(GPU.textKey + 2 * sizeof(address), text, length + 1);

    if (GPU.keptTexts == nullptr)
    {
        sh_new_strdup(GPU.keptTexts);
    }

    GPU.textDraws++;
    i64 found = shgeti(GPU.keptTexts, GPU.textKey);

    if (found >= 0)
    {
        GPU.keptTexts[found].drawn = GPU.textDraws;
        return GPU.keptTexts[found].text;
    }

    TTF_Text *made = TTF_CreateText(GPU.textEngine, opened, GPU.ExpandTabs(text), 0);

    if (made == nullptr)
    {
        return nullptr;
    }

    if (shlen(GPU.keptTexts) >= GPU_KEPT_TEXTS)
    {
        for (i64 i = shlen(GPU.keptTexts) - 1; i >= 0; i--)
        {
            if (GPU.keptTexts[i].drawn + GPU_KEPT_TEXTS / 2 < GPU.textDraws)
            {
                TTF_DestroyText(GPU.keptTexts[i].text);
                shdel(GPU.keptTexts, GPU.keptTexts[i].key);
            }
        }
    }

    GpuKeptText kept = {.key = GPU.textKey, .text = made, .drawn = GPU.textDraws};
    shputs(GPU.keptTexts, kept);
    return made;
}

/// @brief Draws text with SDL3_ttf's GPU text engine, which keeps its glyphs in textures on the device: the renderer draws their rectangles from
/// those textures, after the shapes drawn before, so text and shapes keep their order.
static f32 GpuText(ECSSurface *surface, void *font, const char *text, f32 x, f32 y, f32 size, ECSColor color)
{
    GpuFrame *frame = text[0] == '\0' ? nullptr : GpuFrameOf(surface);
    TTF_Text *drawn = frame == nullptr ? nullptr : GpuFindOrKeepText(font, text, size * surface->scale);

    if (drawn == nullptr)
    {
        return 0.0f;
    }

    GpuTarget(frame, color);
    const SDL_FColor textColor = GpuToFColor(color);
    f32 left = SDL_roundf(x * surface->scale);
    f32 top = SDL_roundf(y * surface->scale);

    // the engine's y goes up from the line's top, as the GPU's does, and the surface's goes down
    for (TTF_GPUAtlasDrawSequence *sequence = TTF_GetGPUTextDrawData(drawn); sequence != nullptr; sequence = sequence->next)
    {
        arrsetlen(GPU.textPoints, (usz)sequence->num_vertices);
        SDL_FPoint *points = GPU.textPoints;

        for (int i = 0; i < sequence->num_vertices; i++)
        {
            points[i] = (SDL_FPoint){left + sequence->xy[i].x, top - sequence->xy[i].y};
        }

        SDL_RenderGeometryRaw(GPU.renderer, GpuAtlasTexture(sequence->atlas_texture), &points->x, sizeof(SDL_FPoint), &textColor, 0, &sequence->uv->x, sizeof(SDL_FPoint),
                              sequence->num_vertices, sequence->indices, sequence->num_indices, sizeof(int));
    }

    int width = 0;
    TTF_GetTextSize(drawn, &width, nullptr);
    return (f32)width / surface->scale;
}

/// @brief Makes a value a part of a glyphs value: the number of a texture of the text engine, and vertices and indices of the text's glyphs in it.
static SHUResult GpuFillGlyphPart(ECSValue *retPart, i64 atlas, SHUSliceView vertices, SHUSliceView indices, i32 count)
{
    ECSValue *field = nullptr;
    ECSValue_SetTable(retPart);
    SHU_ReturnResult(ECSValue_SetTableField(retPart, "atlas", &field));
    ECSValue_SetInteger(field, atlas);
    SHU_ReturnResult(ECSValue_SetTableField(retPart, "count", &field));
    ECSValue_SetInteger(field, count);
    SHU_ReturnResult(ECSValue_SetTableField(retPart, "vertices", &field));
    SHU_ReturnResult(ECSValue_SetBuffer(field, vertices));
    SHU_ReturnResult(ECSValue_SetTableField(retPart, "indices", &field));
    return ECSValue_SetBuffer(field, indices);
}

/// @brief Adds a part to a glyphs value's list of parts, for one texture of the text engine that holds some of the text's glyphs.
static SHUResult GpuAddGlyphPart(ECSValue *parts, const TTF_GPUAtlasDrawSequence *sequence)
{
    // the engine's textures are numbered from 1 in the order gpu first meets them, and keep their numbers
    i64 atlas = GpuFindOrAddAtlas(sequence->atlas_texture);

    if (atlas < 0)
    {
        return SHUResult_ErrInternal;
    }

    // a vertex is x, y, u and v, four floats; the engine's y goes up from the line's top, and the vertices' y goes down, as the surface's does
    usz vertexBytes = (usz)sequence->num_vertices * 4 * sizeof(f32);
    usz indexBytes = (usz)sequence->num_indices * sizeof(u32);
    f32 *vertices = SDL_malloc(vertexBytes);
    u32 *indices = SDL_malloc(indexBytes);
    ECSValue *part = nullptr;
    SHUResult result = vertices == nullptr || indices == nullptr ? SHUResult_ErrAllocation : ECSValue_AddListItem(parts, &part);

    if (result == SHUResult_Ok)
    {
        for (int i = 0; i < sequence->num_vertices; i++)
        {
            vertices[i * 4 + 0] = sequence->xy[i].x;
            vertices[i * 4 + 1] = -sequence->xy[i].y;
            vertices[i * 4 + 2] = sequence->uv[i].x;
            vertices[i * 4 + 3] = sequence->uv[i].y;
        }

        for (int i = 0; i < sequence->num_indices; i++)
        {
            indices[i] = (u32)sequence->indices[i];
        }

        result = GpuFillGlyphPart(part, atlas + 1, (SHUSliceView){vertices, vertexBytes}, (SHUSliceView){indices, indexBytes}, sequence->num_indices);
    }

    SDL_free(vertices);
    SDL_free(indices);
    return result;
}

/// @brief Makes a value a glyphs value: the text's size, and a part for each texture of the text engine that holds some of its glyphs.
static SHUResult GpuFillGlyphs(TTF_Text *drawn, ECSValue *retGlyphs)
{
    int width = 0;
    int height = 0;
    ECSValue *field = nullptr;
    ECSValue *parts = nullptr;
    TTF_GetTextSize(drawn, &width, &height);
    ECSValue_SetTable(retGlyphs);
    SHU_ReturnResult(ECSValue_SetTableField(retGlyphs, "width", &field));
    ECSValue_SetNumber(field, width);
    SHU_ReturnResult(ECSValue_SetTableField(retGlyphs, "height", &field));
    ECSValue_SetNumber(field, height);
    SHU_ReturnResult(ECSValue_SetTableField(retGlyphs, "parts", &parts));
    ECSValue_SetTable(parts);

    for (TTF_GPUAtlasDrawSequence *sequence = TTF_GetGPUTextDrawData(drawn); sequence != nullptr; sequence = sequence->next)
    {
        SHU_ReturnResult(GpuAddGlyphPart(parts, sequence));
    }

    return SHUResult_Ok;
}

/// @brief Gives the glyphs of a text for a plugin's own pipeline: the rectangles of its glyphs in the text engine's textures, which a draw samples by number.
static void GpuGlyphs(void *font, const char *text, f32 size, ECSValue *retGlyphs, const char **retError)
{
    ECSValue_SetNil(retGlyphs);
    *retError = nullptr;

    if (text[0] == '\0')
    {
        return;
    }

    if (!GpuStart() || GPU.textEngine == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "gpu cannot give glyphs: OpenECS has no GPU renderer");
        return;
    }

    TTF_Text *drawn = GpuMakeText(font, text, size);

    if (drawn == nullptr || GpuFillGlyphs(drawn, retGlyphs) != SHUResult_Ok)
    {
        ECSValue_SetNil(retGlyphs);
        ECS_Fail(GPU.plugin, retError, "The glyphs of a text cannot be made: %s", drawn == nullptr ? "the font cannot be opened" : "out of memory");
    }

    TTF_DestroyText(drawn);
}

#pragma endregion Text

#pragma region Pipelines

/// @brief Copies bytes into a GPU buffer, with a transfer buffer and a copy pass of their own, which reach the GPU before later draws.
static bool GpuUpload(SDL_GPUBuffer *buffer, SHUSlice bytes, const char **retError)
{
    const SDL_GPUTransferBufferCreateInfo info = {.usage = SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, .size = (Uint32)bytes.size};
    SDL_GPUTransferBuffer *transfer = SDL_CreateGPUTransferBuffer(GPU.device, &info);
    void *mapped = transfer == nullptr ? nullptr : SDL_MapGPUTransferBuffer(GPU.device, transfer, false);

    if (mapped == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "Cannot upload %zu bytes to the GPU: %s", bytes.size, SDL_GetError());
        SDL_ReleaseGPUTransferBuffer(GPU.device, transfer);
        return false;
    }

    SDL_memcpy(mapped, bytes.data, bytes.size);
    SDL_UnmapGPUTransferBuffer(GPU.device, transfer);
    SDL_GPUCommandBuffer *commands = SDL_AcquireGPUCommandBuffer(GPU.device);

    if (commands == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "Cannot upload %zu bytes to the GPU: %s", bytes.size, SDL_GetError());
        SDL_ReleaseGPUTransferBuffer(GPU.device, transfer);
        return false;
    }

    SDL_GPUCopyPass *copy = SDL_BeginGPUCopyPass(commands);
    const SDL_GPUTransferBufferLocation source = {.transfer_buffer = transfer};
    const SDL_GPUBufferRegion destination = {.buffer = buffer, .size = (Uint32)bytes.size};
    SDL_UploadToGPUBuffer(copy, &source, &destination, false);
    SDL_EndGPUCopyPass(copy);
    SDL_SubmitGPUCommandBuffer(commands);

    // the device keeps the transfer buffer until the copy is done
    SDL_ReleaseGPUTransferBuffer(GPU.device, transfer);
    GpuFreeUploads();
    return true;
}

/// @brief The Destroy function of the handle type gpu.buffer.
static void GpuBufferDestroy(void *object)
{
    GpuBuffer *buffer = object;
    SDL_ReleaseGPUBuffer(GPU.device, buffer->buffer);
    SDL_free(buffer);
}

/// @brief Gives a buffer new bytes; a buffer of another size is made again.
static bool GpuUpdateBuffer(void *bufferHandle, SHUSlice bytes, const char **retError)
{
    GpuBuffer *buffer = bufferHandle;
    *retError = nullptr;

    if (!ECS_Check(GPU.plugin, bytes.size > 0 && bytes.size <= SDL_MAX_UINT32 && (!buffer->index || bytes.size % 4 == 0),
                   buffer->index ? "An index buffer needs 32-bit indices, 4 bytes each." : "A buffer needs bytes."))
    {
        return false;
    }

    if (buffer->buffer == nullptr || buffer->size != bytes.size)
    {
        const SDL_GPUBufferCreateInfo info = {.usage = buffer->index ? SDL_GPU_BUFFERUSAGE_INDEX : SDL_GPU_BUFFERUSAGE_VERTEX, .size = (Uint32)bytes.size};
        SDL_GPUBuffer *made = SDL_CreateGPUBuffer(GPU.device, &info);

        if (made == nullptr)
        {
            ECS_Fail(GPU.plugin, retError, "Cannot make a buffer of %zu bytes: %s", bytes.size, SDL_GetError());
            return false;
        }

        SDL_ReleaseGPUBuffer(GPU.device, buffer->buffer);
        buffer->buffer = made;
        buffer->size = (u32)bytes.size;
    }

    return GpuUpload(buffer->buffer, bytes, retError);
}

static void *GpuNewBuffer(const char *usage, SHUSlice bytes, const char **retError)
{
    bool index = SDL_strcmp(usage, "index") == 0;
    *retError = nullptr;

    if (!ECS_Check(GPU.plugin, index || SDL_strcmp(usage, "vertex") == 0, "A buffer is for \"vertex\" or \"index\" data, not '%s'.", usage))
    {
        return nullptr;
    }

    if (!GpuStart())
    {
        ECS_Fail(GPU.plugin, retError, "gpu cannot make a buffer: OpenECS has no GPU renderer");
        return nullptr;
    }

    GpuBuffer *buffer = SDL_calloc(1, sizeof(GpuBuffer));

    if (buffer == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "out of memory");
        return nullptr;
    }

    // a buffer made on the GPU whose upload failed is released with it
    buffer->index = index;

    if (!GpuUpdateBuffer(buffer, bytes, retError))
    {
        GpuBufferDestroy(buffer);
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

/// @brief The Destroy function of the handle type gpu.shader.
static void GpuShaderDestroy(void *object)
{
    SDL_ReleaseGPUShader(GPU.device, object);
}

/// @brief Compiles a vertex or fragment shader from GLSL to SPIR-V with glslang, for Vulkan 1.0. Gives the SPIR-V, which SDL_free frees, and its
/// size in bytes; or nullptr, and why, which SDL_free frees too.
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
        *retError = SDL_strdup(shader == nullptr ? "glslang cannot make a shader" : glslang_shader_get_info_log(shader));
    }
    else
    {
        program = glslang_program_create();
        glslang_program_add_shader(program, shader);

        if (!glslang_program_link(program, (int)((unsigned)GLSLANG_MSG_SPV_RULES_BIT | (unsigned)GLSLANG_MSG_VULKAN_RULES_BIT)))
        {
            *retError = SDL_strdup(glslang_program_get_info_log(program));
        }
        else
        {
            glslang_program_SPIRV_generate(program, input.stage);
            usz words = glslang_program_SPIRV_get_size(program);
            spirv = SDL_malloc(words * sizeof(u32));

            if (spirv != nullptr)
            {
                glslang_program_SPIRV_get(program, spirv);
                *retSize = words * sizeof(u32);
            }
            else
            {
                *retError = SDL_strdup("there is not enough memory for the SPIR-V");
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
/// SDL's GPU API sets them for Direct3D 12, and a vertex attribute of location n is TEXCOORDn. Gives the HLSL, which SDL_free frees, or nullptr.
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
            copy = SDL_strdup(hlsl);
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
/// SDL_free frees, or nullptr; elsewhere than on Windows, always nullptr.
static void *GpuHlslToDxbc(const char *hlsl, const char *entry, bool vertex, usz *retSize)
{
    *retSize = 0;

#ifdef _WIN32
    if (GPU.d3dcompiler == nullptr)
    {
        GPU.d3dcompiler = SDL_LoadObject("d3dcompiler_47.dll");
    }

    pD3DCompile compile = GPU.d3dcompiler == nullptr ? nullptr : (pD3DCompile)(void *)SDL_LoadFunction(GPU.d3dcompiler, "D3DCompile");

    if (compile == nullptr)
    {
        ECS_LogError(GPU.plugin, "Cannot load Windows' HLSL compiler, d3dcompiler_47.dll: %s", SDL_GetError());
        return nullptr;
    }

    ID3DBlob *code = nullptr;
    ID3DBlob *errors = nullptr;
    HRESULT result = compile(hlsl, SDL_strlen(hlsl), nullptr, nullptr, nullptr, entry, vertex ? "vs_5_1" : "ps_5_1", 0, 0, &code, &errors);
    void *dxbc = nullptr;

    if (result < 0 || code == nullptr)
    {
        ECS_LogError(GPU.plugin, "Windows' HLSL compiler cannot compile a shader: %s",
                     errors != nullptr ? (const char *)errors->lpVtbl->GetBufferPointer(errors) : "it does not tell why");
    }
    else
    {
        *retSize = code->lpVtbl->GetBufferSize(code);
        dxbc = SDL_malloc(*retSize);

        if (dxbc != nullptr)
        {
            SDL_memcpy(dxbc, code->lpVtbl->GetBufferPointer(code), *retSize);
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

/// @brief Reads a shader's stage: "vertex" or "fragment".
/// @return false for another word.
static bool GpuReadStage(const char *stage, bool *retVertex)
{
    *retVertex = SDL_strcmp(stage, "vertex") == 0;
    return *retVertex || SDL_strcmp(stage, "fragment") == 0;
}

/// @brief Finds the code that a shader's description gives in a format the device's driver takes: SPIR-V for Vulkan, DXIL for Direct3D 12, MSL for Metal; the first one given that it takes.
/// @return The code's format, or SDL_GPU_SHADERFORMAT_INVALID when the description gives no code that the driver takes.
static SDL_GPUShaderFormat GpuFindGivenCode(const ECSValue *desc, SDL_GPUShaderFormat formats, SHUSlice *retCode)
{
    const struct
    {
        const char *field;
        SDL_GPUShaderFormat format;
    } codes[] = {{"spirv", SDL_GPU_SHADERFORMAT_SPIRV}, {"dxil", SDL_GPU_SHADERFORMAT_DXIL}, {"msl", SDL_GPU_SHADERFORMAT_MSL}};

    for (usz i = 0; i < SDL_arraysize(codes); i++)
    {
        *retCode = ECSValue_GetBuffer(ECSValue_GetTableField(desc, codes[i].field), cs(nullptr, 0));

        if (retCode->size > 0 && (formats & codes[i].format) != 0)
        {
            return codes[i].format;
        }
    }

    return SDL_GPU_SHADERFORMAT_INVALID;
}

/// @brief Copies SPIR-V into words, aligned as SPIRV-Cross reads them.
/// @return The words, which the caller frees, or nullptr when the SPIR-V is empty, is not whole words, or cannot be copied.
static u32 *GpuCopySpirvWords(SHUSlice spirv)
{
    if (spirv.size == 0 || spirv.size % sizeof(u32) != 0)
    {
        return nullptr;
    }

    u32 *words = SDL_malloc(spirv.size);

    if (words != nullptr)
    {
        SDL_memcpy(words, spirv.data, spirv.size);
    }

    return words;
}

/// @brief Makes DXBC, for Direct3D 12, from SPIR-V words, through HLSL.
/// @return The DXBC, which the caller frees, or nullptr when it cannot be made.
static void *GpuSpirvToDxbc(const u32 *words, usz size, const char *entry, bool vertex, usz *retSize)
{
    char *hlsl = GpuSpirvToHlsl(words, size);
    void *dxbc = hlsl == nullptr ? nullptr : GpuHlslToDxbc(hlsl, entry, vertex, retSize);
    SDL_free(hlsl);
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

    if (!GpuStart())
    {
        ECS_Fail(GPU.plugin, retError, "gpu cannot make a shader: OpenECS has no GPU renderer");
        return nullptr;
    }

    SDL_GPUShaderFormat formats = SDL_GetGPUShaderFormats(GPU.device);
    SHUSlice code = {0};
    SDL_GPUShaderFormat format = GpuFindGivenCode(desc, formats, &code);

    const char *entry = ECSValue_GetString(ECSValue_GetTableField(desc, "entry"), "main");
    const char *glsl = ECSValue_GetString(ECSValue_GetTableField(desc, "glsl"), nullptr);
    SHUSlice spirv = ECSValue_GetBuffer(ECSValue_GetTableField(desc, "spirv"), cs(nullptr, 0));
    void *made = nullptr; // code that gpu made, from GLSL or from SPIR-V, which it frees
    u32 uniformCount = 0;
    u32 samplerCount = 0;

    // GLSL compiles to SPIR-V, which serves a driver that takes it as it is; it and SPIR-V that was given also tell the counts a description leaves out
    if (format == SDL_GPU_SHADERFORMAT_INVALID && glsl != nullptr)
    {
        usz size = 0;
        char *error = nullptr;
        made = GpuCompileGlsl(glsl, vertex, &size, &error);

        if (made == nullptr)
        {
            ECS_Fail(GPU.plugin, retError, "Cannot compile a %s shader from GLSL: %s", stage, error != nullptr ? error : "glslang does not tell why");
            SDL_free(error);
            return nullptr;
        }

        spirv = cs(made, size);
        code = spirv;
        format = (formats & SDL_GPU_SHADERFORMAT_SPIRV) != 0 ? SDL_GPU_SHADERFORMAT_SPIRV : SDL_GPU_SHADERFORMAT_INVALID;
    }

    u32 *words = GpuCopySpirvWords(spirv);

    if (words != nullptr)
    {
        GpuCountResources(words, spirv.size, &uniformCount, &samplerCount);
    }

    // a driver that does not take SPIR-V, such as Direct3D 12's, gets DXBC made from it
    if (format == SDL_GPU_SHADERFORMAT_INVALID && words != nullptr && (formats & SDL_GPU_SHADERFORMAT_DXBC) != 0)
    {
        usz size = 0;
        void *dxbc = GpuSpirvToDxbc(words, spirv.size, entry, vertex, &size);

        if (dxbc != nullptr)
        {
            SDL_free(made);
            made = dxbc;
            code = cs(dxbc, size);
            format = SDL_GPU_SHADERFORMAT_DXBC;
        }
    }

    SDL_free(words);

    if (format == SDL_GPU_SHADERFORMAT_INVALID)
    {
        ECS_Fail(GPU.plugin, retError, "A shader needs code that the GPU's driver takes, or GLSL or SPIR-V that gpu turns into it: glsl, spirv, dxil or msl");
        SDL_free(made);
        return nullptr;
    }

    const ECSValue *givenUniforms = ECSValue_GetTableField(desc, "uniforms");
    const ECSValue *givenSamplers = ECSValue_GetTableField(desc, "samplers");
    const SDL_GPUShaderCreateInfo info = {
        .code_size = code.size,
        .code = code.data,
        .entrypoint = entry,
        .format = format,
        .stage = vertex ? SDL_GPU_SHADERSTAGE_VERTEX : SDL_GPU_SHADERSTAGE_FRAGMENT,
        .num_samplers = givenSamplers == nullptr ? samplerCount : (Uint32)SDL_max(0, ECSValue_GetInteger(givenSamplers, 0)),
        .num_uniform_buffers = givenUniforms == nullptr ? uniformCount : (Uint32)SDL_max(0, ECSValue_GetInteger(givenUniforms, 0)),
    };
    SDL_GPUShader *shader = SDL_CreateGPUShader(GPU.device, &info);

    if (shader == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "Cannot make a %s shader: %s", stage, SDL_GetError());
    }

    SDL_free(made);
    return shader;
}

/// @brief gpu.compile: compiles GLSL to SPIR-V, so a plugin finds a shader's errors, or keeps the SPIR-V, which is kept until the next call.
static SHUSlice GpuCompile(const char *source, const char *stage, const char **retError)
{
    SDL_free(GPU.compiled);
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

    SDL_free(problem);
    return cs(GPU.compiled, size);
}

/// @brief The Destroy function of the handle type gpu.pipeline.
static void GpuPipelineDestroy(void *object)
{
    GpuPipeline *pipeline = object;
    SDL_ReleaseGPUGraphicsPipeline(GPU.device, pipeline->pipeline);
    SDL_free(pipeline);
}

/// @brief Finds a word in a list of names, which are in the order of their values.
/// @note The index is written only when the word is found, so it stays below the count and an index into the names' values never reads outside them.
static bool GpuFindName(const char *word, const char *const *names, usz count, usz *retIndex)
{
    for (usz i = 0; i < count; i++)
    {
        if (SDL_strcmp(word, names[i]) == 0)
        {
            *retIndex = i;
            return true;
        }
    }

    return false;
}

static void *GpuNewPipeline(const ECSValue *desc, const char **retError)
{
    SDL_GPUShader *vertex = ECSValue_GetHandle(ECSValue_GetTableField(desc, "vertex"), "gpu.shader");
    SDL_GPUShader *fragment = ECSValue_GetHandle(ECSValue_GetTableField(desc, "fragment"), "gpu.shader");
    const ECSValue *attributes = ECSValue_GetTableField(desc, "attributes");
    usz count = ECSValue_GetListCount(attributes);

    *retError = nullptr;

    if (!ECS_Check(GPU.plugin, vertex != nullptr && fragment != nullptr && count > 0 && count <= GPU_ATTRIBUTES, "A pipeline needs a vertex shader, a fragment shader, and from 1 to 16 attributes."))
    {
        return nullptr;
    }

    if (!GpuStart())
    {
        ECS_Fail(GPU.plugin, retError, "gpu cannot make a pipeline: OpenECS has no GPU renderer");
        return nullptr;
    }

    // each attribute of a vertex, in order, at the location of its number from 0; the vertices are one after another in one buffer
    static const char *const formatNames[] = {"float", "float2", "float3", "float4", "color"};
    static const SDL_GPUVertexElementFormat formats[] = {SDL_GPU_VERTEXELEMENTFORMAT_FLOAT, SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM};
    static const u32 sizes[] = {4, 8, 12, 16, 4};
    SDL_GPUVertexAttribute vertexAttributes[GPU_ATTRIBUTES] = {0};
    u32 pitch = 0;

    for (usz i = 0; i < count; i++)
    {
        const char *name = ECSValue_GetString(ECSValue_GetListItem(attributes, i), "");
        usz chosen = 0;

        if (!ECS_Check(GPU.plugin, GpuFindName(name, formatNames, SDL_arraysize(formatNames), &chosen), "A vertex attribute is float, float2, float3, float4 or color, not '%s'.", name))
        {
            return nullptr;
        }

        vertexAttributes[i] = (SDL_GPUVertexAttribute){.location = (Uint32)i, .format = formats[chosen], .offset = pitch};
        pitch += sizes[chosen];
    }

    static const char *const primitiveNames[] = {"triangles", "triangleStrip", "lines", "lineStrip", "points"};
    static const SDL_GPUPrimitiveType primitives[] = {SDL_GPU_PRIMITIVETYPE_TRIANGLELIST, SDL_GPU_PRIMITIVETYPE_TRIANGLESTRIP, SDL_GPU_PRIMITIVETYPE_LINELIST, SDL_GPU_PRIMITIVETYPE_LINESTRIP, SDL_GPU_PRIMITIVETYPE_POINTLIST};
    static const char *const cullNames[] = {"none", "front", "back"};
    static const SDL_GPUCullMode culls[] = {SDL_GPU_CULLMODE_NONE, SDL_GPU_CULLMODE_FRONT, SDL_GPU_CULLMODE_BACK};
    static const char *const blendNames[] = {"none", "alpha", "add"};
    usz primitive = 0;
    usz cull = 0;
    usz blend = 0;
    bool found = GpuFindName(ECSValue_GetString(ECSValue_GetTableField(desc, "primitive"), "triangles"), primitiveNames, SDL_arraysize(primitiveNames), &primitive);
    found = GpuFindName(ECSValue_GetString(ECSValue_GetTableField(desc, "cull"), "none"), cullNames, SDL_arraysize(cullNames), &cull) && found;
    found = GpuFindName(ECSValue_GetString(ECSValue_GetTableField(desc, "blend"), "none"), blendNames, SDL_arraysize(blendNames), &blend) && found;
    bool depth = ECSValue_GetBool(ECSValue_GetTableField(desc, "depth"), true);

    if (!ECS_Check(GPU.plugin, found, "A pipeline's primitive is triangles, triangleStrip, lines, lineStrip or points; its cull none, front or back; its blend none, alpha or add."))
    {
        return nullptr;
    }

    // alpha blends by the fragment's alpha, which is not premultiplied; add adds the fragment's colour
    SDL_GPUColorTargetDescription target = {.format = SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM};
    target.blend_state = (SDL_GPUColorTargetBlendState){
        .enable_blend = blend != 0,
        .src_color_blendfactor = blend == 1 ? SDL_GPU_BLENDFACTOR_SRC_ALPHA : SDL_GPU_BLENDFACTOR_ONE,
        .dst_color_blendfactor = blend == 1 ? SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA : SDL_GPU_BLENDFACTOR_ONE,
        .color_blend_op = SDL_GPU_BLENDOP_ADD,
        .src_alpha_blendfactor = SDL_GPU_BLENDFACTOR_ONE,
        .dst_alpha_blendfactor = blend == 1 ? SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA : SDL_GPU_BLENDFACTOR_ONE,
        .alpha_blend_op = SDL_GPU_BLENDOP_ADD,
    };

    const SDL_GPUVertexBufferDescription buffer = {.slot = 0, .pitch = pitch, .input_rate = SDL_GPU_VERTEXINPUTRATE_VERTEX};
    const SDL_GPUGraphicsPipelineCreateInfo info = {
        .vertex_shader = vertex,
        .fragment_shader = fragment,
        .vertex_input_state = {.vertex_buffer_descriptions = &buffer, .num_vertex_buffers = 1, .vertex_attributes = vertexAttributes, .num_vertex_attributes = (Uint32)count},
        .primitive_type = primitives[primitive],
        .rasterizer_state = {.fill_mode = SDL_GPU_FILLMODE_FILL, .cull_mode = culls[cull], .front_face = SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE},
        // every render pass of a frame has a depth texture, so a pipeline without depth only leaves it alone
        .depth_stencil_state = {.compare_op = SDL_GPU_COMPAREOP_LESS, .enable_depth_test = depth, .enable_depth_write = depth},
        .target_info = {.color_target_descriptions = &target, .num_color_targets = 1, .depth_stencil_format = SDL_GPU_TEXTUREFORMAT_D16_UNORM, .has_depth_stencil_target = true},
    };
    GpuPipeline *pipeline = SDL_calloc(1, sizeof(GpuPipeline));

    if (pipeline != nullptr)
    {
        pipeline->pitch = pitch;
        pipeline->pipeline = SDL_CreateGPUGraphicsPipeline(GPU.device, &info);
    }

    if (pipeline == nullptr || pipeline->pipeline == nullptr)
    {
        ECS_Fail(GPU.plugin, retError, "Cannot make a pipeline: %s", pipeline == nullptr ? "out of memory" : SDL_GetError());
        SDL_free(pipeline);
        return nullptr;
    }

    return pipeline;
}

/// @brief Gives a depth texture of a size, the same one each time for a size, so a frame's passes share it; a new size takes the place of the oldest.
static SDL_GPUTexture *GpuGetDepthTexture(i32 width, i32 height)
{
    for (usz i = 0; i < GPU_DEPTH_TEXTURES; i++)
    {
        if (GPU.depthTextures[i].texture != nullptr && GPU.depthTextures[i].width == width && GPU.depthTextures[i].height == height)
        {
            return GPU.depthTextures[i].texture;
        }
    }

    const SDL_GPUTextureCreateInfo info = {
        .type = SDL_GPU_TEXTURETYPE_2D,
        .format = SDL_GPU_TEXTUREFORMAT_D16_UNORM,
        .usage = SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET,
        .width = (Uint32)width,
        .height = (Uint32)height,
        .layer_count_or_depth = 1,
        .num_levels = 1,
    };
    SDL_GPUTexture *texture = SDL_CreateGPUTexture(GPU.device, &info);

    if (texture == nullptr)
    {
        ECS_LogError(GPU.plugin, "Cannot make a %dx%d depth texture: %s", width, height, SDL_GetError());
        return nullptr;
    }

    usz slot = GPU.nextDepthTexture;

    if (GPU.depthTextures[slot].texture != nullptr)
    {
        SDL_ReleaseGPUTexture(GPU.device, GPU.depthTextures[slot].texture);
    }

    GPU.depthTextures[slot].texture = texture;
    GPU.depthTextures[slot].width = width;
    GPU.depthTextures[slot].height = height;
    GPU.nextDepthTexture = (slot + 1) % GPU_DEPTH_TEXTURES;
    return texture;
}

/// @brief Opens a frame's render pass after what the renderer drew; the frame's first pass clears the depth texture, and later ones keep it.
static SDL_GPURenderPass *GpuBeginPass(GpuFrame *frame)
{
    if (frame->pass != nullptr)
    {
        return frame->pass;
    }

    GpuSendRendered();
    SDL_GPUTexture *depth = GpuGetDepthTexture(frame->surface->width, frame->surface->height);
    frame->commands = depth == nullptr ? nullptr : SDL_AcquireGPUCommandBuffer(GPU.device);

    if (frame->commands == nullptr)
    {
        return nullptr;
    }

    const SDL_GPUColorTargetInfo color = {.texture = frame->surface->texture, .load_op = SDL_GPU_LOADOP_LOAD, .store_op = SDL_GPU_STOREOP_STORE};
    const SDL_GPUDepthStencilTargetInfo depthTarget = {
        .texture = depth,
        .clear_depth = 1.0f,
        .load_op = frame->depthCleared ? SDL_GPU_LOADOP_LOAD : SDL_GPU_LOADOP_CLEAR,
        .store_op = SDL_GPU_STOREOP_STORE,
        .stencil_load_op = SDL_GPU_LOADOP_DONT_CARE,
        .stencil_store_op = SDL_GPU_STOREOP_DONT_CARE,
    };
    frame->pass = SDL_BeginGPURenderPass(frame->commands, &color, 1, &depthTarget);
    frame->depthCleared = true;

    if (frame->pass == nullptr)
    {
        SDL_SubmitGPUCommandBuffer(frame->commands);
        frame->commands = nullptr;
    }
    else if (frame->clipped)
    {
        SDL_SetGPUScissor(frame->pass, &frame->clip);
    }

    return frame->pass;
}

static void GpuDraw(ECSSurface *surface, void *pipelineHandle, const ECSValue *draw)
{
    GpuPipeline *pipeline = pipelineHandle;

    GpuFrame *frame = GpuFrameOf(surface);

    if (frame == nullptr)
    {
        return;
    }

    GpuBuffer *vertices = ECSValue_GetHandle(ECSValue_GetTableField(draw, "vertices"), "gpu.buffer");
    GpuBuffer *indices = ECSValue_GetHandle(ECSValue_GetTableField(draw, "indices"), "gpu.buffer");
    SDL_Texture *texture = ECSValue_GetHandle(ECSValue_GetTableField(draw, "texture"), "gpu.texture");
    i64 atlas = ECSValue_GetInteger(ECSValue_GetTableField(draw, "atlas"), 0);

    // a texture of the text engine's glyphs, by the number that gpu.glyphs gave, in place of a texture
    if (texture == nullptr && atlas > 0 && atlas <= (i64)arrlen(GPU.atlases))
    {
        texture = GPU.atlases[atlas - 1].texture;
    }

    if (!ECS_Check(GPU.plugin, vertices != nullptr && !vertices->index && (indices == nullptr || indices->index), "A draw needs a vertex buffer as its vertices, and an index buffer as its indices, if it has any."))
    {
        return;
    }

    // without a count, a draw takes every index, or every vertex
    i64 all = indices != nullptr ? indices->size / 4 : vertices->size / pipeline->pitch;
    i64 count = ECSValue_GetInteger(ECSValue_GetTableField(draw, "count"), all);
    SHUSlice vertexUniforms = ECSValue_GetBuffer(ECSValue_GetTableField(draw, "vertexUniforms"), cs(nullptr, 0));
    SHUSlice fragmentUniforms = ECSValue_GetBuffer(ECSValue_GetTableField(draw, "fragmentUniforms"), cs(nullptr, 0));

    // a texture whose pixels changed since the pass began gets them first
    if (texture != nullptr && GPU.rendered)
    {
        GpuEndPass(frame);
    }

    SDL_GPURenderPass *pass = count <= 0 ? nullptr : GpuBeginPass(frame);

    if (pass == nullptr)
    {
        return;
    }

    SDL_BindGPUGraphicsPipeline(pass, pipeline->pipeline);
    const SDL_GPUBufferBinding vertexBinding = {.buffer = vertices->buffer};
    SDL_BindGPUVertexBuffers(pass, 0, &vertexBinding, 1);

    // uniforms are each stage's first uniform block, laid out as std140 lays it out
    if (vertexUniforms.size > 0)
    {
        SDL_PushGPUVertexUniformData(frame->commands, 0, vertexUniforms.data, (Uint32)vertexUniforms.size);
    }

    if (fragmentUniforms.size > 0)
    {
        SDL_PushGPUFragmentUniformData(frame->commands, 0, fragmentUniforms.data, (Uint32)fragmentUniforms.size);
    }

    // a texture is the fragment shader's first sampler, sampled by its filter
    if (texture != nullptr)
    {
        SDL_ScaleMode mode = SDL_SCALEMODE_LINEAR;
        SDL_GetTextureScaleMode(texture, &mode);
        const SDL_GPUTextureSamplerBinding binding = {
            .texture = SDL_GetPointerProperty(SDL_GetTextureProperties(texture), SDL_PROP_TEXTURE_GPU_TEXTURE_POINTER, nullptr),
            .sampler = mode == SDL_SCALEMODE_NEAREST ? GPU.nearest : GPU.linear,
        };
        SDL_BindGPUFragmentSamplers(pass, 0, &binding, 1);
    }

    if (indices != nullptr)
    {
        const SDL_GPUBufferBinding indexBinding = {.buffer = indices->buffer};
        SDL_BindGPUIndexBuffer(pass, &indexBinding, SDL_GPU_INDEXELEMENTSIZE_32BIT);
        SDL_DrawGPUIndexedPrimitives(pass, (Uint32)SDL_min(count, all), 1, 0, 0, 0);
    }
    else
    {
        SDL_DrawGPUPrimitives(pass, (Uint32)SDL_min(count, all), 1, 0, 0);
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
    SHU_ReturnResult(ECSService_GetFunction(plugin, (ECSFunction *)&GPU.FontFile, "draw.fontFile", "string(handle<draw.font> font)"), GpuFree(nullptr););
    SHU_ReturnResult(ECSService_GetFunction(plugin, (ECSFunction *)&GPU.FontStyle, "draw.fontStyle", "string(handle<draw.font> font)"), GpuFree(nullptr););
    SHU_ReturnResult(ECSService_GetFunction(plugin, (ECSFunction *)&GPU.ExpandTabs, "draw.expandTabs", "string(string text)"), GpuFree(nullptr););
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
         "Tell whether gpu can draw: OpenECS has a GPU device, and gpu made its renderer on it; without one, a plugin draws its panels into pixels\n"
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
         "@param error Why there is no texture, such as without a GPU renderer; nothing if there is one\n"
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
         "@param error Why there is no buffer, such as without a GPU renderer; nothing if there is one\n"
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
         "@param error Why there is no pipeline, such as without a GPU renderer; nothing if there is one\n"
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
         "@param glyphs Set to the text's width, its line's height and its parts, as gpu.Glyphs's fields say; nothing for empty text, or if they cannot be made\n"
         "@param error Why there are no glyphs, such as without a GPU renderer; nothing if there are"},
    };

    for (usz i = 0; i < SDL_arraysize(functions); i++)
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

    for (usz i = 0; i < SDL_arraysize(methods); i++)
    {
        SHU_ReturnResult(ECSHandle_AddMethod(plugin, methods[i].type, methods[i].method, methods[i].function), GpuFree(nullptr););
    }

    return SHUResult_Ok;
}
