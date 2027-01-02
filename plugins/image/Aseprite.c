// Reads Aseprite files (DESIGN 6), after the format's description, docs/ase-file-specs.md of Aseprite: each frame is drawn from its cels, in the order of their
// layers, with the layers' opacity and blend modes. A file is a header, then the frames, each a header and its chunks: layers, cels, palettes and tilesets.

#include "Aseprite.h"

#include "SDL3/SDL.h"

#include "stbDS.h"

#include "stb_image.h"

#pragma region Source Only

/// @brief The bytes of a file's header.
#define ASEPRITE_HEADER_SIZE 128

/// @brief The bytes of a frame's header.
#define ASEPRITE_FRAME_SIZE 16

/// @brief The bytes of a chunk's header: its size and its kind.
#define ASEPRITE_CHUNK_SIZE 6

/// @brief How many colours a palette holds: an indexed pixel is a byte.
#define ASEPRITE_COLORS 256

/// @brief How deep groups of layers may stand in each other; a deeper layer counts as one of the last.
#define ASEPRITE_MOST_LEVELS 64

/// @brief The most bytes that a file's pixels may take, so a damaged size asks for no more.
#define ASEPRITE_MOST_BYTES ((usz)1 << 30U)

typedef enum AsepriteChunk
{
    AsepriteChunk_OldPalette = 0x0004,
    AsepriteChunk_OlderPalette = 0x0011, // its colours go to 63
    AsepriteChunk_Layer = 0x2004,
    AsepriteChunk_Cel = 0x2005,
    AsepriteChunk_Palette = 0x2019,
    AsepriteChunk_Tileset = 0x2023,
} AsepriteChunk;

typedef enum AsepriteCelKind
{
    AsepriteCelKind_Raw,
    AsepriteCelKind_Linked,
    AsepriteCelKind_Packed,
    AsepriteCelKind_Tiles,
} AsepriteCelKind;

/// @brief Bytes that are read one after another: past the end, each is 0, and the reader has failed.
typedef struct AsepriteReader
{
    const u8 *data;
    usz size;
    usz at;
    bool failed;
} AsepriteReader;

typedef struct AsepriteLayer
{
    i32 parent; // the group that holds it, or -1
    bool shows;
    bool isGroup;
    bool isBackground;
    u32 mode;
    f32 opacity;
    u32 tileset;
} AsepriteLayer;

typedef struct AsepriteCel
{
    i32 frame;
    i32 layer;
    i32 x;
    i32 y;
    i32 z; // how many layers it is moved over the others, or under them
    f32 opacity;
    AsepriteCelKind kind;
    i32 width; // in pixels, or in tiles
    i32 height;
    const u8 *pixels; // or tiles, of 4 bytes each; one of the file's blocks
    u32 masks[4];     // the bits of a tile's number, and of its flips across, down and over the diagonal
} AsepriteCel;

typedef struct AsepriteTileset
{
    u32 id;
    u32 count;
    i32 width;
    i32 height;
    const u8 *pixels;
} AsepriteTileset;

typedef struct AsepriteFile
{
    i32 width;
    i32 height;
    i32 depth; // a pixel's bytes
    u32 flags;
    i32 clear; // the indexed colour that shows nothing
    bool newPalette;
    u8 palette[ASEPRITE_COLORS][4];
    AsepriteLayer *layers; // stb_ds arrays
    AsepriteCel *cels;     // one frame's after another's
    usz *firstCels;        // where each frame's start
    AsepriteTileset *tilesets;
    u8 **blocks; // what was unpacked
    i32 parents[ASEPRITE_MOST_LEVELS];
} AsepriteFile;

/// @brief A cel or a group in the order that a frame draws them.
typedef struct AsepriteItem
{
    i32 layer;
    const AsepriteCel *cel; // nullptr for a group
    i32 order;
    i32 z;
} AsepriteItem;

typedef struct AsepriteColor
{
    f32 r;
    f32 g;
    f32 b;
} AsepriteColor;

#pragma region Reading

