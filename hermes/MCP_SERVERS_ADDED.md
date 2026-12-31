# MCP Servers Setup - December 31, 2026

## Added MCP Servers

### 1. Tailscale MCP (`tailscale-blade-mcp`)
- **Purpose**: Network monitoring and management
- **Tools**: 19 tools for device inventory, ACL review, key expiry auditing, network diagnostics
- **Security**: Dual-gated writes (env + confirm), audit logging
- **Status**: ✅ Running (PID 2446729/2446750)
- **Credentials**: `TAILSCALE_API_KEY` in `~/.secrets.env` and `~/.hermes/.env`

### 2. Docker MCP (`mcp-server-docker`)
- **Purpose**: Container management via Docker SDK
- **Tools**: List, start, stop, logs, volumes, compose operations
- **Status**: ✅ Running (PID 2446754/2446771)
- **Credentials**: None needed (uses Docker socket)

## Configuration

Both servers are configured in `~/Projects/batesste-homesetup/hermes/mcp.yaml` and deployed via `./deploy.sh`.

## Deployment Notes

**Important**: `deploy.sh` restarts the gateway, which kills active ACP connections. Options:
- Run from a separate terminal/SSH session
- Use `--no-restart` flag and restart manually later
- Accept the connection drop and reconnect after

## Verification

```bash
# Check MCP servers are running
hermes mcp list

# Check processes
ps aux | grep -E "(tailscale-blade|mcp-server-docker)" | grep -v grep

# Test Docker MCP
hermes -z "List all running Docker containers"

# Test Tailscale MCP (after gateway restart)
hermes -z "Show me all devices on my tailnet"
```

## Troubleshooting

If Tailscale MCP fails:
1. Verify API key: `grep TAILSCALE_API_KEY ~/.hermes/.env`
2. Check key validity at https://login.tailscale.com/admin/settings/keys
3. Restart gateway: `systemctl --user restart hermes-gateway` (from external shell)

If Docker MCP fails:
1. Verify Docker socket: `docker ps`
2. Check user is in docker group: `groups | grep docker`