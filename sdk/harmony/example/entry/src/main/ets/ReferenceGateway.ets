import { fileIo } from '@kit.CoreFileKit';
import { NewIMEvent, NewIMSession } from '@newim/harmony';
import { ReferenceFriends } from './ReferenceFriends';
import { GatewayCase, ReferenceSession } from './ReferencePush';

interface MessageItem {
  clientMsgId: string;
  conversationSeq: string;
}

interface ConversationItem {
  conversationId: string;
  settings?: ConversationSettings | null;
}

interface ConversationSettings {
  version: string;
  draft: string;
  pinned: boolean;
  muted: boolean;
}

interface SettingsResult {
  requestId: string;
  conversationId: string;
  settings: ConversationSettings;
}

interface MessageEvent {
  conversationId?: string;
  clientMsgId?: string;
  conversationSeq?: string;
}

interface MessageList {
  conversationId: string;
  items: MessageItem[];
}

interface ConversationList {
  items: ConversationItem[];
}

interface GatewayReport {
  run: string;
  phases: string[];
}

interface TextPayload {
  text: string;
}

interface TextRequest {
  clientMsgId: string;
  conversationId: string;
  version: number;
  type: string;
  payload: TextPayload;
}

interface SendFrame {
  protocolVersion: number;
  kind: string;
  body: TextRequest;
}

const SENT = 'harmony_sent';
const RECEIVED = 'harmony_received';
const RECOVERED = 'harmony_recovered';
const ISOLATED = 'harmony_isolated';
const DEVICE_DRAFT = '鸿蒙草稿';
const PEER_DRAFT = '另一设备的草稿';

/** Gateway acceptance driven by the reference app's private fixture file. */
export class ReferenceGateway {
  private readonly path: string;
  private readonly report: GatewayReport;
  private readonly initialRoom: string;
  private readonly next?: ReferenceSession;
  private readonly switchAccount: (next: ReferenceSession) => void;
  private readonly friends: ReferenceFriends;
  private mode: string;
  private readyCount: number = 0;
  private requestedSettings: boolean = false;

  constructor(filesDir: string, room: string, test: GatewayCase, switchAccount: (next: ReferenceSession) => void) {
    if (!/^[a-f0-9]{32}$/.test(test.run) || (test.mode !== 'live' && test.mode !== 'reopen') ||
        (test.mode === 'reopen' && (!test.next?.conversationId || test.next.conversationId === room))) {
      throw new Error('NEWIM_GATEWAY_CASE_INVALID');
    }
    this.path = filesDir + '/newim-gateway-result.json';
    this.report = { run: test.run, phases: [] };
    this.initialRoom = room;
    this.mode = test.mode;
    this.next = test.next;
    this.switchAccount = switchAccount;
    this.friends = new ReferenceFriends(phase => {
      this.record(phase);
      this.switchWhenReopened();
    });
    this.record('started');
  }

  handle(event: NewIMEvent, session: NewIMSession): void {
    if (this.report.phases.includes('failed')) {
      return;
    }
    try {
      this.friends.handle(event, session);
      this.observe(event, session);
    } catch {
      this.fail();
    }
  }

  fail(): void {
    this.record('failed');
  }

  private observe(event: NewIMEvent, session: NewIMSession): void {
    switch (event.type) {
      case 'ready':
        this.onReady(session);
        return;
      case 'send_ack':
        const ack = JSON.parse(event.json) as MessageEvent;
        if (this.mode === 'live' && ack.clientMsgId === SENT && ack.conversationId === this.initialRoom &&
            ack.conversationSeq === '1') {
          this.record('ack');
        }
        return;
      case 'messages_changed':
        const changed = JSON.parse(event.json) as MessageEvent;
        if (this.mode === 'live' && this.report.phases.includes('ack') && changed.conversationId === this.initialRoom) {
          session.listMessages(this.initialRoom, 10);
        }
        return;
      case 'messages':
        this.onMessages(JSON.parse(event.json) as MessageList);
        return;
      case 'conversation_settings':
        this.onSettings(JSON.parse(event.json) as SettingsResult, session);
        return;
      case 'conversation_settings_failed':
        this.fail();
        return;
      case 'conversations':
        this.onConversations(JSON.parse(event.json) as ConversationList, session);
        return;
      case 'unavailable':
      case 'adapter_error':
        this.fail();
        return;
    }
  }

