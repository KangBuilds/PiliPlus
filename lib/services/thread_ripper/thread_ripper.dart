import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;

import 'package:PiliPlus/services/thread_ripper/candidates.dart';
import 'package:PiliPlus/services/thread_ripper/fetcher.dart';
import 'package:PiliPlus/services/thread_ripper/host_book.dart';
import 'package:PiliPlus/services/thread_ripper/job.dart';
import 'package:PiliPlus/services/thread_ripper/range.dart';
import 'package:PiliPlus/utils/connectivity_utils.dart';
import 'package:PiliPlus/utils/device_conditions.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

final threadRipper = ThreadRipper(
  report: Utils.reportError,
  loadHosts: _loadHosts,
  saveHosts: _saveHosts,
);

/// Host speeds older than this say little about the network of today.
const _hostsMaxAgeMs = 3 * 24 * 60 * 60 * 1000;

Map<String, List<double>>? _loadHosts() {
  try {
    final saved = GStorage.localCache.get(LocalCacheKey.ripperHosts);
    if (saved is! Map) return null;
    final at = saved['at'];
    final hosts = saved['hosts'];
    if (at is! int || hosts is! Map) return null;
    if (DateTime.now().millisecondsSinceEpoch - at > _hostsMaxAgeMs) {
      return null;
    }
    return {
      for (final MapEntry(:key, :value) in hosts.entries)
        if (key is String && value is List)
          key: [for (final v in value) (v as num).toDouble()],
    };
  } catch (_) {
    return null;
  }
}

void _saveHosts(Map<String, List<double>> hosts) {
  if (hosts.isEmpty) return;
  try {
    GStorage.localCache.put(LocalCacheKey.ripperHosts, {
      'at': DateTime.now().millisecondsSinceEpoch,
      'hosts': hosts,
    });
  } catch (_) {}
}

/// One file the player was handed a proxy URL for.
class _Source {
  _Source(this.fallback, this.candidates, {this.url, required this.audio});

  /// The URL it was handed out for, while that URL leads to it.
  final String? url;

  /// A separate audio track: the player's buffer says nothing of it.
  final bool audio;
  final Uri fallback;
  final List<MediaCandidate> candidates;
  final excluded = <String>{};
  int? total;
  String? contentType;

  /// A job of it failed: the player's retries go straight to [fallback] until
  /// then.
  int directUntil = 0;

  /// Why the most recent GET was redirected to the original URL.
  String? redirectReason;

  /// The file's first bytes, fetched as soon as the URL is handed out: mpv
  /// reads them (the init segment and the index) before anything else.
  _Head? head;
}

/// The warm-up's bytes, handed out as they arrive.
class _Head {
  _Head(int capacity) : _buffer = Uint8List(capacity);

  final Uint8List _buffer;

  /// Bytes received so far, from offset 0.
  int length = 0;
  bool failed = false;
  bool done = false;
  Completer<void>? _changed;

  /// Completes on new bytes, the end, or the file's size becoming known.
  Future<void> get changed => (_changed ??= Completer<void>()).future;

  void notify() {
    final changed = _changed;
    _changed = null;
    changed?.complete();
  }

  void add(Uint8List bytes) {
    _buffer.setRange(length, length + bytes.length, bytes);
    length += bytes.length;
    notify();
  }

  void finish({required bool failed}) {
    this.failed = failed;
    done = !failed;
    notify();
  }

  Uint8List view(int from, int to) => Uint8List.sublistView(_buffer, from, to);
}

/// What the proxy does, for the playback info panel.
class RipperStats {
  const RipperStats({
    required this.servedRate,
    required this.fetchedBytes,
    required this.usefulBytes,
    required this.hosts,
    required this.calm,
    required this.saving,
  });

  /// Bytes per second handed to the player recently.
  final double servedRate;

  /// Every byte received, lost races included.
  final int fetchedBytes;

  /// Bytes that went to the player.
  final int usefulBytes;

  /// Hosts that delivered recently, with their speed in bytes per second,
  /// fastest first.
  final List<(String, double)> hosts;

  /// The video has enough buffered that nothing is raced.
  final bool calm;

