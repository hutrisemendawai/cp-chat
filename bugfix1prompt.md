Create a detailed, phased bug-fix implementation plan in English and save it as `bugfix1.md` at the repository root. Do NOT modify any application source code yet—only investigate the codebase and write `bugfix1.md`.

### Bug Description
When the mobile app is **terminated/closed**, incoming push notifications arrive on the device, but the notification body text displays `"Encrypted Message"` instead of the actual message text.
When the mobile app is **open (foreground)**, notifications display the actual decrypted message text properly. This issue only occurs when the app is closed/terminated.

### Mandatory Codebase Investigation
Before writing `bugfix1.md`, thoroughly inspect the existing architecture, conventions, and code paths across both backend and mobile:
1. **Docs & Project Rules:** `AGENTS.MD`, `docs/e2ee.md`, `plan.md`, `BUG.md`.
2. **Backend Push & Message Flow:**
   - `backend/src/lib/fcm.ts`
   - `backend/src/gateway/chat-gateway.ts`
   - `backend/src/domain/messages.ts`
   - `backend/src/lib/e2ee.ts`
   - `backend/test/notifications.test.ts`
3. **Mobile Notification, E2EE, Database & Account Isolation Flow:**
   - `mobile/lib/main.dart`
   - `mobile/lib/core/notifications/fcm_service.dart`
   - `mobile/lib/core/notifications/local_notification_service.dart`
   - `mobile/lib/core/notifications/message_notifier.dart`
   - `mobile/lib/core/notifications/notification_policy.dart`
   - `mobile/lib/core/notifications/push_registration.dart`
   - `mobile/lib/core/crypto/e2ee_manager.dart`
   - `mobile/lib/core/crypto/e2ee_service.dart`
   - `mobile/lib/core/account/` (`account_scope.dart`, `account_registry.dart`, `account_store.dart`, `account_paths.dart`, `partition_guard.dart`)
   - `mobile/lib/core/database/app_database.dart`, `mobile/lib/core/database/chat_dao.dart`
   - `mobile/lib/core/storage/token_store.dart`
   - `mobile/android/app/src/main/AndroidManifest.xml`
   - `mobile/test/notifications_test.dart`, `mobile/test/e2ee_delivery_test.dart`

### Requirements & Constraints for `bugfix1.md`
1. **Preserve End-to-End Encryption (E2EE):**
   - Do NOT break E2EE by sending plaintext message bodies to the server or through FCM notification payloads.
   - Analyze whether the backend currently sends an FCM `notification` block (which Android OS renders directly with `"Encrypted Message"` without invoking the Flutter background handler) vs. a high-priority `data`-only FCM message that wakes the Flutter background isolate (`@pragma('vm:entry-point')`) for client-side decryption and local notification rendering.
2. **Exact Root Cause Analysis:**
   - Trace and compare the exact foreground delivery/decryption/notification flow vs. the terminated/background FCM flow, referencing exact file paths, classes, and functions.
3. **Handle Critical Edge Cases Explicitly:**
   - **Ratchet / Double-Decryption Safety:** If the background isolate decrypts a message and advances E2EE session/ratchet state, ensure the decrypted message is persisted/deduplicated in the local Drift DB (`chat_dao.dart`) so that when the app later opens and receives the same message via WebSocket/sync, it does NOT fail trying to re-decrypt an already-consumed key.
   - **Isolate & Database Concurrency:** Guard against SQLite/key-store race conditions if the background isolate and main app isolate overlap.
   - **Per-Account Isolation:** Respect the existing account partitioning architecture (`core/account/*`). Verify the push target user matches the currently active signed-in account before decrypting or displaying a notification, and silently drop pushes if logged out or mismatched.
   - **FCM Payload Size Limit (4KB):** Define how large ciphertexts or group/prekey envelopes exceeding FCM data limits are handled (e.g., fetching the encrypted message by `messageId` via authenticated REST call from the background isolate).
   - **Non-Text & Fallback Display:** Ensure media/attachment messages display an appropriate label (e.g., `"Photo"`, `"File"`, or caption if available), and only fall back to `"Encrypted Message"` when decryption genuinely cannot be performed (e.g., missing session/key, locked keystore, unrecoverable error).
   - **Notification UX Parity:** Ensure terminated-state notifications match foreground notifications in title (sender/group name), body preview, Android notification channel, grouping/deduplication, DND/policy checks (`notification_policy.dart`), and tap-to-open deep-link navigation to the correct conversation.
   - **Backward Compatibility:** Note any impact on older installed APKs if the backend FCM payload format changes from `notification+data` to `data`-only.

### Required Structure of `bugfix1.md`
Organize `bugfix1.md` with clear, actionable sections:
1. **Executive Summary & Root Cause** (file-by-file trace of why foreground works and terminated shows `"Encrypted Message"`).
2. **Target Architecture & Data Flow** (step-by-step sequence from message send -> FCM push -> Android background isolate -> E2EE decrypt & DB persist -> local notification display -> app resume sync).
3. **Phased Implementation Plan** (broken into small, verifiable phases: Backend FCM payload changes, Mobile background isolate & E2EE/DB integration, Notification rendering & tap routing parity, Automated tests).
   - For each phase, list exact files to modify, concrete changes, and verification commands.
4. **Edge Cases & Failure Modes Matrix** (covering ratchet state, account mismatch, 4KB payload overflow, locked device/keystore, duplicate notifications, media messages).
5. **Testing & Real-Device Verification Plan** (unit/widget/backend tests + step-by-step manual test matrix for foreground, background, and force-closed/terminated states on physical Android devices).
