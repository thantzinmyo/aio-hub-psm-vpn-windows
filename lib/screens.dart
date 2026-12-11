// Screens: Home / Servers / Redeem / Settings.
// Layout mirrors the Android app (gold + black, bottom nav).

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'app_state.dart';
import 'backend.dart';
import 'main.dart';
import 'network_background.dart';
import 'strings.dart';
import 'system.dart';
import 'theme.dart';

String _t(String key) => S.get(appState.store.language, key);

/// Country flag image (bundled asset — Windows has no flag emoji in
/// Segoe UI Emoji: regional indicators render as two-letter codes
/// or blank). Falls back to a globe icon for unknown/empty codes.
class FlagImage extends StatelessWidget {
  final String country;
  final double width;
  const FlagImage(this.country, {super.key, this.width = 26});

  @override
  Widget build(BuildContext context) {
    final cc = country.trim().toLowerCase();
    if (cc.length != 2) {
      return Icon(Icons.public, size: width, color: Colors.grey);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: Image.asset(
        'assets/flags/$cc.png',
        width: width,
        height: width * 0.75,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) =>
            Icon(Icons.public, size: width, color: Colors.grey),
      ),
    );
  }
}

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String formatDuration(int seconds) {
  final h = seconds ~/ 3600;
  final m = (seconds % 3600) ~/ 60;
  final s = seconds % 60;
  if (h > 0) return '${h}h ${m}m';
  if (m > 0) return '${m}m ${s}s';
  return '${s}s';
}

String _serverShortName(String fullName) =>
    fullName.replaceFirst('AIO HUB PSM — ', '');

// ------------------------------------------------------------------
// Home
// ------------------------------------------------------------------

class HomeScreen extends StatefulWidget {
  final VoidCallback onGoServers;
  const HomeScreen({super.key, required this.onGoServers});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && appState.connState == ConnState.connected) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appState,
      builder: (context, _) {
        final accent = accentById(appState.store.themeColor);
        final connected = appState.connState == ConnState.connected;
        final connecting = appState.connState == ConnState.connecting;
        final killSwitch = appState.connState == ConnState.killSwitch;
        final display = appState.selectedServerForDisplay();
        final statusText = killSwitch
            ? _t('kill_switch_active')
            : connected
                ? _t('connected')
                : connecting
                    ? _t('connecting')
                    : _t('not_connected');
        final sessionSecs = appState.connectedSince == null
            ? 0
            : DateTime.now().difference(appState.connectedSince!).inSeconds;
        return Scaffold(
          appBar: AppBar(
            title: Row(
              children: [
                Image.asset('assets/icon.png', width: 28, height: 28,
                    errorBuilder: (_, __, ___) =>
                        Icon(Icons.shield, color: accent.accent)),
                const SizedBox(width: 10),
                Text(_t('app_name'),
                    style: const TextStyle(fontWeight: FontWeight.bold)),
              ],
            ),
            actions: [
              if (appState.isPremium)
                Padding(
                  padding: const EdgeInsets.only(right: 16),
                  child: Chip(
                    label: Text(
                        '${_t('premium')} • ${appState.premiumDaysLeft}d',
                        style: TextStyle(
                            color: accent.onAccent,
                            fontWeight: FontWeight.bold,
                            fontSize: 12)),
                    backgroundColor: accent.accent,
                  ),
                ),
            ],
          ),
          body: ScreenBackground(
            accent: accent.accent,
            dark: Theme.of(context).brightness == Brightness.dark,
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                Text(statusText,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: killSwitch
                            ? Colors.redAccent
                            : connected
                                ? Colors.greenAccent
                                : Theme.of(context)
                                    .textTheme
                                    .bodyMedium
                                    ?.color)),
                const SizedBox(height: 8),
                Text(_t('tagline'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.grey)),
                const SizedBox(height: 28),
                // Power button
                Center(
                  child: GestureDetector(
                    onTap: connecting
                        ? null
                        : () async {
                            if (connected || killSwitch) {
                              await appState.disconnect();
                            } else {
                              await appState.connect();
                            }
                          },
                    child: Container(
                      width: 150,
                      height: 150,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: connected
                            ? accent.accent
                            : Theme.of(context).cardColor,
                        border: Border.all(
                            color: accent.accent.withValues(alpha: 0.6),
                            width: 3),
                        boxShadow: [
                          BoxShadow(
                            color: accent.accent.withValues(alpha: 0.25),
                            blurRadius: 24,
                            spreadRadius: 2,
                          ),
                        ],
                      ),
                      child: Icon(
                        Icons.power_settings_new,
                        size: 64,
                        color: connected
                            ? accent.onAccent
                            : accent.accent,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Center(
                  child: Text(
                    connected
                        ? _t('connected')
                        : connecting
                            ? _t('connecting')
                            : killSwitch
                                ? 'Kill Switch'
                                : _t('connect'),
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
                if (appState.connError.isNotEmpty && !connected)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      appState.connError,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.redAccent),
                    ),
                  ),
                const SizedBox(height: 24),
                // Selected server card
                Card(
                  child: ListTile(
                    leading: display == null
                        ? const Icon(Icons.dns)
                        : FlagImage(display.country, width: 30),
                    title: Text(display == null
                        ? _t('tap_select_server')
                        : _serverShortName(display.name)),
                    subtitle: display == null
                        ? null
                        : Text(
                            '${display.country} • ${display.protocol.toUpperCase()}${display.free ? ' • ${_t('free')}' : ''}'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: widget.onGoServers,
                  ),
                ),
                const SizedBox(height: 12),
                // Usage
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(_t('data_today'),
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold)),
                            Text(
                                '↓ ${formatBytes(appState.todayDown + appState.sessionDown)}  ↑ ${formatBytes(appState.todayUp + appState.sessionUp)}'),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(_t('data_total'),
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold)),
                            Text(
                                '↓ ${formatBytes(appState.totalDown + appState.sessionDown)}  ↑ ${formatBytes(appState.totalUp + appState.sessionUp)}'),
                          ],
                        ),
                        if (connected) ...[
                          const SizedBox(height: 6),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(_t('speed')),
                              Text(
                                  '↓ ${formatBytes(appState.speedDown)}/s  ↑ ${formatBytes(appState.speedUp)}/s'),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(_t('session_time')),
                              Text(formatDuration(sessionSecs)),
                            ],
                          ),
                        ],
                        if (!appState.isPremium) ...[
                          const SizedBox(height: 6),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(_t('free_left')),
                              Text(formatDuration(
                                  appState.freeRemainingSeconds())),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          ),
        );
      },
    );
  }
}

