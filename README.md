# Brookhaven Premium Ad Bypass (Delta / Android)

Lua script for **Roblox Brookhaven RP** that scans and fires reward/ad-related remotes to claim premium/ad rewards without watching the rewarded video ads, plus a small in-game UI for manual/auto sweeps.

> Target game: Brookhaven RP (PlaceId `4924922222`)

## Loadstring

After you push this repo to GitHub, use:

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/oedarkwebkiller/brookhaven-premium-ads-bypassing/main/brookhaven_premium_ad_bypass.lua"))()
```

## What it does

- Scans `ReplicatedStorage` for remotes whose names/paths look like ad/reward/premium/claim remotes.
- Scans `ReplicatedStorage` and `PlayerGui` for reward/premium identifiers (module keys, values, button/label text, attributes).
- Tries a broad set of argument shapes against discovered remotes (RemoteEvent `FireServer` and RemoteFunction `InvokeServer`).
- Optionally clicks visible ad/reward/claim GUI buttons (uses `firesignal` / `getconnections` when available).
- Provides a draggable mobile-friendly UI: **Claim All**, **Auto: ON/OFF**, **Rescan**, **Close**.
- Exposes a global API: `_G.BrookhavenAdBypass` / `shared.BrookhavenAdBypass`.

## How it works (technical)

Brookhaven's "watch ad for premium item" flow is client-driven: the client watches a rewarded ad, then tells the server the reward was earned via a RemoteEvent/RemoteFunction. This script:

1. Discovers likely reward remotes by keyword scoring (`reward`, `ad`, `premium`, `claim`, etc.).
2. Discovers likely reward IDs/names from game objects and UI.
3. Invokes each candidate remote with multiple common payload variants (no-arg, id-only, action+id, table payloads like `{rewardId=...}`, `{action="claim", reward=...}`, etc.).
4. Repeats on a timer in Auto mode.

Because Brookhaven updates can rename remotes or change payload shapes, the script uses heuristic discovery + broad argument fuzzing instead of hard-coded names. If a game update changes the server-side validation, you may need to update the keyword/payload lists.

## Usage

1. Join Brookhaven RP.
2. Execute the loadstring in Delta (or another executor).
3. Press **Claim All** to run one sweep.
4. Optionally enable **Auto** to keep sweeping (useful when reward UI appears later).

Console/API example:

```lua
local api = _G.BrookhavenAdBypass
api.Config.ClaimDelay = 0.2
api.Config.AutoClaimInterval = 10
api:ScanRemotes()   -- optional (ScanRemotes is a function; see below)
api.Sweep("manual")
api.StartAuto()
api.StopAuto()
```

## Configuration (top of the script)

- `AutoClaim` (bool) - auto loop on/off (also toggled by UI)
- `AutoClaimInterval` (seconds) - time between sweeps
- `ClaimDelay` (seconds) - delay between remote attempts
- `Verbose` (bool) - console logging
- `MaxPassesPerSweep` - retries per remote/target
- `UIEnabled` (bool) - show/hide UI

## Notes / limits

- This does **not** play real ads; it attempts to trigger the same reward remotes the client would call after an ad. If the server requires a verified ad-receipt token from Roblox ad APIs, remote-firing alone may not be sufficient for that specific flow.
- Works best when executed after the game UI has loaded (so reward IDs/buttons can be discovered).
- The script is defensive (`pcall` everywhere) to avoid hard-crashing on executor/game differences.
- Use on an alt / at your own risk. Server-side checks can change at any time.

## Files

- `brookhaven_premium_ad_bypass.lua` - main script (load this via loadstring)
- `README.md` - this file

## Disclaimer

For educational/research purposes. You are responsible for how you use it.
