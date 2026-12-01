import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:webview_flutter/webview_flutter.dart';

import 'loymax_offer_event.dart';
import 'loymax_offers_config.dart';
import 'loymax_offers_controller.dart';

/// Builder for the loading placeholder.
typedef LoymaxLoadingBuilder = Widget Function(BuildContext context);

/// Builder for the error screen. [retry] reloads the page.
typedef LoymaxErrorBuilder =
    Widget Function(BuildContext context, VoidCallback retry);

/// Builder for the "no offers available" state.
///
/// Invoked when the WebView reports a `no_content` event. If omitted, the
/// WebView is left visible (Loymax's own empty UI is shown).
typedef LoymaxEmptyBuilder = Widget Function(BuildContext context);

/// Builder for the pull-to-refresh indicator. [progress] is the fraction of
/// the trigger threshold (`0..1`). When `progress >= 1` the user has dragged
/// past the trigger; releasing the gesture invokes `reload()`.
///
/// The widget returned by the builder is placed inside a `Stack` with
/// `alignment: Alignment.topCenter` on top of the WebView — fine-grained
/// positioning (top inset, etc.) is the builder's responsibility.
typedef LoymaxPullToRefreshIndicatorBuilder =
    Widget Function(BuildContext context, double progress);

/// Builds the URL for the personal offers page.
///
/// [config] — configuration (baseUrl, JS channel name).
/// [partner] — short tenant name (for example, `samberi`).
/// [personUid] — customer identifier obtained from `GET /v1.2/user`.
/// [asCarousel] — render in carousel mode (`view=row`).
/// [hideTitle] — hide the page's built-in title (`no-title`).
String buildLoymaxOffersUrl({
  required LoymaxOffersConfig config,
  required String partner,
  required String personUid,
  bool asCarousel = false,
  bool hideTitle = true,
}) {
  final Map<String, String> params = <String, String>{
    'personUid': personUid,
    if (asCarousel) 'view': 'row',
  };

  final String query = <String>[
    ...params.entries.map(
      (MapEntry<String, String> e) => '${e.key}=${e.value}',
    ),
    if (hideTitle) 'no-title',
  ].join('&');

  return '${config.baseUrl}/$partner/?$query';
}

/// Internal widget that wraps a configured [WebViewController].
///
/// Drives three phases: `loading` (the page has not rendered yet), `error`
/// (fatal main-frame load failure) and `ready` (content is visible).
///
/// During `loading` / `error` / `empty` the appropriate builder is rendered
/// while the WebView itself is kept in the tree via
/// `Visibility(maintainState: true)`, so the platform view is not disposed
/// and a retry via `loadRequest` always lands on a live WebView. The size of
/// the outer container in those phases is determined by the builder — if the
/// builder returns `SizedBox.shrink()`, the widget collapses to 0×0.
/// Wrap [LoymaxOffersWebView] in an external `AnimatedSize` to animate
/// phase-driven size changes.
///
/// Network/domain errors that surface after the first successful load are
/// not part of this state machine — they are drawn by the Loymax page
/// itself.
class LoymaxOffersWebView extends StatefulWidget {
  const LoymaxOffersWebView({
    super.key,
    required this.url,
    required this.onEvent,
    required this.config,
    this.eagerGestures = false,
    this.backgroundColor,
    this.loadingBuilder,
    this.errorBuilder,
    this.emptyBuilder,
    this.onPhaseChange,
    this.readyHeight,
    this.controller,
    this.pullToRefreshEnabled = false,
    this.pullToRefreshIndicatorBuilder,
    this.keepEmptyOnRefresh = false,
  });

  final String url;
  final ValueChanged<LoymaxOfferEvent> onEvent;
  final LoymaxOffersConfig config;

  /// Called on every [LoymaxOffersPhase] change. Useful for analytics or
  /// external layout control (for example, collapsing the carousel on the
  /// home screen while content is loading).
  final ValueChanged<LoymaxOffersPhase>? onPhaseChange;

  /// Height the WebView is sized to in the `ready` phase and that the
  /// default loading placeholder receives. `null` means fill the parent
  /// (used by the full-screen view).
  final double? readyHeight;

  /// Forward horizontal/vertical gestures directly to the WebView without
  /// letting the parent intercept them. Enable for a carousel embedded in a
  /// scrolling parent.
  final bool eagerGestures;

  /// Background colour of the WebView (and the loading/error placeholders).
  /// `null` is transparent (the default).
  final Color? backgroundColor;

