// Network doctor: an ordered list of checks that run one after another and
// feed a plain-language verdict (see verdict.dart). Every check that touches
// the outside world goes through [DiagProbes], so tests inject canned results
// and never open a socket.

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart' show Icons;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../../core/models.dart';
import '../../services/probe_diagnostics.dart';
import '../../services/tcp_ping.dart';
import '../../state/app_state.dart';
import '../../state/commands.dart';
import '../../state/feature_service.dart';
import 'doctor_widgets.dart';

enum StepStatus { ok, warn, fail, skipped }

/// Outcome of one step. [detail] is either an l10n key (`doctor.timeout`,
/// `unit.ms` with [args]) or a raw string the UI shows as-is: `L10n` returns
/// unknown keys unchanged, so one field serves both. [mono] marks numeric
/// details (latency, skew, file counts) the UI sets in monospace.
class StepResult {
  const StepResult(this.status, [this.detail]) : args = const {}, mono = false;

  const StepResult.value(this.status, this.detail, this.args) : mono = true;

  /// "23 мс" — the detail of every latency-style step.
  factory StepResult.ms(StepStatus status, int ms) =>
      StepResult.value(status, 'unit.ms', {'n': '$ms'});

  final StepStatus status;
  final String? detail;
  final Map<String, String> args;
  final bool mono;

  bool get isOk => status == StepStatus.ok;
  bool get isFail => status == StepStatus.fail;

  @override
  String toString() => 'StepResult(${status.name}, $detail)';
}

/// One check: [id] doubles as the l10n key of its title.
class DiagStep {
  const DiagStep({required this.id, required this.run, this.timeout});
  final String id;
  final Future<StepResult> Function() run;
  final Duration? timeout;
}

/// The I/O behind every step. A null field means "the real thing"; tests
/// replace fields (or use [DiagProbes.canned]) so nothing reaches the
/// network. Parameters carry what the runner resolved from the app state
/// (target host, proxy tag, URL), so a test can assert on them too.
class DiagProbes {
  DiagProbes({
    this.internet,
    this.server,
    this.core,
    this.tunnel,
    this.dns,
    this.leak,
    this.rulesets,
    this.clock,
  });

  /// Every step answers with a fixed result ([fallback] for the rest).
  factory DiagProbes.canned(
    Map<String, StepResult> results, {
    StepResult fallback = const StepResult(StepStatus.ok),
  }) {
    Future<StepResult> of(String id) async => results[id] ?? fallback;
    return DiagProbes(
      internet: () => of(Diagnostics.internetId),
      server: (_, _) => of(Diagnostics.serverId),
      core: () => of(Diagnostics.coreId),
      tunnel: (_, _) => of(Diagnostics.tunnelId),
      dns: (_, _) => of(Diagnostics.dnsId),
      leak: () => of(Diagnostics.leakId),
      rulesets: (_) => of(Diagnostics.rulesetsId),
      clock: (_) => of(Diagnostics.clockId),
    );
  }

  Future<StepResult> Function()? internet;
  Future<StepResult> Function(String host, int port)? server;
  Future<StepResult> Function()? core;
  Future<StepResult> Function(String tag, String url)? tunnel;
  Future<StepResult> Function(String tag, String url)? dns;
  Future<StepResult> Function()? leak;
  Future<StepResult> Function(String dir)? rulesets;
  Future<StepResult> Function(String url)? clock;
}

/// Pure: the clock step from the server's `Date` header and the local time.
/// Reality / VMess break silently once the skew passes a minute or so, hence
/// the 90 s line.
StepResult clockResult(DateTime server, DateTime now) {
  final skew = now.difference(server).inSeconds;
  return StepResult.value(
    skew.abs() > Diagnostics.maxSkew.inSeconds
        ? StepStatus.fail
        : StepStatus.ok,
    'unit.sec',
    {'n': skew > 0 ? '+$skew' : '$skew'},
  );
}

/// Pure: the leak step from the real and the tunnel-exit IP.
StepResult leakResult(String? real, String? exit) {
  if (real == null || exit == null || real.isEmpty || exit.isEmpty) {
    return const StepResult(StepStatus.warn, 'doctor.leakUnknown');
  }
  if (real == exit) return const StepResult(StepStatus.fail, 'doctor.leakSame');
  return const StepResult(StepStatus.ok, 'doctor.leakOk');
}

