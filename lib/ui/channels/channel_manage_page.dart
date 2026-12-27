import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app_language.dart';
import '../../channels/tg_filter.dart';
import '../../channels/tg_store.dart';
import '../settings/settings_rows.dart';
import '../widgets/app_switch.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import 'tdlib_login_page.dart';
import '../shell/app_shell.dart';

class ChannelManagePage extends StatefulWidget {
  const ChannelManagePage({super.key, required this.store});
  final TgStore store;

  @override
  State<ChannelManagePage> createState() => _ChannelManagePageState();
}

class _ChannelManagePageState extends State<ChannelManagePage> {
  final _channel = TextEditingController();
  final _pattern = TextEditingController();
  final _base = TextEditingController();
  var _kind = TgRuleKind.keyword;
  var _adult = false;
  String? _note;
  bool? _channelsExpanded;
  bool? _rulesExpanded;

  @override
  void initState() {
    super.initState();
    _base.text = widget.store.baseUrl;
    _loadExpanded();
  }

  Future<void> _loadExpanded() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      if (prefs.containsKey('channelsManageChannelsExpanded')) {
        _channelsExpanded = prefs.getBool('channelsManageChannelsExpanded');
      }
      if (prefs.containsKey('channelsManageRulesExpanded')) {
        _rulesExpanded = prefs.getBool('channelsManageRulesExpanded');
      }
    });
  }

  bool _expanded(bool? saved, int count) => saved ?? count <= 5;

  Future<void> _setExpanded(String key, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, value);
  }

  @override
  void dispose() {
    _channel.dispose();
    _pattern.dispose();
    _base.dispose();
    super.dispose();
  }

  void _subscribe() {
    final added = widget.store.add(_channel.text, adult: _adult);
    setState(() {
      _note = added == null ? tr('无效的频道名') : tr('已订阅');
      if (added != null) {
        _channel.clear();
        _adult = false;
      }
    });
    if (added != null) widget.store.refresh(null);
  }

  void _addRule() {
    final pat = _pattern.text.trim();
    if (pat.isEmpty) return;
    if (_kind == TgRuleKind.regex) {
      try {
        RegExp(pat);
      } catch (_) {
        setState(() => _note = tr('正则无效'));
        return;
      }
    }
    widget.store.addRule(TgRule(kind: _kind, pattern: pat));
    _pattern.clear();
    setState(() => _note = tr('已添加'));
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    return Scaffold(
      appBar: AppBar(
        title: Text(tr('频道管理')),
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      ),
      body: ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          final visible = store.visible();
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              GroupCard(
                children: [
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          tr('添加公开频道'),
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const SizedBox(height: 8),
                        FormTextField(
                          controller: _channel,
                          decoration: InputDecoration(
                            hintText: tr('频道用户名 / t.me 链接'),
                          ),
                          onSubmitted: (_) => _subscribe(),
                        ),
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(tr('限制级频道')),
                          trailing: AppSwitch(
                            value: _adult,
                            onChanged: (v) => setState(() => _adult = v),
                          ),
                        ),
                        FilledButton(
                          onPressed: _subscribe,
                          child: Text(tr('订阅')),
                        ),
                        Text(
                          tr('通过 t.me/s/<频道> 网页预览读取，无需登录。'),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (visible.isNotEmpty) ...[
                const SizedBox(height: 16),
                _FoldHeader(
                  title: tr('已添加频道（{0}）', [visible.length]),
                  expanded: _expanded(_channelsExpanded, visible.length),
                  onTap: () {
                    final next = !_expanded(_channelsExpanded, visible.length);
                    setState(() => _channelsExpanded = next);
                    _setExpanded('channelsManageChannelsExpanded', next);
                  },
                ),
                if (_expanded(_channelsExpanded, visible.length)) ...[
                  const SizedBox(height: 8),
                  GroupCard(
                    children: [
                      for (final c in visible)
                        ListTile(
                          title: Text(c.displayName),
                          subtitle: Text(
                            '@${c.username}${c.subscribers.isEmpty ? '' : ' · ${c.subscribers}'}',
                          ),
                          trailing: TextButton(
                            onPressed: () => store.remove(c.id),
                            child: Text(tr('退订')),
                          ),
                        ),
                    ],
                  ),
                ],
              ],
              const SizedBox(height: 16),
              GroupCard(
                children: [
                  SettingsTile(
                    title: tr('屏蔽方式'),
                    value: store.mode.label,
                    onTap: () async {
                      final next = await showOptionDialog<TgFilterMode>(
                        context,
                        title: tr('屏蔽方式'),
                        options: {
                          for (final m in TgFilterMode.values) m: m.label,
                        },
                        selected: store.mode,
                      );
                      if (next != null) store.chooseMode(next);
                    },
                  ),
                  ListTile(
                    title: Text(tr('内置广告识别')),
                    subtitle: Text(tr('广告标记 / 推广词 / 外链按钮')),
                    trailing: AppSwitch(
                      value: store.heuristics,
                      onChanged: store.enableHeuristics,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              GroupCard(
                children: [
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          tr('添加规则'),
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          children: [
                            for (final k in TgRuleKind.values)
                              ChoiceChip(
                                label: Text(k.label),
                                selected: _kind == k,
                                onSelected: (_) => setState(() => _kind = k),
                              ),
                          ],
                        ),
                        FormTextField(
                          controller: _pattern,
                          decoration: InputDecoration(
                            hintText: switch (_kind) {
                              TgRuleKind.keyword => tr('关键词'),
                              TgRuleKind.regex => tr('正则表达式'),
                              TgRuleKind.domain => 'example.com',
                            },
                          ),
                          onSubmitted: (_) => _addRule(),
                        ),
                        FilledButton(
                          onPressed: _addRule,
                          child: Text(tr('添加')),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (store.rules.isNotEmpty) ...[
                const SizedBox(height: 16),
                _FoldHeader(
                  title: tr('已添加规则（{0}）', [store.rules.length]),
                  expanded: _expanded(_rulesExpanded, store.rules.length),
                  onTap: () {
                    final next = !_expanded(_rulesExpanded, store.rules.length);
                    setState(() => _rulesExpanded = next);
                    _setExpanded('channelsManageRulesExpanded', next);
                  },
                ),
                if (_expanded(_rulesExpanded, store.rules.length)) ...[
                  const SizedBox(height: 8),
                  GroupCard(
                    children: [
                      for (final r in store.rules)
                        ListTile(
                          title: Text(r.pattern),
                          subtitle: Text(
                            '${r.kind.label} · ${r.channel == null ? tr('全部频道') : '@${r.channel}'}',
                          ),
                          leading: Checkbox(
                            value: r.enabled,
                            onChanged: (_) => store.toggleRule(r.id),
                          ),
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () => store.removeRule(r.id),
                          ),
                        ),
                    ],
                  ),
                ],
              ],
              const SizedBox(height: 16),
              GroupCard(
                children: [
                  SettingsTile(
                    title: tr('TDLib 登录与私有频道'),
                    subtitle: store.tdlib.status.label,
                    onTap: () => openPage<void>(
                      context,
                      (_) => TdlibLoginPage(store: store),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              GroupCard(
                children: [
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          tr('t.me 网页访问地址'),
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        FormTextField(
                          controller: _base,
                          url: true,
                          decoration: const InputDecoration(
                            hintText: 'https://t.me',
                          ),
                        ),
                        FilledButton(
                          onPressed: () {
                            store.updateBaseUrl(_base.text);
                            setState(() => _note = tr('已保存访问地址'));
                          },
                          child: Text(tr('保存')),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              GroupCard(
                children: [
                  ListTile(
                    title: Text(tr('导出到剪贴板')),
                    onTap: () async {
                      await Clipboard.setData(
                        ClipboardData(text: store.exportRules()),
                      );
                      setState(
                        () => _note = tr('已复制 {0} 条规则', [store.rules.length]),
                      );
                    },
                  ),
                  ListTile(
                    title: Text(tr('从剪贴板导入')),
                    onTap: () async {
                      final data = await Clipboard.getData('text/plain');
                      final n = store.importRules(data?.text ?? '');
                      setState(
                        () => _note = n > 0
                            ? tr('已导入 {0} 条', [n])
                            : tr('剪贴板里没有可导入的规则'),
                      );
                    },
                  ),
                ],
              ),
              if (_note != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    _note!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _FoldHeader extends StatelessWidget {
  const _FoldHeader({
    required this.title,
    required this.expanded,
    required this.onTap,
  });

  final String title;
  final bool expanded;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surfaceContainer,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: .35)),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        title: Text(title),
        trailing: Icon(
          expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
        ),
        onTap: onTap,
      ),
    );
  }
}
