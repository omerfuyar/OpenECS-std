#!/bin/sh
# Formats the plugins' C files with clang-format and checks them with clang-tidy (.clang-format, .clang-tidy), and checks the Lua files with
# the Lua language server when it is installed, for agents before they commit.
# With no files named, it takes the C files of plugins/ and include/ and the Lua files that differ from dev, committed or not.
# Of the files named, it takes only C files and Lua files, so a document named with them is left as it is.
# CLANG_FORMAT names clang-format, as format.sh's does, clang-format if it is not set.
# It prints only the problems, and fails when clang-tidy or the Lua language server finds one.
# It runs in the std/ folder of an OpenECS checkout. clang-tidy reads each file's compile command from the compilation database that shuild writes here in OpenECS's Debug build.
set -u
cd "$(dirname "$0")/../.." || exit 2

if [ $# -eq 0 ]; then
    base=$(git merge-base HEAD origin/dev 2> /dev/null || echo HEAD)
    # shellcheck disable=SC2046
    set -- $({
        git diff --name-only "$base"
        git ls-files --others --exclude-standard
    } | grep -E '(^(plugins|include)/.*\.[ch]$|^.*\.lua$)' | sort -u)
fi

files=
lua=
for file in "$@"; do
    case "$file" in
    *.lua) [ -f "$file" ] && lua="$lua $file" ;;
    *.c | *.h) [ -f "$file" ] && files="$files $file" ;;
    esac
done

failed=0

# LuaLS checks the whole folder with .github/luarc.json, as the check Lua (LuaLS) does, and every problem is printed, since a change to one file
# can break another; its lines name a problem's file first, such as plugins/ui/init.lua:2:11 [Warning] ..., and the lines after show where
if [ -n "$lua" ] && command -v lua-language-server > /dev/null; then
    lua-language-server --check="$PWD" --checklevel=Warning --check_format=pretty --configpath="$PWD/.github/luarc.json" --logpath=../build/luals > ../build/luals.log 2>&1
    if tr '\r' '\n' < ../build/luals.log | sed 's/\x1b\[[0-9;]*m//g' | awk '
        /:[0-9]+:[0-9]+ \[/ { found = 1; show = 1; print; next }
        /^ +[^ ]/ && show { print; next }
        { show = 0 }
        END { exit !found }'; then
        failed=1
    fi
fi

[ -z "$files" ] && exit $failed

# shellcheck disable=SC2086
"${CLANG_FORMAT:-clang-format}" -i $files || exit 2

# shuild writes the compile command of each C file into compile_commands.json; clang has no -fanalyzer, gcc's static analyzer, so clang-tidy reads a copy without it
if [ ! -f compile_commands.json ]; then
    echo "clang-tidy needs the compilation database of OpenECS's Debug build first: in OpenECS, .github/scripts/build.sh D"
    exit 2
fi
mkdir -p ../build/tidy-std
sed 's/"-f\(no-\)\{0,1\}analyzer", //g' compile_commands.json > ../build/tidy-std/compile_commands.json

for file in $files; do
    case "$file" in
    *.c) ;;
    *) continue ;;
    esac

    if ! clang-tidy --quiet -p ../build/tidy-std "$file" > ../build/tidy.log 2>&1; then
        grep -E "(warning|error):" -A3 ../build/tidy.log | grep -v -E "^[0-9]+ warnings? generated"
        failed=1
    fi
done

exit $failed
