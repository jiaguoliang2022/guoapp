import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../catalog_sort.dart';
import '../theme/app_skin.dart';
import '../v3/v3_tokens.dart';
import 'explicit_zone_focus.dart';
import 'focus_ring.dart';
import 'group_card.dart';
import 'motion/motion_widgets.dart';

typedef TitleMatches = Future<List<String>> Function(String query);

Future<String?> showLetterKeyboard(
  BuildContext context, {
  required String text,
  TitleMatches? matches,
}) => showDialog<String>(
  context: context,
  builder: (_) => _LetterKeyboard(text: text, matches: matches),
);

const _rows = ['ABCDEF', 'GHIJKL', 'MNOPQR', 'STUVWX', 'YZ1234', '567890'];

/// 字母键盘显式键位表：6 行 × 6 列字母数字（0-35）+ 底行
/// 退格/清空/确定（36-38，各占两列）。返回目标下标；
/// -1 = 右边缘出口（进右侧结果/联想区），-2 = 左边缘出口，
/// null = 该方向停住。搜索页内嵌面板与弹窗共用同一张表，
/// 不靠几何猜相邻键。
int? letterKeyboardTarget(int index, TraversalDirection direction) {
  if (index < 36) {
    final row = index ~/ 6;
    final column = index % 6;
    return switch (direction) {
      TraversalDirection.left => column > 0 ? index - 1 : -2,
      TraversalDirection.right => column < 5 ? index + 1 : -1,
      TraversalDirection.up => row > 0 ? index - 6 : null,
      TraversalDirection.down => row < 5 ? index + 6 : 36 + column ~/ 2,
    };
  }
  final slot = index - 36;
  return switch (direction) {
    TraversalDirection.left => slot > 0 ? index - 1 : -2,
    TraversalDirection.right => slot < 2 ? index + 1 : -1,
    TraversalDirection.up => 30 + slot * 2,
    TraversalDirection.down => null,
  };
}

/// 字母键盘面板（TV 搜索页左栏内嵌，与弹窗同一套键位）：
/// 遥控方向键在键间移动、确认键输入；退格/清空/确定在底行。
/// FongMi TV 搜索同布局：左键盘、右结果，输入即联想。
class LetterKeyboardPanel extends StatelessWidget {
  const LetterKeyboardPanel({
    super.key,
    required this.text,
    required this.onChanged,
    required this.onSubmit,
    this.autofocus = false,
    this.focusNodes,
  });
  final String text;
  final ValueChanged<String> onChanged;
  final ValueChanged<String> onSubmit;
  final bool autofocus;

  /// 段表登记节点（39 个，与键位表下标一一对应）；
  /// 不传走按钮自带节点。
  final List<FocusNode>? focusNodes;

