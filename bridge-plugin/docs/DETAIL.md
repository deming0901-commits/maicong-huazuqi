# Harness Light bridge

This plugin connects DeepSeek Harness to the **Harness Light** macOS menu-bar
app. It exists because the light bar on an MCHOSE G87 V3 keyboard has to show
what Harness is doing, and because the keyboard wheel has to change Harness's
model — both need code inside Harness.

## Signals

| Harness event | Light state |
|---|---|
| `turn/start`, `tool/call`, assistant output | Executing (flowing blue) |
| `approval/request`, `user-questions/request` | Needs you (amber breathing) |
| `turn/end` with `completed` | Just finished (green breathing) |
| `turn/end` with `error` | Needs you (amber) |

Several sessions aggregate by priority: attention beats execution, which beats
completion. A stale executing record expires after five minutes so a crashed
run cannot pin the bar blue.

## Model stepping

The app drops `{"id": "...", "cmd": "step", "delta": 1}` into
`…/bridge/commands/`. The plugin moves the most recently used live agent's model
selection by `delta` places through the advertised provider catalog (wrapping at
both ends), then answers with the new model and its position. One wheel notch is
one model; fast spins are accumulated by the app and applied as one move.

## Files

```
~/Library/Application Support/HarnessLight/
  status/<session>.json        state per session
  bridge/heartbeat.json        liveness + current model + catalog
  bridge/commands/*.json       app → plugin
  bridge/responses/<id>.json   plugin → app
```

## Limitations

- A model step applies to the session the plugin believes is most recently
  active. If several sessions are running, the light bar still aggregates all of
  them, but the wheel only moves one.
- Status decisions are process-local: if Harness is killed, the heartbeat stops
  and the app falls back to idle instead of trusting the last record.
