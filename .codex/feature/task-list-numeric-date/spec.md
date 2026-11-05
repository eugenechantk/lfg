# Numeric dates under task times

Product tier. Change the task list date below the scheduled time from abbreviated month names to month-day numbers.

## User flow

Open Tasks and read a scheduled time with a date beneath it.

## Success criteria

- [x] SC1: Dates below scheduled times use M-d, such as AM 11-5. Verify the TaskPresentationTests clock cases.
- [x] SC2: Today, nearby weekdays, and the scheduled clock stay unchanged. Verify TaskPresentationTests.
- [x] SC3: The updated task row renders in Simulator. Verify an independent visual audit.

## Decision log

Use M-d without zero padding. Limit the change to dates beneath the clock; other date labels keep their existing format.

## Verification evidence

- `swift test --package-path ios/LFGCore --filter TaskPresentationTests`: 18 tests passed. Log: tests.txt.
- `flowdeck build`: Build Completed on saved iPhone 17 Pro target. Log: build.txt.
- `git diff --check`: passed.
- Independent visual audit PASS on the guard-assigned dedicated iPhone 17 Pro simulator. Task rows showed PM 10-22 and AM 11-25 beneath their clock times. Evidence: `.codex/evidence/20261105-141210-ios-visual-audit/evidence.md`; screenshot: `01-task-list-numeric-dates.png`. Saved configuration was preserved.

## Residual risks

Tests, iOS build, and independent simulator visual audit passed. This change has not been released to installed apps.
