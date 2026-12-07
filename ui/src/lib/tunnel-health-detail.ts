export function localizeTunnelDetail(
  detail: string,
  t: (key: string, values?: Record<string, string | number>) => string
): string {
  return detail
    .split(" · ")
    .map((part) => {
      if (part === "profile openchatx") return t("status.profileOpenchatx")
      const endpointHttp = part.match(/^Tunnel health endpoint HTTP (\d{3})$/)
      if (endpointHttp?.[1]) return t("status.tunnel.endpointHttp", { status: endpointHttp[1] })
      const controlHttp = part.match(/^Control-plane HTTP (\d{3})$/)
      if (controlHttp?.[1]) return t("status.tunnel.controlHttp", { status: controlHttp[1] })
      const key = TUNNEL_DETAIL_KEYS[part]
      return Object.hasOwn(TUNNEL_DETAIL_KEYS, part) && key ? t(key) : part
    })
    .join(" · ")
}

const TUNNEL_DETAIL_KEYS: Record<string, string> = {
  "control plane connected": "status.tunnel.connected",
  "MCP probe unobserved": "status.tunnel.mcpUnobserved",
  "MCP observation degraded": "status.tunnel.mcpDegraded",
  "Response delivery degraded": "status.tunnel.deliveryDegraded",
  "Local command queue backpressured": "status.tunnel.queueBackpressured",
  "Tunnel health response unavailable or invalid": "status.tunnel.invalidHealth",
  "Tunnel client is not live": "status.tunnel.notLive",
  "Control-plane connection not yet observed": "status.tunnel.unobserved",
  "Control-plane poll timed out": "status.tunnel.pollTimeout",
  "Control-plane network error": "status.tunnel.networkError",
  "Tunnel control plane is not connected": "status.tunnel.notConnected",
  "retry pending": "status.tunnel.retryPending",
  "Tunnel health endpoint unreachable": "status.tunnel.endpointUnreachable",
  "Tunnel health endpoint timed out": "status.tunnel.endpointTimeout",
}
