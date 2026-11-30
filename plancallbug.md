# Voice & Video Call Failure Investigation & Remediation Plan (`plancallbug.md`)

> **Execution Policy (`AGENTS.MD` Rule 0):** Never build any Android APK or App Bundle (`flutter build apk`, `flutter build appbundle`, `make mobile-apk`, Gradle `assemble*`/`bundle*`). Verify every phase strictly with automated checks: `cd backend && npm run typecheck && npm test` and `cd mobile && flutter analyze && flutter test`.

---

## 1. Executive Summary

### Observed Symptoms
1. Tapping the **Voice Call** or **Video Call** button in `ChatScreen` causes the outgoing call to **immediately fail / terminate** (flashing `ActiveCallScreen` and closing back to the chat within ~1.8 seconds).
2. **No actionable error message** is shown to the user, and **nothing is recorded** in the shared `/logs` timeline (*silent failure*).
3. Even after enabling LiveKit on the server, **multiple compounding P0/P1 defects** across the HTTP layer, LiveKit infrastructure, signaling pipeline, Android audio routing, and foreground service currently prevent calls from being accepted, reaching backgrounded callees, or carrying reliable two-way audio.

### Prioritized Root Causes Discovered

| ID | Severity | Category | Summary |
| :--- | :--- | :--- | :--- |
| **INF-1** | `P0-Blocker` | Infrastructure / Config | LiveKit is unconfigured in `.env` (`LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET` empty in `cp-chat-api-1`) and the `livekit` container is **not running** (`docker compose ps`, port `7880` closed). Every `POST /api/v1/conversations/:id/calls` immediately fails with HTTP `503 calls_unavailable`. |
| **NET-1** | `P0-Blocker` | Signaling / REST Contract | `ApiClient` sets `BaseOptions(contentType: Headers.jsonContentType)` globally, but `acceptCall`, `joinCall`, `refreshCallToken`, `cancelCall`, and `leaveCall` send `dio.post(...)` with `data: null` (0-byte body). Fastify rejects every bodyless `Content-Type: application/json` POST with **HTTP `422 validation_error` ("Malformed request body")** — verified live against `127.0.0.1:8082`. **Callees can never accept, group members can never join, and hangup/cancel/token-refresh always fail.** |
| **NET-2** | `P0-Blocker` | Networking / Error Handling | `ApiClient` sets `validateStatus: (status) => status != null && status < 500`. HTTP `503` (`calls_unavailable`) and `500` throw raw `DioException(badResponse)` instead of `ApiException`, bypassing `CallController`'s `on ApiException` handler AND bypassing `ApiClient`'s `onError` logger (which only logs transport errors). |
| **UI-1** | `P0-Blocker` | UI / Silent Errors | `CallController` has zero `AppLogger` integration, swallows non-`ApiException` errors into generic `'Could not start call'`, pushes `/call/active` *before* the backend succeeds, auto-pops after 1.8 s, fires `ChatScreen`'s `SnackBar` underneath/during route transitions, shows `"Already in another call."` even on `callee_busy`, renders `"Waiting for others to join..."` on failed group calls, and drops `acceptIncoming()` errors in `IncomingCallScreen` and notification actions. |
| **INF-2** | `P0-Blocker` | LiveKit / Network Security | `LIVEKIT_PUBLIC_URL` defaults to `ws://10.0.2.2:7880` (Android emulator-only — unreachable from any physical phone). Release builds also enforce `cleartextTrafficPermitted="false"` (`network_security_config.xml`), blocking any plain `ws://` / `http://` LiveKit URL. |
| **INF-3** | `P0-Blocker` | LiveKit / Docker / Webhooks | Default `infra/livekit/livekit.yaml` requires nonexistent `/etc/letsencrypt/live/turn.cpchat.example.com/*.pem` certs (crashes on startup); both YAML files set `webhook.api_key: ""` and hardcode `http://127.0.0.1:8080/api/v1/webhooks/livekit` while CP Chat's API runs on `API_PORT=8082` (another process owns `:8080`); `livekit.dev.yaml` omits `node_ip` and disables TURN; `docker-compose.yml` falls back `LIVEKIT_KEYS` to `devkey` while `api` falls back to empty strings. |
| **SIG-1** | `P1-Critical` | Call State Machine | If `_connectToLiveKit()` fails after `apiClient.startCall` / `acceptCall` / `joinCall` succeeds, `CallController` transitions to `failed` **without calling `cancelCall` / `leaveCall`**, leaving an orphaned live call in Postgres/Redis (callee keeps ringing 40 s; caller is locked out with `409 conflict`). |
| **SIG-2** | `P1-Critical` | Push / Incoming Call | `CallSignalingService.startCall()` sets `skipOnlineDevices: true` for 1:1 `call_invite` FCM pushes. Any callee whose app was backgrounded (<4 s WS disconnect delay) or Doze-frozen/killed (12–24 s gateway heartbeat reap window) still has a `conn:` entry in Redis, so FCM is skipped and the callee **never rings**. |
| **SIG-3** | `P1-Critical` | Signaling / State Races | Multiple state-machine races: (a) `RoomDisconnectedEvent` during `room.connect()` races with `startCall()` catch; (b) normal remote hangup (`DisconnectReason.roomDeleted`) triggers reconnect + `"Connection lost"` flash; (c) caller stays stuck on `"Ringing..."` if remote participant is already in the room on join; (d) double-tap during permission prompt starts two concurrent calls; (e) `IncomingCallScreen` calls `context.go('/call/active')` wiping the nav stack; (f) `cancelCall` no-ops if callee just accepted; (g) `isUserInAnotherLiveCall` counts expired ringing calls in other chats as busy; (h) uncaught Redis/FCM errors in `startCall` orphan DB/LiveKit rooms. |
| **MED-1** | `P1-Critical` | LiveKit Media / Audio | Dual Android audio-focus conflict between `package:audio_session` (`CallController._configureAudioSession`) and `livekit_client 2.14.0`'s native `LKAudioSwitchManager` (`AudioSwitch`). Speaker toggle lacks `force: true` (ignored when headset attached), Bluetooth routing calls `flutter_webrtc`'s disabled `selectAudioOutput`, `LiveKitClient.initialize` is never called, and post-connect local audio track publication is not verified. |
| **AND-1** | `P1-Critical` | Android Native / FGS | `CallForegroundService.kt` returns `START_STICKY` (risking background restart `ForegroundServiceStartNotAllowedException` on Android 14+ when `intent == null`), falls back to untyped 2-arg `startForeground()` when `types == 0` (`MissingForegroundServiceTypeException` on API 34+), and has no `try/catch` inside `onStartCommand`. |
| **AND-2** | `P2-Important` | Android Native / ProGuard / UX | Missing `-keep class com.twilio.audioswitch.** { *; }` in `proguard-rules.pro` (used by `LKAudioSwitchManager.kt`); notification tap while app is in memory gets dropped by `_recentInvites`; Android 14+ `USE_FULL_SCREEN_INTENT` runtime eligibility unchecked; `CallPermissionService` swallows exceptions silently. |

---

## 2. Investigation Findings & Code Evidence (Root Cause Analysis)

### 2.1 Infrastructure, LiveKit Server & Deployment Config

#### `INF-1` (`P0-Blocker`) — LiveKit Unconfigured & Not Running (`503 calls_unavailable` on Every Call)
- **Exact Code & Runtime Locations:**
  - `.env` (host runtime) & `.env.example:115-128`
  - `docker-compose.yml:199-205, 273-286`
  - `backend/src/lib/livekit.ts:56-74` (`LiveKitService` constructor & `get enabled()`)
  - `backend/src/domain/call-signaling.ts:56, 689-693` (`CallSignalingService.startCall`, `requireEnabled`)
  - `scripts/restart-backend.sh:124-126, 250-267`
- **Evidence & Failure Mechanism:**
  - Verified live on this host:
    - `.env` defines only `API_PORT=8082` and `GATEWAY_PUBLISHED_PORT=8081` — no `LIVEKIT_*` variables exist.
    - `docker inspect cp-chat-api-1` shows `LIVEKIT_API_KEY=`, `LIVEKIT_API_SECRET=`, `LIVEKIT_URL=http://host.docker.internal:7880`, `LIVEKIT_PUBLIC_URL=ws://10.0.2.2:7880`.
    - `docker compose ps` shows only `api`, `gateway`, `minio`, `postgres`, `redis` — **`livekit` is not running**, and `ss -tulpn` confirms ports `7880`, `7881`, `3478`, `5349` are closed.
    - Note: Migration `000011_calls` **is** applied (`schema_migrations` version `11`, `dirty = f`, `calls` table exists).
  - Because `LIVEKIT_API_KEY` and `LIVEKIT_API_SECRET` are empty, `LiveKitService.enabled` is `false`, so `CallSignalingService.startCall()` immediately throws `ApiError('calls_unavailable', 'Voice and video calling is not configured')` (`backend/src/lib/errors.ts:50` -> HTTP `503`).
- **User Impact:** 100% of outgoing voice and video calls fail instantaneously on the very first HTTP request.

#### `INF-2` (`P0-Blocker`) — Emulator-Only `LIVEKIT_PUBLIC_URL` & Release Cleartext Blocking
- **Exact Code Locations:**
  - `backend/src/config.ts:116` (`LIVEKIT_PUBLIC_URL: z.string().default('ws://10.0.2.2:7880')`)
  - `docker-compose.yml:202` (`LIVEKIT_PUBLIC_URL: ${LIVEKIT_PUBLIC_URL:-ws://10.0.2.2:7880}`)
  - `mobile/android/app/src/main/res/xml/network_security_config.xml:16-21` (`<base-config cleartextTrafficPermitted="false">`)
  - `mobile/android/app/src/debug/res/xml/network_security_config.xml:13-19` (`cleartextTrafficPermitted="true"`, debug only)
  - `mobile/lib/features/calls/livekit_media_service.dart:100-107` (`room.connect(url, token, ...)`)
