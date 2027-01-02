// ui in C. Each draw describes the elements in an immediate style, with macros in the manner of Clay's CLAY, and ui builds them with the same element
// functions as for Lua (DESIGN 5). A container's block holds its children:
//
//     UI_SHOW(&ui, panel, surface)
//     {
//         UI_COLUMN(.style = &ui.styles.view)
//         {
//             UI_TEXT("Hello", .style = &ui.styles.title);
//
//             if (UI_BUTTON("Click me"))
//             {
//                 clicks++;
//             }
//
//             UI_TOGGLE(&sound, .id = "sound", .label = "Sound");
//         }
//     }
//
// An element with an id keeps what its callback gets, and its macro takes it at the next draw: UI_BUTTON gives whether it was clicked, and UI_TOGGLE
// writes the new state into its bool. Where ui needs an answer at once, or a callback reads more naturally, the props take C functions, as Lua's take
// Lua functions: onDrag, onDragOver, onDrop and onMenu, which get the props' user first. The plugin's Init calls Ui_Init, and the panel's Event gives
// each event to Ui_Event.
// The macros cover every element of Lua's ui, with the same props, so a plugin in C builds the same interface as one in Lua.

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/// @brief grow = UI_FIXED keeps an element from growing where it would by default, as a scroll or a space does.
#define UI_FIXED (-1.0)

/// @brief A number of the props that is 0, such as padding = UI_ZERO; a number left 0 is left to ui.
#define UI_ZERO (-1.0e300)

/// @brief A flag of the props: left to ui, true or false. true and false set it too, as stretch = true does; UI_FALSE says false.
typedef enum UiFlag
{
    UI_UNSET,
    UI_TRUE,
    UI_FALSE,
} UiFlag;

/// @brief How deep containers may be nested.
#define UI_DEPTH 32

/// @brief The most bytes of the ids of the UI_SCOPEs open at once, with their dots; deeper scopes make the description fail.
#define UI_SCOPE_TEXT 256

/// @brief How many panel types Ui_PanelType completes in one C file at most; a file may define another number before it includes ui.h.
#ifndef UI_PANEL_TYPES
#define UI_PANEL_TYPES 16
#endif

/// @brief The number of items of an array.
#define UI__COUNT(array) (sizeof(array) / sizeof((array)[0]))

/// @brief Where dragged data lands on an item of a list, a table or a tree: before it, at its top, or its left in a list with columns, after it or
/// into it; UI_BESIDE beside the items, and on any other element, where Lua's where is nil.
typedef enum UiWhere
{
    UI_BESIDE,
    UI_BEFORE,
    UI_AFTER,
    UI_INTO,
} UiWhere;

/// @brief What onDragOver and onDrop get, as Lua's get it.
typedef struct UiDrop
{
    const ECSValue *item;  // a list's or a table's item, from 1, a tree's node id, a board's block, or another element's id; nullptr beside the items and the blocks
    UiWhere where;         // where on the item it lands, or on an element with dropBeside
    const char *dataType;  // the data's type, one that the panel accepts
    const ECSValue *value; // the dragged value
    f64 x;                 // the place on an element that is not a list, a table or a tree, in layout units; 0 on them
    f64 y;
    const char *why; // onDragOver's, when it refuses: why, which ui shows by the pointer; it must live until the function returns
} UiDrop;

/// @brief A press on an item and a move of the drag threshold give the item, as onDrag does in Lua.
/// @param user The props' user.
/// @param item The item: a list's or a table's number, from 1, or a tree's node id.
/// @param retType The type of the data to drag, which must live until the function returns.
/// @param retValue The value to drag, which the function fills.
/// @return Whether to drag the data, which ui drags as the core's; false drags nothing.
typedef bool (*UiDragFunction)(void *user, const ECSValue *item, const char **retType, ECSValue *retValue);

/// @brief Says whether dragged data may land where it is, at each DragOver and at the drop, as onDragOver does in Lua.
/// @param user The props' user.
/// @param drop What onDrop would get; over an item, a new where gives the item that place, which the mark shows and onDrop gets.
/// @return True to take the landing, false to let the data pass to the next element around with onDrop; with drop->why set, it passes to none, and ui says why by the pointer.
typedef bool (*UiDragOverFunction)(void *user, UiDrop *drop);

/// @brief Data dropped on an element, as onDrop gets it in Lua.
/// @param user The props' user.
/// @param drop What was dropped, and where.
/// @return Nothing.
typedef void (*UiDropFunction)(void *user, const UiDrop *drop);

/// @brief A release of the right button on an element, as onMenu gets it in Lua.
/// @param user The props' user.
/// @param item The item under the pointer; nullptr beside the items, and on an element that is not a list, a table or a tree.
/// @param x The place, in layout units.
/// @param y The place's y.
/// @return Nothing.
typedef void (*UiMenuFunction)(void *user, const ECSValue *item, f64 x, f64 y);

/// @brief A click on a menu's entry, or Return on it.
/// @param user The entry's user.
/// @return Nothing.
typedef void (*UiClickFunction)(void *user);

/// @brief The room of an element that the plugin draws itself with onDraw, in layout units, as ui.Room in Lua: a timeline's time, or a canvas's x, is at
/// x + (time - left) * zoom, and a canvas's y at y + (a - top) * zoom.
typedef struct UiRoom
{
    f64 x;
    f64 y;
    f64 width;
    f64 height;
    f64 left; // what is at its left edge: a timeline's time, in seconds, or a canvas's x
    f64 top;  // a canvas's y at its top edge
    f64 zoom; // layout units for each second of a timeline, or for each unit of a canvas
} UiRoom;

/// @brief Draws an element's room at each show, as onDraw in Lua: with gpu on a GPU surface, and with draw on another.
/// @param user The props' user.
/// @param surface The surface of the panel or popup.
/// @param room The room, which clips what it draws.
/// @return Nothing.
typedef void (*UiDrawFunction)(void *user, ECSSurface *surface, const UiRoom *room);

/// @brief The props of an element, in the manner of ui.Props. A number left 0, a flag left unset or a text left nullptr is left to ui. Each element uses the ones it knows.
typedef struct UiProps UiProps;

/// @brief A rectangle in layout units, such as a scroll's marquee.
typedef struct UiArea
{
    f64 x;
    f64 y;
    f64 width;
    f64 height;
} UiArea;

/// @brief A line across a graph at a value, such as a frame's budget. A list of lines ends with one whose color is nullptr.
typedef struct UiGraphLine
{
    f64 value;
    const char *color;
    const char *label; // a small text at its right end, in its colour, such as "16.7 ms"; nullptr for none
} UiGraphLine;
typedef struct UiSpan UiSpan;
typedef struct UiArrow UiArrow;

struct UiProps
{
    const char *id;                // names the element; an element whose macro takes what it got needs one, and a button's label is its id if it has none
    const UiProps *style;          // a style: the props of its look that it does not give itself, such as &ui.styles.note
    f64 width;                     // a fixed width, in layout units
    f64 height;                    // a fixed height, in layout units
    f64 maxHeight;                 // a scroll, a list, a tree or a table's rows as tall as they are, up to this height, where they scroll, with .grow = UI_FIXED; none if 0
    UiFlag horizontal;             // a scroll that scrolls sideways too: its children are as wide as they need, and what does not fit shows with Shift and the wheel, a sideways swipe, or the bar at the bottom
    f64 grow;                      // a share of the room left along the parent's direction; UI_FIXED for none
    UiFlag stretch;                // takes the parent's whole cross size
    f64 padding;                   // room inside a container's edges
    f64 gap;                       // room between a container's children
    const char *align;             // where a container puts children that do not stretch: "start", "center" or "end"; "end" puts a field's or number's text at its right
    const char *background;        // a colour, such as "#202226", or a theme colour, such as "panel"
    const char *hoverBackground;   // the background while the pointer is over it
    const char *cursor;            // the pointer's shape over it, when it takes the pointer: a name of Lua's ecs.Cursor, such as "resizeX" over a divider; ui's own if nullptr
    const char *border;            // the colour of a line around it
    const char *color;             // the colour of its text
    f64 size;                      // the font size of its text, in layout units, whatever ecs.fontSize is
    f64 textScale;                 // how large its text is beside the interface's, ecs.fontSize, which the user changes: 0.9 for a little smaller, 1.4 for a title; size wins over it
    const char *font;              // a font name of draw, such as "ui" or "mono"
    const char *tooltip;           // a text that shows when the pointer rests on it; a function in braces, such as "{canvas.save}", shows as the key that runs it now (ECSKey_GetText)
    const char *keys;              // the key combination that does what it does, which its tooltip names: such as "Ctrl+S", or a function in braces for the key that runs it now
    const char *const *tooltips;   // a selector's or tabs' tooltips, one for each choice, which shows over that choice; nullptr or "" for tooltip
    const char *const *choiceKeys; // a selector's or tabs' keys, one for each choice, which the choice's tooltip names, in place of keys; nullptr or "" for none
    UiFlag selectable;             // UI_FALSE for a list's child that is not an item, such as a heading
    const char *title;             // a block's title
    const char *slot;              // where it stands in its parent: "heading" at a section's heading's right, "title" at a block's title's right, "start" before a property's label, "end" after its control
    const char *icon;              // a section's icon before its title, as ui's icon names it
    UiFlag fold;                   // UI_FALSE: a section whose heading does not fold, always open
    const char *unit;              // a number's unit, such as "px", dimmed at its right while it is not typed in
    const char *note;              // a property's note, such as a setting's description: a dimmed line under its row, which wraps
    UiFlag wrap;                   // a text or a field that breaks into lines at its width, or a row whose children go on more lines when they do not fit; without it, only a row with a control does, such as a field, once the control has no room
    const char *wrapMark;          // what a text that wraps shows, dimmed, at the start of each line after a break, such as "↪ "; its lines start after it
    i32 maxLines;                  // the most lines a text or a field shows: it wraps, and its last shown line ends with an ellipsis when more follow; a field scrolls while it is edited
    f64 selectTo;                  // how many bytes of a field's text, from the first, are selected once ui.edit or Tab gives it the keys, such as a file's name without its ending
    const char *renaming;          // the id of a tree's node whose name is typed in its row, in a field that gets the keys at once, until UI_RENAMED gives it; nullptr for none
    const char *gutter;            // what a text shows, dimmed, before its first line, such as its line's number; its lines start after it, and a wrapMark stands at its end
    UiFlag vertical;               // a separator up a row; or a slider that stands, with min at its bottom, which Up and Down change
    const char *label;             // a toggle's label
    const char *placeholder;       // the text an empty field, or a dropdown with nothing chosen, shows, dimmed; it names functions in braces for their keys, as a tooltip does
    const char *look;              // a toggle's look: "check" or "switch"
    UiFlag mixed;                  // a toggle for things of which some are on and some are off: a dash in its box, or a switch's knob in the middle; a click turns it on
    const char *anchor;            // a list's edge that keeps it there, "start" or "end", as new items come; elsewhere the item at its top stays in place
    f64 min;                       // a slider's or number's least value; min and max count when they differ
    f64 max;                       // a slider's or number's greatest value, or the top of a graph, its highest bar if 0
    f64 step;                      // what a slider's or number's value is rounded to
    const f64 *level;              // a number from min to max that the user does not set, in a bar beside a slider, such as how loud a channel is now; nullptr for none
    f64 reset;                     // the value that a double click gives a slider, UI_ZERO for 0; none if 0
    UiFlag optional;               // a number that the user may take away: an emptied field gives NAN
    f64 digits;                    // the most digits after the point that a number shows while it is not typed in, without zeros at the end; UI_ZERO for whole numbers
    UiFlag valid;                  // UI_FALSE marks the text of a field, a number or a path as wrong, and keeps Return from giving it
    UiFlag alpha;                  // a colour element whose picker has an alpha bar, and gives "#RRGGBBAA"
    UiFlag asks;                   // a key element that binds the key: one that runs something already is asked about first, in a line under the element's row
    const char *scope;             // where a key element's key works, for asks, as ECSKey_Set takes it: "prefix", a plugin or a panel type; the whole tool if nullptr
    UiFlag smooth;                 // the way between a curve's points that have no blend: smooth with UI_TRUE, else straight
    i32 columns;                   // how many items a list shows beside each other, which share its width; or how many equal parts a curve's lines divide
                                   // its field into across, 4 if 0
    f64 columnWidth;               // how wide an item of a list is that shows as many beside each other as fit, in place of columns
    i32 rows;                      // how many equal parts a curve's lines divide its field into up, 4 if 0
    UiFlag fill;                   // an image as wide as its column's room or widest child, as tall as its shape gives
    UiFlag secret;                 // a field for a secret, such as a password, which shows a dot for each character and copies nothing
    UiFlag disabled;               // dimmed, and takes neither the pointer nor the keys, with every element inside it; its tooltip still shows
    UiFlag fills;                  // grows to fill a property's controls' part, as a field, a number, a path, a dropdown and a slider do; UI_FALSE keeps one of them at its width
    const UiSpan *spans;           // a button's or a section's label as spans, in place of its text, which stays its id: UI_LABEL(...)
    const UiSpan *const *labels;   // a selector's or tabs' choices as labels of spans, one UI_LABEL(...) for each choice, in place of its text; nullptr for a text
    const char *const *colors;     // a graph's colours, one for each number that stacks in a bar, which end with nullptr; one number, in the accent, if nullptr
    const UiGraphLine *lines;      // the lines across a graph at values; nullptr for none
    const char *sort;              // the id of the column a table is sorted by
    UiFlag ascending;              // a table's sort arrow points up
    i32 selected;                  // a list's chosen item, or a gradient's chosen stop, from 1; UI_LIST and UI_GRADIENT set it
    i32 count;                     // a long list's number of items, when it describes only the items that ui's range gives
    i32 first;                     // the number of a long list's first described item, from 1, as ui's range gives it
    bool onClick;                  // a column or row that is clicked like a button, which UI_CLICKED takes, or a list, table or tree that is opened to
                                   // pick one thing, whose items are clicked, with a click, or Return without onOpen; UI_CLICKED_ITEM and
                                   // UI_CLICKED_NODE take it
    bool onOpen;                   // a list, table, tree or board that is worked on, whose items or blocks are opened, with a double click or
                                   // Return; UI_OPENED, UI_OPENED_NODE and UI_OPENED_BLOCK take it; or a panel's dropdown that opens a menu of the
                                   // tool's own in place of its choices, with a click or Return; UI_OPENED_DROPDOWN takes it
    bool onCancel;                 // a field or a number whose every edit ends: UI_SUBMITTED takes a changed text, also when the user leaves it, and
                                   // UI_CANCELLED the end without one, as it takes Escape during the drag of a number, a slider, a curve, a gradient or a
                                   // timeline's mark, whose value the plugin then puts back
    bool onSort;                   // a table whose titles are clicked to sort; UI_SORTED takes the column
    bool onHover;                  // a graph that is read by pointing at its bars, which lights the bar under the pointer; UI_HOVERED takes its number
    const char *dialog;            // a path's file dialog: "openFile", "saveFile" or "openFolder"
    const char *pattern;           // the extensions a path's file dialog shows, such as "ttf;otf"
    const char *location;          // where a path's file dialog starts, a folder or a file; the field's path if nullptr
    const char *results;           // a search's list that shows what matches, which Up and Down choose in while the search has the keys
    const char *folders;           // a dropdown's separator of folders, such as ".": its choices are paths, in the core's menu by folder, or a folder at a time in a popup
    const char *side;              // a pin's side, which its wires leave it to: "out", to the right, or "in", to the left
    const char *shape;             // a pin's shape: "dot" or "triangle"
    f64 grid;                      // a board's grid step, which a drag puts moved blocks on and an arrow moves them by; 16 if 0, none for UI_ZERO
    f64 minZoom;                   // a board's least zoom, 0.25 if 0; or a canvas's, 1 if 0, or the one at which everything shows, if that is less
    f64 maxZoom;                   // a board's greatest zoom, 2 if 0; a timeline's, in layout units for each second, 20000 if 0; or a canvas's, 32 if 0
    f64 fitZoom;                   // the greatest zoom at which a timeline shows its whole length, so a length of a few frames does not fill a wide panel, none if 0; or a canvas everything, 16 if 0
    f64 contentWidth;              // how wide what a canvas shows is, in its own units; its image's width if 0
    f64 contentHeight;             // how high it is; its image's height if 0
    const char *fit;               // "width" for a canvas that shows its whole width at first, and what is too high from its top; everything if nullptr
    f64 length;                    // how long a timeline is, in seconds
    const f64 *at;                 // where something plays on a timeline, in seconds, NAN for nowhere; UI_TIMELINE sets it
    UiDrawFunction onDraw;         // draws a timeline's room, under its ruler and its marks, or a canvas, over its image
    const UiArrow *arrows;         // the arrows between a board's blocks; nullptr for none
    bool onConnect;                // a board on which a drag from a block's edge makes an arrow; UI_CONNECTED takes its two blocks
    UiArea marquee;                // a rectangle painted over a scroll's content, such as a drag's choice of a grid's items, in layout units; none while its width or height is 0
    void *user;                    // what onDrag, onDragOver, onDrop, onMenu and onDraw get first
    UiDragFunction onDrag;         // a list's, a table's or a tree's items are dragged, or another element, such as a pin or a section by its heading, with its id as the item
    UiDragOverFunction onDragOver; // says where dropped data may land; it needs onDrop
    UiDropFunction onDrop;         // data of a type that the panel accepts is dropped on it
    UiFlag dropBeside;             // data dropped on it lands before or after it, by its upper or lower half, as the drop's where says, such as a section that moves among others
    UiMenuFunction onMenu;         // a release of the right button on it, such as to open ECSPanel_OpenMenu there
};

/// @brief ui's own styles, which its views and the first-party views use so they look alike. Ui_Init copies them from ui.styles.
typedef struct UiStyles
{
    UiProps view;    // a view's root: room around it and between its parts, on the panel's colour
    UiProps item;    // a row of a list: room around it and between its parts
    UiProps title;   // a view's title, larger than the text
    UiProps heading; // a heading among items, in the accent
    UiProps note;    // a note, dimmed and a little smaller than the text
    UiProps bar;     // a row of tools along a panel's top, a header of its own controls
    UiProps section; // a section's box: room inside it and between its parts, on the card's colour
} UiStyles;

