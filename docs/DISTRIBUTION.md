# Signing and notarization

The release workflow builds a universal `arm64` and `x86_64` app. Until an Apple Developer ID is available, it ad-hoc signs every build with the same explicit designated requirement from `Config/FadeOut.requirements`. This keeps the identity macOS records for privacy approval stable across updates, while avoiding an untrusted self-signed certificate. Releases are not notarized, so users still receive Gatekeeper's first-install warning.

## In-app updates

Fade Out checks the repository's latest GitHub Release directly, using an ephemeral session that bypasses local and remote URL caches so devices resolve the current release rather than a stale redirect. A release is updateable when its tag contains a newer semantic version and it includes a DMG whose name ends in `-universal.dmg`. The app downloads that DMG, verifies its HTTP response, bundle identifier, version, and code-signing integrity, then installs and relaunches itself. No appcast or Sparkle key is required.

Each release also includes `FadeOut-latest-universal.dmg`. The website links to GitHub's `/releases/latest/download/` endpoint for this asset so the browser downloads the DMG directly instead of opening the release page.

Tag releases with an increasing version such as `v1.3.4`. The version in the app bundle must match the tag without the leading `v`.

For distribution, configure an Apple Developer ID Application certificate in CI, build with the `Developer ID` signing identity and hardened runtime, then submit the ZIP with `xcrun notarytool submit --wait`. Staple the resulting ticket with `xcrun stapler staple FadeOut.app`, verify with `spctl --assess --type execute -v FadeOut.app`, and create the final ZIP from the stapled app. Keep credentials in encrypted repository secrets. Do not publish a download as signed until verification succeeds.

Do not change the bundle identifier or `Config/FadeOut.requirements` between releases. A change creates a new privacy identity and causes macOS to ask again. If Fade Out moves to Apple Developer ID later, expect one final privacy approval when the signing identity changes.

The generated DMG contains both `FadeOut.app` and an `Applications` shortcut so installation is a standard drag-and-drop operation.

The bundle identifier is `com.howldev.fadeout`. Use it unchanged for the app, permission state, and launch-at-login registration. The audio capture usage string is in `Info.plist`.
