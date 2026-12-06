const token = new URLSearchParams(location.search).get('token') || '';
const $ = (id) => document.getElementById(id);
let reflectors = [];
let statusTimer = null;
let lastRunning = false;
let busy = false;
let gestureUnlocked = false;
let roomTouched = false;
let reflectorTouched = false;
let statusLoading = false;

const audio = {
  ctx: null,
  node: null,
  gain: null,
  abort: null,
  running: false,
  muted: false,
  queue: new Float32Array(0),
  pos: 0,
  ratio: 1,
  analyser: null,
  vizData: null,
  vizFrame: null,
};

function api(path, options) {
  const sep = path.includes('?') ? '&' : '?';
  return fetch(path + sep + 'token=' + encodeURIComponent(token), options);
}

async function command(body) {
  const response = await api('/api/command', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  });
  return response.json();
}

function showError(message) {
  $('error').textContent = message || '';
}

async function loadReflectors() {
  const response = await api('/api/reflectors');
  reflectors = await response.json();
  const select = $('reflector');
  select.innerHTML = '';
  for (const reflector of reflectors) {
    const option = document.createElement('option');
    option.value = JSON.stringify({ host: reflector.host, port: reflector.port });
    option.textContent = reflector.name;
    select.appendChild(option);
  }
  if (reflectors.length) await loadRooms(reflectors[0].host, null);
}

async function loadRooms(host, selected) {
  const response = await api('/api/rooms?host=' + encodeURIComponent(host));
  const rooms = await response.json();
  const select = $('room');
  select.innerHTML = '';
  const def = document.createElement('option');
  def.value = 'default';
  def.textContent = 'Default room';
  select.appendChild(def);
  for (const room of rooms) {
    const option = document.createElement('option');
    option.value = String(room.dgid);
    option.textContent = `${room.dgid}  ${room.name}`;
    select.appendChild(option);
  }
  if (selected !== null && selected !== undefined && selected >= 0) {
    select.value = String(selected);
  } else {
    select.value = 'default';
  }
}

function updateToggle() {
  if (busy) return;
  const toggle = $('toggle');
  toggle.textContent = lastRunning ? 'Disconnect' : 'Connect';
  toggle.classList.toggle('primary', !lastRunning);
  toggle.classList.toggle('danger', lastRunning);
}

async function refreshStatus() {
  if (statusLoading) return;
  statusLoading = true;
  try {
    const status = await (await api('/api/status')).json();
    lastRunning = !!status.running;
    const receiving = status.running && status.activity === 'receiving';
    $('status').textContent = receiving ? '● receiving' : '○ idle';
    $('status').className = 'status ' + (receiving ? 'receiving' : 'idle');
    $('source').textContent = status.source || '—';
    updateToggle();
    if (status.host) {
      const match = reflectors.find((r) => r.host === status.host && r.port === status.port);
      if (match) {
        const value = JSON.stringify({ host: match.host, port: match.port });
        if (!reflectorTouched && $('reflector').value !== value) {
          $('reflector').value = value;
          roomTouched = false;
          await loadRooms(match.host, status.dgid);
        } else if (!reflectorTouched && !roomTouched && status.dgid >= 0
                   && $('room').value !== String(status.dgid)) {
          $('room').value = String(status.dgid);
        }
      }
    }
  } catch (error) {
    $('status').textContent = 'offline';
    $('status').className = 'status idle';
  } finally {
    statusLoading = false;
  }
}

async function connect() {
  showError('');
  const value = JSON.parse($('reflector').value || 'null');
  if (!value) { showError('No reflector selected.'); return; }
  if (!audio.running) await startListening();
  const room = $('room').value;
  const result = await command({
    cmd: 'connect', host: value.host, port: value.port,
    room: room === 'default' ? 'default' : Number(room),
  });
  if (result.error) {
    showError(result.error);
  } else {
    reflectorTouched = false;
    roomTouched = false;
  }
}

async function disconnect() {
  await command({ cmd: 'disconnect' });
  stopListening();
}

