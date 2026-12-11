# ui-launch test data

Trimmed excerpts of real xcodebuild output (as `ui-launch-timeout-retry.sh` sees it: the output of
`xcodebuild`, no GitHub timestamp prefix). Lines are copied unchanged except that the very long
`objc[...]` duplicate-class warning is cut to 300 characters, and steps and tests between the shown
lines are elided. Used by `ios/scripts/ui-launch-timeout-retry-test.sh`.

- `ui-launch-551-allowance-restart.log`: #551, run 47362972559, Duo UI job 145145237779. The test
  `ArrangementPaneTests.testAccessibilitySizeAtTheDuoIsNotTheArrangement` logs `Launch com.aerodj.app`
  and then nothing for 188 s; `exceeded execution time allowance`, `does not have a process ID`
  at `XCUIApplication+Terminate.swift:110`, the runner restart, and `Failing tests:` listing only
  that test, with no `failed` line for it.
- `ui-launch-718-teardown-allowance.log`: #718, Duo UI job 144965156044 (the same shape as #611,
  job 145030913449). `LiquidGlassTransportTests.testAllAccessibilitySettingsTransport` hangs in
  `terminate()` and in `Tear Down`, hits the allowance, prints `passed (230.454 seconds)` after it,
  the runner restarts, and `Failing tests:` lists it.
