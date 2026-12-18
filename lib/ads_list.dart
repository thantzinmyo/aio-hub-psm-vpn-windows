// Ads Blocker list auto-update (Premium, Android v1.7.0 parity).
//
// The backend serves a Loyalsoldier geosite.dat (216k-entry
// category-ads-all; the official v2ray-core zip's geosite.dat
// carries only a small subset) plus a small supplement.json (allow/block domain suffixes
// for video sites whose ad-detector/player domains must never be
// blocked, and known pop-under networks the big list misses):
//
//   GET /v1/ads-list                 -> metadata (version, files)
//   GET /v1/ads-list/file/<name>     -> geosite-<hash>.dat.gz /
//                                       supplement.json
//
// Files land in <appSupport>/ads/ (geosite.dat, supplement.json,
// meta.json) after SHA-256 verification (both the gzip and the
// decoded bytes for geosite). Any failure keeps whatever is
// already on disk — ultimately the copy CI stages beside the core
// binary — and never blocks connecting. The big geosite file is
// checked at most weekly (first download immediate), the small
// supplement at most daily; last-check times live in AppStore.
//
// When an updated geosite.dat exists, the core is pointed at the
// ads folder with V2RAY_LOCATION_ASSET (geoip.dat is copied there
// too, since the asset dir replaces the binary dir for BOTH geo
// files). No admin rights needed: everything is per-user.

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import 'backend.dart';
import 'system.dart';

/// Bundled fallback allow list (video detector/player domains +
/// our own sites). The backend supplement replaces this when it
/// has been downloaded; keep in sync with the backend seed.
const List<String> kBundledAdsAllowDomains = [
  'aiohubpsm.app',
  'github.com',
  'githubusercontent.com',
  'blockadsnot.com',
  'javplayer.org',
  'f4scdn.com',
  'f4stream.com',
  'f4splay.vip',
  'playmogo.com',
  'doodcdn.io',
  'imggle.net',
  'dmm.co.jp',
  'stripst.com',
  'strpst.com',
  'jwpcdn.com',
  'zencdn.net',
];

/// Bundled fallback block list (pop-under networks).
const List<String> kBundledAdsBlockDomains = [
  'admaven.com',
  'aspectvalet.com',
  'oclasrv.com',
  'onclasrv.com',
  'sxlzbz.com',
  'twinred.com',
  'x9cyu364.xyz',
];

class AdsSupplement {
  final List<String> allowDomains;
  final List<String> blockDomains;
  const AdsSupplement(this.allowDomains, this.blockDomains);
}

/// Parse supplement.json ({allow_domain_suffix: [...],
/// block_domain_suffix: [...]}). Returns null on garbage; entries
/// are sanitized to plain domain suffixes so a bad file can never
/// inject arbitrary routing rules.
AdsSupplement? parseAdsSupplement(String text) {
  try {
    final j = jsonDecode(text);
    if (j is! Map<String, dynamic>) return null;
    List<String> clean(dynamic v) {
      if (v is! List) return const [];
      final re = RegExp(r'^[a-z0-9]([a-z0-9-]*[a-z0-9])?'
          r'(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$');
      return v
          .map((e) => e.toString().trim().toLowerCase())
          .where((e) => re.hasMatch(e))
          .toSet()
          .toList();
    }

    final allow = clean(j['allow_domain_suffix']);
    final block = clean(j['block_domain_suffix']);
    if (allow.isEmpty && block.isEmpty) return null;
    return AdsSupplement(allow, block);
  } catch (_) {
    return null;
  }
}

class AdsListFileInfo {
  final String name;
  final String sha256; // hash of the bytes served (gzip for geosite)
  final String rawSha256; // hash after decoding
  final int size;
  final int rawSize;
  const AdsListFileInfo({
    required this.name,
    required this.sha256,
    required this.rawSha256,
    required this.size,
    required this.rawSize,
  });
}

class AdsListMetadata {
  final String version;
  final int adsEntries;
  final AdsListFileInfo? geosite;
  final AdsListFileInfo? supplement;
  const AdsListMetadata({
    required this.version,
    required this.adsEntries,
    required this.geosite,
    required this.supplement,
  });
}

