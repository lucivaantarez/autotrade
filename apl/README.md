# Anime Pixel Legends (APL) AutoTrade

Separate from the Adopt Me / LazyHub scripts in the repository root. Nothing
here imports or modifies `adm_autotrade.lua`.

- Place ID: `127888232241302`
- UI root: `PlayerGui.RollBrawl.HUD`
- Target flow: accept request -> Ready -> wait result -> NICE -> repeat
- No offer building. The script never adds items.

## Status

Evidence gathering. There is no AutoTrade script yet. The current artifact is
`apl_trade_probe.lua`, a read-only diagnostic. It does not click, fire remotes,
or change trade behavior.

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

1. Run the probe during one manual trade and save the JSONL.
2. Confirm whether clicking Ready fires a remote, and which one.
3. Confirm Ready semantics (`READY` label vs `NOT READY` + BOTH READY).
4. Build the state machine on the captured remote names/args, then test it
   supervised before enabling repeat cycles.

## Re-running the probe

The probe is a per-account singleton. If a previous run errored and left the
guard behind, clear it from the executor console before re-executing:

```lua
getgenv()["__apl_trade_probe_<UserId>"] = nil
```
