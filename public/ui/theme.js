(() => {
    const storageKey = "theme"

    const storedTheme = () => {
      try {
        const theme = localStorage.getItem(storageKey)
        return theme === "dark" || theme === "light" ? theme : null
      } catch {
        return null
      }
    }

    const preference = window.faqiehNativeTheme ?? storedTheme()
    const systemDark = window.faqiehNativeDark ?? matchMedia("(prefers-color-scheme: dark)").matches
    const theme = preference === "dark" || preference === "light" ? preference : (systemDark ? "dark" : "light")
    const root = document.documentElement
    const isDark = theme === "dark"

    root.classList.toggle("dark", isDark)
    root.classList.toggle("light", !isDark)
    root.style.colorScheme = theme

    const themeColor = document.querySelector("meta[name='theme-color']")
    themeColor.setAttribute("content", themeColor.dataset[theme])
  })()
// The reader's native controls can be used before either deferred script
// runs. Remember even a scrub back to zero, which looks like a new player.
;(() => {
  const early = new AbortController()
  document.addEventListener(
    'DOMContentLoaded',
    () => {
      if (!document.querySelector('[data-study] audio')) early.abort()
    },
    { once: true, signal: early.signal }
  )
  const capture = (event) => {
    const audio = event.target
    if (!(audio instanceof HTMLAudioElement)) return
    const reader = audio.closest('[data-study]')
    if (!reader) return
    early.abort()
    if (event.type === 'faqieh:audio-ready') return

    audio.dataset.nativeStart = event.type
    const start = Number(reader.dataset.mediaPlayerStartTimeValue)
    if (event.type === 'play' && !audio.paused && !audio.seeking && start > 0) audio.currentTime = start
  }
  for (const type of ['play', 'pause', 'seeking', 'faqieh:audio-ready']) {
    document.addEventListener(type, capture, { capture: true, signal: early.signal })
  }
})()
