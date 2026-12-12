import { MessageEvents, url, util, worker } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { NewIMCredential, NewIMCredentialRequest, NewIMSession, NewIMSessionOptions, openNewIMSession } from '@newim/harmony';
import { isAccountEvent, monotonicTime, WorkerRequest, WorkerResponse } from './SessionMessages';

interface CredentialEvent {
  type: string;
  request: string;
  account: string;
  cause: string;
}

interface PendingCredential {
  timer: number;
  deadline: number;
  resolve: (value: NewIMCredential) => void;
  reject: (error: Error) => void;
}

interface Arguments {
  conversationId?: string | null;
  requestId?: string;
  request?: object;
  refresh?: boolean;
  collection?: string;
  afterId?: string | null;
  afterRequestId?: string | null;
  expectedVersion?: string;
  pinned?: boolean | null;
  muted?: boolean | null;
  draft?: string | null;
  after?: string | null;
  limit?: number;
  pinnedFirst?: boolean;
  frame?: string;
  clientId?: string;
  marker?: string;
  token?: string;
  allowed?: boolean;
}

interface NativeError {
  code?: string;
}

let active: string | undefined;
let sdk: NewIMSession | undefined;
let loggedOut: boolean = false;
const pending = new Map<string, PendingCredential>();

function post(response: WorkerResponse): void {
  worker.workerPort.postMessage(response);
}

function requestCredential(session: string, request: NewIMCredentialRequest): Promise<NewIMCredential> {
  return new Promise<NewIMCredential>((resolve, reject) => {
    if (session !== active || loggedOut) {
      reject(new Error('closed'));
      return;
    }
    cancelCredentials();
    const id = util.generateRandomUUID();
    const deadline = monotonicTime() + 8000;
    const timer = setTimeout(() => {
      if (!pending.delete(id)) {
        return;
      }
      reject(new Error('credential_timeout'));
      post({ kind: 'credential_expired', session: session, id: id });
    }, 8000);
    pending.set(id, { timer: timer, deadline: deadline, resolve: resolve, reject: reject });
    const event: CredentialEvent = {
      type: 'credential_required', request: id, account: request.account, cause: request.cause,
    };
    post({ kind: 'credential', session: session, id: id, deadline: deadline, json: JSON.stringify(event) });
  });
}

function answer(input: WorkerRequest): void {
  const id = input.id ?? '';
  const request = pending.get(id);
  if (!request) {
    return;
  }
  clearTimeout(request.timer);
  pending.delete(id);
  if (monotonicTime() >= request.deadline || input.bearer === undefined ||
      input.expiry === undefined || input.expiry <= Date.now()) {
    request.reject(new Error('credential_unavailable'));
    return;
  }
  request.resolve({ bearer: input.bearer, expiresAtMs: input.expiry });
}

function cancelCredentials(): void {
  pending.forEach(request => {
    clearTimeout(request.timer);
    request.reject(new Error('closed'));
  });
  pending.clear();
}

function close(): void {
  const previous = sdk;
  active = undefined;
  sdk = undefined;
  loggedOut = false;
  cancelCredentials();
  previous?.close();
}

function gatewayOrigin(value: string): string {
  const match = /^https:\/\/(?:\[[a-fA-F0-9:]+\]|[a-zA-Z0-9.-]+)(?::([0-9]{1,5}))?\/?$/.exec(value);
  const port = Number(match?.[1] ?? '443');
  if (!match || port < 1 || port > 65535) {
    throw new Error('invalid_input');
  }
  try {
    return url.URL.parseURL(value).origin;
  } catch {
    throw new Error('invalid_input');
  }
}

function accountDirectory(filesDir: string, origin: string, account: string): string {
  const hash = cryptoFramework.createMd('SHA256');
  const data = util.TextEncoder.create('utf-8').encodeInto(origin + '\n' + account);
  hash.updateSync({ data: data });
  let key = '';
  for (const byte of hash.digestSync().data) {
    key += byte.toString(16).padStart(2, '0');
  }
  return filesDir + '/newim_origin-' + key;
}

function open(input: WorkerRequest): void {
  close();
  const account = input.account;
  if (!input.origin || !account || !input.filesDir || !input.caPath) {
    throw new Error('invalid_input');
  }
  const origin = gatewayOrigin(input.origin);
  const session = input.session;
  const options: NewIMSessionOptions = {
    account: account, storageRoot: accountDirectory(input.filesDir, origin, account), httpsOrigin: origin,
    trustedCaPath: input.caPath, pushKit: input.pushKit,
    credentials: request => requestCredential(session, request),
  };
  active = session;
  sdk = openNewIMSession(options, event => {
    if (active === session && !(loggedOut && isAccountEvent(event.type))) {
      post({ kind: 'event', session: session, value: event.type, json: event.json });
    }
  });
}

function stringArg(value: string | undefined): string {
  if (typeof value !== 'string') {
    throw new Error('invalid_input');
  }
  return value;
}

function optionalString(value?: string | null): string | undefined {
  return value === null || value === undefined ? undefined : stringArg(value);
}

function optionalBoolean(value?: boolean | null): boolean | undefined {
  if (value === null || value === undefined) return undefined;
  if (typeof value !== 'boolean') throw new Error('invalid_input');
  return value;
}

