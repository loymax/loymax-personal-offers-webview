import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loymax_personal_offers/loymax_personal_offers.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

const _config = LoymaxOffersConfig(
  baseUrl: 'https://example.test/offers',
  jsBridgeName: 'TestOffersBridge',
);
const _stateChannel = 'LoymaxCarouselState';
const _loadParam = '_loymax_load';
const _loadingKey = Key('carousel loading');
const _emptyKey = Key('carousel empty');
const _renderDeadline = Duration(seconds: 20);

void main() {
  late _TestWebViewPlatform platform;
  late LoymaxOffersController controller;

  setUp(() {
    platform = _TestWebViewPlatform();
    WebViewPlatform.instance = platform;
    controller = LoymaxOffersController();
  });

  tearDown(() => controller.dispose());

  testWidgets('keeps the previous empty carousel collapsed during refresh', (
    tester,
  ) async {
    final phases = <LoymaxOffersPhase>[];
    final events = <LoymaxOfferEvent>[];
    await tester.pumpWidget(
      _carousel(controller, onPhaseChange: phases.add, onEvent: events.add),
    );
    final webView = platform.webView;
    final first = webView.url;
    expect(first.queryParameters[_loadParam], '1');
    expect(find.byKey(_loadingKey), findsOneWidget);

    webView.startPage();
    webView.postNoContent();
    await tester.pump();
    expect(events.single, isA<LoymaxNoContent>());
    expect(controller.phase, LoymaxOffersPhase.loading);
    expect(find.byKey(_loadingKey), findsOneWidget);

    webView.finishPage();
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(find.byType(_NativeView), findsOneWidget);
    expect(webView.hasCarouselObserver, isTrue);

    webView.report('empty');
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(tester.getSize(find.byKey(_emptyKey)), Size.zero);
    expect(find.byType(_NativeView), findsNothing);
    expect(find.byType(_NativeView, skipOffstage: false), findsOneWidget);
    phases.clear();

    controller.reload();
    await tester.pump();
    final second = webView.url;
    expect(second.queryParameters[_loadParam], '2');
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(tester.getSize(find.byKey(_emptyKey)), Size.zero);
    expect(find.byKey(_loadingKey), findsNothing);

    webView.startPage();
    webView.finishPage(first);
    webView.report('ready', first);
    webView.postNoContent();
    webView.finishPage();
    await tester.pump();
    expect(events, everyElement(isA<LoymaxNoContent>()));
    expect(events, hasLength(2));
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(tester.getSize(find.byKey(_emptyKey)), Size.zero);
    expect(find.byType(_NativeView), findsNothing);

    webView.report('empty');
    await tester.pump(_renderDeadline);
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(tester.getSize(find.byKey(_emptyKey)), Size.zero);
    expect(phases, isEmpty);
    expect(platform.createdControllers, 1);
  });

  testWidgets(
    'a current ready result reveals cards and restores normal reload',
    (tester) async {
      await tester.pumpWidget(_carousel(controller));
      final webView = platform.webView;
      webView.startPage();
      webView.finishPage();
      webView.report('empty');
      await tester.pump();
      expect(controller.phase, LoymaxOffersPhase.empty);

      controller.reload();
      await tester.pump();
      webView.startPage();
      final superseded = webView.url;
      controller.reload();
      await tester.pump();
      webView.startPage();
      webView.finishPage();
      webView.finishPage(superseded);
      webView.report('ready', superseded);
      await tester.pump();
      expect(controller.phase, LoymaxOffersPhase.empty);
      expect(find.byType(_NativeView), findsNothing);

      webView.report('ready');
      await tester.pump();
      expect(controller.phase, LoymaxOffersPhase.ready);
      expect(find.byType(_NativeView), findsOneWidget);
      expect(find.byKey(_emptyKey), findsNothing);

      controller.reload();
      await tester.pump();
      webView.startPage();
      await tester.pump();
      expect(controller.phase, LoymaxOffersPhase.loading);
      expect(find.byKey(_loadingKey), findsOneWidget);

      webView.finishPage();
      await tester.pump();
      expect(controller.phase, LoymaxOffersPhase.ready);
      expect(find.byType(_NativeView), findsOneWidget);
      webView.report('ready');
      expect(platform.createdControllers, 1);
    },
  );

  testWidgets('shows the in-page data error and follows its in-page retry', (
    tester,
  ) async {
    final events = <LoymaxOfferEvent>[];
    await tester.pumpWidget(
      _carousel(
        controller,
        onEvent: events.add,
        errorBuilder: (_, _) => const Text('Host connection error'),
      ),
    );
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    webView.report('empty');
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);

    controller.reload();
    await tester.pump();
    webView.startPage();
    webView.finishPage();
    webView.postNoContent();
    webView.report('error');
    await tester.pump();
    expect(events.single, isA<LoymaxNoContent>());
    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(find.text('Host connection error'), findsNothing);
    expect(find.byType(_NativeView), findsOneWidget);
    expect(find.byKey(_emptyKey), findsNothing);

    webView.report('empty');
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(tester.getSize(find.byKey(_emptyKey)), Size.zero);

    webView.report('ready');
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(find.byType(_NativeView), findsOneWidget);
    expect(webView.requestCount, 2);
  });

  testWidgets(
    'an unresolved empty refresh reaches a retriable transport error',
    (tester) async {
      await tester.pumpWidget(_carousel(controller));
      final webView = platform.webView;
      webView.startPage();
      webView.finishPage();
      webView.report('empty');
      await tester.pump();
      expect(controller.phase, LoymaxOffersPhase.empty);

      controller.reload();
      await tester.pump();
      final timedOut = webView.url;
      webView.startPage();
      webView.finishPage();
      await tester.pump(_renderDeadline - const Duration(milliseconds: 1));
      expect(controller.phase, LoymaxOffersPhase.empty);
      expect(find.byKey(_emptyKey), findsOneWidget);
      expect(find.text('Retry'), findsNothing);

      await tester.pump(const Duration(milliseconds: 1));
      expect(controller.phase, LoymaxOffersPhase.error);
      expect(find.text('Retry'), findsOneWidget);
      expect(find.byType(_NativeView), findsNothing);

      webView.finishPage(timedOut);
      webView.report('ready', timedOut);
      await tester.pump();
      expect(controller.phase, LoymaxOffersPhase.error);

      await tester.tap(find.text('Retry'));
      await tester.pump();
      expect(webView.url, isNot(timedOut));
      expect(controller.phase, LoymaxOffersPhase.empty);
      expect(find.byKey(_emptyKey), findsOneWidget);

      webView.startPage();
      webView.finishPage();
      webView.report('ready');
      await tester.pump();
      expect(controller.phase, LoymaxOffersPhase.ready);
      expect(find.byType(_NativeView), findsOneWidget);
    },
  );

  testWidgets('ignores stale errors and latches a current main-frame error', (
    tester,
  ) async {
    await tester.pumpWidget(_carousel(controller));
    final webView = platform.webView;
    final first = webView.url;
    webView.startPage();
    webView.finishPage();
    webView.report('empty');
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);

    controller.reload();
    await tester.pump();
    final failed = webView.url;
    webView.startPage();
    webView.failResource(first);
    webView.failHttp(first);
    webView.failResource(failed.resolve('/asset.png'), isForMainFrame: false);
    webView.failHttp(failed.resolve('/asset.png'));
    webView.finishPage(first);
    webView.report('ready', first);
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(find.byKey(_emptyKey), findsOneWidget);
    expect(find.text('Retry'), findsNothing);

    webView.failResource(failed);
    webView.finishPage(failed);
    webView.report('ready', failed);
    webView.finishPage(failed);
    webView.report('empty', failed);
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.error);
    expect(find.text('Retry'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pump();
    webView.startPage();
    webView.finishPage(failed);
    webView.failResource(failed);
    webView.failHttp(failed);
    webView.report('ready', failed);
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(find.byKey(_emptyKey), findsOneWidget);

    webView.finishPage();
    webView.report('ready');
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(find.byType(_NativeView), findsOneWidget);
  });

  testWidgets('handles a WebKit HTTP failure without a request URL', (
    tester,
  ) async {
    await tester.pumpWidget(_carousel(controller));
    final webView = platform.webView;
    webView.failHttp(null);
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.loading);

    webView.startPage();
    webView.failHttp(null);
    webView.finishPage();
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.error);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.byType(_NativeView), findsNothing);
  });

  testWidgets('offers a retry if WebKit terminates its web content process', (
    tester,
  ) async {
    await tester.pumpWidget(_carousel(controller));
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.ready);

    webView.terminateWebProcess();
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.error);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('preserves tight parent constraints for a ready carousel', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 320,
            height: 400,
            child: LoymaxOffersCarousel(
              config: _config,
              partner: 'example',
              personUid: 'test',
              controller: controller,
              onEvent: (_) {},
              resizeAnimationDuration: null,
            ),
          ),
        ),
      ),
    );
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    await tester.pump();
    expect(tester.getSize(find.byType(_NativeView)), const Size(320, 400));
  });

  testWidgets('leaves the WebView visible for empty without a host builder', (
    tester,
  ) async {
    await tester.pumpWidget(_carousel(controller, hideEmpty: false));
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    webView.report('empty');
    await tester.pump();

    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(find.byType(_NativeView), findsOneWidget);
    expect(find.byKey(_loadingKey), findsNothing);
  });

  testWidgets('the default carousel still uses the original bridge and URL', (
    tester,
  ) async {
    await tester.pumpWidget(_carousel(controller, keepEmptyOnRefresh: false));
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    await tester.pump();

    expect(webView.url.queryParameters.containsKey(_loadParam), isFalse);
    expect(webView.hasCarouselObserver, isFalse);
    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(find.byType(_NativeView), findsOneWidget);

    webView.postNoContent();
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(find.byKey(_emptyKey), findsOneWidget);

    controller.reload();
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.loading);
    expect(find.byKey(_loadingKey), findsOneWidget);
  });

  testWidgets('enabling the option on a mounted carousel observes its reload', (
    tester,
  ) async {
    await tester.pumpWidget(_carousel(controller, keepEmptyOnRefresh: false));
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    await tester.pump();
    expect(webView.hasCarouselObserver, isFalse);

    await tester.pumpWidget(_carousel(controller));
    controller.reload();
    await tester.pump();
    webView.startPage();
    webView.finishPage();
    await tester.pump();
    expect(webView.url.queryParameters[_loadParam], isNotNull);
    expect(webView.hasCarouselObserver, isTrue);

    webView.report('empty');
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(tester.getSize(find.byKey(_emptyKey)), Size.zero);
    expect(platform.createdControllers, 1);
  });

  testWidgets('the full-screen view still uses the original bridge and URL', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LoymaxOffersView(
            config: _config,
            partner: 'example',
            personUid: 'test',
            controller: controller,
            onEvent: (_) {},
          ),
        ),
      ),
    );
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    await tester.pump();

    expect(webView.url.queryParameters.containsKey(_loadParam), isFalse);
    expect(webView.hasCarouselObserver, isFalse);
    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(find.byType(_NativeView), findsOneWidget);

    webView.postNoContent();
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(find.byType(_NativeView), findsOneWidget);
  });
}

