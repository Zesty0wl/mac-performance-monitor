# Mac Performance Monitor 2.9.0

Build 317, 7 December 2026. For Apple silicon Macs running macOS 15 or later.
This update includes changes since 2.8.1, build 316.

[Download the signed installer](https://github.com/Zesty0wl/mac-performance-monitor/releases/download/v2.9.0.317/MacPerformanceMonitor.pkg).
Existing installs can use **Check for Updates** through Sparkle. Homebrew uses
the same installer; its cask update may arrive after this release.

## A Live Trend on the Dock Icon

The Dock icon can show the recent trend of one metric in place of the app
icon: load average, CPU, memory, GPU, power draw, network or disk, over 2, 5,
10 or 15 minutes. Choose it in Settings > Menu Bar & Dock, which shows a live
preview, or right-click the Dock icon and use the Dock Icon menu.

Choosing a trend keeps the app in the Dock with no window open. Choosing
Application Icon puts the normal icon back, and the app leaves the Dock with
its last window again unless Keep in the Dock in the background is on.

The tile redraws only when the trend moves on (every 2 seconds on 2 minutes,
every 7.5 seconds on 15) and not at all while the displays sleep. Contributed
by George Harker.

## Memory Usage in the Menu Bar

The menu bar's RAM read-out has a new setting, Memory read-out in Settings >
Menu Bar & Dock:

- **Memory Pressure** is the pressure index the read-out has always shown.
  It says whether the Mac is struggling for memory.
- **Memory Usage** is how much memory is in use against installed RAM,
  counting compressed memory at its original size. Above 100, apps need more
  memory than the Mac has and macOS keeps the rest compressed or in swap.

Until you choose, Macs with 24 GB of RAM or less keep Memory Pressure, which
moves as they compress and swap. Macs with more RAM now show Memory Usage,
because on them the pressure index could sit at 0 however much memory was in
use. The RAM panel and the Dock trend follow the same setting, and the
Dashboard, Explorer and alerts keep the pressure index. Contributed by Giorgio
Zamparelli.

## Also

- While the process memory growth alert is active, a red triangle sits on the
  left of the RAM read-out in the menu bar, and its tooltip and VoiceOver
  label add "Possible memory leak". Contributed by Giorgio Zamparelli.
- A click on the menu bar item opens its panel again when the panel had been
  left open out of sight, which could happen after using the RAM panel.
  Contributed by Giorgio Zamparelli.

See the [changelog](CHANGELOG.md) for details.
