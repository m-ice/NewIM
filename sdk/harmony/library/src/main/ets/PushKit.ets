import { UIAbility, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { pushService } from '@kit.PushKit';
import { validPushToken } from './PushRegistration';

const PUSH_WATCH_RETRY_MS = 2000;
const PUSH_INTERNAL_ERROR = 1000900001;

/** Read the click hint / 提取点击后的通用同步提示。 */
export function pushKitSyncMarker(want: Want): string | undefined {
  return want.parameters?.['newim'] === 'sync' ? 'sync' : undefined;
}

/** Bind an ability to the installation token / 在 UIAbility 中获取并监听安装令牌。 */
export function watchPushKitToken(ability: UIAbility, receive: (token: string) => void,
  unavailable?: () => void): () => void {
  let active = true;
  let registered = false;
  let retryTimer: number | undefined;
  let generation = 0;
  let latestToken: string | undefined;
  const cancelRetry = (): void => {
    if (retryTimer !== undefined) {
      clearTimeout(retryTimer);
      retryTimer = undefined;
    }
  };
  const retry = (action: () => void): void => {
    if (retryTimer !== undefined) {
      return;
    }
    retryTimer = setTimeout(() => {
      retryTimer = undefined;
      if (active) {
        action();
      }
    }, PUSH_WATCH_RETRY_MS);
  };
  const callback = (token: string): void => {
    if (active && validPushToken(token)) {
      generation += 1;
      latestToken = token;
      if (registered) {
        cancelRetry();
      }
      receive(token);
    }
  };
  const refresh = (): void => {
    const query = ++generation;
    const failed = (error?: BusinessError): void => {
      if (!active || query !== generation) {
        return;
      }
      const code = error?.code;
      if (registered && (code === PUSH_INTERNAL_ERROR || code === 1000900008 ||
          code === 1000900009 || code === 1000900011)) {
        retry(refresh);
      } else if (latestToken === undefined) {
        unavailable?.();
      }
    };
    try {
      pushService.getToken().then(token => {
        if (!active || query !== generation) {
          return;
        }
        if (!validPushToken(token)) {
          failed();
        } else if (token !== latestToken) {
          callback(token);
        }
      }, failed);
    } catch (error) {
      failed(error as BusinessError);
    }
  };
  const subscribe = (): void => {
    const before = generation;
    try {
      pushService.on('tokenUpdate', ability, callback);
      registered = true;
    } catch (error) {
      if ((error as BusinessError)?.code === PUSH_INTERNAL_ERROR) {
        retry(subscribe);
      }
      return;
    }
    if (generation === before) {
      // A token may have changed before the subscription recovered.
      refresh();
    }
  };
  subscribe();
  if (!registered && latestToken === undefined) {
    refresh();
  }
  return () => {
    active = false;
    latestToken = undefined;
    cancelRetry();
    if (registered) {
      registered = false;
      try {
        pushService.off('tokenUpdate', callback);
      } catch {
        // A queued callback remains fenced by active.
      }
    }
  };
}