static u32 AsepriteU8(AsepriteReader *reader)
{
    if (reader->at >= reader->size)
    {
        reader->failed = true;
        return 0;
    }

    return reader->data[reader->at++];
}

static u32 AsepriteU16(AsepriteReader *reader)
{
    u32 low = AsepriteU8(reader);
    return low | (AsepriteU8(reader) << 8U);
}

static i32 AsepriteI16(AsepriteReader *reader)
{
    return (i16)AsepriteU16(reader);
}

static u32 AsepriteU32(AsepriteReader *reader)
{
    u32 low = AsepriteU16(reader);
    return low | (AsepriteU16(reader) << 16U);
}

/// @brief Passes over bytes, and gives where they start, or nullptr past the end.
static const u8 *AsepriteSkip(AsepriteReader *reader, usz count)
{
    if (count > reader->size - reader->at)
    {
        reader->failed = true;
        reader->at = reader->size;
        return nullptr;
    }

    const u8 *from = reader->data + reader->at;
    reader->at += count;
    return from;
}

/// @brief Passes over a text, which its length starts.
static void AsepriteSkipText(AsepriteReader *reader)
{
    (void)AsepriteSkip(reader, AsepriteU16(reader));
}

/// @brief Takes a count of pixels or tiles from the rest of a reader, packed or not, as a block of the file.
/// @return The block, of exactly as many bytes, or nullptr, which fails the reader.
static const u8 *AsepriteTakeBlock(AsepriteFile *file, AsepriteReader *reader, usz width, usz height, usz each, bool packed)
{
    usz size = width * height * each;
    const u8 *from = reader->data + reader->at;
    usz left = reader->size - reader->at;

    if (size == 0 || size > ASEPRITE_MOST_BYTES || left > (usz)SDL_MAX_SINT32 || (!packed && left < size))
    {
        reader->failed = true;
        return nullptr;
    }

    u8 *block = SDL_calloc(1, size);

    if (block == nullptr)
    {
        reader->failed = true;
        return nullptr;
    }

    arrput(file->blocks, block);

    if (!packed)
    {
        SDL_memcpy(block, from, size);
    }
    else if (stbi_zlib_decode_buffer((char *)block, (int)size, (const char *)from, (int)left) != (int)size)
    {
        reader->failed = true;
        return nullptr;
    }

    return block;
}

static void AsepriteReadOldPalette(AsepriteFile *file, AsepriteReader *reader, u32 scale)
{
    u32 index = 0;

    for (u32 packets = AsepriteU16(reader); packets > 0 && !reader->failed; packets--)
    {
        index += AsepriteU8(reader);
        u32 count = AsepriteU8(reader);

        for (u32 i = 0; i < (count == 0 ? ASEPRITE_COLORS : count) && !reader->failed; i++, index++)
        {
            u8 *color = file->palette[index % ASEPRITE_COLORS];
            color[0] = (u8)(AsepriteU8(reader) * scale);
            color[1] = (u8)(AsepriteU8(reader) * scale);
            color[2] = (u8)(AsepriteU8(reader) * scale);
            color[3] = 255;
        }
    }
}

static void AsepriteReadPalette(AsepriteFile *file, AsepriteReader *reader)
{
    file->newPalette = true;
    (void)AsepriteU32(reader);
    u32 first = AsepriteU32(reader);
    u32 last = AsepriteU32(reader);
    (void)AsepriteSkip(reader, 8);

    for (u32 i = first; i <= last && i < ASEPRITE_COLORS && !reader->failed; i++)
    {
        u32 flags = AsepriteU16(reader);
        const u8 *color = AsepriteSkip(reader, 4);

        if (color != nullptr)
        {
            SDL_memcpy(file->palette[i], color, 4);
        }

        if ((flags & 1U) != 0)
        {
            AsepriteSkipText(reader);
        }
    }
}

