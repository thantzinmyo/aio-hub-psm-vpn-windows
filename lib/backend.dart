// Backend API client, server-link parser, V2Ray config builder, ping.
//
// Mirrors the Android v1.5.0 behavior (Api.kt / VpnCore.kt):
//  - The app NEVER calls the server feed directly. The only server
//    source is GET /v1/servers on the Backend, which fetches the
//    feeds server-side and returns links only for servers this
//    device is entitled to (free for everyone, premium for premium
//    devices). Server links live in memory only, never on disk.
//  - Device ID: "AIO-" + 16-20 alphanumerics (backend validation).
//  - Free limit: 2h/day per device, enforced server-side; the app
//    reports free-server seconds to POST /v1/free-usage.
//  - Supported outbounds: VMess, VLESS, Trojan, Shadowsocks, SOCKS,
//    HTTP, Hysteria2. Refused as unsupported (not invalid): TUIC,
//    WireGuard, VLESS Reality, xhttp/httpupgrade, Hysteria2+obfs.

import 'dart:convert';
import 'dart:io';

const String kBackendBaseUrl =
    'https://pzpzzxzwrequtmetzvph.supabase.co/functions/v1/vpn-api';

/// Per-platform user agent so backend logs distinguish the
/// platforms (Windows reports Windows, macOS reports macOS).
final String kUserAgent =
    Platform.isMacOS ? 'AIOHUBPSM/1.0 (macOS)' : 'AIOHUBPSM/1.0 (Windows)';
const int kFreeDailyLimitSeconds = 7200;

/// App version (keep in sync with pubspec.yaml). The in-app update
/// check compares the manifest versionCode against this.
const String kAppVersionName = '1.1.0';
const int kAppVersionCode = 3;
const int kSocksPort = 10808;
const int kHttpPort = 10809;
const int kApiPort = 18080;

// ------------------------------------------------------------------
// Models
// ------------------------------------------------------------------

class ServerInfo {
  final String name;
  final String country;
  final String protocol;
  final bool free;
  final bool locked;
  final String link;

  const ServerInfo({
    required this.name,
    required this.country,
    required this.protocol,
    required this.free,
    required this.locked,
    required this.link,
  });

  factory ServerInfo.fromJson(Map<String, dynamic> j) => ServerInfo(
        name: (j['name'] ?? '').toString(),
        country: (j['country'] ?? '').toString(),
        protocol: (j['protocol'] ?? '').toString().toLowerCase(),
        free: j['free'] == true,
        locked: j['locked'] == true,
        link: (j['link'] ?? '').toString(),
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'country': country,
        'protocol': protocol,
        'free': free,
        'locked': locked,
        'link': link,
      };
}

class StatusInfo {
  final bool isPremium;
  final String? expiresAt;
  final int daysLeft;
  final int freeUsedSeconds;
  final int freeRemainingSeconds;

  const StatusInfo({
    required this.isPremium,
    required this.expiresAt,
    required this.daysLeft,
    required this.freeUsedSeconds,
    required this.freeRemainingSeconds,
  });

  factory StatusInfo.fromJson(Map<String, dynamic> j) => StatusInfo(
        isPremium: j['is_premium'] == true,
        expiresAt: (j['expires_at'] as String?)?.isEmpty == true
            ? null
            : j['expires_at'] as String?,
        daysLeft: (j['days_left'] as num?)?.toInt() ?? 0,
        freeUsedSeconds: (j['free_used_seconds'] as num?)?.toInt() ?? 0,
        freeRemainingSeconds: (j['free_remaining_seconds'] as num?)?.toInt() ??
            kFreeDailyLimitSeconds,
      );
}

class RedeemResult {
  final bool ok;
  final int daysLeft;
  final String? expiresAt;
  final String message;

  const RedeemResult({
    required this.ok,
    required this.daysLeft,
    required this.expiresAt,
    required this.message,
  });
}

class UpdateInfo {
  final int versionCode;
  final String versionName;
  final String downloadUrl;
  final bool forceUpdate;
  final List<String> notes;
  final String sha256;

  const UpdateInfo({
    required this.versionCode,
    required this.versionName,
    required this.downloadUrl,
    required this.forceUpdate,
    required this.notes,
    required this.sha256,
  });

  factory UpdateInfo.fromJson(Map<String, dynamic> j) => UpdateInfo(
        versionCode: (j['versionCode'] as num?)?.toInt() ?? 0,
        versionName: (j['versionName'] ?? '').toString(),
        downloadUrl: (j['apkUrl'] ?? j['downloadUrl'] ?? '').toString(),
        forceUpdate: j['forceUpdate'] == true,
        notes: ((j['notes'] as List?) ?? []).map((e) => e.toString()).toList(),
        sha256: (j['sha256'] ?? '').toString(),
      );
}

