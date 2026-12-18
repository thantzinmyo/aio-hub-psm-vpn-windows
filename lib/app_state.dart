// App state (ViewModel): servers, premium status, redeem, custom
// keys/subscriptions, ping, selection, and the connect/disconnect
// flow. Mirrors Android's MainViewModel + VpnManager behavior.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'ads_list.dart';
import 'backend.dart';
import 'system.dart';
import 'vpn.dart';

enum ConnState { disconnected, connecting, connected, killSwitch }

enum RedeemState { idle, loading, success, error }

class AppState extends ChangeNotifier {
  final AppStore store;
  final String deviceId;
  final VpnCore core;
  final AdsListManager adsList;

  AppState({required this.store, required this.deviceId})
      : core = VpnCore(store),
        adsList = AdsListManager(store) {
    core.onUnexpectedExit = _handleUnexpectedExit;
  }

  // -- servers ------------------------------------------------------
  List<ServerInfo> servers = [];
  bool serversLoading = false;
  String serversError = '';
  bool isPremium = false;

  /// Premium-only features are enforced at connect/use time, not
  /// just in the UI: a stored ON switch does nothing for a free
  /// (or expired-Premium) device. Cached premium status is used
  /// offline, same as the rest of the app.
  bool get effectiveKillSwitch => store.killSwitch && isPremium;
  bool get effectiveAdsBlocker => store.adsBlocker && isPremium;
  bool get effectiveAutoConnect => store.autoConnect && isPremium;

  int premiumDaysLeft = 0;
  String? premiumExpiresAt;

  // -- custom servers / subscriptions -------------------------------
  List<CustomServerEntry> customServers = [];
  List<SubscriptionEntry> subscriptions = [];
  bool subLoading = false;
  String? customError;

  // -- selection ------------------------------------------------------
  String selectedServerName = '';

  // -- connection -----------------------------------------------------
  ConnState connState = ConnState.disconnected;
  String connError = '';
  ServerInfo? currentServer;
  DateTime? connectedSince;

  // -- usage ----------------------------------------------------------
  int sessionDown = 0;
  int sessionUp = 0;
  int speedDown = 0; // bytes/s
  int speedUp = 0;
  int todayDown = 0;
  int todayUp = 0;
  int totalDown = 0;
  int totalUp = 0;
  int freeUsedSeconds = 0; // local counter, merged with server truth

  int freeRemainingSeconds() => (kFreeDailyLimitSeconds - freeUsedSeconds)
      .clamp(0, kFreeDailyLimitSeconds);

  // -- ping / favorites ----------------------------------------------
  Map<String, int> pingMs = {};
  bool pingTesting = false;
  Set<String> favorites = {};

  // -- redeem / update -------------------------------------------------
  RedeemState redeemState = RedeemState.idle;
  String redeemError = '';
  int redeemDaysLeft = 0;
  UpdateInfo? updateAvailable;
  String? updateCheckMessage;
  bool freeLimitDialog = false;

  Timer? _statsTimer;
  Timer? _freeTimer;
  Timer? _persistTimer;
  int _lastCounterUp = 0;
  int _lastCounterDown = 0;
  DateTime _lastStatsAt = DateTime.now();
  String _usageDate = '';
  DateTime? _freeSessionStart;
  int _freeSessionReported = 0;
  int _reconnectTries = 0;

  String _todayDate() =>
      DateTime.now().toLocal().toIso8601String().substring(0, 10);

