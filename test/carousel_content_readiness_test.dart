import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loymax_personal_offers/loymax_personal_offers.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

const _config = LoymaxOffersConfig(
  baseUrl: 'https://example.test/offers',
  jsBridgeName: 'TestOffersBridge',
);

void main() {
  late _TestWebViewPlatform platform;
  late LoymaxOffersController controller;

  setUp(() {
    platform = _TestWebViewPlatform();
    WebViewPlatform.instance = platform;
    controller = LoymaxOffersController();
  });

  tearDown(() {
    controller.dispose();
  });

  testWidgets('reload waits for the current page and reuses the controller', (
    tester,
  ) async {
    await tester.pumpWidget(
      _carousel(controller, waitForContent: true, hideEmpty: true),
    );
    final webView = platform.webView;

    webView.startPage();
    webView.finishPage();
    expect(controller.phase, LoymaxOffersPhase.loading);
    final firstNavigation = webView.observedNavigation;
    expect(webView.observerScript, contains('window["TestOffersBridge"]'));

    webView.reportRender(firstNavigation, 'empty');
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(find.byType(_NativeView), findsNothing);

    controller.reload();
    webView.reportRender(firstNavigation, 'ready');
    expect(controller.phase, LoymaxOffersPhase.loading);
    webView.startPage();
    webView.postEvent('no_content');
    expect(controller.phase, LoymaxOffersPhase.loading);
    webView.postEvent('content_ready');
    expect(controller.phase, LoymaxOffersPhase.loading);
    webView.finishPage();
    final secondNavigation = webView.observedNavigation;

    webView.reportRender(firstNavigation, 'ready');
    expect(controller.phase, LoymaxOffersPhase.loading);
    webView.reportRender(secondNavigation, 'ready');
    await tester.pump();

    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(find.byType(_NativeView), findsOneWidget);
    expect(platform.createdControllers, 1);
    expect(webView.requestCount, 2);
  });

  testWidgets('shows the web empty screen and still delivers no_content', (
    tester,
  ) async {
    final events = <LoymaxOfferEvent>[];
    await tester.pumpWidget(
      _carousel(controller, waitForContent: true, onEvent: events.add),
    );
    final webView = platform.webView;

    webView.startPage();
    webView.postEvent('no_content');
    expect(controller.phase, LoymaxOffersPhase.loading);
    expect(events.single, isA<LoymaxNoContent>());

    webView.finishPage();
    webView.reportRender(webView.observedNavigation, 'empty', hasGrid: false);
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);
    expect(find.byType(_NativeView), findsOneWidget);
  });

  testWidgets('shows the web error screen when no replacement is supplied', (
    tester,
  ) async {
    await tester.pumpWidget(_carousel(controller, waitForContent: true));
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    webView.reportRender(webView.observedNavigation, 'error');
    await tester.pump();

    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(find.byType(_NativeView), findsOneWidget);
    expect(find.text('Failed to load personal offers'), findsNothing);
  });

  testWidgets('uses the supplied error builder for a web-rendered error', (
    tester,
  ) async {
    await tester.pumpWidget(
      _carousel(
        controller,
        waitForContent: true,
        errorBuilder: (_, _) => const Text('Host error'),
      ),
    );
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    webView.reportRender(webView.observedNavigation, 'error', hasGrid: false);
    await tester.pump();

    expect(controller.phase, LoymaxOffersPhase.error);
    expect(find.text('Host error'), findsOneWidget);
    expect(find.byType(_NativeView), findsNothing);
  });

  testWidgets('missing terminal state in the offers grid can be retried', (
    tester,
  ) async {
    await tester.pumpWidget(_carousel(controller, waitForContent: true));
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    webView.reportRender(webView.observedNavigation, null);
    await tester.pump(const Duration(seconds: 9));
    expect(controller.phase, LoymaxOffersPhase.loading);
    await tester.pump(const Duration(seconds: 1));

    expect(controller.phase, LoymaxOffersPhase.error);
    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.loading);
    expect(webView.requestCount, 2);
  });

  testWidgets('reveals an unknown layout after the new load finishes waiting', (
    tester,
  ) async {
    await tester.pumpWidget(_carousel(controller, waitForContent: true));
    final webView = platform.webView;
    webView.startPage();
    webView.finishPage();
    final firstNavigation = webView.observedNavigation;
    webView.reportRender(firstNavigation, null);
    await tester.pump(const Duration(seconds: 9));

    controller.reload();
    webView.startPage();
    webView.finishPage();
    webView.reportRender(webView.observedNavigation, null, hasGrid: false);
    webView.reportRender(firstNavigation, null);
    await tester.pump(const Duration(seconds: 2));
    expect(controller.phase, LoymaxOffersPhase.loading);

    await tester.pump(const Duration(seconds: 8));
    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(find.byType(_NativeView), findsOneWidget);
  });

  testWidgets('main-frame errors and retries keep their existing behavior', (
    tester,
  ) async {
    await tester.pumpWidget(_carousel(controller, waitForContent: true));
    final webView = platform.webView;

    webView.startPage();
    webView.finishPage();
    final failedNavigation = webView.observedNavigation;
    webView.failResource(isForMainFrame: false);
    expect(controller.phase, LoymaxOffersPhase.loading);
    webView.failHttp(webView.url.resolve('/assets/icon.png'));
    expect(controller.phase, LoymaxOffersPhase.loading);
    webView.failHttp(webView.url);
    webView.reportRender(failedNavigation, 'ready');
    webView.finishPage();
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.error);

    await tester.tap(find.text('Retry'));
    await tester.pump();
    webView.failResource(isForMainFrame: true);
    expect(controller.phase, LoymaxOffersPhase.loading);
    webView.startPage();
    webView.finishPage();
    webView.reportRender(webView.observedNavigation, 'ready');
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(platform.createdControllers, 1);
    webView.failResource(isForMainFrame: true);
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.error);
  });

  testWidgets(
    'default carousel still reports readiness on document completion',
    (tester) async {
      await tester.pumpWidget(_carousel(controller));
      final webView = platform.webView;
      webView.startPage();
      webView.finishPage();
      await tester.pump();

      expect(controller.phase, LoymaxOffersPhase.ready);
      expect(webView.observerScript, isNull);
    },
  );

  testWidgets('full-screen view retains document readiness and empty events', (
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

    expect(controller.phase, LoymaxOffersPhase.ready);
    expect(webView.observerScript, isNull);

    webView.postEvent('no_content');
    await tester.pump();
    expect(controller.phase, LoymaxOffersPhase.empty);
  });
}

