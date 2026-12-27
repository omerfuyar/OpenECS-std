// The fs standard plugin: files and folders (DESIGN 10). It reads and writes files, tells what a path is, lists folders, makes, moves, copies and
// removes files and folders with all in them, moves them to the system's trash, and finds the user's folders, with SDL's filesystem functions.
// It watches folders, and the folders inside them, for changes with inotify on Linux and ReadDirectoryChangesW on Windows, which SDL does not offer, and elsewhere by
// reading the folders again and again.
// It keeps the kinds of file that plugins register: loaders say which files they read, and tools how such files open and are made, so a
// files panel or a viewer asks fs what a file is.

#include "OpenECS.h"

#include "SDL3/SDL.h"

#ifdef __linux__
#include <errno.h>
#include <sys/inotify.h>
#endif

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <shellapi.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#endif

#define STB_DS_IMPLEMENTATION
#include "stbDS.h"

#pragma region Source Only

/// @brief How often, in seconds, the changes of watched folders are read: where there is no inotify or ReadDirectoryChangesW, by reading the folders again.
#if defined(__linux__) || defined(_WIN32)
#define FS_READ_INTERVAL 0.1
#else
#define FS_READ_INTERVAL 0.5
#endif

/// @brief How many reads of changes one call makes at most; the rest waits for the next call.
#define FS_WATCH_READS 8

/// @brief The bytes of changes that one read of a watched folder gives at most on Windows; more are lost, as when it overflows.
#define FS_WATCH_BUFFER 65536

/// @brief The function that hears a change in a watched folder: void(string folder, string name, string change). It is a kept callback (OpenECS DESIGN 10.4).
typedef void (*FsChangedFunction)(const char *folder, const char *name, const char *change);

/// @brief An entry of a watched folder as it was last read, where there is no inotify: a change of its size or time is a change of the file.
typedef struct FsEntry
{
    char *name;
    SDL_Time modified;
    Uint64 size;
    bool folder; // a folder, and not a link to one, which a recursive watch enters
} FsEntry;

/// @brief A folder that a watch reads the changes of: its own folder, and, for a recursive watch, each folder inside it. Windows watches them all with the first, so it has none.
typedef struct FsWatched
{
    char *folder;     // as the watch tells it: the watch's folder and the path inside it, ending with /
    char *fullPath;   // its full path, ending with a separator
    int descriptor;   // inotify's watch, which watches of the same folder share, or -1
    FsEntry *entries; // stb_ds array of its entries as they were last read, sorted by name, where there is no inotify
    bool lost;        // it cannot be watched, so its changes are lost and the folders inside it are not entered
    bool told;        // its watch was told that it is lost
} FsWatched;

/// @brief A watched folder. Its handle is fs.watch.
typedef struct FsWatch
{
    char *folder;   // as it was given, ending with a separator
    char *fullPath; // its full path, ending with a separator
    FsChangedFunction Changed;
    bool recursive;     // the folders inside it are watched too, apart from those whose names start with a dot
    bool stopped;       // stopped while changes were being told; freed after them
    bool gone;          // its folder was removed or can no longer be watched, which it was told once
    FsWatched *folders; // stb_ds array: the watch's folder first, then the folders inside it that a recursive watch reads; empty on Windows
#ifdef _WIN32
    HANDLE directory;      // the folder, opened for ReadDirectoryChangesW, or nullptr
    OVERLAPPED overlapped; // the read of changes that waits for the folder to change
    DWORD *buffer;         // what the read gives: FILE_NOTIFY_INFORMATION records, which start on DWORDs
    bool reading;          // a read waits; false after a read failed
#endif
} FsWatch;

/// @brief The fields of a kind of file that a plugin gives in a text, the kind's own plugin or one that extends it, each by one plugin only.
typedef enum FsField
{
    FsField_Label = 0,
    FsField_Icon,
    FsField_Color,
    FsField_View,
    FsField_Count,
} FsField;

/// @brief The names of the fields, in the order of FsField.
static const char *const FS_FIELDS[FsField_Count] = {"label", "icon", "color", "view"};

/// @brief The function that opens a file of a kind: void(string path). It is a kept callback (OpenECS DESIGN 10.4).
typedef void (*FsOpenFunction)(const char *path);

/// @brief The function that makes a new file of a kind: bool(string path, out string error). It is a kept callback (OpenECS DESIGN 10.4).
typedef bool (*FsMakeFunction)(const char *path, const char **retError);

/// @brief What one plugin gives a kind of file: the kind's own fields, or another plugin's extension of them.
typedef struct FsGiven
{
    char *owner;                 // the plugin that gave them, which takes them away when it stops
    char *kind;                  // the kind's name
    char *fields[FsField_Count]; // each text, or nullptr when this plugin does not give it
    FsOpenFunction Open;         // or nullptr
    FsMakeFunction Make;         // or nullptr
} FsGiven;

/// @brief A kind of file, which a plugin registered: the files that it holds, and its own fields (DESIGN 10).
typedef struct FsKind
{
    FsGiven given;     // its own fields; its owner is the first part of its name
    char *folder;      // the folder that it holds files of, wherever it is in a path: empty, or a path ending with /
    char **extensions; // stb_ds array of the endings it holds, in lower case and without the dot; empty for a kind of folders
    char **names;      // stb_ds array of the names of the files or folders it holds, in any folder inside its folder, before any ending's kind
    bool folders;      // it holds folders, not files: those directly inside its folder, or those of its names
} FsKind;

static struct
{
    ECSPlugin plugin;
    int inotify;       // -1 until the first watch
    FsWatch **watches; // stb_ds array
    ECSTimer timer;    // reads the changes while a folder is watched
    bool telling;      // the changes are being told, so stopped watches wait to be freed

    FsKind **kinds;                 // stb_ds array: the registered kinds of file
    FsGiven **extensions;           // stb_ds array: what plugins give other plugins' kinds, also before the kind is registered
    ECSSubscription pluginsChanged; // takes away what a plugin that stopped gave
    SDL_AtomicInt writes;           // counts the files that fs.write writes, so each temporary file has a name of its own, also between threads
    char *current;                  // the working folder that fs.currentFolder last gave, kept until the next call
} FILESYSTEM = {.inotify = -1};

/// @brief The separator that a folder's path needs at its end: none if it has one, or /.
static const char *FsMissingSeparator(const char *folder)
{
    usz length = SDL_strlen(folder);
    return length > 0 && ECSPath_IsSeparator(folder[length - 1]) ? "" : "/";
}

static const char *FsTypeName(SDL_PathType type)
{
    switch (type)
    {
    case SDL_PATHTYPE_FILE:
        return "file";
    case SDL_PATHTYPE_DIRECTORY:
        return "folder";
    default:
        return "other";
    }
}

/// @brief Makes a value a table of what a path is: its type, its size in bytes, and when it was last changed, in seconds since 1970.
static SHUResult FsFillInfo(ECSValue *retInfo, const SDL_PathInfo *info)
{
    ECSValue *field = nullptr;
    ECSValue_SetTable(retInfo);
    SHU_ReturnResult(ECSValue_SetTableField(retInfo, "type", &field));
    SHU_ReturnResult(ECSValue_SetString(field, FsTypeName(info->type)));
    SHU_ReturnResult(ECSValue_SetTableField(retInfo, "size", &field));
    ECSValue_SetInteger(field, (i64)info->size);
    SHU_ReturnResult(ECSValue_SetTableField(retInfo, "modified", &field));
    ECSValue_SetNumber(field, (f64)info->modify_time / (f64)SDL_NS_PER_SECOND);
    return SHUResult_Ok;
}

static void FsInfo(const char *path, ECSValue *retInfo)
{
    char *fullPath = nullptr;
    SDL_PathInfo info = {0};

    if (ECSPath_GetFull(&fullPath, path) || !SDL_GetPathInfo(fullPath, &info) || FsFillInfo(retInfo, &info) != SHUResult_Ok)
    {
        ECSValue_SetNil(retInfo);
    }

    ECSPath_Free(fullPath);
}

static int SDLCALL FsCompareNames(const void *first, const void *second)
{
    return SDL_strcmp(*(char *const *)first, *(char *const *)second);
}

/// @brief Makes a value the list of the entries of a folder, sorted by name: each a table of its name and its info.
static SHUResult FsFillEntries(const char *folder, char **names, int count, ECSValue *retEntries)
{
    ECSValue_SetTable(retEntries);
    SDL_qsort(names, (size_t)count, sizeof(char *), FsCompareNames);

    for (int i = 0; i < count; i++)
    {
        char *path = nullptr;
        SDL_PathInfo info = {0};
        ECSValue *item = nullptr;
        ECSValue *name = nullptr;

        if (SDL_asprintf(&path, "%s/%s", folder, names[i]) < 0)
        {
            return SHUResult_ErrAllocation;
        }

        bool found = SDL_GetPathInfo(path, &info);
        SDL_free(path);

        if (!found)
        {
            continue;
        }

        SHU_ReturnResult(ECSValue_AddListItem(retEntries, &item));
        SHU_ReturnResult(FsFillInfo(item, &info));
        SHU_ReturnResult(ECSValue_SetTableField(item, "name", &name));
        SHU_ReturnResult(ECSValue_SetString(name, names[i]));
    }

    return SHUResult_Ok;
}

/// @brief Fails a call, as ECS_Fail does, with SDL's message, or a plain one when SDL has none.
static void FsFail(const char **retError)
{
    const char *message = SDL_GetError();
    ECS_Fail(FILESYSTEM.plugin, retError, "%s", message[0] != '\0' ? message : "the path is not valid");
}

static void FsList(const char *path, const char *pattern, ECSValue *retEntries, const char **retError)
{
    char *fullPath = nullptr;
    int count = 0;
    SDL_ClearError();

    // an empty pattern matches every name; a star stops at a slash, so the list holds the folder's own entries, not those of its folders
    char **names = ECSPath_GetFull(&fullPath, path) ? nullptr : SDL_GlobDirectory(fullPath, pattern[0] == '\0' ? "*" : pattern, 0, &count);

    *retError = nullptr;

    if (names == nullptr)
    {
        ECSValue_SetNil(retEntries);
        FsFail(retError);
    }
    else if (FsFillEntries(fullPath, names, count, retEntries) != SHUResult_Ok)
    {
        ECSValue_SetNil(retEntries);
        ECS_Fail(FILESYSTEM.plugin, retError, "out of memory");
    }

    SDL_free(names);
    ECSPath_Free(fullPath);
}

static bool FsMakeFolder(const char *path, const char **retError)
{
    char *fullPath = nullptr;
    SDL_ClearError();
    bool made = ECSPath_GetFull(&fullPath, path) == SHUResult_Ok && SDL_CreateDirectory(fullPath);
    *retError = nullptr;

    if (!made)
    {
        FsFail(retError);
    }

    ECSPath_Free(fullPath);
    return made;
}

#pragma region Files

#ifdef _WIN32
/// @brief A UTF-8 path as Windows' wide characters, or nullptr; SDL_free frees it.
static WCHAR *FsWide(const char *path)
{
    int wideLength = MultiByteToWideChar(CP_UTF8, 0, path, -1, nullptr, 0);
    WCHAR *wide = wideLength <= 0 ? nullptr : SDL_malloc((usz)wideLength * sizeof(WCHAR));

    if (wide == nullptr || MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, wideLength) <= 0)
    {
        SDL_free(wide);
        return nullptr;
    }

    return wide;
}
#endif

/// @brief Renames a file or a folder, over the file that has the name. Windows refuses it while another program has either open, as a virus scanner does for a
/// moment with each new file, and a program that reads the old one, so there it is tried again for up to half a second (DESIGN 10).
/// @param written Whether the source is the hidden file of a write, which no message names, as nobody knows of it.
static bool FsRename(const char *source, const char *destination, bool written)
{
#ifdef _WIN32
    WCHAR *from = FsWide(source);
    WCHAR *to = FsWide(destination);

    if (from == nullptr || to == nullptr)
    {
        SDL_free(from);
        SDL_free(to);
        return SDL_SetError("%s cannot take the name %s: out of memory, or a name that is no UTF-8", source, destination);
    }

    DWORD error = ERROR_SUCCESS;
    bool inUse = false;
    u32 wait = 0;

    do
    {
        SDL_Delay(wait);
        error = MoveFileExW(from, to, MOVEFILE_REPLACE_EXISTING) ? ERROR_SUCCESS : GetLastError();
        // a file that is open denies the access, as one that is marked read-only, a folder, and a place where the user may not write do, which no wait changes
        DWORD attributes = GetFileAttributesW(to);
        bool replaceable = attributes != INVALID_FILE_ATTRIBUTES && (attributes & (FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_DIRECTORY)) == 0;
        inUse = error == ERROR_SHARING_VIOLATION || error == ERROR_LOCK_VIOLATION || (error == ERROR_ACCESS_DENIED && replaceable);
        wait = wait == 0 ? 1 : wait * 2;
    } while (inUse && wait <= 256);

    SDL_free(from);
    SDL_free(to);

    if (inUse)
    {
        return SDL_SetError("%s is open in another program", error == ERROR_SHARING_VIOLATION && !written ? source : destination);
    }

    return error == ERROR_SUCCESS || (written ? SDL_SetError("%s cannot be written (error %lu)", destination, error) : SDL_SetError("%s cannot take the name %s (error %lu)", source, destination, error));
#else
    return SDL_RenamePath(source, destination) || (written && SDL_SetError("%s cannot be written: %s", destination, strerror(errno)));
#endif
}

/// @brief Whether a path is a folder, and not a link to one, which a recursive watch would enter again through each link that leads back.
static bool FsIsPlainFolder(const char *fullPath)
{
    // a separator at the end would follow a link
    char *path = SDL_strdup(fullPath);
    usz length = path == nullptr ? 0 : SDL_strlen(path);

    if (length > 1 && ECSPath_IsSeparator(path[length - 1]))
    {
        path[length - 1] = '\0';
    }

#ifdef _WIN32
    WCHAR *wide = path == nullptr ? nullptr : FsWide(path);
    DWORD attributes = wide == nullptr ? INVALID_FILE_ATTRIBUTES : GetFileAttributesW(wide);
    SDL_free(wide);
    SDL_free(path);
    return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) != 0 && (attributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0;
#else
    struct stat info = {0};
    bool folder = path != nullptr && lstat(path, &info) == 0 && S_ISDIR(info.st_mode);
    SDL_free(path);
    return folder;
#endif
}

/// @brief The full path of a path, without a separator at its end, so it names the entry itself and not what a link leads to (OpenECS DESIGN 16).
/// @return The path, which ECSPath_Free frees, or nullptr when memory runs out, with SDL's error set.
static char *FsFullEntry(const char *path)
{
    char *fullPath = nullptr;

    if (ECSPath_GetFull(&fullPath, path) != SHUResult_Ok)
    {
        SDL_SetError("out of memory");
        return nullptr;
    }

    usz length = SDL_strlen(fullPath);
    bool root = length == 1 || (length == 3 && fullPath[1] == ':');

    if (length > 1 && fullPath[length - 1] == '/' && !root)
    {
        fullPath[length - 1] = '\0';
    }

    return fullPath;
}

