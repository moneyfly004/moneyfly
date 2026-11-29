class GhMirror {
  GhMirror._();

  static const List<String> prefixes = [
    'https://gh-proxy.com/',
    'https://gh.nxnow.top/',
  ];

  static bool isMirrored(String url) => prefixes.any(url.trim().startsWith);

  static List<String> candidates(String url) {
    final u = url.trim();
    if (u.isEmpty) return const [];
    if (isMirrored(u)) return [u];
    return [u, for (final p in prefixes) '$p$u'];
  }

  static String at(String url, int index) {
    final list = candidates(url);
    if (list.isEmpty) return url;
    if (index <= 0) return list.first;
    if (index >= list.length) return list.last;
    return list[index];
  }
}
