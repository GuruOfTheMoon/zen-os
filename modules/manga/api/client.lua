-- HTTP/GraphQL client for Suwayomi-Server (see docs/plans/manga-tab.md §5-§6).
--
-- https://host (default port) reuses the shared metadata transport for TLS,
-- CA bundle and timeouts. Plain http (LAN) and non-default https ports use the
-- small LuaSocket fallback below. Both are bypassed when opts.transport is
-- supplied for tests; a transport receives the request table and returns a
-- response table ({ status, headers, body? , path? }) or nil, err.
local json = require("json")
local sha2 = require("ffi/sha2")
local Http = require("modules/filebrowser/metadata/http")
local logger = require("common/zen_logger").new("manga_api")

local M = {}

local USER_AGENT = "ZenOS/0.1 (KOReader)"
local BLOCK_TIMEOUT = 15
local TOTAL_TIMEOUT = 30
local MAX_JSON_BYTES = 2 * 1024 * 1024
local MAX_IMAGE_BYTES = 12 * 1024 * 1024
local ERROR_KINDS = {
    offline = true,
    unauthorized = true,
    forbidden = true,
    rate_limited = true,
    server = true,
    malformed = true,
    network = true,
    graphql = true,
    not_found = true,
}

local MODULE_ROOT
do
    local source = debug.getinfo(1, "S").source or ""
    if source:sub(1, 1) == "@" then
        MODULE_ROOT = source:sub(2):match("^(.*)/modules/manga/api/client%.lua$")
    end
end

local function failure(kind, status, message)
    local err = { kind = kind }
    if status then err.status = status end
    if type(message) == "string" and message ~= "" then err.message = message end
    return err
end

local function status_error(status, auth_enabled, is_download)
    if not status then return failure("malformed") end
    if status >= 200 and status <= 299 then return nil end
    if status == 401 then return failure("unauthorized", status) end
    if status == 403 then return failure("forbidden", status) end
    if status == 404 then
        if is_download and auth_enabled then
            return failure("unauthorized", status)
        end
        return failure("not_found", status)
    end
    if status == 429 then return failure("rate_limited", status) end
    if status >= 500 and status <= 599 then return failure("server", status) end
    if status == 400 or status == 422 then return failure("malformed", status) end
    return failure("network", status)
end

local function normalize_transport_error(err, auth_enabled, is_download)
    if type(err) == "table" then
        local status = tonumber(err.status)
        local kind = err.kind
        if not ERROR_KINDS[kind] then
            if kind == nil and status then
                local mapped = status_error(status, auth_enabled, is_download)
                if mapped then
                    if type(err.message) == "string" and err.message ~= "" then
                        mapped.message = err.message
                    end
                    return mapped
                end
                return failure("malformed", status, err.message)
            end
            kind = "network"
        end
        local out = { kind = kind }
        if status then out.status = status end
        if type(err.message) == "string" and err.message ~= "" then
            out.message = err.message
        end
        return out
    elseif type(err) == "string" and err ~= "" then
        return failure("network", nil, err)
    end
    return failure("network")
end

local function valid_hostname(host)
    if host == "" or #host > 253 then return false end
    if host:sub(1, 1) == "." or host:sub(-1) == "." or host:find("%.%.") then
        return false
    end
    for label in host:gmatch("[^%.]+") do
        if #label > 63 then return false end
        if not (label:match("^[%w]$") or label:match("^[%w][%w%-]*[%w]$")) then
            return false
        end
    end
    return true
end

-- Accepts http(s)://host[:port] and strips trailing slashes; paths, queries,
-- fragments and userinfo are rejected because the base is only an origin.
local function parse_base_url(value)
    if type(value) ~= "string" then return nil end
    local url = value:match("^%s*(.-)%s*$")
    if not url or url == "" or url:find("[%s%c]") then return nil end
    url = url:gsub("/+$", "")
    local scheme, rest = url:match("^(%a[%w%+%.%-]*)://(.*)$")
    if not scheme then return nil end
    scheme = scheme:lower()
    if scheme ~= "http" and scheme ~= "https" then return nil end
    if rest == "" or rest:find("[/?#@]") then return nil end
    local host, port_text = rest:match("^([^:]+):(%d+)$")
    if not host then
        if rest:find(":", 1, true) then return nil end
        host = rest
    end
    host = host:lower()
    if not valid_hostname(host) then return nil end
    local port
    if port_text then
        port = tonumber(port_text)
        if not port or port < 1 or port > 65535 then return nil end
    end
    local normalized = scheme .. "://" .. host
    if port then normalized = normalized .. ":" .. tostring(port) end
    return normalized, scheme, host, port
