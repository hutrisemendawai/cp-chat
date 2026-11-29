Act as a Senior Mobile, Backend & Real-Time Communications Architect. Your sole objective is to inspect this repository and produce a thorough, implementation-ready `plan.md` in the repository root for adding **1-on-1 and Group Voice/Video Calls** using a **self-hosted LiveKit server** on this same server, with backend implementation inside the `backend/` folder.

Do NOT write, modify, or refactor any application, backend, or infrastructure code yet. Only analyze the codebase and generate `plan.md`.

---

### Fixed Project Constraints
- **LiveKit Hosting:** Self-hosted on this same server (alongside the existing backend/reverse proxy stack).
- **Call Scope:** Both **1-on-1 calls** and **Group calls** (voice and video, with ability to upgrade/toggle video mid-call).
- **Backend Location:** Existing `backend/` directory in this repository.
- **Client Platform:** Focus on Android (exclude desktop/iOS-specific setup unless already present and required to keep the build green).

---

### Step 1: Mandatory Codebase Discovery
Before writing `plan.md`, inspect both the client codebase and `backend/` to ground every decision in the actual repository:
1. **Client:** Identify the framework, SDK versions, state management, routing, DI, existing chat/group models, WebSocket/real-time client, and push notification handler (FCM / local notifications).
2. **Android Config:** Inspect `AndroidManifest.xml`, `build.gradle` / `build.gradle.kts`, and ProGuard rules for current `minSdk`, `compileSdk`, permissions, and existing services.
3. **Backend (`backend/`):** Identify the language/framework, auth middleware, database schema & migration setup, existing 1-on-1 and group membership tables, real-time signaling layer (WebSocket/Socket.IO/etc.), push notification sender, and environment config.
4. **Server / Deployment Files:** Check for existing `docker-compose.yml`, `Dockerfile`, Nginx/Caddy configs, or systemd scripts in the repo so LiveKit integrates cleanly with the current hosting setup.

Do not invent existing file paths, tables, classes, or packages that are not present in the codebase.

---

### Step 2: Required Contents of `plan.md`
Write `plan.md` with the following sections, concrete and tailored to this repository:

#### 1. Scope & Assumptions
- Define exact behavior differences between **1-on-1 calls** and **Group calls** (ringing, busy state, late join, call termination rules).
- Document any missing server details (domain/subdomain for LiveKit, TLS cert mechanism, open firewall ports) in an explicit **Open Questions / Assumptions** subsection.

#### 2. Self-Hosted LiveKit Infrastructure Plan
Design the LiveKit deployment for this server:
- **Deployment topology:** Docker Compose service (or systemd if matching existing setup) for `livekit/livekit-server` + Redis (if needed for deployment setup).
- **`livekit.yaml` configuration:** API key/secret management via `.env`, `rtc.use_external_ip: true`, UDP port range (e.g., `50000-60000`), TCP fallback (`7881`), and **built-in TURN/TLS** config (for clients behind strict mobile/NAT networks).
- **Reverse proxy & firewall rules:** Exact WSS/HTTPS reverse proxy routing (e.g., `livekit.<domain>` -> `localhost:7880`) and required UFW/iptables ports (`7880`, `7881`, `50000-60000/udp`, `3478/udp`, `5349/tcp`).
- **Webhook routing:** Internal loopback/Docker network URL for LiveKit server webhooks hitting `backend/`.

#### 3. End-to-End Architecture & Signaling Flows
Clearly separate **Signaling** (handled by `backend/` WebSocket + push notifications) from **Media Transport** (handled by LiveKit SFU):
- **1-on-1 Call Flows:**
  - Outgoing invite -> active call record -> token fetch -> room join
  - Incoming delivery across Foreground, Background, and Terminated app states
  - Accept, reject, caller cancel, missed timeout (e.g., 30–45s), callee busy, and hangup
- **Group Call Flows:**
  - Starting a group call (validating group membership, creating/reusing an active room tied to the group chat)
  - Notifying group members + showing a live **"Active Call — Join"** banner/indicator in the group chat
  - Late join / leave (one user leaving does NOT end the group call; call ends only when the room empties via LiveKit `room_finished` webhook)
  - Handling concurrent start attempts (race condition where two group members tap Call simultaneously -> both join the same room)

