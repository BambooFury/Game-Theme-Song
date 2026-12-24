import React, { useEffect, useRef, useState } from 'react';
import { DialogBody, DialogBodyText, DialogButton, DialogButtonSecondary, DialogHeader, SliderField, ToggleField } from 'millennium';
import { LuMusic2, LuSkipForward, LuCircleStop, LuCircleCheck, LuSettings2, LuLibraryBig, LuDownload, LuSearch, LuUpload, LuTrash2, LuFolderOpen } from 'react-icons/lu';
import { warn } from './log';
import { t, setLocalizationEnabled } from './i18n';
import { getBackendSettings, setBackendSetting, getCacheInfo, getCustomList, clearFallbackMusic, exportCollection } from './api';
import { readFileBase64 } from './base64';
import { ACCEPT_EXTS, MAX_UPLOAD_BYTES, uploadCustomMusic, uploadFallbackMusic, importCollectionFile } from '../settings/library';
import {
  state, getAudioEl, setGlobalCustomCount, setGlobalCacheInfo, getCustomCount, subscribeCustomCount,
  subscribeCacheInfo, subscribeContext, getContext, subscribePlayback, isPlaying, reapplyForApp,
  rerollCurrent, acceptCurrent, stopAudio, getPendingConfirmAppId, getVisibleCacheCount,
} from './engine';
import { LibraryModalContent } from '../settings/LibraryModal';
import { CacheModalContent } from '../settings/CacheModal';
import type { CacheInfo, ContextState } from './types';

const formatLimit = (sec: number) => {
  if (sec <= 0) return 'Off';
  const m = Math.floor(sec / 60);
  const s = sec % 60;
  return m > 0 ? `${m}:${String(s).padStart(2, '0')}` : `${s}s`;
};

const SETTING_SAVE_DELAY = 400;
const settingSaves: Record<string, number> = {};

const saveSettingLater = (key: string, value: string | number | boolean) => {
  if (settingSaves[key] !== undefined) window.clearTimeout(settingSaves[key]);
  settingSaves[key] = window.setTimeout(() => {
    delete settingSaves[key];
    void setBackendSetting(key, value).catch(e => warn(`save ${key} failed`, e));
  }, SETTING_SAVE_DELAY);
};

type TabId = 'nowplaying' | 'settings' | 'cache' | 'library';

const tabStyle = (active: boolean): React.CSSProperties => ({
  padding: '9px 16px',
  fontWeight: active ? 700 : 400,
  opacity: active ? 1 : 0.62,
  whiteSpace: 'nowrap',
  display: 'inline-flex',
  alignItems: 'center',
  gap: '7px',
  position: 'relative',
  zIndex: 2,
  WebkitAppRegion: 'no-drag',
} as React.CSSProperties);

