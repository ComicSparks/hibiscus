import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:hibiscus/src/rust/api/init.dart' as init_api;
import 'package:hibiscus/src/rust/api/models.dart';
import 'package:hibiscus/src/rust/api/user.dart' as user_api;
import 'package:hibiscus/src/router/router.dart';
import 'package:hibiscus/src/state/user_state.dart';

class CloudflareState {
  static final CloudflareState instance = CloudflareState._();
  CloudflareState._();

  bool _running = false;

  bool isChallengeError(Object error) {
    return error.toString().contains('CLOUDFLARE_CHALLENGE');
  }

  BuildContext? _resolveContext(BuildContext? context) {
    return context ?? appNavigatorKey.currentContext;
  }

  Future<bool> ensureClearance([BuildContext? context]) async {
    final resolvedContext = _resolveContext(context);
    if (resolvedContext == null) {
      return false;
    }
    if (_running) return false;
    _running = true;
    try {
      final needsChallenge = await init_api.checkCloudflare();
      if (!needsChallenge) {
        return true;
      }
      final challenge = await user_api.getCloudflareChallengeInfo();
      if (challenge == null || !resolvedContext.mounted) {
        return false;
      }
      final passed = await Navigator.of(resolvedContext).push<bool>(
        MaterialPageRoute(
          builder: (_) => CloudflareChallengePage(challenge: challenge),
        ),
      );
      if (passed == true) {
        try {
          await userState.checkLoginStatus();
        } catch (_) {}
      }
      return passed == true;
    } finally {
      _running = false;
    }
  }

  Future<T> runWithAutoClearance<T>({
    BuildContext? context,
    required Future<T> Function() action,
    VoidCallback? onChallenge,
  }) async {
    try {
      return await action();
    } catch (error) {
      if (!isChallengeError(error)) {
        rethrow;
      }
      onChallenge?.call();
      final passed = await ensureClearance(context);
      if (!passed) {
        rethrow;
      }
      return await action();
    }
  }
}

final cloudflareState = CloudflareState.instance;

class CloudflareChallengePage extends StatefulWidget {
  final ApiCloudflareChallenge challenge;

  const CloudflareChallengePage({super.key, required this.challenge});

  @override
  State<CloudflareChallengePage> createState() =>
      _CloudflareChallengePageState();
}

class _CloudflareChallengePageState extends State<CloudflareChallengePage> {
  final ValueNotifier<double> _progress = ValueNotifier(0);
  bool _saving = false;
  String? _statusText;

  Uri get _baseUri => Uri.parse(widget.challenge.url);

  String get _entryUrl {
    final root = _baseUri
        .replace(path: '', query: null, fragment: '')
        .toString();
    return root.endsWith('/') ? '${root}login' : '$root/login';
  }

