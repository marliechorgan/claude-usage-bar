# Claude Usage Bar

A macOS menu-bar app that shows how much of your Claude plan you've used: the weekly limit and the 5-hour limit, when each resets, and whether an account will run out before it does. It works for one Claude login or several side by side.

![panel](screenshot.png)

Not made by or affiliated with Anthropic.

## What you need

- macOS 14 or later
- [Claude Code](https://claude.com/claude-code) installed and logged in to a Pro or Max plan (run `claude` once and `/login` if you haven't)

## Install

```bash
git clone <this repo>
cd claude-usage-bar
xcode-select --install   # once, if you don't have Xcode's command line tools
./build.sh
```

That builds the app (Apple Silicon and Intel), copies it to `/Applications` and starts it. Look for the numbers in your menu bar. Building it yourself means macOS doesn't block it as an app from an unidentified developer.

## More than one account

With no config file it shows your normal `claude` login. For several accounts, give each its own Claude Code config folder and log in to each one once:

```bash
CLAUDE_CONFIG_DIR=~/.claude-side claude   # then /login with the other account
```

Then create `~/.config/claude-usage-bar/accounts.json` (see `accounts.example.json`):

```json
{
  "accounts": [
    { "name": "Personal", "subtitle": "Max", "glyph": "☀︎", "symbol": "sun.max.fill", "tint": "orange" },
    { "name": "Side project", "subtitle": "Max", "glyph": "☾", "symbol": "moon.fill", "tint": "indigo",
      "config_dir": "~/.claude-side" },
    { "name": "Work", "subtitle": "Team seat", "glyph": "①", "symbol": "briefcase.fill", "tint": "blue",
      "token_file": "~/.config/claude-tokens/work.token", "group": "work", "desktop_app": false }
  ]
}
```

| Field | Meaning |
|---|---|
| `name` | Required. Shown on the card and in Settings. |
| `config_dir` | The account's `CLAUDE_CONFIG_DIR`. Leave out both this and `token_file` for your default `~/.claude` login. |
| `token_file` | Instead of a config folder: a file holding a token from `claude setup-token`. |
| `group` | Accounts in the same group sit together; with Mark set to None the menu bar separates groups with a bar. |
| `section` | Optional. The panel draws a divider between accounts whose section differs. Defaults to `group`. |
| `desktop_app` | `false` makes the row not open anything, for a login you only use in the terminal. |
| `subtitle` | Small text beside the name, e.g. the plan and what the account is for. |
| `glyph` | The mark in the menu bar (any character). |
| `symbol` | An [SF Symbol](https://developer.apple.com/sf-symbols/) name for the card. |
| `tint` | red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown or gray. |
| `desktop_profile` | Optional. If you run a second Claude desktop app with `--user-data-dir`, put that folder here and clicking its row opens that one. |
| `desktop_launcher` | Optional. An app that starts this account's desktop app, such as a per-account launcher in `/Applications`. If set, clicking the row opens it instead of starting Claude with `desktop_profile`, and the row shows its icon. |
| `usage_file` | Optional. A file another tool keeps this account's reading in, in Claude Code's statusLine-cache shape: `seven_day_pct`, `seven_day_resets_at`, `five_hour_pct`, `five_hour_resets_at` (ISO time or epoch seconds) and `at_epoch` (when it was read). The app shows whichever is newer, the file or its own check, so a fresh file saves a check. A file without `at_epoch` is ignored. |
| `role_id` | Optional. This account's id in the roles file (below). |

Top-level keys besides `accounts`: `roles` (below) and `breakdown_file` (see [What's using it](#whats-using-it)).

### Role labels from a file

If something else already decides what each account is for, the card can show that instead of a fixed subtitle. Add a `roles` block naming a YAML-style file, the top-level section to read, and the label for each key. The app reads lines like `key: id id …` in that section; an account whose `role_id` is in a key's list gets that key's label. A list of labels gives one label per position in the key's list. Labels follow `subtitle`, joined with " · ", and are re-read each time you open the panel.

```json
{
  "roles": { "file": "~/work/roles.yaml", "section": "accounts",
             "labels": { "primary": "main", "spare": ["first spare", "last resort"] } },
  "accounts": [ { "name": "Side project", "config_dir": "~/.claude-side", "role_id": "s" } ]
}
```

Quit and reopen the app after editing the file.

## Reading the panel

Each account is one row you can read left to right without reading sentences: its app icon and name, then the big number, the share of the week used (or left, in Settings). The number is black when the account is fine, orange when it is tight or will run out early, red when it is out.

Under it, one bar is the whole week, from the last reset on the left to the next reset at the right-hand end, which is labelled ("resets Fri 3pm"):

- **solid**: used so far;
- **outlined**: where the week ends if use carries on at this week's pace. If that is past the end, the outline and the reset turn orange: the account will run out before it resets;
- **the upright mark labelled "today"**: how far through the week the clock is. Solid past it means faster than an even pace.

Below the bar, at most a few short tags, most important first:

| Tag | Means |
|---|---|
| **runs out Tue 4pm · 3 days early** (orange) | At this pace the week runs out then, that long before its reset. A week that lasts to its reset gets no tag. |
| **week used up** (red) | The week is used up; the reset at the end of the bar says when it comes back. |
| **5-hour used up · back 4pm** (red) | The 5-hour limit is used up; it refills then. |
| **5-hour 62%** | The 5-hour limit, shown once it is half used; orange from 80%. |
| **Fable 70%** (purple) | How much of Fable's own allowance inside the week is used (needs a breakdown file). |
| **Fable runs out tonight 8pm** (purple) | Fable's allowance runs out then, before the week resets; other models keep working. It gets an orange outline when that is within 6 hours. |
| **now 3.1%/h** | How fast the account is using its week right now (needs a breakdown file with `rate_per_hour`). |

Times are said the way people say them ("tonight 9pm", "tomorrow 10am", "Mon 10:15am"). Every projected time is rounded the same way, to the nearest 15 minutes ("4pm" on the hour); a reset time is exact. A line at the foot is the key: used, at this pace, today, reset, and (with a breakdown file) the model colours, marked "estimated" once. Hover over any mark, tag or number for the same thing in a full sentence.

How the status is decided, in one place in the code (`assess`): **out** when the week, or the 5-hour limit if shown, is used up; **runs out early** when at this pace the week runs out 6 hours or more before it resets; **tight** when the week runs out within 6 hours of the reset, heads for 90% or more, or has 10% or less left; otherwise **on track**. The status is the week's own: Fable running out, a busy 5-hour window or an old reading colour only their own tag or label.

A reading over 20 minutes old says how old it is beside the name, in orange, because it may be out of date (only that label turns orange; the number keeps the week's own colour, as do a Fable or 5-hour tag); ↻ checks every account now. The header says how old the oldest reading is. Accounts with no reading yet fold into one line at the foot ("3 more accounts: no reading yet"); open it to see why for each (not checked yet, or what went wrong). Click a row to open or switch to that account's desktop app.

The panel is white with black text in light mode and black with white text in dark mode. Colour is kept for meaning: one colour per model, orange for a warning, red for out.

In the menu bar, a small ⚠︎ appears after the numbers when any account will run out early or a Fable allowance stops within 6 hours (Settings → Warning mark turns it off). With Mark set to None, numbers in the same `group` are separated by a dot and groups by a bar.

## What's using it

Optional. Set a top-level `breakdown_file` in the config to a JSON file that another tool writes with an estimate of what used each account's week. Any tool can write it; the companion Token Usage Graph's `meter` command is one. With no `breakdown_file`, or one that is missing or unreadable, the panel is exactly as above.

```json
{ "breakdown_file": "~/.local/state/claude-meter/breakdown.json", "accounts": [ … ] }
```

When the file has an entry for an account (matched on `name`, ignoring case), its row gains:

- the solid part of its bar split by model (Fable, Opus, Sonnet, Haiku), with one legend at the foot of the panel;
- the Fable tag, and the **now** tag when the file has `rate_per_hour`;
- when the file is more than 45 minutes old, a quiet **split 2 h old** in place of the split, and a plain black bar;
- a chevron that opens **What's using it**:
  - **Now** (when the file has `active_now`): the sessions with a call in the last hour, each with a small bar and how much of the week it used in that hour;
  - **This week** (or **What's using it**): the top sessions, each on two lines: the full title and its share of the week, then a small bar, the conversation's size and its cache clock. When two sessions share a title, each also shows its model. Sessions whose title starts with `fleet:` are background runs and fold into one **Background work · 8 runs** row; it starts closed and opens to the five largest and "3 more". When `last_hour` figures are present and there is no `active_now`, rows are sorted by the last hour first and show it in a column;
  - a conversation over 300K tokens shows its size ("620K") on its row, because every step re-reads it;
  - a cache clock on a row whose file has `cache_expires_at`: **cache 23m** while the conversation's cache is warm (orange under 15 minutes), then **cold · +0.4%**, what its next message costs once cold (`cold_restart_pct`). "Now" rows always show it; "This week" rows only when `last_call_at` is within 4 hours. It is a clock, not advice. Why it is worth seeing, from measured logs: coming back to a conversation within the hour missed the cache on about 1 to 2 turns in 100, after the hour on 90 to 100 in 100, and those rebuilds were about an eighth of interactive use;
  - **By thread** (when the file has `by_thread`): up to four rows like the session rows, largest first, the rest as "other";
  - the split by source: "you 33% · helpers 11% · background 11%" (sessions you ran, helper agents they started, scheduled and headless runs), scaled so the three add up to the meter's percent;
  - **Week so far**: a small line of this week's own readings, with the pace to the reset dashed. The app keeps the last 14 days of its own weekly readings in `~/Library/Application Support/Claude Usage Bar/history.json`; with fewer than 3 readings over 6 hours this week it draws nothing.

It starts closed and remembers open or closed per account. The bar's length is still Claude's own meter; everything from the breakdown file is an estimate from logs and is labelled as one. A file whose `generated_at` is more than 45 minutes old is treated as stale: the row says how old the estimate is and shows none of its numbers.

The file's shape (all times are epoch seconds; "points" are estimated percentage points of the weekly limit):

```json
{
  "generated_at": 1893800000,
  "accounts": [
    {
      "name": "Side project",
      "slot": "b",
      "week_pct": 46.0,
      "resets_at": 1894100000,
      "est_points": 29.0,
      "by_model": { "fable": 17.3, "opus": 5.3, "sonnet": 6.3, "haiku": 0.0 },
      "by_source": { "desktop": 20.0, "subagents": 6.0, "fleet": 3.0 },
      "fable_points": 17.3,
      "fable_cap": 50,
      "fable_cap_eta": 1893990000,
      "full_eta": null,
      "top_sessions": [ { "title": "Research notes", "points": 4.3, "model": "fable" } ],
      "rate_per_hour": 3.1,
      "by_thread": { "Onboarding": 21.0, "Data pipeline": 12.0 },
      "active_now": [ { "title": "Research notes", "points": 4.3, "model": "fable", "last_hour": 1.2 } ]
    }
  ]
}
```

`generated_at` and an `accounts` list are required; without them the file is ignored. `rate_per_hour`, `by_thread` and `active_now` are optional, as are a session's `last_hour` (% of the week in the last hour), `context_tokens`, `last_call_at`, `session_id`, `cache_expires_at` (epoch seconds) and `cold_restart_pct`; a file without them draws exactly as one always did. In an entry only `name` is required, and anything left out (or `null`) is left out of the row; an empty or missing session list says so when opened. `by_source` keys `desktop`, `subagents` and `fleet` are shown as "you", "helpers" and "background"; other keys are shown as written. Model families other than the four above get a grey segment. `slot`, `week_pct`, `resets_at`, `est_points` and `full_eta` are accepted but not shown: the app uses its own reading for the weekly figure and its run-out time, so there is one run-out time, not two.

The file is re-read every 30 seconds and whenever you open the panel.

## How it gets the numbers

A check runs one tiny Claude Code turn for an account (`claude -p hi --model haiku`) and reads the rate-limit figures Claude Code prints with it. They're the same numbers `/usage` and the statusLine show. While the panel is open, any account whose newest reading is more than 2 minutes old is checked (looked at every 30 seconds); while it is closed, an account is checked once its newest reading passes 15 minutes. A failed check is retried after 10 minutes. ↻ checks every account now. Each check uses a tiny amount of that plan's usage; a `usage_file` that is fresher than these limits means no check at all.

It never reads, copies or refreshes your cookies or keychain, and never touches the network itself. Claude Code uses its own login for that account. If you give an account a `token_file`, the app reads that file and passes the token to that one Claude Code run, nothing else. The turn runs in an empty temporary folder and leaves out your user settings and MCP servers, so your own hooks and tools don't run with it.

## Settings

Click the gear in the panel to choose: used or left, which accounts appear in the menu bar, which limit the menu-bar number shows, the warning mark, the 5-hour tag, the reset-time label, a notification when a nearly-used-up limit resets, and open at login. Which accounts appear in the menu bar is remembered by account name, so adding or reordering accounts keeps each setting with its account.

## Checking it

`ClaudeUsageBar --selftest` checks, on fixed inputs and a fixed clock, the roles-file, usage-file and breakdown-file parsing, the status rules (including the 6-hour line between "tight" and "runs out early"), the time wording and its 15-minute rounding, the tags, the cache clock, the source split adding up to the meter, the thread rows, the folding and sorting of sessions, the history file and line, the pace maths, and that a breakdown file without the optional fields draws pixel for pixel as it does with them absent. It exits 1 if any case fails.

`ClaudeUsageBar --snapshot <dir>` takes live readings and renders the panel and settings, dark and light, to PNGs (and, with a breakdown file, the panel with every "What's using it" open, as `panel-expanded-*.png`). Two options let you render from fixture files instead of your own setup:

- `--config <file>` uses that accounts file instead of yours. With it, the snapshot takes readings only from each account's `usage_file`: it runs no Claude Code check and makes no network call.
- `--breakdown <file>` uses that breakdown file instead of the config's `breakdown_file`.
- `--history <file>` draws the small week line from that history file. A snapshot only reads it, and never writes the app's own.

```bash
"dist/Claude Usage Bar.app/Contents/MacOS/ClaudeUsageBar" --snapshot /tmp/shots \
  --config fixtures/accounts.json --breakdown fixtures/breakdown.json
```

`./build.sh --no-install` builds `dist/Claude Usage Bar.app` without touching the installed copy. If the newest SDK in your Command Line Tools can't compile SwiftUI without Xcode, `build.sh` says so and uses the newest one that can; set `SDKROOT` to choose one yourself.
