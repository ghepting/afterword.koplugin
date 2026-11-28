-- The list on the What to read next / Pick next screen: KOReader's own Menu (paging, with its page arrows only when a second page is needed) with its rows drawn
-- here. A row is one of:
--
--   { kind = "picks", cards = { { heading, book, why, button, solid }, ... } }
--       up to two single picks side by side, each under its heading: a big cover, the details, a Start button
--   { kind = "lists", columns = { { heading, books, progress = bool }, ... } }
--       up to three groups side by side, each a heading over rows of a small cover, the title, the author and a quiet grey line
--       (which book of a series it is, how far through it you are, and a thin bar for what you are reading)
--
-- The covers of the picks are as big as the screen leaves room for, so the same layout fits portrait and landscape. A book is
-- { path, title, authors, series, series_index, percent, ... } as Suggest makes it. Tapping a book calls menu.on_open(book). Covers are
-- read from KOReader's book-info cache when a row is drawn, so only the page on screen costs anything.
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local Header = require("afterword/header")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local Menu = require("ui/widget/menu")
local OverlapGroup = require("ui/widget/overlapgroup")
local Size = require("ui/size")
local Suggest = require("afterword/suggest")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("gettext")

local Screen = Device.screen
local GREY = Blitbuffer.COLOR_DARK_GRAY

local function s(n) return Screen:scaleBySize(n) end

local function face(size) return Font:getFace("cfont", size) end

local function line_height(f, bold)
    return TextWidget:new { text = "Ag", face = f, bold = bold }:getSize().h
end

-- Sizes for a list `width` wide. A cover is always two thirds as wide as it is tall.
local function dims(width)
    local d = { width = width, pad = s(22), col_gap = s(18), section_gap = s(24), thumb_gap = s(10), row_gap = s(8) }
    d.inner = width - 2 * d.pad
    d.card_w = math.floor((d.inner - d.col_gap) / 2) -- a pick's width
    d.col_w = math.floor((d.inner - 2 * d.col_gap) / 3) -- a list's width
    d.thumb_w = math.min(s(48), math.floor(d.col_w * 0.3)) -- a list's cover is the same size in portrait and landscape: the height is what is scarce
    d.thumb_h = math.floor(d.thumb_w * 1.5)
    d.text_w = d.col_w - d.thumb_w - d.thumb_gap
    d.f_title, d.f_author, d.f_meta, d.f_heading = face(12), face(11), face(11), face(14)
    d.lh_author, d.lh_meta = line_height(d.f_author), line_height(d.f_meta)
    d.lh_heading = line_height(d.f_heading, true)
    d.head_h = d.lh_heading + s(8) -- a heading and the space under it
    d.bar_h = s(3)
    d.f_lead = face(18)
    d.lead_h = s(12) + line_height(d.f_lead, true) + s(10) -- the screen's own heading, over the first row, with the space around it
    return d
end

-- The cover of a book, in a box about w by h: the picture from KOReader's cache, or a plain box with the title when it has none.
local function cover(path, title, w, h, file)
    if not path then -- a book of a want-to-read list that is not on the device: its cover when Hardcover's was fetched, else an empty frame
        local image
        -- Hardcover's covers are about 1500x2200: decoded whole they overflow KOReader's image cache, so decode at the size shown.
        if file then
            pcall(function()
                local bb = require("ui/renderimage"):renderImageFile(file, false, w, h)
                if bb then image = ImageWidget:new { image = bb, width = w, height = h, scale_factor = 0 } end
            end)
        end
        if image then return FrameContainer:new { bordersize = Size.border.thin, padding = 0, margin = 0, image } end
        return FrameContainer:new {
            background = Blitbuffer.COLOR_WHITE, bordersize = Size.border.thin, padding = 0, margin = 0,
            CenterContainer:new { dimen = Geom:new { w = w, h = h },
                TextWidget:new { text = "+", face = Font:getFace("tfont", 22), fgcolor = Blitbuffer.COLOR_GRAY_4 } },
        }
    end
    local image
    pcall(function()
        local BIM = require("bookinfomanager")
        local info = BIM:getBookInfo(path, true)
        if info and info.cover_bb then
            image = ImageWidget:new { image = info.cover_bb, width = w, height = h, scale_factor = 0 } -- fits the box; frees the picture itself
        end
    end)
    if image then
        return FrameContainer:new { bordersize = Size.border.thin, padding = 0, margin = 0, image }
    end
    -- No picture in the cache for this book: a soft grey card with its title in the middle, so a missing cover still looks like a book.
    local grey = Blitbuffer.COLOR_GRAY_E
    local limit = h - s(20)
    local text = TextBoxWidget:new { text = title or "?", face = face(13), bold = true, alignment = "center", width = w - s(20), bgcolor = grey }
    if text:getSize().h > limit then
        text:free()
        text = TextBoxWidget:new {
            text = title or "?", face = face(13), bold = true, alignment = "center", width = w - s(20), bgcolor = grey,
            height = limit, height_overflow_show_ellipsis = true,
        }
    end
    return FrameContainer:new {
        background = grey, bordersize = Size.border.thin, padding = 0, margin = 0,
        CenterContainer:new { dimen = Geom:new { w = w, h = h }, text },
    }
