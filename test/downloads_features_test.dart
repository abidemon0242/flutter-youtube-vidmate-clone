import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tube_arena/core/theme/app_theme.dart';
import 'package:tube_arena/providers/downloads_provider.dart';
import 'package:tube_arena/services/batch_download.dart';
import 'package:tube_arena/services/device_storage_service.dart';
import 'package:tube_arena/services/download_notification_service.dart';
import 'package:tube_arena/services/local_file_manager_service.dart';
import 'package:tube_arena/services/network_monitor.dart';
import 'package:tube_arena/services/youtube_extraction_service.dart';
import 'package:tube_arena/ui/screens/downloads_screen.dart';

class _Source implements DownloadSource {
  _Source(this.payloads);
  final Map<int, List<int>> payloads;
  final List<int> starts = [];
  Completer<void>? gate;
  Completer<void>? sizeGate;
  Completer<void>? openGate;
  bool fail = false;
  bool ignoreRange = false;
  bool stallBeforeFirstChunk = false;

  @override
  Future<int> sizeOf(String videoId, int tag) async {
    if (sizeGate != null) await sizeGate!.future;
    return payloads[tag]!.length;
  }

  @override
  Future<SourceStream> open(String videoId, int tag, {int start = 0}) async {
    if (openGate != null) await openGate!.future;
    if (fail) throw Exception('network down');
    starts.add(start);
    if (stallBeforeFirstChunk) {
      return SourceStream(
        totalBytes: payloads[tag]!.length,
        bytes: Stream<List<int>>.periodic(const Duration(days: 1), (_) => [1]),
      );
    }
    final data = payloads[tag]!.sublist(ignoreRange ? 0 : start);
    final half = data.length ~/ 2;
    final currentGate = gate;
    Stream<List<int>> bytes() async* {
      yield data.sublist(0, half);
      if (currentGate != null) await currentGate.future;
      yield data.sublist(half);
    }

    return SourceStream(totalBytes: payloads[tag]!.length, bytes: bytes());
  }
}

class _Network implements NetworkMonitor {
  _Network(this.onWifi);
  bool onWifi;
  bool failCheck = false;
  final _controller = StreamController<bool>.broadcast();

  void set(bool value) {
    onWifi = value;
    _controller.add(value);
  }

  @override
  Future<bool> isOnWifi() async {
    if (failCheck) throw StateError('network state unavailable');
    return onWifi;
  }

  @override
  Stream<bool> get onWifiChanged => _controller.stream;
}

class _Notifier implements DownloadNotifier {
  final List<DownloadProgressInfo> progress = [];
  final List<DownloadProgressInfo> waiting = [];
  final List<({String title, bool success, String? message})> results = [];
  int stops = 0;

  @override
  Future<void> showProgress(DownloadProgressInfo info) async => progress.add(info);

  @override
  Future<void> showWaiting(DownloadProgressInfo info) async => waiting.add(info);

  @override
  Future<void> stopProgress() async => stops++;

  @override
  Future<void> showResult({required String id, required String title, required bool success, String? message}) async =>
      results.add((title: title, success: success, message: message));
}

const _muxed = DownloadOption(
  kind: DownloadKind.video,
  label: '360p',
  container: 'mp4',
  videoTag: 18,
  audioTag: null,
  sizeBytes: 0,
);

