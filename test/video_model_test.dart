import 'package:flutter_test/flutter_test.dart';
import 'package:tube_arena/models/video_model.dart';
import 'package:tube_arena/services/youtube_extraction_service.dart';

void main() {
  test('VideoModel JSON round-trip preserves stable channel ID', () {
    const video = VideoModel(
      id: 'video-1',
      title: 'Example upload',
      channelName: 'Example Creator',
      youtubeId: 'abcdefghijk',
      channelId: 'UC1234567890',
    );

    final restored = VideoModel.fromJson(video.toJson());
    expect(restored.youtubeId, 'abcdefghijk');
    expect(restored.channelId, 'UC1234567890');
    expect(restored.channelName, 'Example Creator');
  });

  youtubeUrlValidationTests();

  test('old serialized videos without channel ID remain readable', () {
    final restored = VideoModel.fromJson({
      'id': 'old-video',
      'title': 'Older saved video',
      'channelName': 'Creator',
      'youtubeId': 'abcdefghijk',
    });
    expect(restored.channelId, isNull);
  });
}


void youtubeUrlValidationTests() {
  group('YouTube URL validation', () {
    test('accepts exact official YouTube hosts and valid 11-character IDs', () {
      expect(YoutubeExtractionService.extractVideoId('https://youtu.be/abcdefghijk'), 'abcdefghijk');
      expect(YoutubeExtractionService.extractVideoId('https://www.youtu.be/abcdefghijk'), 'abcdefghijk');
      expect(YoutubeExtractionService.extractVideoId('https://www.youtube.com/watch?v=abcdefghijk'), 'abcdefghijk');
    });

    test('rejects deceptive suffix hosts and malformed video IDs', () {
      expect(YoutubeExtractionService.extractVideoId('https://evil-youtu.be/abcdefghijk'), isNull);
      expect(YoutubeExtractionService.extractVideoId('https://youtu.be.evil.example/abcdefghijk'), isNull);
      expect(YoutubeExtractionService.extractVideoId('https://youtube.com.evil.example/watch?v=abcdefghijk'), isNull);
      expect(YoutubeExtractionService.extractVideoId('https://youtu.be/short'), isNull);
    });
  });
}
