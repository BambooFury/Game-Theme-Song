if type(jit) == "table" and type(jit.off) == "function" then
    pcall(jit.off)
    pcall(jit.flush)
end
local logger     = require("logger")
local millennium = require("millennium")
local json       = require("json")
local ok_fs, fs = pcall(require, "fs"); if not ok_fs then fs = nil end
local ok_utils, utils = pcall(require, "utils"); if not ok_utils then utils = nil end
local ok_http, http = pcall(require, "http"); if not ok_http then http = nil end

collectgarbage("setpause", 120)
collectgarbage("setstepmul", 300)

local function resolve_plugin_dir()
    local source = debug.getinfo(1, "S").source or ""
    if source:sub(1, 1) == "@" then source = source:sub(2) end
    local dir = source:match("^(.+)[/\\]backend[/\\][^/\\]+$")
    if dir then return dir end
    return millennium.steam_path() .. "/millennium/plugins/Game Theme Song on Game Page"
end

local SEP = package.config:sub(1, 1)

local function norm_path(p)
    p = tostring(p)
    if SEP == "\\" then
        p = p:gsub("/", "\\")
        return (p:gsub("\\+$", ""))
    end
    p = p:gsub("\\", "/")
    return (p:gsub("(.)/+$", "%1"))
end

local function join(...)
    return table.concat({ ... }, SEP)
end

local PLUGIN_DIR = norm_path(resolve_plugin_dir())

local function resolve_data_dir()
    local install = millennium.get_install_path() or ""
    install = install:gsub("/", SEP):gsub(SEP .. "+$", "")
    return install .. SEP .. "plugins" .. SEP .. "game-theme-song-data"
end

local DATA_DIR = norm_path(resolve_data_dir())

local function ensure_data_dir()
    if not fs then return end
    if fs.exists(DATA_DIR) then return end
    pcall(fs.create_directories, DATA_DIR)
end

local function migrate_data_file(name)
    local src = join(PLUGIN_DIR, name)
    local dst = join(DATA_DIR, name)
    if fs and fs.exists(dst) then return end
    local f = io.open(src, "rb")
    if not f then return end
    local content = f:read("*a")
    f:close()
    if content and content ~= "" then
        local out = io.open(dst, "wb")
        if out then out:write(content); out:close() end
    end
end

local function migrate_all_data()
    ensure_data_dir()
    migrate_data_file("settings.json")
    migrate_data_file("cache.json")
    migrate_data_file("custom.json")
    migrate_data_file("ignored.json")
end

local CACHE_FILE = join(DATA_DIR, "cache.json")
local CONFIG_FILE = join(DATA_DIR, "settings.json")
local CUSTOM_FILE = join(DATA_DIR, "custom.json")
local IGNORE_FILE = join(DATA_DIR, "ignored.json")
local RESOLVE_MARKER = join(DATA_DIR, "resolve.lock")
local NAMES_FILE = join(DATA_DIR, "names.json")
local BOOT_MARKER = join(DATA_DIR, "boot.lock")
local AUDIO_DIR = join(norm_path(millennium.steam_path()), "steamui", "game_theme_song")
local LEGACY_CUSTOM_DIR = norm_path(join(norm_path(millennium.steam_path()), "millennium", "game-theme-song-custom"))
local LEGACY_CUSTOM_FILE = join(LEGACY_CUSTOM_DIR, "custom.json")
local LEGACY_COLLECTION_NAME = "game-theme-song-collection.gtscollection"
local LOOPBACK_BASE = "https://steamloopback.host/game_theme_song/"
local CONFIG_VERSION = 14

local DEFAULT_SETTINGS = {
    config_version = CONFIG_VERSION,
    enabled = true,
    volume = 0.35,
    fade_seconds = 1.5,
    search_suffix = " theme song",
    loop = true,
    max_seconds = 0,
    stop_on_launch = true,
    manual_search = true,
    confirm_before_download = true,
    fallback_file = "",
    fallback_title = "",
    fallback_ts = 0,
    localized = true,
}

local cache = {}
local settings = {}
local custom = {}
local app_names = {}
local ignored = {}

local MAX_JSON_BYTES = 1 * 1024 * 1024
local MAX_JSON_DEPTH = 32
local MAX_HTTP_BYTES = 3 * 1024 * 1024
local MAX_TITLE_LEN = 200
local MAX_LIST_ITEMS = 500

local function utf8_find_invalid(s, start)
    local i, n = start or 1, #s
    local byte = string.byte
    while i <= n do
        local c = byte(s, i)
        if c < 0x80 then
            i = i + 1
        elseif c >= 0xC2 and c <= 0xDF then
            local c2 = byte(s, i + 1)
            if not c2 or c2 < 0x80 or c2 > 0xBF then return i end
            i = i + 2
        elseif c >= 0xE0 and c <= 0xEF then
            local c2, c3 = byte(s, i + 1), byte(s, i + 2)
            if not c3 or c2 < 0x80 or c2 > 0xBF or c3 < 0x80 or c3 > 0xBF
                or (c == 0xE0 and c2 < 0xA0) or (c == 0xED and c2 >= 0xA0) then
                return i
            end
            i = i + 3
        elseif c >= 0xF0 and c <= 0xF4 then
            local c2, c3, c4 = byte(s, i + 1), byte(s, i + 2), byte(s, i + 3)
            if not c4 or c2 < 0x80 or c2 > 0xBF or c3 < 0x80 or c3 > 0xBF
                or c4 < 0x80 or c4 > 0xBF
                or (c == 0xF0 and c2 < 0x90) or (c == 0xF4 and c2 > 0x8F) then
                return i
            end
            i = i + 4
        else
            return i
        end
    end
    return nil
end

