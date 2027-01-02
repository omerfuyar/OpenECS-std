// The image standard plugin: reads image files into images of the draw plugin, which draws them, and writes those images to files (DESIGN 6).
// stb_image reads PNG, JPG, GIF, BMP, TGA, PSD, HDR and PNM files, and the frames of animated GIF files; nanosvg reads SVG files, which are drawn sharp at the scale they are read at.
// Aseprite.c reads Aseprite files.
// stb_image_resize2 makes a picture smaller, and stb_image_write writes PNG, JPG, BMP and TGA files.
// A thumbnail, a small picture of a file, is read in the background, so a panel of many files does not wait for them.

#include "Aseprite.h"

#include "OpenECS.h"

#include "SDL3/SDL.h"

#define STB_DS_IMPLEMENTATION
#include "stbDS.h"

#define STBI_MALLOC SDL_malloc
#define STBI_REALLOC SDL_realloc
#define STBI_FREE SDL_free
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

#define STBIR_MALLOC(size, data) ((void)(data), SDL_malloc(size))
#define STBIR_FREE(pointer, data) ((void)(data), SDL_free(pointer))
#define STB_IMAGE_RESIZE_IMPLEMENTATION
#include "stb_image_resize2.h"

#define STBIW_MALLOC SDL_malloc
#define STBIW_REALLOC SDL_realloc
#define STBIW_FREE SDL_free
#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

#define NANOSVG_IMPLEMENTATION
#include "nanosvg.h"
#define NANOSVGRAST_IMPLEMENTATION
#include "nanosvgrast.h"

#pragma region Source Only

/// @brief The resolution SVG files are read at: their units become pixels at 96 per inch.
#define IMAGE_SVG_DPI 96.0f

/// @brief The quality of the JPG files written, from 1 to 100.
#define IMAGE_JPG_QUALITY 90

/// @brief The most bytes of the reason why a thumbnail cannot be read, with the zero at its end.
#define IMAGE_REASON_SIZE 256

/// @brief The function that gets a thumbnail: void(handle<draw.image>? image, string error, handle<image.thumbnail> thumbnail). It is a kept callback (OpenECS DESIGN 10.4).
typedef void (*ImageDoneFunction)(void *image, const char *error, void *thumbnail);

/// @brief A small picture of a file that is being read. Its handle is image.thumbnail, until its function gets the picture or it is stopped.
/// The worker thread that reads it has it alone meanwhile, but for its function, which only the main thread reads.
typedef struct ImageThumbnail
{
    char *path;           // the file's whole path
    i32 side;             // the longest side that the picture may have, in pixels
    SDL_Surface *surface; // the picture, ARGB, once it is read; nullptr if the file cannot be read
    char reason[IMAGE_REASON_SIZE];
    ImageDoneFunction Done; // or nullptr once the thumbnail is stopped, or its function runs
} ImageThumbnail;

/// @brief The most pixels that all the frames of an animation read in the background may have together, 32 Mi: 128 MiB of memory.
#define IMAGE_MOST_FRAMES_PIXELS 33554432

/// @brief The frames of an animated file, as they are read: their pixels one after another, red, green, blue and alpha, and each one's milliseconds.
typedef struct ImageFrames
{
    u8 *pixels;      // or nullptr if the file cannot be read
    const char *why; // why it is not read when it is no fault of the file's, or nullptr
    int *delays;
    int width;
    int height;
    int count;
} ImageFrames;

/// @brief The function that gets an animation: void(value<image.Frame[]?> frames, string error). It is a kept callback (OpenECS DESIGN 10.4).
typedef void (*ImageAnimatedFunction)(const ECSValue *frames, const char *error);

/// @brief An animation that is being read. The worker thread that reads it has it alone meanwhile, but for its function, which only the main thread reads.
typedef struct ImageAnimation
{
    char *path; // the file's whole path
    ImageFrames frames;
    char reason[IMAGE_REASON_SIZE];
    ImageAnimatedFunction Done;
} ImageAnimation;

/// @brief draw.newImage, which makes an image of the draw plugin from pixels.
typedef void *(*ImageNewFunction)(i32 width, i32 height, SHUSlice pixels, const char **retError);

/// @brief draw.imageSize, which gives an image's size in pixels.
typedef void (*ImageSizeFunction)(void *image, i32 *retWidth, i32 *retHeight);

/// @brief draw.imagePixels, which gives an image's pixels, ARGB in native byte order, row after row.
typedef SHUSlice (*ImagePixelsFunction)(void *image);

static struct
{
    ECSPlugin plugin;
    ImageNewFunction NewImage;
    ImageSizeFunction ImageSize;
    ImagePixelsFunction ImagePixels;
    u8 *encoded; // stb_ds array: the bytes that the last encode gave
} IMAGE = {0};

static bool ImageEndsWith(const char *text, const char *suffix)
{
    usz length = SDL_strlen(text);
    usz suffixLength = SDL_strlen(suffix);
    return length >= suffixLength && SDL_strcasecmp(text + length - suffixLength, suffix) == 0;
}