/// @brief How many texts, such as colours, ui's own styles hold, and how long each may be; the Ui keeps copies of them.
#define UI_STYLE_TEXTS 16
#define UI_STYLE_TEXT 32

/// @brief A column of a table: the id names its cells, and the title shows in the header, the id if it is nullptr; a width of 0 is the widest cell's.
typedef struct UiColumn
{
    const char *id;
    const char *title;
    f64 width;
} UiColumn;

/// @brief A mark of a tree's node: a short label at the end of its row, such as an eye or a lock. A list of marks ends with one whose id is nullptr.
/// on points to whether it is on, which UI_TREE writes when the mark is clicked; a click does not choose the node.
typedef struct UiTreeMark
{
    const char *id;
    const char *label;
    bool *on;
    const char *tooltip; // nullptr for none
    const char *keys;    // the key combination that turns it too, or a function in braces for its key, which its tooltip names; nullptr for none
    const UiSpan *spans; // the label as spans, in place of label, such as UI_LABEL({.icon = "lock"}); nullptr for the label
} UiTreeMark;

/// @brief A node of a tree. A list of nodes ends with one whose id is nullptr. A node whose children are not nullptr has an arrow, even with none,
/// and open points to whether it is open, which UI_TREE writes when the arrow is clicked.
typedef struct UiTreeNode
{
    const char *id;
    const char *label; // the id if it is nullptr
    const struct UiTreeNode *children;
    bool *open;
    const UiTreeMark *marks; // nullptr for none
    const UiSpan *spans;     // the label as spans, in place of label; nullptr for the label
    const char *color;       // the label's colour; nullptr for the text's
    const char *name;        // what its field starts from while the tree's renaming is its id; nullptr for the label
    bool *chosen;            // whether it is chosen in a tree of which several may be, which UI_TREE_MANY writes; nullptr for a node that cannot be
} UiTreeNode;

/// @brief A wire of a board, from a pin to a pin, by their ids. A list of wires ends with one whose from is nullptr.
typedef struct UiWire
{
    const char *from;  // the pin it leaves, usually an output
    const char *to;    // the pin it reaches, usually an input
    const char *color; // nullptr for the colour of the pin it leaves
} UiWire;

/// @brief An arrow of a board, from a block to a block, or to itself, by their ids. A list of arrows ends with one whose id is nullptr. chosen points to
/// whether it is chosen, which UI_BOARD writes from a press, as UI_BLOCK writes a block's.
struct UiArrow
{
    const char *id;
    const char *from;    // the block it leaves
    const char *to;      // the block it reaches
    const char *label;   // the text in its middle; nullptr for none
    const char *color;   // its colour and its label's; "textDim" and "text" if nullptr
    const char *tooltip; // nullptr for none
    bool *chosen;        // nullptr for an arrow that cannot be chosen
};

/// @brief A mark of a timeline: a flag with its label under the ruler, and a line down through the room at its time. A list of marks ends with one whose
/// id is nullptr. UI_TIMELINE writes where a drag puts a mark into its at.
typedef struct UiTimeMark
{
    const char *id;
    f64 at;              // its time, in seconds
    const char *label;   // the id if nullptr
    const char *color;   // "text" if nullptr
    const char *tooltip; // nullptr for none
    bool before;         // its flag stands before its time, as the end of a part's
    bool fixed;          // a drag does not move it
} UiTimeMark;

/// @brief What UI_SHOW describes into. Ui_Init prepares it.
typedef struct Ui
{
    ECSPlugin plugin;
    UiFunctions functions;
    ECSPanel panel;
    ECSPopup popup;               // the popup that Ui_OpenPopup's View describes now, in place of the panel, or nullptr
    ECSValue *root;               // a list that holds the element that UI_SHOW shows
    ECSValue *changed;            // the ids of the elements whose value a macro changed in this UI_SHOW, which UI_CHANGED reads
    ECSValue *selected;           // the ids of the elements in which something was chosen since the last draw, which a macro took in this UI_SHOW, for UI_SELECTED
    ECSValue *submitted;          // the ids of the elements submitted since the last draw, which a macro took in this UI_SHOW, for UI_SUBMITTED
    ECSValue *cancelled;          // the ids of the edits that ended without a value since the last draw, which a macro took in this UI_SHOW, for UI_CANCELLED
    ECSValue *kept;               // copies of what boards took in this UI_SHOW, which their blocks read after other takes
    ECSValue *children[UI_DEPTH]; // the children of each open container, the innermost last
    usz depth;
    char scope[UI_SCOPE_TEXT]; // the ids of the UI_SCOPEs open now, each with a dot after it, which the ids of the props and the states' keys start with
    usz scopeLength;
    i32 caller;                                // the number that ui.dispatcher gave, which names the plugin's callbacks in descriptions
    bool failed;                               // memory ran out, or containers are nested too deeply; nothing shows
    UiStyles styles;                           // ui's own styles, for .style
    char texts[UI_STYLE_TEXTS][UI_STYLE_TEXT]; // the texts of the styles, which they point to
} Ui;

/// @brief The Ui that the current UI_SHOW describes into; the macros use it.
[[maybe_unused]] static Ui *Ui_current = nullptr;

/// @brief An id as ui knows it, after the ids of the UI_SCOPEs open now, as Lua's ui.scope gives it; the id itself outside a scope, and
/// nullptr and "" as they are. It is valid until seven more ids are scoped.
static inline const char *Ui__Scoped(const char *id)
{
    static char scoped[8][UI_SCOPE_TEXT * 2];
    static usz next = 0;
    Ui *ui = Ui_current;

    if (id == nullptr || id[0] == '\0' || ui == nullptr || ui->scopeLength == 0)
    {
        return id;
    }

    char *text = scoped[next++ % UI__COUNT(scoped)];

    if ((usz)snprintf(text, sizeof(scoped[0]), "%s%s", ui->scope, id) >= sizeof(scoped[0]))
    {
        ui->failed = true;
    }

    return text;
}

/// @brief Opens a scope of an id, until Ui__LeaveScope; gives the scope's length before it.
static inline usz Ui__EnterScope(const char *id)
{
    Ui *ui = Ui_current;
    usz was = ui->scopeLength;
    int written = snprintf(ui->scope + was, sizeof(ui->scope) - was, "%s.", id != nullptr ? id : "");

    if (written < 0 || (usz)written >= sizeof(ui->scope) - was)
    {
        ui->failed = true;
        ui->scope[was] = '\0';
        return was;
    }

    ui->scopeLength += (usz)written;
    return was;
}

static inline void Ui__LeaveScope(usz was)
{
    Ui_current->scopeLength = was;
    Ui_current->scope[was] = '\0';
}

/// @brief Gives a field of a table that is made now, or nullptr if memory runs out.
static inline ECSValue *Ui_NewField(ECSValue *table, const char *name)
{
    ECSValue *field = nullptr;

    if (table == nullptr || ECSValue_SetTableField(table, name, &field))
    {
        Ui_current->failed = true;
        return nullptr;
    }

    return field;
}

static inline void Ui_SetString(ECSValue *table, const char *name, const char *text)
{
    ECSValue *field = text == nullptr ? nullptr : Ui_NewField(table, name);

    if (field != nullptr && ECSValue_SetString(field, text))
    {
        Ui_current->failed = true;
    }
}

/// @brief Sets a field of a table to an object that the plugin keeps, which ui only borrows.
static inline void Ui_LendHandle(ECSValue *table, const char *name, const char *type, void *object)
{
    ECSValue *field = object == nullptr ? nullptr : Ui_NewField(table, name);

    if (field != nullptr && ECSValue_LendHandle(field, type, object))
    {
        Ui_current->failed = true;
    }
}

static inline void Ui_SetNumber(ECSValue *table, const char *name, f64 number)
{
    ECSValue *field = Ui_NewField(table, name);

    if (field != nullptr)
    {
        ECSValue_SetNumber(field, number);
    }
}

static inline void Ui_SetBool(ECSValue *table, const char *name, bool boolean)
{
    ECSValue *field = Ui_NewField(table, name);

    if (field != nullptr)
    {
        ECSValue_SetBool(field, boolean);
    }
}

/// @brief Sets a field of a table to an empty table, and gives it, or nullptr if memory runs out.
static inline ECSValue *Ui_SetTable(ECSValue *table, const char *name)
{
    ECSValue *field = Ui_NewField(table, name);

    if (field != nullptr)
    {
        ECSValue_SetTable(field);
    }

    return field;
}

/// @brief Adds an item at the end of a list, and gives it, or nullptr if memory runs out.
static inline ECSValue *Ui_AddItem(ECSValue *list)
{
    ECSValue *item = nullptr;

    if (list == nullptr || ECSValue_AddListItem(list, &item))
    {
        Ui_current->failed = true;
        return nullptr;
    }

    return item;
}

static inline void Ui_AddString(ECSValue *list, const char *text)
{
    ECSValue *item = Ui_AddItem(list);

    if (item != nullptr && ECSValue_SetString(item, text))
    {
        Ui_current->failed = true;
    }
}

/// @brief The kinds of C functions that ui calls back, which a token names.
typedef enum UiCallbackKind
{
    UI__DRAG,
    UI__DRAG_OVER,
    UI__DROP,
    UI__MENU,
    UI__CLICK,
    UI__DRAW,
} UiCallbackKind;

/// @brief What a description gives ui for a C function: ui gives it back to the plugin's Ui__Call, which calls the function with its user.
typedef struct UiToken
{
    UiCallbackKind kind;
    void (*function)(void);
    void *user;
} UiToken;

/// @brief Sets a field of a table to a C function that ui calls back: the caller's number, and the token, as bytes that ui does not read.
static inline void Ui_SetCallback(ECSValue *table, const char *name, UiCallbackKind kind, void (*function)(void), void *user)
{
    ECSValue *callback = function == nullptr || table == nullptr ? nullptr : Ui_SetTable(table, name);

    if (callback == nullptr)
    {
        return;
    }

    UiToken token;
    memset(&token, 0, sizeof(token));
    token.kind = kind;
    token.function = function;
    token.user = user;
    Ui_SetNumber(callback, "caller", Ui_current->caller);
    ECSValue *bytes = Ui_NewField(callback, "token");

    if (bytes != nullptr && ECSValue_SetBuffer(bytes, (SHUSliceView){.data = &token, .size = sizeof(token)}))
    {
        Ui_current->failed = true;
    }
}

/// @brief Writes the props that are not left to ui into a description's props.
static inline void Ui_WriteProps(ECSValue *table, const UiProps *props, usz depth)
{
    if (table == nullptr)
    {
        return;
    }

    // a style that builds on itself stops here; ui reports the depth as a misuse
    if (props->style != nullptr && depth < UI_DEPTH)
    {
        Ui_WriteProps(Ui_SetTable(table, "style"), props->style, depth + 1);
    }

    Ui_SetString(table, "id", depth == 0 ? Ui__Scoped(props->id) : props->id);
    Ui_SetString(table, "align", props->align);
    Ui_SetString(table, "background", props->background);
    Ui_SetString(table, "hoverBackground", props->hoverBackground);
    Ui_SetString(table, "cursor", props->cursor);
    Ui_SetString(table, "border", props->border);
    Ui_SetString(table, "color", props->color);
    Ui_SetString(table, "font", props->font);
    Ui_SetString(table, "tooltip", props->tooltip);
    Ui_SetString(table, "keys", props->keys);
    Ui_SetString(table, "title", props->title);
    Ui_SetString(table, "label", props->label);
    Ui_SetString(table, "placeholder", props->placeholder);
    Ui_SetString(table, "look", props->look);
    Ui_SetString(table, "anchor", props->anchor);
    Ui_SetString(table, "sort", props->sort);
    Ui_SetString(table, "dialog", props->dialog);
    Ui_SetString(table, "pattern", props->pattern);
    Ui_SetString(table, "location", props->location);
    Ui_SetString(table, "results", props->results);
    Ui_SetString(table, "folders", props->folders);
    Ui_SetString(table, "scope", props->scope);
    Ui_SetString(table, "side", props->side);
    Ui_SetString(table, "shape", props->shape);
    Ui_SetString(table, "wrapMark", props->wrapMark);
    Ui_SetString(table, "renaming", props->renaming);
    Ui_SetString(table, "gutter", props->gutter);
    Ui_SetString(table, "slot", props->slot);
    Ui_SetString(table, "icon", props->icon);
    Ui_SetString(table, "unit", props->unit);
    Ui_SetString(table, "note", props->note);
    Ui_SetString(table, "fit", props->fit);

    ECSValue *colors = props->colors != nullptr ? Ui_SetTable(table, "colors") : nullptr;

    for (usz i = 0; colors != nullptr && props->colors[i] != nullptr; i++)
    {
        Ui_AddString(colors, props->colors[i]);
    }

    ECSValue *lines = props->lines != nullptr ? Ui_SetTable(table, "lines") : nullptr;

    for (usz i = 0; lines != nullptr && props->lines[i].color != nullptr; i++)
    {
        ECSValue *line = Ui_AddItem(lines);

        if (line != nullptr)
        {
            ECSValue_SetTable(line);
            Ui_SetNumber(line, "value", props->lines[i].value);
            Ui_SetString(line, "color", props->lines[i].color);

            if (props->lines[i].label != nullptr)
            {
                Ui_SetString(line, "label", props->lines[i].label);
            }
        }
    }

    if (props->marquee.width > 0.0 && props->marquee.height > 0.0)
    {
        ECSValue *marquee = Ui_SetTable(table, "marquee");
        Ui_SetNumber(marquee, "x", props->marquee.x);
        Ui_SetNumber(marquee, "y", props->marquee.y);
        Ui_SetNumber(marquee, "width", props->marquee.width);
        Ui_SetNumber(marquee, "height", props->marquee.height);
    }

    const struct
    {
        const char *name;
        f64 number;
    } numbers[] = {{"width", props->width}, {"height", props->height}, {"maxHeight", props->maxHeight}, {"padding", props->padding}, {"gap", props->gap}, {"size", props->size}, {"textScale", props->textScale}, {"step", props->step}, {"reset", props->reset}, {"digits", props->digits}, {"selected", props->selected}, {"count", props->count}, {"first", props->first}, {"maxLines", props->maxLines}, {"selectTo", props->selectTo}, {"columns", props->columns}, {"columnWidth", props->columnWidth}, {"rows", props->rows}, {"grid", props->grid}, {"minZoom", props->minZoom}, {"maxZoom", props->maxZoom}, {"fitZoom", props->fitZoom}, {"length", props->length}, {"contentWidth", props->contentWidth}, {"contentHeight", props->contentHeight}};

    for (usz i = 0; i < UI__COUNT(numbers); i++)
    {
        if (numbers[i].number != 0.0)
        {
            Ui_SetNumber(table, numbers[i].name, numbers[i].number == UI_ZERO ? 0.0 : numbers[i].number);
        }
    }

    if (props->level != nullptr)
    {
        Ui_SetNumber(table, "level", *props->level);
    }

    if (props->at != nullptr)
    {
        Ui_SetNumber(table, "at", *props->at);
    }

    if (props->grow != 0.0)
    {
        Ui_SetNumber(table, "grow", props->grow == UI_FIXED ? 0.0 : props->grow);
    }

    if (props->min != props->max)
    {
        Ui_SetNumber(table, "min", props->min);
        Ui_SetNumber(table, "max", props->max);
    }

    const struct
    {
        const char *name;
        UiFlag flag;
    } flags[] = {{"stretch", props->stretch}, {"selectable", props->selectable}, {"wrap", props->wrap}, {"vertical", props->vertical}, {"horizontal", props->horizontal}, {"valid", props->valid}, {"alpha", props->alpha}, {"asks", props->asks}, {"smooth", props->smooth}, {"optional", props->optional}, {"fill", props->fill}, {"secret", props->secret}, {"disabled", props->disabled}, {"fills", props->fills}, {"ascending", props->ascending}, {"fold", props->fold}, {"dropBeside", props->dropBeside}, {"mixed", props->mixed}, {"onClick", props->onClick ? UI_TRUE : UI_UNSET}, {"onOpen", props->onOpen ? UI_TRUE : UI_UNSET}, {"onCancel", props->onCancel ? UI_TRUE : UI_UNSET}, {"onSort", props->onSort ? UI_TRUE : UI_UNSET}, {"onHover", props->onHover ? UI_TRUE : UI_UNSET}, {"onConnect", props->onConnect ? UI_TRUE : UI_UNSET}};

    for (usz i = 0; i < UI__COUNT(flags); i++)
    {
        if (flags[i].flag != UI_UNSET)
        {
            Ui_SetBool(table, flags[i].name, flags[i].flag == UI_TRUE);
        }
    }

    Ui_SetCallback(table, "onDrag", UI__DRAG, (void (*)(void))props->onDrag, props->user);
    Ui_SetCallback(table, "onDragOver", UI__DRAG_OVER, (void (*)(void))props->onDragOver, props->user);
    Ui_SetCallback(table, "onDrop", UI__DROP, (void (*)(void))props->onDrop, props->user);
    Ui_SetCallback(table, "onMenu", UI__MENU, (void (*)(void))props->onMenu, props->user);
    Ui_SetCallback(table, "onDraw", UI__DRAW, (void (*)(void))props->onDraw, props->user);
}

/// @brief Writes an element's props into its description, its style's among them.
static inline void Ui_SetProps(ECSValue *description, const UiProps *props)
{
    Ui_WriteProps(Ui_SetTable(description, "props"), props, 0);
}

/// @brief Adds the description of an element of a type to the innermost open container, and gives it, or nullptr if memory runs out.
static inline ECSValue *Ui_Add(const char *type, const UiProps *props)
{
    Ui *ui = Ui_current;
    ECSValue *description = nullptr;

    if (ui->failed || ECSValue_AddListItem(ui->children[ui->depth - 1], &description))
    {
        ui->failed = true;
        return nullptr;
    }

    ECSValue_SetTable(description);
    Ui_SetString(description, "type", type);
    Ui_SetProps(description, props);
    return description;
}