// ------------------------------------------------------------------
// Servers
// ------------------------------------------------------------------

class ServersScreen extends StatefulWidget {
  final VoidCallback onPick;
  final VoidCallback? onGoRedeem;
  const ServersScreen({super.key, required this.onPick, this.onGoRedeem});

  @override
  State<ServersScreen> createState() => _ServersScreenState();
}

class _ServersScreenState extends State<ServersScreen> {
  String _tab = 'all';
  String _query = '';

  // Protocol label of a custom key, for search (Kotlin matches the
  // parsed protocol too).
  String _customProtocol(String link) {
    final p = link.split(':').first.toLowerCase();
    return switch (p) {
      'vmess' => 'vmess',
      'vless' => 'vless',
      'ss' => 'ss',
      'trojan' || 'vtrojan' => 'trojan',
      'hysteria2' || 'hy2' => 'hysteria2',
      'socks' || 'socks5' => 'socks',
      'http' => 'http',
      _ => p,
    };
  }

  bool _matches(String q, List<String> haystacks) {
    if (q.isEmpty) return true;
    return haystacks.any((h) => h.toLowerCase().contains(q));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appState,
      builder: (context, _) {
        final accent = accentById(appState.store.themeColor);
        final dark = Theme.of(context).brightness == Brightness.dark;
        final q = _query.trim().toLowerCase();
        // Feed servers: same search + category tab as Kotlin
        // (Screens.kt), then favourites first (stable order
        // otherwise).
        final filtered = appState.servers.where((s) {
          final okQuery = _matches(q, [
            s.name,
            _serverShortName(s.name),
            s.country,
            s.protocol,
          ]);
          final okTab =
              _tab == 'all' || (_tab == 'free' ? s.free : !s.free);
          return okQuery && okTab;
        }).toList()
          ..sort((a, b) {
            final fa = appState.favorites.contains(a.name) ? 0 : 1;
            final fb = appState.favorites.contains(b.name) ? 0 : 1;
            return fa.compareTo(fb);
          });
        // Custom servers: same search + category tab (a custom key
        // is never free, like Kotlin's CustomServers free=false),
        // favourites first.
        final showCustom = _tab != 'free';
        final customFiltered = showCustom
            ? (appState.customServers.where((c) {
                  return _matches(q, [
                    c.name,
                    _serverShortName(c.name),
                    _customProtocol(c.link),
                  ]);
                }).toList()
              ..sort((a, b) {
                final fa = appState.favorites.contains(a.name) ? 0 : 1;
                final fb = appState.favorites.contains(b.name) ? 0 : 1;
                return fa.compareTo(fb);
              }))
            : <CustomServerEntry>[];
        final manualCustoms =
            customFiltered.where((c) => c.subId == null).toList();
        return Scaffold(
          appBar: AppBar(
            title: Text(_t('servers')),
            actions: [
              IconButton(
                icon: const Icon(Icons.speed),
                tooltip: _t('ping_testing'),
                onPressed:
                    appState.pingTesting ? null : () => appState.testPing(),
              ),
              IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: _t('refresh'),
                onPressed: appState.serversLoading
                    ? null
                    : () => appState.refreshServers(),
              ),
            ],
          ),
          body: ScreenBackground(
            accent: accent.accent,
            dark: dark,
            child: Column(
              children: [
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: SegmentedButton<String>(
                    segments: [
                      ButtonSegment(value: 'all', label: Text(_t('all'))),
                      ButtonSegment(value: 'free', label: Text(_t('free'))),
                      ButtonSegment(
                          value: 'premium', label: Text(_t('premium'))),
                    ],
                    selected: {_tab},
                    onSelectionChanged: (s) => setState(() => _tab = s.first),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: TextField(
                    decoration: InputDecoration(
                      hintText: _t('search_hint'),
                      prefixIcon: const Icon(Icons.search),
                      border: const OutlineInputBorder(
                        borderRadius: BorderRadius.all(Radius.circular(12)),
                      ),
                    ),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
                const SizedBox(height: 8),
                if (appState.serversError.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(_t('network_error'),
                        style: const TextStyle(color: Colors.redAccent)),
                  ),
                if (appState.serversLoading)
                  const LinearProgressIndicator(),
                Expanded(
                  child: ListView(
                  children: [
                    // ---- My Servers (Kotlin order: Screens.kt) ----
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(_t('my_servers'),
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16)),
                          ),
                          if (appState.subscriptions.isNotEmpty)
                            IconButton(
                              icon: const Icon(Icons.refresh, size: 20),
                              tooltip: _t('refresh'),
                              onPressed: appState.subLoading
                                  ? null
                                  : () => appState.refreshSubscriptions(),
                            ),
                          ElevatedButton(
                            onPressed: () => _showAddKeyDialog(context),
                            child: Text(_t('add_key')),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: () => _showAddSubDialog(context),
                            child: Text(_t('add_sub')),
                          ),
                        ],
                      ),
                    ),
                    // One header row per subscription, then its servers.
                    for (final sub in appState.subscriptions) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 4),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(sub.name,
                                  style: const TextStyle(
                                      fontWeight: FontWeight.bold)),
                            ),
                            IconButton(
                              icon: const Icon(Icons.refresh, size: 20),
                              onPressed: appState.subLoading
                                  ? null
                                  : () =>
                                      appState.refreshSubscription(sub.id),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete, size: 20),
                              onPressed: () =>
                                  appState.removeSubscription(sub.id),
                            ),
                          ],
                        ),
                      ),
                      ...customFiltered
                          .where((c) => c.subId == sub.id)
                          .map((c) => _customTile(c)),
                    ],
                    // Pasted keys (no subscription).
                    ...manualCustoms.map((c) => _customTile(c)),
                    // ---- Servers section ----
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 8),
                      child: Text(_t('servers_section'),
                          style: const TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 16)),
                    ),
                    ...filtered.map((s) => _serverTile(context, s, accent)),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

  Widget _serverTile(BuildContext context, ServerInfo s, AccentPalette accent) {
    final selected = appState.selectedServerName == s.name;
    final ping = appState.pingMs[s.name];
    final isCurrent = appState.currentServer?.name == s.name &&
        appState.connState == ConnState.connected;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      color: selected ? accent.accent.withValues(alpha: 0.12) : null,
      child: ListTile(
        leading: FlagImage(s.country),
        title: Text(_serverShortName(s.name),
            style: TextStyle(
                fontWeight:
                    selected ? FontWeight.bold : FontWeight.normal)),
        subtitle: Text(
            '${s.country} • ${s.protocol.toUpperCase()}${s.free ? ' • ${_t('free')}' : ' • ${_t('premium')}'}${ping != null ? ' • ${ping < 0 ? '—' : '$ping ms'}' : ''}'),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (s.locked) const Icon(Icons.lock, size: 18),
            if (isCurrent)
              Icon(Icons.check_circle, color: accent.accent, size: 20),
            IconButton(
              icon: Icon(
                  appState.favorites.contains(s.name)
                      ? Icons.star
                      : Icons.star_border,
                  size: 20,
                  color: appState.favorites.contains(s.name)
                      ? accent.accent
                      : null),
              onPressed: () => appState.toggleFavorite(s.name),
            ),
          ],
        ),
        onTap: () async {
          if (s.locked) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(_t('locked'))),
            );
            return;
          }
          await appState.selectServer(s.name);
          if (appState.connState == ConnState.connected &&
              appState.currentServer?.name != s.name) {
            await appState.disconnect();
            await appState.connect(s);
          }
          widget.onPick();
        },
      ),
    );
  }

  Widget _customTile(CustomServerEntry c) {
    final ping = appState.pingMs[c.name];
    final selected = appState.selectedServerName == c.name;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: ListTile(
        leading: const Icon(Icons.key),
        title: Text(c.name,
            style: TextStyle(
                fontWeight:
                    selected ? FontWeight.bold : FontWeight.normal)),
        subtitle: Text(ping != null
            ? (ping < 0 ? '—' : '$ping ms')
            : c.source == 'sub'
                ? 'Subscription'
                : 'Key'),
        trailing: IconButton(
          icon: const Icon(Icons.delete, size: 20),
          onPressed: () => appState.removeCustomServer(c.id),
        ),
        onTap: () async {
          await appState.selectServer(c.name);
          widget.onPick();
        },
      ),
    );
  }

  void _showAddKeyDialog(BuildContext context) {
    final ctrl = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t('add_key')),
        content: TextField(
          controller: ctrl,
          decoration: InputDecoration(hintText: _t('add_key_hint')),
          maxLines: 3,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(_t('cancel')),
          ),
          ElevatedButton(
            onPressed: () async {
              final err = await appState.addCustomKey(ctrl.text);
              if (!ctx.mounted) return;
              Navigator.of(ctx).pop();
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                    content: Text(err == null
                        ? _t('key_added')
                        : _t(err))),
              );
            },
            child: Text(_t('ok')),
          ),
        ],
      ),
    );
  }

  void _showAddSubDialog(BuildContext context) {
    final nameCtrl = TextEditingController();
    final urlCtrl = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_t('add_sub')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtrl,
              decoration:
                  InputDecoration(hintText: _t('sub_name_hint')),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: urlCtrl,
              decoration: InputDecoration(hintText: _t('sub_url_hint')),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(_t('cancel')),
          ),
          ElevatedButton(
            onPressed: () async {
              final err =
                  await appState.addSubscription(nameCtrl.text, urlCtrl.text);
              if (!ctx.mounted) return;
              Navigator.of(ctx).pop();
              if (err != null) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(_t(err))),
                );
              }
            },
            child: Text(_t('ok')),
          ),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------------
