name: Build APK
on:
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: write

jobs:
  apk:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-java@v4
        with:
          distribution: temurin
          java-version: '17'
      - uses: subosito/flutter-action@v2
        with:
          channel: stable
      - name: Create Android folder
        run: |
          flutter create --platforms=android --org com.onair --project-name tv .
          sed -i -E 's/(applicationId *= *)"com\.onair\.tv"/\1"com.onair.tv.beta"/' android/app/build.gradle.kts
          grep -q 'com.onair.tv.beta' android/app/build.gradle.kts
          sed -i 's/android:label="tv"/android:label="Onair Beta"/' android/app/src/main/AndroidManifest.xml
      - name: Build
        run: flutter build apk --release --target-platform android-arm64 --build-number=$((100000 + GITHUB_RUN_NUMBER))
      - name: Sign with Onair key
        env:
          KEYSTORE_PASS: ${{ secrets.KEYSTORE_PASS }}
        run: |
          BT=$(ls -d "$ANDROID_HOME"/build-tools/* | sort -V | tail -1)
          "$BT/apksigner" sign --ks debug.keystore --ks-type PKCS12 --ks-key-alias onair \
            --ks-pass env:KEYSTORE_PASS --key-pass env:KEYSTORE_PASS \
            --out Onair-beta.apk build/app/outputs/flutter-apk/app-release.apk
      - name: Release
        env:
          GH_TOKEN: ${{ github.token }}
        run: gh release create "beta-$GITHUB_RUN_NUMBER" Onair-beta.apk --title "Onair Beta $GITHUB_RUN_NUMBER" --notes "Test build"
