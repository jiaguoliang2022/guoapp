import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../source_modules.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import 'module_install.dart';

/// 导入 FongMi/TVBox 配置：粘贴配置地址或 JSON，勾选 JS 爬虫站点安装。
/// Java（csp_*）/Python 爬虫与 CMS 直连置灰标注暂不支持。
Future<String?> showCatvodImportDialog(
  BuildContext context,
  AppRepository repository,
  LocalStore store,
) {
  return showDialog<String>(
    context: context,
    builder: (_) => _CatvodImportDialog(repository: repository, store: store),
  );
}

class _CatvodImportDialog extends StatefulWidget {
  const _CatvodImportDialog({required this.repository, required this.store});

  final AppRepository repository;
  final LocalStore store;

  @override
  State<_CatvodImportDialog> createState() => _CatvodImportDialogState();
}

class _CatvodImportDialogState extends State<_CatvodImportDialog> {
  final _controller = TextEditingController();
  List<CatvodSite>? _sites;
  final _selected = <String>{};
  var _busy = false;
  var _error = '';

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final input = _controller.text.trim();
    if (input.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final isUrl = input.startsWith('http://') || input.startsWith('https://');
      final sites = await widget.repository.catvodSites(
        url: isUrl ? input : '',
        text: isUrl ? '' : input,
      );
      if (!mounted) return;
      setState(() {
        _sites = sites;
        _selected
          ..clear()
          ..addAll([
            for (final site in sites)
              if (site.supported) site.key,
          ]);
      });
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _install() async {
    final sites = [
      for (final site in _sites ?? const <CatvodSite>[])
        if (site.supported && _selected.contains(site.key)) site,
    ];
    if (sites.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    var succeeded = 0;
    final failures = <String>[];
    for (final site in sites) {
      try {
        final module = await widget.repository.prepareCatvod(site);
        await applyModuleInstall(widget.repository, widget.store, module);
        succeeded++;
      } catch (failure) {
        failures.add('${site.name}：$failure');
      }
    }
    if (!mounted) return;
    final message = [
      tr('已安装 {0} 个爬虫站源', [succeeded]),
      if (succeeded > 0) tr('回首页点站源名即可切换'),
      if (failures.isNotEmpty)
        tr('{0} 个失败：{1}', [failures.length, failures.join(tr('；'))]),
    ].join(tr('，'));
    Navigator.pop(context, message);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sites = _sites;
    return AlertDialog(
      title: Text(tr('导入爬虫配置')),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 12,
            children: [
              Text(
                tr(
                  '粘贴 FongMi / TVBox 配置地址或配置 JSON，只安装其中的 JS 爬虫站点。爬虫可访问任意公网网站，请只导入你信任的配置；内容源由你自行导入，应用不内置第三方站点。',
                ),
              ),
              FormTextField(
                controller: _controller,
                autofocus: true,
                multiline: true,
                decoration: InputDecoration(
                  hintText: tr('https://…/config.json 或粘贴 JSON'),
                ),
              ),
              if (_error.isNotEmpty)
                Text(_error, style: TextStyle(color: theme.colorScheme.error)),
              if (sites != null) ...[
                Text(
                  tr('共 {0} 个站点，可安装 {1} 个', [
                    sites.length,
                    sites.where((site) => site.supported).length,
                  ]),
                  style: theme.textTheme.labelLarge,
                ),
                for (final site in sites)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(site.name),
                    subtitle: Text(
                      site.supported ? site.api : site.reason,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    value: site.supported && _selected.contains(site.key),
                    onChanged: site.supported && !_busy
                        ? (checked) => setState(() {
                            if (checked == true) {
                              _selected.add(site.key);
                            } else {
                              _selected.remove(site.key);
                            }
                          })
                        : null,
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: Text(tr('取消')),
          ),
        ),
        if (sites == null)
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: _busy ? null : _load,
              child: Text(_busy ? tr('读取中…') : tr('读取配置')),
            ),
          )
        else
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: _busy || _selected.isEmpty ? null : _install,
              child: Text(
                _busy ? tr('安装中…') : tr('安装所选 {0} 个', [_selected.length]),
              ),
            ),
          ),
      ],
    );
  }
}