/// @brief Opens a container of a type, whose children the next descriptions are, until Ui_Close.
static inline ECSValue *Ui_Open(const char *type, const UiProps *props)
{
    Ui *ui = Ui_current;
    ECSValue *description = Ui_Add(type, props);
    ECSValue *children = Ui_SetTable(description, "children");

    // a container that is too deep, or that memory ran out for, still counts, so Ui_Close stays in step; the root is its parent then
    ui->failed = ui->failed || ui->depth == UI_DEPTH;
    ui->children[ui->depth < UI_DEPTH ? ui->depth : UI_DEPTH - 1] = ui->failed ? ui->root : children;
    ui->depth++;
    return description;
}

static inline void Ui_Close(void)
{
    Ui_current->depth--;
}

/// @brief The names of UiWhere, as Lua's where gives them; UI_BESIDE is nil.
[[maybe_unused]] static const char *const UI__WHERE[] = {nullptr, "before", "after", "into"};

/// @brief What an onDragOver or an onDrop gets, from what ui gives Ui__Call.
static inline UiDrop Ui__Drop(const ECSValue *args)
{
    const char *where = ECSValue_GetString(ECSValue_GetTableField(args, "where"), "");
    UiDrop drop = {
        .item = ECSValue_GetTableField(args, "item"),
        .dataType = ECSValue_GetString(ECSValue_GetTableField(args, "dataType"), ""),
        .value = ECSValue_GetTableField(args, "value"),
        .x = ECSValue_GetNumber(ECSValue_GetTableField(args, "x"), 0.0),
        .y = ECSValue_GetNumber(ECSValue_GetTableField(args, "y"), 0.0),
    };

    for (usz i = 1; i < UI__COUNT(UI__WHERE); i++)
    {
        drop.where = strcmp(where, UI__WHERE[i]) == 0 ? (UiWhere)i : drop.where;
    }

    return drop;
}

/// @brief Reads a room that ui gives, as onDraw gets it: the value of ui's room, such as to find what a press in it is on; all 0 for nil, when no such
/// element was shown.
static inline UiRoom Ui_RoomOf(const ECSValue *room)
{
    return (UiRoom){
        .x = ECSValue_GetNumber(ECSValue_GetTableField(room, "x"), 0.0),
        .y = ECSValue_GetNumber(ECSValue_GetTableField(room, "y"), 0.0),
        .width = ECSValue_GetNumber(ECSValue_GetTableField(room, "width"), 0.0),
        .height = ECSValue_GetNumber(ECSValue_GetTableField(room, "height"), 0.0),
        .left = ECSValue_GetNumber(ECSValue_GetTableField(room, "left"), 0.0),
        .top = ECSValue_GetNumber(ECSValue_GetTableField(room, "top"), 0.0),
        .zoom = ECSValue_GetNumber(ECSValue_GetTableField(room, "zoom"), 1.0),
    };
}

/// @brief Calls the C function of a token that a description gave ui, with the props' user and what ui gives, and fills what ui gets back: onDrag's
/// type and value, onDragOver's false, a table of why or a new where, and nil for the others. ui.dispatcher keeps it, and ui calls it during the panel's events,
/// and onDraw's while it shows the elements.
static inline void Ui__Call(SHUSlice bytes, const ECSValue *args, ECSValue *retResult)
{
    UiToken token;

    if (bytes.size != sizeof(token))
    {
        return;
    }

    memcpy(&token, bytes.data, sizeof(token));

    switch (token.kind)
    {
    case UI__DRAG:
    {
        const char *type = nullptr;
        ECSValue *value = nullptr;
        ECSValue *typeField = nullptr;
        ECSValue_SetTable(retResult);
        bool dragged = !ECSValue_SetTableField(retResult, "value", &value) && ((UiDragFunction)token.function)(token.user, ECSValue_GetTableField(args, "item"), &type, value);

        if (!dragged || type == nullptr || ECSValue_SetTableField(retResult, "type", &typeField) || ECSValue_SetString(typeField, type))
        {
            ECSValue_SetNil(retResult);
        }

        break;
    }
    case UI__DRAG_OVER:
    {
        UiDrop drop = Ui__Drop(args);
        UiWhere where = drop.where;

        if (!((UiDragOverFunction)token.function)(token.user, &drop))
        {
            // a refusal that says why is a table of why, which ui gives Lua's way, false and why
            ECSValue *why = nullptr;
            ECSValue_SetBool(retResult, false);

            if (drop.why != nullptr && drop.why[0] != '\0')
            {
                ECSValue_SetTable(retResult);

                if (ECSValue_SetTableField(retResult, "why", &why) || ECSValue_SetString(why, drop.why))
                {
                    ECSValue_SetBool(retResult, false);
                }
            }
        }
        else if (where != UI_BESIDE && drop.where != where && drop.where > UI_BESIDE && drop.where <= UI_INTO && ECSValue_SetString(retResult, UI__WHERE[drop.where]))
        {
            ECSValue_SetNil(retResult);
        }

        break;
    }
    case UI__DROP:
    {
        UiDrop drop = Ui__Drop(args);
        ((UiDropFunction)token.function)(token.user, &drop);
        break;
    }
    case UI__MENU:
        ((UiMenuFunction)token.function)(token.user, ECSValue_GetTableField(args, "item"), ECSValue_GetNumber(ECSValue_GetTableField(args, "x"), 0.0), ECSValue_GetNumber(ECSValue_GetTableField(args, "y"), 0.0));
        break;
    case UI__CLICK:
        ((UiClickFunction)token.function)(token.user);
        break;
    case UI__DRAW:
    {
        ECSSurface *surface = ECSValue_GetHandle(ECSValue_GetTableField(args, "surface"), "ecs.surface");
        UiRoom room = Ui_RoomOf(ECSValue_GetTableField(args, "room"));

        if (surface != nullptr)
        {
            ((UiDrawFunction)token.function)(token.user, surface, &room);
        }

        break;
    }
    default:
        break;
    }
}

/// @brief Prepares a Ui for a plugin: looks up ui's functions. Call it from the plugin's Init; the plugin's manifest must depend on ui.
/// @return SHUResult_Ok, or the error of the first function that cannot be looked up.
static inline SHUWUR SHUResult Ui_Init(Ui *retUi, ECSPlugin plugin)
{
    *retUi = (Ui){.plugin = plugin};
    SHU_ReturnResult(UiFunctions_Get(plugin, &retUi->functions));
    // ui keeps the function that calls the plugin's C callbacks, and descriptions name it by its number
    retUi->caller = retUi->functions.dispatcher(Ui__Call);

    // ui gives its styles until it is asked again, so the Ui keeps copies, whose texts it holds itself
    const ECSValue *styles = retUi->functions.styles();
    const struct
    {
        const char *name;
        UiProps *props;
    } own[] = {{"view", &retUi->styles.view}, {"item", &retUi->styles.item}, {"title", &retUi->styles.title}, {"heading", &retUi->styles.heading}, {"note", &retUi->styles.note}, {"bar", &retUi->styles.bar}, {"section", &retUi->styles.section}};
    usz texts = 0;

    for (usz i = 0; i < UI__COUNT(own); i++)
    {
        const ECSValue *style = ECSValue_GetTableField(styles, own[i].name);
        UiProps *props = own[i].props;
        const char **fields[] = {&props->align, &props->background, &props->hoverBackground, &props->border, &props->color, &props->font};
        const char *const names[] = {"align", "background", "hoverBackground", "border", "color", "font"};

        for (usz j = 0; j < UI__COUNT(fields); j++)
        {
            const char *text = ECSValue_GetString(ECSValue_GetTableField(style, names[j]), nullptr);

            if (text != nullptr && texts < UI_STYLE_TEXTS && strlen(text) < UI_STYLE_TEXT)
            {
                strcpy(retUi->texts[texts], text);
                *fields[j] = retUi->texts[texts++];
            }
        }

        props->width = ECSValue_GetNumber(ECSValue_GetTableField(style, "width"), 0.0);
        props->height = ECSValue_GetNumber(ECSValue_GetTableField(style, "height"), 0.0);
        props->padding = ECSValue_GetNumber(ECSValue_GetTableField(style, "padding"), 0.0);
        props->gap = ECSValue_GetNumber(ECSValue_GetTableField(style, "gap"), 0.0);
        props->size = ECSValue_GetNumber(ECSValue_GetTableField(style, "size"), 0.0);
        props->textScale = ECSValue_GetNumber(ECSValue_GetTableField(style, "textScale"), 0.0);
        props->stretch = ECSValue_GetBool(ECSValue_GetTableField(style, "stretch"), false) ? UI_TRUE : UI_UNSET;
    }

    return SHUResult_Ok;
}

/// @brief Makes an empty table in a value, or gives false if memory runs out.
static inline bool Ui__NewTable(ECSValue **retValue)
{
    *retValue = nullptr;

    if (ECSValue_Create(retValue) != SHUResult_Ok)
    {
        return false;
    }

    ECSValue_SetTable(*retValue);
    return true;
}

/// @brief Starts describing a panel's elements.
static inline void Ui_Begin(Ui *ui, ECSPanel panel)
{
    Ui_current = ui;
    ui->panel = panel;
    ui->popup = nullptr;
    ui->depth = 1;
    ui->scopeLength = 0;
    ui->scope[0] = '\0';
    ui->failed = !Ui__NewTable(&ui->root) || !Ui__NewTable(&ui->changed) || !Ui__NewTable(&ui->selected) || !Ui__NewTable(&ui->submitted) || !Ui__NewTable(&ui->cancelled) || !Ui__NewTable(&ui->kept);
    ui->children[0] = ui->root;
}

/// @brief Ends a description: says when it failed, and frees what the Ui held.
static inline void Ui__Finish(Ui *ui)
{
    if (ui->failed)
    {
        ECS_LogWarn(ui->plugin, "ui: the elements cannot be described, because memory ran out or containers are nested more than %d deep", UI_DEPTH);
    }

    ECSValue_Destroy(&ui->root);
    ECSValue_Destroy(&ui->changed);
    ECSValue_Destroy(&ui->selected);
    ECSValue_Destroy(&ui->submitted);
    ECSValue_Destroy(&ui->cancelled);
    ECSValue_Destroy(&ui->kept);
    Ui_current = nullptr;
}

/// @brief Builds the first element described since Ui_Begin, and shows it.
static inline void Ui_End(ECSSurface *surface)
{
    Ui *ui = Ui_current;

    if (!ui->failed && ECSValue_GetListCount(ui->root) > 0)
    {
        if (ui->popup != nullptr)
        {
            ui->functions.popupShow(ui->popup, surface, ECSValue_GetListItem(ui->root, 0));
        }
        else
        {
            ui->functions.showDescription(ui->panel, surface, ECSValue_GetListItem(ui->root, 0));
        }
    }

    Ui__Finish(ui);
}

/// @brief Gives the first element described since Ui_Begin as a description, in place of showing it, for a plugin that gives its elements to
/// another, such as a view of the viewer's; ui.build makes it an element.
static inline void Ui_EndInto(ECSValue *retDescription)
{
    Ui *ui = Ui_current;

    if (!ui->failed && ECSValue_GetListCount(ui->root) > 0)
    {
        ui->failed = ECSValue_Copy(retDescription, ECSValue_GetListItem(ui->root, 0)) != SHUResult_Ok;
    }

    Ui__Finish(ui);
}

/// @brief A component's state: size bytes that ui keeps in the panel or popup of the description under the scope and the key, a copy of init the
/// first time, or zeros for nullptr, while each show asks for them, and drops at the first show that does not. With persist, a panel of
/// Ui_PanelType saves them with its state. UI_STATE takes the size and the first bytes from a type.
/// @return The bytes, valid until the next draw; nullptr outside a description, or when ui cannot keep them.
static inline void *Ui_State(const char *key, usz size, const void *init, bool persist)
{
    Ui *ui = Ui_current;

    if (ui == nullptr || key == nullptr || size == 0 || size > INT32_MAX)
    {
        return nullptr;
    }

    const char *scoped = Ui__Scoped(key);
    SHUSlice first = {.data = (void *)init, .size = init != nullptr ? size : 0};
    i64 address = ui->popup != nullptr ? ui->functions.popupBytes(ui->popup, scoped, (i32)size, first, persist) : ui->functions.bytes(ui->panel, scoped, (i32)size, first, persist);
    return (void *)(uintptr_t)address;
}

/// @brief Takes what a callback of the element with an id got since the last draw, or nullptr if it did not run. It is valid until the next take.
static inline const ECSValue *Ui_Take(const char *id, const char *callback)
{
    if (id == nullptr)
    {
        return nullptr;
    }

    id = Ui__Scoped(id);
    const ECSValue *taken = Ui_current->popup != nullptr ? Ui_current->functions.popupTake(Ui_current->popup, id, callback) : Ui_current->functions.take(Ui_current->panel, id, callback);
    return ECSValue_GetType(taken) == ECSValueType_Table ? taken : nullptr;
}

/// @brief Notes an element's id in one of the Ui's tables, such as changed, when it is true; gives it.
static inline bool Ui__Note(ECSValue *table, const char *id, bool noted)
{
    if (noted && id != nullptr && table != nullptr && !Ui_current->failed)
    {
        Ui_SetBool(table, Ui__Scoped(id), true);
    }

    return noted;
}

/// @brief Whether the element with an id is noted in one of the Ui's tables.
static inline bool Ui__Noted(const ECSValue *table, const char *id)
{
    return id != nullptr && table != nullptr && ECSValue_GetBool(ECSValue_GetTableField(table, Ui__Scoped(id)), false);
}

/// @brief Takes the onSubmit of the element with an id, notes it for UI_SUBMITTED, and gives what it got, or nullptr.
static inline const ECSValue *Ui__TakeSubmit(const char *id)
{
    const ECSValue *submitted = Ui_Take(id, "onSubmit");
    Ui__Note(Ui_current->submitted, id, submitted != nullptr);
    return submitted;
}

/// @brief Takes the onSelect of the element with an id, notes it for UI_SELECTED, and gives what it got, or nullptr.
static inline const ECSValue *Ui__TakeSelect(const char *id)
{
    const ECSValue *selected = Ui_Take(id, "onSelect");
    Ui__Note(Ui_current->selected, id, selected != nullptr);
    return selected;
}

/// @brief Copies a text into a buffer of a capacity, cut to fit, as Ui_CopyText does, and gives whether the buffer changed; nullptr changes nothing.
static inline bool Ui__CopyChanged(char *buffer, usz capacity, const char *text)
{
    if (text == nullptr || capacity == 0)
    {
        return false;
    }

    usz length = strlen(text) < capacity - 1 ? strlen(text) : capacity - 1;
    bool changed = strncmp(buffer, text, length) != 0 || buffer[length] != '\0';
    memmove(buffer, text, length);
    buffer[length] = '\0';
    return changed;
}

/// @brief Gives a panel's or a popup's event to ui, which runs what the elements it reaches do.
/// @param popup The popup that Ui_OpenPopup opened, or nullptr for the panel.
/// @return Whether an element took the event.
static inline bool Ui__Event(Ui *ui, ECSPanel panel, ECSPopup popup, const ECSPanelEvent *event)
{
    static const char *const TYPES[] = {"pointerDown", "pointerUp", "pointerMove", "wheel", "keyDown", "keyUp", "focused", "unfocused", "shown", "hidden", "resized", "drop", "text", "dragOver", "dragLeave", "pointerLeave", "pointerUnlocked"};
    ECSValue *table = nullptr;

    if (ECSValue_Create(&table))
    {
        return false;
    }

    // Ui_NewField reports to the current Ui
    Ui *current = Ui_current;
    Ui_current = ui;
    ui->failed = false;
    ECSValue_SetTable(table);
    Ui_SetString(table, "type", (usz)event->type < UI__COUNT(TYPES) ? TYPES[event->type] : "");

    switch (event->type)
    {
    case ECSPanelEventType_PointerDown:
    case ECSPanelEventType_PointerUp:
        Ui_SetNumber(table, "button", event->pointer.button);
        Ui_SetNumber(table, "clicks", event->pointer.clicks);
        [[fallthrough]];
    case ECSPanelEventType_PointerMove:
        Ui_SetNumber(table, "x", event->pointer.x);
        Ui_SetNumber(table, "y", event->pointer.y);
        Ui_SetNumber(table, "moveX", event->pointer.moveX);
        Ui_SetNumber(table, "moveY", event->pointer.moveY);
        break;
    case ECSPanelEventType_Wheel:
        Ui_SetNumber(table, "x", event->wheel.x);
        Ui_SetNumber(table, "y", event->wheel.y);
        Ui_SetNumber(table, "scrollX", event->wheel.scrollX);
        Ui_SetNumber(table, "scrollY", event->wheel.scrollY);
        break;
    case ECSPanelEventType_KeyDown:
    case ECSPanelEventType_KeyUp:
        Ui_SetString(table, "key", event->key.name);
        break;
    case ECSPanelEventType_Text:
        Ui_SetString(table, "text", event->text.text);
        break;
    case ECSPanelEventType_DragOver:
    case ECSPanelEventType_Drop:
    {
        ECSValue *value = nullptr;
        Ui_SetNumber(table, "x", event->drop.x);
        Ui_SetNumber(table, "y", event->drop.y);
        Ui_SetString(table, "dataType", ECSDropData_GetType(event->drop.data));

        if (ECSValue_SetTableField(table, "value", &value) || ECSValue_Copy(value, ECSDropData_GetValue(event->drop.data)))
        {
            ui->failed = true;
        }

        break;
    }
    default:
        break;
    }

    Ui_SetBool(table, "shift", (event->modifiers & ECSModifier_Shift) != 0);
    Ui_SetBool(table, "ctrl", (event->modifiers & ECSModifier_Ctrl) != 0);
    Ui_SetBool(table, "alt", (event->modifiers & ECSModifier_Alt) != 0);
    Ui_SetBool(table, "super", (event->modifiers & ECSModifier_Super) != 0);

    bool taken = !ui->failed && (popup != nullptr ? ui->functions.popupEvent(popup, table) : ui->functions.event(panel, table));
    ECSValue_Destroy(&table);
    Ui_current = current;
    return taken;
}

