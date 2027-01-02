// The draw standard plugin: draws shapes, images and text into the pixels surface of another plugin's panel (DESIGN 2).
// It knows the primitives of 2D drawing; loaders, such as image, turn files into them. Its SDL and SDL_ttf are its own (DESIGN 1.5).

#include "OpenECS.h"

#include "SDL3/SDL.h"
#include "SDL3_ttf/SDL_textengine.h"
#include "SDL3_ttf/SDL_ttf.h"

#include <float.h>

#define STB_DS_IMPLEMENTATION
#include "stbDS.h"

#pragma region Source Only

/// @brief How many bytes the lines of text that were drawn last take at most, each its picture and its key, or as many as the surface they are drawn into takes, if that is more; those
/// drawn before them take as many at most.
#define DRAW_KEPT_BYTES ((usz)8 * 1024 * 1024)

/// @brief The widest line of text that is kept, in pixels. A wider one is drawn again each time, as far as it shows.
#define DRAW_KEPT_WIDTH 4096

/// @brief How many letters a kept text's key has before its words: one for what is kept of it, and two for each byte of its open font's pointer, and of its colour in as many bytes.
#define DRAW_KEY_LETTERS (1 + 4 * sizeof(uintptr_t))

/// @brief How far SDL_ttf slants an italic glyph to the right for each pixel up, its GLYPH_ITALICS as a part of 1.
#define DRAW_SLANT ((f32)0x0366A / 65536.0f)

/// @brief The number of a glyph, by its index in its font.
typedef struct DrawGlyphNumber
{
    u32 key;
    i32 value;
} DrawGlyphNumber;

/// @brief A font file opened at one size, in pixels.
typedef struct DrawFontSize
{
    i32 pixels;
    TTF_Font *font;           // or nullptr if it cannot be opened, which is tried and said once
    DrawGlyphNumber *numbers; // stb_ds map of the numbers of its glyphs that were given
} DrawFontSize;

/// @brief A font: a TrueType file, opened at each size asked for. Its handle, draw.font, lives as long as the plugin.
typedef struct DrawFont
{
    char *name;               // the name it was asked by: "ui", "mono" or a path
    char *path;               // the file
    TTF_FontStyleFlags style; // bold, italic, underline and struck, which SDL_ttf makes from the file
    DrawFontSize *sizes;      // stb_ds array of the sizes opened so far
} DrawFont;

/// @brief A picture that draw can draw: pixels in ARGB8888, not premultiplied. Its handle is draw.image.
typedef struct DrawImage
{
    SDL_Surface *surface;
    i32 version;  // grows with each change of its pixels, so a plugin that keeps a copy of them, such as a texture, knows when to copy them again
    bool nearest; // stretched, it takes the nearest pixel, sharp, in place of blending the four nearest
} DrawImage;

/// @brief The clip rectangle of a surface, in pixels.
typedef struct DrawClip
{
    const ECSSurface *surface;
    SDL_Rect rect;
} DrawClip;

/// @brief A glyph of a font at a size, for a plugin that draws glyphs itself. Its number is its place in DRAW.glyphs, from 1, which no other glyph ever has.
typedef struct DrawGlyph
{
    TTF_Font *font; // or nullptr once the font is closed
    u32 index;      // the glyph in the font
    i32 width;      // of its picture, in pixels
    i32 height;
    i32 shift;    // how far right of the place that SDL_ttf gives it its picture goes
    bool colored; // it has colours of its own, as an emoji does
} DrawGlyph;

/// @brief Where a glyph of a text goes, as draw.glyphs gives it to other plugins.
typedef struct DrawPlace
{
    i32 glyph; // its number, or 0 for a filled rectangle, such as an underline
    i32 x;     // in pixels, from the first line's top left
    i32 y;
    i32 width;
    i32 height;
    i32 colored; // 1 for a glyph with colours of its own
} DrawPlace;

/// @brief A line of text that was drawn, or a text whose glyphs were given, kept for the next time.
typedef struct DrawKeptText
{
    char *key;            // as DrawWriteTextKey writes it
    SDL_Surface *picture; // the line in its colour, or nullptr when nothing of it shows, as of spaces
    DrawPlace *places;    // stb_ds array: where the text's glyphs go
    f32 width;            // in pixels, as DrawMeasure gives it
    f32 height;           // of the text whose glyphs were given
} DrawKeptText;

/// @brief A point in pixels.
typedef struct DrawPoint
{
    f32 x;
    f32 y;
} DrawPoint;

static struct
{
    ECSPlugin plugin;
    DrawFont **fonts;          // stb_ds array of every font asked for so far
    DrawClip *clips;           // stb_ds array of the surfaces that have a clip rectangle
    DrawKeptText *texts;       // stb_ds string map of the texts drawn last
    DrawKeptText *before;      // stb_ds string map of those drawn before them
    usz textBytes;             // what the texts drawn last take
    char *textKey;             // stb_ds array: the key of the text being drawn, kept between draws
    DrawGlyph *glyphs;         // stb_ds array of the glyphs that were given, by their numbers
    SDL_Surface *glyphPicture; // the picture that draw.glyph gave last
    char *expanded;            // stb_ds array: the last text that DrawExpandTabs copied
    bool ttfStarted;
    char *fontProblem;              // why draw.monoFont last did not take a file, or nullptr
    ECSSubscription settingChanged; // hears ecs.font change, the core's setting that the "ui" font follows
} DRAW = {0};

#pragma region Pixels

/// @brief Gets the rectangle of a surface that drawing reaches: the whole surface, or its clip rectangle.
static SDL_Rect DrawBounds(const ECSSurface *surface)
{
    SDL_Rect bounds = {0, 0, surface->width, surface->height};

    for (usz i = 0; i < arrlenu(DRAW.clips); i++)
    {
        if (DRAW.clips[i].surface == surface && !SDL_GetRectIntersection(&bounds, &DRAW.clips[i].rect, &bounds))
        {
            bounds = (SDL_Rect){0};
        }
    }

    return bounds;
}

/// @brief Multiplies the two channels of a pair, bits 0 to 7 and 16 to 23, by a factor from 0 to 255, divided by 255 and rounded.
static inline u32 DrawScalePair(u32 pair, u32 factor)
{
    u32 product = pair * factor + 0x00800080u;
    return ((product + ((product >> 8u) & 0x00FF00FFu)) >> 8u) & 0x00FF00FFu;
}

/// @brief Premultiplies a colour by its alpha, as surfaces hold colours.
static inline u32 DrawPremultiply(ECSColor color)
{
    u32 alpha = color >> 24u;
    return DrawScalePair(color & 0x00FF00FFu, alpha) | (DrawScalePair(((color >> 8u) & 0xFFu) | 0x00FF0000u, alpha) << 8u);
}

/// @brief Blends a premultiplied colour over a pixel, with 255 less its alpha; two channels are blended at once.
static inline u32 DrawOver(u32 pixel, u32 source, u32 inverse)
{
    return source + (DrawScalePair(pixel & 0x00FF00FFu, inverse) | (DrawScalePair((pixel >> 8u) & 0x00FF00FFu, inverse) << 8u));
}

/// @brief Blends a colour over a pixel; surfaces hold premultiplied colours.
static void DrawBlend(u32 *pixel, ECSColor color)
{
    u32 alpha = color >> 24u;
    *pixel = alpha == 0xFF ? color : DrawOver(*pixel, DrawPremultiply(color), 255 - alpha);
}

/// @brief Blends a colour over a pixel inside the bounds, with its alpha multiplied by how much of the pixel a shape covers, from 0 to 1.
static void DrawCover(const ECSSurface *surface, SDL_Rect bounds, i32 column, i32 row, ECSColor color, f32 coverage)
{
    if (coverage <= 0.0f || column < bounds.x || column >= bounds.x + bounds.w || row < bounds.y || row >= bounds.y + bounds.h)
    {
        return;
    }

    u32 alpha = (u32)SDL_roundf((f32)(color >> 24u) * SDL_min(coverage, 1.0f));
    u32 *pixel = (u32 *)((u8 *)surface->pixels.data + (usz)row * (usz)surface->pitch) + column;
    DrawBlend(pixel, (color & 0x00FFFFFFu) | (alpha << 24u));
}

/// @brief Blends a colour over a row of pixels, from one column up to another, without it, inside the bounds.
static void DrawSpan(const ECSSurface *surface, SDL_Rect bounds, i32 row, i32 start, i32 end, ECSColor color)
{
    start = SDL_max(start, bounds.x);
    end = SDL_min(end, bounds.x + bounds.w);

    if (row < bounds.y || row >= bounds.y + bounds.h || start >= end || (color >> 24u) == 0)
    {
        return;
    }

    u32 *pixel = (u32 *)((u8 *)surface->pixels.data + (usz)row * (usz)surface->pitch);
    u32 alpha = color >> 24u;

    if (alpha == 0xFF)
    {
        for (i32 column = start; column < end; column++)
        {
            pixel[column] = color;
        }

        return;
    }

    // the colour is premultiplied once for the row
    u32 source = DrawPremultiply(color);

    for (i32 column = start; column < end; column++)
    {
        pixel[column] = DrawOver(pixel[column], source, 255 - alpha);
    }
}

/// @brief A distance from the edge of a shape to a pixel's centre, in pixels, negative inside; it gives the shape's coverage of the pixel.
typedef f32 (*DrawDistanceFunction)(const void *shape, f32 x, f32 y);

/// @brief Draws a shape with smooth edges: each pixel of a rectangle that holds it gets the part of it the shape covers, from its distance to the edge.
static void DrawSmooth(const ECSSurface *surface, SDL_Rect bounds, SDL_Rect area, DrawDistanceFunction Distance, const void *shape, ECSColor color)
{
    i32 left = SDL_max(area.x, bounds.x);
    i32 right = SDL_min(area.x + area.w, bounds.x + bounds.w);
    i32 top = SDL_max(area.y, bounds.y);
    i32 bottom = SDL_min(area.y + area.h, bounds.y + bounds.h);

    for (i32 row = top; row < bottom; row++)
    {
        for (i32 column = left; column < right; column++)
        {
            DrawCover(surface, bounds, column, row, color, 0.5f - Distance(shape, (f32)column + 0.5f, (f32)row + 0.5f));
        }
    }
}

/// @brief A rectangle with rounded corners, or a ring of one, in pixels.
typedef struct DrawRounded
{
    f32 centerX;
    f32 centerY;
    f32 halfWidth;
    f32 halfHeight;
    f32 radius;    // of the corners
    f32 thickness; // of a ring, or 0 for the whole shape
} DrawRounded;

