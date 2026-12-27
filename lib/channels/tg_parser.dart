import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;

import 'tg_models.dart';

class TgParser {
  static final _bg = RegExp(r"background-image:url\('([^']+)'\)");
  static final _before = RegExp(r'data-before="(\d+)"');
  static final _prev = RegExp(r'<link rel="prev" href="[^"]*before=(\d+)');

  static String _background(Element? e) =>
      _bg.firstMatch(e?.attributes['style'] ?? '')?.group(1) ?? '';

  static int _clock(String s) =>
      s.split(':').fold(0, (a, p) => a * 60 + (int.tryParse(p) ?? 0));

  static String? normalizeHref(String raw) {
    final h = raw.trim();
    if (h.isEmpty ||
        h.startsWith('?') ||
        h.startsWith('#') ||
        h.toLowerCase().startsWith('javascript:')) {
      return null;
    }
    final low = h.toLowerCase();
    if (low.startsWith('http://') ||
        low.startsWith('https://') ||
        low.startsWith('tg:')) {
      return h;
    }
    if (h.startsWith('//')) return 'https:$h';
    if (low.startsWith('t.me/') || low.startsWith('telegram.me/')) {
      return 'https://$h';
    }
    if (h.startsWith('/')) return 'https://t.me$h';
    return null;
  }

  static (String, List<TgTextLink>) richText(Element? e) {
    if (e == null) return ('', const []);
    final sb = StringBuffer();
    final rawLinks = <TgTextLink>[];
    void walk(Node node) {
      if (node is Text) {
        sb.write(node.text);
        return;
      }
      if (node is! Element) return;
      if (node.localName == 'br') {
        sb.write('\n');
        return;
      }
      final href = node.localName == 'a'
          ? normalizeHref(node.attributes['href'] ?? '')
          : null;
      final start = sb.length;
      for (final child in node.nodes) {
        walk(child);
      }
      final end = sb.length;
      if (href != null && end > start) {
        rawLinks.add(TgTextLink(start, end - start, href));
      }
    }

    for (final child in e.nodes) {
      walk(child);
    }
    final full = sb.toString();
    var lead = 0;
    while (lead < full.length && full[lead].trim().isEmpty) {
      lead++;
    }
    var tail = full.length;
    while (tail > lead && full[tail - 1].trim().isEmpty) {
      tail--;
    }
    if (lead >= tail) return ('', const []);
    final trimmed = full.substring(lead, tail);
    if (rawLinks.isEmpty) return (trimmed, const []);
    final links = <TgTextLink>[];
    for (final l in rawLinks) {
      final s = (l.offset > lead ? l.offset : lead) - lead;
      final end =
          ((l.offset + l.length) < tail ? (l.offset + l.length) : tail) - lead;
      if (end > s) links.add(TgTextLink(s, end - s, l.url));
    }
    return (trimmed, links);
  }

  static String text(Element? e) => richText(e).$1;

  static TgChannelPage page(String html, String channel) {
    final doc = html_parser.parse(html);
    final posts = [
      for (final wrap in doc.querySelectorAll('div.tgme_widget_message_wrap'))
        ?post(wrap),
    ]..sort((a, b) => b.msgId.compareTo(a.msgId));
    final before =
        int.tryParse(_before.firstMatch(html)?.group(1) ?? '') ??
        int.tryParse(_prev.firstMatch(html)?.group(1) ?? '');
    return TgChannelPage(
      info: info(doc, channel),
      posts: posts,
      before: before,
    );
  }

  static TgChannel? info(Document doc, String channel) {
    final title =
        doc.querySelector('.tgme_channel_info_header_title')?.text.trim() ?? '';
    if (title.isEmpty) return null;
    final user =
        doc
            .querySelector('.tgme_channel_info_header_username a')
            ?.text
            .replaceFirst('@', '') ??
        channel;
    var subs = '';
    for (final counter in doc.querySelectorAll('.tgme_channel_info_counter')) {
      final type = counter.querySelector('.counter_type')?.text ?? '';
      if (type.startsWith('subscriber')) {
        subs = counter.querySelector('.counter_value')?.text ?? '';
        break;
      }
    }
    return TgChannel(
      username: user.isEmpty ? channel : user,
      title: title,
      avatar:
          doc.querySelector('i.tgme_page_photo_image img')?.attributes['src'] ??
          '',
      subscribers: subs,
      about: text(doc.querySelector('.tgme_channel_info_description')),
    );
  }

