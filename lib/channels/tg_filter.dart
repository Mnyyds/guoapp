import 'dart:convert';

import 'tg_models.dart';

enum TgRuleKind {
  keyword('关键词'),
  regex('正则'),
  domain('链接域名');

  const TgRuleKind(this.label);
  final String label;
}

class TgRule {
  TgRule({
    required this.kind,
    required this.pattern,
    this.channel,
    this.enabled = true,
    String? id,
  }) : id = id ?? DateTime.now().microsecondsSinceEpoch.toString();

  final String id;
  TgRuleKind kind;
  String pattern;
  String? channel;
  bool enabled;

  bool matches(TgPost p) {
    final pat = pattern.trim();
    if (!enabled || pat.isEmpty) return false;
    if (channel != null && channel != p.channel.toLowerCase()) return false;
    final hay = [
      p.text,
      ...p.buttons.map((b) => b.text),
      p.preview?.title ?? '',
      p.preview?.desc ?? '',
    ].join('\n');
    switch (kind) {
      case TgRuleKind.keyword:
        return TgFilter.fold(hay).contains(TgFilter.fold(pat));
      case TgRuleKind.regex:
        try {
          return RegExp(pat, caseSensitive: false).hasMatch(
            '$hay\n${[...p.links, ...p.buttons.map((b) => b.url)].join('\n')}',
          );
        } catch (_) {
          return false;
        }
      case TgRuleKind.domain:
        final d = pat.toLowerCase().replaceAll('*.', '');
        return p.linkDomains.any((h) => h == d || h.endsWith('.$d'));
    }
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'pattern': pattern,
    'channel': channel,
    'enabled': enabled,
  };

  factory TgRule.fromJson(Map<String, dynamic> json) => TgRule(
    id: json['id'] as String?,
    kind: TgRuleKind.values.firstWhere(
      (k) => k.name == json['kind'],
      orElse: () => TgRuleKind.keyword,
    ),
    pattern: json['pattern'] as String? ?? '',
    channel: (json['channel'] as String?)?.isNotEmpty == true
        ? json['channel'] as String
        : null,
    enabled: json['enabled'] != false,
  );

  TgRule copyWith({String? channel}) => TgRule(
    id: id,
    kind: kind,
    pattern: pattern,
    channel: channel ?? this.channel,
    enabled: enabled,
  );
}

enum TgFilterMode {
  hide('直接隐藏'),
  fold('折叠为「已屏蔽」');

  const TgFilterMode(this.label);
  final String label;
}

class TgVerdict {
  const TgVerdict(this.blocked, this.reason);
  final bool blocked;
  final String reason;
  static const pass = TgVerdict(false, '');
}

class TgRuleBundle {
  const TgRuleBundle({
    required this.mode,
    required this.heuristics,
    required this.rules,
  });
  final TgFilterMode mode;
  final bool heuristics;
  final List<TgRule> rules;
}

class TgFilter {
  static const adTags = [
    '#广告',
    '#推广',
    '#赞助',
    '#ad',
    '#ads',
    '#promo',
    '#sponsored',
    '【广告】',
    '[广告]',
    '（广告）',
    '(广告)',
    '广告合作',
    '商务合作',
    '投放广告',
    '广告投放',
    'sponsored',
    'advertisement',
  ];
  static const spamWords = [
    '博彩',
    '娱乐城',
    '百家乐',
    '真人荷官',
    '体育投注',
    '首充',
    '彩金',
    '返水',
    '棋牌',
    '赌场',
    '老虎机',
    '电子游艺',
    'usdt',
    '担保交易',
    '日赚',
    '躺赚',
    '跑分',
    '代收代付',
    '网赚',
    '引流',
    '接单',
    '实体店招商',
    '开户',
    '存款',
    '提款秒到',
    '注册送',
    '注册即送',
    '充值',
    '返利',
    '佣金',
  ];
  static const callToAction = [
    '点击',
    '立即',
    '下载',
    '注册',
    '入口',
    '官网',
    '进群',
    '加群',
    '联系',
    '咨询',
    '福利',
    '优惠',
    '领取',
    '免费领',
    '扫码',
    'join',
    'click',
    'download',
    'register',
    'sign up',
    'bonus',
  ];

  static String fold(String s) {
    final buf = StringBuffer();
    for (final r in s.runes) {
      buf.writeCharCode(r);
    }
    return buf.toString().toLowerCase();
  }

  static bool isBotLink(String url) {
    final u = Uri.tryParse(url);
    if (u == null) return false;
    final h = u.host.toLowerCase();
    if (h != 't.me' && h != 'telegram.me') return false;
    final start = u.queryParameters['start'];
    final name = u.pathSegments.isEmpty ? '' : u.pathSegments.first;
    return start != null &&
        start.isNotEmpty &&
        name.toLowerCase().endsWith('bot');
  }

  static bool isOwn(String url, String channel) {
    final u = Uri.tryParse(url);
    if (u == null) return true;
    final h = u.host.toLowerCase();
    if (h.isEmpty) return true;
    if (h == 't.me' || h == 'telegram.me') {
      final first = u.pathSegments.isEmpty
          ? ''
          : u.pathSegments.first.toLowerCase();
      return first == channel || first == 's' || first.isEmpty;
    }
    return false;
  }

