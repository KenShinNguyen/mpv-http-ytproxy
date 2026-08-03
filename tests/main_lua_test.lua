-- Harness that stubs enough of mpv's Lua API to drive main.lua for real:
-- it launches the actual http-ytproxy binary and uses the actual ready file.
local INSTALL = os.getenv("INSTALL_DIR")

local props = {}
local script_opts_native = nil
local exit_callbacks = {}
local spawned = {}

local script_directory = INSTALL
local errors = {}

local mp = {}
mp.get_script_directory = function() return script_directory end
mp.get_property = function(name) return props[name] end
mp.set_property = function(name, value) props[name] = tostring(value) end
mp.get_property_native = function(name)
    if name == "options/script-opts" then return script_opts_native end
    return nil
end
mp.register_event = function(_, fn) mp.__handler = fn end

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
    exit_callbacks = {}
    spawned = {}
    errors = {}
    mp.__handler = nil
    package.loaded["main"] = nil
    dofile(INSTALL .. "/main.lua")
end

local function fire(url)
    props["stream-open-filename"] = url
    mp.__handler()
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
check("default chunk size passed", spawned[1] and spawned[1]:find("10485760") ~= nil)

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
script_opts_native = {["http-ytproxy-chunk-size"] = "33554432"}
load_script()
fire("https://youtu.be/x")
check("custom chunk size passed to binary", spawned[1] and spawned[1]:find("33554432") ~= nil, spawned[1])

-- 8. Restart after the proxy dies
print("\n8. Proxy crash -> relaunch on next file (item 4)")
script_opts_native = nil
load_script()
fire("https://youtu.be/x")
local first_port = (props["http-proxy"] or ""):match("(%d+)$")
os.execute("pkill -f 'http-ytproxy.*ready-port' >/dev/null 2>&1")
os.execute("sleep 0.3")
exit_callbacks[1](false, {status = 1}, nil) -- mpv delivers the exit callback
local spawned_before = #spawned
fire("https://youtu.be/x")
check("a new proxy was spawned", #spawned == spawned_before + 1, "spawned=" .. #spawned)
local second_port = (props["http-proxy"] or ""):match("(%d+)$")
check("http-proxy repointed to the new port", second_port ~= nil and second_port ~= first_port,
      tostring(first_port) .. " -> " .. tostring(second_port))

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

print("")
if failures == 0 then
    print("ALL LUA TESTS PASSED")
else
    print(failures .. " LUA TEST(S) FAILED")
    os.exit(1)
end
