import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/client_models.dart';
import '../models/portal.dart';
import 'android_vpn_bridge.dart';
import 'client_backend.dart';

const _keepSnapshotValue = Object();

/// Mobile backend backed by the official sing-box libbox Android service.
///
/// The Windows backend stores profiles and owns the desktop helper process.
/// Mobile keeps the same UI contract, but stores JSON profiles inside the app
/// sandbox and passes their paths to [ChengliuVpnService] through
/// [AndroidVpnBridge]. This keeps the platform boundary explicit and prevents
/// any Windows-only Rust API from being reached on Android or macOS.
class MobileClientBackend extends RustClientBackend {
  MobileClientBackend({
    required this.platformLabel,
    AndroidVpnBridge? vpnBridge,
    Directory? storageDirectory,
  }) : vpnBridge = vpnBridge ?? AndroidVpnBridge(),
       _storageDirectoryOverride = storageDirectory {
    _snapshot = _initialSnapshot();
  }

  final String platformLabel;
  final AndroidVpnBridge vpnBridge;
  final Directory? _storageDirectoryOverride;

  late AppSnapshot _snapshot;
  Directory? _dataDirectory;
  bool _initialized = false;
  Future<AppSnapshot>? _initialization;
  String? _activeSessionId;
  DateTime? _connectedAt;
  int _previewCounter = 0;
  final _profiles = <String, _MobileProfileRecord>{};
  final _previews = <String, _PendingMobilePreview>{};

  bool get _isAndroid => platformLabel.toLowerCase() == 'android';

  ClientError _unsupportedError([String? operation]) => ClientError(
    code: 'unsupported_platform',
    stage: operation ?? 'launch',
    retryable: false,
    userMessage: operation == null
        ? '$platformLabel 暂不支持此代理服务操作。'
        : '$platformLabel 尚未接入$operation，Android 本地配置和 TUN 服务仍可使用。',
  );

  Future<T> _unsupported<T>([String? operation]) async =>
      throw _unsupportedError(operation);

  AppSnapshot _initialSnapshot() {
    final android = _isAndroid;
    const appVersion = '0.4.14';
    return AppSnapshot(
      seq: 0,
      phase: ConnectionPhase.disconnected,
      reachability: ReachabilityState.unchecked,
      core: CoreInfo(
        targetVersion: '1.14.10',
        targetArch: platformLabel,
        installed: false,
        verified: false,
        bundled: android,
        exeSha256: '',
        zipSha256: '',
        sourceUrl: '',
        downloadSizeBytes: 0,
        buildTags: const ['official-libbox'],
      ),
      profiles: const [],
      controlApiHealthy: false,
      elapsedSecs: 0,
      trafficHistory: const [],
      logs: const [],
      recoveryItems: const [],
      appVersion: appVersion,
      appUpdate: AppUpdateInfo.idle(currentVersion: appVersion),
      preferences: UserPreferences(
        closeToTray: false,
        autoSetSystemProxy: false,
        proxyMode: ProxyMode.tun,
      ),
      capabilities: PlatformCapabilities(
        supportsTun: android,
        supportsLocalProxy: false,
        supportsLiveSelect: false,
        supportsTraffic: false,
        canInstallCore: false,
        supportsTray: false,
        tunServiceInstalled: android,
      ),
    );
  }

  Directory get _profilesDirectory =>
      Directory(p.join(_dataDirectory!.path, 'profiles'));

  File get _preferencesFile =>
      File(p.join(_dataDirectory!.path, 'preferences.json'));

  File get _indexFile => File(p.join(_dataDirectory!.path, 'profiles.json'));

  Future<Directory> _resolveDataDirectory(String? dataDir) async {
    if (dataDir != null && dataDir.trim().isNotEmpty) {
      return Directory(dataDir);
    }
    if (_storageDirectoryOverride != null) return _storageDirectoryOverride;
    try {
      return await getApplicationSupportDirectory();
    } catch (_) {
      // Flutter unit tests and unsupported shells may not register the
      // path_provider plugin. Keep those shells usable with an isolated cache.
      final suffix = platformLabel.toLowerCase().replaceAll(
        RegExp(r'[^a-z0-9]+'),
        '-',
      );
      return Directory(
        p.join(Directory.systemTemp.path, 'chengliu-mobile-$suffix'),
      );
    }
  }

  @override
  Future<AppSnapshot> initApp({String? dataDir}) async {
    if (_initialized) return getSnapshot();
    final pending = _initialization;
    if (pending != null) return pending;
    final future = _initialize(dataDir);
    _initialization = future;
    try {
      return await future;
    } finally {
      _initialization = null;
    }
  }

  Future<AppSnapshot> _initialize(String? dataDir) async {
    _dataDirectory = await _resolveDataDirectory(dataDir);
    await _dataDirectory!.create(recursive: true);
    await _profilesDirectory.create(recursive: true);
    await _loadPreferences();
    await _loadProfiles();
    _initialized = true;
    await _refreshNativeState();
    return _snapshot;
  }

  Future<void> _loadPreferences() async {
    try {
      if (!_preferencesFile.existsSync()) return;
      final decoded = jsonDecode(await _preferencesFile.readAsString());
      if (decoded is Map<String, dynamic>) {
        _snapshot = _replaceSnapshot(
          preferences: UserPreferences.fromJson(decoded),
          bumpSequence: false,
        );
      }
    } catch (_) {
      // A malformed preference file should never prevent the VPN UI from
      // opening. The next preference update replaces it with valid JSON.
    }
  }

  Future<void> _loadProfiles() async {
    if (!_indexFile.existsSync()) return;
    try {
      final decoded = jsonDecode(await _indexFile.readAsString());
      if (decoded is! Map<String, dynamic>) return;
      final activeId = decoded['active_profile_id'] as String?;
      final items = decoded['profiles'];
      if (items is! List) return;
      for (final item in items) {
        if (item is! Map<String, dynamic>) continue;
        final summaryJson = item['summary'];
        if (summaryJson is! Map<String, dynamic>) continue;
        final summary = ProfileSummary.fromJson(summaryJson);
        final relativePath = item['config_path'] as String?;
        final configPath = relativePath == null
            ? p.join(_profilesDirectory.path, '${summary.id}.json')
            : p.isAbsolute(relativePath)
            ? relativePath
            : p.join(_dataDirectory!.path, relativePath);
        final configFile = File(configPath);
        if (!configFile.existsSync()) continue;
        _profiles[summary.id] = _MobileProfileRecord(
          id: summary.id,
          configFile: configFile,
          summary: summary,
          sourceUrl: item['source_url'] as String?,
        );
      }
      _setActiveProfile(activeId, persist: false);
      _snapshot = _replaceSnapshot(
        activeProfileId: activeId,
        profiles: _activeSummaries(),
        bumpSequence: false,
      );
    } catch (_) {
      // Ignore a partially written index and preserve a usable empty store.
      _profiles.clear();
    }
  }

  Future<void> _persistPreferences() async {
    await _preferencesFile.writeAsString(
      const JsonEncoder.withIndent(
        '  ',
      ).convert(_snapshot.preferences.toJson()),
      flush: true,
    );
  }