  static TgVerdict heuristic(TgPost p) {
    if (p.isService) return TgVerdict.pass;
    final lower = p.text.toLowerCase();
    var score = 0;
    final why = <String>[];
    for (final t in adTags) {
      if (lower.contains(t.toLowerCase())) {
        score += 3;
        why.add('广告标记 $t');
        break;
      }
    }
    final spam = [
      for (final w in spamWords)
        if (lower.contains(w)) w,
    ];
    if (spam.length >= 2) {
      score += 3;
      why.add('推广词 ${spam.take(3).join('/')}');
    } else if (spam.length == 1) {
      score += 1;
    }
    final cta = callToAction.any(lower.contains);
    final own = p.channel.toLowerCase();
    final external = [
      for (final b in p.buttons)
        if (!isOwn(b.url, own) && !isBotLink(b.url)) b,
    ];
    if (external.isNotEmpty) {
      score += cta || spam.isNotEmpty ? 3 : 1;
      why.add('外链按钮 ${external.length} 个');
    }
    final invites = [
      for (final u in [...p.links, ...p.buttons.map((b) => b.url)])
        if (u.contains('t.me/+') ||
            u.contains('joinchat') ||
            u.contains('t.me/addlist'))
          u,
    ];
    final foreign = [
      for (final u in p.links)
        if (!isOwn(u, own)) u,
    ];
    final stripped = p.text
        .replaceAll(RegExp(r'https?://\S+|t\.me/\S+|@[A-Za-z0-9_]{4,}'), '')
        .trim();
    if (p.media.isEmpty &&
        (foreign.isNotEmpty || invites.isNotEmpty) &&
        stripped.length < 60) {
      score += cta || invites.isNotEmpty ? 3 : 2;
      why.add('纯推广链接');
    }
    if (invites.isNotEmpty && cta) score += 1;
    if ((lower.contains('置顶') || lower.contains('pinned')) &&
        (foreign.isNotEmpty || external.isNotEmpty)) {
      score += 2;
      why.add('置顶推广');
    }
    return score >= 3 ? TgVerdict(true, why.join(' · ')) : TgVerdict.pass;
  }

  static TgVerdict verdict(
    TgPost p,
    List<TgRule> rules, {
    required bool heuristics,
    bool channelAdBlock = true,
  }) {
    for (final r in rules) {
      if (r.matches(p)) {
        return TgVerdict(true, '规则 ${r.kind.label}：${r.pattern}');
      }
    }
    return heuristics && channelAdBlock ? heuristic(p) : TgVerdict.pass;
  }

  static List<TgRule> suggestions(TgPost p) {
    final out = <TgRule>[];
    for (final d in p.linkDomains.toSet()) {
      if (d != 't.me' && d != 'telegram.me') {
        out.add(TgRule(kind: TgRuleKind.domain, pattern: d));
      }
    }
    for (final b in p.buttons) {
      if (b.text.isNotEmpty) {
        out.add(TgRule(kind: TgRuleKind.keyword, pattern: b.text));
      }
    }
    for (final m in RegExp(
      r'#([\p{L}\p{N}_]{2,20})',
      unicode: true,
    ).allMatches(p.text).take(4)) {
      out.add(TgRule(kind: TgRuleKind.keyword, pattern: '#${m.group(1)}'));
    }
    for (final line in p.text.split('\n')) {
      final t = line.trim();
      if (t.length >= 4) {
        out.add(
          TgRule(
            kind: TgRuleKind.keyword,
            pattern: t.substring(0, t.length.clamp(0, 16)),
          ),
        );
        break;
      }
    }
    final seen = <String>{};
    return [
      for (final r in out)
        if (seen.add('${r.kind.name}${r.pattern.toLowerCase()}')) r,
    ];
  }

  static String exportBundle(TgRuleBundle b) =>
      const JsonEncoder.withIndent('  ').convert({
        'version': 1,
        'mode': b.mode.name,
        'heuristics': b.heuristics,
        'rules': [for (final r in b.rules) r.toJson()],
      });

  static TgRuleBundle? importRules(String text) {
    try {
      final o = jsonDecode(text);
      if (o is Map && o['rules'] is List) {
        return TgRuleBundle(
          mode: TgFilterMode.values.firstWhere(
            (m) => m.name == o['mode'],
            orElse: () => TgFilterMode.fold,
          ),
          heuristics: o['heuristics'] != false,
          rules: [
            for (final raw in o['rules'] as List)
              if (raw is Map) TgRule.fromJson(Map<String, dynamic>.from(raw)),
          ],
        );
      }
    } catch (_) {}
    final rules = <TgRule>[];
    for (final line in text.split('\n')) {
      final s = line.trim();
      if (s.isEmpty || s.startsWith('//')) continue;
      if (s.startsWith('re:')) {
        rules.add(TgRule(kind: TgRuleKind.regex, pattern: s.substring(3)));
      } else if (s.startsWith('domain:')) {
        rules.add(TgRule(kind: TgRuleKind.domain, pattern: s.substring(7)));
      } else {
        rules.add(TgRule(kind: TgRuleKind.keyword, pattern: s));
      }
    }
    return rules.isEmpty
        ? null
        : TgRuleBundle(mode: TgFilterMode.fold, heuristics: true, rules: rules);
  }
}