/// Step-by-step network diagnostics. Runs only when asked ([run]); streams
/// progress through [notifyListeners] ([results], [running], [currentStep]).
class Diagnostics extends FeatureService {
  Diagnostics(super.app, super.features);

  static const internetId = 'doctor.internet';
  static const serverId = 'doctor.server';
  static const coreId = 'doctor.core';
  static const tunnelId = 'doctor.tunnel';
  static const dnsId = 'doctor.dns';
  static const leakId = 'doctor.leak';
  static const rulesetsId = 'doctor.rulesets';
  static const clockId = 'doctor.clock';

  /// Step order; the UI renders one row per id.
  static const stepIds = [
    internetId,
    serverId,
    coreId,
    tunnelId,
    dnsId,
    leakId,
    rulesetsId,
    clockId,
  ];

  /// Hard cap per step: a hung probe never blocks the list.
  static const stepTimeout = Duration(seconds: 5);
  static const maxSkew = Duration(seconds: 90);

  /// Measures reachability of a DoH endpoint through the selected proxy.
  /// It does not inspect a DNS answer or verify the device's DNS routing.
  static const dnsProbeUrl = 'https://dns.google/resolve?name=example.com';
  static const fallbackProbeUrl = 'https://www.gstatic.com/generate_204';
  static const secondProbeUrl = 'https://speed.cloudflare.com/__down?bytes=0';

  DiagProbes probes = DiagProbes();

  /// Results in step order (a step is absent until it has run).
  final Map<String, StepResult> results = {};
  bool running = false;
  String? currentStep;

  /// When the last full run finished (null until one has).
  DateTime? finishedAt;

  /// The previous report described a different server, session or setup.
  bool connectionChanged = false;

  /// Cancelled or restarted runs bump this so their late results are dropped.
  int _gen = 0;
  bool _disposed = false;
  bool _listening = false;
  Object? _reportScope;

  bool get complete => !running && results.isNotEmpty;

  Object _connectionScope() => (
        app.vpnState.status,
        app.activeNode?.id,
        app.proxyGroup?.current,
        app.sessionSince,
        app.lastBuilt,
        app.settings.core,
        app.settings.captureMode,
        app.settings.tunStack,
        app.settings.antiDpi,
        app.settings.killSwitch,
        app.settings.autoSelect,
        app.settings.probeUrl,
        app.routing.preset,
        app.chain.active,
        app.chain.entryNodeId,
      );

  void _listen() {
    if (_listening) return;
    _listening = true;
    app.addListener(_onApp);
  }

  void _onApp() {
    if (_disposed || _reportScope == null || _reportScope == _connectionScope()) return;
    // A completed report is just as stale as an in-flight result. Clear it
    // before the UI can copy old evidence with the new setup's metadata.
    _gen++;
    _reportScope = null;
    results.clear();
    running = false;
    currentStep = null;
    finishedAt = null;
    connectionChanged = true;
    _notify();
  }

  @override
  Future<void> load() async {
    features.commands.register(
      AppCommand(
        id: 'doctor.run',
        titleKey: 'doctor.title',
        group: 'palette.g.tools',
        icon: Icons.troubleshoot_rounded,
        keywords: const ['diagnostics', 'doctor', 'диагностика', 'проверка'],
        run: showDoctorSheet,
      ),
    );
  }

  List<DiagStep> steps() => [
    DiagStep(id: internetId, run: _internet),
    DiagStep(id: serverId, run: _server),
    DiagStep(id: coreId, run: _core),
    DiagStep(id: tunnelId, run: _tunnel, timeout: const Duration(seconds: 12)),
    DiagStep(id: dnsId, run: _dns),
    DiagStep(id: leakId, run: _leak),
    DiagStep(id: rulesetsId, run: _rulesets),
    DiagStep(id: clockId, run: _clock),
  ];

  /// A failed public check must not hide local core or proxy diagnostics:
  /// the public endpoint may itself be blocked or routed through a bad tunnel.
  Future<void> run() async {
    if (_disposed) return;
    _listen();
    final gen = ++_gen;
    final scope = _reportScope = _connectionScope();
    results.clear();
    finishedAt = null;
    connectionChanged = false;
    running = true;
    currentStep = null;
    _notify();
    final all = steps();
    for (final step in all) {
      if (gen != _gen) return;
      currentStep = step.id;
      _notify();
      if (gen != _gen) return;
      final r = await _guard(step.run, timeout: step.timeout);
      if (gen != _gen) return;
      if (scope != _connectionScope()) {
        _onApp();
        return;
      }
      results[step.id] = r;
      _notify();
    }
    if (gen != _gen) return;
    running = false;
    currentStep = null;
    finishedAt = now();
    _notify();
  }

