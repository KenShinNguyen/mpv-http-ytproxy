-- Harness that stubs enough of mpv's Lua API to drive main.lua for real:
-- it launches the actual http-ytproxy binary and uses the actual ready file.
local INSTALL = os.getenv("INSTALL_DIR")

local props = {}
-- Names set through file-local-options/, which mpv resets when the file ends.
local file_local = {}
local hook = nil
local script_opts_native = nil
local exit_callbacks = {}
local spawned = {}

local script_directory = INSTALL
local errors = {}

local mp = {}
local show_stats, osd
mp.add_key_binding = function(_,_,fn) show_stats = fn end
mp.osd_message = function(message) osd = message end
mp.set_property_native = function(name, value)
    local bare = name:match("^file%-local%-options/(.+)$")
    file_local[bare] = true
    props[bare] = value
end
local clock, tick, after_end = 0
mp.get_time = function() return clock end
mp.add_periodic_timer = function(_, fn) tick = fn end
mp.get_script_directory = function() return script_directory end
mp.get_property = function(name) return props[name] end
mp.set_property = function(name, value)
    local bare = name:match("^file%-local%-options/(.+)$")
    if bare then
        file_local[bare] = true
        name = bare
    end
    props[name] = tostring(value)
end
mp.get_property_native = function(name)
    if name == "options/script-opts" then return script_opts_native end
    return props[name]
