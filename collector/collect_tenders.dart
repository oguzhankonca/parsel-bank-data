/// Public tender collector for İhale, Vakıflar, and Özelleştirme (ADR 0090).
///
/// ```
/// dart run tool/bank_collector/collect_tenders.dart \
///   --previous prev/tenders.json --out out
/// ```
///
/// Pure Dart (`dart:io` + `dart:convert`), zero Flutter imports. Live calls
/// only; unit tests import the pure parser, merge, and summary helpers.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'bank_snapshot.dart';
import 'bank_text.dart';

const int tenderSnapshotSchema = 1;

const String _chromeUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
    'AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/122.0.0.0 Safari/537.36';

const String _ilanOrigin = 'https://www.ilan.gov.tr';
const String _vgmOrigin = 'https://www.vgm.gov.tr';
const String _oibOrigin = 'https://www.oib.gov.tr';

/// One active or recently removed public tender row in `tenders.json`.
class TenderRecord {
  const TenderRecord({
    required this.channel,
    required this.id,
    required this.title,
    required this.city,
    this.district = '',
    this.auctionDay,
    required this.url,
    this.firstSeen = '',
    this.removedOn,
  });

  /// `auction`, `foundations`, or `privatization`.
  final String channel;
  final String id;
  final String title;
  final String city;
  final String district;

  /// `YYYY-MM-DD` in Istanbul calendar time, or `null` when unknown.
  final String? auctionDay;
  final String url;
  final String firstSeen;
  final String? removedOn;

  String get key => '$channel:$id';

  TenderRecord copyWith({
    String? auctionDay,
    String? url,
    String? firstSeen,
    String? removedOn,
    bool clearRemovedOn = false,
  }) {
    return TenderRecord(
      channel: channel,
      id: id,
      title: title,
      city: city,
      district: district,
      auctionDay: auctionDay ?? this.auctionDay,
      url: url ?? this.url,
      firstSeen: firstSeen ?? this.firstSeen,
      removedOn: clearRemovedOn ? null : (removedOn ?? this.removedOn),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'channel': channel,
    'id': id,
    'title': title,
    'city': city,
    if (district.isNotEmpty) 'district': district,
    if (auctionDay != null) 'auctionDay': auctionDay,
    'url': url,
    'firstSeen': firstSeen,
    if (removedOn != null) 'removedOn': removedOn,
  };

  static TenderRecord? fromJson(Object? raw) {
    if (raw is! Map) {
      return null;
    }
    final String channel = (raw['channel']?.toString() ?? '').trim();
    final String id = (raw['id']?.toString() ?? '').trim();
    final String title = (raw['title']?.toString() ?? '').trim();
    if (channel.isEmpty || id.isEmpty || title.isEmpty) {
      return null;
    }
    final String? auctionRaw = raw['auctionDay']?.toString().trim();
    final String? removedRaw = raw['removedOn']?.toString().trim();
    return TenderRecord(
      channel: channel,
      id: id,
      title: title,
      city: (raw['city']?.toString() ?? '').trim(),
      district: (raw['district']?.toString() ?? '').trim(),
      auctionDay: auctionRaw == null || auctionRaw.isEmpty ? null : auctionRaw,
      url: (raw['url']?.toString() ?? '').trim(),
      firstSeen: (raw['firstSeen']?.toString() ?? '').trim(),
      removedOn: removedRaw == null || removedRaw.isEmpty ? null : removedRaw,
    );
  }
}

class _HttpResponseData {
  const _HttpResponseData({
    required this.statusCode,
    required this.body,
    required this.setCookieHeader,
  });

  final int statusCode;
  final String body;
  final String setCookieHeader;
}

class _TenderHttpClient {
  _TenderHttpClient({
    this.pause = const Duration(milliseconds: 600),
  });

  static const Duration timeout = Duration(seconds: 20);
  final Duration pause;
  final HttpClient _client = HttpClient()..userAgent = _chromeUserAgent;
  DateTime _last = DateTime.fromMillisecondsSinceEpoch(0);
  int requests = 0;

  Future<_HttpResponseData> get(
    String url, {
    Map<String, String> headers = const <String, String>{},
  }) => _send('GET', url, headers: headers);

  Future<_HttpResponseData> post(
    String url, {
    Map<String, String> headers = const <String, String>{},
    String? body,
  }) => _send('POST', url, headers: headers, body: body);

