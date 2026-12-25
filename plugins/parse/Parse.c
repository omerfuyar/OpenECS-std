// The parse standard plugin: reads JSON, TOML, INI, .env, CSV and XML texts into values, which are Lua tables in Lua, and writes values back into them; and base64,
// which holds bytes in a text (DESIGN 17).
// yyjson reads and writes JSON, and tomlc17 reads TOML; both are compiled into this plugin (DESIGN 1). The other formats are read and written here.
// A function that fails gives nothing and why, through ECS_Fail; the text that a write gives is kept until the plugin's next call.

#include "Parse.h"

#include "SDL3/SDL.h"
#include "tomlc17.h"

#define STB_DS_IMPLEMENTATION
#include "stbSDL3.h"

#pragma region Source Only

static struct
{
    ECSPlugin plugin;
    char *text; // stb_ds array: what the last write gave, with a zero at its end
} PARSE = {0};

/// @brief Compares two field names, for SDL_qsort.
static int SDLCALL ParseCompareNames(const void *first, const void *second)
{
    return SDL_strcmp(*(const char *const *)first, *(const char *const *)second);
}

/// @brief Frees what the plugin keeps; the Destroy function of the plugin.
static void ParseFree(void *data)
{
    (void)data;
    arrfree(PARSE.text);
    SDL_zero(PARSE);
}

/// @brief Registers a kind of file that the plugin reads with fs, so tools such as a files panel and a viewer know its files (OpenECS-std DESIGN 10).
/// @param fields The kind's texts, each its field's name and its text, such as {"name", "image"}.
/// @param extensions The endings of its files, in lower case and without the dot.
static SHUResult ParseRegisterKind(ECSPlugin plugin, const char *const (*fields)[2], usz fieldCount, const char *const *extensions, usz extensionCount)
{
    void (*RegisterKind)(const ECSValue *kind, void (*open)(const char *path), bool (*make)(const char *path, const char **retError)) = nullptr;
    SHU_ReturnResult(ECSService_GetFunction(plugin, (ECSFunction *)&RegisterKind, "fs.registerKind",
                                            "void(value<fs.Kind> kind, keep fn<void(string path)> open, keep fn<bool(string path, out string error)> make)"));
    ECSValue *kind = nullptr;
    SHU_ReturnResult(ECSValue_Create(&kind));
    SHUResult result = SHUResult_Ok;

    for (usz i = 0; !result && i < fieldCount; i++)
    {
        ECSValue *field = nullptr;
        result = ECSValue_SetTableField(kind, fields[i][0], &field);
        result = result ? result : ECSValue_SetString(field, fields[i][1]);
    }

    ECSValue *list = nullptr;
    result = result ? result : ECSValue_SetTableField(kind, "extensions", &list);

    for (usz i = 0; !result && i < extensionCount; i++)
    {
        ECSValue *item = nullptr;
        result = ECSValue_AddListItem(list, &item);
        result = result ? result : ECSValue_SetString(item, extensions[i]);
    }

    // a kind that is not valid is a misuse, which fails the plugin's Init
    if (!result)
    {
        RegisterKind(kind, nullptr, nullptr);
    }

    ECSValue_Destroy(&kind);
    return result;
}

#pragma endregion Source Only

const char *ParseFail(const char *format, ...)
{
    va_list arguments;
    va_start(arguments, format);
    char *message = nullptr;
    bool formatted = SDL_vasprintf(&message, format, arguments) >= 0;
    va_end(arguments);

    // a failure always says why, even when there was no memory for the reason
    const char *error = nullptr;
    ECS_Fail(PARSE.plugin, &error, "%s", formatted ? message : "out of memory");
    SDL_free(message);
    return error;
}

ECSPlugin ParseGetPlugin(void)
{
    return PARSE.plugin;
}

const char *ParseKeepText(char **text)
{
    arrput(*text, '\0');
    arrfree(PARSE.text);
    PARSE.text = *text;
    *text = nullptr;
    return PARSE.text;
}

