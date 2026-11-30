# Call Feature Bug Investigation & Remediation Plan Prompt (`plancallbug.md`)

## 1. Role & Objective

You are a Senior Full-Stack, Real-Time Communication (WebRTC/LiveKit), and Mobile Engineer (Flutter + Android Kotlin + TypeScript/Node.js).

**Primary Task:**
Conduct a thorough, code-grounded investigation of this repository (**no guessing**), identify all root causes explaining why the voice/video call feature **immediately fails when attempting to place a call without showing any error**, and produce a comprehensive remediation plan document named **`plancallbug.md`** at the repository root.

> **IMPORTANT:** Do **NOT** modify any application code at this stage. Focus 100% on auditing the codebase, tracing the end-to-end call flow, verifying configurations and contracts, and writing a detailed, concrete, execution-ready `plancallbug.md`.

## 2. Problem Statement (Observed Symptoms)

1. When a user attempts to initiate an outgoing call, the call **immediately fails / terminates**.
2. **No error message** is displayed in the UI and no clear feedback is given to the user (*silent failure*).
3. **Target end-state after remediation:**
   * Outgoing calls from the caller **reliably reach** the callee (whether the callee's app is in the foreground, background, or terminated via WebSocket/FCM).
   * The incoming call screen appears properly and the callee can accept or decline the call.
   * Once accepted, both parties connect to the LiveKit media session and **can talk and hear each other normally** (clear two-way audio, working mute/speaker/camera/hangup controls, and calls stay alive when the screen locks or the app is backgrounded).
   * Whenever any failure occurs (permission denied, network down, backend/LiveKit unreachable, invalid token, etc.), the system **must surface a clear error to the user** and record structured logs (no silent failures).

## 3. Repository Context & Conventions

Before auditing the code, read the following documents first to understand the architecture, working rules, and the standard format/depth of fix plans in this repository:

* `AGENTS.MD`
* `call.md`
* `docs/ws-protocol.md`
* `docs/api-spec.yaml`
* `docs/architecture.md`
* `docs/logging.md`
* `bugfix1prompt.md`, `bugfix2.md`, `notifbugfix.md` (as references for analysis depth and remediation document formatting in this repo)

## 4. Mandatory Audit Scope (End-to-End Call Pipeline)

Systematically read and trace **all** of the following files. For each layer, verify the execution path line-by-line from tapping the "Call" button to two-way audio flowing.

### A. Mobile UI & Call State Machine (Flutter)

* `mobile/lib/features/chat/chat_screen.dart` (call button trigger)
* `mobile/lib/features/calls/call_controller.dart`
* `mobile/lib/features/calls/livekit_media_service.dart`
* `mobile/lib/features/calls/call_permissions.dart`
* `mobile/lib/features/calls/call_foreground_service.dart`
* `mobile/lib/features/calls/active_call_screen.dart`
* `mobile/lib/features/calls/incoming_call_screen.dart`
* `mobile/lib/features/calls/widgets/active_call_banner.dart`
* `mobile/lib/features/calls/widgets/call_controls_bar.dart`
* `mobile/lib/features/calls/widgets/group_call_grid.dart`
* `mobile/lib/core/models/call_models.dart`
* `mobile/lib/core/providers.dart`
* `mobile/lib/main.dart`

**Specific areas to inspect:**
1. **Silent Error Swallowing:** Audit every `try/catch`, `catchError`, early `return`, or state transition back to `idle`/`ended`/`failed` in `call_controller.dart` and `livekit_media_service.dart` that swallows exceptions or fails to surface errors to the UI.
2. **Permission Flow:** Check `call_permissions.dart` — verify whether requesting `microphone`, `camera`, `bluetoothConnect`, or `postNotifications` fails silently or aborts the call without notifying the user.
3. **Lifecycle & Race Conditions:** Trace the exact sequence: create call on backend → start Foreground Service → connect to LiveKit room → navigate to `ActiveCallScreen` → receive WS events (`call.ringing`, `call.accepted`, `call.ended`, etc.). Check for race conditions, unexpected `RoomDisconnectedEvent`, or widget `dispose()` tearing down the call immediately.
4. **Audio & Track Publishing:** Verify that the local audio track is actually published (`setMicrophoneEnabled(true)`), remote audio tracks are subscribed and played, and audio routing (earpiece/speaker/Bluetooth, Android `AudioManager` communication mode) is configured correctly.

### B. Android Native, Permissions, Foreground Service & Network Security

* `mobile/android/app/src/main/AndroidManifest.xml`
* `mobile/android/app/src/debug/AndroidManifest.xml`
* `mobile/android/app/src/main/kotlin/com/cpchat/mobile/CallForegroundService.kt`
* `mobile/android/app/src/main/kotlin/com/cpchat/mobile/MainActivity.kt`
* `mobile/android/app/src/main/res/xml/network_security_config.xml`
* `mobile/android/app/src/debug/res/xml/network_security_config.xml`
* `mobile/android/app/build.gradle.kts`
* `mobile/android/app/proguard-rules.pro`

**Specific areas to inspect:**
1. **Android 14/15 Foreground Service Compliance:** Verify whether `CallForegroundService.kt` calls `startForeground()` with the proper `foregroundServiceType` (`microphone`, `camera`, `phoneCall`) matching `AndroidManifest.xml`, and ensure runtime permissions are granted **before** starting the service (violations commonly throw a `SecurityException` that, if caught in Dart, causes an immediate silent call failure).
2. **MethodChannel Contract:** Match channel names, method names, and argument payloads between `call_foreground_service.dart` and `MainActivity.kt` / `CallForegroundService.kt`.
3. **Cleartext / TLS / WebSocket Blocking:** Inspect `network_security_config.xml` (both `main` and `debug`) to check if `ws://` or `http://` traffic to the LiveKit or backend host is blocked in debug or release builds.
4. **ProGuard / WebRTC Rules:** Check whether any minification/obfuscation rules could break `livekit_client` / `flutter_webrtc` in release builds.

### C. Networking, Signaling & Push Notifications (Mobile ↔ Backend)

* `mobile/lib/core/config/app_config.dart`
* `mobile/lib/core/network/api_client.dart`
* `mobile/lib/core/network/ws_client.dart`
* `mobile/lib/core/notifications/background_push_handler.dart`
* `mobile/lib/core/notifications/fcm_service.dart`
* `mobile/lib/core/notifications/local_notification_service.dart`
* `backend/src/http/call-routes.ts`
* `backend/src/domain/calls.ts`
* `backend/src/domain/call-signaling.ts`
* `backend/src/domain/call-sweeper.ts`
* `backend/src/gateway/chat-gateway.ts`
* `backend/src/gateway/inbound.ts`
* `backend/src/gateway/connection-registry.ts`
* `backend/src/lib/broker.ts`
* `backend/src/lib/fcm.ts`
* `backend/migrations/000011_calls.up.sql`

**Specific areas to inspect:**
1. **REST & WS Contracts:** Match exact endpoints, HTTP methods, request bodies, response JSON fields (`call_id`, `room_name`, `livekit_url`, `token`, etc.), and WebSocket event names/payload structures between backend and mobile.
2. **Delivery to Callee:** Trace how an incoming call reaches the callee:
   * When the callee is online via WebSocket (check routing in `connection-registry.ts`, `broker.ts`, `chat-gateway.ts`, and parsing in `ws_client.dart`).
   * When the callee is offline / backgrounded / terminated (check FCM payload generation in `fcm.ts` and handling in `background_push_handler.dart` and `local_notification_service.dart`).
3. **Call Sweeper & Timeouts:** Inspect `call-sweeper.ts` and call state transitions in `calls.ts` / `call-signaling.ts` — check if any condition immediately marks a newly created call as `ended`/`missed`/`failed` (e.g., participant state checks, stale call cleanup, or timestamp/timezone mismatches).
4. **Error Responses:** Check whether the backend returns specific error responses (e.g., `400/404/409/500/503`) or uninitialized LiveKit config errors that the mobile client swallows without surfacing.

### D. LiveKit Server, Token Generation, ICE/TURN & Docker/Nginx Config

* `backend/src/config.ts`
* `backend/src/lib/livekit.ts`
* `.env.example`
* `docker-compose.yml`
* `infra/livekit/livekit.dev.yaml`
* `infra/livekit/livekit.yaml`
* `infra/nginx/livekit.conf`
* `scripts/restart-backend.sh`

**Specific areas to inspect:**
1. **LiveKit URL Reachability:** What LiveKit URL does the backend return to mobile clients? Is it still an internal Docker hostname (`ws://livekit:7880`) or `localhost` that **cannot be reached from physical phones / emulators**?
2. **API Key & Secret Consistency:** Cross-check keys and secrets across `.env.example`, `docker-compose.yml`, `backend/src/config.ts`, `infra/livekit/livekit.dev.yaml`, and `infra/livekit/livekit.yaml`.
3. **JWT Grants & Claims:** Verify in `backend/src/lib/livekit.ts` that generated tokens include all required grants (`roomJoin: true`, `room`, `canPublish: true`, `canSubscribe: true`, `canPublishData: true`, unique `identity` per user/device, valid TTL).
4. **WebRTC Media Connectivity (ICE / UDP / TURN / `node_ip`):** Inspect `docker-compose.yml`, `infra/livekit/*.yaml`, and `infra/nginx/livekit.conf`:
   * Are RTC UDP/TCP ports properly exposed and aligned?
   * Are `use_external_ip`, `node_ip`, or TURN server settings configured so media can connect across different networks (Wi-Fi ↔ cellular / NAT)?
   * Does Nginx properly forward WebSocket upgrade headers (`Upgrade`, `Connection`) for LiveKit?

### E. Existing Tests

* `backend/test/calls.test.ts`
* `backend/test/gateway.test.ts`
* `backend/test/notifications.test.ts`
* `mobile/test/call_controller_test.dart`

Investigate why existing tests currently pass while the bug still happens in real usage (e.g., overly permissive mocks, missing failure-path assertions, or untested native/LiveKit integration).

## 5. Required Output Structure: `plancallbug.md`

Write your investigation findings and remediation plan to **`plancallbug.md`** using the following structure:

1. **Executive Summary**
   * High-level summary of the failure and a prioritized list of root causes discovered.
2. **Investigation Findings & Code Evidence (Root Cause Analysis)**
   * Group findings by category (Signaling, LiveKit/Media, Android Native/Permissions, UI/Silent Errors, Push/Incoming Call, Infrastructure/Config).
   * Every finding **must** include:
     * **ID & Severity** (`P0-Blocker`, `P1-Critical`, `P2-Important`).
     * **Exact Code Location** (`path/file:line` or symbol/function/class name).
     * **Evidence & Failure Mechanism** (why it causes the call to fail immediately without an error or prevents two-way audio).
     * **User Impact**.
3. **Target End-to-End Call Flow**
   * **Happy Path** (1-on-1 audio/video call & group call): Initiate → Ringing (WS + FCM) → Accept → LiveKit Connect → Two-Way Audio → End Call.
   * **Failure Path**: How each failure category is caught, logged, surfaced to the user, and cleaned up.
4. **Phased Implementation Plan**
   * Break the work into ordered phases/workstreams based on dependencies (e.g., Phase 1: Observability & Error Surfacing, Phase 2: Backend Signaling & LiveKit Config, Phase 3: Mobile Call Controller & Media/Audio, Phase 4: Android Native & Incoming Call Push, Phase 5: Testing & Verification).
   * For each task, specify:
     * Files to modify or add.
     * Exact changes required (API/WS contracts, state machine logic, LiveKit/Nginx/Docker config, permissions/FGS, audio routing).
     * Edge cases to handle (caller cancels before answer, callee offline, timeout/no-answer, decline, busy/already-in-call, network reconnect, app killed/screen locked).
5. **Environment Configuration & Deployment Checklist**
   * Required `.env` variables (especially public/LAN LiveKit URL, API key/secret, TURN/ICE if needed), stack restart steps (`docker-compose` / `scripts/restart-backend.sh`), and physical Android device checks.
6. **Verification Plan & Acceptance Criteria**
   * **Automated Tests:** Concrete list of new unit/integration tests to add under `backend/test/` and `mobile/test/` (including regression tests for every P0/P1 root cause).
   * **Manual End-to-End QA Checklist (2 Physical Devices / Emulators):**
     * Scenario 1: Caller → Callee (both foreground) — ring arrives, answer succeeds, two-way audio is clear, mute/speaker work, clean hangup.
     * Scenario 2: Caller → Callee (callee in background / screen locked) — incoming call notification appears, can answer, normal audio.
     * Scenario 3: Caller → Callee declines / no answer (timeout) / caller cancels before answer.
     * Scenario 4: Forced error simulations (LiveKit unreachable / microphone permission denied / network drop) — clear error shown in UI and logged, state resets cleanly without getting stuck.
     * Scenario 5: Cross-network call (Wi-Fi vs. Cellular) where applicable.

## 6. Analysis Quality Rules

* **Code-Grounded Facts Only:** Every root cause claim must reference actual files and lines/symbols in the repository. If something depends on external runtime configuration (such as local `.env` values or VPS firewall rules), explicitly mark it as **"Runtime Verification Required"** and provide the exact command to verify it.
* **Fix the Root Problem, Not Just the Symptoms:** Ensure `plancallbug.md` solves the full pipeline so calls actually reach the callee **and** both parties can converse normally—not merely surfacing error messages.
* **Execution-Ready:** The plan in `plancallbug.md` must be detailed enough that another engineer (or an AI coding agent in the next session) can implement the fixes directly without ambiguity.
