import { PushRecordStore, PushRegistration, validPushToken } from './PushRegistration';

export interface NewIMEvent {
  type: string;
  json: string;
}

export interface NewIMCredentialRequest {
  account: string;
  cause: string;
}

export interface NewIMCredential {
  bearer: string;
  expiresAtMs: number;
}

export type NewIMCredentialProvider = (request: NewIMCredentialRequest) => Promise<NewIMCredential>;
export type NewIMListener = (event: NewIMEvent) => void;

export interface NewIMConversationSettingsPatch {
  pinned?: boolean;
  muted?: boolean;
  draft?: string;
}

export class NewIMSessionError extends Error {
  readonly code: string;

  constructor(code: string) {
    super(code);
    this.code = code;
  }
}

export interface SessionCore {
  submit(input: string): void;
  next(): string | undefined;
  close(): void;
}

export interface HttpReply {
  status: number;
  body: string;
}

export interface HttpCall {
  response: Promise<HttpReply>;
  cancel(): void;
}

export interface SocketEvent {
  kind: number;
  detail: number;
  body: string;
}

export interface GatewaySocket {
  subscribe(body: string): void;
  next(): SocketEvent | undefined;
  close(): void;
}

export interface GatewayTransport {
  request(method: string, path: string, bearer: string, body: string, maximumBytes: number): HttpCall;
  open(bearer: string): GatewaySocket;
}

interface CoreEffect {
  type: string;
  operation?: string;
  cause?: string;
  method?: string;
  path?: string;
  body?: string;
  subprotocol?: string;
}

interface CoreInput {
  type: string;
  operation?: string;
  account?: string;
  verified?: boolean;
  expiresAtMs?: number;
  status?: number;
  body?: string;
  subprotocol?: string;
  code?: number;
  reason?: string;
  conversationId?: string | null;
  requestId?: string;
  expectedVersion?: string;
  pinned?: boolean;
  muted?: boolean;
  draft?: string;
  clientId?: string;
  marker?: string;
  after?: string;
  limit?: number;
  pinnedFirst?: boolean;
  request?: object;
  refresh?: boolean;
  collection?: string;
  afterId?: string;
  afterRequestId?: string;
}

interface Envelope {
  nowMs: number;
  random: number;
  event: CoreInput;
}

interface Profile {
  userId: string;
}

interface ProfileReply {
  version: number;
  profile?: Profile;
}

interface Pending {
  call?: HttpCall;
}

interface Authorization {
  operation: string;
  credential: NewIMCredential;
}

interface OpenSocket {
  operation: string;
  authorization: Authorization;
  transport: GatewaySocket;
}

interface AdapterError {
  type: string;
  code: string;
}

interface Announcement {
  event: NewIMEvent;
  confirmedWrite: boolean;
}

interface NativeError {
  code?: string;
}

const GATEWAY_PATH = '/api/v1/gateway';
const GATEWAY_SUBPROTOCOL = 'newim.v1';
const MAX_RESPONSE = 512 * 1024;
const MAX_PENDING = 32;
const MAX_EVENTS = 128;
const MAX_FRAME_GROUP = 8;
const CLOCK_INTERVAL = 1000;
const SOCKET_INTERVAL = 50;
const FRIEND_WRITES: string[] = ['apply', 'respond', 'remark', 'remove'];

function adapterCode(error: Error): string {
  if (error instanceof NewIMSessionError) {
    return error.code;
  }
  const code = (error as NativeError)?.code;
  if (code === 'NEWIM_NATIVE_INVALID_INPUT' || code === 'NEWIM_NATIVE_CLOSED' ||
      code === 'NEWIM_NATIVE_BUSY' || code === 'NEWIM_NATIVE_STORE_UNAVAILABLE' ||
      code === 'NEWIM_NATIVE_INTERNAL_FAILURE') {
    return code;
  }
  return 'NEWIM_ADAPTER_FAILURE';
}

function transportReason(error: Error): string {
  const code = (error as NativeError)?.code;
  return code === 'NEWIM_HTTP_PROTOCOL' || code === 'NEWIM_NATIVE_INVALID_INPUT' ? 'protocol' : 'temporary';
}

