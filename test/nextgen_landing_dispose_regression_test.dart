// Regression: disposing the bot-first landing (whose deferred `profiles.list`
// load has completed) must not trip the framework's
// `InheritedElement._dependents.isEmpty` assertion (red screen on launch).
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/remote_workspace.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:hermes_android/nextgen/data/nextgen_gateway.dart';
import 'package:hermes_android/nextgen/nextgen_l10n.dart';
import 'package:hermes_android/nextgen/nextgen_preferences.dart';
import 'package:hermes_android/nextgen/theme/nextgen_theme.dart';
import 'package:hermes_android/nextgen/ui/bots_landing.dart';
import 'package:hermes_android/nextgen/ui/main_page.dart';
import 'package:hermes_android/nextgen/ui/nextgen_scope.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../tool/brand_mockup_fixtures.dart';
import 'support/bots_review_fixture.dart';

/// A gateway whose `workspace` is a real (fake) roster owner, so the landing's
/// deferred `profiles.list` completes and renders bot rows.
class _RosterGateway extends NextGenGateway {
  _RosterGateway(SavedConnection connection, this.owner)
    : super(
        connection,
        dashboard: DashboardClient.fromConnection(
          connection,
          httpClient: MockClient((req) async => http.Response(
            jsonEncode({'sessions': const <Object>[], 'total': 0}),
            200,
            headers: {'content-type': 'application/json'},
          )),
        ),
      );

  final RemoteWorkspaceOwner owner;

  @override
  RemoteWorkspaceOwner get workspace => owner;

  @override
  void start() {}

  @override
  NgConnectionState get state =>
      const NgConnectionState(NgConnectionPhase.connected);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    nextGenEnabled.value = true;
  });
  tearDown(() => nextGenEnabled.value = false);

  testWidgets('disposing the landing after its roster load completes does not '
      'trip the inherited-widget disposal assertion', (tester) async {
    final gateway = _RosterGateway(demoConnection(), botsReviewOwner(
      BotsReviewGateway(),
    ));
    addTearDown(() {
      gateway.workspace.close();
      gateway.dispose();
    });

    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('saved_connections', [
      jsonEncode(gateway.connection.toMap()),
    ]);
    final manager = ConnectionManager(prefs);

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        theme: nextGenTheme(Brightness.dark, NextGenLook.instance),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: const TextScaler.linear(1),
          ),
          child: NgLocalizationScope(
            child: NgScope(
              connManager: manager,
              gateway: gateway,
              connections: [gateway.connection],
              switchTo: (_) async {},
              addGateway: () async {},
              signOut: (_) async {},
              reload: () async {},
              signInAgain: () async {},
              child: child!,
            ),
          ),
        ),
        home: const NgMainPage(),
      ),
    );

    // Let the cold-start landing mount and its deferred roster load complete.
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(NgBotsLanding), findsOneWidget);
    expect(find.text('WorkBot'), findsOneWidget);

    // Dispose the whole tree.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));

    expect(tester.takeException(), isNull);
  });
}
