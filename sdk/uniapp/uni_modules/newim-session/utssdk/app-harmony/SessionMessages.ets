import { systemDateTime } from '@kit.BasicServicesKit';

export interface WorkerRequest {
  kind: string;
  session: string;
  id?: string;
  origin?: string;
  account?: string;
  filesDir?: string;
  caPath?: string;
  pushKit?: boolean;
  method?: string;
  json?: string;
  bearer?: string;
  expiry?: number;
}

export interface WorkerResponse {
  kind: string;
  session: string;
  id?: string;
  value?: string;
  json?: string;
  deadline?: number;
}

const ACCOUNT_EVENTS: string[] = ['conversation_settings', 'conversation_settings_failed',
  'friend_result', 'friend_failed', 'friends_synced', 'cached_friends'];

export function isAccountEvent(type: string): boolean {
  return ACCOUNT_EVENTS.includes(type);
}

interface AdapterError {
  type: string;
  code: string;
}

export function adapterError(code: string): string {
  const event: AdapterError = { type: 'adapter_error', code: code };
  return JSON.stringify(event);
}

export function monotonicTime(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP);
}