end

local function is_online()
    -- Android's JNI connectivity query aborts forked workers; let HTTP report failures.
    local ok_device, device = pcall(require, "device")
    if ok_device and type(device) == "table" and type(device.isAndroid) == "function"
            and device:isAndroid() then
        return true
    end
    local ok_network, NetworkManager = pcall(require, "ui/network/manager")
    if not ok_network or not NetworkManager
            or type(NetworkManager.isConnected) ~= "function" then
        return true
    end
    local ok, value = pcall(NetworkManager.isConnected, NetworkManager)
    return not ok or value ~= false
end

local function resolve_password(self)
    local getter = self._password_getter
    if getter == nil then
        local ok, module = pcall(require, "config/manga_password")
        if ok and type(module) == "table" and type(module.get) == "function" then
            getter = module.get
        else
            getter = false
        end
        self._password_getter = getter
    end
    if type(getter) ~= "function" then return "" end
    local ok, value = pcall(getter)
    if not ok then
        logger.warn("manga password getter failed")
        return ""
    end
    return value == nil and "" or tostring(value)
end

local function request_headers(self, extra)
    local headers = { ["User-Agent"] = USER_AGENT }
    for key, value in pairs(extra or {}) do headers[key] = value end
    if self.auth_mode == "basic_auth" then
        headers["Authorization"] = "Basic "
            .. sha2.bin_to_base64(self.username .. ":" .. resolve_password(self))
    end
    return headers
end

