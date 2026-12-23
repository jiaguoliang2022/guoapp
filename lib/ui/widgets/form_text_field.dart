import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../native_text_input.dart';
import '../app_scope.dart';
import 'group_card.dart';
import 'letter_keyboard.dart';
import 'scan_input_dialog.dart';

class FormTextField extends StatelessWidget {
  const FormTextField({
    super.key,
    required this.controller,
    required this.decoration,
    this.focusNode,
    this.obscure = false,
    this.url = false,
    this.ascii = false,
    this.autoScheme = true,
    this.multiline = false,
    this.enabled = true,
    this.readOnly = false,
    this.autofocus = false,
    this.maxLength,
    this.onSubmitted,
    this.onChanged,
    this.scanStore,
    this.scanTitle,
    this.scanHint,
    this.scanPlaceholder,
    this.scanValidate,
    this.scanInvalidMessage,
  });
  final TextEditingController controller;
  final InputDecoration decoration;
  final FocusNode? focusNode;
  final bool obscure;
  final bool url;

  /// 纯 ASCII 字段（账号/配对码/API key）：TV 直接走内置键盘，
  /// 不依赖系统输入法。中文类字段不设，走系统输入法优先、
  /// 无输入法时内置键盘兜底（中文不能靠字母键盘打）。
  final bool ascii;

  /// TV 键盘确定时自动补协议（缺 https:// 补齐、粘贴清洗）；
  /// 手动局域网地址（IP:端口）关掉，补协议反而解析不了。
  final bool autoScheme;
  final bool multiline;
  final bool enabled;

  /// 只读（忙碌提交中）：保持可聚焦不掉焦，只拦编辑；
  /// enabled:false 会把正聚焦的输入框焦点收走掉回 scope。
  final bool readOnly;
  final bool autofocus;
  final int? maxLength;
  final ValueChanged<String>? onSubmitted;
  final ValueChanged<String>? onChanged;

  /// TV 长地址扫码首选（309）：url 字段传了 [scanStore] 后，
  /// 输入框手动输入（物理键盘/粘贴）+扫码钮手机扫码
  /// 载入，不走遥控逐格键盘（309 定版）；手机提交回填走原确定
  /// 逻辑（补协议+onChanged+onSubmitted），取消不改原内容。
  /// 不传 = 原键盘直达（扫码推送页自身/账号类等不递归）。
  final LocalStore? scanStore;
  final String? scanTitle;
  final String? scanHint;
  final String? scanPlaceholder;

  /// 手机提交校验（收到的是补协议/清洗后的文本）；不传只
  /// 要求非空。校验不过手机页报错可改了重试，会话保留。
  final bool Function(String text)? scanValidate;
  final String? scanInvalidMessage;

  bool get scanFirst => url && scanStore != null;

  /// 调用方只给 label/hint 时补玻璃输入框样式（填充/描边/圆角 16）；
  /// 调用方已写 border/filled 的保持原样。
  InputDecoration _styled(BuildContext context) {
    if (decoration.border != null || decoration.filled != null) {
      return decoration;
    }
    final theme = glassOverlayTheme(context).inputDecorationTheme;
    return decoration.copyWith(
      filled: theme.filled,
      fillColor: theme.fillColor,
      hintStyle: decoration.hintStyle ?? theme.hintStyle,
      labelStyle: decoration.labelStyle ?? theme.labelStyle,
      floatingLabelStyle:
          decoration.floatingLabelStyle ?? theme.floatingLabelStyle,
      helperStyle: decoration.helperStyle ?? theme.helperStyle,
      contentPadding: decoration.contentPadding ?? theme.contentPadding,
      border: theme.border,
      enabledBorder: theme.enabledBorder,
      focusedBorder: theme.focusedBorder,
      disabledBorder: theme.disabledBorder,
    );
  }

