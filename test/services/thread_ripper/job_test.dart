import 'dart:async';
import 'dart:typed_data';

import 'package:PiliPlus/services/thread_ripper/candidates.dart';
import 'package:PiliPlus/services/thread_ripper/fetcher.dart';
import 'package:PiliPlus/services/thread_ripper/host_book.dart';
import 'package:PiliPlus/services/thread_ripper/job.dart';
import 'package:PiliPlus/services/thread_ripper/range.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_cdn.dart';

const _fallback =
    'https://upos-sz-302ppio.bilivideo.com/upgcxcode/11/22/33/33-1-100024.m4s?deadline=9999999999&upsig=abc';

RipperJob _job(
  FakeFetcher fetcher, {
  int start = 0,
  int? end,
  int? total,
  bool racing = true,
  Set<String>? excluded,
}) => RipperJob(
  candidates: mediaCandidates([kListedUrl]),
  fallback: Uri.parse(_fallback),
  start: start,
  requestedEnd: end,
  total: total,
  book: HostBook(),
  fetcher: fetcher,
  excluded: excluded ?? {},
  racing: () => racing,
  config: testConfig,
);

Future<Uint8List> _drain(RipperJob job) async {
  final out = BytesBuilder(copy: false);
  while (true) {
    final chunk = await job.next();
    if (chunk == null) return out.takeBytes();
    out.add(chunk);
  }
}

