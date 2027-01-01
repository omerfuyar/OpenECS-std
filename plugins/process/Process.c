// The process standard plugin: runs programs with SDL's process functions, for terminals, build tools and linters (DESIGN 20).
// A started program is a handle; a plugin takes what its output and errors hold when it wants, such as from a timer, as net does, so nothing blocks the tool.
// A program launched on its own runs detached from the tool, which neither reads nor stops it.
// It also opens a file with the program that the user chose for its ending, or a file or a folder with the system's program for it, and shows one in the
// system's file manager.

#include "OpenECS.h"

#include "SDL3/SDL.h"

#if defined(SDL_PLATFORM_WINDOWS)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <errno.h>
#include <signal.h>
#include <unistd.h>
#endif

#define STB_DS_IMPLEMENTATION
#include "stbDS.h"

/// @brief How many numbers in a row that are no handle end ProcessKeepHandles's look for them.
#define PROCESS_HANDLE_GAP 4096

#pragma region Source Only

/// @brief A program that runs, or ran.
typedef struct ProcessHandle
{
    SDL_Process *process;
    u8 *output;   // stb_ds array: what the last read took, kept until the next read
    u8 *errors;   // stb_ds array: what the last readErrors took, kept until the next readErrors
    u8 *unsent;   // stb_ds array: what write took that the program's input pipe had no room for yet, sent at each later call
    bool closing; // closeInput was called while bytes were unsent, so the input closes once they are sent
    bool exited;
    i32 code; // the exit code, once it exited
} ProcessHandle;

static struct
{
    ECSPlugin plugin;
    void *ran;       // what the last run gave, kept until the next run
    ECSValue *words; // what the last words gave, kept until the next
    char why[256];   // why process.programs refused its last value
} PROCESS = {0};

/// @brief Fails a call, as ECS_Fail does, with SDL's error, and gives why. What ECSApp_OpenURL could not open is not in it: the core's log says why.
static const char *ProcessFail(const char *what)
{
    const char *error = nullptr;
    ECS_Fail(PROCESS.plugin, &error, "%s: %s", what, SDL_GetError());
    return error;
}

#pragma region Programs

/// @brief Adds a text to a line, a stb_ds array without a last 0.
static void ProcessAddText(char **line, const char *text)
{
    usz length = SDL_strlen(text);
    SDL_memcpy(arraddnptr(*line, length), text, length);
}

#if defined(SDL_PLATFORM_WINDOWS)
/// @brief What separates the folders of the PATH.
#define PROCESS_PATH_SEPARATOR ";"
/// @brief The endings of the files that Windows starts as programs, in the order in which cmd tries them for a name without one.
static const char *const PROCESS_ENDINGS[] = {".com", ".exe", ".bat", ".cmd"};
#else
#define PROCESS_PATH_SEPARATOR ":"
static const char *const PROCESS_ENDINGS[] = {""};
#endif

/// @brief Tells whether a path ends with an ending, in any case.
static bool ProcessEndsWith(const char *path, const char *ending)
{
    usz length = SDL_strlen(path);
    usz size = SDL_strlen(ending);
    return length >= size && SDL_strcasecmp(path + length - size, ending) == 0;
}

/// @brief Looks for a program in a folder, or by its path alone when the folder is empty. A name without an ending takes the first ending of a file there, as
/// npm is npm.cmd on Windows, where the file npm beside it is a script for other systems.
/// @return Its path, to free with SDL_free; nullptr if no such file is there.
static char *ProcessFindIn(const char *folder, const char *name)
{
    bool whole = false;

    for (usz i = 0; i < SDL_arraysize(PROCESS_ENDINGS); i++)
    {
        whole = whole || ProcessEndsWith(name, PROCESS_ENDINGS[i]);
    }

    for (usz i = 0; i < (whole ? 1 : SDL_arraysize(PROCESS_ENDINGS)); i++)
    {
        char *path = nullptr;
        SDL_PathInfo info = {0};

        if (SDL_asprintf(&path, "%s%s%s%s", folder, folder[0] != '\0' ? "/" : "", name, whole ? "" : PROCESS_ENDINGS[i]) < 0)
        {
            return nullptr;
        }

        if (SDL_GetPathInfo(path, &info) && info.type == SDL_PATHTYPE_FILE)
        {
            return path;
        }

        SDL_free(path);
    }

    return nullptr;
}

/// @brief Looks for the program that a command names, as a terminal does: a path, which starts at the folder that the program runs in, or a name in the
/// folders of the tool's PATH.
/// @return Its path, to free with SDL_free; nullptr if no such file is there.
static char *ProcessFind(const char *program, const char *folder)
{
    if (ECSPath_FindLastSeparator(program) != nullptr)
    {
        bool whole = ECSPath_IsAbsolute(program) || folder[0] == '\0';
        char *fullFolder = nullptr;
        char *file = whole || ECSPath_GetFull(&fullFolder, folder) == SHUResult_Ok ? ProcessFindIn(whole ? "" : fullFolder, program) : nullptr;
        ECSPath_Free(fullFolder);
        return file;
    }

    const char *path = SDL_getenv("PATH");
    char *folders = SDL_strdup(path != nullptr ? path : "");
    char *rest = nullptr;
    char *found = nullptr;

    for (char *next = folders == nullptr ? nullptr : SDL_strtok_r(folders, PROCESS_PATH_SEPARATOR, &rest); next != nullptr && found == nullptr;
         next = SDL_strtok_r(nullptr, PROCESS_PATH_SEPARATOR, &rest))
    {
        found = ProcessFindIn(next, program);
    }

    SDL_free(folders);
    return found;
}

/// @brief Fails the start of a program, and gives why: that no such program is there, which the system's words do not name, or else SDL's error.
static const char *ProcessFailStart(const ECSValue *command, const char *folder)
{
    const char *program = ECSValue_GetString(ECSValue_GetListItem(command, 0), "");
    const char *error = nullptr;

    // looking for the program replaces SDL's error
    char *why = SDL_strdup(SDL_GetError());
    char *found = ProcessFind(program, folder);

    if (found != nullptr)
    {
        ECS_Fail(PROCESS.plugin, &error, "the program cannot start: %s", why != nullptr ? why : "out of memory");
    }
    else
    {
        ECS_Fail(PROCESS.plugin, &error, ECSPath_FindLastSeparator(program) != nullptr ? "'%s' is not there" : "no program '%s' is on the PATH", program);
    }

    SDL_free(found);
    SDL_free(why);
    return error;
}

