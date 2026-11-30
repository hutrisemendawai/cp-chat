import { randomUUID } from 'node:crypto';
import { createServer, type Server } from 'node:http';

import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';
import { WebSocket } from 'ws';

import { ChatGateway } from '../src/gateway/chat-gateway.js';
import { NotificationService } from '../src/lib/fcm.js';
import type { LiveKitClient } from '../src/lib/livekit.js';
import { createContext } from '../src/http/context.js';
import { buildServer } from '../src/http/server.js';
import { createLogger } from '../src/lib/logger.js';
import { signAccessToken } from '../src/lib/tokens.js';
import {
  TEST_CONFIG,
  auth,
  createDirect,
  createGroup,
  createHarness,
  registerUser,
  truncateAll,
  type TestHarness,
  type TestUser,
} from './helpers.js';

let harness: TestHarness;
let gateway: ChatGateway;
let server: Server;
let port: number;

beforeAll(async () => {
  harness = await createHarness();
  const ctx = createContext(TEST_CONFIG, harness.db, harness.redis);
  const notifications = new NotificationService(TEST_CONFIG, createLogger(TEST_CONFIG, 'test'));
  gateway = new ChatGateway(
    TEST_CONFIG,
    ctx,
    ctx.broker,
    notifications,
    createLogger(TEST_CONFIG, 'test'),
  );
  await gateway.start();

  server = createServer();
  server.on('upgrade', (request, socket, head) => gateway.handleUpgrade(request, socket, head));
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  port = (server.address() as { port: number }).port;
});

afterAll(async () => {
  await gateway.stop();
  await new Promise<void>((resolve) => server.close(() => resolve()));
  await harness.close();
});

beforeEach(async () => {
  await truncateAll(harness.db);
});

type TestSocket = {
  send: (frame: unknown) => void;
  wait: (match: (frame: Record<string, unknown>) => boolean, timeoutMs?: number) => Promise<Record<string, unknown>>;
  close: () => void;
};

async function waitForRegistration(user: TestUser): Promise<void> {
  for (let attempt = 0; attempt < 100; attempt += 1) {
    const node = await harness.redis.get(`conn:${user.id}:${user.deviceId}`);
    if (node) return;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  throw new Error('socket was never registered in Redis');
}

function connect(user: TestUser, { waitForRegistry = true } = {}): Promise<TestSocket> {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(`ws://127.0.0.1:${port}/ws?token=${encodeURIComponent(user.accessToken)}`);
    const inbox: Record<string, unknown>[] = [];
    const waiters: {
      match: (frame: Record<string, unknown>) => boolean;
      resolve: (frame: Record<string, unknown>) => void;
      timer: NodeJS.Timeout;
    }[] = [];

    ws.on('message', (data) => {
      const frame = JSON.parse(data.toString()) as Record<string, unknown>;
      const index = waiters.findIndex((waiter) => waiter.match(frame));
      if (index >= 0) {
        const [waiter] = waiters.splice(index, 1);
        clearTimeout(waiter.timer);
        waiter.resolve(frame);
      } else {
        inbox.push(frame);
      }
    });
    ws.on('error', reject);
    ws.on('open', () => {
      const socket: TestSocket = {
        send: (frame) => ws.send(JSON.stringify(frame)),
        wait: (match, timeoutMs = 4000) =>
          new Promise((res, rej) => {
            const existing = inbox.findIndex(match);
            if (existing >= 0) {
              res(inbox.splice(existing, 1)[0]!);
              return;
            }
            const timer = setTimeout(() => {
              // Drop the waiter, otherwise a later matching frame would resolve
              // a promise whose test already failed and be lost to the queue.
              const index = waiters.findIndex((waiter) => waiter.resolve === res);
              if (index >= 0) waiters.splice(index, 1);
              rej(new Error('timed out'));
            }, timeoutMs);
            waiters.push({ match, resolve: res, timer });
          }),
        close: () => ws.close(),
      };
      if (!waitForRegistry) {
        resolve(socket);
        return;
      }
      waitForRegistration(user).then(() => resolve(socket), reject);
    });
  });
}

async function pair() {
  const alice = await registerUser(harness, 'Alice');
  const bob = await registerUser(harness, 'Bob');
  const conversationId = await createDirect(harness, alice, bob);
  return { alice, bob, conversationId };
}

