# Onair-Flutter

Onair Flutter/Dart rebuild (parity with the old app; Sports deferred).
Package/applicationId: `com.onair.tv.beta`, label "Onair Beta".
No API keys in the app — key routes go through the Cloudflare Workers
(`onair-ai`, `onair-sport-live`); see `../../worker/README.md` for the
merge/deploy guide. Nothing here is phone-proven until Ruposh tests a
built APK.

## Layout (flat, workflow-assembled)

- `lib/*.dart` (31 files) and `pubspec.yaml` stay in place;
  `flutter create --platforms=android --org com.onair --project-name tv .`
  in `.github/workflows/build.yml` generates `android/` around them.
- Root `*.kt` (BrowserActivity, Chat, Downloads, DownloadService,
  MainActivity, PlayerActivity) are copied by the workflow to
  `android/app/src/main/kotlin/com/onair/tv/`.
- `ic_launcher.png` is copied into every `res/mipmap-*/`.
- Assets bundled via `pubspec.yaml`: `playlist.gz`, `mlcat.js`,
  `sitecat.js`, `newcat.js`, `newcat2.js`, `indian-logos.js`
  (catalogues; JAV revised 85,690 rows / 92,055 sources).
- `debug.keystore` signs the release APK in the workflow
  (secret name only: `KEYSTORE_PASS`). Do not share it.

## Known wiring still owed (Ruposh)

1. `AndroidManifest.xml` (root) is checked in but **inert** until the
   workflow copies it over the generated manifest after
   `flutter create` and drops the duplicate sed lines:
   `cp AndroidManifest.xml android/app/src/main/AndroidManifest.xml`.
   Until then the sed-built manifest rules (it lacks
   `WRITE_EXTERNAL_STORAGE maxSdkVersion=28`).
2. **google-services**: no `google-services.json` and no
   `com.google.gms.google-services` plugin in the workflow, so
   Chat/Community login/My Shows sync stay honestly off. To enable:
   supply `google-services.json` for `com.onair.tv.beta` via a GitHub
   secret, workflow writes `android/app/google-services.json` and
   applies the plugin. Never commit the json.
3. Worker routes `/ai`, `/manga-ocr`, `/community/upload`, `/yt/*`
   are not deployed yet; the app falls back honestly (see worker
   README merge guide — merge into the live Workers, never replace).