/// @brief The distance from the whole shape's edge to a point, negative inside; on a row, it grows with the point's distance from the centre.
static f32 DrawRoundedEdge(const DrawRounded *rounded, f32 x, f32 y)
{
    // how far the point is past the straight part of each side, toward the corners
    f32 pastX = SDL_fabsf(x - rounded->centerX) - (rounded->halfWidth - rounded->radius);
    f32 pastY = SDL_fabsf(y - rounded->centerY) - (rounded->halfHeight - rounded->radius);
    f32 outside = SDL_sqrtf(SDL_max(pastX, 0.0f) * SDL_max(pastX, 0.0f) + SDL_max(pastY, 0.0f) * SDL_max(pastY, 0.0f));
    return outside + SDL_min(SDL_max(pastX, pastY), 0.0f) - rounded->radius;
}

/// @brief The distance from the shape's edge, the band from the whole shape's edge inwards by its thickness for a ring.
static f32 DrawRoundedDistance(const DrawRounded *rounded, f32 edge)
{
    return rounded->thickness > 0.0f ? SDL_fabsf(edge + rounded->thickness / 2.0f) - rounded->thickness / 2.0f : edge;
}

/// @brief Finds, on a row, the first column from one column toward another where the whole shape's edge is farther than a distance, or the
/// other column if none is. The columns go away from the centre, so the distance only grows; a binary search finds it.
static i32 DrawRoundedReach(const DrawRounded *rounded, f32 y, i32 from, i32 until, f32 limit)
{
    i32 step = until >= from ? 1 : -1;
    i32 low = 0;
    i32 high = (until - from) * step;

    while (low < high)
    {
        i32 middle = low + (high - low) / 2;

        if (DrawRoundedEdge(rounded, (f32)(from + middle * step) + 0.5f, y) > limit)
        {
            high = middle;
        }
        else
        {
            low = middle + 1;
        }
    }

    return from + low * step;
}

/// @brief Blends the pixels of a row between two columns, without the second, each by the part the shape covers, inside the bounds.
static void DrawRoundedEdges(const ECSSurface *surface, SDL_Rect bounds, const DrawRounded *rounded, i32 row, i32 start, i32 end, ECSColor color)
{
    start = SDL_max(start, bounds.x);
    end = SDL_min(end, bounds.x + bounds.w);

    f32 y = (f32)row + 0.5f;

    for (i32 column = start; column < end; column++)
    {
        DrawCover(surface, bounds, column, row, color, 0.5f - DrawRoundedDistance(rounded, DrawRoundedEdge(rounded, (f32)column + 0.5f, y)));
    }
}

/// @brief Draws one side of a row of a rounded shape, from the column at the centre outwards: a ring's hole is passed over, the part the shape
/// covers whole is a span, and only the pixels at the edges compute how much the shape covers.
static void DrawRoundedSide(const ECSSurface *surface, SDL_Rect bounds, const DrawRounded *rounded, i32 row, i32 from, i32 until, ECSColor color)
{
    if (from == until)
    {
        return;
    }

    f32 y = (f32)row + 0.5f;
    bool ring = rounded->thickness > 0.0f;
    i32 hole = ring ? DrawRoundedReach(rounded, y, from, until, -rounded->thickness - 0.5f) : from;
    i32 full = ring ? DrawRoundedReach(rounded, y, hole, until, -rounded->thickness + 0.5f) : from;
    i32 fullEnd = DrawRoundedReach(rounded, y, full, until, -0.5f);
    i32 end = DrawRoundedReach(rounded, y, fullEnd, until, 0.5f);

    // spans run left to right, so the side to the left swaps its ends
    if (until >= from)
    {
        DrawRoundedEdges(surface, bounds, rounded, row, hole, full, color);
        DrawSpan(surface, bounds, row, full, fullEnd, color);
        DrawRoundedEdges(surface, bounds, rounded, row, fullEnd, end, color);
    }
    else
    {
        DrawRoundedEdges(surface, bounds, rounded, row, full + 1, hole + 1, color);
        DrawSpan(surface, bounds, row, fullEnd + 1, full + 1, color);
        DrawRoundedEdges(surface, bounds, rounded, row, end + 1, fullEnd + 1, color);
    }
}

/// @brief A line of a thickness between two points, with flat ends, in pixels.
typedef struct DrawStroke
{
    DrawPoint start;
    DrawPoint end;
    f32 halfThickness;
} DrawStroke;

static f32 DrawStrokeDistance(const void *shape, f32 x, f32 y)
{
    const DrawStroke *stroke = shape;
    f32 directionX = stroke->end.x - stroke->start.x;
    f32 directionY = stroke->end.y - stroke->start.y;
    f32 length = SDL_sqrtf(directionX * directionX + directionY * directionY);
    f32 along = ((x - stroke->start.x) * directionX + (y - stroke->start.y) * directionY) / length;
    f32 across = SDL_fabsf((x - stroke->start.x) * directionY - (y - stroke->start.y) * directionX) / length;

    // the distance to the band across the line, and to the band along it, whichever is farther
    return SDL_max(across - stroke->halfThickness, SDL_fabsf(along - length / 2.0f) - length / 2.0f);
}

/// @brief Fills a rectangle in pixels.
static void DrawRect(const ECSSurface *surface, SDL_Rect bounds, SDL_Rect rect, ECSColor color)
{
    for (i32 row = rect.y; row < rect.y + rect.h; row++)
    {
        DrawSpan(surface, bounds, row, rect.x, rect.x + rect.w, color);
    }
}

/// @brief Fills a triangle in pixels: each pixel whose centre is inside it.
static void DrawTriangle(const ECSSurface *surface, SDL_Rect bounds, DrawPoint pointA, DrawPoint pointB, DrawPoint pointC, ECSColor color)
{
    f32 top = SDL_min(pointA.y, SDL_min(pointB.y, pointC.y));
    f32 bottom = SDL_max(pointA.y, SDL_max(pointB.y, pointC.y));
    i32 first = SDL_max(bounds.y, (i32)SDL_ceilf(top - 0.5f));
    i32 last = SDL_min(bounds.y + bounds.h, (i32)SDL_ceilf(bottom - 0.5f));
    const DrawPoint edges[3][2] = {{pointA, pointB}, {pointB, pointC}, {pointC, pointA}};

    // each row is crossed by two edges; the span between them is filled
    for (i32 row = first; row < last; row++)
    {
        f32 y = (f32)row + 0.5f;
        f32 left = FLT_MAX;
        f32 right = -FLT_MAX;

        for (usz i = 0; i < 3; i++)
        {
            DrawPoint start = edges[i][0];
            DrawPoint end = edges[i][1];

            if ((start.y <= y && end.y > y) || (end.y <= y && start.y > y))
            {
                f32 x = start.x + (y - start.y) * (end.x - start.x) / (end.y - start.y);
                left = SDL_min(left, x);
                right = SDL_max(right, x);
            }
        }

        if (left <= right)
        {
            DrawSpan(surface, bounds, row, (i32)SDL_ceilf(left - 0.5f), (i32)SDL_ceilf(right - 0.5f), color);
        }
    }
}

/// @brief Draws a line in pixels, with smooth edges.
static void DrawSegment(const ECSSurface *surface, SDL_Rect bounds, DrawPoint start, DrawPoint end, f32 thickness, ECSColor color)
{
    if (start.x == end.x && start.y == end.y)
    {
        return;
    }

    // the line is at least a pixel thick, so a thin line never disappears
    DrawStroke stroke = {start, end, SDL_max(thickness, 1.0f) / 2.0f};
    f32 reach = stroke.halfThickness + 1.0f;
    SDL_Rect area = {(i32)SDL_floorf(SDL_min(start.x, end.x) - reach), (i32)SDL_floorf(SDL_min(start.y, end.y) - reach), 0, 0};
    area.w = (i32)SDL_ceilf(SDL_max(start.x, end.x) + reach) - area.x;
    area.h = (i32)SDL_ceilf(SDL_max(start.y, end.y) + reach) - area.y;
    DrawSmooth(surface, bounds, area, DrawStrokeDistance, &stroke, color);
}

/// @brief Draws a rectangle with rounded corners in pixels, or a ring of one, with smooth edges.
static void DrawRoundedPixels(const ECSSurface *surface, SDL_Rect bounds, f32 x, f32 y, f32 width, f32 height, f32 radius, f32 thickness, ECSColor color)
{
    if (width <= 0.0f || height <= 0.0f)
    {
        return;
    }

    DrawRounded shape = {x + width / 2.0f, y + height / 2.0f, width / 2.0f, height / 2.0f, SDL_clamp(radius, 0.0f, SDL_min(width, height) / 2.0f), thickness};
    i32 left = (i32)SDL_floorf(x) - 1;
    i32 right = (i32)SDL_ceilf(x + width) + 1;
    i32 top = SDL_max((i32)SDL_floorf(y) - 1, bounds.y);
    i32 bottom = SDL_min((i32)SDL_ceilf(y + height) + 1, bounds.y + bounds.h);
    i32 center = SDL_clamp((i32)SDL_floorf(shape.centerX), left, right);

    // the columns from the centre's outwards, on each side, reach farther from the centre one after another
    for (i32 row = top; row < bottom; row++)
    {
        DrawRoundedSide(surface, bounds, &shape, row, center, right, color);
        DrawRoundedSide(surface, bounds, &shape, row, center - 1, left - 1, color);
    }
}

/// @brief Turns a rectangle in layout units into pixels.
static SDL_Rect DrawToPixels(f32 scale, f32 x, f32 y, f32 width, f32 height)
{
    return (SDL_Rect){(int)SDL_roundf(x * scale), (int)SDL_roundf(y * scale), (int)SDL_roundf(width * scale), (int)SDL_roundf(height * scale)};
}

/// @brief Checks that draw can draw into a surface.
static bool DrawCanDraw(const ECSSurface *surface)
{
    return ECS_Check(DRAW.plugin, surface->type == ECSSurfaceType_Pixels, "draw draws only into pixels surfaces.");
}

#pragma endregion Pixels

#pragma region Shapes

static void DrawFill(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, ECSColor color)
{
    if (DrawCanDraw(surface))
    {
        DrawRect(surface, DrawBounds(surface), DrawToPixels(surface->scale, x, y, width, height), color);
    }
}

static void DrawOutline(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, f32 thickness, ECSColor color)
{
    if (!DrawCanDraw(surface))
    {
        return;
    }

    SDL_Rect bounds = DrawBounds(surface);
    SDL_Rect rect = DrawToPixels(surface->scale, x, y, width, height);
    int edge = SDL_max(1, (int)SDL_roundf(thickness * surface->scale));
    edge = SDL_min(edge, SDL_min(rect.w, rect.h) / 2 + 1);

    DrawRect(surface, bounds, (SDL_Rect){rect.x, rect.y, rect.w, edge}, color);
    DrawRect(surface, bounds, (SDL_Rect){rect.x, rect.y + rect.h - edge, rect.w, edge}, color);
    DrawRect(surface, bounds, (SDL_Rect){rect.x, rect.y + edge, edge, rect.h - 2 * edge}, color);
    DrawRect(surface, bounds, (SDL_Rect){rect.x + rect.w - edge, rect.y + edge, edge, rect.h - 2 * edge}, color);
}

