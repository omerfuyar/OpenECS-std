// The build of OpenECS's standard plugins. It runs inside a checkout of OpenECS, in its std/ folder: OpenECS's shuild.c compiles this file with shu and shuild
// from OpenECS's dependencies/ into shuild.ignore here, and runs it with the build type and OpenECS's build folder (DESIGN 1).
// It builds each plugin into bin/plugins/ and copies the presets into bin/presets/.
#define SHU_IMPLEMENTATION
#define SHUC_ENABLE_INCREMENTAL
#define SHUC_COMPILE_DATABASE // compile_commands.json, which clangd and check.sh's clang-tidy read
#include "shuild/shuild.h"

#pragma region Setup

typedef enum BuildType
{
    BuildType_Debug,
    BuildType_Release,
    BuildType_RelWithDebInfo,
    BuildType_MinSizeRel,
} BuildType;

// the build types as the flag -b takes them, case aside, and as the build folders are named
static const SHUFlagChoice BUILD_TYPES[] = {{"Debug", NULL}, {"Release", NULL}, {"RelWithDebInfo", NULL}, {"MinSizeRel", NULL}, {NULL, NULL}};

/// @brief The number of items of an array.
#define COUNT(array) (sizeof(array) / sizeof(*(array)))

/// @brief What the flags choose.
static struct
{
    int type;                 // a BuildType
    const char *output;       // OpenECS's build folder, such as ../build/Debug/, whose include/ holds the plugin interface
    const char *dependencies; // OpenECS's built dependencies, such as ../.shu/Debug/dependencies/: SDL's headers in include/, its import libraries in lib/
    const char *compiler;     // OpenECS's compiler, such as gcc, or x86_64-w64-mingw32-clang for Windows
    bool windows;             // the compiler compiles for Windows
    char *cache;              // shuild's cache, such as .shu/Debug/
    char *cmakeCache;         // the CMake libraries' builds, a folder for each compiler, as CMake keeps the compiler it configured with, such as .shu/Debug/cmake/gcc/
    bool help;                // print the help, and build nothing
} CONFIG = {BuildType_Debug, NULL, NULL, "gcc", false, NULL, NULL};

/// @brief A library of dependencies/ with many C files, which the build compiles into a static archive that a plugin's library takes.
typedef struct Library
{
    const char *name;
    const char *sources[32];        // its C files and the folders of them, in dependencies/, ending with NULL
    const char *includes[3];        // the folders of dependencies/ that only its own files include, ending with NULL
    const char *headers[3];         // the folders of dependencies/ of its interface, which shuild gives the modules that link it, ending with NULL
    const char *flags;              // the definitions it is configured with
    const struct Library *links[5]; // the libraries it uses, whose headers it gets by linking them, ending with NULL
    const char *windowsLinks[5];    // the Windows libraries it uses, ending with NULL
} Library;

/// @brief A library of dependencies/ that its own CMake build makes into static archives in the cache: one in C++, as shuild compiles only C, or one that
/// finds out about the system as it is configured, as SDL does. A plugin that takes one still needs nothing but OpenECS (DESIGN 1).
typedef struct CMakeLibrary
{
    const char *name;                // its build's folder in the cache
    const char *source;              // its folder in dependencies/
    const char *options;             // CMake's options
    const char *includes[3];         // the folders of dependencies/ of its interface, ending with NULL
    const char *built[2];            // the folders of its build of its interface, such as of the headers it writes, ending with NULL
    const char *archives[6];         // its archives in its build, in the order the linker takes them, ending with NULL
    const struct CMakeLibrary *link; // the library it uses, which CMake finds in its build, or NULL; a plugin that takes this one names it too, after it
    const char *windowsLinks;        // the linker's flags of the Windows libraries it uses, or NULL
    bool cpp;                        // it is C++, so a plugin that takes it also takes the C++ compiler's own library
} CMakeLibrary;

/// @brief A plugin that compiles code of std's dependencies into itself: the folders of dependencies/ of the headers and sources its C files include, and the libraries it takes, whose headers it gets by linking them.
typedef struct PluginNeeds
{
    const char *name;
    const char *includes[3];      // ending with NULL
    const char *flags;            // definitions and other flags for its C files, or NULL
    const Library *libraries[6];  // ending with NULL
    const char *windowsLinks[4];  // the Windows libraries it uses, ending with NULL
    bool analyze;                 // its C files hold only its own code and headers, so the static analyzer can afford them
    const CMakeLibrary *cmake[3]; // the libraries it takes that CMake builds, ending with NULL
    const char *copies[9];        // files of dependencies/, each before the folder of the plugin's that it is copied into, ending with NULL
    bool shared;                  // it calls the SDL that lies beside OpenECS, which OpenECS's build gives with -d
} PluginNeeds;

// curl is configured by a glue header, which HAVE_CONFIG_H names, in place of its configure script, for HTTP and HTTPS with mbedTLS
static const Library MBEDTLS = {"mbedtls", {"mbedtls/library/", NULL}, {"mbedtls/library", NULL}, {"mbedtls/include", NULL}, "", {NULL}, {"bcrypt", NULL}};

// zlib's own C files, without its tests, its examples and its gz* functions, which read and write files and need its configure script; minizip, from its contrib/, reads and writes zip archives with it
static const Library ZLIB = {"zlib",
                             {"zlib/adler32.c", "zlib/compress.c", "zlib/crc32.c", "zlib/deflate.c", "zlib/infback.c", "zlib/inffast.c", "zlib/inflate.c", "zlib/inftrees.c", "zlib/trees.c", "zlib/uncompr.c", "zlib/zutil.c", NULL},
                             {NULL},
                             {"zlib", NULL},
                             "",
                             {NULL},
                             {NULL}};
