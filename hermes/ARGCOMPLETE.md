# Hermes Shell Completion (argcomplete)

Hermes supports shell completion via argcomplete, wired up automatically by `deploy.sh`.

## Setup

The setup is automatic — `deploy.sh` runs `scripts/setup_argcomplete.sh` which:

1. Installs argcomplete into Hermes' Python environment
2. Creates a `sitecustomize.py` hook that activates completion only when you hit Tab
3. Adds the `PYTHON_ARGCOMPLETE_OK` marker to the hermes entrypoint script

## Requirements

For completion to work, your shell needs global argcomplete enabled:

```bash
# One-time setup (if not already done for ansible or other tools)
activate-global-python-argcomplete --user
```

This adds the argcomplete hook to your shell's startup. Most systems have it enabled already if you use ansible or other Python CLI tools.

## Testing

After setup, test completion:

```bash
hermes <TAB>
```

You should see available commands (chat, config, machines, etc.).

## How It Works

The `sitecustomize.py` hook patches `argparse.ArgumentParser.parse_args` to call `argcomplete.autocomplete()` when `_ARGCOMPLETE` is set in the environment (i.e., when you hit Tab). Zero overhead during normal runs.

## Maintenance

- **After `hermes update`**: The entrypoint script may be regenerated, so re-run `./deploy.sh` to re-apply the `PYTHON_ARGCOMPLETE_OK` marker
- **The sitecustomize.py hook**: Persists across hermes updates (lives in user site-packages)
- **Manual setup**: Run `./scripts/setup_argcomplete.sh` directly if needed

## Troubleshooting

### Completion doesn't work

1. Check global argcomplete is enabled:
   ```bash
   grep -r "argcomplete" ~/.bashrc ~/.bash_profile ~/.zshrc
   ```

2. Enable it if missing:
   ```bash
   activate-global-python-argcomplete --user
   # Restart your shell
   ```

3. Verify the marker is present:
   ```bash
   head -c 1024 "$(which hermes)" | grep PYTHON_ARGCOMPLETE_OK
   ```

4. Re-run setup:
   ```bash
   cd ~/Projects/batesste-homesetup/hermes
   ./scripts/setup_argcomplete.sh
   ```

### "No completions found"

Hermes uses argparse, which argcomplete supports natively. If completions don't appear:
- Check that argcomplete is installed: `hermes --version` should work
- Verify sitecustomize.py exists: `python3 -c "import sitecustomize"`
- Check for Python errors: `hermes config list 2>&1`

## Files

- `scripts/setup_argcomplete.sh` — Idempotent setup script
- `~/.local/lib/python3.14/site-packages/sitecustomize.py` — The completion hook
- `~/.hermes/hermes-agent/.hermes/bin/hermes` — Entrypoint script (gets the marker)

## Integration with deploy.sh

The setup runs automatically on every deploy. It's idempotent, so running it multiple times is safe. The script:
- Skips installation if argcomplete is already present
- Skips marker addition if already present
- Always ensures the sitecustomize.py hook exists