// the pixels keep their colours; the part of the rectangle that nothing moves into keeps the ones it had
static void DrawMove(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, f32 byX, f32 byY)
{
    if (!DrawCanDraw(surface))
    {
        return;
    }

    SDL_Rect bounds = DrawBounds(surface);
    SDL_Rect rect = DrawToPixels(surface->scale, x, y, width, height);
    i32 moveX = (i32)SDL_roundf(byX * surface->scale);
    i32 moveY = (i32)SDL_roundf(byY * surface->scale);
    SDL_Rect target = {0};

    // the pixels land where the rectangle, moved, is still inside it; they come from there moved back, which is inside it too
    if (!SDL_GetRectIntersection(&rect, &bounds, &rect))
    {
        return;
    }

    SDL_Rect moved = {rect.x + moveX, rect.y + moveY, rect.w, rect.h};

    if (!SDL_GetRectIntersection(&moved, &rect, &target))
    {
        return;
    }

    // rows go against the move, so a row is read before a row moves over it
    u8 *pixels = surface->pixels.data;
    usz rowBytes = (usz)target.w * sizeof(u32);

    for (i32 i = 0; i < target.h; i++)
    {
        i32 row = moveY > 0 ? target.y + target.h - 1 - i : target.y + i;
        u8 *destination = pixels + (usz)row * (usz)surface->pitch + (usz)target.x * sizeof(u32);
        const u8 *source = pixels + (usz)(row - moveY) * (usz)surface->pitch + (usz)(target.x - moveX) * sizeof(u32);
        SDL_memmove(destination, source, rowBytes);
    }
}

static void DrawLine(ECSSurface *surface, f32 startX, f32 startY, f32 endX, f32 endY, f32 thickness, ECSColor color)
{
    if (DrawCanDraw(surface))
    {
        f32 scale = surface->scale;
        DrawSegment(surface, DrawBounds(surface), (DrawPoint){startX * scale, startY * scale}, (DrawPoint){endX * scale, endY * scale}, thickness * scale, color);
    }
}

// a circle is a square whose corners are rounded by half its size
static void DrawCircle(ECSSurface *surface, f32 x, f32 y, f32 radius, f32 thickness, ECSColor color)
{
    if (DrawCanDraw(surface))
    {
        f32 scale = surface->scale;
        f32 pixelRadius = radius * scale;
        DrawRoundedPixels(surface, DrawBounds(surface), x * scale - pixelRadius, y * scale - pixelRadius, 2.0f * pixelRadius, 2.0f * pixelRadius, pixelRadius, thickness > 0.0f ? SDL_max(thickness * scale, 1.0f) : 0.0f, color);
    }
}

static void DrawRoundedFill(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, f32 radius, ECSColor color)
{
    if (DrawCanDraw(surface))
    {
        f32 scale = surface->scale;
        DrawRoundedPixels(surface, DrawBounds(surface), x * scale, y * scale, width * scale, height * scale, radius * scale, 0.0f, color);
    }
}

static void DrawRoundedOutline(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, f32 radius, f32 thickness, ECSColor color)
{
    if (DrawCanDraw(surface))
    {
        f32 scale = surface->scale;
        DrawRoundedPixels(surface, DrawBounds(surface), x * scale, y * scale, width * scale, height * scale, radius * scale, SDL_max(thickness * scale, 1.0f), color);
    }
}

/// @brief Reads a point of a buffer of floats, x and y pairs in layout units, as pixels.
static DrawPoint DrawPointAt(SHUSlice points, usz index, f32 scale)
{
    const f32 *values = points.data;
    return (DrawPoint){values[2 * index] * scale, values[2 * index + 1] * scale};
}

static void DrawTriangles(ECSSurface *surface, SHUSlice points, SHUSlice indices, ECSColor color)
{
    if (!DrawCanDraw(surface))
    {
        return;
    }

    SDL_Rect bounds = DrawBounds(surface);
    usz pointCount = points.size / (2 * sizeof(f32));
    usz indexCount = indices.size / sizeof(u32);
    const u32 *index = indices.data;

    // without indices, the points go in threes
    usz count = indexCount > 0 ? indexCount / 3 : pointCount / 3;

    for (usz i = 0; i < count; i++)
    {
        usz first = indexCount > 0 ? index[3 * i] : 3 * i;
        usz second = indexCount > 0 ? index[3 * i + 1] : 3 * i + 1;
        usz third = indexCount > 0 ? index[3 * i + 2] : 3 * i + 2;

        if (first < pointCount && second < pointCount && third < pointCount)
        {
            DrawTriangle(surface, bounds, DrawPointAt(points, first, surface->scale), DrawPointAt(points, second, surface->scale), DrawPointAt(points, third, surface->scale), color);
        }
    }
}

static void DrawLines(ECSSurface *surface, SHUSlice points, SHUSlice indices, f32 thickness, ECSColor color)
{
    if (!DrawCanDraw(surface))
    {
        return;
    }

    SDL_Rect bounds = DrawBounds(surface);
    usz pointCount = points.size / (2 * sizeof(f32));
    usz indexCount = indices.size / sizeof(u32);
    const u32 *index = indices.data;

    // without indices, one line goes through the points in order
    usz count = indexCount > 0 ? indexCount / 2 : (pointCount > 0 ? pointCount - 1 : 0);

    for (usz i = 0; i < count; i++)
    {
        usz start = indexCount > 0 ? index[2 * i] : i;
        usz end = indexCount > 0 ? index[2 * i + 1] : i + 1;

        if (start < pointCount && end < pointCount)
        {
            DrawSegment(surface, bounds, DrawPointAt(points, start, surface->scale), DrawPointAt(points, end, surface->scale), thickness * surface->scale, color);
        }
    }
}

#pragma endregion Shapes

#pragma region Images

/// @brief The colour of an image between its pixels, from the four nearest, each counted by its alpha so that transparent pixels do not darken the edges.
/// @param imageX, imageY A point in the image's pixels, whose centres are at whole numbers; outside the image, the nearest edge pixel counts.
static ECSColor DrawSample(const SDL_Surface *image, f32 imageX, f32 imageY)
{
    i32 left = (i32)SDL_floorf(imageX);
    i32 top = (i32)SDL_floorf(imageY);
    f32 across = imageX - (f32)left;
    f32 down = imageY - (f32)top;
    f32 sums[4] = {0}; // blue, green and red, each multiplied by alpha, then alpha

    for (u32 corner = 0; corner < 4; corner++)
    {
        i32 right = (i32)(corner & 1u);
        i32 below = (i32)(corner >> 1u);
        i32 column = SDL_clamp(left + right, 0, image->w - 1);
        i32 row = SDL_clamp(top + below, 0, image->h - 1);
        f32 weight = (right != 0 ? across : 1.0f - across) * (below != 0 ? down : 1.0f - down);
        u32 pixel = ((const u32 *)((const u8 *)image->pixels + (usz)row * (usz)image->pitch))[column];
        f32 alpha = (f32)(pixel >> 24u) * weight;

        for (u32 channel = 0; channel < 3; channel++)
        {
            sums[channel] += (f32)((pixel >> (channel * 8u)) & 0xFFu) * alpha;
        }

        sums[3] += alpha;
    }

    ECSColor color = (u32)SDL_roundf(sums[3]) << 24u;

    for (u32 channel = 0; sums[3] > 0.0f && channel < 3; channel++)
    {
        color |= (u32)SDL_roundf(sums[channel] / sums[3]) << (channel * 8);
    }

    return color;
}

/// @brief Multiplies each channel of a colour by the same channel of another.
static ECSColor DrawMultiply(ECSColor color, ECSColor factor)
{
    ECSColor product = 0;

    for (u32 shift = 0; shift < 32; shift += 8)
    {
        product |= (((color >> shift) & 0xFFu) * ((factor >> shift) & 0xFFu) / 255) << shift;
    }

    return product;
}

static void DrawImageTransformed(ECSSurface *surface, void *imageHandle, f32 x, f32 y, f32 width, f32 height, f32 angle, ECSColor color)
{
    DrawImage *image = imageHandle;

    if (!DrawCanDraw(surface) || width <= 0.0f || height <= 0.0f)
    {
        return;
    }

    // the rectangle in pixels, turned around its centre; a positive angle turns it clockwise on the screen
    f32 scale = surface->scale;
    f32 pixelWidth = width * scale;
    f32 pixelHeight = height * scale;
    f32 centreX = (x + width / 2.0f) * scale;
    f32 centreY = (y + height / 2.0f) * scale;
    f32 cosine = SDL_cosf(angle * SDL_PI_F / 180.0f);
    f32 sine = SDL_sinf(angle * SDL_PI_F / 180.0f);
    f32 reachX = (SDL_fabsf(pixelWidth * cosine) + SDL_fabsf(pixelHeight * sine)) / 2.0f;
    f32 reachY = (SDL_fabsf(pixelWidth * sine) + SDL_fabsf(pixelHeight * cosine)) / 2.0f;
    SDL_Rect area = {(i32)SDL_floorf(centreX - reachX), (i32)SDL_floorf(centreY - reachY), 0, 0};
    area.w = (i32)SDL_ceilf(centreX + reachX) - area.x;
    area.h = (i32)SDL_ceilf(centreY + reachY) - area.y;
    SDL_Rect bounds = DrawBounds(surface);

    if (!SDL_GetRectIntersection(&area, &bounds, &area))
    {
        return;
    }

    for (i32 row = area.y; row < area.y + area.h; row++)
    {
        for (i32 column = area.x; column < area.x + area.w; column++)
        {
            // the pixel's centre, turned back into the rectangle, from its top left
            f32 fromCentreX = (f32)column + 0.5f - centreX;
            f32 fromCentreY = (f32)row + 0.5f - centreY;
            f32 inX = fromCentreX * cosine + fromCentreY * sine + pixelWidth / 2.0f;
            f32 inY = -fromCentreX * sine + fromCentreY * cosine + pixelHeight / 2.0f;

            // a pixel at the rectangle's edge is covered in part, so the edges are smooth
            f32 coverage = SDL_min(SDL_min(inX, pixelWidth - inX), SDL_min(inY, pixelHeight - inY)) + 0.5f;

            if (coverage > 0.0f)
            {
                f32 imageX = inX / pixelWidth * (f32)image->surface->w - 0.5f;
                f32 imageY = inY / pixelHeight * (f32)image->surface->h - 0.5f;
                // at a pixel's centre, no other pixel is blended in
                ECSColor sample = DrawSample(image->surface, image->nearest ? SDL_roundf(imageX) : imageX, image->nearest ? SDL_roundf(imageY) : imageY);
                DrawCover(surface, bounds, column, row, DrawMultiply(sample, color), coverage);
            }
        }
    }
}

