import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../channels/channel_http.dart';
import '../../channels/tdlib_bridge.dart';
import '../../channels/tg_client.dart';
import '../widgets/cover_image.dart';

int channelTileDecodeWidth(BuildContext context) {
  final tile = (MediaQuery.sizeOf(context).width - 60) / 2;
  return (tile * MediaQuery.devicePixelRatioOf(context)).round().clamp(
    160,
    1200,
  );
}

bool channelImageHttpUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  final host = uri.host.toLowerCase();
  if (host == 't.me' ||
      host == 'telegram.me' ||
      host == 'telegram.dog' ||
      host.endsWith('.t.me')) {
    return false;
  }
  return host.isNotEmpty;
}

String? channelImageFallback(String thumb, String link) {
  if (channelImageHttpUrl(thumb)) return thumb;
  if (channelImageHttpUrl(link)) return link;
  return null;
}

bool channelImageBytesLookValid(Uint8List data) {
  if (data.length < 24) return false;
  if (data[0] == 0xff && data[1] == 0xd8) return true;
  if (data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4e && data[3] == 0x47) {
    return true;
  }
  if (data[0] == 0x47 && data[1] == 0x49 && data[2] == 0x46) return true;
  if (data[0] == 0x52 &&
      data[1] == 0x49 &&
      data[2] == 0x46 &&
      data[3] == 0x46 &&
      data.length > 11 &&
      data[8] == 0x57 &&
      data[9] == 0x45 &&
      data[10] == 0x42 &&
      data[11] == 0x50) {
    return true;
  }
  return false;
}

class _ChannelLoadJob {
  _ChannelLoadJob(this.start);
  final Future<Uint8List> Function() start;
  final done = Completer<Uint8List>();
  var cancelled = false;
  var started = false;
  var slotReleased = false;
  HttpClientRequest? request;
  TdlibBridge? tdlib;
  String url = '';
}

class ChannelImageBytes {
  ChannelImageBytes._();
  static final instance = ChannelImageBytes._();

  final _memory = <String, Uint8List>{};
  final _inflight = <String, Future<Uint8List>>{};
  final _jobs = <String, _ChannelLoadJob>{};
  final _holders = <String, int>{};
  final _waiting = <_ChannelLoadJob>[];
  var _running = 0;
  var _paused = false;
  Directory? _dir;

  void pause() {
    _paused = true;
    for (final job in List<_ChannelLoadJob>.of(_waiting)) {
      job.cancelled = true;
      job.request?.abort();
      if (!job.done.isCompleted) {
        job.done.completeError(StateError('cancelled'));
      }
    }
    _waiting.clear();
  }
  void resume() => _paused = false;
  bool get paused => _paused;
  int get inflightCount => _inflight.length;

  void syncProxy() => resetChannelImageHttpClient();

  Uint8List? memory(String url) => _memory[url];

  void hold(String url) {
    if (url.isEmpty) return;
    _holders[url] = (_holders[url] ?? 0) + 1;
  }

  void release(String url) {
    if (url.isEmpty) return;
    final next = (_holders[url] ?? 1) - 1;
    if (next > 0) {
      _holders[url] = next;
      return;
    }
    _holders.remove(url);
    final job = _jobs[url];
    if (job == null || job.done.isCompleted) return;
    job.cancelled = true;
    job.request?.abort();
    final tdlib = job.tdlib;
    if (tdlib != null && url.startsWith('tdfile://')) {
      unawaited(tdlib.cancelDownload(url));
    }
    _waiting.remove(job);
    if (job.started && !job.slotReleased) {
      job.slotReleased = true;
      _running--;
      _drain();
    }
    if (!job.done.isCompleted) {
      job.done.completeError(StateError('cancelled'));
    }
  }