  final LoymaxLoadingBuilder? loadingBuilder;
  final LoymaxErrorBuilder? errorBuilder;

  /// Renders when the WebView reports a `no_content` event (the page loaded
  /// but no offers are available for this user). If `null`, the WebView is
  /// kept visible — Loymax's own empty state is shown.
  final LoymaxEmptyBuilder? emptyBuilder;

  /// External controller for imperative `reload()` and phase subscription.
  final LoymaxOffersController? controller;

  final bool keepEmptyOnRefresh;

  /// If `true`, JS is injected into the WebView to catch "pull down" at the
  /// top of the page and invoke `reload()`. An indicator is drawn on top of
  /// the WebView (see [pullToRefreshIndicatorBuilder]).
  ///
  /// Useful for [LoymaxOffersView] (full-screen mode). Not needed in the
  /// carousel — pull-to-refresh is expected to come from the host
  /// `RefreshIndicator` on the parent `ListView`.
  final bool pullToRefreshEnabled;

  /// Custom pull-to-refresh indicator. If omitted, a default round "pill"
  /// with a filling arc is used. The builder is only invoked while
  /// `pullToRefreshEnabled == true` and `progress > 0`.
  final LoymaxPullToRefreshIndicatorBuilder? pullToRefreshIndicatorBuilder;

  @override
  State<LoymaxOffersWebView> createState() => _LoymaxOffersWebViewState();
}

/// Current lifecycle phase of the Loymax WebView.
///
/// - [loading] — the page has not rendered yet (including retries after an
///   error);
/// - [ready] — the loaded WebView can be displayed;
/// - [error] — fatal main-frame load failure or 4xx/5xx HTTP response;
/// - [empty] — the page has no offers to show. A content-aware carousel can
///   keep this phase while reloading.
enum LoymaxOffersPhase { loading, ready, error, empty }

class _LoymaxOffersWebViewState extends State<LoymaxOffersWebView> {
  static const String _carouselStateChannel = 'LoymaxCarouselState';
  // Distinguishes documents even when the SDK reloads the same carousel URL.
  static const String _loadParameter = '_loymax_load';
  static const Duration _carouselLoadTimeout = Duration(seconds: 20);

  late final WebViewController _controller;
  LoymaxOffersPhase _phase = LoymaxOffersPhase.loading;
  Uri? _source;
  Uri? _request;
  int _load = 0;
  bool _observeCarousel = false;
  Future<void>? _carouselChannelRegistration;
  bool _lastResultWasEmpty = false;
  Timer? _carouselDeadline;

  /// Whether a fatal error has already happened in the current load cycle.
  /// Needed so that an `onPageFinished` arriving afterwards does not flip
  /// the `error` phase back to `ready` — the WebView happily renders the
  /// 404 page body and considers the navigation successfully finished.
  bool _hadFatalError = false;

  /// Set to `true` between [_reload] / initial `loadRequest` and the next
  /// `onPageStarted`. Calling `loadRequest` while a navigation is in flight
  /// cancels the previous one and the platform emits a main-frame error
  /// (iOS: `NSURLErrorCancelled`, Android: `net::ERR_ABORTED`) for it — that
  /// error must not flip the phase to `error`, otherwise a reload triggered
  /// during `loading` briefly tears the WebView out of the tree.
  bool _awaitingPageStart = true;

  /// Pull-to-refresh progress as a fraction of the trigger threshold
  /// (`0..1`). Grows while the user drags the page down; resets on release.
  double _pullProgress = 0;

  @override
  void initState() {
    super.initState();
    _controller = _buildController();
    widget.controller?.attach(onReload: _reload);
    _reload();
  }

