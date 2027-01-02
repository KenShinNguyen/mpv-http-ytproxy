-- Optional: open YouTube videos sooner by asking yt-dlp for the "visionos"
-- client only. It needs no JavaScript challenge solving, which saves several
-- seconds. That client cannot use account cookies, so they are left out for
-- the attempt. If yt-dlp fails (sign-in or age restriction), the video is
-- reopened once with the usual options and cookies.
-- Turn off for one run: --script-opts-append=yt-fast-enabled=no
local opts = {enabled = true}
require("mp.options").read_options(opts, "yt-fast")

local normal = {}   -- links that need the usual options, for this session
local active        -- {path, url} being tried with visionos

-- Single videos only: playlists and channel pages may need the account.
local function is_video(url)
    url = url:gsub("^ytdl://", "")
    local host, rest = url:match("^https?://([^/:?#]+)(.*)$")
    if not host then return false end
    host = host:lower():gsub("^www%.", ""):gsub("^m%.", "")
    if host == "youtu.be" then return rest:match("^/[%w_-]+") ~= nil end
    if host ~= "youtube.com" then return false end
    return rest:match("^/watch%?.*v=[%w_-]+") ~= nil
        or rest:match("^/shorts/[%w_-]+") ~= nil
        or rest:match("^/live/[%w_-]+") ~= nil
end

mp.add_hook("on_load", 5, function()
    active = nil
    -- For a link sent by a browser, path is the mpv:// wrapper. protocol_hook
    -- (1) has put the real link, and its cookie option, in place by now.
    local url = mp.get_property("stream-open-filename") or mp.get_property("path") or ""
    if not opts.enabled or normal[url] or not is_video(url) then return end
    local raw = mp.get_property_native("ytdl-raw-options", {}) or {}
    if raw["extractor-args"] then return end
    local updated = {}
    for name, value in pairs(raw) do
        if name ~= "cookies" and name ~= "cookies-from-browser" then updated[name] = value end
    end
    updated["extractor-args"] = "youtube:player_client=visionos"
    mp.set_property_native("file-local-options/ytdl-raw-options", updated)
    active = {path = mp.get_property("path"), url = url}
end)

-- After ytdl_hook (10). There is no result when the user moved on to another
-- file, so that is not mistaken for a failure. normal[] limits it to one retry.
mp.add_hook("on_load", 12, function()
    local tried = active
    active = nil
    if not tried or tried.path ~= mp.get_property("path") then return end
    local result = mp.get_property_native("user-data/mpv/ytdl/json-subprocess-result")
    if type(result) ~= "table" or (result.status == 0 and result.stdout ~= "") then return end
    normal[tried.url] = true
    mp.msg.warn("visionos could not open this video, retrying with the usual options")
    mp.commandv("playlist-play-index", "current")
end)
