local proxy_port = 12081
local proxy_url = "http://127.0.0.1:" .. proxy_port

-- The proxy is one long-lived subprocess shared by every file in this mpv
-- session. Without this guard each start-file would spawn another one, and
-- every extra process would die on "Address already in use" after printing a
-- panic backtrace to the terminal.
local started = false

local function init()
    if started then
        return
    end

    local opts = mp.get_property_native("options/script-opts")
    if opts and opts["http-ytproxy"] == "no" then
        return
    end

    local url = mp.get_property("stream-open-filename")
    -- check for youtube link
    if url == nil or url:find("^https:") == nil or (url:find("youtu") == nil and url:find("yewtu") == nil) then
        return
    end

    local proxy = mp.get_property("http-proxy")
    local ytdl_raw_options = mp.get_property("ytdl-raw-options")
    if (proxy and proxy ~= "" and proxy ~= proxy_url) or
       (ytdl_raw_options and ytdl_raw_options:match("proxy=([^ ]+)")) then
        return
    end

    -- launch mitm proxy
    local args = {
        mp.get_script_directory() .. "/http-ytproxy",
        "-c", mp.get_script_directory() .. "/cert.pem",
        "-k", mp.get_script_directory() .. "/key.pem",
        "-r", "10485760", -- range modification
        "-p", tostring(proxy_port)
    }
    mp.command_native_async({
        name = "subprocess",
        capture_stdout = false,
        playback_only = false,
        args = args,
    });
    started = true

    mp.set_property("http-proxy", proxy_url)
    mp.set_property("tls-verify", "no")
    -- this is not really needed
    --mp.set_property("tls-verify", "yes")
    --mp.set_property("tls-ca-file", mp.get_script_directory() .. "/cert.pem")
end

mp.register_event("start-file", init)
