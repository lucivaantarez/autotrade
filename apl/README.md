# Anime Pixel Legends (APL) AutoTrade

Separate from the Adopt Me / LazyHub scripts in the repository root. Nothing
here imports or modifies `adm_autotrade.lua`.

- Place ID: `127888232241302`
- UI root: `PlayerGui.RollBrawl.HUD`
- Target flow: accept request -> Ready -> wait result -> NICE -> repeat
- No offer building. The script never adds items.

## Status

`apl_autotrade.lua` v0.1.0 is written from the captured evidence. It has not
been tested in-game yet; the first supervised trade is the next gate.
`apl_trade_probe.lua` remains the read-only diagnostic.

## Evidence

`apl/evidence/` is local-only (gitignored). Put the original dumps there:

- `trade_ui_dump.txt`
- `APL_Trade_Recording.txt`, or the distilled `.jsonl`
- probe output: `apl_trade_probe_<session>.jsonl`

## What the probe records

1. UI transitions in `HUD.TradeRequest`, `HUD.Trade`, `HUD.TradeDone`
   (add / remove / `Visible` / `Active` / `Text`, with the last known full path
   on removal).
2. The player's own clicks (`Activated`, `MouseButton1Click`) with the button
   label. This closes the gap in the earlier recorder, which could not tell a
   user click from an automatic UI change.
3. Outgoing `FireServer` / `InvokeServer` calls with arguments, filtered to
   trade keywords or an active trade window.
4. A composite `state` event whenever the request/trade/result/Ready/status
   changes, plus per-button signal connection counts (`signals` events).

## Verified timeline (2026-12-10 recording, 165 trade events)

The filtered recording corrects the earlier handoff: `HUD.Trade` is
**pre-created but hidden**. It was already in the tree at t=0.09s with
`Visible=false`, and only became visible at 11.779s. The recording is not a
mid-trade capture.

| t (s) | event |
|---|---|
| 9.211 | `TradeRequest` added |
| 11.228 | `TradeRequest` removed (the accept click itself was not recorded) |
| 11.779 | `Trade.Visible` false -> true; status "PUT IN WHAT YOU WANT TO GIVE..." |
| 16.942 | partner changed offer; status asks to check again |
| 18.721 | status "BELLAOFC644 IS READY" |
| 20.288 | `Ready.Label` "READY" -> "NOT READY"; status "BOTH READY - TRADING IN 3..." |
| 21.409 / 22.558 | countdown 2 / 1 |
| 25.021 | `Trade.Visible` false; `TradeDone` created |
| 26.162 | `TradeDone` removed (click not recorded) |

Measured deltas:

- request visible lifetime: 2.017s
- request removed -> trade panel visible: 0.551s
- local ready -> trade done: 4.733s
- `TradeDone` lifetime: 1.141s

Rules derived from the evidence:

- Open-trade signal is `Trade.Visible == true`, not `Trade` existence.
- `TradeRequest` existence alone is not enough either; check `Visible`.
- Ready is label-driven: click only while `Ready.Label.Text == "READY"`.
  `NOT READY` appears together with `BOTH READY - TRADING IN ...`, so it is a
  state label, not an action prompt.
- Ready can need a fresh click after the partner changes their offer
  (`CHANGED THEIR OFFER - CHECK IT AGAIN!`).
- `TradeDone` is created dynamically and lives ~1.1s in this sample. The
  auto-trade must react to `ChildAdded`, not a slow poll.
- Still unproven: which signal/remote each button uses. The probe records
  `Activated`, `MouseButton1Click`, `MouseButton1Down`, `InputBegan`
  connection counts and the outgoing remotes.

## Probe run 1 (live remote capture)

One full manual trade captured with the remote hook:

- Every trade button has **2 game connections on `Activated`**, 0 on
  `MouseButton1Click`, 1 on `MouseButton1Down`. `firesignal(button.Activated)`
  is the faithful click.
- Accept: `ReplicatedStorage.Remotes.Trade:InvokeServer("yes", requesterUserId)`
  (`RemoteFunction`).
- Ready: `ReplicatedStorage.Remotes.Trade:InvokeServer("ready", true)`.
- NICE: no remote call. It is a client-side dismissal of `TradeDone`.
- The first Ready click can be ignored (the label stays `READY`); the second
  click, after the partner's offer change, set it to `NOT READY`. Retry while
  the label is `READY`.