/// @brief Frees an image; the Destroy function of the handle type draw.image.
static void DrawImageDestroy(void *object)
{
    DrawImage *image = object;
    SDL_DestroySurface(image->surface);
    SDL_free(image);
}

static void *DrawNewImage(i32 width, i32 height, SHUSlice pixels, const char **retError)
{
    *retError = nullptr;

    if (!ECS_Check(DRAW.plugin, width > 0 && height > 0 && (pixels.size == 0 || pixels.size == (usz)width * (usz)height * sizeof(u32)),
                   "An image of %d by %d pixels needs %lld bytes of pixels, or none.", width, height, (long long)width * (long long)height * 4))
    {
        return nullptr;
    }

    DrawImage *image = SDL_calloc(1, sizeof(DrawImage));
    SDL_Surface *surface = image == nullptr ? nullptr : SDL_CreateSurface(width, height, SDL_PIXELFORMAT_ARGB8888);

    if (surface == nullptr)
    {
        SDL_free(image);
        ECS_Fail(DRAW.plugin, retError, "An image of %d by %d pixels cannot be made: %s", width, height, image == nullptr ? "out of memory" : SDL_GetError());
        return nullptr;
    }

    image->surface = surface;

    // a missing buffer gives a transparent image
    for (i32 row = 0; row < height && pixels.size != 0; row++)
    {
        SDL_memcpy((u8 *)image->surface->pixels + (usz)row * (usz)image->surface->pitch, (const u8 *)pixels.data + (usz)row * (usz)width * sizeof(u32), (usz)width * sizeof(u32));
    }

    SDL_SetSurfaceBlendMode(image->surface, SDL_BLENDMODE_BLEND);
    return image;
}

static void DrawSetImagePixels(void *imageHandle, SHUSlice pixels)
{
    DrawImage *image = imageHandle;
    SDL_Surface *surface = image->surface;

    if (!ECS_Check(DRAW.plugin, pixels.size == (usz)surface->w * (usz)surface->h * sizeof(u32), "An image of %d by %d pixels gets %lld bytes of pixels, not %llu.", surface->w, surface->h,
                   (long long)surface->w * (long long)surface->h * 4, (unsigned long long)pixels.size))
    {
        return;
    }

    for (i32 row = 0; row < surface->h; row++)
    {
        SDL_memcpy((u8 *)surface->pixels + (usz)row * (usz)surface->pitch, (const u8 *)pixels.data + (usz)row * (usz)surface->w * sizeof(u32), (usz)surface->w * sizeof(u32));
    }

    // it goes round to 0 after the largest int, which no plugin reaches
    image->version = image->version == SDL_MAX_SINT32 ? 0 : image->version + 1;
}

static i32 DrawImageVersion(void *imageHandle)
{
    const DrawImage *image = imageHandle;
    return image->version;
}

static void DrawSetImageFilter(void *imageHandle, const char *filter)
{
    DrawImage *image = imageHandle;
    bool nearest = SDL_strcmp(filter, "nearest") == 0;

    if (ECS_Check(DRAW.plugin, nearest || SDL_strcmp(filter, "linear") == 0, "An image's filter is \"linear\" or \"nearest\", not \"%s\".", filter))
    {
        image->nearest = nearest;
    }
}

static const char *DrawImageFilter(void *imageHandle)
{
    const DrawImage *image = imageHandle;
    return image->nearest ? "nearest" : "linear";
}

static void DrawImageSize(void *imageHandle, i32 *retWidth, i32 *retHeight)
{
    DrawImage *image = imageHandle;

    *retWidth = image->surface->w;
    *retHeight = image->surface->h;
}

static ECSColor DrawImagePixel(void *imageHandle, i32 x, i32 y)
{
    DrawImage *image = imageHandle;

    if (x < 0 || y < 0 || x >= image->surface->w || y >= image->surface->h)
    {
        return 0;
    }

    return ((const u32 *)((const u8 *)image->surface->pixels + (usz)y * (usz)image->surface->pitch))[x];
}

static SHUSlice DrawImagePixels(void *imageHandle)
{
    DrawImage *image = imageHandle;

    // a surface of four bytes a pixel has no padding after its rows, so its pixels are row after row
    assert(image->surface->pitch == image->surface->w * (i32)sizeof(u32));
    return cs(image->surface->pixels, (usz)image->surface->pitch * (usz)image->surface->h);
}

static void DrawFreeImage(void *image)
{
    ECSHandle_Free(DRAW.plugin, "image", image);
}

/// @brief Wraps a surface's pixels in an SDL surface, clipped to what drawing reaches, for SDL and SDL_ttf to draw into. Free it with SDL_DestroySurface.
/// @return The SDL surface, or nullptr if draw cannot draw into the surface.
static SDL_Surface *DrawWrapSurface(const ECSSurface *surface)
{
    SDL_Surface *target = DrawCanDraw(surface) ? SDL_CreateSurfaceFrom(surface->width, surface->height, SDL_PIXELFORMAT_ARGB8888, surface->pixels.data, surface->pitch) : nullptr;

    if (target != nullptr)
    {
        SDL_Rect bounds = DrawBounds(surface);
        SDL_SetSurfaceClipRect(target, &bounds);
    }

    return target;
}

static void DrawDrawImage(ECSSurface *surface, void *imageHandle, f32 x, f32 y, f32 width, f32 height)
{
    DrawImage *image = imageHandle;

    SDL_Surface *target = DrawWrapSurface(surface);

    if (target == nullptr)
    {
        return;
    }

    SDL_Rect rect = DrawToPixels(surface->scale, x, y, width, height);
    SDL_BlitSurfaceScaled(image->surface, nullptr, target, &rect, image->nearest ? SDL_SCALEMODE_NEAREST : SDL_SCALEMODE_LINEAR);
    SDL_DestroySurface(target);
}

#pragma endregion Images

#pragma region Text

/// @brief Finds a font file, whose relative path starts at the executable's folder.
/// @return The full path, to free with ECSPath_Free, or nullptr if no font can be opened there; SDL_GetError says why.
static char *DrawFindFontFile(const char *file)
{
    char *path = nullptr;
    TTF_Font *font = ECSPath_GetFull(&path, file) ? nullptr : TTF_OpenFont(path, 1.0f);

    if (font == nullptr)
    {
        ECSPath_Free(path);
        return nullptr;
    }

    TTF_CloseFont(font);
    return path;
}

/// @brief The Check function of draw.monoFont: a file that is gone or is no font leaves the setting as it was.
static bool DrawCheckFont(const ECSValue *value, void *data, const char **retWhy)
{
    (void)data;
    const char *file = ECSValue_GetString(value, "");
    char *path = DrawFindFontFile(file);
    bool taken = path != nullptr;

    if (!taken)
    {
        bool there = !ECSPath_GetFull(&path, file) && SDL_GetPathInfo(path, nullptr);
        SDL_free(DRAW.fontProblem);
        DRAW.fontProblem = nullptr;
        (void)SDL_asprintf(&DRAW.fontProblem, there ? "'%s' is no font" : "'%s' is not there", file);
        *retWhy = DRAW.fontProblem;
    }

    ECSPath_Free(path);
    return taken;
}

/// @brief Finds the file of a font name: "ui" is the core's font, "mono" the setting draw.monoFont, and anything else a path. When a setting's font went away since it was checked, its default
/// takes the place.
/// @return The path, to free with ECSPath_Free, or nullptr if no font can be opened there; SDL_GetError says why.
static char *DrawFontPath(const char *name)
{
    bool mono = SDL_strcmp(name, "mono") == 0;
    const char *setting = mono ? "draw.monoFont" : SDL_strcmp(name, "ui") == 0 ? "ecs.font"
                                                                               : nullptr;
    const char *file = setting == nullptr ? name : ECSValue_GetString(ECSSetting_Get(setting), "");
    char *path = DrawFindFontFile(file);

    if (path != nullptr || setting == nullptr)
    {
        return path;
    }

    ECS_LogWarn(DRAW.plugin, "Cannot open the font '%s' of the setting '%s': %s; the default font is used.", file, setting, SDL_GetError());
    ECSValue *explanation = nullptr;

    if (!ECSValue_Create(&explanation) && !ECSSetting_Explain(setting, explanation))
    {
        path = DrawFindFontFile(ECSValue_GetString(ECSValue_GetTableField(explanation, "default"), ""));
    }

    ECSValue_Destroy(&explanation);
    return path;
}

/// @brief Frees a map of kept texts.
static void DrawFreeTexts(DrawKeptText **texts)
{
    for (i64 i = 0; i < shlen(*texts); i++)
    {
        SDL_DestroySurface((*texts)[i].picture);
        arrfree((*texts)[i].places);
    }

    shfree(*texts);
}

/// @brief Closes the sizes a font has open, such as when its file changes, and forgets every kept text, as the font may have drawn it. The numbers of its glyphs are not used again.
static void DrawCloseSizes(DrawFont *font)
{
    DrawFreeTexts(&DRAW.texts);
    DrawFreeTexts(&DRAW.before);
    DRAW.textBytes = 0;

    for (usz i = 0; i < arrlenu(font->sizes); i++)
    {
        for (usz j = 0; j < hmlenu(font->sizes[i].numbers); j++)
        {
            DRAW.glyphs[font->sizes[i].numbers[j].value - 1].font = nullptr;
        }

        hmfree(font->sizes[i].numbers);
        TTF_CloseFont(font->sizes[i].font);
    }

    arrfree(font->sizes);
}

/// @brief Reads a style's words, separated by spaces: bold, italic, underline and strike.
/// @return false if a word is not one of them.
static bool DrawReadStyle(const char *text, TTF_FontStyleFlags *retStyle)
{
    static const struct
    {
        const char *word;
        TTF_FontStyleFlags flag;
    } WORDS[] = {{"bold", TTF_STYLE_BOLD}, {"italic", TTF_STYLE_ITALIC}, {"underline", TTF_STYLE_UNDERLINE}, {"strike", TTF_STYLE_STRIKETHROUGH}};

    *retStyle = TTF_STYLE_NORMAL;

    while (*text != '\0')
    {
        const char *space = SDL_strchr(text, ' ');
        usz length = space == nullptr ? SDL_strlen(text) : (usz)(space - text);
        bool known = length == 0;

        for (usz i = 0; i < SDL_arraysize(WORDS) && !known; i++)
        {
            if (SDL_strlen(WORDS[i].word) == length && SDL_strncmp(WORDS[i].word, text, length) == 0)
            {
                *retStyle |= WORDS[i].flag;
                known = true;
            }
        }

        if (!known)
        {
            return false;
        }

        text += length + (text[length] == ' ' ? 1 : 0);
    }

    return true;
}

