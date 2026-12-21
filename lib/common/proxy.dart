import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/common/cidr.dart';
import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/dialog.dart';
import 'package:fl_clash/common/print.dart';
import 'package:fl_clash/common/system.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart' show ProxyState;
import 'package:fl_clash/ui/ui.dart' show BannerLevel;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:native/native.dart' as native;

class SystemProxyFailure {
  final String reason;

  const SystemProxyFailure(this.reason);

  @override
  String toString() => reason;
}

abstract interface class SystemProxy {
  Future<SystemProxyFailure?> start(
    int port,
    List<String> bypassDomain,
    String? pacScript,
  );

  Future<SystemProxyFailure?> stop();
}

class _NativeSystemProxy implements SystemProxy {
  const _NativeSystemProxy();

  static const _failed = SystemProxyFailure('native could not apply it');

  @override
  Future<SystemProxyFailure?> start(
    int port,
    List<String> bypassDomain,
    String? pacScript,
  ) async {
    final List<String> effectiveBypass;
    try {
      effectiveBypass = systemProxyBypassDomains(
        bypassDomain,
        isWindows: Platform.isWindows,
        usePac: pacScript != null,
      );
    } on FormatException catch (error) {
      return SystemProxyFailure(error.message);
    }
    final applied = await native.startSystemProxy(
      port: port,
      bypassDomain: effectiveBypass,
      pacScript: pacScript,
    );
    return applied ? null : _failed;
  }

  @override
  Future<SystemProxyFailure?> stop() async {
    return await native.stopSystemProxy() ? null : _failed;
  }
}

/// Converts CIDRs to literal addresses and wildcard rules for Windows manual
/// proxy settings, without changing the saved bypass list.
List<String> systemProxyBypassDomains(
  List<String> bypassDomain, {
  required bool isWindows,
  required bool usePac,
}) {
  if (!isWindows || usePac) {
    return bypassDomain;
  }
  return [for (final entry in bypassDomain) ..._expandWindowsBypass(entry)];
}

Iterable<String> _expandWindowsBypass(String entry) sync* {
  final value = entry.trim();
  final slash = value.indexOf('/');
  if (slash < 0 || slash == value.length - 1) {
    yield entry;
    return;
  }
  final address = value.substring(0, slash);
  if (!isCidr(value)) {
    if (RegExp(r'^[0-9.]+$').hasMatch(address) ||
        address.contains('::') ||
        address.split(':').length > 2) {
      throw FormatException('Invalid proxy bypass CIDR: $value');
    }
    yield entry;
    return;
  }
  final prefix = int.parse(value.substring(slash + 1));
  final ip = InternetAddress(address);
  if (ip.type == InternetAddressType.IPv6) {
    if (prefix != 128) {
      throw FormatException('Unsupported IPv6 proxy bypass CIDR: $value');
    }
    yield ip.address;
    return;
  }
  // A bare '*' also bypasses hostnames outside the IPv4 address space.
  if (prefix == 0) {
    throw FormatException('Unsupported proxy bypass CIDR: $value');
  }

  final octets = ip.rawAddress;
  final fixed = prefix ~/ 8;
  final remaining = prefix % 8;
  if (remaining == 0) {
    yield fixed == 4 ? ip.address : '${octets.take(fixed).join('.')}.*';
    return;
  }
  final count = 1 << (8 - remaining);
  final start = octets[fixed] & ~(count - 1);
  for (var index = start; index < start + count; index++) {
    final host = [...octets.take(fixed), index].join('.');
    yield fixed == 3 ? host : '$host.*';
  }
}

class _LinuxSystemProxy implements SystemProxy {
  const _LinuxSystemProxy();

  @override
  Future<SystemProxyFailure?> start(
    int port,
    List<String> bypassDomain,
    String? pacScript,
  ) async {
    final commands = await native.planStartSystemProxy(
      port: port,
      bypassDomain: bypassDomain,
      pacScript: pacScript,
    );
    return runProxyCommands(commands, runProxyProcess);
  }

  @override
  Future<SystemProxyFailure?> stop() async {
    return runEveryProxyCommand(
      await native.planStopSystemProxy(),
      runProxyProcess,
    );
  }
}