async function toggleConnection() {
  if (busy) return;
  busy = true;
  const toggle = $('toggle');
  toggle.disabled = true;
  try {
    if (lastRunning) await disconnect();
    else await connect();
  } finally {
    busy = false;
    toggle.disabled = false;
    await refreshStatus();
    updateToggle();
  }
}

function appendPCM(pcm) {
  const add = new Float32Array(pcm.length);
  for (let i = 0; i < pcm.length; i++) add[i] = pcm[i] / 32768;
  const max = 8000 * 2;
  if (audio.queue.length + add.length > max) {
    const drop = audio.queue.length + add.length - max;
    if (drop >= audio.queue.length) {
      audio.queue = new Float32Array(0);
      audio.pos = 0;
    } else {
      audio.queue = audio.queue.subarray(drop);
      audio.pos = Math.max(0, audio.pos - drop);
    }
  }
  const merged = new Float32Array(audio.queue.length + add.length);
  merged.set(audio.queue);
  merged.set(add, audio.queue.length);
  audio.queue = merged;
}

function createProcessor() {
  const ctx = new AudioContext();
  audio.ctx = ctx;
  audio.ratio = 8000 / ctx.sampleRate;
  audio.queue = new Float32Array(0);
  audio.pos = 0;

  const node = ctx.createScriptProcessor(2048, 1, 1);
  node.onaudioprocess = (event) => {
    const out = event.outputBuffer.getChannelData(0);
    let j = 0;
    while (j < out.length) {
      const i = Math.floor(audio.pos);
      if (i + 1 >= audio.queue.length) {
        for (; j < out.length; j++) out[j] = 0;
        audio.queue = new Float32Array(0);
        audio.pos = 0;
        break;
      }
      const f = audio.pos - i;
      out[j++] = audio.queue[i] * (1 - f) + audio.queue[i + 1] * f;
      audio.pos += audio.ratio;
    }
    const consumed = Math.floor(audio.pos);
    if (consumed > 0) {
      audio.queue = audio.queue.subarray(consumed);
      audio.pos -= consumed;
    }
  };

  audio.gain = ctx.createGain();
  audio.gain.gain.value = audio.muted ? 0 : 1;
  audio.analyser = ctx.createAnalyser();
  audio.analyser.fftSize = 1024;
  audio.vizData = new Uint8Array(audio.analyser.fftSize);
  node.connect(audio.gain);
  audio.gain.connect(audio.analyser);
  audio.analyser.connect(ctx.destination);
  audio.node = node;
  resizeVisualizer();
  startVisualizer();
}

async function startListening() {
  if (audio.running) return;
  if (!token) { showError('Open this page from the StringsX QR code.'); return; }
  try {
    createProcessor();
    await audio.ctx.resume();
  } catch (error) {
    showError(error.message);
    return;
  }
  audio.running = true;
  audio.abort = new AbortController();
  streamLoop(audio.abort.signal);
}

async function streamLoop(signal) {
  while (audio.running && !signal.aborted) {
    let leftover = new Uint8Array(0);
    try {
      const response = await fetch('/stream?token=' + encodeURIComponent(token), { signal });
      if (!response.ok || !response.body) throw new Error('stream unavailable');
      const reader = response.body.getReader();
      while (audio.running && !signal.aborted) {
        const { value, done } = await reader.read();
        if (done) break;
        const bytes = new Uint8Array(leftover.length + value.length);
        bytes.set(leftover);
        bytes.set(value, leftover.length);
        const samples = Math.floor(bytes.length / 2);
        if (samples === 0) { leftover = bytes; continue; }
        const pcm = new Int16Array(bytes.buffer, 0, samples);
        appendPCM(pcm);
        leftover = bytes.slice(samples * 2);
      }
    } catch (error) {
      if (signal.aborted) break;
    }
    if (audio.running && !signal.aborted) {
      await new Promise((resolve) => setTimeout(resolve, 800));
    }
  }
}