  @override
  void didUpdateWidget(LoymaxOffersWebView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?.detach();
      widget.controller?.attach(onReload: _reload);
      widget.controller?.updatePhase(_phase);
    }
  }

  @override
  void dispose() {
    _carouselDeadline?.cancel();
    widget.controller?.detach();
    super.dispose();
  }

  /// Invoked externally (via [LoymaxOffersController.reload]) or internally
  /// (`_reload` from errorBuilder).
  void _reload() {
    _carouselDeadline?.cancel();
    final Uri source = Uri.parse(widget.url);
    if (source != _source) {
      _lastResultWasEmpty = false;
      _source = source;
    }
    _observeCarousel = widget.keepEmptyOnRefresh;
    final bool retainEmpty =
        _observeCarousel && _lastResultWasEmpty && widget.emptyBuilder != null;
    final int load = ++_load;
    final Uri request =
        _observeCarousel
            ? source.replace(query: '${source.query}&$_loadParameter=$load')
            : source;
    _request = request;
    _hadFatalError = false;
    _awaitingPageStart = true;
    if (_observeCarousel) {
      _carouselDeadline = Timer(_carouselLoadTimeout, _failLoad);
    }
    _setPhase(
      retainEmpty ? LoymaxOffersPhase.empty : LoymaxOffersPhase.loading,
    );
    if (_load == load) {
      unawaited(_loadRequest(request, load));
    }
  }

  Future<void> _loadRequest(Uri request, int load) async {
    try {
      if (_observeCarousel) {
        // WebKit installs the bridge script at document start. Finish
        // registering it before starting the first tracked navigation.
        await (_carouselChannelRegistration ??= _registerCarouselChannel());
      }
      if (mounted && _load == load) {
        await _controller.loadRequest(request);
      }
    } on PlatformException {
      if (mounted && _load == load) {
        _failLoad();
      }
    }
  }

  Future<void> _registerCarouselChannel() async {
    try {
      await _controller.addJavaScriptChannel(
        _carouselStateChannel,
        onMessageReceived: _onCarouselState,
      );
    } on PlatformException {
      _carouselChannelRegistration = null;
      rethrow;
    }
  }

  WebViewController _buildController() {
    final WebViewController controller = WebViewController();
    controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(widget.backgroundColor ?? const Color(0x00000000))
      ..addJavaScriptChannel(
        widget.config.jsBridgeName,
        onMessageReceived: (JavaScriptMessage message) {
          debugPrint('LoymaxBridge raw: ${message.message}');
          final LoymaxOfferEvent? event = LoymaxOfferEvent.tryParse(
            message.message,
          );
          if (event == null) {
            return;
          }
          // Legacy bridge events do not identify their source document.
          // In a content-aware load the observer determines the phase.
          if (event is LoymaxNoContent && !_observeCarousel) {
            _setPhase(LoymaxOffersPhase.empty);
          }
          widget.onEvent(event);
        },
      )
      ..addJavaScriptChannel(
        _kPullToRefreshChannel,
        onMessageReceived:
            (JavaScriptMessage message) =>
                _handlePullToRefreshMessage(message.message),
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (String _) {
            if (!_observeCarousel) {
              _hadFatalError = false;
              _setPhase(LoymaxOffersPhase.loading);
            }
            // WebKit can report the previous URL during provisional loads.
            // Match the request once the document is available instead.
            _awaitingPageStart = false;
            // Early injection — the document is not rendered yet but the JS
            // engine already accepts evaluate. If the document is missing,
            // the script bails out via its own guard.
            controller.runJavaScript(_hideScrollbarsScript);
            if (widget.pullToRefreshEnabled) {
              controller.runJavaScript(_pullToRefreshScript);
            }
          },
          onPageFinished: (String url) {
            if (_observeCarousel && !_isCurrentRequest(url)) {
              return;
            }
            // Re-inject — if onPageStarted fired before DOM-ready,
            // document.head is definitely available now.
            controller.runJavaScript(_hideScrollbarsScript);
            if (widget.pullToRefreshEnabled) {
              controller.runJavaScript(_pullToRefreshScript);
            }
            if (_hadFatalError) {
              return;
            }
            if (!_observeCarousel || _phase == LoymaxOffersPhase.loading) {
              _carouselDeadline?.cancel();
              _setPhase(LoymaxOffersPhase.ready);
            }
            if (_observeCarousel) {
              unawaited(_watchCarousel(controller, _load));
            }
          },
          onWebResourceError: (WebResourceError error) {
            if (error.isForMainFrame == false) {
              return;
            }
            // The previous navigation was cancelled by our own loadRequest —
            // the new one has not started yet. Suppress, otherwise the phase
            // briefly flips to `error` and the WebView is torn out of the
            // tree until `onPageStarted` of the new load arrives.
            final bool processTerminated =
                error.errorType ==
                WebResourceErrorType.webContentProcessTerminated;
            if (!_acceptLoadError(error.url) && !processTerminated) {
              return;
            }
            debugPrint(
              'Loymax WebView error: ${error.errorCode} ${error.description}',
            );
            _failLoad();
          },
          onHttpError: (HttpResponseError error) {
            final int? status = error.response?.statusCode;
            if (status == null || status < 400) {
              return;
            }
            final Uri? request = error.request?.uri ?? error.response?.uri;
            if (!_observeCarousel && !_isMainFrameRequest(request)) {
              return;
            }
            // WebKit's navigation response callback omits the request URL.
            // Its HTTP failure still belongs to the started navigation.
            if (request == null
                ? _awaitingPageStart
                : !_acceptLoadError(request.toString())) {
              return;
            }
            debugPrint('Loymax WebView HTTP error: $status');
            _failLoad();
          },
        ),
      );

    _disableNativeScrollbars(controller);

    return controller;
  }

  bool _isCurrentRequest(String url) {
    final Uri? actual = Uri.tryParse(url);
    final Uri? requested = _request;

    return actual != null &&
        requested != null &&
        actual.scheme == requested.scheme &&
        actual.host == requested.host &&
        actual.port == requested.port &&
        actual.queryParameters[_loadParameter] == '$_load';
  }

  bool _acceptLoadError(String? url) =>
      _observeCarousel
          ? url != null && _isCurrentRequest(url)
          : !_awaitingPageStart;

  void _failLoad() {
    _carouselDeadline?.cancel();
    _hadFatalError = true;
    _setPhase(LoymaxOffersPhase.error);
  }

  void _onCarouselState(JavaScriptMessage message) {
    if (!_observeCarousel || _hadFatalError || !mounted) {
      return;
    }
    final Object? payload;
    try {
      payload = jsonDecode(message.message);
    } on FormatException {
      return;
    }
    if (payload is! Map<String, dynamic> || payload['load'] != _load) {
      return;
    }
    switch (payload['phase']) {
      case 'empty':
        _carouselDeadline?.cancel();
        _lastResultWasEmpty = true;
        _setPhase(LoymaxOffersPhase.empty);
      case 'ready':
      case 'error':
        // A data error is rendered by the page with its own retry control.
        _carouselDeadline?.cancel();
        _lastResultWasEmpty = false;
        _setPhase(LoymaxOffersPhase.ready);
    }
  }

  Future<void> _watchCarousel(WebViewController controller, int load) async {
    try {
      await controller.runJavaScript('''
        (() => {
          if (new URLSearchParams(location.search).get('$_loadParameter') !== '$load') return;
          if (window.__loymaxCarouselObserver) return;
          const root = document.documentElement;
          let lastPhase;
          const report = () => {
            const declared = root.getAttribute('data-loymax-offers-state');
            let phase;
            if (['ready', 'empty', 'error'].includes(declared)) {
              phase = declared;
            } else if (document.querySelector('.state-error:not([hidden])')) {
              phase = 'error';
            } else if (document.querySelector('.state-empty:not([hidden])')) {
              phase = 'empty';
            } else if (document.querySelector('.coupon-grid .card[data-id]:not(.card--skeleton)')) {
              phase = 'ready';
            }
            if (phase === lastPhase) return;
            lastPhase = phase;
            if (phase) {
              window.$_carouselStateChannel.postMessage(JSON.stringify({ load: $load, phase }));
            }
          };
          // Stay subscribed while the document is alive. Its data-error
          // button can retry the request without a WebView navigation.
          const observer = new MutationObserver(report);
          window.__loymaxCarouselObserver = observer;
          observer.observe(root, {
            childList: true,
            subtree: true,
            attributes: true,
            attributeFilter: ['class', 'data-id', 'data-loymax-offers-state', 'hidden'],
          });
          report();
        })();
      ''');
    } on PlatformException {
      // A newer navigation can dispose the document during injection.
      // If the current document cannot be inspected, its deadline handles it.
    }
  }

  Future<void> _disableNativeScrollbars(WebViewController controller) async {
    if (await controller.supportsSetScrollBarsEnabled()) {
      await controller.setHorizontalScrollBarEnabled(false);
      await controller.setVerticalScrollBarEnabled(false);
    }
  }

  void _setPhase(LoymaxOffersPhase phase) {
    if (!mounted || _phase == phase) {
      return;
    }
    setState(() => _phase = phase);
    widget.controller?.updatePhase(phase);
    widget.onPhaseChange?.call(phase);
  }

  void _handlePullToRefreshMessage(String raw) {
    try {
      final Map<String, dynamic> json = jsonDecode(raw) as Map<String, dynamic>;
      switch (json['type']) {
        case 'progress':
          final double dy = (json['dy'] as num?)?.toDouble() ?? 0;
          final double next = (dy / _kPullToRefreshThreshold).clamp(0.0, 1.0);
          if (next == _pullProgress || !mounted) {
            return;
          }
          setState(() => _pullProgress = next);
        case 'trigger':
          if (!mounted) {
            return;
          }
          setState(() => _pullProgress = 0);
          _reload();
        case 'cancel':
          if (!mounted || _pullProgress == 0) {
            return;
          }
          setState(() => _pullProgress = 0);
      }
    } on FormatException catch (e) {
      debugPrint('LoymaxPullToRefresh parse error: $e');
    }
  }

  /// `HttpResponseError` is emitted for both the main resource (the page)
  /// and sub-resources (images, fonts, scripts). The platform's
  /// `WebResourceRequest` does not expose `isForMainFrame`, so we identify
  /// the main frame by URL — if host+path matches what we passed to
  /// `loadRequest`, it is the main frame; otherwise it is a third-party
  /// resource that the page can handle on its own and we should not tear
  /// the block down.
  bool _isMainFrameRequest(Uri? requestUri) {
    if (requestUri == null) {
      return true;
    }
    final Uri loaded = Uri.parse(widget.url);

    return requestUri.host == loaded.host && requestUri.path == loaded.path;
  }

  @override
  Widget build(BuildContext context) {
    final Widget webView = WebViewWidget(
      controller: _controller,
      gestureRecognizers:
          widget.eagerGestures
              ? <Factory<OneSequenceGestureRecognizer>>{
                Factory<OneSequenceGestureRecognizer>(
                  () => EagerGestureRecognizer(),
                ),
              }
              : const <Factory<OneSequenceGestureRecognizer>>{},
    );

    final Widget sizedWebView =
        widget.readyHeight != null
            ? SizedBox(height: widget.readyHeight, child: webView)
            : webView;

    final Widget? placeholder = switch (_phase) {
      LoymaxOffersPhase.ready => null,
      LoymaxOffersPhase.empty => widget.emptyBuilder?.call(context),
      LoymaxOffersPhase.error =>
        widget.errorBuilder?.call(context, _reload) ??
            SizedBox(
              height: widget.readyHeight,
              child: _DefaultLoymaxError(
                onRetry: _reload,
                backgroundColor: widget.backgroundColor,
              ),
            ),
      LoymaxOffersPhase.loading =>
        widget.loadingBuilder?.call(context) ??
            SizedBox(
              height: widget.readyHeight,
              child: _DefaultLoymaxLoading(
                backgroundColor: widget.backgroundColor,
              ),
            ),
    };

    return Stack(
      alignment: Alignment.topCenter,
      fit:
          placeholder == null && !widget.pullToRefreshEnabled
              ? StackFit.passthrough
              : StackFit.loose,
      children: <Widget>[
        Visibility(
          visible: placeholder == null,
          maintainState: true,
          maintainAnimation: true,
          child: sizedWebView,
        ),
        if (placeholder != null) placeholder,
        if (placeholder == null &&
            widget.pullToRefreshEnabled &&
            _pullProgress > 0)
          (widget.pullToRefreshIndicatorBuilder ??
                  _defaultPullToRefreshIndicatorBuilder)
              .call(context, _pullProgress),
      ],
    );
  }
}

