import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cp_chat/core/logging/app_logger.dart';
import 'package:cp_chat/core/models/call_models.dart';
import 'package:cp_chat/core/models/models.dart';
import 'package:cp_chat/core/network/api_client.dart';
import 'package:cp_chat/core/notifications/background_push_handler.dart';
import 'package:cp_chat/core/notifications/local_notification_service.dart';
import 'package:cp_chat/core/providers.dart';
import 'package:cp_chat/core/storage/app_dirs.dart';
import 'package:cp_chat/core/storage/token_store.dart';
import 'package:cp_chat/features/calls/active_call_screen.dart';
import 'package:cp_chat/features/calls/call_controller.dart';
import 'package:cp_chat/features/calls/call_permissions.dart';
import 'package:cp_chat/features/calls/incoming_call_screen.dart';
import 'package:cp_chat/features/calls/livekit_media_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' show DisconnectReason;
import 'package:material_ui/material_ui.dart';

class _MapTokenStore extends TokenStore {
  final Map<String, String> data = {};

  @override
  Future<String?> readValue(String key) async => data[key];

  @override
  Future<void> writeValue(String key, String value) async => data[key] = value;

  @override
  Future<void> deleteValue(String key) async => data.remove(key);
}

class _TestAuth extends AuthController {
  @override
  AuthState build() => const AuthState.unauthenticated();

  void signIn(String userId) {
    state = AuthState.authenticated(
      AuthSession(
        user: User(id: userId, name: 'User $userId'),
        accessToken: 'tok-$userId',
        refreshToken: 'ref-$userId',
        expiresIn: 900,
      ),
    );
  }
}

class _FakeMediaEngine implements CallMediaEngine {
  final _snapshots = StreamController<CallMediaSnapshot>.broadcast();
  final _events = StreamController<CallMediaConnectionEvent>.broadcast();
  CallMediaSnapshot _current = const CallMediaSnapshot();

  int connectCalls = 0;
  int disposeCalls = 0;
  bool micEnabled = true;
  bool cameraEnabled = false;
  Set<String> lastSubscribed = const {};
  Object? connectErrorToThrow;

  @override
  Stream<CallMediaSnapshot> get snapshots => _snapshots.stream;

  @override
  Stream<CallMediaConnectionEvent> get connectionEvents => _events.stream;

  @override
  CallMediaSnapshot get currentSnapshot => _current;

  @override
  Future<void> connect({
    required String url,
    required String token,
    required bool enableVideo,
  }) async {
    connectCalls += 1;
    if (connectErrorToThrow != null) {
      throw connectErrorToThrow!;
    }
    cameraEnabled = enableVideo;
    micEnabled = true;
    _events.add(CallMediaConnectionEvent.connected);
  }

  @override
  Future<void> disconnectAndDispose() async {
    disposeCalls += 1;
  }

  @override
  Future<List<AudioRoute>> refreshAudioRoutes() async =>
      const [AudioRoute.earpiece, AudioRoute.speaker];

  @override
  Future<void> setAudioRoute(AudioRoute route) async {
    _current = CallMediaSnapshot(audioRoute: route);
    _snapshots.add(_current);
  }

  @override
  Future<void> setCameraEnabled(bool enabled) async {
    cameraEnabled = enabled;
  }

  @override
  Future<void> setMicEnabled(bool enabled) async {
    micEnabled = enabled;
  }

  @override
  void setSubscribedVideoParticipants(Set<String> visibleUserIds) {
    lastSubscribed = visibleUserIds;
  }

  @override
  Future<void> switchCamera() async {}

  void emitEvent(CallMediaConnectionEvent event) => _events.add(event);
}

class _FakeCallApi extends ApiClient {
  _FakeCallApi(super.store);

  final List<String> rejectedCalls = [];
  final List<String> cancelledCalls = [];
  final List<String> leftCalls = [];
  final List<String> refreshedTokens = [];
  int startCallCount = 0;
  bool acceptThrowsEnded = false;
  ApiException? startExceptionToThrow;
  ApiException? acceptExceptionToThrow;