local function ca_bundle_path()
    local candidates = {}
    if MODULE_ROOT then
        candidates[#candidates + 1] = MODULE_ROOT
            .. "/modules/filebrowser/metadata/ca-bundle.crt"
    end
    candidates[#candidates + 1] = "data/ca-bundle.crt"
    candidates[#candidates + 1] = "./data/ca-bundle.crt"
    candidates[#candidates + 1] = "/etc/ssl/certs/ca-certificates.crt"
    candidates[#candidates + 1] = "/etc/ssl/cert.pem"
    candidates[#candidates + 1] = "/etc/pki/tls/certs/ca-bundle.crt"
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then return nil end
    for _i, path in ipairs(candidates) do
        if lfs.attributes(path, "mode") == "file" then return path end
    end
end

local function hostname_matches(pattern, hostname)
    if type(pattern) ~= "string" or pattern:find("%z") then return false end
    pattern = pattern:lower()
    hostname = hostname:lower()
    if pattern == hostname then return true end
    if pattern:sub(1, 2) ~= "*." then return false end
    local suffix = pattern:sub(2)
    if hostname:sub(-#suffix) ~= suffix then return false end
    local label = hostname:sub(1, #hostname - #suffix)
    return label ~= "" and not label:find(".", 1, true)
end

local function certificate_matches(certificate, hostname)
    if type(certificate) ~= "userdata" and type(certificate) ~= "table" then
        return false
    end
    local ok, extensions = pcall(certificate.extensions, certificate)
    if not ok or type(extensions) ~= "table" then return false end
    local function find_dns(value)
        if type(value) ~= "table" then return false end
        for key, child in pairs(value) do
            if key == "dNSName" and type(child) == "table" then
                for _i, name in ipairs(child) do
                    if hostname_matches(name, hostname) then return true end
                end
            elseif type(child) == "table" and find_dns(child) then
                return true
            end
        end
        return false
    end
    return find_dns(extensions)
end

-- Same verified TLS setup as modules/filebrowser/metadata/http.lua, needed
-- here because that module only supports the default HTTPS port.
local function verified_create(https, cafile, expected_host)
    local base_create = https.tcp({
        protocol = "any",
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" },
        verify = { "peer", "fail_if_no_peer_cert" },
        cafile = cafile,
    })
    if type(base_create) ~= "function" then return nil end
    return function()
        local connection = base_create()
        if type(connection) ~= "table" or type(connection.connect) ~= "function" then
            return connection
        end
        local connect = connection.connect
        function connection:connect(host, port)
            local connected, err = connect(self, host, port)
            if not connected then return nil, err end
            local certificate = self.sock and self.sock:getpeercertificate()
            if host ~= expected_host or not certificate_matches(certificate, host) then
                pcall(self.close, self)
                return nil, "TLS hostname verification failed"
            end
            return connected
        end
        return connection
    end
end

local function transport_module()
    local ok_http, http = pcall(require, "socket.http")
    local ok_ltn12, ltn12 = pcall(require, "ltn12")
    if not ok_http or not ok_ltn12 or type(http) ~= "table"
            or type(http.request) ~= "function"
            or type(ltn12) ~= "table" or type(ltn12.source) ~= "table"
            or type(ltn12.source.string) ~= "function" then
        return nil
    end
    local ok_su, socketutil = pcall(require, "socketutil")
    return {
        http = http,
        ltn12 = ltn12,
        socketutil = ok_su and type(socketutil) == "table" and socketutil or nil,
    }
end

local function fallback_create(request)
    if request.scheme ~= "https" then return true end
    local ok_https, https = pcall(require, "ssl.https")
    if not ok_https or type(https) ~= "table" or type(https.tcp) ~= "function" then
        return nil, failure("network")
    end
    local cafile = ca_bundle_path()
    local create = cafile and verified_create(https, cafile, request.host)
    if not create then return nil, failure("network") end
    return create
end

local function set_timeouts(deps)
    local socketutil = deps.socketutil
    if socketutil and type(socketutil.set_timeout) == "function" then
        pcall(socketutil.set_timeout, socketutil, BLOCK_TIMEOUT, TOTAL_TIMEOUT)
    else
        pcall(function() deps.http.TIMEOUT = BLOCK_TIMEOUT end)
    end
end

local function reset_timeouts(deps)
    local socketutil = deps.socketutil
    if socketutil and type(socketutil.reset_timeout) == "function" then
        pcall(socketutil.reset_timeout, socketutil)
    end
end

local function copy_headers(headers)
    local out = {}
    if type(headers) == "table" then
        for key, value in pairs(headers) do out[key] = value end
    end
    return out
end

-- Plain HTTP (and explicit-port HTTPS) transport backed by LuaSocket.
local function fallback_request(request)
    if not is_online() then return nil, failure("offline") end
    local deps = transport_module()
    if not deps then return nil, failure("network") end
    local create, create_err = fallback_create(request)
    if not create then return nil, create_err end
    local chunks, bytes, too_large = {}, 0, false
    local max_bytes = tonumber(request.max_bytes) or MAX_JSON_BYTES
    local function sink(chunk)
        if not chunk then return 1 end
        bytes = bytes + #chunk
        if bytes > max_bytes then
            too_large = true
            return nil, "response too large"
        end
        chunks[#chunks + 1] = chunk
        return 1
    end
    local headers = copy_headers(request.headers)
    headers["Accept-Encoding"] = headers["Accept-Encoding"] or "identity"
    local source
    if request.body ~= nil then
        if type(request.body) ~= "string" then return nil, failure("malformed") end
        source = deps.ltn12.source.string(request.body)
    end
    local options = {
        url = request.url,
        method = request.method or "GET",
        headers = headers,
        sink = sink,
        source = source,
        redirect = false,
    }
    if create ~= true then options.create = create end
    set_timeouts(deps)
    local ok_call, result, code, response_headers = pcall(deps.http.request, options)
    reset_timeouts(deps)
    if too_large then return nil, failure("malformed") end
    if not ok_call or not result then return nil, failure("network") end
    local status = tonumber(code)
    if not status then return nil, failure("network") end
    return {
        status = status,
        headers = type(response_headers) == "table" and response_headers or {},
        body = table.concat(chunks),
    }
end

local function fallback_download(request)
    if not is_online() then return nil, failure("offline") end
    local deps = transport_module()
    if not deps then return nil, failure("network") end
    local create, create_err = fallback_create(request)
    if not create then return nil, create_err end
    local file = io.open(request.destination, "wb")
    if not file then return nil, failure("network") end
    local bytes, sink_error = 0, nil
    local max_bytes = tonumber(request.max_bytes) or MAX_IMAGE_BYTES
    local function sink(chunk)
        if not chunk then return 1 end
        bytes = bytes + #chunk
        if bytes > max_bytes then
            sink_error = "too_large"
            return nil, "image too large"
        end
        if not file:write(chunk) then
            sink_error = "write"
            return nil, "image write failed"
        end
        return 1
    end
    local headers = copy_headers(request.headers)
    headers["Accept-Encoding"] = headers["Accept-Encoding"] or "identity"
    local options = {
        url = request.url,
        method = "GET",
        headers = headers,
        sink = sink,
        redirect = false,
    }
    if create ~= true then options.create = create end
    set_timeouts(deps)
    local ok_call, result, code, response_headers = pcall(deps.http.request, options)
    reset_timeouts(deps)
    pcall(file.close, file)
    local status = tonumber(code)
    if ok_call and result and status == 200 and not sink_error and bytes > 0 then
        return {
            status = 200,
            headers = type(response_headers) == "table" and response_headers or {},
            path = request.destination,
        }
    end
    os.remove(request.destination)
    if sink_error == "too_large" then return nil, failure("malformed", status) end
    if sink_error == "write" then return nil, failure("network", status) end
    if not ok_call or not result or not status then
        return nil, failure("network")
    end
    if status == 200 then return nil, failure("malformed", status) end
    return {
        status = status,
        headers = type(response_headers) == "table" and response_headers or {},
    }
end

local function https_request(request)
    local response, err = Http.request{
        url = request.url,
        host = request.host,
        method = request.method or "POST",
        headers = request.headers,
        body = request.body,
    }
    if not response then
        return nil, normalize_transport_error(err, false, false)
    end
    return response
end

local function https_download(request)
    local ok, path, err = pcall(Http.download, request.url, request.destination,
        request.host, request.headers)
    if not ok then return nil, failure("network") end
    if path then
        return { status = 200, headers = {}, path = path }
    end
    local status = type(err) == "table" and tonumber(err.status) or nil
    if status then
        return { status = status, headers = {} }
    end
    return nil, normalize_transport_error(err, false, true)
end

local function default_perform(request)
    if request.scheme == "https" and request.port == nil then
        if request.method == "GET" and request.destination then
            return https_download(request)
        end
        return https_request(request)
    end
    if request.method == "GET" and request.destination then
        return fallback_download(request)
    end
    return fallback_request(request)
end

local function perform(self, request)
    if self.base_url == nil then return nil, failure("invalid_url") end
    if self._transport ~= nil then
        if type(self._transport) ~= "function" then
            return nil, failure("malformed")
        end
        local ok, response, err = pcall(self._transport, request)
        if not ok then
            logger.warn("manga transport crashed")
            return nil, failure("network")
        end
        if not response then
            return nil, normalize_transport_error(err, self.auth_mode == "basic_auth",
                request.destination ~= nil)
        end
        if type(response) ~= "table" then return nil, failure("malformed") end
        return response
    end
    return default_perform(request)
end

local JSON_NULL = type(json.util) == "table" and json.util.null or nil

local function is_json_null(value)
    if value == nil or value == false then return true end
    if JSON_NULL ~= nil and value == JSON_NULL then return true end
    local kind = type(value)
    return kind == "userdata" or kind == "function"
end

local GRAPHQL_ERROR_WRAPPER = "^Exception while fetching data%s*%([^%)]*%)%s*:?%s*"

-- GraphQL Java prefixes failures with the resolver path and appends the full
-- Java stack trace; only the first line after the wrapper is useful in the UI.
local function sanitize_graphql_message(message)
    if type(message) ~= "string" then return nil end
    local first = message:match("^([^\r\n]*)") or ""
    first = first:gsub("^%s+", ""):gsub("%s+$", "")
    while true do
        local stripped, count = first:gsub(GRAPHQL_ERROR_WRAPPER, "")
        first = stripped
        if count == 0 then break end
    end
    first = first:gsub("^%s+", ""):gsub("%s+$", "")
    if first == "" then return nil end
    return first
end

local function graphql_error(decoded)
    local errors = decoded.errors
    if is_json_null(errors) then return nil end
    if type(errors) == "table" then
        local first = errors[1]
        if first == nil and type(errors.message) == "string" then
            first = errors
        end
        if first == nil or is_json_null(first) then return nil end
        local message
        if type(first) == "table" then
            message = type(first.message) == "string" and first.message or nil
        elseif type(first) == "string" then
            message = first
        end
        message = sanitize_graphql_message(message)
        if message == nil then message = "GraphQL error" end
        return { kind = "graphql", message = message }
    end
    local message = sanitize_graphql_message(tostring(errors))
    return { kind = "graphql", message = message or "GraphQL error" }
end

local function validate_download_path(path)
    if type(path) ~= "string" or path == "" then return nil end
    if path:sub(1, 1) ~= "/" or path:sub(1, 2) == "//" then return nil end
    if path:find("[%s%c]") or path:find("\\", 1, true) then return nil end
    return path
end

local function make_directory(path)
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then return false end
    if lfs.attributes(path, "mode") == "directory" then return true end
    if lfs.mkdir(path) then return true end
    local parent = path:match("^(.*)/[^/]+$")
    if not parent or parent == "" or parent == path then return false end
    if not make_directory(parent) then return false end
    return lfs.mkdir(path) == true
end

local function ensure_parent_directory(destination)
    local parent = destination:match("^(.*)/[^/]+$")
    if not parent or parent == "" or parent == "." then return true end
    return make_directory(parent)
end

local Client = {}
Client.__index = Client

function Client:graphql(query, variables)
    if self.base_url == nil then return nil, failure("invalid_url") end
    if type(query) ~= "string" or query == "" then
        return nil, failure("malformed")
    end
    if variables ~= nil and type(variables) ~= "table" then
        return nil, failure("malformed")
    end
    local ok_encode, body = pcall(json.encode, {
        query = query,
        variables = variables or {},
    })
    if not ok_encode or type(body) ~= "string" then
        return nil, failure("malformed")
    end
    local response, err = perform(self, {
        method = "POST",
        url = self.base_url .. "/api/graphql",
        scheme = self.scheme,
        host = self.host,
        port = self.port,
        headers = request_headers(self, {
            ["Accept"] = "application/json",
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#body),
        }),
        body = body,
        max_bytes = MAX_JSON_BYTES,
    })
    if not response then return nil, err end
    local status = tonumber(response.status)
    if not status then return nil, failure("malformed") end
    local http_err = status_error(status, self.auth_mode == "basic_auth", false)
    if http_err then return nil, http_err end
    if type(response.body) ~= "string" or response.body == "" then
        return nil, failure("malformed", status)
    end
    local ok_decode, decoded = pcall(json.decode, response.body)
    if not ok_decode or type(decoded) ~= "table" then
        return nil, failure("malformed", status)
    end
    local graphql_err = graphql_error(decoded)
    if graphql_err then return nil, graphql_err end
    if type(decoded.data) ~= "table" then
        return nil, failure("malformed", status)
    end
    return decoded.data
end

-- True when a connection is likely available; lets offline reading skip a
-- blocking progress flush on close. Callers should treat errors as online and
-- let the transport report the real failure.
function Client:isOnline()
    return is_online()
end

function Client:download(path, destination)
    if self.base_url == nil then return nil, failure("invalid_url") end
    path = validate_download_path(path)
    if not path then return nil, failure("malformed") end
    if type(destination) ~= "string" or destination == "" then
        return nil, failure("malformed")
    end
    if not ensure_parent_directory(destination) then
        return nil, failure("network")
    end
    local response, err = perform(self, {
        method = "GET",
        url = self.base_url .. path,
        scheme = self.scheme,
        host = self.host,
        port = self.port,
        headers = request_headers(self),
        destination = destination,
        max_bytes = MAX_IMAGE_BYTES,
    })
    if not response then return nil, err end
    local status = tonumber(response.status)
    if not status then return nil, failure("malformed") end
    local http_err = status_error(status, self.auth_mode == "basic_auth", true)
    if http_err then
        if response.path then os.remove(destination) end
        return nil, http_err
    end
    if response.path ~= nil then
        if type(response.path) ~= "string" or response.path == "" then
            return nil, failure("malformed", status)
        end
        return destination
    end
    local body = response.body
    if type(body) ~= "string" then return nil, failure("malformed", status) end
    if #body == 0 or #body > MAX_IMAGE_BYTES then
        os.remove(destination)
        return nil, failure("malformed", status)
    end
    local file, open_err = io.open(destination, "wb")
    if not file then
        logger.warn("could not open manga image destination", open_err)
        return nil, failure("network")
    end
    local wrote, write_err = file:write(body)
    local closed = file:close()
    if not wrote or closed == nil then
        os.remove(destination)
        logger.warn("could not write manga image", write_err)
        return nil, failure("network")
    end
    return destination
end

function M.new(server, opts)
    server = type(server) == "table" and server or {}
    opts = type(opts) == "table" and opts or {}
    local base_url, scheme, host, port = parse_base_url(server.base_url)
    local username = server.username
    if username == nil or username == false then
        username = ""
    else
        username = tostring(username)
    end
    return setmetatable({
        base_url = base_url,
        scheme = scheme,
        host = host,
        port = port,
        auth_mode = server.auth_mode == "basic_auth" and "basic_auth" or "none",
        username = username,
        _password_getter = opts.password_getter,
        _transport = opts.transport,
    }, Client)
end

return M
