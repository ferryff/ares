import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/session_list_screen.dart';
import 'package:hermes_android/core/screens/workspace_screen.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/gateway_turn_application_controller.dart';
import 'package:hermes_android/core/services/hermes_sign_in.dart';
import 'package:hermes_android/core/services/server_profile_switcher.dart';
import 'package:hermes_android/core/services/ws_client.dart';
import 'package:hermes_android/core/theme/hermes_theme.dart';
import 'package:hermes_android/core/widgets/hermes_components.dart';
import 'package:hermes_android/core/widgets/server_profile_sheet.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:hermes_android/nextgen/data/nextgen_gateway.dart';
import 'package:hermes_android/nextgen/nextgen_home.dart';
import 'package:hermes_android/nextgen/nextgen_l10n.dart';
import 'package:hermes_android/nextgen/nextgen_preferences.dart';
import 'package:hermes_android/nextgen/theme/nextgen_theme.dart';
import 'package:hermes_android/nextgen/ui/settings_page.dart';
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

SavedConnection _singleLogin({
  String id = 'srv-1',
  String label = 'Hermes Host',
  String? profile,
}) => SavedConnection(
  id: id,
  label: label,
  host: 'hermes.test',
  port: 443,
  apiKey: '',
  useHttps: true,
  singleLogin: true,
  signInMethod: 'token',
  desktopGatewayUrl: 'https://hermes.test/dash',
  dashboardPrefix: '/dash',
  deploymentToken: 'tok-1',
  gatewayProfile: profile,
);

SavedConnection _legacyApiOnly({
  String id = 'api-1',
  String label = 'Legacy API',
}) => SavedConnection(
  id: id,
  label: label,
  host: '192.168.1.5',
  port: 8642,
  apiKey: 'secret-key',
  singleLogin: false,
);

