// Ported from Make-Bilibili-Great-Than-Ever-Before (MIT, SukkaW):
// src/core/player/cdn-classify.ts and src/core/player/candidates.ts
//
// A signed upgcxcode address is valid on any upgcxcode host: the host is not
// part of the upos signature. So a file can be fetched from every address the
// playurl listed, and from each of those signatures moved onto other mirrors.

final _mirrorRegex = RegExp(
  r'^https?://(?:upos-\w+-(?!302)[\w-]+|(?:upos|proxy)-tf-[^/]+)\.(?:bilivideo|akamaized)\.(?:com|net)/upgcxcode',
);

const _p2pKeywords = [
  '302ppio',
  '302kodo',
  '.mcdn.bilivideo',
  'szbdyd.com',
  '.nexusedgeio.com',
  '.ahdohpiechei.com',
  '.mountaintoys.cn',
  '.bvmlt.top',
  'yirujs.com',
  // A mirror name, but its certificate is the PCDN one (*.bilivideo.cn)
  'upos-sz-mirror14b.bilivideo.com',
];

/// upgcxcode hosts tried even when the playurl does not list them. Never a
/// P2P / PCDN host; Akamai is left out, it only accepts its own signature.
/// upos-sz-mirrorhw is left out too: it redirects onto a P2P CDN.
const seedHosts = [
  'upos-sz-mirrorali.bilivideo.com',
  'upos-sz-mirrorbos.bilivideo.com',
  'upos-sz-mirror08c.bilivideo.com',
  'upos-sz-mirrorbd.bilivideo.com',
  'upos-sz-mirrorcos.bilivideo.com',
  'upos-sz-mirrorcoso1.bilivideo.com',
  'upos-sz-mirrorcosb.bilivideo.com',
  'upos-sz-staticcos-cmask.bilivideo.com',
  'upos-sz-mirrorcosov.bilivideo.com',
  'upos-sz-mirroraliov.bilivideo.com',
  'upos-sz-estgoss.bilivideo.com',
  'cn-hk-eq-01-01.bilivideo.com',
  'cn-hk-eq-01-03.bilivideo.com',
  'cn-hk-eq-01-09.bilivideo.com',
  'cn-hk-eq-01-13.bilivideo.com',
];

bool isP2PCdnHost(String host) {
  if (_p2pKeywords.any(host.contains)) return true;
  // upos-sz-302ppio.bilivideo.com -> *.nexusedgeio.com
  final dot = host.indexOf('.');
  return (dot == -1 ? host : host.substring(0, dot)).contains('302');
}

bool isAkamaiHost(String host) => host.endsWith('.akamaized.net');

final _ipHost = RegExp(r'^(?:\d{1,3}\.){3}\d{1,3}$');

/// Served by a P2P / PCDN node: often slow, sometimes stale, never raced.
bool isP2PUrl(Uri uri) =>
    isP2PCdnHost(uri.host) ||
    _ipHost.hasMatch(uri.host) ||
    (uri.hasPort && uri.port != 443 && uri.port != 80) ||
    (_mirrorRegex.hasMatch(uri.toString()) &&
        uri.queryParameters['os'] == 'mcdn');

/// Akamai addresses carry their own token on top of the upos signature.
bool isAkamaiSigned(Uri uri) =>
    uri.queryParameters.containsKey('hdnts') ||
    (!uri.queryParameters.containsKey('upsig') && isAkamaiHost(uri.host));

/// Whether [host] accepts the signature of [uri]: Akamai only its own, every
/// other upgcxcode host only upos ones (Akamai answers those with 403).
bool acceptsSignatureOf(String host, Uri uri) =>
    isAkamaiHost(host) == isAkamaiSigned(uri);

/// Where a P2P upgcxcode signature is moved when nothing else is listed.
const defaultMirrorHost = 'upos-sz-mirrorcos.bilivideo.com';

/// Bilibili's proxy, which fetches a PCDN `/v1/resource` address for us.
const _proxyTfHost = 'proxy-tf-all-ws.bilivideo.com';

final _mcdnTfRegex = RegExp(
  r'^https?://(?:(?:\d{1,3}\.){3}\d{1,3}|[^/]+\.mcdn\.bilivideo\.(?:com|cn|net))(?::\d{1,5})?/v\d/resource',
);

/// The same file as the P2P address [uri], from a host that is not P2P;
/// `null` when there is no such address. From no-p2p/policy.ts.
Uri? rescueP2PUrl(Uri uri) {
  // Any upgcxcode host serves the signature
  if (uri.path.startsWith('/upgcxcode/')) {
    if (isAkamaiSigned(uri)) return null;
    return Uri.parse('https://$defaultMirrorHost${uri.path}?${uri.query}');
  }
  // Pure IP / mcdn host with its own path: only the proxy reaches it
  if (_mcdnTfRegex.hasMatch(uri.toString())) {
    return Uri.https(_proxyTfHost, '/', {'url': uri.toString()});
  }
  // Deprecated PCDN: the real host is in xy_usource
  if (uri.host.contains('szbdyd.com')) {
    final source = uri.queryParameters['xy_usource'];
    if (source != null && source.isNotEmpty) {
      return uri.replace(scheme: 'https', host: source, port: 443);
    }
  }
  return null;
}

/// One URL a file could be fetched from.
class MediaCandidate {
  MediaCandidate(this.uri, {required this.listed});

  final Uri uri;

  /// Listed by the playurl (or chosen by the user's CDN setting), rather than
  /// a listed signature moved onto another host.
  final bool listed;

  String get host => uri.host;

  @override
  String toString() => host;
}

/// Every URL [urls] (the playurl's addresses, preferred first) can be fetched
/// from: the listed ones that are not P2P, then each upos signature on every
/// other upgcxcode host. Keeps distinct signatures on the same host.
List<MediaCandidate> mediaCandidates(Iterable<String> urls) {
  final candidates = <MediaCandidate>[];
  final seen = <String>{};
  final hosts = {...seedHosts};
  final moved = <Uri>[];

  for (final url in urls) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.isScheme('https') && !uri.isScheme('http')) {
      continue;
    }
    final upgcxcode = uri.path.startsWith('/upgcxcode/');
    final normalized = uri.replace(scheme: 'https');
    if (!isP2PUrl(uri) && seen.add(normalized.toString())) {
      candidates.add(
        MediaCandidate(normalized, listed: true),
      );
    }
    if (upgcxcode && !isAkamaiSigned(uri)) {
      moved.add(uri);
      if (!isP2PUrl(uri)) hosts.add(uri.host);
    }
  }

  for (final signed in moved) {
    for (final host in hosts) {
      final uri = Uri.parse('https://$host${signed.path}?${signed.query}');
      if (seen.add(uri.toString())) {
        candidates.add(
          MediaCandidate(
            uri,
            listed: false,
          ),
        );
      }
    }
  }
  return candidates;
}
