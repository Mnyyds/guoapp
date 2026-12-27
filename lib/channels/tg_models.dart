class TgChannel {
  TgChannel({
    required this.username,
    this.title = '',
    this.avatar = '',
    this.subscribers = '',
    this.about = '',
    this.isAdult = false,
    this.adBlock = true,
    this.addedAt = 0,
    this.previewUnavailable,
  });

  final String username;
  String title;
  String avatar;
  String subscribers;
  String about;
  bool isAdult;
  bool adBlock;
  int addedAt;
  String? previewUnavailable;

  String get id => username.toLowerCase();
  String get displayName => title.isEmpty ? '@$username' : title;

  Map<String, Object?> toJson() => {
    'username': username,
    'title': title,
    'avatar': avatar,
    'subscribers': subscribers,
    'about': about,
    'isAdult': isAdult,
    'adBlock': adBlock,
    'addedAt': addedAt,
    if (previewUnavailable != null && previewUnavailable!.isNotEmpty)
      'previewUnavailable': previewUnavailable,
  };

  factory TgChannel.fromJson(Map<String, dynamic> json) => TgChannel(
    username: json['username'] as String? ?? '',
    title: json['title'] as String? ?? '',
    avatar: json['avatar'] as String? ?? '',
    subscribers: json['subscribers'] as String? ?? '',
    about: json['about'] as String? ?? '',
    isAdult: json['isAdult'] == true,
    adBlock: json['adBlock'] != false,
    addedAt: (json['addedAt'] as num?)?.toInt() ?? 0,
    previewUnavailable:
        (json['previewUnavailable'] as String?)?.isNotEmpty == true
        ? json['previewUnavailable'] as String
        : null,
  );

  static String? normalize(String raw) {
    var s = raw.trim();
    final lower = s.toLowerCase();
    for (final p in ['https://', 'http://']) {
      if (lower.startsWith(p)) {
        s = s.substring(p.length);
        break;
      }
    }
    final next = s.toLowerCase();
    for (final p in [
      'www.t.me/',
      't.me/s/',
      't.me/',
      'telegram.me/s/',
      'telegram.me/',
      '@',
    ]) {
      if (next.startsWith(p)) {
        s = s.substring(p.length);
        break;
      }
    }
    if (s.toLowerCase().startsWith('s/')) s = s.substring(2);
    s = s.split(RegExp(r'[/?#]')).first;
    if (s.length < 4 || s.length > 64) return null;
    if (!RegExp(r'^[A-Za-z0-9_]+$').hasMatch(s)) return null;
    return s;
  }
}

enum TgMediaKind { photo, video, gif }

class TgMedia {
  const TgMedia({
    required this.kind,
    required this.thumb,
    this.video,
    this.duration = 0,
    this.link = '',
    this.spoiler = false,
  });

  final TgMediaKind kind;
  final String thumb;
  final String? video;
  final int duration;
  final String link;
  final bool spoiler;

  String get id => link.isEmpty ? (video ?? thumb) : link;

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'thumb': thumb,
    'video': video,
    'duration': duration,
    'link': link,
    'spoiler': spoiler,
  };

  factory TgMedia.fromJson(Map<String, dynamic> json) => TgMedia(
    kind: TgMediaKind.values.firstWhere(
      (k) => k.name == json['kind'],
      orElse: () => TgMediaKind.photo,
    ),
    thumb: json['thumb'] as String? ?? '',
    video: json['video'] as String?,
    duration: (json['duration'] as num?)?.toInt() ?? 0,
    link: json['link'] as String? ?? '',
    spoiler: json['spoiler'] == true,
  );
}

class TgButton {
  const TgButton(this.text, this.url);
  final String text;
  final String url;
  Map<String, Object?> toJson() => {'text': text, 'url': url};
  factory TgButton.fromJson(Map<String, dynamic> json) =>
      TgButton(json['text'] as String? ?? '', json['url'] as String? ?? '');
}

class TgLinkPreview {
  const TgLinkPreview({
    this.site = '',
    this.title = '',
    this.desc = '',
    this.image = '',
    this.url = '',
  });
  final String site;
  final String title;
  final String desc;
  final String image;
  final String url;
  Map<String, Object?> toJson() => {
    'site': site,
    'title': title,
    'desc': desc,
    'image': image,
    'url': url,
  };
  factory TgLinkPreview.fromJson(Map<String, dynamic> json) => TgLinkPreview(
    site: json['site'] as String? ?? '',
    title: json['title'] as String? ?? '',
    desc: json['desc'] as String? ?? '',
    image: json['image'] as String? ?? '',
    url: json['url'] as String? ?? '',
  );
}

class TgTextLink {
  const TgTextLink(this.offset, this.length, this.url);
  final int offset;
  final int length;
  final String url;
  Map<String, Object?> toJson() => {
    'offset': offset,
    'length': length,
    'url': url,
  };
  factory TgTextLink.fromJson(Map<String, dynamic> json) => TgTextLink(
    (json['offset'] as num?)?.toInt() ?? 0,
    (json['length'] as num?)?.toInt() ?? 0,
    json['url'] as String? ?? '',
  );
}

class TgPost {
  TgPost({
    required this.channel,
    required this.msgId,
    this.date = 0,
    this.author = '',
    this.text = '',
    this.media = const [],
    this.links = const [],
    this.textLinks = const [],
    this.buttons = const [],
    this.preview,
    this.views = '',
    this.forwardedFrom = '',
    this.isService = false,
  });