Future<void> _waitFor(bool Function() condition) async {
  for (var i = 0; i < 200 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(condition(), isTrue);
}

void main() {
  group('audio output options', () {
    test('format and quality survive persistence and have distinct task keys', () {
      const mp3 = DownloadOption(
        kind: DownloadKind.audio,
        label: 'MP3 · 320 kbps',
        container: 'mp3',
        videoTag: null,
        audioTag: 140,
        sizeBytes: 1200000,
        audioOutputBitrate: '320 kbps',
        audioSourceBitrateKbps: 128,
      );
      final restored = DownloadOption.fromJson(mp3.toJson());
      expect(restored.transcodesAudio, isTrue);
      expect(restored.container, 'mp3');
      expect(restored.audioOutputBitrate, '320 kbps');
      expect(restored.audioSourceBitrateKbps, 128);
      expect(restored.key, mp3.key);

      const m4a = DownloadOption(
        kind: DownloadKind.audio,
        label: 'M4A · Best available',
        container: 'm4a',
        videoTag: null,
        audioTag: 140,
        sizeBytes: 1200000,
        audioOutputBitrate: 'Best available',
        audioSourceBitrateKbps: 128,
      );
      expect(m4a.key, isNot(mp3.key));
    });
  });

  late Directory root;
  late Directory tubeArena;
  late Directory downloads;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('tube_arena_features');
    tubeArena = Directory('${root.path}/TubeArena');
    downloads = Directory('${tubeArena.path}/Downloads');
  });

  final created = <DownloadsProvider>[];

  tearDown(() async {
    for (final provider in created) {
      await provider.flushSaves();
    }
    created.clear();
    // A download task may still be finishing a write; retry briefly.
    for (var attempt = 0; attempt < 20 && await root.exists(); attempt++) {
      try {
        await root.delete(recursive: true);
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  DownloadsProvider makeProvider(
    _Source source, {
    FreeSpaceResolver? freeSpace,
    Future<File> Function()? stateFileResolver,
    NetworkMonitor? network,
    Duration downloadRequestTimeout = const Duration(seconds: 45),
    Duration downloadIdleTimeout = const Duration(seconds: 45),
  }) {
    final provider = DownloadsProvider(
      source: source,
      downloadsDirectoryResolver: () async => downloads,
      freeSpace: freeSpace,
      stateFileResolver: stateFileResolver,
      network: network,
      downloadRequestTimeout: downloadRequestTimeout,
      downloadIdleTimeout: downloadIdleTimeout,
      merge: (video, audio, output) async {
        await File(output).writeAsBytes([...await File(video).readAsBytes(), ...await File(audio).readAsBytes()]);
        return true;
      },
    );
    created.add(provider);
    return provider;
  }

  Future<DownloadEntry> start(DownloadsProvider provider, {DownloadOption option = _muxed, String title = 'Video'}) =>
      provider.start(videoId: 'abcdefghijk', title: title, channelName: 'Channel', thumbnailUrl: '', option: option);

  group('download network timeouts', () {
    test('fails visibly when manifest size lookup never responds', () async {
      final source = _Source({18: List.filled(1000, 1)})..sizeGate = Completer<void>();
      final provider = makeProvider(source, downloadRequestTimeout: const Duration(milliseconds: 30));

      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.failed);

      expect(entry.error, contains('Timed out while checking the download source'));
    });

    test('fails visibly when opening the byte stream never responds', () async {
      final source = _Source({18: List.filled(1000, 1)})..openGate = Completer<void>();
      final provider = makeProvider(source, downloadRequestTimeout: const Duration(milliseconds: 30));

      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.failed);

      expect(entry.error, contains('Timed out while connecting to the download source'));
    });

    test('fails visibly when the byte stream stops producing chunks', () async {
      final source = _Source({18: List.filled(1000, 1)})..stallBeforeFirstChunk = true;
      final provider = makeProvider(source, downloadIdleTimeout: const Duration(milliseconds: 30));

      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.failed);

      expect(entry.error, contains('No download data arrived'));
    });

    testWidgets('shows connecting instead of 0 percent before the first byte', (tester) async {
      final source = _Source({18: List.filled(1000, 1)})..stallBeforeFirstChunk = true;
      final provider = makeProvider(source, downloadIdleTimeout: const Duration(minutes: 1));
      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.downloading);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: provider,
          child: MaterialApp(theme: AppTheme.lightTheme, home: const DownloadsScreen()),
        ),
      );
      await tester.pump();

      expect(find.text('Connecting to source...'), findsOneWidget);
      await provider.pause(entry.id);
    });
  });

  group('single download removal and recovery', () {
    test('removing an unfinished download while keeping files removes partial data', () async {
      final source = _Source({18: List.generate(1000, (i) => i % 256)})..gate = Completer<void>();
      final provider = makeProvider(source);
      final entry = await start(provider);
      await _waitFor(() => entry.receivedBytes == 500);

      final deleted = await provider.remove(entry, deleteFile: false);

      expect(deleted, isFalse);
      expect(provider.items, isEmpty);
      expect(await File(entry.singlePartPath).exists(), isFalse);
      expect(await File(entry.savedPath).exists(), isFalse);
    });

    test('removing a completed download while keeping files preserves the output', () async {
      final provider = makeProvider(_Source({18: List.filled(100, 3)}));
      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.completed);

      final deleted = await provider.remove(entry, deleteFile: false);

      expect(deleted, isFalse);
      expect(provider.items, isEmpty);
      expect(await File(entry.savedPath).exists(), isTrue);
    });

    test('restarts a completed download when its output was deleted externally', () async {
      final source = _Source({18: List.filled(100, 7)});
      final provider = makeProvider(source);
      final first = await start(provider);
      await _waitFor(() => first.status == DownloadStatus.completed);
      await File(first.savedPath).delete();

      final restarted = await start(provider);

      expect(identical(restarted, first), isTrue);
      await _waitFor(() => restarted.status == DownloadStatus.completed && File(restarted.savedPath).existsSync());
      expect(source.starts, [0, 0]);
      expect(await File(restarted.savedPath).exists(), isTrue);
    });
  });

  group('download selection removal', () {
    test('waits for an active download to stop before removing its record', () async {
      final source = _Source({18: List.generate(1000, (i) => i % 256)})..gate = Completer<void>();
      final provider = makeProvider(source);
      final entry = await start(provider);
      await _waitFor(() => entry.receivedBytes == 500);

      provider.toggleSelection(entry.id);
      await provider.removeSelected();

      expect(provider.items, isEmpty);
      expect(provider.selectedIds, isEmpty);
      expect(await File(entry.singlePartPath).exists(), isFalse);
      expect(await File(entry.savedPath).exists(), isFalse);
      await provider.flushSaves();
      final stateFile = File('${tubeArena.path}/downloads.json');
      if (await stateFile.exists()) {
        expect(jsonDecode(await stateFile.readAsString()), isEmpty);
      }
    });

    test('keeps a completed file when its record is removed', () async {
      final provider = makeProvider(_Source({18: List.filled(100, 1)}));
      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.completed);

      provider.toggleSelection(entry.id);
      await provider.removeSelected();

      expect(provider.items, isEmpty);
      expect(await File(entry.savedPath).exists(), isTrue);
    });
  });

  group('download persistence recovery', () {
    test('a failed save does not block the next save', () async {
      var failWrites = false;
      final stateFile = File('${tubeArena.path}/downloads.json');
      final provider = makeProvider(
        _Source({18: List.filled(100, 1)}),
        stateFileResolver: () async {
          if (failWrites) throw FileSystemException('simulated storage failure');
          return stateFile;
        },
      );

      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.completed);
      await provider.flushSaves();
      expect(await stateFile.exists(), isTrue);

      failWrites = true;
      provider.updatePath(entry.savedPath, entry.savedPath);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      failWrites = false;

      // A second mutation queues a new write after the failed one.
      provider.updatePath(entry.savedPath, entry.savedPath);
      await provider.flushSaves();

      final restored = jsonDecode(await stateFile.readAsString()) as List<dynamic>;
      expect(restored, hasLength(1));
      expect((restored.single as Map<String, dynamic>)['id'], entry.id);
    });
  });

  group('move to folder', () {
    test('moved downloads stay in sync and can still be deleted from Downloads', () async {
      final files = LocalFileManagerService.withBaseDirectory(tubeArena);
      final provider = makeProvider(_Source({18: List.filled(100, 1)}));
      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.completed);

      final oldPath = entry.savedPath;
      final newPath = await files.moveFileTo(oldPath, 'Music videos');
      expect(newPath, isNotNull);
      expect(newPath, endsWith('/Music videos/${oldPath.split('/').last}'));
      expect(await File(oldPath).exists(), isFalse);
      provider.updatePath(oldPath, newPath!);
      expect(entry.savedPath, newPath);
      expect((await files.getFilesInFolder('Music videos')).single.path, newPath);

      expect(await provider.remove(entry), isTrue);
      expect(await File(newPath).exists(), isFalse);
    });

    test('updatePath is persisted', () async {
      final files = LocalFileManagerService.withBaseDirectory(tubeArena);
      final provider = makeProvider(_Source({18: List.filled(100, 1)}));
      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.completed);
      final newPath = (await files.moveFileTo(entry.savedPath, 'Keep'))!;
      provider.updatePath(entry.savedPath, newPath);
      await provider.flushSaves();

      final reloaded = makeProvider(_Source({18: List.filled(100, 1)}));
      await reloaded.load();
      expect(reloaded.items.single.savedPath, newPath);
      expect(reloaded.items.single.status, DownloadStatus.completed);
    });

    test('updatePath restores an entry that was marked missing', () async {
      final provider = makeProvider(_Source({18: List.filled(10, 1)}));
      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.completed);
      final moved = File('${tubeArena.path}/Other/x.mp4');
      await moved.parent.create(recursive: true);
      await File(entry.savedPath).rename(moved.path);
      provider.markFileRemoved(entry.savedPath);
      expect(entry.status, DownloadStatus.failed);
      provider.updatePath(entry.savedPath, moved.path);
      expect(entry.status, DownloadStatus.completed);
      expect(entry.error, isNull);
    });

    test('moveFileTo renames on collision and refuses files outside the library', () async {
      final files = LocalFileManagerService.withBaseDirectory(tubeArena);
      await files.initialize();
      await Directory('${tubeArena.path}/Target').create(recursive: true);
      File('${tubeArena.path}/Target/a.mp4').writeAsStringSync('existing');
      final source = File('${downloads.path}/a.mp4')..writeAsStringSync('new');
      final moved = await files.moveFileTo(source.path, 'Target');
      expect(moved, endsWith('/Target/a (2).mp4'));
      expect(File(moved!).readAsStringSync(), 'new');

      expect(await files.moveFileTo(moved, 'Target'), isNull, reason: 'already in that folder');
      final outside = File('${root.path}/outside.mp4')..writeAsStringSync('x');
      expect(await files.moveFileTo(outside.path, 'Target'), isNull);
      expect(await files.moveFileTo(moved, '../escape'), isNull);
      expect(await outside.exists(), isTrue);
    });
  });

  group('library folder safety and cleanup', () {
    test('custom folder names cannot collide by case', () async {
      final files = LocalFileManagerService.withBaseDirectory(tubeArena);
      expect(await files.createFolder('My Videos'), isTrue);
      expect(await files.createFolder('my videos'), isFalse);
      expect(
        await files.getFolders().then(
          (folders) => folders.where((folder) => folder.name.toLowerCase() == 'my videos').length,
        ),
        1,
      );
    });

    test('storage size counts all library folders but excludes hidden and partial files', () async {
      final files = LocalFileManagerService.withBaseDirectory(tubeArena);
      await downloads.create(recursive: true);
      await File('${downloads.path}/final.mp4').writeAsBytes(List.filled(10, 1));
      await File('${downloads.path}/active.mp4.part').writeAsBytes(List.filled(90, 1));
      await File('${downloads.path}/.hidden.mp4').writeAsBytes(List.filled(30, 1));
      await File('${downloads.path}/index.tmp').writeAsBytes(List.filled(20, 1));

      for (final entry in {
        'Videos/video.mp4': 20,
        'Audio/audio.m4a': 30,
        'Shorts/short.mp4': 40,
        'Important Shorts/important.mp4': 50,
        'My Library/kept.mp4': 60,
      }.entries) {
        final file = File('${tubeArena.path}/${entry.key}');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(List.filled(entry.value, 1));
      }

      expect(await files.getTotalStorageSize(), 210);
    });

    test('clear all downloads empties built-in folders but preserves custom folders', () async {
      final files = LocalFileManagerService.withBaseDirectory(tubeArena);
      for (final name in ['Downloads', 'Videos', 'Audio', 'Shorts', 'Important Shorts']) {
        final folder = Directory('${tubeArena.path}/$name');
        await folder.create(recursive: true);
        await File('${folder.path}/item.bin').writeAsString('download');
      }
      final custom = Directory('${tubeArena.path}/My Files');
      await custom.create(recursive: true);
      final personal = File('${custom.path}/keep.txt')..writeAsStringSync('keep');
      await File('${tubeArena.path}/downloads.json').writeAsString('[]');
      await File('${tubeArena.path}/downloads.json.tmp').writeAsString('[]');

      expect(await files.clearAllDownloads(), isTrue);
      for (final name in ['Downloads', 'Videos', 'Audio', 'Shorts', 'Important Shorts']) {
        expect(Directory('${tubeArena.path}/$name').listSync(), isEmpty);
      }
      expect(await personal.readAsString(), 'keep');
      expect(await File('${tubeArena.path}/downloads.json').exists(), isFalse);
      expect(await File('${tubeArena.path}/downloads.json.tmp').exists(), isFalse);
    });
  });

  group('free space', () {
    test('estimate counts source, merged output, transcode output, and reserve once', () {
      expect(estimateRequiredBytes(0, needsMerge: true), 0);
      expect(estimateRequiredBytes(100, needsMerge: false), 100 + downloadSpaceReserve);
      expect(estimateRequiredBytes(100, needsMerge: true), 200 + downloadSpaceReserve);
      expect(estimateRequiredBytes(100, needsMerge: false, estimatedOutputBytes: 1600), 1700 + downloadSpaceReserve);
    });

    test('audio output estimates reflect selected formats without double counting', () {
      const wav = DownloadOption(
        kind: DownloadKind.audio,
        label: 'WAV · Lossless',
        container: 'wav',
        videoTag: null,
        audioTag: 140,
        sizeBytes: 100,
        audioOutputBitrate: 'Lossless',
        audioSourceBitrateKbps: 128,
      );
      const mp3 = DownloadOption(
        kind: DownloadKind.audio,
        label: 'MP3 · 256 kbps',
        container: 'mp3',
        videoTag: null,
        audioTag: 140,
        sizeBytes: 100,
        audioOutputBitrate: '256 kbps',
        audioSourceBitrateKbps: 128,
      );
      expect(estimateAudioOutputBytes(wav), 1600);
      expect(estimateAudioOutputBytes(mp3), 200);
    });

    test('refuses to start when the option clearly does not fit', () async {
      const mb = 1024 * 1024;
      final provider = makeProvider(_Source({18: List.filled(10, 1)}), freeSpace: (_) async => 150 * mb);
      const big = DownloadOption(
        kind: DownloadKind.video,
        label: '1080p',
        container: 'mp4',
        videoTag: 137,
        audioTag: 140,
        sizeBytes: 100 * mb,
      );
      await expectLater(
        start(provider, option: big),
        throwsA(isA<DownloadException>().having((e) => e.message, 'message', contains('Not enough storage'))),
      );
      expect(provider.items, isEmpty);
    });

    test('fails the download when real stream sizes do not fit', () async {
      final provider = makeProvider(_Source({18: List.filled(1000, 1)}), freeSpace: (_) async => 1000);
      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.failed);
      expect(entry.error, contains('Not enough storage'));
    });

    test('rechecks remaining storage when resuming a partial download', () async {
      var free = downloadSpaceReserve + 1000;
      var checks = 0;
      final source = _Source({18: List.generate(1000, (i) => i % 256)})..gate = Completer<void>();
      final provider = makeProvider(
        source,
        freeSpace: (_) async {
          checks++;
          return free;
        },
      );
      final entry = await start(provider);
      await _waitFor(() => entry.receivedBytes == 500);
      await provider.pause(entry.id);
      expect(entry.status, DownloadStatus.paused);

      free = downloadSpaceReserve + 499;
      await provider.resume(entry.id);
      await _waitFor(() => entry.status == DownloadStatus.failed);

      expect(checks, 2);
      expect(entry.error, contains('Not enough storage'));
      expect(await File(entry.singlePartPath).length(), 500);
    });

    test('marking a file removed resets progress before a retry', () async {
      var free = downloadSpaceReserve + 1000;
      var checks = 0;
      final provider = makeProvider(
        _Source({18: List.filled(1000, 1)}),
        freeSpace: (_) async {
          checks++;
          return free;
        },
      );
      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.completed);
      await File(entry.savedPath).delete();

      provider.markFileRemoved(entry.savedPath);
      expect(entry.status, DownloadStatus.failed);
      expect(entry.receivedBytes, 0);

      free = downloadSpaceReserve + 999;
      await provider.retry(entry.id);
      await _waitFor(() => entry.status == DownloadStatus.failed);
      expect(checks, 2);
      expect(entry.error, contains('Not enough storage'));
    });

    test('unknown free space never blocks', () async {
      final provider = makeProvider(_Source({18: List.filled(100, 1)}), freeSpace: (_) async => null);
      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.completed);
    });
  });

  group('Wi-Fi only', () {
    test('Wi-Fi-only waiting uses a regular notification, not a foreground service', () async {
      final notifier = _Notifier();
      final network = _Network(false);
      final source = _Source({18: List.generate(1000, (i) => i % 256)})..gate = Completer<void>();
      final provider = makeProvider(source, network: network);
      await provider.setWifiOnly(true);
      final controller = DownloadNotificationController(provider, notifier, minInterval: Duration.zero);

      final entry = await start(provider);
      await _waitFor(() => notifier.waiting.isNotEmpty);
      expect(entry.status, DownloadStatus.queued);
      expect(notifier.waiting.last.text, 'Waiting for Wi-Fi');
      expect(notifier.progress, isEmpty);

      network.set(true);
      await _waitFor(() => entry.receivedBytes == 500);
      expect(notifier.progress, isNotEmpty);
      source.gate!.complete();
      await _waitFor(() => entry.status == DownloadStatus.completed);
      expect(notifier.stops, 1);
      controller.dispose();
    });

    test('queued downloads wait for Wi-Fi and start when it returns', () async {
      final network = _Network(false);
      final provider = makeProvider(_Source({18: List.filled(100, 1)}), network: network);
      await provider.load();
      await provider.setWifiOnly(true);
      final entry = await start(provider);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(entry.status, DownloadStatus.queued);
      expect(provider.waitingForWifi, isTrue);

      network.set(true);
      await _waitFor(() => entry.status == DownloadStatus.completed);
      expect(provider.waitingForWifi, isFalse);
    });

    test('unknown network state does not bypass Wi-Fi-only protection', () async {
      final network = _Network(false)..failCheck = true;
      final provider = makeProvider(_Source({18: List.filled(100, 1)}), network: network);
      await provider.setWifiOnly(true);

      expect(provider.waitingForWifi, isTrue);
      final entry = await start(provider);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(entry.status, DownloadStatus.queued);

      network
        ..failCheck = false
        ..set(true);
      await _waitFor(() => entry.status == DownloadStatus.completed);
      expect(provider.waitingForWifi, isFalse);
    });

    test('losing Wi-Fi requeues a running download, which resumes from saved bytes', () async {
      final network = _Network(true);
      final source = _Source({18: List.generate(1000, (i) => i % 256)})..gate = Completer<void>();
      final provider = makeProvider(source, network: network);
      await provider.load();
      await provider.setWifiOnly(true);
      final entry = await start(provider);
      await _waitFor(() => entry.receivedBytes == 500);

      network.set(false);
      await _waitFor(() => entry.status == DownloadStatus.queued);
      source.gate = null;
      network.set(true);
      await _waitFor(() => entry.status == DownloadStatus.completed);
      expect(source.starts.last, 500);
      expect(await File(entry.savedPath).readAsBytes(), List.generate(1000, (i) => i % 256));
    });

    test('rejects a resumed response when the server ignores the byte range', () async {
      final payload = List.generate(1000, (i) => i % 256);
      final source = _Source({18: payload})..gate = Completer<void>();
      final provider = makeProvider(source);
      final entry = await start(provider);
      await _waitFor(() => entry.receivedBytes == 500);

      await provider.pause(entry.id);
      expect(entry.status, DownloadStatus.paused);

      source
        ..gate = null
        ..ignoreRange = true;
      await provider.resume(entry.id);
      await _waitFor(() => entry.status == DownloadStatus.failed);

      expect(entry.error, contains('invalid byte range'));
      expect(await File(entry.savedPath).exists(), isFalse);
    });

    test('turning the setting off releases waiting downloads', () async {
      final provider = makeProvider(_Source({18: List.filled(100, 1)}), network: _Network(false));
      await provider.setWifiOnly(true);
      final entry = await start(provider);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(entry.status, DownloadStatus.queued);
      await provider.setWifiOnly(false);
      await _waitFor(() => entry.status == DownloadStatus.completed);
    });

    test('the setting is remembered', () async {
      final provider = makeProvider(
        _Source({
          18: [1],
        }),
      );
      await provider.setWifiOnly(true);
      final reloaded = makeProvider(
        _Source({
          18: [1],
        }),
      );
      await reloaded.load();
      expect(reloaded.wifiOnly, isTrue);
    });

    testWidgets('Downloads screen menu toggles Wi-Fi only', (tester) async {
      final provider = DownloadsProvider(downloadsDirectoryResolver: () async => Directory.systemTemp);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: provider,
          child: MaterialApp(theme: AppTheme.lightTheme, home: const DownloadsScreen()),
        ),
      );
      await tester.tap(find.byTooltip('Download settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Download on Wi-Fi only'));
      await tester.pumpAndSettle();
      expect(provider.wifiOnly, isTrue);
    });
  });

  group('notifications', () {
    test('shows progress while downloading, then a completion notice', () async {
      final notifier = _Notifier();
      final source = _Source({18: List.filled(1000, 1)})..gate = Completer<void>();
      final provider = makeProvider(source);
      final controller = DownloadNotificationController(provider, notifier, minInterval: Duration.zero);
      final entry = await start(provider, title: 'My video');
      await _waitFor(() => entry.receivedBytes == 500);
      expect(notifier.progress.last.title, 'My video');
      expect(notifier.progress.last.percent, 50);

      source.gate!.complete();
      await _waitFor(() => entry.status == DownloadStatus.completed);
      await Future<void>.delayed(Duration.zero);
      expect(notifier.results.single.success, isTrue);
      expect(notifier.results.single.title, 'My video');
      expect(notifier.stops, 1);
      controller.dispose();
    });

    test('reports failures', () async {
      final notifier = _Notifier();
      final provider = makeProvider(_Source({18: List.filled(10, 1)})..fail = true);
      final controller = DownloadNotificationController(provider, notifier);
      final entry = await start(provider);
      await _waitFor(() => entry.status == DownloadStatus.failed);
      expect(notifier.results.single.success, isFalse);
      expect(notifier.stops, 1);
      controller.dispose();
    });

    test('progressInfo summarises several downloads', () {
      DownloadEntry entry(String id, DownloadStatus status, int got, int total) => DownloadEntry(
        id: id,
        videoId: id,
        title: id,
        channelName: '',
        thumbnailUrl: '',
        option: _muxed,
        savedPath: '/x/$id.mp4',
        status: status,
        receivedBytes: got,
        totalBytes: total,
      );
      expect(DownloadNotificationController.progressInfo([entry('a', DownloadStatus.completed, 1, 1)]), isNull);
      final info = DownloadNotificationController.progressInfo([
        entry('a', DownloadStatus.downloading, 25, 100),
        entry('b', DownloadStatus.queued, 0, 100),
      ])!;
      expect(info.title, 'Downloading 2 files');
      expect(info.percent, 12);
      final waiting = DownloadNotificationController.progressInfo([
        entry('a', DownloadStatus.queued, 0, 100),
      ], waitingForWifi: true)!;
      expect(waiting.text, 'Waiting for Wi-Fi');
      expect(waiting.percent, -1);

      const audioOption = DownloadOption(
        kind: DownloadKind.audio,
        label: 'MP3 · 192 kbps',
        container: 'mp3',
        videoTag: null,
        audioTag: 140,
        sizeBytes: 100,
        audioOutputBitrate: '192 kbps',
        audioSourceBitrateKbps: 128,
      );
      final converting = DownloadEntry(
        id: 'audio',
        videoId: 'audio',
        title: 'Audio',
        channelName: '',
        thumbnailUrl: '',
        option: audioOption,
        savedPath: '/x/audio.mp3',
        status: DownloadStatus.merging,
      );
      expect(DownloadNotificationController.progressInfo([converting])!.text, 'Converting audio format...');
      final mergingVideo = DownloadEntry(
        id: 'video',
        videoId: 'video',
        title: 'Video',
        channelName: '',
        thumbnailUrl: '',
        option: _muxed,
        savedPath: '/x/video.mp4',
        status: DownloadStatus.merging,
      );
      expect(DownloadNotificationController.progressInfo([mergingVideo])!.text, 'Combining video and audio...');
    });
  });

  group('batch download', () {
    test('concurrent starts with the same title get distinct files', () async {
      final provider = makeProvider(_Source({18: List.filled(10, 1)}));
      final entries = await Future.wait([
        for (var i = 0; i < 3; i++)
          provider.start(videoId: 'video$i', title: 'Same', channelName: '', thumbnailUrl: '', option: _muxed),
      ]);
      expect(entries.map((e) => e.savedPath).toSet(), hasLength(3));
      await _waitFor(() => entries.every((e) => e.status == DownloadStatus.completed));
    });

    test('runs with limited concurrency and collects failures', () async {
      var inFlight = 0;
      var maxInFlight = 0;
      final progress = <int>[];
      final result = await runBatch<int>(List.generate(10, (i) => i), (i) async {
        inFlight++;
        maxInFlight = inFlight > maxInFlight ? inFlight : maxInFlight;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        inFlight--;
        if (i.isOdd) throw const YoutubeServiceException('Video unavailable');
      }, onProgress: (done, total) => progress.add(done));
      expect(maxInFlight, 3);
      expect(progress.first, 0);
      expect(progress.last, 10);
      expect(result.succeeded, 5);
      expect(result.failures.map((f) => f.item), unorderedEquals([1, 3, 5, 7, 9]));
      expect(result.failures.first.reason, 'Video unavailable');

      final summary = batchSummary<int>(result, (i) => 'Video $i', skipped: 1);
      expect(summary, startsWith('Started 5 download(s). 5 failed: '));
      expect(summary, contains('and 3 more'));
      expect(summary, endsWith('1 sample video(s) skipped.'));
    });

    test('progress label', () {
      expect(batchProgressLabel(0, 10), 'Preparing 1 of 10');
      expect(batchProgressLabel(2, 10), 'Preparing 3 of 10');
      expect(batchProgressLabel(10, 10), 'Preparing 10 of 10');
    });

    test('empty batch', () async {
      final result = await runBatch<int>([], (_) async {});
      expect(result.succeeded, 0);
      expect(result.failures, isEmpty);
    });
  });

  group('save to phone helpers', () {
    test('MIME types and audio detection', () {
      expect(isAudioFile('/a/b/song.m4a'), isTrue);
      expect(isAudioFile('/a/b/song.weba'), isTrue);
      expect(isAudioFile('/a/b/clip.mp4'), isFalse);
      expect(mimeTypeFor('song.weba'), 'audio/webm');
      expect(mimeTypeFor('clip.mp4'), 'video/mp4');
      expect(mimeTypeFor('clip.mkv'), 'video/x-matroska');
      expect(mimeTypeFor('song.m4a'), 'audio/mp4');
      expect(mimeTypeFor('song.webm', audio: true), 'audio/webm');
      expect(mimeTypeFor('clip.webm'), 'video/webm');
      expect(savedToPhoneMessage(PublicCollection.music), contains('Music/Tube Arena'));
    });

    test('isUnmetered', () {
      expect(isUnmetered(const []), isFalse);
    });
  });
}