void ParseAddText(char **text, const char *add, usz length)
{
    if (length > 0)
    {
        SDL_memcpy(arraddnptr(*text, length), add, length);
    }
}

void ParseAddString(char **text, const char *add)
{
    ParseAddText(text, add, SDL_strlen(add));
}

void ParseAddFormat(char **text, const char *format, ...)
{
    char *formatted = nullptr;
    va_list arguments;
    va_start(arguments, format);
    int length = SDL_vasprintf(&formatted, format, arguments);
    va_end(arguments);

    if (length > 0)
    {
        ParseAddText(text, formatted, (usz)length);
    }

    SDL_free(formatted);
}

const char *ParseWriteNumber(char text[PARSE_NUMBER_SIZE], f64 number)
{
    // the fewest digits that read back as the same number
    for (int precision = 1; precision <= 17; precision++)
    {
        SDL_snprintf(text, PARSE_NUMBER_SIZE, "%.*g", precision, number);

        if (SDL_strtod(text, nullptr) == number)
        {
            break;
        }
    }

    if (SDL_strpbrk(text, ".eEn") == nullptr)
    {
        SDL_strlcat(text, ".0", PARSE_NUMBER_SIZE);
    }

    return text;
}

const char **ParseSortFields(const ECSValue *table)
{
    const char **names = nullptr;

    for (usz i = 0; i < ECSValue_GetTableFieldCount(table); i++)
    {
        const char *name = nullptr;
        ECSValue_GetTableFieldAt(table, i, &name);
        arrput(names, name);
    }

    if (names != nullptr)
    {
        SDL_qsort((void *)names, arrlenu(names), sizeof(*names), ParseCompareNames);
    }

    return names;
}

const char *ParseFind(const char *text, usz length, char character)
{
    for (usz i = 0; i < length; i++)
    {
        if (text[i] == character)
        {
            return &text[i];
        }
    }

    return nullptr;
}

bool ParseHasZero(const char *text, usz length)
{
    return ParseFind(text, length, '\0') != nullptr;
}

SHUResult ParseSetText(ECSValue *value, const char *text, usz length)
{
    if (ParseHasZero(text, length))
    {
        return ECSValue_SetBuffer(value, (SHUSliceView){text, length});
    }

    // a string ends with a zero; most texts are short enough for one on the stack
    char small[256];
    char *copy = length < sizeof(small) ? small : SDL_malloc(length + 1);

    if (copy == nullptr)
    {
        return SHUResult_ErrAllocation;
    }

    SDL_memcpy(copy, text, length);
    copy[length] = '\0';
    SHUResult result = ECSValue_SetString(value, copy);

    if (copy != small)
    {
        SDL_free(copy);
    }

    return result;
}

const char *ParseGetText(const ECSValue *value, usz *retLength)
{
    switch (ECSValue_GetType(value))
    {
    case ECSValueType_String:
    {
        const char *text = ECSValue_GetString(value, "");
        *retLength = SDL_strlen(text);
        return text;
    }
    case ECSValueType_Buffer:
    {
        SHUSlice buffer = ECSValue_GetBuffer(value, cs(nullptr, 0));
        *retLength = buffer.size;
        return buffer.data;
    }
    default:
        *retLength = 0;
        return nullptr;
    }
}

const char *ParseGetPlain(const ECSValue *value, char number[PARSE_NUMBER_SIZE], usz *retLength)
{
    const char *text = nullptr;

    switch (ECSValue_GetType(value))
    {
    case ECSValueType_Bool:
        text = ECSValue_GetBool(value, false) ? "true" : "false";
        break;
    case ECSValueType_Integer:
        SDL_snprintf(number, PARSE_NUMBER_SIZE, "%" SDL_PRIs64, ECSValue_GetInteger(value, 0));
        text = number;
        break;
    case ECSValueType_Number:
        text = ParseWriteNumber(number, ECSValue_GetNumber(value, 0.0));
        break;
    default:
        return ParseGetText(value, retLength);
    }

    *retLength = SDL_strlen(text);
    return text;
}