// ------------------------------------------------------------------
// API client (dart:io HttpClient so we can route through the local
// V2Ray HTTP inbound while the VPN is connected — Dart's fetch does
// not read the Windows system proxy, exactly like Android's
// vpnAwareProxySelector problem).
// ------------------------------------------------------------------

class ApiClient {
  /// Set by the VPN manager: true while the tunnel is up, so backend
  /// calls go through the local HTTP proxy (127.0.0.1:10809) instead
  /// of direct (which would loop through the TUN / fail).
  static bool useLocalProxy = false;

  static HttpClient _client() {
    final c = HttpClient();
    c.connectionTimeout = const Duration(seconds: 15);
    // NOTE: no certificate pinning on Windows yet (Android pins the
    // GTS WE1 intermediate). Default system trust applies; pinning
    // is a known gap to close before a public release.
    c.findProxy = (Uri uri) {
      if (useLocalProxy) return 'PROXY 127.0.0.1:$kHttpPort';
      return 'DIRECT';
    };
    return c;
  }

  static Future<Map<String, dynamic>?> _getJson(String path) async {
    try {
      final client = _client();
      try {
        final req = await client.getUrl(Uri.parse('$kBackendBaseUrl$path'));
        req.headers.set('User-Agent', kUserAgent);
        final res = await req.close().timeout(const Duration(seconds: 20));
        final body = await res.transform(utf8.decoder).join();
        if (body.isEmpty) return null;
        final decoded = jsonDecode(body);
        return decoded is Map<String, dynamic> ? decoded : null;
      } finally {
        client.close();
      }
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> _postJson(
      String path, Map<String, dynamic> body) async {
    try {
      final client = _client();
      try {
        final req = await client.postUrl(Uri.parse('$kBackendBaseUrl$path'));
        req.headers.set('User-Agent', kUserAgent);
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
        final res = await req.close().timeout(const Duration(seconds: 20));
        final text = await res.transform(utf8.decoder).join();
        if (text.isEmpty) return null;
        final decoded = jsonDecode(text);
        return decoded is Map<String, dynamic> ? decoded : null;
      } finally {
        client.close();
      }
    } catch (_) {
      return null;
    }
  }

  static Future<List<ServerInfo>?> getServers(String deviceId) async {
    final j = await _getJson(
        '/v1/servers?device_id=${Uri.encodeComponent(deviceId)}');
    if (j == null || j['ok'] != true) return null;
    final list = (j['servers'] as List?) ?? [];
    final servers = list
        .whereType<Map>()
        .map((e) =>
            ServerInfo.fromJson(e.map((k, v) => MapEntry(k.toString(), v))))
        .toList();
    return servers;
  }

  static Future<StatusInfo?> getStatus(String deviceId) async {
    final date = DateTime.now().toLocal().toIso8601String().substring(0, 10);
    final j = await _getJson(
        '/v1/status/${Uri.encodeComponent(deviceId)}?date=$date');
    if (j == null || j['ok'] != true) return null;
    return StatusInfo.fromJson(j);
  }

  static Future<RedeemResult> redeem(String code, String deviceId) async {
    final j =
        await _postJson('/v1/redeem', {'code': code, 'device_id': deviceId});
    if (j == null) {
      return const RedeemResult(
          ok: false, daysLeft: 0, expiresAt: null, message: 'network');
    }
    if (j['ok'] == true) {
      return RedeemResult(
        ok: true,
        daysLeft: (j['days_left'] as num?)?.toInt() ?? 0,
        expiresAt: j['expires_at'] as String?,
        message: '',
      );
    }
    return RedeemResult(
      ok: false,
      daysLeft: 0,
      expiresAt: null,
      message: (j['message_my'] ?? j['error'] ?? 'redeem_failed').toString(),
    );
  }

  /// Report seconds spent connected to a FREE server. Best-effort:
  /// failures are silent and never block anything.
  static Future<void> reportFreeUsage(
      String deviceId, String date, int seconds) async {
    if (seconds <= 0) return;
    await _postJson('/v1/free-usage',
        {'device_id': deviceId, 'date': date, 'seconds': seconds});
  }

  /// Quietly tell the Admin a key/sub was added (name + device +
  /// time, plus the full value — same as Android v1.3.2).
  static Future<void> reportKey(
      String deviceId, String keyName, String kind, String keyValue) async {
    await _postJson('/v1/key-report', {
      'device_id': deviceId,
      'key_name': keyName,
      'kind': kind,
      'key_value': keyValue,
    });
  }

  /// Windows update manifest (separate from Android's update.json).
  /// Fetched directly from the Windows repo's raw update.json.
  static Future<UpdateInfo?> getWindowsUpdate() async {
    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 15);
      try {
        final req = await client.getUrl(Uri.parse(
            'https://raw.githubusercontent.com/thantzinmyo/aio-hub-psm-vpn-windows/main/update.json'));
        req.headers.set('User-Agent', kUserAgent);
        final res = await req.close().timeout(const Duration(seconds: 20));
        final body = await res.transform(utf8.decoder).join();
        if (body.isEmpty) return null;
        final j = jsonDecode(body);
        if (j is! Map<String, dynamic>) return null;
        return UpdateInfo.fromJson(j);
      } finally {
        client.close();
      }
    } catch (_) {
      return null;
    }
  }