static void AsepriteReadLayer(AsepriteFile *file, AsepriteReader *reader)
{
    u32 flags = AsepriteU16(reader);
    u32 kind = AsepriteU16(reader);
    u32 level = AsepriteU16(reader);
    level = SDL_min(level, (u32)ASEPRITE_MOST_LEVELS - 1);
    (void)AsepriteSkip(reader, 4);
    u32 mode = AsepriteU16(reader);
    u32 opacity = AsepriteU8(reader);
    (void)AsepriteSkip(reader, 3);
    AsepriteSkipText(reader);

    // an old file does not tell a layer's opacity, and only a new one a group's
    bool known = (file->flags & (kind == 1 ? 2U : 1U)) != 0;
    AsepriteLayer layer = {
        .parent = level > 0 ? file->parents[level - 1] : -1,
        // a reference layer is there to draw over, and is in no picture
        .shows = (flags & 1U) != 0 && (flags & 64U) == 0,
        .isGroup = kind == 1,
        .isBackground = (flags & 8U) != 0,
        .mode = known || kind != 1 ? mode : 0,
        .opacity = known ? (f32)opacity / 255.0f : 1.0f,
        .tileset = kind == 2 ? AsepriteU32(reader) : 0,
    };
    file->parents[level] = (i32)arrlen(file->layers);
    arrput(file->layers, layer);
}

/// @brief Finds the cel of a layer in a frame that is read.
/// @return The cel, or nullptr if the layer has none there.
static const AsepriteCel *AsepriteFindCel(const AsepriteFile *file, i32 frame, i32 layer)
{
    usz from = frame < (i32)arrlen(file->firstCels) ? file->firstCels[frame] : arrlenu(file->cels);

    for (usz i = from; i < arrlenu(file->cels) && file->cels[i].frame == frame; i++)
    {
        if (file->cels[i].layer == layer)
        {
            return &file->cels[i];
        }
    }

    return nullptr;
}

static void AsepriteReadCel(AsepriteFile *file, AsepriteReader *reader, i32 frame)
{
    AsepriteCel cel = {.frame = frame, .layer = (i32)AsepriteU16(reader)};
    cel.x = AsepriteI16(reader);
    cel.y = AsepriteI16(reader);
    cel.opacity = (f32)AsepriteU8(reader) / 255.0f;
    cel.kind = (AsepriteCelKind)AsepriteU16(reader);
    cel.z = AsepriteI16(reader);
    (void)AsepriteSkip(reader, 5);

    if (cel.layer >= arrlen(file->layers) || cel.kind > AsepriteCelKind_Tiles)
    {
        return;
    }

    if (cel.kind == AsepriteCelKind_Linked)
    {
        const AsepriteCel *from = AsepriteFindCel(file, (i32)AsepriteU16(reader), cel.layer);

        if (from == nullptr)
        {
            return;
        }

        cel.kind = from->kind;
        cel.width = from->width;
        cel.height = from->height;
        cel.pixels = from->pixels;
        SDL_memcpy(cel.masks, from->masks, sizeof(cel.masks));
    }
    else
    {
        cel.width = (i32)AsepriteU16(reader);
        cel.height = (i32)AsepriteU16(reader);

        if (cel.kind == AsepriteCelKind_Tiles)
        {
            (void)AsepriteU16(reader);

            for (usz i = 0; i < SDL_arraysize(cel.masks); i++)
            {
                cel.masks[i] = AsepriteU32(reader);
            }

            (void)AsepriteSkip(reader, 10);
        }

        cel.pixels = AsepriteTakeBlock(file, reader, (usz)cel.width, (usz)cel.height, cel.kind == AsepriteCelKind_Tiles ? 4 : (usz)file->depth, cel.kind != AsepriteCelKind_Raw);
    }

    if (cel.pixels != nullptr)
    {
        arrput(file->cels, cel);
    }
}

