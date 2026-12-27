# Contributing to Mac Performance Monitor

Mac Performance Monitor is a native macOS tool with local performance history
and no usage telemetry. Contributions to code, tests, docs, and translations
are welcome. Target `main` for new work; it contains the 2.0 release source.

## Building and testing

Building and running the tests needs no Apple Developer account or signing key.
Use Apple silicon and macOS 15 or later. The app bundle needs Xcode 27 for App
Intents metadata and the macOS 27 SDK. Apple's `xcstringstool` compiles the
String Catalog.

```sh
swift build
swift test
Scripts/run.sh --adhoc
```

The last command bundles and launches `build/Mac Performance Monitor.app`.
`swift build` alone does not refresh that bundle. Add `--release` to test an
optimized build. This does not make it a signed, notarized distribution build.

Without `--adhoc`, the script uses a signing identity from the keychain when
one is available. `--developer-id` makes a real identity mandatory. Ad-hoc
builds cannot use the privileged helper; use compatible app/helper signatures
for full-coverage and performance tests.

## Your own build

To run your own version with a working helper, sign it with your own certificate
and give it your own bundle identifier:

```sh
Scripts/run.sh --bundle-id com.example.macperfmonitor --developer-id
```

Replace `com.example` with a domain or name of yours. An Apple Development
certificate is enough; add your Apple Account in Xcode > Settings > Accounts to
get one. Then turn on Full Coverage in Settings > Advanced and approve the
helper when macOS asks.

Use the same identifier every time. The build has its own helper, settings and
recorded history, so it can sit beside an installed release. In Login Items it
is called "Mac Performance Monitor (own build)". It differs from a release in
these ways:

- It does not check for updates. An official update would replace it with an app
  signed by another team.

- `macperfmonitor://` links may open either build when both are installed.

- `Scripts/install.sh`, `sign.sh` and `deploy.sh` refuse to build it. They make
  official releases only.

Do not sign with your own certificate and keep the official identifier. macOS
ties a registered helper to the team that registered it, so the helper stops
starting when builds from two teams replace each other. If that has happened,
turn Full Coverage off and on again in the build you want to keep.

To remove your build, quit it, then unregister its helper and login item:

```sh
"build/Mac Performance Monitor.app/Contents/MacOS/Mac Performance Monitor" --uninstall
```

Then delete the app and the folder named after your identifier in
`~/Library/Application Support`. The uninstaller script removes the official
release only.

## Tests

The test suite has three targets:

- `MacPerfMonitorCoreTests`: readers, sampling, analysis, storage, and retention.

- `MacPerfMonitorIPCTests`: the helper contract and connection behavior.

- `MacPerfMonitorTests`: native chart rendering, window and menu layout,
  Explorer navigation, alert evidence, and export behavior.

Native tests need a macOS graphical session. Some checks use synthetic fixtures;
others need a running Mac or explicit opt-in data. A passing fixture does not
replace a manual check of the signed app. See the commands in
[Explorer](docs/explorer-design.md) and [Adaptive alerts](docs/adaptive-alerts.md)
for native previews and read-only history replay.

For Ask, the area summaries and question planning are ordinary unit tests:

```sh
swift test --filter 'AskBrief|AskPlan'
```

The model's answers are checked by hand on a Mac with macOS 27 and Apple
Intelligence turned on. The evaluation runs scripted questions against fixed
area summaries and prints each plan and answer for review. It uses no recorded
history and changes nothing:

```sh
"build/Mac Performance Monitor.app/Contents/MacOS/Mac Performance Monitor" --ask-eval
```

Run it after changing a prompt, an area summary, or when Apple updates the
model. Read the answers, not just whether it finished: a fluent answer can
still misread its facts. See [docs/ask-redesign.md](docs/ask-redesign.md).

## Linting and formatting

For the ANE accounting preview, run the focused reader, history, and display tests:

