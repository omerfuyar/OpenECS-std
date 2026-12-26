// XML, which the plugin reads and writes itself, as a tree of elements (DESIGN 17).

#include "Parse.h"

#include <ctype.h>
#include <stdarg.h>
#include "stbDS.h"

#pragma region Source Only

/// @brief A text being read, and where.
typedef struct ParseXmlReader
{
    const char *text;
    usz length;
    usz position;
} ParseXmlReader;

/// @brief Fails a read with why, and the line and column of a place in the text; a column counts characters, not bytes.
OPENECS_PRINTF(3, 4)
static const char *ParseXmlFail(const ParseXmlReader *reader, usz position, const char *format, ...)
{
    int line = 1;
    int column = 1;

    for (usz i = 0; i < position && i < reader->length; i++)
    {
        if (reader->text[i] == '\n')
        {
            line++;
            column = 1;
        }
        // a byte that continues a UTF-8 character is not a column of its own
        else if (((u8)reader->text[i] & 0xC0U) != 0x80U)
        {
            column++;
        }
    }

    char *message = nullptr;
    va_list arguments;
    va_start(arguments, format);
    bool formatted = vasprintf(&message, format, arguments) >= 0;
    va_end(arguments);
    const char *error = ParseFail("XML, at line %d, column %d: %s", line, column, formatted ? message : "out of memory");
    free(message);
    return error;
}

static bool ParseXmlAtEnd(const ParseXmlReader *reader)
{
    return reader->position >= reader->length;
}

static char ParseXmlPeek(const ParseXmlReader *reader)
{
    return ParseXmlAtEnd(reader) ? '\0' : reader->text[reader->position];
}

/// @brief Tells whether the text goes on with a word, such as "<!--".
static bool ParseXmlAt(const ParseXmlReader *reader, const char *word)
{
    usz length = strlen(word);
    return reader->length - reader->position >= length && memcmp(reader->text + reader->position, word, length) == 0;
}

static bool ParseXmlIsSpace(char character)
{
    return character == ' ' || character == '\t' || character == '\n' || character == '\r';
}

static void ParseXmlSkipSpaces(ParseXmlReader *reader)
{
    while (!ParseXmlAtEnd(reader) && ParseXmlIsSpace(ParseXmlPeek(reader)))
    {
        reader->position++;
    }
}

/// @brief Tells whether a character may be in a name; letters, '_', ':' and every byte of a character past ASCII may start one too.
static bool ParseXmlIsName(char character, bool first)
{
    bool start = isalpha((u8)character) || character == '_' || character == ':' || (u8)character >= 0x80;
    return start || (!first && (isdigit((u8)character) || character == '-' || character == '.'));
}

/// @brief Passes the text up to the end of a word, such as the "-->" of a comment, and the word.
static bool ParseXmlSkipPast(ParseXmlReader *reader, const char *end, const char *what, const char **retError)
{
    usz start = reader->position;

    while (!ParseXmlAtEnd(reader) && !ParseXmlAt(reader, end))
    {
        reader->position++;
    }

    if (ParseXmlAtEnd(reader))
    {
        *retError = ParseXmlFail(reader, start, "the %s is not closed", what);
        return false;
    }

    reader->position += strlen(end);
    return true;
}

/// @brief Reads a name, as a new text that the caller frees with free.
static char *ParseXmlReadName(ParseXmlReader *reader, const char **retError)
{
    usz start = reader->position;

    while (!ParseXmlAtEnd(reader) && ParseXmlIsName(ParseXmlPeek(reader), reader->position == start))
    {
        reader->position++;
    }

    if (reader->position == start)
    {
        *retError = ParseXmlFail(reader, start, "a name was expected");
        return nullptr;
    }

    char *name = CommonCopyText(reader->text + start, reader->position - start);
    *retError = name == nullptr ? ParseFail("out of memory") : nullptr;
    return name;
}