/// @brief Finds the font of a name in a style, and adds it the first time it is asked for.
/// @return The font, or nullptr if its file cannot be opened, or if out of memory; SDL_GetError says why.
static DrawFont *DrawFindOrAddStyledFont(const char *name, TTF_FontStyleFlags style)
{
    for (usz i = 0; i < arrlenu(DRAW.fonts); i++)
    {
        if (DRAW.fonts[i]->style == style && SDL_strcmp(DRAW.fonts[i]->name, name) == 0)
        {
            return DRAW.fonts[i];
        }
    }

    DrawFont *font = SDL_calloc(1, sizeof(DrawFont));

    if (font == nullptr)
    {
        return nullptr;
    }

    font->style = style;
    font->name = SDL_strdup(name);
    font->path = DrawFontPath(name);

    if (font->name == nullptr || font->path == nullptr)
    {
        SDL_free(font->name);
        SDL_free(font->path);
        SDL_free(font);
        return nullptr;
    }

    arrput(DRAW.fonts, font);
    return font;
}

static void *DrawFindOrAddFont(const char *name, const char **retError)
{
    *retError = nullptr;
    DrawFont *font = DrawFindOrAddStyledFont(name, TTF_STYLE_NORMAL);

    if (font == nullptr)
    {
        ECS_Fail(DRAW.plugin, retError, "Cannot open the font '%s': %s", name, SDL_GetError());
    }

    return font;
}

static void *DrawStyledFont(const char *name, const char *style, const char **retError)
{
    TTF_FontStyleFlags flags = TTF_STYLE_NORMAL;
    *retError = nullptr;

    if (!ECS_Check(DRAW.plugin, DrawReadStyle(style, &flags), "The style '%s' is not words of bold, italic, underline and strike.", style))
    {
        return nullptr;
    }

    DrawFont *font = DrawFindOrAddStyledFont(name, flags);

    if (font == nullptr)
    {
        ECS_Fail(DRAW.plugin, retError, "Cannot open the font '%s': %s", name, SDL_GetError());
    }

    return font;
}

/// @brief Finds a font at a size in pixels, and opens it the first time.
/// @return The size, valid until the font is opened at another, or nullptr if it cannot be opened, as when its file is gone since; the reason is logged once.
static DrawFontSize *DrawFindOrOpenSize(DrawFont *font, f32 pixels)
{
    i32 size = (i32)SDL_max(1.0f, SDL_roundf(pixels));

    for (usz i = 0; i < arrlenu(font->sizes); i++)
    {
        if (font->sizes[i].pixels == size)
        {
            return font->sizes[i].font == nullptr ? nullptr : &font->sizes[i];
        }
    }

    TTF_Font *opened = TTF_OpenFont(font->path, (float)size);

    if (opened == nullptr)
    {
        ECS_LogError(DRAW.plugin, "Cannot open the font '%s' at %d pixels: %s", font->path, size, SDL_GetError());
    }
    else
    {
        TTF_SetFontStyle(opened, font->style);
    }

    arrput(font->sizes, ((DrawFontSize){.pixels = size, .font = opened}));
    return opened == nullptr ? nullptr : &arrlast(font->sizes);
}

/// @brief Opens the fonts again when a setting that names a font file changes.
static void DrawFontsChanged(void *data)
{
    (void)data;

    for (usz i = 0; i < arrlenu(DRAW.fonts); i++)
    {
        char *path = DrawFontPath(DRAW.fonts[i]->name);

        if (path != nullptr)
        {
            DrawCloseSizes(DRAW.fonts[i]);
            ECSPath_Free(DRAW.fonts[i]->path);
            DRAW.fonts[i]->path = path;
        }
    }
}

/// @brief Opens the fonts again when the core's font, which "ui" is, changes.
static void DrawSettingChanged(void *data, const char *name, const ECSValue *value)
{
    (void)name;

    if (SDL_strcmp(ECSValue_GetString(ECSValue_GetTableField(value, "name"), ""), "ecs.font") == 0)
    {
        DrawFontsChanged(data);
    }
}

/// @brief Gives a text as it is drawn. A font has no tab, and draws a box for one, such as at the start of a traceback's lines. Two spaces stand for it, and not the way to a
/// column, since a text's words measured one by one add up to the whole.
/// @return The text, or a copy that stays valid until the next one.
static const char *DrawExpandTabs(const char *text)
{
    if (SDL_strchr(text, '\t') == nullptr)
    {
        return text;
    }

    arrsetlen(DRAW.expanded, 0);

    for (const char *cursor = text; *cursor != '\0'; cursor++)
    {
        if (*cursor == '\t')
        {
            arrput(DRAW.expanded, ' ');
        }

        arrput(DRAW.expanded, *cursor == '\t' ? ' ' : *cursor);
    }

    arrput(DRAW.expanded, '\0');
    return DRAW.expanded;
}

/// @brief Gives the line that a text starts with, and moves the text on to the next line, or to nullptr after the last.
/// @param retLength Gets the line's length, without its line break.
static const char *DrawTakeLine(const char **text, usz *retLength)
{
    const char *line = *text;
    const char *end = SDL_strchr(line, '\n');
    usz length = end == nullptr ? SDL_strlen(line) : (usz)(end - line);
    *retLength = length > 0 && line[length - 1] == '\r' ? length - 1 : length;
    *text = end == nullptr ? nullptr : end + 1;
    return line;
}

static void DrawMeasure(void *font, const char *text, f32 size, f32 scale, f32 *retWidth, f32 *retLineHeight)
{
    // SDL_ttf slants italic glyphs, which widens their ink and not where each starts the next, and it measures the ink;
    // the same file upright gives the width the text takes, so its words measured one by one add up to the whole
    DrawFont *measured = font;

    if ((measured->style & TTF_STYLE_ITALIC) != 0)
    {
        DrawFont *upright = DrawFindOrAddStyledFont(measured->name, measured->style & ~(TTF_FontStyleFlags)TTF_STYLE_ITALIC);
        measured = upright != nullptr ? upright : measured;
    }

    // the text is measured at the size it is drawn at, as a font's glyphs do not grow evenly with its size
    scale = scale > 0.0f ? scale : 1.0f;
    const DrawFontSize *found = DrawFindOrOpenSize(measured, size * scale);
    TTF_Font *opened = found == nullptr ? nullptr : found->font;
    int widest = 0;

    for (const char *rest = opened == nullptr ? nullptr : DrawExpandTabs(text); rest != nullptr;)
    {
        usz length = 0;
        const char *line = DrawTakeLine(&rest, &length);
        int width = 0;

        // SDL_ttf takes a length of 0 as the whole text
        if (length > 0)
        {
            TTF_GetStringSize(opened, line, length, &width, nullptr);
        }

        widest = SDL_max(widest, width);
    }

    *retWidth = (f32)widest / scale;
    *retLineHeight = opened == nullptr ? 0.0f : (f32)TTF_GetFontHeight(opened) / scale;
}

/// @brief Writes the key of a text: a letter for what is kept of it, its open font's pointer and its colour, each byte as two letters, since a zero byte would end the key, then its words.
/// @param kept 'p' for the picture of a line in its colour, or 'g' for where a text's glyphs go.
static void DrawWriteTextKey(char kept, const TTF_Font *opened, ECSColor color, const char *line, usz length)
{
    const uintptr_t look[] = {(uintptr_t)opened, color};
    u8 bytes[sizeof(look)];
    SDL_memcpy(bytes, look, sizeof(look));
    arrsetlen(DRAW.textKey, DRAW_KEY_LETTERS + length + 1);
    DRAW.textKey[0] = kept;

    for (usz i = 0; i < SDL_arraysize(bytes); i++)
    {
        DRAW.textKey[1 + 2 * i] = (char)('a' + ((unsigned)bytes[i] >> 4U));
        DRAW.textKey[2 + 2 * i] = (char)('a' + ((unsigned)bytes[i] & 15U));
    }

    SDL_memcpy(DRAW.textKey + DRAW_KEY_LETTERS, line, length);
    DRAW.textKey[DRAW_KEY_LETTERS + length] = '\0';
}

/// @brief Keeps a text by the key that was written last. Once the texts drawn last take DRAW_KEPT_BYTES, those before them are forgotten, so a panel's words are drawn once, and a
/// counter that changes in each frame does not fill the memory.
/// @param target What a line is drawn into, or nullptr: a large one, as on a screen of 4K, keeps all the lines that fill it.
/// @return The text, which the kept ones own, until the next one is kept.
static const DrawKeptText *DrawKeepText(const SDL_Surface *target, DrawKeptText text)
{
    usz bytes = arrlenu(DRAW.textKey) + arrlenu(text.places) * sizeof(DrawPlace) + (text.picture == nullptr ? 0 : (usz)text.picture->pitch * (usz)text.picture->h);
    usz room = target == nullptr ? 0 : (usz)target->pitch * (usz)target->h;

    if (DRAW.textBytes + bytes > SDL_max(DRAW_KEPT_BYTES, room))
    {
        DrawFreeTexts(&DRAW.before);
        DRAW.before = DRAW.texts;
        DRAW.texts = nullptr;
        DRAW.textBytes = 0;
    }

    if (DRAW.texts == nullptr)
    {
        sh_new_strdup(DRAW.texts);
    }

    text.key = DRAW.textKey;
    shputs(DRAW.texts, text);
    DRAW.textBytes += bytes;
    return &DRAW.texts[shgeti(DRAW.texts, DRAW.textKey)];
}

/// @brief Finds a kept text by the key that was written last. One of those drawn before is one of the last then.
/// @return The text, as DrawKeepText gives it, or nullptr if it is not kept.
static const DrawKeptText *DrawFindKeptText(const SDL_Surface *target)
{
    i64 found = DRAW.texts == nullptr ? -1 : shgeti(DRAW.texts, DRAW.textKey);

    if (found >= 0)
    {
        return &DRAW.texts[found];
    }

    found = DRAW.before == nullptr ? -1 : shgeti(DRAW.before, DRAW.textKey);

    if (found < 0)
    {
        return nullptr;
    }

    DrawKeptText text = DRAW.before[found];
    DRAW.before[found].picture = nullptr;
    DRAW.before[found].places = nullptr;
    return DrawKeepText(target, text);
}

