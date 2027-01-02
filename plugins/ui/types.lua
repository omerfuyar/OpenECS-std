---@meta
-- The types of ui's elements and their properties, for editors. ui never runs this file: OpenECS --definitions adds it to ui's definitions,
-- and the value<...> types of ui's signatures name these classes (OpenECS DESIGN 10.10).

---An element that a function of ui makes; ui.show lays it out and draws it.
---@class ui.Element

---A child of a container: an element, or false, which is left out, so a child shows on a condition.
---@alias ui.Child ui.Element|false

---What an image element shows: an image file's path, or an image of draw, such as one that draw.newImage made.
---@alias ui.ImageSource string|ecs.Handle

---An element's rectangle in the last layout, in layout units.
---@class ui.Rect
---@field x number
---@field y number
---@field width number
---@field height number

---A style: props of an element's look, kept in a variable to share them. An element's style prop takes one.
---@class ui.Style
---@field style? ui.Style The style it builds on; its own props win.
---@field width? number
---@field height? number
---@field grow? number
---@field stretch? boolean
---@field padding? number
---@field gap? number
---@field align? "start"|"center"|"end"
---@field background? ecs.Color
---@field hoverBackground? ecs.Color
---@field border? ecs.Color
---@field color? ecs.Color
---@field size? number
---@field textScale? number
---@field font? string

---ui's own styles, which ui.styles gives.
---@class ui.Styles
---@field view ui.Style A view's root: room around it and between its parts, on the panel's colour.
---@field item ui.Style A row of a list: room around it and between its parts.
---@field title ui.Style A view's title, larger than the text.
---@field heading ui.Style A heading among items, in the accent.
---@field note ui.Style A note, dimmed and a little smaller than the text.
---@field bar ui.Style A row of tools along a panel's top, a header of the panel's own controls, on the tab row's colour.
---@field section ui.Style A section's box: room inside it and between its parts, on the card's colour.

---The properties every element takes.
---@class ui.Props
---@field id? string Names the element, so it keeps its state, and ui.rect finds it; one from its place in the tree otherwise.
---@field style? ui.Style A style: the props of its look that it does not give itself.
---@field width? number A fixed width, in layout units.
---@field height? number A fixed height, in layout units.
---@field grow? number A share of the room left along the parent's direction.
---@field stretch? boolean Whether it takes the parent's whole cross size.
---@field padding? number Room inside a container's edges.
---@field gap? number Room between a container's children.
---@field align? "start"|"center"|"end" Where a container puts children that do not stretch; on a field or a number, "end" puts its text at its right while it is not typed in, as a number does if missing.
---@field background? ecs.Color A colour, such as "#202226" or a theme colour, such as "tabRow".
---@field hoverBackground? ecs.Color The background while the pointer is over it.
---@field cursor? ecs.Cursor The pointer's shape over it, when it takes the pointer, such as "resizeX" over a divider that a drag moves; ui chooses it if missing.
---@field border? ecs.Color The colour of a line around it.
---@field color? ecs.Color The colour of its text.
---@field size? number The font size of its text, in layout units, whatever ecs.fontSize is.
---@field textScale? number How large its text is beside the interface's, ecs.fontSize, which the user changes: 0.9 for a little smaller, 1.4 for a title. size wins over it.
---@field font? string A font name of draw, such as "ui" or "mono".
---@field tooltip? string A text that shows when the pointer rests on it. A function in braces, such as "{canvas.save}", shows as the key that runs it now (ecs.key.text).
---@field disabled? boolean Dimmed, and takes neither the pointer nor the keys, with every element inside it, such as a field whose check box is off; its tooltip still shows.
---@field fills? boolean Grows to fill a property's controls' part, as a field, a number, a path, a dropdown and a slider do; false keeps one of them at its width.
---@field keys? string The key combination that does what it does, which its tooltip names after its text, dimmed: such as "Ctrl+S", or a function in braces, such as "{canvas.save}", for the key that runs it now.
---@field onMenu? fun(x: number, y: number) A release of the right button on it gives the place, in layout units, such as to open panel:openMenu there.
---@field onDrag? fun(): string?, any A press on it and a move of the drag threshold drag the type and the value that it gives as the core's data; nil drags nothing.
---@field onDrop? fun(dataType: string, value: any, x: number, y: number, where: "before"|"after"|nil) Data dropped on it, which the panel accepts, gives its type, its value and the place, in layout units, or in its board's units in a board's block, and with dropBeside where it landed.
---@field onDragOver? fun(dataType: string, value: any, x: number, y: number, where: "before"|"after"|nil): boolean|"before"|"after"|nil, string? Whether data dragged over it may land there, asked at each move and at the drop: false lets it pass to the element around with onDrop, nothing or true takes it, and with dropBeside "before" or "after" gives it that place. A text after false says why, which shows by the pointer while the data is there.
---@field dropBeside? boolean Data dropped on it lands beside it, before it on its upper half and after it on its lower half, which a line marks, such as a section that a drag puts among others.
---@field selectable? boolean false keeps a list's child, such as a heading, from being an item.
---@field slot? "heading"|"title"|"start"|"end" Where it stands in its parent: "heading" at a section's heading's right; "title" at a block's
---title's right; "start" before a property's label, and "end" after its control.
---@field fill? boolean An image as wide as its column's room, or else as the column's widest child, itself included, and as tall as its shape gives.

