local msg = require 'mp.msg'
local utils = require 'mp.utils'

-- Configurable with --script-opts=http-ytproxy-chunk-size=33554432 and
-- --script-opts=http-ytproxy-log-level=debug
local opts = {
    ["chunk-size"] = 10485760,
    ["adaptive-chunks"] = false,
    ["hls-prefetch"] = 4,
    ["web-safari"] = true,
    ["log-level"] = "warn",
    ["install-dir"] = "",
    -- Extra hosts to route through the proxy, comma-separated, e.g. a private
    -- Invidious or Piped instance: "tube.example.org,piped.example.net".
    -- A host matches itself and every subdomain of it.
    ["extra-hosts"] = "",
}
require('mp.options').read_options(opts, "http-ytproxy")

local depth = math.max(0, math.min(4, math.floor(opts["hls-prefetch"])))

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
-- Whether the file now playing was routed through the proxy. Set by init(),
-- cleared on end-file. A proxy that dies while this is set has to be brought
-- back at once, not on the next file.
local file_uses_proxy = false
-- Bumped by every launch, so the exit callback of a proxy that has already
-- been replaced does not act on its successor's behalf.
local generation = 0
-- Times of recent unplanned restarts, for the crash-loop limit below.
local restarts = {}
local MAX_RESTARTS, RESTART_WINDOW = 3, 60
-- Position to resume at when a file is reloaded onto a new port.
local resume = nil
local shutting_down = false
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

local on_proxy_exit