  private onReady(session: NewIMSession): void {
    // Saving settings refreshes the directory and cancels requests on the old connection.
    if (this.mode === 'live' && !this.report.phases.includes('settings_written')) {
      if (!this.requestedSettings) {
        this.requestedSettings = true;
        session.getConversationSettings('1', this.initialRoom);
      }
      return;
    }
    this.friends.ready(this.mode, session);
    switch (this.mode) {
      case 'live':
        this.readyCount++;
        if (this.readyCount === 1) {
          this.record('ready');
          const frame: SendFrame = {
            protocolVersion: 1, kind: 'send', body: {
              clientMsgId: SENT, conversationId: this.initialRoom, version: 1, type: 'text',
              payload: { text: 'device fixture' },
            },
          };
          session.send(JSON.stringify(frame));
        } else if (this.report.phases.includes('received')) {
          session.listMessages(this.initialRoom, 10);
        }
        return;
      case 'reopen':
      case 'second':
        session.listConversations(10);
        return;
    }
  }

  private onSettings(result: SettingsResult, session: NewIMSession): void {
    const settings = result.settings;
    if (this.mode === 'live' && result.conversationId === this.initialRoom) {
      if (result.requestId === '1' && settings.version === '0' && settings.draft === '') {
        session.updateConversationSettings('2', this.initialRoom, settings.version,
          { draft: DEVICE_DRAFT, pinned: true, muted: true });
        return;
      }
      if (result.requestId === '2' && settings.version === '1' && settings.draft === DEVICE_DRAFT &&
          settings.pinned && settings.muted) {
        this.record('settings_written');
        return;
      }
    }
    this.fail();
  }

  private onConversations(list: ConversationList, session: NewIMSession): void {
    if (this.mode === 'reopen') {
      const settings = list.items.find(item => item.conversationId === this.initialRoom)?.settings;
      if (settings?.version !== '2' || settings.draft !== PEER_DRAFT || !settings.pinned || !settings.muted) {
        this.fail();
        return;
      }
      this.record('settings_reopened');
      session.listMessages(this.initialRoom, 10);
    } else if (this.mode === 'second' && this.next?.conversationId) {
      const entry = list.items[0];
      if (list.items.length !== 1 || entry.conversationId !== this.next.conversationId ||
          (entry.settings && (entry.settings.version !== '0' || entry.settings.draft !== '' ||
            entry.settings.pinned || entry.settings.muted))) {
        this.fail();
        return;
      }
      session.listMessages(this.next.conversationId, 10);
    }
  }

  private onMessages(list: MessageList): void {
    if (this.mode === 'second') {
      if (list.conversationId === this.next?.conversationId && this.matches(list.items, [ISOLATED])) {
        this.record('isolated');
      } else {
        this.fail();
      }
      return;
    }
    if (list.conversationId !== this.initialRoom) {
      this.fail();
      return;
    }
    if (this.mode === 'reopen') {
      if (!this.matches(list.items, [SENT, RECEIVED, RECOVERED]) || !this.next) {
        this.fail();
        return;
      }
      this.record('reopened');
      this.switchWhenReopened();
      return;
    }
    if (this.readyCount === 1 && this.matches(list.items, [SENT, RECEIVED])) {
      this.record('received');
    } else if (this.readyCount > 1 && this.report.phases.includes('received') &&
        this.matches(list.items, [SENT, RECEIVED, RECOVERED])) {
      this.record('recovered');
    }
  }

  private switchWhenReopened(): void {
    if (this.mode === 'reopen' && this.next && this.report.phases.includes('reopened') &&
        this.report.phases.includes('friends_reopened')) {
      this.mode = 'second';
      this.switchAccount(this.next);
    }
  }

  private matches(items: MessageItem[], expected: string[]): boolean {
    return items.length === expected.length &&
      items.every((item, index) => item.clientMsgId === expected[index] && item.conversationSeq === String(index + 1));
  }

  private record(phase: string): void {
    if (this.report.phases.includes(phase)) {
      return;
    }
    this.report.phases.push(phase);
    const temporary = this.path + '.tmp';
    const file = fileIo.openSync(temporary, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
    try {
      const contents = JSON.stringify(this.report);
      if (fileIo.writeSync(file.fd, contents) !== contents.length) {
        throw new Error('NEWIM_GATEWAY_REPORT_UNAVAILABLE');
      }
    } finally {
      fileIo.closeSync(file);
    }
    fileIo.renameSync(temporary, this.path);
  }
}