static const Library MINIZIP = {"minizip", {"zlib/contrib/minizip/ioapi.c", "zlib/contrib/minizip/zip.c", "zlib/contrib/minizip/unzip.c", NULL}, {NULL}, {"zlib/contrib/minizip", NULL}, "-DNOCRYPT", {&ZLIB, NULL}, {NULL}};

// zstd without its dictionary builder and its old formats, and without its assembly, as shuild compiles only C
static const Library ZSTD = {"zstd", {"zstd/lib/common/", "zstd/lib/compress/", "zstd/lib/decompress/", NULL}, {NULL}, {"zstd/lib", NULL}, "-DZSTD_DISABLE_ASM", {NULL}, {NULL}};

// nghttp2, for libcurl's HTTP/2, is configured by glue headers too: config.h, which HAVE_CONFIG_H names, and its version header
static const Library NGHTTP2 = {"nghttp2", {"nghttp2/lib/", NULL}, {"other/nghttp2", "nghttp2/lib", NULL}, {"nghttp2/lib/includes", "other/nghttp2/include", NULL}, "-DHAVE_CONFIG_H -DBUILDING_NGHTTP2 -DNGHTTP2_STATICLIB", {NULL}, {"ws2_32", NULL}};

static const Library CURL = {"curl",
                             {"curl/lib/", NULL},
                             {"other/curl", "curl/lib", NULL},
                             {"curl/include", NULL},
                             "-DHAVE_CONFIG_H -DBUILDING_LIBCURL -DCURL_STATICLIB -DNGHTTP2_STATICLIB",
                             {&MBEDTLS, &ZLIB, &ZSTD, &NGHTTP2, NULL},
                             {"ws2_32", "iphlpapi", "crypt32", "bcrypt"}};

// yyjson reads and writes JSON, and tomlc17 reads TOML, for the parse plugin
static const Library YYJSON = {"yyjson", {"yyjson/src/yyjson.c", NULL}, {NULL}, {"yyjson/src", NULL}, "", {NULL}, {NULL}};
static const Library TOMLC17 = {"tomlc17", {"tomlc17/src/tomlc17.c", NULL}, {NULL}, {"tomlc17/src", NULL}, "", {NULL}, {NULL}};

// SQLite's amalgamation, one C file, without loading extensions from libraries, with full-text search and the math functions
// it is named sqlite3, as SQLite names it, since shuild keeps each module's cache in a folder of its name, and the plugin is sqlite
static const Library SQLITE = {"sqlite3", {"sqlite/sqlite3.c", NULL}, {NULL}, {"sqlite", NULL}, "-DSQLITE_THREADSAFE=1 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_DQS=0 -DSQLITE_DEFAULT_MEMSTATUS=0 -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_MATH_FUNCTIONS", {NULL}, {NULL}};

// PCRE2's library for 8-bit text, without its JIT, its tests and its tools; glue files in dependencies/other/pcre2 stand for what its configure script writes
static const Library PCRE2 = {"pcre2",
                              {"pcre2/src/pcre2_auto_possess.c", "pcre2/src/pcre2_chkdint.c", "pcre2/src/pcre2_compile.c", "pcre2/src/pcre2_compile_cgroup.c", "pcre2/src/pcre2_compile_class.c", "pcre2/src/pcre2_config.c", "pcre2/src/pcre2_context.c", "pcre2/src/pcre2_convert.c", "pcre2/src/pcre2_dfa_match.c", "pcre2/src/pcre2_error.c", "pcre2/src/pcre2_extuni.c", "pcre2/src/pcre2_find_bracket.c", "pcre2/src/pcre2_maketables.c", "pcre2/src/pcre2_match.c", "pcre2/src/pcre2_match_data.c", "pcre2/src/pcre2_match_next.c", "pcre2/src/pcre2_newline.c", "pcre2/src/pcre2_ord2utf.c", "pcre2/src/pcre2_pattern_info.c", "pcre2/src/pcre2_script_run.c", "pcre2/src/pcre2_serialize.c", "pcre2/src/pcre2_string_utils.c", "pcre2/src/pcre2_study.c", "pcre2/src/pcre2_substitute.c", "pcre2/src/pcre2_substring.c", "pcre2/src/pcre2_tables.c", "pcre2/src/pcre2_ucd.c", "pcre2/src/pcre2_valid_utf.c", "pcre2/src/pcre2_xclass.c", "other/pcre2/pcre2_chartables.c", NULL},
                              {"other/pcre2", "pcre2/src", NULL},
                              {"other/pcre2", "pcre2/src", NULL},
                              "-DHAVE_CONFIG_H -DPCRE2_CODE_UNIT_WIDTH=8 -DPCRE2_STATIC",
                              {NULL},
                              {NULL}};

// tree-sitter's library, one C file of all its own, without its WebAssembly; and the grammars of C, Lua, JSON and GLSL, which syntax highlights
static const Library TREE_SITTER = {"tree-sitter", {"tree-sitter/lib/src/lib.c", NULL}, {"tree-sitter/lib/src", "tree-sitter/lib/include", NULL}, {"tree-sitter/lib/include", NULL}, "-D_DEFAULT_SOURCE", {NULL}, {NULL}};
static const Library TREE_SITTER_C = {"tree-sitter-c", {"tree-sitter-c/src/parser.c", NULL}, {"tree-sitter-c/src", NULL}, {NULL}, "", {NULL}, {NULL}};
static const Library TREE_SITTER_LUA = {"tree-sitter-lua", {"tree-sitter-lua/src/parser.c", "tree-sitter-lua/src/scanner.c", NULL}, {"tree-sitter-lua/src", NULL}, {NULL}, "", {NULL}, {NULL}};
static const Library TREE_SITTER_JSON = {"tree-sitter-json", {"tree-sitter-json/src/parser.c", NULL}, {"tree-sitter-json/src", NULL}, {NULL}, "", {NULL}, {NULL}};
static const Library TREE_SITTER_GLSL = {"tree-sitter-glsl", {"tree-sitter-glsl/src/parser.c", NULL}, {"tree-sitter-glsl/src", NULL}, {NULL}, "", {NULL}, {NULL}};

