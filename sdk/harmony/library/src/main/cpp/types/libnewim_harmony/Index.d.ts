export const abiVersion: () => number;
export const open: (storageRoot: string, account: string) => object;
export const submit: (client: object, event: string) => void;
export const next: (client: object) => string | undefined;
export const close: (client: object) => void;

export interface WssEvent {
  kind: number;
  detail: number;
  body: string;
}

export const wssOpen: (httpsOrigin: string, bearer: string, trustedPem: string) => object;
export const wssSubscribe: (wss: object, body: string) => void;
export const wssNext: (wss: object) => WssEvent | undefined;
export const wssClose: (wss: object) => void;