static void AsepriteReadTileset(AsepriteFile *file, AsepriteReader *reader)
{
    AsepriteTileset set = {.id = AsepriteU32(reader)};
    u32 flags = AsepriteU32(reader);
    set.count = AsepriteU32(reader);
    set.width = (i32)AsepriteU16(reader);
    set.height = (i32)AsepriteU16(reader);
    (void)AsepriteSkip(reader, 16);
    AsepriteSkipText(reader);
    (void)AsepriteSkip(reader, (flags & 1U) != 0 ? 8 : 0);

    // the tiles of another file are not looked for
    if ((flags & 2U) == 0 || set.count > (u32)SDL_MAX_SINT32 / (u32)SDL_max(set.height, 1))
    {
        return;
    }

    (void)AsepriteU32(reader);
    set.pixels = AsepriteTakeBlock(file, reader, (usz)set.width, (usz)set.height * set.count, (usz)file->depth, true);

    if (set.pixels != nullptr)
    {
        arrput(file->tilesets, set);
    }
}

static void AsepriteReadChunk(AsepriteFile *file, AsepriteReader *reader, u32 kind, i32 frame)
{
    switch (kind)
    {
    case AsepriteChunk_OldPalette:
    case AsepriteChunk_OlderPalette:
        // newer files hold it too, beside the new one
        if (!file->newPalette)
        {
            AsepriteReadOldPalette(file, reader, kind == AsepriteChunk_OldPalette ? 1 : 4);
        }

        break;
    case AsepriteChunk_Palette:
        AsepriteReadPalette(file, reader);
        break;
    case AsepriteChunk_Layer:
        AsepriteReadLayer(file, reader);
        break;
    case AsepriteChunk_Cel:
        AsepriteReadCel(file, reader, frame);
        break;
    case AsepriteChunk_Tileset:
        AsepriteReadTileset(file, reader);
        break;
    default:
        break;
    }
}

/// @brief Reads a frame's chunks.
/// @param retDelay The frame's time in milliseconds.
/// @return Whether it is whole.
static bool AsepriteReadFrame(AsepriteFile *file, AsepriteReader *reader, i32 frame, i32 *retDelay)
{
    usz start = reader->at;
    usz size = AsepriteU32(reader);
    bool isFrame = AsepriteU16(reader) == 0xF1FA;
    u32 oldCount = AsepriteU16(reader);
    *retDelay = (i32)AsepriteU16(reader);
    (void)AsepriteU16(reader);
    u32 count = AsepriteU32(reader);

    if (reader->failed || !isFrame || size < ASEPRITE_FRAME_SIZE || size > reader->size - start)
    {
        return false;
    }

    arrput(file->firstCels, arrlenu(file->cels));

    for (count = count == 0 ? oldCount : count; count > 0; count--)
    {
        AsepriteReader chunk = {.data = reader->data + reader->at, .size = ASEPRITE_CHUNK_SIZE};
        bool isThere = start + size - reader->at >= ASEPRITE_CHUNK_SIZE;
        usz length = isThere ? AsepriteU32(&chunk) : 0;

        if (length < ASEPRITE_CHUNK_SIZE || length > start + size - reader->at)
        {
            return false;
        }

        u32 kind = AsepriteU16(&chunk);
        chunk.size = length;
        AsepriteReadChunk(file, &chunk, kind, frame);

        if (chunk.failed)
        {
            return false;
        }

        reader->at += length;
    }

    reader->at = start + size;
    return true;
}

#pragma endregion Reading

#pragma region Blending

// Colours from 0 to 1, not multiplied by their alpha, as W3C's Compositing and Blending describes it: below is what is drawn, above the layer's.

static f32 AsepriteHardLight(f32 below, f32 above)
{
    f32 twice = 2.0f * above - 1.0f;
    return above <= 0.5f ? 2.0f * below * above : below + twice - below * twice;
}

static f32 AsepriteSoftLight(f32 below, f32 above)
{
    if (above <= 0.5f)
    {
        return below - (1.0f - 2.0f * above) * below * (1.0f - below);
    }

    f32 curve = below <= 0.25f ? ((16.0f * below - 12.0f) * below + 4.0f) * below : SDL_sqrtf(below);
    return below + (2.0f * above - 1.0f) * (curve - below);
}

static f32 AsepriteDodge(f32 below, f32 above)
{
    if (below <= 0.0f)
    {
        return 0.0f;
    }

    return above >= 1.0f ? 1.0f : SDL_min(1.0f, below / (1.0f - above));
}