// glslang compiles GLSL to SPIR-V, without its optimizer, its HLSL and its tools; SPIRV-Cross turns SPIR-V into HLSL, for Direct3D 12 (DESIGN 15)
static const CMakeLibrary GLSLANG = {"glslang",
                                     "glslang",
                                     "-DENABLE_OPT=OFF -DENABLE_HLSL=OFF -DGLSLANG_TESTS=OFF -DENABLE_GLSLANG_BINARIES=OFF -DBUILD_SHARED_LIBS=OFF "
                                     "-DGLSLANG_ENABLE_INSTALL=OFF -DENABLE_SPVREMAPPER=OFF",
                                     {"glslang", NULL},
                                     {"include", NULL},
                                     {"glslang/libglslang.a", "glslang/libglslang-default-resource-limits.a", NULL},
                                     NULL,
                                     NULL,
                                     true};
static const CMakeLibrary SPIRV_CROSS = {"SPIRV-Cross",
                                         "SPIRV-Cross",
                                         "-DSPIRV_CROSS_SHARED=OFF -DSPIRV_CROSS_STATIC=ON -DSPIRV_CROSS_CLI=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF "
                                         "-DSPIRV_CROSS_ENABLE_CPP=OFF -DSPIRV_CROSS_ENABLE_REFLECT=OFF -DSPIRV_CROSS_ENABLE_UTIL=OFF -DSPIRV_CROSS_ENABLE_MSL=OFF "
                                         "-DSPIRV_CROSS_SKIP_INSTALL=ON",
                                         {"SPIRV-Cross", NULL},
                                         {NULL},
                                         {"libspirv-cross-c.a", "libspirv-cross-hlsl.a", "libspirv-cross-glsl.a", "libspirv-cross-core.a", NULL},
                                         NULL,
                                         NULL,
                                         true};

// each function in a section of its own, so the linker takes into a plugin only what it uses
#define SECTION_FLAGS "-ffunction-sections -fdata-sections"

// SDL, for the plugins that reach the system: each has a copy of its own, hidden in it, with only what it uses (DESIGN 1.5). SDL's windows and GPU, which are the
// core's, are left out, and what would keep all of SDL in every plugin: its table of functions for another SDL to take its place, dynapi, and its
// assertions, which open a window. The first build is for files, programs, threads and pictures, and the second has the devices too: sound, gamepads,
// notifications and trays, which SDL_Quit would keep in every plugin
#define SDL_FLAGS SECTION_FLAGS " -DSDL_dynapi_h_ -DSDL_DYNAMIC_API=0" // SDL has a file of C++ on Windows, for gamepads
#define SDL_OPTIONS                                                                                                    \
    "-DSDL_STATIC=ON -DSDL_SHARED=OFF -DSDL_TEST_LIBRARY=OFF -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF "                      \
    "-DSDL_INSTALL=OFF -DSDL_VIDEO=OFF -DSDL_DUMMYVIDEO=OFF -DSDL_UNIX_CONSOLE_BUILD=ON -DSDL_GPU=OFF "                \
    "-DSDL_RENDER=OFF -DSDL_CAMERA=OFF -DSDL_DIALOG=OFF -DSDL_HAPTIC=OFF -DSDL_SENSOR=OFF -DSDL_ASSERTIONS=disabled " \
    "\"-DCMAKE_C_FLAGS=" SDL_FLAGS "\" \"-DCMAKE_CXX_FLAGS=" SDL_FLAGS "\" "
#define SDL_WINDOWS_LINKS "-lgdi32 -lwinmm -limm32 -lole32 -loleaut32 -lversion -luuid -lsetupapi -lhid"
static const CMakeLibrary SDL = {"SDL", "SDL", SDL_OPTIONS "-DSDL_AUDIO=OFF -DSDL_JOYSTICK=OFF -DSDL_HIDAPI=OFF -DSDL_NOTIFICATION=OFF -DSDL_TRAY=OFF", {"SDL/include", NULL}, {NULL}, {"libSDL3.a", NULL}, NULL, SDL_WINDOWS_LINKS, false};
static const CMakeLibrary SDL_DEVICES = {"SDL-devices", "SDL", SDL_OPTIONS, {"SDL/include", NULL}, {NULL}, {"libSDL3.a", NULL}, NULL, SDL_WINDOWS_LINKS, false};

// SDL_ttf with the libraries of its own submodules, for draw; HarfBuzz is C++, but takes nothing of its library
static const CMakeLibrary SDL_TTF = {"SDL_ttf",
                                     "SDL_ttf",
                                     "-DBUILD_SHARED_LIBS=OFF -DSDLTTF_VENDORED=ON -DSDLTTF_SAMPLES=OFF -DSDLTTF_INSTALL=OFF "
                                     "\"-DCMAKE_C_FLAGS=" SECTION_FLAGS "\" \"-DCMAKE_CXX_FLAGS=" SECTION_FLAGS "\"",
                                     {"SDL_ttf/include", NULL},
                                     {NULL},
                                     {"libSDL3_ttf.a", "external/harfbuzz-build/libharfbuzz.a", "external/plutosvg-guild/libplutosvg.a", "external/plutovg-build/libplutovg.a", "external/freetype-build/libfreetype.a", NULL},
                                     &SDL,
                                     "-lusp10 -lrpcrt4",
                                     false};

