# omarchy-parallax

Cursor-driven parallax and multi-layer depth backgrounds for [Omarchy](https://omarchy.org/) on Hyprland. `omarchy-parallax` ships a drop-in background service plugin (`daveplatt71.parallax-background`), the `lunar-ultrawide` theme featuring the 3-layer `Apollo Earthrise` WebP depth scene, and the `omarchy-make-parallax-theme` authoring skill for building your own multi-layer wallpapers.

## Showcase (`lunar-ultrawide`)

![Apollo Earthrise (5120x1440, 3-layer parallax)](themes/lunar-ultrawide/backgrounds/1-apollo-earthrise.webp)

**`1-apollo-earthrise.webp`** (`5120×1440`) — 3-layer WebP depth scene (`earth-stars.webp` at `0.15x`, `earth-planet.webp` at `0.45x`, `earth-surface.webp` at `1.0x`). Add your own multi-layer scenes with the bundled [`omarchy-make-parallax-theme`](skills/omarchy-make-parallax-theme/SKILL.md) skill.

## How It Works

```mermaid
flowchart LR
    Sock["Hyprland .socket.sock"] -->|"persistent python3 stdlib helper (0 forks/tick)"| Poller["Adaptive Backoff<br/>90ms -> 250ms -> 400ms"]
    Fallback["hyprctl cursorpos (fallback)"] -.->|"if socket unavailable"| Poller
    Monitors["Hyprland.monitors"] -->|"logical bounds, scale, transform"| Norm["Normalized Cursor (-1..+1)"]
    Poller -->|"emit on change only"| Norm
    Norm --> Check{"Sidecar<br/>layers/*.layers.json?"}
    Check -->|"no"| Single["Single-Image Cover Pan"]
    Check -->|"yes (1..8 layers)"| Stack["Multi-Layer Depth Stack<br/>fill cover + bottom bleed"]
```

- **Zero-fork-per-tick cursor tracking**: A single persistent Python stdlib helper reads `cursorpos` directly over Hyprland's UNIX `.socket.sock`, emits coordinates only when they change, and backs off automatically when idle (`90ms -> 250ms -> 400ms`) with zero `journald` socket-error noise and automatic `hyprctl cursorpos` fallback.
- **Reactive multi-monitor bounds**: Computes logical workspace bounds directly from `Hyprland.monitors`, handling fractional scaling, negative coordinates, and rotated displays without polling `hyprctl monitors`.
- **Single-image pan & `.layers.json` depth stacks**: Standard wallpapers pan smoothly; wallpapers with a matching `backgrounds/layers/<stem>.layers.json` render up to 8 independent depth layers (`fill` viewport cover + `bottom`-anchored foreground strips with dynamic `bottomBleed = ceil(parallaxMaxY * |factor|) + 2`).
- **Performance & ergonomics**: Uses GPU transform-only movement, clamps each layer `Image`'s `sourceSize` to screen dimensions, clears the base wallpaper decode once layers are ready (preventing double VRAM use and switch flash), pauses cleanly on `Style.reduceMotion` (`omarchy toggle animations`) or suspend, preserves lock-screen `stillCacheEntry` / `stillPending` cache sharing, and validates sidecars strictly (`<= 64 KiB`, `<= 8` layers, safe ASCII relative paths, clamped factors/dimensions).

## Repository Layout

```text
omarchy-parallax/
├── LICENSE
├── README.md
├── plugins/
│   └── daveplatt71.parallax-background/  # Custom Omarchy background service plugin
├── themes/
│   └── lunar-ultrawide/                 # Apollo layered WebP theme + backgrounds/layers/
├── skills/
│   └── omarchy-make-parallax-theme/     # Authoring & verification skill
├── hooks/
│   └── post-boot.d/
│       └── 50-parallax-restore          # Post-boot hook to restore parallax after owed handoff
└── scripts/
    ├── link.sh                          # Idempotent symlink installer (state backups on --force)
    ├── unlink.sh                        # Disables plugin (restoring stock background) and removes symlinks
    ├── check.sh                         # Manifest, sidecar, image, metadata, theme, and hook validator
    └── test-post-boot.sh                # Mocked unit tests for hooks/post-boot.d/50-parallax-restore
```

## Installation

> **Note:** Because this repository bundles a plugin, theme, and skill in separate subdirectories, `omarchy plugin add <url>` and `omarchy theme install <url>` do not work directly against the repository root. Clone the repository and use `./scripts/link.sh` instead.

1. Clone the repository and link the plugin, theme, skill, and `post-boot.d` hook into your Omarchy directories:

   ```bash
   git clone https://github.com/daveplatt71/omarchy-parallax.git ~/Work/omarchy-parallax
   cd ~/Work/omarchy-parallax
   ./scripts/link.sh
   ```

   *(Passing `--force` replaces conflicting paths after moving non-symlink targets into `${XDG_STATE_HOME:-$HOME/.local/state}/omarchy-parallax/backups/<timestamp>/<kind>/<basename>` so backups never shadow active plugins or pollute theme/skill pickers.)*

   Linking `hooks/post-boot.d/50-parallax-restore` to `~/.config/omarchy/hooks/post-boot.d/50-parallax-restore` keeps parallax active across reboots without any background daemon: on boot, `owed.service` hands off from the intro wallpaper to the shell background and can re-enable stock `omarchy.background`, clobbering `daveplatt71.parallax-background`. During `omarchy-hook post-boot`, `50-parallax-restore` waits for `omarchy-shell` and `owe status` to settle (up to `OMARCHY_PARALLAX_WAIT_TIMEOUT`, default `30s`), skips if a non-still `owe` wallpaper (video/GIF) is active or if `omarchy-shell background getParallax` already responds (`true` or manually paused `false`), and otherwise re-enables `daveplatt71.parallax-background` and verifies `getParallax` responds.

2. Rescan plugins and enable `daveplatt71.parallax-background`:

   ```bash
   omarchy-shell shell rescanPlugins
   omarchy plugin enable daveplatt71.parallax-background
   ```

   Because `manifest.json` declares `"clonedFrom": "omarchy.background"`, Omarchy automatically disables the stock `omarchy.background` plugin and records `cloneSourceRestores` in `~/.config/omarchy/shell.json` without manual JSON editing.

3. Apply the theme:

   ```bash
   omarchy theme set "Lunar Ultrawide"
   ```

## Runtime Controls

Toggle parallax at runtime without editing QML:

```bash
omarchy-shell background setParallax toggle
omarchy-shell background setParallax false
omarchy-shell background setParallax true
omarchy-shell background getParallax
```

## Uninstallation

> **Warning:** Do **not** delete your cloned repository or remove symlinks manually before disabling the plugin. Leaving `"omarchy.background"` in `disabledPlugins` with a broken plugin symlink leaves you without a desktop background service.

Run the uninstaller from the repository before deleting the clone:

```bash
./scripts/unlink.sh
```

`unlink.sh` verifies this repository owns the plugin symlink, disables `daveplatt71.parallax-background` via `omarchy plugin disable` (automatically restoring `omarchy.background`), removes only symlinks that resolve into this repository (plugin, theme, skill, and `~/.config/omarchy/hooks/post-boot.d/50-parallax-restore`), triggers a plugin rescan, and reminds you to switch themes if `lunar-ultrawide` was active.

## Sidecar Format (`backgrounds/layers/<stem>.layers.json`)

For a wallpaper at `backgrounds/1-apollo-earthrise.webp`, place its sidecar at `backgrounds/layers/1-apollo-earthrise.layers.json`:

```json
{
  "layers": [
    { "file": "earth-stars.webp", "geometry": "fill", "factor": 0.15, "naturalW": 4096, "naturalH": 1152 },
    { "file": "earth-planet.webp", "geometry": "fill", "factor": 0.45, "naturalW": 3834, "naturalH": 1078 },
    { "file": "earth-surface.webp", "geometry": "bottom", "factor": 1.0, "naturalW": 4600, "naturalH": 624 }
  ]
}
```

- `file`: Relative ASCII image path (`<= 256` chars) inside the sidecar directory (`png`, `jpg`, `jpeg`, `webp`; no leading `/`, `~`, or `..`).
- `geometry`: `"fill"` (viewport cover) or `"bottom"` (bottom-anchored foreground strip).
- `factor`: Parallax multiplier clamped to `[-2.0, 2.0]` (max 8 layers per sidecar).
- `naturalW`, `naturalH`: Native pixel dimensions (`1..16384`) used for aspect ratio and decode-size clamping.

Keep top-level `backgrounds/` strictly image-only; `omarchy agent look theme` rejects `.layers.json` files placed directly beside wallpapers.

## Authoring New Themes

Linking the repository installs the `omarchy-make-parallax-theme` skill at `~/.agents/skills/omarchy-make-parallax-theme`, covering alpha-preserved WebP layer prep, EXIF/XMP metadata stripping, sidecar safety limits, and screenshot verification across 16:9 and ultrawide displays. See [SKILL.md](skills/omarchy-make-parallax-theme/SKILL.md) for the full guide.

## Validation & Local Development

Run the full repository validation suite before committing:

```bash
./scripts/check.sh
```

`check.sh` validates shell script and `hooks/post-boot.d/*` syntax (plus the executable bit on `50-parallax-restore`), `omarchy plugin validate`, image-only `backgrounds/` directories, sidecar bounds/stem matches/dimensions, unstripped EXIF/XMP/IPTC metadata, orphan layer assets, `omarchy agent look theme` across every theme under `themes/`, and the mocked boot-hook suite in `./scripts/test-post-boot.sh`.

To run the post-boot hook tests or check the live hook without waiting for a boot settle loop:

```bash
./scripts/test-post-boot.sh
./hooks/post-boot.d/50-parallax-restore --once
```

When iterating on QML in a running shell, Qt's component cache can hold onto an unchanged `Background.qml` path; moving the entry point into a versioned subfolder (for example `v4/Background.qml`) and updating `entryPoints.service` in `manifest.json` forces a clean reload (flatten back before committing).

## Credits & License

- **Code & scripts**: Licensed under the [MIT License](LICENSE). `plugins/daveplatt71.parallax-background/Background.qml` is derived from Omarchy's built-in `omarchy.background` plugin (MIT License, Copyright (c) David Heinemeier Hansson).
- **Theme imagery (`themes/lunar-ultrawide`)**: Adapted from NASA Goddard Space Flight Center (`GSFC_20171208_Archive_e001386`, Blue Marble 2012), NASA Johnson Space Center (`jsc2004e52775`, Apollo 17 Taurus-Littrow panorama), and NASA SVS Deep Star Maps 2020 ([svs.gsfc.nasa.gov/4851](https://svs.gsfc.nasa.gov/4851); credit: NASA/Goddard Space Flight Center Scientific Visualization Studio; Gaia DR2: ESA/Gaia/DPAC). These visual assets are not covered by the MIT code license.
