class TgBotLink {
  const TgBotLink(this.bot, this.payload);
  final String bot;
  final String payload;
  String get webUrl =>
      'https://t.me/$bot?start=${Uri.encodeQueryComponent(payload)}';
  String get tgUrl =>
      'tg://resolve?domain=$bot&start=${Uri.encodeQueryComponent(payload)}';

  static TgBotLink? parse(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return null;
    if (TgDeepLink.isSchemeless(s)) s = 'https://$s';
    final uri = Uri.tryParse(s);
    if (uri == null) return null;
    final payload =
        (uri.queryParameters['start'] ?? uri.queryParameters['startapp'])
            ?.trim();
    if (payload == null || payload.isEmpty) return null;
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    String? bot;
    if (scheme == 'tg' && host == 'resolve') {
      bot = uri.queryParameters['domain'];
    } else if (TgDeepLink.hosts.contains(host)) {
      bot = uri.pathSegments.isEmpty ? null : uri.pathSegments.first;
    }
    if (bot == null ||
        TgDeepLink.reserved.contains(bot.toLowerCase()) ||
        !TgDeepLink.validUsername(bot, minLen: 3)) {
      return null;
    }
    return TgBotLink(bot, payload);
  }
}

sealed class TgDeepLink {
  const TgDeepLink();

  static const hosts = {
    't.me',
    'www.t.me',
    'telegram.me',
    'www.telegram.me',
    'telegram.dog',
    'www.telegram.dog',
  };
  static const reserved = {
    'iv',
    'share',
    'addstickers',
    'addemoji',
    'addtheme',
    'setlanguage',
    'proxy',
    'socks',
    'bg',
    'login',
    'contact',
    'nft',
    'giftcode',
    'boost',
    'addlist',
    'c',
    'joinchat',
    's',
  };

  static bool isSchemeless(String s) {
    final l = s.toLowerCase();
    return hosts.any((h) => l.startsWith('$h/') || l.startsWith('$h?'));
  }

  static bool validUsername(String s, {int minLen = 4}) =>
      s.length >= minLen &&
      s.length <= 64 &&
      RegExp(r'^[A-Za-z0-9_]+$').hasMatch(s);