---A column or a row: with onClick, it is clicked like a button.
---@class ui.ContainerProps: ui.Props
---@field onClick? fun(clicks: integer) Gets the press's place in a row of quick presses, as the system counts them: 2 for a double click, and 1
---for a key.
---@field wrap? boolean A row in a column puts the children that do not fit the rest of a line on the next line; without it, only a row with a control does, such as a field, once the control has no room.

---A scroll element; it needs an id, which keeps its offset.
---@class ui.ScrollProps: ui.Props
---@field id string
---@field horizontal? boolean It scrolls sideways too: its children are as wide as they need, never broken at its edge, and what does not fit shows with Shift and the wheel, with a sideways swipe, or with the bar at the bottom. A text that wraps needs a width there. Not for a list, a table or a tree, which stand in such a scroll element instead.
---@field maxHeight? number As tall as its children, up to this height, in layout units, where it scrolls; without it, it takes the room that its height or its grow gives.
---@field marquee? { x: number, y: number, width: number, height: number } An optional selection rectangle in layout units painted over its scrolled content, such as for grid marquee selection.

---@class ui.ListProps: ui.ScrollProps
---@field columns? integer How many items stand beside each other, as tiles do, each as wide as its part of the list; the arrows choose in all four ways. What is no item stands above them.
---@field columnWidth? number The width of an item, in layout units, in a list that shows as many beside each other as fit, in place of columns.
---@field selected? integer|integer[] The chosen item's number, from 1, or a list of the chosen ones' numbers, each highlighted; the arrows move from the first.
---@field count? integer A long list's number of items, when its children are only the items that ui.range names; the others take their room without being built.
---@field first? integer The number of a long list's first child, from 1, as ui.range gives it.
---@field anchor? "start"|"end" Keeps the list's place as its items change: at this edge it stays there, so new items there show, and scrolled elsewhere the item at the top of its view stays in place. A scroll of the user's wins.
---@field onSelect? fun(item: integer, how: "toggle"|"range"|nil, between: integer[]?) A press on an item gives its number; with Ctrl, how is "toggle", and with Shift "range", with the numbers from the first chosen item to it.
---@field onClick? fun(item: integer) A click on an item gives its number, and Return too when the list has no onOpen: for a list that is opened to pick one thing.
---@field onOpen? fun(item: integer) A double click on an item, or Return, gives its number: for a list that is worked on.
---@field onMenu? fun(item: integer?, x: number, y: number) A right click gives the item under it, which a right press chose if it was not, or nil beside the items, and the place.
---@field onDrag? fun(item: integer): string?, any A press on an item and a move of the drag threshold give the item; the type and the value that it gives are dragged as the core's data, and nil drags nothing.
---@field onDrop? fun(item: integer?, where: "before"|"after"|"into"|nil, dataType: string, value: any) Data dropped on an item gives it, and whether it landed on its upper or lower half, or its left or right one with columns, or the place that onDragOver gave; nil and nil beside the items.
---@field onDragOver? fun(item: integer?, where: "before"|"after"|nil, dataType: string, value: any): boolean|"before"|"after"|"into"|nil, string? Whether data dragged there may land, asked at each move and at the drop with what onDrop would get: false refuses it, with a text after it that says why by the pointer, nothing or true takes it, and over an item another where gives it that place, which the mark shows and onDrop gets.

---A property: a label and its controls on one row.
---@class ui.PropertyProps: ui.Props
---@field note? string A line under its row, dimmed, which wraps, such as a setting's description.

---A section: a box that folds, its heading an arrow, an icon and a title over its children. Without open, ui keeps whether it is open in
---the panel's saved state.
---@class ui.SectionProps: ui.Props
---@field open? boolean Whether its children show, which the panel keeps; ui keeps it if missing.
---@field onChange? fun(open: boolean) A click on the heading gives the new state, when the panel keeps it.
---@field icon? string An icon before the title, as ui.icon names it, in the accent.
---@field fold? boolean false: a box whose heading does not fold, always open.

---A section's body: its elements, or a function that gives them, which ui calls only while the section is open, so a closed section builds nothing.
---@alias ui.SectionBody ui.Child[]|fun(): ui.Child[]

