const RELEASE_API = "https://api.github.com/repos/kiko12333333333/traktor-mix-library/releases/tags/v1";
const STORAGE_KEY = "traktor-iphone-state-v1";

const elements = Object.fromEntries(
  [
    "audio",
    "auto-button",
    "bass-button",
    "bass-note",
    "current-time",
    "duration-time",
    "empty",
    "header-count",
    "list-count",
    "list-title",
    "next-button",
    "now-subtitle",
    "now-title",
    "play-button",
    "previous-button",
    "queue-button",
    "search",
    "seek",
    "shuffle-button",
    "shuffle-player-button",
    "status",
    "tracks",
    "volume",
    "volume-value",
  ].map((id) => [
    id.replace(/-([a-z])/g, (_, letter) => letter.toUpperCase()),
    document.getElementById(id),
  ]),
);

const icon = (path) => `<svg viewBox="0 0 24 24" fill="none" aria-hidden="true">${path}</svg>`;
const icons = {
  next: icon('<path d="M5 5v14l11-7L5 5Z" fill="currentColor"/><path d="M19 5v14" stroke="currentColor" stroke-width="2" stroke-linecap="round"/>'),
  pause: icon('<path d="M7 5h4v14H7zM15 5h4v14h-4z" fill="currentColor"/>'),
  play: icon('<path d="M7 4.8v14.4L19 12 7 4.8Z" fill="currentColor"/>'),
  previous: icon('<path d="M19 5v14L8 12l11-7Z" fill="currentColor"/><path d="M5 5v14" stroke="currentColor" stroke-width="2" stroke-linecap="round"/>'),
  shuffle: icon('<path d="M16 3h5v5M4 20 21 3M21 16v5h-5M4 4l5 5m3 3 9 9" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>'),
  track: icon('<path d="M9 18V5l11-2v13" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/><circle cx="6" cy="18" r="3" stroke="currentColor" stroke-width="1.8"/><circle cx="17" cy="16" r="3" stroke="currentColor" stroke-width="1.8"/>'),
};

let tracks = [];
let queue = [];
let currentTrack = null;
let queueMode = false;
let shuffle = false;
let autoNext = true;
let bassBoost = false;
let bassSupported = false;
let audioContext = null;
let sourceNode = null;
let bassFilter = null;
let bassPeak = null;
let compressor = null;
let saveTimer = 0;
let pendingRestore = null;
let isSeeking = false;

function readableTitle(filename) {
  const stem = filename.replace(/\.[^.]+$/, "");
  const readable = stem
    .replace(/^\d+/, "")
    .replace(/^[.\-_ ]+/, "")
    .replace(/\.-\./g, " - ")
    .replace(/[._]/g, " ")
    .trim()
    .split(/\s+/)
    .join(" ");
  const parts = readable.split(" - ").map((part) => part.trim());
  if (parts.length >= 3 && parts[0].toLowerCase() === "mix" && parts[1].toLowerCase() === "dj") {
    return parts.slice(2).join(" - ") || "Nieznany utwór";
  }
  return (parts.length >= 2 ? parts.slice(1).join(" - ") : readable) || "Nieznany utwór";
}

function formatTime(seconds) {
  if (!Number.isFinite(seconds) || seconds < 0) return "0:00";
  const whole = Math.floor(seconds);
  return `${Math.floor(whole / 60)}:${String(whole % 60).padStart(2, "0")}`;
}

function setStatus(message, isError = false) {
  elements.status.textContent = message;
  elements.status.classList.toggle("error", isError);
}

function saveState() {
  const state = {
    filename: currentTrack?.filename ?? pendingRestore?.filename ?? null,
    position: currentTrack ? elements.audio.currentTime || 0 : pendingRestore?.position || 0,
    shuffle,
    autoNext,
    bassBoost,
    volume: Number(elements.volume.value),
  };
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(state));
  } catch (error) {
    setStatus(`Nie można zapisać ustawień: ${error.message}`, true);
  }
}

function loadState() {
  try {
    const raw = localStorage.getItem(STORAGE_KEY);
    if (!raw) return {};
    const state = JSON.parse(raw);
    return state && typeof state === "object" ? state : {};
  } catch {
    return {};
  }
}

