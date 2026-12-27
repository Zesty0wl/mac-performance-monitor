# Mac Performance Monitor 2.10.1

Build 319, 27 December 2026. For Apple silicon Macs running macOS 15 or later.
This update fixes a freeze in 2.10.0, build 318.

[Download the signed installer](https://github.com/Zesty0wl/mac-performance-monitor/releases/download/v2.10.1.319/MacPerformanceMonitor.pkg).
Existing installs can use **Check for Updates** through Sparkle. Homebrew uses
the same installer; its cask update may arrive after this release.

## Fixed in 2.10.1

Explorer could stop responding at some window sizes, with or without a paired
Mac. It needed scroll bars that are always visible, which macOS uses by default
when a mouse is connected.

The rest of these notes describe 2.10, for anyone updating from 2.9 or earlier.

## See Your Other Macs in Explorer

Pair the Macs on your local network and Explorer shows their live readings,
history, processes and warnings beside this Mac's. Choose Compare to put up to
eight on the same charts, with each one's average GPU use and power listed, for
example to check that a cluster running local AI shares its work evenly.

Turn it on in Settings > Sharing on the Mac you want to see, then paste its
pairing code into Explorer. A Mac without a screen can be set up over SSH with
`mpm share`. Every Mac needs 2.10 or later, with a user logged in.

Sharing is off until you turn it on. It is read-only, encrypted, works on your
local network only, and answers only paired Macs at addresses you allow. History
stays on the Mac that recorded it.
[Remote monitoring guide](https://github.com/Zesty0wl/mac-performance-monitor/blob/v2.10.1.319/docs/remote-monitoring.md)

## A Dashboard for the Whole Mac

- **One line of health.** It says whether the Mac is running normally or what is
  wrong, using the same limits as your alerts, and names the app behind it when
  one stands out.
- **A card for each part:** CPU, GPU, memory, network, disk and temperature.
- **What's using this Mac.** Each app's processes are added up, for CPU, GPU,
  memory or disk. Click an app to see it in Processes.
- **A GPU chart,** and most charts open in Explorer over the same time.

The memory figures have moved below, beside the pressure chart. The welcome
screens now cover the whole app too.

## A Clearer Explorer

Every chart shows its newest value, or the value at the pointer, beside its
title. Click a chart to list the processes that were busiest at that moment, and
chart them. More charts fit on screen, live charts follow the app's refresh rate,
and the main actions have keyboard shortcuts.

## A Clearer Hardware Page

- Low disk space, a battery that needs service and port faults are at the top.
- Connected ports come first, with empty ones on a single line.
- Sections with a few items show their details as soon as you open them.
- Serial numbers and unique IDs stay covered until you click Show.
- Export can leave out serial numbers, network names and addresses. Device names
  are kept, and may include your name ("Sam's AirPods").
- Press Command-F to search.

## Also

- GPU use no longer drops to 0% by mistake when another monitoring app is
  running. False zeros already recorded stay in the history.
- GPU tab charts no longer show gaps that are not there (#206).
- Long app names on the Energy tab can be read in full. Reported by @nobugshere
  (#202).
- The app no longer downloads its diagnostic checks and process glossary at
  launch; both come with the app. Reported by @yuhan0 (#203).
- Explorer draws the full history of a Mac that has only just started recording.
- `Scripts/run.sh --bundle-id` gives your own build its own identity and helper,
  beside an installed release.

See the [changelog](https://github.com/Zesty0wl/mac-performance-monitor/blob/v2.10.1.319/CHANGELOG.md#2101---2026-12-27) for details.