/// @brief Gives the pixels of glyphs with colours of their own, as an emoji's, the alpha of the others, not premultiplied: FreeType makes them premultiplied, and SDL_ttf copies them so,
/// which would show each half clear one, as at an edge, too dark. A pixel of another glyph has the ink's colour, so it stays.
/// @param picture Of a text, or of a glyph, from SDL_ttf.
/// @param ink The text's colour, by whose alpha SDL_ttf faded the pixels' own; white for a glyph.
static void DrawFixColors(SDL_Surface *picture, SDL_Color ink)
{
    const u32 plain = (u32)ink.r << 16U | (u32)ink.g << 8U | ink.b;

    for (i32 y = 0; picture != nullptr && y < picture->h; y++)
    {
        u32 *row = (u32 *)((u8 *)picture->pixels + (usz)y * (usz)picture->pitch);
        u32 others = 0; // which bits differ from the ink's, first in one quick pass, as most texts have no such glyph

        for (i32 x = 0; x < picture->w; x++)
        {
            others |= row[x] ^ plain;
        }

        for (i32 x = 0; (others & 0xFFFFFFU) != 0 && x < picture->w; x++)
        {
            u32 alpha = row[x] >> 24U;

            if (alpha == 0 || (row[x] & 0xFFFFFFU) == plain)
            {
                continue;
            }

            u32 premultiplied = SDL_min(255U, (alpha * 255U + ink.a / 2U) / ink.a);
            u32 fixed = alpha << 24U;

            for (u32 shift = 0; shift < 24U; shift += 8U)
            {
                u32 part = (row[x] >> shift) & 0xFFU;
                fixed |= SDL_min(255U, (part * 255U + premultiplied / 2U) / premultiplied) << shift;
            }

            row[x] = fixed;
        }
    }
}

/// @brief Makes the picture of the line of text whose key was written last. It has the line's colour, so SDL blends many of its pixels at once; a white glyph that takes its colour as
/// it is blended goes pixel by pixel.
/// @param pixels The font's size in pixels, at which it is opened.
/// @param room How many pixels of the line can show. The picture of a line wider than DRAW_KEPT_WIDTH ends there, so a long one costs no more than what shows of it.
static DrawKeptText DrawMakeText(DrawFont *font, TTF_Font *opened, f32 pixels, ECSColor color, int room)
{
    const char *words = DRAW.textKey + DRAW_KEY_LETTERS;
    const SDL_Color ink = {(Uint8)(color >> 16u), (Uint8)(color >> 8u), (Uint8)color, (Uint8)(color >> 24u)};
    DrawKeptText made = {0};
    f32 lineHeight = 0.0f;
    DrawMeasure(font, words, pixels, 1.0f, &made.width, &lineHeight);

    // SDL_ttf draws a colour without alpha as an opaque one
    if (words[0] == '\0' || ink.a == 0)
    {
        return made;
    }

    const char *expanded = DrawExpandTabs(words);
    usz length = 0; // the whole line

    if (made.width > DRAW_KEPT_WIDTH)
    {
        // whole glyphs are counted, so there is room for the one that the edge cuts
        TTF_MeasureString(opened, expanded, 0, SDL_max(room, 0) + 2 * (int)lineHeight, nullptr, &length);

        // SDL_ttf takes a length of 0 as the whole text, so a glyph wider than that is counted too
        if (length == 0)
        {
            const char *after = expanded;
            SDL_StepUTF8(&after, nullptr);
            length = (usz)(after - expanded);
        }
    }

    made.picture = TTF_RenderText_Blended_Wrapped(opened, expanded, length, ink, 0);
    DrawFixColors(made.picture, ink);
    return made;
}

/// @brief Draws the line of text whose key was written last with its top left at a place, from its kept picture, or from one that it makes, and keeps when the line is not too wide.
/// @return The line's width, in pixels.
static f32 DrawTextLine(SDL_Surface *target, DrawFont *font, TTF_Font *opened, f32 pixels, ECSColor color, SDL_Rect place)
{
    const DrawKeptText *kept = DrawFindKeptText(target);
    DrawKeptText line = kept != nullptr ? *kept : DrawMakeText(font, opened, pixels, color, target->w - place.x);

    if (line.picture != nullptr)
    {
        SDL_BlitSurface(line.picture, nullptr, target, &place);
    }

    if (kept == nullptr && line.width <= DRAW_KEPT_WIDTH)
    {
        DrawKeepText(target, line);
    }
    else if (kept == nullptr)
    {
        SDL_DestroySurface(line.picture);
    }

    return line.width;
}

static f32 DrawText(ECSSurface *surface, void *font, const char *text, f32 x, f32 y, f32 size, ECSColor color)
{
    if (text[0] == '\0' || surface->scale <= 0.0f)
    {
        return 0.0f;
    }

    f32 pixels = size * surface->scale;
    const DrawFontSize *found = DrawFindOrOpenSize(font, pixels);
    TTF_Font *opened = found == nullptr ? nullptr : found->font;
    SDL_Surface *target = opened == nullptr ? nullptr : DrawWrapSurface(surface);

    if (target == nullptr)
    {
        return 0.0f;
    }

    SDL_Rect place = {.x = (int)SDL_roundf(x * surface->scale), .y = (int)SDL_roundf(y * surface->scale)};
    f32 widest = 0.0f;

    // the width is the one measure gives, so text drawn after it starts where it would in a line measured whole
    for (const char *rest = text; rest != nullptr;)
    {
        usz length = 0;
        const char *line = DrawTakeLine(&rest, &length);
        DrawWriteTextKey('p', opened, color, line, length);
        f32 width = DrawTextLine(target, font, opened, pixels, color, place);
        widest = SDL_max(widest, width);
        place.y += TTF_GetFontLineSkip(opened);
    }

    SDL_DestroySurface(target);
    return widest / surface->scale;
}

/// @brief The function of SDL_ttf's text engine that takes a text that was laid out. draw reads what is laid out from the text itself, so there is nothing to do.
static bool SDLCALL DrawTakeText(void *data, TTF_Text *text)
{
    text->internal->engine_text = data;
    return true;
}

/// @brief The function of SDL_ttf's text engine that lets go of a text.
static void SDLCALL DrawDropText(void *data, TTF_Text *text)
{
    (void)data;
    (void)text;
}

/// @brief Finds the middle of a picture's ink, each pixel counted by its alpha.
/// @return false for a picture without ink.
static bool DrawFindInk(const SDL_Surface *picture, f32 *retX, f32 *retY)
{
    f64 total = 0.0;
    f64 sumX = 0.0;
    f64 sumY = 0.0;

    for (i32 y = 0; y < picture->h; y++)
    {
        const u32 *row = (const u32 *)((const u8 *)picture->pixels + (usz)y * (usz)picture->pitch);

        for (i32 x = 0; x < picture->w; x++)
        {
            f64 alpha = (f64)(row[x] >> 24U);
            total += alpha;
            sumX += alpha * ((f64)x + 0.5);
            sumY += alpha * ((f64)y + 0.5);
        }
    }

    *retX = total > 0.0 ? (f32)(sumX / total) : 0.0f;
    *retY = total > 0.0 ? (f32)(sumY / total) : 0.0f;
    return total > 0.0;
}

/// @brief Finds how far right of its place an italic glyph's picture goes. SDL_ttf places it where the upright glyph starts, but slanted, the ink of a letter starts farther right, and
/// that below the line farther left. The slant moves the middle of the upright glyph's ink right by its height above the line, so where that comes to in the slanted picture tells.
/// @param pixels The font's size in pixels.
/// @param top How far the picture's top is above the line, in pixels.
static i32 DrawFindSlantShift(const DrawFont *font, f32 pixels, u32 index, const SDL_Surface *slanted, i32 top)
{
    DrawFont *upright = DrawFindOrAddStyledFont(font->name, font->style & ~(TTF_FontStyleFlags)TTF_STYLE_ITALIC);
    const DrawFontSize *opened = upright == nullptr ? nullptr : DrawFindOrOpenSize(upright, pixels);
    SDL_Surface *picture = opened == nullptr ? nullptr : TTF_GetGlyphImageForIndex(opened->font, index, nullptr);
    f32 uprightX = 0.0f;
    f32 uprightY = 0.0f;
    f32 slantedX = 0.0f;
    f32 slantedY = 0.0f;
    bool found = picture != nullptr && DrawFindInk(picture, &uprightX, &uprightY) && DrawFindInk(slanted, &slantedX, &slantedY);
    SDL_DestroySurface(picture);
    return found ? (i32)SDL_roundf(uprightX + DRAW_SLANT * ((f32)top - uprightY) - slantedX) : 0;
}

/// @brief Finds the number of a glyph of a font at a size, and gives it one the first time.
/// @param top How far the glyph's picture is above the line, in pixels.
/// @return The number, or 0 if the glyph has no picture.
static i32 DrawFindOrAddGlyph(const DrawFont *font, DrawFontSize *size, u32 index, i32 top)
{
    i64 found = size->numbers == nullptr ? -1 : hmgeti(size->numbers, index);

    if (found >= 0)
    {
        return size->numbers[found].value;
    }

    TTF_ImageType type = TTF_IMAGE_INVALID;
    SDL_Surface *picture = TTF_GetGlyphImageForIndex(size->font, index, &type);

    if (picture == nullptr)
    {
        return 0;
    }

    DrawGlyph glyph = {.font = size->font, .index = index, .width = picture->w, .height = picture->h, .colored = type == TTF_IMAGE_COLOR};
    glyph.shift = (font->style & TTF_STYLE_ITALIC) != 0 ? DrawFindSlantShift(font, (f32)size->pixels, index, picture, top) : 0;
    SDL_DestroySurface(picture);
    arrput(DRAW.glyphs, glyph);
    hmput(size->numbers, index, (i32)arrlen(DRAW.glyphs));
    return (i32)arrlen(DRAW.glyphs);
}

/// @brief Adds where the glyphs of a line of text go to a text's places.
/// @param y The line's top, in pixels from the text's.
static void DrawPlaceLine(DrawPlace **places, const DrawFont *font, DrawFontSize *size, const char *line, usz length, i32 y)
{
    // SDL_ttf lays out no line without a width, such as one of a glyph that the font does not have at this size
    int width = 0;

    if (!TTF_GetStringSize(size->font, line, length, &width, nullptr) || width == 0)
    {
        return;
    }

    TTF_TextEngine engine = {.userdata = &DRAW, .CreateText = DrawTakeText, .DestroyText = DrawDropText};
    SDL_INIT_INTERFACE(&engine);
    TTF_Text *text = TTF_CreateText(&engine, size->font, line, length);

    if (text == nullptr || !TTF_UpdateText(text))
    {
        ECS_LogError(DRAW.plugin, "Cannot lay out a text: %s", SDL_GetError());
        TTF_DestroyText(text);
        return;
    }

    // SDL_ttf lowers a line whose ink reaches above it, which its height then holds
    const TTF_TextData *laid = text->internal;
    i32 baseline = SDL_max(0, laid->h - TTF_GetFontHeight(size->font)) + TTF_GetFontAscent(size->font);

    for (i32 i = 0; i < laid->num_ops; i++)
    {
        const TTF_DrawOperation *operation = &laid->ops[i];

        if (operation->cmd == TTF_DRAW_COMMAND_FILL)
        {
            const SDL_Rect rect = operation->fill.rect;
            arrput(*places, ((DrawPlace){.x = rect.x, .y = y + rect.y, .width = rect.w, .height = rect.h}));
        }
        else if (operation->cmd == TTF_DRAW_COMMAND_COPY)
        {
            // SDL_ttf cuts a glyph at the text's edges, and its whole picture goes to where that would be
            i32 left = operation->copy.dst.x - operation->copy.src.x;
            i32 top = operation->copy.dst.y - operation->copy.src.y;
            i32 number = DrawFindOrAddGlyph(font, size, operation->copy.glyph_index, baseline - top);

            if (number > 0)
            {
                const DrawGlyph *glyph = &DRAW.glyphs[number - 1];
                arrput(*places, ((DrawPlace){.glyph = number, .x = left + glyph->shift, .y = y + top, .width = glyph->width, .height = glyph->height, .colored = glyph->colored}));
            }
        }
    }

    TTF_DestroyText(text);
}