void main() {
  group('phase 2', phase2);
  group('calm', calm);

  test('assembles an open-ended range in order from many hosts', () async {
    final data = testFile(100 * 1024 + 123);
    final fetcher = FakeFetcher(
      data,
      otherHosts: const FakeHost(chunkDelay: Duration(milliseconds: 1)),
    );
    final job = _job(fetcher);

    expect(await job.begin(), data.length);
    expect(await _drain(job), data);
    final hosts = {for (final (host, _) in fetcher.requests) host};
    expect(hosts.length, greaterThan(2));
    expect(hosts, isNot(contains('upos-sz-302ppio.bilivideo.com')));
  });

  test('serves a middle range with a known size', () async {
    final data = testFile(64 * 1024);
    final job = _job(
      FakeFetcher(data),
      start: 5000,
      end: 40000,
      total: data.length,
    );

    expect(await job.begin(), data.length);
    expect(await _drain(job), data.sublist(5000, 40001));
  });

  test('a file smaller than the first piece ends where it ends', () async {
    final data = testFile(300);
    final job = _job(FakeFetcher(data));

    expect(await job.begin(), 300);
    expect(await _drain(job), data);
  });

  test('races around hosts that never answer or stall', () async {
    final data = testFile(48 * 1024);
    final fetcher = FakeFetcher(
      data,
      hosts: {
        'upos-sz-mirrorali.bilivideo.com': const FakeHost(hang: true),
        'upos-sz-mirror08c.bilivideo.com': const FakeHost(hang: true),
        'upos-sz-mirrorbos.bilivideo.com': const FakeHost(
          chunk: 512,
          chunkDelay: Duration(seconds: 5),
        ),
      },
    );
    final job = _job(fetcher);

    final watch = Stopwatch()..start();
    await job.begin();
    expect(await _drain(job), data);
    expect(watch.elapsedMilliseconds, lessThan(3000));
  });

  test('fails when racing hosts send different bytes', () async {
    final data = testFile(48 * 1024);
    final fetcher = FakeFetcher(
      data,
      otherHosts: const FakeHost(
        chunk: 256,
        chunkDelay: Duration(milliseconds: 1),
        corrupt: true,
      ),
    );
    final job = _job(fetcher);

    await job.begin();
    await expectLater(
      _drain(job),
      throwsA(
        isA<RipperJobFailed>()
            .having((e) => e.mismatch, 'mismatch', isTrue)
            .having((e) => e.message, 'message', contains('other bytes')),
      ),
    );
  });

  test(
    'drops hosts with another version of the file, or no range support',
    () async {
      final data = testFile(40 * 1024);
      final excluded = <String>{};
      final fetcher = FakeFetcher(
        data,
        hosts: {
          'upos-sz-mirrorali.bilivideo.com': const FakeHost(total: 999999),
          'upos-sz-mirror08c.bilivideo.com': const FakeHost(status: 200),
          'upos-sz-mirrorbos.bilivideo.com': const FakeHost(status: 404),
        },
      );
      final job = _job(fetcher, total: data.length, excluded: excluded);

      await job.begin();
      expect(await _drain(job), data);
      expect(
        excluded,
        containsAll([
          'upos-sz-mirrorali.bilivideo.com',
          'upos-sz-mirror08c.bilivideo.com',
          'upos-sz-mirrorbos.bilivideo.com',
        ]),
      );
    },
  );

  test('drops a host that redirects, and serves from the others', () async {
    final data = testFile(40 * 1024);
    final excluded = <String>{};
    final fetcher = FakeFetcher(
      data,
      hosts: {'upos-sz-mirrorali.bilivideo.com': const FakeHost(status: 302)},
    );
    final job = _job(fetcher, total: data.length, excluded: excluded);

    await job.begin();
    expect(await _drain(job), data);
    expect(excluded, contains('upos-sz-mirrorali.bilivideo.com'));
  });

  test('a transfer that slows down reads slow soon, not on average', () {
    final rate = RecentRate();
    // 64 KiB in 64 ms, then 1 KiB every 50 ms for a second
    for (var i = 0; i < 16; i++) {
      rate.add(4, 4096);
    }
    expect(rate.at(0), closeTo(1024, 1));
    for (var i = 0; i < 20; i++) {
      rate.add(50, 1024);
    }
    // Near the new ~20 bytes per ms; the average since the first byte would
    // still be ~80
    expect(rate.at(0), inInclusiveRange(1024 / 50, 30));
    // Silence lowers it further
    expect(rate.at(500)!, lessThan(rate.at(0)! / 2));
  });

  test('retries a body that breaks off on another host', () async {
    final data = testFile(32 * 1024);
    final fetcher = FakeFetcher(
      data,
      hosts: {
        for (final host in seedHosts.take(4))
          host: const FakeHost(breakAfter: 1024),
      },
    );
    final job = _job(fetcher, total: data.length);

    await job.begin();
    expect(await _drain(job), data);
  });

  test('falls back to the player URL when every host refuses', () async {
    final data = testFile(20 * 1024);
    final fetcher = FakeFetcher(
      data,
      hosts: {'upos-sz-302ppio.bilivideo.com': const FakeHost()},
      otherHosts: FakeHost.refusing,
    );
    final job = _job(fetcher, total: data.length);

    await job.begin();
    expect(await _drain(job), data);
    expect(
      fetcher.requests.where((r) => r.$1 == 'upos-sz-302ppio.bilivideo.com'),
      isNotEmpty,
    );
  });

  test('fails when the fallback fails as well', () async {
    final fetcher = FakeFetcher(testFile(8192), otherHosts: FakeHost.refusing);
    final job = _job(fetcher);

    await expectLater(job.begin(), throwsA(isA<RipperJobFailed>()));
    await expectLater(job.next(), throwsA(isA<RipperJobFailed>()));
  });

  test(
    'a refused signature retries the same host with another signature',
    () async {
      final data = testFile(16 * 1024);
      final bad = Uri.parse(kListedUrl);
      final good = bad.replace(
        queryParameters: {...bad.queryParameters, 'upsig': 'good'},
      );
      final fetcher = FakeFetcher(
        data,
        hosts: {bad.host: const FakeHost()},
        otherHosts: FakeHost.refusing,
        refusedUrls: {bad.toString()},
      );
      final book = HostBook();
      final excluded = <String>{};
      final job = RipperJob(
        candidates: mediaCandidates([bad.toString(), good.toString()]),
        fallback: bad,
        start: 0,
        requestedEnd: null,
        total: data.length,
        book: book,
        fetcher: fetcher,
        excluded: excluded,
        racing: () => false,
        config: testConfig,
      );
      addTearDown(job.cancel);

      await job.begin();
      expect(await _drain(job), data);
      expect(fetcher.requestUris, contains(good));
      expect(book.isRefused(bad, bad.path), isTrue);
      expect(book.isRefused(good, bad.path), isFalse);
      expect(book.isCoolingDown(bad.host), isFalse);
      expect(excluded, isNot(contains(bad.host)));
    },
  );

  test('never duplicates a piece when racing is off', () async {
    final data = testFile(64 * 1024);
    final fetcher = FakeFetcher(
      data,
      otherHosts: const FakeHost(ttfb: Duration(milliseconds: 150)),
    );
    final job = _job(fetcher, total: data.length, racing: false);

    await job.begin();
    expect(await _drain(job), data);
    final starts = [for (final (_, range) in fetcher.requests) range.start];
    expect(starts.toSet().length, starts.length);
  });

  test('cancel stops every attempt', () async {
    final data = testFile(1024 * 1024);
    final fetcher = FakeFetcher(
      data,
      otherHosts: const FakeHost(chunkDelay: Duration(milliseconds: 20)),
    );
    final job = _job(fetcher, total: data.length);

    await job.begin();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    job.cancel();
    await expectLater(job.next(), throwsA(isA<RipperJobFailed>()));
    final count = fetcher.requests.length;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(fetcher.requests.length, count);
  });

  test('races the head before later pieces fill the job slots', () async {
    final data = Uint8List(16 * 1024 * 1024);
    final fetcher = FakeFetcher(data, otherHosts: const FakeHost(hang: true));
    final book = HostBook();
    final job = RipperJob(
      candidates: mediaCandidates([kListedUrl]),
      fallback: Uri.parse(kListedUrl),
      start: 0,
      requestedEnd: null,
      total: data.length,
      book: book,
      fetcher: fetcher,
      excluded: {},
    );
    addTearDown(job.cancel);

    await job.begin();

    final head = fetcher.requests.where((r) => r.$2.start == 0).toList();
    expect(head.length, 2);
    expect(head.map((r) => r.$1).toSet().length, 2);
    expect(fetcher.requests.length, const RipperConfig().jobInflight);
    expect(book.inflight, const RipperConfig().jobInflight);
    expect(book.entries.every((e) => e.value.inflight <= 4), isTrue);
  });

  test('a newly free global slot goes to the head race first', () async {
    final data = Uint8List(16 * 1024 * 1024);
    final fetcher = FakeFetcher(data, otherHosts: const FakeHost(hang: true));
    // Other jobs occupy all but one global slot.
    final book = HostBook()..inflight = 23;
    final job = RipperJob(
      candidates: mediaCandidates([kListedUrl]),
      fallback: Uri.parse(kListedUrl),
      start: 0,
      requestedEnd: null,
      total: data.length,
      book: book,
      fetcher: fetcher,
      excluded: {},
      config: const RipperConfig(tickMs: 10),
    );
    addTearDown(job.cancel);
    await job.begin();
    expect(fetcher.requests.length, 1);

    book.inflight--;
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(fetcher.requests.length, 2);
    expect(fetcher.requests.every((r) => r.$2.start == 0), isTrue);
    expect(book.inflight, 24);
  });
}