/// @brief Draws a parsed SVG image at a scale of its own size, and frees it.
/// @return The pixels, ARGB, to free with SDL_DestroySurface, or nullptr if there is no image.
static SDL_Surface *ImageDrawSvg(NSVGimage *svg, f32 scale)
{
    if (svg == nullptr)
    {
        return nullptr;
    }

    i32 width = (i32)SDL_ceilf(svg->width * scale);
    i32 height = (i32)SDL_ceilf(svg->height * scale);
    SDL_Surface *rgba = width > 0 && height > 0 ? SDL_CreateSurface(width, height, SDL_PIXELFORMAT_RGBA32) : nullptr;
    SDL_Surface *argb = nullptr;

    // a rasterizer is for one thread at a time, so each drawing has its own
    NSVGrasterizer *rasterizer = rgba == nullptr ? nullptr : nsvgCreateRasterizer();

    if (rasterizer != nullptr)
    {
        SDL_memset(rgba->pixels, 0, (usz)rgba->pitch * (usz)height);
        nsvgRasterize(rasterizer, svg, 0.0f, 0.0f, scale, rgba->pixels, width, height, rgba->pitch);
        nsvgDeleteRasterizer(rasterizer);
        argb = SDL_ConvertSurface(rgba, SDL_PIXELFORMAT_ARGB8888);
    }

    SDL_DestroySurface(rgba);
    nsvgDelete(svg);
    return argb;
}

/// @brief Converts pixels of red, green, blue and alpha bytes, stretched by a scale.
/// @return The pixels, ARGB, to free with SDL_DestroySurface, or nullptr if out of memory.
static SDL_Surface *ImageFromRgbaPixels(void *pixels, i32 width, i32 height, f32 scale)
{
    i32 scaledWidth = SDL_max(1, (i32)SDL_roundf((f32)width * scale));
    i32 scaledHeight = SDL_max(1, (i32)SDL_roundf((f32)height * scale));

    // a pixel of a smaller picture is made of all those it covers, weighted by their alpha: SDL's scaling takes the nearest four, which
    // turns the fine detail of a large picture into noise
    SDL_Surface *rgba = scale < 1.0f ? SDL_CreateSurface(scaledWidth, scaledHeight, SDL_PIXELFORMAT_RGBA32) : SDL_CreateSurfaceFrom(width, height, SDL_PIXELFORMAT_RGBA32, pixels, width * 4);
    bool made = rgba != nullptr && (scale >= 1.0f || stbir_resize_uint8_srgb(pixels, width, height, 0, rgba->pixels, scaledWidth, scaledHeight, rgba->pitch, STBIR_RGBA) != nullptr);
    SDL_Surface *argb = made ? SDL_ConvertSurface(rgba, SDL_PIXELFORMAT_ARGB8888) : nullptr;
    SDL_DestroySurface(rgba);

    if (argb == nullptr || scale <= 1.0f)
    {
        return argb;
    }

    SDL_Surface *scaled = SDL_ScaleSurface(argb, scaledWidth, scaledHeight, SDL_SCALEMODE_LINEAR);
    SDL_DestroySurface(argb);
    return scaled;
}

/// @brief The scale at which an image's longest side is a side, in pixels.
static f32 ImageScaleTo(i32 side, f32 width, f32 height)
{
    return (f32)side / SDL_max(SDL_max(width, height), 1.0f);
}

/// @brief Tells whether the bytes of an image file are an SVG file's, which is text: they start with < after any spaces.
static bool ImageIsSvg(SHUSlice bytes)
{
    const u8 *data = bytes.data;
    usz first = 0;

    while (first < bytes.size && SDL_isspace(data[first]))
    {
        first++;
    }

    return first < bytes.size && data[first] == '<';
}

/// @brief Parses an SVG file.
/// @return The image, to free with nsvgDelete, or nullptr if out of memory. A text that is not SVG gives an image without a size.
static NSVGimage *ImageParseSvg(SHUSlice bytes)
{
    // nanosvg changes the text it parses, so it gets a copy that ends with a zero
    char *text = SDL_malloc(bytes.size + 1);

    if (text == nullptr)
    {
        return nullptr;
    }

    SDL_memcpy(text, bytes.data, bytes.size);
    text[bytes.size] = '\0';
    NSVGimage *svg = nsvgParse(text, "px", IMAGE_SVG_DPI);
    SDL_free(text);
    return svg;
}

/// @brief Reads the pixels of an image file that is not SVG, red, green, blue and alpha: of a file with frames, the first.
/// @return The pixels, to free with SDL_free, or nullptr if the bytes are not an image.
static u8 *ImageReadPixels(SHUSlice bytes, int *retWidth, int *retHeight)
{
    if (Aseprite_Is(bytes))
    {
        i32 count = 0;
        Aseprite_GetSize(bytes, retWidth, retHeight);
        return Aseprite_Read(bytes, 1, &count, nullptr);
    }

    int channels = 0;
    return stbi_load_from_memory(bytes.data, (int)bytes.size, retWidth, retHeight, &channels, 4);
}

/// @brief Reads the bytes of an image file. Any thread may read.
/// @param scale The scale of the image's own size, when side is 0.
/// @param side The longest side of the picture, in pixels, in place of a scale: an SVG image is drawn so large, and another that is smaller keeps its size; or 0.
/// @return The pixels, ARGB, to free with SDL_DestroySurface, or nullptr if the bytes are not an image.
static SDL_Surface *ImageReadBytes(SHUSlice bytes, f32 scale, i32 side)
{
    if (ImageIsSvg(bytes))
    {
        NSVGimage *svg = ImageParseSvg(bytes);
        return ImageDrawSvg(svg, svg == nullptr || side == 0 ? scale : ImageScaleTo(side, svg->width, svg->height));
    }

    int width = 0;
    int height = 0;
    u8 *pixels = ImageReadPixels(bytes, &width, &height);
    scale = side == 0 ? scale : SDL_min(1.0f, ImageScaleTo(side, (f32)width, (f32)height));
    SDL_Surface *surface = pixels == nullptr ? nullptr : ImageFromRgbaPixels(pixels, width, height, scale);
    SDL_free(pixels);
    return surface;
}