/// @brief Sets SDL's error to the error that it holds, after the path it happened at, so a failure deep in a folder names its file.
static bool FsBlame(const char *fullPath)
{
    char *why = SDL_strdup(SDL_GetError());
    SDL_SetError("%s: %s", fullPath, why != nullptr && why[0] != '\0' ? why : "failed");
    SDL_free(why);
    return false;
}

/// @brief Whether there is an entry at a full path, without following a link, so a link that leads nowhere is there too.
static bool FsIsThere(const char *fullPath)
{
#ifdef _WIN32
    WCHAR *wide = FsWide(fullPath);
    bool there = wide != nullptr && GetFileAttributesW(wide) != INVALID_FILE_ATTRIBUTES;
    SDL_free(wide);
    return there;
#else
    struct stat info = {0};
    return lstat(fullPath, &info) == 0;
#endif
}

/// @brief Whether two full paths name one entry, such as two names of one file that differ in case where names ignore it.
static bool FsIsSameEntry(const char *first, const char *second)
{
#ifdef _WIN32
    return SDL_strcasecmp(first, second) == 0;
#else
    struct stat firstInfo = {0};
    struct stat secondInfo = {0};
    return lstat(first, &firstInfo) == 0 && lstat(second, &secondInfo) == 0 && firstInfo.st_dev == secondInfo.st_dev && firstInfo.st_ino == secondInfo.st_ino;
#endif
}

/// @brief Whether a full path is a full folder's own or inside it, so a folder is never copied or moved into itself: the folder itself,
/// or a name after its own /, so /a/bc is not inside /a/b; on Windows, whose names do not tell case apart, in any case.
static bool FsIsInside(const char *folder, const char *path)
{
    usz length = SDL_strlen(folder);
    // a root, such as / or C:/, ends with its own /; another folder's / at its end is left out
    length -= length > 1 && folder[length - 1] == '/' && !(length == 3 && folder[1] == ':') ? 1 : 0;
#if defined(SDL_PLATFORM_WINDOWS)
    bool starts = SDL_strncasecmp(folder, path, length) == 0;
#else
    bool starts = SDL_strncmp(folder, path, length) == 0;
#endif
    return starts && (path[length] == '\0' || path[length] == '/' || (length > 0 && folder[length - 1] == '/'));
}

/// @brief Makes the folders above a full path that are missing.
static bool FsMakeParent(const char *fullPath)
{
    const char *slash = SDL_strrchr(fullPath, '/');

    if (slash == nullptr || slash == fullPath || (slash == fullPath + 2 && fullPath[1] == ':'))
    {
        return true;
    }

    char *parent = SDL_strndup(fullPath, (usz)(slash - fullPath));
    bool made = parent != nullptr && SDL_CreateDirectory(parent);
    SDL_free(parent);
    return made || FsBlame(fullPath);
}

/// @brief A full path in a folder, which SDL_free frees, or nullptr when memory runs out.
static char *FsJoin(const char *folder, const char *name)
{
    char *path = nullptr;
    return SDL_asprintf(&path, "%s/%s", folder, name) < 0 ? nullptr : path;
}

/// @brief Adds an entry's name to a list of names, for FsListNames.
static SDL_EnumerationResult SDLCALL FsAddName(void *data, const char *folder, const char *name)
{
    (void)folder;
    char ***names = data;
    char *copy = SDL_strdup(name);

    if (copy == nullptr)
    {
        return SDL_ENUM_FAILURE;
    }

    arrput(*names, copy);
    return SDL_ENUM_CONTINUE;
}

/// @brief Frees a list of names that FsListNames gave.
static void FsFreeNames(char **names)
{
    for (usz i = 0; i < arrlenu(names); i++)
    {
        SDL_free(names[i]);
    }

    arrfree(names);
}

/// @brief Lists the names of a folder's own entries, not those of its folders, which SDL_GlobDirectory without a pattern would list too.
/// @return Whether it could read the folder; the names, an stb_ds array that FsFreeNames frees, are in retNames.
static bool FsListNames(const char *fullPath, char ***retNames)
{
    *retNames = nullptr;

    if (!SDL_EnumerateDirectory(fullPath, FsAddName, retNames))
    {
        FsFreeNames(*retNames);
        *retNames = nullptr;
        return false;
    }

    return true;
}

/// @brief Removes a file, a link or an empty folder. Windows removes nothing that is marked read-only, such as git's objects, which other systems
/// remove, so there the mark goes first, and comes back if the entry cannot be removed.
static bool FsRemoveEntry(const char *fullPath)
{
#ifdef _WIN32
    WCHAR *wide = FsWide(fullPath);
    DWORD attributes = wide == nullptr ? INVALID_FILE_ATTRIBUTES : GetFileAttributesW(wide);
    bool marked = attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_READONLY) != 0 && SetFileAttributesW(wide, attributes & ~(DWORD)FILE_ATTRIBUTE_READONLY);
    bool removed = SDL_RemovePath(fullPath);

    if (marked && !removed)
    {
        (void)SetFileAttributesW(wide, attributes);
    }

    SDL_free(wide);
    return removed;
#else
    return SDL_RemovePath(fullPath);
#endif
}

/// @brief Removes a file, a link, or a folder with all in it; a link is removed itself, and never followed. Stops at the first failure.
static bool FsRemoveAll(const char *fullPath)
{
    if (FsIsPlainFolder(fullPath))
    {
        char **names = nullptr;

        if (!FsListNames(fullPath, &names))
        {
            return FsBlame(fullPath);
        }

        bool removed = true;

        for (usz i = 0; removed && i < arrlenu(names); i++)
        {
            char *path = FsJoin(fullPath, names[i]);
            removed = path != nullptr ? FsRemoveAll(path) : SDL_SetError("out of memory");
            SDL_free(path);
        }

        FsFreeNames(names);

        if (!removed)
        {
            return false;
        }
    }

    return FsRemoveEntry(fullPath) || FsBlame(fullPath);
}

#ifndef _WIN32
/// @brief Makes a link at a full path that leads where another link leads, whose target is size bytes long.
static bool FsCopyLink(const char *source, const char *destination, usz size)
{
    char *target = SDL_malloc(size + 1);

    if (target == nullptr)
    {
        return SDL_SetError("out of memory");
    }

    ssize_t length = readlink(source, target, size + 1);
    bool copied = length >= 0 && (usz)length <= size;

    if (copied)
    {
        target[length] = '\0';
        copied = symlink(target, destination) == 0;
    }

    if (!copied)
    {
        SDL_SetError("%s", strerror(errno));
    }

    SDL_free(target);
    return copied || FsBlame(source);
}
#endif

/// @brief Copies a file, a link, or a folder with all in it, to a full path that is free; a link is copied as a link. Stops at the first failure.
static bool FsCopyAll(const char *source, const char *destination)
{
#ifndef _WIN32
    struct stat info = {0};

    if (lstat(source, &info) == 0 && S_ISLNK(info.st_mode))
    {
        return FsCopyLink(source, destination, (usz)info.st_size);
    }
#endif

    if (!FsIsPlainFolder(source))
    {
        return SDL_CopyFile(source, destination) || FsBlame(source);
    }

    if (!SDL_CreateDirectory(destination))
    {
        return FsBlame(destination);
    }

    char **names = nullptr;

    if (!FsListNames(source, &names))
    {
        return FsBlame(source);
    }

    bool copied = true;

    for (usz i = 0; copied && i < arrlenu(names); i++)
    {
        char *inside = FsJoin(source, names[i]);
        char *insideCopy = FsJoin(destination, names[i]);
        copied = inside != nullptr && insideCopy != nullptr ? FsCopyAll(inside, insideCopy) : SDL_SetError("out of memory");
        SDL_free(inside);
        SDL_free(insideCopy);
    }

    FsFreeNames(names);
    return copied;
}

/// @brief Checks a copy or a move between full paths: what is copied must be there, and its new path free and not inside it.
static bool FsCanCopy(const char *source, const char *destination, bool move)
{
    if (!FsIsThere(source))
    {
        return SDL_SetError("%s is not there", source);
    }

    if (FsIsThere(destination) && !(move && FsIsSameEntry(source, destination)))
    {
        return SDL_SetError("%s is there already", destination);
    }

    // a path of the same length inside is the path itself, maybe in another case on Windows, as a move that renames a in A
    if (FsIsInside(source, destination) && SDL_strlen(source) != SDL_strlen(destination))
    {
        return SDL_SetError("%s cannot go into itself", source);
    }

    return FsMakeParent(destination);
}

/// @brief Copies to a free full path, and removes what it copied when it fails, so a failed copy leaves nothing behind.
static bool FsCopyFull(const char *source, const char *destination)
{
    if (!FsCanCopy(source, destination, false))
    {
        return false;
    }

    if (FsCopyAll(source, destination))
    {
        return true;
    }

    char *why = SDL_strdup(SDL_GetError());
    (void)FsRemoveAll(destination);
    SDL_SetError("%s", why != nullptr ? why : "out of memory");
    SDL_free(why);
    return false;
}

/// @brief Moves to a free full path: a rename, or, to another drive, a copy and a removal, which leaves things as they were when it fails.
static bool FsMoveFull(const char *source, const char *destination)
{
    if (!FsCanCopy(source, destination, true))
    {
        return false;
    }

    if (FsRename(source, destination, false))
    {
        return true;
    }

    // another drive, which a rename cannot reach
    if (!FsCopyFull(source, destination))
    {
        return false;
    }

    if (FsRemoveAll(source))
    {
        return true;
    }

    char *why = SDL_strdup(SDL_GetError());
    (void)FsRemoveAll(destination);
    SDL_SetError("%s", why != nullptr ? why : "out of memory");
    SDL_free(why);
    return false;
}

/// @brief Ends a function, which fails with SDL's error unless it is done, and frees the paths that FsFullEntry gave it.
static bool FsDone(bool done, char *first, char *second, const char **retError)
{
    *retError = nullptr;

    if (!done)
    {
        FsFail(retError);
    }

    ECSPath_Free(first);
    ECSPath_Free(second);
    return done;
}

static bool FsMove(const char *source, const char *destination, const char **retError)
{
    SDL_ClearError();
    char *fullSource = FsFullEntry(source);
    char *fullDestination = fullSource == nullptr ? nullptr : FsFullEntry(destination);
    return FsDone(fullDestination != nullptr && FsMoveFull(fullSource, fullDestination), fullSource, fullDestination, retError);
}

static bool FsCopy(const char *source, const char *destination, const char **retError)
{
    SDL_ClearError();
    char *fullSource = FsFullEntry(source);
    char *fullDestination = fullSource == nullptr ? nullptr : FsFullEntry(destination);
    return FsDone(fullDestination != nullptr && FsCopyFull(fullSource, fullDestination), fullSource, fullDestination, retError);
}

/// @brief Gives a file the mark that lets it run, or takes it away: on Linux and macOS, run for each of its owner, group and others
/// who may read it; Windows has no such mark, so there it changes nothing.
static bool FsSetExecutable(const char *path, bool executable, const char **retError)
{
    char *fullPath = nullptr;
    *retError = nullptr;
    SDL_ClearError();
    bool set = ECSPath_GetFull(&fullPath, path) == SHUResult_Ok;
#if defined(SDL_PLATFORM_WINDOWS)
    (void)executable;

    if (set && !FsIsThere(fullPath))
    {
        set = SDL_SetError("%s is not there", fullPath);
    }
#else
    struct stat info = {0};

    if (set && stat(fullPath, &info) != 0)
    {
        set = SDL_SetError("%s cannot be read: %s", fullPath, strerror(errno));
    }

    if (set)
    {
        mode_t mode = executable ? info.st_mode | ((info.st_mode & (mode_t)0444U) >> 2U) : info.st_mode & ~(mode_t)0111U;
        set = chmod(fullPath, mode & (mode_t)07777U) == 0 || SDL_SetError("%s cannot be changed: %s", fullPath, strerror(errno));
    }
#endif

    if (!set)
    {
        FsFail(retError);
    }

    ECSPath_Free(fullPath);
    return set;
}

static bool FsRemove(const char *path, const char **retError)
{
    SDL_ClearError();
    char *fullPath = FsFullEntry(path);
    return FsDone(fullPath != nullptr && FsRemoveAll(fullPath), fullPath, nullptr, retError);
}

/// @brief Whether a full path is a file that can be read, or else SDL's error says why not.
static bool FsIsFile(const char *fullPath)
{
    SDL_PathInfo info = {0};

    if (!SDL_GetPathInfo(fullPath, &info))
    {
        return SDL_SetError("%s is not there", fullPath);
    }

    return info.type == SDL_PATHTYPE_FILE || SDL_SetError("%s is not a file", fullPath);
}

/// @brief Makes a value the bytes that were read: a buffer, or an empty string if there are none.
static bool FsSetBytes(ECSValue *retData, const void *bytes, usz size)
{
    SHUResult result = size == 0 ? ECSValue_SetString(retData, "") : ECSValue_SetBuffer(retData, (SHUSliceView){bytes, size});
    return result == SHUResult_Ok || SDL_SetError("out of memory");
}

static void FsRead(const char *path, ECSValue *retData, const char **retError)
{
    SDL_ClearError();
    usz size = 0;
    char *fullPath = FsFullEntry(path);
    void *bytes = fullPath != nullptr && FsIsFile(fullPath) ? SDL_LoadFile(fullPath, &size) : nullptr;
    bool read = bytes != nullptr && FsSetBytes(retData, bytes, size);
    SDL_free(bytes);

    if (!FsDone(read, fullPath, nullptr, retError))
    {
        ECSValue_SetNil(retData);
    }
}

/// @brief Reads up to size bytes of an open file from a place in it, fewer at its end; nullptr when it fails, with SDL's error set.
static void *FsReadRange(SDL_IOStream *stream, i64 from, i64 size, usz *retSize)
{
    Sint64 length = SDL_GetIOSize(stream);

    if (length < 0)
    {
        return nullptr;
    }

    i64 start = SDL_min(from, length);
    usz wanted = (usz)SDL_min(length - start, size);
    u8 *bytes = SDL_malloc(wanted + 1);

    if (bytes == nullptr)
    {
        SDL_SetError("out of memory");
        return nullptr;
    }

    *retSize = 0;
    bool sought = SDL_SeekIO(stream, start, SDL_IO_SEEK_SET) >= 0;

    while (sought && *retSize < wanted)
    {
        usz got = SDL_ReadIO(stream, bytes + *retSize, wanted - *retSize);

        if (got == 0)
        {
            break;
        }

        *retSize += got;
    }

    if (!sought || (*retSize < wanted && SDL_GetIOStatus(stream) == SDL_IO_STATUS_ERROR))
    {
        SDL_free(bytes);
        return nullptr;
    }

    return bytes;
}