Widget _carousel(
  LoymaxOffersController controller, {
  bool keepEmptyOnRefresh = true,
  bool hideEmpty = true,
  LoymaxErrorBuilder? errorBuilder,
  ValueChanged<LoymaxOfferEvent>? onEvent,
  ValueChanged<LoymaxOffersPhase>? onPhaseChange,
}) {
  return MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topCenter,
        child: LoymaxOffersCarousel(
          config: _config,
          partner: 'example',
          personUid: 'test',
          controller: controller,
          keepEmptyOnRefresh: keepEmptyOnRefresh,
          resizeAnimationDuration: null,
          loadingBuilder: (_) => const Text('Loading', key: _loadingKey),
          emptyBuilder:
              hideEmpty ? (_) => const SizedBox.shrink(key: _emptyKey) : null,
          errorBuilder: errorBuilder,
          onEvent: onEvent ?? (_) {},
          onPhaseChange: onPhaseChange,
        ),
      ),
    ),
  );
}

class _TestWebViewPlatform extends WebViewPlatform {
  late _TestWebViewController webView;
  int createdControllers = 0;

  @override
  PlatformWebViewController createPlatformWebViewController(
    PlatformWebViewControllerCreationParams params,
  ) {
    createdControllers++;
    return webView = _TestWebViewController(params);
  }

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(
    PlatformNavigationDelegateCreationParams params,
  ) => _TestNavigationDelegate(params);

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(
    PlatformWebViewWidgetCreationParams params,
  ) => _TestWebViewWidget(params);
}

