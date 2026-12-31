# Penpot

A design tool (Penpot) at `https://penpot.chill-town.de`, signed in through the identity provider (OIDC). Frontend, backend, exporter, MCP server and
Valkey run together on the amd64 node `k3s-agent-3` (`nodeSelector` on `kubernetes.io/hostname`); the database is a CloudNativePG cluster, assets
live in the object store, and a CronJob writes a dump set. The route on the `tunnel` listener carries the DNS record. Secret values live in
the store and are read through `ExternalSecret` objects.

MCP server: `penpot-mcp` (the server only). Paths `/mcp/stream` (MCP client, token as `Authorization: Bearer` header; the gateway rewrites it to `/mcp` and matches only a well-formed header) and `/mcp/ws` (Penpot plugin) on the route `penpot-lan`. agentgateway reaches the server on 4401 inside the cluster for its MCP routes. The OAuth paths of the backend have no route. In Penpot, connect with the toolbar entry 'Connect here'.
