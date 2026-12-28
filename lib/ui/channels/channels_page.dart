import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;

import '../../app_language.dart';
import '../../channels/tg_filter.dart';
import '../../channels/tg_models.dart';
import '../../channels/tg_store.dart';
import 'channel_image.dart';
import '../../channels/channel_http.dart';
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

class ChannelsPageState extends State<ChannelsPage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  String? _only;
  final _expanded = <String>{};
  final _add = TextEditingController();
  final _scroll = ScrollController();
  final _offsets = <String, double>{};
  final _postKeys = <String, GlobalKey>{};
  final _listKey = GlobalKey();
  late final _spin = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 800),
  );
  var _refreshing = false;
  var _switching = false;
  var _userDrag = false;
  var _pointerDown = false;
  var _pendingHoldEnd = false;
  ScrollMetrics? _holdMetrics;
  var _bad = false;
  var _tickerOn = true;
  var _tdlibWasReady = false;
  String _tdlibSig = '';

  TgStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    restrictedEnabled.addListener(_changed);
    store.addListener(_changed);
    store.tdlib.addListener(_tdlibChanged);
    VpnController.instance.addListener(_proxyChanged);
    WidgetsBinding.instance.addObserver(this);
    GestureBinding.instance.pointerRouter.addGlobalRoute(_trackPointer);
    unawaited(_boot());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final on = TickerMode.of(context);
    if (_tickerOn && !on) _rememberScroll();
    if (!_tickerOn && on) ChannelImageBytes.instance.resume();
    _tickerOn = on;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _rememberScroll();
  }

  Future<void> _boot() async {
    await store.ensureLoaded();
    final saved = store.selectedFeed;
    if (saved.isNotEmpty) {
      _only = saved;
      if (mounted) setState(() {});
    }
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
    if (!mounted || !TickerMode.of(context) || _refreshing) return;
    if (store.tdlib.status.ready && !_tdlibWasReady) {
      _tdlibWasReady = true;
      unawaited(store.reloadAfterTdlibReady());
    }
    setState(() {});
  }

  void _tdlibChanged() {
    final status = store.tdlib.status;
    final sig =
        '${status.ready}|${status.state}|${status.label}|${status.error}|${status.starting}';
    if (sig == _tdlibSig) return;
    _tdlibSig = sig;
    _changed();
  }

  void _proxyChanged() {
    ChannelImageBytes.instance.syncProxy();
    unawaited(store.tdlib.setProxy(channelTdlibProxyPort()));
  }

  @override
  void dispose() {
    restrictedEnabled.removeListener(_changed);
    store.removeListener(_changed);
    store.tdlib.removeListener(_tdlibChanged);
    VpnController.instance.removeListener(_proxyChanged);
    WidgetsBinding.instance.removeObserver(this);
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_trackPointer);
    _rememberScroll();
    _add.dispose();
    _scroll.dispose();
    _spin.dispose();
    super.dispose();
  }

  void _rememberScroll() {
    if (_scroll.hasClients) _offsets[_only ?? ''] = _scroll.offset;
    store.rememberSelectedFeed(_only ?? '');
  }

  GlobalKey _keyFor(String id) => _postKeys.putIfAbsent(id, GlobalKey.new);

  void _restoreScroll() {
    final offset = _offsets[_only ?? ''] ?? 0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(offset);
    });
  }

  ({String id, double intra, double offset})? _visibleAnchor() {
    if (!_scroll.hasClients) return null;
    final entries = store.feed(_only);
    final listBox = _listKey.currentContext?.findRenderObject();
    final viewportTop = listBox is RenderBox
        ? listBox.localToGlobal(Offset.zero).dy
        : 0.0;
    for (final post in entries) {
      final box = _postKeys[post.id]?.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      final bottom = top + box.size.height;
      if (bottom > viewportTop + 1) {
        return (
          id: post.id,
          intra: (viewportTop - top).clamp(0.0, box.size.height),
          offset: _scroll.offset,
        );
      }
    }
    return null;
  }

  void _keepAnchor(({String id, double intra, double offset})? anchor) {
    if (anchor == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      final box = _postKeys[anchor.id]?.currentContext?.findRenderObject();
      final listBox = _listKey.currentContext?.findRenderObject();
      if (box is! RenderBox ||
          listBox is! RenderBox ||
          !box.hasSize ||
          !listBox.hasSize) {
        _scroll.jumpTo(
          anchor.offset.clamp(0.0, _scroll.position.maxScrollExtent),
        );
        return;
      }
      final viewportTop = listBox.localToGlobal(Offset.zero).dy;
      final top = box.localToGlobal(Offset.zero).dy;
      final intra = viewportTop - top;
      final delta = intra - anchor.intra;
      if (delta.abs() < 0.5) return;
      _scroll.jumpTo(
        (_scroll.offset + delta).clamp(0.0, _scroll.position.maxScrollExtent),
      );
    });
  }

  List<TgPost> _viewportPosts() {
    final entries = store.feed(_only);
    if (entries.isEmpty) return const [];
    final anchor = _visibleAnchor();
    if (anchor == null) return entries.take(8).toList();
    final index = entries.indexWhere((post) => post.id == anchor.id);
    if (index < 0) return entries.take(8).toList();
    final start = index < 2 ? 0 : index - 2;
    final end = (index + 8).clamp(0, entries.length);
    return entries.sublist(start, end);
  }

  Future<void> _refreshFeed() async {
    if (_refreshing) return;
    ({String id, double intra, double offset})? anchor;
    try {
      anchor = _visibleAnchor();
    } catch (_) {
      anchor = null;
    }
    final around = _viewportPosts();
    setState(() => _refreshing = true);
    _spin.repeat();
    final started = DateTime.now();
    try {
      await store.refreshWindow(_only, around);
    } catch (_) {
    } finally {
      final left =
          const Duration(milliseconds: 600) -
          DateTime.now().difference(started);
      if (left > Duration.zero) await Future<void>.delayed(left);
      _spin.stop();
      _spin.value = 0;
      if (mounted) setState(() => _refreshing = false);
      _keepAnchor(anchor);
    }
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
                          appearance: BarAppearance.plain,
                          tooltip: tr('频道与屏蔽规则'),
                          onPressed: () => openPage<void>(
                            context,
                            (_) => ChannelManagePage(store: store),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          tooltip: tr('刷新'),
                          onPressed: _refreshing ? null : _refreshFeed,
                          style: IconButton.styleFrom(
                            backgroundColor: Colors.transparent,
                            foregroundColor: Theme.of(
                              context,
                            ).colorScheme.onSurface,
                            shape: const CircleBorder(),
                          ),
                          icon: RotationTransition(
                            turns: _spin,
                            child: const Icon(Icons.refresh_rounded, size: 23),
                          ),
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
                          _switching = true;
                          setState(() {
                            _only = next;
                          });
                          _restoreScroll();
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            _switching = false;
                          });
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
              child: NotificationListener<ScrollNotification>(
                onNotification: _holdBars,
                child: PullRefresh(
                  onRefresh: () => store.refresh(_only),
                  child: NotificationListener<ScrollNotification>(
                    onNotification: (n) {
                      if (n is ScrollEndNotification &&
                          n.metrics.axis == Axis.vertical) {
                        _rememberScroll();
                      }
                      if (n.metrics.axis == Axis.vertical &&
                          n.metrics.pixels >=
                              n.metrics.maxScrollExtent - 1400 &&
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
                                store.errors[c.id] != null &&
                                channelFeedErrorVisible(
                                  error: store.errors[c.id]!,
                                  tdlibReady: store.tdlib.status.ready,
                                  previewUnavailable: c.previewUnavailable,
                                ))
                              c,
                        ];
                        final headerCount = 1 + errors.length;
                        final empty = visible.isEmpty;
                        final blank = visible.isNotEmpty && entries.isEmpty;
                        final footer =
                            entries.isNotEmpty && store.hasMore(_only) ? 1 : 0;
                        final count =
                            headerCount +
                            (empty || blank ? 1 : entries.length) +
                            footer;
                        return KeyedSubtree(
                          key: _listKey,
                          child: ListView.builder(
                            controller: _scroll,
                            key: PageStorageKey<String>(
                              'channels-${_only ?? ''}',
                            ),
                            padding: const EdgeInsets.only(bottom: 120),
                            scrollCacheExtent: const ScrollCacheExtent.pixels(
                              480,
                            ),
                            itemCount: count,
                            itemBuilder: (context, index) {
                              if (index == 0) {
                                return Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    16,
                                    4,
                                    16,
                                    8,
                                  ),
                                  child: Text(
                                    store.loading.isEmpty || entries.isNotEmpty
                                        ? tr('{0} 条 · 已屏蔽 {1}', [
                                            all.length,
                                            blocked,
                                          ])
                                        : tr('刷新中…'),
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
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
                                if (store.loading.isNotEmpty) {
                                  return const Padding(
                                    padding: EdgeInsets.all(20),
                                    child: Center(
                                      child: CircularProgressIndicator(),
                                    ),
                                  );
                                }
                                return Padding(
                                  padding: const EdgeInsets.all(20),
                                  child: Center(
                                    child: TextButton(
                                      onPressed: () => store.loadMore(_only),
                                      child: Text(tr('重试')),
                                    ),
                                  ),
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
                                  onTap: () =>
                                      setState(() => _expanded.add(p.id)),
                                );
                              }
                              return RepaintBoundary(
                                key: _keyFor(p.id),
                                child: ChannelPostCard(
                                  post: p,
                                  channel: store.channel(p.channel),
                                  store: store,
                                  blocked: verdicts[p.id]?.blocked == true,
                                ),
                              );
                            },
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  bool _holdBars(ScrollNotification n) {
    if (_switching || n.metrics.axis != Axis.vertical) return true;
    if (n is ScrollStartNotification) {
      if (n.dragDetails == null) return true;
      _pendingHoldEnd = false;
      _userDrag = true;
      return false;
    }
    if (n is ScrollUpdateNotification) return !_userDrag;
    if (n is ScrollEndNotification) {
      if (!_userDrag) return true;
      if (n.dragDetails == null) {
        _pendingHoldEnd = true;
        _holdMetrics = n.metrics;
        scheduleMicrotask(_resolveHoldEnd);
        return true;
      }
      _pendingHoldEnd = false;
      _userDrag = false;
      return false;
    }
    if (n is UserScrollNotification) return !_userDrag;
    return true;
  }

  void _trackPointer(PointerEvent event) {
    if (event is PointerDownEvent) {
      _pointerDown = true;
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _finishHold();
    }
  }

  void _resolveHoldEnd() {
    if (!mounted || !_pendingHoldEnd || _pointerDown) return;
    _finishHold();
  }

  void _finishHold() {
    _pointerDown = false;
    if (!_pendingHoldEnd) return;
    _pendingHoldEnd = false;
    _userDrag = false;
    final metrics = _holdMetrics;
    _holdMetrics = null;
    if (metrics == null || !mounted) return;
    ScrollEndNotification(metrics: metrics, context: context).dispatch(context);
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