void phase2() {
  const onePiece = RipperConfig(
    firstPiece: 1024,
    minPiece: 64 * 1024,
    maxPiece: 64 * 1024,
    pieceMs: 10,
    headTtfbMs: 60,
    ttfbMs: 120,
    headStallMs: 60,
    stallMs: 120,
    giveUpMs: 2000,
    laggardBytes: 4096,
    probeBytes: 8192,
    stealMin: 4096,
    tickMs: 10,
  );

  RipperJob job(
    FakeFetcher fetcher,
    RipperConfig config, {
    bool racing = true,
  }) => RipperJob(
    candidates: mediaCandidates([kListedUrl]),
    fallback: Uri.parse(_fallback),
    start: 0,
    requestedEnd: null,
    total: fetcher.data.length,
    book: HostBook(),
    fetcher: fetcher,
    excluded: {},
    racing: () => racing,
    config: config,
  );

  test('hands out the head piece as it fills', () async {
    final data = testFile(64 * 1024);
    final fetcher = FakeFetcher(
      data,
      otherHosts: const FakeHost(
        chunk: 1024,
        chunkDelay: Duration(milliseconds: 15),
      ),
    );
    final ripper = job(fetcher, onePiece, racing: false);
    await ripper.begin();

    final watch = Stopwatch()..start();
    final first = (await ripper.next())!;
    // The whole piece takes about a second
    expect(watch.elapsedMilliseconds, lessThan(400));
    expect(first.length, lessThan(data.length));
    expect(first, data.sublist(0, first.length));
    final rest = await _drain(ripper);
    expect([...first, ...rest], data);
  });

  test(
    'a fast host rescues a trickling head after finishing later bytes',
    () async {
      const pieceSize = 64 * 1024;
      const slow = FakeHost(
        chunk: 1024,
        chunkDelay: Duration(milliseconds: 15),
      );
      final data = testFile(2 * pieceSize);
      final fetcher = FakeFetcher(
        data,
        hosts: {seedHosts[0]: slow, seedHosts[1]: slow},
        otherHosts: const FakeHost(
          chunk: 8192,
          chunkDelay: Duration(milliseconds: 1),
        ),
      );
      final ripper = job(
        fetcher,
        const RipperConfig(
          minPiece: pieceSize,
          maxPiece: pieceSize,
          hostInflight: 1,
          headStallMs: 150,
          tickMs: 10,
        ),
      );
      addTearDown(ripper.cancel);
      await ripper.begin();
      expect(await _drain(ripper), data);
      // The host that already finished piece two takes over the unread suffix
      // of piece one, even though both original racers keep sending bytes.
      final fast = fetcher.requests
          .firstWhere((r) => r.$2.start == pieceSize)
          .$1;
      expect(
        fetcher.requests.where(
          (r) => r.$1 == fast && r.$2.start > 0 && r.$2.end == pieceSize - 1,
        ),
        isNotEmpty,
      );
    },
  );

  test(
    'cuts a racer that fell behind, and races the leader once it stalls',
    () async {
      final data = testFile(64 * 1024);
      final fetcher = FakeFetcher(
        data,
        hosts: {
          // Listed, owns the piece: fast, then silent before the end
          'upos-sz-mirrorali.bilivideo.com': const FakeHost(
            chunk: 4096,
            stallAfter: 60 * 1024,
          ),
          // The head racer: slow
          'upos-sz-mirrorbos.bilivideo.com': const FakeHost(
            chunk: 1024,
            chunkDelay: Duration(milliseconds: 20),
          ),
        },
      );
      final ripper = job(fetcher, onePiece);
      await ripper.begin();

      expect(await _drain(ripper), data);
      expect(
        fetcher.delivered['upos-sz-mirrorbos.bilivideo.com'] ?? 0,
        lessThan(16 * 1024),
      );
      // The stalled tail went to a third host, from where the leader stopped
      expect(
        fetcher.requests.where(
          (r) =>
              r.$1 != 'upos-sz-mirrorali.bilivideo.com' &&
              r.$1 != 'upos-sz-mirrorbos.bilivideo.com' &&
              r.$2.start == 60 * 1024,
        ),
        isNotEmpty,
      );
    },
  );

  test('splits the tail of a slow piece off to another host', () async {
    final data = testFile(64 * 1024);
    final fetcher = FakeFetcher(
      data,
      hosts: {
        'upos-sz-mirrorali.bilivideo.com': const FakeHost(
          chunk: 1024,
          chunkDelay: Duration(milliseconds: 10),
        ),
      },
      otherHosts: const FakeHost(chunk: 4096),
    );
    // No racing: any second host on the piece is a split
    final ripper = job(fetcher, onePiece, racing: false);
    await ripper.begin();

    expect(await _drain(ripper), data);
    final split = fetcher.requests.where(
      (r) => r.$1 != 'upos-sz-mirrorali.bilivideo.com',
    );
    expect(split, isNotEmpty);
    expect(split.first.$2.start, greaterThan(0));
    expect(split.first.$2.end, data.length - 1);
    // The other host carried part of it (timing is left out: under a busy
    // test runner it says little)
    expect(fetcher.delivered[split.first.$1], greaterThan(0));
    // Nothing was fetched twice beyond what was in flight at the split
    final fetched = fetcher.delivered.values.fold(0, (a, b) => a + b);
    expect(fetched, lessThan(data.length + 8 * 1024));
  });

  test('idle slots measure hosts never measured', () async {
    final data = testFile(256 * 1024);
    final fetcher = FakeFetcher(
      data,
      otherHosts: const FakeHost(
        chunk: 1024,
        chunkDelay: Duration(milliseconds: 2),
      ),
    );
    final ripper = job(
      fetcher,
      const RipperConfig(
        firstPiece: 1024,
        minPiece: 32 * 1024,
        maxPiece: 32 * 1024,
        maxPiecesAhead: 3,
        jobInflight: 6,
        headTtfbMs: 1000,
        ttfbMs: 1000,
        headStallMs: 1000,
        stallMs: 1000,
        probeBytes: 4096,
        laggardBytes: 4096,
        tickMs: 10,
      ),
    );
    await ripper.begin();

    expect(await _drain(ripper), data);
    // A probe starts where an owner is: the same bytes on another host
    final byStart = <int, Set<String>>{};
    for (final (host, range) in fetcher.requests) {
      (byStart[range.start] ??= {}).add(host);
    }
    expect(
      byStart.entries.where((e) => e.key != 0 && e.value.length > 1),
      isNotEmpty,
    );
  });

  test('rides out a network outage without blaming hosts', () async {
    final data = testFile(512 * 1024);
    final fetcher = OutageFetcher(
      FakeFetcher(
        data,
        otherHosts: const FakeHost(
          chunk: 1024,
          chunkDelay: Duration(milliseconds: 3),
        ),
      ),
    );
    final book = HostBook(networkDownMs: 200);
    final ripper = RipperJob(
      candidates: mediaCandidates([kListedUrl]),
      fallback: Uri.parse(_fallback),
      start: 0,
      requestedEnd: null,
      total: data.length,
      book: book,
      fetcher: fetcher,
      excluded: {},
      config: testConfig,
    );
    await ripper.begin();

    final out = BytesBuilder(copy: false);
    var outage = false;
    while (true) {
      final chunk = await ripper.next();
      if (chunk == null) break;
      out.add(chunk);
      if (!outage && out.length > 64 * 1024) {
        outage = true;
        fetcher.down = true;
        Future<void>.delayed(
          const Duration(milliseconds: 600),
          () => fetcher.down = false,
        );
      }
    }

    expect(out.takeBytes(), data);
    expect(fetcher.failed, greaterThan(3));
    // Nobody was blamed, and the player's own URL was never needed
    expect(
      seedHosts.where(book.isCoolingDown),
      isEmpty,
    );
    expect(
      fetcher.inner.requests.where(
        (r) => r.$1 == 'upos-sz-302ppio.bilivideo.com',
      ),
      isEmpty,
    );
  });

  test(
    'the head piece is rescued while later pieces hold every slot',
    () async {
      final data = testFile(64 * 1024);
      // Nothing ever answers: no slot frees up on its own
      final fetcher = FakeFetcher(data, otherHosts: const FakeHost(hang: true));
      final ripper = RipperJob(
        candidates: mediaCandidates([kListedUrl]),
        fallback: Uri.parse(_fallback),
        start: 0,
        requestedEnd: null,
        total: data.length,
        book: HostBook(),
        fetcher: fetcher,
        excluded: {},
        config: const RipperConfig(
          minPiece: 8 * 1024,
          maxPiece: 8 * 1024,
          jobInflight: 4,
          headTtfbMs: 60,
          ttfbMs: 60000,
          giveUpMs: 60000,
          tickMs: 10,
        ),
      );
      addTearDown(ripper.cancel);
      await ripper.begin();
      expect(fetcher.requests.length, 4);

      // Past the head's first-byte limit (three typical first bytes)
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      final head = fetcher.requests.where((r) => r.$2.start == 0);
      expect(head.length, 3);
      expect(fetcher.requests.length, 5);
    },
  );

  test('a finished job stops its timer', () async {
    final data = testFile(20 * 1024);
    final ripper = _job(FakeFetcher(data), total: data.length);
    await ripper.begin();
    expect(ripper.ticking, isTrue);
    await _drain(ripper);
    expect(ripper.ticking, isFalse);
  });

  test('a piece moving on through dropped connections never fails', () async {
    final data = testFile(32 * 1024);
    // Every connection, the player's own URL's included, drops after 1 KiB
    final fetcher = FakeFetcher(
      data,
      otherHosts: const FakeHost(chunk: 1024, breakAfter: 1024),
    );
    final ripper = _job(fetcher, total: data.length, racing: false);
    await ripper.begin();

    expect(await _drain(ripper), data);
  });

  test('waits for hosts cooling down instead of failing', () async {
    final data = testFile(16 * 1024);
    // More failures in a row than hosts: all of them, and the player's own
    // URL, cool down before anything works
    final fetcher = FlakyFetcher(FakeFetcher(data), failFirst: 24);
    final ripper = RipperJob(
      candidates: mediaCandidates([kListedUrl]),
      fallback: Uri.parse(_fallback),
      start: 0,
      requestedEnd: null,
      total: data.length,
      book: HostBook(),
      fetcher: fetcher,
      excluded: {},
      racing: () => false,
      config: testConfig,
    );
    await ripper.begin();

    expect(await _drain(ripper), data);
  });
}

