import { fileIo } from '@kit.CoreFileKit';
import { connection, http } from '@kit.NetworkKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { rcp } from '@kit.RemoteCommunicationKit';
import native from 'libnewim_harmony.so';
import { GatewaySocket, GatewayTransport, HttpCall, HttpReply, SocketEvent } from './SessionRuntime';

const MAX_CA_BYTES = 512 * 1024;
const MAX_SETTINGS_BYTES = 32 * 1024;
const CONNECT_TIMEOUT = 8000;
const READ_TIMEOUT = 12000;
const NETWORK_WATCH_RETRY = 2000;
const SETTINGS_PATH = /^\/api\/v1\/conversations\/[a-zA-Z0-9_-]{1,128}\/settings$/;
const FRIEND_PATH = /^\/api\/v1\/friends\/(applications(?:\/(?:respond|list))?|list|remark|remove|changes)$/;

class HttpProtocolError extends Error {
  readonly code: string = 'NEWIM_HTTP_PROTOCOL';

  constructor() {
    super('NEWIM_HTTP_PROTOCOL');
  }
}

interface AuthorizationHeader {
  Authorization: string;
  'Content-Type': string;
}

function httpsOrigin(value: string): string {
  const origin = /^(https:\/\/(?:\[[a-fA-F0-9:]+\]|[a-zA-Z0-9.-]+))(?::([0-9]{1,5}))?\/?$/.exec(value);
  if (!origin || value.length > 1024) {
    throw new HttpProtocolError();
  }
  if (origin[2]) {
    const port = Number(origin[2]);
    if (port < 1 || port > 65535) {
      throw new HttpProtocolError();
    }
  }
  return value.endsWith('/') ? value.slice(0, -1) : value;
}

function methodFor(method: string): http.RequestMethod {
  switch (method) {
    case 'GET': return http.RequestMethod.GET;
    case 'POST': return http.RequestMethod.POST;
    case 'PUT': return http.RequestMethod.PUT;
    case 'DELETE': return http.RequestMethod.DELETE;
    default: throw new HttpProtocolError();
  }
}

function validStatus(status: number): boolean {
  return status >= 200 && status <= 599 && (status < 300 || status >= 400);
}

class PlatformCall implements HttpCall {
  readonly response: Promise<HttpReply>;
  private readonly release: () => void;

  constructor(response: Promise<HttpReply>, release: () => void) {
    this.response = response;
    this.release = release;
  }

  cancel(): void {
    this.release();
  }
}

class NativeSocket implements GatewaySocket {
  private readonly handle: object;

  constructor(handle: object) {
    this.handle = handle;
  }

  subscribe(body: string): void {
    native.wssSubscribe(this.handle, body);
  }

  next(): SocketEvent | undefined {
    const event = native.wssNext(this.handle);
    if (!event) {
      return undefined;
    }
    return { kind: event.kind, detail: event.detail, body: event.body };
  }

  close(): void {
    native.wssClose(this.handle);
  }
}

export class SystemTransport implements GatewayTransport {
  readonly origin: string;
  private readonly pem: string;
  private readonly caPath: string;

  constructor(origin: string, caPath: string) {
    if (deviceInfo.sdkApiVersion < 23) {
      throw new Error('NEWIM_HARMONY_API_UNSUPPORTED');
    }
    this.origin = httpsOrigin(origin);
    this.caPath = caPath;
    if (!this.caPath.startsWith('/')) {
      throw new Error('NEWIM_TRUST_BUNDLE_INVALID');
    }
    const stat = fileIo.statSync(this.caPath);
    if (!stat.isFile() || stat.size <= 0 || stat.size > MAX_CA_BYTES) {
      throw new Error('NEWIM_TRUST_BUNDLE_INVALID');
    }
    this.pem = fileIo.readTextSync(this.caPath, { length: MAX_CA_BYTES });
  }

  request(method: string, path: string, bearer: string, body: string, maximumBytes: number): HttpCall {
    // Dynamic settings IDs are one segment and may contain uppercase or underscores.
    const settings = SETTINGS_PATH.test(path);
    const friend = path.startsWith('/api/v1/friends/');
    if (path.trim() !== path || (!settings && !/^\/api\/v1\/[a-z0-9-]+(?:\/[a-z0-9-]+)*$/.test(path)) ||
        bearer.length === 0 || bearer.length > 4096 || bearer.trim() !== bearer || !/^[a-zA-Z0-9._~+/=-]+$/.test(bearer)) {
      throw new HttpProtocolError();
    }
    if (friend && (!FRIEND_PATH.test(path) || method !== 'POST' || body.length === 0)) {
      throw new HttpProtocolError();
    }
    if (settings) {
      if (method === 'PATCH' && body.length > 0) {
        return this.patchSettings(path, bearer, body, Math.min(maximumBytes, MAX_SETTINGS_BYTES));
      }
      if (method !== 'GET' || body.length !== 0) {
        throw new HttpProtocolError();
      }
    }
    const headers: AuthorizationHeader = {
      Authorization: 'Bearer ' + bearer, 'Content-Type': 'application/json; charset=utf-8',
    };
    const options: http.HttpRequestOptions = {
      method: methodFor(method), header: headers, usingCache: false, usingProxy: false,
      caPath: this.caPath, maxRedirects: 0, expectDataType: http.HttpDataType.STRING,
      usingProtocol: http.HttpProtocol.HTTP1_1, maxLimit: settings ? Math.min(maximumBytes, MAX_SETTINGS_BYTES) : maximumBytes,
      connectTimeout: CONNECT_TIMEOUT, readTimeout: READ_TIMEOUT,
    };
    if (body.length > 0) {
      options.extraData = body;
    }
    const request = http.createHttp();
    let finished = false;
    const release = (): void => {
      if (finished) {
        return;
      }
      finished = true;
      try {
        request.destroy();
      } catch {
        // The platform may have released the request.
      }
    };
    const receive = async (): Promise<HttpReply> => {
      try {
        const result = await request.request(this.origin + path, options);
        if (!validStatus(result.responseCode) ||
            (typeof result.result !== 'string' && result.responseCode !== 204 &&
              !(friend && result.responseCode === 401))) {
          throw new HttpProtocolError();
        }
        return { status: result.responseCode, body: typeof result.result === 'string' ? result.result : '' };
      } catch (error) {
        const code = (error as BusinessError).code;
        if (error instanceof HttpProtocolError || code === 2300047 || code === 2300060 || code === 2300077) {
          throw new HttpProtocolError();
        }
        throw new Error('NEWIM_HTTP_UNAVAILABLE');
      } finally {
        release();
      }
    };
    return new PlatformCall(receive(), release);
  }