/// @brief Reads a reference, such as &amp; or &#x41;, and adds the character it stands for.
static bool ParseXmlReadReference(ParseXmlReader *reader, char **text, const char **retError)
{
    usz start = reader->position;
    const char *semicolon = ParseFind(reader->text + start, reader->length - start, ';');

    if (semicolon == nullptr)
    {
        *retError = ParseXmlFail(reader, start, "a reference ends with ;");
        return false;
    }

    const char *name = reader->text + start + 1;
    usz length = (usz)(semicolon - name);
    reader->position = (usz)(semicolon - reader->text) + 1;

    const char *const entities[][2] = {{"lt", "<"}, {"gt", ">"}, {"amp", "&"}, {"apos", "'"}, {"quot", "\""}};

    for (usz i = 0; i < COUNT(entities); i++)
    {
        if (strlen(entities[i][0]) == length && memcmp(name, entities[i][0], length) == 0)
        {
            ParseAddString(text, entities[i][1]);
            return true;
        }
    }

    if (length < 2 || name[0] != '#')
    {
        *retError = ParseXmlFail(reader, start, "&%.*s; is not one of XML's entities", (int)SHUMin(length, (usz)32), name);
        return false;
    }

    // a character's code, in decimal or, after an x, in hexadecimal
    bool hexadecimal = name[1] == 'x';
    u32 code = 0;
    bool valid = length > (hexadecimal ? 2U : 1U);

    for (usz i = hexadecimal ? 2 : 1; i < length && valid; i++)
    {
        int digit = isdigit((u8)name[i]) ? name[i] - '0' : (hexadecimal && isxdigit((u8)name[i]) ? tolower((u8)name[i]) - 'a' + 10 : -1);
        valid = digit >= 0 && code <= 0x10FFFF;
        code = code * (hexadecimal ? 16 : 10) + (u32)digit;
    }

    if (!valid || code == 0 || code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF))
    {
        *retError = ParseXmlFail(reader, start, "&%.*s; is not a character", (int)SHUMin(length, (usz)32), name);
        return false;
    }

    char bytes[4] = {0};
    ParseAddText(text, bytes, (usz)(CommonWriteUtf8(bytes, code) - bytes));
    return true;
}

/// @brief Takes the next character of a text or a value into it: a line break of Windows, \r\n, or a lone \r is \n, and a value's line breaks and tabs are blanks.
static void ParseXmlTakeCharacter(ParseXmlReader *reader, char **text, bool value)
{
    char character = reader->text[reader->position++];

    if (character == '\r')
    {
        reader->position += ParseXmlPeek(reader) == '\n' ? 1 : 0;
        character = '\n';
    }

    arrput(*text, value && ParseXmlIsSpace(character) ? ' ' : character);
}

/// @brief Reads what follows an attribute's name: its =, and its value in quotes.
static bool ParseXmlReadValue(ParseXmlReader *reader, char **retValue, const char **retError)
{
    ParseXmlSkipSpaces(reader);

    if (ParseXmlPeek(reader) != '=')
    {
        *retError = ParseXmlFail(reader, reader->position, "= follows the attribute's name");
        return false;
    }

    reader->position++;
    ParseXmlSkipSpaces(reader);
    char quote = ParseXmlPeek(reader);

    if (quote != '"' && quote != '\'')
    {
        *retError = ParseXmlFail(reader, reader->position, "an attribute's value is in quotes");
        return false;
    }

    usz opening = reader->position++;
    bool read = true;

    while (read && ParseXmlPeek(reader) != quote)
    {
        if (ParseXmlAtEnd(reader) || ParseXmlPeek(reader) == '<')
        {
            *retError = ParseXmlFail(reader, opening, ParseXmlAtEnd(reader) ? "the value's quote is not closed" : "an attribute's value cannot hold <");
            read = false;
        }
        else if (ParseXmlPeek(reader) == '&')
        {
            read = ParseXmlReadReference(reader, retValue, retError);
        }
        else
        {
            ParseXmlTakeCharacter(reader, retValue, true);
        }
    }

    reader->position++;
    return read;
}

/// @brief Reads an attribute into its element's table of attributes.
static bool ParseXmlReadAttribute(ParseXmlReader *reader, ECSValue *attributes, const char **retError)
{
    usz start = reader->position;
    char *name = ParseXmlReadName(reader, retError);

    if (name == nullptr)
    {
        return false;
    }

    char *value = nullptr;
    bool read = ECSValue_GetTableField(attributes, name) == nullptr;
    *retError = read ? nullptr : ParseXmlFail(reader, start, "the attribute '%s' comes twice", name);
    read = read && ParseXmlReadValue(reader, &value, retError);
    ECSValue *field = nullptr;

    if (read && (ECSValue_SetTableField(attributes, name, &field) != SHUResult_Ok || ParseSetText(field, value, arrlenu(value)) != SHUResult_Ok))
    {
        *retError = ParseFail("out of memory");
        read = false;
    }

    free(name);
    arrfree(value);
    return read;
}