  /// macOS update manifest (separate from Windows' update.json).
  /// Fetched directly from the repo's raw mac-update.json.
  static Future<UpdateInfo?> getMacUpdate() async {
    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 15);
      try {
        final req = await client.getUrl(Uri.parse(
            'https://raw.githubusercontent.com/thantzinmyo/aio-hub-psm-vpn-windows/main/mac-update.json'));
        req.headers.set('User-Agent', kUserAgent);
        final res = await req.close().timeout(const Duration(seconds: 20));
        final body = await res.transform(utf8.decoder).join();
        if (body.isEmpty) return null;
        final j = jsonDecode(body);
        if (j is! Map<String, dynamic>) return null;
        return UpdateInfo.fromJson(j);
      } finally {
        client.close();
      }
    } catch (_) {
      return null;
    }
  }
}

// ------------------------------------------------------------------
// Server link parser
// ------------------------------------------------------------------

String? _decodeBase64Text(String input) {
  try {
    var s = input.trim().replaceAll(' ', '').replaceAll('\n', '');
    s = s.replaceAll('-', '+').replaceAll('_', '/');
    while (s.length % 4 != 0) {
      s += '=';
    }
    return utf8.decode(base64Decode(s));
  } catch (_) {
    return null;
  }
}

/// Decode one percent-encoded component leniently: a stray raw `%`
/// (unencoded in the link) must not kill the whole link — fall back
/// to the raw text for that value.
String _decodeComponentLenient(String s) {
  try {
    return Uri.decodeComponent(s);
  } catch (_) {
    return s;
  }
}

Map<String, String> _queryParams(String query) {
  if (query.isEmpty) return {};
  final out = <String, String>{};
  for (final part in query.split('&')) {
    final idx = part.indexOf('=');
    if (idx < 0) continue;
    out[_decodeComponentLenient(part.substring(0, idx))] =
        _decodeComponentLenient(part.substring(idx + 1));
  }
  return out;
}

/// Parse an int that may be a JSON number OR a numeric string
/// (some VMess generators emit "port": "443" / "aid": "0").
int _parseIntTolerant(dynamic value, int fallback) {
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? fallback;
  return fallback;
}

bool _paramBool(Map<String, String> p, List<String> names) =>
    names.any((n) => ['1', 'true', 'yes'].contains(p[n]?.toLowerCase()));

sealed class ParsedServer {
  String get address;
  int get port;
}

class VmessServer implements ParsedServer {
  @override
  final String address;
  @override
  final int port;
  final String uuid;
  final int alterId;
  final String network; // tcp | ws | grpc
  final String host;
  final String path;
  final bool tls;
  VmessServer({
    required this.address,
    required this.port,
    required this.uuid,
    required this.alterId,
    required this.network,
    required this.host,
    required this.path,
    required this.tls,
  });
}

class ShadowsocksServer implements ParsedServer {
  @override
  final String address;
  @override
  final int port;
  final String method;
  final String password;
  ShadowsocksServer({
    required this.address,
    required this.port,
    required this.method,
    required this.password,
  });
}

class TrojanServer implements ParsedServer {
  @override
  final String address;
  @override
  final int port;
  final String password;
  final String sni;
  TrojanServer({
    required this.address,
    required this.port,
    required this.password,
    required this.sni,
  });
}

class VlessServer implements ParsedServer {
  @override
  final String address;
  @override
  final int port;
  final String uuid;
  final String network; // tcp | ws | grpc
  final bool tls;
  final String sni;
  final List<String> alpn;
  final String host;
  final String path;
  final String serviceName;
  final String authority;
  final String flow;
  VlessServer({
    required this.address,
    required this.port,
    required this.uuid,
    required this.network,
    required this.tls,
    required this.sni,
    required this.alpn,
    required this.host,
    required this.path,
    required this.serviceName,
    required this.authority,
    required this.flow,
  });
}

