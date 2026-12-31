# Homelan Machine Registry

Hermes can SSH to registered machines using `device="<label>"` in tools.

## Current Machines

| Label | Target | Status | Notes |
|-------|--------|--------|-------|
| local | local | ✅ | This machine (snoc-beelink) |
| snoc-strix | snoc-strix | ✅ | AMD Strix Halo Beelink NUC - primary inference host |
| snoc-shannon | batesste@snoc-shannon | ✅ | macOS machine on tailnet (Apple M2) |
| snoc-think | snoc-thinkstation | ❌ | ROCm/QEMU test box - currently offline |

## Usage

### In tools (delegate_task, terminal, etc.)

```python
# Run a command on snoc-strix
terminal(command="rocm-smi", device="snoc-strix")

# Check GPU status on snoc-strix
terminal(command="watch -n1 rocm-smi", device="snoc-strix", background=True)
```

### Management commands

```bash
# List all registered machines
hermes machines list

# Test SSH connectivity (refreshes hardware facts)
hermes machines test snoc-strix

# Test all machines
hermes machines test

# Update machine description
hermes machines describe snoc-strix "Primary inference host - lemonade, ROCm, Qwen4-35B"

# Disable agent access (keep registered but block tool use)
hermes machines deny snoc-strix

# Re-enable agent access
hermes machines allow snoc-strix

# Remove a machine
hermes machines remove snoc-strix
```

## Deployment

Machines are registered idempotently by `hermes/deploy.sh` via `scripts/register_machines.sh`.

To add a new machine:

1. Add it to the `MACHINES` array in `scripts/register_machines.sh`:
   ```bash
   "label|ssh-target|description"
   ```
   - **label**: Short name used in `device="<label>"` (must match `~/.ssh/config` entry)
   - **ssh-target**: SSH destination (short name if in `~/.ssh/config`, or `user@host:port`)
   - **description**: What the machine is for (agent reads this, max 200 chars)

2. Run `./deploy.sh` or `./scripts/register_machines.sh` directly

3. Test connectivity: `hermes machines test <label>`

## SSH Configuration

Machines use short names that match `~/.ssh/config` entries. This allows:
- SSH config to specify user, hostname, identity files
- Hermes to use the same SSH config for consistency
- Easy maintenance: update `~/.ssh/config`, not the machine registry

Example `~/.ssh/config` entry:
```
Host snoc-strix
    User batesste
    Hostname 10.0.0.70
    IdentityFile ~/.ssh/id_rsa
```

## Best Practices

### 1. Use short names, not FQDNs

✅ `snoc-strix` (matches `~/.ssh/config`)  
❌ `snoc-strix.fold-leaffish.ts.net` (bypasses SSH config)

### 2. Test after registration

```bash
hermes machines test <label>
```

This verifies:
- SSH connectivity
- Refreshes hardware facts (OS, CPU, memory, GPU)
- Catches auth issues early

### 3. Keep descriptions current

The agent reads descriptions to decide which machine to use. Update when:
- Role changes (e.g., machine repurposed)
- New capabilities added
- Hardware upgraded

```bash
hermes machines describe snoc-strix "Primary inference host - lemonade, ROCm, Qwen4-35B, 128GB RAM"
```

### 4. Use `deny` for temporary unavailability

If a machine is down for maintenance but should stay registered:
```bash
hermes machines deny snoc-strix
# ... maintenance ...
hermes machines allow snoc-strix
```

This prevents the agent from trying to use it without removing the registration.

### 5. Hardware facts are cached

`hermes machines test` refreshes hardware facts (OS, CPU, memory, GPU). The agent sees these when deciding which machine to use. Run after:
- Hardware changes
- OS upgrades
- First registration

### 6. Offline machines are normal

Not all machines are always online (laptops, test boxes). The agent will:
- Try to connect
- Fail gracefully if unreachable
- Move on to other machines

Don't remove offline machines; they'll come back online.

## Troubleshooting

### "Permission denied (publickey,password)"

SSH auth failed. Check:
1. `~/.ssh/config` has the correct entry
2. SSH key is loaded in ssh-agent: `ssh-add -l`
3. Key has no passphrase, or is loaded: `ssh-add ~/.ssh/id_rsa`
4. Remote machine accepts the key: `ssh -v <label>`

### "Connection timed out"

Machine is offline or unreachable. Check:
1. Machine is powered on
2. Tailscale is running: `tailscale status`
3. Network connectivity: `ping <hostname>`

### "Host key verification failed"

First-time SSH connection. Accept the host key:
```bash
ssh <label>
# Type "yes" when prompted
```

### Machine not showing hardware facts

Run `hermes machines test <label>` to refresh. If it fails, fix connectivity first.

## Integration with deploy.sh

The machine registry is part of the Hermes deployment. Every `./deploy.sh` run:
1. Checks if each machine in `scripts/register_machines.sh` exists
2. Adds missing machines (idempotent)
3. Never removes existing machines (manual `hermes machines remove` only)

This ensures:
- New machines added to the script are automatically registered
- Existing machines are not accidentally removed
- Registry stays in sync with the repo

## Future Enhancements

Potential improvements:
- Auto-discover machines from Tailscale (`tailscale status --json`)
- Health checks in `service_health.sh` (ping registered machines)
- Auto-remove machines that have been offline for N days
- Machine groups (e.g., `group:inference`, `group:test`)
