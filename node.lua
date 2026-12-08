gl.setup(NATIVE_WIDTH, NATIVE_HEIGHT)

local font = resource.load_font "font.ttf"

if not sys.provides "audio" then
    function node.render()
        font:write(5, 5, "audio not enabled", 32, 1,1,1,1)
    end
    return
end


util.no_globals()

local json = require "json"
local deque = require "deque"

local w = resource.create_colored_texture(1,1,1,1)
local base_volume = 1

local function log(fmt, ...)
    print(string.format("[PLAYER] "..fmt, ...))
end

local show_debug = false

local function dbg_writer()
    local y = 5
    local x = 5

    local function write(fmt, ...)
        if not show_debug then
            return
        end
        font:write(x, y, string.format(fmt, ...), 32, 1,1,1,1)
        y = y + 32
    end

    local function space()
        y = y + 10
    end

    local function reset()
        y = 0
    end

    return {
        write = write;
        space = space;
        reset = reset;
    }
end

local dbg = dbg_writer()

-------------------------------------------------------------------------------------

local function StreamPlayer(url, buffer, label)
    local stream
    local closing = false
    local handle
    local volume = 0
    local volume_target = 0
    local healthy = false
    local last_error = ""
    local next_open = sys.now()
    local worked_once = false

    local function is_ready()
        local s, preload = stream:state()
        if s == "loaded" or s == "paused" then
            return preload > buffer
        else
            return false
        end
    end

    local function is_failing()
        local s, preload = stream:state()
        if s == "loaded" or s == "paused" then
            return preload < 5
        else
            return true
        end
    end

    local function is_gone()
        local s = stream:state()
        return s == "finished" or s == "error"
    end

    local function terminate()
        if stream then
            stream:dispose()
            stream = nil
        end
    end

    local function handle_stream()
        local started = sys.now()
        log("starting stream")
        while not is_ready() do
            if sys.now() > started + buffer + 10 then
                log("cannot open stream")
                -- try again
                return terminate()
            end
            coroutine.yield()
        end

        stream:start()

        log("starting stream %s", url)
        healthy = true
        worked_once = true

        while not is_failing() and not is_gone() do
            coroutine.yield()
        end

        log("ending stream %s", url)
        healthy = false

        while volume > 0 and not is_gone() do
            coroutine.yield()
        end

        return terminate()
    end

    local function open()
        if url == "" then
            last_error = "No stream configured"
            next_open = sys.now() + 5
            return
        end
        local ok, next_stream = pcall(resource.load_audio, {
            file = url,
            buffer = buffer + 5,
            paused = true,
        })
        if not ok then
            last_error = next_stream
            next_open = sys.now() + 5
            return
        end
        stream = next_stream
        volume = 0
        volume_target = 0
        stream:volume(volume * base_volume)
        handle = coroutine.wrap(handle_stream)
    end

    local function debug()
        dbg.write("Stream: %s", label or url)
        if not stream then
            dbg.write(" last error: %s", last_error)
            dbg.write(" next open: %f", next_open - sys.now())
            dbg.space()
        else
            local s, preload = stream:state()
            dbg.write(" url: %s", url)
            dbg.write(" state: %s", s)
            if s == "error" then
                dbg.write(" error: %s", preload)
            else
                dbg.write(" cur buffer: %s", preload or 0)
            end
            dbg.write(" target buffer: %ds", buffer)
            dbg.write(" volume: %f", volume)
            for k, v in pairs(stream:metadata()) do
                dbg.write("  %s: %s", k, v)
            end
        end
        dbg.space()
    end

    local function tick()
        if not stream and not closing and sys.now() > next_open then
            open()
        end
        if not stream then
            return
        end
        if volume < volume_target then
            volume = math.min(1, volume + 0.02)
        elseif volume > volume_target then
            volume = math.max(0, volume - 0.02)
        end
        stream:volume(volume * base_volume)
        handle()
    end

    local function set_volume(vol)
        volume_target = vol
    end

    local function on()
        set_volume(1)
    end

    local function off()
        set_volume(0)
    end

    local function is_healthy()
        return healthy
    end

    local function has_worked_once()
        return worked_once
    end

    local function close()
        -- Fade out and never reopen
        closing = true
        set_volume(0)
    end

    local function is_closed()
        return not stream
    end

    return {
        tick = tick;
        debug = debug;
        close = close;
        is_closed = is_closed;
        on = on;
        off = off;
        set_volume = set_volume;
        is_healthy = is_healthy;
        has_worked_once = has_worked_once;
        terminate = terminate;
    }
