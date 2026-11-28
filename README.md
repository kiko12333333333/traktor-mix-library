# Traktor Mix Library

Jedno repozytorium zawiera stronę pobierania, wydania oraz kod aplikacji Windows i Android.

## Struktura

- `src/`, `Cargo.toml` — odtwarzacz Windows w Rust.
- `android/compose-player/` — aplikacja Android w Kotlinie i Jetpack Compose.
- `iphone/` — instalowalna PWA dla Safari na iPhonie: streaming, kolejka i sterowanie Media Session.
- `index.html` — strona pobierania hostowana przez GitHub Pages.
- `TraktorMixPlayer.exe`, `TraktorMixAndroid.apk` — aktualne pliki do pobrania.

## iPhone

Otwórz stronę GitHub Pages w Safari i wybierz **Udostępnij → Dodaj do ekranu początkowego**. PWA streamuje pliki MP3 z GitHub Releases i nie wymaga App Store ani konta Apple Developer.

Ograniczenia iOS: PWA nie udostępnia natywnego interfejsu CarPlay. Odtwarzanie przez Bluetooth korzysta ze zwykłego wyjścia audio iPhone’a. Bass boost wymaga CORS dla plików audio; jeśli źródło go nie udostępnia, przycisk efektu zostaje wyłączony, a bezpośredni streaming nadal działa.

## Android

APK pobiera katalog i streamuje utwory z assetów MP3 w GitHub Release `v1`; pliki MP3 nie są dołączone do APK ani repozytorium.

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