  @override
  Widget build(BuildContext context) =>
      AppScope.of(context).television &&
          defaultTargetPlatform == TargetPlatform.android
      ? _TelevisionTextField(field: this)
      : TextField(
          controller: controller,
          focusNode: focusNode,
          enabled: enabled,
          readOnly: readOnly,
          autofocus: autofocus,
          obscureText: obscure,
          minLines: !obscure && multiline ? 2 : 1,
          maxLines: !obscure && multiline ? 4 : 1,
          keyboardType: !obscure && multiline
              ? TextInputType.multiline
              : url
              ? TextInputType.url
              : null,
          enableSuggestions: !obscure && !url && !multiline,
          autocorrect: !obscure && !url && !multiline,
          inputFormatters: [
            if (maxLength != null) LengthLimitingTextInputFormatter(maxLength),
          ],
          onSubmitted: onSubmitted,
          onChanged: onChanged,
          decoration: _styled(context).copyWith(
            // PC/手机长地址字段给可见粘贴钮（309 Jordan 报
            // PC 没地方粘）：Ctrl+V/右键原生可用，但无可见
            // 入口用户找不到；点钮读剪贴板清洗后填入。
            suffixIcon:
                url && enabled && !readOnly && decoration.suffixIcon == null
                ? IconButton(
                    tooltip: tr('粘贴'),
                    icon: const Icon(Icons.content_paste_rounded, size: 20),
                    onPressed: () async {
                      final data = await Clipboard.getData(
                        Clipboard.kTextPlain,
                      );
                      final raw = data?.text ?? '';
                      final text = multiline
                          ? raw.trim()
                          : cleanPastedText(raw);
                      if (text.isEmpty) return;
                      controller.value = TextEditingValue(
                        text: text,
                        selection: TextSelection.collapsed(offset: text.length),
                      );
                      onChanged?.call(text);
                      focusNode?.requestFocus();
                    },
                  )
                : decoration.suffixIcon,
            // 紧凑后缀不撑高字段（弹窗 1px 溢出实测）。
            suffixIconConstraints: const BoxConstraints(
              minWidth: 36,
              minHeight: 36,
            ),
          ),
        );
}

class _TelevisionTextField extends StatefulWidget {
  const _TelevisionTextField({required this.field});
  final FormTextField field;

  @override
  State<_TelevisionTextField> createState() => _TelevisionTextFieldState();
}

class _TelevisionTextFieldState extends State<_TelevisionTextField> {
  /// 与 NativeTextInput 同一条通道：预检 IME 可用性、拦截
  /// 原生侧的 unavailable 回调（NativeTextInput 只认
  /// changed/done）。通道名与消息格式须与 native_text_input
  /// 及 TextInputBridge 保持一致。
  static const _channel = MethodChannel('duanju/text_input');

  final _focus = FocusNode();
  var _editing = false;
  var _opening = false;

  FormTextField get _field => widget.field;
  FocusNode get _focusNode => _field.focusNode ?? _focus;

