#pragma once

// The few helpers that C's library lacks, for the standard plugins' C files. Each plugin compiles what it uses of them into itself, as it does its libraries
// (DESIGN 1), so no plugin needs another for them. Include it after OpenECS.h, whose shu.h asks the system's headers for strdup, asprintf and their like.

#include "OpenECS.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/// @brief The number of items of an array.
#define COUNT(array) (sizeof(array) / sizeof(*(array)))

/// @brief A value held between two limits.
#define CLAMP(value, min, max) SHUMax((min), SHUMin((value), (max)))

/// @brief Copies a part of a text, up to its end if it is shorter.
/// @return The copy, to free with free, or nullptr if out of memory.
static inline char *CommonCopyText(const char *text, usz length)
{
    length = strnlen(text, length);
    char *copy = malloc(length + 1);

    if (copy != nullptr)
    {
        memcpy(copy, text, length);
        copy[length] = '\0';
    }

    return copy;
}

/// @brief Reads the character at the start of a UTF-8 text, and moves the text past it. A byte that is not UTF-8 is read as U+FFFD, alone.
/// @param text The text, moved past the character.
/// @param length The bytes left of the text, reduced by the character's.
/// @return The character, or 0 at the end of the text or at a zero byte.
static inline u32 CommonReadUtf8(const char **text, usz *length)
{
    const u8 *bytes = (const u8 *)*text;

    if (*length == 0 || bytes[0] == 0)
    {
        return 0;
    }

    const usz size = bytes[0] < 0x80U ? 1 : (bytes[0] & 0xE0U) == 0xC0U ? 2
                                        : (bytes[0] & 0xF0U) == 0xE0U   ? 3
                                        : (bytes[0] & 0xF8U) == 0xF0U   ? 4
                                                                        : 0;
    const u32 smallest[] = {0, 0, 0x80, 0x800, 0x10000}; // a character in more bytes than it needs is not UTF-8
    u32 character = size == 1 ? bytes[0] : size == 0 ? 0
                                                     : bytes[0] & (0xFFU >> (size + 1));
    bool valid = size > 0 && size <= *length;

    for (usz i = 1; valid && i < size; i++)
    {
        valid = (bytes[i] & 0xC0U) == 0x80U;
        character = (character << 6U) | (bytes[i] & 0x3FU);
    }

    valid = valid && character >= smallest[size] && character <= 0x10FFFF && (character < 0xD800 || character > 0xDFFF);
    *text += valid ? size : 1;
    *length -= valid ? size : 1;
    return valid ? character : 0xFFFD;
}

/// @brief Writes a character into a text as UTF-8, at most 4 bytes, with no zero byte after it. One that no text may hold is written as U+FFFD.
/// @return The place after it.
static inline char *CommonWriteUtf8(char *text, u32 character)
{
    if (character > 0x10FFFF || (character >= 0xD800 && character <= 0xDFFF))
    {
        character = 0xFFFD;
    }

    if (character < 0x80)
    {
        *text++ = (char)character;
        return text;
    }

    const u32 size = character < 0x800 ? 2 : character < 0x10000 ? 3
                                                                 : 4;
    *text++ = (char)((0xF00U >> size) | (character >> (6U * (size - 1U))));

    for (u32 i = size - 1U; i > 0; i--)
    {
        *text++ = (char)(0x80U | ((character >> (6U * (i - 1U))) & 0x3FU));
    }

    return text;
}

#ifdef _WIN32
/// @brief Copies a path in UTF-8 into wide characters, as Windows' functions take it.
/// @return The copy, to free with free, or nullptr if out of memory.
static inline wchar_t *CommonWidenPath(const char *path)
{
    usz length = strlen(path);
    wchar_t *widePath = malloc((length + 1) * sizeof(*widePath));

    if (widePath == nullptr)
    {
        return nullptr;
    }

    usz count = 0;

    for (u32 character = CommonReadUtf8(&path, &length); character != 0; character = CommonReadUtf8(&path, &length))
    {
        if (character > 0xFFFF)
        {
            widePath[count++] = (wchar_t)(0xD800U + ((character - 0x10000U) >> 10U));
            widePath[count++] = (wchar_t)(0xDC00U + (character & 0x3FFU));
        }
        else
        {
            widePath[count++] = (wchar_t)character;
        }
    }

    widePath[count] = L'\0';
    return widePath;
}
#endif

/// @brief Opens a file by a path in UTF-8, as fopen does; Windows' fopen takes its paths in another encoding. On Windows no program that the tool
/// starts gets the file, as its fopen would let it (DESIGN 20).
static inline FILE *CommonOpenFile(const char *path, const char *mode)
{
#ifdef _WIN32
    wchar_t *widePath = CommonWidenPath(path);
    wchar_t wideMode[8] = {0};
    usz length = 0;

    for (; length < COUNT(wideMode) - 2 && mode[length] != '\0'; length++)
    {
        wideMode[length] = (wchar_t)mode[length];
    }

    // the C library's sign for a file that programs do not inherit
    wideMode[length] = L'N';

    FILE *file = widePath == nullptr ? nullptr : _wfopen(widePath, wideMode);
    free(widePath);
    return file;
#else
    return fopen(path, mode);
#endif
}

/// @brief Reads a whole file.
/// @param path The file's path, in UTF-8.
/// @param retSize Set to its size in bytes.
/// @return Its bytes, with a zero byte after them, to free with free, or nullptr if it cannot be read; errno has why.
static inline char *CommonReadFile(const char *path, usz *retSize)
{
    *retSize = 0;
    FILE *file = CommonOpenFile(path, "rb");

    if (file == nullptr)
    {
        return nullptr;
    }

    usz capacity = 64U << 10U;
    usz size = 0;
    char *bytes = malloc(capacity);

    // it is read until it ends, as not every file tells its size
    while (bytes != nullptr)
    {
        size += fread(bytes + size, 1, capacity - size - 1, file);

        if (feof(file))
        {
            bytes[size] = '\0';
            *retSize = size;
            break;
        }

        capacity *= 2;
        char *grown = ferror(file) ? nullptr : realloc(bytes, capacity);

        if (grown == nullptr)
        {
            free(bytes);
        }

        bytes = grown;
    }

    (void)fclose(file);
    return bytes;
}
