import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/ffmpeg_merge_service.dart';
import '../services/network_monitor.dart';
import '../services/youtube_extraction_service.dart';

enum DownloadStatus { queued, downloading, paused, merging, completed, failed, canceled }

/// One download in the Downloads list. Persisted to `downloads.json`.
class DownloadEntry {
  DownloadEntry({
    required this.id,
    required this.videoId,
    required this.title,
    required this.channelName,
    required this.thumbnailUrl,
    required this.option,
    required this.savedPath,
    this.status = DownloadStatus.queued,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.error,
    this.isShort = false,
    this.isProtected = false,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  final String id;
  final String videoId;
  final String title;
  final String channelName;
  final String thumbnailUrl;
  final DownloadOption option;

  /// Final file path. Only exists on disk once [status] is completed. Changes
  /// when the file is moved to another Library folder.
  String savedPath;
  final DateTime createdAt;

  DownloadStatus status;
  int receivedBytes;
  int totalBytes;
  String? error;
  final bool isShort;
  bool isProtected;

  double get progress => totalBytes <= 0 ? 0 : (receivedBytes / totalBytes).clamp(0, 1).toDouble();
  bool get isActive =>
      status == DownloadStatus.queued || status == DownloadStatus.downloading || status == DownloadStatus.merging;
  bool get canResume =>
      status == DownloadStatus.paused || status == DownloadStatus.failed || status == DownloadStatus.canceled;

  String get videoPartPath => '$savedPath.video.part';
  String get audioPartPath => '${File(savedPath).parent.parent.path}/Audio/.$id.audio.part';
  String get singlePartPath => '$savedPath.part';
  String get legacyAudioPartPath => '$savedPath.audio.part';
  List<String> get partPaths => [videoPartPath, audioPartPath, legacyAudioPartPath, singlePartPath];

  Map<String, dynamic> toJson() => {
    'id': id,
    'videoId': videoId,
    'title': title,
    'channelName': channelName,
    'thumbnailUrl': thumbnailUrl,
    'option': option.toJson(),
    'savedPath': savedPath,
    'status': status.name,
    'receivedBytes': receivedBytes,
    'totalBytes': totalBytes,
    'error': error,
    'isShort': isShort,
    'isProtected': isProtected,
    'createdAt': createdAt.toIso8601String(),
  };

  factory DownloadEntry.fromJson(Map<String, dynamic> json) => DownloadEntry(
    id: json['id'] as String,
    videoId: json['videoId'] as String,
    title: json['title'] as String,
    channelName: json['channelName'] as String? ?? '',
    thumbnailUrl: json['thumbnailUrl'] as String? ?? '',
    option: DownloadOption.fromJson(Map<String, dynamic>.from(json['option'] as Map)),
    savedPath: json['savedPath'] as String,
    status: DownloadStatus.values.asNameMap()[json['status']] ?? DownloadStatus.failed,
    receivedBytes: (json['receivedBytes'] as num?)?.toInt() ?? 0,
    totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
    error: json['error'] as String?,
    isShort: json['isShort'] as bool? ?? false,
    isProtected: json['isProtected'] as bool? ?? false,
    createdAt: DateTime.tryParse(json['createdAt'] as String? ?? ''),
  );
}

/// A ranged byte stream for one YouTube stream (itag).
class SourceStream {
  const SourceStream({required this.totalBytes, required this.bytes});
  final int totalBytes;
  final Stream<List<int>> bytes;
}

/// Where download bytes come from. Abstracted so tests can use fake data.
abstract class DownloadSource {
  Future<int> sizeOf(String videoId, int tag);
  Future<SourceStream> open(String videoId, int tag, {int start = 0});
}

class YoutubeDownloadSource implements DownloadSource {
  YoutubeDownloadSource(this._youtube);
  final YoutubeExtractionService _youtube;

  @override
  Future<int> sizeOf(String videoId, int tag) async => (await _youtube.streamForTag(videoId, tag)).size.totalBytes;

  @override
  Future<SourceStream> open(String videoId, int tag, {int start = 0}) async {
    final info = await _youtube.streamForTag(videoId, tag);
    return SourceStream(
      totalBytes: info.size.totalBytes,
      bytes: _youtube.openStream(info, start: start),
    );
  }
}

typedef MergeFunction = Future<bool> Function(String videoPath, String audioPath, String outputPath);

/// Returns the free bytes on the volume holding [path], or null when unknown.
typedef FreeSpaceResolver = Future<int?> Function(String path);

/// A download could not be started. [message] is safe to show to users.
class DownloadException implements Exception {
  const DownloadException(this.message);
  final String message;
  @override
  String toString() => message;
}

class _Cancelled implements Exception {}

/// Bytes kept free on top of the download itself, so the phone never fills up.
const downloadSpaceReserve = 50 * 1024 * 1024;

/// Bytes needed for input streams, any merged output, an optional transcode
/// output, and a safety reserve. [streamBytes] is the combined input size.
int estimateRequiredBytes(int streamBytes, {required bool needsMerge, int estimatedOutputBytes = 0}) {
  if (streamBytes <= 0) return 0;
  final mergedOutputBytes = needsMerge ? streamBytes : 0;
  return streamBytes + mergedOutputBytes + estimatedOutputBytes + downloadSpaceReserve;
}

/// Conservative output estimate for a selected audio transcode.
int estimateAudioOutputBytes(DownloadOption option) {
  if (!option.transcodesAudio || option.sizeBytes <= 0) return 0;
  switch (option.container.toLowerCase()) {
    case 'wav':
      return option.sizeBytes * 16;
    case 'flac':
      return option.sizeBytes * 3;
    default:
      final bitrate = option.audioOutputBitrate;
      final sourceRate = option.audioSourceBitrateKbps;
      if (bitrate == null || bitrate == 'Best available' || sourceRate == null || sourceRate <= 0) {
        return option.sizeBytes * 2;
      }
      final targetRate = int.tryParse(bitrate.replaceAll(' kbps', ''));
      if (targetRate == null || targetRate <= 0) return option.sizeBytes * 2;
      return (option.sizeBytes * targetRate / sourceRate).ceil();
  }
}

String formatByteCount(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value >= 10 || unit == 0 ? value.toStringAsFixed(0) : value.toStringAsFixed(1)} ${units[unit]}';
}

/// Owns the download queue: start, progress, pause/resume, retry, cancel,
/// merge, persistence and deletion. Downloads run while the app process is
/// alive; anything interrupted is shown as paused and resumes from the bytes
/// already on disk.
class DownloadsProvider extends ChangeNotifier {
  DownloadsProvider({
    DownloadSource? source,
    MergeFunction? merge,
    Future<Directory> Function()? downloadsDirectoryResolver,
    FreeSpaceResolver? freeSpace,
    Future<File> Function()? stateFileResolver,
    NetworkMonitor? network,
    this.maxConcurrent = 2,
    this.downloadRequestTimeout = const Duration(seconds: 45),
    this.downloadIdleTimeout = const Duration(seconds: 45),
  }) : _source = source,
       _merge =
           merge ?? ((v, a, o) => FFmpegMergeService().mergeVideoAndAudio(videoPath: v, audioPath: a, outputPath: o)),
       _downloadsDirectoryResolver = downloadsDirectoryResolver ?? defaultDownloadsDirectory,
       _freeSpace = freeSpace,
       _stateFileResolver = stateFileResolver,
       _network = network {
    _networkSubscription = network?.onWifiChanged.listen(_onWifiChanged);
  }

