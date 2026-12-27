import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;

import '../../app_language.dart';
import '../../channels/tg_filter.dart';
import '../../channels/tg_models.dart';
import '../../channels/tg_store.dart';
import 'channel_image.dart';
import '../../vpn/subscription_manager.dart';
import '../../restricted_mode.dart';
import '../shell/app_shell.dart';
import '../widgets/bar_button.dart';
import '../widgets/category_tabs.dart';
import '../widgets/choice_panel.dart';
import '../widgets/form_text_field.dart';
import '../widgets/page_header.dart';
import '../widgets/pull_refresh.dart';
import '../widgets/status_view.dart';
import 'channel_manage_page.dart';
import 'channel_post_card.dart';
import 'tdlib_login_page.dart';
import 'channel_actions.dart';

class ChannelsPage extends StatefulWidget {
  const ChannelsPage({super.key, required this.store});
  final TgStore store;

  @override
  State<ChannelsPage> createState() => ChannelsPageState();
}

class ChannelsPageState extends State<ChannelsPage> {
  String? _only;
  final _expanded = <String>{};
  final _add = TextEditingController();
  final _scroll = ScrollController();
  final _offsets = <String, double>{};
  var _bad = false;

  TgStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    restrictedEnabled.addListener(_changed);
    store.addListener(_changed);
    store.tdlib.addListener(_changed);
    VpnController.instance.addListener(_proxyChanged);
    unawaited(_boot());
  }

  Future<void> _boot() async {
    await store.ensureLoaded();
    if (store.tdlib.status.hasLocalSession && !store.tdlib.status.ready) {
      await store.tdlib.start();
    }
    _proxyChanged();
    if (store.visible().every((c) => (store.posts[c.id] ?? const []).isEmpty)) {
      await store.refresh(null);
    } else {
      unawaited(store.refreshIfStale(null));
    }
  }

  void _changed() {
    if (!mounted || !TickerMode.of(context)) return;
    setState(() {});
  }

  void _proxyChanged() {
    if (!TickerMode.of(context)) return;
    ChannelImageBytes.instance.syncProxy();
    final vpn = VpnController.instance;
    final port = vpn.mode != 'direct' && vpn.running ? vpn.port : 0;
    unawaited(store.tdlib.setProxy(port));
  }

  @override
  void dispose() {
    restrictedEnabled.removeListener(_changed);
    store.removeListener(_changed);
    store.tdlib.removeListener(_changed);
    VpnController.instance.removeListener(_proxyChanged);
    _add.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _rememberScroll() {
    if (_scroll.hasClients) _offsets[_only ?? ''] = _scroll.offset;
  }

  void _restoreScroll() {
    final offset = _offsets[_only ?? ''] ?? 0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(offset);
    });
  }

  void reselect() {
    if (_scroll.hasClients && _scroll.offset > 0) {
      _scroll.animateTo(
        0,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final visible = store.visible();
    final all = store.feed(_only);
    final verdicts = {for (final p in all) p.id: store.verdict(p)};
    final blocked = all.where((p) => verdicts[p.id]?.blocked == true).length;
    final entries = store.mode == TgFilterMode.hide
        ? [
            for (final p in all)
              if (verdicts[p.id]?.blocked != true) p,
          ]
        : all;
    return Scaffold(
      body: SafeArea(
        top: false,
        bottom: false,
        child: Column(
          children: [
            HideTopOnScroll(
              frosted: false,
              child: ColoredBox(
                color: Theme.of(context).scaffoldBackgroundColor,
                child: Column(
                  children: [
                    PageHeader(
                      title: tr('频道'),
                      actions: [
                        BarButton(
                          icon: Icons.tune_rounded,
                          tooltip: tr('频道与屏蔽规则'),
                          onPressed: () => openPage<void>(
                            context,
                            (_) => ChannelManagePage(store: store),
                          ),
                        ),
                        BarButton(
                          icon: Icons.refresh_rounded,
                          tooltip: tr('刷新'),
                          onPressed: () => store.refresh(_only),
                        ),
                      ],
                    ),
                    if (visible.isNotEmpty)
                      CategoryTabs<String>(
                        options: [
                          ChoiceOption('', tr('全部')),
                          for (final c in visible)
                            ChoiceOption(c.id, c.displayName),
                        ],
                        selected: _only ?? '',
                        onSelected: (id) {
                          _rememberScroll();
                          final next = id.isEmpty ? null : id;
                          setState(() => _only = next);
                          _restoreScroll();
                          final missing = next == null
                              ? store.visible().any(
                                  (c) =>
                                      (store.posts[c.id] ?? const []).isEmpty,
                                )
                              : (store.posts[next] ?? const []).isEmpty;
                          if (missing) store.refresh(next);
                        },
                      ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: PullRefresh(
                onRefresh: () => store.refresh(_only),
                child: NotificationListener<ScrollNotification>(
                  onNotification: (n) {
                    if (n.metrics.pixels >= n.metrics.maxScrollExtent - 1400 &&
                        store.hasMore(_only)) {
                      store.loadMore(_only);
                    }
                    return false;
                  },
                  child: Builder(
                    builder: (context) {
                      final errors = [
                        for (final c in visible)
                          if ((_only == null || _only == c.id) &&
                              store.errors[c.id] != null)
                            c,
                      ];
                      final headerCount = 1 + errors.length;
                      final empty = visible.isEmpty;
                      final blank = visible.isNotEmpty && entries.isEmpty;
                      final footer = entries.isNotEmpty && store.hasMore(_only)
                          ? 1
                          : 0;
                      final count =
                          headerCount +
                          (empty || blank ? 1 : entries.length) +
                          footer;
                      return ListView.builder(
                        controller: _scroll,
                        key: PageStorageKey<String>('channels-${_only ?? ''}'),
                        padding: const EdgeInsets.only(bottom: 120),
                        scrollCacheExtent: const ScrollCacheExtent.pixels(480),
                        itemCount: count,
                        itemBuilder: (context, index) {
                          if (index == 0) {
                            return Padding(
                              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                              child: Text(
                                store.loading.isEmpty || entries.isNotEmpty
                                    ? tr('{0} 条 · 已屏蔽 {1}', [
                                        all.length,
                                        blocked,
                                      ])
                                    : tr('刷新中…'),
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            );
                          }
                          if (index <= errors.length) {
                            return _errorCard(errors[index - 1]);
                          }
                          final body = index - headerCount;
                          if (empty) return _empty();
                          if (blank) {
                            return store.loading.isNotEmpty
                                ? StatusView.loading()
                                : StatusView(
                                    title: tr('下拉刷新，或点右上角刷新'),
                                    icon: Icons.campaign_outlined,
                                  );
                          }
                          if (body >= entries.length) {
                            return const Padding(
                              padding: EdgeInsets.all(20),
                              child: Center(child: CircularProgressIndicator()),
                            );
                          }
                          final p = entries[body];
                          if (verdicts[p.id]?.blocked == true &&
                              !_expanded.contains(p.id)) {
                            return ListTile(
                              leading: const Icon(
                                Icons.visibility_off_outlined,
                              ),
                              title: Text(
                                tr('已屏蔽 · {0}', [
                                  store.channel(p.channel)?.displayName ??
                                      '@${p.channel}',
                                ]),
                              ),
                              subtitle: Text(verdicts[p.id]?.reason ?? ''),
                              trailing: Text(tr('展开')),
                              onTap: () => setState(() => _expanded.add(p.id)),
                            );
                          }
                          return RepaintBoundary(
                            child: ChannelPostCard(
                              post: p,
                              channel: store.channel(p.channel),
                              store: store,
                              blocked: verdicts[p.id]?.blocked == true,
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _errorCard(TgChannel c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Material(
        color: Theme.of(context).colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(c.displayName),
              Text(store.errors[c.id]!),
              Wrap(
                children: [
                  if (store.needsTdLogin.contains(c.id) &&
                      !store.tdlib.status.ready)
                    TextButton(
                      onPressed: () => openPage<void>(
                        context,
                        (_) => TdlibLoginPage(store: store),
                      ),
                      child: Text(tr('去登录 TDLib')),
                    )
                  else if (store.tdRestricted.contains(c.id))
                    TextButton(
                      onPressed: () => openPage<void>(
                        context,
                        (_) => TdlibLoginPage(store: store),
                      ),
                      child: Text(tr('TDLib 设置')),
                    ),
                  TextButton(
                    onPressed: () => openExternalTelegram(
                      'https://t.me/${c.username}',
                      preferApp: true,
                    ),
                    child: Text(tr('在 Telegram 中打开')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _empty() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(30, 50, 30, 30),
      child: Column(
        children: [
          const Icon(Icons.campaign_outlined, size: 48),
          const SizedBox(height: 12),
          Text(tr('还没有订阅频道'), style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            tr('输入公开频道用户名或链接，例如 telegram、t.me/durov'),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 12),
          FormTextField(
            controller: _add,
            decoration: InputDecoration(
              hintText: tr('频道用户名 / 链接'),
              errorText: _bad ? tr('无效的频道名') : null,
            ),
            onSubmitted: (_) => _subscribe(),
          ),
          const SizedBox(height: 8),
          FilledButton(onPressed: _subscribe, child: Text(tr('订阅'))),
        ],
      ),
    );
  }

  void _subscribe() {
    final added = store.add(_add.text);
    if (added == null) {
      setState(() => _bad = true);
      return;
    }
    _add.clear();
    setState(() => _bad = false);
    store.refresh(null);
  }
}
