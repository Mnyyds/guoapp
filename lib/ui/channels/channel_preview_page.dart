import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../channels/tg_models.dart';
import '../../channels/tg_store.dart';
import '../widgets/pull_refresh.dart';
import '../widgets/status_view.dart';
import 'channel_post_card.dart';
import 'channel_actions.dart';

class ChannelPreviewPage extends StatefulWidget {
  const ChannelPreviewPage({
    super.key,
    required this.store,
    required this.username,
    this.focusMsgId,
  });

  final TgStore store;
  final String username;
  final int? focusMsgId;

  @override
  State<ChannelPreviewPage> createState() => _ChannelPreviewPageState();
}

class _ChannelPreviewPageState extends State<ChannelPreviewPage> {
  final _posts = <TgPost>[];
  TgChannel? _info;
  int? _before;
  String? _error;
  bool _loading = true;
  bool _more = false;
  final _search = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load(reset: true);
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load({required bool reset}) async {
    if (reset) {
      setState(() {
        _loading = true;
        _error = null;
      });
    } else {
      if (_more || _before == null) return;
      setState(() => _more = true);
    }
    try {
      TgChannelPage page;
      final td = widget.store.tdlib;
      final ready =
          td.status.ready ||
          (td.status.starting && await td.waitUntilSettled());
      if (ready) {
        page = await td.channelPage(
          widget.username,
          before: reset ? null : _before,
          query: _search.text.trim().isEmpty ? null : _search.text.trim(),
        );
      } else {
        page = await widget.store.client.page(
          widget.username,
          before: reset ? null : _before,
          query: _search.text.trim().isEmpty ? null : _search.text.trim(),
        );
      }
      if (!mounted) return;
      setState(() {
        _info = page.info ?? _info;
        if (reset) {
          _posts
            ..clear()
            ..addAll(page.posts);
        } else {
          final seen = {for (final p in _posts) p.msgId};
          _posts.addAll(page.posts.where((p) => seen.add(p.msgId)));
        }
        _before = page.before;
        _loading = false;
        _more = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
        _more = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final title = _info?.displayName ?? '@${widget.username}';
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        title: Text(title),
        actions: [
          IconButton(
            tooltip: tr('订阅'),
            onPressed: () {
              widget.store.add(widget.username);
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text(tr('已订阅'))));
            },
            icon: const Icon(Icons.bookmark_add_outlined),
          ),
        ],
      ),
      body: PullRefresh(
        onRefresh: () => _load(reset: true),
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n.metrics.pixels >= n.metrics.maxScrollExtent - 420) {
              _load(reset: false);
            }
            return false;
          },
          child: ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              if (_info != null)
                ListTile(
                  title: Text(_info!.displayName),
                  subtitle: Text(
                    [
                      '@${_info!.username}',
                      if (_info!.subscribers.isNotEmpty) _info!.subscribers,
                    ].join(' · '),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  controller: _search,
                  decoration: InputDecoration(
                    hintText: tr('搜索本频道'),
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.search),
                      onPressed: () => _load(reset: true),
                    ),
                  ),
                  onSubmitted: (_) => _load(reset: true),
                ),
              ),
              if (_loading) StatusView.loading(),
              if (_error != null)
                StatusView(
                  title: tr('无法打开频道'),
                  message: _error,
                  action: tr('在 Telegram 中打开'),
                  onAction: () => openExternalTelegram(
                    'https://t.me/${widget.username}',
                    preferApp: true,
                  ),
                ),
              for (final p in _posts)
                ChannelPostCard(
                  post: p,
                  channel: _info ?? widget.store.channel(widget.username),
                  store: widget.store,
                  focused: widget.focusMsgId == p.msgId,
                ),
              if (_more)
                const Padding(
                  padding: EdgeInsets.all(20),
                  child: Center(child: CircularProgressIndicator()),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