  @override
  void didUpdateWidget(_TelevisionTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_editing && (!_field.enabled || _field.readOnly)) {
      // stop 会清掉回调、onDone 不再回来，编辑态必须自己复位，
      // 否则光标假装还在编辑、再点也进不去。
      _editing = false;
      NativeTextInput.stop();
    }
  }

  @override
  void dispose() {
    if (_editing) NativeTextInput.stop();
    _focus.dispose();
    super.dispose();
  }

  void _changed(String text) {
    if (!mounted) return;
    _field.controller.text = text;
    _field.onChanged?.call(text);
  }

  void _restoreFocus({bool force = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_field.enabled) return;
      final primary = FocusManager.instance.primaryFocus;
      // 焦点已被别处接走（如提交后跳下一字段/跳转）不抢；
      // 键盘关闭后焦点悬空（在已销毁的键上）才还回输入框。
      final dangling =
          primary == null ||
          primary is FocusScopeNode ||
          primary.context == null;
      if (dangling || primary == _focusNode) {
        _focusNode.requestFocus();
      }
    });
  }

  void _done(String text, bool submit) {
    if (!mounted) return;
    setState(() => _editing = false);
    _field.controller.text = text;
    _field.onChanged?.call(text);
    if (submit) _field.onSubmitted?.call(text);
    _restoreFocus();
  }

  /// 扫码捕获（309）：开扫码弹窗，
  /// 手机提交只捕获文本不直接改字段，成功返回原文、
  /// 取消返回 null。
  /// 校验看补协议/清洗后的文本，手机粘 example.com/…
  /// 也能过；不过会话保留，手机改了可重试。
  Future<String?> _scanCapture() async {
    String? captured;
    await showScanInputDialog(
      context,
      store: _field.scanStore!,
      title: _field.scanTitle ?? _field.decoration.labelText ?? tr('发送地址到糖果'),
      hint: _field.scanHint ?? tr('粘贴地址，点发送后电视自动填入。仅填入信任的地址。'),
      placeholder:
          _field.scanPlaceholder ?? _field.decoration.hintText ?? 'https://…',
      validate: (text) {
        final normalized = _normalized(text);
        if (normalized.isEmpty) return false;
        return _field.scanValidate?.call(normalized) ?? true;
      },
      invalidMessage: _field.scanInvalidMessage ?? tr('地址不对，请检查后重新发送'),
      onSubmit: (text) async {
        captured = text;
        return tr('已填入电视');
      },
    );
    return captured;
  }

  String _normalized(String text) => _field.autoScheme
      ? normalizeTvUrlInput(text, multiline: _field.multiline)
      : cleanPastedText(text, multiline: _field.multiline);

  /// TV 长地址扫码载入（309 定版）：点扫码钮出弹窗，手机
  /// 提交回填走原确定逻辑自动载入，取消/返回不改原内容、
  /// 还焦输入框；失败在手机页改了重试、过期刷新二维码。
  /// 手动输入走输入框本身（物理键盘/粘贴+回车载入）。
  Future<void> _scan() async {
    final scanned = await _scanCapture();
    if (!mounted) return;
    if (scanned == null) {
      _restoreFocus(force: true);
      return;
    }
    final result = _normalized(scanned);
    _field.controller.text = result;
    _field.onChanged?.call(result);
    _field.onSubmitted?.call(result);
    _restoreFocus(force: true);
  }

  Future<void> _edit() async {
    if (_editing || _opening || !_field.enabled || _field.readOnly) return;
    if (_field.scanFirst) return; // 手动输入框自身处理，不进逐格键盘。

    // 地址/密码/账号类：TV 统一走内置遥控键盘，不探系统
    // 输入法——盒子没装输入法或输入法不认遥控时也不困住。
    if (_field.url || _field.obscure || _field.ascii) {
      await _fallback();
      return;
    }
    _opening = true;
    var available = false;
    try {
      available =
          await _channel
              .invokeMethod<bool>('available')
              .timeout(const Duration(seconds: 2)) ??
          false;
    } catch (_) {
      // 通道异常/旧桥接：按无 IME 走兜底，不能困焦点。
      available = false;
    }
    if (!mounted) {
      _opening = false;
      return;
    }
    if (!available) {
      await _fallback();
      _opening = false;
      return;
    }
    _opening = false;
    _startNative();
  }

  void _startNative() {
    setState(() => _editing = true);
    NativeTextInput.start(
      _field.controller.text,
      search: false,
      password: _field.obscure,
      url: _field.url,
      multiline: !_field.obscure && _field.multiline,
      maxLength: _field.maxLength,
      onChanged: _changed,
      onDone: _done,
    );
    // NativeTextInput.start 已同步装好它自己的 handler；
    // 这里换成能认 unavailable 的版本，changed/done 语义不变。
    // 有 IME 但弹不出来时原生侧发 unavailable，改走字母键盘，
    // 焦点不留在看不见的隐藏输入框上。
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'changed' when call.arguments is String:
          _changed(call.arguments as String);
        case 'done' when call.arguments is Map:
          _channel.setMethodCallHandler(null);
          final arguments = call.arguments as Map;
          _done(
            arguments['text'] is String ? arguments['text'] as String : '',
            arguments['submit'] == true,
          );
        case 'unavailable':
          _channel.setMethodCallHandler(null);
          if (!mounted) return;
          setState(() => _editing = false);
          await _fallback();
      }
    });
  }

  /// 内置遥控键盘（letter_keyboard 统一组件）：输入实时回写
  /// （搜索即时过滤与原生键盘一致），取消/返回还原原文，
  /// 确定才提交；地址确定时自动补协议并清洗粘贴。
  Future<void> _fallback() async {
    if (!mounted) return;
    final original = _field.controller.text;
    final result = await showTvTextKeyboard(
      context,
      initial: original,
      title: _field.decoration.labelText,
      hint: _field.decoration.hintText,
      note: _field.url || _field.obscure || _field.ascii
          ? null
          : tr('本机没有可用的输入法，已切换到字母键盘'),
      obscure: _field.obscure,
      url: _field.url,
      autoScheme: _field.autoScheme,
      multiline: !_field.obscure && _field.multiline,
      maxLength: _field.maxLength,
      onChanged: _changed,
    );
    if (!mounted) return;
    if (result == null) {
      _field.controller.text = original;
      _field.onChanged?.call(original);
    } else {
      _field.controller.text = result;
      _field.onChanged?.call(result);
      _field.onSubmitted?.call(result);
    }
    _restoreFocus(force: true);
  }

  /// TV 长地址手动+扫码（309 定版）：真输入框物理键盘直输/
  /// Ctrl+V 粘贴、回车补协议自动载入，右侧扫码钮手机扫码
  /// 载入；不弹遥控逐格键盘。遥控方向键在输入框与扫码钮
  /// 间按焦点序移动，OK 点扫码钮开弹窗。
  Widget _manualWithScan(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Expanded(
        child: TextField(
          controller: _field.controller,
          focusNode: _focusNode,
          enabled: _field.enabled,
          readOnly: _field.readOnly,
          autofocus: _field.autofocus,
          minLines: _field.multiline ? 2 : 1,
          maxLines: _field.multiline ? 4 : 1,
          keyboardType: _field.multiline
              ? TextInputType.multiline
              : TextInputType.url,
          enableSuggestions: false,
          autocorrect: false,
          inputFormatters: [
            if (_field.maxLength != null)
              LengthLimitingTextInputFormatter(_field.maxLength),
          ],
          onChanged: _field.onChanged,
          onSubmitted: (value) {
            final result = _normalized(value);
            _field.controller.text = result;
            _field.onChanged?.call(result);
            _field.onSubmitted?.call(result);
          },
          decoration: _field
              ._styled(context)
              .copyWith(
                suffixIcon: _field.decoration.suffixIcon,
                suffixIconConstraints: const BoxConstraints(
                  minWidth: 36,
                  minHeight: 36,
                ),
              ),
        ),
      ),
      const SizedBox(width: 8),
      IconButton.outlined(
        tooltip: tr('扫码输入'),
        icon: const Icon(Icons.qr_code_2_rounded, size: 20),
        onPressed: _field.enabled && !_field.readOnly
            ? () => unawaited(_scan())
            : null,
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => _field.scanFirst
      ? _manualWithScan(context)
      : ListenableBuilder(
          listenable: Listenable.merge([_field.controller, _focusNode]),
          builder: (context, _) {
            final text = _field.controller.text;
            return InkWell(
              focusNode: _focusNode,
              autofocus: _field.autofocus,
              canRequestFocus: _field.enabled,
              focusColor: Colors.transparent,
              borderRadius: BorderRadius.circular(16),
              onTap: _field.enabled ? () => unawaited(_edit()) : null,
              // readOnly 时 onTap 仍非空保焦，_edit 内拦编辑。
              child: InputDecorator(
                decoration: _field
                    ._styled(context)
                    .copyWith(
                      enabled: _field.enabled,
                      // 长地址字段带二维码角标（手动输入+扫码）。
                      suffixIcon:
                          _field.scanFirst &&
                              _field.decoration.suffixIcon == null
                          ? const Icon(Icons.qr_code_2_rounded, size: 20)
                          : _field.decoration.suffixIcon,
                      suffixIconConstraints: const BoxConstraints(
                        minWidth: 36,
                        minHeight: 36,
                      ),
                    ),
                isFocused: _focusNode.hasFocus,
                isEmpty: text.isEmpty,
                child: Text.rich(
                  TextSpan(
                    // 长地址显示尾部：省略号截头看不见刚输入的尾巴。
                    text: _field.obscure
                        ? '•' * text.length
                        : !_field.multiline && text.length > 42
                        ? '…${text.substring(text.length - 41)}'
                        : text,
                    children: [
                      if (_editing)
                        WidgetSpan(
                          alignment: PlaceholderAlignment.middle,
                          child: Container(
                            width: 2,
                            height: 18,
                            margin: const EdgeInsets.only(left: 1),
                            color: Theme.of(context).colorScheme.onSurface,
                          ),
                        ),
                    ],
                  ),
                  maxLines: !_field.obscure && _field.multiline ? 4 : 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ),
            );
          },
        );
}
