# Traktor Mix Library

Jedno repozytorium zawiera stronę pobierania, wydania oraz kod aplikacji Windows i Android.

## Struktura

- `src/`, `Cargo.toml` — odtwarzacz Windows w Rust.
- `android/compose-player/` — aplikacja Android w Kotlinie i Jetpack Compose.
- `index.html` — strona pobierania hostowana przez GitHub Pages.
- `TraktorMixPlayer.exe`, `TraktorMixAndroid.apk` — aktualne pliki do pobrania.

## Budowanie

Windows, z katalogu głównego:

```powershell
cargo build --release
```

Android, z katalogu głównego repozytorium:

```powershell
cd android/compose-player
.\gradlew.bat testDebugUnitTest assembleRelease
```

Budowanie Androida wymaga JDK 17 lub nowszego oraz Android SDK 35. APK wydania jest niepodpisany; do instalacji poza lokalnym buildem należy podpisać go kluczem wydawniczym.