function NowPlayingTab(): React.JSX.Element {
  const [ctx, setCtx] = useState<ContextState>(getContext());
  const [playing, setPlaying] = useState(isPlaying());
  const [progress, setProgress] = useState(0);
  const [duration, setDuration] = useState(0);
  const [pending, setPending] = useState(getPendingConfirmAppId());
  const [savingCustom, setSavingCustom] = useState(false);
  const [customError, setCustomError] = useState<string | null>(null);
  const customFileRef = useRef<HTMLInputElement | null>(null);
  const [savingFallback, setSavingFallback] = useState(false);
  const fallbackFileRef = useRef<HTMLInputElement | null>(null);
  const onFallbackPicked = async (event: React.ChangeEvent<HTMLInputElement>) => {
    const file = event.target.files?.[0];
    event.target.value = '';
    const appId = ctx.appId;
    if (!file || appId == null) return;
    if (file.size > MAX_UPLOAD_BYTES) {
      setCustomError(t('“{file}” is too large (maximum 50 MB).', { file: file.name }));
      return;
    }
    setSavingFallback(true);
    setCustomError(null);
    try {
      const response = await uploadFallbackMusic(file.name, await readFileBase64(file));
      if (!response?.ok) {
        setCustomError(t('Couldn’t set default song: {error}.', { error: response?.error ?? 'unknown error' }));
        return;
      }
      state.settings.fallback_file = response.file ?? '';
      state.settings.fallback_title = file.name.replace(/\.[^.]+$/, '');
      void reapplyForApp(appId);
    } catch (e) {
      warn('set fallback failed', e);
      setCustomError(t('Something went wrong while saving the file.'));
    } finally {
      setSavingFallback(false);
    }
  };

  useEffect(() => subscribeContext(setCtx), []);
  useEffect(() => subscribePlayback(() => setPlaying(isPlaying())), []);

  useEffect(() => {
    const id = setInterval(() => {
      const a = getAudioEl();
      if (a && !a.paused) {
        setProgress(a.currentTime);
        setDuration(a.duration || 0);
      }
      setPending(getPendingConfirmAppId());
    }, 500);
    return () => clearInterval(id);
  }, []);

  const onCustomFilePicked = async (event: React.ChangeEvent<HTMLInputElement>) => {
    const file = event.target.files?.[0];
    event.target.value = '';
    const appId = ctx.appId;
    const gameName = ctx.gameName;
    if (!file || appId == null || !gameName) return;
    if (file.size > MAX_UPLOAD_BYTES) {
      setCustomError(t('“{file}” is too large (maximum 50 MB).', { file: file.name }));
      return;
    }
    setSavingCustom(true);
    setCustomError(null);
    try {
      const response = await uploadCustomMusic(appId, gameName, file.name, await readFileBase64(file));
      if (!response?.ok) {
        setCustomError(t('Couldn’t set music: {error}.', { error: response?.error ?? 'unknown error' }));
        return;
      }
      try {
        const raw = await getCustomList();
        const info = typeof raw === 'string' ? JSON.parse(raw) : raw;
        if (info?.ok && info.items) setGlobalCustomCount(Object.keys(info.items).length);
      } catch (e) { warn('getCustomList failed', e); }
      void reapplyForApp(appId);
    } catch (e) {
      warn('set custom failed', e);
      setCustomError(t('Something went wrong while saving the file.'));
    } finally {
      setSavingCustom(false);
    }
  };

  const mode = ctx.mode;
  const hasGame = ctx.appId != null && ctx.gameName != null;
  const showProgress = playing && duration > 0;
  const searching = mode === 'searching';

  const statusText = searching
    ? t('Searching for theme music…')
    : playing
      ? t('Playing: {title}', { title: ctx.title ?? t('theme music') })
      : mode === 'ready'
        ? t('Ready: {title}', { title: ctx.title ?? t('theme music') })
        : ctx.title
          ? t('Stopped: {title}', { title: ctx.title })
          : t('No theme found for this game');

  const pct = showProgress && duration > 0 ? Math.min(100, (progress / duration) * 100) : 0;
  const timeLabel = showProgress && duration > 0
    ? `${Math.floor(progress / 60)}:${String(Math.floor(progress % 60)).padStart(2, '0')} / ${Math.floor(duration / 60)}:${String(Math.floor(duration % 60)).padStart(2, '0')}`
    : null;

  return (
    <div style={{ display: 'flex', flexDirection: 'column', padding: '16px', minHeight: 0, flex: 1 }}>
      {hasGame && (
        <DialogHeader>
          <span style={{ display: 'inline-flex', alignItems: 'center', gap: '8px' }}>
            <LuMusic2 size={18} strokeWidth={1.8} />
            {ctx.gameName}
          </span>
        </DialogHeader>
      )}
      {!hasGame ? (
        <div style={{ display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: '12px', flex: 1, padding: '24px', textAlign: 'center' }}>
          <div style={{ fontSize: '17px', fontWeight: 700, color: 'var(--main-text-color, #ffffff)' }}>{t('No game open')}</div>
          <div style={{ fontSize: '13px', lineHeight: 1.6, color: 'var(--secondary-text-color, rgba(255,255,255,0.5))', maxWidth: '320px' }}>{t('Open a game page in your library to hear its theme music here.')}</div>
        </div>
      ) : searching ? (
        <div style={{ display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: '14px', flex: 1, padding: '40px 0' }}>
          <div style={{ fontSize: '15px', fontWeight: 600, color: 'var(--main-text-color, #fff)' }}>{t('Searching for theme music…')}</div>
          <div style={{ fontSize: '12px', color: 'var(--secondary-text-color, rgba(255,255,255,0.5))' }}>{t('Looking for a track for this game…')}</div>
        </div>
      ) : (
        <DialogBody>
          <DialogBodyText>{statusText}</DialogBodyText>
          {showProgress && (
            <>
              <div style={{ width: '100%', height: 4, borderRadius: 2, background: 'rgba(255,255,255,0.1)', margin: '8px 0 4px' }}>
                <div style={{ width: `${pct}%`, height: '100%', borderRadius: 2, background: 'var(--color-online, #5dc26a)', transition: 'width 0.5s linear' }} />
              </div>
              {timeLabel && <DialogBodyText>{timeLabel}</DialogBodyText>}
            </>
          )}
          <div style={{ display: 'flex', gap: '8px', flexWrap: 'wrap', marginTop: 12, alignItems: 'center' }}>
            {pending != null ? (
              <>
                {state.settings.manual_search && (mode === 'ready' || playing) && (
                  <DialogButtonSecondary disabled={false} onClick={() => void rerollCurrent()}>
                    <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
                      <LuSkipForward size={16} strokeWidth={1.8} />
                      {t('Find another')}
                    </span>
                  </DialogButtonSecondary>
                )}
                {playing && (
                  <DialogButtonSecondary onClick={() => stopAudio(0.5)}>
                    <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
                      <LuCircleStop size={16} strokeWidth={1.8} />
                      {t('Stop')}
                    </span>
                  </DialogButtonSecondary>
                )}
                <DialogButton onClick={() => acceptCurrent()}>
                  <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
                    <LuCircleCheck size={16} strokeWidth={1.8} />
                    {t('Keep this song')}
                  </span>
                </DialogButton>
              </>
            ) : playing && mode === 'ready' ? (
              <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px', color: 'var(--color-online, #5dc26a)' }}>
                <LuCircleCheck size={18} strokeWidth={1.8} />
                <span style={{ fontSize: '13px' }}>{t('Song saved')}</span>
              </span>
            ) : !playing && !searching ? (
              <>
                {state.settings.manual_search && (
                  <DialogButtonSecondary onClick={() => rerollCurrent()}>
                    <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
                      <LuSearch size={16} strokeWidth={1.8} />
                      {t('Search again')}
                    </span>
                  </DialogButtonSecondary>
                )}
                <DialogButtonSecondary disabled={savingFallback} onClick={() => fallbackFileRef.current?.click()}>
                  <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
                    <LuUpload size={16} strokeWidth={1.8} />
                    {savingFallback ? t('Saving…') : t('Set default song')}
                  </span>
                </DialogButtonSecondary>
                <input ref={fallbackFileRef} type="file" accept={ACCEPT_EXTS} hidden onChange={(e) => void onFallbackPicked(e)} />
              </>
            ) : null}
            {hasGame && !searching && (
              <DialogButtonSecondary disabled={savingCustom} onClick={() => customFileRef.current?.click()}>
                <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
                  <LuUpload size={16} strokeWidth={1.8} />
                  {savingCustom ? t('Saving…') : t('Set custom song')}
                </span>
              </DialogButtonSecondary>
            )}
          </div>
          {customError && (
            <div style={{ color: 'var(--color-offline, #e05252)', fontSize: '12px', marginTop: 8 }}>{customError}</div>
          )}
          <input ref={customFileRef} type="file" accept={ACCEPT_EXTS} hidden onChange={(e) => void onCustomFilePicked(e)} />
        </DialogBody>
      )}
    </div>
  );
}

export function SettingsTab({ onUiRefresh, embedded = false }: { onUiRefresh: () => void; embedded?: boolean }): React.JSX.Element {
  const [percent, setPercent] = useState(Math.round(state.settings.volume * 100));
  const [loop, setLoop] = useState(state.settings.loop);
  const [maxSec, setMaxSec] = useState(state.settings.max_seconds);
  const [stopOnLaunch, setStopOnLaunch] = useState(state.settings.stop_on_launch);
  const [manualSearch, setManualSearch] = useState(state.settings.manual_search);
  const [confirmDl, setConfirmDl] = useState(state.settings.confirm_before_download);
  const [fadeSec, setFadeSec] = useState(state.settings.fade_seconds);
  const [fallbackTitle, setFallbackTitle] = useState(typeof state.settings.fallback_title === 'string' ? state.settings.fallback_title : '');
  const [fallbackSet, setFallbackSet] = useState(Boolean(state.settings.fallback_file));
  const [savingFallback, setSavingFallback] = useState(false);
  const fallbackFileRef = useRef<HTMLInputElement | null>(null);
  const [collectionBusy, setCollectionBusy] = useState(false);
  const [collectionInfo, setCollectionInfo] = useState<string | null>(null);
  const [fallbackError, setFallbackError] = useState<string | null>(null);
  const collectionFileRef = useRef<HTMLInputElement | null>(null);
  const [localizedUi, setLocalizedUi] = useState(state.settings.localized !== false);

  const onLocalizedToggle = (checked: boolean) => {
    setLocalizedUi(checked);
    state.settings.localized = checked;
    setLocalizationEnabled(checked);
    void setBackendSetting('localized', checked).catch(e => warn('save localized failed', e));
    onUiRefresh();
  };

  const onExportCollection = async () => {
    setCollectionBusy(true);
    try {
      const parse = (raw: unknown) => (typeof raw === 'string' ? JSON.parse(raw) : raw) as { ok?: boolean; path?: string; files?: number; error?: string };
      const r = parse(await exportCollection());
      if (r?.ok) setCollectionInfo(t('Saved {files} files to {path}', { files: r.files ?? 0, path: r.path ?? '' }));
      else if (r?.error === 'nothing_to_export') setCollectionInfo(t('Nothing to export yet.'));
      else setCollectionInfo(t('Export failed: {error}', { error: r?.error ?? 'unknown' }));
    } catch (e) {
      warn('export collection failed', e);
      setCollectionInfo(t('Export failed.'));
    } finally {
      setCollectionBusy(false);
    }
  };

  const onImportCollection = async (event: React.ChangeEvent<HTMLInputElement>) => {
    const file = event.target.files?.[0];
    event.target.value = '';
    if (!file) return;
    setCollectionBusy(true);
    try {
      const r = await importCollectionFile(file);
      if (r?.ok) {
        setCollectionInfo(t('Imported {files} files.', { files: r.files ?? 0 }));
        const raw = await getBackendSettings();
        const st = typeof raw === 'string' ? JSON.parse(raw) : raw;
        if (st && typeof st === 'object') {
          state.settings = { ...state.settings, ...st };
          setFallbackTitle(typeof state.settings.fallback_title === 'string' ? state.settings.fallback_title : '');
          setFallbackSet(Boolean(state.settings.fallback_file));
        }
      } else if (r?.error === 'bad_format') {
        setCollectionInfo(t('Invalid collection file.'));
      } else {
        setCollectionInfo(t('Import failed: {error}', { error: r?.error ?? 'unknown' }));
      }
    } catch (e) {
      warn('import collection failed', e);
      setCollectionInfo(t('Import failed.'));
    } finally {
      setCollectionBusy(false);
    }
  };

  const onFallbackPicked = async (event: React.ChangeEvent<HTMLInputElement>) => {
    const file = event.target.files?.[0];
    event.target.value = '';
    if (!file) return;
    setSavingFallback(true);
    setFallbackError(null);
    try {
      if (file.size > MAX_UPLOAD_BYTES) {
        setFallbackError(t('“{file}” is too large (maximum 50 MB).', { file: file.name }));
        return;
      }
      const response = await uploadFallbackMusic(file.name, await readFileBase64(file));
      if (!response?.ok) {
        setFallbackError(t('Couldn’t set default song: {error}.', { error: response?.error ?? 'unknown error' }));
        return;
      }
      state.settings.fallback_file = response.file ?? '';
      state.settings.fallback_title = file.name.replace(/\.[^.]+$/, '');
      setFallbackTitle(state.settings.fallback_title);
      setFallbackSet(true);
    } catch (e) {
      warn('set fallback failed', e);
      setFallbackError(t('Something went wrong while saving the file.'));
    } finally {
      setSavingFallback(false);
    }
  };

  const onFallbackClear = async () => {
    setSavingFallback(true);
    setFallbackError(null);
    try {
      const raw = await clearFallbackMusic();
      const response = typeof raw === 'string' ? JSON.parse(raw) : raw;
      if (!response?.ok) {
        setFallbackError(t('Could not remove the default song.'));
        return;
      }
      state.settings.fallback_file = '';
      state.settings.fallback_title = '';
      state.settings.fallback_ts = 0;
      setFallbackTitle('');
      setFallbackSet(false);
    } catch (e) {
      warn('clear fallback failed', e);
      setFallbackError(t('Could not remove the default song.'));
    } finally {
      setSavingFallback(false);
    }
  };

  useEffect(() => {
    (async () => {
      try {
        const raw = await getBackendSettings();
        const s = typeof raw === 'string' ? JSON.parse(raw) : raw;
        if (s && typeof s === 'object') {
          state.settings = { ...state.settings, ...s };
          setPercent(Math.round(state.settings.volume * 100));
          setLoop(state.settings.loop);
          setMaxSec(state.settings.max_seconds);
          setStopOnLaunch(state.settings.stop_on_launch);
          setManualSearch(state.settings.manual_search);
          setConfirmDl(state.settings.confirm_before_download);
          setFadeSec(state.settings.fade_seconds);
          setFallbackTitle(typeof state.settings.fallback_title === 'string' ? state.settings.fallback_title : '');
          setFallbackSet(Boolean(state.settings.fallback_file));
          setLocalizedUi(state.settings.localized !== false);
          setLocalizationEnabled(state.settings.localized !== false);
          const a = getAudioEl();
          if (a) a.volume = state.settings.volume;
        }
      } catch (e) { warn('failed to load settings', e); }
    })();
  }, []);

  const onSlider = (p: number) => {
    const vol = Math.max(0, Math.min(1, Math.round(p) / 100));
    setPercent(Math.round(vol * 100));
    state.settings.volume = vol;
    saveSettingLater('volume', vol);
    const a = getAudioEl();
    if (a && !a.paused) a.volume = vol;
  };

  const onFade = (sec: number) => {
    const v = Math.max(0, Math.min(5, Math.round(sec * 2) / 2));
    setFadeSec(v);
    state.settings.fade_seconds = v;
    saveSettingLater('fade_seconds', v);
  };

  const onLoop = (checked: boolean) => {
    setLoop(checked);
    state.settings.loop = checked;
    void setBackendSetting('loop', checked).catch(e => warn('save loop failed', e));
    const a = getAudioEl();
    if (a) a.loop = checked;
  };

  const onLimit = (sec: number) => {
    const v = Math.max(0, Math.round(sec));
    setMaxSec(v);
    state.settings.max_seconds = v;
    saveSettingLater('max_seconds', v);
  };

  const onStopOnLaunch = (checked: boolean) => {
    setStopOnLaunch(checked);
    state.settings.stop_on_launch = checked;
    void setBackendSetting('stop_on_launch', checked).catch(e => warn('save stop_on_launch failed', e));
  };

  const onManualSearch = (checked: boolean) => {
    setManualSearch(checked);
    state.settings.manual_search = checked;
    void setBackendSetting('manual_search', checked).catch(e => warn('save manual_search failed', e));
  };

  const onConfirmDl = (checked: boolean) => {
    setConfirmDl(checked);
    state.settings.confirm_before_download = checked;
    void setBackendSetting('confirm_before_download', checked).catch(e => warn('save confirm_before_download failed', e));
  };

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '4px', padding: '16px', ...(embedded ? {} : { overflowY: 'auto' as const, flex: 1, minHeight: 0 }) }}>
      <SliderField label={t("Music volume")} description={percent > 0 ? t('Background theme music volume.') : t('Theme music is muted.')} value={percent} min={0} max={100} step={1} showValue editableValue valueSuffix="%" onChange={onSlider} />
      <SliderField label={t("Fade duration")} description={fadeSec > 0 ? t('Music fades in and out over {sec}s when switching or leaving games.', { sec: fadeSec }) : t('Music switches instantly with no fade.')} value={fadeSec} min={0} max={5} step={0.5} showValue valueSuffix="s" onChange={onFade} />
      <SliderField label={t("Song length limit")} description={maxSec > 0 ? (loop ? t('The song restarts after {len}.', { len: formatLimit(maxSec) }) : t('The song stops after {len}.', { len: formatLimit(maxSec) })) : t('The full song plays.')} value={maxSec} min={0} max={300} step={5} showValue editableValue valueSuffix="s" onChange={onLimit} />
      <ToggleField label={t("Loop song")} description={loop ? t('The theme song repeats while you stay on the game page.') : t('The theme song plays once and stops.')} checked={loop} onChange={onLoop} />
      <ToggleField label={t("Manual song search")} description={manualSearch ? t('When a theme is found, use the skip button to pick a different song.') : t('Classic mode — just play the first theme found, no skip button.')} checked={manualSearch} onChange={onManualSearch} />
      <ToggleField label={t("Keep songs only after keeping")} description={confirmDl ? t('A found song is deleted if you leave the page without keeping it.') : t('Every found song stays in the download cache automatically.')} checked={confirmDl} onChange={onConfirmDl} />
      <ToggleField label={t("Stop on game launch")} description={stopOnLaunch ? t('Theme music stops when you launch a game.') : t('Theme music keeps playing when a game starts.')} checked={stopOnLaunch} onChange={onStopOnLaunch} />
      <ToggleField label={t('Interface language')} description={localizedUi ? t('The plugin uses your Steam language.') : t('The plugin interface stays in English.')} checked={localizedUi} onChange={onLocalizedToggle} />
      <div style={{ paddingTop: '8px' }}>
        <div style={{ fontSize: '14px', fontWeight: 600 }}>{t('Default song')}</div>
        <div style={{ fontSize: '12px', color: 'var(--secondary-text-color, rgba(255,255,255,0.5))' }}>
          {fallbackSet
            ? t('Plays for games with no found theme. Current: {title}', { title: fallbackTitle })
            : t('Plays for games where no theme could be found.')}
        </div>
        {fallbackError && (
          <div style={{ color: 'var(--color-offline, #e05252)', fontSize: '12px', marginTop: 8 }}>{fallbackError}</div>
        )}
        <div style={{ display: 'flex', gap: '8px', marginTop: '6px' }}>
          <DialogButtonSecondary disabled={savingFallback} onClick={() => fallbackFileRef.current?.click()}>
            <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
              <LuFolderOpen size={15} strokeWidth={1.8} />
              {savingFallback ? t('Saving…') : fallbackSet ? t('Replace') : t('Choose file')}
            </span>
          </DialogButtonSecondary>
          {fallbackSet && (
            <DialogButtonSecondary disabled={savingFallback} onClick={() => void onFallbackClear()}>
              <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
                <LuTrash2 size={15} strokeWidth={1.8} />
                {t('Remove')}
              </span>
            </DialogButtonSecondary>
          )}
        </div>
        <input ref={fallbackFileRef} type="file" accept={ACCEPT_EXTS} hidden onChange={(e) => void onFallbackPicked(e)} />
      </div>
      <div style={{ paddingTop: '8px' }}>
        <div style={{ fontSize: '14px', fontWeight: 600 }}>{t('Collection backup')}</div>
        <div style={{ fontSize: '12px', color: 'var(--secondary-text-color, rgba(255,255,255,0.5))' }}>
          {collectionInfo ?? t('Export custom tracks, default song and settings into one file, or import one back.')}
        </div>
        <div style={{ display: 'flex', gap: '8px', marginTop: '6px' }}>
          <DialogButtonSecondary disabled={collectionBusy} onClick={() => void onExportCollection()}>
            <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
              <LuDownload size={15} strokeWidth={1.8} />
              {t('Export')}
            </span>
          </DialogButtonSecondary>
          <DialogButtonSecondary disabled={collectionBusy} onClick={() => collectionFileRef.current?.click()}>
            <span style={{ display: 'inline-flex', alignItems: 'center', gap: '6px' }}>
              <LuUpload size={15} strokeWidth={1.8} />
              {t('Import')}
            </span>
          </DialogButtonSecondary>
          <input ref={collectionFileRef} type="file" accept=".gtscollection" hidden onChange={(e) => void onImportCollection(e)} />
        </div>
      </div>
    </div>
  );
}

