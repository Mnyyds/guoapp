import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'channel_http.dart';
import 'tg_models.dart';
import 'tg_parser.dart';

TgChannelPage parseTelegramPreview((String, String) input) =>
    TgParser.page(input.$1, input.$2);

class TgClient {
  TgClient({this.base = 'https://t.me'});

  String base;
  Future<(String, String)> Function(String url)? fixture;

  static const ua =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1';

  Future<TgChannelPage> page(
    String channel, {
    int? before,
    String? query,
  }) async {
    final q = <String>[
      if (query != null && query.isNotEmpty)
        'q=${Uri.encodeQueryComponent(query)}',
      if (before != null) 'before=$before',
    ];
    final url = '$base/s/$channel${q.isEmpty ? '' : '?${q.join('&')}'}';
    final (html, finalUrl) = await get(url);
    final path = Uri.tryParse(finalUrl)?.path ?? '';
    if (!path.startsWith('/s/')) {
      throw TgClientException(
        '@$channel 的网页预览不可用（频道关闭了网页预览或不是公开频道）。可「在 Telegram 中打开」。',
        previewUnavailable: true,
      );
    }
    return compute(parseTelegramPreview, (html, channel));
  }

  Future<TgPost?> post(String channel, int id) async {
    final page = await this.page(channel, before: id + 1);
    for (final p in page.posts) {
      if (p.msgId == id) return p;
    }
    return null;
  }

  Future<(String, String)> get(String url) async {
    final stub = fixture;
    if (stub != null) {
      final hit = await stub(url);
      return hit;
    }
    final client = channelHttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(
        HttpHeaders.acceptLanguageHeader,
        'zh-CN,zh;q=0.9,en;q=0.8',
      );
      req.followRedirects = true;
      final res = await req.close().timeout(const Duration(seconds: 15));
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode < 200 || res.statusCode > 299) {
        throw TgClientException('Telegram 网页预览 HTTP ${res.statusCode}');
      }
      return (
        body,
        res.redirects.isEmpty ? url : res.redirects.last.location.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }
}

class TgClientException implements Exception {
  TgClientException(this.message, {this.previewUnavailable = false});
  final String message;
  final bool previewUnavailable;
  @override
  String toString() => message;
}
