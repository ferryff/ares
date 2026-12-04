import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/hermes_sign_in.dart';
import 'package:hermes_android/core/services/notification_prefs.dart';
import 'package:hermes_android/core/services/server_profile_switcher.dart';
import 'package:hermes_android/core/services/turn_notification_service.dart';
import 'package:hermes_android/core/services/ws_client.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:hermes_android/nextgen/data/nextgen_gateway.dart';
import 'package:hermes_android/nextgen/nextgen_home.dart';
import 'package:hermes_android/nextgen/nextgen_preferences.dart';
import 'package:hermes_android/nextgen/theme/nextgen_theme.dart';
import 'package:hermes_android/nextgen/ui/chat_view.dart';
import 'package:hermes_android/nextgen/ui/nextgen_scope.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemCredStore implements CredentialStore {
  final Map<String, String> _map = {};

  @override
  String? readCached(String key) => _map[key];

  @override
  Future<String?> read(String key) async => _map[key];

  @override
  Future<void> write(String key, String value) async => _map[key] = value;

  @override
  Future<void> delete(String key) async => _map.remove(key);
}

class _CapturingSink implements TurnNotificationSink {
  final List<TurnNotification> shown = [];
  final List<int> cancelled = [];

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> checkPermission() async => true;

  @override
  Future<bool> requestPermission() async => true;

  @override
  Future<void> show(TurnNotification notification) async =>
      shown.add(notification);

  @override
  Future<void> cancel(int id) async => cancelled.add(id);

  @override
  Future<void> cancelAll() async {}

  @override
  Future<NotificationResponse?> takeInitialLaunchResponse() async => null;
}

