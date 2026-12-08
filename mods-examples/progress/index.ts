// A tab that shows the latest thing an agent posted to this mod with the linkc_mod_post tool:
//
//   linkc_mod_post({ mod: "progress", data: { step: "retest boo-louder", pct: 0.4 }, image: "run/sheet-01.png" })
//
// `data.step` is shown as text, `data.pct` (0 to 1) as a meter, and `image` as a picture.

export function register($: LinkC): void {
  // What arrived before the mod started, or null. Each later post replaces it.
  let latest: LinkCPost | null = $.data.latest()
  $.data.on((post) => {
    latest = post
    $.ui.refresh() // a handler does not draw by itself
  })

  $.tab.add("progress", "Progress", () => {
    if (!latest) return [$.ui.Text({ text: "waiting for the agent's first post", tone: "tertiary" })]
    return show(latest)
  })

  function show(post: LinkCPost): LinkCElement[] {
    // `data` is whatever the agent sent, so check its shape: a render that throws turns the mod off.
    const data = typeof post.data === "object" && post.data !== null ? (post.data as Record<string, unknown>) : {}
    const rows: LinkCElement[] = []
    if (typeof data.step === "string") rows.push($.ui.Text({ text: data.step, bold: true }))
    if (typeof data.pct === "number") {
      if (data.pct >= 0 && data.pct <= 1) {
        rows.push($.ui.Meter({ label: "progress", value: data.pct, detail: Math.round(data.pct * 100) + "%" }))
      } else {
        rows.push($.ui.Text({ text: `pct is ${data.pct}: it must be from 0 to 1`, tone: "error" }))
      }
    }
    if (post.image) rows.push($.ui.Image({ path: post.image, maxHeight: 12 }))
    if (rows.length === 0) rows.push($.ui.Text({ text: "the latest post has no step, pct or image", tone: "attention" }))
    return rows
  }
}
