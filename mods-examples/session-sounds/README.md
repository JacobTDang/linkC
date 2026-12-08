# session-sounds

A linkC mod that plays a macOS sound when a session waits for you ("Glass") and when an agent hits a
usage limit ("Basso").

## Install

Copy this folder to linkC's user mods folder:

```sh
cp -R mods-examples/session-sounds ~/Library/Application\ Support/linkC/mods/
```

linkC loads it at once, for every project. It does not ask about a user mod.

To use it in one project only, copy it to `<repo>/.linkc/mods/session-sounds/` instead. linkC then asks
you to trust it, and asks again each time its code changes.

## Change it

Edit `index.ts` and save. linkC reloads the mod. Any name in `LinkCSound` (see `linkc.d.ts`) works.

To check a change without linkC: `linkc mod check mods-examples/session-sounds`.