---What ui.state takes besides its key and init.
---@class ui.StateOptions
---@field persist? boolean A panel of ui.panelType saves the state with its own and gives it back when it opens, so it must be saved data.
---@field onUnmount? fun(state: table) Runs when a show no longer asks for the state, or its panel goes, before ui drops it.

---ui's part of a panel's saved state, which ui.saved gives and ui.restore takes.
---@class ui.Saved
---@field folds? table<string, false> The sections that ui keeps closed, by id.
---@field states? table<string, any> The components' states that persist, by their scoped key; a C state's bytes are a text.

---A colour element: a swatch, whose picker a click opens, and a field of its code.
---@class ui.ColorProps: ui.Props
---@field alpha? boolean Whether the picker has an alpha bar, and gives "#RRGGBBAA".
---@field onChange? fun(color: string) Gets the colour a press in the picker ends on, each of the arrows, and a typed code, when it is another, as "#RRGGBB", or "#RRGGBBAA" with alpha.

---A column of a table.
---@class ui.TableColumn
---@field id string The key of the column's cells in each row.
---@field title? string The title in the header; the id if missing.
---@field width? number A fixed width; the widest cell's otherwise.

---A row of a table: its cells' values by column id.
---@alias ui.TableRow table<string, any>

---@class ui.TableProps: ui.Props
---@field id string
---@field maxHeight? number Its rows as tall as they are, up to this height, where they scroll below the header, as a scroll's.
---@field selected? integer|integer[] The chosen row's number, from 1, or a list of the chosen ones' numbers.
---@field onSelect? fun(row: integer, how: "toggle"|"range"|nil, between: integer[]?) As a list's.
---@field onClick? fun(row: integer) As a list's.
---@field onOpen? fun(row: integer) A double click on a row, or Return, gives its number.
---@field onMenu? fun(row: integer?, x: number, y: number)
---@field onDrag? fun(row: integer): string?, any As a list's.
---@field onDrop? fun(row: integer?, where: "before"|"after"|"into"|nil, dataType: string, value: any) As a list's.
---@field onDragOver? fun(row: integer?, where: "before"|"after"|nil, dataType: string, value: any): boolean|"before"|"after"|"into"|nil, string? As a list's.
---@field onSort? fun(column: string) A click on a title gives its column's id.
---@field sort? string The id of the column the rows are sorted by, which shows an arrow.
---@field ascending? boolean The arrow points up.

---A node of a tree; one with children, even none, has an arrow.
---@class ui.TreeNode
---@field id any
---@field label? ui.Text The id as text if missing.
---@field name? string What its field starts from while the tree's renaming is its id; the label if missing, when that is a string.
---@field color? ecs.Color The label's colour, the text's if missing.
---@field children? ui.TreeNode[]
---@field marks? ui.TreeMark[] Short labels at the end of the node's row, each on or off, such as an eye and a lock.

---A mark of a tree's node: a click on it gives the tree's onMark its new state, and does not choose the node.
---@class ui.TreeMark
---@field id any
---@field label ui.Text What the row shows, such as an icon: in the accent colour while on, dimmed while off, as its icons are.
---@field on boolean
---@field tooltip? string
---@field keys? string The key combination that turns it too, or a function in braces for its key, which its tooltip names after its text.

---@class ui.TreeProps: ui.Props
---@field id string
---@field maxHeight? number As a scroll's.
---@field open? table<any, boolean> The open nodes, by id.
---@field selected? any The chosen node's id, or a list of the chosen ones' ids, each highlighted; Up and Down move from the first.
---@field onSelect? fun(id: any, how: "toggle"|"range"|nil, between: any[]?) As a list's, with ids; between holds the shown nodes from the first chosen one to it.
---@field onClick? fun(id: any) A click on a node gives its id, and Return too when the tree has no onOpen.
---@field onOpen? fun(id: any) A double click on a node, or Return, gives its id.
---@field onMenu? fun(id: any, x: number, y: number) A right click gives the node's id, or nil beside the nodes, and the place.
---@field onDrag? fun(id: any): string?, any As a list's, with the node's id.
---@field onDrop? fun(id: any, where: "before"|"into"|"after"|nil, dataType: string, value: any) Data dropped on a node gives its id, and where it landed: before it on its upper quarter, after it on its lower quarter, and into it between, or the place that onDragOver gave; nil and nil beside the nodes.
---@field onDragOver? fun(id: any, where: "before"|"into"|"after"|nil, dataType: string, value: any): boolean|"before"|"after"|"into"|nil, string? As a list's, with the node's id.
---@field onToggle? fun(id: any, open: boolean) A click on an arrow gives the node's id and its new state, and chooses nothing.
---@field onMark? fun(id: any, mark: any, on: boolean) A click on a node's mark gives the node's id, the mark's id and its new state.
---@field renaming? any The id of a node whose name is typed in its row, in a field that gets the keys at once; the tree scrolls to it.
---@field onRename? fun(id: any, name: string?): boolean? Gets the id of renaming with the name that was typed, or with nil when the user left it as it was; the plugin then takes renaming away, or gives false to keep typing.