Widget _carousel(
  LoymaxOffersController controller, {
  bool waitForContent = false,
  bool hideEmpty = false,
  LoymaxErrorBuilder? errorBuilder,
  ValueChanged<LoymaxOfferEvent>? onEvent,
}) {
  return MaterialApp(
    home: Scaffold(
      body: LoymaxOffersCarousel(
        config: _config,
        partner: 'example',
        personUid: 'test',
        controller: controller,
        waitForContent: waitForContent,
        resizeAnimationDuration: null,
        loadingBuilder: (_) => const SizedBox.shrink(),
        emptyBuilder: hideEmpty ? (_) => const SizedBox.shrink() : null,
        errorBuilder: errorBuilder,
        onEvent: onEvent ?? (_) {},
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
  late Uri _url;
  String? observerScript;
  int requestCount = 0;

  Uri get url => _url;

  int get observedNavigation =>
      int.parse(RegExp(r'navigation: (\d+)').firstMatch(observerScript!)![1]!);

  void startPage() => _delegate.started(_url.toString());
  void finishPage() => _delegate.finished(_url.toString());

  void postEvent(String event) {
    _post({'event': event, 'source': 'carousel'});
  }

  void reportRender(int navigation, String? phase, {bool hasGrid = true}) {
    _post({
      'event': '_loymax_carousel_render_state',
      'source': 'carousel',
      'navigation': navigation,
      'hasGrid': hasGrid,
      'phase': phase,
    });
  }

  void _post(Map<String, Object?> event) {
    _channels[_config.jsBridgeName]!.onMessageReceived(
      JavaScriptMessage(message: jsonEncode(event)),
    );
  }

  void failResource({required bool isForMainFrame}) {
    _delegate.failed(
      WebResourceError(
        errorCode: -1,
        description: 'Test resource failure',
        isForMainFrame: isForMainFrame,
      ),
    );
  }

  void failHttp(Uri uri) {
    _delegate.httpFailed(
      HttpResponseError(
        request: WebResourceRequest(uri: uri),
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
    _url = params.uri;
  }

  @override
  Future<void> runJavaScript(String javaScript) async {
    if (javaScript.contains('_loymax_carousel_render_state')) {
      observerScript = javaScript;
    }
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