/// Parse GET /v1/ads-list. Shape (verified live 2026-12-18):
/// {ok, version, updated_at, upstream:{ads_entries,...},
///  files:{'geosite.dat':{path,name,encoding,size,sha256,
///  raw_size,raw_sha256}, 'supplement.json':{...}}}
AdsListMetadata? parseAdsListMetadata(Map<String, dynamic> j) {
  if (j['ok'] != true) return null;
  AdsListFileInfo? fileInfo(dynamic v) {
    if (v is! Map) return null;
    final name = (v['name'] ?? '').toString();
    // Only ever fetch a plain file name from our own endpoint.
    if (name.isEmpty || name.contains('/') || name.contains(r'\')) {
      return null;
    }
    return AdsListFileInfo(
      name: name,
      sha256: (v['sha256'] ?? '').toString().toLowerCase(),
      rawSha256: (v['raw_sha256'] ?? '').toString().toLowerCase(),
      size: (v['size'] as num?)?.toInt() ?? 0,
      rawSize: (v['raw_size'] as num?)?.toInt() ?? 0,
    );
  }

  final files = j['files'];
  final upstream = j['upstream'];
  return AdsListMetadata(
    version: (j['version'] ?? '').toString(),
    adsEntries:
        upstream is Map ? (upstream['ads_entries'] as num?)?.toInt() ?? 0 : 0,
    geosite: files is Map ? fileInfo(files['geosite.dat']) : null,
    supplement: files is Map ? fileInfo(files['supplement.json']) : null,
  );
}

class AdsListManager {
  final AppStore store;
  AdsListManager(this.store);

  AdsSupplement supplement =
      const AdsSupplement(kBundledAdsAllowDomains, kBundledAdsBlockDomains);

  /// Version/entries of the list in use (downloaded, else the
  /// bundled copy CI staged, else '' / 0).
  String version = '';
  int entries = 0;

  bool _checking = false;

  Future<Directory> _adsDir() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}${Platform.pathSeparator}ads');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Load whatever is already on disk: downloaded supplement/meta
  /// first, then the bundled supplement.json + ads-meta.json CI
  /// stages beside the core ([bundledDir]), then the compiled-in
  /// fallback lists. Never throws.
  Future<void> loadCached({Directory? bundledDir}) async {
    try {
      final dir = await _adsDir();
      final sep = Platform.pathSeparator;
      final suppFile = File('${dir.path}${sep}supplement.json');
      if (await suppFile.exists()) {
        final parsed = parseAdsSupplement(await suppFile.readAsString());
        if (parsed != null) supplement = parsed;
      } else if (bundledDir != null) {
        final bundled = File('${bundledDir.path}${sep}supplement.json');
        if (await bundled.exists()) {
          final parsed = parseAdsSupplement(await bundled.readAsString());
          if (parsed != null) supplement = parsed;
        }
      }
      version = store.adsListVersion;
      entries = store.adsListEntries;
      if (version.isEmpty && bundledDir != null) {
        final meta = File('${bundledDir.path}${sep}ads-meta.json');
        if (await meta.exists()) {
          final j = jsonDecode(await meta.readAsString());
          if (j is Map<String, dynamic>) {
            version = (j['version'] ?? '').toString();
            entries = (j['ads_entries'] as num?)?.toInt() ?? 0;
          }
        }
      }
    } catch (_) {}
  }

  /// Directory to pass as V2RAY_LOCATION_ASSET, or null to use the
  /// geosite.dat/geoip.dat bundled beside the core. Only returns
  /// the ads folder when BOTH an updated geosite.dat and a
  /// geoip.dat copy are present there (the asset dir replaces the
  /// binary dir for both files, and geoip:private must keep
  /// working). [bundledDir] is where geoip.dat is copied from.
  Future<String?> assetDir(Directory bundledDir) async {
    try {
      final dir = await _adsDir();
      final sep = Platform.pathSeparator;
      final geosite = File('${dir.path}${sep}geosite.dat');
      if (!await geosite.exists() || await geosite.length() == 0) {
        return null;
      }
      final geoip = File('${dir.path}${sep}geoip.dat');
      final bundledGeoip = File('${bundledDir.path}${sep}geoip.dat');
      final needCopy = !await geoip.exists() ||
          (await bundledGeoip.exists() &&
              await geoip.length() != await bundledGeoip.length());
      if (needCopy) {
        if (!await bundledGeoip.exists()) return null;
        await bundledGeoip.copy('${geoip.path}.tmp');
        await _replaceFile(File('${geoip.path}.tmp'), geoip);
      }
      return dir.path;
    } catch (_) {
      return null;
    }
  }

  /// Check for a newer list and download what is due. Supplement:
  /// at most daily. Geosite: at most weekly, immediate when no
  /// downloaded copy exists yet. Best-effort; never throws and
  /// never blocks connecting (callers fire-and-forget).
  Future<void> checkForUpdate() async {
    if (_checking) return;
    _checking = true;
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      const dayMs = 24 * 60 * 60 * 1000;
      final dir = await _adsDir();
      final sep = Platform.pathSeparator;
      final geositeOnDisk = await File('${dir.path}${sep}geosite.dat').exists();
      final supplementDue = now - store.adsSupplementLastCheck >= dayMs;
      final geositeDue =
          !geositeOnDisk || now - store.adsGeositeLastCheck >= 7 * dayMs;
      if (!supplementDue && !geositeDue) return;

      final meta = await _fetchMetadata();
      if (meta == null) return;

      var newVersion = version;
      var newEntries = entries;
      int? supplementChecked;
      int? geositeChecked;

      if (supplementDue && meta.supplement != null) {
        supplementChecked = now;
        final ok = await _downloadSupplement(meta.supplement!, dir);
        if (ok) {
          newVersion = meta.version;
          newEntries = meta.adsEntries;
        }
      }
      if (geositeDue && meta.geosite != null) {
        geositeChecked = now;
        final ok = await _downloadGeosite(meta.geosite!, dir);
        if (ok) {
          newVersion = meta.version;
          newEntries = meta.adsEntries;
        }
      }

      version = newVersion;
      entries = newEntries;
      await store.setAdsListMeta(
        version: newVersion,
        entries: newEntries,
        geositeLastCheck: geositeChecked,
        supplementLastCheck: supplementChecked,
      );
      // Keep a human-readable copy next to the downloaded files.
      try {
        await File('${dir.path}${sep}meta.json').writeAsString(jsonEncode({
          'version': newVersion,
          'ads_entries': newEntries,
          'checked_at': DateTime.now().toIso8601String(),
        }));
      } catch (_) {}
    } catch (_) {
      // Fallback (downloaded or bundled list) stays in use.
    } finally {
      _checking = false;
    }
  }

  HttpClient _client() {
    final c = HttpClient();
    c.connectionTimeout = const Duration(seconds: 15);
    c.findProxy = (uri) =>
        ApiClient.useLocalProxy ? 'PROXY 127.0.0.1:$kHttpPort' : 'DIRECT';
    return c;
  }

  Future<AdsListMetadata?> _fetchMetadata() async {
    final client = _client();
    try {
      final req =
          await client.getUrl(Uri.parse('$kBackendBaseUrl/v1/ads-list'));
      req.headers.set('User-Agent', kUserAgent);
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) return null;
      final body = await res.transform(utf8.decoder).join();
      final j = jsonDecode(body);
      if (j is! Map<String, dynamic>) return null;
      return parseAdsListMetadata(j);
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  Future<List<int>?> _download(String name, int maxBytes) async {
    final client = _client();
    try {
      final req = await client
          .getUrl(Uri.parse('$kBackendBaseUrl/v1/ads-list/file/$name'));
      req.headers.set('User-Agent', kUserAgent);
      final res = await req.close().timeout(const Duration(seconds: 60));
      if (res.statusCode != 200) return null;
      final bytes = <int>[];
      await for (final chunk in res.timeout(const Duration(seconds: 60))) {
        bytes.addAll(chunk);
        if (bytes.length > maxBytes) return null;
      }
      return bytes;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  Future<bool> _downloadSupplement(AdsListFileInfo info, Directory dir) async {
    final bytes = await _download(info.name, 1024 * 1024);
    if (bytes == null) return false;
    if (info.sha256.isNotEmpty &&
        sha256.convert(bytes).toString() != info.sha256) {
      return false;
    }
    final parsed = parseAdsSupplement(utf8.decode(bytes));
    if (parsed == null) return false;
    final sep = Platform.pathSeparator;
    final dest = File('${dir.path}${sep}supplement.json');
    final tmp = File('${dest.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await _replaceFile(tmp, dest);
    supplement = parsed;
    return true;
  }

  Future<bool> _downloadGeosite(AdsListFileInfo info, Directory dir) async {
    // ~3.9 MB gzip / ~11.8 MB raw today; cap generously.
    final gz = await _download(info.name, 32 * 1024 * 1024);
    if (gz == null) return false;
    if (info.sha256.isNotEmpty &&
        sha256.convert(gz).toString() != info.sha256) {
      return false;
    }
    final List<int> raw;
    try {
      raw = GZipCodec().decode(gz);
    } catch (_) {
      return false;
    }
    if (raw.isEmpty || raw.length > 64 * 1024 * 1024) return false;
    if (info.rawSha256.isNotEmpty &&
        sha256.convert(raw).toString() != info.rawSha256) {
      return false;
    }
    // Sanity: the whole point of this file is category-ads-all —
    // never replace a working list with one that lacks it (the
    // core would refuse the Ads Blocker routing rule).
    // GeoSite list names are stored UPPERCASE in the .dat file.
    if (!latin1.decode(raw, allowInvalid: true).contains('CATEGORY-ADS-ALL')) {
      return false;
    }
    final sep = Platform.pathSeparator;
    final dest = File('${dir.path}${sep}geosite.dat');
    final tmp = File('${dest.path}.tmp');
    await tmp.writeAsBytes(raw, flush: true);
    await _replaceFile(tmp, dest);
    return true;
  }

  /// Move [tmp] onto [dest]. Windows rename cannot overwrite an
  /// existing file, so delete first (the old list is only needed
  /// until the new one is verified, which already happened).
  Future<void> _replaceFile(File tmp, File dest) async {
    try {
      await tmp.rename(dest.path);
    } on FileSystemException {
      if (await dest.exists()) await dest.delete();
      await tmp.rename(dest.path);
    }
  }
}
