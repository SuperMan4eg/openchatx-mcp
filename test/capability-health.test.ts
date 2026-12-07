import assert from "node:assert/strict"
import test from "node:test"

import {
  CapabilityHealthService,
  isTunnelOperational,
  tunnelHealthDetail,
  tunnelHealthStatus,
  tunnelMcpObservation,
} from "../src/capabilities/health.js"

test("capability health reports runtime even without optional services", async () => {
  const health = new CapabilityHealthService()
  const snapshot = await health.snapshot()
  assert.ok(snapshot.components.some((component) => component.id === "openchatx"))
  assert.ok(snapshot.components.some((component) => component.id === "tunnel"))
  assert.ok(["healthy", "degraded"].includes(snapshot.status))
})

test("MCP health distinguishes available, sign-in required, authorizing, and unavailable", async () => {
  const health = new CapabilityHealthService({
    capabilities: () => [
      { id: "ready", name: "Ready", available: true, toolCount: 2 },
      { id: "login", name: "Login", available: true, toolCount: 1 },
      { id: "retry", name: "Retry", available: false, toolCount: 0 },
      { id: "pending", name: "Pending", available: false, toolCount: 0 },
      { id: "offline", name: "Offline", available: false, toolCount: 0 },
    ],
    authorization: () => ({
      ready: { status: "none" },
      login: { status: "auth_required" },
      retry: { status: "error" },
      pending: { status: "authorizing" },
      offline: { status: "none" },
    }),
  } as never)

  const components = (await health.snapshot()).components
  const mcp = Object.fromEntries(
    components.filter((item) => item.kind === "mcp").map((item) => [item.id, item])
  )
  assert.equal(mcp["mcp:ready"]?.status, "healthy")
  assert.equal(mcp["mcp:login"]?.status, "auth_required")
  assert.equal(mcp["mcp:login"]?.detail, "Authentication required")
  assert.equal(mcp["mcp:retry"]?.status, "auth_required")
  assert.equal(mcp["mcp:retry"]?.detail, "Authorization failed. Retry connection.")
  assert.equal(mcp["mcp:pending"]?.status, "starting")
  assert.equal(mcp["mcp:offline"]?.status, "unavailable")
})

test("tunnel health treats a connected control plane as operational even when readyz is degraded", () => {
  assert.equal(
    isTunnelOperational({
      live: true,
      ready: false,
      components: {
        "control-plane": { status: "ok", state: "polling" },
        oauth: { status: "degraded", reason_code: "discovery_failed" },
        mcp: { status: "unknown", state: "not_observed" },
      },
    }),
    true
  )
})

test("tunnel health distinguishes observed and unobserved MCP sub-probes", () => {
  assert.equal(
    tunnelMcpObservation({
      components: { mcp: { status: "unknown", state: "not_observed" } },
    }),
    "unobserved"
  )
  assert.equal(
    tunnelMcpObservation({
      components: { mcp: { status: "ok", state: "healthy" } },
    }),
    "observed"
  )
  assert.equal(tunnelMcpObservation({ components: {} }), "unobserved")
})

test("tunnel health rejects a live daemon without a connected control plane", () => {
  assert.equal(
    isTunnelOperational({
      live: true,
      components: {
        "control-plane": { status: "degraded", state: "failed" },
      },
    }),
    false
  )
})

test("tunnel startup grace reports starting instead of a false unavailable alert", () => {
  assert.equal(tunnelHealthStatus(false, true), "starting")
  assert.equal(tunnelHealthStatus(false, false), "unavailable")
  assert.equal(tunnelHealthStatus(true, true), "healthy")
})

test("tunnel detail distinguishes remote HTTP failures from local endpoint failures", () => {
  assert.deepEqual(tunnelHealthDetail(false, false, 503, false), {
    detail: "Tunnel health endpoint HTTP 503",
  })
  assert.deepEqual(
    tunnelHealthDetail(false, false, 200, true, {
      live: true,
      components: {
        "control-plane": {
          status: "degraded",
          state: "backoff",
          details: { http_status: 403, failure_category: "http_error" },
        },
      },
    }),
    { detail: "Control-plane HTTP 403 · retry pending" }
  )
})