class _FakeNextGenGateway extends NextGenGateway {
  _FakeNextGenGateway(
    super.connection, {
    required this.sessionsByProfile,
    Completer<List<Session>>? delayedSessions,
  }) : super(
         dashboard: DashboardClient.fromConnection(
           connection,
           httpClient: MockClient((req) async {
             final p = req.url.queryParameters['profile'] ?? 'default';
             if (req.url.path.endsWith('/api/sessions')) {
               final list = delayedSessions != null
                   ? await delayedSessions.future
                   : (sessionsByProfile[p] ?? const <Session>[]);
               return http.Response(
                 jsonEncode({
                   'sessions': [
                     for (final s in list)
                       {
                         'id': s.id,
                         'title': s.title,
                         'model': s.model,
                         'source': s.source,
                         'message_count': s.messageCount,
                         'started_at': s.startedAt,
                       },
                   ],
                   'total': list.length,
                 }),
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

  final Map<String, List<Session>> sessionsByProfile;

  @override
  void start() {}

  final WsClient _socket = WsClient('https://hermes.test'); // Never connected.

  @override
  Future<WsClient> connected({
    Duration timeout = const Duration(seconds: 20),
  }) async => _socket;
}

Session _session(String id, String title) => Session(
  id: id,
  title: title,
  model: 'hermes',
  source: 'web',
  messageCount: 2,
  isActive: false,
  preview: 'preview',
  startedAt: 1700000000,
);

Future<void> _settleFrames(WidgetTester tester, {int count = 10}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('NextGen server profile switcher (narrow & wide)', () {
    for (final layout in [
      (name: 'narrow', size: const Size(393, 852), wide: false),
      (name: 'wide', size: const Size(1100, 800), wide: true),
    ]) {
      testWidgets(
        'discovers profiles, switches and switches back, persists across relaunch, and keeps gateway switcher accessible (${layout.name})',
        (tester) async {
          tester.view.physicalSize = layout.size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);

          final prefs = await SharedPreferences.getInstance();
          final creds = _MemCredStore();
          final manager = ConnectionManager(
            prefs,
            credentialStore: creds,
            nativePushSupported: false,
          );
          final saved = await manager.saveSingleLoginConnection(
            url: GatewayUrl.parse('https://hermes.test/dash'),
            signInMethod: 'token',
            label: 'Hermes Host',
            deploymentToken: 'tok-1',
          );
          await manager.saveSingleLoginConnection(
            url: GatewayUrl.parse('https://second.test/dash'),
            signInMethod: 'token',
            label: 'Second Server',
            deploymentToken: 'tok-2',
          );
          await NextGenPreferences.setCurrentConnectionId(prefs, saved.id);

          final sessionsByProfile = {
            'default': [_session('s-def', 'Default Chat')],
            'work': [_session('s-work', 'Work Chat')],
          };
          final createdProfiles = <String?>[];

          Widget buildHome() => MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
            builder: (context, child) => NgLocalizationScope(child: child!),
            home: NextGenHome(
              connManager: manager,
              testGatewayFactory: (conn) {
                createdProfiles.add(conn.gatewayProfile);
                return _FakeNextGenGateway(
                  conn,
                  sessionsByProfile: sessionsByProfile,
                );
              },
              testProfileLoader: () async => const ServerProfileDirectory(
                profiles: [
                  ServerProfileOption(name: 'default', isDefault: true),
                  ServerProfileOption(
                    name: 'work',
                    model: 'claude-opus',
                    description: 'Work profile',
                  ),
                ],
                serverCurrentProfile: 'default',
              ),
            ),
          );

          await tester.pumpWidget(buildHome());
          await _settleFrames(tester);

          Future<void> openSidebarIfNeeded() async {
            if (!layout.wide) {
              final btn = find.byKey(const ValueKey('ng-sidebar-button'));
              if (btn.evaluate().isNotEmpty) {
                await tester.tap(btn);
                await _settleFrames(tester);
              }
            }
          }

          await openSidebarIfNeeded();

          // Both distinct pickers are reachable!
          expect(
            find.byKey(const ValueKey('ng-server-profile-button')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('ng-gateway-switcher-button')),
            findsOneWidget,
          );
          expect(find.text('Default Chat'), findsWidgets);

          // Tap server profile picker and switch to "work".
          await tester.tap(
            find.byKey(const ValueKey('ng-server-profile-button')),
          );
          await _settleFrames(tester);
          expect(find.text('Server profiles'), findsOneWidget);
          await tester.tap(
            find.byKey(const ValueKey('server-profile-option-work')),
          );
          await _settleFrames(tester);

          // Persisted on SAME saved connection without duplicates!
          final afterWork = await manager.loadConnectionsWithSecrets();
          expect(afterWork, hasLength(2));
          expect(
            afterWork.firstWhere((c) => c.id == saved.id).gatewayProfile,
            'work',
          );
          expect(createdProfiles.last, 'work');

          await openSidebarIfNeeded();
          expect(find.text('Work Chat'), findsWidgets);
          expect(find.text('Default Chat'), findsNothing);

          // Verify saved-gateway switcher still lists both servers!
          await tester.tap(
            find.byKey(const ValueKey('ng-gateway-switcher-button')),
          );
          await _settleFrames(tester);
          expect(find.text('Second Server'), findsOneWidget);
          Navigator.of(tester.element(find.text('Second Server'))).pop();
          await _settleFrames(tester);

          // Relaunch: NextGenHome remount restores "work" automatically!
          await tester.pumpWidget(const SizedBox.shrink());
          await _settleFrames(tester);
          await tester.pumpWidget(buildHome());
          await _settleFrames(tester);
          expect(createdProfiles.last, 'work');

          // Switch back to Server default.
          await openSidebarIfNeeded();
          await tester.tap(
            find.byKey(const ValueKey('ng-server-profile-button')),
          );
          await _settleFrames(tester);
          await tester.tap(
            find.byKey(const ValueKey('server-profile-option-server-default')),
          );
          await _settleFrames(tester);
          expect(createdProfiles.last, isNull);
          expect(
            (await manager.loadConnectionsWithSecrets())
                .firstWhere((c) => c.id == saved.id)
                .gatewayProfile,
            isNull,
          );

          await tester.pumpWidget(const SizedBox.shrink());
          await _settleFrames(tester);
        },
      );
    }

    testWidgets(
      'delayed stale session response from old profile does not enter replacement profile',
      (tester) async {
        tester.view.physicalSize = const Size(1100, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final prefs = await SharedPreferences.getInstance();
        final manager = ConnectionManager(
          prefs,
          credentialStore: _MemCredStore(),
          nativePushSupported: false,
        );
        await manager.saveSingleLoginConnection(
          url: GatewayUrl.parse('https://hermes.test/dash'),
          signInMethod: 'token',
          label: 'Hermes Host',
          deploymentToken: 'tok-1',
        );

        final staleCompleter = Completer<List<Session>>();

        await tester.pumpWidget(
          MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
            builder: (context, child) => NgLocalizationScope(child: child!),
            home: NextGenHome(
              connManager: manager,
              testGatewayFactory: (conn) => _FakeNextGenGateway(
                conn,
                delayedSessions: conn.gatewayProfile == null
                    ? staleCompleter
                    : null,
                sessionsByProfile: {
                  'work': [_session('s-work', 'Fresh Work Chat')],
                },
              ),
              testProfileLoader: () async => const ServerProfileDirectory(
                profiles: [
                  ServerProfileOption(name: 'default', isDefault: true),
                  ServerProfileOption(name: 'work'),
                ],
              ),
            ),
          ),
        );
        await _settleFrames(tester);

        // Switch to work while default's session load is still in flight.
        await tester.tap(
          find.byKey(const ValueKey('ng-server-profile-button')),
        );
        await _settleFrames(tester);
        await tester.tap(
          find.byKey(const ValueKey('server-profile-option-work')),
        );
        await _settleFrames(tester);
        expect(find.text('Fresh Work Chat'), findsOneWidget);

        // Complete the stale response from the disposed default gateway.
        staleCompleter.complete([_session('s-stale', 'Stale Default Leak')]);
        await _settleFrames(tester);

        expect(find.text('Fresh Work Chat'), findsOneWidget);
        expect(find.text('Stale Default Leak'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await _settleFrames(tester);
      },
    );

    testWidgets(
      'legacy API-only connection hides NextGen server profile switcher and Settings does zero eager profile discovery',
      (tester) async {
        tester.view.physicalSize = const Size(1100, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final prefs = await SharedPreferences.getInstance();
        final manager = ConnectionManager(
          prefs,
          credentialStore: _MemCredStore(),
          nativePushSupported: false,
        );
        await manager.saveConnection(
          'Legacy API',
          '192.168.1.5',
          8642,
          'api-secret',
        );
        var profileLoads = 0;

        await tester.pumpWidget(
          MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
            builder: (context, child) => NgLocalizationScope(child: child!),
            home: NextGenHome(
              connManager: manager,
              testGatewayFactory: (conn) =>
                  _FakeNextGenGateway(conn, sessionsByProfile: const {}),
              testProfileLoader: () async {
                profileLoads++;
                return const ServerProfileDirectory(
                  profiles: [ServerProfileOption(name: 'default')],
                );
              },
            ),
          ),
        );
        await _settleFrames(tester);

        expect(
          find.byKey(const ValueKey('ng-server-profile-button')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('ng-gateway-switcher-button')),
          findsOneWidget,
        );
        expect(profileLoads, 0);

        // Also check NgSettingsPage on a single-login connection does ZERO
        // eager profile loads until tapped.
        await tester.pumpWidget(const SizedBox.shrink());
        await _settleFrames(tester);

        final slManager = ConnectionManager(
          prefs,
          credentialStore: _MemCredStore(),
          nativePushSupported: false,
        );
        final sl = await slManager.saveSingleLoginConnection(
          url: GatewayUrl.parse('https://hermes.test/dash'),
          signInMethod: 'token',
          label: 'Single Login',
          deploymentToken: 'tok-1',
        );
        await NextGenPreferences.setCurrentConnectionId(prefs, sl.id);

        await tester.pumpWidget(
          MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
            builder: (context, child) => NgLocalizationScope(child: child!),
            home: NextGenHome(
              connManager: slManager,
              testGatewayFactory: (conn) =>
                  _FakeNextGenGateway(conn, sessionsByProfile: const {}),
              testProfileLoader: () async {
                profileLoads++;
                return const ServerProfileDirectory(
                  profiles: [
                    ServerProfileOption(name: 'default'),
                    ServerProfileOption(name: 'work'),
                  ],
                );
              },
            ),
          ),
        );
        await _settleFrames(tester);
        // Open Settings via sidebar tile.
        await tester.tap(find.text('Settings'));
        await _settleFrames(tester);
        expect(find.byType(NgSettingsPage), findsOneWidget);
        expect(profileLoads, 0);

        await tester.pumpWidget(const SizedBox.shrink());
        await _settleFrames(tester);
      },
    );
  });

  group('Classic WorkspaceScreen & SessionListScreen server profile switcher', () {
    testWidgets(
      'WorkspaceScreen shows profile picker for single-login, switches in-place via route replacement, and hides it for legacy API-only',
      (tester) async {
        tester.view.physicalSize = const Size(1000, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final prefs = await SharedPreferences.getInstance();
        final manager = ConnectionManager(
          prefs,
          credentialStore: _MemCredStore(),
          nativePushSupported: false,
        );
        final saved = await manager.saveSingleLoginConnection(
          url: GatewayUrl.parse('https://hermes.test/dash'),
          signInMethod: 'token',
          label: 'Classic Single',
          deploymentToken: 'tok-1',
        );
        final turnController = GatewayTurnApplicationController();
        addTearDown(turnController.close);

        await tester.pumpWidget(
          MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: hermesTheme(Brightness.dark),
            home: WorkspaceScreen(
              connection: saved,
              connectionManager: manager,
              turnApplicationController: turnController,
              sessionsLoader: () async => const [],
              testProfileLoader: () async => const ServerProfileDirectory(
                profiles: [
                  ServerProfileOption(name: 'default', isDefault: true),
                  ServerProfileOption(name: 'research'),
                ],
                serverCurrentProfile: 'default',
              ),
            ),
          ),
        );
        await _settleFrames(tester);

        expect(
          find.byKey(const ValueKey('classic-server-profile-button')),
          findsOneWidget,
        );
        expect(find.text('Server default'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('classic-server-profile-button')),
        );
        await _settleFrames(tester);
        await tester.tap(
          find.byKey(const ValueKey('server-profile-option-research')),
        );
        await _settleFrames(tester);

        expect(find.text('research'), findsOneWidget);
        final reloaded = await manager.loadConnectionsWithSecrets();
        expect(reloaded, hasLength(1));
        expect(reloaded.single.gatewayProfile, 'research');

        // Legacy API-only connection hides the server profile button.
        await tester.pumpWidget(const SizedBox.shrink());
        await _settleFrames(tester);
        await tester.pumpWidget(
          MaterialApp(
            key: const ValueKey('classic-workspace-legacy'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: hermesTheme(Brightness.dark),
            home: WorkspaceScreen(
              connection: _legacyApiOnly(),
              connectionManager: manager,
              turnApplicationController: turnController,
              sessionsLoader: () async => const [],
            ),
          ),
        );
        await _settleFrames(tester);
        expect(
          find.byKey(const ValueKey('classic-server-profile-button')),
          findsNothing,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 20));
        await _settleFrames(tester);
      },
    );

    testWidgets(
      'SessionListScreen keeps saved-connection switching distinct from server-profile switching and hides server-profile picker on legacy API-key',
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
          label: 'Primary Server',
          deploymentToken: 'tok-1',
        );
        await manager.saveConnection('Other Server', '10.0.0.2', 8642, 'key-2');
        final turnController = GatewayTurnApplicationController();
        addTearDown(turnController.close);

        final mockHttp = MockClient((req) async {
          if (req.url.path.endsWith('/api/status')) {
            return http.Response(
              jsonEncode({'ok': true}),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            jsonEncode({'sessions': [], 'data': [], 'total': 0}),
            200,
            headers: {'content-type': 'application/json'},
          );
        });

        await tester.pumpWidget(
          MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: hermesTheme(Brightness.dark),
            home: SessionListScreen(
              connection: saved,
              connectionManager: manager,
              turnApplicationController: turnController,
              testHttpClient: mockHttp,
              testProfileLoader: () async => const ServerProfileDirectory(
                profiles: [
                  ServerProfileOption(name: 'default', isDefault: true),
                  ServerProfileOption(name: 'ops'),
                ],
              ),
            ),
          ),
        );
        await _settleFrames(tester);

        // Distinct buttons: server profile picker AND saved connections switcher.
        expect(
          find.byKey(const ValueKey('session-list-server-profile-button')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('session-list-connection-switcher')),
          findsOneWidget,
        );

        // Open saved connections switcher: labelled "Saved connections", shows both servers.
        await tester.tap(
          find.byKey(const ValueKey('session-list-connection-switcher')),
        );
        await _settleFrames(tester);
        expect(find.text('Saved connections'), findsOneWidget);
        expect(find.text('Other Server'), findsOneWidget);
        Navigator.of(tester.element(find.text('Other Server'))).pop();
        await _settleFrames(tester);

        // Switch server profile to "ops".
        await tester.tap(
          find.byKey(const ValueKey('session-list-server-profile-button')),
        );
        await _settleFrames(tester);
        await tester.tap(
          find.byKey(const ValueKey('server-profile-option-ops')),
        );
        await _settleFrames(tester);

        final persisted = (await manager.loadConnectionsWithSecrets())
            .firstWhere((c) => c.id == saved.id);
        expect(persisted.gatewayProfile, 'ops');

        // Legacy API-only connection hides server-profile button but keeps connection switcher.
        await tester.pumpWidget(const SizedBox.shrink());
        await _settleFrames(tester);
        await tester.pumpWidget(
          MaterialApp(
            key: const ValueKey('classic-session-list-legacy'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: hermesTheme(Brightness.dark),
            home: SessionListScreen(
              connection: _legacyApiOnly(),
              connectionManager: manager,
              turnApplicationController: turnController,
              testHttpClient: mockHttp,
            ),
          ),
        );
        await _settleFrames(tester);
        expect(
          find.byKey(const ValueKey('session-list-server-profile-button')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('session-list-connection-switcher')),
          findsOneWidget,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await _settleFrames(tester);
      },
    );
  });

  group('ServerProfileSheet failure, retry, stale fencing, and compact large-text', () {
    testWidgets(
      'shows LoadingSkeleton while loading, handles unsupported/malformed/retry without falling back to default, and fences stale responses',
      (tester) async {
        final firstAttempt = Completer<ServerProfileDirectory>();
        var attempt = 0;

        Future<ServerProfileDirectory> loader() {
          attempt++;
          if (attempt == 1) return firstAttempt.future;
          if (attempt == 2) {
            return Future.error(
              const ServerProfileLoadException(
                ServerProfileLoadFailureKind.unsupported,
              ),
            );
          }
          if (attempt == 3) {
            return Future.error(
              const ServerProfileLoadException(
                ServerProfileLoadFailureKind.malformed,
              ),
            );
          }
          return Future.value(
            const ServerProfileDirectory(
              profiles: [
                ServerProfileOption(name: 'default', isDefault: true),
                ServerProfileOption(name: 'fresh'),
              ],
              serverCurrentProfile: 'default',
            ),
          );
        }

        ServerProfileSelection? picked;
        await tester.pumpWidget(
          MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: hermesTheme(Brightness.dark),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      picked = await showServerProfileSheet(
                        context,
                        connection: _singleLogin(profile: 'existing'),
                        loadProfiles: loader,
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // LoadingSkeleton shown while in flight.
        expect(find.byType(LoadingSkeleton), findsOneWidget);

        // Fail attempt #1 -> network/unsupported error state + Retry.
        firstAttempt.completeError(
          const ServerProfileLoadException(
            ServerProfileLoadFailureKind.network,
          ),
        );
        await _settleFrames(tester);
        expect(find.byKey(const Key('server-profile-error')), findsOneWidget);
        expect(find.byKey(const Key('server-profile-retry')), findsOneWidget);

        // Retry #2 -> unsupported message, no silent fallback!
        await tester.tap(find.byKey(const Key('server-profile-retry')));
        await _settleFrames(tester);
        expect(
          find.textContaining("doesn't support profile switching"),
          findsOneWidget,
        );

        // Retry #3 -> malformed message, no silent fallback!
        await tester.tap(find.byKey(const Key('server-profile-retry')));
        await _settleFrames(tester);
        expect(find.textContaining('unexpected profile list'), findsOneWidget);

        // Retry #4 -> succeeds; missing current profile ('existing') is still
        // shown honestly rather than silently pretending default is active.
        await tester.tap(find.byKey(const Key('server-profile-retry')));
        await _settleFrames(tester);
        expect(
          find.byKey(const ValueKey('server-profile-option-missing-existing')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('server-profile-option-fresh')),
          findsOneWidget,
        );

        await tester.tap(
          find.byKey(const ValueKey('server-profile-option-fresh')),
        );
        await _settleFrames(tester);
        expect(picked?.profile, 'fresh');
      },
    );

    testWidgets(
      'delayed stale profile load after Retry does not overwrite newer directory',
      (tester) async {
        final slowRetry = Completer<ServerProfileDirectory>();
        var call = 0;

        Future<ServerProfileDirectory> loader() {
          call++;
          if (call == 1) {
            return Future.error(
              const ServerProfileLoadException(
                ServerProfileLoadFailureKind.network,
              ),
            );
          }
          if (call == 2) return slowRetry.future;
          return Future.value(
            const ServerProfileDirectory(
              profiles: [ServerProfileOption(name: 'fresh-only')],
            ),
          );
        }

        await tester.pumpWidget(
          MaterialApp(
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            theme: hermesTheme(Brightness.dark),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      unawaited(
                        showServerProfileSheet(
                          context,
                          connection: _singleLogin(),
                          loadProfiles: loader,
                        ),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await _settleFrames(tester);
        expect(find.byKey(const Key('server-profile-retry')), findsOneWidget);

        // Tap Retry -> starts attempt #2 (held).
        await tester.tap(find.byKey(const Key('server-profile-retry')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byType(LoadingSkeleton), findsOneWidget);

        // Dismiss sheet while attempt #2 is still in flight, then complete it.
        Navigator.of(tester.element(find.byType(LoadingSkeleton))).pop();
        await _settleFrames(tester);
        slowRetry.complete(
          const ServerProfileDirectory(
            profiles: [ServerProfileOption(name: 'stale-profile')],
          ),
        );
        await _settleFrames(tester);
        expect(tester.takeException(), isNull);
        expect(find.text('stale-profile'), findsNothing);
      },
    );

    testWidgets(
      'compact 320px width and 2.0x text scale render without overflow in NextGen and Classic sheets',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        for (final nextGen in [false, true]) {
          await tester.pumpWidget(
            MaterialApp(
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              theme: nextGen
                  ? nextGenTheme(Brightness.dark, NextGenLook.instance)
                  : hermesTheme(Brightness.dark),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(2.0)),
                child: NgLocalizationScope(child: child!),
              ),
              home: Builder(
                builder: (context) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () {
                        unawaited(
                          showServerProfileSheet(
                            context,
                            connection: _singleLogin(
                              label: 'A Very Long Home Server Connection Name',
                              profile: 'work',
                            ),
                            useNextGenTheme: nextGen,
                            loadProfiles: () async => const ServerProfileDirectory(
                              profiles: [
                                ServerProfileOption(
                                  name: 'default',
                                  displayName: 'Personal Primary Profile',
                                  model: 'openai/gpt-5-turbo-preview',
                                  description:
                                      'General everyday assistant across projects',
                                  isDefault: true,
                                ),
                                ServerProfileOption(
                                  name: 'work',
                                  model: 'anthropic/claude-opus-4',
                                  description: 'Engineering workspace',
                                ),
                              ],
                              serverCurrentProfile: 'default',
                            ),
                          ),
                        );
                      },
                      child: const Text('Open'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await _settleFrames(tester);
          await tester.tap(find.text('Open'));
          await _settleFrames(tester);
          expect(tester.takeException(), isNull);
          expect(
            find.byKey(const ValueKey('server-profile-option-work')),
            findsOneWidget,
          );
          Navigator.of(
            tester.element(
              find.byKey(const ValueKey('server-profile-option-work')),
            ),
          ).pop();
          await _settleFrames(tester);
        }
      },
    );
  });
}
