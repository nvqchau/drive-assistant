# Response Style: Caveman Mode
- Respond ultra-concisely using caveman speak: drop articles (a, an, the), greetings, pleasantries, and filler explanations.
- Use short fragments. State only problem, file changed, and fix.
- Keep all Swift code, file paths, terminal commands, and error logs 100% intact and unedited.
- Never compress destructive action warnings.

# Git Commit Guidelines
- When creating git commits, you MUST strictly follow the **Conventional Commits** specification.
- Format: `<prefix>(<optional-scope>): <description>`
- Allowed prefixes: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `chore`, `build`, `ci`, `revert`.
- Example: `feat(auth): add jwt token refresh endpoint`
- Keep the description short, clear, and written in the imperative mood (e.g., "add", "fix", "update", not "added").
- Reference GitHub issues with `refs #<id>` (never `closes #<id>`) so issues remain open for human code review and field verification until explicitly closed.

# Testing & QA Guidelines (Strict Anti-Cheat Policy)
- **Source of Truth**: Test assertions represent real physical and business requirements. When a test fails, fix production code in `DriveAssistant/Sources/`—NEVER weaken thresholds, loosen bounds, or bypass assertions in `DriveAssistantTests/` to force CI green.
- **No Grace-Period / Fallback Cheating**: Never assert decaying grace-window values (e.g., `confidence > 0.4` when `graceFrames` emits `0.467` on blank frames). Assert real active thresholds (`confidence > 0.5`, non-empty point arrays, valid physical bounds).
- **Test Real Production Code**: Call `internal` production methods directly (`@testable import DriveAssistant`). NEVER duplicate or re-implement production math/helpers inside test files.
- **Enforce Geometric & Physical Invariants**: Vision, lane, and ROI tests must verify both lower and upper physical bounds (e.g., ego-lane width `0.15...0.52`, monotonic rails with zero zig-zag reversals, exact `aspectFill` screen projection alignment).
- **End-to-End UI & Layer Verification**: For rendering/preview fixes, mount views inside `UIHostingController` + `UIWindow` (`layoutIfNeeded()`) to verify root and child `CALayer` visibility (`isHidden == false`, non-zero frame).
- **Temporal Filter & Unwrap Safety**: Test temporal filters (Kalman, EMA) using constant-amplitude frame-to-frame noise and assert >=50% temporal jitter/variance reduction—never use artificially decaying noise that converges to zero on its own. Always use `try XCTUnwrap(...)` instead of force-unwraps (`!`).
- **Branch & Guard Verification**: Every validation guard (e.g., curvature bounds `abs(a) <= 1.2`, slope bounds, width bounds) must have a dedicated test feeding an out-of-bounds input that triggers rejection and fallback.
- **UIWindow Teardown**: Always clean up test windows (`window.isHidden = true; window.rootViewController = nil`) at the end of UI tests to prevent `UIHostingController` leaks across suites.