local function to_valid_utf8(s)
    if type(s) ~= "string" then return s end
    local bad = utf8_find_invalid(s, 1)
    if not bad then return s end
    local out, pos, n = {}, 1, #s
    local repl = "\239\191\189"
    while bad do
        if bad > pos then out[#out + 1] = s:sub(pos, bad - 1) end
        out[#out + 1] = repl
        pos = bad + 1
        if pos > n then
            bad = nil
        else
            bad = utf8_find_invalid(s, pos)
        end
    end
    if pos <= n then out[#out + 1] = s:sub(pos) end
    return table.concat(out)
end

local function sanitize_text(s, max_len)
    s = to_valid_utf8(tostring(s or "")):gsub("[%z\1-\8\11\12\14-\31\127]", "")
    max_len = max_len or MAX_TITLE_LEN
    if #s > max_len then s = s:sub(1, max_len) end
    return s
end

local function cap_body(body)
    if type(body) == "string" and #body > MAX_HTTP_BYTES then
        return body:sub(1, MAX_HTTP_BYTES)
    end
    return body
end

local function json_safe_to_decode(str, max_depth)
    if type(str) ~= "string" then return false end
    local n = #str
    if n == 0 or n > MAX_JSON_BYTES then return false end
    local i = 1
    while i <= n do
        local c = str:byte(i)
        if c == 32 or c == 9 or c == 10 or c == 13 then i = i + 1 else break end
    end
    if i > n then return false end
    local first = str:byte(i)
    if first ~= 123 and first ~= 91 then return false end
    local depth, in_str = 0, false
    while i <= n do
        local c = str:byte(i)
        if in_str then
            if c == 92 then i = i + 1
            elseif c == 34 then in_str = false end
        elseif c == 34 then in_str = true
        elseif c == 123 or c == 91 then
            depth = depth + 1
            if depth > max_depth then return false end
        elseif c == 125 or c == 93 then
            depth = depth - 1
            if depth < 0 then return false end
        end
        i = i + 1
    end
    if in_str or depth ~= 0 then return false end
    return true
end

local function presanitize_json(str)
    str = to_valid_utf8(str)
    local out, i, n = {}, 1, #str
    local function unicode_escape(pos)
        if str:sub(pos, pos) ~= "\\" or str:sub(pos + 1, pos + 1):lower() ~= "u" then return nil end
        local hex = str:sub(pos + 2, pos + 5)
        if #hex ~= 4 or not hex:match("^%x%x%x%x$") then return nil end
        return tonumber(hex, 16), pos + 6
    end
    while i <= n do
        if str:byte(i) ~= 92 then
            out[#out + 1] = str:sub(i, i)
            i = i + 1
        else
            local run_end = i
            while run_end <= n and str:byte(run_end) == 92 do run_end = run_end + 1 end
            local slash_count = run_end - i
            local escape_pos = run_end - 1
            local code, code_end
            if slash_count % 2 == 1 then code, code_end = unicode_escape(escape_pos) end
            if code then
                if escape_pos > i then out[#out + 1] = str:sub(i, escape_pos - 1) end
                if code >= 55296 and code <= 56319 then
                    local low, low_end = unicode_escape(code_end)
                    if low and low >= 56320 and low <= 57343 then
                        out[#out + 1] = str:sub(escape_pos, low_end - 1)
                        i = low_end
                    else
                        out[#out + 1] = "\\uFFFD"
                        i = code_end
                    end
                elseif code >= 56320 and code <= 57343 then
                    out[#out + 1] = "\\uFFFD"
                    i = code_end
                else
                    out[#out + 1] = str:sub(escape_pos, code_end - 1)
                    i = code_end
                end
            else
                out[#out + 1] = str:sub(i, run_end - 1)
                i = run_end
            end
        end
    end
    return table.concat(out)
end

local raw_json_decode = json.decode

local function safe_decode(str)
    if not str or str == "" then return nil end
    str = presanitize_json(str)
    if not json_safe_to_decode(str, MAX_JSON_DEPTH) then
        return nil
    end
    local ok, val = pcall(raw_json_decode, str)
    if not ok then
        return nil
    end
    return val
end

local function safe_encode(val)
    local ok, res = pcall(json.encode, val)
    if not ok then
        return nil
    end
    return res
end

local gts_unpack = table.unpack or unpack

local function deep_safe(v, depth)
    local t = type(v)
    if t == "string" then
        return (to_valid_utf8(v):gsub("%z", ""))
    elseif t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return 0 end
        return v
    elseif t == "boolean" then
        return v
    elseif t == "table" then
        if depth >= MAX_JSON_DEPTH then return nil end
        local out = {}
        for k, val in pairs(v) do
            local kt = type(k)
            local nk = nil
            if kt == "string" then nk = (to_valid_utf8(k):gsub("%z", ""))
            elseif kt == "number" then if k == k and k ~= math.huge and k ~= -math.huge then nk = k end end
            if nk ~= nil then
                local nv = deep_safe(val, depth + 1)
                if nv ~= nil then out[nk] = nv end
            end
        end
        return out
    end
    return nil
end

local function native_string(s, max)
    s = to_valid_utf8(tostring(s)):gsub("%z", "")
    if max and #s > max then s = s:sub(1, max) end
    return s
end

local function native_url(u)
    u = to_valid_utf8(tostring(u)):gsub("[%z\1-\31\127]", "")
    if #u > 4096 then u = u:sub(1, 4096) end
    return u
end

do
    local _encode = json.encode
    json.encode = function(v) return _encode(deep_safe(v, 0)) end
    json.decode = function(s)
        if type(s) == "string" then s = presanitize_json(s) end
        return raw_json_decode(s)
    end
end

if http then
    if type(http.request) == "function" then
        local _r = http.request
        http.request = function(url, opts) return _r(native_url(url), opts) end
    end
    if type(http.download) == "function" then
        local _d = http.download
        http.download = function(url, path, opts) return _d(native_url(url), native_string(path), opts) end
    end
end

if fs then
    local function wrap_path1(name)
        if type(fs[name]) == "function" then
            local orig = fs[name]
            fs[name] = function(p, ...) return orig(native_string(p), ...) end
        end
    end
    wrap_path1("list"); wrap_path1("exists"); wrap_path1("remove"); wrap_path1("create_directories")
    if type(fs.copy) == "function" then
        local _c = fs.copy
        fs.copy = function(a, b, ...) return _c(native_string(a), native_string(b), ...) end
    end
end

if type(logger) == "table" then
    for _, m in ipairs({ "info", "warn", "error", "debug", "trace", "log" }) do
        if type(logger[m]) == "function" then
            local orig = logger[m]
            logger[m] = function(...)
                local n = select("#", ...)
                local args = { ... }
                for i = 1, n do
                    if type(args[i]) == "string" then args[i] = native_string(args[i], 4000) end
                end
                return orig(gts_unpack(args, 1, n))
            end
        end
    end
end

if utils and type(utils.url_encode) == "function" then
    local _u = utils.url_encode
    utils.url_encode = function(t) return _u(native_string(t)) end
end

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

local function write_file(path, data)
    local f = io.open(path, "wb")
    if not f then return false end
    local wrote = f:write(data)
    local closed = f:close()
    return wrote ~= nil and closed ~= nil
end

local function copy_file(src, dst)
    local f = io.open(src, "rb")
    if not f then return false end
    local data = f:read("*a")
    f:close()
    if not data then return false end
    return write_file(dst, data)
end

local function write_file_atomic(path, data)
    local tmp = path .. ".tmp"
    if not write_file(tmp, data) then return false end
    pcall(os.remove, path)
    if not os.rename(tmp, path) then
        pcall(os.remove, tmp)
        return write_file(path, data)
    end
    return true
end

local function write_file_atomic_preserve(path, data)
    local suffix = tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
    local tmp = path .. "." .. suffix .. ".tmp"
    local backup = path .. "." .. suffix .. ".bak"
    if not write_file(tmp, data) then return false end
    local had_previous = read_file(path) ~= nil
    if had_previous and not os.rename(path, backup) then
        pcall(os.remove, tmp)
        return false
    end
    if not os.rename(tmp, path) then
        if had_previous then pcall(os.rename, backup, path) end
        pcall(os.remove, tmp)
        return false
    end
    if had_previous then pcall(os.remove, backup) end
    return true
end

local function file_size(path)
    local f = io.open(path, "rb")
    if not f then return 0 end
    local size = f:seek("end") or 0
    f:close()
    return size
end

local function merge_defaults(target, defaults)
    for k, v in pairs(defaults) do
        if target[k] == nil then target[k] = v end
    end
    return target
end

local function scrub_state(tbl)
    if type(tbl) ~= "table" then return {} end
    return deep_safe(tbl, 0) or {}
end

local function load_state()
    local ok_c = pcall(function()
        cache = scrub_state(safe_decode(read_file(CACHE_FILE)) or {})
    end)
    if not ok_c or type(cache) ~= "table" then cache = {}; pcall(os.remove, CACHE_FILE) end

    local ok_u = pcall(function()
        custom = scrub_state(safe_decode(read_file(CUSTOM_FILE)) or {})
    end)
    if not ok_u or type(custom) ~= "table" then custom = {}; pcall(os.remove, CUSTOM_FILE) end
    local ok_i = pcall(function()
        ignored = scrub_state(safe_decode(read_file(IGNORE_FILE)) or {})
    end)
    if not ok_i or type(ignored) ~= "table" then ignored = {}; pcall(os.remove, IGNORE_FILE) end

local ok_n = pcall(function()
    app_names = scrub_state(safe_decode(read_file(NAMES_FILE)) or {})
end)
if not ok_n or type(app_names) ~= "table" then app_names = {}; pcall(os.remove, NAMES_FILE) end

local ok_s = pcall(function()
        local loaded = safe_decode(read_file(CONFIG_FILE)) or {}
        if type(loaded) ~= "table" then loaded = {} end
        if (loaded.config_version or 0) < 14 then
    loaded.confirm_before_download = true
end
if (loaded.config_version or 0) < CONFIG_VERSION then loaded.config_version = CONFIG_VERSION end
        settings = merge_defaults(loaded, DEFAULT_SETTINGS)
    end)
    if not ok_s or type(settings) ~= "table" then
        settings = merge_defaults({}, DEFAULT_SETTINGS)
        pcall(os.remove, CONFIG_FILE)
    end
end

local function save_cache()
    local s = safe_encode(cache); if s then write_file_atomic(CACHE_FILE, s) end
end

local function save_settings()
    local s = safe_encode(settings); if s then write_file_atomic(CONFIG_FILE, s) end
end

local function save_custom()
    local s = safe_encode(custom); if s then return write_file_atomic_preserve(CUSTOM_FILE, s) end
    return false
end
local function save_ignored()
    local s = safe_encode(ignored); if s then write_file_atomic(IGNORE_FILE, s) end
end
local function save_app_names()
    local s = safe_encode(app_names); if s then write_file_atomic(NAMES_FILE, s) end
end

local function cleanup_legacy_worker()
    for _, path in ipairs({
        join(PLUGIN_DIR, "yt-dlp.exe"),
        join(PLUGIN_DIR, "yt-dlp.exe.part"),
        join(PLUGIN_DIR, "queue", "worker.alive"),
        join(PLUGIN_DIR, "queue", "ytdlp-download.done"),
        join(PLUGIN_DIR, "queue", "ytdlp-install.ps1"),
        join(PLUGIN_DIR, "queue", "worker.expected_version"),
    }) do
        pcall(os.remove, path)
    end
end

local b64chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

local function base64_encode(input)
    input = tostring(input or "")
    local out = {}
    local out_i = 1
    for i = 1, #input, 3 do
        local b1 = input:byte(i) or 0
        local b2 = input:byte(i + 1)
        local b3 = input:byte(i + 2)
        local n = b1 * 65536 + (b2 or 0) * 256 + (b3 or 0)
        out[out_i] = b64chars:sub(math.floor(n / 262144) % 64 + 1, math.floor(n / 262144) % 64 + 1)
        out_i = out_i + 1
        out[out_i] = b64chars:sub(math.floor(n / 4096) % 64 + 1, math.floor(n / 4096) % 64 + 1)
        out_i = out_i + 1
        if b2 then
            out[out_i] = b64chars:sub(math.floor(n / 64) % 64 + 1, math.floor(n / 64) % 64 + 1)
        else
            out[out_i] = "="
        end
        out_i = out_i + 1
        if b3 then
            out[out_i] = b64chars:sub(n % 64 + 1, n % 64 + 1)
        else
            out[out_i] = "="
        end
        out_i = out_i + 1
    end
    return table.concat(out)
end

local b64lookup = {}
for i = 1, #b64chars do b64lookup[b64chars:sub(i, i)] = i - 1 end

local function base64_decode(data)
    data = tostring(data or "")
    local prefix = data:match("^data:[^,]*,")
    if prefix then data = data:sub(#prefix + 1) end
    local parts, out, n = {}, {}, 0
    local acc, accbits = 0, 0
    for i = 1, #data do
        local v = b64lookup[data:sub(i, i)]
        if v then
            acc = acc * 64 + v
            accbits = accbits + 6
            if accbits >= 8 then
                accbits = accbits - 8
                n = n + 1
                out[n] = string.char(math.floor(acc / (2 ^ accbits)) % 256)
                acc = acc % (2 ^ accbits)
                if n >= 8192 then
                    parts[#parts + 1] = table.concat(out, "", 1, n)
                    out, n = {}, 0
                end
            end
        end
    end
    if n > 0 then parts[#parts + 1] = table.concat(out, "", 1, n) end
    return table.concat(parts)
end

local function url_encode(text)
    if utils and utils.url_encode then return utils.url_encode(text) end
    return tostring(text):gsub("[^%w%-_%.~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
end

local function http_available()
    return http ~= nil and http.request ~= nil
end

local latin_fold = {}
do
    local groups = {
        { 128, 133, "a" }, { 134, 134, "ae" }, { 135, 135, "c" }, { 136, 139, "e" }, { 140, 143, "i" },
        { 145, 145, "n" }, { 146, 150, "o" }, { 152, 152, "o" }, { 153, 156, "u" }, { 157, 157, "y" }, { 159, 159, "ss" },
        { 160, 165, "a" }, { 166, 166, "ae" }, { 167, 167, "c" }, { 168, 171, "e" }, { 172, 175, "i" },
        { 177, 177, "n" }, { 178, 182, "o" }, { 184, 184, "o" }, { 185, 188, "u" }, { 189, 189, "y" }, { 191, 191, "y" },
    }
    for _, g in ipairs(groups) do
        for b = g[1], g[2] do latin_fold[string.char(195, b)] = g[3] end
    end
end

local function fold_latin(text)
    return (tostring(text):gsub("\195[\128-\191]", latin_fold))
end

local function norm_words(text)
    local t = fold_latin(text):lower():gsub("[^%w]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return " " .. t .. " "
end

local EDITION_PHRASES = {
    "game of the year edition", "game of the year", "goty edition", "goty",
    "digital deluxe edition", "deluxe edition", "premium edition", "definitive edition",
    "complete edition", "enhanced edition", "special edition", "ultimate edition",
    "anniversary edition", "legendary edition", "collector's edition", "collectors edition",
    "gold edition", "standard edition", "vr edition", "director's cut", "directors cut",
    "hd remaster", "remastered", "remaster", "redux",
}

local function clean_game_name(name)
    local s = tostring(name):gsub("\226\132\162", ""):gsub("\194\174", ""):gsub("\194\169", ""):gsub("\226\128\153", "'"):lower()
    for _, p in ipairs(EDITION_PHRASES) do
        s = s:gsub("%f[%w]" .. p .. "%f[%W]", " ")
    end
    s = s:gsub("[%s:%-]+$", "")
    s = s:gsub("%s+", " "):gsub("^%s+", "")
    return s
end

local function needs_english_name(name)
    local s = fold_latin(clean_game_name(name))
    s = s:gsub("\194[\128-\191]", ""):gsub("\226[\128-\131][\128-\191]", "")
    if s:find("[\128-\255]") then return true end
    local _, letters = s:gsub("%a", "")
    return letters < 4
end

local function name_variants(game_name)
    local variants, seen = {}, {}
    local function add(v)
        if v and #v > 2 and not seen[v] then seen[v] = true; variants[#variants + 1] = v end
    end
    local cleaned = clean_game_name(game_name)
    add(cleaned)
    add(cleaned:match("^(.-)%s*:") or cleaned:match("^(.-)%s+%-%s"))
    add(cleaned:match(":%s*(.+)$"))
    add((tostring(game_name):gsub("\226\132\162", ""):gsub("\194\174", ""):gsub("\194\169", "")))
    return variants
end

local GOOD_WORDS = {
    { "main theme", 45 },
    { "main menu", 40 },
    { "menu theme", 40 },
    { "title screen", 30 },
    { "theme", 30 },
    { "soundtrack", 25 },
    { "ost", 25 },
    { "menu", 15 },
    { "music", 10 },
}

local BAD_WORDS = {
    "remix", "cover", "covers", "slowed", "reverb", "nightcore", "8d", "bass boosted",
    "1 hour", "10 hours", "live", "reaction", "piano", "guitar", "violin",
    "rock version", "metal version", "orchestral version", "acoustic version",
    "lofi", "lo fi", "shorts", "tutorial", "how to", "ranking",
    "music box", "8 bit", "16 bit", "chiptune", "acapella", "karaoke", "type beat",
    "sped up", "fan made", "fanmade", "megamix", "medley", "mashup", "gameplay",
    "playthrough", "walkthrough", "let s play", "college assignment",
}

local ROMAN_VALUE = {
    v = 5, x = 10, ii = 2, iii = 3, iv = 4, vi = 6, vii = 7, viii = 8, ix = 9,
    xi = 11, xii = 12, xiii = 13, xiv = 14, xv = 15, xvi = 16, xvii = 17, xviii = 18, xix = 19, xx = 20,
}

local NUMBER_LABELS = {
    part = true, vol = true, volume = true, episode = true, ep = true, track = true,
    disc = true, disk = true, cd = true, side = true, act = true, chapter = true,
    season = true, level = true, stage = true, update = true, world = true, dlc = true,
}

local SEQUEL_PHRASES = { " sequel ", " prequel ", " pre sequel ", " presequel " }

local RIPPER_PREFIXES = { "yt1s%.com", "y2mate%.com", "y2mate%.nu", "ytmp3%.cc", "ytmp3%.nu" }
local TITLE_EXTS = { mp3 = true, wav = true, m4a = true, flac = true, ogg = true, opus = true, webm = true, wma = true, aac = true }

local function clean_title(text)
    local s = tostring(text or "")
    local low = s:lower()
    for _, p in ipairs(RIPPER_PREFIXES) do
        local rest = low:match("^%s*" .. p .. "%s*%-%s*(.+)$")
        if rest then
            s = s:sub(#s - #rest + 1)
            break
        end
    end
    local stem, ext = s:match("^(.-)%.([%w]+)$")
    if stem and TITLE_EXTS[ext:lower()] then s = stem end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local GENERIC_WORDS = {
    the = true, ["and"] = true, of = true, a = true, s = true, official = true, original = true, ost = true,
    game = true, video = true, hd = true, remastered = true, ps2 = true, ps3 = true, ps4 = true, ps5 = true,
    pc = true, xbox = true, switch = true, nintendo = true,
}

local function is_filler(w, game_values, known)
    if known[w] then return true end
    if GENERIC_WORDS[w] then return true end
    local n = w:match("^%d+$") and tonumber(w)
    return n ~= nil and (n == 1 or ((n >= 1900 and n <= 2099) or game_values[n] == true))
end

local function score_candidate(c, game_name, full_name)
    local title = norm_words(c.title or "")
    local game_norm = norm_words(game_name)
    local full_norm = full_name and norm_words(full_name) or game_norm
    local score = 0
    local words, hits = 0, 0
    local game_tokens, game_values, known = {}, {}, {}
    for w in game_norm:gmatch("%S+") do
        words = words + 1
        if title:find(" " .. w .. " ", 1, true) then hits = hits + 1 end
        game_tokens[w] = true
        known[w] = true
        local v = w:match("^%d+$") and tonumber(w) or ROMAN_VALUE[w]
        if v then game_values[v] = true end
    end
    c.words = words
    c.hits = hits
    if words > 0 then
        score = score + math.floor(60 * hits / words)
        if hits == words then score = score + 40 end
    end
    if full_norm ~= game_norm then
        local full_words, full_hits = 0, 0
        for w in full_norm:gmatch("%S+") do
            full_words = full_words + 1
            known[w] = true
            if title:find(" " .. w .. " ", 1, true) then full_hits = full_hits + 1 end
        end
        if full_words > 0 then score = score + math.floor(15 * full_hits / full_words) end
    end
    local needle = game_norm:match("^%s*(.-)%s*$")
    if needle ~= "" and title:find(needle, 1, true) then
        score = score + 45
        c.exact = true
        if title:sub(2, #needle + 1) == needle then
            score = score + 25
            c.start = true
        end
        local name_at = title:find(needle, 1, true)
        local keyword_at = #title
        for _, g in ipairs(GOOD_WORDS) do
            local p = title:find(" " .. g[1] .. " ", name_at + #needle - 1, true)
            if p and p < keyword_at then keyword_at = p end
        end
        local extra = 0
        for w in title:sub(1, name_at - 1):gmatch("%S+") do
            if not is_filler(w, game_values, known) then extra = extra + 1 end
        end
        for w in title:sub(name_at + #needle, keyword_at):gmatch("%S+") do
            if not is_filler(w, game_values, known) then extra = extra + 1 end
        end
        if extra > 3 then extra = 3 end
        score = score - 20 * extra
    elseif words >= 2 and hits < words then
        score = score - math.floor(150 * (words - hits) / words)
    end
    if c.genre and tostring(c.genre):lower():find("soundtrack", 1, true) then
        score = score + 10
    end
    if (tonumber(c.plays) or 0) >= 50000 then
        score = score + 10
    elseif (tonumber(c.plays) or 0) >= 5000 then
        score = score + 5
    end
    if c.hls_api and not c.stream_api then score = score - 4 end
    local marks, prev = 0, ""
    for w in title:gmatch("%S+") do
        if not game_tokens[w] and not NUMBER_LABELS[prev] then
            local v = w:match("^%d+$") and tonumber(w) or ROMAN_VALUE[w]
            if v and v >= 2 and v <= 99 and not game_values[v] then marks = marks + 1 end
        end
        prev = w
    end
    for _, phrase in ipairs(SEQUEL_PHRASES) do
        if title:find(phrase, 1, true) and not game_norm:find(phrase, 1, true) then
            marks = marks + 1
            break
        end
    end
    if marks > 0 then
        score = score - 25 * marks
        c.sequel = true
    end
    for _, g in ipairs(GOOD_WORDS) do
        if title:find(" " .. g[1] .. " ", 1, true) then
            score = score + g[2]
            c.theme = true
            break
        end
    end
    for _, b in ipairs(BAD_WORDS) do
        if title:find(" " .. b .. " ", 1, true) then
            score = score - 100
            c.bad = true
        end
    end
    local sec = c.seconds
    if not sec then score = score - 10
    elseif sec < 60 then score = score - 80
    elseif sec <= 600 then score = score + 25
    elseif sec <= 1200 then score = score + 5
    else score = score - 40 end
    return score
end

local function candidate_rank(c)
    if c.bad then return 2 end
    if c.sequel then return 1 end
    return 0
end

local function order_candidates(candidates, game_name, full_name)
    for _, c in ipairs(candidates) do c.score = score_candidate(c, game_name, full_name) end
    table.sort(candidates, function(a, b)
        local ra, rb = candidate_rank(a), candidate_rank(b)
        if ra ~= rb then return ra < rb end
        if (a.score or 0) ~= (b.score or 0) then return (a.score or 0) > (b.score or 0) end
        if (a.exact or false) ~= (b.exact or false) then return (a.exact or false) end
        if (a.plays or 0) ~= (b.plays or 0) then return (a.plays or 0) > (b.plays or 0) end
        return (a.title or "") < (b.title or "")
    end)
    return candidates
end

local function build_exclude(exclude)
    local set = {}
    if type(exclude) == "string" and exclude ~= "" then exclude = safe_decode(exclude) end
    if type(exclude) == "table" then
        for _, title in ipairs(exclude) do
            if type(title) == "string" and title ~= "" then
                set[norm_words(title)] = true
            end
        end
    end
    return set
end

local function is_excluded(exclude_set, title)
    if not exclude_set then return false end
    return exclude_set[norm_words(title or "")] == true
end

local AUDIO_EXTS = { "webm", "m4a", "mp3", "ogg", "wav", "flac" }

local function looks_like_audio(path)
    local f = io.open(path, "rb")
    if not f then return false, "unreadable" end
    local head = f:read(16) or ""
    f:close()
    if #head < 4 then return false, "too_short" end
    local sig3, sig4 = head:sub(1, 3), head:sub(1, 4)
if sig3 == "ID3" or sig4 == "OggS" or sig4 == "fLaC" or sig4 == "RIFF" then return true end
if #head >= 8 and head:sub(5, 8) == "ftyp" then return true end
if sig4 == "\26\69\223\163" then return true end
    local b1, b2 = head:byte(1, 2)
    if b1 == 255 and b2 and b2 >= 224 then return true end
    return false, head:gsub("%c", "."):sub(1, 16)
end

local function download_file(key, ext, url, ua, headers)
    if not fs or not http or not http.download then return nil, "download_unsupported" end
    pcall(fs.create_directories, AUDIO_DIR)
    local filename = key .. "." .. ext
    local path = join(AUDIO_DIR, filename)
    for _, e in ipairs(AUDIO_EXTS) do
        if e ~= ext then pcall(fs.remove, join(AUDIO_DIR, key .. "." .. e)) end
    end
    local result, err = http.download(url, path, { timeout = 180, user_agent = ua, headers = headers })
    if not result or not result.success or result.status ~= 200 or (result.bytes_written or 0) <= 0 then
        pcall(fs.remove, path)
        local detail = err or (result and ("status_" .. tostring(result.status))) or "unknown"
        return nil, "download_failed: " .. tostring(detail)
    end
    if (result.bytes_written or 0) < 16384 then
        pcall(fs.remove, path)
        return nil, "download_too_small"
    end
    local valid, head = looks_like_audio(path)
    if not valid then
        pcall(fs.remove, path)
        logger:error("downloaded file is not audio (head=" .. tostring(head) .. ", bytes=" .. tostring(result.bytes_written) .. ") url=" .. tostring(url))
        return nil, "not_audio"
    end
    return filename, nil
end

local LOCAL_EXTS = { mp3 = true, ogg = true, m4a = true, flac = true, wav = true }
local LOCAL_DIR_HINTS = { "music", "bgm", "soundtrack", "ost", "audio" }
local LOCAL_NAME_SCORES = {
    { "main theme", 60 }, { "maintheme", 60 }, { "main menu", 50 }, { "mainmenu", 50 },
    { "title screen", 48 }, { "titlescreen", 48 }, { "theme", 45 }, { "title", 40 },
    { "menu", 32 }, { "opening", 20 }, { "intro", 18 }, { "main", 16 },
}
local LOCAL_BAD_WORDS = { "sfx", "effect", "voice", "ambient", "ambience", "footstep", "trailer", "credits", "jingle", "stinger" }

local function vdf_unescape(v)
    return (tostring(v):gsub("\\\\", "\\"))
end

local _libs_cache, _libs_cache_ts = nil, 0
local function steam_libraries()
    local now = os.time()
    if _libs_cache and (now - _libs_cache_ts) < 60 then return _libs_cache end
    local libs, seen = {}, {}
    local function add(p)
        p = norm_path(p)
        local lower = p:lower()
        if #p > 2 and not seen[lower] and fs.exists(join(p, "steamapps")) then
            seen[lower] = true
            libs[#libs + 1] = p
        end
    end
    local root = norm_path(millennium.steam_path())
    add(root)
    local body = read_file(join(root, "steamapps", "libraryfolders.vdf"))
    if body then
        for p in body:gmatch('"path"%s*"([^"]*)"') do add(vdf_unescape(p)) end
    end
    _libs_cache, _libs_cache_ts = libs, now
    return libs
end

local function find_install_dir(key)
    for _, lib in ipairs(steam_libraries()) do
        local manifest = read_file(join(lib, "steamapps", "appmanifest_" .. key .. ".acf"))
        if manifest then
            local dir = manifest:match('"installdir"%s*"([^"]*)"')
            if dir and dir ~= "" then
                local full = join(lib, "steamapps", "common", vdf_unescape(dir))
                if fs.exists(full) then return full end
            end
        end
    end
    return nil
end

local function collect_audio_files(root, max_depth, max_entries)
    local results = {}
    local queue = { { path = root, depth = 0 } }
    local qi, scanned = 1, 0
    while qi <= #queue do
        local item = queue[qi]
        qi = qi + 1
        local entries = fs.list(item.path)
        if type(entries) == "table" then
            for _, e in ipairs(entries) do
                scanned = scanned + 1
                if scanned > max_entries then return results end
                if e.is_directory then
                    if item.depth < max_depth then queue[#queue + 1] = { path = e.path, depth = item.depth + 1 } end
                elseif e.is_file then
                    local ext = tostring(e.name):match("%.(%w+)$")
                    ext = ext and ext:lower()
                    if ext and LOCAL_EXTS[ext] then
                        local size = tonumber(e.size) or 0
                        if size >= 300 * 1024 and size <= 60 * 1024 * 1024 then
                            results[#results + 1] = { path = tostring(e.path), name = tostring(e.name), rel = tostring(e.path):sub(#root + 2) }
                        end
                    end
                end
            end
        end
    end
    return results
end

local function score_local_file(rel)
    local words = " " .. rel:lower():gsub("[^%w]+", " ") .. " "
    local score = 0
    for _, entry in ipairs(LOCAL_NAME_SCORES) do
        if words:find(" " .. entry[1] .. " ", 1, true) then score = score + entry[2]; break end
    end
    for _, b in ipairs(LOCAL_BAD_WORDS) do
        if words:find(" " .. b .. " ", 1, true) then score = score - 60 end
    end
    for _, h in ipairs(LOCAL_DIR_HINTS) do
        if words:find(" " .. h .. " ", 1, true) then score = score + 8; break end
    end
    return score
end

local mem_cache = { soundtrack = {}, khinsider = {}, track_mp3 = {}, ia = {} }

local function pick_soundtrack_track(game_name)
    local target = norm_words(clean_game_name(game_name)):gsub("^%s+", ""):gsub("%s+$", "")
    if #target < 3 then return nil end
    local now = os.time()
    local cached = mem_cache.soundtrack[target]
    if cached and (now - cached.ts) < 90 then
        if cached.value == false then return nil end
        return cached.value
    end
    local found = nil
    for _, lib in ipairs(steam_libraries()) do
        local entries = fs.list(join(lib, "steamapps", "music"))
        if type(entries) == "table" then
            for _, e in ipairs(entries) do
                if e.is_directory and norm_words(tostring(e.name)):find(target, 1, true) then
                    local files = collect_audio_files(tostring(e.path), 3, 2000)
                    local best, best_score
                    for _, f in ipairs(files) do
                        local sc = score_local_file(f.rel)
                        if f.name:match("^%D*0?1[%.%s%-_]") then sc = sc + 12 end
                        if not best or sc > best_score or (sc == best_score and f.name < best.name) then best, best_score = f, sc end
                    end
                    if best then found = best; break end
                end
            end
        end
        if found then break end
    end
    mem_cache.soundtrack[target] = { value = found or false, ts = now }
    return found
end

local function pick_install_track(dir)
    local files = collect_audio_files(dir, 4, 6000)
    local best, best_score
    for _, f in ipairs(files) do
        local sc = score_local_file(f.rel)
        if sc >= 16 and (not best or sc > best_score or (sc == best_score and f.path < best.path)) then
            best, best_score = f, sc
        end
    end
    return best
end

local function local_resolve(game_name, key, exclude_set, dl_base)
    if not (fs and fs.list and fs.copy and fs.exists) then return nil, "local_unsupported" end
    dl_base = dl_base or key
    local picked = pick_soundtrack_track(game_name)
    if not picked then
        local dir = find_install_dir(key)
        if dir then picked = pick_install_track(dir) end
    end
    if not picked then return nil, "no_local_audio" end
    local picked_title = (tostring(picked.name):gsub("%.%w+$", ""))
    if is_excluded(exclude_set, picked_title) then return nil, "local_excluded" end
    local ext = tostring(picked.name):match("%.(%w+)$")
    if not ext then return nil, "no_local_audio" end
    ext = ext:lower()
    pcall(fs.create_directories, AUDIO_DIR)
    for _, e in ipairs(AUDIO_EXTS) do
        if e ~= ext then pcall(fs.remove, join(AUDIO_DIR, dl_base .. "." .. e)) end
    end
    local copied = fs.copy(picked.path, join(AUDIO_DIR, dl_base .. "." .. ext))
    if not copied then return nil, "local_copy_failed" end
    return { file = dl_base .. "." .. ext, title = (tostring(picked.name):gsub("%.%w+$", "")) }
end

local KHINSIDER_BASE = "https://downloads.khinsider.com"
local BROWSER_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
local KH_HEADERS = {
    ["accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    ["accept-language"] = "en-US,en;q=0.9",
    ["sec-fetch-mode"] = "navigate",
    ["sec-fetch-site"] = "same-origin",
    ["upgrade-insecure-requests"] = "1",
}

local function khinsider_get(url, referer)
    local headers = {}
    for k, v in pairs(KH_HEADERS) do headers[k] = v end
    if referer then headers["referer"] = referer end
    local resp, err = http.request(url, { method = "GET", timeout = 20, user_agent = BROWSER_UA, headers = headers })
    if resp and resp.status == 200 and resp.body then return cap_body(resp.body), nil end
    return nil, tostring(err or (resp and resp.status) or "no_response")
end

local function khinsider_pick_album(body, game_name)
    local albums, seen = {}, {}
    for href, title in body:gmatch('<a href="(/game%-soundtracks/album/[^"]+)">([^<]+)</a>') do
        if not seen[href] then
            seen[href] = true
            albums[#albums + 1] = { href = href, title = title }
        end
    end
    if #albums == 0 then return nil end
    local target = norm_words(game_name)
    local best, best_score = nil, 0
    for i, a in ipairs(albums) do
        local t = norm_words(a.title)
        local score = 0
        if t == target then score = 1000
        elseif t:find(target, 1, true) then score = 500 end
        if score > 0 then
            local lt = a.title:lower()
            if lt:find("sound effects", 1, true) or lt:find("concert", 1, true) or lt:find("remix", 1, true) then
                score = score - 400
            end
            score = score - i
        end
        if score > best_score then best, best_score = a, score end
    end
    return best
end

local function khinsider_pick_tracks(body)
    local tracks, seen = {}, {}
    for href, name in body:gmatch('<td class="clickable%-row"><a href="(/game%-soundtracks/album/[^"]+%.mp3)">([^<]+)</a>') do
        if not seen[href] then
            seen[href] = true
            local n = " " .. tostring(name):lower() .. " "
            local score = 0
            if n:find("main theme", 1, true) then score = 50
            elseif n:find("theme", 1, true) then score = 40
            elseif n:find("main menu", 1, true) then score = 35
            elseif n:find("title", 1, true) then score = 25
            elseif n:find("menu", 1, true) then score = 20 end
            score = score - #tracks
            tracks[#tracks + 1] = { href = href, name = name, score = score }
        end
    end
    if #tracks == 0 then return nil end
    table.sort(tracks, function(a, b)
        if (a.score or 0) ~= (b.score or 0) then return (a.score or 0) > (b.score or 0) end
        return a.name < b.name
    end)
    return tracks
end

local function khinsider_resolve(game_name, key, exclude_set, dl_base)
    dl_base = dl_base or key
    if not http_available() then return nil, "http_module_missing" end
    local query = tostring(game_name):gsub("\226\132\162", ""):gsub("\194\174", ""):gsub("\194\169", "")
    local now = os.time()
    local search_url = KHINSIDER_BASE .. "/search?search=" .. url_encode(query)
    local album, tracks
    local cached = mem_cache.khinsider[query]
    if cached and (now - cached.ts) < 180 then
        album, tracks = cached.album, cached.tracks
    else
        local body, err = khinsider_get(search_url, KHINSIDER_BASE)
        if not body then return nil, "khinsider_search_failed: " .. tostring(err) end
        album = khinsider_pick_album(body, query)
        if not album then return nil, "khinsider_no_album" end
        local album_url = KHINSIDER_BASE .. album.href
        local album_body, aerr = khinsider_get(album_url, search_url)
        if not album_body then return nil, "khinsider_album_failed: " .. tostring(aerr) end
        tracks = khinsider_pick_tracks(album_body)
        if not tracks then return nil, "khinsider_no_tracks" end
        mem_cache.khinsider[query] = { album = album, tracks = tracks, ts = now }
    end
    local last_err = "khinsider_no_tracks"
    for _, track in ipairs(tracks) do
        local title = track.name .. " (" .. album.title .. ")"
        if not is_excluded(exclude_set, title) then
            local mp3 = mem_cache.track_mp3[track.href]
            if not mp3 then
                local track_url = KHINSIDER_BASE .. track.href
                local track_body, terr = khinsider_get(track_url, KHINSIDER_BASE .. album.href)
                if track_body then
                    mp3 = track_body:match('href="(https://[^"]+%.mp3)"')
                    if mp3 then mem_cache.track_mp3[track.href] = mp3 end
                else
                    last_err = "khinsider_track_failed: " .. tostring(terr)
                end
            end
            if mp3 then
                local filename, dl_err = download_file(dl_base, "mp3", mp3, BROWSER_UA, { ["referer"] = KHINSIDER_BASE .. track.href })
                if filename then return { file = filename, title = title }, nil end
                last_err = dl_err
            elseif last_err == "khinsider_no_tracks" then
                last_err = "khinsider_no_mp3_link"
            end
        end
    end
    return nil, last_err
end

local SC_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
local sc_client_id = nil

local IA_SEARCH = "https://archive.org/advancedsearch.php"
local IA_DL = "https://archive.org/download/"

local function ia_pick_item(docs, game_name)
    local target = norm_words(game_name)
    local best, best_score = nil, 0
    for _, d in ipairs(docs) do
        local t = norm_words(tostring(d.title or ""))
        local score = 0
        if t == target then
            score = 1000
        elseif t:find(target, 1, true) then
            score = 600
        else
            local words, hits = 0, 0
            for w in target:gmatch("%S+") do
                words = words + 1
                if t:find(" " .. w .. " ", 1, true) then hits = hits + 1 end
            end
            if words > 0 and hits == words then score = 300 end
        end
        if score > best_score then
            best, best_score = d, score
        end
    end
    return best
end

local function ia_pick_track(files, album_title)
    local tracks = {}
    for _, f in ipairs(files) do
        local n = tostring(f.name or "")
        if n:lower():match("%.mp3$") then
            local title = tostring(f.title or n:match("([^/]+)%.mp3$") or n)
            local lower = " " .. title:lower() .. " "
            local score = 0
            if lower:find("main theme", 1, true) then score = 50
            elseif lower:find("theme", 1, true) then score = 40
            elseif lower:find("main menu", 1, true) then score = 35
            elseif lower:find("title", 1, true) then score = 25
            elseif lower:find("menu", 1, true) then score = 20 end
            local len = tonumber(tostring(f.length or ""):match("^%d+")) or 0
            if len >= 60 and len <= 600 then score = score + 15 end
            local track_no = tonumber(tostring(f.track or "")) or 999
            score = score - math.min(track_no, 20)
            tracks[#tracks + 1] = { f = f, title = title, score = score }
        end
    end
    if #tracks == 0 then return nil end
    table.sort(tracks, function(a, b)
        if (a.score or 0) ~= (b.score or 0) then return (a.score or 0) > (b.score or 0) end
        return (a.f.name or "") < (b.f.name or "")
    end)
    local picked = tracks[1]
    return { file = picked.f, title = picked.title .. " (" .. tostring(album_title or "Internet Archive") .. ")" }
end

local function ia_resolve(game_name, key, exclude_set, dl_base)
    dl_base = dl_base or key
    if not http_available() then return nil, "http_module_missing" end
    local now = os.time()
    local cached = mem_cache.ia[game_name]
    if cached and (now - cached.ts) < 180 then
        if not cached.picked then return nil, cached.err end
        if is_excluded(exclude_set, cached.picked.title) then return nil, "ia_excluded" end
        local escaped = url_encode(cached.picked.file.name):gsub("%%2F", "/")
        local dl_url = IA_DL .. cached.identifier .. "/" .. escaped
        local filename, dl_err = download_file(dl_base, "mp3", dl_url, BROWSER_UA)
        if filename then return { file = filename, title = cached.picked.title }, nil end
        return nil, "ia_download_failed: " .. tostring(dl_err)
    end
    local clean = tostring(game_name):gsub("\226\132\162", ""):gsub("\194\174", ""):gsub("\194\169", "")
    local query = url_encode('title:("' .. clean .. '") AND mediatype:audio')
    local url = IA_SEARCH .. "?q=" .. query .. "&fl%5B%5D=identifier&fl%5B%5D=title&rows=10&page=1&output=json"
    local resp = http.request(url, { timeout = 20, user_agent = BROWSER_UA })
    if not resp or resp.status ~= 200 or not resp.body then return nil, "ia_search_failed_" .. tostring(resp and resp.status) end
    local data = safe_decode(cap_body(resp.body))
    if type(data) ~= "table" or type(data.response) ~= "table" or type(data.response.docs) ~= "table" or #data.response.docs == 0 then
        return nil, "ia_no_items"
    end
    local item = ia_pick_item(data.response.docs, clean)
    if not item then return nil, "ia_no_match" end
    local meta_resp = http.request(IA_DL .. item.identifier .. "/metadata.json", { timeout = 20, user_agent = BROWSER_UA })
    if not meta_resp or meta_resp.status ~= 200 or not meta_resp.body then
        mem_cache.ia[game_name] = { ts = now, err = "ia_meta_failed" }
        return nil, "ia_meta_failed"
    end
    local meta = safe_decode(cap_body(meta_resp.body))
    if type(meta) ~= "table" or type(meta.files) ~= "table" then
        mem_cache.ia[game_name] = { ts = now, err = "ia_no_files" }
        return nil, "ia_no_files"
    end
    local picked = ia_pick_track(meta.files, meta.title or item.title)
    if not picked then
        mem_cache.ia[game_name] = { ts = now, err = "ia_no_tracks" }
        return nil, "ia_no_tracks"
    end
    mem_cache.ia[game_name] = { ts = now, picked = picked, identifier = item.identifier }
    if is_excluded(exclude_set, picked.title) then return nil, "ia_excluded" end
    local escaped = url_encode(picked.file.name):gsub("%%2F", "/")
    local dl_url = IA_DL .. item.identifier .. "/" .. escaped
    local filename, dl_err = download_file(dl_base, "mp3", dl_url, BROWSER_UA)
    if filename then return { file = filename, title = picked.title }, nil end
    return nil, "ia_download_failed: " .. tostring(dl_err)
end

local function sc_fetch_client_id()
    local resp = http.request("https://soundcloud.com/", { user_agent = SC_UA })
    if not resp or resp.status ~= 200 or not resp.body then return nil, "sc_home_failed" end
    local home_body = cap_body(resp.body)
    local assets = {}
    for u in home_body:gmatch('src="(https://a%-v2%.sndcdn%.com/assets/[^"]+%.js)"') do
        assets[#assets + 1] = u
    end
    for i = #assets, 1, -1 do
        local js = http.request(assets[i], { user_agent = SC_UA })
        if js and js.status == 200 and js.body then
            local cid = cap_body(js.body):match('client_id%s*[:=]%s*"(%w+)"')
            if cid and #cid == 32 then return cid, nil end
        end
    end
    return nil, "sc_no_client_id"
end

local function error_code(err)
    local text = tostring(err or ""):gsub("https?://[^%s()]+", "url"):gsub("[%c]+", " ")
    return (text:sub(1, 80):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function sc_api(path_and_query)
    if not http_available() then return nil, "http_module_missing" end
    if not sc_client_id then
        local cid, err = sc_fetch_client_id()
        if not cid then return nil, err end
        sc_client_id = cid
    end
    local sep = path_and_query:find("?", 1, true) and "&" or "?"
    local url = "https://api-v2.soundcloud.com" .. path_and_query .. sep .. "client_id=" .. sc_client_id
    local resp, err = http.request(url, { user_agent = SC_UA })
    if resp and (resp.status == 401 or resp.status == 403) then
        local cid = sc_fetch_client_id()
        if cid then
            sc_client_id = cid
            url = "https://api-v2.soundcloud.com" .. path_and_query .. sep .. "client_id=" .. sc_client_id
            resp, err = http.request(url, { user_agent = SC_UA })
        end
    end
    if not resp or resp.status ~= 200 or not resp.body then
        return nil, "sc_api_failed_" .. error_code(err or (resp and resp.status) or "no_response")
    end
    return safe_decode(cap_body(resp.body)), nil
end

local SC_MIN_SCORE = 30
local SC_MAX_TRIES = 5
local HLS_PART_FILE = join(DATA_DIR, "hls_part")
local HLS_MAX_PARTS = 600
local HLS_MAX_BYTES = 96 * 1024 * 1024

local function read_u32(s, pos)
    local a, b, c, d = s:byte(pos, pos + 3)
    if not d then return nil end
    return ((a * 256 + b) * 256 + c) * 256 + d
end

local function be_bytes(n, count)
    local out = {}
    for i = count, 1, -1 do
        out[i] = string.char(math.floor(n) % 256)
        n = math.floor(n / 256)
    end
    return table.concat(out)
end

local function parse_fragment(data)
    local pos, media, scale, duration, has_moof = 1, {}, nil, nil, false
    while pos + 7 <= #data do
        local size = read_u32(data, pos)
        local kind = data:sub(pos + 4, pos + 7)
        if not size or size < 8 or pos - 1 + size > #data or kind == "moov" then return nil end
        if kind == "sidx" then
            local body = pos + 8
            local ref = body + (data:byte(body) == 1 and 20 or 16)
            local hi, lo = data:byte(ref + 10, ref + 11)
            scale = read_u32(data, body + 8)
            duration = (hi * 256 + lo == 1) and read_u32(data, ref + 16) or nil
        end
        if kind == "moof" then has_moof = true end
        if kind ~= "styp" and kind ~= "sidx" then media[#media + 1] = data:sub(pos, pos + size - 1) end
        pos = pos + size
    end
    if pos - 1 ~= #data or not has_moof or not scale or not duration or duration <= 0 then return nil end
    return table.concat(media), scale, duration
end

local function download_hls(key, api_url)
    if not fs or not http or not http.download then return nil, "download_unsupported" end
    local sep = api_url:find("?", 1, true) and "&" or "?"
    local resp = http.request(api_url .. sep .. "client_id=" .. tostring(sc_client_id), { user_agent = SC_UA, timeout = 20 })
    local meta = (resp and resp.status == 200 and resp.body) and safe_decode(cap_body(resp.body)) or nil
    if type(meta) ~= "table" or type(meta.url) ~= "string" then return nil, "hls_no_playlist" end
    local playlist_url = meta.url
    local pl = http.request(playlist_url, { user_agent = SC_UA, timeout = 20 })
    local body = (pl and pl.status == 200 and pl.body) or ""
    local base = playlist_url:match("^(https?://.+/)[^/]*$") or ""
    local part_urls = {}
    local init_url = body:match('#EXT%-X%-MAP:URI="([^"]+)"')
    if init_url then part_urls[#part_urls + 1] = init_url:match("^https?://") and init_url or (base .. init_url) end
    for line in body:gmatch("[^\r\n]+") do
        if line:sub(1, 1) ~= "#" then part_urls[#part_urls + 1] = line:match("^https?://") and line or (base .. line) end
    end
    if #part_urls == 0 or #part_urls > HLS_MAX_PARTS then return nil, "hls_bad_playlist" end
    pcall(fs.create_directories, AUDIO_DIR)
    local path = join(AUDIO_DIR, key .. ".m4a")
    local chunks, refs = {}, {}
    local scale, indexed = nil, init_url ~= nil
    local first_fragment = init_url and 2 or 1
    local total = 0
    for i, u in ipairs(part_urls) do
        local result = http.download(u, HLS_PART_FILE, { timeout = 60, user_agent = SC_UA })
        local bytes = (result and result.success and result.status == 200 and tonumber(result.bytes_written)) or 0
        local data = bytes > 0 and read_file(HLS_PART_FILE) or nil
        pcall(os.remove, HLS_PART_FILE)
        if not data or #data ~= bytes then return nil, "hls_part_failed_" .. tostring(i) end
        total = total + bytes
        if total > HLS_MAX_BYTES then return nil, "hls_too_large" end
        local part = data
        if indexed and i >= first_fragment then
            local media, part_scale, duration = parse_fragment(data)
            if media and (not scale or scale == part_scale) then
                scale, part = part_scale, media
                refs[#refs + 1] = { #media, duration }
            else
                indexed = false
            end
        end
        chunks[#chunks + 1] = part
    end
    if indexed and #refs > 0 then
        local index = { be_bytes(40 + 12 * #refs, 4), "sidx", "\1\0\0\0", be_bytes(1, 4), be_bytes(scale, 4), string.rep("\0", 18), be_bytes(#refs, 2) }
        for _, r in ipairs(refs) do
            index[#index + 1] = be_bytes(r[1], 4) .. be_bytes(r[2], 4) .. "\144\0\0\0"
        end
        table.insert(chunks, first_fragment, table.concat(index))
    end
    local out = io.open(path, "wb")
    if not out then return nil, "hls_write_failed" end
    local written = true
    for _, chunk in ipairs(chunks) do
        if not out:write(chunk) then
            written = false
            break
        end
    end
    out:close()
    if not written or total < 16384 then
        pcall(os.remove, path)
        return nil, "hls_write_failed"
    end
    for _, e in ipairs(AUDIO_EXTS) do
        if e ~= "m4a" then pcall(fs.remove, join(AUDIO_DIR, key .. "." .. e)) end
    end
    local valid, head = looks_like_audio(path)
    if not valid then
        pcall(os.remove, path)
        logger:error("hls result is not audio (head=" .. tostring(head) .. ", bytes=" .. tostring(total) .. ")")
        return nil, "not_audio"
    end
    return key .. ".m4a", nil
end

local function sc_collect_candidates(query, candidates, seen)
    local data, err = sc_api("/search/tracks?q=" .. url_encode(query) .. "&limit=25")
    if not data or type(data.collection) ~= "table" then return nil, err or "sc_search_failed" end
    for _, t in ipairs(data.collection) do
        if type(t) == "table" then
            local prog, hls, hls_rank = nil, nil, 0
            local media = t.media or {}
            for _, tr in ipairs(media.transcodings or {}) do
                local fmt = tr.format or {}
                if tr.url and fmt.protocol == "progressive" then
                    prog = tr.url
                elseif tr.url and fmt.protocol == "hls" and tr.preset ~= "abr_sq" then
                    local rank = tr.preset == "aac_160k" and 2 or 1
                    if rank > hls_rank then
                        hls, hls_rank = tr.url, rank
                    end
                end
            end
            if prog or hls then
                local title = clean_title(t.title)
                local dedup = norm_words(title)
                if not seen[dedup] then
                    seen[dedup] = true
                    candidates[#candidates + 1] = {
                        title = title,
                        seconds = math.floor((tonumber(t.duration) or 0) / 1000),
                        stream_api = prog,
                        hls_api = hls,
                        genre = tostring(t.genre or ""),
                        plays = tonumber(t.playback_count) or 0,
                    }
                end
            end
        end
    end
    return true
end

local function sc_resolve(game_name, key, exclude_set, dl_base, full_name)
    dl_base = dl_base or key
    if not http_available() then return nil, "http_module_missing" end
    local queries = { game_name .. (settings.search_suffix or "") }
    local alt = game_name .. " soundtrack"
    if alt ~= queries[1] then queries[#queries + 1] = alt end
    local candidates, seen, last_err = {}, {}, nil
    for _, q in ipairs(queries) do
        local ok, err = sc_collect_candidates(q, candidates, seen)
        if not ok then last_err = err end
    end
    if #candidates == 0 then return nil, last_err or "sc_no_results" end
    order_candidates(candidates, game_name, full_name)
    local tried = 0
    for _, c in ipairs(candidates) do
        if tried >= SC_MAX_TRIES then break end
        local confident = c.exact or ((c.words or 0) > 0 and (c.hits or 0) / c.words >= 0.6)
        if (c.score or 0) >= SC_MIN_SCORE and confident and c.theme and not is_excluded(exclude_set, c.title) then
            tried = tried + 1
            local file, dl_err
            if c.stream_api then
                local sep = c.stream_api:find("?", 1, true) and "&" or "?"
                local resp = http.request(c.stream_api .. sep .. "client_id=" .. tostring(sc_client_id), { user_agent = SC_UA })
                local meta = (resp and resp.status == 200 and resp.body) and safe_decode(cap_body(resp.body)) or nil
                if meta and type(meta.url) == "string" then
                    file, dl_err = download_file(dl_base, "mp3", meta.url, SC_UA)
                end
            elseif c.hls_api then
                file, dl_err = download_hls(dl_base, c.hls_api)
            end
            if file then return { file = file, title = c.title }, nil end
            if dl_err then logger:error("sc download failed: " .. tostring(dl_err)) end
        end
    end
    return nil, "sc_no_good_match"
end

local NAMES_RETRY_TTL = 600

local function fetch_english_name(key)
    if not http_available() then return nil, "http_module_missing" end
    local url = "https://store.steampowered.com/api/appdetails?appids=" .. url_encode(key) .. "&l=english&filters=basic"
    local resp, err = http.request(url, { method = "GET", timeout = 10, user_agent = BROWSER_UA, headers = { ["accept-language"] = "en-US,en;q=0.9" } })
    if not resp or resp.status ~= 200 or not resp.body then
        return nil, "store_failed_" .. tostring(err or (resp and resp.status) or "no_response")
    end
    local data = safe_decode(cap_body(resp.body))
    local item = type(data) == "table" and data[key] or nil
    local detail = type(item) == "table" and item.data or nil
    if type(detail) ~= "table" then return nil, "store_no_data" end
    if detail.steam_appid ~= nil and tostring(detail.steam_appid) ~= key then return nil, "store_appid_mismatch" end
    local name = type(detail.name) == "string" and sanitize_text(detail.name, 120) or ""
    if name == "" or needs_english_name(name) then return nil, "store_unusable_name" end
    return name, nil
end

local function search_name_for(key, game_name)
    if not needs_english_name(game_name) then return game_name end
    local entry = app_names[key]
    if type(entry) == "table" then
        if type(entry.name) == "string" and entry.name ~= "" then return entry.name end
        if (os.time() - (tonumber(entry.ts) or 0)) < NAMES_RETRY_TTL then return game_name end
    end
    local name, err = fetch_english_name(key)
    if name then
        app_names[key] = { name = name, ts = os.time() }
    else
        app_names[key] = { ts = os.time() }
        logger:info("english name lookup failed for " .. tostring(key) .. ": " .. tostring(err))
    end
    save_app_names()
    return name or game_name
end

local FINAL_MISS = {
    no_local_audio = true, local_excluded = true, local_unsupported = true,
    khinsider_no_album = true, khinsider_no_tracks = true,
    ia_no_items = true, ia_no_match = true, ia_no_tracks = true, ia_excluded = true, ia_no_files = true,
    sc_no_results = true, sc_no_good_match = true,
}

local function transient_miss(...)
    for i = 1, select("#", ...) do
        local code = select(i, ...)
        if code ~= nil and code ~= "" and not FINAL_MISS[code] then return true end
    end
    return false
end

local resolve_busy = false
local io_busy = false
local custom_list_cache = nil

local function try_fallback()
    local f = settings.fallback_file
    if type(f) ~= "string" or f == "" then return nil end
    if not (fs and fs.exists and fs.exists(join(AUDIO_DIR, f))) then return nil end
    local ts = tonumber(settings.fallback_ts) or 0
    return json.encode({
        ok = true,
        url = LOOPBACK_BASE .. f .. "?v=" .. tostring(ts),
        title = sanitize_text(tostring(settings.fallback_title or "")),
        cached = true,
        fallback = true,
    })
end

local function run_io(name, fn)
  if io_busy or resolve_busy then return json.encode({ ok = false, error = "busy" }) end
  io_busy = true
  local ok, res = pcall(fn)
  io_busy = false
  if not ok then
    logger:error(name .. " failed: " .. tostring(res))
    return json.encode({ ok = false, error = "internal_error" })
  end
  return res
end

local function resolve_theme(app_id, force_refresh, game_name, exclude)
    if resolve_busy then return json.encode({ ok = false, error = "busy" }) end
    resolve_busy = true
    local key = tostring(app_id)
    if ignored[key] then
    resolve_busy = false
    return json.encode({ ok = false, error = "ignored" })
end
    game_name = native_string(game_name or "", 300)
    local is_reroll = type(exclude) == "string" and exclude ~= ""
    local prev = read_file(RESOLVE_MARKER)
    if prev and prev ~= "" and prev == key and not is_reroll then
        pcall(os.remove, RESOLVE_MARKER)
        cache[key] = nil
        mem_cache.soundtrack = {}
        mem_cache.khinsider = {}
        mem_cache.track_mp3 = {}
        save_cache()
        resolve_busy = false
        local fb = try_fallback()
        if fb then return fb end
        return json.encode({ ok = false, error = "skipped_after_crash" })
    end
    write_file(RESOLVE_MARKER, key)
    local ok, result = pcall(function()
        if not game_name or game_name == "" then return json.encode({ ok = false, error = "missing_game_name" }) end
        local key = tostring(app_id)
        local exclude_set = build_exclude(exclude)
        local rerolling = next(exclude_set) ~= nil
        local cust = custom[key]
        if not rerolling and cust and cust.file then
            local dst = join(AUDIO_DIR, cust.file)
            local src = join(LEGACY_CUSTOM_DIR, cust.file)
            if fs and fs.exists and not fs.exists(dst) and fs.exists(src) then copy_file(src, dst) end
            if not fs.exists or fs.exists(dst) then
                local url = LOOPBACK_BASE .. cust.file .. "?v=" .. tostring(cust.ts or 0)
                return json.encode({ ok = true, url = url, title = cust.title, cached = true, custom = true })
            end
        end
        
        local entry = cache[key]
        local NOT_FOUND_TTL = 6 * 3600
        local NOT_FOUND_RETRY_TTL = 600
    if not force_refresh and not rerolling and entry and entry.not_found then
    if (os.time() - (entry.ts or 0)) < (entry.retry and NOT_FOUND_RETRY_TTL or NOT_FOUND_TTL) then
        local fb = try_fallback()
        if fb then return fb end
        return json.encode({ ok = false, error = "not_found_cached" })
    end
    cache[key] = nil
    entry = nil
end
        if not force_refresh and not rerolling and entry and entry.file and fs and fs.exists and fs.exists(join(AUDIO_DIR, entry.file)) then
        if (entry.name or "") == "" and game_name ~= "" then
        entry.name = sanitize_text(game_name)
        save_cache()
        end
        local url = LOOPBACK_BASE .. entry.file .. "?v=" .. tostring(entry.ts or 0)
        return json.encode({ ok = true, url = url, title = entry.title, cached = true })
        end
        local target_slot = "a"
        if rerolling then
            target_slot = (entry and entry.slot == "b") and "a" or "b"
        end
        local dl_base = target_slot == "b" and (key .. "_b") or key
        local search_name = search_name_for(key, game_name)
        local variants = name_variants(search_name)
        local local_names = { search_name }
        local subtitle = clean_game_name(search_name):match(":%s*(.+)$")
        if subtitle and #subtitle > 2 then local_names[#local_names + 1] = subtitle end
        local r, kh_err, ok_stage
        for _, q in ipairs(local_names) do
            local ok_local, found = pcall(local_resolve, q, key, exclude_set, dl_base)
            if ok_local and found and found.file then
                r = found
                break
            end
        end
        if not (r and r.file) then
            for _, q in ipairs(variants) do
                ok_stage, r, kh_err = pcall(khinsider_resolve, q, key, exclude_set, dl_base)
                if ok_stage and r and r.file then break end
                r = nil
            end
        end
        local ia_err
        if not (r and r.file) then
            ok_stage, r, ia_err = pcall(ia_resolve, search_name, key, exclude_set, dl_base)
            if not ok_stage then r = nil end
        end
        if not (r and r.file) then
            local sc_err
            for _, q in ipairs(variants) do
                ok_stage, r, sc_err = pcall(sc_resolve, q, key, exclude_set, dl_base, search_name)
                if ok_stage and r and r.file then break end
                r = nil
            end
            if not (r and r.file) then
local err_code = sc_err or kh_err or "not_found"
if rerolling then err_code = "no_alternative" end
if not rerolling then
    cache[key] = { not_found = true, ts = os.time(), retry = transient_miss(kh_err, ia_err, sc_err) or nil }
    save_cache()
end
local fb = try_fallback()
if fb then return fb end
return json.encode({ ok = false, error = err_code })
            end
        end
            local ts = os.time()
        local other_base = target_slot == "b" and key or (key .. "_b")
        for _, e in ipairs(AUDIO_EXTS) do pcall(fs.remove, join(AUDIO_DIR, other_base .. "." .. e)) end
        cache[key] = { file = r.file, title = sanitize_text(r.title), name = sanitize_text(game_name), ts = ts, slot = target_slot }
        save_cache()
        local url = LOOPBACK_BASE .. r.file .. "?v=" .. tostring(ts)
        return json.encode({ ok = true, url = url, title = sanitize_text(r.title), cached = false })
    end)
    pcall(os.remove, RESOLVE_MARKER)
    resolve_busy = false
    collectgarbage("collect")
    collectgarbage("collect")
    if not ok then logger:error("resolve_theme crashed: " .. tostring(result)); return json.encode({ ok = false, error = "internal_error" }) end
    return result
end

---@ffi
---Resolve the theme song for a game, downloading it if needed.
---@param app_id number Steam app id
---@param game_name string Display name of the game
---@param force_refresh boolean Bypass the on-disk cache
---@return string JSON { ok, url, title, cached, custom }
function get_theme_audio(app_id, game_name, force_refresh)
    return resolve_theme(app_id, force_refresh, game_name, nil)
end

---@ffi
---Resolve a different theme song, skipping the excluded titles.
---@param app_id number Steam app id
---@param game_name string Display name of the game
---@param force_refresh boolean Bypass the on-disk cache
---@param exclude string JSON array of titles to skip
---@return string JSON { ok, url, title, cached, custom }
function reroll_theme(app_id, game_name, force_refresh, exclude)
    return resolve_theme(app_id, force_refresh, game_name, exclude)
end

---@ffi
---Delete any downloaded theme audio for a game.
---@param app_id number Steam app id
---@return string JSON { ok }
function invalidate_audio(app_id)
    local key = tostring(app_id)
    if fs and fs.remove then
    for _, e in ipairs(AUDIO_EXTS) do
        pcall(fs.remove, join(AUDIO_DIR, key .. "." .. e))
        pcall(fs.remove, join(AUDIO_DIR, key .. "_b." .. e))
    end
end
    cache[key] = nil
    save_cache()
    return json.encode({ ok = true })
end

local CUSTOM_EXTS = {
    mp3 = "mp3", m4a = "m4a", mp4 = "m4a", aac = "m4a",
    ogg = "ogg", oga = "ogg", opus = "ogg", webm = "webm",
    wav = "wav", flac = "flac",
}

local function custom_ext(filename)
    local ext = tostring(filename or ""):match("%.([%w]+)$")
    if not ext then return nil end
    return CUSTOM_EXTS[ext:lower()]
end

---@ffi
---List games that have a custom music file set.
---@return string JSON { ok, items }
function get_custom_list()
  return run_io("get_custom_list", function()
    if custom_list_cache then return custom_list_cache end
    local items, count = {}, 0
    for key, entry in pairs(custom) do
      if entry and entry.file and fs and fs.exists and fs.exists(join(AUDIO_DIR, entry.file)) then
        items[tostring(key)] = { title = sanitize_text(entry.title or ""), name = sanitize_text(entry.name or "") }
        count = count + 1
        if count >= MAX_LIST_ITEMS then break end
      end
    end
    custom_list_cache = json.encode({ ok = true, items = items })
    return custom_list_cache
  end)
end
---@ffi
---List games whose auto-search is muted.
---@return string JSON { ok, items }
function get_ignored_list()
    return json.encode({ ok = true, items = ignored })
end

---@ffi
---Mute or unmute auto-search for a game.
---@param app_id number Steam app id
---@param value boolean true to mute
---@return string JSON { ok }
function set_ignored(app_id, value)
    local key = tostring(app_id)
    if key == "" or key == "nil" then return json.encode({ ok = false, error = "missing_app_id" }) end
    if value then ignored[key] = true else ignored[key] = nil end
    save_ignored()
    return json.encode({ ok = true })
end

local SESSION_TTL = 600

local function prune_sessions(sessions)
    local now = os.time()
    for key, s in pairs(sessions) do
        if type(s) ~= "table" or now - (tonumber(s.ts) or 0) > SESSION_TTL then sessions[key] = nil end
    end
end

local function start_session(sessions, key)
    prune_sessions(sessions)
    sessions[key] = { parts = {}, bytes = 0, ts = os.time() }
end

local function get_session(sessions, key)
    local s = sessions[key]
    if type(s) == "table" and os.time() - (tonumber(s.ts) or 0) <= SESSION_TTL then
        s.ts = os.time()
        return s
    end
    sessions[key] = nil
    return nil
end

local upload_sessions = {}
local import_sessions = {}

local function sync_custom_backup()
    if not (fs and fs.list and fs.remove and fs.exists) or not fs.exists(LEGACY_CUSTOM_DIR) then return end
    local legacy = scrub_state(safe_decode(read_file(LEGACY_CUSTOM_FILE)) or {})
    for _, entry in pairs(legacy) do
        if type(entry) == "table" and type(entry.file) == "string" and entry.file ~= "" then
            local src = join(LEGACY_CUSTOM_DIR, entry.file)
            local dst = join(AUDIO_DIR, entry.file)
            if fs.exists(src) and not fs.exists(dst) and not copy_file(src, dst) then return end
        end
    end
    local kept = {}
    for _, entry in pairs(custom) do
        if type(entry) == "table" and entry.file then
            local src = join(AUDIO_DIR, entry.file)
            local dst = join(LEGACY_CUSTOM_DIR, entry.file)
            kept[entry.file] = true
            if fs.exists(dst) then
                if not fs.exists(src) then copy_file(dst, src) end
                if fs.exists(src) then pcall(fs.remove, dst) end
            end
        end
    end
    local fallback_file = settings.fallback_file
    if type(fallback_file) == "string" and fallback_file ~= "" then
        local src = join(AUDIO_DIR, fallback_file)
        local dst = join(LEGACY_CUSTOM_DIR, fallback_file)
        kept[fallback_file] = true
        if fs.exists(dst) then
            if not fs.exists(src) then copy_file(dst, src) end
            if fs.exists(src) then pcall(fs.remove, dst) end
        end
    end
    local entries = fs.list(LEGACY_CUSTOM_DIR)
    if type(entries) == "table" then
        for _, entry in ipairs(entries) do
            local name = tostring(entry.name or "")
            local path = join(LEGACY_CUSTOM_DIR, name)
            if entry.is_file and (name == "custom.json" or name == "settings.json" or (not kept[name] and (name:match("^custom_%d+[%._]") or name:match("^fallback_%d+[%._]")))) then
                pcall(fs.remove, path)
            elseif entry.is_file and name == LEGACY_COLLECTION_NAME and not fs.exists(join(DATA_DIR, LEGACY_COLLECTION_NAME)) then
                pcall(os.rename, path, join(DATA_DIR, LEGACY_COLLECTION_NAME))
            end
        end
    end
    pcall(os.remove, LEGACY_CUSTOM_DIR)
end

local function restore_custom_backup()
    if not fs then return end
    pcall(fs.create_directories, AUDIO_DIR)
    local legacy_settings = safe_decode(read_file(join(LEGACY_CUSTOM_DIR, "settings.json")))
    if type(legacy_settings) == "table" and (type(settings.fallback_file) ~= "string" or settings.fallback_file == "") then
        local legacy_fallback = legacy_settings.fallback_file
        local legacy_ext = type(legacy_fallback) == "string" and legacy_fallback:match("%.([%w]+)$")
        local legacy_path = type(legacy_fallback) == "string" and join(LEGACY_CUSTOM_DIR, legacy_fallback) or ""
        local audio_path = type(legacy_fallback) == "string" and join(AUDIO_DIR, legacy_fallback) or ""
        if legacy_ext and CUSTOM_EXTS[legacy_ext:lower()] and not legacy_fallback:find("/", 1, true) and not legacy_fallback:find("\\", 1, true) and not legacy_fallback:match("%.%.") and (fs.exists(legacy_path) or fs.exists(audio_path)) then
            settings.fallback_file = legacy_fallback
            settings.fallback_title = sanitize_text(tostring(legacy_settings.fallback_title or ""))
            settings.fallback_ts = tonumber(legacy_settings.fallback_ts) or os.time()
            if not save_settings() then return end
        end
    end
    if fs.exists and fs.exists(LEGACY_CUSTOM_FILE) then
        local backup = scrub_state(safe_decode(read_file(LEGACY_CUSTOM_FILE)) or {})
        local changed = false
        for key, entry in pairs(backup) do
            if type(entry) == "table" and type(entry.file) == "string" and entry.file ~= "" then
                local src = join(LEGACY_CUSTOM_DIR, entry.file)
                local dst = join(AUDIO_DIR, entry.file)
                if fs.exists(src) then
                    if not fs.exists(dst) then copy_file(src, dst) end
                end
                if fs.exists(dst) then
                    if not custom[key] then
                        custom[key] = {
                            file = entry.file,
                            title = sanitize_text(tostring(entry.title or "")),
                            name = sanitize_text(tostring(entry.name or "")),
                            ts = tonumber(entry.ts) or os.time(),
                        }
                        changed = true
                    end
                end
            end
        end
        if changed then
            if not save_custom() then return end
            custom_list_cache = nil
        end
    end
    local fb = settings.fallback_file
    if type(fb) == "string" and fb ~= "" then
        local src = join(LEGACY_CUSTOM_DIR, fb)
        local dst = join(AUDIO_DIR, fb)
        if fs.exists(src) and not fs.exists(dst) and not copy_file(src, dst) then return end
    end
    sync_custom_backup()
end

local function store_custom(app_id, game_name, filename, title, data, ext_hint, title_b64, name_b64)
    if not (fs and fs.create_directories) then return json.encode({ ok = false, error = "fs_unsupported" }) end
    local key = tostring(app_id)
    if key == "" or key == "nil" then return json.encode({ ok = false, error = "missing_app_id" }) end
    local ext
    if ext_hint and tostring(ext_hint) ~= "" then ext = CUSTOM_EXTS[tostring(ext_hint):lower()] end
    if not ext then ext = custom_ext(filename) end
    if not ext then return json.encode({ ok = false, error = "unsupported_format" }) end
    local resolved_title
    if title_b64 and tostring(title_b64) ~= "" then local t = base64_decode(title_b64); if t and t ~= "" then resolved_title = t end end
    local resolved_name
    if name_b64 and tostring(name_b64) ~= "" then local n = base64_decode(name_b64); if n and n ~= "" then resolved_name = n end end
    local bytes = base64_decode(data)
    if #bytes < 1024 then return json.encode({ ok = false, error = "file_too_small" }) end
    if #bytes > 50 * 1024 * 1024 then return json.encode({ ok = false, error = "file_too_large" }) end
    pcall(fs.create_directories, AUDIO_DIR)
    local fname = "custom_" .. key .. "_" .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999)) .. "." .. ext
    local audio_path = join(AUDIO_DIR, fname)
    local temp_path = audio_path .. ".tmp"
    if not write_file(temp_path, bytes) then return json.encode({ ok = false, error = "write_failed" }) end
    if not os.rename(temp_path, audio_path) then
        pcall(os.remove, temp_path)
        return json.encode({ ok = false, error = "write_failed" })
    end
    local clean_title = sanitize_text((tostring(resolved_title or ""):gsub("%.[%w]+$", "")))
    if clean_title == "" then clean_title = "Custom track" end
    resolved_name = sanitize_text(resolved_name or "")
    local ts = os.time()
    local previous = custom[key]
    custom[key] = { file = fname, title = clean_title, name = resolved_name or "", ts = ts }
    if not save_custom() then
        custom[key] = previous
        pcall(os.remove, audio_path)
        return json.encode({ ok = false, error = "write_failed" })
    end
    for _, e in ipairs(AUDIO_EXTS) do
        pcall(fs.remove, join(AUDIO_DIR, key .. "." .. e))
        pcall(fs.remove, join(AUDIO_DIR, key .. "_b." .. e))
    end
    cache[key] = nil
    save_cache()
    sync_custom_backup()
    if previous and type(previous.file) == "string" and previous.file ~= fname then
        pcall(os.remove, join(AUDIO_DIR, previous.file))
        pcall(os.remove, join(LEGACY_CUSTOM_DIR, previous.file))
    end
    for e in pairs(CUSTOM_EXTS) do
        pcall(os.remove, join(AUDIO_DIR, "custom_" .. key .. "." .. e))
        pcall(os.remove, join(LEGACY_CUSTOM_DIR, "custom_" .. key .. "." .. e))
    end
    custom_list_cache = nil
    local url = LOOPBACK_BASE .. fname .. "?v=" .. tostring(ts)
    return json.encode({ ok = true, url = url })
end

---@ffi
---Start a chunked custom music upload for a game.
---@param app_id number Steam app id
---@return string JSON { ok }
function set_custom_music_begin(app_id)
    local key = tostring(app_id)
    if key == "" or key == "nil" then return json.encode({ ok = false, error = "missing_app_id" }) end
    start_session(upload_sessions, key)
    return json.encode({ ok = true })
end

---@ffi
---Append a base64 chunk to an in-flight upload.
---@param app_id number Steam app id
---@param chunk string base64 fragment
---@return string JSON { ok }
function set_custom_music_chunk(app_id, chunk)
    local key = tostring(app_id)
    local s = get_session(upload_sessions, key)
    if not s then return json.encode({ ok = false, error = "no_session" }) end
    local part = tostring(chunk or "")
    s.bytes = s.bytes + #part
    if s.bytes > 80 * 1024 * 1024 then upload_sessions[key] = nil; return json.encode({ ok = false, error = "file_too_large" }) end
    s.parts[#s.parts + 1] = part
    return json.encode({ ok = true })
end

---@ffi
---Finish a chunked custom music upload and store the file.
---@param app_id number Steam app id
---@param ext string normalized audio extension
---@param title_b64 string base64 track title
---@param name_b64 string base64 game name
---@return string JSON { ok, url }
function set_custom_music_finish(app_id, ext, title_b64, name_b64)
    local ok, result = pcall(function()
        local key = tostring(app_id)
        local s = get_session(upload_sessions, key)
        if not s then return json.encode({ ok = false, error = "no_session" }) end
        local data = table.concat(s.parts)
        upload_sessions[key] = nil
        return store_custom(app_id, nil, nil, nil, data, ext, title_b64, name_b64)
    end)
    collectgarbage("collect")
    collectgarbage("collect")
    if not ok then logger:error("set_custom_music_finish crashed: " .. tostring(result)); return json.encode({ ok = false, error = "internal_error" }) end
    return result
end

---@ffi
---Remove the custom music file for a game.
---@param app_id number Steam app id
---@return string JSON { ok }
function clear_custom_music(app_id)
    local ok, result = pcall(function()
        local key = tostring(app_id)
        local previous = custom[key]
        custom[key] = nil
        if not save_custom() then
            custom[key] = previous
            return json.encode({ ok = false, error = "write_failed" })
        end
        if fs and fs.remove then
            if previous and type(previous.file) == "string" then
                pcall(fs.remove, join(AUDIO_DIR, previous.file))
                pcall(fs.remove, join(LEGACY_CUSTOM_DIR, previous.file))
            end
            for e in pairs(CUSTOM_EXTS) do
                pcall(fs.remove, join(AUDIO_DIR, "custom_" .. key .. "." .. e))
                pcall(fs.remove, join(LEGACY_CUSTOM_DIR, "custom_" .. key .. "." .. e))
            end
        end
        sync_custom_backup()
        custom_list_cache = nil
        return json.encode({ ok = true })
    end)
    if not ok then logger:error("clear_custom_music crashed: " .. tostring(result)); return json.encode({ ok = false, error = "internal_error" }) end
    return result
end

---@ffi
---Start a chunked default-song upload.
---@return string JSON { ok }
function set_fallback_begin()
    start_session(upload_sessions, "__fallback__")
    return json.encode({ ok = true })
end

---@ffi
---Append a base64 chunk to the default-song upload.
---@param chunk string base64 fragment
---@return string JSON { ok }
function set_fallback_chunk(chunk)
    local s = get_session(upload_sessions, "__fallback__")
    if not s then return json.encode({ ok = false, error = "no_session" }) end
    local part = tostring(chunk or "")
    s.bytes = s.bytes + #part
    if s.bytes > 80 * 1024 * 1024 then upload_sessions["__fallback__"] = nil; return json.encode({ ok = false, error = "file_too_large" }) end
    s.parts[#s.parts + 1] = part
    return json.encode({ ok = true })
end

---@ffi
---Finish the default-song upload and store it.
---@param title_b64 string base64 track title
---@param ext_hint string audio file extension
---@return string JSON { ok, title, file }
function set_fallback_finish(title_b64, ext_hint)
    local ok, result = pcall(function()
        local s = get_session(upload_sessions, "__fallback__")
        if not s then return json.encode({ ok = false, error = "no_session" }) end
        local data = table.concat(s.parts)
        upload_sessions["__fallback__"] = nil
        local bytes = base64_decode(data)
        if #bytes < 1024 then return json.encode({ ok = false, error = "file_too_small" }) end
        if #bytes > 50 * 1024 * 1024 then return json.encode({ ok = false, error = "file_too_large" }) end
        local ext = CUSTOM_EXTS[tostring(ext_hint or ""):lower()]
        if not ext then return json.encode({ ok = false, error = "unsupported_format" }) end
        pcall(fs.create_directories, AUDIO_DIR)
        local suffix = tostring(os.time())
        local file = "fallback_" .. suffix .. "." .. ext
        local index = 1
        while fs.exists(join(AUDIO_DIR, file)) do
            file = "fallback_" .. suffix .. "_" .. tostring(index) .. "." .. ext
            index = index + 1
        end
        local audio_path = join(AUDIO_DIR, file)
        if not write_file(audio_path, bytes) then return json.encode({ ok = false, error = "write_failed" }) end
        local title = sanitize_text(base64_decode(tostring(title_b64 or "")))
        if title == "" then title = "Default song" end
        local old_file = settings.fallback_file
        local old_title = settings.fallback_title
        local old_ts = settings.fallback_ts
        settings.fallback_file = file
        settings.fallback_title = title
        settings.fallback_ts = os.time()
        local encoded = safe_encode(settings)
        if not encoded or not write_file_atomic(CONFIG_FILE, encoded) then
            settings.fallback_file = old_file
            settings.fallback_title = old_title
            settings.fallback_ts = old_ts
            pcall(fs.remove, audio_path)
            return json.encode({ ok = false, error = "write_failed" })
        end
        if type(old_file) == "string" and old_file ~= "" and old_file ~= file then
            pcall(fs.remove, join(AUDIO_DIR, old_file))
            pcall(fs.remove, join(LEGACY_CUSTOM_DIR, old_file))
        end
        return json.encode({ ok = true, title = title, file = file })
    end)
    collectgarbage("collect")
    collectgarbage("collect")
    if not ok then logger:error("set_fallback_finish crashed: " .. tostring(result)); return json.encode({ ok = false, error = "internal_error" }) end
    return result
end

---@ffi
---Remove the default song.
---@return string JSON { ok }
function clear_fallback_music()
    local ok, result = pcall(function()
        local old_file = settings.fallback_file
        local old_title = settings.fallback_title
        local old_ts = settings.fallback_ts
        settings.fallback_file = ""
        settings.fallback_title = ""
        settings.fallback_ts = 0
        local encoded = safe_encode(settings)
        if not encoded or not write_file_atomic(CONFIG_FILE, encoded) then
            settings.fallback_file = old_file
            settings.fallback_title = old_title
            settings.fallback_ts = old_ts
            return json.encode({ ok = false, error = "write_failed" })
        end
        if fs and fs.remove and type(old_file) == "string" and old_file ~= "" then
            pcall(fs.remove, join(AUDIO_DIR, old_file))
            pcall(fs.remove, join(LEGACY_CUSTOM_DIR, old_file))
        end
        return json.encode({ ok = true })
    end)
    if not ok then logger:error("clear_fallback_music crashed: " .. tostring(result)); return json.encode({ ok = false, error = "internal_error" }) end
    return result
end


local COLLECTION_EXT = ".gtscollection"
local COLLECTION_NL = string.char(10)
local COLLECTION_NAME = "game-theme-song-collection" .. COLLECTION_EXT
local COLLECTION_AUDIO_EXTS = { mp3 = true, ogg = true, oga = true, opus = true, m4a = true, mp4 = true, aac = true, wav = true, flac = true, webm = true }

local function copy_file_chunked(src, dst)
    local fin = io.open(src, "rb")
    if not fin then return false end
    local fout = io.open(dst, "wb")
    if not fout then fin:close() return false end
    while true do
        local chunk = fin:read(262144)
        if not chunk then break end
        fout:write(chunk)
    end
    fin:close()
    fout:close()
    return true
end

local function collection_files()
    local files = {}
    local metadata = {
        { name = "custom.json", path = CUSTOM_FILE },
        { name = "settings.json", path = CONFIG_FILE },
    }
    for _, entry in ipairs(metadata) do
        if fs and fs.exists and fs.exists(entry.path) then
            files[#files + 1] = { name = entry.name, path = entry.path, size = file_size(entry.path) }
        end
    end
    local included = {}
    local function add_audio(name)
        if type(name) ~= "string" or name == "" or included[name] or name:find("/", 1, true) or name:find("\\", 1, true) or name:match("%.%.") then return end
        local ext = name:match("%.([%w]+)$")
        local path = join(AUDIO_DIR, name)
        if ext and COLLECTION_AUDIO_EXTS[ext:lower()] and fs and fs.exists and fs.exists(path) then
            included[name] = true
            files[#files + 1] = { name = name, path = path, size = file_size(path) }
        end
    end
    for _, entry in pairs(custom) do
        if type(entry) == "table" then add_audio(entry.file) end
    end
    add_audio(settings.fallback_file)
    table.sort(files, function(a, b) return a.name < b.name end)
    return files
end

---@ffi
---Pack the custom collection folder into a single portable file.
---@return string JSON { ok, path, files }
function export_collection()
    return run_io("export_collection", function()
        if not fs then return json.encode({ ok = false, error = "fs_unsupported" }) end
        sync_custom_backup()
        local settings_data = safe_encode(settings)
        if not settings_data or not write_file_atomic_preserve(CONFIG_FILE, settings_data) then
            return json.encode({ ok = false, error = "settings_backup_failed" })
        end
        if type(settings.fallback_file) == "string" and settings.fallback_file ~= "" and not fs.exists(join(AUDIO_DIR, settings.fallback_file)) then
            return json.encode({ ok = false, error = "fallback_backup_failed" })
        end
        local files = {}
        for _, f in ipairs(collection_files()) do
            if f.name ~= COLLECTION_NAME then files[#files + 1] = f end
        end
        if #files == 0 then return json.encode({ ok = false, error = "nothing_to_export" }) end
        local out_path = join(DATA_DIR, COLLECTION_NAME)
        local out = io.open(out_path, "wb")
        if not out then return json.encode({ ok = false, error = "write_failed" }) end
        out:write("GTSC1" .. COLLECTION_NL)
        local manifest = {}
        for _, f in ipairs(files) do manifest[#manifest + 1] = { name = f.name, size = f.size } end
        out:write(json.encode({ files = manifest }) .. COLLECTION_NL)
        for _, f in ipairs(files) do
            local fin = io.open(f.path, "rb")
            if fin then
                while true do
                    local chunk = fin:read(262144)
                    if not chunk then break end
                    out:write(chunk)
                end
                fin:close()
            end
        end
        out:close()
        return json.encode({ ok = true, path = out_path, files = #files, bytes = file_size(out_path) })
    end)
end

---@ffi
---@param offset number
---@param length number
---@return string JSON { ok, data, next, total, done }
function read_export_chunk(offset, length)
    local path = join(DATA_DIR, COLLECTION_NAME)
    local total = file_size(path)
    local start = math.max(0, tonumber(offset) or 0)
    local size = math.min(512 * 1024, math.max(1, tonumber(length) or 512 * 1024))
    if total <= 0 or start > total then return json.encode({ ok = false, error = "export_missing" }) end
    local f = io.open(path, "rb")
    if not f then return json.encode({ ok = false, error = "read_failed" }) end
    f:seek("set", start)
    local data = f:read(size) or ""
    f:close()
    if #data == 0 and start < total then return json.encode({ ok = false, error = "read_failed" }) end
    return json.encode({ ok = true, data = base64_encode(data), next = start + #data, total = total, done = start + #data >= total })
end

---@ffi
---@return string JSON { ok }
function clear_export_file()
    local path = join(DATA_DIR, COLLECTION_NAME)
    if fs and fs.remove then pcall(fs.remove, path) else pcall(os.remove, path) end
    return json.encode({ ok = true })
end

local function restore_collection_from(path)
    local fin = io.open(path, "rb")
    if not fin then return json.encode({ ok = false, error = "read_failed" }) end
    local magic = fin:read(6)
    if magic ~= "GTSC1" .. COLLECTION_NL then fin:close() return json.encode({ ok = false, error = "bad_format" }) end
    local header = fin:read("*l")
    local meta = safe_decode(header or "")
    if type(meta) ~= "table" or type(meta.files) ~= "table" then fin:close() return json.encode({ ok = false, error = "bad_format" }) end
    local manifest = {}
    local total_size = 0
    for _, entry in ipairs(meta.files) do
        local name = tostring(entry.name or "")
        local size = tonumber(entry.size)
        local ext = name:match("%.([%w]+)$")
        local audio = ext and COLLECTION_AUDIO_EXTS[ext:lower()]
        local metadata = name == "custom.json" or name == "settings.json" or name == "cache.json"
        if name == "" or name:find("\\", 1, true) or name:find("/", 1, true) or name:match("%.%.") or (not audio and not metadata) or not size or size < 0 or size % 1 ~= 0 or manifest[name] then
            fin:close()
            return json.encode({ ok = false, error = "bad_format" })
        end
        manifest[name] = { size = size, audio = audio and true or false }
        total_size = total_size + size
        if total_size > 600 * 1024 * 1024 then fin:close() return json.encode({ ok = false, error = "file_too_large" }) end
    end
    if not manifest["custom.json"] or not manifest["settings.json"] then fin:close() return json.encode({ ok = false, error = "bad_format" }) end
    local previous_files = {}
    for _, entry in pairs(cache) do
        if type(entry) == "table" and type(entry.file) == "string" then previous_files[entry.file] = true end
    end
    for _, entry in pairs(custom) do
        if type(entry) == "table" and type(entry.file) == "string" then previous_files[entry.file] = true end
    end
    if type(settings.fallback_file) == "string" and settings.fallback_file ~= "" then previous_files[settings.fallback_file] = true end
    local stage_dir = join(DATA_DIR, "collection-import-staging")
    pcall(fs.create_directories, stage_dir)
    local restored = 0
    for _, f in ipairs(meta.files) do
        local name = tostring(f.name or "")
        local item = manifest[name]
        local fout = io.open(join(stage_dir, name), "wb")
        if not fout then fin:close() return json.encode({ ok = false, error = "write_failed" }) end
        local remaining = item.size
        while remaining > 0 do
            local chunk = fin:read(math.min(remaining, 262144))
            if not chunk then fout:close() fin:close() return json.encode({ ok = false, error = "bad_format" }) end
            fout:write(chunk)
            remaining = remaining - #chunk
        end
        fout:close()
        restored = restored + 1
    end
    fin:close()
    local imported_custom = safe_decode(read_file(join(stage_dir, "custom.json")))
    local imported_cache = manifest["cache.json"] and safe_decode(read_file(join(stage_dir, "cache.json"))) or {}
    local imported_settings = safe_decode(read_file(join(stage_dir, "settings.json")))
    if type(imported_custom) ~= "table" or type(imported_cache) ~= "table" or type(imported_settings) ~= "table" then
        return json.encode({ ok = false, error = "bad_format" })
    end
    local function references_are_valid(entries)
        for _, entry in pairs(entries) do
            if type(entry) == "table" and type(entry.file) == "string" and entry.file ~= "" then
                local item = manifest[entry.file]
                if not item or not item.audio then return false end
            end
        end
        return true
    end
    if not references_are_valid(imported_custom) or not references_are_valid(imported_cache) then
        return json.encode({ ok = false, error = "bad_format" })
    end
    if type(imported_settings.fallback_file) == "string" and imported_settings.fallback_file ~= "" then
        local item = manifest[imported_settings.fallback_file]
        if not item or not item.audio then return json.encode({ ok = false, error = "bad_format" }) end
    end
    local clean_custom = scrub_state(imported_custom)
    local clean_cache = scrub_state(imported_cache)
    local clean_settings = merge_defaults(scrub_state(imported_settings), DEFAULT_SETTINGS)
    local kept = {}
    for _, entry in pairs(clean_cache) do
        if type(entry) == "table" and type(entry.file) == "string" then kept[entry.file] = true end
    end
    for _, entry in pairs(clean_custom) do
        if type(entry) == "table" and type(entry.file) == "string" then kept[entry.file] = true end
    end
    if type(clean_settings.fallback_file) == "string" and clean_settings.fallback_file ~= "" then kept[clean_settings.fallback_file] = true end
    for name, item in pairs(manifest) do
        if item.audio and not copy_file(join(stage_dir, name), join(AUDIO_DIR, name)) then return json.encode({ ok = false, error = "write_failed" }) end
    end
    local custom_data = safe_encode(clean_custom)
    local cache_data = safe_encode(clean_cache)
    local settings_data = safe_encode(clean_settings)
    if not custom_data or not write_file_atomic_preserve(CUSTOM_FILE, custom_data) or not cache_data or not write_file_atomic_preserve(CACHE_FILE, cache_data) or not settings_data or not write_file_atomic_preserve(CONFIG_FILE, settings_data) then
        return json.encode({ ok = false, error = "write_failed" })
    end
    custom = clean_custom
    cache = clean_cache
    settings = clean_settings
    for name in pairs(previous_files) do
        if not kept[name] then pcall(fs.remove, join(AUDIO_DIR, name)) end
    end
    local entries = fs and fs.list and fs.list(AUDIO_DIR) or {}
    if type(entries) == "table" then
        for _, entry in ipairs(entries) do
            local name = tostring(entry.name or "")
            if entry.is_file and not kept[name] and (name:match("^%d+%.%w+$") or name:match("^%d+_b%.%w+$") or name:match("^custom_%d+[%._]") or name:match("^fallback_%d+[%._]")) then
                pcall(fs.remove, join(AUDIO_DIR, name))
            end
        end
    end
    if fs and fs.list and fs.remove and fs.exists and fs.exists(LEGACY_CUSTOM_DIR) then
        local legacy_entries = fs.list(LEGACY_CUSTOM_DIR)
        if type(legacy_entries) == "table" then
            for _, entry in ipairs(legacy_entries) do
                local name = tostring(entry.name or "")
                if entry.is_file and (name == "custom.json" or name == "settings.json" or name == LEGACY_COLLECTION_NAME or name:match("^custom_%d+[%._]") or name:match("^fallback_%d+[%._]")) then
                    pcall(fs.remove, join(LEGACY_CUSTOM_DIR, name))
                end
            end
        end
        pcall(os.remove, LEGACY_CUSTOM_DIR)
    end
    if fs and fs.list and fs.remove then
        local stage_entries = fs.list(stage_dir)
        if type(stage_entries) == "table" then
            for _, entry in ipairs(stage_entries) do
                pcall(fs.remove, join(stage_dir, tostring(entry.name or "")))
            end
        end
        pcall(os.remove, stage_dir)
    end
    custom_list_cache = nil
    return json.encode({ ok = true, files = restored })
end

---@ffi
---Start a chunked collection-file upload.
---@return string JSON { ok }
function import_data_begin()
    start_session(import_sessions, "__imp__")
    return json.encode({ ok = true })
end

---@ffi
---Append a base64 chunk to the collection upload.
---@param chunk string base64 fragment
---@return string JSON { ok }
function import_data_chunk(chunk)
    local s = get_session(import_sessions, "__imp__")
    if not s then return json.encode({ ok = false, error = "no_session" }) end
    local part = tostring(chunk or "")
    s.bytes = s.bytes + #part
    if s.bytes > 800 * 1024 * 1024 then import_sessions["__imp__"] = nil; return json.encode({ ok = false, error = "file_too_large" }) end
    s.parts[#s.parts + 1] = part
    return json.encode({ ok = true })
end

---@ffi
---Finish the collection upload and restore from it.
---@return string JSON { ok, files }
function import_data_finish()
    local ok, result = pcall(function()
        local s = get_session(import_sessions, "__imp__")
        if not s then return json.encode({ ok = false, error = "no_session" }) end
        local data = base64_decode(table.concat(s.parts))
        import_sessions["__imp__"] = nil
        if #data < 8 or data:sub(1, 5) ~= "GTSC1" then return json.encode({ ok = false, error = "bad_format" }) end
        local tmp = join(DATA_DIR, COLLECTION_NAME)
        if not write_file(tmp, data) then return json.encode({ ok = false, error = "write_failed" }) end
        local response = restore_collection_from(tmp)
        local parsed = safe_decode(response)
        if type(parsed) == "table" and parsed.ok and fs and fs.remove then pcall(fs.remove, tmp) end
        return response
    end)
    collectgarbage("collect")
    if not ok then logger:error("import_data_finish crashed: " .. tostring(result)); return json.encode({ ok = false, error = "internal_error" }) end
    return result
end

---@ffi
---Return the current plugin settings.
---@return string JSON settings table
function get_settings()
    local fresh = safe_decode(read_file(CONFIG_FILE))
    if type(fresh) == "table" then settings = merge_defaults(fresh, DEFAULT_SETTINGS) end
    return json.encode(settings)
end

---@ffi
---Persist one settings key.
---@param key string settings key
---@param value string|number|boolean value to store
---@return string JSON { ok }
function set_setting(key, value)
    if DEFAULT_SETTINGS[key] == nil then return json.encode({ ok = false, error = "unknown_key" }) end
    settings[key] = value
    if not write_file_atomic(CONFIG_FILE, json.encode(settings)) then return json.encode({ ok = false, error = "write_failed" }) end
    return json.encode({ ok = true })
end

local function audio_dir_sizes()
    local sizes = {}
    if fs and fs.list then
        local entries = fs.list(AUDIO_DIR)
        if type(entries) == "table" then
            for _, e in ipairs(entries) do
                if e.is_file then sizes[tostring(e.name)] = tonumber(e.size) or 0 end
            end
        end
    end
    return sizes
end

---@ffi
---Return downloaded track count and total size.
---@return string JSON { ok, count, bytes }
function get_cache_info()
    return run_io("get_cache_info", function()
        local sizes = audio_dir_sizes()
        local count, bytes = 0, 0
        for _, entry in pairs(cache) do
            if entry and entry.file and sizes[entry.file] then
                count = count + 1
                bytes = bytes + sizes[entry.file]
            end
        end
        return json.encode({ ok = true, count = count, bytes = bytes })
    end)
end

---@ffi
---@return string JSON { ok }
function open_audio_directory()
    if SEP ~= "\\" then return json.encode({ ok = false, error = "unsupported_platform" }) end
    local ffi_ok, ffi = pcall(require, "ffi")
    if not ffi_ok then return json.encode({ ok = false, error = "ffi_unavailable" }) end
    pcall(ffi.cdef, [[
        typedef void* gts_hwnd;
        typedef void* gts_hinstance;
        typedef const wchar_t* gts_lpcwstr;
        gts_hinstance ShellExecuteW(gts_hwnd, gts_lpcwstr, gts_lpcwstr, gts_lpcwstr, gts_lpcwstr, int);
        int MultiByteToWideChar(unsigned int, unsigned long, const char*, int, wchar_t*, int);
    ]])
    local shell_ok, shell32 = pcall(ffi.load, "shell32")
    local kernel_ok, kernel32 = pcall(ffi.load, "kernel32")
    if not shell_ok or not kernel_ok then return json.encode({ ok = false, error = "windows_api_unavailable" }) end
    local function to_wide(value)
        local length = kernel32.MultiByteToWideChar(65001, 0, value, -1, nil, 0)
        if length <= 0 then return nil end
        local buffer = ffi.new("wchar_t[?]", length)
        if kernel32.MultiByteToWideChar(65001, 0, value, -1, buffer, length) <= 0 then return nil end
        return buffer
    end
    local verb = to_wide("open")
    local path = to_wide(AUDIO_DIR)
    if not verb or not path then return json.encode({ ok = false, error = "path_conversion_failed" }) end
    local result = shell32.ShellExecuteW(nil, verb, path, nil, nil, 1)
    local opened = tonumber(ffi.cast("intptr_t", result)) > 32
    return json.encode({ ok = opened })
end

---@ffi
---Delete every downloaded theme track.
---@return string JSON { ok, removed }
function clear_audio_cache()
    local ok, result = pcall(function()
        local removed = 0
        for key, entry in pairs(cache) do
            if entry and entry.file then
                local path = join(AUDIO_DIR, entry.file)
                if fs and fs.exists and fs.exists(path) and pcall(fs.remove, path) then removed = removed + 1 end
            end
            for _, e in ipairs(AUDIO_EXTS) do
    pcall(fs.remove, join(AUDIO_DIR, tostring(key) .. "." .. e))
    pcall(fs.remove, join(AUDIO_DIR, tostring(key) .. "_b." .. e))
end
        end
        cache = {}
        mem_cache.soundtrack = {}
        mem_cache.khinsider = {}
        mem_cache.track_mp3 = {}
        save_cache()
        return json.encode({ ok = true, removed = removed })
    end)
    if not ok then logger:error("clear_audio_cache crashed: " .. tostring(result)); return json.encode({ ok = false, error = "internal_error" }) end
    return result
end

---@ffi
---List downloaded theme tracks.
---@return string JSON { ok, items }
function get_cache_list()
    return run_io("get_cache_list", function()
        local sizes = audio_dir_sizes()
        local items, count = {}, 0
        for key, entry in pairs(cache) do
            if entry and entry.file and sizes[entry.file] then
                items[tostring(key)] = { title_b64 = base64_encode(sanitize_text(entry.title or "")), name_b64 = base64_encode(sanitize_text(entry.name or "")), bytes = sizes[entry.file], ts = entry.ts or 0 }
                count = count + 1
                if count >= MAX_LIST_ITEMS then break end
            end
        end
        return json.encode({ ok = true, items = items })
    end)
end

---@ffi
---Delete the downloaded theme track for one game.
---@param app_id number Steam app id
---@return string JSON { ok, bytes }
function clear_cache_for(app_id)
    local ok, result = pcall(function()
        local key = tostring(app_id)
        local entry = cache[key]
        local freed = 0
        if entry and entry.file then
            local path = join(AUDIO_DIR, entry.file)
            if fs and fs.exists and fs.exists(path) then freed = file_size(path) end
            pcall(fs.remove, path)
        end
        for _, e in ipairs(AUDIO_EXTS) do
    pcall(fs.remove, join(AUDIO_DIR, key .. "." .. e))
    pcall(fs.remove, join(AUDIO_DIR, key .. "_b." .. e))
end
        cache[key] = nil
        save_cache()
        return json.encode({ ok = true, bytes = freed })
    end)
    if not ok then logger:error("clear_cache_for crashed: " .. tostring(result)); return json.encode({ ok = false, error = "internal_error" }) end
    return result
end

local MUSIC_BUTTON_PATCH = {
    find = [[\.AppButtonsContainer,children:\[\(0,(\w+)\.jsx\)]],
    file = [[chunk~[0-9a-f]+\.js|sp\.js]],
    transforms = {
        {
            match = [[\.AppButtonsContainer,children:\[\(0,(\w+)\.jsx\)]],
            replace = [[.AppButtonsContainer,children:[(0,\1.jsx)(#{{self}}?.hookedMusicButton?.MusicButton||(()=>null),{}),(0,\1.jsx)]],
        },
    },
}

local function sweep_orphans()
    if not (fs and fs.list and fs.remove) then return 0 end
    local entries = fs.list(AUDIO_DIR)
    if type(entries) ~= "table" then return 0 end
    local kept = {}
    for _, entry in pairs(cache) do
        if type(entry) == "table" and type(entry.file) == "string" then kept[entry.file] = true end
    end
    for _, entry in pairs(custom) do
        if type(entry) == "table" and type(entry.file) == "string" then kept[entry.file] = true end
    end
    if type(settings.fallback_file) == "string" and settings.fallback_file ~= "" then kept[settings.fallback_file] = true end
    local removed = 0
    for _, e in ipairs(entries) do
        local name = tostring(e.name or "")
        if e.is_file and not kept[name] and (name:match("^%d+%.%w+$") or name:match("^%d+_b%.%w+$") or name:match("^custom_%d+[%._]") or name:match("^fallback_%d+[%._]")) then
            pcall(fs.remove, join(AUDIO_DIR, name))
            removed = removed + 1
        end
    end
    return removed
end

local function run_boot()
    pcall(migrate_all_data)
    local prev_boot = tonumber(read_file(BOOT_MARKER) or "") or 0
    if prev_boot >= 1 then
        pcall(os.remove, RESOLVE_MARKER)
        pcall(function() logger:error("previous boot did not finish (attempt " .. prev_boot .. ")") end)
    end
    write_file(BOOT_MARKER, tostring(prev_boot + 1))
    load_state()
    pcall(restore_custom_backup)
    local ok_sweep, removed = pcall(sweep_orphans)
    if ok_sweep and (tonumber(removed) or 0) > 0 then
        pcall(function() logger:info("removed " .. tostring(removed) .. " orphaned track file(s)") end)
    end
    local prev = read_file(RESOLVE_MARKER)
    if prev and prev ~= "" then
        cache[prev] = nil
        save_cache()
        pcall(os.remove, RESOLVE_MARKER)
        pcall(function() logger:info("cleared stale cache for app " .. prev) end)
    end
    pcall(os.remove, BOOT_MARKER)
end

local function on_load()
    local ok, err = pcall(run_boot)
    if not ok then pcall(function() logger:error("boot failed: " .. tostring(err)) end) end
    pcall(millennium.ready)
    pcall(cleanup_legacy_worker)
end

local function on_unload()
    pcall(os.remove, BOOT_MARKER)
    pcall(save_cache)
    pcall(save_settings)
    pcall(save_custom)
    pcall(save_ignored)
end

return { on_load = on_load, on_unload = on_unload, patches = { MUSIC_BUTTON_PATCH } }
