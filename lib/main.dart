// AIO HUB PSM VPN for Windows — entry point.
//
// Flutter desktop app. The VPN itself is the official v2ray.exe
// run as a subprocess (see vpn.dart); this UI mirrors the Android
// app's Home / Servers / Redeem / Settings layout in gold + black.

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'app_state.dart';
import 'screens.dart';
import 'strings.dart';
import 'system.dart';
import 'theme.dart';

late AppState appState;

Future<void> openUrl(String url) async {
  try {
    await Process.run('cmd', ['/c', 'start', '', url]);
  } catch (_) {}
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await windowManager.ensureInitialized();

  final store = AppStore();
  await store.load();
  final deviceId = await getOrCreateDeviceId(store);
  appState = AppState(store: store, deviceId: deviceId);

  const windowOptions = WindowOptions(
    size: Size(430, 800),
    minimumSize: Size(380, 640),
    center: true,
    title: 'AIO HUB PSM VPN',
    titleBarStyle: TitleBarStyle.normal,
  );
  await windowManager.waitUntilReadyToShow(windowOptions, () async {
    await windowManager.show();
    await windowManager.focus();
  });

  // System tray (best-effort — a missing icon must never crash the app).
  try {
    await trayManager.setIcon('assets/icon.png');
    await trayManager.setToolTip('AIO HUB PSM VPN');
    await _rebuildTrayMenu();
  } catch (_) {}

  appState.addListener(_onAppStateChanged);
  await appState.init();
  runApp(const AioApp());
}

ConnState _lastTrayState = ConnState.disconnected;

void _onAppStateChanged() {
  if (appState.connState != _lastTrayState) {
    _lastTrayState = appState.connState;
    _rebuildTrayMenu();
  }
}

Future<void> _rebuildTrayMenu() async {
  try {
    final connected = appState.connState == ConnState.connected;
    await trayManager.setContextMenu(Menu(items: [
      MenuItem(
        key: 'show',
        label: S.get(appState.store.language, 'tray_show'),
        onClick: (_) async {
          await windowManager.show();
          await windowManager.focus();
        },
      ),
      MenuItem(
        key: 'toggle',
        label: S.get(
            appState.store.language,
            connected ? 'tray_disconnect' : 'tray_connect'),
        onClick: (_) async {
          if (connected) {
            await appState.disconnect();
          } else {
            await appState.connect();
          }
        },
      ),
      MenuItem.separator(),
      MenuItem(
        key: 'quit',
        label: S.get(appState.store.language, 'tray_quit'),
        onClick: (_) async {
          await _quitApp();
        },
      ),
    ]));
  } catch (_) {}
}

Future<void> _quitApp() async {
  await appState.disconnect();
  await trayManager.destroy();
  await windowManager.destroy();
  exit(0);
}

class AioApp extends StatefulWidget {
  const AioApp({super.key});

  @override
  State<AioApp> createState() => _AioAppState();
}

class _AioAppState extends State<AioApp> with WindowListener {
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    appState.addListener(_checkDialogs);
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    appState.removeListener(_checkDialogs);
    super.dispose();
  }

  @override
  void onWindowClose() async {
    // Close button minimizes to tray (when enabled) instead of
    // quitting — the VPN keeps running in the background.
    if (appState.store.minimizeToTray) {
      await windowManager.hide();
    } else {
      await _quitApp();
    }
  }

  @override
  void onWindowEvent(String eventName) {
    // Tapping the tray icon shows the window.
    if (eventName == 'tray-icon-click') {
      windowManager.show();
      windowManager.focus();
    }
  }

  bool _dialogOpen = false;

  void _checkDialogs() {
    if (_dialogOpen || !mounted) return;
    final lang = appState.store.language;
    if (appState.freeLimitDialog) {
      _dialogOpen = true;
      appState.freeLimitDialog = false;
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(S.get(lang, 'free_used_up')),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(S.get(lang, 'cancel')),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                setState(() => _tab = 2);
              },
              child: Text(S.get(lang, 'tab_redeem')),
            ),
          ],
        ),
      ).then((_) => _dialogOpen = false);
      return;
    }
    final update = appState.updateAvailable;
    if (update != null) {
      _dialogOpen = true;
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(
              '${S.get(lang, 'update_available')} — ${update.versionName}'),
          content: Text(update.notes.isEmpty
              ? ''
              : update.notes.join('\n')),
          actions: [
            TextButton(
              onPressed: () {
                appState.dismissUpdate();
                Navigator.of(ctx).pop();
              },
              child: Text(S.get(lang, 'cancel')),
            ),
            ElevatedButton(
              onPressed: () {
                appState.dismissUpdate();
                Navigator.of(ctx).pop();
                openUrl(update.downloadUrl);
              },
              child: Text(S.get(lang, 'download_update')),
            ),
          ],
        ),
      ).then((_) => _dialogOpen = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appState,
      builder: (context, _) {
        final lang = appState.store.language;
        return MaterialApp(
          title: 'AIO HUB PSM VPN',
          debugShowCheckedModeBanner: false,
          theme: buildTheme(appState.store.theme, appState.store.themeColor),
          home: Scaffold(
            body: IndexedStack(
              index: _tab,
              children: [
                HomeScreen(onGoServers: () => setState(() => _tab = 1)),
                ServersScreen(onPick: () => setState(() => _tab = 0)),
                const RedeemScreen(),
                const SettingsScreen(),
              ],
            ),
            bottomNavigationBar: BottomNavigationBar(
              currentIndex: _tab,
              type: BottomNavigationBarType.fixed,
              onTap: (i) => setState(() => _tab = i),
              items: [
                BottomNavigationBarItem(
                    icon: const Icon(Icons.home),
                    label: S.get(lang, 'tab_home')),
                BottomNavigationBarItem(
                    icon: const Icon(Icons.dns),
                    label: S.get(lang, 'tab_servers')),
                BottomNavigationBarItem(
                    icon: const Icon(Icons.card_giftcard),
                    label: S.get(lang, 'tab_redeem')),
                BottomNavigationBarItem(
                    icon: const Icon(Icons.settings),
                    label: S.get(lang, 'tab_settings')),
              ],
            ),
          ),
        );
      },
    );
  }
}
