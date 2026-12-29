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
  // Play can resolve before there is any played range. After replaying
  // an earlier passage the active range need not be the last one.
  const playedEnd = (audio, clock) => {
    const played = audio.played
    for (let i = 0; i < played.length; i++) {
      if (played.start(i) <= clock && clock <= played.end(i)) return played.end(i)
    }
    return clock
  }
  const previousClock = (audio, playback) => {
    const { clock, end, rate, sampled } = playback
    const latest = playedEnd(audio, clock)
    // Played ranges are cumulative. A growing range tells us where
    // playback stopped, but an unchanged one can extend past a replay.
    if (latest > end || end <= clock) return latest
    const elapsed = (performance.now() - sampled) / 1000
    return Math.min(end, clock + elapsed * rate)
  }
  // WebKit can finish a paused scrub at the old clock. The requested
  // time may only be visible on pause, before seeking is even delivered.
  // Follow this scrub across the handoff and retry at most once.
  const trackScrub = (audio, first, playback) => {
    const time = audio.currentTime
    // A completed second scrub can also report seeking=false. Only
    // retry a return to the clock we were actually playing from.
    const previous = previousClock(audio, playback)
    const at = (position) =>
      audio.currentTime === position ||
      (position > 0 && audio.currentTime > 0 && Math.abs(audio.currentTime - position) < 0.05)
    const source = audio.currentSrc
    const src = audio.src
    let awaitingSeek = !playback.seeking
    let awaitingPause = first.type !== 'pause'
    const controller = new AbortController()
    const scrub = (audio.faqiehPausedScrub = { retry: true, abort: () => controller.abort() })
    // A stalled range must not hold up switching to a downloaded copy.
    const deadline = setTimeout(scrub.abort, 30_000)
    controller.signal.addEventListener(
      'abort',
      () => {
        clearTimeout(deadline)
        delete audio.faqiehPausedScrub
      },
      { once: true }
    )
    const finish = (event) => {
      if (event === first || (event.type === 'seeked' && audio.seeking)) return
      // Chromium queues seeking first, WebKit can queue pause first.
      // Neither event should cancel a passage selected in between.
      if (awaitingPause && event.type === 'pause' && audio.paused) {
        awaitingPause = false
        scrub.event = event
        return
      }
      if (awaitingSeek && event.type === 'seeking') {
        awaitingSeek = false
        if (at(time) || (!audio.seeking && at(previous))) {
          scrub.event = event
          return
        }
      }
      const stale = event.type === 'seeked' && scrub.retry && !at(time) && at(previous)
      const sameSource = audio.readyState && !audio.error && audio.currentSrc === source && audio.src === src
      if (stale && sameSource && audio.isConnected && audio.paused) {
        scrub.retry = false
        awaitingPause = false
        awaitingSeek = true
        audio.currentTime = time
        return
      }
      scrub.abort()
    }
    for (const type of ['pause', 'seeking', 'seeked', 'play', 'emptied', 'error', 'faqieh:audio-deactivate']) {
      audio.addEventListener(type, finish, { capture: true, signal: controller.signal })
    }
  }
  const starting = new WeakMap()
  const clockEvents = ['playing', 'timeupdate', 'waiting', 'ratechange']
  const nativeEvents = ['play', 'pause', 'seeking', 'seeked', ...clockEvents]
  const observe = (event) => {
    const audio = event.target
    if (event.type === 'play' && !audio.paused) starting.set(audio, {})
    const playback = starting.get(audio)
    if (!playback) return
    if (event.type === 'seeking') playback.seeking = true
    if (event.type === 'seeked' && !audio.seeking) playback.seeking = false
    if (event.type === 'waiting') playback.waiting = true
    if (event.type === 'playing' || (event.type === 'timeupdate' && audio.currentTime > playback.clock)) {
      playback.waiting = false
    }
    if (!audio.paused && (event.type === 'play' || event.type === 'playing' || !audio.seeking)) {
      playback.clock = audio.currentTime
      playback.end = playedEnd(audio, playback.clock)
      playback.sampled = performance.now()
      playback.rate = playback.waiting ? 0 : (audio.playbackRate ?? 1)
    }
    if (!['pause', 'seeking', 'faqieh:audio-ready'].includes(event.type)) return
    if (audio.paused && audio.seeking && !audio.ended && !audio.error) {
      starting.delete(audio)
      trackScrub(audio, event, playback)
    }
  }
  const capture = (event) => {
    const audio = event.target
    if (!(audio instanceof HTMLAudioElement)) return
    const reader = audio.closest('[data-study]')
    if (!reader) return
    let action = event.type
    observe(event)
    if (clockEvents.includes(action)) return
    if (action === 'faqieh:audio-ready') {
      early.abort()
      // A native scrub may already be in flight, or Play may still be
      // waiting for Desktop's playback module. Observe both until it loads.
      for (const type of nativeEvents) {
        audio.addEventListener(type, observe, { capture: true, signal: event.detail.signal })
      }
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
  for (const type of [...nativeEvents, 'ended', 'faqieh:audio-ready']) {
    document.addEventListener(type, capture, { capture: true, signal: early.signal })
  }
})()