  Future<_HttpResponseData> _send(
    String method,
    String url, {
    Map<String, String> headers = const <String, String>{},
    String? body,
  }) async {
    Object? lastError;
    for (int attempt = 0; attempt < 3; attempt++) {
      await _wait();
      try {
        final _HttpResponseData res = await _once(
          method,
          url,
          headers: headers,
          body: body,
        ).timeout(timeout);
        if (res.statusCode == 200) {
          return res;
        }
        lastError = HttpException('HTTP ${res.statusCode}', uri: Uri.parse(url));
      } on Object catch (error) {
        lastError = error;
      }
      if (attempt < 2) {
        await Future<void>.delayed(Duration(seconds: 2 * (attempt + 1)));
      }
    }
    throw HttpException('$method $url failed: $lastError');
  }

  Future<void> _wait() async {
    final Duration since = DateTime.now().difference(_last);
    if (since < pause) {
      await Future<void>.delayed(pause - since);
    }
    _last = DateTime.now();
    requests++;
  }

  Future<_HttpResponseData> _once(
    String method,
    String url, {
    required Map<String, String> headers,
    String? body,
  }) async {
    final HttpClientRequest request = await _client.openUrl(
      method,
      Uri.parse(url),
    );
    headers.forEach((String k, String v) {
      request.headers.set(k, v);
    });
    if (body != null) {
      final List<int> bytes = utf8.encode(body);
      request.headers.contentLength = bytes.length;
      request.add(bytes);
    }
    final HttpClientResponse response = await request.close();
    final String text = await response.transform(utf8.decoder).join();
    final List<String> setCookies =
        response.headers[HttpHeaders.setCookieHeader] ?? const <String>[];
    return _HttpResponseData(
      statusCode: response.statusCode,
      body: text,
      setCookieHeader: setCookies.join('; '),
    );
  }

  void close() => _client.close(force: true);
}

/// Filters out vehicle, equipment, personnel, and rental-only ihale rows,
/// matching `auctionNoticeIsListed` in `lib/models/sale_notice.dart`.
bool isListedAuctionTitle(String title) {
  final String text = foldText(title);
  const List<String> blocked = <String>[
    'otobüs',
    'otobus',
    'iş makine',
    'is makine',
    'personel',
    'tebligat',
  ];
  if (_containsWord(text, 'arac')) {
    return false;
  }
  for (final String word in blocked) {
    if (text.contains(foldText(word))) {
      return false;
    }
  }
  final bool rent = text.contains('kira');
  final bool sale = text.contains('satis') || text.contains('satil');
  if (rent && !sale) {
    return false;
  }
  return true;
}

bool _containsWord(String text, String word) {
  return RegExp(
    '(?<![a-z0-9])${RegExp.escape(word)}(?![a-z0-9])',
  ).hasMatch(text);
}

/// Parses `dd.MM.yyyy`, `dd/MM/yyyy`, or `YYYY-MM-DD` with strict calendar
/// validation, returning `'YYYY-MM-DD'` or `null`.
String? parseStrictTrDayKey(String? raw) {
  if (raw == null || raw.trim().isEmpty) {
    return null;
  }
  final String text = raw.trim();
  final RegExpMatch? isoMatch = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})',
  ).firstMatch(text);
  if (isoMatch != null) {
    final int? year = int.tryParse(isoMatch.group(1)!);
    final int? month = int.tryParse(isoMatch.group(2)!);
    final int? day = int.tryParse(isoMatch.group(3)!);
    return _validDayKey(year, month, day);
  }
  final RegExpMatch? trMatch = RegExp(
    r'(\d{1,2})\s*[./]\s*(\d{1,2})\s*[./]\s*(\d{4})',
  ).firstMatch(text);
  if (trMatch == null) {
    return null;
  }
  final int? day = int.tryParse(trMatch.group(1)!);
  final int? month = int.tryParse(trMatch.group(2)!);
  final int? year = int.tryParse(trMatch.group(3)!);
  return _validDayKey(year, month, day);
}

String? _validDayKey(int? year, int? month, int? day) {
  if (year == null ||
      month == null ||
      day == null ||
      month < 1 ||
      month > 12 ||
      day < 1 ||
      day > 31) {
    return null;
  }
  final DateTime candidate = DateTime(year, month, day);
  if (candidate.year != year ||
      candidate.month != month ||
      candidate.day != day) {
    return null;
  }
  return dayKey(candidate);
}

/// Extracts the auction day (`YYYY-MM-DD`) from `ilan.gov.tr` `adTypeFilters`.
///
/// Looks for an entry whose folded `key` contains both `ihale` and `tarih`,
/// preferring entries containing `acma` or `teklif`.
String? extractIlanAuctionDay(Object? raw) {
  if (raw is! List) {
    return null;
  }
  String? fallback;
  for (final Object? item in raw) {
    if (item is! Map) {
      continue;
    }
    final String key = foldText(item['key']?.toString() ?? '');
    if (!key.contains('ihale') || !key.contains('tarih')) {
      continue;
    }
    final String? day = parseStrictTrDayKey(item['value']?.toString());
    if (day == null) {
      continue;
    }
    if (key.contains('acma') || key.contains('teklif')) {
      return day;
    }
    fallback ??= day;
  }
  return fallback;
}

