# Hermes Shell Completion

Hermes has built-in shell completion support. The setup script generates and caches the completion script for fast shell startup.

## Setup

The setup is automatic — `deploy.sh` runs `scripts/setup_completion.sh` which:

1. Generates the completion script using `hermes completion bash`
2. Caches it in `~/.hermes/cache/completion/hermes-completion.bash`
3. Adds sourcing to your `.bashrc`

The completion script is regenerated automatically when the hermes binary is updated.

## Requirements

- Bash shell (zsh and fish also supported via `hermes completion zsh/fish`)
- `.bashrc` is sourced on shell startup (standard for bash)

## Testing

After setup, restart your shell or run:

```bash
source ~/.bashrc
```

Then test completion:

```bash
hermes <TAB>
```

You should see available commands (chat, config, machines, etc.).

## How It Works

The completion script is generated once and cached. When you hit Tab:

1. Bash sources the cached completion script (instant)
2. The script uses `compgen` to provide completions (instant)
3. No need to run the full hermes command (fast!)

The 2-second cost of generating the script is paid once during setup, not on every Tab press.

## Maintenance

- **After `hermes update`**: The completion script is automatically regenerated on the next `./deploy.sh` run
- **Manual regeneration**: Run `./scripts/setup_completion.sh` directly if needed
- **Cache location**: `~/.hermes/cache/completion/hermes-completion.bash`

## Other Shells

For zsh or fish:

```bash
# Zsh
hermes completion zsh > ~/.zsh/completions/_hermes

# Fish
hermes completion fish > ~/.config/fish/completions/hermes.fish
```

## Troubleshooting

### Completion doesn't work

1. Check that `.bashrc` sources the completion script:
   ```bash
   grep "hermes-completion" ~/.bashrc
   ```

2. Verify the cache file exists:
   ```bash
   ls -lh ~/.hermes/cache/completion/hermes-completion.bash
   ```

3. Regenerate if needed:
   ```bash
   cd ~/Projects/batesste-homesetup/hermes
   ./scripts/setup_completion.sh
   ```

4. Restart your shell or source `.bashrc`:
   ```bash
   source ~/.bashrc
   ```

### Completion is slow

The completion script itself is fast (instant). If it's slow:

- Check that you're using the cached version, not regenerating on every Tab
- Verify the cache file exists and is readable
- Check for errors in `.bashrc` that might slow down shell startup

## Files

- `scripts/setup_completion.sh` — Setup script (idempotent)
- `~/.hermes/cache/completion/hermes-completion.bash` — Cached completion script
- `~/.bashrc` — Sources the completion script

## Integration with deploy.sh

The setup runs automatically on every deploy. It's idempotent, so running it multiple times is safe. The script:
- Regenerates the completion script if the hermes binary is newer
- Adds sourcing to `.bashrc` if not already present
- Never removes existing configuration