end

local function LocalPlayer(source, initial_volume)
    local volume = initial_volume or 1
    local volume_target = initial_volume or 1

    local audio = resource.load_audio{
        file = source.file:copy(),
        buffer = 2,
        paused = true,
    }

    local function eos()
        local s = audio:state()
        return s == "finished" or s == "error"
    end

    local function terminate()
        audio:dispose()
        audio = nil
    end

    local function debug()
        local s, preload = audio:state()
        dbg.write("Local")
        dbg.write(" file: %s", source.name)
        dbg.write(" state: %s", s)
        dbg.write(" cur buffer: %.3fs", preload or 0)
        dbg.write(" volume: %f", volume)
        dbg.space()
    end

    local function tick()
        if volume < volume_target then
            volume = math.min(1, volume + 0.02)
        elseif volume > volume_target then
            volume = math.max(0, volume - 0.02)
        end
        if volume > 0 then
            audio:start()
        else
            audio:stop()
        end
        audio:volume(volume * base_volume)

        debug()
    end

    local function set_volume(vol)
        volume_target = vol
    end

    local function on()
        set_volume(1)
    end

    local function off()
        set_volume(0)
    end

    return {
        tick = tick;
        on = on;
        off = off;
        set_volume = set_volume;
        eos = eos;
        terminate = terminate;
    }
end

-------------------------------------------------------------------------------------