  private patchSettings(path: string, bearer: string, body: string, maximumBytes: number): HttpCall {
    const headers: rcp.RequestHeaders = {
      authorization: 'Bearer ' + bearer, 'content-type': 'application/json; charset=utf-8',
      'cache-control': 'no-store',
    };
    const request = new rcp.Request(this.origin + path, 'PATCH', headers, body);
    request.configuration = {
      proxy: 'no-proxy',
      security: { remoteValidation: { filePath: this.caPath }, tlsRange: { min: 'TlsV1.2' } },
      transfer: { autoRedirect: false, timeout: { connectMs: CONNECT_TIMEOUT,
        transferMs: CONNECT_TIMEOUT + READ_TIMEOUT, inactivityMs: READ_TIMEOUT } },
    };
    const session = rcp.createSession();
    let finished = false;
    const release = (): void => {
      if (finished) {
        return;
      }
      finished = true;
      try {
        session.close();
      } catch {
        // The platform may have already ended the session.
      }
    };
    const chunks: Uint8Array[] = [];
    let size = 0;
    let tooLarge = false;
    request.destination = (part: ArrayBuffer): void => {
      if (finished || tooLarge || part.byteLength === 0) {
        return;
      }
      size += part.byteLength;
      if (size > maximumBytes) {
        tooLarge = true;
        // Return from the receive callback before closing its session.
        void Promise.resolve().then(release);
        return;
      }
      chunks.push(new Uint8Array(part));
    };
    const receive = async (): Promise<HttpReply> => {
      try {
        const reply = await session.fetch(request);
        if (finished || tooLarge || !validStatus(reply.statusCode)) {
          throw new HttpProtocolError();
        }
        const bytes = new Uint8Array(size);
        let offset = 0;
        for (const chunk of chunks) {
          bytes.set(chunk, offset);
          offset += chunk.byteLength;
        }
        return { status: reply.statusCode, body: size === 0 ? '' :
          util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(bytes) };
      } catch (error) {
        const code = (error as BusinessError).code;
        if (tooLarge || error instanceof HttpProtocolError || code === 401 ||
            code === 1007900060 || code === 1007900077) {
          throw new HttpProtocolError();
        }
        throw new Error('NEWIM_HTTP_UNAVAILABLE');
      } finally {
        release();
      }
    };
    return new PlatformCall(receive(), release);
  }

  open(bearer: string): GatewaySocket {
    return new NativeSocket(native.wssOpen(this.origin, bearer, this.pem));
  }
}

export function watchDefaultNetwork(receive: (event: string) => void): () => void {
  const monitor = connection.createNetConnection();
  let active = true;
  let registered = false;
  let retryTimer: number | undefined;
  let generation = 0;
  let current = -1;
  const retryable = (error?: BusinessError): boolean => error?.code === 2100002 || error?.code === 2100003;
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
    }, NETWORK_WATCH_RETRY);
  };
  const publish = (query: number, netId: number): void => {
    if (!active || query !== generation || netId === current) {
      return;
    }
    const previous = current;
    current = netId;
    receive(netId === 0 ? 'network_lost' : previous <= 0 ? 'network_available' : 'network_changed');
  };
  const refresh = (): void => {
    if (!active) {
      return;
    }
    if (registered) {
      cancelRetry();
    }
    const query = ++generation;
    const lookupFailed = (error: BusinessError): void => {
      if (!active || query !== generation) {
        return;
      }
      if (!retryable(error)) {
        publish(query, 0);
      } else if (registered) {
        retry(refresh);
      }
    };
    try {
      connection.getDefaultNet().then(net => publish(query, net.netId > 0 ? net.netId : 0), lookupFailed);
    } catch (error) {
      lookupFailed(error as BusinessError);
    }
  };
  const unregister = (): void => {
    if (!registered) {
      return;
    }
    registered = false;
    try {
      monitor.unregister(() => {});
    } catch {
      // Ending the Worker also releases the network observer.
    }
  };
  monitor.on('netAvailable', refresh);
  monitor.on('netLost', refresh);
  monitor.on('netCapabilitiesChange', refresh);
  monitor.on('netUnavailable', refresh);
  const onRegistered = (error?: BusinessError): void => {
    if (!error) {
      registered = true;
    }
    if (!active) {
      unregister();
      return;
    }
    if (retryable(error)) {
      retry(() => register(false));
    }
    refresh();
  };
  const register = (initial: boolean): void => {
    try {
      monitor.register(onRegistered);
    } catch (error) {
      const failure = error as BusinessError;
      if (initial && !retryable(failure)) {
        active = false;
        throw new Error('NEWIM_NETWORK_START_FAILED');
      }
      onRegistered(failure);
    }
  };
  register(true);
  return () => {
    active = false;
    cancelRetry();
    unregister();
  };
}
