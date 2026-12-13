import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:newim_flutter/newim_session.dart';

import 'friend_store.dart';

class FriendsScreen extends StatefulWidget {
  const FriendsScreen({super.key, required this.store});

  final FriendStore store;

  @override
  State<FriendsScreen> createState() => _FriendsScreenState();
}

class _FriendsScreenState extends State<FriendsScreen>
    with WidgetsBindingObserver {
  FriendStore get _store => widget.store;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_store.refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_store.refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _store.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<FriendView>(
    stream: _store.updates,
    initialData: _store.view,
    builder: (context, snapshot) {
      final view = snapshot.data ?? _store.view;
      final enabled = !view.busy && view.available && !view.closed;
      final status = switch (view.writeState) {
        FriendWriteState.unconfirmed => '操作结果待确认，可刷新列表查看',
        FriendWriteState.refreshPending => '好友已更新，列表待刷新',
        null => view.error == null ? null : '操作失败 ${view.error}',
      };
      return Scaffold(
        appBar: AppBar(
          title: const Text('好友'),
          actions: [
            IconButton(
              tooltip: '刷新好友',
              onPressed: enabled ? _store.refresh : null,
              icon: const Icon(Icons.refresh),
            ),
            IconButton(
              tooltip: '添加好友',
              onPressed: enabled ? _apply : null,
              icon: const Icon(Icons.person_add_outlined),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.all(12),
                child: SegmentedButton<FriendList>(
                  segments: const [
                    ButtonSegment(value: FriendList.friends, label: Text('好友')),
                    ButtonSegment(
                      value: FriendList.incoming,
                      label: Text('收到的申请'),
                    ),
                    ButtonSegment(
                      value: FriendList.outgoing,
                      label: Text('发出的申请'),
                    ),
                  ],
                  selected: {view.list},
                  onSelectionChanged: enabled
                      ? (selection) => _store.select(selection.single)
                      : null,
                ),
              ),
              if (view.busy) const LinearProgressIndicator(),
              if (view.closed) const Text('会话已结束'),
              if (!view.closed && !view.available) const Text('正在恢复会话授权'),
              if (status != null)
                Padding(padding: const EdgeInsets.all(12), child: Text(status)),
              Expanded(
                child: ListView.builder(
                  itemCount: view.items.length + (view.more ? 1 : 0),
                  itemBuilder: (context, index) {
                    if (index == view.items.length) {
                      return TextButton(
                        onPressed: enabled ? _store.loadMore : null,
                        child: const Text('加载更多'),
                      );
                    }
                    return switch (view.items[index]) {
                      final NewIMFriend friend => _friend(friend, enabled),
                      final NewIMFriendApplication application => _application(
                        application,
                        view.list == FriendList.incoming,
                        enabled,
                      ),
                      _ => const SizedBox.shrink(),
                    };
                  },
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  Widget _friend(NewIMFriend friend, bool enabled) {
    final store = _store;
    final generation = store.generation;
    final title = friend.remark.isNotEmpty
        ? friend.remark
        : (friend.nickname.isEmpty ? friend.id : friend.nickname);
    return ListTile(
      title: Text(title),
      subtitle: title == friend.id ? null : Text(friend.id),
      trailing: PopupMenuButton<String>(
        key: ValueKey((generation, friend.id)),
        tooltip: '好友操作',
        enabled: enabled,
        onSelected: (action) {
          if (!_canAct(store, generation)) return;
          if (action == 'remark') {
            unawaited(_remark(friend));
          } else {
            unawaited(_remove(friend));
          }
        },
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'remark', child: Text('修改备注')),
          PopupMenuItem(value: 'remove', child: Text('删除好友')),
        ],
      ),
    );
  }

  Widget _application(
    NewIMFriendApplication application,
    bool incoming,
    bool enabled,
  ) {
    final state = switch (application.state) {
      'pending' => '待处理',
      'accepted' => '已接受',
      'rejected' => '已拒绝',
      _ => application.state,
    };
    return ListTile(
      title: Text(incoming ? application.applicantId : application.recipientId),
      subtitle: Text(
        application.message.isEmpty ? state : '$state · ${application.message}',
      ),
      trailing: incoming && application.state == 'pending'
          ? Wrap(
              children: [
                TextButton(
                  onPressed: enabled
                      ? () => _store.respond(application, false)
                      : null,
                  child: const Text('拒绝'),
                ),
                TextButton(
                  onPressed: enabled
                      ? () => _store.respond(application, true)
                      : null,
                  child: const Text('接受'),
                ),
              ],
            )
          : null,
    );
  }

  Future<void> _apply() {
    var peer = '';
    var message = '';
    return _confirm(
      '添加好友',
      '发送申请',
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            decoration: const InputDecoration(labelText: '对方账号'),
            autocorrect: false,
            onChanged: (value) => peer = value.trim(),
          ),
          TextField(
            decoration: const InputDecoration(labelText: '申请留言'),
            onChanged: (value) => message = value,
          ),
        ],
      ),
      (store) => store.apply(peer, message),
    );
  }

  Future<void> _remark(NewIMFriend friend) {
    var remark = friend.remark;
    return _confirm(
      '修改备注',
      '保存',
      TextFormField(
        initialValue: remark,
        decoration: const InputDecoration(labelText: '备注'),
        onChanged: (value) => remark = value,
      ),
      (store) => store.remark(friend.id, remark),
    );
  }

  Future<void> _remove(NewIMFriend friend) => _confirm(
    '删除好友',
    '删除',
    Text('删除 ${friend.id}？'),
    (store) => store.remove(friend.id),
  );

  bool _canAct(FriendStore store, int generation) =>
      mounted &&
      identical(store, _store) &&
      store.generation == generation &&
      store.view.available;

  Future<void> _confirm(
    String title,
    String action,
    Widget content,
    Future<void> Function(FriendStore) submit,
  ) async {
    final store = _store;
    if (!store.view.available) return;
    final generation = store.generation;
    final navigator = Navigator.of(context);
    late final DialogRoute<void> dialog;

    bool canSubmit() =>
        dialog.isCurrent && _canAct(store, generation) && !store.view.busy;

    Future<void> confirm() async {
      if (!canSubmit()) return;
      // Let queued authorization events reach the store before committing.
      await Future<void>.delayed(Duration.zero);
      if (!canSubmit()) return;
      unawaited(submit(store));
      navigator.pop();
    }

    dialog = DialogRoute<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: content,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          StreamBuilder<FriendView>(
            stream: store.updates,
            builder: (_, _) => FilledButton(
              onPressed: store.view.busy ? null : confirm,
              child: Text(action),
            ),
          ),
        ],
      ),
    );
    // A new ready event can arrive before the next frame.
    final subscription = store.updates.listen((_) {
      if (generation != store.generation && dialog.isActive) {
        navigator.removeRoute(dialog);
      }
    });
    try {
      await navigator.push(dialog);
    } finally {
      unawaited(subscription.cancel());
    }
  }
}