#if defined(SDL_PLATFORM_WINDOWS)
/// @brief Adds an argument to a line that cmd reads, so that a batch file, and a program that it hands the argument to, get it as it is. In quotes, no sign means
/// anything to cmd but a quote, which is written twice, with the backslashes before it, and %, which starts a variable's name: what follows it here is a
/// variable's part from nothing to nothing, so nothing is put in its place.
/// @param quoted Whether it is in quotes also when it holds only letters, digits and signs that mean nothing to cmd.
static void ProcessAddArgument(char **line, const char *argument, bool quoted)
{
    usz length = SDL_strlen(argument);
    quoted = quoted || length == 0 || argument[length - 1] == '\\';

    for (usz i = 0; i < length && !quoted; i++)
    {
        quoted = !SDL_isalnum((unsigned char)argument[i]) && SDL_strchr("#$*+-./:?@\\_", argument[i]) == nullptr;
    }

    if (quoted)
    {
        arrput(*line, '"');
    }

    usz backslashes = 0;

    for (usz i = 0; i < length; i++)
    {
        for (; argument[i] == '"' && backslashes > 0; backslashes--)
        {
            arrput(*line, '\\');
        }

        if (argument[i] == '"')
        {
            arrput(*line, '"');
        }
        else if (argument[i] == '%')
        {
            ProcessAddText(line, "%%cd:~,");
        }

        backslashes = argument[i] == '\\' ? backslashes + 1 : 0;
        arrput(*line, argument[i]);
    }

    for (; quoted && backslashes > 0; backslashes--)
    {
        arrput(*line, '\\');
    }

    if (quoted)
    {
        arrput(*line, '"');
    }
}

/// @brief Makes the line that runs a batch file through cmd: SDL's own does not start one whose path has a space, and puts a ^ before each space of its arguments.
/// @return The line, to free with arrfree; nullptr with SDL's error if an argument holds a line break, which ends a line of cmd.
static char *ProcessBatchLine(const char *file, const char *const *arguments)
{
    WCHAR system[MAX_PATH] = {0};

    for (usz i = 1; arguments[i] != nullptr; i++)
    {
        if (SDL_strpbrk(arguments[i], "\r\n") != nullptr)
        {
            SDL_SetError("a batch file takes no argument with a line break");
            return nullptr;
        }
    }

    // the system's own cmd, by its whole path, as Windows would take one of the tool's folder first
    char *folder = GetSystemDirectoryW(system, MAX_PATH) > 0 ? SDL_iconv_string("UTF-8", "UTF-16LE", (const char *)system, (SDL_wcslen(system) + 1) * sizeof(WCHAR)) : nullptr;

    if (folder == nullptr)
    {
        SDL_SetError("cmd is not found");
        return nullptr;
    }

    // /e:ON turns on the parts of variables, /v:OFF leaves ! alone, /d runs nothing of the user's first, and /c takes the quotes around the rest away
    char *line = nullptr;
    ProcessAddText(&line, "\"");
    ProcessAddText(&line, folder);
    ProcessAddText(&line, "\\cmd.exe\" /e:ON /v:OFF /d /c \"");
    SDL_free(folder);
    ProcessAddArgument(&line, file, true);

    for (usz i = 1; arguments[i] != nullptr; i++)
    {
        arrput(line, ' ');
        ProcessAddArgument(&line, arguments[i], false);
    }

    arrput(line, '"');
    arrput(line, '\0');
    return line;
}

/// @brief Puts the program of a command into the properties that start it: the file that a terminal starts for its name, or as it is when none is found, as
/// Windows looks in more places, such as the tool's own folder.
/// @return false with SDL's error if the program does not take the arguments.
static bool ProcessSetProgram(SDL_PropertiesID properties, const char **arguments, const char *folder)
{
    char *program = ProcessFind(arguments[0], folder);

    // cmd takes a / of its own path, or of a file's, for the start of an option
    for (char *letter = program; letter != nullptr && *letter != '\0'; letter++)
    {
        *letter = *letter == '/' ? '\\' : *letter;
    }

    bool batch = program != nullptr && (ProcessEndsWith(program, ".bat") || ProcessEndsWith(program, ".cmd"));
    char *line = batch ? ProcessBatchLine(program, arguments) : nullptr;
    bool set = !batch || line != nullptr;

    if (line != nullptr)
    {
        SDL_SetStringProperty(properties, SDL_PROP_PROCESS_CREATE_CMDLINE_STRING, line);
    }
    else if (program != nullptr)
    {
        // the properties keep the path as long as SDL reads the arguments
        SDL_SetStringProperty(properties, "openecs.process.program", program);
        arguments[0] = SDL_GetStringProperty(properties, "openecs.process.program", arguments[0]);
    }

    arrfree(line);
    SDL_free(program);
    return set;
}
#endif

#pragma endregion Programs

/// @brief Makes the list of arguments that SDL takes from a list of texts, ending with nullptr. A list that is empty or holds something else is a misuse.
/// @return The list, to free with SDL_free, whose texts are the value's; nullptr if it is not made, with why in retError when memory runs out.
static const char **ProcessArguments(const ECSValue *command, const char **retError)
{
    usz count = ECSValue_GetListCount(command);
    bool texts = count > 0;

    for (usz i = 0; texts && i < count; i++)
    {
        texts = ECSValue_GetType(ECSValue_GetListItem(command, i)) == ECSValueType_String;
    }

    if (!ECS_Check(PROCESS.plugin, texts, "The command is a list of texts: the program, then its arguments."))
    {
        return nullptr;
    }

    const char **arguments = SDL_calloc(count + 1, sizeof(char *));

    if (arguments == nullptr)
    {
        ECS_Fail(PROCESS.plugin, retError, "out of memory");
        return nullptr;
    }

    for (usz i = 0; i < count; i++)
    {
        arguments[i] = ECSValue_GetString(ECSValue_GetListItem(command, i), "");
    }

    return arguments;
}