  List<String> get _cookieProbeUrls {
    final uri = _baseUri.replace(query: null, fragment: null);
    final host = uri.host;
    final root = '${uri.scheme}://$host/';
    return <String>{
      widget.challenge.url,
      uri.toString(),
      root,
      root.substring(0, root.length - 1),
      '${uri.scheme}://.$host/',
      '${uri.scheme}://www.$host/',
      _entryUrl,
    }.toList();
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  List<(String, String)> _parseDocumentCookies(String raw) {
    final result = <(String, String)>[];
    for (final part in raw.split(';')) {
      final trimmed = part.trim();
      if (trimmed.isEmpty) continue;
      final idx = trimmed.indexOf('=');
      if (idx <= 0) continue;
      final name = trimmed.substring(0, idx).trim();
      final value = trimmed.substring(idx + 1).trim();
      if (name.isEmpty || value.isEmpty) continue;
      result.add((name, value));
    }
    return result;
  }

  Future<List<(String, String)>> _collectCookies(
    InAppWebViewController? controller,
  ) async {
    final cookieManager = CookieManager.instance();
    final collected = <String, String>{};

    for (final url in _cookieProbeUrls) {
      try {
        final cookies = await cookieManager.getCookies(url: WebUri(url));
        for (final cookie in cookies) {
          final name = cookie.name.trim();
          final value = cookie.value.toString().trim();
          if (name.isEmpty || value.isEmpty) continue;
          collected[name] = value;
        }
      } catch (_) {}
    }

    for (final url in _cookieProbeUrls) {
      try {
        final cookie = await cookieManager.getCookie(
          url: WebUri(url),
          name: 'cf_clearance',
        );
        final value = cookie?.value.toString().trim();
        if (value != null && value.isNotEmpty) {
          collected['cf_clearance'] = value;
          break;
        }
      } catch (_) {}
    }

    if (controller != null) {
      try {
        final raw = await controller.evaluateJavascript(
          source: 'document.cookie',
        );
        if (raw is String && raw.trim().isNotEmpty) {
          for (final cookie in _parseDocumentCookies(raw)) {
            collected[cookie.$1] = cookie.$2;
          }
        }
      } catch (_) {}
    }

    return collected.entries.map((e) => (e.key, e.value)).toList();
  }

  Future<bool> _tryCaptureCookies([InAppWebViewController? controller]) async {
    final cookiePairs = await _collectCookies(controller);
    if (cookiePairs.isEmpty) {
      return false;
    }

    String? cfClearance;
    for (final cookie in cookiePairs) {
      if (cookie.$1 == 'cf_clearance' && cookie.$2.isNotEmpty) {
        cfClearance = cookie.$2;
        break;
      }
    }

    if (cfClearance == null) {
      return false;
    }

    await user_api.setCookies(cookies: cookiePairs);
    await user_api.setCfClearance(cookieValue: cfClearance);
    await init_api.setCookies(
      cookieString: cookiePairs.map((e) => '${e.$1}=${e.$2}').join('; '),
    );
    return await init_api.checkCloudflare() == false;
  }

  Future<void> _finishChallenge() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _statusText = '正在同步验证结果…';
    });

    try {
      final success = await _tryCaptureCookies();
      if (!mounted) return;
      if (success) {
        Navigator.of(context).pop(true);
        return;
      }
      setState(() {
        _statusText = '还没有拿到 cf_clearance，请继续完成页面验证。';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusText = '同步失败：$e';
      });
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Cloudflare 验证'),
        actions: [
          IconButton(
            tooltip: '完成',
            onPressed: _saving ? null : _finishChallenge,
            icon: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.check),
          ),
        ],
      ),
      body: Column(
        children: [
          ValueListenableBuilder<double>(
            valueListenable: _progress,
            builder: (context, value, _) {
              if (value <= 0 || value >= 1) {
                return const SizedBox.shrink();
              }
              return LinearProgressIndicator(value: value);
            },
          ),
          if (_statusText != null)
            Material(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    const Icon(Icons.info_outline, size: 18),
                    const SizedBox(width: 8),
                    Expanded(child: Text(_statusText!)),
                  ],
                ),
              ),
            ),
          Expanded(
            child: InAppWebView(
              initialUrlRequest: URLRequest(url: WebUri(_entryUrl)),
              initialSettings: InAppWebViewSettings(
                userAgent: widget.challenge.userAgent,
                javaScriptEnabled: true,
                javaScriptCanOpenWindowsAutomatically: true,
                mediaPlaybackRequiresUserGesture: false,
                allowsInlineMediaPlayback: true,
                thirdPartyCookiesEnabled: true,
                isInspectable: kDebugMode,
                cacheEnabled: false,
                cacheMode: CacheMode.LOAD_NO_CACHE,
                transparentBackground: false,
                useShouldOverrideUrlLoading: false,
              ),
              onWebViewCreated: (controller) async {
                try {
                  await InAppWebViewController.clearAllCache();
                } catch (_) {}
                try {
                  final cm = CookieManager.instance();
                  await cm.removeSessionCookies();
                } catch (_) {}
                setState(() {
                  _statusText = '正在尝试获取 Cloudflare clearance…';
                });
              },
              onProgressChanged: (controller, progress) {
                _progress.value = progress / 100.0;
              },
              onLoadStop: (controller, url) async {
                if (!mounted || _saving) return;
                try {
                  await controller.evaluateJavascript(
                    source: '''
                      (async function() {
                        try {
                          if (navigator.serviceWorker) {
                            const rs = await navigator.serviceWorker.getRegistrations();
                            for (const r of rs) { await r.unregister(); }
                          }
                          if (window.caches) {
                            const ks = await caches.keys();
                            for (const k of ks) { await caches.delete(k); }
                          }
                        } catch (e) {}
                      })();
                    ''',
                  );
                } catch (_) {}
                final currentUrl = url?.toString() ?? '';
                if (currentUrl.isEmpty) return;
                if (currentUrl.contains('challenges.cloudflare.com')) return;
                final success = await _tryCaptureCookies(controller);
                if (!mounted) return;
                if (success) {
                  Navigator.of(this.context).pop(true);
                } else {
                  setState(() {
                    _statusText = '页面已打开，但还未捕获到 cf_clearance，继续等待或手动点完成。';
                  });
                }
              },
              onReceivedError: (controller, request, error) {
                if (!mounted) return;
                final code = error.type.toNativeValue();
                final description = error.description;
                final url = request.url.toString();
                final benignSslError =
                    description.contains('ERR_SSL_PROTOCOL_ERROR') ||
                    url.contains('challenges.cloudflare.com');
                if (benignSslError || code == -1200 || code == -1022) {
                  return;
                }
                setState(() {
                  _statusText = '页面加载失败：${error.description}';
                });
              },
            ),
          ),
        ],
      ),
    );
  }
}