  final String channel;
  final int msgId;
  int date;
  String author;
  String text;
  List<TgMedia> media;
  List<String> links;
  List<TgTextLink> textLinks;
  List<TgButton> buttons;
  TgLinkPreview? preview;
  String views;
  String forwardedFrom;
  bool isService;

  String get id => '${channel.toLowerCase()}/$msgId';

  String get permalink {
    if (channel.startsWith('td')) {
      final cid = int.tryParse(channel.replaceFirst('td', ''));
      if (cid != null && cid < -1000000000000) {
        return 'https://t.me/c/${-1000000000000 - cid}/$msgId';
      }
    }
    return 'https://t.me/$channel/$msgId';
  }

  List<String> get linkDomains {
    String? host(String u) => Uri.tryParse(u.trim())?.host.toLowerCase();
    return [
      for (final u in [
        ...links,
        ...buttons.map((b) => b.url),
        preview?.url ?? '',
      ])
        if (host(u) case final h? when h.isNotEmpty) h,
    ];
  }

  Map<String, Object?> toJson() => {
    'channel': channel,
    'msgId': msgId,
    'date': date,
    'author': author,
    'text': text,
    'media': [for (final m in media) m.toJson()],
    'links': links,
    'textLinks': [for (final l in textLinks) l.toJson()],
    'buttons': [for (final b in buttons) b.toJson()],
    'preview': preview?.toJson(),
    'views': views,
    'forwardedFrom': forwardedFrom,
    'isService': isService,
  };

  factory TgPost.fromJson(Map<String, dynamic> json) => TgPost(
    channel: json['channel'] as String? ?? '',
    msgId: (json['msgId'] as num?)?.toInt() ?? 0,
    date: (json['date'] as num?)?.toInt() ?? 0,
    author: json['author'] as String? ?? '',
    text: json['text'] as String? ?? '',
    media: [
      for (final raw in json['media'] as List? ?? const [])
        if (raw is Map) TgMedia.fromJson(Map<String, dynamic>.from(raw)),
    ],
    links: [
      for (final raw in json['links'] as List? ?? const [])
        if (raw is String) raw,
    ],
    textLinks: [
      for (final raw in json['textLinks'] as List? ?? const [])
        if (raw is Map) TgTextLink.fromJson(Map<String, dynamic>.from(raw)),
    ],
    buttons: [
      for (final raw in json['buttons'] as List? ?? const [])
        if (raw is Map) TgButton.fromJson(Map<String, dynamic>.from(raw)),
    ],
    preview: json['preview'] is Map
        ? TgLinkPreview.fromJson(
            Map<String, dynamic>.from(json['preview'] as Map),
          )
        : null,
    views: json['views'] as String? ?? '',
    forwardedFrom: json['forwardedFrom'] as String? ?? '',
    isService: json['isService'] == true,
  );
}

class TgChannelPage {
  const TgChannelPage({this.info, required this.posts, this.before});
  final TgChannel? info;
  final List<TgPost> posts;
  final int? before;
}

Set<int> albumMemberIds(TgPost post) {
  final ids = <int>{post.msgId};
  for (final media in post.media) {
    final match = RegExp(r'/(\d+)(?:\?.*)?$').firstMatch(media.link);
    final id = int.tryParse(match?.group(1) ?? '');
    if (id != null && id > 0) ids.add(id);
  }
  return ids;
}

bool sameAlbumPost(TgPost a, TgPost b) {
  if (a.channel.toLowerCase() != b.channel.toLowerCase()) return false;
  if (a.msgId == b.msgId) return true;
  if (a.media.length < 2 || b.media.length < 2) return false;
  if (albumMemberIds(a).intersection(albumMemberIds(b)).isNotEmpty) return true;
  return a.date != 0 &&
      a.date == b.date &&
      a.media.length == b.media.length &&
      a.text == b.text;
}

TgPost preferAlbumPost(TgPost a, TgPost b) {
  bool td(TgPost post) => post.media.any(
    (m) =>
        m.thumb.startsWith('tdfile://') ||
        (m.video?.startsWith('tdfile://') ?? false),
  );
  final keep = td(a) == td(b) ? (a.msgId <= b.msgId ? a : b) : (td(a) ? a : b);
  final id = a.msgId <= b.msgId ? a.msgId : b.msgId;
  if (keep.msgId == id) return keep;
  return TgPost(
    channel: keep.channel,
    msgId: id,
    date: keep.date,
    author: keep.author,
    text: keep.text,
    media: keep.media,
    links: keep.links,
    textLinks: keep.textLinks,
    buttons: keep.buttons,
    preview: keep.preview,
    views: keep.views,
    forwardedFrom: keep.forwardedFrom,
    isService: keep.isService,
  );
}

List<TgPost> collapseAlbumDuplicates(List<TgPost> input) {
  final out = <TgPost>[];
  for (final post in input) {
    final idx = out.indexWhere((other) => sameAlbumPost(other, post));
    if (idx < 0) {
      out.add(post);
    } else {
      out[idx] = preferAlbumPost(out[idx], post);
    }
  }
  out.sort((a, b) => b.msgId.compareTo(a.msgId));
  return out;
}