/// Parses a list of raw `ilan.gov.tr` `ads` objects into [TenderRecord]s.
List<TenderRecord> parseIlanAuctionAds(
  List<Object?> ads, {
  required String today,
}) {
  final List<TenderRecord> out = <TenderRecord>[];
  for (final Object? item in ads) {
    if (item is! Map) {
      continue;
    }
    final String id = (item['id']?.toString() ?? '').trim();
    final String title = _collapseSpace(
      decodeHtmlEntities(item['title']?.toString() ?? ''),
    );
    if (id.isEmpty || title.isEmpty || !isListedAuctionTitle(title)) {
      continue;
    }
    final String rawUrl = (item['urlStr'] ?? item['link'] ?? '').toString().trim();
    final String url = rawUrl.startsWith('http://') || rawUrl.startsWith('https://')
        ? rawUrl
        : rawUrl.startsWith('/')
        ? '$_ilanOrigin$rawUrl'
        : '$_ilanOrigin/ilan/$id';
    out.add(
      TenderRecord(
        channel: 'auction',
        id: id,
        title: title,
        city: (item['addressCityName']?.toString() ?? '').trim(),
        district: (item['addressCountyName']?.toString() ?? '').trim(),
        auctionDay: extractIlanAuctionDay(item['adTypeFilters']),
        url: url,
        firstSeen: today,
      ),
    );
  }
  return out;
}

