# slack-lyrics

A spotatui plugin that sets your Slack status to the lyric line being sung right now
(:headphones: + the line). If a song has no synced lyrics it shows `Song — Artist`;
when paused it shows `⏸ Song — Artist`.

## Install

```bash
spotatui plugin add nguyen-quang-phu/slack-lyrics
```

## Setup

1. Create a Slack app at https://api.slack.com/apps → *OAuth & Permissions* → add **User Token Scopes**
   `users.profile:write` and `users.profile:read` (read lets the plugin restore your previous status).
2. Install the app to your workspace and copy the **User OAuth Token** (`xoxp-...`).
3. Give the token to the plugin, either:
   - `export SPOTATUI_SLACK_TOKEN=xoxp-...` in the shell that launches spotatui, or
   - save it in `~/.config/spotatui/slack-token` and run `chmod 600` on it.
4. Restart spotatui.

## Key binding

```yaml
plugin_commands:
  slack-lyrics_toggle: "alt-l"
```

Toggling off restores the status you had before. The on/off state is remembered.

## Notes

- Updates are throttled to at most one every 1.5 s and back off 30 s if Slack rate-limits.
- Each status is set to expire after 10 minutes, so if spotatui crashes or is killed
  (spotatui drops in-flight HTTP requests on quit), the lyric clears itself.
