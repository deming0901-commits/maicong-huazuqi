/**
 * Harness Light bridge — the DeepSeek Harness half of the menu-bar status light.
 *
 * It does two things and nothing else:
 *
 *  1. Status: listens to the Host's session/agent/approval events and writes one
 *     small JSON record per session to
 *     `~/Library/Application Support/HarnessLight/status/<session>.json`.
 *     Records contain only {session, owner, state, updated} — never prompts,
 *     transcript text, tool payloads or file contents.
 *
 *  2. Model stepping: polls `…/bridge/commands/*.json` and, for each `step`
 *     command, moves the live agent's model selection through the advertised
 *     catalog with the same `AgentModel.select()` the Web UI uses. The result is
 *     written back to `…/bridge/responses/<id>.json` and the command is deleted.
 *
 * A heartbeat (`…/bridge/heartbeat.json`) is refreshed every two seconds so the
 * menu-bar app can tell "Harness is gone" apart from "nothing is happening".
 *
 * @module harness-light-bridge
 */
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'

export const name = 'harness-light-bridge'

/** The skin's slider is fed through a tiny same-origin JSON route. */
export const inject = ['webServer']

const VERSION = '1.1.0'
const HEARTBEAT_MS = 2000
const POLL_MS = 40
const CATALOG_TTL_MS = 60_000
const RESPONSE_TTL_MS = 60 * 60 * 1000