// the folders of stb's headers and of the glue header for stb_ds, which every standard plugin includes from
static const char *const STB_FOLDERS[] = {"stb", "other/stb"};

// a standard plugin links nothing but OpenECS, and on Windows the system's libraries it uses; the code of its libraries is compiled into it. Only gpu still calls
// the SDL beside OpenECS, for the GPU, which OpenECS and it share
static const PluginNeeds PLUGIN_NEEDS[] = {
    // stb_image_resize2 copies two floats at once as one number of 8 bytes, also where only 4 bytes are aligned; each processor that OpenECS runs on allows it.
    // GCC 14 takes the last entry of its tables of functions for one past the end; the address sanitizer, which stays, sees it inside. stb_image_write shifts
    // bits out of a signed number as it writes a JPG file, which Clang and GCC define
    {"image", {"nanosvg/src", NULL}, "-fno-sanitize=alignment,object-size,shift", {NULL}, {NULL}, false, {&SDL, NULL}},
    {"fs", {NULL}, NULL, {NULL}, {"shell32", NULL}, true, {&SDL, NULL}},
    {"process", {NULL}, NULL, {NULL}, {NULL}, true, {&SDL, NULL}},
    {"mixer", {NULL}, NULL, {NULL}, {NULL}, true, {&SDL_DEVICES, NULL}},
    {"gamepad", {NULL}, NULL, {NULL}, {NULL}, true, {&SDL_DEVICES, NULL}},
    {"notify", {NULL}, NULL, {NULL}, {NULL}, true, {&SDL_DEVICES, NULL}},
    {"draw", {NULL}, NULL, {NULL}, {NULL}, true, {&SDL_TTF, &SDL, NULL}},
    {"audio", {"dr_libs", NULL}, NULL, {NULL}, {NULL}, false},
    {"net", {"SDL_net", "SDL_net/include", NULL}, NULL, {&MBEDTLS, NULL}, {"ws2_32", "iphlpapi", "crypt32", NULL}, false, {&SDL, NULL}},
    {"gltf", {"cgltf", "cglm/include", NULL}, NULL, {NULL}, {NULL}, false},
    {"cglm", {"cglm/include", NULL}, NULL, {NULL}, {NULL}, false},
    {"web", {NULL}, "-DCURL_STATICLIB", {&CURL, &MBEDTLS, &ZLIB, &ZSTD, &NGHTTP2, NULL}, {"crypt32", NULL}, true, {&SDL, NULL}},
    {"gpu", {NULL}, NULL, {NULL}, {NULL}, true, {&GLSLANG, &SPIRV_CROSS, NULL}, {NULL}, true},
    {"parse", {NULL}, NULL, {&YYJSON, &TOMLC17, NULL}, {NULL}, true},
    {"compress", {NULL}, NULL, {&MINIZIP, &ZLIB, &ZSTD, NULL}, {NULL}, true, {&SDL, NULL}},
    {"hash", {"xxHash", NULL}, NULL, {&MBEDTLS, &ZLIB, NULL}, {NULL}, false},
    {"sqlite", {NULL}, NULL, {&SQLITE, NULL}, {NULL}, true},
    {"regex", {NULL}, NULL, {&PCRE2, NULL}, {NULL}, true},
    {"markdown", {"md4c/src", NULL}, NULL, {NULL}, {NULL}, false},
    {"video", {"pl_mpeg", NULL}, NULL, {NULL}, {NULL}, false},
    {"syntax",
     {NULL},
     NULL,
     {&TREE_SITTER, &TREE_SITTER_C, &TREE_SITTER_LUA, &TREE_SITTER_JSON, &TREE_SITTER_GLSL, NULL},
     {NULL},
     true,
     {NULL},
     {"tree-sitter-c/queries/highlights.scm", "queries/c/", "tree-sitter-lua/queries/highlights.scm", "queries/lua/", "tree-sitter-json/queries/highlights.scm", "queries/json/", "tree-sitter-glsl/queries/highlights.scm", "queries/glsl/", NULL}},
};

// the flags, which shuild reads and prints the help of
static const SHUFlag FLAGS[] = {
    SHU_FLAG_REQUIRED("-o", "--output", "FOLDER", &CONFIG.output, "OpenECS's build folder relative to this folder (e.g. ../build/Debug/)."),
    SHU_FLAG_REQUIRED("-d", "--dependencies", "FOLDER", &CONFIG.dependencies, "OpenECS's built dependencies folder relative to this folder (e.g. ../.shu/Debug/dependencies/)."),
    SHU_FLAG_CHOICE("-b", "--build", "TYPE", &CONFIG.type, BUILD_TYPES, "Build type. (default 'Debug')"),
    SHU_FLAG_STRING("-c", "--compiler", "CC", &CONFIG.compiler, "Compiler or cross-compiler (such as x86_64-w64-mingw32-clang). (default 'gcc')"),
    SHU_FLAG_SWITCH("-h", "--help", &CONFIG.help, "Show this help message."),
};

#pragma endregion Setup

#pragma region Declarations

static bool ReadArguments(int argc, char **argv);
static void Configure(void);
static void SetBuildFlags(bool ownCode);
static void ForEachFolder(const char *path, void (*function)(const char *path, const char *name));
static void BuildPlugin(const char *path, const char *name);

#pragma endregion Declarations

#pragma region Main