/** One account and one serial Worker / 单账号会话由独立 Worker 持有。 */
export class NewIMSession {
  private readonly account: string;
  private readonly core: SessionCore;
  private readonly transport: GatewayTransport;
  private readonly credentials: NewIMCredentialProvider;
  private readonly listener: NewIMListener;
  private readonly push?: PushRegistration;
  private readonly pending: Map<string, Pending> = new Map<string, Pending>();
  private readonly immediateFailures: Set<string> = new Set<string>();
  private readonly announcements: Announcement[] = [];
  private authorization?: Authorization;
  private socket?: OpenSocket;
  private metrics?: HttpCall;
  private socketTimer?: number;
  private clockTimer?: number;
  private stopNetwork?: () => void;
  private scheduled: boolean = false;
  private notificationGeneration: number = 0;
  private closed: boolean = false;
  private loggingOut: boolean = false;
  private lastTime: number = 0;

  constructor(account: string, core: SessionCore, transport: GatewayTransport,
    credentials: NewIMCredentialProvider, listener: NewIMListener, pushStore?: PushRecordStore) {
    this.account = account;
    this.core = core;
    this.transport = transport;
    this.credentials = credentials;
    this.listener = listener;
    if (pushStore) {
      try {
        this.push = new PushRegistration(pushStore, transport, (type, rejected) => this.notifyPush(type, rejected));
      } catch {
        throw new NewIMSessionError('NEWIM_PUSH_STORAGE_UNAVAILABLE');
      }
    }
  }

  start(watch: (receive: (event: string) => void) => (() => void)): void {
    this.requireOpen();
    if (this.clockTimer !== undefined) {
      return;
    }
    this.clockTimer = setInterval(() => {
      const authorization = this.authorization;
      if (authorization && authorization.credential.expiresAtMs <= Math.max(this.lastTime, Date.now()) &&
          this.invalidate(authorization)) {
        this.notifyAuthorizationPending();
      }
      this.deliver({ type: 'tick' });
      this.push?.synchronize();
    }, CLOCK_INTERVAL);
    this.stopNetwork = watch(event => this.deliver({ type: event }));
  }

  selectConversation(conversationId: string | null): void {
    this.submit({ type: 'select_conversation', conversationId: conversationId });
  }

  refreshDirectory(): void {
    this.submit({ type: 'refresh_directory' });
  }

  /** Enqueue a v1 send frame / 提交当前协议的发送帧，持久回执由事件返回。 */
  send(frame: string): void {
    this.submit({ type: 'queue_send', body: frame });
  }

  resumeSend(clientId: string): void {
    this.submit({ type: 'resume_send', clientId: clientId });
  }

  dismissSend(clientId: string): void {
    this.submit({ type: 'dismiss_send', clientId: clientId });
  }

  /** Pass the previous cursor unchanged / 续页游标原样传回。 */
  listConversations(limit: number, after?: string, pinnedFirst?: boolean): void {
    this.submit({ type: 'list_conversations', limit: limit, after: after, pinnedFirst: pinnedFirst });
  }

  /** Read account settings / 读取当前账号的会话设置，事件带回请求标识。 */
  getConversationSettings(requestId: string, conversationId: string): void {
    this.submit({ type: 'get_conversation_settings', requestId: requestId, conversationId: conversationId });
  }

  /** Update by version / 按版本更新指定字段，空字符串清理草稿。 */
  updateConversationSettings(requestId: string, conversationId: string, expectedVersion: string,
    patch: NewIMConversationSettingsPatch): void {
    this.submit({ type: 'update_conversation_settings', requestId: requestId, conversationId: conversationId,
      expectedVersion: expectedVersion, pinned: patch.pinned, muted: patch.muted, draft: patch.draft });
  }

  /** Submit a friend command / 提交好友命令，服务端结果由监听器回传。 */
  friendRequest(requestId: string, requestJson: string): void {
    this.requireOpen();
    let request: object;
    try {
      request = JSON.parse(requestJson) as object;
    } catch {
      throw new NewIMSessionError('NEWIM_NATIVE_INVALID_INPUT');
    }
    if (!request || typeof request !== 'object' || Array.isArray(request)) {
      throw new NewIMSessionError('NEWIM_NATIVE_INVALID_INPUT');
    }
    this.submit({ type: 'friend_request', requestId: requestId, request: request });
  }