/// @brief Makes an image of draw from a surface's pixels, and destroys the surface.
/// @return The image, or nullptr and why in retError.
static void *ImageMake(SDL_Surface *surface, const char **retError)
{
    // draw takes the pixels row after row, without the surface's padding
    SDL_Surface *packed = surface->pitch == surface->w * 4 ? surface : SDL_DuplicateSurface(surface);
    void *image = nullptr;

    if (packed == nullptr)
    {
        ECS_Fail(IMAGE.plugin, retError, "out of memory");
    }
    else
    {
        image = IMAGE.NewImage(surface->w, surface->h, cs(packed->pixels, (usz)surface->w * (usz)surface->h * 4), retError);
    }

    if (packed != surface)
    {
        SDL_DestroySurface(packed);
    }

    SDL_DestroySurface(surface);
    return image;
}

/// @brief Tells why an image that this thread just read from its file's bytes cannot be: stb_image's reason, or for an SVG file, of which nanosvg gives none,
/// that it is not one.
static const char *ImageFailure(SHUSlice bytes)
{
    if (ImageIsSvg(bytes))
    {
        return "not an SVG image";
    }

    if (Aseprite_Is(bytes))
    {
        return "a damaged Aseprite file, or one that is not written to its end";
    }

    return stbi_failure_reason() != nullptr ? stbi_failure_reason() : "not an image";
}

/// @brief Reads a whole file, from a path whose relative form starts at the executable's folder. Free it with SDL_free.
/// @return The bytes, or empty and why in retError if the file cannot be read, or is too large for stb_image.
static SHUSlice ImageReadFile(const char *path, const char **retError)
{
    char *fullPath = nullptr;
    usz size = 0;
    void *file = ECSPath_GetFull(&fullPath, path) ? nullptr : SDL_LoadFile(fullPath, &size);

    if (file == nullptr || size > (usz)SDL_MAX_SINT32)
    {
        ECS_Fail(IMAGE.plugin, retError, "Cannot read the image '%s': %s", fullPath != nullptr ? fullPath : path, file == nullptr ? SDL_GetError() : "the file is too large");
        SDL_free(file);
        ECSPath_Free(fullPath);
        return cs(nullptr, 0);
    }

    ECSPath_Free(fullPath);
    return cs(file, size);
}

/// @brief Checks that an image is read at a scale above 0.
static bool ImageCheckScale(f32 scale)
{
    return ECS_Check(IMAGE.plugin, scale > 0.0f, "An image is read at a scale above 0, not %g.", (double)scale);
}

static void *ImageLoad(const char *path, f32 scale, const char **retError)
{
    *retError = nullptr;
    SHUSlice file = ImageCheckScale(scale) ? ImageReadFile(path, retError) : cs(nullptr, 0);

    if (file.data == nullptr)
    {
        return nullptr;
    }

    SDL_Surface *surface = ImageReadBytes(file, scale, 0);

    if (surface == nullptr)
    {
        ECS_Fail(IMAGE.plugin, retError, "Cannot read the image '%s': %s", path, ImageFailure(file));
    }

    SDL_free(file.data);
    return surface == nullptr ? nullptr : ImageMake(surface, retError);
}

static void ImageFileSize(const char *path, i32 *retWidth, i32 *retHeight, const char **retError)
{
    *retError = nullptr;
    int width = 0;
    int height = 0;
    SHUSlice file = ImageReadFile(path, retError);

    if (file.data != nullptr && ImageIsSvg(file))
    {
        NSVGimage *svg = ImageParseSvg(file);
        width = svg == nullptr ? 0 : (int)SDL_ceilf(svg->width);
        height = svg == nullptr ? 0 : (int)SDL_ceilf(svg->height);
        nsvgDelete(svg);
    }
    else if (file.data != nullptr && Aseprite_Is(file))
    {
        Aseprite_GetSize(file, &width, &height);
    }
    else if (file.data != nullptr)
    {
        int channels = 0;
        (void)stbi_info_from_memory(file.data, (int)file.size, &width, &height, &channels);
    }

    bool known = width > 0 && height > 0;
    *retWidth = known ? width : 0;
    *retHeight = known ? height : 0;

    if (file.data != nullptr && !known)
    {
        ECS_Fail(IMAGE.plugin, retError, "Cannot read the image '%s': %s", path, ImageFailure(file));
    }

    SDL_free(file.data);
}

static void *ImageDecode(SHUSlice bytes, f32 scale, const char **retError)
{
    *retError = nullptr;

    if (!ImageCheckScale(scale) || !ECS_Check(IMAGE.plugin, bytes.size > 0 && bytes.size <= (usz)SDL_MAX_SINT32, "An image is read from bytes that are there, not %llu of them.", (unsigned long long)bytes.size))
    {
        return nullptr;
    }

    SDL_Surface *surface = ImageReadBytes(bytes, scale, 0);

    if (surface == nullptr)
    {
        ECS_Fail(IMAGE.plugin, retError, "Cannot read an image from bytes: %s", ImageFailure(bytes));
        return nullptr;
    }

    return ImageMake(surface, retError);
}

/// @brief Reads a thumbnail's file into its picture, or why it cannot.
static void ImageReadThumbnailFile(ImageThumbnail *thumbnail)
{
    usz size = 0;
    void *file = SDL_LoadFile(thumbnail->path, &size);

    if (file == nullptr || size > (usz)SDL_MAX_SINT32)
    {
        SDL_strlcpy(thumbnail->reason, file == nullptr ? SDL_GetError() : "the file is too large", sizeof(thumbnail->reason));
        SDL_free(file);
        return;
    }

    thumbnail->surface = ImageReadBytes(cs(file, size), 1.0f, thumbnail->side);

    if (thumbnail->surface == nullptr)
    {
        SDL_strlcpy(thumbnail->reason, ImageFailure(cs(file, size)), sizeof(thumbnail->reason));
    }

    SDL_free(file);
}