/// @brief Makes the environment of a program: the tool's, with each NAME=VALUE text of a list set in it. A list that holds something else is a misuse.
/// @return The environment, to destroy with SDL_DestroyEnvironment; nullptr for an empty list, which keeps the tool's, and with retValid false when
/// it is not made, with why in retError when memory runs out.
static SDL_Environment *ProcessEnvironment(const ECSValue *environment, bool *retValid, const char **retError)
{
    usz count = ECSValue_GetListCount(environment);
    *retValid = true;

    for (usz i = 0; *retValid && i < count; i++)
    {
        const ECSValue *item = ECSValue_GetListItem(environment, i);
        const char *text = ECSValue_GetString(item, "");
        *retValid = ECSValue_GetType(item) == ECSValueType_String && text[0] != '=' && SDL_strchr(text, '=') != nullptr;
    }

    if (!ECS_Check(PROCESS.plugin, *retValid, "The environment is a list of texts, each NAME=VALUE."))
    {
        return nullptr;
    }

    if (count == 0)
    {
        return nullptr;
    }

    SDL_Environment *made = SDL_CreateEnvironment(true);

    for (usz i = 0; made != nullptr && i < count; i++)
    {
        const char *text = ECSValue_GetString(ECSValue_GetListItem(environment, i), "");
        const char *equals = SDL_strchr(text, '=');
        char *name = SDL_strndup(text, (size_t)(equals - text));

#if defined(SDL_PLATFORM_WINDOWS)
        // the case of a name means nothing on Windows, where SDL keeps the tool's in upper case, so Path replaces PATH
        name = name != nullptr ? SDL_strupr(name) : nullptr;
#endif

        if (name == nullptr || !SDL_SetEnvironmentVariable(made, name, equals + 1, true))
        {
            SDL_DestroyEnvironment(made);
            made = nullptr;
        }

        SDL_free(name);
    }

    if (made == nullptr)
    {
        *retValid = false;
        ECS_Fail(PROCESS.plugin, retError, "out of memory");
    }

    return made;
}

/// @brief The properties that create a program's process: its program and arguments, its folder unless it is empty, and its environment unless it is nullptr.
/// @return The properties, to destroy with SDL_DestroyProperties once the process is created; 0 with SDL's error if the program does not take the arguments.
static SDL_PropertiesID ProcessProperties(const char **arguments, const char *folder, SDL_Environment *environment)
{
    SDL_PropertiesID properties = SDL_CreateProperties();

#if defined(SDL_PLATFORM_WINDOWS)
    if (!ProcessSetProgram(properties, arguments, folder))
    {
        SDL_DestroyProperties(properties);
        return 0;
    }
#endif

    if (environment != nullptr)
    {
        SDL_SetPointerProperty(properties, SDL_PROP_PROCESS_CREATE_ENVIRONMENT_POINTER, environment);
    }

    SDL_SetPointerProperty(properties, SDL_PROP_PROCESS_CREATE_ARGS_POINTER, (void *)arguments);

    char *fullFolder = nullptr;

    if (folder[0] != '\0' && ECSPath_GetFull(&fullFolder, folder) == SHUResult_Ok)
    {
        SDL_SetStringProperty(properties, SDL_PROP_PROCESS_CREATE_WORKING_DIRECTORY_STRING, fullFolder);
        ECSPath_Free(fullFolder);
    }

    return properties;
}

#if defined(SDL_PLATFORM_WINDOWS)
/// @brief Keeps what the tool has open, such as files and connections, from the program that starts next (DESIGN 20). Windows gives a program every
/// handle that allows it, as those of C's fopen and of sockets do, and the program holds it until it ends; on Linux SDL closes them. The standard
/// plugins' files never allow it (CommonOpenFile), so this is for the handles that a library or a tool's plugin opened. The program's input and
/// output are opened after this. The standard handles stay as they are, for the programs that os.execute runs.
static void ProcessKeepHandles(void)
{
    const HANDLE standard[] = {GetStdHandle(STD_INPUT_HANDLE), GetStdHandle(STD_OUTPUT_HANDLE), GetStdHandle(STD_ERROR_HANDLE)};
    u32 missed = 0;

    // Windows does not list a program's handles, but each is a multiple of 4, and one that closed is given again, so the open ones lie close
    // together: past many numbers in a row that are no handle, there is none
    for (uintptr_t value = 4; missed < PROCESS_HANDLE_GAP; value += 4)
    {
        HANDLE handle = (HANDLE)value;
        DWORD flags = 0;
        missed = GetHandleInformation(handle, &flags) ? 0 : missed + 1;

        if ((flags & HANDLE_FLAG_INHERIT) != 0 && handle != standard[0] && handle != standard[1] && handle != standard[2])
        {
            (void)SetHandleInformation(handle, HANDLE_FLAG_INHERIT, 0);
        }
    }
}
#endif

/// @brief Starts a program by its properties, which it destroys.
static SDL_Process *ProcessSpawn(SDL_PropertiesID properties)
{
#if defined(SDL_PLATFORM_WINDOWS)
    ProcessKeepHandles();
#endif

    SDL_Process *process = SDL_CreateProcessWithProperties(properties);
    SDL_DestroyProperties(properties);
    return process;
}

/// @brief Creates a program's process: its arguments, its folder unless it is empty, its environment unless it is nullptr, and how its input and
/// output go.
static SDL_Process *ProcessCreate(const char **arguments, const char *folder, SDL_Environment *environment, bool input, bool errorsToOutput)
{
    SDL_PropertiesID properties = ProcessProperties(arguments, folder, environment);

    if (properties == 0)
    {
        return nullptr;
    }

    SDL_SetNumberProperty(properties, SDL_PROP_PROCESS_CREATE_STDIN_NUMBER, input ? SDL_PROCESS_STDIO_APP : SDL_PROCESS_STDIO_NULL);
    SDL_SetNumberProperty(properties, SDL_PROP_PROCESS_CREATE_STDOUT_NUMBER, SDL_PROCESS_STDIO_APP);

    // SDL sends the errors into the output only when their own option is not set
    if (errorsToOutput)
    {
        SDL_SetBooleanProperty(properties, SDL_PROP_PROCESS_CREATE_STDERR_TO_STDOUT_BOOLEAN, true);
    }
    else
    {
        SDL_SetNumberProperty(properties, SDL_PROP_PROCESS_CREATE_STDERR_NUMBER, SDL_PROCESS_STDIO_APP);
    }

#if defined(SDL_PLATFORM_WINDOWS)
    // a program of the console, such as git or a .cmd file's cmd.exe, would get a console window of its own, which flashes; SDL's background
    // starts it without one, and its exit code then comes from Windows (ProcessExitCode). Elsewhere background means a detached program.
    SDL_SetBooleanProperty(properties, SDL_PROP_PROCESS_CREATE_BACKGROUND_BOOLEAN, true);
#endif

    return ProcessSpawn(properties);
}

/// @brief The exit code of a program that exited, from the code that SDL gave: SDL gives 0 for a program in the background, which every program
/// is on Windows (ProcessCreate), so there Windows gives it, by the program's id, which stays its own until SDL_DestroyProcess.
static int ProcessExitCode(SDL_Process *process, int code)
{
#if defined(SDL_PLATFORM_WINDOWS)
    // without an id, 0 would name the system's idle process; STILL_ACTIVE is what Windows gives of a program that runs, so it is not taken as a code
    DWORD id = (DWORD)SDL_GetNumberProperty(SDL_GetProcessProperties(process), SDL_PROP_PROCESS_PID_NUMBER, 0);
    HANDLE program = id != 0 ? OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, id) : nullptr;
    DWORD exitCode = 0;

    if (program != nullptr)
    {
        code = GetExitCodeProcess(program, &exitCode) && exitCode != STILL_ACTIVE ? (int)exitCode : code;
        CloseHandle(program);
    }