function stopListening() {
  audio.running = false;
  stopVisualizer();
  if (audio.abort) { audio.abort.abort(); audio.abort = null; }
  if (audio.node) { audio.node.disconnect(); audio.node = null; }
  if (audio.gain) { audio.gain.disconnect(); audio.gain = null; }
  if (audio.ctx) { audio.ctx.close(); audio.ctx = null; }
  audio.queue = new Float32Array(0);
  audio.pos = 0;
}

$('reflector').addEventListener('change', async () => {
  reflectorTouched = true;
  const value = JSON.parse($('reflector').value || 'null');
  if (!value) return;
  await loadRooms(value.host, null);
  if (audio.running) await connect();
});

$('room').addEventListener('change', async () => {
  roomTouched = true;
  if (audio.running) await connect();
});

function resizeVisualizer() {
  const canvas = $('viz');
  if (!canvas) return;
  const dpr = window.devicePixelRatio || 1;
  const rect = canvas.getBoundingClientRect();
  canvas.width = Math.max(1, Math.floor(rect.width * dpr));
  canvas.height = Math.max(1, Math.floor(rect.height * dpr));
  const ctx = canvas.getContext('2d');
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
}

function startVisualizer() {
  if (audio.vizFrame || !audio.analyser) return;
  const loop = () => {
    drawVisualizer();
    audio.vizFrame = requestAnimationFrame(loop);
  };
  audio.vizFrame = requestAnimationFrame(loop);
}

function stopVisualizer() {
  if (audio.vizFrame) cancelAnimationFrame(audio.vizFrame);
  audio.vizFrame = null;
  const canvas = $('viz');
  if (!canvas) return;
  const ctx = canvas.getContext('2d');
  ctx.clearRect(0, 0, canvas.clientWidth, canvas.clientHeight);
}

function drawVisualizer() {
  const canvas = $('viz');
  if (!canvas || !audio.analyser) return;
  const ctx = canvas.getContext('2d');
  const w = canvas.clientWidth;
  const h = canvas.clientHeight;
  if (w < 2 || h < 2) return;
  ctx.clearRect(0, 0, w, h);
  audio.analyser.getByteTimeDomainData(audio.vizData);
  const gradient = ctx.createLinearGradient(0, 0, w, 0);
  gradient.addColorStop(0, '#ff3b2f');
  gradient.addColorStop(0.55, '#ffd23f');
  gradient.addColorStop(1, '#39ff88');
  ctx.fillStyle = gradient;
  const step = 5;
  const bars = Math.floor(w / step);
  for (let i = 0; i < bars; i++) {
    const index = Math.floor((i / bars) * audio.vizData.length);
    const v = (audio.vizData[index] - 128) / 128;
    const amp = Math.min(1, Math.abs(v) * 2);
    const bh = Math.max(2, amp * (h - 8));
    ctx.fillRect(i * step + 1, (h - bh) / 2, 3, bh);
  }
  ctx.fillStyle = 'rgba(255,255,255,.07)';
  ctx.fillRect(0, h / 2, w, 1);
}

window.addEventListener('resize', () => {
  resizeVisualizer();
  if (!audio.running) stopVisualizer();
});

$('toggle').addEventListener('click', toggleConnection);
$('mute').addEventListener('click', () => {
  audio.muted = !audio.muted;
  $('mute').textContent = audio.muted ? 'Unmute' : 'Mute';
  if (audio.gain) audio.gain.gain.value = audio.muted ? 0 : 1;
});

// If the Mac is already connected when this page opens, the first tap
// anywhere unlocks audio without needing a separate Listen button.
window.addEventListener('pointerdown', () => {
  if (audio.ctx && audio.ctx.state === 'suspended') audio.ctx.resume();
  if (!gestureUnlocked && lastRunning && !audio.running) {
    gestureUnlocked = true;
    startListening();
  }
}, true);

document.addEventListener('visibilitychange', () => {
  if (!document.hidden && audio.ctx && audio.ctx.state === 'suspended') {
    audio.ctx.resume();
  }
});

if (!token) {
  showError('Open this page from the StringsX QR code.');
} else {
  loadReflectors().then(refreshStatus).catch((error) => showError(error.message));
  statusTimer = setInterval(refreshStatus, 1000);
}
