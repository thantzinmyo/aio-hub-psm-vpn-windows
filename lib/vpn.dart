// V2Ray core process manager + connection state machine.
//
// The core is the official v2ray.exe (v5.53.0), run as a subprocess
// with a generated config.json — the same v4 JSON the Android app
// builds (see backend.dart). geoip.dat / geosite.dat ship beside
// v2ray.exe (they come in the official zip) and the core reads them
// from its working directory.
//
// Modes:
//  - proxy (default, no admin): system proxy -> 127.0.0.1:10809.
//    The user's previous proxy settings are saved and restored on
//    disconnect. If another VPN's proxy is set, we take it over
//    (Alexander: kill whatever VPN is connected, then connect the
//    user's chosen server) and restore it afterwards.
//  - tun (admin, beta): wintun + tun2socks, all traffic through the
//    tunnel (see tun.dart).
//
// Kill Switch (Android rule: defaults OFF): when ON and the core
// dies unexpectedly, the system proxy is LEFT pointing at the dead
// local port — apps fail closed (connection refused) instead of
// leaking direct. No firewall rule is used: netsh cannot express
// "block everything except v2ray.exe" (block rules beat allow
// rules), so the proxy-hold is the correct fail-closed mechanism
// in proxy mode. On an explicit Disconnect the proxy is always
// restored. In TUN mode the dead tunnel blackholes traffic the
// same way.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'backend.dart';
import 'system.dart';
import 'tun.dart';

enum CoreState { stopped, starting, running, failed }

class VpnCore {
  final AppStore store;

  Process? _process;
  IOSink? _logSink;
  String _logPath = '';
  CoreState state = CoreState.stopped;
  String error = '';

  /// Called when the core exits while it should be running.
  void Function()? onUnexpectedExit;

  /// Last known traffic counters (bytes) from `v2ray api`.
  int lastUplink = 0;
  int lastDownlink = 0;

  VpnCore(this.store);

  String get logPath => _logPath;

  // -- resource locations -------------------------------------------

  /// Directory holding v2ray.exe / geoip.dat / geosite.dat.
  /// In the installed/portable build CI copies the
  /// official core zip into `<exeDir>/v2ray/`.
  Future<Directory?> v2rayDir() async {
    final exe = Platform.resolvedExecutable;
    final exeDir = File(exe).parent;
    final candidates = [
      Directory('${exeDir.path}\\v2ray'),
      Directory('${Directory.current.path}\\v2ray'),
      Directory('${exeDir.path}\\resources\\v2ray'),
    ];
    for (final d in candidates) {
      if (await File('${d.path}\\v2ray.exe').exists()) return d;
    }
    return null;
  }

  Future<Directory> _supportDir() async {
    final dir = await getApplicationSupportDirectory();
    return Directory(dir.path);
  }

  // -- start / stop ---------------------------------------------------

  /// Start the tunnel for [server]. Returns true when the tunnel is
  /// up (core running + proxy/TUN active). [mode] is 'proxy' or
  /// 'tun'. [serverAddress] is the VPN server IP/host (needed for
  /// the TUN bypass route).
  Future<bool> start({
    required ParsedServer server,
    required String serverAddress,
    required List<String> dnsServers,
    required List<String> bypassDomains,
    required String mode,
  }) async {
    state = CoreState.starting;
    error = '';
    final dir = await v2rayDir();
    if (dir == null) {
      state = CoreState.failed;
      error = 'v2ray core files not found (v2ray.exe missing)';
      return false;
    }
    final support = await _supportDir();
    final configPath = '${support.path}\\v2ray-config.json';
    _logPath = '${support.path}\\v2ray.log';
    final config = V2RayConfig.build(server, dnsServers,
        bypassDomains: bypassDomains);
    await File(configPath).writeAsString(config);
    // Fresh log per start (truncate).
    _logSink?.close();
    _logSink = File(_logPath).openWrite(mode: FileMode.write);

    try {
      _process = await Process.start(
        '${dir.path}\\v2ray.exe',
        ['run', '-config', configPath, '-format', 'json'],
        workingDirectory: dir.path,
        runInShell: false,
      );
    } catch (e) {
      state = CoreState.failed;
      error = 'could not start v2ray.exe: $e';
      return false;
    }
    final proc = _process!;
    proc.stdout.transform(utf8.decoder).listen((s) => _logSink?.write(s));
    proc.stderr.transform(utf8.decoder).listen((s) => _logSink?.write(s));
    var exited = false;
    int exitCode = 0;
    proc.exitCode.then((c) {
      exitCode = c;
      exited = true;
      if (state == CoreState.running) {
        // Died while it should be running.
        state = CoreState.failed;
        error = 'v2ray exited unexpectedly (code $c)';
        onUnexpectedExit?.call();
      }
    });

    // Wait for the SOCKS inbound to accept connections (up to 10s).
    var up = false;
    for (var i = 0; i < 50; i++) {
      if (exited) break;
      try {
        final s = await Socket.connect('127.0.0.1', kSocksPort,
            timeout: const Duration(milliseconds: 200));
        s.destroy();
        up = true;
        break;
      } catch (_) {
        await Future.delayed(const Duration(milliseconds: 200));
      }
    }
    if (!up) {
      await _killProcess();
      state = CoreState.failed;
      error = exited
          ? 'v2ray exited during startup (code $exitCode) — see v2ray.log'
          : 'v2ray did not start in time — see v2ray.log';
      return false;
    }

    // Bring the traffic path up.
    if (mode == 'tun') {
      final tun = TunManager(dir.path);
      final ok = await tun.start(
        serverAddress: serverAddress,
        socksPort: kSocksPort,
      );
      if (!ok) {
        await _killProcess();
        state = CoreState.failed;
        error = tun.lastError.isNotEmpty
            ? tun.lastError
            : 'TUN setup failed (admin required?)';
        return false;
      }
      _tunManager = tun;
    } else {
      final ok = await enableAppProxy(store, kHttpPort);
      if (!ok) {
        await _killProcess();
        state = CoreState.failed;
        error = 'could not set the system proxy';
        return false;
      }
    }

    state = CoreState.running;
    return true;
  }

