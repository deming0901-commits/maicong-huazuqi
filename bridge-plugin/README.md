# Harness Light bridge

A Host plugin for DeepSeek Harness. It is the Harness-side companion of the
**Harness Light** macOS menu-bar app (the MCHOSE G87 V3 status light).

## What it does

- Writes one small JSON record per session to
  `~/Library/Application Support/HarnessLight/status/<session>.json`:
  `execution` while a turn runs, `attention` while an approval or a question is
  waiting, `completion` when a turn ends. No prompt text, transcript, tool
  payload or file content is read or written.
- Refreshes `…/bridge/heartbeat.json` every two seconds and advertises the
  current model and catalog, so the menu-bar app can distinguish “Harness is
  gone” from “nothing is happening”.
- Polls `…/bridge/commands/*.json` and applies `step` commands with
  `AgentModel.select()`, the same API the Web UI uses. The result is written to
  `…/bridge/responses/<id>.json`.

## Install

From DeepSeek Harness: **Plugins → Add plugin → choose this directory**, then
restart Harness. The Harness Light app can also install it for you
(Settings → DeepSeek Harness → Install bridge plugin).

## Privacy

Only session identifiers, agent status, turn boundaries, approval/question
boundaries and model identifiers are used. Conversation content is never read.
