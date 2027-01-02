# OpenECS-std

The standard plugins of [OpenECS](https://github.com/omerfuyar/OpenECS):

- **draw:** draws shapes, lines, triangles, images, turned or tinted, and text into other plugins' panels.
- **mixer:** plays sounds, many at once.
- **textgrid:** grids of characters for terminals, consoles, logs and editors, in colours, bold and underlined, with wide characters in two cells, drawn with draw at any size.
- **ui:** user-interface elements with layout, such as buttons, toggles, sliders, number fields, selectors, tabs, dropdowns and lists, with tooltips, which call back on clicks and edits, drawn on the GPU, or into pixels where there is none or the setting `ui.gpu` is off; plugins in C describe them with macros in the manner of Clay's CLAY.
- **image:** reads PNG, JPG, GIF, SVG, Aseprite and other image files, and the frames of animated GIF and Aseprite files, into images that draw draws, reads small ones of them and such frames in the background, and writes PNG, JPG, BMP and TGA files.
- **audio:** reads WAV, MP3, FLAC and Ogg Vorbis files into sounds that mixer plays, whole or as streams while they play.
- **gltf:** reads glTF 2.0 models, and gives their parts and vertex data.
- **net:** TCP connections and servers, TLS connections and servers, and UDP sockets, that never block the program.
- **web:** HTTP and HTTPS requests, and WebSocket connections, that never block the program, over HTTP/2 when the server offers it, with compressed answers.
- **fs:** reads, writes, moves, copies, removes and trashes files and folders, tells what a path is, and watches folders.
- **gpu:** draws into GPU surfaces on the GPU, from Lua or C: shapes, lines, textures and text, with the functions draw has for pixels, and vertex buffers with a plugin's own shaders, which it compiles from GLSL.
- **cglm:** [cglm](https://github.com/recp/cglm)'s vectors, matrices, quaternions, cameras and noise for 3D scenes and shaders: structs with methods and operators in Lua, such as `m1 * m2`, that C plugins pass too.
- **parse:** reads and writes JSON, TOML, INI, .env, CSV and XML texts as Lua tables, and bytes as base64: `parse.json.read(text)`, `parse.toml.write(data)` and so on.
- **compress:** packs and unpacks gzip, zlib, deflate and zstd, and reads, writes and extracts zip archives: `compress.zstd.pack(data, level)`, `compress.zip.list(path)` and so on.
- **process:** runs programs, with their input, output and errors as streams that never block the program, or a whole run that gives the output, and opens files with the programs that the user chose for their endings.
- **gamepad:** game controllers: their buttons, sticks and triggers, read at any time or as events, rumble, and virtual gamepads for tests.
- **hash:** checksums and hashes of data, whole or in parts: CRC-32, MD5, SHA-1, SHA-256, SHA-512 and xxHash's XXH64, XXH3 and XXH128.
- **sqlite:** SQLite databases, in files or in memory: statements with parameters, whose rows are Lua tables.
- **notify:** desktop notifications with buttons, and tray icons with menus, whose clicks come back as events.
- **regex:** regular expressions in UTF-8 text with PCRE2: test, match, find every match, replace and split.
- **markdown:** Markdown read into a tree, or into ui's elements for notes and help panels.
- **syntax:** syntax highlighting of C, Lua, JSON and GLSL with tree-sitter, as ranges or as ui's spans.
- **video:** MPEG-1 video files with their MP2 sound, drawn with draw and played with mixer.
- **settings:** the settings window.
- **launcher:** lists your tools when OpenECS starts without a preset, also those you opened from other folders, the ones used last first, or says how to get a first one, and the folders that OpenECS keeps.
- **panels:** the panel list: every panel type of the tool, by plugin, to open one; and the spacer, `panels.spacer`, a plain panel that fills a place in the layout, such as a split's other side.
- **plugins:** the plugin list: every plugin in the plugin folders, to enable or disable one while the tool runs.
- **keys:** the key list: every key of the tool, by plugin, to change, remove or add one; and the keys that can follow the prefix, shown while the core waits for one.
- **profiler:** where the main thread's time goes: each frame's parts, and each plugin's, panel's and Lua function's share.
- **files:** a folder's files as a tree, to open, make, rename, move and delete them, with undo, which a tool tells how its files open, and which other plugins mark.
- **viewer:** shows a file as what it is, through views: an image, a sound, a text, and the views that other plugins register.
- **console:** a log that plugins add lines to, whose lines that name a file open it in a code editor.
- **history:** undo and redo for any tool: plugins push a record for each change, and a panel lists them.
- **git:** a folder's version control with the git program, as Unity Version Control shows it: its changes as a tree of folders to tick and commit, pulls and pushes, history, branches and conflicts, `.gitignore`, and the repository's remotes, identity, submodules and settings, and marks of the changes in the files panel.
- **mcp:** lets an AI agent use a tool, over the Model Context Protocol: it serves the functions that the tool's plugins offer outside it, and the files that its preset names.

OpenECS ships all std plugins. This repository is a submodule of OpenECS, in its `std/` folder.

## See also

[Testing](https://github.com/omerfuyar/OpenECS#testing) section of OpenECS README.md