int main(int argc, char **argv)
{
    // the help stops the build here
    if (!ReadArguments(argc, argv))
    {
        return 0;
    }

    Configure();

    // each folder of plugins/ is a standard plugin
    ForEachFolder("plugins/", BuildPlugin);

    // the presets go to bin/presets/, beside OpenECS's own
    char *folder = SHU_UtilFormat("%sbin/presets/", CONFIG.output);
    SHU_UtilCopyFile("presets/", folder);

    return 0;
}

#pragma endregion Main

#pragma region Arguments

/// @brief Reads every flag into CONFIG. Returns false when the flags ask for the help, which it prints.
static bool ReadArguments(int argc, char **argv)
{
    SHU_FlagsRead(FLAGS, argc, argv);

    if (CONFIG.help)
    {
        printf("Builds the OpenECS standard plugins. Normally invoked by OpenECS's shuild.c; see OpenECS's README.md.\n\n");
        SHU_FlagsPrintHelp(FLAGS);
        return false;
    }

    SHU_FlagsCheck(FLAGS);

    if (CONFIG.output[strlen(CONFIG.output) - 1] != '/')
    {
        SHU_UtilFail("The output folder does not end with /: " SHUM_LOG_VALUE("%s"), CONFIG.output);
    }

    if (CONFIG.dependencies[strlen(CONFIG.dependencies) - 1] != '/')
    {
        SHU_UtilFail("The dependencies' folder does not end with /: " SHUM_LOG_VALUE("%s"), CONFIG.dependencies);
    }

    return true;
}

/// @brief Configures the compiler and shuild's cache.
static void Configure(void)
{
    SHU_CompilerConfigureTry(CONFIG.compiler);
    CONFIG.windows = SHU_CompilerGetTarget() == SHUPlatform_Windows;

    // a build for another system has a cache of its own, as OpenECS's build has a folder of its own
    SHUPlatform target = SHU_CompilerGetTarget();
    CONFIG.cache = SHU_UtilFormat(".shu/%s%s%s/", BUILD_TYPES[CONFIG.type].name, SHUM_PLATFORM_IS_HOST(target) ? "" : "-", SHUM_PLATFORM_IS_HOST(target) ? "" : SHUPlatform_GetString(target));
    SHU_CacheConfigure(CONFIG.cache);

    // a compiler named by its path, such as /usr/bin/clang, has a folder of its name
    const char *compilerName = CONFIG.compiler + strlen(CONFIG.compiler);

    while (compilerName > CONFIG.compiler && compilerName[-1] != '/' && compilerName[-1] != '\\')
    {
        compilerName--;
    }

    CONFIG.cmakeCache = SHU_UtilFormat("%scmake/%s/", CONFIG.cache, compilerName);
}

// the plugins get OpenECS's warnings, and in Debug gcc's static analyzer and the sanitizers, as OpenECS's own code does, except where MinGW has no sanitizers;
// the libraries they compile in get none of them, like OpenECS's dependencies (OpenECS DESIGN 17.3), and are C17 with GNU extensions, compiled to go into a plugin's library
static void SetBuildFlags(bool ownCode)
{
    SHU_CompilerClearFlags();
    SHU_CompilerAddFlags(ownCode ? SHUM_FLAGS_STANDARD_C23 : "-std=gnu17 -w", "-fvisibility=hidden");

    // code for a DLL is always position independent
    if (!ownCode && !CONFIG.windows)
    {
        SHU_CompilerAddFlags("-fPIC");
    }

    switch ((BuildType)CONFIG.type)
    {
    case BuildType_Debug:
        if (ownCode)
        {
            SHU_CompilerAddFlags(SHUM_FLAGS_WARNING_MID);

            if (SHU_CompilerGetFamily() == SHUCompiler_GCC)
            {
                SHU_CompilerAddFlags("-fanalyzer");
            }

            if (!CONFIG.windows)
            {
                SHU_CompilerAddFlags("-fsanitize=address,undefined", "-fno-omit-frame-pointer");
            }
        }
        SHU_CompilerAddFlags(SHUM_FLAGS_DEBUG, SHUM_FLAGS_OPTIMIZATION_DEBUG);
        SHU_CompilerAddDefinitions("DEBUG", NULL, "SDL_ASSERT_LEVEL", "2");
        break;
    case BuildType_Release:
        SHU_CompilerAddFlags(SHUM_FLAGS_OPTIMIZATION_HIGH);
        SHU_CompilerAddDefinitions("NDEBUG", NULL, "SDL_ASSERT_LEVEL", "0");
        break;
    case BuildType_RelWithDebInfo:
        if (ownCode)
        {
            SHU_CompilerAddFlags(SHUM_FLAGS_WARNING_LOW);
        }
        SHU_CompilerAddFlags(SHUM_FLAGS_DEBUG, SHUM_FLAGS_OPTIMIZATION_MID);
        SHU_CompilerAddDefinitions("NDEBUG", NULL, "SDL_ASSERT_LEVEL", "0");
        break;
    case BuildType_MinSizeRel:
        SHU_CompilerAddFlags(SHUM_FLAGS_OPTIMIZATION_SIZE);
        SHU_CompilerAddDefinitions("NDEBUG", NULL, "SDL_ASSERT_LEVEL", "0");
        break;
    }
}

#pragma endregion Arguments

#pragma region Folders

/// @brief A folder that ForEachFolder lists, and the function it calls.
typedef struct FolderVisit
{
    const char *path;
    void (*function)(const char *path, const char *name);
} FolderVisit;

static void VisitFolder(const char *entry, SHUFileType type, void *data)
{
    const FolderVisit *visit = (const FolderVisit *)data;

    if (type == SHUFileType_Directory)
    {
        // the entry is the folder's path, with a separator at its end; the function gets its name alone
        char *name = SHU_UtilFormat("%.*s", (int)(strlen(entry) - strlen(visit->path) - 1), entry + strlen(visit->path));
        visit->function(visit->path, name);
    }
}