Widget _defaultPullToRefreshIndicatorBuilder(
  BuildContext context,
  double progress,
) {
  return Padding(
    padding: const EdgeInsets.only(top: 24),
    child: _PullToRefreshIndicator(progress: progress),
  );
}

/// Circular pull-to-refresh indicator. Unlike `RefreshProgressIndicator` it
/// does not spin as value grows — it just fills its arc. Visibly "rises" up
/// from below the top edge as progress increases.
class _PullToRefreshIndicator extends StatelessWidget {
  const _PullToRefreshIndicator({required this.progress});

  final double progress;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);

    return Material(
      type: MaterialType.circle,
      color: theme.colorScheme.surface,
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(
            value: progress,
            strokeWidth: 2.5,
            color: theme.colorScheme.primary,
          ),
        ),
      ),
    );
  }
}

class _DefaultLoymaxLoading extends StatelessWidget {
  const _DefaultLoymaxLoading({this.backgroundColor});

  final Color? backgroundColor;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: backgroundColor ?? Theme.of(context).scaffoldBackgroundColor,
      child: const Center(child: CircularProgressIndicator()),
    );
  }
}

class _DefaultLoymaxError extends StatelessWidget {
  const _DefaultLoymaxError({required this.onRetry, this.backgroundColor});

  final VoidCallback onRetry;
  final Color? backgroundColor;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: backgroundColor ?? Theme.of(context).scaffoldBackgroundColor,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const Icon(Icons.error_outline, size: 48),
              const SizedBox(height: 12),
              const Text(
                'Failed to load personal offers',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              FilledButton(onPressed: onRetry, child: const Text('Retry')),
            ],
          ),
        ),
      ),
    );
  }
}