/// Counts requests started while another one asking for some of the same
/// bytes is still open: racers, and owners whose tail was split off.
class _OverlapFetcher implements RangeFetcher {
  _OverlapFetcher(this.inner, {required this.from});

  final RangeFetcher inner;

  /// Requests starting below this are left out: the first piece is raced
  /// whatever happens.
  final int from;
  final _open = <ByteRange>{};
  int overlapping = 0;

  @override
  Future<RangeResponse> fetch(
    Uri uri,
    ByteRange range,
    CancelSignal cancel,
  ) async {
    if (range.start >= from &&
        _open.any((o) => o.start <= range.end && range.start <= o.end)) {
      overlapping++;
    }
    // Its own object: two requests may ask for the very same range
    final open = ByteRange(range.start, range.end);
    if (range.start >= from) _open.add(open);
    cancel.onCancel(() => _open.remove(open));
    try {
      final response = await inner.fetch(uri, range, cancel);
      return RangeResponse(
        status: response.status,
        contentRange: response.contentRange,
        contentType: response.contentType,
        body: response.body.transform(
          StreamTransformer.fromHandlers(
            handleDone: (sink) {
              _open.remove(open);
              sink.close();
            },
            handleError: (error, stack, sink) {
              _open.remove(open);
              sink.addError(error, stack);
            },
          ),
        ),
      );
    } catch (_) {
      _open.remove(open);
      rethrow;
    }
  }
}

