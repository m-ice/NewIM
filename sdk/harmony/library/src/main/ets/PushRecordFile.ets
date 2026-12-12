import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { PushRecord, PushRecordStore, validPushVersion } from './PushRegistration';

const MAX_RECORD = 512;
const NO_ENTRY = 13900002;

export class PushRecordFile implements PushRecordStore {
  private readonly directory: string;
  private readonly path: string;
  private readonly origin: string;

  constructor(directory: string, origin: string) {
    this.directory = directory;
    this.path = directory + '/pushkit-registration.json';
    this.origin = origin;
  }

  read(): PushRecord {
    let file: fileIo.File;
    try {
      file = fileIo.openSync(this.path, fileIo.OpenMode.READ_ONLY | fileIo.OpenMode.NOFOLLOW | fileIo.OpenMode.NONBLOCK);
    } catch (error) {
      if ((error as BusinessError).code === NO_ENTRY) {
        return { disabled: false, pendingPut: false };
      }
      throw new Error('NEWIM_PUSH_STORAGE_UNAVAILABLE');
    }
    try {
      const stat = fileIo.statSync(file.fd);
      if (!stat.isFile()) {
        throw new Error('NEWIM_PUSH_STORAGE_UNAVAILABLE');
      }
      if (stat.size > 0 && stat.size <= MAX_RECORD) {
        const bytes = new ArrayBuffer(stat.size);
        if (fileIo.readSync(file.fd, bytes) === stat.size) {
          return this.decode(bytes);
        }
      }
      return { disabled: true, pendingPut: true };
    } finally {
      fileIo.closeSync(file);
    }
  }

  write(next: PushRecord): void {
    const temporary = this.path + '.tmp';
    const flags = fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.NOFOLLOW;
    const file = fileIo.openSync(temporary, flags);
    try {
      const serialized = JSON.stringify(next);
      if (fileIo.writeSync(file.fd, serialized) !== serialized.length) {
        throw new Error('NEWIM_PUSH_STORAGE_UNAVAILABLE');
      }
      fileIo.fsyncSync(file.fd);
    } finally {
      fileIo.closeSync(file);
    }
    fileIo.renameSync(temporary, this.path);
    const parent = fileIo.openSync(this.directory, fileIo.OpenMode.READ_ONLY | fileIo.OpenMode.DIR | fileIo.OpenMode.NOFOLLOW);
    try {
      fileIo.fsyncSync(parent.fd);
    } finally {
      fileIo.closeSync(parent);
    }
  }

  fingerprint(bearer: string): string {
    const hash = cryptoFramework.createMd('SHA256');
    const encoder = new util.TextEncoder();
    hash.updateSync({ data: encoder.encodeInto(this.origin + '\n' + bearer) });
    return new util.Base64Helper().encodeToStringSync(hash.digestSync().data);
  }

  private decode(bytes: ArrayBuffer): PushRecord {
    try {
      const state = JSON.parse(util.TextDecoder.create().decodeToString(new Uint8Array(bytes))) as PushRecord;
      if (typeof state?.disabled === 'boolean' && typeof state.pendingPut === 'boolean' &&
          ((state.version === undefined && state.authorization === undefined) ||
           (validPushVersion(state.version) && typeof state.authorization === 'string' &&
            /^[A-Za-z0-9+/]{43}=$/.test(state.authorization)))) {
        return state;
      }
    } catch {
      // A corrupt record cannot authorize a request to retire a version.
    }
    return { disabled: true, pendingPut: true };
  }
}
