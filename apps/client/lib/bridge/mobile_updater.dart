import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../models/client_models.dart';

const defaultMobileUpdateRepoUrl =
    'https://api.github.com/repos/1823616178/sing-for-windows';
const _maxReleaseJsonBytes = 2 * 1024 * 1024;
const _maxChecksumsBytes = 256 * 1024;
const _maxApkBytes = 256 * 1024 * 1024;
const _apkZipMagic = <int>[0x50, 0x4B, 0x03, 0x04];

/// GitHub Releases update checker and SHA-256 verified APK downloader for Android.
class MobileUpdater {
  MobileUpdater({
    this.repoApiBaseUrl = defaultMobileUpdateRepoUrl,
    this.allowHttpForTests = false,
  });

  final String repoApiBaseUrl;
  final bool allowHttpForTests;

  Future<AppUpdateInfo> checkUpdate({
    required String currentVersion,
    required Directory updatesDir,
    List<String> supportedAbis = const ['arm64-v8a'],
  }) async {
    final currentParsed = _Semver.parse(currentVersion);
    if (currentParsed == null) {
      throw const ClientError(
        code: 'internal',
        stage: 'update',
        retryable: false,
        userMessage: '当前客户端版本号格式无效',
      );
    }
    final checkedAtMs = DateTime.now().millisecondsSinceEpoch;
    final repoBase = repoApiBaseUrl.replaceFirst(RegExp(r'/+$'), '');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final release = await _fetchLatestRelease(
        client,
        currentVersion,
        '$repoBase/releases/latest',
        '$repoBase/releases',
      );
      if (release == null) {
        return AppUpdateInfo(
          currentVersion: currentVersion,
          status: UpdateCheckStatus.upToDate,
          checkedAtMs: checkedAtMs,
          message: '当前已是最新版本（仓库尚无公开发布包）',
        );
      }

      final tagName = (release['tag_name'] as String? ?? '').trim();
      final latestParsed = _Semver.parse(tagName);
      if (latestParsed == null) {
        throw const ClientError(
          code: 'update_check_failed',
          stage: 'update',
          retryable: true,
          userMessage: '远端发布标签不是可识别的版本号',
        );
      }

      final latestCanonical = latestParsed.canonical;
      final hasUpdate = latestParsed.compareTo(currentParsed) > 0;
      final htmlUrl = (release['html_url'] as String? ?? '').trim();
      final releasePageUrl = _isAllowedUpdateUrl(htmlUrl)
          ? htmlUrl
          : '$defaultReleasePageUrl/tag/$tagName';

      final assets = ((release['assets'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList(growable: false);
      final apkAsset = selectAndroidApkAsset(assets, supportedAbis);
      final assetName = apkAsset == null
          ? null
          : _sanitizeApkFileName(apkAsset['name']?.toString() ?? '');
      final rawDownloadUrl = apkAsset?['browser_download_url']?.toString() ?? '';
      final assetDownloadUrl = _isAllowedUpdateUrl(rawDownloadUrl)
          ? rawDownloadUrl
          : null;
      final assetSize = (apkAsset?['size'] as num?)?.toInt();

      String? assetSha256 = _extractDigestSha256(apkAsset?['digest']?.toString());
      if (hasUpdate && assetSha256 == null && assetName != null) {
        final checksumAsset = _findAndroidChecksumsAsset(assets);
        final sumUrl = checksumAsset?['browser_download_url']?.toString() ?? '';
        if (_isAllowedUpdateUrl(sumUrl)) {
          try {
            final text = await _fetchSmallText(
              client,
              currentVersion,
              sumUrl,
              _maxChecksumsBytes,
            );
            assetSha256 = parseSha256ForAsset(text, assetName);
          } catch (_) {}
        }
      }

      var status = hasUpdate
          ? UpdateCheckStatus.updateAvailable
          : UpdateCheckStatus.upToDate;
      String? downloadedPath;
      if (hasUpdate && assetName != null && assetSha256 != null) {
        final candidate = File(p.join(updatesDir.path, assetName));
        if (candidate.existsSync() &&
            await _verifyApkFile(candidate, assetSha256)) {
          status = UpdateCheckStatus.downloaded;
          downloadedPath = candidate.path;
        }
      }

      final message = switch (status) {
        UpdateCheckStatus.downloaded =>
          '新版本 v$latestCanonical 安装包已下载完成，点击即可安装',
        UpdateCheckStatus.updateAvailable when assetSha256 == null =>
          '发现新版本 v$latestCanonical，但缺少安全校验信息（SHA-256），请前往发布页手动下载',
        UpdateCheckStatus.updateAvailable when assetDownloadUrl != null =>
          '发现新版本 v$latestCanonical，可一键下载 APK 安装包升级',
        UpdateCheckStatus.updateAvailable =>
          '发现新版本 v$latestCanonical，请前往发布页手动下载',
        _ => '当前 v$currentVersion 已是最新版本',
      };

      final notes = _sanitizeReleaseNotes(release['body']?.toString() ?? '');
      final releaseName = (release['name']?.toString() ?? '').trim();
      final publishedAt = (release['published_at']?.toString() ?? '').trim();

      return AppUpdateInfo(
        currentVersion: currentVersion,
        status: status,
        checkedAtMs: checkedAtMs,
        latestVersion: latestCanonical,
        releaseTag: tagName,
        releaseName: releaseName.isEmpty ? null : releaseName,
        releaseNotes: notes,
        publishedAt: publishedAt.isEmpty ? null : publishedAt,
        releasePageUrl: releasePageUrl,
        assetName: assetName,
        assetDownloadUrl: assetSha256 != null ? assetDownloadUrl : null,
        assetSizeBytes: (assetSize != null && assetSize > 0) ? assetSize : null,
        assetSha256: assetSha256,
        downloadedPath: downloadedPath,
        message: message,
      );
    } on ClientError {
      rethrow;
    } catch (_) {
      throw const ClientError(
        code: 'update_check_failed',
        stage: 'update',
        retryable: true,
        userMessage: '无法连接 GitHub 更新服务器，请检查网络连接',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<AppUpdateInfo> downloadUpdate({
    required AppUpdateInfo info,
    required Directory updatesDir,
    void Function(int bytesDone, int? bytesTotal)? onProgress,
  }) async {
    if (info.status != UpdateCheckStatus.updateAvailable &&
        info.status != UpdateCheckStatus.downloaded) {
      throw const ClientError(
        code: 'update_check_failed',
        stage: 'update',
        retryable: false,
        userMessage: '当前没有可下载的新版本，请先检查更新',
      );
    }
    final expectedSha = info.assetSha256;
    if (expectedSha == null || !_isValidSha256(expectedSha)) {
      throw const ClientError(
        code: 'update_integrity_failed',
        stage: 'update',
        retryable: false,
        userMessage: '发布元数据缺少有效的 SHA-256，已拒绝下载更新',
      );
    }
    final url = info.assetDownloadUrl;
    final assetName = _sanitizeApkFileName(info.assetName ?? '');
    if (url == null || !_isAllowedUpdateUrl(url) || assetName == null) {
      throw const ClientError(
        code: 'update_check_failed',
        stage: 'update',
        retryable: false,
        userMessage: '该版本未附带适用于当前设备的 Android APK，请前往发布页手动下载',
      );
    }

    await updatesDir.create(recursive: true);
    final destFile = File(p.join(updatesDir.path, assetName));
    if (destFile.existsSync() &&
        await _verifyApkFile(destFile, expectedSha)) {
      return AppUpdateInfo(
        currentVersion: info.currentVersion,
        status: UpdateCheckStatus.downloaded,
        checkedAtMs: info.checkedAtMs,
        latestVersion: info.latestVersion,
        releaseTag: info.releaseTag,
        releaseName: info.releaseName,
        releaseNotes: info.releaseNotes,
        publishedAt: info.publishedAt,
        releasePageUrl: info.releasePageUrl,
        assetName: info.assetName,
        assetDownloadUrl: info.assetDownloadUrl,
        assetSizeBytes: info.assetSizeBytes,
        assetSha256: info.assetSha256,
        downloadedPath: destFile.path,
        message: '新版本 v${info.latestVersion ?? ''} 安装包已下载完成，点击即可安装',
      );
    }

    final partFile = File('${destFile.path}.part');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 20));
      request.headers.set(
        HttpHeaders.userAgentHeader,
        'Chengliu/${info.currentVersion}',
      );
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw ClientError(
          code: 'update_download_failed',
          stage: 'update',
          retryable: true,
          userMessage: '下载更新失败（HTTP ${response.statusCode}）',
        );
      }
      final totalBytes = response.contentLength > 0
          ? response.contentLength
          : info.assetSizeBytes;
      if (totalBytes != null && totalBytes > _maxApkBytes) {
        throw const ClientError(
          code: 'update_integrity_failed',
          stage: 'update',
          retryable: false,
          userMessage: '安装包体积超过安全上限，已中止下载',
        );
      }

      final sink = partFile.openWrite();
      var done = 0;
      var lastReported = 0;
      try {
        await for (final chunk in response.timeout(
          const Duration(seconds: 45),
        )) {
          done += chunk.length;
          if (done > _maxApkBytes) {
            throw const ClientError(
              code: 'update_integrity_failed',
              stage: 'update',
              retryable: false,
              userMessage: '安装包体积超过安全上限，已中止下载',
            );
          }
          sink.add(chunk);
          if (done - lastReported >= 128 * 1024) {
            lastReported = done;
            onProgress?.call(done, totalBytes);
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      onProgress?.call(done, totalBytes);

      if (!await _verifyApkFile(partFile, expectedSha)) {
        try {
          await partFile.delete();
        } catch (_) {}
        throw const ClientError(
          code: 'update_integrity_failed',
          stage: 'update',
          retryable: false,
          userMessage: '安装包 SHA-256 校验未通过或文件格式无效，已删除',
        );
      }
      if (destFile.existsSync()) {
        await destFile.delete();
      }
      await partFile.rename(destFile.path);

      return AppUpdateInfo(
        currentVersion: info.currentVersion,
        status: UpdateCheckStatus.downloaded,
        checkedAtMs: info.checkedAtMs,
        latestVersion: info.latestVersion,
        releaseTag: info.releaseTag,
        releaseName: info.releaseName,
        releaseNotes: info.releaseNotes,
        publishedAt: info.publishedAt,
        releasePageUrl: info.releasePageUrl,
        assetName: info.assetName,
        assetDownloadUrl: info.assetDownloadUrl,
        assetSizeBytes: info.assetSizeBytes ?? done,
        assetSha256: info.assetSha256,
        downloadedPath: destFile.path,
        message: '新版本 v${info.latestVersion ?? ''} 安装包已下载完成，点击即可安装',
      );
    } on ClientError {
      rethrow;
    } catch (_) {
      try {
        if (partFile.existsSync()) await partFile.delete();
      } catch (_) {}
      throw const ClientError(
        code: 'update_download_failed',
        stage: 'update',
        retryable: true,
        userMessage: '下载更新安装包失败，请检查网络后重试',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>?> _fetchLatestRelease(
    HttpClient client,
    String currentVersion,
    String latestUrl,
    String listUrl,
  ) async {
    final res = await _getJsonBytes(client, currentVersion, latestUrl);
    if (res.statusCode == 404) {
      final listRes = await _getJsonBytes(client, currentVersion, listUrl);
      if (listRes.statusCode == 404) return null;
      if (listRes.statusCode < 200 || listRes.statusCode >= 300) {
        throw ClientError(
          code: 'update_check_failed',
          stage: 'update',
          retryable: true,
          userMessage: '更新服务器返回异常状态码 (${listRes.statusCode})',
        );
      }
      final list = jsonDecode(utf8.decode(listRes.body));
      if (list is! List) return null;
      _Semver? bestVer;
      Map<String, dynamic>? bestRel;
      for (final item in list.whereType<Map>()) {
        final rel = Map<String, dynamic>.from(item);
        if (rel['draft'] == true || rel['prerelease'] == true) continue;
        final ver = _Semver.parse(rel['tag_name']?.toString() ?? '');
        if (ver == null) continue;
        if (bestVer == null || ver.compareTo(bestVer) > 0) {
          bestVer = ver;
          bestRel = rel;
        }
      }
      return bestRel;
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ClientError(
        code: 'update_check_failed',
        stage: 'update',
        retryable: true,
        userMessage: '更新服务器返回异常状态码 (${res.statusCode})',
      );
    }
    final decoded = jsonDecode(utf8.decode(res.body));
    if (decoded is! Map) return null;
    final rel = Map<String, dynamic>.from(decoded);
    if (rel['draft'] == true || rel['prerelease'] == true) return null;
    return rel;
  }

  Future<({int statusCode, List<int> body})> _getJsonBytes(
    HttpClient client,
    String currentVersion,
    String url,
  ) async {
    final request = await client
        .getUrl(Uri.parse(url))
        .timeout(const Duration(seconds: 15));
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    request.headers.set(HttpHeaders.userAgentHeader, 'Chengliu/$currentVersion');
    final response = await request.close().timeout(const Duration(seconds: 15));
    final bytes = <int>[];
    await for (final chunk in response.timeout(const Duration(seconds: 15))) {
      if (bytes.length + chunk.length > _maxReleaseJsonBytes) {
        throw const ClientError(
          code: 'update_check_failed',
          stage: 'update',
          retryable: false,
          userMessage: '更新元数据响应过大',
        );
      }
      bytes.addAll(chunk);
    }
    return (statusCode: response.statusCode, body: bytes);
  }

  Future<String> _fetchSmallText(
    HttpClient client,
    String currentVersion,
    String url,
    int maxBytes,
  ) async {
    final request = await client
        .getUrl(Uri.parse(url))
        .timeout(const Duration(seconds: 15));
    request.headers.set(HttpHeaders.userAgentHeader, 'Chengliu/$currentVersion');
    final response = await request.close().timeout(const Duration(seconds: 15));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw const HttpException('checksums unavailable');
    }
    final bytes = <int>[];
    await for (final chunk in response.timeout(const Duration(seconds: 15))) {
      if (bytes.length + chunk.length > maxBytes) {
        throw const FormatException('checksums too large');
      }
      bytes.addAll(chunk);
    }
    return utf8.decode(bytes);
  }

  bool _isAllowedUpdateUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.host.isEmpty) return false;
    if (uri.scheme == 'https') return true;
    return allowHttpForTests && uri.scheme == 'http';
  }

  Future<bool> _verifyApkFile(File file, String expectedSha256) async {
    try {
      final raf = await file.open();
      try {
        final header = await raf.read(4);
        if (header.length < 4) return false;
        for (var i = 0; i < 4; i++) {
          if (header[i] != _apkZipMagic[i]) return false;
        }
      } finally {
        await raf.close();
      }
      final digest = await sha256.bind(file.openRead()).first;
      return digest.toString().toLowerCase() == expectedSha256.toLowerCase();
    } catch (_) {
      return false;
    }
  }

  static Map<String, dynamic>? selectAndroidApkAsset(
    List<Map<String, dynamic>> assets,
    List<String> supportedAbis,
  ) {
    final apks = assets
        .where((a) => (a['name']?.toString() ?? '').toLowerCase().endsWith('.apk'))
        .toList(growable: false);
    if (apks.isEmpty) return null;

    for (final abi in supportedAbis) {
      final marker = abi.toLowerCase();
      final match = apks
          .where((a) => (a['name']?.toString() ?? '').toLowerCase().contains(marker))
          .firstOrNull;
      if (match != null) return match;
    }

    final universal = apks
        .where((a) => (a['name']?.toString() ?? '').toLowerCase().contains('universal'))
        .firstOrNull;
    if (universal != null) return universal;

    return apks
        .where((a) {
          final lower = (a['name']?.toString() ?? '').toLowerCase();
          return !lower.contains('arm64') &&
              !lower.contains('armeabi') &&
              !lower.contains('x86');
        })
        .firstOrNull;
  }

  static Map<String, dynamic>? _findAndroidChecksumsAsset(
    List<Map<String, dynamic>> assets,
  ) {
    return assets
            .where((a) {
              final lower = (a['name']?.toString() ?? '').toLowerCase();
              return lower.contains('android') && lower.contains('sha256');
            })
            .firstOrNull ??
        assets.where((a) {
          final lower = (a['name']?.toString() ?? '').toLowerCase();
          return lower == 'sha256sums.txt' ||
              lower == 'sha256sums' ||
              lower.endsWith('.sha256');
        }).firstOrNull;
  }

  static String? parseSha256ForAsset(String content, String assetName) {
    final target = assetName.trim().toLowerCase();
    final lines = const LineSplitter().convert(content);
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      final parts = trimmed.split(RegExp(r'\s+'));
      if (parts.isEmpty) continue;
      final hash = parts.first;
      final rawName = parts.length > 1 ? parts[1] : '';
      final fname = rawName
          .replaceFirst(RegExp(r'^\*'), '')
          .split(RegExp(r'[/\\]'))
          .last
          .toLowerCase();
      if (_isValidSha256(hash) &&
          (fname == target || (fname.isEmpty && lines.length == 1))) {
        return hash.toLowerCase();
      }
    }
    return null;
  }

  static String? _extractDigestSha256(String? digest) {
    if (digest == null) return null;
    const prefix = 'sha256:';
    if (!digest.toLowerCase().startsWith(prefix)) return null;
    final hash = digest.substring(prefix.length).trim();
    return _isValidSha256(hash) ? hash.toLowerCase() : null;
  }

  static bool _isValidSha256(String raw) =>
      raw.length == 64 && RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(raw);

  static String? _sanitizeApkFileName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty ||
        trimmed.contains('/') ||
        trimmed.contains('\\') ||
        trimmed.contains('..') ||
        !trimmed.toLowerCase().endsWith('.apk')) {
      return null;
    }
    if (!RegExp(r'^[a-zA-Z0-9._-]+\.apk$').hasMatch(trimmed)) return null;
    return trimmed;
  }

  static String? _sanitizeReleaseNotes(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final cleaned = trimmed.replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '');
    if (cleaned.length <= 4000) return cleaned;
    return '${cleaned.substring(0, 4000)}\n…';
  }
}

