# Changelog

## v1.0.0 - 2026-11-29

First release.

- Claude 5-hour session and weekly limits, live from your Claude Code login
- Codex 5-hour and weekly limits, read from Codex's session logs
- Pace forecast on every limit, with an even-pace marker on the bar. It uses the faster of your whole-window average and your recent rate (last 30 min for 5-hour windows, last 24 h for weekly).
- History sparklines: last 24 h under session bars, last 7 days under weekly bars. Codex history is backfilled from its logs on first run.
- Tray icon showing your highest usage percentage, colour-coded. Left-click shows or hides the widget; right-click opens the full menu.
- Compact mode: two lines, one per tool, with hover tooltips for reset times and pace
- Windows notifications at 80% / 95% (configurable) and when a limit resets
- Start with Windows, always on top, remembered position