/// @brief Reads a thumbnail on one of the core's worker threads, where this plugin's SDL keeps its last error, which nothing else would free there.
static void ImageReadThumbnail(void *data)
{
    ImageReadThumbnailFile(data);
    SDL_CleanupTLS();
}

/// @brief Gives a thumbnail that was read to its function, on the main thread, and frees it.
/// @param dropped Whether it was not read, because the plugin stops.
static void ImageGiveThumbnail(void *data, bool dropped)
{
    ImageThumbnail *thumbnail = data;
    ImageDoneFunction Done = thumbnail->Done;
    thumbnail->Done = nullptr;

    if (Done != nullptr && !dropped)
    {
        const char *error = nullptr;
        void *image = nullptr;

        if (thumbnail->surface == nullptr)
        {
            ECS_Fail(IMAGE.plugin, &error, "Cannot read the image '%s': %s", thumbnail->path, thumbnail->reason);
        }
        else
        {
            image = ImageMake(thumbnail->surface, &error);
            thumbnail->surface = nullptr;
        }

        Done(image, error, thumbnail);
    }

    ECSService_ReleaseCallback((ECSFunction)Done);
    ECSHandle_Forget(thumbnail);
    SDL_DestroySurface(thumbnail->surface);
    ECSPath_Free(thumbnail->path);
    SDL_free(thumbnail);
}

static void *ImageLoadThumbnail(const char *path, i32 side, ImageDoneFunction Done, const char **retError)
{
    *retError = nullptr;
    ImageThumbnail *thumbnail = nullptr;

    if (ECS_Check(IMAGE.plugin, side > 0, "A thumbnail's longest side is above 0, not %d.", side) && ECS_Check(IMAGE.plugin, Done != nullptr, "A thumbnail needs a function that gets it."))
    {
        thumbnail = SDL_calloc(1, sizeof(ImageThumbnail));

        if (thumbnail == nullptr || ECSPath_GetFull(&thumbnail->path, path))
        {
            ECS_Fail(IMAGE.plugin, retError, "Cannot read the image '%s': out of memory", path);
            SDL_free(thumbnail);
            thumbnail = nullptr;
        }
    }

    if (thumbnail == nullptr)
    {
        ECSService_ReleaseCallback((ECSFunction)Done);
        return nullptr;
    }

    thumbnail->side = side;
    thumbnail->Done = Done;

    if (ECS_RunInBackground(IMAGE.plugin, ImageReadThumbnail, ImageGiveThumbnail, thumbnail))
    {
        ECS_Fail(IMAGE.plugin, retError, "Cannot read the image '%s': no thread takes the work", path);
        ImageGiveThumbnail(thumbnail, true);
        return nullptr;
    }

    return thumbnail;
}

static void ImageStopThumbnail(void *thumbnailHandle)
{
    ImageThumbnail *thumbnail = thumbnailHandle;

    // the worker thread may read it now, so it is freed when its work is done
    ECSService_ReleaseCallback((ECSFunction)thumbnail->Done);
    thumbnail->Done = nullptr;
    ECSHandle_Forget(thumbnail);
}

/// @brief Adds a frame to a list of frames: a table of its image and the seconds it shows for.
static SHUResult ImageAddFrame(ECSValue *frames, void *image, f64 seconds)
{
    ECSValue *frame = nullptr;
    ECSValue *field = nullptr;
    SHU_ReturnResult(ECSValue_AddListItem(frames, &frame));
    ECSValue_SetTable(frame);
    SHU_ReturnResult(ECSValue_SetTableField(frame, "image", &field));
    SHU_ReturnResult(ECSValue_SetHandle(field, "draw.image", image));
    SHU_ReturnResult(ECSValue_SetTableField(frame, "seconds", &field));
    ECSValue_SetNumber(field, seconds);
    return SHUResult_Ok;
}

/// @brief Skips a GIF's sub-blocks: each starts with its size, and an empty one ends them.
/// @return Where the sub-blocks end, or size if the data ends first.
static usz ImageGifSkipBlocks(const u8 *data, usz size, usz offset)
{
    while (offset < size && data[offset] != 0)
    {
        offset += 1 + (usz)data[offset];
    }

    return offset < size ? offset + 1 : size;
}

/// @brief Makes every frame of a GIF that restores the frame before it restore the background instead, in place.
/// stb_image reads the frame two back from before its buffer for that disposal, so a file could make it read memory it does not own;
/// for stb, restoring the background means restoring what showed before the frame, which is the same.
/// @return How many frames the GIF has.
static int ImageGifAvoidPrevious(u8 *data, usz size)
{
    int count = 0;

    // the header, then the logical screen, with the global colour table if its flag is set
    if (size < 13 || SDL_memcmp(data, "GIF", 3) != 0)
    {
        return 0;
    }

    usz offset = 13 + (((unsigned)data[10] & 0x80U) != 0 ? 3 * ((usz)2U << ((unsigned)data[10] & 0x07U)) : 0);

    while (offset < size)
    {
        if (data[offset] == 0x21 && offset + 1 < size)
        {
            // a graphic control extension: its first sub-block has 4 bytes, and its first byte holds the disposal in bits 2 to 4
            if (data[offset + 1] == 0xF9 && offset + 3 < size && data[offset + 2] == 4 && (((unsigned)data[offset + 3] >> 2U) & 0x07U) == 3)
            {
                data[offset + 3] = (u8)(((unsigned)data[offset + 3] & ~0x1CU) | (2U << 2U));
            }

            offset = ImageGifSkipBlocks(data, size, offset + 2);
        }
        else if (data[offset] == 0x2C && offset + 10 < size)
        {
            // an image: its descriptor, its local colour table if its flag is set, the size of its codes, then its data
            count++;
            unsigned flags = data[offset + 9];
            offset += 10 + ((flags & 0x80U) != 0 ? 3 * ((usz)2U << (flags & 0x07U)) : 0) + 1;
            offset = ImageGifSkipBlocks(data, size, offset);
        }
        else
        {
            // the trailer, or data that stb stops at too
            break;
        }
    }

    return count;
}

