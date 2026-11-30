import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:livekit_client/livekit_client.dart'
    // ignore: experimental_member_use
    show AudioSessionOptions, LiveKitClient;
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import 'core/models/call_models.dart';
import 'core/models/models.dart';
import 'core/notifications/background_push_handler.dart';
import 'core/notifications/fcm_service.dart';
import 'core/notifications/local_notification_service.dart';
import 'core/providers.dart';
import 'core/storage/app_dirs.dart';
import 'core/storage/token_store.dart';
import 'core/theme/app_theme.dart';
import 'features/auth/auth_screen.dart';
import 'features/calls/active_call_screen.dart';
import 'features/calls/call_controller.dart';
import 'features/calls/incoming_call_screen.dart';
import 'features/calls/widgets/active_call_banner.dart';
import 'features/chat/chat_screen.dart';
import 'features/conversations/conversations_screen.dart';
import 'features/groups/create_group_screen.dart';
import 'features/groups/group_info_screen.dart';
import 'features/home/home_shell.dart';
import 'features/people/people_controller.dart';
import 'features/people/people_screen.dart';
import 'features/presence/presence_controller.dart';
import 'features/profile/my_profile_screen.dart';
import 'features/profile/user_profile_screen.dart';
import 'features/search/search_screen.dart';
import 'features/splash/splash_screen.dart';

final GlobalKey<ScaffoldMessengerState> rootScaffoldMessengerKey =
    GlobalKey<ScaffoldMessengerState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Registered before runApp so a push that arrives while the app is backgrounded
  // or swiped away is handled by the headless isolate, not silently dropped.
  FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

  // Initialize LiveKit WebRTC with Android voice-communication audio attributes
  // before any Room creates its AudioDeviceModule.
  if (defaultTargetPlatform == TargetPlatform.android) {
    try {
      await LiveKitClient.initialize(
        // ignore: experimental_member_use
        initialAudioSessionOptions: const AudioSessionOptions.communication(),
      );
    } catch (error) {
      debugPrint('LiveKitClient.initialize failed: $error');
    }
  }

  // Hydrate storage roots, device id, and persisted session before the first frame
  // so AppDatabase.forAccountLazy resolves its canonical filePath immediately.
  final tokenStore = TokenStore();
  final appDirs = AppDirs();
  try {
    await appDirs.initialize();
    final resolvedNoBackup = appDirs.cachedNoBackupDir?.path;
    if (resolvedNoBackup != null && resolvedNoBackup.isNotEmpty) {
      await tokenStore.writeResolvedNoBackupRoot(resolvedNoBackup);
    }
  } catch (error) {
    debugPrint('Initial AppDirs initialization failed: $error');
  }

  String? deviceId;
  try {
    deviceId = await tokenStore.readDeviceId();
    if (deviceId == null) {
      deviceId = const Uuid().v4();
      await tokenStore.writeDeviceId(deviceId);
    }
  } catch (error) {
    debugPrint('Initial deviceId resolution failed: $error');
  }

  AuthState initialAuth;
  try {
    initialAuth = await hydrateAuthState(tokenStore);
  } catch (error) {
    debugPrint('Initial session hydration failed: $error');
    initialAuth = const AuthState.initializing();
  }

  runApp(
    ProviderScope(
      overrides: [
        tokenStoreProvider.overrideWithValue(tokenStore),
        appDirsProvider.overrideWithValue(appDirs),
        deviceIdProvider.overrideWith(() => DeviceIdNotifier(initial: deviceId)),
        activeAccountUserIdProvider.overrideWith(
          () => ActiveAccountUserIdNotifier(initial: initialAuth.session?.user.id),
        ),
        authControllerProvider.overrideWith(() => AuthController(initial: initialAuth)),
      ],
      child: const CpChatApp(),
    ),
  );
}

