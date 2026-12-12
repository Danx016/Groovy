const express = require('express');
const router = express.Router();
const path = require('path');
const fs = require('fs');
const { spawn } = require('child_process');

// In-memory stream cache: videoId/songId -> { ts, data }
const streamCache = new Map();
const STREAM_CACHE_TTL = 5.5 * 60 * 60 * 1000; // 5.5 hours
const MAX_CACHE_ENTRIES = 3000;
const CACHE_FILE = path.resolve(__dirname, '../temp_downloads/stream_cache.json');
let cacheSaveTimer = null;

// Song ID to Video ID map (for Deezer dz_..., etc.): songId -> videoId
const songToVideoMap = new Map();

function buildCachePayload() {
  const now = Date.now();
  const streams = [];
  for (const [k, v] of streamCache.entries()) {
    if (now - v.ts < STREAM_CACHE_TTL && v.data?.url && !isStreamUrlExpired(v.data.url)) {
      streams.push([k, v]);
    }
  }
  const songToVideo = Array.from(songToVideoMap.entries()).slice(-MAX_CACHE_ENTRIES);
  return JSON.stringify({ streams, songToVideo });
}

function saveStreamCacheSync() {
  try {
    const dir = path.dirname(CACHE_FILE);
    if (!fs.existsSync(dir)) fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(CACHE_FILE, buildCachePayload());
  } catch (_) {}
}

function scheduleCacheSave() {
  if (cacheSaveTimer) return;
  cacheSaveTimer = setTimeout(() => {
    cacheSaveTimer = null;
    try {
      const dir = path.dirname(CACHE_FILE);
      if (!fs.existsSync(dir)) fs.mkdirSync(dir, { recursive: true });
      fs.writeFile(CACHE_FILE, buildCachePayload(), () => {});
    } catch (_) {}
  }, 5000);
}

function loadStreamCacheFromDisk() {
  try {
    if (!fs.existsSync(CACHE_FILE)) return;
    const raw = fs.readFileSync(CACHE_FILE, 'utf8');
    const parsed = JSON.parse(raw);
    const entries = Array.isArray(parsed) ? parsed : (Array.isArray(parsed?.streams) ? parsed.streams : []);
    const now = Date.now();
    for (const [k, v] of entries) {
      if (v && now - v.ts < STREAM_CACHE_TTL && v.data?.url && !isStreamUrlExpired(v.data.url)) {
        streamCache.set(k, v);
      }
    }
    if (Array.isArray(parsed?.songToVideo)) {
      for (const [sid, vid] of parsed.songToVideo) {
        if (sid && vid) songToVideoMap.set(sid, vid);
      }
    }
    console.log(`[StreamCache] Loaded ${streamCache.size} warm streams and ${songToVideoMap.size} ID mappings from disk`);
  } catch (_) {}
}

function setStreamCache(key, data) {
  if (streamCache.size >= MAX_CACHE_ENTRIES) {
    const oldestKey = streamCache.keys().next().value;
    if (oldestKey !== undefined) streamCache.delete(oldestKey);
  }
  streamCache.set(key, { ts: Date.now(), data });
  scheduleCacheSave();
}

function isStreamUrlExpired(url) {
  try {
    const u = new URL(url);
    const exp = parseInt(u.searchParams.get('expire') || '', 10);
    if (!Number.isNaN(exp)) {
      const nowSec = Math.floor(Date.now() / 1000);
      return nowSec >= exp - 180;
    }
  } catch (_) {}
  return false;
}

// In-flight deduplication: key -> Promise
const inFlight = new Map();

// Find yt-dlp path
function getYtDlpPath() {
  const candidates = [
    '/usr/local/bin/yt-dlp',
    '/usr/bin/yt-dlp',
    path.resolve(__dirname, '../yt-dlp'),
    path.resolve(__dirname, './yt-dlp'),
    'yt-dlp',
  ];
  for (const p of candidates) {
    if (fs.existsSync(p)) return p;
  }
  return 'yt-dlp';
}

const ytDlpPath = getYtDlpPath();

// Find cookies.txt
function getCookiesPath() {
  const candidates = [
    '/home/ubuntu/Groovy/groovy-backend/routes/cookies.txt',
    path.resolve(__dirname, 'cookies.txt'),
    path.resolve(__dirname, '../cookies.txt'),
    '/home/ubuntu/Groovy/cookies.txt',
    '/home/ubuntu/cookies.txt',
  ];
  for (const c of candidates) {
    if (fs.existsSync(c)) return c;
  }
  return null;
}