end

-- The grey line under a shelf book's author: which book of its series it is, and how far through it you are.
local function shelf_meta(book, progress)
    local parts = {}
    local number = tonumber(book.series_index)
    if book.series and book.series ~= "" and number then parts[#parts + 1] = string.format(_("Book %s"), string.format("%g", number)) end
    if progress and (tonumber(book.percent) or 0) > 0 then parts[#parts + 1] = string.format("%d%%", book.percent) end
    return #parts > 0 and table.concat(parts, " \u{00B7} ") or nil
end

local function button(text, solid)
    return FrameContainer:new {
        background = solid and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE, bordersize = Size.border.thin, radius = s(6),
        margin = 0, padding = s(5), padding_left = s(18), padding_right = s(18),
        TextWidget:new { text = text, face = face(14), bold = true, fgcolor = solid and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK },
    }
end

-- A small pill with a few words: what a book needs a reader to know before choosing it ("Book 4 missing"). Solid black on the picks;
-- `quiet` (white with a thin outline, like a pick's second button) on the lists below, where it should not shout.
local function badge(text, size, quiet)
    return FrameContainer:new {
        background = quiet and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK, bordersize = quiet and Size.border.thin or 0, radius = s(10), margin = 0,
        padding = s(1), padding_left = s(8), padding_right = s(8),
        TextWidget:new { text = text, face = face(size or 11), bold = true, fgcolor = quiet and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE },
    }
end

-- Text of at most `lines` lines: as tall as it needs, no taller, with an ellipsis when it was cut.
local function capped_text(text, f, width, lines, bold, fgcolor)
    local widget = TextBoxWidget:new { text = text, face = f, width = width, bold = bold, fgcolor = fgcolor }
    local one = TextBoxWidget:new { text = "Ag", face = f, width = width, bold = bold }
    local limit = lines * one:getSize().h -- a text box's own line height, which is not a single text widget's
    one:free()
    if widget:getSize().h > limit + 1 then
        widget:free()
        widget = TextBoxWidget:new { text = text, face = f, width = width, bold = bold, fgcolor = fgcolor, height = limit, height_overflow_show_ellipsis = true }
    end
    return widget
end

local PickRow = InputContainer:extend {}

local function authors_of(book) return book.authors and (tostring(book.authors):gsub("\n", ", ")) or "" end

function PickRow:init()
    local entry = self.entry
    self.ges_events = {
        TapSelect = { GestureRange:new { ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new { ges = "hold", range = self.dimen } },
    }
    local group = VerticalGroup:new { align = "left" }
    if entry.lead then
        group[#group + 1] = VerticalSpan:new { width = s(12) }
        group[#group + 1] = HorizontalGroup:new { HorizontalSpan:new { width = self.d.pad },
            TextWidget:new { text = entry.lead, face = self.d.f_lead, bold = true, max_width = self.d.inner, truncate_with_ellipsis = true } }
        group[#group + 1] = VerticalSpan:new { width = s(10) }
    elseif not entry.at_top then group[#group + 1] = VerticalSpan:new { width = self.d.section_gap } end
    group[#group + 1] = entry.kind == "picks" and self:buildPicks() or self:buildLists()
    self[1] = LeftContainer:new { dimen = Geom:new { w = self.d.width, h = self.dimen.h }, group }
end

local function heading(text, d, width)
    return TextWidget:new { text = text, face = d.f_heading, bold = true, max_width = width, truncate_with_ellipsis = true }
end

-- A pick: the cover on the left, then the title, author, series, why it was picked, and a Start button at the bottom. What does not fit
-- beside the cover is left out, the least important first.
function PickRow:buildCard(card)
    local d = self.d
    local book = card.book
    local image = cover(book.path, book.title, d.pick_w, d.pick_h, book.cover_file)
    local text_w = d.card_w - image:getSize().w - d.thumb_gap - s(18) -- and a margin on the right, so a button is not nearer the next cover than its own
    local btn = button(card.button or _("Start reading"), card.solid)
    local room = d.pick_h - btn:getSize().h - s(6)

    local function parts(why_lines, with_series)
        local list = { { capped_text(book.title or "?", Font:getFace("tfont", 16), text_w, 3, true), 0 } }
        local author = authors_of(book)
        if author ~= "" then list[#list + 1] = { TextWidget:new { text = author, face = face(13), max_width = text_w, truncate_with_ellipsis = true }, s(2) } end
        local series = with_series and Suggest.series_text(book)
        local tag = book.listed and not book.listed_pick and badge(_("TBR"), 10, true) -- on your want-to-read list (a pick made for it says so itself)
        if series then
            local room = tag and (text_w - tag:getSize().w - s(8)) or text_w
            local line = TextWidget:new { text = series, face = face(11), fgcolor = GREY, max_width = room, truncate_with_ellipsis = true }
            if tag then line = HorizontalGroup:new { align = "center", line, HorizontalSpan:new { width = s(8) }, tag } end
            list[#list + 1] = { line, s(2) }
        elseif tag then
            list[#list + 1] = { tag, s(2) }
        end
        local gap = Suggest.gap_text(book)
        if gap then list[#list + 1] = { badge(gap, 11), s(5) } end
        if why_lines > 0 and card.why and card.why ~= "" then list[#list + 1] = { capped_text(card.why, face(12), text_w, why_lines), s(6) } end
        local h = 0
        for _i, p in ipairs(list) do h = h + p[1]:getSize().h + p[2] end
        return list, h
    end
    local list, used
    for _i, try in ipairs({ { 4, true }, { 3, true }, { 2, true }, { 2, false }, { 1, false }, { 0, false } }) do
        list, used = parts(try[1], try[2])
        if used <= room then break end
    end
    local col = VerticalGroup:new { align = "left" }
    for _i, p in ipairs(list) do
        if p[2] > 0 then col[#col + 1] = VerticalSpan:new { width = p[2] } end
        col[#col + 1] = p[1]
    end
    col[#col + 1] = VerticalSpan:new { width = math.max(s(6), d.pick_h - used - btn:getSize().h) }
    col[#col + 1] = btn
    return VerticalGroup:new {
        align = "left",
        heading(card.heading, d, d.card_w),
        VerticalSpan:new { width = s(8) },
        HorizontalGroup:new { align = "top", image, HorizontalSpan:new { width = d.thumb_gap }, col },
    }
end

function PickRow:buildPicks()
    local d = self.d
    local row = HorizontalGroup:new { align = "top", HorizontalSpan:new { width = d.pad } }
    for i, card in ipairs(self.entry.cards) do
        local built = self:buildCard(card)
        row[#row + 1] = built
        if i < #self.entry.cards then row[#row + 1] = HorizontalSpan:new { width = d.card_w - built:getSize().w + d.col_gap } end
    end
    return row
end

-- What a list's text under a book is made of, top to bottom: the title (two lines at most), the author, a grey line, a thin bar.
local function list_text(book, progress, d)
    local col = VerticalGroup:new { align = "left" }
    col[#col + 1] = capped_text(book.title or "?", d.f_title, d.text_w, 2)
    local author = authors_of(book)
    if author ~= "" then col[#col + 1] = TextWidget:new { text = author, face = d.f_author, fgcolor = GREY, max_width = d.text_w, truncate_with_ellipsis = true } end
    local gap = Suggest.gap_short(book)
    local meta = shelf_meta(book, false) -- the percentage is not here: it goes by the bar
    -- the badge goes on the line of "Book 8" (a book that skips ahead has a number), so it costs the row no height
    local meta_widget = meta and TextWidget:new { text = meta, face = d.f_meta, fgcolor = Blitbuffer.COLOR_GRAY_4, max_width = d.text_w, truncate_with_ellipsis = true }
    local pills = {}
    if gap then table.insert(pills, 1, badge(gap, 10, true)) end
    if book.listed then table.insert(pills, 1, badge(_("TBR"), 10, true)) end -- on your want-to-read list; the first to go if the line is too narrow
    local function pills_width(list)
        local w = 0
        for _i, p in ipairs(list) do w = w + p:getSize().w + s(6) end
        return w - s(6)
    end
    if #pills == 2 and pills_width(pills) > d.text_w then table.remove(pills, 1) end
    if #pills > 0 then
        local line = HorizontalGroup:new { align = "center" }
        if meta_widget and meta_widget:getSize().w + s(6) + pills_width(pills) <= d.text_w then
            line[#line + 1] = meta_widget
            line[#line + 1] = HorizontalSpan:new { width = s(6) }
        end
        for i, p in ipairs(pills) do
            line[#line + 1] = p
            if i < #pills then line[#line + 1] = HorizontalSpan:new { width = s(6) } end
        end
        col[#col + 1] = line
    elseif meta_widget then
        col[#col + 1] = meta_widget
    end
    if book.note_line then col[#col + 1] = TextWidget:new { text = book.note_line, face = d.f_meta, fgcolor = Blitbuffer.COLOR_GRAY_4, max_width = d.text_w, truncate_with_ellipsis = true } end
    if progress then
        local percent = math.max(0, math.min(100, tonumber(book.percent) or 0))
        local function bar(w)
            return OverlapGroup:new {
                dimen = Geom:new { w = w, h = d.bar_h },
                LineWidget:new { dimen = Geom:new { w = w, h = d.bar_h }, background = Blitbuffer.COLOR_GRAY_D },
                LineWidget:new { dimen = Geom:new { w = math.max(1, math.floor(w * percent / 100)), h = d.bar_h }, background = Blitbuffer.COLOR_BLACK },
            }
        end
        -- the percentage sits at the end of the bar (small, and close to the line above, so a row grows as little as it can)
        local label = TextWidget:new { text = string.format("%d%%", percent), face = face(10), fgcolor = Blitbuffer.COLOR_GRAY_4 }
        col[#col + 1] = HorizontalGroup:new { align = "center", bar(d.text_w - label:getSize().w - s(8)), HorizontalSpan:new { width = s(8) }, label }
    end
    return col
end

function PickRow:buildLists()
    local d, entry = self.d, self.entry
    local row = HorizontalGroup:new { align = "top", HorizontalSpan:new { width = d.pad } }
    for i, column in ipairs(entry.columns) do
        local col = VerticalGroup:new { align = "left" }
        col[#col + 1] = heading(column.heading, d, d.col_w)
        col[#col + 1] = VerticalSpan:new { width = s(8) }
        for j, book in ipairs(column.books) do
            local text = list_text(book, column.progress, d)
            local line = HorizontalGroup:new {
                align = "top",
                cover(book.path, book.title, d.thumb_w, d.thumb_h, book.cover_file),
                HorizontalSpan:new { width = d.thumb_gap },
                text,
            }
            col[#col + 1] = line
            col[#col + 1] = VerticalSpan:new { width = math.max(0, entry.row_hs[j] - line:getSize().h) + d.row_gap }
        end
        row[#row + 1] = col
        if i < #entry.columns then row[#row + 1] = HorizontalSpan:new { width = d.col_gap } end
    end
    return row
end

-- The book under a touch in this row, or nil; then the card or column it is in (its heading and group).
function PickRow:bookAt(ges)
    local entry, d = self.entry, self.d
    local x = ges.pos.x - self.dimen.x - d.pad
    if x < 0 then return nil end
    if entry.kind == "picks" then
        local card = entry.cards[math.floor(x / (d.card_w + d.col_gap)) + 1]
        return card and card.book, card
    end
    local column = entry.columns[math.floor(x / (d.col_w + d.col_gap)) + 1]
    local y = ges.pos.y - self.dimen.y - (entry.lead and d.lead_h or entry.at_top and 0 or d.section_gap) - d.head_h
    if not column or y < 0 then return nil, column end
    for k, h in ipairs(entry.row_hs) do
        if y < h + d.row_gap then return column.books[k], column end
        y = y - h - d.row_gap
    end
    return nil, column
end

function PickRow:onTapSelect(arg, ges)
    local book = self:bookAt(ges)
    if book then self.menu.on_open(book) end
    return true
end

-- A long press on a book: the owner decides (it asks whether to stop suggesting it).
function PickRow:onHoldSelect(arg, ges)
    local book, where = self:bookAt(ges)
    if book and self.menu.on_hide then self.menu.on_hide(book, where) end
    return true
end

-- Focus handling the Menu expects of its rows (keys on a device without a touch screen); a row just takes it.
function PickRow:onFocus() return true end
function PickRow:onUnfocus() return true end
function PickRow:getFocusIndicatorRegion() return self.dimen end

local PickMenu = Menu:extend {}

-- The title bar is Afterword's own header (mark, title, close), made at the screen's width each time Menu lays itself out.
function PickMenu:init()
    self.custom_title_bar = Header:new { title = _("Afterword"), width = Screen:getWidth(), on_close = function() self:onClose() end, on_mark = self.on_mark }
    Menu.init(self)
    self.footer_box = self[1][1][3] -- the page arrows' container, in Menu's layout: content_group, page_return, footer
    self.page_arrows = self.footer_box and self.footer_box[1]
    self:syncFooter() -- Menu has drawn the first page already, before the container was known
end

-- On one page the arrows say nothing: leave them out (their room went to the picks in setupItemHeights).
function PickMenu:syncFooter()
    if self.footer_box and self.page_arrows then
        self.footer_box[1] = self.one_page and VerticalSpan:new { width = 0 } or self.page_arrows
    end
end

-- The picks take whatever height the lists leave, so on one screen there is a big spotlight, and in landscape the same layout simply
-- has a wider, shorter one. Works out the rows for a screen `avail` tall (see setupItemHeights).
function PickMenu:layout(avail)
    local d = dims(self.inner_dimen.w)
    self.dims = d
    local lead = (self.title and self.item_table[1]) and d.lead_h or 0 -- the heading's height, over the first row
    if self.item_table[1] then self.item_table[1].lead = self.title end
    -- how tall each row of a list needs to be: the tallest book in it, across the columns, so the columns line up. (A row with a
    -- badge and a percentage is taller than the others, and only that row grows.)
    for _i, item in ipairs(self.item_table) do
        if item.kind == "lists" then
            item.row_hs_all = {}
            for _j, column in ipairs(item.columns) do
                column.all = column.all or column.books
                for k, book in ipairs(column.all) do
                    local text = list_text(book, column.progress, d)
                    item.row_hs_all[k] = math.max(item.row_hs_all[k] or d.thumb_h, text:getSize().h)
                    text:free()
                end
            end
        end
    end
    -- how many rows a list may have: the picks above need a cover worth looking at, so on a short (landscape) screen the lists are shorter
    local pick_min = s(140)
    local blocks = 0 -- how many rows of lists share the screen: each needs a heading and a gap, and its rows come out of the same space
    for _i, item in ipairs(self.item_table) do
        if item.kind == "lists" then blocks = blocks + 1 end
    end
    blocks = math.max(blocks, 1)
    local budget = avail - lead - (blocks + 1) * (d.section_gap + d.head_h) - pick_min - s(6) + blocks * d.row_gap
    local most = 0
    for _i, item in ipairs(self.item_table) do
        if item.kind == "lists" then most = math.max(most, #item.row_hs_all) end
    end
    local rows = 0 -- as many rows as the room allows, each list counting its own rows' heights; two at least
    for n = 1, most do
        local used = 0
        for _i, item in ipairs(self.item_table) do
            if item.kind == "lists" then
                for k = 1, math.min(n, #item.row_hs_all) do used = used + item.row_hs_all[k] + d.row_gap end
            end
        end
        if used > budget then break end
        rows = n
    end
    rows = math.max(2, rows)
    local first_lists
    for i, item in ipairs(self.item_table) do
        item.at_top = i == 1
        if item.kind == "lists" then
            local count = 0
            for _j, column in ipairs(item.columns) do
                column.books = {}
                for k = 1, math.min(rows, #column.all) do column.books[k] = column.all[k] end
                count = math.max(count, #column.books)
            end
            item.row_hs = {}
            local body = d.head_h - d.row_gap
            for k = 1, count do
                item.row_hs[k] = item.row_hs_all[k]
                body = body + item.row_hs[k] + d.row_gap
            end
            item.body_h = body
            first_lists = first_lists or item
        end
    end
    -- the picks: as tall as is left after one row of lists on the same screen, and no wider than a pick's card has room for
    local fixed = first_lists and (d.section_gap + first_lists.body_h) or 0
    local want = avail - lead - fixed - d.section_gap - d.head_h - s(6)
    d.pick_h = math.floor(math.max(s(96), math.min(want, math.floor(d.card_w * 0.5 * 1.5)) - s(12)) * 0.87)
    d.pick_w = math.floor(d.pick_h / 1.5)
    -- when the whole list fits with room to spare, the space goes between the picks and the lists, not as a hole at the bottom
    if #self.item_table <= 2 and first_lists then
        local spare = avail - lead - (d.head_h + d.pick_h) - (d.section_gap + first_lists.body_h)
        if spare > 0 then d.section_gap = d.section_gap + math.min(spare, s(36)) end
    end
    local function height(item)
        local top = item.lead and d.lead_h or item.at_top and 0 or d.section_gap
        if item.kind == "picks" then return top + d.head_h + d.pick_h end
        return top + item.body_h
    end
    self.page_items = {}
    local items, used = {}, 0
    for i, item in ipairs(self.item_table) do
        item.at_top = #items == 0
        item.height = height(item)
        if used + item.height > avail and #items > 0 then
            table.insert(self.page_items, items)
            items, used = {}, 0
            item.at_top = true
            item.height = height(item)
        end
        table.insert(items, i)
        used = used + item.height
    end
    table.insert(self.page_items, items)
end

-- How tall each row is, and which rows fit on which page: Menu's own rule, with this module's row heights. The page arrows take room at
-- the bottom, so the layout is tried without them first: when everything fits on one page they are not shown, and their room goes to the
-- picks. Only a screen too small for that gets the arrows and a second page.
function PickMenu:setupItemHeights()
    local top = self.title_bar and self.title_bar:getHeight() or 0
    local footer = self.inner_dimen.h - top - self.available_height
    self:layout(self.available_height + footer)
    self.one_page = #self.page_items == 1
    if self.one_page then
        self.available_height = self.available_height + footer
    else
        self:layout(self.available_height)
    end
end

-- Menu:updateItems with this module's rows in place of MenuItem.
function PickMenu:updateItems(select_number, no_recalculate_dimen)
    local old_dimen = self.dimen and self.dimen:copy()
    self.layout = {}
    self.item_group:clear()
    self.page_info:resetLayout()
    self.return_button:resetLayout()
    self.content_group:resetLayout()
    self:_recalculateDimen(no_recalculate_dimen)

    for idx, index in ipairs(self.page_items[self.page] or {}) do
        local item = self.item_table[index]
        item.idx = index
        if index == self.itemnumber then select_number = idx end
        local dimen = self.item_dimen:copy()
        dimen.h = item.height
        local row = PickRow:new { entry = item, menu = self, dimen = dimen, d = self.dims }
        table.insert(self.item_group, row)
        table.insert(self.layout, { row })
    end

    self:updatePageInfo(select_number)
    self:syncFooter()
    self:mergeTitleBarIntoLayout()
    UIManager:setDirty(self.show_parent, function()
        return "ui", old_dimen and old_dimen:combine(self.dimen) or self.dimen
    end)
end

-- What other screens of the plugin (prefs.lua) share with this one: its covers, its fonts and its scale.
PickMenu.helpers = { cover = cover, face = face, s = s, GREY = GREY, line_height = line_height }

return PickMenu