class _Semver implements Comparable<_Semver> {
  const _Semver(this.numbers, this.prerelease);

  final List<int> numbers;
  final String? prerelease;

  String get canonical {
    final base = numbers.join('.');
    return prerelease == null ? base : '$base-$prerelease';
  }

  static _Semver? parse(String raw) {
    var text = raw.trim();
    if (text.startsWith('v') || text.startsWith('V')) {
      text = text.substring(1);
    }
    text = text.split('+').first;
    final dashIdx = text.indexOf('-');
    final core = dashIdx >= 0 ? text.substring(0, dashIdx) : text;
    final pre = dashIdx >= 0 ? text.substring(dashIdx + 1).trim() : '';
    if (core.isEmpty) return null;
    final nums = <int>[];
    for (final part in core.split('.')) {
      final parsed = int.tryParse(part);
      if (parsed == null || parsed < 0) return null;
      nums.add(parsed);
    }
    return _Semver(nums, pre.isEmpty ? null : pre.toLowerCase());
  }

  @override
  int compareTo(_Semver other) {
    final maxLen = numbers.length > other.numbers.length
        ? numbers.length
        : other.numbers.length;
    for (var i = 0; i < maxLen; i++) {
      final a = i < numbers.length ? numbers[i] : 0;
      final b = i < other.numbers.length ? other.numbers[i] : 0;
      if (a != b) return a.compareTo(b);
    }
    if (prerelease == null && other.prerelease == null) return 0;
    if (prerelease == null) return 1;
    if (other.prerelease == null) return -1;
    return prerelease!.compareTo(other.prerelease!);
  }
}
