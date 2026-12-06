export class HttpError extends Error {
  status: number;

  constructor(status: number, message: string) {
    super(message);
    this.name = "HttpError";
    this.status = status;
  }
}

function allowedOrigin(): string | null {
  const configured = Deno.env.get("APP_ORIGIN")?.trim();

  if (!configured) return null;

  try {
    const parsed = new URL(configured);
    const isLocal =
      parsed.hostname === "localhost" || parsed.hostname === "127.0.0.1";

    if (parsed.protocol !== "https:" && !isLocal) return null;

    return parsed.origin;
  } catch {
    return null;
  }
}

export function corsHeaders(): Record<string, string> {
  const origin = allowedOrigin();
  const headers: Record<string, string> = {
    "Access-Control-Allow-Headers":
      "authorization, x-client-info, apikey, content-type, x-voice-tool-secret",
    "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
    "Access-Control-Max-Age": "86400",
    Vary: "Origin",
  };

  if (origin) headers["Access-Control-Allow-Origin"] = origin;

  return headers;
}

export function jsonResponse(
  body: unknown,
  status = 200,
  extraHeaders: Record<string, string> = {},
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders(),
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
      ...extraHeaders,
    },
  });
}

export function optionsResponse(): Response {
  return new Response("ok", {
    status: 200,
    headers: corsHeaders(),
  });
}

export function requireMethod(req: Request, allowed: string[]): void {
  if (!allowed.includes(req.method)) {
    throw new HttpError(405, "Method not allowed");
  }
}

export async function readJson(req: Request): Promise<Record<string, unknown>> {
  try {
    const value = await req.json();

    if (value && typeof value === "object" && !Array.isArray(value)) {
      return value as Record<string, unknown>;
    }
  } catch {
    // Fall through to the validation error below.
  }

  throw new HttpError(400, "Expected a JSON object");
}

export function safeEqual(left: string, right: string): boolean {
  if (left.length !== right.length) return false;

  let diff = 0;

  for (let index = 0; index < left.length; index += 1) {
    diff |= left.charCodeAt(index) ^ right.charCodeAt(index);
  }

  return diff === 0;
}

export type AuthenticatedUser = {
  id: string;
  email?: string;
};

export async function requireUser(req: Request): Promise<AuthenticatedUser> {
  const authorization = req.headers.get("Authorization") ?? "";
  const token = authorization.replace(/^Bearer\s+/i, "").trim();

  if (!token) {
    throw new HttpError(401, "Missing bearer token");
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL")?.replace(/\/+$/, "");
  const anonKey =
    Deno.env.get("SUPABASE_ANON_KEY") ??
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY");

  if (!supabaseUrl || !anonKey) {
    throw new HttpError(500, "Supabase auth is not configured");
  }

  const response = await fetch(`${supabaseUrl}/auth/v1/user`, {
    headers: {
      Authorization: `Bearer ${token}`,
      apikey: anonKey,
    },
  });

  if (!response.ok) {
    throw new HttpError(401, "Invalid or expired session");
  }

  const user = (await response.json()) as {
    id?: unknown;
    email?: unknown;
  };

  if (typeof user.id !== "string" || user.id.length === 0) {
    throw new HttpError(401, "Invalid session user");
  }

  return {
    id: user.id,
    email: typeof user.email === "string" ? user.email : undefined,
  };
}

export function errorResponse(error: unknown): Response {
  if (error instanceof HttpError) {
    return jsonResponse({ error: error.message }, error.status);
  }

  // Raw database/network errors can contain SQL parameters (including
  // conversation IDs and personal data). Log only non-sensitive metadata.
  console.error("Unhandled voice function error", {
    name: error instanceof Error ? error.name : typeof error,
  });

  return jsonResponse({ error: "Internal server error" }, 500);
}
