-- slack-lyrics: show the current lyric line of the playing song as your Slack status.
--
-- Setup:
--   1. Create a Slack app (https://api.slack.com/apps) with the USER token scopes
--      `users.profile:write` and (optional, to restore your old status) `users.profile:read`.
--      Install it to your workspace and copy the User OAuth Token (xoxp-...).
--   2. Provide the token in ONE of these ways:
--        export SPOTATUI_SLACK_TOKEN=xoxp-...        (in the shell that starts spotatui)
--        or put it alone in ~/.config/spotatui/slack-token  (chmod 600)
--   3. Bind the toggle command in config.yml:
--        plugin_commands:
--          slack-lyrics_toggle: "alt-l"
--
-- The feature is on by default once a token is found; the toggle state is remembered.

spotatui.require_api(6)

local SLACK_URL      = "https://slack.com/api/users.profile.set"
local SLACK_GET_URL  = "https://slack.com/api/users.profile.get"
local EMOJI          = ":headphones:"
local POLL_MS        = 500     -- how often to check playback position
local MIN_SEND_MS    = 1500    -- never send more than one update per 1.5s (Slack rate limits)
local EXPIRE_SECS    = 600     -- status auto-clears 10 min after the last update (crash safety)
local MAX_LEN        = 100     -- Slack status_text limit

-- ---------------------------------------------------------------- token
local function read_token()
  local t = os.getenv("SPOTATUI_SLACK_TOKEN")
  if t and t ~= "" then return t end
  local home = os.getenv("HOME") or ""
  local f = io.open(home .. "/.config/spotatui/slack-token", "r")
  if f then
    t = f:read("*l"); f:close()
    if t then t = t:gsub("%s+", "") end
    if t and t ~= "" then return t end
  end
  return nil
end

local TOKEN = read_token()

-- ---------------------------------------------------------------- state
local enabled = spotatui.storage_get("enabled")
if enabled == nil then enabled = true end

local lyrics = nil          -- array of { time_ms, text } for the current track, or nil
local synced = false
local track_uri = nil
local last_sent = nil       -- last status text sent
local pending = nil         -- text waiting for the throttle window
local last_send_clock = -1e9
local saved_status = nil    -- { text, emoji, expiration } from before we took over
local NULL = spotatui.json_decode("null")

-- Throttle clock: counts poll ticks (os.clock is CPU time, os.time is 1s resolution).
local ticks = 0
local function elapsed_ms() return ticks * POLL_MS end

-- Truncate to MAX_LEN characters without cutting a UTF-8 sequence.
local function truncate(s)
  local ok, len = pcall(utf8.len, s)
  if not ok or not len then return s:sub(1, MAX_LEN) end
  if len <= MAX_LEN then return s end
  local cut = utf8.offset(s, MAX_LEN)        -- byte index of char MAX_LEN
  return s:sub(1, cut - 1) .. "…"
end

-- ---------------------------------------------------------------- slack
local function slack_set(text, emoji, expiration, cb)
  if not TOKEN then return end
  local body = spotatui.json_encode({
    profile = {
      status_text = text,
      status_emoji = emoji,
      status_expiration = expiration,
    },
  })
  spotatui.http_post(SLACK_URL, body, {
    ["Authorization"] = "Bearer " .. TOKEN,
    ["Content-Type"]  = "application/json; charset=utf-8",
  }, function(resp, err)
    if err then
      spotatui.log("slack-lyrics: request failed: " .. tostring(err))
    elseif resp then
      local ok, data = pcall(spotatui.json_decode, resp.body or "")
      if not (ok and type(data) == "table" and data.ok == true) then
        local e = (ok and type(data) == "table" and data.error) or ("HTTP " .. tostring(resp.status))
        spotatui.log("slack-lyrics: Slack error: " .. tostring(e))
        if e == "ratelimited" then last_send_clock = elapsed_ms() + 30000 end -- back off 30s
        if e == "invalid_auth" or e == "not_authed" or e == "missing_scope" then
          spotatui.notify("slack-lyrics: Slack rejected the token (" .. e .. ")", 6)
        end
      end
    end
    if cb then cb() end
  end)
end

local function send(text)
  if not enabled or not TOKEN then return end
  text = truncate(text)
  if text == last_sent then pending = nil; return end
  if elapsed_ms() - last_send_clock < MIN_SEND_MS then
    pending = text                    -- flushed by the poll loop
    return
  end
  last_send_clock = elapsed_ms()
  last_sent = text
  pending = nil
  slack_set(text, EMOJI, os.time() + EXPIRE_SECS)
end

-- Remember the user's existing status so we can put it back afterwards.
local function save_current_status()
  if not TOKEN then return end
  spotatui.http_post(SLACK_GET_URL, "", {
    ["Authorization"] = "Bearer " .. TOKEN,
    ["Content-Type"]  = "application/x-www-form-urlencoded",
  }, function(resp)
    if not resp or not resp.ok then return end
    local ok, data = pcall(spotatui.json_decode, resp.body or "")
    if ok and type(data) == "table" and data.ok == true and type(data.profile) == "table" then
      local p = data.profile
      -- Don't "save" our own lyric status (e.g. left over from a crash).
      if p.status_emoji ~= EMOJI then
        local exp = p.status_expiration
        if exp == NULL then exp = 0 end
        saved_status = { text = p.status_text or "", emoji = p.status_emoji or "", expiration = exp or 0 }
      end
    end
  end)
end

local function restore_status()
  last_sent = nil
  pending = nil
  if not TOKEN then return end
  local s = saved_status or { text = "", emoji = "", expiration = 0 }
  if s.expiration ~= 0 and s.expiration < os.time() then s = { text = "", emoji = "", expiration = 0 } end
  slack_set(s.text, s.emoji, s.expiration)
end

-- ---------------------------------------------------------------- lyrics
local function fallback_text(track)
  if not track then return nil end
  local artists = (type(track.artists) == "table" and #track.artists > 0)
    and table.concat(track.artists, ", ") or nil
  return artists and (track.name .. " — " .. artists) or track.name
end

local function load_lyrics(attempt)
  attempt = attempt or 1
  local uri_at_request = track_uri
  spotatui.get_lyrics(function(data, err)
    if uri_at_request ~= track_uri then return end           -- track changed meanwhile
    if err or not data then lyrics = nil; synced = false; return end
    if data.status == "found" and type(data.lines) == "table" and #data.lines > 0 then
      lyrics = data.lines
      synced = false
      for _, l in ipairs(lyrics) do
        if (l.time_ms or 0) > 0 then synced = true; break end
      end
    elseif (data.status == "loading" or data.status == "not_started") and attempt < 5 then
      spotatui.set_timeout(2000, function() load_lyrics(attempt + 1) end)
    else
      lyrics = nil; synced = false
    end
  end)
end

local function current_line(progress)
  if not lyrics or not synced then return nil end
  local line = nil
  for _, l in ipairs(lyrics) do
    if (l.time_ms or 0) <= progress then line = l else break end
  end
  return line
end

-- ---------------------------------------------------------------- main loop
local function update()
  if not enabled or not TOKEN then return end
  local pb = spotatui.playback()
  if not pb or not pb.track then return end

  if not pb.is_playing then
    send("⏸ " .. fallback_text(pb.track))
    return
  end

  local line = current_line(pb.progress_ms or 0)
  local text
  if line and line.text and line.text:match("%S") then
    text = line.text
  else
    -- no synced lyrics, before the first line, or an instrumental gap
    text = fallback_text(pb.track)
  end
  send(text)
end

spotatui.set_interval(POLL_MS, function()
  ticks = ticks + 1
  if pending and elapsed_ms() - last_send_clock >= MIN_SEND_MS then
    local p = pending; pending = nil; last_sent = nil; send(p)
  end
  update()
end)

spotatui.on("track_change", function(pb)
  lyrics = nil; synced = false
  track_uri = pb and pb.track and (pb.track.uri or pb.track.name) or nil
  if track_uri then load_lyrics() end
end)

spotatui.on("start", function()
  if not TOKEN then
    spotatui.notify("slack-lyrics: no token (set SPOTATUI_SLACK_TOKEN or ~/.config/spotatui/slack-token)", 8)
    return
  end
  if enabled then save_current_status() end
  local pb = spotatui.playback()
  if pb and pb.track then
    track_uri = pb.track.uri or pb.track.name
    load_lyrics()
  end
end)

spotatui.on("quit", function()
  if enabled then restore_status() end
end)

spotatui.register_command("slack-lyrics_toggle", function()
  if not TOKEN then
    spotatui.notify("slack-lyrics: no Slack token configured", 5)
    return
  end
  enabled = not enabled
  spotatui.storage_set("enabled", enabled)
  if enabled then
    save_current_status()
    spotatui.notify("Slack lyrics status: ON", 3)
    update()
  else
    restore_status()
    spotatui.notify("Slack lyrics status: OFF", 3)
  end
end)
