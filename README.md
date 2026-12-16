# Docker Game Development Toolkit

[![Build](https://github.com/kidthales/docker-game-development-toolkit/actions/workflows/build.yml/badge.svg)](https://github.com/kidthales/docker-game-development-toolkit/actions/workflows/build.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)
[![Platform](https://img.shields.io/badge/platform-linux%2Famd64%20%7C%20linux%2Farm64-lightgrey.svg)](https://github.com/kidthales/docker-game-development-toolkit)
[![Base](https://img.shields.io/badge/base-Ubuntu%2026.04%20LTS-E95420.svg)](https://ubuntu.com/)
[![Taskfile](https://img.shields.io/badge/task-go--task%20v3-00ADD8.svg)](https://taskfile.dev/)
[![GHCR](https://img.shields.io/badge/ghcr.io-kidthales%2Fgdtk-blue.svg)](https://github.com/kidthales/docker-game-development-toolkit/pkgs/container/gdtk)

A multi-platform container suite providing headless, curated asset-processing toolchains for 2D game development pipelines, build automations, and GitHub Actions CI workflows.

Built on **Ubuntu 26.04 LTS (Resolute Raccoon)** with native multi-architecture support for **`linux/amd64`** (x86_64) and **`linux/arm64`** (Apple Silicon / ARM64).

---

## Contained Tools & Bill of Materials (BOM)

| Tool | Version | CLI Binary | Tier | Purpose | Upstream License |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **[Tiled](https://github.com/mapeditor/tiled)** | 1.12.2 (`amd64` AppImage) / 1.12.1 (`arm64` apt) | `tiled` | Free (`gdtk`) | 2D tilemap export (JSON, Lua, CSV) via headless Xvfb (`xvfb-run -a`) | GPL-2.0-or-later |
| **[tile-extruder](https://github.com/sporadic-labs/tile-extruder)** | 2.1.1 | `tile-extruder` | Free (`gdtk`) | Extrudes tile borders to prevent texture bleeding & seams | MIT |
| **[yaml](https://github.com/eemeli/yaml)** | 2.9.1 | `yaml` | Free (`gdtk`) | Fast YAML-to-JSON and JSON-to-YAML formatting & parsing | Apache-2.0 |
| **[Aseprite](https://github.com/aseprite/aseprite)** | v1.3.18.6 | `aseprite`, `ase` | Non-Free (`gdtk-non-free`) | Headless sprite slicing, tags export, and sheet packing | EULA (Proprietary) |

> [!NOTE]
> - **Tiled multi-arch packaging**: `linux/amd64` uses the extracted upstream AppImage (`1.12.2`), while `linux/arm64` uses the Ubuntu 26.04 LTS `apt` package (`1.12.1`).
> - **Headless Xvfb & runtime isolation**: `tiled` invokes `xvfb-run -a` (`--auto-servernum`) with `HOME=/tmp` and `XDG_RUNTIME_DIR=/tmp/runtime-root` (falling back to a per-UID `0700` `/tmp/runtime-$(id -u)` directory when running non-root via `--user`), preventing display `:99` collisions during concurrent exports inside a container.
> - **Node.js runtime**: `tile-extruder` and `yaml` run on the bundled **Node.js 24 LTS** runtime (`node:24-bookworm-slim`).

---

## Licensing & Registry Distribution (Aseprite EULA Compliance)

> [!IMPORTANT]
> - **Public Registry Images (`ghcr.io/kidthales/gdtk`)**: Contains exclusively open-source tools with permissive or copyleft distribution licenses ([Tiled](https://github.com/mapeditor/tiled), [tile-extruder](https://github.com/sporadic-labs/tile-extruder), [yaml](https://github.com/eemeli/yaml)) and is published **Publicly** on GitHub Container Registry.
> - **Private / Local Non-Free Images (`gdtk-non-free`)**: [Aseprite](https://github.com/aseprite/aseprite) is governed by the [Aseprite EULA](https://github.com/aseprite/aseprite/blob/main/EULA.txt). While compiling Aseprite from source for personal or internal commercial studio use is fully permitted, redistributing compiled binaries to third parties is prohibited. Consequently, `gdtk-non-free` images hosted on GitHub Container Registry (`ghcr.io/kidthales/gdtk-non-free` and `ghcr.io/kidthales/aseprite`) are configured as **Private** packages.
> - **Local Build for External Users**: External developers can build `gdtk-non-free` locally in two simple steps using the instructions below. Compiling locally for personal use is 100% compliant with the Aseprite EULA.

---

## Real-World Integration Recipes

### 1. Direct CLI Usage

Export a Tiled map to JSON with resolved custom types:
```shell
docker run --rm -v "${PWD}:/workspace" ghcr.io/kidthales/gdtk:latest \
    tiled --export-map json --resolve-types-and-properties --embed-tilesets maps/level1.tmx maps/level1.json
```

Extrude tileset margins by 1px to eliminate camera scrolling seams:
```shell
docker run --rm -v "${PWD}:/workspace" ghcr.io/kidthales/gdtk:latest \
    tile-extruder --tileWidth 16 --tileHeight 16 --input tilesets/dungeon.png --output tilesets/dungeon_extruded.png
```

Convert a YAML game manifest to formatted JSON:
```shell
docker run --rm -v "${PWD}:/workspace" ghcr.io/kidthales/gdtk:latest \
    bash -c "cat config.yml | yaml --json --indent 2 --single > config.json"
```

Batch-export sprite frames and slices using local `gdtk-non-free`:
```shell
docker run --rm -v "${PWD}:/workspace" gdtk-non-free:latest \
    aseprite --batch sprites/player.aseprite --sheet output/player.png --data output/player.json
```

> [!TIP]
> **Host-UID volume permissions (Linux / macOS)**: Pass `--user "$(id -u):$(id -g)"` to `docker run` so generated files in your mounted `/workspace` volume are owned by your host user rather than `root`:
> ```shell
> docker run --rm --user "$(id -u):$(id -g)" -v "${PWD}:/workspace" ghcr.io/kidthales/gdtk:latest \
>     tiled --export-map json maps/level1.tmx maps/level1.json
> ```
> The image sets `HOME=/tmp` and automatically falls back to a per-UID `0700` `/tmp/runtime-$(id -u)` directory for `tiled` when running non-root.

---

### 2. Incremental Asset Pipeline with `go-task` (`Taskfile.yml`)

You can plug `ghcr.io/kidthales/gdtk` directly into your game repository's `Taskfile.yml` to automatically recompile maps and tilesets only when source files change:

```yaml
version: '3'

tasks:
  export:maps:
    desc: Export Tiled TMX maps to JSON using GDTK
    sources:
      - 'raw-assets/maps/*.tmx'
      - 'raw-assets/tilesets/*.tsx'
    generates:
      - 'game/assets/maps/*.json'
    cmds:
      - docker run --rm -v "{{.ROOT_DIR}}:/workspace" ghcr.io/kidthales/gdtk:latest
        tiled --export-map json --resolve-types-and-properties raw-assets/maps/level1.tmx game/assets/maps/level1.json

  extrude:tilesets:
    desc: Extrude tileset borders to prevent rendering seams
    sources:
      - 'raw-assets/tilesets/*.png'
    generates:
      - 'game/assets/tilesets/*_extruded.png'
    cmds:
      - docker run --rm -v "{{.ROOT_DIR}}:/workspace" ghcr.io/kidthales/gdtk:latest
        tile-extruder --tileWidth 16 --tileHeight 16 --input raw-assets/tilesets/terrain.png --output game/assets/tilesets/terrain_extruded.png
```

---

### 3. GitHub Actions CI/CD Pipeline

Run headless asset validation or automated map exports directly inside a containerized GitHub Actions job:

```yaml
name: Compile Game Assets

on:
  push:
    branches: [main]

jobs:
  build-assets:
    runs-on: ubuntu-latest
    container:
      image: ghcr.io/kidthales/gdtk:latest
    steps:
      - uses: actions/checkout@v7
      - name: Export Tiled Maps
        run: |
          tiled --export-map json raw-assets/maps/dungeon.tmx game/assets/maps/dungeon.json
      - name: Extrude Tilesets
        run: |
          tile-extruder --tileWidth 16 --tileHeight 16 --input raw-assets/tilesets/dungeon.png --output game/assets/tilesets/dungeon_extruded.png
```

---

## Local Development with `go-task`

This repository uses [`go-task`](https://taskfile.dev/) for cross-platform local automation across Windows, macOS, and Linux:

```shell
# Display available tasks
task

# Build free toolkit image (gdtk:latest)
task build

# Build non-free image with Aseprite (gdtk-non-free:latest)
task build -- gdtk-non-free

# Run unit tests and smoke tests against local images
task test

# Run unit tests only (no built Docker image required)
task test:unit

# Run static analysis suite (BuildKit check, Hadolint, Actionlint, ShellCheck, EditorConfig)
task lint

# Run Seldon local CI verification gates (agent leak audit, pwsh AST, task lint, unit tests)
pwsh ./scripts/ci-local.ps1

# Print resolved bake configuration
task print
```

### Configuration via `.env`

You can customize build variables by creating a `.env` file in the root directory:

```dotenv
IMAGES_PREFIX="kidthales/"
IMAGES_TAG="2026.10.0"
ASEPRITE_GIT_REF="v1.3.18.6"
PLATFORMS=["linux/amd64", "linux/arm64"]
```

> [!WARNING]
> Values assigned in `.env` must be wrapped in double quotes. This is a syntax requirement of the underlying `docker buildx bake -f .env` invocation.

---

## Building `gdtk-non-free` Locally (EULA Compliant)

To build the non-free image locally without downloading private images from GHCR:

1. Clone and compile the headless Aseprite base:
   ```shell
   git clone https://github.com/kidthales/docker-aseprite-headless.git
   cd docker-aseprite-headless
   task build
   ```
2. Build `gdtk-non-free` in this repository:
   ```shell
   cd ../docker-game-development-toolkit
   task build -- gdtk-non-free
   ```

---

## GHCR Tag Retention & Historical Release Backfill

### Historical Release Tag Backfill (`build.yml`)

If a historical release tag (such as `2026-10-03`) is missing from GHCR, republish its multi-arch manifest for `gdtk` and `gdtk-non-free` via the `Build` workflow's `workflow_dispatch` input `backfill-tag` without overwriting `:latest`:

```shell
gh workflow run build.yml -f backfill-tag=2026-10-03
```

> [!NOTE]
> `backfill-tag` builds with the current `HEAD` `Dockerfile` and `docker-bake.hcl` while injecting the pinned tool versions from the target tag. It is compatible with tags from `2026-06-18` onward that use Tiled `1.12+` AppImage asset names (`Tiled-${tiled_version}_Linux_x86_64.AppImage`; earlier `2025-11-11`–`2026-04-23` tags pinned `TILED_VERSION=1.11.2`, whose upstream releases used `Qt-5`/`Qt-6` AppImage filenames), and `gdtk-non-free` backfills require a matching `ghcr.io/kidthales/aseprite:<ASEPRITE_GIT_REF>-headless` image.

1. **Pinned tool resolution (`resolve-backfill`)**: The `lint` job fetches repository tags (`fetch-tags: true`), validates that `backfill-tag` is a valid release tag (rejecting `latest`, `sha-*`, and `pr-*` fail-closed), verifies `refs/tags/<tag>`, and extracts `TILED_VERSION`, `TILE_EXTRUDER_VERSION`, `YAML_VERSION`, and `ASEPRITE_GIT_REF` directly from `refs/tags/<tag>:docker-bake.hcl`.
2. **Isolated build & cache scope**: `build-gdtk` and `build-gdtk-non-free` inject those pinned tool versions, push per-arch candidates under `sha-<sha>-backfill-<tag>-<arch>`, and isolate `cache-to` under `gdtk-backfill-<arch>` / `gdtk-non-free-backfill-<arch>`.
3. **Non-clobbering `:latest` guard**: `merge-gdtk` and `merge-gdtk-non-free` publish only `:<backfill-tag>` (omitting `:latest` and failing closed if `BACKFILL_TAG=latest`).

### Dry-Run GHCR Cleanup Verification (`clean.yml`)

The `Clean` workflow (`.github/workflows/clean.yml`, scheduled daily at `04:20 UTC`) prunes only untagged manifests and ephemeral `sha-*` / `pr-*` tags (`delete-tags: '^(sha|pr)-.*$'`) older than `30 days` across `gdtk,gdtk-non-free`. Its `resolve-exclude-tags` step resolves all GitHub Release tags and Git tags (`fetch-tags: true`, `persist-credentials: false`), fails closed if tag resolution is empty, and passes `exclude-tags` with `validate: true`.

Verify cleanup behavior safely before any destructive run using `dry-run: true` (the `workflow_dispatch` default):

```shell
gh workflow run clean.yml -f dry-run=true
```

Inspect the **Prune Untagged & Ephemeral GHCR Images** step logs in the triggered run to confirm `exclude-tags` includes all protected release tags (`latest`, `YYYY.MM.PATCH`, and `YYYY-MM-DD`) and that only expected ephemeral `sha-*` / `pr-*` tags or untagged digests are listed for pruning.