  @override
  Widget build(BuildContext context) => Column(
    spacing: 8,
    children: [
      for (final (row, keys) in _rows.indexed)
        Expanded(
          child: Row(
            spacing: 8,
            children: [
              for (final (column, key) in keys.split('').indexed)
                Expanded(
                  child: _Key(
                    focusNode: focusNodes?[row * 6 + column],
                    autofocus: autofocus && row == 0 && column == 0,
                    onPressed: () => onChanged(text + key),
                    child: Text(
                      key,
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      Expanded(
        child: Row(
          spacing: 8,
          children: [
            Expanded(
              child: _Key(
                focusNode: focusNodes?[36],
                onPressed: () => onChanged(
                  text.isEmpty ? text : text.substring(0, text.length - 1),
                ),
                child: const Icon(Icons.backspace_outlined, size: 20),
              ),
            ),
            Expanded(
              child: _Key(
                focusNode: focusNodes?[37],
                onPressed: () => onChanged(''),
                child: Text(tr('清空')),
              ),
            ),
            Expanded(
              child: _Key(
                focusNode: focusNodes?[38],
                filled: true,
                onPressed: () => onSubmit(text.trim()),
                child: Text(tr('确定')),
              ),
            ),
          ],
        ),
      ),
    ],
  );
}

class _LetterKeyboard extends StatefulWidget {
  const _LetterKeyboard({required this.text, required this.matches});
  final String text;
  final TitleMatches? matches;

  @override
  State<_LetterKeyboard> createState() => _LetterKeyboardState();
}

class _LetterKeyboardState extends State<_LetterKeyboard> {
  late String _text = widget.text;
  List<String> _matches = const [];
  Timer? _debounce;
  int _generation = 0;

  /// 弹窗显式段表：左键盘（键位表）↔ 右联想列表。
  /// 键盘右边缘进首个联想，联想左键回离开键盘的那一格
  /// （记忆），上下逐条，边缘停住；初始落 A 键。
  final _pool = FocusNodePool();
  int _lastKeyIndex = 5;

  KeyEventResult _onRemoteKey(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    // 物理键盘直输（309 同类）：字母数字直接进拼音串、
    // 退格删字；方向键+OK/空格六键语义不变（空格仍是 OK）。
    if (event.logicalKey == LogicalKeyboardKey.backspace ||
        event.logicalKey == LogicalKeyboardKey.delete) {
      if (_text.isNotEmpty) _edit(_text.substring(0, _text.length - 1));
      return KeyEventResult.handled;
    }
    final physical = tvPhysicalKeyText(event);
    if (physical != null && RegExp(r'^[A-Za-z0-9]$').hasMatch(physical)) {
      _edit(_text + physical.toUpperCase());
      return KeyEventResult.handled;
    }
    final direction = arrowDirectionOf(event);
    if (direction == null) return KeyEventResult.ignored;
    final current = zoneCurrentNode((node) => _pool.keyOf(node) != null);
    if (current == null) return KeyEventResult.ignored;
    final parts = _pool.keyOf(current)!.split('|');
    final index = int.tryParse(parts.last) ?? 0;
    void go(String key) => zoneFocus(_pool.node(key));
    if (parts[1] == 'key') {
      final target = letterKeyboardTarget(index, direction);
      if (target != null && target >= 0) {
        _lastKeyIndex = target;
        go('dlg|key|$target');
      } else if (target == -1 && _matches.isNotEmpty) {
        _lastKeyIndex = index;
        go('dlg|match|0');
      }
    } else {
      if (direction == TraversalDirection.left) {
        go('dlg|key|$_lastKeyIndex');
      } else if (direction == TraversalDirection.up && index > 0) {
        go('dlg|match|${index - 1}');
      } else if (direction == TraversalDirection.down &&
          index + 1 < _matches.length) {
        go('dlg|match|${index + 1}');
      }
    }
    return KeyEventResult.handled;
  }

  @override
  void initState() {
    super.initState();
    _match();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _generation++;
    _pool.dispose();
    super.dispose();
  }

  void _edit(String text) {
    setState(() => _text = text);
    _match();
  }

  void _match() {
    _debounce?.cancel();
    final generation = ++_generation;
    final query = _text.trim();
    final matches = widget.matches;
    if (matches == null || query.isEmpty) {
      setState(() => _matches = const []);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      try {
        final items = await matches(query);
        if (mounted && generation == _generation) {
          setState(() => _matches = items);
        }
      } catch (_) {}
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Dialog(
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, event) => _onRemoteKey(event),
        child: SizedBox(
          width: 720,
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                Container(
                  height: 48,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  alignment: Alignment.centerLeft,
                  decoration: BoxDecoration(
                    color: glassDarkOf(context)
                        ? V3.glassCard
                        : colors.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: Text(
                    _text.isEmpty ? tr('输入剧名拼音首字母，例如 BDZC') : _text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: _text.isEmpty ? colors.onSurfaceVariant : null,
                      letterSpacing: _text.isEmpty ? null : 2,
                    ),
                  ),
                ),
                SizedBox(
                  height: 328,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 20,
                    children: [
                      SizedBox(width: 360, child: _keyboard()),
                      Expanded(child: _results(theme)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _keyboard() => LetterKeyboardPanel(
    text: _text,
    autofocus: true,
    focusNodes: [for (var i = 0; i < 39; i++) _pool.node('dlg|key|$i')],
    onChanged: _edit,
    onSubmit: (text) => Navigator.pop(context, text),
  );

  Widget _results(ThemeData theme) => FadeSwitcher(
    child: SizedBox.expand(
      key: ValueKey(_matches.isEmpty),
      child: _resultList(theme),
    ),
  );

  Widget _resultList(ThemeData theme) {
    if (_matches.isEmpty) {
      return Center(
        child: Text(
          _text.trim().isEmpty
              ? tr('用左侧键盘输入')
              : tr('按「确定」搜索「{0}」', [_text.trim()]),
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      );
    }
    return ListView(
      children: [
        for (final (index, item) in _matches.indexed)
          FocusRing(
            radius: 12,
            child: ListTile(
              focusNode: _pool.node('dlg|match|$index'),
              leading: const Icon(Icons.search_rounded),
              title: _highlightedTitle(context, item, _text),
              onTap: () => Navigator.pop(context, item),
            ),
          ),
      ],
    );
  }
}

Widget _highlightedTitle(BuildContext context, String item, String query) {
  final ranges = suggestionHighlightRanges(item, query);
  if (ranges.isEmpty) {
    return Text(item, maxLines: 1, overflow: TextOverflow.ellipsis);
  }
  final style = TextStyle(
    color: Theme.of(context).colorScheme.primary,
    fontWeight: FontWeight.w800,
  );
  final spans = <TextSpan>[];
  var cursor = 0;
  for (final (start, end) in ranges) {
    if (start > cursor) {
      spans.add(TextSpan(text: item.substring(cursor, start)));
    }
    spans.add(TextSpan(text: item.substring(start, end), style: style));
    cursor = end;
  }
  if (cursor < item.length) spans.add(TextSpan(text: item.substring(cursor)));
  return Text.rich(
    TextSpan(children: spans),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
  );
}

class _Key extends StatelessWidget {
  const _Key({
    required this.onPressed,
    required this.child,
    this.autofocus = false,
    this.filled = false,
    this.focusNode,
  });
  final VoidCallback onPressed;
  final Widget child;
  final bool autofocus;
  final bool filled;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final skin = appSkinOf(context);
    final dark = glassDarkOf(context);
    final style = FilledButton.styleFrom(
      // 确定键 = 白胶囊黑字；字母键 = 玻璃底。每个键都接真实输入动作。
      backgroundColor: filled
          ? (dark ? V3.pillWhite : skin.primaryText.withValues(alpha: 0.84))
          : (dark ? V3.glassCard : skin.chipFill.withValues(alpha: 0.62)),
      foregroundColor: filled
          ? (dark ? V3.onPillWhite : skin.background)
          : (dark ? V3.textPrimary : skin.primaryText),
      side: BorderSide(color: dark ? V3.glassCardBorder : skin.border),
      padding: EdgeInsets.zero,
      minimumSize: Size.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    );
    return FocusRing(
      radius: 14,
      child: SizedBox.expand(
        child: filled
            ? FilledButton(
                autofocus: autofocus,
                focusNode: focusNode,
                style: style,
                onPressed: onPressed,
                child: child,
              )
            : FilledButton.tonal(
                autofocus: autofocus,
                focusNode: focusNode,
                style: style,
                onPressed: onPressed,
                child: child,
              ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// TV 统一文本键盘（302 E 路）：所有 TV 表单共用这一套，不造第二套。
// 地址/密码/账号类字段直接走它，不依赖系统输入法；中文类字段
// 先走系统输入法、无输入法时也落到这里兜底。六键逐格可达
// （显式键位表，不靠几何猜），首焦/还焦、长地址横滚看尾、
// 符号齐全（含 URL 符号与全部 ASCII 标点，密码可用）。
// ---------------------------------------------------------------------------

/// 粘贴清洗：去零宽字符、首尾空白与包裹引号/尖括号；
/// 单行再去掉内部空白（地址从聊天/网页复制常带换行空格）。
/// 多行（JSON/YAML/脚本）只清首尾，不动内部。
String cleanPastedText(String input, {bool multiline = false}) {
  var text = input.replaceAll(RegExp(r'[\u200B-\u200D\uFEFF]'), '').trim();
  const pairs = {'"': '"', "'": "'", '“': '”', '‘': '’', '<': '>'};
  while (text.length >= 2 &&
      pairs[text[0]] != null &&
      text.endsWith(pairs[text[0]]!)) {
    text = text.substring(1, text.length - 1).trim();
  }
  if (!multiline) text = text.replaceAll(RegExp(r'\s+'), '');
  return text;
}

/// 地址自动补全/转换（TV 键盘确定时执行，结果回填输入框可见）：
/// 缺协议的域名补 https://，局域网 IP/localhost/无点主机名带
/// 端口补 http://，粘贴先清洗；相对路径（config.json、
/// py/config.json、./、../、绝对路径）与粘贴 JSON 原样保留，
/// 不把本地路径误补成网址；已有协议（含 socks5）只统一小写。
String normalizeTvUrlInput(String input, {bool multiline = false}) {
  final trimmed = input.trim();
  if (multiline && (trimmed.startsWith('{') || trimmed.startsWith('['))) {
    return trimmed;
  }
  var text = cleanPastedText(input);
  if (text.isEmpty) return '';
  final scheme = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*):(.*)$').firstMatch(text);
  if (scheme != null) {
    final name = scheme.group(1)!.toLowerCase();
    final rest = scheme.group(2)!;
    if (rest.startsWith('//')) return '$name:$rest';
    if (const {'http', 'https', 'socks5', 'socks', 'ftp'}.contains(name) &&
        rest.isNotEmpty &&
        !RegExp(r'^\d').hasMatch(rest)) {
      // https:/example.com、https:example.com 这类少写斜杠的补齐。
      return '$name://${rest.replaceFirst(RegExp(r'^/+'), '')}';
    }
    // host:port 形态（192.168.1.8:48768、nas:48768）落到下面补 http。
    if (!RegExp(r'^\d+([/?#]|$)').hasMatch(rest)) return text;
  }
  if (text.startsWith('//')) return 'https:$text';
  if (text.startsWith('/') || text.startsWith('./') || text.startsWith('../')) {
    return text;
  }
  final firstSegment = text.split(RegExp(r'[/?#]')).first;
  final host = firstSegment.split('@').last.split(':').first.toLowerCase();
  final isIp = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host);
  if (isIp || host == 'localhost') return 'http://$text';
  if (!firstSegment.contains('.') && !firstSegment.contains(':')) {
    return text; // 相对名/关键词，不猜成网址。
  }
  if (RegExp(
        r'\.(json|py|js|zip|txt|ya?ml)$',
        caseSensitive: false,
      ).hasMatch(firstSegment) &&
      !firstSegment.contains(':') &&
      firstSegment.split('.').length <= 2 &&
      !text.contains('/')) {
    return text; // config.json 这类相对文件。
  }
  if (host.contains('.')) return 'https://$text';
  return 'http://$text'; // 无点主机名带端口（nas:48768）。
}

/// 物理键盘按键 → 直输字符（309）：优先事件自带 character
/// （含 Shift 符号/中文），缺失时按逻辑键映射字母数字与
/// 标点（含 Shift 变体）。空格/回车返回 null——模拟器与
/// 遥控口径空格、回车都等同 OK 激活聚焦键，不能被直输
/// 抢走；退格由调用方单独处理。
String? tvPhysicalKeyText(KeyEvent event, {bool? shift}) {
  final character = event.character;
  if (character != null && character.isNotEmpty) {
    final runes = character.runes.toList();
    if (runes.every((rune) => rune > 32 && rune != 127)) return character;
    return null;
  }
  final shifted = shift ?? HardwareKeyboard.instance.isShiftPressed;
  final key = event.logicalKey;
  final label = key.keyLabel;
  if (label.length == 1 && RegExp(r'^[A-Za-z]$').hasMatch(label)) {
    return shifted ? label.toUpperCase() : label.toLowerCase();
  }
  final plain = <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.digit0: '0',
    LogicalKeyboardKey.digit1: '1',
    LogicalKeyboardKey.digit2: '2',
    LogicalKeyboardKey.digit3: '3',
    LogicalKeyboardKey.digit4: '4',
    LogicalKeyboardKey.digit5: '5',
    LogicalKeyboardKey.digit6: '6',
    LogicalKeyboardKey.digit7: '7',
    LogicalKeyboardKey.digit8: '8',
    LogicalKeyboardKey.digit9: '9',
    LogicalKeyboardKey.numpad0: '0',
    LogicalKeyboardKey.numpad1: '1',
    LogicalKeyboardKey.numpad2: '2',
    LogicalKeyboardKey.numpad3: '3',
    LogicalKeyboardKey.numpad4: '4',
    LogicalKeyboardKey.numpad5: '5',
    LogicalKeyboardKey.numpad6: '6',
    LogicalKeyboardKey.numpad7: '7',
    LogicalKeyboardKey.numpad8: '8',
    LogicalKeyboardKey.numpad9: '9',
    LogicalKeyboardKey.period: '.',
    LogicalKeyboardKey.numpadDecimal: '.',
    LogicalKeyboardKey.comma: ',',
    LogicalKeyboardKey.slash: '/',
    LogicalKeyboardKey.numpadDivide: '/',
    LogicalKeyboardKey.backslash: r'\',
    LogicalKeyboardKey.minus: '-',
    LogicalKeyboardKey.numpadSubtract: '-',
    LogicalKeyboardKey.equal: '=',
    LogicalKeyboardKey.semicolon: ';',
    LogicalKeyboardKey.quote: "'",
    LogicalKeyboardKey.bracketLeft: '[',
    LogicalKeyboardKey.bracketRight: ']',
    LogicalKeyboardKey.backquote: '`',
    LogicalKeyboardKey.numpadMultiply: '*',
    LogicalKeyboardKey.numpadAdd: '+',
  };
  final shiftedMap = <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.digit0: ')',
    LogicalKeyboardKey.digit1: '!',
    LogicalKeyboardKey.digit2: '@',
    LogicalKeyboardKey.digit3: '#',
    LogicalKeyboardKey.digit4: r'$',
    LogicalKeyboardKey.digit5: '%',
    LogicalKeyboardKey.digit6: '^',
    LogicalKeyboardKey.digit7: '&',
    LogicalKeyboardKey.digit8: '*',
    LogicalKeyboardKey.digit9: '(',
    LogicalKeyboardKey.period: '>',
    LogicalKeyboardKey.comma: '<',
    LogicalKeyboardKey.slash: '?',
    LogicalKeyboardKey.backslash: '|',
    LogicalKeyboardKey.minus: '_',
    LogicalKeyboardKey.equal: '+',
    LogicalKeyboardKey.semicolon: ':',
    LogicalKeyboardKey.quote: '"',
    LogicalKeyboardKey.bracketLeft: '{',
    LogicalKeyboardKey.bracketRight: '}',
    LogicalKeyboardKey.backquote: '~',
  };
  return shifted ? (shiftedMap[key] ?? plain[key]) : plain[key];
}

/// 键盘键位表（标签即动作 id，测试与焦点表共用同一份）：
/// 数字/字母/两行符号/动作行。url 字段动作行带 https:// 与
/// .com 快捷键；多行字段带换行键；长地址字段带扫码输入键
/// （309：键盘里也能转扫码，取消回键盘已输入不丢）。
List<List<String>> tvTextKeyboardKeyLabels({
  bool url = false,
  bool multiline = false,
  bool scan = false,
}) => [
  '1234567890'.split(''),
  'qwertyuiop'.split(''),
  [...'asdfghjkl'.split(''), 'backspace'],
  ['shift', ...'zxcvbnm'.split(''), 'clear'],
  [':', '/', '.', '-', '_', '?', '&', '=', '%', '#', '@', '+'],
  ['!', r'$', '*', ',', ';', "'", '"', '(', ')', '[', ']', '{', '}'],
  ['<', '>', r'\', '|', '^', '`', '~'],
  [
    if (url) 'https://',
    if (url) '.com',
    'space',
    if (multiline) 'newline',
    'paste',
    if (scan) 'scan',
    'cancel',
    'confirm',
  ],
];

/// 显式键位表：左右行内逐格、上下同列（短行钳到行尾），
/// 边缘返回 null 停住，不靠几何最近邻、不跳出键盘。
(int, int)? tvTextKeyboardTarget(
  List<int> rowLengths,
  int row,
  int column,
  TraversalDirection direction,
) => switch (direction) {
  TraversalDirection.left => column > 0 ? (row, column - 1) : null,
  TraversalDirection.right =>
    column + 1 < rowLengths[row] ? (row, column + 1) : null,
  TraversalDirection.up =>
    row > 0 ? (row - 1, column.clamp(0, rowLengths[row - 1] - 1)) : null,
  TraversalDirection.down =>
    row + 1 < rowLengths.length
        ? (row + 1, column.clamp(0, rowLengths[row + 1] - 1))
        : null,
};

Future<String?> showTvTextKeyboard(
  BuildContext context, {
  required String initial,
  String? title,
  String? hint,
  String? note,
  bool obscure = false,
  bool url = false,
  bool autoScheme = true,
  bool multiline = false,
  int? maxLength,
  ValueChanged<String>? onChanged,

  /// 扫码输入（309）：动作行出现扫码键，点它以当前已输入
  /// 调用；返回手机提交的文本走原确定逻辑（补协议后
  /// 关闭），返回 null（取消/失败）回键盘已输入不丢。
  Future<String?> Function(String current)? onScan,
}) => showDialog<String>(
  context: context,
  builder: (_) => TvTextKeyboardDialog(
    initial: initial,
    title: title,
    hint: hint,
    note: note,
    obscure: obscure,
    url: url,
    autoScheme: autoScheme,
    multiline: multiline,
    maxLength: maxLength,
    onChanged: onChanged,
    onScan: onScan,
  ),
);

class TvTextKeyboardDialog extends StatefulWidget {
  const TvTextKeyboardDialog({
    super.key,
    required this.initial,
    this.title,
    this.hint,
    this.note,
    this.obscure = false,
    this.url = false,
    this.autoScheme = true,
    this.multiline = false,
    this.maxLength,
    this.onChanged,
    this.onScan,
  });
  final String initial;
  final String? title;
  final String? hint;
  final String? note;
  final bool obscure;
  final bool url;

  /// 确定时是否自动补协议；手动局域网地址（IP:端口）关掉，
  /// 补了 https:// 反而解析不了。
  final bool autoScheme;
  final bool multiline;
  final int? maxLength;
  final ValueChanged<String>? onChanged;
  final Future<String?> Function(String current)? onScan;

  @override
  State<TvTextKeyboardDialog> createState() => _TvTextKeyboardDialogState();
}

class _TvTextKeyboardDialogState extends State<TvTextKeyboardDialog> {
  late String _text = widget.initial;
  var _upper = false;
  final _scroll = ScrollController();
  late final _rows = tvTextKeyboardKeyLabels(
    url: widget.url,
    multiline: widget.multiline,
    scan: widget.onScan != null,
  );
  var _scanning = false;
  late final _nodes = [
    for (final row in _rows)
      [for (final label in row) FocusNode(debugLabel: 'tvkb-$label')],
  ];

  @override
  void initState() {
    super.initState();
    // 预填长地址打开即滚到尾，光标与尾部可见。
    _scrollToEnd();
  }

  @override
  void dispose() {
    _scroll.dispose();
    for (final row in _nodes) {
      for (final node in row) {
        node.dispose();
      }
    }
    super.dispose();
  }

  void _set(String next) {
    final maxLength = widget.maxLength;
    if (maxLength != null && next.length > maxLength) {
      next = next.substring(0, maxLength);
    }
    setState(() => _text = next);
    widget.onChanged?.call(next);
    _scrollToEnd();
  }

  /// 长地址横滚到尾：光标在末尾，必须看得见刚输入的字符。
  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  void _append(String value) => _set(_text + value);

  void _backspace() {
    if (_text.isEmpty) return;
    final runes = _text.runes.toList()..removeLast();
    _set(String.fromCharCodes(runes));
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final pasted = cleanPastedText(
      data?.text ?? '',
      multiline: widget.multiline && !widget.url,
    );
    if (pasted.isEmpty || !mounted) return;
    _set(_text.isEmpty ? pasted : _text + pasted);
  }

  String get _result => widget.url && widget.autoScheme
      ? normalizeTvUrlInput(_text, multiline: widget.multiline)
      : _text;

  /// 扫码键（309）：手机提交成功走原确定逻辑（_result
  /// 补协议/清洗后关闭）；取消/失败回键盘，焦点还回扫码
  /// 键，已输入一字不丢。
  Future<void> _scan() async {
    final onScan = widget.onScan;
    if (onScan == null || _scanning) return;
    _scanning = true;
    String? scanned;
    try {
      scanned = await onScan(_text);
    } catch (_) {
      scanned = null;
    }
    _scanning = false;
    if (!mounted) return;
    if (scanned != null) {
      _text = scanned;
      Navigator.pop(context, _result);
      return;
    }
    for (var row = 0; row < _rows.length; row++) {
      final column = _rows[row].indexOf('scan');
      if (column >= 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _nodes[row][column].requestFocus();
        });
      }
    }
  }

  void _press(String label) {
    switch (label) {
      case 'backspace':
        _backspace();
      case 'clear':
        _set('');
      case 'shift':
        setState(() => _upper = !_upper);
      case 'space':
        _append(' ');
      case 'newline':
        _append('\n');
      case 'paste':
        _paste();
      case 'scan':
        _scan();
      case 'cancel':
        Navigator.pop(context);
      case 'confirm':
        Navigator.pop(context, _result);
      default:
        _append(_upper && label.length == 1 ? label.toUpperCase() : label);
    }
  }

  KeyEventResult _onRemoteKey(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    // 物理键盘直输（309）：字母数字符号直接进输入区、退格
    // 删字、Ctrl/Cmd+V 粘贴；方向键+OK/空格六键闭环不变
    // （空格/回车仍激活聚焦键，见 tvPhysicalKeyText）。
    // 扫码弹窗开着时本弹窗在下层收不到键，不会串输。
    if (_scanning) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.backspace ||
        key == LogicalKeyboardKey.delete) {
      _backspace();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.tab) {
      // 焦点不许 Tab 跳出键盘。
      return KeyEventResult.handled;
    }
    final hardware = HardwareKeyboard.instance;
    if (key == LogicalKeyboardKey.keyV &&
        (hardware.isControlPressed || hardware.isMetaPressed)) {
      _paste();
      return KeyEventResult.handled;
    }
    if (!hardware.isControlPressed &&
        !hardware.isMetaPressed &&
        !hardware.isAltPressed) {
      final physical = tvPhysicalKeyText(event);
      if (physical != null) {
        _append(physical);
        return KeyEventResult.handled;
      }
    }
    final direction = arrowDirectionOf(event);
    if (direction == null) return KeyEventResult.ignored;
    for (var row = 0; row < _nodes.length; row++) {
      final column = _nodes[row].indexWhere((node) => node.hasFocus);
      if (column < 0) continue;
      final target = tvTextKeyboardTarget(
        [for (final keys in _rows) keys.length],
        row,
        column,
        direction,
      );
      if (target != null) _nodes[target.$1][target.$2].requestFocus();
      // 边缘停住也 handled：焦点不许跳出键盘落到弹窗外。
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _labelText(String label) => switch (label) {
    'shift' => _upper ? 'a/A' : 'A/a',
    'clear' => tr('清空'),
    'space' => tr('空格'),
    'paste' => tr('粘贴'),
    'scan' => tr('扫码输入'),
    'cancel' => tr('取消'),
    'confirm' => tr('确定'),
    _ => _upper && label.length == 1 ? label.toUpperCase() : label,
  };

  int _flexOf(String label) => switch (label) {
    'https://' || 'space' || 'confirm' => 2,
    'shift' || 'clear' => 2,
    _ => 1,
  };

  Widget _key(int row, int column) {
    final label = _rows[row][column];
    // 首焦：空地址先落 https:// 快捷键，其余落左上第一键。
    final autofocus = widget.url && widget.initial.isEmpty
        ? label == 'https://'
        : row == 0 && column == 0;
    return Expanded(
      flex: _flexOf(label),
      child: FocusRing(
        radius: 10,
        scale: 1,
        child: label == 'confirm'
            ? FilledButton(
                autofocus: autofocus,
                focusNode: _nodes[row][column],
                style: FilledButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(0, 40),
                ),
                onPressed: () => _press(label),
                child: Text(_labelText(label)),
              )
            : OutlinedButton(
                autofocus: autofocus,
                focusNode: _nodes[row][column],
                style: OutlinedButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(0, 40),
                ),
                onPressed: () => _press(label),
                child: switch (label) {
                  'backspace' => const Icon(Icons.backspace_outlined, size: 19),
                  'newline' => const Icon(
                    Icons.keyboard_return_rounded,
                    size: 19,
                  ),
                  _ => Text(
                    _labelText(label),
                    maxLines: 1,
                    style: const TextStyle(fontSize: 15),
                  ),
                },
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shown = widget.obscure ? '•' * _text.length : _text;
    final preview = widget.url && widget.autoScheme ? _result : '';
    final note =
        widget.note ??
        (widget.url
            ? tr(
                widget.onScan != null
                    ? '长地址点「扫码输入」用手机发送最省事；也可键盘/物理键盘输入，缺 https:// 会自动补；取消不改原内容'
                    : '缺 https:// 会自动补，粘贴会自动清理空格；取消不改原内容',
              )
            : widget.obscure
            ? tr('内容以圆点显示；取消不改原内容')
            : tr('取消不改原内容'));
    return Dialog(
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, event) => _onRemoteKey(event),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 7,
                children: [
                  if (widget.title != null)
                    Text(
                      widget.title!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                  Text(
                    note,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  Container(
                    constraints: const BoxConstraints(minHeight: 48),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    alignment: Alignment.centerLeft,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: _text.isEmpty
                        ? Text(
                            widget.hint ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyLarge?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          )
                        : SingleChildScrollView(
                            controller: _scroll,
                            scrollDirection: Axis.horizontal,
                            child: Text.rich(
                              TextSpan(
                                text: shown,
                                children: const [
                                  WidgetSpan(
                                    alignment: PlaceholderAlignment.middle,
                                    child: _TvKeyboardCursor(),
                                  ),
                                ],
                              ),
                              maxLines: widget.multiline ? 3 : 1,
                              style: theme.textTheme.bodyLarge,
                            ),
                          ),
                  ),
                  if (preview.isNotEmpty && preview != _text.trim())
                    Text(
                      tr('确定后：{0}', [preview]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  for (var row = 0; row < _rows.length; row++)
                    Row(
                      spacing: 6,
                      children: [
                        for (
                          var column = 0;
                          column < _rows[row].length;
                          column++
                        )
                          _key(row, column),
                      ],
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TvKeyboardCursor extends StatelessWidget {
  const _TvKeyboardCursor();

  @override
  Widget build(BuildContext context) => Container(
    width: 2,
    height: 18,
    margin: const EdgeInsets.only(left: 1),
    color: Theme.of(context).colorScheme.onSurface,
  );
}