  /// Low Power Mode or a hot device: racing waits for a nearly empty buffer.
  final bool saving;

  /// Received but not used, as a fraction of what was used.
  double get overhead => usefulBytes == 0 ? 0 : fetchedBytes / usefulBytes - 1;
}

/// A loopback HTTP proxy between mpv and Bilibili's CDNs: each range mpv
/// reads is fetched in pieces from many hosts at once ([RipperJob]).
///
/// Only on Wi-Fi the user does not pay for by the byte: elsewhere, and
/// whenever it cannot help, mpv is sent to the URL it would have used.
///
/// Racing, which fetches bytes twice, is for when the player needs them
/// soon: with [calmAhead] buffered (`savingCalmAhead` in Low Power Mode or
/// when the device is hot), the video is fetched without it.
class ThreadRipper {
  ThreadRipper({
    RangeFetcher? fetcher,
    HostBook? book,
    this.config = const RipperConfig(),
    this.wifiOnly = true,
    this.commitTimeout = const Duration(seconds: 5),
    this.report,
    this.loadHosts,
    this.saveHosts,
    this.saveHostsAfter = const Duration(seconds: 10),
    bool Function()? saving,
    bool Function()? metered,
  }) : fetcher = fetcher ?? HttpRangeFetcher(),
       book = book ?? HostBook(),
       saving = saving ?? _deviceSaving,
       metered = metered ?? _deviceMetered;

  static bool _deviceSaving() => DeviceConditions.saving;
  static bool _deviceMetered() => DeviceConditions.metered;

  /// Low Power Mode, or a device hot enough to slow down.
  final bool Function() saving;

  /// Wi-Fi in Low Data Mode, or a phone's hotspot: like cellular.
  final bool Function() metered;

  /// Seconds of playback the player has buffered ahead, at its speed;
  /// `null` when unknown. Set by the player.
  double? Function()? playbackAhead;

  /// Seconds of playback ahead from which the video is not raced...
  static const calmAhead = 20.0;

  /// ...and from which it is not in Low Power Mode or when hot.
  static const savingCalmAhead = 6.0;

  bool _calm() {
    final ahead = playbackAhead?.call();
    return ahead != null && ahead >= (saving() ? savingCalmAhead : calmAhead);
  }

  final RangeFetcher fetcher;
  final HostBook book;

  /// Where a failed job is reported: why the player saw its stream end.
  final void Function(String message)? report;
  final RipperConfig config;
  final bool wifiOnly;

  /// Host speeds of an earlier launch, read once before the first file: the
  /// first video starts on hosts known to be fast.
  final Map<String, List<double>>? Function()? loadHosts;

  /// Where host speeds go, [saveHostsAfter] a request ended.
  final void Function(Map<String, List<double>> hosts)? saveHosts;
  final Duration saveHostsAfter;
  bool _hostsLoaded = false;
  Timer? _saveHostsTimer;

  void _restoreHosts() {
    if (_hostsLoaded) return;
    _hostsLoaded = true;
    if (loadHosts?.call() case final hosts?) book.restore(hosts);
  }

  void _scheduleSaveHosts() {
    final save = saveHosts;
    if (save == null || _shutDown || (_saveHostsTimer?.isActive ?? false)) {
      return;
    }
    _saveHostsTimer = Timer(saveHostsAfter, () => save(book.snapshot()));
  }

  /// A request gets no validated response from any host by then: mpv is sent
  /// to its own URL.
  final Duration commitTimeout;
  static const _directAfterFailure = 30 * 1000;

  /// Two hosts sent different bytes for one range: which version is right
  /// is unknown, so every request goes to its own URL until the app
  /// restarts.
  bool _mismatchSeen = false;

  /// When requests the proxy could not serve failed, within the last
  /// `_failureWindowMs`.
  final _recentFailures = <int>[];

  /// Until then every request goes to its own URL: the proxy failed
  /// `_failuresToPause` times within a minute.
  int _pausedUntil = 0;
  static const _failuresToPause = 3;
  static const _failureWindowMs = 60 * 1000;
  static const _pauseMs = 30 * 1000;

