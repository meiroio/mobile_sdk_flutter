import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:meiro_sdk/src/event.dart';
import 'package:meiro_sdk/src/events_api.dart';
import 'package:test/test.dart';

void main() {
  test('server retry dates, seconds and malformed values', () {
    final now = DateTime.utc(2026);
    DateTime? deadline(String header) =>
        MeiroApiException('retry', 503, '', header).retryDeadline(now);
    expect(deadline('30'), now.add(const Duration(seconds: 30)));
    expect(deadline('Thu, 01 Jan 2026 00:01:00 GMT'), now.add(const Duration(minutes: 1)));
    expect(deadline('invalid'), isNull);
  });

  test('only transient native delivery statuses retry', () {
    for (final status in [408, 429, 500, 502, 503, 504]) {
      expect(MeiroApiException('retry', status, '').retryable, isTrue);
    }
    for (final status in [400, 401, 403, 404, 501, 505]) {
      expect(MeiroApiException('reject', status, '').retryable, isFalse);
    }
  });

  group('MeiroEventsApi', () {
    test('allows HTTPS and local HTTP endpoints only', () {
      for (final host in ['localhost', '127.0.0.2', '[::1]']) {
        final api = MeiroEventsApi(
          endpoint: Uri.parse('http://$host/collect/test'),
        );
        api.close();
      }
      expect(
        () => MeiroEventsApi(
          endpoint: Uri.parse('http://example.com/collect/test'),
        ),
        throwsArgumentError,
      );
    });

    test('derives the Pipes push endpoint from the collection URL', () async {
      final requestedUrls = <Uri>[];
      final api = MeiroEventsApi(
        endpoint: Uri.parse('https://pipes.example.com/collect/mobile-app'),
        client: MockClient((request) async {
          requestedUrls.add(request.url);
          return http.Response('{}', 200);
        }),
      );

      await api.sendPayload({'event_type': MeiroEventType.screenView.id});
      await api.sendPayload({
        'event_type': MeiroEventType.fcmTokenRegistered.id,
      });

      expect(requestedUrls, [
        Uri.parse('https://pipes.example.com/collect/mobile-app'),
        Uri.parse('https://pipes.example.com/api/channels/push/events'),
      ]);
    });

    test('keeps legacy push routing for non-Pipes endpoints', () async {
      late Uri requestedUrl;
      final api = MeiroEventsApi(
        endpoint: Uri.parse('https://events.example.com/meiro_mobile'),
        client: MockClient((request) async {
          requestedUrl = request.url;
          return http.Response('{}', 200);
        }),
      );

      await api.sendPayload({'event_type': MeiroEventType.fcmMessageClick.id});

      expect(
        requestedUrl,
        Uri.parse('https://events.example.com/meiro_mobile'),
      );
    });
  });
}
