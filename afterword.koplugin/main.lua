local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local ButtonDialog = require("ui/widget/buttondialog")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local Series = require("afterword/series")
local Stats = require("afterword/stats")
local Store = require("afterword/store")
local AfterwordScreen = require("afterword/screen")
local Finish = require("afterword/finish")
local Suggest = require("afterword/suggest")
local Dispatcher = require("dispatcher")
local Updater = require("afterword/updater")
local Installer = require("afterword/installer")

local Afterword = WidgetContainer:extend {
    name = "afterword",
    is_doc_only = false, -- loaded in the file browser too, so it can be set up before a book is opened
}

local SETTING = "afterword_enabled"
local COLLECTION = "afterword_collection" -- the name of a collection to suggest from, or unset
local Exclusions = require("afterword/exclusions")

-- What the person told Afterword not to suggest (books, authors, series, whole rows, collections, snoozes), in KOReader's settings.
local function exclusions() return Exclusions.new(G_reader_settings) end

local SNOOZE_DAYS = 30

local function enabled()
    return G_reader_settings:readSetting(SETTING) ~= false -- on unless switched off
end

-- A gesture, profile or hotkey can start this from KOReader's action list.
function Afterword:onDispatcherRegisterActions()
    Dispatcher:registerAction("afterword_next",
        { category = "none", event = "AfterwordNext", title = _("Afterword: what to read next"), general = true })
end

function Afterword:onAfterwordNext()
    self:showWhatNext()
    return true
end

function Afterword:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    -- KOReader's own handler for the last page is registered before any plugin and does not stop the event, so both would run.
    -- This session's copy of it is wrapped: with Afterword on it shows the Afterword screen, with it off (or for the quickstart
    -- guide) it is KOReader's own, untouched.
    local status = self.ui.status
    if status and not status._afterword_original then
        status._afterword_original = status.onEndOfBook
        local plugin = self
        status.onEndOfBook = function(this, ...)
            if enabled() and plugin:handleEnd() then return end
            return this._afterword_original(this, ...)
        end
    end
end

function Afterword:addToMainMenu(menu_items)
    menu_items.afterword = {
        sorting_hint = "tools",
        text = _("Afterword"),
        sub_item_table = {
            {
                text = _("Show at the end of a book"),
                help_text = _("Show this screen when you reach the end of a book, instead of KOReader's end-of-book popup."),
                checked_func = enabled,
                callback = function() G_reader_settings:saveSetting(SETTING, not enabled()) end,
            },
            {
                text_func = function()
                    local name = G_reader_settings:readSetting(COLLECTION)
                    return name and T(_("Suggest from the collection: %1"), name) or _("Suggest from a collection\u{2026}")
                end,
                help_text = _("Pick next also offers the first books of a collection you choose here."),
                keep_menu_open = true,
                callback = function(touchmenu_instance) self:chooseCollection(touchmenu_instance) end,
            },
            {
                text = _("What to read next"),
                help_text = _("Pick something else to read, from a book you have open or from the file browser. It can also be started from a gesture."),
                callback = function(touchmenu_instance)
                    if touchmenu_instance then touchmenu_instance:closeMenu() end
                    self:showWhatNext()
                end,
            },
            {
                text_func = function()
                    local n = exclusions():total()
                    return n > 0 and T(_("Preferences (%1 saved)\u{2026}"), n) or _("Preferences\u{2026}")
                end,
                help_text = _("What you told Afterword not to suggest: books, authors, series, rows of the list and collections. Also reached by tapping the mark in the list's header."),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:showPreferences(function() if touchmenu_instance then touchmenu_instance:updateItems() end end)
                end,
            },
            {
                text = _("Check for updates"),
                help_text = _("Ask GitHub whether a newer Afterword has been released, and install it if you want. Only when you tap this."),
                keep_menu_open = true,
                callback = function() self:checkForUpdates() end,
            },
        },
    }
end

