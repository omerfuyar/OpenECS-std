-- ui's texts: characters and words, cutting and wrapping lines, spans, and the images ui read (DESIGN 5).

local shared = require("parts.shared")
local vars = shared.vars

local draw, image, MEASURED_MOST, fontOf, measureKept = shared.draw, shared.image, shared.MEASURED_MOST, shared.fontOf, shared.measureKept
local measureText = shared.measureText

local function lineHeight(font, textSize)
  local _, line = measureKept(font, "Ag", textSize)
  return line
end

local function clamp(value, low, high)
  return math.min(math.max(value, low), high)
end

-- a value rounded to a step from a start, when the step is above 0, and kept from low to high; 14 digits give the number that a user would
-- type, such as 0.85, where adding steps of 0.05 gives 0.85000000000000009
local function snap(value, low, high, step, start)
  if step and step > 0 then
    value = tonumber(("%.14g"):format(start + math.floor((value - start) / step + 0.5) * step))
  end

  return clamp(value, low, high)
end

-- a copy of a table's fields, so the copy changes without the table
local function shallowCopy(source)
  local copy = {}

  for key, value in pairs(source or {}) do
    copy[key] = value
  end

  return copy
end

local function isEnter(event)
  return event.key == "Return" or event.key == "Keypad Enter"
end

-- whether a byte continues a UTF-8 character
local function continues(text, at)
  local byte = text:byte(at)
  return byte ~= nil and byte >= 0x80 and byte < 0xC0
end

-- the byte position of the character after the one at a position; unlike utf8.offset, a text that is not valid UTF-8 raises no error
local function nextCharacter(text, at)
  at += 1

  while continues(text, at) do
    at += 1
  end

  return at
end

-- the byte position of the character before a position
local function previousCharacter(text, at)
  at -= 1

  while at > 1 and continues(text, at) do
    at -= 1
  end

  return at
end

local function isSpace(text, at)
  return text:sub(at, at):match("%s") ~= nil
end

-- the byte position of the start of the word before a position; words are what lies between spaces
local function wordStartBefore(text, at)
  while at > 1 and isSpace(text, at - 1) do
    at -= 1
  end

  while at > 1 and not isSpace(text, at - 1) do
    at -= 1
  end

  return at
end

-- the byte position after the end of the word after a position
local function wordEndAfter(text, at)
  while at <= #text and isSpace(text, at) do
    at += 1
  end

  while at <= #text and not isSpace(text, at) do
    at += 1
  end

  return at
end

-- the first characters of a text
local function prefix(text, count)
  local at = 1

  for _ = 1, count do
    if at > #text then
      break
    end

    at = nextCharacter(text, at)
  end

  return text:sub(1, at - 1)
end

-- the text that fits a width, ended with an ellipsis when it is cut; with cut, it ends with one even when it fits, as the last line that a
-- text with maxLines shows of more
local function ellipsize(font, text, textSize, width, cut)
  if not cut and measureText(font, text, textSize) <= width then
    return text
  end

  local low, high = 0, utf8.len(text) or #text

  while low < high do
    local middle = math.floor((low + high + 1) / 2)
    local cut = prefix(text, middle) .. "…"

    if measureText(font, cut, textSize) <= width then
      low = middle
    else
      high = middle - 1
    end
  end

  return prefix(text, low) .. "…"
end

