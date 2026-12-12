import { NewIMCore } from './NewIMCore';
import { PushRecordFile } from './PushRecordFile';
import { NewIMCredentialProvider, NewIMListener, NewIMSession, NewIMSessionError } from './SessionRuntime';
import { SystemTransport, watchDefaultNetwork } from './SystemTransport';

export interface NewIMSessionOptions {
  account: string;
  storageRoot: string;
  httpsOrigin: string;
  trustedCaPath: string;
  credentials: NewIMCredentialProvider;
  pushKit?: boolean;
}

/** Open in a Worker / 在拥有账号本地目录的 Worker 中打开。 */
export function openNewIMSession(options: NewIMSessionOptions, listener: NewIMListener): NewIMSession {
  const transport = new SystemTransport(options.httpsOrigin, options.trustedCaPath);
  const core = new NewIMCore(options.storageRoot, options.account);
  let session: NewIMSession | undefined;
  try {
    const push = options.pushKit ? new PushRecordFile(options.storageRoot, transport.origin) : undefined;
    session = new NewIMSession(options.account, core, transport, options.credentials, listener, push);
    session.start(watchDefaultNetwork);
    return session;
  } catch (error) {
    if (session) {
      session.close();
    } else {
      core.close();
    }
    if (error instanceof NewIMSessionError) {
      throw error;
    }
    throw new NewIMSessionError('NEWIM_NETWORK_START_FAILED');
  }
}