static f32 AsepriteBurn(f32 below, f32 above)
{
    if (below >= 1.0f)
    {
        return 1.0f;
    }

    return above <= 0.0f ? 0.0f : 1.0f - SDL_min(1.0f, (1.0f - below) / above);
}

static f32 AsepriteDivide(f32 below, f32 above)
{
    if (below <= 0.0f)
    {
        return 0.0f;
    }

    return below >= above ? 1.0f : below / above;
}

/// @brief Blends one part of a colour, by the format's number of the mode.
static f32 AsepriteBlendPart(u32 mode, f32 below, f32 above)
{
    switch (mode)
    {
    case 1:
        return below * above;
    case 2:
        return below + above - below * above;
    case 3:
        return AsepriteHardLight(above, below);
    case 4:
        return SDL_min(below, above);
    case 5:
        return SDL_max(below, above);
    case 6:
        return AsepriteDodge(below, above);
    case 7:
        return AsepriteBurn(below, above);
    case 8:
        return AsepriteHardLight(below, above);
    case 9:
        return AsepriteSoftLight(below, above);
    case 10:
        return SDL_fabsf(below - above);
    case 11:
        return below + above - 2.0f * below * above;
    case 16:
        return SDL_min(1.0f, below + above);
    case 17:
        return SDL_max(0.0f, below - above);
    case 18:
        return AsepriteDivide(below, above);
    default:
        return above;
    }
}

static f32 AsepriteLightness(AsepriteColor color)
{
    return 0.3f * color.r + 0.59f * color.g + 0.11f * color.b;
}

static f32 AsepriteLeast(AsepriteColor color)
{
    return SDL_min(SDL_min(color.r, color.g), color.b);
}

static f32 AsepriteMost(AsepriteColor color)
{
    return SDL_max(SDL_max(color.r, color.g), color.b);
}

/// @brief Moves a colour's parts from a middle by a factor.
static AsepriteColor AsepriteStretch(AsepriteColor color, f32 middle, f32 factor)
{
    return (AsepriteColor){middle + (color.r - middle) * factor, middle + (color.g - middle) * factor, middle + (color.b - middle) * factor};
}

/// @brief Gives a colour a lightness, its parts brought back into 0 to 1.
static AsepriteColor AsepriteSetLightness(AsepriteColor color, f32 lightness)
{
    f32 change = lightness - AsepriteLightness(color);
    color = (AsepriteColor){color.r + change, color.g + change, color.b + change};
    f32 least = AsepriteLeast(color);
    f32 most = AsepriteMost(color);
    color = least < 0.0f ? AsepriteStretch(color, lightness, lightness / (lightness - least)) : color;
    return most > 1.0f ? AsepriteStretch(color, lightness, (1.0f - lightness) / (most - lightness)) : color;
}

/// @brief Gives a colour another's saturation.
static AsepriteColor AsepriteSetSaturation(AsepriteColor color, AsepriteColor other)
{
    f32 least = AsepriteLeast(color);
    f32 most = AsepriteMost(color);
    f32 factor = most > least ? (AsepriteMost(other) - AsepriteLeast(other)) / (most - least) : 0.0f;
    return (AsepriteColor){(color.r - least) * factor, (color.g - least) * factor, (color.b - least) * factor};
}

/// @brief Blends a colour over another, by the format's number of the mode.
static AsepriteColor AsepriteBlendColors(u32 mode, AsepriteColor below, AsepriteColor above)
{
    switch (mode)
    {
    case 12:
        return AsepriteSetLightness(AsepriteSetSaturation(above, below), AsepriteLightness(below));
    case 13:
        return AsepriteSetLightness(AsepriteSetSaturation(below, above), AsepriteLightness(below));
    case 14:
        return AsepriteSetLightness(above, AsepriteLightness(below));
    case 15:
        return AsepriteSetLightness(below, AsepriteLightness(above));
    default:
        return (AsepriteColor){AsepriteBlendPart(mode, below.r, above.r), AsepriteBlendPart(mode, below.g, above.g), AsepriteBlendPart(mode, below.b, above.b)};
    }
}