-- the parts of a word that may each start a line: a word wider than the width breaks after its slashes, so a path breaks between its folders; a
-- part still wider after its points, dashes and underscores, so a file's name breaks before its ending; and what is wider yet between characters
local function wordParts(font, word, textSize, width)
  if measureText(font, word, textSize) <= width then
    return { word }
  end

  local parts = {}

  local function split(rest)
    while rest ~= "" do
      local low, high = 1, utf8.len(rest) or #rest

      while low < high do
        local middle = math.floor((low + high + 1) / 2)

        if measureText(font, prefix(rest, middle), textSize) <= width then
          low = middle
        else
          high = middle - 1
        end
      end

      local fits = prefix(rest, low)
      parts[#parts + 1] = fits
      rest = rest:sub(#fits + 1)
    end
  end

  for part in word:gmatch("[^/\\]*[/\\]?") do
    if part ~= "" and measureText(font, part, textSize) <= width then
      parts[#parts + 1] = part
    else
      part:gsub("[^%.%-_]*[%.%-_]*", split)
    end
  end

  return parts
end

-- the lines of a text that wraps at a width, and the width of the widest: it breaks at spaces, and at its own new lines; a word wider than the
-- width breaks into parts (wordParts), and a line keeps the blanks it starts with, so indented text stays indented
local function wrap(font, text, textSize, width)
  local lines = {}

  for paragraph in (text .. "\n"):gmatch("(.-)\n") do
    local current = paragraph:match("^%s+")

    for word in paragraph:gmatch("%S+") do
      for i, part in ipairs(wordParts(font, word, textSize, width)) do
        local words = current and current:find("%S")
        local joined = current and (words and i == 1 and current .. " " or current) .. part or part

        if words and measureText(font, joined, textSize) > width then
          lines[#lines + 1] = current
          current = part
        else
          current = joined
        end
      end
    end

    lines[#lines + 1] = current or ""
  end

  local widest = 0

  for _, line in ipairs(lines) do
    widest = math.max(widest, measureText(font, line, textSize))
  end

  return { lines = lines, width = widest }
end

-- the lines of a paragraph that a field holds and wraps at a width, each { first, last }, the bytes in it, and broken when the paragraph goes
-- on in the next: a line breaks after the blanks behind a word, and as wrap does inside a word, so each byte that is typed is in one line
local function breakTyped(font, text, textSize, width)
  local lines, first, at = {}, 1, 1

  for word, blanks in text:gmatch("(%S*)(%s*)") do
    for _, part in ipairs(word ~= "" and wordParts(font, word, textSize, width) or {}) do
      if at > first and measureText(font, text:sub(first, at + #part - 1), textSize) > width then
        lines[#lines + 1] = { first = first, last = at - 1, broken = true }
        first = at
      end

      at += #part
    end

    at += #blanks
  end

  lines[#lines + 1] = { first = first, last = #text }
  return lines
end

-- what wrap or breakTyped gives for a text at a width, kept as measured texts are: each show wraps the same texts again, and wrapping
-- measures many texts, each line so far with the next word, which would fill the kept measures
local function keptLines(breakInto, font, text, textSize, width)
  local byFont = vars.wrapped[breakInto]

  if byFont == nil then
    byFont = {}
    vars.wrapped[breakInto] = byFont
  end

  local bySize = byFont[font]

  if bySize == nil then
    bySize = {}
    byFont[font] = bySize
  end

  local key = (textSize * 1024 + vars.surfaceScale) .. ":" .. width
  local byText = bySize[key]

  if byText == nil then
    byText = {}
    bySize[key] = byText
  end

  local kept = byText[text]

  if kept == nil then
    if vars.wrappedCount >= MEASURED_MOST then
      vars.wrapped, vars.wrappedCount = {}, 0
      return keptLines(breakInto, font, text, textSize, width)
    end

    kept = breakInto(font, text, textSize, width)
    byText[text] = kept
    vars.wrappedCount += 1
  end

  return kept
end

-- the lines of a text that wraps at a width, and the width of the widest
local function wrapKept(font, text, textSize, width)
  local kept = keptLines(wrap, font, text, textSize, width)
  return kept.lines, kept.width
end

-- the lines of the text of a field that wraps at a width, each { first, last }, the bytes in it, and broken when its paragraph goes on in the
-- next; what is typed changes one paragraph, so the others' lines are kept
local function typedLines(font, text, textSize, width)
  local lines, before = {}, 0

  for paragraph in (text .. "\n"):gmatch("(.-)\n") do
    for _, line in ipairs(keptLines(breakTyped, font, paragraph, textSize, width)) do
      lines[#lines + 1] = { first = before + line.first, last = before + line.last, broken = line.broken }
    end

    before += #paragraph + 1
  end

  return lines
end

local spanFont, layoutSpans

do
  -- the styled fonts by name, then by the bits of their style; they are made again when ui's fonts are, after a setting changes
  local STYLE_WORDS = { "bold", "italic", "underline", "strike" }
  local styledFor, styled = nil, {}

  -- a span's style as bits, from STYLE_WORDS: 1 bold, 2 italic, 4 underline, 8 strike; a link is underlined
  local function styleBits(span)
    return (span.bold and 1 or 0) + (span.italic and 2 or 0) + ((span.underline or span.link) and 4 or 0) + (span.strike and 8 or 0)
  end

  -- a span's font: mono for code, else the text's; draw makes bold, italic, underline and struck text from the font itself
  function spanFont(node, span)
    if styledFor ~= vars.fonts then
      styledFor, styled = vars.fonts, {}
    end

    local name = span.mono and "mono" or node.font or "ui"
    local bits = styleBits(span)

    if bits == 0 then
      return fontOf({ font = name })
    end

    local byBits = styled[name]

    if byBits == nil then
      byBits = {}
      styled[name] = byBits
    end

    local font = byBits[bits]

    if font == nil then
      local words = {}

      for i, word in ipairs(STYLE_WORDS) do
        if bits & (1 << (i - 1)) ~= 0 then
          words[#words + 1] = word
        end
      end

      font = draw.styledFont(name, table.concat(words, " ")) or fontOf(node)
      byBits[bits] = font
    end

    return font
  end

  -- the lines of a text of spans: each line is runs of one span, by its index in the spans, at x from the line's start; with a width, it
  -- breaks between words as wrap does, and a line after a break leaves out the blanks it would start with. With a wrapMark, a line after a
  -- break is marked wrapped and starts after the mark's width, where the mark is drawn. With a gutter, every line starts after the gutter's
  -- width, and the mark of a line after a break is drawn in the gutter
  local function lay(node, textSize, width)
    local gutter = node.gutter and measureText(fontOf(node), node.gutter, textSize) or 0
    local lines, x, broke = { { runs = {}, width = gutter } }, gutter, false
    local indent = node.wrapMark and width and (node.gutter and gutter or measureText(fontOf(node), node.wrapMark, textSize)) or gutter

    -- a line after a break, which starts after the mark
    local function breakLine()
      lines[#lines + 1] = { runs = {}, width = indent, wrapped = node.wrapMark and width and true or nil }
      x, broke = indent, true
      return lines[#lines]
    end

    local function add(text, span, index, blank)
      local font = spanFont(node, span)
      local runWidth = measureText(font, text, textSize)
      local line = lines[#lines]

      if not blank and width and #line.runs > 0 and x + runWidth > width then
        line = breakLine()
      end

      if blank and #line.runs == 0 and broke then
        return
      end

      local last = line.runs[#line.runs]

      -- runs of one span in a row are one run, so it is drawn with one call
      if last and last.index == index then
        last.text ..= text
        last.width += runWidth
      else
        line.runs[#line.runs + 1] = { x = x, text = text, index = index, width = runWidth }
      end

      x += runWidth

      if not blank then
        line.width = x
      end
    end

    for index, span in ipairs(node.spans) do
      local first = true

      -- an icon or an image is a square a line high, which wraps as a word does
      if span.icon or span.image then
        local side = lineHeight(spanFont(node, span), textSize)
        local line = lines[#lines]

        if width and #line.runs > 0 and x + side > width then
          line = breakLine()
        end

        line.runs[#line.runs + 1] = { x = x, text = "", index = index, width = side, picture = true }
        x += side
        line.width = x
      end

      for part in ((span.icon or span.image) and "" or span.text .. "\n"):gmatch("(.-)\n") do
        if not first then
          lines[#lines + 1] = { runs = {}, width = gutter }
          x, broke = gutter, false
        end

        first = false

        for blanks, word in part:gmatch("(%s*)(%S*)") do
          if blanks ~= "" then
            add(blanks, span, index, true)
          end

          -- a word wider than the width breaks into parts, as in wrap
          if word ~= "" then
            for _, wordPart in ipairs(width and wordParts(spanFont(node, span), word, textSize, width - indent) or { word }) do
              add(wordPart, span, index, false)
            end
          end
        end
      end
    end

    return lines
  end

  -- the lines of texts of spans, kept by their font, size, scale, width and the spans' texts and styles, as wrapped texts are: each show
  -- lays out the same texts again. The lines are shared, so no one changes them
  local spannedFor, spanned, spannedCount = nil, {}, 0
  local keyParts = {}

  function layoutSpans(node, textSize, width)
    if spannedFor ~= vars.fonts then
      spannedFor, spanned, spannedCount = vars.fonts, {}, 0
    end

    keyParts[1], keyParts[2], keyParts[3], keyParts[4] = textSize * 1024 + vars.surfaceScale, width or "", node.font or "", node.wrapMark or ""
    keyParts[5] = node.gutter or ""
    local parts = 5

    for _, span in ipairs(node.spans) do
      keyParts[parts + 1] = (span.mono and 16 or 0) + styleBits(span)
      keyParts[parts + 2] = (span.icon or span.image) and "\1picture" or span.text
      parts += 2
    end

    local key = table.concat(keyParts, "\0", 1, parts)
    local kept = spanned[key]

    if kept == nil then
      if spannedCount >= MEASURED_MOST then
        spanned, spannedCount = {}, 0
      end

      kept = lay(node, textSize, width)
      spanned[key] = kept
      spannedCount += 1
    end

    return kept
  end
end

-- images read once for each path and scale, so that they are drawn sharp.
-- When the cache is full, it drops the images that no show used since the show before the last, so a panel that shows many keeps them all.
-- Each show looks at an image's file once, and reads one that changed, or that came, again, so an image that another program saves shows.
local fs = require("fs")
local IMAGES_KEPT = 64
local images = {}
vars.imageCount = 0
vars.showCount = 0 -- grows with each show, of any panel

local function loadImageCached(path, scale)
  local key = path .. "@" .. scale
  local found = images[key]

  if found and found.usedAt == vars.showCount then
    return found.picture
  end

  local file = fs.info(path)
  local fileSize, modified = file?.size, file?.modified

  if found and (found.fileSize ~= fileSize or found.modified ~= modified) then
    images[key], found, vars.imageCount = nil, nil, vars.imageCount - 1
  end

  if not found then
    if vars.imageCount >= IMAGES_KEPT then
      for kept, entry in pairs(images) do
        if entry.usedAt < vars.showCount - 1 then
          images[kept], vars.imageCount = nil, vars.imageCount - 1
        end
      end
    end

    found = { picture = image.load(path, scale), fileSize = fileSize, modified = modified }
    images[key] = found
    vars.imageCount += 1
  end

  found.usedAt = vars.showCount
  return found.picture
end

shared.lineHeight, shared.clamp, shared.snap, shared.shallowCopy, shared.isEnter = lineHeight, clamp, snap, shallowCopy, isEnter
shared.nextCharacter, shared.previousCharacter, shared.wordStartBefore = nextCharacter, previousCharacter, wordStartBefore
shared.wordEndAfter, shared.isSpace, shared.ellipsize, shared.wrapKept, shared.typedLines = wordEndAfter, isSpace, ellipsize, wrapKept, typedLines
shared.spanFont, shared.layoutSpans, shared.loadImageCached = spanFont, layoutSpans, loadImageCached
