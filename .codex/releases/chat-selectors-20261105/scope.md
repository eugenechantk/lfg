# Shared Chat selector release

Commit all intentional changes on main and build a new iOS TestFlight release from that exact commit. Include the shared Chat/Session More controls and numeric dates beneath task times. Keep existing version train 1.4.1.

Create separate commits for each feature with its tests, spec and reproducible fixture where applicable. Reuse the completed Core, build and independent native audit results. Build and upload with the existing Fastlane/match lane from an isolated checkout. Verify IPA metadata, VALID processing, highest train and IN_BETA_TESTING before reporting availability.

The previous improvement-log digest is current; no new logs need consolidation. Do not delete logs or change global guidance. Preserve local generated evidence, profiling output, tooling bundles, source copies and release state outside Git. Existing untracked paths retain the prior classification, supplemented by the new generated test/build logs. Private signing and host access files stay ignored.

No Git push, server restart or desktop installation was requested.