static u8 AsepriteToByte(f32 part)
{
    return (u8)(SDL_clamp(part, 0.0f, 1.0f) * 255.0f + 0.5f);
}

/// @brief Draws a pixel over one of a canvas.
/// @param into The canvas's pixel, red, green, blue and alpha.
/// @param color The pixel, as the canvas's.
static void AsepriteBlend(u8 *into, const u8 *color, f32 opacity, u32 mode)
{
    f32 alpha = (f32)color[3] / 255.0f * opacity;
    f32 under = (f32)into[3] / 255.0f;

    if (alpha <= 0.0f)
    {
        return;
    }

    if (into[3] == 0 || (alpha >= 1.0f && mode == 0))
    {
        into[0] = color[0];
        into[1] = color[1];
        into[2] = color[2];
        into[3] = AsepriteToByte(alpha);
        return;
    }

    AsepriteColor below = {(f32)into[0] / 255.0f, (f32)into[1] / 255.0f, (f32)into[2] / 255.0f};
    AsepriteColor above = {(f32)color[0] / 255.0f, (f32)color[1] / 255.0f, (f32)color[2] / 255.0f};

    // the mode shows as far as there is something below
    if (mode != 0)
    {
        AsepriteColor mixed = AsepriteBlendColors(mode, below, above);
        above = (AsepriteColor){above.r + (mixed.r - above.r) * under, above.g + (mixed.g - above.g) * under, above.b + (mixed.b - above.b) * under};
    }

    f32 over = alpha + under * (1.0f - alpha);
    f32 part = alpha / over;
    into[0] = AsepriteToByte(below.r + (above.r - below.r) * part);
    into[1] = AsepriteToByte(below.g + (above.g - below.g) * part);
    into[2] = AsepriteToByte(below.b + (above.b - below.b) * part);
    into[3] = AsepriteToByte(over);
}

#pragma endregion Blending

#pragma region Drawing

/// @brief Gives a pixel of a cel or a tile as red, green, blue and alpha.
static void AsepriteGetPixel(const AsepriteFile *file, const AsepriteLayer *layer, const u8 *pixels, usz index, u8 retColor[4])
{
    const u8 *pixel = pixels + index * (usz)file->depth;

    if (file->depth == 4)
    {
        SDL_memcpy(retColor, pixel, 4);
    }
    else if (file->depth == 2)
    {
        retColor[0] = retColor[1] = retColor[2] = pixel[0];
        retColor[3] = pixel[1];
    }
    else if (*pixel == file->clear && !layer->isBackground)
    {
        SDL_memset(retColor, 0, 4);
    }
    else
    {
        SDL_memcpy(retColor, file->palette[*pixel], 4);
    }
}

static void AsepriteDrawPixel(const AsepriteFile *file, u8 *canvas, i32 x, i32 y, const AsepriteLayer *layer, const u8 *pixels, usz index, f32 opacity)
{
    if (x < 0 || y < 0 || x >= file->width || y >= file->height)
    {
        return;
    }

    u8 color[4];
    AsepriteGetPixel(file, layer, pixels, index, color);
    AsepriteBlend(canvas + ((usz)y * (usz)file->width + (usz)x) * 4, color, opacity, layer->mode);
}

/// @brief Draws a tile of a tileset, flipped over the diagonal first, then across and down.
static void AsepriteDrawTile(const AsepriteFile *file, u8 *canvas, const AsepriteCel *cel, const AsepriteTileset *set, u32 tile, i32 left, i32 top, f32 opacity)
{
    const AsepriteLayer *layer = &file->layers[cel->layer];
    u32 id = tile & cel->masks[0];
    bool turned = (tile & cel->masks[3]) != 0 && set->width == set->height;

    // the number 0 is the empty tile
    if (id == 0 || id >= set->count)
    {
        return;
    }

    for (i32 y = 0; y < set->height; y++)
    {
        for (i32 x = 0; x < set->width; x++)
        {
            i32 across = (tile & cel->masks[1]) != 0 ? set->width - 1 - x : x;
            i32 down = (tile & cel->masks[2]) != 0 ? set->height - 1 - y : y;
            usz row = (usz)(turned ? across : down);
            usz column = (usz)(turned ? down : across);
            AsepriteDrawPixel(file, canvas, left + x, top + y, layer, set->pixels, ((usz)id * (usz)set->height + row) * (usz)set->width + column, opacity);
        }
    }
}

