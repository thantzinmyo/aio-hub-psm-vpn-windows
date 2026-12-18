import 'package:aio_hub_psm_vpn/app_state.dart';
import 'package:aio_hub_psm_vpn/backend.dart';
import 'package:aio_hub_psm_vpn/main.dart';
import 'package:aio_hub_psm_vpn/screens.dart';
import 'package:aio_hub_psm_vpn/system.dart';
import 'package:aio_hub_psm_vpn/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('My Servers section comes before the feed list', (tester) async {
    // NOTE: do NOT call store.load() here — getApplicationSupportDirectory()
    // never completes inside flutter_tester on this box (bisected:
    // the test hung at load() with no timeout). AppStore works
    // in-memory without it; setLanguage writes to _data and _save()
    // no-ops while _filePath is null.
    final store = AppStore();
    await store.setLanguage('en');
    appState = AppState(store: store, deviceId: 'AIO-0123456789ABCDEF');
    appState.servers = [
      const ServerInfo(
        name: 'AIO HUB PSM — US VMess 1',
        country: 'US',
        protocol: 'vmess',
        free: false,
        locked: false,
        link: 'vmess://x',
      ),
    ];
    appState.customServers = [
      const CustomServerEntry(
        id: 'c1',
        name: 'My Key',
        link: 'vless://11111111-2222-3333-4444-555555555555@1.2.3.4:443',
        source: 'manual',
      ),
    ];

    await tester.pumpWidget(MaterialApp(
      theme: buildTheme('dark', 'gold'),
      home: Scaffold(body: SingleChildScrollView(child: ServersSection())),
    ));
    await tester.pump();

    // 'Servers' appears twice (section title + Servers header).
    expect(find.text('Servers'), findsNWidgets(2));
    final myServersTop = tester.getTopLeft(find.text('My servers')).dy;
    final customTop = tester.getTopLeft(find.text('My Key')).dy;
    final feedTop = tester.getTopLeft(find.text('US VMess 1')).dy;
    expect(myServersTop, lessThan(customTop));
    expect(customTop, lessThan(feedTop));
  });
}
