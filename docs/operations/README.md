# Operations

Day-2 stuff: how to use the stack from other machines, keep it healthy, back up state, log subscription costs, and fix things when they break.

| File | What it covers |
|---|---|
| [cross-machine-access.md](cross-machine-access.md) | Using earth's ollama and LiteLLM from jupiter / Mac mini via Tailscale. |
| [maintenance.md](maintenance.md) | Gaming toggle (stop/start `terrella-inference.target`), Open WebUI backup/restore, container updates, adding / removing / updating models. |
| [benchmarking.md](benchmarking.md) | Measuring local model throughput (tok/s, TTFT, VRAM) with the benchmark script. |
| [manual-billing.md](../../deploy/earth/manual-billing.md) | Logging Copilot / Claude Code monthly subscription costs into the Grafana dashboard. |
| [troubleshooting.md](troubleshooting.md) | Common failures and how to fix them — a service that won't start, WebUI unreachable, GPU not utilized, ollama not listening. |
| [release.md](release.md) | How releases ship to PyPI: Trusted Publishing pipeline, versioning policy, cutting a release. |