/// @brief Tells whether a file may hold several frames, by its name.
static bool ImageHasFrames(const char *path)
{
    return ImageEndsWith(path, ".gif") || ImageEndsWith(path, ".aseprite") || ImageEndsWith(path, ".ase");
}

/// @brief Reads the frames of an animated GIF's or an Aseprite file's bytes, which it may change. Any thread may read.
/// @param most The most pixels that all frames may have together, or 0 for no limit.
/// @return The frames, whose pixels are nullptr if the bytes cannot be read; free both lists with SDL_free.
static ImageFrames ImageReadFrames(SHUSlice file, i64 most)
{
    ImageFrames frames = {0};
    int channels = 0;
    const bool aseprite = Aseprite_Is(file);
    const int count = aseprite ? Aseprite_CountFrames(file) : ImageGifAvoidPrevious(file.data, file.size);

    if (aseprite)
    {
        Aseprite_GetSize(file, &frames.width, &frames.height);
    }
    else if (most > 0 && !stbi_info_from_memory(file.data, (int)file.size, &frames.width, &frames.height, &channels))
    {
        return frames;
    }

    if (most > 0 && (i64)frames.width * frames.height * count > most)
    {
        frames.why = "its frames are too large to be read in the background";
        return frames;
    }

    frames.pixels = aseprite ? Aseprite_Read(file, SDL_MAX_SINT32, &frames.count, &frames.delays)
                             : stbi_load_gif_from_memory(file.data, (int)file.size, &frames.delays, &frames.width, &frames.height, &frames.count, &channels, 4);
    return frames;
}

/// @brief Makes images of draw of the frames that were read, and frees them.
/// @param retFrames Set to the list of frames, or to nil if one cannot be made, which fails them all.
static void ImageMakeFrames(ImageFrames *frames, const char *path, f32 scale, ECSValue *retFrames, const char **retError)
{
    ECSValue_SetTable(retFrames);

    for (int i = 0; i < frames->count; i++)
    {
        SDL_Surface *surface = ImageFromRgbaPixels(frames->pixels + (usz)i * (usz)frames->width * (usz)frames->height * 4, frames->width, frames->height, scale);
        void *image = surface == nullptr ? nullptr : ImageMake(surface, retError);

        if (image == nullptr || ImageAddFrame(retFrames, image, frames->delays == nullptr ? 0.0 : (f64)frames->delays[i] / 1000.0) != SHUResult_Ok)
        {
            ECSValue_SetNil(retFrames);
            ECS_Fail(IMAGE.plugin, retError, "Cannot make frame %d of the image '%s': %s", i + 1, path, *retError != nullptr ? *retError : "out of memory");
            break;
        }
    }

    SDL_free(frames->delays);
    SDL_free(frames->pixels);
    *frames = (ImageFrames){0};
}

/// @brief Adds an image file that is no animation to a list of frames, as one frame of 0 seconds.
static void ImageLoadOneFrame(const char *path, f32 scale, ECSValue *retFrames, const char **retError)
{
    void *image = ImageLoad(path, scale, retError);

    if (image == nullptr)
    {
        return;
    }

    ECSValue_SetTable(retFrames);

    if (ImageAddFrame(retFrames, image, 0.0) != SHUResult_Ok)
    {
        ECSValue_SetNil(retFrames);
        ECS_Fail(IMAGE.plugin, retError, "out of memory");
    }
}

/// @brief Reads the frames of an animated GIF or an Aseprite file into new images of draw, each with the seconds it shows for; any other image file gives one
/// frame of 0 seconds. The frames are a list; a file that cannot be read gives nil, and why in retError.
static void ImageLoadFrames(const char *path, f32 scale, ECSValue *retFrames, const char **retError)
{
    ECSValue_SetNil(retFrames);
    *retError = nullptr;

    if (!ImageHasFrames(path))
    {
        ImageLoadOneFrame(path, scale, retFrames, retError);
        return;
    }

    SHUSlice file = ImageCheckScale(scale) ? ImageReadFile(path, retError) : cs(nullptr, 0);

    if (file.data == nullptr)
    {
        return;
    }

    ImageFrames frames = ImageReadFrames(file, 0);

    if (frames.pixels == nullptr)
    {
        ECS_Fail(IMAGE.plugin, retError, "Cannot read the image '%s': %s", path, ImageFailure(file));
        SDL_free(frames.delays);
    }
    else
    {
        ImageMakeFrames(&frames, path, scale, retFrames, retError);
    }

    SDL_free(file.data);
}

/// @brief Reads an animation's file into its frames, or why it cannot, on one of the core's worker threads, where this plugin's SDL keeps its last error,
/// which nothing else would free there.
static void ImageReadAnimation(void *data)
{
    ImageAnimation *animation = data;
    usz size = 0;
    void *file = SDL_LoadFile(animation->path, &size);

    if (file == nullptr || size > (usz)SDL_MAX_SINT32)
    {
        SDL_strlcpy(animation->reason, file == nullptr ? SDL_GetError() : "the file is too large", sizeof(animation->reason));
    }
    else
    {
        animation->frames = ImageReadFrames(cs(file, size), IMAGE_MOST_FRAMES_PIXELS);

        if (animation->frames.pixels == nullptr)
        {
            SDL_strlcpy(animation->reason, animation->frames.why != nullptr ? animation->frames.why : ImageFailure(cs(file, size)), sizeof(animation->reason));
        }
    }

    SDL_free(file);
    SDL_CleanupTLS();
}