void calm() {
  /// The listed host, which pieces go to before any is measured, goes
  /// silent 2 KiB into every request.
  Future<int> overlapping({required bool calm}) async {
    final data = testFile(96 * 1024);
    final fetcher = _OverlapFetcher(
      FakeFetcher(
        data,
        hosts: {
          'upos-sz-mirrorali.bilivideo.com': const FakeHost(
            chunk: 512,
            stallAfter: 2048,
          ),
        },
        otherHosts: const FakeHost(
          chunk: 512,
          chunkDelay: Duration(milliseconds: 1),
        ),
      ),
      from: testConfig.firstPiece,
    );
    final job = RipperJob(
      candidates: mediaCandidates([kListedUrl]),
      fallback: Uri.parse(_fallback),
      start: 0,
      requestedEnd: null,
      book: HostBook(),
      fetcher: fetcher,
      excluded: {},
      calm: () => calm,
      config: const RipperConfig(
        firstPiece: 1024,
        minPiece: 4096,
        maxPiece: 8192,
        pieceMs: 10,
        maxPiecesAhead: 6,
        maxBytesAhead: 64 * 1024,
        headTtfbMs: 60,
        ttfbMs: 120,
        headStallMs: 60,
        stallMs: 120,
        giveUpMs: 400,
        // No probes: they measure hosts, calm or not, a few per file
        probeBytes: 1 << 20,
        stealMin: 1024,
        tickMs: 10,
        calmAfterMs: 0,
      ),
    );
    await job.begin();
    expect(await _drain(job), data);
    return fetcher.overlapping;
  }

  test('without it a silent host is raced', () async {
    expect(await overlapping(calm: false), greaterThan(0));
  });

  test('with it a silent host is given up, not raced', () async {
    expect(await overlapping(calm: true), 0);
  });

  test('begins only once the job has served a while', () async {
    var now = 1000;
    final data = testFile(64 * 1024);
    final job = RipperJob(
      candidates: mediaCandidates([kListedUrl]),
      fallback: Uri.parse(_fallback),
      start: 0,
      requestedEnd: null,
      total: data.length,
      book: HostBook(clock: () => now),
      fetcher: FakeFetcher(data),
      excluded: {},
      calm: () => true,
      config: testConfig,
    );
    addTearDown(job.cancel);
    await job.begin();
    // Nothing served: what the player waits on is urgent
    expect(job.isCalm, isFalse);
    await job.next();
    expect(job.isCalm, isFalse);
    now += testConfig.calmAfterMs;
    expect(job.isCalm, isTrue);
  });
}