/** @param {import('@deepseek-ai/cordis').Context} ctx */
export function apply(ctx, config = {}) {
  const home = os.homedir()
  const dataDir = config?.dataDir
    || path.join(home, 'Library', 'Application Support', 'HarnessLight')
  const statusDir = path.join(dataDir, 'status')
  const bridgeDir = path.join(dataDir, 'bridge')
  const commandsDir = path.join(bridgeDir, 'commands')
  const responsesDir = path.join(bridgeDir, 'responses')
  const wheelAnimFile = path.join(bridgeDir, 'wheel-anim.json')
  for (const dir of [statusDir, bridgeDir, commandsDir, responsesDir]) {
    fs.mkdirSync(dir, { recursive: true })
  }

  /** session id → epoch ms of the last activity we saw for it. */
  const lastActive = new Map()
  /** session ids that were running, so a plain "idle" at boot is not a completion. */
  const running = new Set()
  /** session ids blocked on a user decision (approval / question). */
  const attention = new Set()
  /** model catalog cache. */
  let catalog = null
  let catalogAt = 0
  let currentName = null

  /** Optional service access: Cordis refuses a bare property read without inject. */
  const svc = name => {
    try {
      return ctx.get(name)
    } catch {
      return undefined
    }
  }

  const log = (message) => {
    // Harness has no dedicated log channel for plugins; keep it local and tiny.
    try {
      fs.appendFileSync(
        path.join(bridgeDir, 'bridge.log'),
        `${new Date().toISOString()} ${message}\n`,
      )
    } catch {}
  }

  let wheelAnimSeq = 0

  /** One gesture -> a short frame timeline the skin can interpolate. */
  function writeWheelAnim(fromIndex, toIndex, count) {
    if (!Number.isFinite(count) || count < 2) return
    const from = Math.round((Math.max(0, Math.min(count - 1, fromIndex)) / (count - 1)) * 240)
    const to = Math.round((Math.max(0, Math.min(count - 1, toIndex)) / (count - 1)) * 240)
    const distance = Math.abs(to - from)
    writeJSONAtomic(wheelAnimFile, {
      seq: ++wheelAnimSeq,
      from,
      to,
      startedAt: Date.now(),
      durationMs: Math.min(1400, 650 + distance * 4.0),
    })
  }

  const wheelAnimRoute = '/harness-light/wheel-anim'

  function registerWheelAnimRoute() {
    try {
      const dispose = ctx.webServer.register({
        kind: 'exact',
        path: wheelAnimRoute,
        handler: (req, res) => {
          try {
            const url = String(req.url ?? '')
            const loaded = new URL(url, 'http://local').searchParams.get('loaded')
            if (loaded) log(`wheel client loaded: ${loaded}`)
          } catch {}
          let body = '{"seq":0}'
          try { body = fs.readFileSync(wheelAnimFile, 'utf8') } catch {}
          res.writeHead(200, {
            'Content-Type': 'application/json; charset=utf-8',
            'Cache-Control': 'no-store',
            'Access-Control-Allow-Origin': '*',
          })
          res.end(body)
        },
      })
      ctx.effect?.(() => dispose)
      log('wheel anim route registered')
    } catch (error) {
      log(`wheel anim route failed: ${error?.message ?? error}`)
    }
  }

  registerWheelAnimRoute()

  // ---------------------------------------------------------------- status

  function recordFile(sessionId) {
    const safe = String(sessionId).replace(/[^A-Za-z0-9_-]/g, '_') || 'unknown'
    return path.join(statusDir, `${safe}.json`)
  }

  function writeJSONAtomic(file, value) {
    const tmp = `${file}.${process.pid}.${Math.random().toString(36).slice(2)}.tmp`
    fs.writeFileSync(tmp, JSON.stringify(value))
    fs.renameSync(tmp, file)
  }

  function writeRecord(sessionId, state) {
    if (!sessionId) return
    if (state === 'attention') attention.add(String(sessionId))
    else if (attention.has(String(sessionId))) attention.delete(String(sessionId))
    try {
      writeJSONAtomic(recordFile(sessionId), {
        session: String(sessionId),
        owner: String(sessionId),
        state,
        updated: Date.now() / 1000,
      })
    } catch (error) {
      log(`status write failed: ${error?.message ?? error}`)
    }
  }

  function removeRecord(sessionId) {
    attention.delete(String(sessionId))
    try {
      fs.rmSync(recordFile(sessionId), { force: true })
    } catch {}
  }

  function touch(sessionId) {
    if (sessionId) lastActive.set(String(sessionId), Date.now())
  }

  function liveAgents() {
    try {
      return typeof svc('agents')?.list === 'function' ? svc('agents').list() : []
    } catch {
      return []
    }
  }

  /**
   * A brand-new session: created by "New session" before any turn started.
   * The Web UI keeps a real live Session for that page, so its model picker
   * writes the selection to the *session*, not to the global default.
   */
  function isBlank(agent) {
    try {
      const boundary = svc('agents')?.turnBoundaryOf?.(agent.session)
      if (boundary !== undefined) return Number(boundary?.lastTurn ?? 0) === 0
    } catch {}
    return false
  }

  function createdAtOf(agent) {
    return Number(agent?.session?.header?.createdAt ?? 0)
  }

  /**
   * The agent the user is most likely looking at.
   *
   * The Host cannot see which session the Web UI currently displays, and the
   * window title is not reliable either: measured here, DSH often reports the
   * bare app name while a real session is on screen. So the rules are:
   *
   *   1. an explicit session id from the client, when it resolves;
   *   2. a session that is running or waiting for the user right now;
   *   3. the blank "new session" page, when it was created after every bit of
   *      activity *another* session has seen (the user just pressed "New
   *      session"). Its own activity must not count, or opening the page and
   *      then stepping it bumps its own stamp and locks the wheel onto it;
   *   4. the real session with the newest activity;
   *   5. a blank page, then the newest session by creation time.
   *
   * Rule 2 is the fix for the "the wheel only flips between MAX and 智能体团队
   * 协作" report: an empty session's ladder has no real reasoning levels, so
   * stepping it just toggles its two rungs while the session the user was
   * reading never moves.
   */
  function pickAgent(explicitId) {
    const agents = liveAgents()
    if (explicitId) {
      const exact = agents.find(a => String(a.id) === String(explicitId))
      if (exact) return exact
    }

    // A session the user has actually worked in always beats the empty
    // "new session" page -- but only when the blank page is not *newer* than
    // every bit of activity we have seen (that means the user just pressed
    // "New session" and is looking at it).
    // A session that is busy or blocked on the user is what is on screen.
    const busy = agents.filter(agent => {
      const id = String(agent.id)
      return running.has(id) || attention.has(id)
    })
    if (busy.length === 1) return busy[0]
    if (busy.length > 1) {
      let pick = busy[0]
      let best = -1
      for (const agent of busy) {
        const stamp = lastActive.get(String(agent.id)) ?? 0
        if (stamp > best) {
          best = stamp
          pick = agent
        }
      }
      return pick
    }

    const blanks = agents.filter(isBlank)
    let newestBlank = null
    for (const agent of blanks) {
      if (!newestBlank || createdAtOf(agent) > createdAtOf(newestBlank)) newestBlank = agent
    }
    if (newestBlank) {
      // Compare against activity in *other* sessions only.
      let otherActivity = 0
      for (const agent of agents) {
        if (String(agent.id) === String(newestBlank.id)) continue
        const stamp = lastActive.get(String(agent.id)) ?? 0
        if (stamp > otherActivity) otherActivity = stamp
      }
      if (createdAtOf(newestBlank) > otherActivity) return newestBlank
    }

    let winner = null
    let best = -1
    for (const agent of agents) {
      if (isBlank(agent)) continue
      const stamp = lastActive.get(String(agent.id)) ?? 0
      if (stamp > best) {
        best = stamp
        winner = agent
      }
    }
    if (winner) return winner
    if (newestBlank) return newestBlank
    if (blanks.length > 0) return blanks[0]

    let newest = null
    let newestAt = -1
    for (const agent of agents) {
      const at = createdAtOf(agent)
      if (at > newestAt) {
        newestAt = at
        newest = agent
      }
    }
    return newest
  }

  function defaultSelection() {
    try {
      return typeof svc('agentDefaultModel')?.currentSelection === 'function'
        ? svc('agentDefaultModel').currentSelection()
        : null
    } catch {
      return null
    }
  }

  function currentSelection(agent) {
    try {
      const selection = agent?.model?.current?.()
      if (selection) return selection
    } catch {}
    return defaultSelection()
  }

  // ------------------------------------------------------------- heartbeat

  let catalogRetryAt = 0
  /** Live sessions with the title the Web UI puts in the window. */
  function sessionSummaries() {
    return liveAgents().map(agent => {
      let title = null
      try {
        const snapshot = svc('sessionTitle')?.get?.(agent.session)
        title = typeof snapshot === 'string' ? snapshot : snapshot?.title ?? null
      } catch {}
      const selection = currentSelection(agent)
      return {
        id: String(agent.id),
        title: title && title.length > 0 ? title : null,
        blank: isBlank(agent),
        createdAt: createdAtOf(agent),
        model: selection ? `${selection.provider}/${selection.model}` : null,
      }
    })
  }

  async function writeHeartbeat() {
    // A plugin can be applied before the llm service is mounted; the first
    // preload would then cache an empty list forever. Retry lazily.
    if (catalog === null && Date.now() - catalogRetryAt > 10_000) {
      catalogRetryAt = Date.now()
      void loadCatalog().then(() => { void writeHeartbeat() })
    }
    const agent = pickAgent()
    const selection = currentSelection(agent)
    let defaultSelection = null
    try { defaultSelection = svc('agentDefaultModel')?.currentSelection?.() ?? null } catch {}
    let current = null
    if (selection) {
      let teamsEnabled = false
      try {
        teamsEnabled = Boolean(agent) && svc('agentTeams')?.isEnabled?.(agent) === true
      } catch {}
      let effortName = selection.reasoningEffort ? String(selection.reasoningEffort) : null
      if (selection.reasoningEffort) {
        try {
          const reasoning = await resolveEfforts(selection.provider, selection.model)
          const hit = reasoning?.efforts?.find(effort => effort.id === String(selection.reasoningEffort))
          if (hit) effortName = hit.name
        } catch {}
      }
      current = {
        provider: selection.provider,
        model: selection.model,
        name: catalogName(selection.provider, selection.model),
        effort: teamsEnabled ? 'team' : (selection.reasoningEffort ? String(selection.reasoningEffort) : null),
        effortName: teamsEnabled ? '智能体团队协作' : effortName,
      }
    }
    try {
      writeJSONAtomic(path.join(bridgeDir, 'heartbeat.json'), {
        version: VERSION,
        updated: Date.now() / 1000,
        pid: process.pid,
        profile: process.env.DSH_PROFILE ?? null,
        default: defaultSelection,
        current,
        models: catalog ?? null,
        sessions: sessionSummaries(),
      })
    } catch (error) {
      log(`heartbeat write failed: ${error?.message ?? error}`)
    }
  }

  function catalogName(provider, model) {
    if (catalog) {
      const hit = catalog.find(entry => entry.provider === provider && entry.model === model)
      if (hit) return hit.name
    }
    if (currentName?.provider === provider && currentName?.model === model) return currentName.name
    return model
  }

  // ------------------------------------------------------------ model catalog

  async function loadCatalog(force = false) {
    if (!force && catalog && Date.now() - catalogAt < CATALOG_TTL_MS) return catalog
    const entries = []
    try {
      const providers = svc('llm')?.listProviders?.() ?? []
      for (const provider of providers) {
        let models = []
        try {
          models = await svc('llm').listModels(provider.id)
        } catch (error) {
          log(`listModels(${provider.id}) failed: ${error?.message ?? error}`)
          continue
        }
        for (const model of models) {
          entries.push({
            provider: provider.id,
            model: model.id,
            name: model.name || model.id,
          })
        }
      }
    } catch (error) {
      log(`catalog failed: ${error?.message ?? error}`)
    }
    if (entries.length > 0) {
      catalog = entries
      catalogAt = Date.now()
    }
    return catalog ?? []
  }

  // ----------------------------------------------------------- model stepping

    /**
   * Best-effort update of the global default. The service persists through
   * the profile config editor, which refuses to run inside the HMR transaction
   * that created this plugin's timers ("HMR transactions cannot be nested"),
   * so a failure here is expected and not fatal: the session's own selection
   * is what the open page displays, and `lastChosen` covers future sessions.
   */
  /**
   * Writes the default selection straight into the profile patch. The Loader
   * watches that file and reconciles the agent-default-model entry, so the
   * home / new-session page updates live. Calling agentDefaultModel.saveSelection
   * from this plugin always fails with "HMR transactions cannot be nested"
   * because the write would run inside the plugin's own HMR transaction.
   */
  function writeDefaultSelection(selection) {
    try {
      const file = path.join(os.homedir(), '.dsh/profiles/desktop/cordis.patch.yml')
      const text = fs.readFileSync(file, 'utf8')
      const start = text.indexOf('- id: agent-default-model')
      if (start < 0) {
        log('default write skipped: no agent-default-model entry')
        return false
      }
      let end = text.indexOf('\n- id:', start + 1)
      if (end < 0) end = text.length
      let block = text.slice(start, end)
      block = block.replace(/(\n\s*provider:\s*)[^\n]+/, `$1${selection.provider}`)
      block = block.replace(/(\n\s*model:\s*)[^\n]+/, `$1${selection.model}`)
      if (selection.reasoningEffort !== undefined) {
        if (/\n\s*reasoningEffort:/.test(block)) {
          block = block.replace(/(\n\s*reasoningEffort:\s*)[^\n]+/, `$1${selection.reasoningEffort}`)
        } else {
          block = block.replace(/(\n\s*model:\s*[^\n]+)/, `$1\n    reasoningEffort: ${selection.reasoningEffort}`)
        }
      }
      const next = text.slice(0, start) + block + text.slice(end)
      const temp = `${file}.tmp-${process.pid}`
      fs.writeFileSync(temp, next)
      fs.renameSync(temp, file)
      log(`default selection -> ${selection.provider}/${selection.model} ${selection.reasoningEffort ?? ''}`)
      return true
    } catch (error) {
      log(`default write failed: ${error?.message ?? error}`)
      return false
    }
  }

  function persistDefault(selection) {
    writeDefaultSelection(selection)
  }

  /** Last model chosen with the wheel; new blank sessions inherit it. */
  let lastChosen = null

  const effortCache = new Map()

  /** Reasoning levels advertised for one exact model. */
  async function resolveEfforts(provider, model) {
    const key = `${provider}/${model}`
    if (effortCache.has(key)) return effortCache.get(key)
    let value = null
    try {
      const info = await svc('llm').resolveModelInfo(provider, model)
      const reasoning = info?.reasoning
      if (reasoning?.efforts?.length) {
        value = {
          efforts: reasoning.efforts.map(effort => ({
            id: String(effort.id),
            name: effort.name ?? String(effort.id),
          })),
          defaultEffort: reasoning.defaultEffort ? String(reasoning.defaultEffort) : null,
        }
      }
    } catch (error) {
      log(`resolveModelInfo(${key}) failed: ${error?.message ?? error}`)
    }
    effortCache.set(key, value)
    return value
  }

  /** Select through the Host controller: same path as the Web UI picker. */
  async function selectViaController(agent, selection) {
    const controller = svc('sessionController')
    if (typeof controller?.selectModel !== 'function') return { ok: false, error: 'sessionController unavailable' }
    try {
      await controller.selectModel({
        sessionId: agent.id,
        provider: selection.provider,
        model: selection.model,
        ...(selection.reasoningEffort === undefined ? {} : { reasoningEffort: selection.reasoningEffort }),
      })
      return { ok: true }
    } catch (error) {
      return { ok: false, error: error?.message ?? String(error) }
    }
  }

  async function handleEffortStep(delta, explicitSession) {
    const step = Number.isFinite(delta) ? Math.trunc(delta) : 0
    const agent = pickAgent(explicitSession)
    // The ladder position comes from the default selection, which is what the
    // home / new-session page shows. A blank draft session may carry its own
    // effort; preferring the default keeps wheel and page in sync.
    let selection = currentSelection(agent)
    if (!selection) selection = currentSelection(null)
    if (!selection) return { ok: false, error: '找不到当前模型' }
    const reasoning = await resolveEfforts(selection.provider, selection.model)
    if (!reasoning) return { ok: false, error: '当前模型没有可切换的推理等级' }
    const efforts = reasoning.efforts
    const teamService = svc('agentTeams')
    // The new-session page renders the blank draft agent; the window title may
    // still resolve to the working session. Keep both in the same team state.
    const teamTargets = []
    const seenTeam = new Set()
    for (const candidate of [agent, ...liveAgents().filter(isBlank)]) {
      if (!candidate) continue
      const id = String(candidate.id)
      if (seenTeam.has(id)) continue
      seenTeam.add(id)
      teamTargets.push(candidate)
    }
    let teamsEnabled = false
    for (const target of teamTargets) {
      try {
        if (teamService?.isEnabled?.(target) === true) {
          teamsEnabled = true
          break
        }
      } catch {}
    }

    // The ladder the wheel walks: the model's reasoning levels, then the
    // Team mode as the last step. The Web UI keeps Team as a separate toggle,
    // so both directions must keep it in sync with the effort.
    const TEAM_LEVEL = { id: 'team', name: '智能体团队协作', teams: true }
    const levels = [...efforts.map(effort => ({ ...effort, teams: false })), TEAM_LEVEL]
    const count = levels.length

    let index
    if (teamsEnabled) {
      index = count - 1
    } else {
      const currentId = selection.reasoningEffort ?? reasoning.defaultEffort ?? efforts[0]?.id
      index = levels.findIndex(level => !level.teams && level.id === currentId)
      if (index < 0) index = 0
    }
    // Clamp at both ends: the slider locks at the minimum / maximum instead of
    // wrapping around, so the wheel cannot jump from "Off" to the Team rung.
    const nextIndex = Math.min(count - 1, Math.max(0, index + step))
    const next = levels[nextIndex]
    if (nextIndex !== index) writeWheelAnim(index, nextIndex, count)
    const atEdge = nextIndex === index && step !== 0

    if (next.teams) {
      if (teamTargets.length === 0) {
        return { ok: false, error: '新会话页暂时无法启用智能体团队协作' }
      }
      let enabled = 0
      for (const target of teamTargets) {
        try {
          await teamService.setEnabled(target, true)
          enabled += 1
        } catch (error) {
          log(`enable teams failed on ${target.id}: ${error?.message ?? error}`)
        }
      }
      if (enabled === 0) {
        return { ok: false, error: '启用智能体团队协作失败' }
      }
      lastChosen = {
        provider: selection.provider,
        model: selection.model,
        ...(selection.reasoningEffort === undefined ? {} : { reasoningEffort: selection.reasoningEffort }),
        teams: true,
      }
      // Keep the page's effort/route in sync even while Team is on; Team itself
      // is a per-agent toggle the page shows separately.
      writeDefaultSelection({
        provider: selection.provider,
        model: selection.model,
        ...(selection.reasoningEffort === undefined ? {} : { reasoningEffort: selection.reasoningEffort }),
      })
    } else {
      if (teamsEnabled) {
        for (const target of teamTargets) {
          try {
            await teamService.setEnabled(target, false)
          } catch (error) {
            log(`disable teams failed on ${target.id}: ${error?.message ?? error}`)
          }
        }
      }
      const nextSelection = {
        provider: selection.provider,
        model: selection.model,
        reasoningEffort: next.id,
      }
      try {
        // The home / new-session page is driven by agentDefaultModel, not by
        // the blank draft session. Persist the effort there too so the page
        // (and the next new session) reflects the wheel.
        const savedDefault = writeDefaultSelection(nextSelection)
        // The blank draft agent is what the new-session page renders, while
        // the window title may still resolve to the working session. Update
        // both through the Host controller (the Web UI's own path) so the
        // page's model-selection projection really changes.
        const targets = new Set()
        if (agent) targets.add(agent)
        for (const candidate of liveAgents()) if (isBlank(candidate)) targets.add(candidate)
        let applied = 0
        for (const target of targets) {
          const via = await selectViaController(target, nextSelection)
          if (via.ok) {
            applied += 1
          } else {
            log(`controller select failed on ${target.id}: ${via.error}`)
            try {
              target.model?.select?.(nextSelection)
              applied += 1
            } catch (error) {
              log(`direct select failed on ${target.id}: ${error?.message ?? error}`)
            }
          }
        }
        log(`effort applied to ${applied}/${targets.size} agent(s)`)
        if (applied === 0 && !savedDefault) {
          return { ok: false, error: '找不到可切换的会话' }
        }
      } catch (error) {
        return { ok: false, error: `切换推理等级失败：${error?.message ?? error}` }
      }
      lastChosen = nextSelection
    }

    currentName = {
      provider: selection.provider,
      model: selection.model,
      name: catalogName(selection.provider, selection.model),
    }
    log(`effort step ${step}: ${levels[index].id} -> ${next.teams ? 'teams' : next.id} (${nextIndex + 1}/${count})${atEdge ? ' [locked at edge]' : ''} on ${selection.provider}/${selection.model}`)
    return {
      ok: true,
      field: 'reasoning',
      provider: selection.provider,
      model: selection.model,
      name: catalogName(selection.provider, selection.model),
      effort: next.teams ? 'team' : next.id,
      effortName: next.name,
      teams: Boolean(next.teams),
      index: nextIndex,
      count,
    }
  }

  async function handleStep(delta, field, explicitSession) {
    if (field !== 'model') return handleEffortStep(delta, explicitSession)
    const step = Number.isFinite(delta) ? Math.trunc(delta) : 0
    const entries = await loadCatalog()
    if (entries.length === 0) {
      return { ok: false, error: 'Harness 没有可用的模型' }
    }
    const agent = pickAgent(explicitSession)
    const selection = currentSelection(agent)
    let index = -1
    if (selection) {
      index = entries.findIndex(
        entry => entry.provider === selection.provider && entry.model === selection.model,
      )
    }
    if (index < 0) index = 0
    const count = entries.length
    // Same edge lock as the reasoning ladder: no wrap-around.
    const nextIndex = Math.min(count - 1, Math.max(0, index + step))
    const next = entries[nextIndex]
    // Keep the explicit reasoning effort the user already chose; only the
    // route changes. Models without that effort fall back to adapter defaults.
    const nextSelection = selection?.reasoningEffort
      ? { provider: next.provider, model: next.model, reasoningEffort: selection.reasoningEffort }
      : { provider: next.provider, model: next.model }

    try {
      if (agent && agent.model?.select) {
        agent.model.select(nextSelection)
        // The Web UI's own picker updates the session *and* the default
        // (session-controller `selectModel`). Without the default update the
        // new-session page keeps showing the old model.
        persistDefault(nextSelection)
      } else if (svc('agentDefaultModel')?.saveSelection) {
        await svc('agentDefaultModel').saveSelection(nextSelection)
      } else {
        return { ok: false, error: '找不到可切换的会话' }
      }
    } catch (error) {
      return { ok: false, error: `切换失败：${error?.message ?? error}` }
    }

    currentName = { provider: next.provider, model: next.model, name: next.name }
    lastChosen = nextSelection
    log(`model step ${step}: ${index + 1} -> ${nextIndex + 1}/${count} ${next.provider}/${next.model}${nextIndex === index && step !== 0 ? ' [locked at edge]' : ''}`)
    return {
      ok: true,
      provider: next.provider,
      model: next.model,
      name: next.name,
      index: nextIndex,
      count,
    }
  }

  // ---------------------------------------------------------------- diagnose

  function describeAgent(agent) {
    const selection = currentSelection(agent)
    let teams = false
    try {
      teams = svc('agentTeams')?.isEnabled?.(agent) === true
    } catch {}
    return {
      id: String(agent.id),
      createdAt: createdAtOf(agent),
      blank: isBlank(agent),
      lastActive: lastActive.get(String(agent.id)) ?? null,
      model: selection ? `${selection.provider}/${selection.model}` : null,
      reasoningEffort: selection?.reasoningEffort ?? null,
      teams,
    }
  }

  /**
   * Reads the signed-in account's wallet balances. Numbers stay strings on
   * the wire so no precision is lost before the app formats them.
   */
  async function handleBalance() {
    const service = svc('deepseekAccount')
    if (typeof service?.getBalance !== 'function') {
      return { ok: false, error: '账号服务不可用' }
    }
    const client = {
      version: '0.2.2-rc.5',
      locale: 'zh-Hans',
      timezoneOffsetSeconds: -new Date().getTimezoneOffset() * 60,
    }
    let result
    try {
      result = await service.getBalance(client)
    } catch (error) {
      return { ok: false, error: `余额查询失败：${error?.message ?? error}` }
    }
    if (result == null) return { ok: false, error: '未登录 DeepSeek 账号' }
    if (result.status === 'failed') return { ok: false, error: '余额查询失败' }
    if (result.status !== 'ready') return { ok: false, error: `余额不可用（${result.status}）` }
    const wallets = [...(result.value ?? []), ...(result.bonusWallets ?? [])]
      .filter(wallet => wallet && wallet.balance !== undefined)
    if (wallets.length === 0) return { ok: false, error: '没有可用的余额信息' }
    const cny = wallets.filter(wallet => wallet.currency === 'CNY')
    const chosen = cny.length > 0 ? cny : wallets
    const total = chosen.reduce((sum, wallet) => sum + Number(wallet.balance ?? 0), 0)
    return {
      ok: true,
      balance: Number.isFinite(total) ? total : 0,
      currency: chosen[0]?.currency ?? 'CNY',
      wallets: chosen.map(wallet => ({ balance: String(wallet.balance), currency: wallet.currency })),
    }
  }

  async function diagnose() {
    const agents = liveAgents().map(describeAgent)
    const picked = pickAgent()
    const selection = currentSelection(picked)
    const reasoning = selection ? await resolveEfforts(selection.provider, selection.model) : null
    return {
      efforts: reasoning?.efforts ?? null,
      currentEffort: selection?.reasoningEffort ?? reasoning?.defaultEffort ?? null,
      ok: true,
      picked: picked ? String(picked.id) : null,
      pickedBlank: picked ? isBlank(picked) : null,
      selection: selection
        ? {
            provider: selection.provider,
            model: selection.model,
            name: catalogName(selection.provider, selection.model),
            reasoningEffort: selection.reasoningEffort ?? null,
          }
        : null,
      agents,
      catalogCount: catalog?.length ?? 0,
    }
  }

  // ---------------------------------------------------------- command channel

  function pruneResponses() {
    try {
      const now = Date.now()
      for (const name of fs.readdirSync(responsesDir)) {
        const file = path.join(responsesDir, name)
        try {
          const stat = fs.statSync(file)
          if (now - stat.mtimeMs > RESPONSE_TTL_MS) fs.rmSync(file, { force: true })
        } catch {}
      }
    } catch {}
  }

  async function pollCommands() {
    let names = []
    try {
      names = fs.readdirSync(commandsDir).filter(name => name.endsWith('.json')).sort()
    } catch {
      return
    }
    if (names.length === 0) return
    for (const name of names) {
      const file = path.join(commandsDir, name)
      let command = null
      try {
        command = JSON.parse(fs.readFileSync(file, 'utf8'))
      } catch (error) {
        log(`bad command ${name}: ${error?.message ?? error}`)
        fs.rmSync(file, { force: true })
        continue
      }
      const id = String(command?.id ?? path.basename(name, '.json'))
      let result
      try {
        if (command?.cmd === 'step') {
          result = await handleStep(Number(command.delta ?? 0), command.field ?? 'reasoning', command.sessionId)
        } else if (command?.cmd === 'balance') {
          result = await handleBalance()
        } else if (command?.cmd === 'diagnose') {
          result = await diagnose()
        } else if (command?.cmd === 'refresh') {
          result = { ok: true }
        } else {
          result = { ok: false, error: `unknown command ${command?.cmd}` }
        }
      } catch (error) {
        result = { ok: false, error: String(error?.message ?? error) }
      }
      try {
        writeJSONAtomic(path.join(responsesDir, `res-${id}.json`), {
          id,
          ...result,
          at: Date.now() / 1000,
        })
      } catch (error) {
        log(`response write failed: ${error?.message ?? error}`)
      }
      fs.rmSync(file, { force: true })
      // A model change changes what the heartbeat should advertise.
      if (result?.ok) { void writeHeartbeat() }
    }
    pruneResponses()
  }

  // ---------------------------------------------------------------- wiring

  ctx.on('agent/status', ({ agent, status } = {}) => {
    const id = agent?.id
    if (!id) return
    touch(id)
    if (status === 'running') {
      running.add(String(id))
      writeRecord(id, 'execution')
    } else if (running.delete(String(id))) {
      writeRecord(id, 'completion')
    }
  }, { global: true })

  ctx.on('session/event', (session, event) => {
    const id = session?.id
    if (!id || !event) return
    const stamp = Date.now()
    switch (event.type) {
      case 'turn/start':
      case 'step/start':
      case 'user/message':
      case 'assistant/message':
      case 'tool/call':
        touch(id)
        writeRecord(id, 'execution')
        break
      case 'turn/end': {
        touch(id)
        running.delete(String(id))
        const kind = event.data?.reason?.kind
        writeRecord(id, kind === 'error' ? 'attention' : 'completion')
        break
      }
      case 'model/selection':
        touch(id)
        if (event.data?.provider && event.data?.model) {
          currentName = {
            provider: event.data.provider,
            model: event.data.model,
            name: catalogName(event.data.provider, event.data.model),
          }
        }
        void writeHeartbeat()
        break
      default:
        break
    }
    // Keep a coarse "last active" stamp for every event, so the model step
    // targets the session that is actually being used.
    lastActive.set(String(id), stamp)
  }, { global: true })

  ctx.on('agent/created', ({ agent } = {}) => {
    if (!agent || !lastChosen) return
    try {
      if (!isBlank(agent)) return
      const current = currentSelection(agent)
      if (current && current.provider === lastChosen.provider && current.model === lastChosen.model) return
      agent.model.select(lastChosen)
      if (lastChosen.teams) {
        void svc('agentTeams')?.setEnabled?.(agent, true)?.catch?.(() => {})
      }
      log(`new session ${agent.id} inherits wheel model ${lastChosen.provider}/${lastChosen.model}${lastChosen.teams ? ' + teams' : ''}`)
    } catch (error) {
      log(`new session inherit failed: ${error?.message ?? error}`)
    }
  }, { global: true })

  ctx.on('session/disposed', session => {
    const id = session?.id
    if (!id) return
    lastActive.delete(String(id))
    running.delete(String(id))
    removeRecord(id)
  }, { global: true })

  ctx.on('approval/request', async (request, next) => {
    const id = request?.agent?.id
    if (id) {
      touch(id)
      writeRecord(id, 'attention')
    }
    try {
      return await next()
    } finally {
      if (id) writeRecord(id, 'execution')
    }
  }, { global: true })

  ctx.on('user-questions/request', async (request, next) => {
    const id = request?.agent?.id
    if (id) {
      touch(id)
      writeRecord(id, 'attention')
    }
    try {
      return await next()
    } finally {
      if (id) writeRecord(id, 'execution')
    }
  }, { global: true })

  // Warm the catalog so the first heartbeat can show display names, not ids.
  void loadCatalog().then(() => { void writeHeartbeat() })

  // Timers are owned by the plugin fiber: unloading the plugin stops them.
  ctx.effect(() => {
    writeHeartbeat()
    const heartbeat = setInterval(() => { void writeHeartbeat() }, HEARTBEAT_MS)
    const poll = setInterval(() => { void pollCommands() }, POLL_MS)
    return () => {
      clearInterval(heartbeat)
      clearInterval(poll)
    }
  })

  ctx.effect(() => () => {
    // A graceful unload must not leave an amber "needs you" record behind.
    for (const id of [...lastActive.keys()]) removeRecord(id)
    try {
      fs.rmSync(path.join(bridgeDir, 'heartbeat.json'), { force: true })
    } catch {}
  })

  log(`bridge ${VERSION} loaded (data: ${dataDir})`)
}
