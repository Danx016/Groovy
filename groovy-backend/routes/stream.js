const express = require('express');
const router = express.Router();
const path = require('path');
const fs = require('fs');
const { spawn } = require('child_process');

// In-memory stream cache: videoId/songId -> { ts, data }
const streamCache = new Map();
const STREAM_CACHE_TTL = 5.5 * 60 * 60 * 1000; // 5.5 hours
const MAX_CACHE_ENTRIES = 3000;

function setStreamCache(key, data) {
  if (streamCache.size >= MAX_CACHE_ENTRIES) {
    const oldestKey = streamCache.keys().next().value;
    if (oldestKey !== undefined) streamCache.delete(oldestKey);
  }
  streamCache.set(key, { ts: Date.now(), data });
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

// Song ID to Video ID map (for Deezer dz_..., etc.): songId -> videoId
const songToVideoMap = new Map();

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

/**
 * Ultra-fast (~150-300ms) direct Innertube player extraction in Node.js
 * Avoids spawning a Python yt-dlp subprocess for most requests.
 */
async function extractViaInnertube(videoId) {
  const iosUa = 'com.google.ios.youtube/19.29.1 (iPhone16,2; U; CPU iOS 17_5_1 like Mac OS X;)';
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 2200);
  try {
    const resp = await fetch('https://www.youtube.com/youtubei/v1/player?prettyPrint=false', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'User-Agent': iosUa,
      },
      body: JSON.stringify({
        videoId,
        context: {
          client: {
            clientName: 'IOS',
            clientVersion: '19.29.1',
            deviceMake: 'Apple',
            deviceModel: 'iPhone16,2',
            osName: 'iPhone',
            osVersion: '17.5.1.21F90',
            hl: 'es',
            gl: 'US',
          },
        },
        contentCheckOk: true,
        racyCheckOk: true,
      }),
      signal: controller.signal,
    });
    if (!resp.ok) return null;
    const json = await resp.json();
    const formats = json?.streamingData?.adaptiveFormats;
    if (!Array.isArray(formats) || formats.length === 0) return null;

    let best = null;
    let bestScore = -1;
    for (const f of formats) {
      const mime = String(f?.mimeType || '');
      if (!mime.startsWith('audio/')) continue;
      const url = String(f?.url || '');
      if (!url) continue;
      const bitrate = Number(f?.bitrate || 0);
      // Prefer MP4/M4A (AAC) so it works natively on iOS AVPlayer, Android, and Desktop
      const score = mime.includes('audio/mp4') ? bitrate + 500000 : bitrate;
      if (score > bestScore) {
        bestScore = score;
        best = f;
      }
    }
    if (!best) return null;
    const mime = String(best.mimeType || '');
    return {
      videoId,
      url: String(best.url),
      headers: {
        'User-Agent': iosUa,
        'Origin': 'https://www.youtube.com',
        'Referer': 'https://www.youtube.com/',
      },
      ext: mime.includes('audio/mp4') ? 'm4a' : 'webm',
      title: json?.videoDetails?.title || '',
      duration: Number(json?.videoDetails?.lengthSeconds || 0),
    };
  } catch (_) {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Extract audio stream info via Innertube fast-path first, falling back to yt-dlp
 */
async function extractFastOrYtDlp(videoId) {
  const fast = await extractViaInnertube(videoId);
  if (fast && fast.url) {
    return fast;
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
 * POST /api/stream/prewarm
 * Fire-and-forget batch pre-warming of up to 8 video IDs in the background
 */
router.post('/prewarm', (req, res) => {
  const rawIds = Array.isArray(req.body?.ids) ? req.body.ids : [];
  const validIds = rawIds
    .map((id) => cleanVideoId(id))
    .filter((id) => /^[a-zA-Z0-9_-]{11}$/.test(id))
    .slice(0, 8);

  res.status(202).json({ success: true, queued: validIds.length });

  if (validIds.length === 0) return;

  // Process up to 2 concurrently in background so CPU/yt-dlp isn't overloaded
  (async () => {
    const queue = validIds.filter((id) => {
      const c = streamCache.get(id);
      return !c || Date.now() - c.ts >= STREAM_CACHE_TTL || isStreamUrlExpired(c.data?.url);
    });
    const workers = Array.from({ length: Math.min(2, queue.length) }, async () => {
      while (queue.length > 0) {
        const vid = queue.shift();
        if (!vid || inFlight.has(vid)) continue;
        try {
          const p = extractFastOrYtDlp(vid).then((info) => {
            setStreamCache(vid, info);
            return info;
          });
          inFlight.set(vid, p);
          await p;
        } catch (_) {
        } finally {
          inFlight.delete(vid);
        }
      }
    });
    await Promise.all(workers);
  })();
});

/**
 * GET /api/stream/health
 */
router.get('/health', (req, res) => {
  res.json({
    success: true,
    status: 'healthy',
    cachedCount: streamCache.size,
    hasCookies: Boolean(cookiesPath),
    ytDlpPath: ytDlpPath,
  });
});

module.exports = router;
