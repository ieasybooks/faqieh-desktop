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
  // WebKit can finish a paused scrub at the old clock. The requested
  // time may only be visible on pause, before seeking is even delivered.
  // Follow the first scrub across the handoff and retry at most once.
  const trackScrub = (audio, first) => {
    const time = audio.currentTime
    const source = audio.currentSrc
    const src = audio.src
    let awaitingSeek = first.type === 'pause'
    const scrub = (audio.faqiehPausedScrub = new AbortController())
    scrub.signal.addEventListener('abort', () => delete audio.faqiehPausedScrub, { once: true })
    const finish = (event) => {
      if (event === first || (event.type === 'seeked' && audio.seeking)) return
      if (awaitingSeek && event.type === 'seeking') {
        awaitingSeek = false
        if (!audio.seeking || Math.abs(audio.currentTime - time) < 0.05) return
      }
      scrub.abort()
      if (event.type !== 'seeked' || !audio.isConnected || !audio.paused || audio.error || !audio.readyState) return
      if (audio.currentSrc === source && audio.src === src && Math.abs(audio.currentTime - time) > 0.05) {
        audio.currentTime = time
      }
    }
    for (const type of ['seeking', 'seeked', 'play', 'emptied', 'error', 'faqieh:audio-deactivate']) {
      audio.addEventListener(type, finish, { signal: scrub.signal })
    }
  }
  const capture = (event) => {
    const audio = event.target
    if (!(audio instanceof HTMLAudioElement)) return
    const reader = audio.closest('[data-study]')
    if (!reader) return
    let action = event.type
    if (action === 'faqieh:audio-ready') {
      early.abort()
      // play() changes paused synchronously. Its event can still be queued
      // when the deferred controller takes over the element.
      if (audio.faqiehNativeStart || audio.paused || audio.seeking) return
      action = 'play'
    }
    // The controller can take over at any point in WebKit's automatic
    // rewind. Carry one seek after ended across that handoff.
    const openingEnd = audio.faqiehOpeningAtEnd
    if (action === 'ended') {
      if (openingEnd) audio.faqiehOpeningAtEnd = 'ended'
      return
    }
    if (action === 'seeked') {
      if (openingEnd === 'rewinding' && !audio.seeking && !audio.ended) delete audio.faqiehOpeningAtEnd
      return
    }
    if (openingEnd && !audio.ended) {
      if (action === 'seeking' && openingEnd === 'ended' && !audio.paused && audio.currentTime < 0.05) {
        audio.faqiehOpeningAtEnd = 'rewinding'
      } else if (audio.paused || action === 'seeking' || (action === 'play' && openingEnd !== 'rewinding')) {
        delete audio.faqiehOpeningAtEnd
      }
    }
    if ((action === 'pause' || action === 'seeking') && audio.faqiehNativeStart === 'play') {
      if (audio.paused && audio.seeking && !audio.ended && !audio.error) {
        audio.faqiehNativeStart = 'seeking'
        trackScrub(audio, event)
      }
    }
    if (action === 'seeking') {
      if (audio.faqiehOpeningSeek >= audio.duration && Math.abs(audio.currentTime - audio.duration) < 0.001) {
        audio.faqiehOpeningAtEnd = true
      }
      delete audio.faqiehOpeningSeek
      // The first library poll consumes this position for Video and sign-in.
      if (!audio.faqiehListening) audio.faqiehPendingSeek = audio.currentTime
    }
    if (audio.faqiehNativeStart) return

    // A cached clone gets a new audio element with no playback history.
    audio.faqiehNativeStart = action
    const start = Number(reader.dataset.mediaPlayerStartTimeValue)
    if (action === 'play' && !audio.paused && !audio.seeking && start > 0) {
      audio.faqiehOpeningSeek = start
      audio.currentTime = start
    }
  }
  for (const type of ['play', 'pause', 'seeking', 'seeked', 'ended', 'faqieh:audio-ready']) {
    document.addEventListener(type, capture, { capture: true, signal: early.signal })
  }
})()
