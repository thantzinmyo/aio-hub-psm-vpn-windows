import 'dart:convert';

import 'package:aio_hub_psm_vpn/app_state.dart';
import 'package:aio_hub_psm_vpn/backend.dart';
import 'package:flutter_test/flutter_test.dart';

String b64(String s) => base64Encode(utf8.encode(s));

void main() {
  group('LinkParser', () {
    test('parses vmess', () {
      final link =
          'vmess://${b64(jsonEncode({'v': '2', 'ps': 'Test', 'add': '1.2.3.4', 'port': 443, 'id': '11111111-2222-3333-4444-555555555555', 'aid': 0, 'net': 'ws', 'host': 'example.com', 'path': '/ws', 'tls': 'tls'}))}';
      final p = LinkParser.parse(link);
      expect(p, isA<VmessServer>());
      final v = p as VmessServer;
      expect(v.address, '1.2.3.4');
      expect(v.port, 443);
      expect(v.network, 'ws');
      expect(v.tls, true);
      expect(v.host, 'example.com');
      expect(v.path, '/ws');
    });

    test('parses vless ws+tls', () {
      final p = LinkParser.parse(
          'vless://11111111-2222-3333-4444-555555555555@5.6.7.8:443?encryption=none&security=tls&type=ws&sni=example.com&path=%2Fws&host=example.com#Test');
      expect(p, isA<VlessServer>());
      final v = p as VlessServer;
      expect(v.address, '5.6.7.8');
      expect(v.network, 'ws');
      expect(v.tls, true);
      expect(v.sni, 'example.com');
      expect(v.path, '/ws');
    });

    test('parses vless tcp plain', () {
      final p = LinkParser.parse(
          'vless://aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee@9.9.9.9:80?encryption=none&security=none&type=tcp#T');
      expect(p, isA<VlessServer>());
      final v2 = p as VlessServer;
      expect(v2.tls, false);
      expect(v2.network, 'tcp');
    });

    test('parses ss (plain userinfo)', () {
      final p = LinkParser.parse(
          'ss://YWVzLTI1Ni1nY206cGFzc3dvcmQ=@1.2.3.4:8388#SS');
      expect(p, isA<ShadowsocksServer>());
      final s = p as ShadowsocksServer;
      expect(s.method, 'aes-256-gcm');
      expect(s.password, 'password');
      expect(s.port, 8388);
    });

    test('parses ss (full base64)', () {
      final p = LinkParser.parse(
          'ss://${b64('chacha20-ietf-poly1305:secret@2.3.4.5:1234')}');
      expect(p, isA<ShadowsocksServer>());
      expect((p as ShadowsocksServer).method, 'chacha20-ietf-poly1305');
    });

    test('parses trojan', () {
      final p = LinkParser.parse(
          'trojan://mypassword@3.4.5.6:443?sni=example.com#Trojan');
      expect(p, isA<TrojanServer>());
      final tj = p as TrojanServer;
      expect(tj.password, 'mypassword');
      expect(tj.sni, 'example.com');
    });

    test('parses hysteria2', () {
      final p = LinkParser.parse(
          'hysteria2://secretpass@4.5.6.7:443/?sni=example.com&alpn=h3#HY2');
      expect(p, isA<Hysteria2Server>());
      final h = p as Hysteria2Server;
      expect(h.password, 'secretpass');
      expect(h.alpn, ['h3']);
    });

    test('parses socks + http', () {
      expect(
          LinkParser.parse('socks5://user:pass@5.5.5.5:1080'),
          isA<SocksServer>());
      expect(LinkParser.parse('http://user:pass@6.6.6.6:8080'),
          isA<HttpServer>());
    });

    test('rejects unsupported protocols', () {
      expect(LinkParser.isUnsupportedProtocol('tuic://x@y:443'), true);
      expect(
          LinkParser.isUnsupportedProtocol('wireguard://x@y:443'), true);
      expect(
          LinkParser.isUnsupportedProtocol(
              'vless://uuid@h:443?security=reality&type=tcp'),
          true);
      expect(
          LinkParser.isUnsupportedProtocol(
              'vless://uuid@h:443?security=tls&type=xhttp'),
          true);
      expect(
          LinkParser.isUnsupportedProtocol(
              'hysteria2://pw@h:443/?obfs=salamander'),
          true);
      expect(LinkParser.parse('tuic://x@y:443'), isNull);
      expect(
          LinkParser.parse('vless://uuid@h:443?security=reality&type=tcp'),
          isNull);
    });

    test('rejects garbage', () {
      expect(LinkParser.parse('not a link'), isNull);
      expect(LinkParser.parse('vmess://%%%'), isNull);
    });

    test('displayName uses fragment', () {
      expect(
          LinkParser.displayName(
              'vless://uuid@h:443?security=tls&type=tcp#My%20Server'),
          'My Server');
    });
  });

  group('V2RayConfig', () {
    test('vmess config structure', () {
      final server = VmessServer(
        address: '1.2.3.4',
        port: 443,
        uuid: '11111111-2222-3333-4444-555555555555',
        alterId: 0,
        network: 'ws',
        host: 'example.com',
        path: '/ws',
        tls: true,
      );
      final cfg = jsonDecode(V2RayConfig.build(server, []));
      expect(cfg['log']['loglevel'], 'warning');
      expect(cfg['stats'], isNotNull);
      expect(cfg['api']['tag'], 'api');
      expect(cfg['api']['services'], ['StatsService']);
      final inbounds = cfg['inbounds'] as List;
      expect(inbounds.map((e) => e['port']), containsAll([10808, 10809, 18080]));
      expect(inbounds.map((e) => e['tag']),
          containsAll(['socks-in', 'http-in', 'api']));
      final outbounds = cfg['outbounds'] as List;
      expect(outbounds.first['protocol'], 'vmess');
      expect(outbounds.first['tag'], 'proxy');
      expect(outbounds.first['mux']['enabled'], true);
      final rules = cfg['routing']['rules'] as List;
      // First rule routes the API inbound internally.
      expect(rules.first['inboundTag'], ['api']);
      expect(rules.first['outboundTag'], 'api');
      // geoip:private / geosite:private go direct.
      final directRules =
          rules.where((r) => r['outboundTag'] == 'direct').toList();
      expect(directRules.length, 2);
      expect(cfg['dns']['servers'], ['8.8.8.8', '1.1.1.1']);
    });

    test('vless vision has no mux', () {
      final server = VlessServer(
        address: '1.2.3.4',
        port: 443,
        uuid: '11111111-2222-3333-4444-555555555555',
        network: 'tcp',
        tls: true,
        sni: 'example.com',
        alpn: [],
        host: '',
        path: '',
        serviceName: '',
        authority: '',
        flow: 'xtls-rprx-vision',
      );
      final cfg = jsonDecode(V2RayConfig.build(server, []));
      final out = (cfg['outbounds'] as List).first;
      expect(out.containsKey('mux'), false);
    });

    test('bypass domains go direct before the catch-all', () {
      final server = TrojanServer(
          address: '1.2.3.4', port: 443, password: 'pw', sni: 'example.com');
      final cfg = jsonDecode(V2RayConfig.build(server, [],
          bypassDomains: ['example.com', 'test.org']));
      final rules = cfg['routing']['rules'] as List;
      final bypass =
          rules.where((r) => (r['domain'] as List?)?.contains('example.com') ?? false);
      expect(bypass.length, 1);
      expect(bypass.first['outboundTag'], 'direct');
    });

    test('custom dns is used', () {
      final server = TrojanServer(
          address: '1.2.3.4', port: 443, password: 'pw', sni: 'example.com');
      final cfg = jsonDecode(V2RayConfig.build(server, ['9.9.9.9']));
      expect(cfg['dns']['servers'], ['9.9.9.9']);
    });
  });

  group('parseSubscriptionBody', () {
    test('plain lines', () {
      final links = parseSubscriptionBody(
          'vmess://abc\nvless://uuid@h:443?security=tls&type=tcp\nhttps://example.com/page\n');
      expect(links.length, 2);
    });

    test('base64 whole body', () {
      final body = b64('vmess://abc\nss://x@y:1\n');
      final links = parseSubscriptionBody(body);
      expect(links.length, 2);
    });
  });
}
