import 'package:duanju_app/ui/widgets/motion/motion_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Probe extends StatefulWidget {
  const _Probe();
  static var builds = 0;
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  @override
  void initState() {
    super.initState();
    _Probe.builds++;
  }

  @override
  Widget build(BuildContext context) => const SizedBox(width: 10, height: 10);
}

void main() {
  testWidgets('EnterOnce 动画完成不重挂子树（首卡焦点状态不归零）', (tester) async {
    _Probe.builds = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: EnterOnce(id: 'a', played: <Object>{}, child: const _Probe()),
      ),
    );
    await tester.pumpAndSettle();
    expect(_Probe.builds, 1);
    expect(find.byType(SlideTransition), findsWidgets);
  });
}