  Future<void> init() async {
    selectedServerName = store.selectedServerName;
    customServers = store.customServers;
    subscriptions = store.subscriptions;
    favorites = store.favorites.toSet();
    premiumDaysLeft = store.premiumDaysLeft;
    isPremium = premiumDaysLeft > 0;
    premiumExpiresAt =
        store.premiumExpiresAt.isEmpty ? null : store.premiumExpiresAt;
    // Data usage (roll the "today" bucket at midnight).
    final today = _todayDate();
    _usageDate = store.dataTodayDate;
    if (store.dataTodayDate == today) {
      todayDown = store.dataTodayDown;
      todayUp = store.dataTodayUp;
    }
    totalDown = store.dataTotalDown;
    totalUp = store.dataTotalUp;
    if (store.freeDate == today) {
      freeUsedSeconds = store.freeUsedSeconds;
    }
    await adsList.loadCached(bundledDir: await core.v2rayDir());
    await refreshStatus();
    await refreshServers();
    await checkForUpdate();
    // Ads Blocker list auto-update check on app start (only when
    // the feature is actually on; supplement daily / geosite
    // weekly gating lives in AdsListManager). Fire-and-forget:
    // never blocks startup or connecting.
    if (effectiveAdsBlocker) {
      unawaited(adsList.checkForUpdate().then((_) => notifyListeners()));
    }
    // Auto-connect (user-chosen switch, premium only, like Android).
    if (effectiveAutoConnect && selectedServerName.isNotEmpty) {
      final s = selectedServer();
      if (s != null) {
        await connect(s);
      }
    }
  }

  // -- servers / status -----------------------------------------------

  Future<void> refreshServers() async {
    serversLoading = true;
    serversError = '';
    notifyListeners();
    final list = await ApiClient.getServers(deviceId);
    serversLoading = false;
    if (list == null) {
      serversError = 'network';
    } else {
      servers = list;
    }
    notifyListeners();
  }

  Future<void> refreshStatus() async {
    final st = await ApiClient.getStatus(deviceId);
    if (st == null) return;
    isPremium = st.isPremium;
    premiumDaysLeft = st.daysLeft;
    premiumExpiresAt = st.expiresAt;
    await store.setPremiumDaysLeft(st.daysLeft);
    await store.setPremiumExpiresAt(st.expiresAt ?? '');
    // Free limit: the server is the truth — never let the local
    // counter fall below it (survives app-data clears).
    final today = _todayDate();
    if (store.freeDate != today) {
      freeUsedSeconds = 0;
      await store.setFreeUsage(date: today, usedSeconds: 0, reportedSeconds: 0);
    }
    freeUsedSeconds = max(freeUsedSeconds, st.freeUsedSeconds);
    await store.setFreeUsage(
        date: today,
        usedSeconds: freeUsedSeconds,
        reportedSeconds: store.freeReportedSeconds);
    notifyListeners();
  }

  // -- selection ------------------------------------------------------

  ServerInfo? selectedServer() {
    final custom =
        customServers.where((c) => c.name == selectedServerName).firstOrNull;
    if (custom != null) {
      return ServerInfo(
        name: custom.name,
        country: '',
        protocol: '',
        free: true, // custom servers are never premium-locked
        locked: false,
        link: custom.link,
      );
    }
    final feed = servers.where((s) => s.name == selectedServerName).firstOrNull;
    if (feed != null) return feed;
    return servers.where((s) => s.free).firstOrNull;
  }

  /// The server Home DISPLAYS — only one the user actually picked.
  /// Null when nothing was picked (Home shows no server while
  /// disconnected — Alexander's rule).
  ServerInfo? selectedServerForDisplay() {
    final custom =
        customServers.where((c) => c.name == selectedServerName).firstOrNull;
    if (custom != null) {
      return ServerInfo(
        name: custom.name,
        country: '',
        protocol: '',
        free: true,
        locked: false,
        link: custom.link,
      );
    }
    return servers.where((s) => s.name == selectedServerName).firstOrNull;
  }

  Future<void> selectServer(String name) async {
    selectedServerName = name;
    await store.setSelectedServerName(name);
    notifyListeners();
  }

  // -- connect / disconnect --------------------------------------------

  bool canConnect(ServerInfo server) {
    if (server.free && !isPremium && freeRemainingSeconds() <= 0) {
      freeLimitDialog = true;
      notifyListeners();
      return false;
    }
    return true;
  }

