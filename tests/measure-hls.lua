-- Loaded explicitly by benchmark.py. Never emit paths, headers or URLs.
local opts = {seconds=30, seek_at=0}
require("mp.options").read_options(opts, "measure")
local utils = require("mp.utils")
local start, cpu = mp.get_time(), os.clock()
local first, seek_start, stalled, previous, timer
local speed_sum, samples = 0, 0
local result = {loads=0, stalls=0, stall_s=0}
local function number(name) return mp.get_property_number(name, 0) end

mp.add_hook("on_load", 15, function()
    local stream = mp.get_property("stream-open-filename", "")
    if stream:find("%.m3u8") or stream:find("/api/manifest/hls", 1, true) then
        result.transport = "hls"
    elseif stream:find("%.googlevideo%.com/videoplayback%?") then
        result.transport = "dash"
    else
        result.transport = "unknown"
    end
    local proxy = mp.get_property("http-proxy", "")
    result.route = proxy == "" and "direct" or "external"
    if proxy:match("^http://127%.0%.0%.1:%d+$") then
        result.route = mp.get_property_native("user-data/http-ytproxy/route") or "external"
    end
end)

mp.register_event("file-loaded", function() result.loads = result.loads + 1 end)
mp.register_event("playback-restart", function()
    local now = mp.get_time()
    if seek_start then
        result.seek_s = now - seek_start
        seek_start = nil
    end
    if first then return end
    first, previous = now, now
    result.startup_s = first - start
    timer = mp.add_periodic_timer(0.2, function()
        local t = mp.get_time()
        local elapsed = t - first
        local speed = mp.get_property_number("cache-speed")
        if speed and speed >= 0 then
            speed_sum, samples = speed_sum + speed, samples + 1
        end
        local waiting = mp.get_property_native("paused-for-cache")
            and not mp.get_property_native("pause") and not mp.get_property_native("seeking")
        if waiting and not stalled then result.stalls = result.stalls + 1 end
        if stalled then result.stall_s = result.stall_s + t - previous end
        stalled, previous = waiting, t
        if opts.seek_at > 0 and elapsed >= opts.seek_at and not seek_start and not result.seek_s then
            seek_start = t
            mp.commandv("seek", "10", "relative+exact")
        end
        if elapsed < opts.seconds then return end
        timer:kill()
        result.elapsed_s = elapsed
        if samples > 0 then result.cache_mbps = speed_sum * 8 / (samples * 1000000) end
        result.buffer_s = number("demuxer-cache-duration")
        result.position_s = number("time-pos")
        result.vo_drops = number("frame-drop-count")
        result.decoder_drops = number("decoder-frame-drop-count")
        result.height = number("height")
        result.fps = number("container-fps")
        result.codec = mp.get_property("video-format", "unknown")
        result.decoder = mp.get_property("hwdec-current", "no")
        result.cpu_s = os.clock() - cpu
        mp.msg.info("YTPROXY_SAMPLE " .. utils.format_json(result))
        mp.commandv("quit")
    end)
end)