#else
    (void)process;
#endif
    return code;
}

/// @brief Takes everything a stream of a program holds now, without waiting, into a buffer that it replaces.
static SHUSlice ProcessTake(SDL_IOStream *stream, u8 **buffer)
{
    arrsetlen(*buffer, 0);
    u8 chunk[4096];

    for (usz read = 1; stream != nullptr && read > 0;)
    {
        read = SDL_ReadIO(stream, chunk, sizeof(chunk));

        if (read > 0)
        {
            SDL_memcpy(arraddnptr(*buffer, read), chunk, read);
        }
    }

    return cs(*buffer, arrlenu(*buffer));
}

/// @brief Closes a program's input, which tells a program that reads it to the end that it ended.
static void ProcessCloseStream(SDL_Process *process)
{
    SDL_IOStream *input = SDL_GetProcessInput(process);

    if (input != nullptr)
    {
        SDL_CloseIO(input);
        SDL_SetPointerProperty(SDL_GetProcessProperties(process), SDL_PROP_PROCESS_STDIN_POINTER, nullptr);
    }
}

#if defined(SDL_PLATFORM_WINDOWS)
/// @brief How much one write gives a Windows pipe: a pipe that does not wait takes nothing of a write larger than its free room.
#define PROCESS_PIPE_CHUNK 512
#endif

/// @brief Writes into a program's input what its pipe takes now, without waiting, as SDL's stream writes only that.
/// @return The bytes written; fewer than given when the pipe is full, or when it broke, which retBroken tells.
static usz ProcessSend(SDL_IOStream *input, const u8 *data, usz size, bool *retBroken)
{
#if defined(SDL_PLATFORM_WINDOWS)
    // the pipe's handle takes small writes itself: SDL's stream keeps a small write in its buffer, which it drops when a full pipe takes none of it
    HANDLE pipe = SDL_GetPointerProperty(SDL_GetIOProperties(input), SDL_PROP_IOSTREAM_WINDOWS_HANDLE_POINTER, nullptr);
    usz sent = 0;
    *retBroken = pipe == nullptr;

    while (!*retBroken && sent < size)
    {
        DWORD written = 0;

        if (!WriteFile(pipe, data + sent, (DWORD)SDL_min(size - sent, PROCESS_PIPE_CHUNK), &written, nullptr))
        {
            *retBroken = true;
        }
        else if (written == 0)
        {
            break;
        }

        sent += written;
    }

    return sent;
#else
    usz written = SDL_WriteIO(input, data, size);
    *retBroken = written < size && SDL_GetIOStatus(input) == SDL_IO_STATUS_ERROR;
    return written;
#endif
}

/// @brief Sends the bytes that write kept, as far as the pipe takes them, and closes the input once they are sent if closeInput asked for it.
/// @return false if the input broke, as when the program ended; the bytes that were not sent are dropped then.
static bool ProcessSendUnsent(ProcessHandle *handle)
{
    SDL_IOStream *input = SDL_GetProcessInput(handle->process);
    bool broken = false;

    if (input != nullptr && arrlenu(handle->unsent) > 0)
    {
        usz written = ProcessSend(input, handle->unsent, arrlenu(handle->unsent), &broken);
        arrdeln(handle->unsent, 0, written);
    }

    if (broken)
    {
        arrsetlen(handle->unsent, 0);
    }

    if (handle->closing && arrlenu(handle->unsent) == 0)
    {
        ProcessCloseStream(handle->process);
        handle->closing = false;
    }

    return !broken;
}

/// @brief Frees a program's handle; a program that still runs is killed first, so none is left behind.
static void ProcessDestroy(void *object)
{
    ProcessHandle *handle = object;

    if (!handle->exited && SDL_KillProcess(handle->process, true))
    {
        SDL_WaitProcess(handle->process, true, nullptr);
    }

    SDL_DestroyProcess(handle->process);
    arrfree(handle->output);
    arrfree(handle->errors);
    arrfree(handle->unsent);
    SDL_free(handle);
}

static ProcessHandle *ProcessStart(const ECSValue *command, const char *folder, const ECSValue *environment, const char **retError)
{
    *retError = nullptr;
    bool valid = false;
    SDL_Environment *variables = ProcessEnvironment(environment, &valid, retError);
    const char **arguments = valid ? ProcessArguments(command, retError) : nullptr;

    if (arguments == nullptr)
    {
        SDL_DestroyEnvironment(variables);
        return nullptr;
    }

    ProcessHandle *handle = SDL_calloc(1, sizeof(ProcessHandle));

    if (handle != nullptr)
    {
        handle->process = ProcessCreate(arguments, folder, variables, true, false);
    }

    SDL_free((void *)arguments);
    SDL_DestroyEnvironment(variables);

    if (handle == nullptr || handle->process == nullptr)
    {
        *retError = handle == nullptr ? ProcessFail("out of memory") : ProcessFailStart(command, folder);
        SDL_free(handle);
        return nullptr;
    }

    return handle;
}

// the program is detached from the tool, as SDL's background does, with no input or output, and its process is let go at once: no handle
// is left whose loss would kill it, so it suits a program that the user works in, such as a code editor
static bool ProcessLaunch(const ECSValue *command, const char *folder, const ECSValue *environment, const char **retError)
{
    *retError = nullptr;
    bool valid = false;
    SDL_Environment *variables = ProcessEnvironment(environment, &valid, retError);
    const char **arguments = valid ? ProcessArguments(command, retError) : nullptr;

    if (arguments == nullptr)
    {
        SDL_DestroyEnvironment(variables);
        return false;
    }

    SDL_PropertiesID properties = ProcessProperties(arguments, folder, variables);
    SDL_Process *process = nullptr;

    if (properties != 0)
    {
        SDL_SetBooleanProperty(properties, SDL_PROP_PROCESS_CREATE_BACKGROUND_BOOLEAN, true);
        process = ProcessSpawn(properties);
    }

    SDL_free((void *)arguments);
    SDL_DestroyEnvironment(variables);

    if (process == nullptr)
    {
        *retError = ProcessFailStart(command, folder);
        return false;
    }

    SDL_DestroyProcess(process);
    return true;
}

static SHUSlice ProcessRead(ProcessHandle *handle)
{
    (void)ProcessSendUnsent(handle);
    return ProcessTake(SDL_GetProcessOutput(handle->process), &handle->output);
}

