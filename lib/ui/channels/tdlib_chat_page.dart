import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../channels/tg_models.dart';
import '../../channels/tg_store.dart';
import '../widgets/pull_refresh.dart';
import '../widgets/status_view.dart';
import 'channel_post_card.dart';

class TdlibChatPage extends StatefulWidget {
  const TdlibChatPage({
    super.key,
    required this.store,
    required this.chatId,
    required this.title,
  });

  final TgStore store;
  final int chatId;
  final String title;

  @override
  State<TdlibChatPage> createState() => _TdlibChatPageState();
}

class _TdlibChatPageState extends State<TdlibChatPage> {
  final _posts = <TgPost>[];
  int? _before;
  String? _error;
  bool _loading = true;
  bool _more = false;
  final _search = TextEditingController();

  String get _tag => 'td${widget.chatId}';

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
    if (!reset && (_more || _before == null)) return;
    setState(() {
      if (reset) {
        _loading = true;
        _error = null;
      } else {
        _more = true;
      }
    });
    try {
      final page = await widget.store.tdlib.history(
        widget.chatId,
        _tag,
        before: reset ? 0 : (_before ?? 0),
        query: _search.text.trim().isEmpty ? null : _search.text.trim(),
      );
      if (!mounted) return;
      setState(() {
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
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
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
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: TextField(
                  controller: _search,
                  decoration: InputDecoration(hintText: tr('搜索本频道')),
                  onSubmitted: (_) => _load(reset: true),
                ),
              ),
              if (_loading) StatusView.loading(),
              if (_error != null)
                StatusView(title: tr('无法打开频道'), message: _error),
              for (final p in _posts)
                ChannelPostCard(
                  post: p,
                  store: widget.store,
                  chatId: widget.chatId,
                  channel: TgChannel(username: _tag, title: widget.title),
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