---A wire of a board, from a pin to a pin.
---@class ui.Wire
---@field from any The id of the pin it leaves, usually an output.
---@field to any The id of the pin it reaches, usually an input.
---@field color? ecs.Color The colour of the pin it leaves if missing.

---An arrow of a board, from a block to a block, or to itself: a line from the one's edge to the other's, with a head and a label.
---@class ui.Arrow
---@field id any Its id, which a press gives to onSelect, a double click to onOpen and a right click to onMenu, as a block's.
---@field from any The id of the block it leaves.
---@field to any The id of the block it reaches.
---@field label? string The text in its middle; ui.rect gives its rectangle by the arrow's id.
---@field color? ecs.Color Its colour and its label's; "textDim" and "text" if missing.
---@field tooltip? string Shows while the pointer rests on it.

---A board: blocks at their places, which its view moves and zooms, wires between their pins, and arrows between the blocks. The plugin keeps
---the places, the wires, the arrows and what is chosen, and gives them at each show.
---@class ui.BoardProps: ui.Props
---@field id string Keeps the board's view.
---@field selected? any The chosen block's or arrow's id, or a list of the chosen ones' ids, each in the accent.
---@field arrows? ui.Arrow[] The arrows between the blocks, drawn under them; those between the same two blocks stand apart.
---@field onConnect? fun(from: any, to: any?, x: number, y: number) With it, a drag from a block's edge draws an arrow, and its release gives that block, the one under the pointer, the same one for a loop, or nil beside the blocks, and the place in the board's units.
---@field wires? ui.Wire[] The wires, drawn under the blocks.
---@field grid? number|false The step of the grid's lines, which a drag puts the moved blocks on and an arrow moves them by; 16 if missing, and none for false or 0.
---@field minZoom? number The least zoom, 0.25 if missing.
---@field maxZoom? number The greatest zoom, 2 if missing.
---@field onSelect? fun(id: any, how: "toggle"|"range"|nil, between: any[]?) A press on a block gives its id, with Shift or Ctrl how "toggle"; a rectangle that a drag beside the blocks draws gives the first of its blocks, "range" and all of them, with the chosen ones before them with Shift or Ctrl; a click beside the blocks gives nil, "range" and none.
---@field onMove? fun(places: table<any, { x: number, y: number, width: number?, height: number? }>) A drag of blocks, at its release, or an arrow key on the chosen ones, gives their new places by id; a frame's drag gives the blocks inside it too, and a drag of its corner its new width and height.
---@field onOpen? fun(id: any) A double click on a block or an arrow, or Return on the chosen one, gives its id.
---@field onMenu? fun(x: number, y: number, block: any?) A right click gives the place, in layout units, and the block or the arrow under it, which a right press chose if it was not, or nil beside the blocks; ui.boardPoint gives the place on the board.
---@field onDrop? fun(dataType: string, value: any, x: number, y: number, block: any?) Data dropped on the board gives its type, its value, the place in the board's units, and the block under it or nil.
---@field onDragOver? fun(dataType: string, value: any, x: number, y: number, block: any?): boolean?, string? As onDrop gets it, whether the data may land there, and why not after false.

---A block of a board: a title bar over its children, or without a title its children alone, at its place on the board.
---@class ui.BlockProps: ui.Props
---@field id string
---@field x number Its left on the board, in the board's units.
---@field y number Its top on the board.
---@field title? string The title bar's text; no title bar if missing, unless a child stands in it.
---@field color? ecs.Color The title bar's colour, "tabRow" if missing. A child with slot = "title", such as a small button, stands at the title bar's end.

---A frame of a board: a titled box behind the blocks, at its place and of its size on the board. A drag of its title bar moves it with the
---blocks wholly inside it, and a drag of its bottom right corner sizes it, each through the board's onMove, which gives a frame's width and
---height too; a press on its title bar chooses it through onSelect, as a block's does.
---@class ui.FrameProps: ui.Props
---@field id string
---@field x number Its left on the board, in the board's units.
---@field y number Its top on the board.
---@field width number Its width, in the board's units.
---@field height number Its height, title bar included.
---@field title? string The title bar's text.
---@field color? ecs.Color The title bar's colour, and the box's, seen through, "tabRow" if missing.

---A pin of a block, where wires leave and arrive; it drags with onDrag, and takes a wire with onDrop.
---@class ui.PinProps: ui.Props
---@field side? "in"|"out" The way its wires leave it: "out" to the right, as if missing, and "in" to the left.
---@field shape? "dot"|"triangle" "dot" if missing.
---@field color? ecs.Color Its colour and its wires', "accent" if missing.