static SHUSlice ProcessReadErrors(ProcessHandle *handle)
{
    (void)ProcessSendUnsent(handle);
    return ProcessTake(SDL_GetPointerProperty(SDL_GetProcessProperties(handle->process), SDL_PROP_PROCESS_STDERR_POINTER, nullptr), &handle->errors);
}

static bool ProcessWrite(ProcessHandle *handle, SHUSlice data, const char **retError)
{
    *retError = nullptr;
    SDL_IOStream *input = SDL_GetProcessInput(handle->process);

    if (!ECS_Check(PROCESS.plugin, input != nullptr && !handle->closing, "The program's input is closed."))
    {
        return false;
    }

    // what the pipe has no room for waits in the handle, after what waits already, and goes at the next calls
    if (data.size > 0)
    {
        SDL_memcpy(arraddnptr(handle->unsent, data.size), data.data, data.size);
    }

    if (!ProcessSendUnsent(handle))
    {
        *retError = ProcessFail("the input cannot be written");
        return false;
    }

    return true;
}

// a program that reads its input to the end, such as sort, needs it closed; bytes that wait are sent first
static void ProcessCloseInput(ProcessHandle *handle)
{
    handle->closing = true;
    (void)ProcessSendUnsent(handle);
}

static bool ProcessExited(ProcessHandle *handle, i32 *retCode)
{
    (void)ProcessSendUnsent(handle);

    if (!handle->exited)
    {
        int code = 0;
        handle->exited = SDL_WaitProcess(handle->process, false, &code);
        handle->code = handle->exited ? ProcessExitCode(handle->process, code) : 0;
    }

    *retCode = handle->exited ? handle->code : 0;
    return handle->exited;
}

static void ProcessKill(ProcessHandle *handle, bool force)
{
    if (!handle->exited)
    {
        SDL_KillProcess(handle->process, force);
    }
}

static SHUSlice ProcessRun(const ECSValue *command, const char *folder, const ECSValue *environment, SHUSlice input, i32 *retCode, const char **retError)
{
    *retCode = -1;
    *retError = nullptr;
    SDL_free(PROCESS.ran);
    PROCESS.ran = nullptr;
    bool valid = false;
    SDL_Environment *variables = ProcessEnvironment(environment, &valid, retError);
    const char **arguments = valid ? ProcessArguments(command, retError) : nullptr;

    if (arguments == nullptr)
    {
        SDL_DestroyEnvironment(variables);
        return cs(nullptr, 0);
    }

    SDL_Process *process = ProcessCreate(arguments, folder, variables, input.size > 0, true);
    SDL_free((void *)arguments);
    SDL_DestroyEnvironment(variables);

    if (process == nullptr)
    {
        *retError = ProcessFailStart(command, folder);
        return cs(nullptr, 0);
    }

    // the pipe takes only part of a large input, and the program may wait for its output to be read before it reads more,
    // so the input goes while the output is read; then the rest of the output is read until the program exits
    u8 *output = nullptr;
    SDL_IOStream *stream = SDL_GetProcessInput(process);
    u8 *taken = nullptr;
    bool broken = false;

    for (usz sent = 0; stream != nullptr && sent < input.size && !broken;)
    {
        usz written = ProcessSend(stream, (const u8 *)input.data + sent, input.size - sent, &broken);
        sent += written;
        usz took = ProcessTake(SDL_GetProcessOutput(process), &taken).size;

        if (took > 0)
        {
            SDL_memcpy(arraddnptr(output, took), taken, took);
        }

        if (written == 0 && took == 0)
        {
            SDL_Delay(1);
        }
    }

    arrfree(taken);
    ProcessCloseStream(process);
    usz size = 0;
    int code = -1;
    void *rest = SDL_ReadProcess(process, &size, &code);
    *retCode = ProcessExitCode(process, code);
    SDL_DestroyProcess(process);

    if (rest == nullptr)
    {
        arrfree(output);
        *retError = ProcessFail("the program's output cannot be read");
        return cs(nullptr, 0);
    }

    PROCESS.ran = SDL_malloc(arrlenu(output) + size + 1);

    if (PROCESS.ran == nullptr)
    {
        arrfree(output);
        SDL_free(rest);
        *retError = ProcessFail("out of memory");
        return cs(nullptr, 0);
    }

    if (output != nullptr)
    {
        SDL_memcpy(PROCESS.ran, output, arrlenu(output));
    }

    SDL_memcpy((u8 *)PROCESS.ran + arrlenu(output), rest, size);
    usz length = arrlenu(output) + size;
    ((u8 *)PROCESS.ran)[length] = 0;
    arrfree(output);
    SDL_free(rest);
    return cs(PROCESS.ran, length);
}

#pragma region Commands

/// @brief The rest of a text after the letters of a set at its start.
static const char *ProcessSkip(const char *text, const char *letters)
{
    while (*text != '\0' && SDL_strchr(letters, *text) != nullptr)
    {
        text++;
    }

    return text;
}

/// @brief Adds a word to a list. With a path, each {file} in the word is the path.
/// @param retNamed Set to true when a path took the place of one, and else left as it is.
static SHUResult ProcessAddWord(ECSValue *list, const char *text, usz length, const char *path, bool *retNamed)
{
    static const char FILE_WORD[] = "{file}";
    char *word = nullptr; // stb_ds array

    for (usz i = 0; i < length; i++)
    {
        if (path != nullptr && SDL_strncmp(text + i, FILE_WORD, sizeof(FILE_WORD) - 1) == 0)
        {
            ProcessAddText(&word, path);
            i += sizeof(FILE_WORD) - 2;
            *retNamed = true;
        }
        else
        {
            arrput(word, text[i]);
        }
    }

    arrput(word, '\0');
    ECSValue *item = nullptr;
    SHUResult result = ECSValue_AddListItem(list, &item);
    result = result ? result : ECSValue_SetString(item, word);
    arrfree(word);
    return result;
}

/// @brief Reads a command as text into its words, a list. With a path, it takes the place of each {file}, or is the last word without one.
static SHUResult ProcessReadWords(ECSValue *list, const char *command, const char *path)
{
    bool named = false;
    ECSValue_SetTable(list);

    for (const char *start = ProcessSkip(command, " \t"); *start != '\0';)
    {
        bool quoted = *start == '"';
        start += quoted;
        const char *end = SDL_strpbrk(start, quoted ? "\"" : " \t");
        end = end != nullptr ? end : start + SDL_strlen(start);
        SHU_ReturnResult(ProcessAddWord(list, start, (usz)(end - start), path, &named));
        start = ProcessSkip(end + (*end == '"'), " \t");
    }

    return path == nullptr || named ? SHUResult_Ok : ProcessAddWord(list, path, SDL_strlen(path), nullptr, &named);
}