- **Evidence & Failure Mechanism:**
  1. `10.0.2.2` is the Android Emulator loopback alias. Any physical Android device connecting over LAN Wi-Fi or cellular cannot route to `10.0.2.2:7880`, causing `room.connect()` to fail immediately or time out.
  2. Release APKs/AABs use `src/main/res/xml/network_security_config.xml` (`cleartextTrafficPermitted="false"`). Any `ws://` or `http://` `LIVEKIT_PUBLIC_URL` is blocked at Android's `NetworkSecurityPolicy` during LiveKit's `/rtc/validate` and WebSocket handshake.
- **User Impact:** Even once LiveKit is started, physical Android phones fail to connect to the LiveKit room (especially on release builds unless `wss://` TLS termination is configured via Nginx).

#### `INF-3` (`P0-Blocker`) — LiveKit YAML Startup Crash, Webhook Port/Key Mismatch, Key Fallback Mismatch & ICE/TURN Gaps
- **Exact Code Locations:**
  - `docker-compose.yml:199-201, 273-286`
  - `infra/livekit/livekit.yaml:13-14, 25-37`
  - `infra/livekit/livekit.dev.yaml:8-14, 24-30`
  - `infra/nginx/livekit.conf:4-11, 12-41`
  - `backend/src/lib/livekit.ts:142-155` (`verifyWebhook`)
- **Evidence & Failure Mechanism:**
  1. **Crash on default config:** `docker-compose.yml:284` defaults `LIVEKIT_CONFIG_FILE` to `./infra/livekit/livekit.yaml`, which sets `turn.enabled: true` with `/etc/letsencrypt/live/turn.cpchat.example.com/{fullchain,privkey}.pem`. On this host `/etc/letsencrypt` does not exist (verified via `ls -ld /etc/letsencrypt`), causing `livekit-server` to exit fatally on boot.
  2. **Broken webhook authentication:** Both `livekit.yaml:35` and `livekit.dev.yaml:28` declare `webhook.api_key: ""` alongside a non-empty `webhook.urls` list. LiveKit server requires `webhook.api_key` to match an active API key from `LIVEKIT_KEYS` to sign webhook `Authorization` JWTs; an empty `api_key` either fails LiveKit config validation on boot or emits unsigned webhooks rejected with `401` by `LiveKitService.verifyWebhook()`.
  3. **Wrong webhook target port:** Both YAML files hardcode `http://127.0.0.1:8080/api/v1/webhooks/livekit`. On this host, CP Chat API listens on `API_PORT=8082` (`0.0.0.0:8082->8080/tcp`) while a separate service owns `:8080` (verified via `ss -tulpn`). Because `livekit` runs in `network_mode: host`, webhooks are delivered to the wrong service on `:8080`!
  4. **API vs. LiveKit key mismatch:** `docker-compose.yml:281` falls back `LIVEKIT_KEYS` to `devkey: devsecret-...` whereas `api` (`L199-200`) falls back to empty strings — running `./scripts/restart-backend.sh --with-livekit` without `.env` keys starts LiveKit while `api` stays disabled.
  5. **ICE / NAT / TURN gaps:** In `livekit.dev.yaml:12-13`, `use_external_ip: false` + `enable_loopback_candidate: true` without `node_ip` causes host-networked LiveKit to advertise Docker bridge (`172.x.x.x`) and loopback (`127.0.0.1`) ICE candidates that physical phones cannot reach, and `turn.enabled: false` blocks cross-network (Wi-Fi ↔ cellular / CGNAT) calls.
  6. **Docker-to-host firewall hazard (*Runtime Verification Required*):** `infra/nginx/livekit.conf:10` recommends `sudo ufw deny 7880/tcp` without allowing the Docker bridge interface (`docker0` / `br-*`), which would block `cp-chat-api-1` from reaching `SERVICE_LIVEKIT_URL=http://host.docker.internal:7880` for `createRoom()`.
     - Verify with: `sudo ufw status verbose` and `docker exec cp-chat-api-1 node -e "fetch('http://host.docker.internal:7880').then(r=>console.log(r.status)).catch(console.error)"`.
- **User Impact:** LiveKit fails to boot, fails to connect ICE media across LAN/cellular, or fails to send `participant_joined`/`room_finished` webhooks (leaving group calls stuck "In call" forever until the 60 s ghost sweeper runs).

---

### 2.2 Networking & REST/WebSocket Contracts

#### `NET-1` (`P0-Blocker`) — Bodyless `POST` Call Endpoints Always Rejected with HTTP `422` (`FST_ERR_CTP_EMPTY_JSON_BODY`)
- **Exact Code Locations:**
  - `mobile/lib/core/network/api_client.dart:38-47` (`BaseOptions(contentType: Headers.jsonContentType, ...)`)
  - `mobile/lib/core/network/api_client.dart:368-381, 394-408` (`acceptCall`, `joinCall`, `refreshCallToken`, `cancelCall`, `leaveCall`)
  - `backend/src/http/server.ts:62-68` (Fastify error handler converts `statusCode === 400` to `422 validation_error`)
  - `backend/src/http/call-routes.ts:58-86, 101-119`
- **Evidence & Failure Mechanism:**
  - `ApiClient` sets `contentType: Headers.jsonContentType` (`application/json`) on its `Dio` `BaseOptions`.
  - In `dio 5.11.1` (`dio_mixin.dart:696-762`, `io_adapter.dart:104-112`), calling `dio.post('/api/v1/calls/$callId/accept')` without `data:` sends `Content-Type: application/json` with a **0-byte body**.
  - Verified live against `cp-chat-api-1`:
    ```text
    POST /api/v1/calls/00000000-0000-0000-0000-000000000000/accept
    Content-Type: application/json  (empty body)
    -> HTTP/1.1 422 Unprocessable Entity
    {"error":{"code":"validation_error","message":"Malformed request body"}}
    ```
  - Fastify's default JSON content-type parser rejects empty bodies with `FST_ERR_CTP_EMPTY_JSON_BODY` (`400`) **before route handlers or `requireAuth()` even execute**, and `server.ts:63-67` maps it to `422`.
  - All five bodyless call endpoints are broken: `acceptCall`, `joinCall`, `refreshCallToken`, `cancelCall`, and `leaveCall`.
- **User Impact:** Even with LiveKit running, a callee tapping **Accept** immediately fails with 422; late-joining a group call fails with 422; hanging up or cancelling fails with 422 (leaving the remote party connected/ringing); and mid-call token refresh fails with 422.

#### `NET-2` (`P0-Blocker`) — `ApiClient` Throws Raw `DioException` on HTTP 5xx, Breaking `calls_unavailable` Handling & Logging
- **Exact Code Locations:**
  - `mobile/lib/core/network/api_client.dart:46` (`validateStatus: (status) => status != null && status < 500`)
  - `mobile/lib/core/network/api_client.dart:102-108, 114-119` (`onError` interceptor checks `_isTransportError`, excluding `DioExceptionType.badResponse`)
  - `mobile/lib/core/network/api_client.dart:357-408` (call methods do not catch/map `DioException`)
  - `backend/src/lib/errors.ts:50` (`calls_unavailable: 503`)
  - `mobile/lib/features/calls/call_controller.dart:279-305, 353-370, 422-435`
- **Evidence & Failure Mechanism:**
  - For any `5xx` status (`503 calls_unavailable`, `500 internal_error`, `502`/`504` from Nginx), Dio throws `DioException(type: DioExceptionType.badResponse)` *before* `_ok(response)` runs.
  - `CallController.startCall` checks `on ApiException catch (error)` (`L279`) and `if (error.code == 'calls_unavailable')` (`L287`) — **dead code** because `DioException` is not an `ApiException`.
  - Execution falls to `catch (error)` (`L299`), discarding the server's structured `error.code` and `error.message`.
  - Meanwhile `ApiClient`'s `onError` interceptor (`L104`) only calls `_logger?.networkError` when `_isTransportError(error)` is true, so `503` responses emit **zero mobile logs**.
- **User Impact:** Backend `503 calls_unavailable` (and any `5xx`) is never recognized, never logged on mobile, and never clearly explained to the user.

---

### 2.3 UI, Silent Error Swallowing & Missing Observability

#### `UI-1` (`P0-Blocker`) — Silent Failure Loop, Obscured SnackBars, Missing Error UI, and Zero Call Telemetry
- **Exact Code Locations:**
  - `mobile/lib/features/calls/call_controller.dart:244-252, 279-305, 353-370, 422-435, 935-957`
  - `mobile/lib/main.dart:463-465, 507-527`
  - `mobile/lib/features/chat/chat_screen.dart:308-347, 411-423`
  - `mobile/lib/features/calls/active_call_screen.dart:88-96, 116-142, 187-205, 271-293`
  - `mobile/lib/features/calls/incoming_call_screen.dart:40-61, 107-109`
  - `mobile/lib/features/calls/livekit_media_service.dart` (no `AppLogger`; only `debugPrint`)
  - `mobile/lib/features/calls/call_foreground_service.dart:41-43, 60-62, 71-73` (swallows native errors with `debugPrint` only)