  /** Commit one cache page / 提交一页好友同步，hasMore 为真时继续调用。 */
  syncFriends(requestId: string, refresh: boolean, limit: number): void {
    this.submit({ type: 'sync_friends', requestId: requestId, refresh: refresh, limit: limit });
  }

  /** Read a published page / 读取已发布的好友视图，续页沿用两个游标字段。 */
  listCachedFriends(requestId: string, collection: string, limit: number, afterId?: string,
    afterRequestId?: string): void {
    this.submit({ type: 'list_cached_friends', requestId: requestId, collection: collection, limit: limit,
      afterId: afterId, afterRequestId: afterRequestId });
  }

  listMessages(conversationId: string, limit: number, after?: string): void {
    this.submit({ type: 'list_messages', conversationId: conversationId, limit: limit, after: after });
  }

  listPending(limit: number, after?: string): void {
    this.submit({ type: 'list_pending', limit: limit, after: after });
  }

  syncFromNotification(marker: string): void {
    this.submit({ type: 'notification', marker: marker });
  }

  /** Report the current installation token / 上报当前安装令牌。 */
  setPushToken(token: string): void {
    const push = this.requirePush();
    if (!validPushToken(token)) {
      throw new NewIMSessionError('NEWIM_PUSH_TOKEN_INVALID');
    }
    push.setToken(token);
  }

  /** Persist notification choice for the current account / 持久化当前账号的通知选择。 */
  setPushEnabled(enabled: boolean): void {
    this.requirePush().setEnabled(enabled);
  }

  /** Update system permission for this session / 同步会话的系统通知授权状态。 */
  setPushNotificationPermission(allowed: boolean): void {
    this.requirePush().setPermission(allowed);
  }

  resume(): void {
    this.submit({ type: 'resume' });
  }

  takeMetrics(): void {
    this.submit({ type: 'take_metrics' });
  }

  logout(): void {
    this.requireOpen();
    this.loggingOut = true;
    this.announcements.length = 0;
    this.push?.logout();
    this.resetTransport();
    this.step({ type: 'logout' });
  }

  close(): void {
    if (this.closed) {
      return;
    }
    this.closed = true;
    if (this.clockTimer !== undefined) {
      clearInterval(this.clockTimer);
      this.clockTimer = undefined;
    }
    try {
      this.stopNetwork?.();
    } finally {
      this.announcements.length = 0;
      try {
        try {
          this.push?.close();
        } finally {
          this.resetTransport();
        }
      } finally {
        this.core.close();
      }
    }
  }

  private requireOpen(): void {
    if (this.closed || this.loggingOut) {
      throw new NewIMSessionError('NEWIM_SESSION_CLOSED');
    }
  }

  private requirePush(): PushRegistration {
    this.requireOpen();
    if (!this.push) {
      throw new NewIMSessionError('NEWIM_PUSH_NOT_CONFIGURED');
    }
    return this.push;
  }

  private submit(input: CoreInput): void {
    this.requireOpen();
    this.step(input);
  }

  private deliver(input: CoreInput): void {
    if (this.closed || (this.loggingOut && input.type !== 'tick')) {
      return;
    }
    try {
      this.step(input);
    } catch (error) {
      this.report(adapterCode(error as Error));
    }
  }

  private step(input: CoreInput): void {
    this.lastTime = Math.max(this.lastTime, Date.now());
    const envelope: Envelope = {
      nowMs: this.lastTime, random: Math.floor(Math.random() * 0x100000000), event: input,
    };
    let failure: string | undefined;
    try {
      this.core.submit(JSON.stringify(envelope));
    } catch (error) {
      failure = adapterCode(error as Error);
    }
    for (let i = 0; i < MAX_EVENTS; i++) {
      const raw = this.core.next();
      if (raw === undefined) {
        if (failure) {
          throw new NewIMSessionError(failure);
        }
        return;
      }
      this.perform(JSON.parse(raw) as CoreEffect, raw);
    }
    this.close();
    throw new NewIMSessionError('NEWIM_ADAPTER_EVENT_LIMIT');
  }