  static TgPost? post(Element w) {
    final m = w.querySelector('[data-post]');
    if (m == null) return null;
    final dp = (m.attributes['data-post'] ?? '').split('/');
    if (dp.length != 2) return null;
    final id = int.tryParse(dp[1]);
    if (id == null) return null;
    final p = TgPost(channel: dp[0], msgId: id);
    p.isService =
        m.classes.contains('service_message') ||
        w.outerHtml.contains('service_message');
    p.author = w.querySelector('.tgme_widget_message_from_author')?.text ?? '';
    p.forwardedFrom =
        w.querySelector('.tgme_widget_message_forwarded_from_name')?.text ?? '';
    final datetime = w.querySelector('time[datetime]')?.attributes['datetime'];
    if (datetime != null) {
      p.date = DateTime.tryParse(datetime)?.millisecondsSinceEpoch ?? 0;
      if (p.date > 0) p.date = p.date ~/ 1000;
    }
    p.views = w.querySelector('.tgme_widget_message_views')?.text ?? '';
    final bodies = w.querySelectorAll('div.js-message_text');
    if (bodies.isNotEmpty) {
      final body = bodies.last;
      final rich = richText(body);
      p.text = rich.$1;
      p.textLinks = rich.$2;
      p.links = [
        for (final a in body.querySelectorAll('a[href]'))
          ?normalizeHref(a.attributes['href'] ?? ''),
      ];
    }
    p.media = [
      for (final a in w.querySelectorAll(
        'a.tgme_widget_message_photo_wrap, a.tgme_widget_message_video_player',
      ))
        ?_media(a),
    ];
    p.buttons = [
      for (final a in w.querySelectorAll(
        'a.tgme_widget_message_inline_button[href]',
      ))
        TgButton(a.text.trim(), a.attributes['href'] ?? ''),
    ];
    final lp = w.querySelector('a.tgme_widget_message_link_preview[href]');
    if (lp != null) {
      p.preview = TgLinkPreview(
        site: lp.querySelector('.link_preview_site_name')?.text ?? '',
        title: lp.querySelector('.link_preview_title')?.text ?? '',
        desc: lp.querySelector('.link_preview_description')?.text ?? '',
        image: _background(lp.querySelector('i[style]')),
        url: lp.attributes['href'] ?? '',
      );
    }
    if (p.text.isEmpty &&
        p.media.isEmpty &&
        p.preview == null &&
        !p.isService) {
      p.text =
          w.querySelector('.message_media_not_supported_label')?.text ?? '';
    }
    return p;
  }

  static TgMedia? _media(Element a) {
    final link = (a.attributes['href'] ?? '').replaceAll('?single', '');
    final spoiler = a.className.contains('blured');
    if (a.classes.contains('tgme_widget_message_photo_wrap')) {
      final thumb = _background(a);
      if (thumb.isEmpty) return null;
      return TgMedia(
        kind: TgMediaKind.photo,
        thumb: thumb,
        link: link,
        spoiler: spoiler,
      );
    }
    final src = a.querySelector('video[src]')?.attributes['src'];
    final dur = _clock(a.querySelector('.message_video_duration')?.text ?? '');
    final gif =
        a.querySelector('.tgme_widget_message_gif') != null ||
        (src != null && dur == 0 && a.querySelector('video[loop]') != null);
    return TgMedia(
      kind: gif ? TgMediaKind.gif : TgMediaKind.video,
      thumb: _background(a.querySelector('i.tgme_widget_message_video_thumb')),
      video: src,
      duration: dur,
      link: link,
      spoiler: spoiler,
    );
  }
}