/// @brief Calls a function for each folder in a folder, sorted by name; names starting with a dot are left out.
static void ForEachFolder(const char *path, void (*function)(const char *path, const char *name))
{
    FolderVisit visit = {path, function};
    SHU_UtilListDirectory(path, false, VisitFolder, &visit);
}

static void FindCode(const char *path, SHUFileType type, void *data)
{
    *(bool *)data = *(bool *)data || (type == SHUFileType_Regular && SHU_UtilMatch(path, "*.c"));
}

/// @brief Tells whether a folder holds a C file.
static bool HasCode(const char *path)
{
    bool code = false;
    SHU_UtilListDirectory(path, false, FindCode, &code);
    return code;
}

#pragma endregion Folders

#pragma region Libraries

/// @brief Compiles a library of dependencies/ into a static archive in a folder. Like OpenECS's dependencies, it gets neither the warnings, nor the static analyzer, nor the sanitizers (OpenECS DESIGN 17.3).
static void BuildLibrary(const Library *library, const char *folder)
{
    // the libraries it uses are built first, so it gets their headers, and the modules that link it get them as libraries too
    for (usz i = 0; library->links[i] != NULL; i++)
    {
        BuildLibrary(library->links[i], folder);
    }

    SHU_Module(library->name, "dependencies/", SHUModuleType_LibraryStatic, folder)
    {
        SetBuildFlags(false);
        SHU_CompilerAddFlags(library->flags);

        for (usz i = 0; library->includes[i] != NULL; i++)
        {
            SHU_ModuleAddIncludeDirectories(library->includes[i]);
        }

        for (usz i = 0; library->headers[i] != NULL; i++)
        {
            SHU_ModuleAddPublicIncludeDirectories(library->headers[i]);
        }

        for (usz i = 0; library->links[i] != NULL; i++)
        {
            if (i == 0)
            {
                SHU_ModuleAddLibraryDirectories(folder);
            }

            SHU_ModuleLinkLibraries(library->links[i]->name);
        }

        // the system's libraries go to the plugin that links this one
        for (usz i = 0; CONFIG.windows && library->windowsLinks[i] != NULL; i++)
        {
            SHU_ModuleLinkLibraries(library->windowsLinks[i]);
        }

        // each C file compiles alone, in parallel, and the compiler finds its headers with the library's definitions
        for (usz i = 0; library->sources[i] != NULL; i++)
        {
            SHU_ModuleAddSourceFiles(library->sources[i]);
        }
    }
}

/// @brief The folder of a CMake library's build in the cache, from this folder, as shuild's functions take paths.
static char *CMakeFolder(const CMakeLibrary *library)
{
    return SHU_UtilFormat("%s%s/", CONFIG.cmakeCache, library->name);
}

/// @brief The full path of a CMake library's build, as CMake and the compiler run in other folders.
static char *CMakeFolderPath(const CMakeLibrary *library)
{
    return SHU_UtilFormat("%s%s", SHU_UtilGetScriptDirectory(), CMakeFolder(library));
}

/// @brief Builds a library of dependencies/ with CMake, with OpenECS's compiler and its C++ compiler, into static archives in the cache, unless they
/// are there. It is built for Release in every build type, as a shader takes long to compile in Debug, and like OpenECS's dependencies it gets neither
/// the warnings, nor the analyzer, nor the sanitizers. Its symbols are hidden, so they stay inside the plugin. Each step's output goes to a log beside it.
static void BuildCMakeLibrary(const CMakeLibrary *library)
{
    bool built = true;

    if (library->link != NULL)
    {
        BuildCMakeLibrary(library->link);
    }

    for (usz i = 0; library->archives[i] != NULL; i++)
    {
        built = built && SHU_UtilFileExists(SHU_UtilFormat("%s%s", CMakeFolder(library), library->archives[i])) == SHUFileType_Regular;
    }

    if (built)
    {
        return;
    }

    SHU_UtilLog(SHUM_LOG_NAME("%s") " (" SHUM_COLOR_BLUE("CMake") "): building", library->name);
    char *compilers = SHU_UtilFormat("-DCMAKE_C_COMPILER=\"%s\" -DCMAKE_CXX_COMPILER=\"%s\"", CONFIG.compiler, SHU_CompilerGetTool("g++", "clang++"));

    // a cross compiler builds for its system
    if (!SHUM_PLATFORM_IS_HOST(SHU_CompilerGetTarget()))
    {
        compilers = SHU_UtilFormat("%s -DCMAKE_SYSTEM_NAME=%s -DCMAKE_RC_COMPILER=\"%s\"", compilers, SHUPlatform_GetString(SHU_CompilerGetTarget()), SHU_CompilerGetTool("windres", "windres"));
    }

    // in Debug, C code keeps what tells a leak's functions and files, which the leaks to hide are named by (OpenECS DESIGN 17.3)
    if (CONFIG.type == BuildType_Debug)
    {
        compilers = SHU_UtilFormat("%s \"-DCMAKE_C_FLAGS_RELEASE=-O2 -DNDEBUG -g1 -fno-omit-frame-pointer\"", compilers);
    }

    char *links = library->link == NULL ? "" : SHU_UtilFormat("-DCMAKE_PREFIX_PATH=\"%s\"", CMakeFolderPath(library->link));

    char *folder = CMakeFolderPath(library);
    char *logs = CMakeFolder(library);
    SHU_UtilRunLogged(SHU_UtilFormat("%sconfigure.log", logs),
                      "cmake -S \"%sdependencies/%s\" -B \"%s\" -G Ninja -DCMAKE_BUILD_TYPE=Release %s -DCMAKE_POSITION_INDEPENDENT_CODE=ON "
                      "-DCMAKE_C_VISIBILITY_PRESET=hidden -DCMAKE_CXX_VISIBILITY_PRESET=hidden -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON %s %s",
                      SHU_UtilGetScriptDirectory(), library->source, folder, compilers, links, library->options);
    SHU_UtilRunLogged(SHU_UtilFormat("%sbuild.log", logs), "cmake --build \"%s\" --parallel", folder);
    SHU_UtilLog(SHUM_LOG_NAME("%s") " (" SHUM_COLOR_BLUE("CMake") "): built", library->name);
}