  private perform(effect: CoreEffect, raw: string): void {
    switch (effect.type) {
      case 'credentials_required':
        if (!this.loggingOut && effect.operation && effect.cause) {
          this.requestCredentials(effect.operation, effect.cause);
        }
        return;
      case 'http':
      case 'metrics':
        if (!this.loggingOut && effect.path && effect.method && effect.body !== undefined) {
          this.requestHttp(effect.operation, effect.method, effect.path, effect.body);
        }
        return;
      case 'open_socket':
        if (!this.loggingOut && effect.operation) {
          this.openSocket(effect.operation, effect.path, effect.subprotocol);
        }
        return;
      case 'subscribe':
        if (!this.loggingOut && effect.operation && effect.body !== undefined) {
          this.subscribe(effect.operation, effect.body);
        }
        return;
      case 'cancel':
        if (effect.operation) {
          this.cancel(effect.operation);
        }
        return;
      default:
        this.notify({ type: effect.type, json: raw },
          effect.type === 'friend_result' && effect.operation !== undefined && FRIEND_WRITES.includes(effect.operation));
    }
  }

  private requestCredentials(operation: string, cause: string): void {
    if (this.invalidate(this.authorization)) {
      this.notifyAuthorizationPending();
    }
    const task = this.bind(operation);
    if (!task) {
      return;
    }
    const request: NewIMCredentialRequest = { account: this.account, cause: cause };
    Promise.resolve().then(() => this.acquireCredential(operation, task, request));
  }

  private async acquireCredential(operation: string, task: Pending, request: NewIMCredentialRequest): Promise<void> {
    if (!this.isCurrent(operation, task)) {
      return;
    }
    try {
      const candidate = await this.credentials(request);
      if (!this.isCurrent(operation, task)) {
        return;
      }
      if (!candidate) {
        this.finishFailure(operation, task, 'unauthorized');
        return;
      }
      await this.checkCredential(operation, task, { bearer: candidate.bearer, expiresAtMs: candidate.expiresAtMs });
    } catch (error) {
      this.finishFailure(operation, task, transportReason(error as Error));
    }
  }

  private async checkCredential(operation: string, task: Pending, candidate: NewIMCredential): Promise<void> {
    if (!this.isCurrent(operation, task)) {
      return;
    }
    if (!Number.isSafeInteger(candidate.expiresAtMs) ||
        candidate.expiresAtMs <= Math.max(this.lastTime, Date.now())) {
      this.finishFailure(operation, task, 'expired');
      return;
    }
    const call = this.transport.request('GET', '/api/v1/users/me', candidate.bearer, '', 16 * 1024);
    task.call = call;
    const response = await call.response;
    if (!this.isCurrent(operation, task)) {
      return;
    }
    if (response.status !== 200) {
      this.finishFailure(operation, task, response.status === 401 ? 'unauthorized' : 'temporary');
      return;
    }
    let profile: ProfileReply;
    try {
      profile = JSON.parse(response.body) as ProfileReply;
    } catch {
      this.finishFailure(operation, task, 'protocol');
      return;
    }
    if (profile?.version !== 1 || profile.profile?.userId !== this.account) {
      this.finishFailure(operation, task, 'unauthorized');
      return;
    }
    if (candidate.expiresAtMs <= Math.max(this.lastTime, Date.now())) {
      this.finishFailure(operation, task, 'expired');
      return;
    }
    this.pending.delete(operation);
    const authorization: Authorization = { operation: operation, credential: candidate };
    this.authorization = authorization;
    try {
      this.step({ type: 'credentials', operation: operation, account: this.account,
        verified: true, expiresAtMs: candidate.expiresAtMs });
      if (this.authorization === authorization) {
        this.push?.authorize(authorization.credential);
      }
    } catch (error) {
      this.invalidate(authorization);
      this.report(adapterCode(error as Error));
    }
  }