/// @brief Gives a panel's event to ui, which runs what the elements it reaches do; call it from the panel's Event.
/// @return Whether an element took the event.
static inline bool Ui_Event(Ui *ui, ECSPanel panel, const ECSPanelEvent *event)
{
    return Ui__Event(ui, panel, nullptr, event);
}

#pragma region Elements

static inline void Ui_Text(const char *text, const UiProps *props)
{
    Ui_SetString(Ui_Add("text", props), "value", text);
}

/// @brief A part of a text in its own style, or a picture a line high, as ui.Span is. A false field is off, and a colour left nullptr is the text's.
/// A list of spans that has no count, as UI_LABEL makes, ends with an empty span, whose text, icon, image and picture are nullptr.
struct UiSpan
{
    const char *text;
    const char *icon;  // an icon in place of the text, as UI_ICON names it: eye, eyeClosed, lock, lockOpen, move, turn, scale, rect, shape, play, playNode, pause, step, stop, grid, window, axes, target, sparkle, motion, folder, folderPackage, file, fileText, fileCode, fileData, fileNode, fileSound, fileFont, fileShader, fileSettings, fileImage, fileVideo, fileModel, eyedropper, info, done, warning, error or reset
    const char *image; // the path of an image in place of the text, which fits a square a line high
    void *picture;     // an image of draw in place of the text, as UI_PICTURE takes, which fits a square a line high
    bool bold;
    bool italic;
    bool mono; // in the mono font, for code
    bool underline;
    bool strike;
    const char *color;
    const char *link; // underlined, in the accent; UI_SPANS gives it when it is clicked
};

/// @brief Adds spans to a list, of a count, or until the empty span when the count is SIZE_MAX.
static inline void Ui_AddSpans(ECSValue *list, const UiSpan *spans, usz count)
{
    for (usz i = 0; list != nullptr && i < count && (count != SIZE_MAX || spans[i].text != nullptr || spans[i].icon != nullptr || spans[i].image != nullptr || spans[i].picture != nullptr); i++)
    {
        ECSValue *span = nullptr;

        if (ECSValue_AddListItem(list, &span))
        {
            Ui_current->failed = true;
            break;
        }

        ECSValue_SetTable(span);
        Ui_SetString(span, "text", spans[i].text != nullptr ? spans[i].text : "");
        Ui_SetString(span, "icon", spans[i].icon);
        Ui_SetString(span, "image", spans[i].image);
        Ui_LendHandle(span, "image", "draw.image", spans[i].picture);
        Ui_SetString(span, "color", spans[i].color);
        Ui_SetString(span, "link", spans[i].link);
        const struct
        {
            const char *name;
            bool on;
        } flags[] = {{"bold", spans[i].bold}, {"italic", spans[i].italic}, {"mono", spans[i].mono}, {"underline", spans[i].underline}, {"strike", spans[i].strike}};

        for (usz j = 0; j < UI__COUNT(flags); j++)
        {
            if (flags[j].on)
            {
                Ui_SetBool(span, flags[j].name, true);
            }
        }
    }
}

/// @brief Sets a table's field to a list of spans, of a count, or until the empty span when the count is SIZE_MAX.
static inline void Ui_SetSpans(ECSValue *table, const char *name, const UiSpan *spans, usz count)
{
    Ui_AddSpans(table == nullptr ? nullptr : Ui_SetTable(table, name), spans, count);
}

/// @brief Sets a table's field to a label: its spans when there are, or else its text.
static inline void Ui_SetLabel(ECSValue *table, const char *name, const char *text, const UiSpan *spans)
{
    if (spans != nullptr)
    {
        Ui_SetSpans(table, name, spans, SIZE_MAX);
    }
    else
    {
        Ui_SetString(table, name, text);
    }
}

/// @brief A text of spans, each in its own style. Gives the link that a click, or Return, gave since the last draw, or nullptr; it is valid until the
/// next take. A text without an id takes the links of every such text.
static inline const char *Ui_Spans(const UiSpan *spans, usz count, const UiProps *props)
{
    const char *link = ECSValue_GetString(ECSValue_GetTableField(Ui_Take(props->id != nullptr ? props->id : "", "onLink"), "value"), nullptr);
    Ui_SetSpans(Ui_Add("text", props), "value", spans, count);
    return link;
}

static inline bool Ui_Button(const char *label, const UiProps *props)
{
    UiProps named = *props;
    named.id = named.id == nullptr ? label : named.id;
    Ui_SetLabel(Ui_Add("button", &named), "value", label, props->spans);
    return Ui_Take(named.id, "onClick") != nullptr;
}

/// @brief A toggle. A click on one that is mixed is a change also when its value was true, and it shows as on at once.
static inline bool Ui_Toggle(bool *on, const UiProps *props)
{
    const ECSValue *taken = Ui_Take(props->id, "onChange");
    bool was = *on;
    bool wasMixed = props->mixed == UI_TRUE;
    UiProps shown = *props;
    *on = ECSValue_GetBool(ECSValue_GetTableField(taken, "value"), *on);
    shown.mixed = taken != nullptr ? UI_FALSE : props->mixed;
    Ui_SetBool(Ui_Add("toggle", &shown), "value", *on);
    return Ui__Note(Ui_current->changed, props->id, *on != was || (wasMixed && taken != nullptr));
}

/// @brief A slider or a number field: type is "slider" or "number". A number field's value changes at each edit that is a number. A value of NAN is
/// none, as for things whose numbers differ: an empty field, or a slider without a knob; a number field with .optional = UI_TRUE gives it when the
/// user empties it. dragging, when it is not nullptr, gets whether a drag gave the change: the slider's, or a number field's sideways, so a tool can
/// show a dragged value and wait for a typed one's Return.
static inline bool Ui_Number(const char *type, f64 *value, bool *dragging, const UiProps *props)
{
    f64 was = *value;
    Ui__Note(Ui_current->cancelled, props->id, Ui_Take(props->id, "onCancel") != nullptr);
    const ECSValue *taken = Ui_Take(props->id, "onChange");
    *value = ECSValue_GetNumber(ECSValue_GetTableField(taken, "value"), *value);

    if (dragging != nullptr)
    {
        *dragging = taken != nullptr && ECSValue_GetBool(ECSValue_GetTableField(taken, "dragging"), false);
    }

    // a submit gives the value that the edit ends on, which a slider's drag, its keys or a double click gave to onChange too
    *value = ECSValue_GetNumber(ECSValue_GetTableField(Ui__TakeSubmit(props->id), "value"), *value);
    Ui_SetNumber(Ui_Add(type, props), "value", *value);
    // a NAN is not equal to itself
    bool same = *value == was || (*value != *value && was != was);
    return Ui__Note(Ui_current->changed, props->id, !same);
}

/// @brief The way from a curve's point to the next: UI_CURVE_DEFAULT is the curve's smooth prop's, smooth with UI_TRUE, else linear;
/// UI_CURVE_STEPS holds the point's y until the next point's x.
typedef enum UiCurveBlend
{
    UI_CURVE_DEFAULT,
    UI_CURVE_SMOOTH,
    UI_CURVE_LINEAR,
    UI_CURVE_STEPS,
} UiCurveBlend;

[[maybe_unused]] static const char *const UI__CURVE_BLEND[] = {nullptr, "smooth", "linear", "steps"};

/// @brief A point of a curve: x from 0 to 1, and y from the curve's min to its max, the way to the next point, and, when sloped, the slope of a
/// smooth way at it, dy/dx with y in the curve's units, which is automatic when not sloped.
typedef struct UiPoint
{
    f64 x;
    f64 y;
    UiCurveBlend blend;
    bool sloped;
    f64 slope;
} UiPoint;

/// @brief Reads a curve's points that ui gave, into points of a capacity; gives whether it read them, and reads none when they are more.
static inline bool Ui__ReadPoints(const ECSValue *list, UiPoint *points, i32 *count, i32 capacity)
{
    // more points than the array holds change nothing, as cutting them would take the curve's end away
    if (list == nullptr || ECSValue_GetListCount(list) > (usz)capacity)
    {
        return false;
    }

    i32 read = 0;

    for (usz i = 0; i < ECSValue_GetListCount(list); i++)
    {
        const ECSValue *point = ECSValue_GetListItem(list, i);
        points[read].x = ECSValue_GetNumber(ECSValue_GetTableField(point, "x"), 0.0);
        points[read].y = ECSValue_GetNumber(ECSValue_GetTableField(point, "y"), 0.0);
        const char *blend = ECSValue_GetString(ECSValue_GetTableField(point, "blend"), "");
        points[read].blend = UI_CURVE_DEFAULT;

        for (usz j = 1; j < UI__COUNT(UI__CURVE_BLEND); j++)
        {
            points[read].blend = strcmp(blend, UI__CURVE_BLEND[j]) == 0 ? (UiCurveBlend)j : points[read].blend;
        }

        const ECSValue *slope = ECSValue_GetTableField(point, "slope");
        points[read].sloped = ECSValue_GetType(slope) == ECSValueType_Number || ECSValue_GetType(slope) == ECSValueType_Integer;
        points[read].slope = ECSValue_GetNumber(slope, 0.0);
        read++;
    }

    *count = read;
    return true;
}

/// @brief A curve through count points, from x 0 to 1 and y from min to max, in an array of a capacity, which a drag, a press on the empty part,
/// a double click or Delete, a handle's drag and a point's menu change: it writes the new points and their count, and nothing when they are more than the capacity. dragging, when it is not nullptr,
/// gets whether a drag gave the change, so a tool can show the dragged points and wait for the release.
static inline bool Ui_Curve(UiPoint *points, i32 *count, i32 capacity, bool *dragging, const UiProps *props)
{
    bool changed = false;
    Ui__Note(Ui_current->cancelled, props->id, Ui_Take(props->id, "onCancel") != nullptr);
    const ECSValue *taken = Ui_Take(props->id, "onChange");
    changed = Ui__ReadPoints(ECSValue_GetTableField(taken, "value"), points, count, capacity) || changed;

    if (dragging != nullptr)
    {
        *dragging = taken != nullptr && ECSValue_GetBool(ECSValue_GetTableField(taken, "dragging"), false);
    }

    // a submit gives the points that the edit ends on, which onChange gave too, or, after Escape, those it started from
    changed = Ui__ReadPoints(ECSValue_GetTableField(Ui__TakeSubmit(props->id), "value"), points, count, capacity) || changed;
    ECSValue *list = Ui_SetTable(Ui_Add("curve", props), "value");

    for (i32 i = 0; list != nullptr && i < *count; i++)
    {
        ECSValue *point = Ui_AddItem(list);

        if (point != nullptr)
        {
            ECSValue_SetTable(point);
            Ui_SetNumber(point, "x", points[i].x);
            Ui_SetNumber(point, "y", points[i].y);

            if (points[i].blend > UI_CURVE_DEFAULT && points[i].blend <= UI_CURVE_STEPS)
            {
                Ui_SetString(point, "blend", UI__CURVE_BLEND[points[i].blend]);
            }

            if (points[i].sloped)
            {
                Ui_SetNumber(point, "slope", points[i].slope);
            }
        }
    }

    return Ui__Note(Ui_current->changed, props->id, changed);
}

/// @brief A stop of a gradient: its place from 0 to 1, and its colour, "#RRGGBBAA", or "#RRGGBB" for an opaque one.
typedef struct UiStop
{
    f64 position;
    char color[10];
} UiStop;

/// @brief Reads a gradient's stops that ui gave, into stops of a capacity; gives whether it read them, and reads none when they are more.
static inline bool Ui__ReadStops(const ECSValue *list, UiStop *stops, i32 *count, i32 capacity)
{
    if (list == nullptr || ECSValue_GetListCount(list) > (usz)capacity)
    {
        return false;
    }

    i32 read = 0;

    for (usz i = 0; i < ECSValue_GetListCount(list); i++)
    {
        const ECSValue *stop = ECSValue_GetListItem(list, i);
        stops[read].position = ECSValue_GetNumber(ECSValue_GetTableField(stop, "position"), 0.0);
        const char *color = ECSValue_GetString(ECSValue_GetTableField(stop, "color"), "#000000FF");
        usz length = 0;

        for (; color[length] != '\0' && length + 1 < sizeof(stops[read].color); length++)
        {
            stops[read].color[length] = color[length];
        }

        stops[read].color[length] = '\0';
        read++;
    }

    *count = read;
    return true;
}

/// @brief A colour ramp of count stops, from 0 to 1, in an array of a capacity, which a press on the bar, a drag and Delete change: it writes the new
/// stops and their count, and nothing when they are more than the capacity. selected is the chosen stop's number, from 1, 0 for none, which a press
/// on a marker or the bar changes; dragging, when it is not nullptr, gets whether a drag gave the change.
static inline bool Ui_Gradient(UiStop *stops, i32 *count, i32 capacity, i32 *selected, bool *dragging, const UiProps *props)
{
    bool changed = false;
    const ECSValue *chose = Ui__TakeSelect(props->id);

    if (chose != nullptr)
    {
        // nil, when the chosen stop is taken away, chooses none
        *selected = (i32)ECSValue_GetInteger(ECSValue_GetTableField(chose, "value"), 0);
    }

    Ui__Note(Ui_current->cancelled, props->id, Ui_Take(props->id, "onCancel") != nullptr);
    const ECSValue *taken = Ui_Take(props->id, "onChange");
    changed = Ui__ReadStops(ECSValue_GetTableField(taken, "value"), stops, count, capacity) || changed;

    if (dragging != nullptr)
    {
        *dragging = taken != nullptr && ECSValue_GetBool(ECSValue_GetTableField(taken, "dragging"), false);
    }

    // a submit gives the stops that the edit ends on, which onChange gave too, or, after Escape, those it started from
    changed = Ui__ReadStops(ECSValue_GetTableField(Ui__TakeSubmit(props->id), "value"), stops, count, capacity) || changed;
    UiProps chosen = *props;
    chosen.selected = *selected;
    ECSValue *list = Ui_SetTable(Ui_Add("gradient", &chosen), "value");

    for (i32 i = 0; list != nullptr && i < *count; i++)
    {
        ECSValue *stop = Ui_AddItem(list);

        if (stop != nullptr)
        {
            ECSValue_SetTable(stop);
            Ui_SetNumber(stop, "position", stops[i].position);
            Ui_SetString(stop, "color", stops[i].color);
        }
    }

    return Ui__Note(Ui_current->changed, props->id, changed);
}

/// @brief Writes the time that a timeline's onChange or onSubmit got into the mark that it names; gives whether the mark moved.
static inline bool Ui__MoveMark(UiTimeMark *marks, const ECSValue *taken)
{
    const char *id = ECSValue_GetString(ECSValue_GetTableField(taken, "value"), nullptr);

    for (usz i = 0; id != nullptr && marks != nullptr && marks[i].id != nullptr; i++)
    {
        if (strcmp(marks[i].id, id) == 0)
        {
            f64 was = marks[i].at;
            marks[i].at = ECSValue_GetNumber(ECSValue_GetTableField(taken, "at"), was);
            return marks[i].at != was;
        }
    }

    return false;
}

/// @brief A strip of time, as long as the props' length: marks that a drag moves, which it writes into their list, and where something plays, which a
/// press on the ruler and its drag write into at; nullptr for a ruler that gives nothing, and NAN in it for nowhere. Gives whether the user gave it a time,
/// and dragging, when it is not nullptr, gets whether the ruler is still held, so a tool can wait for the release to go on from there;
/// UI_CHANGED gives whether a mark moved, UI_SUBMITTED the end of its drag, UI_SELECTED_MARK the mark that was pressed, and ui's fit, with the timeline's id, shows the whole length again.
static inline bool Ui_Timeline(UiTimeMark *marks, f64 *at, bool *dragging, const UiProps *props)
{
    Ui__Note(Ui_current->cancelled, props->id, Ui_Take(props->id, "onCancel") != nullptr);
    const ECSValue *sought = Ui_Take(props->id, "onSeek");
    bool seeks = sought != nullptr && at != nullptr;

    if (seeks)
    {
        *at = ECSValue_GetNumber(ECSValue_GetTableField(sought, "value"), *at);
    }

    if (dragging != nullptr)
    {
        *dragging = seeks && ECSValue_GetBool(ECSValue_GetTableField(sought, "dragging"), false);
    }

    // a submit gives the time that the drag ends on, which onChange gave too, or, after Escape, the one it started from
    bool moved = Ui__MoveMark(marks, Ui_Take(props->id, "onChange"));
    moved = Ui__MoveMark(marks, Ui__TakeSubmit(props->id)) || moved;
    Ui__Note(Ui_current->changed, props->id, moved);

    UiProps shown = *props;
    shown.at = at;
    ECSValue *description = Ui_Add("timeline", &shown);
    ECSValue *list = marks != nullptr ? Ui_SetTable(description, "marks") : nullptr;

    for (usz i = 0; list != nullptr && marks[i].id != nullptr; i++)
    {
        ECSValue *mark = Ui_AddItem(list);

        if (mark != nullptr)
        {
            ECSValue_SetTable(mark);
            Ui_SetString(mark, "id", marks[i].id);
            Ui_SetNumber(mark, "at", marks[i].at);
            Ui_SetString(mark, "label", marks[i].label);
            Ui_SetString(mark, "color", marks[i].color);
            Ui_SetString(mark, "tooltip", marks[i].tooltip);
            Ui_SetBool(mark, "before", marks[i].before);
            Ui_SetBool(mark, "fixed", marks[i].fixed);
        }
    }

    return seeks;
}