/// @brief Gives an animation that was read to its function, on the main thread, and frees it.
/// @param dropped Whether it was not read, because the plugin stops.
static void ImageGiveAnimation(void *data, bool dropped)
{
    ImageAnimation *animation = data;
    ECSValue *frames = nullptr;

    if (!dropped && !ECSValue_Create(&frames))
    {
        const char *error = nullptr;

        if (animation->frames.pixels == nullptr)
        {
            ECS_Fail(IMAGE.plugin, &error, "Cannot read the image '%s': %s", animation->path, animation->reason);
        }
        else
        {
            ImageMakeFrames(&animation->frames, animation->path, 1.0f, frames, &error);
        }

        animation->Done(frames, error);
        ECSValue_Destroy(&frames);
    }

    ECSService_ReleaseCallback((ECSFunction)animation->Done);
    SDL_free(animation->frames.delays);
    SDL_free(animation->frames.pixels);
    ECSPath_Free(animation->path);
    SDL_free(animation);
}

static bool ImageLoadAnimation(const char *path, ImageAnimatedFunction Done, const char **retError)
{
    *retError = nullptr;

    if (!ECS_Check(IMAGE.plugin, Done != nullptr, "An animation needs a function that gets it.") || !ImageHasFrames(path))
    {
        ECSService_ReleaseCallback((ECSFunction)Done);
        return false;
    }

    ImageAnimation *animation = SDL_calloc(1, sizeof(ImageAnimation));

    if (animation == nullptr || ECSPath_GetFull(&animation->path, path))
    {
        ECS_Fail(IMAGE.plugin, retError, "Cannot read the image '%s': out of memory", path);
        ECSService_ReleaseCallback((ECSFunction)Done);
        SDL_free(animation);
        return false;
    }

    animation->Done = Done;

    if (ECS_RunInBackground(IMAGE.plugin, ImageReadAnimation, ImageGiveAnimation, animation))
    {
        ECS_Fail(IMAGE.plugin, retError, "Cannot read the image '%s': no thread takes the work", path);
        ImageGiveAnimation(animation, true);
        return false;
    }

    return true;
}

/// @brief The file formats image writes.
typedef enum ImageFormat
{
    ImageFormat_Png,
    ImageFormat_Jpg,
    ImageFormat_Bmp,
    ImageFormat_Tga,
    ImageFormat_Count, // no format
} ImageFormat;

/// @brief Finds the format that an extension names, in any case and without its dot.
static ImageFormat ImageFindFormat(const char *extension)
{
    const struct
    {
        const char *extension;
        ImageFormat format;
    } formats[] = {{"png", ImageFormat_Png}, {"jpg", ImageFormat_Jpg}, {"jpeg", ImageFormat_Jpg}, {"bmp", ImageFormat_Bmp}, {"tga", ImageFormat_Tga}};

    for (usz i = 0; i < SDL_arraysize(formats); i++)
    {
        if (SDL_strcasecmp(extension, formats[i].extension) == 0)
        {
            return formats[i].format;
        }
    }

    return ImageFormat_Count;
}

/// @brief Adds a part of a file that stb_image_write writes to an stb_ds array; a stbi_write_func.
static void ImageAddBytes(void *context, void *data, int size)
{
    u8 **bytes = context;

    if (size > 0)
    {
        SDL_memcpy(arraddnptr(*bytes, (usz)size), data, (usz)size);
    }
}

/// @brief Writes an image as a file's bytes.
/// @return The bytes, an stb_ds array, which the caller frees with arrfree, or nullptr without memory.
static u8 *ImageWrite(void *image, ImageFormat format)
{
    i32 width = 0;
    i32 height = 0;
    IMAGE.ImageSize(image, &width, &height);
    SHUSlice argb = IMAGE.ImagePixels(image);

    // stb_image_write takes the bytes red, green, blue and alpha, in that order
    u8 *rgba = SDL_malloc(argb.size);
    u8 *bytes = nullptr;
    bool written = rgba != nullptr && SDL_ConvertPixels(width, height, SDL_PIXELFORMAT_ARGB8888, argb.data, width * 4, SDL_PIXELFORMAT_RGBA32, rgba, width * 4);

    switch (written ? format : ImageFormat_Count)
    {
    case ImageFormat_Png:
        written = stbi_write_png_to_func(ImageAddBytes, &bytes, width, height, 4, rgba, width * 4) != 0;
        break;
    case ImageFormat_Jpg:
        written = stbi_write_jpg_to_func(ImageAddBytes, &bytes, width, height, 4, rgba, IMAGE_JPG_QUALITY) != 0;
        break;
    case ImageFormat_Bmp:
        written = stbi_write_bmp_to_func(ImageAddBytes, &bytes, width, height, 4, rgba) != 0;
        break;
    case ImageFormat_Tga:
        written = stbi_write_tga_to_func(ImageAddBytes, &bytes, width, height, 4, rgba) != 0;
        break;
    default:
        break;
    }

    SDL_free(rgba);

    if (!written)
    {
        arrfree(bytes);
    }

    return bytes;
}

static SHUSlice ImageEncode(void *image, const char *format, const char **retError)
{
    *retError = nullptr;
    arrfree(IMAGE.encoded);
    ImageFormat chosen = ImageFindFormat(format);

    if (!ECS_Check(IMAGE.plugin, chosen != ImageFormat_Count, "An image is written as png, jpg, jpeg, bmp or tga, not '%s'.", format))
    {
        return (SHUSlice){0};
    }

    IMAGE.encoded = ImageWrite(image, chosen);

    if (IMAGE.encoded == nullptr)
    {
        ECS_Fail(IMAGE.plugin, retError, "out of memory");
    }

    return (SHUSlice){.data = IMAGE.encoded, .size = arrlenu(IMAGE.encoded)};
}