  TunManager? _tunManager;

  /// Stop the tunnel. When [userInitiated] is true the system proxy
  /// is always restored (Kill Switch only guards unexpected drops).
  /// When false (unexpected core death + Kill Switch ON) the proxy
  /// is deliberately LEFT pointing at the dead local port so
  /// traffic stays blocked.
  Future<void> stop({required bool userInitiated}) async {
    if (_tunManager != null) {
      await _tunManager!.stop();
      _tunManager = null;
    } else if (userInitiated) {
      await restoreUserProxy(store);
    }
    // If !userInitiated we intentionally do NOT restore the proxy:
    // Kill Switch holds the dead proxy so nothing leaks.
    await _killProcess();
    ApiClient.useLocalProxy = false;
    state = CoreState.stopped;
  }

  Future<void> _killProcess() async {
    final p = _process;
    _process = null;
    if (p != null) {
      try {
        p.kill(ProcessSignal.sigterm);
        await p.exitCode.timeout(const Duration(seconds: 3),
            onTimeout: () {
          p.kill(ProcessSignal.sigkill);
          return p.exitCode;
        });
      } catch (_) {
        try {
          p.kill(ProcessSignal.sigkill);
        } catch (_) {}
      }
    }
    await _logSink?.flush();
    await _logSink?.close();
    _logSink = null;
  }

  bool get isRunning => state == CoreState.running && _process != null;

  // -- stats via `v2ray api` ----------------------------------------
  // v2ray-core v5 removed the standalone v2ctl binary (PR #488);
  // the `api` subcommand is built into v2ray.exe itself, with the
  // same arguments and text-format output as the old v2ctl.

  /// Query uplink/downlink bytes for the proxy outbound.
  /// Returns null when the query fails (best-effort — the UI shows
  /// time connected instead).
  Future<(int, int)?> queryStats() async {
    final dir = await v2rayDir();
    if (dir == null) return null;
    final v2ray = File('${dir.path}\\v2ray.exe');
    if (!await v2ray.exists()) return null;
    try {
      final res = await Process.run(
        v2ray.path,
        [
          'api',
          '--server=127.0.0.1:$kApiPort',
          'StatsService.QueryStats',
          'pattern: "outbound>>>proxy>>>traffic>>>" reset: false',
        ],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(const Duration(seconds: 5));
      if (res.exitCode != 0) return null;
      final out = (res.stdout as String?) ?? '';
      final up = _parseStat(out, 'uplink');
      final down = _parseStat(out, 'downlink');
      if (up == null || down == null) return null;
      lastUplink = up;
      lastDownlink = down;
      return (up, down);
    } catch (_) {
      return null;
    }
  }

  int? _parseStat(String out, String direction) {
    final m = RegExp(
            'traffic>>>$direction"[^0-9]*value:\\s*(\\d+)',
            multiLine: true)
        .firstMatch(out);
    if (m == null) return null;
    return int.tryParse(m.group(1)!);
  }
}