  Future<Uint8List> load(
    String url, {
    TdlibBridge? tdlib,
    String? channel,
    int? msgId,
    int index = 0,
    String? fallback,
  }) {
    final hit = _memory[url];
    if (hit != null) return Future.value(hit);
    return _inflight.putIfAbsent(url, () {
      final job = _ChannelLoadJob(() async {
        final file = await _disk(url);
        if (file.existsSync()) {
          final data = await file.readAsBytes();
          if (channelImageBytesLookValid(data)) {
            _remember(url, data);
            return data;
          }
          file.deleteSync();
        }
        final data = await _fetch(
          url,
          tdlib,
          channel: channel,
          msgId: msgId,
          index: index,
          fallback: fallback,
          job: _jobs[url],
        ).timeout(const Duration(seconds: 45));
        if (!channelImageBytesLookValid(data)) {
          throw const FormatException('not an image');
        }
        await file.writeAsBytes(data, flush: false);
        _remember(url, data);
        return data;
      });
      job.url = url;
      job.tdlib = tdlib;
      _jobs[url] = job;
      _waiting.add(job);
      _drain();
      return job.done.future.whenComplete(() {
        _inflight.remove(url);
        _jobs.remove(url);
      });
    });
  }

  void prefetch(
    Iterable<String> urls, {
    TdlibBridge? tdlib,
    String? channel,
    int? msgId,
  }) {
    if (_paused) return;
    var started = 0;
    for (final url in urls) {
      if (url.isEmpty || _memory.containsKey(url)) continue;
      if (started >= 4) break;
      started++;
      unawaited(
        load(url, tdlib: tdlib, channel: channel, msgId: msgId).then(
          (_) {},
          onError: (_) {},
        ),
      );
    }
  }

  void _drain() {
    while (_running < 4 && _waiting.isNotEmpty) {
      final job = _waiting.removeLast();
      if (job.cancelled) {
        if (!job.done.isCompleted) {
          job.done.completeError(StateError('cancelled'));
        }
        continue;
      }
      job.started = true;
      _running++;
      job
          .start()
          .then(job.done.complete, onError: job.done.completeError)
          .whenComplete(() {
            if (!job.slotReleased) {
              job.slotReleased = true;
              _running--;
            }
            _drain();
          });
    }
  }

  Future<Uint8List> _fetch(
    String url,
    TdlibBridge? tdlib, {
    String? channel,
    int? msgId,
    int index = 0,
    String? fallback,
    _ChannelLoadJob? job,
  }) async {
    if (job?.cancelled == true) throw StateError('cancelled');
    if (url.startsWith('tdfile://')) {
      if (tdlib == null) throw StateError('TDLib unavailable');
      try {
        final local =
            await tdlib.localFile(url) ??
            await tdlib.downloadFile(
              url,
              channel: channel,
              msgId: msgId,
              index: index,
            );
        if (job?.cancelled == true) {
          unawaited(tdlib.cancelDownload(url));
          throw StateError('cancelled');
        }
        return await File(local).readAsBytes();
      } catch (error) {
        if (job?.cancelled == true) rethrow;
        final web = fallback != null && channelImageHttpUrl(fallback)
            ? fallback
            : null;
        if (web != null) {
          return _fetch(web, tdlib, job: job);
        }
        final recovered = await _webThumb(channel, msgId, index);
        if (recovered != null) return _fetch(recovered, tdlib, job: job);
        rethrow;
      }
    }
    final client = channelImageHttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      job?.request = req;
      if (job?.cancelled == true) {
        req.abort();
        throw StateError('cancelled');
      }
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode < 200 || res.statusCode > 299) {
        throw HttpException('HTTP ${res.statusCode}', uri: Uri.parse(url));
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in res.timeout(const Duration(seconds: 20))) {
        if (job?.cancelled == true) throw StateError('cancelled');
        builder.add(chunk);
      }
      return builder.takeBytes();
    } finally {
      job?.request = null;
    }
  }

  Future<String?> _webThumb(String? channel, int? msgId, int index) async {
    if (channel == null || channel.isEmpty || msgId == null || msgId <= 0) {
      return null;
    }
    try {
      final post = await TgClient().post(channel, msgId);
      if (post == null || index < 0 || index >= post.media.length) return null;
      final thumb = post.media[index].thumb;
      return channelImageHttpUrl(thumb) ? thumb : null;
    } catch (_) {
      return null;
    }
  }

  Future<File> _disk(String url) async {
    final dir = _dir ??= Directory(
      path.join(
        (await getApplicationSupportDirectory()).path,
        'channels',
        'media',
      ),
    );
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return File(path.join(dir.path, sha1.convert(url.codeUnits).toString()));
  }

  void _remember(String url, Uint8List data) {
    _memory[url] = data;
    while (_memory.length > 80) {
      _memory.remove(_memory.keys.first);
    }
  }
}