#### 4. Backend Implementation Blueprint (`backend/`)
Specify exact files to create/modify inside `backend/`, matching its existing architecture:
- **Database / State Schema:** Tables or Redis structures for `calls` / `call_participants` (call ID, room name, type `1on1`/`group`, media `voice`/`video`, conversation/group ID, status, started/ended timestamps).
- **LiveKit Server SDK Integration:** Token minting service (verifying JWT auth + conversation/group membership before issuing short-lived LiveKit JWT with room grants; never exposing LiveKit API secret to clients).
- **REST Endpoints:** Start call, join existing group call, fetch/refresh token, reject/cancel/leave, fetch active call state for a chat/group.
- **Real-Time Signaling & Push:** Exact WebSocket event schemas and high-priority data-only push payloads to wake background/terminated Android devices without leaking sensitive info.
- **LiveKit Webhook Handler:** Signature-verified webhook endpoint handling `room_started`, `participant_joined`, `participant_left`, and `room_finished` to keep DB call status accurate even if a client crashes or loses connection.

#### 5. Client Dependencies & Android Platform Configuration
- Specify exact client packages to add (`livekit_client`, permissions, wakelock/audio routing, incoming call UI/foreground service) verified against the repo's current SDK versions.
- Detail exact Android changes:
  - `AndroidManifest.xml` permissions (`INTERNET`, `RECORD_AUDIO`, `CAMERA`, `BLUETOOTH_CONNECT`, `POST_NOTIFICATIONS`, `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_MICROPHONE`, `FOREGROUND_SERVICE_CAMERA`, `WAKE_LOCK`).
  - Android Foreground Service configuration to keep active calls alive when minimized or screen-locked.
  - Gradle / `minSdk` / `compileSdk` / ProGuard or R8 rules required for WebRTC/LiveKit.

#### 6. Client State Management & File-by-File Blueprint
Define the call state machine (`idle`, `calling`, `ringing`, `connecting`, `connected`, `reconnecting`, `ended`, `failed`) and list every new/modified client file with exact paths and concise contracts (no boilerplate code dumps):
- **LiveKit Media Service:** Room lifecycle, Simulcast + Dynacast configuration (critical for group video performance on Android), publishing/unpublishing mic & camera, mute/unmute, front/back camera switch, audio output routing (earpiece / speakerphone / Bluetooth), active speaker & connection quality listeners.
- **Signaling & Push Coordinator:** Syncing WebSocket/push events with call state, deduplicating ring events, handling cancel-vs-accept race conditions, and tracking active group calls per chat.
- **UI Components:**
  - Voice/video call buttons in 1-on-1 and group chat headers + live **"Join Call"** banner for ongoing group calls.
  - Incoming call screen/overlay, outgoing ringing screen, active 1-on-1 voice & video screens (remote full screen + draggable local PiP).
  - Active **Group Call UI**: adaptive participant video/avatar grid, active speaker highlight/pinning, participant count/list sheet, and bandwidth-safe video subscription handling for larger groups.
  - In-call controls: mute, speaker/audio selector, toggle camera mid-call, flip camera, hang up, call timer, reconnecting indicator.

#### 7. Edge Cases, Resource Cleanup & Security
- Runtime permission handling (granted, denied, permanently denied for mic/camera/notifications).
- Busy state handling (user in a 1-on-1 or group call receives another call).
- Network handoff (Wi-Fi <-> mobile data), LiveKit reconnect behavior, and ghost-room cleanup via webhooks.
- Strict resource disposal checklist (`Room.dispose()`, local track disposal, listener cleanup, foreground service stop, wakelock release).
- Security: room authorization checks in `backend/`, short token TTL, and explicit note on whether LiveKit E2EE is in scope now or deferred to a follow-up phase.

#### 8. Phased Implementation Roadmap
Break execution into sequential, independently verifiable phases:
1. Self-hosted LiveKit Server, Reverse Proxy & Firewall Setup
2. `backend/` Schema, LiveKit Token Endpoint, Signaling & Webhooks
3. Client Dependencies & Android Platform Configuration
4. Client Core LiveKit Service & 1-on-1 Calling
5. Group Calling (Active Banners, Adaptive Grid, Simulcast/Dynacast)
6. Background/Terminated Incoming Calls, Edge Cases & Cleanup

#### 9. Verification & Test Matrix
Provide a concrete test checklist covering 2–3 physical Android devices across:
- Self-hosted LiveKit connectivity over both Wi-Fi and cellular (verifying TURN/TLS fallback)
- 1-on-1 voice & video (foreground, background, terminated)
- Group voice & video (simultaneous start, late join via banner, one user leaves while call continues, last user leaves triggers `room_finished`)
- Audio routing (earpiece, speaker, Bluetooth), mid-call video toggle, camera flip, reject/cancel/timeout/busy, and network drop recovery

---

### Output Constraints
- Write the final output directly to `plan.md` in the repository root.
- Keep the plan concise, technical, and directly actionable—avoid filler prose and avoid dumping full UI or boilerplate code into `plan.md`.
- Do not modify any source files, configs, or run tests during this step.
