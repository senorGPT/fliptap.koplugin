local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local Event = require("ui/event")
local _ = require("gettext")
local logger = require("logger")
local T = require("ffi/util").template

local LuaSettings = require("luasettings")
local DataStorage = require("datastorage") -- used throughout KOReader to locate the writable data dir :contentReference[oaicite:4]{index=4}

local Device = require("device")
local socket = require("socket")

-- Make sure this plugin directory is on Lua's module search path.
-- This mirrors the pattern used by many multi-file KOReader plugins (like the example/ plugin),
-- and avoids "module not found" errors when requiring sibling Lua files (e.g., qrcode.lua).
local function add_fliptap_package_paths()
    local function add_path(p)
        if not p or p == "" then return end
        if not package.path:find(p, 1, true) then
            package.path = package.path .. ";" .. p
        end
    end

    -- 1) Try to derive this file's directory from debug info (when available).
    local ok_info, info = pcall(debug.getinfo, 1, "S")
    if ok_info and info and type(info.source) == "string" then
        local src = info.source
        if src:sub(1, 1) == "@" then
            local p = src:sub(2):gsub("\\", "/")
            local dir = p:match("^(.*)/[^/]+$") or nil
            if dir then
                add_path(dir .. "/?.lua")
            end
        end
    end

    -- 2) KOReader common plugin locations under the data dir.
    local base = tostring(DataStorage:getDataDir() or ""):gsub("\\", "/")
    if base ~= "" then
        add_path(base .. "/plugins/fliptap.koplugin/?.lua")
        add_path(base .. "/plugins/fliptap/?.lua")
    end
end

add_fliptap_package_paths()

-- Persistent module-level state to keep the server running across KOReader UI reloads
-- (KOReader can instantiate plugins multiple times across reader/FM/document switches).
local FLIPTAP_STATE = {
    running = false,
    server = nil,
    poll_task = nil,
    last_action_time = 0,
    started_at = nil,
    -- Shared runtime stats so they survive plugin instance reloads.
    endpoint_counts = nil,
    endpoint_clients = nil,
    endpoint_clients_order = nil,
    endpoint_client_last_seen = nil,
    client_hit_counts = nil, -- per-client endpoint hit counters
    -- Best-effort watchdog for the poll loop.
    last_poll_at = 0,
    -- Auth behavior
    token_validation_enabled = true,
}

--- Ensure the poll loop is scheduled when the server is running.
-- KOReader can sometimes drop scheduled tasks across UI transitions; this is a best-effort "kick".
local function ensure_poll_scheduled(poll_interval_s)
    if not FLIPTAP_STATE.running or not FLIPTAP_STATE.server or not FLIPTAP_STATE.poll_task then
        return
    end
    -- Ensure we have a recent poll heartbeat, otherwise kick the scheduler.
    local now = os.time()
    local last = tonumber(FLIPTAP_STATE.last_poll_at) or 0
    if last == 0 or (now - last) >= 2 then
        -- Replace any existing schedule of this same task, then re-schedule.
        pcall(function() UIManager:unschedule(FLIPTAP_STATE.poll_task) end)
        UIManager:scheduleIn(poll_interval_s or 0.1, FLIPTAP_STATE.poll_task)
        FLIPTAP_STATE.last_poll_at = now
    end
end

local PageTurnServer = WidgetContainer:extend{
    -- Internal widget/plugin name (lowercase is safer for ids/keys)
    name = "fliptap",

    -- sensible defaults (safe-by-default)
    default_port = 19078,
    default_bind = "0.0.0.0",
    poll_interval_s = 0.1,      -- polling loop period; small but not crazy
    min_action_interval_s = 0.20, -- basic rate-limit (5 actions/sec)

    -- in-memory log viewer
    log_max_lines = 200,
}

--- Append a line to the in-memory log ring buffer (`self._log_lines`).
-- Trims the buffer to `self.log_max_lines`.
-- @param line string
function PageTurnServer:_pushLogLine(line)
    if not self._log_lines then
        self._log_lines = {}
    end
    table.insert(self._log_lines, line)
    local max_lines = tonumber(self.log_max_lines) or 200
    while #self._log_lines > max_lines do
        table.remove(self._log_lines, 1)
    end
end

