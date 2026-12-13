import { app, BrowserWindow, dialog, shell } from 'electron';
import { createWriteStream } from 'node:fs';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { pipeline } from 'node:stream/promises';

const LATEST_RELEASE_URL = 'https://api.github.com/repos/Danx016/Groovy/releases/latest';

interface GitHubAsset {
  name?: string;
  browser_download_url?: string;
}

interface GitHubRelease {
  tag_name?: string;
  html_url?: string;
  assets?: GitHubAsset[];
}

function parseSemver(raw: string): [number, number, number] {
  const clean = (raw.trim().replace(/^v/i, '').split('-')[0]) ?? '';
  const parts = clean.split('.').map((n) => Number.parseInt(n, 10) || 0);
  return [parts[0] ?? 0, parts[1] ?? 0, parts[2] ?? 0];
}

function isNewerVersion(candidate: string, current: string): boolean {
  const a = parseSemver(candidate);
  const b = parseSemver(current);
  for (let i = 0; i < 3; i++) {
    const ai = a[i] ?? 0;
    const bi = b[i] ?? 0;
    if (ai > bi) return true;
    if (ai < bi) return false;
  }
  return false;
}

function pickInstallerAsset(assets: GitHubAsset[]): GitHubAsset | undefined {
  if (process.platform === 'win32') {
    return assets.find((a) => a.name?.toLowerCase().endsWith('.exe'));
  }
  if (process.platform === 'darwin') {
    const archTag = process.arch === 'arm64' ? 'arm64' : 'x64';
    return (
      assets.find((a) => a.name?.toLowerCase().endsWith('.dmg') && a.name.toLowerCase().includes(archTag)) ??
      assets.find((a) => a.name?.toLowerCase().endsWith('.dmg'))
    );
  }
  return (
    assets.find((a) => a.name?.toLowerCase().endsWith('.appimage')) ??
    assets.find((a) => a.name?.toLowerCase().endsWith('.deb'))
  );
}

export async function checkForDesktopUpdates(getWindow: () => BrowserWindow | null): Promise<void> {
  if (!app.isPackaged) return;

  try {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 8000);
    const res = await fetch(LATEST_RELEASE_URL, {
      headers: {
        Accept: 'application/vnd.github+json',
        'User-Agent': 'DXMusic-Desktop',
      },
      signal: controller.signal,
    }).finally(() => clearTimeout(timer));

    if (!res.ok) return;
    const release = (await res.json()) as GitHubRelease;
    const tag = release.tag_name ?? '';
    const current = app.getVersion();
    if (!tag || !isNewerVersion(tag, current)) return;

    const latestClean = tag.replace(/^v/i, '');
    const asset = pickInstallerAsset(release.assets ?? []);
    const win = getWindow();

    const choice = await dialog.showMessageBox(win ?? undefined as unknown as BrowserWindow, {
      type: 'info',
      title: 'Actualización de software',
      message: `DXMusic ${latestClean} está disponible`,
      detail: `Tu versión actual es ${current}. ¿Quieres descargar e instalar la nueva versión?`,
      buttons: [asset?.browser_download_url ? 'Descargar e instalar' : 'Abrir página de descarga', 'Más tarde'],
      defaultId: 0,
      cancelId: 1,
    });

    if (choice.response !== 0) return;

    if (!asset?.browser_download_url || !asset.name) {
      if (release.html_url) await shell.openExternal(release.html_url);
      return;
    }

    const destPath = join(app.getPath('downloads'), asset.name);
    const dl = await fetch(asset.browser_download_url, {
      headers: { 'User-Agent': 'DXMusic-Desktop' },
    });
    if (!dl.ok || !dl.body) {
      if (release.html_url) await shell.openExternal(release.html_url);
      return;
    }

    await pipeline(
      Readable.fromWeb(dl.body as unknown as import('node:stream/web').ReadableStream),
      createWriteStream(destPath),
    );

    const openErr = await shell.openPath(destPath);
    if (!openErr && process.platform === 'win32') {
      app.quit();
    }
  } catch {
    // Silent on network/offline errors — update check is best-effort.
  }
}