class _TrackedNextGenGateway extends NextGenGateway {
  _TrackedNextGenGateway(super.connection)
    : super(
        dashboard: DashboardClient.fromConnection(
          connection,
          httpClient: MockClient((req) async {
            final p = req.url.queryParameters['profile'] ?? 'default';
            if (req.url.path.endsWith('/api/sessions')) {
              return http.Response(
                jsonEncode({
                  'sessions': [
                    {
                      'id': 'shared-session',
                      'title': 'Chat ($p)',
                      'model': 'hermes',
                      'source': 'web',
                      'message_count': 1,
                      'started_at': 1700000000,
                    },
                  ],
                  'total': 1,
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            if (req.url.path.contains('/messages')) {
              return http.Response(
                jsonEncode({'messages': const []}),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            return http.Response(
              jsonEncode({'ok': true}),
              200,
              headers: {'content-type': 'application/json'},
            );
          }),
        ),
      );

  bool disposed = false;
  final List<String> calledMethods = [];

  @override
  void start() {}

  final WsClient _socket = WsClient('https://hermes.test'); // Never connected.

  @override
  Future<WsClient> connected({
    Duration timeout = const Duration(seconds: 20),
  }) async => _socket;

  @override
  Future<Map<String, dynamic>> call(
    String method,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    calledMethods.add(method);
    if (method == 'session.resume') {
      return {
        'session_id': 'shared-session',
        'running': false,
        'open_requests': const [],
      };
    }
    return const {};
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

Future<void> _settle(WidgetTester tester, {int count = 8}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    notificationPrefs.value = NotificationPrefs.defaults;
    nextGenEnabled.value = true;
    nextGenOpenRequest.value = null;
    nextGenNotificationAnswer.value = null;
    pendingWindowsToastTarget = null;
    nextGenTurnActive.value = false;
  });

  tearDown(() {
    nextGenEnabled.value = false;
    nextGenOpenRequest.value = null;
    nextGenNotificationAnswer.value = null;
    pendingWindowsToastTarget = null;
    nextGenTurnActive.value = false;
  });

  testWidgets(
    'NextGen preserves running turn across A->B->A with held event delivery, approval, and foreground work aggregation',
    (tester) async {
      final prefs = await SharedPreferences.getInstance();
      final manager = ConnectionManager(
        prefs,
        credentialStore: _MemCredStore(),
        nativePushSupported: false,
      );
      final saved = await manager.saveSingleLoginConnection(
        url: GatewayUrl.parse('https://hermes.test/dash'),
        signInMethod: 'token',
        label: 'Hermes',
        deploymentToken: 'tok-1',
      );
      await manager.setGatewayProfile(saved.id, 'work');
      await NextGenPreferences.setCurrentConnectionId(prefs, saved.id);
      await NextGenPreferences.setLastSession(
        prefs,
        saved.id,
        'shared-session',
        profile: 'work',
      );

      final created = <_TrackedNextGenGateway>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: NextGenHome(
            connManager: manager,
            testGatewayFactory: (c) {
              final g = _TrackedNextGenGateway(c);
              created.add(g);
              return g;
            },
            testProfileLoader: () async => const ServerProfileDirectory(
              profiles: [
                ServerProfileOption(name: 'work'),
                ServerProfileOption(name: 'home'),
              ],
            ),
          ),
        ),
      );
      await _settle(tester);

      // Open the chat from the landing's Rooms tab so work has a mounted
      // NgChatController.
      await tester.tap(find.text('Rooms'));
      await _settle(tester);
      await tester.tap(
        find.byKey(const ValueKey('ng-rooms-row-shared-session')),
      );
      await _settle(tester);

      final workGw = created.single;
      expect(workGw.profile, 'work');
      final workChat = tester.widget<NgChatView>(find.byType(NgChatView)).chat;
      expect(workChat.storedId, 'shared-session');

      // Start a long-running turn on work.
      workGw.debugEmit(
        StreamEvent(
          type: 'message.start',
          data: {},
          sessionId: 'shared-session',
        ),
      );
      await _settle(tester);
      expect(workChat.running, isTrue);
      expect(nextGenTurnActive.value, isTrue);

      // Switch work -> home via NgScope.switchServerProfile.
      final scopeOnWork = NgScope.of(tester.element(find.byType(NgChatView)));
      await scopeOnWork.switchServerProfile!('home');
      await _settle(tester);

      // Work gateway must NOT be disposed, must NOT cancel the turn, and
      // foreground work indicator must stay active for retained work!
      expect(
        workGw.disposed,
        isFalse,
        reason: 'Running work gateway must be retained across profile switch',
      );
      expect(
        workGw.calledMethods.where(
          (m) => m.contains('cancel') || m.contains('stop'),
        ),
        isEmpty,
        reason: 'Switching profiles must never cancel the running server turn',
      );
      expect(
        nextGenTurnActive.value,
        isTrue,
        reason:
            'Foreground work indicator must aggregate retained running work',
      );
      expect(created, hasLength(2));
      expect(created.last.profile, 'home');

      // While viewing home, deliver streaming delta + approval request to work!
      workGw.debugEmit(
        StreamEvent(
          type: 'message.delta',
          data: {'text': 'Private work progress chunk'},
          sessionId: 'shared-session',
        ),
      );
      final workApprovalResponses = <Map<String, dynamic>>[];
      workGw.debugRequest(
        GatewayServerRequest.synthetic(
          id: 'req-work-1',
          method: 'approval',
          params: const {
            'session_id': 'shared-session',
            'command': 'deploy-prod.sh',
          },
          respond: (r) {
            workApprovalResponses.add(r);
            return true;
          },
        ),
      );
      await _settle(tester);

      // Home UI must NOT show work's streamed text or approval command.
      expect(find.textContaining('Private work progress chunk'), findsNothing);
      expect(find.textContaining('deploy-prod.sh'), findsNothing);

      // Switch back home -> work.
      final scopeOnHome = NgScope.of(
        tester.element(find.byType(Scaffold).first),
      );
      await scopeOnHome.switchServerProfile!('work');
      await _settle(tester);

      // Must reuse the EXACT SAME work gateway and chat controller!
      expect(
        created.where((g) => g.profile == 'work'),
        hasLength(1),
        reason: 'Returning to work must reuse the retained work gateway',
      );
      final returnedChat = tester
          .widget<NgChatView>(find.byType(NgChatView))
          .chat;
      expect(
        returnedChat,
        same(workChat),
        reason: 'Returning to work must reuse the retained NgChatController',
      );
      expect(
        find.textContaining('Private work progress chunk'),
        findsOneWidget,
      );
      expect(returnedChat.request?.request.id, 'req-work-1');

      // Answer approval on returned work chat -> delivered to work's socket.
      returnedChat.answerApproval('once');
      await _settle(tester);
      expect(workApprovalResponses, [
        {'choice': 'once'},
      ]);

      // Complete turn while parked on home: indicator clears & returning sees completion.
      await NgScope.of(
        tester.element(find.byType(NgChatView)),
      ).switchServerProfile!('home');
      await _settle(tester);
      expect(nextGenTurnActive.value, isTrue);

      workGw.debugEmit(
        StreamEvent(
          type: 'message.delta',
          data: {'text': ' — final answer'},
          sessionId: 'shared-session',
        ),
      );
      workGw.debugEmit(
        StreamEvent(
          type: 'message.complete',
          data: {'status': 'complete'},
          sessionId: 'shared-session',
        ),
      );
      await _settle(tester);
      expect(
        nextGenTurnActive.value,
        isFalse,
        reason:
            'Foreground work indicator must clear once retained turn settles',
      );

      await NgScope.of(
        tester.element(find.byType(Scaffold).first),
      ).switchServerProfile!('work');
      await _settle(tester);
      expect(find.textContaining('final answer'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
    },
  );

  testWidgets(
    'NextGen disposes idle profiles immediately and revokes all retained siblings on sign-out',
    (tester) async {
      final prefs = await SharedPreferences.getInstance();
      final manager = ConnectionManager(
        prefs,
        credentialStore: _MemCredStore(),
        nativePushSupported: false,
      );
      final saved = await manager.saveSingleLoginConnection(
        url: GatewayUrl.parse('https://hermes.test/dash'),
        signInMethod: 'token',
        label: 'Hermes',
        deploymentToken: 'tok-1',
      );
      await manager.setGatewayProfile(saved.id, 'work');
      await NextGenPreferences.setCurrentConnectionId(prefs, saved.id);
      await NextGenPreferences.setLastSession(
        prefs,
        saved.id,
        'shared-session',
        profile: 'work',
      );

      final created = <_TrackedNextGenGateway>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: NextGenHome(
            connManager: manager,
            testGatewayFactory: (c) {
              final g = _TrackedNextGenGateway(c);
              created.add(g);
              return g;
            },
          ),
        ),
      );
      await _settle(tester);

      // 1) Idle switches: work (idle) -> home (idle) -> staging (idle) must
      //    dispose each idle gateway immediately (no unbounded idle retention).
      await NgScope.of(
        tester.element(find.byType(Scaffold).first),
      ).switchServerProfile!('home');
      await _settle(tester);
      expect(created[0].disposed, isTrue, reason: 'Idle work must be disposed');

      // 2) Start a running turn in staging, switch to prod, then sign out ->
      //    BOTH prod and retained staging must be disposed immediately!
      await NextGenPreferences.setLastSession(
        prefs,
        saved.id,
        'shared-session',
        profile: 'staging',
      );
      await NgScope.of(
        tester.element(find.byType(Scaffold).first),
      ).switchServerProfile!('staging');
      await _settle(tester);
      expect(created[1].disposed, isTrue, reason: 'Idle home must be disposed');

      final stagingGw = created[2];
      stagingGw.debugEmit(
        StreamEvent(
          type: 'message.start',
          data: {},
          sessionId: 'shared-session',
        ),
      );
      await _settle(tester);
      expect(nextGenTurnActive.value, isTrue);

      await NgScope.of(
        tester.element(find.byType(NgChatView)),
      ).switchServerProfile!('prod');
      await _settle(tester);
      expect(stagingGw.disposed, isFalse);
      final prodGw = created[3];

      final scope = NgScope.of(tester.element(find.byType(Scaffold).first));
      await scope.signOut(prodGw.connection);
      await _settle(tester);

      expect(
        stagingGw.disposed,
        isTrue,
        reason: 'Sign-out must revoke all retained sibling gateways',
      );
      expect(prodGw.disposed, isTrue);
      expect(nextGenTurnActive.value, isFalse);

      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
    },
  );

  testWidgets(
    'Retained parked NextGen gateway posts one background notification without duplicates on return',
    (tester) async {
      final sink = _CapturingSink();
      TurnNotificationService.debugShared = TurnNotificationService(sink: sink);
      await TurnNotificationService.shared.ensureInitialized(
        refreshPermission: false,
      );
      addTearDown(() => TurnNotificationService.debugShared = null);

      final prefs = await SharedPreferences.getInstance();
      final manager = ConnectionManager(
        prefs,
        credentialStore: _MemCredStore(),
        nativePushSupported: false,
      );
      final saved = await manager.saveSingleLoginConnection(
        url: GatewayUrl.parse('https://hermes.test/dash'),
        signInMethod: 'token',
        label: 'Hermes',
        deploymentToken: 'tok-1',
      );
      await manager.setGatewayProfile(saved.id, 'work');
      await NextGenPreferences.setCurrentConnectionId(prefs, saved.id);

      final created = <_TrackedNextGenGateway>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: NextGenHome(
            connManager: manager,
            testGatewayFactory: (c) {
              final g = _TrackedNextGenGateway(c);
              created.add(g);
              return g;
            },
          ),
        ),
      );
      await _settle(tester);

      await tester.tap(find.text('Rooms'));
      await _settle(tester);
      await tester.tap(
        find.byKey(const ValueKey('ng-rooms-row-shared-session')),
      );
      await _settle(tester);

      final workGw = created.single;
      workGw.debugEmit(
        StreamEvent(
          type: 'message.start',
          data: {},
          sessionId: 'shared-session',
        ),
      );
      await _settle(tester);

      // Switch to home while work is still running.
      await NgScope.of(
        tester.element(find.byType(NgChatView)),
      ).switchServerProfile!('home');
      await _settle(tester);

      // Background the app, then deliver an approval & reply completion on parked work.
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();

      workGw.debugRequest(
        GatewayServerRequest.synthetic(
          id: 'req-bg-1',
          method: 'approval',
          params: const {'session_id': 'shared-session', 'command': 'echo bg'},
          respond: (_) => true,
        ),
      );
      await _settle(tester);

      final approvals = sink.shown
          .where((n) => n.kind == HermesNotificationKind.approval)
          .toList();
      expect(approvals, hasLength(1));
      final payload =
          jsonDecode(approvals.single.payload) as Map<String, dynamic>;
      expect(payload['profile'], 'work');
      expect(payload['approvalAccount'], isNotNull);
      expect(payload['approvalMutation'], isNotNull);

      // Return to foreground and switch back to work: no duplicate notification!
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await _settle(tester);

      await NgScope.of(
        tester.element(find.byType(Scaffold).first),
      ).switchServerProfile!('work');
      await _settle(tester);

      // Background again while the same request is still open -> must NOT post a second time.
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await _settle(tester);

      expect(
        sink.shown.where((n) => n.kind == HermesNotificationKind.approval),
        hasLength(1),
        reason: 'Same request must never produce duplicate notifications',
      );

      await tester.pumpWidget(const SizedBox());
      await _settle(tester);
    },
  );
}
