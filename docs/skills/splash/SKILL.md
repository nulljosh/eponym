---
name: splash
description: Add, change or check Eponym's splash screen (the opening animation before the first screen) on iPhone, Mac and web. Use for "splash", "launch screen" or "opening animation". For the welcome sheet that follows it, use /onboarding.
---

# Splash

The mark draws itself, then scales away to show the first screen. New users then get the welcome.

## Where it lives
- iPhone and Mac: `Splash` and `EponymMark` in `ios/Sources/EponymApp.swift`; `ContentView` overlays it.
- iOS launch screen: `UILaunchScreen` in `ios/project.yml` (colour `LaunchBackground`), so boot flows into the splash with no flash.
- Web: `#splash` in `web/index.html` (CSS, the inline `opening` script in `<head>`, `leave()` near the end).
- The mark: `brand/mark.svg`. `EponymMark` and the web SVG copy its paths; change all three together.

## Rules
- Never trap the reader. The app waits for today's word with a time cap; the web leaves after a fixed delay or a tap.
- Respect Reduce Motion: the app skips the drawing, the web skips the splash.
- Skip it where it gets in the way: `-UITEST_WORD` launches (screenshots, UI tests); on web, `?q=` links, the embed and repeat loads in the same visit.
- No app title on it (UI rules in `CLAUDE.md`).
- The welcome must appear only after the splash has gone (`showingWelcome` in the app, `welcomeOnce()` on web).

## Check
- Fresh install, or clear `wordroot.welcomed`: splash, then welcome, once.
- Relaunch: splash, no welcome.
- Reduce Motion on: no drawing animation.
- Web: a new tab shows it; a reload does not.
