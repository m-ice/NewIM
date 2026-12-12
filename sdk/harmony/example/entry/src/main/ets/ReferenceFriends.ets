import { NewIMEvent, NewIMSession } from '@newim/harmony';

interface FriendApplication {
  requestId: string;
  applicantId: string;
  state: string;
}

interface CachedFriend {
  profile: FriendProfile;
  remark: string;
}

interface FriendProfile {
  userId: string;
}

interface FriendPage {
  requestId: string;
  collection: string;
  revision: string | null;
  items: CachedFriend[];
}

interface ApplicationPage {
  collection: string;
  items: FriendApplication[];
}

interface FriendSync {
  requestId: string;
  revision: string | null;
  hasMore: boolean;
}

interface FriendResult {
  requestId: string;
  operation: string;
  result: FriendWrite;
}

interface FriendWrite {
  application?: FriendApplication;
  friend?: CachedFriend;
  removed?: boolean;
}

interface FriendRequest {
  operation: string;
  requestId?: string;
  applicantId?: string;
  decision?: string;
  peerId?: string;
  remark?: string;
}

const PEER = 'harmony_peer';
const APPLICATION = 'harmony_incoming';
const REMARK = '鸿蒙好友备注';
const UPDATED_REMARK = '另一设备的好友备注';

export class ReferenceFriends {
  private readonly record: (phase: string) => void;
  private mode: string = '';
  private pending: string = '';
  private published: string | null = null;

  constructor(record: (phase: string) => void) {
    this.record = record;
  }

  ready(mode: string, session: NewIMSession): void {
    if (mode === this.mode) {
      return;
    }
    this.mode = mode;
    switch (mode) {
      case 'live':
        this.sync('incoming_sync', session);
        return;
      case 'reopen':
        this.read('reopened_cache', 'friends', session);
        return;
      case 'second':
        this.read('isolated_cache', 'friends', session);
        return;
    }
  }

  handle(event: NewIMEvent, session: NewIMSession): void {
    if (!this.pending) {
      return;
    }
    switch (event.type) {
      case 'friends_synced':
        this.onSync(JSON.parse(event.json) as FriendSync, session);
        return;
      case 'cached_friends':
        this.onCache(JSON.parse(event.json) as FriendPage, event.json, session);
        return;
      case 'friend_result':
        this.onWrite(JSON.parse(event.json) as FriendResult, session);
        return;
      case 'friend_failed':
      case 'authorization_pending':
        this.require(false);
        return;
    }
  }

  private onSync(result: FriendSync, session: NewIMSession): void {
    this.require(result.requestId === this.pending);
    if (result.hasMore) {
      this.sync(this.pending, session);
      return;
    }
    this.published = result.revision;
    switch (this.pending) {
      case 'incoming_sync': this.read('incoming', 'incoming', session); return;
      case 'written_sync': this.read('written_cache', 'friends', session); return;
      case 'reopened_sync': this.read('updated_cache', 'friends', session); return;
      case 'removed_sync': this.read('removed_cache', 'friends', session); return;
      case 'isolated_sync': this.read('isolated_published', 'friends', session); return;
    }
    this.require(false);
  }

  private onCache(page: FriendPage, raw: string, session: NewIMSession): void {
    this.require(page.requestId === this.pending);
    if (this.pending === 'incoming') {
      const applications = JSON.parse(raw) as ApplicationPage;
      this.require(applications.collection === 'incoming' && applications.items.length === 1 &&
        applications.items[0].requestId === APPLICATION && applications.items[0].applicantId === PEER &&
        applications.items[0].state === 'pending');
      this.write('accept', { operation: 'respond', applicantId: PEER, requestId: APPLICATION,
        decision: 'accept' }, session);
      return;
    }
    this.require(page.collection === 'friends');
    switch (this.pending) {
      case 'written_cache':
        this.require(page.revision !== null && page.revision === this.published && this.matches(page, REMARK));
        this.finish('friends_written');
        return;
      case 'reopened_cache':
        this.require(page.revision !== null && this.matches(page, REMARK));
        this.sync('reopened_sync', session);
        return;
      case 'updated_cache':
        this.require(page.revision !== null && page.revision === this.published && this.matches(page, UPDATED_REMARK));
        this.write('remove', { operation: 'remove', peerId: PEER }, session);
        return;
      case 'removed_cache':
        this.require(page.revision !== null && page.revision === this.published && page.items.length === 0);
        this.finish('friends_reopened');
        return;
      case 'isolated_cache':
        this.require(page.revision === null && page.items.length === 0);
        this.sync('isolated_sync', session);
        return;
      case 'isolated_published':
        this.require(page.revision === '0' && page.items.length === 0);
        this.finish('friends_isolated');
        return;
    }
    this.require(false);
  }

  private onWrite(event: FriendResult, session: NewIMSession): void {
    this.require(event.requestId === this.pending);
    switch (this.pending) {
      case 'accept':
        this.require(event.operation === 'respond' && event.result.application?.state === 'accepted');
        this.write('remark', { operation: 'remark', peerId: PEER, remark: REMARK }, session);
        return;
      case 'remark':
        this.require(event.operation === 'remark' && event.result.friend?.remark === REMARK);
        this.sync('written_sync', session);
        return;
      case 'remove':
        this.require(event.operation === 'remove' && event.result.removed === true);
        this.sync('removed_sync', session);
        return;
    }
    this.require(false);
  }

  private matches(page: FriendPage, remark: string): boolean {
    return page.items.length === 1 && page.items[0].profile.userId === PEER && page.items[0].remark === remark;
  }

  private read(id: string, collection: string, session: NewIMSession): void {
    this.pending = id;
    session.listCachedFriends(id, collection, 1);
  }

  private sync(id: string, session: NewIMSession): void {
    this.pending = id;
    session.syncFriends(id, false, 1);
  }

  private write(id: string, request: FriendRequest, session: NewIMSession): void {
    this.pending = id;
    session.friendRequest(id, JSON.stringify(request));
  }

  private finish(phase: string): void {
    this.pending = '';
    this.record(phase);
  }

  private require(valid: boolean): void {
    if (!valid) {
      throw new Error('NEWIM_REFERENCE_FRIEND_CHECK_FAILED');
    }
  }
}
