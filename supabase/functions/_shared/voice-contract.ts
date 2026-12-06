type JsonObject = Record<string, unknown>;

function asObject(value: unknown): JsonObject | undefined {
  return value && typeof value === "object" && !Array.isArray(value)
    ? (value as JsonObject)
    : undefined;
}

export function firstString(...values: unknown[]): string | null {
  for (const value of values) {
    if (typeof value === "string" && value.trim()) {
      return value.trim();
    }
  }

  return null;
}

export function agentIdFromBody(body: JsonObject): string | null {
  const data = asObject(body.data);
  const dynamicVariables = asObject(body.dynamic_variables);
  const params = asObject(body.parameters) ?? asObject(body.params);
  const args = asObject(body.arguments);

  return firstString(
    body.agent_id,
    body.agentId,
    body.system__agent_id,
    data?.agent_id,
    data?.agentId,
    dynamicVariables?.system__agent_id,
    params?.system__agent_id,
    params?.agent_id,
    params?.agentId,
    args?.system__agent_id,
    args?.agent_id,
    args?.agentId,
  );
}

export function conversationIdFromBody(body: JsonObject): string | null {
  const data = asObject(body.data);
  const dynamicVariables = asObject(body.dynamic_variables);
  const params = asObject(body.parameters) ?? asObject(body.params);
  const args = asObject(body.arguments);

  return firstString(
    body.conversation_id,
    body.conversationId,
    body.system__conversation_id,
    data?.conversation_id,
    data?.conversationId,
    dynamicVariables?.system__conversation_id,
    params?.system__conversation_id,
    args?.system__conversation_id,
  );
}

export function conversationIdFromSignedUrl(
  signedUrl: string,
): string | null {
  try {
    const url = new URL(signedUrl);

    return firstString(
      url.searchParams.get("conversation_id"),
      url.searchParams.get("conversationId"),
    );
  } catch {
    return null;
  }
}

export type ConversationIdResolution = {
  conversationId: string | null;
  bodyId: string | null;
  signedUrlId: string | null;
  mismatch: boolean;
};

export function resolveConversationId(
  body: JsonObject,
  signedUrl: string,
): ConversationIdResolution {
  const bodyId = conversationIdFromBody(body);
  const signedUrlId = conversationIdFromSignedUrl(signedUrl);
  const mismatch = Boolean(bodyId && signedUrlId && bodyId !== signedUrlId);

  return {
    conversationId: mismatch ? null : (bodyId ?? signedUrlId),
    bodyId,
    signedUrlId,
    mismatch,
  };
}
