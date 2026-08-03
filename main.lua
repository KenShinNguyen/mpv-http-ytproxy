local msg = require 'mp.msg'

-- Configurable with --script-opts=http-ytproxy-chunk-size=33554432 and
-- --script-opts=http-ytproxy-log-level=debug
local opts = {
    ["chunk-size"] = 10485760,
    ["log-level"] = "warn",
    ["install-dir"] = "",
}
require('mp.options').read_options(opts, "http-ytproxy")

-- mp.get_script_directory() only returns a path when mpv loaded this as a
-- script *directory* (scripts/http-ytproxy/main.lua). Installed as a lone
-- scripts/http-ytproxy.lua it returns nil, and the proxy binary and CA that
-- live beside main.lua cannot be located.
local script_dir = opts["install-dir"]
if script_dir == "" then
    script_dir = mp.get_script_directory()
end

if not script_dir or script_dir == "" then
    msg.error("cannot locate the install directory, so http-ytproxy is disabled.")
    msg.error("Install as a script directory, with the binary and CA beside main.lua:")
    msg.error("  ~/.config/mpv/scripts/http-ytproxy/main.lua")
    msg.error("Not as a single file:")
    msg.error("  ~/.config/mpv/scripts/http-ytproxy.lua")
    msg.error("Or point at the directory yourself:")
    msg.error("  --script-opts=http-ytproxy-install-dir=/path/to/http-ytproxy")
    -- "do return end" rather than a bare return: a return has to be the last
    -- statement in its block, and this one is mid-chunk.
    do return end
end

local ready_file = script_dir .. "/.ready-port"

-- YouTube itself plus the front-ends that serve its media. Lua patterns, so
-- dots and dashes are escaped.
local host_patterns = {
    "youtube%.com",
    "youtu%.be",
    "youtube%-nocookie%.com",
    "googlevideo%.com",
    "yewtu%.be",
    "invidious",
    "piped%.video",
    "piped%.kavin%.rocks",
    "yt%.artemislena%.eu",
}

-- Port of the running proxy, or nil when none is running. The subprocess exit
-- callback clears it, so a proxy that dies gets replaced on the next file
-- instead of wedging the rest of the session.
local proxy_port = nil
-- The last http-proxy value we set. Kept separately from proxy_port so that
-- after a crash we can still tell our own leftover setting apart from a proxy
-- the user configured themselves.
local our_proxy_url = nil
local starting = false

local function url_is_supported(url)
    if url:find("^https://") == nil then
        return false
    end
    for _, pattern in ipairs(host_patterns) do
        if url:find(pattern) then
            return true
        end
    end
    return false
end

-- Windows has no sleep command, so the wait is delegated to the proxy binary's
-- own --await-file mode rather than to a shell utility.
local is_windows = package.config:sub(1, 1) == "\\"
local binary = script_dir .. "/http-ytproxy" .. (is_windows and ".exe" or "")

local function await_ready_file(timeout_seconds)
    mp.command_native({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        args = {binary, "--await-file", ready_file, "--await-timeout", tostring(timeout_seconds)},
    })
end

local function read_ready_port()
    local f = io.open(ready_file, "r")
    if not f then
        return nil
    end
    local line = f:read("*l")
    f:close()
    if line and line:match("^%d+$") then
        return tonumber(line)
    end
    return nil
end

local function file_exists(path)
    local f = io.open(path, "r")
    if f then
        f:close()
        return true
    end
    return false
end

-- Starts the proxy and returns the port it actually bound, or nil on failure.
local function launch()
    -- Naming the missing file beats letting the subprocess fail silently and
    -- reporting only that no port ever arrived.
    for _, path in ipairs({binary, script_dir .. "/cert.pem", script_dir .. "/key.pem"}) do
        if not file_exists(path) then
            msg.error("missing " .. path .. " -- rerun the installer")
            return nil
        end
    end

    os.remove(ready_file)

    local args = {
        binary,
        "-c", script_dir .. "/cert.pem",
        "-k", script_dir .. "/key.pem",
        "-r", tostring(opts["chunk-size"]),
        -- Port 0 lets the OS pick a free one, so a second mpv or anything
        -- already holding a fixed port can no longer collide with us.
        "-p", "0",
        "--ready-file", ready_file,
        "--log-level", opts["log-level"],
    }

    mp.command_native_async({
        name = "subprocess",
        capture_stdout = false,
        playback_only = false,
        args = args,
    }, function(_success, _result, _err)
        -- The proxy should outlive every file in the session, so getting here
        -- means it exited. Next file will start a fresh one.
        proxy_port = nil
        msg.warn("http-ytproxy exited, will restart on the next file")
    end)

    -- Pointing mpv at the port before it is listening is what produced
    -- sporadic "Connection refused" on the first file.
    await_ready_file(5)
    local port = read_ready_port()
    if not port then
        msg.error("http-ytproxy did not report a port within 5s")
    end
    return port
end

local function init()
    local script_opts = mp.get_property_native("options/script-opts")
    if script_opts and script_opts["http-ytproxy"] == "no" then
        return
    end

    local url = mp.get_property("stream-open-filename")
    if url == nil or not url_is_supported(url) then
        return
    end

    -- Leave the user's own proxy configuration alone.
    local proxy = mp.get_property("http-proxy")
    local ytdl_raw_options = mp.get_property("ytdl-raw-options")
    if (proxy and proxy ~= "" and proxy ~= our_proxy_url) or
       (ytdl_raw_options and ytdl_raw_options:match("proxy=([^ ]+)")) then
        return
    end

    if not proxy_port then
        if starting then
            return
        end
        starting = true
        proxy_port = launch()
        starting = false
        if not proxy_port then
            return
        end
    end

    our_proxy_url = "http://127.0.0.1:" .. proxy_port
    mp.set_property("http-proxy", our_proxy_url)
    -- Trust the proxy's CA and keep verifying, instead of switching
    -- verification off for the whole session. Every leaf certificate the proxy
    -- mints is signed by this CA, and while http-proxy is set all traffic goes
    -- through the proxy, so nothing else needs the system trust store.
    mp.set_property("tls-ca-file", script_dir .. "/cert.pem")
    mp.set_property("tls-verify", "yes")
end

mp.register_event("start-file", init)