static void FsReadPart(const char *path, i64 from, i64 size, ECSValue *retData, const char **retError)
{
    *retError = nullptr;
    ECSValue_SetNil(retData);

    if (!ECS_Check(FILESYSTEM.plugin, from >= 0 && size >= 0, "a part of a file starts at 0 or after, and its size is 0 or more"))
    {
        return;
    }

    SDL_ClearError();
    usz got = 0;
    char *fullPath = FsFullEntry(path);
    SDL_IOStream *stream = fullPath != nullptr && FsIsFile(fullPath) ? SDL_IOFromFile(fullPath, "rb") : nullptr;
    void *bytes = stream == nullptr ? nullptr : FsReadRange(stream, from, size, &got);
    bool read = bytes != nullptr && FsSetBytes(retData, bytes, got);
    SDL_free(bytes);

    if (stream != nullptr)
    {
        SDL_CloseIO(stream);
    }

    if (!FsDone(read, fullPath, nullptr, retError))
    {
        ECSValue_SetNil(retData);
    }
}

/// @brief Makes a new file, which must not exist yet, with the bytes of data, and waits until the system has them on the disk, so a crash after the write
/// cannot leave it empty or half written (DESIGN 10).
static bool FsSaveNew(const char *path, SHUSlice data)
{
    const u8 *bytes = data.data;
    usz done = 0;
#ifdef _WIN32
    WCHAR *wide = FsWide(path);
    HANDLE file = wide == nullptr ? INVALID_HANDLE_VALUE : CreateFileW(wide, GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    SDL_free(wide);

    if (file == INVALID_HANDLE_VALUE)
    {
        return SDL_SetError("%s cannot be made (error %lu)", path, GetLastError());
    }

    bool written = true;

    while (written && done < data.size)
    {
        DWORD wrote = 0;
        written = WriteFile(file, bytes + done, (DWORD)SDL_min(data.size - done, (usz)1 << 30), &wrote, nullptr) && wrote > 0;
        done += wrote;
    }

    written = written && FlushFileBuffers(file);

    if (!written)
    {
        SDL_SetError("%s cannot be written (error %lu)", path, GetLastError());
    }

    return CloseHandle(file) && written;
#else
    int file = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0666);

    if (file < 0)
    {
        return SDL_SetError("%s cannot be made: %s", path, strerror(errno));
    }

    bool written = true;

    while (written && done < data.size)
    {
        ssize_t wrote = write(file, bytes + done, data.size - done);
        written = wrote > 0 || (wrote < 0 && errno == EINTR);
        done += wrote > 0 ? (usz)wrote : 0;
    }

    written = written && fsync(file) == 0;

    if (!written)
    {
        SDL_SetError("%s cannot be written: %s", path, strerror(errno));
    }

    return close(file) == 0 && written;
#endif
}

/// @brief Writes a file whole: into a hidden file beside it, with a name that no other write has, which then takes its name, so a write that fails, or a
/// program that stops while it writes, leaves the old file as it was, and two writes of one file at once never mix (DESIGN 10).
static bool FsWriteFull(const char *fullPath, SHUSlice data)
{
    if (!FsMakeParent(fullPath))
    {
        return false;
    }

    const char *slash = SDL_strrchr(fullPath, '/');
    int folderLength = slash == nullptr ? 0 : (int)(slash - fullPath + 1);
    char *temporary = nullptr;
#ifdef _WIN32
    unsigned long process = GetCurrentProcessId();
#else
    unsigned long process = (unsigned long)getpid();
#endif

    if (SDL_asprintf(&temporary, "%.*s.%s.%lu-%d.new", folderLength, fullPath, fullPath + folderLength, process, SDL_AddAtomicInt(&FILESYSTEM.writes, 1)) < 0)
    {
        return SDL_SetError("out of memory");
    }

    bool written = FsSaveNew(temporary, data) && FsRename(temporary, fullPath, true);

    if (!written)
    {
        char *why = SDL_strdup(SDL_GetError());
        (void)SDL_RemovePath(temporary);

        SDL_SetError("%s", why != nullptr ? why : "out of memory");
        SDL_free(why);
    }
#ifndef _WIN32
    // the folder's entry of the new name goes to the disk too, so a crash after the rename keeps it
    else
    {
        char *folder = folderLength > 0 ? SDL_strndup(fullPath, (usz)folderLength) : nullptr;
        int handle = folder == nullptr ? -1 : open(folder, O_RDONLY | O_CLOEXEC);

        if (handle >= 0)
        {
            (void)fsync(handle);
            (void)close(handle);
        }

        SDL_free(folder);
    }
#endif

    SDL_free(temporary);
    return written;
}

static bool FsWrite(const char *path, SHUSlice data, const char **retError)
{
    SDL_ClearError();
    char *fullPath = FsFullEntry(path);
    return FsDone(fullPath != nullptr && FsWriteFull(fullPath, data), fullPath, nullptr, retError);
}

/// @brief A name that is free in a folder: the name, or with a number before its ending, "apple 2.png", as the files panel names copies.
/// @return The full path, which SDL_free frees, or nullptr when memory runs out.
static char *FsFreePath(const char *folder, const char *name)
{
    const char *dot = SDL_strrchr(name, '.');
    int baseLength = dot == nullptr || dot == name ? (int)SDL_strlen(name) : (int)(dot - name);
    char *path = FsJoin(folder, name);

    for (int number = 2; path != nullptr && FsIsThere(path); number++)
    {
        SDL_free(path);
        path = nullptr;

        if (SDL_asprintf(&path, "%s/%.*s %d%s", folder, baseLength, name, number, name + baseLength) < 0)
        {
            path = nullptr;
        }
    }

    return path;
}

/// @brief The last name of a full path, the entry's own.
static const char *FsNameOf(const char *fullPath)
{
    const char *slash = SDL_strrchr(fullPath, '/');
    return slash == nullptr ? fullPath : slash + 1;
}

#if defined(__linux__) || (defined(__unix__) && !defined(__APPLE__))
/// @brief Writes a path into a trash's info file as the Trash specification asks: each byte that is not a letter, a digit or one of -._~/ as %XX.
static void FsWriteEncoded(SDL_IOStream *stream, const char *path)
{
    for (const char *character = path; *character != '\0'; character++)
    {
        u8 byte = (u8)*character;

        if (SDL_isalnum(byte) || SDL_strchr("-._~/", byte) != nullptr)
        {
            SDL_WriteU8(stream, byte);
        }
        else
        {
            SDL_IOprintf(stream, "%%%02X", byte);
        }
    }
}

/// @brief Moves a full path into a trash folder of the Trash specification: its files/, and its info/ for where it came from and when.
/// @param recorded The path that the info file keeps: the full path in the home trash, or the path from the drive's top in a drive's trash.
static bool FsTrashInto(const char *trash, const char *fullPath, const char *recorded)
{
    char *files = FsJoin(trash, "files");
    char *infos = FsJoin(trash, "info");
    bool made = files != nullptr && infos != nullptr && (mkdir(trash, 0700) == 0 || errno == EEXIST) && (mkdir(files, 0700) == 0 || errno == EEXIST) &&
                (mkdir(infos, 0700) == 0 || errno == EEXIST);
    char *destination = made ? FsFreePath(files, FsNameOf(fullPath)) : nullptr;
    char *info = nullptr;
    int descriptor = -1;

    // the info file is made first, and only if it is new, so two programs never take one name (the Trash specification)
    while (destination != nullptr && descriptor < 0)
    {
        SDL_free(info);
        info = nullptr;

        if (SDL_asprintf(&info, "%s/%s.trashinfo", infos, FsNameOf(destination)) < 0)
        {
            info = nullptr;
            break;
        }

        descriptor = open(info, O_CREAT | O_EXCL | O_WRONLY, 0600);

        if (descriptor < 0 && errno != EEXIST)
        {
            break;
        }

        if (descriptor < 0)
        {
            char *next = FsFreePath(files, FsNameOf(destination));
            SDL_free(destination);
            destination = next;
        }
    }

    bool trashed = descriptor >= 0;

    if (trashed)
    {
        close(descriptor);
        time_t now = time(nullptr);
        struct tm local = {0};
        char date[32] = "";
        (void)strftime(date, sizeof(date), "%Y-%m-%dT%H:%M:%S", localtime_r(&now, &local));
        SDL_IOStream *stream = SDL_IOFromFile(info, "wb");
        trashed = stream != nullptr;

        if (trashed)
        {
            SDL_IOprintf(stream, "[Trash Info]\nPath=");
            FsWriteEncoded(stream, recorded);
            SDL_IOprintf(stream, "\nDeletionDate=%s\n", date);
            trashed = SDL_CloseIO(stream);
        }

        trashed = trashed && rename(fullPath, destination) == 0;

        if (!trashed)
        {
            SDL_SetError("%s", strerror(errno));
            (void)unlink(info);
        }
    }
    else
    {
        SDL_SetError("%s has no room: %s", trash, strerror(errno));
    }

    SDL_free(files);
    SDL_free(infos);
    SDL_free(destination);
    SDL_free(info);
    return trashed;
}

/// @brief The home trash of the Trash specification: $XDG_DATA_HOME/Trash, or ~/.local/share/Trash; nullptr if neither is set.
static char *FsHomeTrash(void)
{
    const char *data = SDL_getenv("XDG_DATA_HOME");
    const char *home = SDL_getenv("HOME");
    char *trash = nullptr;

    if (data != nullptr && data[0] == '/')
    {
        return SDL_asprintf(&trash, "%s/Trash", data) < 0 ? nullptr : trash;
    }

    return home == nullptr || SDL_asprintf(&trash, "%s/.local/share/Trash", home) < 0 ? nullptr : trash;
}

/// @brief The top of the drive that holds a full path: its last folder, going up, that is still on the path's device; nullptr if out of memory.
static char *FsDriveTop(const char *fullPath, dev_t device)
{
    char *top = SDL_strdup(fullPath);

    while (top != nullptr && SDL_strcmp(top, "/") != 0)
    {
        char *slash = SDL_strrchr(top, '/');
        char *parent = slash == top ? SDL_strdup("/") : SDL_strndup(top, (usz)(slash - top));
        struct stat info = {0};
        bool above = parent != nullptr && stat(parent, &info) == 0 && info.st_dev == device;

        if (!above)
        {
            SDL_free(parent);
            break;
        }

        SDL_free(top);
        top = parent;
    }

    return top;
}

/// @brief Moves a full path to the system's trash as the Trash specification says: the home trash on the home's drive, else the drive's own,
/// $top/.Trash/$uid when an administrator made $top/.Trash, or $top/.Trash-$uid.
static bool FsSystemTrash(const char *fullPath)
{
    struct stat entry = {0};
    struct stat homeInfo = {0};

    if (lstat(fullPath, &entry) != 0)
    {
        return SDL_SetError("%s is not there", fullPath);
    }

    char *home = FsHomeTrash();
    char *homeParent = home == nullptr ? nullptr : SDL_strndup(home, (usz)(SDL_strrchr(home, '/') - home));
    bool homeDrive = homeParent != nullptr && SDL_CreateDirectory(homeParent) && stat(homeParent, &homeInfo) == 0 && homeInfo.st_dev == entry.st_dev;
    SDL_free(homeParent);

    if (homeDrive)
    {
        bool trashed = FsTrashInto(home, fullPath, fullPath);
        SDL_free(home);
        return trashed;
    }

    SDL_free(home);
    char *top = FsDriveTop(fullPath, entry.st_dev);
    usz topLength = top == nullptr ? 0 : SDL_strlen(top);
    const char *recorded = fullPath + topLength + (topLength > 1 ? 1 : 0);
    char *trash = nullptr;
    bool trashed = false;
    struct stat shared = {0};
    char *sharedPath = top == nullptr ? nullptr : FsJoin(SDL_strcmp(top, "/") == 0 ? "" : top, ".Trash");

    // $top/.Trash: a folder, not a link, with its sticky bit, as the specification asks of a trash that users share
    if (sharedPath != nullptr && lstat(sharedPath, &shared) == 0 && S_ISDIR(shared.st_mode) && (shared.st_mode & S_ISVTX) != 0 &&
        SDL_asprintf(&trash, "%s/%u", sharedPath, (unsigned)getuid()) >= 0)
    {
        trashed = FsTrashInto(trash, fullPath, recorded);
        SDL_free(trash);
        trash = nullptr;
    }

    if (!trashed && top != nullptr && SDL_asprintf(&trash, "%s/.Trash-%u", SDL_strcmp(top, "/") == 0 ? "" : top, (unsigned)getuid()) >= 0)
    {
        struct stat own = {0};
        bool usable = lstat(trash, &own) != 0 || (S_ISDIR(own.st_mode) && own.st_uid == getuid());
        trashed = usable && FsTrashInto(trash, fullPath, recorded);
        SDL_free(trash);
    }

    if (!trashed)
    {
        SDL_SetError("the drive of %s has no trash", fullPath);
    }

    SDL_free(sharedPath);
    SDL_free(top);
    return trashed;
}
#elif defined(_WIN32)
/// @brief Moves a full path to the Recycle Bin of its drive; a drive without one, such as a share, fails, so nothing is removed for good.
static bool FsSystemTrash(const char *fullPath)
{
    WCHAR *wide = FsWide(fullPath);
    usz length = wide == nullptr ? 0 : SDL_wcslen(wide);
    WCHAR *from = wide == nullptr ? nullptr : SDL_calloc(length + 2, sizeof(WCHAR));

    if (from == nullptr)
    {
        SDL_free(wide);
        return SDL_SetError("out of memory");
    }

    // the Recycle Bin takes Windows' separators, and a list of paths that ends with two zeros
    for (usz i = 0; i < length; i++)
    {
        from[i] = wide[i] == L'/' ? L'\\' : wide[i];
    }

    SHQUERYRBINFO query = {.cbSize = sizeof(query)};
    bool trashed = SUCCEEDED(SHQueryRecycleBinW(from, &query));

    if (!trashed)
    {
        SDL_SetError("the drive of %s has no Recycle Bin", fullPath);
    }
    else
    {
        SHFILEOPSTRUCTW operation = {.wFunc = FO_DELETE, .pFrom = from, .fFlags = FOF_ALLOWUNDO | FOF_NO_UI};
        trashed = SHFileOperationW(&operation) == 0 && !operation.fAnyOperationsAborted;

        if (!trashed)
        {
            SDL_SetError("%s could not go to the Recycle Bin", fullPath);
        }
    }

    SDL_free(from);
    SDL_free(wide);
    return trashed;
}
#elif defined(__APPLE__)
/// @brief Moves a full path to the Trash with NSFileManager's trashItemAtURL, through the Objective-C runtime that Foundation loads, so fs links
/// no framework. Not tested yet (TODO).
static bool FsSystemTrash(const char *fullPath)
{
    typedef void *(*FsGetClass)(const char *name);
    typedef void *(*FsRegisterName)(const char *name);
    typedef void *(*FsSendText)(void *object, void *selector, const char *text);
    typedef void *(*FsSend)(void *object, void *selector);
    typedef void *(*FsSendObject)(void *object, void *selector, void *argument);
    typedef signed char (*FsSendTrash)(void *object, void *selector, void *url, void **result, void **error);

    static SDL_SharedObject *foundation = nullptr;
    foundation = foundation != nullptr ? foundation : SDL_LoadObject("/System/Library/Frameworks/Foundation.framework/Foundation");
    FsGetClass GetClass = (FsGetClass)(foundation == nullptr ? nullptr : SDL_LoadFunction(foundation, "objc_getClass"));
    FsRegisterName RegisterName = (FsRegisterName)(foundation == nullptr ? nullptr : SDL_LoadFunction(foundation, "sel_registerName"));
    SDL_FunctionPointer send = foundation == nullptr ? nullptr : SDL_LoadFunction(foundation, "objc_msgSend");

    if (GetClass == nullptr || RegisterName == nullptr || send == nullptr)
    {
        return SDL_SetError("the system's Trash cannot be reached");
    }

    void *text = ((FsSendText)send)(GetClass("NSString"), RegisterName("stringWithUTF8String:"), fullPath);
    void *url = ((FsSendObject)send)(GetClass("NSURL"), RegisterName("fileURLWithPath:"), text);
    void *manager = ((FsSend)send)(GetClass("NSFileManager"), RegisterName("defaultManager"));
    void *error = nullptr;

    if (url != nullptr && manager != nullptr && ((FsSendTrash)send)(manager, RegisterName("trashItemAtURL:resultingItemURL:error:"), url, nullptr, &error))
    {
        return true;
    }

    void *description = error == nullptr ? nullptr : ((FsSend)send)(error, RegisterName("localizedDescription"));
    const char *why = description == nullptr ? nullptr : (const char *)((FsSend)send)(description, RegisterName("UTF8String"));
    return SDL_SetError("%s", why != nullptr ? why : "the item could not go to the Trash");
}
#else
static bool FsSystemTrash(const char *fullPath)
{
    return SDL_SetError("this system has no trash that fs knows, for %s", fullPath);
}
#endif

