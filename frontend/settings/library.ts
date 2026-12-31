import { warn } from '../core/log';
import { arrayBufferToBase64 } from '../core/base64';
import { utf8ToBase64 } from '../core/base64';
import { setCustomMusicBegin, setCustomMusicChunk, setCustomMusicFinish, setFallbackBegin, setFallbackChunk, setFallbackFinish, exportCollection, readExportChunk, clearExportFile, importDataBegin, importDataChunk, importDataFinish } from '../core/api';
import type { LibApp, CustomMap } from '../core/types';


export const ACCEPT_EXTS = '.mp3,.m4a,.aac,.ogg,.oga,.opus,.webm,.wav,.flac,audio/*';
export const MAX_UPLOAD_BYTES = 50 * 1024 * 1024;
export const MAX_CARDS = 200;

const UPLOAD_CHUNK = 512 * 1024;

export function decodeCustomItems(items: Record<string, { title?: string; name?: string }>): CustomMap {
  const out: CustomMap = {};
  for (const k in items) {
    const it = items[k] || {};
    out[k] = { title: it.title ?? '', name: it.name ?? '' };
  }
  return out;
}

export async function uploadFallbackMusic(fileName: string, data: string): Promise<{ ok: boolean; error?: string; file?: string }> {
  const parse = (raw: unknown): { ok: boolean; error?: string; file?: string } => {
    const parsed = typeof raw === 'string' ? JSON.parse(raw) : raw;
    return parsed ?? { ok: false, error: 'empty_response' };
  };
  const begin = parse(await setFallbackBegin());
  if (!begin?.ok) return begin;
  for (let i = 0; i < data.length; i += UPLOAD_CHUNK) {
    const r = parse(await setFallbackChunk(data.slice(i, i + UPLOAD_CHUNK)));
    if (!r?.ok) return r;
  }
  const title = utf8ToBase64(fileName.replace(/\.[^.]+$/, ''));
  const ext = (fileName.split('.').pop() ?? '').toLowerCase();
  return parse(await setFallbackFinish(title, ext));
}

function resolveCover(ov: any): string | undefined {
  const as: any = (window as any).appStore;
  for (const fn of ['GetVerticalCapsuleURLForApp', 'GetCachedVerticalCapsuleURL']) {
    try {
      const u = as && typeof as[fn] === 'function' ? as[fn].call(as, ov) : undefined;
      if (typeof u === 'string' && u && !u.endsWith('/')) return u;
    } catch (e) {}
  }
  for (const key of ['m_strVerticalCapsuleURL', 'm_strLocalCachedVerticalCapsuleURL', 'm_strSelectedLandscapeArtworkURL']) {
    const v = ov?.[key];
    if (typeof v === 'string' && v) return v;
  }
  return undefined;
}

export function getLibraryApps(): LibApp[] {
  const out: LibApp[] = [];
  const seen = new Set<number>();
  const push = (ov: any, forcedType?: number) => {
	if (!ov) return;
	const appid = Number(ov.appid ?? ov.m_unAppID ?? ov.nAppID ?? ov.unAppID);
	if (!appid || Number.isNaN(appid) || seen.has(appid)) return;
	const name = ov.display_name ?? ov.appname ?? ov.strDisplayName ?? ov.name ?? `App ${appid}`;
	const hash = ov.icon_hash ?? ov.m_strIconHash;
	const icon = hash ? `https://cdn.cloudflare.steamstatic.com/steamcommunity/public/images/apps/${appid}/${hash}.jpg` : undefined;
	seen.add(appid);
	out.push({ appid, name: String(name), cover: resolveCover(ov), icon, appType: Number(ov.app_type ?? 0) || forcedType || 1 });
};
  try {
    const cs: any = (window as any).collectionStore;
    const cols = [cs?.allGamesCollection, cs?.GetCollection?.('all-games'), cs?.GetCollection?.('local-install')];
    for (const col of cols) {
      const apps = col?.allApps ?? col?.visibleApps;
      if (apps && typeof apps[Symbol.iterator] === 'function') for (const a of apps) push(a, 1);
    }
  } catch (e) { warn('collectionStore read failed', e); }
const APP_TYPES = new Set([1, 2, 4, 8]);
const collectionsWorked = out.length > 0;
try {
	const m: any = (window as any).appStore?.m_mapApps;
	if (m && typeof m.values === 'function') {
		for (const ov of m.values()) {
			if (collectionsWorked && !APP_TYPES.has(Number(ov?.app_type ?? 0))) continue;
			push(ov);
		}
	}
} catch (e) { warn('appStore read failed', e); }
  out.sort((a, b) => a.name.localeCompare(b.name));
  return out;
}