  Future<void> _persistProfiles() async {
    final json = <String, dynamic>{
      'active_profile_id': _snapshot.activeProfileId,
      'profiles': [
        for (final record in _profiles.values)
          {
            'config_path': p.relative(
              record.configFile.path,
              from: _dataDirectory!.path,
            ),
            'source_url': record.sourceUrl,
            'summary': _profileToJson(record.summary),
          },
      ],
    };
    await _indexFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(json),
      flush: true,
    );
  }

  @override
  Future<AppSnapshot> getSnapshot() async {
    if (!_initialized) await initApp();
    await _refreshNativeState();
    return _snapshot;
  }

  @override
  Stream<Map<String, dynamic>> subscribeEvents() async* {
    if (!_initialized) await initApp();
    while (true) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final snapshot = await getSnapshot();
      yield <String, dynamic>{
        'kind': 'snapshot',
        'seq': snapshot.seq,
        'snapshot': _snapshotToJson(snapshot),
      };
    }
  }

  Future<void> _refreshNativeState() async {
    if (!_isAndroid || !vpnBridge.isSupported) return;
    final status = await vpnBridge.status();
    final core = CoreInfo(
      targetVersion: status.runtimeVersion.isEmpty
          ? '1.14.10'
          : status.runtimeVersion,
      targetArch: platformLabel,
      installed: status.runtimeAvailable,
      verified: status.runtimeAvailable,
      bundled: true,
      exeSha256: '',
      zipSha256: '',
      sourceUrl: '',
      downloadSizeBytes: 0,
      buildTags: const ['official-libbox'],
    );

    if (status.state == 'running' && _snapshot.activeProfileId != null) {
      _activeSessionId ??= 'android-${DateTime.now().millisecondsSinceEpoch}';
      _connectedAt ??= DateTime.now();
      final profile = _profiles[_snapshot.activeProfileId!];
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.connected,
        core: core,
        sessionId: _activeSessionId,
        runningProfile: profile?.summary,
        connectedSinceMs: _connectedAt!.millisecondsSinceEpoch,
        elapsedSecs: DateTime.now().difference(_connectedAt!).inSeconds,
        lastError: null,
      );
      return;
    }

    if (status.state == 'starting') {
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.starting,
        core: core,
        lastError: null,
      );
      return;
    }

    final failedStates = <String>{
      'core_unavailable',
      'config_unavailable',
      'config_invalid',
      'permission_required',
      'start_failed',
    };
    if (failedStates.contains(status.state) &&
        (_snapshot.phase.isBusyStarting ||
            _snapshot.phase == ConnectionPhase.failed)) {
      final error = _statusError(status);
      _activeSessionId = null;
      _connectedAt = null;
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.failed,
        core: core,
        sessionId: null,
        runningProfile: null,
        connectedSinceMs: null,
        elapsedSecs: 0,
        lastError: error,
      );
      return;
    }

    if (status.state == 'stopped' && _snapshot.phase.isConnectedOrDegraded) {
      _activeSessionId = null;
      _connectedAt = null;
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.disconnected,
        core: core,
        sessionId: null,
        runningProfile: null,
        connectedSinceMs: null,
        elapsedSecs: 0,
        lastError: null,
      );
    } else if (_snapshot.core.installed != core.installed ||
        _snapshot.core.targetVersion != core.targetVersion) {
      _snapshot = _replaceSnapshot(core: core);
    }
  }

  ClientError _statusError(AndroidVpnStatus status) {
    final code = switch (status.state) {
      'core_unavailable' => 'core_unavailable',
      'config_unavailable' => 'config_unavailable',
      'config_invalid' => 'config_invalid',
      'permission_required' => 'vpn_permission_required',
      _ => 'vpn_start_failed',
    };
    return ClientError(
      code: code,
      stage: 'launch',
      retryable:
          code == 'vpn_permission_required' || code == 'vpn_start_failed',
      userMessage: status.message.isEmpty
          ? 'Android VPN 服务启动失败'
          : status.message,
    );
  }

  @override
  Future<UserPreferences> updatePreferences(UserPreferences prefs) async {
    if (!_initialized) await initApp();
    _snapshot = _replaceSnapshot(preferences: prefs);
    await _persistPreferences();
    return prefs;
  }

  @override
  Future<AppSnapshot> setSystemProxy(bool enabled) async {
    if (enabled) throw _unsupported('系统代理');
    return getSnapshot();
  }

  @override
  Future<AppSnapshot> setRoutingMode(LocalProxyRoutingMode mode) async {
    final prefs = _snapshot.preferences.copyWith(localProxyRoutingMode: mode);
    await updatePreferences(prefs);
    return _snapshot;
  }

  @override
  Future<AppSnapshot> deactivateProfile(String id) async {
    if (_snapshot.activeProfileId == id &&
        _snapshot.phase.isConnectedOrDegraded) {
      await disconnect(sessionId: _snapshot.sessionId);
    }
    if (_snapshot.activeProfileId == id) {
      _setActiveProfile(null);
      _snapshot = _replaceSnapshot(
        activeProfileId: null,
        profiles: _activeSummaries(),
      );
      await _persistProfiles();
    }
    return _snapshot;
  }

  @override
  Future<String> connect(String profileId, int expectedRevision) async {
    if (!_isAndroid || !vpnBridge.isSupported) {
      return _unsupported('Android TUN');
    }
    if (!_initialized) await initApp();
    final record = _profiles[profileId];
    if (record == null) {
      throw ClientError(
        code: 'profile_missing',
        stage: 'profile',
        retryable: false,
        userMessage: '未找到要连接的配置，请重新导入。',
      );
    }
    if (record.summary.revision != expectedRevision) {
      throw ClientError(
        code: 'revision_conflict',
        stage: 'profile',
        retryable: true,
        userMessage: '配置已更新，请刷新后重试。',
      );
    }
    _setActiveProfile(profileId);
    _snapshot = _replaceSnapshot(
      activeProfileId: profileId,
      profiles: _activeSummaries(),
    );
    await _persistProfiles();

    var status = await vpnBridge.status();
    if (!status.runtimeAvailable && !status.coreAvailable) {
      final error = ClientError(
        code: 'core_unavailable',
        stage: 'launch',
        retryable: false,
        userMessage: 'Android sing-box libbox 未随应用正确加载。',
      );
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.failed,
        lastError: error,
      );
      throw error;
    }
    if (!status.vpnPermission) {
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.awaitingElevation,
        lastError: null,
      );
      final granted = await vpnBridge.requestPermission();
      if (!granted) {
        final error = ClientError(
          code: 'vpn_permission_required',
          stage: 'launch',
          retryable: true,
          userMessage: '未授权 Android VPN，本次连接未启动。再次点击连接即可重试。',
        );
        _snapshot = _replaceSnapshot(
          phase: ConnectionPhase.disconnected,
          lastError: error,
        );
        throw error;
      }
      status = await vpnBridge.status();
      if (!status.vpnPermission) {
        final error = ClientError(
          code: 'vpn_permission_required',
          stage: 'launch',
          retryable: true,
          userMessage: '未完成 Android VPN 授权。再次点击连接即可重试。',
        );
        _snapshot = _replaceSnapshot(
          phase: ConnectionPhase.disconnected,
          lastError: error,
        );
        throw error;
      }
    }

    _snapshot = _replaceSnapshot(
      phase: ConnectionPhase.starting,
      lastError: null,
    );
    await vpnBridge.start(configPath: record.configFile.path);
    AndroidVpnStatus finalStatus = status;
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      finalStatus = await vpnBridge.status();
      if (finalStatus.state == 'running') break;
      if ({
        'core_unavailable',
        'config_unavailable',
        'config_invalid',
        'permission_required',
        'start_failed',
      }.contains(finalStatus.state)) {
        break;
      }
    }
    if (finalStatus.state != 'running') {
      final error = _statusError(finalStatus);
      _activeSessionId = null;
      _connectedAt = null;
      _snapshot = _replaceSnapshot(
        phase: ConnectionPhase.failed,
        sessionId: null,
        runningProfile: null,
        connectedSinceMs: null,
        elapsedSecs: 0,
        lastError: error,
      );
      throw error;
    }

    _activeSessionId = 'android-${DateTime.now().millisecondsSinceEpoch}';
    _connectedAt = DateTime.now();
    _snapshot = _replaceSnapshot(
      phase: ConnectionPhase.connected,
      sessionId: _activeSessionId,
      runningProfile: record.summary,
      connectedSinceMs: _connectedAt!.millisecondsSinceEpoch,
      elapsedSecs: 0,
      lastError: null,
    );
    return _activeSessionId!;
  }

  @override
  Future<AppSnapshot> disconnect({String? sessionId}) async {
    if (_isAndroid && vpnBridge.isSupported) await vpnBridge.stop();
    _activeSessionId = null;
    _connectedAt = null;
    _snapshot = _replaceSnapshot(
      phase: ConnectionPhase.disconnected,
      sessionId: null,
      runningProfile: null,
      connectedSinceMs: null,
      elapsedSecs: 0,
      lastError: null,
    );
    return _snapshot;
  }

  @override
  Future<ImportPreview> previewImportFile(
    String filePath, {
    String? suggestedName,
  }) async {
    final file = File(filePath);
    if (!file.existsSync()) {
      throw ClientError(
        code: 'file_missing',
        stage: 'profile',
        retryable: false,
        userMessage: '找不到要导入的配置文件。',
      );
    }
    final name = suggestedName?.trim().isNotEmpty == true
        ? suggestedName!.trim()
        : p.basenameWithoutExtension(file.path);
    return _previewBytes(
      await file.readAsBytes(),
      suggestedName: name.isEmpty ? '本地配置' : name,
      sourceKind: 'local_file',
      sourceUrl: null,
    );
  }

  @override
  Future<ImportPreview> previewImportUrl(
    String rawUrl, {
    required bool allowHttp,
    String? suggestedName,
  }) async {
    final parsedUri = Uri.tryParse(rawUrl.trim());
    if (parsedUri == null ||
        (parsedUri.scheme != 'http' && parsedUri.scheme != 'https')) {
      throw ClientError(
        code: 'invalid_url',
        stage: 'profile',
        retryable: false,
        userMessage: '配置订阅地址必须使用 http 或 https。',
      );
    }
    if (parsedUri.scheme == 'http' && !allowHttp) {
      throw ClientError(
        code: 'http_consent_required',
        stage: 'profile',
        retryable: false,
        userMessage: '该订阅使用明文 HTTP，请确认后再导入。',
      );
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      var uri = parsedUri;
      late HttpClientResponse response;
      var redirectCount = 0;
      while (true) {
        final resolvedAddress = await _validateRemoteImportUri(uri);
        client.findProxy = (_) => 'DIRECT';
        client.connectionFactory = (requestUri, proxyHost, proxyPort) {
          if (proxyHost != null || proxyPort != null) {
            throw const SocketException('proxy connections are disabled');
          }
          // Pin the socket to the address validated immediately above. The
          // request still uses the original hostname for HTTP Host and TLS
          // certificate/SNI validation.
          return Socket.startConnect(resolvedAddress, requestUri.port);
        };
        final request = await client.getUrl(uri);
        request.followRedirects = false;
        request.maxRedirects = 0;
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        response = await request.close();
        if (!response.isRedirect) break;

        if (redirectCount >= 3) {
          throw ClientError(
            code: 'url_redirect_limit_exceeded',
            stage: 'profile',
            retryable: false,
            userMessage: '配置订阅跳转次数超过 3 次，已拒绝访问。',
          );
        }
        final location = response.headers.value(HttpHeaders.locationHeader);
        if (location == null || location.trim().isEmpty) {
          throw ClientError(
            code: 'invalid_url',
            stage: 'profile',
            retryable: false,
            userMessage: '配置订阅跳转缺少目标地址。',
          );
        }
        await response.drain<void>();
        final parsedLocation = Uri.tryParse(location.trim());
        if (parsedLocation == null) {
          throw ClientError(
            code: 'invalid_url',
            stage: 'profile',
            retryable: false,
            userMessage: '配置订阅跳转地址格式无效。',
          );
        }
        final nextUri = parsedLocation.isAbsolute
            ? parsedLocation
            : uri.resolve(location.trim());
        if (uri.scheme == 'https' && nextUri.scheme == 'http') {
          throw ClientError(
            code: 'url_https_downgrade',
            stage: 'profile',
            retryable: false,
            userMessage: '已阻止从 HTTPS 降级跳转到明文 HTTP。',
          );
        }
        uri = nextUri;
        redirectCount++;
      }

      final finalResponse = response;
      if (finalResponse.statusCode < 200 || finalResponse.statusCode >= 300) {
        throw ClientError(
          code: 'download_failed',
          stage: 'profile',
          retryable: true,
          userMessage: '配置订阅返回 HTTP ${finalResponse.statusCode}。',
        );
      }
      final contentType = finalResponse.headers.value(
        HttpHeaders.contentTypeHeader,
      );
      if (contentType?.toLowerCase().contains('text/html') == true) {
        throw ClientError(
          code: 'input_html_response',
          stage: 'profile',
          retryable: false,
          userMessage: '配置订阅返回了网页或登录页，而不是配置文件。',
        );
      }
      if (finalResponse.contentLength > 10 * 1024 * 1024) {
        throw ClientError(
          code: 'download_too_large',
          stage: 'profile',
          retryable: false,
          userMessage: '配置订阅超过 10 MB，已拒绝导入。',
        );
      }
      final bytes = await finalResponse.fold<List<int>>(<int>[], (all, chunk) {
        all.addAll(chunk);
        if (all.length > 10 * 1024 * 1024) {
          throw const FormatException('configuration too large');
        }
        return all;
      });
      final fallback = uri.pathSegments.isEmpty
          ? uri.host
          : uri.pathSegments.last.replaceFirst(RegExp(r'\.[^.]+$'), '');
      return await _previewBytes(
        bytes,
        suggestedName: suggestedName?.trim().isNotEmpty == true
            ? suggestedName!.trim()
            : (fallback.isEmpty ? '订阅配置' : fallback),
        sourceKind: 'remote_url',
        sourceUrl: uri.toString(),
      );
    } on ClientError {
      rethrow;
    } on FormatException {
      throw ClientError(
        code: 'download_too_large',
        stage: 'profile',
        retryable: false,
        userMessage: '配置订阅超过 10 MB，已拒绝导入。',
      );
    } catch (error) {
      throw ClientError(
        code: 'download_failed',
        stage: 'profile',
        retryable: true,
        userMessage: '下载配置订阅失败：$error',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<InternetAddress> _validateRemoteImportUri(Uri uri) async {
    if (uri.host.trim().isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw const ClientError(
        code: 'invalid_url',
        stage: 'profile',
        retryable: false,
        userMessage: '配置订阅地址必须包含有效的 HTTP 或 HTTPS 主机名。',
      );
    }
    if (uri.userInfo.isNotEmpty) {
      throw const ClientError(
        code: 'url_userinfo_forbidden',
        stage: 'profile',
        retryable: false,
        userMessage: '配置订阅地址不能包含用户名或密码。',
      );
    }

    final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.+$'), '');
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        host.endsWith('.internal')) {
      throw _ssrfBlockedError();
    }

    final literal = InternetAddress.tryParse(host);
    if (literal != null) {
      if (_isForbiddenRemoteAddress(literal)) {
        throw _ssrfBlockedError();
      }
      return literal;
    }

    late final List<InternetAddress> resolved;
    try {
      resolved = await InternetAddress.lookup(host);
    } on SocketException {
      throw const ClientError(
        code: 'invalid_url',
        stage: 'profile',
        retryable: true,
        userMessage: '无法解析配置订阅服务器的域名。',
      );
    }
    if (resolved.isEmpty || resolved.any(_isForbiddenRemoteAddress)) {
      throw _ssrfBlockedError();
    }
    return resolved.first;
  }

  ClientError _ssrfBlockedError() => const ClientError(
    code: 'url_ssrf_blocked',
    stage: 'profile',
    retryable: false,
    userMessage: '已拒绝访问本机、内网、链路本地或保留地址。',
  );

  bool _isForbiddenRemoteAddress(InternetAddress address) {
    final bytes = address.rawAddress;
    if (address.type == InternetAddressType.IPv4) {
      if (bytes.length != 4) return true;
      final a = bytes[0];
      final b = bytes[1];
      final c = bytes[2];
      return a == 0 ||
          a == 10 ||
          a == 127 ||
          (a == 169 && b == 254) ||
          (a == 172 && b >= 16 && b <= 31) ||
          (a == 192 && b == 168) ||
          (a == 100 && (b & 0xc0) == 64) ||
          (a == 192 && b == 0 && c == 0) ||
          (a == 198 && (b == 18 || b == 19)) ||
          a >= 224;
    }
    if (bytes.length != 16) return true;
    final isMappedV4 =
        bytes.sublist(0, 10).every((value) => value == 0) &&
        bytes[10] == 0xff &&
        bytes[11] == 0xff;
    if (isMappedV4) {
      return _isForbiddenRemoteAddress(
        InternetAddress.fromRawAddress(bytes.sublist(12)),
      );
    }
    final isUnspecified = bytes.every((value) => value == 0);
    final isLoopback =
        bytes.sublist(0, 15).every((value) => value == 0) && bytes[15] == 1;
    final isUniqueLocal = (bytes[0] & 0xfe) == 0xfc;
    final isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80;
    final isSiteLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0xc0;
    final isMulticast = bytes[0] == 0xff;
    return isUnspecified ||
        isLoopback ||
        isUniqueLocal ||
        isLinkLocal ||
        isSiteLocal ||
        isMulticast;
  }

  Future<ImportPreview> _previewBytes(
    List<int> bytes, {
    required String suggestedName,
    required String sourceKind,
    required String? sourceUrl,
    String? profileIdOverride,
  }) async {
    if (bytes.isEmpty) {
      throw ClientError(
        code: 'config_empty',
        stage: 'profile',
        retryable: false,
        userMessage: '配置文件为空。',
      );
    }
    final rawSha = sha256.convert(bytes).toString();
    final dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (error) {
      throw ClientError(
        code: 'config_invalid_json',
        stage: 'profile',
        retryable: false,
        userMessage: 'Android 版本目前只支持 sing-box JSON 配置：$error',
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw ClientError(
        code: 'config_invalid',
        stage: 'profile',
        retryable: false,
        userMessage: '配置根节点必须是 JSON 对象。',
      );
    }
    final config = _copyMap(decoded);
    final addedTun = _ensureTunInbound(config);
    final id = profileIdOverride ?? 'local-${rawSha.substring(0, 16)}';
    final summary = _buildSummary(
      config,
      id: id,
      name: suggestedName,
      sourceKind: sourceKind,
      sourceUrl: sourceUrl,
      rawSha256: rawSha,
      revision: _profiles[id]?.summary.revision ?? 1,
      active: _snapshot.activeProfileId == id,
      addedTun: addedTun,
    );
    final previewId =
        'preview-${DateTime.now().millisecondsSinceEpoch}-${++_previewCounter}';
    final preview = ImportPreview(
      previewId: previewId,
      suggestedName: suggestedName,
      sourceKind: sourceKind,
      sourceIsHttp: sourceUrl?.startsWith('http://') == true,
      rawSha256: rawSha,
      summary: summary,
      risks: summary.warnings,
      canStageRules: summary.canActivate,
    );
    _previews[previewId] = _PendingMobilePreview(
      preview: preview,
      config: config,
      sourceUrl: sourceUrl,
    );
    return preview;
  }

  Map<String, dynamic> _copyMap(Map<String, dynamic> source) =>
      jsonDecode(jsonEncode(source)) as Map<String, dynamic>;

  bool _ensureTunInbound(Map<String, dynamic> config) {
    final rawInbounds = config['inbounds'];
    final inbounds = rawInbounds is List
        ? rawInbounds
              .whereType<Map>()
              .map((entry) => Map<String, dynamic>.from(entry))
              .toList()
        : <Map<String, dynamic>>[];
    if (inbounds.any((inbound) => inbound['type'] == 'tun')) {
      config['inbounds'] = inbounds;
      return false;
    }
    inbounds.add(<String, dynamic>{
      'type': 'tun',
      'tag': 'chengliu-tun',
      'interface_name': 'chengliu',
      'address': ['172.19.0.1/30', 'fdfe:dcba:9876::1/126'],
      'auto_route': true,
      'strict_route': true,
      'stack': 'mixed',
    });
    config['inbounds'] = inbounds;
    return true;
  }

  ProfileSummary _buildSummary(
    Map<String, dynamic> config, {
    required String id,
    required String name,
    required String sourceKind,
    required String? sourceUrl,
    required String rawSha256,
    required int revision,
    required bool active,
    required bool addedTun,
  }) {
    final inbounds = _maps(config['inbounds']);
    final outbounds = _maps(config['outbounds']);
    final tun = inbounds.where((item) => item['type'] == 'tun').firstOrNull;
    final route = _asMap(config['route']);
    final dns = _asMap(config['dns']);
    final ruleSets = _maps(route['rule_set']);
    final httpClients = _maps(config['http_clients']);
    final selector = outbounds
        .where(
          (item) => item['type'] == 'selector' || item['type'] == 'urltest',
        )
        .firstOrNull;
    final selectorTag = selector?['tag'] as String?;
    final ignoredTypes = <String>{
      'direct',
      'block',
      'dns',
      'selector',
      'urltest',
      'fallback',
      'shadowtls',
    };
    final nodes = outbounds
        .where((item) {
          final type = item['type']?.toString() ?? '';
          return type.isNotEmpty && !ignoredTypes.contains(type);
        })
        .map((item) => item['tag']?.toString() ?? '')
        .where((tag) => tag.isNotEmpty)
        .toList(growable: false);
    final selectorMembers = (selector?['outbounds'] as List?)
        ?.map((item) => item.toString())
        .toList(growable: false);
    final defaultNode =
        selector?['default']?.toString() ??
        selectorMembers?.firstOrNull ??
        nodes.firstOrNull;
    final selectedNode = defaultNode ?? nodes.firstOrNull;
    final nodeSummaries = [
      for (final item in outbounds)
        if (nodes.contains(item['tag']?.toString()))
          NodeSummary(
            tag: item['tag'].toString(),
            protocol: item['type']?.toString() ?? '',
            transportSummary: _transportSummary(item),
            isDefault: item['tag']?.toString() == defaultNode,
            isSelected: item['tag']?.toString() == selectedNode,
            isActive: active && item['tag']?.toString() == selectedNode,
          ),
    ];
    final issues = <ValidationIssue>[];
    if (outbounds.isEmpty) {
      issues.add(
        const ValidationIssue(
          fieldPath: 'outbounds',
          blocking: true,
          message: '配置缺少 outbounds，无法建立代理连接。',
        ),
      );
    } else if (nodes.isEmpty) {
      issues.add(
        const ValidationIssue(
          fieldPath: 'outbounds',
          blocking: true,
          message: '配置没有可用的代理节点。',
        ),
      );
    }
    final warnings = <String>[];
    if (addedTun) warnings.add('配置未包含 TUN 入站，已添加 Android 安全默认值。');
    if (tun?['strict_route'] != true) {
      warnings.add('配置未开启 strict_route，Android 可能存在少量系统流量绕过。');
    }
    if (ruleSets.any((item) => item['type'] == 'remote')) {
      warnings.add('远程分流规则由 sing-box 在连接时下载，首次连接需要网络。');
    }
    final ruleSources = [
      for (final item in ruleSets)
        RuleSourceSummary(
          tag: item['tag']?.toString() ?? '',
          format: item['format']?.toString() ?? 'binary',
          isRemote: item['type']?.toString() == 'remote',
          isHttp: item['url']?.toString().startsWith('http://') == true,
          host: Uri.tryParse(item['url']?.toString() ?? '')?.host,
          urlRedacted: item['url']?.toString(),
          httpClient: item['http_client']?.toString(),
          canStageEquivalently: false,
          status: item['type']?.toString() == 'remote'
              ? 'remote_pending'
              : 'ready',
        ),
    ];
    final blocking = issues
        .where((issue) => issue.blocking)
        .toList(growable: false);
    return ProfileSummary(
      id: id,
      name: name,
      sourceKind: sourceKind,
      sourceHost: Uri.tryParse(sourceUrl ?? '')?.host,
      sourceIsHttp: sourceUrl?.startsWith('http://') == true,
      revision: revision,
      lastGoodRevision: _profiles[id]?.summary.revision,
      hasRollback: _profiles[id] != null,
      isActive: active,
      rawSha256: rawSha256,
      rulesReady: true,
      checkPassed: blocking.isEmpty,
      canActivate: blocking.isEmpty,
      hasHttpRules: ruleSources.any((rule) => rule.isHttp),
      nodeCount: nodeSummaries.length,
      ruleSetCount: ruleSets.length,
      routeRuleCount: _listLength(route['rules']),
      dnsServerCount: _listLength(dns['servers']),
      httpClientCount: httpClients.length,
      tunInterfaceName: tun?['interface_name']?.toString(),
      autoRoute: tun?['auto_route'] == true,
      strictRoute: tun?['strict_route'] == true,
      selectorTag: selectorTag,
      interruptExistConnections:
          selector?['interrupt_exist_connections'] == true,
      defaultNode: defaultNode,
      preferredNode: selectedNode,
      requiresNodeSelection: selector != null && selectedNode == null,
      nodes: nodeSummaries,
      ruleSources: ruleSources,
      strippedFields: const [],
      warnings: warnings,
      blockingIssues: blocking,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  List<Map<String, dynamic>> _maps(dynamic value) => value is List
      ? value
            .whereType<Map>()
            .map((item) => Map<String, dynamic>.from(item))
            .toList()
      : <Map<String, dynamic>>[];

  Map<String, dynamic> _asMap(dynamic value) =>
      value is Map ? Map<String, dynamic>.from(value) : <String, dynamic>{};

  int _listLength(dynamic value) => value is List ? value.length : 0;

  String _transportSummary(Map<String, dynamic> item) {
    final transport = _asMap(item['transport']);
    final type = transport['type']?.toString();
    if (type == null || type.isEmpty) return item['type']?.toString() ?? '';
    return '${item['type']} · $type';
  }

  @override
  Future<StageResult> stageRules(
    String previewId, {
    required String consentRawSha256,
    required bool consentHttpRules,
  }) async {
    final pending = _previews[previewId];
    if (pending == null) {
      throw ClientError(
        code: 'preview_expired',
        stage: 'profile',
        retryable: true,
        userMessage: '配置预览已过期，请重新导入。',
      );
    }
    if (pending.preview.rawSha256 != consentRawSha256) {
      throw ClientError(
        code: 'raw_hash_mismatch',
        stage: 'profile',
        retryable: false,
        userMessage: '配置内容已变化，请重新预览。',
      );
    }
    if (pending.preview.summary.hasHttpRules && !consentHttpRules) {
      throw ClientError(
        code: 'http_rules_consent_required',
        stage: 'profile',
        retryable: false,
        userMessage: '配置包含 HTTP 分流规则，需要明确同意后才能继续。',
      );
    }
    final count = pending.preview.summary.ruleSetCount;
    return StageResult(
      stagedId: previewId,
      previewId: previewId,
      rawSha256: pending.preview.rawSha256,
      stagedCount: count,
      totalCount: count,
      changedRules: const [],
      kernelCheckPassed: pending.preview.summary.checkPassed,
      kernelCheckMessage: 'Android libbox 会在启动前再次校验完整配置。',
      diffSummary: pending.preview.summary.warnings,
    );
  }

  @override
  Future<ProfileSummary> commitProfile(
    String stagedId, {
    required String profileName,
    int? expectedRevision,
    required bool activate,
  }) async {
    final pending = _previews[stagedId];
    if (pending == null) {
      throw ClientError(
        code: 'preview_expired',
        stage: 'profile',
        retryable: true,
        userMessage: '配置预览已过期，请重新导入。',
      );
    }
    final id = pending.preview.summary.id;
    final existing = _profiles[id];
    if (expectedRevision != null &&
        (existing == null || existing.summary.revision != expectedRevision)) {
      throw ClientError(
        code: 'revision_conflict',
        stage: 'profile',
        retryable: true,
        userMessage: '配置版本已变化，请刷新后重试。',
      );
    }
    final revision = existing == null ? 1 : existing.summary.revision + 1;
    final name = profileName.trim().isEmpty
        ? pending.preview.suggestedName
        : profileName.trim();
    final activeId = activate ? id : _snapshot.activeProfileId;
    final summary = _copyProfile(
      pending.preview.summary,
      name: name,
      revision: revision,
      lastGoodRevision: existing?.summary.revision,
      hasRollback: existing != null,
      isActive: activeId == id,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    final configFile =
        existing?.configFile ??
        File(p.join(_profilesDirectory.path, '$id.json'));
    await configFile.parent.create(recursive: true);
    await configFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(pending.config),
      flush: true,
    );
    _profiles[id] = _MobileProfileRecord(
      id: id,
      configFile: configFile,
      summary: summary,
      sourceUrl: pending.sourceUrl,
    );
    _setActiveProfile(activeId, persist: false);
    _previews.remove(stagedId);
    _snapshot = _replaceSnapshot(
      profiles: _activeSummaries(),
      activeProfileId: activeId,
      runningProfile: _snapshot.runningProfile,
    );
    await _persistProfiles();
    return _profiles[id]!.summary;
  }

  @override
  Future<ProfileSummary> savePreviewOnly(
    String previewId, {
    required String profileName,
  }) => commitProfile(previewId, profileName: profileName, activate: false);

  @override
  Future<ImportPreview> refreshProfilePreview(
    String profileId, {
    required bool allowHttp,
  }) async {
    final record = _profiles[profileId];
    if (record == null) {
      throw ClientError(
        code: 'profile_missing',
        stage: 'profile',
        retryable: false,
        userMessage: '未找到要刷新的配置。',
      );
    }
    return _previewBytes(
      await record.configFile.readAsBytes(),
      suggestedName: record.summary.name,
      sourceKind: record.summary.sourceKind,
      sourceUrl: record.sourceUrl,
      profileIdOverride: profileId,
    );
  }

  @override
  Future<ProfileSummary> renameProfile(String profileId, String newName) async {
    final record = _profiles[profileId];
    if (record == null) throw _profileMissing();
    final name = newName.trim();
    if (name.isEmpty) {
      throw ClientError(
        code: 'invalid_name',
        stage: 'profile',
        retryable: false,
        userMessage: '配置名称不能为空。',
      );
    }
    record.summary = _copyProfile(record.summary, name: name);
    _snapshot = _replaceSnapshot(profiles: _activeSummaries());
    await _persistProfiles();
    return record.summary;
  }

  @override
  Future<AppSnapshot> activateProfile(
    String profileId, {
    required bool disconnectIfConnected,
  }) async {
    if (!_profiles.containsKey(profileId)) throw _profileMissing();
    if (disconnectIfConnected && _snapshot.phase.isConnectedOrDegraded) {
      await disconnect(sessionId: _snapshot.sessionId);
    }
    _setActiveProfile(profileId);
    _snapshot = _replaceSnapshot(
      activeProfileId: profileId,
      profiles: _activeSummaries(),
    );
    await _persistProfiles();
    return _snapshot;
  }

  @override
  Future<ProfileSummary> rollbackProfile(
    String profileId, {
    int? expectedRevision,
    String? previousNode,
  }) async {
    final record = _profiles[profileId];
    if (record == null) throw _profileMissing();
    if (expectedRevision != null &&
        record.summary.revision != expectedRevision) {
      throw ClientError(
        code: 'revision_conflict',
        stage: 'profile',
        retryable: true,
        userMessage: '配置版本已变化，请刷新后重试。',
      );
    }
    // Mobile keeps one validated config file per profile. A refresh writes the
    // new file atomically, so rollback is represented as the current revision
    // until a future multi-version store is added.
    return record.summary;
  }

  @override
  Future<AppSnapshot> deleteProfile(String profileId) async {
    final record = _profiles[profileId];
    if (record == null) throw _profileMissing();
    if (_snapshot.activeProfileId == profileId &&
        _snapshot.phase.isConnectedOrDegraded) {
      await disconnect(sessionId: _snapshot.sessionId);
    }
    _profiles.remove(profileId);
    try {
      await record.configFile.delete();
    } catch (_) {}
    final activeId = _snapshot.activeProfileId == profileId
        ? null
        : _snapshot.activeProfileId;
    _setActiveProfile(activeId, persist: false);
    _snapshot = _replaceSnapshot(
      activeProfileId: activeId,
      profiles: _activeSummaries(),
    );
    await _persistProfiles();
    return _snapshot;
  }

  @override
  Future<AppSnapshot> selectNode({
    String? sessionId,
    required String groupTag,
    required String memberTag,
  }) async {
    final id = _snapshot.activeProfileId;
    final record = id == null ? null : _profiles[id];
    if (record == null) throw _profileMissing();
    final config = _copyMap(
      jsonDecode(await record.configFile.readAsString())
          as Map<String, dynamic>,
    );
    final outbounds = _maps(config['outbounds']);
    final selector = outbounds
        .where((item) => item['tag'] == groupTag)
        .firstOrNull;
    if (selector == null || selector['type'] != 'selector') {
      throw ClientError(
        code: 'node_group_missing',
        stage: 'profile',
        retryable: false,
        userMessage: '配置中没有可切换的节点组。',
      );
    }
    final members = (selector['outbounds'] as List?)?.map(
      (item) => item.toString(),
    );
    if (members == null || !members.contains(memberTag)) {
      throw ClientError(
        code: 'node_missing',
        stage: 'profile',
        retryable: false,
        userMessage: '所选节点不在当前节点组中。',
      );
    }
    selector['default'] = memberTag;
    await record.configFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(config),
      flush: true,
    );
    final summary = await _summaryForRecord(record, config: config);
    record.summary = _copyProfile(
      summary,
      revision: record.summary.revision + 1,
      isActive: record.summary.isActive,
    );
    _snapshot = _replaceSnapshot(profiles: _activeSummaries());
    await _persistProfiles();
    return _snapshot;
  }

  Future<ProfileSummary> _summaryForRecord(
    _MobileProfileRecord record, {
    Map<String, dynamic>? config,
  }) async {
    final decoded =
        config ??
        (jsonDecode(await record.configFile.readAsString())
            as Map<String, dynamic>);
    return _buildSummary(
      decoded,
      id: record.id,
      name: record.summary.name,
      sourceKind: record.summary.sourceKind,
      sourceUrl: record.sourceUrl,
      rawSha256: record.summary.rawSha256,
      revision: record.summary.revision,
      active: record.summary.isActive,
      addedTun: false,
    );
  }

  @override
  Future<AppSnapshot> clearLogs() async =>
      _replaceSnapshot(logs: const [], startupDiagnostics: const []);

  @override
  Future<ClearAllDataResult> clearAllData({bool clearCore = false}) async {
    await disconnect(sessionId: _snapshot.sessionId);
    for (final record in _profiles.values) {
      try {
        await record.configFile.delete();
      } catch (_) {}
    }
    _profiles.clear();
    _previews.clear();
    _setActiveProfile(null, persist: false);
    _snapshot = _replaceSnapshot(
      phase: ConnectionPhase.disconnected,
      activeProfileId: null,
      runningProfile: null,
      profiles: const [],
      sessionId: null,
      lastError: null,
    );
    try {
      await _indexFile.delete();
      await _preferencesFile.delete();
    } catch (_) {}
    return ClearAllDataResult(
      snapshot: _snapshot,
      hadPortalSession: false,
      portalRevoked: true,
    );
  }

  @override
  Future<AppSnapshot> cancelOperation(String operationId) =>
      disconnect(sessionId: _snapshot.sessionId);

  @override
  Future<AppSnapshot> resyncSession() => getSnapshot();

  @override
  Future<AppSnapshot> recheckRecovery() => getSnapshot();

  @override
  Future<CoreInfo> inspectCore() async {
    await getSnapshot();
    return _snapshot.core;
  }

  @override
  Future<CoreInfo> prepareCoreOnline() => _unsupported('在线安装代理核心');

  @override
  Future<CoreInfo> prepareCoreOffline(String zipPath) =>
      _unsupported('离线安装代理核心');

  @override
  Future<AppUpdateInfo> checkAppUpdate() async => _snapshot.appUpdate;

  @override
  Future<AppUpdateInfo> downloadAppUpdate() => _unsupported('应用更新');

  @override
  Future<String> launchAppUpdateInstaller() => _unsupported('应用更新安装');

  @override
  Future<String> openReleasePage() async =>
      'https://github.com/1823616178/sing-for-windows/releases';

  @override
  Future<String> exportSanitizedLogs() async => jsonEncode({
    'platform': platformLabel,
    'snapshot': _snapshotToJson(_snapshot),
  });

  ClientError _profileMissing() => const ClientError(
    code: 'profile_missing',
    stage: 'profile',
    retryable: false,
    userMessage: '未找到配置。',
  );

  void _setActiveProfile(String? id, {bool persist = true}) {
    for (final record in _profiles.values) {
      record.summary = _copyProfile(record.summary, isActive: record.id == id);
    }
    if (persist && _initialized) unawaited(_persistProfiles());
  }

  List<ProfileSummary> _activeSummaries() =>
      _profiles.values.map((record) => record.summary).toList(growable: false);

  AppSnapshot _replaceSnapshot({
    ConnectionPhase? phase,
    Object? sessionId = _keepSnapshotValue,
    Object? runningProfile = _keepSnapshotValue,
    Object? activeProfileId = _keepSnapshotValue,
    List<ProfileSummary>? profiles,
    CoreInfo? core,
    Object? lastError = _keepSnapshotValue,
    Object? connectedSinceMs = _keepSnapshotValue,
    int? elapsedSecs,
    UserPreferences? preferences,
    List<LogEntry>? logs,
    List<LogEntry>? startupDiagnostics,
    bool bumpSequence = true,
  }) {
    final nextSessionId = identical(sessionId, _keepSnapshotValue)
        ? _snapshot.sessionId
        : sessionId as String?;
    final nextRunningProfile = identical(runningProfile, _keepSnapshotValue)
        ? _snapshot.runningProfile
        : runningProfile as ProfileSummary?;
    final nextActiveProfileId = identical(activeProfileId, _keepSnapshotValue)
        ? _snapshot.activeProfileId
        : activeProfileId as String?;
    final nextLastError = identical(lastError, _keepSnapshotValue)
        ? _snapshot.lastError
        : lastError as ClientError?;
    final nextConnectedSinceMs = identical(connectedSinceMs, _keepSnapshotValue)
        ? _snapshot.connectedSinceMs
        : connectedSinceMs as int?;
    return AppSnapshot(
      seq: bumpSequence ? _snapshot.seq + 1 : _snapshot.seq,
      operationId: null,
      sessionId: nextSessionId,
      phase: phase ?? _snapshot.phase,
      reachability: _snapshot.reachability,
      core: core ?? _snapshot.core,
      activeProfileId: nextActiveProfileId,
      portalProfileId: _snapshot.portalProfileId,
      runningProfile: nextRunningProfile,
      profiles: profiles ?? _snapshot.profiles,
      activeGroup: nextRunningProfile?.selectorTag ?? _snapshot.activeGroup,
      activeNode: nextRunningProfile?.preferredNode ?? _snapshot.activeNode,
      preferredNode:
          nextRunningProfile?.preferredNode ?? _snapshot.preferredNode,
      activeProxyMode: ProxyMode.tun,
      activeRoutingMode: _snapshot.preferences.localProxyRoutingMode,
      activeLocalProxyPort: null,
      activeBypassLocalAddresses: null,
      activeIpRouting: (preferences ?? _snapshot.preferences).ipRouting,
      cleanupRequired: false,
      systemProxyActive: false,
      controlApiHealthy: (phase ?? _snapshot.phase).isConnectedOrDegraded,
      connectedSinceMs: nextConnectedSinceMs,
      elapsedSecs: elapsedSecs ?? _snapshot.elapsedSecs,
      downloadBps: null,
      uploadBps: null,
      trafficHistory: const [],
      logs: logs ?? _snapshot.logs,
      startupDiagnostics: startupDiagnostics ?? _snapshot.startupDiagnostics,
      lastError: nextLastError,
      recoveryItems: const [],
      recoveryCheckedAtMs: null,
      appVersion: _snapshot.appVersion,
      appUpdate: _snapshot.appUpdate,
      preferences: preferences ?? _snapshot.preferences,
      capabilities: _snapshot.capabilities,
    );
  }

  ProfileSummary _copyProfile(
    ProfileSummary profile, {
    String? name,
    int? revision,
    int? lastGoodRevision,
    bool? hasRollback,
    bool? isActive,
    int? updatedAtMs,
  }) => ProfileSummary(
    id: profile.id,
    name: name ?? profile.name,
    sourceKind: profile.sourceKind,
    sourceHost: profile.sourceHost,
    sourceIsHttp: profile.sourceIsHttp,
    revision: revision ?? profile.revision,
    lastGoodRevision: lastGoodRevision ?? profile.lastGoodRevision,
    hasRollback: hasRollback ?? profile.hasRollback,
    isActive: isActive ?? profile.isActive,
    rawSha256: profile.rawSha256,
    rulesReady: profile.rulesReady,
    checkPassed: profile.checkPassed,
    canActivate: profile.canActivate,
    hasHttpRules: profile.hasHttpRules,
    nodeCount: profile.nodeCount,
    ruleSetCount: profile.ruleSetCount,
    routeRuleCount: profile.routeRuleCount,
    dnsServerCount: profile.dnsServerCount,
    httpClientCount: profile.httpClientCount,
    tunInterfaceName: profile.tunInterfaceName,
    autoRoute: profile.autoRoute,
    strictRoute: profile.strictRoute,
    selectorTag: profile.selectorTag,
    interruptExistConnections: profile.interruptExistConnections,
    defaultNode: profile.defaultNode,
    preferredNode: profile.preferredNode,
    requiresNodeSelection: profile.requiresNodeSelection,
    nodes: profile.nodes,
    ruleSources: profile.ruleSources,
    strippedFields: profile.strippedFields,
    warnings: profile.warnings,
    blockingIssues: profile.blockingIssues,
    updatedAtMs: updatedAtMs ?? profile.updatedAtMs,
  );

  Map<String, dynamic> _profileToJson(ProfileSummary profile) => {
    'id': profile.id,
    'name': profile.name,
    'source_kind': profile.sourceKind,
    'source_host': profile.sourceHost,
    'source_is_http': profile.sourceIsHttp,
    'revision': profile.revision,
    'last_good_revision': profile.lastGoodRevision,
    'has_rollback': profile.hasRollback,
    'is_active': profile.isActive,
    'raw_sha256': profile.rawSha256,
    'rules_ready': profile.rulesReady,
    'check_passed': profile.checkPassed,
    'can_activate': profile.canActivate,
    'has_http_rules': profile.hasHttpRules,
    'node_count': profile.nodeCount,
    'rule_set_count': profile.ruleSetCount,
    'route_rule_count': profile.routeRuleCount,
    'dns_server_count': profile.dnsServerCount,
    'http_client_count': profile.httpClientCount,
    'tun_interface_name': profile.tunInterfaceName,
    'auto_route': profile.autoRoute,
    'strict_route': profile.strictRoute,
    'selector_tag': profile.selectorTag,
    'interrupt_exist_connections': profile.interruptExistConnections,
    'default_node': profile.defaultNode,
    'preferred_node': profile.preferredNode,
    'requires_node_selection': profile.requiresNodeSelection,
    'nodes': [
      for (final node in profile.nodes)
        {
          'tag': node.tag,
          'protocol': node.protocol,
          'transport_summary': node.transportSummary,
          'is_default': node.isDefault,
          'is_selected': node.isSelected,
          'is_active': node.isActive,
        },
    ],
    'rule_sources': [
      for (final rule in profile.ruleSources)
        {
          'tag': rule.tag,
          'format': rule.format,
          'is_remote': rule.isRemote,
          'is_http': rule.isHttp,
          'host': rule.host,
          'url_redacted': rule.urlRedacted,
          'http_client': rule.httpClient,
          'can_stage_equivalently': rule.canStageEquivalently,
          'sha256': rule.sha256,
          'size_bytes': rule.sizeBytes,
          'status': rule.status,
        },
    ],
    'stripped_fields': profile.strippedFields,
    'warnings': profile.warnings,
    'blocking_issues': [
      for (final issue in profile.blockingIssues)
        {
          'field_path': issue.fieldPath,
          'blocking': issue.blocking,
          'message': issue.message,
        },
    ],
    'updated_at_ms': profile.updatedAtMs,
  };

  Map<String, dynamic> _snapshotToJson(AppSnapshot snapshot) => {
    'seq': snapshot.seq,
    'session_id': snapshot.sessionId,
    'phase': _phaseWire(snapshot.phase),
    'reachability': snapshot.reachability.name,
    'core': {
      'target_version': snapshot.core.targetVersion,
      'target_arch': snapshot.core.targetArch,
      'installed': snapshot.core.installed,
      'verified': snapshot.core.verified,
      'bundled': snapshot.core.bundled,
      'exe_sha256': snapshot.core.exeSha256,
      'zip_sha256': snapshot.core.zipSha256,
      'source_url': snapshot.core.sourceUrl,
      'download_size_bytes': snapshot.core.downloadSizeBytes,
      'build_tags': snapshot.core.buildTags,
    },
    'active_profile_id': snapshot.activeProfileId,
    'running_profile': snapshot.runningProfile == null
        ? null
        : _profileToJson(snapshot.runningProfile!),
    'profiles': snapshot.profiles.map(_profileToJson).toList(),
    'active_group': snapshot.activeGroup,
    'active_node': snapshot.activeNode,
    'preferred_node': snapshot.preferredNode,
    'active_proxy_mode': snapshot.activeProxyMode?.wire,
    'active_routing_mode': snapshot.activeRoutingMode?.wire,
    'active_ip_routing': snapshot.activeIpRouting?.toJson(),
    'control_api_healthy': snapshot.controlApiHealthy,
    'connected_since_ms': snapshot.connectedSinceMs,
    'elapsed_secs': snapshot.elapsedSecs,
    'cleanup_required': snapshot.cleanupRequired,
    'system_proxy_active': snapshot.systemProxyActive,
    'logs': const [],
    'startup_diagnostics': const [],
    'recovery_items': const [],
    'app_version': snapshot.appVersion,
    'app_update': {
      'current_version': snapshot.appUpdate.currentVersion,
      'status': snapshot.appUpdate.status.name,
      'checked_at_ms': snapshot.appUpdate.checkedAtMs,
      'latest_version': snapshot.appUpdate.latestVersion,
      'release_tag': snapshot.appUpdate.releaseTag,
      'release_name': snapshot.appUpdate.releaseName,
      'release_notes': snapshot.appUpdate.releaseNotes,
      'published_at': snapshot.appUpdate.publishedAt,
      'release_page_url': snapshot.appUpdate.releasePageUrl,
      'asset_name': snapshot.appUpdate.assetName,
      'asset_download_url': snapshot.appUpdate.assetDownloadUrl,
      'asset_size_bytes': snapshot.appUpdate.assetSizeBytes,
      'asset_sha256': snapshot.appUpdate.assetSha256,
      'downloaded_path': snapshot.appUpdate.downloadedPath,
      'message': snapshot.appUpdate.message,
    },
    'preferences': snapshot.preferences.toJson(),
    'capabilities': {
      'supports_tun': snapshot.capabilities.supportsTun,
      'supports_local_proxy': snapshot.capabilities.supportsLocalProxy,
      'supports_live_select': snapshot.capabilities.supportsLiveSelect,
      'supports_traffic': snapshot.capabilities.supportsTraffic,
      'can_install_core': snapshot.capabilities.canInstallCore,
      'supports_tray': snapshot.capabilities.supportsTray,
      'tun_service_installed': snapshot.capabilities.tunServiceInstalled,
    },
  };

  String _phaseWire(ConnectionPhase phase) => switch (phase) {
    ConnectionPhase.missingCore => 'missing_core',
    ConnectionPhase.missingProfile => 'missing_profile',
    ConnectionPhase.profileNeedsReview => 'profile_needs_review',
    ConnectionPhase.disconnected => 'disconnected',
    ConnectionPhase.preparing => 'preparing',
    ConnectionPhase.awaitingElevation => 'awaiting_elevation',
    ConnectionPhase.starting => 'starting',
    ConnectionPhase.connected => 'connected',
    ConnectionPhase.controlApiLost => 'control_api_lost',
    ConnectionPhase.disconnecting => 'disconnecting',
    ConnectionPhase.failed => 'failed',
    ConnectionPhase.recoveryPending => 'recovery_pending',
  };

  // Portal account flows are implemented by the Windows Rust backend. Mobile
  // can import the resulting JSON config, while server-side account sessions
  // remain explicit failures instead of silently calling desktop APIs.
  @override
  Future<DnsWhitelist> portalDnsWhitelist(String id, {DnsWhitelist? update}) =>
      _unsupported('账号 DNS 白名单');
  @override
  Stream<PortalActivity> portalActivity(String id) => const Stream.empty();
  @override
  Future<Map<String, dynamic>> portalLink(
    String id,
    String operation,
    int days,
    int? maxAccess, {
    String? routing,
  }) => _unsupported('账号链接管理');
  @override
  Future<Map<String, dynamic>> portalStatistics(String id, int days) =>
      _unsupported('账号统计');
  @override
  Future<List<NodeMeasurement>> probeNodes(
    String sessionId,
    List<String> members,
  ) => _unsupported('节点测速');
  @override
  Future<String> portalInvitation(String baseUrl) => _unsupported('账号邀请');
  @override
  Future<bool> portalLogout(String profileId) => _unsupported('账号退出');
  @override
  Future<List<PortalDevice>> portalDevices(String profileId) =>
      _unsupported('设备管理');
  @override
  Future<void> portalRevokeDevice(String profileId, String deviceId) =>
      _unsupported('设备管理');
  @override
  Future<PortalHistory> portalTraffic(String profileId, int days) =>
      _unsupported('账号流量');
  @override
  Future<PortalOverview> portalOverview(String profileId) =>
      _unsupported('账号概览');
  @override
  Future<PortalOverview> portalReadiness(String profileId) =>
      _unsupported('账号状态');
  @override
  Future<PortalAnnouncementList> portalPublicAnnouncements(String baseUrl) =>
      _unsupported('公告');
  @override
  Future<PortalAnnouncementList> portalAnnouncements(String profileId) =>
      _unsupported('公告');
  @override
  Future<int> portalMarkAnnouncementsRead(
    String profileId, {
    List<String> ids = const [],
    bool all = false,
  }) => _unsupported('公告');
  @override
  Future<PortalLoginStep> resumePortalLogin(String waitingId, String? server) =>
      _unsupported('账号登录');
  @override
  Future<PortalUpdate> syncPortalConfig(String profileId, int revision) =>
      _unsupported('账号配置同步');
  @override
  Future<void> portalPassword(String id, String old, String next) =>
      _unsupported('账号密码');
  @override
  Future<void> portalProfile(String id, String display) => _unsupported('账号资料');
  @override
  Future<void> portalRotate(String id, String password) => _unsupported('账号轮换');
  @override
  Future<String> portalHealth(String base) => _unsupported('账号服务器检查');
  @override
  Future<bool> portalRegister({
    required String baseUrl,
    required String userName,
    required String password,
    required String displayName,
    required String invite,
  }) => _unsupported('账号注册');
  @override
  Future<PortalLoginStep> previewPortalLogin({
    required String baseUrl,
    required String userName,
    required String password,
    String? profileId,
    String? server,
    String? routing,
  }) => _unsupported('账号登录');
  @override
  Future<bool> discardPortalLogin(String candidateId) => _unsupported('账号登录');
  @override
  Future<bool> cleanupUnusedPortalLogins() async => true;
  @override
  Future<ImportPreview> previewPortalScope(String profileId, String? server) =>
      _unsupported('账号分流');
  @override
  Future<ImportPreview> previewPortalRouting(
    String profileId, {
    String? routing,
  }) => _unsupported('账号分流');
}

class _MobileProfileRecord {
  _MobileProfileRecord({
    required this.id,
    required this.configFile,
    required this.summary,
    required this.sourceUrl,
  });

  final String id;
  final File configFile;
  ProfileSummary summary;
  final String? sourceUrl;
}

class _PendingMobilePreview {
  _PendingMobilePreview({
    required this.preview,
    required this.config,
    required this.sourceUrl,
  });

  final ImportPreview preview;
  final Map<String, dynamic> config;
  final String? sourceUrl;
}
