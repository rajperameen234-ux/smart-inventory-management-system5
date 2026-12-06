import { getDb } from "../_shared/db.ts";
import {
  HttpError,
  errorResponse,
  jsonResponse,
  optionsResponse,
  readJson,
  requireMethod,
  safeEqual,
} from "../_shared/http.ts";

type ToolParams = Record<string, unknown>;

type ToolSpec = {
  kind: "rows" | "object";
  sql: string;
  params: (params: ToolParams) => unknown[];
};

type SqlTransaction = {
  (strings: TemplateStringsArray, ...values: unknown[]): Promise<unknown>;
  unsafe<T = Array<Record<string, unknown>>>(
    query: string,
    params?: unknown[],
  ): Promise<T>;
};

function pick(params: ToolParams, keys: string[]): unknown {
  for (const key of keys) {
    if (
      Object.prototype.hasOwnProperty.call(params, key) &&
      params[key] !== undefined
    ) {
      return params[key];
    }
  }

  return undefined;
}

function asText(value: unknown): string | null {
  if (value === undefined || value === null || value === "") return null;

  if (typeof value !== "string" && typeof value !== "number") {
    throw new HttpError(400, "Expected a text parameter");
  }

  const text = String(value).trim();

  return text ? text.slice(0, 120) : null;
}

function asInt(
  value: unknown,
  fallback: number,
  min: number,
  max: number,
): number {
  if (value === undefined || value === null || value === "") return fallback;

  const number = Number(value);

  if (!Number.isFinite(number)) {
    throw new HttpError(400, "Expected a numeric parameter");
  }

  return Math.min(Math.max(Math.trunc(number), min), max);
}

function asId(value: unknown): string | null {
  if (value === undefined || value === null || value === "") return null;

  const text = String(value).trim();

  if (!/^[1-9]\d{0,18}$/.test(text)) {
    throw new HttpError(400, "Expected a positive integer id");
  }

  try {
    if (BigInt(text) > 9223372036854775807n) {
      throw new HttpError(400, "Expected a positive integer id");
    }
  } catch {
    throw new HttpError(400, "Expected a positive integer id");
  }

  return text;
}

function asDate(value: unknown): string | null {
  if (value === undefined || value === null || value === "") return null;

  if (typeof value !== "string") {
    throw new HttpError(400, "Expected a date in YYYY-MM-DD format");
  }

  const text = value.trim();

  if (!/^\d{4}-\d{2}-\d{2}$/.test(text)) {
    throw new HttpError(400, "Expected a date in YYYY-MM-DD format");
  }

  const [year, month, day] = text.split("-").map(Number);
  const parsed = new Date(Date.UTC(year, month - 1, day));

  if (
    parsed.getUTCFullYear() !== year ||
    parsed.getUTCMonth() !== month - 1 ||
    parsed.getUTCDate() !== day
  ) {
    throw new HttpError(400, "Invalid date");
  }

  return text;
}

function normalizeToolName(value: string): string {
  return value
    .trim()
    .toLowerCase()
    .replace(/^voice_api\./, "")
    .replace(/[^a-z0-9]+/g, "_")
    .replace(/^(get_|voice_)+/, "")
    .replace(/^_+|_+$/g, "");
}

function firstString(...values: unknown[]): string | null {
  for (const value of values) {
    if (typeof value === "string" && value.trim()) {
      return value.trim();
    }
  }

  return null;
}

function conversationIdFrom(
  req: Request,
  body: Record<string, unknown>,
): string | null {
  const dynamicVariables =
    body.dynamic_variables && typeof body.dynamic_variables === "object"
      ? (body.dynamic_variables as Record<string, unknown>)
      : undefined;

  const params =
    body.parameters && typeof body.parameters === "object"
      ? (body.parameters as Record<string, unknown>)
      : body.params && typeof body.params === "object"
        ? (body.params as Record<string, unknown>)
        : undefined;

  const args =
    body.arguments && typeof body.arguments === "object"
      ? (body.arguments as Record<string, unknown>)
      : undefined;

  return firstString(
    body.conversation_id,
    body.conversationId,
    body.system__conversation_id,
    dynamicVariables?.system__conversation_id,
    params?.system__conversation_id,
    args?.system__conversation_id,
    req.headers.get("x-conversation-id"),
    req.headers.get("x-elevenlabs-conversation-id"),
    req.headers.get("elevenlabs-conversation-id"),
  );
}

function requiredId(value: unknown): string {
  const id = asId(value);

  if (!id) {
    throw new HttpError(400, "customer_id is required");
  }

  return id;
}

const SALE_FROM = ["from", "from_date", "start_date", "p_from"];
const SALE_TO = ["to", "to_date", "end_date", "p_to"];
const CUSTOMER_ID = ["customer_id", "customerId", "p_customer_id"];
const SEARCH = ["search", "query", "term", "p_search"];
const LIMIT = ["limit", "count", "p_limit"];