  static const wifiOnlyPreferenceKey = 'download_wifi_only';
  static const shortsLimitPreferenceKey = 'shorts_download_limit_v1';
  static const defaultShortsLimit = 1000;

  static Future<Directory> defaultDownloadsDirectory() async {
    final documents = await getApplicationDocumentsDirectory();
    return Directory('${documents.path}/TubeArena/Downloads');
  }

  DownloadSource? _source;
  final MergeFunction _merge;
  final Future<Directory> Function() _downloadsDirectoryResolver;
  final FreeSpaceResolver? _freeSpace;
  final Future<File> Function()? _stateFileResolver;
  final NetworkMonitor? _network;
  StreamSubscription<bool>? _networkSubscription;
  final int maxConcurrent;

  /// Maximum wait for manifest/stream setup before a task fails visibly.
  final Duration downloadRequestTimeout;

  /// Maximum time the byte stream may remain idle between chunks.
  final Duration downloadIdleTimeout;

  bool _wifiOnly = false;
  bool? _onWifi;
  int? _shortsLimit = defaultShortsLimit;
  Future<void> _shortsRotation = Future<void>.value();

  final List<DownloadEntry> _items = [];
  final Set<String> _selectedIds = {};
  final Map<String, StreamSubscription<List<int>>> _subscriptions = {};
  final Set<String> _running = {};
  final Set<String> _stopRequested = {};
  final Map<String, Completer<void>> _finished = {};
  bool _loaded = false;
  bool _disposed = false;
  Future<void>? _loading;
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  set source(DownloadSource value) => _source = value;

  void _notifyIfAlive() {
    if (!_disposed) notifyListeners();
  }

  /// When true, downloads only run on Wi-Fi (or another unmetered network).
  bool get wifiOnly => _wifiOnly;

  /// True when queued downloads are held back until Wi-Fi is available.
  bool get waitingForWifi => _wifiOnly && _onWifi != true;

  /// Maximum number of retained Shorts; null means no count-based limit.
  int? get shortsLimit => _shortsLimit;
  List<DownloadEntry> get shorts => List.unmodifiable(_items.where((entry) => entry.isShort));
  List<DownloadEntry> get downloadedShorts =>
      List.unmodifiable(_items.where((entry) => entry.isShort && entry.status == DownloadStatus.completed));

  Future<void> setShortsLimit(int? value) async {
    if (value != null && value < 1) throw ArgumentError.value(value, 'value', 'Shorts limit must be positive or null.');
    _shortsLimit = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(shortsLimitPreferenceKey, value ?? -1);
    _notifyIfAlive();
  }