function parseResult(raw: unknown): { ok: boolean; error?: string } {
  const parsed = typeof raw === 'string' ? JSON.parse(raw) : raw;
  return parsed ?? { ok: false, error: 'empty_response' };
}

export async function uploadCustomMusic(appid: number | string, gameName: string, fileName: string, data: string): Promise<{ ok: boolean; error?: string }> {
  const ext = (fileName.split('.').pop() ?? '').toLowerCase();
  const begin = parseResult(await setCustomMusicBegin(appid));
  if (!begin?.ok) return begin;
  for (let i = 0; i < data.length; i += UPLOAD_CHUNK) {
    const r = parseResult(await setCustomMusicChunk(appid, data.slice(i, i + UPLOAD_CHUNK)));
    if (!r?.ok) return r;
  }
  return parseResult(await setCustomMusicFinish(appid, ext, utf8ToBase64(fileName), utf8ToBase64(gameName)));
}


export const MAX_IMPORT_BYTES = 600 * 1024 * 1024;
const IMPORT_CHUNK_BYTES = 768 * 1024;

function readBlobBase64(blob: Blob): Promise<string> {
  return new Promise((resolve, reject) => {
    const fr = new FileReader();
    fr.onload = () => resolve(arrayBufferToBase64(fr.result as ArrayBuffer));
    fr.onerror = () => reject(fr.error ?? new Error('read_failed'));
    fr.readAsArrayBuffer(blob);
  });
}

export async function importCollectionFile(file: File): Promise<{ ok: boolean; error?: string; files?: number }> {
  const parse = (raw: unknown): { ok: boolean; error?: string; files?: number } => {
    const parsed = typeof raw === 'string' ? JSON.parse(raw) : raw;
    return parsed ?? { ok: false, error: 'empty_response' };
  };
  if (file.size > MAX_IMPORT_BYTES) return { ok: false, error: 'file_too_large' };
  const begin = parse(await importDataBegin());
  if (!begin?.ok) return begin;
  for (let offset = 0; offset < file.size; offset += IMPORT_CHUNK_BYTES) {
    const data = await readBlobBase64(file.slice(offset, offset + IMPORT_CHUNK_BYTES));
    const r = parse(await importDataChunk(data));
    if (!r?.ok) return r;
  }
  return parse(await importDataFinish());
}

export async function downloadCollectionFile(): Promise<{ ok: boolean; error?: string; files?: number }> {
  type Response = { ok?: boolean; error?: string; path?: string; files?: number; bytes?: number; data?: string; next?: number };
  const parse = (raw: unknown): Response => {
    const parsed = typeof raw === 'string' ? JSON.parse(raw) : raw;
    return parsed ?? { ok: false, error: 'empty_response' };
  };
  const result = parse(await exportCollection());
  if (!result.ok || !result.path) return { ok: false, error: result.error ?? 'export_failed' };
  const total = Number(result.bytes ?? 0);
  if (!Number.isFinite(total) || total <= 0) return { ok: false, error: 'empty_export' };
  const chunks: Uint8Array[] = [];
  let offset = 0;
  while (offset < total) {
    const part = parse(await readExportChunk(offset, 512 * 1024));
    const next = Number(part.next);
    if (!part.ok || typeof part.data !== 'string' || !Number.isFinite(next) || next <= offset) {
      return { ok: false, error: part.error ?? 'read_failed' };
    }
    const binary = atob(part.data);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    chunks.push(bytes);
    offset = next;
  }
  const url = URL.createObjectURL(new Blob(chunks, { type: 'application/octet-stream' }));
  const link = document.createElement('a');
  link.href = url;
  link.download = 'game-theme-song-collection.gtscollection';
  link.style.display = 'none';
  document.body.appendChild(link);
  link.click();
  link.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
  void clearExportFile();
  return { ok: true, files: result.files ?? 0 };
}
