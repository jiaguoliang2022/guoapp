import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../sync/migration.dart';
import '../../sync/record_merge.dart';
import '../../sync/sync_service.dart';
import '../../sync/webdav_client.dart';
import '../app_scope.dart';
import '../modules/module_install.dart' show offerRestoredModules;
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import '../widgets/scan_input_dialog.dart';
import '../../remote/remote_protocol.dart' show isValidConfigPushUrl;
import 'settings_rows.dart';

typedef SyncOpenSubpage = void Function(String title, WidgetBuilder body);

String _syncScopeNote() => tr(
  '同步与备份包含追剧、观看记录、收藏、听歌记录、设置、站源开关和已安装模块清单；'
  '不含视频文件、影视配置地址、py/js 脚本、mihomo 订阅，'
  'WebDAV 密码只存系统凭据库，不进备份和日志。'
  '备份与同步数据未加密，含观看与搜索历史，请妥善保管、只同步到可信的 WebDAV。',
);

String _formatTime(DateTime time) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}';
}

void _snack(BuildContext context, String message) {
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }
}

Future<bool> _confirm(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
}) async {
  final accepted = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: [
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('取消')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ),
      ],
    ),
  );
  return accepted ?? false;
}

/// 接收方式确认：默认合并（只合管理员历史/收藏，本机
/// 用户与设置保留），整包覆盖是显式选项。取消返回 null。
Future<RecordImportMode?> _confirmImportMode(
  BuildContext context, {
  required String title,
  required String message,
}) => showDialog<RecordImportMode>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(title),
    content: Text(message),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context, RecordImportMode.overwrite),
          child: Text(tr('整包覆盖')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context, RecordImportMode.merge),
          child: Text(tr('合并接收')),
        ),
      ),
    ],
  ),
);

/// 设置「数据中心」分组里的云同步与换机迁移卡片。
/// 手机触摸 / PC 鼠标 / TV 遥控共用 SettingsTile 焦点体系。
class SyncSettingsCard extends StatefulWidget {
  const SyncSettingsCard({
    super.key,
    required this.store,
    required this.open,
    this.service,
  });

  final LocalStore store;
  final SyncOpenSubpage open;

  /// 测试注入；生产不传走单例。
  final SyncService? service;

  @override
  State<SyncSettingsCard> createState() => _SyncSettingsCardState();
}

class _SyncSettingsCardState extends State<SyncSettingsCard> {
  /// 异步行消失还焦锚点（310）：configured 行整批消失
  /// （清配置）落 WebDAV 行，冲突/补装行消失落换机迁移
  /// 行；正聚焦行被拆时焦点不悬空等自救乱送。
  final _webdavFocus = FocusNode(debugLabel: 'sync-webdav-focus');
  final _migrationFocus = FocusNode(debugLabel: 'sync-migration-focus');
  Set<String>? _prevRowKeys;

