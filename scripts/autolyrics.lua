--[[
    autolyrics.lua by zydezu
	(https://github.com/zydezu/mpvconfig/blob/main/scripts/autolyrics.lua)

	* Based on https://github.com/guidocella/mpv-lrc

    Tries to download lyrics and display them for said file
--]]

mp.utils = require("mp.utils")
mp.input = require("mp.input")

local options = {
    -- General
    musixmatch_token = "2501192ac605cc2e16b6b2c04fe43d1011a38d919fe802976084e7",

    -- Lyrics
    download_for_all = false,                                       -- try to get subtitles for music without metadata
    load_for_youtube = true,                                        -- try to load lyrics on youtube videos
    store_lyrics_seperate = true,                                   -- store lyrics in ~~Pictures/mpv/lyrics/
    lyrics_store = "~/Pictures/mpv/lyrics/",                        -- where to store downloaded lyric files if store_lyrics_seperate is true
    strip_artists = true,                                           -- remove lines with the names of the artists from NetEase lyrics
    cache_loading = true,                                           -- try to load lyrics that were already downloaded
    run_automatically = false                                       -- run this script without pressing Alt+m
}
require("mp.options").read_options(options)

local manual_run = false
local got_lyrics = false
local without_timestamps = false
local downloading_name = ""
local old_subtitle_count, subtitle_count

local function show_error(message)
    mp.msg.error(message)
    if mp.get_property_native("vo-configured") and manual_run then
        mp.osd_message(message, 5)
    end
end

local function curl(args)
    local r = mp.command_native({name = "subprocess", capture_stdout = true, args = args})

    if r.killed_by_us then
        -- don't print an error when curl fails because the playlist index was changed
        return false
    end

    if r.status < 0 then
        show_error("subprocess error: " .. r.error_string)
        return false
    end

    if r.status > 0 then
        show_error("curl failed with code " .. r.status)
        return false
    end

    local response, error = mp.utils.parse_json(r.stdout)

    if error then
        show_error("Unable to parse the JSON response")
        return false
    end

    return response
end

local function get_metadata()
    local metadata = mp.get_property_native("metadata")
    local title, artist, album
    if metadata then
        if next(metadata) == nil then
            mp.msg.info("Couldn't load metadata!")
        else
            title = metadata.title or metadata.TITLE or metadata.Title
            if options.download_for_all then
                title = mp.get_property("media-title")
                title = title:gsub("%b[]", "") .. " "
            end
            artist = mp.get_property("filtered-metadata/by-key/Artist") or mp.get_property("filtered-metadata/by-key/Album_Artist") or mp.get_property("filtered-metadata/by-key/Uploader")
            if options.download_for_all and not artist then
                artist = " "
            end
            album = metadata.album or metadata.ALBUM or metadata.Album or ""
        end
    else
        mp.msg.info("Couldn't load metadata!")
    end

    if not title then
        show_error("This song has no title metadata")
        return false
    end

    if not artist then
        show_error("This song has no artist metadata")
        return false
    end

    local duration = mp.get_property_number("duration") or 0

    return title, artist, album, duration
end

local function normalize_tokens(s)
    s = (s or ""):lower()
    s = s:gsub("[%p]", " ")
    for _, ch in ipairs({"～", "：", "，", "。", "！", "？", "（", "）", "「", "」", "『", "』", "・", "—", "–", "…", "’", "‘", "“", "”", "　"}) do
        s = s:gsub(ch, " ")
    end
    local tokens = {}
    for tok in s:gmatch("%S+") do
        tokens[#tokens + 1] = tok
    end
    return tokens
end

local function tokens_to_set(tokens)
    local set = {}
    for _, tok in ipairs(tokens) do
        set[tok] = true
    end
    return set
end

local function is_subset(a, b)
    if #a == 0 then
        return false
    end
    local set_b = tokens_to_set(b)
    for _, tok in ipairs(a) do
        if not set_b[tok] then
            return false
        end
    end
    return true
end

local function titles_match(requested, candidate)
    if not requested or not candidate then
        return false
    end
    local a = normalize_tokens(requested)
    local b = normalize_tokens(candidate)
    if table.concat(a) == table.concat(b) then
        return true
    end
    return is_subset(a, b) or is_subset(b, a)
end

local function artists_match(requested, candidate)
    if not requested or not candidate then
        return false
    end
    if requested:match("^%s*$") or candidate:match("^%s*$") then
        return true
    end
    if requested:lower() == candidate:lower() then
        return true
    end
    local ignored = {["the"] = true, ["and"] = true, ["feat"] = true, ["ft"] = true, ["with"] = true, ["vs"] = true, ["x"] = true}
    local req_tokens = normalize_tokens(requested:gsub("[;&/,]", " "))
    local cand_tokens = normalize_tokens(candidate:gsub("[;&/,]", " "))
    local cand_set = tokens_to_set(cand_tokens)
    for _, tok in ipairs(req_tokens) do
        if not ignored[tok] and #tok > 1 and cand_set[tok] then
            return true
        end
    end
    local req_set = tokens_to_set(req_tokens)
    for _, tok in ipairs(cand_tokens) do
        if not ignored[tok] and #tok > 1 and req_set[tok] then
            return true
        end
    end
    return false
end

local function metadata_matches(title, artist, candidate_title, candidate_artist)
    return titles_match(title, candidate_title) and artists_match(artist, candidate_artist)
end

local function strip_artists(lyrics)
    for _, pattern in pairs({'作词', '作詞', '作曲', '制作人', '编曲', '編曲', '詞', '曲'}) do
        lyrics = lyrics:gsub('%[[%d:%.]*] ?' .. pattern .. ' ?[:：] ?.-\n', '')
    end
    return lyrics
end

local function create_folder(path)
	local args
	if package.config:sub(1,1) == '\\' then
		-- Windows: normalize slashes and use 'mkdir' with '/S' for nested folders
		local win_path = path:gsub("/", "\\")
		args = { "cmd", "/c", "mkdir", win_path }
	else
		-- Unix/macOS/Linux
		args = { "mkdir", "-p", path }
	end

	local res = mp.utils.subprocess({ args = args })
	if res.status == 0 then
		mp.msg.info("Successfully created folder: " .. path)
	else
		mp.msg.error("Failed to create folder: " .. path)
	end
end

local function clean_lrc(lyrics)
    if not lyrics:find("^%s*%[%d") then
        return lyrics
    end
    local out = {}
    local last_ts, last_text
    for line in (lyrics .. "\n"):gmatch("(.-)\r?\n") do
        local ts, text = line:match("^%[([%d:%.]+)%]%s*(.*)$")
        if ts then
            if text:match("%S") then
                if not (ts == last_ts and text == last_text) then
                    out[#out + 1] = "[" .. ts .. "] " .. text
                    last_ts, last_text = ts, text
                end
            end
        elseif line:match("%S") then
            out[#out + 1] = line
        end
    end
    return table.concat(out, "\n") .. "\n"
end

local function save_lyrics(lyrics)
    if not lyrics or lyrics == "" or #lyrics < 100 then
        show_error("Lyrics not found")
        return
    end
    lyrics = clean_lrc(lyrics)

    local current_sub_path = mp.get_property("current-tracks/sub/external-filename")

    if current_sub_path and lyrics:find("^%[") == nil then
        show_error("Only lyrics without timestamps are available, so the existing LRC file won't be overwritten")
        return
    end

    lyrics = lyrics:gsub("’", "'"):gsub("' ", "'"):gsub("\\", "") -- remove strange characters

    if options.strip_artists then
        lyrics = strip_artists(lyrics)
    end

    local function is_url(s)
        local url_pattern = "^[%w]+://[%w%.%-_]+%.[%a]+[-%w%.%-%_/?&=]*"
        return string.match(s, url_pattern) ~= nil
    end

    downloading_name = downloading_name:gsub("\\", " "):gsub("/", " ")

    local path = mp.get_property("path")
    local media = downloading_name .. " [" .. mp.get_property("filename/no-ext") .. "]"
    local pattern = '[\\/:*?"<>|]'

    if (is_url(path) and path or nil) and options.load_for_youtube then
        local youtube_ID = ""
        if not downloading_name then
            youtube_ID = " [" .. mp.get_property("filename"):match("[?&]v=([^&]+)") .. "]"
        end
        local filename = string.gsub(media:sub(1, 100):gsub(pattern, ""), "^%s*(.-)%s*$", "%1") .. youtube_ID
        path =  mp.command_native({"expand-path", options.lyrics_store .. filename})
    else
        if options.store_lyrics_seperate then
            path = mp.command_native({"expand-path", options.lyrics_store .. media})
        end
    end

    local lrc_path = (path:gsub("?", "") .. ".lrc")
    local dir_path = lrc_path:match("(.+[\\/])")

    if mp.utils.readdir(dir_path) == nil and options.store_lyrics_seperate then
        create_folder(dir_path)
    end

    local lrc = io.open(lrc_path, "w")
    if lrc == nil then
        show_error("Failed writing to " .. lrc_path)
        return
    end
    lrc:write(lyrics)
    lrc:close()

    if lyrics:find("^%[") then
        mp.command(current_sub_path and "sub-reload" or "rescan-external-files")
        if manual_run then
            mp.osd_message("Lyrics downloaded")
        end
        got_lyrics = true
        without_timestamps = false
    else
        if manual_run then
            mp.osd_message("Lyrics without timestamps downloaded")
        end
        without_timestamps = true
    end
end

local function musixmatch_download()
    local title, artist, album, duration = get_metadata()

    if not title then
        return
    end

    mp.msg.info("Fetching lyrics (musixmatch)")
    if manual_run then
        mp.osd_message("Fetching lyrics (musixmatch)")
    end
    mp.msg.info("Requesting: " .. title .. " - " .. artist)

    local response = curl({
        "curl",
        "--silent",
        "--max-time", "15",
        "--get",
        "--cookie", "x-mxm-token-guid=" .. options.musixmatch_token, -- avoids a redirect
        "https://apic-desktop.musixmatch.com/ws/1.1/macro.subtitles.get",
        "--data", "app_id=web-desktop-app-v1.0",
        "--data", "usertoken=" .. options.musixmatch_token,
        "--data-urlencode", "q_track=" .. title,
        "--data-urlencode", "q_artist=" .. artist,
    })

    if not response then
        return
    end

    if response.message.header.status_code == 401 and response.message.header.hint == "renew" then
        show_error("The Musixmatch token has been rate limited - https://github.com/guidocella/mpv-lrc >>> script-opts/lrc.conf explains how to generate a new one.")
        return
    end

    if response.message.header.status_code ~= 200 then
        show_error("Request failed with status code " .. response.message.header.status_code .. ". Hint: " .. response.message.header.hint)
        return
    end

    local lyrics = ""
    local body = response and response.message and response.message.body and response.message.body.macro_calls

    if not body then
        show_error("Invalid response structure: macro_calls not found")
        return
    end
    local matcher = body["matcher.track.get"]
    if not matcher or not matcher.message or not matcher.message.header then
        show_error("Invalid matcher.track.get structure")
        return
    end

    if matcher.message.header.status_code == 200 then
        local track = matcher.message.body and matcher.message.body.track
        if not track or not track.artist_name or not track.track_name then
            show_error("Track data missing")
            return
        end
        if not metadata_matches(title, artist, track.track_name, track.artist_name) then
            show_error("Musixmatch match rejected: requested \"" .. title .. " - " .. artist .. "\", got \"" .. track.track_name .. " - " .. track.artist_name .. "\"")
            return
        end
        downloading_name = track.artist_name .. " - " .. track.track_name

        if track.has_subtitles == 1 then
            local subtitles = body["track.subtitles.get"]
            if subtitles and subtitles.message and subtitles.message.body then
                local subtitle_list = subtitles.message.body.subtitle_list
                if subtitle_list and subtitle_list[1] and subtitle_list[1].subtitle then
                    lyrics = subtitle_list[1].subtitle.subtitle_body or ""
                else
                    show_error("Subtitles data is malformed")
                end
            else
                show_error("Subtitle data missing")
            end

        elseif track.has_lyrics == 1 then
            local lyrics_data = body["track.lyrics.get"]
            if lyrics_data and lyrics_data.message and lyrics_data.message.body and lyrics_data.message.body.lyrics then
                lyrics = lyrics_data.message.body.lyrics.lyrics_body or ""
            else
                show_error("Lyrics data is missing or malformed")
            end

        elseif track.instrumental == 1 then
            show_error("This is an instrumental track")
            return
        else
            show_error("No lyrics or subtitles found")
        end
    end

    save_lyrics(lyrics)
end

local function embedded_download()
    local metadata = mp.get_property_native("metadata")
    if not metadata then
        return false
    end
    local lyrics
    for k, v in pairs(metadata) do
        local lk = k:lower()
        if type(v) == "string" and (lk == "lyrics" or lk == "syncedlyrics" or lk == "unsyncedlyrics") then
            if not lyrics or #v > #lyrics then
                lyrics = v
            end
        end
    end
    if not lyrics or not lyrics:match("%[%d+:%d+") then
        return false
    end
    mp.msg.info("Using lyrics embedded in file metadata")
    local title = metadata.title or metadata.TITLE or metadata.Title or ""
    local artist = metadata.artist or metadata.ARTIST or metadata.Artist or metadata.album_artist or metadata.ALBUM_ARTIST or metadata["ALBUM ARTIST"] or ""
    downloading_name = artist ~= "" and (artist .. " - " .. title) or title
    save_lyrics(lyrics)
    return got_lyrics
end

local function lrclib_candidate_matches(title, artist, duration, item)
    if type(item) ~= "table" or not item.trackName or item.instrumental then
        return false
    end
    if not titles_match(title, item.trackName) then
        return false
    end
    local diff = (duration and duration > 0 and item.duration) and math.abs(item.duration - duration) or nil
    if diff and diff > 15 then
        return false
    end
    if artists_match(artist, item.artistName or "") then
        return true
    end
    return diff ~= nil and diff <= 5
end

local function lrclib_pick_candidate(results, title, artist, album, duration)
    local best, best_score
    for _, item in ipairs(results) do
        if lrclib_candidate_matches(title, artist, duration, item) then
            local diff = (duration and duration > 0 and item.duration) and math.abs(item.duration - duration) or 0
            local score = 0
            if item.syncedLyrics and item.syncedLyrics ~= "" then
                score = score + 100
            end
            score = score - diff * 2
            if item.trackName:lower() == title:lower() then
                score = score + 30
            end
            if album and album ~= "" and item.albumName and item.albumName:lower() == album:lower() then
                score = score + 20
            end
            if not best_score or score > best_score then
                best, best_score = item, score
            end
        end
    end
    return best
end

local function lrclib_download()
    local title, artist, album, duration = get_metadata()

    if not title or not artist then
        return
    end

    mp.osd_message('Fetching lyrics (lrclib.net)')

    local response = curl({
        "curl",
        "--silent",
        "--max-time", "15",
        "--get",
        "https://lrclib.net/api/get",
        "--data-urlencode", "track_name=" .. title,
        "--data-urlencode", "artist_name=" .. artist,
        "--data-urlencode", "album_name=" .. album,
        "--data-urlencode", "duration=" .. duration,
    })

    local best
    if response and response.trackName then
        if response.instrumental == true then
            show_error("This is an instrumental track")
            return
        end
        if lrclib_candidate_matches(title, artist, duration, response) then
            best = response
        else
            show_error("lrclib match rejected: requested \"" .. title .. " - " .. artist .. "\", got \"" .. response.trackName .. " - " .. (response.artistName or "") .. "\"")
        end
    end

    if not best then
        local results = curl({
            "curl",
            "--silent",
            "--max-time", "15",
            "--get",
            "https://lrclib.net/api/search",
            "--data-urlencode", "track_name=" .. title,
            "--data-urlencode", "artist_name=" .. artist,
        })
        if type(results) == "table" and results[1] then
            best = lrclib_pick_candidate(results, title, artist, album, duration)
        end
    end

    if not best then
        local results = curl({
            "curl",
            "--silent",
            "--max-time", "15",
            "--get",
            "https://lrclib.net/api/search",
            "--data-urlencode", "q=" .. title .. " " .. artist,
        })
        if type(results) == "table" and results[1] then
            best = lrclib_pick_candidate(results, title, artist, album, duration)
        end
    end

    if not best then
        local results = curl({
            "curl",
            "--silent",
            "--max-time", "15",
            "--get",
            "https://lrclib.net/api/search",
            "--data-urlencode", "track_name=" .. title,
        })
        if type(results) == "table" and results[1] then
            best = lrclib_pick_candidate(results, title, artist, album, duration)
        end
    end

    if not best then
        return
    end

    downloading_name = (best.artistName or artist) .. " - " .. best.trackName
    local lyrics = best.syncedLyrics
    if not lyrics or lyrics == "" then
        lyrics = best.plainLyrics
    end
    save_lyrics(lyrics)
end

local function auto_download()
    if old_subtitle_count ~= subtitle_count and options.cache_loading then
        print("Subs previously downloaded - not downloading again")
    else
        got_lyrics = false
        if not embedded_download() then
            lrclib_download()
            if not got_lyrics then
                musixmatch_download()
            end
        end
        if without_timestamps then
            mp.osd_message("Lyrics without timestamps downloaded automatically")
        end
        if not got_lyrics and not without_timestamps then
            show_error("Lyrics not found")
        end
    end
end

local function get_subtitle_count()
    local track_list = mp.get_property_native("track-list", {})
    local sub_count = 0
    for _, track in ipairs(track_list) do
        if track["type"] == "sub" then
            sub_count = sub_count + 1
        end
    end
    return sub_count
end

local function check_downloaded_subs()
    old_subtitle_count, subtitle_count = get_subtitle_count(), nil

    if old_subtitle_count > 0 then
        print("Subtitles detected - aborting autolyrics.lua")
        return
    end

    if options.cache_loading then
        -- check if already downloaded lyrics exist and were loaded
        local current_sub_path = mp.get_property("current-tracks/sub/external-filename")
        mp.set_property("sub-file-paths", mp.command_native({"expand-path", options.lyrics_store}))
        mp.command(current_sub_path and "sub-reload" or "rescan-external-files")
        subtitle_count = get_subtitle_count()
    end

    if options.run_automatically then
        auto_download()
    end
end

mp.add_key_binding("alt+m", "musixmatch-download", function()
    manual_run = true
    auto_download()
end)

mp.add_key_binding("alt+n", "netease-download", function()
    manual_run = true
    lrclib_download()
end)

mp.add_key_binding("alt+o", "offset-sub", function()
    local sub_path = mp.get_property("current-tracks/sub/external-filename")

    if not sub_path then
        show_error("No external subtitle is loaded")
        return
    end

    mp.set_property("sub-delay", mp.get_property_number("playback-time"))
    mp.command("sub-reload")
    mp.osd_message("Subtitles updated")
end)

check_downloaded_subs()
