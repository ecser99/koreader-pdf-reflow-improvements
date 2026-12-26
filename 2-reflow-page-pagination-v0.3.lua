-- KOReader K2pdfopt line-aware pagination: Page mode, v0.3.0
-- Replace the old 2-reflow-line-pagination.lua (v0.1).
-- Compatible with the separate Continuous patch v0.2 (keep it installed).
-- Select Reflow: On, View mode: Page.

-- Both values are physical screen margins, in millimetres. Restart to apply.
local TOP_MARGIN_MM = 2
local BOTTOM_MARGIN_MM = 2
local DIAGNOSTICS = true

local ReaderPaging = require("apps/reader/modules/readerpaging")
local ReaderView = require("apps/reader/modules/readerview")
local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local Screen = require("device").screen

local TAG = "reflow-page-pagination:"
local VERSION = "0.3.0"
local WHITE = 230 -- conservative minimum grayscale value for a gap
local MAX_SEARCH = 160 -- max pixels upward from the intended cut
local MAX_SLICES = 100 -- safety bound on pathological bitmap sizes

if ReaderPaging._reflowPagePaginationVersion then return end
if ReaderPaging._linePaginationPatchVersion then
    logger.warn(TAG, "Old Page mode patch is loaded; remove v0.1 before using v0.3")
    return
end

local function log(...)
    if DIAGNOSTICS then logger.info(TAG, ...) end
end

local function mm_to_px(mm)
    local dpi = 300
    if Screen and Screen.getDPI then
        local ok, value = pcall(Screen.getDPI, Screen)
        if ok and type(value) == "number" and value > 0 then dpi = value end
    end
    return math.max(0, math.floor(mm * dpi / 25.4 + 0.5))
end

local function margins(view)
    local top, bottom = mm_to_px(TOP_MARGIN_MM), mm_to_px(BOTTOM_MARGIN_MM)
    return top, bottom
end

-- Private per-view state; weak keys let closed readers be collected.
local states = setmetatable({}, { __mode = "k" })
local function state(view)
    local s = states[view]
    if not s then
        s = {}
        states[view] = s
    end
    return s
end

local function is_reflow_page(view)
    return view and view.ui and view.ui.paging and not view.page_scroll
        and view.document and view.document.configurable
        and view.document.configurable.text_wrap == 1
        and view.document.koptinterface ~= nil
end

local function available_height(view)
    local h = view.dimen.h
    if view.footer_visible and not view.footer.settings.reclaim_height then
        h = h - view.footer:getHeight()
    end
    return math.floor(h)
end

local function repaint(view)
    view.dim_area:clear()
    view.ui:handleEvent(Event:new("ViewRecalculate", view.visible_area, view.page_area))
    UIManager:setDirty(view.dialog, "partial")
end

