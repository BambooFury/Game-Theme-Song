import React from 'react';
import { definePlugin, routerHook } from 'millennium';
import { loadSettingsOnce, startPolling, stopPolling, registerLaunchStop, unregisterLaunchStop, loadIgnoredOnce, startFocusWatch, stopFocusWatch } from './core/engine';
import { ManagerWindows } from './core/ManagerWindows';
import { setupMusicButtonFallback, removeMusicButtonFallback } from './core/LinuxButton';
import { SettingsTab } from './core/MainPopup';
import { openManagerPopup } from './settings/managerPopups';

export { hookedMusicButton } from './core/MusicButtonHook';

const SettingsContent: React.FC = () => {
	const [, setUiTick] = React.useState(0);
	return (
		<SettingsTab embedded onUiRefresh={() => setUiTick((value) => value + 1)} />
	);
};

export default definePlugin(() => {
	void loadSettingsOnce();
	void loadIgnoredOnce();
	const steamUrlRegistration = (window as any).SteamClient?.URL?.RegisterForRunSteamURL?.('open', (_param0: number, url: string) => {
		const path = String(url ?? '').toLowerCase().replace(/^steam:\/\//, '').replace(/^\/+/, '').split(/[?#]/, 1)[0];
		if (path === 'gamethemesong' || path === 'open/gamethemesong') openManagerPopup('main');
	});
	routerHook.addGlobalComponent('GTSManagerWindows', ManagerWindows);
	startPolling();
	registerLaunchStop();
	startFocusWatch();
	setupMusicButtonFallback();
	return {
		title: 'Game Theme Song',
		icon: <></>,
		content: <SettingsContent />,
		onDismount() {
			steamUrlRegistration?.unregister?.();
			routerHook.removeGlobalComponent('GTSManagerWindows');
			unregisterLaunchStop();
			stopFocusWatch();
			stopPolling();
			removeMusicButtonFallback();
		},
	};
});