const TABS: { id: TabId; label: string; icon: React.ReactNode }[] = [
  { id: 'nowplaying', label: 'Now Playing', icon: <LuMusic2 size={15} strokeWidth={1.8} /> },
  { id: 'settings', label: 'Settings', icon: <LuSettings2 size={15} strokeWidth={1.8} /> },
  { id: 'cache', label: 'Downloaded', icon: <LuDownload size={15} strokeWidth={1.8} /> },
  { id: 'library', label: 'Custom Music', icon: <LuLibraryBig size={15} strokeWidth={1.8} /> },
];

export const MainPopupContent: React.FC = () => {
  const [activeTab, setActiveTab] = useState<TabId>('nowplaying');
  const [customCount, setCustomCount] = useState<number | null>(getCustomCount());
  const [cacheCount, setCacheCount] = useState<number | null>(null);
  const [uiTick, setUiTick] = useState(0);

  useEffect(() => subscribeCustomCount(setCustomCount), []);
  useEffect(() => subscribeCacheInfo((info: CacheInfo) => setCacheCount(info.count)), []);

  useEffect(() => {
    void (async () => {
      try {
        const raw = await getCacheInfo();
        const info = typeof raw === 'string' ? JSON.parse(raw) : raw;
        if (info?.ok) setGlobalCacheInfo({ count: getVisibleCacheCount(info.count), bytes: info.bytes });
      } catch (e) { warn('getCacheInfo failed', e); }
      try {
        const raw = await getCustomList();
        const info = typeof raw === 'string' ? JSON.parse(raw) : raw;
        if (info?.ok && info.items) setGlobalCustomCount(Object.keys(info.items).length);
      } catch (e) { warn('getCustomList failed', e); }
    })();
  }, []);

  return (
    <div style={{ display: 'flex', flexDirection: 'column', height: '100%', minHeight: 0 }}>
      <div key={uiTick} style={{ display: 'flex', flexDirection: 'column', height: '100%', minHeight: 0 }}>
      <div style={{ display: 'flex', gap: '4px', padding: '8px 16px 0', flexShrink: 0, WebkitAppRegion: 'no-drag' } as React.CSSProperties}>
        {TABS.map((tab) => (
          <DialogButton
            key={tab.id}
            style={tabStyle(activeTab === tab.id)}
            onClick={() => setActiveTab(tab.id)}
          >
            {tab.icon}
            {t(tab.label)}
            {tab.id === 'library' && customCount != null && customCount > 0 && (
              <span>{customCount}</span>
            )}
            {tab.id === 'cache' && cacheCount != null && cacheCount > 0 && (
              <span>{cacheCount}</span>
            )}
          </DialogButton>
        ))}
      </div>
      <div style={{ flex: 1, minHeight: 0, display: 'flex', flexDirection: 'column' }}>
        <div style={{ display: 'flex', flexDirection: 'column', flex: 1, minHeight: 0 }}>
          {activeTab === 'nowplaying' && <NowPlayingTab />}
          {activeTab === 'settings' && <SettingsTab onUiRefresh={() => setUiTick((v) => v + 1)} />}
          {activeTab === 'cache' && <CacheModalContent />}
          {activeTab === 'library' && <LibraryModalContent onChanged={(map) => setGlobalCustomCount(Object.keys(map).length)} />}
        </div>
      </div>
      </div>
    </div>
  );
};