-- Plan each source page once, in bitmap coordinates. A verified break has
-- no overlap; if that break is unsafe, a bounded overlap preserves content.
-- The exact same slices are used on reverse turns.
local function make_slices(view, bb, boxes, w, h, capacity)
    local spans = {}
    local line_height = 0
    if type(boxes) == "table" then
        for _, box in ipairs(boxes) do
            if type(box.y0) ~= "number" or type(box.y1) ~= "number"
                    or box.y0 < 0 or box.y1 > h or box.y0 >= box.y1 then
                spans = {}
                break
            end
            spans[#spans + 1] = { box.y0, box.y1 }
            line_height = math.max(line_height, box.y1 - box.y0)
        end
    end

    local function between_lines(y)
        local before, after = false, false
        for _, line in ipairs(spans) do
            if line[1] < y and y < line[2] then return false end
            if line[2] <= y then before = true end
            if line[1] >= y then after = true end
        end
        return before and after
    end

    local row_cache = {}
    local function white_row(y)
        if y < 0 or y >= h then return false end
        if row_cache[y] ~= nil then return row_cache[y] end
        for x = 0, w - 1 do
            if tonumber(bb:getPixel(x, y):getColor8().a) < WHITE then
                row_cache[y] = false
                return false
            end
        end
        row_cache[y] = true
        return true
    end

    local slices = {}
    local start = 0
    local window = math.min(MAX_SEARCH, math.max(12, math.floor(capacity * 0.18)))
    local overlap = math.floor(math.min(capacity / 3,
        math.max(1, tonumber(view.ui.paging.overlap) or 0, mm_to_px(2), line_height + 2)))
    while h - start > capacity do
        if #slices >= MAX_SLICES then return nil end
        local desired = start + capacity
        local low = math.max(start + 1, desired - window)
        local found
        if bb and #spans >= 2 then
            for y = desired, low, -1 do
                if between_lines(y) and white_row(y - 1) and white_row(y) then
                    found = y
                    break
                end
            end
        end
        local stop = found or desired
        slices[#slices + 1] = { start = start, stop = stop }
        if not found then
            log("unsafe cut", view.state.page, stop, "overlap", overlap)
        end
        start = found or (stop - overlap)
    end
    slices[#slices + 1] = { start = start, stop = h }
    return slices
end

local function get_layout(view)
    if not is_reflow_page(view) then return nil end
    local doc, st = view.document, view.state
    local pa, va = view.page_area, view.visible_area
    local ki = doc.koptinterface
    if not st or not st.page or not st.offset or not pa or not va then return nil end
    if st.rotation ~= 0 or pa.x ~= 0 or pa.y ~= 0 or va.x ~= 0
            or va.w ~= pa.w then return nil end
    -- Limit to normal top-to-bottom, full-width reflow.
    local z = view.ui.zooming
    if z and (z.zoom_bottom_to_top or z.zoom_direction_vertical) then return nil end
    local screen_h = available_height(view)
    local top, bottom = margins(view)
    local capacity = screen_h - top - bottom
    local w, h = math.floor(pa.w), math.floor(pa.h)
    if w <= 0 or capacity < 64 or h <= 0
            or w ~= pa.w or h ~= pa.h then return nil end
    if type(ki.getContextHash) ~= "function"
            or type(ki.getReflowedTextBoxes) ~= "function" then return nil end

    -- The same cache identity as KOReader's reflow engine; includes reflow
    -- settings, document/page and dimensions. No stale cuts after reflow.
    local hash = { "page-pagination", screen_h, top, bottom, w, h,
        tonumber(view.ui.paging.overlap) or 0 }
    ki:getContextHash(doc, st.page, doc:getPageBBox(st.page), hash)
    local key = table.concat(hash, "|")
    local s = state(view)
    if s.cache_key == key then
        return s.cache_layout or nil
    end
    s.cache_key, s.cache_layout = nil, nil

    local boxes, bb
    if h > capacity then
        local ok, value = pcall(ki.getReflowedTextBoxes, ki, doc, st.page)
        if ok then boxes = value end
        local rendered, tile = pcall(doc.renderPage, doc, st.page, nil, st.zoom,
            st.rotation, st.gamma, st.saturation, false)
        if rendered and tile and tile.bb and tile.bb:getWidth() == w
                and tile.bb:getHeight() == h then bb = tile.bb end
    end
    local slices = make_slices(view, bb, boxes, w, h, capacity)
    if not slices then return nil end
    local layout = {
        page = st.page, w = w, h = h, capacity = capacity,
        screen_h = screen_h, top = top, bottom = bottom, slices = slices,
    }
    s.cache_key, s.cache_layout = key, layout
    log("source page", st.page, "slices", #slices, "margins", top, bottom)
    return layout
end

local function safe_layout(view)
    local ok, layout = pcall(get_layout, view)
    if ok then return layout end
    logger.warn(TAG, "using stock pagination:", layout)
    return nil
end

local function index_at(layout, y)
    -- Prefer an exact saved slice start even if a fallback repeats pixels.
    for i, slice in ipairs(layout.slices) do
        if y == slice.start then return i end
    end
    for i, slice in ipairs(layout.slices) do
        if y < slice.stop then return i end
    end
    return #layout.slices
end

local function apply(view, layout, i)
    local va, slice = view.visible_area, layout.slices[i]
    va.y, va.h = slice.start, slice.stop - slice.start
    -- KOReader uses state.offset for drawing AND selection coordinates.
    view.state.offset.y = layout.top
    state(view).active = layout
    repaint(view)
end

local function active_index(view)
    local s = state(view)
    local l = s.active
    if not l or not is_reflow_page(view) or view.state.page ~= l.page
            or view.page_area.w ~= l.w or view.page_area.h ~= l.h
            or available_height(view) ~= l.screen_h
            or view.state.offset.y ~= l.top then return nil end
    local va = view.visible_area
    if va.x ~= 0 or va.w ~= l.w then return nil end
    local i = index_at(l, va.y)
    local slice = l.slices[i]
    if va.y == slice.start and va.y + va.h == slice.stop then
        return i, l
    end
    return nil
end

-- Return to normal full-height viewport before manual positioning, searches
-- or unsupported navigation. Stay at the current position when possible.
local function deactivate(view)
    local s = state(view)
    local l = s.active
    s.active = nil
    if not l or not is_reflow_page(view) or view.state.page ~= l.page then return end
    local va = view.visible_area
    local pa = view.page_area
    va.h = math.min(available_height(view), pa.h)
    view.state.offset.y = math.max(0, math.floor((available_height(view) - va.h) / 2))
    va.y = math.max(pa.y, math.min(va.y, pa.y + pa.h - va.h))
    repaint(view)
end

local function activate(view, target)
    local layout = safe_layout(view)
    if layout then
        local index = target == "last" and #layout.slices
            or target == "current" and index_at(layout, view.visible_area.y)
            or 1
        apply(view, layout, index)
        return true
    end
    return false
end

local original_recalculate = ReaderView.recalculate
function ReaderView:recalculate(...)
    local s = state(self)
    s.active = nil
    local result = original_recalculate(self, ...)
    if not s.suspended and is_reflow_page(self) then
        activate(self, "current")
    end
    return result
end

-- Paint the upper margin and the entire unused region below the slice
-- in the normal page background. Do not mask an extra part of the bitmap.
local original_surround = ReaderView.drawPageSurround
function ReaderView:drawPageSurround(bb, x, y, ...)
    local result = original_surround(self, bb, x, y, ...)
    local i, l = active_index(self)
    if i then
        local va = self.visible_area
        local blank = l.screen_h - l.top - va.h
        if l.top > 0 then
            bb:paintRect(x, y, self.dimen.w, l.top, self.page_bgcolor)
        end
        if blank > 0 then
            bb:paintRect(x, y + l.top + va.h,
                self.dimen.w, blank, self.page_bgcolor)
        end
    end
    return result
end

-- A stock turn may itself invoke ReaderView:recalculate midway through the
-- operation. Do not apply a shortened viewport until that turn completes.
local original_turn = ReaderPaging.onGotoPageRel
function ReaderPaging:onGotoPageRel(diff, no_page_turn, ...)
    local view = self.view
    if not is_reflow_page(view) then
        return original_turn(self, diff, no_page_turn, ...)
    end
    local s = state(view)
    local index, l = active_index(view)
    if index and l.page == self.current_page and (diff == 1 or diff == -1)
            and not self.page_flipping_mode and not self.bookmark_flipping_mode then
        local dest = index + diff
        if dest >= 1 and dest <= #l.slices then
            apply(view, l, dest)
            view.footer:onUpdateFooter(view.footer_visible)
            return true
        end

        if no_page_turn then return nil end
        local doc = view.document
        local pageno
        if diff > 0 then pageno = doc:getNextPage(self.current_page)
        else pageno = doc:getPrevPage(self.current_page) end
        if not pageno or pageno == 0 then
            if diff > 0 then self.ui:handleEvent(Event:new("EndOfBook")) end
            return true
        end
        self:_gotoPage(pageno)
        -- PageUpdate normally recalculates synchronously. If a custom
        -- integration behaves differently, don't apply stale geometry.
        if view.state.page ~= pageno then return true end
        if not activate(view, diff < 0 and "last" or "first") and diff < 0 then
            -- Previous source page is in stock fallback: show its end.
            local va, pa = view.visible_area, view.page_area
            view:PanningUpdate(0, pa.y + pa.h - va.h - va.y)
        end
        return true
    end

    -- Unpatched or manually repositioned source page: stock navigation.
    if s.active then deactivate(view) end
    local old_page = self.current_page
    s.suspended = true
    local ok, result = pcall(original_turn, self, diff, no_page_turn, ...)
    s.suspended = nil
    if not ok then error(result) end
    if self.current_page ~= old_page and is_reflow_page(view)
            and (diff == 1 or diff == -1)
            and not self.page_flipping_mode and not self.bookmark_flipping_mode then
        activate(view, diff < 0 and "last" or "first")
    end
    return result
end

-- A link/search or free repositioning should not be constrained by slices.
-- Do not interfere with zero-distance updates issued by other modules.
local original_pan = ReaderView.PanningUpdate
function ReaderView:PanningUpdate(dx, dy, ...)
    if (dx ~= 0 or dy ~= 0) and state(self).active then deactivate(self) end
    return original_pan(self, dx, dy, ...)
end

local function wrap_manual(name)
    local original = ReaderView[name]
    if type(original) ~= "function" then return end
    ReaderView[name] = function(self, ...)
        if state(self).active then deactivate(self) end
        return original(self, ...)
    end
end
wrap_manual("PanningStart")
wrap_manual("SetZoomCenter")

-- A saved location can contain a shortened viewport. Reconcile it with
-- the current cut map rather than keeping stale dimensions.
local original_restore = ReaderView.restoreViewContext
if type(original_restore) == "function" then
    function ReaderView:restoreViewContext(...)
        local s = state(self)
        s.active = nil
        local result = original_restore(self, ...)
        if result and is_reflow_page(self) then
            if not activate(self, "current") then
                local va, pa = self.visible_area, self.page_area
                va.h = math.min(available_height(self), pa.h)
                self.state.offset.y = math.max(0, math.floor((available_height(self) - va.h) / 2))
                va.y = math.max(pa.y, math.min(va.y, pa.y + pa.h - va.h))
                repaint(self)
            end
        end
        return result
    end
end

local original_footer = ReaderView.onReaderFooterVisibilityChange
if type(original_footer) == "function" then
    function ReaderView:onReaderFooterVisibilityChange(...)
        local result = original_footer(self, ...)
        local s = state(self)
        if s.active and is_reflow_page(self) then
            activate(self, "current")
        end
        return result
    end
end

-- Leave the other (Continuous mode) patch independent. On a mode change
-- remove the Page-mode viewport before the stock scroll-state setup.
local original_mode = ReaderView.onSetScrollMode
if type(original_mode) == "function" then
    function ReaderView:onSetScrollMode(...)
        if state(self).active then deactivate(self) end
        return original_mode(self, ...)
    end
end

ReaderPaging._reflowPagePaginationVersion = VERSION
logger.info(TAG, "loaded version", VERSION, "(Page mode)")
