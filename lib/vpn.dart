// V2Ray core process manager + connection state machine.
//
// The core is the official v2ray binary (v5.53.0), run as a
// subprocess with a generated config.json — the same v4 JSON the
// Android app builds (see backend.dart). geoip.dat / geosite.dat
// ship beside the binary (they come in the official zip) and the
// core reads them from its working directory. On Windows the binary
// is v2ray.exe in <exeDir>/v2ray; on macOS it is v2ray in the app
// bundle at Contents/Resources/v2ray/.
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

import 'ads_list.dart';
import 'backend.dart';
import 'system.dart';
import 'tun.dart';

enum CoreState { stopped, starting, running, failed }

/// v2ray binary name: `v2ray` on macOS, `v2ray.exe` on Windows.
String get _v2rayBinName => Platform.isMacOS ? 'v2ray' : 'v2ray.exe';

class VpnCore {
  final AppStore store;

  Process? _process;
  IOSink? _logSink;
  String _logPath = '';
  CoreState state = CoreState.stopped;
  String error = '';

  /// Called when the core exits while it should be running.
  void Function()? onUnexpectedExit;

  /// Last stats-query failure, '' when the last query worked (or no
  /// query has run yet). Shown in Settings → Diagnostics so a silent
  /// 0 B counters bug leaves a trail instead of nothing.
  String lastStatsError = '';

  /// App diagnostics log (queryStats failures etc.) — same folder as
  /// v2ray.log. Never contains server links, UUIDs or hosts.
  String _diagLogPath = '';

  String get diagLogPath => _diagLogPath;

  Future<void> _diagLog(String line) async {
    try {
      final path = _diagLogPath;
      if (path.isEmpty) return;
      final f = File(path);
      if (await f.exists() && await f.length() > 64 * 1024) {
        // Keep the file small: drop the oldest half.
        final text = await f.readAsString();
        final keepFrom = text.length ~/ 2;
        await f.writeAsString(text.substring(keepFrom));
      }
      final stamp = DateTime.now().toIso8601String();
      await f.writeAsString('[$stamp] $line\n', mode: FileMode.append);
    } catch (_) {}
  }

  /// Last known traffic counters (bytes) from `v2ray api`.
  int lastUplink = 0;
  int lastDownlink = 0;

  VpnCore(this.store);

  String get logPath => _logPath;

  // -- resource locations -------------------------------------------

