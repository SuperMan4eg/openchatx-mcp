import { MCP_CONFIG } from "../config.js"
import type { ExternalMcpRegistry } from "../external-mcp/registry.js"
import type { SubagentRuntime } from "../subagents/runtime.js"
import type { ToolboxRegistry } from "../toolbox/registry.js"

export type CapabilityHealthStatus =
  | "healthy"
  | "starting"
  | "auth_required"
  | "degraded"
  | "unavailable"
  | "disabled"

export interface CapabilityHealthComponent {
  id: string
  kind: "runtime" | "tunnel" | "mcp" | "toolbox" | "provider"
  name: string
  status: CapabilityHealthStatus
  detail?: string
}

export interface CapabilityHealthSnapshot {
  status: "healthy" | "degraded"
  checkedAt: string
  components: CapabilityHealthComponent[]
}

const TUNNEL_STARTUP_GRACE_MS = 15_000

export class CapabilityHealthService {
  private readonly startedAt = Date.now()

  constructor(
    private readonly externalMcp?: ExternalMcpRegistry,
    private readonly toolboxes?: ToolboxRegistry,
    private readonly subagents?: SubagentRuntime
  ) {}

  async snapshot(): Promise<CapabilityHealthSnapshot> {
    const components: CapabilityHealthComponent[] = [
      {
        id: "openchatx",
        kind: "runtime",
        name: "OpenChatX Runtime",
        status: "healthy",
      },
      await tunnelHealth(Date.now() - this.startedAt < TUNNEL_STARTUP_GRACE_MS),
      ...this.mcpComponents(),
      ...this.toolboxComponents(),
      ...this.providerComponents(),
    ]
    return {
      status: components.some((component) => component.status === "unavailable")
        ? "degraded"
        : "healthy",
      checkedAt: new Date().toISOString(),
      components,
    }
  }

  private mcpComponents(): CapabilityHealthComponent[] {
    const authStates = this.externalMcp?.authorization?.() ?? {}
    return (
      this.externalMcp?.capabilities().map((capability) => {
        const auth = authStates[capability.id]
        let status: CapabilityHealthStatus = "unavailable"
        let detail = "Configured but unavailable"
        if (auth?.status === "auth_required" || auth?.status === "error") {
          // An account action is needed, not an OpenChatX runtime failure.
          status = "auth_required"
          detail =
            auth.status === "error"
              ? "Authorization failed. Retry connection."
              : "Authentication required"
        } else if (capability.available) {
          status = "healthy"
          detail = `${capability.toolCount} tools available`
        } else if (auth?.status === "authorizing") {
          status = "starting"
          detail = "Completing authorization"
        }
        return {
          id: `mcp:${capability.id}`,
          kind: "mcp" as const,
          name: capability.name,
          status,
          detail,
        }
      }) ?? []
    )
  }

  private toolboxComponents(): CapabilityHealthComponent[] {
    return (
      this.toolboxes?.snapshots().map((toolbox) => {
        const errors = [...toolbox.tools, ...toolbox.skills].filter((item) => item.error)
        let status: CapabilityHealthStatus = "healthy"
        if (!toolbox.enabled) status = "disabled"
        else if (errors.length > 0) status = "degraded"
        return {
          id: `toolbox:${toolbox.id}`,
          kind: "toolbox" as const,
          name: toolbox.name,
          status,
          detail:
            errors.length > 0
              ? `${errors.length} item${errors.length === 1 ? "" : "s"} failed to load`
              : `${toolbox.tools.filter((item) => item.enabled).length} tools, ${toolbox.skills.filter((item) => item.enabled).length} skills`,
        }
      }) ?? []
    )
  }

  private providerComponents(): CapabilityHealthComponent[] {
    return (
      this.subagents?.providerSummaries().map((provider) => ({
        id: `provider:${provider.id}`,
        kind: "provider" as const,
        name: provider.id,
        status: provider.enabled ? ("healthy" as const) : ("disabled" as const),
        detail: provider.enabled
          ? `${provider.profileCount} enabled model profile${provider.profileCount === 1 ? "" : "s"}`
          : "Provider disabled",
      })) ?? []
    )
  }
}

