import React, { useState } from 'react'
import { createRoot } from 'react-dom/client'
import { Button } from '@astryxdesign/core/Button'
import { Theme } from '@astryxdesign/core/theme'
import { neutralTheme } from '@astryxdesign/theme-neutral/built'
import '@astryxdesign/theme-neutral/fonts.css'
import '@astryxdesign/core/reset.css'
import '@astryxdesign/core/astryx.css'
import '@astryxdesign/theme-neutral/theme.css'
import './style.css'

function Dashboard() {
  const [completed, setCompleted] = useState(0)
  return <main>
    <p className="eyebrow">LINKC / WEB MOD EXAMPLE</p>
    <h1>Practice dashboard</h1>
    <p className="intro">An Astryx interface running from a local mod bundle.</p>
    <section className="card" aria-labelledby="practice-title">
      <div><p className="eyebrow">TODAY'S SESSION</p><h2 id="practice-title">Build momentum</h2>
        <p>Mark a practice problem complete to try an interactive React component.</p></div>
      <div className="counter"><strong>{completed}</strong><span>problems completed</span></div>
      <Button label="Complete a problem" variant="primary" onClick={() => setCompleted(n => n + 1)} />
    </section>
    <p className="footnote">Example data is local to this tab and resets when the mod reloads.</p>
  </main>
}
createRoot(document.getElementById('root')).render(<Theme theme={neutralTheme}><Dashboard /></Theme>)