--- Log a message to KOReader's logger and (optionally) the plugin's custom log buffer.
-- Custom log buffer storage is controlled by `self.custom_logs_enabled`.
-- NOTE: Keep sensitive values (tokens/headers) out of the log payload.
-- @param level string|nil One of: "dbg"/"info"/"warn"/"err" (defaults to "info")
-- @param ... any Values are stringified and joined by spaces.
function PageTurnServer:_log(level, ...)
    -- Store a human-readable line in an in-memory ring buffer, and forward to KOReader's logger.
    -- Note: keep this conservative: avoid logging secrets (tokens/headers).
    local parts = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        parts[#parts + 1] = tostring(v)
    end
    local msg = table.concat(parts, " ")
    -- Custom log viewer should be clean: no timestamp/level, and strip a leading "[fliptap]" tag.
    local display_msg = msg:gsub("^%[fliptap%]%s*", "")
    if self.custom_logs_enabled then
        self:_pushLogLine(display_msg)
    end

    level = tostring(level or "info")
    if level == "dbg" or level == "debug" then
        logger.dbg(msg)
    elseif level == "warn" or level == "warning" then
        logger.warn(msg)
    elseif level == "err" or level == "error" then
        logger.err(msg)
    else
        logger.info(msg)
    end
end

--- Best-effort: return the device's LAN IP as a string.
-- Uses a UDP socket trick to discover the outgoing interface address.
-- @return string ip address or "unknown"
function PageTurnServer:_getDeviceIP()
    -- Best-effort: derive the device's LAN IP by asking the OS which local address
    -- would be used to reach a public IP. This does not send traffic, but can fail
    -- if networking is unavailable.
    local ok, ip = pcall(function()
        local udp = assert(socket.udp())
        udp:settimeout(0)
        -- Any routable IP works; this is a common trick to get the outbound interface IP.
        udp:setpeername("8.8.8.8", 53)
        local local_ip = udp:getsockname()
        udp:close()
        return local_ip
    end)
    if ok and ip and ip ~= "" then
        return ip
    end
    return "unknown"
end

--- Build the base URL for this device/server using device IP + configured port.
-- @return string url e.g. "http://192.168.1.10:19078"
function PageTurnServer:_baseUrl()
    return string.format("http://%s:%d", tostring(self:_getDeviceIP()), tonumber(self.port) or 0)
end

--- Build the controller homepage URL including the token as a query string.
-- @return string url e.g. "http://IP:PORT/?token=TOKEN"
function PageTurnServer:_controllerUrl()
    return string.format("%s/?token=%s", self:_baseUrl(), tostring(self.token))
end

--- Build the controller homepage URL without embedding the token.
-- Useful for smaller QR codes (user can enter token on the page).
function PageTurnServer:_controllerUrlNoToken()
    -- Keep this as short as possible for smaller QR versions.
    return tostring(self:_baseUrl())
end

--- Show a QR code for the controller homepage URL.
-- Best-effort: tries to use a KOReader QR widget (varies by KOReader build); falls back to showing the URL.
function PageTurnServer:_showControllerQRCode()
    -- Use a short URL for the QR to keep the matrix small (prevents wrapping on KOReader screens).
    -- The controller page will prompt for/stash the token if needed.
    local url = self:_controllerUrlNoToken()

    -- Try a few likely widget names (KOReader versions may differ).
    local candidates = {
        "ui/widget/qrcode",
        "ui/widget/qrcodewidget",
        "ui/widget/qrwidget",
    }

    for _, mod in ipairs(candidates) do
        local ok, QR = pcall(require, mod)
        if ok and QR then
            -- Different implementations use different constructors. Try common patterns safely.
            local ok_new, widget = pcall(function()
                if type(QR) == "table" and QR.new then
                    return QR:new{ text = url, title = _("FlipTap Controller") }
                end
                if type(QR) == "function" then
                    return QR{ text = url, title = _("FlipTap Controller") }
                end
            end)
            if ok_new and widget then
                UIManager:show(widget)
                return
            end
        end
    end

    -- Fallback: generate a QR matrix + show as ASCII in a TextViewer (best effort).
    -- Ensure `qrcode.lua` (shipped with this plugin) is reachable via `package.path`.
    local tried_paths = {}
    local function add_path(p)
        if not p or p == "" then return end
        tried_paths[#tried_paths + 1] = p
        if not package.path:find(p, 1, true) then
            package.path = package.path .. ";" .. p
        end
    end

    -- 1) Derive from this file's absolute path (when available).
    do
        local ok_info, info = pcall(debug.getinfo, 1, "S")
        if ok_info and info and type(info.source) == "string" then
            local src = info.source
            if src:sub(1, 1) == "@" then
                local p = src:sub(2):gsub("\\", "/")
                local dir = p:match("^(.*)/[^/]+$") or "."
                add_path(dir .. "/?.lua")
            end
        end
    end

    -- 2) KOReader layout fallback: `${DataStorage:getDataDir()}/plugins/fliptap.koplugin/?.lua`
    do
        local ok_ds, DS = pcall(require, "datastorage")
        if ok_ds and DS and DS.getDataDir then
            local base = tostring(DS:getDataDir() or ""):gsub("\\", "/")
            if base ~= "" then
                add_path(base .. "/plugins/fliptap.koplugin/?.lua")
            end
        end
    end

    local qr
    do
        -- First try regular require.
        local ok_qr, mod = pcall(require, "qrcode")
        if ok_qr and mod then
            qr = mod
        else
            -- Then try to load explicitly via dofile from likely locations.
            local tried_files = {}
            local function try_dofile(path)
                if not path or path == "" then return nil end
                tried_files[#tried_files + 1] = path
                local ok_df, mod2 = pcall(dofile, path)
                if ok_df and mod2 then
                    return mod2
                end
                return nil
            end

            for _, p in ipairs(tried_paths) do
                -- Convert ".../?.lua" into ".../qrcode.lua"
                local base = p:gsub("%?%.lua$", "qrcode.lua")
                local mod2 = try_dofile(base)
                if mod2 then
                    qr = mod2
                    break
                end
            end

            if not qr then
                UIManager:show(InfoMessage:new{
                    text = _("QR fallback failed (missing qrcode.lua).\n\nOpen this URL:\n")
                        .. url
                        .. "\n\n"
                        .. _("Tried module paths:")
                        .. "\n"
                        .. table.concat(tried_paths, "\n")
                        .. "\n\n"
                        .. _("Tried files:")
                        .. "\n"
                        .. table.concat(tried_files, "\n"),
                })
                return
            end
        end
    end

    local ok_mat, mat_or_err = pcall(qr.encode_text, url)
    if not ok_mat then
        UIManager:show(InfoMessage:new{
            text = _("QR fallback failed.\n\nOpen this URL:\n") .. url .. "\n\n" .. tostring(mat_or_err),
        })
        return
    end

    -- Render compact ASCII QR so it fits typical KOReader screen widths without wrapping.
    local ascii
    if qr.render_ascii_halfblock then
        -- Smallest reasonable rendering. Note: very small quiet zones may reduce scan reliability.
        ascii = qr.render_ascii_halfblock(mat_or_err, { quiet = 0, scale = 1 })
    else
        ascii = qr.render_ascii(mat_or_err, { quiet = 0, scale = 1, on = "█", off = " " })
    end

    local ok_tv, TextViewer = pcall(require, "ui/widget/textviewer")
    if ok_tv and TextViewer then
        local tv = TextViewer:new{
            title = _("FlipTap QR"),
            text = ascii .. "\n\n" .. url .. "\n\n" .. _("Token: ") .. tostring(self.token),
        }
        UIManager:show(tv)
        return
    end

    UIManager:show(InfoMessage:new{
        text = ascii .. "\n\n" .. url .. "\n\n" .. _("Token: ") .. tostring(self.token),
    })
end

--- Run a local self-test by connecting to this device's server from KOReader itself.
-- This helps distinguish "server not listening" from "LAN device-to-device connectivity issue".
function PageTurnServer:_runSelfTest()
    if not self.running then
        UIManager:show(InfoMessage:new{ text = _("Self Test: Server Is Not Running.") })
        return
    end

    local function try_host(host)
        local tcp = socket.tcp()
        if not tcp then
            return false, "no tcp"
        end
        tcp:settimeout(1.5)
        local ok, err = tcp:connect(host, self.port)
        if not ok then
            pcall(function() tcp:close() end)
            return false, tostring(err)
        end
        -- IMPORTANT: Do not attempt an HTTP request/response here.
        -- KOReader runs UI + this plugin's accept/poll loop on the same thread, so a blocking
        -- self-HTTP request can deadlock (server can't accept while this function is running).
        pcall(function() tcp:close() end)
        return true, "tcp connect ok"
    end

    local ok_local, msg_local = try_host("127.0.0.1")
    local dev_ip = self:_getDeviceIP()

    local report = {}
    table.insert(report, _("Self Test Results:"))
    table.insert(report, "")
    table.insert(report, _("127.0.0.1: ") .. (ok_local and _("OK") or _("FAIL")) .. " (" .. msg_local .. ")")
    table.insert(report, _("Device IP: ") .. tostring(dev_ip))
    table.insert(report, "")
    table.insert(report, _("This test checks that a TCP connection to the listening port succeeds."))
    table.insert(report, _("If your PC/phone times out, check Wi‑Fi subnet/guest isolation/firewall."))

    UIManager:show(InfoMessage:new{ text = table.concat(report, "\n") })
end

--- Persist current settings to `settings.pageturnserver.lua`.
-- No-op if `self.settings` is not initialized.
function PageTurnServer:_saveSettings()
    if not self.settings then return end
    self.settings:saveSetting("port", self.port)
    self.settings:saveSetting("bind_addr", self.bind_addr)
    self.settings:saveSetting("token", self.token)
    self.settings:saveSetting("token_validation_enabled", self.token_validation_enabled)
    self.settings:saveSetting("allowed_ips", self.allowed_ips)
    self.settings:saveSetting("custom_logs_enabled", self.custom_logs_enabled)
    self.settings:saveSetting("sleep_behavior", self.sleep_behavior)
    self.settings:saveSetting("autostart", self.autostart)
    self.settings:saveSetting("blocked_ips", self.blocked_ips)
    self.settings:saveSetting("save_stats_on_stop", self.save_stats_on_stop)
    self.settings:flush()

    -- Keep shared state in sync (used by the server loop)
    FLIPTAP_STATE.port = self.port
    FLIPTAP_STATE.bind_addr = self.bind_addr
    FLIPTAP_STATE.token = self.token
    FLIPTAP_STATE.token_validation_enabled = self.token_validation_enabled
    FLIPTAP_STATE.allowed_ips = self.allowed_ips
    FLIPTAP_STATE.blocked_ips = self.blocked_ips
end

--- Parse a comma/space/newline separated IP allowlist string into a Lua array.
-- Empty input results in nil (meaning "allow any IP").
-- @param s string|nil
-- @return table|nil ips Array of IP strings, or nil if empty.
local function normalize_allowed_ips(s)
    if s == nil then return nil end
    s = tostring(s)
    s = s:gsub("\r", " "):gsub("\n", " ")
    s = s:gsub(",", " ")
    local ips = {}
    for ip in s:gmatch("%S+") do
        table.insert(ips, ip)
    end
    if #ips == 0 then
        return nil
    end
    return ips
end

--- Return the configured allowed IP list as a human-friendly string.
-- @return string CSV string or empty string if allowlist is not set.
function PageTurnServer:_allowedIpsAsString()
    if not self.allowed_ips or #self.allowed_ips == 0 then
        return ""
    end
    return table.concat(self.allowed_ips, ", ")
end

--- Return the configured blocked IP list as a human-friendly string.
-- @return string CSV string or empty string if denylist is not set.
function PageTurnServer:_blockedIpsAsString()
    if not self.blocked_ips or #self.blocked_ips == 0 then
        return ""
    end
    return table.concat(self.blocked_ips, ", ")
end

--- Check if a peer IP is blocked by denylist.
-- @param peer_ip string|nil
-- @return boolean
function PageTurnServer:_isBlocked(peer_ip)
    local blocked = FLIPTAP_STATE.blocked_ips or self.blocked_ips
    if not blocked or #blocked == 0 then
        return false
    end
    for _, ip in ipairs(blocked) do
        if ip == peer_ip then return true end
    end
    return false
end

--- Ensure a value is present in a list (no duplicates).
-- @param list table|nil
-- @param value string
-- @return table list
local function list_add_unique(list, value)
    list = list or {}
    for _, v in ipairs(list) do
        if v == value then return list end
    end
    table.insert(list, value)
    return list
end

--- Remove a value from a list (if present).
-- @param list table|nil
-- @param value string
-- @return table|nil list (or nil if empty)
local function list_remove(list, value)
    if not list then return nil end
    for i = #list, 1, -1 do
        if list[i] == value then
            table.remove(list, i)
        end
    end
    if #list == 0 then return nil end
    return list
end

--- Build submenu items for a specific client IP (actions).
-- @param ip string
-- @return table menu_items
function PageTurnServer:_buildClientActionsMenuItems(ip)
    local function get_counts()
        local all = self.client_hit_counts or FLIPTAP_STATE.client_hit_counts or {}
        return all[ip] or {}
    end
    return {
        {
            text_func = function()
                local c = get_counts()
                return _("Total Hits: ") .. tostring(c.total or 0)
            end,
            enabled_func = function() return false end,
        },
        {
            text_func = function()
                local c = get_counts()
                return _("Status/Next/Prev/Controller: ")
                    .. tostring(c.status or 0) .. "/"
                    .. tostring(c.next or 0) .. "/"
                    .. tostring(c.prev or 0) .. "/"
                    .. tostring(c.controller or 0)
            end,
            enabled_func = function() return false end,
            separator = true,
        },
        {
            text = _("Copy IP"),
            keep_menu_open = false,
            callback = function()
                UIManager:show(InfoMessage:new{ text = _("IP: ") .. tostring(ip) })
            end,
            separator = true,
        },
        {
            text = _("Add To Allowlist"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self.allowed_ips = list_add_unique(self.allowed_ips, ip)
                self:_saveSettings()
                UIManager:show(InfoMessage:new{ text = _("Added to allowlist: ") .. tostring(ip) })
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
        },
        {
            text = _("Remove From Allowlist"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self.allowed_ips = list_remove(self.allowed_ips, ip)
                self:_saveSettings()
                UIManager:show(InfoMessage:new{ text = _("Removed from allowlist: ") .. tostring(ip) })
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
            separator = true,
        },
        {
            text = _("Add To Denylist"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self.blocked_ips = list_add_unique(self.blocked_ips, ip)
                self:_saveSettings()
                UIManager:show(InfoMessage:new{ text = _("Added to denylist: ") .. tostring(ip) })
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
        },
        {
            text = _("Remove From Denylist"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self.blocked_ips = list_remove(self.blocked_ips, ip)
                self:_saveSettings()
                UIManager:show(InfoMessage:new{ text = _("Removed from denylist: ") .. tostring(ip) })
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
        },
    }
end

--- Increment a per-client endpoint counter (in-memory only).
-- @param peer_ip string
-- @param key string One of: "status", "next", "prev", "controller"
function PageTurnServer:_incClientCounter(peer_ip, key)
    if not peer_ip or peer_ip == "" then
        peer_ip = "unknown"
    end
    if not FLIPTAP_STATE.client_hit_counts then
        FLIPTAP_STATE.client_hit_counts = {}
    end
    self.client_hit_counts = FLIPTAP_STATE.client_hit_counts

    local row = self.client_hit_counts[peer_ip]
    if not row then
        row = { total = 0, status = 0, next = 0, prev = 0, controller = 0 }
        self.client_hit_counts[peer_ip] = row
    end

    row.total = (row.total or 0) + 1
    row[key] = (row[key] or 0) + 1
end

--- Increment an endpoint hit counter (in-memory only).
-- @param key string One of: "status", "next", "prev", "controller"
function PageTurnServer:_incCounter(key)
    if not FLIPTAP_STATE.endpoint_counts then
        FLIPTAP_STATE.endpoint_counts = { status = 0, next = 0, prev = 0, controller = 0 }
    end
    -- Keep instance view in sync with shared state.
    self.endpoint_counts = FLIPTAP_STATE.endpoint_counts
    if self.endpoint_counts[key] == nil then
        self.endpoint_counts[key] = 0
    end
    self.endpoint_counts[key] = self.endpoint_counts[key] + 1
end

--- Record a peer IP as having successfully hit an endpoint (in-memory only).
-- @param peer_ip string|nil
function PageTurnServer:_recordEndpointClient(peer_ip)
    if not peer_ip or peer_ip == "" then
        return
    end
    if not FLIPTAP_STATE.endpoint_clients then
        FLIPTAP_STATE.endpoint_clients = {}
    end
    if not FLIPTAP_STATE.endpoint_clients_order then
        FLIPTAP_STATE.endpoint_clients_order = {}
    end
    if not FLIPTAP_STATE.endpoint_client_last_seen then
        FLIPTAP_STATE.endpoint_client_last_seen = {}
    end

    -- Keep instance view in sync with shared state.
    self.endpoint_clients = FLIPTAP_STATE.endpoint_clients
    self.endpoint_clients_order = FLIPTAP_STATE.endpoint_clients_order
    self.endpoint_client_last_seen = FLIPTAP_STATE.endpoint_client_last_seen

    -- Update last-seen every time
    self.endpoint_client_last_seen[peer_ip] = os.time()

    if not self.endpoint_clients[peer_ip] then
        self.endpoint_clients[peer_ip] = true
        table.insert(self.endpoint_clients_order, peer_ip)
    else
        -- Move to end so the list is roughly ordered by recent activity
        for i = 1, #self.endpoint_clients_order do
            if self.endpoint_clients_order[i] == peer_ip then
                table.remove(self.endpoint_clients_order, i)
                table.insert(self.endpoint_clients_order, peer_ip)
                break
            end
        end
    end
end

--- Build submenu items for the "Logs" UI.
-- This intentionally pads with placeholder rows (known multi-page quirk) for stability.
-- @return table menu_items
function PageTurnServer:_buildLogsMenuItems()
    local MAX_SHOW = 20

    local items = {
        {
            text_func = function()
                local n = self._log_lines and #self._log_lines or 0
                return T(_("Stored Logs: %1"), tostring(n))
            end,
            enabled_func = function() return false end,
            separator = true,
        },
        {
            text = _("Refresh"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
        },
        {
            text = _("Clear Logs"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self._log_lines = {}
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
            separator = true,
        },
    }

    -- NOTE: This intentionally pads the menu with empty rows (known "3 page" quirk),
    -- but it is stable and avoids the TouchMenu close/reopen crash some devices hit.
    for slot = 1, MAX_SHOW do
        local slot_idx = slot
        table.insert(items, {
            text_func = function()
                local lines = self._log_lines or {}
                local n = #lines
                local idx = n - (MAX_SHOW - slot_idx)
                local line = lines[idx]
                if not line then
                    return ""
                end
                if #line > 90 then
                    return line:sub(1, 87) .. "..."
                end
                return line
            end,
            enabled_func = function() return false end,
        })
    end

    return items
end

function PageTurnServer:_buildHelpMenuItems()
    return {
        {
            text = _("Usage Guide"),
            keep_menu_open = true,
            callback = function()
                local ok_tv, TextViewer = pcall(require, "ui/widget/textviewer")
                local guide = table.concat({
                    _("FlipTap Usage Guide"),
                    "",
                    _("Quick Start:"),
                    _("1) Open KOReader → Main menu → FlipTap → Start."),
                    _("2) On your phone/PC, open the controller page (recommended):"),
                    "   " .. tostring(self:_controllerUrl()),
                    "",
                    _("What FlipTap Does:"),
                    _("FlipTap runs a small HTTP server on your device. When your phone/PC sends requests, FlipTap turns pages in KOReader."),
                    "",
                    _("Definitions (common confusion):"),
                    _(" - Device IP: the IP address of your e-reader on your Wi‑Fi network (what your phone/PC connects to)."),
                    _(" - Bind address: which network interface FlipTap listens on."),
                    _("   - 0.0.0.0 (recommended): listen on all interfaces (LAN)."),
                    _("   - 127.0.0.1: local-only (your phone/PC will NOT be able to connect)."),
                    _(" - Port: the TCP port FlipTap listens on (default 19078)."),
                    _(" - Token: your shared secret; requests must include it."),
                    "",
                    _("Main Menu Buttons:"),
                    _(" - Start: starts the HTTP server so your phone/PC can control page turns."),
                    _(" - Stop: stops the HTTP server."),
                    _(" - Info: shows your device IP/port/token, endpoint hit counters, and Clients."),
                    _(" - Settings: server configuration and behavior options."),
                    _(" - Logs: shows recent FlipTap log lines (if Custom Logs is enabled)."),
                    _(" - Help: this guide + bug report info."),
                    "",
                    _("Controller Page:"),
                    _(" - Open the controller URL in a browser for big Next/Prev buttons."),
                    _(" - The controller page counts as “Controller Hits”."),
                    "",
                    _("Important Settings:"),
                    _(" - Server Config: Port/Bind/Allowed IPs/Blocked IPs/Token."),
                    _(" - One-Tap Test: checks that KOReader can TCP-connect to the listening port (local test)."),
                    _(" - Show Controller QR: shows a QR code (or ASCII QR) for the controller URL."),
                    _(" - Custom Logs: toggles in-plugin log storage for the Logs menu."),
                    _(" - Sleep Behavior: what to do when the device sleeps (default is Stop & Restart On Wake)."),
                    _(" - Auto Start: start FlipTap automatically when KOReader launches."),
                    _(" - Save Stats On Stop: writes a stats snapshot JSON file when stopping the server."),
                    "",
                    _("Server Config Details:"),
                    _(" - Allowed IPs: if empty, any IP may connect. If set, only listed IPs may connect."),
                    _(" - Blocked IPs: always denied (takes priority over Allowed IPs)."),
                    _(" - Token: keep it private. If leaked, regenerate it."),
                    "",
                    _("API endpoints (token required):"),
                    "   GET/POST /status",
                    "   POST /next",
                    "   POST /prev",
                    "",
                    _("Token auth methods:"),
                    "   ?token=YOUR_TOKEN",
                    "   Authorization: Bearer YOUR_TOKEN",
                    "",
                    _("Examples (copy/paste):"),
                    "   curl \"http://DEVICE_IP:PORT/status?token=TOKEN\"",
                    "   curl -X POST \"http://DEVICE_IP:PORT/next?token=TOKEN\"",
                    "   curl -X POST \"http://DEVICE_IP:PORT/prev?token=TOKEN\"",
                    "",
                    _("Info → Endpoint Hits / Clients:"),
                    _(" - Endpoint Hits shows how often each endpoint was called."),
                    _(" - Clients shows which IPs have hit the server and when they were last seen."),
                    _(" - Tap a client IP for actions (allow/deny/copy)."),
                    "",
                    _("Logs:"),
                    _(" - Custom Logs must be enabled for Logs to show anything."),
                    _(" - Use Logs to confirm requests are reaching the device and whether they were accepted/denied."),
                    "",
                    _("Save Stats On Stop:"),
                    _(" - When enabled, FlipTap writes a JSON file when the server stops."),
                    _(" - Location: KOReader data dir (DataStorage:getDataDir()), filename: fliptap-stats-YYYYMMDD-HHMMSS.json"),
                    "",
                    _("Troubleshooting:"),
                    _(" - If /status works but /next or /prev does nothing, ensure a document is open in the reader."),
                    _(" - If your phone/PC times out, confirm: same Wi‑Fi, not on a guest network, and Bind address is 0.0.0.0."),
                    _(" - If you changed Port/Bind/Allowed/Blocked/Token while running, FlipTap restarts the server automatically."),
                    _(" - If clients list is empty but hits increase, your KOReader build may not expose peer IP; FlipTap may show “unknown”."),
                    "",
                    _("Tips:"),
                    _(" - Keep your token private."),
                    _(" - If a device cannot connect, check Wi‑Fi guest isolation/firewall."),
                    _(" - Use Logs and Endpoint Hits/Clients for troubleshooting."),
                }, "\n")

                if ok_tv and TextViewer then
                    UIManager:show(TextViewer:new{
                        title = _("FlipTap Help"),
                        text = guide,
                    })
                else
                    UIManager:show(InfoMessage:new{ text = guide })
                end
            end,
        },
        {
            text = _("Report a Bug"),
            keep_menu_open = true,
            callback = function()
                local ok_tv, TextViewer = pcall(require, "ui/widget/textviewer")
                local lines = self._log_lines or {}
                local tail = {}
                local start = math.max(1, #lines - 49)
                for i = start, #lines do
                    tail[#tail + 1] = lines[i]
                end

                local report = table.concat({
                    _("FlipTap Bug Report"),
                    "",
                    _("Please include:"),
                    _(" - What you expected to happen"),
                    _(" - What actually happened"),
                    _(" - Steps to reproduce"),
                    "",
                    _("Diagnostics (copy/paste):"),
                    "running=" .. tostring(FLIPTAP_STATE.running),
                    "device_ip=" .. tostring(self:_getDeviceIP()),
                    "bind_addr=" .. tostring(self.bind_addr),
                    "port=" .. tostring(self.port),
                    "token_validation=" .. tostring(self.token_validation_enabled),
                    "autostart=" .. tostring(self.autostart),
                    "sleep_behavior=" .. tostring(self.sleep_behavior),
                    "",
                    _("Recent FlipTap logs:"),
                    table.concat(tail, "\n"),
                }, "\n")

                -- Best effort: copy to clipboard if available.
                local ok_dev, Dev = pcall(require, "device")
                if ok_dev and Dev and Dev.clipboard and Dev.clipboard.setText then
                    pcall(function() Dev.clipboard:setText(report) end)
                end

                if ok_tv and TextViewer then
                    UIManager:show(TextViewer:new{
                        title = _("Report a Bug"),
                        text = report,
                    })
                else
                    UIManager:show(InfoMessage:new{ text = report })
                end
            end,
        },
    }
end

--- Build submenu items for the "Info" UI (read-only).
-- @return table menu_items
function PageTurnServer:_buildInfoMenuItems()
    return {
        {
            text_func = function()
                if FLIPTAP_STATE.running and FLIPTAP_STATE.started_at then
                    local dt = math.max(0, os.time() - FLIPTAP_STATE.started_at)
                    local h = math.floor(dt / 3600)
                    local m = math.floor((dt % 3600) / 60)
                    local s = math.floor(dt % 60)
                    return string.format(_("Server Uptime: %02d:%02d:%02d"), h, m, s)
                end
                return _("Server Uptime: (Not Running)")
            end,
            enabled_func = function() return false end,
            separator = true,
        },
        {
            text_func = function()
                return _("Device IP: ") .. tostring(self:_getDeviceIP())
            end,
            enabled_func = function() return false end,
            separator = true,
        },
        {
            text_func = function()
                return _("Bind address: ") .. tostring(self.bind_addr)
            end,
            enabled_func = function() return false end,
        },
        {
            text_func = function()
                return _("Port: ") .. tostring(self.port)
            end,
            enabled_func = function() return false end,
        },
        {
            text_func = function()
                return _("Token: ") .. tostring(self.token)
            end,
            enabled_func = function() return false end,
            separator = true, -- separator above Endpoint Hits
        },
        {
            text = _("Endpoint Hits"),
            sub_item_table = self:_buildEndpointHitsMenuItems(),
            separator = true,
        },
        {
            text = _("Clients"),
            sub_item_table = self:_buildEndpointClientsMenuItems(),
        },
    }
end

--- Build submenu items for endpoint client list (read-only).
-- @return table menu_items
function PageTurnServer:_buildEndpointClientsMenuItems()
    local items = {
        {
            text = _("Client IPs"),
            enabled_func = function() return false end,
            separator = true,
        },
    }

    local ips = self.endpoint_clients_order or {}
    if #ips == 0 then
        table.insert(items, {
            text = _("(None Yet)"),
            enabled_func = function() return false end,
        })
        return items
    end

    for i = 1, #ips do
        local ip = ips[i]
        local last = (self.endpoint_client_last_seen and self.endpoint_client_last_seen[ip]) or nil
        local prefix = ""
        if last then
            -- Show the time it was seen at (local time).
            prefix = os.date("[%H:%M:%S] ", last)
        end
        table.insert(items, {
            text = prefix .. tostring(ip),
            sub_item_table = self:_buildClientActionsMenuItems(ip),
        })
    end

    return items
end

--- Build submenu items for endpoint hit counters (read-only).
-- @return table menu_items
function PageTurnServer:_buildEndpointHitsMenuItems()
    return {
        {
            text_func = function()
                local c = self.endpoint_counts or {}
                local total =
                    (c.status or 0) +
                    (c.next or 0) +
                    (c.prev or 0) +
                    (c.controller or 0)
                return _("Total Hits: ") .. tostring(total)
            end,
            enabled_func = function() return false end,
            separator = true,
        },
        {
            text_func = function()
                local c = self.endpoint_counts or {}
                return _("Next Hits: ") .. tostring(c.next or 0)
            end,
            enabled_func = function() return false end,
        },
        {
            text_func = function()
                local c = self.endpoint_counts or {}
                return _("Prev Hits: ") .. tostring(c.prev or 0)
            end,
            enabled_func = function() return false end,
        },
        {
            text_func = function()
                local c = self.endpoint_counts or {}
                return _("Status Hits: ") .. tostring(c.status or 0)
            end,
            enabled_func = function() return false end,
        },
        {
            text_func = function()
                local c = self.endpoint_counts or {}
                return _("Controller Hits: ") .. tostring(c.controller or 0)
            end,
            enabled_func = function() return false end,
        },
    }
end

--- Build submenu items for the "Settings" UI.
-- Includes port/bind/allowlist/token/log options; may restart server when running.
-- @return table menu_items
function PageTurnServer:_buildServerConfigMenuItems()
    return {
        {
            text_func = function()
                return T(_("Port: %1"), tostring(self.port))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local MultiInputDialog = require("ui/widget/multiinputdialog")
                local dlg
                dlg = MultiInputDialog:new{
                    title = _("Set Port"),
                    fields = {
                        {
                            text = tostring(self.port),
                            input_type = "number",
                            hint = _("1–65535"),
                        },
                    },
                    buttons = {
                        {
                            {
                                text = _("Cancel"),
                                id = "close",
                                callback = function()
                                    UIManager:close(dlg)
                                end,
                            },
                            {
                                text = _("OK"),
                                callback = function()
                                    local fields = dlg:getFields()
                                    local new_port = tonumber(fields and fields[1])
                                    if not new_port or new_port < 1 or new_port > 65535 then
                                        UIManager:show(InfoMessage:new{ text = _("Invalid Port.") })
                                        return
                                    end

                                    local was_running = FLIPTAP_STATE.running == true
                                    if was_running then
                                        self:stop()
                                    end

                                    self.port = new_port
                                    self:_saveSettings()

                                    if was_running then
                                        local ok, err = self:start()
                                        if not ok then
                                            UIManager:show(InfoMessage:new{
                                                text = _("Failed to restart FlipTap: ") .. tostring(err)
                                            })
                                        else
                                            UIManager:show(InfoMessage:new{
                                                text = T(_("Port set to %1.\nServer restarted."), tostring(new_port))
                                            })
                                        end
                                    else
                                        UIManager:show(InfoMessage:new{
                                            text = T(_("Port set to %1."), tostring(new_port))
                                        })
                                    end

                                    UIManager:close(dlg)
                                    if touchmenu_instance and touchmenu_instance.updateItems then
                                        touchmenu_instance:updateItems()
                                    end
                                end,
                            },
                        },
                    },
                }
                UIManager:show(dlg)
                dlg:onShowKeyboard()
            end,
        },
        {
            text_func = function()
                return T(_("Bind address: %1"), tostring(self.bind_addr))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local InputDialog = require("ui/widget/inputdialog")
                local dlg
                dlg = InputDialog:new{
                    title = _("Set Bind Address"),
                    input = tostring(self.bind_addr),
                    input_hint = _("Examples: 0.0.0.0 (LAN), 127.0.0.1 (local only)"),
                    buttons = {
                        {
                            {
                                text = _("Cancel"),
                                id = "close",
                                callback = function()
                                    UIManager:close(dlg)
                                end,
                            },
                            {
                                text = _("OK"),
                                callback = function()
                                    local v = dlg:getInputValue()
                                    v = tostring(v or ""):gsub("^%s+", ""):gsub("%s+$", "")
                                    if v == "" then
                                        UIManager:show(InfoMessage:new{ text = _("Invalid Bind Address.") })
                                        return
                                    end

                                    local was_running = FLIPTAP_STATE.running == true
                                    if was_running then
                                        self:stop()
                                    end

                                    self.bind_addr = v
                                    self:_saveSettings()

                                    if was_running then
                                        local ok, err = self:start()
                                        if not ok then
                                            UIManager:show(InfoMessage:new{
                                                text = _("Failed to restart FlipTap: ") .. tostring(err)
                                            })
                                        else
                                            UIManager:show(InfoMessage:new{
                                                text = _("Bind address updated.\nServer restarted.")
                                            })
                                        end
                                    else
                                        UIManager:show(InfoMessage:new{
                                            text = _("Bind address updated.")
                                        })
                                    end

                                    UIManager:close(dlg)
                                    if touchmenu_instance and touchmenu_instance.updateItems then
                                        touchmenu_instance:updateItems()
                                    end
                                end,
                            },
                        },
                    },
                }
                UIManager:show(dlg)
                dlg:onShowKeyboard()
            end,
        },
        {
            text_func = function()
                local s = self:_allowedIpsAsString()
                if s == "" then
                    return _("Allowed IPs: (any)")
                end
                return _("Allowed IPs: ") .. s
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local InputDialog = require("ui/widget/inputdialog")
                local dlg
                dlg = InputDialog:new{
                    title = _("Set Allowed IPs"),
                    input = self:_allowedIpsAsString(),
                    input_hint = _("Comma/space-separated. Leave empty to allow any IP."),
                    buttons = {
                        {
                            {
                                text = _("Cancel"),
                                id = "close",
                                callback = function()
                                    UIManager:close(dlg)
                                end,
                            },
                            {
                                text = _("OK"),
                                callback = function()
                                    local v = dlg:getInputValue()
                                    local was_running = FLIPTAP_STATE.running == true
                                    if was_running then
                                        self:stop()
                                    end
                                    self.allowed_ips = normalize_allowed_ips(v)
                                    self:_saveSettings()
                                    if was_running then
                                        local ok, err = self:start()
                                        if not ok then
                                            UIManager:show(InfoMessage:new{
                                                text = _("Failed to restart FlipTap: ") .. tostring(err)
                                            })
                                        else
                                            UIManager:show(InfoMessage:new{
                                                text = _("Allowed IPs updated.\nServer restarted.")
                                            })
                                        end
                                    else
                                        UIManager:show(InfoMessage:new{
                                            text = _("Allowed IPs updated.")
                                        })
                                    end
                                    UIManager:close(dlg)
                                    if touchmenu_instance and touchmenu_instance.updateItems then
                                        touchmenu_instance:updateItems()
                                    end
                                end,
                            },
                        },
                    },
                }
                UIManager:show(dlg)
                dlg:onShowKeyboard()
            end,
        },
        {
            text_func = function()
                local s = self:_blockedIpsAsString()
                if s == "" then
                    return _("Blocked IPs: (none)")
                end
                return _("Blocked IPs: ") .. s
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local InputDialog = require("ui/widget/inputdialog")
                local dlg
                dlg = InputDialog:new{
                    title = _("Set Blocked IPs"),
                    input = self:_blockedIpsAsString(),
                    input_hint = _("Comma/space-separated. Leave empty to block no IPs."),
                    buttons = {
                        {
                            {
                                text = _("Cancel"),
                                id = "close",
                                callback = function()
                                    UIManager:close(dlg)
                                end,
                            },
                            {
                                text = _("OK"),
                                callback = function()
                                    local v = dlg:getInputValue()
                                    local was_running = FLIPTAP_STATE.running == true
                                    if was_running then
                                        self:stop()
                                    end
                                    self.blocked_ips = normalize_allowed_ips(v)
                                    self:_saveSettings()
                                    if was_running then
                                        local ok, err = self:start()
                                        if not ok then
                                            UIManager:show(InfoMessage:new{
                                                text = _("Failed to restart FlipTap: ") .. tostring(err)
                                            })
                                        else
                                            UIManager:show(InfoMessage:new{
                                                text = _("Blocked IPs updated.\nServer restarted.")
                                            })
                                        end
                                    else
                                        UIManager:show(InfoMessage:new{
                                            text = _("Blocked IPs updated.")
                                        })
                                    end
                                    UIManager:close(dlg)
                                    if touchmenu_instance and touchmenu_instance.updateItems then
                                        touchmenu_instance:updateItems()
                                    end
                                end,
                            },
                        },
                    },
                }
                UIManager:show(dlg)
                dlg:onShowKeyboard()
            end,
            separator = true,
        },
        {
            text_func = function()
                return _("Token Validation: ") .. ((self.token_validation_enabled == false) and _("Off") or _("On"))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self.token_validation_enabled = not (self.token_validation_enabled == true)
                self:_saveSettings()
                UIManager:show(InfoMessage:new{
                    text = _("Token Validation: ") .. ((self.token_validation_enabled == false) and _("Off") or _("On")),
                })
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
        },
        {
            text = _("Set Custom Token"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local InputDialog = require("ui/widget/inputdialog")
                local dlg
                dlg = InputDialog:new{
                    title = _("Set Token"),
                    input = tostring(self.token or ""),
                    input_hint = _("Any non-empty string. Keep it secret."),
                    buttons = {
                        {
                            {
                                text = _("Cancel"),
                                id = "close",
                                callback = function()
                                    UIManager:close(dlg)
                                end,
                            },
                            {
                                text = _("OK"),
                                callback = function()
                                    local v = dlg:getInputValue()
                                    v = tostring(v or ""):gsub("^%s+", ""):gsub("%s+$", "")
                                    if v == "" then
                                        UIManager:show(InfoMessage:new{ text = _("Invalid Token.") })
                                        return
                                    end
                                    local was_running = FLIPTAP_STATE.running == true
                                    if was_running then
                                        self:stop()
                                    end
                                    self.token = v
                                    self:_saveSettings()
                                    if was_running then
                                        local ok, err = self:start()
                                        if not ok then
                                            UIManager:show(InfoMessage:new{
                                                text = _("Failed to restart FlipTap: ") .. tostring(err)
                                            })
                                        else
                                            UIManager:show(InfoMessage:new{
                                                text = _("Token updated.\nServer restarted.")
                                            })
                                        end
                                    else
                                        UIManager:show(InfoMessage:new{
                                            text = _("Token updated.")
                                        })
                                    end
                                    UIManager:close(dlg)
                                    if touchmenu_instance and touchmenu_instance.updateItems then
                                        touchmenu_instance:updateItems()
                                    end
                                end,
                            },
                        },
                    },
                }
                UIManager:show(dlg)
                dlg:onShowKeyboard()
            end,
        },
        {
            text = _("Regenerate Token"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local ConfirmBox = require("ui/widget/confirmbox")
                local dlg
                dlg = ConfirmBox:new{
                    text = _("Regenerate Token?\n\nThis will invalidate the old token and any existing shortcuts/scripts."),
                    ok_text = _("Regenerate"),
                    cancel_text = _("Cancel"),
                    ok_callback = function()
                        local was_running = FLIPTAP_STATE.running == true
                        if was_running then
                            self:stop()
                        end
                        self.token = self:_genToken()
                        self:_saveSettings()
                        if was_running then
                            local ok, err = self:start()
                            if not ok then
                                UIManager:show(InfoMessage:new{
                                    text = _("Failed to restart FlipTap: ") .. tostring(err)
                                })
                            else
                                UIManager:show(InfoMessage:new{ text = _("New token generated.\nServer restarted.") })
                            end
                        else
                            UIManager:show(InfoMessage:new{ text = _("New token generated.") })
                        end
                        if touchmenu_instance and touchmenu_instance.updateItems then
                            touchmenu_instance:updateItems()
                        end
                    end,
                }
                UIManager:show(dlg)
            end,
        },
    }
end

function PageTurnServer:_buildSettingsMenuItems()
    return {
        {
            text = _("Server Config"),
            sub_item_table = self:_buildServerConfigMenuItems(),
            separator = true,
        },
        -- Controller / diagnostics
        {
            text = _("One-Tap Test"),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self:_runSelfTest()
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
        },
        {
            text = _("Show Controller QR"),
            keep_menu_open = true,
            callback = function()
                self:_showControllerQRCode()
            end,
            separator = true,
        },
        -- Logging / sleep controls (toward bottom)
        {
            text_func = function()
                return _("Custom Logs: ") .. (self.custom_logs_enabled and _("On") or _("Off"))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self.custom_logs_enabled = not self.custom_logs_enabled
                if not self.custom_logs_enabled then
                    self._log_lines = {}
                end
                self:_saveSettings()
                UIManager:show(InfoMessage:new{
                    text = self.custom_logs_enabled and _("Custom Logs: On") or _("Custom Logs: Off"),
                })
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
            separator = true,
        },
        {
            text_func = function()
                return _("Auto Start: ") .. (self.autostart and _("On") or _("Off"))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self.autostart = not self.autostart
                self:_saveSettings()
                UIManager:show(InfoMessage:new{
                    text = self.autostart and _("Auto Start: On") or _("Auto Start: Off"),
                })
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
            -- no separator (per request)
        },
        {
            text_func = function()
                return _("Save Stats On Stop: ") .. (self.save_stats_on_stop and _("On") or _("Off"))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                self.save_stats_on_stop = not self.save_stats_on_stop
                self:_saveSettings()
                UIManager:show(InfoMessage:new{
                    text = self.save_stats_on_stop and _("Save Stats On Stop: On") or _("Save Stats On Stop: Off"),
                })
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
            separator = true,
        },
        {
            text_func = function()
                local mode = self.sleep_behavior or "stop_restart"
                if mode == "keep_running" then
                    return _("Sleep Behavior: Keep Running")
                elseif mode == "stop" then
                    return _("Sleep Behavior: Stop On Sleep")
                else
                    return _("Sleep Behavior: Stop & Restart On Wake")
                end
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local mode = self.sleep_behavior or "stop_restart"
                if mode == "keep_running" then
                    self.sleep_behavior = "stop"
                elseif mode == "stop" then
                    self.sleep_behavior = "stop_restart"
                else
                    self.sleep_behavior = "keep_running"
                end
                self:_saveSettings()
                UIManager:show(InfoMessage:new{
                    text = _("Sleep Behavior Updated."),
                })
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
            -- no separator (per request)
        },
    }
end

--- Build a stats snapshot table suitable for persistence.
-- @return table
function PageTurnServer:_statsSnapshot()
    return {
        timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        port = self.port,
        bind_addr = self.bind_addr,
        endpoint_counts = self.endpoint_counts or {},
        clients = self.endpoint_clients_order or {},
        client_last_seen = self.endpoint_client_last_seen or {},
        client_hit_counts = self.client_hit_counts or {},
    }
end

--- Write a stats snapshot to a file in KOReader's data dir.
-- Best-effort; failures are logged.
function PageTurnServer:_writeStatsSnapshot()
    local dir = DataStorage:getDataDir()
    local ts = os.date("%Y%m%d-%H%M%S")
    local path = string.format("%s/fliptap-stats-%s.json", dir, ts)
    local snap = self:_statsSnapshot()

    local ok_json, JSON = pcall(require, "json")
    local out
    if ok_json and JSON and JSON.encode then
        out = JSON.encode(snap)
    else
        -- minimal fallback
        out = tostring(snap)
    end

    local f, err = io.open(path, "wb")
    if not f then
        self:_log("warn", "[fliptap] failed to write stats snapshot:", tostring(err), tostring(path))
        return
    end
    f:write(out)
    f:write("\n")
    f:close()
    self:_log("info", "[fliptap] wrote stats snapshot:", tostring(path))
end

--- Build the main FlipTap submenu items.
-- @return table menu_items
function PageTurnServer:_buildMenuItems()
    return {
        {
            text_func = function()
                if FLIPTAP_STATE.running then
                    if self._listen_ip and self._listen_port then
                        return _("Running — ") .. _("Listening on: ") .. tostring(self._listen_ip) .. ":" .. tostring(self._listen_port)
                    end
                    return _("Running — ") .. _("Listening on: ") .. tostring(self._getDeviceIP and self:_getDeviceIP() or "unknown") .. ":" .. tostring(self.port or "")
                end
                return _("Status: Stopped — Listening on: (not running)")
            end,
            enabled_func = function() return false end,
            separator = true, -- line break before Start/Stop buttons
        },
        {
            text = _("Start"),
            enabled_func = function()
                return not FLIPTAP_STATE.running
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                if FLIPTAP_STATE.running then return end
                local ok, err = self:start()
                if ok then
                    UIManager:show(InfoMessage:new{ text = _("FlipTap started.") })
                else
                    UIManager:show(InfoMessage:new{
                        text = _("Failed to start FlipTap: ") .. tostring(err)
                    })
                end
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
        },
        {
            text = _("Stop"),
            enabled_func = function()
                return FLIPTAP_STATE.running
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                if not FLIPTAP_STATE.running then return end
                self:stop()
                UIManager:show(InfoMessage:new{ text = _("FlipTap stopped.") })
                if touchmenu_instance and touchmenu_instance.updateItems then
                    touchmenu_instance:updateItems()
                end
            end,
            separator = true, -- line break after Start/Stop buttons
        },
        {
            text = _("Settings"),
            sub_item_table = self:_buildSettingsMenuItems(),
        },
        {
            text = _("Info"),
            sub_item_table = self:_buildInfoMenuItems(),
        },
        {
            text = _("Help"),
            sub_item_table = self:_buildHelpMenuItems(),
            separator = true,
        },
        {
            text = _("Logs"),
            sub_item_table = self:_buildLogsMenuItems(),
            enabled_func = function()
                return self.custom_logs_enabled == true
            end,
        },
    }
end

--- KOReader plugin entrypoint initializer.
-- Loads settings, initializes state, and registers this plugin in the main menu.
function PageTurnServer:init()
    self.settings_path = DataStorage:getDataDir() .. "/settings.pageturnserver.lua"
    self.settings = LuaSettings:open(self.settings_path)

    self.port = self.settings:readSetting("port") or self.default_port
    self.bind_addr = self.settings:readSetting("bind_addr") or self.default_bind
    self.token = self.settings:readSetting("token") or self:_genToken()
    self.token_validation_enabled = self.settings:readSetting("token_validation_enabled")
    if self.token_validation_enabled == nil then
        self.token_validation_enabled = true
    end

    self.allowed_ips = self.settings:readSetting("allowed_ips") -- e.g. { "192.168.1.50" }
    self.custom_logs_enabled = self.settings:readSetting("custom_logs_enabled")
    if self.custom_logs_enabled == nil then
        self.custom_logs_enabled = false
    end
    self.autostart = self.settings:readSetting("autostart")
    if self.autostart == nil then
        self.autostart = false
    end
    self.blocked_ips = self.settings:readSetting("blocked_ips")
    self.save_stats_on_stop = self.settings:readSetting("save_stats_on_stop")
    if self.save_stats_on_stop == nil then
        self.save_stats_on_stop = false
    end
    -- Sleep behavior:
    -- - keep_running: do nothing on sleep
    -- - stop: stop on sleep, do not auto-restart
    -- - stop_restart: stop on sleep, restart if it was running (default)
    self.sleep_behavior = self.settings:readSetting("sleep_behavior")
    if not self.sleep_behavior then
        -- Backward-compat: derive from old boolean settings if present.
        local stop_on_sleep = self.settings:readSetting("stop_on_sleep")
        local restart_on_wake = self.settings:readSetting("restart_on_wake")
        if stop_on_sleep == false then
            self.sleep_behavior = "keep_running"
        elseif restart_on_wake == false then
            self.sleep_behavior = "stop"
        else
            self.sleep_behavior = "stop_restart"
        end
    end
    self._was_running_before_sleep = false
    -- Sync instance state from shared server state (server may already be running).
    self.running = FLIPTAP_STATE.running == true
    self.server = FLIPTAP_STATE.server
    -- Poll task is kept in shared state so it survives instance changes.
    if not FLIPTAP_STATE.poll_task then
        FLIPTAP_STATE.poll_task = function()
            if FLIPTAP_STATE.instance then
                FLIPTAP_STATE.instance:_poll()
            end
        end
    end
    self._poll_task = FLIPTAP_STATE.poll_task
    self._last_action_time = 0
    self._log_lines = {}
    if not FLIPTAP_STATE.endpoint_counts then
        FLIPTAP_STATE.endpoint_counts = { status = 0, next = 0, prev = 0, controller = 0 }
    end
    if not FLIPTAP_STATE.endpoint_clients then
        FLIPTAP_STATE.endpoint_clients = {}
    end
    if not FLIPTAP_STATE.endpoint_clients_order then
        FLIPTAP_STATE.endpoint_clients_order = {}
    end
    if not FLIPTAP_STATE.endpoint_client_last_seen then
        FLIPTAP_STATE.endpoint_client_last_seen = {}
    end
    if not FLIPTAP_STATE.client_hit_counts then
        FLIPTAP_STATE.client_hit_counts = {}
    end
    self.endpoint_counts = FLIPTAP_STATE.endpoint_counts
    self.endpoint_clients = FLIPTAP_STATE.endpoint_clients
    self.endpoint_clients_order = FLIPTAP_STATE.endpoint_clients_order
    self.endpoint_client_last_seen = FLIPTAP_STATE.endpoint_client_last_seen
    self.client_hit_counts = FLIPTAP_STATE.client_hit_counts

    -- If server is already running, refresh listen socket info for display.
    if self.running and self.server then
        local ok_sn, ip_or_err, port_or_err = pcall(function()
            return self.server:getsockname()
        end)
        if ok_sn then
            self._listen_ip = ip_or_err
            self._listen_port = port_or_err
        end
    end

    -- Add menu entry
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    -- Bind this instance as the active handler for the shared server loop.
    FLIPTAP_STATE.instance = self
    -- Keep shared config up-to-date.
    self:_saveSettings()

    -- Optional autostart (delay until after plugins are loaded)
    if self.autostart and not FLIPTAP_STATE.running then
        UIManager:nextTick(function()
            if FLIPTAP_STATE.instance == self and self.autostart and not FLIPTAP_STATE.running then
                local ok, err = self:start()
                if not ok then
                    self:_log("err", "[fliptap] autostart failed:", tostring(err))
                end
                -- Kick the poll loop in case scheduled tasks get dropped during startup transitions.
                ensure_poll_scheduled(self.poll_interval_s)
            end
        end)
    end

    -- If the server is already running (or was autostarted earlier), ensure the poll loop is alive.
    ensure_poll_scheduled(self.poll_interval_s)
end

--- Called by KOReader to contribute menu items to the main menu.
-- @param menu_items table KOReader menu items table to mutate.
function PageTurnServer:addToMainMenu(menu_items)
    menu_items.fliptap = {
        text = _("FlipTap"),
        sorting_hint = "more_tools",
        sub_item_table = self:_buildMenuItems(),
    }
end

--- KOReader lifecycle hook: called when plugin widget is closed/unloaded.
-- Ensures the server is stopped and resources are released.
function PageTurnServer:onCloseWidget()
    -- KOReader calls this when a plugin widget is being closed/unloaded
    -- Do NOT stop here: KOReader may reload plugins across UI/document switches,
    -- which would otherwise look like a "random" shutdown.
end

--- KOReader lifecycle hook: called on KOReader shutdown.
function PageTurnServer:onExit()
    -- KOReader is shutting down
    self:stop()
end

--- KOReader lifecycle hook: called on device suspend.
function PageTurnServer:onSuspend()
    -- Device is suspending
    if (self.sleep_behavior or "stop_restart") ~= "keep_running" then
        self._was_running_before_sleep = self.running == true
        self:stop()
    end
end

--- KOReader lifecycle hook: called on entering standby.
function PageTurnServer:onEnterStandby()
    -- Entering standby
    if (self.sleep_behavior or "stop_restart") ~= "keep_running" then
        self._was_running_before_sleep = self.running == true
        self:stop()
    end
end

--- KOReader lifecycle hook: called on leaving standby.
-- Optionally restarts the server if it was running before sleep.
function PageTurnServer:onLeaveStandby()
    if (self.sleep_behavior or "stop_restart") == "stop_restart" and self._was_running_before_sleep and not self.running then
        self:start()
    end
    self._was_running_before_sleep = false
    ensure_poll_scheduled(self.poll_interval_s)
end

--- KOReader lifecycle hook: called on resume.
-- Optionally restarts the server if it was running before sleep.
function PageTurnServer:onResume()
    if (self.sleep_behavior or "stop_restart") == "stop_restart" and self._was_running_before_sleep and not self.running then
        self:start()
    end
    self._was_running_before_sleep = false
    ensure_poll_scheduled(self.poll_interval_s)
end

-- ----------------------------
-- Server lifecycle
-- ----------------------------

--- Start the HTTP server if not already running.
-- Binds a listening socket, opens Kindle firewall rules (iptables) when applicable,
-- and schedules the poll loop.
-- @return boolean ok
-- @return any err Error object/string when ok=false.
function PageTurnServer:start()
    if FLIPTAP_STATE.running then
        self.running = true
        self.server = FLIPTAP_STATE.server
        -- Ensure instance stats point at shared state.
        self.endpoint_counts = FLIPTAP_STATE.endpoint_counts
        self.endpoint_clients = FLIPTAP_STATE.endpoint_clients
        self.endpoint_clients_order = FLIPTAP_STATE.endpoint_clients_order
        self.endpoint_client_last_seen = FLIPTAP_STATE.endpoint_client_last_seen
        return true
    end

    -- persist current settings
    self:_saveSettings()

    local ok, srv_or_err = pcall(function()
        -- NOTE: socket.bind returns a listening socket.
        -- LuaSocket accepts "*" as "bind all interfaces" (this is what KOReader's HttpInspector uses).
        local host = FLIPTAP_STATE.bind_addr or self.bind_addr
        if host == "0.0.0.0" or host == "" or host == nil then
            host = "*"
        end
        self._bound_host = host
        return assert(socket.bind(host, FLIPTAP_STATE.port or self.port))
    end)
    if not ok then
        self:_log("err", "[fliptap] bind failed:", srv_or_err)
        return false, srv_or_err
    end

    self.server = srv_or_err
    self.server:settimeout(0) -- non-blocking accept
    self.running = true
    FLIPTAP_STATE.server = self.server
    FLIPTAP_STATE.running = true
    FLIPTAP_STATE.started_at = os.time()

    -- Reset counters on each successful server start
    FLIPTAP_STATE.endpoint_counts = { status = 0, next = 0, prev = 0, controller = 0 }
    FLIPTAP_STATE.endpoint_clients = {}
    FLIPTAP_STATE.endpoint_clients_order = {}
    FLIPTAP_STATE.endpoint_client_last_seen = {}
    FLIPTAP_STATE.client_hit_counts = {}
    self.endpoint_counts = FLIPTAP_STATE.endpoint_counts
    self.endpoint_clients = FLIPTAP_STATE.endpoint_clients
    self.endpoint_clients_order = FLIPTAP_STATE.endpoint_clients_order
    self.endpoint_client_last_seen = FLIPTAP_STATE.endpoint_client_last_seen
    self.client_hit_counts = FLIPTAP_STATE.client_hit_counts

    -- Record actual bound socket info for display/debugging
    do
        local ok_sn, ip_or_err, port_or_err = pcall(function()
            return self.server:getsockname()
        end)
        if ok_sn then
            self._listen_ip = ip_or_err
            self._listen_port = port_or_err
        else
            self._listen_ip = nil
            self._listen_port = nil
        end
    end

    -- On Kindle devices, the firewall may block inbound connections by default.
    -- Mirror what HttpInspector does: open/close iptables rules around the server lifecycle.
    if Device and Device.isKindle and Device:isKindle() then
        -- Use -I (insert) instead of -A (append) in case there are earlier DROP rules.
        local cmd_in = string.format("%s %s %s",
            "iptables -I INPUT 1 -p tcp --dport", tostring(self.port),
            "-m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT")
        local cmd_out = string.format("%s %s %s",
            "iptables -I OUTPUT 1 -p tcp --sport", tostring(self.port),
            "-m conntrack --ctstate ESTABLISHED -j ACCEPT")
        local ok_in, rc_in = pcall(os.execute, cmd_in)
        local ok_out, rc_out = pcall(os.execute, cmd_out)
        self:_log("info", "[fliptap] iptables add INPUT ok/rc:", ok_in, rc_in)
        self:_log("info", "[fliptap] iptables add OUTPUT ok/rc:", ok_out, rc_out)
    end

    self:_log("info", string.format(
        "[fliptap] listening (bound_host=%s) %s:%s",
        tostring(self._bound_host),
        tostring(self._listen_ip or "?"),
        tostring(self._listen_port or self.port)
    ))
    UIManager:scheduleIn(self.poll_interval_s, FLIPTAP_STATE.poll_task)
    return true
end

--- Stop the HTTP server if running.
-- Cancels the poll loop, closes sockets, and removes Kindle firewall rules (iptables).
function PageTurnServer:stop()
    if not FLIPTAP_STATE.running then
    self.running = false
        return
    end

    -- Optional: persist a snapshot before shutting down.
    if self.save_stats_on_stop then
        pcall(function() self:_writeStatsSnapshot() end)
    end

    self.running = false
    FLIPTAP_STATE.running = false
    FLIPTAP_STATE.started_at = nil
    -- Keep stats available for UI until next start (do not nil them).

    UIManager:unschedule(FLIPTAP_STATE.poll_task)

    if Device and Device.isKindle and Device:isKindle() then
        local cmd_in = string.format("%s %s %s",
            "iptables -D INPUT -p tcp --dport", tostring(self.port),
            "-m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT")
        local cmd_out = string.format("%s %s %s",
            "iptables -D OUTPUT -p tcp --sport", tostring(self.port),
            "-m conntrack --ctstate ESTABLISHED -j ACCEPT")
        local ok_in, rc_in = pcall(os.execute, cmd_in)
        local ok_out, rc_out = pcall(os.execute, cmd_out)
        self:_log("info", "[fliptap] iptables del INPUT ok/rc:", ok_in, rc_in)
        self:_log("info", "[fliptap] iptables del OUTPUT ok/rc:", ok_out, rc_out)
    end

    if FLIPTAP_STATE.server then
        pcall(function() FLIPTAP_STATE.server:close() end)
        FLIPTAP_STATE.server = nil
    end
    if self.server then
        self.server = nil
    end

    self._listen_ip = nil
    self._listen_port = nil

    self:_log("info", "[fliptap] stopped")
end

-- ----------------------------
-- Poll loop
-- ----------------------------

--- Non-blocking accept loop scheduled via `UIManager:scheduleIn`.
-- Accepts one client per tick, handles the request, then reschedules itself.
function PageTurnServer:_poll()
    if not FLIPTAP_STATE.running or not FLIPTAP_STATE.server then return end
    FLIPTAP_STATE.last_poll_at = os.time()

    local client = FLIPTAP_STATE.server:accept()
    if client then
        client:settimeout(0.2)
        self:_handleClient(client)
        pcall(function() client:close() end)
    end

    -- reschedule next poll tick
    UIManager:scheduleIn(self.poll_interval_s, FLIPTAP_STATE.poll_task)
end

-- ----------------------------
-- HTTP handling
-- ----------------------------

--- Parse the first HTTP request line.
-- @param line string e.g. "GET /status HTTP/1.1"
-- @return string|nil method
-- @return string|nil target
local function parse_request_line(line)
    -- "METHOD /path?query HTTP/1.1"
    local method, target = line:match("^(%S+)%s+(%S+)%s+HTTP/%d%.%d")
    return method, target
end

--- Split a request target into path + query parameters (simple parser).
-- @param target string e.g. "/status?token=abc"
-- @return string path
-- @return table params
local function parse_target(target)
    local path, query = target:match("^([^%?]+)%??(.*)$")
    local params = {}
    if query and query ~= "" then
        for k, v in query:gmatch("([^&=]+)=([^&=]+)") do
            params[k] = v
        end
    end
    return path or "/", params
end

--- Send a minimal plain-text HTTP response and close the connection.
-- @param client any LuaSocket client
-- @param code number HTTP status code
-- @param body string|nil Response body (defaults to empty)
local function http_reply(client, code, body)
    body = body or ""
    local reason = ({
        [200]="OK",
        [400]="Bad Request",
        [401]="Unauthorized",
        [403]="Forbidden",
        [404]="Not Found",
        [405]="Method Not Allowed",
        [429]="Too Many Requests",
        [500]="Internal Server Error",
    })[code] or "OK"

    local resp = table.concat({
        string.format("HTTP/1.1 %d %s\r\n", code, reason),
        "Content-Type: text/plain; charset=utf-8\r\n",
        string.format("Content-Length: %d\r\n", #body),
        "Connection: close\r\n",
        "\r\n",
        body,
    })
    client:send(resp)
end

--- Check if the given peer IP is allowed by the configured allowlist.
-- @param peer_ip string|nil
-- @return boolean
function PageTurnServer:_ipAllowed(peer_ip)
    local allowed = FLIPTAP_STATE.allowed_ips or self.allowed_ips
    if not allowed or #allowed == 0 then
        return true -- no allowlist configured
    end
    for _, ip in ipairs(allowed) do
        if ip == peer_ip then return true end
    end
    return false
end

--- Check whether a request is authorized via token (query or bearer header).
-- @param params table|nil Query parameters
-- @param headers table|nil Lowercased header map
-- @return boolean
function PageTurnServer:_authorized(params, headers)
    -- If token validation is disabled, allow all requests.
    local validate = FLIPTAP_STATE.token_validation_enabled
    if validate == nil then
        validate = self.token_validation_enabled
    end
    if validate == false then
        return true
    end

    -- Accept token in query: ?token=...
    local tok = FLIPTAP_STATE.token or self.token
    if params and params.token and params.token == tok then
        return true
    end

    -- Or via header: Authorization: Bearer <token>
    local auth = headers and headers["authorization"]
    if auth then
        local t = auth:match("^%s*Bearer%s+(.+)%s*$")
        if t and t == tok then
            return true
        end
    end

    return false
end

--- Simple rate limiter to avoid accidental rapid page turns.
-- @return boolean rate_limited
function PageTurnServer:_rateLimited()
    local now = UIManager:getTime() -- monotonic-ish timebase from UIManager :contentReference[oaicite:5]{index=5}
    local dt = now - (FLIPTAP_STATE.last_action_time or 0)
    if dt < self.min_action_interval_s then
        return true
    end
    FLIPTAP_STATE.last_action_time = now
    return false
end

--- Handle a single HTTP client connection.
-- Reads request line + headers, enforces allowlist/auth/rate-limit, routes endpoint,
-- and replies with a plain-text response.
-- @param client any LuaSocket client
function PageTurnServer:_handleClient(client)
    local peer_ip
    do
        local ok_peer, ip_or_err = pcall(function()
            return select(1, client:getpeername())
        end)
        if ok_peer then
            peer_ip = ip_or_err
        else
            peer_ip = nil
            self:_log("warn", "[fliptap] getpeername failed:", tostring(ip_or_err))
        end
    end
    self:_log("dbg", "[fliptap] incoming connection from:", tostring(peer_ip))

    if peer_ip and self:_isBlocked(peer_ip) then
        self:_log("warn", "[fliptap] denylisted IP:", peer_ip)
        self:_log("dbg", "[fliptap] reply 403 to:", tostring(peer_ip))
        return http_reply(client, 403, "Forbidden\n")
    end

    if peer_ip and not self:_ipAllowed(peer_ip) then
        self:_log("warn", "[fliptap] blocked IP:", peer_ip)
        self:_log("dbg", "[fliptap] reply 403 to:", tostring(peer_ip))
        return http_reply(client, 403, "Forbidden\n")
    end

    local line = client:receive("*l")
    if not line then
        self:_log("dbg", "[fliptap] empty/invalid request from:", tostring(peer_ip))
        self:_log("dbg", "[fliptap] reply 400 to:", tostring(peer_ip))
        return http_reply(client, 400, "Bad Request\n")
    end

    local method, target = parse_request_line(line)
    if not method or not target then
        self:_log("dbg", "[fliptap] bad request line from:", tostring(peer_ip), "line:", tostring(line))
        self:_log("dbg", "[fliptap] reply 400 to:", tostring(peer_ip))
        return http_reply(client, 400, "Bad Request\n")
    end
    self:_log("dbg", "[fliptap] request:", tostring(peer_ip), tostring(method), tostring(target))

    -- Read headers (simple)
    local headers = {}
    while true do
        local h = client:receive("*l")
        if not h or h == "" then break end
        local k, v = h:match("^([^:]+):%s*(.*)$")
        if k and v then
            headers[k:lower()] = v
        end
    end

    local path, params = parse_target(target)
    self:_log("dbg", "[fliptap] parsed:", tostring(peer_ip), "method:", tostring(method), "path:", tostring(path))

    -- Allow GET /status and GET / (controller page) for easy browser use; keep other endpoints POST-only.
    if method ~= "POST" then
        local allow_get = (method == "GET") and (path == "/status" or path == "/" or path == "/index.html")
        if not allow_get then
            self:_log("dbg", "[fliptap] reply 405 to:", tostring(peer_ip), "method:", tostring(method), "path:", tostring(path))
        return http_reply(client, 405, "Method Not Allowed\n")
        end
    end

    -- Allow the controller HTML to load without a token; it will prompt the user for one.
    local needs_auth = not (method == "GET" and (path == "/" or path == "/index.html"))
    if needs_auth and not self:_authorized(params, headers) then
        self:_log("dbg", "[fliptap] unauthorized:", tostring(peer_ip), "path:", tostring(path))
        self:_log("dbg", "[fliptap] reply 401 to:", tostring(peer_ip))
        return http_reply(client, 401, "Unauthorized\n")
    end

    -- Track unique client IPs that successfully hit an endpoint (authorized).
    -- If peer IP can't be resolved on this build, still record a placeholder so the UI reflects activity.
    self:_recordEndpointClient(peer_ip or "unknown")

    if self:_rateLimited() then
        self:_log("dbg", "[fliptap] rate-limited:", tostring(peer_ip), "path:", tostring(path))
        self:_log("dbg", "[fliptap] reply 429 to:", tostring(peer_ip))
        return http_reply(client, 429, "Too Many Requests\n")
    end

    if path == "/next" then
        self:_turnPageRel(1)
        self:_incCounter("next")
        self:_incClientCounter(peer_ip or "unknown", "next")
        self:_log("dbg", "[fliptap] hit /next from:", tostring(peer_ip))
        self:_log("dbg", "[fliptap] reply 200 to:", tostring(peer_ip))
        return http_reply(client, 200, "OK\n")
    elseif path == "/prev" then
        self:_turnPageRel(-1)
        self:_incCounter("prev")
        self:_incClientCounter(peer_ip or "unknown", "prev")
        self:_log("dbg", "[fliptap] hit /prev from:", tostring(peer_ip))
        self:_log("dbg", "[fliptap] reply 200 to:", tostring(peer_ip))
        return http_reply(client, 200, "OK\n")
    elseif path == "/status" then
        self:_incCounter("status")
        self:_incClientCounter(peer_ip or "unknown", "status")
        self:_log("dbg", "[fliptap] hit /status from:", tostring(peer_ip), "method:", tostring(method))
        self:_log("dbg", "[fliptap] reply 200 to:", tostring(peer_ip))
        return http_reply(client, 200, "running\n")
    elseif path == "/" or path == "/index.html" then
        self:_incCounter("controller")
        self:_incClientCounter(peer_ip or "unknown", "controller")
        self:_log("dbg", "[fliptap] hit / (controller) from:", tostring(peer_ip), "method:", tostring(method))
        self:_log("dbg", "[fliptap] reply 200 to:", tostring(peer_ip))
        local html = [[<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>FlipTap</title>
  <style>
    :root {
      --bg: #0b0f14;
      --panel: #111827;
      --panel2: #0f172a;
      --text: #e5e7eb;
      --muted: #9ca3af;
      --accent: #38bdf8;
      --btn: #1f2937;
      --btn2: #111827;
      --border: rgba(255,255,255,0.10);
      --shadow: 0 10px 30px rgba(0,0,0,0.45);
      color-scheme: dark;
    }
    * { box-sizing: border-box; }
    html, body { height: 100%; }
    body {
      margin: 0;
      font-family: system-ui, -apple-system, Segoe UI, Roboto, sans-serif;
      background: radial-gradient(1200px 600px at 20% -10%, rgba(56,189,248,0.20), transparent 60%),
                  radial-gradient(900px 500px at 90% 0%, rgba(99,102,241,0.18), transparent 55%),
                  var(--bg);
      background-repeat: no-repeat;
      background-attachment: fixed;
      background-size: cover;
      color: var(--text);
    }
    .wrap {
      max-width: 520px;
      margin: 0 auto;
      padding: 18px 14px 22px;
    }
    .card {
      background: linear-gradient(180deg, rgba(17,24,39,0.92), rgba(15,23,42,0.92));
      border: 1px solid var(--border);
      border-radius: 16px;
      padding: 16px;
      box-shadow: var(--shadow);
      backdrop-filter: blur(8px);
    }
    h1 {
      margin: 0 0 6px;
      font-size: 20px;
      font-weight: 650;
      letter-spacing: 0.2px;
    }
    .sub {
      margin: 0 0 14px;
      font-size: 13px;
      color: var(--muted);
    }
    .grid {
      display: grid;
      grid-template-columns: 1fr 1fr;
      gap: 10px;
      margin: 10px 0 12px;
    }
    button {
      appearance: none;
      border: 1px solid var(--border);
      background: linear-gradient(180deg, rgba(31,41,55,0.95), rgba(17,24,39,0.95));
      color: var(--text);
      border-radius: 14px;
      padding: 14px 12px;
      font-size: 18px;
      font-weight: 650;
      letter-spacing: 0.2px;
      width: 100%;
      cursor: pointer;
      transition: transform 0.05s ease, border-color 0.2s ease;
      user-select: none;
      -webkit-tap-highlight-color: transparent;
    }
    button:active { transform: scale(0.99); }
    button.primary {
      border-color: rgba(56,189,248,0.40);
      background: linear-gradient(180deg, rgba(56,189,248,0.22), rgba(17,24,39,0.95));
    }
    button.secondary {
      background: linear-gradient(180deg, rgba(17,24,39,0.95), rgba(15,23,42,0.95));
    }
    .status {
      margin-top: 10px;
      padding: 12px;
      border-radius: 12px;
      border: 1px solid var(--border);
      background: rgba(0,0,0,0.22);
      font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
      color: var(--text);
      min-height: 44px;
      white-space: pre-wrap;
    }
    .hint {
      margin-top: 10px;
      font-size: 12px;
      color: var(--muted);
      line-height: 1.35;
    }
    @media (max-width: 360px) {
      .grid { grid-template-columns: 1fr; }
      button { font-size: 18px; }
    }
  </style>
  <script>
    function getToken() {
      const qs = new URLSearchParams(location.search || "");
      let t = qs.get("token");
      if (!t) {
        try { t = localStorage.getItem("fliptap_token") || ""; } catch (e) { t = ""; }
      }
      return (t || "").trim();
    }

    function setToken(t) {
      t = (t || "").trim();
      try { localStorage.setItem("fliptap_token", t); } catch (e) {}
      document.getElementById("token").value = t;
      updateUi();
    }

    function authHeaders() {
      const t = getToken();
      if (!t) return {};
      return { "Authorization": "Bearer " + t };
    }

    function updateUi() {
      const t = getToken();
      const ok = !!t;
      document.getElementById("out").textContent = ok ? "(ready)" : "(enter token above)";
      for (const id of ["btnPrev","btnNext","btnStatus"]) {
        const el = document.getElementById(id);
        if (el) el.disabled = !ok;
      }
    }

    async function post(path) {
      try {
        const res = await fetch(path, { method: "POST", headers: authHeaders() });
        const txt = await res.text();
        document.getElementById("out").textContent = res.status + " " + txt.trim();
      } catch (e) {
        document.getElementById("out").textContent = "ERR " + e;
      }
    }
    async function status() {
      try {
        const res = await fetch("/status", { method: "GET", headers: authHeaders() });
        const txt = await res.text();
        document.getElementById("out").textContent = res.status + " " + txt.trim();
      } catch (e) {
        document.getElementById("out").textContent = "ERR " + e;
      }
    }
  </script>
</head>
<body onload="updateUi()">
  <div class="wrap">
    <div class="card">
      <h1>FlipTap Controller</h1>
      <p class="sub">Use this page from your phone/PC to control page turns.</p>

      <div class="status" style="margin-top:0">
        <div style="margin-bottom:8px; font-family: system-ui, -apple-system, Segoe UI, Roboto, sans-serif; font-size: 12px; color: var(--muted);">
          Token (stored locally in your browser)
        </div>
        <div style="display:flex; gap:8px;">
          <input id="token" type="password" placeholder="Enter token…" style="flex:1; padding:10px 12px; border-radius:12px; border:1px solid var(--border); background:rgba(0,0,0,0.20); color:var(--text);" />
          <button class="secondary" style="width:auto; padding:10px 12px; font-size:14px;" onclick="setToken(document.getElementById('token').value)">Save</button>
        </div>
      </div>

      <div class="grid">
        <button id="btnPrev" class="secondary" onclick="post('/prev')">Prev</button>
        <button id="btnNext" class="primary" onclick="post('/next')">Next</button>
      </div>

      <button id="btnStatus" class="secondary" onclick="status()">Status</button>

      <div id="out" class="status">(loading)</div>

      <div class="hint">
        Tip: If button presses fail, confirm token validation is enabled on the device, and the token is correct.
      </div>
    </div>
  </div>
</body>
</html>]]
        -- Use a very simple HTTP response; browsers will still render it.
        local body = html .. "\n"
        local resp = table.concat({
            "HTTP/1.1 200 OK\r\n",
            "Content-Type: text/html; charset=utf-8\r\n",
            string.format("Content-Length: %d\r\n", #body),
            "Connection: close\r\n",
            "\r\n",
            body,
        })
        client:send(resp)
        return
    else
        self:_log("dbg", "[fliptap] unknown path:", tostring(peer_ip), tostring(path))
        self:_log("dbg", "[fliptap] reply 404 to:", tostring(peer_ip))
        return http_reply(client, 404, "Not Found\n")
    end
end

-- ----------------------------
-- Page turning
-- ----------------------------

--- Send a KOReader "GotoViewRel" event (+1 next page, -1 prev page).
-- @param delta number
function PageTurnServer:_turnPageRel(delta)
    -- GotoViewRel is used in KOReader key mappings for prev/next via args -1/+1 :contentReference[oaicite:6]{index=6}
    local ev = Event:new("GotoViewRel", delta) -- Event:new("Name", args...) :contentReference[oaicite:7]{index=7}
    UIManager:sendEvent(ev)                   -- send to active widgets :contentReference[oaicite:8]{index=8}
    self:_log("dbg", "[fliptap] page rel:", delta)
end

-- ----------------------------
-- Token
-- ----------------------------

--- Generate a pseudo-random token (not cryptographically strong).
-- @return string token
function PageTurnServer:_genToken()
    -- Minimal token generator (replace with crypto-grade random if you later wire it in).
    -- Good enough for a LAN gadget when paired with bind_addr=127.0.0.1 or an IP allowlist.
    math.randomseed(os.time())
    --- Return a pseudo-random 31-bit integer.
    -- @return number
    local function r32()
        return math.random(0, 0x7fffffff)
    end
    return string.format("%08x%08x%08x%08x", r32(), r32(), r32(), r32())
end

return PageTurnServer
