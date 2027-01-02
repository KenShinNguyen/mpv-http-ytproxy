-- Drives extras/yt-fast.lua with a stubbed mpv API.
local script = assert(arg[1], "usage: yt_fast_test.lua path/to/yt-fast.lua")
local RESULT = "user-data/mpv/ytdl/json-subprocess-result"
local failures = 0
local function check(name, ok)
    print((ok and "ok   " or "FAIL ") .. name)
    if not ok then failures = failures + 1 end
end

local function load(enabled)
    local s = {props = {}, hooks = {}, commands = {}}
    mp = {
        msg = {warn = function() end},
        get_property = function(name) return s.props[name] end,
        get_property_native = function(name, default)
            local value = s.props[name]
            if value == nil then return default end
            return value
        end,
        set_property_native = function(name, value) s.set = {name = name, value = value} end,
        add_hook = function(_, priority, fn) s.hooks[priority] = fn end,
        commandv = function(...) s.commands[#s.commands + 1] = table.concat({...}, " ") end,
    }
    package.loaded["mp.options"] = {read_options = function(o) o.enabled = enabled end}
    dofile(script)
    -- Runs one file: the options yt-dlp would get, then ytdl_hook's result.
    -- stream is what an earlier hook made of path, as protocol_hook does.
    function s.open(path, result, raw, stream)
        s.set, s.commands = nil, {}
        s.props = {path = path, ["stream-open-filename"] = stream or path, ["ytdl-raw-options"] = raw or
            {["cookies-from-browser"] = "firefox", cookies = "c.txt", ["sub-lang"] = "vi.*"}}
        s.hooks[5]()
        s.props["stream-open-filename"] = "edl://resolved" -- by ytdl_hook
        s.props[RESULT] = result
        s.hooks[12]()
        return s.set and s.set.value, #s.commands
    end
    return s
end

local good, bad = {status = 0, stdout = "{}"}, {status = 1, stdout = ""}
local yt = "https://www.youtube.com"

local s = load(true)
local raw, retries = s.open(yt .. "/watch?v=good1", good)
check("asks for visionos", raw and raw["extractor-args"] == "youtube:player_client=visionos")
check("options are file-local", s.set.name == "file-local-options/ytdl-raw-options")
check("drops cookies", raw and not raw.cookies and not raw["cookies-from-browser"])
check("keeps other options", raw and raw["sub-lang"] == "vi.*")
check("success is not retried", retries == 0)

raw, retries = s.open(yt .. "/watch?v=bad1", bad)
check("failure reopens the file", raw and retries == 1
    and s.commands[1] == "playlist-play-index current")
raw, retries = s.open(yt .. "/watch?v=bad1", bad)
check("the retry uses the usual options, once", raw == nil and retries == 0)

raw, retries = s.open(yt .. "/watch?v=skipped", nil)
check("an aborted load is not retried", raw and retries == 0)

for _, url in ipairs{"https://youtu.be/abc", "https://m.youtube.com/watch?list=x&v=abc",
        yt .. "/shorts/abc", yt .. "/live/abc?si=x", "ytdl://" .. yt .. "/watch?v=abc"} do
    check("applies to " .. url, s.open(url, good) ~= nil)
end
for _, url in ipairs{yt .. "/playlist?list=PL1", yt .. "/@channel/videos", "video.mkv",
        "https://example.com/watch?v=abc", "https://example.com/?u=youtube.com/watch?v=abc"} do
    check("leaves alone " .. url, s.open(url, bad) == nil and #s.commands == 0)
end
-- Links from a browser arrive wrapped in mpv://.
local wrapped = "mpv://play/aHR0cHM6Ly95b3V0dS5iZS94/?referer=eA"
raw, retries = s.open(wrapped, good, nil, yt .. "/watch?v=dragged")
check("applies to a browser link", raw and not raw["cookies-from-browser"] and retries == 0)
raw, retries = s.open(wrapped, bad, nil, yt .. "/watch?v=members")
check("browser link: failure reopens the file", raw and retries == 1)
raw, retries = s.open(wrapped, bad, nil, yt .. "/watch?v=members")
check("browser link: the retry keeps the cookies", raw == nil and retries == 0)
check("browser link to another site", s.open(wrapped, good, nil, "https://example.com/v") == nil)
check("keeps explicit extractor-args",
    s.open(yt .. "/watch?v=abc", good, {["extractor-args"] = "x"}) == nil)
check("can be disabled", load(false).open(yt .. "/watch?v=abc", good) == nil)

if failures > 0 then os.exit(1) end