---A graph's bar: a number, or a list of numbers that stack.
---@alias ui.GraphValue number|number[]

---A line across a graph at a value, such as a frame's budget.
---@class ui.GraphLine
---@field value number
---@field color? ecs.Color "textDim" if missing.
---@field label? string A small text at its right end, in its colour, such as "16.7 ms".

---@class ui.GraphProps: ui.Props
---@field max? number The top of the scale; the highest bar's total if missing. A bar above it is cut.
---@field colors? ecs.Color[] The colour of each part of a stacked bar, in order, again from the first when a bar has more parts; "accent" if missing.
---@field lines? ui.GraphLine[] Lines across the graph at values.
---@field onHover? fun(bar?: integer) The pointer came over another bar, by its number from 1, or is over none any more, nil. The bar is lit, so a panel shows its numbers beside the graph.

---@class ui.SeparatorProps: ui.Props
---@field vertical? boolean A line up a row, rather than across a column.

---@class ui.TextProps: ui.Props
---@field wrap? boolean Breaks into lines at the width of its column, or its own width.
---@field wrapMark? string What a text that wraps shows, in "textDim", at the start of each line after a break, such as "↪ "; those lines start after it. A new line of the text's own is not marked.
---@field maxLines? integer The most lines it shows: it wraps, as with wrap = true, and the last line it shows ends with an ellipsis when more follow.
---@field gutter? string What a text shows, in "textDim", before its first line, such as the number of a code's line; each of its lines starts after the gutter's width, and a wrapMark stands at the gutter's end, where its text would.
---@field onLink? fun(link: string) A click on a span with a link, or Return while the text has the keys, gives the link.

---A part of a text in its own style, or a picture a line high: an icon, or an image. draw makes bold, italic, underline and struck text from
---the text's font.
---@class ui.Span
---@field text? string Empty for a picture.
---@field icon? string An icon, as ui.icon names it: one of ui's, such as eye, lock, move or fileText, or one that a plugin registered with
---ui.registerIcon, in the span's colour.
---@field image? ui.ImageSource An image, which fits a square a line high.
---@field bold? boolean
---@field italic? boolean
---@field mono? boolean In the mono font, for code.
---@field underline? boolean
---@field strike? boolean
---@field color? ecs.Color The span's colour; the text's if missing, and the accent for a link.
---@field link? string Underlined, in the accent; a click gives it to the text's onLink.

---A text, or a list of spans, each a text, a table, or an icon or an image element: what a text, a button, a tree's node and mark, a
---section's title, and a selector's and tabs' choices show, such as { ui.icon("lock"), " Locked" }.
---@alias ui.Text string|(string|ui.Span|ui.Element)[]

---@class ui.ButtonProps: ui.Props
---@field onClick? fun(clicks: integer) Gets the press's place in a row of quick presses, as a column's onClick does.

---@class ui.ToggleProps: ui.Props
---@field label? string
---@field look? "check"|"switch"
---@field mixed? boolean true for things of which some are on and some are off: a dash in the box, or a switch's knob in the middle; a click gives true.
---@field onChange? fun(on: boolean)

---@class ui.SliderProps: ui.Props
---@field min? number 0 if missing.
---@field max? number 1 if missing.
---@field step? number Rounds the value.
---@field vertical? boolean Stands, with min at its bottom, as tall as its row: give it a height, or grow in a column. Up and Down change it.
---@field level? number A number from min to max that the user does not set, in a bar beside the slider, such as how loud a channel is now; red at max.
---@field reset? number The value that a double click gives it.
---@field onChange? fun(value: number, dragging: boolean) Gets each value of a drag, with dragging true, and of its keys and a double click, with it false.
---@field onSubmit? fun(value: number?) Gets the value that a drag's release ends on, and each of its keys, Left and Right, or Up and Down for one that stands; Escape during a drag gives the value it started from, nil for a slider without one.
---@field onCancel? fun() Runs at Escape during a drag, in place of giving onSubmit the value it started from.

---A point of a curve: x from 0 to 1, and y from the curve's min to its max.
---@class ui.CurvePoint
---@field x number
---@field y number
---@field blend? "smooth"|"linear"|"steps" The way to the next point: smooth, straight, or this point's y held until the next point's x; the curve's smooth makes it "smooth" if missing, else "linear".
---@field slope? number The slope of a smooth way at the point, dy/dx with y in the curve's units and x from 0 to 1; automatic if missing.