const TOOLS: Record<string, ToolSpec> = {
  products: {
    kind: "rows",
    sql: "select voice_api.products($1::text, $2::integer) as result",
    params: (params) => [
      asText(pick(params, SEARCH)),
      asInt(pick(params, LIMIT), 100, 1, 500),
    ],
  },
  categories: {
    kind: "rows",
    sql: "select voice_api.categories() as result",
    params: () => [],
  },
  suppliers: {
    kind: "rows",
    sql: "select voice_api.suppliers($1::text, $2::integer) as result",
    params: (params) => [
      asText(pick(params, SEARCH)),
      asInt(pick(params, LIMIT), 100, 1, 500),
    ],
  },
  customers: {
    kind: "rows",
    sql: "select voice_api.customers($1::text, $2::integer) as result",
    params: (params) => [
      asText(pick(params, SEARCH)),
      asInt(pick(params, LIMIT), 100, 1, 500),
    ],
  },
  sales: {
    kind: "rows",
    sql: "select voice_api.sales($1::date, $2::date, $3::bigint, $4::integer) as result",
    params: (params) => [
      asDate(pick(params, SALE_FROM)),
      asDate(pick(params, SALE_TO)),
      asId(pick(params, CUSTOMER_ID)),
      asInt(pick(params, LIMIT), 200, 1, 1000),
    ],
  },
  dues: {
    kind: "rows",
    sql: "select voice_api.dues($1::bigint, $2::integer) as result",
    params: (params) => [
      asId(pick(params, CUSTOMER_ID)),
      asInt(pick(params, LIMIT), 200, 1, 1000),
    ],
  },
  payments: {
    kind: "rows",
    sql: "select voice_api.payments($1::bigint, $2::date, $3::date, $4::integer) as result",
    params: (params) => [
      asId(pick(params, CUSTOMER_ID)),
      asDate(pick(params, SALE_FROM)),
      asDate(pick(params, SALE_TO)),
      asInt(pick(params, LIMIT), 200, 1, 1000),
    ],
  },
  customer_balance: {
    kind: "object",
    sql: "select voice_api.customer_balance($1::bigint) as result",
    params: (params) => [requiredId(pick(params, CUSTOMER_ID))],
  },
  sales_summary: {
    kind: "object",
    sql: "select voice_api.sales_summary($1::date, $2::date) as result",
    params: (params) => [
      asDate(pick(params, SALE_FROM)),
      asDate(pick(params, SALE_TO)),
    ],
  },
  dashboard_summary: {
    kind: "object",
    sql: "select voice_api.dashboard_summary() as result",
    params: () => [],
  },
};

function requireToolSecret(req: Request): void {
  const expected = Deno.env.get("VOICE_TOOL_SECRET")?.trim();

  if (!expected) {
    throw new HttpError(500, "Voice tools are not configured");
  }

  const authorization = req.headers.get("Authorization") ?? "";
  const bearer = authorization.replace(/^Bearer\s+/i, "").trim();
  const provided =
    req.headers.get("x-voice-tool-secret")?.trim() || bearer;

  if (!provided || provided.length > 512 || !safeEqual(provided, expected)) {
    throw new HttpError(401, "Unauthorized");
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return optionsResponse();
  }

  try {
    requireMethod(req, ["POST"]);
    requireToolSecret(req);

    const body = await readJson(req);
    const toolName = firstString(
      body.tool_name,
      body.toolName,
      body.name,
    );

    if (!toolName) {
      throw new HttpError(400, "Missing tool name");
    }

    const normalized = normalizeToolName(toolName);

    if (!/^[a-z][a-z0-9_]{0,63}$/.test(normalized)) {
      throw new HttpError(400, "Invalid voice tool name");
    }

    if (!Object.prototype.hasOwnProperty.call(TOOLS, normalized)) {
      throw new HttpError(400, "Unknown voice tool");
    }

    const spec = TOOLS[normalized];

    if (!spec) {
      throw new HttpError(400, "Unknown voice tool");
    }

    const expectedAgent = Deno.env.get("ELEVENLABS_AGENT_ID")?.trim();
    const data =
      body.data && typeof body.data === "object"
        ? (body.data as Record<string, unknown>)
        : undefined;
    const dynamicVariables =
      body.dynamic_variables && typeof body.dynamic_variables === "object"
        ? (body.dynamic_variables as Record<string, unknown>)
        : undefined;
    const agentParams =
      body.parameters && typeof body.parameters === "object"
        ? (body.parameters as Record<string, unknown>)
        : body.params && typeof body.params === "object"
          ? (body.params as Record<string, unknown>)
          : undefined;
    const agentArgs =
      body.arguments && typeof body.arguments === "object"
        ? (body.arguments as Record<string, unknown>)
        : undefined;

    const agentId = firstString(
      body.agent_id,
      body.agentId,
      body.system__agent_id,
      data?.agent_id,
      data?.agentId,
      dynamicVariables?.system__agent_id,
      agentParams?.system__agent_id,
      agentArgs?.system__agent_id,
    );

    if (!expectedAgent) {
      throw new HttpError(500, "Voice tools are not configured");
    }

    if (!agentId) {
      throw new HttpError(401, "Missing agent identity");
    }

    if (agentId !== expectedAgent) {
      throw new HttpError(401, "Wrong agent");
    }

    const conversationId = conversationIdFrom(req, body);

    if (!conversationId || conversationId.length > 200) {
      throw new HttpError(400, "Missing conversation id");
    }

    const params =
      body.parameters && typeof body.parameters === "object"
        ? (body.parameters as ToolParams)
        : body.params && typeof body.params === "object"
          ? (body.params as ToolParams)
          : body.arguments && typeof body.arguments === "object"
            ? (body.arguments as ToolParams)
            : body;

    const queryParams = spec.params(params);
    const db = getDb("VOICE_DB_URL");

    const rows = (await db.begin(async (tx: SqlTransaction) => {
      await tx`
        select set_config(
          'app.voice_conversation_id',
          ${conversationId},
          true
        )
      `;

      return await tx.unsafe(spec.sql, queryParams);
    })) as Array<{ result: unknown }>;

    const values = rows.map((row) => row.result);

    if (spec.kind === "object") {
      return jsonResponse({ result: values[0] ?? null });
    }

    return jsonResponse({ result: values });
  } catch (error) {
    return errorResponse(error);
  }
});