/// @brief Moves a full path to the system's trash, or, where its drive has none, into the folder of the setting fs.trashFolder, under a free name.
static bool FsTrashFull(const char *fullPath)
{
    if (!FsIsThere(fullPath))
    {
        return SDL_SetError("%s is not there", fullPath);
    }

    if (FsSystemTrash(fullPath))
    {
        return true;
    }

    const char *folder = ECSValue_GetString(ECSSetting_Get("fs.trashFolder"), "");

    if (folder[0] == '\0')
    {
        return false;
    }

    char *fullFolder = FsFullEntry(folder);
    char *destination = fullFolder != nullptr && SDL_CreateDirectory(fullFolder) ? FsFreePath(fullFolder, FsNameOf(fullPath)) : nullptr;
    bool trashed = destination != nullptr && FsMoveFull(fullPath, destination);

    if (!trashed && fullFolder != nullptr && destination == nullptr)
    {
        FsBlame(fullFolder);
    }

    ECSPath_Free(fullFolder);
    SDL_free(destination);
    return trashed;
}

static bool FsTrash(const char *path, const char **retError)
{
    SDL_ClearError();
    char *fullPath = FsFullEntry(path);
    return FsDone(fullPath != nullptr && FsTrashFull(fullPath), fullPath, nullptr, retError);
}

/// @brief The default of fs.trashFolder: trash/ in the tool's data folder, which the core gives (OpenECS DESIGN 16). nullptr if there is none.
static char *FsDefaultTrash(void)
{
    const char *data = ECSPath_GetData();
    char *trash = nullptr;
    return data == nullptr || SDL_asprintf(&trash, "%strash/", data) < 0 ? nullptr : trash;
}

#pragma endregion Files

static const char *FsFolder(const char *name)
{
    static const struct
    {
        const char *name;
        SDL_Folder folder;
    } folders[] = {
        {"home", SDL_FOLDER_HOME},
        {"desktop", SDL_FOLDER_DESKTOP},
        {"documents", SDL_FOLDER_DOCUMENTS},
        {"downloads", SDL_FOLDER_DOWNLOADS},
        {"music", SDL_FOLDER_MUSIC},
        {"pictures", SDL_FOLDER_PICTURES},
        {"videos", SDL_FOLDER_VIDEOS},
        {"screenshots", SDL_FOLDER_SCREENSHOTS},
        {"templates", SDL_FOLDER_TEMPLATES},
    };

    if (SDL_strcmp(name, "executable") == 0)
    {
        return SDL_GetBasePath();
    }

    for (usz i = 0; i < SDL_arraysize(folders); i++)
    {
        if (SDL_strcmp(name, folders[i].name) == 0)
        {
            return SDL_GetUserFolder(folders[i].folder);
        }
    }

    return nullptr;
}

/// @brief The folder that the program was started in, its working folder, which a relative path does not start at (OpenECS DESIGN 16).
static const char *FsCurrentFolder(void)
{
    SDL_free(FILESYSTEM.current);
    FILESYSTEM.current = SDL_GetCurrentDirectory();

    if (FILESYSTEM.current == nullptr)
    {
        return nullptr;
    }

    // / separates its folders on every system, as in a full path, and it ends with one
    for (char *character = FILESYSTEM.current; *character != '\0'; character++)
    {
        *character = *character == '\\' ? '/' : *character;
    }

    usz length = SDL_strlen(FILESYSTEM.current);

    if (length == 0 || FILESYSTEM.current[length - 1] != '/')
    {
        char *ended = nullptr;
        bool made = SDL_asprintf(&ended, "%s/", FILESYSTEM.current) >= 0;
        SDL_free(FILESYSTEM.current);
        FILESYSTEM.current = made ? ended : nullptr;
    }

    return FILESYSTEM.current;
}

/// @brief Whether a path is a folder's or is inside it, by their full forms.
static bool FsIsInsidePath(const char *path, const char *folder)
{
    char *fullPath = nullptr;
    char *fullFolder = nullptr;
    bool inside = ECSPath_GetFull(&fullPath, path) == SHUResult_Ok && ECSPath_GetFull(&fullFolder, folder) == SHUResult_Ok && FsIsInside(fullFolder, fullPath);
    ECSPath_Free(fullPath);
    ECSPath_Free(fullFolder);
    return inside;
}

#pragma region Watches

#ifndef _WIN32
// Windows' watch reads no entries, so only the others free them
static void FsFreeEntries(FsEntry *entries)
{
    for (usz i = 0; i < arrlenu(entries); i++)
    {
        SDL_free(entries[i].name);
    }

    arrfree(entries);
}
#endif

/// @brief Whether an entry is one that a recursive watch enters: a folder, not a link to one, whose name does not start with a dot.
static bool FsIsEntered(const char *fullPath, const char *name)
{
    char *path = nullptr;
    bool entered = name[0] != '.' && SDL_asprintf(&path, "%s%s", fullPath, name) >= 0 && FsIsPlainFolder(path);
    SDL_free(path);
    return entered;
}

/// @brief Tells a watch that it lost changes ("overflow") or its folder ("gone"), with an empty name, and reports it.
static void FsTellLost(FsWatch *watch, const char *change, bool gone)
{
    if (watch->stopped || watch->gone)
    {
        return;
    }

    watch->gone = gone;
    ECS_LogWarn(FILESYSTEM.plugin, gone ? "The folder '%s' is gone or can no longer be watched." : "Changes of the folder '%s' were lost; read it again.", watch->folder);
    watch->Changed(watch->folder, "", change);
}

#ifdef __linux__
/// @brief Whether a watch that has not stopped reads inotify's watch, which watches of the same folder share.
static bool FsIsDescriptorUsed(int descriptor)
{
    for (usz i = 0; i < arrlenu(FILESYSTEM.watches); i++)
    {
        const FsWatch *watch = FILESYSTEM.watches[i];

        for (usz j = 0; j < arrlenu(watch->folders) && !watch->stopped; j++)
        {
            if (watch->folders[j].descriptor == descriptor)
            {
                return true;
            }
        }
    }

    return false;
}

/// @brief Starts reading a folder's changes with inotify, or reads them again: the folder at its path may be another one now.
/// @return Whether it is watched.
static bool FsWatchOne(FsWatched *folder)
{
    if (FILESYSTEM.inotify < 0)
    {
        FILESYSTEM.inotify = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    }

    // IN_ONLYDIR: a file is not a folder to watch
    int descriptor = FILESYSTEM.inotify < 0 ? -1 : inotify_add_watch(FILESYSTEM.inotify, folder->fullPath, IN_ONLYDIR | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_MODIFY | IN_CLOSE_WRITE | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF);
    int previous = folder->descriptor;
    folder->descriptor = descriptor;

    if (previous >= 0 && previous != descriptor && !FsIsDescriptorUsed(previous))
    {
        inotify_rm_watch(FILESYSTEM.inotify, previous);
    }

    return descriptor >= 0;
}

/// @brief Why a folder cannot be watched, as inotify said a moment ago.
static const char *FsWhyNotWatched(void)
{
    return errno == ENOSPC ? "the system's limit of watched folders, fs.inotify.max_user_watches, is reached" : "it cannot be read";
}
#elif !defined(_WIN32)
static bool FsReadFolder(const char *fullPath, FsEntry **retEntries);

/// @brief Starts reading a folder's changes by reading it now, so the next read finds what changed after the watch began.
/// @return Whether it is watched.
static bool FsWatchOne(FsWatched *folder)
{
    SDL_PathInfo info = {0};
    FsFreeEntries(folder->entries);
    folder->entries = nullptr;
    return SDL_GetPathInfo(folder->fullPath, &info) && info.type == SDL_PATHTYPE_DIRECTORY && FsReadFolder(folder->fullPath, &folder->entries);
}

static const char *FsWhyNotWatched(void)
{
    return "it cannot be read";
}
#endif

#ifndef _WIN32
static void FsFreeWatched(FsWatched *folder)
{
#ifdef __linux__
    if (folder->descriptor >= 0 && !FsIsDescriptorUsed(folder->descriptor))
    {
        inotify_rm_watch(FILESYSTEM.inotify, folder->descriptor);
    }
#endif

    FsFreeEntries(folder->entries);
    SDL_free(folder->fullPath);
    SDL_free(folder->folder);
}

/// @brief Adds a folder to a watch, by its path in the watch's folder, ending with /, or empty for the watch's own; a folder that it has is read again.
/// A folder inside that cannot be watched is kept as lost, and reported.
/// @return Whether the folder is watched, so a recursive watch enters it.
static bool FsAddFolder(FsWatch *watch, const char *path)
{
    FsWatched folder = {.descriptor = -1};

    if (SDL_asprintf(&folder.folder, "%s%s", watch->folder, path) < 0 || SDL_asprintf(&folder.fullPath, "%s%s", watch->fullPath, path) < 0)
    {
        FsFreeWatched(&folder);
        return false;
    }

    for (usz i = 0; i < arrlenu(watch->folders); i++)
    {
        if (SDL_strcmp(watch->folders[i].folder, folder.folder) == 0)
        {
            FsFreeWatched(&folder);
            return !watch->folders[i].lost && FsWatchOne(&watch->folders[i]);
        }
    }

    bool watching = FsWatchOne(&folder);

#ifdef __linux__
    // the same folder by another path, as a bind mount gives, is not entered twice
    for (usz i = 0; i < arrlenu(watch->folders) && watching; i++)
    {
        if (watch->folders[i].descriptor == folder.descriptor)
        {
            folder.descriptor = -1;
            FsFreeWatched(&folder);
            return false;
        }
    }
#endif

    if (!watching && path[0] != '\0')
    {
        folder.lost = true;
        ECS_LogWarn(FILESYSTEM.plugin, "The folder '%s' cannot be watched: %s.", folder.folder, FsWhyNotWatched());
    }

    if (!watching && path[0] == '\0')
    {
        FsFreeWatched(&folder);
        return false;
    }

    arrput(watch->folders, folder);
    return watching;
}

/// @brief Stops reading the changes of a folder of a recursive watch, and of the folders inside it, as when it was removed.
/// @param folder The folder, as the watch tells it, ending with /.
static void FsDropFolders(FsWatch *watch, const char *folder)
{
    usz length = SDL_strlen(folder);

    for (usz i = arrlenu(watch->folders); i > 1; i--)
    {
        if (SDL_strncmp(watch->folders[i - 1].folder, folder, length) == 0)
        {
            FsWatched dropped = watch->folders[i - 1];
            arrdel(watch->folders, i - 1);
            FsFreeWatched(&dropped);
        }
    }
}

/// @brief Tells a recursive watch, once, of each folder inside it that cannot be watched: "overflow" with that folder and an empty name, as its changes are lost.
static void FsTellLostFolders(FsWatch *watch)
{
    for (usz i = 1; i < arrlenu(watch->folders) && !watch->stopped; i++)
    {
        if (watch->folders[i].lost && !watch->folders[i].told)
        {
            watch->folders[i].told = true;
            watch->Changed(watch->folders[i].folder, "", "overflow");
        }
    }
}
#endif

/// @brief Goes through a folder of a recursive watch, by its path in the watch's folder: it watches each folder inside that it enters, as deep as they
/// go, and with tell, tells each entry as added. Windows watches them all with the watch's folder, so there it only tells.
static void FsEnter(FsWatch *watch, const char *path, bool tell)
{
    char *folder = nullptr;
    char *fullPath = nullptr;
    int count = 0;
    char **names = nullptr;

    if (SDL_asprintf(&folder, "%s%s", watch->folder, path) >= 0 && SDL_asprintf(&fullPath, "%s%s", watch->fullPath, path) >= 0)
    {
        names = SDL_GlobDirectory(fullPath, "*", 0, &count);
    }

    if (names != nullptr)
    {
        SDL_qsort(names, (size_t)count, sizeof(char *), FsCompareNames);
    }

    for (int i = 0; names != nullptr && i < count && !watch->stopped; i++)
    {
        char *inside = nullptr;

        if (tell)
        {
            watch->Changed(folder, names[i], "added");
        }

        // a folder is watched before it is read, so nothing made in it falls between
        if (FsIsEntered(fullPath, names[i]) && SDL_asprintf(&inside, "%s%s/", path, names[i]) >= 0)
        {
#ifdef _WIN32
            FsEnter(watch, inside, tell);
#else
            if (FsAddFolder(watch, inside))
            {
                FsEnter(watch, inside, tell);
            }
#endif
        }

        SDL_free(inside);
    }

    SDL_free(names);
    SDL_free(fullPath);
    SDL_free(folder);
}

/// @brief Tells a watch of a change of an entry in one of its folders; a recursive watch stops watching a folder that is removed, and watches one that
/// is added, telling what it holds already as added, as when it is moved in.
/// @param folder The folder, as the watch tells it, ending with /.
static void FsTellChange(FsWatch *watch, const char *folder, const char *name, const char *change, bool entered)
{
    char *inside = nullptr;
    entered = entered && watch->recursive && SDL_asprintf(&inside, "%s%s/", folder, name) >= 0;
    const char *path = entered ? inside + SDL_strlen(watch->folder) : nullptr;

#ifndef _WIN32
    if (entered && SDL_strcmp(change, "removed") == 0)
    {
        FsDropFolders(watch, inside);
    }
#endif

    watch->Changed(folder, name, change);

    if (entered && !watch->stopped && SDL_strcmp(change, "added") == 0)
    {
#ifdef _WIN32
        FsEnter(watch, path, true);
#else
        if (FsAddFolder(watch, path))
        {
            FsEnter(watch, path, true);
        }
#endif
    }

    SDL_free(inside);
}

