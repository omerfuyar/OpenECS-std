# Notes

Notes for agents and the owner that belong in no other document: why the tools are set up as they are. OpenECS's `.agents/notes.md` holds the notes that all the repositories share, its section Agents among them, and OpenECS's `.agents/skills/` the procedures; agents work in OpenECS's `std/` folder, where they apply.

## Tools

- `.github/scripts/check.sh` runs clang-tidy on `compile_commands.json`, which shuild writes here in OpenECS's build, as OpenECS's notes say.
- The check `Debug (Linux)` runs check.sh on every plugin's C file with clang-tidy 23.1.6 from PyPI, pinned, as each version of clang-tidy finds other problems and Ubuntu's is older. Run the same version, `pip install clang-tidy==23.1.6`, so a commit that check.sh passes passes there too. 23 added `bugprone-signed-bitwise`, so a bitwise operator takes unsigned operands, such as `0x80U`, and a byte is cast to `unsigned` first.
- Checks that are off in `.clang-tidy`, besides OpenECS's (its notes say why):
  - `bugprone-suspicious-include`: a plugin includes the C file of a library it compiles in, as `audio` and `net` do.
  - `bugprone-casting-through-void`: inotify gives `fs` its events as bytes.
- The naming checks follow DESIGN.md, section 1.3: functions are PascalCase, such as `MixerFreeEcho`, or `ECSPlugin_Init`.
- TextGrid's table of wide characters is between `clang-format off` and `on`, so it keeps its columns.
- cglm's macros `CGLM_VECTOR_FUNCTIONS` and `CGLM_VECTOR_METHODS` are between `clang-format off` and `on`: clang-format 18, which the check `Format` uses, and later versions lay out a macro that ends with a braced element differently.
