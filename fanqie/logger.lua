-- fanqie/logger.lua — 只写 fanqie.log 文件。
-- 用法：local Log = require("fanqie.logger")，Log.info/warn/error/debug(...)
-- 带 %d/%s 占位符的用 Log.fmt(fmt, ...)，其余用 Log.info(...)（空格拼接）。
-- debug 仅在 developer_logs=true 时落盘。

local Log = {}
local LOG_MODULE = "[FanQie]"

-- State (module-level, shared across instances)
local _settings = nil
local _log_file_path = nil

-- Max log file size before rotation (512 KB)
local MAX_LOG_SIZE = 512 * 1024

function Log.init(settings)
    _settings = settings
    if settings and settings.cache_dir then
        local cache_dir = settings.cache_dir
        local parent_dir = cache_dir:match("^(.*)/[^/]+$") or cache_dir
        _log_file_path = parent_dir .. "/fanqie.log"
    elseif settings and settings.data_dir then
        _log_file_path = settings.data_dir .. "/fanqie.log"
    end
end

local function is_debug_enabled()
    if not _settings then return false end
    local advanced = _settings:get("advanced", {})
    return advanced.developer_logs == true
end

-- When debug logging is OFF: only WARN and ERROR
-- When debug logging is ON: all levels including INFO and DEBUG
local function should_log(level)
    if level == "WARN" or level == "ERROR" then
        return true
    end
    return is_debug_enabled()
end

-- Rotate log file if it exceeds MAX_LOG_SIZE
local function rotate_if_needed()
    if not _log_file_path then return end
    local lfs = require("libs/libkoreader-lfs")
    local ok, attr = pcall(function()
        return lfs.attributes(_log_file_path)
    end)
    if ok and attr and attr.size and attr.size > MAX_LOG_SIZE then
        local old_path = _log_file_path .. ".old"
        os.remove(old_path)
        os.rename(_log_file_path, old_path)
    end
end

local function format_args(...)
    local parts = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        if type(v) == "string" then
            table.insert(parts, v)
        else
            table.insert(parts, tostring(v))
        end
    end
    return table.concat(parts, " ")
end

local function write_to_file(level, message)
    if not _log_file_path then return end
    rotate_if_needed()
    local timestamp = os.date("%Y-%m-%d %H:%M:%S")
    local line = string.format("[%s] %s %s: %s\n", timestamp, LOG_MODULE, level, message)
    local file = io.open(_log_file_path, "a")
    if file then
        file:write(line)
        file:close()
    end
end

function Log.debug(...)
    if not should_log("DEBUG") then return end
    local message = format_args(...)
    write_to_file("DEBUG", message)
end

function Log.info(...)
    if not should_log("INFO") then return end
    local message = format_args(...)
    write_to_file("INFO", message)
end

-- printf 风格入口：显式带 %d/%s 占位符的日志走这里。
-- format_args 只做空格拼接（Log.info 的语义），带占位符的串会被原样印出来，
-- 所以带占位符一律用 Log.fmt，不要用 Log.info。
-- 格式串与参数不匹配时退化为拼接，绝不让日志本身抛错。
function Log.fmt(fmt, ...)
    if not should_log("INFO") then return end
    if select("#", ...) == 0 then
        write_to_file("INFO", tostring(fmt))
        return
    end
    local ok, message = pcall(string.format, fmt, ...)
    write_to_file("INFO", ok and message or format_args(fmt, ...))
end

function Log.warn(...)
    local message = format_args(...)
    write_to_file("WARN", message)
end

function Log.error(...)
    local message = format_args(...)
    write_to_file("ERROR", message)
end

-- Get log file path for menu display
function Log.get_log_file_path()
    return _log_file_path
end

-- Clear log file
function Log.clear_log()
    if _log_file_path then
        os.remove(_log_file_path)
        os.remove(_log_file_path .. ".old")
    end
end

return Log