  @override
  Future<CallJoinGrant> startCall(
    String conversationId, {
    required CallMediaType mediaType,
  }) async {
    startCallCount += 1;
    if (startExceptionToThrow != null) {
      throw startExceptionToThrow!;
    }
    final isGroup = conversationId.startsWith('group-');
    return CallJoinGrant(
      call: ActiveCallSummary(
        callId: 'call-$conversationId',
        conversationId: conversationId,
        roomName: 'call_call-$conversationId',
        type: isGroup ? CallType.group : CallType.oneOnOne,
        mediaType: mediaType,
        initiatedBy: 'user-a',
        status: isGroup ? 'active' : 'ringing',
        participantCount: 1,
        participantIds: const ['user-a'],
        startedAt: DateTime.now().toUtc(),
      ),
      livekitUrl: 'wss://livekit.test.local',
      token: 'lk-jwt-token',
      expiresIn: 600,
    );
  }

  @override
  Future<CallJoinGrant> acceptCall(String callId) async {
    if (acceptExceptionToThrow != null) {
      throw acceptExceptionToThrow!;
    }
    if (acceptThrowsEnded) {
      throw ApiException(
        'call_already_ended',
        'Call is no longer ringing',
        statusCode: 409,
      );
    }
    return CallJoinGrant(
      call: ActiveCallSummary(
        callId: callId,
        conversationId: 'conv-1',
        roomName: 'call_$callId',
        type: CallType.oneOnOne,
        mediaType: CallMediaType.voice,
        initiatedBy: 'user-b',
        status: 'active',
        participantCount: 2,
        participantIds: const ['user-b', 'user-a'],
        startedAt: DateTime.now().toUtc(),
      ),
      livekitUrl: 'wss://livekit.test.local',
      token: 'lk-accept-token',
      expiresIn: 600,
    );
  }

  @override
  Future<CallJoinGrant> joinCall(String callId) async {
    return CallJoinGrant(
      call: ActiveCallSummary(
        callId: callId,
        conversationId: 'group-1',
        roomName: 'call_$callId',
        type: CallType.group,
        mediaType: CallMediaType.voice,
        initiatedBy: 'user-b',
        status: 'active',
        participantCount: 2,
        participantIds: const ['user-b', 'user-a'],
        startedAt: DateTime.now().toUtc(),
      ),
      livekitUrl: 'wss://livekit.test.local',
      token: 'lk-join-token',
      expiresIn: 600,
    );
  }

  @override
  Future<CallTokenRefresh> refreshCallToken(String callId) async {
    refreshedTokens.add(callId);
    return const CallTokenRefresh(
      livekitUrl: 'wss://livekit.test.local',
      token: 'lk-refreshed-token',
      expiresIn: 600,
    );
  }

  @override
  Future<void> rejectCall(String callId, {String reason = 'declined'}) async {
    rejectedCalls.add('$callId:$reason');
  }

  @override
  Future<void> cancelCall(String callId) async {
    cancelledCalls.add(callId);
  }

  @override
  Future<void> leaveCall(String callId) async {
    leftCalls.add(callId);
  }
}

class _StubHttpAdapter implements HttpClientAdapter {
  _StubHttpAdapter(this.handler);

  final Future<ResponseBody> Function(RequestOptions options) handler;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) {
    requests.add(options);
    return handler(options);
  }

  @override
  void close({bool force = false}) {}
}

class _PendingPermissionService extends CallPermissionService {
  _PendingPermissionService(this.voiceCompleter);

  final Completer<CallPermissionResult> voiceCompleter;

  @override
  Future<CallPermissionResult> ensureForVoice() => voiceCompleter.future;
}

class _FixedCallController extends CallController {
  _FixedCallController(this._initial, {this.acceptResult});

  final CallState _initial;
  final CallStartResult? acceptResult;

  @override
  CallState build() => _initial;

  @override
  Future<CallStartResult> acceptIncoming({IncomingCallInvite? inviteOverride}) async {
    return acceptResult ?? const CallStartResult(CallStartFeedback.failed);
  }
}

class _FakePermissionService extends CallPermissionService {
  const _FakePermissionService();

  @override
  Future<CallPermissionResult> ensureForVoice() async =>
      const CallPermissionResult(microphone: CallPermissionOutcome.granted);