-- Starts the proxy and returns the port it actually bound, or nil on failure.
-- port defaults to 0, which lets the OS pick a free one.
local function launch(port)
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
        "--hls-prefetch", tostring(depth),
        -- Port 0 lets the OS pick a free one, so a second mpv or anything
        -- already holding a fixed port can no longer collide with us. A
        -- restart asks for the port mpv is already pointed at instead.
        "-p", tostring(port or 0),
        "--ready-file", ready_file,
        "--log-level", opts["log-level"],
        -- The proxy exits by itself if this mpv dies without cleaning up
        -- (crash, kill -9, Task Manager), instead of lingering forever.
        "--parent-pid", tostring(utils.getpid()),
        -- Replace a CA this binary did not make. Installs from before
        -- --generate-ca used openssl, and on macOS, where openssl is
        -- LibreSSL, mpv's TLS can reject such a CA outright.
        "--upgrade-ca",
    }

    if opts["adaptive-chunks"] then args[#args + 1] = "--adaptive-chunks" end

    generation = generation + 1
    local gen = generation
    mp.command_native_async({
        name = "subprocess",
        capture_stdout = false,
        playback_only = false,
        args = args,
    }, function()
        -- The proxy should outlive every file in the session, so getting here
        -- means it exited.
        if gen == generation then
            on_proxy_exit()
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

local function proxy_url(port)
    return "http://127.0.0.1:" .. port
end

-- Whether another unplanned restart is allowed, recording it if so. A proxy
-- that keeps dying would otherwise be restarted forever.
local function may_restart()
    local now = os.time()
    local recent = {}
    for _, t in ipairs(restarts) do
        if now - t < RESTART_WINDOW then
            recent[#recent + 1] = t
        end
    end
    restarts = recent
    if #restarts >= MAX_RESTARTS then
        return false
    end
    restarts[#restarts + 1] = now
    return true
end

function on_proxy_exit()
    local old_port = proxy_port
    proxy_port = nil
    -- Never came up (launch() already reported that), or mpv is quitting.
    if not old_port or shutting_down then
        return
    end
    if not file_uses_proxy then
        msg.warn("http-ytproxy exited, will restart on the next file")
        return
    end
    if not may_restart() then
        launch_failed = true
        msg.error("http-ytproxy keeps exiting; playing without it for the rest of this session")
        return
    end

    -- mpv is still pointed at old_port. Bring the proxy back on that same
    -- port and nothing else has to change: mpv opens every stream with
    -- reconnect=1 and retries for up to 7s, so ffmpeg picks it up by itself.
    msg.warn("http-ytproxy exited during playback, restarting it")
    starting = true
    proxy_port = launch(old_port)
    if proxy_port then
        starting = false
        msg.info("http-ytproxy is back on port " .. proxy_port)
        return
    end

    -- Something else took the port. A new one means reloading the file,
    -- because mpv reads http-proxy only when it opens a stream. Resume where
    -- playback was.
    proxy_port = launch(0)
    starting = false
    if not proxy_port then
        launch_failed = true
        msg.error("could not restart http-ytproxy; playing without it for the rest of this session")
        return
    end
    resume = {
        path = mp.get_property("path"),
        pos = mp.get_property_number("time-pos"),
    }
    msg.warn("http-ytproxy restarted on a new port, reloading the file")
    mp.commandv("playlist-play-index", "current")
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

-- Add Safari alongside the normal clients only on YouTube. Preserve explicit
-- extractor settings, cookies and the user's format selector.
local function add_safari()
    if not opts["web-safari"] or opts["web-safari"] == "no" then return end
    local url = mp.get_property("stream-open-filename") or mp.get_property("path") or ""
    if url:match("^edl://") then url = mp.get_property("path") or "" end
    url = url:gsub("^ytdl://", "")
    local host = (url:match("^https?://([^/:?#]+)") or ""):lower()
    if not (host == "youtube.com" or host:match("%.youtube%.com$") or host == "youtu.be"
        or host == "youtube-nocookie.com" or host:match("%.youtube%-nocookie%.com$")) then return end
    local raw = mp.get_property_native("ytdl-raw-options", {}) or {}
    if type(raw) ~= "table" or raw["extractor-args"] ~= nil then return end
    local updated = {}
    for name, value in pairs(raw) do updated[name] = value end
    updated["extractor-args"] = "youtube:player_client=default,web_safari"
    mp.set_property_native("file-local-options/ytdl-raw-options", updated)
end

local function init()
    file_uses_proxy = false
    -- Consumed by whichever file loads next, so a stale one never applies to
    -- a different file.
    local pending_resume = resume
    resume = nil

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

    add_safari()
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
    mp.set_property("file-local-options/http-proxy", proxy_url(proxy_port))
    file_uses_proxy = true

    if pending_resume and pending_resume.pos and pending_resume.path == mp.get_property("path") then
        mp.set_property("file-local-options/start", tostring(pending_resume.pos))
    end
end

-- A decision is scoped to a playlist entry, not a URL. Two occurrences of
-- the same video are independent, while "playlist-play-index current" keeps
-- the id across a reload (including Smart Streaming retries).
local active_hls, direct_id, failed_hls, active_dash, dash_direct_id
local stats_file = ready_file .. ".stats"
mp.add_key_binding("F8", "proxy-stats", function()
    local state = file_uses_proxy and "Proxy" or "Direct"
    if active_dash then
        state = opts["adaptive-chunks"] and "DASH · Proxy · Adaptive" or "DASH · Proxy"
    end
    if active_hls then
        state = "HLS · Proxy"
        local f = io.open(stats_file, "r")
        if f then
            local line = f:read("*l") or ""
            f:close()
            local hits, total, busy, ahead, retries = line:match("^(%d+) (%d+) (%d+) (%d+) (%d+)$")
            if total and tonumber(total) > 0 then
                state = state .. (" · Hit %s/%s (%.1f%%)\nĐang tải %s · Tải trước %s · Thử lại %s")
                    :format(hits, total, 100 * tonumber(hits) / tonumber(total), busy, ahead, retries)
            end
        end
    end
    mp.osd_message(state .. (" · Cache %.1fs"):format(mp.get_property_number("demuxer-cache-duration") or 0), 4)
end)
local function current_id()
    local pos = mp.get_property_number("playlist-pos")
    if pos and pos >= 0 then
        return mp.get_property_number("playlist/" .. pos .. "/id")
    end
end

local function fallback(entry)
    if shutting_down or not entry or not entry.id or entry.id == direct_id
        or entry.id ~= current_id() then return end
    direct_id = entry.id
    active_hls = nil
    file_uses_proxy = false
    if entry.pos then resume = {path = entry.path, pos = entry.pos} end
    msg.warn("HLS failed through proxy; retrying this entry directly")
    mp.commandv("playlist-play-index", "current")
end

local function restore_direct()
    -- init() only takes files for which the user has no proxy of their own.
    mp.set_property("file-local-options/http-proxy", "")
    file_uses_proxy = false
end

-- Trust the proxy's CA and keep verifying, instead of switching verification
-- off. Every leaf certificate the proxy mints is signed by this CA, and while
-- http-proxy is set all traffic goes through the proxy, so nothing else needs
-- the system trust store.
--
-- Only called once the stream is known to go through the proxy, because there
-- is no way back: an unset tls-ca-file reads as "", and writing "" is not the
-- same as leaving it unset. mpv 0.42 hands the empty path to libcurl, which
-- then fails every https request with "Problem with the SSL CA cert".
local function trust_proxy()
    mp.set_property("file-local-options/tls-ca-file", script_dir .. "/cert.pem")
    mp.set_property("file-local-options/tls-verify", "yes")
end

local function route_stream()
    active_dash = nil
    active_hls, failed_hls = nil, nil
    local id = current_id()
    if dash_direct_id and id ~= dash_direct_id then
        dash_direct_id = nil
        mp.set_property("user-data/http-ytproxy/prefer-hls", "")
    end
    if id ~= direct_id then direct_id = nil end
    if not file_uses_proxy then return end

    local stream = mp.get_property("stream-open-filename") or ""
    local manifest = stream:find("manifest.googlevideo.com/api/manifest/hls", 1, true)
    if not manifest and not stream:find("%.m3u8") then
        if id and (mp.get_property("platform") == "darwin" or opts["adaptive-chunks"])
            and stream:find("https://[%w.-]+%.googlevideo%.com/videoplayback%?")
            and not stream:find("yt_live_broadcast", 1, true)
            and not stream:find("[?&]sq=") then
            if id == dash_direct_id then
                restore_direct()
                msg.info("DASH: direct playback after stall")
                mp.osd_message("DASH · Phát trực tiếp sau khi kẹt bộ đệm", 4)
            else
                active_dash = {id = id, path = mp.get_property("path")}
            end
        end
        return
    end
    local live = stream:find("yt_live_broadcast", 1, true) or stream:find("/live/1/", 1, true)
    local vod = stream:find("/itag/616/", 1, true) or stream:find("itag=616%f[%D]")
    local output = mp.get_property_native("user-data/mpv/ytdl/json-subprocess-result")
    if type(output) == "table" and type(output.stdout) == "string" then
        local data = utils.parse_json(output.stdout)
        if type(data) == "table" then
            live = live or data.is_live or data.live_status == "is_live"
            vod = vod or data.is_live == false or data.live_status == "not_live"
                or data.live_status == "was_live"
        end
    end

    -- Keep the old macOS bypass for unknown HLS and live feeds. An explicit
    -- zero disables HLS proxying on every platform, without disabling DASH.
    local candidate = manifest and vod and not live
    local bypass = depth == 0 or (id and id == direct_id)
        or (mp.get_property("platform") == "darwin" and not candidate)
    if not bypass then
        if candidate then
            os.remove(stats_file)
            active_hls = {id = id, path = mp.get_property("path")}
            msg.info("HLS VOD: proxy enabled, max lookahead " .. depth)
        end
        return
    end
    restore_direct()
    msg.info("HLS stream: playing without http-ytproxy")
end

-- Fall back before the normal 10s reload timer. A seek or intentional pause
-- must not make the player jump back to the last sampled position.
mp.add_periodic_timer(1, function()
    local entry = active_hls or active_dash
    if not entry or not entry.id or entry.id ~= current_id() then return end
    local pos = mp.get_property_number("time-pos")
    if pos and (mp.get_property_number("duration") or 0) > 0 then entry.pos = pos end
    if mp.get_property_native("pause") or mp.get_property_native("seeking")
        or mp.get_property_native("eof-reached") or not mp.get_property_native("paused-for-cache") then
        entry.stalled = nil
        return
    end
    if entry == active_dash then
        -- Ignore isolated reconnects, live streams and buffers still filling.
        local cache = mp.get_property_number("demuxer-cache-duration")
        if not pos or not entry.pos or not cache or cache > (entry.cache or -1)
            or pos ~= entry.last_pos then
            entry.stalled = nil
        end
        entry.cache, entry.last_pos = cache, pos
        if not pos or not entry.pos or not cache then return end
        entry.stalled = entry.stalled or mp.get_time()
        if mp.get_time() - entry.stalled >= 6 then
            dash_direct_id, active_dash = entry.id, nil
            resume = {path = entry.path, pos = pos}
            -- The format selector runs at priority 8 on reload. Only send
            -- the entry id, never the URL or any extractor data. If HLS is
            -- unavailable or the selector is manual, DASH still goes direct.
            mp.set_property("user-data/http-ytproxy/prefer-hls", tostring(entry.id))
            msg.warn("DASH: cache stalled for 6s, retrying with fallback")
            mp.commandv("playlist-play-index", "current")
        end
        return
    end
    entry.stalled = entry.stalled or mp.get_time()
    if mp.get_time() - entry.stalled >= 6 then fallback(entry) end
end)

mp.add_hook("on_load", 9, init)
mp.add_hook("on_load", 11, function()
    route_stream()
    local route = "direct"
    if file_uses_proxy then
        trust_proxy()
        if active_hls then route = "prefetch"
        elseif opts["adaptive-chunks"] then route = "adaptive"
        else route = "fixed" end
    end
    mp.set_property("user-data/http-ytproxy/route", route)
end)

mp.register_event("end-file", function(event)
    active_dash = nil
    failed_hls = event and event.reason == "error" and active_hls or nil
    active_hls = nil
    file_uses_proxy = false
end)

-- Run before mpv advances the playlist, even if the manifest never opened.
mp.add_hook("on_after_end_file", 5, function()
    local entry = failed_hls
    failed_hls = nil
    fallback(entry)
end)

mp.register_event("shutdown", function()
    -- mpv stops the proxy on its way out; that exit is not a crash.
    shutting_down = true
    os.remove(stats_file)
    os.remove(ready_file)
end)
