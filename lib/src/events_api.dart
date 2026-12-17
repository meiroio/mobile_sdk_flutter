import 'dart:convert';
import 'dart:io' show HttpDate;

import 'package:http/http.dart' as http;

import 'event.dart';

/// HTTP client for the Meiro mobile event endpoint.
class MeiroEventsApi {
  /// Creates an event API client.
  MeiroEventsApi({required Uri endpoint, http.Client? client})
      : _client = client ?? http.Client(),
        _eventsUrl = _normalizeEndpoint(endpoint),
        _pushEventsUrl = _derivePipesPushEventsEndpoint(endpoint);

  final http.Client _client;
  final Uri _eventsUrl;
  final Uri? _pushEventsUrl;

  static final _mobilePushReportEventTypeIds = <String>{
    MeiroEventType.fcmTokenRegistered.id,
    MeiroEventType.fcmMessageReceived.id,
    MeiroEventType.fcmMessageClick.id,
  };

  /// Event endpoint URL.
  Uri get eventsUrl => _eventsUrl;

  /// Closes the HTTP client.
  void close() => _client.close();

  /// Sends an event object.
  Future<void> sendEvent(MeiroEvent event) {
    return sendPayload(event.toPayload());
  }

  /// Sends a serialized payload map.
  Future<void> sendPayload(Map<String, Object?> payload) async {
    final response = await _client
        .post(
          _resolveEndpoint(payload),
          headers: const {'content-type': 'application/json'},
          body: jsonEncode(payload),
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw MeiroApiException(
        'Request failed with status ${response.statusCode}',
        response.statusCode,
        response.body,
        response.headers['retry-after'],
      );
    }
  }

  Uri _resolveEndpoint(Map<String, Object?> payload) {
    final pushEventsUrl = _pushEventsUrl;
    if (pushEventsUrl != null &&
        _mobilePushReportEventTypeIds.contains(payload['event_type'])) {
      return pushEventsUrl;
    }
    return _eventsUrl;
  }

  static Uri _normalizeEndpoint(Uri endpoint) {
    final host = endpoint.host;
    final loopback = host == 'localhost' ||
        host == '::1' ||
        RegExp(r'^127\.(?:[0-9]{1,3}\.){2}[0-9]{1,3}$').hasMatch(host);
    if (host.isEmpty ||
        (endpoint.scheme != 'https' &&
            !(endpoint.scheme == 'http' && loopback))) {
      throw ArgumentError(
        'The endpoint must use HTTPS except for local loopback testing.',
      );
    }
    return endpoint.replace(
      pathSegments:
          endpoint.pathSegments.where((segment) => segment.isNotEmpty).toList(),
    );
  }

  static Uri? _derivePipesPushEventsEndpoint(Uri endpoint) {
    final pathSegments =
        endpoint.pathSegments.where((segment) => segment.isNotEmpty).toList();
    final collectIndex = pathSegments.lastIndexOf('collect');
    if (collectIndex < 0 || collectIndex != pathSegments.length - 2) {
      return null;
    }

    // ponytail: derive only standard Pipes URLs; add an override if custom
    // gateways need a different push-report route.
    return Uri.parse(endpoint.origin).replace(
      pathSegments: <String>[
        ...pathSegments.take(collectIndex),
        'api',
        'channels',
        'push',
        'events',
      ],
    );
  }
}

/// Error returned by the Meiro event endpoint.
class MeiroApiException implements Exception {
  /// Creates an API exception.
  const MeiroApiException(this.message, this.statusCode, this.body, [this.retryAfter]);

  /// Server retry deadline, expressed in seconds or as an HTTP date.
  final String? retryAfter;

  /// Earliest server-approved retry time.
  DateTime? retryDeadline(DateTime now) {
    final value = retryAfter?.trim();
    if (value == null) return null;
    final seconds = int.tryParse(value);
    if (seconds != null && seconds >= 0 && seconds <= 2147483647) {
      return now.add(Duration(seconds: seconds));
    }
    try {
      return HttpDate.parse(value);
    } on Exception {
      return null;
    }
  }

  /// Error message.
  final String message;

  /// HTTP status code.
  final int statusCode;

  /// Whether this failure may succeed on a later delivery attempt.
  bool get retryable =>
      statusCode == 408 || statusCode == 429 || statusCode >= 500;

  /// Response body.
  final String body;

  @override
  String toString() => 'MeiroApiException($statusCode): $message';
}
