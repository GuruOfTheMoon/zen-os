-- Normalized global Manga performance settings (preload and cache limits).
-- Values come from config.manga; missing or invalid fields fall back to the
-- defaults the reader and caches have used since M4/M6.
local M = {}

M.DEFAULTS = {
    preload_pages = 2,
    cover_max_mb = 40,
    page_max_mb = 200,
}

M.PRELOAD_CHOICES = { 0, 1, 2, 3 }
M.COVER_MB_CHOICES = { 20, 40, 80, 160 }
M.PAGE_MB_CHOICES = { 100, 200, 400, 800 }

local function clamp_int(value, min, max, fallback)
    local number = tonumber(value)
    if not number or number ~= number then return fallback end
    number = math.floor(number)
    if number < min then return min end
    if number > max then return max end
    return number
end

local function get_config()
    local plugin = rawget(_G, "__ZEN_UI_PLUGIN")
    if type(plugin) == "table" and type(plugin.config) == "table" then
        return plugin.config
    end
    local ok, manager = pcall(require, "config/manager")
    if ok and type(manager) == "table" and type(manager.get) == "function" then
        local ok_get, config = pcall(manager.get)
        if ok_get then return config end
    end
end

function M.read(config)
    config = config or get_config()
    local manga = type(config) == "table" and config.manga or nil
    local cache = type(manga) == "table" and manga.cache or nil
    return {
        preload_pages = clamp_int(type(manga) == "table" and manga.preload_pages or nil,
            0, 3, M.DEFAULTS.preload_pages),
        cover_max_mb = clamp_int(type(cache) == "table" and cache.cover_max_mb or nil,
            10, 1024, M.DEFAULTS.cover_max_mb),
        page_max_mb = clamp_int(type(cache) == "table" and cache.page_max_mb or nil,
            20, 4096, M.DEFAULTS.page_max_mb),
    }
end

function M.preload_pages(config)
    return M.read(config).preload_pages
end

function M.cache_limits(config)
    local values = M.read(config)
    return values.cover_max_mb, values.page_max_mb
end

return M