---@class ui.CurveProps: ui.Props
---@field id string
---@field min? number The y at its bottom; 0 if missing.
---@field max? number The y at its top; 1 if missing.
---@field smooth? boolean The blend of the points without one: smooth, a cubic that never goes past them without slopes of their own; straight if missing.
---@field columns? integer How many equal parts its lines divide its field into across, from x 0 to 1: 7 puts a line at each of 8 even places; 4 if missing.
---@field rows? integer How many equal parts its lines divide its field into up, from min to max; 4 if missing.
---@field onChange? fun(points: ui.CurvePoint[], dragging: boolean) Gets the points at each change, with dragging true while a drag gives them.
---@field onSubmit? fun(points: ui.CurvePoint[]) Gets the points that an edit ends on: a drag's release, a point taken away, a choice of a point's menu, or Escape during a drag, which gives those it started from.
---@field onCancel? fun() Runs at Escape during a drag, in place of giving onSubmit the points it started from.

---A stop of a gradient: its place from 0 to 1, and its colour, "#RRGGBB" or "#RRGGBBAA".
---@class ui.GradientStop
---@field position number
---@field color string

---@class ui.GradientProps: ui.Props
---@field id string
---@field selected? integer The chosen stop's number, from 1, which the plugin keeps; its marker is outlined.
---@field look? "steps" Each stop's colour held to the next, in place of a smooth blend.
---@field onSelect? fun(index: integer?) Gets the stop that a press chooses, and nil when the chosen one is taken away.
---@field onChange? fun(stops: ui.GradientStop[], dragging: boolean) Gets the stops at each change, with dragging true while a drag gives them.
---@field onSubmit? fun(stops: ui.GradientStop[]) Gets the stops that an edit ends on: a drag's release, a stop taken away, or Escape during a drag, which gives those it started from.
---@field onCancel? fun() Runs at Escape during a drag, in place of giving onSubmit the stops it started from.

---A mark of a timeline: a flag with its label in the row under the ruler, and a line down through the room at its time.
---@class ui.TimeMark
---@field id string|integer Tells the marks of one timeline apart; ui.rect takes it after the timeline's id and a colon, as "strip:loop".
---@field at number Its time, in seconds.
---@field label? string The flag's text; the id if missing. A long one is cut, and shows whole as the tooltip.
---@field color? ecs.Color The flag's and the line's colour; "text" if missing.
---@field tooltip? string Shows while the pointer rests on the flag.
---@field before? boolean true puts the flag before its time, as the end of a part is.
---@field fixed? boolean true keeps a drag from moving it.

---The room of an element that the panel draws itself with onDraw, in layout units.
---@class ui.Room
---@field x number
---@field y number
---@field width number
---@field height number
---@field left number What is at its left edge: a timeline's time, in seconds, or a canvas's x. A time, or an x, is at x + (time - left) * zoom.
---@field top number A canvas's y at its top edge: a y is at y + (a - top) * zoom; 0 for a timeline.
---@field zoom number Layout units for each second of a timeline, or for each unit of a canvas.

---A strip of time. The panel keeps the length, the marks and where something plays, and gives them at each show; ui keeps the view.
---@class ui.TimelineProps: ui.Props
---@field id string Keeps its view.
---@field length number How long it is, in seconds; it shows whole until the user zooms or moves it, and ui.fit shows it whole again.
---@field at? number|number[] Where something plays, in seconds: a line, or one for each time.
---@field onDraw? fun(surface: ecs.Surface, room: ui.Room) Draws the room under the ruler and the marks' row, with gpu on a GPU surface and draw on another, at each show. The marks' lines come over it.
---@field onSeek? fun(time: number, dragging: boolean) Gets the time of a press on the ruler and of each move of its drag, with dragging true, and once more at the release, with false.
---@field onSelect? fun(mark: string|integer) Gets the mark whose flag a press is on.
---@field onChange? fun(mark: string|integer, at: number) Gets a mark and its new time at each move of its drag, which the panel gives back as the mark's at.
---@field onSubmit? fun(mark: string|integer, at: number) Gets a mark and the time that its drag ends on, or, at Escape without onCancel, the time it started from.
---@field onCancel? fun(mark: string|integer) Runs at Escape during a mark's drag, in place of giving onSubmit the time it started from.
---@field onMenu? fun(x: number, y: number, mark: string|integer|nil) A right click gives the place, in layout units, and the mark whose flag is under it, or nil.
---@field fitZoom? number The greatest zoom at which it shows its whole length, in layout units for each second, so a length of a few frames does not fill a wide panel.
---@field maxZoom? number The greatest zoom, in layout units for each second; 20000 if missing.

