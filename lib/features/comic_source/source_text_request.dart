import 'package:venera_next/network/app_dio.dart';
import 'package:venera_next/network/owned_dio_client.dart';

// Keep a raw URL as the logical location, even when the transport has to
// use GitHub's Contents API. Relative script paths depend on that location.
Future<Response<String>> _getSource(
  Dio dio,
  String url,
  CancelToken? cancelToken,
  ProgressCallback? progress,
) async {
  Future<Response<String>> get(String target, {bool api = false}) =>
      dio.get<String>(
        target,
        cancelToken: cancelToken,
        onReceiveProgress: progress,
        options: Options(
          responseType: ResponseType.plain,
          headers: {
            'cache-time': 'no',
            if (api) 'Accept': 'application/vnd.github.raw+json',
          },
        ),
      );

  try {
    return await get(url);
  } on DioException catch (error) {
    final uri = Uri.parse(url);
    final parts = uri.pathSegments;
    if (cancelToken?.isCancelled == true ||
        CancelToken.isCancel(error) ||
        error.response != null ||
        uri.scheme != 'https' ||
        uri.host != 'raw.githubusercontent.com' ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasPort ||
        parts.length < 4 ||
        parts.any((p) => p.isEmpty || p.contains('/') || p == '..')) {
      rethrow;
    }
    final api = Uri.https(
      'api.github.com',
      'repos/${parts[0]}/${parts[1]}/contents/${parts.skip(3).join('/')}',
      {'ref': parts[2]},
    );
    final response = await get(api.toString(), api: true);
    // Expose the same base URL to preview, install and update consumers.
    return Response<String>(
      requestOptions: error.requestOptions,
      data: response.data,
      statusCode: response.statusCode,
      headers: response.headers,
    );
  }
}

/// Source metadata/script reads share transport rules. A supplied client stays
/// borrowed; its caller owns adapter completion and must drain it separately.
Future<Response<String>> readSourceText(
  String url, {
  Dio? client,
  Dio Function()? createClient,
  CancelToken? cancelToken,
  ProgressCallback? onReceiveProgress,
}) async {
  void check() {
    final error = cancelToken?.cancelError;
    if (error != null) throw error;
  }

  check();
  final dio = client ?? (createClient ?? AppDio.new)();
  final owned = client == null ? OwnedDioClient(dio) : null;
  Object? cause;
  StackTrace? causeStack;
  late Response<String> response;
  try {
    check();
    response = await _getSource(dio, url, cancelToken, onReceiveProgress);
  } catch (error, stack) {
    cause = error;
    causeStack = stack;
    rethrow;
  } finally {
    await owned?.closeAndWait(cause: cause, stackTrace: causeStack);
  }
  check();
  return response;
}
