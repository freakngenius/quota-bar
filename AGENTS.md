# Quota Bar

A Mac app in Swift 6 with no dependencies. `Sources/QuotaCore` holds everything that can be tested without a screen. `Sources/QuotaBar` holds the bar, Settings and the commands.

If the person wants to install the app or connect subscriptions, follow [skills/quota-bar/SKILL.md](skills/quota-bar/SKILL.md).

If you change the code, all of these must pass:

```bash
swift build
swift format lint --strict -r Sources Tests Package.swift
swift test
scripts/build-app.sh
```

- Test with `QUOTABAR_PROFILE=test`, which keeps settings and keys apart from the real ones. `QUOTABAR_PROFILE=test "dist/Quota Bar.app/Contents/MacOS/QuotaBar" --drive /tmp/quota-bar` runs the real windows, prints PASS or FAIL for each check, and saves pictures.
- Never write a key or token to a file, a log or the screen.
- A failed reading shows a gray ring and the reason. It never shows an old number as current.
- Every Polar task costs the person credits, so a check must not start by itself or repeat within a day.