/// @brief Bars of numbers, such as times, the oldest on the left, which fill its width. values holds the numbers of count bars, bar after bar: one for
/// each of the props' colors, which stack in the bar, or one alone without them.
static inline void Ui_Graph(const f64 *values, usz count, const UiProps *props)
{
    usz parts = 0;

    while (props->colors != nullptr && props->colors[parts] != nullptr)
    {
        parts++;
    }

    ECSValue *bars = Ui_SetTable(Ui_Add("graph", props), "value");

    for (usz i = 0; bars != nullptr && i < count; i++)
    {
        ECSValue *bar = Ui_AddItem(bars);

        if (bar != nullptr && parts <= 1)
        {
            ECSValue_SetNumber(bar, values[i]);
        }
        else if (bar != nullptr)
        {
            ECSValue_SetTable(bar);
        }

        for (usz j = 0; bar != nullptr && parts > 1 && j < parts; j++)
        {
            ECSValue *part = Ui_AddItem(bar);

            if (part != nullptr)
            {
                ECSValue_SetNumber(part, values[i * parts + j]);
            }
        }
    }
}

/// @brief Whether the element with an id was submitted since the last draw, which its macro took before in this UI_SHOW: Return in a field, a
/// number, a path or a search, a file chosen in a path's dialog, or the end of a slider's or a number's drag.
static inline bool Ui_Submitted(const char *id)
{
    return Ui__Noted(Ui_current->submitted, id);
}

/// @brief Whether an edit of the element with an id, which its macro took before in this UI_SHOW, ended without a value since the last draw: a field
/// or a number left with Escape, or elsewhere with an unchanged text, or Escape during the drag of a number, a slider, a curve, a gradient or a mark. The
/// element's props need onCancel = true.
static inline bool Ui_Cancelled(const char *id)
{
    return Ui__Noted(Ui_current->cancelled, id);
}

/// @brief Whether something was chosen in the list, table, tree, board or gradient with an id since the last draw, also what was chosen already, which its macro took before in this UI_SHOW.
static inline bool Ui_Selected(const char *id)
{
    return Ui__Noted(Ui_current->selected, id);
}

/// @brief Whether the macro of the element with an id changed its value before in this UI_SHOW: what it writes, such as a list's chosen item.
static inline bool Ui_Changed(const char *id)
{
    return Ui__Noted(Ui_current->changed, id);
}

/// @brief A selector, tabs or a dropdown: type is "selector", "tabs" or "dropdown". The choices end with nullptr, and selected is the chosen one's
/// number, from 1; 0 for none. A selector's or tabs' props may give labels, tooltips and choiceKeys, one for each choice: the labels show in place
/// of the choices' texts, and the tooltip over a choice shows its own text and keys.
static inline bool Ui_Choice(const char *type, i32 *selected, const char *const *choices, const UiProps *props)
{
    i32 was = *selected;
    *selected = (i32)ECSValue_GetInteger(ECSValue_GetTableField(Ui_Take(props->id, "onChange"), "value"), *selected);
    ECSValue *description = Ui_Add(type, props);
    Ui_SetNumber(description, "selected", *selected);
    ECSValue *list = Ui_SetTable(description, "choices");

    // a choice's tooltip and keys are lists as long as the choices, in the props, where an empty text is none
    ECSValue *described = Ui_NewField(description, "props");
    ECSValue *tooltips = props->tooltips != nullptr ? Ui_SetTable(described, "tooltips") : nullptr;
    ECSValue *keys = props->choiceKeys != nullptr ? Ui_SetTable(described, "keys") : nullptr;

    for (i32 i = 0; choices[i] != nullptr; i++)
    {
        if (tooltips != nullptr)
        {
            Ui_AddString(tooltips, props->tooltips[i] != nullptr ? props->tooltips[i] : "");
        }

        if (keys != nullptr)
        {
            Ui_AddString(keys, props->choiceKeys[i] != nullptr ? props->choiceKeys[i] : "");
        }

        if (props->labels != nullptr && props->labels[i] != nullptr)
        {
            ECSValue *label = Ui_AddItem(list);

            if (label != nullptr)
            {
                ECSValue_SetTable(label);
                Ui_AddSpans(label, props->labels[i], SIZE_MAX);
            }
        }
        else
        {
            Ui_AddString(list, choices[i]);
        }
    }

    return Ui__Note(Ui_current->changed, props->id, *selected != was);
}

/// @brief Copies a text into a buffer of a capacity, cut to fit, which always ends with a zero.
static inline void Ui_CopyText(char *buffer, usz capacity, const char *text)
{
    if (text == nullptr || capacity == 0)
    {
        return;
    }

    usz length = strlen(text) < capacity - 1 ? strlen(text) : capacity - 1;
    memmove(buffer, text, length);
    buffer[length] = '\0';
}

/// @brief A text in a buffer of a capacity, which a field, a path and a search take: each edit, then the submitted text, which UI_SUBMITTED reads.
/// @return Whether the text changed.
static inline bool Ui__TypedText(const char *type, char *buffer, usz capacity, const UiProps *props)
{
    // each take ends the one before, so the text is copied at once
    bool changed = Ui__CopyChanged(buffer, capacity, ECSValue_GetString(ECSValue_GetTableField(Ui_Take(props->id, "onChange"), "value"), nullptr));
    changed = Ui__CopyChanged(buffer, capacity, ECSValue_GetString(ECSValue_GetTableField(Ui__TakeSubmit(props->id), "value"), nullptr)) || changed;
    Ui_SetString(Ui_Add(type, props), "value", buffer);
    return Ui__Note(Ui_current->changed, props->id, changed);
}

/// @brief A text field, whose text is in a buffer of a capacity, which each edit changes. UI_SUBMITTED says whether Return was pressed in it.
/// With wrap or maxLines, it holds several lines, and Shift+Return starts a new one. UI_CANCELLED says whether the user left it without a text.
/// @return Whether the text changed.
static inline bool Ui_Field(char *buffer, usz capacity, const UiProps *props)
{
    Ui__Note(Ui_current->cancelled, props->id, Ui_Take(props->id, "onCancel") != nullptr);
    return Ui__TypedText("field", buffer, capacity, props);
}

/// @brief A path of a file in a buffer of a capacity, which each edit and the file dialog of its button change. UI_SUBMITTED says whether
/// Return was pressed in it, or a file was chosen.
/// @return Whether the path changed.
static inline bool Ui_Path(char *buffer, usz capacity, const UiProps *props)
{
    return Ui__TypedText("path", buffer, capacity, props);
}

/// @brief A search field, whose query is in a buffer of a capacity, which each edit and its clear button change. Ui_Matches tells which texts
/// match, and UI_SUBMITTED says whether Return was pressed in it.
/// @return Whether the query changed.
static inline bool Ui_Search(char *buffer, usz capacity, const UiProps *props)
{
    return Ui__TypedText("search", buffer, capacity, props);
}

/// @brief Whether a text matches a search, as ui.matches tells: each word of the query, whatever its case, is somewhere in it; an empty query matches
/// every text. Several texts of an item are joined with new lines, so that no word matches across two of them.
static inline bool Ui_Matches(const char *query, const char *text)
{
    for (const char *word = query; word != nullptr && *word != '\0';)
    {
        while (*word == ' ' || *word == '\t' || *word == '\n')
        {
            word++;
        }

        usz length = 0;

        while (word[length] != '\0' && word[length] != ' ' && word[length] != '\t' && word[length] != '\n')
        {
            length++;
        }

        bool found = length == 0;

        for (const char *at = text; !found && at != nullptr && *at != '\0'; at++)
        {
            usz i = 0;

            while (i < length && at[i] != '\0' && tolower((unsigned char)at[i]) == tolower((unsigned char)word[i]))
            {
                i++;
            }

            found = i == length;
        }

        if (!found)
        {
            return false;
        }

        word += length;
    }

    return true;
}

/// @brief A key combination, in a buffer of a capacity, which a click and a key press change, whatever the key runs; .asks asks first about one that runs something.
/// @return Whether it changed.
static inline bool Ui_Key(char *buffer, usz capacity, const UiProps *props)
{
    bool changed = Ui__CopyChanged(buffer, capacity, ECSValue_GetString(ECSValue_GetTableField(Ui_Take(props->id, "onChange"), "value"), nullptr));
    Ui_SetString(Ui_Add("key", props), "value", buffer);
    return Ui__Note(Ui_current->changed, props->id, changed);
}

/// @brief Opens a list, whose chosen item, from 1, is in selected; 0 for none. UI_CHANGED says whether a press chose another, and UI_SELECTED whether one chose any. A list whose
/// selected is nullptr chooses nothing: Tab goes through its items that a click acts on and what is in them, and the arrows scroll it.
static inline void Ui_OpenList(i32 *selected, const UiProps *props)
{
    if (selected == nullptr)
    {
        Ui_SetBool(Ui_Open("list", props), "chooses", false);
        return;
    }

    i32 was = *selected;
    *selected = (i32)ECSValue_GetInteger(ECSValue_GetTableField(Ui__TakeSelect(props->id), "value"), *selected);
    Ui__Note(Ui_current->changed, props->id, *selected != was);
    UiProps chosen = *props;
    chosen.selected = *selected;
    Ui_Open("list", &chosen);
}

/// @brief How many of count items are chosen.
static inline usz Ui__CountChosen(const bool *chosen, usz count)
{
    usz found = 0;

    for (usz i = 0; i < count; i++)
    {
        found += chosen[i] ? 1 : 0;
    }

    return found;
}

/// @brief Takes what a press chose in a list or a table of which several items may be chosen: the item alone, with Ctrl it is added or taken out, and
/// with Shift every item from the one chosen first to it.
/// @return Whether it changed the choice, which a press on the only chosen item does not.
static inline bool Ui__TakeChosen(i32 *selected, bool *chosen, usz count, const char *id)
{
    const ECSValue *chose = Ui__TakeSelect(id);
    i64 item = ECSValue_GetInteger(ECSValue_GetTableField(chose, "value"), 0);
    const char *how = ECSValue_GetString(ECSValue_GetTableField(chose, "how"), "");

    if (item < 1 || (usz)item > count)
    {
        return false;
    }

    if (strcmp(how, "toggle") == 0)
    {
        chosen[item - 1] = !chosen[item - 1];
        *selected = chosen[item - 1] ? (i32)item : *selected;

        // the first of those left stands for one that was taken out
        for (usz i = 0; i < count && (*selected < 1 || !chosen[*selected - 1]); i++)
        {
            *selected = chosen[i] ? (i32)(i + 1) : 0;
        }

        return true;
    }

    // the choice is the item, and with Shift those between; it stays when each of these was chosen, and as many were
    const ECSValue *between = strcmp(how, "range") == 0 ? ECSValue_GetTableField(chose, "between") : nullptr;
    const usz wasCount = Ui__CountChosen(chosen, count);
    const i32 was = *selected;
    bool stays = chosen[item - 1];

    for (usz i = 0; i < ECSValue_GetListCount(between); i++)
    {
        i64 other = ECSValue_GetInteger(ECSValue_GetListItem(between, i), 0);
        stays = stays && (other < 1 || (usz)other > count || chosen[other - 1]);
    }

    memset(chosen, 0, count * sizeof(*chosen));
    chosen[item - 1] = true;
    i32 first = 0;

    for (usz i = 0; i < ECSValue_GetListCount(between); i++)
    {
        i64 other = ECSValue_GetInteger(ECSValue_GetListItem(between, i), 0);

        if (other >= 1 && (usz)other <= count)
        {
            chosen[other - 1] = true;
            first = first == 0 ? (i32)other : first;
        }
    }

    // the first of those between that is there stands for them, and without one the item pressed does
    *selected = first != 0 ? first : (i32)item;

    return !stays || *selected != was || Ui__CountChosen(chosen, count) != wasCount;
}

/// @brief Writes the numbers of the chosen items into a list's or a table's description, the one chosen first before the others.
static inline void Ui__SetChosen(ECSValue *description, i32 selected, const bool *chosen, usz count)
{
    ECSValue *numbers = Ui_SetTable(description, "selected");
    ECSValue *item = selected >= 1 && (usz)selected <= count && chosen[selected - 1] ? Ui_AddItem(numbers) : nullptr;

    if (item != nullptr)
    {
        ECSValue_SetNumber(item, selected);
    }

    for (usz i = 0; i < count; i++)
    {
        item = chosen[i] && (i32)i + 1 != selected ? Ui_AddItem(numbers) : nullptr;

        if (item != nullptr)
        {
            ECSValue_SetNumber(item, (f64)(i + 1));
        }
    }
}

/// @brief Opens a list of which several items may be chosen, as Lua's whose selected is a list. chosen says of each of the list's count items whether it
/// is, and selected is the one chosen first, from 1, which the arrows and Shift go on from; 0 for none. A press writes both, and UI_CHANGED says so.
static inline void Ui_OpenListMany(i32 *selected, bool *chosen, usz count, const UiProps *props)
{
    Ui__Note(Ui_current->changed, props->id, Ui__TakeChosen(selected, chosen, count, props->id));
    Ui__SetChosen(Ui_Open("list", props), *selected, chosen, count);
}

/// @brief Opens a section: a heading of a title with an arrow, over the next descriptions, until Ui_Close. Whether it is open is in open, which a
/// click on the heading changes; ui leaves out its children while it is closed, so the plugin may skip describing them. Its props need an id.
/// @return Whether a click changed open, which UI_CHANGED says too.
static inline bool Ui_OpenSection(bool *open, const char *title, const UiProps *props)
{
    ECSValue *description = nullptr;

    // without a place for open, ui keeps whether the section is open, in the panel's saved state
    if (open == nullptr)
    {
        description = Ui_Open("section", props);
        Ui_SetLabel(description, "value", title, props->spans);
        return false;
    }

    bool was = *open;
    *open = ECSValue_GetBool(ECSValue_GetTableField(Ui_Take(props->id, "onChange"), "value"), *open);
    description = Ui_Open("section", props);
    Ui_SetLabel(description, "value", title, props->spans);
    Ui_SetBool(description, "open", *open);
    return Ui__Note(Ui_current->changed, props->id, *open != was);
}

/// @brief A property: a label and the control that its block holds, at the row's right edge.
static inline void Ui_OpenProperty(const char *label, const UiProps *props)
{
    Ui_SetLabel(Ui_Open("property", props), "value", label, props->spans);
}

/// @brief A notice of a kind, "info", "done", "warning" or "error": its icon, its text in its colour, and the elements of its block at its right.
static inline void Ui_OpenNotice(const char *kind, const char *text, const UiProps *props)
{
    ECSValue *description = Ui_Open("notice", props);
    Ui_SetString(description, "kind", kind);
    Ui_SetLabel(description, "value", text, props->spans);
}

/// @brief A colour, "#RRGGBB" or "#RRGGBBAA", in a buffer of a capacity: a swatch, whose picker a click opens, and a field of its code, where a typed code and Return
/// change it; 10 bytes hold any. It needs an id. An empty buffer shows an empty swatch and field.
/// @return Whether it changed.
static inline bool Ui_Color(char *buffer, usz capacity, const UiProps *props)
{
    bool changed = Ui__CopyChanged(buffer, capacity, ECSValue_GetString(ECSValue_GetTableField(Ui_Take(props->id, "onChange"), "value"), nullptr));
    Ui_SetString(Ui_Add("color", props), "value", buffer);
    return Ui__Note(Ui_current->changed, props->id, changed);
}

/// @brief The item of a list or the row of a table that was clicked, or given Return without onOpen, from 1, or 0 if none was. Its props need onClick = true.
static inline i32 Ui_ClickedItem(const char *id)
{
    return (i32)ECSValue_GetInteger(ECSValue_GetTableField(Ui_Take(id, "onClick"), "value"), 0);
}

/// @brief The click on the column or row with an id, whose props have onClick = true, since the last draw: its press's place in a row of quick presses, 2 for a double
/// click and 1 for a key, or 0 if it was not clicked.
static inline i32 Ui_Clicks(const char *id)
{
    return (i32)ECSValue_GetInteger(ECSValue_GetTableField(Ui_Take(id, "onClick"), "value"), 0);
}

/// @brief The item of a list or the row of a table that was opened, with a double click or Return, from 1, or 0 if none was. Its props need onOpen = true.
static inline i32 Ui_Opened(const char *id)
{
    return (i32)ECSValue_GetInteger(ECSValue_GetTableField(Ui_Take(id, "onOpen"), "value"), 0);
}

/// @brief Whether a panel's dropdown that opens a menu of the tool's own in place of its choices was clicked, or given Return. Its props need onOpen = true.
/// @param retX The place below the dropdown, for ECSPanel_OpenMenuAt; written only when it was opened
static inline bool Ui_OpenedDropdown(const char *id, f32 *retX, f32 *retY)
{
    const ECSValue *place = Ui_Take(id, "onOpen");
    if (place == nullptr)
        return false;
    *retX = (f32)ECSValue_GetNumber(ECSValue_GetTableField(place, "x"), 0.0);
    *retY = (f32)ECSValue_GetNumber(ECSValue_GetTableField(place, "y"), 0.0);
    return true;
}

/// @brief Describes a table of columns and rows, and gives its description, or nullptr if memory runs out.
static inline ECSValue *Ui__AddTable(const UiColumn *columns, const char *const *cells, usz rowCount, const UiProps *props)
{
    ECSValue *description = Ui_Add("table", props);
    ECSValue *columnList = Ui_SetTable(description, "columns");
    ECSValue *rowList = Ui_SetTable(description, "rows");
    usz columnCount = 0;

    for (; columns[columnCount].id != nullptr; columnCount++)
    {
        ECSValue *column = Ui_AddItem(columnList);

        if (column != nullptr)
        {
            ECSValue_SetTable(column);
            Ui_SetString(column, "id", columns[columnCount].id);
            Ui_SetString(column, "title", columns[columnCount].title);

            if (columns[columnCount].width > 0.0)
            {
                Ui_SetNumber(column, "width", columns[columnCount].width);
            }
        }
    }

    for (usz row = 0; row < rowCount; row++)
    {
        ECSValue *values = Ui_AddItem(rowList);

        if (values != nullptr)
        {
            ECSValue_SetTable(values);
        }

        for (usz column = 0; values != nullptr && column < columnCount; column++)
        {
            Ui_SetString(values, columns[column].id, cells[row * columnCount + column]);
        }
    }

    return description;
}