```sh
swift test --filter 'GPUAttributionTests|GPUHistoryTests|MetricCardPresentationTests'
```

The live sampler test needs macOS 27 and a ready Apple Intelligence model:

```sh
MACPERF_TEST_FOUNDATION_MODELS=1 swift test --filter GPUAttributionTests/testProductionSamplerReadsANE
```

Set `MACPERF_ANE_ARTIFACTS` to an output folder to capture the native ANE preview
windows in the display test. This uses macOS screen capture and needs its usual
permission. Without the variable, tests use view rendering only. No test writes
to the user's history. See [ANE activity](docs/gpu-tab-design.md#ane-activity-preview-18-september-2026)
for units, availability, and coverage limits.

For ANE power, add the helper tests. They use an anonymous XPC listener and
short-lived fixture processes, so the ordinary suite needs no root privileges:

```sh
swift test --filter 'HelperRoundTripTests|GPUAttributionTests|GPUHistoryTests|MetricCardPresentationTests'
```

To replay an existing native plist capture without starting a root sampler:

```sh
MACPERF_TEST_ANE_CAPTURE=/path/to/powermetrics-capture \
swift test --filter HelperRoundTripTests/testRealASITopCaptureWhenExplicitlyProvided
```

The capture must include nonzero ANE energy and use powermetrics' NUL-separated
plist format. The test prints only sample counts and peak watts. For the live
signed-app check, install both updated binaries and enable Full Coverage. Check
that ANE watts appear during inference and become unavailable when coverage is
off, while ANE Time keeps working. No asitop process should be required.

The project uses the Swift toolchain's built-in formatter, configured by
[.swift-format](.swift-format). Continuous integration runs it in strict mode,
so please format before opening a pull request:

```sh
# Check for violations (this is what CI runs)
swift format lint --strict --recursive Sources Tests Package.swift

# Apply formatting in place
swift format format --in-place --recursive Sources Tests Package.swift
```

A hook checks staged Swift files before a commit. Turn it on once per clone:

```sh
git config core.hooksPath .githooks
```

`Scripts/install.sh` runs the same lint check before building. It also changes
the build number, signs and notarizes the app, and installs it in Applications.
It is a maintainer test-build command, not a routine contributor build step.

CI must stay green with no secrets and no code signing, so any fork gets a
working build on the first try.

## Coding conventions

- **Swift 6 toolchain, Swift 5 language mode.** The package pins
  `swiftLanguageModes: [.v5]` deliberately; keep new code compatible with it.
- **Keep `MacPerfMonitorCore` free of SwiftUI.** The data layer (readers, models,
  sampling, persistence, analysis) must build and be testable headlessly. Put
  pure analysis in `Analysis/` and database-querying code in `Persistence/`.
  App-only UI, IPC, and Sparkle integration belong outside Core.
- **Test the data layer.** New analysis or persistence logic should come with
  tests in `MacPerfMonitorCoreTests`. Add native tests for UI behavior where
  practical, then inspect the result in the app.
- **Keep historical data honest.** Preserve timestamps, source intervals,
  unknown readings, and stored bounds. Follow the
  [chart standard](docs/dashboard-chart-standard.md) for Dashboard and Explorer.
- **Logging.** Use the `AppLog` categories. Any log line you intend to rely on
  as evidence after the fact must be `.notice` (persisted), not `.info` (which
  ages out of the in-memory buffer).
- **SPDX headers.** New source files should start with a single-line identifier:
  `// SPDX-License-Identifier: MIT`.

## Writing style for docs and copy

Do not use em or en dashes in prose, UI copy, code comments, commit messages,
or PR descriptions. Use commas, colons, parentheses, or separate sentences.
Regular hyphens in compound words are fine. See [CLAUDE.md](CLAUDE.md).

## Translations

Every language lives in one String Catalog, `Localizations/Localizable.xcstrings`.
Adding a language also needs an entry in the Settings language picker. Partial
new languages are welcome. English, Simplified Chinese, German, and French must
keep full key coverage, even when individual translations await native review.