  /// A request the proxy could not serve, [failure] saying why when a job
  /// failed (`null`: no host answered in time).
  void _noteFailure([RipperJobFailed? failure]) {
    if (failure?.message == 'canceled') return;
    if (failure?.mismatch ?? false) {
      if (!_mismatchSeen) {
        report?.call(
          'thread ripper: two hosts sent different bytes, off until restart',
        );
      }
      _mismatchSeen = true;
      return;
    }
    final now = book.clock();
    _recentFailures
      ..removeWhere((at) => now - at >= _failureWindowMs)
      ..add(now);
    if (_recentFailures.length >= _failuresToPause) {
      _recentFailures.clear();
      _pausedUntil = now + _pauseMs;
      report?.call(
        'thread ripper: $_failuresToPause failures within a minute, '
        'paused for ${_pauseMs ~/ 1000} s',
      );
    }
  }

  /// Files kept, the least recently used dropped first. A dropped one is
  /// rebuilt from its proxy URL, which carries the original.
  static const _maxSources = 32;
  static const _maxAlternatives = 64;
  static const _rateWindowMs = 2000;
  static const _activeHostMs = 5000;

  HttpServer? _server;
  Future<HttpServer>? _starting;
  int? _port;
  int _seq = 0;
  final _sources = <String, _Source>{};

  /// URL -> the id of the file kept for it: asked for again (a part warmed
  /// up ahead, a quality gone back to), it gets the same proxy URL, with
  /// the first bytes already there.
  final _ids = <String, String>{};
  final _alternatives = <String, List<String>>{};
  bool _wifi = true;

  /// (time, bytes) handed to the player within the last `_rateWindowMs`.
  final _served = <(int, int)>[];
  StreamSubscription<List<ConnectivityResult>>? _connectivity;

  bool get enabled => Pref.threadRipper;

  /// Whether [url] is one this proxy handed out.
  bool isProxyUrl(String url) =>
      _port != null &&
      url.startsWith(
        'http://${InternetAddress.loopbackIPv4.address}:$_port/m/',
      );