/// @brief Reads an element's attributes, up to its > or />.
static bool ParseXmlReadAttributes(ParseXmlReader *reader, ECSValue *attributes, const char **retError)
{
    while (true)
    {
        usz blanks = reader->position;
        ParseXmlSkipSpaces(reader);

        if (ParseXmlPeek(reader) == '>' || ParseXmlAt(reader, "/>"))
        {
            return true;
        }

        if (ParseXmlAtEnd(reader) || reader->position == blanks)
        {
            *retError = ParseXmlFail(reader, reader->position, ParseXmlAtEnd(reader) ? "the tag is not closed" : "a blank goes between attributes");
            return false;
        }

        if (!ParseXmlReadAttribute(reader, attributes, retError))
        {
            return false;
        }
    }
}

/// @brief Adds a run of text to an element's children, unless it is only blanks; a CDATA section always counts.
static bool ParseXmlAddText(ECSValue *children, char **text, bool kept, const char **retError)
{
    for (usz i = 0; i < arrlenu(*text) && !kept; i++)
    {
        kept = !ParseXmlIsSpace((*text)[i]);
    }

    ECSValue *item = nullptr;

    if (kept && (ECSValue_AddListItem(children, &item) != SHUResult_Ok || ParseSetText(item, *text, arrlenu(*text)) != SHUResult_Ok))
    {
        *retError = ParseFail("out of memory");
        return false;
    }

    arrsetlen(*text, 0);
    return true;
}

static bool ParseXmlReadElement(ParseXmlReader *reader, ECSValue *element, usz depth, const char **retError);

/// @brief Reads the end tag of an element, from its <, which names the element, and may have blanks before its >.
static bool ParseXmlReadEndTag(ParseXmlReader *reader, const char *name, const char **retError)
{
    usz closing = reader->position;
    reader->position += 2;
    char *end = ParseXmlReadName(reader, retError);
    ParseXmlSkipSpaces(reader);
    bool read = end != nullptr && strcmp(end, name) == 0 && ParseXmlPeek(reader) == '>';

    if (!read && end != nullptr)
    {
        *retError = strcmp(end, name) != 0 ? ParseXmlFail(reader, closing, "</%s> closes <%s>", end, name) : ParseXmlFail(reader, reader->position, "> ends the end tag");
    }

    reader->position++;
    free(end);
    return read;
}

/// @brief Reads what an element holds, up to and with its end tag: elements and runs of text, which references and CDATA sections are part of.
static bool ParseXmlReadContent(ParseXmlReader *reader, const char *name, usz start, ECSValue *children, usz depth, const char **retError)
{
    char *text = nullptr;
    bool cdata = false;
    bool read = true;

    while (read)
    {
        if (ParseXmlAtEnd(reader))
        {
            *retError = ParseXmlFail(reader, start, "the element '%s' is not closed", name);
            read = false;
        }
        else if (ParseXmlAt(reader, "<!--"))
        {
            read = ParseXmlSkipPast(reader, "-->", "comment", retError);
        }
        else if (ParseXmlAt(reader, "<?"))
        {
            read = ParseXmlSkipPast(reader, "?>", "processing instruction", retError);
        }
        else if (ParseXmlAt(reader, "<![CDATA["))
        {
            usz opening = reader->position;
            read = ParseXmlSkipPast(reader, "]]>", "CDATA section", retError);
            ParseAddText(&text, reader->text + opening + 9, read ? reader->position - opening - 12 : 0);
            cdata = true;
        }
        else if (ParseXmlAt(reader, "</"))
        {
            break;
        }
        else if (ParseXmlPeek(reader) == '<')
        {
            ECSValue *child = nullptr;
            read = ParseXmlAddText(children, &text, cdata, retError);
            cdata = false;
            read = read && ECSValue_AddListItem(children, &child) == SHUResult_Ok;
            *retError = read || *retError != nullptr ? *retError : ParseFail("out of memory");
            read = read && ParseXmlReadElement(reader, child, depth + 1, retError);
        }
        else if (ParseXmlPeek(reader) == '&')
        {
            read = ParseXmlReadReference(reader, &text, retError);
        }
        else
        {
            ParseXmlTakeCharacter(reader, &text, false);
        }
    }

    read = read && ParseXmlAddText(children, &text, cdata, retError);
    arrfree(text);

    return read && ParseXmlReadEndTag(reader, name, retError);
}