/// @brief A table: its columns, which end with one whose id is nullptr, and its rows' cells, a text for each column, row after row. The chosen row,
/// from 1, is in selected; 0 for none. The props' sort and ascending show the arrow of the column the rows are sorted by; the plugin sorts the rows.
/// @return Whether a press chose another row.
static inline bool Ui_Table(i32 *selected, const UiColumn *columns, const char *const *cells, usz rowCount, const UiProps *props)
{
    i32 was = *selected;
    *selected = (i32)ECSValue_GetInteger(ECSValue_GetTableField(Ui__TakeSelect(props->id), "value"), *selected);
    UiProps chosen = *props;
    chosen.selected = *selected;
    (void)Ui__AddTable(columns, cells, rowCount, &chosen);
    return Ui__Note(Ui_current->changed, props->id, *selected != was);
}

/// @brief A table of which several rows may be chosen: chosen says of each row whether it is, and selected is the one chosen first, as Ui_OpenListMany's.
/// @return Whether a press changed the choice.
static inline bool Ui_TableMany(i32 *selected, bool *chosen, const UiColumn *columns, const char *const *cells, usz rowCount, const UiProps *props)
{
    bool changed = Ui__TakeChosen(selected, chosen, rowCount, props->id);
    Ui__SetChosen(Ui__AddTable(columns, cells, rowCount, props), *selected, chosen, rowCount);
    return Ui__Note(Ui_current->changed, props->id, changed);
}

/// @brief The id of the column whose title of the table with an id was clicked since the last draw, or nullptr. It is valid until the next take.
/// The table's props need onSort = true.
static inline const char *Ui_Sorted(const char *id)
{
    return ECSValue_GetString(ECSValue_GetTableField(Ui_Take(id, "onSort"), "value"), nullptr);
}

/// @brief Takes the bar of the graph with an id that the pointer came over since the last draw into bar: its number, from 1, or 0 once the pointer is
/// over none. The graph's props need onHover = true.
/// @return Whether the pointer came over another bar, or left the graph.
static inline bool Ui_Hovered(const char *id, i32 *bar)
{
    const ECSValue *taken = Ui_Take(id, "onHover");

    if (taken == nullptr)
    {
        return false;
    }

    *bar = (i32)ECSValue_GetInteger(ECSValue_GetTableField(taken, "value"), 0);
    return true;
}

/// @brief Finds the node of an id among nodes and their children, or nullptr.
static inline const UiTreeNode *Ui_FindTreeNode(const UiTreeNode *nodes, const char *id)
{
    for (const UiTreeNode *node = nodes; id != nullptr && node != nullptr && node->id != nullptr; node++)
    {
        const UiTreeNode *found = strcmp(node->id, id) == 0 ? node : Ui_FindTreeNode(node->children, id);

        if (found != nullptr)
        {
            return found;
        }
    }

    return nullptr;
}

/// @brief Adds the descriptions of tree nodes to a list, and the ids of the open ones to a table of them.
static inline void Ui_AddTreeNodes(ECSValue *list, ECSValue *open, const UiTreeNode *nodes)
{
    for (const UiTreeNode *node = nodes; node->id != nullptr; node++)
    {
        ECSValue *item = Ui_AddItem(list);

        if (item == nullptr)
        {
            return;
        }

        ECSValue_SetTable(item);
        Ui_SetString(item, "id", node->id);
        Ui_SetLabel(item, "label", node->label, node->spans);
        Ui_SetString(item, "color", node->color);
        Ui_SetString(item, "name", node->name);

        if (node->children != nullptr)
        {
            Ui_AddTreeNodes(Ui_SetTable(item, "children"), open, node->children);
        }

        if (node->marks != nullptr)
        {
            ECSValue *marks = Ui_SetTable(item, "marks");

            for (const UiTreeMark *mark = node->marks; mark->id != nullptr; mark++)
            {
                ECSValue *described = Ui_AddItem(marks);

                if (described == nullptr)
                {
                    break;
                }

                ECSValue_SetTable(described);
                Ui_SetString(described, "id", mark->id);
                Ui_SetLabel(described, "label", mark->label, mark->spans);
                Ui_SetBool(described, "on", mark->on != nullptr && *mark->on);
                Ui_SetString(described, "tooltip", mark->tooltip);
                Ui_SetString(described, "keys", mark->keys);
            }
        }

        if (node->open != nullptr && *node->open)
        {
            Ui_SetBool(open, node->id, true);
        }
    }
}

/// @brief Finds the mark of an id among a node's marks, or nullptr.
static inline const UiTreeMark *Ui_FindTreeMark(const UiTreeNode *node, const char *id)
{
    for (const UiTreeMark *mark = node != nullptr ? node->marks : nullptr; id != nullptr && mark != nullptr && mark->id != nullptr; mark++)
    {
        if (strcmp(mark->id, id) == 0)
        {
            return mark;
        }
    }

    return nullptr;
}

/// @brief Takes the node of a tree that was opened or closed since the last draw into its open, and the mark that was turned into its on.
/// @return Whether it wrote another value into either.
static inline bool Ui__TakeTurned(const UiTreeNode *nodes, const char *id)
{
    bool changed = false;
    const ECSValue *toggled = Ui_Take(id, "onToggle");
    const UiTreeNode *opened = Ui_FindTreeNode(nodes, ECSValue_GetString(ECSValue_GetTableField(toggled, "value"), nullptr));

    if (opened != nullptr && opened->open != nullptr)
    {
        bool open = ECSValue_GetBool(ECSValue_GetTableField(toggled, "open"), false);
        changed = open != *opened->open;
        *opened->open = open;
    }

    const ECSValue *marked = Ui_Take(id, "onMark");
    const UiTreeMark *mark = Ui_FindTreeMark(Ui_FindTreeNode(nodes, ECSValue_GetString(ECSValue_GetTableField(marked, "value"), nullptr)),
                                             ECSValue_GetString(ECSValue_GetTableField(marked, "mark"), nullptr));

    if (mark != nullptr && mark->on != nullptr)
    {
        bool on = ECSValue_GetBool(ECSValue_GetTableField(marked, "on"), false);
        changed = changed || on != *mark->on;
        *mark->on = on;
    }

    return changed;
}

/// @brief A tree of nodes, which end with one whose id is nullptr, which builds only the rows in view and near it. selected points to the chosen node's id, one of the nodes' own, or nullptr; a
/// click on a node's arrow writes its new state into its open, and a click on a node's mark writes its new state into its on.
/// @return Whether it wrote another value into any of them: another chosen node, a node opened or closed, or a mark turned, which UI_CHANGED says too.
static inline bool Ui_Tree(const char **selected, const UiTreeNode *nodes, const UiProps *props)
{
    const UiTreeNode *chosen = Ui_FindTreeNode(nodes, ECSValue_GetString(ECSValue_GetTableField(Ui__TakeSelect(props->id), "value"), nullptr));
    bool changed = chosen != nullptr && chosen->id != *selected;
    *selected = chosen != nullptr ? chosen->id : *selected;
    changed = Ui__TakeTurned(nodes, props->id) || changed;
    ECSValue *description = Ui_Add("tree", props);
    Ui_SetString(description, "selected", *selected);
    Ui_AddTreeNodes(Ui_SetTable(description, "nodes"), Ui_SetTable(description, "open"), nodes);
    return Ui__Note(Ui_current->changed, props->id, changed);
}

/// @brief Whether a node is chosen, in a tree of which several may be.
static inline bool Ui__IsChosen(const UiTreeNode *node)
{
    return node != nullptr && node->chosen != nullptr && *node->chosen;
}

/// @brief How many nodes among nodes and their children are chosen; with clear, it takes them out.
static inline usz Ui__CountChosenNodes(const UiTreeNode *nodes, bool clear)
{
    usz found = 0;

    for (const UiTreeNode *node = nodes; node != nullptr && node->id != nullptr; node++)
    {
        if (Ui__IsChosen(node))
        {
            found++;
            *node->chosen = !clear;
        }

        found += Ui__CountChosenNodes(node->children, clear);
    }

    return found;
}

/// @brief The first chosen node among nodes and their children, in the order they show, or nullptr.
static inline const UiTreeNode *Ui__FirstChosenNode(const UiTreeNode *nodes)
{
    const UiTreeNode *found = nullptr;

    for (const UiTreeNode *node = nodes; found == nullptr && node != nullptr && node->id != nullptr; node++)
    {
        found = Ui__IsChosen(node) ? node : Ui__FirstChosenNode(node->children);
    }

    return found;
}

/// @brief Adds the ids of the chosen nodes among nodes and their children to a list, but one, which stands before them.
static inline void Ui__AddChosenNodes(ECSValue *list, const UiTreeNode *nodes, const char *but)
{
    for (const UiTreeNode *node = nodes; node != nullptr && node->id != nullptr; node++)
    {
        if (Ui__IsChosen(node) && (but == nullptr || strcmp(node->id, but) != 0))
        {
            Ui_AddString(list, node->id);
        }

        Ui__AddChosenNodes(list, node->children, but);
    }
}

/// @brief Takes what a press chose in a tree of which several nodes may be chosen, as Ui__TakeChosen does in a list.
/// @return Whether it changed the choice.
static inline bool Ui__TakeChosenNodes(const char **selected, const UiTreeNode *nodes, const char *id)
{
    const ECSValue *chose = Ui__TakeSelect(id);
    const UiTreeNode *pressed = Ui_FindTreeNode(nodes, ECSValue_GetString(ECSValue_GetTableField(chose, "value"), nullptr));
    const char *how = ECSValue_GetString(ECSValue_GetTableField(chose, "how"), "");

    if (pressed == nullptr || pressed->chosen == nullptr)
    {
        return false;
    }

    if (strcmp(how, "toggle") == 0)
    {
        *pressed->chosen = !*pressed->chosen;
        *selected = *pressed->chosen ? pressed->id : *selected;

        // the first of those left stands for one that was taken out
        if (!Ui__IsChosen(Ui_FindTreeNode(nodes, *selected)))
        {
            const UiTreeNode *first = Ui__FirstChosenNode(nodes);
            *selected = first != nullptr ? first->id : nullptr;
        }

        return true;
    }

    // the choice is the node, and with Shift those between; it stays when each of these was chosen, and as many were
    const ECSValue *between = strcmp(how, "range") == 0 ? ECSValue_GetTableField(chose, "between") : nullptr;
    const char *was = *selected;
    bool stays = *pressed->chosen;

    for (usz i = 0; i < ECSValue_GetListCount(between); i++)
    {
        const UiTreeNode *node = Ui_FindTreeNode(nodes, ECSValue_GetString(ECSValue_GetListItem(between, i), nullptr));
        stays = stays && (node == nullptr || node->chosen == nullptr || *node->chosen);
    }

    const usz wasCount = Ui__CountChosenNodes(nodes, true);
    *pressed->chosen = true;
    const UiTreeNode *first = nullptr;

    for (usz i = 0; i < ECSValue_GetListCount(between); i++)
    {
        const UiTreeNode *node = Ui_FindTreeNode(nodes, ECSValue_GetString(ECSValue_GetListItem(between, i), nullptr));

        if (node != nullptr && node->chosen != nullptr)
        {
            *node->chosen = true;
            first = first == nullptr ? node : first;
        }
    }

    // the first of those between that may be chosen stands for them, and without one the node pressed does
    *selected = first != nullptr ? first->id : pressed->id;
    return !stays || was == nullptr || strcmp(was, *selected) != 0 || Ui__CountChosenNodes(nodes, false) != wasCount;
}

/// @brief A tree as Ui_Tree's of which several nodes may be chosen: each node's chosen says whether it is, and selected points to the id of the one
/// chosen first, which the arrows and Shift go on from, or nullptr.
/// @return Whether it wrote another value into any of them, as Ui_Tree says.
static inline bool Ui_TreeMany(const char **selected, const UiTreeNode *nodes, const UiProps *props)
{
    bool changed = Ui__TakeChosenNodes(selected, nodes, props->id);
    changed = Ui__TakeTurned(nodes, props->id) || changed;
    ECSValue *description = Ui_Add("tree", props);
    ECSValue *ids = Ui_SetTable(description, "selected");
    const UiTreeNode *first = Ui_FindTreeNode(nodes, *selected);

    if (Ui__IsChosen(first))
    {
        Ui_AddString(ids, first->id);
    }

    Ui__AddChosenNodes(ids, nodes, *selected);
    Ui_AddTreeNodes(Ui_SetTable(description, "nodes"), Ui_SetTable(description, "open"), nodes);
    return Ui__Note(Ui_current->changed, props->id, changed);
}

/// @brief The id of the node of the tree with an id that was clicked, or given Return without onOpen, one of the nodes' own, or nullptr if none
/// was. The tree's props need onClick = true.
static inline const char *Ui_ClickedNode(const char *id, const UiTreeNode *nodes)
{
    const UiTreeNode *node = Ui_FindTreeNode(nodes, ECSValue_GetString(ECSValue_GetTableField(Ui_Take(id, "onClick"), "value"), nullptr));
    return node != nullptr ? node->id : nullptr;
}

/// @brief The id of the node of the tree with an id that was opened, with a double click or Return, one of the nodes' own, or nullptr if none was.
/// The tree's props need onOpen = true.
static inline const char *Ui_OpenedNode(const char *id, const UiTreeNode *nodes)
{
    const UiTreeNode *node = Ui_FindTreeNode(nodes, ECSValue_GetString(ECSValue_GetTableField(Ui_Take(id, "onOpen"), "value"), nullptr));
    return node != nullptr ? node->id : nullptr;
}

/// @brief Whether the user is done with the name that a tree's renaming asks for, since the last draw, and the name in a buffer of a capacity, or an
/// empty text when the user left it as it was. The plugin then takes renaming away.
static inline bool Ui_Renamed(const char *id, char *buffer, usz capacity)
{
    const ECSValue *renamed = Ui_Take(id, "onRename");

    if (renamed == nullptr || capacity == 0)
    {
        return false;
    }

    buffer[0] = '\0';
    Ui__CopyChanged(buffer, capacity, ECSValue_GetString(ECSValue_GetTableField(renamed, "name"), nullptr));
    return true;
}

/// @brief Copies what a callback got into the Ui's kept values under a name, as a take is valid only until the next, and gives the copy, valid until
/// UI_SHOW ends, or nullptr if nothing was taken.
static inline const ECSValue *Ui__Keep(const ECSValue *taken, const char *name)
{
    ECSValue *copy = taken != nullptr ? Ui_NewField(Ui_current->kept, name) : nullptr;

    if (copy == nullptr || ECSValue_Copy(copy, taken) != SHUResult_Ok)
    {
        return nullptr;
    }

    return copy;
}

/// @brief The name of a board's kept take for its blocks: the depth of its blocks, so a board in a block keeps its own.
static inline const char *Ui__BoardKey(char *buffer, usz capacity, const char *callback)
{
    snprintf(buffer, capacity, "%s:%zu", callback, Ui_current->depth);
    return buffer;
}

/// @brief Whether an id is chosen after what a board kept of a choice: a press chooses it alone, a toggle turns it, and a range chooses those between.
static inline bool Ui__ChosenAfter(const ECSValue *chose, const char *id, bool was)
{
    if (ECSValue_GetType(chose) != ECSValueType_Table)
    {
        return was;
    }

    const char *value = ECSValue_GetString(ECSValue_GetTableField(chose, "value"), nullptr);
    const char *how = ECSValue_GetString(ECSValue_GetTableField(chose, "how"), "");
    bool pressed = value != nullptr && id != nullptr && strcmp(value, id) == 0;

    if (strcmp(how, "toggle") == 0)
    {
        return pressed ? !was : was;
    }

    if (strcmp(how, "range") != 0)
    {
        return pressed;
    }

    const ECSValue *between = ECSValue_GetTableField(chose, "between");
    bool among = false;

    for (usz i = 0; i < ECSValue_GetListCount(between); i++)
    {
        const char *other = ECSValue_GetString(ECSValue_GetListItem(between, i), nullptr);
        among = among || (other != nullptr && id != nullptr && strcmp(other, id) == 0);
    }

    return among;
}

/// @brief Describes a board's arrows, and writes whether each is chosen from the choice that the board kept.
static inline void Ui__AddArrows(ECSValue *description, const UiArrow *arrows, const char *id)
{
    ECSValue *list = arrows != nullptr ? Ui_SetTable(description, "arrows") : nullptr;
    char key[32];
    const ECSValue *chose = ECSValue_GetTableField(Ui_current->kept, Ui__BoardKey(key, sizeof(key), "onSelect"));

    for (usz i = 0; arrows != nullptr && arrows[i].id != nullptr; i++)
    {
        const UiArrow *arrow = &arrows[i];

        if (arrow->chosen != nullptr)
        {
            bool now = Ui__ChosenAfter(chose, arrow->id, *arrow->chosen);
            Ui__Note(Ui_current->changed, id, now != *arrow->chosen);
            *arrow->chosen = now;
        }

        ECSValue *item = Ui_AddItem(list);
        ECSValue_SetTable(item);
        Ui_SetString(item, "id", arrow->id);
        Ui_SetString(item, "from", arrow->from);
        Ui_SetString(item, "to", arrow->to);
        Ui_SetString(item, "label", arrow->label);
        Ui_SetString(item, "color", arrow->color);
        Ui_SetString(item, "tooltip", arrow->tooltip);
        Ui_SetBool(item, "chosen", arrow->chosen != nullptr && *arrow->chosen);
    }
}