const cookiesPath = getCookiesPath();
loadStreamCacheFromDisk();

/**
 * Clean ID helper
 */
function cleanVideoId(rawId) {
  if (!rawId) return '';
  return String(rawId)
    .replace('ytmusic://', '')
    .replace('yt_', '')
    .trim();
}

/**
 * Resolve video ID for non-YouTube ID using YouTube Music Innertube search
 */
async function resolveVideoId(songId, title, artist) {
  const clean = cleanVideoId(songId);
  if (/^[a-zA-Z0-9_-]{11}$/.test(clean)) {
    return clean;
  }

  if (songToVideoMap.has(songId)) {
    return songToVideoMap.get(songId);
  }

  // Construct search query
  let query = (title || '').trim();
  if (artist && artist !== 'Unknown Artist') {
    query = `${query} ${artist}`.trim();
  }
  if (!query) query = clean;

  try {
    const searchBody = JSON.stringify({
      context: {
        client: {
          clientName: 'WEB_REMIX',
          clientVersion: '1.20240101.01.00',
        },
      },
      query: query,
      params: 'EgWKAQIIAWoKEAUQAxAEEAkQBQ==',
    });

    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 2500);
    const resp = await fetch('https://music.youtube.com/youtubei/v1/search', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
        'Origin': 'https://music.youtube.com',
        'Referer': 'https://music.youtube.com/',
      },
      body: searchBody,
      signal: controller.signal,
    });
    clearTimeout(timeout);

    if (resp.ok) {
      const json = await resp.json();
      const sections = json?.contents?.tabbedSearchResultsRenderer?.tabs?.[0]?.tabRenderer?.content?.sectionListRenderer?.contents || [];
      for (const sec of sections) {
        const shelf = sec?.musicShelfRenderer || sec?.musicCardShelfRenderer;
        const contents = shelf?.contents || [];
        for (const item of contents) {
          const flex = item?.musicResponsiveListItemRenderer;
          const titleRuns = flex?.flexColumns?.[0]?.musicResponsiveListItemFlexColumnRenderer?.text?.runs || [];
          const itemTitle = (titleRuns[0]?.text || '').toLowerCase();
          const origLower = (title || '').toLowerCase();
          const blocked = ['cover', 'karaoke', 'parodia', 'parody', 'instrumental', '8d', 'slowed', 'nightcore', 'ai cover', 'ia cover'];
          if (blocked.some((b) => !origLower.includes(b) && itemTitle.includes(b))) {
            continue;
          }
          const navEndpoint = flex?.overlay?.musicItemThumbnailOverlayRenderer?.content?.musicPlayButtonRenderer?.playNavigationEndpoint;
          const vid = navEndpoint?.watchEndpoint?.videoId;
          if (vid && /^[a-zA-Z0-9_-]{11}$/.test(vid)) {
            if (songToVideoMap.size >= MAX_CACHE_ENTRIES) {
              const oldest = songToVideoMap.keys().next().value;
              if (oldest !== undefined) songToVideoMap.delete(oldest);
            }
            songToVideoMap.set(songId, vid);
            return vid;
          }
        }
      }
    }
  } catch (_) {}

  // Fallback: fast search via yt-dlp --get-id
  try {
    const vid = await new Promise((resolve) => {
      const searchArgs = ['--get-id', '--no-warnings', '--no-playlist'];
      if (cookiesPath) searchArgs.push('--cookies', cookiesPath);
      searchArgs.push(`ytsearch1:${query}`);
      const proc = spawn(ytDlpPath, searchArgs);
      let out = '';
      const t = setTimeout(() => {
        try { proc.kill('SIGKILL'); } catch (_) {}
        resolve('');
      }, 8000);
      proc.stdout.on('data', d => out += d);
      proc.on('close', () => {
        clearTimeout(t);
        const trimmed = out.trim();
        const match = trimmed.match(/[a-zA-Z0-9_-]{11}/);
        resolve(match ? match[0] : '');
      });
      proc.on('error', () => {
        clearTimeout(t);
        resolve('');
      });
    });
    if (vid) {
      songToVideoMap.set(songId, vid);
      return vid;
    }
  } catch (_) {}

  return '';
}