// Redeem
// ------------------------------------------------------------------

class RedeemScreen extends StatefulWidget {
  const RedeemScreen({super.key});

  @override
  State<RedeemScreen> createState() => _RedeemScreenState();
}

class _RedeemScreenState extends State<RedeemScreen> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appState,
      builder: (context, _) {
        final accent = accentById(appState.store.themeColor);
        final dark = Theme.of(context).brightness == Brightness.dark;
        final loading = appState.redeemState == RedeemState.loading;
        return Scaffold(
          appBar: AppBar(title: Text(_t('tab_redeem'))),
          body: ScreenBackground(
            accent: accent.accent,
            dark: dark,
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (appState.isPremium)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.verified,
                          color: Colors.greenAccent),
                      title: Text(_t('premium')),
                      subtitle: Text(
                          '${_t('premium_days_left')}: ${appState.premiumDaysLeft}'),
                    ),
                  ),
                const SizedBox(height: 16),
                Text(_t('redeem_title'),
                    style: const TextStyle(
                        fontSize: 18, fontWeight: FontWeight.bold)),
                const SizedBox(height: 12),
                TextField(
                  controller: _ctrl,
                  decoration:
                      InputDecoration(hintText: _t('redeem_hint')),
                  textCapitalization: TextCapitalization.characters,
                  onSubmitted: (_) => _doRedeem(),
                ),
                const SizedBox(height: 12),
                ElevatedButton(
                  onPressed: loading ? null : _doRedeem,
                  child: loading
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : Text(_t('redeem_button')),
                ),
                if (appState.redeemState == RedeemState.success)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                        '${_t('redeem_success')} — ${appState.redeemDaysLeft} days',
                        style: const TextStyle(color: Colors.greenAccent)),
                  ),
                if (appState.redeemState == RedeemState.error)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(appState.redeemError,
                        style: const TextStyle(color: Colors.redAccent)),
                  ),
                const SizedBox(height: 24),
                Card(
                  child: ListTile(
                    title: Text(_t('device_id')),
                    subtitle: SelectableText(appState.deviceId),
                    trailing: IconButton(
                      icon: const Icon(Icons.copy, size: 20),
                      onPressed: () {
                        Clipboard.setData(
                            ClipboardData(text: appState.deviceId));
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(_t('copy'))),
                        );
                      },
                    ),
                  ),
                ),
                if (appState.store.lastRedeemedCode.isNotEmpty)
                  Card(
                    child: ListTile(
                      title: Text(_t('last_code')),
                      subtitle: Text(appState.store.lastRedeemedCode),
                    ),
                  ),
              ],
            ),
          ),
          ),
        );
      },
    );
  }

  Future<void> _doRedeem() async {
    await appState.redeem(_ctrl.text);
    if (appState.redeemState == RedeemState.success) {
      _ctrl.clear();
    }
  }
}

