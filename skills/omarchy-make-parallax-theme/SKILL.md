---
name: omarchy-make-parallax-theme
description: >
  Make a new Omarchy theme with an optional layered/parallax background: normal theme skeleton, layered RGBA assets and a sidecar, a local background plugin or first-party driving service, verification, and cleanup. Use when asked to create a parallax theme, layered background, multi-depth wallpaper, or a background that shifts with the cursor. Triggers: parallax, layers, multi-layer background, layered wallpaper, parallax theme, earth/moon layered scene.
---

# Making an Omarchy Parallax Theme

This builds on `omarchy-make-theme`. The normal theme rules still apply:

- Theme folder: `~/.config/omarchy/themes/<slug>/`.
- `colors.toml` must keep every palette key and pass contrast checks.
- `backgrounds/` must be images-only: no `.layers.json`, no debug assets, no generated notes. Keep regular wallpapers named `1-<name>.webp` (or `.jpg`), at least 1920x1080.
- Validate with `omarchy agent look theme <theme-path>`; fix every listed warning/problem before applying.
- Do not run `omarchy theme set "<Name>"` unless the user has picked the wallpapers and approved the full apply.

## Recommended approach

1. Start from the ordinary theme workflow. Pick a mood, copy a stock `colors.toml` of the same mode, adjust it, and prepare 2-4 regular wallpapers exactly as `omarchy-make-theme` describes.
2. If the theme needs parallax, keep the layered image as an explicit exception. Use real imagery whenever possible; generated scenes should be used only when the user explicitly asks for them.
3. Build the layered assets:
   - Keep them inside the theme under `backgrounds/layers/`, not directly in `backgrounds/`.
   - Prefer WebP with alpha (`magick in.png -strip -quality 90 -define webp:method=6 -define webp:alpha-quality=95 out.webp`) or clean RGBA PNGs for foreground/midground cutouts; opaque JPEGs usually create a visible horizontal seam when layers shift at different rates.
   - Strip EXIF/XMP metadata (`-strip`) before publishing.
   - Record exact `naturalW` and `naturalH` in the sidecar so the plugin can compute cover sizing and clamp decode resolution.
4. Add a sidecar next to the layer images, e.g. `backgrounds/layers/<stem>.layers.json`, like:
   ```json
   {
     "layers": [
       { "file": "earth-stars.webp", "geometry": "fill", "factor": 0.15, "naturalW": 4096, "naturalH": 1152 },
       { "file": "earth-planet.webp", "geometry": "fill", "factor": 0.45, "naturalW": 3834, "naturalH": 1078 },
       { "file": "earth-surface.webp", "geometry": "bottom", "factor": 1.0, "naturalW": 4600, "naturalH": 624 }
     ]
   }
   ```
   Relative `file` values resolve strictly inside the sidecar directory.
5. Keep `backgrounds/` image-only. Do **not** put `<stem>.layers.json` there; `omarchy agent look theme` will validate every top-level `backgrounds/` file as an image and fail.

## Sidecar safety rules

The plugin treats sidecar JSON as untrusted input:
- Sidecars are capped at 64 KiB and at most 8 layers.
- `file` must be a relative image path (`png`, `jpg`, `jpeg`, `webp`) with no leading `/`, `~`, `..`, backslashes, or URL schemes.
- `geometry` is restricted to `"fill"` or `"bottom"`.
- `factor` is clamped to `[-2.0, 2.0]` and `naturalW`/`naturalH` to `[0, 16384]`.

## Plugin/service reality

Verify which background service the shell is actually driving before trusting local edits. A local clone may be inert if the shell drives the first-party `omarchy.background` instead.

When changing the plugin locally:
- Do not rely on a simple reload/symlink/`omarchy-shell background refresh` if Qt component caches hold the prior QML type.
- Move the entry point into a temporary subdirectory (e.g. `v4/Background.qml`) and update `entryPoints.service` in `manifest.json` while iterating, then flatten back to `Background.qml` for release.
- Toggle parallax at runtime with `omarchy-shell background setParallax toggle` (`true` / `false`).
- Disable or remove debug artifacts before finishing.

## QML/parallax requirements

- Use GPU transform-only movement; keep background clicks and double-click behavior intact.
- Respect `Style.reduceMotion` (`omarchy toggle animations`) and `root.suspended`, zeroing offsets when inactive.
- Keep `stillCacheEntry` / `stillPending` aligned with upstream `omarchy.background` (returning `null`/`false` while layered mode is active since the base image path is cleared).
- Use cover-fit math (`Math.max(panel.width * 1.10, panel.height * 1.10 * aspect)`) for `"fill"` layers so ultrawide art also covers 16:9 displays without top/bottom gaps, and derive `"bottom"` bleed from `Math.ceil(root.parallaxMaxY * Math.abs(factor)) + 2`.
- Constrain `sourceSize` on every layer `Image` (capped at `naturalW`/`naturalH`) with `cache: false` and clear `base.path` only once `panel.layeredActive && panel.layersReady` to avoid multi-X VRAM bloat without flashing transparent frames while layers decode.
- Gate visibility correctly: wrap the `Repeater` in an `Item { anchors.fill: parent; visible: panel.layeredActive && panel.layersReady }` and set `parallaxWrap.visible` to `!(panel.layeredActive && panel.layersReady)`.
- Compute monitor bounds reactively from `Hyprland.monitors.values` (with `lastIpcObject.transform` rotation and negative-coordinate handling) instead of polling `hyprctl monitors`.
- Query `cursorpos` from a persistent Python UNIX-socket helper `Process` over Hyprland's `.socket.sock` with adaptive idle backoff (`90ms` -> `250ms` -> `400ms`), keeping `hyprctl cursorpos` only as a fallback (avoid Quickshell `Socket`, which logs `QLocalSocket::PeerClosedError` on every Hyprland reply).
- Do not run `Process` + `StdioCollector` for sidecar loading; use Quickshell.Io `FileView` with `watchChanges: true` and `printErrors: false`.

## Verification loop

1. Run `omarchy plugin validate <plugin-path>` and `omarchy agent look theme <theme-path>` — fix every listed problem until `problems: none`.
2. Screenshot the workspace (`omarchy capture screenshot fullscreen save` or `grim /tmp/parallax-check.png`) and inspect seams at multiple aspect ratios (16:9 and ultrawide).
3. Validate sidecars with `jq . <sidecar.json>` and verify `naturalW`/`naturalH` match `magick identify`.
4. Confirm parallax can be toggled cleanly (`omarchy-shell background setParallax false`) and returns to rest.

## Cleanup before done

- Remove `console.warn(...)`, temporary debug UI, `.bak` files, and temporary versioned `vN/` subdirectories.
- Ensure `parallax: true` default is intact, `.layers.json` is not in top-level `backgrounds/`, and no metadata or personal paths remain.