function updateButtons() {
  const playing = !elements.audio.paused && !elements.audio.ended;
  elements.playButton.innerHTML = playing ? icons.pause : icons.play;
  elements.playButton.setAttribute("aria-label", playing ? "Pauza" : "Odtwórz");
  elements.shuffleButton.classList.toggle("active", shuffle);
  elements.shufflePlayerButton.classList.toggle("active", shuffle);
  elements.shuffleButton.setAttribute("aria-pressed", String(shuffle));
  elements.shufflePlayerButton.setAttribute("aria-label", shuffle ? "Tasowanie włączone" : "Tasowanie wyłączone");
  elements.autoButton.classList.toggle("active", autoNext);
  elements.autoButton.textContent = `Auto: ${autoNext ? "ON" : "OFF"}`;
  elements.autoButton.setAttribute("aria-pressed", String(autoNext));
  elements.bassButton.classList.toggle("active", bassBoost);
  elements.bassButton.setAttribute("aria-pressed", String(bassBoost));
  elements.bassButton.setAttribute("aria-label", bassBoost ? "Wyłącz bass boost" : "Włącz bass boost");
  elements.queueButton.classList.toggle("active", queueMode);
  elements.queueButton.setAttribute("aria-pressed", String(queueMode));
  elements.listTitle.textContent = queueMode ? "Następne utwory" : "Wszystkie utwory";
  elements.shuffleButton.setAttribute("aria-label", shuffle ? "Wyłącz tasowanie" : "Włącz tasowanie");
}

function updateNowPlaying() {
  const track = currentTrack;
  elements.nowTitle.textContent = track?.title || "Wybierz utwór";
  elements.nowSubtitle.textContent = track
    ? `Streaming · ${bassBoost ? "Bass boost" : "Stereo"}`
    : "Gotowy";
  if ("mediaSession" in navigator && track) {
    navigator.mediaSession.metadata = new MediaMetadata({
      title: track.title,
      artist: "Traktor Mixy",
      album: "Traktor Mix Library",
      artwork: [
        { src: "./icon-192.png", sizes: "192x192", type: "image/png" },
        { src: "./icon-512.png", sizes: "512x512", type: "image/png" },
      ],
    });
    navigator.mediaSession.playbackState = elements.audio.paused ? "paused" : "playing";
  } else if ("mediaSession" in navigator) {
    navigator.mediaSession.playbackState = "none";
  }
}

function getVisibleTracks() {
  if (queueMode) {
    const needle = elements.search.value.trim().toLocaleLowerCase("pl");
    return queue
      .map((filename) => tracks.find((track) => track.filename === filename))
      .filter((track) => track && (!needle || track.title.toLocaleLowerCase("pl").includes(needle)));
  }
  const needle = elements.search.value.trim().toLocaleLowerCase("pl");
  return tracks.filter((track) => !needle || track.title.toLocaleLowerCase("pl").includes(needle));
}

function renderTracks() {
  const visible = getVisibleTracks();
  elements.tracks.replaceChildren();
  elements.empty.hidden = visible.length > 0;
  elements.listCount.textContent = queueMode
    ? `${queue.length} w kolejce`
    : `${tracks.length} utworów`;
  for (const track of visible) {
    const row = document.createElement("button");
    row.className = `track-row${currentTrack?.filename === track.filename ? " current" : ""}`;
    row.type = "button";
    row.setAttribute("aria-current", currentTrack?.filename === track.filename ? "true" : "false");
    row.innerHTML = `
      <span class="track-art">${icons.track}</span>
      <span>
        <span class="track-title">${escapeHtml(track.title)}</span>
        <span class="track-artist">Traktor Mixy</span>
      </span>
      <span class="track-action" aria-hidden="true">${currentTrack?.filename === track.filename && !elements.audio.paused ? "Ⅱ" : "▶"}</span>
    `;
    row.addEventListener("click", () => playTrack(track, true));
    elements.tracks.append(row);
  }
}

function escapeHtml(value) {
  return value.replace(/[&<>"']/g, (character) => ({
    "&": "&amp;",
    "<": "&lt;",
    ">": "&gt;",
    '"': "&quot;",
    "'": "&#39;",
  })[character]);
}