class _TestWebViewController extends PlatformWebViewController {
  _TestWebViewController(super.params) : super.implementation();

  final _channels = <String, JavaScriptChannelParams>{};
  late _TestNavigationDelegate _delegate;
  late Uri url;
  bool hasCarouselObserver = false;
  int requestCount = 0;

  void startPage() => _delegate.started(url.toString());

  void finishPage([Uri? loaded]) =>
      _delegate.finished((loaded ?? url).toString());

  void postNoContent() {
    _post(_config.jsBridgeName, {'event': 'no_content', 'source': 'carousel'});
  }

  void report(String phase, [Uri? loaded]) {
    _post(_stateChannel, {
      'load': int.parse((loaded ?? url).queryParameters[_loadParam]!),
      'phase': phase,
    });
  }

  void _post(String channel, Map<String, Object> message) {
    _channels[channel]!.onMessageReceived(
      JavaScriptMessage(message: jsonEncode(message)),
    );
  }

  void failResource(Uri uri, {bool isForMainFrame = true}) {
    _delegate.failed(
      WebResourceError(
        errorCode: -1,
        description: 'Test resource failure',
        isForMainFrame: isForMainFrame,
        url: uri.toString(),
      ),
    );
  }

  void terminateWebProcess() {
    _delegate.failed(
      const WebResourceError(
        errorCode: 2,
        description: 'Web content process terminated',
        errorType: WebResourceErrorType.webContentProcessTerminated,
        isForMainFrame: true,
      ),
    );
  }

