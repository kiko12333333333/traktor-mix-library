# Traktor Mix Library

Jedno repozytorium zawiera stronę pobierania, wydania oraz kod aplikacji Windows i Android.

## Struktura

- `src/`, `Cargo.toml` — odtwarzacz Windows w Rust.
- `android/compose-player/` — aplikacja Android w Kotlinie i Jetpack Compose.
- `iphone/` — instalowalna PWA dla Safari na iPhonie: streaming, kolejka i sterowanie Media Session.
- `index.html` — strona pobierania hostowana przez GitHub Pages.
- `TraktorMixPlayer.exe`, `TraktorMixAndroid.apk` — aktualne pliki do pobrania.

## iPhone

`iphone/` to wcześniejsza PWA. Otwórz stronę GitHub Pages w Safari i wybierz **Udostępnij → Dodaj do ekranu początkowego**.

Natywny prototyp audio iOS znajduje się w `ios/`. Pobiera katalog z GitHub Release `v1`, a wybrany utwór odtwarza strumieniowo z assetu MP3 przez AVPlayer — bez pobierania całego pliku przed odtworzeniem. Normalny playback nie używa toru efektów; Bass Boost jest opcjonalny i przetwarzany w czasie rzeczywistym przez audio processing tap z filtrami low-pass 320 Hz i 120 Hz oraz miękkim limiterem. Odtwarzacz udostępnia seek i przygotowuje następny utwór z 6-sekundowym, equal-power crossfade'em. Poziom 100% Bass Boost używa wzmocnień z Windowsowego miksu Rust; suwak dochodzi do 150%.

GitHub Actions buduje bezpodpisany plik IPA na macOS po zmianie `ios/` lub ręcznym uruchomieniu workflow. Aby zainstalować go na iPhonie, trzeba podpisać IPA własnym Apple ID, np. Sideloadly; darmowy podpis jest tymczasowy. Nie ma jeszcze testu odsłuchu na fizycznym iPhonie, więc siłę efektu trzeba porównać na urządzeniu.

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