/// @brief Reads an element, from its <: its name, its attributes and its children.
/// @param depth How many elements hold it.
static bool ParseXmlReadElement(ParseXmlReader *reader, ECSValue *element, usz depth, const char **retError)
{
    usz start = reader->position;

    if (depth > PARSE_MAX_DEPTH)
    {
        *retError = ParseXmlFail(reader, start, "elements nest deeper than %d", PARSE_MAX_DEPTH);
        return false;
    }

    reader->position++;
    char *name = ParseXmlReadName(reader, retError);

    if (name == nullptr)
    {
        return false;
    }

    ECSValue *field = nullptr;
    ECSValue *attributes = nullptr;
    ECSValue *children = nullptr;
    ECSValue_SetTable(element);
    bool read = ECSValue_SetTableField(element, "name", &field) == SHUResult_Ok && ECSValue_SetString(field, name) == SHUResult_Ok &&
                ECSValue_SetTableField(element, "attributes", &attributes) == SHUResult_Ok && ECSValue_SetTableField(element, "children", &children) == SHUResult_Ok;

    if (!read)
    {
        *retError = ParseFail("out of memory");
    }
    else
    {
        ECSValue_SetTable(attributes);
        ECSValue_SetTable(children);
        read = ParseXmlReadAttributes(reader, attributes, retError);
    }

    // an empty element ends with />
    if (read && ParseXmlAt(reader, "/>"))
    {
        reader->position += 2;
    }
    else if (read)
    {
        reader->position++;
        read = ParseXmlReadContent(reader, name, start, children, depth, retError);
    }

    free(name);
    return read;
}

/// @brief Passes blanks, comments, processing instructions such as the XML declaration, and, before the root element, a document type declaration.
static bool ParseXmlSkipOthers(ParseXmlReader *reader, bool prolog, const char **retError)
{
    bool read = true;

    while (read)
    {
        ParseXmlSkipSpaces(reader);

        if (ParseXmlAt(reader, "<!--"))
        {
            read = ParseXmlSkipPast(reader, "-->", "comment", retError);
        }
        else if (ParseXmlAt(reader, "<?"))
        {
            read = ParseXmlSkipPast(reader, "?>", "processing instruction", retError);
        }
        else if (prolog && ParseXmlAt(reader, "<!DOCTYPE"))
        {
            // its declarations, in [ ], may hold >
            usz start = reader->position;
            int brackets = 0;

            while (!ParseXmlAtEnd(reader) && (ParseXmlPeek(reader) != '>' || brackets > 0))
            {
                brackets += ParseXmlPeek(reader) == '[' ? 1 : (ParseXmlPeek(reader) == ']' ? -1 : 0);
                reader->position++;
            }

            read = !ParseXmlAtEnd(reader);
            *retError = read ? nullptr : ParseXmlFail(reader, start, "the document type declaration is not closed");
            reader->position++;
        }
        else
        {
            return true;
        }
    }

    return false;
}

/// @brief Tells whether a text is a name that XML can hold.
static bool ParseXmlIsValidName(const char *name)
{
    bool valid = name != nullptr && name[0] != '\0';

    for (usz i = 0; valid && name[i] != '\0'; i++)
    {
        valid = ParseXmlIsName(name[i], i == 0);
    }

    return valid;
}

/// @brief Adds a text with the characters that XML reads otherwise as references: in a value, its quotes and the blanks that a read turns into spaces too.
static bool ParseXmlAddEscaped(char **text, const char *add, usz length, bool value)
{
    for (usz i = 0; i < length; i++)
    {
        switch (add[i])
        {
        case '\0':
            return false;
        case '&':
            ParseAddString(text, "&amp;");
            break;
        case '<':
            ParseAddString(text, "&lt;");
            break;
        case '>':
            ParseAddString(text, value ? ">" : "&gt;");
            break;
        case '"':
            ParseAddString(text, value ? "&quot;" : "\"");
            break;
        case '\r':
            ParseAddString(text, "&#13;");
            break;
        case '\n':
            ParseAddString(text, value ? "&#10;" : "\n");
            break;
        case '\t':
            ParseAddString(text, value ? "&#9;" : "\t");
            break;
        default:
            ParseAddText(text, &add[i], 1);
            break;
        }
    }

    return true;
}

/// @brief Adds a text, a number or a boolean, escaped.
/// @return false if the value is none of them, or holds a zero byte.
static bool ParseXmlAddPlain(char **text, const ECSValue *value, bool attribute)
{
    char number[PARSE_NUMBER_SIZE];
    usz length = 0;
    const char *plain = ParseGetPlain(value, number, &length);
    return plain != nullptr && ParseXmlAddEscaped(text, plain, length, attribute);
}

static void ParseXmlAddIndent(char **text, usz depth)
{
    ParseAddString(text, "\n");

    for (usz i = 0; i < depth; i++)
    {
        ParseAddString(text, "    ");
    }
}