static void AsepriteDrawTiles(const AsepriteFile *file, u8 *canvas, const AsepriteCel *cel, f32 opacity)
{
    const AsepriteTileset *set = nullptr;

    for (usz i = 0; i < arrlenu(file->tilesets) && set == nullptr; i++)
    {
        set = file->tilesets[i].id == file->layers[cel->layer].tileset ? &file->tilesets[i] : nullptr;
    }

    for (i32 i = 0; set != nullptr && i < cel->width * cel->height; i++)
    {
        AsepriteReader reader = {.data = cel->pixels + (usz)i * 4, .size = 4};
        AsepriteDrawTile(file, canvas, cel, set, AsepriteU32(&reader), cel->x + i % cel->width * set->width, cel->y + i / cel->width * set->height, opacity);
    }
}

static void AsepriteDrawCel(const AsepriteFile *file, u8 *canvas, const AsepriteCel *cel)
{
    const AsepriteLayer *layer = &file->layers[cel->layer];
    f32 opacity = cel->opacity * layer->opacity;

    if (cel->kind == AsepriteCelKind_Tiles)
    {
        AsepriteDrawTiles(file, canvas, cel, opacity);
        return;
    }

    for (i32 y = SDL_max(0, -cel->y); y < SDL_min(cel->height, file->height - cel->y); y++)
    {
        for (i32 x = SDL_max(0, -cel->x); x < SDL_min(cel->width, file->width - cel->x); x++)
        {
            AsepriteDrawPixel(file, canvas, cel->x + x, cel->y + y, layer, cel->pixels, (usz)y * (usz)cel->width + (usz)x, opacity);
        }
    }
}

/// @brief Adds what a group draws in a frame to an stb_ds array: its cels, and those of the groups in it, except that a group with an opacity or a mode of its
/// own is one item, which is drawn alone first.
static void AsepriteAddItems(const AsepriteFile *file, i32 frame, i32 group, AsepriteItem **items)
{
    for (i32 i = group + 1; i < (i32)arrlen(file->layers); i++)
    {
        const AsepriteLayer *layer = &file->layers[i];

        if (layer->parent != group || !layer->shows)
        {
            continue;
        }

        if (layer->isGroup && layer->opacity >= 1.0f && layer->mode == 0)
        {
            AsepriteAddItems(file, frame, i, items);
            continue;
        }

        const AsepriteCel *cel = layer->isGroup ? nullptr : AsepriteFindCel(file, frame, i);

        if (layer->isGroup || cel != nullptr)
        {
            i32 z = cel == nullptr ? 0 : cel->z;
            AsepriteItem item = {.layer = i, .cel = cel, .order = i + z, .z = z};
            arrput(*items, item);
        }
    }
}

static int AsepriteCompareItems(const void *firstItem, const void *secondItem)
{
    const AsepriteItem *first = firstItem;
    const AsepriteItem *second = secondItem;
    return first->order != second->order ? first->order - second->order : first->z - second->z;
}

/// @brief Draws a group's cels of a frame, or all the layers' of group -1.
/// @return Whether there was the memory.
static bool AsepriteDrawGroup(const AsepriteFile *file, u8 *canvas, i32 frame, i32 group)
{
    usz size = (usz)file->width * (usz)file->height * 4;
    bool drawn = true;
    AsepriteItem *items = nullptr;
    AsepriteAddItems(file, frame, group, &items);

    if (items != nullptr)
    {
        SDL_qsort(items, arrlenu(items), sizeof(AsepriteItem), AsepriteCompareItems);
    }

    for (usz i = 0; i < arrlenu(items) && drawn; i++)
    {
        const AsepriteLayer *layer = &file->layers[items[i].layer];

        if (items[i].cel != nullptr)
        {
            AsepriteDrawCel(file, canvas, items[i].cel);
            continue;
        }

        u8 *own = SDL_calloc(1, size);
        drawn = own != nullptr && AsepriteDrawGroup(file, own, frame, items[i].layer);

        for (usz offset = 0; drawn && offset < size; offset += 4)
        {
            AsepriteBlend(canvas + offset, own + offset, layer->opacity, layer->mode);
        }

        SDL_free(own);
    }

    arrfree(items);
    return drawn;
}

