import { MessageEvents, util, worker } from '@kit.ArkTS';
import { adapterError, monotonicTime, WorkerRequest, WorkerResponse } from './SessionMessages';

type Listener = (session: string, type: string, json: string) => void;
type CommandResult = (code: string) => void;
const textEncoder = util.TextEncoder.create('utf-8');

class Session {
  readonly id: string = util.generateRandomUUID();
  readonly credentials: Map<string, number> = new Map<string, number>();
  readonly commands: Map<string, CommandResult> = new Map<string, CommandResult>();
  readonly listener: Listener;
  loggedOut: boolean = false;

  constructor(listener: Listener) {
    this.listener = listener;
  }
}

class SessionHost {
  private worker?: worker.ThreadWorker;
  private current?: Session;
  private closing?: string;
  private caPath?: string;
  private pushKit: boolean = false;

  configure(caPath: string, pushKit: boolean): boolean {
    if (!caPath.startsWith('/') || caPath.length > 4096 || caPath.includes('\u0000')) {
      return false;
    }
    this.caPath = caPath;
    this.pushKit = pushKit;
    return true;
  }

  open(filesDir: string, origin: string, account: string, listener: Listener): string {
    const session = new Session(listener);
    this.replace(session);
    if (!this.caPath || !filesDir.startsWith('/') || !/^[a-zA-Z0-9_-]{1,128}$/.test(account) || origin.length > 1024) {
      setTimeout(() => {
        if (this.current === session) {
          this.close(session.id);
          this.deliver(session, 'adapter_error', adapterError('invalid_input'));
        }
      }, 0);
      return session.id;
    }
    try {
      const thread = this.worker ?? this.startWorker();
      const request: WorkerRequest = {
        kind: 'open', session: session.id, origin: origin, account: account, filesDir: filesDir,
        caPath: this.caPath, pushKit: this.pushKit,
      };
      thread.postMessage(request);
    } catch {
      setTimeout(() => {
        if (this.current === session) {
          this.failed(this.worker);
        }
      }, 0);
    }
    return session.id;
  }

  close(id: string): boolean {
    if (this.current?.id !== id) {
      return false;
    }
    this.replace(undefined);
    const thread = this.worker;
    if (thread) {
      this.closing = id;
      const request: WorkerRequest = { kind: 'close', session: id };
      try {
        thread.postMessage(request);
      } catch {
        this.stopWorker(thread);
      }
    }
    return true;
  }

  invoke(id: string, method: string, json: string, result: CommandResult): void {
    const session = this.current;
    const thread = this.worker;
    if (session?.id !== id || !thread || session.loggedOut) {
      this.reply(result, 'closed');
      return;
    }
    if (textEncoder.encodeInto(method).length > 32 || json.length > 256 * 1024 ||
        textEncoder.encodeInto(json).length > 256 * 1024) {
      this.reply(result, 'invalid_input');
      return;
    }
    if (session.commands.size >= 64) {
      this.reply(result, 'busy');
      return;
    }
    const command = util.generateRandomUUID();
    session.commands.set(command, result);
    const request: WorkerRequest = { kind: 'invoke', session: id, id: command, method: method, json: json };
    try {
      thread.postMessage(request);
    } catch {
      this.failed(thread);
    }
  }

  answer(id: string, request: string, bearer?: string, expiry?: string): boolean {
    const session = this.current;
    const thread = this.worker;
    if (session?.id !== id || !thread) {
      return false;
    }
    const deadline = session.credentials.get(request);
    if (deadline === undefined || monotonicTime() >= deadline) {
      return false;
    }
    let expiresAtMs: number | undefined;
    if (bearer !== undefined) {
      if (bearer.length === 0 || bearer.length > 4096 || !/^[a-zA-Z0-9._~+\/=-]+$/.test(bearer) ||
          !expiry || !/^[1-9][0-9]{0,15}$/.test(expiry)) {
        return false;
      }
      expiresAtMs = Number(expiry);
      if (!Number.isSafeInteger(expiresAtMs) || expiresAtMs <= Date.now()) {
        return false;
      }
    }
    session.credentials.delete(request);
    const input: WorkerRequest = {
      kind: 'credential', session: id, id: request, bearer: bearer, expiry: expiresAtMs,
    };
    try {
      thread.postMessage(input);
      return true;
    } catch {
      this.failed(thread);
      return false;
    }
  }

  private startWorker(): worker.ThreadWorker {
    const thread = new worker.ThreadWorker('./SessionWorker.ets', { name: 'NewIMSession' });
    this.worker = thread;
    thread.onmessage = (event: MessageEvents): void => this.receive(thread, event.data as WorkerResponse);
    thread.onmessageerror = (): void => this.failed(thread);
    thread.onerror = (): void => this.failed(thread);
    thread.onexit = (): void => this.failed(thread);
    return thread;
  }

  private receive(thread: worker.ThreadWorker, response: WorkerResponse): void {
    if (this.worker !== thread) {
      return;
    }
    const session = this.current;
    if (response.kind === 'closed') {
      if (!session && this.closing === response.session) {
        this.stopWorker(thread);
      }
      return;
    }
    if (session?.id !== response.session) {
      return;
    }
    switch (response.kind) {
      case 'event':
        this.deliver(session, response.value ?? '', response.json ?? '{}');
        break;
      case 'credential':
        if (!session.loggedOut && response.id && response.deadline !== undefined && monotonicTime() < response.deadline) {
          session.credentials.clear();
          session.credentials.set(response.id, response.deadline);
          this.deliver(session, 'credential_required', response.json ?? '{}');
        }
        break;
      case 'credential_expired':
        session.credentials.delete(response.id ?? '');
        break;
      case 'logged_out':
        session.loggedOut = true;
        session.credentials.clear();
        break;
      case 'result': {
        const id = response.id ?? '';
        const result = session.commands.get(id);
        session.commands.delete(id);
        if (result) {
          this.complete(result, response.value ?? 'internal_failure');
        }
        break;
      }
      case 'failure':
        this.close(session.id);
        this.deliver(session, 'adapter_error', adapterError(response.value ?? 'internal_failure'));
        break;
    }
  }

  private failed(thread?: worker.ThreadWorker): void {
    if (this.worker !== thread) {
      return;
    }
    if (thread) {
      this.stopWorker(thread);
    }
    const session = this.current;
    this.replace(undefined);
    if (session) {
      this.deliver(session, 'adapter_error', adapterError('internal_failure'));
    }
  }

  private stopWorker(thread: worker.ThreadWorker): void {
    this.worker = undefined;
    this.closing = undefined;
    try {
      thread.terminate();
    } catch {
      // The worker may already have exited.
    }
  }

  private replace(next?: Session): void {
    const previous = this.current;
    this.current = next;
    previous?.credentials.clear();
    previous?.commands.forEach(result => this.reply(result, 'closed'));
    previous?.commands.clear();
  }

  private deliver(session: Session, type: string, json: string): void {
    try {
      session.listener(session.id, type, json);
    } catch {
      // A subscriber can fail independently of the session.
    }
  }

  private reply(result: CommandResult, code: string): void {
    setTimeout(() => this.complete(result, code), 0);
  }

  private complete(result: CommandResult, code: string): void {
    try {
      result(code);
    } catch {
      // Keep command delivery independent of the caller.
    }
  }
}

export const sessionHost = new SessionHost();
