# Astryx dashboard example

A small React interface using Meta's Astryx Button and neutral theme. Its counter is local UI state; it does not read LinkC data or call native APIs.

The `web/` directory is the prebuilt bundle. To try it, copy this folder to `~/Library/Application Support/linkC/mods/astryx-dashboard` or a project's `.linkc/mods/astryx-dashboard`, then enable it in LinkC. Repo mods must be trusted when prompted. Select the `astryx-dashboard` tab.

To change the interface, use Node and npm on the author's machine:

```sh
cd mods-examples/astryx-dashboard
npm ci
npm run build
```

Vite builds relative asset URLs into `web/`; distribute the generated directory with `mod.json` and `index.ts`. LinkC does not run npm or load the source in `src/`. Rebuilding a repo mod changes its trust hash and requires trust again. The bundle contains React, Astryx, CSS and fonts, so it needs no network access. See [the mod guide](../../docs/mods.md#web-tabs) for the security and lifecycle rules.
