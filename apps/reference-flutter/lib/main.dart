import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:newim_flutter/newim_flutter.dart';

import 'conversation_store.dart';
import 'friends_screen.dart';

typedef _Draft = ({String text, int revision, String? version});
typedef _ComposerSelection = ({int selection, int? authorization});

enum _ConversationPreference {
  pinned,
  muted;

  bool enabled(NewIMConversationSettings? settings) => switch (this) {
    pinned => settings?.pinned ?? false,
    muted => settings?.muted ?? false,
  };
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ReferenceApp());
}

class ReferenceApp extends StatelessWidget {
  const ReferenceApp({super.key, this.client});

  final NewIMClient? client;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'NewIM',
    theme: ThemeData.from(
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff1d6260)),
    ),
    home: ConversationScreen(client: client),
  );
}

class ConversationScreen extends StatefulWidget {
  const ConversationScreen({super.key, this.client});

  final NewIMClient? client;

  @override
  State<ConversationScreen> createState() => _ConversationScreenState();
}

class _ConversationScreenState extends State<ConversationScreen>
    with WidgetsBindingObserver {
  final _gateway = TextEditingController();
  final _account = TextEditingController();
  final _compose = TextEditingController();
  final _drafts = <String, _Draft>{};
  final _serverSettings = <String, NewIMConversationSettings>{};
  final _draftConflicts = <String, String?>{};
  final _draftTimers = <String, Timer>{};
  final _draftQueue = <String>{};
  final _awaitingClearVersion = <int>{};
  final _sendingDrafts = <(int, String, Object), _Draft>{};
  final _random = Random.secure();
  late final ConversationStore _store;
  late final StreamSubscription<ConversationView> _draftSubscription;
  ({String conversation, int revision, Future<String?> version})? _draftWrite;
  int _accountRevision = 0;
  int _draftRevision = 0;
  int _selectionRevision = 0;
  int _draftReadyRevision = 0;
  bool _opening = false;
  ({String conversation, Future<void> settled})? _preferenceWrite;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _store = ConversationStore(widget.client ?? createNewIMClient());
    _draftSubscription = _store.updates.listen((view) {
      if (!identical(view.conversations, _store.view.conversations)) return;
      for (final conversation in view.conversations) {
        if (conversation.settings case final settings?) {
          _rememberSettings(conversation.id, settings);
        }
      }
      final selected = _store.view.selectedId;
      _showDraft(selected);
      if (_draftReadyRevision != _store.readyRevision) {
        _draftReadyRevision = _store.readyRevision;
        for (final conversation in _drafts.keys) {
          if (!_draftTimers.containsKey(conversation) &&
              !_draftQueue.contains(conversation)) {
            _scheduleDraft(conversation);
          }
        }
      }
    });
  }

  @override
  void didHaveMemoryPressure() {
    _store.releaseViewCache();
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _store.restoreView();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _store.restoreView();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelDraftTimers();
    unawaited(_draftSubscription.cancel());
    _gateway.dispose();
    _account.dispose();
    _compose.dispose();
    unawaited(_store.close());
    super.dispose();
  }

  Future<void> _open() async {
    final gateway = Uri.tryParse(_gateway.text.trim());
    final account = _account.text.trim();
    if (gateway == null) {
      _report('invalid_input');
      return;
    }
    setState(() => _opening = true);
    try {
      if (_store.view.account != null) await _logout();
      await _store.open(gateway, account);
    } on NewIMException catch (error) {
      _report(error.code);
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _logout() {
    ++_accountRevision;
    _cancelDraftTimers();
    _draftWrite = null;
    _preferenceWrite = null;
    _awaitingClearVersion.clear();
    _sendingDrafts.clear();
    _drafts.clear();
    _serverSettings.clear();
    _draftConflicts.clear();
    _compose.clear();
    return _store.logout();
  }

  void _rememberDraft(
    String? conversation,
    String text,
    int account,
    _ComposerSelection selection,
  ) {
    if (!_currentComposer(conversation, account, selection) ||
        conversation == null)
      return;
    final previous = _drafts[conversation];
    if (previous?.text == text) return;
    setState(() {
      _drafts[conversation] = (
        text: text,
        revision: ++_draftRevision,
        version: previous == null
            ? _serverSettings[conversation]?.version
            : previous.version,
      );
    });
    _scheduleDraft(conversation);
  }

  void _rememberSettings(String conversation, NewIMConversationSettings next) {
    final previous = _serverSettings[conversation];
    if (previous != null &&
        BigInt.parse(next.version) < BigInt.parse(previous.version)) {
      return;
    }
    _serverSettings[conversation] = next;
  }

  String _draftText(String conversation) =>
      _drafts[conversation]?.text ?? _serverSettings[conversation]?.draft ?? '';

  void _showDraft(String? conversation) {
    final text = conversation == null ? '' : _draftText(conversation);
    if (_compose.text == text) return;
    _compose.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  void _scheduleDraft(String conversation) {
    _draftTimers.remove(conversation)?.cancel();
    _draftQueue.remove(conversation);
    if (!mounted || !_canAutosave(conversation)) return;
    _draftTimers[conversation] = Timer(const Duration(milliseconds: 800), () {
      _draftTimers.remove(conversation);
      _draftQueue.add(conversation);
      _drainDraftQueue();
    });
  }

  bool _canAutosave(String conversation) {
    final draft = _drafts[conversation];
    return draft != null &&
        !_draftConflicts.containsKey(conversation) &&
        _canSaveDraft(conversation, draft);
  }

  bool _canSaveDraft(String conversation, _Draft draft) =>
      _store.view.ready &&
      !_awaitingClearVersion.contains(draft.revision) &&
      !_sendingDrafts.containsKey((
        _accountRevision,
        conversation,
        draft.revision,
      ));

  void _cancelDraftTimers() {
    for (final timer in _draftTimers.values) {
      timer.cancel();
    }
    _draftTimers.clear();
    _draftQueue.clear();
  }

  void _drainDraftQueue() {
    if (!mounted || _draftWrite != null || _preferenceWrite != null) return;
    while (_draftQueue.isNotEmpty) {
      final conversation = _draftQueue.first;
      _draftQueue.remove(conversation);
      if (_canAutosave(conversation)) {
        unawaited(_saveDraft(conversation));
        return;
      }
    }
  }

  Future<void> _saveDraft(String conversation, {bool explicit = false}) async {
    final draft = _drafts[conversation];
    if (!mounted || draft == null || !_canSaveDraft(conversation, draft)) {
      return;
    }
    if (_draftWrite != null || _preferenceWrite != null) {
      if (explicit) {
        _report('busy');
      } else if (_canAutosave(conversation)) {
        _draftQueue.add(conversation);
      }
      return;
    }
    _draftTimers.remove(conversation)?.cancel();
    _draftQueue.remove(conversation);
    final revision = _accountRevision;
    final work = (
      conversation: conversation,
      revision: draft.revision,
      version: _writeDraft(conversation, draft, revision, explicit: explicit),
    );
    setState(() => _draftWrite = work);
    try {
      await work.version;
    } finally {
      if (mounted && _draftWrite == work) {
        setState(() => _draftWrite = null);
        final current = _drafts[conversation];
        if (current != null &&
            current.revision != draft.revision &&
            !_draftQueue.contains(conversation) &&
            !_draftTimers.containsKey(conversation)) {
          _scheduleDraft(conversation);
        }
        _drainDraftQueue();
      }
    }
  }

  Future<String?> _writeDraft(
    String conversation,
    _Draft draft,
    int account, {
    required bool explicit,
  }) async {
    bool currentAccount() => mounted && account == _accountRevision;
    try {
      final replace = explicit && _draftConflicts.containsKey(conversation);
      var version = replace ? _draftConflicts[conversation] : draft.version;
      if (version == null) {
        final settings = await _store.readSettings(conversation);
        if (!currentAccount()) return null;
        _rememberSettings(conversation, settings);
        if (_drafts[conversation]?.revision != draft.revision ||
            !_canSaveDraft(conversation, draft)) {
          return null;
        }
        if (settings.deleted) {
          if (explicit) _report('SYNC_CONVERSATION_DELETED');
          return null;
        }
        if ((settings.draft ?? '').isNotEmpty && settings.draft != draft.text) {
          setState(() => _draftConflicts[conversation] = settings.version);
          return null;
        }
        version = settings.version;
      }
      final saved = await _store.saveDraft(conversation, draft.text, version);
      if (!currentAccount()) return null;
      _finishDraft(conversation, draft, saved);
      return saved.version;
    } on NewIMException catch (error) {
      if (!currentAccount()) return null;
      if (error.code == 'SYNC_ACCOUNT_STATE_CONFLICT' ||
          error.code == 'SYNC_SETTINGS_UNCONFIRMED') {
        String? conflictVersion;
        try {
          final server = await _store.readSettings(
            conversation,
            waitForReady: true,
          );
          if (!currentAccount()) return null;
          if (server.draft == draft.text && !server.deleted) {
            _finishDraft(conversation, draft, server, rebase: false);
            return null;
          }
          _rememberSettings(conversation, server);
          conflictVersion = server.version;
        } on NewIMException {
          if (!currentAccount()) return null;
        }
        setState(() => _draftConflicts[conversation] = conflictVersion);
      } else if (explicit) {
        _report(error.code);
      }
      return null;
    }
  }

  void _finishDraft(
    String conversation,
    _Draft saved,
    NewIMConversationSettings settings, {
    bool rebase = true,
  }) {
    _rememberSettings(conversation, settings);
    final current = _drafts[conversation];
    setState(() {
      _draftConflicts.remove(conversation);
      if (current?.revision == saved.revision) {
        _drafts.remove(conversation);
      } else if (rebase &&
          current != null &&
          current.version == saved.version) {
        _drafts[conversation] = (
          text: current.text,
          revision: current.revision,
          version: settings.version,
        );
      }
    });
    if (_store.view.selectedId == conversation) _showDraft(conversation);
  }

  Future<void> _changePreference(
    String conversation,
    NewIMConversationSettings? displayed,
    _ConversationPreference preference,
    int account,
    _ComposerSelection selection,
  ) async {
    if (!_currentComposer(conversation, account, selection) ||
        _draftWrite != null ||
        _preferenceWrite != null) {
      return;
    }
    final enabled = !preference.enabled(displayed);
    bool currentAccount() => mounted && account == _accountRevision;
    NewIMConversationSettings? before;
    final settled = Completer<void>();
    setState(
      () => _preferenceWrite = (
        conversation: conversation,
        settled: settled.future,
      ),
    );
    try {
      before =
          displayed ??
          await _store.readSettings(conversation, waitForReady: true);
      if (!currentAccount()) return;
      if (before.deleted) {
        throw const NewIMException('SYNC_CONVERSATION_DELETED');
      }
      _rememberSettings(conversation, before);
      if (preference.enabled(before) == enabled) return;

      final saved = await switch (preference) {
        _ConversationPreference.pinned => _store.setPinned(
          conversation,
          enabled,
          before.version,
        ),
        _ConversationPreference.muted => _store.setMuted(
          conversation,
          enabled,
          before.version,
        ),
      };
      if (!currentAccount()) return;
      _applyPreferenceSettings(conversation, before, saved, preference);
    } on NewIMException catch (error) {
      if (!currentAccount()) return;
      if (error.code == 'SYNC_ACCOUNT_STATE_CONFLICT' ||
          error.code == 'SYNC_SETTINGS_UNCONFIRMED') {
        try {
          final latest = await _store.readSettings(
            conversation,
            waitForReady: true,
          );
          if (!currentAccount()) return;
          if (!latest.deleted && preference.enabled(latest) == enabled) {
            _applyPreferenceSettings(conversation, before, latest, preference);
            return;
          }
          _rememberSettings(conversation, latest);
        } on NewIMException {
          if (!currentAccount()) return;
        }
      }
      _report(error.code);
    } finally {
      settled.complete();
      if (currentAccount()) {
        setState(() => _preferenceWrite = null);
        if (_store.view.selectedId == conversation) _showDraft(conversation);
        _drainDraftQueue();
      }
    }
  }

  void _applyPreferenceSettings(
    String conversation,
    NewIMConversationSettings? before,
    NewIMConversationSettings after,
    _ConversationPreference preference,
  ) {
    _rememberSettings(conversation, after);
    // A single preference change can advance the base for the same draft.
    if (before == null ||
        before.deleted ||
        after.deleted ||
        preference.enabled(before) == preference.enabled(after) ||
        (before.muted != after.muted && before.pinned != after.pinned) ||
        before.draft != after.draft ||
        before.clearThroughSequence != after.clearThroughSequence ||
        BigInt.parse(after.version) !=
            BigInt.parse(before.version) + BigInt.one ||
        _serverSettings[conversation]?.version != after.version) {
      return;
    }
    _Draft rebase(_Draft draft) =>
        (text: draft.text, revision: draft.revision, version: after.version);
    if (_drafts[conversation] case final draft?
        when draft.version == before.version) {
      _drafts[conversation] = rebase(draft);
    }
    for (final entry in _sendingDrafts.entries) {
      if (entry.key.$1 == _accountRevision &&
          entry.key.$2 == conversation &&
          entry.value.version == before.version) {
        _sendingDrafts[entry.key] = rebase(entry.value);
      }
    }
  }

  Future<void> _select(String? conversation) async {
    ++_selectionRevision;
    final selection = _store.select(conversation);
    if (_store.view.selectedId == conversation) {
      _showDraft(conversation);
    }
    await selection;
    if (conversation != null &&
        _store.view.selectedId == conversation &&
        _drafts.containsKey(conversation) &&
        !_draftTimers.containsKey(conversation) &&
        !_draftQueue.contains(conversation)) {
      _scheduleDraft(conversation);
    }
  }

  _ComposerSelection get _composerSelection => (
    selection: _selectionRevision,
    authorization: _store.authorizationRevision,
  );

  bool _currentComposer(
    String? conversation,
    int account,
    _ComposerSelection selection,
  ) =>
      mounted &&
      _accountRevision == account &&
      _composerSelection == selection &&
      _store.view.ready &&
      _store.view.selectedId == conversation;

  Future<void> _send(
    String? conversation,
    int account,
    _ComposerSelection selection,
  ) async {
    if (!_currentComposer(conversation, account, selection) ||
        conversation == null)
      return;
    final text = _draftText(conversation);
    if (text.trim().isEmpty) return;
    final server = _serverSettings[conversation];
    final unsaved = _drafts[conversation];
    final draft =
        unsaved ??
        (text: text, revision: ++_draftRevision, version: server?.version);
    final sendKey = (
      account,
      conversation,
      unsaved?.revision ?? 'server:${server?.version}',
    );
    // A local edit may be sent before autosave. Clear its published base
    // only while the known version still matches the edit.
    final serverVersion =
        server?.draft?.isNotEmpty == true && server?.version == draft.version
        ? draft.version
        : null;
    if (_sendingDrafts.containsKey(sendKey) ||
        (unsaved == null &&
            _sendingDrafts.entries.any(
              (entry) =>
                  entry.key.$1 == account &&
                  entry.key.$2 == conversation &&
                  entry.key.$3 is String &&
                  (entry.value.version == serverVersion ||
                      (_preferenceWrite?.conversation == conversation &&
                          entry.value.text == text)),
            ))) {
      return;
    }
    setState(() {
      _sendingDrafts[sendKey] = (
        text: text,
        revision: draft.revision,
        version: serverVersion,
      );
    });
    final accountRevision = _accountRevision;
    final write = _draftWrite;
    _draftTimers.remove(conversation)?.cancel();
    _draftQueue.remove(conversation);
    final id = List.generate(
      4,
      (_) => _random.nextInt(1 << 24).toRadixString(16).padLeft(6, '0'),
    ).join();
    var retryDraft = false;
    try {
      await _store.sendText(id, draft.text);
      if (!mounted || _accountRevision != accountRevision) return;
      if (_preferenceWrite case final preference?
          when preference.conversation == conversation) {
        await preference.settled;
      }
      final local = _drafts[conversation];
      if (!mounted ||
          _accountRevision != accountRevision ||
          _draftText(conversation) != draft.text ||
          (local != null && local.revision != draft.revision))
        return;
      final version = _sendingDrafts[sendKey]?.version;
      final blank = (text: '', revision: ++_draftRevision, version: version);
      _awaitingClearVersion.add(blank.revision);
      setState(() {
        _drafts[conversation] = blank;
        _draftConflicts.remove(conversation);
      });
      if (_store.view.selectedId == conversation) _showDraft(conversation);
      String? written;
      try {
        if (write?.conversation == conversation &&
            write?.revision == draft.revision) {
          written = await write!.version;
        }
      } finally {
        _awaitingClearVersion.remove(blank.revision);
      }
      if (!mounted ||
          _accountRevision != accountRevision ||
          _drafts[conversation]?.revision != blank.revision)
        return;
      final clearVersion = written ?? _drafts[conversation]?.version;
      if (clearVersion == null ||
          _serverSettings[conversation]?.version != clearVersion) {
        setState(() => _drafts.remove(conversation));
        if (_store.view.selectedId == conversation) _showDraft(conversation);
      } else {
        _drafts[conversation] = (
          text: '',
          revision: blank.revision,
          version: clearVersion,
        );
        await _saveDraft(conversation);
      }
    } on NewIMException catch (error) {
      if (mounted && _accountRevision == accountRevision) {
        retryDraft =
            unsaved != null &&
            _drafts[conversation]?.revision == unsaved.revision;
        if (_store.view.selectedId == conversation) _report(error.code);
      }
    } finally {
      if (mounted && _accountRevision == accountRevision) {
        setState(() => _sendingDrafts.remove(sendKey));
        if (retryDraft) _scheduleDraft(conversation);
      }
    }
  }

  Future<void> _action(Future<void> Function() action) async {
    try {
      await action();
    } on NewIMException catch (error) {
      _report(error.code);
    }
  }

  void _report(String code) {
    if (mounted)
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('操作失败 $code')));
  }

  Future<void> _showFriends() async {
    final friends = _store.openFriends();
    await Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (_) => FriendsScreen(store: friends)),
    );
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<ConversationView>(
    stream: _store.updates,
    initialData: _store.view,
    builder: (context, snapshot) {
      final view = snapshot.data ?? _store.view;
      return Scaffold(
        appBar: AppBar(
          title: Text(view.selectedId ?? 'NewIM'),
          leading: view.selectedId == null
              ? null
              : BackButton(onPressed: () => _action(() => _select(null))),
          actions: [
            if (view.selectedId == null && view.ready)
              IconButton(
                tooltip: '好友',
                icon: const Icon(Icons.people_outline),
                onPressed: () => _action(_showFriends),
              ),
            if (view.selectedId case final id? when view.ready) ...[
              _preferenceButton(id, _ConversationPreference.pinned),
              _preferenceButton(id, _ConversationPreference.muted),
            ],
            if (view.account != null)
              TextButton(
                onPressed: _opening ? null : () => _action(_logout),
                child: const Text('退出'),
              ),
          ],
        ),
        body: SafeArea(
          child: view.account == null || !view.ready
              ? _login(view)
              : view.selectedId == null
              ? _conversations(view)
              : _messages(view),
        ),
      );
    },
  );

  Widget _login(ConversationView view) => ListView(
    padding: const EdgeInsets.all(24),
    children: [
      TextField(
        controller: _gateway,
        decoration: const InputDecoration(labelText: 'HTTPS 网关'),
        keyboardType: TextInputType.url,
        autocorrect: false,
      ),
      TextField(
        controller: _account,
        decoration: const InputDecoration(labelText: '账号'),
        autocorrect: false,
      ),
      const SizedBox(height: 16),
      FilledButton(
        onPressed: _opening ? null : _open,
        child: Text(_opening ? '正在打开…' : '打开会话'),
      ),
      if (view.account != null && view.error == null)
        const Padding(
          padding: EdgeInsets.only(top: 16),
          child: Text('正在验证账号并恢复会话'),
        ),
      if (view.error case final code?)
        Padding(
          padding: const EdgeInsets.only(top: 16),
          child: Text('连接状态 $code'),
        ),
    ],
  );

  Widget _conversations(ConversationView view) => ListView(
    children: [
      for (final conversation in view.conversations)
        ListTile(
          key: ValueKey(conversation.id),
          title: Text(conversation.id),
          trailing: _conversationIndicators(conversation),
          onTap: () => _action(() => _select(conversation.id)),
        ),
      if (view.moreConversations)
        TextButton(
          onPressed: () => _action(_store.loadMoreConversations),
          child: const Text('加载更多会话'),
        ),
    ],
  );

  Widget _preferenceButton(
    String conversation,
    _ConversationPreference preference,
  ) {
    final settings = _serverSettings[conversation];
    final (tooltip, icon) = switch ((
      preference,
      preference.enabled(settings),
    )) {
      (_ConversationPreference.pinned, false) => (
        '置顶会话',
        Icons.push_pin_outlined,
      ),
      (_ConversationPreference.pinned, true) => ('取消置顶', Icons.push_pin),
      (_ConversationPreference.muted, false) => (
        '开启免打扰',
        Icons.notifications_none,
      ),
      (_ConversationPreference.muted, true) => (
        '关闭免打扰',
        Icons.notifications_off_outlined,
      ),
    };
    final account = _accountRevision;
    final selection = _composerSelection;
    return IconButton(
      tooltip: tooltip,
      icon: Icon(icon),
      onPressed: _preferenceWrite != null || _draftWrite != null
          ? null
          : () => unawaited(
              _changePreference(
                conversation,
                settings,
                preference,
                account,
                selection,
              ),
            ),
    );
  }

  Widget? _conversationIndicators(NewIMConversation conversation) {
    final settings = _serverSettings[conversation.id] ?? conversation.settings;
    final indicators = [
      if (conversation.settings?.pinned == true)
        const Icon(Icons.push_pin, semanticLabel: '已置顶'),
      if (settings?.muted == true)
        const Icon(Icons.notifications_off_outlined, semanticLabel: '免打扰'),
      if (conversation.unreadCount case final count? when count != '0')
        Badge(label: Text(count)),
    ];
    if (indicators.isEmpty) return null;
    return Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: indicators,
    );
  }

  Widget _messages(ConversationView view) {
    final account = _accountRevision;
    final selection = _composerSelection;
    return Column(
      children: [
        Expanded(
          child: ListView(
            children: [
              for (final message in view.messages)
                ListTile(
                  key: ValueKey(message.id),
                  title: Text(_messageText(message.type, message.payload)),
                  subtitle: Text(message.senderId),
                ),
              if (view.moreMessages)
                TextButton(
                  onPressed: () => _action(_store.loadMoreMessages),
                  child: const Text('加载更多消息'),
                ),
              for (final item in view.pending.where(
                (item) => item.conversationId == view.selectedId,
              ))
                _pendingTile(item),
              if (view.morePending)
                TextButton(
                  onPressed: () => _action(() => _store.loadMorePending(view)),
                  child: const Text('加载更多待发'),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 12),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _compose,
                  onChanged: (text) =>
                      _rememberDraft(view.selectedId, text, account, selection),
                  decoration: const InputDecoration(labelText: '消息'),
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) =>
                      _send(view.selectedId, account, selection),
                ),
              ),
              IconButton(
                onPressed: () => _send(view.selectedId, account, selection),
                icon: const Icon(Icons.send),
                tooltip: '发送',
              ),
            ],
          ),
        ),
        ..._draftButtons(view.selectedId, account, selection),
      ],
    );
  }

  List<Widget> _draftButtons(
    String? conversation,
    int account,
    _ComposerSelection selection,
  ) {
    final draft = _drafts[conversation];
    if (conversation == null || draft == null) return [];
    final conflict = _draftConflicts.containsKey(conversation);
    final version = _draftConflicts[conversation];
    final blocked =
        _preferenceWrite != null ||
        _draftWrite?.conversation == conversation ||
        !_canSaveDraft(conversation, draft);
    bool current() =>
        _currentComposer(conversation, account, selection) &&
        _preferenceWrite == null &&
        _draftWrite?.conversation != conversation &&
        _canSaveDraft(conversation, draft) &&
        _drafts[conversation]?.revision == draft.revision &&
        _draftConflicts.containsKey(conversation) == conflict &&
        _draftConflicts[conversation] == version;
    return [
      if (conflict)
        TextButton(
          onPressed: blocked
              ? null
              : () {
                  if (!current()) return;
                  setState(() {
                    _drafts.remove(conversation);
                    _draftConflicts.remove(conversation);
                  });
                  _showDraft(conversation);
                },
          child: const Text('使用同步草稿'),
        ),
      TextButton(
        onPressed: blocked
            ? null
            : () {
                if (current())
                  unawaited(_saveDraft(conversation, explicit: true));
              },
        child: Text(conflict ? '保存本机草稿' : '保存草稿'),
      ),
    ];
  }

  Widget _pendingTile(NewIMPending item) {
    final canResume = item.state == 'auth_recovery';
    final canDismiss = canResume || item.state == 'permanent_failure';
    return ListTile(
      key: ValueKey(('pending', item.clientId)),
      title: Text(_messageText(item.type, item.payload)),
      subtitle: Text(_pendingState(item.state)),
      trailing: canDismiss
          ? Wrap(
              children: [
                if (canResume)
                  TextButton(
                    onPressed: () => _action(() => _store.resumePending(item)),
                    child: const Text('继续发送'),
                  ),
                TextButton(
                  onPressed: () => _action(() => _store.dismissPending(item)),
                  child: const Text('移除待发'),
                ),
              ],
            )
          : null,
    );
  }

  String _messageText(String type, String? payload) {
    if (payload == null) return '消息已撤回';
    if (type == 'text') {
      try {
        final decoded = jsonDecode(payload);
        if (decoded is Map<String, dynamic> && decoded['text'] is String) {
          return decoded['text'] as String;
        }
      } on FormatException {
        return '消息格式不可用';
      }
    }
    return '[$type]';
  }

  String _pendingState(String state) => switch (state) {
    'in_flight' => '发送中',
    'retry_wait' => '等待重试',
    'auth_recovery' => '等待身份恢复',
    'permanent_failure' => '发送失败',
    _ => '待发送',
  };
}