function rebuildQueue(anchor = currentTrack?.filename) {
  const remaining = tracks.filter((track) => track.filename !== anchor);
  if (shuffle) {
    for (let index = remaining.length - 1; index > 0; index -= 1) {
      const swap = Math.floor(Math.random() * (index + 1));
      [remaining[index], remaining[swap]] = [remaining[swap], remaining[index]];
    }
  } else if (anchor) {
    const anchorIndex = tracks.findIndex((track) => track.filename === anchor);
    const ordered = [...tracks.slice(anchorIndex + 1), ...tracks.slice(0, anchorIndex)];
    remaining.splice(0, remaining.length, ...ordered.filter((track) => track.filename !== anchor));
  }
  queue = remaining.map((track) => track.filename);
  renderTracks();
}

function ensureAudioGraph() {
  if (!bassSupported) return;
  if (audioContext) {
    if (audioContext.state === "suspended") void audioContext.resume();
    return;
  }
  const AudioContextClass = window.AudioContext || window.webkitAudioContext;
  if (!AudioContextClass) {
    elements.bassButton.disabled = true;
    elements.bassNote.textContent = "Bass boost nie jest obsługiwany przez tę przeglądarkę.";
    return;
  }
  try {
    audioContext = new AudioContextClass();
    sourceNode = audioContext.createMediaElementSource(elements.audio);
    bassFilter = audioContext.createBiquadFilter();
    bassFilter.type = "lowshelf";
    bassFilter.frequency.value = 90;
    bassPeak = audioContext.createBiquadFilter();
    bassPeak.type = "peaking";
    bassPeak.frequency.value = 145;
    bassPeak.Q.value = 0.8;
    compressor = audioContext.createDynamicsCompressor();
    compressor.threshold.value = -12;
    compressor.knee.value = 7;
    compressor.ratio.value = 10;
    compressor.attack.value = 0.003;
    compressor.release.value = 0.18;
    sourceNode.connect(bassFilter);
    bassFilter.connect(bassPeak);
    bassPeak.connect(compressor);
    compressor.connect(audioContext.destination);
    updateBassGraph();
  } catch (error) {
    audioContext = null;
    elements.bassButton.disabled = true;
    elements.bassNote.textContent = `Nie można uruchomić obróbki audio: ${error.message}`;
  }
}

function updateBassGraph() {
  if (!bassSupported) return;
  if (!bassFilter || !bassPeak) return;
  bassFilter.gain.setTargetAtTime(bassBoost ? 10 : 0, audioContext.currentTime, 0.08);
  bassPeak.gain.setTargetAtTime(bassBoost ? 4 : 0, audioContext.currentTime, 0.08);
  elements.bassNote.textContent = bassBoost
    ? "Bass boost: Web Audio + kompresor ograniczający przester."
    : "Głośność urządzenia kontrolujesz przyciskami iPhone’a.";
  updateNowPlaying();
}

async function playTrack(track, rebuild = false) {
  if (!track) return;
  const sameTrack = currentTrack?.filename === track.filename;
  if (sameTrack && !elements.audio.paused) {
    elements.audio.pause();
    return;
  }
  if (sameTrack && elements.audio.paused && elements.audio.src) {
    ensureAudioGraph();
    try {
      if (audioContext?.state === "suspended") await audioContext.resume();
      await elements.audio.play();
      setStatus("");
    } catch (error) {
      setStatus(`Nie udało się wznowić utworu: ${error.message}`, true);
    }
    return;
  }

  currentTrack = track;
  if (rebuild) rebuildQueue(track.filename);
  elements.audio.pause();
  if (bassSupported) elements.audio.crossOrigin = "anonymous";
  elements.audio.src = track.url;
  elements.audio.load();
  ensureAudioGraph();
  updateNowPlaying();
  renderTracks();
  setStatus("Łączenie ze strumieniem GitHub…");
  try {
    if (audioContext?.state === "suspended") await audioContext.resume();
    await elements.audio.play();
    setStatus("");
  } catch (error) {
    setStatus(`Nie udało się odtworzyć utworu: ${error.message}`, true);
  }
  saveState();
}

function nextTrack() {
  if (!tracks.length) return;
  if (!queue.length) rebuildQueue();
  const nextFilename = queue.shift();
  const next = tracks.find((track) => track.filename === nextFilename);
  renderTracks();
  if (next) void playTrack(next);
  else {
    currentTrack = null;
    elements.audio.pause();
    updateNowPlaying();
    renderTracks();
  }
}

