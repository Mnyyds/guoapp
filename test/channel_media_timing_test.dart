import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:duanju_app/ui/channels/channel_image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _SupportPath extends PathProviderPlatform {
  @override
  Future<String?> getApplicationSupportPath() async =>
      Directory.systemTemp.createTempSync('guo-channel-media').path;
}

final _jpeg = Uint8List.fromList([
  0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01,
  0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0xff, 0xd9,
  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  PathProviderPlatform.instance = _SupportPath();

  test('visible cover bytes arrive from a local server', () async {
    HttpOverrides.global = _JpegOverrides(_jpeg);
    addTearDown(() => HttpOverrides.global = null);
    const url = 'https://cdn5.telesco.pe/file/cover.jpg';
    final started = DateTime.now();
    final bytes = await ChannelImageBytes.instance.load(url);
    final elapsed = DateTime.now().difference(started);
    // ignore: avoid_print
    print('cover load ${elapsed.inMilliseconds}ms bytes=${bytes.length}');
    expect(channelImageBytesLookValid(bytes), isTrue);
    expect(elapsed.inMilliseconds, lessThan(1000));
  });
}

class _JpegOverrides extends HttpOverrides {
  _JpegOverrides(this.bytes);
  final Uint8List bytes;

  @override
  HttpClient createHttpClient(SecurityContext? context) => _JpegClient(bytes);
}

class _JpegClient implements HttpClient {
  _JpegClient(this.bytes);
  final Uint8List bytes;

  @override
  set userAgent(String? value) {}

  @override
  set idleTimeout(Duration value) {}

  @override
  set maxConnectionsPerHost(int? value) {}

  @override
  set findProxy(String Function(Uri url)? value) {}

  @override
  void close({bool force = false}) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _JpegRequest(bytes);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _JpegRequest implements HttpClientRequest {
  _JpegRequest(this.bytes);
  final Uint8List bytes;

  @override
  Future<HttpClientResponse> close() async => _JpegResponse(bytes);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _JpegResponse extends Stream<List<int>> implements HttpClientResponse {
  _JpegResponse(this.bytes);
  final Uint8List bytes;

  @override
  int get statusCode => 200;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.fromIterable([bytes]).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
