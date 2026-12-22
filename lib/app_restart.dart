import 'dart:io';

/// 桌面重启助手命令（纯函数，可单测）。
///
/// Windows runner 有单实例互斥（main.cpp CreateMutexW）：
/// 旧进程还活着时直接 Process.start 新 exe，新实例看到
/// 互斥就聚焦旧窗口后退出，随后旧进程 exit，应用整个
/// 关掉不重启——PC 连点版本号变身「没效果」根因（307）。
/// 助手等旧 pid 退出（互斥释放）再拉起 exe。
({String executable, List<String> args}) restartHelperCommand({
  required bool windows,
  required int waitPid,
  required String exe,
}) {
  if (windows) {
    final escaped = exe.replaceAll("'", "''");
    return (
      executable: 'powershell.exe',
      args: [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-Command',
        'Wait-Process -Id $waitPid -Timeout 30 '
            '-ErrorAction SilentlyContinue; '
            "Start-Process -FilePath '$escaped'",
      ],
    );
  }
  return (
    executable: '/bin/sh',
    args: [
      '-c',
      r'while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec "$2"',
      'candy-restart',
      '$waitPid',
      exe,
    ],
  );
}

/// 拉起重启助手（分离进程，不随本进程退出而死）；
/// 调用方随后 exit(0)，助手等本 pid 消失再启动新实例。
Future<void> spawnRestartHelper() async {
  final command = restartHelperCommand(
    windows: Platform.isWindows,
    waitPid: pid,
    exe: Platform.resolvedExecutable,
  );
  await Process.start(
    command.executable,
    command.args,
    mode: ProcessStartMode.detached,
  );
}
