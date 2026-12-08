import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'capsule_media_cache_settings.dart';

const _officialSite = String.fromEnvironment(
  'CLARA_OFFICIAL_SITE',
  defaultValue: 'https://clara.itcp.site/',
);
const _githubRepository = 'https://github.com/ccoke/clara/';
const _releaseRedirectHosts = {
  'github.com',
  'github-releases.githubusercontent.com',
  'release-assets.githubusercontent.com',
  'objects.githubusercontent.com',
};
const _aboutChannel = MethodChannel('clara/about');
const _browserChannel = MethodChannel('clara/sharing');
typedef _Release = ({
  String version,
  int code,
  String notes,
  String file,
  int size,
  String sha256,
});

class AboutClaraPage extends StatefulWidget {
  const AboutClaraPage({super.key, this.site, this.releaseRepository});

  final Uri? site;
  final Uri? releaseRepository;

  @override
  State<AboutClaraPage> createState() => _AboutClaraPageState();
}

class _AboutClaraPageState extends State<AboutClaraPage> {
  Uri get _site => widget.site ?? Uri.parse(_officialSite);
  Uri get _repository =>
      widget.releaseRepository ?? Uri.parse(_githubRepository);
  String? _version;
  int? _versionCode;
  String? _updateStatus;
  bool _loadingVersion = true;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadVersion());
  }

  Future<void> _loadVersion() async {
    try {
      final info = await _aboutChannel.invokeMapMethod<String, Object?>(
        'installedVersion',
      );
      _version = info?['version'] as String?;
      _versionCode = info?['versionCode'] as int?;
    } on PlatformException {
      // The page can still open the official website.
    } on MissingPluginException {
      // The Android version bridge is unavailable on other platforms.
    } finally {
      if (mounted) setState(() => _loadingVersion = false);
    }
  }

  Future<void> _openSite(Uri uri) async {
    try {
      await _browserChannel.invokeMethod<void>('openGuestLink', uri.toString());
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('无法打开浏览器'),
          action: SnackBarAction(
            label: '复制链接',
            onPressed: () => Clipboard.setData(ClipboardData(text: '$uri')),
          ),
        ),
      );
    }
  }

  bool _trustedReleaseUrl(Uri url) {
    if (url.userInfo.isNotEmpty) return false;
    if (url.scheme == 'https' &&
        url.port == 443 &&
        _releaseRedirectHosts.contains(url.host)) {
      return true;
    }
    final testRepository = widget.releaseRepository;
    return testRepository != null &&
        url.scheme == 'http' &&
        const {'127.0.0.1', '::1', 'localhost'}.contains(url.host) &&
        url.origin == testRepository.origin;
  }

  Future<HttpClientResponse> _openReleaseAsset(
    HttpClient client,
    Uri url,
    Duration timeout,
  ) async {
    for (var remaining = 5; remaining >= 0; remaining--) {
      if (!_trustedReleaseUrl(url)) {
        throw const HttpException('Untrusted release URL');
      }
      final request = await client.getUrl(url).timeout(timeout);
      request.followRedirects = false;
      final response = await request.close().timeout(timeout);
      if (!response.isRedirect) return response;
      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.drain<void>().timeout(timeout);
      if (location == null) break;
      url = url.resolve(location);
    }
    throw const HttpException('Invalid release redirect');
  }

  Future<_Release?> _latestRelease() async {
    const timeout = Duration(seconds: 8);
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final response = await _openReleaseAsset(
        client,
        _repository.resolve('releases/latest/download/latest.json'),
        timeout,
      );
      if (response.statusCode == HttpStatus.notFound) return null;
      if (response.statusCode != HttpStatus.ok) {
        throw const HttpException('Release manifest unavailable');
      }
      final body = await response
          .fold<List<int>>(<int>[], (bytes, chunk) {
            if (bytes.length + chunk.length > 64 * 1024) {
              throw const FormatException('Release manifest is too large');
            }
            return bytes..addAll(chunk);
          })
          .timeout(const Duration(seconds: 8));
      final manifest = jsonDecode(utf8.decode(body));
      if (manifest is! Map ||
          manifest['platform'] != 'android' ||
          manifest['status'] != '已发布' ||
          manifest['version'] is! String ||
          !RegExp(r'^\d+(?:\.\d+){2,3}$')
              .hasMatch(manifest['version'] as String) ||
          manifest['versionCode'] is! int ||
          (manifest['versionCode'] as int) <= 0) {
        throw const FormatException('Invalid release manifest');
      }
      final file = manifest['file'];
      final size = manifest['size'];
      final sha256 = manifest['sha256'];
      return (
        version: manifest['version'] as String,
        code: manifest['versionCode'] as int,
        notes: manifest['notes'] is String ? manifest['notes'] as String : '',
        file: file is String ? file : '',
        size: size is int ? size : 0,
        sha256: sha256 is String ? sha256 : '',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _checkForUpdate() async {
    setState(() {
      _checking = true;
      _updateStatus = null;
    });
    try {
      final release = await _latestRelease();
      if (!mounted) return;
      if (release == null) {
        setState(() => _updateStatus = '暂无已发布版本');
        return;
      }
      final current = _versionCode;
      if (current == null) {
        setState(() => _updateStatus = 'GitHub 版本 ${release.version}');
        await _showRelease(release, title: 'GitHub 版本');
      } else if (release.code > current) {
        setState(() => _updateStatus = '发现 ${release.version}');
        await _showRelease(release, title: '发现新版本');
      } else if (release.code == current) {
        setState(() => _updateStatus = '已是最新版本');
      } else {
        setState(() => _updateStatus = '当前版本高于 GitHub 稳定版');
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _updateStatus = '检查失败，点击重试');
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _showRelease(_Release release, {required String title}) async {
    final canDownload = _versionCode != null;
    if (canDownload &&
        (!RegExp(r'^[\w.-]+\.apk$').hasMatch(release.file) ||
            release.size <= 0 ||
            !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(release.sha256))) {
      setState(() => _updateStatus = '安装包信息无效，点击重试');
      return;
    }
    if (canDownload && await _validatePackage(release)) {
      if (mounted) await _showInstall(release);
      return;
    }
    if (!mounted) return;
    final download = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('$title · ${release.version}'),
        content: release.notes.trim().isEmpty
            ? null
            : SingleChildScrollView(child: Text(release.notes)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('稍后'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(canDownload ? '立即下载' : '前往 GitHub 下载'),
          ),
        ],
      ),
    );
    if (!mounted || download != true) return;
    if (canDownload) {
      await _showInstall(release, download: true);
    } else {
      await _openSite(_repository.resolve('releases/latest'));
    }
  }

  Future<bool> _validatePackage(
    _Release release, {
    bool complete = false,
  }) async {
    return await _aboutChannel.invokeMethod<bool>('validateUpdatePackage', {
          'versionCode': release.code,
          'size': release.size,
          'sha256': release.sha256,
          'complete': complete,
        }) ??
        false;
  }

  Future<void> _downloadPackage(
    _Release release,
    ValueNotifier<int> progress,
  ) async {
    final path = await _aboutChannel.invokeMethod<String>(
      'updateDownloadPath',
      release.code,
    );
    if (path == null) {
      throw const FileSystemException('Update path unavailable');
    }
    final file = File(path);
    const timeout = Duration(seconds: 20);
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final response = await _openReleaseAsset(
        client,
        _repository.resolve(
          'releases/download/v${release.version}/${release.file}',
        ),
        timeout,
      );
      if (response.statusCode != HttpStatus.ok ||
          (response.contentLength >= 0 &&
              response.contentLength != release.size)) {
        throw const HttpException('Unexpected APK response');
      }
      var received = 0;
      final output = await file.open(mode: FileMode.write);
      try {
        await for (final chunk in response.timeout(timeout)) {
          received += chunk.length;
          if (received > release.size) {
            throw const FormatException('APK too large');
          }
          await output.writeFrom(chunk);
          progress.value = received * 100 ~/ release.size;
        }
      } finally {
        await output.close();
      }
      if (received != release.size ||
          !await _validatePackage(release, complete: true)) {
        throw const FormatException('Invalid APK');
      }
    } finally {
      client.close(force: true);
      if (await file.exists()) await file.delete();
    }
  }

  Future<void> _showInstall(_Release release, {bool download = false}) async {
    final progress = ValueNotifier(0);
    Future<void>? pending;
    bool? install;
    try {
      install = await showDialog<bool>(
        context: context,
        barrierDismissible: !download,
        builder: (context) => FutureBuilder<void>(
          future: pending ??= download
              ? _downloadPackage(release, progress)
              : null,
          builder: (context, snapshot) {
            if (download && snapshot.connectionState != ConnectionState.done) {
              return PopScope(
                canPop: false,
                child: AlertDialog(
                  title: const Text('正在下载安装包'),
                  content: ValueListenableBuilder<int>(
                    valueListenable: progress,
                    builder: (context, percent, _) => Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        LinearProgressIndicator(value: percent / 100),
                        const SizedBox(height: 12),
                        Text(percent == 100 ? '正在校验安装包…' : '$percent%'),
                      ],
                    ),
                  ),
                ),
              );
            }
            return AlertDialog(
              title: Text(
                snapshot.hasError ? '安装包下载失败' : '安装 ${release.version}？',
              ),
              content: Text(snapshot.hasError ? '请检查网络后重试。' : '安装包已下载，可以开始安装。'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: Text(snapshot.hasError ? '关闭' : '稍后'),
                ),
                if (!snapshot.hasError)
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('立即安装'),
                  ),
              ],
            );
          },
        ),
      );
    } finally {
      // The route can be removed while a download is still writing to disk.
      final task = pending;
      if (task == null) {
        progress.dispose();
      } else {
        unawaited(
          task.then<void>(
            (_) => progress.dispose(),
            onError: (Object _) => progress.dispose(),
          ),
        );
      }
    }
    if (!mounted || install != true) return;
    try {
      await _aboutChannel.invokeMethod<void>(
        'installUpdatePackage',
        release.code,
      );
    } on PlatformException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.message ?? '无法打开系统安装器')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('关于清来')),
      body: SafeArea(
        top: false,
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 540),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
              children: [
                Center(
                  child: Container(
                    width: 88,
                    height: 88,
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: colors.primaryContainer,
                      borderRadius: BorderRadius.circular(26),
                    ),
                    child: Image.asset('assets/clara-mark.png'),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  '清来 Clara',
                  style: theme.textTheme.headlineSmall,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 4),
                Text(
                  _loadingVersion
                      ? '正在读取版本…'
                      : _version == null
                      ? '当前版本不可用'
                      : '当前版本 $_version',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 28),
                Card(
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.system_update_outlined),
                        title: const Text('版本更新'),
                        subtitle: Text(_updateStatus ?? '检查稳定版更新'),
                        trailing: _checking
                            ? const SizedBox.square(
                                dimension: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.chevron_right),
                        onTap: _checking || _loadingVersion
                            ? null
                            : _checkForUpdate,
                      ),
                      const Divider(height: 1, indent: 56, endIndent: 16),
                      ListTile(
                        leading: const Icon(Icons.language_outlined),
                        title: const Text('官网'),
                        subtitle: Text(_site.authority),
                        trailing: const Icon(Icons.open_in_new, size: 19),
                        onTap: () => _openSite(_site),
                      ),
                      const Divider(height: 1, indent: 56, endIndent: 16),
                      const CapsuleMediaCacheSettingsTile(),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                Text(
                  '© 2026 清来 Clara',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