async function tunnelHealth(starting: boolean): Promise<CapabilityHealthComponent> {
  const controller = new AbortController()
  const timeout = setTimeout(() => controller.abort(), 1500)
  try {
    const response = await fetch(
      `http://127.0.0.1:${MCP_CONFIG.tunnel.healthPort}/health?details=true`,
      { signal: controller.signal }
    )
    const payload = response.ok ? await response.json().catch(() => undefined) : undefined
    controller.signal.throwIfAborted()
    const operational = isTunnelOperational(payload)
    return {
      id: "tunnel",
      kind: "tunnel",
      name: "OpenAI Secure MCP Tunnel",
      status: tunnelHealthStatus(operational, starting),
      ...tunnelHealthDetail(operational, starting, response.status, response.ok, payload),
    }
  } catch {
    return {
      id: "tunnel",
      kind: "tunnel",
      name: "OpenAI Secure MCP Tunnel",
      status: starting ? "starting" : "unavailable",
      ...(starting
        ? {}
        : {
            detail: controller.signal.aborted
              ? "Tunnel health endpoint timed out"
              : "Tunnel health endpoint unreachable",
          }),
    }
  } finally {
    clearTimeout(timeout)
  }
}

export function tunnelHealthStatus(
  operational: boolean,
  starting: boolean
): "healthy" | "starting" | "unavailable" {
  if (operational) return "healthy"
  if (starting) return "starting"
  return "unavailable"
}

export function tunnelHealthDetail(
  operational: boolean,
  starting: boolean,
  status: number,
  responseOk: boolean,
  payload?: unknown
): Pick<CapabilityHealthComponent, "detail"> {
  const health = asRecord(payload)
  const components = asRecord(health?.components)
  const controlPlane = asRecord(components?.["control-plane"])
  const polling = asRecord(controlPlane?.details)
  if (operational) {
    const observations = [`profile ${MCP_CONFIG.tunnel.profile}`, "control plane connected"]
    if (tunnelMcpObservation(payload) === "unobserved") observations.push("MCP probe unobserved")
    if (asRecord(components?.mcp)?.status === "degraded") {
      observations.push("MCP observation degraded")
    }
    if (asRecord(components?.["response-delivery"])?.status === "degraded") {
      observations.push("Response delivery degraded")
    }
    if (asRecord(components?.queue)?.state === "backpressured") {
      observations.push("Local command queue backpressured")
    }
    return { detail: observations.join(" · ") }
  }
  if (starting) return {}
  if (!responseOk) return { detail: `Tunnel health endpoint HTTP ${status}` }
  if (!health || typeof health.live !== "boolean") {
    return { detail: "Tunnel health response unavailable or invalid" }
  }
  if (!health.live) return { detail: "Tunnel client is not live" }
  if (controlPlane?.status === "unknown" || !controlPlane) {
    return { detail: "Control-plane connection not yet observed" }
  }
  const failure = tunnelPollFailure(
    polling?.http_status,
    polling?.failure_category ?? controlPlane.reason_code
  )
  return { detail: controlPlane.state === "backoff" ? `${failure} · retry pending` : failure }
}

function tunnelPollFailure(httpStatus: unknown, category: unknown): string {
  if (
    typeof httpStatus === "number" &&
    Number.isInteger(httpStatus) &&
    httpStatus >= 400 &&
    httpStatus <= 599
  ) {
    return `Control-plane HTTP ${httpStatus}`
  }
  if (category === "timeout") return "Control-plane poll timed out"
  if (category === "network_error") return "Control-plane network error"
  return "Tunnel control plane is not connected"
}

export function tunnelMcpObservation(value: unknown): "observed" | "unobserved" {
  const health = asRecord(value)
  const components = health ? asRecord(health.components) : undefined
  const mcp = components ? asRecord(components.mcp) : undefined
  if (!mcp || mcp.state === "not_observed" || mcp.status === "unknown") return "unobserved"
  return "observed"
}

export function isTunnelOperational(value: unknown): boolean {
  const health = asRecord(value)
  if (health?.live !== true) return false
  const components = asRecord(health.components)
  const controlPlane = components ? asRecord(components["control-plane"]) : undefined
  return controlPlane?.status === "ok"
}

function asRecord(value: unknown): Record<string, unknown> | undefined {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return undefined
  return Object.fromEntries(Object.entries(value))
}
