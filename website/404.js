/* Unmask v0.3.7 404 Page Theme Sync & Toggle (CSP-clean, zero inline script) */
(function () {
  "use strict";

  const THEME_STORAGE_KEY = "unmask.web.theme.v1";
  const THEME_COLOR_LIGHT = "#F3F3F5";
  const THEME_COLOR_DARK = "#0A0A0C";

  const root = document.documentElement;
  const btn = document.getElementById("btnThemeToggle");
  const live = document.getElementById("liveAnnounce");
  const metas = Array.from(document.querySelectorAll('meta[name="theme-color"]'));
  const mq = window.matchMedia ? window.matchMedia("(prefers-color-scheme: dark)") : null;

  function getEffectiveTheme() {
    const explicit = root.getAttribute("data-theme");
    if (explicit === "dark" || explicit === "light") return explicit;
    return mq && mq.matches ? "dark" : "light";
  }

  function syncUI() {
    const isDark = getEffectiveTheme() === "dark";
    const explicit = root.getAttribute("data-theme");
    metas.forEach((meta) => {
      if (explicit === "dark" || explicit === "light") {
        meta.setAttribute("content", isDark ? THEME_COLOR_DARK : THEME_COLOR_LIGHT);
      } else {
        const media = meta.getAttribute("media") || "";
        if (media.includes("dark")) meta.setAttribute("content", THEME_COLOR_DARK);
        else if (media.includes("light")) meta.setAttribute("content", THEME_COLOR_LIGHT);
        else meta.setAttribute("content", isDark ? THEME_COLOR_DARK : THEME_COLOR_LIGHT);
      }
    });
    if (btn) {
      const label = isDark ? "Switch to light mode" : "Switch to dark mode";
      btn.setAttribute("aria-label", label);
      btn.setAttribute("aria-pressed", String(isDark));
      btn.title = label;
    }
  }

  try {
    const saved = localStorage.getItem(THEME_STORAGE_KEY);
    if (saved === "dark" || saved === "light") {
      root.setAttribute("data-theme", saved);
    }
  } catch {
    /* ignore storage errors */
  }
  syncUI();

  if (btn) {
    btn.addEventListener("click", () => {
      const next = getEffectiveTheme() === "dark" ? "light" : "dark";
      root.setAttribute("data-theme", next);
      try {
        localStorage.setItem(THEME_STORAGE_KEY, next);
      } catch {
        /* ignore storage errors */
      }
      syncUI();
      if (live) live.textContent = next === "dark" ? "Dark mode on" : "Light mode on";
    });
  }

  if (mq && typeof mq.addEventListener === "function") {
    mq.addEventListener("change", () => {
      if (!root.getAttribute("data-theme")) syncUI();
    });
  }
})();
