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

Natywny prototyp audio iOS znajduje się w `ios/`. Pobiera katalog z GitHub Release `v1`, a wybrany utwór odtwarza strumieniowo z assetu MP3 przez AVPlayer — bez pobierania całego pliku przed odtworzeniem. Normalne odtwarzanie przekazuje zdalny asset bezpośrednio do AVPlayer; ścieżka audio jest ładowana osobno tylko dla opcjonalnego Bass Boost. Aplikacja używa sesji audio `.playback` i deklaruje background mode `audio`, więc AVPlayer może kontynuować odtwarzanie przy zablokowanym ekranie. Zegar AVPlayer steruje postępem i crossfade także bez aktywnego interfejsu. Ekran blokady i słuchawki obsługują tytuł, play/pause, poprzedni/następny i przewijanie. Każdy strumień efektu ma własny stan DSP, aby crossfade nie mieszał historii filtrów. Tor obejmuje filtr górnoprzepustowy 28 Hz, mono basu poniżej 120 Hz, korekcję półkowymi i parametrycznymi filtrami, generowanie harmonicznych, kompresję i miękki limiter próbek z sufitem ok. -1 dBFS. To nie jest limiter true-peak ani gwarancja ochrony głośnika; zachowanie zależy od kodeka, wyjścia i urządzenia. Interfejs pokazuje maksymalną redukcję poziomu w ostatnim bloku audio. Głośność reguluje użytkownik przyciskami iPhone'a. Odtwarzacz oferuje seek, losową kolejkę, poprzedni/następny utwór i tryby powtarzania: wyłączone, cała kolejka lub jeden utwór. Przygotowuje następny utwór z 6-sekundowym, equal-power crossfade'em.

GitHub Actions uruchamia offline testy DSP i buduje bezpodpisany plik IPA na macOS po zmianie `ios/` lub ręcznym uruchomieniu workflow. Testy mierzą odpowiedź basu i środka, redukcję basu w przeciwfazie oraz szczyt próbek; nie zastępują odsłuchu na iPhonie ani pomiaru true-peak. Aby zainstalować IPA na iPhonie, trzeba podpisać je własnym Apple ID, np. Sideloadly; darmowy podpis jest tymczasowy.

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