SHUResult ECSPlugin_Init(ECSPlugin plugin)
{
    const ECSPluginDesc desc = {.Destroy = ParseFree};
    SHU_ReturnResult(ECSPlugin_Register(plugin, &desc));
    PARSE.plugin = plugin;

    const char *const kind[][2] = {{"name", "parse"}, {"label", "Data"}, {"icon", "fileData"}, {"view", "text"}};
    const char *const extensions[] = {"csv", "toml", "ini", "env", "xml"};
    SHU_ReturnResult(ParseRegisterKind(plugin, kind, SDL_arraysize(kind), extensions, SDL_arraysize(extensions)));

    // tomlc17 takes SDL's allocator, as the plugin's other libraries do (DESIGN 1.3)
    toml_option_t option = toml_default_option();
    option.check_utf8 = true;
    option.mem_realloc = SDL_realloc;
    option.mem_free = SDL_free;
    toml_set_option(option);

    const struct
    {
        const char *name;
        ECSFunction function;
        const char *signature;
        const char *description;
    } functions[] = {
        {"json.read", (ECSFunction)ParseReadJson, "void(buffer text, out value<any> data, out string error)",
         "Read a JSON text: objects become tables of named fields, arrays lists, and null nil; comments and trailing commas are allowed\n"
         "@param text The JSON text\n"
         "@param data What the text holds; nothing if it cannot be read\n"
         "@param error Why the text cannot be read, with its line and column; nothing if it can"},
        {"json.write", (ECSFunction)ParseWriteJson, "string(value data, bool pretty, out string error)",
         "Write a value as a JSON text: a table of named fields as an object, with its names sorted, and a list as an array\n"
         "@param data The value; a table is either a list or named fields, and an empty table is written as {}\n"
         "@param pretty True to write each item on a line of its own, indented by four spaces\n"
         "@param error Why the value cannot be written, such as a handle or an infinite number in it; nothing if it can\n"
         "@return The text, kept until the plugin's next write; nothing if the value cannot be written"},
        {"toml.read", (ECSFunction)ParseReadToml, "void(buffer text, out value<table?> data, out string error)",
         "Read a TOML text into a table: tables become tables of named fields, and arrays lists; dates and times become texts, as TOML writes them\n"
         "@param text The TOML text\n"
         "@param data What the text holds; nothing if it cannot be read\n"
         "@param error Why the text cannot be read, with its line; nothing if it can"},
        {"toml.write", (ECSFunction)ParseWriteToml, "string(value<table> data, out string error)",
         "Write a table as a TOML text: its values first, then its tables as [sections], with names sorted\n"
         "@param data The table of named fields; its lists hold values of one kind, and a list of tables is written as [[sections]]\n"
         "@param error Why the table cannot be written, such as a handle in it; nothing if it can\n"
         "@return The text, kept until the plugin's next write; nothing if the table cannot be written"},
        {"ini.read", (ECSFunction)ParseReadIni, "void(buffer text, out value<table?> data, out string error)",
         "Read an INI text into a table: each [section] is a table of its keys, and the keys before the first section are fields of the table itself; every value is a text\n"
         "@param text The INI text: key = value lines, and comments on lines that start with ; or #\n"
         "@param data What the text holds; nothing if it cannot be read\n"
         "@param error Why the text cannot be read, with its line; nothing if it can"},
        {"ini.write", (ECSFunction)ParseWriteIni, "string(value<table> data, out string error)",
         "Write a table as an INI text: its texts, numbers and booleans first, then each of its tables as a [section], with names sorted\n"
         "@param data The table of named fields\n"
         "@param error Why the table cannot be written, such as a list or a table inside a section; nothing if it can\n"
         "@return The text, kept until the plugin's next write; nothing if the table cannot be written"},
        {"env.read", (ECSFunction)ParseReadEnv, "void(buffer text, out value<parse.Env?> data, out string error)",
         "Read a .env text into a table of texts: KEY=value lines, which may start with export; values may be in quotes, and # starts a comment\n"
         "@param text The .env text\n"
         "@param data Each key's value, as a text; nothing if the text cannot be read\n"
         "@param error Why the text cannot be read, with its line; nothing if it can"},
        {"env.write", (ECSFunction)ParseWriteEnv, "string(value<table> data, out string error)",
         "Write a table as a .env text: a KEY=value line for each field, with names sorted, and values in double quotes when they need them\n"
         "@param data The table of named fields, each a text, a number or a boolean\n"
         "@param error Why the table cannot be written, such as a key that is not a name; nothing if it can\n"
         "@return The text, kept until the plugin's next write; nothing if the table cannot be written"},
        {"csv.read", (ECSFunction)ParseReadCsv, "void(buffer text, string separator, out value<string[][]?> rows, out string error)",
         "Read a CSV text into a list of rows, each a list of texts; fields may be in double quotes, which hold separators, line breaks and doubled quotes\n"
         "@param text The CSV text\n"
         "@param separator The character between fields; empty for a comma\n"
         "@param rows The rows; nothing if the text cannot be read\n"
         "@param error Why the text cannot be read, with its line; nothing if it can"},
        {"csv.write", (ECSFunction)ParseWriteCsv, "string(value<any[][]> rows, string separator, out string error)",
         "Write a list of rows as a CSV text, each row a list of texts, numbers or booleans; a field goes in double quotes when it holds a separator, a quote or a line break\n"
         "@param rows The rows\n"
         "@param separator The character between fields; empty for a comma\n"
         "@param error Why the rows cannot be written, such as a table in a field; nothing if they can\n"
         "@return The text, each row ending with a line break, kept until the plugin's next write; nothing if the rows cannot be written"},
        {"xml.read", (ECSFunction)ParseReadXml, "void(buffer text, out value<parse.XmlElement?> data, out string error)",
         "Read an XML text into its element, a table of its name, its attributes and its children, which are elements and texts; blank texts are left out\n"
         "@param text The XML text\n"
         "@param data The element; nothing if the text cannot be read\n"
         "@param error Why the text cannot be read, with its line and column; nothing if it can"},
        {"xml.write", (ECSFunction)ParseWriteXml, "string(value<parse.XmlElement> data, out string error)",
         "Write an element as an XML text, after the XML declaration, with attributes sorted by name; children that are all elements go on lines of their own\n"
         "@param data The element: a table of its name, its attributes, each a text, a number or a boolean, and its children, each an element or a text\n"
         "@param error Why the element cannot be written, such as a name that XML cannot hold; nothing if it can\n"
         "@return The text, kept until the plugin's next write; nothing if the element cannot be written"},
        {"base64.read", (ECSFunction)ParseReadBase64, "void(string text, out value<string?> bytes, out string error)",
         "Read the bytes that a base64 text holds, such as an image in a JSON text; the alphabet of URLs, with - and _, is read too\n"
         "@param text The base64 text; its blanks and line breaks are passed over, and the = at its end may be missing\n"
         "@param bytes The bytes; nothing if the text cannot be read\n"
         "@param error Why the text cannot be read, with the character that is wrong; nothing if it can"},
        {"base64.write", (ECSFunction)ParseWriteBase64, "string(buffer bytes)",
         "Write bytes as a base64 text, which any format of texts can hold, on one line and with the = at its end\n"
         "@param bytes The bytes, such as an image file's\n"
         "@return The text, kept until the plugin's next write"},
    };

    for (usz i = 0; i < SDL_arraysize(functions); i++)
    {
        SHU_ReturnResult(ECSService_RegisterFunction(plugin, functions[i].name, functions[i].function, functions[i].signature, functions[i].description));
    }

    return SHUResult_Ok;
}