static const ECSValue *ProcessWords(const char *command)
{
    if (ProcessReadWords(PROCESS.words, command, nullptr))
    {
        ECSValue_SetTable(PROCESS.words);
    }

    return PROCESS.words;
}

/// @brief Starts the program of a command as text on a file, on its own.
static bool ProcessStartWith(const char *command, const char *path, const char **retError)
{
    ECSValue *words = nullptr;
    SHUResult result = ECSValue_Create(&words);
    result = result ? result : ProcessReadWords(words, command, path);

    if (result)
    {
        ECS_Fail(PROCESS.plugin, retError, "out of memory");
    }

    bool started = !result && ProcessLaunch(words, "", nullptr, retError);
    ECSValue_Destroy(&words);
    return started;
}

/// @brief The setting process.programs takes a command for each ending: whoever chooses one hears at once what is wrong with it.
static bool ProcessCheckPrograms(const ECSValue *value, void *data, const char **retWhy)
{
    (void)data;

    if (ECSValue_GetListCount(value) > 0)
    {
        *retWhy = "each program needs the ending of its files, as in { png = \"gimp\" }";
        return false;
    }

    for (usz i = 0; i < ECSValue_GetTableFieldCount(value); i++)
    {
        const char *ending = "";
        const char *command = ECSValue_GetString(ECSValue_GetTableFieldAt(value, i, &ending), "");
        bool named = *ProcessSkip(ending, ".") != '\0' && SDL_strpbrk(ending, "*/\\ ") == nullptr;

        if (!named || *ProcessSkip(command, " \t\"") == '\0')
        {
            SDL_snprintf(PROCESS.why, sizeof(PROCESS.why), named ? "'%s' has no program, such as gimp" : "'%s' is not the ending of a file, such as png", ending);
            *retWhy = PROCESS.why;
            return false;
        }
    }

    return true;
}

static const char *ProcessProgramOf(const char *path)
{
    const ECSValue *programs = ECSSetting_Get("process.programs");
    const char *separator = ECSPath_FindLastSeparator(path);
    const char *name = separator != nullptr ? separator + 1 : path;
    const char *program = "";
    usz longest = 0;

    // the longest ending wins, so tar.gz goes before gz; a name such as .gitignore is an ending whole
    for (usz i = 0; i < ECSValue_GetTableFieldCount(programs); i++)
    {
        const char *ending = "";
        const ECSValue *command = ECSValue_GetTableFieldAt(programs, i, &ending);
        ending = ProcessSkip(ending, ".");
        usz size = SDL_strlen(ending);

        if (size > longest && SDL_strlen(name) > size && name[SDL_strlen(name) - size - 1] == '.' && ProcessEndsWith(name, ending))
        {
            program = ECSValue_GetString(command, "");
            longest = size;
        }
    }

    return program;
}

#pragma endregion Commands

#pragma region System

#if defined(SDL_PLATFORM_WINDOWS)
/// @brief Writes a path with Windows' own separators, which not every program there takes a slash for.
static void ProcessUseBackslashes(char *path)
{
    for (char *letter = path; *letter != '\0'; letter++)
    {
        *letter = *letter == '/' ? '\\' : *letter;
    }
}
#endif

/// @brief The full path of a file or a folder that is there, to free with ECSPath_Free; nullptr after a failure, with why.
static char *ProcessFullPath(const char *path, SDL_PathInfo *retInfo, const char **retError)
{
    char *fullPath = nullptr;

    if (ECSPath_GetFull(&fullPath, path) != SHUResult_Ok || !SDL_GetPathInfo(fullPath, retInfo))
    {
        ECS_Fail(PROCESS.plugin, retError, "'%s' is not there", path);
        ECSPath_Free(fullPath);
        return nullptr;
    }

    return fullPath;
}

/// @brief The file URL of a full path, such as file:///home/a%20b.txt, with each byte that a URL's path does not hold as %XX. Free it with SDL_free.
static char *ProcessFileUrl(const char *fullPath)
{
    usz length = SDL_strlen(fullPath);
    char *url = SDL_malloc(8 + (length * 3) + 1);

    if (url == nullptr)
    {
        return nullptr;
    }

    // a Windows path starts with its drive, C:/, after the third slash
    usz written = (usz)SDL_snprintf(url, 9, "%s", fullPath[0] == '/' ? "file://" : "file:///");

    for (const unsigned char *byte = (const unsigned char *)fullPath; *byte != '\0'; byte++)
    {
        bool plain = SDL_isalnum(*byte) || SDL_strchr("-._~/:", *byte) != nullptr;
        written += (usz)SDL_snprintf(url + written, 4, plain ? "%c" : "%%%02X", *byte);
    }

    return url;
}

static bool ProcessOpenPath(const char *path, const char **retError)
{
    *retError = nullptr;
    SDL_PathInfo info = {0};
    char *fullPath = ProcessFullPath(path, &info, retError);

    if (fullPath == nullptr)
    {
        return false;
    }

    const char *program = info.type == SDL_PATHTYPE_FILE ? ProcessProgramOf(fullPath) : "";

    if (program[0] != '\0')
    {
#if defined(SDL_PLATFORM_WINDOWS)
        ProcessUseBackslashes(fullPath);
#endif
        bool started = ProcessStartWith(program, fullPath, retError);
        ECSPath_Free(fullPath);
        return started;
    }

    char *url = ProcessFileUrl(fullPath);
    bool opened = url != nullptr && ECSApp_OpenURL(url) == SHUResult_Ok;
    SDL_free(url);
    ECSPath_Free(fullPath);

    if (!opened)
    {
        ECS_Fail(PROCESS.plugin, retError, "the system did not open it");
    }

    return opened;
}

#if defined(SDL_PLATFORM_WINDOWS)
/// @brief Starts Explorer with an argument. Its exit code says nothing of what it showed, so it is not waited for.
static bool ProcessExplore(const char *argument)
{
    const char *arguments[] = {"explorer", argument, nullptr};
    ProcessKeepHandles();
    SDL_Process *process = SDL_CreateProcess(arguments, false);
    SDL_DestroyProcess(process);
    return process != nullptr;
}
#else
/// @brief Runs a program to its end without a shell, and tells whether it exited with 0.
static bool ProcessRunQuietly(const char *const *arguments)
{
    SDL_Process *process = SDL_CreateProcess(arguments, false);
    int code = -1;

    if (process != nullptr)
    {
        (void)SDL_WaitProcess(process, true, &code);
        SDL_DestroyProcess(process);
    }

    return code == 0;
}
#endif