function previousTrack() {
  if (!tracks.length) return;
  if (elements.audio.currentTime > 3 && currentTrack) {
    elements.audio.currentTime = 0;
    return;
  }
  const currentIndex = tracks.findIndex((track) => track.filename === currentTrack?.filename);
  const previous = tracks[(currentIndex - 1 + tracks.length) % tracks.length];
  if (previous) void playTrack(previous, true);
}

async function loadCatalog() {
  setStatus("Pobieranie listy z GitHub…");
  try {
    const response = await fetch(RELEASE_API, {
      headers: {
        Accept: "application/vnd.github+json",
      },
      cache: "no-cache",
    });
    if (!response.ok) throw new Error(`GitHub odpowiedział HTTP ${response.status}`);
    const release = await response.json();
    tracks = (release.assets || [])
      .filter((asset) =>
        typeof asset.name === "string" &&
        asset.name.toLowerCase().endsWith(".mp3") &&
        typeof asset.browser_download_url === "string" &&
        asset.browser_download_url.startsWith("https://") &&
        Number(asset.size) > 0)
      .sort((left, right) => left.name.localeCompare(right.name, "en", { numeric: true }))
      .map((asset) => ({
        filename: asset.name,
        title: readableTitle(asset.name),
        url: asset.browser_download_url,
      }));
    if (!tracks.length) throw new Error("W wydaniu nie znaleziono plików MP3.");
    const audioAccess = await checkAudioProcessingAccess(tracks[0]);
    bassSupported = audioAccess.supported;
    elements.bassButton.disabled = !bassSupported;
    if (!bassSupported) {
      bassBoost = false;
      elements.bassNote.textContent = audioAccess.message;
      saveState();
    }
    updateButtons();
    elements.headerCount.textContent = `${tracks.length} utworów`;
    const restoreFilename = pendingRestore?.filename;
    const restoreTrack = tracks.find((track) => track.filename === restoreFilename);
    if (restoreTrack) {
      currentTrack = restoreTrack;
      if (bassSupported) elements.audio.crossOrigin = "anonymous";
      elements.audio.src = restoreTrack.url;
      elements.audio.load();
      updateNowPlaying();
    }
    rebuildQueue(restoreFilename || undefined);
    setStatus("");
  } catch (error) {
    elements.headerCount.textContent = "Offline";
    setStatus(`Nie udało się wczytać biblioteki: ${error.message}`, true);
  }
}

async function checkAudioProcessingAccess(track) {
  try {
    const response = await fetch(track.url, {
      headers: { Range: "bytes=0-0" },
      mode: "cors",
      cache: "no-store",
    });
    return {
      supported: response.ok && response.type === "cors",
      message: "Bass boost niedostępny: GitHub nie udostępnia CORS potrzebnego do obróbki audio. Streaming działa bez zmian.",
    };
  } catch (error) {
    return {
      supported: false,
      message: `Nie udało się potwierdzić CORS dla bass boost (${error.message}). Streaming nadal działa bez obróbki audio.`,
    };
  }
}

function installMediaSessionActions() {
  if (!("mediaSession" in navigator)) return;
  const actions = {
    nexttrack: nextTrack,
    pause: () => elements.audio.pause(),
    play: () => void playTrack(currentTrack || tracks[0]),
    previoustrack: previousTrack,
    seekbackward: (details) => {
      elements.audio.currentTime = Math.max(0, elements.audio.currentTime - (details.seekOffset || 10));
    },
    seekforward: (details) => {
      elements.audio.currentTime = Math.min(
        elements.audio.duration || Infinity,
        elements.audio.currentTime + (details.seekOffset || 10),
      );
    },
    seekto: (details) => {
      if (Number.isFinite(details.seekTime)) elements.audio.currentTime = details.seekTime;
    },
  };
  for (const [action, handler] of Object.entries(actions)) {
    try {
      navigator.mediaSession.setActionHandler(action, handler);
    } catch {
      continue;
    }
  }
}

elements.playButton.innerHTML = icons.play;
elements.previousButton.innerHTML = icons.previous;
elements.nextButton.innerHTML = icons.next;
elements.shufflePlayerButton.innerHTML = icons.shuffle;
installMediaSessionActions();