final routerProvider = Provider<GoRouter>((ref) {
  ValueKey<String> accountKey(String route) {
    final accountId = ref.read(accountScopeProvider)?.accountId ?? 'signed-out';
    return ValueKey<String>('$accountId:$route');
  }

  final router = GoRouter(
    initialLocation: '/conversations',
    routes: [
      GoRoute(
        path: '/splash',
        builder: (context, state) => const SplashScreen(),
      ),
      GoRoute(
        path: '/auth',
        builder: (context, state) => const AuthScreen(),
      ),
      GoRoute(
        path: '/search',
        builder: (context, state) => SearchScreen(key: accountKey('search')),
      ),
      GoRoute(
        path: '/call/incoming',
        builder: (context, state) => IncomingCallScreen(
          key: accountKey('call-incoming'),
        ),
      ),
      GoRoute(
        path: '/call/active',
        builder: (context, state) => ActiveCallScreen(
          key: accountKey('call-active'),
        ),
      ),
      GoRoute(
        path: '/users/:id',
        builder: (context, state) => UserProfileScreen(
          key: accountKey('user:${state.pathParameters['id']}'),
          userId: state.pathParameters['id']!,
        ),
      ),
      // Detail routes live on the root navigator so they cover the bottom bar.
      GoRoute(
        path: '/conversations/new-group',
        builder: (context, state) => CreateGroupScreen(
          key: accountKey('new-group'),
        ),
      ),
      GoRoute(
        path: '/conversations/:id',
        builder: (context, state) => ChatScreen(
          key: accountKey('chat:${state.pathParameters['id']}'),
          conversationId: state.pathParameters['id']!,
        ),
        routes: [
          GoRoute(
            path: 'info',
            builder: (context, state) => GroupInfoScreen(
              key: accountKey('info:${state.pathParameters['id']}'),
              conversationId: state.pathParameters['id']!,
            ),
          ),
        ],
      ),
      StatefulShellRoute.indexedStack(
        builder: (context, state, navigationShell) => KeyedSubtree(
          key: accountKey('shell'),
          child: HomeShell(navigationShell: navigationShell),
        ),
        branches: [
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/conversations',
                builder: (context, state) => ConversationsScreen(
                  key: accountKey('conversations'),
                ),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/people',
                builder: (context, state) => PeopleScreen(
                  key: accountKey('people'),
                ),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/profile',
                builder: (context, state) => MyProfileScreen(
                  key: accountKey('profile'),
                ),
              ),
            ],
          ),
        ],
      ),
    ],
    redirect: (context, state) {
      final auth = ref.read(authControllerProvider);
      final atAuth = state.matchedLocation == '/auth';
      final atSplash = state.matchedLocation == '/splash';

      if (auth.isInitializing) return atSplash ? null : '/splash';

      if (auth.isAuthenticated) {
        return (atAuth || atSplash) ? '/conversations' : null;
      }

      return atAuth ? null : '/auth';
    },
    refreshListenable: _AuthRefresh(ref),
  );
  ref.onDispose(router.dispose);
  return router;
});

/// Bridges Riverpod auth state into GoRouter's redirect mechanism.
class _AuthRefresh extends ChangeNotifier {
  _AuthRefresh(this._ref) {
    _subscription = _ref.listen<AuthState>(
      authControllerProvider,
      (previous, next) {
        // Belt-and-suspenders invalidation alongside accountScopeProvider.
        if ((previous?.isAuthenticated ?? false) && !next.isAuthenticated) {
          _ref.invalidate(peopleControllerProvider);
          _ref.invalidate(presenceProvider);
          _ref.invalidate(friendsProvider);
        }
        notifyListeners();
      },
    );
  }

  final Ref _ref;
  late final ProviderSubscription<AuthState> _subscription;

  @override
  void dispose() {
    _subscription.close();
    super.dispose();
  }
}

class CpChatApp extends ConsumerStatefulWidget {
  const CpChatApp({super.key});

