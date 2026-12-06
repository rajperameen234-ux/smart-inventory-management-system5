import { getDb } from "../_shared/db.ts";
import {
  HttpError,
  errorResponse,
  jsonResponse,
  optionsResponse,
  readJson,
  requireMethod,
  requireUser,
} from "../_shared/http.ts";

const SESSION_TTL_SECONDS = 2 * 60 * 60;

function elevenLabsBaseUrl(): string {
  const configured = Deno.env.get("ELEVENLABS_API_BASE")?.trim();
  const raw = configured || "https://api.elevenlabs.io";

  let parsed: URL;

  try {
    parsed = new URL(raw);
  } catch {
    throw new HttpError(500, "Voice assistant API base is misconfigured");
  }

  const isLocal =
    parsed.hostname === "localhost" || parsed.hostname === "127.0.0.1";

  if (parsed.protocol !== "https:" && !isLocal) {
    throw new HttpError(500, "Voice assistant API base must use HTTPS");
  }

  return parsed.origin;
}

type ConversationIds = {
  payloadId: string | null;
  signedUrlId: string | null;
};

function conversationIdsFrom(
  payload: Record<string, unknown>,
  signedUrl: string,
): ConversationIds {
  const data =
    payload.data && typeof payload.data === "object"
      ? (payload.data as Record<string, unknown>)
      : undefined;

  const direct =
    payload.conversation_id ??
    payload.conversationId ??
    data?.conversation_id ??
    data?.conversationId;

  const payloadId =
    typeof direct === "string" && direct.trim() ? direct.trim() : null;

  let signedUrlId: string | null = null;

  try {
    const url = new URL(signedUrl);
    const value =
      url.searchParams.get("conversation_id") ??
      url.searchParams.get("conversationId");

    signedUrlId = value?.trim() || null;
  } catch {
    signedUrlId = null;
  }

  return { payloadId, signedUrlId };
}

async function createConversation(
  req: Request,
): Promise<Response> {
  const apiKey = Deno.env.get("ELEVENLABS_API_KEY")?.trim();
  const agentId = Deno.env.get("ELEVENLABS_AGENT_ID")?.trim();

  if (!apiKey || !agentId) {
    throw new HttpError(500, "Voice assistant is not configured");
  }

  const user = await requireUser(req);

  const url = new URL(
    "/v1/convai/conversation/get-signed-url",
    elevenLabsBaseUrl(),
  );

  url.searchParams.set("agent_id", agentId);
  url.searchParams.set("include_conversation_id", "true");

  const response = await fetch(url, {
    headers: {
      "xi-api-key": apiKey,
    },
  });

  if (!response.ok) {
    console.error("ElevenLabs signed URL request failed", {
      status: response.status,
    });

    throw new HttpError(502, "ElevenLabs could not start a conversation");
  }

  const payload = (await response.json()) as Record<string, unknown>;
  const signedUrl =
    typeof payload.signed_url === "string" ? payload.signed_url : "";

  if (!signedUrl) {
    throw new HttpError(502, "ElevenLabs returned no signed URL");
  }

  const { payloadId, signedUrlId } = conversationIdsFrom(payload, signedUrl);

  if (!payloadId || !signedUrlId) {
    throw new HttpError(
      502,
      "ElevenLabs returned an incomplete conversation id. Enable include_conversation_id for this agent.",
    );
  }

  if (payloadId !== signedUrlId) {
    throw new HttpError(
      502,
      "ElevenLabs returned mismatched conversation ids",
    );
  }

  const conversationId = signedUrlId;

  if (conversationId.length > 200) {
    throw new HttpError(502, "ElevenLabs returned an invalid conversation id");
  }

  const db = getDb("VOICE_SESSION_DB_URL");

  const rows = await db`
    select voice_api.create_session(
      ${conversationId}::text,
      ${user.id}::uuid,
      ${SESSION_TTL_SECONDS}::integer
    ) as expires_at
  ` as Array<{ expires_at: string | Date | null }>;

  const expiresAt = rows[0]?.expires_at;

  if (!expiresAt) {
    throw new HttpError(
      409,
      "This conversation is already bound to another user",
    );
  }

  return jsonResponse({
    signedUrl,
    conversationId,
    expiresAt,
  });
}

async function revokeConversation(req: Request): Promise<Response> {
  const user = await requireUser(req);

  let body: Record<string, unknown> = {};

  try {
    body = await readJson(req);
  } catch {
    body = {};
  }

  const url = new URL(req.url);

  const conversationId = String(
    body.conversation_id ??
      body.conversationId ??
      url.searchParams.get("conversation_id") ??
      "",
  ).trim();

  if (!conversationId || conversationId.length > 200) {
    throw new HttpError(400, "Missing conversation id");
  }

  const db = getDb("VOICE_SESSION_DB_URL");

  const rows = await db`
    select voice_api.revoke_session(
      ${conversationId}::text,
      ${user.id}::uuid
    ) as revoked
  ` as Array<{ revoked: boolean | null }>;

  return jsonResponse({
    revoked: Boolean(rows[0]?.revoked),
  });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return optionsResponse();
  }

  try {
    requireMethod(req, ["POST", "DELETE"]);

    if (req.method === "DELETE") {
      return await revokeConversation(req);
    }

    return await createConversation(req);
  } catch (error) {
    return errorResponse(error);
  }
});
