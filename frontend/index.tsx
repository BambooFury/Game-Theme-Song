import React from 'react';
import { definePlugin, routerHook, ButtonItem } from 'millennium';
import { loadSettingsOnce, startPolling, stopPolling, registerLaunchStop, unregisterLaunchStop, loadIgnoredOnce, startFocusWatch, stopFocusWatch } from './core/engine';
import { ManagerWindows } from './core/ManagerWindows';
import { setupMusicButtonFallback, removeMusicButtonFallback } from './core/LinuxButton';
import { openManagerPopup } from './settings/managerPopups';
import { t } from './core/i18n';

export { hookedMusicButton } from './core/MusicButtonHook';

const SettingsContent: React.FC = () => (
	<ButtonItem
		layout="below"
		label={t('Open Game Theme Song')}
		description={t('Opens the music player and its settings.')}
		onClick={() => openManagerPopup('main')}
	>
		{t('Open')}
	</ButtonItem>
);

export default definePlugin(() => {
	void loadSettingsOnce();
	void loadIgnoredOnce();
	const steamUrlRegistration = (window as any).SteamClient?.URL?.RegisterForRunSteamURL?.('open/gamethemesong', () => openManagerPopup('main'));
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