/// @brief Frees a watch, and stops inotify's watches that no other watch shares; the timer stops when nothing is watched.
static void FsFreeWatch(FsWatch *watch)
{
    for (usz i = 0; i < arrlenu(FILESYSTEM.watches); i++)
    {
        if (FILESYSTEM.watches[i] == watch)
        {
            arrdelswap(FILESYSTEM.watches, i);
            break;
        }
    }

#ifdef _WIN32
    // the read that waits is cancelled, and ends, before its buffer is freed
    if (watch->directory != nullptr && watch->directory != INVALID_HANDLE_VALUE)
    {
        DWORD length = 0;

        if (watch->reading && CancelIoEx(watch->directory, &watch->overlapped))
        {
            GetOverlappedResult(watch->directory, &watch->overlapped, &length, TRUE);
        }

        CloseHandle(watch->directory);
    }

    SDL_free(watch->buffer);
#else
    while (arrlenu(watch->folders) > 0)
    {
        FsWatched folder = arrpop(watch->folders);
        FsFreeWatched(&folder);
    }
#endif

    arrfree(watch->folders);
    ECSService_ReleaseCallback((ECSFunction)watch->Changed);
    SDL_free(watch->fullPath);
    SDL_free(watch->folder);
    SDL_free(watch);

    if (arrlenu(FILESYSTEM.watches) == 0 && FILESYSTEM.timer != nullptr)
    {
        ECSTimer_Stop(&FILESYSTEM.timer);
    }
}

/// @brief Stops a watch: now, or after the changes being told.
static void FsStop(FsWatch *watch)
{
    if (FILESYSTEM.telling)
    {
        watch->stopped = true;
        return;
    }

    FsFreeWatch(watch);
}

/// @brief Frees the watches that were stopped while the changes were being told.
static void FsFreeStoppedWatches(void)
{
    for (usz i = arrlenu(FILESYSTEM.watches); i > 0; i--)
    {
        if (i <= arrlenu(FILESYSTEM.watches) && FILESYSTEM.watches[i - 1]->stopped)
        {
            FsFreeWatch(FILESYSTEM.watches[i - 1]);
        }
    }
}

#ifdef __linux__
/// @brief Starts watching a folder with inotify.
static bool FsStartWatching(FsWatch *watch, const char *fullPath)
{
    (void)fullPath;
    return FsAddFolder(watch, "");
}

/// @brief Goes through a recursive watch's folders again after changes were lost: it stops watching those that are gone, and watches those that came.
static void FsWalkAgain(FsWatch *watch)
{
    for (usz i = 1; i < arrlenu(watch->folders);)
    {
        if (FsIsPlainFolder(watch->folders[i].fullPath))
        {
            i++;
            continue;
        }

        // the folders inside it go with it, so the walk starts again
        char *folder = SDL_strdup(watch->folders[i].folder);
        FsDropFolders(watch, folder != nullptr ? folder : "");
        SDL_free(folder);
        i = 1;
    }

    FsEnter(watch, "", false);
}

/// @brief The change that an inotify event says of an entry: "added", "removed" or "changed", or nullptr if it says none.
static const char *FsChangeOf(u32 mask)
{
    if (mask & (u32)(IN_CREATE | IN_MOVED_TO))
    {
        return "added";
    }

    if (mask & (u32)(IN_DELETE | IN_MOVED_FROM))
    {
        return "removed";
    }

    return mask & (u32)(IN_MODIFY | IN_CLOSE_WRITE | IN_ATTRIB) ? "changed" : nullptr;
}

/// @brief Tells a watch what an inotify event says of one of its folders, if it is one of them.
static void FsTellWatch(FsWatch *watch, const struct inotify_event *event)
{
    // a watched folder is gone, or an entry of it changed, which a recursive watch enters if it is a folder whose name does not start with a dot
    bool gone = (event->mask & (u32)(IN_DELETE_SELF | IN_MOVE_SELF | IN_IGNORED)) != 0;
    const char *change = FsChangeOf(event->mask);
    bool entered = (event->mask & IN_ISDIR) != 0 && event->len > 0 && event->name[0] != '.';

    for (usz i = 0; i < arrlenu(watch->folders) && !watch->stopped; i++)
    {
        if (watch->folders[i].descriptor != event->wd)
        {
            continue;
        }

        // a folder inside that is gone is told as removed in its own folder, so only the watch's folder is gone; the folders may change
        // while it is told, so its own is copied
        char *folder = i == 0 && gone ? nullptr : SDL_strdup(watch->folders[i].folder);

        if (i == 0 && gone)
        {
            FsTellLost(watch, "gone", true);
        }
        else if (folder != nullptr && gone)
        {
            FsDropFolders(watch, folder);
        }
        else if (folder != nullptr && change != nullptr && event->len > 0)
        {
            FsTellChange(watch, folder, event->name, change, entered);
        }

        SDL_free(folder);
        return;
    }
}

/// @brief Tells the watches what an inotify event says.
static void FsTellEvent(const struct inotify_event *event)
{
    // the watches may change while they are told, so they are counted again each time
    for (usz i = 0; i < arrlenu(FILESYSTEM.watches); i++)
    {
        FsWatch *watch = FILESYSTEM.watches[i];

        // inotify dropped changes of some watched folder
        if ((event->mask & IN_Q_OVERFLOW) == 0)
        {
            FsTellWatch(watch, event);
            continue;
        }

        FsTellLost(watch, "overflow", false);

        if (watch->recursive && !watch->stopped)
        {
            FsWalkAgain(watch);
        }
    }
}

/// @brief Reads the changes of the watched folders, and tells each watch of its folders'.
static void FsReadChanges(void *data)
{
    (void)data;

    alignas(struct inotify_event) char buffer[4096];
    ssize_t length = 0;
    FILESYSTEM.telling = true;

    for (usz i = 0; i < arrlenu(FILESYSTEM.watches); i++)
    {
        FsTellLostFolders(FILESYSTEM.watches[i]);
    }

    // a folder that changes all the time cannot hold the main thread: the rest waits for the next call
    for (usz reads = 0; reads < FS_WATCH_READS && (length = read(FILESYSTEM.inotify, buffer, sizeof(buffer))) > 0; reads++)
    {
        for (char *cursor = buffer; cursor < buffer + length;)
        {
            const struct inotify_event *event = (const struct inotify_event *)(void *)cursor;
            FsTellEvent(event);
            cursor += sizeof(struct inotify_event) + event->len;
        }
    }

    FILESYSTEM.telling = false;
    FsFreeStoppedWatches();
}

#elif defined(_WIN32)
/// @brief Starts a watch's next read of changes, which ends when its folder changes, or a folder inside it for a recursive watch.
static bool FsStartRead(FsWatch *watch)
{
    const DWORD filter = FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME | FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_ATTRIBUTES;
    watch->reading = ReadDirectoryChangesW(watch->directory, watch->buffer, FS_WATCH_BUFFER, watch->recursive ? TRUE : FALSE, filter, nullptr, &watch->overlapped, nullptr) != 0;
    return watch->reading;
}

/// @brief Starts watching a folder with ReadDirectoryChangesW.
static bool FsStartWatching(FsWatch *watch, const char *fullPath)
{
    WCHAR *wide = FsWide(fullPath);

    if (wide == nullptr)
    {
        return false;
    }

    // a file is opened too, but its read of changes fails
    watch->directory = CreateFileW(wide, FILE_LIST_DIRECTORY, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, nullptr);
    watch->buffer = SDL_malloc(FS_WATCH_BUFFER);
    SDL_free(wide);
    return watch->directory != INVALID_HANDLE_VALUE && watch->buffer != nullptr && FsStartRead(watch);
}

/// @brief Tells a watch of a change at a path in its folder, as Windows names it, with \ between its folders.
static void FsTellPath(FsWatch *watch, char *path, const char *change)
{
    char *name = path;

    for (char *at = path; *at != '\0'; at++)
    {
        if (*at == '\\')
        {
            *at = '/';
            name = at + 1;
        }
    }

    // what is inside a folder whose name starts with a dot is not watched; ReadDirectoryChangesW watches it too, so its changes are left out here
    for (const char *at = path; at < name; at++)
    {
        if (*at == '.' && (at == path || at[-1] == '/'))
        {
            return;
        }
    }

    char *folder = nullptr;
    char *fullPath = nullptr;

    if (SDL_asprintf(&folder, "%s%.*s", watch->folder, (int)(name - path), path) >= 0 && SDL_asprintf(&fullPath, "%s%.*s", watch->fullPath, (int)(name - path), path) >= 0)
    {
        FsTellChange(watch, folder, name, change, SDL_strcmp(change, "added") == 0 && FsIsEntered(fullPath, name));
    }

    SDL_free(fullPath);
    SDL_free(folder);
}

/// @brief Tells a watch the changes that its ended read gave.
static void FsTellChanges(FsWatch *watch, DWORD length)
{
    for (const char *at = (const char *)watch->buffer; length > 0 && !watch->stopped;)
    {
        const FILE_NOTIFY_INFORMATION *info = (const FILE_NOTIFY_INFORMATION *)(const void *)at;
        DWORD action = info->Action;
        const char *change = action == FILE_ACTION_ADDED || action == FILE_ACTION_RENAMED_NEW_NAME     ? "added"
                             : action == FILE_ACTION_REMOVED || action == FILE_ACTION_RENAMED_OLD_NAME ? "removed"
                             : action == FILE_ACTION_MODIFIED                                          ? "changed"
                                                                                                       : nullptr;

        // the path is UTF-16, without a zero at its end
        char path[MAX_PATH * 4];
        int size = WideCharToMultiByte(CP_UTF8, 0, info->FileName, (int)(info->FileNameLength / sizeof(WCHAR)), path, (int)sizeof(path) - 1, nullptr, nullptr);

        if (change != nullptr && size > 0)
        {
            path[size] = '\0';
            FsTellPath(watch, path, change);
        }

        if (info->NextEntryOffset == 0)
        {
            break;
        }

        at += info->NextEntryOffset;
    }
}

/// @brief Tells a watch the changes of its folder that its read gave, and starts its next read.
/// @return false if the read has not ended, which waits for the next call, or the watch stopped.
static bool FsReadWatch(FsWatch *watch)
{
    if (watch->stopped || !watch->reading)
    {
        return false;
    }

    DWORD length = 0;
    bool ended = GetOverlappedResult(watch->directory, &watch->overlapped, &length, FALSE) != 0;
    DWORD error = ended ? ERROR_SUCCESS : GetLastError();

    if (error == ERROR_IO_INCOMPLETE)
    {
        return false;
    }

    // more changes than the system keeps: they are lost, and the read ends as a success without any; the next read goes on
    if (error == ERROR_NOTIFY_ENUM_DIR || (ended && length == 0))
    {
        FsTellLost(watch, "overflow", false);
    }
    else if (ended)
    {
        FsTellChanges(watch, length);
    }
    else
    {
        watch->reading = false;
        FsTellLost(watch, "gone", true);
        return false;
    }

    if (!watch->stopped && !FsStartRead(watch))
    {
        FsTellLost(watch, "gone", true);
    }

    return !watch->stopped && watch->reading;
}

/// @brief Tells each watch the changes of its folder.
static void FsReadChanges(void *data)
{
    (void)data;
    FILESYSTEM.telling = true;

    // the watches may change while they are told, so they are counted again each time
    for (usz i = 0; i < arrlenu(FILESYSTEM.watches); i++)
    {
        FsWatch *watch = FILESYSTEM.watches[i];

        // Windows ends a read with the first change, and gives those that came meanwhile to the next one, so what one write changes takes two reads.
        // A folder that changes all the time cannot hold the main thread: the rest waits for the next call
        for (usz reads = 0; reads < FS_WATCH_READS && FsReadWatch(watch); reads++)
        {
        }
    }

    FILESYSTEM.telling = false;
    FsFreeStoppedWatches();
}

#else
/// @brief What FsReadFolder gathers.
typedef struct FsFolderRead
{
    const char *fullPath;
    FsEntry *entries; // stb_ds array
    bool failed;
} FsFolderRead;

static SDL_EnumerationResult SDLCALL FsAddEntry(void *data, const char *folder, const char *name)
{
    (void)folder;
    FsFolderRead *read = data;
    char *path = nullptr;
    SDL_PathInfo info = {0};

    if (SDL_asprintf(&path, "%s%s", read->fullPath, name) < 0)
    {
        read->failed = true;
        return SDL_ENUM_FAILURE;
    }

    bool found = SDL_GetPathInfo(path, &info);
    bool plain = found && info.type == SDL_PATHTYPE_DIRECTORY && FsIsPlainFolder(path);
    SDL_free(path);
    char *copy = found ? SDL_strdup(name) : nullptr;

    // an entry removed while the folder is read is left out
    if (copy != nullptr)
    {
        arrput(read->entries, ((FsEntry){.name = copy, .modified = info.modify_time, .size = info.size, .folder = plain}));
    }

    return SDL_ENUM_CONTINUE;
}

static int SDLCALL FsCompareEntries(const void *a, const void *b)
{
    return SDL_strcmp(((const FsEntry *)a)->name, ((const FsEntry *)b)->name);
}

/// @brief Reads a folder's entries, sorted by name, into an stb_ds array.
/// @return Whether it could be read; if not, the entries are left empty.
static bool FsReadFolder(const char *fullPath, FsEntry **retEntries)
{
    FsFolderRead read = {fullPath, nullptr, false};

    if (!SDL_EnumerateDirectory(fullPath, FsAddEntry, &read) || read.failed)
    {
        FsFreeEntries(read.entries);
        *retEntries = nullptr;
        return false;
    }

    SDL_qsort(read.entries, arrlenu(read.entries), sizeof(FsEntry), FsCompareEntries);
    *retEntries = read.entries;
    return true;
}

/// @brief Starts watching a folder by reading it now.
static bool FsStartWatching(FsWatch *watch, const char *fullPath)
{
    (void)fullPath;
    return FsAddFolder(watch, "");
}

/// @brief Tells a watch of the entries added, removed and changed between two reads of one of its folders, which are sorted by name, so they are walked together.
static void FsTellChanges(FsWatch *watch, const char *folder, const FsEntry *old, const FsEntry *entries)
{
    usz oldCount = arrlenu(old);
    usz count = arrlenu(entries);

    for (usz oldAt = 0, at = 0; (oldAt < oldCount || at < count) && !watch->stopped;)
    {
        int order = oldAt == oldCount ? 1 : at == count ? -1
                                                        : SDL_strcmp(old[oldAt].name, entries[at].name);
        const FsEntry *entry = order < 0 ? &old[oldAt] : &entries[at];
        const char *change = order < 0 ? "removed" : order > 0                                                                        ? "added"
                                                 : old[oldAt].modified != entries[at].modified || old[oldAt].size != entries[at].size ? "changed"
                                                                                                                                      : nullptr;

        if (change != nullptr)
        {
            FsTellChange(watch, folder, entry->name, change, entry->folder && entry->name[0] != '.');
        }

        oldAt += order <= 0 ? 1 : 0;
        at += order >= 0 ? 1 : 0;
    }
}