-- Plays a list of stations. Each station can have an optional play time in
-- minutes, after which the next station in the list takes over. The next
-- station is buffered before its turn so the switch is a short crossfade.
-- If a station stops working or goes silent, the next station is tried
-- first. Only when every station has failed does the local fallback
-- playlist take over for longer than a few seconds.
--
-- It offers the same functions as a single StreamPlayer, so the fallback,
-- overlay and volume code works with it unchanged.
local function StationRotator()
    local START_TIMEOUT = 25  -- seconds (on top of the buffer) for a station to start
    local FADE_OUT = 3        -- seconds an old station keeps fading out

    local stations = {}       -- {name, url, minutes}
    local buffer = 10
    local signature
    local current             -- station playing (or trying to play)
    local pending             -- next station, buffering before its turn
    local outgoing = {}       -- old stations fading out
    local switch_at           -- time of the next scheduled switch, or nil
    local failures = 0        -- stations that failed in a row
    local had_success = false
    local volume_target = 0

    local function next_idx(idx)
        return idx % #stations + 1
    end

    local function start(idx)
        local station = stations[idx]
        log("preparing station %d: %s", idx, station.name)
        return {
            idx = idx,
            station = station,
            player = StreamPlayer(station.url, buffer, station.name),
            since = sys.now(),
            ok = false,
        }
    end

    local function retire(entry)
        if entry then
            entry.player.close()
            outgoing[#outgoing+1] = {
                player = entry.player,
                remove_at = sys.now() + FADE_OUT,
            }
        end
    end

    local function play_time(entry)
        local minutes = entry.station.minutes
        if #stations > 1 and minutes > 0 then
            return minutes * 60
        end
    end

    local function become_current(entry)
        retire(current)
        current = entry
        switch_at = nil -- set once the new station is actually playing
    end

    local function advance(reason)
        failures = failures + 1
        log("station %s: %s, trying next station", current.station.name, reason)
        local entry = pending
        pending = nil
        if not entry then
            entry = start(next_idx(current.idx))
        end
        become_current(entry)
    end

    local function set_stations(list, new_buffer)
        new_buffer = new_buffer or 10
        local new = {}
        for _, item in ipairs(list or {}) do
            local url = (item.url or ""):match("^%s*(.-)%s*$")
            if url ~= "" then
                local name = (item.name or ""):match("^%s*(.-)%s*$")
                new[#new+1] = {
                    name = name ~= "" and name or url,
                    url = url,
                    minutes = math.max(0, tonumber(item.minutes) or 0),
                }
            end
        end

        local parts = {tostring(new_buffer)}
        for _, station in ipairs(new) do
            parts[#parts+1] = station.name .. "|" .. station.url .. "|" .. station.minutes
        end
        local new_signature = table.concat(parts, "\n")
        if new_signature == signature then
            return false
        end
        signature = new_signature
        log("station list updated: %d station(s)", #new)

        -- Keep the station that is playing if it is still in the list
        local keep_idx
        if current and new_buffer == buffer then
            for idx, station in ipairs(new) do
                if station.url == current.station.url then
                    keep_idx = idx
                    break
                end
            end
        end

        if pending then
            pending.player.terminate()
            pending = nil
        end
        stations = new
        buffer = new_buffer
        failures = 0

        if keep_idx then
            current.idx = keep_idx
            current.station = stations[keep_idx]
            if current.ok then
                local seconds = play_time(current)
                switch_at = seconds and sys.now() + seconds or nil
            end
        else
            retire(current)
            current = nil
            switch_at = nil
            if #stations > 0 then
                current = start(1)
            end
        end
        return true
    end

    local function debug()
        dbg.write("Stations: %d configured", #stations)
        if current then
            dbg.write(" now: %s", current.station.name)
            if switch_at then
                dbg.write(" next switch in: %ds", math.floor(math.max(0, switch_at - sys.now())))
            elseif current.ok then
                dbg.write(" next switch: never")
            end
            if #stations > 1 then
                dbg.write(" next station: %s", stations[next_idx(current.idx)].name)
            end
        end
        dbg.write(" failed in a row: %d", failures)
        dbg.space()
        if current then
            current.player.debug()
        end
        if pending then
            pending.player.debug()
        end
    end

    local function tick()
        local now = sys.now()
        debug()

        -- Let old stations fade out, then dispose them
        for idx = #outgoing, 1, -1 do
            local old = outgoing[idx]
            old.player.tick()
            if old.player.is_closed() or now > old.remove_at then
                old.player.terminate()
                table.remove(outgoing, idx)
            end
        end

        if not current then
            return
        end

        current.player.set_volume(volume_target)
        current.player.tick()

        if current.player.is_healthy() then
            if not current.ok then
                current.ok = true
                failures = 0
                had_success = true
                local seconds = play_time(current)
                switch_at = seconds and now + seconds or nil
                log("now playing station %d: %s", current.idx, current.station.name)
            end
        elseif current.ok then
            return advance("stream dropped")
        elseif now > current.since + buffer + START_TIMEOUT then
            return advance("cannot start stream")
        end

        -- Buffer the next station before its turn
        if current.ok and switch_at and not pending and
           now >= switch_at - (buffer + 15)
        then
            pending = start(next_idx(current.idx))
        end

        if pending then
            pending.player.set_volume(0)
            pending.player.tick()
            if pending.player.is_healthy() then
                if switch_at and now >= switch_at then
                    log("switching to station %d: %s", pending.idx, pending.station.name)
                    local entry = pending
                    pending = nil
                    become_current(entry)
                end
            elseif now > pending.since + buffer + START_TIMEOUT then
                log("station %s did not start, skipping it", pending.station.name)
                local failed_idx = pending.idx
                pending.player.terminate()
                pending = nil
                local idx = next_idx(failed_idx)
                if idx == current.idx then
                    -- No other station works right now: stay and try again later
                    switch_at = now + buffer + 60
                else
                    pending = start(idx)
                end
            end
        end
    end

    local function skip_silent()
        -- Called when the silence detector fires. With more than one
        -- station, move on to the next one before using the fallback.
        if #stations > 1 and current and current.ok then
            advance("silence detected")
        end
    end

    local function set_volume(volume)
        volume_target = volume
        if current then
            current.player.set_volume(volume)
        end
    end

    local function is_healthy()
        return current ~= nil and current.player.is_healthy()
    end

    local function has_worked_once()
        -- The fallback code uses this to decide between a short (5 second)
        -- and a long fallback. Use the long one when there is nothing left
        -- to try.
        if #stations == 0 or failures >= #stations then
            return true
        end
        if #stations == 1 then
            return had_success
        end
        return false
    end

    return {
        tick = tick;
        set_stations = set_stations;
        skip_silent = skip_silent;
        set_volume = set_volume;
        on = function() set_volume(1) end;
        off = function() set_volume(0) end;
        is_healthy = is_healthy;
        has_worked_once = has_worked_once;
    }
end

local function Fallback()
    local pos = 0
    local playlist = {}
    local force_fallback_until = sys.now()
    local min_fallback = 60
    local player

    local function set_playlist(items)
        local next_playlist = {}
        for idx, item in ipairs(items) do
            next_playlist[idx] = {
                file = resource.open_file(item.file.asset_name);
                name = item.file.filename;
            }
        end

        -- make switching atomic. In case the above loop
        -- fails for any reason, nothing will change.
        playlist = next_playlist
        pos = 0
    end

    local function set_min_fallback(seconds)
        min_fallback = seconds
    end

    local function get_next()
        pos = pos % #playlist + 1
        local item = playlist[pos]
        if not item then
            return {
                file = resource.open_file "idle.mp3",
                name = "idle.mp3",
            }
        else
            return {
                file = item.file,
                name = item.name,
            }
        end
    end

    local function load_next()
        if player then
            player.terminate()
        end
        player = LocalPlayer(get_next())
    end

    local function is_active()
        return sys.now() < force_fallback_until
    end

    local function activate(for_seconds)
        log("triggering fallback for %d seconds", for_seconds)
        force_fallback_until = sys.now() + for_seconds
    end

    local function end_automatic()
        -- Ends an automatic fallback early, but leaves a fallback that
        -- was forced from the control page alone.
        if is_active() and force_fallback_until - sys.now() < 100000000 then
            log("ending automatic fallback")
            force_fallback_until = sys.now()
        end
    end

    local function check_if_needed(stream, silence_detector)
        -- Already in fallback? No change. Wait until the
        -- fallback expires.
        if is_active() then
            return
        end

        -- At this point, the stream is supposed to play. Check if
        -- it's broken or silent.
        if not stream.is_healthy() or silence_detector.is_silent() then
            if stream.has_worked_once() then
                -- Problem and then configured stream worked at
                -- least once? Then trigger hard fallback.
                activate(min_fallback)
            else
                -- Only trigger a very temporary fallback to give
                -- the stream a chance to start.
                activate(5)
            end
        end
    end

    local function tick()
        if not player or player.eos() then
            load_next()
        end
        dbg.write("Fallback")
        if is_active() then
            dbg.write(" active for %.3f", force_fallback_until - sys.now())
        else
            dbg.write(" not active")
        end
        dbg.space()
        player.tick()
    end

    return {
        tick = tick;
        check_if_needed = check_if_needed;
        activate = activate;
        end_automatic = end_automatic;
        set_playlist = set_playlist;
        set_min_fallback = set_min_fallback;
        is_active = is_active;
        set_volume = function(...) player.set_volume(...) end;
        on = function() player.on() end;
        off = function() player.off() end;
    }
end


local function Overlay()
    local queue = deque:new()
    local player = nil
    local volume = 0
    local last_h, last_m
    local overlays = {}
    local overlay_by_asset_spec = {}

    local function set_overlays(new_overlays)
        for _, overlay in ipairs(new_overlays) do
            overlay.asset_id = overlay.file.asset_id
            overlay.file = {
                file = resource.open_file(overlay.file.asset_name),
                name = overlay.file.filename,
            }
        end
        overlays = new_overlays

        overlay_by_asset_spec = {}
        for _, overlay in ipairs(overlays) do
            overlay_by_asset_spec[overlay.asset_id] = overlay.file
        end
    end

    local function enqueue(item)
        log("enqeue new item: %s", item.file.name)
        queue:push_right(item)
    end

    local function play(asset_spec, volume)
        local file = overlay_by_asset_spec[asset_spec]
        if file then
            enqueue{
                file = file,
                volume = volume or 0,
            }
        end
    end

    local function stop()
        player.terminate()
        player = nil
    end

    local function abort()
        stop()
        queue = deque:new()
    end

    local function update_time(h, m)
        local function minute_match(m, minute_config)
            if m == minute_config then
                return true
            elseif minute_config == "every-3" then
                return m % 3 == 0
            elseif minute_config == "every-5" then
                return m % 5 == 0
            elseif minute_config == "every-10" then
                return m % 10 == 0
            elseif minute_config == "every-15" then
                return m % 15 == 0
            elseif minute_config == "every-20" then
                return m % 20 == 0
            end
            return false
        end

        if h == last_h and m == last_m then
            return
        end
        last_h = h
        last_m = m
        local matched = {}
        for _, overlay in ipairs(overlays) do
            if h >= overlay.start_hour and
               h <= overlay.end_hour and
               minute_match(m, overlay.minute)
            then
                local item = {
                    file = overlay.file,
                    volume = overlay.volume,
                }
                if overlay.merge == "overwrite" then
                    matched = {item}
                elseif overlay.merge == "append" then
                    table.insert(matched, item)
                elseif overlay.merge == "prepend" then
                    table.insert(matched, 1, item)
                else
                    error "invalid merge value"
                end
            end
        end
        log("matched %d overlays at %02d:%02d", #matched, h, m)
        for _, item in ipairs(matched) do
            enqueue(item)
        end
    end

    local function debug()
        dbg.write("Overlay")
        if last_h then
            dbg.write(" time: %02d:%02d", last_h, last_m)
        else
            dbg.write(" time: <unknown>")
        end
        dbg.write(" queue: %d items", queue:length())
        dbg.space()
    end

    local function tick()
        if player then
            player.tick()
            if player.eos() then
                stop()
            end
        elseif not queue:is_empty() then
            local item = queue:pop_left()
            log("about to play next item")
            player = LocalPlayer(item.file)
            volume = item.volume
        end
        debug()
    end

    local function is_playing()
        return player ~= nil
    end

    local function get_volume()
        return volume
    end

    return {
        tick = tick;
        play = play;
        abort = abort;
        set_overlays = set_overlays;
        update_time = update_time;
        get_volume = get_volume;
        is_playing = is_playing;
    }
end

local function SilenceDetector()
    local above_threshold = sys.now()
    local loudness
    local threshold = 5
    local t = {}

    local function tick()
        loudness = sys.audio.loudness()
        if loudness > 0.05 then
            above_threshold = sys.now()
        end
    end

    local function set_threshold(new_threshold)
        threshold = new_threshold
    end

    local function silence_duration()
        return sys.now() - above_threshold
    end

    local function is_silent()
        return silence_duration() > threshold
    end

    local function debug()
        dbg.write("Silence detector")
        dbg.write(" silent for: %f", silence_duration())
        dbg.write(" threshold: %f", threshold)
        dbg.write(" loudness: %f", loudness)
        dbg.space()
    end

    local function graph()
        t = sys.audio.freq(t)
        local function avg(off, count)
            local sum = 0
            for i = off, off+count do
                sum = sum + t[i]
            end
            return sum/count
        end
        for i = 1, 32 do
            local x = i * WIDTH/33
            w:draw(x, HEIGHT-30  - t[i]*(HEIGHT-20), x + 30, HEIGHT-30, 0.3)
        end
        w:draw(0, HEIGHT-30, WIDTH*sys.audio.loudness(), HEIGHT)
    end

    return {
        tick = tick;
        is_silent = is_silent;
        set_threshold = set_threshold;
        debug = debug;
        graph = graph;
    }
end

-------------------------------------------------------------------------------------

local stream = StationRotator()
local fallback = Fallback()
local overlay = Overlay()
local silence_detector = SilenceDetector()

-------------------------------------------------------------------------------------
-- Image slideshow (configurable from the info-beamer dashboard)
--
-- Every image in the list has its own display time in seconds. Only the image
-- on screen and the next one are kept in memory. The next image is loaded a
-- few seconds before it is due, so the screen never goes blank. Images that
-- fail to load are skipped.

local function Slideshow()
    local FADE_TIME = 1      -- seconds for the crossfade transition
    local PRELOAD_TIME = 3   -- start loading the next image this early
    local LOAD_TIMEOUT = 20  -- give up on an image that takes longer to load
    local RETRY_DELAY = 2    -- wait before loading again after a failure

    local items = {}         -- {asset_name, filename, duration}
    local signature
    local current            -- image on screen
    local upcoming           -- image being loaded
    local previous           -- image fading out
    local switch_at = 0
    local retry_at = 0
    local load_idx           -- forces the index of the next image to load
    local scaling = "fit"
    local transition = "fade"

    local function dispose(entry)
        if entry then
            entry.image:dispose()
        end
    end

    local function next_idx(idx)
        return idx % #items + 1
    end

    local function load(idx)
        local item = items[idx]
        log("loading image %d: %s", idx, item.filename)
        return {
            idx = idx,
            asset_name = item.asset_name,
            filename = item.filename,
            image = resource.load_image(item.asset_name),
            since = sys.now(),
        }
    end

    local function needs_switch()
        -- Rotate if there is more than one image, or if the image on screen
        -- was removed from the list.
        return #items > 1 or current.idx == 0
    end

    local function set(new_items, new_scaling, new_transition)
        scaling = new_scaling or "fit"
        transition = new_transition or "fade"

        local list = {}
        for _, item in ipairs(new_items or {}) do
            if item.image and item.image.asset_name then
                list[#list+1] = {
                    asset_name = item.image.asset_name,
                    filename = item.image.filename or item.image.asset_name,
                    duration = math.max(1, tonumber(item.duration) or 10),
                }
            end
        end
        if #list == 0 then
            -- Nothing configured: show the placeholder included in the package
            list[1] = {
                asset_name = "background.jpg",
                filename = "background.jpg",
                duration = 10,
            }
        end

        local parts = {}
        for _, item in ipairs(list) do
            parts[#parts+1] = item.asset_name .. "@" .. item.duration
        end
        local new_signature = table.concat(parts, "|")
        if new_signature == signature then
            return
        end
        signature = new_signature
        items = list
        log("slideshow updated: %d image(s)", #items)

        dispose(upcoming)
        upcoming = nil
        load_idx = nil
        retry_at = 0

        if current then
            -- Keep the image on screen if it is still in the list,
            -- otherwise replace it as soon as the first new image is loaded.
            current.idx = 0
            for idx, item in ipairs(items) do
                if item.asset_name == current.asset_name then
                    current.idx = idx
                    break
                end
            end
            if current.idx > 0 then
                switch_at = sys.now() + items[current.idx].duration
            else
                switch_at = sys.now()
            end
        end
    end

    local function tick()
        local now = sys.now()

        if previous and (transition ~= "fade" or now > previous.fade_start + FADE_TIME) then
            dispose(previous)
            previous = nil
        end

        -- Start loading the next image
        if not upcoming and now >= retry_at then
            if not current then
                upcoming = load(load_idx or 1)
                load_idx = nil
            elseif needs_switch() and now >= switch_at - PRELOAD_TIME then
                upcoming = load(load_idx or next_idx(current.idx))
                load_idx = nil
            end
        end

        if not upcoming then
            return
        end

        local state = upcoming.image:state()
        if state == "loaded" then
            if not current or now >= switch_at then
                if current then
                    if transition == "fade" then
                        dispose(previous)
                        previous = current
                        previous.fade_start = now
                    else
                        dispose(current)
                    end
                end
                current = upcoming
                upcoming = nil
                switch_at = now + items[current.idx].duration
            end
        elseif state == "error" or now > upcoming.since + LOAD_TIMEOUT then
            log("cannot load image %s, skipping it", upcoming.filename)
            local failed_idx = upcoming.idx
            dispose(upcoming)
            upcoming = nil
            retry_at = now + RETRY_DELAY
            load_idx = next_idx(failed_idx)
            if current and load_idx == current.idx then
                -- Every other image failed: keep the current one for now
                load_idx = nil
                switch_at = now + items[current.idx].duration
            end
        end
    end

    local function draw_image(image, alpha)
        if scaling == "stretch" then
            image:draw(0, 0, WIDTH, HEIGHT, alpha)
        else
            util.draw_correct(image, 0, 0, WIDTH, HEIGHT, alpha)
        end
    end

    local function draw()
        if previous then
            draw_image(previous.image, 1)
            if current then
                local progress = math.min(1, (sys.now() - previous.fade_start) / FADE_TIME)
                draw_image(current.image, progress)
            end
        elseif current then
            draw_image(current.image, 1)
        end
    end

    local function debug()
        dbg.write("Slideshow")
        dbg.write(" images: %d", #items)
        if current then
            dbg.write(" showing: %s", current.filename)
            if needs_switch() then
                dbg.write(" next in: %ds", math.floor(math.max(0, switch_at - sys.now())))
            end
        end
        dbg.space()
    end

    return {
        set = set;
        tick = tick;
        draw = draw;
        debug = debug;
    }
end

local background = Slideshow()

util.json_watch("config.json", function(config)
    base_volume = config.base_volume
    if stream.set_stations(config.stations, config.buffer) then
        fallback.end_automatic()
    end
    fallback.set_playlist(config.playlist)
    fallback.set_min_fallback(config.min_fallback)
    overlay.set_overlays(config.overlays)
    silence_detector.set_threshold(config.silence_threshold)
    show_debug = config.show_debug
    background.set(config.images, config.scaling, config.transition)
    node.gc()
end)

util.data_mapper{
    ["overlay/play"] = function(raw)
        local asset_spec = json.decode(raw)
        overlay.play(asset_spec, 0.1)
    end;
    ["overlay/abort"] = function()
        overlay.abort()
    end;
    fallback = function(force)
        if force == "yes" then
            fallback.activate(1000000000)
        else
            fallback.activate(0)
        end
    end;
    time = function(msg)
        local time = json.decode(msg)
        overlay.update_time(time.hour, time.minute)
    end;
}

function node.render()
    dbg.reset()

    if not fallback.is_active() and silence_detector.is_silent() then
        stream.skip_silent()
    end

    fallback.check_if_needed(stream, silence_detector)

    background.tick()

    if show_debug then
        -- Original status screen: colour shows what is playing
        local l = sys.audio.loudness()
        if overlay.is_playing() then
            gl.clear(l, l, 0, 1)
        elseif fallback.is_active() then
            gl.clear(l, 0, 0, 1)
        else
            gl.clear(0, l, 0, 1)
        end
    else
        gl.clear(0, 0, 0, 1)
        background.draw()
    end

    stream.tick()
    fallback.tick()
    overlay.tick()
    silence_detector.tick()

    if overlay.is_playing() then
        if fallback.is_active() then
            fallback.set_volume(overlay.get_volume())
        else
            stream.set_volume(overlay.get_volume())
        end
    elseif fallback.is_active() then
        fallback.on()
        stream.off()
    else
        stream.on()
        fallback.off()
    end

    silence_detector.debug()
    background.debug()
    if show_debug then
        silence_detector.graph()
    end
end