/// Parses `vgm.gov.tr` `Items` JSON rows, keeping only real-estate sales/rentals.
List<TenderRecord> parseVgmItems(
  List<Object?> items, {
  required String today,
}) {
  final List<TenderRecord> out = <TenderRecord>[];
  for (final Object? item in items) {
    if (item is! Map) {
      continue;
    }
    final int? categoryId = item['FK_BidCategory_Id'] is num
        ? (item['FK_BidCategory_Id'] as num).toInt()
        : int.tryParse(item['FK_BidCategory_Id']?.toString() ?? '');
    final String categoryFolded = foldText(
      item['CategoryName']?.toString() ?? '',
    );
    final bool isRealEstate =
        categoryId == 1 ||
        categoryId == 2 ||
        categoryFolded.contains('satilik') ||
        categoryFolded.contains('kiralik');
    if (!isRealEstate) {
      continue;
    }

    final Object? sysText = item['SystemTextContent'];
    String title = '';
    String rawPath = '';
    if (sysText is Map) {
      final Object? ftTitle = sysText['FT_Title_List'];
      if (ftTitle is Map) {
        title = _collapseSpace(
          decodeHtmlEntities(ftTitle['TranslatedValue']?.toString() ?? ''),
        );
      }
      final Object? sysUrl = sysText['SystemUrl'];
      if (sysUrl is Map) {
        rawPath = (sysUrl['Url']?.toString() ?? '').trim();
      }
    }
    final String bidNo = (item['BidNo']?.toString() ?? '').trim();
    final String id = bidNo.isNotEmpty
        ? bidNo
        : (item['Id']?.toString() ?? '').trim();
    if (id.isEmpty || title.isEmpty) {
      continue;
    }

    final String cityAndState = (item['CityAndState']?.toString() ?? '').trim();
    final int slash = cityAndState.indexOf('/');
    final String rawCity = slash < 0
        ? cityAndState
        : cityAndState.substring(0, slash);
    final String city = rawCity
        .replaceAll(RegExp(r'\([^)]*\)'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final String rawDistrict = slash < 0
        ? ''
        : cityAndState.substring(slash + 1).trim();
    final int nextSlash = rawDistrict.indexOf('/');
    final String district = nextSlash < 0
        ? rawDistrict
        : rawDistrict.substring(0, nextSlash).trim();

    final String url =
        rawPath.startsWith('http://') || rawPath.startsWith('https://')
        ? rawPath
        : rawPath.isNotEmpty
        ? '$_vgmOrigin/${rawPath.startsWith('/') ? rawPath.substring(1) : rawPath}'
        : '$_vgmOrigin/ihaleler';

    out.add(
      TenderRecord(
        channel: 'foundations',
        id: id,
        title: title,
        city: city,
        district: district,
        auctionDay: parseStrictTrDayKey(item['BidDateString']?.toString()),
        url: url,
        firstSeen: today,
      ),
    );
  }
  return out;
}

/// Parses the `oib.gov.tr` rendered HTML table into [TenderRecord]s.
///
/// Uses a date-free stable ID (`oib-<foldedCity>-<ada>-<parsel>` or
/// `oib-<foldedCity>-<foldedSubjectSlice>`) so deadline extensions update the
/// existing row rather than flagging a duplicate new tender.
List<TenderRecord> parseOibPageHtml(String html, {required String today}) {
  final RegExp rowRegex = RegExp(
    r'<tr\b[^>]*>([\s\S]*?)</tr>',
    caseSensitive: false,
  );
  final RegExp cellRegex = RegExp(
    r'<td\b[^>]*>([\s\S]*?)</td>',
    caseSensitive: false,
  );
  final List<TenderRecord> out = <TenderRecord>[];
  for (final RegExpMatch rowMatch in rowRegex.allMatches(html)) {
    final String rowHtml = rowMatch.group(1) ?? '';
    final List<String> cells = <String>[
      for (final RegExpMatch cellMatch in cellRegex.allMatches(rowHtml))
        _stripHtml(cellMatch.group(1) ?? ''),
    ];
    if (cells.length < 2 || foldText(cells.first) == 'sehir') {
      continue;
    }
    final String city = cells[0].trim();
    final String subject = cells[1].trim();
    if (city.isEmpty || subject.isEmpty) {
      continue;
    }
    final ({String ada, String parsel})? lot = _oibAdaParsel(subject);
    final String district = _oibDistrict(subject);
    final String? auctionDay = cells.length > 4
        ? parseStrictTrDayKey(cells[4])
        : null;
    final String id = lot != null
        ? 'oib-${foldText(city)}-${lot.ada}-${lot.parsel}'
        : 'oib-${foldText(city)}-${_stableSlug(subject)}';
    final String detailUrl = _oibDetailUrl(rowHtml);
    out.add(
      TenderRecord(
        channel: 'privatization',
        id: id,
        title: subject,
        city: city,
        district: district,
        auctionDay: auctionDay,
        url: detailUrl,
        firstSeen: today,
      ),
    );
  }
  return out;
}

/// Applies Özelleştirme `Süre Uzatımı` posts (oldest first) onto [notices].
List<TenderRecord> applyOibExtensions({
  required List<TenderRecord> notices,
  required List<({String slug, String title, String html})> posts,
  required String today,
}) {
  final List<TenderRecord> result = List<TenderRecord>.of(notices);
  for (final ({String slug, String title, String html}) post
      in posts.reversed) {
    final String plainPost = _stripHtml(post.html);
    final RegExpMatch? deadlineMatch = _oibExtensionDeadline.firstMatch(
      plainPost,
    );
    if (deadlineMatch == null) {
      continue;
    }
    final String? deadlineDay = parseStrictTrDayKey(
      '${deadlineMatch.group(1)}.${deadlineMatch.group(2)}.${deadlineMatch.group(3)}',
    );
    if (deadlineDay == null) {
      continue;
    }
    final String url = '$_oibOrigin/duyuru/${post.slug}';
    for (final String itemHtml in _oibExtensionItems(post.html)) {
      final String plainItem = _stripHtml(itemHtml);
      final String itemCity = _oibPostCity(plainItem);
      for (final ({String ada, String parsel}) lot in _oibExtensionLots(
        plainItem,
      )) {
        final int idx = _matchOibRow(
          result,
          ada: lot.ada,
          parsel: lot.parsel,
          city: itemCity,
          plainItem: plainItem,
        );
        if (idx >= 0) {
          final String? existingDay = result[idx].auctionDay;
          if (existingDay == null || deadlineDay.compareTo(existingDay) > 0) {
            result[idx] = result[idx].copyWith(auctionDay: deadlineDay);
          }
          continue;
        }
        if (deadlineDay.compareTo(today) < 0) {
          continue;
        }
        result.add(
          TenderRecord(
            channel: 'privatization',
            id: 'oib-uzatma-${foldText(itemCity)}-${lot.ada}-${lot.parsel}',
            title: plainItem,
            city: itemCity,
            district: _oibDistrict(plainItem),
            auctionDay: deadlineDay,
            url: url,
            firstSeen: today,
          ),
        );
      }
    }
  }
  return result;
}

/// Merges [fetched] into [previous], preserving `firstSeen` and protecting
/// against transient outages in [failedChannels].
List<TenderRecord> mergeTenderRecords({
  required List<TenderRecord> previous,
  required List<TenderRecord> fetched,
  required Set<String> failedChannels,
  required String today,
}) {
  final Map<String, TenderRecord> before = <String, TenderRecord>{
    for (final TenderRecord row in previous) row.key: row,
  };
  final Map<String, TenderRecord> out = <String, TenderRecord>{};

  for (final TenderRecord row in fetched) {
    final TenderRecord? old = before[row.key];
    out[row.key] = row.copyWith(
      firstSeen: old != null && old.firstSeen.isNotEmpty
          ? old.firstSeen
          : today,
      clearRemovedOn: true,
    );
  }

  final DateTime todayDate = DateTime.parse(today);
  for (final TenderRecord old in previous) {
    if (out.containsKey(old.key)) {
      continue;
    }
    if (failedChannels.contains(old.channel)) {
      out[old.key] = old;
      continue;
    }
    final String removed = old.removedOn ?? today;
    final int age = todayDate.difference(DateTime.parse(removed)).inDays;
    if (age <= removedKeepDays) {
      out[old.key] = old.copyWith(removedOn: removed);
    }
  }

  return out.values.toList();
}

/// Computes `totalActive`, `newSincePrevious`, and `upcoming3Days` counts.
///
/// If [previous] has no active rows (cold start), `newSincePrevious` is all 0
/// so initial deployment never floods devices with hundreds of alerts.
Map<String, Object?> computeTenderSummary({
  required List<TenderRecord> previous,
  required List<TenderRecord> current,
  required String today,
}) {
  final Set<String> prevActiveKeys = <String>{
    for (final TenderRecord r in previous)
      if (r.removedOn == null) r.key,
  };
  final bool hasPreviousBaseline = prevActiveKeys.isNotEmpty;
  final DateTime todayDate = DateTime.parse(today);

  int totalActive = 0;
  int newAuction = 0;
  int newFoundations = 0;
  int newPrivatization = 0;
  int upAuction = 0;
  int upFoundations = 0;
  int upPrivatization = 0;

  for (final TenderRecord r in current) {
    if (r.removedOn != null) {
      continue;
    }
    totalActive++;
    if (hasPreviousBaseline && !prevActiveKeys.contains(r.key)) {
      switch (r.channel) {
        case 'auction':
          newAuction++;
        case 'foundations':
          newFoundations++;
        case 'privatization':
          newPrivatization++;
      }
    }
    final String? dayStr = r.auctionDay;
    if (dayStr != null) {
      final DateTime? auctionDate = DateTime.tryParse(dayStr);
      if (auctionDate != null) {
        final int delta = auctionDate.difference(todayDate).inDays;
        if (delta >= 0 && delta <= 3) {
          switch (r.channel) {
            case 'auction':
              upAuction++;
            case 'foundations':
              upFoundations++;
            case 'privatization':
              upPrivatization++;
          }
        }
      }
    }
  }

  return <String, Object?>{
    'totalActive': totalActive,
    'newSincePrevious': <String, int>{
      'auction': newAuction,
      'foundations': newFoundations,
      'privatization': newPrivatization,
      'total': newAuction + newFoundations + newPrivatization,
    },
    'upcoming3Days': <String, int>{
      'auction': upAuction,
      'foundations': upFoundations,
      'privatization': upPrivatization,
      'total': upAuction + upFoundations + upPrivatization,
    },
  };
}

Future<List<TenderRecord>> _fetchIlanAuctions(
  _TenderHttpClient client,
  String today,
) async {
  const int pageSize = 50;
  const int maxPages = 15;
  final Map<String, String> headers = <String, String>{
    'Accept': 'application/json, text/plain, */*',
    'Content-Type': 'application/json; charset=utf-8',
    'X-Request-Origin': 'IGT-UI',
    'X-Requested-With': 'XMLHttpRequest',
    'Origin': _ilanOrigin,
    'Referer': '$_ilanOrigin/',
  };
  final List<TenderRecord> out = <TenderRecord>[];
  int total = 1;
  for (int page = 0; page < maxPages; page++) {
    final int skip = page * pageSize;
    if (page > 0 && skip >= total) {
      break;
    }
    final String payload = jsonEncode(<String, Object>{
      'keys': <String, Object>{
        'ats': <int>[3],
        'q': <String>['taşınmaz'],
      },
      'sorting': 'publish_time desc',
      'skipCount': skip,
      'maxResultCount': pageSize,
    });
    final _HttpResponseData res = await client.post(
      '$_ilanOrigin/api/api/services/app/Ad/AdsByFilter',
      headers: headers,
      body: payload,
    );
    final Object? decoded = jsonDecode(res.body);
    if (decoded is! Map || decoded['success'] != true) {
      throw const FormatException('Unexpected ilan.gov.tr payload');
    }
    final Object? result = decoded['result'];
    if (result is! Map) {
      throw const FormatException('Missing result in ilan.gov.tr payload');
    }
    final Object? numFound = result['numFound'];
    if (numFound is num) {
      total = numFound.toInt();
    }
    final Object? ads = result['ads'];
    if (ads is! List || ads.isEmpty) {
      break;
    }
    out.addAll(parseIlanAuctionAds(ads.cast<Object?>(), today: today));
  }
  return out;
}

Future<List<TenderRecord>> _fetchVgmTenders(
  _TenderHttpClient client,
  String today,
) async {
  final Map<String, String> getHeaders = <String, String>{
    'Accept': 'text/html,application/xhtml+xml',
    'Origin': _vgmOrigin,
    'Referer': '$_vgmOrigin/ihaleler',
  };
  final _HttpResponseData pageRes = await client.get(
    '$_vgmOrigin/ihaleler',
    headers: getHeaders,
  );
  final RegExpMatch? tokenMatch =
      RegExp(
        r'<input\b[^>]*name="__RequestVerificationToken"[^>]*value="([^"]+)"',
        caseSensitive: false,
      ).firstMatch(pageRes.body) ??
      RegExp(
        r'<input\b[^>]*value="([^"]+)"[^>]*name="__RequestVerificationToken"',
        caseSensitive: false,
      ).firstMatch(pageRes.body);
  final String? token = tokenMatch?.group(1)?.trim();
  final RegExpMatch? cookieMatch = RegExp(
    r'__RequestVerificationToken=([^;,\s]+)',
  ).firstMatch(pageRes.setCookieHeader);
  final String? cookieVal = cookieMatch?.group(1);
  if (token == null || token.isEmpty || cookieVal == null || cookieVal.isEmpty) {
    throw const FormatException('Missing VGM antiforgery token/cookie');
  }

  final Map<String, String> postHeaders = <String, String>{
    ...getHeaders,
    'Accept': 'application/json, text/javascript, */*; q=0.01',
    'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
    'X-Requested-With': 'XMLHttpRequest',
    'Cookie': '__RequestVerificationToken=$cookieVal',
  };
  const int pageSize = 50;
  const int maxPages = 10;
  final List<TenderRecord> out = <TenderRecord>[];
  int totalCount = 1;
  for (int page = 1; page <= maxPages; page++) {
    final String form = <String, String>{
      '__RequestVerificationToken': token,
      'MaxResultCount': '$pageSize',
      'Page': '$page',
    }.entries
        .map(
          (MapEntry<String, String> e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    final _HttpResponseData res = await client.post(
      '$_vgmOrigin/Bid/BidFilterSearch?lang=tr',
      headers: postHeaders,
      body: form,
    );
    final Object? decoded = jsonDecode(res.body);
    if (decoded is! Map) {
      throw const FormatException('Unexpected VGM JSON');
    }
    final Object? totalRaw = decoded['TotalCount'];
    if (totalRaw is num) {
      totalCount = totalRaw.toInt();
    }
    final Object? items = decoded['Items'];
    if (items is! List || items.isEmpty) {
      break;
    }
    out.addAll(parseVgmItems(items.cast<Object?>(), today: today));
    if (page * pageSize >= totalCount) {
      break;
    }
  }
  return out;
}

Future<List<TenderRecord>> _fetchOibTenders(
  _TenderHttpClient client,
  String today,
) async {
  final Map<String, String> headers = <String, String>{
    'Accept': 'application/json',
    'Referer': '$_oibOrigin/guncel-tasinmaz-ilanlari',
  };
  final _HttpResponseData pageRes = await client.get(
    '$_oibOrigin/portal/v2/pages?slug=guncel-tasinmaz-ilanlari',
    headers: headers,
  );
  final Object? decoded = jsonDecode(pageRes.body);
  if (decoded is! List) {
    throw const FormatException('Unexpected OIB pages JSON');
  }
  if (decoded.isEmpty) {
    return const <TenderRecord>[];
  }
  final Object? first = decoded.first;
  if (first is! Map) {
    throw const FormatException('Unexpected OIB page object');
  }
  final Object? content = first['content'];
  final String? rendered = content is Map ? content['rendered']?.toString() : null;
  if (rendered == null) {
    throw const FormatException('Missing OIB content.rendered');
  }
  final List<TenderRecord> base = parseOibPageHtml(rendered, today: today);

  try {
    final String search = Uri.encodeQueryComponent('Süre Uzatımı');
    final _HttpResponseData extRes = await client.get(
      '$_oibOrigin/portal/v2/posts?category_name=ihale-ilanlari&search=$search&per_page=20',
      headers: headers,
    );
    final Object? extDecoded = jsonDecode(extRes.body);
    if (extDecoded is List) {
      final List<({String slug, String title, String html})> posts =
          <({String slug, String title, String html})>[];
      for (final Object? post in extDecoded) {
        if (post is! Map) {
          continue;
        }
        final String slug = (post['slug']?.toString() ?? '').trim();
        final Object? titleObj = post['title'];
        final String title = titleObj is Map
            ? _stripHtml(titleObj['rendered']?.toString() ?? '')
            : '';
        final Object? contentObj = post['content'];
        final String html = contentObj is Map
            ? (contentObj['rendered']?.toString() ?? '')
            : '';
        if (slug.isNotEmpty && html.isNotEmpty) {
          posts.add((slug: slug, title: title, html: html));
        }
      }
      return applyOibExtensions(notices: base, posts: posts, today: today);
    }
  } on Object catch (error) {
    stderr.writeln('oib extensions skipped: $error');
  }
  return base;
}

Future<void> main(List<String> args) async {
  final Map<String, String> options = _parseOptions(args);
  final String outDir = options['out'] ?? 'out';
  final int pauseMs = int.tryParse(options['pause-ms'] ?? '') ?? 600;
  final _TenderHttpClient client = _TenderHttpClient(
    pause: Duration(milliseconds: pauseMs),
  );

  // Turkey has no DST; run day is the Istanbul calendar day (UTC+3).
  final DateTime nowUtc = DateTime.now().toUtc();
  final String today = dayKey(nowUtc.add(const Duration(hours: 3)));

  final List<TenderRecord> previous = _readPrevious(options['previous']);
  stdout.writeln('previous tenders: ${previous.length} rows, day $today');

  final List<SourceStatus> sources = <SourceStatus>[];
  final Set<String> failed = <String>{};
  final List<TenderRecord> fetched = <TenderRecord>[];

  Future<void> runSource(
    String channel,
    String label,
    Future<List<TenderRecord>> Function() fn,
  ) async {
    try {
      final List<TenderRecord> rows = await fn();
      fetched.addAll(rows);
      sources.add(
        SourceStatus(id: channel, name: label, ok: true, count: rows.length),
      );
      stdout.writeln('$channel: ${rows.length} rows');
    } on Object catch (error) {
      failed.add(channel);
      sources.add(
        SourceStatus(
          id: channel,
          name: label,
          ok: false,
          count: 0,
          error: '$error',
        ),
      );
      stderr.writeln('$channel failed: $error');
    }
  }

  await runSource(
    'auction',
    'İhale (ilan.gov.tr)',
    () => _fetchIlanAuctions(client, today),
  );
  await runSource(
    'foundations',
    'Vakıflar (VGM)',
    () => _fetchVgmTenders(client, today),
  );
  await runSource(
    'privatization',
    'Özelleştirme (ÖİB)',
    () => _fetchOibTenders(client, today),
  );

  final List<TenderRecord> merged = mergeTenderRecords(
    previous: previous,
    fetched: fetched,
    failedChannels: failed,
    today: today,
  );
  final Map<String, Object?> summary = computeTenderSummary(
    previous: previous,
    current: merged,
    today: today,
  );

  final Directory dir = Directory(outDir)..createSync(recursive: true);
  final File outFile = File('${dir.path}${Platform.pathSeparator}tenders.json');
  outFile.writeAsStringSync(
    jsonEncode(<String, Object?>{
      'schema': tenderSnapshotSchema,
      'generatedAt': nowUtc.toIso8601String(),
      'day': today,
      'sources': sources.map((SourceStatus s) => s.toJson()).toList(),
      'summary': summary,
      'tenders': merged.map((TenderRecord r) => r.toJson()).toList(),
    }),
  );

  stdout.writeln(
    'wrote ${outFile.path}: ${merged.length} rows, '
    'summary=${jsonEncode(summary)}, ${client.requests} requests',
  );
  client.close();
  if (failed.length == sources.length) {
    exitCode = 1;
  }
}

List<TenderRecord> _readPrevious(String? path) {
  if (path == null || path.trim().isEmpty) {
    return const <TenderRecord>[];
  }
  final File file = File(path);
  if (!file.existsSync()) {
    stdout.writeln('no previous tenders at $path');
    return const <TenderRecord>[];
  }
  try {
    final Object? decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map || decoded['schema'] != tenderSnapshotSchema) {
      return const <TenderRecord>[];
    }
    final Object? list = decoded['tenders'];
    if (list is! List) {
      return const <TenderRecord>[];
    }
    return <TenderRecord>[
      for (final Object? item in list) ?TenderRecord.fromJson(item),
    ];
  } on FormatException catch (error) {
    stderr.writeln('previous tenders unreadable: $error');
    return const <TenderRecord>[];
  }
}

Map<String, String> _parseOptions(List<String> args) {
  final Map<String, String> out = <String, String>{};
  for (int i = 0; i + 1 < args.length; i++) {
    if (args[i].startsWith('--')) {
      out[args[i].substring(2)] = args[i + 1];
      i++;
    }
  }
  return out;
}

String _stripHtml(String html) {
  final String noTags = html
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<[^>]+>'), ' ');
  return _collapseSpace(decodeHtmlEntities(noTags));
}

String _collapseSpace(String value) =>
    value.replaceAll(RegExp(r'\s+'), ' ').trim();

({String ada, String parsel})? _oibAdaParsel(String subject) {
  final RegExpMatch? m =
      RegExp(
        r'(\d{1,10})\s+ada[,\s]+(\d{1,10})\s+parsel',
        caseSensitive: false,
      ).firstMatch(subject) ??
      RegExp(
        r'(\d{1,10})\s*/\s*(\d{1,10})\s*(?:ada|parsel)',
        caseSensitive: false,
      ).firstMatch(subject);
  if (m == null) {
    return null;
  }
  final String ada = m.group(1) ?? '';
  final String parsel = m.group(2) ?? '';
  if (ada.isEmpty || parsel.isEmpty || parsel == '0') {
    return null;
  }
  return (ada: ada, parsel: parsel);
}

String _oibDistrict(String subject) {
  final RegExpMatch? ada = RegExp(
    r'\s+\d+\s+ada\b',
    caseSensitive: false,
  ).firstMatch(subject);
  final String prefix = ada == null ? subject : subject.substring(0, ada.start);
  final List<String> parts = prefix
      .split('/')
      .map((String p) => p.trim())
      .where((String p) => p.isNotEmpty)
      .toList();
  return parts.length >= 2 ? parts[1] : '';
}

String _stableSlug(String subject) {
  final String folded = foldText(subject)
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  return folded.length > 48 ? folded.substring(0, 48) : folded;
}

String _oibDetailUrl(String rowHtml) {
  for (final RegExpMatch m in RegExp(
    r'href="([^"]+)"',
    caseSensitive: false,
  ).allMatches(rowHtml)) {
    final String u = decodeHtmlEntities(m.group(1) ?? '').trim();
    if (u.contains('/duyuru/')) {
      if (u.startsWith('http://') || u.startsWith('https://')) {
        return u;
      }
      return '$_oibOrigin${u.startsWith('/') ? u : '/$u'}';
    }
  }
  return '$_oibOrigin/guncel-tasinmaz-ilanlari';
}

final RegExp _oibExtensionDeadline = RegExp(
  r'son teklif verme tarih(?:i|leri)[\s\S]{0,80}?(\d{1,2})\s*[./]\s*(\d{1,2})\s*[./]\s*(\d{4})',
  caseSensitive: false,
);

final RegExp _oibExtensionLot = RegExp(
  r'(\d{1,10})\s+ada\s*,?\s+((?:\d{1,10}\s*(?:,|ve)\s+)*\d{1,10})(?=\s+parsel|\s+ve\s+\d{1,10}\s+ada)',
  caseSensitive: false,
);

List<String> _oibExtensionItems(String html) {
  final List<String> items = <String>[
    for (final RegExpMatch m in RegExp(
      r'<li\b[^>]*>([\s\S]*?)</li>',
      caseSensitive: false,
    ).allMatches(html))
      m.group(1) ?? '',
  ].where((String item) => item.toLowerCase().contains('ada')).toList();
  return items.isNotEmpty ? items : <String>[html];
}

List<({String ada, String parsel})> _oibExtensionLots(String plain) {
  final List<({String ada, String parsel})> lots =
      <({String ada, String parsel})>[];
  for (final RegExpMatch match in _oibExtensionLot.allMatches(plain)) {
    final String ada = match.group(1) ?? '';
    for (final RegExpMatch numMatch in RegExp(
      r'\d{1,10}',
    ).allMatches(match.group(2) ?? '')) {
      final String parsel = numMatch.group(0) ?? '';
      if (parsel != '0') {
        lots.add((ada: ada, parsel: parsel));
      }
    }
  }
  return lots;
}

String _oibPostCity(String plainItem) {
  final int slash = plainItem.indexOf('/');
  if (slash <= 0) {
    return '';
  }
  final String candidate = plainItem.substring(0, slash).trim();
  return candidate.length <= 25 ? candidate : '';
}

int _matchOibRow(
  List<TenderRecord> notices, {
  required String ada,
  required String parsel,
  required String city,
  required String plainItem,
}) {
  final String foldedCity = foldText(city);
  final String foldedLine = foldText(plainItem);
  final List<int> hits = <int>[];
  for (int i = 0; i < notices.length; i++) {
    final TenderRecord n = notices[i];
    final ({String ada, String parsel})? lot = _oibAdaParsel(n.title);
    if (lot == null || lot.ada != ada || lot.parsel != parsel) {
      continue;
    }
    if (foldedCity.isNotEmpty && foldText(n.city) != foldedCity) {
      continue;
    }
    hits.add(i);
    if (foldText(n.title) == foldedLine) {
      return i;
    }
  }
  if (hits.length == 1 && !notices[hits.single].id.startsWith('oib-uzatma-')) {
    return hits.single;
  }
  return -1;
}
