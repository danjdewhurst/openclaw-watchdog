# openclaw-watchdog

AI-powered self-healing for [OpenClaw](https://openclaw.ai). A cron-based watchdog that monitors your OpenClaw gateway and automatically invokes an AI coding agent to diagnose and fix issues when things go wrong.

## How it works

```
cron (every 5 min)
  → watchdog.sh runs health checks
    → all pass? exit quietly
    → something wrong?
      → notify Discord (⚠️ triggered)
      → invoke AI agent with full system context
      → agent diagnoses and fixes the issue
      → notify Discord (✅ recovered or ❌ still down)
```

### Health checks

1. **Process** — is `openclaw-gateway` running?
2. **Port** — is the gateway port listening?
3. **CLI health** — does `openclaw health` report errors?
4. **Disk space** — is free space above threshold?
5. **Memory** — is available memory above threshold?

### AI agent

When a health check fails, the watchdog gathers full system context (processes, ports, systemd status, logs, disk, memory, dmesg) and pipes it to [Claude Code](https://docs.anthropic.com/en/docs/claude-code) in non-interactive mode (`claude -p`).

The agent diagnoses the root cause and fixes it — typically by restarting the systemd service, but it can handle more complex scenarios like cleaning up disk space or identifying memory hogs.

Any Claude Code-compatible model works. We use [MiniMax M2.5](https://www.minimax.io/) for free/low-cost operation.

## Setup

### Prerequisites

- Linux server running OpenClaw as a systemd user service
- [Claude Code](https://docs.anthropic.com/en/docs/claude-code) installed and configured
- `python3` and `curl` available
- (Optional) A Discord webhook URL for notifications

### Install

```bash
git clone https://github.com/danjdewhurst/openclaw-watchdog.git
cd openclaw-watchdog
cp watchdog.conf.example watchdog.conf
```

Edit `watchdog.conf` with your paths and Discord webhook URL.

### Test

```bash
chmod +x watchdog.sh
./watchdog.sh
```

You should see "All checks passed. OpenClaw is healthy."

### Add to cron

```bash
crontab -e
```

Add:

```
*/5 * * * * /path/to/openclaw-watchdog/watchdog.sh >> /path/to/logs/cron.log 2>&1
```

## Discord notifications

| Event | Colour | When |
|-------|--------|------|
| ⚠️ **Watchdog Triggered** | Orange | Health check failed, agent invoked |
| ✅ **OpenClaw Recovered** | Green | Agent fixed the issue |
| ❌ **OpenClaw Still Down** | Red | Agent couldn't fix it, manual intervention needed |

Create a webhook in your Discord server: **Server Settings → Integrations → Webhooks → New Webhook**. Paste the URL into `watchdog.conf`.

## Configuration

All configuration lives in `watchdog.conf`. See [`watchdog.conf.example`](watchdog.conf.example) for all available options.

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `OPENCLAW_BIN` | Yes | — | Path to the `openclaw` CLI |
| `CLAUDE_BIN` | Yes | — | Path to the `claude` CLI |
| `DISCORD_WEBHOOK` | No | — | Discord webhook URL |
| `OPENCLAW_PORT` | No | `18789` | Gateway port to check |
| `OPENCLAW_PROCESS` | No | `openclaw-gateway` | Process name to check |
| `OPENCLAW_SERVICE` | No | `openclaw-gateway.service` | Systemd service name |
| `LOGDIR` | No | `$HOME/technician/logs` | Log directory |
| `MIN_DISK_KB` | No | `1048576` (1GB) | Min free disk space |
| `MIN_MEMORY_MB` | No | `200` | Min available memory |

## Safety

- **Lockfile** prevents concurrent watchdog runs
- Agent is instructed to be conservative — restart over reconfigure
- Agent will not modify `openclaw.json` or delete session data
- All interventions are logged to `$LOGDIR`
- Old logs are automatically cleaned up after 30 days

## Licence

[MIT](LICENSE)