/// @brief The C++ compiler's own static library, which C++ libraries need: libc++ for LLVM-MinGW's clang, libstdc++ elsewhere.
/// The C++ compiler gives its path, as OpenECS's C compiler may be another version than the C++ compiler that built the libraries.
static char *CppLibrary(void)
{
    const char *file = CONFIG.windows && SHU_CompilerGetFamily() == SHUCompiler_Clang ? "libc++.a" : "libstdc++.a";
    char *log = SHU_UtilFormat("%slibrary.log", CONFIG.cmakeCache);
    SHU_UtilRunLogged(log, "%s -print-file-name=%s", SHU_CompilerGetTool("g++", "clang++"), file);

    // the path is the log's first line
    SHUSlice text = SHU_UtilReadFile(log);
    char *path = SHU_UtilFormat("%.*s", (int)strcspn(text.data, "\r\n"), (char *)text.data);
    free(text.data);

    if (path[0] == '\0')
    {
        SHU_UtilFail("The C++ compiler does not give the path of " SHUM_LOG_VALUE("%s"), file);
    }

    return path;
}

#pragma endregion Libraries

#pragma region Plugins

/// @brief The needs of a plugin, by its name; a plugin that compiles in no code of std's dependencies needs nothing, and keeps the analyzer.
static const PluginNeeds *FindNeeds(const char *name)
{
    static const PluginNeeds NOTHING = {.analyze = true};

    for (usz i = 0; i < COUNT(PLUGIN_NEEDS); i++)
    {
        if (strcmp(PLUGIN_NEEDS[i].name, name) == 0)
        {
            return &PLUGIN_NEEDS[i];
        }
    }

    return &NOTHING;
}

/// @brief The path from a folder back to this one: ../ for each folder in it.
static const char *PathBack(const char *folder)
{
    const char *back = "";

    for (const char *c = folder; *c != '\0'; c++)
    {
        if (*c == '/')
        {
            back = SHU_UtilFormat("%s../", back);
        }
    }

    return back;
}

