import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../models/client_models.dart';
import '../models/portal.dart';

const _portalApiPrefix = '/api/v1/portal';
const _portalConfigQuery =
    'config?format=windows-tun&protocols=tuic,vless,hysteria2';
const _portalMaxConfigBytes = 2 * 1024 * 1024;
const _portalMaxJsonBytes = 256 * 1024;
const _portalRenewWindowSecs = 7 * 86400;

const _accountBlockValues = <String>{
  'quota',
  'expired',
  'disabled',
  'retiring',
  'retired',
};

const _nodeIssueValues = <String>{
  'node_pending',
  'node_stale',
  'node_failed',
  'rollback_failed',
};

/// Persisted SBM portal session stored in the app's private sandbox.
class MobilePortalSession {
  const MobilePortalSession({
    required this.origin,
    required this.userName,
    required this.accessToken,
    required this.expiresTs,
    this.accountBlock,
    this.server,
    this.routing,
  });

  final String origin;
  final String userName;
  final String accessToken;
  final int expiresTs;
  final String? accountBlock;
  final String? server;
  final String? routing;

  bool get valid {
    final nowSecs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return accessToken.isNotEmpty && expiresTs > nowSecs;
  }

  String? get blockMessage => switch (accountBlock) {
    'quota' => '本期流量已用完，请恢复额度后再连接',
    'expired' => '账号已到期，请续费后再连接',
    'disabled' || 'retiring' || 'retired' => '账号已停用或正在注销，请联系管理员',
    _ => null,
  };

  MobilePortalSession copyWith({
    String? origin,
    String? userName,
    String? accessToken,
    int? expiresTs,
    Object? accountBlock = _keep,
    Object? server = _keep,
    Object? routing = _keep,
  }) => MobilePortalSession(
    origin: origin ?? this.origin,
    userName: userName ?? this.userName,
    accessToken: accessToken ?? this.accessToken,
    expiresTs: expiresTs ?? this.expiresTs,
    accountBlock: identical(accountBlock, _keep)
        ? this.accountBlock
        : accountBlock as String?,
    server: identical(server, _keep) ? this.server : server as String?,
    routing: identical(routing, _keep) ? this.routing : routing as String?,
  );

  Map<String, dynamic> toJson() => {
    'origin': origin,
    'user_name': userName,
    'access_token': accessToken,
    'expires_ts': expiresTs,
    'account_block': accountBlock,
    'server': server,
    'routing': routing,
  };

  factory MobilePortalSession.fromJson(Map<String, dynamic> j) =>
      MobilePortalSession(
        origin: (j['origin'] as String?) ?? '',
        userName: (j['user_name'] as String?) ?? '',
        accessToken: (j['access_token'] as String?) ?? '',
        expiresTs: (j['expires_ts'] as num?)?.toInt() ?? 0,
        accountBlock: j['account_block'] as String?,
        server: j['server'] as String?,
        routing: j['routing'] as String?,
      );
}

const _keep = Object();

class PortalNodeCatalogEntry {
  const PortalNodeCatalogEntry({
    required this.profileId,
    required this.displayName,
  });

  final String profileId;
  final String displayName;

  Map<String, dynamic> toJson() => {
    'profile_id': profileId,
    'display_name': displayName,
  };

  factory PortalNodeCatalogEntry.fromJson(Map<String, dynamic> j) =>
      PortalNodeCatalogEntry(
        profileId: (j['profile_id'] as String?) ?? '',
        displayName: (j['display_name'] as String?) ?? '',
      );
}

class PortalOverviewResult {
  const PortalOverviewResult({
    required this.overview,
    required this.availableServers,
    required this.accountBlock,
    required this.confirmedRestored,
  });

  final PortalOverview overview;
  final Map<String, String> availableServers;
  final String? accountBlock;
  final bool confirmedRestored;

  Map<String, PortalNodeCatalogEntry> buildCatalog() {
    final catalog = <String, PortalNodeCatalogEntry>{};
    final seenIds = <String>{};
    for (final node in overview.nodes) {
      if (!node.ready || !overview.inScope(node)) continue;
      final tag = node.outbound;
      if (tag == null || tag.isEmpty || node.profileId.isEmpty) continue;
      if (!seenIds.add(node.profileId) || catalog.containsKey(tag)) {
        throw _portalError('节点与配置不匹配，请检查所选地区并重新选择节点');
      }
      final server = node.serverName.isEmpty ? node.serverId : node.serverName;
      final displayName = node.clientName.isNotEmpty
          ? tag
          : node.inbound.isEmpty
          ? server
          : '$server · ${node.inbound}';
      catalog[tag] = PortalNodeCatalogEntry(
        profileId: node.profileId,
        displayName: displayName,
      );
    }
    return catalog;
  }
}

/// Validates and normalizes an SBM Portal base URL to its origin.
String normalizePortalOrigin(String rawBase) {
  final trimmed = rawBase.trim();
  const invalid = ClientError(
    code: 'url_invalid',
    stage: 'import',
    retryable: false,
    userMessage: '服务器地址格式无效',
  );
  if (trimmed.isEmpty ||
      RegExp(r'[\\\n\r\t@]').hasMatch(trimmed)) {
    throw invalid;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      (uri.hasPort && uri.port == 0) ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      !const {'', '/', '/portal', '/portal/'}.contains(uri.path)) {
    throw invalid;
  }
  final defaultPort = uri.scheme == 'https' ? 443 : 80;
  final hostPart = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  if (uri.hasPort && uri.port != defaultPort) {
    return '${uri.scheme}://$hostPart:${uri.port}';
  }
  return '${uri.scheme}://$hostPart';
}

String? normalizePortalRouting(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (const {'global', 'cn', 'direct'}.contains(trimmed)) {
    return trimmed;
  }
  throw _portalError('分流方式仅支持全局代理、智能分流或全局直连');
}