  @override
  ConsumerState<CpChatApp> createState() => _CpChatAppState();
}

class _CpChatAppState extends ConsumerState<CpChatApp> with WidgetsBindingObserver {
  StreamSubscription<dynamic>? _fcmTapSubscription;
  StreamSubscription<NotificationTapTarget>? _localTapSubscription;
  StreamSubscription<RemoteMessage>? _foregroundSubscription;
  ReceivePort? _bgFcmPort;
  bool _bootstrapComplete = false;
  final List<Map<String, dynamic>> _pendingBgFcm = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _registerBackgroundFcmBridge();
    WidgetsBinding.instance.addPostFrameCallback((_) => _bootstrap());
  }

  @override
  void dispose() {
    _unregisterBackgroundFcmBridge();
    WidgetsBinding.instance.removeObserver(this);
    _fcmTapSubscription?.cancel();
    _localTapSubscription?.cancel();
    _foregroundSubscription?.cancel();
    super.dispose();
  }

  void _registerBackgroundFcmBridge() {
    IsolateNameServer.removePortNameMapping(kMainIsolateFcmPortName);
    final port = ReceivePort();
    _bgFcmPort = port;
    IsolateNameServer.registerPortWithName(
      port.sendPort,
      kMainIsolateFcmPortName,
    );
    port.listen((dynamic message) {
      if (message is! Map) return;
      final rawData = message['data'];
      final replyPort = message['replyPort'];
      final data = rawData is Map
          ? rawData.map((k, v) => MapEntry(k.toString(), v))
          : <String, dynamic>{};
      if (replyPort is SendPort) {
        replyPort.send(true);
      }
      if (!_bootstrapComplete) {
        _pendingBgFcm.add(data);
        return;
      }
      unawaited(_handleMainIsolateFcmData(data));
    });
  }

  void _unregisterBackgroundFcmBridge() {
    IsolateNameServer.removePortNameMapping(kMainIsolateFcmPortName);
    _bgFcmPort?.close();
    _bgFcmPort = null;
  }

  Future<void> _drainPendingBgFcm() async {
    while (_pendingBgFcm.isNotEmpty) {
      final next = _pendingBgFcm.removeAt(0);
      try {
        await _handleMainIsolateFcmData(next);
      } catch (error) {
        debugPrint('Queued main-isolate FCM handling failed: $error');
      }
    }
  }

  Future<void> _handleMainIsolateFcmData(Map<String, dynamic> data) async {
    final rawType = data['type']?.toString().trim() ?? '';
    if (BackgroundPushHandler.isCallPushType(rawType)) {
      final scope = ref.read(accountScopeProvider);
      if (!shouldHandleFcmForAccount(
        recipientUserId: data['recipient_user_id']?.toString(),
        activeAccountId: scope?.accountId,
        hasSession: ref.read(authControllerProvider).isAuthenticated,
      )) {
        return;
      }
      await ref.read(callControllerProvider.notifier).handleFcmCallEvent(data);
      return;
    }

    final parsed = ParsedFcmMessage.tryParse(data);
    if (parsed == null) return;
    final scope = ref.read(accountScopeProvider);
    if (!shouldHandleFcmForAccount(
      recipientUserId: parsed.recipientUserId,
      activeAccountId: scope?.accountId,
      hasSession: ref.read(authControllerProvider).isAuthenticated,
    )) {
      return;
    }
    await ref.read(chatSocketProvider).ingestFcmPush(data);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    ref.read(appLifecycleProvider.notifier).set(state);
    ref.read(sessionLifecycleProvider).onAppLifecycleChanged(state);
  }

  Future<void> _bootstrap() async {
    if (ref.read(authControllerProvider).isInitializing) {
      await ref.read(authControllerProvider.notifier).restore();
    }

    ref.read(sessionRuntimeProvider);

    try {
      await ref.read(bootstrapProvider.future);
    } catch (error) {
      debugPrint('Bootstrap failed: $error');
    }

    _bootstrapComplete = true;
    if (_pendingBgFcm.isNotEmpty) {
      unawaited(_drainPendingBgFcm());
    }

    if (ref.read(authControllerProvider).isAuthenticated) {
      unawaited(ref.read(sessionRuntimeProvider.notifier).start());
      unawaited(ref.read(pushRegistrationProvider).ensureRegistered());
      unawaited(ref.read(authControllerProvider.notifier).validateSession());
    }

    final notifications = ref.read(localNotificationServiceProvider);
    _localTapSubscription ??=
        notifications.onNotificationTapTarget.listen(_openFromLocalTarget);
    if (FcmService.isAvailable) {
      _fcmTapSubscription ??= FcmService.onNotificationTap.listen(_openFromMessage);
      _foregroundSubscription ??=
          FcmService.onForegroundMessage.listen(_onForegroundMessage);
    }

    // Account-checked cold-start routing (§3.3): drop foreign or signed-out taps.
    final coldStart = notifications.coldStartTarget;
    if (coldStart != null) {
      notifications.clearColdStart();
      _openFromLocalTarget(coldStart);
    }
    await _routeFromInitialNotification();
  }

  Future<void> _routeFromInitialNotification() async {
    if (!FcmService.isAvailable) return;
    final initial = await FcmService.initialMessage();
    if (initial != null) _openFromMessage(initial);
  }

  /// Routes foreground FCM pushes: `push_schema == "2"` data-only messages
  /// decrypt and persist through the live `ChatSocket` pipeline, while legacy
  /// notification-block messages continue through `onForegroundFcm`. Drops
  /// pushes targeting a different or signed-out account (§3.3).
  void _onForegroundMessage(RemoteMessage message) {
    if (message.data['push_schema']?.toString() == '2') {
      unawaited(_handleMainIsolateFcmData(message.data));
      return;
    }
    final content = notificationContentFromFcm(message);
    if (content == null) return;
    final scope = ref.read(accountScopeProvider);
    if (!shouldHandleFcmForAccount(
      recipientUserId: content.recipientUserId,
      activeAccountId: scope?.accountId,
      hasSession: ref.read(authControllerProvider).isAuthenticated,
    )) {
      return;
    }
    unawaited(
      ref.read(messageNotifierProvider).onForegroundFcm(
            conversationId: content.conversationId,
            messageId: content.messageId ?? content.conversationId,
            title: content.title,
            body: content.body,
          ),
    );
  }

  void _openFromLocalTarget(NotificationTapTarget target) {
    final activeAccountId = ref.read(accountScopeProvider)?.accountId;
    if (!ref.read(authControllerProvider).isAuthenticated ||
        !target.matchesActiveAccount(activeAccountId)) {
      return;
    }
    if (target.isCall) {
      _handleCallNotificationAction(target);
      return;
    }
    _openConversation(target.conversationId);
  }

  void _handleCallNotificationAction(NotificationTapTarget target) {
    final callId = target.callId;
    if (callId == null || callId.isEmpty) return;

    final invite = IncomingCallInvite(
      callId: callId,
      conversationId: target.conversationId,
      callType: CallType.oneOnOne,
      mediaType: CallMediaType.parse(target.mediaType),
      roomName: 'call_$callId',
      callerId: target.callerId ?? '',
      callerName: target.callerName ?? 'Incoming call',
      expiresAt: target.expiresAtMs != null
          ? DateTime.fromMillisecondsSinceEpoch(target.expiresAtMs!, isUtc: true)
          : null,
    );

    final controller = ref.read(callControllerProvider.notifier);
    if (target.actionId == LocalNotificationService.actionCallDecline) {
      unawaited(controller.rejectIncoming(callId: callId, reason: 'declined'));
      return;
    }
    if (target.actionId == LocalNotificationService.actionCallAccept) {
      unawaited(_acceptFromNotification(invite));
      return;
    }
    // If already ringing for this call in memory, focus `/call/incoming`
    // directly so tapping the notification isn't dropped by `_recentInvites`.
    if (controller.isRingingFor(callId)) {
      final router = ref.read(routerProvider);
      final location = router.routeInformationProvider.value.uri.path;
      if (location != '/call/incoming') {
        router.push('/call/incoming');
      }
      return;
    }
    unawaited(
      controller.handleFcmCallEvent({
        'type': 'call_invite',
        'call_id': callId,
        'conversation_id': target.conversationId,
        'call_type': '1on1',
        'media_type': target.mediaType ?? 'voice',
        'caller_id': target.callerId ?? '',
        'caller_name': target.callerName ?? 'Incoming call',
        if (target.expiresAtMs != null) 'expires_at': '${target.expiresAtMs}',
      }),
    );
  }

  Future<void> _acceptFromNotification(IncomingCallInvite invite) async {
    final result = await ref
        .read(callControllerProvider.notifier)
        .acceptIncoming(inviteOverride: invite);
    if (!mounted || result.isStarted) return;
    final messenger = rootScaffoldMessengerKey.currentState;
    if (messenger == null) return;
    final perms = ref.read(callPermissionServiceProvider);
    final isPermanentDeny =
        result.feedback == CallStartFeedback.permissionPermanentlyDenied;
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          result.message ??
              (isPermanentDeny
                  ? 'Microphone permission is required in Android settings to answer calls.'
                  : 'Could not answer call.'),
        ),
        action: isPermanentDeny
            ? SnackBarAction(
                label: 'Settings',
                onPressed: () => unawaited(perms.openSettings()),
              )
            : null,
      ),
    );
  }

  void _openConversation(String conversationId) {
    if (conversationId.isEmpty) return;
    if (!ref.read(authControllerProvider).isAuthenticated) return;
    if (ref.read(activeConversationIdProvider) == conversationId) return;
    ref.read(routerProvider).push('/conversations/$conversationId');
  }

  void _openFromMessage(RemoteMessage message) {
    final content = notificationContentFromFcm(message);
    if (content == null) return;
    final scope = ref.read(accountScopeProvider);
    if (!shouldHandleFcmForAccount(
      recipientUserId: content.recipientUserId,
      activeAccountId: scope?.accountId,
      hasSession: ref.read(authControllerProvider).isAuthenticated,
    )) {
      return;
    }
    _openConversation(content.conversationId);
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);
    final accountId = ref.watch(accountScopeProvider)?.accountId ?? 'signed-out';

    ref.listen<CallState>(callControllerProvider, (previous, next) {
      final location = router.routeInformationProvider.value.uri.path;
      if (next.status == CallStatus.ringing && location != '/call/incoming') {
        router.push('/call/incoming');
      } else if (next.isLiveSession &&
          !next.isMinimized &&
          location != '/call/active') {
        if (location == '/call/incoming') {
          router.pushReplacement('/call/active');
        } else {
          router.push('/call/active');
        }
      } else if (next.isIdle &&
          (location == '/call/incoming' || location == '/call/active')) {
        if (router.canPop()) {
          router.pop();
        } else {
          router.go('/conversations');
        }
      }
    });

    return KeyedSubtree(
      key: ValueKey<String>('app:$accountId'),
      child: MaterialApp.router(
        title: 'CP Chat',
        scaffoldMessengerKey: rootScaffoldMessengerKey,
        debugShowCheckedModeBanner: false,
        routerConfig: router,
        theme: AppTheme.light,
        darkTheme: AppTheme.dark,
        builder: (context, child) {
          return Column(
            children: [
              OngoingCallReturnBar(
                onReturnToCall: () {
                  ref.read(callControllerProvider.notifier).setMinimized(false);
                },
              ),
              Expanded(child: child ?? const SizedBox.shrink()),
            ],
          );
        },
      ),
    );
  }
}