/// @brief Shows a full path chosen in the system's file manager.
static bool ProcessShowChosen(char *fullPath)
{
#if defined(SDL_PLATFORM_WINDOWS)
    // Explorer's /select chooses the path
    ProcessUseBackslashes(fullPath);
    char *select = nullptr;

    if (SDL_asprintf(&select, "/select,%s", fullPath) < 0)
    {
        return false;
    }

    bool shown = ProcessExplore(select);
    SDL_free(select);
    return shown;
#elif defined(SDL_PLATFORM_APPLE)
    const char *arguments[] = {"open", "-R", fullPath, nullptr};
    return ProcessRunQuietly(arguments);
#else
    // the file manager's own interface, org.freedesktop.FileManager1, over D-Bus; without one, the system opens the folder that holds the path
    char *url = ProcessFileUrl(fullPath);
    char *items = nullptr;
    bool shown = url != nullptr && SDL_asprintf(&items, "array:string:%s", url) >= 0;
    const char *arguments[] = {"dbus-send", "--session", "--print-reply", "--dest=org.freedesktop.FileManager1", "--type=method_call", "/org/freedesktop/FileManager1",
                               "org.freedesktop.FileManager1.ShowItems", items, "string:", nullptr};
    shown = shown && ProcessRunQuietly(arguments);
    SDL_free(items);
    SDL_free(url);

    if (shown)
    {
        return true;
    }

    char *slash = SDL_strrchr(fullPath, '/');

    if (slash != nullptr)
    {
        slash[1] = '\0';
    }

    char *folder = ProcessFileUrl(fullPath);
    bool opened = folder != nullptr && ECSApp_OpenURL(folder) == SHUResult_Ok;
    SDL_free(folder);
    return opened;
#endif
}

static bool ProcessReveal(const char *path, const char **retError)
{
    *retError = nullptr;
    SDL_PathInfo info = {0};
    char *fullPath = ProcessFullPath(path, &info, retError);

    if (fullPath == nullptr)
    {
        return false;
    }

    bool shown = ProcessShowChosen(fullPath);
    ECSPath_Free(fullPath);

    if (!shown)
    {
        ECS_Fail(PROCESS.plugin, retError, "the file manager did not show it");
    }

    return shown;
}

#if !defined(SDL_PLATFORM_WINDOWS) && !defined(SDL_PLATFORM_APPLE)
/// @brief The files of the home trash of the freedesktop.org Trash specification, $XDG_DATA_HOME/Trash/files or ~/.local/share/Trash/files, as
/// fs's trash keeps them; nullptr if neither is set. Free it with SDL_free.
static char *ProcessHomeTrash(void)
{
    const char *data = SDL_getenv("XDG_DATA_HOME");
    const char *home = SDL_getenv("HOME");
    char *trash = nullptr;

    if (data != nullptr && data[0] == '/')
    {
        return SDL_asprintf(&trash, "%s/Trash/files/", data) < 0 ? nullptr : trash;
    }

    return home == nullptr || SDL_asprintf(&trash, "%s/.local/share/Trash/files/", home) < 0 ? nullptr : trash;
}
#endif

/// @brief Opens the system's trash in its file manager.
static bool ProcessShowTrash(void)
{
#if defined(SDL_PLATFORM_WINDOWS)
    return ProcessExplore("shell:RecycleBinFolder"); // the Recycle Bin's shell folder
#elif defined(SDL_PLATFORM_APPLE)
    const char *home = SDL_getenv("HOME");
    char *trash = nullptr;

    if (home == nullptr || SDL_asprintf(&trash, "%s/.Trash", home) < 0)
    {
        return false;
    }

    const char *arguments[] = {"open", trash, nullptr};
    bool opened = ProcessRunQuietly(arguments);
    SDL_free(trash);
    return opened;
#else
    // GIO's trash, trash:///, which the desktop's file manager shows with where each file came from; without GIO, the home trash's folder of files,
    // made when it is not there yet, opened with the system's opener
    const char *arguments[] = {"gio", "open", "trash:///", nullptr};

    if (ProcessRunQuietly(arguments))
    {
        return true;
    }

    char *trash = ProcessHomeTrash();
    char *url = trash != nullptr && SDL_CreateDirectory(trash) ? ProcessFileUrl(trash) : nullptr;
    bool opened = url != nullptr && ECSApp_OpenURL(url) == SHUResult_Ok;
    SDL_free(url);
    SDL_free(trash);
    return opened;
#endif
}

static bool ProcessOpenTrash(const char **retError)
{
    *retError = nullptr;
    bool opened = ProcessShowTrash();

    if (!opened)
    {
        ECS_Fail(PROCESS.plugin, retError, "the file manager did not show the trash");
    }

    return opened;
}

/// @brief Gives the process id that the system has for this program while it runs.
static i32 ProcessId(void)
{
#if defined(SDL_PLATFORM_WINDOWS)
    return (i32)GetCurrentProcessId();
#else
    return (i32)getpid();
#endif
}

/// @brief Tells whether a program with a process id runs, also one of another user.
static bool ProcessRuns(i32 id)
{
    if (id <= 0)
    {
        return false;
    }

#if defined(SDL_PLATFORM_WINDOWS)
    HANDLE process = OpenProcess(SYNCHRONIZE, FALSE, (DWORD)id);

    if (process == nullptr)
    {
        return GetLastError() == ERROR_ACCESS_DENIED;
    }

    // a program that ended is still there while another one holds it open
    bool runs = WaitForSingleObject(process, 0) == WAIT_TIMEOUT;
    CloseHandle(process);
    return runs;
#else
    // signal 0 only asks, and sends nothing
    return kill((pid_t)id, 0) == 0 || errno == EPERM;
#endif
}

#pragma endregion System

static void ProcessFree(void *data)
{
    (void)data;
    SDL_free(PROCESS.ran);
    ECSValue_Destroy(&PROCESS.words);
    SDL_Quit();
    SDL_zero(PROCESS);
}

#pragma endregion Source Only