// ------------------------------------------------------------------
// Settings
// ------------------------------------------------------------------

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _dnsCtrl;
  late final TextEditingController _bypassCtrl;

  @override
  void initState() {
    super.initState();
    _dnsCtrl = TextEditingController(text: appState.store.customDns);
    _bypassCtrl =
        TextEditingController(text: appState.store.bypassDomains.join('\n'));
  }

  @override
  void dispose() {
    _dnsCtrl.dispose();
    _bypassCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appState,
      builder: (context, _) {
        final store = appState.store;
        final accent = accentById(store.themeColor);
        final dark = Theme.of(context).brightness == Brightness.dark;
        return Scaffold(
          appBar: AppBar(title: Text(_t('settings'))),
          body: ScreenBackground(
            accent: accent.accent,
            dark: dark,
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                _section(_t('appearance')),
                ListTile(
                  title: Text(_t('theme_mode')),
                  trailing: DropdownButton<String>(
                    value: store.theme,
                    items: ['dark', 'light', 'system']
                        .map((m) => DropdownMenuItem(
                            value: m, child: Text(_t('theme_$m'))))
                        .toList(),
                    onChanged: (v) =>
                        v != null ? appState.setThemeMode(v) : null,
                  ),
                ),
                ListTile(
                  title: Text(_t('theme_color')),
                  subtitle: Wrap(
                    spacing: 8,
                    children: kAccents
                        .map((a) => ChoiceChip(
                              label: Text(a.id == store.themeColor
                                  ? '● ${a.nameEn}'
                                  : a.nameEn),
                              selected: a.id == store.themeColor,
                              selectedColor: a.accent,
                              onSelected: (_) =>
                                  appState.setThemeColor(a.id),
                            ))
                        .toList(),
                  ),
                ),
                ListTile(
                  title: Text(_t('language')),
                  trailing: DropdownButton<String>(
                    value: store.language,
                    items: const [
                      DropdownMenuItem(value: 'my', child: Text('မြန်မာ')),
                      DropdownMenuItem(value: 'en', child: Text('English')),
                    ],
                    onChanged: (v) =>
                        v != null ? appState.setLanguage(v) : null,
                  ),
                ),
                const Divider(),
                _section(_t('connection')),
                SwitchListTile(
                  title: Text(_t('auto_connect')),
                  subtitle: Text(_t('auto_connect_sub')),
                  value: store.autoConnect,
                  onChanged: (v) => appState.setAutoConnect(v),
                ),
                SwitchListTile(
                  title: Text(_t('kill_switch')),
                  subtitle: Text(_t('kill_switch_sub')),
                  value: store.killSwitch,
                  onChanged: (v) => appState.setKillSwitch(v),
                ),
                SwitchListTile(
                  title: Text(_t('minimize_tray')),
                  value: store.minimizeToTray,
                  onChanged: (v) => appState.setMinimizeToTray(v),
                ),
                ListTile(
                  title: Text(_t('mode')),
                  subtitle: RadioGroup<String>(
                    groupValue: store.mode,
                    onChanged: (v) =>
                        v != null ? appState.setMode(v) : null,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        RadioListTile<String>(
                          title: Text(_t('mode_proxy')),
                          subtitle: Text(_t('mode_proxy_sub')),
                          value: 'proxy',
                        ),
                        // TUN is Windows-only for v1 (wintun +
                        // tun2socks); hidden on macOS, proxy only.
                        if (!Platform.isMacOS)
                          RadioListTile<String>(
                            title: Text('${_t('mode_tun')} (Beta)'),
                            subtitle: Text(_t('mode_tun_sub')),
                            value: 'tun',
                          ),
                      ],
                    ),
                  ),
                ),
                ListTile(
                  title: Text(_t('custom_dns')),
                  subtitle: TextField(
                    controller: _dnsCtrl,
                    decoration:
                        InputDecoration(hintText: _t('custom_dns_hint')),
                    onSubmitted: (v) => appState.setCustomDns(v),
                  ),
                ),
                const Divider(),
                _section(_t('split_tunnel')),
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Text(_t('split_tunnel_sub')),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: TextField(
                    controller: _bypassCtrl,
                    decoration: InputDecoration(
                        hintText: _t('split_tunnel_hint'),
                        border: const OutlineInputBorder()),
                    maxLines: 4,
                    onChanged: (v) => appState.setBypassDomains(v
                        .split('\n')
                        .map((e) => e.trim())
                        .where((e) => e.isNotEmpty)
                        .toList()),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(_t('split_tunnel_note'),
                      style: const TextStyle(color: Colors.grey)),
                ),
                const Divider(),
                _section(_t('about')),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Image.asset('assets/icon.png',
                                width: 48,
                                height: 48,
                                errorBuilder: (_, __, ___) => Icon(
                                    Icons.shield,
                                    size: 48,
                                    color: accent.accent)),
                            const SizedBox(width: 12),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(_t('app_name'),
                                    style: const TextStyle(
                                        fontSize: 18,
                                        fontWeight: FontWeight.bold)),
                                Text(_t('since_2020'),
                                    style: TextStyle(
                                        color: accent.accent,
                                        fontWeight: FontWeight.bold)),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Text(_t('about_body')),
                        const SizedBox(height: 12),
                        Text('${_t('version')}: 1.0.0 (1)'),
                      ],
                    ),
                  ),
                ),
                const Divider(),
                _section(_t('contact')),
                _contactTile(context, Icons.send, _t('channel'),
                    'https://t.me/aiohubpsmshop'),
                _contactTile(context, Icons.group, _t('group'),
                    'https://t.me/aiohubsupport'),
                _contactTile(context, Icons.person, _t('admin'),
                    'https://t.me/DoubleT2245'),
                ListTile(
                  leading: const Icon(Icons.system_update),
                  title: Text(_t('check_updates')),
                  subtitle: appState.updateCheckMessage != null
                      ? Text(_t(appState.updateCheckMessage!))
                      : null,
                  onTap: () async {
                    await appState.checkForUpdate(manual: true);
                    if (appState.updateCheckMessage != null) {
                      Future.delayed(const Duration(seconds: 3),
                          () => appState.clearUpdateCheckMessage());
                    }
                  },
                ),
                const Divider(),
                _section(_t('diagnostics')),
                ListTile(
                  title: Text(_t('stats_status')),
                  subtitle: Text(appState.core.lastStatsError.isEmpty
                      ? _t('stats_ok')
                      : '${_t('stats_failed')}: ${appState.core.lastStatsError}'),
                ),
                ListTile(
                  leading: const Icon(Icons.folder_open),
                  title: Text(_t('open_logs')),
                  subtitle: Text(_t('open_logs_sub')),
                  trailing: const Icon(Icons.open_in_new, size: 18),
                  onTap: _openLogFolder,
                ),
              ],
            ),
          ),
          ),
        );
      },
    );
  }

  Future<void> _openLogFolder() async {
    try {
      final path = appState.core.logPath;
      if (path.isEmpty) return;
      final dir = File(path).parent.path;
      if (Platform.isMacOS) {
        await Process.run('open', [dir]);
      } else {
        await Process.run('explorer.exe', [dir]);
      }
    } catch (_) {}
  }

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(title,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
      );

  Widget _contactTile(
      BuildContext context, IconData icon, String label, String url) {
    return ListTile(
      leading: Icon(icon),
      title: Text(label),
      subtitle: Text(url),
      trailing: const Icon(Icons.open_in_new, size: 18),
      onTap: () => openUrl(url),
    );
  }
}