  void failHttp(Uri? uri) {
    _delegate.httpFailed(
      HttpResponseError(
        request: uri == null ? null : WebResourceRequest(uri: uri),
        response: WebResourceResponse(uri: uri, statusCode: 503),
      ),
    );
  }

  @override
  Future<void> setJavaScriptMode(JavaScriptMode javaScriptMode) async {}

  @override
  Future<void> setBackgroundColor(Color color) async {}

  @override
  Future<void> addJavaScriptChannel(JavaScriptChannelParams params) async {
    _channels[params.name] = params;
  }

  @override
  Future<void> setPlatformNavigationDelegate(
    PlatformNavigationDelegate handler,
  ) async {
    _delegate = handler as _TestNavigationDelegate;
  }

  @override
  Future<void> loadRequest(LoadRequestParams params) async {
    requestCount++;
    url = params.uri;
  }

  @override
  Future<void> runJavaScript(String javaScript) async {
    hasCarouselObserver |= javaScript.contains(_stateChannel);
  }

  @override
  bool supportsSetScrollBarsEnabled() => false;
}

class _TestNavigationDelegate extends PlatformNavigationDelegate {
  _TestNavigationDelegate(super.params) : super.implementation();

  late PageEventCallback started;
  late PageEventCallback finished;
  late WebResourceErrorCallback failed;
  late HttpResponseErrorCallback httpFailed;

  @override
  Future<void> setOnPageStarted(PageEventCallback onPageStarted) async {
    started = onPageStarted;
  }

  @override
  Future<void> setOnPageFinished(PageEventCallback onPageFinished) async {
    finished = onPageFinished;
  }

  @override
  Future<void> setOnWebResourceError(WebResourceErrorCallback callback) async {
    failed = callback;
  }

  @override
  Future<void> setOnHttpError(HttpResponseErrorCallback onHttpError) async {
    httpFailed = onHttpError;
  }
}

class _TestWebViewWidget extends PlatformWebViewWidget {
  _TestWebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const _NativeView();
}

class _NativeView extends StatelessWidget {
  const _NativeView();

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