class ChannelImage extends StatefulWidget {
  const ChannelImage({
    super.key,
    required this.url,
    required this.tdlib,
    this.fit = BoxFit.cover,
    this.decodeWidth = CoverImage.defaultDecodeWidth,
    this.channel,
    this.msgId,
    this.index = 0,
    this.fallback,
  });

  final String url;
  final TdlibBridge tdlib;
  final BoxFit fit;
  final int? decodeWidth;
  final String? channel;
  final int? msgId;
  final int index;
  final String? fallback;

  @override
  State<ChannelImage> createState() => _ChannelImageState();
}

class _ChannelImageState extends State<ChannelImage> {
  Uint8List? _bytes;
  Timer? _retry;
  var _attempt = 0;
  var _held = false;

  @override
  void initState() {
    super.initState();
    _bytes = ChannelImageBytes.instance.memory(widget.url);
    if (_bytes == null) _load();
  }

  @override
  void didUpdateWidget(ChannelImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _drop(oldWidget.url);
      _attempt = 0;
      _bytes = ChannelImageBytes.instance.memory(widget.url);
      if (_bytes == null) _load();
    } else if (_bytes == null) {
      final cached = ChannelImageBytes.instance.memory(widget.url);
      if (cached != null) _bytes = cached;
    }
  }

  @override
  void dispose() {
    _retry?.cancel();
    _drop(widget.url);
    super.dispose();
  }

  void _drop(String url) {
    if (!_held) return;
    _held = false;
    ChannelImageBytes.instance.release(url);
  }

  void _load() {
    final url = widget.url;
    if (url.isEmpty) return;
    if (!_held) {
      ChannelImageBytes.instance.hold(url);
      _held = true;
    }
    ChannelImageBytes.instance
        .load(
          url,
          tdlib: widget.tdlib,
          channel: widget.channel,
          msgId: widget.msgId,
          index: widget.index,
          fallback: widget.fallback,
        )
        .then((bytes) async {
          if (!mounted || widget.url != url) return;
          final width = widget.decodeWidth;
          if (width != null) {
            await ResizeImage.resizeIfNeeded(width, null, MemoryImage(bytes));
          }
          if (!mounted || widget.url != url) return;
          setState(() => _bytes = bytes);
        }, onError: (_) {
          if (!mounted || widget.url != url || _bytes != null) return;
          _scheduleRetry();
        });
  }

  void _scheduleRetry() {
    if (_retry != null) return;
    const delays = [400, 1200, 2500, 5000, 8000];
    final wait = delays[_attempt.clamp(0, delays.length - 1)];
    _attempt++;
    _retry = Timer(Duration(milliseconds: wait), () {
      _retry = null;
      if (!mounted || _bytes != null) return;
      _load();
    });
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes ?? ChannelImageBytes.instance.memory(widget.url);
    if (bytes == null) {
      return const ColoredBox(color: Color(0x14000000));
    }
    _bytes = bytes;
    return Image.memory(
      bytes,
      fit: widget.fit,
      gaplessPlayback: true,
      filterQuality: FilterQuality.low,
      cacheWidth: widget.decodeWidth,
      excludeFromSemantics: true,
    );
  }
}