  Future<void> connect([ServerInfo? server]) async {
    final target = server ?? selectedServer();
    if (target == null) {
      connError = 'no_server';
      notifyListeners();
      return;
    }
    if (!canConnect(target)) return;
    final parsed = LinkParser.parse(target.link);
    if (parsed == null) {
      connError = LinkParser.isUnsupportedProtocol(target.link)
          ? 'unsupported_key'
          : 'invalid_key';
      notifyListeners();
      return;
    }
    connState = ConnState.connecting;
    connError = '';
    currentServer = target;
    notifyListeners();

    final dns = store.customDns.isEmpty
        ? <String>[]
        : store.customDns
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();
    final ok = await core.start(
      server: parsed,
      serverAddress: parsed.address,
      dnsServers: dns,
      bypassDomains: store.bypassDomains,
      mode: store.mode,
      adsBlocker: effectiveAdsBlocker,
      adsList: adsList,
    );
    if (!ok) {
      connState = ConnState.disconnected;
      connError = core.error;
      currentServer = null;
      notifyListeners();
      return;
    }
    ApiClient.useLocalProxy = true;
    connState = ConnState.connected;
    connectedSince = DateTime.now();
    _reconnectTries = 0;
    _lastCounterUp = 0;
    _lastCounterDown = 0;
    sessionUp = 0;
    sessionDown = 0;
    _lastStatsAt = DateTime.now();
    if (target.free && !isPremium) {
      _freeSessionStart = DateTime.now();
      _freeSessionReported = 0;
    }
    _statsTimer?.cancel();
    _statsTimer =
        Timer.periodic(const Duration(seconds: 3), (_) => _statsTick());
    _freeTimer?.cancel();
    _freeTimer =
        Timer.periodic(const Duration(seconds: 60), (_) => _freeTick());
    _persistTimer?.cancel();
    _persistTimer =
        Timer.periodic(const Duration(seconds: 30), (_) => _persistUsage());
    notifyListeners();
  }

  Future<void> disconnect() async {
    _statsTimer?.cancel();
    _freeTimer?.cancel();
    _persistTimer?.cancel();
    _statsTimer = null;
    _freeTimer = null;
    _persistTimer = null;
    await _reportFreeRemainder();
    if (core.state != CoreState.stopped) {
      await core.stop(userInitiated: true);
    }
    ApiClient.useLocalProxy = false;
    await _persistUsage();
    connState = ConnState.disconnected;
    currentServer = null;
    connectedSince = null;
    sessionUp = 0;
    sessionDown = 0;
    speedUp = 0;
    speedDown = 0;
    notifyListeners();
  }

  void _handleUnexpectedExit() {
    // The core died while it should be running.
    ApiClient.useLocalProxy = false;
    if (effectiveKillSwitch) {
      // Kill Switch ON: the proxy is deliberately LEFT pointing at
      // the dead local port (fail closed). Try to reconnect a few
      // times; the user can Disconnect to restore the proxy.
      connState = ConnState.killSwitch;
      connError = 'core_died';
      notifyListeners();
      _tryReconnect();
    } else {
      // Kill Switch OFF: restore the user's proxy, show disconnected.
      unawaited(_restoreAfterCrash());
    }
  }

  Future<void> _restoreAfterCrash() async {
    if (core.state != CoreState.stopped) {
      await core.stop(userInitiated: true);
    }
    connState = ConnState.disconnected;
    currentServer = null;
    connectedSince = null;
    connError = 'core_died';
    notifyListeners();
  }