const VENV_PYTHON = path.resolve(__dirname, '../.venv311/bin/python');
const WORKER_SCRIPT = path.resolve(__dirname, '../scripts/yt_stream_worker.py');
const HAS_PERSISTENT_WORKER = fs.existsSync(VENV_PYTHON) && fs.existsSync(WORKER_SCRIPT);
const WORKER_POOL_SIZE = 2;

class YtWorkerPool {
  constructor(size) {
    this.size = size;
    this.workers = [];
    this.queue = [];
    this.reqSeq = 0;
    this.shuttingDown = false;
    if (HAS_PERSISTENT_WORKER) {
      for (let i = 0; i < size; i++) this._spawnWorker();
    }
  }

  _spawnWorker() {
    if (this.shuttingDown) return null;
    const proc = spawn(VENV_PYTHON, ['-u', WORKER_SCRIPT], { stdio: ['pipe', 'pipe', 'pipe'] });
    const worker = { proc, busy: false, pending: null, buffer: '' };

    proc.stdout.on('data', (chunk) => {
      worker.buffer += chunk.toString('utf8');
      let nl;
      while ((nl = worker.buffer.indexOf('\n')) !== -1) {
        const line = worker.buffer.slice(0, nl).trim();
        worker.buffer = worker.buffer.slice(nl + 1);
        if (!line || !worker.pending) continue;
        try {
          const msg = JSON.parse(line);
          if (msg.id === worker.pending.id) {
            const p = worker.pending;
            worker.pending = null;
            worker.busy = false;
            clearTimeout(p.timer);
            if (msg.ok && msg.data?.url) {
              p.resolve(msg.data);
            } else {
              p.reject(new Error(msg.error || 'Worker extraction failed'));
            }
            this._drain();
          }
        } catch (err) {
          // Ignore malformed stdout line
        }
      }
    });

    proc.on('exit', () => {
      const idx = this.workers.indexOf(worker);
      if (idx !== -1) this.workers.splice(idx, 1);
      if (worker.pending) {
        const p = worker.pending;
        worker.pending = null;
        clearTimeout(p.timer);
        p.reject(new Error('Worker exited unexpectedly'));
      }
      if (!this.shuttingDown) {
        setTimeout(() => this._spawnWorker(), 500);
      }
    });

    this.workers.push(worker);
    return worker;
  }

  _drain() {
    while (this.queue.length > 0) {
      const idle = this.workers.find((w) => !w.busy);
      if (!idle) break;
      const job = this.queue.shift();
      this._dispatch(idle, job);
    }
  }

  _dispatch(worker, job) {
    worker.busy = true;
    const id = ++this.reqSeq;
    const timer = setTimeout(() => {
      if (worker.pending && worker.pending.id === id) {
        worker.pending = null;
        worker.busy = false;
        try { worker.proc.kill('SIGKILL'); } catch (_) {}
        job.reject(new Error('Persistent worker timed out (10s)'));
        this._drain();
      }
    }, 10000);

    worker.pending = { id, resolve: job.resolve, reject: job.reject, timer };
    worker.proc.stdin.write(JSON.stringify({ id, videoId: job.videoId }) + '\n');
  }

  extract(videoId) {
    if (!HAS_PERSISTENT_WORKER) {
      return Promise.reject(new Error('Persistent worker unavailable'));
    }
    return new Promise((resolve, reject) => {
      const job = { videoId, resolve, reject };
      const idle = this.workers.find((w) => !w.busy);
      if (idle) {
        this._dispatch(idle, job);
      } else {
        this.queue.push(job);
      }
    });
  }

  shutdown() {
    this.shuttingDown = true;
    for (const w of this.workers) {
      try { w.proc.kill('SIGTERM'); } catch (_) {}
    }
  }
}

const workerPool = new YtWorkerPool(WORKER_POOL_SIZE);

/**
 * Extract audio stream info via persistent Python worker pool, with CLI fallback
 */
async function extractFastOrYtDlp(videoId) {
  if (HAS_PERSISTENT_WORKER) {
    try {
      return await workerPool.extract(videoId);
    } catch (err) {
      console.warn(`[StreamWorker] Fallback to CLI for ${videoId}: ${err.message}`);
    }
  }
  return extractStreamInfo(videoId);
}

/**
 * Extract audio stream info via yt-dlp
 */