/// stdout stays bytes, as nothing reads it, and stderr is decoded leniently:
/// a strict decoder throws on a stray byte and loses the exit code.
@visibleForTesting
Future<ProcessResult> runProxyProcess(String executable, List<String> args) {
  return Process.run(
    executable,
    args,
    stdoutEncoding: null,
    stderrEncoding: const Utf8Codec(allowMalformed: true),
  );
}

/// Runs [commands] in order until one that is not optional fails. No plan, or
/// an empty one, configured nothing, so it fails too.
@visibleForTesting
Future<SystemProxyFailure?> runProxyCommands(
  List<native.ProxyCommand>? commands,
  ProcessRunner run,
) async {
  if (commands == null || commands.isEmpty) {
    return const SystemProxyFailure('no proxy commands for this desktop');
  }
  for (final command in commands) {
    final failure = await _runProxyCommand(command, run);
    if (failure != null && !command.optional) {
      return failure;
    }
  }
  return null;
}

/// A stop's commands each turn off a setting of their own, so all of them run.
@visibleForTesting
Future<SystemProxyFailure?> runEveryProxyCommand(
  List<native.ProxyCommand>? commands,
  ProcessRunner run,
) async {
  if (commands == null || commands.isEmpty) {
    return const SystemProxyFailure('no proxy commands for this desktop');
  }
  final failures = <SystemProxyFailure>[];
  for (final command in commands) {
    final failure = await _runProxyCommand(command, run);
    if (failure != null && !command.optional) {
      failures.add(failure);
    }
  }
  return failures.isEmpty ? null : SystemProxyFailure(failures.join('; '));
}

Future<SystemProxyFailure?> _runProxyCommand(
  native.ProxyCommand command,
  ProcessRunner run,
) async {
  final line = [command.program, ...command.args].join(' ');
  try {
    final result = await run(command.program, command.args);
    if (result.exitCode == 0) {
      return null;
    }
    final stderr = '${result.stderr}'.trim();
    return SystemProxyFailure(
      '$line exited with ${result.exitCode}${stderr.isEmpty ? '' : ': $stderr'}',
    );
  } on ProcessException catch (error) {
    return SystemProxyFailure('$line could not start: ${error.message}');
  }
}

final systemProxyQueue = system.isDesktop && !developerBuild
    ? SystemProxyQueue(
        Platform.isLinux
            ? const _LinuxSystemProxy()
            : const _NativeSystemProxy(),
      )
    : null;

/// Exit's stop goes through the same queue as every other change, so a start
/// still waiting behind a slow call cannot turn the proxy back on after it.
/// A stop also clears settings someone else made, so it only undoes a start
/// of this run.
class SystemProxyQueue {
  final SystemProxy _proxy;
  Future<void> _tail = Future.value();
  bool _closed = false;
  bool _applied = false;

  SystemProxyQueue(this._proxy);

  Future<void> apply(ProxyState state) {
    return _enqueue(() async {
      if (_closed) {
        return;
      }
      if (state.isStart && state.systemProxy) {
        _applied = true;
        final failure = await _proxy.start(
          state.port,
          state.bassDomain,
          state.pacScript,
        );
        if (failure != null) {
          // Failure affects only this attempt and leaves the saved option and switch unchanged.
          _logFailure(failure);
        }
      } else {
        await _stop();
      }
    });
  }

  Future<void> close() {
    _closed = true;
    return _enqueue(_stop);
  }

  Future<void> _stop() async {
    if (!_applied) {
      return;
    }
    final failure = await _proxy.stop();
    if (failure != null) {
      _logFailure(failure);
      return;
    }
    _applied = false;
  }

  void _logFailure(SystemProxyFailure failure) {
    commonPrint.log(
      'update system proxy failed: $failure',
      logLevel: LogLevel.warning,
    );
    dialogs.showBanner(
      currentAppLocalizations.systemProxyFailed(failure.reason),
      level: BannerLevel.error,
    );
  }

  Future<void> _enqueue(Future<void> Function() task) {
    return _tail = _tail.then((_) => task()).catchError((Object error) {
      commonPrint.log(
        'update system proxy failed: $error',
        logLevel: LogLevel.warning,
      );
    });
  }
}

String proxyEnvCommand(int port, {required bool isWindows}) {
  final url = 'http://127.0.0.1:$port';
  return isWindows ? 'set \$env:all_proxy=$url' : 'export all_proxy=$url';
}
