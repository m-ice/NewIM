import { GatewayTransport, HttpCall, HttpReply, NewIMCredential } from './SessionRuntime';

export interface PushRecord {
  disabled: boolean;
  pendingPut: boolean;
  version?: string;
  authorization?: string;
}

export interface PushRecordStore {
  read(): PushRecord;
  write(next: PushRecord): void;
  fingerprint(bearer: string): string;
}

interface Attempt {
  credential: NewIMCredential;
  value: string;
  put: boolean;
  stopped: boolean;
  confirmed?: RegistrationReply;
}

interface RegistrationReply {
  version?: string;
}

interface RegistrationBody {
  provider: string;
  token?: string;
  version?: string;
}

const PATH = '/api/v1/push/registration';
const MAX_REPLY = 4096;
const RETRY_MS = 5000;
const RATE_LIMIT_MS = 60000;

export function validPushVersion(value?: string): boolean {
  return typeof value === 'string' && /^[1-9][0-9]{0,18}$/.test(value) &&
    (value.length < 19 || value <= '9223372036854775807');
}

export function validPushToken(token: string): boolean {
  return typeof token === 'string' && /^[\x21-\x7e]{1,4096}$/.test(token);
}

export class PushRegistration {
  private readonly store: PushRecordStore;
  private readonly transport: GatewayTransport;
  private readonly report: (type: string, rejected?: NewIMCredential) => void;
  private record: PushRecord;
  private disabled: boolean;
  private permissionAllowed: boolean = true;
  private current?: NewIMCredential;
  private retiring?: NewIMCredential;
  private token?: string;
  private registered?: Attempt;
  private attempt?: Attempt;
  private inFlight?: HttpCall;
  private cleanupStatus: string = '';
  private retryAt: number = 0;
  private loggedOut: boolean = false;
  private closed: boolean = false;

  constructor(store: PushRecordStore, transport: GatewayTransport,
    report: (type: string, rejected?: NewIMCredential) => void) {
    this.store = store;
    this.transport = transport;
    this.report = report;
    this.record = store.read();
    this.disabled = this.record.disabled;
  }

  authorize(credential: NewIMCredential): void {
    this.current = credential;
    this.synchronize();
  }

  invalidate(credential: NewIMCredential): void {
    if (this.current === credential) {
      this.current = undefined;
    }
    this.synchronize();
  }

  setToken(token: string): void {
    if (!this.permissionAllowed) {
      return;
    }
    this.token = token;
    this.synchronize();
  }

  setPermission(allowed: boolean): void {
    if (this.permissionAllowed === allowed) {
      return;
    }
    this.permissionAllowed = allowed;
    this.cleanupStatus = '';
    this.retryAt = 0;
    if (!allowed) {
      this.token = undefined;
      this.stopPendingPut();
    }
    this.synchronize();
  }

  setEnabled(enabled: boolean): void {
    const disabled = !enabled;
    if (this.disabled !== disabled) {
      this.cleanupStatus = '';
      this.retryAt = 0;
    }
    this.disabled = disabled;
    if (this.disabled) {
      this.stopPendingPut();
    }
    this.synchronize();
  }

  logout(): void {
    if (!this.registrationBlocked()) {
      this.retryAt = 0;
    }
    this.loggedOut = true;
    const attempted = this.attempt?.credential;
    this.retiring = attempted && attempted.expiresAtMs > Date.now() ? attempted : this.current;
    this.current = undefined;
    this.token = undefined;
    this.cleanupStatus = '';
    this.stopPendingPut();
    this.synchronize();
  }

  synchronize(): void {
    if (this.closed) {
      return;
    }
    const now = Date.now();
    try {
      this.savePreference();
      if (this.inFlight || now < this.retryAt) {
        return;
      }
      if (this.attempt?.confirmed) {
        this.saveConfirmed(this.attempt, this.attempt.confirmed);
        return;
      }
      if (this.retiring && now >= this.retiring.expiresAtMs) {
        this.retiring = undefined;
      }
      const credential = this.retiring ?? this.current;
      if (!credential || now >= credential.expiresAtMs) {
        if (this.registrationBlocked()) {
          this.cleanup(this.outstanding() ? 'push_cleanup_unconfirmed' : 'push_unregistered');
        }
        return;
      }

      const attempt = this.attempt;
      if (!attempt || attempt.credential !== credential || attempt.stopped ||
          (attempt.put && attempt.value !== this.token)) {
        this.attempt = this.nextAttempt(credential);
      }
      if (this.attempt) {
        this.send(this.attempt);
      }
    } catch {
      this.retry();
    }
  }

  close(): void {
    this.closed = true;
    const call = this.inFlight;
    this.inFlight = undefined;
    this.attempt = undefined;
    this.registered = undefined;
    this.current = undefined;
    this.retiring = undefined;
    this.token = undefined;
    call?.cancel();
  }

