-- The ui standard plugin: user-interface elements with layout (DESIGN 5).
-- A panel describes its elements in draw, each time, and ui lays them out, draws them with the draw plugin into pixels or with the gpu plugin
-- on the GPU, as the panel's surface is, and calls their callbacks on events.
-- Its elements are generic, so that plugins build their own views from them.

-- the parts, in the order they build on each other: each takes what the parts before it share (parts/shared.lua)
require("parts.base")
require("parts.context")
require("parts.record")
require("parts.text")
require("parts.elements")
require("parts.layout")
require("parts.typed")
require("parts.paint")
require("parts.popups")
require("parts.asks")
require("parts.keys")
require("parts.curves")
require("parts.rooms")
require("parts.pointer")
require("parts.arrows")
require("parts.boards")
require("parts.show")
require("parts.describe")

local shared = require("parts.shared")

local ecs, matchesQuery, inside, elements, handleEvent = shared.ecs, shared.matchesQuery, shared.inside, shared.elements, shared.handleEvent
local services, component, context = shared.services, shared.componentServices, shared.context

ecs.service.register({
  panel = {
    sig = "value<ecs.Panel|ecs.Popup|nil>()",
    doc = "Give the panel or popup whose elements are built now, in ui.panelType's view, a popup's view or a section's body, or whose event a callback "
        .. "handles, so a component needs no panel passed to it\n"
        .. "@return The panel or the popup, or nil outside a build and an event",
    fn = component.panel,
  },
  redraw = {
    sig = "void()",
    doc = "Draw the panel or popup whose elements are built now, or whose event a callback handles, again at its next frame, as its redraw does",
    fn = component.redraw,
  },
  scope = {
    sig = "value(value<string|integer> id, value<fun(...): any> build)",
    doc = "Build elements in a scope: the ids that their props give, and the keys of ui.state, start with the scope's id and a dot, after the scopes "
        .. "around it, so a component shown twice in a panel keeps its ids apart\n"
        .. "@param id The scope's id, such as the component's place or the thing it shows\n"
        .. "@param build Makes the elements; it gets what follows build\n"
        .. "@return What build gives",
    fn = component.scope,
  },
  state = {
    sig = "value<table>(value key, value<table|fun(): table> init, value<ui.StateOptions?> options)",
    doc = "Give a component's state, a table that ui keeps in the panel under the scope and the key while a show asks for it, and drops at the first show that "
        .. "does not, after options.onUnmount; call it while the elements are built, as a component builds them\n"
        .. "@param key The state's key in its scope, such as \"open\"\n"
        .. "@param init The state the first time: a table, or a function that gives one, which ui calls only then\n"
        .. "@param options persist, so a panel of ui.panelType saves the state with its own and gives it back when it opens, and onUnmount(state) (ui.StateOptions)\n"
        .. "@return The state, the same table at each build",
    fn = component.state,
  },
  bytes = {
    sig = "int64(handle<ecs.panel> panel, string key, int size, buffer init, bool persist)",
    doc = "Give a C plugin's component its state: size bytes that ui keeps in the panel under the key, zero or a copy of init the first time, while a show "
        .. "asks for them; ui.h's Ui_State calls it with the scoped key\n"
        .. "@param panel The panel that UI_SHOW describes\n"
        .. "@param key The state's key, after its scope\n"
        .. "@param size How many bytes\n"
        .. "@param init The bytes the first time, or none for zeros\n"
        .. "@param persist Whether a panel of Ui_PanelType saves the bytes with its state and gives them back when it opens\n"
        .. "@return The bytes' address, valid until the panel's next show",
    fn = context.bytes,
  },
  popupBytes = {
    sig = "int64(handle<ecs.popup> popup, string key, int size, buffer init, bool persist)",
    doc = "Give a C plugin's component in a popup its state, as bytes does in a panel\n"
        .. "@param popup The popup that its View describes\n"
        .. "@param key The state's key, after its scope\n"
        .. "@param size How many bytes\n"
        .. "@param init The bytes the first time, or none for zeros\n"
        .. "@param persist Unused, as a popup saves nothing\n"
        .. "@return The bytes' address, valid until the popup's next show",
    fn = context.bytes,
  },
  saved = {
    sig = "value<ui.Saved?>(handle<ecs.panel> panel)",
    doc = "Give ui's part of a panel's saved state: the sections it keeps closed and the components' states that persist; ui.panelType and ui.h's "
        .. "Ui_PanelType save it beside the type's own\n"
        .. "@param panel The panel\n"
        .. "@return ui's part, or nil when there is nothing to save",
    fn = services.saved,
  },
  restore = {
    sig = "void(handle<ecs.panel> panel, value<ui.Saved?> saved)",
    doc = "Give a panel back ui's part of its saved state, as saved gave it\n"
        .. "@param panel The panel\n"
        .. "@param saved What saved gave",
    fn = services.restore,
  },
  find = {
    sig = "void(handle<ecs.panel> panel)",
    doc = "Search in the focused panel\n@param panel The focused panel, whose first search field gets the keys",
    fn = inside.find,
  },
  show = {
    sig = "void(handle<ecs.panel> panel, handle<ecs.surface> surface, value<ui.Element> root)",
    doc = "Lay out elements in a panel and draw them\n"
        .. "@param panel The panel, as its draw gets it\n"
        .. "@param surface The panel's surface, as its draw gets it; ui fills it with the theme's background first\n"
        .. "@param root The element that takes the whole surface, with the others inside it; elements without an id get one from their place",
    fn = services.show,
  },
  event = {
    sig = "bool(handle<ecs.panel> panel, value<ecs.PanelEvent> event)",
    doc = "Handle a panel's event, and call the callbacks of the elements it reaches\n"
        .. "@param panel The panel, as its event gets it\n"
        .. "@param event The event, as the panel's event gets it\n"
        .. "@return True if ui handled the event, false if it reached no element or the panel was not shown yet",
    fn = handleEvent,
  },
  dispatcher = {
    sig = "int(keep fn<void(buffer token, value args, out value result)> call)",
    doc = "Keep the function of a plugin in C that calls its C callbacks, which ui.h's Ui_Init gives; descriptions name it by the number this gives\n"
        .. "@param call Calls the C function of a token that a description gave, with what the callback gets, and fills what ui gets back\n"
        .. "@return The number that names the function in descriptions",
    fn = function(call)
      local callers = services.callers
      callers[#callers + 1] = call
      return #callers
    end,
  },
  folds = {
    sig = "value(handle<ecs.panel> panel)",
    doc = "The sections that ui keeps closed in a panel, by id, which a panel's saved state holds; ui.panelType saves them itself\n"
        .. "@param panel The panel\n"
        .. "@return A table of the closed sections' ids, each false",
    fn = services.folds,
  },
  setFolds = {
    sig = "void(handle<ecs.panel> panel, value folds)",
    doc = "Give a panel back the sections that ui keeps closed, as folds gave them, such as from its saved state\n"
        .. "@param panel The panel\n"
        .. "@param folds The table that folds gave",
    fn = services.setFolds,
  },
  forget = {
    sig = "void(handle<ecs.panel> panel)",
    doc = "Forget a panel's state\n"
        .. "@param panel The panel, as its destroy gets it",
    fn = services.forget,
  },
  popup = {
    sig = "handle<ecs.popup>(handle<ecs.panel> panel, value<ui.PopupDesc> desc)",
    doc = "Open a popup below an anchor of a panel that shows elements, as a panel of ui.panelType does: a menu, which takes the keys while it is the newest, "
        .. "and which Escape or a press outside it closes; from C, Ui_OpenPopup of ui's header does the same\n"
        .. "@param panel The panel it belongs to, which may be any shown panel; the anchor is in its surface pixels\n"
        .. "@param desc Its anchor, width and height, as a panel's openPopup takes them; view(surface), which gives its elements at each draw; "
        .. "event(event), which gets the events ui did not take; closed(), which runs when it closes; and edit, the id of the element that gets the keys "
        .. "at its first show, such as a field (ui.PopupDesc)\n"
        .. "@return The popup, which redraw, setSize and close act on; nil if the panel is not shown",
    fn = services.popup,
  },
  hostPopup = {
    sig = "void(handle<ecs.popup> popup, value<ui.PopupLook> look)",
    doc = "Make a popup the host of ui's elements, as ui.popup does; ui.h's Ui_OpenPopup calls it for a popup that it opened in C\n"
        .. "@param popup The popup\n"
        .. "@param look Its background and border, colours, nil for overlay and frame or false for none, and edit, the id of the element that gets the keys at its first show (ui.PopupLook)",
    fn = services.hostPopup,
  },
  popupShow = {
    sig = "void(handle<ecs.popup> popup, handle<ecs.surface> surface, value<ui.Description> root)",
    doc = "Build the elements of a description and show them in a popup, as showDescription does in a panel; ui.h's Ui_OpenPopup calls it\n"
        .. "@param popup The popup, as its draw gets it\n"
        .. "@param surface The popup's surface\n"
        .. "@param root The description of the element that takes the whole surface (ui.Description)",
    fn = services.showDescription,
  },
  popupEvent = {
    sig = "bool(handle<ecs.popup> popup, value<ecs.PanelEvent> event)",
    doc = "Handle a popup's event, as event does a panel's\n"
        .. "@param popup The popup, as its event gets it\n"
        .. "@param event The event\n"
        .. "@return True if ui handled the event",
    fn = handleEvent,
  },
  popupTake = {
    sig = "value<ui.Taken?>(handle<ecs.popup> popup, string id, string callback)",
    doc = "Take what a callback of a described element of a popup got since the last draw, as take does in a panel\n"
        .. "@param popup The popup that showed the description\n"
        .. "@param id The described element's id\n"
        .. "@param callback The callback's name, such as \"onClick\"\n"
        .. "@return What the callback got; nil if it did not run or was taken already",
    fn = services.take,
  },
  popupEdit = {
    sig = "void(handle<ecs.popup> popup, string id)",
    doc = "Give an element of a popup the keys, as edit does in a panel\n"
        .. "@param popup The popup that shows the element\n"
        .. "@param id The id of a field, a key element, a list or another element that Tab reaches",
    fn = services.edit,
  },
  popupRect = {
    sig = "value<ui.Rect?>(handle<ecs.popup> popup, string id)",
    doc = "Give the rectangle of an element of a popup in the last layout, as rect does in a panel\n"
        .. "@param popup The popup that showed the element\n"
        .. "@param id The element's id\n"
        .. "@return The rectangle, in layout units, or nil if no element has the id or the popup was not shown yet",
    fn = services.rect,
  },
  popupForget = {
    sig = "void(handle<ecs.popup> popup)",
    doc = "Forget a popup's state; ui.h's Ui_OpenPopup calls it when the popup closes\n"
        .. "@param popup The popup, as its closed function gets it",
    fn = services.forget,
  },
  panelType = {
    sig = "value<ecs.PanelTypeDesc>(value<ui.PanelTypeDesc> desc)",
    doc = "Complete a panel type's description with ui's part, for ecs.panel.registerType: its draw shows what view gives, then runs afterShow, its event "
        .. "gives each event to beforeEvent, then to ui, and its destroy forgets the panel; its saved state holds ui's part beside the type's own; from C, "
        .. "Ui_PanelType of ui's header does the same\n"
        .. "@param desc The panel type, as ecs.panel.registerType takes it, with view in place of draw: view(state, surface) gives the panel's elements; "
        .. "afterShow(state) runs right after each show, when the layout is known; beforeEvent(state, event) gets each event first, and true takes it; "
        .. "its event gets only the events that neither took, and its functions get the state that its create gives (ui.PanelTypeDesc)\n"
        .. "@return The description, with draw, event and destroy, and the functions that get each panel's state given it with its panel",
    fn = services.panelType,
  },
  surfaceType = {
    sig = "string()",
    doc = "Give the surface that ui.panelType and Ui_PanelType give a panel type now: gpu when the setting ui.gpu is on and the gpu plugin can draw, "
        .. "else pixels; a panel type takes it when it is completed, as its plugin loads\n"
        .. "@return \"gpu\" or \"pixels\"",
    fn = services.surfaceType,
  },
  rect = {
    sig = "value<ui.Rect?>(handle<ecs.panel> panel, string id)",
    doc = "Give an element's rectangle in the last layout, a table of x, y, width and height, or nil if no element has the id\n"
        .. "@param panel The panel that showed the element\n"
        .. "@param id The element's id\n"
        .. "@return The rectangle, in layout units, or nil if no element has the id or the panel was not shown yet",
    fn = services.rect,
  },
  dropNote = {
    sig = "value<string?>(handle<ecs.panel> panel)",
    doc = "Give why the data dragged over a panel may not land where it is, which shows by the pointer: what onDragOver gave after false\n"
        .. "@param panel The panel that the data is over\n"
        .. "@return The text, or nil while the data may land or is not over the panel",
    fn = services.dropNote,
  },
  question = {
    sig = "value<string?>(handle<ecs.panel> panel)",
    doc = "Give what a key element with asks says of the key that was pressed for it, in the line under its row\n"
        .. "@param panel The panel that shows the element\n"
        .. "@return The text, or nil while no element asks",
    fn = services.question,
  },
  focus = {
    sig = "value<string?>(handle<ecs.panel> panel)",
    doc = "Give the id of the edited field\n"
        .. "@param panel The panel that shows the field\n"
        .. "@return The id of the field or key element that takes typing, or nil if none does",
    fn = services.focus,
  },
  hasKeys = {
    sig = "bool(handle<ecs.panel> panel, string id)",
    doc = "Give whether an element, or one in it, has the keys, such as a list that Up and Down choose in, or one of its items' fields\n"
        .. "@param panel The panel that showed the element\n"
        .. "@param id The element's id\n"
        .. "@return true if the element, or one in it, has the keys",
    fn = services.hasKeys,
  },
  tooltip = {
    sig = "value<string?>(handle<ecs.panel> panel)",
    doc = "Give the id of the element whose tooltip shows\n"
        .. "@param panel The panel that shows the element\n"
        .. "@return The element's id, or nil if no tooltip shows",
    fn = services.tooltip,
  },
  styles = {
    sig = "value<ui.Styles>()",
    doc = "Give ui's own styles, which its views and the first-party views use so they look alike\n"
        .. "@return Copies of the styles view, item, title, heading, note, bar and section, which an element's style prop takes",
    fn = services.styles,
  },
  textSize = {
    sig = "double(double textScale)",
    doc = "Give how large ui draws a text with a textScale, for a panel that draws text itself, so its text is as large as ui's\n"
        .. "@param textScale How large it is beside the interface's text: 1 for the same, or a style's, such as the note's of ui.styles\n"
        .. "@return The font size, in layout units, which changes with the setting ecs.fontSize",
    fn = services.textSize,
  },
  inspect = {
    sig = "void()",
    doc = "Turn the inspector on or off: it outlines every element of every panel that ui shows, and names the one under the pointer "
        .. "with its type, id, place and size in layout units, and the layout props it has",
    fn = services.inspect,
  },
  inspected = {
    sig = "value<ui.Inspected?>(handle<ecs.panel> panel)",
    doc = "Give the element under the pointer in a panel, the innermost one, as the inspector names it\n"
        .. "@param panel The panel that shows the elements\n"
        .. "@return The element's type, id, place and size in layout units, or nil if the pointer is over none",
    fn = services.inspected,
  },
  edit = {
    sig = "void(handle<ecs.panel> panel, string id)",
    doc = "Give an element the keys, or open a dropdown's or a colour's popup\n"
        .. "@param panel The panel that shows the element, often the focused panel that a key passes\n"
        .. "@param id The id of a field, a key element, a dropdown, a colour, a list, tree or table, or another element that Tab reaches, such as a button, in the last layout, or else in the next"
        .. " one, such as an element that shows from the next draw; another id does nothing",
    fn = services.edit,
  },
  anchored = {
    sig = "value(handle<ecs.panel> panel, string list)",
    doc = "Give the item that a list with anchor keeps in place: the one at the top of its view, while it is scrolled away from its anchor's edge\n"
        .. "@param panel The panel that shows the list\n"
        .. "@param list The list's id\n"
        .. "@return The item's id, or nil while the list is at its edge, or the user scrolled it since the last show",
    fn = services.anchored,
  },
  anchorMoved = {
    sig = "void(handle<ecs.panel> panel, string list, int index)",
    doc = "Say that the item that ui.anchored named is now the long list's item of a number, as items came or went before it, so the list moves with it; call it before ui.range\n"
        .. "@param panel The panel that shows the list\n"
        .. "@param list The list's id\n"
        .. "@param index The item's number now, from 1",
    fn = services.anchorMoved,
  },
  range = {
    sig = "void(handle<ecs.panel> panel, string list, int count, out int first, out int last)",
    doc = "Give the items of a long list that are in view or near it, so the panel builds only those and gives the list count and first\n"
        .. "@param panel The panel that shows the list\n"
        .. "@param list The list's id\n"
        .. "@param count The number of the list's items\n"
        .. "@param first The number of the first item to build, from 1\n"
        .. "@param last The number of the last item to build; less than first when there is none",
    fn = services.range,
  },
  revealItem = {
    sig = "void(handle<ecs.panel> panel, string list, int index)",
    doc = "Scroll a list so an item shows, by its number, whether the last draw built it or not\n"
        .. "@param panel The panel that shows the list\n"
        .. "@param list The list's id, in the last layout; nothing happens if no list has it\n"
        .. "@param index The item's number, from 1",
    fn = services.revealItem,
  },
  reveal = {
    sig = "void(handle<ecs.panel> panel, string scroll, string child)",
    doc = "Scroll so a child shows\n"
        .. "@param panel The panel that shows the scroll element\n"
        .. "@param scroll The id of the scroll element, or of a list, tree or table\n"
        .. "@param child The id of an element inside it, or of a tree's node, in the last layout; nothing happens if it has none",
    fn = services.reveal,
  },
  column = {
    sig = "value<ui.Element>(value<ui.ContainerProps?> props, value<ui.Child[]?> children)",
    doc = "Elements below each other\n"
        .. "@param props The column's properties (ui.ContainerProps); with onClick, it is clicked like a button\n"
        .. "@param children The elements, from the top; one that is false is left out; none if nil\n"
        .. "@return The column",
    fn = elements.column,
  },
  row = {
    sig = "value<ui.Element>(value<ui.ContainerProps?> props, value<ui.Child[]?> children)",
    doc = "Elements beside each other; where a control has no room beside the others, the row goes on to a next line\n"
        .. "@param props The row's properties (ui.ContainerProps); with onClick, it is clicked like a button\n"
        .. "@param children The elements, from the left; one that is false is left out; none if nil\n"
        .. "@return The row",
    fn = elements.row,
  },
  scroll = {
    sig = "value<ui.Element>(value<ui.ScrollProps?> props, value<ui.Child[]?> children)",
    doc = "Elements below each other, which scroll\n"
        .. "@param props The scroll element's properties (ui.ScrollProps), which must have an id; it grows unless grow says otherwise\n"
        .. "@param children The elements, from the top; one that is false is left out; none if nil\n"
        .. "@return The scroll element",
    fn = elements.scroll,
  },
  list = {
    sig = "value<ui.Element>(value<ui.ListProps?> props, value<ui.Child[]?> children)",
    doc = "Items below each other, which scroll; selected is the chosen one, a press chooses one for onSelect, a click gives it to onClick, and a double click or Return to onOpen\n"
        .. "@param props The list's properties (ui.ListProps), which must have an id\n"
        .. "@param children The items, from the top; those with selectable = false, such as headings, are not items; none if nil\n"
        .. "@return The list",
    fn = elements.list,
  },
  section = {
    sig = "value<ui.Element>(value<ui.Text> title, value<ui.SectionProps?> props, value<ui.SectionBody?> children)",
    doc = "A box that folds: a heading with an arrow, an icon and a title over elements, which a click on the heading shows and hides\n"
        .. "@param title The heading: a text, or spans, as a text takes\n"
        .. "@param props The section's properties (ui.SectionProps); with open, the panel keeps it and onChange gets the new state, else ui keeps it in the panel's saved state\n"
        .. "@param children The elements, from the top, below the heading while it is open, and those with slot = \"heading\" at the heading's right; none if nil. "
        .. "Or a function that gives the elements below the heading, which ui calls only while the section is open, in the scope the section was made in\n"
        .. "@return The section",
    fn = elements.section,
  },
  property = {
    sig = "value<ui.Element>(value<ui.Text> label, value<ui.PropertyProps?> props, value<ui.Child[]?> children)",
    doc = "A label and its controls on one row, split at a fixed share, so the controls of every property start at one place; where they have no room beside each other, they go on to a next line\n"
        .. "@param label The label: a text, or spans, as a text takes\n"
        .. "@param props The row's properties (ui.PropertyProps); its tooltip is the label's\n"
        .. "@param children The control and what goes with it; slot = \"start\" stands before the label, and slot = \"end\" after the others\n"
        .. "@return The property",
    fn = elements.property,
  },
  notice = {
    sig = "value<ui.Element>(string kind, value<ui.Text> text, value<ui.Props?> props, value<ui.Child[]?> children)",
    doc = "A line of a kind, with the kind's icon and colour, and elements that act on it at its right\n"
        .. "@param kind \"info\", \"done\", \"warning\" or \"error\"\n"
        .. "@param text The text, or spans, as a text takes\n"
        .. "@param props The row's properties (ui.Props)\n"
        .. "@param children The elements at its right, such as buttons; none if nil\n"
        .. "@return The notice",
    fn = elements.notice,
  },
  color = {
    sig = "value<ui.Element>(string color, value<ui.ColorProps?> props)",
    doc = "A colour, as a swatch that a click opens in a picker, and a field of its code at its right\n"
        .. "@param color The colour, \"#RRGGBB\" or \"#RRGGBBAA\"; an empty text shows an empty swatch and field\n"
        .. "@param props The element's properties (ui.ColorProps), with an id; onChange gets the colour a press in the picker ends on, or a typed one\n"
        .. "@return The colour element",
    fn = elements.color,
  },
  table = {
    sig = "value<ui.Element>(value<ui.TableColumn[]?> columns, value<ui.TableRow[]?> rows, value<ui.TableProps?> props)",
    doc = "Rows of cells below a header of the columns' titles, which scroll; selected is the chosen row, and a click on a title gives its column to onSort\n"
        .. "@param columns The columns, from the left (ui.TableColumn); none if nil\n"
        .. "@param rows The rows, from the top, in the order given, each a table of its cells' values by column id; none if nil\n"
        .. "@param props The table's properties (ui.TableProps), which must have an id\n"
        .. "@return The table",
    fn = elements.table,
  },
  tree = {
    sig = "value<ui.Element>(value<ui.TreeNode[]?> nodes, value<ui.TreeProps?> props)",
    doc = "A list of nodes, each below its parent and indented, which open and close; onSelect, onClick, onOpen and onToggle get a node's id, and onRename that of renaming with its new name\n"
        .. "@param nodes The top nodes, each with its children (ui.TreeNode); none if nil\n"
        .. "@param props The tree's properties (ui.TreeProps), which must have an id; open names the open nodes\n"
        .. "@return The tree",
    fn = elements.tree,
  },
  board = {
    sig = "value<ui.Element>(value<ui.BoardProps> props, value<ui.Element[]?> blocks)",
    doc = "Blocks at their places, which the view moves and zooms, with wires between their pins and arrows between the blocks; the plugin keeps the places, the wires, the arrows and what is chosen\n"
        .. "@param props The board's properties (ui.BoardProps), which must have an id\n"
        .. "@param blocks The blocks, which ui.block makes, the last on top, and the frames behind them, which ui.frame makes; none if nil\n"
        .. "@return The board",
    fn = elements.board,
  },
  block = {
    sig = "value<ui.Element>(value<ui.BlockProps> props, value<ui.Child[]?> children)",
    doc = "A block of a board: a title bar over its children, or its children alone without a title, at its place on the board\n"
        .. "@param props The block's properties (ui.BlockProps), which must have an id, x and y\n"
        .. "@param children The elements below the title bar, from the top; one that is false is left out; none if nil\n"
        .. "@return The block",
    fn = elements.block,
  },
  frame = {
    sig = "value<ui.Element>(value<ui.FrameProps> props)",
    doc = "A frame of a board: a titled box behind the blocks, whose title bar moves it with the blocks wholly inside it, and whose corner sizes it\n"
        .. "@param props The frame's properties (ui.FrameProps), which must have an id, x, y, width and height\n"
        .. "@return The frame",
    fn = elements.frame,
  },
  pin = {
    sig = "value<ui.Element>(string id, value<ui.PinProps?> props)",
    doc = "A pin of a block, anywhere in it, where the board's wires leave and arrive; it drags with onDrag and takes a wire with onDrop\n"
        .. "@param id The pin's id, which wires name\n"
        .. "@param props The pin's properties (ui.PinProps)\n"
        .. "@return The pin",
    fn = elements.pin,
  },
  timeline = {
    sig = "value<ui.Element>(value<ui.TimeMark[]?> marks, value<ui.TimelineProps> props)",
    doc = "A strip of time: a ruler of seconds over a room that the panel draws with onDraw, such as a sound's wave, marks that are dragged along it, and lines "
        .. "where something plays; the wheel moves along it, Ctrl and the wheel zoom around the pointer, and the middle button, or a drag with Alt, moves it\n"
        .. "@param marks The marks, each { id = , at = , label = , color = }, whose flags stand in a row under the ruler; no row if nil\n"
        .. "@param props The timeline's properties (ui.TimelineProps); it needs an id and the length in seconds\n"
        .. "@return The timeline",
    fn = elements.timeline,
  },
  canvas = {
    sig = "value<ui.Element>(value<any> image, value<ui.CanvasProps> props)",
    doc = "A picture, or anything that the panel draws with onDraw in units of its own, which the wheel zooms around the pointer and the middle button, or a "
        .. "drag with Alt, moves; it shows whole until then\n"
        .. "@param image An image of draw, which the canvas draws; nil for onDraw alone\n"
        .. "@param props The canvas's properties (ui.CanvasProps); it needs an id\n"
        .. "@return The canvas",
    fn = elements.canvas,
  },
  room = {
    sig = "value<ui.Room?>(handle<ecs.panel> panel, string id)",
    doc = "Give the room of an element that the panel draws with onDraw, in the last layout, such as to find what a press in it is on\n"
        .. "@param panel The panel that showed the element\n"
        .. "@param id The element's id, a timeline's or a canvas's\n"
        .. "@return The room (ui.Room), as onDraw gets it, or nil if no such element was shown",
    fn = services.room,
  },
  fit = {
    sig = "void(handle<ecs.panel> panel, string board, value<string[]?> blocks)",
    doc = "Move and zoom a board's view at its next show so that blocks show whole in it, or show a timeline's whole length, or a canvas's whole content, again\n"
        .. "@param panel The panel that shows the board\n"
        .. "@param board The board's, the timeline's or the canvas's id\n"
        .. "@param blocks The ids of the blocks; all of them if nil",
    fn = services.fit,
  },
  boardPoint = {
    sig = "void(handle<ecs.panel> panel, string board, double x, double y, out double boardX, out double boardY)",
    doc = "Give a point of a panel as a point of a board, such as the place of a board's onMenu, to put a block there\n"
        .. "@param panel The panel that shows the board\n"
        .. "@param board The board's id, in the last layout\n"
        .. "@param x The point's x, in the panel's layout units\n"
        .. "@param y The point's y\n"
        .. "@param boardX The point's x on the board; x itself if no board has the id\n"
        .. "@param boardY The point's y on the board",
    fn = services.boardPoint,
  },
  graph = {
    sig = "value<ui.Element>(value<ui.GraphValue[]> values, value<ui.GraphProps?> props)",
    doc = "Bars of numbers, such as times\n"
        .. "@param values The bars, the oldest on the left: each a number, or a list of numbers that stack, each in its colour\n"
        .. "@param props The graph's properties (ui.GraphProps)\n"
        .. "@return The graph",
    fn = elements.graph,
  },
  separator = {
    sig = "value<ui.Element>(value<ui.SeparatorProps?> props)",
    doc = "A line across a column, or up a row\n"
        .. "@param props The separator's properties (ui.SeparatorProps)\n"
        .. "@return The separator",
    fn = elements.separator,
  },
  text = {
    sig = "value<ui.Element>(value<ui.Text> text, value<ui.TextProps?> props)",
    doc = "A line of text, or of spans in their own styles\n"
        .. "@param text The text, or a list of spans (ui.Span), each a text or a table of its text and style; cut with an ellipsis, or at the edge for spans, when it does not fit unless props has wrap = true; with maxLines, it wraps and shows at most that many lines, the last ending with an ellipsis when more follow\n"
        .. "@param props The text's properties (ui.TextProps)\n"
        .. "@return The text element",
    fn = elements.text,
  },
  button = {
    sig = "value<ui.Element>(value<ui.Text> label, value<ui.ButtonProps?> props)",
    doc = "A button; onClick runs when it is clicked\n"
        .. "@param label The button's label: a text, or spans with icons and images, as a text takes\n"
        .. "@param props The button's properties (ui.ButtonProps)\n"
        .. "@return The button",
    fn = elements.button,
  },
  toggle = {
    sig = "value<ui.Element>(bool on, value<ui.ToggleProps?> props)",
    doc = "On or off: a check box, or a switch with look = \"switch\"; mixed shows a dash, or the knob in the middle, for things of which some are on; onChange gets the new state\n"
        .. "@param on Whether it shows as on\n"
        .. "@param props The toggle's properties (ui.ToggleProps), with its label and look\n"
        .. "@return The toggle",
    fn = elements.toggle,
  },
  slider = {
    sig = "value<ui.Element>(value<number?> value, value<ui.SliderProps?> props)",
    doc = "A number from min to max, which a drag changes, rounded to step; onChange gets each value of a drag, with true second, and onSubmit the one its release ends on; "
        .. "vertical makes it stand, and level shows another number beside it, such as how loud a channel is now\n"
        .. "@param value The number it shows, kept from min to max; nil for none, as for things whose numbers differ, which shows no knob until a press gives one\n"
        .. "@param props The slider's properties (ui.SliderProps); min and max are 0 and 1 if missing\n"
        .. "@return The slider",
    fn = elements.slider,
  },
  curve = {
    sig = "value<ui.Element>(value<ui.CurvePoint[]> points, value<ui.CurveProps> props)",
    doc = "A curve through points from x 0 to 1, y from min to max, which a press on a point drags, a press on the empty part adds a point to, and a double click "
        .. "or Delete takes a point from; the chosen point's handle sets its slope, and a right click on a point opens a menu of its blend, its slope and Delete; "
        .. "onChange gets the points at each change, with true second during a drag, and onSubmit those an edit ends on\n"
        .. "@param points Its points, each { x = , y = , blend = , slope = }; a straight line from min to max with fewer than two\n"
        .. "@param props The curve's properties (ui.CurveProps); it needs an id, and min and max are 0 and 1 if missing\n"
        .. "@return The curve",
    fn = elements.curve,
  },
  gradient = {
    sig = "value<ui.Element>(value<ui.GradientStop[]> stops, value<ui.GradientProps> props)",
    doc = "A colour ramp: a bar of its stops' colours from 0 to 1, smooth between them or held with look = \"steps\", and a marker for each stop; a press on the bar "
        .. "adds a stop, a press on a marker chooses it, which onSelect gets, and drags it, and a marker dragged off below or Delete takes it away while two stay; onChange "
        .. "gets the stops at each change, with true second during a drag, and onSubmit those an edit ends on\n"
        .. "@param stops Its stops, each { position = , color = \"#RRGGBBAA\" }; black to white with fewer than two\n"
        .. "@param props The gradient's properties (ui.GradientProps); it needs an id, and selected is the chosen stop's number, from 1\n"
        .. "@return The gradient",
    fn = elements.gradient,
  },
  selector = {
    sig = "value<ui.Element>(int selected, value<ui.Text[]?> choices, value<ui.ChoiceProps?> props)",
    doc = "One of a few choices, side by side; onChange gets the number of the clicked one\n"
        .. "@param selected The chosen one's number, from 1; 0 for none\n"
        .. "@param choices The labels to choose from, from the left, each a text or spans with icons, as a button's; none if nil\n"
        .. "@param props The selector's properties (ui.ChoiceProps)\n"
        .. "@return The selector",
    fn = elements.selector,
  },
  tabs = {
    sig = "value<ui.Element>(int selected, value<ui.Text[]?> choices, value<ui.ChoiceProps?> props)",
    doc = "Tabs: headers of the choices, with a line under the chosen one; onChange gets the number of the clicked one\n"
        .. "@param selected The chosen tab's number, from 1\n"
        .. "@param choices The tabs' labels, from the left, each a text or spans with icons, as a button's; none if nil\n"
        .. "@param props The tabs' properties (ui.ChoiceProps)\n"
        .. "@return The tabs",
    fn = elements.tabs,
  },
  dropdown = {
    sig = "value<ui.Element>(int selected, value<string[]?> choices, value<ui.ChoiceProps?> props)",
    doc = "One of a list of choices, which a click opens; onChange gets the number of the chosen one\n"
        .. "@param selected The chosen one's number, from 1, whose text the closed dropdown shows; 0 for none\n"
        .. "@param choices The texts to choose from, from the top; none if nil\n"
        .. "@param props The dropdown's properties (ui.ChoiceProps)\n"
        .. "@return The dropdown",
    fn = elements.dropdown,
  },
  field = {
    sig = "value<ui.Element>(string text, value<ui.FieldProps?> props)",
    doc = "A text field; onChange gets each edit and onSubmit the text when Return is pressed; with wrap or maxLines, it holds several lines, and Shift+Return starts a new one; onCancel runs when it is left without a text\n"
        .. "@param text The field's text, which typing starts from; empty if nil\n"
        .. "@param props The field's properties (ui.FieldProps), which must have an id\n"
        .. "@return The field",
    fn = elements.field,
  },
  number = {
    sig = "value<ui.Element>(value<number?> value, value<ui.NumberProps?> props)",
    doc = "A number that the user types, from min to max, rounded to step; onChange gets it at each edit, with true second while a drag sideways gives it, and onSubmit at Return; Up and Down give it to both\n"
        .. "@param value The number it shows, as it is given; nil for an empty field, as for things whose numbers differ. Where the field has no room for all of it, its digits after the point go first, and its tooltip gives it whole\n"
        .. "@param props The field's properties (ui.NumberProps), which must have an id\n"
        .. "@return The number field",
    fn = elements.number,
  },
  path = {
    sig = "value<ui.Element>(string text, value<ui.PathProps?> props)",
    doc = "A field for the path of a file, with a button that opens the system's file dialog; onChange and onSubmit get the chosen path as a typed one\n"
        .. "@param text The path, which typing starts from; empty if nil\n"
        .. "@param props The path's properties (ui.PathProps), which must have an id; dialog chooses the dialog, and pattern the extensions it shows\n"
        .. "@return The path element",
    fn = elements.path,
  },
  search = {
    sig = "value<ui.Element>(string query, value<ui.SearchProps?> props)",
    doc = "A field that narrows what a view shows, with a button that clears it; onChange gets the query at each edit, the key of ui.find types in it, Escape clears it\n"
        .. "@param query The query it shows; empty if nil\n"
        .. "@param props The search's properties (ui.SearchProps); its id is \"search\" if it has none\n"
        .. "@return The search element",
    fn = elements.search,
  },
  matches = {
    sig = "bool(string query, string text)",
    doc = "Tell whether a text matches a search: each word of the query, whatever its case, is somewhere in it; an empty query matches every text\n"
        .. "@param query The search's query, as ui.search gives it\n"
        .. "@param text The text to search; several texts of an item are joined with new lines, so that no word matches across two of them\n"
        .. "@return True if every word is in the text",
    fn = matchesQuery,
  },
  key = {
    sig = "value<ui.Element>(string combination, value<ui.KeyProps?> props)",
    doc = "A key combination, which a click and a key press change, whatever the key runs; onChange gets it. With asks, one that runs something already is asked about first\n"
        .. "@param combination The key combination it shows, such as \"Ctrl+S\"; empty if nil\n"
        .. "@param props The key element's properties (ui.KeyProps), which must have an id\n"
        .. "@return The key element",
    fn = elements.key,
  },
  image = {
    sig = "value<ui.Element>(value<ui.ImageSource> source, value<ui.Props?> props)",
    doc = "An image file, or an image of draw\n"
        .. "@param source The image file's path, read with image at the surface's scale and kept, and read again once the file changed, where one that cannot be read takes no room; or an image of draw, such as one that draw.newImage made, a pixel of it to a pixel of the surface, drawn again when draw.setImagePixels changes its pixels\n"
        .. "@param props The image's properties (ui.Props), such as fill, which makes it as wide as its column\n"
        .. "@return The image element",
    fn = elements.image,
  },
  icon = {
    sig = "value<ui.Element>(string name, value<ui.Props?> props)",
    doc = "A small picture, a line of text high, of a registered icon in its color, the text's colour if missing\n"
        .. "@param name The icon's name: one of ui's, eye, eyeClosed, lock, lockOpen, move, turn, scale, rect, shape, play, playNode, pause, step, stop, grid, window, axes, target, sparkle, motion, folder, folderPackage, file, fileText, fileCode, fileData, fileNode, fileSound, fileFont, fileShader, fileSettings, fileImage, fileVideo, fileModel, eyedropper, info, done, warning, error and reset, or one that a plugin registered with registerIcon\n"
        .. "@param props The icon's properties (ui.Props), such as color, tooltip, and label, a short text written small inside it, such as a file's ending on a page\n"
        .. "@return The icon element",
    fn = elements.icon,
  },
  registerIcon = {
    sig = "void(string name, string rows)",
    doc = "Register an icon, which icon elements and spans name, or replace the one of its name, as a plugin that reloads does; name a plugin's own icons after it, such as sketch.brush\n"
        .. "@param name The icon's name\n"
        .. "@param rows Its picture: an SVG text, as ui's own are, square, in currentColor, which ui draws smooth at any size in the element's colour; or a grid, a row a line, # a covered cell and . an empty one, a square of 4 to 64 cells a side, spaces and tabs left out, which ui draws sharp, a whole number of pixels a cell",
    fn = inside.registerIcon,
  },
  drawIcon = {
    sig = "bool(handle<ecs.surface> surface, string name, float x, float y, float size, color color)",
    doc = "Draw a registered icon on a surface, for a panel that draws itself, in pixels or on the GPU; ui keeps its picture for the next draw\n"
        .. "@param surface The panel's surface, as its draw gets it\n"
        .. "@param name The icon's name, as icon takes it\n"
        .. "@param x The left edge of the icon's square, in layout units\n"
        .. "@param y Its top edge\n"
        .. "@param size The length of its sides\n"
        .. "@param color The icon's colour\n"
        .. "@return True, or false for a name that is not registered, which draws nothing, so the plugin can draw another in its place",
    fn = inside.drawIcon,
  },
  space = {
    sig = "value<ui.Element>(value<ui.Props?> props)",
    doc = "Empty room, which grows by default\n"
        .. "@param props The space's properties (ui.Props); it grows unless grow says otherwise\n"
        .. "@return The space",
    fn = elements.space,
  },
  build = {
    sig = "value<ui.Element>(handle<ecs.panel> panel, value root)",
    doc = "Build the element of a description, as UI_DESCRIBE of ui.h gives it, for a plugin that places it among its own elements; an element is given as it is\n"
        .. "@param panel The panel that shows it, whose callbacks keep what they get, for take\n"
        .. "@param root A description (ui.Description), or an element (ui.Element)\n"
        .. "@return The element",
    fn = services.build,
  },
  showDescription = {
    sig = "void(handle<ecs.panel> panel, handle<ecs.surface> surface, value<ui.Description> root)",
    doc = "Build the elements of a description, as C plugins give them, and show them; a described element with an id keeps what its callbacks get, for take\n"
        .. "@param panel The panel, as its draw gets it\n"
        .. "@param surface The panel's surface, as its draw gets it\n"
        .. "@param root The description of the element that takes the whole surface, with the others as its children (ui.Description)",
    fn = services.showDescription,
  },
  take = {
    sig = "value<ui.Taken?>(handle<ecs.panel> panel, string id, string callback)",
    doc = "Take what a callback of a described element got since the last draw, such as onClick or onChange, or nil if it did not run\n"
        .. "@param panel The panel that showed the description\n"
        .. "@param id The described element's id; \"\" for the link that a click gave in a described text without an id\n"
        .. "@param callback The callback's name, such as \"onClick\", \"onChange\" or \"onToggle\"\n"
        .. "@return What the callback got, as value and, for onToggle, open, for onChange, dragging, for onMark, mark and on, and for a board's onSelect, how and between; nil if it did not run or was taken already",
    fn = services.take,
  },
})

-- Ctrl+F searches in any panel of the tool that has a search field; a panel type's own key wins over it, and the preset or the user may move it
ecs.key.bind(nil, "Ctrl+F", "ui.find")