/**
 * A second login of the same account: the socket's device comes from the JWT
 * claim, so a distinct device needs a freshly signed token.
 */
function asDevice(user: TestUser, deviceId: string): TestUser {
  return {
    ...user,
    deviceId,
    accessToken: signAccessToken(user.id, deviceId, TEST_CONFIG),
  };
}

describe('chat gateway', () => {
  it('rejects an upgrade without a valid token', async () => {
    const outcome = await new Promise<string>((resolve) => {
      const ws = new WebSocket(`ws://127.0.0.1:${port}/ws?token=bogus`);
      ws.on('error', () => resolve('rejected'));
      ws.on('open', () => resolve('open'));
    });
    expect(outcome).toBe('rejected');
  });

  it('answers ping with pong', async () => {
    const { alice } = await pair();
    const socket = await connect(alice);

    socket.send({ type: 'ping' });
    const pong = await socket.wait((frame) => frame.type === 'pong');

    expect(pong.type).toBe('pong');
    socket.close();
  });

  it('acks the sender with `sent` and delivers to the recipient', async () => {
    const { alice, bob, conversationId } = await pair();
    const sender = await connect(alice);
    const recipient = await connect(bob);
    const clientMsgId = randomUUID();

    sender.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: clientMsgId,
      msg_type: 'text',
      content: 'Hello!',
    });

    const ack = await sender.wait((frame) => frame.type === 'status' && frame.status === 'sent');
    const delivered = await recipient.wait((frame) => frame.type === 'message');

    expect(ack).toMatchObject({ client_msg_id: clientMsgId, seq: 1, status: 'sent' });
    expect(delivered).toMatchObject({
      conversation_id: conversationId,
      client_msg_id: clientMsgId,
      seq: 1,
      sender_id: alice.id,
      msg_type: 'text',
      content: 'Hello!',
    });

    sender.close();
    recipient.close();
  });

  it('echoes the sender own message only as a status, not a message frame', async () => {
    const { alice, bob, conversationId } = await pair();
    const sender = await connect(alice);
    const recipient = await connect(bob);
    const clientMsgId = randomUUID();

    sender.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: clientMsgId,
      msg_type: 'text',
      content: 'echo',
    });
    await sender.wait((frame) => frame.type === 'status' && frame.status === 'sent');
    await recipient.wait((frame) => frame.type === 'message');

    await expect(sender.wait((frame) => frame.type === 'message', 400)).rejects.toThrow('timed out');

    sender.close();
    recipient.close();
  });

  it('propagates delivered and read status to the sender', async () => {
    const { alice, bob, conversationId } = await pair();
    const sender = await connect(alice);
    const recipient = await connect(bob);
    const clientMsgId = randomUUID();

    sender.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: clientMsgId,
      msg_type: 'text',
      content: 'status test',
    });
    await sender.wait((frame) => frame.type === 'status' && frame.status === 'sent');
    await recipient.wait((frame) => frame.type === 'message');

    recipient.send({ type: 'ack', conversation_id: conversationId, seq: 1, status: 'delivered' });
    const delivered = await sender.wait(
      (frame) => frame.type === 'status' && frame.status === 'delivered',
    );
    expect(delivered.client_msg_id).toBe(clientMsgId);

    recipient.send({ type: 'ack', conversation_id: conversationId, seq: 1, status: 'read' });
    const read = await sender.wait((frame) => frame.type === 'status' && frame.status === 'read');
    expect(read.client_msg_id).toBe(clientMsgId);

    const { rows } = await harness.db.query<{ last_read_seq: string }>(
      `SELECT last_read_seq FROM conversation_members
        WHERE conversation_id = $1 AND user_id = $2`,
      [conversationId, bob.id],
    );
    expect(Number(rows[0]!.last_read_seq)).toBe(1);

    sender.close();
    recipient.close();
  });

  it('rejects a send from a non-member', async () => {
    const { alice, bob, conversationId } = await pair();
    const eve = await registerUser(harness, 'Eve');
    const outsider = await connect(eve);
    const sender = await connect(alice);
    const recipient = await connect(bob);

    outsider.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: randomUUID(),
      msg_type: 'text',
      content: 'intruder',
    });
    const error = await outsider.wait((frame) => frame.type === 'error');
    expect(error.code).toBe('not_a_member');

    await expect(recipient.wait((frame) => frame.type === 'message', 400)).rejects.toThrow();

    outsider.close();
    sender.close();
    recipient.close();
  });

  it('announces a brand-new direct conversation to both members only', async () => {
    const alice = await registerUser(harness, 'Alice');
    const bob = await registerUser(harness, 'Bob');
    const eve = await registerUser(harness, 'Eve');

    // Alice adds Bob unilaterally: Bob must still learn of the new chat live.
    await harness.app.inject({
      method: 'POST',
      url: '/api/v1/friends',
      headers: { authorization: `Bearer ${alice.accessToken}` },
      payload: { user_id: bob.id },
    });

    const bobSocket = await connect(bob);
    const eveSocket = await connect(eve);

    const created = await harness.app.inject({
      method: 'POST',
      url: '/api/v1/conversations',
      headers: { authorization: `Bearer ${alice.accessToken}` },
      payload: { type: 'direct', member_ids: [bob.id] },
    });
    expect(created.statusCode).toBe(201);
    const conversationId = created.json().id as string;

    const notice = await bobSocket.wait((frame) => frame.type === 'conversation_updated');
    expect(notice.conversation_id).toBe(conversationId);

    // An unrelated connected outsider never sees the announcement.
    await expect(eveSocket.wait((frame) => frame.type === 'conversation_updated', 500)).rejects.toThrow(
      'timed out',
    );

    bobSocket.close();
    eveSocket.close();
  });

  it('does not re-announce an existing direct conversation', async () => {
    const { alice, bob, conversationId } = await pair();
    const bobSocket = await connect(bob);

    const reopened = await harness.app.inject({
      method: 'POST',
      url: '/api/v1/conversations',
      headers: { authorization: `Bearer ${alice.accessToken}` },
      payload: { type: 'direct', member_ids: [bob.id] },
    });
    expect(reopened.statusCode).toBe(201);
    expect(reopened.json().id).toBe(conversationId);

    await expect(
      bobSocket.wait((frame) => frame.type === 'conversation_updated', 500),
    ).rejects.toThrow('timed out');

    bobSocket.close();
  });

  it('enriches the live message frame with conversation and sender hints', async () => {
    const { alice, bob, conversationId } = await pair();
    const sender = await connect(alice);
    const recipient = await connect(bob);

    sender.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: randomUUID(),
      msg_type: 'text',
      content: 'with hints',
    });
    const direct = await recipient.wait((frame) => frame.type === 'message');
    expect(direct).toMatchObject({
      conversation_type: 'direct',
      conversation_name: null,
      sender_name: 'Alice',
      sender_avatar_url: null,
    });

    const groupId = await createGroup(harness, alice, [bob], 'Weekend Squad');
    sender.send({
      type: 'send',
      conversation_id: groupId,
      client_msg_id: randomUUID(),
      msg_type: 'text',
      content: 'group hello',
    });
    const group = await recipient.wait(
      (frame) => frame.type === 'message' && frame.conversation_id === groupId,
    );
    expect(group).toMatchObject({
      conversation_type: 'group',
      conversation_name: 'Weekend Squad',
    });

    sender.close();
    recipient.close();
  });

  it('rejects a non-UUIDv4 client_msg_id and empty text', async () => {
    const { alice, bob, conversationId } = await pair();
    const socket = await connect(alice);

    socket.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: 'not-a-uuid',
      msg_type: 'text',
      content: 'x',
    });
    const badId = await socket.wait((frame) => frame.type === 'error');
    expect(badId.code).toBe('validation_error');

    socket.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: randomUUID(),
      msg_type: 'text',
      content: '   ',
    });
    const empty = await socket.wait((frame) => frame.type === 'error');
    expect(empty.code).toBe('validation_error');

    socket.close();
    void bob;
  });

  it('deduplicates a retried send and keeps seq contiguous', async () => {
    const { alice, bob, conversationId } = await pair();
    const sender = await connect(alice);
    const recipient = await connect(bob);
    const clientMsgId = randomUUID();

    sender.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: clientMsgId,
      msg_type: 'text',
      content: 'once',
    });
    await sender.wait((frame) => frame.type === 'status' && frame.status === 'sent');
    await recipient.wait((frame) => frame.type === 'message');

    sender.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: clientMsgId,
      msg_type: 'text',
      content: 'once',
    });
    const retryAck = await sender.wait((frame) => frame.type === 'status' && frame.status === 'sent');
    expect(retryAck.seq).toBe(1);

    const secondId = randomUUID();
    sender.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: secondId,
      msg_type: 'text',
      content: 'second',
    });
    const secondAck = await sender.wait(
      (frame) => frame.type === 'status' && frame.client_msg_id === secondId,
    );
    expect(secondAck.seq).toBe(2);

    const { rows } = await harness.db.query<{ count: string }>(
      `SELECT count(*)::text AS count FROM messages WHERE conversation_id = $1`,
      [conversationId],
    );
    expect(rows[0]!.count).toBe('2');

    sender.close();
    recipient.close();
  });

  it('registers and removes the connection routing map', async () => {
    const { alice } = await pair();
    const socket = await connect(alice);

    const node = await harness.redis.get(`conn:${alice.id}:${alice.deviceId}`);
    expect(node).toBe(TEST_CONFIG.gatewayNodeId);
    const presence = await harness.redis.get(`presence:${alice.id}`);
    expect(presence).not.toBeNull();

    socket.close();
    await new Promise((resolve) => setTimeout(resolve, 300));

    expect(await harness.redis.get(`conn:${alice.id}:${alice.deviceId}`)).toBeNull();
  });

  it('fans a group message out to every other member exactly once', async () => {
    const alice = await registerUser(harness, 'Alice');
    const bob = await registerUser(harness, 'Bob');
    const carol = await registerUser(harness, 'Carol');
    const groupId = await createGroup(harness, alice, [bob, carol], 'Team');

    const sender = await connect(alice);
    const bobSocket = await connect(bob);
    const carolSocket = await connect(carol);
    const clientMsgId = randomUUID();

    sender.send({
      type: 'send',
      conversation_id: groupId,
      client_msg_id: clientMsgId,
      msg_type: 'text',
      content: 'hello team',
    });

    const ack = await sender.wait((frame) => frame.type === 'status' && frame.status === 'sent');
    const bobFrame = await bobSocket.wait(
      (frame) => frame.type === 'message' && frame.client_msg_id === clientMsgId,
    );
    const carolFrame = await carolSocket.wait(
      (frame) => frame.type === 'message' && frame.client_msg_id === clientMsgId,
    );

    expect(ack.seq).toBe(1);
    expect(bobFrame).toMatchObject({ conversation_id: groupId, sender_id: alice.id, seq: 1 });
    expect(carolFrame).toMatchObject({ conversation_id: groupId, sender_id: alice.id, seq: 1 });

    sender.close();
    bobSocket.close();
    carolSocket.close();
  });

  it('broadcasts an aggregated read receipt in a group', async () => {
    const alice = await registerUser(harness, 'Alice');
    const bob = await registerUser(harness, 'Bob');
    const carol = await registerUser(harness, 'Carol');
    const groupId = await createGroup(harness, alice, [bob, carol], 'Team');

    const sender = await connect(alice);
    const bobSocket = await connect(bob);
    const carolSocket = await connect(carol);
    const clientMsgId = randomUUID();

    sender.send({
      type: 'send',
      conversation_id: groupId,
      client_msg_id: clientMsgId,
      msg_type: 'text',
      content: 'read me',
    });
    await sender.wait((frame) => frame.type === 'status' && frame.status === 'sent');
    await bobSocket.wait((frame) => frame.type === 'message');
    await carolSocket.wait((frame) => frame.type === 'message');

    bobSocket.send({ type: 'ack', conversation_id: groupId, seq: 1, status: 'read' });
    const first = await sender.wait(
      (frame) => frame.type === 'read_receipt' && frame.reader_id === bob.id,
    );

    expect(first).toMatchObject({
      conversation_id: groupId,
      seq: 1,
      sender_id: alice.id,
      client_msg_id: clientMsgId,
      read_count: 1,
      member_count: 2,
    });

    carolSocket.send({ type: 'ack', conversation_id: groupId, seq: 1, status: 'read' });
    const second = await sender.wait(
      (frame) => frame.type === 'read_receipt' && frame.reader_id === carol.id,
    );
    expect(second.read_count).toBe(2);

    sender.close();
    bobSocket.close();
    carolSocket.close();
  });

  it('stops delivering to a member removed from the group', async () => {
    const alice = await registerUser(harness, 'Alice');
    const bob = await registerUser(harness, 'Bob');
    const carol = await registerUser(harness, 'Carol');
    const groupId = await createGroup(harness, alice, [bob, carol], 'Team');

    const sender = await connect(alice);
    const bobSocket = await connect(bob);
    const carolSocket = await connect(carol);

    const removed = await harness.app.inject({
      method: 'DELETE',
      url: `/api/v1/conversations/${groupId}/members/${carol.id}`,
      headers: { authorization: `Bearer ${alice.accessToken}` },
    });
    expect(removed.statusCode).toBe(204);

    // The removed member is told so their client can drop the group locally.
    const notice = await carolSocket.wait((frame) => frame.type === 'conversation_updated');
    expect(notice.conversation_id).toBe(groupId);

    const clientMsgId = randomUUID();
    sender.send({
      type: 'send',
      conversation_id: groupId,
      client_msg_id: clientMsgId,
      msg_type: 'text',
      content: 'after removal',
    });
    await bobSocket.wait((frame) => frame.type === 'message' && frame.client_msg_id === clientMsgId);
    await expect(carolSocket.wait((frame) => frame.type === 'message', 400)).rejects.toThrow();

    sender.close();
    bobSocket.close();
    carolSocket.close();
  });

  it('delivers a self-sent message to the sender other devices', async () => {
    const { alice, bob, conversationId } = await pair();
    const primary = await connect(alice);
    // A second login of the same account on another device.
    const secondary = await connect(asDevice(alice, 'alice-second-device'));
    const recipient = await connect(bob);
    const clientMsgId = randomUUID();

    primary.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: clientMsgId,
      msg_type: 'text',
      content: 'from my phone',
    });

    await primary.wait((frame) => frame.type === 'status' && frame.status === 'sent');
    await recipient.wait((frame) => frame.type === 'message');

    // The other device sees the message frame so its history stays in sync.
    const mirrored = await secondary.wait(
      (frame) => frame.type === 'message' && frame.client_msg_id === clientMsgId,
    );
    expect(mirrored).toMatchObject({ conversation_id: conversationId, sender_id: alice.id });
    // But the originating device only ever gets its `sent` ack.
    await expect(primary.wait((frame) => frame.type === 'message', 400)).rejects.toThrow();

    primary.close();
    secondary.close();
    recipient.close();
  });

  it('syncs a read cursor to the reader other devices', async () => {
    const { alice, bob, conversationId } = await pair();
    const sender = await connect(alice);
    const phone = await connect(bob);
    const tablet = await connect(asDevice(bob, 'bob-tablet'));
    const clientMsgId = randomUUID();

    sender.send({
      type: 'send',
      conversation_id: conversationId,
      client_msg_id: clientMsgId,
      msg_type: 'text',
      content: 'read on one device',
    });
    await sender.wait((frame) => frame.type === 'status' && frame.status === 'sent');
    await phone.wait((frame) => frame.type === 'message');
    await tablet.wait((frame) => frame.type === 'message');

    phone.send({ type: 'ack', conversation_id: conversationId, seq: 1, status: 'read' });

    const mirrored = await tablet.wait((frame) => frame.type === 'read_state');
    expect(mirrored).toMatchObject({ conversation_id: conversationId, seq: 1 });

    sender.close();
    phone.close();
    tablet.close();
  });

  it('broadcasts presence changes to peers who share a conversation', async () => {
    const { alice, bob, conversationId } = await pair();
    void conversationId;
    const bobSocket = await connect(bob);

    const aliceSocket = await connect(alice);
    const online = await bobSocket.wait(
      (frame) => frame.type === 'presence' && frame.user_id === alice.id,
    );
    expect(online.online).toBe(true);

    aliceSocket.close();
    const offline = await bobSocket.wait(
      (frame) => frame.type === 'presence' && frame.user_id === alice.id && frame.online === false,
    );
    expect(typeof offline.last_seen_at).toBe('string');

    bobSocket.close();
  });

  it('keeps a user online until their last device disconnects', async () => {
    const { alice, bob } = await pair();
    // Bob must already be listening before Alice comes online, because presence
    // transitions are broadcast once and are not replayed to late subscribers.
    const bobSocket = await connect(bob);

    const phone = await connect(alice);
    await bobSocket.wait(
      (frame) => frame.type === 'presence' && frame.user_id === alice.id && frame.online === true,
    );

    // A second device joins: the user was already online, so no new broadcast.
    const tablet = await connect(asDevice(alice, 'alice-tablet'));

    phone.close();
    await new Promise((resolve) => setTimeout(resolve, 300));
    // Still online via the tablet: no offline broadcast, presence key remains.
    expect(await harness.redis.get(`presence:${alice.id}`)).not.toBeNull();
    await expect(
      bobSocket.wait(
        (frame) => frame.type === 'presence' && frame.user_id === alice.id && frame.online === false,
        400,
      ),
    ).rejects.toThrow();

    tablet.close();
    const offline = await bobSocket.wait(
      (frame) => frame.type === 'presence' && frame.user_id === alice.id && frame.online === false,
    );
    expect(offline.online).toBe(false);

    bobSocket.close();
  });

  it('delivers call_incoming, call_accepted, and call_ended frames end-to-end over WebSocket', async () => {
    const fakeLiveKit: LiveKitClient = {
      enabled: true,
      publicUrl: 'wss://livekit.test.local',
      createRoom: async () => undefined,
      deleteRoom: async () => undefined,
      listRooms: async () => [],
      mintToken: async () => ({ token: 'fake-lk-jwt', expiresIn: 600 }),
      verifyWebhook: async () => {
        throw new Error('unused');
      },
    };
    const callCtx = createContext(TEST_CONFIG, harness.db, harness.redis, undefined, {
      livekit: fakeLiveKit,
    });
    const callApp = buildServer(callCtx, createLogger(TEST_CONFIG, 'test-gw-calls'));
    await callApp.ready();

    try {
      const { alice, bob, conversationId } = await pair();
      const aliceSocket = await connect(alice);
      const bobSocket = await connect(bob);

      // Caller starts 1:1 call -> Callee receives `call_incoming` over WS.
      const startRes = await callApp.inject({
        method: 'POST',
        url: `/api/v1/conversations/${conversationId}/calls`,
        headers: auth(alice),
        payload: { media_type: 'voice' },
      });
      expect(startRes.statusCode).toBe(201);
      const callId = startRes.json().call.id as string;

      const incoming = await bobSocket.wait((frame) => frame.type === 'call_incoming');
      expect(incoming).toMatchObject({
        type: 'call_incoming',
        call_id: callId,
        conversation_id: conversationId,
        call_type: '1on1',
        media_type: 'voice',
      });

      // Callee accepts -> Caller receives `call_accepted` over WS.
      const acceptRes = await callApp.inject({
        method: 'POST',
        url: `/api/v1/calls/${callId}/accept`,
        headers: { ...auth(bob), 'content-type': 'application/json' },
      });
      expect(acceptRes.statusCode).toBe(200);

      const accepted = await aliceSocket.wait((frame) => frame.type === 'call_accepted');
      expect(accepted).toMatchObject({
        type: 'call_accepted',
        call_id: callId,
        accepted_by: bob.id,
      });

      // Caller leaves -> Callee receives `call_ended` over WS.
      const leaveRes = await callApp.inject({
        method: 'POST',
        url: `/api/v1/calls/${callId}/leave`,
        headers: { ...auth(alice), 'content-type': 'application/json' },
      });
      expect(leaveRes.statusCode).toBe(204);

      const ended = await bobSocket.wait((frame) => frame.type === 'call_ended');
      expect(ended).toMatchObject({
        type: 'call_ended',
        call_id: callId,
        reason: 'hangup',
      });

      aliceSocket.close();
      bobSocket.close();
    } finally {
      await callApp.close();
      await callCtx.broker.close();
    }
  });
});
