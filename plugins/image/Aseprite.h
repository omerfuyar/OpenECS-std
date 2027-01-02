#pragma once

// Aseprite files, .aseprite and .ase, which the image standard plugin reads itself, as no library of its does (DESIGN 6).

#include "OpenECS.h"

/// @brief Tells whether the bytes of an image file are an Aseprite file's, by the numbers that its format starts with.
bool Aseprite_Is(SHUSlice bytes);

/// @brief Reads the size of an Aseprite file's frames alone.
/// @param bytes The file's, which Aseprite_Is knows.
void Aseprite_GetSize(SHUSlice bytes, i32 *retWidth, i32 *retHeight);

/// @brief Gives how many frames an Aseprite file says it has.
/// @param bytes The file's, which Aseprite_Is knows.
i32 Aseprite_CountFrames(SHUSlice bytes);

/// @brief Reads the frames of an Aseprite file, each drawn from its layers that show. Any thread may read.
/// @param bytes The file's, which Aseprite_Is knows.
/// @param most How many frames to read at most, more than 0.
/// @param retCount How many frames there are.
/// @param retDelays Each frame's time in milliseconds, which the caller frees with SDL_free, or nullptr.
/// @return The frames' pixels one after another, red, green, blue and alpha, which the caller frees with SDL_free; or nullptr if the file is damaged, or
/// without memory.
u8 *Aseprite_Read(SHUSlice bytes, i32 most, i32 *retCount, i32 **retDelays);
