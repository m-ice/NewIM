import { worker, MessageEvents } from '@kit.ArkTS';
import { NewIMCore, NewIMCredential, NewIMEvent, NewIMSession, NewIMSessionOptions, openNewIMSession } from '@newim/harmony';
import { readReferenceSession, ReferenceSession, WorkerCommand } from '../ReferencePush';
import { ReferenceGateway } from '../ReferenceGateway';

interface CredentialRequest {
  type: string;
  operation: string;
}

let session: NewIMSession | undefined;
let gateway: ReferenceGateway | undefined;
let ready = false;
let syncPending = false;
let pushConfigured = false;
let notificationAllowed: boolean | undefined;

function announce(status: string): void {
  worker.workerPort.postMessage(status);
}

function syncFromClick(): void {
  syncPending = true;
  if (ready && session) {
    session.syncFromNotification('sync');
    syncPending = false;
  }
}

function onSessionEvent(event: NewIMEvent): void {
  if (event.type === 'ready') {
    ready = true;
    announce('ready');
    if (syncPending) {
      syncFromClick();
    }
  } else if (event.type === 'authorization_pending' || event.type === 'unavailable') {
    ready = false;
  } else if (event.type === 'adapter_error') {
    announce('failed');
  } else if (event.type.startsWith('push_')) {
    announce(event.type);
  }
  if (session) {
    gateway?.handle(event, session);
  }
}

function openReferenceSession(filesDir: string): boolean {
  const config = readReferenceSession(filesDir);
  if (!config) {
    return false;
  }
  if (config.gatewayCheck && config.conversationId) {
    gateway = new ReferenceGateway(filesDir, config.conversationId, config.gatewayCheck, next => {
      openConfiguredSession(filesDir, next);
    });
  }
  openConfiguredSession(filesDir, config);
  return true;
}

function openConfiguredSession(filesDir: string, config: ReferenceSession): void {
  if (!/^[a-zA-Z0-9_-]{1,128}$/.test(config.account)) {
    throw new Error('NEWIM_REFERENCE_CONFIG_INVALID');
  }
  const accountDir = filesDir + '/newim-' + config.account;
  const options: NewIMSessionOptions = {
    account: config.account, storageRoot: accountDir, httpsOrigin: config.origin,
    trustedCaPath: filesDir + '/newim-reference-ca.pem', pushKit: config.pushKit === true,
    credentials: async (): Promise<NewIMCredential> => {
      return { bearer: config.bearer, expiresAtMs: config.expiresAtMs };
    },
  };
  session?.close();
  session = undefined;
  ready = false;
  pushConfigured = false;
  session = openNewIMSession(options, onSessionEvent);
  if (config.conversationId) {
    session.selectConversation(config.conversationId);
  }
  if (options.pushKit) {
    pushConfigured = true;
    if (notificationAllowed !== undefined) {
      session.setPushNotificationPermission(notificationAllowed);
    }
    announce('push_configured');
  }
}

function checkLocalCore(filesDir: string): void {
  let core: NewIMCore | undefined;
  try {
    const accountDir = filesDir + '/newim-reference';
    core = new NewIMCore(accountDir, 'harmony_reference');
    core.submit('{"nowMs":10,"random":1,"event":{"type":"network_available"}}');
    const effect = core.next();
    if (effect) {
      const request = JSON.parse(effect) as CredentialRequest;
      if (request.type === 'credentials_required' && /^[1-9][0-9]*$/.test(request.operation)) {
        announce('ready');
        return;
      }
    }
    announce('failed');
  } finally {
    core?.close();
  }
}

worker.workerPort.onmessage = (message: MessageEvents): void => {
  const input = message.data as WorkerCommand;
  try {
    switch (input?.kind) {
      case 'open':
        if (input.value && !session && !openReferenceSession(input.value)) {
          checkLocalCore(input.value);
        }
        break;
      case 'resume':
        session?.resume();
        break;
      case 'push_token':
        if (pushConfigured && input.value) {
          session?.setPushToken(input.value);
        }
        break;
      case 'push_permission':
        if (input.value === 'granted' || input.value === 'denied') {
          notificationAllowed = input.value === 'granted';
          if (pushConfigured) {
            session?.setPushNotificationPermission(notificationAllowed);
          }
        }
        break;
      case 'push_enable':
        session?.setPushEnabled(true);
        break;
      case 'push_disable':
        session?.setPushEnabled(false);
        break;
      case 'push_click':
        syncFromClick();
        break;
      case 'close':
        try {
          session?.close();
        } finally {
          session = undefined;
          worker.workerPort.close();
        }
        break;
    }
  } catch {
    if (input?.kind === 'open') {
      gateway?.fail();
      session?.close();
      session = undefined;
    }
    announce('failed');
  }
};
