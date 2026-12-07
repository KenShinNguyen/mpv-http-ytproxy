local msg = require 'mp.msg'
local utils = require 'mp.utils'

-- Configurable with --script-opts=http-ytproxy-chunk-size=33554432 and
-- --script-opts=http-ytproxy-log-level=debug
local opts = {
    ["chunk-size"] = 10485760,
    ["log-level"] = "warn",
    ["install-dir"] = "",
    -- Extra hosts to route through the proxy, comma-separated, e.g. a private
    -- Invidious or Piped instance: "tube.example.org,piped.example.net".
    -- A host matches itself and every subdomain of it.
    ["extra-hosts"] = "",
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

-- One ready file per mpv process. A single shared name let two mpv windows
-- opened at once delete or read each other's file, so the second window
-- either timed out or pointed at the first window's proxy.
local ready_file = script_dir .. "/.ready-port-" .. tostring(utils.getpid())

-- YouTube itself plus the front-ends that serve its media. Matched against
-- the host only, as the host itself or a subdomain of it, so a URL that merely
-- mentions youtube.com in its query string is not proxied.
local domains = {
    "youtube.com",
    "youtu.be",
    "youtube-nocookie.com",
    "googlevideo.com",
    "yewtu.be",
    "piped.video",
    "piped.kavin.rocks",
    "yt.artemislena.eu",
}
for host in opts["extra-hosts"]:gmatch("[^,%s]+") do
    domains[#domains + 1] = host:lower()
end

-- Port of the running proxy, or nil when none is running. The subprocess exit
-- callback clears it, so a proxy that dies gets replaced on the next file
-- instead of wedging the rest of the session.
local proxy_port = nil
local starting = false
-- Set once a launch fails. Without it every later YouTube file would stall for
-- the full readiness timeout again, for a proxy that is not going to start.
local launch_failed = false

local function host_is_supported(host)
    host = host:lower()
    -- Invidious instances are too many to list; most carry the name.
    if host:find("invidious", 1, true) then
        return true
    end
    for _, domain in ipairs(domains) do
        if host == domain or host:sub(-(#domain + 1)) == "." .. domain then
            return true
        end
    end
    return false
end

local function url_is_supported(url)
    if not url or url == "" then
        return false
    end
    -- ytdl://<video id> and ytdl://ytsearch:... are what memo's history and
    -- the uosc/console "open" prompts produce; yt-dlp resolves both to
    -- YouTube. ytdl://https://... wraps an ordinary URL.
    local rest = url:match("^ytdl://(.*)$")
    if rest then
        if rest:match("^[%w_-]+$") or rest:match("^ytsearch%w*:") then
            return true
        end
        url = rest:find("^%a[%w+.-]*://") and rest or ("https://" .. rest)
    end
    if url:match("^ytsearch%w*:") then
        return true
    end
    -- Strip any userinfo and port, keep the host.
    local authority = url:match("^https?://([^/?#]+)")
    if not authority then
        return false
    end
    local host = authority:gsub("^.*@", ""):gsub(":%d+$", "")
    return host_is_supported(host)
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
    -- Read once, then gone: the next launch writes a fresh one.
    os.remove(ready_file)
    if line and line:match("^%d+$") then
        return tonumber(line)
    end
    -- The proxy reports its own startup failure here, e.g. a damaged key.
    if line and line:match("^error: ") then
        return nil, line:sub(8)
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
    if not file_exists(binary) then
        msg.error("missing " .. binary .. " -- rerun the installer")
        return nil
    end

    -- The CA is only ever trusted by this mpv, so a missing or half-deleted
    -- pair is simply regenerated rather than sending the user back to the
    -- installer.
    local cert, key = script_dir .. "/cert.pem", script_dir .. "/key.pem"
    if not (file_exists(cert) and file_exists(key)) then
        msg.info("no CA in " .. script_dir .. ", generating one")
        mp.command_native({
            name = "subprocess",
            playback_only = false,
            args = {binary, "--generate-ca", "-c", cert, "-k", key},
        })
        if not (file_exists(cert) and file_exists(key)) then
            msg.error("could not generate the CA in " .. script_dir ..
                      " -- is the directory writable?")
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
        -- The proxy exits by itself if this mpv dies without cleaning up
        -- (crash, kill -9, Task Manager), instead of lingering forever.
        "--parent-pid", tostring(utils.getpid()),
    }

    mp.command_native_async({
        name = "subprocess",
        capture_stdout = false,
        playback_only = false,
        args = args,
    }, function(_success, _result, _err)
        -- The proxy should outlive every file in the session, so getting here
        -- means it exited. Next file will start a fresh one.
        -- Only a proxy that once ran is restarted; one that never came up is
        -- already marked failed by launch().
        if proxy_port then
            proxy_port = nil
            msg.warn("http-ytproxy exited, will restart on the next file")
        end
    end)

    -- Pointing mpv at the port before it is listening is what produced
    -- sporadic "Connection refused" on the first file.
    await_ready_file(5)
    local port, err = read_ready_port()
    if err then
        msg.error("http-ytproxy failed to start: " .. err)
        msg.error("delete cert.pem and key.pem in " .. script_dir .. " to regenerate them")
    elseif not port then
        msg.error("http-ytproxy did not report a port within 5s")
    end
    return port
end

local function user_has_proxy()
    -- http-proxy here is the global value: ours is file-local and mpv has
    -- already put the global one back by the time the next file loads.
    local proxy = mp.get_property("http-proxy")
    if proxy and proxy ~= "" then
        return true
    end
    -- Read as a table so "geo-verification-proxy=" and the like do not count.
    local raw = mp.get_property_native("ytdl-raw-options")
    return type(raw) == "table" and raw.proxy ~= nil and raw.proxy ~= ""
end

local function init()
    local script_opts = mp.get_property_native("options/script-opts")
    if script_opts and script_opts["http-ytproxy"] == "no" then
        return
    end

    -- path is what the user opened; stream-open-filename is what mpv will
    -- actually open, which ytdl_hook rewrites to an edl:// list of
    -- googlevideo URLs. Checking both makes this independent of whether
    -- ytdl_hook has run yet.
    if not (url_is_supported(mp.get_property("path")) or
            url_is_supported(mp.get_property("stream-open-filename"))) then
        return
    end

    -- Leave the user's own proxy configuration alone.
    if user_has_proxy() then
        return
    end

    if not proxy_port then
        if starting or launch_failed then
            return
        end
        starting = true
        proxy_port = launch()
        starting = false
        if not proxy_port then
            launch_failed = true
            msg.warn("playing without http-ytproxy for the rest of this session")
            return
        end
    end

    -- File-local: mpv restores the previous values when this file ends, so a
    -- local file, a Twitch stream or anything else played afterwards goes out
    -- directly instead of through the proxy with only its CA trusted.
    mp.set_property("file-local-options/http-proxy", "http://127.0.0.1:" .. proxy_port)
    -- Trust the proxy's CA and keep verifying, instead of switching
    -- verification off. Every leaf certificate the proxy mints is signed by
    -- this CA, and while http-proxy is set all traffic goes through the proxy,
    -- so nothing else needs the system trust store.
    mp.set_property("file-local-options/tls-ca-file", script_dir .. "/cert.pem")
    mp.set_property("file-local-options/tls-verify", "yes")
end

-- A hook, not the start-file event: events reach scripts asynchronously, so
-- with start-file mpv could already be opening the stream before http-proxy
-- was set. on_load blocks loading until it returns. Priority 9 runs it ahead
-- of ytdl_hook (10), so the proxy is up while yt-dlp is still extracting.
mp.add_hook("on_load", 9, init)

mp.register_event("shutdown", function()
    os.remove(ready_file)
end)
