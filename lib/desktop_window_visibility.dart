import 'dart:ui' show AppLifecycleState;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

final desktopWindowVisible = ValueNotifier<bool>(true);

bool desktopAppVisible(AppLifecycleState? state) =>
    state == null ||
    state == AppLifecycleState.resumed ||
    state == AppLifecycleState.inactive ||
    defaultTargetPlatform == TargetPlatform.windows &&
        desktopWindowVisible.value &&
        (state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused);

void handleDesktopWindowVisibilityCall(MethodCall call) {
  if (call.method != 'windowVisibilityChanged') return;
  desktopWindowVisible.value = call.arguments == true;
}