  @override
  Future<CallPermissionResult> ensureForVideo() async =>
      const CallPermissionResult(
        microphone: CallPermissionOutcome.granted,
        camera: CallPermissionOutcome.granted,
      );

  @override
  Future<CallPermissionOutcome> ensureCameraForUpgrade() async =>
      CallPermissionOutcome.granted;

  @override
  Future<CallPermissionOutcome> ensureBluetoothConnect() async =>
      CallPermissionOutcome.granted;
}

class _FakeNotificationSink implements MessageNotificationSink {
  final List<Map<String, String?>> shown = [];

  @override
  Future<void> showMessageNotification({
    required String conversationId,
    required String title,
    required String body,
    String? messageId,
    String? accountId,
  }) async {
    shown.add({
      'conversationId': conversationId,
      'title': title,
      'body': body,
      'messageId': messageId,
      'accountId': accountId,
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CallController state machine', () {
    late Directory root;
    late _MapTokenStore store;
    late _FakeMediaEngine media;
    late _FakeCallApi api;
    late ProviderContainer container;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('cpchat_call_test_');
      final dirs = AppDirs.forTesting(root);
      await dirs.initialize();
      store = _MapTokenStore();
      media = _FakeMediaEngine();
      api = _FakeCallApi(store);

      container = ProviderContainer(
        overrides: [
          appDirsProvider.overrideWithValue(dirs),
          tokenStoreProvider.overrideWithValue(store),
          authControllerProvider.overrideWith(_TestAuth.new),
          apiClientProvider.overrideWithValue(api),
          livekitMediaServiceProvider.overrideWithValue(media),
          callPermissionServiceProvider.overrideWithValue(
            const _FakePermissionService(),
          ),
        ],
      );
      (container.read(authControllerProvider.notifier) as _TestAuth)
          .signIn('user-a');
    });

    tearDown(() async {
      container.dispose();
      await root.delete(recursive: true);
    });

    test('1:1 outgoing call -> accepted -> mute/camera toggle -> hangup cleans up', () async {
      final ctrl = container.read(callControllerProvider.notifier);

      final result = await ctrl.startCall(
        conversationId: 'conv-1',
        mediaType: CallMediaType.voice,
        isGroup: false,
        title: 'Bob',
      );
      expect(result.feedback, CallStartFeedback.started);
      expect(container.read(callControllerProvider).status, CallStatus.calling);
      expect(media.connectCalls, 1);

      await ctrl.handleWsCallEvent({
        'type': 'call_accepted',
        'call_id': 'call-conv-1',
        'conversation_id': 'conv-1',
        'accepted_by': 'user-b',
      });
      expect(container.read(callControllerProvider).status, CallStatus.connected);

      await ctrl.toggleMute();
      expect(container.read(callControllerProvider).localAudioMuted, isTrue);
      expect(media.micEnabled, isFalse);

      final camOutcome = await ctrl.toggleCamera();
      expect(camOutcome, CallPermissionOutcome.granted);
      expect(container.read(callControllerProvider).localVideoEnabled, isTrue);
      expect(media.cameraEnabled, isTrue);

      await ctrl.hangUp();
      expect(api.leftCalls, contains('call-conv-1'));
      expect(container.read(callControllerProvider).status, CallStatus.ended);
      expect(media.disposeCalls, greaterThanOrEqualTo(1));
    });

    test('incoming 1:1 call auto-rejects busy when already in another call', () async {
      final ctrl = container.read(callControllerProvider.notifier);
      await ctrl.startCall(
        conversationId: 'conv-1',
        mediaType: CallMediaType.voice,
        isGroup: false,
        title: 'Bob',
      );

      await ctrl.handleWsCallEvent({
        'type': 'call_incoming',
        'call_id': 'call-other',
        'conversation_id': 'conv-2',
        'call_type': '1on1',
        'media_type': 'video',
        'room_name': 'call_call-other',
        'caller': {'id': 'user-c', 'name': 'Carol'},
        'expires_at': DateTime.now().toUtc().add(const Duration(seconds: 40)).toIso8601String(),
      });
      await Future<void>.delayed(Duration.zero);

      expect(api.rejectedCalls, contains('call-other:busy'));
      expect(container.read(callControllerProvider).currentCallId, 'call-conv-1');
    });

    test('cancel-vs-accept race transitions cleanly to ended without crashing', () async {
      final ctrl = container.read(callControllerProvider.notifier);
      await ctrl.handleWsCallEvent({
        'type': 'call_incoming',
        'call_id': 'call-race',
        'conversation_id': 'conv-1',
        'call_type': '1on1',
        'media_type': 'voice',
        'room_name': 'call_call-race',
        'caller': {'id': 'user-b', 'name': 'Bob'},
        'expires_at': DateTime.now().toUtc().add(const Duration(seconds: 40)).toIso8601String(),
      });
      expect(container.read(callControllerProvider).status, CallStatus.ringing);

      api.acceptThrowsEnded = true;
      final res = await ctrl.acceptIncoming();
      expect(res.feedback, CallStartFeedback.failed);
      expect(container.read(callControllerProvider).status, CallStatus.ended);
      expect(container.read(callControllerProvider).endReason, 'Call already ended');
    });

    test('group call WS events keep activeGroupCallsProvider synchronized', () async {
      final ctrl = container.read(callControllerProvider.notifier);

      await ctrl.handleWsCallEvent({
        'type': 'group_call_started',
        'call_id': 'gcall-1',
        'conversation_id': 'group-1',
        'conversation_name': 'Engineering',
        'media_type': 'video',
        'started_by': {'id': 'user-b', 'name': 'Bob'},
        'participant_count': 1,
        'participant_ids': ['user-b'],
      });
      expect(
        container.read(activeGroupCallsProvider)['group-1']?.participantCount,
        1,
      );

      await ctrl.handleWsCallEvent({
        'type': 'group_call_updated',
        'call_id': 'gcall-1',
        'conversation_id': 'group-1',
        'participant_count': 3,
        'participant_ids': ['user-b', 'user-c', 'user-d'],
      });
      expect(
        container.read(activeGroupCallsProvider)['group-1']?.participantCount,
        3,
      );

      await ctrl.handleWsCallEvent({
        'type': 'group_call_ended',
        'call_id': 'gcall-1',
        'conversation_id': 'group-1',
        'reason': 'room_finished',
      });
      expect(container.read(activeGroupCallsProvider)['group-1'], isNull);
    });

    test('NET-2 regression: HTTP 503 calls_unavailable maps to unavailable, logs error, and never leaves idle', () async {
      final logger = AppLogger();
      final realApi = ApiClient(store, logger: logger);
      realApi.dio.httpClientAdapter = _StubHttpAdapter((_) async {
        return ResponseBody.fromString(
          jsonEncode({
            'error': {
              'code': 'calls_unavailable',
              'message': 'Voice and video calling is not configured',
            },
          }),
          503,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
      });

      final dirs = AppDirs.forTesting(root);
      await dirs.initialize();
      final localContainer = ProviderContainer(
        overrides: [
          appDirsProvider.overrideWithValue(dirs),
          tokenStoreProvider.overrideWithValue(store),
          appLoggerProvider.overrideWithValue(logger),
          authControllerProvider.overrideWith(_TestAuth.new),
          apiClientProvider.overrideWithValue(realApi),
          livekitMediaServiceProvider.overrideWithValue(media),
          callPermissionServiceProvider.overrideWithValue(
            const _FakePermissionService(),
          ),
        ],
      );
      addTearDown(localContainer.dispose);
      (localContainer.read(authControllerProvider.notifier) as _TestAuth)
          .signIn('user-a');

      final observedStatuses = <CallStatus>[];
      localContainer.listen<CallState>(callControllerProvider, (_, next) {
        observedStatuses.add(next.status);
      });

      final result = await localContainer
          .read(callControllerProvider.notifier)
          .startCall(
            conversationId: 'conv-1',
            mediaType: CallMediaType.voice,
            isGroup: false,
            title: 'Bob',
          );

      expect(result.feedback, CallStartFeedback.unavailable);
      expect(result.message, 'Voice and video calling is not configured');
      expect(localContainer.read(callControllerProvider).status, CallStatus.idle);
      expect(observedStatuses, isEmpty);
      expect(
        logger.entries.any(
          (e) => e.tag == 'call' && e.level == AppLogLevel.error,
        ),
        isTrue,
      );
      expect(
        logger.entries.any(
          (e) => e.tag == 'dio' && e.level == AppLogLevel.error,
        ),
        isTrue,
      );
    });

    test('NET-1 regression: ApiClient sends explicit empty JSON object on bodyless call POST routes', () async {
      final grantPayload = jsonEncode({
        'call': {
          'id': 'c-1',
          'conversation_id': 'conv-1',
          'room_name': 'call_c-1',
          'type': '1on1',
          'media_type': 'voice',
          'initiated_by': 'user-a',
          'status': 'active',
          'participant_count': 2,
          'participant_ids': ['user-a', 'user-b'],
          'started_at': DateTime.now().toUtc().toIso8601String(),
        },
        'livekit_url': 'wss://livekit.test.local',
        'token': 'tok',
        'expires_in': 600,
      });
      final adapter = _StubHttpAdapter((options) async {
        if (options.path.endsWith('/cancel') || options.path.endsWith('/leave')) {
          return ResponseBody.fromString('', 204);
        }
        return ResponseBody.fromString(
          grantPayload,
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
      });
      final realApi = ApiClient(store);
      realApi.dio.httpClientAdapter = adapter;

      await realApi.acceptCall('c-1');
      await realApi.joinCall('c-1');
      await realApi.refreshCallToken('c-1');
      await realApi.cancelCall('c-1');
      await realApi.leaveCall('c-1');

      expect(adapter.requests, hasLength(5));
      for (final req in adapter.requests) {
        expect(req.data, isA<Map<String, dynamic>>());
      }
    });

    test('SIG-1 regression: failed LiveKit connect rolls back startCall, acceptIncoming, and joinGroupCall', () async {
      final logger = container.read(appLoggerProvider);
      final ctrl = container.read(callControllerProvider.notifier);
      media.connectErrorToThrow = const SocketException('Connection refused');

      // 1. Outgoing 1:1 call rollback -> cancelCall
      final startRes = await ctrl.startCall(
        conversationId: 'conv-1',
        mediaType: CallMediaType.voice,
        isGroup: false,
        title: 'Bob',
      );
      await Future<void>.delayed(Duration.zero);
      expect(startRes.feedback, CallStartFeedback.failed);
      expect(api.cancelledCalls, contains('call-conv-1'));
      expect(media.disposeCalls, greaterThanOrEqualTo(1));
      expect(
        logger.entries.any((e) => e.message == 'call.livekit_connect_failed'),
        isTrue,
      );
      ctrl.dismissTerminal();

      // 2. Incoming accept rollback -> leaveCall
      await ctrl.handleWsCallEvent({
        'type': 'call_incoming',
        'call_id': 'call-accept-fail',
        'conversation_id': 'conv-2',
        'call_type': '1on1',
        'media_type': 'voice',
        'room_name': 'call_call-accept-fail',
        'caller': {'id': 'user-b', 'name': 'Bob'},
        'expires_at': DateTime.now()
            .toUtc()
            .add(const Duration(seconds: 40))
            .toIso8601String(),
      });
      final acceptRes = await ctrl.acceptIncoming();
      await Future<void>.delayed(Duration.zero);
      expect(acceptRes.feedback, CallStartFeedback.failed);
      expect(api.leftCalls, contains('call-accept-fail'));
      ctrl.dismissTerminal();

      // 3. Group join rollback -> leaveCall
      final joinRes = await ctrl.joinGroupCall(
        ActiveCallSummary(
          callId: 'gcall-fail',
          conversationId: 'group-1',
          roomName: 'call_gcall-fail',
          type: CallType.group,
          mediaType: CallMediaType.voice,
          initiatedBy: 'user-b',
          status: 'active',
          participantCount: 1,
          participantIds: const ['user-b'],
          startedAt: DateTime.now().toUtc(),
        ),
        title: 'Team',
      );
      await Future<void>.delayed(Duration.zero);
      expect(joinRes.feedback, CallStartFeedback.failed);
      expect(api.leftCalls, contains('gcall-fail'));
    });

    test('SIG-3 regression: DisconnectReason.roomDeleted transitions cleanly to ended without token refresh', () async {
      final ctrl = container.read(callControllerProvider.notifier);
      await ctrl.startCall(
        conversationId: 'conv-1',
        mediaType: CallMediaType.voice,
        isGroup: false,
        title: 'Bob',
      );
      await ctrl.handleWsCallEvent({
        'type': 'call_accepted',
        'call_id': 'call-conv-1',
        'conversation_id': 'conv-1',
        'accepted_by': 'user-b',
      });
      expect(container.read(callControllerProvider).status, CallStatus.connected);

      media.emitEvent(
        const CallMediaConnectionEvent.disconnected(
          reason: DisconnectReason.roomDeleted,
        ),
      );
      for (var i = 0; i < 20; i++) {
        if (container.read(callControllerProvider).status == CallStatus.ended) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      final st = container.read(callControllerProvider);
      expect(st.status, CallStatus.ended);
      expect(st.endReason, 'Call ended');
      expect(api.refreshedTokens, isEmpty);
    });

    test('SIG-3 regression: double-tap during permission prompt starts call only once', () async {
      final completer = Completer<CallPermissionResult>();
      final dirs = AppDirs.forTesting(root);
      await dirs.initialize();
      final localContainer = ProviderContainer(
        overrides: [
          appDirsProvider.overrideWithValue(dirs),
          tokenStoreProvider.overrideWithValue(store),
          authControllerProvider.overrideWith(_TestAuth.new),
          apiClientProvider.overrideWithValue(api),
          livekitMediaServiceProvider.overrideWithValue(media),
          callPermissionServiceProvider.overrideWithValue(
            _PendingPermissionService(completer),
          ),
        ],
      );
      addTearDown(localContainer.dispose);
      (localContainer.read(authControllerProvider.notifier) as _TestAuth)
          .signIn('user-a');

      final ctrl = localContainer.read(callControllerProvider.notifier);
      final first = ctrl.startCall(
        conversationId: 'conv-1',
        mediaType: CallMediaType.voice,
        isGroup: false,
        title: 'Bob',
      );
      final second = ctrl.startCall(
        conversationId: 'conv-1',
        mediaType: CallMediaType.voice,
        isGroup: false,
        title: 'Bob',
      );

      completer.complete(
        const CallPermissionResult(microphone: CallPermissionOutcome.granted),
      );
      final results = await Future.wait([first, second]);

      expect(api.startCallCount, 1);
      expect(results[0].feedback, CallStartFeedback.started);
      expect(results[1].feedback, CallStartFeedback.busy);
    });

    test('UI-1 regression: callee_busy returns CallStartFeedback.calleeBusy with recipient message', () async {
      api.startExceptionToThrow = ApiException(
        'callee_busy',
        'Recipient is busy on another call',
        statusCode: 409,
      );
      final ctrl = container.read(callControllerProvider.notifier);
      final result = await ctrl.startCall(
        conversationId: 'conv-1',
        mediaType: CallMediaType.voice,
        isGroup: false,
        title: 'Bob',
      );

      expect(result.feedback, CallStartFeedback.calleeBusy);
      expect(result.message, contains('Recipient is busy'));
      expect(container.read(callControllerProvider).status, CallStatus.idle);
    });
  });

  group('Call UI error surfacing widgets (UI-1)', () {
    testWidgets('failed group call renders error card instead of Waiting for others to join', (tester) async {
      final failedGroupState = CallState(
        status: CallStatus.failed,
        activeCall: ActiveCallSummary(
          callId: 'g-1',
          conversationId: 'group-1',
          roomName: 'call_g-1',
          type: CallType.group,
          mediaType: CallMediaType.voice,
          initiatedBy: 'user-a',
          status: 'active',
          participantCount: 0,
          participantIds: const [],
          startedAt: DateTime.now().toUtc(),
        ),
        conversationTitle: 'Engineering',
        errorMessage: 'Call server unreachable (timeout). Please try again.',
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            callControllerProvider.overrideWith(
              () => _FixedCallController(failedGroupState),
            ),
          ],
          child: const MaterialApp(home: ActiveCallScreen()),
        ),
      );
      await tester.pump();

      expect(find.text('Call Failed'), findsOneWidget);
      expect(
        find.text('Call server unreachable (timeout). Please try again.'),
        findsWidgets,
      );
      expect(find.text('Dismiss'), findsOneWidget);
      expect(find.text('Waiting for others to join...'), findsNothing);
    });

    testWidgets('IncomingCallScreen surfaces acceptIncoming failure in a SnackBar', (tester) async {
      final ringingState = CallState(
        status: CallStatus.ringing,
        incomingInvite: IncomingCallInvite(
          callId: 'call-ui-fail',
          conversationId: 'conv-1',
          callType: CallType.oneOnOne,
          mediaType: CallMediaType.voice,
          roomName: 'call_call-ui-fail',
          callerId: 'user-b',
          callerName: 'Bob',
          expiresAt: DateTime.now().toUtc().add(const Duration(seconds: 40)),
        ),
        conversationTitle: 'Bob',
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            callControllerProvider.overrideWith(
              () => _FixedCallController(
                ringingState,
                acceptResult: const CallStartResult(
                  CallStartFeedback.unavailable,
                  message: 'Voice and video calling is not configured',
                ),
              ),
            ),
          ],
          child: const MaterialApp(home: IncomingCallScreen()),
        ),
      );
      await tester.pump();

      await tester.tap(find.byIcon(Icons.call));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        find.text('Voice and video calling is not configured'),
        findsWidgets,
      );
    });
  });

  group('BackgroundPushHandler call fast-path', () {
    test('shows call_invite without opening SQLite and rejects expired/foreign invites', () async {
      final tokenStore = _MapTokenStore();
      await tokenStore.saveSession(
        accessToken: 'acc',
        refreshToken: 'ref',
        userId: 'user-a',
      );
      final sink = _FakeNotificationSink();

      final handler = BackgroundPushHandler(
        tokenStoreFactory: () => tokenStore,
        notificationSinkFactory: () async => sink,
        portLookup: (_) => null,
      );

      // Valid non-expired call_invite for active account.
      final futureMs =
          DateTime.now().toUtc().add(const Duration(seconds: 30)).millisecondsSinceEpoch;
      final ok = await handler.handleData({
        'push_schema': '2',
        'type': 'call_invite',
        'call_id': 'c-1',
        'conversation_id': 'conv-1',
        'call_type': '1on1',
        'media_type': 'video',
        'caller_id': 'user-b',
        'caller_name': 'Bob',
        'recipient_user_id': 'user-a',
        'expires_at': '$futureMs',
      });
      expect(ok, BackgroundPushOutcome.shownCallInvite);
      expect(sink.shown, hasLength(1));

      // Expired call_invite is dropped.
      final pastMs =
          DateTime.now().toUtc().subtract(const Duration(seconds: 5)).millisecondsSinceEpoch;
      final expired = await handler.handleData({
        'push_schema': '2',
        'type': 'call_invite',
        'call_id': 'c-2',
        'conversation_id': 'conv-1',
        'recipient_user_id': 'user-a',
        'expires_at': '$pastMs',
      });
      expect(expired, BackgroundPushOutcome.droppedExpiredCall);

      // Foreign recipient is dropped for account isolation.
      final foreign = await handler.handleData({
        'push_schema': '2',
        'type': 'call_invite',
        'call_id': 'c-3',
        'conversation_id': 'conv-1',
        'recipient_user_id': 'user-other',
        'expires_at': '$futureMs',
      });
      expect(foreign, BackgroundPushOutcome.droppedAccountMismatch);

      // Cancellation push returns cancelledCallNotification.
      final cancel = await handler.handleData({
        'push_schema': '2',
        'type': 'call_cancel',
        'call_id': 'c-1',
        'conversation_id': 'conv-1',
        'recipient_user_id': 'user-a',
      });
      expect(cancel, BackgroundPushOutcome.cancelledCallNotification);
    });
  });
}