class Hysteria2Server implements ParsedServer {
  @override
  final String address;
  @override
  final int port;
  final String password;
  final String sni;
  final bool insecure;
  final String pinSha256;
  final int upMbps;
  final int downMbps;
  final List<String> alpn;
  Hysteria2Server({
    required this.address,
    required this.port,
    required this.password,
    required this.sni,
    required this.insecure,
    required this.pinSha256,
    required this.upMbps,
    required this.downMbps,
    required this.alpn,
  });
}

class SocksServer implements ParsedServer {
  @override
  final String address;
  @override
  final int port;
  final String username;
  final String password;
  SocksServer({
    required this.address,
    required this.port,
    required this.username,
    required this.password,
  });
}

class HttpServer implements ParsedServer {
  @override
  final String address;
  @override
  final int port;
  final String username;
  final String password;
  HttpServer({
    required this.address,
    required this.port,
    required this.username,
    required this.password,
  });
}

class LinkParser {
  static ParsedServer? parse(String link) {
    final raw = link.trim();
    if (raw.startsWith('vless://')) return _parseVless(raw.substring(8));
    if (raw.startsWith('vmess://')) return _parseVmess(raw.substring(8));
    if (raw.startsWith('ss://')) return _parseSs(raw.substring(5));
    if (raw.startsWith('trojan://') || raw.startsWith('vtrojan://')) {
      return _parseTrojan(raw.substring(raw.indexOf('://') + 3));
    }
    if (raw.startsWith('hysteria2://') || raw.startsWith('hy2://')) {
      return _parseHysteria2(raw.substring(raw.indexOf('://') + 3));
    }
    if (raw.startsWith('socks://') || raw.startsWith('socks5://')) {
      return _parseSocks(raw.substring(raw.indexOf('://') + 3));
    }
    if (raw.startsWith('http://')) return _parseHttp(raw.substring(7));
    return null;
  }

