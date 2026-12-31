import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { DialogBody, DialogBodyText, DialogButton, DialogButtonSecondary, DialogHeader, Field, TextField } from 'millennium';
import { LuTrash2 } from 'react-icons/lu';
import { warn } from '../core/log';
import { base64ToUtf8 } from '../core/base64';
import { clearAudioCache, clearCacheFor, getAudioDirectory, getCacheList } from '../core/api';
import { forgetCurrent, getCurrentAppId, getPendingConfirmAppId, setGlobalCacheInfo, subscribeCacheList } from '../core/engine';
import type { CacheItem } from '../core/types';
import { getLibraryApps } from './library';
import { t } from '../core/i18n';

const LIST_SCROLL: React.CSSProperties = { flex: 1, minHeight: 0, overflowY: 'auto' };
const bytesToMegabytes = (bytes: number) => `${(bytes / 1048576).toFixed(1)} MB`;

const CacheRow: React.FC<{ item: CacheItem; busy: boolean; onDelete: (item: CacheItem) => void }> = ({ item, busy, onDelete }) => (
  <Field label={item.name} description={`${item.title ? `${item.title} · ` : ''}${bytesToMegabytes(item.bytes)}`}>
    <DialogButtonSecondary disabled={busy} onClick={() => onDelete(item)}>
      {busy ? t('Removing…') : t('Remove')}
    </DialogButtonSecondary>
  </Field>
);

export const CacheModalContent: React.FC = () => {
  const [items, setItems] = useState<CacheItem[] | null>(null);
  const [busyId, setBusyId] = useState<number | null>(null);
  const [clearingAll, setClearingAll] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [query, setQuery] = useState('');
  const [cacheListVersion, setCacheListVersion] = useState(0);
  const [openingFolder, setOpeningFolder] = useState(false);

  const broadcast = (list: CacheItem[]) => setGlobalCacheInfo({ count: list.length, bytes: list.reduce((total, item) => total + item.bytes, 0) });

  useEffect(() => subscribeCacheList(setCacheListVersion), []);

  useEffect(() => {
    void (async () => {
      try {
        const nameById = new Map(getLibraryApps().map((app) => [app.appid, app.name]));
        const raw = await getCacheList();
        const response = typeof raw === 'string' ? JSON.parse(raw) : raw;
        if (!response?.ok || !response.items) {
          if (response?.error === 'busy') setError(t('Search is in progress — try again in a moment.'));
          setItems([]);
          if (response?.error !== 'busy') broadcast([]);
          return;
        }
        const pendingId = getPendingConfirmAppId();
        const list = Object.entries(response.items)
          .filter(([id]) => Number(id) !== pendingId)
          .map(([id, value]: [string, any]) => ({
            appid: Number(id),
            name: nameById.get(Number(id)) ?? (base64ToUtf8(value.name_b64 ?? '') || `App ${id}`),
            title: base64ToUtf8(value.title_b64 ?? ''),
            bytes: Number(value.bytes ?? 0),
          }))
          .sort((a, b) => a.name.localeCompare(b.name));
        setItems(list);
        broadcast(list);
      } catch (e) {
        warn('getCacheList failed', e);
        setItems([]);
      }
    })();
  }, [cacheListVersion]);

  const onDelete = useCallback(async (item: CacheItem) => {
    setBusyId(item.appid);
    setError(null);
    try {
      const raw = await clearCacheFor(item.appid);
      const response = typeof raw === 'string' ? JSON.parse(raw) : raw;
      if (!response?.ok) {
        setError(t('Could not remove this track.'));
        return;
      }
      if (getCurrentAppId() === item.appid) forgetCurrent();
      setItems((previous) => {
        const next = (previous ?? []).filter((entry) => entry.appid !== item.appid);
        broadcast(next);
        return next;
      });
    } catch (e) {
      warn('clearCacheFor failed', e);
      setError(t('Could not remove this track.'));
    } finally {
      setBusyId(null);
    }
  }, []);

  const onClearAll = useCallback(async () => {
    setClearingAll(true);
    setError(null);
    try {
      const raw = await clearAudioCache();
      const response = typeof raw === 'string' ? JSON.parse(raw) : raw;
      if (!response?.ok) {
        setError(t('Could not clear downloaded music.'));
        return;
      }
      forgetCurrent();
      setItems([]);
      broadcast([]);
    } catch (e) {
      warn('clearAudioCache failed', e);
      setError(t('Could not clear downloaded music.'));
    } finally {
      setClearingAll(false);
    }
  }, []);

  const visible = useMemo(() => {
    const normalizedQuery = query.trim().toLocaleLowerCase();
    return (items ?? []).filter((item) => !normalizedQuery || item.name.toLocaleLowerCase().includes(normalizedQuery));
  }, [items, query]);

  const totalBytes = (items ?? []).reduce((total, item) => total + item.bytes, 0);
  const onOpenFolder = useCallback(async () => {
    setOpeningFolder(true);
    try {
      const raw = await getAudioDirectory();
      const response = typeof raw === 'string' ? JSON.parse(raw) : raw;
      const system = (window as any).SteamClient?.System;
      const openDirectory = system?.OpenLocalDirectoryInSystemExplorer;
      if (!response?.ok || !response.path || typeof openDirectory !== 'function') {
        setError(t('Could not open the music folder.'));
        return;
      }
      openDirectory.call(system, response.path);
    } catch (e) {
      warn('getAudioDirectory failed', e);
      setError(t('Could not open the music folder.'));
    } finally {
      setOpeningFolder(false);
    }
  }, []);
  return (
    <div style={{ display: 'flex', flexDirection: 'column', flex: 1, minHeight: 0, padding: '16px' }}>
      <DialogHeader>{t('Downloaded music')}</DialogHeader>
      <DialogBody>
        <DialogBodyText>{items?.length ? t('{tracks} tracks · {size} on disk', { tracks: items.length, size: bytesToMegabytes(totalBytes) }) : t('Nothing downloaded yet.')}</DialogBodyText>
        <DialogButtonSecondary disabled={openingFolder} onClick={() => void onOpenFolder()}>
          <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
            <svg className="SVGIcon_Button" viewBox="0 0 24 24" width="16" height="16" aria-hidden="true"><path fill="currentColor" d="M10 4H3a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h18a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2H12l-2-2Zm11 4v10H3V6h6.17l2 2H21Z" /></svg>
            {openingFolder ? t('Opening folder…') : t('Open music folder')}
          </span>
        </DialogButtonSecondary>
        {(items?.length ?? 0) > 0 && <TextField label={t("Search tracks")} value={query} onChange={(event) => setQuery(event.target.value)} />}
        {error && <DialogBodyText>{error}</DialogBodyText>}
        <div style={LIST_SCROLL}>
          {items === null && <DialogBodyText>{t('Loading…')}</DialogBodyText>}
          {items !== null && items.length === 0 && <DialogBodyText>{t('Auto-downloaded themes will appear here.')}</DialogBodyText>}
          {items !== null && items.length > 0 && visible.length === 0 && <DialogBodyText>{t('No tracks match “{query}”.', { query })}</DialogBodyText>}
          {visible.map((item) => <CacheRow key={item.appid} item={item} busy={busyId === item.appid} onDelete={onDelete} />)}
        </div>
        {(items?.length ?? 0) > 0 && <DialogButton disabled={clearingAll} onClick={() => void onClearAll()}><span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}><LuTrash2 size={15} strokeWidth={1.8} />{clearingAll ? t('Clearing…') : t('Clear all downloaded music')}</span></DialogButton>}
      </DialogBody>
    </div>
  );
};
