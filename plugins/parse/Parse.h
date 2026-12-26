#pragma once

// What the C files of the parse standard plugin share (DESIGN 17): building texts, failing a call, and keeping the text that a write gives until the
// plugin's next call.

#include "OpenECS.h"
#include "Common.h"

#pragma region Declarations

/// @brief How deep lists and tables may nest in what parse reads and writes; deeper data fails, so the plugin's recursion cannot overflow the stack.
#define PARSE_MAX_DEPTH 512

/// @brief The room for the plain text of a number, with the zero at its end.
#define PARSE_NUMBER_SIZE 32

/// @brief Fails a call with ECS_Fail, and gives why, which stays valid until the next failure on the thread.
OPENECS_PRINTF(1, 2)
const char *ParseFail(const char *format, ...);

/// @brief Gives the plugin, for ECS_Check.
ECSPlugin ParseGetPlugin(void);

/// @brief Keeps a text that a write built, until the next write, and gives it, with a zero at its end.
/// @param text An stb_ds array of the text's characters, which is nullptr then, as the plugin owns it.
const char *ParseKeepText(char **text);

/// @brief Adds characters to an stb_ds array of characters.
void ParseAddText(char **text, const char *add, usz length);

/// @brief Adds a text that ends with a zero, without the zero.
void ParseAddString(char **text, const char *add);

/// @brief Adds a formatted text.
OPENECS_PRINTF(2, 3)
void ParseAddFormat(char **text, const char *format, ...);

/// @brief Writes a number in the shortest form that reads back as the same number; it always has a '.' or an exponent, so it reads back as a number and not an integer.
/// @return The number's text.
const char *ParseWriteNumber(char text[PARSE_NUMBER_SIZE], f64 number);

/// @brief Gives the names of a table's named fields, sorted, so the same table always writes the same text.
/// @return An stb_ds array, which the caller frees with arrfree, or nullptr if the table has no named field.
const char **ParseSortFields(const ECSValue *table);

/// @brief Finds a character in a part of a text.
/// @return Where it is first, or nullptr if the part does not hold it.
const char *ParseFind(const char *text, usz length, char character);

/// @brief Tells whether a text holds a zero byte, which only a buffer can hold.
bool ParseHasZero(const char *text, usz length);

/// @brief Makes a value a string, or a buffer if the text holds a zero byte.
SHUResult ParseSetText(ECSValue *value, const char *text, usz length);

/// @brief Gives a value's text: a string's, or a buffer's bytes.
/// @return The text, or nullptr if the value is neither.
const char *ParseGetText(const ECSValue *value, usz *retLength);

/// @brief Gives the plain text of a text, a number or a boolean, as INI, .env, CSV and XML write them: a number in the shortest form, and a boolean as true or false.
/// @param number Takes a number's text.
/// @return The text, which stays as long as the value and number do, or nullptr if the value is none of them.
const char *ParseGetPlain(const ECSValue *value, char number[PARSE_NUMBER_SIZE], usz *retLength);

void ParseReadJson(SHUSlice text, ECSValue *retData, const char **retError);
const char *ParseWriteJson(const ECSValue *data, bool pretty, const char **retError);
void ParseReadToml(SHUSlice text, ECSValue *retData, const char **retError);
const char *ParseWriteToml(const ECSValue *data, const char **retError);
void ParseReadIni(SHUSlice text, ECSValue *retData, const char **retError);
const char *ParseWriteIni(const ECSValue *data, const char **retError);
void ParseReadEnv(SHUSlice text, ECSValue *retData, const char **retError);
const char *ParseWriteEnv(const ECSValue *data, const char **retError);
void ParseReadCsv(SHUSlice text, const char *separator, ECSValue *retData, const char **retError);
const char *ParseWriteCsv(const ECSValue *rows, const char *separator, const char **retError);
void ParseReadXml(SHUSlice text, ECSValue *retData, const char **retError);
const char *ParseWriteXml(const ECSValue *data, const char **retError);
void ParseReadBase64(const char *text, ECSValue *retBytes, const char **retError);
const char *ParseWriteBase64(SHUSlice bytes);

#pragma endregion Declarations
