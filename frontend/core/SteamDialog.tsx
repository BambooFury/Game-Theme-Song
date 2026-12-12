import React, { useEffect } from 'react';
import { findModuleExport, ModalRoot } from 'millennium';
import { warn } from './log';

interface GenericDialogProps {
  readonly strTitle: string;
  onDismiss(): void;
  readonly popupWidth?: number;
  readonly popupHeight?: number;
  readonly minWidth?: number;
  readonly minHeight?: number;
  readonly resizable?: boolean;
  readonly fullscreen?: boolean;
  readonly modal?: boolean;
  readonly saveDimensionsKey?: string;
}

const GenericDialog = findModuleExport(
  (e: any) =>
    e?.toString?.()?.includes('.popupHeight') === true
    && e?.toString?.()?.includes('.popupWidth') === true
    && e?.toString?.()?.includes('.onlyPopoutIfNeeded') === true,
) as unknown as React.FC<GenericDialogProps & { children?: React.ReactNode }> | null | undefined;

export const SteamDialog: React.FC<GenericDialogProps & { children?: React.ReactNode }> = ({ children, ...props }) => {
  const { onDismiss } = props;
  useEffect(() => {
    if (!GenericDialog) {
      warn('plugin window unavailable: Steam dialog module not found');
      onDismiss();
    }
  }, [onDismiss]);

  if (!GenericDialog) return null;

  return (
    <GenericDialog modal={false} {...props}>
      <ModalRoot onCancel={props.onDismiss}>{children}</ModalRoot>
    </GenericDialog>
  );
};
