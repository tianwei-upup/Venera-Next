import 'dart:convert';

import 'package:venera_next/network/app_dio.dart';

import 'source_failure.dart';
import 'source_text_request.dart';

/// Keep the moving repository URL for subscriptions. Resolve relative paths
/// against the raw index instead of the HTML page.
class GitHubSource {
  GitHubSource._(this.name, this.ref, this.directory, this.url);

  final String name, ref, directory, url;

  static List<String>? _segments(Uri uri) {
    if (uri.host != 'github.com' || uri.userInfo.isNotEmpty || uri.hasPort) {
      return null;
    }
    final parts = uri.pathSegments.toList();
    if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
    if (parts.length < 2 ||
        parts.any((p) => p.isEmpty || p.contains('/') || p == '..' || p == '.')) {
      return null;
    }
    return parts;
  }

  static String rawFile(String url) {
    final parts = _segments(Uri.parse(url));
    if (parts == null || parts.length < 5 ||
        !const ['blob', 'raw'].contains(parts[2])) {
      return url;
    }
    return Uri.https('raw.githubusercontent.com', [
      ...parts.take(2), ...parts.skip(3),
    ].join('/')).toString();
  }

  static GitHubSource? parse(String url) {
    final parts = _segments(Uri.parse(url));
    if (parts == null) return null;
    final root = parts.length == 2;
    if (!root && (parts.length < 4 || parts[2] != 'tree')) return null;
    parts[1] = parts[1].replaceFirst(RegExp(r'\.git$'), '');
    if (parts[1].isEmpty) return null;
    return GitHubSource._(
      parts.take(2).join('/'),
      root ? 'HEAD' : parts[3],
      parts.length > 4 ? '${parts.skip(4).join('/')}/' : '',
      Uri.https('github.com', parts.join('/')).toString(),
    );
  }

  String _raw(String path) =>
      Uri.https('raw.githubusercontent.com', '$name/$ref/$path').toString();

  Future<({String contents, String base})> fetch({
    Dio? client,
    Dio Function()? createClient,
    CancelToken? cancelToken,
  }) async {
    Future<String?> read(String target, {bool optional = false}) async {
      try {
        final response = await readSourceText(
          target,
          client: client,
          createClient: createClient,
          cancelToken: cancelToken,
        );
        if (optional && response.statusCode == 404) return null;
        if (response.statusCode != 200 || response.data == null) {
          throw const SourceFailure(SourceFailureCode.unavailableRepository);
        }
        return response.data!;
      } on DioException catch (error) {
        if (optional && error.response?.statusCode == 404) return null;
        rethrow;
      }
    }

    final base = _raw('${directory}index.json');
    final index = await read(base, optional: true);
    if (index != null) return (contents: index, base: base);

    final api = Uri.https('api.github.com', 'repos/$name/git/trees/$ref', {
      'recursive': '1',
    });
    final tree = jsonDecode((await read(api.toString()))!);
    if (tree is! Map || tree['tree'] is! List || tree['truncated'] == true) {
      throw const SourceFailure(SourceFailureCode.unavailableRepository);
    }
    final paths = <String>[];
    for (final item in (tree['tree'] as List).whereType<Map>()) {
      final path = item['path'];
      if (item['type'] != 'blob' || path is! String ||
          !path.startsWith(directory) || !path.toLowerCase().endsWith('.js') ||
          path.split('/').any(const {'node_modules', '.git', '..'}.contains) ||
          path.endsWith('.min.js') || item['mode'] == '120000') {
        continue;
      }
      paths.add(path);
    }
    if (paths.isEmpty) throw const SourceFailure(SourceFailureCode.emptyCatalog);
    if (paths.length > 300) {
      throw const SourceFailure(SourceFailureCode.scanTooLarge);
    }

    // Bound concurrent requests and preserve tree order for repeatable previews.
    final records = <Object>[];
    for (var i = 0; i < paths.length; i += 4) {
      final batch = await Future.wait(paths.skip(i).take(4).map((path) async {
        final target = _raw(path);
        final script = (await read(target))!;
        return _metadata(script, target) ?? {'key': path};
      }));
      records.addAll(batch);
    }
    return (contents: jsonEncode(records), base: base);
  }

  // Only literal fields are eligible. Never evaluate untrusted JS to preview it.
  static final _class = RegExp(
    r'^\s*class\s+[a-zA-Z_$][\w$]*\s+extends\s+ComicSource\s*\{',
    multiLine: true,
  );
  static final _field = RegExp(
    r'''(?:^|[;\n])\s*(name|key|version|description)\s*=\s*(["'`])([^\r\n]*?)\2\s*(?=;|//|$|\})''',
    multiLine: true,
  );

  static Map<String, String>? _metadata(String script, String url) {
    final declaration = _class.firstMatch(script);
    if (declaration == null) return null;
    final fields = {'url': url};
    for (final match in _field.allMatches(script.substring(declaration.end))) {
      fields.putIfAbsent(match[1]!, () => match[3]!);
    }
    return fields;
  }
}
