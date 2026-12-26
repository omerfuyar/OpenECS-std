# OpenECS-std design

How OpenECS's standard plugins and first-party Lua plugins are built. They follow OpenECS's design and conventions: [OpenECS DESIGN.md](https://github.com/omerfuyar/OpenECS/blob/dev/docs/DESIGN.md), which this file names as "OpenECS DESIGN".


## Contents

| Section | Document | Code area |
| --- | --- | --- |
| 1. Rules | [1. Rules](#1-rules) | `plugins/`, `include/`, `presets/`, `shuild.c` |
| 2. draw | [design/01-draw-and-ui.md](design/01-draw-and-ui.md#2-draw) | `plugins/draw/` |
| 3. mixer | [design/01-draw-and-ui.md](design/01-draw-and-ui.md#3-mixer) | `plugins/mixer/` |
| 4. textgrid | [design/01-draw-and-ui.md](design/01-draw-and-ui.md#4-textgrid) | `plugins/textgrid/` |
| 5. ui | [design/01-draw-and-ui.md](design/01-draw-and-ui.md#5-ui) | `plugins/ui/` |
| 6. image | [design/02-media-and-io.md](design/02-media-and-io.md#6-image) | `plugins/image/` |
| 7. audio | [design/02-media-and-io.md](design/02-media-and-io.md#7-audio) | `plugins/audio/` |
| 8. gltf | [design/02-media-and-io.md](design/02-media-and-io.md#8-gltf) | `plugins/gltf/` |
| 9. net | [design/02-media-and-io.md](design/02-media-and-io.md#9-net) | `plugins/net/` |
| 10. fs | [design/02-media-and-io.md](design/02-media-and-io.md#10-fs) | `plugins/fs/` |
| 11. web | [design/02-media-and-io.md](design/02-media-and-io.md#11-web) | `plugins/web/` |
| 12. The settings window | [design/03-gpu-and-data.md](design/03-gpu-and-data.md#12-the-settings-window) | `plugins/settings/` |
| 13. The launcher | [design/03-gpu-and-data.md](design/03-gpu-and-data.md#13-the-launcher) | `plugins/launcher/, presets/launcher.lua` |
| 14. The panel list | [design/03-gpu-and-data.md](design/03-gpu-and-data.md#14-the-panel-list) | `plugins/panels/` |
| 15. gpu | [design/03-gpu-and-data.md](design/03-gpu-and-data.md#15-gpu) | `plugins/gpu/` |
| 16. cglm | [design/03-gpu-and-data.md](design/03-gpu-and-data.md#16-cglm) | `plugins/cglm/` |
| 17. parse | [design/03-gpu-and-data.md](design/03-gpu-and-data.md#17-parse) | `plugins/parse/` |
| 18. compress | [design/03-gpu-and-data.md](design/03-gpu-and-data.md#18-compress) | `plugins/compress/` |
| 19. The plugin list | [design/03-gpu-and-data.md](design/03-gpu-and-data.md#19-the-plugin-list) | `plugins/plugins/` |
| 20. process | [design/04-system-and-content.md](design/04-system-and-content.md#20-process) | `plugins/process/` |
| 21. gamepad | [design/04-system-and-content.md](design/04-system-and-content.md#21-gamepad) | `plugins/gamepad/` |
| 22. hash | [design/04-system-and-content.md](design/04-system-and-content.md#22-hash) | `plugins/hash/` |
| 23. sqlite | [design/04-system-and-content.md](design/04-system-and-content.md#23-sqlite) | `plugins/sqlite/` |
| 24. notify | [design/04-system-and-content.md](design/04-system-and-content.md#24-notify) | `plugins/notify/` |
| 25. regex | [design/04-system-and-content.md](design/04-system-and-content.md#25-regex) | `plugins/regex/` |
| 26. markdown | [design/04-system-and-content.md](design/04-system-and-content.md#26-markdown) | `plugins/markdown/` |
| 27. syntax | [design/04-system-and-content.md](design/04-system-and-content.md#27-syntax) | `plugins/syntax/` |
| 28. video | [design/04-system-and-content.md](design/04-system-and-content.md#28-video) | `plugins/video/` |
| 29. The files panel | [design/05-tool-panels.md](design/05-tool-panels.md#29-the-files-panel) | `plugins/files/` |
| 30. The viewer | [design/05-tool-panels.md](design/05-tool-panels.md#30-the-viewer) | `plugins/viewer/` |
| 31. The console | [design/05-tool-panels.md](design/05-tool-panels.md#31-the-console) | `plugins/console/` |
| 32. The profiler | [design/05-tool-panels.md](design/05-tool-panels.md#32-the-profiler) | `plugins/profiler/` |
| 33. The key list | [design/05-tool-panels.md](design/05-tool-panels.md#33-the-key-list) | `plugins/keys/` |
| 34. history | [design/05-tool-panels.md](design/05-tool-panels.md#34-history) | `plugins/history/` |
| 35. git | [design/05-tool-panels.md](design/05-tool-panels.md#35-git) | `plugins/git/` |
| 36. mcp | [design/05-tool-panels.md](design/05-tool-panels.md#36-mcp) | `plugins/mcp/` |
| Glossary | [design/05-tool-panels.md](design/05-tool-panels.md#glossary) | — |

## 1. Rules

- The plugins follow the rules of standard plugins (OpenECS DESIGN 20): each has one job, executors run things and loaders turn files into the executors' objects, and those objects back into files, and each is a generic building block.
- Each plugin is a folder of `plugins/`, with its manifest. `presets/` holds first-party presets.
- A plugin whose functions are of a few kinds puts each kind in a namespace (OpenECS DESIGN 9.9), so Lua reads them as `parse.json.read` and `compress.zip.list`, and editors complete them by kind.
- Plugins name their dependencies in their manifests and get their functions with `require` (OpenECS DESIGN 10.5). Their signatures name their parameters, for definition files (OpenECS DESIGN 10.10).
- Errors follow OpenECS DESIGN 1.4 and 10.8. A function that can fail outside its caller, as with files, the network, devices, the GPU, the system or memory, has `out string error` last, and fails with `ECS_Fail` or `ecs.fail`; a plugin never logs those failures itself. A wrong argument, such as a bad name, size or number, is a misuse, which the plugin checks with `ECS_Check` or `ecs.check`. A failure while drawing, which returns nothing, is logged.
- In Lua, the functions that act on one of a plugin's handles are also methods of the handle (OpenECS DESIGN 10.6): `connection:send(data)` is `net.send(connection, data)`. A method's name leaves out the type, so `image:size()` is `draw.imageSize(image)`, `watch:stop()` is `fs.unwatch(watch)` and `socket:close()` is `web.socketClose(socket)`. C calls the functions. The definition files list each type's methods.
- A plugin needs nothing but OpenECS: it links no library, and the code of any library it uses is compiled into it. For now, the plugins that draw or reach the system, fs, process, compress, net, web, image, mixer, gamepad, notify, draw and gpu, still call the SDL and SDL_ttf that lie beside OpenECS (OpenECS DESIGN 17.2); OpenECS's TODO says how each gets its own. The others use C's library for memory, texts and maths. Copying a plugin's folder into another OpenECS's `plugins/` is all it takes to install it.
- The libraries are submodules in `dependencies/`, which is never edited: stb_image, stb_image_resize2, stb_image_write and stb_vorbis from stb, nanosvg, dr_libs, cgltf, cglm, glslang, SPIRV-Cross, SDL_net, libcurl, mbedTLS, nghttp2, zlib with its minizip, zstd, yyjson, tomlc17, xxHash, SQLite, PCRE2, md4c, tree-sitter with its grammars of C, Lua, JSON and GLSL, and pl_mpeg. A plugin includes a library's code in one of its C files, after defining what the library asks for, such as `STB_IMAGE_IMPLEMENTATION`, so the code is compiled into the plugin and its functions stay inside it.
- A library of many C files, such as libcurl and mbedTLS, is compiled into a static archive instead, and the plugin's library takes the archive's code. Its files are compiled with hidden symbols, so its functions stay inside the plugin too. Two plugins that take one archive, as web and compress take zlib's, each get their own copy of its code, as no plugin uses another's libraries (OpenECS DESIGN 20.1).
- `dependencies/other/` holds the glue files that configure a library in place of its own configure script, as OpenECS's `dependencies/other/` does. An update of a library reads its glue again:

  | Glue                                              | What it holds, and what an update checks                                                                                                                                                                                      |
  | ------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
  | `curl/curl_config.h`                              | libcurl's configuration: HTTP, HTTPS and WebSockets alone, and what each system has. A protocol or a feature that the new version adds is turned off here, or it is compiled in; `lib/curl_config-cmake.h.in` lists them all. |
  | `mbedtls/mbedtls_user_config.h`                   | What net and web change in mbedTLS's default configuration, which includes it at its end: its memory comes from the plugin.                                                                                                   |
  | `nghttp2/config.h`                                | nghttp2's configuration: what each system has.                                                                                                                                                                                |
  | `nghttp2/include/.../nghttp2ver.h`                | nghttp2's version, which its configure script would write: the version in its `configure.ac` at the submodule's commit.                                                                                                       |
  | `pcre2/config.h`, `pcre2.h`, `pcre2_chartables.c` | PCRE2's configuration, its header and its character tables, each of which includes the generic file that PCRE2 ships, so an update brings them along.                                                                         |
  | `stb/stbDS.h`                                     | Sets stb_ds to use C's assertions. std has its own stb and glue, as a plugin brings each library it uses (OpenECS DESIGN 17.2).                                                                                               |

- Submodules are at fixed commits, as OpenECS DESIGN 17.4 says. mbedTLS is at a release tag of its long-term branch, 3.6, because its branch lacks the C files that its release makes with Python scripts. nghttp2's tags lack its version header too, so it follows its branch, and `dependencies/other/` holds that header. SQLite's own repository holds its sources without the amalgamation, its one C file, which its release makes with Tcl, so `dependencies/sqlite` is a mirror of the released amalgamations, at the commit of a release whose files are the same as the release's on sqlite.org.
- SDL_image and SDL_mixer are not used: their own submodules bring large codec libraries, and these plugins need only what the small ones read.

### 1.1 Building

- `shuild.c` is the build of this repository. It runs inside a checkout of OpenECS, in its `std/` folder. OpenECS's build compiles it with shu and shuild from OpenECS's `dependencies/` into `shuild.ignore` in this folder, and runs it with the build type and OpenECS's build folder (OpenECS DESIGN 17.7).
- It builds each plugin into `bin/plugins/` and copies the presets into `bin/presets/`.
- Its build files are kept in `.shu/` here, and copies keep their files' times, so a second build compiles only the plugins whose files changed.
- A plugin's C files compile into its native library with OpenECS's flags: its warnings, and in Debug its static analyzer and sanitizers. The plugin sees OpenECS's plugin interface in the build's `include/` folder, as any plugin does, and what the standard plugins share in this repository's `include/` (1.3). As they ship with OpenECS, the standard plugins also reuse two of OpenECS's built dependencies, SDL3 and SDL3_ttf, from `.shu/<type>/dependencies/`, which OpenECS's build names with `-d`; no other plugin sees them (OpenECS DESIGN 17.2). Every other library comes from this repository's `dependencies/`.
- `shuild.c` names, for each plugin that compiles a library in, the folders of `dependencies/` that its C files include. They are system include folders, so the library's warnings stay out of the build's. The static analyzer skips these plugins, because it takes too much memory on the libraries in them; the warnings and sanitizers stay. Only image leaves out two checks of the undefined behaviour sanitizer. The one of alignment, as stb_image_resize2 copies two floats at once as one number of 8 bytes, also where only 4 bytes are aligned, which each processor that OpenECS runs on allows. And the one of an object's size, as GCC 14 takes the last entry of stb_image_resize2's tables of functions for one past the end; the address sanitizer, which stays on, sees it inside.
- `shuild.c` also names the files that a plugin reads from its libraries, which it copies into the plugin's folder in `bin/plugins/`, such as syntax's highlight queries (27).
- `shuild.c` also names the libraries that a plugin takes as archives. Like OpenECS's dependencies, they are compiled without the warnings, the analyzer and the sanitizers (OpenECS DESIGN 17.3), into `.shu/`. The plugin's own files keep the warnings and the sanitizers, and the analyzer too unless they include a library's code, as net's include SDL_net's. Their C files compile one by one, in parallel, with the definitions that configure them, such as libcurl's `HAVE_CONFIG_H`. Each names the folders of its interface, and shuild gives them to the plugins and libraries that link it, as system include folders. A library's own libraries stay its own: libcurl gets mbedTLS's headers by linking mbedTLS, and web, which includes mbedTLS's headers too, links mbedTLS itself.

### 1.2 Tests

- The examples of OpenECS-examples are the tests of these plugins (OpenECS DESIGN 17.5): each plugin has an example that shows it, and that example's test checks it.
- This repository's checks build OpenECS's `dev` with this repository in `std/` and the examples, and run the examples' tests. On a pull request, they build OpenECS's branch of the same name and the examples' branch of the same name, when there is one (OpenECS DESIGN 17.7). The check `Format` also checks that clang-format leaves the plugins' C files as they are.
- A test loads only the plugins its preset names (OpenECS DESIGN 17.5), so an example's preset names every plugin it uses, such as `settings` for the settings window.

### 1.3 Plugins

- A plugin allocates with C's `malloc`, as its libraries do by themselves, and uses C's library for texts and maths. A plugin that still calls OpenECS's SDL (1) allocates with SDL's functions, which call C's.
- `include/Common.h` holds the few helpers that C's library lacks: `COUNT` and `CLAMP`, copying a part of a text, reading and writing a character of UTF-8, and opening and reading a file whose path is UTF-8 on every system. Its functions are `static inline`, so each plugin compiles what it uses into itself, as it does a library.
- A size that data gives, such as an archive entry's size, or growth that data drives, such as unpacking or a reply that arrives, allocates with `malloc` and fails when memory runs out, since stb_ds stops the program then.
- A C plugin keeps growing arrays in stb_ds (OpenECS DESIGN 1.7), through the glue header `dependencies/other/stb/stbDS.h`, which sets it to use C's assertions; the build gives the plugins its folder and stb's as system folders. Each plugin compiles stb_ds's code into itself, in one of its C files, after `#define STB_DS_IMPLEMENTATION`.
- A C plugin's static functions are named `<Plugin><Verb><Object>`, such as `MixerFreeEcho`. The Destroy function of a handle type is `<Type>Destroy`, after the C type of the handle, such as `DrawImageDestroy`; the plugin's own Destroy is `<Plugin>Free`. A function that makes a handle is `<Plugin>New<Type>`, or the word of its service, such as `NetConnect` or `GltfLoad`. One that finds an object, and makes it the first time, is `<Plugin>FindOrAdd<Object>` or `<Plugin>FindOrOpen<Object>`. A flag that says whether a library started is `<library>Started`. clang-tidy checks these names as `.clang-tidy` says, and clang-format formats the code as `.clang-format` says, the same as OpenECS's.
- A relative path that a plugin's function reads starts at the executable's folder; a plugin reads its own files by its folder (OpenECS DESIGN 11.3).
- Lua plugins have Lua's standard libraries (OpenECS DESIGN 9.6). Files and folders are fs's (10), from Lua and C alike: the standard plugins read, write, move, copy and remove them with fs, never with `io` or `os`, so a folder is removed with all in it and every system behaves the same.
- An object that a plugin gives is a handle (OpenECS DESIGN 10.6): Lua's garbage collector frees it when no one uses it. A plugin whose objects hold much memory, such as images, sounds, models and grids, also has a `free` function, which frees one at once and makes its handles invalid.
- Names follow OpenECS DESIGN 9.9: a plugin declares by local names, and colours are texts in Lua and `ECSColor` in C (OpenECS DESIGN 5.2).
- A function that opens a panel, which a key after the prefix runs, has a description whose first line, which the keys' list shows, is "Open" and the panel's title: "Open Settings", "Open History". Every panel type is in the title bar's menu Panel, under std and its `category` (OpenECS DESIGN 4.1, 6.8), so a plugin adds no entry for it. The standard plugins' categories are Project, for what works on the tool's folder: Files, Git and Viewer; Tool, for the tool itself: Settings, Keys, Plugins, Panels and Launcher; Debug, for what shows how it runs: Console, History and Profiler; and Layout: Spacer. The description's later lines hold only `@param` and `@return` (OpenECS DESIGN 10.1), so what it does beyond that, such as focusing the panel that is open, is written in this file.
- A panel type's callbacks name the panel's state `state`. In Lua, it is their first parameter: `draw = function(state, surface)`. In C, the parameter is `void *data`, and the typed state made from it is `state`: `Lights *state = data;`. A callback that does not read the state keeps `void *state`.

### 1.4 How panels draw

- A panel draws on the CPU, into its pixels surface (OpenECS DESIGN 5.1): 32-bit ARGB pixels with premultiplied alpha. The core then uploads the surface to a texture and shows it with SDL's GPU renderer, with the core's own interface over it (OpenECS DESIGN 5.3).
- draw (2) is the one plugin that writes those pixels: shapes, images and text. textgrid (4) and ui (5) draw through draw, so a font or a way of blending is in one place.
- A panel that draws on the GPU instead has a GPU surface (OpenECS DESIGN 5.4), and gpu (15) draws into it, with the functions draw has for pixels. ui puts its panels on the GPU by default (5).
