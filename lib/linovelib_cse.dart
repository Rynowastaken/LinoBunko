import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class LinovelibCseEntry {
  const LinovelibCseEntry({
    required this.url,
    required this.title,
    this.snippet = '',
  });

  final String url;
  final String title;
  final String snippet;
}

class LinovelibCseResponse {
  const LinovelibCseResponse({
    required this.status,
    this.items = const [],
    this.totalPages = 0,
    this.hasMore = false,
    this.challengeUrl,
  });

  final String status;
  final List<LinovelibCseEntry> items;
  final int totalPages;
  final bool hasMore;
  final String? challengeUrl;

  bool get isOk => status == 'ok';
  bool get isChallenge => status == 'challenge';
}

/// Bridge to the native WebView runner for Linovelib's official Google CSE.
abstract final class LinovelibCse {
  static const _channel = MethodChannel('org.mewx.wenku8/linovelib_cse');
  static const cx = '649de34f5e63448cb';

  static bool get supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.linux);

  static Uri uri(String query, {int page = 1}) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      return Uri(
        scheme: 'https',
        host: 'cse.google.com',
        path: '/cse',
        queryParameters: const {'cx': cx},
        fragment: 'gsc.tab=0',
      );
    }
    final encoded = Uri.encodeComponent(trimmed);
    final fragment = page > 1
        ? 'gsc.tab=0&gsc.q=$encoded&gsc.page=$page'
        : 'gsc.tab=0&gsc.q=$encoded';
    return Uri(
      scheme: 'https',
      host: 'cse.google.com',
      path: '/cse',
      queryParameters: {'cx': cx, 'q': trimmed},
      fragment: fragment,
    );
  }

  static Future<LinovelibCseResponse> fetch(
    String query, {
    int page = 1,
  }) async {
    if (!supported) {
      return const LinovelibCseResponse(status: 'unsupported');
    }
    final Map<Object?, Object?>? raw;
    try {
      raw = await _channel.invokeMapMethod<Object?, Object?>('fetch', {
        'query': query,
        'page': page,
      });
    } on MissingPluginException {
      return const LinovelibCseResponse(status: 'unsupported');
    }
    if (raw == null) {
      return const LinovelibCseResponse(status: 'error');
    }
    final status = raw['status'] is String ? raw['status'] as String : 'error';
    final rawItems = raw['items'] is List ? raw['items'] as List : const [];
    final items = <LinovelibCseEntry>[
      for (final item in rawItems)
        if (item is Map)
          LinovelibCseEntry(
            url: item['url'] is String ? item['url'] as String : '',
            title: item['title'] is String ? item['title'] as String : '',
            snippet: item['snippet'] is String ? item['snippet'] as String : '',
          ),
    ];
    return LinovelibCseResponse(
      status: status,
      items: List.unmodifiable(items),
      totalPages: raw['totalPages'] is int ? raw['totalPages'] as int : 0,
      hasMore: raw['hasMore'] == true,
      challengeUrl: raw['url'] is String ? raw['url'] as String : null,
    );
  }

  static Future<int?> openInteractive(String query) async {
    if (!supported) return null;
    try {
      return await _channel.invokeMethod<int>('openInteractive', {
        'query': query,
      });
    } on MissingPluginException {
      return null;
    }
  }
}