- **Evidence & Failure Mechanism:**
  1. **Zero structured call logging:** `CallController` never reads `appLoggerProvider`. `catch (error)` at `call_controller.dart:299`, `364`, and `429` does not even call `debugPrint`. Nothing is forwarded to `POST /api/v1/logs/client` (`/logs`).
  2. **Premature screen push + 1.8 s auto-dismiss:** `startCall()` sets `state = CallState(status: CallStatus.calling)` (`L244`) *before* calling `apiClient.startCall()`. `main.dart:517` immediately pushes `/call/active` (`ActiveCallScreen`) on top of `ChatScreen`. Milliseconds later `startCall()` fails, `_transitionTerminal(CallStatus.failed)` runs, and after 1,800 ms `_terminalResetTimer` (`L952`) resets to `CallStatus.idle` -> `main.dart:522` pops `/call/active`.
  3. **Obscured / wrong `ChatScreen` feedback:** When `startCall()` returns `CallStartFeedback.failed` to `chat_screen.dart:324`, `ChatScreen` calls `ScaffoldMessenger.of(context).showSnackBar(...)` while `/call/active` is topmost (overlapping `CallControlsBar` at `bottom: 20` or lost during route pop) and hardcodes `'Could not start call.'` ignoring `callState.errorMessage`. Worse, `CallStartFeedback.busy` (`chat_screen.dart:411-414`) hardcodes `'Already in another call.'` even when the backend returned `callee_busy` (`call_controller.dart:280-285` — meaning the *recipient* is busy, not the caller!).
  4. **Group call failure UI lies:** When a group call fails on `ActiveCallScreen`, `active_call_screen.dart:117-125` renders `GroupCallGrid(participants: const [])`, which displays **`"Waiting for others to join..."`** in the center of the screen (`group_call_grid.dart:97`), while the only error text is 13 px `white70` in the top bar for 1.8 s.
  5. **Incoming call error swallowing:** `IncomingCallScreen._accept()` (`incoming_call_screen.dart:44-57`) has **no branch for `CallStartFeedback.failed` or `unavailable`**, and `build()` (`L107-109`) only checks `call.status == CallStatus.ended`, ignoring `CallStatus.failed`. Similarly, tapping **Accept** on an incoming call notification calls `unawaited(controller.acceptIncoming(inviteOverride: invite))` (`main.dart:464`), discarding every permission or connection failure silently.
- **User Impact:** Whenever any step fails, the call screen briefly flashes and disappears with no understandable error shown to the user and no diagnostic trail in `/logs`.

---

### 2.4 Call State Machine, Backend Signaling & Incoming Call Delivery

#### `SIG-1` (`P1-Critical`) — Failed LiveKit Connection Leaves Orphaned Live Call in Backend DB/Redis
- **Exact Code Locations:**
  - `mobile/lib/features/calls/call_controller.dart:254-305` (`startCall`), `343-370` (`joinGroupCall`), `410-435` (`acceptIncoming`)
- **Evidence & Failure Mechanism:**
  - `startCall()` creates the call on the backend (`L255` -> DB row `ringing`/`active`, Redis `call:user:<id>`, WS + FCM ring sent to callee), then awaits `_connectToLiveKit()` (`L273`).
  - If `_connectToLiveKit()` throws (unreachable `LIVEKIT_PUBLIC_URL`, cleartext error, token error, WebRTC failure), the `catch` block (`L299`) calls `_transitionTerminal(CallStatus.failed)` **without calling `cancelCall(callId)` (1:1 ringing) or `leaveCall(callId)` (active / group)**.
  - Identical omission occurs in `acceptIncoming()` (`L416-435`) and `joinGroupCall()` (`L347-370`).
- **User Impact:** The callee's phone keeps ringing for 40 s for a dead call; retrying a call to another contact fails with `409 conflict: "You are already in another call"`; and the callee is blocked as `callee_busy` for 40 s.

#### `SIG-2` (`P1-Critical`) — Backgrounded / Zombie-Socket Callees Never Receive Incoming Call Push (`skipOnlineDevices: true`)
- **Exact Code Locations:**
  - `backend/src/domain/call-signaling.ts:137-148` (1:1 `call_invite` passes `skipOnlineDevices: true`), `171-181` (`group_call_started` passes `skipOnlineDevices: true`)
  - `mobile/lib/core/providers.dart:475` (`SessionLifecycle` waits 4 s after `paused`/`detached` before disconnecting WS)
  - `backend/src/gateway/chat-gateway.ts:41, 309-320` (`HEARTBEAT_INTERVAL_MS = 12_000` -> up to 24 s before half-open socket is terminated and `conn:` deleted; `CONNECTION_TTL_SECONDS = 45`)
- **Evidence & Failure Mechanism:**
  - When a callee locks their phone, switches apps, or loses signal without a TCP FIN, Redis `conn:{userId}:{deviceId}` remains alive for 4–24 s (up to 45 s).
  - During that window `CallSignalingService.pushCallEvent()` (`call-signaling.ts:789-795`) filters out that device because `liveSet.has(row.device_id)` is true, so **no FCM push is sent**, while the WS `call_incoming` frame goes into a frozen/dead socket.
  - Note: `CallController._onIncomingInvite()` (`call_controller.dart:781`) already deduplicates WS + FCM invites by `call_id` via `_recentInvites` (90 s window), and `BackgroundPushHandler._handleCallPush()` (`background_push_handler.dart:341`) delegates to the live main isolate if alive.
- **User Impact:** Calls to backgrounded, screen-locked, or recently disconnected callees silently fail to ring on the callee's device.

#### `SIG-3` (`P1-Critical`) — Signaling, Navigation & State-Machine Race Conditions
- **Exact Code Locations & Evidence:**
  1. **`RoomDisconnectedEvent` races with failed `room.connect()` (`livekit_media_service.dart:98-112, 125-128`):** Listener is wired before `room.connect()`. On connect failure, LiveKit fires `RoomDisconnectedEvent` -> `CallController._onMediaConnectionEvent(disconnected)` (`call_controller.dart:881-907`) transitions to `failed ('Connection lost')` concurrently with `startCall()`'s `catch` calling `_transitionTerminal(failed, 'Could not start call')`.
  2. **Normal remote hangup misclassified as `'Connection lost'` (`livekit_media_service.dart:125-128`, `call_controller.dart:881-907`):** `RoomDisconnectedEvent.reason` is discarded. When the remote party hangs up, backend calls `livekit.deleteRoom(roomName)` *before* broadcasting WS `call_ended` (`call-signaling.ts:447-460`). If LiveKit's `DisconnectReason.roomDeleted` arrives before WS `call_ended`, `CallController` enters `reconnecting`, calls `refreshCallToken` (getting `409 call_already_ended`), and flashes `CallStatus.failed ('Connection lost')` instead of clean `CallStatus.ended ('Call ended')`.
  3. **Caller stuck on `"Ringing..."` when callee already joined (`livekit_media_service.dart:100-113, 129-133`, `call_controller.dart:863-875`):** `ParticipantConnectedEvent` only fires for participants joining *after* `room.connect()`. If the callee accepted and entered the room while the caller was still connecting (and WS `call_accepted` was missed/delayed), `CallMediaConnectionEvent.connected` does not promote `CallStatus.calling -> CallStatus.connected`, leaving the caller UI stuck on `"Ringing..."` while audio is live.
  4. **Double-tap race on Call button (`call_controller.dart:212-244`):** `state` stays `CallStatus.idle` while awaiting `perms.ensureForVoice()` / `ensureForVideo()`, allowing rapid double-taps to launch two concurrent `startCall()` executions.
  5. **`IncomingCallScreen` wipes GoRouter stack (`incoming_call_screen.dart:56`):** Calls `context.go('/call/active')` on `started`, racing with `main.dart:514-515` (`router.pushReplacement('/call/active')`) and destroying navigation history so `ActiveCallScreen._minimize()` (`Navigator.of(context).canPop()`) becomes a no-op and traps the user.
  6. **Caller cancel vs. callee accept race (`backend/src/domain/calls.ts:437-439`, `call_controller.dart:473-479`):** If caller taps Hang Up while `state.status == CallStatus.calling`, client calls `POST /calls/:id/cancel`. If callee accepted 50 ms earlier (`status` is now `'active'`), `cancelCall()` returns `{ transitioned: false }` (`204`) without ending the call — leaving the callee alone in an active room!
  7. **Expired ringing calls in other chats cause false `409 callee_busy` (`backend/src/domain/calls.ts:143-151, 736-753`):** `isUserInAnotherLiveCall()` does not filter out expired 1:1 ringing rows (`c.type = '1on1' AND c.status = 'ringing' AND c.ring_expires_at <= NOW()`), causing false `callee_busy` during the 5 s `CallSweeper` interval. Also, lazy reaping at `L143-151` forgets to mark `call_participants` rows as `'missed'`/`'left'`.
  8. **Uncaught post-`createRoom` errors in `CallSignalingService.startCall()` (`backend/src/domain/call-signaling.ts:89-195`):** Only `createRoom()` is wrapped in cleanup `try/catch`; if `mintToken()`, `publishBroadcast()`, or `pushCallEvent()` throws, the DB row and LiveKit room remain orphaned.

---

### 2.5 LiveKit Media, Track Publishing & Two-Way Audio

#### `MED-1` (`P1-Critical`) — Dual Android Audio Focus Conflict & Broken Speaker / Bluetooth Routing
- **Exact Code Locations:**
  - `mobile/lib/features/calls/call_controller.dart:821, 988, 1008-1029` (`_configureAudioSession` using `package:audio_session`)
  - `mobile/lib/features/calls/livekit_media_service.dart:64-113, 196-242` (`connect`, `refreshAudioRoutes`, `setAudioRoute`)
  - Verified against installed `livekit_client 2.14.0`:
    - `livekit_client-2.14.0/lib/src/livekit.dart:28-51`
    - `livekit_client-2.14.0/lib/src/audio/audio_manager.dart:303-332, 393-401`
    - `livekit_client-2.14.0/android/src/main/kotlin/io/livekit/plugin/LKAudioSwitchManager.kt:55-65, 115-136, 154-237`
