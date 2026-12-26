-- KOReader K2pdfopt line-aware continuous pagination, v0.2.0
--
-- Install into koreader/patches/, REMOVE the v0.1 patch, restart KOReader.
-- In a PDF or DjVu select Reflow: On, View mode: Continuous.

--
-- Adjust these two values (millimetres), then restart KOReader.
local TOP_MARGIN_MM = 2
local BOTTOM_MARGIN_MM = 2
local DIAGNOSTICS = true

local VERSION = "0.2.0"
local TAG = "reflow-continuous:"
local MAX_HISTORY = 64
local MAX_PARTS = 64 -- guard against pathological documents
local MIN_WHITE = 220 -- conservative, allows light scanned backgrounds
local MAX_SEARCH = 160 -- limit number of rows searched per screen boundary

local ReaderPaging = require("apps/reader/modules/readerpaging")
local ReaderView = require("apps/reader/modules/readerview")
local Geom = require("ui/geometry")
local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen
local logger = require("logger")

if ReaderPaging._continuousLinePagination then return end
if ReaderPaging._linePaginationPatchVersion then
    logger.warn(TAG, "v0.1 is still loaded; remove the original patch")
end
if not ReaderPaging.onScrollPageRel or not ReaderPaging.onInitScrollPageStates
        or not ReaderView.drawScrollPages then
    logger.warn(TAG, "unsupported KOReader interface; not installed")
    return
end

-- Store coordinates, not bitmaps. Existing KOReader cache owns image data.
local contexts = setmetatable({}, { __mode = "k" })
local function context(view)
    local c = contexts[view]
    if not c then
        c = { back = {}, ahead = {} }
        contexts[view] = c
    end
    return c
end
local function reset(view)
    local c = context(view)
    c.active, c.states, c.signature = nil, nil, nil
    c.back, c.ahead = {}, {}
end
local function log(...)
    if DIAGNOSTICS then logger.info(TAG, ...) end
end

local function eligible(view)
    local doc = view and view.document
    local st = view and view.state
    return view and view.page_scroll and view.ui and view.ui.paging
        and doc and doc.configurable and doc.configurable.text_wrap == 1
        and doc.koptinterface and st and st.page and (st.rotation or 0) == 0
        and not (view.ui.zooming and view.ui.zooming.zoom_bottom_to_top)
        and (doc.configurable.writing_direction or 0) == 0
end

local function mm_to_px(mm)
    local dpi = 300 -- fallback for the target Kobo
    if Screen.getDPI then
        local ok, value = pcall(Screen.getDPI, Screen)
        if ok and type(value) == "number" and value > 0 then dpi = value end
    end
    return math.max(0, math.floor(mm * dpi / 25.4 + 0.5))
end

local function get_layout(view)
    if not eligible(view) or not view.visible_area or not view.page_gap
            or not view.dimen then return nil end
    local w = math.floor(view.visible_area.w)
    local h = math.floor(view.visible_area.h)
    local top, bottom = mm_to_px(TOP_MARGIN_MM), mm_to_px(BOTTOM_MARGIN_MM)
    local capacity = h - top - bottom
    if w < 32 or capacity < 64 then return nil end
    local gap = math.max(0, math.floor(view.page_gap.height or 0))
    local st = view.state
    local hash = {w, h, top, bottom, gap, st.zoom or 1, st.rotation or 0}
    local doc = view.document
    if doc.configurable.hash then doc.configurable:hash(hash) end
    for i, v in ipairs(hash) do hash[i] = tostring(v) end
    return {w=w, h=h, top=top, bottom=bottom, capacity=capacity, gap=gap,
        signature=table.concat(hash, "|")}
end

local function safe_layout(view)
    local ok, result = pcall(get_layout, view)
    if ok then return result end
    logger.warn(TAG, "layout unavailable:", result)
end

local function point(page, y, safe)
    return {page=page, y=y, safe=safe}
end
local function point_text(p)
    return p and (tostring(p.page) .. ":" .. tostring(p.y)) or "end"
end
local function next_page(doc, p)
    local n = doc:getNextPage(p)
    if n and n > 0 and n ~= p then return n end