/// @brief Opens a board: blocks at their places, which the view moves and zooms, wires between their pins and its props' arrows between the blocks, until Ui_Close; the next
/// descriptions are its blocks, which Ui_OpenBlock opens, and its frames, which Ui_Frame describes. It takes what the board got, a choice and a move, which its blocks apply to their places
/// and to whether they are chosen. Its props need an id, which keeps the view.
static inline void Ui_OpenBoard(const UiWire *wires, const UiProps *props)
{
    ECSValue *description = Ui_Open("board", props);
    ECSValue *list = Ui_SetTable(description, "wires");

    for (usz i = 0; wires != nullptr && wires[i].from != nullptr; i++)
    {
        ECSValue *wire = Ui_AddItem(list);
        ECSValue_SetTable(wire);
        Ui_SetString(wire, "from", wires[i].from);
        Ui_SetString(wire, "to", wires[i].to);
        Ui_SetString(wire, "color", wires[i].color);
    }

    // each take is kept at once, as the next take ends it, under the depth of the board's blocks, which read them after the takes of their own elements; the
    // board's id, as ui knows it, is kept so too, for the blocks to note it when they change
    char key[32];
    bool chose = Ui__Keep(Ui__TakeSelect(props->id), Ui__BoardKey(key, sizeof(key), "onSelect")) != nullptr;
    bool moved = Ui__Keep(Ui_Take(props->id, "onMove"), Ui__BoardKey(key, sizeof(key), "onMove")) != nullptr;
    Ui_SetString(Ui_current->kept, Ui__BoardKey(key, sizeof(key), "id"), props->id != nullptr ? Ui__Scoped(props->id) : "");

    // a board before this one at the same depth kept its own, which this one's blocks must not read
    ECSValue *stale = chose ? nullptr : Ui_NewField(Ui_current->kept, Ui__BoardKey(key, sizeof(key), "onSelect"));

    if (stale != nullptr)
    {
        ECSValue_SetNil(stale);
    }

    stale = moved ? nullptr : Ui_NewField(Ui_current->kept, Ui__BoardKey(key, sizeof(key), "onMove"));

    if (stale != nullptr)
    {
        ECSValue_SetNil(stale);
    }

    Ui__AddArrows(description, props->arrows, props->id);
}

/// @brief What the board that is open got for one of its blocks or frames by its props' id: its new place in x and y, and for a frame its new size in
/// width and height, from a move, and whether it is chosen in chosen, from a choice. width and height may be nullptr, for a block.
/// @return Whether any of them changed, which it notes for UI_CHANGED of the block or the frame, and of the board.
static inline bool Ui__BoardItem(f64 *x, f64 *y, f64 *width, f64 *height, bool *chosen, const UiProps *props)
{
    f64 wasX = *x, wasY = *y, wasWidth = width != nullptr ? *width : 0.0, wasHeight = height != nullptr ? *height : 0.0;
    bool was = *chosen;
    char key[32];
    const ECSValue *kept = Ui_current->kept;
    const ECSValue *place = ECSValue_GetTableField(ECSValue_GetTableField(ECSValue_GetTableField(kept, Ui__BoardKey(key, sizeof(key), "onMove")), "value"), props->id);
    const ECSValue *chose = ECSValue_GetTableField(kept, Ui__BoardKey(key, sizeof(key), "onSelect"));
    *x = ECSValue_GetNumber(ECSValue_GetTableField(place, "x"), *x);
    *y = ECSValue_GetNumber(ECSValue_GetTableField(place, "y"), *y);

    if (width != nullptr && height != nullptr)
    {
        *width = ECSValue_GetNumber(ECSValue_GetTableField(place, "width"), *width);
        *height = ECSValue_GetNumber(ECSValue_GetTableField(place, "height"), *height);
    }

    *chosen = Ui__ChosenAfter(chose, props->id, *chosen);

    bool resized = width != nullptr && height != nullptr && (*width != wasWidth || *height != wasHeight);
    bool changed = *x != wasX || *y != wasY || resized || *chosen != was;
    const char *board = ECSValue_GetString(ECSValue_GetTableField(kept, Ui__BoardKey(key, sizeof(key), "id")), "");

    if (changed && board[0] != '\0')
    {
        Ui_SetBool(Ui_current->changed, board, true);
    }

    return Ui__Note(Ui_current->changed, props->id, changed);
}

/// @brief Opens a block of the board that is open: a title bar of its props' title, in their colour, over the next descriptions, until Ui_Close, at x, y
/// of the board. A drag of the board's blocks or an arrow writes their new places in x and y, and a press, a Ctrl click or a rectangle writes whether
/// it is chosen in chosen. Its props need an id.
/// @return Whether its place or its choice changed, which UI_CHANGED says too; UI_CHANGED of the board says whether any did.
static inline bool Ui_OpenBlock(f64 *x, f64 *y, bool *chosen, const UiProps *props)
{
    bool changed = Ui__BoardItem(x, y, nullptr, nullptr, chosen, props);
    ECSValue *description = Ui_Open("block", props);
    Ui_SetNumber(description, "x", *x);
    Ui_SetNumber(description, "y", *y);
    Ui_SetBool(description, "chosen", *chosen);
    return changed;
}

/// @brief Describes a frame of the board that is open: a titled box behind the blocks, of its props' title and colour, at x, y of the board and of
/// width and height. A drag of its title bar writes its new place in x and y, as the blocks wholly inside it write theirs, a drag of its corner its
/// new size in width and height, and a press or a Ctrl click on its title bar writes whether it is chosen in chosen. Its props need an id.
/// @return Whether its place, its size or its choice changed, which UI_CHANGED says too.
static inline bool Ui_Frame(f64 *x, f64 *y, f64 *width, f64 *height, bool *chosen, const UiProps *props)
{
    bool changed = Ui__BoardItem(x, y, width, height, chosen, props);
    UiProps sized = *props;
    sized.width = *width;
    sized.height = *height;
    ECSValue *description = Ui_Add("frame", &sized);
    Ui_SetNumber(description, "x", *x);
    Ui_SetNumber(description, "y", *y);
    Ui_SetBool(description, "chosen", *chosen);
    return changed;
}

/// @brief A pin of a block, where the board's wires leave and arrive, anywhere in the block; its props' onDrag drags it, with its id as the item,
/// and their onDragOver and onDrop take a wire, as another element's.
static inline void Ui_Pin(const char *id, const UiProps *props)
{
    Ui_SetString(Ui_Add("pin", props), "value", id);
}

/// @brief The id of the block of the board with an id that was opened, with a double click or Return, or nullptr if none was; valid until UI_SHOW ends.
/// The board's props need onOpen = true.
static inline const char *Ui_OpenedBlock(const char *id)
{
    return ECSValue_GetString(ECSValue_GetTableField(Ui__Keep(Ui_Take(id, "onOpen"), "onOpen"), "value"), nullptr);
}

/// @brief The id of the mark of the timeline with an id whose flag was pressed since the last draw, or nullptr; valid until UI_SHOW ends.
static inline const char *Ui_SelectedMark(const char *id)
{
    return ECSValue_GetString(ECSValue_GetTableField(Ui__Keep(Ui_Take(id, "onSelect"), "onSelect"), "value"), nullptr);
}

/// @brief Whether a drag from a block's edge made an arrow on the board with an id since the last draw: the block it left, the one it reached, or nullptr
/// beside the blocks, and the place of its release in the board's units. The board's props need onConnect = true; the ids are valid until UI_SHOW ends.
static inline bool Ui_Connected(const char *id, const char **retFrom, const char **retTo, f64 *retX, f64 *retY)
{
    const ECSValue *got = Ui__Keep(Ui_Take(id, "onConnect"), "onConnect");

    if (got == nullptr)
    {
        return false;
    }

    *retFrom = ECSValue_GetString(ECSValue_GetTableField(got, "from"), nullptr);
    *retTo = ECSValue_GetString(ECSValue_GetTableField(got, "to"), nullptr);
    *retX = ECSValue_GetNumber(ECSValue_GetTableField(got, "x"), 0.0);
    *retY = ECSValue_GetNumber(ECSValue_GetTableField(got, "y"), 0.0);
    return true;
}

#pragma endregion Elements

#define UI__JOIN2(first, second) first##second
#define UI__JOIN(first, second) UI__JOIN2(first, second)
#define UI__LATCH UI__JOIN(ui_latch_, __LINE__)

/// @brief Describes a panel's elements in its block, and shows them after it: UI_SHOW(&ui, panel, surface) { UI_COLUMN() { ... } }. Call it from the panel's Draw.
#define UI_SHOW(ui, panel, surface) for (int UI__LATCH = (Ui_Begin((ui), (panel)), 0); UI__LATCH < 1; UI__LATCH++, Ui_End(surface))

/// @brief Describes elements of a panel in its block, as UI_SHOW does, and gives the first as a description in place of showing it:
/// UI_DESCRIBE(&ui, panel, description) { UI_COLUMN() { ... } }. Their macros take what their callbacks got in the panel, so the plugin that shows
/// the panel builds them with ui.build in its draw, such as the viewer for a view (OpenECS-std DESIGN 30).
#define UI_DESCRIBE(ui, panel, description) for (int UI__LATCH = (Ui_Begin((ui), (panel)), 0); UI__LATCH < 1; UI__LATCH++, Ui_EndInto(description))

/// @brief Containers: their blocks hold their children. The props are designated initializers of UiProps: UI_COLUMN(.padding = 8, .gap = 4) { ... }.
#define UI_COLUMN(...) for (int UI__LATCH = (Ui_Open("column", &(UiProps){__VA_ARGS__}), 0); UI__LATCH < 1; UI__LATCH++, Ui_Close())
#define UI_ROW(...) for (int UI__LATCH = (Ui_Open("row", &(UiProps){__VA_ARGS__}), 0); UI__LATCH < 1; UI__LATCH++, Ui_Close())
#define UI_SCROLL(...) for (int UI__LATCH = (Ui_Open("scroll", &(UiProps){__VA_ARGS__}), 0); UI__LATCH < 1; UI__LATCH++, Ui_Close())
#define UI_PROPERTY(label, ...) for (int UI__LATCH = (Ui_OpenProperty((label), &(UiProps){__VA_ARGS__}), 0); UI__LATCH < 1; UI__LATCH++, Ui_Close())
#define UI_NOTICE(kind, text, ...) for (int UI__LATCH = (Ui_OpenNotice((kind), (text), &(UiProps){__VA_ARGS__}), 0); UI__LATCH < 1; UI__LATCH++, Ui_Close())

/// @brief A section: its children under a heading, whose click opens and closes it, which open says; nullptr leaves that to ui.
#define UI_SECTION(open, title, ...) for (int UI__LATCH = (Ui_OpenSection((open), (title), &(UiProps){__VA_ARGS__}), 0); UI__LATCH < 1; UI__LATCH++, Ui_Close())
#define UI_BOARD(wires, ...) for (int UI__LATCH = (Ui_OpenBoard((wires), &(UiProps){__VA_ARGS__}), 0); UI__LATCH < 1; UI__LATCH++, Ui_Close())
#define UI_BLOCK(x, y, chosen, ...) for (int UI__LATCH = (Ui_OpenBlock((x), (y), (chosen), &(UiProps){__VA_ARGS__}), 0); UI__LATCH < 1; UI__LATCH++, Ui_Close())
/// @brief Describes its block in a scope of an id, as Lua's ui.scope: the ids of the props and the keys of UI_STATE in it start with the id and a
/// dot, after the scopes around it, so a component that a helper function describes twice in a panel keeps its ids apart. The macros that take
/// an id, such as UI_CHANGED, take it as the block gave it. A break or return in the block leaves the scope open, as for the containers.
#define UI_SCOPE(id) for (usz UI__LATCH = Ui__EnterScope(id) + 1; UI__LATCH != 0; Ui__LeaveScope(UI__LATCH - 1), UI__LATCH = 0)

/// @brief A component's state, as Lua's ui.state: a Type that ui keeps in the panel or popup under the scope and the key while each show asks for it,
/// made of the designated initializers after the key the first time, and dropped at the first show that does not ask. It is valid until the next
/// draw, so a helper takes it again at each draw.
#define UI_STATE(type, key, ...) ((type *)Ui_State((key), sizeof(type), &(type){__VA_ARGS__}, false))

/// @brief UI_STATE whose bytes a panel of Ui_PanelType saves with its state and gives back when it opens.
#define UI_SAVED_STATE(type, key, ...) ((type *)Ui_State((key), sizeof(type), &(type){__VA_ARGS__}, true))

/// @brief A list whose children are its items: selected points to the chosen item's number, from 1, which a press changes. UI_CLICKED_ITEM gives a clicked item.
/// UI_LIST_MANY is one of which several items may be chosen: chosen points to a bool for each of its count items, and selected to the one chosen first.
#define UI_LIST_MANY(selected, chosen, count, ...) for (int UI__LATCH = (Ui_OpenListMany((selected), (chosen), (count), &(UiProps){__VA_ARGS__}), 0); UI__LATCH < 1; UI__LATCH++, Ui_Close())
#define UI_LIST(selected, ...) for (int UI__LATCH = (Ui_OpenList((selected), &(UiProps){__VA_ARGS__}), 0); UI__LATCH < 1; UI__LATCH++, Ui_Close())

/// @brief Elements without children. Those that take a pointer write what the user changed into it, and give whether it changed.
#define UI_TEXT(text, ...) Ui_Text((text), &(UiProps){__VA_ARGS__})
#define UI_SPANS(spans, count, ...) Ui_Spans((spans), (count), &(UiProps){__VA_ARGS__})
#define UI_BUTTON(label, ...) Ui_Button((label), &(UiProps){__VA_ARGS__})
#define UI_TOGGLE(on, ...) Ui_Toggle((on), &(UiProps){__VA_ARGS__})
#define UI_SLIDER(value, ...) Ui_Number("slider", (value), nullptr, &(UiProps){__VA_ARGS__})
#define UI_CURVE(points, count, capacity, ...) Ui_Curve((points), (count), (capacity), nullptr, &(UiProps){__VA_ARGS__})
#define UI_CURVE_DRAG(points, count, capacity, dragging, ...) Ui_Curve((points), (count), (capacity), (dragging), &(UiProps){__VA_ARGS__})
#define UI_GRADIENT(stops, count, capacity, selected, ...) Ui_Gradient((stops), (count), (capacity), (selected), nullptr, &(UiProps){__VA_ARGS__})
#define UI_GRADIENT_DRAG(stops, count, capacity, selected, dragging, ...) Ui_Gradient((stops), (count), (capacity), (selected), (dragging), &(UiProps){__VA_ARGS__})
#define UI_TIMELINE(marks, at, ...) Ui_Timeline((marks), (at), nullptr, &(UiProps){__VA_ARGS__})
#define UI_TIMELINE_DRAG(marks, at, dragging, ...) Ui_Timeline((marks), (at), (dragging), &(UiProps){__VA_ARGS__})
#define UI_NUMBER(value, ...) Ui_Number("number", (value), nullptr, &(UiProps){__VA_ARGS__})
#define UI_SLIDER_DRAG(value, dragging, ...) Ui_Number("slider", (value), (dragging), &(UiProps){__VA_ARGS__})
#define UI_NUMBER_DRAG(value, dragging, ...) Ui_Number("number", (value), (dragging), &(UiProps){__VA_ARGS__})
#define UI_SELECTOR(selected, choices, ...) Ui_Choice("selector", (selected), (choices), &(UiProps){__VA_ARGS__})
#define UI_TABS(selected, choices, ...) Ui_Choice("tabs", (selected), (choices), &(UiProps){__VA_ARGS__})
#define UI_DROPDOWN(selected, choices, ...) Ui_Choice("dropdown", (selected), (choices), &(UiProps){__VA_ARGS__})
#define UI_FIELD(buffer, capacity, ...) Ui_Field((buffer), (capacity), &(UiProps){__VA_ARGS__})
#define UI_KEY(buffer, capacity, ...) Ui_Key((buffer), (capacity), &(UiProps){__VA_ARGS__})
#define UI_PATH(buffer, capacity, ...) Ui_Path((buffer), (capacity), &(UiProps){__VA_ARGS__})
#define UI_SEARCH(buffer, capacity, ...) Ui_Search((buffer), (capacity), &(UiProps){__VA_ARGS__})
#define UI_COLOR(buffer, capacity, ...) Ui_Color((buffer), (capacity), &(UiProps){__VA_ARGS__})
#define UI_TABLE(selected, columns, cells, rowCount, ...) Ui_Table((selected), (columns), (cells), (rowCount), &(UiProps){__VA_ARGS__})
#define UI_TREE(selected, nodes, ...) Ui_Tree((selected), (nodes), &(UiProps){__VA_ARGS__})
// a table and a tree of which several rows or nodes may be chosen: chosen points to a bool for each row, and each node has its own; selected is the
// one chosen first
#define UI_TABLE_MANY(selected, chosen, columns, cells, rowCount, ...) Ui_TableMany((selected), (chosen), (columns), (cells), (rowCount), &(UiProps){__VA_ARGS__})
#define UI_TREE_MANY(selected, nodes, ...) Ui_TreeMany((selected), (nodes), &(UiProps){__VA_ARGS__})
// a graph's values hold a number for each of .colors, or one without them, bar after bar, for count bars
#define UI_GRAPH(values, count, ...) Ui_Graph((values), (count), &(UiProps){__VA_ARGS__})
#define UI_SEPARATOR(...) ((void)Ui_Add("separator", &(UiProps){__VA_ARGS__}))
#define UI_SPACE(...) ((void)Ui_Add("space", &(UiProps){__VA_ARGS__}))
#define UI_IMAGE(path, ...) Ui_SetString(Ui_Add("image", &(UiProps){__VA_ARGS__}), "value", (path))
// an image element of an image of draw, such as draw.newImage makes, in place of a file's path, as ui.image takes either; ui only borrows the
// image, so the plugin keeps it, and frees it with draw.freeImage once it shows it no more
#define UI_PICTURE(image, ...) Ui_LendHandle(Ui_Add("image", &(UiProps){__VA_ARGS__}), "value", "draw.image", (image))
#define UI_LABEL(...) ((const UiSpan[]){__VA_ARGS__, {0}})

/// @brief A canvas: an image of draw that the plugin keeps, or nullptr for what onDraw alone draws, in units of its own, which the wheel zooms and the middle
/// button moves; it shows everything until then, and again after ui's fit with its id.
#define UI_CANVAS(image, ...) Ui_LendHandle(Ui_Add("canvas", &(UiProps){__VA_ARGS__}), "value", "draw.image", (image))
#define UI_PIN(id, ...) Ui_Pin((id), &(UiProps){__VA_ARGS__})
#define UI_FRAME(x, y, width, height, chosen, ...) Ui_Frame((x), (y), (width), (height), (chosen), &(UiProps){__VA_ARGS__})
#define UI_ICON(name, ...) Ui_SetString(Ui_Add("icon", &(UiProps){__VA_ARGS__}), "value", (name))