  @override
  void dispose() {
    _webdavFocus.dispose();
    _migrationFocus.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // 启动自动拉取恢复的模块清单：壳层启动提示可能已错过，
    // 进到备份设置时补一次安装询问。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.store.hasRestoredModules) {
        unawaited(offerRestoredModules(context, widget.store));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final open = widget.open;
    final service = widget.service ?? SyncService.instance;
    final admin = store.profile.admin && !store.locked;
    return ListenableBuilder(
      // store 一并监听：待补装清单变化时补装入口即时显隐。
      listenable: Listenable.merge([service, store]),
      builder: (context, _) {
        final lastSync = service.lastSyncAt;
        // 异步行消失还焦（310）：与下方条件行同口径登记
        // 当前行集，行集缩小且焦点已悬空时落锚点行；
        // 焦点在真实节点上 refocusIfLost 不抢。
        final rowKeys = <String>{
          if (service.configured) ...[
            'sync-auto',
            'sync-now',
            'sync-force-upload',
            if (service.remoteCorrupt) 'sync-remote-corrupt',
            'sync-force-download',
            if (service.hasPendingConflict) 'sync-conflict',
          ],
          if (store.hasRestoredModules) 'sync-restored-modules',
        };
        final disappeared = _prevRowKeys?.difference(rowKeys) ?? const {};
        if (disappeared.isNotEmpty) {
          const configuredRows = {
            'sync-auto',
            'sync-now',
            'sync-force-upload',
            'sync-remote-corrupt',
            'sync-force-download',
          };
          refocusIfLost(
            disappeared.any(configuredRows.contains)
                ? _webdavFocus
                : _migrationFocus,
          );
        }
        _prevRowKeys = rowKeys;
        // 全卡稳定 ValueKey：remoteCorrupt/冲突/补装入口异步
        // 插入时，其后 tile 的元素与焦点节点按 key 对位，
        // 不按位置复用变身成新入口（TV 焦点停在原项上）。
        return SettingsCard(
          children: [
            SettingsTile(
              key: const ValueKey('sync-webdav'),
              focusNode: _webdavFocus,
              title: tr('WebDAV 云同步'),
              subtitle: !admin
                  ? tr('需要管理员')
                  : service.configured
                  ? [
                      service.status,
                      if (lastSync != null)
                        tr('上次同步 {0}', [_formatTime(lastSync)]),
                    ].join(' · ')
                  : tr('未配置：填坚果云等 WebDAV 地址后自动同步'),
              icon: Icons.cloud_sync_rounded,
              // 同步进行中不进配置页改地址/清配置，免得在途
              // 同步的基准回写到新配置上。
              enabled: admin,
              busy: service.busy,
              onTap: () =>
                  open(tr('WebDAV 云同步'), (_) => WebDavConfigView(store: store)),
            ),
            if (service.busy)
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: LinearProgressIndicator(
                  key: ValueKey('webdav-sync-progress'),
                  semanticsLabel: '同步中',
                ),
              ),
            if (service.configured) ...[
              SwitchTile(
                key: const ValueKey('sync-auto'),
                title: tr('自动同步'),
                subtitle: tr('启动时拉取云端，退出或切后台时上传；失败不阻塞使用'),
                icon: Icons.sync_rounded,
                value: service.autoSync,
                onChanged: admin
                    ? (value) => unawaited(service.setAutoSync(value))
                    : null,
              ),
              SettingsTile(
                key: const ValueKey('sync-now'),
                title: tr('立即同步'),
                subtitle: service.busy ? tr('同步中') : service.status,
                icon: Icons.cloud_upload_rounded,
                enabled: admin,
                busy: service.busy,
                onTap: () async {
                  final outcome = await service.syncNow();
                  if (!context.mounted) return;
                  if (outcome == SyncOutcome.downloaded ||
                      outcome == SyncOutcome.merged) {
                    unawaited(offerRestoredModules(context, store));
                  }
                  _snack(context, service.status);
                },
              ),
              SettingsTile(
                key: const ValueKey('sync-force-upload'),
                title: tr('强制上传覆盖云端'),
                subtitle: tr('以本机记录为准覆盖云端，云端较新的记录会被替换'),
                icon: Icons.upload_rounded,
                enabled: admin,
                busy: service.busy,
                onTap: () async {
                  final accepted = await _confirm(
                    context,
                    title: tr('强制上传覆盖云端？'),
                    message: tr('云端现有记录将被本机记录替换，其他设备下次同步会拉取本机这份。'),
                    action: tr('覆盖上传'),
                  );
                  if (!accepted || !context.mounted) return;
                  await service.forceUpload();
                  if (context.mounted) _snack(context, service.status);
                },
              ),
              // 与上方「强制上传覆盖云端」同为 forceUpload：
              // 平时只留一个，云端真损坏时才露出这个带损坏
              // 说明的入口，消除重复控件。
              if (service.remoteCorrupt)
                SettingsTile(
                  key: const ValueKey('sync-remote-corrupt'),
                  title: tr('云端文件损坏时覆盖上传'),
                  subtitle: tr('云端同步文件已损坏：用本机记录覆盖它，不读取云端文件'),
                  icon: Icons.cloud_off_rounded,
                  enabled: admin,
                  busy: service.busy,
                  onTap: () async {
                    final accepted = await _confirm(
                      context,
                      title: tr('覆盖云端损坏文件？'),
                      message: tr(
                        '不读取云端文件，直接用本机记录覆盖。云端原文件（哪怕还能在其他设备恢复）会被替换，请确认本机记录是你要保留的。',
                      ),
                      action: tr('覆盖上传'),
                    );
                    if (!accepted || !context.mounted) return;
                    await service.forceUpload();
                    if (context.mounted) _snack(context, service.status);
                  },
                ),
              SettingsTile(
                key: const ValueKey('sync-force-download'),
                title: tr('强制下载覆盖本机'),
                subtitle: tr('以云端记录为准替换本机，失败自动回滚到本机原记录'),
                icon: Icons.download_rounded,
                enabled: admin,
                busy: service.busy,
                onTap: () async {
                  final accepted = await _confirm(
                    context,
                    title: tr('强制下载覆盖本机？'),
                    message: tr(
                      '本机追剧、记录、收藏和设置将被云端记录替换；已下载视频保留，恢复失败自动回滚。'
                      '若云端记录设了管理员密码，恢复后用那个密码登录。',
                    ),
                    action: tr('覆盖恢复'),
                  );
                  if (!accepted || !context.mounted) return;
                  final outcome = await service.forceDownload();
                  if (!context.mounted) return;
                  if (outcome == SyncOutcome.downloaded) {
                    unawaited(offerRestoredModules(context, store));
                  }
                  _snack(context, service.status);
                },
              ),
              if (service.hasPendingConflict) ...[
                SettingsTile(
                  key: const ValueKey('sync-conflict'),
                  title: tr('处理同步冲突'),
                  subtitle: tr('本机与云端（{0}）都改过，已保留本机记录', [
                    service.pendingConflict?.deviceName ?? '',
                  ]),
                  icon: Icons.warning_amber_rounded,
                  enabled: admin,
                  busy: service.busy,
                  onTap: () async {
                    final useRemote = await showDialog<bool>(
                      context: context,
                      builder: (context) => AlertDialog(
                        title: Text(tr('处理同步冲突')),
                        content: Text(
                          tr(
                            '本机与云端都改过记录。选云端将替换本机（失败自动回滚）；'
                            '选本机将上传覆盖云端。另一份会被替换，请确认保留哪份。',
                          ),
                        ),
                        actions: [
                          FocusRing(
                            radius: 20,
                            child: FilledButton(
                              autofocus: true,
                              onPressed: () => Navigator.pop(context),
                              child: Text(tr('稍后再说')),
                            ),
                          ),
                          FocusRing(
                            radius: 20,
                            child: TextButton(
                              onPressed: () => Navigator.pop(context, false),
                              child: Text(tr('保留本机并上传')),
                            ),
                          ),
                          FocusRing(
                            radius: 20,
                            child: TextButton(
                              style: TextButton.styleFrom(
                                foregroundColor: Theme.of(
                                  context,
                                ).colorScheme.error,
                              ),
                              onPressed: () => Navigator.pop(context, true),
                              child: Text(tr('用云端覆盖本机')),
                            ),
                          ),
                        ],
                      ),
                    );
                    if (useRemote == null || !context.mounted) return;
                    final outcome = await service.resolveConflict(
                      useRemote: useRemote,
                    );
                    if (!context.mounted) return;
                    if (outcome == SyncOutcome.downloaded ||
                        outcome == SyncOutcome.merged) {
                      unawaited(offerRestoredModules(context, store));
                    }
                    _snack(context, service.status);
                  },
                ),
              ],
            ],
            if (store.hasRestoredModules)
              SettingsTile(
                key: const ValueKey('sync-restored-modules'),
                title: tr('补装备份里的模块'),
                subtitle: tr('还有 {0} 个模块未安装（取消/失败/不在仓库的都在这里）', [
                  store.restoredModules.length,
                ]),
                icon: Icons.extension_rounded,
                enabled: admin,
                onTap: () => unawaited(
                  offerRestoredModules(context, store, force: true),
                ),
              ),
            SettingsTile(
              key: const ValueKey('sync-migration'),
              focusNode: _migrationFocus,
              title: tr('换机迁移'),
              subtitle: tr('同 Wi-Fi 下 6 位配对码把记录传到新设备'),
              icon: Icons.swap_horiz_rounded,
              enabled: admin,
              onTap: () => open(tr('换机迁移'), (_) => MigrationView(store: store)),
            ),
            Padding(
              key: const ValueKey('sync-scope-note'),
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
              child: Text(
                _syncScopeNote(),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
        );
      },
    );
  }
}

/// WebDAV 配置表单：地址/账号/密码，保存即测连接。
class WebDavConfigView extends StatefulWidget {
  const WebDavConfigView({super.key, required this.store});

  final LocalStore store;

  @override
  State<WebDavConfigView> createState() => _WebDavConfigViewState();
}

class _WebDavConfigViewState extends State<WebDavConfigView>
    with SettingsUnsavedGuardMixin<WebDavConfigView> {
  // 未保存判据按已保存配置比对：切组/关子页前设置页据此
  // 拦截确认，保存成功后自动变干净不再误拦。
  @override
  bool get hasUnsavedText =>
      _url.text.trim() != SyncService.instance.url ||
      _username.text.trim() != SyncService.instance.username ||
      _password.text.isNotEmpty;

  final _url = TextEditingController(text: SyncService.instance.url);
  final _username = TextEditingController(text: SyncService.instance.username);
  final _password = TextEditingController();
  var _busy = false;
  String? _error;
  // 清除配置后清除钮消失（configured 变假），焦点落保存钮
  // 不掉 scope（296 P1 删项还焦）。
  final _saveFocus = FocusNode(debugLabel: 'webdav-save');

  @override
  void initState() {
    super.initState();
    // 地址/账号变化时刷新明文 http 提醒与重填密码提示。
    for (final controller in [_url, _username]) {
      controller.addListener(() {
        if (mounted) setState(() {});
      });
    }
    // 同步进行中禁用保存/清除（与服务层 busy 守卫一致）。
    SyncService.instance.addListener(_onServiceChanged);
  }

  void _onServiceChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    SyncService.instance.removeListener(_onServiceChanged);
    _saveFocus.dispose();
    _url.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await SyncService.instance.saveConfig(
        url: _url.text,
        username: _username.text,
        password: _password.text,
      );
      _password.clear();
      if (mounted) _snack(context, tr('WebDAV 连接正常，已保存'));
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final service = SyncService.instance;
    final insecure = () {
      try {
        return WebDavSyncTransport.isInsecureRemote(
          WebDavSyncTransport.resolveFileUri(_url.text),
        );
      } catch (_) {
        return false;
      }
    }();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (AppScope.of(context).television) ...[
          Align(
            alignment: Alignment.centerLeft,
            child: ScanInputButton(
              store: widget.store,
              filled: true,
              title: tr('发送 WebDAV 地址到糖果'),
              hint: tr('粘贴 WebDAV 地址，点发送后填入电视，再填账号密码保存。'),
              placeholder: 'https://dav.jianguoyun.com/dav/',
              validate: isValidConfigPushUrl,
              invalidMessage: tr('地址不对，填 http 或 https 开头的地址'),
              onSubmit: (text) async {
                _url.text = text;
                return tr('已填入电视，请填账号密码后保存');
              },
            ),
          ),
          const SizedBox(height: 12),
        ],
        FormTextField(
          controller: _url,
          url: true,
          autofocus: true,
          // 309 TV 手动输入+扫码钮载入，不走逐格键盘。
          scanStore: widget.store,
          scanTitle: tr('发送 WebDAV 地址到糖果'),
          scanHint: tr('粘贴 WebDAV 地址，点发送后填入电视，再填账号密码保存。'),
          scanPlaceholder: 'https://dav.jianguoyun.com/dav/',
          scanValidate: isValidConfigPushUrl,
          scanInvalidMessage: tr('地址不对，填 http 或 https 开头的地址'),
          decoration: InputDecoration(
            labelText: tr('WebDAV 地址'),
            hintText: 'https://dav.jianguoyun.com/dav/',
            helperText: tr('填目录即可，同步文件会自动放在目录下；也可填完整的 .json 文件地址'),
          ),
        ),
        const SizedBox(height: 16),
        FormTextField(
          controller: _username,
          ascii: true,
          decoration: InputDecoration(labelText: tr('账号')),
        ),
        const SizedBox(height: 16),
        FormTextField(
          controller: _password,
          obscure: true,
          decoration: InputDecoration(
            labelText: tr('密码'),
            helperText: !service.configured
                ? tr('坚果云请用应用密码，不要用登录密码')
                : _url.text.trim() != service.url ||
                      _username.text.trim() != service.username
                ? tr('地址或账号已变更，请重新填写密码（不会拿旧密码试新服务器）')
                : tr('已保存密码，留空表示不修改；坚果云请用应用密码'),
          ),
        ),
        if (insecure) ...[
          const SizedBox(height: 12),
          Text(
            tr('提醒：这是明文 http 地址且不在局域网，密码会明文传输，建议改用 https。'),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
        const SizedBox(height: 20),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            BusyButton(
              focusNode: _saveFocus,
              busy: _busy || service.busy,
              onPressed: _save,
              child: Text(_busy ? tr('测试连接中') : tr('保存并测试连接')),
            ),
            if (service.configured)
              BusyButton(
                filled: false,
                busy: _busy || service.busy,
                onPressed: () async {
                  final accepted = await _confirm(
                    context,
                    title: tr('清除 WebDAV 配置？'),
                    message: tr('只清本机保存的地址、账号和密码，云端同步文件保留。'),
                    action: tr('清除'),
                  );
                  if (!accepted || !mounted) return;
                  await service.clearConfig();
                  _url.clear();
                  _username.clear();
                  _password.clear();
                  if (mounted) setState(() {});
                  refocusIfLost(_saveFocus);
                },
                child: Text(tr('清除配置')),
              ),
          ],
        ),
        const SizedBox(height: 20),
        Text(_syncScopeNote(), style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }
}

/// 换机迁移页：发送（显示配对码）/ 接收（发现+输码拉取）。
class MigrationView extends StatefulWidget {
  const MigrationView({super.key, required this.store});

  final LocalStore store;

  @override
  State<MigrationView> createState() => _MigrationViewState();
}

class _MigrationViewState extends State<MigrationView>
    with SettingsUnsavedGuardMixin<MigrationView> {
  // 配对码/手动地址填了一半切走就没了，同样拦截确认；
  // 接收成功后清空（见 _receive），不再误拦。
  @override
  bool get hasUnsavedText =>
      _pin.text.isNotEmpty || _manualAddress.text.isNotEmpty;

  MigrationSender? _sender;
  List<MigrationDevice> _devices = const [];
  MigrationDevice? _selected;
  final _pin = TextEditingController();
  final _manualAddress = TextEditingController();
  var _busy = false;
  String? _message;
  // 停止发送后停止钮消失，焦点落发送行不掉 scope。
  final _sendFocus = FocusNode(debugLabel: 'migration-send');

  /// 重新发现后设备行整批替换：正聚焦设备行被拆时落
  /// 「从旧设备接收」行，不悬空（310）。
  final _receiveFocus = FocusNode(debugLabel: 'migration-receive');

  @override
  void dispose() {
    _sender?.dispose();
    _sendFocus.dispose();
    _receiveFocus.dispose();
    _pin.dispose();
    _manualAddress.dispose();
    super.dispose();
  }

  Future<List<String>> _moduleIds() async {
    try {
      final repository = AppScope.of(context).repository;
      return [for (final module in await repository.modules()) module.id];
    } catch (error) {
      // 明确报错不静默空清单：空清单会让新设备以为没模块要装。
      throw StateError(tr('无法读取已安装模块清单，已停止迁移：{0}', [error]));
    }
  }

  Future<void> _startSending() async {
    final store = widget.store;
    try {
      // 先确认模块清单可读，读不到当场报错，不等新设备
      // 输完配对码才失败、更不发空清单。
      await _moduleIds();
    } catch (failure) {
      setState(() => _message = '$failure');
      return;
    }
    if (!mounted) return;
    final host = Platform.localHostname.trim();
    final sender = MigrationSender(
      deviceName: host.isEmpty ? tr('糖果设备') : host,
      payloadProvider: () async =>
          store.exportBackup(modules: await _moduleIds()),
    );
    setState(() {
      _sender = sender;
      _busy = true;
      _message = null;
    });
    try {
      await sender.start();
    } catch (failure) {
      _message = tr('开启迁移失败：{0}', [failure]);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _discover() async {
    setState(() {
      _busy = true;
      _message = tr('正在发现同 Wi-Fi 的设备');
    });
    final devices = await MigrationReceiver.discover();
    if (!mounted) return;
    setState(() {
      _devices = devices;
      _busy = false;
      _message = devices.isEmpty
          ? tr('没发现设备：确认旧设备已开启迁移且在同一 Wi-Fi，也可手动填地址')
          : null;
    });
    refocusIfLost(_receiveFocus);
  }

  Future<void> _receive() async {
    final device =
        _selected ?? MigrationReceiver.parseAddress(_manualAddress.text);
    if (device == null) {
      setState(() => _message = tr('先选择设备，或填写旧设备显示的局域网地址'));
      return;
    }
    if (_pin.text.trim().length != 6) {
      setState(() => _message = tr('请输入旧设备上的 6 位配对码'));
      return;
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    final receiver = MigrationReceiver(device);
    // 默认合并，整包覆盖显式选；确认时定下，载荷到达后照此导入。
    var mode = RecordImportMode.merge;
    try {
      // 确认前置：先拿摘要弹确认，选合并/覆盖后发送端
      // 才发载荷；取消时发送端换新配对码、不会误报完成。
      final envelope = await receiver.fetch(
        _pin.text,
        confirm: (summary) async {
          if (!mounted) return false;
          final chosen = await _confirmImportMode(
            context,
            title: tr('接收迁移数据？'),
            message: tr(
              '来自 {0}（{1}），包含 {2} 个用户、{3} 个模块清单。'
              '「合并接收」（默认）：只把旧设备管理员的观看记录与收藏按剧合并到本机'
              '（同剧取较新记录、收藏取并集、已删的不带回），'
              '本机用户、设置、听歌和其他用户记录保留，管理员密码不变。'
              '「整包覆盖」：替换本机追剧、记录、收藏、听歌记录、设置和站源开关，'
              '若旧设备设了管理员密码，恢复后用那个密码登录。'
              '已下载视频保留，本机显示形态不变，失败自动回滚，'
              '完成后可选择安装缺少的模块。'
              '迁移数据未加密，含观看与搜索历史，请确认是自己的设备。',
              [
                summary.deviceName,
                _formatTime(
                  DateTime.fromMillisecondsSinceEpoch(summary.updatedAt),
                ),
                summary.profiles,
                summary.modules,
              ],
            ),
          );
          if (chosen == null) return false;
          mode = chosen;
          return true;
        },
      );
      if (!mounted) return;
      widget.store.validateBackup(envelope.payload);
      await widget.store.importBackup(
        envelope.payload,
        preserveDisplayMode: true,
        mode: mode,
      );
      if (!mounted) return;
      _pin.clear();
      _manualAddress.clear();
      _message = mode == RecordImportMode.merge
          ? tr('迁移完成，记录已合并')
          : tr('迁移完成，记录已恢复');
      unawaited(offerRestoredModules(context, widget.store));
    } catch (failure) {
      if (mounted) setState(() => _message = '$failure');
    } finally {
      receiver.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sender = _sender;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          tr('旧设备选「发送」，新设备选「接收」，两台连同一 Wi-Fi。'),
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        const SizedBox(height: 16),
        SettingsCard(
          children: [
            SettingsTile(
              focusNode: _sendFocus,
              title: tr('发送到新设备'),
              subtitle: sender == null || !sender.running
                  ? sender?.sent == true
                        ? tr('已发送到新设备')
                        : tr('在本机显示 6 位配对码，等待新设备拉取')
                  : sender.awaitingConfirmation
                  ? tr('新设备已配对，等待对方确认接收')
                  : sender.receiverCancelled
                  ? tr('对方已取消接收，已生成新配对码，等待重新接收')
                  : tr('等待新设备输入配对码，10 分钟内有效'),
              icon: Icons.upload_rounded,
              busy: _busy,
              // 发送中 onTap 不变 null：正聚焦 tile 被禁用会
              // 掉焦；运行中点按无动作，停止走下方按钮。
              onTap: () {
                if (!(sender != null && sender.running)) {
                  unawaited(_startSending());
                }
              },
            ),
            if (sender != null)
              ListenableBuilder(
                listenable: sender,
                builder: (context, _) => Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (sender.running) ...[
                        if (sender.awaitingConfirmation)
                          Text(tr('新设备已配对，等待对方确认接收；对方取消会生成新配对码'))
                        else ...[
                          Text(
                            sender.pin,
                            style: Theme.of(context).textTheme.displayMedium
                                ?.copyWith(letterSpacing: 8),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            tr('在新设备「换机迁移 → 接收」里选这台设备并输入配对码。地址：{0}', [
                              sender.endpoints.join('、'),
                            ]),
                          ),
                        ],
                        const SizedBox(height: 12),
                        FocusRing(
                          radius: 20,
                          child: TextButton(
                            onPressed: () async {
                              await sender.stop();
                              if (mounted) refocusIfLost(_sendFocus);
                            },
                            child: Text(tr('停止发送')),
                          ),
                        ),
                      ] else
                        Text(
                          sender.sent ? tr('已发送到新设备，对方恢复后即完成') : tr('发送已停止'),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 16),
        SettingsCard(
          children: [
            SettingsTile(
              focusNode: _receiveFocus,
              title: tr('从旧设备接收'),
              subtitle: tr('发现同 Wi-Fi 的旧设备，输入配对码拉取'),
              icon: Icons.download_rounded,
              busy: _busy,
              onTap: () => unawaited(_discover()),
            ),
            for (final device in _devices)
              SettingsTile(
                key: ValueKey('migration-device-${device.address}'),
                title: device.name,
                subtitle: device.address,
                icon: Icons.devices_rounded,
                trailing: _selected == device
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () => setState(() => _selected = device),
              ),
          ],
        ),
        const SizedBox(height: 16),
        FormTextField(
          controller: _manualAddress,
          url: true,
          // IP:端口原样解析，补 https:// 反而连不上。
          autoScheme: false,
          // 309 长地址扫码首选：手机粘 IP:端口发送填入。
          scanStore: widget.store,
          scanTitle: tr('发送接收设备地址到糖果'),
          scanHint: tr('粘贴接收设备的 IP:端口地址，点发送后填入电视。'),
          scanPlaceholder: '192.168.1.8:48768',
          scanValidate: (text) =>
              RegExp(r'^[A-Za-z0-9.-]+:\d+(/.*)?$').hasMatch(text),
          scanInvalidMessage: tr('地址不对，填 IP:端口，如 192.168.1.8:48768'),
          decoration: InputDecoration(
            labelText: tr('手动地址（发现不到时填）'),
            hintText: '192.168.1.8:48768',
          ),
        ),
        const SizedBox(height: 16),
        FormTextField(
          controller: _pin,
          ascii: true,
          maxLength: 6,
          decoration: InputDecoration(labelText: tr('6 位配对码')),
        ),
        const SizedBox(height: 20),
        BusyButton(
          busy: _busy,
          onPressed: () => unawaited(_receive()),
          child: Text(_busy ? tr('处理中') : tr('接收并恢复')),
        ),
        if (_message != null) ...[const SizedBox(height: 16), Text(_message!)],
        const SizedBox(height: 20),
        Text(_syncScopeNote(), style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }
}