---A canvas: a picture, or what the panel draws, in units of its own, such as the picture's pixels. ui keeps the view, and ui.fit shows everything again.
---@class ui.CanvasProps: ui.Props
---@field id string Keeps its view.
---@field contentWidth? number How wide what it shows is, in its own units; the image's width if missing. An image that is larger or smaller is stretched to it.
---@field contentHeight? number How high it is; the image's height if missing.
---@field onDraw? fun(surface: ecs.Surface, room: ui.Room) Draws the canvas, over the image if it has one, with gpu on a GPU surface and draw on another, at each show.
---@field fit? "width" Shows the whole width at first, and what is too high from its top, as for a long picture that is read down; everything if missing.
---@field fitZoom? number The greatest zoom at which it shows everything; 16 if missing.
---@field minZoom? number The least zoom; 1 if missing, or the one at which everything shows, if that is less.
---@field maxZoom? number The greatest zoom; 32 if missing. Above 1, each zoom is a whole number, so a picture's pixels are all as large.

---A selector, tabs or a dropdown.
---@class ui.ChoiceProps: ui.Props
---@field tooltips? string[] A selector's or tabs' tooltips, one for each choice, which shows over that choice; a missing or empty one is tooltip.
---@field keys? string|string[] The key combination that does what it does, or a selector's or tabs' list of them, one for each choice, which
---the choice's tooltip names; a missing or empty one names none. Each may be a function in braces, as every element's.
---@field onChange? fun(choice: integer) Gets the number of the chosen one, from 1, when it is another.
---@field folders? string A dropdown's separator of folders, such as ".": its choices are paths: a panel's dropdown opens the core's menu, a submenu for each folder; one in a popup shows a folder at a time.
---@field onOpen? fun(x: number, y: number) A panel's dropdown that opens a menu of the tool's own in place of its choices, such as one with an entry that makes a new thing: a click or Return gives the place below it for panel:openMenuAt. Its choices need only the chosen one's text.
---@field placeholder? string The text a dropdown shows, dimmed, while nothing is chosen; it names functions in braces for their keys, as a tooltip does.

---A field; it needs an id, which keeps what is typed.
---@class ui.FieldProps: ui.Props
---@field id string
---@field onChange? fun(text: string) Gets each edit.
---@field onSubmit? fun(text: string): boolean? Gets the text when Return is pressed, or when the user leaves the field with a changed one; false keeps typing.
---@field onCancel? fun() Runs when the user leaves the field without giving a text: with Escape, or elsewhere with an unchanged text or one that onSubmit refuses. With it, every edit ends in onSubmit or onCancel, also when onChange keeps each edit.
---@field selectTo? integer How many bytes of its text, from the first, are selected once ui.edit or Tab gives it the keys, such as a file's name without its ending.
---@field valid? boolean false marks the text as wrong.
---@field placeholder? string The text an empty field shows, dimmed, until it is typed in, such as Search; it names functions in braces for their keys, as a tooltip does.
---@field secret? boolean A field for a secret, such as a password: it shows a dot for each character, and Ctrl+C and Ctrl+X copy nothing.
---@field wrap? boolean Its text breaks into lines at the field's width, and the field is as tall as its lines; Shift+Return starts a new line. Without it, it holds one line, as a secret always does.
---@field maxLines? integer The most lines it is tall: it wraps, as with wrap = true, and scrolls while it is edited; the last line it shows ends with an ellipsis when more follow.

---@class ui.NumberProps: ui.Props
---@field id string
---@field min? number
---@field max? number
---@field step? number
---@field onChange? fun(value: number, dragging: boolean) Gets the number at each edit that gives another one, with dragging true while a drag sideways gives it.
---@field onSubmit? fun(value: number): boolean? Gets the number when Return is pressed, and the one that a drag sideways ends on; Escape during a drag gives the number it started from. False keeps the field typing.
---@field onCancel? fun() Runs when the edit ends without a number, as a field's does, and at Escape during a drag, in place of giving onSubmit the number it started from.
---@field digits? integer At most this many digits after the point while it is not typed in, without zeros at the end: 120.0004 shows 120 with 3, as if missing; typing shows the whole number.
---@field optional? boolean true lets the user take the number away: onSubmit gets nil when Return is pressed in the emptied field, or the user leaves it.
---@field unit? string A unit, such as "px", dimmed at the field's right while it is not typed in.
---@field valid? boolean false marks the number as wrong.

---@class ui.KeyProps: ui.Props
---@field id string
---@field onChange? fun(combination: string) Gets the combination that a key press gives, when it is another.
---@field asks? boolean true for an element that binds the key: one that runs something already is asked about first, in a line under the element's row, which says what the key runs and gives it to the element, or keeps the one it had.
---@field scope? string Where the key works, for asks, as ecs.key.set takes it: "prefix", a plugin or a panel type; the whole tool if missing.

---A search, a field with a button that clears it; its id is "search" unless given.
---@class ui.SearchProps: ui.Props
---@field id? string The field's id; "search" if missing.
---@field onChange? fun(query: string) Gets each edit, and "" when the search is cleared.
---@field onSubmit? fun(query: string): boolean? Gets the query when Return is pressed, and "" when the search is cleared without an onChange.
---@field placeholder? string The text the empty field shows, before the key of ui.find; "Search" if missing.
---@field results? string The id of the list that shows what matches; Up and Down choose in it while the search has the keys.