#pragma endregion Drawing

/// @brief Reads a file's header, whose bytes are there.
static AsepriteFile AsepriteReadHeader(AsepriteReader *reader, i32 *retFrames)
{
    AsepriteFile file = {0};
    (void)AsepriteSkip(reader, 6);
    *retFrames = (i32)AsepriteU16(reader);
    file.width = (i32)AsepriteU16(reader);
    file.height = (i32)AsepriteU16(reader);
    u32 bits = AsepriteU16(reader);
    file.depth = bits == 8 || bits == 16 || bits == 32 ? (i32)bits / 8 : 0;
    file.flags = AsepriteU32(reader);
    (void)AsepriteSkip(reader, 10);
    file.clear = (i32)AsepriteU8(reader);
    reader->at = ASEPRITE_HEADER_SIZE;
    return file;
}

/// @brief Frees what a file holds.
static void AsepriteFree(AsepriteFile *file)
{
    for (usz i = 0; i < arrlenu(file->blocks); i++)
    {
        SDL_free(file->blocks[i]);
    }

    arrfree(file->blocks);
    arrfree(file->layers);
    arrfree(file->cels);
    arrfree(file->firstCels);
    arrfree(file->tilesets);
}

#pragma endregion Source Only

bool Aseprite_Is(SHUSlice bytes)
{
    const u8 *data = bytes.data;
    return bytes.size >= ASEPRITE_HEADER_SIZE + ASEPRITE_FRAME_SIZE && data[4] == 0xE0 && data[5] == 0xA5 && data[ASEPRITE_HEADER_SIZE + 4] == 0xFA && data[ASEPRITE_HEADER_SIZE + 5] == 0xF1;
}

void Aseprite_GetSize(SHUSlice bytes, i32 *retWidth, i32 *retHeight)
{
    i32 count = 0;
    AsepriteReader reader = {.data = bytes.data, .size = bytes.size};
    AsepriteFile file = AsepriteReadHeader(&reader, &count);
    *retWidth = file.width;
    *retHeight = file.height;
}

i32 Aseprite_CountFrames(SHUSlice bytes)
{
    i32 count = 0;
    AsepriteReader reader = {.data = bytes.data, .size = bytes.size};
    AsepriteReadHeader(&reader, &count);
    return count;
}

u8 *Aseprite_Read(SHUSlice bytes, i32 most, i32 *retCount, i32 **retDelays)
{
    AsepriteReader reader = {.data = bytes.data, .size = bytes.size};
    AsepriteFile file = AsepriteReadHeader(&reader, retCount);
    *retCount = SDL_min(*retCount, most);
    usz size = (usz)file.width * (usz)file.height * 4;
    usz count = (usz)*retCount;
    bool fits = file.depth > 0 && size > 0 && count > 0 && size <= ASEPRITE_MOST_BYTES / count;
    u8 *frames = fits ? SDL_calloc(count, size) : nullptr;
    i32 *delays = frames == nullptr ? nullptr : SDL_calloc(count, sizeof(i32));
    bool read = delays != nullptr;

    // a frame is drawn before the next one is read, which may change the palette
    for (usz i = 0; i < count && read; i++)
    {
        read = AsepriteReadFrame(&file, &reader, (i32)i, &delays[i]) && AsepriteDrawGroup(&file, frames + i * size, (i32)i, -1);
    }

    AsepriteFree(&file);

    if (!read)
    {
        SDL_free(frames);
        SDL_free(delays);
        return nullptr;
    }

    if (retDelays == nullptr)
    {
        SDL_free(delays);
    }
    else
    {
        *retDelays = delays;
    }

    return frames;
}