static SHUSlice DrawGlyphs(void *font, const char *text, f32 pixels, f32 *retWidth, f32 *retHeight)
{
    *retWidth = 0.0f;
    *retHeight = 0.0f;
    DrawFontSize *opened = text[0] == '\0' ? nullptr : DrawFindOrOpenSize(font, pixels);

    if (opened == nullptr)
    {
        return (SHUSlice){0};
    }

    DrawWriteTextKey('g', opened->font, 0, text, SDL_strlen(text));
    const DrawKeptText *kept = DrawFindKeptText(nullptr);

    if (kept == nullptr)
    {
        DrawKeptText made = {0};
        i32 y = 0;
        DrawMeasure(font, text, pixels, 1.0f, &made.width, &made.height);

        for (const char *rest = DrawExpandTabs(text); rest != nullptr;)
        {
            usz length = 0;
            const char *line = DrawTakeLine(&rest, &length);

            // SDL_ttf takes a length of 0 as the whole text
            if (length > 0)
            {
                DrawPlaceLine(&made.places, font, opened, line, length, y);
            }

            y += rest != nullptr ? TTF_GetFontLineSkip(opened->font) : 0;
        }

        made.height += (f32)y;
        kept = DrawKeepText(nullptr, made);
    }

    *retWidth = kept->width;
    *retHeight = kept->height;
    return cs(kept->places, arrlenu(kept->places) * sizeof(DrawPlace));
}

static SHUSlice DrawGlyphPicture(i32 number, i32 *retWidth, i32 *retHeight)
{
    *retWidth = 0;
    *retHeight = 0;

    if (!ECS_Check(DRAW.plugin, number > 0 && (usz)number <= arrlenu(DRAW.glyphs), "No glyph has the number %d; draw.glyphs gives the numbers.", number))
    {
        return (SHUSlice){0};
    }

    const DrawGlyph *glyph = &DRAW.glyphs[number - 1];
    SDL_DestroySurface(DRAW.glyphPicture);
    DRAW.glyphPicture = glyph->font == nullptr ? nullptr : TTF_GetGlyphImageForIndex(glyph->font, glyph->index, nullptr);

    if (DRAW.glyphPicture == nullptr)
    {
        return (SHUSlice){0};
    }

    DrawFixColors(DRAW.glyphPicture, (SDL_Color){255, 255, 255, 255});
    // its rows are one after another, 4 bytes for each pixel, as SDL aligns rows to that
    *retWidth = glyph->width;
    *retHeight = glyph->height;
    return cs(DRAW.glyphPicture->pixels, (usz)glyph->width * (usz)glyph->height * 4);
}

#pragma endregion Text

#pragma region Clipping

/// @brief Finds the clip of a surface, or nullptr.
static DrawClip *DrawFindClip(const ECSSurface *surface)
{
    for (usz i = 0; i < arrlenu(DRAW.clips); i++)
    {
        if (DRAW.clips[i].surface == surface)
        {
            return &DRAW.clips[i];
        }
    }

    return nullptr;
}

/// @brief Draws only inside a rectangle while a function runs, and inside the clip around it, if there is one. The clip before comes back when the function returns, also when it fails.
static void DrawClipTo(ECSSurface *surface, f32 x, f32 y, f32 width, f32 height, void (*body)(void))
{
    if (body == nullptr)
    {
        return;
    }

    DrawClip *outer = DrawFindClip(surface);
    bool hadOuter = outer != nullptr;
    SDL_Rect before = hadOuter ? outer->rect : (SDL_Rect){0, 0, surface->width, surface->height};
    SDL_Rect rect = DrawToPixels(surface->scale, x, y, width, height);

    // an empty overlap leaves nothing to draw into
    if (!SDL_GetRectIntersection(&rect, &before, &rect))
    {
        rect = (SDL_Rect){0};
    }

    if (hadOuter)
    {
        outer->rect = rect;
    }
    else
    {
        arrput(DRAW.clips, ((DrawClip){.surface = surface, .rect = rect}));
    }

    // an error in the function is reported, and the clip still ends here
    body();

    // the function may have clipped the surface itself, which moved the clips, so the clip is found again
    DrawClip *clip = DrawFindClip(surface);

    if (clip != nullptr && hadOuter)
    {
        clip->rect = before;
    }
    else if (clip != nullptr)
    {
        arrdelswap(DRAW.clips, (usz)(clip - DRAW.clips));
    }
}

#pragma endregion Clipping

/// @brief Frees the fonts and the kept texts, and stops SDL_ttf. The Destroy function of the plugin.
static void DrawFree(void *data)
{
    (void)data;

    for (usz i = 0; i < arrlenu(DRAW.fonts); i++)
    {
        DrawCloseSizes(DRAW.fonts[i]);
        SDL_free(DRAW.fonts[i]->name);
        ECSPath_Free(DRAW.fonts[i]->path);
        SDL_free(DRAW.fonts[i]);
    }

    ECSEvent_Unsubscribe(&DRAW.settingChanged);

    if (DRAW.ttfStarted)
    {
        TTF_Quit();
    }

    arrfree(DRAW.fonts);
    arrfree(DRAW.clips);
    arrfree(DRAW.textKey);
    arrfree(DRAW.expanded);
    arrfree(DRAW.glyphs);
    SDL_DestroySurface(DRAW.glyphPicture);
    SDL_free(DRAW.fontProblem);
    SDL_Quit();
    SDL_zero(DRAW);
}

#pragma endregion Source Only

