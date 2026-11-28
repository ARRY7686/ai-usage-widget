# AI Usage Widget

A small Windows desktop widget that shows how much of your **Claude** and **Codex** plan limits you've used, so you don't have to type `/usage` or `/status` to find out.

<p align="center">
  <img src="docs/screenshot.png" alt="AI Usage widget showing Claude and Codex session and weekly limits" width="300">
</p>

- **Claude**: 5-hour session and weekly limits, live from your Claude Code login
- **Codex**: 5-hour and weekly limits, read from Codex's own session logs
- **Pace forecast**: whether you'll run out before the window resets, and when
- **Alerts**: Windows notifications at 80% and 95%, and when a limit resets
- **Lightweight**: one PowerShell script with WPF. No installs, no Node, no Python, no Electron.

## Requirements

- Windows 10 or 11 (Windows PowerShell 5.1 ships with both)
- [Claude Code](https://docs.claude.com/en/docs/claude-code) signed in with a Claude subscription (Pro or Max), and/or
- [Codex CLI](https://github.com/openai/codex) signed in with a ChatGPT plan

Either one is enough. The widget shows whatever it finds.

## Install

```powershell
git clone https://github.com/ARRY7686/ai-usage-widget.git
cd ai-usage-widget
wscript Launch.vbs
```

Or just double-click **`Launch.vbs`**. It starts the widget with no console window.

To start it at login, right-click the widget and tick **Start with Windows**.

## Using it

| Action | How |
|---|---|
| Move | Drag the card anywhere. The position is remembered. |
| Menu | Right-click the card |
| Refresh now | Menu → *Refresh now* |
| Keep above other windows | Menu → *Always on top* |
| Turn alerts on/off | Menu → *Alerts at 80% / 95% and on reset* |
| Check notifications work | Menu → *Send test alert* |
| Quit | Menu → *Exit* |

### Reading the bars

```
Session (5h)                         34%
██████████░░░░░░░░░░░░░░░░░│░░░░░░░░░░
resets in 43m · Sun 03:19
pace: ~40% by reset
```

- **Fill**: how much of the limit is used. Turns amber at 75% and red at 90%.
- **White tick**: where you'd be if you spread usage evenly over the window. Fill past the tick means you're using it faster than even.
- **Pace line**: your average rate since the window opened, projected forward.
  - grey `pace: ~40% by reset`: you'll finish the window under the limit
  - amber `pace: runs out ~Fri 14:00, 1d 6h early`: you'll hit the limit before it resets (red when that's under an hour away)

### Alerts

- One notification per limit per window when it passes each threshold (default **80%** and **95%**). The 95% alert replaces the 80% one, so they don't stack.
- A **"limit reset"** notification when a window that reached a threshold resets.
- Already-sent alerts are remembered in `alerts.json`, so restarting the widget doesn't repeat them.
- If Focus mode or Do Not Disturb is on, Windows delivers them silently to the notification centre.

## Configuration

`settings.json` is created next to the script the first time you move the widget or change an option:

```json
{
  "Left": 1226,
  "Top": 20,
  "Topmost": false,
  "Alerts": true,
  "AlertThresholds": [80, 95]
}
```

Edit `AlertThresholds` to any list of percentages and restart the widget. Poll intervals and colours are constants at the top of `UsageWidget.ps1`.

## How it works

| | Source | Refresh |
|---|---|---|
| **Claude** | `GET https://api.anthropic.com/api/oauth/usage` with the OAuth token Claude Code stores in `~/.claude/.credentials.json`. This is the endpoint behind Claude Code's `/usage`. | every 2 min |
| **Codex** | The newest `token_count` event in `~/.codex/sessions/**/rollout-*.jsonl`, whose `rate_limits` field carries the primary (5h) and secondary (weekly) windows | every 20 s |

The pace forecast works out when the window started (`reset time − window length`), divides usage by elapsed time to get a burn rate, and extrapolates that rate to the reset time.

## Privacy

- Your Claude token is read from disk and sent **only** to `api.anthropic.com`, the same place Claude Code sends it. The widget never writes to the credentials file and never refreshes the token itself.
- Codex data is read from local files only. No network calls.
- Nothing else leaves your machine. No telemetry.

## Limitations

- **Codex numbers update only when you use Codex.** They come from Codex's own logs, so the header shows how old they are (`as of 12m ago`). If a window has passed its reset time since then, the widget shows it as 0%.
- **Claude login expiry.** If the Claude Code token has expired, the widget says `login expired: run claude`. Running Claude Code once refreshes the token.
- **Unofficial endpoint.** The Claude usage endpoint isn't a documented public API and may change without notice.
- The pace forecast uses the average rate over the whole window, so a sudden burst shows up gradually.

## Troubleshooting

- **Widget not visible?** It isn't always-on-top by default, so a maximised window can cover it. Press <kbd>Win</kbd>+<kbd>D</kbd> or turn on *Always on top*.
- **Off-screen after changing monitors?** Delete `settings.json` and it reappears at the top-right.
- **Something wrong?** Errors go to `widget.log` next to the script.
- **Debug render:** `powershell -STA -File UsageWidget.ps1 -Snapshot out.png` renders the widget to a PNG with live data and exits.

## Disclaimer

An unofficial community project, not affiliated with or endorsed by Anthropic or OpenAI. "Claude" and "Codex" are trademarks of their respective owners.

## License

[MIT](LICENSE)
