# AI Usage Widget

A small Windows desktop widget that shows how much of your **Claude** and **Codex** plan limits you've used, so you don't have to type `/usage` or `/status` to find out.

<p align="center">
  <img src="docs/screenshot.png" alt="AI Usage widget showing Claude and Codex session and weekly limits with pace forecasts and history graphs" width="300">
  &nbsp;&nbsp;
  <img src="docs/compact.png" alt="Compact mode: one line per tool" width="300">
</p>

- **Claude**: 5-hour session and weekly limits, live from your Claude Code login
- **Codex**: 5-hour and weekly limits, read from Codex's own session logs
- **Pace forecast**: whether you'll run out before the window resets, and when
- **History graphs**: last 24 h under session bars, last 7 days under weekly bars
- **Tray icon**: your highest usage % in the taskbar, colour-coded; click to show or hide the widget
- **Compact mode**: two lines, for when you just want the numbers
- **Alerts**: Windows notifications at 80% and 95%, and when a limit resets
- **Lightweight**: one PowerShell script with WPF. No installs, no Node, no Python, no Electron.

## Requirements

- Windows 10 or 11 (Windows PowerShell 5.1 ships with both)
- [Claude Code](https://docs.claude.com/en/docs/claude-code) signed in with a Claude subscription (Pro or Max), and/or
- [Codex CLI](https://github.com/openai/codex) signed in with a ChatGPT plan

Either one is enough. The widget shows whatever it finds.

## Install

**Download (recommended)**

1. Grab **`ai-usage-widget-vX.Y.Z.zip`** from the [latest release](https://github.com/ARRY7686/ai-usage-widget/releases/latest).
2. Right-click the zip → **Properties** → tick **Unblock** → OK. Windows marks downloaded scripts, and unblocking avoids a security prompt.
3. Extract it anywhere permanent (e.g. `Documents\ai-usage-widget`) and double-click **`Launch.vbs`**.

**Or with git**

```powershell
git clone https://github.com/ARRY7686/ai-usage-widget.git
cd ai-usage-widget
wscript Launch.vbs
```

To start it at login, right-click the widget and tick **Start with Windows**.

## Using it

| Action | How |
|---|---|
| Move | Drag the card anywhere. The position is remembered. |
| Show / hide the widget | Left-click the tray icon |
| Menu | Right-click the card or the tray icon |
| Compact mode | Menu → *Compact mode* |
| History graphs on/off | Menu → *Show history graphs* |
| Keep above other windows | Menu → *Always on top* |
| Turn alerts on/off | Menu → *Alerts at 80% / 95% and on reset* |
| Check notifications work | Menu → *Send test alert* |
| Quit | Menu → *Exit* |

> **Tray icon hidden?** Windows 11 puts new tray icons in the `^` overflow. Drag it onto the taskbar, or turn it on in *Settings → Personalization → Taskbar → Other system tray icons*.

### Reading the bars

```
Session (5h)                         34%
██████████░░░░░░░░░░░░░░░░░│░░░░░░░░░░   ← fill, and the even-pace tick
         ▁▁▂▃▃▃▃▅▆▆▆                   ← history (24 h, or 7 days for weekly)
resets in 43m · Sun 03:19
pace: ~40% by reset
```

- **Fill**: how much of the limit is used. Turns amber at 75% and red at 90%.
- **White tick**: where you'd be if you spread usage evenly over the window. Fill past the tick means you're using it faster than even.
- **History graph**: usage over the last 24 hours (session) or 7 days (weekly), with drops where windows reset. Hover for the time span.
- **Pace line**: your projected usage at the reset time.
  - grey `pace: ~40% by reset`: you'll finish the window under the limit
  - amber `pace: runs out ~Fri 14:00, 1d 6h early`: you'll hit the limit before it resets (red when that's under an hour away)

The forecast uses the **faster** of two rates: your average since the window opened, and your recent rate from the history (last 30 min for 5-hour windows, last 24 h for weekly). A sudden burst shows up straight away, and a short pause doesn't hide a heavy window.

### Tray icon and compact mode

The tray icon shows the highest percentage across all limits: white normally, amber from 75%, red from 90%. Hover for every value.

Compact mode shows one line per tool. The percentage turns amber or red when the pace forecast says you'll run out before the reset. Hover a value for its reset time and forecast.

### Alerts

- One notification per limit per window when it passes each threshold (default **80%** and **95%**). The 95% alert replaces the 80% one, so they don't stack.
- A **"limit reset"** notification when a window that reached a threshold resets.
- Already-sent alerts are remembered in `alerts.json`, so restarting the widget doesn't repeat them.
- If Focus mode or Do Not Disturb is on, Windows delivers them silently to the notification centre.

## Configuration

`settings.json` is created next to the script when you move the widget or change an option:

```json
{
  "Left": 1226,
  "Top": 20,
  "Topmost": false,
  "Alerts": true,
  "AlertThresholds": [80, 95],
  "Compact": false,
  "ShowHistory": true,
  "Hidden": false
}
```

Edit `AlertThresholds` to any list of percentages and restart the widget. Poll intervals, history length and colours are constants at the top of `UsageWidget.ps1`.

## How it works

| | Source | Refresh |
|---|---|---|
| **Claude** | `GET https://api.anthropic.com/api/oauth/usage` with the OAuth token Claude Code stores in `~/.claude/.credentials.json`. This is the endpoint behind Claude Code's `/usage`. | every 2 min |
| **Codex** | The newest `token_count` event in `~/.codex/sessions/**/rollout-*.jsonl`, whose `rate_limits` field carries the primary (5h) and secondary (weekly) windows | every 20 s |

**History** is written to `history.csv` next to the script: one row when a value changes, or every 5 minutes, kept for 8 days. Claude history builds up while the widget runs. On first run, the last 7 days of Codex history are rebuilt from Codex's logs.

**The pace forecast** works out when the window started (`reset time − window length`), takes the faster of the window-average and recent burn rates, and extrapolates to the reset.

### Files it creates

| File | What |
|---|---|
| `settings.json` | position and options |
| `history.csv` | usage history for the graphs and forecast |
| `alerts.json` | which alerts have been sent for the current windows |
| `icon.png` | notification icon |
| `widget.log` | errors only |

## Privacy

- Your Claude token is read from disk and sent **only** to `api.anthropic.com`, the same place Claude Code sends it. The widget never writes to the credentials file and never refreshes the token itself.
- Codex data is read from local files only. No network calls.
- History stays on your machine in `history.csv`. No telemetry.

## Limitations

- **Codex numbers update only when you use Codex.** They come from Codex's own logs, so the header shows how old they are (`as of 12m ago`). If a window has passed its reset time since then, the widget shows it as 0%.
- **Claude history starts when you install.** The API gives only current values, so the Claude graphs fill in as the widget runs.
- **Claude login expiry.** If the Claude Code token has expired, the widget says `login expired: run claude`. Running Claude Code once refreshes the token.
- **Unofficial endpoint.** The Claude usage endpoint isn't a documented public API and may change without notice.

## Troubleshooting

- **Widget not visible?** Click the tray icon. It may also be behind a maximised window: press <kbd>Win</kbd>+<kbd>D</kbd> or turn on *Always on top*.
- **Off-screen after changing monitors?** Delete `settings.json` and it reappears at the top-right.
- **Something wrong?** Errors go to `widget.log` next to the script.
- **Debug render:** `powershell -STA -File UsageWidget.ps1 -Snapshot out.png [-Compact]` renders the widget with live data to a PNG and exits.

## Releasing (maintainers)

Bump `$Version` in `UsageWidget.ps1`, add a `## vX.Y.Z` section to `CHANGELOG.md`, commit, then:

```powershell
git tag vX.Y.Z
git push origin main vX.Y.Z
```

The [Release workflow](.github/workflows/release.yml) checks the version matches the tag, builds the zip, and publishes a GitHub Release with that changelog section as notes.

## Disclaimer

An unofficial community project, not affiliated with or endorsed by Anthropic or OpenAI. "Claude" and "Codex" are trademarks of their respective owners.

## License

[MIT](LICENSE)