void validatePortalServerId(String? server) {
  if (server == null) return;
  if (server == 'all' || !RegExp(r'^[a-z0-9_-]{1,32}$').hasMatch(server)) {
    throw _portalError('地区编号只能包含 1–32 位小写字母、数字、下划线或短横线');
  }
}

ClientError _portalError(
  String message, {
  String code = 'validation_failed',
  String? fieldPath,
  bool retryable = false,
}) => ClientError(
  code: code,
  stage: 'import',
  fieldPath: fieldPath,
  retryable: retryable,
  userMessage: message,
);

ClientError _portalExpiredError() => const ClientError(
  code: 'portal_session_expired',
  stage: 'import',
  retryable: false,
  userMessage: '登录已过期，请重新登录',
);

ClientError _portalNetworkError() =>
    _portalError('无法连接账号服务器，请检查网络是否正常', retryable: true);

ClientError _portalInvalidResponseError() =>
    _portalError('服务器返回的数据格式异常，请稍后重试或联系管理员');

/// Pure-Dart REST + SSE client for the SBM User Portal API.
///
/// Mirrors the behavior and security boundaries of `crates/app/src/service/portal/`:
/// never follows redirects (never leaks Bearer tokens), enforces response size
/// bounds, validates tokens & SHA-256 config digests, and strips server internals.
class MobilePortalClient {
  MobilePortalClient({required this.platformLabel});

  final String platformLabel;

  String get _deviceName => '澄流 $platformLabel';

  HttpClient _newHttpClient({Duration timeout = const Duration(seconds: 15)}) {
    final client = HttpClient()..connectionTimeout = timeout;
    client.findProxy = (_) => 'DIRECT';
    return client;
  }

  Uri _endpoint(String origin, String path) =>
      Uri.parse('$origin$_portalApiPrefix/$path');

  Future<({int statusCode, HttpHeaders headers, List<int> body})> _send(
    String method,
    Uri uri, {
    String? bearer,
    Object? jsonBody,
    Map<String, String>? extraHeaders,
    Duration timeout = const Duration(seconds: 15),
    int maxBytes = _portalMaxJsonBytes,
  }) async {
    final client = _newHttpClient(timeout: timeout);
    try {
      final request = await client.openUrl(method, uri).timeout(timeout);
      request.followRedirects = false;
      request.maxRedirects = 0;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (bearer != null && bearer.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
      }
      extraHeaders?.forEach(request.headers.set);
      if (jsonBody != null) {
        final encoded = utf8.encode(jsonEncode(jsonBody));
        request.headers.contentType = ContentType.json;
        request.headers.contentLength = encoded.length;
        request.add(encoded);
      }
      final response = await request.close().timeout(timeout);
      final chunks = <int>[];
      await for (final chunk in response.timeout(timeout)) {
        if (chunks.length + chunk.length > maxBytes) {
          throw const ClientError(
            code: 'input_too_large',
            stage: 'import',
            retryable: false,
            userMessage: '服务器返回的配置文件过大（超过 2 MiB 上限）',
          );
        }
        chunks.addAll(chunk);
      }
      return (
        statusCode: response.statusCode,
        headers: response.headers,
        body: chunks,
      );
    } on ClientError {
      rethrow;
    } on TimeoutException {
      throw _portalNetworkError();
    } on SocketException {
      throw _portalNetworkError();
    } on HandshakeException {
      throw _portalNetworkError();
    } on HttpException {
      throw _portalNetworkError();
    } catch (_) {
      throw _portalNetworkError();
    } finally {
      client.close(force: true);
    }
  }

  List<int> _checkStatus(
    int statusCode,
    HttpHeaders headers,
    List<int> body, {
    required bool authenticated,
    void Function()? onUnauthorized,
  }) {
    if (statusCode == 200) return body;
    if (statusCode == 401) {
      if (authenticated) {
        onUnauthorized?.call();
        throw _portalExpiredError();
      }
      throw _portalError('用户名或密码错误，请检查后重试');
    }
    if (statusCode == 403) {
      throw _portalError('暂无权限访问，请确认账号状态与分组权限');
    }
    if (statusCode == 409 && authenticated) {
      throw _portalError('暂时无法获取配置，请联系管理员检查账号权限、节点状态和分流规则');
    }
    if (statusCode == 400) {
      throw _portalError('用户名或登录信息格式不正确，请重新检查');
    }
    if (statusCode == 429) {
      final retryAfter = int.tryParse(
        headers.value(HttpHeaders.retryAfterHeader) ?? '',
      );
      throw _portalError(
        retryAfter != null ? '操作太频繁，请 $retryAfter 秒后再试' : '操作太频繁，请稍后再试',
        retryable: true,
      );
    }
    if (statusCode == 404) {
      throw _portalError('服务器暂不支持此功能，请联系管理员');
    }
    if (statusCode >= 300 && statusCode < 400) {
      throw _portalError('服务器发生了异常跳转，请联系管理员检查配置');
    }
    if (statusCode >= 500) {
      throw _portalError('账号服务器暂时繁忙，请稍后重试', retryable: true);
    }
    throw _portalInvalidResponseError();
  }

  Map<String, dynamic> _decodeObject(List<int> bytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    throw _portalInvalidResponseError();
  }

