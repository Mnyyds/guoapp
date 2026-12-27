import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../channels/tg_store.dart';
import '../shell/app_shell.dart';
import '../widgets/app_switch.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import 'tdlib_chat_page.dart';

class TdlibLoginPage extends StatefulWidget {
  const TdlibLoginPage({super.key, required this.store});
  final TgStore store;

  @override
  State<TdlibLoginPage> createState() => _TdlibLoginPageState();
}

class _TdlibLoginPageState extends State<TdlibLoginPage> {
  final _apiId = TextEditingController();
  final _apiHash = TextEditingController();
  final _phone = TextEditingController();
  final _code = TextEditingController();
  final _password = TextEditingController();
  String? _note;
  bool _busy = false;
  Timer? _poll;
  DateTime? _startingSince;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    try {
      await widget.store.tdlib.refresh();
      _apiId.text = widget.store.tdlib.status.apiId;
      if (widget.store.tdlib.status.hasLocalSession &&
          widget.store.tdlib.status.state == 'idle') {
        await widget.store.tdlib.start();
      } else if (widget.store.tdlib.status.ready) {
        await widget.store.tdlib.loadChats();
      }
    } catch (e) {
      _note = '$e';
    }
    if (mounted) setState(() {});
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final status = widget.store.tdlib.status;
      if (!status.starting) {
        _startingSince = null;
        return;
      }
      _startingSince ??= DateTime.now();
      unawaited(widget.store.tdlib.refresh());
      if (DateTime.now().difference(_startingSince!) >=
          const Duration(seconds: 10)) {
        final detail = status.connection.isEmpty
            ? status.label
            : status.connection;
        setState(() {
          _note = '10 秒内没有收到 TDLib 登录状态：$detail';
        });
      }
    });
  }

  @override
  void dispose() {
    _apiId.dispose();
    _apiHash.dispose();
    _phone.dispose();
    _code.dispose();
    _password.dispose();
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      await action();
    } catch (e) {
      _note = '$e';
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final td = widget.store.tdlib;
    return Scaffold(
      appBar: AppBar(
        title: Text(tr('TDLib 登录')),
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      ),
      body: ListenableBuilder(
        listenable: td,
        builder: (context, _) {
          final s = td.status;
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              GroupCard(
                children: [
                  ListTile(
                    title: Text(s.label.isEmpty ? tr('未启动') : s.label),
                    subtitle: s.connection.isEmpty ? null : Text(s.connection),
                    trailing: _busy || s.starting
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : null,
                  ),
                  if (s.error.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                      child: Text(s.error),
                    ),
                  if (!s.available)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(
                        tr(
                          '当前安装包未链接 TDLib 原生库。公开频道网页预览不受影响；私有频道、受限频道直读和机器人 /start 需要包含 TDLib 的构建。',
                        ),
                      ),
                    ),
                  if (s.state == 'failed' && s.hasLocalSession)
                    SettingsTile(
                      title: tr('重置本地会话'),
                      subtitle: tr('只删本机 TDLib 数据库，需重新登录'),
                      onTap: () => _run(td.resetLocalSession),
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
                          tr('API 凭据'),
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const SizedBox(height: 8),
                        FormTextField(
                          controller: _apiId,
                          decoration: InputDecoration(
                            hintText: tr('api_id（数字）'),
                          ),
                        ),
                        const SizedBox(height: 8),
                        FormTextField(
                          controller: _apiHash,
                          obscure: true,
                          decoration: InputDecoration(
                            hintText: s.hasCredentials
                                ? tr('api_hash（32 位十六进制，重填后保存）')
                                : tr('api_hash（32 位十六进制）'),
                          ),
                        ),
                        const SizedBox(height: 8),
                        FilledButton(
                          onPressed: () => _run(() async {
                            await td.saveCredentials(
                              _apiId.text,
                              _apiHash.text,
                            );
                            _note = tr('已保存到本机');
                            if (!td.status.ready && td.status.hasCredentials) {
                              await td.start();
                            }
                          }),
                          child: Text(tr('仅保存到本机')),
                        ),
                        Text(
                          tr(
                            '前往 my.telegram.org → API development tools 使用你自己的账号申请。应用不内置任何人的 api_id / api_hash。',
                          ),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        if (!s.ready && s.hasCredentials)
                          TextButton(
                            onPressed: () => _run(() async {
                              await td.clearCredentials();
                              _apiId.clear();
                              _apiHash.clear();
                              _note = tr('已清除本机凭据');
                            }),
                            child: Text(tr('清除凭据')),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              if (s.available) ...[
                const SizedBox(height: 16),
                GroupCard(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: switch (s.state) {
                        'idle' ||
                        'needsCredentials' ||
                        'failed' ||
                        'closed' => FilledButton(
                          onPressed: _busy ? null : () => _run(td.start),
                          child: Text(tr('启动 TDLib')),
                        ),
                        'starting' => Text(
                          s.connection.isEmpty
                              ? tr('正在连接 Telegram 服务器…')
                              : s.connection,
                        ),
                        'waitPhone' => Column(
                          children: [
                            FormTextField(
                              controller: _phone,
                              decoration: InputDecoration(
                                hintText: tr('+86 手机号（含国际区号）'),
                              ),
                            ),
                            FilledButton(
                              onPressed: _busy
                                  ? null
                                  : () =>
                                        _run(() => td.submitPhone(_phone.text)),
                              child: Text(tr('发送验证码')),
                            ),
                          ],
                        ),
                        'waitCode' => Column(
                          children: [
                            FormTextField(
                              controller: _code,
                              decoration: InputDecoration(
                                hintText: s.codeHint.isEmpty
                                    ? tr('Telegram 验证码')
                                    : tr('Telegram 验证码（{0}）', [s.codeHint]),
                              ),
                            ),
                            FilledButton(
                              onPressed: _busy
                                  ? null
                                  : () => _run(() => td.submitCode(_code.text)),
                              child: Text(tr('提交验证码登录')),
                            ),
                          ],
                        ),
                        'waitPassword' => Column(
                          children: [
                            FormTextField(
                              controller: _password,
                              obscure: true,
                              decoration: InputDecoration(
                                hintText: s.passwordHint.isEmpty
                                    ? tr('两步验证密码')
                                    : tr('两步验证密码（提示：{0}）', [s.passwordHint]),
                              ),
                            ),
                            FilledButton(
                              onPressed: _busy
                                  ? null
                                  : () => _run(
                                      () => td.submitPassword(_password.text),
                                    ),
                              child: Text(tr('提交两步验证密码')),
                            ),
                          ],
                        ),
                        'ready' => Column(
                          children: [
                            SettingsTile(
                              title: tr('刷新已加入的频道 / 群'),
                              value: '${td.chats.length}',
                              onTap: () => _run(td.loadChats),
                            ),
                            for (final chat in td.chats)
                              ListTile(
                                leading: Icon(
                                  chat.isChannel
                                      ? Icons.campaign_outlined
                                      : Icons.groups_outlined,
                                ),
                                title: Text(
                                  chat.title.isEmpty
                                      ? tr('频道 {0}', [chat.id])
                                      : chat.title,
                                ),
                                trailing: chat.unread > 0
                                    ? Text('${chat.unread}')
                                    : null,
                                onTap: () => openPage<void>(
                                  context,
                                  (_) => TdlibChatPage(
                                    store: widget.store,
                                    chatId: chat.id,
                                    title: chat.title.isEmpty
                                        ? tr('频道')
                                        : chat.title,
                                  ),
                                ),
                              ),
                            SettingsTile(
                              title: tr('退出登录'),
                              onTap: () async {
                                final ok = await showDialog<bool>(
                                  context: context,
                                  builder: (context) => AlertDialog(
                                    title: Text(tr('退出 Telegram 登录？')),
                                    content: Text(
                                      tr(
                                        '会在 Telegram 端注销本设备，下次需要重新接收验证码。日常离开页面或关闭 App 无需退出。',
                                      ),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.pop(context, false),
                                        child: Text(tr('取消')),
                                      ),
                                      FilledButton(
                                        onPressed: () =>
                                            Navigator.pop(context, true),
                                        child: Text(tr('退出登录并删除本机会话')),
                                      ),
                                    ],
                                  ),
                                );
                                if (ok == true) await _run(td.logOut);
                              },
                            ),
                          ],
                        ),
                        _ => const SizedBox.shrink(),
                      },
                    ),
                  ],
                ),
                if (s.ready) ...[
                  const SizedBox(height: 16),
                  GroupCard(
                    children: [
                      ListTile(
                        title: Text(tr('显示敏感内容')),
                        subtitle: Text(
                          s.sensitiveCanChange
                              ? tr('允许读取受限频道消息')
                              : tr('当前账号仅支持在官方客户端修改'),
                        ),
                        trailing: AppSwitch(
                          value: s.sensitiveEnabled,
                          onChanged: (v) {
                            if (!s.sensitiveCanChange) {
                              setState(
                                () => _note = tr('Telegram 暂不允许此账号在第三方客户端修改该项'),
                              );
                              return;
                            }
                            _run(() => td.setSensitive(v));
                          },
                        ),
                      ),
                    ],
                  ),
                ],
              ],
              if (_note != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(_note!),
                ),
            ],
          );
        },
      ),
    );
  }
}