  private requestHttp(operation: string | undefined, method: string, path: string, body: string): void {
    if (!operation && this.metrics) {
      return;
    }
    const authorization = this.authorization;
    if (!authorization || authorization.credential.expiresAtMs <= Math.max(this.lastTime, Date.now())) {
      if (operation) {
        this.failLater(operation, authorization ? 'expired' : 'unauthorized');
      }
      return;
    }
    const task = operation ? this.bind(operation) : undefined;
    if (operation && !task) {
      return;
    }
    try {
      const call = this.transport.request(method, path, authorization.credential.bearer, body, MAX_RESPONSE);
      if (task) {
        task.call = call;
      } else {
        this.metrics = call;
      }
      call.response.then(reply => {
        if (this.metrics === call) {
          this.metrics = undefined;
          if (reply.status === 401) {
            this.rejectAuthorization(authorization);
          }
          return;
        }
        if (operation && task && this.isCurrent(operation, task)) {
          this.pending.delete(operation);
          const rejected = reply.status === 401 && this.invalidate(authorization);
          this.deliver({ type: 'http', operation: operation, verified: true, status: reply.status, body: reply.body });
          if (rejected) {
            this.notifyAuthorizationPending();
          }
        }
      }).catch((error: Error) => {
        if (this.metrics === call) {
          this.metrics = undefined;
        }
        if (operation && task) {
          this.finishFailure(operation, task, transportReason(error));
        }
      });
    } catch (error) {
      if (operation && task) {
        Promise.resolve().then(() => this.finishFailure(operation, task, transportReason(error as Error)));
      }
    }
  }

  private openSocket(operation: string, path?: string, protocol?: string): void {
    this.closeSocket();
    const authorization = this.authorization;
    if (path !== GATEWAY_PATH || protocol !== GATEWAY_SUBPROTOCOL) {
      this.failLater(operation, 'protocol');
    } else if (!authorization || authorization.credential.expiresAtMs <= Math.max(this.lastTime, Date.now())) {
      this.failLater(operation, authorization ? 'expired' : 'unauthorized');
    } else {
      try {
        const socket: OpenSocket = {
          operation: operation, authorization: authorization,
          transport: this.transport.open(authorization.credential.bearer),
        };
        this.socket = socket;
        this.socketTimer = setInterval(() => this.pollSocket(socket), SOCKET_INTERVAL);
      } catch (error) {
        this.failLater(operation, transportReason(error as Error));
      }
    }
  }

  private subscribe(operation: string, body: string): void {
    const socket = this.socket;
    if (!socket || socket.operation !== operation) {
      return;
    }
    try {
      socket.transport.subscribe(body);
    } catch (error) {
      const reason = transportReason(error as Error);
      Promise.resolve().then(() => this.failSocket(socket, reason));
    }
  }

  private pollSocket(socket: OpenSocket): void {
    try {
      for (let i = 0; i < MAX_FRAME_GROUP && this.socket === socket; i++) {
        const event = socket.transport.next();
        if (!event) {
          return;
        }
        switch (event.kind) {
          case 1:
            this.deliver({ type: 'socket_opened', operation: socket.operation,
              verified: true, subprotocol: GATEWAY_SUBPROTOCOL });
            break;
          case 2:
            this.deliver({ type: 'socket_subscribed', operation: socket.operation });
            break;
          case 3:
            this.deliver({ type: 'frame', operation: socket.operation, body: event.body });
            break;
          case 4:
            this.closeSocket();
            const revoked = event.detail === 1008 && (event.body === 'session_revoked' || event.body === 'device_limit') &&
              this.invalidate(socket.authorization);
            this.deliver({ type: 'socket_closed', operation: socket.operation, code: event.detail, reason: event.body });
            if (revoked) {
              this.notifyAuthorizationPending();
            }
            return;
          case 5:
            this.failSocket(socket, event.detail === 2 ? 'unauthorized' : event.detail === 1 ? 'temporary' : 'protocol');
            return;
          default:
            this.failSocket(socket, 'protocol');
            return;
        }
      }
    } catch (error) {
      this.failSocket(socket, transportReason(error as Error));
    }
  }

  private failSocket(socket: OpenSocket, reason: string): void {
    if (this.socket !== socket) {
      return;
    }
    this.closeSocket();
    const rejected = reason === 'unauthorized' && this.invalidate(socket.authorization);
    this.deliver({ type: 'transport_failed', operation: socket.operation, reason: reason });
    if (rejected) {
      this.notifyAuthorizationPending();
    }
  }