/// @brief Reads each watched folder again, and tells its watch of the entries added, removed and changed since the last read.
static void FsReadChanges(void *data)
{
    (void)data;
    FILESYSTEM.telling = true;

    // the watches and their folders may change while they are told, so they are counted again each time
    for (usz i = 0; i < arrlenu(FILESYSTEM.watches); i++)
    {
        FsWatch *watch = FILESYSTEM.watches[i];
        FsTellLostFolders(watch);

        for (usz j = 0; j < arrlenu(watch->folders) && !watch->stopped; j++)
        {
            FsEntry *entries = nullptr;

            if (watch->folders[j].lost)
            {
                continue;
            }

            // a folder inside that is gone is told as removed in its own folder, so only the watch's folder is gone
            if (!FsReadFolder(watch->folders[j].fullPath, &entries))
            {
                if (j == 0)
                {
                    FsTellLost(watch, "gone", true);
                }

                continue;
            }

            FsEntry *old = watch->folders[j].entries;
            watch->folders[j].entries = entries;
            char *folder = SDL_strdup(watch->folders[j].folder);

            if (folder != nullptr)
            {
                FsTellChanges(watch, folder, old, entries);
            }

            SDL_free(folder);
            FsFreeEntries(old);
        }
    }

    FILESYSTEM.telling = false;
    FsFreeStoppedWatches();
}
#endif

static void *FsWatchFolder(const char *folder, FsChangedFunction Changed, bool recursive, const char **retError)
{
    *retError = nullptr;

    if (!ECS_Check(FILESYSTEM.plugin, Changed != nullptr, "A watch needs a changed function."))
    {
        return nullptr;
    }

    FsWatch *watch = SDL_calloc(1, sizeof(FsWatch));

    if (watch == nullptr)
    {
        ECS_Fail(FILESYSTEM.plugin, retError, "out of memory");
        ECSService_ReleaseCallback((ECSFunction)Changed);
        return nullptr;
    }

    // the watch is added first, so a watch that fails is freed as any other, which stops inotify's watch and the timer when nothing else uses them
    watch->Changed = Changed;
    watch->recursive = recursive;
    arrput(FILESYSTEM.watches, watch);
    char *fullPath = nullptr;
    bool watching = ECSPath_GetFull(&fullPath, folder) == SHUResult_Ok && SDL_asprintf(&watch->folder, "%s%s", folder, FsMissingSeparator(folder)) >= 0 &&
                    SDL_asprintf(&watch->fullPath, "%s%s", fullPath, FsMissingSeparator(fullPath)) >= 0 && FsStartWatching(watch, fullPath) &&
                    (FILESYSTEM.timer != nullptr || ECSTimer_Start(FILESYSTEM.plugin, &FILESYSTEM.timer, FS_READ_INTERVAL, true, FsReadChanges, nullptr) == SHUResult_Ok);
    ECSPath_Free(fullPath);

    if (!watching)
    {
        ECS_Fail(FILESYSTEM.plugin, retError, "'%s' cannot be watched, or it is a file", folder);
        FsStop(watch);
        return nullptr;
    }

#ifndef _WIN32
    // the folders inside are watched before the watch is given, so a change in any of them after that is told
    if (recursive)
    {
        FsEnter(watch, "", false);
    }
#endif

    return watch;
}

/// @brief The Destroy function of the handle type fs.watch.
static void FsWatchDestroy(void *object)
{
    FsStop(object);
}

/// @brief Stops a watch now, instead of when no one uses its handle.
static void FsUnwatch(void *watch)
{
    ECSHandle_Free(FILESYSTEM.plugin, "watch", watch);
}

#pragma endregion Watches

#pragma region Kinds

/// @brief The fields of a kind's table, as registerKind takes it.
static const char *const FS_KIND_FIELDS[] = {"name", "label", "extensions", "names", "folder", "folders", "icon", "color", "view"};

/// @brief Frees what a plugin gave a kind, and releases its callbacks, which fs no longer calls.
static void FsFreeGiven(FsGiven *given)
{
    SDL_free(given->owner);
    SDL_free(given->kind);

    for (usz i = 0; i < FsField_Count; i++)
    {
        SDL_free(given->fields[i]);
    }

    ECSService_ReleaseCallback((ECSFunction)given->Open);
    ECSService_ReleaseCallback((ECSFunction)given->Make);
    SDL_zero(*given);
}

static void FsFreeKind(FsKind *kind)
{
    FsFreeGiven(&kind->given);
    SDL_free(kind->folder);

    for (usz i = 0; i < arrlenu(kind->extensions); i++)
    {
        SDL_free(kind->extensions[i]);
    }

    arrfree(kind->extensions);

    for (usz i = 0; i < arrlenu(kind->names); i++)
    {
        SDL_free(kind->names[i]);
    }

    arrfree(kind->names);
    SDL_free(kind);
}

static void FsFreeExtension(FsGiven *extension)
{
    FsFreeGiven(extension);
    SDL_free(extension);
}

/// @brief Whether a text is one of a list of texts.
static bool FsIsOneOf(const char *text, const char *const *texts, usz count)
{
    for (usz i = 0; i < count; i++)
    {
        if (SDL_strcmp(text, texts[i]) == 0)
        {
            return true;
        }
    }

    return false;
}

/// @brief Checks that a table has only the named fields that a kind or an extension may have, and no list.
static bool FsCheckNames(const ECSValue *table, const char *const *names, usz count, const char *what)
{
    if (!ECS_Check(FILESYSTEM.plugin, ECSValue_GetListCount(table) == 0, "%s is a table of named fields, without a list.", what))
    {
        return false;
    }

    for (usz i = 0; i < ECSValue_GetTableFieldCount(table); i++)
    {
        const char *name = nullptr;
        (void)ECSValue_GetTableFieldAt(table, i, &name);

        if (!ECS_Check(FILESYSTEM.plugin, FsIsOneOf(name, names, count), "%s has no field '%s'.", what, name))
        {
            return false;
        }
    }

    return true;
}

/// @brief Reads the fields that a plugin gives a kind, label, icon, color and view, each a text or nil, into what it gives.
/// @return false after a misuse; true otherwise, also when memory runs out, which leaves a field nullptr and sets retMemory false.
static bool FsReadFields(const ECSValue *table, FsGiven *given, bool *retMemory)
{
    for (usz i = 0; i < FsField_Count; i++)
    {
        const ECSValue *field = ECSValue_GetTableField(table, FS_FIELDS[i]);
        ECSValueType type = ECSValue_GetType(field);
        const char *text = ECSValue_GetString(field, "");

        if (!ECS_Check(FILESYSTEM.plugin, type == ECSValueType_Nil || (type == ECSValueType_String && text[0] != '\0'), "A kind's %s is a text that is not empty.", FS_FIELDS[i]))
        {
            return false;
        }

        if (type == ECSValueType_Nil)
        {
            continue;
        }

        given->fields[i] = SDL_strdup(text);
        *retMemory = *retMemory && given->fields[i] != nullptr;
    }

    return true;
}

/// @brief The field that two plugins both give a kind, which only one may, or nullptr when they give none twice. A plugin's own gifts never clash.
static const char *FsClash(const FsGiven *first, const FsGiven *second)
{
    if (SDL_strcmp(first->kind, second->kind) != 0 || SDL_strcmp(first->owner, second->owner) == 0)
    {
        return nullptr;
    }

    for (usz i = 0; i < FsField_Count; i++)
    {
        if (first->fields[i] != nullptr && second->fields[i] != nullptr)
        {
            return FS_FIELDS[i];
        }
    }

    if (first->Open != nullptr && second->Open != nullptr)
    {
        return "open";
    }

    return first->Make != nullptr && second->Make != nullptr ? "make" : nullptr;
}

/// @brief Checks that what a plugin gives a kind gives no field that another plugin gives it already, in the kind itself or in an extension.
static bool FsCheckClashes(const FsGiven *given)
{
    for (usz i = 0; i < arrlenu(FILESYSTEM.kinds); i++)
    {
        const char *clash = FsClash(given, &FILESYSTEM.kinds[i]->given);

        if (!ECS_Check(FILESYSTEM.plugin, clash == nullptr, "The kind '%s' has its %s from %s already, so %s cannot give it.", given->kind, clash, FILESYSTEM.kinds[i]->given.owner, given->owner))
        {
            return false;
        }
    }

    for (usz i = 0; i < arrlenu(FILESYSTEM.extensions); i++)
    {
        const char *clash = FsClash(given, FILESYSTEM.extensions[i]);

        if (!ECS_Check(FILESYSTEM.plugin, clash == nullptr, "The kind '%s' has its %s from %s already, so %s cannot give it.", given->kind, clash, FILESYSTEM.extensions[i]->owner, given->owner))
        {
            return false;
        }
    }

    return true;
}

/// @brief Whether a kind holds files with an ending, in any case, which is not text that ends there: its length is given.
static bool FsHoldsEnding(const FsKind *kind, const char *ending, usz length)
{
    for (usz i = 0; ending != nullptr && i < arrlenu(kind->extensions); i++)
    {
        if (SDL_strlen(kind->extensions[i]) == length && SDL_strncasecmp(kind->extensions[i], ending, length) == 0)
        {
            return true;
        }
    }

    return false;
}

/// @brief Whether a kind holds files or folders of a name, in any case, which is not text that ends there: its length is given.
static bool FsHoldsName(const FsKind *kind, const char *name, usz length)
{
    for (usz i = 0; i < arrlenu(kind->names); i++)
    {
        if (SDL_strlen(kind->names[i]) == length && SDL_strncasecmp(kind->names[i], name, length) == 0)
        {
            return true;
        }
    }

    return false;
}

/// @brief Reads a kind's folder and whether it holds folders.
static bool FsReadKindFolder(const ECSValue *desc, FsKind *kind, bool *retMemory)
{
    const ECSValue *folder = ECSValue_GetTableField(desc, "folder");
    const ECSValue *folders = ECSValue_GetTableField(desc, "folders");
    const char *text = ECSValue_GetString(folder, "");
    usz length = SDL_strlen(text);
    bool valid = ECSValue_GetType(folder) == ECSValueType_Nil ||
                 (ECSValue_GetType(folder) == ECSValueType_String && (length == 0 || (text[length - 1] == '/' && text[0] != '/' && SDL_strchr(text, '\\') == nullptr)));

    if (!ECS_Check(FILESYSTEM.plugin, valid, "A kind's folder is a path in the folder that ends with /, such as nodes/, or empty: '%s' is not.", text) ||
        !ECS_Check(FILESYSTEM.plugin, ECSValue_GetType(folders) == ECSValueType_Nil || ECSValue_GetType(folders) == ECSValueType_Bool, "A kind's folders is true or false."))
    {
        return false;
    }

    kind->folder = SDL_strdup(text);
    kind->folders = ECSValue_GetBool(folders, false);
    *retMemory = *retMemory && kind->folder != nullptr;
    return true;
}

/// @brief Reads a kind's names: a list of the names of the files or folders that it holds, such as manifest.lua, without a slash.
static bool FsReadKindNames(const ECSValue *desc, FsKind *kind, bool *retMemory)
{
    const ECSValue *names = ECSValue_GetTableField(desc, "names");
    ECSValueType type = ECSValue_GetType(names);
    usz count = ECSValue_GetListCount(names);

    if (!ECS_Check(FILESYSTEM.plugin, type == ECSValueType_Nil || type == ECSValueType_Table, "A kind's names are a list of texts."))
    {
        return false;
    }

    for (usz i = 0; i < count; i++)
    {
        const ECSValue *item = ECSValue_GetListItem(names, i);
        const char *name = ECSValue_GetString(item, "");
        bool valid = ECSValue_GetType(item) == ECSValueType_String && name[0] != '\0' && SDL_strchr(name, '/') == nullptr && SDL_strchr(name, '\\') == nullptr;

        if (!ECS_Check(FILESYSTEM.plugin, valid, "A kind's name of a file is a name without a folder, such as manifest.lua: '%s' is not.", name))
        {
            return false;
        }

        char *copy = SDL_strdup(name);
        *retMemory = *retMemory && copy != nullptr;

        if (copy != nullptr)
        {
            arrput(kind->names, copy);
        }
    }

    return true;
}

/// @brief Reads a kind's extensions: a list of endings in lower case, without the dot; none for a kind of folders, and at least one for a kind of files without names.
static bool FsReadKindExtensions(const ECSValue *desc, FsKind *kind, bool *retMemory)
{
    const ECSValue *extensions = ECSValue_GetTableField(desc, "extensions");
    ECSValueType type = ECSValue_GetType(extensions);
    usz count = ECSValue_GetListCount(extensions);
    bool counted = kind->folders ? count == 0 : count > 0 || arrlenu(kind->names) > 0;

    if (!ECS_Check(FILESYSTEM.plugin, type == ECSValueType_Nil || type == ECSValueType_Table, "A kind's extensions are a list of texts.") ||
        !ECS_Check(FILESYSTEM.plugin, counted, kind->folders ? "A kind of folders has no extensions." : "A kind of files names its extensions, such as { \"png\" }, or its files' names."))
    {
        return false;
    }

    for (usz i = 0; i < count; i++)
    {
        const ECSValue *item = ECSValue_GetListItem(extensions, i);
        const char *ending = ECSValue_GetString(item, "");
        bool valid = ECSValue_GetType(item) == ECSValueType_String && ending[0] != '\0';

        for (const char *letter = ending; valid && *letter != '\0'; letter++)
        {
            valid = *letter != '.' && *letter != '/' && *letter != '\\' && SDL_tolower((unsigned char)*letter) == (unsigned char)*letter;
        }

        if (!ECS_Check(FILESYSTEM.plugin, valid, "A kind's extension is an ending in lower case without the dot, such as png: '%s' is not.", ending))
        {
            return false;
        }

        char *copy = SDL_strdup(ending);
        *retMemory = *retMemory && copy != nullptr;

        if (copy != nullptr)
        {
            arrput(kind->extensions, copy);
        }
    }

    return true;
}

/// @brief Reads a kind's table into a kind. Its owner is the first part of its name, as OpenECS names what a plugin declares after the plugin.
static bool FsReadKind(const ECSValue *desc, FsKind *kind, bool *retMemory)
{
    if (!ECS_Check(FILESYSTEM.plugin, ECSValue_GetType(desc) == ECSValueType_Table, "A kind is a table of its fields.") ||
        !FsCheckNames(desc, FS_KIND_FIELDS, SDL_arraysize(FS_KIND_FIELDS), "A kind"))
    {
        return false;
    }

    const char *name = ECSValue_GetString(ECSValue_GetTableField(desc, "name"), "");
    const char *dot = SDL_strchr(name, '.');
    usz ownerLength = dot != nullptr ? (usz)(dot - name) : SDL_strlen(name);

    if (!ECS_Check(FILESYSTEM.plugin, ownerLength > 0 && (dot == nullptr || dot[1] != '\0'), "A kind's name is its plugin's name, or that, a dot and more, such as image or notes.dried: '%s' is not.", name))
    {
        return false;
    }

    kind->given.owner = SDL_strndup(name, ownerLength);
    kind->given.kind = SDL_strdup(name);
    *retMemory = kind->given.owner != nullptr && kind->given.kind != nullptr;

    if (!FsReadFields(desc, &kind->given, retMemory) || !FsReadKindFolder(desc, kind, retMemory) || !FsReadKindNames(desc, kind, retMemory) ||
        !FsReadKindExtensions(desc, kind, retMemory))
    {
        return false;
    }

    return ECS_Check(FILESYSTEM.plugin, ECSValue_GetType(ECSValue_GetTableField(desc, "label")) == ECSValueType_String, "The kind '%s' needs a label, such as \"Image\".", name);
}

