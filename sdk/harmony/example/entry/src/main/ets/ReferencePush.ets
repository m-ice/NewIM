import { fileIo } from '@kit.CoreFileKit';
import { notificationManager } from '@kit.NotificationKit';

export interface ReferenceSession {
  account: string;
  origin: string;
  bearer: string;
  expiresAtMs: number;
  conversationId?: string;
  pushKit?: boolean;
  gatewayCheck?: GatewayCase;
}

export interface GatewayCase {
  run: string;
  mode: string;
  next?: ReferenceSession;
}

export interface WorkerCommand {
  kind: string;
  value?: string;
}

export function readReferenceSession(filesDir: string): ReferenceSession | undefined {
  const path = filesDir + '/newim-reference-session.json';
  if (!fileIo.accessSync(path)) {
    return undefined;
  }
  return JSON.parse(fileIo.readTextSync(path, { length: 16384 })) as ReferenceSession;
}

class ReferencePush {
  private token?: string;
  private permission?: boolean;
  private tokenRefreshRequested: boolean = false;
  private syncPending: boolean = false;
  private send?: (command: WorkerCommand) => void;

  receiveToken(token: string): void {
    if (this.permission !== true) {
      return;
    }
    this.token = token;
    this.tokenRefreshRequested = false;
    this.send?.({ kind: 'push_token', value: token });
  }

  receivePermission(allowed: boolean): void {
    if (this.permission !== allowed) {
      this.storePermission(allowed);
      this.sendPermission();
    }
  }

  forgetPermission(): void {
    this.permission = undefined;
    this.requestTokenRefresh();
  }

  requestTokenRefresh(): void {
    this.token = undefined;
    this.tokenRefreshRequested = true;
  }

  takeTokenRefreshRequest(): boolean {
    const requested = this.tokenRefreshRequested;
    this.tokenRefreshRequested = false;
    return requested;
  }

  receiveClick(): void {
    this.syncPending = true;
    this.flushClick();
  }

  listen(send: (command: WorkerCommand) => void): () => void {
    if (this.permission !== undefined) {
      try {
        this.storePermission(notificationManager.isNotificationEnabledSync());
      } catch {
        this.forgetPermission();
      }
    }
    this.send = send;
    this.sendPermission();
    if (this.token) {
      send({ kind: 'push_token', value: this.token });
    }
    this.flushClick();
    return () => {
      if (this.send === send) {
        this.send = undefined;
      }
    };
  }

  reset(): void {
    this.send = undefined;
    this.forgetPermission();
    this.tokenRefreshRequested = false;
    this.syncPending = false;
  }

  private storePermission(allowed: boolean): void {
    this.permission = allowed;
    if (!allowed) {
      this.requestTokenRefresh();
    }
  }

  private sendPermission(): void {
    if (this.permission !== undefined) {
      this.send?.({ kind: 'push_permission', value: this.permission ? 'granted' : 'denied' });
    }
  }

  private flushClick(): void {
    if (this.syncPending && this.send) {
      this.send({ kind: 'push_click' });
      this.syncPending = false;
    }
  }
}

export const referencePush = new ReferencePush();
