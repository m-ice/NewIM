import native from 'libnewim_harmony.so';
import { SessionCore } from './SessionRuntime';

export function newimSdkAbiVersion(): number {
  return native.abiVersion();
}

// Use one instance per account on a serialized worker. The worker owns the store until close().
export class NewIMCore implements SessionCore {
  private readonly handle: object;

  constructor(storageRoot: string, account: string) {
    if (newimSdkAbiVersion() !== 1) {
      throw new Error('NEWIM_NATIVE_ABI_MISMATCH');
    }
    this.handle = native.open(storageRoot, account);
  }

  submit(event: string): void {
    native.submit(this.handle, event);
  }

  next(): string | undefined {
    return native.next(this.handle);
  }

  close(): void {
    native.close(this.handle);
  }
}