/// @brief Checks that a kind holds no file that another kind holds, by its name or its ending, in the same folder, and gives no field that an extension of it gives already.
static bool FsCheckKind(const FsKind *kind)
{
    for (usz i = 0; i < arrlenu(FILESYSTEM.kinds); i++)
    {
        const FsKind *other = FILESYSTEM.kinds[i];

        // the same name is the same plugin's, which registers it again, as when it reloads
        if (SDL_strcmp(other->given.kind, kind->given.kind) == 0 || other->folders != kind->folders || SDL_strcmp(other->folder, kind->folder) != 0)
        {
            continue;
        }

        // kinds of folders without names both hold every folder directly inside it
        if (!ECS_Check(FILESYSTEM.plugin, !kind->folders || arrlenu(kind->names) > 0 || arrlenu(other->names) > 0, "The kinds '%s' and '%s' both hold the folders in '%s'.", other->given.kind,
                       kind->given.kind, kind->folder))
        {
            return false;
        }

        for (usz j = 0; j < arrlenu(kind->names); j++)
        {
            const char *name = kind->names[j];

            if (!ECS_Check(FILESYSTEM.plugin, !FsHoldsName(other, name, SDL_strlen(name)), "The kinds '%s' and '%s' both hold what is named %s in '%s'.", other->given.kind, kind->given.kind,
                           name, kind->folder))
            {
                return false;
            }
        }

        for (usz j = 0; j < arrlenu(kind->extensions); j++)
        {
            const char *ending = kind->extensions[j];

            if (!ECS_Check(FILESYSTEM.plugin, !FsHoldsEnding(other, ending, SDL_strlen(ending)), "The kinds '%s' and '%s' both hold the files ending in .%s in '%s'.", other->given.kind,
                           kind->given.kind, ending, kind->folder))
            {
                return false;
            }
        }
    }

    return FsCheckClashes(&kind->given);
}

/// @brief The registered kind of a name, or -1.
static ptrdiff_t FsFindKind(const char *name)
{
    for (usz i = 0; i < arrlenu(FILESYSTEM.kinds); i++)
    {
        if (SDL_strcmp(FILESYSTEM.kinds[i]->given.kind, name) == 0)
        {
            return (ptrdiff_t)i;
        }
    }

    return -1;
}

static void FsRegisterKind(const ECSValue *desc, FsOpenFunction Open, FsMakeFunction Make)
{
    FsKind *kind = SDL_calloc(1, sizeof(FsKind));

    if (kind == nullptr)
    {
        ECS_LogError(FILESYSTEM.plugin, "Out of memory: a kind of file is not registered.");
        ECSService_ReleaseCallback((ECSFunction)Open);
        ECSService_ReleaseCallback((ECSFunction)Make);
        return;
    }

    kind->given.Open = Open;
    kind->given.Make = Make;
    bool memory = true;

    bool valid = FsReadKind(desc, kind, &memory);

    if (valid && !memory)
    {
        ECS_LogError(FILESYSTEM.plugin, "Out of memory: a kind of file is not registered.");
    }

    if (!valid || !memory || !FsCheckKind(kind))
    {
        FsFreeKind(kind);
        return;
    }

    ptrdiff_t found = FsFindKind(kind->given.kind);

    if (found >= 0)
    {
        FsFreeKind(FILESYSTEM.kinds[found]);
        FILESYSTEM.kinds[found] = kind;
    }
    else
    {
        arrput(FILESYSTEM.kinds, kind);
    }
}

static void FsExtendKind(const char *plugin, const char *name, const ECSValue *fields, FsOpenFunction Open, FsMakeFunction Make)
{
    FsGiven *extension = SDL_calloc(1, sizeof(FsGiven));

    if (extension == nullptr)
    {
        ECS_LogError(FILESYSTEM.plugin, "Out of memory: the kind '%s' is not extended.", name);
        ECSService_ReleaseCallback((ECSFunction)Open);
        ECSService_ReleaseCallback((ECSFunction)Make);
        return;
    }

    extension->Open = Open;
    extension->Make = Make;
    extension->owner = SDL_strdup(plugin);
    extension->kind = SDL_strdup(name);
    bool memory = extension->owner != nullptr && extension->kind != nullptr;
    ECSValueType type = ECSValue_GetType(fields);
    bool valid = ECS_Check(FILESYSTEM.plugin, plugin[0] != '\0' && SDL_strchr(plugin, '.') == nullptr, "An extension names the plugin that gives it, such as notes, not '%s'.", plugin) &&
                 ECS_Check(FILESYSTEM.plugin, name[0] != '\0', "An extension names the kind that it extends.") &&
                 ECS_Check(FILESYSTEM.plugin, type == ECSValueType_Nil || type == ECSValueType_Table, "An extension's fields are a table.") &&
                 (type == ECSValueType_Nil || FsCheckNames(fields, FS_FIELDS, FsField_Count, "An extension, which gives label, icon, color and view but never extensions, a folder or a name,")) &&
                 FsReadFields(fields, extension, &memory);

    if (!valid || !memory || !FsCheckClashes(extension))
    {
        if (valid && !memory)
        {
            ECS_LogError(FILESYSTEM.plugin, "Out of memory: the kind '%s' is not extended.", name);
        }

        FsFreeExtension(extension);
        return;
    }

    // a plugin that extends a kind again, as when it reloads, replaces what it gave
    for (usz i = 0; i < arrlenu(FILESYSTEM.extensions); i++)
    {
        if (SDL_strcmp(FILESYSTEM.extensions[i]->owner, plugin) == 0 && SDL_strcmp(FILESYSTEM.extensions[i]->kind, name) == 0)
        {
            FsFreeExtension(FILESYSTEM.extensions[i]);
            FILESYSTEM.extensions[i] = extension;
            return;
        }
    }

    arrput(FILESYSTEM.extensions, extension);
}

/// @brief Where a kind's folder ends in a path, nearest the path's own name, which starts at start; 0 for a kind without a folder; -1 if it does not hold the path.
/// A folder is matched wherever it is, at the path's start or after a slash, so nodes/ holds nodes/a.lua and game/nodes/a.lua alike.
static ptrdiff_t FsFolderEnd(const FsKind *kind, const char *path, usz start, bool named)
{
    usz folderLength = SDL_strlen(kind->folder);

    // a kind of folders without names holds those directly inside its folder; any other holds what is inside it, as deep as it is
    if (kind->folders && !named)
    {
        bool inside = folderLength == 0 ? start == 0 : start >= folderLength && SDL_strncmp(path + start - folderLength, kind->folder, folderLength) == 0 && (start == folderLength || path[start - folderLength - 1] == '/');
        return inside ? (ptrdiff_t)start : -1;
    }

    if (folderLength == 0)
    {
        return 0;
    }

    for (usz place = start + 1; place-- > 0;)
    {
        if (place + folderLength <= start && (place == 0 || path[place - 1] == '/') && SDL_strncmp(path + place, kind->folder, folderLength) == 0)
        {
            return (ptrdiff_t)(place + folderLength);
        }
    }

    return -1;
}

/// @brief How a kind holds a path, which FsMatch compares.
typedef struct FsHold
{
    FsKind *kind;        // or nullptr, for none yet
    bool named;          // it holds the path by its name, not its ending
    ptrdiff_t folderEnd; // where its folder ends in the path
    usz folderLength;
} FsHold;

/// @brief Whether a kind holds a path better than the best so far: by its name before its ending, then by the folder nearest the path's name, then by the longest.
static bool FsHoldsBetter(const FsHold *hold, const FsHold *best)
{
    if (best->kind == nullptr || hold->named != best->named)
    {
        return best->kind == nullptr || hold->named;
    }

    return hold->folderEnd != best->folderEnd ? hold->folderEnd > best->folderEnd : hold->folderLength > best->folderLength;
}

/// @brief The kind of a path: a path ending with / is a folder. A kind that holds it by its name beats one that holds it by its ending; then the kind whose folder
/// is nearest the path's name wins, and then the longest folder.
static FsKind *FsMatch(const char *path)
{
    usz length = SDL_strlen(path);
    bool folder = length > 0 && path[length - 1] == '/';
    usz end = folder ? length - 1 : length;
    usz start = end;

    while (start > 0 && path[start - 1] != '/')
    {
        start--;
    }

    // the ending is what follows the name's last dot
    const char *ending = nullptr;
    usz endingLength = 0;

    for (usz i = end; ending == nullptr && i > start; i--)
    {
        if (path[i - 1] == '.')
        {
            ending = path + i;
            endingLength = end - i;
        }
    }

    FsHold best = {0};

    for (usz i = 0; i < arrlenu(FILESYSTEM.kinds); i++)
    {
        FsKind *kind = FILESYSTEM.kinds[i];
        bool named = FsHoldsName(kind, path + start, end - start);
        bool held = named || (kind->folders ? arrlenu(kind->names) == 0 : FsHoldsEnding(kind, ending, endingLength));

        if (kind->folders != folder || end == start || !held)
        {
            continue;
        }

        FsHold hold = {kind, named, FsFolderEnd(kind, path, start, named), SDL_strlen(kind->folder)};

        if (hold.folderEnd >= 0 && FsHoldsBetter(&hold, &best))
        {
            best = hold;
        }
    }

    return best.kind;
}

/// @brief A field of a kind: its own, or the one that an extension gives; nullptr if none gives it.
static const char *FsFieldOf(const FsKind *kind, FsField field)
{
    if (kind->given.fields[field] != nullptr)
    {
        return kind->given.fields[field];
    }

    for (usz i = 0; i < arrlenu(FILESYSTEM.extensions); i++)
    {
        if (FILESYSTEM.extensions[i]->fields[field] != nullptr && SDL_strcmp(FILESYSTEM.extensions[i]->kind, kind->given.kind) == 0)
        {
            return FILESYSTEM.extensions[i]->fields[field];
        }
    }

    return nullptr;
}

/// @brief The function that opens a kind's files, its own or an extension's, or nullptr.
static FsOpenFunction FsOpenerOf(const FsKind *kind)
{
    for (usz i = 0; kind->given.Open == nullptr && i < arrlenu(FILESYSTEM.extensions); i++)
    {
        if (FILESYSTEM.extensions[i]->Open != nullptr && SDL_strcmp(FILESYSTEM.extensions[i]->kind, kind->given.kind) == 0)
        {
            return FILESYSTEM.extensions[i]->Open;
        }
    }

    return kind->given.Open;
}

/// @brief The function that makes a kind's files, its own or an extension's, or nullptr.
static FsMakeFunction FsMakerOf(const FsKind *kind)
{
    for (usz i = 0; kind->given.Make == nullptr && i < arrlenu(FILESYSTEM.extensions); i++)
    {
        if (FILESYSTEM.extensions[i]->Make != nullptr && SDL_strcmp(FILESYSTEM.extensions[i]->kind, kind->given.kind) == 0)
        {
            return FILESYSTEM.extensions[i]->Make;
        }
    }

    return kind->given.Make;
}

static SHUResult FsSetText(ECSValue *table, const char *name, const char *text)
{
    ECSValue *field = nullptr;
    SHU_ReturnResult(ECSValue_SetTableField(table, name, &field));
    return ECSValue_SetString(field, text);
}

static SHUResult FsSetBool(ECSValue *table, const char *name, bool value)
{
    ECSValue *field = nullptr;
    SHU_ReturnResult(ECSValue_SetTableField(table, name, &field));
    ECSValue_SetBool(field, value);
    return SHUResult_Ok;
}

/// @brief Makes a value a table of a kind, with the fields that its extensions give, and whether a plugin opens and makes its files.
static SHUResult FsFillKind(const FsKind *kind, ECSValue *retKind)
{
    ECSValue_SetTable(retKind);
    SHU_ReturnResult(FsSetText(retKind, "name", kind->given.kind));
    SHU_ReturnResult(FsSetText(retKind, "folder", kind->folder));
    SHU_ReturnResult(FsSetBool(retKind, "folders", kind->folders));
    SHU_ReturnResult(FsSetBool(retKind, "opens", FsOpenerOf(kind) != nullptr));
    SHU_ReturnResult(FsSetBool(retKind, "makes", FsMakerOf(kind) != nullptr));

    for (usz i = 0; i < FsField_Count; i++)
    {
        const char *text = FsFieldOf(kind, (FsField)i);

        if (text != nullptr)
        {
            SHU_ReturnResult(FsSetText(retKind, FS_FIELDS[i], text));
        }
    }

    ECSValue *extensions = nullptr;
    SHU_ReturnResult(ECSValue_SetTableField(retKind, "extensions", &extensions));
    ECSValue_SetTable(extensions);

    for (usz i = 0; i < arrlenu(kind->extensions); i++)
    {
        ECSValue *item = nullptr;
        SHU_ReturnResult(ECSValue_AddListItem(extensions, &item));
        SHU_ReturnResult(ECSValue_SetString(item, kind->extensions[i]));
    }

    ECSValue *names = nullptr;
    SHU_ReturnResult(ECSValue_SetTableField(retKind, "names", &names));
    ECSValue_SetTable(names);

    for (usz i = 0; i < arrlenu(kind->names); i++)
    {
        ECSValue *item = nullptr;
        SHU_ReturnResult(ECSValue_AddListItem(names, &item));
        SHU_ReturnResult(ECSValue_SetString(item, kind->names[i]));
    }

    return SHUResult_Ok;
}

static void FsKindOf(const char *path, ECSValue *retKind)
{
    const FsKind *kind = FsMatch(path);

    if (kind == nullptr || FsFillKind(kind, retKind) != SHUResult_Ok)
    {
        ECSValue_SetNil(retKind);
    }
}

static int SDLCALL FsCompareKinds(const void *first, const void *second)
{
    return SDL_strcmp((*(FsKind *const *)first)->given.kind, (*(FsKind *const *)second)->given.kind);
}

static void FsListKinds(ECSValue *retKinds)
{
    ECSValue_SetTable(retKinds);
    usz count = arrlenu(FILESYSTEM.kinds);
    FsKind **sorted = count > 0 ? SDL_malloc(count * sizeof(FsKind *)) : nullptr;

    if (count > 0 && sorted == nullptr)
    {
        return;
    }

    if (count > 0)
    {
        SDL_memcpy(sorted, FILESYSTEM.kinds, count * sizeof(FsKind *));
        SDL_qsort(sorted, count, sizeof(FsKind *), FsCompareKinds);
    }

    for (usz i = 0; i < count; i++)
    {
        ECSValue *item = nullptr;

        if (ECSValue_AddListItem(retKinds, &item) || FsFillKind(sorted[i], item))
        {
            break;
        }
    }

    SDL_free(sorted);
}

static bool FsOpenFile(const char *path, const char **retError)
{
    *retError = nullptr;
    const FsKind *kind = FsMatch(path);
    FsOpenFunction Open = kind != nullptr ? FsOpenerOf(kind) : nullptr;

    if (Open == nullptr)
    {
        ECS_Fail(FILESYSTEM.plugin, retError, "no plugin opens '%s'", path);
        return false;
    }

    Open(path);
    return true;
}

