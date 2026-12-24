<img src="assets/icon.svg" width="64" height="64" alt="">

# shimmer

Put project Docker container tools on `PATH` inside their project directory, with fallback to host tools everywhere else.

## Requirements

- `/bin/bash` (Bash 3.2 or newer, Linux or macOS)
- `docker`

## Install

### User install (laptop, workstation, cloud VM)

```bash
curl -fsSL https://raw.githubusercontent.com/jotek7/shimmer/main/install.sh | sh
```

Or from a local checkout:

```bash
./install.sh
```

Add the shim directory (and `~/.local/bin` if needed) to your shell profile (`~/.bashrc` or `~/.zshrc`):

```bash
export PATH="${HOME}/.local/share/shimmer/shims:${PATH}"
```

You can also print that line at any time with `shimmer env`.

### System install (container image or Dockerfile)

```dockerfile
RUN curl -fsSL https://raw.githubusercontent.com/jotek7/shimmer/main/install.sh | PREFIX=/usr/local sh
ENV PATH="/home/${USER}/.local/share/shimmer/shims:${PATH}"
```

## Quick Start

1. Declare the allowlisted tools in your project `Dockerfile`:

```dockerfile
FROM node:20-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    postgresql-client \
    && rm -rf /var/lib/apt/lists/*

LABEL shimmer.tools="node npm npx psql"
```

2. Start the project container and register its shims:

```bash
shimmer up
```

3. Run project tools directly inside the project directory:

```bash
node -v        # runs inside the project container
psql --version # runs inside the project container
```

Outside the project directory, `node -v` falls back to the host `node`, and `psql` returns `command not found` unless installed on the host.

## Commands

| Command | Description |
| --- | --- |
| `shimmer up [path] [-C <dir>] [--tools "..."]` | Build the image (cached), start the container if needed, register tools, and rebuild shims. |
| `shimmer down [dir \| --all]` | Unregister the project, rebuild shims, and remove the container if `shimmer` created it. |
| `shimmer attach <container> [dir] [--tools "..."]` | Register an already-running container (for projects that use `docker compose` or a `Makefile`). |
| `shimmer ls` | List active projects, container status, and allowlisted tools. |
| `shimmer env` | Print the `export PATH=...` line for shell setup. |

### Path rules for `shimmer up`

- `shimmer up` — uses `./Dockerfile` with the current directory as the project root and build context.
- `shimmer up ./my-app` — uses `./my-app/Dockerfile` with `./my-app` as the project root and build context.
- `shimmer up docker/dev.Dockerfile` — uses `docker/dev.Dockerfile` with the current directory as the project root and build context. Pass `-C <dir>` to override the project root.

### Proxy CA

If `/usr/local/share/ca-certificates/proxy-ca.crt` exists (or the path in `SHIMMER_PROXY_CA`), `shimmer up` passes it to `docker build` as the BuildKit secret `proxy_ca`. If the file does not exist, `shimmer up` omits `--secret`.

To trust the proxy CA during image builds without affecting other hosts, add this step to your `Dockerfile`:

```dockerfile
RUN --mount=type=secret,id=proxy_ca,required=false \
    if [ -f /run/secrets/proxy_ca ]; then \
      cp /run/secrets/proxy_ca /usr/local/share/ca-certificates/proxy-ca.crt && update-ca-certificates; \
    fi
```

## How It Works

`shimmer` is one standalone Bash script that acts as both the CLI and the shim dispatcher:

- State lives in `${SHIMMER_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/shimmer}`.
- Active project metadata lives in `projects/` (one 3-line file per project root).
- Tool symlinks live in `shims/` and point directly to the `shimmer` executable.
- On every tool call:
  1. `shimmer` strips `shims/` from `PATH` to prevent recursion.
  2. If `$PWD` is inside an active project that allowlists the tool (longest root wins for nested projects), `shimmer` runs `exec docker exec ... <container> <tool> "$@"`.
  3. Otherwise, `shimmer` executes the matching tool on the remaining host `PATH` (or exits `127`).

## Tests

```bash
./tests/run.sh
```