---@class ui.PathProps: ui.FieldProps
---@field dialog? "openFile"|"saveFile"|"openFolder" The file dialog its button opens; "openFile" if missing.
---@field pattern? string The extensions the dialog shows, such as "ttf;otf"; every file if missing.
---@field location? string Where the dialog starts, a folder or a file; the field's path if missing.

---A panel type built with ui, which ui.panelType completes for ecs.panel.registerType: view in place of draw, and ui's part in event and destroy.
---Each panel's state holds its panel as panel.
---@class ui.PanelTypeDesc: ecs.PanelTypeDesc
---@field view fun(state: any, surface: ecs.Surface): ui.Element Gives the panel's elements, which ui shows, at each draw.
---@field event? fun(state: any, event: ecs.PanelEvent) Gets the events that beforeEvent and ui did not take.
---@field beforeEvent? fun(state: any, event: ecs.PanelEvent): boolean? Gets each event before ui; true takes it, so ui does not see it, such as a drag that the panel starts itself.
---@field afterShow? fun(state: any) Runs right after each show, when the layout is known, such as for ui.rect, ui.reveal and ui.revealItem.
---@field destroy? fun(state: any) Runs after ui forgets the panel.

---A popup that shows ui's elements, which ui.popup opens below an anchor of a panel.
---@class ui.PopupDesc
---@field anchor? { x: number, y: number, height: number } The left edge, the top and the height of what it opens below, in the panel's surface pixels.
---@field width number In layout units.
---@field height number In layout units.
---@field view fun(surface: ecs.Surface): ui.Element Gives the popup's elements, which ui shows, at each draw.
---@field event? fun(event: ecs.PanelEvent) Gets the events that ui did not take.
---@field closed? fun() Runs when the popup closes, after ui forgets it.
---@field edit? string The id of the element that gets the keys at the first show, such as a field, which then takes typed text.
---@field background? ecs.Color|false The popup's background: a colour, overlay when it is nil, or none for false.
---@field border? ecs.Color|false The line around it: a colour, frame when it is nil, or none for false.

---How a popup of ui's elements looks, which ui.hostPopup takes: ui.PopupDesc's background, border and edit.
---@class ui.PopupLook
---@field background? ecs.Color|false A colour, overlay when it is nil, or none for false.
---@field border? ecs.Color|false A colour, frame when it is nil, or none for false.
---@field edit? string The id of the element that gets the keys at the first show.

---An element as a plugin in C describes it, which ui.showDescription builds with the element function of its type.
---@class ui.Description
---@field type string The element's type, which names its function, such as "column" or "button".
---@field props? ui.Props The element's props; its callbacks are C functions, onDrag, onDragOver, onDrop, onMenu and onDraw as tables of caller and token, or none; a column or row with onClick = true is clicked like a button, onClick = true and
---onOpen = true ask a list, table or tree for those callbacks, onOpen = true a dropdown too, onSort = true a table, and a field with valid = false refuses Return.
---@field value? boolean|number|string The value its function takes first: a text, a label, a state, a number, a path, a section's title or a colour.
---@field choices? ui.Text[] A selector's, tabs' or dropdown's choices: a dropdown's are texts, and a selector's and tabs' labels.
---@field columns? ui.TableColumn[] A table's columns.
---@field rows? ui.TableRow[] A table's rows.
---@field nodes? ui.TreeNode[] A tree's nodes.
---@field open? boolean|table<any, boolean> Whether a section is open, or a tree's open nodes, by id.
---@field selected? any A tree's chosen node's id, or the number of a selector's, tabs' or dropdown's chosen one.
---@field children? ui.Description[] A container's children.

---The element under the pointer, which ui.inspected gives.
---@class ui.Inspected
---@field type string The element's type, such as "button".
---@field id string The element's id: its own, or the one ui gave it from its place.
---@field x number
---@field y number
---@field width number
---@field height number

---What a callback of a described element got, which ui.take gives.
---@class ui.Taken
---@field value boolean|number|string|nil The callback's first argument: a new state, number, text or choice, an item's number, or a node's or column's id.
---@field open? boolean onToggle's second argument: whether the node is open now.
---@field dragging? boolean onChange's second argument: whether a drag gave the value.
---@field mark? any onMark's second argument: the mark's id.
---@field on? boolean onMark's third argument: whether the mark is on now.
---@field at? number A timeline's onChange's and onSubmit's second argument: the time of the mark.
---@field name? string onRename's second argument: the node's new name, or nil when the user left it as it was.
---@field how? "toggle"|"range" A board's onSelect's second argument: how the press chose, or nil for a plain press.
---@field between? any[] A board's onSelect's third argument: the blocks a rectangle touched.