  String describeRoute(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !isProxyUrl(url)) return uri?.host ?? '';
    final source = _sources[uri.pathSegments.last];
    if (source == null) return '本地代理';
    if (source.redirectReason case final reason?) {
      return '回退直连 ${source.fallback.host}（$reason）';
    }
    final host = source.candidates.firstOrNull?.host;
    return source.candidates.any((c) => c.host != host)
        ? '多 CDN 并行'
        : '单 CDN 分片（$host）';
  }

  RipperStats get stats {
    final now = book.clock();
    _served.removeWhere((e) => now - e.$1 > _rateWindowMs);
    var served = 0;
    for (final (_, bytes) in _served) {
      served += bytes;
    }
    final hosts = [
      for (final MapEntry(key: host, value: stats) in book.entries)
        if (now - stats.activeAt <= _activeHostMs && stats.activeAt != 0)
          (host, (stats.rate ?? 0) * 1000),
    ]..sort((a, b) => b.$2.compareTo(a.$2));
    return RipperStats(
      servedRate: served * 1000 / _rateWindowMs,
      fetchedBytes: book.fetchedBytes,
      usefulBytes: book.usefulBytes,
      hosts: hosts,
      calm: _calm(),
      saving: saving(),
    );
  }

  /// The playurl's other addresses of the file [selected] was picked from.
  void rememberAlternatives(String selected, Iterable<String> urls) {
    _alternatives
      ..remove(selected)
      ..[selected] = urls.toList(growable: false);
    while (_alternatives.length > _maxAlternatives) {
      _alternatives.remove(_alternatives.keys.first);
    }
  }

  /// A URL for mpv: through the proxy when enabled, on Wi-Fi and worth it;
  /// [url] itself otherwise. [audio]: a separate audio track.
  Future<String> wrap(String url, {bool audio = false}) async {
    if (!enabled) return url;
    if (wifiOnly && !await ConnectivityUtils.isWiFi) return url;
    return wrapNow(url, audio: audio);
  }

  /// Binds the server and reads the saved host speeds ahead of the first
  /// [wrap], while the play URL is still on its way.
  Future<void> prepare() async {
    if (!enabled) return;
    if (wifiOnly && !await ConnectivityUtils.isWiFi) return;
    await prepareNow();
  }

  @visibleForTesting
  Future<void> prepareNow() async {
    if (_mismatchSeen || _shutDown) return;
    _restoreHosts();
    try {
      await _ensureServer();
    } catch (e) {
      // wrap() tries again, and hands out the URL itself if it fails
      if (kDebugMode) debugPrint('thread ripper: $e');
    }
  }

  @visibleForTesting
  Future<String> wrapNow(String url, {bool audio = false}) async {
    if (_mismatchSeen) return url;
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.path.startsWith('/upgcxcode/')) return url;
    final candidates = mediaCandidates([url, ...?_alternatives[url]]);
    if (candidates.length < 2) return url;
    final HttpServer server;
    try {
      server = await _ensureServer();
    } catch (e) {
      if (kDebugMode) debugPrint('thread ripper: $e');
      return url;
    }
    final original = base64Url.encode(utf8.encode(url));
    String proxyUrl(String id) =>
        'http://${InternetAddress.loopbackIPv4.address}:${server.port}/m/$id?u=$original${audio ? '&a=1' : ''}';

    if (_ids[url] case final id?) {
      // Not one whose warm-up broke off or that fell back: those start anew
      if (_sources[id] case final kept?
          when kept.head?.failed != true && kept.directUntil <= book.clock()) {
        _keep(id, kept);
        return proxyUrl(id);
      }
    }
    _restoreHosts();
    final id = (++_seq).toString();
    final source = _keep(
      id,
      _Source(uri, candidates, url: url, audio: audio),
    );
    _ids[url] = id;
    // Paused, requests go to their own URLs: nothing to warm up for. The
    // proxy URL still serves once the pause is over
    if (_pausedUntil <= book.clock()) _warmUp(source);
    return proxyUrl(id);
  }

  _Source _keep(String id, _Source source) {
    _sources
      ..remove(id)
      ..[id] = source;
    while (_sources.length > _maxSources) {
      final oldest = _sources.keys.first;
      final dropped = _sources.remove(oldest);
      if (_ids[dropped?.url] == oldest) _ids.remove(dropped?.url);
    }
    return source;
  }

  /// The file [request] is for, rebuilt from the original URL it carries
  /// when it was dropped.
  _Source? _sourceOf(HttpRequest request) {
    final segments = request.uri.pathSegments;
    if (segments.length != 2 || segments[0] != 'm') return null;
    final id = segments[1];
    if (_sources[id] case final source?) return _keep(id, source);
    try {
      final query = request.uri.queryParameters;
      final url = utf8.decode(base64Url.decode(query['u'] ?? ''));
      final uri = Uri.parse(url);
      if (!uri.path.startsWith('/upgcxcode/')) return null;
      return _keep(
        id,
        _Source(
          uri,
          mediaCandidates([url, ...?_alternatives[url]]),
          audio: query['a'] == '1',
        ),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _warmUp(_Source source) async {
    final head = source.head = _Head(config.firstPiece);
    final job = _job(source, 0, config.firstPiece - 1, onTotal: head.notify);
    try {
      await job.begin().timeout(commitTimeout);
      for (var c = await job.next(); c != null; c = await job.next()) {
        head.add(c);
      }
      head.finish(failed: false);
    } catch (e) {
      // Only a mismatch counts: a request for these bytes says how it went
      if (e is RipperJobFailed && e.mismatch) _noteFailure(e);
      head.finish(failed: true);
    } finally {
      job.cancel();
    }
  }

  RipperJob _job(
    _Source source,
    int start,
    int? end, {
    void Function()? onTotal,
  }) => RipperJob(
    candidates: source.candidates,
    fallback: source.fallback,
    start: start,
    requestedEnd: end,
    total: source.total,
    book: book,
    fetcher: fetcher,
    excluded: source.excluded,
    racing: () => !wifiOnly || _wifi,
    // How much of an audio track is buffered is not known
    calm: source.audio ? () => false : _calm,
    config: config,
    onTotal: (total, contentType) {
      source
        ..total = total
        ..contentType ??= contentType;
      onTotal?.call();
    },
  );

  /// The listening server, alive: iOS can take the socket away while the
  /// app is suspended without the server ever hearing of it, and every URL
  /// handed out then would be refused.
  Future<HttpServer> _ensureServer() {
    return _starting ??= () async {
      try {
        if (_server case final server?) {
          // Not server.port: an unbound server throws on it
          if (await _accepts(_port!)) return server;
          if (kDebugMode) debugPrint('thread ripper: socket lost, rebinding');
          _server = null;
          _socketLost = false;
          try {
            // Already unbound, it may throw rather than fail its future
            await server.close(force: true);
          } catch (_) {}
        }
        return await _bind();
      } finally {
        _starting = null;
      }
    }();
  }

  static Future<bool> _accepts(int port) async {
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 500),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The app is in the foreground again: bring the server back before mpv
  /// reconnects, if it was in use.
  void revive() {
    if (_server != null && !_shutDown) _ensureServer().ignore();
  }

  Future<HttpServer> _bind() async {
    HttpServer server;
    try {
      // The same port again: URLs mpv holds stay valid after a restart
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, _port ?? 0);
    } on SocketException {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    }
    server
      ..idleTimeout = const Duration(seconds: 30)
      ..autoCompress = false;
    _port = server.port;
    _server = server;
    if (wifiOnly) {
      _connectivity ??= Connectivity().onConnectivityChanged.listen(
        (results) => _wifi = results.contains(ConnectivityResult.wifi),
      );
    }
    void restart([_]) {
      // The socket went away and the server noticed: bind again
      if (!identical(_server, server) || _shutDown || _socketLost) return;
      _server = null;
      _ensureServer().ignore();
    }

    server.listen(_handle, onError: restart, onDone: restart);
    return server;
  }

  bool _shutDown = false;
  bool _socketLost = false;

  /// Closes the socket behind the server's back, as iOS does to a suspended
  /// app: the server object stays, and does not know.
  @visibleForTesting
  Future<void> loseSocket() async {
    // The server must not notice: no restart
    _socketLost = true;
    await _server?.close(force: true);
  }

  @visibleForTesting
  Future<void> close() async {
    _shutDown = true;
    _saveHostsTimer?.cancel();
    await _connectivity?.cancel();
    _connectivity = null;
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    _Source? source;
    RipperJob? job;
    try {
      source = _sourceOf(request);
      if (source == null) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        return;
      }
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      final range = rangeHeader == null
          ? (start: 0, end: null)
          : parseRangeHeader(rangeHeader);
      final file = source;
      void redirect(String reason) {
        if (request.method == 'GET') file.redirectReason = reason;
        _redirect(response, file.fallback);
      }

      if (range == null) {
        redirect('Range 不支持');
        return;
      }
      if (wifiOnly && !_wifi) {
        redirect('非 Wi-Fi');
        return;
      }
      if (wifiOnly && metered()) {
        redirect('低数据模式或个人热点');
        return;
      }
      if (source.directUntil > book.clock()) {
        redirect('分片失败后重试');
        return;
      }
      if (_mismatchSeen) {
        redirect('不同主机数据不一致');
        return;
      }
      if (_pausedUntil > book.clock()) {
        redirect('连续失败后暂停');
        return;
      }

      // One deadline for the whole wait, however it is spent
      final deadline = book.clock() + commitTimeout.inMilliseconds;
      Duration left() =>
          Duration(milliseconds: max(0, deadline - book.clock()));

      // The first bytes come from the warm-up as they arrive; it also tells
      // the file's size
      final head = range.start < config.firstPiece ? source.head : null;
      while (head != null &&
          source.total == null &&
          !head.failed &&
          left() > Duration.zero) {
        await head.changed.timeout(left(), onTimeout: () {});
      }
      if (source.total case final total? when range.start >= total) {
        response
          ..statusCode = HttpStatus.requestedRangeNotSatisfiable
          ..headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        return;
      }
      final fromHead = head != null && !head.failed && source.total != null;

      final int total;
      if (fromHead) {
        total = source.total!;
      } else {
        job = _job(source, range.start, range.end);
        try {
          total = await job.begin().timeout(left());
        } catch (e) {
          job.cancel();
          if (source.total case final total? when range.start >= total) {
            response
              ..statusCode = HttpStatus.requestedRangeNotSatisfiable
              ..headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
            return;
          }
          _noteFailure(e is RipperJobFailed ? e : null);
          redirect(e is TimeoutException ? '等待响应超时' : '无法获取分片');
          return;
        }
      }

      final end = min(range.end ?? total - 1, total - 1);
      // The warm-up covers up to here; the rest is fetched meanwhile
      final headEnd = min(config.firstPiece, total) - 1;
      if (fromHead && end > headEnd) {
        job = _job(source, headEnd + 1, end)..begin().ignore();
      }

      response
        ..statusCode = rangeHeader == null
            ? HttpStatus.ok
            : HttpStatus.partialContent
        ..contentLength = end - range.start + 1
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..headers.set(
          HttpHeaders.contentTypeHeader,
          source.contentType ?? job?.contentType ?? 'video/mp4',
        );
      if (rangeHeader != null) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes ${range.start}-$end/$total',
        );
      }
      if (request.method == 'HEAD') {
        job?.cancel();
        return;
      }

      // The range in order: the warm-up's part as it arrives (from a job of
      // its own if the warm-up broke off), then the job's
      RipperJob? gap;
      var pos = range.start;
      final stop = fromHead ? min(end, headEnd) : -1;
      Future<Uint8List?> nextBytes() async {
        while (fromHead && pos <= stop) {
          if (gap case final gap?) {
            final bytes = await gap.next();
            if (bytes == null) break;
            pos += bytes.length;
            return bytes;
          }
          if (head.length > pos) {
            final to = min(head.length, stop + 1);
            final bytes = head.view(pos, to);
            pos = to;
            return bytes;
          }
          if (head.failed) {
            gap = _job(file, pos, stop);
            await gap!.begin();
          } else {
            await head.changed;
          }
        }
        return job?.next();
      }

      // Nothing reaches mpv before the first bytes are in hand: until then
      // it can still be sent to its own URL, within the same deadline
      final Uint8List? first;
      try {
        first = await nextBytes().timeout(left());
      } catch (e) {
        if (e is! TimeoutException && e is! RipperJobFailed) rethrow;
        job?.cancel();
        gap?.cancel();
        _noteFailure(e is RipperJobFailed ? e : null);
        redirect(e is TimeoutException ? '等待首字节超时' : '首字节前分片失败');
        return;
      }

      // mpv closed the connection (a seek, a new video): stop fetching
      response.done.whenComplete(() {
        job?.cancel();
        gap?.cancel();
      }).ignore();
      source.redirectReason = null;
      for (var bytes = first; bytes != null; bytes = await nextBytes()) {
        _serve(response, bytes);
        await response.flush();
      }
    } catch (e) {
      job?.cancel();
      if (e is RipperJobFailed && e.message != 'canceled') {
        source?.directUntil = book.clock() + _directAfterFailure;
        report?.call('thread ripper: ${e.message}');
        _noteFailure(e);
      }
      // Committed: closing short of Content-Length drops the connection, mpv
      // sees the body end early and opens the range again
    } finally {
      _scheduleSaveHosts();
      try {
        await response.close();
      } catch (_) {}
    }
  }

  void _serve(HttpResponse response, Uint8List bytes) {
    response.add(bytes);
    _served.add((book.clock(), bytes.length));
  }

  /// Sends mpv to [location]; valid until the first bytes went out, even
  /// after the headers of a ranged answer were set.
  void _redirect(HttpResponse response, Uri location) {
    response
      ..statusCode = HttpStatus.found
      ..contentLength = 0
      ..headers.removeAll(HttpHeaders.contentRangeHeader)
      ..headers.removeAll(HttpHeaders.acceptRangesHeader)
      ..headers.set(HttpHeaders.locationHeader, location.toString());
  }
}