end
local events = {}
local commands = {}
mp.register_event = function(name, fn) events[name] = fn end
mp.get_property_number = function(name) return tonumber(props[name]) end
mp.commandv = function(...) commands[#commands + 1] = table.concat({...}, " ") end
mp.add_hook = function(name, priority, fn)
    -- The hook that starts the proxy runs ahead of ytdl_hook (10); the one
    -- that checks the format ytdl_hook picked runs after it.
    if name == "on_after_end_file" then after_end = fn; return end
    if priority < 10 then
        hook = {name = name, priority = priority}
        mp.__handler = fn
    else
        mp.__after_ytdl = {name = name, priority = priority, fn = fn}
    end
end

mp.command_native = function(t)
    -- the readiness wait, which runs the proxy binary's --await-file mode
    local parts = {}
    for _, a in ipairs(t.args) do parts[#parts + 1] = "'" .. a .. "'" end
    os.execute(table.concat(parts, " ") .. " >/dev/null 2>&1")
    return {status = 0}
end

mp.command_native_async = function(t, cb)
    local parts = {}
    for _, a in ipairs(t.args) do parts[#parts + 1] = "'" .. a .. "'" end
    local cmd = table.concat(parts, " ")
    spawned[#spawned + 1] = cmd
    os.execute(cmd .. " >/dev/null 2>&1 &")
    exit_callbacks[#exit_callbacks + 1] = cb
    return {}
end

package.loaded["mp"] = mp
package.loaded["mp.msg"] = {
    warn = function(m) print("   [msg.warn] " .. m) end,
    error = function(m) errors[#errors + 1] = m end,
    info = function(m) print("   [msg.info] " .. m) end,
}
-- The real proxy is launched with --parent-pid, so this has to be a live
-- process for as long as the tests run: the Lua interpreter itself, the
-- stand-in for mpv. /proc/self is opened by this process, not a child.
local self_pid = (function()
    local f = assert(io.open("/proc/self/stat", "r"))
    local pid = tonumber(f:read("*l"):match("^(%d+)"))
    f:close()
    return pid
end)()
package.loaded["mp.utils"] = {getpid = function() return self_pid end}
package.loaded["mp.options"] = {
    read_options = function(opts, id)
        if not script_opts_native then return end
        for k, v in pairs(script_opts_native) do
            local prefix = id .. "-"
            if k:sub(1, #prefix) == prefix then
                local key = k:sub(#prefix + 1)
                if opts[key] ~= nil then
                    opts[key] = tonumber(v) or v
                end
            end
        end
    end,
}
_G.mp = mp

local failures = 0
local function check(label, cond, detail)
    if cond then
        print("  PASS  " .. label)
    else
        failures = failures + 1
        print("  FAIL  " .. label .. (detail and ("  -> " .. detail) or ""))
    end
end

local function reset_props()
    props = {}
end

local function load_script()
    props = {}
    file_local = {}
    events = {}
    commands = {}
    exit_callbacks = {}
    spawned = {}
    errors = {}
    mp.__handler = nil
    mp.__after_ytdl = nil
    package.loaded["main"] = nil
    dofile(INSTALL .. "/main.lua")
end

local function fire(url, stream)
    if events["end-file"] then events["end-file"]() end
    -- mpv puts file-local options back when the previous file ends.
    for name in pairs(file_local) do
        props[name] = nil
    end
    file_local = {}
    props["path"] = url
    props["stream-open-filename"] = stream or url
    mp.__handler()
    if mp.__after_ytdl then mp.__after_ytdl.fn() end
end

-- 1. YouTube URL starts the proxy and configures mpv
print("\n1. YouTube URL -> proxy started, TLS configured")
script_opts_native = nil
load_script()
fire("https://youtu.be/dQw4w9WgXcQ")
local port1 = (props["http-proxy"] or ""):match("127%.0%.0%.1:(%d+)")
check("http-proxy set to a real port", port1 ~= nil, props["http-proxy"])
check("tls-ca-file points at cert.pem", props["tls-ca-file"] == INSTALL .. "/cert.pem", tostring(props["tls-ca-file"]))
check("tls-verify is yes, not no", props["tls-verify"] == "yes", tostring(props["tls-verify"]))
check("proxy launched with -p 0", spawned[1] and spawned[1]:find("%-p' '0'") ~= nil, spawned[1])
check("fixed route reported", props["user-data/http-ytproxy/route"] == "fixed")
check("fixed chunks by default", not spawned[1]:find("--adaptive-chunks", 1, true))
check("default chunk size passed", spawned[1] and spawned[1]:find("10485760") ~= nil)
check("registered as an on_load hook ahead of ytdl_hook", hook and hook.name == "on_load" and hook.priority < 10)
check("http-proxy is file-local", file_local["http-proxy"] == true)
check("tls options are file-local", file_local["tls-ca-file"] and file_local["tls-verify"])
check("proxy told to watch mpv's pid", spawned[1] and spawned[1]:find("%-%-parent%-pid' '" .. self_pid .. "'") ~= nil, spawned[1])
check("ready file is per process", spawned[1] and spawned[1]:find("ready%-port%-" .. self_pid) ~= nil, spawned[1])

-- 2. A second YouTube file must reuse the same proxy
print("\n2. Second file reuses the running proxy")
local before = #spawned
fire("https://www.youtube.com/watch?v=abc")
check("no second proxy spawned", #spawned == before, "spawned=" .. #spawned)
check("same port reused", (props["http-proxy"] or ""):match("(%d+)$") == port1)

-- 3. Non-YouTube URL is left alone
print("\n3. Non-YouTube URL untouched")
load_script()
fire("https://example.com/video.mp4")
check("http-proxy not set", props["http-proxy"] == nil, tostring(props["http-proxy"]))
check("tls-verify not touched", props["tls-verify"] == nil)
check("nothing spawned", #spawned == 0)

-- 4. Expanded host list
print("\n4. Expanded host list (item 9)")
for _, host in ipairs({
    "https://www.youtube.com/watch?v=x",
    "https://youtu.be/x",
    "https://www.youtube-nocookie.com/embed/x",
    "https://piped.video/watch?v=x",
    "https://yewtu.be/watch?v=x",
    "https://yt.artemislena.eu/watch?v=x",
    "https://invidious.example.org/watch?v=x",
}) do
    load_script()
    fire(host)
    check(host, props["http-proxy"] ~= nil)
end

-- 5. User's own proxy is respected
print("\n5. User's own proxy is respected")
load_script()
props["http-proxy"] = "http://10.0.0.1:3128"
fire("https://youtu.be/x")
check("user proxy untouched", props["http-proxy"] == "http://10.0.0.1:3128", props["http-proxy"])
check("nothing spawned", #spawned == 0)

-- 6. Disable switch still works
print("\n6. script-opts=http-ytproxy=no disables")
script_opts_native = {["http-ytproxy"] = "no"}
load_script()
fire("https://youtu.be/x")
check("disabled, nothing spawned", #spawned == 0)
check("http-proxy not set", props["http-proxy"] == nil)

-- 7. Configurable chunk size
print("\n7. chunk-size from script-opts (item 1)")
script_opts_native = {["http-ytproxy-chunk-size"] = "33554432", ["http-ytproxy-adaptive-chunks"] = "yes"}
load_script()
fire("https://youtu.be/x")
check("adaptive route reported", props["user-data/http-ytproxy/route"] == "adaptive")
check("adaptive option reaches Rust", spawned[1]:find("--adaptive-chunks", 1, true) ~= nil)
check("custom chunk size passed to binary", spawned[1] and spawned[1]:find("33554432") ~= nil, spawned[1])

-- 8. Restart after the proxy dies
print("\n8. Proxy exits between files -> relaunch on next file")
script_opts_native = nil
load_script()
fire("https://youtu.be/x")
local first_port = (props["http-proxy"] or ""):match("(%d+)$")
os.execute("pkill -f '^" .. INSTALL .. "/http-ytproxy ' >/dev/null 2>&1")
os.execute("sleep 0.3")
events["end-file"]() -- stopped playing first, so the restart can wait
exit_callbacks[1](false, {status = 1}, nil) -- mpv delivers the exit callback
local spawned_before = #spawned
fire("https://youtu.be/x")
check("a new proxy was spawned", #spawned == spawned_before + 1, "spawned=" .. #spawned)
local second_port = (props["http-proxy"] or ""):match("(%d+)$")
check("http-proxy repointed to the new port", second_port ~= nil and second_port ~= first_port,
      tostring(first_port) .. " -> " .. tostring(second_port))

-- 8b. Next non-YouTube file after a YouTube one goes out directly
print("\n8b. Proxy does not leak into the next, non-YouTube file")
fire("https://example.com/video.mp4")
check("http-proxy reset after the YouTube file", props["http-proxy"] == nil, tostring(props["http-proxy"]))
check("tls-ca-file reset too", props["tls-ca-file"] == nil, tostring(props["tls-ca-file"]))

check("tls-verify reset too", props["tls-verify"] == nil)

-- protocol_hook runs first and replaces only stream-open-filename.
print("\n8b2. Handlers Helper redirect before ytdl_hook")
check("after protocol_hook", hook.priority > 1)
fire("mpv://play/aHR0cHM6Ly95b3V0dS5iZS94", "https://youtu.be/x")
check("redirect uses local proxy", props["http-proxy"] == "http://127.0.0.1:" .. tostring(second_port))
check("redirect verifies local CA", props["tls-verify"] == "yes" and
    props["tls-ca-file"] == INSTALL .. "/cert.pem")
fire("mpv://play/aHR0cHM6Ly9leGFtcGxlLm9yZw", "https://example.org")
check("other redirects restore TLS and proxy", props["http-proxy"] == nil and
    props["tls-ca-file"] == nil and props["tls-verify"] == nil)

-- 8c. ytdl:// forms used by memo and the open prompts
print("\n8c. ytdl:// and ytsearch URLs")
for _, url in ipairs({
    "ytdl://dQw4w9WgXcQ",
    "ytdl://ytsearch:lofi",
    "ytdl://https://www.youtube.com/watch?v=x",
    "ytdl://youtu.be/x",
    "ytsearch5:lofi",
}) do
    fire(url)
    check(url, props["http-proxy"] ~= nil)
end
for _, url in ipairs({
    "ytdl://https://vimeo.com/123",
    "https://example.com/?ref=youtube.com",
    "https://notyoutube.com/watch?v=x",
    "/home/user/video.mkv",
}) do
    fire(url)
    check("not proxied: " .. url, props["http-proxy"] == nil, tostring(props["http-proxy"]))
end

-- 8d. Already resolved by ytdl_hook: path is the page, stream is edl://
print("\n8d. Works whether or not ytdl_hook already ran")
fire("https://www.youtube.com/watch?v=x", "edl://!no_clip;%10%https://rr1.googlevideo.com/x")
check("proxied", props["http-proxy"] ~= nil)

print("\n8d2. HLS VOD prefetch and per-entry fallback")
check("format check registered after ytdl_hook",
      mp.__after_ytdl and mp.__after_ytdl.name == "on_load" and mp.__after_ytdl.priority > 10)
local HLS_EDL = "edl://!no_clip;%120%https://manifest.googlevideo.com/api/manifest/hls_playlist/expire/1/itag/616/playlist/index.m3u8;" ..
    "!new_stream;%30%https://rr1.googlevideo.com/videoplayback?itag=251"
props["tls-verify"] = "yes"
props["platform"] = "windows"
fire("https://www.youtube.com/watch?v=x", HLS_EDL)
check("Windows: HLS still proxied", (props["http-proxy"] or ""):match("127%.0%.0%.1:(%d+)") ~= nil,
      tostring(props["http-proxy"]))
props["platform"] = "darwin"
props["playlist-pos"], props["playlist/0/id"] = 0, 10
local page = "https://www.youtube.com/watch?v=x"
fire(page, HLS_EDL)
check("macOS 616 via proxy", props["http-proxy"]:find("127.0.0.1",1,true))
check("default depth", spawned[1]:find("%-%-hls%-prefetch' '4'"))
check("Safari supplements default clients", props["ytdl-raw-options"]["extractor-args"] == "youtube:player_client=default,web_safari")
local stats = assert(io.open(INSTALL .. "/.ready-port-" .. self_pid .. ".stats", "w"))
stats:write("8 10 2 3 1\n")
stats:close()
show_stats()
check("F8 HLS metrics", osd:find("8/10 (80.0%)",1,true) and osd:find("Đang tải 2",1,true), osd)
props["duration"], props["time-pos"], props["paused-for-cache"] = 300, 42, true
props.pause = true
tick(); clock = 10; tick()
check("intentional pause does not reload", #commands == 0)
props.pause = false
tick(); clock = 17; tick()
check("stalled HLS replays current entry", commands[1] == "playlist-play-index current")
fire(page, HLS_EDL)
check("fallback reported as direct", props["user-data/http-ytproxy/route"] == "direct")
check("direct fallback resumes", props.start == "42")
props["duration"], props["time-pos"], props["paused-for-cache"] = nil, nil, nil
check("HLS: http-proxy back to unset", (props["http-proxy"] or "") == "", tostring(props["http-proxy"]))
check("HLS: tls-ca-file never written", not file_local["tls-ca-file"], tostring(props["tls-ca-file"]))
check("HLS: verification not switched off", not file_local["tls-verify"] and props["tls-verify"] ~= "no",
      tostring(props["tls-verify"]))
fire("https://www.youtube.com/watch?v=x", "edl://!no_clip;%10%https://rr1.googlevideo.com/videoplayback?itag=248")
check("next DASH file is proxied again", (props["http-proxy"] or ""):match("127%.0%.0%.1:(%d+)") ~= nil,
      tostring(props["http-proxy"]))
props["playlist/0/id"] = 11
fire(page, HLS_EDL)
check("same URL, different entry tries proxy", props["http-proxy"] ~= "")
events["end-file"]({reason="error"}); after_end()
check("manifest error retries directly", #commands == 2)
fire(page, HLS_EDL)
events["end-file"]({reason="error"}); after_end()
check("direct failure cannot loop", #commands == 2)
props["playlist/0/id"] = 12
fire(page, HLS_EDL:gsub("/itag/616/", "/source/yt_live_broadcast/"))
check("macOS live still direct", props["http-proxy"] == "")
-- mpv 0.42 passes an empty tls-ca-file to libcurl, which then opens nothing.
check("live: TLS options left alone", not file_local["tls-ca-file"] and not file_local["tls-verify"],
      tostring(props["tls-ca-file"]))
fire(page, HLS_EDL)
events["end-file"]({reason="eof"}); after_end()
check("normal EOF ignored", #commands == 2)
local dash_edl = "edl://!no_clip;%60%https://rr1.googlevideo.com/videoplayback?itag=248"
props["playlist/0/id"]=13
fire(page,dash_edl)
props["duration"],props["time-pos"],props["demuxer-cache-duration"]=200,64,0
show_stats()
check("DASH status visible", osd:find("DASH",1,true))
tick(); clock=30; tick()
check("healthy DASH stays proxied",#commands==2)
props["paused-for-cache"]=true
tick(); clock=37; props["demuxer-cache-duration"]=1; tick()
check("growing cache prevents reload",#commands==2)
props.seeking=true
clock=44; tick()
check("seek prevents reload",#commands==2)
props.seeking=false
tick(); clock=50; tick()
check("DASH signals HLS preference only for current entry",props["user-data/http-ytproxy/prefer-hls"]=="13")
check("DASH stall retries current once",#commands==3 and commands[3]=="playlist-play-index current")
fire(page,dash_edl)
check("DASH direct resumes and restores TLS",props.start=="64" and props["http-proxy"]=="" and not file_local["tls-ca-file"])
tick(); clock=58; tick()
check("direct DASH cannot loop",#commands==3)
props["playlist/0/id"]=14
fire(page,dash_edl)
check("new entry forgets HLS preference",props["user-data/http-ytproxy/prefer-hls"]=="")
check("new entry restores DASH proxy",props["http-proxy"]~="" and props["tls-ca-file"]==INSTALL.."/cert.pem")
script_opts_native = {["http-ytproxy-hls-prefetch"]="0"}
load_script()
props.platform="darwin"
fire(page,HLS_EDL)
check("zero bypasses HLS", props["http-proxy"] == "")
fire(page)
check("zero still proxies DASH", props["http-proxy"] ~= "")
load_script()
props["ytdl-raw-options"] = {["extractor-args"]="youtube:player_client=web",["cookies-from-browser"]="brave"}
fire(page)
check("explicit extractor settings preserved", props["ytdl-raw-options"]["extractor-args"] == "youtube:player_client=web")
props["ytdl-raw-options"] = {["cookies-from-browser"]="brave"}
fire(page)
check("cookies preserved", props["ytdl-raw-options"]["cookies-from-browser"] == "brave")
fire("https://yewtu.be/watch?v=x")
check("no Safari on other domains", props["ytdl-raw-options"] == nil)
script_opts_native = nil
props["tls-verify"] = nil
props["platform"] = nil

-- 8e. ytdl-raw-options proxy, and lookalike keys that are not one
print("\n8e. ytdl-raw-options proxy detection")
props["ytdl-raw-options"] = {proxy = "socks5://127.0.0.1:1080"}
fire("https://youtu.be/x")
check("raw proxy respected", props["http-proxy"] == nil, tostring(props["http-proxy"]))
props["ytdl-raw-options"] = {["geo-verification-proxy"] = "http://x:1", ["cookies-from-browser"] = "firefox"}
fire("https://youtu.be/x")
check("geo-verification-proxy is not a proxy", props["http-proxy"] ~= nil)
props["ytdl-raw-options"] = nil

-- 8f. extra-hosts
print("\n8f. extra-hosts option")
script_opts_native = {["http-ytproxy-extra-hosts"] = "tube.example.org, piped.example.net"}
load_script()
fire("https://tube.example.org/watch?v=x")
check("extra host proxied", props["http-proxy"] ~= nil)
fire("https://cdn.piped.example.net/videoplayback?x")
check("subdomain of extra host proxied", props["http-proxy"] ~= nil)
script_opts_native = nil

-- 9. Installed as a single .lua file instead of a script directory
print("\n9. Single-file install fails loudly, not with a traceback")
script_opts_native = nil
script_directory = nil
local ok, err = pcall(load_script)
script_directory = INSTALL
check("script loads without a Lua error", ok, tostring(err))
local joined = table.concat(errors, "\n")
check("explains the required layout", joined:find("scripts/http%-ytproxy/main%.lua") ~= nil, joined)
check("mentions the install-dir override", joined:find("install%-dir") ~= nil, joined)
check("registers no handler", mp.__handler == nil)

-- 10. install-dir override rescues the single-file layout
print("\n10. install-dir override works when get_script_directory is nil")
mp.__handler = nil
script_directory = nil
script_opts_native = {["http-ytproxy-install-dir"] = INSTALL}
load_script()
script_directory = INSTALL
check("handler registered", mp.__handler ~= nil)
if mp.__handler then
    fire("https://youtu.be/x")
    check("proxy started from the override dir", (props["http-proxy"] or ""):match("127%.0%.0%.1:(%d+)") ~= nil,
          tostring(props["http-proxy"]))
end

-- 11. Missing binary is named rather than silently timing out
print("\n11. Missing files are named")
script_opts_native = {["http-ytproxy-install-dir"] = "/nonexistent/http-ytproxy"}
mp.__handler = nil
load_script()
if mp.__handler then
    fire("https://youtu.be/x")
    local joined2 = table.concat(errors, "\n")
    check("names the missing path", joined2:find("/nonexistent/http%-ytproxy") ~= nil, joined2)
    check("http-proxy left unset", props["http-proxy"] == nil, tostring(props["http-proxy"]))
end

-- 12. Missing CA is generated rather than reported
print("\n12. Missing CA is generated on first use")
local fresh = INSTALL .. "/fresh"
os.execute("rm -rf '" .. fresh .. "' && mkdir -p '" .. fresh .. "' && cp '" .. INSTALL ..
           "/http-ytproxy' '" .. fresh .. "/'")
script_opts_native = {["http-ytproxy-install-dir"] = fresh}
load_script()
fire("https://youtu.be/x")
local f = io.open(fresh .. "/cert.pem", "r")
check("cert.pem generated", f ~= nil)
if f then f:close() end
check("proxy started with the generated CA", (props["http-proxy"] or ""):match("127%.0%.0%.1:(%d+)") ~= nil,
      tostring(props["http-proxy"]) .. " " .. table.concat(errors, "; "))

-- 13. A proxy that cannot start is tried once per session, not once per file
print("\n13. Failed launch is not retried on every file")
local broken = INSTALL .. "/broken"
os.execute("rm -rf '" .. broken .. "' && mkdir -p '" .. broken .. "' && cp '" .. INSTALL ..
           "/http-ytproxy' '" .. INSTALL .. "/key.pem' '" .. broken .. "/' && mkdir '" ..
           broken .. "/cert.pem'")
-- cert.pem is a directory: unreadable, and --upgrade-ca cannot write over it
-- either, so this proxy genuinely cannot start, even as root.
script_opts_native = {["http-ytproxy-install-dir"] = broken}
load_script()
fire("https://youtu.be/x")
check("first file tried to launch", #spawned == 1, "spawned=" .. #spawned)
check("http-proxy left unset", props["http-proxy"] == nil, tostring(props["http-proxy"]))
local why = table.concat(errors, "\n")
check("the proxy's own reason is shown", why:find("cannot read") ~= nil, why)
local t0 = os.time()
fire("https://youtu.be/y")
check("second file did not launch again", #spawned == 1, "spawned=" .. #spawned)
check("second file did not wait", os.time() - t0 <= 1)
script_opts_native = nil

local function last_exit(...)
    return exit_callbacks[#exit_callbacks](...)
end
local function kill_proxies()
    os.execute("pkill -f '^" .. INSTALL .. "/http-ytproxy ' >/dev/null 2>&1")
    os.execute("sleep 0.3")
end
local function port_of(url) return (url or ""):match("127%.0%.0%.1:(%d+)") end

-- 14. Proxy dies mid-playback: back on the same port, nothing reloaded
print("\n14. Crash during playback -> restarted on the same port")
script_opts_native = nil
load_script()
fire("https://youtu.be/x")
local playing_port = port_of(props["http-proxy"])
kill_proxies()
local before14 = #spawned
last_exit(false, {status = 1}, nil)
check("restarted immediately", #spawned == before14 + 1, "spawned=" .. #spawned)
check("asked for the same port", spawned[#spawned]:find("%-p' '" .. tostring(playing_port) .. "'") ~= nil,
      spawned[#spawned])
check("mpv still points at that port", port_of(props["http-proxy"]) == playing_port)
check("file not reloaded", #commands == 0, table.concat(commands, "; "))
-- os.execute returns true (5.2+) or 0 (5.1/LuaJIT) on success.
local ok14 = os.execute("bash -c 'exec 3<>/dev/tcp/127.0.0.1/" .. playing_port .. "' 2>/dev/null")
check("proxy listening again on that port", ok14 == true or ok14 == 0)

-- 15. Port taken by then: new port, reload at the same position
print("\n15. Crash with the port taken -> new port, file reloaded in place")
load_script()
fire("https://youtu.be/x")
local taken = port_of(props["http-proxy"])
props["time-pos"] = 754.5
-- The old proxy is left running, so it still holds the port.
local before15 = #spawned
last_exit(false, {status = 1}, nil)
check("tried the old port, then a new one", #spawned == before15 + 2, "spawned=" .. #spawned)
check("reload requested", commands[1] == "playlist-play-index current", tostring(commands[1]))
fire("https://youtu.be/x")
local new_port = port_of(props["http-proxy"])
check("reloaded file uses the new port", new_port ~= nil and new_port ~= taken,
      tostring(taken) .. " -> " .. tostring(new_port))
check("resumes where it was", props["start"] == "754.5", tostring(props["start"]))
check("resume position is file-local", file_local["start"] == true)
fire("https://youtu.be/other")
check("resume not applied to the next file", props["start"] == nil, tostring(props["start"]))
props["time-pos"] = nil

-- 16. A proxy that keeps dying is given up on
print("\n16. Crash loop -> give up after 3 restarts")
load_script()
fire("https://youtu.be/x")
for _ = 1, 3 do
    kill_proxies()
    last_exit(false, {status = 1}, nil)
end
local before16 = #spawned
kill_proxies()
errors = {}
last_exit(false, {status = 1}, nil)
check("fourth crash not restarted", #spawned == before16, "spawned=" .. #spawned)
check("says why", table.concat(errors, "\n"):find("keeps exiting") ~= nil, table.concat(errors, "\n"))
fire("https://youtu.be/y")
check("rest of session plays without it", #spawned == before16 and props["http-proxy"] == nil)

-- 17. Quitting mpv is not a crash
print("\n17. Exit during shutdown is not restarted")
load_script()
fire("https://youtu.be/x")
events["shutdown"]()
kill_proxies()
local before17 = #spawned
last_exit(false, {status = 1}, nil)
check("nothing restarted on quit", #spawned == before17, "spawned=" .. #spawned)

-- 18. A replaced proxy's late exit callback is ignored
print("\n18. Stale exit callback from a replaced proxy")
load_script()
fire("https://youtu.be/x")
kill_proxies()
local stale = exit_callbacks[#exit_callbacks]
last_exit(false, {status = 1}, nil) -- restarts it
local before18 = #spawned
stale(false, {status = 1}, nil) -- same callback again: now stale
check("stale callback ignored", #spawned == before18, "spawned=" .. #spawned)

-- 19. A CA made by openssl, as older installs did, is replaced on launch
print("\n19. openssl-made CA is replaced by a generated one")
local legacy = INSTALL .. "/legacy"
os.execute("rm -rf '" .. legacy .. "' && mkdir -p '" .. legacy .. "' && cp '" .. INSTALL ..
           "/http-ytproxy' '" .. legacy .. "/' && openssl req -x509 -newkey rsa:2048 -nodes -keyout '" ..
           legacy .. "/key.pem' -out '" .. legacy .. "/cert.pem' -days 1 -subj /CN=hostname.example.com 2>/dev/null")
script_opts_native = {["http-ytproxy-install-dir"] = legacy}
load_script()
fire("https://youtu.be/x")
check("proxy started", port_of(props["http-proxy"]) ~= nil, table.concat(errors, "; "))
local pf = io.popen("openssl x509 -in '" .. legacy .. "/cert.pem' -noout -subject")
local subject = pf:read("*a")
pf:close()
check("CA replaced with a generated one", subject:find("http%-ytproxy local CA") ~= nil, subject)
script_opts_native = nil

kill_proxies()
print("")
if failures == 0 then
    print("ALL LUA TESTS PASSED")
else
    print(failures .. " LUA TEST(S) FAILED")
    os.exit(1)
end