  static TgDeepLink? parse(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return null;
    if (s.startsWith('@')) {
      final u = s.substring(1);
      return u.toLowerCase() != '' &&
              !reserved.contains(u.toLowerCase()) &&
              validUsername(u)
          ? TgChannelLink(u)
          : null;
    }
    final bot = TgBotLink.parse(s);
    if (bot != null) return TgBotDeepLink(bot);
    if (isSchemeless(s)) s = 'https://$s';
    final uri = Uri.tryParse(s);
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'tg') return _tg(uri);
    if ((scheme == 'http' || scheme == 'https') &&
        hosts.contains(uri.host.toLowerCase())) {
      return _web(uri);
    }
    return null;
  }

  static TgDeepLink? _tg(Uri uri) {
    final action = (uri.host.isNotEmpty ? uri.host : uri.path)
        .toLowerCase()
        .replaceAll('/', '');
    switch (action) {
      case 'join':
        final hash = uri.queryParameters['invite']?.trim() ?? '';
        return hash.isEmpty ? null : TgInviteLink('https://t.me/+$hash');
      case 'privatepost':
        final rawId = int.tryParse(uri.queryParameters['channel'] ?? '');
        if (rawId == null || rawId <= 0) return null;
        final post = int.tryParse(uri.queryParameters['post'] ?? '');
        return TgPrivateLink(
          -1000000000000 - rawId,
          post != null && post > 0 ? post : null,
        );
      case 'resolve':
        final domain = uri.queryParameters['domain']?.trim() ?? '';
        if (reserved.contains(domain.toLowerCase()) || !validUsername(domain)) {
          return null;
        }
        final post = int.tryParse(uri.queryParameters['post'] ?? '');
        return TgChannelLink(domain, post != null && post > 0 ? post : null);
      default:
        return null;
    }
  }

  static TgDeepLink? _web(Uri uri) {
    final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segs.isEmpty) return null;
    final first = segs.first;
    final low = first.toLowerCase();
    if (first.startsWith('+')) {
      final hash = first.substring(1);
      return hash.isEmpty ? null : TgInviteLink('https://t.me/+$hash');
    }
    if (low == 'joinchat') {
      final hash = segs.length > 1 ? segs[1] : '';
      return hash.isEmpty ? null : TgInviteLink('https://t.me/joinchat/$hash');
    }
    if (low == 'c') {
      final rawId = segs.length > 1 ? int.tryParse(segs[1]) : null;
      if (rawId == null || rawId <= 0) return null;
      final tail = segs.skip(2);
      if (tail.any((s) => int.tryParse(s) == null)) return null;
      final post = tail.isEmpty ? null : int.tryParse(tail.last);
      return TgPrivateLink(
        -1000000000000 - rawId,
        post != null && post > 0 ? post : null,
      );
    }
    final channelSegs = low == 's' ? segs.skip(1).toList() : segs;
    if (channelSegs.isEmpty) return null;
    final username = channelSegs.first;
    if (reserved.contains(username.toLowerCase()) || !validUsername(username)) {
      return null;
    }
    final rest = channelSegs.skip(1).toList();
    if (rest.isEmpty) return TgChannelLink(username);
    if (rest.every((s) => int.tryParse(s) != null)) {
      final msgId = int.tryParse(rest.last);
      return msgId != null && msgId > 0 ? TgChannelLink(username, msgId) : null;
    }
    return null;
  }

  String? get tgNativeUrl => switch (this) {
    TgBotDeepLink(:final link) => link.tgUrl,
    TgChannelLink(:final username, :final msgId) =>
      msgId == null
          ? 'tg://resolve?domain=$username'
          : 'tg://resolve?domain=$username&post=$msgId',
    TgPrivateLink(:final chatId, :final msgId) => () {
      final raw = -1000000000000 - chatId;
      if (raw <= 0) return null;
      return msgId == null
          ? 'tg://privatepost?channel=$raw'
          : 'tg://privatepost?channel=$raw&post=$msgId';
    }(),
    TgInviteLink(:final link) => () {
      final plus = link.indexOf('t.me/+');
      if (plus >= 0) return 'tg://join?invite=${link.substring(plus + 6)}';
      final join = link.indexOf('joinchat/');
      if (join >= 0) return 'tg://join?invite=${link.substring(join + 9)}';
      return null;
    }(),
  };
}

class TelegramLaunch {
  const TelegramLaunch({required this.webUrl, this.appUrl});
  final String webUrl;
  final String? appUrl;
}

TelegramLaunch? telegramLaunchFor(String raw) {
  final deep = TgDeepLink.parse(raw);
  if (deep == null) return null;
  final web = switch (deep) {
    TgBotDeepLink(:final link) => link.webUrl,
    TgChannelLink(:final username, :final msgId) =>
      msgId == null
          ? 'https://t.me/$username'
          : 'https://t.me/$username/$msgId',
    TgPrivateLink(:final chatId, :final msgId) =>
      msgId == null
          ? 'https://t.me/c/${-1000000000000 - chatId}'
          : 'https://t.me/c/${-1000000000000 - chatId}/$msgId',
    TgInviteLink(:final link) => link,
  };
  return TelegramLaunch(webUrl: web, appUrl: deep.tgNativeUrl);
}

class TgBotDeepLink extends TgDeepLink {
  const TgBotDeepLink(this.link);
  final TgBotLink link;
}

class TgChannelLink extends TgDeepLink {
  const TgChannelLink(this.username, [this.msgId]);
  final String username;
  final int? msgId;
}

class TgPrivateLink extends TgDeepLink {
  const TgPrivateLink(this.chatId, [this.msgId]);
  final int chatId;
  final int? msgId;
}

class TgInviteLink extends TgDeepLink {
  const TgInviteLink(this.link);
  final String link;
}