  /// Directory holding the v2ray binary / geoip.dat / geosite.dat.
  /// In the installed/portable build CI copies the
  /// official core zip into `<exeDir>/v2ray/` (Windows) or into the
  /// app bundle at `Contents/Resources/v2ray/` (macOS).
  Future<Directory?> v2rayDir() async {
    final exe = Platform.resolvedExecutable;
    final exeDir = File(exe).parent;
    final sep = Platform.pathSeparator;
    final candidates = <Directory>[
      if (Platform.isMacOS)
        Directory('${exeDir.parent.path}${sep}Resources${sep}v2ray'),
      Directory('${exeDir.path}${sep}v2ray'),
      Directory('${Directory.current.path}${sep}v2ray'),
      Directory('${exeDir.path}${sep}resources${sep}v2ray'),
    ];
    for (final d in candidates) {
      if (await File('${d.path}$sep$_v2rayBinName').exists()) return d;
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
    bool adsBlocker = false,
    AdsListManager? adsList,
  }) async {
    state = CoreState.starting;
    error = '';
    final dir = await v2rayDir();
    if (dir == null) {
      state = CoreState.failed;
      error = 'v2ray core files not found ($_v2rayBinName missing)';
      return false;
    }
    final support = await _supportDir();
    final sep = Platform.pathSeparator;
    final configPath = '${support.path}${sep}v2ray-config.json';
    _logPath = '${support.path}${sep}v2ray.log';
    _diagLogPath = '${support.path}${sep}app.log';
    final config = V2RayConfig.build(
      server,
      dnsServers,
      bypassDomains: bypassDomains,
      adsBlocker: adsBlocker,
      adsAllowDomains: adsBlocker
          ? (adsList?.supplement.allowDomains ?? const [])
          : const [],
      adsBlockDomains: adsBlocker
          ? (adsList?.supplement.blockDomains ?? const [])
          : const [],
    );
    // Updated Ads Blocker geosite.dat lives in the app support
    // folder; point the core's geo lookup there when present
    // (geoip.dat is copied alongside — see AdsListManager).
    // Otherwise the bundled geosite.dat beside the binary is used
    // (CI stages the backend list there: the official core zip's
    // geosite.dat carries only a small category-ads-all subset).
    String? adsAssetDir;
    if (adsBlocker && adsList != null) {
      adsAssetDir = await adsList.assetDir(dir);
    }
    await File(configPath).writeAsString(config);
    // A previous v2ray binary can outlive the app (closed/killed while
    // connected) and keep holding 10808/10809/18080. Kill only the
    // process holding OUR ports — never every v2ray process on the box.
    await _clearStaleCoreProcesses();
    // Fresh log per start (truncate).
    _logSink?.close();
    _logSink = File(_logPath).openWrite(mode: FileMode.write);

    try {
      _process = await Process.start(
        '${dir.path}$sep$_v2rayBinName',
        ['run', '-config', configPath, '-format', 'json'],
        workingDirectory: dir.path,
        runInShell: false,
        environment:
            adsAssetDir == null ? null : {'V2RAY_LOCATION_ASSET': adsAssetDir},
      );
    } catch (e) {
      state = CoreState.failed;
      error = 'could not start $_v2rayBinName: $e';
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

    // Wait for the SOCKS inbound to accept connections (up to 30s —
    // a slow PC / Defender scanning v2ray.exe on first run can take
    // well over the old 10s; the loop breaks early on success or on
    // core exit, so the happy path costs nothing extra).
    var up = false;
    for (var i = 0; i < 150; i++) {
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
    // The SOCKS port answering is not proof OUR core is up: a stale
    // v2ray.exe from an earlier session could be holding the port.
    // _clearStaleCoreProcesses runs before start, and this check
    // closes the remaining gap — if our own process died mid-wait,
    // fail instead of enabling the proxy at a dead port.
    if (!up || exited) {
      await _killProcess();
      state = CoreState.failed;
      error = exited
          ? 'v2ray exited during startup (code $exitCode) — see v2ray.log'
          : 'v2ray did not start in time — see v2ray.log';
      return false;
    }

    // Bring the traffic path up.
    if (mode == 'tun' && Platform.isMacOS) {
      // TUN is Windows-only for v1 (wintun + tun2socks); the UI
      // hides the option on macOS, this is the backstop.
      await _killProcess();
      state = CoreState.failed;
      error = 'TUN mode is not available on macOS yet — use Proxy mode.';
      return false;
    }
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
        await p.exitCode.timeout(const Duration(seconds: 3), onTimeout: () {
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

  /// Kill any process currently LISTENING on our core ports
  /// (10808/10809/18080) — a v2ray binary left over from an earlier
  /// session (app closed/killed while connected). Scoped to the
  /// port holder only: PIDs come from Get-NetTCPConnection for
  /// exactly these ports on Windows (`lsof` on macOS), and our own
  /// PID is never killed. Returns true when the ports are free
  /// afterwards.
  Future<bool> _clearStaleCoreProcesses() async {
    if (Platform.isMacOS) return _clearStaleCoreProcessesMac();
    try {
      const ports = [kSocksPort, kHttpPort, kApiPort];
      final r = await runPowerShell(
        'Get-NetTCPConnection -State Listen | Where-Object { \$_.LocalPort -in ${ports.join(',')} } | Select-Object -ExpandProperty OwningProcess -Unique',
        timeout: const Duration(seconds: 10),
      );
      if (!r.ok) return false;
      final myPid = pid;
      final pids = <int>{
        for (final m in RegExp(r'\d+').allMatches(r.stdout))
          int.tryParse(m.group(0)!) ?? -1,
      }
        ..remove(-1)
        ..remove(myPid);
      if (pids.isEmpty) return true;
      for (final p in pids) {
        try {
          await Process.run('taskkill', ['/F', '/PID', '$p'])
              .timeout(const Duration(seconds: 5));
        } catch (_) {}
      }
      // Confirm the ports are actually free now (up to ~2s).
      for (var i = 0; i < 10; i++) {
        var busy = false;
        for (final port in ports) {
          try {
            final s = await Socket.connect('127.0.0.1', port,
                timeout: const Duration(milliseconds: 150));
            s.destroy();
            busy = true;
          } catch (_) {}
        }
        if (!busy) return true;
        await Future.delayed(const Duration(milliseconds: 200));
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// macOS stale-core kill: PIDs listening on our core ports via
  /// `lsof`, SIGKILLed (same port-holder-only rule as Windows).
  Future<bool> _clearStaleCoreProcessesMac() async {
    try {
      const ports = [kSocksPort, kHttpPort, kApiPort];
      final pids = <int>{};
      for (final port in ports) {
        try {
          final res = await Process.run(
            'lsof',
            ['-nP', '-iTCP:$port', '-sTCP:LISTEN', '-t'],
            stdoutEncoding: utf8,
            stderrEncoding: utf8,
          ).timeout(const Duration(seconds: 5));
          if (res.exitCode != 0) continue;
          for (final m
              in RegExp(r'\d+').allMatches(res.stdout as String? ?? '')) {
            pids.add(int.tryParse(m.group(0)!) ?? -1);
          }
        } catch (_) {}
      }
      pids
        ..remove(-1)
        ..remove(pid);
      if (pids.isEmpty) return true;
      for (final p in pids) {
        try {
          await Process.run('kill', ['-9', '$p'])
              .timeout(const Duration(seconds: 5));
        } catch (_) {}
      }
      // Confirm the ports are actually free now (up to ~2s).
      for (var i = 0; i < 10; i++) {
        var busy = false;
        for (final port in ports) {
          try {
            final s = await Socket.connect('127.0.0.1', port,
                timeout: const Duration(milliseconds: 150));
            s.destroy();
            busy = true;
          } catch (_) {}
        }
        if (!busy) return true;
        await Future.delayed(const Duration(milliseconds: 200));
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  bool get isRunning => state == CoreState.running && _process != null;

  // -- stats via `v2ray api` ----------------------------------------
  // v2ray-core v5 removed the standalone v2ctl binary (PR #488);
  // the `api` subcommand is built into the v2ray binary itself. In v5 the
  // stats call is `v2ray api stats --server=127.0.0.1:18080 -json
  // <pattern>` (v5.53 main/commands/all/api/stats.go) — the old
  // v4-style `api StatsService.QueryStats 'pattern: ...'` subcommand
  // does NOT exist in v5, so it exited non-zero on every call and
  // counters stayed 0 B forever. -json gives exact byte counts
  // (protojson int64s are strings); the plain table output only
  // prints human-rounded sizes ("12.3 KB").
  //
  // Failures are recorded (lastStatsError + app.log) instead of
  // failing silently — a 0 B display must leave a trail.

  /// Query uplink/downlink bytes for the proxy outbound.
  /// Returns null when the query fails (best-effort — the UI shows
  /// time connected instead). The failure reason is kept in
  /// [lastStatsError] and appended to app.log.
  Future<(int, int)?> queryStats() async {
    final dir = await v2rayDir();
    if (dir == null) {
      _noteStatsFailure('no v2ray dir');
      return null;
    }
    final v2ray = File('${dir.path}${Platform.pathSeparator}$_v2rayBinName');
    if (!await v2ray.exists()) {
      _noteStatsFailure('$_v2rayBinName missing');
      return null;
    }
    try {
      final res = await Process.run(
        v2ray.path,
        [
          'api',
          'stats',
          '--server=127.0.0.1:$kApiPort',
          '-json',
          'outbound>>>proxy>>>traffic>>>',
        ],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(const Duration(seconds: 5));
      if (res.exitCode != 0) {
        _noteStatsFailure(
            'api exit ${res.exitCode}',
            _shortSnippet((res.stderr as String?) ?? '') +
                _shortSnippet((res.stdout as String?) ?? ''));
        return null;
      }
      final out = (res.stdout as String?) ?? '';
      final up = parseStatsJson(out, 'uplink');
      final down = parseStatsJson(out, 'downlink');
      if (up == null || down == null) {
        _noteStatsFailure('api parse failed', _shortSnippet(out));
        return null;
      }
      lastStatsError = '';
      lastUplink = up;
      lastDownlink = down;
      return (up, down);
    } on TimeoutException {
      _noteStatsFailure('api timeout');
      return null;
    } catch (e) {
      _noteStatsFailure('api error: $e');
      return null;
    }
  }

  void _noteStatsFailure(String reason, [String detail = '']) {
    lastStatsError = reason;
    final d = detail.isEmpty ? '' : ' — $detail';
    unawaited(_diagLog('stats: $reason$d'));
  }

  static String _shortSnippet(String s) {
    final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (t.isEmpty) return '';
    return t.length > 200 ? '${t.substring(0, 200)}…' : t;
  }
}

/// Parse one direction's byte count out of `v2ray api stats -json`
/// output: {"stat":[{"name":"outbound>>>proxy>>>traffic>>>uplink",
/// "value":"12345"}, ...]} — protojson encodes int64 values as
/// strings. Returns null when the direction is absent/unparsable.
int? parseStatsJson(String out, String direction) {
  try {
    final data = jsonDecode(out);
    if (data is! Map<String, dynamic>) return null;
    final stats = data['stat'];
    if (stats is! List) return null;
    for (final s in stats) {
      if (s is! Map<String, dynamic>) continue;
      final name = (s['name'] ?? '').toString();
      if (!name.endsWith('>>>$direction')) continue;
      final v = s['value'];
      if (v is String) return int.tryParse(v);
      if (v is num) return v.toInt();
      return null;
    }
  } catch (_) {}
  return null;
}