See **[TRANSLATING.md](TRANSLATING.md)** for the full guide, including how
plurals work (your language's own CLDR categories, not English's two), how to
keep format specifiers correct, and how to find hardcoded English with
`Scripts/pseudolocalize.sh`.

`Scripts/check-localization.py` runs in CI and is the same check you can run
locally. It fails the build on a missing source value, a missing translation in
a language declared complete, and any translation whose format specifiers do not
match its key.

`Scripts/check-string-coverage.py` runs in CI too and answers a question source
text cannot. It uses the compiler to check keys that source scanning misses.
For example, `Text("\(count) inside")` looks up `%lld inside`, not `%@ inside`.
Add missing UI copy to the catalog. Only language-independent strings belong
in the script's `NOT_TRANSLATED` allowlist. Keep a reason beside each such entry.

Compiled `.lproj` directories are build output produced by `Scripts/bundle.sh`.
They are not in the repository and must not be committed.

### Changing English copy

English source text doubles as the localization key, which keeps call sites
readable and makes anything untranslated fall back to correct English. The cost
is that editing a string would normally orphan every translation attached to the
old wording. Use the rename tool instead of editing the literal by hand:

```sh
Scripts/rename-localization-key.py "Refresh interval" "Update interval"
```

It renames the key in the catalog, carries every language across untouched, and
rewrites the matching Swift literals so the sources and the catalog stay in
step. Pass `--dry-run` first to see what it would touch. A reworded string
sometimes needs its translations revisited, which the tool cannot judge, so it
leaves their state alone for you to decide.

### Strings that need a key of their own

Some keys are longer than the text they display, because English reuses one word
where another language needs two. `"Low Power Mode on"` displays "On". Use distinct
keys when a short word has different meanings in different views. Give each
key an explicit English value. The source-language check prevents internal key
names from appearing in the interface.

### Crowdin

Translators can use [Crowdin](https://crowdin.com/project/mac-performance-monitor).
The settings in `crowdin.yml` keep translations in one catalog. Crowdin opens
PRs from `l10n_main`, rather than writing to the default branch.
Keep `multilingual: true` so it does not split the catalog by language.
Keep `append_commit_message: false` so its commits do not skip CI.

Allow imports from the repository and translations that match the source.
The latter matters for terms such as CPU and USB. Otherwise Crowdin may report
those entries as missing. Add new languages to both Crowdin and `AppLanguage`.
Add a language to `COMPLETE_LANGUAGES` only when it has full key coverage.
Keep AI-generated languages in `AppLanguage.machineTranslated` until native
review is complete. That list controls the notice in Settings.

Resolve catalog conflicts by key and language. Keep current source keys and
English values from the target branch, and preserve reviewed translations from
Crowdin. Do not take either catalog wholesale: that can discard new Explorer
and alert strings or overwrite a translator's corrections. Check the diff,
run both coverage checks, and compile the catalog before merging.

Confirm that each Crowdin PR keeps the Explorer and alert keys now on `main`.
Complete coverage does not mean a native speaker has reviewed the wording.
[TRANSLATING.md](TRANSLATING.md) explains the review status.

## Submitting changes

1. Fork the repository and create a topic branch.
2. Make your change, with tests where the data layer is involved.
3. Run `swift test` and `swift format lint --strict` and make sure both pass.
4. Update [CHANGELOG.md](CHANGELOG.md) under "Unreleased" if the change is
   user-visible.
5. Open a pull request using the template, describing what changed and why, and
   how you verified it.

Release preparation and publishing are separate from normal contribution work.
Do not run `Scripts/deploy.sh` as a validation step: it can change versions,
install the app, upload assets, and make a release public.
Maintainers should follow the [release checklist](docs/release-checklist.md).

By contributing, you agree that your contributions are licensed under the
project's [MIT License](LICENSE).