/// @brief Compiles the C files of a plugin's folder, root, into the plugin's native library in output. Does nothing if the folder has no C file.
/// The plugin sees OpenECS's plugin interface from the build's include/ folder, and, if it has needs, the folders of dependencies/ it compiles in, as system headers, so their warnings stay out.
static void BuildNative(const char *name, const char *root, const char *output)
{
    if (!HasCode(root))
    {
        return;
    }

    const PluginNeeds *needs = FindNeeds(name);

    // paths are named from the plugin's folder
    const char *up = PathBack(root);

    // the libraries it takes are compiled first, into static archives that its native library is linked with
    char *archives = SHU_UtilFormat("%sarchives/", CONFIG.cache);

    for (usz i = 0; needs->libraries[i] != NULL; i++)
    {
        BuildLibrary(needs->libraries[i], archives);
    }

    for (usz i = 0; needs->cmake[i] != NULL; i++)
    {
        BuildCMakeLibrary(needs->cmake[i]);
    }

    SHU_Module(name, root, SHUModuleType_LibraryDynamic, output)
    {
        SetBuildFlags(true);

        // the static analyzer takes too much memory on the libraries that a plugin's C files include; the warnings and the sanitizers stay.
        // A plugin that takes its libraries only as archives keeps the analyzer, because its own files hold only their headers
        if (!needs->analyze && SHU_CompilerGetFamily() == SHUCompiler_GCC)
        {
            SHU_CompilerAddFlags("-fno-analyzer");
        }

        for (usz i = 0; needs->includes[i] != NULL; i++)
        {
            char *flag = SHU_UtilFormat("-isystem %sdependencies/%s", SHU_UtilGetScriptDirectory(), needs->includes[i]);
            SHU_CompilerAddFlags(flag);

            // shuild finds the headers a file includes in the module's folders, so the plugin is rebuilt when they change
            char *folder = SHU_UtilFormat("%sdependencies/%s", up, needs->includes[i]);
            SHU_ModuleAddIncludeDirectories(folder);
        }

        // a CMake library's headers are system headers too, those its build writes among them
        for (usz i = 0; needs->cmake[i] != NULL; i++)
        {
            for (usz j = 0; needs->cmake[i]->includes[j] != NULL; j++)
            {
                SHU_CompilerAddFlags(SHU_UtilFormat("-isystem %sdependencies/%s", SHU_UtilGetScriptDirectory(), needs->cmake[i]->includes[j]));
            }

            for (usz j = 0; needs->cmake[i]->built[j] != NULL; j++)
            {
                SHU_CompilerAddFlags(SHU_UtilFormat("-isystem %s%s", CMakeFolderPath(needs->cmake[i]), needs->cmake[i]->built[j]));
            }
        }

        if (needs->flags != NULL)
        {
            SHU_CompilerAddFlags(needs->flags);
        }

        // the plugin interface, and what the standard plugins share, which each compiles into itself (DESIGN 1.3)
        char *include = SHU_UtilFormat("%s%sinclude/", up, CONFIG.output);
        char *common = SHU_UtilFormat("%sinclude/", up);
        SHU_ModuleAddSourceFiles("./");
        SHU_ModuleAddIncludeDirectories(include, common);

        // the headers of the SDL beside OpenECS come from OpenECS's built dependencies (OpenECS DESIGN 17.2)
        if (needs->shared)
        {
            SHU_CompilerAddFlags(SHU_UtilFormat("-isystem %s%sinclude", SHU_UtilGetScriptDirectory(), CONFIG.dependencies));
        }

        // stb_ds comes through its glue header stbDS.h; both are system headers, which keeps their warnings out
        for (usz i = 0; i < COUNT(STB_FOLDERS); i++)
        {
            SHU_CompilerAddFlags(SHU_UtilFormat("-isystem %sdependencies/%s", SHU_UtilGetScriptDirectory(), STB_FOLDERS[i]));
            SHU_ModuleAddIncludeDirectories(SHU_UtilFormat("%sdependencies/%s", up, STB_FOLDERS[i]));
        }

        // the linker takes what the plugin uses of each library, in the order they are listed
        for (usz i = 0; needs->libraries[i] != NULL; i++)
        {
            if (i == 0)
            {
                SHU_ModuleAddLibraryDirectories(archives);
            }

            SHU_ModuleLinkLibraries(needs->libraries[i]->name);
        }

        // a DLL calls OpenECS, and the SDL beside it, through their import libraries, in OpenECS's lib/ and its dependencies' (OpenECS DESIGN 17.2); elsewhere the
        // calls are resolved when it is loaded
        if (CONFIG.windows)
        {
            SHU_ModuleAddLibraryDirectories(SHU_UtilFormat("%slib/", CONFIG.output));
            SHU_ModuleLinkLibraries("OpenECS");

            if (needs->shared)
            {
                SHU_ModuleAddLibraryDirectories(SHU_UtilFormat("%slib/", CONFIG.dependencies));
                SHU_ModuleLinkLibraries("SDL3_ttf", "SDL3");
            }

            for (usz i = 0; needs->windowsLinks[i] != NULL; i++)
            {
                SHU_ModuleLinkLibraries(needs->windowsLinks[i]);
            }
        }

        // the archives of the CMake libraries go after the plugin's files, then the C++ compiler's own library and the C compiler's runtime, all compiled in,
        // without what the plugin does not use; on Linux, what they define stays inside the plugin, so it meets no other plugin's copy
        if (needs->cmake[0] != NULL)
        {
            bool cpp = false;

            for (usz i = 0; needs->cmake[i] != NULL; i++)
            {
                cpp = cpp || needs->cmake[i]->cpp;

                for (usz j = 0; needs->cmake[i]->archives[j] != NULL; j++)
                {
                    SHU_CompilerAddLinkerFlags(SHU_UtilFormat("\"%s%s\"", CMakeFolderPath(needs->cmake[i]), needs->cmake[i]->archives[j]));
                }

                if (CONFIG.windows && needs->cmake[i]->windowsLinks != NULL)
                {
                    SHU_CompilerAddLinkerFlags(needs->cmake[i]->windowsLinks);
                }
            }

            if (cpp)
            {
                SHU_CompilerAddLinkerFlags(SHU_UtilFormat("\"%s\"", CppLibrary()));
            }

            SHU_CompilerAddLinkerFlags("-static-libgcc", "-Wl,--gc-sections");

            if (!CONFIG.windows)
            {
                SHU_CompilerAddLinkerFlags("-Wl,--exclude-libs,ALL");
            }
        }
    }
}

/// @brief Copies a file or folder of a plugin's folder into the plugin's folder of bin/plugins/, if it is a Lua file, the manifest among them, its header.h or a folder.
static void CopyPluginFile(const char *path, SHUFileType type, void *data)
{
    const char *output = (const char *)data;

    if (type == SHUFileType_Directory)
    {
        // the entry is the folder's path, with a separator at its end, a backslash on Windows; its copy keeps its name
        const char *name = path + strlen(path) - 1;

        while (name > path && name[-1] != '/' && name[-1] != SHUM_PATH_SEPARATOR)
        {
            name--;
        }

        char *folder = SHU_UtilFormat("%s%s", output, name);
        SHU_UtilCopyFile(path, folder);
    }
    else if (SHU_UtilMatch(path, "*.lua") || SHU_UtilMatch(path, "*/header.h") || SHU_UtilMatch(path, "*" SHUM_PATH_SEPARATOR_STR "header.h"))
    {
        SHU_UtilCopyFile(path, output);
    }
}

/// @brief Builds a standard plugin into bin/plugins/: its C files make its native library, and its Lua files, the manifest among them, its header.h and its folders are copied.
/// OpenECS --definitions reads types.lua and header.h from there (OpenECS DESIGN 10.10).
static void BuildPlugin(const char *path, const char *name)
{
    char *root = SHU_UtilFormat("%s%s/", path, name);
    char *output = SHU_UtilFormat("%sbin/plugins/%s/", CONFIG.output, name);
    SHU_UtilListDirectory(root, false, CopyPluginFile, (void *)output);

    // the files a plugin reads from its libraries, such as syntax's highlight queries
    const PluginNeeds *needs = FindNeeds(name);

    for (usz i = 0; needs->copies[i] != NULL && needs->copies[i + 1] != NULL; i += 2)
    {
        SHU_UtilCopyFile(SHU_UtilFormat("dependencies/%s", needs->copies[i]), SHU_UtilFormat("%s%s", output, needs->copies[i + 1]));
    }

    BuildNative(name, root, output);
}

#pragma endregion Plugins
