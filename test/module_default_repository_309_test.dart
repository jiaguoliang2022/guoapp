import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/source_modules.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/modules/modules_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 309 路E 入口门控 TV 死路：变身后仓库地址原只有关于页
/// 「点击复制」→粘贴，TV 无粘贴。仓库与接口页签未载入
/// 时一键载入默认仓库；未变身仍无此页签（门控不变）。
class _IndexRepository extends FakeRepository {
  final requested = <String>[];

  @override
  Future<ModuleStore> moduleIndex({String url = ''}) async {
    requested.add(url);
    return const ModuleStore([]);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<LocalStore> pumpModules(
    WidgetTester tester,
    _IndexRepository repository,
    Map<String, Object> initial, {
    FormFactor formFactor = FormFactor.television,
  }) async {
    tester.view.physicalSize = formFactor == FormFactor.phone
        ? const Size(412, 915)
        : const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore(initial);
    await tester.pumpWidget(
      AppScope(
        repository: repository,
        formFactor: formFactor,
        child: MaterialApp(home: ModulesPage(store: store)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    return store;
  }

  testWidgets('变身未载入仓库：一键默认仓库可达，点官方直接载入', (tester) async {
    final repository = _IndexRepository();
    final store = await pumpModules(tester, repository, {'transformed': true});
    await tester.tap(find.text('仓库与接口').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('官方仓库'), findsOneWidget);
    expect(find.text('xg-modules 个人仓库'), findsOneWidget);
    expect(find.text('清除接口'), findsNothing, reason: '未载入无可清，不摆假钮');
    await tester.ensureVisible(find.text('官方仓库'));
    await tester.pump();
    await tester.tap(find.text('官方仓库'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));
    expect(repository.requested, contains(officialModuleIndexUrl));
    expect(
      store.preferences.getString('moduleIndexUrl'),
      officialModuleIndexUrl,
    );
    expect(store.preferences.getBool('moduleIndexLoaded'), isTrue);
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  // 三端单独可用闭环（309 定版）：默认仓库一键 PC/手机
  // 同样可达，不靠复制粘贴长地址。
  for (final formFactor in [FormFactor.window, FormFactor.phone]) {
    testWidgets('变身未载入仓库：$formFactor 一键默认仓库可达并载入', (tester) async {
      final repository = _IndexRepository();
      final store = await pumpModules(tester, repository, {
        'transformed': true,
      }, formFactor: formFactor);
      await tester.tap(find.text('仓库与接口').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('官方仓库'), findsOneWidget);
      await tester.ensureVisible(find.text('官方仓库'));
      await tester.pump();
      await tester.tap(find.text('官方仓库'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 350));
      expect(repository.requested, contains(officialModuleIndexUrl));
      expect(store.preferences.getBool('moduleIndexLoaded'), isTrue);
      await tester.pump(const Duration(seconds: 5));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('未变身：无仓库与接口页签，一键入口不泄漏', (tester) async {
    final repository = _IndexRepository();
    await pumpModules(tester, repository, const {});
    expect(find.text('仓库与接口'), findsNothing);
    expect(find.text('官方仓库'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