static bool ImageSave(void *image, const char *path, const char **retError)
{
    *retError = nullptr;
    const char *dot = SDL_strrchr(path, '.');
    ImageFormat format = dot == nullptr ? ImageFormat_Count : ImageFindFormat(dot + 1);

    if (!ECS_Check(IMAGE.plugin, format != ImageFormat_Count, "An image is written to a .png, .jpg, .jpeg, .bmp or .tga file, not '%s'.", path))
    {
        return false;
    }

    // SDL opens the file, as on Windows C's own functions know few of a name's letters
    u8 *bytes = ImageWrite(image, format);
    char *fullPath = nullptr;
    bool saved = bytes != nullptr && ECSPath_GetFull(&fullPath, path) == SHUResult_Ok && SDL_SaveFile(fullPath, bytes, arrlenu(bytes));

    if (!saved)
    {
        ECS_Fail(IMAGE.plugin, retError, "Cannot write the image '%s': %s", fullPath != nullptr ? fullPath : path, fullPath != nullptr ? SDL_GetError() : "out of memory");
    }

    ECSPath_Free(fullPath);
    arrfree(bytes);
    return saved;
}

/// @brief Frees what the plugin keeps; the Destroy function of the plugin.
static void ImageDestroy(void *data)
{
    (void)data;
    arrfree(IMAGE.encoded);
    SDL_Quit();
}

/// @brief Registers a kind of file that the plugin reads with fs, so tools such as a files panel and a viewer know its files (OpenECS-std DESIGN 10).
/// @param fields The kind's texts, each its field's name and its text, such as {"name", "image"}.
/// @param extensions The endings of its files, in lower case and without the dot.
static SHUResult ImageRegisterKind(ECSPlugin plugin, const char *const (*fields)[2], usz fieldCount, const char *const *extensions, usz extensionCount)
{
    void (*RegisterKind)(const ECSValue *kind, void (*open)(const char *path), bool (*make)(const char *path, const char **retError)) = nullptr;
    SHU_ReturnResult(ECSService_GetFunction(plugin, (ECSFunction *)&RegisterKind, "fs.registerKind",
                                            "void(value<fs.Kind> kind, keep fn<void(string path)> open, keep fn<bool(string path, out string error)> make)"));
    ECSValue *kind = nullptr;
    SHU_ReturnResult(ECSValue_Create(&kind));
    SHUResult result = SHUResult_Ok;

    for (usz i = 0; !result && i < fieldCount; i++)
    {
        ECSValue *field = nullptr;
        result = ECSValue_SetTableField(kind, fields[i][0], &field);
        result = result ? result : ECSValue_SetString(field, fields[i][1]);
    }

    ECSValue *list = nullptr;
    result = result ? result : ECSValue_SetTableField(kind, "extensions", &list);

    for (usz i = 0; !result && i < extensionCount; i++)
    {
        ECSValue *item = nullptr;
        result = ECSValue_AddListItem(list, &item);
        result = result ? result : ECSValue_SetString(item, extensions[i]);
    }

    // a kind that is not valid is a misuse, which fails the plugin's Init
    if (!result)
    {
        RegisterKind(kind, nullptr, nullptr);
    }

    ECSValue_Destroy(&kind);
    return result;
}

#pragma endregion Source Only