  Future<void> checkPortalStatus(String origin) async {
    final res = await _send('GET', _endpoint(origin, 'status'));
    final body = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: false,
    );
    final json = _decodeObject(body);
    if (json['enabled'] != true) {
      throw _portalError('账号登录服务尚未开启，请联系管理员');
    }
    final authModes = ((json['auth_modes'] as List?) ?? const [])
        .map((e) => e.toString())
        .toSet();
    final configFormats = ((json['config_formats'] as List?) ?? const [])
        .map((e) => e.toString())
        .toSet();
    if (!authModes.contains('bearer') ||
        !configFormats.contains('windows-tun')) {
      throw _portalError('当前服务器版本过旧，暂不支持本客户端，请联系管理员升级');
    }
  }

  Future<String> portalHealth(String baseUrl) async {
    final origin = normalizePortalOrigin(baseUrl);
    Future<bool> probe(String path) async {
      try {
        final res = await _send(
          'GET',
          Uri.parse('$origin$path'),
          timeout: const Duration(seconds: 5),
        );
        if (res.statusCode != 200) return false;
        final json = _decodeObject(res.body);
        return json['ok'] == true;
      } catch (_) {
        return false;
      }
    }

    final probes = await Future.wait([probe('/healthz'), probe('/readyz')]);
    await checkPortalStatus(origin);
    return probes[0] && probes[1]
        ? '服务器在线，可正常登录和使用'
        : '服务器可访问，但部分状态检测未通过，可能暂时不稳定';
  }

  Future<PortalAnnouncementList> portalPublicAnnouncements(
    String baseUrl,
  ) async {
    final origin = normalizePortalOrigin(baseUrl);
    final res = await _send(
      'GET',
      _endpoint(origin, 'announcements/public'),
      extraHeaders: const {'Cache-Control': 'no-store'},
      timeout: const Duration(seconds: 5),
    );
    if (res.statusCode == 404 || res.statusCode == 403) {
      return const PortalAnnouncementList(supported: false);
    }
    final body = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: false,
    );
    return _parseAnnouncements(body, isPublic: true);
  }

  Future<PortalAnnouncementList> portalAnnouncements(
    MobilePortalSession session, {
    void Function()? onUnauthorized,
  }) async {
    final res = await _send(
      'GET',
      _endpoint(session.origin, 'announcements'),
      bearer: session.accessToken,
    );
    if (res.statusCode == 404) {
      return const PortalAnnouncementList(supported: false);
    }
    final body = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    return _parseAnnouncements(body, isPublic: false);
  }

  PortalAnnouncementList _parseAnnouncements(
    List<int> bytes, {
    required bool isPublic,
  }) {
    final json = _decodeObject(bytes);
    final rawItems = (json['items'] as List?) ?? const [];
    final sanitized = <Map<String, dynamic>>[];
    for (final raw in rawItems.take(50)) {
      if (raw is! Map) continue;
      final item = Map<String, dynamic>.from(raw);
      final id = (item['id'] as String? ?? '').trim();
      final title = (item['title'] as String? ?? '').trim();
      final content = (item['content'] as String? ?? '').trim();
      if (id.isEmpty ||
          id.length > 64 ||
          title.isEmpty ||
          title.runes.length > 200 ||
          content.isEmpty ||
          content.runes.length > 8000) {
        continue;
      }
      final level = item['level']?.toString() ?? 'info';
      item['id'] = id;
      item['title'] = title;
      item['content'] = content;
      item['level'] = const {'info', 'maintenance', 'urgent'}.contains(level)
          ? level
          : 'info';
      if (isPublic) {
        item['audience'] = 'public';
        item['read'] = false;
        item['read_ts'] = null;
      } else {
        final audience = item['audience']?.toString() ?? 'all';
        item['audience'] =
            const {'public', 'all', 'groups'}.contains(audience)
            ? audience
            : 'all';
      }
      sanitized.add(item);
    }
    final unreadCount = isPublic
        ? 0
        : (json['unread_count'] as num?)?.toInt() ??
              sanitized.where((i) => i['read'] != true).length;
    return PortalAnnouncementList.fromJson({
      'items': sanitized,
      'unread_count': unreadCount,
      'supported': true,
    });
  }

  Future<int> portalMarkAnnouncementsRead(
    MobilePortalSession session, {
    List<String> ids = const [],
    bool all = false,
    void Function()? onUnauthorized,
  }) async {
    if (all && ids.isNotEmpty) {
      throw _portalError('请勿同时指定全部已读和单条公告编号');
    }
    if (!all &&
        (ids.isEmpty ||
            ids.length > 100 ||
            ids.any((id) => !RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(id)))) {
      throw _portalError('公告编号格式无效');
    }
    final res = await _send(
      'POST',
      _endpoint(session.origin, 'announcements/read'),
      bearer: session.accessToken,
      jsonBody: all ? {'all': true} : {'ids': ids},
    );
    final body = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    final json = _decodeObject(body);
    if (json['ok'] != true) throw _portalInvalidResponseError();
    return (json['unread_count'] as num?)?.toInt() ?? 0;
  }

  Future<String> portalInvitation(String baseUrl) async {
    final origin = normalizePortalOrigin(baseUrl);
    final res = await _send(
      'GET',
      _endpoint(origin, 'invitation'),
      extraHeaders: const {'Cache-Control': 'no-store'},
    );
    if (res.statusCode == 403) {
      throw _portalError('账号服务尚未开启，请联系管理员');
    }
    if (res.statusCode == 404) {
      throw _portalError('暂无可用邀请码，请稍后再试或联系管理员');
    }
    final body = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: false,
    );
    final json = _decodeObject(body);
    final invite = (json['invite'] as String? ?? '').trim();
    if (invite.isEmpty || invite.runes.length > 128) {
      throw _portalInvalidResponseError();
    }
    return invite;
  }

  Future<bool> portalRegister({
    required String baseUrl,
    required String userName,
    required String password,
    required String displayName,
    required String invite,
  }) async {
    final trimmedInvite = invite.trim();
    if (trimmedInvite.isEmpty || trimmedInvite.runes.length > 128) {
      throw _portalError('请输入 1–128 个字符的邀请码', fieldPath: 'invite');
    }
    final origin = normalizePortalOrigin(baseUrl);
    if (password.runes.length < 9 ||
        utf8.encode(password).length > 72 ||
        password.contains('\x00') ||
        password.contains('\n') ||
        password.contains('\r')) {
      throw _portalError('密码至少 9 位，且不能超过 72 字节（中文约 24 个字）');
    }
    await checkPortalStatus(origin);
    final res = await _send(
      'POST',
      _endpoint(origin, 'register'),
      jsonBody: {
        'name': userName.trim(),
        'password': password,
        'display_name': displayName.trim(),
        'invite': trimmedInvite,
      },
    );
    if (res.statusCode == 403) {
      throw _portalError('邀请码无效、已过期或已被使用，请重新获取后再提交', fieldPath: 'invite');
    }
    if (res.statusCode == 409) {
      throw _portalError('该用户名已被使用或系统保留，请换一个用户名');
    }
    if (res.statusCode == 400) {
      throw _portalError('请检查用户名、昵称、密码和邀请码格式');
    }
    if (res.statusCode == 413) {
      throw _portalError('服务器注册人数已达上限，请联系管理员');
    }
    final body = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: false,
    );
    final json = _decodeObject(body);
    if (json['ok'] != true) throw _portalInvalidResponseError();
    return json['pending'] == true;
  }

  Future<MobilePortalSession> login({
    required String baseUrl,
    required String userName,
    required String password,
    String? server,
    String? routing,
  }) async {
    final origin = normalizePortalOrigin(baseUrl);
    final trimmedName = userName.trim();
    if (trimmedName.isEmpty || password.isEmpty) {
      throw _portalError('请输入用户名和密码');
    }
    validatePortalServerId(server);
    final normalizedRouting = normalizePortalRouting(routing);
    await checkPortalStatus(origin);
    final res = await _send(
      'POST',
      _endpoint(origin, 'login'),
      jsonBody: {
        'name': trimmedName,
        'password': password,
        'auth_mode': 'bearer',
        'device_name': _deviceName,
      },
    );
    final body = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: false,
    );
    return _decodeSession(
      origin: origin,
      expectedUser: trimmedName,
      body: body,
      server: server,
      routing: normalizedRouting,
    );
  }

  MobilePortalSession _decodeSession({
    required String origin,
    required String expectedUser,
    required List<int> body,
    String? server,
    String? routing,
    String? accountBlock,
  }) {
    final json = _decodeObject(body);
    final nowSecs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final token = json['access_token'] as String? ?? '';
    final expiresTs = (json['expires_ts'] as num?)?.toInt() ?? 0;
    final validToken =
        token.startsWith('sbm_ut_') &&
        token.length == 50 &&
        RegExp(r'^[a-zA-Z0-9_-]{43}$').hasMatch(token.substring(7));
    if (json['authenticated'] != true ||
        json['auth_mode'] != 'bearer' ||
        json['user_name'] != expectedUser ||
        expiresTs <= nowSecs ||
        !validToken) {
      throw _portalInvalidResponseError();
    }
    return MobilePortalSession(
      origin: origin,
      userName: expectedUser,
      accessToken: token,
      expiresTs: expiresTs,
      accountBlock: accountBlock,
      server: server,
      routing: routing,
    );
  }

  Future<MobilePortalSession> refreshSessionIfNeeded(
    MobilePortalSession session, {
    void Function()? onUnauthorized,
  }) async {
    final nowSecs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (!session.valid) {
      onUnauthorized?.call();
      throw _portalExpiredError();
    }
    if (session.expiresTs > nowSecs + _portalRenewWindowSecs) {
      return session;
    }
    try {
      final res = await _send(
        'POST',
        _endpoint(session.origin, 'token/refresh'),
        bearer: session.accessToken,
        jsonBody: const <String, dynamic>{},
      );
      final body = _checkStatus(
        res.statusCode,
        res.headers,
        res.body,
        authenticated: true,
        onUnauthorized: onUnauthorized,
      );
      return _decodeSession(
        origin: session.origin,
        expectedUser: session.userName,
        body: body,
        server: session.server,
        routing: session.routing,
        accountBlock: session.accountBlock,
      );
    } on ClientError catch (e) {
      if (e.code == 'portal_session_expired') rethrow;
      return session;
    }
  }

  Future<bool> logoutRemote(MobilePortalSession session) async {
    if (session.accessToken.isEmpty) return true;
    try {
      final res = await _send(
        'POST',
        _endpoint(session.origin, 'logout'),
        bearer: session.accessToken,
        jsonBody: const <String, dynamic>{},
        timeout: const Duration(seconds: 5),
      );
      if (res.statusCode == 401) return true;
      if (res.statusCode != 200) return false;
      final json = _decodeObject(res.body);
      return json['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>?> fetchRulesManifest(String origin) async {
    try {
      final res = await _send(
        'GET',
        Uri.parse('$origin/api/v1/rules/manifest'),
        timeout: const Duration(seconds: 5),
      );
      if (res.statusCode != 200) return null;
      return _decodeObject(res.body);
    } catch (_) {
      return null;
    }
  }

  Future<PortalOverviewResult> readOverview(
    MobilePortalSession session, {
    bool includeRules = true,
    void Function()? onUnauthorized,
  }) async {
    final meRes = await _send(
      'GET',
      _endpoint(session.origin, 'me'),
      bearer: session.accessToken,
    );
    final meBody = _checkStatus(
      meRes.statusCode,
      meRes.headers,
      meRes.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    final account = Map<String, dynamic>.from(_decodeObject(meBody));
    if (account['user_name'] != session.userName) {
      throw _portalInvalidResponseError();
    }
    final effectiveReason = account['effective_reason'] as String?;
    if (effectiveReason != null &&
        _accountBlockValues.contains(effectiveReason)) {
      account['config_blocked_reason'] = effectiveReason;
      account['config_ready'] = false;
    }
    final initialBlock = _parseAccountBlock(
      account['config_blocked_reason'] as String?,
    );

    Map<String, dynamic> nodesJson;
    try {
      final nodesRes = await _send(
        'GET',
        _endpoint(session.origin, 'nodes'),
        bearer: session.accessToken,
      );
      final nodesBody = _checkStatus(
        nodesRes.statusCode,
        nodesRes.headers,
        nodesRes.body,
        authenticated: true,
        onUnauthorized: onUnauthorized,
      );
      nodesJson = _decodeObject(nodesBody);
    } on ClientError catch (e) {
      if (initialBlock != null && e.code != 'portal_session_expired') {
        nodesJson = <String, dynamic>{
          'config_ready': false,
          'config_blocked_reason': account['config_blocked_reason'],
          'items': const <dynamic>[],
        };
      } else {
        rethrow;
      }
    }

    final nodesBlockedReason = nodesJson['config_blocked_reason'] as String?;
    final nodesReady = nodesJson['config_ready'] as bool?;
    final rawItems = ((nodesJson['items'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList(growable: false);

    final finalBlock =
        initialBlock ?? _parseAccountBlock(nodesBlockedReason);

    bool allowedForRestore(String? reason) =>
        reason == null || _nodeIssueValues.contains(reason);
    bool nodeSelected(Map<String, dynamic> n) =>
        n['enabled'] == true &&
        const {'tuic', 'vless', 'hysteria2'}.contains(n['protocol']) &&
        (session.server == null || n['server_id'] == session.server);

    final confirmedRestored =
        finalBlock == null &&
        allowedForRestore(account['config_blocked_reason'] as String?) &&
        allowedForRestore(nodesBlockedReason) &&
        (effectiveReason == null || effectiveReason == 'enabled') &&
        (account['config_ready'] == true || effectiveReason == 'enabled') &&
        rawItems.any((n) => nodeSelected(n) && n['status'] == 'applied');

    if (nodesReady == false || account['config_ready'] == null) {
      account['config_ready'] = nodesReady;
    }

    final currentReason = account['config_blocked_reason'] as String?;
    if ((initialBlock == null && _parseAccountBlock(nodesBlockedReason) != null) ||
        currentReason == null ||
        (_nodeIssueValues.contains(currentReason) &&
            nodesBlockedReason != null &&
            (!_nodeIssueValues.contains(nodesBlockedReason) ||
                (nodesBlockedReason != 'node_pending' &&
                    currentReason == 'node_pending')))) {
      account['config_blocked_reason'] = nodesBlockedReason;
    }

    final scoped = rawItems.where(nodeSelected).toList(growable: false);
    String? issue;
    for (final n in scoped) {
      switch (n['status']) {
        case 'applied':
          break;
        case 'rollback_failed':
          issue = 'rollback_failed';
        case 'failed':
          if (issue != 'rollback_failed') issue = 'node_failed';
        case 'stale':
          if (issue != 'rollback_failed' && issue != 'node_failed') {
            issue = 'node_stale';
          }
        case 'pending':
          issue ??= 'node_pending';
        default:
          issue ??= 'node_failed';
      }
      if (issue == 'rollback_failed') break;
    }

    final reasonAfter = account['config_blocked_reason'] as String?;
    if (reasonAfter == null || _nodeIssueValues.contains(reasonAfter)) {
      if (issue != null) {
        if (issue != 'node_pending' || reasonAfter == null) {
          account['config_blocked_reason'] = issue;
        }
        account['config_ready'] = false;
      } else if (scoped.isNotEmpty &&
          session.server != null &&
          reasonAfter != null &&
          _nodeIssueValues.contains(reasonAfter)) {
        account['config_ready'] = true;
        account['config_blocked_reason'] = null;
      }
    }

    Map<String, dynamic>? manifest;
    if (includeRules && account['rules_ready'] == true && finalBlock == null) {
      manifest = await fetchRulesManifest(session.origin);
    }

    final overview = PortalOverview.fromJson({
      'account': account,
      'nodes': rawItems,
      'server': session.server,
      'routing': session.routing,
      'rules_manifest': manifest,
    });

    final availableServers = <String, String>{};
    for (final n in overview.nodes) {
      if (!n.enabled || !n.supported) continue;
      if (n.status == 'applied' && n.serverId != 'all') {
        availableServers[n.serverId] = n.serverName;
      }
    }
    for (final n in overview.nodes) {
      if (n.enabled && n.supported && n.status != 'applied') {
        availableServers.remove(n.serverId);
      }
    }

    return PortalOverviewResult(
      overview: overview,
      availableServers: availableServers,
      accountBlock: finalBlock,
      confirmedRestored: confirmedRestored,
    );
  }

  Future<({bool notModified, List<int> bytes})> downloadConfig(
    MobilePortalSession session, {
    String? ifNoneMatchSha256,
    void Function()? onUnauthorized,
  }) async {
    if (!session.valid) {
      onUnauthorized?.call();
      throw _portalExpiredError();
    }
    final baseUri = _endpoint(session.origin, _portalConfigQuery);
    final query = Map<String, String>.from(baseUri.queryParameters);
    if (session.server != null) query['server'] = session.server!;
    if (session.routing != null) query['routing'] = session.routing!;
    final uri = baseUri.replace(queryParameters: query);

    final extraHeaders = <String, String>{
      if (ifNoneMatchSha256 != null && ifNoneMatchSha256.isNotEmpty)
        HttpHeaders.ifNoneMatchHeader: '"$ifNoneMatchSha256"',
    };
    final res = await _send(
      'GET',
      uri,
      bearer: session.accessToken,
      extraHeaders: extraHeaders,
      maxBytes: _portalMaxConfigBytes,
    );
    if (res.statusCode == 304) {
      return (notModified: true, bytes: const <int>[]);
    }
    if (res.statusCode == 409) {
      final ov = await readOverview(
        session,
        includeRules: false,
        onUnauthorized: onUnauthorized,
      );
      final issue = ov.overview.accountIssue;
      if (issue != null) throw _portalError(issue);
      throw _portalError('配置或授权范围已变化，请检查节点权限后重新同步');
    }
    if (session.server != null && res.statusCode == 403) {
      throw _portalError('账号未获授权使用该地区，请检查地区编号和权限');
    }
    final raw = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    final expectedDigest = res.headers.value('x-config-sha256');
    if (expectedDigest != null && expectedDigest.isNotEmpty) {
      final actual = sha256.convert(raw).toString();
      if (actual.toLowerCase() != expectedDigest.trim().toLowerCase()) {
        throw _portalError('配置摘要不匹配，已停止导入，请重新获取');
      }
    }
    return (notModified: false, bytes: raw);
  }

  Future<List<PortalDevice>> portalDevices(
    MobilePortalSession session, {
    void Function()? onUnauthorized,
  }) async {
    final res = await _send(
      'GET',
      _endpoint(session.origin, 'devices'),
      bearer: session.accessToken,
    );
    final body = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    final decoded = jsonDecode(utf8.decode(body));
    final rows = decoded is List
        ? decoded
        : (decoded is Map ? decoded['items'] as List? : null);
    if (rows == null) throw _portalInvalidResponseError();
    return rows
        .whereType<Map>()
        .map((e) => PortalDevice.fromJson(Map<String, dynamic>.from(e)))
        .toList(growable: false);
  }

  Future<void> portalRevokeDevice(
    MobilePortalSession session,
    String deviceId, {
    void Function()? onUnauthorized,
  }) async {
    final devices = await portalDevices(session, onUnauthorized: onUnauthorized);
    if (!devices.any((d) => !d.current && d.id == deviceId)) {
      throw _portalError('该设备已下线或属于当前设备，请刷新列表');
    }
    final res = await _send(
      'POST',
      _endpoint(session.origin, 'devices'),
      bearer: session.accessToken,
      jsonBody: {'id': deviceId},
    );
    if (res.statusCode == 404) {
      throw _portalError('该设备已退出登录，请刷新列表');
    }
    final body = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    if (_decodeObject(body)['ok'] != true) throw _portalInvalidResponseError();
  }

  Future<PortalHistory> portalTraffic(
    MobilePortalSession session,
    int days, {
    void Function()? onUnauthorized,
  }) async {
    if (days != 7 && days != 30) {
      throw _portalError('只支持查询最近 7 天或 30 天的流量');
    }
    const day = 86400;
    const offset = 28800;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final from = ((now + offset) ~/ day) * day - offset - (days - 1) * day;
    final res = await _send(
      'GET',
      _endpoint(session.origin, 'traffic?from=$from&to=${now + 1}&step=$day'),
      bearer: session.accessToken,
    );
    final body = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    return PortalHistory.fromJson(_decodeObject(body), days);
  }

  Future<Map<String, dynamic>> portalStatistics(
    MobilePortalSession session,
    int days, {
    void Function()? onUnauthorized,
  }) async {
    if (days != 7 && days != 30) {
      throw _portalError('只支持查看最近 7 天或 30 天的统计');
    }
    const day = 86400;
    const offset = 28800;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final from = ((now + offset) ~/ day) * day - offset - (days - 1) * day;
    final res = await _send(
      'GET',
      _endpoint(session.origin, 'statistics?from=$from&to=${now + 1}'),
      bearer: session.accessToken,
    );
    if (res.statusCode != 404) {
      final raw = _checkStatus(
        res.statusCode,
        res.headers,
        res.body,
        authenticated: true,
        onUnauthorized: onUnauthorized,
      );
      final body = _decodeObject(raw);
      final current =
          _extractMetrics(body['summary']) ??
          _extractMetrics(body['current']) ??
          _extractMetrics(body) ??
          _extractHourlyMetrics(body['hours']);
      if (current != null) {
        final start =
            (body['effective_from'] as num?)?.toInt() ??
            (body['from'] as num?)?.toInt();
        final prevRaw = body['previous'];
        final prev =
            _extractMetrics(prevRaw) ??
            (_decimalStr(prevRaw) != null
                ? <String, dynamic>{'total': _decimalStr(prevRaw)}
                : null);
        return {
          'current': current,
          'previous': prev,
          'source': 'statistics',
          'effective_from': start,
          'delayed': body['delayed'] == true,
          'partial':
              body['truncated'] == true || (start != null && start > from),
        };
      }
    }
    final h = await portalTraffic(
      session,
      days,
      onUnauthorized: onUnauthorized,
    );
    return {
      'current': {
        'up': h.summary.up.toString(),
        'down': h.summary.down.toString(),
      },
      'source': 'traffic',
      'partial': h.partial,
    };
  }

  Future<Map<String, dynamic>> portalLink(
    MobilePortalSession session,
    String operation,
    int days,
    int? maxAccess, {
    String? routing,
    void Function()? onUnauthorized,
  }) async {
    final uri = _endpoint(session.origin, 'config-link');
    late final ({int statusCode, HttpHeaders headers, List<int> body}) res;
    if (operation == 'status' || operation == 'copy') {
      res = await _send('GET', uri, bearer: session.accessToken);
    } else if (operation == 'revoke') {
      res = await _send('DELETE', uri, bearer: session.accessToken);
    } else if (operation == 'create' &&
        days >= 1 &&
        days <= 365 &&
        (maxAccess == null || (maxAccess >= 1 && maxAccess <= 100000))) {
      final mode = normalizePortalRouting(routing);
      final payload = <String, dynamic>{
        'format': 'windows-tun',
        'protocols': ['tuic', 'vless', 'hysteria2'],
        'ttl_seconds': days * 86400,
        'max_access_count': maxAccess,
        'routing': ?mode,
      };
      res = await _send(
        'POST',
        uri,
        bearer: session.accessToken,
        jsonBody: payload,
      );
    } else {
      throw _portalError('请检查订阅链接的有效期（1–365 天）与最大访问次数');
    }
    if (res.statusCode == 503) {
      throw _portalError('服务器暂未开启订阅链接功能，请联系管理员');
    }
    final raw = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    final link = _decodeObject(raw);
    final active = link['active'] == true;
    if ((operation == 'create' && !active) ||
        (operation == 'revoke' && active)) {
      throw _portalInvalidResponseError();
    }
    final out = <String, dynamic>{
      'active': active,
      'expires_ts': link['expires_ts'],
      'access_count': link['access_count'],
      'max_access_count': link['max_access_count'],
      'generation_count': link['generation_count'],
    };
    if (operation == 'copy') {
      if (!active) throw _portalError('订阅链接已失效，请刷新后再试');
      final subUrl = link['sub_url'] as String?;
      if (subUrl == null ||
          !_validSubscriptionUrl(subUrl, session.origin)) {
        throw _portalInvalidResponseError();
      }
      out['sub_url'] = subUrl;
    }
    return out;
  }

  Future<void> portalProfile(
    MobilePortalSession session,
    String displayName, {
    void Function()? onUnauthorized,
  }) async {
    final trimmed = displayName.trim();
    if (trimmed.runes.length > 64) {
      throw _portalError('昵称最多 64 个字');
    }
    final res = await _send(
      'PUT',
      _endpoint(session.origin, 'profile'),
      bearer: session.accessToken,
      jsonBody: {'display_name': trimmed},
    );
    final raw = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    if (_decodeObject(raw)['ok'] != true) throw _portalInvalidResponseError();
  }

  Future<void> portalPassword(
    MobilePortalSession session,
    String oldPassword,
    String newPassword, {
    void Function()? onUnauthorized,
  }) async {
    if (oldPassword.isEmpty ||
        newPassword.runes.length < 9 ||
        utf8.encode(newPassword).length > 72 ||
        newPassword.contains('\x00') ||
        newPassword.contains('\n') ||
        newPassword.contains('\r')) {
      throw _portalError('请输入原密码；新密码需至少 9 位，且不超过 72 字节（中文约 24 个字）');
    }
    final res = await _send(
      'PUT',
      _endpoint(session.origin, 'password'),
      bearer: session.accessToken,
      jsonBody: {'old_password': oldPassword, 'new_password': newPassword},
    );
    if (res.statusCode == 401) {
      // Distinguish incorrect current password from expired bearer token.
      final probe = await _send(
        'GET',
        _endpoint(session.origin, 'me'),
        bearer: session.accessToken,
      );
      _checkStatus(
        probe.statusCode,
        probe.headers,
        probe.body,
        authenticated: true,
        onUnauthorized: onUnauthorized,
      );
      throw _portalError('原密码不正确，请重新输入');
    }
    final raw = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    if (_decodeObject(raw)['ok'] != true) throw _portalInvalidResponseError();
  }

  Future<void> portalRotate(
    MobilePortalSession session,
    String password, {
    void Function()? onUnauthorized,
  }) async {
    if (password.isEmpty || utf8.encode(password).length > 72) {
      throw _portalError('请输入当前登录密码');
    }
    late final ({int statusCode, HttpHeaders headers, List<int> body}) res;
    try {
      res = await _send(
        'POST',
        _endpoint(session.origin, 'rotate'),
        bearer: session.accessToken,
        jsonBody: {'password': password},
      );
    } catch (_) {
      throw _portalError('未能确认密钥重置结果，请先查看账号记录与节点状态，避免重复操作');
    }
    if (res.statusCode == 403) {
      throw _portalError('密码不正确或账号状态异常，请核对后重试');
    }
    if (res.statusCode == 409) {
      throw _portalError('请等所有节点恢复正常可用后再重置密钥');
    }
    final raw = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    if (_decodeObject(raw)['ok'] != true) throw _portalInvalidResponseError();
  }

  Future<DnsWhitelist> portalDnsWhitelist(
    MobilePortalSession session, {
    DnsWhitelist? update,
    void Function()? onUnauthorized,
  }) async {
    final uri = _endpoint(session.origin, 'dns-whitelist');
    late final ({int statusCode, HttpHeaders headers, List<int> body}) res;
    if (update == null) {
      res = await _send('GET', uri, bearer: session.accessToken);
    } else {
      if (int.tryParse(update.revision) == null ||
          update.domains.length > 512 ||
          update.ipCidrs.length > 512 ||
          update.domains.any((s) => s.length > 1024) ||
          update.ipCidrs.any((s) => s.length > 64)) {
        throw _portalError('白名单格式无效，域名和 IP 各最多 512 条');
      }
      res = await _send(
        'PUT',
        uri,
        bearer: session.accessToken,
        jsonBody: {
          'revision': update.revision,
          'domains': update.domains,
          'ip_cidrs': update.ipCidrs,
        },
      );
    }
    if (res.statusCode == 409) {
      throw const ClientError(
        code: 'revision_conflict',
        stage: 'import',
        retryable: true,
        userMessage: '其他设备已修改白名单，请重新读取后再保存',
      );
    }
    if (res.statusCode == 404) {
      throw _portalError('当前服务器尚不支持个人直连白名单，请先升级后台');
    }
    if (res.statusCode == 400) {
      throw _portalError('请检查域名、IP 或网段格式，域名无需协议、通配符和路径');
    }
    final raw = _checkStatus(
      res.statusCode,
      res.headers,
      res.body,
      authenticated: true,
      onUnauthorized: onUnauthorized,
    );
    final list = DnsWhitelist.fromJson(_decodeObject(raw));
    if (int.tryParse(list.revision) == null ||
        list.domains.length > 512 ||
        list.ipCidrs.length > 512) {
      throw _portalInvalidResponseError();
    }
    return list;
  }

  Stream<PortalActivity> portalActivity(
    MobilePortalSession session, {
    void Function()? onUnauthorized,
  }) async* {
    final client = _newHttpClient(timeout: const Duration(seconds: 15));
    try {
      final request = await client
          .getUrl(_endpoint(session.origin, 'events'))
          .timeout(const Duration(seconds: 15));
      request.followRedirects = false;
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ${session.accessToken}',
      );
      request.headers.set(
        HttpHeaders.acceptHeader,
        'text/event-stream, application/json',
      );
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      final contentType = response.headers
          .value(HttpHeaders.contentTypeHeader)
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      if (response.statusCode != 200 || contentType != 'text/event-stream') {
        final bytes = await response.fold<List<int>>(<int>[], (acc, chunk) {
          if (acc.length + chunk.length > _portalMaxJsonBytes) {
            throw _portalInvalidResponseError();
          }
          acc.addAll(chunk);
          return acc;
        });
        final raw = _checkStatus(
          response.statusCode,
          response.headers,
          bytes,
          authenticated: true,
          onUnauthorized: onUnauthorized,
        );
        yield _parseActivityPayload(raw, live: false);
        return;
      }

      final lineBuffer = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 25))) {
        for (final byte in chunk) {
          if (byte != 10) {
            if (lineBuffer.length >= 64 * 1024) {
              throw _portalInvalidResponseError();
            }
            lineBuffer.add(byte);
            continue;
          }
          final line = utf8.decode(lineBuffer, allowMalformed: true).trim();
          lineBuffer.clear();
          if (line.startsWith('data:')) {
            final payload = utf8.encode(line.substring(5).trim());
            yield _parseActivityPayload(payload, live: true);
          }
        }
      }
    } on ClientError {
      rethrow;
    } on TimeoutException {
      throw _portalError('账号记录连接超时', retryable: true);
    } catch (_) {
      throw _portalNetworkError();
    } finally {
      client.close(force: true);
    }
  }

  PortalActivity _parseActivityPayload(List<int> raw, {required bool live}) {
    final decoded = jsonDecode(utf8.decode(raw));
    if (decoded is! List || decoded.length > 30) {
      throw _portalInvalidResponseError();
    }
    final items = <Map<String, dynamic>>[];
    for (final entry in decoded) {
      if (entry is! Map) throw _portalInvalidResponseError();
      final ts = (entry['ts'] as num?)?.toInt();
      final action = entry['action'] as String? ?? '';
      if (ts == null ||
          ts < 0 ||
          ts > 253402300799 ||
          action.isEmpty ||
          action.length > 48 ||
          !RegExp(r'^[a-zA-Z0-9_]+$').hasMatch(action)) {
        throw _portalInvalidResponseError();
      }
      items.add({'ts': ts, 'action': action});
    }
    return PortalActivity.fromJson({'live': live, 'items': items});
  }

  bool _validSubscriptionUrl(String raw, String origin) {
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !uri.path.startsWith('/api/v1/portal/sub/')) {
      return false;
    }
    final defaultPort = uri.scheme == 'https' ? 443 : 80;
    final hostPart = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    final normalizedOrigin = uri.hasPort && uri.port != defaultPort
        ? '${uri.scheme}://$hostPart:${uri.port}'
        : '${uri.scheme}://$hostPart';
    if (normalizedOrigin != origin) return false;
    final token = uri.path.substring('/api/v1/portal/sub/'.length);
    return token.length >= 32 &&
        token.length <= 128 &&
        RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(token);
  }

  String? _parseAccountBlock(String? reason) =>
      reason != null && _accountBlockValues.contains(reason) ? reason : null;

  String? _decimalStr(Object? value) {
    final s = value is String
        ? value
        : (value is int && value >= 0 ? value.toString() : null);
    if (s == null || s.isEmpty || s.length > 65) return null;
    return RegExp(r'^[0-9]+$').hasMatch(s) ? s : null;
  }

  Map<String, dynamic>? _extractMetrics(Object? raw) {
    if (raw is! Map) return null;
    final up = _decimalStr(raw['up'] ?? raw['up_bytes']);
    final down = _decimalStr(raw['down'] ?? raw['down_bytes']);
    if (up == null || down == null) return null;
    final conns = _decimalStr(raw['conns'] ?? raw['connections']);
    return {'up': up, 'down': down, 'conns': conns};
  }

  Map<String, dynamic>? _extractHourlyMetrics(Object? raw) {
    if (raw is! List) return null;
    var up = BigInt.zero;
    var down = BigInt.zero;
    BigInt? conns = BigInt.zero;
    for (final hour in raw) {
      if (hour is! Map) return null;
      final u = _decimalStr(hour['up']);
      final d = _decimalStr(hour['down']);
      if (u == null || d == null) return null;
      up += BigInt.parse(u);
      down += BigInt.parse(d);
      final c = _decimalStr(hour['conns']);
      conns = (conns != null && c != null) ? conns + BigInt.parse(c) : null;
    }
    return {
      'up': up.toString(),
      'down': down.toString(),
      'conns': conns?.toString(),
    };
  }
}
