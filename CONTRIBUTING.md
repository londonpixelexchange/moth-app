# Contributing

Contributions to Moth’s own code and documentation are licensed under
`GPL-3.0-or-later`; see [LICENSE](LICENSE). Vendored components retain their
own licences, and changes to them must follow those licences.

Every contribution commit needs a Developer Certificate of Origin (DCO)
sign-off. Read [DCO 1.1](https://developercertificate.org/), then use
`git commit -s` to add `Signed-off-by: Your Name <your-email@example.com>`.
Only sign off work you have the right to contribute. No CLA is required.
The DCO sign-off is separate from the cryptographic commit signature
required below. Preserve contributor sign-offs when squashing commits.

Use [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/) for commit messages and pull request titles.

Use a feature branch and open a pull request against `main`. Build and terminal-core
checks must pass locally, review discussions must be resolved, and commits must be signed.
Administrators follow the same rules. Keep pull request titles in Conventional
Commit format; squash merges use the title as the commit subject.

Run `./build.sh` and `./test.sh` locally for GUI and terminal validation. GitHub Actions
runs the unsigned macOS build and terminal-core tests on Mondays at 05:23 UTC
and CodeQL at 07:23 UTC. Both workflows can also be started manually.
Pushes and pull requests do not trigger them.

GitHub Actions dependencies are pinned to commit SHAs and updated by Dependabot.
See [SECURITY.md](SECURITY.md) for private vulnerability reporting.

For input and animation changes, `./test-app.sh --keyboard-only` checks held-key
handling through AppKit and a real PTY. `./test-app.sh --animation-only` measures
deterministic truecolor block frames and saves `AnimationMeasurements.json` and
a frame image next to the test result. These timings measure parsing and bitmap
drawing separately, not overall application frame rate. For a locally installed
interactive animation, set `MOTH_TEST_ANIMATION_COMMAND` to an executable wrapper
and run `./test-app.sh --gloam-only`; the probe runs it for ten seconds, sends `q`,
and checks that the shell is restored. Use a silent local audio file for Gloam.
`./test-app.sh --focus-only` checks AppKit's first-click gate, pane hit testing
and keyboard delivery. Verify physical clicks after switching applications
interactively; synthetic window events do not exercise the window server.

## Performance comparisons

For a short parser/model throughput check during development, run:

```sh
MOTH_CORE_BENCH=1 swift test -c release --package-path Vendor/SwiftTerm --filter OutputThroughputTests
```

This opt-in test reports plain, ANSI, Unicode, densely styled and cursor-update
throughput without opening a GUI or creating persistent configuration. Run it
without concurrent builds or tests. It excludes PTY transport and rendering;
use the app comparisons below to verify improvements in the complete terminal.

For windowless AppKit feed/callback diagnostics, use
`MOTH_VIEW_BENCH=1 swift test -c release --package-path Vendor/SwiftTerm --filter ViewOutputThroughputTests`.
This alternates callback coalescing off/on with the same output batches; it does
not measure drawing or transport.

Build the app, then run the historical and feature suites together:

```sh
python3 scripts/run-feature-benchmarks.py --app Build/Moth.app --runs 3 --allow-dirty
```

Omit `--allow-dirty` for measurements of a clean commit. Every trial records the
app version, build number, commit, dirty flag and executable SHA-256. Development
results are explicitly labelled; the runner never combines different executables.

The historical suite retains its startup, visible/minimized idle, PTY throughput
and CPU bitmap rendering workloads. The feature suite compares Metal/native
rendering with shell integration on/off, with warm-up excluded and per-frame
samples, median/p95 times, process CPU and memory, and GPU device timestamps.
Workloads cover cached repaints, changing styles/Unicode, scrollback, Sixel images,
synchronized output, interactive shell commands, and legacy/Kitty keyboard encoding.
Notifications, global shortcut registration and session recovery remain functional
checks in `test-app.sh --features-only` and `scripts/test-recovery-host.py`.

For a matched renderer comparison, add `--render-target offscreen --extended`.
Add `--features-only` when isolating this comparison without repeating legacy
startup, PTY and idle trials; the report explicitly records their omission.
Both renderers complete the same-sized target: a CPU bitmap or a Metal texture.
GPU submission and completion are included; presentation, caret/link overlays and
AppKit timer maintenance are excluded from both. The extended suite also changes
all text each frame and tests a single-row edit, allowing native to retain its
bitmap and redraw only the damaged area. GPU still composes the full surface.
Finished GPU pixels are compared against native output outside the timed region;
native retained/partial output is checked against a full redraw too. Text hashes
and viewport positions must match between compared trials.
When the shared window-state helper is available, the runner activates only the
new result's verified app PID once during shell startup. It never steers focus
during timed rendering, and retains the startup activation in each trial.

The original drawable mode is retained for historical diagnostics. Its Metal wall
time includes drawable acquisition and command completion, while native draws an
offscreen bitmap. Those presentation scopes differ; this mode alone cannot prove
that GPU rendering is faster. GPU device time, drawable wait and `renderWork`
(completed rendering excluding that wait) remain separately reported. No mode
measures screen FPS, compositor work or keyboard-to-display latency. Mixed target
modes and different surface/font configurations are rejected by the comparator.

Text uses grayscale antialiasing in both renderers so glyph coverage can be reused
across colours. `typography.antialias` still controls glyph antialiasing. GPU atlas
pages and row command caches are bounded, with the native row rasterizer handling
images, custom graphics and resources that cannot fit an atlas page.

To compare real app behaviour with the GPU setting off/on, use:

```sh
python3 scripts/run-renderer-comparison.py --app Build/Moth.app --runs 3 --allow-dirty --output Build/Benchmarks/renderer-setting-comparison
```

This alternates renderer order between paired repetitions and retains both the
default-effects and minimal configurations. It measures startup, idle and verified
PTY completion using the same executable and payloads. `--quick` skips idle samples
while keeping the PTY loads; quick results compare only to other quick results.
The underlying legacy driver also accepts `--terminal-renderer native|metal`.

By default, the runner finds the latest full historical benchmark under
`Build/Benchmarks`. Use `--baseline /absolute/path/to/results.json` to select one.
`comparison.csv` reports absolute/percentage differences between trial medians,
with configuration, machine and protocol differences flagged. Newly introduced
workloads have no historical baseline; `feature-comparison.csv` compares their
on/off configurations within the current build. Raw trials and both suites appear
in the combined `results.json`, with build identity in `run-manifest.json`.

Use `--quick --runs 1` to validate the harness; quick timings are not comparable
to full historical runs. Keep benchmark windows visible and the machine awake.
Sleep/display sleep invalidates a trial. Resume an interrupted run using the same
arguments plus `--resume --output /absolute/path/to/its/output-directory`; validated
completed trials are reused and rejected trials are kept for diagnosis.

Run `python3 scripts/test-benchmark-comparison.py` to check comparison arithmetic,
build identity validation, missing measurements and comparability safeguards.

## Update releases

The pinned Sparkle package supplies the updater and official signing tools. Run
`python3 scripts/prepare-updates.py validate` to check the public configuration.
The dedicated Ed25519 private key stays in the macOS Keychain under account
`dev.getmoth.Moth`; only its public key is stored in `Moth/Info.plist`. Preserve the
release key across machines through a secure backup process. Do not regenerate or
replace an existing release key casually: installed copies trust that key.

`release.sh notarize` and `release.sh package` generate the signed appcast only
after notarising and stapling the DMG. They verify the feed and archive signatures
independently, and write an artifact manifest in `Build/ReleaseSigned/updates`.
The website publisher stages that feed with the matching installer and rejects
mismatched build, commit, checksum or signing-key metadata. Website checks verify
both signatures using the public key; deployment retains referenced installers.

Automatic downloads and scheduled checks use Sparkle's persistent, app-wide
preferences. They are opt-in and are not written into profile TOML. The existing
`updates.checkAtLaunch` option continues to control Moth's launch check. Only clean
builds signed by Moth's release team enable installation; self-tests, benchmarks
and unsigned builds never start the installer.

Run `python3 -B scripts/test-updates.py`, `./test-app.sh --updates-only`, and the
signature verifier's `--self-test` when changing update behavior. Before shipping
the first enabled release, verify the complete update, quit/cancel and relaunch
flow between two signed, notarised builds on a test installation. Local mocks and
signature tests do not establish that end-to-end installation succeeds.

## Comparisons with other terminal apps

`scripts/run-terminal-comparison.py` runs the same external Python program in
Moth by default. Optional adapters cover native Moth, Ghostty, Alacritty, iTerm2
and Apple Terminal. Reuse recorded competitor results for ordinary tuning; rerun
competitors when the machine, workload or comparison configuration changes. It creates
benchmark-owned windows, requests Menlo Regular at 14 points and a 100×30 viewport,
rotates application/workload order, and saves every trial and executable identity.
The iTerm2 adapter uses a temporary [dynamic profile](https://iterm2.com/documentation-dynamic-profiles.html),
verifies its selected profile name, and removes its profile file on completion.
Apple Terminal’s font and grid settings are read back before each trial. Existing
profiles are not replaced. The worker sends no profile-changing or scrollback-erasing
control sequences, so the test does not require approving those terminal permissions.
Moth's `--external-benchmark` flag isolates configuration and recovery only; the
workload goes through the ordinary PTY, parser and renderer without internal
benchmark completion hooks. Each payload ends with cursor positioning and DSR;
timing stops only after the expected cursor-position response arrives.

Place official Ghostty and Alacritty app bundles under `Build/ComparisonApps`;
the runner uses installed iTerm2 and Apple Terminal. Record download URLs and
checksums alongside the copies. Build Moth and the two shared helpers first:

```sh
mkdir -p Build/ComparisonTools
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swiftc scripts/terminal-comparison-state.swift -o Build/ComparisonTools/state
python3 -B scripts/test-terminal-comparison.py
python3 -B scripts/test-process-metrics.py
python3 -B scripts/run-terminal-comparison.py --runs 5 --capture --allow-dirty --output Build/Benchmarks/cross-terminal-comparison
```

Omit `--allow-dirty` for a clean release. `--apps` selects adapters; `--lines 128`
provides a validation run rather than a throughput result. `--resume` reuses
completed, validated trials only with matching app binaries, harness, hardware and
workload configuration. Leave the desktop unlocked and test windows uncovered;
foreground loss, Low Power Mode, and serious thermal throttling reject a trial.
The runner closes only its own windows or newly launched, verified app processes.

This suite measures PTY backpressure and stream processing through a terminal
response. It does **not** measure rendered frames, presentation, screen FPS,
keyboard-to-display latency or full output-cell correctness. It is a different
protocol from Moth's internal legacy/offscreen suites; do not combine their
throughput values into one comparison. Payload hashes, byte counts and cursor
responses must match. Screenshots document the test windows outside timing.

The individual `grid_updates` and `sparse_updates` timings remain separate.
Protocol 2 also reports ten consecutive sparse bursts
(`repeated_sparse_updates`), followed by ten cycles of a grid repaint
(`repeated_grid_updates`) and a sparse burst (`repeated_sparse_after_grid`).
Each burst uses the original payload, resets the alternate screen, waits for
a cursor reply and settles for 100 ms before timing. The timed interval ends
with another cursor reply. The JSON keeps all ten samples for each series.
Throughput uses one payload's bytes divided by the median elapsed time.
The summary aggregates those trial values across launches, so ten bursts in a
single process count as one observation. Compare like workloads and protocols
only. Earlier reports remain readable.

Normal-screen history is requested at 10,000 lines where configuration permits;
Apple Terminal retains its existing per-tab history policy. Ghostty rounds its
line retention by page and also applies its default byte cap. Keep these caveats
with normal-screen results. Moth's default also retains alternate-screen history;
Ghostty and Alacritty do not. Alternate-screen comparisons therefore include this
default capability difference. `moth-recovery-no-alt-history` explicitly disables
only that Moth setting, uses the ordinary broker, and is a separately labeled
diagnostic control. It cannot replace `moth-recovery` for release acceptance:

```sh
python3 -B scripts/run-terminal-comparison.py --allow-dirty --runs 5 --apps moth-recovery moth-recovery-no-alt-history --capture --output Build/Benchmarks/alternate-history-control
```

`moth-recovery-native` is a separate control for the GPU setting. It uses the same
app executable, ordinary session broker, Menlo 14 font, viewport and default
history policy as `moth-recovery`; only `gpuAcceleration` is set to `false`.
It does not override alternate-screen history and cannot replace `moth-recovery`
for release acceptance:

```sh
python3 -B scripts/run-terminal-comparison.py --allow-dirty --runs 5 --apps moth-recovery moth-recovery-native --capture --output Build/Benchmarks/broker-renderer-control
```

This comparison measures the renderer setting's effect on external output and
cursor-response completion through the default transport. It does not measure
GPU presentation time; keep the separate native/Metal render measurements with
any rendering-speed claim. The direct `moth-metal` and `moth-native` controls
remain available for isolating the PTY path.

Two-adapter controls alternate their order. Preserve original reports and attach
any later assessment of configuration differences rather than rewriting measured
settings or results. Idle DSR and DSR after about 8 KB of output are
response latency diagnostics, not physical keystroke latency. Main-process CPU
and footprint omit helpers, GPU processes and drawing after the parser barrier;
they are diagnostics rather than whole-application energy or memory rankings.
The runner rebuilds the CPU helper when its source changes. External CPU counters
require Mach timebase conversion; older reports without `cpuDiagnosticUnits`
have incorrect CPU seconds and must not be used for CPU comparisons. Their wall
times and throughput remain valid.

For an alternating before/after comparison, preserve the original app bundle and
select both with the same worker and viewport:

```sh
python3 -B scripts/run-terminal-comparison.py --allow-dirty --runs 5 --baseline-app Build/ComparisonApps/Moth-before-speed-pass.app --apps moth-before moth-metal --output Build/Benchmarks/moth-before-after
```

`--moth-app` selects the candidate instead of `Build/Moth.app`. Selected bundles
must support the isolated external benchmark launch mode. Both versions retain
full version/build/commit and executable identity; every trial uses the same
external payload, response barrier, viewport and font.

## Performance reporting

Release performance comparisons are diagnostic and do not require Moth to
outperform other terminal applications. Keep existing benchmark results,
including regressions, as diagnostic evidence;
never turn a failed comparison into a passing performance claim.

Compare the signed release with the actual previous published binary when
reporting an improvement since the last release. Record versions, builds, source
commits, executable hashes, workload scope and raw measurements. A development
candidate with the same version number is not a released baseline. Signing,
notarisation, functional checks and updater installation validation still apply.

The release Mac uses the existing `chipset-notary` Keychain profile by default.
Pass a profile explicitly or set `MOTH_NOTARY_PROFILE` to override it; credentials
remain in Keychain.

The optional competitor diagnostic below retains its original strict arithmetic
and identity checks. It does not determine whether a release may be packaged.

To reuse a saved competitor baseline, compare the new Moth-only report with it:

```sh
python3 -B scripts/check-performance-gate.py --candidate moth-recovery --report Build/Benchmarks/moth-new/results.json --baseline-report Build/Benchmarks/speed-pass-final-20261127/results.json --output Build/Benchmarks/moth-new/release-gate.json
```

Cached comparisons require identical recorded machine, OS, worker, font, viewport,
payloads and round count. They retain both measurement dates and use independent
sample resampling; one combined run uses paired rounds. For a saved diagnostic,
place the saved baseline at
`Build/ReleaseSigned/performance-comparison/competitor-baseline.json`; the gate
uses it without launching competing apps again. Initial competitor baselines can
be collected explicitly with `--apps ghostty alacritty`.

Keep the previous Moth report alongside each new run and calculate the change
without relaunching other terminals:

```sh
python3 -B scripts/compare-terminal-benchmarks.py --report Build/Benchmarks/moth-new/results.json --previous-report Build/Benchmarks/moth-pipeline-scroll-20261127/results.json --competitor-report Build/Benchmarks/speed-pass-final-20261127/results.json --output Build/Benchmarks/moth-new/history-comparison.json
```

The JSON and CSV retain both Moth builds, commits and executable hashes. They
recalculate throughput and response medians from raw trials, include response
tail latency, and show every improvement or regression against the previous
build and saved competitors. Previous-build comparisons require the same Moth
transport. CPU diagnostics are excluded because older reports used different
time units. Run `python3 -B scripts/test-terminal-history-comparison.py` to check
comparison validation and delta calculations.

## Keep validation out of personal preferences

Run GUI checks with `./test-app.sh`, which launches a copied app bundle using
`--self-test` and a fresh temporary configuration. Manual UI automation for validation must use
that same isolation pattern. Never test macro recording, editing or deletion in
a normal app instance or personal `~/.config/moth` settings.

Validation rejects live preferences, including temporary symlinks that resolve
to them. Keep test macros and recordings in disposable fixtures; do not seed or
restore them into personal configuration during cleanup.
