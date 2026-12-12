export type SessionListener = (session: string, type: string, json: string) => void
export type CommandResult = (code: string) => void

export function openSession(origin: string, account: string, listener: SessionListener): string
export function invokeSession(session: string, method: string, json: string, result: CommandResult): void
export function provideCredential(session: string, request: string, bearer: string, expiresAtMs: string): boolean
export function rejectCredential(session: string, request: string): boolean
export function closeSession(session: string): boolean
/** Available on HarmonyOS. */
export function configureHarmony(trustedCaPath: string, pushKit: boolean): boolean