/// @brief Adds an element: its tag, with its attributes sorted by name, and its children. Children that are all elements go on lines of their own, indented by
/// four spaces; with a text among them, they are written as they are, since the blanks would be part of the text.
/// @param depth How many elements hold it.
static bool ParseXmlWriteElement(char **text, const ECSValue *element, usz depth, const char **retError)
{
    if (depth > PARSE_MAX_DEPTH)
    {
        *retError = ParseFail("XML: elements nest deeper than %d", PARSE_MAX_DEPTH);
        return false;
    }

    const char *name = ECSValue_GetString(ECSValue_GetTableField(element, "name"), nullptr);
    const ECSValue *attributes = ECSValue_GetTableField(element, "attributes");
    const ECSValue *children = ECSValue_GetTableField(element, "children");

    if (name == nullptr)
    {
        *retError = ParseFail("XML: an element is a table with a name");
        return false;
    }

    if (!ParseXmlIsValidName(name))
    {
        *retError = ParseFail("XML cannot hold the name '%s'", name);
        return false;
    }

    ParseAddFormat(text, "<%s", name);
    const char **names = ParseSortFields(attributes);
    bool written = ECSValue_GetListCount(attributes) == 0;
    *retError = written ? nullptr : ParseFail("XML: the attributes of <%s> are a table of named fields", name);

    for (usz i = 0; i < arrlenu(names) && written; i++)
    {
        written = ParseXmlIsValidName(names[i]);
        ParseAddFormat(text, " %s=\"", names[i]);
        written = written && ParseXmlAddPlain(text, ECSValue_GetTableField(attributes, names[i]), true);
        ParseAddString(text, "\"");
        *retError = written ? nullptr : ParseFail("XML cannot hold the attribute '%s' of <%s>: its name is a name, and its value a text, a number or a boolean, without a zero byte", names[i], name);
    }

    arrfree(names);
    usz count = ECSValue_GetListCount(children);
    bool elements = true;

    for (usz i = 0; i < count; i++)
    {
        elements = elements && ECSValue_GetType(ECSValue_GetListItem(children, i)) == ECSValueType_Table;
    }

    ParseAddString(text, count == 0 ? "/>" : ">");

    for (usz i = 0; i < count && written; i++)
    {
        const ECSValue *child = ECSValue_GetListItem(children, i);

        if (elements)
        {
            ParseXmlAddIndent(text, depth + 1);
        }

        if (ECSValue_GetType(child) == ECSValueType_Table)
        {
            written = ParseXmlWriteElement(text, child, depth + 1, retError);
        }
        else
        {
            written = ParseXmlAddPlain(text, child, false);
            *retError = written ? nullptr : ParseFail("XML cannot hold a child of <%s>: a child is an element, or a text, a number or a boolean, without a zero byte", name);
        }
    }

    if (elements && count > 0)
    {
        ParseXmlAddIndent(text, depth);
    }

    if (count > 0)
    {
        ParseAddFormat(text, "</%s>", name);
    }

    return written;
}

#pragma endregion Source Only

void ParseReadXml(SHUSlice text, ECSValue *retData, const char **retError)
{
    *retError = nullptr;
    ParseXmlReader reader = {.text = text.data, .length = text.size};

    // a byte order mark of UTF-8 may start the text
    if (ParseXmlAt(&reader, "\xEF\xBB\xBF"))
    {
        reader.position = 3;
    }

    bool read = ParseXmlSkipOthers(&reader, true, retError);

    if (read && ParseXmlPeek(&reader) != '<')
    {
        *retError = ParseXmlFail(&reader, reader.position, ParseXmlAtEnd(&reader) ? "the text has no element" : "only blanks, comments and declarations go before the element");
        read = false;
    }

    read = read && ParseXmlReadElement(&reader, retData, 0, retError) && ParseXmlSkipOthers(&reader, false, retError);

    if (read && !ParseXmlAtEnd(&reader))
    {
        *retError = ParseXmlFail(&reader, reader.position, "only blanks, comments and processing instructions go after the element");
        read = false;
    }

    if (!read)
    {
        ECSValue_SetNil(retData);
    }
}

const char *ParseWriteXml(const ECSValue *data, const char **retError)
{
    *retError = nullptr;
    char *text = nullptr;
    ParseAddString(&text, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");

    if (!ParseXmlWriteElement(&text, data, 0, retError))
    {
        arrfree(text);
        return nullptr;
    }

    ParseAddString(&text, "\n");
    return ParseKeepText(&text);
}