  private nextAttempt(credential: NewIMCredential): Attempt | undefined {
    if (this.registrationBlocked()) {
      if (!this.outstanding()) {
        this.retiring = undefined;
        this.cleanup('push_unregistered');
        return undefined;
      }
      const version = this.record.version;
      if (this.record.pendingPut || !version || this.store.fingerprint(credential.bearer) !== this.record.authorization) {
        this.cleanup('push_cleanup_unconfirmed');
        return undefined;
      }
      return { credential: credential, value: version, put: false, stopped: false };
    }
    // A PUT with an unknown outcome can have replaced the confirmed token.
    const unchanged = !this.record.pendingPut && this.registered?.credential === credential &&
      this.registered.value === this.token;
    if (!this.token || unchanged) {
      return undefined;
    }
    if (!this.record.pendingPut) {
      this.save({
        disabled: this.disabled, pendingPut: true, version: this.record.version, authorization: this.record.authorization,
      });
    }
    return { credential: credential, value: this.token, put: true, stopped: false };
  }

  private send(attempt: Attempt): void {
    const body: RegistrationBody = { provider: 'pushkit' };
    if (attempt.put) {
      body.token = attempt.value;
    } else {
      body.version = attempt.value;
    }
    const call = this.transport.request(attempt.put ? 'PUT' : 'DELETE', PATH,
      attempt.credential.bearer, JSON.stringify(body), MAX_REPLY);
    this.inFlight = call;
    call.response.then(reply => this.complete(call, attempt, reply)).catch(() => {
      if (this.inFlight === call) {
        this.inFlight = undefined;
        this.retry();
      }
    });
  }

  private complete(call: HttpCall, attempt: Attempt, reply: HttpReply): void {
    if (this.inFlight !== call) {
      return;
    }
    this.inFlight = undefined;
    if (reply.status === 401) {
      this.attempt = undefined;
      if (this.current === attempt.credential) {
        this.current = undefined;
      }
      if (this.retiring === attempt.credential) {
        this.retiring = undefined;
      }
      this.report('push_registration_rejected', attempt.credential);
      this.synchronize();
      return;
    }
    if (reply.status !== (attempt.put ? 200 : 204)) {
      this.retry(reply.status >= 400 && reply.status < 500 ? RATE_LIMIT_MS : RETRY_MS);
      return;
    }
    const confirmed: RegistrationReply = {};
    if (attempt.put) {
      try {
        const version = (JSON.parse(reply.body) as RegistrationReply)?.version;
        if (!validPushVersion(version)) {
          this.retry();
          return;
        }
        confirmed.version = version;
      } catch {
        this.retry();
        return;
      }
    }
    attempt.confirmed = confirmed;
    this.saveConfirmed(attempt, confirmed);
  }

  private saveConfirmed(attempt: Attempt, confirmed: RegistrationReply): void {
    try {
      if (attempt.put) {
        this.save({
          disabled: this.disabled, pendingPut: false, version: confirmed.version,
          authorization: this.store.fingerprint(attempt.credential.bearer),
        });
        this.registered = attempt.stopped ? undefined : attempt;
        if (!attempt.stopped && !this.registrationBlocked() &&
            this.current === attempt.credential && this.token === attempt.value) {
          this.report('push_registered');
        }
      } else {
        this.save({ disabled: this.disabled, pendingPut: false });
        this.registered = undefined;
        this.retiring = undefined;
        this.cleanup('push_unregistered');
      }
      this.attempt = undefined;
    } catch {
      this.retry();
      return;
    }
    this.synchronize();
  }

  private outstanding(): boolean {
    return this.record.pendingPut || this.record.version !== undefined;
  }

  private registrationBlocked(): boolean {
    return this.loggedOut || this.disabled || !this.permissionAllowed;
  }

  private stopPendingPut(): void {
    this.registered = undefined;
    if (this.attempt?.put) {
      this.attempt.stopped = true;
    }
  }

  private cleanup(type: string): void {
    if (this.cleanupStatus !== type) {
      this.cleanupStatus = type;
      this.report(type);
    }
  }

  private retry(delay: number = RETRY_MS): void {
    this.retryAt = Date.now() + delay;
    this.report('push_registration_retry');
    if (this.registrationBlocked()) {
      this.cleanup('push_cleanup_unconfirmed');
    }
  }

  private savePreference(): void {
    if (this.record.disabled !== this.disabled) {
      this.save({
        disabled: this.disabled, pendingPut: this.record.pendingPut,
        version: this.record.version, authorization: this.record.authorization,
      });
    }
  }

  private save(next: PushRecord): void {
    this.store.write(next);
    this.record = next;
  }
}