SHUResult ECSPlugin_Init(ECSPlugin plugin)
{
    PROCESS.plugin = plugin;
    const ECSPluginDesc desc = {.Destroy = ProcessFree};
    SHU_ReturnResult(ECSPlugin_Register(plugin, &desc));
    SHU_ReturnResult(ECSHandle_RegisterType(plugin, "process", ProcessDestroy));

    const ECSSettingDesc programs = {
        .name = "programs",
        .type = ECSSettingType_Table,
        .description = "The program that opens the files of an ending, such as gimp for png; a file that a panel of the tool edits still opens there",
        .Check = ProcessCheckPrograms,
    };
    SHU_ReturnResult(ECSSetting_Declare(plugin, &programs));

    // a plugin whose Init fails is not destroyed, so what comes after this cleans up here
    SHU_ReturnResult(ECSValue_Create(&PROCESS.words));

    const struct
    {
        const char *name;
        ECSFunction function;
        const char *signature;
        const char *description;
    } functions[] = {
        {"start", (ECSFunction)ProcessStart, "handle<process.process>(value<string[]> command, string folder, value<string[]> environment, out string error)",
         "Start a program; it runs beside the tool, and its output and errors wait until they are read\n"
         "@param command The program, found on PATH unless it is a path, then its arguments, such as { \"git\", \"status\" }\n"
         "@param folder The folder it runs in, where a relative path starts at the executable's folder; empty for the tool's\n"
         "@param environment Variables set for it, each NAME=VALUE, beside the tool's own; empty for the tool's alone\n"
         "@param error Why it cannot start; nothing if it starts\n"
         "@return The program; nothing if it cannot start. A program whose handle is gone is killed"},
        {"launch", (ECSFunction)ProcessLaunch, "bool(value<string[]> command, string folder, value<string[]> environment, out string error)",
         "Start a program that runs on its own, such as a code editor; the tool does not read it, wait for it or stop it\n"
         "@param command The program, found on PATH unless it is a path, then its arguments\n"
         "@param folder The folder it runs in, where a relative path starts at the executable's folder; empty for the tool's\n"
         "@param environment Variables set for it, each NAME=VALUE, beside the tool's own; empty for the tool's alone\n"
         "@param error Why it cannot start; nothing if it starts\n"
         "@return True if it started"},
        {"read", (ECSFunction)ProcessRead, "buffer(handle<process.process> process)",
         "Take what the program wrote to its output since the last read, without waiting\n"
         "@param process The program\n"
         "@return The output, kept until the next read; empty if nothing came"},
        {"readErrors", (ECSFunction)ProcessReadErrors, "buffer(handle<process.process> process)",
         "Take what the program wrote to its errors since the last readErrors, without waiting\n"
         "@param process The program\n"
         "@return The errors, kept until the next readErrors; empty if nothing came"},
        {"write", (ECSFunction)ProcessWrite, "bool(handle<process.process> process, buffer data, out string error)",
         "Write to the program's input, which must not be closed\n"
         "@param process The program\n"
         "@param data What to write\n"
         "@param error Why it cannot be written, as when the program ended; nothing if it is\n"
         "@return True if it is written"},
        {"closeInput", (ECSFunction)ProcessCloseInput, "void(handle<process.process> process)",
         "Close the program's input, for a program that reads its input to the end\n"
         "@param process The program"},
        {"exited", (ECSFunction)ProcessExited, "bool(handle<process.process> process, out int code)",
         "Tell whether the program exited, without waiting\n"
         "@param process The program\n"
         "@param code Its exit code once it exited, negative for a signal on Linux; 0 while it runs\n"
         "@return true once it exited"},
        {"kill", (ECSFunction)ProcessKill, "void(handle<process.process> process, bool force)",
         "Ask the program to stop, or stop it at once\n"
         "@param process The program\n"
         "@param force true to stop it at once, false to ask it"},
        {"run", (ECSFunction)ProcessRun, "buffer(value<string[]> command, string folder, value<string[]> environment, buffer input, out int code, out string error)",
         "Run a program to its end and give its output and errors together; the tool waits for it, so it suits short programs\n"
         "@param command The program, found on PATH unless it is a path, then its arguments\n"
         "@param folder The folder it runs in, where a relative path starts at the executable's folder; empty for the tool's\n"
         "@param environment Variables set for it, each NAME=VALUE, beside the tool's own; empty for the tool's alone\n"
         "@param input What the program reads as its input, which is closed after it; empty for none\n"
         "@param code Its exit code; -1 if it cannot start\n"
         "@param error Why it cannot run; nothing if it ran\n"
         "@return Its output and errors, kept until the next run; nothing if it cannot run"},
        {"openPath", (ECSFunction)ProcessOpenPath, "bool(string path, out string error)",
         "Open a file with the program that the user chose for its ending, in the setting process.programs, or else a file or a folder with the system's program for it, as a "
         "double click in the file manager does, without waiting for it\n"
         "@param path The path; a relative path starts at the executable's folder\n"
         "@param error Why it did not open, as when the path is not there; nothing if it did\n"
         "@return True if the program started, or the system was asked to open it"},
        {"programOf", (ECSFunction)ProcessProgramOf, "string(string path)",
         "Give the program that the user chose for a file by its ending, in the setting process.programs, so a tool asks before it opens such a file itself\n"
         "@param path The file's path, or its name\n"
         "@return The program's command; empty if the user chose none"},
        {"words", (ECSFunction)ProcessWords, "value<string[]>(string command)",
         "Split a command that the user typed into the words that start and launch take: at its spaces, and a word in double quotes keeps its own\n"
         "@param command The command, such as \"C:/Program Files/Editor/editor.exe\" --new\n"
         "@return The words, kept until the next call"},
        {"reveal", (ECSFunction)ProcessReveal, "bool(string path, out string error)",
         "Show a file or a folder chosen in the system's file manager\n"
         "@param path The path; a relative path starts at the executable's folder\n"
         "@param error Why it was not shown, as when the path is not there; nothing if it was\n"
         "@return True if the file manager was asked to show it"},
        {"openTrash", (ECSFunction)ProcessOpenTrash, "bool(out string error)",
         "Show the system's trash in its file manager, where its user puts files back\n"
         "@param error Why it was not shown, as when no file manager answers; nothing if it was\n"
         "@return True if the file manager was asked to show it"},
        {"id", (ECSFunction)ProcessId, "int()",
         "Give the process id that the system has for this program, which no other program has while it runs\n"
         "@return The process id"},
        {"runs", (ECSFunction)ProcessRuns, "bool(int id)",
         "Tell whether a program with a process id runs, such as another run of the tool\n"
         "@param id The process id, as process.id gave it in that program\n"
         "@return True while it runs"},
    };

    for (usz i = 0; i < SDL_arraysize(functions); i++)
    {
        SHU_ReturnResult(ECSService_RegisterFunction(plugin, functions[i].name, functions[i].function, functions[i].signature, functions[i].description), ProcessFree(nullptr););
    }

    // Lua calls these on a handle, such as program:read(); C calls the functions themselves (OpenECS DESIGN 10.6)
    const char *methods[] = {"read", "readErrors", "write", "closeInput", "exited", "kill"};

    for (usz i = 0; i < SDL_arraysize(methods); i++)
    {
        SHU_ReturnResult(ECSHandle_AddMethod(plugin, "process", methods[i], methods[i]), ProcessFree(nullptr););
    }

    return SHUResult_Ok;
}