  /// Stops after the step in flight; results gathered so far stay.
  void cancel() {
    if (!running) return;
    _gen++;
    running = false;
    currentStep = null;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _gen++;
    _disposed = true;
    if (_listening) app.removeListener(_onApp);
    super.dispose();
  }

  Future<StepResult> _guard(
    Future<StepResult> Function() f, {
    Duration? timeout,
  }) async {
    try {
      return await f().timeout(timeout ?? stepTimeout);
    } on TimeoutException {
      return const StepResult(StepStatus.fail, 'doctor.timeout');
    } catch (_) {
      return const StepResult(StepStatus.fail, 'doctor.error');
    }
  }

  // ------------------------------------------------------------ steps

  Future<StepResult> _internet() => (probes.internet ?? _internetDefault)();

  /// A raw TCP connect to 1.1.1.1:443 (no DNS involved) plus a lookup of
  /// example.com: together they tell "no network" from "DNS is broken".
  Future<StepResult> _internetDefault() async {
    if (!networkAllowed) {
      return const StepResult(StepStatus.fail, 'doctor.timeout');
    }
    final ping = tcpPing('1.1.1.1', 443, timeout: const Duration(seconds: 4));
    final lookup = InternetAddress.lookup('example.com')
        .timeout(const Duration(seconds: 4))
        .then((a) => a.isNotEmpty, onError: (_) => false);
    final ms = await ping;
    final dns = await lookup;
    if (ms != null && dns) return StepResult.ms(StepStatus.ok, ms);
    if (ms != null) {
      return const StepResult(StepStatus.warn, 'doctor.dnsBroken');
    }
    if (dns) return const StepResult(StepStatus.warn, 'doctor.tcpBlocked');
    return const StepResult(StepStatus.fail, 'doctor.timeout');
  }

  /// The host the tunnel actually dials first: the chain entry when the
  /// double VPN is on, otherwise the active node.
  Future<StepResult> _server() {
    final node =
        (app.chain.active ? app.nodeById(app.chain.entryNodeId) : null) ??
        app.activeNode;
    if (node == null || node.server.isEmpty || node.port <= 0) {
      return Future.value(
        const StepResult(StepStatus.skipped, 'doctor.noServer'),
      );
    }
    if (const {
      ProxyProtocol.hysteria,
      ProxyProtocol.hysteria2,
      ProxyProtocol.tuic,
      ProxyProtocol.wireguard,
      ProxyProtocol.amneziawg,
    }.contains(node.protocol)) {
      return Future.value(
        const StepResult(StepStatus.skipped, 'doctor.udpServer'),
      );
    }
    return (probes.server ?? _serverDefault)(node.server, node.port);
  }

  Future<StepResult> _serverDefault(String host, int port) async {
    if (!networkAllowed) {
      return const StepResult(StepStatus.fail, 'doctor.timeout');
    }
    final ms = await tcpPing(host, port, timeout: const Duration(seconds: 4));
    return ms == null
        ? const StepResult(StepStatus.fail, 'doctor.timeout')
        : StepResult.ms(StepStatus.ok, ms);
  }

  Future<StepResult> _core() => (probes.core ?? _coreDefault)();

  /// A cached version proves installation only; a connected desktop must
  /// answer a fresh authenticated health request.
  Future<StepResult> _coreDefault() async {
    if (app.isDesktopPlatform) {
      if (app.connected) {
        final engine = app.engine;
        if (engine == null) {
          return const StepResult(StepStatus.fail, 'doctor.noApi');
        }
        try {
          final health = await engine.health();
          return health.ok
              ? const StepResult(StepStatus.ok, 'doctor.coreOk')
              : const StepResult(StepStatus.fail, 'doctor.noApi');
        } catch (_) {
          return const StepResult(StepStatus.fail, 'doctor.noApi');
        }
      }
      final v = app.coreVersion;
      return v == null
          ? const StepResult(StepStatus.fail, 'doctor.noCore')
          : StepResult.value(StepStatus.ok, v, const {});
    }
    await app.vpn.currentState();
    return const StepResult(StepStatus.ok, 'doctor.coreOk');
  }

