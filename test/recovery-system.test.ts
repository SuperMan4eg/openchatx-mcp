import assert from "node:assert/strict"
import { mkdtemp, rm } from "node:fs/promises"
import { createServer } from "node:http"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import express from "express"

import { MCP_CONFIG } from "../src/config.js"
import { registerRecoveryRoutes } from "../src/recovery/dashboard-routes.js"
import {
  loadOperationalState,
  migrateOperationalState,
  updateOperationalState,
} from "../src/recovery/operational-state.js"
import { redactSecrets, redactText } from "../src/security/redact.js"
import { buildMacOSUpdaterScript } from "../src/update/macos-installer.js"

test("operational state migrates legacy unversioned state to low-risk defaults", () => {
  const state = migrateOperationalState({ onboardingCompleted: true })
  assert.equal(state.schemaVersion, 4)
  assert.equal(state.onboardingCompleted, true)
  assert.equal(state.update.channel, "beta")
  assert.equal(state.safeMode.enabled, false)
  assert.equal(state.accessMode, "allow-low-risk")
  assert.equal(state.agentAccess.paused, false)
  assert.equal(state.notifications.enabled, true)
  assert.equal(state.notifications.approvalRequired, true)
  assert.equal(state.desktop.confirmTunnelRestart, true)
})

test("tunnel restart confirmation defaults on and preserves explicit opt-out", () => {
  const legacy = migrateOperationalState({ schemaVersion: 4, desktop: { closeToTray: false } })
  assert.equal(legacy.desktop.confirmTunnelRestart, true)
  const optedOut = migrateOperationalState({
    ...legacy,
    desktop: { ...legacy.desktop, confirmTunnelRestart: false },
  })
  assert.equal(optedOut.desktop.confirmTunnelRestart, false)
  assert.equal(optedOut.desktop.closeToTray, false)
  assert.equal(optedOut.notifications.tunnelDisconnected, true)
})

test("recovery settings API persists tunnel restart confirmation independently", async (t) => {
  const tmp = await mkdtemp(join(tmpdir(), "openchatx-tunnel-confirm-"))
  const originalStateDir = MCP_CONFIG.stateDir
  MCP_CONFIG.stateDir = tmp
  const app = express()
  app.use(express.json())
  const router = express.Router()
  registerRecoveryRoutes(router)
  app.use(router)
  const server = createServer(app)
  t.after(async () => {
    await new Promise<void>((resolve) => server.close(() => resolve()))
    MCP_CONFIG.stateDir = originalStateDir
    await rm(tmp, { recursive: true, force: true })
  })
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve))
  const address = server.address()
  assert.ok(address && typeof address === "object")
  const url = `http://127.0.0.1:${address.port}/api/recovery/state`
  const patch = async (value: unknown) => {
    const response = await fetch(url, {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ desktop: { confirmTunnelRestart: value } }),
    })
    assert.equal(response.status, 200)
  }
  assert.equal((await loadOperationalState()).desktop.confirmTunnelRestart, true)
  await patch(false)
  const saved = await loadOperationalState()
  assert.equal(saved.desktop.confirmTunnelRestart, false)
  assert.equal(saved.notifications.tunnelDisconnected, true)
  assert.equal(saved.desktop.closeToTray, true)
  await patch("true")
  assert.equal((await loadOperationalState()).desktop.confirmTunnelRestart, false)
  await patch(true)
  assert.equal((await loadOperationalState()).desktop.confirmTunnelRestart, true)
})

test("operational state preserves legacy full access trust mode during migration", () => {
  const state = migrateOperationalState({
    schemaVersion: 2,
    trustMode: { enabled: true, enabledAt: "2026-10-03T00:00:00.000Z" },
  })
  assert.equal(state.schemaVersion, 4)
  assert.equal(state.accessMode, "full-access")
})

test("operational state migrates disabled legacy trust mode to low-risk", () => {
  const state = migrateOperationalState({
    schemaVersion: 2,
    trustMode: { enabled: false },
  })
  assert.equal(state.accessMode, "allow-low-risk")
})

test("operational state preserves v3 access mode while adding tool-risk defaults", () => {
  const state = migrateOperationalState({
    schemaVersion: 3,
    accessMode: "full-access",
    dangerousActions: {},
    capabilityPermissions: {},
  })
  assert.equal(state.schemaVersion, 4)
  assert.equal(state.accessMode, "full-access")
  assert.deepEqual(state.toolRiskOverrides, {})
})

test("operational state rejects a newer unsupported schema", () => {
  assert.throws(() => migrateOperationalState({ schemaVersion: 99 }), /newer than supported/u)
})

test("diagnostic redaction removes structured and text secrets", () => {
  const redacted = redactSecrets({
    api_key: "sk-secret-value-123456789",
    nested: { authorization: "Bearer abc.def.ghi", normal: "keep" },
  })
  assert.deepEqual(redacted, {
    api_key: "[REDACTED]",
    nested: { authorization: "[REDACTED]", normal: "keep" },
  })
  assert.equal(redactText("Authorization: Bearer abc.def.ghi"), "Authorization: Bearer [REDACTED]")
})

test("macOS updater keeps the old app until post-update health succeeds and rolls back on failure", () => {
  const script = buildMacOSUpdaterScript()
  assert.match(script, /OPENCHATX_UPDATE_HEALTH_URL/u)
  assert.match(script, /curl -fsS --max-time 1/u)
  assert.match(script, /new app did not become healthy/iu)
  assert.match(script, /mv "\$BACKUP_APP" "\$TARGET_APP"/u)
  assert.match(script, /open "\$TARGET_APP"/u)
})

test("operational state concurrent updates serialize without lost writes", async () => {
  const tmp = await mkdtemp(join(tmpdir(), "openchatx-state-"))
  const originalStateDir = MCP_CONFIG.stateDir
  MCP_CONFIG.stateDir = tmp
  try {
    const updates = Array.from({ length: 20 }, (_, i) =>
      updateOperationalState((state) => {
        state.capabilityPermissions[`concurrent-${i}`] = { tool: "allow" }
        return state
      })
    )
    await Promise.all(updates)
    const finalState = await loadOperationalState()
    for (let i = 0; i < 20; i++) {
      assert.equal(finalState.capabilityPermissions[`concurrent-${i}`]?.tool, "allow")
    }
  } finally {
    MCP_CONFIG.stateDir = originalStateDir
  }
})
