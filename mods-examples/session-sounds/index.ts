// Plays a macOS sound when a session needs you ("Glass") and when an agent hits a usage limit ("Basso").
// Any name in LinkCSound (see linkc.d.ts) works: Basso, Blow, Bottle, Frog, Funk, Glass, Hero, Morse,
// Ping, Pop, Purr, Sosumi, Submarine, Tink. linkC lets a mod play three sounds in ten seconds.

export function register($: LinkC): void {
  $.events.on("session.waiting", () => $.sound("Glass"))
  $.events.on("limit.hit", () => $.sound("Basso"))
}
