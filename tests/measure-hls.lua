-- Optional 30 second wall-clock sample. Do not install as an autoload script.
local started, attempts = nil, 0
mp.register_event("file-loaded", function()
    attempts = attempts + 1
    if started then return end
    started = mp.get_time()
    mp.add_timeout(30, function()
        local cached = mp.get_property_number("demuxer-cache-duration", 0)
        local played = mp.get_property_number("time-pos", 0)
        local proxy = mp.get_property("http-proxy", "") ~= "" and "proxy" or "direct"
        mp.msg.info(("HLS sample | %s | %.1fs elapsed | %.1fs played | %.1fs buffered | loads %d")
            :format(proxy, mp.get_time()-started, played, cached, attempts))
        mp.commandv("quit")
    end)
end)
