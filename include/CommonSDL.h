#pragma once

// What the plugins share that have an SDL of their own started (DESIGN 1.5): mixer, gamepad and notify. It knows nothing of the SDL that OpenECS's core runs
// on, so what the core tells that one, a plugin tells its own here.

#include "OpenECS.h"

#include "SDL3/SDL.h"

/// @brief Starts parts of a plugin's own SDL, and tells it the tool's name and id, which the system shows of a sound or a notification. SDL_Quit ends it, in the plugin's Destroy.
/// @param parts The parts, such as SDL_INIT_AUDIO.
/// @return false if they cannot start, with SDL's error.
static inline bool CommonStartSDL(SDL_InitFlags parts)
{
    // the system's signals, such as the one that ends a program, are the core's to take, and a plugin's code goes when it is reloaded
    SDL_SetHint(SDL_HINT_NO_SIGNAL_HANDLERS, "1");
    SDL_SetAppMetadata(ECSApp_GetName(), nullptr, ECSApp_GetID());
    return SDL_Init(parts);
}

/// @brief Lets a plugin's own SDL read what the system sent it, which it does as it waits for events, and nothing waits for this one's. What it finds reaches
/// the plugin through its event watch, so the events themselves are dropped.
static inline void CommonPumpSDL(void)
{
    SDL_PumpEvents();
    SDL_FlushEvents(SDL_EVENT_FIRST, SDL_EVENT_LAST);
}