- **Evidence & Failure Mechanism:**
  1. **Competing AudioFocus owners:** `livekit_client 2.14.0` manages Android's entire VoIP audio session natively via `LKAudioSwitchManager` (`CommDeviceAudioSwitch` on API 31+ / `AudioSwitch` on API 23–30, `MODE_IN_COMMUNICATION`, `AUDIOFOCUS_GAIN`, `STREAM_VOICE_CALL`, `USAGE_VOICE_COMMUNICATION`, `CONTENT_TYPE_SPEECH`). Simultaneously calling `AudioSession.instance.configure(...)` + `setActive(true)` in `CallController._configureAudioSession` (`L1011-1025`) causes Android AudioFocus contention between `audio_session` and `LKAudioSwitchManager`, which can mute/duck audio or corrupt audio mode on call end.
  2. **Speakerphone toggle ignored with headset:** `livekit_media_service.dart:224` calls `AudioManager.instance.setSpeakerOutputPreferred(true)` without `force: true`. In `LKAudioSwitchManager.kt:224-229`, `speakerOutputPreferred = true` with `force = false` still ranks `BluetoothHeadset` and `WiredHeadset` ahead of `Speakerphone`, so tapping Speaker has no effect when a headset is connected.
  3. **Bluetooth route uses disabled `flutter_webrtc` path:** `livekit_media_service.dart:227-236` invokes `Hardware.instance.selectAudioOutput(device)` -> `rtc.Helper.selectAudioOutput(...)`. As documented in `livekit_client-2.14.0/lib/src/livekit.dart:35-37`, LiveKit disables `flutter_webrtc`'s native audio management at plugin registration, so calling `selectAudioOutput` does not coordinate with `LKAudioSwitchManager` (which already auto-prioritizes `BluetoothHeadset` when `setSpeakerOutputPreferred(false)` is active!).
  4. **No explicit startup WebRTC init & no mic-publish verification:** `LiveKitClient.initialize(initialAudioSessionOptions: AudioSessionOptions.communication())` is never called before WebRTC initializes its `AudioDeviceModule`. In `LiveKitMediaService.connect()`, microphone publishing relies solely on `FastConnectOptions(microphone: TrackOption(enabled: true))` (`L104`) with no post-connect check (`if (!local.isMicrophoneEnabled()) await local.setMicrophoneEnabled(true)`), no `ConnectOptions` timeouts, and no `Hardware.instance.onDeviceChange` subscription to refresh Bluetooth availability mid-call.
- **User Impact:** Audio focus glitches, speakerphone failing to override headsets, unreliable Bluetooth switching, and silent mic/speaker states on Android devices.

---

### 2.6 Android Native, Foreground Service, Permissions & ProGuard

#### `AND-1` (`P1-Critical`) — `CallForegroundService.kt` `START_STICKY` & Unguarded Android 14+ `startForeground()` Crash Hazards
- **Exact Code Locations:**
  - `mobile/android/app/src/main/kotlin/com/cpchat/mobile/CallForegroundService.kt:69-118`
  - `mobile/android/app/src/main/kotlin/com/cpchat/mobile/MainActivity.kt:41-64`
  - `mobile/android/app/src/main/AndroidManifest.xml:15-18, 78-81`
- **Evidence & Failure Mechanism:**
  1. `onStartCommand` returns `START_STICKY` (`L89`) and does not exit on `intent == null`. If Android kills and restarts the service in the background, `onStartCommand(null, ...)` attempts `startForeground(..., FOREGROUND_SERVICE_TYPE_MICROPHONE)` without foreground eligibility -> **`ForegroundServiceStartNotAllowedException` / `SecurityException`** crash on Android 14+.
  2. When `types == 0` (`L112-114`), calling 2-argument `startForeground(NOTIFICATION_ID, notification)` throws **`MissingForegroundServiceTypeException`** on Android 14+ (targetSdk 34+).
  3. Because `startForegroundService(intent)` in `MainActivity.kt:48` returns asynchronously before `onStartCommand` executes, any `SecurityException` / `ForegroundServiceStartNotAllowedException` inside `promoteToForeground()` is completely uncaught and **crashes the app**.
  4. `CallForegroundServiceBridge` (`call_foreground_service.dart:41-43`) catches channel exceptions and only calls `debugPrint`, never logging to `AppLogger`.
- **User Impact:** Process crashes on Android 14/15/16 when accepting calls from lock screen/background, upgrading to video, or recovering from OS memory pressure.

#### `AND-2` (`P2-Important`) — ProGuard AudioSwitch Keep Rule, Background Tap Dedupe, Full-Screen Intent & Permission Logging
- **Exact Code Locations:**
  - `mobile/android/app/proguard-rules.pro:44-49` (keeps `io.livekit.**` and `org.webrtc.**`, omits `com.twilio.audioswitch.**` imported by `LKAudioSwitchManager.kt:25-29`)
  - `mobile/lib/main.dart:441-479` & `mobile/lib/features/calls/call_controller.dart:781` (tapping incoming call notification while app is alive in memory re-invokes `handleFcmCallEvent('call_invite')` which `_recentInvites.add(callId)` drops)
  - `mobile/lib/features/calls/call_permissions.dart:35-56, 74-87` (silently catches platform exceptions; re-requests `Permission.notification` unconditionally on every call start)
  - `mobile/android/app/src/main/kotlin/com/cpchat/mobile/MainActivity.kt:149-165` vs `mobile/lib/core/notifications/local_notification_service.dart:194-204` (`cpchat_calls` channel created without ringtone if headless background isolate initializes first on a fresh install)
- **User Impact:** Release R8 builds risk stripping AudioSwitch classes; tapping a notification body when backgrounded may not focus `/call/incoming`; permission errors go unlogged; Android 14+ devices without `USE_FULL_SCREEN_INTENT` silently downgrade to heads-up banners.

---

### 2.7 Why Existing Tests Passed While the Feature Fails in Real Usage

