import { UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { pushKitSyncMarker, watchPushKitToken } from '@newim/harmony';
import { readReferenceSession, referencePush } from './ReferencePush';

export default class ReferenceAbility extends UIAbility {
  private stopPush?: () => void;
  private pushConfigured: boolean = false;
  private pageLoaded: boolean = false;
  private requestedPermission: boolean = false;

  onCreate(want: Want): void {
    this.onNewWant(want);
    try {
      this.pushConfigured = readReferenceSession(this.context.filesDir)?.pushKit === true;
    } catch {
      hilog.warn(0x4e49, 'NewIM', 'Reference notification setup failed');
    }
  }

  onNewWant(want: Want): void {
    if (pushKitSyncMarker(want)) {
      referencePush.receiveClick();
    }
  }

  onDestroy(): void {
    this.pageLoaded = false;
    this.stopPushWatch();
    referencePush.reset();
  }

  onForeground(): void {
    AppStorage.setOrCreate('newimForeground', true);
    this.refreshPushPermission();
  }

  onBackground(): void {
    AppStorage.setOrCreate('newimForeground', false);
  }

  onWindowStageCreate(stage: window.WindowStage): void {
    try {
      stage.loadContent('pages/Index', (error) => {
        if (error?.code) {
          hilog.error(0x4e49, 'NewIM', 'Reference ability could not load its page');
          return;
        }
        this.pageLoaded = true;
        this.refreshPushPermission();
      });
    } catch {
      hilog.error(0x4e49, 'NewIM', 'Reference ability could not start its window');
    }
  }

  private refreshPushPermission(): void {
    if (!this.pushConfigured || !this.pageLoaded) {
      return;
    }
    try {
      const allowed = notificationManager.isNotificationEnabledSync();
      referencePush.receivePermission(allowed);
      const refreshToken = referencePush.takeTokenRefreshRequest();
      if (!allowed || refreshToken) {
        this.stopPushWatch();
      }
      if (!allowed && !this.requestedPermission) {
        this.requestedPermission = true;
        notificationManager.requestEnableNotification(this.context).then(
          () => this.refreshPushPermission(), () => this.refreshPushPermission());
      }
      if (allowed && !this.stopPush) {
        this.stopPush = watchPushKitToken(this, token => this.forwardPushToken(token), () => {
          referencePush.requestTokenRefresh();
          hilog.warn(0x4e49, 'NewIM', 'Push Kit token unavailable');
        });
      }
    } catch {
      this.markPermissionUnavailable();
    }
  }

  private forwardPushToken(token: string): void {
    if (!this.pageLoaded) {
      return;
    }
    try {
      const allowed = notificationManager.isNotificationEnabledSync();
      if (!allowed) {
        this.stopPushWatch();
      }
      referencePush.receivePermission(allowed);
      if (allowed) {
        referencePush.receiveToken(token);
      }
    } catch {
      this.markPermissionUnavailable();
    }
  }

  private stopPushWatch(): void {
    const stop = this.stopPush;
    this.stopPush = undefined;
    stop?.();
  }

  private markPermissionUnavailable(): void {
    referencePush.forgetPermission();
    hilog.warn(0x4e49, 'NewIM', 'Reference notification permission unavailable');
  }
}