function extractStreamInfo(videoId) {
  return new Promise((resolve, reject) => {
    const args = [
      '-j',
      '-f', '140/251/ba/bestaudio',
      '--no-playlist',
      '--no-warnings',
      '--no-check-certificates',
      '--skip-download',
      '--extractor-args', 'youtube:player_skip=configs',
    ];

    if (cookiesPath) {
      args.push('--cookies', cookiesPath);
    }

    args.push(`https://www.youtube.com/watch?v=${videoId}`);

    const child = spawn(ytDlpPath, args);
    let stdout = '';
    let stderr = '';

    const timer = setTimeout(() => {
      try { child.kill('SIGKILL'); } catch (_) {}
      reject(new Error('yt-dlp extraction timed out (9s)'));
    }, 9000);

    child.stdout.on('data', chunk => stdout += chunk);
    child.stderr.on('data', chunk => stderr += chunk);

    child.on('close', code => {
      clearTimeout(timer);
      if (code === 0 && stdout.trim()) {
        try {
          const data = JSON.parse(stdout.trim());
          const streamUrl = data.url;
          if (!streamUrl) {
            return reject(new Error('No stream URL found in yt-dlp output'));
          }

          const rawHeaders = data.http_headers || {};
          const headers = {
            'User-Agent': rawHeaders['User-Agent'] || 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
            'Origin': 'https://www.youtube.com',
            'Referer': 'https://www.youtube.com/',
          };

          resolve({
            videoId: videoId,
            url: streamUrl,
            headers: headers,
            ext: data.ext || 'webm',
            title: data.title || '',
            duration: data.duration || 0,
          });
        } catch (err) {
          reject(new Error(`Failed to parse yt-dlp JSON: ${err.message}`));
        }
      } else {
        reject(new Error(`yt-dlp failed (code ${code}): ${stderr.slice(0, 200)}`));
      }
    });

    child.on('error', err => {
      clearTimeout(timer);
      reject(err);
    });
  });
}

/**
 * GET /api/stream/resolve
 * Ultra-fast audio stream resolution with in-memory caching and request deduplication
 */
router.get('/resolve', async (req, res) => {
  const rawId = req.query.id;
  const title = req.query.title;
  const artist = req.query.artist;
  const forceRefresh = req.query.forceRefresh === '1' || req.query.forceRefresh === 'true';

  if (!rawId && !title) {
    return res.status(400).json({ success: false, error: 'id o title es requerido' });
  }

  const cacheKey = rawId ? cleanVideoId(rawId) : `${title}_${artist || ''}`.toLowerCase();

  // 1. Check in-memory cache (< 5ms)
  if (!forceRefresh && streamCache.has(cacheKey)) {
    const cached = streamCache.get(cacheKey);
    if (Date.now() - cached.ts < STREAM_CACHE_TTL && !isStreamUrlExpired(cached.data?.url)) {
      res.set('X-Cache', 'HIT');
      return res.json({
        success: true,
        ...cached.data,
        cached: true,
      });
    } else {
      streamCache.delete(cacheKey);
    }
  }

  // 2. In-flight deduplication
  if (inFlight.has(cacheKey)) {
    try {
      const data = await inFlight.get(cacheKey);
      res.set('X-Cache', 'HIT-INFLIGHT');
      return res.json({
        success: true,
        ...data,
        cached: true,
      });
    } catch (err) {
      // In-flight failed, fall through to retry
    }
  }

  // 3. Resolve stream
  const promise = (async () => {
    let videoId = cleanVideoId(rawId);
    if (!/^[a-zA-Z0-9_-]{11}$/.test(videoId)) {
      videoId = await resolveVideoId(rawId || cacheKey, title, artist);
    }

    if (!videoId || !/^[a-zA-Z0-9_-]{11}$/.test(videoId)) {
      throw new Error(`No se pudo resolver videoId para "${title || rawId}"`);
    }

    // Check cache by videoId
    if (!forceRefresh && streamCache.has(videoId)) {
      const cached = streamCache.get(videoId);
      if (Date.now() - cached.ts < STREAM_CACHE_TTL && !isStreamUrlExpired(cached.data?.url)) {
        return cached.data;
      }
      streamCache.delete(videoId);
    }

    const info = await extractFastOrYtDlp(videoId);
    setStreamCache(videoId, info);
    if (cacheKey !== videoId) {
      setStreamCache(cacheKey, info);
    }
    return info;
  })();

  inFlight.set(cacheKey, promise);

  try {
    const data = await promise;
    res.set('X-Cache', 'MISS');
    return res.json({
      success: true,
      ...data,
      cached: false,
    });
  } catch (err) {
    return res.status(500).json({
      success: false,
      error: err.message,
    });
  } finally {
    inFlight.delete(cacheKey);
  }
});