end
local function prev_page(doc, p)
    local n = doc:getPrevPage(p)
    if n and n > 0 and n ~= p then return n end
end

-- KoptInterface's reflowed dimensions and bitmap coordinates are already
-- screen pixels. Leave non-standard geometry (rotation/crop) to stock code.
local function page_info(view, p, lay)
    local pa = view:getPageArea(p, view.state.zoom, view.state.rotation)
    if not pa or pa.x ~= 0 or pa.y ~= 0
            or pa.w <= 0 or pa.h <= 0 or pa.w > lay.w
            or pa.w ~= math.floor(pa.w) or pa.h ~= math.floor(pa.h) then
        error("unsupported reflow page geometry on page " .. tostring(p)
            .. ": " .. (pa and (tostring(pa.x)..","..tostring(pa.y)..","..tostring(pa.w).."x"..tostring(pa.h)) or "nil")
            .. " viewport width " .. tostring(lay.w))
    end
    return {page=p, w=pa.w, h=pa.h}
end

-- Search only the small band around the proposed cut, and never trust
-- a cut through a detected line. Validate the candidate against the actual
-- bitmap to protect images and other non-text regions.
-- A successful cut y is between source rows y-1 and y.
local function find_gap(view, info, desired, direction, low, high, lay)
    low = math.max(1, math.floor(low))
    high = math.min(info.h - 1, math.floor(high))
    desired = math.floor(desired)
    if low > high or desired < low or desired > high then return nil, "empty search" end
    local doc, st = view.document, view.state
    local ki = doc.koptinterface
    if type(ki.getReflowedTextBoxes) ~= "function" then return nil, "no line-box API" end
    local boxes = ki:getReflowedTextBoxes(doc, info.page)
    if type(boxes) ~= "table" or #boxes < 2 then return nil, "no line boxes" end
    -- Copy coordinates only. The bitmap is fetched after this call so a
    -- cache insertion by getReflowedTextBoxes cannot evict our live tile.
    local spans = {}
    local line_height = 0
    for _, box in ipairs(boxes) do
        if type(box.y0) == "number" and type(box.y1) == "number"
                and box.y1 > box.y0 then
            local a, b = math.max(0, box.y0), math.min(info.h, box.y1)
            if a < b then
                spans[#spans+1] = {a, b}
                line_height = math.max(line_height, math.min(b-a, lay.capacity/4))
            end
        end
    end
    if #spans < 2 then return nil, "invalid line boxes" end

    local tile = doc:renderPage(info.page, nil, st.zoom, st.rotation, st.gamma, st.saturation, false)
    local bb = tile and tile.bb
    if not bb or bb:getWidth() ~= info.w or bb:getHeight() ~= info.h then
        return nil, "bitmap dimensions disagree", line_height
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
        local cached = row_cache[y]
        if cached ~= nil then return cached end
        for x = 0, info.w-1 do
            if tonumber(bb:getPixel(x, y):getColor8().a) < MIN_WHITE then
                row_cache[y] = false
                return false
            end
        end
        row_cache[y] = true
        return true
    end

    local stop = direction < 0 and low or high
    for y = desired, stop, direction do
        if between_lines(y) and white_row(y-1) and white_row(y) then
            return y, nil, line_height
        end
    end
    return nil, "no verified whitespace", line_height
end
local function safe_gap(...)
    local ok, cut, reason, line_height = pcall(find_gap, ...)
    if ok then return cut, reason, line_height end
    logger.warn(TAG, "gap detection failed:", cut)
    return nil, "gap detector error"
end

local function search_window(lay)
    return math.min(MAX_SEARCH, math.max(12, math.floor(lay.capacity * 0.18)))
end
local function fallback_overlap(paging, lay, detected_height)
    -- At an unsafe boundary preserve at least a normal line of context,
    -- but never consume a large fraction of a screen.
    return math.floor(math.min(lay.capacity/3,
        math.max(1, paging.overlap or 0, mm_to_px(2),
            (detected_height or 0) + 2)))
end
local function part(info, start_y, stop_y)
    assert(start_y >= 0 and stop_y <= info.h and stop_y > start_y)
    return {page=info.page, y=start_y, h=stop_y-start_y,
        w=info.w, page_h=info.h}
end
local function screen(parts, next_anchor, start_safe)
    if #parts == 0 then return nil end
    local f, l = parts[1], parts[#parts]
    return {parts=parts, start=point(f.page,f.y,start_safe),
        finish=point(l.page,l.y+l.h), next=next_anchor}
end

-- Starting at a precise source-page coordinate, fill one screen across
-- as many source pages as fit. The physical page boundary is NOT a screen
-- boundary. Only the final visible region is snapped to a whitespace gap.
local function build_forward(paging, anchor, lay)
    local view, doc = paging.view, paging.view.document
    local p, y = anchor.page, math.floor(anchor.y)
    local remaining, parts = lay.capacity, {}
    local next_anchor
    for _ = 1, MAX_PARTS do
        local info = page_info(view, p, lay)
        y = math.max(0, math.min(y, info.h))
        if y >= info.h then
            p = next_page(doc, p)
            if not p then break end
            y = 0
        else
            local available = info.h - y
            if available <= remaining then
                parts[#parts+1] = part(info, y, info.h)
                remaining = remaining - available
                local n = next_page(doc, p)
                if not n then break end
                next_anchor = point(n,0,true)
                if remaining <= lay.gap then break end
                remaining = remaining - lay.gap
                p, y = n, 0
            else
                local desired = y + remaining
                local low = math.max(y+1, desired-search_window(lay))
                local cut, reason, line_height = safe_gap(view,info,desired,-1,low,desired,lay)
                if cut then
                    parts[#parts+1] = part(info,y,cut)
                    next_anchor = point(p,cut,true)
                elseif #parts > 0 and y == 0 and remaining <= math.max(12,
                        math.min(lay.capacity/3, (line_height or 0)+fallback_overlap(paging,lay,line_height))) then
                    -- Nothing on the next source page can be cut safely
                    -- in the remaining space. Keep the clean physical page
                    -- boundary instead of showing an isolated partial line.
                    next_anchor = point(p,0,true)
                    log("deferred next source page",p,reason)
                else
                    -- Keep stock-style overlap locally, not for the entire
                    -- source page, when pictures/noise defeat line detection.
                    local overlap = math.min(remaining-1, fallback_overlap(paging,lay,line_height))
                    parts[#parts+1] = part(info,y,desired)
                    next_anchor = point(p,desired-overlap,false)
                    log("unsafe forward cut",p,desired,"overlap",overlap,reason)
                end
                break
            end
        end
    end
    if #parts == 0 then return nil end
    local last = parts[#parts]
    if last.y+last.h == last.page_h and not next_page(doc,last.page) then next_anchor = nil end
    if not next_anchor and last.y+last.h < last.page_h then
        -- Should occur only on unusual documents exceeding MAX_PARTS.
        next_anchor = point(last.page,last.y+last.h,false)
    end
    return screen(parts,next_anchor,anchor.safe)
end

-- Compute a preceding screen when there is no recorded forward history.
-- If the previous top is unsafe, show overlap on the preceding screen too.
-- Once visited, descriptors are retained in a small bounded history
-- and forward/backward turns retrace the identical screen cuts.
local function build_backward(paging, anchor, lay)
    local view, doc = paging.view, paging.view.document
    local p, stop_y = anchor.page, math.floor(anchor.y)
    local remaining, parts = lay.capacity, {}
    local start_safe = true
    if anchor.safe == false and stop_y > 0 then
        local info = page_info(view,p,lay)
        stop_y = math.min(info.h, stop_y+fallback_overlap(paging,lay))
    end
    for _ = 1, MAX_PARTS do
        local info = page_info(view,p,lay)
        stop_y = math.max(0, math.min(stop_y,info.h))
        if stop_y == 0 then
            p = prev_page(doc,p)
            if not p then break end
            info = page_info(view,p,lay)
            stop_y = info.h
        end
        if stop_y <= remaining then
            table.insert(parts,1,part(info,0,stop_y))
            remaining = remaining-stop_y
            local prev = prev_page(doc,p)
            if not prev or remaining <= lay.gap then break end
            remaining = remaining-lay.gap
            p = prev
            stop_y = page_info(view,p,lay).h
        else
            local desired = stop_y-remaining
            local high = math.min(stop_y-1,desired+search_window(lay))
            local cut, reason, line_height = safe_gap(view,info,desired,1,desired,high,lay)
            if cut then
                table.insert(parts,1,part(info,cut,stop_y))
            elseif #parts > 0 and stop_y == info.h and remaining <= math.max(12,
                    math.min(lay.capacity/3, (line_height or 0)+fallback_overlap(paging,lay,line_height))) then
                -- Keep a clean source page boundary rather than a partial
                -- line at the beginning of a screen with other content.
                log("deferred previous source page",p,reason)
            else
                table.insert(parts,1,part(info,desired,stop_y))
                start_safe = false
                log("unsafe backward cut",p,desired,reason)
            end
            break
        end
    end
    return screen(parts,anchor,start_safe)
end

local function safe_build(builder, ...)
    local ok, result = pcall(builder,...)
    if ok then return result end
    logger.warn(TAG,"screen construction failed; using stock:",result)
    return nil
end

local function push(stack, desc)
    if not desc then return end
    stack[#stack+1] = desc
    if #stack > MAX_HISTORY then table.remove(stack,1) end
end

-- Apply exactly the data structures stock Continuous mode already uses.
-- Keep visual offsets out of these structures: rendering and hit-testing
-- are shifted together below, leaving the stock scroll math untouched.
local function apply(paging, desc, lay)
    if not desc or not desc.parts or #desc.parts == 0 then return false end
    local view, st = paging.view, paging.view.state
    local new_states, used = {}, 0
    for i, r in ipairs(desc.parts) do
        if i > 1 then used = used + lay.gap end
        used = used + r.h
        if used > lay.capacity or r.h <= 0 or r.y < 0
                or r.y+r.h > r.page_h or r.w > lay.w then return false end
        new_states[i] = {
            page=r.page, zoom=st.zoom, rotation=st.rotation,
            gamma=st.gamma, saturation=st.saturation,
            offset=Geom:new{x=math.floor((lay.w-r.w)/2),y=0},
            visible_area=Geom:new{x=0,y=r.y,w=r.w,h=r.h},
            page_area=Geom:new{x=0,y=0,w=r.w,h=r.page_h},
        }
    end
    local c = context(view)
    local old_states, old_active, old_identity, old_page =
        view.page_states, c.active, c.states, paging.current_page
    local old_sig = c.signature
    c.active, c.states, c.signature = desc, new_states, lay.signature
    view.page_states = new_states
    c.applying = true
    local ok, err = pcall(function()
        paging:_gotoPage(new_states[#new_states].page,"scrolling")
        view.dim_area:clear()
        UIManager:setDirty(view.dialog,"partial")
    end)
    c.applying = nil
    if not ok then
        logger.warn(TAG,"apply failed; restoring stock states:",err)
        view.page_states = old_states
        c.active, c.states, c.signature = old_active, old_identity, old_sig
        pcall(paging._gotoPage,paging,old_page,"scrolling")
        return false
    end
    log("screen",point_text(desc.start),"to",point_text(desc.finish),
        "next",point_text(desc.next),"parts",#desc.parts)
    return true
end

local function current_desc(view, lay)
    local c = context(view)
    if c.active and c.states == view.page_states and c.signature == lay.signature then
        return c.active
    end
end
local function anchor_from_view(view, lay)
    local f = view.page_states and view.page_states[1]
    if not f or not f.visible_area or not f.page_area then return nil end
    local info = page_info(view,f.page,lay)
    local y = math.max(0,math.min(info.h-1,math.floor(f.visible_area.y)))
    if y == 0 then return point(f.page,0,true) end
    local low = math.max(1,y-search_window(lay))
    local cut = safe_gap(view,info,y,-1,low,y,lay)
    if cut then return point(f.page,cut,true) end
    if y <= search_window(lay) then return point(f.page,0,true) end
    -- A saved location or free pan can land anywhere. Never move forward
    -- past that location when resuming.
    return point(f.page,y,false)
end
local function start_from_stock(paging, lay)
    local view = paging.view
    local ok, anchor = pcall(anchor_from_view,view,lay)
    if not ok then
        logger.warn(TAG,"initial position unavailable:",anchor)
        return nil
    end
    if not anchor then return nil end
    return safe_build(build_forward,paging,anchor,lay)
end
local function initialise(paging)
    local view = paging.view
    reset(view)
    local lay = safe_layout(view)
    if not lay then log("initial layout unavailable"); return false end
    local desc = start_from_stock(paging,lay)
    if not desc then log("no initial screen; stock pagination remains"); return false end
    return apply(paging,desc,lay)
end

-- The stock initialization already resolves the saved PDF page/position.
-- Build the first clean screen from that position once it has finished.
local original_init = ReaderPaging.onInitScrollPageStates
function ReaderPaging:onInitScrollPageStates(...)
    if context(self.view).applying then return true end
    reset(self.view)
    local result = original_init(self,...)
    if eligible(self.view) then
        initialise(self)
    elseif self.view.document and self.view.document.configurable
            and self.view.document.configurable.text_wrap == 1 then
        log("not active: Continuous mode with normal LTR unrotated reflow required")
    end
    return result
end

local original_turn = ReaderPaging.onScrollPageRel
function ReaderPaging:onScrollPageRel(diff,no_page_turn,...)
    if not eligible(self.view) or no_page_turn or (diff ~= 1 and diff ~= -1)
            or self.page_flipping_mode or self.bookmark_flipping_mode then
        if not no_page_turn then reset(self.view) end
        return original_turn(self,diff,no_page_turn,...)
    end
    local view, c = self.view, context(self.view)
    local lay = safe_layout(view)
    if not lay then reset(view); return original_turn(self,diff,no_page_turn,...) end
    local cur = current_desc(view,lay)
    if not cur then
        reset(view)
        cur = start_from_stock(self,lay)
        if not cur then return original_turn(self,diff,no_page_turn,...) end
    end

    local dest
    if diff > 0 then
        dest = c.ahead[#c.ahead]
        if not dest then
            if not cur.next then
                if not current_desc(view,lay) then apply(self,cur,lay) end
                self.ui:handleEvent(Event:new("EndOfBook"))
                return true
            end
            dest = safe_build(build_forward,self,cur.next,lay)
        end
        if dest and apply(self,dest,lay) then
            if #c.ahead > 0 then table.remove(c.ahead) end
            push(c.back,cur)
            return true
        end
    else
        dest = c.back[#c.back]
        if not dest then
            if cur.start.y == 0 and not prev_page(view.document,cur.start.page) then
                if not current_desc(view,lay) then apply(self,cur,lay) end
                return true
            end
            dest = safe_build(build_backward,self,cur.start,lay)
        end
        if dest and apply(self,dest,lay) then
            if #c.back > 0 then table.remove(c.back) end
            push(c.ahead,cur)
            return true
        end
    end
    -- Failing to construct a screen must never strand the user.
    log("falling back to stock turn",diff)
    reset(view)
    return original_turn(self,diff,no_page_turn,...)
end

-- Render the actual source-page regions using KOReader's existing compositor
-- at a vertically shifted origin. The background and footer are drawn by
-- the original ReaderView. A source page gap becomes whitespace.
local function active_margin(view)
    local c = contexts[view]
    if not c or not c.active or c.states ~= view.page_states or not eligible(view)
            or not view.visible_area then return nil end
    local top, bottom = mm_to_px(TOP_MARGIN_MM), mm_to_px(BOTTOM_MARGIN_MM)
    local capacity = math.floor(view.visible_area.h)-top-bottom
    local used = 0
    for i,s in ipairs(view.page_states) do
        if i > 1 then used=used+(view.page_gap.height or 0) end
        used=used+s.visible_area.h
    end
    if used > capacity then return nil end
    return top, capacity
end
local original_draw = ReaderView.drawScrollPages
function ReaderView:drawScrollPages(bb,x,y,...)
    local top = active_margin(self)
    return original_draw(self,bb,x,y+(top or 0),...)
end
local original_gap = ReaderView.drawPageGap
if original_gap then
    function ReaderView:drawPageGap(bb,x,y,...)
        if active_margin(self) then
            bb:paintRect(x,y,self.dimen.w,self.page_gap.height,self.page_bgcolor)
            return
        end
        return original_gap(self,bb,x,y,...)
    end
end
-- Match the shifted rendering in tap/selection/highlight coordinates.
local original_position = ReaderView.getScrollPagePosition
if original_position then
    function ReaderView:getScrollPagePosition(pos,...)
        local top, capacity = active_margin(self)
        if not top then return original_position(self,pos,...) end
        if pos.y < top or pos.y >= top+capacity then return nil end
        local shifted = {}
        for k,v in pairs(pos) do shifted[k]=v end
        shifted.y=pos.y-top
        return original_position(self,shifted,...)
    end
end
local original_rect = ReaderView.getScrollPageRect
if original_rect then
    function ReaderView:getScrollPageRect(page,rect,...)
        local result = original_rect(self,page,rect,...)
        local top = active_margin(self)
        if result and top then result.y=result.y+top end
        return result
    end
end
local original_area = ReaderView.getScreenPageArea
if original_area then
    function ReaderView:getScreenPageArea(page,...)
        local result = original_area(self,page,...)
        local top = active_margin(self)
        if result and top then result.y=result.y+top end
        return result
    end
end

-- Free panning remains native. Reconstruct the ordinary full-height view
-- first, so stock reverse panning does not see a shortened last slice.
-- The next discrete page turn resumes line-aware pagination.
local original_pan = ReaderPaging.onScrollPanRel
if original_pan then
    function ReaderPaging:onScrollPanRel(diff,...)
        local view = self.view
        local c = context(view)
        if diff ~= 0 and c.active and c.states == view.page_states and eligible(view) then
            local f = view.page_states[1]
            reset(view)
            if f and self.genPageStatesFromTop then
                local ok,new_states = pcall(function()
                    local copy = {
                        page=f.page,zoom=f.zoom,rotation=f.rotation,
                        gamma=f.gamma,saturation=f.saturation,
                        offset=f.offset:copy(),visible_area=f.visible_area:copy(),
                        page_area=f.page_area:copy(),
                    }
                    local blank=Geom:new()
                    blank:setSizeTo(view.visible_area)
                    return self:genPageStatesFromTop(copy,blank,Geom:new{x=0,y=0})
                end)
                if ok and new_states and #new_states>0 then view.page_states=new_states end
            end
        elseif diff ~= 0 then reset(view) end
        return original_pan(self,diff,...)
    end
end
-- Stock bookmarks/links may restore a screen saved before this patch.
-- Recompute its line-aware screen from the restored top position.
local original_restore = ReaderView.restoreViewContext
if original_restore then
    function ReaderView:restoreViewContext(...)
        reset(self)
        local result = original_restore(self,...)
        if result and eligible(self) then initialise(self.ui.paging) end
        return result
    end
end
-- These options change the physical capacity or the space between sources.
-- Rebuild rather than keep stale screen coordinates/history.
local function wrap_setting(name)
    local original = ReaderView[name]
    if type(original) ~= "function" then return end
    ReaderView[name] = function(self,...)
        local result = original(self,...)
        if eligible(self) and not context(self).applying then initialise(self.ui.paging) end
        return result
    end
end
wrap_setting("onReaderFooterVisibilityChange")
wrap_setting("onPageGapUpdate")
local original_mode = ReaderView.onSetScrollMode
if original_mode then
    function ReaderView:onSetScrollMode(...)
        reset(self)
        return original_mode(self,...)
    end
end

ReaderPaging._continuousLinePagination = VERSION
logger.info(TAG,"loaded",VERSION,"Continuous mode only")