const saved = loadState();
pendingRestore = saved.filename ? { filename: saved.filename, position: Number(saved.position) || 0 } : null;
shuffle = Boolean(saved.shuffle);
autoNext = saved.autoNext !== false;
bassBoost = Boolean(saved.bassBoost);
if (Number.isFinite(saved.volume)) elements.volume.value = String(Math.max(0, Math.min(1, saved.volume)));
elements.audio.volume = Number(elements.volume.value);
elements.volumeValue.textContent = `${Math.round(elements.audio.volume * 100)}%`;
updateButtons();

elements.playButton.addEventListener("click", () => {
  if (!currentTrack) {
    void playTrack(tracks[0]);
  } else if (elements.audio.paused) {
    void playTrack(currentTrack);
  } else {
    elements.audio.pause();
  }
});
elements.previousButton.addEventListener("click", previousTrack);
elements.nextButton.addEventListener("click", nextTrack);
elements.shuffleButton.addEventListener("click", () => {
  shuffle = !shuffle;
  rebuildQueue();
  updateButtons();
  saveState();
});
elements.shufflePlayerButton.addEventListener("click", () => elements.shuffleButton.click());
elements.autoButton.addEventListener("click", () => {
  autoNext = !autoNext;
  updateButtons();
  saveState();
});
elements.queueButton.addEventListener("click", () => {
  queueMode = !queueMode;
  updateButtons();
  renderTracks();
});
elements.bassButton.addEventListener("click", () => {
  if (!bassSupported) return;
  bassBoost = !bassBoost;
  if (currentTrack) ensureAudioGraph();
  updateBassGraph();
  updateButtons();
  saveState();
});
elements.search.addEventListener("input", renderTracks);
elements.volume.addEventListener("input", () => {
  elements.audio.volume = Number(elements.volume.value);
  elements.volumeValue.textContent = `${Math.round(elements.audio.volume * 100)}%`;
  saveState();
});
elements.seek.addEventListener("input", () => {
  isSeeking = true;
  if (Number.isFinite(elements.audio.duration)) {
    elements.currentTime.textContent = formatTime(
      (Number(elements.seek.value) / 1000) * elements.audio.duration,
    );
  }
});
elements.seek.addEventListener("change", () => {
  if (Number.isFinite(elements.audio.duration)) {
    elements.audio.currentTime = (Number(elements.seek.value) / 1000) * elements.audio.duration;
  }
  isSeeking = false;
  saveState();
});

elements.audio.addEventListener("loadedmetadata", () => {
  elements.durationTime.textContent = formatTime(elements.audio.duration);
  if (pendingRestore && currentTrack?.filename === pendingRestore.filename) {
    const restorePosition = Math.min(
      pendingRestore.position,
      Math.max(0, elements.audio.duration - 1),
    );
    elements.audio.currentTime = restorePosition;
    pendingRestore = null;
  }
});
elements.audio.addEventListener("timeupdate", () => {
  const duration = elements.audio.duration;
  const position = elements.audio.currentTime || 0;
  elements.currentTime.textContent = formatTime(position);
  elements.durationTime.textContent = formatTime(duration);
  if (!isSeeking && Number.isFinite(duration) && duration > 0) {
    elements.seek.value = String(Math.round((position / duration) * 1000));
  }
  if (Date.now() - saveTimer > 3000) {
    saveTimer = Date.now();
    saveState();
  }
});
elements.audio.addEventListener("play", () => {
  updateButtons();
  updateNowPlaying();
  renderTracks();
});
elements.audio.addEventListener("pause", () => {
  updateButtons();
  updateNowPlaying();
  renderTracks();
  saveState();
});
elements.audio.addEventListener("ended", () => {
  if (autoNext && queue.length) nextTrack();
  else {
    updateButtons();
    saveState();
  }
});
elements.audio.addEventListener("error", () => {
  const error = elements.audio.error;
  const reason = error?.code === MediaError.MEDIA_ERR_SRC_NOT_SUPPORTED
    ? "Format lub źródło nie jest obsługiwane przez Safari."
    : "Nie można pobrać strumienia. Sprawdź połączenie i spróbuj ponownie.";
  setStatus(reason, true);
});
window.addEventListener("pagehide", saveState);
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "hidden") saveState();
});

if ("serviceWorker" in navigator && location.protocol !== "file:") {
  navigator.serviceWorker.register("./sw.js").catch((error) => {
    setStatus(`Tryb offline strony niedostępny: ${error.message}`, true);
  });
}

void loadCatalog();
