import assert from "node:assert/strict";
import { test } from "node:test";

import {
  agentIdFromBody,
  conversationIdFromBody,
  conversationIdFromSignedUrl,
  resolveConversationId,
} from "../supabase/functions/_shared/voice-contract.ts";

test("agentIdFromBody reads the system__agent_id webhook parameter", () => {
  assert.equal(
    agentIdFromBody({ parameters: { system__agent_id: "agent_123" } }),
    "agent_123",
  );
});

test("agentIdFromBody accepts the agent_id compatibility parameter", () => {
  assert.equal(
    agentIdFromBody({ parameters: { agent_id: "agent_123" } }),
    "agent_123",
  );
});

test("agentIdFromBody reads top-level and nested agent identities", () => {
  assert.equal(agentIdFromBody({ agent_id: "top" }), "top");
  assert.equal(agentIdFromBody({ data: { agentId: "data" } }), "data");
  assert.equal(
    agentIdFromBody({ dynamic_variables: { system__agent_id: "dynamic" } }),
    "dynamic",
  );
  assert.equal(agentIdFromBody({ arguments: { agentId: "args" } }), "args");
});

test("conversationIdFromBody reads the webhook conversation id", () => {
  assert.equal(
    conversationIdFromBody({ conversation_id: "conv_123" }),
    "conv_123",
  );
  assert.equal(
    conversationIdFromBody({
      parameters: { system__conversation_id: "conv_456" },
    }),
    "conv_456",
  );
});

test("conversationIdFromBody ignores caller-controlled conversation ids", () => {
  assert.equal(
    conversationIdFromBody({ parameters: { conversation_id: "injected" } }),
    null,
  );
});

test("conversationIdFromSignedUrl reads both supported query keys", () => {
  assert.equal(
    conversationIdFromSignedUrl(
      "wss://api.elevenlabs.io/v1/convai/conversation?conversation_id=conv_1",
    ),
    "conv_1",
  );
  assert.equal(
    conversationIdFromSignedUrl(
      "wss://api.elevenlabs.io/v1/convai/conversation?conversationId=conv_2",
    ),
    "conv_2",
  );
  assert.equal(conversationIdFromSignedUrl("not a url"), null);
});

test("resolveConversationId accepts a body-only or signed-url-only id", () => {
  const bodyOnly = resolveConversationId(
    { conversation_id: "conv_body" },
    "wss://api.elevenlabs.io/v1/convai/conversation",
  );
  assert.equal(bodyOnly.conversationId, "conv_body");
  assert.equal(bodyOnly.mismatch, false);

  const signedOnly = resolveConversationId(
    {},
    "wss://api.elevenlabs.io/v1/convai/conversation?conversation_id=conv_url",
  );
  assert.equal(signedOnly.conversationId, "conv_url");
  assert.equal(signedOnly.mismatch, false);
});

test("resolveConversationId rejects mismatched ids and missing ids", () => {
  const mismatch = resolveConversationId(
    { conversation_id: "conv_body" },
    "wss://api.elevenlabs.io/v1/convai/conversation?conversation_id=conv_url",
  );
  assert.equal(mismatch.conversationId, null);
  assert.equal(mismatch.mismatch, true);

  const missing = resolveConversationId(
    {},
    "wss://api.elevenlabs.io/v1/convai/conversation",
  );
  assert.equal(missing.conversationId, null);
  assert.equal(missing.mismatch, false);
});