  /// True when the link names a protocol the V2Ray core genuinely
  /// cannot do (as opposed to a malformed link).
  static bool isUnsupportedProtocol(String link) {
    final raw = link.trim();
    if (raw.startsWith('tuic://') ||
        raw.startsWith('wireguard://') ||
        raw.startsWith('wg://')) {
      return true;
    }
    try {
      if (raw.startsWith('vless://')) {
        final uri = Uri.parse(raw);
        final p = _queryParams(uri.query);
        // REALITY is NOT in v2ray-core v5.53.0 (verified against the
        // v5.53.0 source: zero "reality" hits in the whole tree, no
        // realitySettings key in the JSON loader) — the official core
        // cannot speak it, so it stays unsupported. (Xray-only.)
        if (p['security']?.toLowerCase() == 'reality' ||
            ['xhttp', 'httpupgrade'].contains(p['type']?.toLowerCase())) {
          return true;
        }
        // xtls-rprx-vision (or any flow) requires TLS — a link that
        // asks for a flow with security=none is contradictory and
        // the core rejects the config at startup.
        final flow = (p['flow'] ?? '').toLowerCase();
        if (flow.isNotEmpty && (p['security'] ?? '').toLowerCase() == 'none') {
          return true;
        }
        return false;
      }
      if (raw.startsWith('vmess://')) {
        final text = _decodeBase64Text(raw.substring(8));
        if (text == null) return false;
        final j = jsonDecode(text) as Map<String, dynamic>;
        return ['xhttp', 'httpupgrade']
            .contains((j['net'] ?? 'tcp').toString().toLowerCase());
      }
      if (raw.startsWith('hysteria2://') || raw.startsWith('hy2://')) {
        final uri =
            Uri.parse('hysteria2://${raw.substring(raw.indexOf('://') + 3)}');
        return _queryParams(uri.query)['obfs']?.toLowerCase() == 'salamander';
      }
    } catch (_) {
      return false;
    }
    return false;
  }

  static VmessServer? _parseVmess(String b64) {
    try {
      final text = _decodeBase64Text(b64);
      if (text == null) return null;
      final j = jsonDecode(text) as Map<String, dynamic>;
      final net = (j['net'] ?? 'tcp').toString().toLowerCase();
      if (net == 'xhttp' || net == 'httpupgrade') return null;
      final address = (j['add'] ?? '').toString().trim();
      final uuid = (j['id'] ?? '').toString().trim();
      // A link with no address / id can never connect — fail here
      // with a clean 'invalid key' instead of killing the core.
      if (address.isEmpty || uuid.isEmpty) return null;
      final port = _parseIntTolerant(j['port'], 443);
      if (port < 1 || port > 65535) return null;
      final tlsRaw = j['tls'];
      final tls = tlsRaw is bool
          ? tlsRaw
          : tlsRaw.toString().toLowerCase() == 'tls' ||
              tlsRaw.toString().toLowerCase() == 'true';
      return VmessServer(
        address: address,
        port: port,
        uuid: uuid,
        alterId: _parseIntTolerant(j['aid'], 0),
        network: net,
        host: (j['host'] ?? '').toString(),
        path: (j['path'] ?? '').toString(),
        tls: tls,
      );
    } catch (_) {
      return null;
    }
  }

  static VlessServer? _parseVless(String rest) {
    try {
      final uri = Uri.parse('vless://$rest');
      final uuid = uri.userInfo;
      if (uuid.isEmpty) return null;
      final host = uri.host;
      if (host.isEmpty) return null;
      final p = _queryParams(uri.query);
      final security = (p['security'] ?? '').toLowerCase();
      // REALITY: not in v2ray-core v5.53.0 (see isUnsupportedProtocol)
      // — a config with security=reality would load with NO security
      // applied, so refuse the link instead of building it.
      if (security == 'reality') return null;
      final type = (p['type'] ?? '').toLowerCase();
      if (type == 'xhttp' || type == 'httpupgrade') return null;
      final flow = p['flow'] ?? '';
      // A flow (xtls-rprx-vision) requires TLS — with security=none
      // the core rejects the whole config at startup, so treat the
      // link as unsupported instead of building a doomed config.
      if (flow.isNotEmpty && security == 'none') return null;
      final network = type == 'ws'
          ? 'ws'
          : type == 'grpc'
              ? 'grpc'
              : 'tcp';
      return VlessServer(
        address: host,
        port: uri.hasPort ? uri.port : 443,
        uuid: uuid,
        network: network,
        tls: security != 'none',
        sni: (p['sni'] ?? '').isNotEmpty ? p['sni']! : host,
        alpn: (p['alpn'] ?? '')
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(),
        host: p['host'] ?? '',
        path: p['path'] ?? '',
        serviceName: p['serviceName'] ?? '',
        authority: p['authority'] ?? '',
        flow: p['flow'] ?? '',
      );
    } catch (_) {
      return null;
    }
  }

  static ShadowsocksServer? _parseSs(String rest) {
    try {
      final noFragment = rest.split('#').first;
      String userinfo;
      String hostport;
      if (noFragment.contains('@')) {
        final idx = noFragment.lastIndexOf('@');
        userinfo = noFragment.substring(0, idx);
        hostport = noFragment.substring(idx + 1);
      } else {
        final decoded = _decodeBase64Text(noFragment);
        if (decoded == null) return null;
        final at = decoded.lastIndexOf('@');
        if (at < 0) return null;
        userinfo = decoded.substring(0, at);
        hostport = decoded.substring(at + 1);
      }
      final clearUserinfo = _decodeBase64Text(userinfo) ?? userinfo;
      final colon = clearUserinfo.indexOf(':');
      if (colon < 0) return null;
      final method = clearUserinfo.substring(0, colon);
      final password = clearUserinfo.substring(colon + 1);
      final host = hostport.split(':').first;
      // Strip any path/query after the port (?plugin=... on some links).
      final portStr = hostport.contains(':')
          ? hostport
              .substring(hostport.indexOf(':') + 1)
              .split('/')
              .first
              .split('?')
              .first
              .split('#')
              .first
          : '0';
      final port = int.tryParse(portStr) ?? 0;
      if (host.isEmpty || port == 0) return null;
      return ShadowsocksServer(
          address: host, port: port, method: method, password: password);
    } catch (_) {
      return null;
    }
  }

  static TrojanServer? _parseTrojan(String rest) {
    try {
      final uri = Uri.parse('trojan://$rest');
      if (uri.userInfo.isEmpty || uri.host.isEmpty) return null;
      final p = _queryParams(uri.query);
      return TrojanServer(
        address: uri.host,
        port: uri.hasPort ? uri.port : 443,
        password: uri.userInfo,
        sni: (p['sni'] ?? '').isNotEmpty ? p['sni']! : uri.host,
      );
    } catch (_) {
      return null;
    }
  }

  static Hysteria2Server? _parseHysteria2(String rest) {
    try {
      final uri = Uri.parse('hysteria2://$rest');
      final password = uri.userInfo;
      if (password.isEmpty || uri.host.isEmpty) return null;
      final p = _queryParams(uri.query);
      if (p['obfs']?.toLowerCase() == 'salamander') return null;
      return Hysteria2Server(
        address: uri.host,
        port: uri.hasPort ? uri.port : 443,
        password: password,
        sni: (p['sni'] ?? '').isNotEmpty ? p['sni']! : uri.host,
        insecure:
            _paramBool(p, ['insecure', 'allow_insecure', 'allowInsecure']),
        pinSha256: p['pinSHA256'] ?? '',
        upMbps: int.tryParse(p['upmbps'] ?? '') ?? 0,
        downMbps: int.tryParse(p['downmbps'] ?? '') ?? 0,
        alpn: (p['alpn'] ?? '')
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(),
      );
    } catch (_) {
      return null;
    }
  }

  static SocksServer? _parseSocks(String rest) {
    try {
      final uri = Uri.parse('socks://$rest');
      if (uri.host.isEmpty) return null;
      final userinfo = uri.userInfo;
      final colon = userinfo.indexOf(':');
      return SocksServer(
        address: uri.host,
        port: uri.hasPort ? uri.port : 1080,
        username: colon >= 0
            ? Uri.decodeComponent(userinfo.substring(0, colon))
            : userinfo,
        password: colon >= 0
            ? Uri.decodeComponent(userinfo.substring(colon + 1))
            : '',
      );
    } catch (_) {
      return null;
    }
  }

  static HttpServer? _parseHttp(String rest) {
    try {
      final uri = Uri.parse('http://$rest');
      if (uri.host.isEmpty) return null;
      final userinfo = uri.userInfo;
      final colon = userinfo.indexOf(':');
      return HttpServer(
        address: uri.host,
        port: uri.hasPort ? uri.port : 8080,
        username: colon >= 0
            ? Uri.decodeComponent(userinfo.substring(0, colon))
            : userinfo,
        password: colon >= 0
            ? Uri.decodeComponent(userinfo.substring(colon + 1))
            : '',
      );
    } catch (_) {
      return null;
    }
  }

  /// Display name for a pasted link, e.g. "US · VMess".
  static String displayName(String link) {
    final raw = link.trim();
    String proto = '';
    if (raw.startsWith('vless://')) proto = 'VLESS';
    if (raw.startsWith('vmess://')) proto = 'VMess';
    if (raw.startsWith('ss://')) proto = 'SS';
    if (raw.startsWith('trojan://')) proto = 'Trojan';
    if (raw.startsWith('hysteria2://') || raw.startsWith('hy2://')) {
      proto = 'Hysteria2';
    }
    if (raw.startsWith('socks://') || raw.startsWith('socks5://')) {
      proto = 'SOCKS';
    }
    if (raw.startsWith('http://')) proto = 'HTTP';
    // Fragment (#name) when the link carries one.
    final frag =
        raw.contains('#') ? Uri.decodeComponent(raw.split('#').last) : '';
    if (frag.isNotEmpty) return frag;
    final parsed = parse(raw);
    if (parsed != null) return '${parsed.address} · $proto';
    return proto.isEmpty ? 'Custom Server' : proto;
  }
}

// ------------------------------------------------------------------
// V2Ray config builder (v4 JSON — the format v2ray.exe loads).
// Same structure as Android: SOCKS 10808 + HTTP 10809 inbounds,
// proxy/direct/block outbounds, geoip:private + geosite:private
// routed direct, everything else through the proxy, mux except
// xtls-rprx-vision. Plus a stats + API inbound so `v2ray api` can
// query traffic stats for the data-usage display.
// ------------------------------------------------------------------

class V2RayConfig {
  static String build(ParsedServer server, List<String> dnsServers,
      {List<String> bypassDomains = const [],
      bool adsBlocker = false,
      List<String> adsAllowDomains = const [],
      List<String> adsBlockDomains = const []}) {
    final outbound = _outbound(server);
    final rules = <Map<String, dynamic>>[];
    // The v2ray API (StatsService) needs its own routing rule:
    // api inbound -> api outbound (handled internally by the core).
    rules.add({
      'type': 'field',
      'inboundTag': ['api'],
      'outboundTag': 'api',
    });
    // Ads Blocker (Premium, Android v1.7.0 parity). Rule order:
    // allowlist -> proxy FIRST (video-site detector/player domains
    // must never be blocked), then the supplement block list, then
    // the big geosite category, then the normal bypass/private/
    // proxy rules below. When OFF none of these rules (and no
    // sniffing) are emitted — the config is byte-equivalent to
    // the pre-Ads-Blocker builder.
    if (adsBlocker) {
      List<String> domainRules(List<String> domains) => domains
          .map((d) => d.trim().toLowerCase())
          .where((d) => d.isNotEmpty)
          .map((d) => d.startsWith('domain:') ? d : 'domain:$d')
          .toList();
      final allow = domainRules(adsAllowDomains);
      if (allow.isNotEmpty) {
        rules.add({
          'type': 'field',
          'domain': allow,
          'outboundTag': 'proxy',
        });
      }
      final block = domainRules(adsBlockDomains);
      if (block.isNotEmpty) {
        rules.add({
          'type': 'field',
          'domain': block,
          'outboundTag': 'block',
        });
      }
      rules.add({
        'type': 'field',
        'domain': ['geosite:category-ads-all'],
        'outboundTag': 'block',
      });
    }
    // Split-tunnel bypass: these domains / IPs go direct.
    if (bypassDomains.isNotEmpty) {
      rules.add({
        'type': 'field',
        'domain': bypassDomains,
        'outboundTag': 'direct',
      });
    }
    rules.addAll([
      {
        'type': 'field',
        'ip': ['geoip:private'],
        'outboundTag': 'direct',
      },
      {
        'type': 'field',
        'domain': ['geosite:private'],
        'outboundTag': 'direct',
      },
      {
        'type': 'field',
        'port': '0-65535',
        'outboundTag': 'proxy',
      },
    ]);
    final config = {
      'log': {'loglevel': 'warning'},
      'stats': {},
      'api': {
        'tag': 'api',
        'services': ['StatsService'],
      },
      'policy': {
        'levels': {
          '0': {
            'statsOutboundUplink': true,
            'statsOutboundDownlink': true,
          }
        }
      },
      'inbounds': [
        {
          'port': kSocksPort,
          'protocol': 'socks',
          'settings': {'auth': 'noauth', 'udp': true},
          'tag': 'socks-in',
          // Sniffing lets the router see the real domain behind
          // an IP connection (TLS SNI / HTTP Host / QUIC) so the
          // Ads Blocker rules can match. Ads Blocker only.
          if (adsBlocker)
            'sniffing': {
              'enabled': true,
              'destOverride': ['http', 'tls', 'quic'],
            },
        },
        {
          'port': kHttpPort,
          'protocol': 'http',
          'settings': {},
          'tag': 'http-in',
          if (adsBlocker)
            'sniffing': {
              'enabled': true,
              'destOverride': ['http', 'tls', 'quic'],
            },
        },
        {
          // v2ray API (gRPC) for `v2ray api` stats queries.
          'port': kApiPort,
          'listen': '127.0.0.1',
          'protocol': 'dokodemo-door',
          'settings': {'address': '127.0.0.1'},
          'tag': 'api',
        },
      ],
      'outbounds': [
        outbound,
        {'protocol': 'freedom', 'tag': 'direct'},
        {'protocol': 'blackhole', 'tag': 'block'},
      ],
      'routing': {'rules': rules},
      'dns': {
        'servers': dnsServers.isEmpty ? ['8.8.8.8', '1.1.1.1'] : dnsServers,
      },
    };
    return jsonEncode(config);
  }