- `TradeDone` stays open until NICE; it is not a 1-second auto-close.

The same run completed: Accept click at t=10.124, `Trade.Visible` at t=10.223,
local Ready at t=23.185, countdown to t=25.49, `TradeDone` at t=28.278,
NICE click at t=31.12.

## AutoTrade v0.1.0

`apl_autotrade.lua` implements:

`WAIT_REQUEST -> ACCEPT -> READY -> NICE -> WAIT_REQUEST`

- Accepts only when `TradeRequest.Visible` and `AcceptTrade.Visible`.
- Waits for `Trade.Visible == true` before Ready (6s timeout).
- Clicks Ready only while `Ready.Label.Text == "READY"`. It resets the retry
  budget when the status says `CHANGED THEIR OFFER`, and ignores `NOT READY`
  and `BOTH READY`.
- Reacts to `TradeDone` creation, clicks `panel.Button` (NICE), and counts the
  trade when the panel disappears.
- Writes `<username>_winteraddons.json` every 5s: `completed` after 12s idle,
  `error` on accept/trade/NICE timeout, `active` otherwise.
- Does not add items and does not hop servers.

Limitations:

- `items` is `[]`: the result card exposes tier/percentage, not item names.
  Do not invent names.
- First run must be supervised; server-side trade validation still applies.
- Clicks use `firesignal` first, `getconnections` second, and a direct
  `Trade:InvokeServer` fallback for Accept/Ready. NICE has no remote, so its
  last resort is destroying the result panel.

## Verification

```bash
npx --yes luaparse apl/apl_autotrade.lua
npx --yes luaparse apl/apl_trade_probe.lua
node apl/tests/test_source.mjs
```

These are structural checks. The real gate is one supervised in-game trade.

## Supervised first test

Run one trade with the hop agent disabled and an automatic stop after the
first completion:

```lua
getgenv().APL_WINTERHUB_DISABLED = true
getgenv().APL_MAX_TRADES = 1
loadstring(game:HttpGet("https://raw.githubusercontent.com/lucivaantarez/autotrade/apl-autotrade/apl/apl_autotrade.lua"))()
```

Check progress from the executor console:

```lua
print(getgenv().APLAutoTrade.state(), getgenv().APLAutoTrade.count())
```

Stop without rejoining:

```lua
getgenv().APLAutoTrade.stop()
```

After the single trade passes, remove `APL_MAX_TRADES` and
`APL_WINTERHUB_DISABLED` to let WinterHub see the status file.

## WinterHub contract

The final script will reuse the existing game-agnostic contract:
`<username>_winteraddons.json` with `status`, `ts`, `count`, `items`.
Status values: `completed` (hop), `disconnected` / `error` (rejoin the same
server), `active` (heartbeat). The in-game script never hops.

## Overlay controls

- Drag the title bar to move the panel; `X` hides it and the small `APL`
  button restores it.
- `SAVE` writes the JSONL. Autosave runs every 20s and ~1s after `TradeDone`,
  so a completion survives even if the overlay is unreachable.
- Console fallback: `getgenv().APLProbe.save()`, `getgenv().APLProbe.file`.

## Safe mode

If the game misbehaves after loading, suspect the `__namecall` hook. Load with
remote capture disabled and test again:

```lua
getgenv().APL_PROBE_NO_REMOTE_HOOK = true
loadstring(game:HttpGet("https://raw.githubusercontent.com/lucivaantarez/autotrade/apl-probe/apl/apl_trade_probe.lua"))()
```

UI and click capture still work; remote names/args will be missing.

## Next gates

1. Run the probe during one manual trade and save the JSONL. (Done: probe run 1.)
2. Confirm whether clicking Ready fires a remote, and which one. (Done.)
3. Confirm Ready semantics (`READY` label vs `NOT READY` + BOTH READY). (Done.)
4. Supervise one autotrade cycle with `WINTERHUB.enabled = false`, then check
   `count` and the log.
5. Enable WinterHub and verify `<username>_winteraddons.json` on one idle hop.
6. Only then enable repeat cycles unattended.

## Re-running the probe

The probe is a per-account singleton. If a previous run errored and left the
guard behind, clear it from the executor console before re-executing:

```lua
getgenv()["__apl_trade_probe_<UserId>"] = nil
```
