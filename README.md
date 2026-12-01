# codex-node-template

Template repo for spinning up a new Codex VM that connects back to Mac via Tailscale + SSH reverse tunnel.

## Architecture

```
iPhone
  │
  ▼
Mac (istudymac) ── Tailscale ── Main relay
  │
  ├── ssh codex        → codex-cc
  ├── ssh llm          → llm-lab
  └── ssh <new-node>   → this VM
```

## Setup a new node

### 1. Create a Tailscale auth key
Go to https://login.tailscale.com/admin/settings/keys → Generate auth key (reusable, no expiry)

### 2. Create new Codex environment pointing to this repo

### 3. On Mac — open tunnel for the new VM
```bash
ssh -R 9443 -o 'ProxyCommand=codex tcp-tunnel --environment-id %n' -N agent@<environment-id>
```

### 4. On the new VM — run setup
```bash
bash setup-tailscale.sh <authkey>
```

### 5. On the new VM — open reverse tunnel back to Mac
```bash
T=~/.local/tailscale
ssh -o ProxyCommand="$T/tailscale --socket $T/state/tailscaled.sock nc %h %p" \
    istudy@100.99.179.28 -R 2222:localhost:22 -N
```
*(Replace `100.99.179.28` with your Mac's Tailscale IP)*

### 6. On Mac — add to ~/.ssh/config
```
Host <node-name>
  HostName localhost
  Port 2222
  User agent
```

Then: `ssh <node-name>`

## Files

- `setup-tailscale.sh` — full setup: downloads Tailscale, configures proxy bypass, registers to tailnet