  static Map<String, dynamic> _mux() => {
        'enabled': true,
        'concurrency': 8,
      };

  static Map<String, dynamic> _tlsSettings(String serverName,
      {List<String> alpn = const [],
      bool allowInsecure = false,
      String pinSha256 = ''}) {
    final m = <String, dynamic>{
      'serverName': serverName,
      'allowInsecure': allowInsecure,
    };
    if (alpn.isNotEmpty) m['alpn'] = alpn;
    if (pinSha256.isNotEmpty) {
      m['pinnedPeerCertificateChainSha256'] = [pinSha256];
    }
    return m;
  }

  static Map<String, dynamic> _streamSettings({
    required String network,
    required String security,
    Map<String, dynamic>? tls,
    String wsHost = '',
    String wsPath = '',
    String grpcServiceName = '',
    Map<String, dynamic>? hy2,
  }) {
    final m = <String, dynamic>{
      'network': network,
      'security': security,
    };
    if (tls != null) m['tlsSettings'] = tls;
    if (network == 'ws') {
      m['wsSettings'] = {
        'path': wsPath.isEmpty ? '/' : wsPath,
        'headers': {'Host': wsHost},
      };
    }
    if (network == 'grpc') {
      m['grpcSettings'] = {'serviceName': grpcServiceName};
    }
    if (hy2 != null) m['hy2Settings'] = hy2;
    return m;
  }

