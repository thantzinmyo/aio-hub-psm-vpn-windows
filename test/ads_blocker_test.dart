import 'dart:convert';

import 'package:aio_hub_psm_vpn/ads_list.dart';
import 'package:aio_hub_psm_vpn/backend.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final server = TrojanServer(
      address: '1.2.3.4', port: 443, password: 'pw', sni: 'example.com');

  group('V2RayConfig Ads Blocker', () {
    test('OFF: no sniffing, no ads rules (pre-1.1.0 shape)', () {
      final cfg = jsonDecode(
          V2RayConfig.build(server, [], bypassDomains: ['example.com']));
      for (final inbound in cfg['inbounds'] as List) {
        expect(inbound.containsKey('sniffing'), false);
      }
      final rules = cfg['routing']['rules'] as List;
      expect(rules.length, 5); // api, bypass, geoip, geosite, proxy
      expect(
          rules.any((r) =>
              (r['domain'] as List?)?.contains('geosite:category-ads-all') ??
              false),
          false);
      expect(rules.any((r) => r['outboundTag'] == 'block'), false);
    });

    test('ON: sniffing + allow -> supplement -> category order', () {
      final cfg = jsonDecode(V2RayConfig.build(
        server,
        [],
        bypassDomains: ['bank.example'],
        adsBlocker: true,
        adsAllowDomains: kBundledAdsAllowDomains,
        adsBlockDomains: kBundledAdsBlockDomains,
      ));
      final inbounds = cfg['inbounds'] as List;
      for (final tag in ['socks-in', 'http-in']) {
        final inbound = inbounds.firstWhere((e) => e['tag'] == tag);
        expect(inbound['sniffing']['enabled'], true);
        expect(inbound['sniffing']['destOverride'], ['http', 'tls', 'quic']);
      }
      final rules = cfg['routing']['rules'] as List;
      // api, allow, supplement-block, category, bypass, geoip,
      // geosite-private, catch-all proxy.
      expect(rules.length, 8);
      expect(rules[0]['inboundTag'], ['api']);
      expect(rules[1]['outboundTag'], 'proxy');
      expect(rules[1]['domain'], contains('domain:blockadsnot.com'));
      expect(rules[1]['domain'], contains('domain:javplayer.org'));
      expect(rules[2]['outboundTag'], 'block');
      expect(rules[2]['domain'], contains('domain:oclasrv.com'));
      expect(rules[3]['outboundTag'], 'block');
      expect(rules[3]['domain'], ['geosite:category-ads-all']);
      // Bypass direct still comes after the ads rules.
      expect(rules[4]['domain'], ['bank.example']);
      expect(rules[4]['outboundTag'], 'direct');
      expect(rules[5]['ip'], ['geoip:private']);
      expect(rules[6]['domain'], ['geosite:private']);
      expect(rules[7]['outboundTag'], 'proxy');
    });

    test('ON with empty supplement still blocks the category', () {
      final cfg = jsonDecode(V2RayConfig.build(server, [], adsBlocker: true));
      final rules = cfg['routing']['rules'] as List;
      expect(rules[1]['domain'], ['geosite:category-ads-all']);
      expect(rules[1]['outboundTag'], 'block');
    });
  });

  group('parseAdsSupplement', () {
    test('parses backend shape and sanitizes entries', () {
      final s = parseAdsSupplement(jsonEncode({
        'version': 1,
        'allow_domain_suffix': ['BlockAdsNot.com', 'javplayer.org'],
        'block_domain_suffix': ['oclasrv.com', 'bad domain!', 'x'],
        'block_domain_keyword': [],
      }));
      expect(s, isNotNull);
      expect(s!.allowDomains, ['blockadsnot.com', 'javplayer.org']);
      expect(s.blockDomains, ['oclasrv.com']);
    });

    test('garbage returns null', () {
      expect(parseAdsSupplement('not json'), isNull);
      expect(parseAdsSupplement('{"a":1}'), isNull);
      expect(parseAdsSupplement('[]'), isNull);
    });
  });

  group('parseAdsListMetadata', () {
    test('parses live backend shape', () {
      final m = parseAdsListMetadata({
        'ok': true,
        'version': '2026-12-18-3074cfdf',
        'upstream': {'ads_entries': 216115},
        'files': {
          'geosite.dat': {
            'name': 'geosite-3074cfdf.dat.gz',
            'sha256': 'ABC',
            'raw_sha256': 'DEF',
            'size': 3922151,
            'raw_size': 11830344,
          },
          'supplement.json': {
            'name': 'supplement.json',
            'sha256': '123',
            'raw_sha256': '123',
            'size': 564,
            'raw_size': 564,
          },
        },
      });
      expect(m, isNotNull);
      expect(m!.version, '2026-12-18-3074cfdf');
      expect(m.adsEntries, 216115);
      expect(m.geosite!.name, 'geosite-3074cfdf.dat.gz');
      expect(m.geosite!.sha256, 'abc');
      expect(m.supplement!.name, 'supplement.json');
    });

    test('rejects not-ok and path-like file names', () {
      expect(parseAdsListMetadata({'ok': false}), isNull);
      final m = parseAdsListMetadata({
        'ok': true,
        'version': 'v',
        'files': {
          'geosite.dat': {'name': '../evil.dat.gz'},
        },
      });
      expect(m!.geosite, isNull);
    });
  });
}