1. **`backend/test/calls.test.ts`:**
   - Injects `FakeLiveKitClient` (`L28-82`) and hardcodes `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET` in `beforeAll` (`L107-109`), never testing real `LiveKitService` config validation or disabled-LiveKit `503` responses.
   - Calls `harness.app.inject({ method: 'POST', url: '/api/v1/calls/${id}/accept', headers: auth(bob) })` **without** `content-type: application/json` (`L171-194`, `L244-248`, `L342-346`), completely missing **`NET-1`** (Fastify rejecting Dio's bodyless JSON POST with `422`).
   - Does not test `ChatGateway` WebSocket delivery (`backend/test/gateway.test.ts` has zero call tests) or `NotificationService.notifyCallEvent` (`backend/test/notifications.test.ts` has zero call push tests).
2. **`mobile/test/call_controller_test.dart`:**
   - Uses `_FakeCallApi` (`L115-190`) and `_FakeMediaEngine` (`L47-113`), bypassing real `ApiClient` Dio options (`validateStatus < 500`, `contentType: application/json`), real `LiveKitMediaService`, and real `CallForegroundServiceBridge`.
   - Has **zero** tests for: HTTP `503` `DioException` handling (`NET-2`), `_connectToLiveKit()` failure backend rollback (`SIG-1`), `RoomDisconnectedEvent` / `DisconnectReason.roomDeleted` (`SIG-3`), double-tap guard (`SIG-3`), or widget-level error rendering on `ChatScreen` / `ActiveCallScreen` / `IncomingCallScreen` (`UI-1`).

---

## 3. Target End-to-End Call Flow

### 3.1 Happy Path (1-on-1 Audio/Video & Group Call)

```mermaid
sequenceDiagram
    autonumber
    participant Caller as Caller App (Flutter)
    participant API as Backend REST (API_PORT)
    participant PG as Postgres + Redis
    participant LK as LiveKit SFU (:7880 / WSS)
    participant GW as Chat Gateway (:8081)
    participant FCM as Firebase Cloud Messaging
    participant Callee as Callee App (FG / BG / Killed)

    Caller->>Caller: Guard re-entry + check/request Mic (+Cam if video)
    Caller->>API: POST /api/v1/conversations/:id/calls {media_type}
    API->>PG: Lock conversation, check membership & busy, insert calls + call_participants
    API->>LK: RoomServiceClient.createRoom(call_<id>)
    LK-->>API: Room created
    API->>API: Mint short-lived LiveKit JWT (roomJoin, canPublish, canSubscribe, identity=userId)
    par Notify Callee (WS + FCM dual-delivery)
        API->>GW: broker.publishBroadcast([callee], call_incoming)
        GW-->>Callee: WS frame call_incoming (if online)
    and
        API->>FCM: notifyCallEvent(all callee FIDs, push_schema="2", type="call_invite", ttl=45s)
        FCM-->>Callee: High-priority data-only push (wakes BG/killed app)
    end
    API-->>Caller: 201 {call, livekit_url (reachable WSS/LAN WS), token, expires_in}

    Caller->>Caller: Navigate /call/active + start CallForegroundService(MICROPHONE[|CAMERA])
    Caller->>LK: Room.connect(livekit_url, token) + verify mic track published
    LK-->>API: Webhook participant_joined (signed with webhook.api_key -> API_PORT)

    Callee->>Callee: Deduplicate call_id via RecentIdSet -> show IncomingCallScreen / Full-Screen Notification
    Callee->>Callee: User taps Accept -> verify Mic (+Cam) permission
    Callee->>API: POST /api/v1/calls/:callId/accept {} (explicit JSON body)
    API->>PG: Transition ringing -> active, answered_at=NOW()
    API->>GW: publishBroadcast([caller], call_accepted) + routeToOtherDevices(call_answered_elsewhere)
    API-->>Callee: 200 {call, livekit_url, token, expires_in}

    Callee->>Callee: Navigate /call/active (replace incoming) + start CallForegroundService
    Callee->>LK: Room.connect(livekit_url, token) + publish audio [+video]
    Note over Caller,Callee: LKAudioSwitchManager sets MODE_IN_COMMUNICATION -> Two-way audio flowing!

    Caller->>API: POST /api/v1/calls/:callId/leave {}
    API->>PG: Mark 1:1 call ended (or group member left)
    API->>LK: deleteRoom(room_name) [1:1 only; group stays alive until room_finished webhook]
    API->>GW: publishBroadcast([callee], call_ended)
    Caller->>Caller: Stop FGS, disconnect+dispose Room, pop /call/active
    Callee->>Callee: Receive call_ended / DisconnectReason.roomDeleted -> clean ended ("Call ended"), pop
```

### 3.2 Failure Path (No Silent Failures)

| Failure Category | Detection Point | Logging (`/logs`) | Backend / Resource Cleanup | User-Visible Feedback |
| :--- | :--- | :--- | :--- | :--- |
| **Mic / Camera Permission Denied** | `CallPermissionService` before API call | `AppLogger.warn('call', 'permission_denied', {media_type, perm})` | None needed (no server call created) | Clear SnackBar or "Open Settings" dialog (permanently denied), or audio-only fallback dialog for camera. |
| **Backend `503 calls_unavailable`** | `ApiClient` converts 5xx JSON to `ApiException('calls_unavailable', ...)` | `AppLogger.error('call', 'start_failed', {code: 'calls_unavailable', status: 503})` | None (no DB row created) | Prominent error SnackBar/banner: `"Voice & video calling is currently unavailable on the server."` Never flashes an empty `ActiveCallScreen`. |
| **Backend `409 callee_busy` / `conflict` / `call_full`** | `ApiClient` -> `ApiException` | `AppLogger.info/warn('call', 'start_rejected', {code})` | None | Exact contextual message: `"Recipient is on another call"`, `"You are already in another call"`, or `"Group call is full"`. |
| **Backend Unreachable / Timeout** | `ApiClient` catches `DioException` -> `ApiException('network_error', ...)` | `AppLogger.networkError('dio', err)` + `AppLogger.error('call', ...)` | None | `"Cannot reach server. Check your internet connection."` |
| **LiveKit Unreachable / TLS Blocked / Invalid Token / ICE Timeout** | `LiveKitMediaService.connect()` throws typed `CallMediaException(reason, detail)` | `AppLogger.error('call', 'livekit_connect_failed', {url_host, reason, error})` | **Rollback:** `CallController` calls `cancelCall(callId)` (1:1 ringing) or `leaveCall(callId)` (active/group), stops FGS, disposes Room, releases wakelock | Stays on error banner / shows clear error toast on return: `"Could not connect to call server (<reason>). Please try again."` |
| **Android 14+ FGS Start Failure** | `CallForegroundService.kt` catches `SecurityException` / `ForegroundServiceStartNotAllowedException`, reports non-fatal via channel | `AppLogger.warn('call', 'fgs_start_failed', {error})` | Call continues in foreground if possible, or cleanly aborts with user message if mic access denied | Non-crashing; logs exact native exception. |
| **Mid-Call Network Drop** | `RoomReconnectingEvent` / `RoomDisconnectedEvent` (non-`roomDeleted`) | `AppLogger.warn('call', 'reconnecting' / 'disconnected', {reason})` | 1 fresh-token reconnect via `POST /calls/:id/token {}`; if still down -> `leaveCall` + cleanup | Reconnecting banner while retrying; `"Call disconnected: connection lost"` if unrecoverable. |

---

## 4. Phased Implementation Plan

### Phase 1: Observability, Error Normalization & UI Error Surfacing (`NET-2`, `UI-1`)
**Goal:** Eliminate every silent failure so all HTTP, LiveKit, permission, and FGS errors are logged to `/logs` and surfaced cleanly to the user.

#### Task 1.1 — Convert HTTP 5xx & Transport `DioException`s into Typed `ApiException` (`mobile/lib/core/network/api_client.dart`)
- **Changes:**
  1. In `ApiClient.onError` interceptor (`L102-108`), also log `5xx` `DioExceptionType.badResponse` entries via `_logger?.error('dio', 'server error ${status}', meta: {method, path, status_code, error_code})`.
  2. Add a helper `_mapCallRequest<T>(Future<Response<dynamic>> Function() run)` (or raise `validateStatus` / catch `DioException` in `_ok` / call methods) so that:
     - `DioExceptionType.badResponse` with `error.response != null` parses the JSON `{ error: { code, message } }` body via `ApiException.fromResponse(statusCode, _body(data))` — **preserving `code: 'calls_unavailable'` on HTTP 503!**
     - Transport `DioException` (`connectionTimeout`, `receiveTimeout`, `connectionError`, etc.) throws `ApiException('network_error', 'Unable to reach server. Check your connection.')`.
  3. **Fix `NET-1` simultaneously in `api_client.dart:368-408`:** Pass `data: const <String, dynamic>{}` to `acceptCall`, `joinCall`, `refreshCallToken`, `cancelCall`, and `leaveCall` so Dio never sends an empty JSON body with `Content-Type: application/json`.

#### Task 1.2 — Inject `AppLogger` into `CallController`, `LiveKitMediaService`, `CallForegroundServiceBridge`, and `CallPermissionService`
- **Files to modify:**
  - `mobile/lib/features/calls/call_controller.dart`
  - `mobile/lib/features/calls/livekit_media_service.dart`
  - `mobile/lib/features/calls/call_foreground_service.dart`
  - `mobile/lib/features/calls/call_permissions.dart`
- **Exact changes:**
  1. Pass `ref.read(appLoggerProvider)` into `LiveKitMediaService(logger: ...)` (`call_controller.dart:29-34`), `CallForegroundServiceBridge(logger: ...)`, and `CallPermissionService(logger: ...)`, and read `appLoggerProvider` inside `CallController`.
  2. Log structured lifecycle breadcrumbs (never logging JWT tokens or secrets — `AppLogger._redact` already scrubs JWTs):
     - `call.start_requested`, `call.api_granted` (with `call_id`, `type`, `media_type`, `livekit_host` only), `call.livekit_connecting`, `call.livekit_connected`, `call.livekit_disconnected` (with `reason`), `call.ended`, `call.error` (with `stage`, `code`, `error`).
  3. Define a typed `CallStartResult` (or include `String? message` alongside `CallStartFeedback`, distinguishing `selfBusy` vs `calleeBusy`!) so UI callers always receive the real user-facing reason instead of guessing from an enum.

#### Task 1.3 — Fix Premature Screen Flash, Error Banners, Group Failure UI & Incoming Call Error Handling
- **Files to modify:**
  - `mobile/lib/features/calls/call_controller.dart`
  - `mobile/lib/features/chat/chat_screen.dart`
  - `mobile/lib/features/calls/active_call_screen.dart`
  - `mobile/lib/features/calls/incoming_call_screen.dart`
  - `mobile/lib/main.dart`
- **Exact changes:**
  1. **Delay pushing `/call/active` until backend call grant succeeds (or keep an explicit `initiating` guard without pushing yet):** In `CallController.startCall()`, set an internal `_starting = true` re-entry guard while awaiting permissions and `apiClient.startCall()`. Only transition `state` to `CallStatus.calling` / `CallStatus.connecting` (which triggers `router.push('/call/active')`) **after** `apiClient.startCall()` returns a valid `CallJoinGrant` (with non-empty `livekitUrl` and `token`). If `apiClient.startCall()` fails (e.g., `503`, `409 callee_busy`, offline), **never push `/call/active`** — stay cleanly on `ChatScreen` and show the exact error SnackBar immediately!
  2. **Distinguish `selfBusy` vs `calleeBusy`:** Add `CallStartFeedback.calleeBusy` (message: `'Recipient is busy on another call.'`) separate from `CallStartFeedback.busy` (`'You are already in another call.'`).
  3. **Pass `errorMessage` to `ChatScreen` & `IncomingCallScreen`:** Display `result.message` in SnackBars (and on `ActiveCallScreen` when `status == CallStatus.failed`, render a centered red error card with `Icons.error_outline`, `call.errorMessage`, and a **Dismiss** button — for BOTH 1:1 and group calls — extending `_terminalResetTimer` for `CallStatus.failed` to `3500 ms` instead of `1800 ms`, or showing a SnackBar on the root `ScaffoldMessengerKey` after popping `/call/active`!).
  4. **Fix `IncomingCallScreen` (`incoming_call_screen.dart:44-60, 107-109`):**
     - Handle `CallStartFeedback.failed` / `unavailable` with a visible SnackBar using `result.message`.
     - Remove `context.go('/call/active')` (`L56`) — let `main.dart:514-515`'s `router.pushReplacement('/call/active')` own navigation so the back stack is preserved for `Minimize` and `router.pop()`.
     - Display `call.errorMessage` when `call.status == CallStatus.failed`.
  5. **Fix `main.dart:463-465`:** Handle the returned result from `controller.acceptIncoming(inviteOverride: invite)` on notification Accept taps (showing a root `ScaffoldMessenger` SnackBar or permission dialog if mic permission is missing or connect fails).

---

### Phase 2: Backend Signaling, Fastify Body Parser & LiveKit Config (`INF-1`, `INF-2`, `INF-3`, `NET-1`, `SIG-2`, `SIG-3`)
**Goal:** Make every backend call endpoint, LiveKit container, webhook, and incoming call push reliable in both LAN dev and HTTPS/WSS production.

#### Task 2.1 — Accept Empty `application/json` Bodies in Fastify (`backend/src/http/server.ts`)
- **Exact changes:**
  - Register a custom `application/json` content-type parser on the main Fastify app (preserving the encapsulated raw-string parser for `/api/v1/webhooks/livekit` in `call-routes.ts:139-156`) that returns `{}` when `body.trim() === ''`, and calls `JSON.parse(body)` otherwise (throwing a `400` error only on genuinely invalid JSON).
  - This guarantees backward compatibility even for older APKs whose `Dio` sends `Content-Type: application/json` with an empty body on `/accept`, `/join`, `/token`, `/cancel`, `/leave`, `/clear`.

#### Task 2.2 — Fix Backend Call Signaling Bugs (`backend/src/domain/call-signaling.ts`, `backend/src/domain/calls.ts`)
- **Exact changes:**
  1. **Deliver 1:1 `call_invite` FCM reliably (`call-signaling.ts:137-148`):** Change `skipOnlineDevices: false` for 1:1 `call_invite` (keep `respectDnd: true`). Clients already deduplicate WS + FCM by `call_id` (`_recentInvites`), so online foreground devices ignore the duplicate while backgrounded/Doze-frozen/zombie-socket devices ring immediately!
  2. **Fix `cancelCall` vs. `acceptCall` race (`calls.ts:427-458` & `call-signaling.ts:405-438`):** In `cancelCall()`, if `call.type === '1on1' && call.status === 'active'` (callee accepted milliseconds before caller cancelled), transition the call to `ended` (`end_reason = 'hangup'`), delete the LiveKit room, and broadcast `call_ended` to the callee instead of returning `transitioned: false`.
  3. **Exclude expired ringing calls in `isUserInAnotherLiveCall()` (`calls.ts:736-753`):** Add `AND NOT (c.type = '1on1' AND c.status = 'ringing' AND c.ring_expires_at <= NOW())` to the `WHERE` clause so expired rings in other chats never cause false `409 callee_busy`. Also update `call_participants` (`state = 'missed'/'left'`) during lazy reaping at `calls.ts:143-151`.
  4. **Guard post-`createRoom` failures in `startCall()` (`call-signaling.ts:89-195`):** Wrap `mintToken()` failure in DB + `livekit.deleteRoom()` rollback; wrap best-effort `publishBroadcast()` and `pushCallEvent()` in non-fatal `try/catch` with `this.logger.error(...)` so a Redis/FCM hiccup does not orphan a newly created call or return 500 after room creation.
  5. **Log LiveKit startup readiness (`backend/src/lib/livekit.ts` & `backend/src/rest.ts`):** At `rest.ts` startup, log `livekit_enabled`, `livekit_url`, and `livekit_public_url` (never secrets), and warn loudly if `LIVEKIT_PUBLIC_URL` points to `10.0.2.2` or `localhost` when `NODE_ENV=production`.

#### Task 2.3 — Fix LiveKit Infrastructure, Docker Compose & Webhook Config
- **Files to modify:**
  - `docker-compose.yml`
  - `infra/livekit/livekit.dev.yaml`
  - `infra/livekit/livekit.yaml`
  - `infra/nginx/livekit.conf`
  - `.env.example`
  - `scripts/restart-backend.sh`
- **Exact changes:**
  1. **Eliminate empty `webhook.api_key` and hardcoded `:8080` port:**
     - LiveKit supports environment variable expansion or CLI flags, OR generate/render `/etc/livekit.yaml` / pass `--key-file` / use `LIVEKIT_WEBHOOK_URL` (`http://127.0.0.1:${API_PORT:-8080}/api/v1/webhooks/livekit`) and set `webhook.api_key` to `${LIVEKIT_API_KEY}`!
     - Specifically: add a lightweight entrypoint wrapper script (`infra/livekit/entrypoint.sh`) mounted into the `livekit` service that substitutes `${LIVEKIT_API_KEY}`, `${API_PORT:-8080}`, `${LIVEKIT_NODE_IP:-}`, and `${LIVEKIT_TURN_DOMAIN:-}` into `/tmp/livekit.resolved.yaml` (omitting `webhook:` cleanly only if `LIVEKIT_API_KEY` is unset, and omitting `node_ip` if empty) before `exec /livekit-server --config /tmp/livekit.resolved.yaml`.
  2. **Prevent startup crash when `/etc/letsencrypt` is absent (`docker-compose.yml:283-286`):**
     - Do not bind-mount `/etc/letsencrypt` unconditionally in dev, or default `LIVEKIT_CONFIG_FILE` to `./infra/livekit/livekit.dev.yaml` for local/LAN setups and document switching to `./infra/livekit/livekit.yaml` + TLS volume mount for production.
  3. **Align `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET` between `api` and `livekit` (`docker-compose.yml:199-200, 281`):**
     - Remove the mismatched `devkey` fallback on `livekit` (require explicit `.env` keys, with `restart-backend.sh` checking both `LIVEKIT_API_KEY` and `LIVEKIT_API_SECRET` are non-empty and `>= 32` chars for secret before starting `livekit`).
  4. **Fix LAN / NAT ICE candidates (`infra/livekit/livekit.dev.yaml`):**
     - Support optional `rtc.node_ip: ${LIVEKIT_NODE_IP}` (host's LAN IP, e.g. `192.168.x.x`, or public VPS IP) and set `enable_loopback_candidate: false` when `node_ip` is set so LiveKit never advertises `172.x.x.x` Docker bridge IPs or `127.0.0.1` to physical phones.
     - For cross-network (Wi-Fi ↔ Cellular), document enabling `turn.enabled: true` with valid TLS certs (port `5349/tcp` + `3478/udp`) in `livekit.yaml` AND `use_external_ip: true` on VPS deployments.
  5. **Update `infra/nginx/livekit.conf` firewall comments:**
     - Add `sudo ufw allow in on docker0 to any port 7880 proto tcp` (and `br-+` if using custom Compose bridge network) alongside `ufw deny 7880/tcp` so `api` -> `host.docker.internal:7880` is never blocked!
     - Verify `proxy_pass` and `Upgrade`/`Connection` headers (`livekit.conf:20-29` are already correct; add `proxy_pass http://127.0.0.1:${API_PORT};` note for the webhook location block).
  6. **Enhance `scripts/restart-backend.sh`:**
     - After starting `livekit`, run a real HTTP probe (`wait_for_http "LiveKit SFU" "http://127.0.0.1:7880" 30`) AND verify from inside `cp-chat-api-1` that `SERVICE_LIVEKIT_URL` is reachable.

---

### Phase 3: Mobile Call Controller, Rollback, LiveKit Media & Audio Routing (`SIG-1`, `SIG-3`, `MED-1`)
**Goal:** Ensure calls cleanly roll back on media failure, survive reconnects/hangups without false errors, and deliver clear two-way audio with working mute/speaker/Bluetooth/camera controls.

#### Task 3.1 — Backend Rollback & State Machine Hardening (`mobile/lib/features/calls/call_controller.dart`)
- **Exact changes:**
  1. **Re-entry guard:** Add `bool _starting = false;` checked at the top of `startCall()`, `joinGroupCall()`, and `acceptIncoming()`, cleared in `finally`, eliminating double-tap races across `await perms.ensureFor...()`.
  2. **Server rollback on `_connectToLiveKit()` failure:**
     - Track `String? grantedCallId;` and `bool isRinging1on1;` after `apiClient.startCall` / `acceptCall` / `joinCall`.
     - If `_connectToLiveKit()` throws, call `unawaited(_rollbackGrantedCall(grantedCallId, isRinging1on1: isRinging1on1))` (`cancelCall` if 1:1 ringing, `leaveCall` otherwise) before `_transitionTerminal(CallStatus.failed, errorMessage: ...)`.
  3. **Promote caller to `connected` if remote peer is already in room:**
     - In `LiveKitMediaService.connect()`, after `room.connect()`, if `room.remoteParticipants.isNotEmpty`, emit `CallMediaConnectionEvent.remoteParticipantJoined` so `CallController` transitions `CallStatus.calling -> CallStatus.connected` even if WS `call_accepted` was missed.
  4. **Differentiate clean remote disconnect vs. network failure:**
     - Extend `CallMediaConnectionEvent` (or carry `DisconnectReason?`) so `DisconnectReason.roomDeleted`, `DisconnectReason.participantRemoved`, or `DisconnectReason.clientInitiated` transitions cleanly to `CallStatus.ended (reason: 'Call ended')` **without** attempting `refreshCallToken()` or showing `"Connection lost"`.
  5. **Suppress spurious `RoomDisconnectedEvent` during `connect()`:**
     - In `LiveKitMediaService`, track `bool _connecting = true;` during `await room.connect(...)` so a `RoomDisconnectedEvent` fired synchronously during a failed `connect()` does not trigger a duplicate `_onMediaConnectionEvent(disconnected)` race with `startCall()`'s `catch` block.

#### Task 3.2 — Fix Android Audio Focus, Speaker/Bluetooth Routing & Track Verification (`mobile/lib/features/calls/livekit_media_service.dart`, `call_controller.dart`, `main.dart`)
- **Exact changes:**
  1. **Initialize LiveKit WebRTC with communication preset at startup (`mobile/lib/main.dart`):**
     - Call `await LiveKitClient.initialize(initialAudioSessionOptions: const AudioSessionOptions.communication());` once during startup (Android-guarded, inside non-fatal `try/catch`).
  2. **Remove competing `package:audio_session` focus grabs (`call_controller.dart:821, 988, 1008-1029`):**
     - Remove `_configureAudioSession` (and unused `audio_session` calls) from `CallController` so `livekit_client 2.14.0`'s `LKAudioSwitchManager` is the **single owner** of Android `AudioManager.MODE_IN_COMMUNICATION`, `AUDIOFOCUS_GAIN`, and `CommDeviceAudioSwitch` / `AudioSwitch`.
  3. **Fix `setAudioRoute()` & `refreshAudioRoutes()` (`livekit_media_service.dart:196-242`):**
     - `AudioRoute.speaker`: call `await AudioManager.instance.setSpeakerOutputPreferred(true, force: true);` so speakerphone works even when a headset is connected.
     - `AudioRoute.earpiece`: call `await AudioManager.instance.setSpeakerOutputPreferred(false, force: false);` (note: if Bluetooth is connected and user specifically picked earpiece vs Bluetooth, use `LKAudioSwitchManager` / `AudioManager.instance` consistently without fighting `flutter_webrtc`).
     - `AudioRoute.bluetooth`: call `await AudioManager.instance.setSpeakerOutputPreferred(false, force: false);` — `LKAudioSwitchManager` automatically prioritizes `BluetoothHeadset` first in `preferredDeviceList` (`LKAudioSwitchManager.kt:232`) once `BLUETOOTH_CONNECT` is granted! Do **not** call `flutter_webrtc`'s disabled `Hardware.instance.selectAudioOutput()`.
     - Subscribe to `Hardware.instance.onDeviceChange` while connected so connecting/disconnecting a Bluetooth headset updates `availableAudioRoutes` live.
  4. **Verify local microphone track publication & add connect timeout (`livekit_media_service.dart:100-112`):**
     - Pass explicit `ConnectOptions(timeouts: const Timeouts(connection: Duration(seconds: 12), ...))` to `room.connect(...)` and apply an outer `.timeout(const Duration(seconds: 15))` so unreachable hosts fail fast with a clear `"Call server unreachable (timeout)"` error instead of hanging.
     - Immediately after `room.connect()`, verify `if (room.localParticipant != null && !room.localParticipant!.isMicrophoneEnabled()) { await room.localParticipant!.setMicrophoneEnabled(true); }` and log track publication status (`audio_published`, `video_published`, `remote_count`) via `AppLogger.info('call', ...)`.
     - Verify `RoomOptions` leaves `autoSubscribe: true` (default) so remote audio tracks are always subscribed and played automatically; never unsubscribe remote audio tracks in `_applyVideoSubscriptions()`.

---

### Phase 4: Android Native Foreground Service, Permissions & Incoming Call Push (`AND-1`, `AND-2`)
**Goal:** Make ongoing calls crash-free on Android 14/15/16 when minimized/screen-locked and make background/terminated incoming call notifications rock-solid.

#### Task 4.1 — Harden `CallForegroundService.kt` (`mobile/android/app/src/main/kotlin/com/cpchat/mobile/CallForegroundService.kt`)
- **Exact changes:**
  1. Change `onStartCommand` return value from `START_STICKY` (`L89`) to `START_NOT_STICKY`.
  2. Guard `if (intent == null) { stopForegroundCompat(); stopSelf(); return START_NOT_STICKY }` at the top of `onStartCommand`.
  3. In `promoteToForeground(notification, withCamera)`:
     - On `Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE` (API 34+): if `types == 0` (neither `RECORD_AUDIO` nor `CAMERA` is granted), do **not** call 2-arg `startForeground` (which throws `MissingForegroundServiceTypeException`); instead log a warning, call `stopSelf()`, and bail out safely.
     - Wrap `startForeground(...)` in `try { ... } catch (e: SecurityException)` and `catch (e: IllegalStateException)` (covering `ForegroundServiceStartNotAllowedException` on API 31+): log via `android.util.Log.w("CallFGS", ...)`, call `stopSelf()`, and avoid crashing the app process.

#### Task 4.2 — Add ProGuard Keep Rule for `AudioSwitch` (`mobile/android/app/proguard-rules.pro`)
- **Exact changes:**
  - Add `-keep class com.twilio.audioswitch.** { *; }` under the `# WebRTC & LiveKit` section (`L44-49`).

#### Task 4.3 — Fix Incoming Call Notification Focus, Channel Parity & Permissions
- **Files to modify:**
  - `mobile/lib/main.dart`
  - `mobile/lib/features/calls/call_controller.dart`
  - `mobile/lib/features/calls/call_permissions.dart`
  - `mobile/lib/core/notifications/local_notification_service.dart`
- **Exact changes:**
  1. **Notification body tap when already ringing (`main.dart:467-478` & `call_controller.dart`):** Add `CallController.focusIncomingIfRinging(String callId)` (or check `if (state.status == CallStatus.ringing && state.currentCallId == callId)` -> push `/call/incoming` if not already there) before falling through to `handleFcmCallEvent`, so tapping the notification while the app is alive in memory never gets dropped by `_recentInvites`.
  2. **Avoid redundant notification permission prompts (`call_permissions.dart:39-42, 52-55`):** Only request `Permission.notification` if `(await Permission.notification.status).isDenied`, and log any caught exception in `_request()` via `AppLogger`.
  3. **Channel sound parity (`local_notification_service.dart:194-204`):** Ensure `LocalNotificationService` does not overwrite/degrade the `cpchat_calls` ringtone channel created by `MainActivity.kt:154-165` (use `UriAndroidNotificationSound` or only create channel if absent).
  4. **Edge cases explicitly handled:**
     - **Caller cancels before answer:** `POST /calls/:id/cancel {}` works (fixed `NET-1`), deletes room, sends WS `call_cancelled` + FCM `call_cancel` dismissing the callee's notification.
     - **Callee offline / background / killed:** `skipOnlineDevices: false` (fixed `SIG-2`) guarantees high-priority data-only FCM (`ttl: 45s`) wakes `BackgroundPushHandler._handleCallPush` -> shows full-screen incoming call notification with Accept/Decline actions.
     - **Timeout / no answer:** Backend `CallSweeper` (5 s interval) transitions expired 1:1 call to `missed` after 40 s, deletes room, sends WS `call_ended(missed)` + FCM `call_cancel(missed)`; mobile 42 s fallback timer cleans up if WS is down.
     - **Decline / busy:** `POST /calls/:id/reject {reason}` notifies caller with `call_rejected` (`"Call declined"` / `"Recipient is busy"`) and dismisses callee's other devices.
     - **Network reconnect:** `LiveKitMediaService` handles ICE restart (`RoomReconnectingEvent`), and on hard disconnect `CallController` calls `POST /calls/:id/token {}` (fixed `NET-1`) once before transitioning to `failed`.
     - **Screen locked / app minimized:** `CallForegroundService` (`microphone[|camera]`, `START_NOT_STICKY`), `WakelockPlus`, `setLockScreenVisible(true)`, `setProximityWakeLock(!video && earpiece)`, and `SessionLifecycle.onAppLifecycleChanged` keeping WS alive (`providers.dart:469`) keep calls uninterrupted.

---

### Phase 5: Automated Testing & Verification Plan
*(Detailed test matrix in Section 6 below.)*

---

## 5. Environment Configuration & Deployment Checklist

### 5.1 Required `.env` Variables
Add / update these keys in `/home/itsupport/cpchat/.env`:

```dotenv
# --- LiveKit SFU (REQUIRED to enable calling) ---
# Generate strong random values, e.g.:
#   LIVEKIT_API_KEY="lk_$(openssl rand -hex 8)"
#   LIVEKIT_API_SECRET="$(openssl rand -hex 24)"   # MUST be >= 32 chars
LIVEKIT_API_KEY=<generate-key>
LIVEKIT_API_SECRET=<generate-32+-char-secret>

# Internal URL used by the `api` container to call LiveKit RoomServiceClient:
SERVICE_LIVEKIT_URL=http://host.docker.internal:7880

# Client-reachable URL returned to Android devices in POST /calls responses:
# - Production / Release APK (REQUIRED — release blocks cleartext ws://):
#     LIVEKIT_PUBLIC_URL=wss://livekit.yourdomain.com
# - LAN Physical Device (Debug build only):
#     LIVEKIT_PUBLIC_URL=ws://<SERVER_LAN_IP>:7880
# - Android Emulator only:
#     LIVEKIT_PUBLIC_URL=ws://10.0.2.2:7880
LIVEKIT_PUBLIC_URL=ws://<SERVER_LAN_IP_OR_DOMAIN>:7880

# Host IP advertised by LiveKit for ICE candidates (LAN IP for LAN dev, or public IP / use_external_ip=true on VPS):
LIVEKIT_NODE_IP=<SERVER_LAN_OR_PUBLIC_IP>

# Config file:
# - Local / LAN dev (no TLS certs on host): ./infra/livekit/livekit.dev.yaml
# - Production VPS (with Let's Encrypt certs): ./infra/livekit/livekit.yaml
LIVEKIT_CONFIG_FILE=./infra/livekit/livekit.dev.yaml

LIVEKIT_TOKEN_TTL_SECONDS=600
CALL_RING_TIMEOUT_SECONDS=40
CALL_MAX_GROUP_PARTICIPANTS=20
```

### 5.2 Stack Restart & Verification Commands
1. **Apply migrations, rebuild `api` + `gateway`, and start `livekit`:**
   ```bash
   ./scripts/restart-backend.sh --with-livekit
   ```
2. **Verify all containers are running & healthy:**
   ```bash
   docker compose ps
   # Expect: postgres, redis, minio, api, gateway, livekit all Up (healthy/running)
   ```
3. **Verify LiveKit is listening and reachable from both host AND `cp-chat-api-1`:**
   ```bash
   ss -tulpn | grep -E ':(7880|7881|8081|8082)\b'
   curl -i http://127.0.0.1:7880
   docker exec cp-chat-api-1 node -e "fetch(process.env.LIVEKIT_URL).then(r=>console.log('LK from api:', r.status)).catch(console.error)"
   ```
4. **Verify host firewall (Runtime Verification Required on VPS/LAN hosts):**
   ```bash
   sudo ufw status verbose
   # Required for production (Nginx WSS + WebRTC media + TURN):
   #   443/tcp (Nginx WSS -> 127.0.0.1:7880)
   #   7881/tcp (WebRTC over TCP fallback)
   #   50000:60000/udp (WebRTC RTP/RTCP media; or 50000:50100/udp in dev)
   #   3478/udp & 5349/tcp (TURN/TLS for cellular/strict NAT)
   #   Allow docker0/br-* -> 7880/tcp if denying external 7880/tcp
   # For LAN debug testing without Nginx: allow 7880/tcp from LAN subnet only.
   ```
5. **Verify LiveKit webhook delivery hits `API_PORT` (e.g., `8082`) and passes signature verification:**
   - Tail `docker compose logs -f api livekit` during a test call and confirm `LiveKit webhook received` (`event: participant_joined`, `participant_left`, `room_finished`) appears with HTTP `200` (not `401` or hitting `:8080`).

### 5.3 Physical Android Device Checks
- **Debug vs. Release URL scheme:** Debug builds allow `ws://<LAN_IP>:7880` (`src/debug/res/xml/network_security_config.xml`). Release builds **require** `https://` (`API_BASE_URL`) and `wss://` (`WS_BASE_URL` and `LIVEKIT_PUBLIC_URL`).
- **Firebase / FCM:** Confirm `mobile/android/app/google-services.json` is present and `FIREBASE_*` env vars are set in `.env` (check `docker compose logs api | grep "FCM initialized"`).
- **Android 14+ Full-Screen Intent:** On Android 14+ devices, verify Settings → Apps → CP Chat → Notifications → *"Allow full-screen intents"* if lock-screen full-screen ringing is desired.

---

## 6. Verification Plan & Acceptance Criteria

### 6.1 Automated Tests to Run & Add
*(Per `AGENTS.MD` Rule 0: run `cd backend && npm run typecheck && npm test` and `cd mobile && flutter analyze && flutter test`. Do NOT run `flutter build apk` / `appbundle`.)*

#### Backend Tests (`backend/test/`)
1. **`backend/test/calls.test.ts`:**
   - **Regression for `NET-1`:** Send `POST` to `/accept`, `/join`, `/token`, `/cancel`, and `/leave` **with `headers: { ...auth(user), 'content-type': 'application/json' }` and NO body** -> assert `200`/`204` (never `422`).
   - **Regression for `INF-1`:** Test with disabled `LiveKitService` (`LIVEKIT_API_KEY=''`) -> assert `POST /conversations/:id/calls` returns `503` with `{ error: { code: 'calls_unavailable' } }`.
   - **Regression for `SIG-3` (cancel-vs-accept race):** Start 1:1 call, callee accepts (`active`), caller calls `POST /calls/:id/cancel` -> assert call transitions to `ended`, room is deleted, and callee receives `call_ended`.
   - **Regression for `SIG-3` (expired ring busy check):** User B has an expired ringing call (`ring_expires_at <= NOW()`) in Conv 1; User C calls User B in Conv 2 -> assert `201` (not `409 callee_busy`).
   - **Regression for `SIG-3` (post-`createRoom` error cleanup):** Simulate `mintToken` failure -> assert DB call is cleaned up and `deleteRoom` is invoked.
2. **`backend/test/gateway.test.ts` & `backend/test/notifications.test.ts`:**
   - **End-to-end WS call signaling:** Connect Caller + Callee sockets to `ChatGateway`; trigger `POST /conversations/:id/calls` -> assert Callee receives `call_incoming` frame over WS; trigger `/accept` -> Caller receives `call_accepted`; trigger `/leave` -> Callee receives `call_ended`.
   - **Regression for `SIG-2`:** With Callee marked online in Redis `conn:` AND holding a registered FCM FID, trigger `startCall()` -> assert `notifyCallEvent` IS dispatched with `type: 'call_invite'` and `push_schema: '2'`.

#### Mobile Tests (`mobile/test/`)
1. **`mobile/test/call_controller_test.dart`:**
   - **Regression for `NET-2`:** Real `ApiClient` backed by a mock `Dio` adapter returning HTTP `503 { "error": { "code": "calls_unavailable", "message": "Voice and video calling is not configured" } }` -> assert `startCall` throws/maps to `ApiException('calls_unavailable', ...)`, returns `CallStartFeedback.unavailable` with server message, logs an error to `AppLogger`, and **never** leaves `CallStatus.idle` (no `/call/active` flash).
   - **Regression for `NET-1`:** Real `ApiClient` with mock `Dio` adapter -> assert `acceptCall`, `joinCall`, `refreshCallToken`, `cancelCall`, and `leaveCall` send non-null JSON `{}` bodies.
   - **Regression for `SIG-1`:** `_FakeMediaEngine.connect()` throws `SocketException` after `startCall` succeeds -> assert `api.cancelledCalls` contains the `callId`, `CallController` cleans up FGS/wakelock, logs `call.livekit_connect_failed` to `AppLogger`, and surfaces a clear error message. Repeat for `acceptIncoming` and `joinGroupCall` (assert `api.leftCalls` contains `callId`).
   - **Regression for `SIG-3` (roomDeleted vs network drop):** Emit `CallMediaConnectionEvent.disconnected(reason: DisconnectReason.roomDeleted)` -> assert clean transition to `CallStatus.ended ('Call ended')` with **zero** `refreshCallToken` calls.
   - **Regression for `SIG-3` (double-tap guard):** Trigger two `startCall()` calls concurrently while permission future is pending -> assert `api.startCall` is invoked exactly once.
   - **Regression for `UI-1` (widget tests):** Pump `ChatScreen` / `ActiveCallScreen` / `IncomingCallScreen`:
     - Verify `callee_busy` shows `"Recipient is busy..."` (not `"Already in another call."`).
     - Verify failed group call shows error card (not `"Waiting for others to join..."`).
     - Verify `IncomingCallScreen` surfaces `CallStartFeedback.failed` error.

### 6.2 Manual End-to-End QA Checklist (2 Physical Android Devices)
- [ ] **Scenario 1 — Foreground 1:1 Voice & Video Call:**
  - Device A taps Voice Call on chat with Device B (both foreground).
  - Device B immediately displays `IncomingCallScreen` with caller name/avatar.
  - Device B taps **Accept** -> both enter `ActiveCallScreen`, timer ticks (`00:01...`).
  - Speak on Device A -> clearly heard on Device B; speak on Device B -> clearly heard on Device A.
  - Verify **Mute** silences outgoing audio and shows muted indicator; **Speaker / Earpiece / Bluetooth** switches audio output cleanly (including Speaker overriding wired/BT headset); **Camera toggle** upgrades voice -> video cleanly on Android 14+ without crashing; **Flip camera** switches front/back.
  - Device A taps **Hang Up** -> Device B cleanly exits with `"Call ended"` (NOT `"Connection lost"`), FGS notification disappears on both devices.
- [ ] **Scenario 2 — Background / Screen-Locked / Terminated Callee:**
  - Put Device B in background (within 2 s of locking screen — tests zombie-socket window `SIG-2`) and also force-kill Device B.
  - Device A places a call -> Device B receives high-priority incoming call notification within <2 s with ringtone/vibration and **Accept / Decline** actions.
  - Tap **Accept** on Device B -> app launches into `ActiveCallScreen`, two-way audio works normally, and minimizing/locking screen mid-call keeps audio alive via `CallForegroundService`.
- [ ] **Scenario 3 — Decline, No-Answer Timeout & Caller Cancel:**
  - Callee taps **Decline** -> Caller sees `"Call declined"` and exits cleanly.
  - Callee ignores for 40 s -> Backend sweeper ends call; both see `"No answer"` and callee notification auto-dismisses.
  - Caller taps **Hang Up** while ringing -> Callee's ringing screen and notification immediately dismiss (`"Call cancelled"`).
- [ ] **Scenario 4 — Forced Error Simulations (No Silent Failures):**
  - Stop `livekit` container -> Caller taps Call -> clear error message shown immediately (`"Voice & video calling is currently unavailable..."` or `"Could not initialize call room"`), `/logs` shows both backend `503` and mobile `call` error entry, state stays `idle` cleanly.
  - Deny microphone permission -> clear SnackBar / Settings dialog shown; no crash.
  - Airplane mode mid-call -> `"Connection unstable · Reconnecting..."` banner appears; restoring network reconnects or transitions cleanly to `"Connection lost"` with full cleanup.
- [ ] **Scenario 5 — Group Call & Cross-Network (Wi-Fi ↔ Cellular):**
  - Start group call on Device A -> Device B sees `"Ongoing call · 1 in call"` banner + **Join** button -> Device B joins -> both talk -> Device A leaves while Device B stays connected -> Device B leaves -> `room_finished` webhook clears banner on all clients.
  - Repeat 1:1 call with Device A on Wi-Fi and Device B on mobile cellular data (verifying `use_external_ip` + TURN/TLS `5349/tcp` / `3478/udp` audio traversal).