test("tunnel detail reports poll timeouts and network errors without raw error data", () => {
  for (const [category, message] of [
    ["timeout", "Control-plane poll timed out"],
    ["network_error", "Control-plane network error"],
    ["unexpected", "Tunnel control plane is not connected"],
  ]) {
    assert.deepEqual(
      tunnelHealthDetail(false, false, 200, true, {
        live: true,
        components: {
          "control-plane": {
            status: "degraded",
            reason_code: category,
            details: { error: "secret data", http_status: "403" },
          },
        },
      }),
      { detail: message }
    )
  }
})

test("tunnel detail handles missing, invalid, and unobserved health data", () => {
  assert.deepEqual(tunnelHealthDetail(false, true, 503, false), {})
  assert.deepEqual(tunnelHealthDetail(false, false, 200, true, []), {
    detail: "Tunnel health response unavailable or invalid",
  })
  assert.deepEqual(tunnelHealthDetail(false, false, 200, true, { live: false }), {
    detail: "Tunnel client is not live",
  })
  assert.deepEqual(tunnelHealthDetail(false, false, 200, true, { live: true }), {
    detail: "Control-plane connection not yet observed",
  })
})

test("connected tunnel detail retains degraded observations and queue backpressure", () => {
  const payload = {
    live: true,
    components: {
      "control-plane": { status: "ok", state: "backpressured" },
      mcp: { status: "degraded" },
      "response-delivery": { status: "degraded" },
      queue: { state: "backpressured" },
    },
  }
  assert.equal(isTunnelOperational(payload), true)
  const { detail } = tunnelHealthDetail(true, false, 200, true, payload)
  assert.ok(detail?.includes("MCP observation degraded"))
  assert.ok(detail?.includes("Response delivery degraded"))
  assert.ok(detail?.includes("Local command queue backpressured"))
})

test("capability snapshot exposes control-plane HTTP errors from the health endpoint", async (t) => {
  const startedAt = Date.now()
  const now = t.mock.method(Date, "now", () => startedAt)
  const health = new CapabilityHealthService()
  now.mock.mockImplementation(() => startedAt + 20_000)
  t.mock.method(globalThis, "fetch", async () =>
    Response.json({
      live: true,
      ready: true,
      components: {
        "control-plane": {
          status: "degraded",
          state: "backoff",
          details: { http_status: 503 },
        },
      },
    })
  )
  const snapshot = await health.snapshot()
  const tunnel = snapshot.components.find((component) => component.id === "tunnel")
  assert.equal(tunnel?.status, "unavailable")
  assert.equal(tunnel?.detail, "Control-plane HTTP 503 · retry pending")
  assert.equal(snapshot.status, "degraded")
})

test("capability snapshot reports a local health endpoint failure without exposing raw errors", async (t) => {
  const startedAt = Date.now()
  const now = t.mock.method(Date, "now", () => startedAt)
  const health = new CapabilityHealthService()
  now.mock.mockImplementation(() => startedAt + 20_000)
  t.mock.method(globalThis, "fetch", async () => {
    throw new Error("private diagnostic detail")
  })
  const snapshot = await health.snapshot()
  const tunnel = snapshot.components.find((component) => component.id === "tunnel")
  assert.equal(tunnel?.status, "unavailable")
  assert.equal(tunnel?.detail, "Tunnel health endpoint unreachable")
})

test("capability snapshot distinguishes a local health timeout from a remote poll timeout", async (t) => {
  const startedAt = Date.now()
  const now = t.mock.method(Date, "now", () => startedAt)
  const health = new CapabilityHealthService()
  now.mock.mockImplementation(() => startedAt + 20_000)
  t.mock.method(
    globalThis,
    "fetch",
    async (_input: Parameters<typeof fetch>[0], options?: Parameters<typeof fetch>[1]) => {
      return await new Promise<Response>((_resolve, reject) => {
        options?.signal?.addEventListener("abort", () => reject(new Error("aborted")), {
          once: true,
        })
      })
    }
  )
  const snapshot = await health.snapshot()
  const tunnel = snapshot.components.find((component) => component.id === "tunnel")
  assert.equal(tunnel?.status, "unavailable")
  assert.equal(tunnel?.detail, "Tunnel health endpoint timed out")
})
