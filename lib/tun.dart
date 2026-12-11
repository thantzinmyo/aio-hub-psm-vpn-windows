// TUN mode (Beta, admin required): wintun adapter + tun2socks.
//
// macOS: NOT available in v1 — TunManager.start returns false
// immediately and the UI hides the option (proxy mode only).
// The code below is Windows-only (wintun / tun2socks.exe / netsh).
//
// Recipe (xjasonlyu/tun2socks wiki + Xray-client practice):
//   tun2socks --device wintun --proxy socks5://127.0.0.1:10808
//     --interface "<physical interface>"
//   netsh interface ipv4 set address name="wintun" static
//     10.8.0.2/24 (gateway none)
//   netsh interface ipv4 set dnsservers name="wintun" static 8.8.8.8
//   route add <server-ip>/32 via the physical gateway (so v2ray's
//     own outbound to the server does NOT loop back into the TUN)
//   route add 0.0.0.0/1 + 128.0.0.0/1 via 10.8.0.2 (the two /1
//     routes beat the default /0 regardless of metric)
//
// Teardown removes the routes and kills tun2socks; the wintun
// adapter is left in place (reused next time, no driver reinstall).
// DNS goes through the tunnel (tun2socks forwards it via SOCKS).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'system.dart';

class TunManager {
  final String binDir;
  Process? process;
  String lastError = '';

  TunManager(this.binDir);

  Future<bool> start({
    required String serverAddress,
    required int socksPort,
  }) async {
    lastError = '';
    if (Platform.isMacOS) {
      lastError =
          'TUN mode is not available on macOS yet — use Proxy mode.';
      return false;
    }
    if (!await isAdmin()) {
      lastError = 'TUN mode needs administrator — restart the app as administrator.';
      return false;
    }
    final tun2socks = File('$binDir\\tun2socks.exe');
    final wintun = File('$binDir\\wintun.dll');
    if (!await tun2socks.exists()) {
      lastError = 'tun2socks.exe not found in the app folder.';
      return false;
    }
    if (!await wintun.exists()) {
      lastError = 'wintun.dll not found in the app folder.';
      return false;
    }

    // Physical interface + default gateway (for the server bypass).
    final net = await _physicalRoute();
    if (net == null) {
      lastError = 'Could not find the default network route.';
      return false;
    }
    final physicalIf = net.$1;
    final gateway = net.$2;

    // Resolve the VPN server to an IP (for the /32 bypass route).
    // Must happen BEFORE the default route moves into the TUN.
    InternetAddress? serverIp;
    try {
      final addrs = await InternetAddress.lookup(serverAddress);
      serverIp = addrs.firstWhere(
        (a) => a.type == InternetAddressType.IPv4,
        orElse: () => addrs.first,
      );
    } catch (_) {
      lastError = 'Could not resolve the server address ($serverAddress).';
      return false;
    }

    final support = await getApplicationSupportDirectory();
    final logSink =
        File('${support.path}\\tun2socks.log').openWrite(mode: FileMode.write);
    try {
      process = await Process.start(
        tun2socks.path,
        [
          '--device',
          'wintun',
          '--proxy',
          'socks5://127.0.0.1:$socksPort',
          '--interface',
          physicalIf,
        ],
        workingDirectory: binDir,
        runInShell: false,
      );
    } catch (e) {
      lastError = 'could not start tun2socks: $e';
      await logSink.close();
      return false;
    }
    final proc = process!;
    proc.stdout.transform(utf8.decoder).listen((s) => logSink.write(s));
    proc.stderr.transform(utf8.decoder).listen((s) => logSink.write(s));

    // Wait for the wintun adapter to appear (driver install on
    // first run can take a few seconds).
    var adapterUp = false;
    for (var i = 0; i < 50; i++) {
      final r = await runPowerShell(
          "Get-NetAdapter -Name 'wintun' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Status");
      if (r.ok && r.stdout.trim().isNotEmpty) {
        adapterUp = true;
        break;
      }
      await Future.delayed(const Duration(milliseconds: 200));
    }
    if (!adapterUp) {
      lastError = 'wintun adapter did not appear (driver install failed?)';
      await _kill();
      await logSink.close();
      return false;
    }

    // Address + DNS on the adapter.
    if (!await _runAdmin('netsh', [
      'interface', 'ipv4', 'set', 'address',
      'name=wintun', 'source=static',
      'addr=10.8.0.2', 'mask=255.255.255.0', 'gateway=none',
    ])) {
      lastError = 'Could not set the wintun address.';
      await stop();
      await logSink.close();
      return false;
    }
    await _runAdmin('netsh', [
      'interface', 'ipv4', 'set', 'dnsservers',
      'name=wintun', 'static', 'address=8.8.8.8',
      'register=none', 'validate=no',
    ]);
    // Server bypass route (v2ray's outbound must NOT enter the TUN).
    await _runAdmin('route', [
      'add', serverIp.address, 'mask', '255.255.255.255', gateway,
    ]);
    // Default traffic through the TUN (two /1 routes beat the /0).
    final r1 = await _runAdmin(
        'route', ['add', '0.0.0.0', 'mask', '128.0.0.0', '10.8.0.2']);
    final r2 = await _runAdmin(
        'route', ['add', '128.0.0.0', 'mask', '128.0.0.0', '10.8.0.2']);
    if (!r1 || !r2) {
      lastError = 'Could not add the TUN routes.';
      await stop();
      await logSink.close();
      return false;
    }
    _serverIp = serverIp.address;
    _logSink = logSink;
    return true;
  }

  String? _serverIp;
  IOSink? _logSink;

  Future<void> stop() async {
    // Remove the routes we added (best-effort, ignore failures).
    await _runAdmin('route', ['delete', '0.0.0.0', 'mask', '128.0.0.0']);
    await _runAdmin('route', ['delete', '128.0.0.0', 'mask', '128.0.0.0']);
    if (_serverIp != null) {
      await _runAdmin(
          'route', ['delete', _serverIp!, 'mask', '255.255.255.255']);
      _serverIp = null;
    }
    await _kill();
    await _logSink?.flush();
    await _logSink?.close();
    _logSink = null;
  }

  Future<void> _kill() async {
    final p = process;
    process = null;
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
  }

  Future<bool> _runAdmin(String exe, List<String> args) async {
    try {
      final res = await Process.run(exe, args,
              stdoutEncoding: utf8, stderrEncoding: utf8)
          .timeout(const Duration(seconds: 15));
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// (interface alias, default gateway) of the current default route.
  Future<(String, String)?> _physicalRoute() async {
    final r = await runPowerShell(
        r"Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1 -ExpandProperty InterfaceAlias; Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1 -ExpandProperty NextHop");
    if (!r.ok) return null;
    final lines =
        r.stdout.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (lines.length < 2) return null;
    return (lines[0], lines[1]);
  }
}