  Future<StepResult> _tunnel() async {
    if (!app.connected) {
      return const StepResult(StepStatus.skipped, 'doctor.skipped');
    }
    final gen = _gen;
    final scope = _connectionScope();
    final probe = probes.tunnel ?? _delayDefault;
    final url = app.settings.probeUrl;
    final primary = await probe(kProxySelector, url);
    if (!primary.isFail || gen != _gen || scope != _connectionScope()) return primary;
    final fallback = Uri.tryParse(url)?.host == Uri.parse(fallbackProbeUrl).host
        ? secondProbeUrl
        : fallbackProbeUrl;
    final secondary = await probe(kProxySelector, fallback);
    if (secondary.isOk) {
      return const StepResult(StepStatus.warn, 'doctor.probeService');
    }
    return primary;
  }

  Future<StepResult> _dns() {
    if (!app.connected) {
      return Future.value(
        const StepResult(StepStatus.skipped, 'doctor.skipped'),
      );
    }
    return (probes.dns ?? _delayDefault)(kProxySelector, dnsProbeUrl);
  }

  /// A real URL test through the selector via the Clash API.
  Future<StepResult> _delayDefault(String tag, String url) async {
    final c = app.clash;
    if (c == null) return const StepResult(StepStatus.skipped, 'doctor.noApi');
    final result = await c.probe(tag, url: url, timeoutMs: 4000);
    if (result.delayMs case final ms?) return StepResult.ms(StepStatus.ok, ms);
    return StepResult(
      StepStatus.fail,
      probeFailureKey(result.failure ?? ProbeFailure.unknown),
    );
  }

  Future<StepResult> _leak() {
    if (!app.connected) {
      return Future.value(
        const StepResult(StepStatus.skipped, 'doctor.skipped'),
      );
    }
    return (probes.leak ?? _leakDefault)();
  }

  Future<StepResult> _leakDefault() async {
    final n = features.netcheck;
    await n.refresh(manual: true);
    if (n.error || n.checking) {
      return const StepResult(StepStatus.skipped, 'doctor.skipped');
    }
    return leakResult(n.realIp?.ip, n.exitIp?.ip);
  }

  Future<StepResult> _rulesets() async {
    if (app.isIOS) {
      return const StepResult(StepStatus.skipped, 'doctor.skippedIos');
    }
    final dir = '${await app.store.cacheDir()}/rulesets';
    return (probes.rulesets ?? _rulesetsDefault)(dir);
  }

  /// Missing rule-sets are a warning, not a failure: sing-box downloads
  /// them on first use, but until then presets route less than they claim.
  Future<StepResult> _rulesetsDefault(String dir) async {
    final d = Directory(dir);
    if (!await d.exists()) {
      return const StepResult(StepStatus.warn, 'doctor.rulesetsNone');
    }
    var n = 0;
    await for (final e in d.list()) {
      if (e is File && e.path.endsWith('.srs')) n++;
    }
    return n == 0
        ? const StepResult(StepStatus.warn, 'doctor.rulesetsNone')
        : StepResult.value(StepStatus.ok, 'doctor.rulesetsN', {'n': '$n'});
  }

  Future<StepResult> _clock() =>
      (probes.clock ?? _clockDefault)(app.settings.probeUrl);

  /// HEAD to the probe URL: every HTTP response carries a `Date` header, so
  /// even a 405 gives a trustworthy server clock.
  Future<StepResult> _clockDefault(String url) async {
    if (!networkAllowed) {
      return const StepResult(StepStatus.warn, 'doctor.clockUnknown');
    }
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) {
      return const StepResult(StepStatus.warn, 'doctor.clockUnknown');
    }
    final s = app.settings;
    final http.Client client = (app.connected &&
            app.isDesktopPlatform &&
            s.captureMode == CaptureMode.systemProxy)
        ? IOClient(HttpClient()..findProxy = (_) => 'PROXY 127.0.0.1:${s.mixedPort}')
        : features.httpClient();
    try {
      final r = await client.head(uri).timeout(const Duration(seconds: 4));
      final date = r.headers['date'];
      if (date == null) {
        return const StepResult(StepStatus.warn, 'doctor.clockUnknown');
      }
      return clockResult(HttpDate.parse(date), now());
    } catch (_) {
      return const StepResult(StepStatus.warn, 'doctor.clockUnknown');
    } finally {
      client.close();
    }
  }
}