/// @brief Whether the column or row with an id, whose props have onClick = true, was clicked since the last draw.
#define UI_CLICKED(id) (Ui_Take((id), "onClick") != nullptr)

/// @brief The click on the column or row with an id, whose props have onClick = true, since the last draw: its press's place in a row of quick
/// presses, as the system counts them, 2 for a double click and 1 for a key, or 0 if it was not clicked. It takes the click, as UI_CLICKED does.
#define UI_CLICKS(id) Ui_Clicks(id)

/// @brief The item of the list or the row of the table with an id that was clicked since the last draw, from 1, or 0.
#define UI_CLICKED_ITEM(id) Ui_ClickedItem(id)

/// @brief The id of the node of the tree with an id that was clicked since the last draw, or nullptr.
#define UI_CLICKED_NODE(id, nodes) Ui_ClickedNode((id), (nodes))

/// @brief The item of the list with an id that was opened since the last draw, with a double click or Return, from 1, or 0.
#define UI_OPENED(id) Ui_Opened(id)

/// @brief Whether the dropdown with an id, whose props have onOpen = true, was opened since the last draw; x and y get the place below it, for the
/// menu that the panel opens there with ECSPanel_OpenMenuAt.
#define UI_OPENED_DROPDOWN(id, x, y) Ui_OpenedDropdown((id), (x), (y))

/// @brief The id of the node of the tree with an id that was opened since the last draw, or nullptr.
#define UI_OPENED_NODE(id, nodes) Ui_OpenedNode((id), (nodes))

/// @brief Whether the user is done with the name of the node that a tree's renaming names, and the name in a buffer of a capacity, or an empty text
/// when the user left it as it was.
#define UI_RENAMED(id, buffer, capacity) Ui_Renamed((id), (buffer), (capacity))

/// @brief The id of the board's block that was opened with a double click or Return, or nullptr; the board's props need onOpen = true.
#define UI_OPENED_BLOCK(id) Ui_OpenedBlock(id)

/// @brief The id of the mark whose flag was pressed on the timeline with an id since the last draw, or nullptr.
#define UI_SELECTED_MARK(id) Ui_SelectedMark(id)

/// @brief Whether a drag from a block's edge made an arrow on the board with an id since the last draw, whose props have onConnect = true: from and to
/// are the blocks' ids, to is nullptr beside the blocks, and x and y the place of its release on the board.
#define UI_CONNECTED(id, from, to, x, y) Ui_Connected((id), (from), (to), (x), (y))

/// @brief Whether the element with an id, which its macro described before in this UI_SHOW, was submitted since the last draw: Return in a
/// field, a number, a path or a search, a file chosen in a path's dialog, or the end of a slider's or a number's drag.
#define UI_SUBMITTED(id) Ui_Submitted(id)

/// @brief Whether an edit of the element with an id, which its macro described before in this UI_SHOW, ended without a value since the last draw: a
/// field or a number left with Escape, or elsewhere with an unchanged text, or Escape during the drag of a number, a slider, a curve, a gradient or a mark.
/// The element's props need onCancel = true, and then every edit ends in it or in UI_SUBMITTED. The macro wrote each value of a drag, so the plugin
/// puts the old one back.
#define UI_CANCELLED(id) Ui_Cancelled(id)

/// @brief Whether the macro of the element with an id, before in this UI_SHOW, wrote another value: what every macro that writes a value
/// returns, and the only way to read it for UI_LIST and UI_SECTION, which open a block. A press on what is chosen already changes nothing.
#define UI_CHANGED(id) Ui_Changed(id)

/// @brief Whether a press or an arrow chose something in the list, table, tree, board or gradient with an id, which its macro described before in this UI_SHOW, since the last draw, also
/// what was chosen already, as Lua's onSelect runs: UI_CHANGED says whether the choice is another.
#define UI_SELECTED(id) Ui_Selected(id)

/// @brief The id of the column whose title of the table with an id was clicked since the last draw, or nullptr.
#define UI_SORTED(id) Ui_Sorted(id)

/// @brief Whether the pointer came over another bar of the graph with an id, or left the graph, since the last draw, and that bar's number in bar,
/// from 1, or 0 for none, which stays as it is between; the graph's props need onHover = true.
#define UI_HOVERED(id, bar) Ui_Hovered((id), (bar))

#pragma region Panel types

/// @brief A panel type built with ui, which Ui_PanelType completes for ECSPanelType_Register, as Lua's ui.panelType does.
typedef struct UiPanelTypeDesc
{
    ECSPanelTypeDesc type;                                        // as ECSPanelType_Register takes it, without Draw: its Event gets only the events that BeforeEvent and ui did not take, and its Destroy runs after ui forgets the panel
    void (*View)(void *state, ECSSurface *surface);               // describes the panel's elements with the macros, as the block of UI_SHOW, at each draw
    void (*AfterShow)(void *state);                               // runs right after each show, when the layout is known, such as for ui's rect and reveal; may be nullptr
    bool (*BeforeEvent)(void *state, const ECSPanelEvent *event); // gets each event before ui, and true takes it, such as a drag that the panel starts itself; may be nullptr
} UiPanelTypeDesc;

/// @brief A panel type that Ui_PanelType completed: the plugin's description, the Ui it shows with, and what it registers.
typedef struct Ui__PanelType
{
    UiPanelTypeDesc desc;
    Ui *ui;
    ECSPanelTypeDesc completed;
} Ui__PanelType;

/// @brief A panel's state as the core keeps it for a panel type of Ui_PanelType: its panel, its type, and the plugin's own state, which the type's functions get.
typedef struct Ui__Panel
{
    ECSPanel panel;
    const Ui__PanelType *type;
    void *state;
} Ui__Panel;

/// @brief The panel types that Ui_PanelType completed in this C file.
[[maybe_unused]] static Ui__PanelType Ui__panelTypes[UI_PANEL_TYPES];
[[maybe_unused]] static usz Ui__panelTypeCount = 0;

/// @brief The completed type of a panel, by the local name at the end of its type's full name, such as "view" of "canvas.view".
static inline const Ui__PanelType *Ui__FindPanelType(ECSPanel panel)
{
    const char *full = ECSPanel_GetType(panel);
    const char *dot = full != nullptr ? strchr(full, '.') : nullptr;

    for (usz i = 0; dot != nullptr && i < Ui__panelTypeCount; i++)
    {
        if (strcmp(Ui__panelTypes[i].desc.type.name, dot + 1) == 0)
        {
            return &Ui__panelTypes[i];
        }
    }

    return nullptr;
}

static inline SHUResult Ui__PanelCreate(ECSPanel panel, const ECSValue *savedState, u32 version, void **retState)
{
    const Ui__PanelType *type = Ui__FindPanelType(panel);
    Ui__Panel *made = type != nullptr ? calloc(1, sizeof(Ui__Panel)) : nullptr;

    if (made == nullptr)
    {
        return SHUResult_ErrAllocation;
    }

    *made = (Ui__Panel){.panel = panel, .type = type};
    // the saved state holds ui's part, the closed sections and the components' states that persist, beside the type's own, once there is
    // one, as Lua's ui.panelType saves it
    const ECSValue *own = savedState;
    const ECSValue *kept = savedState != nullptr ? ECSValue_GetTableField(savedState, "ui") : nullptr;

    if (kept != nullptr && ECSValue_GetType(kept) == ECSValueType_Table)
    {
        type->ui->functions.restore(panel, kept);
        own = ECSValue_GetTableField(savedState, "own");
    }

    SHUResult result = type->desc.type.Create != nullptr ? type->desc.type.Create(panel, own, version, &made->state) : SHUResult_Ok;

    if (result != SHUResult_Ok)
    {
        free(made);
        return result;
    }

    *retState = made;
    return SHUResult_Ok;
}

static inline void Ui__PanelDestroy(void *data)
{
    Ui__Panel *made = data;
    made->type->ui->functions.forget(made->panel);

    if (made->type->desc.type.Destroy != nullptr)
    {
        made->type->desc.type.Destroy(made->state);
    }

    free(made);
}

static inline void Ui__PanelDraw(void *data, ECSSurface *surface, f64 seconds)
{
    (void)seconds;
    Ui__Panel *made = data;

    UI_SHOW(made->type->ui, made->panel, surface)
    {
        made->type->desc.View(made->state, surface);
    }

    if (made->type->desc.AfterShow != nullptr)
    {
        made->type->desc.AfterShow(made->state);
    }
}

static inline void Ui__PanelEvent(void *data, const ECSPanelEvent *event)
{
    Ui__Panel *made = data;

    if (made->type->desc.BeforeEvent != nullptr && made->type->desc.BeforeEvent(made->state, event))
    {
        return;
    }

    if (!Ui_Event(made->type->ui, made->panel, event) && made->type->desc.type.Event != nullptr)
    {
        made->type->desc.type.Event(made->state, event);
    }
}

static inline SHUResult Ui__PanelSaveState(void *data, ECSValue *retSavedState)
{
    Ui__Panel *made = data;
    SHUResult (*saveOwn)(void *state, ECSValue *retSavedState) = made->type->desc.type.SaveState;
    const ECSValue *saved = made->type->ui->functions.saved(made->panel);

    if (saved == nullptr || ECSValue_GetType(saved) != ECSValueType_Table)
    {
        return saveOwn != nullptr ? saveOwn(made->state, retSavedState) : SHUResult_Ok;
    }

    ECSValue *kept = nullptr;
    ECSValue *own = nullptr;
    ECSValue_SetTable(retSavedState);
    SHU_ReturnResult(ECSValue_SetTableField(retSavedState, "ui", &kept));
    SHU_ReturnResult(ECSValue_Copy(kept, saved));

    if (saveOwn == nullptr)
    {
        return SHUResult_Ok;
    }

    SHU_ReturnResult(ECSValue_SetTableField(retSavedState, "own", &own));
    return saveOwn(made->state, own);
}

static inline SHUResult Ui__PanelSave(void *data)
{
    Ui__Panel *made = data;
    return made->type->desc.type.Save(made->state);
}

static inline SHUResult Ui__PanelTestState(void *data, ECSValue *retTestState)
{
    Ui__Panel *made = data;
    return made->type->desc.type.TestState(made->state, retTestState);
}

/// @brief Completes a panel type's description with ui's part, for ECSPanelType_Register, as Lua's ui.panelType does: its Draw shows what View
/// describes, then runs AfterShow, its Event gives each event to BeforeEvent, then to ui, and its Destroy forgets the panel; its SaveState saves
/// ui's part beside the type's own, and its TestState gives the type's own alone. Its surface is the GPU when ui.surfaceType says so. The type's own functions get the plugin's own state, which its
/// Create gives. ECSPanelType_Register(plugin, Ui_PanelType(&ui, &desc)) registers it, so the type is the plugin's own.
/// @param ui The plugin's Ui, which Ui_Init prepared; it must live as long as the type, as a static one does.
/// @return What ECSPanelType_Register takes; an empty description, which it refuses, when the description has no View, or has a Draw, or this file
/// completed UI_PANEL_TYPES types already.
static inline const ECSPanelTypeDesc *Ui_PanelType(Ui *ui, const UiPanelTypeDesc *desc)
{
    static const ECSPanelTypeDesc refused = {0};

    if (desc->View == nullptr || desc->type.Draw != nullptr || Ui__panelTypeCount == UI_PANEL_TYPES)
    {
        ECS_LogWarn(ui->plugin, "ui: Ui_PanelType needs View, and no Draw, and completes at most %d panel types in a file", UI_PANEL_TYPES);
        return &refused;
    }

    Ui__PanelType *type = &Ui__panelTypes[Ui__panelTypeCount++];
    *type = (Ui__PanelType){.desc = *desc, .ui = ui, .completed = desc->type};

    // the setting ui.gpu puts the panels on the GPU, where gpu can draw; a type that asks for the GPU itself is on it either way
    const char *surface = ui->functions.surfaceType();

    if (surface != nullptr && strcmp(surface, "gpu") == 0)
    {
        type->completed.surface = ECSSurfaceType_Gpu;
    }

    type->completed.Create = Ui__PanelCreate;
    type->completed.Destroy = Ui__PanelDestroy;
    type->completed.Draw = Ui__PanelDraw;
    type->completed.Event = Ui__PanelEvent;
    type->completed.SaveState = Ui__PanelSaveState;
    type->completed.Save = desc->type.Save != nullptr ? Ui__PanelSave : nullptr;
    type->completed.TestState = desc->type.TestState != nullptr ? Ui__PanelTestState : nullptr;
    return &type->completed;
}

/// @brief A popup that shows ui's elements, which Ui_OpenPopup opens below an anchor of a panel, as Lua's ui.popup does.
typedef struct UiPopupDesc
{
    f32 anchorX;                                           // the left edge of what it opens below, in the panel's surface pixels
    f32 anchorY;                                           // its top
    f32 anchorHeight;                                      // its height
    f32 width;                                             // in layout units
    f32 height;                                            // in layout units
    void (*View)(void *user, ECSSurface *surface);         // describes the popup's elements with the macros, at each draw
    void (*Event)(void *user, const ECSPanelEvent *event); // gets the events that ui did not take, or nullptr
    void (*Closed)(void *user);                            // runs when the popup closes, after ui forgets it, or nullptr
    const char *edit;                                      // the id of the element that gets the keys at the first show, such as a field, which then takes typed text, or nullptr
    const char *background;                                // its background: a colour, nullptr for overlay, or "" for none
    const char *border;                                    // the line around it: a colour, nullptr for frame, or "" for none
    void *user;                                            // what the functions get
} UiPopupDesc;

/// @brief Sets a field of the look that Ui_OpenPopup gives ui: a text, false for "", or nothing for nullptr.
static inline SHUResult Ui__SetLook(ECSValue *look, const char *name, const char *text)
{
    ECSValue *field = nullptr;

    if (text == nullptr)
    {
        return SHUResult_Ok;
    }

    SHU_ReturnResult(ECSValue_SetTableField(look, name, &field));

    if (text[0] == '\0')
    {
        ECSValue_SetBool(field, false);
        return SHUResult_Ok;
    }

    return ECSValue_SetString(field, text);
}

/// @brief A popup that Ui_OpenPopup opened: its description and the Ui it shows with. Its Closed function frees it.
typedef struct Ui__Popup
{
    UiPopupDesc desc;
    Ui *ui;
    ECSPopup popup;
} Ui__Popup;

static inline void Ui__PopupDraw(void *data, ECSSurface *surface)
{
    Ui__Popup *made = data;
    Ui *ui = made->ui;
    Ui_Begin(ui, nullptr);
    ui->popup = made->popup;
    made->desc.View(made->desc.user, surface);
    Ui_End(surface);
}

static inline void Ui__PopupEvent(void *data, const ECSPanelEvent *event)
{
    Ui__Popup *made = data;

    if (!Ui__Event(made->ui, nullptr, made->popup, event) && made->desc.Event != nullptr)
    {
        made->desc.Event(made->desc.user, event);
    }
}

static inline void Ui__PopupClosed(void *data)
{
    Ui__Popup *made = data;
    made->ui->functions.popupForget(made->popup);

    if (made->desc.Closed != nullptr)
    {
        made->desc.Closed(made->desc.user);
    }

    free(made);
}

/// @brief Opens a popup below an anchor of a panel that shows elements, as Lua's ui.popup does: its Draw shows what View describes, its
/// Event gives each event to ui first, and Escape or a press outside it closes it. It is a menu, which takes the keys while it is the newest.
/// ECSPopup_Redraw, ECSPopup_SetSize and ECSPopup_Close act on it. Main thread only.
/// @param ui The plugin's Ui, which Ui_Init prepared.
/// @param panel The panel it belongs to, which may be any shown panel; the anchor is in its surface pixels.
/// @param desc The popup; the core and ui copy what they keep.
/// @param retPopup Gets the popup, or nullptr if it did not open.
/// @return SHUResult_Ok, SHUResult_ErrAllocation, or what ECSPopup_Open gives, such as an error when the panel is not shown.
static inline SHUWUR SHUResult Ui_OpenPopup(Ui *ui, ECSPanel panel, const UiPopupDesc *desc, ECSPopup *retPopup)
{
    *retPopup = nullptr;
    Ui__Popup *made = desc->View != nullptr ? calloc(1, sizeof(Ui__Popup)) : nullptr;

    if (made == nullptr)
    {
        return desc->View == nullptr ? SHUResult_ErrAssertion : SHUResult_ErrAllocation;
    }

    *made = (Ui__Popup){.desc = *desc, .ui = ui};
    const ECSPopupDesc popup = {
        .type = ECSPopupType_Menu,
        .anchorX = desc->anchorX,
        .anchorY = desc->anchorY,
        .anchorHeight = desc->anchorHeight,
        .width = desc->width,
        .height = desc->height,
        .Draw = Ui__PopupDraw,
        .Event = Ui__PopupEvent,
        .Closed = Ui__PopupClosed,
        .data = made,
    };
    SHUResult result = ECSPopup_Open(panel, &made->popup, &popup);

    if (result != SHUResult_Ok)
    {
        free(made);
        return result;
    }

    // ui copies the look, so the description may be gone after the call
    ECSValue *look = nullptr;
    result = ECSValue_Create(&look);

    if (result == SHUResult_Ok)
    {
        ECSValue_SetTable(look);
        result = Ui__SetLook(look, "edit", desc->edit);
        result = result == SHUResult_Ok ? Ui__SetLook(look, "background", desc->background) : result;
        result = result == SHUResult_Ok ? Ui__SetLook(look, "border", desc->border) : result;
    }

    if (result == SHUResult_Ok)
    {
        ui->functions.hostPopup(made->popup, look);
    }

    ECSValue_Destroy(&look);

    if (result != SHUResult_Ok)
    {
        ECSPopup_Close(&made->popup);
        return result;
    }

    *retPopup = made->popup;
    return SHUResult_Ok;
}

#pragma endregion Panel types