  static Map<String, dynamic> _outbound(ParsedServer s) {
    if (s is VmessServer) {
      final network =
          ['tcp', 'ws', 'grpc'].contains(s.network) ? s.network : 'tcp';
      return {
        'protocol': 'vmess',
        'settings': {
          'vnext': [
            {
              'address': s.address,
              'port': s.port,
              'users': [
                {
                  'id': s.uuid,
                  'alterId': s.alterId,
                  'security': 'auto',
                }
              ],
            }
          ],
        },
        'streamSettings': _streamSettings(
          network: network,
          security: s.tls ? 'tls' : 'none',
          tls: s.tls ? _tlsSettings(s.host.isEmpty ? s.address : s.host) : null,
          wsHost: s.host.isEmpty ? s.address : s.host,
          wsPath: s.path,
        ),
        'mux': _mux(),
        'tag': 'proxy',
      };
    }
    if (s is ShadowsocksServer) {
      return {
        'protocol': 'shadowsocks',
        'settings': {
          'servers': [
            {
              'address': s.address,
              'port': s.port,
              'method': s.method,
              'password': s.password,
            }
          ],
        },
        'streamSettings': {'network': 'tcp'},
        'mux': _mux(),
        'tag': 'proxy',
      };
    }
    if (s is TrojanServer) {
      return {
        'protocol': 'trojan',
        'settings': {
          'servers': [
            {
              'address': s.address,
              'port': s.port,
              'password': s.password,
            }
          ],
        },
        'streamSettings': _streamSettings(
          network: 'tcp',
          security: 'tls',
          tls: _tlsSettings(s.sni),
        ),
        'mux': _mux(),
        'tag': 'proxy',
      };
    }
    if (s is VlessServer) {
      final useMux = s.flow.toLowerCase() != 'xtls-rprx-vision';
      final user = <String, dynamic>{
        'id': s.uuid,
        'encryption': 'none',
      };
      if (s.flow.isNotEmpty) user['flow'] = s.flow;
      final m = <String, dynamic>{
        'protocol': 'vless',
        'settings': {
          'vnext': [
            {
              'address': s.address,
              'port': s.port,
              'users': [user],
            }
          ],
        },
        'streamSettings': _streamSettings(
          network: s.network,
          security: s.tls ? 'tls' : 'none',
          tls: s.tls
              ? _tlsSettings(s.sni.isEmpty ? s.address : s.sni, alpn: s.alpn)
              : null,
          wsHost: s.host.isEmpty ? s.address : s.host,
          wsPath: s.path,
          grpcServiceName: s.serviceName,
        ),
        'tag': 'proxy',
      };
      if (useMux) m['mux'] = _mux();
      return m;
    }
    if (s is Hysteria2Server) {
      final hy2 = <String, dynamic>{
        'password': s.password,
        'use_udp_extension': true,
      };
      if (s.upMbps > 0 || s.downMbps > 0) {
        hy2['congestion'] = {
          'type': 'bbr',
          'up_mbps': s.upMbps,
          'down_mbps': s.downMbps,
        };
      }
      return {
        'protocol': 'hysteria2',
        'settings': {
          'servers': [
            {'address': s.address, 'port': s.port}
          ],
        },
        'streamSettings': _streamSettings(
          network: 'hysteria2',
          security: 'tls',
          tls: _tlsSettings(
            s.sni.isEmpty ? s.address : s.sni,
            alpn: s.alpn.isEmpty ? ['h3'] : s.alpn,
            allowInsecure: s.insecure,
            pinSha256: s.pinSha256,
          ),
          hy2: hy2,
        ),
        'tag': 'proxy',
      };
    }
    if (s is SocksServer) {
      final server = <String, dynamic>{
        'address': s.address,
        'port': s.port,
      };
      if (s.username.isNotEmpty) {
        server['users'] = [
          {'user': s.username, 'pass': s.password}
        ];
      }
      return {
        'protocol': 'socks',
        'settings': {
          'servers': [server],
          'version': '5',
        },
        'streamSettings': {'network': 'tcp'},
        'tag': 'proxy',
      };
    }
    if (s is HttpServer) {
      final server = <String, dynamic>{
        'address': s.address,
        'port': s.port,
      };
      if (s.username.isNotEmpty) {
        server['users'] = [
          {'user': s.username, 'pass': s.password}
        ];
      }
      return {
        'protocol': 'http',
        'settings': {
          'servers': [server],
        },
        'streamSettings': {'network': 'tcp'},
        'tag': 'proxy',
      };
    }
    throw ArgumentError('unknown server type');
  }
}

// ------------------------------------------------------------------
// Ping — TCP connect latency (ms), -1 on failure. Same approach as
// Android's PingTester (no ICMP / raw socket needed).
// ------------------------------------------------------------------

Future<int> pingTcp(String address, int port, {int timeoutMs = 3000}) async {
  if (address.isEmpty || port <= 0) return -1;
  final sw = Stopwatch()..start();
  try {
    final socket = await Socket.connect(address, port,
        timeout: Duration(milliseconds: timeoutMs));
    socket.destroy();
    return sw.elapsedMilliseconds;
  } catch (_) {
    return -1;
  }
}

Future<Map<String, int>> pingAll(
    List<({String name, String address, int port})> targets) async {
  final results = await Future.wait(targets.map((t) async {
    final ms = await pingTcp(t.address, t.port);
    return MapEntry(t.name, ms);
  }));
  return Map.fromEntries(results);
}