-- Where a book stands, in the words suggest.lua uses.
local function status_of(path)
    local BookList = require("ui/widget/booklist")
    local info = BookList.getBookInfo(path)
    if not info or not info.been_opened then return "new" end
    if info.status == "complete" or (tonumber(info.percent_finished) or 0) >= 1 then return "complete" end
    if info.status == "abandoned" then return "abandoned" end
    return "reading"
end

-- What the screen needs, gathered from KOReader's databases; each piece may be missing.
function Afterword:gather()
    local file = self.ui.document and self.ui.document.file
    local out = { file = file, lines = {}, title = nil, author = nil, series_text = nil, cover = nil, next = nil }
    local props = self.ui.doc_props or {}
    out.title = props.display_title or props.title or (file and file:match("([^/]+)%.%w+$")) or "?"
    out.author = props.authors and (tostring(props.authors):gsub("\n", ", ")) or nil
    local md5 = self.ui.doc_settings and self.ui.doc_settings:readSetting("partial_md5_checksum")
    local ok, err = pcall(function()
        local SQ3 = require("lua-ljsqlite3/init")
        local db = SQ3.open(DataStorage:getSettingsDir() .. "/statistics.sqlite3", "ro")
        local stats = Store.book_stats(db, md5, os.time())
        db:close()
        if stats then out.lines = Stats.lines(stats) end
    end)
    if not ok then logger.warn("afterword: could not read the statistics: " .. tostring(err)) end
    ok, err = pcall(function()
        local BIM = require("bookinfomanager")
        BIM:openDbConnection()
        local library = Store.library(BIM.db_conn)
        for _i, r in ipairs(Series.after(library, file)) do
            if status_of(r.path) ~= "complete" then out.next = r; break end -- the first one after this you have not finished
        end
        local pos = Series.position(library, file)
        if pos then out.series_text = string.format("%s #%s", pos.series, string.format("%g", pos.index)) end
        local info = BIM:getBookInfo(file, true)
        if info and info.has_cover and info.cover_bb then out.cover = info.cover_bb end
    end)
    if not ok then logger.warn("afterword: could not read the library: " .. tostring(err)) end
    return out
end

-- The rating KOReader keeps for this book (0 when none).
function Afterword:rating()
    local summary = self.ui.doc_settings and self.ui.doc_settings:readSetting("summary")
    return summary and tonumber(summary.rating) or 0
end

-- The stars write where KOReader's own book status page does: the book's summary, and the book list's copy of it.
function Afterword:setRating(n)
    local summary = self.ui.doc_settings:readSetting("summary") or {}
    summary.rating = n ~= 0 and n or nil
    summary.modified = os.date("%Y-%m-%d", os.time())
    self.ui.doc_settings:saveSetting("summary", summary)
    pcall(function()
        require("ui/widget/booklist").setBookInfoCacheProperty(self.ui.document.file, "rating", n)
    end)
end