static bool FsMakeFile(const char *name, const char *path, const char **retError)
{
    *retError = nullptr;
    ptrdiff_t found = FsFindKind(name);
    FsMakeFunction Make = found >= 0 ? FsMakerOf(FILESYSTEM.kinds[found]) : nullptr;

    if (Make == nullptr)
    {
        ECS_Fail(FILESYSTEM.plugin, retError, found >= 0 ? "no plugin makes files of the kind '%s'" : "there is no kind '%s'", name);
        return false;
    }

    const char *error = nullptr;

    if (!Make(path, &error))
    {
        ECS_Fail(FILESYSTEM.plugin, retError, "%s", error != nullptr ? error : "the file was not made");
        return false;
    }

    return true;
}

/// @brief Whether a plugin of a list of plugins, as ECSPlugins_List gives it, is enabled.
static bool FsRuns(const ECSValue *plugins, const char *name)
{
    for (usz i = 0; i < ECSValue_GetListCount(plugins); i++)
    {
        const ECSValue *plugin = ECSValue_GetListItem(plugins, i);

        if (SDL_strcmp(ECSValue_GetString(ECSValue_GetTableField(plugin, "name"), ""), name) == 0)
        {
            return ECSValue_GetBool(ECSValue_GetTableField(plugin, "enabled"), false);
        }
    }

    return false;
}

/// @brief Takes away the kinds and extensions of the plugins that stopped, after plugins were enabled or disabled.
static void FsPluginsChanged(void *data, const char *name, const ECSValue *value)
{
    (void)data;
    (void)name;
    (void)value;
    ECSValue *plugins = nullptr;

    if (ECSValue_Create(&plugins) || ECSPlugins_List(plugins))
    {
        ECSValue_Destroy(&plugins);
        return;
    }

    for (usz i = arrlenu(FILESYSTEM.kinds); i > 0; i--)
    {
        if (!FsRuns(plugins, FILESYSTEM.kinds[i - 1]->given.owner))
        {
            FsFreeKind(FILESYSTEM.kinds[i - 1]);
            arrdel(FILESYSTEM.kinds, i - 1);
        }
    }

    for (usz i = arrlenu(FILESYSTEM.extensions); i > 0; i--)
    {
        if (!FsRuns(plugins, FILESYSTEM.extensions[i - 1]->owner))
        {
            FsFreeExtension(FILESYSTEM.extensions[i - 1]);
            arrdel(FILESYSTEM.extensions, i - 1);
        }
    }

    ECSValue_Destroy(&plugins);
}

#pragma endregion Kinds

/// @brief Stops every watch and forgets the kinds of file; the Destroy function of the plugin.
static void FsFree(void *data)
{
    (void)data;

    while (arrlenu(FILESYSTEM.watches) > 0)
    {
        FsFreeWatch(FILESYSTEM.watches[0]);
    }

#ifdef __linux__
    if (FILESYSTEM.inotify >= 0)
    {
        close(FILESYSTEM.inotify);
    }
#endif

    arrfree(FILESYSTEM.watches);
    ECSEvent_Unsubscribe(&FILESYSTEM.pluginsChanged);

    for (usz i = 0; i < arrlenu(FILESYSTEM.kinds); i++)
    {
        FsFreeKind(FILESYSTEM.kinds[i]);
    }

    for (usz i = 0; i < arrlenu(FILESYSTEM.extensions); i++)
    {
        FsFreeExtension(FILESYSTEM.extensions[i]);
    }

    arrfree(FILESYSTEM.kinds);
    arrfree(FILESYSTEM.extensions);
    SDL_free(FILESYSTEM.current);
    SDL_Quit();
    SDL_zero(FILESYSTEM);
    FILESYSTEM.inotify = -1;
}

#pragma endregion Source Only

SHUResult ECSPlugin_Init(ECSPlugin plugin)
{
    FILESYSTEM.plugin = plugin;
    const ECSPluginDesc desc = {.Destroy = FsFree};
    SHU_ReturnResult(ECSPlugin_Register(plugin, &desc));
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "watch", FsWatchDestroy));

    char *trash = FsDefaultTrash();
    const ECSSettingDesc trashFolder = {
        .name = "trashFolder",
        .type = ECSSettingType_Folder,
        .description = "Fallback folder when fs.trash cannot use the system trash; leave empty to fail instead",
        .defaultString = trash != nullptr ? trash : "",
    };
    SHUResult declared = ECSSetting_Declare(plugin, &trashFolder);
    SDL_free(trash);
    SHU_ReturnResult(declared);
    SHU_ReturnResult(ECSEvent_Subscribe(plugin, &FILESYSTEM.pluginsChanged, "ecs.pluginsChanged", FsPluginsChanged, nullptr));

    const struct
    {
        const char *name;
        ECSFunction function;
        const char *signature;
        const char *description;
    } functions[] = {
        {"info", (ECSFunction)FsInfo, "void(string path, out value<fs.Info?> info)",
         "Tell what a path is: its type (file, folder or other), size and when it changed; nothing if it does not exist\n"
         "@param path The path; a relative path starts at the executable's folder\n"
         "@param info Its type, \"file\", \"folder\" or \"other\", its size in bytes, and modified, when it last changed, in seconds since 1970; nothing if the path does not exist"},
        {"list", (ECSFunction)FsList, "void(string folder, string pattern, out value<fs.Entry[]?> entries, out string error)",
         "List the entries of a folder whose names match a pattern, such as *.lua, by name; an empty pattern matches every name\n"
         "@param folder The folder's path; a relative path starts at the executable's folder\n"
         "@param pattern The names to list: * stands for any characters but /, and ? for one; empty for every name\n"
         "@param entries The entries, sorted by name, each with its name and the fields of info; the entries of the folder's folders are not listed; nothing if the folder cannot be read\n"
         "@param error Why the folder cannot be read, or nothing"},
        {"makeFolder", (ECSFunction)FsMakeFolder, "bool(string path, out string error)",
         "Make a folder, and the folders above it that are missing\n"
         "@param path The folder's path; a relative path starts at the executable's folder\n"
         "@param error Why it failed, or nothing\n"
         "@return False if it fails"},
        {"read", (ECSFunction)FsRead, "void(string path, out value<string?> data, out string error)",
         "Read a whole file\n"
         "@param path The file's path; a relative path starts at the executable's folder\n"
         "@param data What the file holds, as bytes; nothing if it cannot be read\n"
         "@param error Why it cannot be read, or nothing"},
        {"readPart", (ECSFunction)FsReadPart, "void(string path, int64 from, int64 size, out value<string?> data, out string error)",
         "Read a part of a file: size bytes from a place in it, fewer at its end\n"
         "@param path The file's path; a relative path starts at the executable's folder\n"
         "@param from Where the part starts, in bytes from the file's start; 0 or more\n"
         "@param size How many bytes to read at most; 0 or more\n"
         "@param data The part, as bytes, empty past the file's end; nothing if it cannot be read\n"
         "@param error Why it cannot be read, or nothing"},
        {"write", (ECSFunction)FsWrite, "bool(string path, buffer data, out string error)",
         "Write a whole file, replacing it, and make the folders above it that are missing; a write that fails leaves the old file as it was\n"
         "@param path The file's path; a relative path starts at the executable's folder\n"
         "@param data What the file holds\n"
         "@param error Why it failed, or nothing\n"
         "@return False if it fails"},
        {"move", (ECSFunction)FsMove, "bool(string from, string to, out string error)",
         "Move or rename a file or a folder, to a path that is free, making the folders above it that are missing\n"
         "@param from The path; a relative path starts at the executable's folder\n"
         "@param to The new path, which must be free; a relative path starts at the executable's folder\n"
         "@param error Why it failed, or nothing\n"
         "@return False if it fails, and nothing moved"},
        {"copy", (ECSFunction)FsCopy, "bool(string from, string to, out string error)",
         "Copy a file, or a folder with all in it, to a path that is free, making the folders above it that are missing\n"
         "@param from The path; a relative path starts at the executable's folder\n"
         "@param to The new path, which must be free; a relative path starts at the executable's folder\n"
         "@param error Why it failed, or nothing\n"
         "@return False if it fails, and nothing copied"},
        {"remove", (ECSFunction)FsRemove, "bool(string path, out string error)",
         "Remove a file, or a folder with all in it, for good; a link is removed, not what it leads to\n"
         "@param path The path; a relative path starts at the executable's folder\n"
         "@param error Why it failed, or nothing\n"
         "@return False if it fails; what was removed before the failure stays removed"},
        {"trash", (ECSFunction)FsTrash, "bool(string path, out string error)",
         "Move a file or a folder to the system's trash, or, where its drive has none, into the folder of the setting fs.trashFolder\n"
         "@param path The path; a relative path starts at the executable's folder\n"
         "@param error Why it failed, or nothing\n"
         "@return False if it fails, and nothing moved"},
        {"watch", (ECSFunction)FsWatchFolder, "handle<fs.watch>(string folder, keep fn<void(string folder, string name, string change)> changed, bool recursive, out string error)",
         "Watch a folder: changed gets each entry that is added, removed or changed in it, with the change; and in the folders inside it too when it is recursive\n"
         "@param folder The folder's path; a relative path starts at the executable's folder\n"
         "@param changed Called on the main thread for each change: its folder is the folder of the entry, as given and ending with /, its name the entry's name, and its change \"added\", \"removed\" or \"changed\"; with an empty name, "
         "\"overflow\" says that changes of its folder were lost, so the folder is read again, and \"gone\" that the watched folder was removed or can no longer be watched; not called after the watch stops\n"
         "@param recursive Watch the folders inside too, as deep as they go, apart from those whose names start with a dot, such as .git; a folder that comes is watched, and what it holds is told as added\n"
         "@param error Why the folder cannot be watched, or nothing\n"
         "@return The watch, or nothing if the folder cannot be watched, or it is a file"},
        {"unwatch", (ECSFunction)FsUnwatch, "void(handle<fs.watch> watch)",
         "Stop watching a folder now, instead of when no one uses its handle\n"
         "@param watch The watch, as watch gives it; its handle must not be used after"},
        {"registerKind", (ECSFunction)FsRegisterKind, "void(value<fs.Kind> kind, keep fn<void(string path)> open, keep fn<bool(string path, out string error)> make)",
         "Register a kind of file that a plugin reads or makes, so tools tell its files by their names, endings and folder; it goes when the plugin stops\n"
         "@param kind Its name, the plugin's or that, a dot and more, such as image or notes.dried, its label, the extensions and names of its files, its folder, and its icon, color and view (fs.Kind)\n"
         "@param open Opens a file of the kind, as at a double click, by its path as openFile gets it; nil for none\n"
         "@param make Makes a new file of the kind at a path, as the files panel's New does, giving false and why when it cannot; nil for none"},
        {"extendKind", (ECSFunction)FsExtendKind,
         "void(string plugin, string name, value<fs.KindFields?> fields, keep fn<void(string path)> open, keep fn<bool(string path, out string error)> make)",
         "Give another plugin's kind of file fields or functions that it lacks, such as how a tool opens images; it goes when the plugin that gives them stops\n"
         "@param plugin The plugin that gives them, which may name a kind that is not registered yet\n"
         "@param name The kind, such as image\n"
         "@param fields Its label, icon, color and view, each given by one plugin only; never its extensions, names or folder (fs.KindFields)\n"
         "@param open Opens a file of the kind, by its path as openFile gets it; nil for none\n"
         "@param make Makes a new file of the kind at a path, giving false and why when it cannot; nil for none"},
        {"kindOf", (ECSFunction)FsKindOf, "void(string path, out value<fs.KindInfo?> kind)",
         "Tell the kind of a file or a folder, by its name or its ending and the folders it is in\n"
         "@param path Its path in the folder that a tool shows, such as nodes/player.lua; a folder's ends with /\n"
         "@param kind Its kind, with the fields that extensions give, and whether a plugin opens and makes its files; nothing if no kind holds it"},
        {"listKinds", (ECSFunction)FsListKinds, "void(out value<fs.KindInfo[]> kinds)",
         "List the registered kinds of file, by name\n"
         "@param kinds Each kind, as kindOf gives it"},
        {"openFile", (ECSFunction)FsOpenFile, "bool(string path, out string error)",
         "Open a file with the function that its kind's plugin, or one that extends it, gives\n"
         "@param path Its path, as kindOf takes it, which the function gets\n"
         "@param error Why it did not open, as when no plugin opens its kind; nothing if it did\n"
         "@return True if a plugin opened it"},
        {"makeFile", (ECSFunction)FsMakeFile, "bool(string kind, string path, out string error)",
         "Make a new file of a kind with the function that its plugin, or one that extends it, gives\n"
         "@param kind The kind's name\n"
         "@param path Where the file goes, which the function gets and may change, such as by adding its ending\n"
         "@param error Why it was not made; nothing if it was\n"
         "@return True if it was made"},
        {"folder", (ECSFunction)FsFolder, "string(string name)",
         "Give a folder by name: executable, home, desktop, documents, downloads, music, pictures, videos, screenshots or templates\n"
         "@param name The folder's name: executable, the executable's folder, or one of the user's folders: home, desktop, documents, downloads, music, pictures, videos, screenshots or templates\n"
         "@return The folder's path, ending with /; nothing if the system does not have it or the name is not one of these"},
        {"setExecutable", (ECSFunction)FsSetExecutable, "bool(string path, bool executable, out string error)",
         "Give a file the mark that lets it run, or take it away; Windows has no such mark, so there it changes nothing\n"
         "@param path The file's path; a relative path starts at the executable's folder\n"
         "@param executable True to let it run, as each who may read it; false to take the mark away\n"
         "@param error Why it was not changed; nothing if it was\n"
         "@return True if it was changed, or on Windows if it is there"},
        {"currentFolder", (ECSFunction)FsCurrentFolder, "string()",
         "Give the folder that the program was started in, its working folder; a relative path starts at the executable's folder, not at it\n"
         "@return The folder's full path, with / between its folders and at its end; nothing if the system does not tell it"},
        {"isInside", (ECSFunction)FsIsInsidePath, "bool(string path, string folder)",
         "Tell whether a path is a folder or inside it, by their full forms, as ecs.path.full makes them; on Windows in any case\n"
         "@param path The path\n"
         "@param folder The folder\n"
         "@return True if the path is the folder or inside it; /a/bc is not inside /a/b"},
    };

    for (usz i = 0; i < SDL_arraysize(functions); i++)
    {
        SHU_ReturnResult(ECSService_RegisterFunction(plugin, functions[i].name, functions[i].function, functions[i].signature, functions[i].description));
    }

    // Lua calls these on a handle, such as handle:stop(...); C calls the functions themselves (OpenECS DESIGN 10.6)
    const struct
    {
        const char *type;
        const char *method;
        const char *function;
    } methods[] = {
        {"watch", "stop", "unwatch"},
    };

    for (usz i = 0; i < SDL_arraysize(methods); i++)
    {
        SHU_ReturnResult(ECSHandle_AddMethod(plugin, methods[i].type, methods[i].method, methods[i].function));
    }

    return SHUResult_Ok;
}
