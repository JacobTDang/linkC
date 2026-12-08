# progress

A linkC mod that adds a **Progress** tab. It shows the latest thing an agent posted to it:

- `data.step` as text,
- `data.pct` (0 to 1) as a meter,
- the post's `image`, when it has one.

Before the first post it says "waiting for the agent's first post".

## Install

Copy this folder to the project that runs the agent:

```sh
mkdir -p <repo>/.linkc/mods
cp -R mods-examples/progress <repo>/.linkc/mods/
```

The tab shows only while that project is selected. linkC asks you to trust the mod the first time, and
again each time its code changes: it can add a tab and receive agent data.

To have it in every project, copy it to `~/Library/Application Support/linkC/mods/progress/` instead.
linkC does not ask about a user mod.

## What an agent posts

The agent calls the `linkc_mod_post` tool:

```json
{
  "mod": "progress",
  "data": { "step": "retest boo-louder", "pct": 0.4 },
  "image": "run/sheet-01.png"
}
```

`image` is optional: a PNG or JPEG, a path in the project or an absolute one, at most 8 MB. The mod must be
on, and the tool says why when it is not. To tell the agents about it, put the call in the repo's
`AGENTS.md`.

## Change it

Edit `index.ts` and save. linkC reloads the mod (a repo mod asks to be trusted again).

To check a change without linkC: `linkc mod check mods-examples/progress`.