-- Asks which collection to suggest from (or none).
function Afterword:chooseCollection(touchmenu_instance)
    local ReadCollection = require("readcollection")
    local buttons = {}
    local dialog
    local names = {}
    for name in pairs(ReadCollection.coll or {}) do names[#names + 1] = name end
    table.sort(names, function(a, b) return a:lower() < b:lower() end)
    local function choose(name)
        if name then G_reader_settings:saveSetting(COLLECTION, name) else G_reader_settings:delSetting(COLLECTION) end
        UIManager:close(dialog)
        if touchmenu_instance then touchmenu_instance:updateItems() end
    end
    buttons[#buttons + 1] = { { text = _("None"), callback = function() choose(nil) end } }
    for _i, name in ipairs(names) do
        buttons[#buttons + 1] = { { text = name, callback = function() choose(name) end } }
    end
    local ButtonDialog = require("ui/widget/buttondialog")
    dialog = ButtonDialog:new { title = _("Suggest from which collection?"), buttons = buttons }
    UIManager:show(dialog)
end

-- The books of a KOReader collection, in its order (none when it is gone).
local function collection_paths(name)
    local paths = {}
    pcall(function()
        for _i, item in ipairs(require("readcollection"):getOrderedCollection(name) or {}) do paths[#paths + 1] = item.file end
    end)
    return paths
end

-- What to read next, in groups, for the book just finished.
function Afterword:suggestions(file, without, just_finished, expand)
    local library, history, collection = {}, {}, nil
    local ok, err = pcall(function()
        local BIM = require("bookinfomanager")
        BIM:openDbConnection()
        library = Store.books(BIM.db_conn)
    end)
    if not ok then logger.warn("afterword: could not read the library: " .. tostring(err)) end
    pcall(function()
        -- KOReader's own manual is in the history after a first run; it is not something to read next.
        local manual = require("ui/quickstart").quickstart_filename
        for _i, item in ipairs(require("readhistory").hist or {}) do
            if item.file ~= manual then history[#history + 1] = item.file end
        end
    end)
    local ex = exclusions()
    local name = G_reader_settings:readSetting(COLLECTION)
    if name and not ex:has("collection", name) then
        local paths = collection_paths(name)
        if #paths > 0 then collection = { name = name, paths = paths } end
    end
    local lfs = require("libs/libkoreader-lfs")
    -- The books you mean to read, from the lists you imported: those you own are tagged and boosted, the rest may get a row.
    local Wanted = require("afterword/wanted")
    local merged = Wanted.merged(G_reader_settings)
    local wanted, unowned
    if #merged.books > 0 then
        local owned, missing = Wanted.match(merged, library)
        wanted = owned
        if Wanted.show_unowned(G_reader_settings) then
            unowned = missing
            local dir = require("afterword/hardcover").cover_dir() -- a cover fetched when Hardcover was synced, found by the book's name
            for _i, w in ipairs(unowned) do
                local file = dir .. "/" .. Wanted.cover_name(w)
                if lfs.attributes(file, "mode") == "file" then w.cover_file = file end
            end
        end
    end
    return Suggest.groups {
        per_group = 6, -- more than a row shows: the page takes as many as it has room for
        wanted = wanted, boost = Wanted.boost(G_reader_settings), unowned = unowned,
        current = file, follow = (not file) and history[1] or nil, finished = just_finished and file or nil, library = library, status_of = status_of, without = without,
        rating_of = function(path)
            local info = require("ui/widget/booklist").getBookInfo(path)
            return info and tonumber(info.rating) or 0
        end,
        percent_of = function(path)
            local info = require("ui/widget/booklist").getBookInfo(path)
            return info and tonumber(info.percent_finished) or 0
        end,
        modified_of = function(path) return lfs.attributes(path, "modification") or 0 end,
        put_down_of = function(path) -- the day the status was set to On hold, kept by KOReader with the book's settings
            local ok, when = pcall(function()
                local summary = require("docsettings"):open(path):readSetting("summary")
                local y, m, d = tostring(summary and summary.modified or ""):match("^(%d+)-(%d+)-(%d+)")
                return y and os.time { year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 12 } or nil
            end)
            return ok and when or nil
        end,
        history = history, collection = collection,
        hidden = ex:hidden_paths(os.time(), collection_paths), hidden_authors = ex:get("author"), hidden_series = ex:get("series"),
        hidden_groups = ex:get("group"), expand = expand,
    }
end

local function first_author(book)
    return tostring(book.authors or ""):match("[^\n]+")
end

-- A touch on a book: one sheet with everything that can be done with it, so nothing is hidden behind a second press. `where` is the card or
-- column it sits in (its heading and group; a row is switched off in Preferences, not here); `go` opens it. `again` rebuilds the screen once something is hidden; an Undo bar then offers to put it back.
function Afterword:askAboutBook(book, where, again, go)
    local Sheet = require("afterword/sheet")
    local ex = exclusions()
    local function hide(kind, key, value, said)
        ex:add(kind, key, value)
        again()
        Sheet.Toast.show { text = said, undo_text = _("Undo"), on_undo = function() ex:remove(kind, key); again() end }
    end
    local author = first_author(book)
    local about = author or ""
    local series = require("afterword/suggest").series_text(book)
    if series then about = (about ~= "" and about .. " \u{00B7} " or "") .. series end
    -- Stop suggesting: which of the things it is part of? A sheet of its own, so the first one stays short.
    local function stop()
        local choices = {
            { title = _("This book"), subtitle = _("It stays in your library"),
              callback = function() hide("book", book.path, nil, T(_("Hidden: %1"), book.title or "?")) end },
        }
        if author and author ~= "" then
            choices[#choices + 1] = { title = T(_("Author: %1"), author), subtitle = _("Never suggest this author"),
                callback = function() hide("author", author, nil, T(_("Hidden: books by %1"), author)) end }
        end
        if book.series and book.series ~= "" then
            choices[#choices + 1] = { title = T(_("Series: %1"), book.series), subtitle = _("Never suggest this series"),
                callback = function() hide("series", book.series, nil, T(_("Hidden: the series %1"), book.series)) end }
        end
        UIManager:show(Sheet.Sheet:new { title = book.title or "?", subtitle = _("Stop suggesting\u{2026}"), cover_path = book.path, options = choices, cancel_text = _("Cancel") })
    end
    local options = {
        { title = _("Snooze"), subtitle = T(_("Ask again in %1 days"), SNOOZE_DAYS),
          callback = function() hide("snooze", book.path, os.time() + SNOOZE_DAYS * Exclusions.DAY, T(_("Snoozed for %1 days: %2"), SNOOZE_DAYS, book.title or "?")) end },
        { title = _("Stop suggesting"), subtitle = _("This book, its author or its series"), callback = stop },
    }
    local tags = {}
    for i = 1, math.min(5, #(book.tags or {})) do tags[i] = book.tags[i] end
    local description = tostring(book.description or ""):gsub("<[^>]*>", " "):gsub("&nbsp;", " "):gsub("&amp;", "&"):gsub("&#?%w+;", ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    UIManager:show(Sheet.Sheet:new { title = book.title or "?", subtitle = about, cover_path = book.path, options = options, cancel_text = _("Cancel"),
        tags = table.concat(tags, " \u{00B7} "), description = description,
        action = go and { text = _("Start reading"), callback = go } or nil }) -- the book's own button, beside it
end

-- The list again, with whatever changed.
function Afterword:reshow(info, on_open, opts)
    if self.picker then UIManager:close(self.picker); self.picker = nil end
    self:showPicker(info, on_open, opts)
end

-- A book of your want-to-read list that is not in the library: there is nothing to open, so a sheet says so and offers to stop showing them.
function Afterword:askAboutUnowned(book, again)
    local Sheet = require("afterword/sheet")
    local Wanted = require("afterword/wanted")
    local about = tostring(book.authors or ""):gsub("\n", ", ")
    local series = Suggest.series_text(book)
    if series then about = (about ~= "" and about .. " \u{00B7} " or "") .. series end
    about = (about ~= "" and about .. " \u{00B7} " or "") .. _("not on this device")
    UIManager:show(Sheet.Sheet:new { title = book.title or "?", subtitle = about, options = {
        { title = _("Stop showing books I don't own"), subtitle = _("Turn the Want to read row off. Switch it on again in Preferences."),
          callback = function() Wanted.set_show_unowned(G_reader_settings, false); again() end },
    }, cancel_text = _("Cancel") })
end

-- The mark in the list's header opens this, as ShelfSpace's logo does: the plugin's own few actions.
function Afterword:showMarkMenu(after_preferences)
    local dialog
    local function act(fn) return function() UIManager:close(dialog); fn() end end
    dialog = ButtonDialog:new {
        title = _("Afterword"), title_align = "center",
        buttons = {
            { { text = _("Preferences"), callback = act(function() self:showPreferences(after_preferences) end) },
              { text = _("Check for updates"), callback = act(function() self:checkForUpdates() end) } },
            { { text = _("Close Afterword"), callback = act(function() if self.picker then UIManager:close(self.picker); self.picker = nil end end) } },
        },
    }
    UIManager:show(dialog)
end

-- What the person told Afterword not to suggest, in one place. `on_done` runs when it is closed.
-- What the screens of Preferences call for a book that was tapped (a book of a want-to-read list): its sheet, whose Open closes them and opens it.
function Afterword:openFromPrefs(path, book)
    local Prefs = require("afterword/prefs")
    self:askAboutBook(book or { path = path }, nil, function() local menu = Prefs.top(); if menu then menu:rebuild() end end,
        function() Prefs.close_all(true); self:openBook(path) end)
end

function Afterword:showPreferences(on_done)
    require("afterword/prefs").show(on_done, function(path, book) self:openFromPrefs(path, book) end)
end

-- The list when it has nothing in it: either nothing has been hidden (so there is nothing to suggest from), or what was hidden
-- covers the whole library, and Preferences is the way back.
function Afterword:showNothing(reshow)
    local Empty = require("afterword/empty")
    local ex = exclusions()
    if ex:total() == 0 then
        UIManager:show(Empty:new {
            heading = _("Nothing to suggest yet"),
            text = _("Afterword suggests from the books in your library.\n\nOnce you add some, it picks the next one in a series you are reading, something you will like, and what you left half done."),
            buttons = { { text = _("Close"), solid = true, callback = function() end } },
        })
        return
    end
    local parts = {}
    local function count(kind, one, many)
        local n = ex:count(kind)
        if n > 0 then parts[#parts + 1] = T(n == 1 and one or many, n) end
    end
    local books = ex:count("book") + ex:count("snooze")
    if books > 0 then parts[#parts + 1] = T(books == 1 and _("%1 book") or _("%1 books"), books) end
    count("author", _("%1 author"), _("%1 authors"))
    count("series", _("%1 series"), _("%1 series"))
    count("group", _("%1 row"), _("%1 rows"))
    count("collection", _("%1 collection"), _("%1 collections"))
    UIManager:show(Empty:new {
        heading = _("Everything is hidden"),
        text = _("You told Afterword not to suggest anything in your library."),
        detail = table.concat(parts, " \u{00B7} "),
        buttons = {
            { text = _("Open Preferences"), solid = true, callback = function() self:showPreferences(reshow) end },
            { text = _("Close"), callback = function() end },
        },
    })
end

-- "All ›" on a column's heading: every book of that row, in pages. Want to read is the list browser. Closing it shows the picks again, in
-- case something was hidden on the way.
function Afterword:showAll(column, info, on_open, opts)
    local Prefs = require("afterword/prefs")
    local function open(path, book) self:openFromPrefs(path, book) end
    local group, title = column.group, column.heading
    local back = function() self:reshow(info, on_open, opts) end
    if group == "want_to_read" then
        Prefs.open(Prefs.screens.browse("all"), back, open)
        return
    end
    local order = {
        started = _("most recent first"), recently_added = _("newest first"), collection = _("in the order of the collection"),
        on_hold = _("the longest wait first"), more_by_author = _("series together, in order"),
    }
    Prefs.open(Prefs.screens.books {
        title = title, order = order[group],
        load = function()
            for _i, g in ipairs(self:suggestions(info.file, opts.without, opts.just_finished, "*")) do
                if g.name == group then return g.books end
            end
            return {}
        end,
        on_book = function(book, again)
            self:askAboutBook(book, { group = group, heading = title }, again, function() Prefs.close_all(true); self:openBook(book.path) end)
        end,
    }, back, open)
end

-- The list of suggestions. Tapping a book opens it; pressing and holding one offers to stop suggesting it.
-- `opts.title` names it; `opts.without` leaves out the groups that are about the book you are leaving; `opts.just_finished` says the
-- open book has been finished, so its sequel is next in line although it may not be marked finished yet.
function Afterword:showPicker(info, on_open, opts)
    opts = opts or {}
    local PickMenu = require("afterword/picklist")
    local groups = self:suggestions(info.file, opts.without, opts.just_finished)
    -- how many books each group has in all, for the badge on its heading (and no badge when the row already shows them all)
    local totals = {}
    for _i, g in ipairs(self:suggestions(info.file, opts.without, opts.just_finished, "*")) do totals[g.name] = #g.books end
    totals.want_to_read = #require("afterword/wanted").merged(G_reader_settings).books
    local first_author = info.author and info.author:match("^[^,]+") or nil
    local heading = {
        next_in_series = function() return _("Next in the series") end,
        more_by_author = function(g)
            local who = first_author or g.author_name
            return who and T(_("More by %1"), who) or _("More by this author")
        end,
        collection = function(g) return T(_("From %1"), g.collection_name or "") end,
        picked_for_you = function() return _("Picked for you") end,
        something_different = function() return _("Something different") end,
        recently_added = function() return _("Recently added") end,
        on_hold = function() return _("On hold") end,
        want_to_read = function() return _("Want to read") end,
        started = function() return _("Keep reading") end,
    }
    -- The first two single picks sit side by side at the top; every other group (and any further single pick) is a column of books
    -- below them, three columns to a row.
    local single = { next_in_series = true, picked_for_you = true, something_different = true }
    local items, cards, columns = {}, {}, {}
    local strip -- the Want to read row: its books side by side in one row, not a column of its own with two empty places beside it
    for _i, g in ipairs(groups) do
        local name = (heading[g.name] or function() return g.name end)(g)
        if single[g.name] and #cards < 2 then
            local book = g.books[1]
            cards[#cards + 1] = {
                heading = name, group = g.name, book = book, why = (Suggest.explain(g.name, book, g)),
                solid = #cards == 0, button = _("Start reading"),
            }
        elseif g.name == "want_to_read" then
            strip = {}
            for k, book in ipairs(g.books) do
                strip[k] = { heading = k == 1 and name or " ", group = g.name, books = { book }, more = k == 1, total = totals[g.name] }
            end
        else
            columns[#columns + 1] = { heading = name, group = g.name, books = g.books, progress = g.name == "started", more = true, total = totals[g.name] }
        end
    end
    if #cards > 0 then items[#items + 1] = { kind = "picks", cards = cards } end
    -- Rows of three columns. A last row with fewer is never left half empty: one column spreads across the row, one book in each third;
    -- two share it, each half again as wide.
    for first = 1, #columns, 3 do
        local row = {}
        for i = first, math.min(first + 2, #columns) do row[#row + 1] = columns[i] end
        local item = { kind = "lists", columns = row }
        if #row == 1 then
            local column, books = row[1], row[1].books
            local n = math.min(3, #books) -- one line of three, as the Want to read row is; the rows above get the height
            item.columns = {}
            for k = 1, n do
                item.columns[k] = { heading = k == 1 and column.heading or " ", group = column.group, books = {}, more = k == 1 and column.more or nil, total = column.total, progress = column.progress }
            end
            for k = 1, n do table.insert(item.columns[(k - 1) % 3 + 1].books, books[k]) end
        elseif #row == 2 then
            item.spans = { 1.5, 1.5 }
        end
        items[#items + 1] = item
    end
    if strip then items[#items + 1] = { kind = "lists", columns = strip } end
    if #items == 0 then
        self:showNothing(function() self:showPicker(info, on_open, opts) end)
        return
    end
    -- A touch or a long press on a book: its sheet (a book you do not have gets its own, which cannot be opened or hidden).
    local function sheet(book, where)
        if book.unowned then self:askAboutUnowned(book, function() self:reshow(info, on_open, opts) end) return end
        self:askAboutBook(book, where, function() self:reshow(info, on_open, opts) end, function() on_open(book.path) end)
    end
    local menu
    menu = PickMenu:new {
        title = opts.title or _("Pick next"), item_table = items, items_max_lines = 2, -- rows of different heights: PickMenu measures and draws them
        is_borderless = true, is_popout = false, covers_fullscreen = true, is_enable_shortcut = false,
        close_callback = function() UIManager:close(menu) end,
        on_open = function(book, direct, where) -- `direct`: the Start reading button, which says what it does
            if direct and not book.unowned then on_open(book.path) else sheet(book, where) end
        end,
        on_hide = sheet,
        on_all = function(column) self:showAll(column, info, on_open, opts) end,
        on_mark = function()
            self:showMarkMenu(function()
                if self.picker then UIManager:close(self.picker); self.picker = nil end
                self:showPicker(info, on_open, opts) -- the same list, with whatever changed
            end)
        end,
    }
    self.picker = menu
    UIManager:show(menu)
    return menu
end

-- Opens a book from wherever the person is: the reader switches documents, the file browser opens the reader.
function Afterword:openBook(path)
    if self.picker then UIManager:close(self.picker); self.picker = nil end
    if self.ui.document then
        self.ui:switchDocument(path)
    else
        require("apps/reader/readerui"):showReader(path)
    end
end

-- What to read next, on request: from a book you have open (and are perhaps not into) or from the file browser. The book you leave
-- stays as it is, still "reading", and turns up under "Pick up where you left off".
function Afterword:showWhatNext()
    local file = self.ui.document and self.ui.document.file
    self:showPicker({ file = file }, function(path) self:openBook(path) end, {
        title = _("What to read next"),
        -- Those two are about the book you are leaving; from the file browser they follow on from the book you read last.
        without = file and { next_in_series = true, more_by_author = true } or nil,
    })
end

-- The reader's book status as KOReader keeps it ("complete", "reading", ...), or nil.
function Afterword:status()
    local summary = self.ui.doc_settings and self.ui.doc_settings:readSetting("summary")
    return summary and summary.status or nil
end

-- Writes a status the way KOReader's own "mark as finished" does: the book's summary and the book list's copy.
function Afterword:setStatus(status)
    local summary = self.ui.doc_settings:readSetting("summary") or {}
    summary.status = status
    summary.modified = os.date("%Y-%m-%d", os.time())
    self.ui.doc_settings:saveSetting("summary", summary)
    pcall(function()
        require("ui/widget/booklist").setBookInfoCacheProperty(self.ui.document.file, "status", status)
    end)
end

-- Shows the screen and returns true, or returns nil to leave the end of the book to KOReader.
function Afterword:handleEnd()
    local QuickStart = require("ui/quickstart")
    if G_reader_settings:readSetting("lastfile") == QuickStart.quickstart_filename then return nil end
    if not (self.ui.document and self.ui.document.file) then return nil end
    local info = self:gather()
    local was = self:status()
    local finished = Finish.default(G_reader_settings:isTrue("end_document_auto_mark"), was)
    -- Leaving the screen applies the box.
    local function close()
        local status = Finish.status_after(was, finished)
        if status then self:setStatus(status) end
        if self.screen then UIManager:close(self.screen); self.screen = nil end
    end
    self.screen = AfterwordScreen:new {
        title = info.title, author = info.author, series_text = info.series_text, cover = info.cover,
        lines = info.lines, rating = self:rating(),
        on_rate = function(n) self:setRating(n) end,
        finished = finished, on_finished = function(checked) finished = checked end,
        next_title = info.next and info.next.title or nil,
        on_next = function()
            close()
            self.ui:switchDocument(info.next.path)
        end,
        on_pick = function()
            self:showPicker(info, function(path)
                close()
                self.ui:switchDocument(path)
            end, { just_finished = true })
        end,
        on_done = close,
    }
    UIManager:show(self.screen)
    logger.info("afterword: screen shown for " .. tostring(info.file))
    return true
end

-- One dialog at a time: a second tap while one is up (easy on a slow e-ink screen) is ignored, so dialogs cannot stack.
function Afterword:showDialog(make)
    -- Not called `dialog`: inside a book the reader gives every plugin a `dialog` field that points at itself, which would make
    -- this guard refuse to show anything.
    if self.popup and UIManager:isWidgetShown(self.popup) then return end
    self.popup = make()
    UIManager:show(self.popup)
end

function Afterword:notify(text)
    self:showDialog(function() return InfoMessage:new { text = text } end)
end

-- The version this copy says it is, from its own _meta.lua.
function Afterword:currentVersion()
    local ok, meta = pcall(dofile, self.path .. "/_meta.lua")
    return ok and type(meta) == "table" and meta.version or "0.0.0"
end

-- Asks GitHub for the latest release, when online, and says what it found. Runs only when asked.
function Afterword:checkForUpdates()
    local current = self:currentVersion()
    require("ui/network/manager"):runWhenOnline(function()
        local busy = InfoMessage:new { text = _("Checking for updates…") }
        UIManager:show(busy)
        UIManager:forceRePaint()
        local result = Updater.check(current)
        UIManager:close(busy)
        self:showUpdateResult(current, result)
    end)
end

-- Why an update cannot be installed here, or nil when it can: this copy is a link to a source checkout, which an update would swap
-- out from under the developer.
function Afterword:updateBlockedReason()
    if lfs.symlinkattributes(self.path, "mode") == "link" then
        return _("This copy of Afterword is a link to a source checkout, so it is updated with git, not from here.")
    end
end

function Afterword:showUpdateResult(current, result)
    local blocked = self:updateBlockedReason()
    self:showDialog(function()
        local dialog
        local function act(fn)
            return function()
                UIManager:close(dialog)
                fn()
            end
        end
        local rows = {}
        local text = Updater.message(result, current)
        if result.state == "available" then
            if blocked then
                text = text .. "\n\n" .. blocked
            elseif result.asset then
                table.insert(rows, { { text = _("Update now"), callback = act(function() self:confirmInstall(current, result) end) } })
            end
            table.insert(rows, { { text = _("Close"), callback = act(function() end) } })
            -- A viewer scrolls long release notes and keeps its buttons on screen, which a dialog's title does not.
            dialog = require("ui/widget/textviewer"):new { title = _("Update available"), text = text, buttons_table = rows }
            return dialog
        end
        table.insert(rows, { { text = _("Close"), callback = act(function() end) } })
        dialog = ButtonDialog:new { title = text, title_align = "center", buttons = rows }
        return dialog
    end)
end

function Afterword:confirmInstall(current, result)
    local blocked = self:updateBlockedReason()
    if blocked then self:notify(blocked) return end
    self:showDialog(function()
        return ConfirmBox:new {
            text = T(_("Update Afterword from %1 to %2?\n\nThis downloads %3, checks it against GitHub's checksum, installs it and offers to restart KOReader. If anything goes wrong nothing is changed, and the current version is kept as afterword.koplugin.old."),
                current, result.latest, util.getFriendlySize(result.asset.size or 0)),
            ok_text = _("Update"),
            ok_callback = function() self:installUpdate(result) end,
        }
    end)
end

-- Downloads, checks and installs the release in `result` (see Updater.interpret) over this plugin.
function Afterword:installUpdate(result)
    -- The confirm box is still up while its callback runs, and showDialog shows nothing over a popup.
    if self.popup then UIManager:close(self.popup) end
    local busy = InfoMessage:new { text = _("Updating Afterword…") }
    UIManager:show(busy)
    UIManager:forceRePaint()
    local cache = DataStorage:getDataDir() .. "/cache"
    lfs.mkdir(cache)
    lfs.mkdir(cache .. "/afterword")
    local ok, err = Installer.install(result.asset, result.latest, self.path, cache .. "/afterword/update.zip")
    UIManager:close(busy)
    if not ok then
        self:notify(T(_("The update was not installed, and nothing was changed.\n\n%1"), tostring(err)))
        return
    end
    local can_restart = Device:canRestart()
    self:showDialog(function()
        return ConfirmBox:new {
            text = can_restart and T(_("Afterword %1 is installed.\n\nRestart KOReader to start using it."), result.latest)
                or T(_("Afterword %1 is installed.\n\nQuit KOReader and open it again to start using it."), result.latest),
            ok_text = can_restart and _("Restart now") or _("Quit now"),
            cancel_text = _("Later"),
            ok_callback = function()
                if can_restart then UIManager:restartKOReader() else UIManager:quit() end
            end,
        }
    end)
end

return Afterword