function limitArg(value?: number): number {
  if (typeof value !== 'number' || !Number.isInteger(value) || value < -2147483648 || value > 2147483647) {
    throw new Error('invalid_input');
  }
  return value;
}

function invoke(session: NewIMSession, input: WorkerRequest): string {
  let args: Arguments;
  try {
    const value = JSON.parse(input.json ?? '') as Object | null;
    if (!value || typeof value !== 'object' || Array.isArray(value)) {
      return 'invalid_input';
    }
    args = value as Arguments;
  } catch {
    return 'invalid_input';
  }
  switch (input.method ?? '') {
    case 'selectConversation': session.selectConversation(optionalString(args.conversationId) ?? null); break;
    case 'refreshDirectory': session.refreshDirectory(); break;
    case 'send': session.send(stringArg(args.frame)); break;
    case 'resumeSend': session.resumeSend(stringArg(args.clientId)); break;
    case 'dismissSend': session.dismissSend(stringArg(args.clientId)); break;
    case 'listConversations':
      if (args.pinnedFirst !== undefined && typeof args.pinnedFirst !== 'boolean') return 'invalid_input';
      session.listConversations(limitArg(args.limit), optionalString(args.after), args.pinnedFirst);
      break;
    case 'getConversationSettings':
      session.getConversationSettings(stringArg(args.requestId), stringArg(args.conversationId ?? undefined));
      break;
    case 'updateConversationSettings':
      session.updateConversationSettings(stringArg(args.requestId), stringArg(args.conversationId ?? undefined),
        stringArg(args.expectedVersion), { pinned: optionalBoolean(args.pinned), muted: optionalBoolean(args.muted),
          draft: optionalString(args.draft) });
      break;
    case 'friendRequest':
      if (!args.request || typeof args.request !== 'object' || Array.isArray(args.request)) return 'invalid_input';
      session.friendRequest(stringArg(args.requestId), JSON.stringify(args.request));
      break;
    case 'syncFriends':
      if (args.refresh !== undefined && typeof args.refresh !== 'boolean') return 'invalid_input';
      session.syncFriends(stringArg(args.requestId), args.refresh ?? false, limitArg(args.limit));
      break;
    case 'listCachedFriends':
      session.listCachedFriends(stringArg(args.requestId), stringArg(args.collection), limitArg(args.limit),
        optionalString(args.afterId), optionalString(args.afterRequestId));
      break;
    case 'listMessages':
      session.listMessages(stringArg(args.conversationId ?? undefined), limitArg(args.limit), optionalString(args.after));
      break;
    case 'listPending': session.listPending(limitArg(args.limit), optionalString(args.after)); break;
    case 'resume': session.resume(); break;
    case 'syncFromNotification': session.syncFromNotification(stringArg(args.marker)); break;
    case 'setPushToken': session.setPushToken(stringArg(args.token)); break;
    case 'setPushNotificationPermission':
      if (typeof args.allowed !== 'boolean') return 'invalid_input';
      session.setPushNotificationPermission(args.allowed);
      break;
    case 'enablePushRegistration': session.setPushEnabled(true); break;
    case 'disablePushRegistration': session.setPushEnabled(false); break;
    case 'takeMetrics': session.takeMetrics(); break;
    case 'logout':
      loggedOut = true;
      cancelCredentials();
      post({ kind: 'logged_out', session: input.session });
      session.logout();
      break;
    default: return 'unsupported_method';
  }
  return '';
}

function stableCode(error: Error): string {
  const code = (error as NativeError)?.code ?? error?.message;
  switch (code) {
    case 'invalid_input':
    case 'NEWIM_HTTP_PROTOCOL':
    case 'NEWIM_TRUST_BUNDLE_INVALID':
    case 'NEWIM_PUSH_TOKEN_INVALID':
    case 'NEWIM_NATIVE_INVALID_INPUT': return 'invalid_input';
    case 'NEWIM_SESSION_CLOSED':
    case 'NEWIM_NATIVE_CLOSED': return 'closed';
    case 'NEWIM_NATIVE_BUSY': return 'busy';
    case 'NEWIM_PUSH_STORAGE_UNAVAILABLE':
    case 'NEWIM_NATIVE_STORE_UNAVAILABLE': return 'store_unavailable';
    case 'NEWIM_PUSH_NOT_CONFIGURED': return 'push_unavailable';
    default: return 'internal_failure';
  }
}

worker.workerPort.onmessage = (event: MessageEvents): void => {
  const input = event.data as WorkerRequest;
  if (input.kind === 'close') {
    try {
      close();
    } catch {
      // The retired session no longer has an observer.
    } finally {
      post({ kind: 'closed', session: input.session });
    }
    return;
  }
  try {
    switch (input.kind) {
      case 'open':
        open(input);
        break;
      case 'credential':
        if (active === input.session) {
          answer(input);
        }
        break;
      case 'invoke': {
        const code = active === input.session && sdk && !loggedOut
          ? invoke(sdk, input) : 'closed';
        post({ kind: 'result', session: input.session, id: input.id, value: code });
        break;
      }
    }
  } catch (error) {
    const code = stableCode(error as Error);
    if (input.kind === 'invoke') {
      post({ kind: 'result', session: input.session, id: input.id, value: code });
    } else {
      post({ kind: 'failure', session: input.session, value: code });
    }
  }
};
