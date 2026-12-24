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