SHUResult ECSPlugin_Init(ECSPlugin plugin)
{
    const ECSPluginDesc desc = {.Destroy = ImageDestroy};
    SHU_ReturnResult(ECSPlugin_Register(plugin, &desc));
    IMAGE.plugin = plugin;

    const char *const kind[][2] = {{"name", "image"}, {"label", "Image"}, {"icon", "fileImage"}, {"view", "image"}};
    const char *const extensions[] = {"png", "jpg", "jpeg", "gif", "bmp", "tga", "psd", "hdr", "pnm", "pgm", "ppm", "svg", "aseprite", "ase"};
    SHU_ReturnResult(ImageRegisterKind(plugin, kind, SDL_arraysize(kind), extensions, SDL_arraysize(extensions)));
    SHU_ReturnResult(ECSService_GetFunction(plugin, (ECSFunction *)&IMAGE.NewImage, "draw.newImage", "handle<draw.image>(int width, int height, buffer pixels, out string error)"));
    SHU_ReturnResult(ECSService_GetFunction(plugin, (ECSFunction *)&IMAGE.ImageSize, "draw.imageSize", "void(handle<draw.image> image, out int width, out int height)"));
    SHU_ReturnResult(ECSService_GetFunction(plugin, (ECSFunction *)&IMAGE.ImagePixels, "draw.imagePixels", "buffer(handle<draw.image> image)"));

    // a thumbnail whose handle is dropped is read all the same, and its function gets it, so there is nothing to destroy
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "thumbnail", nullptr));

    SHU_ReturnResult(ECSService_RegisterFunction(plugin, "load", (ECSFunction)ImageLoad, "handle<draw.image>(string path, float scale, out string error)",
                                                 "Read an image file into an image of draw, at a scale of its own size; an SVG file is drawn sharp at that scale\n"
                                                 "@param path The file's path, PNG, JPG, GIF, BMP, TGA, PSD, HDR, PNM, SVG or Aseprite, of which, as of a GIF, the first frame is read; a relative path starts at the executable's folder\n"
                                                 "@param scale The scale of the file's own size, above 0; 1 keeps its size, and an SVG file's size is its own at 96 dots per inch\n"
                                                 "@param error Why the file cannot be read; nothing if it was\n"
                                                 "@return A new image; nothing if the file cannot be read"));

    SHU_ReturnResult(ECSService_RegisterFunction(plugin, "size", (ECSFunction)ImageFileSize, "void(string path, out int width, out int height, out string error)",
                                                 "Read the size of an image file alone, which is quicker than its pixels\n"
                                                 "@param path The file's path, as load takes it\n"
                                                 "@param width The image's own width in pixels, an SVG file's at 96 dots per inch, as load reads it at a scale of 1; 0 if the file cannot be read\n"
                                                 "@param height The image's own height in pixels\n"
                                                 "@param error Why the file cannot be read; nothing if it was"));

    SHU_ReturnResult(ECSService_RegisterFunction(plugin, "loadThumbnail", (ECSFunction)ImageLoadThumbnail,
                                                 "handle<image.thumbnail>(string path, int side, keep fn<void(handle<draw.image>? image, string error, handle<image.thumbnail> thumbnail)> done, out string error)",
                                                 "Read an image file in the background into a small image of draw, such as a tile of a panel of files, which done gets\n"
                                                 "@param path The file's path, as load takes it\n"
                                                 "@param side The longest side that the image may have, in pixels, more than 0: a larger file is made smaller, a smaller one keeps its size, and an SVG file is drawn so large\n"
                                                 "@param done Called once, on the main thread, when the file is read or cannot be: its image is the new image, or nothing, its error why the file cannot be read, or nothing, and its thumbnail the one that loadThumbnail gave, by which a C plugin tells those that it waits for apart\n"
                                                 "@param error Why the file is not being read, such as memory that runs out; nothing if it is\n"
                                                 "@return The thumbnail that is being read, until done is called; nothing if none is"));

    SHU_ReturnResult(ECSService_RegisterFunction(plugin, "stopThumbnail", (ECSFunction)ImageStopThumbnail, "void(handle<image.thumbnail> thumbnail)",
                                                 "Stop waiting for a thumbnail: its done is not called; a C plugin stops those that it waits for in its Destroy\n"
                                                 "@param thumbnail The thumbnail, whose done was not called yet; its handle is not used again"));
    SHU_ReturnResult(ECSHandle_AddMethod(plugin, "thumbnail", "stop", "stopThumbnail"));

    SHU_ReturnResult(ECSService_RegisterFunction(plugin, "decode", (ECSFunction)ImageDecode, "handle<draw.image>(buffer bytes, float scale, out string error)",
                                                 "Read an image from the bytes of its file, such as a PNG file's, into an image of draw, at a scale as load does\n"
                                                 "@param bytes The whole file's bytes, not empty; bytes that start with < after any spaces are read as SVG\n"
                                                 "@param scale The scale of the image's own size, above 0; 1 keeps its size\n"
                                                 "@param error Why the bytes cannot be read, such as when they are not an image; nothing if they were\n"
                                                 "@return A new image; nothing if the bytes cannot be read"));

    SHU_ReturnResult(ECSService_RegisterFunction(plugin, "loadFrames", (ECSFunction)ImageLoadFrames, "void(string path, float scale, out value<image.Frame[]?> frames, out string error)",
                                                 "Read the frames of an animated GIF or an Aseprite file into images of draw, each a table of its image and the seconds it shows for; another image file gives one frame\n"
                                                 "@param path The file's path, as load takes it\n"
                                                 "@param scale The scale of each frame's own size, above 0, as load takes it\n"
                                                 "@param frames Set to the list of frames in order, each with its new image and the seconds it shows for, 0 for a file of another kind; nothing if the file cannot be read\n"
                                                 "@param error Why the file cannot be read; nothing if it was"));

    SHU_ReturnResult(ECSService_RegisterFunction(plugin, "loadAnimation", (ECSFunction)ImageLoadAnimation,
                                                 "bool(string path, keep fn<void(value<image.Frame[]?> frames, string error)> done, out string error)",
                                                 "Read the frames of an animated GIF or an Aseprite file in the background, as loadFrames does, such as to play a file that a user picks\n"
                                                 "@param path The file's path, as load takes it\n"
                                                 "@param done Called once, on the main thread, when the file is read or cannot be: its frames are the list, each of the file's own size, or nothing, and its error why there are none, such as frames of more than 32 million pixels together\n"
                                                 "@param error Why the file is not being read, such as memory that runs out; nothing if it is, or if it is another kind of file\n"
                                                 "@return Whether it is being read; false for another kind of image file, which has one picture, and done is never called"));

    SHU_ReturnResult(ECSService_RegisterFunction(plugin, "encode", (ECSFunction)ImageEncode, "buffer(handle<draw.image> image, string format, out string error)",
                                                 "Write an image of draw as the bytes of a file, which decode reads, such as to send it to another program\n"
                                                 "@param image The image to write, which is left as it is\n"
                                                 "@param format The file's format: png, jpg, jpeg, bmp or tga; a JPG file is written at a quality of 90 in 100\n"
                                                 "@param error Why there are no bytes, such as memory that runs out; nothing if there are\n"
                                                 "@return The file's bytes, kept until the next encode"));

    return ECSService_RegisterFunction(plugin, "save", (ECSFunction)ImageSave, "bool(handle<draw.image> image, string path, out string error)",
                                       "Write an image of draw to a file, in the format its extension names: .png, .jpg, .jpeg, .bmp or .tga\n"
                                       "@param image The image to write, which is left as it is\n"
                                       "@param path The file's path, replaced if it is there; a relative path starts at the executable's folder, and a JPG file is written at a quality of 90 in 100\n"
                                       "@param error Why the file cannot be written; nothing if it was\n"
                                       "@return Whether the file was written");
}
