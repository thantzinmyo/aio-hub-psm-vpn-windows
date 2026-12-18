// Windows + macOS system integration: settings store, device ID,
// system proxy (WinINet on Windows, networksetup on macOS), admin
// check.
//
// System proxy is changed through PowerShell (registry + WinINet
// InternetSetOption refresh) on Windows — no native FFI needed, and
// it works without elevation. On macOS the same contract (save the
// user's previous proxy once, restore on disconnect) is implemented
// with `networksetup` + `scutil`; networksetup needs admin rights
// and shows the macOS authorization dialog on connect/disconnect.
// The previous proxy settings are saved before the first enable and
// restored on disconnect, so the user's own proxy (if any) is never
// lost.

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

// ------------------------------------------------------------------
// PowerShell runner (encoded command — no temp script files)
// ------------------------------------------------------------------

class PsResult {
  final int exitCode;
  final String stdout;
  final String stderr;
  const PsResult(this.exitCode, this.stdout, this.stderr);
  bool get ok => exitCode == 0;
}

Future<PsResult> runPowerShell(String script,
    {Duration timeout = const Duration(seconds: 30)}) async {
  // PowerShell -EncodedCommand expects UTF-16LE base64.
  // Convert the script text to UTF-16LE code units.
  final units = <int>[];
  final text = script;
  for (var i = 0; i < text.length; i++) {
    final c = text.codeUnitAt(i);
    units.add(c & 0xff);
    units.add((c >> 8) & 0xff);
  }
  final b64 = base64Encode(units);
  try {
    final res = await Process.run(
      'powershell.exe',
      [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-EncodedCommand',
        b64,
      ],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(timeout);
    return PsResult(res.exitCode, (res.stdout as String?) ?? '',
        (res.stderr as String?) ?? '');
  } catch (e) {
    return PsResult(-1, '', e.toString());
  }
}

const String _kWinInetRefresh = '''
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class WinINet {
  [DllImport("wininet.dll", SetLastError=true)]
  public static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);
}
"@;
[WinINet]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0) | Out-Null;
[WinINet]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0) | Out-Null;
''';

Future<bool> isAdmin() async {
  // TUN is disabled on macOS, so no admin check is needed there.
  if (Platform.isMacOS) return false;
  final r = await runPowerShell(
      r'([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)');
  return r.stdout.trim().toLowerCase() == 'true';
}

// ------------------------------------------------------------------
// Settings store (JSON in the app support directory)
// ------------------------------------------------------------------

class CustomServerEntry {
  final String id;
  final String name;
  final String link;
  final String source; // 'manual' | 'sub'
  final String? subId;
  const CustomServerEntry({
    required this.id,
    required this.name,
    required this.link,
    required this.source,
    this.subId,
  });

  factory CustomServerEntry.fromJson(Map<String, dynamic> j) =>
      CustomServerEntry(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        link: (j['link'] ?? '').toString(),
        source: (j['source'] ?? 'manual').toString(),
        subId: j['subId'] as String?,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'link': link,
        'source': source,
        if (subId != null) 'subId': subId,
      };
}

class SubscriptionEntry {
  final String id;
  final String name;
  final String url;
  final int lastRefresh;
  const SubscriptionEntry({
    required this.id,
    required this.name,
    required this.url,
    required this.lastRefresh,
  });

  factory SubscriptionEntry.fromJson(Map<String, dynamic> j) =>
      SubscriptionEntry(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        url: (j['url'] ?? '').toString(),
        lastRefresh: (j['lastRefresh'] as num?)?.toInt() ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'url': url,
        'lastRefresh': lastRefresh,
      };
}

class AppStore {
  Map<String, dynamic> _data = {};
  bool _loaded = false;
  String? _filePath;

  Future<void> load() async {
    if (_loaded) return;
    try {
      final dir = await getApplicationSupportDirectory();
      _filePath = '${dir.path}${Platform.pathSeparator}aiohub_settings.json';
      final f = File(_filePath!);
      if (await f.exists()) {
        final text = await f.readAsString();
        final decoded = jsonDecode(text);
        if (decoded is Map<String, dynamic>) _data = decoded;
      }
    } catch (_) {
      _data = {};
    }
    _loaded = true;
  }

  Future<void> _save() async {
    if (_filePath == null) return;
    try {
      await File(_filePath!).writeAsString(jsonEncode(_data));
    } catch (_) {}
  }

  T _get<T>(String key, T fallback) {
    final v = _data[key];
    return v is T ? v : fallback;
  }

  Future<void> _set(String key, dynamic value) async {
    _data[key] = value;
    await _save();
  }

  // -- simple prefs --
  String get language => _get<String>('language', 'my');
  Future<void> setLanguage(String v) => _set('language', v);

  String get theme => _get<String>('theme', 'dark'); // dark | light | system
  Future<void> setTheme(String v) => _set('theme', v);

  String get themeColor => _get<String>('themeColor', 'gold');
  Future<void> setThemeColor(String v) => _set('themeColor', v);

  bool get autoConnect => _get<bool>('autoConnect', false);
  Future<void> setAutoConnect(bool v) => _set('autoConnect', v);

  bool get killSwitch => _get<bool>('killSwitch', false);
  Future<void> setKillSwitch(bool v) => _set('killSwitch', v);

  /// Ads Blocker (Premium, default OFF — Android v1.7.0 parity).
  bool get adsBlocker => _get<bool>('adsBlocker', false);
  Future<void> setAdsBlocker(bool v) => _set('adsBlocker', v);

  // -- Ads Blocker list auto-update bookkeeping --
  // Version/entries of the list currently on disk ('' / 0 when only
  // the bundled fallback exists), and last-check timestamps (ms
  // since epoch, 0 = never) so the big geosite file downloads at
  // most weekly and the small supplement at most daily.
  String get adsListVersion => _get<String>('adsListVersion', '');
  int get adsListEntries => _get<int>('adsListEntries', 0);
  int get adsGeositeLastCheck => _get<int>('adsGeositeLastCheck', 0);
  int get adsSupplementLastCheck => _get<int>('adsSupplementLastCheck', 0);

  Future<void> setAdsListMeta({
    required String version,
    required int entries,
    int? geositeLastCheck,
    int? supplementLastCheck,
  }) async {
    _data['adsListVersion'] = version;
    _data['adsListEntries'] = entries;
    if (geositeLastCheck != null) {
      _data['adsGeositeLastCheck'] = geositeLastCheck;
    }
    if (supplementLastCheck != null) {
      _data['adsSupplementLastCheck'] = supplementLastCheck;
    }
    await _save();
  }

  String get customDns => _get<String>('customDns', '');
  Future<void> setCustomDns(String v) => _set('customDns', v);

  /// Split-tunnel bypass domains/IPs (go direct, not through VPN).
  List<String> get bypassDomains {
    final v = _data['bypassDomains'];
    if (v is List) return v.map((e) => e.toString()).toList();
    return [];
  }

  Future<void> setBypassDomains(List<String> v) => _set('bypassDomains', v);

  String get selectedServerName => _get<String>('selectedServerName', '');
  Future<void> setSelectedServerName(String v) => _set('selectedServerName', v);

  String get mode => _get<String>('mode', 'proxy'); // proxy | tun
  Future<void> setMode(String v) => _set('mode', v);

  bool get minimizeToTray => _get<bool>('minimizeToTray', true);
  Future<void> setMinimizeToTray(bool v) => _set('minimizeToTray', v);

  // -- window geometry (remembered across launches) --
  // 0 means "never saved" — the caller falls back to the default.
  double _getDouble(String key, double fallback) {
    final v = _data[key];
    if (v is num) return v.toDouble();
    return fallback;
  }

  double get windowWidth => _getDouble('windowWidth', 0);
  double get windowHeight => _getDouble('windowHeight', 0);
  double get windowX => _getDouble('windowX', 0);
  double get windowY => _getDouble('windowY', 0);

  Future<void> setWindowGeometry({
    required double width,
    required double height,
    required double x,
    required double y,
  }) async {
    _data['windowWidth'] = width;
    _data['windowHeight'] = height;
    _data['windowX'] = x;
    _data['windowY'] = y;
    await _save();
  }

  int get premiumDaysLeft => _get<int>('premiumDaysLeft', 0);
  Future<void> setPremiumDaysLeft(int v) => _set('premiumDaysLeft', v);

  String get premiumExpiresAt => _get<String>('premiumExpiresAt', '');
  Future<void> setPremiumExpiresAt(String v) => _set('premiumExpiresAt', v);

  String get lastRedeemedCode => _get<String>('lastRedeemedCode', '');
  Future<void> setLastRedeemedCode(String v) => _set('lastRedeemedCode', v);

  // -- data usage --
  String get dataTodayDate => _get<String>('dataTodayDate', '');
  int get dataTodayDown => _get<int>('dataTodayDown', 0);
  int get dataTodayUp => _get<int>('dataTodayUp', 0);
  int get dataTotalDown => _get<int>('dataTotalDown', 0);
  int get dataTotalUp => _get<int>('dataTotalUp', 0);

  Future<void> setDataUsage({
    required String date,
    required int todayDown,
    required int todayUp,
    required int totalDown,
    required int totalUp,
  }) async {
    _data['dataTodayDate'] = date;
    _data['dataTodayDown'] = todayDown;
    _data['dataTodayUp'] = todayUp;
    _data['dataTotalDown'] = totalDown;
    _data['dataTotalUp'] = totalUp;
    await _save();
  }

  // -- free usage --
  String get freeDate => _get<String>('freeDate', '');
  int get freeUsedSeconds => _get<int>('freeUsedSeconds', 0);
  int get freeReportedSeconds => _get<int>('freeReportedSeconds', 0);

  Future<void> setFreeUsage(
      {required String date,
      required int usedSeconds,
      required int reportedSeconds}) async {
    _data['freeDate'] = date;
    _data['freeUsedSeconds'] = usedSeconds;
    _data['freeReportedSeconds'] = reportedSeconds;
    await _save();
  }

  // -- custom servers / subscriptions --
  List<CustomServerEntry> get customServers {
    final v = _data['customServers'];
    if (v is List) {
      return v
          .whereType<Map>()
          .map((e) => CustomServerEntry.fromJson(
              e.map((k, v) => MapEntry(k.toString(), v))))
          .toList();
    }
    return [];
  }

  Future<void> setCustomServers(List<CustomServerEntry> list) async {
    _data['customServers'] = list.map((e) => e.toJson()).toList();
    await _save();
  }

  List<SubscriptionEntry> get subscriptions {
    final v = _data['subscriptions'];
    if (v is List) {
      return v
          .whereType<Map>()
          .map((e) => SubscriptionEntry.fromJson(
              e.map((k, v) => MapEntry(k.toString(), v))))
          .toList();
    }
    return [];
  }

  Future<void> setSubscriptions(List<SubscriptionEntry> list) async {
    _data['subscriptions'] = list.map((e) => e.toJson()).toList();
    await _save();
  }

  List<String> get favorites {
    final v = _data['favorites'];
    if (v is List) return v.map((e) => e.toString()).toList();
    return [];
  }

  Future<void> setFavorites(List<String> v) => _set('favorites', v);

  // -- device id + saved proxy --
  String get deviceId => _get<String>('deviceId', '');
  Future<void> setDeviceId(String v) => _set('deviceId', v);

  /// The user's proxy settings before the app first enabled its own
  /// proxy (restored on disconnect). Null when never saved.
  Map<String, dynamic>? get savedProxy {
    final v = _data['savedProxy'];
    return v is Map<String, dynamic> ? v : null;
  }

  Future<void> setSavedProxy(Map<String, dynamic>? v) => _set('savedProxy', v);
}

// ------------------------------------------------------------------
// Device ID — Windows MachineGuid, stable across reinstalls.
// Backend validation: ^AIO-[A-Z0-9]{16,20}$ — take 20 hex chars.
// ------------------------------------------------------------------

/// Pure derivation (unit-testable): MachineGuid -> backend device ID.
/// Backend validation: ^AIO-[A-Z0-9]{16,20}$ — take 20 hex chars.
String deviceIdFromGuid(String guid) {
  final hex = guid.replaceAll('-', '').toUpperCase();
  if (hex.length < 16) return '';
  return 'AIO-${hex.substring(0, 20)}';
}

Future<String> getOrCreateDeviceId(AppStore store) async {
  final existing = store.deviceId;
  if (RegExp(r'^AIO-[A-Z0-9]{16,20}$').hasMatch(existing)) {
    return existing;
  }
  String? guid;
  if (Platform.isMacOS) {
    guid = await _macHardwareUuid();
  } else {
    try {
      final r = await runPowerShell(
          r"(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography').MachineGuid");
      final text = r.stdout.trim();
      if (text.isNotEmpty) guid = text;
    } catch (_) {}
  }
  String id;
  if (guid != null && guid.isNotEmpty) {
    id = deviceIdFromGuid(guid);
  } else {
    id = '';
  }
  if (id.isEmpty) {
    // Fallback: stored random ID (same shape as Android's fallback).
    final rnd = DateTime.now().microsecondsSinceEpoch.toRadixString(16) +
        (100000 + DateTime.now().millisecond).toString();
    final hex = rnd
        .replaceAll(RegExp(r'[^A-Za-z0-9]'), '')
        .toUpperCase()
        .padRight(20, '0');
    id = 'AIO-${hex.substring(0, 20)}';
  }
  await store.setDeviceId(id);
  return id;
}

/// macOS hardware UUID (IOPlatformUUID) — same UUID shape as the
/// Windows MachineGuid, so deviceIdFromGuid applies unchanged.
Future<String?> _macHardwareUuid() async {
  try {
    final res = await Process.run(
      'ioreg',
      ['-d2', '-c', 'IOPlatformExpertDevice'],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(const Duration(seconds: 10));
    if (res.exitCode != 0) return null;
    final m = RegExp(r'"IOPlatformUUID"\s*=\s*"([^"]+)"')
        .firstMatch(res.stdout as String? ?? '');
    final uuid = m?.group(1)?.trim();
    return (uuid != null && uuid.isNotEmpty) ? uuid : null;
  } catch (_) {
    return null;
  }
}

// ------------------------------------------------------------------
// System proxy (WinINet — the proxy browsers and most apps use).
// No admin needed. Previous settings are saved once and restored
// on disconnect.
// ------------------------------------------------------------------

class ProxySettings {
  final bool enabled;
  final String server; // e.g. "127.0.0.1:10809"
  final String override; // bypass list, e.g. "<local>"
  final String autoConfigUrl;
  const ProxySettings({
    required this.enabled,
    required this.server,
    required this.override,
    required this.autoConfigUrl,
  });
}

Future<ProxySettings?> getCurrentProxy() async {
  if (Platform.isMacOS) return _macCurrentProxy();
  const script = r'''
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
$p = Get-ItemProperty -Path $key
$enable = [int]($p.ProxyEnable)
$server = [string]($p.ProxyServer)
$override = [string]($p.ProxyOverride)
$auto = [string]($p.AutoConfigURL)
Write-Output "$enable|$server|$override|$auto"
''';
  final r = await runPowerShell(script);
  if (!r.ok) return null;
  final parts = r.stdout.trim().split('|');
  if (parts.isEmpty) return null;
  return ProxySettings(
    enabled: parts[0] == '1',
    server: parts.length > 1 ? parts[1] : '',
    override: parts.length > 2 ? parts[2] : '',
    autoConfigUrl: parts.length > 3 ? parts[3] : '',
  );
}

Future<bool> _applyProxy(
    {required bool enable,
    required String server,
    required String override}) async {
  if (Platform.isMacOS) {
    return _macApplyProxy(enable: enable, server: server, override: override);
  }
  final escServer = server.replaceAll("'", "''");
  final escOverride = override.replaceAll("'", "''");
  final script = '''
\$key = 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings'
Set-ItemProperty -Path \$key -Name ProxyEnable -Value ${(enable ? 1 : 0)} -Type DWord
Set-ItemProperty -Path \$key -Name ProxyServer -Value '$escServer' -Type String
Set-ItemProperty -Path \$key -Name ProxyOverride -Value '$escOverride' -Type String
$_kWinInetRefresh
Write-Output "ok"
''';
  final r = await runPowerShell(script);
  return r.ok && r.stdout.contains('ok');
}

/// Enable the app proxy (127.0.0.1:httpPort). Saves the user's
/// previous proxy settings first (once — never overwrites the
/// saved copy with our own values).
Future<bool> enableAppProxy(AppStore store, int httpPort) async {
  if (store.savedProxy == null) {
    final current = await getCurrentProxy();
    if (current != null) {
      await store.setSavedProxy({
        'enabled': current.enabled,
        'server': current.server,
        'override': current.override,
      });
    }
  }
  return _applyProxy(
      enable: true, server: '127.0.0.1:$httpPort', override: '<local>');
}

/// Restore the user's previous proxy settings (or turn the proxy
/// off when they had none). Clears the saved copy afterwards.
Future<bool> restoreUserProxy(AppStore store) async {
  final saved = store.savedProxy;
  bool ok;
  if (saved != null) {
    ok = await _applyProxy(
      enable: saved['enabled'] == true,
      server: (saved['server'] ?? '').toString(),
      override: (saved['override'] ?? '').toString(),
    );
  } else {
    ok = await _applyProxy(enable: false, server: '', override: '');
  }
  await store.setSavedProxy(null);
  return ok;
}

// ------------------------------------------------------------------
// macOS system proxy (networksetup + scutil). Same save/restore
// contract as Windows. networksetup needs admin rights: macOS shows
// the authorization dialog on connect/disconnect (v1 limitation —
// a privileged helper would be needed to avoid the prompt).
// ------------------------------------------------------------------

/// Primary network service name (e.g. "Wi-Fi"): the service on the
/// default route's interface, else the first enabled service.
Future<String?> _macPrimaryService() async {
  try {
    String? iface;
    final route = await Process.run(
      'route',
      ['-n', 'get', 'default'],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(const Duration(seconds: 10));
    if (route.exitCode == 0) {
      iface = RegExp(r'interface:\s*(\S+)')
          .firstMatch(route.stdout as String? ?? '')
          ?.group(1);
    }
    final order = await Process.run(
      'networksetup',
      ['-listnetworkserviceorder'],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(const Duration(seconds: 10));
    if (order.exitCode != 0) return null;
    final text = order.stdout as String? ?? '';
    // "(1) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en0)"
    // Disabled services carry a trailing " *".
    String? firstEnabled;
    for (final m
        in RegExp(r'\(\d+\)\s*(.+)\n\(Hardware Port: [^,]+, Device: (\S+)\)')
            .allMatches(text)) {
      final name = (m.group(1) ?? '').trim();
      final disabled = name.endsWith('*');
      final clean = name.replaceAll(RegExp(r'\s*\*$'), '');
      if (clean.isEmpty) continue;
      firstEnabled ??= disabled ? null : clean;
      if (iface != null && m.group(2) == iface && !disabled) return clean;
    }
    return firstEnabled;
  } catch (_) {
    return null;
  }
}

int? _scutilInt(String text, String key) {
  final m = RegExp('$key\\s*:\\s*(\\d+)').firstMatch(text);
  return m == null ? null : int.tryParse(m.group(1)!);
}

String _scutilString(String text, String key) {
  final m = RegExp('$key\\s*:\\s*(.+)').firstMatch(text);
  return (m?.group(1) ?? '').trim();
}

/// Read the current system proxy via `scutil --proxy` (service
/// independent — it reports the primary interface's proxy).
Future<ProxySettings?> _macCurrentProxy() async {
  try {
    final res = await Process.run(
      'scutil',
      ['--proxy'],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(const Duration(seconds: 10));
    if (res.exitCode != 0) return null;
    final text = res.stdout as String? ?? '';
    final httpOn = _scutilInt(text, 'HTTPEnable') == 1;
    final host = _scutilString(text, 'HTTPProxy');
    final port = _scutilInt(text, 'HTTPPort');
    final server = host.isEmpty ? '' : (port != null ? '$host:$port' : host);
    // ExceptionsList is an array printed one entry per line
    // ("  0 : *.local"). Join with spaces (same shape as Windows).
    final exceptions = <String>[];
    final excBlock =
        RegExp(r'ExceptionsList\s*:\s*<array>\s*\{([^}]*)\}').firstMatch(text);
    if (excBlock != null) {
      for (final m in RegExp(r':\s*(\S+)').allMatches(excBlock.group(1)!)) {
        exceptions.add(m.group(1)!);
      }
    }
    return ProxySettings(
      enabled: httpOn,
      server: server,
      override: exceptions.join(' '),
      autoConfigUrl: _scutilString(text, 'ProxyAutoConfigURLString'),
    );
  } catch (_) {
    return null;
  }
}

/// Apply the proxy on macOS. All networksetup calls run in ONE
/// shell invocation so macOS asks for admin authorization at most
/// once per connect/disconnect.
Future<bool> _macApplyProxy(
    {required bool enable,
    required String server,
    required String override}) async {
  try {
    final service = await _macPrimaryService();
    if (service == null) return false;
    // Bypass list: the Windows "<local>" marker becomes "*.local";
    // localhost + 127.0.0.1 are always bypassed (the core itself
    // lives there), plus the user's own bypass domains.
    final bypass = <String>{'127.0.0.1', 'localhost', '*.local'};
    for (final d in override.split(RegExp(r'\s+'))) {
      if (d.isEmpty) continue;
      bypass.add(d == '<local>' ? '*.local' : d);
    }
    final cmds = <String>[];
    if (enable) {
      final parts = server.split(':');
      final host = parts.isNotEmpty ? parts[0] : '';
      final port = parts.length > 1 ? parts[1] : '';
      if (host.isEmpty || port.isEmpty) return false;
      cmds.add("networksetup -setwebproxy '$service' '$host' '$port'");
      cmds.add("networksetup -setsecurewebproxy '$service' '$host' '$port'");
    }
    cmds.add(
        "networksetup -setproxybypassdomains '$service' ${bypass.map((b) => "'$b'").join(' ')}");
    cmds.add(
        "networksetup -setwebproxystate '$service' ${enable ? 'on' : 'off'}");
    cmds.add(
        "networksetup -setsecurewebproxystate '$service' ${enable ? 'on' : 'off'}");
    final res = await Process.run(
      'sh',
      ['-c', cmds.join(' && ')],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(const Duration(seconds: 30));
    return res.exitCode == 0;
  } catch (_) {
    return false;
  }
}