  Future<void> _tryReconnect() async {
    final target = currentServer;
    if (target == null) return;
    while (_reconnectTries < 3 && connState == ConnState.killSwitch) {
      _reconnectTries++;
      await Future.delayed(const Duration(seconds: 2));
      if (connState != ConnState.killSwitch) return;
      final parsed = LinkParser.parse(target.link);
      if (parsed == null) return;
      final ok = await core.start(
        server: parsed,
        serverAddress: parsed.address,
        dnsServers: store.customDns.isEmpty
            ? <String>[]
            : store.customDns
                .split(',')
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)
                .toList(),
        bypassDomains: store.bypassDomains,
        mode: store.mode,
        adsBlocker: effectiveAdsBlocker,
        adsList: adsList,
      );
      if (ok) {
        ApiClient.useLocalProxy = true;
        connState = ConnState.connected;
        connectedSince = DateTime.now();
        _reconnectTries = 0;
        notifyListeners();
        return;
      }
    }
    // Still dead after 3 tries — stay in Kill Switch (proxy held).
    connError = 'reconnect_failed';
    notifyListeners();
  }

  // -- stats / usage ---------------------------------------------------

  Future<void> _statsTick() async {
    if (connState != ConnState.connected) return;
    final now = DateTime.now();
    final stats = await core.queryStats();
    if (stats == null) return;
    final (up, down) = stats;
    final dt = now.difference(_lastStatsAt).inMilliseconds / 1000.0;
    if (dt > 0 && _lastCounterUp > 0) {
      speedUp = ((up - _lastCounterUp) / dt).round().clamp(0, 1 << 62);
      speedDown = ((down - _lastCounterDown) / dt).round().clamp(0, 1 << 62);
    }
    // Counters are cumulative per core process; only count forward
    // deltas (a reconnect restarts them at 0). In-memory today/total
    // are the source of truth; _persistUsage writes them out.
    final today = _todayDate();
    if (_usageDate != today) {
      _usageDate = today;
      todayDown = 0;
      todayUp = 0;
    }
    var dUp = 0;
    var dDown = 0;
    if (up >= _lastCounterUp) dUp = up - _lastCounterUp;
    if (down >= _lastCounterDown) dDown = down - _lastCounterDown;
    sessionUp += dUp;
    sessionDown += dDown;
    todayUp += dUp;
    todayDown += dDown;
    totalUp += dUp;
    totalDown += dDown;
    _lastCounterUp = up;
    _lastCounterDown = down;
    _lastStatsAt = now;
    notifyListeners();
  }

  Future<void> _freeTick() async {
    if (connState != ConnState.connected) return;
    final s = currentServer;
    if (s == null || !s.free || isPremium) return;
    final start = _freeSessionStart;
    if (start == null) return;
    final elapsed = DateTime.now().difference(start).inSeconds;
    final delta = elapsed - _freeSessionReported;
    if (delta <= 0) return;
    _freeSessionReported = elapsed;
    freeUsedSeconds += delta;
    await store.setFreeUsage(
        date: _todayDate(),
        usedSeconds: freeUsedSeconds,
        reportedSeconds: freeUsedSeconds);
    await ApiClient.reportFreeUsage(deviceId, _todayDate(), delta);
    if (freeRemainingSeconds() <= 0) {
      // Free time ran out mid-connection — stop like Android does.
      freeLimitDialog = true;
      await disconnect();
    }
    notifyListeners();
  }

  Future<void> _reportFreeRemainder() async {
    final s = currentServer;
    if (s == null || !s.free || isPremium) return;
    final start = _freeSessionStart;
    if (start == null) return;
    final elapsed = DateTime.now().difference(start).inSeconds;
    final delta = elapsed - _freeSessionReported;
    if (delta > 0) {
      freeUsedSeconds += delta;
      await store.setFreeUsage(
          date: _todayDate(),
          usedSeconds: freeUsedSeconds,
          reportedSeconds: freeUsedSeconds);
      await ApiClient.reportFreeUsage(deviceId, _todayDate(), delta);
    }
    _freeSessionStart = null;
  }

  Future<void> _persistUsage() async {
    await store.setDataUsage(
      date: _usageDate.isEmpty ? _todayDate() : _usageDate,
      todayDown: todayDown,
      todayUp: todayUp,
      totalDown: totalDown,
      totalUp: totalUp,
    );
  }

  // -- ping -------------------------------------------------------------

  Future<void> testPing() async {
    if (pingTesting) return;
    pingTesting = true;
    pingMs = {};
    notifyListeners();
    final targets = <({String name, String address, int port})>[];
    for (final s in servers) {
      if (s.link.isEmpty) continue;
      final p = LinkParser.parse(s.link);
      if (p == null) continue;
      if (p is Hysteria2Server) {
        targets.add((name: s.name, address: '', port: 0));
        continue;
      }
      targets.add((name: s.name, address: p.address, port: p.port));
    }
    for (final c in customServers) {
      final p = LinkParser.parse(c.link);
      if (p == null) continue;
      if (p is Hysteria2Server) {
        targets.add((name: c.name, address: '', port: 0));
        continue;
      }
      targets.add((name: c.name, address: p.address, port: p.port));
    }
    pingMs = await pingAll(targets);
    pingTesting = false;
    notifyListeners();
  }

  // -- favorites ----------------------------------------------------------

  Future<void> toggleFavorite(String name) async {
    final next = favorites.toSet();
    if (next.contains(name)) {
      next.remove(name);
    } else {
      next.add(name);
    }
    favorites = next;
    await store.setFavorites(next.toList());
    notifyListeners();
  }

  // -- redeem ---------------------------------------------------------------

  Future<void> redeem(String code) async {
    final clean = code.trim().toUpperCase().replaceAll(' ', '');
    if (clean.isEmpty) {
      redeemState = RedeemState.error;
      redeemError = 'empty_code';
      notifyListeners();
      return;
    }
    redeemState = RedeemState.loading;
    redeemError = '';
    notifyListeners();
    final res = await ApiClient.redeem(clean, deviceId);
    if (res.ok) {
      isPremium = true;
      premiumDaysLeft = res.daysLeft;
      premiumExpiresAt = res.expiresAt;
      redeemDaysLeft = res.daysLeft;
      await store.setPremiumDaysLeft(res.daysLeft);
      await store.setPremiumExpiresAt(res.expiresAt ?? '');
      await store.setLastRedeemedCode(clean);
      redeemState = RedeemState.success;
      await refreshServers();
    } else {
      redeemState = RedeemState.error;
      redeemError = res.message;
    }
    notifyListeners();
  }

  void resetRedeemState() {
    redeemState = RedeemState.idle;
    redeemError = '';
    notifyListeners();
  }

  // -- update ---------------------------------------------------------------

  Future<void> checkForUpdate({bool manual = false}) async {
    final info = await (Platform.isMacOS
        ? ApiClient.getMacUpdate()
        : ApiClient.getWindowsUpdate());
    if (info == null) {
      if (manual) updateCheckMessage = 'check_failed';
      notifyListeners();
      return;
    }
    if (info.versionCode > kAppVersionCode) {
      updateAvailable = info;
      if (manual) updateCheckMessage = null;
    } else if (manual) {
      updateCheckMessage = 'up_to_date';
    }
    notifyListeners();
  }

  void dismissUpdate() {
    updateAvailable = null;
    notifyListeners();
  }

  // -- settings -----------------------------------------------------------

  Future<void> setThemeMode(String v) async {
    await store.setTheme(v);
    notifyListeners();
  }

  Future<void> setThemeColor(String v) async {
    await store.setThemeColor(v);
    notifyListeners();
  }

  Future<void> setLanguage(String v) async {
    await store.setLanguage(v);
    notifyListeners();
  }

  /// Premium-only switches: turning ON requires Premium (returns
  /// false so the UI can show the redeem prompt); turning OFF is
  /// always allowed.
  Future<bool> setAutoConnect(bool v) async {
    if (v && !isPremium) return false;
    await store.setAutoConnect(v);
    notifyListeners();
    return true;
  }

  Future<bool> setKillSwitch(bool v) async {
    if (v && !isPremium) return false;
    await store.setKillSwitch(v);
    notifyListeners();
    return true;
  }

  Future<bool> setAdsBlocker(bool v) async {
    if (v && !isPremium) return false;
    await store.setAdsBlocker(v);
    notifyListeners();
    if (v) {
      // Fresh list check when the toggle is enabled (daily/weekly
      // gating inside; first geosite download is immediate).
      unawaited(adsList.checkForUpdate().then((_) => notifyListeners()));
    }
    return true;
  }

  Future<void> setCustomDns(String v) async {
    await store.setCustomDns(v.trim());
    notifyListeners();
  }

  Future<void> setMode(String v) async {
    await store.setMode(v);
    notifyListeners();
  }

  Future<void> setMinimizeToTray(bool v) async {
    await store.setMinimizeToTray(v);
    notifyListeners();
  }

  Future<void> setBypassDomains(List<String> v) async {
    await store.setBypassDomains(v);
    notifyListeners();
  }

  void clearUpdateCheckMessage() {
    updateCheckMessage = null;
    notifyListeners();
  }

  // -- custom servers / subscriptions ----------------------------------------

  String _uniqueCustomName(String base) {
    final taken = customServers.map((e) => e.name).toSet();
    if (!taken.contains(base)) return base;
    var n = 2;
    while (taken.contains('$base $n')) {
      n++;
    }
    return '$base $n';
  }

  /// Returns null on success, or an error key.
  Future<String?> addCustomKey(String link) async {
    final raw = link.trim();
    if (raw.isEmpty) return 'empty_key';
    if (LinkParser.isUnsupportedProtocol(raw)) return 'unsupported_key';
    if (LinkParser.parse(raw) == null) return 'invalid_key';
    if (customServers.any((e) => e.link == raw)) return 'key_already_added';
    final name = _uniqueCustomName(LinkParser.displayName(raw));
    final entry = CustomServerEntry(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      name: name,
      link: raw,
      source: 'manual',
    );
    customServers = [...customServers, entry];
    await store.setCustomServers(customServers);
    unawaited(ApiClient.reportKey(deviceId, name, 'key', raw));
    notifyListeners();
    return null;
  }

  Future<void> removeCustomServer(String id) async {
    final item = customServers.where((e) => e.id == id).firstOrNull;
    customServers = customServers.where((e) => e.id != id).toList();
    await store.setCustomServers(customServers);
    if (item != null && selectedServerName == item.name) {
      selectedServerName = '';
      await store.setSelectedServerName('');
    }
    notifyListeners();
  }

  Future<String?> addSubscription(String name, String url) async {
    final cleanUrl = url.trim();
    if (!cleanUrl.startsWith('https://')) return 'invalid_sub_url';
    if (subLoading) return null;
    subLoading = true;
    customError = null;
    notifyListeners();
    try {
      final body = await _fetchText(cleanUrl);
      if (body == null) {
        customError = 'sub_failed';
        return 'sub_failed';
      }
      final links = parseSubscriptionBody(body);
      if (links.isEmpty) {
        customError = 'sub_empty';
        return 'sub_empty';
      }
      final existing =
          subscriptions.where((s) => s.url == cleanUrl).firstOrNull;
      final displayName = name.trim().isNotEmpty
          ? name.trim()
          : (Uri.tryParse(cleanUrl)?.host ?? cleanUrl);
      final sub = SubscriptionEntry(
        id: existing?.id ?? DateTime.now().microsecondsSinceEpoch.toString(),
        name: displayName,
        url: cleanUrl,
        lastRefresh: DateTime.now().millisecondsSinceEpoch,
      );
      subscriptions = [
        ...subscriptions.where((s) => s.id != sub.id),
        sub,
      ];
      await store.setSubscriptions(subscriptions);
      await _importSubscriptionServers(sub, links);
      if (existing == null) {
        unawaited(ApiClient.reportKey(deviceId, sub.name, 'sub', cleanUrl));
      }
      return null;
    } finally {
      subLoading = false;
      notifyListeners();
    }
  }

  /// Refresh every subscription, one after another (the My Servers
  /// header button in Kotlin's Servers screen).
  Future<void> refreshSubscriptions() async {
    for (final sub in [...subscriptions]) {
      await refreshSubscription(sub.id);
    }
  }

  Future<void> refreshSubscription(String id) async {
    final sub = subscriptions.where((s) => s.id == id).firstOrNull;
    if (sub == null || subLoading) return;
    subLoading = true;
    notifyListeners();
    try {
      final body = await _fetchText(sub.url);
      if (body == null) {
        customError = 'sub_failed';
        return;
      }
      final links = parseSubscriptionBody(body);
      if (links.isEmpty) {
        customError = 'sub_empty';
        return;
      }
      subscriptions = subscriptions
          .map((s) => s.id == id
              ? SubscriptionEntry(
                  id: s.id,
                  name: s.name,
                  url: s.url,
                  lastRefresh: DateTime.now().millisecondsSinceEpoch)
              : s)
          .toList();
      await store.setSubscriptions(subscriptions);
      await _importSubscriptionServers(sub, links);
    } finally {
      subLoading = false;
      notifyListeners();
    }
  }

  Future<void> removeSubscription(String id) async {
    final names =
        customServers.where((e) => e.subId == id).map((e) => e.name).toSet();
    customServers = customServers.where((e) => e.subId != id).toList();
    subscriptions = subscriptions.where((s) => s.id != id).toList();
    await store.setCustomServers(customServers);
    await store.setSubscriptions(subscriptions);
    if (names.contains(selectedServerName)) {
      selectedServerName = '';
      await store.setSelectedServerName('');
    }
    notifyListeners();
  }

  Future<void> _importSubscriptionServers(
      SubscriptionEntry sub, List<String> links) async {
    final kept = customServers.where((e) => e.subId != sub.id).toList();
    final old = customServers.where((e) => e.subId == sub.id).toList();
    final fresh = <CustomServerEntry>[];
    for (final link in links) {
      if (LinkParser.parse(link) == null) continue;
      if (kept.any((e) => e.link == link)) continue;
      if (fresh.any((e) => e.link == link)) continue;
      final existing = old.where((e) => e.link == link).firstOrNull;
      if (existing != null) {
        fresh.add(existing);
      } else {
        final taken =
            {...kept.map((e) => e.name), ...fresh.map((e) => e.name)}.toSet();
        var name = LinkParser.displayName(link);
        if (taken.contains(name)) {
          var n = 2;
          while (taken.contains('$name $n')) {
            n++;
          }
          name = '$name $n';
        }
        fresh.add(CustomServerEntry(
          id: '${sub.id}_${fresh.length}_${DateTime.now().microsecondsSinceEpoch}',
          name: name,
          link: link,
          source: 'sub',
          subId: sub.id,
        ));
      }
    }
    customServers = [...kept, ...fresh];
    await store.setCustomServers(customServers);
    notifyListeners();
  }

  Future<String?> _fetchText(String url) async {
    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 15);
      client.findProxy = (uri) =>
          ApiClient.useLocalProxy ? 'PROXY 127.0.0.1:$kHttpPort' : 'DIRECT';
      try {
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set('User-Agent', kUserAgent);
        final res = await req.close().timeout(const Duration(seconds: 30));
        if (res.statusCode != 200) return null;
        final body = await res.transform(utf8.decoder).join();
        if (body.length > 5 * 1024 * 1024) return null;
        return body;
      } finally {
        client.close();
      }
    } catch (_) {
      return null;
    }
  }
}

/// Parse a subscription body (plain lines, or base64 of lines) into
/// server links.
List<String> parseSubscriptionBody(String body) {
  const schemes = [
    'vmess://',
    'vless://',
    'ss://',
    'trojan://',
    'hysteria2://',
    'hy2://',
    'socks://',
    'socks5://',
  ];
  List<String> splitLines(String text) => text
      .split(RegExp(r'[\r\n]+'))
      .map((e) => e.trim())
      .where((e) =>
          e.isNotEmpty && schemes.any((s) => e.toLowerCase().startsWith(s)))
      .toList();
  var links = splitLines(body);
  if (links.isNotEmpty) return links;
  // Whole body may be base64-encoded.
  try {
    var s = body.trim().replaceAll(' ', '').replaceAll('\n', '');
    s = s.replaceAll('-', '+').replaceAll('_', '/');
    while (s.length % 4 != 0) {
      s += '=';
    }
    final decoded = utf8.decode(base64Decode(s));
    links = splitLines(decoded);
  } catch (_) {}
  return links;
}