/// Name of the JS channel used for pull-to-refresh messages.
const String _kPullToRefreshChannel = 'LoymaxPullToRefresh';

/// Pull-down threshold in pixels at which refresh triggers.
const double _kPullToRefreshThreshold = 80;

/// "Dead zone" in pixels — short random touches and micro finger drifts
/// must not light up the indicator.
const double _kPullToRefreshDeadzone = 16;

/// Rubber-band multiplier: the effective travel used for progress is
/// `(raw_dy − deadzone) * factor`. ~0.5 mimics the feel of native iOS
/// pull-to-refresh where the page recedes with a bit of drag.
const double _kPullToRefreshDampening = 0.5;

/// JS injected into the WebView page to detect the pull-down gesture.
///
/// Listens to `touchstart` / `touchmove` / `touchend` on the document. If
/// the user starts the gesture at `scrollY == 0` and pulls down, it sends
/// `progress` with the effective `dy` (after deadzone and dampening). On
/// release above the threshold — `trigger`; otherwise — `cancel`.
///
/// Listeners are passive (`{passive: true}`), so the native bounce /
/// overscroll behaviour is preserved. The `__loymaxPullToRefreshInstalled`
/// guard protects against double installation if the script is injected
/// twice on the same page.
///
/// Messages are throttled by `dy >= 4 px` deltas to avoid hammering the
/// Dart side on every sub-pixel.
const String _pullToRefreshScript = '''
(function() {
  if (window.__loymaxPullToRefreshInstalled) return;
  window.__loymaxPullToRefreshInstalled = true;

  var THRESHOLD = $_kPullToRefreshThreshold;
  var DEADZONE = $_kPullToRefreshDeadzone;
  var DAMPING = $_kPullToRefreshDampening;
  var THROTTLE = 4;

  var startY = null;
  var lastEffective = 0;

  function effective(rawDy) {
    var d = rawDy - DEADZONE;
    if (d <= 0) return 0;
    return d * DAMPING;
  }

  document.addEventListener('touchstart', function (e) {
    if (window.scrollY > 0) { startY = null; return; }
    startY = e.touches[0].clientY;
    lastEffective = 0;
  }, { passive: true });

  document.addEventListener('touchmove', function (e) {
    if (startY === null) return;
    if (window.scrollY > 0) {
      startY = null;
      LoymaxPullToRefresh.postMessage(JSON.stringify({ type: 'cancel' }));
      return;
    }
    var dy = effective(e.touches[0].clientY - startY);
    if (Math.abs(dy - lastEffective) < THROTTLE) return;
    lastEffective = dy;
    LoymaxPullToRefresh.postMessage(JSON.stringify({ type: 'progress', dy: dy }));
  }, { passive: true });

  function finish(e) {
    if (startY === null) return;
    var touch = (e.changedTouches && e.changedTouches[0]) || null;
    var dy = touch ? effective(touch.clientY - startY) : 0;
    startY = null;
    lastEffective = 0;
    if (dy >= THRESHOLD) {
      LoymaxPullToRefresh.postMessage(JSON.stringify({ type: 'trigger' }));
    } else {
      LoymaxPullToRefresh.postMessage(JSON.stringify({ type: 'cancel' }));
    }
  }
  document.addEventListener('touchend', finish, { passive: true });
  document.addEventListener('touchcancel', finish, { passive: true });
})();
''';

const String _hideScrollbarsScript = '''
(function() {
  var STYLE_ID = '__loymaxHideScrollbars';
  function inject(target) {
    if (!target || target.querySelector('#' + STYLE_ID)) return;
    var style = document.createElement('style');
    style.id = STYLE_ID;
    style.innerHTML =
      '::-webkit-scrollbar { width: 0 !important; height: 0 !important; display: none !important; } ' +
      'html, body, * { scrollbar-width: none !important; -ms-overflow-style: none !important; }';
    target.appendChild(style);
  }
  if (document.head) {
    inject(document.head);
  } else {
    document.addEventListener('DOMContentLoaded', function () {
      inject(document.head);
    });
  }
})();
''';