  private closeSocket(): void {
    const socket = this.socket;
    this.socket = undefined;
    if (this.socketTimer !== undefined) {
      clearInterval(this.socketTimer);
      this.socketTimer = undefined;
    }
    socket?.transport.close();
  }

  private bind(operation: string): Pending | undefined {
    if (this.pending.size >= MAX_PENDING) {
      this.failLater(operation, 'temporary');
      return undefined;
    }
    const pending: Pending = {};
    this.pending.set(operation, pending);
    return pending;
  }

  private isCurrent(operation: string, task: Pending): boolean {
    return !this.closed && !this.loggingOut && this.pending.get(operation) === task;
  }

  private finishFailure(operation: string, task: Pending, reason: string): void {
    if (this.isCurrent(operation, task)) {
      this.pending.delete(operation);
      this.deliver({ type: 'transport_failed', operation: operation, reason: reason });
    }
  }

  private failLater(operation: string, reason: string): void {
    this.immediateFailures.add(operation);
    Promise.resolve().then(() => {
      if (this.immediateFailures.delete(operation)) {
        this.deliver({ type: 'transport_failed', operation: operation, reason: reason });
      }
    });
  }

  private cancel(operation: string): void {
    this.immediateFailures.delete(operation);
    const task = this.pending.get(operation);
    this.pending.delete(operation);
    task?.call?.cancel();
    if (this.socket?.operation === operation) {
      this.closeSocket();
    }
  }

  private resetTransport(): void {
    this.invalidate(this.authorization);
    this.immediateFailures.clear();
    this.metrics?.cancel();
    this.metrics = undefined;
    const pending = Array.from(this.pending.values());
    this.pending.clear();
    for (const task of pending) {
      task.call?.cancel();
    }
    this.closeSocket();
  }

  private invalidate(authorization?: Authorization): boolean {
    if (!authorization || this.authorization !== authorization) {
      return false;
    }
    this.authorization = undefined;
    const receipts = this.announcements.filter(item => item.confirmedWrite);
    this.announcements.length = 0;
    this.announcements.push(...receipts);
    this.notificationGeneration++;
    this.push?.invalidate(authorization.credential);
    return true;
  }

  private notifyAuthorizationPending(): void {
    this.notify({ type: 'authorization_pending', json: '{"type":"authorization_pending"}' });
  }

  private rejectAuthorization(authorization: Authorization): void {
    if (this.invalidate(authorization)) {
      this.deliver({ type: 'credentials_rejected', operation: authorization.operation, verified: true });
      this.notifyAuthorizationPending();
    }
  }

  private report(code: string): void {
    const error: AdapterError = { type: 'adapter_error', code: code };
    this.notify({ type: error.type, json: JSON.stringify(error) });
  }

  private notifyPush(type: string, rejected?: NewIMCredential): void {
    const authorization = this.authorization;
    if (rejected && authorization?.credential === rejected) {
      this.rejectAuthorization(authorization);
    }
    const effect: CoreEffect = { type: type };
    const event: NewIMEvent = { type: type, json: JSON.stringify(effect) };
    if (!this.loggingOut) {
      this.notify(event);
    } else if (type === 'push_unregistered' || type === 'push_cleanup_unconfirmed') {
      Promise.resolve().then(() => {
        if (!this.closed) {
          this.callListener(event);
        }
      });
    }
  }

  private callListener(event: NewIMEvent): void {
    try {
      this.listener(event);
    } catch {
      // An app observer cannot interrupt the native event loop.
    }
  }

  private notify(event: NewIMEvent, confirmedWrite: boolean = false): void {
    this.announcements.push({ event: event, confirmedWrite: confirmedWrite });
    if (this.scheduled) {
      return;
    }
    this.scheduled = true;
    Promise.resolve().then(() => {
      this.scheduled = false;
      const count = this.announcements.length;
      const generation = this.notificationGeneration;
      for (let i = 0; i < count; i++) {
        if (this.closed || this.loggingOut || this.notificationGeneration !== generation) {
          return;
        }
        const current = this.announcements.shift();
        if (current) {
          this.callListener(current.event);
        }
      }
    });
  }
}