  Future<void> setWifiOnly(bool value) async {
    if (_wifiOnly == value) return;
    _wifiOnly = value;
    if (value) await _refreshWifi();
    _notifyIfAlive();
    try {
      await (await SharedPreferences.getInstance()).setBool(wifiOnlyPreferenceKey, value);
    } catch (error) {
      debugPrint('Could not save the Wi-Fi setting: $error');
    }
    if (waitingForWifi) {
      await _holdForWifi();
    } else {
      _pump();
    }
  }

  Future<void> _refreshWifi() async {
    final network = _network;
    if (network == null) return;
    try {
      _onWifi = await network.isOnWifi();
    } catch (_) {
      _onWifi = null;
    }
  }

  Future<void> _onWifiChanged(bool onWifi) async {
    if (_onWifi == onWifi) return;
    _onWifi = onWifi;
    _notifyIfAlive();
    if (waitingForWifi) {
      await _holdForWifi();
    } else {
      _pump();
    }
  }

  // Wi-Fi was lost: running downloads go back to the queue and continue from
  // the bytes already saved once Wi-Fi returns.
  Future<void> _holdForWifi() async {
    for (final entry in _items.where((e) => e.status == DownloadStatus.downloading).toList()) {
      await _stop(entry, DownloadStatus.queued);
    }
  }

  List<DownloadEntry> get items => List.unmodifiable(_items);
  List<String> get selectedIds => List.unmodifiable(_selectedIds.toList());
  bool get hasSelection => _selectedIds.isNotEmpty;
  bool isSelected(String id) => _selectedIds.contains(id);

  DownloadEntry? byId(String id) {
    for (final item in _items) {
      if (item.id == id) return item;
    }
    return null;
  }

  // ------------------------------------------------------------ persistence

  Future<File> _stateFile() async {
    final resolver = _stateFileResolver;
    if (resolver != null) return resolver();
    final dir = await _downloadsDirectoryResolver();
    return File('${dir.parent.path}/downloads.json');
  }