SHUResult ECSPlugin_Init(ECSPlugin plugin)
{
    DRAW.plugin = plugin;
    DRAW.ttfStarted = TTF_Init();

    if (!DRAW.ttfStarted)
    {
        ECS_LogError(plugin, "Cannot start SDL_ttf: %s", SDL_GetError());
        DrawFree(nullptr);
        return SHUResult_ErrInternal;
    }

    const ECSSettingDesc monoFont = {
        .name = "monoFont",
        .type = ECSSettingType_Path,
        .description = "Monospace TrueType font (draw.font(\"mono\")); relative paths start at the executable's folder",
        .defaultString = "resources/JetBrainsMono-Regular.ttf",
        .Check = DrawCheckFont,
        .Changed = DrawFontsChanged,
    };

    // a plugin whose Init fails is not destroyed, so it cleans up here
    const ECSPluginDesc desc = {.Destroy = DrawFree};
    SHU_ReturnResult(ECSPlugin_Register(plugin, &desc), DrawFree(nullptr););
    SHU_ReturnResult(ECSSetting_Declare(plugin, &monoFont), DrawFree(nullptr););
    SHU_ReturnResult(ECSEvent_Subscribe(plugin, &DRAW.settingChanged, "ecs.settingChanged", DrawSettingChanged, nullptr), DrawFree(nullptr););
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "font", nullptr), DrawFree(nullptr););
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "image", DrawImageDestroy), DrawFree(nullptr););

    const struct
    {
        const char *name;
        ECSFunction function;
        const char *signature;
        const char *description;
    } functions[] = {
        {"fill", (ECSFunction)DrawFill, "void(handle<ecs.surface> surface, float x, float y, float width, float height, color color)",
         "Fill a rectangle\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param color The colour, blended by its alpha"},
        {"move", (ECSFunction)DrawMove, "void(handle<ecs.surface> surface, float x, float y, float width, float height, float byX, float byY)",
         "Move the pixels of a rectangle by an offset, inside the rectangle, such as a view's that scrolled; the part that nothing moves into keeps its pixels\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param byX How far the pixels move right, in layout units, rounded to whole pixels\n"
         "@param byY How far the pixels move down, in layout units, rounded to whole pixels"},
        {"outline", (ECSFunction)DrawOutline, "void(handle<ecs.surface> surface, float x, float y, float width, float height, float thickness, color color)",
         "Draw the edge of a rectangle\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param thickness The edge's thickness inward, in layout units; at least a pixel\n"
         "@param color The colour, blended by its alpha"},
        {"line", (ECSFunction)DrawLine, "void(handle<ecs.surface> surface, float x1, float y1, float x2, float y2, float thickness, color color)",
         "Draw a line\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param x1 The start's x, in layout units\n"
         "@param y1 The start's y, in layout units\n"
         "@param x2 The end's x, in layout units; an end at the start draws nothing\n"
         "@param y2 The end's y, in layout units\n"
         "@param thickness The line's thickness, in layout units; at least a pixel\n"
         "@param color The colour, blended by its alpha"},
        {"circle", (ECSFunction)DrawCircle, "void(handle<ecs.surface> surface, float x, float y, float radius, float thickness, color color)",
         "Draw a circle: a ring of a thickness, or filled with a thickness of 0\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param x The centre's x, in layout units\n"
         "@param y The centre's y, in layout units\n"
         "@param radius The radius, in layout units\n"
         "@param thickness The ring's thickness inward from the edge, in layout units, and at least a pixel; 0 or less fills the circle\n"
         "@param color The colour, blended by its alpha"},
        {"rounded", (ECSFunction)DrawRoundedFill, "void(handle<ecs.surface> surface, float x, float y, float width, float height, float radius, color color)",
         "Fill a rectangle with corners rounded by a radius\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param radius The corners' radius, in layout units; at most half the shorter side\n"
         "@param color The colour, blended by its alpha"},
        {"roundedOutline", (ECSFunction)DrawRoundedOutline, "void(handle<ecs.surface> surface, float x, float y, float width, float height, float radius, float thickness, color color)",
         "Draw the edge of a rectangle with corners rounded by a radius\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param radius The corners' radius, in layout units; at most half the shorter side\n"
         "@param thickness The edge's thickness inward, in layout units; at least a pixel\n"
         "@param color The colour, blended by its alpha"},
        {"triangles", (ECSFunction)DrawTriangles, "void(handle<ecs.surface> surface, buffer points, buffer indices, color color)",
         "Fill triangles: points are x and y floats, and indices name three points for each triangle, or are empty for the points in threes\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param points The points, an x and a y float each, in layout units\n"
         "@param indices Three 32-bit point numbers for each triangle, counted from 0; a triangle that names a missing point is skipped\n"
         "@param color The colour, blended by its alpha"},
        {"lines", (ECSFunction)DrawLines, "void(handle<ecs.surface> surface, buffer points, buffer indices, float thickness, color color)",
         "Draw lines: points are x and y floats, and indices name two points for each line, or are empty for one line through the points\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param points The points, an x and a y float each, in layout units\n"
         "@param indices Two 32-bit point numbers for each line, counted from 0; a line that names a missing point is skipped\n"
         "@param thickness The lines' thickness, in layout units; at least a pixel\n"
         "@param color The colour, blended by its alpha"},
        {"newImage", (ECSFunction)DrawNewImage, "handle<draw.image>(int width, int height, buffer pixels, out string error)",
         "Make an image from pixels, ARGB in native byte order, row after row; empty pixels make it transparent\n"
         "@param width The image's width, in pixels; more than 0\n"
         "@param height The image's height, in pixels; more than 0\n"
         "@param pixels Four bytes for each pixel, not premultiplied, as many as the size needs, or none; they are copied\n"
         "@param error Why there is no image, such as memory that runs out; nothing if there is one\n"
         "@return The image; nothing if it cannot be made"},
        {"setImagePixels", (ECSFunction)DrawSetImagePixels, "void(handle<draw.image> image, buffer pixels)",
         "Replace an image's pixels, such as with a video's next frame\n"
         "@param image The image\n"
         "@param pixels ARGB8888 pixels in native byte order, not premultiplied, row after row, as many as the image has"},
        {"imageVersion", (ECSFunction)DrawImageVersion, "int(handle<draw.image> image)",
         "Give an image's version, which setImagePixels changes, so a plugin that keeps a copy of its pixels, such as a texture, knows when to copy them again\n"
         "@param image The image\n"
         "@return The version: 0 for a new image, and one more after each setImagePixels"},
        {"setImageFilter", (ECSFunction)DrawSetImageFilter, "void(handle<draw.image> image, string filter)",
         "Choose how an image is drawn larger or smaller than its pixels: \"linear\" blends the nearest pixels, smooth, and \"nearest\" takes the nearest one, sharp, as pixel art wants; an image is \"linear\" when made\n"
         "@param image The image\n"
         "@param filter \"linear\" or \"nearest\""},
        {"imageFilter", (ECSFunction)DrawImageFilter, "string(handle<draw.image> image)",
         "Give how an image is drawn larger or smaller than its pixels\n"
         "@param image The image\n"
         "@return \"linear\" or \"nearest\""},
        {"imageSize", (ECSFunction)DrawImageSize, "void(handle<draw.image> image, out int width, out int height)",
         "Give an image's size in pixels\n"
         "@param image The image\n"
         "@param width Gets the image's width\n"
         "@param height Gets the image's height"},
        {"imagePixel", (ECSFunction)DrawImagePixel, "color(handle<draw.image> image, int x, int y)",
         "Give the colour of a pixel of an image\n"
         "@param image The image\n"
         "@param x The pixel's column, from 0 at the left\n"
         "@param y The pixel's row, from 0 at the top\n"
         "@return The pixel's colour, not premultiplied, or 0, transparent, outside the image"},
        {"imagePixels", (ECSFunction)DrawImagePixels, "buffer(handle<draw.image> image)",
         "Give an image's pixels, ARGB in native byte order, row after row; they stay the image's, so C reads them only while the image lives\n"
         "@param image The image\n"
         "@return The pixels, four bytes each, not premultiplied"},
        {"freeImage", (ECSFunction)DrawFreeImage, "void(handle<draw.image> image)",
         "Free an image now, instead of when no one uses its handle\n"
         "@param image The image; its handle is not used again"},
        {"image", (ECSFunction)DrawDrawImage, "void(handle<ecs.surface> surface, handle<draw.image> image, float x, float y, float width, float height)",
         "Draw an image stretched to a rectangle\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param image The image, blended by its alpha\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units"},
        {"imageTransformed", (ECSFunction)DrawImageTransformed, "void(handle<ecs.surface> surface, handle<draw.image> image, float x, float y, float width, float height, float angle, color color)",
         "Draw an image stretched to a rectangle, turned clockwise by an angle in degrees around its centre, with each pixel's colour multiplied by a colour\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param image The image, blended by its alpha\n"
         "@param x The rectangle's left before it turns, in layout units\n"
         "@param y The rectangle's top before it turns, in layout units\n"
         "@param width The rectangle's width, in layout units; 0 or less draws nothing\n"
         "@param height The rectangle's height, in layout units; 0 or less draws nothing\n"
         "@param angle The turn, in degrees; a negative angle turns it anticlockwise\n"
         "@param color Multiplies each pixel's colour: white leaves it as it is, and a lower alpha fades it"},
        {"font", (ECSFunction)DrawFindOrAddFont, "handle<draw.font>(string name, out string error)",
         "Give a font: \"ui\", the interface's; \"mono\", a monospace one; or the path of a TrueType file\n"
         "@param name \"ui\", \"mono\" or a path; a relative path starts at the executable's folder\n"
         "@param error Why there is no font, such as a file that is gone or holds none; nothing if there is one\n"
         "@return The font, the same handle for the same name, or nothing if the file cannot be opened; \"ui\" and \"mono\" are their setting's default then"},
        {"styledFont", (ECSFunction)DrawStyledFont, "handle<draw.font>(string name, string style, out string error)",
         "Give a font in a style, which SDL_ttf makes from the font's file, so it follows any font\n"
         "@param name \"ui\", \"mono\" or a path, as font takes\n"
         "@param style Words separated by spaces: bold, italic, underline and strike, such as \"bold italic\"; empty for the font itself\n"
         "@param error Why there is no font, such as a file that is gone or holds none; nothing if there is one\n"
         "@return The font, the same handle for the same name and style, or nothing if the file cannot be opened"},
        {"text", (ECSFunction)DrawText, "float(handle<ecs.surface> surface, handle<draw.font> font, string text, float x, float y, float size, color color)",
         "Draw text with its first line's top left at a position, and give its width; a new line in it starts a line below\n"
         "@param surface The panel's surface, as its Draw gives it; draw draws only into pixels surfaces\n"
         "@param font The font\n"
         "@param text The text, in UTF-8\n"
         "@param x The lines' left, in layout units\n"
         "@param y The first line's top, in layout units\n"
         "@param size The font size, in layout units\n"
         "@param color The colour, blended by its alpha\n"
         "@return The text's width, in layout units, which is its widest line's; 0 if nothing is drawn"},
        {"measure", (ECSFunction)DrawMeasure, "void(handle<draw.font> font, string text, float size, float scale, out float width, out float lineHeight)",
         "Give the width and the line height of a text\n"
         "@param font The font\n"
         "@param text The text, in UTF-8\n"
         "@param size The font size, in layout units\n"
         "@param scale The scale of the surface the text is drawn into, as the text is measured at the size it is drawn at; 1 without a surface\n"
         "@param width Gets the text's width, in layout units, which is its widest line's; 0 if the font cannot be opened\n"
         "@param lineHeight Gets the font's line height, in layout units, or 0 if the font cannot be opened"},
        {"glyphs", (ECSFunction)DrawGlyphs, "buffer(handle<draw.font> font, string text, float pixels, out float width, out float height)",
         "Give where the glyphs of a text go, for a plugin that draws text itself, such as gpu: six 32-bit integers for each, which are its number, its left and its top in pixels from the text's top left, its width and its height, and 1 if it has colours of its own, as an emoji does, else 0\n"
         "@param font The font\n"
         "@param text The text, in UTF-8; a new line in it starts a line below\n"
         "@param pixels The font size in pixels, rounded to a whole one\n"
         "@param width Gets the text's width in pixels, as measure gives it\n"
         "@param height Gets the height of its lines in pixels\n"
         "@return The glyphs, in the order they are drawn in; a number of 0 is a filled rectangle, such as an underline. C reads them only until the next call"},
        {"glyph", (ECSFunction)DrawGlyphPicture, "buffer(int number, out int width, out int height)",
         "Give the picture of a glyph that glyphs gave, right after it: once the font's file or size is gone, there is none. No other glyph ever has its number, so a plugin asks for each glyph once and keeps the picture\n"
         "@param number The glyph's number\n"
         "@param width Gets the picture's width in pixels, or 0 if there is none\n"
         "@param height Gets the picture's height in pixels, or 0 if there is none\n"
         "@return The pixels, row after row, ARGB in native byte order, 4 bytes each, not premultiplied: white, with how much of each pixel the glyph covers as its alpha, or a glyph's own colours. C reads them only until the next call"},
        {"clip", (ECSFunction)DrawClipTo, "void(handle<ecs.surface> surface, float x, float y, float width, float height, fn<void()> body)",
         "Draw only inside a rectangle while a function runs\n"
         "@param surface The panel's surface, as its Draw gives it\n"
         "@param x The rectangle's left, in layout units\n"
         "@param y The rectangle's top, in layout units\n"
         "@param width The rectangle's width, in layout units\n"
         "@param height The rectangle's height, in layout units\n"
         "@param body Draws inside the rectangle, and inside a clip around this one; the clip ends when it returns, also when it fails, whose error is reported"},
    };

    for (usz i = 0; i < SDL_arraysize(functions); i++)
    {
        SHU_ReturnResult(ECSService_RegisterFunction(plugin, functions[i].name, functions[i].function, functions[i].signature, functions[i].description), DrawFree(nullptr););
    }

    // Lua calls these on a handle, such as handle:measure(...); C calls the functions themselves (OpenECS DESIGN 10.6)
    const struct
    {
        const char *type;
        const char *method;
        const char *function;
    } methods[] = {
        {"font", "measure", "measure"},
        {"image", "size", "imageSize"},
        {"image", "pixel", "imagePixel"},
        {"image", "pixels", "imagePixels"},
        {"image", "version", "imageVersion"},
        {"image", "setFilter", "setImageFilter"},
        {"image", "filter", "imageFilter"},
        {"image", "free", "freeImage"},
    };

    for (usz i = 0; i < SDL_arraysize(methods); i++)
    {
        SHU_ReturnResult(ECSHandle_AddMethod(plugin, methods[i].type, methods[i].method, methods[i].function), DrawFree(nullptr););
    }

    return SHUResult_Ok;
}