/**
 * Background pre-warm helper for internal routes (history, favorites, startup) and /prewarm
 */
async function prewarmTracks(tracks) {
  if (!Array.isArray(tracks) || tracks.length === 0) return;

  const queue = [];
  const seen = new Set();
  for (const item of tracks) {
    const rawId = typeof item === 'string' ? item : item?.id;
    const title = typeof item === 'object' ? item?.title : '';
    const artist = typeof item === 'object' ? item?.artist : '';
    if (!rawId && !title) continue;
    const key = rawId ? cleanVideoId(rawId) : `${title}_${artist || ''}`.toLowerCase();
    if (!key || seen.has(key)) continue;
    seen.add(key);

    const c = streamCache.get(key);
    if (c && Date.now() - c.ts < STREAM_CACHE_TTL && !isStreamUrlExpired(c.data?.url)) continue;
    if (inFlight.has(key)) continue;
    queue.push({ key, rawId, title, artist });
  }

  if (queue.length === 0) return;

  const workers = Array.from({ length: Math.min(WORKER_POOL_SIZE, queue.length) }, async () => {
    while (queue.length > 0) {
      const item = queue.shift();
      if (!item || inFlight.has(item.key)) continue;
      const p = (async () => {
        let vid = cleanVideoId(item.rawId);
        if (!/^[a-zA-Z0-9_-]{11}$/.test(vid)) {
          vid = await resolveVideoId(item.rawId || item.key, item.title, item.artist);
        }
        if (!vid || !/^[a-zA-Z0-9_-]{11}$/.test(vid)) return null;
        const cachedVid = streamCache.get(vid);
        if (cachedVid && Date.now() - cachedVid.ts < STREAM_CACHE_TTL && !isStreamUrlExpired(cachedVid.data?.url)) {
          if (item.key !== vid) setStreamCache(item.key, cachedVid.data);
          return cachedVid.data;
        }
        const info = await extractFastOrYtDlp(vid);
        setStreamCache(vid, info);
        if (item.key !== vid) setStreamCache(item.key, info);
        return info;
      })();
      inFlight.set(item.key, p);
      try {
        await p;
      } catch (_) {
      } finally {
        inFlight.delete(item.key);
      }
    }
  });
  await Promise.all(workers);
}

/**
 * POST /api/stream/prewarm
 * Returns already-cached streams immediately (200) and pre-warms missing ones in background
 */
router.post('/prewarm', (req, res) => {
  const rawIds = Array.isArray(req.body?.ids) ? req.body.ids : [];
  const validIds = rawIds
    .map((id) => cleanVideoId(id))
    .filter((id) => /^[a-zA-Z0-9_-]{11}$/.test(id))
    .slice(0, 12);

  const streams = {};
  const missing = [];

  for (const id of validIds) {
    const c = streamCache.get(id);
    if (c && Date.now() - c.ts < STREAM_CACHE_TTL && !isStreamUrlExpired(c.data?.url)) {
      streams[id] = c.data;
    } else {
      missing.push(id);
    }
  }

  res.status(200).json({
    success: true,
    streams,
    cached: Object.keys(streams).length,
    queued: missing.length,
  });

  if (missing.length > 0) {
    prewarmTracks(missing).catch(() => {});
  }
});

/**
 * GET /api/stream/health
 */
router.get('/health', (req, res) => {
  res.json({
    success: true,
    status: 'healthy',
    cachedCount: streamCache.size,
    idMappingsCount: songToVideoMap.size,
    hasCookies: Boolean(cookiesPath),
    persistentWorkers: HAS_PERSISTENT_WORKER ? workerPool.workers.length : 0,
    ytDlpPath: ytDlpPath,
  });
});

process.on('SIGTERM', () => {
  saveStreamCacheSync();
  workerPool.shutdown();
});
process.on('SIGINT', () => {
  saveStreamCacheSync();
  workerPool.shutdown();
});

router.prewarmTracks = prewarmTracks;
router.saveStreamCacheSync = saveStreamCacheSync;

module.exports = router;