  /// Loads the saved list. Downloads interrupted by the app closing are
  /// marked paused so the user can resume them.
  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _wifiOnly = prefs.getBool(wifiOnlyPreferenceKey) ?? _wifiOnly;
      final storedShortsLimit = prefs.getInt(shortsLimitPreferenceKey);
      _shortsLimit = storedShortsLimit == null
          ? defaultShortsLimit
          : storedShortsLimit < 1
          ? null
          : storedShortsLimit;
    } catch (error) {
      debugPrint('Could not read download settings: $error');
    }
    await _refreshWifi();
    try {
      final file = await _stateFile();
      if (await file.exists()) {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is List) {
          for (final raw in decoded) {
            try {
              final entry = DownloadEntry.fromJson(Map<String, dynamic>.from(raw as Map));
              if (entry.isActive) entry.status = DownloadStatus.paused;
              if (entry.status == DownloadStatus.completed && !await File(entry.savedPath).exists()) {
                entry
                  ..status = DownloadStatus.failed
                  ..receivedBytes = 0
                  ..totalBytes = entry.option.sizeBytes
                  ..error = 'File was removed from the device.';
              }
              if (_items.every((e) => e.id != entry.id)) _items.add(entry);
            } catch (error) {
              debugPrint('Skipping unreadable download record: $error');
            }
          }
        }
      }
    } catch (error) {
      debugPrint('Could not load downloads: $error');
    }
    _loaded = true;
    _notifyIfAlive();
  }

  Future<void> _saveChain = Future<void>.value();

  // Saves run one at a time so concurrent writes never race on the temp file.
  // A failed write must not poison the queue: the next save gets a fresh attempt.
  Future<void> _save() => _saveChain = _saveChain.catchError((_) {}).then((_) => _writeState());

  /// Completes once every queued save has been written (used by tests).
  @visibleForTesting
  Future<void> flushSaves() async {
    Future<void> chain;
    do {
      chain = _saveChain;
      await chain;
    } while (!identical(chain, _saveChain));
  }

  Future<void> _writeState() async {
    File? tmp;
    try {
      final file = await _stateFile();
      await file.parent.create(recursive: true);
      tmp = File('${file.path}.tmp');
      await tmp.writeAsString(jsonEncode(_items.map((e) => e.toJson()).toList()), flush: true);
      await tmp.rename(file.path);
    } catch (error) {
      if (tmp != null) {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {
          // Preserve the original persistence error.
        }
      }
      debugPrint('Could not save downloads: $error');
      rethrow;
    }
  }

  void _changed({bool persist = true, bool throttle = false}) {
    if (_disposed) return;
    if (throttle) {
      final now = DateTime.now();
      if (now.difference(_lastNotify) < const Duration(milliseconds: 250)) return;
      _lastNotify = now;
    }
    _notifyIfAlive();
    if (persist) {
      unawaited(
        _save().catchError((Object error) {
          debugPrint('Download list is not yet saved; a later change will retry: $error');
        }),
      );
    }
  }

  // ---------------------------------------------------------------- actions

  /// Queues a download. Returns the existing entry instead of duplicating
  /// one that is already downloading or finished.
  Future<DownloadEntry> start({
    required String videoId,
    required String title,
    required String channelName,
    required String thumbnailUrl,
    required DownloadOption option,
    bool isShort = false,
  }) async {
    if (!_loaded) await load();
    if (isShort && option.kind != DownloadKind.video) {
      throw const DownloadException('Shorts library accepts video downloads only.');
    }
    final id = '$videoId-${option.key}${isShort ? '-short' : ''}';
    final existing = byId(id);
    if (existing != null) {
      // A completed record can outlive a file deleted externally (Files,
      // Gallery, USB, etc.). Treat a missing or empty output as recoverable
      // instead of reporting a download that is no longer on the device.
      if (existing.status == DownloadStatus.completed) {
        var outputAvailable = false;
        try {
          final output = File(existing.savedPath);
          outputAvailable = await output.exists() && await output.length() > 0;
        } catch (_) {
          outputAvailable = false;
        }
        if (!outputAvailable) {
          await _deleteParts(existing);
          existing
            ..status = DownloadStatus.failed
            ..receivedBytes = 0
            ..totalBytes = existing.option.sizeBytes
            ..error = 'File was removed from the device.';
          _changed();
        }
      }
      if (existing.canResume) await resume(existing.id);
      return existing;
    }
    final downloadsDirectory = await _downloadsDirectoryResolver();
    final root = downloadsDirectory.parent;
    final directory = option.kind == DownloadKind.audio
        ? Directory('${root.path}/Audio')
        : isShort
        ? Directory('${root.path}/Shorts')
        : Directory('${root.path}/Videos');
    await directory.create(recursive: true);
    await _ensureSpace(
      directory.path,
      option.sizeBytes,
      needsMerge: option.needsMerge,
      estimatedOutputBytes: estimateAudioOutputBytes(option),
    );
    if (isShort) await _ensureShortCapacity();
    // Another start() for the same item may have finished while we awaited.
    final raced = byId(id);
    if (raced != null) return raced;
    // From here on everything is synchronous, so concurrent starts (batch
    // downloads) can never pick the same file name.
    final entry = DownloadEntry(
      id: id,
      videoId: videoId,
      title: title,
      channelName: channelName,
      thumbnailUrl: thumbnailUrl,
      option: option,
      savedPath: _uniquePath(directory, '${safeFileName(title)} (${option.label})', option.extension),
      totalBytes: option.sizeBytes,
      isShort: isShort,
    );
    _items.insert(0, entry);
    _changed();
    _pump();
    return entry;
  }

  Future<void> _ensureShortCapacity() async {
    final limit = _shortsLimit;
    if (limit == null) return;
    final protectedCount = _items
        .where((entry) => entry.isShort && entry.isProtected && entry.status == DownloadStatus.completed)
        .length;
    if (protectedCount >= limit) {
      throw const DownloadException(
        'The Shorts limit is occupied by protected videos. Increase the limit or unprotect a Short before downloading more.',
      );
    }
  }

  /// Throws a [DownloadException] when the device clearly lacks room for
  /// [streamBytes]. Unknown sizes or free space never block a download.
  Future<void> _ensureSpace(
    String directory,
    int streamBytes, {
    required bool needsMerge,
    int estimatedOutputBytes = 0,
  }) async {
    final needed = estimateRequiredBytes(
      streamBytes,
      needsMerge: needsMerge,
      estimatedOutputBytes: estimatedOutputBytes,
    );
    await _ensureRequiredSpace(directory, needed);
  }

  Future<void> _ensureRequiredSpace(String directory, int neededBytes) async {
    final resolver = _freeSpace;
    if (resolver == null || neededBytes <= 0) return;
    int? free;
    try {
      free = await resolver(directory);
    } catch (_) {
      free = null;
    }
    if (free != null && free < neededBytes) {
      throw DownloadException(
        'Not enough storage. This download needs about ${formatByteCount(neededBytes)} '
        'but only ${formatByteCount(free)} is free.',
      );
    }
  }

  Future<void> _withShortsRotation(Future<void> Function() action) async {
    final previous = _shortsRotation;
    final completer = Completer<void>();
    _shortsRotation = completer.future;
    try {
      await previous;
      await action();
    } finally {
      completer.complete();
    }
  }

  Future<void> _trimShortsAfterCompletion() async {
    final limit = _shortsLimit;
    if (limit == null) return;
    while (_items.where((entry) => entry.isShort && entry.status == DownloadStatus.completed).length > limit) {
      final candidates =
          _items
              .where((entry) => entry.isShort && !entry.isProtected && entry.status == DownloadStatus.completed)
              .toList()
            ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      if (candidates.isEmpty) return;
      final oldest = candidates.first;
      final wasSelected = _selectedIds.contains(oldest.id);

      // Persist the list change before deleting media. If persistence fails,
      // restore the in-memory record and leave its file untouched.
      _items.remove(oldest);
      _selectedIds.remove(oldest.id);
      try {
        await _save();
      } catch (error) {
        _items.add(oldest);
        if (wasSelected) _selectedIds.add(oldest.id);
        _notifyIfAlive();
        debugPrint('Shorts rotation paused because the library could not be saved: $error');
        return;
      }

      if (await File(oldest.savedPath).exists() && !await _deleteManaged(oldest.savedPath)) {
        _items.add(oldest);
        if (wasSelected) _selectedIds.add(oldest.id);
        try {
          await _save();
        } catch (error) {
          debugPrint('Could not restore the Shorts record after a file-delete failure: $error');
        }
        _notifyIfAlive();
        return;
      }
      _notifyIfAlive();
    }
  }

  Future<void> setShortProtected(String id, bool protected) async {
    final entry = byId(id);
    if (entry == null || !entry.isShort || entry.isProtected == protected) return;
    final previous = entry.isProtected;
    entry.isProtected = protected;
    try {
      if (entry.status == DownloadStatus.completed) {
        if (protected) {
          await _moveShortToProtectedFolder(entry);
        } else {
          final root = (await _downloadsDirectoryResolver()).parent;
          final target = Directory('${root.path}/Shorts');
          await target.create(recursive: true);
          final source = File(entry.savedPath);
          if (await source.exists()) {
            final destination = _uniquePath(target, safeFileName(entry.title), entry.option.extension);
            await source.rename(destination);
            entry.savedPath = destination;
          }
        }
      }
    } catch (_) {
      entry.isProtected = previous;
      rethrow;
    }
    _changed();
  }

  Future<void> _moveShortToProtectedFolder(DownloadEntry entry) async {
    final root = (await _downloadsDirectoryResolver()).parent;
    final target = Directory('${root.path}/Important Shorts');
    await target.create(recursive: true);
    final source = File(entry.savedPath);
    if (!await source.exists()) return;
    // A protected Short may already download directly into this folder when
    // it is resumed. Do not rename it to an unnecessary "(2)" filename.
    if (source.parent.absolute.path == target.absolute.path) return;
    final destination = _uniquePath(target, safeFileName(entry.title), entry.option.extension);
    await source.rename(destination);
    entry.savedPath = destination;
  }

  /// Keeps a download record in sync after its file was moved inside the
  /// Library. A record that was marked missing is restored when the file exists.
  void updatePath(String oldPath, String newPath) {
    var changed = false;
    for (final entry in _items) {
      if (entry.savedPath != oldPath) continue;
      entry.savedPath = newPath;
      if (entry.status == DownloadStatus.failed && entry.error == 'File was removed from the device.') {
        if (File(newPath).existsSync()) {
          entry
            ..status = DownloadStatus.completed
            ..error = null;
        }
      }
      changed = true;
    }
    if (changed) _changed();
  }

  /// Rewrites persisted download paths when a Library folder is renamed.
  /// Derived part-file paths are updated automatically because they use savedPath.
  void updateFolderPath(String oldFolderPath, String newFolderPath) {
    final oldPrefix = oldFolderPath.endsWith(Platform.pathSeparator)
        ? oldFolderPath
        : '$oldFolderPath${Platform.pathSeparator}';
    var changed = false;
    for (final entry in _items) {
      if (!entry.savedPath.startsWith(oldPrefix)) continue;
      entry.savedPath = '$newFolderPath${entry.savedPath.substring(oldFolderPath.length)}';
      changed = true;
    }
    if (changed) _changed();
  }

  Future<void> pause(String id) async {
    final entry = byId(id);
    if (entry == null || !entry.isActive || entry.status == DownloadStatus.merging) return;
    await _stop(entry, DownloadStatus.paused);
  }

  Future<void> resume(String id) async {
    final entry = byId(id);
    if (entry == null || !entry.canResume) return;
    try {
      // A protected Short already owns a protected slot. It must remain
      // resumable even when protected Shorts have reached the configured cap.
      if (entry.isShort && !entry.isProtected) await _ensureShortCapacity();
      entry
        ..status = DownloadStatus.queued
        ..error = null;
      _changed();
      _pump();
    } on DownloadException catch (error) {
      entry.error = error.message;
      _changed();
    }
  }

  Future<void> retry(String id) => resume(id);

  /// Stops the download and deletes partial data. The record stays so it can
  /// be restarted or removed.
  Future<void> cancel(String id) async {
    final entry = byId(id);
    if (entry == null) return;
    final wasMerging = entry.status == DownloadStatus.merging;
    final stopped = await _stop(entry, DownloadStatus.canceled);
    if (!stopped) return;
    await _deleteParts(entry);
    if (wasMerging) await _deleteManaged(entry.savedPath);
    entry.receivedBytes = 0;
    _changed();
  }

  Future<bool> _stop(DownloadEntry entry, DownloadStatus status) async {
    if (_running.contains(entry.id)) {
      final wasMerging = entry.status == DownloadStatus.merging;
      _stopRequested.add(entry.id);
      final subscription = _subscriptions.remove(entry.id);
      if (subscription != null) {
        try {
          await subscription.cancel().timeout(const Duration(seconds: 2));
        } on TimeoutException {
          debugPrint('Download stream cancellation is taking longer than expected.');
        }
      }
      entry.status = status;
      _changed();
      if (wasMerging) {
        // Bound the cancellation request too; the worker completion wait
        // below is the final gate before callers may touch its files.
        try {
          await FFmpegMergeService.cancelForOutput(entry.savedPath).timeout(const Duration(seconds: 3));
        } on TimeoutException {
          debugPrint('FFmpeg cancellation request timed out for ${entry.id}');
        }
      }
      try {
        await _finished[entry.id]?.future.timeout(const Duration(seconds: 12));
      } on TimeoutException {
        debugPrint('Download ${entry.id} is still stopping; leaving its files untouched.');
        return false;
      }
    }
    if (_disposed) return !_running.contains(entry.id);
    entry.status = status;
    _changed();
    return !_running.contains(entry.id);
  }

  // ------------------------------------------------------------- execution

  void _pump() {
    if (_disposed || _source == null || waitingForWifi) return;
    for (final entry in _items.reversed) {
      if (_running.length >= maxConcurrent) break;
      if (entry.status == DownloadStatus.queued && !_running.contains(entry.id)) {
        unawaited(_run(entry));
      }
    }
  }

  Future<void> _run(DownloadEntry entry) async {
    final source = _source!;
    _running.add(entry.id);
    _stopRequested.remove(entry.id);
    final finished = _finished[entry.id] = Completer<void>();
    entry
      ..status = DownloadStatus.downloading
      ..error = null;
    _changed();
    try {
      final option = entry.option;
      final parts = <({int tag, String path})>[
        if (option.needsMerge) ...[
          (tag: option.videoTag!, path: entry.videoPartPath),
          (tag: option.audioTag!, path: entry.audioPartPath),
        ] else
          (tag: (option.videoTag ?? option.audioTag)!, path: entry.singlePartPath),
      ];

      // Real sizes from a fresh manifest, so progress is accurate.
      final sizes = <int>[];
      for (final part in parts) {
        try {
          sizes.add(await source.sizeOf(entry.videoId, part.tag).timeout(downloadRequestTimeout));
        } on TimeoutException {
          throw const DownloadException(
            'Timed out while checking the download source. Check your connection and retry.',
          );
        }
      }
      final total = sizes.fold<int>(0, (a, b) => a + b);
      if (total > 0) entry.totalBytes = total;
      final freshOption = DownloadOption(
        kind: option.kind,
        label: option.label,
        container: option.container,
        videoTag: option.videoTag,
        audioTag: option.audioTag,
        sizeBytes: total,
        detail: option.detail,
        audioOutputBitrate: option.audioOutputBitrate,
        audioSourceBitrateKbps: option.audioSourceBitrateKbps,
      );

      if (total > 0) {
        var remainingInputBytes = 0;
        for (var i = 0; i < parts.length; i++) {
          var existingBytes = 0;
          final partFile = File(parts[i].path);
          if (await partFile.exists()) existingBytes = await partFile.length();
          // Older versions stored the separate audio part beside the final
          // output. Include it in the estimate before it is migrated below.
          if (parts[i].path == entry.audioPartPath && existingBytes == 0) {
            final legacyAudioPart = File(entry.legacyAudioPartPath);
            if (await legacyAudioPart.exists()) existingBytes = await legacyAudioPart.length();
          }
          final expectedBytes = sizes[i];
          if (expectedBytes > 0) {
            final reusableBytes = existingBytes <= expectedBytes ? existingBytes : 0;
            remainingInputBytes += expectedBytes - reusableBytes;
          }
        }
        final outputBytes = option.needsMerge ? total : estimateAudioOutputBytes(freshOption);
        final requiredBytes = remainingInputBytes + outputBytes + downloadSpaceReserve;
        await _ensureRequiredSpace(File(entry.savedPath).parent.path, requiredBytes);
      }

      var doneBefore = 0;
      for (var i = 0; i < parts.length; i++) {
        final partFile = File(parts[i].path);
        await partFile.parent.create(recursive: true);
        if (parts[i].path == entry.audioPartPath) {
          final legacyAudioPart = File(entry.legacyAudioPartPath);
          if (!await partFile.exists() && await legacyAudioPart.exists()) {
            await legacyAudioPart.rename(partFile.path);
          }
        }
        await _downloadPart(entry, parts[i].tag, parts[i].path, sizes[i], doneBefore);
        doneBefore += sizes[i];
      }

      if (option.transcodesAudio) {
        entry.status = DownloadStatus.merging;
        _changed();
        if (_stopRequested.contains(entry.id)) throw _Cancelled();
        final ok = await FFmpegMergeService().convertAudio(
          inputPath: entry.singlePartPath,
          outputPath: entry.savedPath,
          format: option.container,
          bitrate: option.audioOutputBitrate!,
          sourceBitrateKbps: option.audioSourceBitrateKbps,
        );
        if (_stopRequested.contains(entry.id)) throw _Cancelled();
        if (!ok) {
          throw DownloadException(
            'Could not convert audio to ${option.container.toUpperCase()}. '
            'The required encoder may be unavailable or the source stream may be invalid.',
          );
        }
        final sourcePart = File(entry.singlePartPath);
        if (await sourcePart.exists()) await sourcePart.delete();
        final output = File(entry.savedPath);
        final outputBytes = await output.length();
        entry
          ..totalBytes = outputBytes
          ..receivedBytes = outputBytes;
      } else if (option.needsMerge) {
        entry.status = DownloadStatus.merging;
        _changed();
        final ok = await _merge(entry.videoPartPath, entry.audioPartPath, entry.savedPath);
        if (_stopRequested.contains(entry.id)) throw _Cancelled();
        if (!ok) throw Exception('Could not combine video and audio.');
        await _deleteParts(entry);
      } else {
        final out = File(entry.savedPath);
        if (await out.exists()) await out.delete();
        await File(entry.singlePartPath).rename(entry.savedPath);
      }
      if (_stopRequested.contains(entry.id)) throw _Cancelled();
      if (entry.isShort && entry.isProtected) {
        await _moveShortToProtectedFolder(entry);
      }
      entry
        ..status = DownloadStatus.completed
        ..receivedBytes = entry.totalBytes;
      if (entry.isShort) {
        await _withShortsRotation(_trimShortsAfterCompletion);
      }
    } on _Cancelled {
      // Status was already set by pause()/cancel().
    } catch (error) {
      if (!_stopRequested.contains(entry.id)) {
        entry
          ..status = DownloadStatus.failed
          ..error = switch (error) {
            YoutubeServiceException(:final message) => message,
            DownloadException(:final message) => message,
            TimeoutException() =>
              'No download data arrived for ${(downloadIdleTimeout.inMilliseconds / 1000).ceil()} seconds. '
                  'Check your connection and retry.',
            _ => error.toString(),
          };
        debugPrint('Download ${entry.id} failed: $error');
      }
    } finally {
      _running.remove(entry.id);
      _stopRequested.remove(entry.id);
      _subscriptions.remove(entry.id);
      if (identical(_finished[entry.id], finished)) _finished.remove(entry.id);
      finished.complete();
      _changed();
      _pump();
    }
  }

  Future<void> _downloadPart(DownloadEntry entry, int tag, String path, int size, int doneBefore) async {
    final file = File(path);
    var have = await file.exists() ? await file.length() : 0;
    if (size > 0 && have > size) {
      await file.delete();
      have = 0;
    }
    entry.receivedBytes = doneBefore + have;
    if (size > 0 && have == size) return;
    if (_stopRequested.contains(entry.id)) throw _Cancelled();

    late final SourceStream stream;
    try {
      stream = await _source!.open(entry.videoId, tag, start: have).timeout(downloadRequestTimeout);
    } on TimeoutException {
      throw const DownloadException(
        'Timed out while connecting to the download source. Check your connection and retry.',
      );
    }
    final sink = file.openWrite(mode: FileMode.append);
    final completer = Completer<void>();
    final subscription = stream.bytes
        .timeout(downloadIdleTimeout)
        .listen(
          (chunk) {
            sink.add(chunk);
            have += chunk.length;
            entry.receivedBytes = doneBefore + have;
            _changed(persist: false, throttle: true);
          },
          onError: (Object error) {
            if (!completer.isCompleted) completer.completeError(error);
          },
          onDone: () {
            if (!completer.isCompleted) completer.complete();
          },
          cancelOnError: true,
        );
    _subscriptions[entry.id] = subscription;
    try {
      // cancel() on the subscription never calls onDone, so also watch for stop requests.
      while (!completer.isCompleted) {
        if (_stopRequested.contains(entry.id)) {
          unawaited(subscription.cancel());
          throw _Cancelled();
        }
        await Future.any([completer.future, Future<void>.delayed(const Duration(milliseconds: 200))]);
      }
      await completer.future;
    } finally {
      await sink.flush();
      await sink.close();
    }
    final expected = size > 0 ? size : stream.totalBytes;
    if (expected > 0 && have != expected) {
      throw Exception(
        have < expected
            ? 'Connection lost before the download finished.'
            : 'The server returned an invalid byte range. Retry the download.',
      );
    }
  }

  // ------------------------------------------------------------- selection

  void toggleSelection(String id) {
    if (byId(id) == null) return;
    if (!_selectedIds.add(id)) _selectedIds.remove(id);
    _notifyIfAlive();
  }

  void selectAll() {
    _selectedIds
      ..clear()
      ..addAll(_items.map((e) => e.id));
    _notifyIfAlive();
  }

  void clearSelection() {
    if (_selectedIds.isEmpty) return;
    _selectedIds.clear();
    _notifyIfAlive();
  }

  /// Removes selected records without deleting completed files.
  ///
  /// Active downloads are stopped and their partial files are cleaned before
  /// their records are removed. If a task cannot stop within the bounded wait,
  /// its record remains visible so a later retry cannot orphan a live writer.
  Future<void> removeSelected() async {
    var changed = false;
    for (final id in _selectedIds.toList()) {
      final entry = byId(id);
      if (entry != null) {
        if (entry.isActive || _running.contains(id)) {
          final stopped = await _stop(entry, DownloadStatus.canceled);
          if (!stopped) continue;
        }
        if (entry.status != DownloadStatus.completed) {
          await _deleteParts(entry);
          // A merge/transcode may have left a partial output at the final path.
          await _deleteManaged(entry.savedPath);
        }
        _items.removeWhere((item) => item.id == id);
      }
      _selectedIds.remove(id);
      changed = true;
    }
    if (changed) _changed();
  }

  /// Removes a record from the list. With [deleteFile], also deletes its file
  /// (only inside the managed downloads folder) and any partial data. The
  /// record is removed even when there is no file left to delete.
  Future<bool> remove(DownloadEntry item, {bool deleteFile = true}) async {
    if (item.isActive && !await _stop(item, DownloadStatus.canceled)) return false;
    var fileDeleted = false;
    // Partial stream files and incomplete FFmpeg output are never user-owned
    // completed files. Clean them even when the user chooses to keep files.
    await _deleteParts(item);
    final preserveCompletedFile = !deleteFile && item.status == DownloadStatus.completed;
    if (!preserveCompletedFile) {
      final deleted = await _deleteManaged(item.savedPath);
      if (deleteFile) fileDeleted = deleted;
    }
    _items.removeWhere((entry) => entry.id == item.id);
    _selectedIds.remove(item.id);
    _changed();
    return fileDeleted;
  }

  /// Called when a file was deleted outside this screen (e.g. from the
  /// Library), so the entry no longer claims to be a completed download.
  void markFileRemoved(String path) {
    var changed = false;
    for (final entry in _items) {
      if (entry.status == DownloadStatus.completed && entry.savedPath == path) {
        entry
          ..status = DownloadStatus.failed
          ..receivedBytes = 0
          ..totalBytes = entry.option.sizeBytes
          ..error = 'File was removed from the device.';
        changed = true;
      }
    }
    if (changed) _changed();
  }

  /// Back-compat: deletes the file and record. Returns false if the file is
  /// outside the managed folder (in which case nothing is removed).
  Future<bool> deleteFileFor(DownloadEntry item) async {
    final path = item.savedPath.trim();
    if (path.isEmpty) return false;
    final file = File(path);
    if (await file.exists() && !await _isManaged(file)) return false;
    await remove(item);
    return true;
  }

  Future<int> deleteSelectedFiles() async {
    final selected = _items.where((item) => _selectedIds.contains(item.id)).toList(growable: false);
    var removed = 0;
    for (final item in selected) {
      if (await deleteFileFor(item)) removed++;
    }
    _selectedIds.removeWhere((id) => byId(id) == null);
    _changed();
    return removed;
  }

  // Anything under the TubeArena folder (Downloads and the user's own Library
  // folders) is managed, so moved files can still be deleted from here.
  Future<bool> _isManaged(File file) async {
    try {
      final root = await (await _downloadsDirectoryResolver()).parent.resolveSymbolicLinks();
      final resolved = await file.resolveSymbolicLinks();
      return resolved.startsWith('$root${Platform.pathSeparator}');
    } catch (_) {
      return false;
    }
  }

  Future<bool> _deleteManaged(String path) async {
    try {
      final file = File(path);
      if (!await file.exists() || !await _isManaged(file)) return false;
      await file.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _deleteParts(DownloadEntry entry) async {
    for (final path in entry.partPaths) {
      await _deleteManaged(path);
    }
  }

  String _uniquePath(Directory dir, String base, String extension) {
    bool taken(String path) => File(path).existsSync() || _items.any((e) => e.savedPath == path);
    var candidate = '${dir.path}/$base$extension';
    var n = 2;
    while (taken(candidate)) {
      candidate = '${dir.path}/$base ($n)$extension';
      n++;
    }
    return candidate;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _networkSubscription?.cancel();
    for (final id in _running.toList()) {
      _stopRequested.add(id);
      final entry = byId(id);
      if (entry?.status == DownloadStatus.merging && entry != null) {
        unawaited(FFmpegMergeService.cancelForOutput(entry.savedPath));
      }
    }
    for (final subscription in _subscriptions.values.toList()) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    super.dispose();
  }
}

/// Makes a title safe as a file name while keeping non-Latin letters
/// (Bangla, Hindi, Arabic, emoji...). Only characters that Android or other
/// file systems reject are replaced.
String safeFileName(String title, {int maxLength = 80}) {
  var name = title
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F\x7F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), '');
  final runes = name.runes.toList();
  if (runes.length > maxLength) name = String.fromCharCodes(runes.take(maxLength)).trim();
  return name.isEmpty ? 'download' : name;
}
